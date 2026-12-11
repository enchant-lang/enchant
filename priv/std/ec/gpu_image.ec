(ns ^:native ec.gpu-image
  (:require [ec.gpu.mirror :as gm]))

;; Backwards-compatible facade -> canonical `ec.gpu.mirror` namespace.
(def create-mirror!        gm/create-mirror!)
(def register-shader!      gm/register-shader!)
(def patch-delta!          gm/patch-delta!)
(def steer-params!         gm/steer-params!)
(def run-pass!             gm/run-pass!)
(def speculative-eval!     gm/speculative-eval!)
(def stats                 gm/stats)
(def destroy-mirror!       gm/destroy-mirror!)
(def patch-dirty-indirect! gm/patch-dirty-indirect!)
