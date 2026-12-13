(ns test.ec.ml.gpu-resident-train-and-defn-spirv-test
  (:require [ec.compute.gpu.diff  :as gdiff]
            [ec.compute.backend.spirv     :as spirv]
            [ec.dev.check.test]))

;; ============================================================================
;; Production Tests — Frontiers 22 & 23:
;;   1. Frontier 22: `ec.compute.gpu.diff/train-gpu-resident!` — 100% GPU-resident
;;      fused loss + Q16.16 OpAtomicIAdd gradient reduction + in-VRAM SGD step
;;      with ZERO per-step PCIe readbacks!
;;   2. Frontier 23: `ec.compute.backend.spirv/compile-defn->spirv` — Proof-gated (`ec.anf/inspect`)
;;      compilation of unannotated Enchant `defn`s (`let` + nested `if/else` +
;;      `loop/recur`) directly to SPIR-V 1.3 + live Vulkan execution parity!
;; ============================================================================

(defn- approx= [a b eps]
  (< (if (< (- a b) 0.0) (- b a) (- a b)) eps))

;; ----------------------------------------------------------------------------
;; 1. Frontier 22: Zero-Readback GPU-Resident Training Loop
;; ----------------------------------------------------------------------------
(let [ast  [:+ [:* [:+ [:* :x :x] [:* :x 2.0]] :scale] :bias]
      pkg  (gdiff/compile-differentiable-kernel ast 64)
      xs   (mapv (fn [i] (/ (double i) 256.0)) (range 256))
      ys   (mapv (fn [x] (+ (* (+ (* x x) (* x 2.0)) 3.0) 1.5)) xs)
      t0   (ec.lang.time/monotonic :nanosecond)
      res  (gdiff/train-gpu-resident! pkg xs ys {:init-scale 0.5 :init-bias 0.0 :lr 0.15 :steps 50})
      ms   (/ (- (ec.lang.time/monotonic :nanosecond) t0) 1000000.0)]
  (ec.dev.check.test/assert-eq! "F22 scale converged near 3.0" (approx= (:scale res) 3.0 0.01) true)
  (ec.dev.check.test/assert-eq! "F22 bias converged near 1.5"  (approx= (:bias  res) 1.5 0.01) true)
  (when (:gpu? res)
    (ec.dev.check.test/assert-eq! "F22 resident? true" (:resident? res) true)
    (ec.dev.check.test/assert-eq! "F22 single readback" (:readbacks res) 1))
  (println (str "[gpu_resident_train_and_defn_spirv_test] F22 PASS | gpu?=" (:gpu? res)
                " | 50 resident steps in " ms " ms | final=(" (:scale res) ", " (:bias res) ")")))

;; ----------------------------------------------------------------------------
;; 2. Frontier 23: Proof-Gated Unannotated `defn` -> Structured-CFG SPIR-V 1.3
;; ----------------------------------------------------------------------------
(def src-clamp
  "(defn clamp-curve [x scale bias]
     (let [v (+ (* x scale) bias)]
       (if (> v 10.0)
         10.0
         (if (< v 0.0)
           0.0
           v))))")

(def src-iter
  "(defn iter-poly [x scale bias]
     (loop [i 0 acc x]
       (if (< i 4)
         (recur (+ i 1)
                (let [scaled (* acc scale)]
                  (+ scaled bias)))
         acc)))")

(def src-impure
  "(defn bad-gpu [x scale bias]
     (do (println x) (+ (* x scale) bias)))")

(let [sh1  (spirv/compile-defn->spirv src-clamp 64)
      sh2  (spirv/compile-defn->spirv src-iter  64)
      refused? (try
                 (spirv/compile-defn->spirv src-impure 64)
                 false
                 (catch _ true))
      info (ec.compute.gpu/info)]
  (ec.dev.check.test/assert-eq! "clamp-curve SPIR-V valid" (:ok (spirv/validate-words (:words sh1))) true)
  (ec.dev.check.test/assert-eq! "iter-poly SPIR-V valid"   (:ok (spirv/validate-words (:words sh2))) true)
  (ec.dev.check.test/assert-eq! "impure defn refused by proof gate" refused? true)

  (when (:available info)
    (let [n     256
          xs    (mapv (fn [i] (- (* (double i) 0.1) 6.0)) (range n))
          b-in  (ec.compute.gpu/alloc-ssbo xs)
          b-par (ec.compute.gpu/alloc-ssbo [2.0 1.5 0.0 0.0])
          b-out (ec.compute.gpu/alloc-ssbo (vec (repeat n 0.0)))]
      (try
        (let [us1  (ec.compute.gpu/dispatch! (:bytes sh1) [b-in b-par b-out] 4)
              got1 (ec.compute.gpu/read-ssbo b-out 0 n)]
          (dotimes [i n]
            (let [x   (nth xs i)
                  v   (+ (* x 2.0) 1.5)
                  exp (if (> v 10.0) 10.0 (if (< v 0.0) 0.0 v))]
              (ec.dev.check.test/assert-eq! "clamp-curve GPU == CPU" (approx= (nth got1 i) exp 0.001) true)))

          (ec.compute.gpu/patch-ssbo! b-par 0 [1.2 0.5])
          (let [us2  (ec.compute.gpu/dispatch! (:bytes sh2) [b-in b-par b-out] 4)
                got2 (ec.compute.gpu/read-ssbo b-out 0 n)]
            (dotimes [i n]
              (let [x   (nth xs i)
                    exp (loop [k 0 acc x]
                          (if (< k 4) (recur (+ k 1) (+ (* acc 1.2) 0.5)) acc))]
                (ec.dev.check.test/assert-eq! "iter-poly GPU == CPU" (approx= (nth got2 i) exp 0.01) true)))
            (println (str "[gpu_resident_train_and_defn_spirv_test] F23 PASS | LIVE GPU=" (first (:gpus info))
                          " | clamp-curve=" (:byte-len sh1) "B (" us1 " us)"
                          " | iter-poly=" (:byte-len sh2) "B (" us2 " us)"))))
        (finally
          (ec.compute.gpu/free-ssbo! b-in)
          (ec.compute.gpu/free-ssbo! b-par)
          (ec.compute.gpu/free-ssbo! b-out))))))
