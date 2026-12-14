(ns datom.dbsp.subscription
  "Private selected counts over replaceable grouped workers. The host
   retains the output log and authorizes disclosure separately."
  (:require [datom :as d] [datom.current :as current] [datom.dbsp.grouped :as g]
            [datom.replica.apply :as log] [datom.replica.attributes :as a]
            [datom.replica.repair :as repair]))

(def schema log/schema)

(defn plan [q stream groups]
  (a/check (and (a/label? stream) (vector? groups) (<= 1 (count groups) 256)
                (every? string? groups) (= (count groups) (count (distinct groups)))
                (<= (ec.data.bytes/size (ec.data.bytes/term-encode groups)) 65536)
                (= q (g/plan (:policy q) (:stream q) (:link q) (:group q)))) :invalid-subscription)
  (let [keys (vec (sort groups))]
    {:query q :stream stream :groups keys
     :id (a/digest ["counts.v1" (:id q) stream keys])}))

(defn- check-plan [sub]
  (a/check (= sub (plan (:query sub) (:stream sub) (:groups sub))) :invalid-subscription))

(defn- record-at [db sub i]
  (when (pos? i)
    (let [op (str (:stream sub) "/" i)
          row (d/entity db [:replica/operation op])
          entry (:replica/entry row)]
      (a/check (and (= "counts.v1" (:command entry)) (= i (:position entry))
                    (= (:id sub) (get-in entry [:input :subscription]))) :wrong-subscription)
      {:input (:input entry) :changes (get-in row [:replica/result :result :changes])})))

(defn- difference [groups before after]
  (reduce (fn [m k]
            (let [delta (- (get after k) (get before k 0))]
              (if (zero? delta) m (assoc m k delta)))) {} groups))

(defn- check-coverage! [db p prior through via]
  (when prior
    (a/check (<= (:high prior) (:high through)) :behind)
    ;; The caller has verified through already. Directly comparable
    ;; prefixes need no transport receipt, including exact retries.
    (when (and (not= prior through)
               (not= (:prefix prior) (a/prefix-at db p (:high prior))))
      (a/check via :diverged)
      (a/check (and (vector? via) (= 2 (count via))) :invalid-member)
      (repair/check-receipt! db p (first via) (second via) prior (:high through)))))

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
        _ (check-coverage! basis p before through via)
        changes (difference groups (:counts last-input) counts)]
    (when (= (:high before) (:high through))
      (a/check (empty? changes) :diverged))
    {:position n :previous last-input :through through :counts counts :changes changes}))

(defn ready!
  "Check the replacement before fencing the active worker. Pass the
   returned position and current token to log/handoff! so a newer
   publication invalidates the preparation."
  [out token sub source view floor via]
  (:position (sample! out token sub source view floor via)))

(defn- append! [out token sub n previous through counts changes]
  (let [parent (get previous :prefix (:id sub))
        prefix (a/digest [parent (:high through) (:prefix through) (mapv counts (:groups sub))])
        input {:subscription (:id sub) :parent parent :prefix prefix :through through :counts counts}
        entry {:stream (:stream sub) :position (inc n) :id (str (inc n)) :command "counts.v1" :input input}]
    (:position
      (log/apply! out entry
        (fn [prior _ _]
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

(defn- check-row [sub previous row]
  (a/check (and (vector? row) (= 4 (count row))) :invalid-row)
  (let [[high hash totals prefix] row
        old (:through previous)
        parent (get previous :prefix (:id sub))]
    (a/check (and (int? high) (<= 0 high 100000000)
                  (string? hash) (re-matches #"[0-9a-f]{64}" hash)
                  (vector? totals) (= (count totals) (count (:groups sub)))
                  (every? #(and (int? %) (<= 0 % 6400000000)) totals)
                  ;; At most 64 links per source edit, each supporting
                  ;; at most one selected group.
                  (<= (reduce + 0 totals) (* 64 high))
                  (or (pos? high) (= hash (get-in sub [:query :policy :version])))
                  (= prefix (a/digest [parent high hash totals]))) :invalid-row)
    (let [through {:high high :prefix hash} counts (zipmap (:groups sub) totals)]
      (when old
        (a/check (and (not= old through) (<= (:high old) high)
                      (or (< (:high old) high) (= (:counts previous) counts))) :diverged))
      {:subscription (:id sub) :parent parent :prefix prefix :through through :counts counts})))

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
  (let [start (if (nil? after) (:id sub) (check-cursor db sub after))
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
