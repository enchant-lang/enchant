(ns ec.dbsp-graph
  (:require [ec.dbsp :as dbsp]))

;; ============================================================================
;; ec.dbsp-graph — Backwards-Compatible Facade over Unified `ec.dbsp`
;; ============================================================================

(def optimize-plan  dbsp/optimize-plan)
(def compile-view   dbsp/compile-view)
(def set-join-right dbsp/set-join-right)
(def step-delta     dbsp/step-pipeline)
(def step-batch     dbsp/step-batch)
