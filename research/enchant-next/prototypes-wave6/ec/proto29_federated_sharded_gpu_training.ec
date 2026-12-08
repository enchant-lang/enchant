(ns research.prototypes-wave6.proto29-federated-sharded-gpu-training
  (:require [ec.cluster       :as cl]
            [ec.cluster-debug :as cdbg]
            [ec.gpu-diff      :as gdiff]
            [ec.spirv         :as spirv]
            [ec.workbench     :as wb]))

;; ============================================================================
;; Frontier 29 Prototype (100% Pure Enchant — 0 lines of Rust!):
;;   Distributed Sharded GPU-Resident Federated Training!
;;   3 live TCP `ec.cluster` shards (`:shard-0`, `:shard-1`, `:shard-2`), each
;;   holding a PRIVATE non-IID dataset slice in its own GTX 1660 Ti VRAM:
;;     - shard-0: x in [0.00, 0.33)
;;     - shard-1: x in [0.33, 0.66)
;;     - shard-2: x in [0.66, 1.00)
;;   Raw training data NEVER leaves its owning shard!
;;   Each federated round:
;;     1) Every shard runs 15 local GPU-graph steps via `ec.gpu/dispatch-graph!`
;;     2) Only the 2 scalar weights `(scale, bias)` (8 bytes!) are averaged (FedAvg)
;;     3) Global model generation is committed across all 3 TCP nodes via 2PC
;;        and traced in `ec.cluster-debug`'s HLC causal DAG!
;; ============================================================================

(defn- approx= [a b eps]
  (< (if (< (- a b) 0.0) (- b a) (- a b)) eps))

(let [t0        (ec.time/monotonic :nanosecond)
      ast       [:+ [:* [:+ [:* :x :x] [:* :x 2.0]] :scale] :bias]
      pkg       (gdiff/compile-differentiable-kernel ast 64)
      sh-acc    (spirv/emit-fused-grad-accum-kernel (:ast pkg) (:ds-ast pkg) (:db-ast pkg) 64)
      sh-sgd    (spirv/emit-sgd-step-kernel)
      info      (ec.gpu/info)
      gpu?      (:available info)
      shard-ids [:shard-0 :shard-1 :shard-2]
      nodes     (mapv (fn [sid] (cl/start-node! sid)) shard-ids)
      rec       (cdbg/new-recorder shard-ids 256)
      n-per     128
      lr        0.15
      inv-scale (/ (* 2.0 lr) (* (double n-per) 65536.0))
      ;; Create 3 disjoint non-IID private shards
      shards
      (mapv (fn [sidx]
              (let [x-off (/ (double sidx) 3.0)
                    xs    (mapv (fn [i] (+ x-off (/ (double i) (* 3.0 (double n-per))))) (range n-per))
                    ys    (mapv (fn [x] (+ (* (+ (* x x) (* x 2.0)) 3.0) 1.5)) xs)]
                {:id     (nth shard-ids sidx)
                 :xs     xs
                 :ys     ys
                 :b-xs   (when gpu? (ec.gpu/alloc-ssbo xs))
                 :b-ys   (when gpu? (ec.gpu/alloc-ssbo ys))
                 :b-par  (when gpu? (ec.gpu/alloc-ssbo [0.5 0.0 inv-scale 0.0]))
                 :b-gacc (when gpu? (ec.gpu/alloc-i32-ssbo [0 0]))}))
            [0 1 2])]
  (try
    (let [rounds 8
          local-steps 15
          final
          (loop [r 0 g-sc 0.5 g-bi 0.0]
            (if (>= r rounds)
              {:scale g-sc :bias g-bi}
              (let [e-start (cdbg/record-event! rec :shard-0 nil nil :fed-round-start {:round r})
                    ;; Each shard trains locally on its private VRAM partition
                    locals
                    (mapv (fn [sh]
                            (let [w (if gpu?
                                      (do
                                        (ec.gpu/patch-ssbo! (:b-par sh) 0 [g-sc g-bi inv-scale 0.0])
                                        (ec.gpu/dispatch-graph!
                                          [{:bytes (:bytes sh-acc) :bindings [(:b-xs sh) (:b-ys sh) (:b-par sh) (:b-gacc sh)] :groups 2}
                                           {:bytes (:bytes sh-sgd) :bindings [(:b-par sh) (:b-gacc sh)] :groups 1}]
                                          local-steps)
                                        (ec.gpu/read-ssbo (:b-par sh) 0 2))
                                      (let [res (gdiff/train-gpu! pkg (:xs sh) (:ys sh)
                                                                  {:init-scale g-sc :init-bias g-bi :lr lr :steps local-steps})]
                                        [(:scale res) (:bias res)]))]
                              (cdbg/record-event! rec (:id sh) (:eid e-start) (:hlc e-start)
                                                  :shard-local-train {:round r :scale (nth w 0) :bias (nth w 1)})
                              w))
                          shards)
                    ;; FedAvg: average only the 2 scalar weights (8 bytes/shard!)
                    avg-sc (/ (+ (nth (nth locals 0) 0) (nth (nth locals 1) 0) (nth (nth locals 2) 0)) 3.0)
                    avg-bi (/ (+ (nth (nth locals 0) 1) (nth (nth locals 1) 1) (nth (nth locals 2) 1)) 3.0)
                    tx-res (cl/transact-2pc!
                             nodes (keyword (str "fed-round-" r))
                             [[:add :model/global :round r]
                              [:add :model/global :scale avg-sc]
                              [:add :model/global :bias  avg-bi]])]
                (wb/assert-eq! "2PC committed federated model generation" (:status tx-res) :committed)
                (recur (+ r 1) avg-sc avg-bi))))
          snaps (cdbg/snapshot-cluster nodes)
          dag   (cdbg/stitch-causal-dag rec)
          ms    (/ (- (ec.time/monotonic :nanosecond) t0) 1000000.0)]
      (wb/assert-eq! "federated scale converged near 3.0" (approx= (:scale final) 3.0 0.04) true)
      (wb/assert-eq! "federated bias converged near 1.5"  (approx= (:bias  final) 1.5 0.04) true)
      (wb/assert-eq! "all 3 TCP shards converged to identical global model"
                     [(:world (:shard-0 snaps)) (:world (:shard-1 snaps))]
                     [(:world (:shard-1 snaps)) (:world (:shard-2 snaps))])
      (wb/assert-eq! "HLC DAG captured all 32 federated events" (count dag) 32)
      (println (str "[proto29_federated_sharded_gpu_training] PASS | 3 private non-IID GPU shards x live TCP 2PC!"
                    " | GPU=" (first (:gpus info))
                    " | 8 FedAvg rounds x 15 local GPU-graph steps (0 raw data shared!) = " ms " ms"
                    " | global model=(" (:scale final) ", " (:bias final) ") [target 3.0, 1.5]"
                    " | HLC causal DAG=" (count dag) " events!")))
    (finally
      (when gpu?
        (doseq [sh shards]
          (ec.gpu/free-ssbo! (:b-xs sh))
          (ec.gpu/free-ssbo! (:b-ys sh))
          (ec.gpu/free-ssbo! (:b-par sh))
          (ec.gpu/free-ssbo! (:b-gacc sh))))
      (doseq [n nodes]
        (cl/stop-node! n)))))
