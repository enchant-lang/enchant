(ns ec.data.sorted.batch
  "Bounded batch operations for ec.data.sorted trees."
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

;; A read of the separators costs one search per child. When a batch
;; has many keys per child, split the sorted incoming keys instead of
;; searching for each edit. Fall back to routing individual keys when
;; the remaining edits are sparse. Equality goes to the right child.
(defn- replace-sorted [lo node values ks]
  (let [seps (:ks node) children (:cs node)]
    (if (or (:leaf? node) (< (count ks) (* 3 (count children))))
      (replace-run lo node (mapv (fn [k] [k (get values k)]) ks))
      (loop [i 0 start 0 out []]
        (if (= i (count children))
          (parent-run out)
          (let [end (if (= i (count seps)) (count ks) (tree/lower-index ks (nth seps i)))
                fence (if (zero? i) lo (nth seps (dec i)))
                child (nth children i)]
            (if (= start end)
              (recur (inc i) end (conj out [fence child]))
              (recur (inc i) end
                     (into out (replace-sorted fence child values (subvec ks start end)))))))))))

(defn- replacements [tree edits]
  (if (or (:leaf? tree) (< (count edits) 256))
    (replace-run nil tree edits)
    ;; Retain the final edit for each key before sorting. The WAL still
    ;; records all edits in their original order.
    (let [values (into {} edits)]
      (replace-sorted nil tree values (vec (sort (keys values)))))))

(defn put-batch
  "For normalized durable byte buffers only. Apply ordered [key value] edits. Latest value wins for byte-equal keys.
   Rebuild affected leaves once and retain the other subtrees."
  [tree edits]
  (if (< (count edits) 64)
    (reduce (fn [t [k v]] (tree/put t k v)) tree edits)
    (loop [nodes (replacements tree edits)]
      (if (= 1 (count nodes)) (second (first nodes))
        (recur (parent-run nodes))))))

(defn count-through
  "Count live entries from a positioned forward cursor through hi.
   Skip tombstones. Advance the cursor only between leaves and stop
   before looking at any key after the limit."
  [start hi limit tomb]
  (loop [cursor start n 0]
    (if-not cursor
      n
      (let [leaf (peek (:ns cursor)) ks (:ks leaf) vs (:vs leaf)
            end (count ks)
            result (loop [i (peek (:is cursor)) total n]
                     (cond
                       (>= total limit) total
                       (= i end) [:more total]
                       (and (some? hi) (pos? (tree/cmp (nth ks i) hi))) total
                       :else (recur (inc i) (if (= tomb (nth vs i)) total (inc total)))))]
        (if (vector? result)
          (let [last-pos (conj (pop (:is cursor)) (dec end))]
            (recur (tree/advance (assoc cursor :is last-pos) true) (second result)))
          result)))))
