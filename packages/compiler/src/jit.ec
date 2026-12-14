(ns ^:native compiler.jit
  (:require [compiler.tiering :as at]
            [compiler.profile       :as pgo]
            [compiler.tune      :as tune]))

;; ============================================================================
;; compiler.jit — Unified Adaptive JIT, PGO & Proof-Bounded Native Tuning Facade
;;
;; Consolidates the 3 small JIT/optimization modules (`compiler.tiering`, `compiler.profile`,
;; `compiler.tune`) under one clean, discoverable `compiler.jit` namespace while keeping
;; all original namespaces intact for backwards compatibility.
;; ============================================================================

(def audit-source       at/audit-source)
(def live-stats         at/live-stats)

(def record-observation pgo/record-observation)
(def call-specialized   pgo/call-specialized)

(def create-tunable!    tune/create-tunable!)
(def tune-toward!       tune/tune-toward!)
(def read-pinned        tune/read-pinned)
