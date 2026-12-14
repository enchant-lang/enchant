(ns ec.datom.fresh-test (:require [datom.tx :as tx]))
(let [a [:db/add 1001 :test/v 1]
      b [:db/add 1002 :test/v 1]
      c [:db/add 1001 :test/v 1.0]
      realize (fn [ops] (tx/realize-fresh 55 ops))]
  (assert (= [] (realize [])))
  (assert (= 3 (count (realize [a b c]))))
  (assert (= (realize [b c a]) (realize [a b c a])))
  (assert (= (realize [c b a]) (realize [a b c b a]))))
