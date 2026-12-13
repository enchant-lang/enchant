(ns ^:native ec.runtime.concurrent.distribution
  (:require [ec.runtime.cluster          :as cl]
            [ec.runtime.cluster.trace    :as cdbg]
            [ec.runtime.cluster.gpu :as gcl]
            [ec.runtime.cluster.recovery           :as imm]
            [ec.runtime.cluster.sync             :as sync]))

;; ============================================================================
;; ec.runtime.concurrent.distribution — Unified Distributed Systems Facade
;;
;; Single clean entrypoint over Enchant's distributed modules:
;;   - `ec.runtime.cluster`          (TCP 2PC, choreography, partition chaos)
;;   - `ec.runtime.cluster.trace`    (HLC causal DAG time-travel & distributed shrinking)
;;   - `ec.runtime.cluster.sync`             (offline-first bitemporal edge<->server sync)
;;   - `ec.runtime.cluster.recovery`           (self-healing autonomous cluster repair)
;;   - `ec.runtime.cluster.gpu` (sharded GPU clusters & federated GPU training)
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
