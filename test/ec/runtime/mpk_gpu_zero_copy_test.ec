(ns test.ec.runtime.mpk-gpu-zero-copy-test
  (:require [ec.concurrent.cluster.routing :as mesh]))

;; ============================================================================
;; Frontier 13 Production Test:
;;   1) Hardware MPK LRU Multiplexer managing 64 logical realms over hw pkeys
;;   2) QTT-linear CPU-PKRU-SEALED host page -> Vulkan `VK_EXT_external_memory_host`
;;      zero-copy GPU DMA (`ec.concurrent.cluster.routing/send-mpk-gpu!`)!
;; ============================================================================

;; 1. Exercise hardware MPK LRU multiplexer across 64 logical realms (hot locality)
(dotimes [step 200]
  (let [rid (if (= (rem step 5) 0) (+ 4 (rem step 60)) (rem step 4))
        res (mesh/touch-realm-lru! rid)]
    (when (> (:capacity res) 0)
      (assert (>= (:pkey res) 0)))))

(let [st (mesh/lru-stats)]
  (when (> (:capacity st) 0)
    (assert (> (:hits st) 100) "hot realms must hit MPK LRU cache")
    (assert (> (:evictions st) 0) "cold realms must trigger clean LRU eviction")))

;; 2. QTT-linear gate + CPU-PKRU-SEALED zero-copy GPU DMA via VK_EXT_external_memory_host
(let [src "(ns app.gpu-tenant)
(defn linear-pack [x] (+ x 1))
(defn aliased-pack [x] (+ x x))"
      floats  (mapv (fn [i] (+ (* (double i) 1.5) 7.0)) (range 1024))
      rej     (mesh/send-mpk-gpu! src "aliased-pack" floats)
      ok-dma  (mesh/send-mpk-gpu! src "linear-pack" floats)]
  (assert (= (:ok rej) false) "aliased producer must be rejected before zero-copy MPK-GPU DMA")
  (assert (= (:reason rej) :not-qtt-linear))
  (assert (= (:ok ok-dma) true))
  (assert (= (:available ok-dma) (:mpk-dma? (ec.compute.gpu/info))) "sealed DMA agrees with the active device capability")
  (when (:available ok-dma)
    (assert (= (:exact-match ok-dma) true) "GPU DMA from CPU-PKRU-sealed host page must be 100% bit-exact")
    (when (:mpk (ec.sys/hw-caps))
      (assert (= (:hw-mpk ok-dma) true))
      (assert (> (:pkey ok-dma) 0))))
  (println "ALL mpk_gpu_zero_copy_test checks passed!"
           {:lru (mesh/lru-stats)
            :mpk-gpu-available (:available ok-dma)
            :hw-mpk (:hw-mpk ok-dma)
            :pkey (:pkey ok-dma)
            :dma-us (:dma-us ok-dma)
            :gpu (:gpu ok-dma)}))
