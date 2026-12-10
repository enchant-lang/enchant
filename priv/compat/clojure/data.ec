;; Pure-Enchant `clojure.data` implementation.
;; Portable structural diff matching Clojure's `clojure.data/diff`.

(ns clojure.data
  (:require [clojure.set :as set]))

(defn equality-partition
  "Implementation detail. Subject to change."
  [x]
  (cond
    (nil? x) :atom
    (set? x) :set
    (map? x) :map
    (sequential? x) :sequential
    :else :atom))

(declare diff)

(defn- atom-diff [a b]
  (if (= a b)
    [nil nil a]
    [a b nil]))

(defn- vectorize [m]
  (when (seq m)
    (reduce (fn [result [k v]] (assoc result k v))
            (vec (repeat (apply max (map inc (keys m))) nil))
            m)))

(defn- diff-associative-key [a b k]
  (let [va (get a k)
        vb (get b k)
        [a* b* ab] (diff va vb)
        in-a (contains? a k)
        in-b (contains? b k)
        same (and in-a in-b (or (not (nil? ab))
                                (and (nil? va) (nil? vb))))]
    [(when (and in-a (or (not (nil? a*)) (not same))) {k a*})
     (when (and in-b (or (not (nil? b*)) (not same))) {k b*})
     (when same {k ab})]))

(defn- diff-associative [a b ks]
  (reduce
    (fn [diff1 diff2]
      (doall (map merge diff1 diff2)))
    [nil nil nil]
    (map (partial diff-associative-key a b) ks)))

(defn- diff-sequential [a b]
  (let [va (vec a)
        vb (vec b)
        n (max (count va) (count vb))]
    (vec (map vectorize (diff-associative va vb (range n))))))

(defn- diff-sets [a b]
  [(not-empty (set/difference a b))
   (not-empty (set/difference b a))
   (not-empty (set/intersection a b))])

(defn diff-similar
  "Implementation detail. Subject to change."
  [a b]
  (case (equality-partition a)
    :set (diff-sets a b)
    :map (diff-associative a b (set/union (set (keys a)) (set (keys b))))
    :sequential (diff-sequential a b)
    (atom-diff a b)))

(defn diff
  "Recursively compares a and b, returning a tuple of
   [things-only-in-a things-only-in-b things-in-both].
   Comparison rules:
   * For equal a and b, return [nil nil a].
   * Maps are subdiffed where keys match and values differ.
   * Sets are never subdiffed.
   * All sequential things are treated as associative collections
     by their indexes, with results returned as vectors.
   * Everything else (including strings!) is treated as
     an atom and compared for equality."
  [a b]
  (if (= a b)
    [nil nil a]
    (if (= (equality-partition a) (equality-partition b))
      (diff-similar a b)
      (atom-diff a b))))
