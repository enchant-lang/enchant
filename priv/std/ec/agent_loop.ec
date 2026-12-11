(ns ^:native ec.agent-loop
  (:require [ec.edit :as edit]
            [ec.ml :as ml]
            [ec.smt :as smt]
            [ec.verify-rules :as rules]
            [ec.workbench :as wb]))

;; ============================================================================
;; ec.agent-loop — Autonomous Verifier-Gated Coding & Repair Loop
;;
;; 100% pure Enchant (0 lines of Rust).
;; Implements the neuro-symbolic safety boundary:
;;   1. `diagnose-source` — runs `ec.anf/inspect` + `ec.edit/synthesize-repro-forms`
;;      to locate every concolic witness and synthesize concrete failing `defexample`s.
;;   2. `gate-proposal!`  — applies a candidate structural edit transactionally,
;;      runs custom `ec.verify-rules` + kernel-checked `ec.smt`, and commits ONLY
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
   Commits atomically ONLY when syntax, `verify-rules`, and kernel-checked `ec.smt`
   all succeed; otherwise rolls back to byte-identical pre-patch disk contents.
   Optional `opts`:
     :rules   vector of `ec.verify-rules` predicates (default `[require-zero-witnesses]`)
     :smt-fn  (fn [sym next-src] {:proved bool ...}) optional SMT check"
  ([file-path sym candidate-code] (gate-proposal! file-path sym candidate-code {}))
  ([file-path sym candidate-code opts]
   (let [orig      (ec.fs/read file-path)
         rule-list (or (:rules opts) [(rules/require-zero-witnesses)])
         smt-fn    (:smt-fn opts)]
     (try
       (let [ed      (edit/apply-structural-edit! file-path sym candidate-code)
             next-s  (ec.fs/read file-path)
             rchk    (rules/check-source-with-rules next-s rule-list)
             smt-res (if (fn? smt-fn)
                       (smt-fn sym next-s)
                       (smt/prove-linear-bound sym "result" 0 100 0 10 50 -100000 100000))
             verdict (ml/verify-proposal
                       {:sym sym :code candidate-code}
                       (fn [_] (and (:ok rchk) (:proved smt-res))))]
         (if (:admitted verdict)
           {:status     :admitted
            :sym        sym
            :findings   []
            :smt-proved (:proved smt-res)
            :tx         (:tx ed)}
           (do
             (wb/rollback-tx! (:tx ed))
             {:status   :rejected-and-rolled-back
              :sym      sym
              :findings (:findings rchk)})))
       (catch e
         (when (not= (ec.fs/read file-path) orig)
           (ec.fs/write file-path orig))
         {:status :rejected-syntax
          :sym    sym
          :error  (str e)})))))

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
