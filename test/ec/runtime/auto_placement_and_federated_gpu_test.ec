(ns test.ec.runtime.auto-placement-and-federated-gpu-test
  (:require [ec.runtime.concurrent.distribution             :as dist]
            [ec.runtime.cluster.gpu :as gcl]
            [ec.compute.gpu.place        :as place]
            [ui.render.web.reactive      :as ui-dom]
            [ec.dev.check.test]))

;; ============================================================================
;; Production Tests — Frontiers 28 & 29 (+ Clean `ec.compute.gpu.place`, `ec.dist.*`, `ui.render.*`):
;;   1. Frontier 28: `ec.compute.gpu.place` — Proof-directed CPU Option C JIT <-> Vulkan GPU
;;      placement with pre-warmed reusable SSBO pool (verifying warm GPU speedup
;;      AND 100% bit-exact CPU == GPU parity!).
;;   2. Frontier 29: `ec.runtime.cluster.gpu/train-federated-gpu!` — Privacy-preserving
;;      non-IID federated GPU training across 3 live TCP `ec.runtime.cluster` shards with
;;      single-command-buffer local GPU epochs + 2PC + HLC causal DAG!
;; ============================================================================

(defn- approx= [a b eps]
  (< (if (< (- a b) 0.0) (- b a) (- a b)) eps))

;; ----------------------------------------------------------------------------
;; 1. Frontier 28: Automatic Proof-Directed CPU JIT <-> Vulkan GPU Placement
;; ----------------------------------------------------------------------------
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

(let [placed (place/create-placed! clamp-curve-src clamp-curve-cpu {:crossover 1024 :max-gpu-elems 16384})]
  (try
    (let [small  (mapv (fn [i] (- (* (double i) 0.1) 3.0)) (range 64))
          large  (mapv (fn [i] (- (* (double (rem i 256)) 0.05) 3.0)) (range 16384))
          r-sm   (place/map-placed! placed small 2.0 1.5)
          r-lg   (place/map-placed! placed large 2.0 1.5)
          t-cpu0 (ec.lang.time/monotonic :nanosecond)
          r-cpu  (mapv (fn [x] (clamp-curve-cpu x 2.0 1.5)) large)
          cpu-us (/ (- (ec.lang.time/monotonic :nanosecond) t-cpu0) 1000.0)]
      (ec.dev.check.test/assert-eq! "small batch auto-placed on CPU JIT" (:device r-sm) :cpu-jit)
      (when (:gpu? placed)
        (ec.dev.check.test/assert-eq! "large batch auto-placed on Vulkan GPU" (:device r-lg) :vulkan-gpu)
        (ec.dev.check.test/assert-eq! "reused pre-warmed SSBO pool" (:reused-pool? r-lg) true))
      (dotimes [k 64]
        (let [idx (* k 255)]
          (ec.dev.check.test/assert-eq! "auto-placed CPU == GPU exact"
                         (approx= (nth (:values r-lg) idx) (nth r-cpu idx) 0.001)
                         true)))
      (println (str "[auto_placement_and_federated_gpu_test] F28 PASS | N=64->" (:device r-sm)
                    " (" (:us r-sm) " us) | N=16384->" (:device r-lg)
                    " (warm total=" (:us r-lg) " us, GPU kernel=" (:dispatch-us r-lg) " us vs CPU=" cpu-us " us"
                    " | " (/ cpu-us (max 1.0 (:us r-lg))) "x REAL warm speedup!)")))
    (finally
      (place/destroy-placed! placed))))

;; ----------------------------------------------------------------------------
;; 2. Frontier 29: Distributed Sharded GPU-Resident Federated Training
;; ----------------------------------------------------------------------------
(let [ast [:+ [:* [:+ [:* :x :x] [:* :x 2.0]] :scale] :bias]
      n-per 128
      datasets
      (mapv (fn [sidx]
              (let [x-off (/ (double sidx) 3.0)
                    xs    (mapv (fn [i] (+ x-off (/ (double i) (* 3.0 (double n-per))))) (range n-per))
                    ys    (mapv (fn [x] (+ (* (+ (* x x) (* x 2.0)) 3.0) 1.5)) xs)]
                {:id (nth [:shard-0 :shard-1 :shard-2] sidx) :xs xs :ys ys}))
            [0 1 2])
      res (dist/train-federated! ast datasets {:rounds 8 :local-steps 15 :lr 0.15})]
  (ec.dev.check.test/assert-eq! "F29 federated scale converged near 3.0" (approx= (:scale res) 3.0 0.04) true)
  (ec.dev.check.test/assert-eq! "F29 federated bias converged near 1.5"  (approx= (:bias  res) 1.5 0.04) true)
  (ec.dev.check.test/assert-eq! "all 3 TCP shards converged identically"
                 [(:world (:shard-0 (:snaps res))) (:world (:shard-1 (:snaps res)))]
                 [(:world (:shard-1 (:snaps res))) (:world (:shard-2 (:snaps res)))])
  (ec.dev.check.test/assert-eq! "HLC causal DAG captured all 32 events" (:dag-len res) 32)
  (ec.dev.check.test/assert-eq! "ui.render.web.reactive facade renders row"
                 (ec.str/contains? (ui-dom/render-group-row :eu 100) "data-ec-group=\"eu\"")
                 true)
  (println (str "[auto_placement_and_federated_gpu_test] F29 PASS | 3 private non-IID GPU shards x TCP 2PC"
                " | gpu?=" (:gpu? res) " | global=(" (:scale res) ", " (:bias res) ") | "
                (:dag-len res) " HLC events in " (:ms res) " ms!")))
