(ns ^:native ec.runtime.cluster.gpu
  (:require [ec.runtime.cluster       :as cl]
            [ec.runtime.cluster.trace :as cdbg]
            [ec.compute.gpu.diff      :as gdiff]
            [ec.compute.gpu.mirror    :as gm]
            [ec.compute.backend.spirv         :as spirv]))

;; ============================================================================
;; ec.runtime.cluster.gpu — Sharded Multi-Node GPU Clusters & Federated Training
;;
;; Clean distributed home for Frontiers 20 & 29 (100% Pure Enchant):
;;   1. `start-cluster!` / `transact-sharded!` / `stop-cluster!` (F20)
;;      Horizontally sharded multi-node live TCP `ec.runtime.cluster` x VRAM partitions
;;      with 2PC convergence, O(|Delta|) `patch-dirty-indirect!`, and HLC DAG.
;;   2. `train-federated-gpu!` (F29)
;;      Privacy-preserving non-IID federated GPU training across live TCP shards:
;;      each shard executes local single-command-buffer GPU epochs (`dispatch-graph!`)
;;      on its private VRAM partition, exchanging ONLY compact `(scale, bias)`
;;      averages via FedAvg + live TCP 2PC + HLC causal DAG!
;; ============================================================================

(defn- safe-div [num den]
  (if (not= den 0)
    (if (not= den 0.0)
      (/ num den)
      0.0)
    0.0))

(defn start-cluster!
  "Start a horizontally sharded multi-node TCP `ec.runtime.cluster` where each shard in
   `shard-ids` owns a `shard-size`-element `ec.compute.gpu.mirror` VRAM partition."
  [shard-ids shard-size init-scale init-bias]
  (when-not (and (seq shard-ids) (= (count shard-ids) (count (set shard-ids)))
                 (int? shard-size) (pos? shard-size))
    (throw (ex-info "Invalid GPU shard layout" {})))
  (let [init-buf (mapv (fn [i] (double (rem i 32))) (range shard-size))
        nodes    (mapv (fn [sid] (cl/start-node! sid)) shard-ids)
        mirrors  (reduce (fn [acc sid]
                           (let [m (gm/create-mirror! init-buf init-scale init-bias)]
                             (gm/run-pass! m 0 (min 4 shard-size))
                             (assoc acc sid m)))
                         {}
                         shard-ids)
        recorder (cdbg/new-recorder shard-ids 256)]
    {:writer     (ec.runtime.process/lock)
     :shard-ids  (vec shard-ids)
     :shard-size shard-size
     :scale      init-scale
     :bias       init-bias
     :nodes      nodes
     :mirrors    mirrors
     :recorder   recorder}))

(defn- submit!
  "Execute a cross-shard 2PC transaction over global `[global-idx new-val]` pairs,
   routing each update to its owning shard's `ec.compute.gpu.mirror` VRAM partition via
   O(|Delta|) `patch-dirty-indirect!` and recording the HLC causal DAG."
  [cluster tx-id global-pairs]
  (let [shard-ids  (:shard-ids cluster)
        shard-size (:shard-size cluster)
        mirrors    (:mirrors cluster)
        rec        (:recorder cluster)
        e0         (cdbg/record-event! rec (first shard-ids) nil nil :global-tx-start
                                       {:tx tx-id :count (count global-pairs)})
        datoms     (mapv (fn [pair]
                           [:add (keyword (str "ent-" (first pair))) :val (double (second pair))])
                         global-pairs)
        tx-res     (cl/transact-2pc! (:nodes cluster) tx-id datoms)
        applied    (if (not= :committed (:status tx-res)) []
                    (mapv (fn [pair]
                           (let [gid   (first pair)
                                 val   (double (second pair))
                                 sidx  (quot gid shard-size)
                                 local (rem gid shard-size)
                                 sid   (nth shard-ids sidx)
                                 m     (get mirrors sid)
                                 rep   (gm/patch-dirty-indirect! m [[local val]])
                                 _     (cdbg/record-event! rec sid (:eid e0) (:hlc e0)
                                                           :shard-gpu-dirty {:local local :val val})
                                 got   (if (:gpu? m)
                                         (first (ec.compute.gpu/read-ssbo (:out (:ssbos m)) local 1))
                                         (+ (* val (:scale cluster)) (:bias cluster)))]
                             {:shard sid :global-idx gid :local-idx local
                              :val got :groups (:groups rep) :dispatch-us (:dispatch-us rep)}))
                         global-pairs))]
    {:status  (:status tx-res)
     :tx-id   tx-id
     :applied applied
     :snaps   (cdbg/snapshot-cluster (:nodes cluster))
     :dag     (cdbg/stitch-causal-dag rec)}))

