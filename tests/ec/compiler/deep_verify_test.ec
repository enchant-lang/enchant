(ns test.ec.compiler.deep-verify-test)

;; ============================================================================
;; Deep Formal Verification Target Suite (`ec verify --deep`):
;;   - Bounded accumulator loops (IC3/PDR i48 non-overflow + AARA heap bound)
;;   - Guarded division (proven safe, zero concolic witnesses)
;;   - Linear QTT parameters (eligible for zero-branch Perceus FBIP)
;; ============================================================================

(defn bounded-counter-sum []
  (loop [i 0 acc 0]
    (if (< i 500)
      (recur (+ i 1) (+ acc 3))
      acc)))

(defn safe-ratio [num denom]
  (if (> denom 0)
    (/ num denom)
    0))

(defn linear-double [x]
  (* x 2))

(assert (= (bounded-counter-sum) 1500))
(assert (= (safe-ratio 100 4) 25))
(assert (= (safe-ratio 100 0) 0))
(assert (= (linear-double 21) 42))

(println "ALL deep_verify_test checks passed!")
