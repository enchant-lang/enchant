(ns test.ec.compiler.auto-tier-jit-test
  (:require [compiler.tiering :as tier]))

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
(compiler.jit/reset-tier-stats!)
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

;; 6) Self-hosted static audit via `compiler.tiering/audit-source`
(let [src     "(ns demo)\n(defn fast-add [x y] (+ x y))\n(defn bad-div [x] (/ 100 x))\n"
      audit   (tier/audit-source src)
      by-name (into {} (map (fn [e] [(:name e) e]) audit))]
  (assert (= :tier1-eligible (:tier (get by-name "fast-add"))))
  (assert (= :tier0-only (:tier (get by-name "bad-div")))))

;; 7) Direct-reg reads (:t g, get) preserve rc == 1 FBIP mutation on nested paged tables
(defn paged-append [g id v]
  (let [t (:t g)
        g0 (assoc g :t nil)
        page (bit-shift-right id 6)
        off (bit-and id 63)]
    (assoc g0 :t
      (if (= off 0)
        (assoc t :size (inc id) page [v])
        (let [p (get t page)
              t0 (assoc t page nil)]
          (assoc t0 :size (inc id) page (conj p v)))))))

(defn run-paged [n]
  (loop [i 0 g {:t {:size 0}}]
    (if (= i n) (:size (:t g))
      (recur (inc i) (paged-append g i i)))))

(assert (= 500 (run-paged 500)) "paged-append must preserve exact size across pages")

;; 8) Value-mode JIT Op::Inc / Op::Dec across 0 <-> -1 boundary must NOT deopt
(defn dec-inc-boundary [x tag]
  (if (= tag :dec) (dec x) (inc x)))

(let [before (tier/live-stats)]
  (dotimes [_ 40]
    (assert (= -1 (dec-inc-boundary 0 :dec)))
    (assert (= 0 (dec-inc-boundary -1 :inc)))
    (assert (= -2 (dec-inc-boundary -1 :dec)))
    (assert (= 1 (dec-inc-boundary 0 :inc))))
  (let [after (tier/live-stats)]
    (assert (= (:deopts before) (:deopts after)) "inc/dec 0 <-> -1 must incur zero deopts")
    (assert (> (:jit-calls after) (:jit-calls before)) "dec-inc-boundary must run on JIT")))

;; 9) Speculative fast-path side-exit (deopt_buf[0] == 2) must not increment :deopts or blacklist JIT
(defn cold-helper [x] (str "cold:" x))
(defn spec-fast [x]
  (if (int? x) (+ x 10) (cold-helper x)))

(dotimes [i 35]
  (assert (= (+ i 10) (spec-fast i))))
(let [before (tier/live-stats)]
  (dotimes [i 10]
    (assert (= (str "cold:s" i) (spec-fast (str "s" i)))))
  (dotimes [i 10]
    (assert (= (+ i 10) (spec-fast i))))
  (let [after (tier/live-stats)]
    (assert (= (:deopts before) (:deopts after)) "speculative slow_exit must not count as guard deopt")
    (assert (>= (- (:jit-calls after) (:jit-calls before)) 10) "spec-fast must stay JIT-compiled after slow_exits")))

;; 10) Tail-safe ResetAtom JIT + non-tail ResetAtom anti-rollback (never double-mutates!)
(defn bump-tail! [a limit]
  (let [n (inc @a)]
    (when (and limit (> n limit))
      (throw (ex-info "over" {:n n})))
    (reset! a n)))

(defn fast-or-slow [a limit x]
  (if (int? x)
    (do (bump-tail! a limit) (identical? x x))
    (do (bump-tail! a limit) (cold-helper x))))

(defn non-tail-reset! [a x]
  (let [n (inc @a)]
    (reset! a n)
    (if (int? x) n (cold-helper x))))

(let [a1 (atom 0)
      a2 (atom 0)
      a3 (atom 5)]
  (dotimes [_ 40] (assert (= true (fast-or-slow a1 100 1))))
  (dotimes [_ 10] (assert (= "cold:x" (fast-or-slow a1 100 "x"))))
  (dotimes [_ 40] (non-tail-reset! a2 1))
  (dotimes [_ 10] (assert (= "cold:x" (non-tail-reset! a2 "x"))))
  (let [threw (try (bump-tail! a3 5) false (catch Exception _ true))]
    (assert (= 50 @a1) "tail reset! caller must never double-increment on fast or slow path")
    (assert (= 50 @a2) "non-tail reset! must never double-increment on slow_exit")
    (assert (= 5 @a3) "throwing before tail reset! must leave atom unchanged")
    (assert (= true threw) "budget throw before tail reset! must propagate")))

;; 11) Comparison + JumpIfFalse fusion must NOT skip a JumpIfFalse that is a join jump target
(defn join-cmp-branch [fwd? i n]
  (if (if fwd? (< i n) (>= i 0))
    :in-bounds
    (str "oob:" i)))

(dotimes [_ 40]
  (assert (= :in-bounds (join-cmp-branch true 5 10)))
  (assert (= "oob:10" (join-cmp-branch true 10 10)))
  (assert (= :in-bounds (join-cmp-branch false 0 10)))
  (assert (= "oob:-1" (join-cmp-branch false -1 10))))

;; 12) map? / vector? / get / contains? in Value-mode JIT must unwrap WithMeta
(defn meta-map-check [x]
  (and (map? x) (contains? x :a) (= 1 (get x :a)) (= 9 (get x :missing 9))))

(let [m (with-meta {:a 1} {:tag :dfile})
      v (with-meta [10 20] {:tag :vec})]
  (dotimes [_ 40]
    (assert (= true (meta-map-check m)))
    (assert (= false (meta-map-check v)))))

(println "ALL auto_tier_jit_test checks passed!" (tier/live-stats))
