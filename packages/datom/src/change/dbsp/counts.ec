(ns datom.change.dbsp.counts
  "Recoverable private count projections. One ordered batch stream per
   plan. Each replica keeps its own fenced receipt log and checkpoints."
  (:require [datom :as d] [datom.change.current :as cur] [datom.conn :as conn]
            [datom.store :as store] [ec.system.cluster :as wire] [datom.replica.apply :as log] [datom.replica.attributes :as a]
            [datom.change.dbsp.movable :as m] [datom.change.dbsp.totals :as t]))

(def ^:private interval 8)
(def ^:private command "movable-counts.v1")

(def schema
  (conj log/schema {:db/ident :counts/window :db/valueType :db.type/term}))

(defn- window [db stream plan]
  (let [w (:counts/window (cur/lookup-fields db [:replica/stream stream] [:counts/window]))]
    (when w (a/check (= plan (:plan w)) :wrong-history))
    w))

(defn- check-window! [db stream plan start end]
  (when-let [w (window db stream plan)]
    (a/check (<= (:base w) start) :resnapshot-required)
    (a/check (<= (- end (:base w)) (:limit w)) :window-full)))

;; Only immutable inputs and the group order identify the computation.
;; Worker count, device and the local log fence may differ on each replica.
(defn- plan-id [stream groups]
  (a/check (and (a/label? stream) (vector? groups) (<= 1 (count groups) 65536)
                (every? #(and (int? %) (<= 0 % 2147483647)) groups)
                (= (count groups) (count (set groups)))) :invalid-plan)
  (a/digest [command stream groups]))

(defn- row [db stream plan n]
  (let [r (d/entity db [:replica/operation (str stream "/" n)])
        e (:replica/entry r) input (:input e) result (:result (:replica/result r))]
    (a/check (and (= command (:command e)) (= stream (:stream e))
                  (= n (:position e)) (= plan (:plan input))
                  (= stream (first (:batch input))) (= n (second (:batch input)))
                  (= (:receipt result) (a/digest (:batch input)))) :wrong-history)
    [(:batch input) result]))

(defn- cursor [plan view]
  (assoc (select-keys (:join view) [:stream :position :receipt]) :plan plan))

(defn- pin-at [db stream plan n]
  {:stream stream :plan plan :position n
   :receipt (if (zero? n) (:receipt (m/start stream 1))
              (:receipt (second (row db stream plan n))))})

(defn- verify-pin [db stream plan pin]
  (a/check (= pin (pin-at db stream plan (:position pin))) :wrong-history))

(defn- restore [db stream plan groups workers n]
  (let [base (max (get (window db stream plan) :base 0) (- n (mod n interval)))
        start (if (zero? base)
                {:join (m/start stream workers) :totals (t/start groups)}
                (let [[_ result] (row db stream plan base)
                      {:keys [frame pin]} (:snapshot result)
                      v (m/thaw frame pin workers)]
                  (a/check (and (= groups (get-in v [:totals :groups]))
                                (= stream (get-in v [:join :stream]))
                                (= base (get-in v [:join :position]))
                                (= (:receipt result) (get-in v [:join :receipt]))) :wrong-history)
                  v))]
    (loop [view start i (inc base)]
      (if (> i n) view
        (recur (m/advance-counts view (first (row db stream plan i)) :cpu) (inc i))))))

(defn- entry [plan batch]
  (let [[stream position] batch]
    {:stream stream :position position :id (str position) :command command
     :input {:plan plan :batch batch}}))

(defn- record [plan batch view]
  (let [{:keys [position receipt]} (:join view)]
    [(entry plan batch)
     (cond-> {:receipt receipt}
       (zero? (mod position interval)) (assoc :snapshot (m/freeze view)))]))

(defn- persist! [conn token plan before batch target confirm!]
  (let [view (m/advance-counts before batch target)
        [entry result] (record plan batch view)
        ;; A quorum worker validates once. Check local capacity before
        ;; proposing, then recheck under the writer turn after the vote.
        _ (when confirm!
            (let [stream (:stream token) pos (get-in before [:join :position])
                  db (log/committed-db! conn stream pos)]
              (a/check (= token (:replica/fence (d/entity db [:replica/stream stream]))) :writer-fenced)
              (a/check (= pos (log/position db stream)) :diverged)
              (check-window! db stream plan pos (:position entry))
              (verify-pin db stream plan (cursor plan before))
              (a/check (= true (confirm! (cursor plan before) (cursor plan view))) :unconfirmed)))
        ;; Compute, verify and encode before entering the writer turn.
        answer (log/apply! conn entry
                 (fn [db _ _]
                   (check-window! db (:stream token) plan (get-in before [:join :position]) (:position entry))
                   (verify-pin db (:stream token) plan (cursor plan before))
                   {:tx [] :result result}) token)]
    (a/check (= (:receipt result) (get-in answer [:result :receipt])) :wrong-history)
    view))

(defn- install-page! [conn token plan before page target]
  (let [{:keys [after through batches]} page
        stream (:stream token)]
    (a/check (and (= after (cursor plan before)) (vector? batches)
                  (<= 1 (count batches) interval)) :invalid-page)
    (let [[view pairs]
          (reduce (fn [[prev rows] b]
                    (let [next (m/advance-counts prev b target)]
                      (a/check (= (inc (get-in prev [:join :position]))
                                  (get-in next [:join :position])) :invalid-page)
                      [next (conj rows (record plan b next))]))
                  [before []] batches)]
      (a/check (= through (cursor plan view)) :wrong-history)
      (try
        (log/append-results! conn stream token (:position after)
          (fn [db]
            (check-window! db stream plan (:position after) (:position through))
            (verify-pin db stream plan after)
            pairs))
        (catch e
          ;; A previous append may have synced without returning. Accept
          ;; only its exact end under the same local fence, after sync.
          (when-not (= :position-changed (:kind (ex-data e))) (throw e))
          (let [db (log/committed-db! conn stream (:position after))]
            (a/check (= token (:replica/fence (d/entity db [:replica/stream stream]))) :writer-fenced)
            (a/check (= (:position through) (log/position db stream)) :position-changed)
            (verify-pin db stream plan through))))
      view)))

(defn resume!
  "Resume one host-approved private projection on a local fenced log.
   Pass a trusted prefix pin, or nil at bootstrap. Call view and pin with
   no arguments. commit! takes a batch and target, returning a synced pin.
   Only the last batch can be retried. commit-page! atomically applies a
   trusted page at the current pin. commit-after! adds a synchronous
   confirmation callback receiving the prior and proposed pins. It must
   return true before a local write. Readers must still check authority."
  [conn token groups workers floor]
  (let [stream (:stream token) plan (plan-id stream groups)
        db (log/committed-db! conn stream (if (nil? floor) 0 (:position floor)))
        _ (a/check (= token (:replica/fence (d/entity db [:replica/stream stream]))) :writer-fenced)
        _ (when-not (nil? floor)
            (check-window! db stream plan (:position floor) (:position floor))
            (verify-pin db stream plan floor))
        state (atom (restore db stream plan groups workers (log/position db stream)))
        lock (ec.system.process/lock)
        apply-one (fn [save!]
                    (ec.system.process/with-lock lock
                      (fn []
                        (let [next (save! @state)]
                          (reset! state next)
                          (cursor plan next)))))]
    {:view (fn [] @state)
     :pin (fn [] (cursor plan @state))
     :commit! (fn [batch target] (apply-one #(persist! conn token plan % batch target nil)))
     :commit-after! (fn [batch target confirm!]
                      (a/check (fn? confirm!) :unconfirmed)
                      (apply-one #(persist! conn token plan % batch target confirm!)))
     :commit-page! (fn [page target] (apply-one #(install-page! conn token plan % page target)))}))

(defn page!
  "Trusted peers only. Read at most eight private batches from one synced
   basis. The caller authenticates the source and checks the final pin."
  [conn stream groups after limit]
  (a/check (and (int? limit) (<= 1 limit interval)) :invalid-page)
  (let [plan (plan-id stream groups) offset (:position after)
        db (log/committed-db! conn stream offset)
        _ (check-window! db stream plan offset offset)
        _ (verify-pin db stream plan after)
        end (min (log/position db stream) (+ offset limit))]
    (mapv (fn [n] (first (row db stream plan n))) (range (inc offset) (inc end)))))

(defn export-page!
  "Read private batches from an exact host-approved history. A later
   source append cannot extend this export. The host authenticates peers."
  [conn groups head offset limit]
  (let [stream (:stream head) plan (plan-id stream groups) n (:position head)]
    (a/check (and (int? limit) (<= 1 limit interval) (int? offset)
                  (int? n) (<= 0 offset) (< offset n)) :invalid-page)
    (let [db (log/committed-db! conn stream n)
          _ (check-window! db stream plan offset n)
          _ (verify-pin db stream plan head)
          size (min (- n offset) limit)
          items (mapv #(row db stream plan (+ offset 1 %)) (range size))]
      {:head head :after (pin-at db stream plan offset)
       :through (assoc head :position (+ offset size) :receipt (:receipt (second (peek items))))
       :batches (mapv first items)})))

(defn checkpoint!
  "Freeze an exact synced prefix for a replacement store. Authenticate
   :expected independently of the private payload. Includes both bags
   and the final batch so a lost reply at the boundary can be retried."
  [conn groups head]
  (let [stream (:stream head) plan (plan-id stream groups) n (:position head)
        _ (a/check (and (int? n) (pos? n)) :invalid-position)
        db (log/committed-db! conn stream n)
        _ (check-window! db stream plan n n)
        _ (verify-pin db stream plan head)
        ;; Equivalent workers must stage the same bytes even if a local
        ;; eight-batch snapshot records a GPU result or CPU fallback.
        view (update (restore db stream plan groups 1 n) :totals
                     #(assoc (dissoc % :fallback) :target :cpu))
        [batch _] (row db stream plan n)
        payload (wire/encode-wire [(:frame (m/freeze view)) batch])]
    {:expected {:head head :bytes (ec.data.bytes/size payload) :digest (a/digest payload)}
     :payload payload}))

(defn- seed-row [plan groups expected payload]
  (let [{:keys [head bytes digest]} expected
        n (:position head)]
    (a/check (and (string? payload) (int? n) (pos? n)
                  (= bytes (ec.data.bytes/size payload)) (= digest (a/digest payload))) :bad-checkpoint)
    (let [[frame batch] (wire/decode-wire payload)
          pin (a/digest frame)
          view (m/thaw frame pin 1)
          result {:receipt (:receipt head) :snapshot {:frame frame :pin pin}}]
      (a/check (and (= head (cursor plan view)) (= groups (get-in view [:totals :groups]))
                    (= (:stream head) (first batch)) (= n (second batch))
                    (= (:receipt head) (a/digest batch))) :wrong-history)
      {:db/id -900000002 :replica/operation (str (:stream head) "/" n)
       :replica/entry (entry plan batch)
       :replica/result {:position n :result result}})))

(defn seed!
  "Initialize a fresh fenced counts/schema store. Supply nil for both
   expected and payload to begin at zero. Limit counts appended batches
   after the base. Rotate to a new store before filling this one."
  [out token groups expected payload limit]
  (a/check (and (int? limit) (<= 1 limit 100000000)) :invalid-limit)
  (a/check (and (store/durable? (:store out)) (get (d/schema out) :counts/window)) :invalid-store)
  (let [stream (:stream token) plan (plan-id stream groups)
        row (when-not (and (nil? expected) (nil? payload))
              (a/check (= stream (get-in expected [:head :stream])) :wrong-history)
              (seed-row plan groups expected payload))
        n (if row (get-in expected [:head :position]) 0)
        w {:plan plan :base n :limit limit :digest (:digest expected)}]
    (conn/serialized! out
      (fn []
        (let [db (d/db out)
              old (cur/lookup-fields db [:replica/stream stream] [:replica/fence :counts/window])]
          (a/check (= token (:replica/fence old)) :writer-fenced)
          (when-not (= w (:counts/window old))
            (a/check (and (nil? (:counts/window old)) (zero? (log/position db stream))) :not-empty)
            (d/transact! out
              (cond-> [{:db/id -900000001 :replica/stream stream :replica/position n :counts/window w}]
                row (conj row))))
          (store/sync! (:store out))
          (if row (:head expected) (pin-at db stream plan 0)))))))

(defn plan
  "Identify an ordered count projection in a generation directory."
  [stream groups]
  {:kind :movable-counts :stream stream :groups groups :id (plan-id stream groups)})

(defn layout
  "Name a fixed range partitioning for both inputs. A new width creates
   different streams. Only touched ranges need to be provisioned."
  [scope width]
  (a/check (and (a/label? scope) (int? width) (<= 1 width 65536)) :invalid-plan)
  {:scope scope :width width})

(defn range-start
  "Return the first group of the range containing this integer join key."
  [{:keys [scope width] :as ranges} k]
  (a/check (= ranges (layout scope width)) :invalid-plan)
  (a/check (and (int? k) (<= 0 k 2147483647)) :invalid-group)
  (- k (mod k width)))

(defn partition-plan
  "Build one movable count plan, independently recoverable by join key."
  [{:keys [scope width] :as ranges} k]
  (let [start (range-start ranges k)]
    (plan (a/digest ["count-range.v1" scope width start])
          (vec (range start (min 2147483648 (+ start width)))))))

(defn split-inputs
  "Group signed triples from both inputs by range start. Each entry is
   an independent proposal. No atomic write spans multiple ranges."
  [ranges left right]
  (a/check (and (vector? left) (vector? right) (<= (count left) 4096)
                (<= (count right) 4096)) :batch-limit)
  (let [route (fn [parts side rows]
                (reduce (fn [acc row]
                          (a/check (m/valid-row? row) :bad-row)
                          (let [start (range-start ranges (first row))
                                part (get acc start {:left [] :right []})]
                            (assoc acc start (update part side conj row))))
                        parts rows))]
    (route (route {} :left left) :right right)))

(defn- inspect! [out token {:keys [stream groups id] :as spec} replacement?]
  (a/check (= spec (plan stream groups)) :invalid-plan)
  (let [db (log/committed-db! out stream 0)
        pos (log/position db stream)]
    (a/check (and (map? token) (= token (:replica/fence (d/entity db [:replica/stream stream]))))
             :writer-fenced)
    (check-window! db stream id pos (if replacement? (inc pos) pos))
    (let [pin (pin-at db stream id pos)]
      (when replacement?
        (a/check (= pin (cursor id (restore db stream id groups 1 pos))) :wrong-history))
      [db pin])))

(defn current-pin!
  "Check the local writer fence and read its exact synced prefix."
  [out token spec]
  (second (inspect! out token spec false)))

(defn confirmed-totals!
  "Read only private totals at a trusted exact head. Fence, position
   and restored join all refer to one synced snapshot."
  [out token {:keys [stream groups id] :as spec} pin]
  (let [[db current] (inspect! out token spec false)]
    (a/check (= pin current) :diverged)
    (let [view (restore db stream id groups 1 (:position pin))]
      (a/check (= pin (cursor id view)) :wrong-history)
      {:pin pin :groups groups :totals (get-in view [:totals :totals])})))

(defn ready!
  "Check that a replacement can rebuild and has space for another batch."
  [out token spec]
  (:position (second (inspect! out token spec true))))
