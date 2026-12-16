(ns test.ec.compiler.certificate-weights
  (:require [logic.proof :as proof] [logic.proof.term :as t]
            [logic.proof.query :as q] [logic.proof.certificate :as cert]))

;; Both rows must have the same positive multiplier to cancel x.
;; Construct 2^4096 independently as 64 words of 64 bits each.
(let [x (t/variable "x" t/Int)
      problem (q/prove (t/le x (t/int 3)) {:assumptions [(t/le x (t/int 2))]})
      original (:certificate (proof/produce problem))
      limit (reduce * 1 (repeat 64 18446744073709551616))
      check (fn [a b]
              (cert/check problem
                (assoc-in original [:proof :yes :no :weights] [[0 a] [1 b]])))]
  (when-not (= :linear (get-in original [:proof :yes :no :rule]))
    (throw "Expected an arithmetic leaf"))
  (doseq [n [1 18446744073709551616 (dec limit)]]
    (when-not (= :checked (:status (check n n)))
      (throw "Valid exact weights rejected")))
  (doseq [n [-1 0 limit (inc limit)]]
    (when-not (= "proof.certificate: weights must be positive bounded integers"
                 (:reason (check n n)))
      (throw "Expected a weight range rejection")))
  (when-not (= :rejected (:status (check (dec limit) (- limit 2))))
    (throw "Uncancelled integer variable")))
