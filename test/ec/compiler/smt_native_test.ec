(ns test.ec.compiler.smt-native-test
  (:require [ec.dev.check.verify.solver :as smt]))

(assert (= [:sat :unsat :unknown :unknown :unknown]
           (mapv smt/parse-z3-status ["sat\n(model)" "unsat\n" "satellite" "unsatisfied" ""])))

(let [present (smt/z3-available?)
      safe (smt/prove-linear-bound "sum" "x" 1 2 -3 4 5 -14 22)
      repeat-safe (smt/prove-linear-bound "sum" "x" 1 2 -3 4 5 -14 22)
      under (smt/prove-linear-bound "sum" "x" 1 2 -3 4 5 -13 22)
      over (smt/prove-linear-bound "sum" "x" 1 2 -3 4 5 -14 21)]
  (assert (= [true false false] (mapv :proved [safe under over])))
  (assert (:cached? repeat-safe))
  (assert (= (if present [:unsat :sat :sat] [:offline :offline :offline])
             (mapv :smt-status [safe under over]))))

(when (smt/z3-available?)
  (let [script (smt/emit-smt2 {"x" :Int} [["<" "x" 4] [">" "x" 7]])
        r (smt/run-smt2-cached script)]
    (assert (= [:z3 0 :unsat] (mapv r [:backend :exit :status])))
    (assert (= "unsat" (ec.str/trim (:raw r))))
    (assert (:cached? (smt/run-smt2-cached script))))
  ;; A solver can print a valid status before encountering an error.
  (dotimes [_ 2]
    (let [r (smt/run-smt2-cached "(check-sat)\n(assert undeclared_symbol)\n")]
      (assert (= :z3 (:backend r)))
      (assert (not= 0 (:exit r)))
      (assert (= :unknown (:status r)))
      (assert (false? (:cached? r))))))
