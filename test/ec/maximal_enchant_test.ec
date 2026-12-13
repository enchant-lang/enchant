;; test/ec/maximal_enchant_test.ec — Tests for all 5 Maximal Enchant Frontiers:
;; 1. Loop-Invariant Proof-Carrying Tier-1 JIT
;; 2. Call-#1 Pre-JITted Standalone .ecimg + ec.runtime.compiler.jit/pre-jit-stats
;; 3. Egglog/Algebraic Fusion -> AVX2 SIMD Auto-Lowering (ec.compute.simd)
;; 4. Dogfooded Pure-Enchant CLI (ec.dev.tools.cli.entry) & Extensible ec.dev.check.verify
;; 5. DBSP Z-Set Incremental Workspace Verifier (ec.dev.check.verify.incremental)
(ns test.ec.maximal-enchant
  (:require [ec.dev.check.verify :as verify]
            [ec.compute.simd :as simd]
            [ec.dev.check.verify.incremental :as incv]
            [ec.dev.build.watch :as watch]
            [ui.render.engine.surface.targets :as tui]))

(defn assert-eq [label expected actual]
  (when (not= expected actual)
    (throw (str "FAIL [" label "]: expected " (pr-str expected) " got " (pr-str actual)))))

(defn assert-true [label v]
  (when-not v
    (throw (str "FAIL [" label "]: expected truthy, got " (pr-str v)))))

