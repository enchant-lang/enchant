(ns datom.replica.audit
  "Independent reference for small copied histories. Never run in a writer turn."
  (:require [datom :as d] [datom.current :as current] [datom.replica.attributes :as a]))

(defn relations
  "A tag names a contribution within one cell. An observed tag stays
   withdrawn regardless of the order in which its observers arrive."
  [events]
  (let [ops (set (for [e events [s k op value _] (:ops e)]
                   [[s k] (:id e) op value]))
        parents (set (for [e events [s k _ _ seen] (:ops e) id seen]
                       [[s k] (:id e) id]))
        withdrawn (set (map (fn [[cell _ id]] [cell id]) parents))
        live (set (filter (fn [[cell id op _]]
                            (and (not= op :remove) (not (contains? withdrawn [cell id])))) ops))]
    {:operations ops :parents parents :live live}))

(defn project [p events]
  (let [{:keys [operations live] :as history} (relations events)
        grouped (group-by first live)]
    (reduce
      (fn [result cell]
        (let [tags (get grouped cell []) values (map last tags)
              policy (get (:policies p) (second cell))
              conflict (and (= policy :register) (> (count tags) 1))
              value (case policy
                      :counter (reduce + 0 values)
                      :set (vec (sort (distinct values)))
                      :register (when-not conflict (first values)))]
          (cond-> result
            conflict (update :conflicts conj cell)
            (some? value) (update :rows conj (conj cell value)))))
      (assoc history :conflicts #{} :rows #{}) (set (map first operations)))))

;; An intact projection alone cannot certify a restore. A corrupt live tag
;; changes the NEXT edit, while a corrupt withdrawal changes a DBSP consumer.
;; Keep live contributions by tag for sets and registers. Counter edits
;; cannot withdraw a tag, so a running sum suffices after deduplication.
(defn- visible [policy tags]
  (when (some? tags)
    (case policy
      :counter tags
      :register (when (= 1 (count tags)) (first (vals tags)))
      :set (vec (sort (set (vals tags)))))))

(defn- step [p prior id [cells changes] [s k op x seen]]
  (let [key [s k] policy (get (:policies p) k)
        tags (get cells key)
        updated (if (= :add op) (+ (or tags 0) x)
                  (let [remaining (reduce dissoc (or tags {}) seen)]
                    (if (= :remove op) remaining (assoc remaining id x))))
        before (visible policy tags) after (visible policy updated)]
    ;; Concurrent edits may both observe a tag already retired here.
    (doseq [parent seen]
      (a/check (some (fn [[subject attr action value]]
                       (and (= s subject) (= k attr)
                            (if (= :register policy) (= :put action)
                              (and (= :insert action) (= x value)))))
                     (:ops (get prior parent))) :missing-parent))
    [(assoc cells key updated)
     (if (= before after) changes
       (cond-> changes
         (some? before) (conj [-1 key before])
         (some? after) (conj [1 key after])))]))

(defn- check-state! [db p [[s k] tags]]
  (let [key (a/digest [(:version p) s k])
        ref [:sync/cell key]
        row (d/entity db ref)
        fields [:sync/state :sync/value]
        projected (current/lookup-fields db ref fields)
        policy (get (:policies p) k)
        expected (case policy
                   :register tags
                   :counter (visible policy tags)
                   :set (reduce (fn [m [id v]] (assoc m v (conj (get m v #{}) id))) {} tags))]
    (a/check (and (= s (:sync/subject row)) (= k (:sync/attr row))
                  (= (select-keys row fields) (select-keys projected fields))
                  (ec.lang.compare/= expected (:sync/state row))
                  (= (visible policy tags) (:sync/value row))) :projection-mismatch)))

(defn- verified-events [db p]
  (let [{:keys [high prefix]} (a/head db p)]
    (a/check (and (int? high) (<= 0 high 4096)) :audit-limit)
    (loop [i 1 chain (:version p) prior {} cells {} events []]
      (if (> i high)
        (do
          ;; A dangling unique key can redirect the next upsert even if no
          ;; visible row currently refers to it. This copy holds one scope.
          (a/check (= prefix chain) :history-mismatch)
          (doseq [attr [:sync/edit :sync/id :sync/slot]]
            (a/check (= high (count (d/datoms db :aevt attr))) :history-mismatch))
          (a/check (= (count cells) (count (d/datoms db :aevt :sync/cell))) :projection-mismatch)
          (doseq [cell cells] (check-state! db p cell))
          events)
        (let [row (a/entry db p i)
              e (a/validate! p (:sync/edit row))
              id (:id e) next (a/digest [chain id])]
          (a/check (and (= id (:sync/id row)) (not (contains? prior id))
                        (= next (:sync/prefix row))) :history-mismatch)
          (when-let [parent (:after e)]
            (a/check (contains? prior parent) :missing-parent))
          (let [[updated changes] (reduce (partial step p prior id) [cells []] (:ops e))]
            (a/check (ec.lang.compare/= changes (:sync/change row)) :change-mismatch)
            (recur (inc i) next (assoc prior id e) updated (conj events e))))))))

(defn compare-cut
  "Full independent recomputation for a private, isolated audit copy.
   The data query includes every materialized cell and catches stray rows."
  [db p]
  (let [events (verified-events db p)
        expected (project p events)
        rows (d/q '[:find ?s ?k ?v :where [?e :sync/subject ?s] [?e :sync/attr ?k]
                                           [?e :sync/value ?v]] db)
        cells (d/q '[:find ?s ?k :where [?e :sync/subject ?s] [?e :sync/attr ?k]] db)
        conflicting (set (filter (fn [[s k]] (= :conflict (:status (a/inspect db p s k)))) cells))]
    (a/check (and (= cells (set (map first (:operations expected))))
                  (= rows (:rows expected)) (= conflicting (:conflicts expected))) :projection-mismatch)
    expected))

(defn replay-copy!
  "Rehearse an additive schema change against one immutable source cut.
   Use a separate, unpublished destination. Exact prefix retries are safe."
  [source from destination to]
  (let [n (:high (a/head source from))
        snapshot (a/snapshot! destination to) existing (:high (a/head snapshot to))]
    (a/check (and (<= existing n 4096) (or (not (:causal from)) (:causal to))
                  (every? (fn [[k kind]] (= kind (get (:policies to) k))) (:policies from)))
             :incompatible-copy)
    (let [reference (compare-cut source from)
          _ (compare-cut snapshot to)]
      (loop [i 1 ids {}]
        (if (> i n)
          (let [result (compare-cut (a/snapshot! destination to) to)]
            (a/check (= (select-keys reference [:rows :conflicts])
                        (select-keys result [:rows :conflicts])) :copy-mismatch)
            {:through n :rewritten (- n existing)})
          (let [original (:sync/edit (a/entry source from i))
                mapped (mapv (fn [[s k op v seen]]
                               (a/check (every? #(contains? ids %) seen) :missing-parent)
                               [s k op v (vec (sort (map #(get ids %) seen)))]) (:ops original))
                after (when-let [parent (:after original)]
                        (a/check (contains? ids parent) :missing-parent)
                        (get ids parent))
                e (a/envelope to (:nonce original) mapped after)]
            (if (<= i existing)
              (a/check (= e (:sync/edit (a/entry snapshot to i))) :divergent-copy)
              (a/accept! destination to e))
            (recur (inc i) (assoc ids (:id original) (:id e)))))))))
