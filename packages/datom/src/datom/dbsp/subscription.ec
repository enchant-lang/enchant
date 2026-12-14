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

(defn advance!
  "Sample one private materialization. Pass the saved handoff token for
   the output log, required edit IDs, and nil for a common order. When
   order differs, via is the old source [name epoch] whose repair receipt covers the cut."
  [out token sub source view floor via]
  (let [{:keys [position previous counts through changes]} (sample! out token sub source view floor via)
        {:keys [stream groups]} sub
        n position last-input previous]
    (if (= (:through last-input) through)
      n
      (let [parent (get last-input :prefix (:id sub))
            prefix (a/digest [parent (:high through) (:prefix through) (mapv counts groups)])
            input {:subscription (:id sub) :parent parent :prefix prefix :through through :counts counts}
            entry {:stream stream :position (inc n) :id (str (inc n)) :command "counts.v1" :input input}]
        (:position
          (log/apply! out entry
            (fn [prior _ _]
              (a/check (= last-input (:input (record-at prior sub n))) :diverged)
              {:tx [] :result {:changes changes}}) token))))))

(defn next-change!
  "Replay a signed net change. Commit its cursor with the consumer's
   answer. An empty change can still advance the verified input cut."
  [out sub after]
  (check-plan sub)
  (let [n (if (nil? after) 0 (:position after))
        stream (:stream sub)
        db (log/committed-db! out stream n)
        prefix (if (zero? n) (:id sub) (get-in (record-at db sub n) [:input :prefix]))]
    (when (some? after)
      (a/check (= after {:position n :prefix prefix}) :diverged))
    (when (< n (log/position db stream))
      (let [{:keys [input changes]} (record-at db sub (inc n))]
        (a/check (and (= prefix (:parent input)) (map? changes)) :diverged)
        {:cursor {:position (inc n) :prefix (:prefix input)} :changes changes}))))
