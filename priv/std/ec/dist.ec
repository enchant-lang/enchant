(ns ^:native ec.dist
  (:require [ec.cluster          :as cl]
            [ec.cluster-debug    :as cdbg]
            [ec.dist.gpu-cluster :as gcl]
            [ec.immune           :as imm]
            [ec.sync             :as sync]))

;; ============================================================================
;; ec.dist — Unified Distributed Systems Facade
;;
;; Single clean entrypoint over Enchant's distributed modules:
;;   - `ec.cluster`          (TCP 2PC, choreography, partition chaos)
;;   - `ec.cluster-debug`    (HLC causal DAG time-travel & distributed shrinking)
;;   - `ec.sync`             (offline-first bitemporal edge<->server sync)
;;   - `ec.immune`           (self-healing autonomous cluster repair)
;;   - `ec.dist.gpu-cluster` (sharded GPU clusters & federated GPU training)
;; ============================================================================

(def start-node!         cl/start-node!)
(def stop-node!          cl/stop-node!)
(def transact-2pc!       cl/transact-2pc!)
(def simulate-partition  cl/simulate-partition)

(def new-recorder        cdbg/new-recorder)
(def record-event!       cdbg/record-event!)
(def stitch-causal-dag   cdbg/stitch-causal-dag)
(def snapshot-cluster    cdbg/snapshot-cluster)

(def make-replica        sync/make-replica)
(def sync-now!           sync/sync-now!)

(def diagnose-and-shrink imm/diagnose-and-shrink)

(def start-gpu-cluster!  gcl/start-cluster!)
(def transact-gpu!       gcl/transact-sharded!)
(def stop-gpu-cluster!   gcl/stop-cluster!)
(def train-federated!    gcl/train-federated-gpu!)
(def train-mpk-federated! gcl/train-mpk-federated-gpu!)
