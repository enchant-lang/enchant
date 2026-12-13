(ns ^:native ec.compute.gpu.daemon
  (:require [ec.concurrent.cluster.gpu :as gcl]
            [ec.compute.gpu.sidecar      :as sc]))

;; Backwards-compatible facade -> canonical `ec.compute.gpu.sidecar` & `ec.concurrent.cluster.gpu`.
(def start-gpu-sidecar!         sc/start-sidecar!)
(def sidecar-dirty!             sc/dirty!)
(def stop-gpu-sidecar!          sc/stop-sidecar!)
(def start-mpk-gpu-daemon!      sc/start-mpk-daemon!)
(def tenant-dma!                sc/tenant-dma!)
(def stop-mpk-gpu-daemon!       sc/stop-mpk-daemon!)
(def start-sharded-gpu-cluster! gcl/start-cluster!)
(def transact-sharded-gpu!      gcl/transact-sharded!)
(def stop-sharded-gpu-cluster!  gcl/stop-cluster!)
(def train-federated-gpu!       gcl/train-federated-gpu!)
