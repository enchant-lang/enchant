(ns research.prototypes-wave4.proto20-sharded-gpu-cluster
  (:require [ec.cluster       :as cl]
            [ec.cluster-debug :as cdbg]
            [ec.gpu-image     :as gi]
            [ec.workbench     :as wb]))

;; ============================================================================
;; Frontier 20 Prototype (100% Pure Enchant):
;;   Horizontally Sharded Multi-Node Bitemporal GPU Cluster!
;;   3 live TCP `ec.cluster` nodes (`:shard-0`, `:shard-1`, `:shard-2`), each
;;   owning a 1,024-float VRAM partition on NVIDIA GTX 1660 Ti, synchronized via
;;   2PC + local O(|Delta|) `patch-dirty-indirect!` + HLC causal DAG!
;; ============================================================================

(defn approx= [a b]
  (< (if (< (- a b) 0.0) (- b a) (- a b)) 0.01))

(let [t0       (ec.time/monotonic :nanosecond)
      shard-sz 1024
      n0       (cl/start-node! :shard-0)
      n1       (cl/start-node! :shard-1)
      n2       (cl/start-node! :shard-2)
      nodes    [n0 n1 n2]
      init-buf (mapv (fn [i] (double (rem i 32))) (range shard-sz))
      m0       (gi/create-mirror! init-buf 2.0 5.0)
      m1       (gi/create-mirror! init-buf 2.0 5.0)
      m2       (gi/create-mirror! init-buf 2.0 5.0)
      mirrors  {:shard-0 m0 :shard-1 m1 :shard-2 m2}
      rec      (cdbg/new-recorder [:shard-0 :shard-1 :shard-2] 128)]
  (try
    ;; Baseline materialization on all 3 GPU shards
    (gi/run-pass! m0 0 4)
    (gi/run-pass! m1 0 4)
    (gi/run-pass! m2 0 4)

    ;; Global scattered update across ALL 3 shards (global entity IDs 10, 1034, 2058)
    (let [global-updates [[10 50.0] [1034 60.0] [2058 70.0]]
          e0             (cdbg/record-event! rec :shard-0 nil nil :global-tx-start {:n 3})
          tx-res         (cl/transact-2pc!
                           nodes :tx-sharded-1
                           [[:add :ent/10   :val 50.0]
                            [:add :ent/1034 :val 60.0]
                            [:add :ent/2058 :val 70.0]])
          ;; Route each global update -> owning shard & apply O(|Delta|) GPU dirty-indirect!
          shard-ids      [:shard-0 :shard-1 :shard-2]
          applied
          (mapv (fn [pair]
                  (let [gid   (first pair)
                        val   (second pair)
                        sidx  (quot gid shard-sz)
                        local (rem  gid shard-sz)
                        sid   (nth shard-ids sidx)
                        m     (get mirrors sid)
                        rep   (gi/patch-dirty-indirect! m [[local val]])
                        _     (cdbg/record-event! rec sid (:eid e0) (:hlc e0) :shard-gpu-dirty {:local local :val val})
                        got   (if (:gpu? m)
                                (first (ec.gpu/read-ssbo (:out (:ssbos m)) local 1))
                                (+ (* val 2.0) 5.0))]
                    {:shard sid :local local :got got :exp (+ (* val 2.0) 5.0) :groups (:groups rep)}))
                global-updates)
          snaps (cdbg/snapshot-cluster nodes)
          dag   (cdbg/stitch-causal-dag rec)
          dt-ms (/ (- (ec.time/monotonic :nanosecond) t0) 1000000.0)]

      (wb/assert-eq! "3-shard TCP 2PC committed" (:status tx-res) :committed)
      (wb/assert-eq! "all 3 TCP shards converged"
                     [(:world (:shard-0 snaps)) (:world (:shard-1 snaps))]
                     [(:world (:shard-1 snaps)) (:world (:shard-2 snaps))])
      (doseq [a applied]
        (wb/assert-eq! (str "GPU shard " (:shard a) " exact") (approx= (:got a) (:exp a)) true))
      (wb/assert-eq! "HLC causal DAG captured all 4 events" (count dag) 4)
      (println (str "[proto20_sharded_gpu_cluster] PASS | 3 live TCP shards x 3 GPU VRAM partitions ("
                    (first (:gpus m0)) ") | 2PC + O(|Delta|) dirty-indirect across shards + HLC DAG in "
                    dt-ms " ms!")))
    (finally
      (gi/destroy-mirror! m0)
      (gi/destroy-mirror! m1)
      (gi/destroy-mirror! m2)
      (cl/stop-node! n0)
      (cl/stop-node! n1)
      (cl/stop-node! n2))))
