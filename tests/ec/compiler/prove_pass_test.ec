(ns test.ec.compiler.prove-pass
  "K09 / V02-V05: Live translation validation of compiler.optimize/optimize-form-in
   on pure-integer V01 functions, including K08 kernel replay and faulty-pass rehearsals."
  (:require [dev.verify.law :as law] [dev.verify.affine :as affine] [datom :as d]))

(def here "test.ec.compiler.prove-pass")
(defn opt-fold [x] (do (+ 2 3) (if true (+ (* 2 3) x) (- x))))
(defn opt-let-piecewise [x] (let [k (+ 2 3)] (if (<= 0 x) (+ k x) (- k x))))

(let [vconn (law/open nil)
      linear-base (ec.data.bytes/gunzip (File/read! "tests/fixtures/lean/linear.ndjson.gz"))]
  (try
    (let [r1 (affine/validate-pass here "opt-fold" {:conn vconn})
          r2 (affine/validate-pass here "opt-fold" {:conn vconn})
          rp (affine/validate-pass here "opt-let-piecewise"
                                   {:conn vconn :linear-base linear-base})]
      (assert (= :conditional (:status r1)))
      (assert (= :translation-validation (:scope r1)))
      (assert (= "compiler.optimize/optimize-form-in" (:pass r1)))
      (assert (true? (:changed? r1)))
      (assert (= :miss (:cache r1)))
      (assert (= :memory (:cache r2)))
      (assert (false? (:compiler-proof-authority r1)))
      (assert (= :conditional (:status rp)))
      (assert (= :polynomial-branch-kernel (:method rp)))
      (assert (true? (:changed? rp)))
      (assert (= :checked (get-in rp [:model :status])))
      ;; V05: Deliberately faulty compiler passes must be refuted with concrete counterexamples
      (let [bad-fold (affine/validate-pass here "opt-fold"
                                           {:pass-name "faulty/wrong-fold"
                                            :pass-fn (fn [_ _ _] '(+ 5 x))})
            bad-branch (affine/validate-pass here "opt-let-piecewise"
                                             {:pass-name "faulty/dropped-else"
                                              :pass-fn (fn [_ _ _] '(+ 5 x))})
            bad-capture (affine/validate-pass here "opt-let-piecewise"
                                              {:pass-name "faulty/captured-binder"
                                               :pass-fn (fn [_ _ _] '(if (<= 0 x) (+ x x) (- x x)))})]
        (assert (= :refuted (:status bad-fold)))
        (assert (vector? (:counterexample bad-fold)))
        (assert (= :refuted (:status bad-branch)))
        (assert (= [-1] (:counterexample bad-branch)))
        (assert (= [6 4] [(:raw-value bad-branch) (:optimized-value bad-branch)]))
        (assert (= :refuted (:status bad-capture)))
        (assert (vector? (:counterexample bad-capture)))))
    (finally (d/close! vconn))))
