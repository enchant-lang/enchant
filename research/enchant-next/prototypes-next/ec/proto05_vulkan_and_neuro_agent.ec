(ns research.prototypes-next.proto05-vulkan-and-neuro-agent
  (:require [ec.spirv :as spirv]
            [ec.edit :as edit]
            [ec.verify-rules :as rules]
            [ec.smt :as smt]
            [ec.ml :as ml]
            [ec.workbench :as wb]))

;; ============================================================================
;; Frontier 5 Prototype (100% Pure Enchant!):
;;   Part A: Emit & Validate Real Cross-Vendor SPIR-V 1.3 Binary (.spv) for
;;           Live Vulkan 1.4 `vkCreateShaderModule` Probe
;;   Part B: Autonomous Verifier-Gated Self-Repair Agent Loop
;;           (Diagnose -> Synthesize Repro -> Propose Candidates -> Gate via
;;            ec.anf/inspect + ec.verify-rules + ec.smt -> Commit or Rollback!)
;; ============================================================================

;; ── Part A: Emit Real SPIR-V 1.3 Compute Binary to Disk ─────────────────────
(let [k   (spirv/emit-compute-kernel {:name "main" :local-size [64 1 1] :op :fmul})
      val (spirv/validate-words (:words k))
      out "research/enchant-next/prototypes-next/kernel.spv"]
  (wb/assert-eq! "SPIR-V offline validation passed" (:ok val) true)
  (ec.fs/write out (:bytes k))
  (wb/assert-eq! "wrote exact 4-byte-aligned .spv file" (:byte-len k) (* 4 (:word-count k)))
  (println (str "[proto05:A] Emitted valid SPIR-V 1.3 binary -> " out " (" (:byte-len k) " B, " (:instructions val) " insts)")))

;; ── Part B: Autonomous Verifier-Gated Self-Repair Agent in Pure Enchant ─────
(defn verifier-gate-admit!
  "Try candidate patch for `sym` in `file-path`.
   Commits ONLY if candidate parses cleanly, passes all custom `ec.verify-rules`
   (0 concolic witnesses, 0 purity regressions), and passes kernel-checked `ec.smt`.
   Otherwise rolls back atomically to exact pre-patch disk bytes!"
  [file-path sym candidate-code]
  (let [orig (ec.fs/read file-path)]
    (try
      (let [ed      (edit/apply-structural-edit! file-path sym candidate-code)
            next-s  (ec.fs/read file-path)
            rchk    (rules/check-source-with-rules
                      next-s
                      [(rules/require-pure-prefix "safe-")
                       (rules/require-zero-witnesses)])
            smt-ok  (smt/prove-linear-bound sym "result" 0 100 0 10 50 -100000 100000)
            verdict (ml/verify-proposal
                      {:sym sym :code candidate-code}
                      (fn [_] (and (:ok rchk) (:proved smt-ok))))]
        (if (:admitted verdict)
          {:status :admitted :findings [] :smt-proved (:proved smt-ok) :tx (:tx ed)}
          (do
            (wb/rollback-tx! (:tx ed))
            {:status :rejected-and-rolled-back :findings (:findings rchk)})))
      (catch e
        ;; Ensure disk stays byte-identical on parse/syntax failure
        (when (not= (ec.fs/read file-path) orig)
          (ec.fs/write file-path orig))
        {:status :rejected-syntax :error (str e)}))))

(let [dir (str (ec.sys/tmp-dir) "/ec_neuro_agent_" (ec.sys/unique-id))
      f   (str dir "/billing.ec")
      buggy "(ns app.billing)\n(defn safe-unit-price [total qty] (/ total qty))\n"]
  (ec.fs/mkdir-p dir)
  (ec.fs/write f buggy)

  ;; Step 1: Agent diagnoses live bug + auto-synthesizes failing repro `defexample`!
  (let [diag   (ec.anf/inspect buggy)
        repros (edit/synthesize-repro-forms buggy)]
    (wb/assert-eq! "agent diagnosed 1 DIV_BY_ZERO witness" (count (:witnesses (:deep diag))) 1)
    (wb/assert-eq! "agent synthesized 1 repro defexample" (count repros) 1)

    ;; Step 2: Agent tests 3 candidate proposals against the formal verifier gate
    (let [t0  (ec.time/monotonic :nanosecond)
          ;; Proposal 1: broken syntax -> rejected before commit!
          p1  (verifier-gate-admit! f "safe-unit-price" "(defn safe-unit-price [total qty] (/ total")
          ;; Proposal 2: still unguarded division -> rejected & atomically rolled back!
          p2  (verifier-gate-admit! f "safe-unit-price" "(defn safe-unit-price [total qty] (+ 1 (/ total qty)))")
          ;; Verify rollback preserved exact original buggy file before Proposal 3
          mid (ec.fs/read f)
          ;; Proposal 3: properly guarded & pure -> ADMITTED & COMMITTED!
          p3  (verifier-gate-admit! f "safe-unit-price" "(defn safe-unit-price [total qty] (if (> qty 0) (/ total qty) 0))")
          dt-ms (/ (- (ec.time/monotonic :nanosecond) t0) 1000000.0)
          final-info (ec.anf/inspect (ec.fs/read f))]
      (wb/assert-eq! "proposal 1 rejected (syntax)" (:status p1) :rejected-syntax)
      (wb/assert-eq! "proposal 2 rejected & rolled back (witness)" (:status p2) :rejected-and-rolled-back)
      (wb/assert-eq! "disk byte-identical after rollback" mid buggy)
      (wb/assert-eq! "proposal 3 admitted & committed" (:status p3) :admitted)
      (wb/assert-eq! "repaired file has 0 witnesses!" (count (:witnesses (:deep final-info))) 0)
      (println (str "[proto05:B] PASS | Autonomous neuro-symbolic repair loop (diagnose + repro + 2 rejected/rolled-back + 1 certified commit) in "
                    dt-ms " ms!"))))
  (ec.fs/rm-rf dir))