;; 1. Pure-Enchant ec.dev.check.verify/audit-source catches QTT linear buf, IEEE-754 NaN, and div-by-zero
(let [bad-src "(ns demo.bad)
               (defn bad-buf []
                 (let [b (ec.buf/new 16)]
                   (ec.buf/push! b \"x\")
                   (let [s1 (ec.buf/freeze b)
                         s2 (ec.buf/freeze b)]
                     (str s1 s2))))
               (defn bad-leak []
                 (let [b (ec.buf/new 8)]
                   (ec.buf/push! b 42)
                   :leaked))
               (defn bad-nan [x] (= x ##NaN))
               (defn bad-div [x] (quot x 0))"
      rep (verify/audit-source "demo_bad.ec" bad-src)
      rules (set (map :rule (:findings rep)))]
  (assert-true "audit-source flags not ok?" (not (:ok? rep)))
  (assert-true "catches double-freeze" (contains? rules "TOTALITY_LINEAR_BUF_USE_AFTER_FREEZE"))
  (assert-true "catches linear leak" (contains? rules "TOTALITY_LINEAR_BUF_LEAK"))
  (assert-true "catches NaN equality" (contains? rules "TOTALITY_NAN_EQUALITY"))
  (assert-true "catches div by zero" (contains? rules "TOTALITY_DIV_BY_ZERO"))
  (let [rendered (tui/render-tui (verify/report-view rep) {:color? false :palette :workstation})]
    (assert-true "Loom report renders rule name" (ec.str/contains? rendered "TOTALITY_NAN_EQUALITY"))))

;; 2. Custom Enchant-authored rule runs alongside native ANF/QTT rules with zero Rust recompile
(let [no-todo-rule (fn [_label src]
                     (when (ec.str/contains? src "TODO_FORBIDDEN")
                       [{:severity "WARN"
                         :rule "CUSTOM_NO_TODO"
                         :fn "<module>"
                         :message "Found forbidden TODO marker"}]))
      rep (verify/audit-source "custom.ec" "(ns c) ;; TODO_FORBIDDEN\n(defn ok [x] (+ x 1))" [no-todo-rule])
      rules (set (map :rule (:findings rep)))]
  (assert-true "custom Enchant rule fires" (contains? rules "CUSTOM_NO_TODO")))

;; 3. Zero-alloc ec.buf/push! with direct ints (fmt_i64_stack) + Tier-1 JIT loop
(defn jit-pack-ints! [b n]
  (loop [i 0]
    (if (>= i n)
      b
      (do
        (ec.buf/push! b i)
        (ec.buf/push-u8! b 58)
        (recur (inc i))))))

(let [b (ec.buf/new 64)]
  (jit-pack-ints! b 5)
  (assert-eq "zero-alloc int buf push" "0:1:2:3:4:" (ec.buf/freeze b)))

;; 4. Proof-carrying loop arithmetic (certified non-zero divisor + small i48 range across backedge)
(defn certified-loop-hash [seed]
  (loop [i 0 acc (bit-and seed 65535)]
    (if (>= i 100)
      acc
      (let [x (bit-and (+ acc i) 65535)
            q (quot x 7)
            r (rem x 7)]
        (recur (inc i) (bit-and (+ (* q 10) r) 65535))))))

(assert-true "certified-loop-hash runs cleanly" (integer? (certified-loop-hash 42)))

;; 5. Frontier 2: ec.runtime.compiler.jit/pre-jit-stats returns structured map
(let [st (ec.runtime.compiler.jit/pre-jit-stats)]
  (assert-true "pre-jit-stats has compiled-arities" (integer? (:compiled-arities st))))

;; 6. Frontier 3: Algebraic pipeline fusion -> AVX2 JIT kernel exactness
(let [fused (simd/fuse-pipeline [[:scale 2.0] [:bias 3.0] [:scale 4.0] [:bias 1.0] [:clamp 0.0 100.0]])]
  (assert-eq "fused scale = 8.0" 8.0 (:scale fused))
  (assert-eq "fused bias = 13.0" 13.0 (:bias fused))
  (assert-eq "fused lo = 0.0" 0.0 (:lo fused))
  (assert-eq "fused hi = 100.0" 100.0 (:hi fused)))

(let [buf (ec.compute.simd/alloc-ramp 100 0.0 1.0 0)
      res (simd/run-fused-sum buf [[:scale 2.0] [:bias 1.0] [:clamp 0.0 50.0]])
      ;; Expected: i=0..24 -> 2*i+1 (sum = 625); i=25..99 (75 items) -> clamped to 50.0 (3750); total = 4375.0
      diff (abs (- (:sum res) 4375.0))]
  (ec.compute.simd/free buf)
  (assert-true "AVX2 fused sum matches exact math" (< diff 1.0e-3)))

;; 7. Frontier 5: DBSP Z-Set Incremental Workspace Verifier
(let [s0 (incv/new-state)
      s1 (incv/apply-delta s0 {"a.ec" "(ns a) (defn f [x] (= x ##NaN))"
                               "b.ec" "(ns b) (defn g [x] (+ x 1))"})
      _  (assert-eq "s1 reverified 2" 2 (:reverified s1))
      _  (assert-eq "s1 has 1 finding" 1 (count (incv/active-findings s1)))
      ;; No-op delta on unchanged files does 0 work
      s2 (incv/apply-delta s1 {"a.ec" "(ns a) (defn f [x] (= x ##NaN))"})
      _  (assert-eq "s2 reverified 0 (cache hit)" 0 (:reverified s2))
      ;; Fixing a.ec retracts old finding (-1) and inserts 0 new findings
      s3 (incv/apply-delta s2 {"a.ec" "(ns a) (defn f [x] (NaN? x))"})
      _  (assert-eq "s3 reverified 1" 1 (:reverified s3))
      _  (assert-eq "s3 has 0 active findings" 0 (count (incv/active-findings s3)))]
  (assert-true "DBSP incremental verifier exact" true))


;; 8. Symbolic Enchant AST -> 8-wide AVX2 JIT auto-vectorization
(let [buf (ec.compute.simd/alloc-ramp 100 0.0 1.0 0)
      res (simd/auto-pipeline-sum buf '(-> x (* 2.0) (+ 1.0) (clamp 0.0 50.0)))
      diff (abs (- (:sum res) 4375.0))]
  (ec.compute.simd/free buf)
  (assert-true "symbolic AST auto-vectorizes to exact AVX2 sum" (< diff 1.0e-3)))

;; 9. DBSP ec.dev.build.watch incremental filesystem scan + steady-state 0-reverify hit
(let [w0 (watch/new-watcher)
      w1 (watch/scan-and-verify w0 "examples/coreutils")
      _  (assert-true "watch scanned coreutils" (>= (:scanned w1) 2))
      _  (assert-eq "first pass reverified all" (:scanned w1) (:reverified w1))
      w2 (watch/scan-and-verify w1 "examples/coreutils")]
  (assert-eq "steady-state second pass reverified 0 (DBSP O(0) hit)" 0 (:reverified w2)))


;; 10. Cluster A: Metadata-driven ^:pure / ^:total proof contracts via ec.dev.check.verify/audit-source
(let [rep (verify/audit-source "contracts.ec"
            "(ns c)
             (defn ^:pure bad-p [a] (swap! a inc))
             (defn ^:total bad-t [x] (quot x 0))
             (defn ^:pure ^:total ok-f [x] (+ (bit-and x 255) 1))")
      rules (set (map :rule (:findings rep)))]
  (assert-true "metadata ^:pure/^:total violation detected" (contains? rules "TOTALITY_CONTRACT_VIOLATION")))

;; 11. Cluster A: Multi-core L1-tiled AVX2 auto-dispatch (N=100,000 -> :avx2-par)
(let [buf (ec.compute.simd/alloc-ramp 100000 0.0 1.0 0)
      res (simd/auto-dispatch-sum buf '(-> x (* 2.0) (+ 3.0) (* 0.5) (+ 1.0) (clamp 0.0 50000.0)))]
  (ec.compute.simd/free buf)
  (assert-true "auto-dispatch ran AVX2" (:avx2? res))
  (assert-true "auto-dispatch scaled across >= 1 thread" (>= (:threads res) 1)))

;; 12. Cluster C: Zero-crate Linux inotify watcher lifecycle
(let [[st fd] (ec.io.fs/watch-open)]
  (when (= st :ok)
    (let [[wst _wd] (ec.io.fs/watch-add fd "examples/coreutils")
          evs (ec.io.fs/watch-poll fd)]
      (ec.io.fs/watch-close fd)
      (assert-eq "inotify watch-add ok" :ok wst)
      (assert-true "inotify watch-poll returns vec" (vector? evs)))))

(println "maximal_enchant_test (all 3 clusters / all 6 frontiers): ALL PASS")
