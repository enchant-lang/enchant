(ns test.ec.compiler.tier15-inlining-and-tune-test
  (:require [ec.runtime.compiler.tune :as tune]))

;; ============================================================================
;; Frontier 9 Production Test:
;;   1) Tier-1.5 Epoch-Guarded Speculative Inlining of pure leaf `defn`s
;;      inside hot loops + instant hot-reload (`v1 -> v2`) invalidation!
;;   2) Proof-bounded differentiable systems tuning (`ec.runtime.compiler.tune`) via AVX2 AD ->
;;      trusted proof kernel -> native x86_64 `GenPinnedConstant` hot-pinning!
;; ============================================================================

(defn score-step [x w]
  (+ (* x w) 1))

(defn batch-score [n w]
  (loop [i 0 acc 0]
    (if (< i n)
      (recur (+ i 1) (+ acc (score-step i w)))
      acc)))

;; 1. Warm up `batch-score` across 80 calls -> triggers Tier-1.5 speculative inlining of `score-step`!
(ec.runtime.compiler.jit/reset-tier-stats!)
(let [results  (mapv (fn [k] (batch-score 10 k)) (range 80))
      ;; sum_{i=0..9} (i*k + 1) = 45*k + 10
      expected (mapv (fn [k] (+ (* 45 k) 10)) (range 80))
      st       (ec.runtime.compiler.jit/tier-stats)]
  (assert (= results expected) "inlined batch-score must be bit-exact")
  (assert (>= (:inlined-fns st) 1) "batch-score must speculatively inline score-step with epoch guard")
  (assert (>= (:jit-calls st) 16)))

;; 2. Live Hot-Reload v1 -> v2: redefine `score-step` and verify caller immediately picks up v2!
(defn score-step [x w]
  (+ (* x w) 10))

;; sum_{i=0..9} (i*2 + 10) = 90 + 100 = 190
(assert (= (batch-score 10 2) 190) "hot-reloading score-step must invalidate Tier-1.5 & return exact v2")

;; 3. Proof-bounded differentiable systems tuning (`ec.runtime.compiler.tune`)
(let [t  (tune/create-tunable! "batch-window" 16 8 256)
      _  (assert (= (tune/read-pinned t) 16))
      r1 (tune/tune-toward! t 64 0.15 20)]
  (assert (= (:ok r1) true))
  (assert (= (:proved r1) true))
  (assert (= (:value r1) 64))
  (assert (= (tune/read-pinned t) 64))
  ;; Attempting to tune toward an out-of-bounds target (9999) clamps safely inside [8, 256]!
  (let [r2 (tune/tune-toward! t 9999 0.25 30)]
    (assert (= (:ok r2) true))
    (assert (= (:value r2) 256) "safety clamp + proof kernel must cap parameter at 256")
    (assert (= (tune/read-pinned t) 256))
    (println "ALL tier15_inlining_and_tune_test checks passed!"
             {:jit (ec.runtime.compiler.jit/tier-stats) :tuned-gen (:gen r2)})))
