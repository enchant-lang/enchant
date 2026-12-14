; typecheck.bl — inter-procedural type checking over the call graph.
;
; ── What it adds ────────────────────────────────────────────────────────
;
; The single-function type checker (typed.bl) treats every callee's result as
; `any`, so a type error that only appears ACROSS a call is invisible:
;
;     (defn mk [] :a-keyword)
;     (defn use-it [] (erlang/+ 1 (mk)))   ; + on a keyword — but mk's return
;                                          ; is `any` to a local checker
;
; This checker reads system.analyze's summaries, where mk's :returns is #{:kw},
; and flows that into the argument position of erlang:+ — whose arguments must
; be numeric. The disjoint meet (#{:kw} ∩ #{:int :float} = ∅) is the warning.
;
; It is ADDITIVE: typed.bl keeps its position-precise, single-function evidence
; and hover untouched. This pass answers a different question (cross-call value
; flow) and reports through the SAME :ann positions, so its warnings render with
; the same carets.

(ns system.typecheck
  (:require [system.ir :as ir]
            [system.summary :as summary]
            [system.analyze :as analyze]
            [errors]))

(def rt :Elixir.BeamLisp.Ns.Rt)

; host ops whose arguments carry a type constraint: [mod fun] → required tagset.
; Only the ops where a wrong type is a genuine error; extended as needed.
(def arg-constraint
  {[:erlang :+] #{:int :float} [:erlang :-] #{:int :float}
   [:erlang :*] #{:int :float} [:erlang :div] #{:int} [:erlang :rem] #{:int}})

(defn- disjoint? [need got]
  ; got ⊆ any is fine; a warning only when the two sets cannot overlap AND got
  ; is a concrete (non-universal) set — an unknown `any` argument stays silent.
  (and (not (empty? got))
       (empty? (filter (fn [t] (contains? need t)) (into [] got)))))

(defn- call-warnings [known node]
  (when-let [required (and (= :remote (:op node))
                           (get arg-constraint [(:mod node) (:fun node)]))]
    (reduce (fn [warnings arg]
              (let [inferred (summary/returns-tag known arg)]
                (if (disjoint? required inferred)
                  (let [warning (errors/node->warning :type-mismatch arg
                                  (str "type error: " (:fun node) " expects "
                                       (pr-str (into [] required)) ", got "
                                       (pr-str (into [] inferred))))]
                    (if (nil? warning) warnings (cons warning warnings)))
                  warnings)))
            () (:args node))))

(defn- check-bodies [known roots]
  (loop [pending roots warnings ()]
    (if (ec.core.compare/equivalent? pending ()) (lists/reverse warnings)
      (let [node (ec.core.collections.seq/first pending) remaining (ec.core.collections.seq/rest pending)]
        (if (ir/node? node)
          (let [here (call-warnings known node)]
            (recur (lists/append (ir/child-nodes node) remaining)
                   (if (seq here) (lists/reverse here warnings) warnings)))
          (recur remaining warnings))))))

(defn check-source*
  "Inter-procedural type warnings over tables the caller already computed:
   `known` = {fn → :returns tagset}, `bodies` = {fn → fn-bodies entry}. EVERY
   clause of a multi-arity fn is checked, so a type error in a later arity is
   reported instead of being read as a clean first body; a legacy
   `{fn → {:body anf}}` map still checks its one body. A caller that HOLDS the
   whole-program analysis (the language server, via lsp/analyzed) checks without
   analyzing a second time; `check-source` is this over a fresh analysis — the
   two must stay in step, which the lsp suite asserts."
  [known bodies]
  (let [roots (BeamLisp.CompilerData/eager_mapcat
                (fn [entry]
                  (BeamLisp.CompilerData/eager_map :body (ir/program-clauses (second entry))))
                bodies)]
    (check-bodies known roots)))

(defn check-source
  "Inter-procedural type warnings for `src`. Uses whole-program summaries so a
   callee's return type flows into its call sites. Returns a list of warning
   maps (render with errors/render)."
  [src]
  (let [summaries (analyze/analyze src)
        known (reduce (fn [m [name s]] (assoc m name (:returns s))) {} (into [] summaries))]
    (check-source* known (analyze/fn-bodies src))))
