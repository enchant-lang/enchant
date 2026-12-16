(ns ^:native compute.npu
  "Discover NPU accelerators, dispatch verified overlays, and place rollouts."
  (:require [compute.backend.npu.place :as place]))

(defn available?
  "Return true when an XDNA/NPU accelerator device is available on this host."
  []
  (ec.npu/available?))

(defn probe
  "Inspect NPU device availability and hardware capabilities."
  []
  (ec.npu/probe))

(defn create-placed-llm!
  "Load a GGUF model on CPU and, when an NPU and overlay exist, on the NPU tier."
  [gguf opts]
  (place/create-placed-llm! gguf opts))

(defn decide
  "Pure placement decision from measured CPU and NPU probe results at batch width `k`.
   Admits the NPU only when verified cells show zero mismatches, and selects it
   only when throughput exceeds CPU at width `k`."
  [k cpu-p npu-p]
  (place/decide k cpu-p npu-p))

(defn calibrate!
  "Measure CPU and NPU tiers at batch width `k` and record the `:placement` decision."
  [placed k prompt]
  (place/calibrate! placed k prompt))

(defn force
  "Override tier selection on a placed handle with an explicit `:cpu` or `:npu` tier."
  [placed tier]
  (place/force placed tier))

(defn rollouts-placed!
  "Run rollouts on whichever tier `calibrate!` or `force` selected."
  [placed prompt opts]
  (place/rollouts-placed! placed prompt opts))
