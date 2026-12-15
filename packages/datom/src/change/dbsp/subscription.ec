(ns datom.change.dbsp.subscription
  "Private selected counts over replaceable grouped workers. The host
   retains the output log and authorizes disclosure separately."
  (:require [datom :as d] [datom.conn :as conn] [datom.store :as store] [datom.change.current :as current] [datom.change.dbsp.grouped :as g]
            [datom.replica.apply :as log] [datom.replica.attributes :as a]
            [datom.replica.repair :as repair]))

(def schema
  (conj log/schema {:db/ident :subscription/window :db/valueType :db.type/term}))

(defn plan [q stream groups]
  (a/check (and (a/label? stream) (vector? groups) (<= 1 (count groups) 256)
                (every? string? groups) (= (count groups) (count (distinct groups)))
                (<= (ec.data.bytes/size (ec.data.bytes/term-encode groups)) 65536)
                (g/valid-plan? q)) :invalid-subscription)
  (let [keys (vec (sort groups))]
    {:query q :stream stream :groups keys
     :id (a/digest ["counts.v1" (:id q) stream keys])}))

(defn- check-plan [sub]
  (a/check (= sub (plan (:query sub) (:stream sub) (:groups sub))) :invalid-subscription))

(defn- window [db sub]
  (let [pin (current/lookup-fields db [:replica/stream (:stream sub)] [:subscription/window])
        w (:subscription/window pin)]
    (when w (a/check (= (:id sub) (:subscription w)) :wrong-subscription))
    w))

(defn- record-at [db sub i]
  (if-let [row (when (pos? i) (d/entity db [:replica/operation (str (:stream sub) "/" i)]))]
    (let [entry (:replica/entry row)]
      (a/check (and (= "counts.v1" (:command entry)) (= i (:position entry))
                    (= (:id sub) (get-in entry [:input :subscription]))) :wrong-subscription)
      {:input (:input entry) :changes (get-in row [:replica/result :result :changes])})
    (let [w (window db sub) base (get w :base 0)]
      (a/check (>= i base) :resnapshot-required)
      (a/check (= i base) :wrong-subscription)
      (when (pos? base) {:input (:input w)}))))

(defn- check-space [db sub end]
  (when-let [w (window db sub)]
    (a/check (<= (- end (:base w)) (:limit w)) :window-full)))

(defn- difference [groups before after]
  (reduce (fn [m k]
            (let [delta (- (get after k) (get before k 0))]
              (if (zero? delta) m (assoc m k delta)))) {} groups))

(defn- sample! [out token sub source view floor via]
  (check-plan sub)
  (let [{:keys [stream groups query]} sub
        db (log/committed-db! out stream 0)
        fence (current/lookup-fields db [:replica/stream stream] [:replica/fence])
        _ (a/check (and (map? token) (= token (:replica/fence fence))) :writer-fenced)
        n (log/position db stream)
        last-input (:input (record-at db sub n))
        before (:through last-input)
        p (:policy query)
        {:keys [counts through]} (g/read! view query groups 0)
        basis (a/snapshot! source p)
        _ (a/check-cut! basis p through floor)
        _ (when before (repair/check-coverage! basis p before through via))
        changes (difference groups (:counts last-input) counts)]
    (when (= (:high before) (:high through))
      (a/check (empty? changes) :diverged))
    {:position n :previous last-input :through through :counts counts :changes changes}))

(defn ready!
  "Check the replacement before fencing the active worker. Pass the
   returned position and current token to log/handoff! so a newer
   publication invalidates the preparation."
  [out token sub source view floor via]
  (let [n (:position (sample! out token sub source view floor via))]
    (check-space (d/db out) sub (inc n))
    n))

(defn- append! [out token sub n previous through counts changes]
  (let [parent (get previous :prefix (:id sub))
        prefix (a/digest [parent (:high through) (:prefix through) (mapv counts (:groups sub))])
        input {:subscription (:id sub) :parent parent :prefix prefix :through through :counts counts}
        entry {:stream (:stream sub) :position (inc n) :id (str (inc n)) :command "counts.v1" :input input}]
    (:position
      (log/apply! out entry
        (fn [prior _ _]
          (check-space prior sub (inc n))
          (a/check (= previous (:input (record-at prior sub n))) :diverged)
          {:tx [] :result {:changes changes}}) token))))

