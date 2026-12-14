(ns data.sorted-batch-test
  (:require [ec.data.sorted :as s] [ec.data.sorted.batch :as b] [ec.data.durable :as d]))
(defn key-at [i] (ec.data.bytes/pack [:u32 i]))
(defn updates [n offset]
  (mapv (fn [i] [(key-at (mod (+ (* 3571 i) offset) 5003)) (+ i offset)]) (range n)))
(defn walk [t rev]
  (let [out (volatile! (transient []))]
    (s/visit t nil nil rev (fn [k v] (vswap! out conj! [k v]) true))
    (persistent! @out)))
(loop [one s/empty-tree many s/empty-tree
       todo [(updates 4200 0) (updates 73 89) (updates 400 397) (updates 31 11)]]
  (when (seq todo)
    (let [edits (first todo)
          left (reduce (fn [tree [k v]] (s/put tree k v)) one edits)
          right (b/put-batch many edits)]
      (assert (= (walk left false) (walk right false)))
      (assert (= (walk left true) (walk right true)))
      (assert (= (walk one false) (walk many false)))
      (recur left right (rest todo)))))
(def dir (str (ec.sys/tmp-dir) "/sorted-test-" (ec.sys/pid) "-" (ec.sys/unique-id)))
(try
  (let [h (d/open dir)
        writes (mapv (fn [i] [:put (str (mod i 129)) (str i)]) (range 4100))
        edits (into writes [[:delete "7"] [:put (ec.data.bytes/part "7" 0 1) "last"]
                            [:delete "3"]])]
    (try
      (assert (= (count edits) (d/commit! h edits)))
      (assert (= "last" (d/get h "7")))
      (assert (= 128 (count (d/range h nil nil))))
      (finally (d/close h))))
  (let [h (d/open dir)]
    (try
      (assert (= "last" (d/get h "7")))
      (assert (nil? (d/get h "3")))
      (assert (= "4099" (d/get h (str (mod 4099 129)))))
      (assert (= 128 (count (d/range h nil nil))))
      (finally (d/close h))))
  (finally (ec.io.fs/rm-rf dir)))
