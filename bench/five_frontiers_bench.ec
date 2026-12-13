;; bench/five_frontiers_bench.ec — Head-to-head benchmark showcase for all 5 Maximal Enchant Frontiers.
(ns bench.five-frontiers
  (:require [ec.compute.simd :as simd]
            [ec.dev.check.verify.incremental :as incv]))

(defn now-us [] (ec.lang.time/monotonic :microsecond))

;; Frontier 1: Loop-invariant proof-carrying Tier-1 JIT loop (200k iters)
(defn certified-loop-hash [seed]
  (loop [i 0 acc (bit-and seed 65535)]
    (if (>= i 200000)
      acc
      (let [x (bit-and (+ acc i) 65535)
            q (quot x 7)
            r (rem x 7)]
        (recur (inc i) (bit-and (+ (* q 10) r) 65535))))))

;; Frontier 2: Call-#1 (ZERO warmup) linear ByteBuf + fmt_i64_stack
(defn fill-buf-jit! [b n]
  (loop [i 0]
    (if (>= i n)
      b
      (do
        (ec.buf/push! b "row-")
        (ec.buf/push! b i)
        (ec.buf/push-u8! b 10)
        (recur (inc i))))))

;; Frontier 3: Scalar Enchant loop vs Egglog/Algebraic-Fused AVX2 SIMD (100k floats)
(defn scalar-affine-clamp-sum [n]
  (loop [i 0 acc 0.0]
    (if (>= i n)
      acc
      (let [x (double i)
            y1 (+ (* x 2.0) 3.0)
            y2 (+ (* y1 0.5) 1.0)
            c (cond (< y2 0.0) 0.0 (> y2 50000.0) 50000.0 :else y2)]
        (recur (inc i) (+ acc c))))))

(defn main []
  (println "✦ Enchant 5-Frontiers Showcase Benchmarks (Call-#1 Pre-JIT Standalone)")
  (println (str "  [Frontier 2] Pre-JIT telemetry: " (pr-str (ec.runtime.compiler.jit/pre-jit-stats))))

  ;; Frontier 1
  (let [t0 (now-us)
        r  (certified-loop-hash 42)
        dt (- (now-us) t0)]
    (println (str "  [Frontier 1] Proof-Carrying Loop JIT (200k iters, call #1): " dt " us (res=" r ")")))

  ;; Frontier 2
  (let [t0 (now-us)
        b  (ec.buf/new 48000)
        _  (fill-buf-jit! b 5000)
        s  (ec.buf/freeze b)
        dt (- (now-us) t0)]
    (println (str "  [Frontier 2] Call-#1 Linear ByteBuf (5k rows + 5k ints):   " dt " us (len=" (count s) ")")))

  ;; Frontier 3
  (let [n 100000
        t0 (now-us)
        s_scalar (scalar-affine-clamp-sum n)
        dt_scalar (- (now-us) t0)
        buf (ec.compute.simd/alloc-ramp n 0.0 1.0 0)
        t1 (now-us)
        res_simd (simd/run-fused-sum buf [[:scale 2.0] [:bias 3.0] [:scale 0.5] [:bias 1.0] [:clamp 0.0 50000.0]])
        dt_simd (- (now-us) t1)
        _ (ec.compute.simd/free buf)
        speedup (if (pos? dt_simd) (/ (double dt_scalar) (double dt_simd)) 0.0)]
    (println (str "  [Frontier 3] 100k Affine+Clamp+Sum | Scalar Enchant: " dt_scalar " us"
                  " vs Fused AVX2 SIMD: " dt_simd " us (avx2?=" (:avx2? res_simd)
                  ", kernel=" (:code-bytes res_simd) " B, speedup=" (int speedup) "x)")))

  ;; Frontier 5: 60-file workspace O(N) full verify vs O(|Δ|) DBSP 1-file edit
  (let [ws (reduce (fn [m i]
                     (assoc m (str "mod_" i ".ec")
                            (str "(ns mod." i ") (defn f" i " [x] (+ (bit-and x 255) " i "))")))
                   {} (range 60))
        t0 (now-us)
        st1 (incv/apply-delta (incv/new-state) ws)
        dt_full (- (now-us) t0)
        ;; Now edit 1 file out of 60
        t1 (now-us)
        st2 (incv/apply-delta st1 {"mod_17.ec" "(ns mod.17) (defn f17 [x] (= x ##NaN))"})
        dt_delta (- (now-us) t1)
        speedup (if (pos? dt_delta) (/ (double dt_full) (double dt_delta)) 0.0)]
    (println (str "  [Frontier 5] 60-File Workspace Verify | O(N) Full: " dt_full " us"
                  " vs O(|Δ|) DBSP 1-File Edit: " dt_delta " us (findings=" (count (incv/active-findings st2))
                  ", speedup=" (int speedup) "x)"))))
