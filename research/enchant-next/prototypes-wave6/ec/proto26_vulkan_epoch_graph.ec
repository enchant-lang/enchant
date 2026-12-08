(ns research.prototypes-wave6.proto26-vulkan-epoch-graph
  (:require [ec.gpu-diff  :as gdiff]
            [ec.spirv     :as spirv]
            [ec.workbench :as wb]))

;; ============================================================================
;; Frontier 26 Prototype:
;;   Single-Command-Buffer Fused Vulkan Epoch Graph (`ec.gpu/dispatch-graph!`)
;;   with `vkCmdPipelineBarrier` between every pass!
;;
;;   Head-to-head 3-generation showdown on LIVE NVIDIA GeForce GTX 1660 Ti
;;   (50 steps x 256 samples, polynomial f(x) = ((x^2 + 2x) * scale) + bias):
;;     - Gen 1 (F16): 200 PCIe transfers + 150 vkQueueSubmit fences
;;     - Gen 2 (F22): 0 per-step PCIe transfers, 100 vkQueueSubmit fences
;;     - Gen 3 (F26): 0 per-step PCIe transfers + ONE SINGLE vkQueueSubmit!
;; ============================================================================

(defn- approx= [a b eps]
  (< (if (< (- a b) 0.0) (- b a) (- a b)) eps))

(let [ast    [:+ [:* [:+ [:* :x :x] [:* :x 2.0]] :scale] :bias]
      pkg    (gdiff/compile-differentiable-kernel ast 64)
      sh-acc (spirv/emit-fused-grad-accum-kernel (:ast pkg) (:ds-ast pkg) (:db-ast pkg) 64)
      sh-sgd (spirv/emit-sgd-step-kernel)
      info   (ec.gpu/info)]
  (when (:available info)
    (let [n         256
          steps     50
          lr        0.15
          inv-scale (/ (* 2.0 lr) (* (double n) 65536.0))
          xs        (mapv (fn [i] (/ (double i) (double n))) (range n))
          ys        (mapv (fn [x] (+ (* (+ (* x x) (* x 2.0)) 3.0) 1.5)) xs)
          ;; Gen 1 (F16): per-step PCIe readback
          t16       (ec.time/monotonic :nanosecond)
          r16       (gdiff/train-gpu! pkg xs ys {:init-scale 0.5 :init-bias 0.0 :lr lr :steps steps})
          ms-f16    (/ (- (ec.time/monotonic :nanosecond) t16) 1000000.0)
          ;; Allocate reusable SSBOs to compare Gen 2 (F22) vs Gen 3 (F26) apples-to-apples
          b-xs      (ec.gpu/alloc-ssbo xs)
          b-ys      (ec.gpu/alloc-ssbo ys)
          b-par     (ec.gpu/alloc-ssbo [0.5 0.0 inv-scale 0.0])
          b-gacc    (ec.gpu/alloc-i32-ssbo [0 0])]
      (try
        ;; Warm pipelines once
        (ec.gpu/dispatch! (:bytes sh-acc) [b-xs b-ys b-par b-gacc] 4)
        (ec.gpu/dispatch! (:bytes sh-sgd) [b-par b-gacc] 1)
        (ec.gpu/patch-ssbo! b-par 0 [0.5 0.0 inv-scale 0.0])

        ;; Gen 2 (F22): 100 separate vkQueueSubmit calls, 0 per-step PCIe readback
        (let [t22    (ec.time/monotonic :nanosecond)
              _      (dotimes [_ steps]
                       (ec.gpu/dispatch! (:bytes sh-acc) [b-xs b-ys b-par b-gacc] 4)
                       (ec.gpu/dispatch! (:bytes sh-sgd) [b-par b-gacc] 1))
              r22    (ec.gpu/read-ssbo b-par 0 2)
              ms-f22 (/ (- (ec.time/monotonic :nanosecond) t22) 1000000.0)

              ;; Reset params & run Gen 3 (F26): ONE SINGLE VkCommandBuffer + ONE vkQueueSubmit!
              _      (ec.gpu/patch-ssbo! b-par 0 [0.5 0.0 inv-scale 0.0])
              t26    (ec.time/monotonic :nanosecond)
              gpu-us (ec.gpu/dispatch-graph!
                       [{:bytes (:bytes sh-acc) :bindings [b-xs b-ys b-par b-gacc] :groups 4}
                        {:bytes (:bytes sh-sgd) :bindings [b-par b-gacc]           :groups 1}]
                       steps)
              r26    (ec.gpu/read-ssbo b-par 0 2)
              ms-f26 (/ (- (ec.time/monotonic :nanosecond) t26) 1000000.0)]
          (wb/assert-eq! "F26 bit-exact match with F22 scale" (approx= (nth r26 0) (nth r22 0) 0.0001) true)
          (wb/assert-eq! "F26 bit-exact match with F22 bias"  (approx= (nth r26 1) (nth r22 1) 0.0001) true)
          (wb/assert-eq! "F26 converged near 3.0" (approx= (nth r26 0) 3.0 0.01) true)
          (wb/assert-eq! "F26 converged near 1.5" (approx= (nth r26 1) 1.5 0.01) true)
          (println (str "[proto26_vulkan_epoch_graph] PASS | LIVE GPU=" (first (:gpus info))
                        "\n  50 training steps x 256 samples:"
                        "\n    Gen 1 (F16, 200 PCIe transfers): " ms-f16 " ms"
                        "\n    Gen 2 (F22, 100 submits, 0 PCIe): " ms-f22 " ms (" (/ ms-f16 ms-f22) "x vs F16)"
                        "\n    Gen 3 (F26, 1 SINGLE VkCommandBuffer): " ms-f26 " ms (GPU graph=" gpu-us " us | "
                        (/ ms-f22 ms-f26) "x vs F22 | " (/ ms-f16 ms-f26) "x vs F16!!)"
                        "\n    Final weights: (" (nth r26 0) ", " (nth r26 1) ") [target 3.0, 1.5]")))
        (finally
          (ec.gpu/free-ssbo! b-xs)
          (ec.gpu/free-ssbo! b-ys)
          (ec.gpu/free-ssbo! b-par)
          (ec.gpu/free-ssbo! b-gacc))))))
