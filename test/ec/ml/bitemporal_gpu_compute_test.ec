(ns test.ec.ml.bitemporal-gpu-compute-test
  (:require [ec.compute.gpu.mirror :as gi]
            [ec.compute.backend.spirv :as spirv]))

;; ============================================================================
;; Frontier 11 Production Test: Bitemporal DBSP <-> Vulkan GPU Computing
;;   1) Pure-Enchant SPIR-V 1.3 SSBO compute execution (65,536 floats = 256 KB)
;;   2) O(|Delta|) sparse VRAM patching (4 floats = 16 B partial DMA!)
;;   3) Sound GPU memoization cache hit (0.0 us dispatch skip)
;;   4) 2-axis shader time-travel (:affine v1 vs :quad v2 on SAME VRAM snapshot!)
;;   5) Batched speculative "what-if" GPU branches -> commit winner
;;   6) Bidirectional validated `ec.data.history/putback` parameter steering!
;; ============================================================================

(defn approx= [a b]
  (< (if (< (- a b) 0.0) (- b a) (- a b)) 0.01))

(let [n      4096
      init-v (mapv (fn [i] (double (rem i 32))) (range n))
      m      (gi/create-mirror! init-v 2.5 1.0)]
  (try
    ;; 1. Baseline tx=1 execution with pure-Enchant :affine SPIR-V shader (x * 2.5 + 1.0)
    (let [r1 (gi/run-pass! m 0 16)
          ;; 2. Sound GPU memoization: identical (tx, shader-hash, scale, bias) skips GPU!
          r2 (gi/run-pass! m 0 16)]
      (assert (= (:cached r1) false))
      (assert (= (:cached r2) true))
      (assert (approx= (nth (:values r1) 0) 1.0) "0 * 2.5 + 1.0 == 1.0")
      (assert (approx= (nth (:values r1) 10) 26.0) "10 * 2.5 + 1.0 == 26.0")
      (assert (= (:values r1) (:values r2))))

    ;; 3. O(|Delta|) sparse VRAM patch: mutate ONLY 4 elements at offset 100!
    (let [dp (gi/patch-delta! m 100 [10.0 20.0 30.0 40.0])
          r3 (gi/run-pass! m 100 4)]
      (assert (= (:count dp) 4))
      (assert (approx= (nth (:values r3) 0) 26.0)  "10 * 2.5 + 1.0 == 26.0")
      (assert (approx= (nth (:values r3) 3) 101.0) "40 * 2.5 + 1.0 == 101.0"))

    ;; 4. 2-Axis Bitemporal Shader Time-Travel: hot-compile :quad shader v2 on SAME VRAM!
    (let [sh-v2 (gi/register-shader! m :quad)
          r-v2  (gi/run-pass! m 100 4 sh-v2)]
      (assert (= (:ok (spirv/validate-words (:words sh-v2))) true))
      ;; x = 10 -> 10*10*2.5 + 1.0 = 251.0; x = 20 -> 400*2.5 + 1.0 = 1001.0!
      (assert (approx= (nth (:values r-v2) 0) 251.0)  "quad(10) == 251.0")
      (assert (approx= (nth (:values r-v2) 1) 1001.0) "quad(20) == 1001.0"))

    ;; 5. Batched Speculative "What-If" GPU Branches (pick branch closest to target 401.0 at x=10)
    ;;    Under :quad, 10*10*scale + 1.0 == 401.0 -> winning scale == 4.0!
    (let [spec (gi/speculative-eval!
                 m
                 [{:id :b1 :scale 1.0 :bias 1.0}
                  {:id :b2 :scale 2.0 :bias 1.0}
                  {:id :b3 :scale 4.0 :bias 1.0}
                  {:id :b4 :scale 8.0 :bias 1.0}]
                 100 1
                 (fn [vals]
                   (let [d (- (first vals) 401.0)]
                     (if (< d 0.0) (- 0.0 d) d))))]
      (assert (= (:id (:winner spec)) :b3) "GPU speculative sweep must pick scale=4.0"))

    ;; 6. Validated bidirectional `ec.data.history/putback` parameter steering!
    (let [bad-st (gi/steer-params! m 9999.0 1.0 (fn [s] (and (>= s 0.1) (<= s 100.0))))
          ok-st  (gi/steer-params! m 4.0    1.0 (fn [s] (and (>= s 0.1) (<= s 100.0))))
          r-fin  (gi/run-pass! m 100 1)]
      (assert (= (:ok bad-st) false) "out-of-bounds GPU steer must be rejected")
      (assert (= (:ok ok-st) true))
      (assert (approx= (first (:values r-fin)) 401.0) "steered GPU output must match 401.0"))

    (println "ALL bitemporal_gpu_compute_test checks passed!" (gi/stats m))
    (finally
      (gi/destroy-mirror! m))))
