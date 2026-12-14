(ns ^:native ui.render.web.gpu.dom
  (:require [ui.render.web.gpu :as gld]))

;; ============================================================================
;; ui.render.web.gpu.dom — Canonical UI Namespace for GPU-Resident DBSP Live-DOM (F24)
;; ============================================================================

(def mount!        gld/mount-gpu-live-dom!)
(def push-delta!   gld/push-gpu-delta!)
(def putback-lens! gld/putback-lens!)
(def as-of-tx      gld/as-of-tx)
(def stop!         gld/stop-gpu-live-dom!)
