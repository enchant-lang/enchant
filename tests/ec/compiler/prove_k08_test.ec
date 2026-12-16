(ns test.ec.compiler.prove-k08
  "K08: Reconstruct piecewise linear polynomial obligations into logic.kernel terms
   and require mutated branch proofs to fail kernel replay."
  (:require [dev.verify.law :as law] [dev.verify.affine :as affine]
            [logic.kernel :as kernel] [datom :as d]))

(def here "test.ec.compiler.prove-k08")
(defn my-max [a b] (if (<= a b) b a))
(defn max-bounds [a b] (and (>= (my-max a b) a) (>= (my-max a b) b)))

(let [linear-base (ec.data.bytes/gunzip (File/read! "tests/fixtures/lean/linear.ndjson.gz"))
      kconn (law/open nil)]
  (try
    (let [k1 (affine/check-polynomial here "max-bounds" {:conn kconn :linear-base linear-base})
          k2 (affine/check-polynomial here "max-bounds" {:conn kconn :linear-base linear-base})
          blocked (affine/check-polynomial here "max-bounds" {:conn kconn :linear-base linear-base :policy {}})
          model (:model k1)
          branches (:branches model)]
      (assert (= :conditional (:status k1)))
      (assert (= :polynomial-branch-kernel (:method k1)))
      (assert (= :checked (:status model)))
      (assert (pos? branches))
      (assert (= (+ 744 branches) (:checked model)))
      (assert (= [["propext"]] (:axioms model)))
      (assert (= :miss (:cache k1)))
      (assert (= :memory (:cache k2)))
      (assert (= :unknown (:status blocked)))
      (assert (= :axiom (:reason blocked))))
    (finally (d/close! kconn))))