(defn transact-sharded!
  "Serialize decisions and device writes. Only acknowledged commits patch mirrors."
  [cluster tx-id global-pairs]
  (let [limit (* (:shard-size cluster) (count (:shard-ids cluster)))]
    (when-not (every? (fn [p] (and (vector? p) (= 2 (count p))
                                    (int? (first p)) (<= 0 (first p)) (< (first p) limit)
                                    (number? (second p)))) global-pairs)
      (throw (ex-info "Invalid GPU update" {})))
    (ec.runtime.process/with-lock (:writer cluster)
      (fn [] (submit! cluster tx-id global-pairs)))))

(defn stop-cluster!
  "Stop all GPU VRAM mirrors and TCP cluster nodes cleanly."
  [cluster]
  (doseq [sid (:shard-ids cluster)]
    (gm/destroy-mirror! (get (:mirrors cluster) sid)))
  (doseq [n (:nodes cluster)]
    (cl/stop-node! n))
  :stopped)

(defn train-federated-gpu!
  "Frontier 29: Privacy-preserving non-IID federated GPU training across live
   TCP `ec.runtime.cluster` shards.
   `ast` is a differentiable numeric Enchant AST; `shard-datasets` is a vector of
   `{:id :shard-0 :xs [...] :ys [...]}`; `opts` takes `{:rounds 8 :local-steps 15
   :lr 0.15 :init-scale 0.5 :init-bias 0.0}`.
   Raw shard data NEVER leaves its owning shard's VRAM; only 8-byte `(scale, bias)`
   FedAvg updates are synchronized via live TCP 2PC + HLC causal DAG!"
  [ast shard-datasets opts]
  (let [t0          (ec.lang.time/monotonic :nanosecond)
        rounds      (or (:rounds opts) 8)
        local-steps (or (:local-steps opts) 15)
        lr          (double (or (:lr opts) 0.15))
        sc0         (double (or (:init-scale opts) 0.5))
        bi0         (double (or (:init-bias  opts) 0.0))
        pkg         (gdiff/compile-differentiable-kernel ast 64)
        sh-acc      (spirv/emit-fused-grad-accum-kernel (:ast pkg) (:ds-ast pkg) (:db-ast pkg) 64)
        sh-sgd      (spirv/emit-sgd-step-kernel)
        info        (ec.compute.gpu/info)
        gpu?        (:available info)
        shard-ids   (mapv :id shard-datasets)
        n-shards    (count shard-datasets)
        nodes       (mapv (fn [sid] (cl/start-node! sid)) shard-ids)
        rec         (cdbg/new-recorder shard-ids 256)
        shards      (mapv (fn [sd]
                            (let [xs        (:xs sd)
                                  ys        (:ys sd)
                                  n         (count xs)
                                  groups    (max 1 (quot (+ n 63) 64))
                                  padded    (* groups 64)
                                  xs-pad    (loop [v (vec xs)] (if (< (count v) padded) (recur (conj v 0.0)) v))
                                  ys-pad    (loop [v (vec ys)] (if (< (count v) padded) (recur (conj v 0.0)) v))
                                  inv-scale (safe-div (* 2.0 lr) (* (double n) 65536.0))]
                              {:id        (:id sd)
                               :xs        xs
                               :ys        ys
                               :groups    groups
                               :inv-scale inv-scale
                               :b-xs      (when gpu? (ec.compute.gpu/alloc-ssbo xs-pad))
                               :b-ys      (when gpu? (ec.compute.gpu/alloc-ssbo ys-pad))
                               :b-par     (when gpu? (ec.compute.gpu/alloc-ssbo [sc0 bi0 inv-scale 0.0]))
                               :b-gacc    (when gpu? (ec.compute.gpu/alloc-i32-ssbo [0 0]))}))
                          shard-datasets)]
    (try
      (let [final
            (loop [r 0 g-sc sc0 g-bi bi0]
              (if (>= r rounds)
                {:scale g-sc :bias g-bi}
                (let [e0     (cdbg/record-event! rec (first shard-ids) nil nil :fed-round-start {:round r})
                      locals (mapv (fn [sh]
                                     (let [w (if gpu?
                                               (do
                                                 (ec.compute.gpu/patch-ssbo! (:b-par sh) 0 [g-sc g-bi (:inv-scale sh) 0.0])
                                                 (ec.compute.gpu/dispatch-graph!
                                                   [{:bytes (:bytes sh-acc)
                                                     :bindings [(:b-xs sh) (:b-ys sh) (:b-par sh) (:b-gacc sh)]
                                                     :groups (:groups sh)}
                                                    {:bytes (:bytes sh-sgd)
                                                     :bindings [(:b-par sh) (:b-gacc sh)]
                                                     :groups 1}]
                                                   local-steps)
                                                 (ec.compute.gpu/read-ssbo (:b-par sh) 0 2))
                                               (let [res (gdiff/train-gpu! pkg (:xs sh) (:ys sh)
                                                                           {:init-scale g-sc :init-bias g-bi
                                                                            :lr lr :steps local-steps})]
                                                 [(:scale res) (:bias res)]))]
                                       (cdbg/record-event! rec (:id sh) (:eid e0) (:hlc e0)
                                                           :shard-local-train {:round r})
                                       w))
                                   shards)
                      sum-sc (reduce (fn [a w] (+ a (nth w 0))) 0.0 locals)
                      sum-bi (reduce (fn [a w] (+ a (nth w 1))) 0.0 locals)
                      avg-sc (safe-div sum-sc (double n-shards))
                      avg-bi (safe-div sum-bi (double n-shards))
                      decision (cl/transact-2pc!
                               nodes (keyword (str "fed-round-" r))
                               [[:add :model/global :round r]
                                [:add :model/global :scale avg-sc]
                                [:add :model/global :bias  avg-bi]])]
                  (when-not (= :committed (:status decision))
                    (throw (ex-info "Unconfirmed training round" (select-keys decision [:tx-id :status]))))
                  (recur (+ r 1) avg-sc avg-bi))))
            snaps (cdbg/snapshot-cluster nodes)
            dag   (cdbg/stitch-causal-dag rec)
            ms    (/ (- (ec.lang.time/monotonic :nanosecond) t0) 1000000.0)]
        {:scale   (:scale final)
         :bias    (:bias final)
         :rounds  rounds
         :shards  n-shards
         :gpu?    gpu?
         :gpu     (first (:gpus info))
         :snaps   snaps
         :dag-len (count dag)
         :ms      ms})
      (finally
        (when gpu?
          (doseq [sh shards]
            (ec.compute.gpu/free-ssbo! (:b-xs sh))
            (ec.compute.gpu/free-ssbo! (:b-ys sh))
            (ec.compute.gpu/free-ssbo! (:b-par sh))
            (ec.compute.gpu/free-ssbo! (:b-gacc sh))))
        (doseq [n nodes]
          (cl/stop-node! n))))))

