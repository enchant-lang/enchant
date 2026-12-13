(ns test.ec.compiler.auto-tier-jit-test
  (:require [ec.runtime.compiler.tiering :as tier]))

;; ============================================================================
;; Frontier 1 Production Test: Live 3-Tier Adaptive JIT
;;   AST (calls 1..3) -> Tier-0 Register VM (calls 4..63)
;;   -> Tier-1 Option C x86_64 Machine Code (call #64+) with inline `jo deopt`
;; ============================================================================

(defn sum-weighted [n w]
  (loop [i 0 acc 0]
    (if (< i n)
      (recur (+ i 1) (+ acc (* i w)))
      acc)))

(defn is-big? [x]
  (> x 100))

;; Must preserve Enchant/Clojure truthiness: integer 0 is TRUTHY!
(defn zero-is-truthy [x]
  (if x 1 2))

(defn mul2 [a b]
  (+ (* a b) 1))

;; 1) Warm up sum-weighted across call #1..#100 (promotes to Tier-0 @ #4, Tier-1 JIT @ #64)
(ec.runtime.compiler.jit/reset-tier-stats!)
(let [results  (mapv (fn [k] (sum-weighted 20 k)) (range 100))
      expected (mapv (fn [k] (* 190 k)) (range 100))
      st       (tier/live-stats)]
  (assert (= results expected) "sum-weighted must match exact expected values before & after JIT")
  (assert (>= (:compiled-fns st) 1) "sum-weighted must compile on call #64")
  (assert (>= (:jit-calls st) 36) "calls #64..#100 must execute on native Option C x86_64 path"))

;; 2) Boolean-returning hot function
(let [out (mapv (fn [k] (is-big? (+ 50 k))) (range 80))]
  (assert (= (nth out 0) false))
  (assert (= (nth out 50) false))
  (assert (= (nth out 51) true))
  (assert (= (nth out 79) true)))

;; 3) Enchant truthiness: 0 and 42 are truthy, false and nil are falsy
(dotimes [i 80]
  (assert (= 1 (zero-is-truthy 0)) "0 must stay truthy even after 80 calls")
  (assert (= 1 (zero-is-truthy 42)))
  (assert (= 2 (zero-is-truthy false)))
  (assert (= 2 (zero-is-truthy nil))))

;; 4) Hardware `jo deopt` on 64-bit signed overflow -> exact BigInt fallback
(dotimes [i 70]
  (assert (= 21 (mul2 4 5))))
(let [before  (tier/live-stats)
      ;; 3e9 * 4e9 = 1.2e19 > i64::MAX -> triggers hardware OF -> jo deopt -> Tier-0 BigInt!
      big-res (mul2 3000000000 4000000000)
      after   (tier/live-stats)]
  (assert (= big-res 12000000000000000001) "overflow must deopt to exact BigInt")
  (assert (> (:deopts after) (:deopts before)) "deopt counter must increment on hw OF"))

;; 5) Mixed-type call (float arg) transparently falls back to Tier-0
(assert (= 30.0 (sum-weighted 4 5.0)))

;; 6) Self-hosted static audit via `ec.runtime.compiler.tiering/audit-source`
(let [src     "(ns demo)\n(defn fast-add [x y] (+ x y))\n(defn bad-div [x] (/ 100 x))\n"
      audit   (tier/audit-source src)
      by-name (into {} (map (fn [e] [(:name e) e]) audit))]
  (assert (= :tier1-eligible (:tier (get by-name "fast-add"))))
  (assert (= :tier0-only (:tier (get by-name "bad-div")))))

(println "ALL auto_tier_jit_test checks passed!" (tier/live-stats))
