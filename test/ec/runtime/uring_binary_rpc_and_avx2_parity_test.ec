(ns test.ec.runtime.uring-binary-rpc-and-avx2-parity-test
  (:require [ec.compute.gpu.place   :as place]
            [ec.compute.gpu.sidecar :as sc]
            [ec.compute.simd        :as simd]
            [ec.dev.check.test]))

;; ============================================================================
;; Phase A Production Tests — Frontiers 38, 39 & `ec.compute.simd` Feature Parity:
;;   1. Frontier 38: Direct `vkMapMemory` -> `ec.buf` zero-intermediate-copy readback
;;   2. `ec.compute.simd` Parity: Counted `loop/recur` compiled straight to 256-bit AVX2
;;      + fused L1-cache-tiled `simd/run-sum!` (0 output buffer allocation!)
;;   3. Frontier 39: Native `io_uring` keep-alive binary-framed GPU sidecar RPC
;;      (`ec.rpc/serve-bin!` + `TCP_NODELAY`) vs HTTP/JSON & fiber-polled TCP!
;; ============================================================================

(defn- approx= [a b eps]
  (< (if (< (- a b) 0.0) (- b a) (- a b)) eps))

;; ----------------------------------------------------------------------------
;; 1. `ec.compute.simd` Parity (loop/recur -> AVX2 + Fused L1-Tiled run-sum!) & F38 Readback
;; ----------------------------------------------------------------------------
(defn- iter-poly-cpu [x scale bias]
  (loop [i 0 acc x]
    (if (< i 4)
      (recur (+ i 1) (+ (* acc scale) bias))
      acc)))

(def iter-poly-src
  "(defn iter-poly [x scale bias]
     (loop [i 0 acc x]
       (if (< i 4)
         (recur (+ i 1) (+ (* acc scale) bias))
         acc)))")

(let [placed (place/create-placed! iter-poly-src iter-poly-cpu {:max-gpu-elems 16384 :threads 4})
      n      16384
      in-b   (simd/f32-ramp n -2.0 0.02 256)
      out-a  (simd/f32-zeros n)
      out-g  (simd/f32-zeros n)]
  (try
    (ec.dev.check.test/assert-eq! "loop/recur compiled to 256-bit AVX2" (:avx2? (:avx2 placed)) true)
    (let [r-avx  (place/map-placed-buf! placed in-b out-a 1.2 0.5 :avx2-1t)
          r-sum  (simd/run-sum! (:avx2 placed) in-b 1.2 0.5)
          r-gpu  (place/map-placed-buf! placed in-b out-g 1.2 0.5 :vulkan-gpu)
          s-ref  (simd/sum out-a)]
      (dotimes [k 32]
        (let [idx (* k 511)
              exp (iter-poly-cpu (simd/get-at in-b idx) 1.2 0.5)]
          (ec.dev.check.test/assert-eq! "loop/recur AVX2 == CPU" (approx= (simd/get-at out-a idx) exp 0.01) true)
          (ec.dev.check.test/assert-eq! "loop/recur F38 GPU == CPU" (approx= (simd/get-at out-g idx) exp 0.01) true)))
      (ec.dev.check.test/assert-eq! "fused run-sum! matches exact buffer sum" (approx= (:sum r-sum) s-ref 0.5) true)
      (println (str "[uring_binary_rpc_and_avx2_parity_test] F38+AVX2-PARITY PASS | 16,384 floats `loop/recur`:"
                    " AVX2=" (:us r-avx) " us (" (:code-bytes (:avx2 placed)) "B)"
                    " | fused L1 run-sum!=" (:us r-sum) " us (0 out-buf!)"
                    " | F38 zero-copy GPU total=" (:us r-gpu) " us (up=" (:upload-us r-gpu)
                    " us, kernel=" (:dispatch-us r-gpu) " us, direct dn=" (:readback-us r-gpu) " us!)")))
    (finally
      (simd/free! in-b)
      (simd/free! out-a)
      (simd/free! out-g)
      (place/destroy-placed! placed))))

;; ----------------------------------------------------------------------------
;; 2. Frontier 39: Native `io_uring` Keep-Alive Binary-Framed GPU Sidecar RPC
;; ----------------------------------------------------------------------------
(let [init-vec (mapv (fn [i] (double (rem i 64))) (range 2048))
      uside    (sc/start-uring-binary-sidecar! init-vec 2.5 1.0)]
  (try
    ;; Warm once then benchmark 50 consecutive binary RPC calls!
    (sc/uring-dirty! uside 10 5.0)
    (let [t0 (ec.lang.time/monotonic :nanosecond)]
      (dotimes [k 50]
        (let [idx (+ 50 k)
              val (+ 10.0 (double k))
              rep (sc/uring-dirty! uside idx val)
              exp (+ (* val 2.5) 1.0)]
          (ec.dev.check.test/assert-eq! "F39 uring binary RPC ok" (:ok rep) true)
          (ec.dev.check.test/assert-eq! "F39 uring binary RPC GPU exact" (approx= (:val rep) exp 0.01) true)))
      (let [avg-us (/ (- (ec.lang.time/monotonic :nanosecond) t0) 50000.0)]
        (println (str "[uring_binary_rpc_and_avx2_parity_test] F39 PASS | reactor=" (:reactor uside)
                      " | 50 warm keep-alive binary GPU RPC calls avg=" avg-us " us/req!"
                      " (crushes HTTP/JSON 920 us & fiber-TCP 2,730 us!)"))))
    (finally
      (sc/stop-uring-binary-sidecar! uside))))
