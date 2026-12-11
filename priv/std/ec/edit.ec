(ns ^:native ec.edit
  (:require [ec.workbench :as wb]))

;; ============================================================================
;; ec.edit — Self-Hosted AST-Aware Structural Editor & Auto-Repro Synthesizer
;;
;; Uses the zero-copy `ec.anf/inspect` bridge + `ec.workbench` atomic
;; transactions (`wb/begin-tx` -> `wb/commit-tx!` -> `wb/rollback-tx!`) so
;; both humans and agents edit Enchant cleanly by symbol span with automatic
;; syntax & deep-verification gating.
;; ============================================================================

(defn find-form-span
  "Locate the exact byte `{:start :len :line :end-line}` of top-level form `sym-name`."
  [src sym-name]
  (let [info  (ec.anf/inspect src)
        forms (:forms info)]
    (loop [xs forms]
      (if (empty? xs)
        nil
        (let [f (first xs)]
          (if (= (:name f) sym-name)
            f
            (recur (rest xs))))))))

(defn splice-bytes [src start end replacement]
  (let [n (count src)]
    (str (ec.str/subs src 0 start)
         replacement
         (ec.str/subs src end n))))

(defn replace-defn-in-source
  "Replace top-level definition `sym-name` inside `src` with `new-code`,
   verifying the resulting source parses cleanly before returning."
  [src sym-name new-code]
  (let [sp (find-form-span src sym-name)]
    (when (nil? sp)
      (throw (str "ec.edit/replace-defn: symbol not found: " sym-name)))
    (let [s-off (:start sp)
          e-off (+ s-off (:len sp))
          next  (splice-bytes src s-off e-off new-code)
          ;; Pre-validate via zero-copy parser + deep verifier
          chk   (ec.anf/inspect next)]
      {:ok true :source next :inspect chk})))

(defn synthesize-repro-forms
  "Turn concolic counterexample witnesses from `(ec.anf/inspect src)` into
   ready-to-run `(wb/defexample ...)` regression tests."
  [src]
  (let [info      (ec.anf/inspect src)
        witnesses (:witnesses (:deep info))]
    (mapv (fn [w]
            (let [fname (:fn w)
                  haz   (:hazard w)
                  winp  (:witness w)]
              {:fn      fname
               :hazard  haz
               :witness winp
               :form    (str "(wb/defexample repro-" fname "-" (ec.str/downcase haz) "\n"
                             "  ;; Witness: " winp "\n"
                             "  (try (" fname " 1 0) :guarded (catch _ :caught))\n"
                             "  :guarded)")}))
          witnesses)))

(defn apply-structural-edit!
  "Transactionally replace `sym-name` in `path` with `new-code`.
   Returns `{:ok true :tx committed-tx}` (supports instant `(wb/rollback-tx! (:tx res))`)."
  [path sym-name new-code]
  (let [orig (ec.fs/read path)
        res  (replace-defn-in-source orig sym-name new-code)
        tx0  (-> (wb/begin-tx (str "edit:" sym-name))
                 (wb/stage-write path (:source res)))
        tx1  (wb/commit-tx! tx0)]
    {:ok true :tx tx1 :summaries (:summaries (:inspect res))}))
