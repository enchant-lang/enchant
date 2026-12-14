(ns test.ec.ml.gpu-dbsp-reduce-and-mpk-ring-test
  (:require [compute.backend.spirv     :as spirv]
            [dev.test]))

;; ============================================================================
;; Production Tests — Frontiers 17 & 18:
;;   1. Frontier 17: GPU DBSP Incremental Atomic GROUP BY SUM (`OpAtomicIAdd`)
;;      with `compute.gpu/{alloc-i32-ssbo,read-i32-ssbo,dispatch-indirect!}`
;;   2. Frontier 18: Pin-Once, Seal-Forever Multi-Tenant MPK Zero-Copy GPU Ring
;;      with `compute.gpu/{alloc-mpk-ring,write-mpk-ring!,free-mpk-ring!}`
;; ============================================================================

;; ----------------------------------------------------------------------------
;; 1. Frontier 17: Incremental Atomic Group-By Sum on Vulkan GPU
;; ----------------------------------------------------------------------------
(let [sh   (spirv/emit-atomic-group-sum-kernel 64)
      info (compute.gpu/info)]
  (dev.test/assert-eq! "atomic-group-sum SPIR-V valid" (:ok (spirv/validate-words (:words sh))) true)
  (when (:available info)
    (let [n-rows   1024
          n-groups 16
          groups-v (mapv (fn [i] (rem i n-groups)) (range n-rows))
          vals-v   (mapv (fn [i] (+ 1 (rem (* i 7) 50))) (range n-rows))
          ;; Expected CPU group totals
          exp0     (reduce (fn [acc i]
                             (let [g (nth groups-v i)
                                   v (nth vals-v i)]
                               (assoc acc g (+ (nth acc g) v))))
                           (vec (repeat n-groups 0))
                           (range n-rows))
          b-grp    (compute.gpu/alloc-u32-ssbo groups-v)
          b-val    (compute.gpu/alloc-i32-ssbo vals-v)
          b-tot    (compute.gpu/alloc-i32-ssbo (vec (repeat n-groups 0)))]
      (try
        ;; A) Full initial materialization (16 workgroups x 64 threads = 1,024 rows)
        (let [us-full (compute.gpu/dispatch! (:bytes sh) [b-grp b-val b-tot] 16)
              got0    (compute.gpu/read-i32-ssbo b-tot 0 n-groups)]
          (dev.test/assert-eq! "initial GPU atomic GROUP BY SUM exact" got0 exp0)

          ;; B) Incremental DBSP delta: 32 inserts (+100) + 32 retractions (-40) = 64 rows = 1 indirect workgroup!
          (let [d-grps (mapv (fn [k] (rem k n-groups)) (range 64))
                d-vals (mapv (fn [k] (if (< k 32) 100 -40)) (range 64))
                exp1   (reduce (fn [acc k]
                                 (let [g (nth d-grps k)
                                       v (nth d-vals k)]
                                   (assoc acc g (+ (nth acc g) v))))
                               exp0
                               (range 64))
                b-dg   (compute.gpu/alloc-u32-ssbo d-grps)
                b-dv   (compute.gpu/alloc-i32-ssbo d-vals)]
            (try
              (let [us-inc (compute.gpu/dispatch-indirect! (:bytes sh) [b-dg b-dv b-tot] 1)
                    got1   (compute.gpu/read-i32-ssbo b-tot 0 n-groups)]
                (dev.test/assert-eq! "incremental GPU DBSP insert/retract exact" got1 exp1)
                (println (str "[gpu_dbsp_reduce_and_mpk_ring_test] F17 PASS | LIVE GPU=" (first (:gpus info))
                              " | full 1024-row atomic reduce=" us-full " us"
                              " | 64-delta indirect insert/retract=" us-inc " us")))
              (finally
                (compute.gpu/free-ssbo! b-dg)
                (compute.gpu/free-ssbo! b-dv)))))
        (finally
          (compute.gpu/free-ssbo! b-grp)
          (compute.gpu/free-ssbo! b-val)
          (compute.gpu/free-ssbo! b-tot))))))

;; ----------------------------------------------------------------------------
;; 2. Frontier 18: Pin-Once, Seal-Forever Multi-Tenant MPK Zero-Copy GPU Rings
;; ----------------------------------------------------------------------------
(let [info (compute.gpu/info)]
  (when (:mpk-dma? info)
    (let [r1 (compute.gpu/alloc-mpk-ring 1024)
          r2 (compute.gpu/alloc-mpk-ring 1024)]
      (try
        (dev.test/assert-eq! "tenant rings have distinct handles" (not= (:id r1) (:id r2)) true)
        (when (and (:hw-mpk r1) (:hw-mpk r2))
          (dev.test/assert-eq! "tenant rings have distinct hardware pkeys" (not= (:pkey r1) (:pkey r2)) true))
        (let [payload-a (mapv (fn [i] (+ 1.0 (double (rem i 32)))) (range 1024))
              payload-b (mapv (fn [i] (+ 5.0 (double (rem i 16)))) (range 1024))
              tot-us
              (loop [k 0 acc 0.0]
                (if (>= k 10)
                  acc
                  (let [ra (compute.gpu/write-mpk-ring! (:id r1) payload-a)
                        rb (compute.gpu/write-mpk-ring! (:id r2) payload-b)]
                    (dev.test/assert-eq! "tenant A ring DMA exact" (:exact-match ra) true)
                    (dev.test/assert-eq! "tenant B ring DMA exact" (:exact-match rb) true)
                    (recur (+ k 1) (+ acc (:dma-us ra) (:dma-us rb))))))
              avg-us (/ tot-us 20.0)]
          (println (str "[gpu_dbsp_reduce_and_mpk_ring_test] F18 PASS | 2 isolated MPK rings"
                        " (hw-mpk=" (:hw-mpk r1) ", pkeys=" (:pkey r1) "/" (:pkey r2) ")"
                        " | 20 sealed zero-copy GPU DMA writes avg=" avg-us " us/req")))
        (finally
          (compute.gpu/free-mpk-ring! (:id r1))
          (compute.gpu/free-mpk-ring! (:id r2)))))))
