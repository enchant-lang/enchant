(ns ^:native ec.dev.tools.agent
  (:require [ec.dev.source.edit :as edit]
            [ec.compute.ml :as ml]
            [ec.dev.check.verify.rules :as rules]
            [ec.dev.source.transaction]))

;; ============================================================================
;; ec.dev.tools.agent — Autonomous Verifier-Gated Coding & Repair Loop
;;
;; 100% pure Enchant (0 lines of Rust).
;; Implements the neuro-symbolic safety boundary:
;;   1. `diagnose-source` — runs `ec.anf/inspect` + `ec.dev.source.edit/synthesize-repro-forms`
;;      to locate every concolic witness and synthesize concrete failing `defexample`s.
;;   2. `gate-proposal!`  — applies a candidate structural edit transactionally,
;;      runs custom `ec.dev.check.verify.rules` + kernel-checked `ec.dev.check.verify.solver`, and commits ONLY
;;      on formal admission; otherwise rolls back atomically to byte-identical disk!
;;   3. `run-repair-loop!` — iterates candidate patches until first certified commit.
;; ============================================================================

(defn diagnose-source
  "Diagnose `src` via `ec.anf/inspect` and auto-synthesize concrete failing
   `defexample` repro forms for any discovered concolic witnesses."
  [src]
  (let [info   (ec.anf/inspect src)
        wits   (:witnesses (:deep info))
        repros (edit/synthesize-repro-forms src)]
    {:ok        (empty? wits)
     :witnesses wits
     :repros    repros
     :summaries (:summaries info)}))

(defn gate-proposal!
  "Test a candidate replacement `candidate-code` for `sym` in `file-path`.
   Commits atomically ONLY when syntax, `verify-rules`, and kernel-checked `ec.dev.check.verify.solver`
   all succeed; otherwise rolls back to byte-identical pre-patch disk contents.
   Optional `opts`:
     :rules   vector of `ec.dev.check.verify.rules` predicates (default `[require-zero-witnesses]`)
     :smt-fn  (fn [sym next-src] {:proved bool ...}) optional SMT check"
  ([file-path sym candidate-code] (gate-proposal! file-path sym candidate-code {}))
  ([file-path sym candidate-code opts]
   (let [orig      (ec.io.fs/read file-path)
         rule-list (or (:rules opts) [(rules/require-zero-witnesses)])
         smt-fn    (:smt-fn opts)]
     (try
       (let [edit (edit/replace-defn-in-source file-path orig sym candidate-code)
             next-s (:source edit)
             code (ec.anf/source-view file-path next-s)
             rchk (rules/check-source-with-rules code rule-list)
             proof (when (fn? smt-fn) (smt-fn sym code))
             verdict (ml/verify-proposal {:sym sym :code candidate-code}
                       (fn [_] (and (:ok rchk) (or (nil? smt-fn) (:proved proof)))))]
         (if (:admitted verdict)
           (let [proposal (ec.dev.source.transaction/stage-write (ec.dev.source.transaction/begin-tx (str "repair " sym))
                            file-path next-s {:existed true :content orig})]
             (try
               {:status :admitted :sym sym :findings [] :smt-proved (:proved proof)
                :tx (ec.dev.source.transaction/commit-tx! proposal)}
               (catch e {:status :commit-refused :sym sym :error (str e)})))
           ;; Keep the public status for callers. Rejection now precedes disk I/O.
           {:status :rejected-and-rolled-back :sym sym :findings (:findings rchk)}))
       (catch e {:status :rejected-syntax :sym sym :error (str e)})))))

(defn run-repair-loop!
  "Iterate `candidates` (vector of replacement source strings for `sym` in `file-path`)
   through `gate-proposal!`, stopping immediately at the first formally admitted commit."
  ([file-path sym candidates] (run-repair-loop! file-path sym candidates {}))
  ([file-path sym candidates opts]
   (loop [idx     0
          history []]
     (if (>= idx (count candidates))
       {:status   :exhausted
        :sym      sym
        :attempts idx
        :history  history}
       (let [cand (nth candidates idx)
             res  (gate-proposal! file-path sym cand opts)
             h2   (conj history (assoc res :attempt (+ idx 1)))]
         (if (= (:status res) :admitted)
           {:status        :repaired
            :sym           sym
            :attempts      (+ idx 1)
            :admitted-code cand
            :smt-proved    (:smt-proved res)
            :history       h2}
           (recur (+ idx 1) h2)))))))