(defn advance!
  "Sample one private materialization. Pass the saved handoff token for
   the output log, required edit IDs, and nil for a common order. When
   order differs, via is the old source [name epoch] whose repair receipt covers the cut."
  [out token sub source view floor via]
  (let [{:keys [position previous counts through changes]} (sample! out token sub source view floor via)]
    (if (= (:through previous) through) position
      (append! out token sub position previous through counts changes))))

(defn page!
  "Read a bounded private page from a synced output log. Count vectors
   use the plan's canonical group order. No writer token is exported."
  [out sub after limit]
  (check-plan sub)
  (a/check (and (int? after) (<= 0 after) (int? limit) (<= 1 limit 64)) :invalid-request)
  (let [stream (:stream sub) db (log/committed-db! out stream after)
        end (min (log/position db stream) (+ after limit))
        parent (get (:input (record-at db sub after)) :prefix (:id sub))]
    {:subscription (:id sub) :after after :parent parent
     :rows (mapv (fn [i]
                   (let [{:keys [counts through prefix]} (:input (record-at db sub i))]
                     [(:high through) (:prefix through) (mapv counts (:groups sub)) prefix]))
                 (range (inc after) (inc end)))}))

(defn- supported? [sub high totals]
  ;; Each edit changes at most 64 cells. With L+R <= 64h, the
  ;; sum of same-label products is at most L*R <= (32h)^2.
  (and (every? #(and (int? %) (<= 0 % 9223372036854775807)) totals)
       (if (= :product (get-in sub [:query :kind]))
         ;; The bound itself may exceed a signed long. Subtract whole
         ;; pairs and account for odd units at the end.
         (loop [remaining (* (* 16 high) (* 32 high)) odds 0 xs totals]
           (cond
             (neg? remaining) false
             (empty? xs) (>= remaining (quot (inc odds) 2))
             :else (recur (- remaining (quot (first xs) 2))
                          (+ odds (mod (first xs) 2)) (rest xs))))
         (and (every? #(<= % 6400000000) totals)
              (<= (reduce + 0 totals) (* 64 high))))))

(defn- check-row [sub previous row]
  (a/check (and (vector? row) (= 4 (count row))) :invalid-row)
  (let [[high hash totals prefix] row
        old (:through previous)
        parent (get previous :prefix (:id sub))]
    (a/check (and (int? high) (<= 0 high 100000000)
                  (string? hash) (re-matches #"[0-9a-f]{64}" hash)
                  (vector? totals) (= (count totals) (count (:groups sub)))
                  (supported? sub high totals)
                  (or (pos? high) (= hash (get-in sub [:query :policy :version])))
                  (= prefix (a/digest [parent high hash totals]))) :invalid-row)
    (let [through {:high high :prefix hash} counts (zipmap (:groups sub) totals)]
      (when old
        (a/check (and (not= old through) (<= (:high old) high)
                      (or (< (:high old) high) (= (:counts previous) counts))) :diverged))
      {:subscription (:id sub) :parent parent :prefix prefix :through through :counts counts})))

(defn proposal!
  "Compute one importable output against an agreed cursor. No append
   occurs here. The worker may lose a competing proposal."
  [out token sub cursor source view floor via]
  (let [{:keys [position previous counts through]} (sample! out token sub source view floor via)
        parent (get previous :prefix (:id sub))]
    (a/check (= cursor {:position position :prefix parent}) :not-caught-up)
    (when-not (= (:through previous) through)
      (check-space (d/db out) sub (inc position))
      (let [totals (mapv counts (:groups sub))
            high (:high through) hash (:prefix through)
            row [high hash totals (a/digest [parent high hash totals])]]
        (check-row sub previous row)
        {:subscription (:id sub) :after position :parent parent :rows [row]}))))

(defn accept-chosen!
  "Install consecutive authenticated one-row decisions together in a
   fenced output cache. Resample the local cursor after any failure."
  [out token sub after pages]
  (check-plan sub)
  (a/check (and (vector? pages) (<= 1 (count pages) 8)) :invalid-page)
  (let [stream (:stream sub)
        last-entry
        (log/append-results! out stream token after
          (fn [db]
            (check-space db sub (+ after (count pages)))
            (loop [previous (:input (record-at db sub after)) pairs []]
              (if (= (count pairs) (count pages))
                pairs
                (let [page (nth pages (count pairs)) rows (:rows page)
                      i (+ after 1 (count pairs))]
                  (a/check (and (map? page) (= #{:subscription :after :parent :rows} (set (keys page)))
                                (= (:id sub) (:subscription page)) (= (dec i) (:after page))
                                (vector? rows) (= 1 (count rows))) :invalid-page)
                  (a/check (= (:parent page) (get previous :prefix (:id sub))) :diverged)
                  (let [input (check-row sub previous (first rows))
                        changes (difference (:groups sub) (:counts previous) (:counts input))
                        entry {:stream stream :position i :id (str i) :command "counts.v1" :input input}]
                    (recur input (conj pairs [entry {:changes changes}]))))))))]
    {:position (:position last-entry) :prefix (get-in last-entry [:input :prefix])}))

(defn accept-page!
  "Import only from an authenticated publisher. Validate the complete
   page first. Each committed prefix survives interruption. The caller
   supplies the mirror's own current fence, including on retries."
  [out token sub page]
  (check-plan sub)
  (let [{:keys [subscription after parent rows]} page
        stream (:stream sub)]
    (a/check (and (map? page) (= #{:subscription :after :parent :rows} (set (keys page)))
                  (= (:id sub) subscription) (int? after) (<= 0 after)
                  (vector? rows) (<= (count rows) 64)) :invalid-page)
    (let [db (log/committed-db! out stream after)
          fence (current/lookup-fields db [:replica/stream stream] [:replica/fence])
          start (:input (record-at db sub after))
          end (+ after (count rows))]
      (a/check (and (map? token) (= token (:replica/fence fence))) :writer-fenced)
      (a/check (= parent (get start :prefix (:id sub))) :diverged)
      (a/check (<= (log/position db stream) end) :source-regressed)
      (check-space db sub end)
      (let [inputs (reduce (fn [xs row] (conj xs (check-row sub (peek xs) row))) [start] rows)]
        (doseq [j (range (count rows))]
          (let [previous (nth inputs j) next (nth inputs (inc j))
                changes (difference (:groups sub) (:counts previous) (:counts next))]
            (append! out token sub (+ after j) previous (:through next) (:counts next) changes)))
        (let [final (log/committed-db! out stream end)
              pin (current/lookup-fields final [:replica/stream stream] [:replica/fence])]
          (a/check (= token (:replica/fence pin)) :writer-fenced)
          (a/check (= end (log/position final stream)) :position-changed)
          {:position end :prefix (get (peek inputs) :prefix (:id sub))})))))

(defn- check-cursor [db sub cursor]
  (let [n (:position cursor)]
    (a/check (and (int? n) (<= 0 n (log/position db (:stream sub)))) :invalid-position)
    (let [prefix (get (:input (record-at db sub n)) :prefix (:id sub))]
      (a/check (= cursor {:position n :prefix prefix}) :diverged)
      prefix)))

(defn- changes-at [db sub after end limit]
  (let [start (check-cursor db sub (if (nil? after) {:position 0 :prefix (:id sub)} after))
        offset (get after :position 0)]
    (a/check (<= offset end) :mirror-behind)
    (loop [i offset parent start rows []]
      (if (or (= i end) (= (count rows) limit))
        rows
        (let [{:keys [input changes]} (record-at db sub (inc i))
              cursor {:position (inc i) :prefix (:prefix input)}]
          (a/check (and (= parent (:parent input)) (map? changes)) :diverged)
          (recur (inc i) (:prefix input) (conj rows {:cursor cursor :changes changes})))))))

(defn next-change!
  "Replay a signed net change. Commit its cursor with the consumer's
   answer. An empty change can still advance the verified input cut."
  [out sub after]
  (check-plan sub)
  (let [stream (:stream sub)
        db (log/committed-db! out stream (if (nil? after) 0 (:position after)))]
    (first (changes-at db sub after (log/position db stream) 1))))

(defn confirmed-changes!
  "Private read up to an authenticated mirror acknowledgement. Host
   must supply the acknowledgement from a separate durable replica.
   A cursor binds history, not identity, authorization or leadership."
  [out sub after ack limit]
  (check-plan sub)
  (a/check (and (int? limit) (<= 1 limit 64)) :invalid-request)
  (a/check (map? ack) :unconfirmed)
  (let [db (log/committed-db! out (:stream sub) (:position ack))]
    (check-cursor db sub ack)
    (changes-at db sub after (:position ack) limit)))

(defn confirmed-change!
  "One private change through a trusted mirror cursor, or nil."
  [out sub after ack]
  (first (confirmed-changes! out sub after ack 1)))

(defn mirror-cursor!
  "Return the synced tip of a private mirror still held by this importer.
   Never infer the current fence from an incoming request."
  [mirror token sub]
  (check-plan sub)
  (let [stream (:stream sub)
        db (log/committed-db! mirror stream 0)
        pin (current/lookup-fields db [:replica/stream stream] [:replica/fence])
        n (log/position db stream)]
    (a/check (and (map? token) (= token (:replica/fence pin))) :writer-fenced)
    {:position n :prefix (get (:input (record-at db sub n)) :prefix (:id sub))}))

(defn snapshot!
  "Private count snapshot at a synced local position. Authenticate
   the expected cursor independently before restoring or disclosing."
  [out sub position]
  (check-plan sub)
  (a/check (and (int? position) (pos? position)) :invalid-position)
  (let [db (log/committed-db! out (:stream sub) position)
        {:keys [counts through prefix parent]} (:input (record-at db sub position))]
    {:subscription (:id sub) :position position :parent parent
     :row [(:high through) (:prefix through) (mapv counts (:groups sub)) prefix]}))

(defn- verified-input [sub expected snapshot]
  (let [{:keys [subscription position parent row]} snapshot]
    (a/check (and (map? snapshot) (= #{:subscription :position :parent :row} (set (keys snapshot)))
                  (= (:id sub) subscription) (int? position) (<= 1 position 9223372036854775807)
                  (string? parent) (re-matches #"[0-9a-f]{64}" parent)
                  (or (> position 1) (= parent (:id sub)))) :invalid-snapshot)
    (let [input (check-row sub {:prefix parent} row)]
      (a/check (= expected {:position position :prefix (:prefix input)}) :diverged)
      input)))

(defn replacement [sub expected snapshot]
  "Replace all selected totals and the cursor together. This is only
   for state consumers, never a substitute for observing every event."
  [sub expected snapshot]
  (check-plan sub)
  {:cursor expected :counts (:counts (verified-input sub expected snapshot))})

(defn seed!
  "Initialize a fresh enrolled store with a limit on appended outputs.
   Pass nil for both expected and snapshot to start at zero. Otherwise
   use an independently authenticated cursor. Exact retries are safe."
  [out token sub expected snapshot limit]
  (check-plan sub)
  (a/check (and (int? limit) (<= 1 limit 100000000)) :invalid-limit)
  (a/check (store/durable? (:store out)) :durability-unavailable)
  (let [stream (:stream sub)
        input (when-not (and (nil? expected) (nil? snapshot)) (verified-input sub expected snapshot))
        n (get expected :position 0)
        w {:subscription (:id sub) :base n :input input :limit limit}]
    (conn/serialized! out
      (fn []
        (let [db (d/db out)
              pin (current/lookup-fields db [:replica/stream stream] [:replica/fence :subscription/window])]
          (a/check (and (map? token) (= token (:replica/fence pin))) :writer-fenced)
          (when-not (= w (:subscription/window pin))
            (a/check (and (nil? (:subscription/window pin)) (zero? (log/position db stream))) :not-empty)
            (d/transact! out [{:db/id -900000001 :replica/stream stream
                               :replica/position n :subscription/window w}]))
          (store/sync! (:store out))
          {:position n :prefix (get input :prefix (:id sub))})))))
