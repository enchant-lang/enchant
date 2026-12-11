(ns ^:native ec.ui.live-dom
  (:require [ec.live-dom :as ldom]))

;; ============================================================================
;; ec.ui.live-dom — Canonical UI Namespace for Reactive DBSP Live-DOM (F3)
;; ============================================================================

(def render-group-row    ldom/render-group-row)
(def render-patches-html ldom/render-patches-html)
(def render-editable     ldom/render-editable-span)
(def render-page         ldom/render-page)
(def mount!              ldom/mount-app!)
(def stop!               ldom/stop-app!)
