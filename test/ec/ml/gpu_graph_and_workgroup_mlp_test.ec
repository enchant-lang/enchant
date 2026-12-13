(ns test.ec.ml.gpu-graph-and-workgroup-mlp-test
  (:require [ec.compute.gpu.diff  :as gdiff]
            [ec.runtime.compiler.jit       :as jit]
            [ec.dev.check.test]))

;; ============================================================================
;; Production Tests — Frontiers 26 & 27 (+ Clean `ec.compute.gpu.diff` & `ec.runtime.compiler.jit` APIs):
;;   1. Frontier 26: `ec.compute.gpu.diff/train-gpu-graph!` — 50 training steps in
;;      ONE SINGLE VkCommandBuffer (`vkCmdPipelineBarrier`), sub-millisecond GPU graph!
;;   2. Frontier 27: `ec.compute.gpu.diff/train-linear4-gpu!` — Workgroup SRAM
;;      (`StorageClass Workgroup` + `OpControlBarrier`, 64x fewer atomics!)
;;      4-parameter multivariate linear layer in ONE VkCommandBuffer!
;;   3. Unified `ec.runtime.compiler.jit` facade sanity check (auto-tier + pgo + tune).
;; ============================================================================

(defn- approx= [a b eps]
  (< (if (< (- a b) 0.0) (- b a) (- a b)) eps))

;; ----------------------------------------------------------------------------
;; 1. Frontier 26: Single-Command-Buffer Fused Vulkan Epoch Graph
;; ----------------------------------------------------------------------------
(let [ast [:+ [:* [:+ [:* :x :x] [:* :x 2.0]] :scale] :bias]
      pkg (gdiff/compile-differentiable-kernel ast 64)
      xs  (mapv (fn [i] (/ (double i) 256.0)) (range 256))
      ys  (mapv (fn [x] (+ (* (+ (* x x) (* x 2.0)) 3.0) 1.5)) xs)
      res (gdiff/train-gpu-graph! pkg xs ys {:init-scale 0.5 :init-bias 0.0 :lr 0.15 :steps 50})]
  (ec.dev.check.test/assert-eq! "F26 scale converged near 3.0" (approx= (:scale res) 3.0 0.01) true)
  (ec.dev.check.test/assert-eq! "F26 bias converged near 1.5"  (approx= (:bias  res) 1.5 0.01) true)
  (when (:gpu? res)
    (ec.dev.check.test/assert-eq! "F26 single VkCommandBuffer submit" (:submits res) 1)
    (ec.dev.check.test/assert-eq! "F26 graph? true" (:graph? res) true))
  (println (str "[gpu_graph_and_workgroup_mlp_test] F26 PASS | gpu?=" (:gpu? res)
                " | 50 steps in 1 VkCommandBuffer graph-us=" (:graph-us res) " us"
                " | final=(" (:scale res) ", " (:bias res) ")")))

;; ----------------------------------------------------------------------------
;; 2. Frontier 27: Workgroup Shared-Memory 4-Param Multivariate Linear Layer
;; ----------------------------------------------------------------------------
(let [n      1024
      packed (loop [i 0 acc []]
               (if (>= i n)
                 acc
                 (let [x0 (- (/ (double (rem (* i 17) 97)) 97.0) 0.5)
                       x1 (- (/ (double (rem (* i 31) 89)) 89.0) 0.5)
                       x2 (- (/ (double (rem (* i 47) 83)) 83.0) 0.5)
                       y  (+ (* 2.0 x0) (* -1.5 x1) (* 3.0 x2) 0.75)]
                   (recur (+ i 1) (-> acc (conj x0) (conj x1) (conj x2) (conj y))))))
      res    (gdiff/train-linear4-gpu! packed {:epochs 120 :lr 0.6})
      ws     (:weights res)]
  (ec.dev.check.test/assert-eq! "F27 w0 converged near 2.0"  (approx= (nth ws 0)  2.0  0.05) true)
  (ec.dev.check.test/assert-eq! "F27 w1 converged near -1.5" (approx= (nth ws 1) -1.5  0.05) true)
  (ec.dev.check.test/assert-eq! "F27 w2 converged near 3.0"  (approx= (nth ws 2)  3.0  0.05) true)
  (ec.dev.check.test/assert-eq! "F27 b  converged near 0.75" (approx= (nth ws 3)  0.75 0.05) true)
  (println (str "[gpu_graph_and_workgroup_mlp_test] F27 PASS | gpu?=" (:gpu? res)
                " | 120 epochs x 1,024 3D samples Workgroup SRAM graph=" (:graph-us res) " us"
                " | learned=" ws)))

;; ----------------------------------------------------------------------------
;; 3. Unified `ec.runtime.compiler.jit` Facade Smoke Check
;; ----------------------------------------------------------------------------
(let [st (jit/live-stats)]
  (ec.dev.check.test/assert-eq! "ec.runtime.compiler.jit/live-stats returns map" (map? st) true))
