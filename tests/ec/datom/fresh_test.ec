(ns ec.datom.fresh-test (:require [datom.tx :as tx] [datom.change.current :as cur] [datom.store.file :as file]))
(let [a [:db/add 1001 :tests/v 1]
      b [:db/add 1002 :tests/v 1]
      c [:db/add 1001 :tests/v 1.0]
      realize (fn [ops] (tx/realize-fresh 55 ops))]
  (assert (= [] (realize [])))
  (assert (= 3 (count (realize [a b c]))))
  (assert (= (realize [b c a]) (realize [a b c a])))
  (assert (= (realize [c b a]) (realize [a b c b a]))))

;; Resolve the transaction alias before grouping. The report keeps the
;; last occurrence, and the projection sees only the surviving assertions.
(let [ops [[:db/add :db/current-tx :tests/a "x"]
           [:db/add 1 :tests/b [1 2]]
           [:db/add 55 :tests/a "y"]
           [:db/add 55 :tests/a "x"]
           [:db/add 1 :tests/b [1 2]]]
      expected [[55 :tests/a "y" 55 true] [55 :tests/a "x" 55 true]
                [1 :tests/b [1 2] 55 true]]
      [ds grouped] (tx/fresh-groups 55 ops)]
  (assert (= expected ds))
  (assert (= grouped (cur/by-pair expected))))

;; No repeated pair is required to trigger input checks.
(doseq [op [[:db/retract 8 :tests/a 1] [:db/add -1 :tests/a 1]
            [:db/add "8" :tests/a 1] [:db/add 8 :tests/a (file/file "data")]]]
  (assert (= op (try (tx/fresh-groups 55 [op]) nil (catch e (:op (ex-data e)))))))
