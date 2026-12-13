(ns ec.reactive.living-image-and-lenses-test
  (:require [ec.data.history :as img]))

;; 1. Bitemporal living image time-travel & zero-impact speculative branching
(let [i0 (img/new-image)
      t1 (img/transact i0 [[:add :realm/app :rev 1] [:add :room/1 :price-mad 1200]])
      t2 (img/transact (:image t1) [[:add :realm/app :rev 2]])
      i2 (:image t2)
      fork (img/branch-from i2 1)
      tf (img/transact fork [[:add :realm/app :rev 99]])]
  (assert (= (get-in (img/as-of i2 1) [:realm/app :rev]) 1))
  (assert (= (get-in (img/as-of i2 2) [:realm/app :rev]) 2))
  (assert (= (get-in (img/as-of (:image tf) 99) [:realm/app :rev]) 99))
  (assert (= (get-in (img/as-of i2 99) [:realm/app :rev]) 2)))

;; 2. Bidirectional editable projection with provenance putback
(let [entity {:db/id :room/1 :price-mad 1200}
      view (img/project-editable
             entity :price-mad
             (fn [mad] (quot mad 10))
             (fn [eur] (* eur 10))
             (fn [eur] (>= eur 0)))
      good (img/putback view 150)
      bad  (img/putback view -10)]
  (assert (= (:value view) 120))
  (assert (= (:ok good) true))
  (assert (= (:tx good) [[:add :room/1 :price-mad 1500]]))
  (assert (= (:error bad) :invariant-violation)))

:ok
