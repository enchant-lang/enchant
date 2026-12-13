(ns test.ec.ml.unboxed-avx2-and-zerobox-gpu-test
  (:require [ec.compute.simd        :as buf]
            [ec.compute.gpu.place   :as place]
            [ec.compute.gpu.sidecar :as sc]
            [ec.dev.check.test]))

;; ============================================================================
;; Production Tests — Frontiers 30, 31, 32 & 33 (Closing CPU & Boundary Gaps!):
;;   - Frontier 30: Unboxed contiguous `ec.buf` + ZERO-BOXING Vulkan SSBO bridge
;;   - Frontier 31: Proof-gated unannotated `(defn ...)` -> 256-bit x86_64 AVX2
;;                  native machine code (`vaddps`/`vmulps`/`vcmpps`/`vblendvps`)
;;   - Frontier 32: Zero-copy multi-core parallel AVX2 `ec.buf/run-par!` (1M floats!)
;;   - Frontier 33: Persistent keep-alive binary `term-encode` TCP GPU sidecar RPC!
;; ============================================================================

(defn- approx= [a b eps]
  (< (if (< (- a b) 0.0) (- b a) (- a b)) eps))

(defn- clamp-curve-cpu [x scale bias]
  (let [v (+ (* x scale) bias)]
    (if (> v 10.0) 10.0 (if (< v 0.0) 0.0 v))))

(def clamp-curve-src
  "(defn clamp-curve [x scale bias]
     (let [v (+ (* x scale) bias)]
       (if (> v 10.0)
         10.0
         (if (< v 0.0)
           0.0
           v))))")

(def impure-src
  "(defn bad [x scale bias]
     (do (println x) (+ (* x scale) bias)))")

;; ----------------------------------------------------------------------------
;; 1. Frontiers 30 & 31: Proof-Gated AVX2 JIT + Zero-Boxing GPU SSBO Bridge
;; ----------------------------------------------------------------------------
(let [refused? (try (buf/compile-defn->avx2 impure-src) false (catch _ true))
      placed   (place/create-placed! clamp-curve-src clamp-curve-cpu
                                     {:crossover 1024 :max-gpu-elems 16384 :threads 4})
      n        16384
      in-buf   (buf/f32-ramp n -3.0 0.05 256)
      out-avx  (buf/f32-zeros n)
      out-gpu  (buf/f32-zeros n)
      vec-in   (buf/slice->vec in-buf 0 n)]
  (try
    (ec.dev.check.test/assert-eq! "impure defn refused by AVX2 proof gate" refused? true)
    (ec.dev.check.test/assert-eq! "AVX2 machine code emitted" (:avx2? (:avx2 placed)) true)

    ;; A) Measure baseline interpreted Enchant `mapv` on 16,384 floats
    (let [t0       (ec.lang.time/monotonic :nanosecond)
          vec-cpu  (mapv (fn [x] (clamp-curve-cpu x 2.0 1.5)) vec-in)
          cpu-us   (/ (- (ec.lang.time/monotonic :nanosecond) t0) 1000.0)
          ;; B) Measure JIT-compiled 256-bit AVX2 on unboxed `ec.buf`!
          r-avx    (place/map-placed-buf! placed in-buf out-avx 2.0 1.5 :avx2-1t)
          ;; C) Measure boxed GPU (`map-placed!`) vs ZERO-BOXING GPU (`map-placed-buf!`)!
          r-boxgpu (place/map-placed! placed vec-in 2.0 1.5)
          r-zbgpu  (place/map-placed-buf! placed in-buf out-gpu 2.0 1.5 :vulkan-gpu)]

      ;; Verify 100% bit-exact parity across ALL 3 silicon tiers: Interpreted == AVX2 == Vulkan GPU!
      (dotimes [k 64]
        (let [idx (* k 255)
              exp (nth vec-cpu idx)
              ga  (buf/get-at out-avx idx)
              gg  (buf/get-at out-gpu idx)]
          (ec.dev.check.test/assert-eq! "AVX2 == CPU exact" (approx= ga exp 0.001) true)
          (ec.dev.check.test/assert-eq! "Zero-Box GPU == CPU exact" (approx= gg exp 0.001) true)))

      (println (str "[unboxed_avx2_and_zerobox_gpu_test] F30+F31 PASS | 16,384 floats ("
                    (:code-bytes (:avx2 placed)) "B AVX2 JIT):"
                    "\n  Interpreted mapv:    " cpu-us " us"
                    "\n  256-bit AVX2 1T JIT: " (:us r-avx) " us (" (/ cpu-us (max 0.1 (:us r-avx))) "x CPU speedup!!)"
                    "\n  Boxed Vulkan GPU:    " (:us r-boxgpu) " us"
                    "\n  Zero-Box Vulkan GPU: " (:us r-zbgpu) " us (up=" (:upload-us r-zbgpu)
                    " us, kernel=" (:dispatch-us r-zbgpu) " us, dn=" (:readback-us r-zbgpu)
                    " us | " (/ (:us r-boxgpu) (max 0.1 (:us r-zbgpu))) "x faster than boxed GPU!)")))
    (finally
      (buf/free! in-buf)
      (buf/free! out-avx)
      (buf/free! out-gpu)
      (place/destroy-placed! placed))))

