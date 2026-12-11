(ns ^:native ec.jit
  (:require [ec.auto-tier :as at]
            [ec.pgo       :as pgo]
            [ec.tune      :as tune]))

;; ============================================================================
;; ec.jit — Unified Adaptive JIT, PGO & Proof-Bounded Native Tuning Facade
;;
;; Consolidates the 3 small JIT/optimization modules (`ec.auto-tier`, `ec.pgo`,
;; `ec.tune`) under one clean, discoverable `ec.jit` namespace while keeping
;; all original namespaces intact for backwards compatibility.
;; ============================================================================

(def audit-source       at/audit-source)
(def live-stats         at/live-stats)

(def record-observation pgo/record-observation)
(def call-specialized   pgo/call-specialized)

(def create-tunable!    tune/create-tunable!)
(def tune-toward!       tune/tune-toward!)
(def read-pinned        tune/read-pinned)
