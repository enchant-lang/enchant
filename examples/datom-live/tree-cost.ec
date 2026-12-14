(ns example.tree-cost
  (:require [ec.data.sorted :as tree] [ec.data.sorted.batch :as batch]))

;; Hold the starting tree fixed. Time only insertion, then compare every
;; key and value in order. A batch may split leaves at different places.
(defn now [] (ec.core.time/monotonic-time :microsecond))
(defn rows [n key-at]
  (mapv (fn [i] [(ec.data.bytes/pack [:u32 (key-at i)]) (+ 10000 i)]) (range n)))

(defn contents [t]
  (let [out (volatile! (transient []))]
    (tree/visit t nil nil false (fn [k v] (vswap! out conj! [k v]) true))
    (persistent! @out)))

(def base (batch/put-batch tree/empty-tree (rows 6144 #(* % 2))))
(defn measure [label key-at]
  (let [edits (rows 2304 key-at)
        start (now)
        single (reduce (fn [t [k v]] (tree/put t k v)) base edits)
        middle (now)
        together (batch/put-batch base edits)
        end (now)
        result (contents together)]
    (assert (= (contents single) result))
    (println label :keys (count result) :individual-us (- middle start) :batch-us (- end middle))))

(measure :append #(+ 13000 %))
(measure :interleave #(+ 1 (mod (* 3674 %) 12288)))
(measure :update #(mod (* 3674 %) 12288))
(measure :repeat #(mod % 64))
