;; tests/ec/datom/codec_datalog_test.ec — value-codec wire shapes and the
;; Enchant Datalog kernel.
(ns ec.datom.codec-datalog-test
  (:require [datom.codec.value :as vc]
            [compiler.datalog :as dl]))

(defrecord Pt [x y])

(let [rt (fn [v] (vc/decode-slot (vc/encode-slot v)))
      r (rt (->Pt 1 [2 3]))
      sm (rt {:m (sorted-map "b" 2 "a" 1 "c" 3)})
      ss (rt [(sorted-set 3 1 2)])]
  (assert (record? r) "record survives the any-term lane")
  (assert (instance? Pt r) "record keeps its type")
  (assert (= [1 [2 3]] [(:x r) (:y r)]))
  (assert (sorted-map? (:m sm)) "sorted-map survives")
  (assert (= ["a" "b" "c"] (vec (keys (:m sm)))) "sorted-map keeps its order")
  (assert (sorted-set? (first ss)) "sorted-set survives")
  (assert (= [1 2 3] (vec (first ss))))
  (assert (= [1 :a/b "x" 2 true] (rt [1 :a/b "x" 2 true])) "datom lane"))

;; Transitive closure of a chain 1..6: n(n-1)/2 pairs. Predicate 1 = edge,
;; 2 = path; path(x,y) :- edge(x,y). path(x,z) :- edge(x,y), path(y,z).
(let [v dl/var-term
      edge (dl/edb-relation 1 2 (mapv (fn [i] [i (inc i)]) (range 1 6)))
      rules [(dl/rule (dl/atom 2 [(v 0) (v 1)]) [(dl/atom-item (dl/atom 1 [(v 0) (v 1)]))])
             (dl/rule (dl/atom 2 [(v 0) (v 2)]) [(dl/atom-item (dl/atom 1 [(v 0) (v 1)]))
                                                 (dl/atom-item (dl/atom 2 [(v 1) (v 2)]))])]
      all (dl/tuples (dl/eval rules [2] [edge] 2 2))
      from3 (dl/tuples (dl/eval-magic rules [2] [edge] 2 3))]
  (assert (= 15 (count all)) "closure size")
  (assert (= all (vec (for [i (range 1 7) j (range (inc i) 7)] [i j]))) "closure rows, ascending")
  (assert (= [[3 4] [3 5] [3 6]] from3) "seeded rows"))

;; A computed comparison filters: big(x) :- edge(x,y), y > 4.
(let [v dl/var-term
      edge (dl/edb-relation 1 2 [[1 2] [2 5] [3 6]])
      rules [(dl/rule (dl/atom 3 [(v 0)])
                      [(dl/atom-item (dl/atom 1 [(v 0) (v 1)]))
                       (dl/computed-item :> [(v 1) (dl/const-term 4)] (dl/const-term 1))])]]
  (assert (= [[2] [3]] (dl/tuples (dl/eval rules [3] [edge] 3 2))) "comparison filter"))

;; Keyword text is read with or without its leading `:` — stores hold both.
(let [d (vc/encode-datom [7 :item/code :k/v 9 true])
      bare (ec.data.bytes/from-iolist
             (list (ec.str/binary-part d 0 18)
                   (ec.data.bytes/from-iolist (list 9))
                   "item/code"
                   (ec.data.bytes/from-iolist (list 4))
                   "k/v"))]
  (assert (= [7 :item/code :k/v 9 true] (vc/decode-slot d)) "colon spelling")
  (assert (= [7 :item/code :k/v 9 true] (vc/decode-slot bare)) "bare spelling"))

(println "codec + datalog: ok")

;; Plain current-value rows must remain byte compatible with the original
;; recursive map encoder, including values on either side of the probe limit.
(doseq [n [0 1 7 8 9 32]
        xs [(mapv identity (range n)) ["value" :db/doc 1]
            [(->Pt 3 4)] [(sorted-map :k 3)] [(sorted-set 3 1)]]]
  (let [row {:epoch 123 :basis 456 :values xs}
        bytes (vc/term->bytes row)
        decoded (:values (vc/bytes->term bytes))]
    (assert (= (ec.data.bytes/term-encode (vc/wire-map row)) bytes))
    (assert (= xs decoded))
    (doseq [pred [record? sorted-map? sorted-set?]]
      (assert (= (pred (first xs)) (pred (first decoded)))))))
