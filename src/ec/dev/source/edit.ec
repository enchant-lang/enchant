(ns ^:native ec.dev.source.edit
  (:require [ec.dev.source.transaction]))

;; ============================================================================
;; ec.dev.source.edit — Self-Hosted AST-Aware Structural Editor & Auto-Repro Synthesizer
;;
;; Uses the zero-copy `ec.anf/inspect` bridge + `ec.dev.source.transaction` atomic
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
  (let [n (ec.str/byte-size src)]
    (str (ec.str/byte-slice src 0 start)
         replacement
         (ec.str/byte-slice src end n))))

(defn replace-defn-in-source
  "Replace top-level definition `sym-name` inside `src` with `new-code`,
   verifying the resulting source parses cleanly before returning."
  ([src sym-name new-code] (replace-defn-in-source "" src sym-name new-code))
  ([path src sym-name new-code]
  (let [sp (find-form-span (ec.anf/source-view path src) sym-name)
        replacement (:forms (ec.anf/inspect new-code))]
    (when-not (= [sym-name] (mapv :name replacement)) (throw "replacement must define the selected name"))
    (when (nil? sp)
      (throw (str "ec.dev.source.edit/replace-defn: symbol not found: " sym-name)))
    (let [s-off (:start sp)
          e-off (+ s-off (:len sp))
          next  (splice-bytes src s-off e-off new-code)
          ;; Pre-validate via zero-copy parser + deep verifier
          chk   (ec.anf/inspect (ec.anf/source-view path next))]
      {:ok true :source next :inspect chk}))))

(defn synthesize-repro-forms
  "Turn concolic counterexample witnesses from `(ec.anf/inspect src)` into
   ready-to-run `(ec.dev.check.test/defexample ...)` regression tests."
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
               :form    (str "(ec.dev.check.test/defexample repro-" fname "-" (ec.str/downcase haz) "\n"
                             "  ;; Witness: " winp "\n"
                             "  (try (" fname " 1 0) :guarded (catch _ :caught))\n"
                             "  :guarded)")}))
          witnesses)))

(defn apply-structural-edit!
  "Transactionally replace `sym-name` in `path` with `new-code`.
   Returns `{:ok true :tx committed-tx}` (supports instant `(wb/rollback-tx! (:tx res))`)."
  [path sym-name new-code]
  (let [orig (ec.io.fs/read path)
        res  (replace-defn-in-source path orig sym-name new-code)
        witnesses (filterv #(= sym-name (:fn %)) (:witnesses (:deep (:inspect res))))
        _ (when (seq witnesses) (throw (str "verification refused " sym-name " " (pr-str witnesses))))
        tx0  (-> (ec.dev.source.transaction/begin-tx (str "edit:" sym-name))
                 (ec.dev.source.transaction/stage-write path (:source res) {:existed true :content orig}))
        tx1  (ec.dev.source.transaction/commit-tx! tx0)]
    {:ok true :tx tx1 :summaries (:summaries (:inspect res))}))


(defn append-definition [path document code]
  (let [body (if (ec.str/ends-with? path ".org")
               (str "#+begin_src enchant\n" code "\n#+end_src")
               (if (ec.str/ends-with? path ".md")
                 (str "```enchant\n" code "\n```") code))]
    (str (ec.str/trim-right document) "\n\n" body "\n")))
