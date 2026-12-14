(ns datom.replica.audit
  "Independent reference for small copied histories. Never run in a writer turn."
  (:require [datom :as d] [datom.replica.attributes :as a]))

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

(defn compare-cut
  "Full independent recomputation for a private, isolated audit copy.
   The data query includes every materialized cell and catches stray rows."
  [db p]
  (let [high (:high (a/head db p))]
    (a/check (<= high 4096) :audit-limit)
    (let [events (mapv #(:sync/edit (a/entry db p %)) (range 1 (inc high)))
          expected (project p events)
          rows (d/q '[:find ?s ?k ?v :where [?e :sync/subject ?s] [?e :sync/attr ?k]
                                             [?e :sync/value ?v]] db)
          cells (d/q '[:find ?s ?k :where [?e :sync/subject ?s] [?e :sync/attr ?k]] db)
          conflicting (set (filter (fn [[s k]] (= :conflict (:status (a/inspect db p s k)))) cells))]
      (reduce (fn [seen e]
                (a/validate! p e)
                (when-let [parent (:after e)]
                  (a/check (contains? seen parent) :missing-parent))
                (conj seen (:id e))) #{} events)
      (a/check (and (= high (count (set (map :id events))))
                    (= cells (set (map first (:operations expected))))
                    (= rows (:rows expected)) (= conflicting (:conflicts expected))) :projection-mismatch)
      expected)))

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
