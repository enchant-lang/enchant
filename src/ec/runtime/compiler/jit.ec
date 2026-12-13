(ns ^:native ec.runtime.compiler.jit
  (:require [ec.runtime.compiler.tiering :as at]
            [ec.runtime.compiler.profile       :as pgo]
            [ec.runtime.compiler.tune      :as tune]))

;; ============================================================================
;; ec.runtime.compiler.jit — Unified Adaptive JIT, PGO & Proof-Bounded Native Tuning Facade
;;
;; Consolidates the 3 small JIT/optimization modules (`ec.runtime.compiler.tiering`, `ec.runtime.compiler.profile`,
;; `ec.runtime.compiler.tune`) under one clean, discoverable `ec.runtime.compiler.jit` namespace while keeping
;; all original namespaces intact for backwards compatibility.
;; ============================================================================

(def audit-source       at/audit-source)
(def live-stats         at/live-stats)

(def record-observation pgo/record-observation)
(def call-specialized   pgo/call-specialized)

(def create-tunable!    tune/create-tunable!)
(def tune-toward!       tune/tune-toward!)
(def read-pinned        tune/read-pinned)
