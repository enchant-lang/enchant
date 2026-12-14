(ns ec.data.sorted.batch
  "Bounded batch construction for ec.data.sorted trees."
  (:require [ec.data.sorted :as tree]))

(def ^:private NODE-MAX 64)

;; Keep the original lower fence for each untouched subtree, including
;; empty leaves after deletion. A promoted sibling takes its first key.
(defn- leaf-run [lo node edits]
  (let [values (into (zipmap (:ks node) (:vs node)) edits)
        unique (vec (sort (keys values)))]
    (mapv (fn [i]
            (let [rows (subvec unique i (min (+ i NODE-MAX) (count unique)))]
              [(if (zero? i) lo (first rows))
               {:leaf? true :ks rows :vs (mapv #(get values %) rows)}]))
          (map #(* NODE-MAX %) (range (quot (+ (count unique) (dec NODE-MAX)) NODE-MAX))))))

(defn- parent-run [children]
  (mapv (fn [chunk]
          [(ffirst chunk) {:ks (mapv first (rest chunk)) :cs (mapv second chunk)}])
        (partition-all NODE-MAX children)))

(defn- replace-run [lo node edits]
  (cond
    (empty? edits) [[lo node]]
    (:leaf? node) (leaf-run lo node edits)
    :else
    (let [ks (:ks node) cs (:cs node)
          groups (group-by #(tree/upper-index ks (first %)) edits)]
      (parent-run
        (reduce (fn [out i]
                  (into out (replace-run (if (zero? i) lo (nth ks (dec i)))
                                         (nth cs i) (get groups i))))
                [] (range (count cs)))))))

(defn put-batch
  "For normalized durable byte buffers only. Apply ordered [key value] edits. Latest value wins for byte-equal keys.
   Rebuild affected leaves once and retain the other subtrees."
  [tree edits]
  (if (< (count edits) 64)
    (reduce (fn [t [k v]] (tree/put t k v)) tree edits)
    (loop [nodes (replace-run nil tree edits)]
      (if (= 1 (count nodes)) (second (first nodes))
        (recur (parent-run nodes))))))
