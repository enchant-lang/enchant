(ns ^:native ec.gpu-daemon
  (:require [ec.dist.gpu-cluster :as gcl]
            [ec.gpu.sidecar      :as sc]))

;; Backwards-compatible facade -> canonical `ec.gpu.sidecar` & `ec.dist.gpu-cluster`.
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