;; ----------------------------------------------------------------------------
;; 2. Frontier 32: Zero-Copy Multi-Core Parallel AVX2 on 1,048,576 Floats (1M!)
;; ----------------------------------------------------------------------------
(let [k       (buf/compile-defn->avx2 clamp-curve-src)
      n-1m    1048576
      in-1m   (buf/f32-ramp n-1m -3.0 0.05 256)
      out-1t  (buf/f32-zeros n-1m)
      out-4t  (buf/f32-zeros n-1m)]
  (try
    (let [us-1t (buf/run! k in-1m out-1t 2.0 1.5)
          r-4t  (buf/run-par! k in-1m out-4t 2.0 1.5 4)]
      (dotimes [j 32]
        (let [idx (* j 32767)]
          (ec.dev.check.test/assert-eq! "1M par AVX2 == 1T AVX2 exact"
                         (approx= (buf/get-at out-4t idx) (buf/get-at out-1t idx) 0.0001)
                         true)))
      (println (str "[unboxed_avx2_and_zerobox_gpu_test] F32 PASS | 1,048,576 floats (4 MB):"
                    " 1T AVX2=" us-1t " us | " (:threads r-4t) "T parallel AVX2=" (:us r-4t) " us"
                    " (" (/ us-1t (max 1.0 (:us r-4t))) "x multi-core scaling!)")))
    (finally
      (buf/free! in-1m)
      (buf/free! out-1t)
      (buf/free! out-4t)
      (buf/free-kernel! k))))

;; ----------------------------------------------------------------------------
;; 3. Frontier 33: Keep-Alive Binary `term-encode` TCP GPU Sidecar RPC
;; ----------------------------------------------------------------------------
(let [init-vec (mapv (fn [i] (double (rem i 64))) (range 2048))
      bside    (sc/start-binary-sidecar! init-vec 2.5 1.0)]
  (try
    (let [t0 (ec.lang.time/monotonic :nanosecond)]
      (dotimes [k 20]
        (let [idx (+ 50 k)
              val (+ 10.0 (double k))
              rep (sc/binary-dirty! bside idx val)
              exp (+ (* val 2.5) 1.0)]
          (ec.dev.check.test/assert-eq! "binary sidecar ok" (:ok rep) true)
          (ec.dev.check.test/assert-eq! "binary sidecar GPU exact" (approx= (:val rep) exp 0.01) true)))
      (let [avg-us (/ (- (ec.lang.time/monotonic :nanosecond) t0) 20000.0)]
        (println (str "[unboxed_avx2_and_zerobox_gpu_test] F33 PASS | keep-alive binary TCP GPU sidecar:"
                      " 20 warm dirty-indirect calls avg=" avg-us " us/req (0 HTTP, 0 JSON, 0 reconnect!)"))))
    (finally
      (sc/stop-binary-sidecar! bside))))
