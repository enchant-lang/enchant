(ns ec.datom.transaction-reader-test
  (:require [datom :as d] [datom.change.current :as current] [datom.tx :as tx]
            [datom.index :as index]))

;; Compare stored keys to the original independent per-component construction.
(doseq [value [42 "x\u0000y" :a/b [1 2 3] {:nested [1 "test"]} -2.5 true false]
        op [true false]
        kind [:eavt :aevt :avet :vaet]]
  (let [fact [91 :sample/value value 610 op]
        reference (apply index/key-prefix kind (index/index-components kind fact))]
    (assert (zero? (ec.data.bytes/compare reference (index/key-for kind fact))))))

(def schema [{:db/ident :example/x :db/valueType :db.type/long :db/index true}
             {:db/ident :example/y :db/valueType :db.type/long :db/index true
              :db/cardinality :db.cardinality/many}])

;; Use a reader that always goes back to history as the reference. Repeated
;; adds, retractions and moves must see their own pending edits in order.
(let [c (d/connect schema) s (:store c) sch (d/schema c)
      history (fn [e a] (current/from-history (index/scan s :eavt e a)))
      counter (atom {}) read-pair current/read-pair]
  (try
    (with-redefs [current/read-pair (fn [store e a marker read]
                                     (swap! counter update [e a] (fn [n] (inc (or n 0))))
                                     (read-pair store e a marker read))]
      (d/transact! c [[:db/add 9001 :example/x 1] [:db/add 9001 :example/x 2]
                      [:db/add 9001 :example/y 1] [:db/add 9001 :example/y 2]]))
    (assert (= 1 (get @counter [9001 :example/x]) (get @counter [9001 :example/y])))
    (let [prior (d/db c)]
      (dotimes [i 64]
        (let [x (mod i 5) y (mod (+ 1 i) 5)
              ops [[:db/add 9001 :example/x x] [:db/add 9001 :example/x y]
                   [:db/retract 9001 :example/y x] [:db/add 9001 :example/y y]
                   [:db/add 9002 :example/y x] [:db/retract 9002 :example/y x]]
              reader (current/transaction-reader s)
              expected (tx/realize-with-reader history sch 5000 ops)
              actual (tx/realize-with-reader reader sch 5000 ops)]
          (assert (= expected actual))
          (assert (= (current/projection-ops s sch expected 5000 (fn [e a] (current/values s e a)))
                     (current/projection-ops s sch actual 5000 reader)))
          (d/transact! c ops)
          (doseq [e [9001 9002] a [:example/x :example/y]]
            (assert (= (set (history e a)) (set (current/values s e a)))))))
      (assert (= 2 (:example/x (d/entity prior 9001)))))
    (finally (d/close! c))))
