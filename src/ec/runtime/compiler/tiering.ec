(ns ^:native ec.runtime.compiler.tiering)

;; ============================================================================
;; ec.runtime.compiler.tiering — Self-Hosted Adaptive JIT Policy & Telemetry Advisor
;;
;; Pairs with `ec_vm.rs`'s 1-instruction call counter & Option C x86_64 auto-tier
;; compiler (call #64 promotion + inline `jo deopt` hardware overflow guard).
;; Provides static eligibility audits (`audit-source`) and live JIT telemetry.
;; ============================================================================

(defn audit-source
  "Inspect `src` via `ec.anf/inspect` and classify every `defn` as
   `:tier1-eligible` (pure + unboxable + 0 witnesses) vs `:tier0-only`."
  [src]
  (let [info (ec.anf/inspect src)
        wits (set (mapv :fn (:witnesses (:deep info))))]
    (mapv (fn [sm]
            (let [ok? (and (:pure sm)
                           (:unbox? sm)
                           (not (contains? wits (:name sm))))]
              {:name     (:name sm)
               :eligible ok?
               :tier     (if ok? :tier1-eligible :tier0-only)
               :ret-tag  (:ret-tag sm)}))
          (:summaries info))))

(defn live-stats []
  (ec.runtime.compiler.jit/tier-stats))