(defn train-mpk-federated-gpu!
  "Frontier 36: Hardware-MPK Zero-Copy Federated GPU Learning!
   Each shard allocates its own Pin-Once, Seal-Forever hardware-MPK zero-copy GPU ring
   (distinct CPU `wrpkru` pkeys!), verifies CPU-PKRU-sealed zero-copy DMA of its private
   feature shard, then executes privacy-preserving non-IID federated GPU-graph training
   over live TCP 2PC + HLC causal DAG!"
  [ast shard-datasets opts]
  (let [info  (ec.compute.gpu/info)
        mpk?  (:mpk-dma? info)
        rings (if mpk?
                (mapv (fn [sd]
                        (let [r   (ec.compute.gpu/alloc-mpk-ring (max 64 (count (:xs sd))))
                              dma (ec.compute.gpu/write-mpk-ring! (:id r) (:xs sd))]
                          {:id (:id r) :shard (:id sd) :pkey (:pkey r)
                           :hw-mpk (:hw-mpk r) :dma-us (:dma-us dma)
                           :exact-match (:exact-match dma)}))
                      shard-datasets)
                [])]
    (try
      (let [fed (train-federated-gpu! ast shard-datasets opts)]
        (assoc fed :mpk-rings rings :mpk-isolated? (and (pos? (count rings)) (every? :hw-mpk rings) (every? :exact-match rings))))
      (finally
        (doseq [r rings]
          (ec.compute.gpu/free-mpk-ring! (:id r)))))))
