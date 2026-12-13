(ns test.ec.runtime.gpu-daemon-and-sharded-cluster-test
  (:require [ec.compute.gpu.daemon :as gd]
            [ec.dev.check.test]))

;; ============================================================================
;; Production Tests — Frontiers 19 & 20:
;;   1. Frontier 19: Persistent Zero-Cold-Start GPU Sidecar Daemon (`io_uring`
;;      HTTP + resident actor + cached dirty shader & dirty-index SSBO)
;;   2. Frontier 20: Horizontally Sharded 3-Node TCP x 3-VRAM-Partition GPU
;;      Cluster with 2PC + O(|Delta|) dirty-indirect + HLC causal DAG
;; ============================================================================

(defn- approx= [a b eps]
  (< (if (< (- a b) 0.0) (- b a) (- a b)) eps))

;; ----------------------------------------------------------------------------
;; 1. Frontier 19: Persistent Zero-Cold-Start GPU Sidecar Daemon
;; ----------------------------------------------------------------------------
(let [init-vec (mapv (fn [i] (double (rem i 64))) (range 2048))
      sidecar  (gd/start-gpu-sidecar! init-vec 2.5 1.0)]
  (try
    (let [t0 (ec.lang.time/monotonic :nanosecond)]
      (dotimes [k 10]
        (let [idx (+ 100 k)
              val (+ 10.0 (double k))
              res (gd/sidecar-dirty! sidecar idx val)
              exp (+ (* val 2.5) 1.0)]
          (ec.dev.check.test/assert-eq! "sidecar HTTP 200" (:status res) 200)
          (ec.dev.check.test/assert-eq! "sidecar GPU result exact" (approx= (:val res) exp 0.01) true)))
      (let [avg-ms (/ (- (ec.lang.time/monotonic :nanosecond) t0) 10000000.0)]
        (println (str "[gpu_daemon_and_sharded_cluster_test] F19 PASS | gpu?=" (:gpu? sidecar)
                      " (cold init=" (:boot-ms sidecar) " ms) | 10 warm HTTP->GPU dirty-indirect calls: avg "
                      avg-ms " ms/req"))))
    (finally
      (gd/stop-gpu-sidecar! sidecar))))

;; ----------------------------------------------------------------------------
;; 2. Frontier 20: Horizontally Sharded Multi-Node Bitemporal GPU Cluster
;; ----------------------------------------------------------------------------
(let [cluster (gd/start-sharded-gpu-cluster! [:shard-0 :shard-1 :shard-2] 1024 2.0 5.0)]
  (try
    (let [res (gd/transact-sharded-gpu! cluster :tx-sharded-prod [[10 50.0] [1034 60.0] [2058 70.0]])]
      (ec.dev.check.test/assert-eq! "3-shard TCP 2PC committed" (:status res) :committed)
      (ec.dev.check.test/assert-eq! "all 3 TCP shard worlds converged"
                     [(:world (:shard-0 (:snaps res))) (:world (:shard-1 (:snaps res)))]
                     [(:world (:shard-1 (:snaps res))) (:world (:shard-2 (:snaps res)))])
      (ec.dev.check.test/assert-eq! "3 GPU shard updates applied" (count (:applied res)) 3)
      (ec.dev.check.test/assert-eq! "shard-0 output exact (50*2+5=105)"  (approx= (:val (nth (:applied res) 0)) 105.0 0.01) true)
      (ec.dev.check.test/assert-eq! "shard-1 output exact (60*2+5=125)"  (approx= (:val (nth (:applied res) 1)) 125.0 0.01) true)
      (ec.dev.check.test/assert-eq! "shard-2 output exact (70*2+5=145)"  (approx= (:val (nth (:applied res) 2)) 145.0 0.01) true)
      (ec.dev.check.test/assert-eq! "HLC causal DAG captured 4 events" (count (:dag res)) 4)
      (println (str "[gpu_daemon_and_sharded_cluster_test] F20 PASS | 3 live TCP shards x 3 GPU VRAM partitions"
                    " | 2PC + O(|Delta|) dirty-indirect + HLC DAG (" (count (:dag res)) " events)!")))
    (finally
      (gd/stop-sharded-gpu-cluster! cluster))))

(require '[ec.runtime.cluster.gpu :as shards] '[ec.runtime.cluster :as cluster]
         '[ec.compute.gpu.mirror :as mirror])
(let [c (shards/start-cluster! [:primary] 64 1.0 0.0)
      v (cluster/start-node! :veto {:validate-fn (fn [_ _] false)})
      read-back (fn [] (:values (mirror/run-pass! (get (:mirrors c) :primary) 0 1)))]
  (try
    (let [before (read-back)
          r (shards/transact-sharded! (update c :nodes conj v) :trial [[0 77]])]
      (assert (= :aborted (:status r)))
      (assert (empty? (:applied r)))
      (assert (= before (read-back)))
      (doseq [i [-1 64]]
        (assert (try (shards/transact-sharded! c :bad [[i 77]]) false (catch e true))))
      (assert (= :committed (:status (shards/transact-sharded! c :ok [[0 42]]))))
      (assert (= [42.0] (read-back))))
      (let [replayed (shards/transact-sharded! c :ok [[0 77]])]
        (assert (= :uncertain (:status replayed)))
        (assert (empty? (:applied replayed)))
        (assert (= [42.0] (read-back))))
    (finally (cluster/stop-node! v) (shards/stop-cluster! c))))
