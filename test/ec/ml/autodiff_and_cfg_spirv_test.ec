(ns test.ec.ml.autodiff-and-cfg-spirv-test
  (:require [ec.compute.gpu.diff  :as gdiff]
            [ec.compute.backend.spirv     :as spirv]
            [ec.dev.check.test]))

;; ============================================================================
;; Production Tests — Frontiers 16 & 21:
;;   1. `ec.compute.gpu.diff` Auto-Adjoint Differentiable SPIR-V 1.3 GPU Compiler
;;      + live GPU gradient descent training
;;   2. `ec.compute.backend.spirv/emit-if-relu-kernel` (`OpSelectionMerge` + `OpPhi`)
;;      & `ec.compute.backend.spirv/emit-loop-recur-kernel` (`OpLoopMerge` + `OpPhi`)
;;      live Vulkan execution + 100% parity against CPU Enchant
;; ============================================================================

(defn- approx= [a b eps]
  (< (if (< (- a b) 0.0) (- b a) (- a b)) eps))

;; ----------------------------------------------------------------------------
;; 1. Frontier 16: Auto-Adjoint Differentiable SPIR-V 1.3 GPU Compiler
;; ----------------------------------------------------------------------------
(let [ast  [:+ [:* [:+ [:* :x :x] [:* :x 2.0]] :scale] :bias]
      pkg  (gdiff/compile-differentiable-kernel ast 64)
      xs   (mapv (fn [i] (/ (double i) 64.0)) (range 64))
      ys   (mapv (fn [x] (+ (* (+ (* x x) (* x 2.0)) 3.0) 1.5)) xs)
      res  (gdiff/train-gpu! pkg xs ys {:init-scale 0.5 :init-bias 0.0 :lr 0.15 :steps 30})]
  (ec.dev.check.test/assert-eq! "fwd SPIR-V valid"    (:ok (spirv/validate-words (:words (:fwd pkg)))) true)
  (ec.dev.check.test/assert-eq! "dx SPIR-V valid"     (:ok (spirv/validate-words (:words (:dx pkg)))) true)
  (ec.dev.check.test/assert-eq! "dscale SPIR-V valid" (:ok (spirv/validate-words (:words (:dscale pkg)))) true)
  (ec.dev.check.test/assert-eq! "dbias SPIR-V valid"  (:ok (spirv/validate-words (:words (:dbias pkg)))) true)
  (ec.dev.check.test/assert-eq! "trained scale converged near 3.0" (approx= (:scale res) 3.0 0.08) true)
  (ec.dev.check.test/assert-eq! "trained bias converged near 1.5"  (approx= (:bias  res) 1.5 0.08) true)
  (println (str "[autodiff_and_cfg_spirv_test] F16 PASS | gpu?=" (:gpu? res)
                " | trained (scale=" (:scale res) ", bias=" (:bias res) ") [target 3.0, 1.5]")))

;; ----------------------------------------------------------------------------
;; 2. Frontier 21: Structured CFG (`OpSelectionMerge` & `OpLoopMerge`) SPIR-V
;; ----------------------------------------------------------------------------
(let [sh-if   (spirv/emit-if-relu-kernel 64)
      sh-loop (spirv/emit-loop-recur-kernel 5 64)
      info    (ec.compute.gpu/info)]
  (ec.dev.check.test/assert-eq! "if-relu SPIR-V valid"    (:ok (spirv/validate-words (:words sh-if))) true)
  (ec.dev.check.test/assert-eq! "loop-recur SPIR-V valid" (:ok (spirv/validate-words (:words sh-loop))) true)

  (when (:available info)
    (let [n     256
          xs    (mapv (fn [i] (- (* (double i) 0.25) 32.0)) (range n))
          b-in  (ec.compute.gpu/alloc-ssbo xs)
          b-par (ec.compute.gpu/alloc-ssbo [2.0 -1.5 0.0 0.0])
          b-out (ec.compute.gpu/alloc-ssbo (vec (repeat n 0.0)))]
      (try
        ;; A) Live GPU if/else (`OpSelectionMerge` + `OpPhi`)
        (let [us-if (ec.compute.gpu/dispatch! (:bytes sh-if) [b-in b-par b-out] 4)
              got   (ec.compute.gpu/read-ssbo b-out 0 n)]
          (dotimes [i n]
            (let [x   (nth xs i)
                  exp (if (> x 0.0) (* x 2.0) -1.5)]
              (ec.dev.check.test/assert-eq! "GPU if-relu exact" (approx= (nth got i) exp 0.001) true)))
          ;; B) Live GPU loop/recur (`OpLoopMerge` + `OpPhi`) 5 iterations of acc = acc * 1.5 + 1.0
          (ec.compute.gpu/patch-ssbo! b-par 0 [1.5 1.0])
          (let [us-lp (ec.compute.gpu/dispatch! (:bytes sh-loop) [b-in b-par b-out] 4)
                got2  (ec.compute.gpu/read-ssbo b-out 0 n)]
            (dotimes [i n]
              (let [x   (nth xs i)
                    exp (loop [k 0 acc x]
                          (if (< k 5)
                            (recur (+ k 1) (+ (* acc 1.5) 1.0))
                            acc))]
                (ec.dev.check.test/assert-eq! "GPU loop-recur exact" (approx= (nth got2 i) exp 0.01) true)))
            (println (str "[autodiff_and_cfg_spirv_test] F21 PASS | LIVE GPU=" (first (:gpus info))
                          " | if/else=" (:byte-len sh-if) "B (" us-if " us)"
                          " | loop/recur=" (:byte-len sh-loop) "B (" us-lp " us)"))))
        (finally
          (ec.compute.gpu/free-ssbo! b-in)
          (ec.compute.gpu/free-ssbo! b-par)
          (ec.compute.gpu/free-ssbo! b-out))))))
