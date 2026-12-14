; analyze.bl — the whole-program inter-procedural pass. ONE call graph, ONE
; fixpoint, feeding every engine.
;
; ── What it produces ────────────────────────────────────────────────────
;
; Given a source, analyze builds {fn-name → summary} where each summary
; ({:footprint :terminates :returns :calls}) is computed with EVERY callee's
; summary substituted — the inter-procedural closure of system.summary. A
; caller's footprint now includes its callees' footprints; a caller's return
; type flows from its callees' returns; a higher-order call is resolved through
; the flow facts (0-CFA) so a function reached only through a parameter is still
; in the graph. A multi-clause fn — same-arity alternatives or arity variants —
; is summarized over the UNION of its clauses: footprint, calls and returns
; join, and one clause's opacity makes the whole fn opaque (fail-closed).
;
; ── Why a fixpoint ──────────────────────────────────────────────────────
;
; Summaries are mutually dependent: f's footprint depends on g's, and with
; recursion g's may depend on f's. So we iterate: start every function at the
; empty/bottom summary, recompute all summaries from the current table, repeat
; until nothing changes. Monotonicity (footprints only grow toward
; :opaque-world, tagsets toward `any`) guarantees a fixpoint; a round cap is the
; belt-and-suspenders bound.
;
; ── Soundness ───────────────────────────────────────────────────────────
;
; A function truly reachable only at runtime (chosen by I/O) stays unresolved —
; the flow set for its call site is empty and the call contributes
; :opaque-world / `any`. Sound over-approximation: the graph never MISSES a
; statically-knowable edge and never INVENTS one it cannot justify.

(ns system.analyze
  (:require [system.ir :as ir]
            [system.summary :as summary]
            [system.footprint :as fp]
            [compiler :as c]
            [typed] [data.worklist :as worklist] [runtime.activity :as activity]))

(def rt :Elixir.BeamLisp.Ns.Rt)

; ── extract every function body as ANF ───────────────────────────────────

(defn- headname [form]
  (let [f (typed/node-form form)]
    (if (= :list (typed/node-tag f))
      (let [its (typed/node-items f)]
        (if (and (seq its) (= :symbol (typed/node-tag (typed/node-form (first its)))))
          (typed/node-name (typed/node-form (first its))) nil))
      nil)))

(def top-name
  "The synthetic function a file's top-level forms are analyzed as. Script
   files — examples, tasks, wry handlers — run their meat OUTSIDE any defn;
   without this name every analysis (hover, references, dead-code) is blind
   to exactly the code a script file is made of. Matches the `<top>` caller
   the codebase db and `bl ask` already print."
  "<top>")

(def ^:private top-skip-heads
  "Top-level forms that are declarations, not code: the reader handles them,
   they have no place in the synthetic function's body."
  #{"ns" "require" "defn" "defn-"})

(defn- scaffold-clauses
  "Every clause body the self scaffold `n` carries. The scaffold's inner fn
   holds one clause per same-arity spelling, so a same-arity `[x]`/`[y]`
   clause pair compiled through ONE scaffold yields BOTH of them, not just
   the first."
  [n]
  (:clauses (ir/scaffold-inner n)))

(defn- peeled-clauses
  "Every clause a compiled `(fn …)` carries — the self scaffold's inner fn, or
   EVERY scaffold in the `$blfn` dispatch tuple a multi-ARITY (or `& rest`)
   clause set compiles to. nil when it is neither shape.

   `{:op :tuple :elems (:lit :$blfn) ARITY-MAP VARIADIC}`:
     ARITY-MAP is a `:map` of `{arity-lit → self-scaffold}` for each fixed
     arity; VARIADIC is a `(:lit :val n)`-headed `:tuple` `{min SCAFFOLD}` when
     the fn has a `& rest` clause, `(:lit :val nil)` when it has none. We union
     the clauses of every scaffold found in either slot."
  [compiled]
  (cond
    (ir/self-scaffold? compiled)
      (scaffold-clauses compiled)
    (and (= :tuple (:op compiled))
         (= (ec.data.codec/string-to-atom "$blfn") (:val (first (:elems compiled)))))
      (let [arity-map (second (:elems compiled))
            variadic  (last (:elems compiled))
            fixed     (mapcat (fn [pair] (scaffold-clauses (second pair)))
                              (:pairs arity-map))
            var-scaffold (when (= :tuple (:op variadic)) (second (:elems variadic)))
            var-clauses  (when (and (ir/node? var-scaffold) (ir/self-scaffold? var-scaffold))
                           (scaffold-clauses var-scaffold))]
        (concat fixed var-clauses))))

(defn- source-environment
  "Honor a source's explicit JavaScript grant without evaluating its ns form."
  [forms]
  (let [declaration (first (filter #(= "ns" (headname %)) forms))
        items (when declaration (typed/node-items (typed/node-form declaration)))
        metadata (when items (typed/node-pos (second items)))
        js? (or (= true (:js metadata))
                (= :javascript (:interop metadata))
                (= "javascript" (when (= :keyword (typed/node-tag (:interop metadata)))
                                  (typed/node-name (:interop metadata)))))
        environment (c/new-env "system.analyze.program")]
    (if js? (assoc environment :target :js :js-interop true) environment)))

(defn- top-level-body
  "{:params [] :body anf} for the file's top-level NON-declaration forms,
   compiled as one synthetic 0-arity fn, or nil when there are none (or they
   do not compile — a declaration-only file, or a mid-edit form the compiler
   rejects, must not blind the defns that DO compile)."
  [forms environment]
  (let [code (filter (fn [form] (not (contains? top-skip-heads (or (headname form) ""))))
                     forms)]
    (when (seq code)
      (try
        (let [fn-form (typed/->tuple
                        [:list (apply list
                                 ;; the RAW forms: their {:meta …} wrappers are
                                 ;; where the compiler reads every hover span from
                                 (concat (list (typed/sym-node "fn")
                                               (typed/->tuple [:vector '()]))
                                         code))])
              compiled (c/compile fn-form environment)
              clause (first (peeled-clauses compiled))]
          {:params [] :body (:body clause)})
        (catch _e nil)))))

(defn- clause-entry
  "`{:params [names] :body anf}` for one peeled clause. A guard runs before
   the body on every call that reaches it, so its calls and effects belong to
   the clause: the body is `(do guard body)` when a guard is present."
  [cl]
  {:params (apply list (map :name (:pats cl)))
   :body (if (some? (:guard cl))
           {:op :do :stmts (list (:guard cl) (:body cl))
            :ann (merge (:ann (:guard cl))
                        (select-keys (:ann (:body cl)) ["end-line" "end-col"]))}
           (:body cl))})

(defn- program-bodies
  "{name → {:params [names] :body anf :clauses [{:params :body} …]}} for every
   defn/defn- in src, plus `<top>` for the top-level forms outside any defn.
   :clauses holds EVERY clause — an arity-variant defn or a same-arity
   multi-clause defn is analyzed over its whole clause set, guards included,
   and `analyze` unions the summaries. :params/:body are the FIRST clause, kept
   for consumers that read a single body (system.incr, system.linear)."
  [src]
  (let [forms (if (string? src) (BeamLisp.Reader/read_string src) src)
        environment (source-environment forms)
        defns (reduce
    (fn [m form]
      (if (contains? #{"defn" "defn-"} (headname form))
        (let [items (typed/node-items (typed/node-form form))
              name (typed/node-name (typed/node-form (second items)))
              parsed (nth (typed/defn-clauses items) 2)
              ; compile a (fn CLAUSE…) carrying EVERY clause and peel them all.
              ; :node is the clause's OWN list node, so its guard and body ride
              ; through unchanged.
              fn-form (typed/->tuple
                        [:list (apply list
                          (concat (list (typed/sym-node "fn"))
                                  (map :node parsed)))])
              compiled (c/compile fn-form environment)
              clauses (peeled-clauses compiled)]
          ;; A peel miss used to store {:params nil :body nil} and say nothing:
          ;; every analysis over that fn then agreed with every other, and a
          ;; checker reading the body found no constructors at all — an empty
          ;; answer that LOOKS like "no violation" (BUG-054). The peel either
          ;; works or the analysis is meaningless, so say which defn failed.
          (when (or (empty? clauses) (some (fn [cl] (nil? (:body cl))) clauses))
            (throw (ex-info (str "system.analyze: " name " did not peel to a fn clause — "
                                 "the compiled scaffold carries no clause body, so params/body "
                                 "would be stored as nil and the analysis over it vacuous")
                            {:fn name :compiled (ir/op compiled)})))
          (let [cs (into [] (map clause-entry clauses))]
            (assoc m name {:params (:params (first cs)) :body (:body (first cs))
                           :clauses cs})))
        m))
    {} forms)
        top (top-level-body forms environment)]
    (if (nil? top) defns (assoc defns top-name top))))

(declare bound-top-names ordinary-top-names)

(defn fn-bodies
  "Compile every program body in one isolated definition environment. All
   top-level bindings shadow ambient core links before any body is compiled."
  [src]
  (let [forms (if (string? src) (BeamLisp.Reader/read_string src) src)
        environment (BeamLisp.Env/fork)
        ordinary (ordinary-top-names forms)]
    (try
      (BeamLisp.Env/with_env environment
        (fn []
          ;; Resolve authored aliases from the captured input, not whatever a
          ;; prior request happened to publish under a short prefix. Header
          ;; capture does not evaluate ns/require or initialize any provider.
          (when (= "ns" (headname (first forms)))
            (doseq [[_ header] (BeamLisp.AOT/namespace_header (first forms))
                    pair (:aliases header)]
              (BeamLisp.Env/add_alias "system.analyze.program" (elem pair 0) (elem pair 1))))
          (doseq [name (bound-top-names forms)]
            (when (contains? ordinary name)
              (BeamLisp.Env/intern "system.analyze.program" name nil))
            (BeamLisp.Env/put_link "system.analyze.program" name
                                 (tuple :analysis-program {} nil)))
          (program-bodies forms)))
      (finally (BeamLisp.Env/destroy environment)))))

(defn- clauses-of
  "Every clause of defn entry `d`, in the order the compiler emitted them.
   `:clauses` is the canonical multi-clause rep; a bare `{:params :body}`
   (the `<top>` synthetic fn, or a hand-built entry) is a singleton."
  [d]
  (or (:clauses d) [{:params (:params d) :body (:body d)}]))

(defn- clauses-for-argc
  "The clauses of `d` a call with `argc` actuals can bind: those of exactly
   that arity. A call no fixed arity matches (a `& rest` clause, or an arity
   the source lacks) binds every clause — over-approximate, never drop flow."
  [d argc]
  (let [cs (clauses-of d)
        match (filter (fn [c] (= (count (:params c)) argc)) cs)]
    (if (empty? match) cs match)))

; ── flow facts: which functions can reach each variable (0-CFA) ──────────
;
; A param bound to a global fn (passed as an argument) flows that fn's name to
; the param. We compute a coarse per-program flow map {var-name → #{fn-names}}
; by scanning every call's actuals against the callee's params.

(defn- atom-fns [defns flow node]
  (cond
    (= :global (:op node)) (if (contains? defns (ir/global-key node)) #{(ir/global-key node)} #{})
    (= :var (:op node)) (get flow (:name node) #{})
    :else #{}))

(defn- flow-step [defns flow fname node]
  (let [site (ir/call-site node)]
    (cond
      (not (ir/node? node)) flow
      (= :let (:op node))
        (let [f1 (flow-step defns flow fname (:init node))
              fv (atom-fns defns f1 (:init node))
              f2 (if (empty? fv) f1 (assoc f1 (:name node) (into (get f1 (:name node) #{}) fv)))]
          (flow-step defns f2 fname (:body node)))
      ; a call — read ONE way via system.ir/call-site, so the callable ABI
      ; (RT.invoke of a cons-packed chain) and a native :apply (args unpacked)
      ; propagate actuals to the callee's params IDENTICALLY; a rewrite that
      ; changes the shape cannot drop the edge. The callee expression is walked
      ; too (a computed callee may itself be a call).
      site
        (let [callee (:callee site)
              ; a computed argument list (:rest) binds no param positionally:
              ; only its literal heads do, and every clause stays a candidate
              actuals (if (contains? site :rest) (:heads site) (:args site))
              f1 (reduce (fn [fl a] (flow-step defns fl fname a)) flow (cons callee actuals))
              targets (atom-fns defns f1 callee)]
          (reduce (fn [fl g]
                    (let [gdef (get defns g)]
                      (reduce (fn [ff cl]
                                (reduce (fn [ff2 [p a]]
                                          (let [av (atom-fns defns ff2 a)]
                                            (if (empty? av) ff2 (assoc ff2 p (into (get ff2 p #{}) av)))))
                                        ff (map (fn [p a] [p a]) (:params cl) actuals)))
                              fl (if (contains? site :rest) (clauses-of gdef) (clauses-for-argc gdef (count actuals))))))
                  f1 (into [] targets)))
      :else (reduce (fn [fl ch] (flow-step defns fl fname ch)) flow (ir/child-nodes node)))))

(defn- flow-facts [defns limit]
  (loop [flow {} n 0]
    (let [next (reduce (fn [fl [fname d]]
                         (reduce (fn [fl2 b] (flow-step defns fl2 fname b))
                                 fl (map :body (clauses-of d))))
                       flow (into [] defns))]
      (cond (= next flow) {:facts next :complete true :rounds (inc n)}
            (>= n limit) {:facts next :complete false :rounds (inc n)}
            :else (recur next (inc n))))))

; ── the summary fixpoint ─────────────────────────────────────────────────
;
; returns-table : {fn → :returns tagset}. Iterate summarize until stable.
; footprint closure: a caller's footprint joins every resolved callee's.

(defn- resolve-calls
  "Concrete callee fn-names a call key denotes: a bare name is itself; a
   [:flow v] resolves through flow facts; a [mod fun] host op is not a user fn."
  [defns flow k]
  (cond
    (and (ec.core.types/binary? k) (contains? defns k)) #{k}
    (and (BeamLisp.Ns.Rt/vector? k) (= :flow (first k))) (get flow (second k) #{})
    :else #{}))

(defn- summarize-defn
  "Merge the worklist-dependent facts over every clause in one eager fold."
  [return-tag fp-resolve definition structure]
  (reduce
    (fn [result clause]
      (let [body (:body clause)]
        (assoc result
          :footprint (fp/join-fp (:footprint result) (fp/fp-anf ir/empty-aliases fp-resolve body))
          :returns (into (:returns result) (summary/returns-with return-tag body)))))
    (assoc (select-keys structure [:calls :terminates]) :footprint {} :returns #{})
    (clauses-of definition)))

(defn- binding-names
  "Every name ANY top-level form of `src` binds with a def-like head — `defn`,
   `defn-`, `def`, `defmacro`, `defonce`, `declare`… — i.e. every head starting
   with `def` or `declare`, plus every name a `declare` lists. A core value
   name in this set is shadowed by the program, so its purity is NOT the
   core table's to claim."
  [src ordinary-only?]
  (reduce
    (fn [acc form]
      (let [f (typed/node-form form)
            its (if (= :list (typed/node-tag f)) (typed/node-items f) nil)
            head (headname form)]
        (if (and (some? head) (or (String/starts_with? head "def") (= head "declare"))
                 (or (not ordinary-only?) (not= head "defmacro")))
          (into acc (keep (fn [n] (let [nf (typed/node-form n)]
                                    (when (= :symbol (typed/node-tag nf)) (typed/node-name nf))))
                          (if (= head "declare") (rest its) (take 1 (rest its)))))
          acc)))
    #{} (if (string? src) (BeamLisp.Reader/read_string src) src)))

(defn- bound-top-names [src] (binding-names src false))
(defn- ordinary-top-names [src]
  (typed/ordinary-bound-names (if (string? src) (BeamLisp.Reader/read_string src) src)))

(defn- core-pure-resolver
  "The program-aware half of the core purity table: a first-order core value
   name the program never binds resolves to `{}`; anything else is `:unknown`."
  [shadowed]
  (fn [name]
    ;; A literal initializer does not make a global immutable: templates,
    ;; macros and runtime rebinding can replace it with an effectful value.
    (if (and (contains? fp/pure-value-globals name) (not (contains? shadowed name)))
      {}
      :unknown)))

; ── latent effects: what a function's VALUES do when they are called ─────────
;
; `:footprint` defers a `fn` literal (creating a closure does nothing) and
; treats a call of a computed value as a value op. Both are right for what a
; function DOES — and blind to what a function value it HANDS OUT will do. So
; `(mapv (fn [x] (println x)) xs)` has footprint {} although printing happens.
;
; `:latent` closes that gap under a CLOSED-WORLD rule: every function value a
; program can call was created somewhere in the program — a `fn` literal, a
; reference to a named function, or a host function reference — or is data
; (a keyword, map, vector or set, whose call is a pure lookup). Its effect is
; charged to the function that CREATES or NAMES it:
;
;   a `fn` literal             its body's footprint (named calls resolved)
;   a named function as value  that function's footprint and latent
;   an unknown global as value opaque, unless an unshadowed pure core value
;   a host function reference  opaque
;   a call of a named function that function's latent (it may return a value)
;
; So a function whose `:latent` is {} can neither perform an effect itself
; (`:footprint`) nor pass one on. A value supplied from OUTSIDE the program —
; an entry point's argument — is its supplier's responsibility.

(defn- latent-walk
  "The latent footprint contributed by ANF node `n`. `fp-resolve` maps a name
   to its footprint and `lat-of` a PROGRAM function to its latent; both answer
   :unknown for what they cannot vouch for."
  [fp-resolve lat-of n]
  (let [value-fp (fn [name]
                   (let [f (fp-resolve name) l (lat-of name)]
                     (cond
                       (= f :unknown) {fp/opaque-world :W}
                       ; not a program function, yet resolved: an unshadowed
                       ; FIRST-ORDER core value — it returns no function
                       (= l :unknown) f
                       :else (fp/join-fp f l))))
        walk-all (fn [nodes] (reduce (fn [m c] (fp/join-fp m (latent-walk fp-resolve lat-of c))) {} nodes))]
    (cond
      (not (ir/node? n)) {}
      (ir/anf-loop? n)
        (let [{:keys [body inits]} (ir/loop-parts n)]
          (fp/join-fp (walk-all inits) (latent-walk fp-resolve lat-of body)))
      (ir/recur? n) (walk-all (ir/recur-vals n))
      (ir/self-scaffold? n)
        (let [inner (ir/scaffold-inner n)]
          (fp/join-fp (fp/fp-fn-body fp-resolve inner)
                      (walk-all (map :body (:clauses inner)))))
      ; any other fn node is a value too: charge its body, fail toward more
      (= :fn (:op n)) (fp/join-fp (fp/fp-fn-body fp-resolve n) (walk-all (ir/child-nodes n)))
      (= :global (:op n)) (value-fp (ir/global-key n))
      ; a call of a NAMED function (RT.invoke or native :apply, read one way):
      ; it may RETURN a function value, so its latent flows to the caller.
      ; The callee name itself is not a value here — it is being called.
      (and (contains? #{:invoke :apply} (:mode (ir/call-site n)))
           (= :global (:op (:callee (ir/call-site n)))))
        (let [cs (ir/call-site n)
              l (lat-of (ir/global-key (:callee cs)))]
          (fp/join-fp (if (= l :unknown) {} l) (walk-all (:args cs))))
      (= :js (:op n)) (fp/join-fp {fp/opaque-world :W} (walk-all (:args n)))
      (and (= :remote (:op n)) (= (:mod n) rt) (= (:fun n) :remote_fun)) {fp/opaque-world :W}
      :else (walk-all (ir/child-nodes n)))))

(defn- latent-table
  "Bounded dependency worklist for latent footprints. Unsettled graphs remain
   opaque everywhere; an acyclic node needs one walk after its dependencies."
  [defns fp-resolve graph]
  (let [result (worklist/settle graph {} (set (keys defns)) (* 66 (max 1 (count defns))) 66
        (fn [name lat]
          (let [lat-of (fn [callee] (if (contains? defns callee) (get lat callee {}) :unknown))]
            (reduce (fn [acc cl] (fp/join-fp acc (latent-walk fp-resolve lat-of (:body cl))))
                    {} (clauses-of (get defns name))))))]
    (if (:converged? result) (:values result)
      (into {} (map (fn [n] [n {fp/opaque-world :W}]) (keys defns))))))

; ── applying values under the closed world ─────────────────────────────────
;
; system.footprint asks its resolver what APPLYING a value costs (calling a fn
; value, or forcing a lazy seq, which runs its producer's thunk). Inside a
; program the answer is never "anything": every fn value and every lazy thunk a
; function can apply was either created, named or returned to it inside the
; program — and then it is in that function's :latent — or it arrived through a
; parameter, and then it is the SUPPLIER's responsibility (the supplier's own
; :latent carries it, because handing it out is how it got here).
;
; So during the fixpoint an application is recorded as a MARKER resource, and
; once :latent is known the marker settles: a function that applies anything
; has its own :latent folded into its :footprint. `(count (make-lazy))` where
; make-lazy's thunk prints therefore reads {:io :W} — not pure — while merely
; NAMING an effectful function (no application) keeps its :footprint {}.

(def applied-marker :system.analyze/applies)
(def applied {applied-marker :R})

(defn- unmark [fp] (dissoc fp applied-marker))

(defn- settle-applied
  "A summary whose footprint carries the application marker absorbs its own
   (unmarked) latent; the marker never escapes the analysis."
  [summary lat]
  (let [f (:footprint summary)]
    (if (contains? f applied-marker)
      (assoc summary :footprint (fp/join-fp (unmark f) (unmark lat)))
      summary)))

(defn prepare-program
  "Compile once and collect whole-program flow/shadowing evidence. Callers must
   bind reuse to both normalized bodies and the analysis implementation generation."
  ([src] (prepare-program src {}))
  ([src options]
  (let [limit (:flow-limit options 8)]
    (when-not (and (int? limit) (<= 0 limit 256))
      (throw (ex-info "Invalid analysis flow limit" {:flow-limit limit})))
    (let [forms (if (string? src) (BeamLisp.Reader/read_string src) src)
          bodies (fn-bodies forms)
          flow (flow-facts bodies limit)
          expected (set (keep (fn [form]
                          (when (contains? #{"defn" "defn-"} (headname form))
                            (typed/node-name (typed/node-form (second (typed/node-items (typed/node-form form))))))) forms))
          missing (vec (sort (filter #(not (contains? bodies %)) expected)))
          top? (some #(not (contains? top-skip-heads (or (headname %) ""))) forms)
          top-complete (or (not top?) (ir/node? (:body (get bodies top-name))))]
      {:forms forms :bodies bodies :flow (:facts flow)
       :flow-complete? (:complete flow) :flow-rounds (:rounds flow)
       :coverage {:definitions (count expected) :missing missing
                  :top-level-complete (boolean top-complete)
                  :complete (and (empty? missing) top-complete (:complete flow))}
       :shadowed (bound-top-names forms)}))))

(defn- global-dependencies [n]
  (if-not (ir/node? n) #{}
    (reduce (fn [acc ch] (into acc (global-dependencies ch)))
            (if (= :global (:op n)) #{(ir/global-key n)} #{}) (ir/child-nodes n))))

(defn- definition-structure [definition termination?]
  (reduce
    (fn [facts clause]
      (let [body (:body clause)]
        {:globals (into (:globals facts) (global-dependencies body))
         :calls (into (:calls facts) (summary/calls-in body))
         :terminates (and (:terminates facts)
                          (or (not termination?) (summary/structural-termination? body)))}))
    {:globals #{} :calls #{} :terminates true} (clauses-of definition)))

(defn- program-structure [defns active]
  (reduce (fn [facts [name definition]]
            (assoc facts name (definition-structure definition (contains? active name))))
          {} defns))

(defn- graph-from [defns flow structure]
  (reduce (fn [graph [name facts]]
            (assoc graph name
              (reduce (fn [edges key] (into edges (resolve-calls defns flow key)))
                      (:globals facts) (:calls facts))))
          {} structure))

(defn dependency-graph
  "Dependency edges include globals used as VALUES inside closures, not merely
   calls. Flow edges are resolved against the current prepared program. Missing
   global definitions remain named edges so deletion/reintroduction invalidates."
  [program]
  (let [defns (:bodies program)]
    (graph-from defns (:flow program) (program-structure defns #{}))))

(defn- same-flow-summary? [left right]
  (and (= (:returns left) (:returns right))
       (= (:footprint left) (:footprint right))))

(defn analyze-prepared
  "Prepared whole-program worklist. Dependency-first evaluation avoids whole
   file rounds. Previous raw summaries are trusted only outside dirty. The
   ceilings preserve at most fourteen evaluations of each dirty node;
   exhaustion fails closed, including the complete-coverage receipt."
  [program previous dirty]
  (let [defns (:bodies program) flow (:flow program) names (vec (keys defns))
        core (core-pure-resolver (:shadowed program))
        active (set (filter (fn [name] (or (contains? dirty name) (nil? (get previous name)))) names))
        structure (program-structure defns active)
        graph (graph-from defns flow structure)
        clean (into {} (keep (fn [name] (when-not (contains? active name) [name (get previous name)])) names))
        result (worklist/settle graph clean active (* 14 (max 1 (count active))) 14
          same-flow-summary?
          (fn [name values]
            (activity/mark! :evaluated (str name))
            (let [resolve (fn [callee]
                    (cond (= callee fp/apply-value) applied
                          (contains? values callee) (:footprint (get values callee))
                          (contains? defns callee) {}
                          :else (core callee)))
                  return-tag (fn [callee] (get (get values callee) :returns summary/all-tags))]
              (summarize-defn return-tag resolve (get defns name) (get structure name)))))
        converged (:converged? result)
        locals (if converged (:values result)
                 (into {} (map (fn [n] [n (assoc (get (:values result) n) :footprint {fp/opaque-world :W})]) names)))
        fps (into {} (map (fn [[name s]] [name (:footprint s)]) locals))
        final-resolve (fn [callee] (cond (= callee fp/apply-value) applied
                                      (contains? fps callee) (get fps callee)
                                      :else (core callee)))
        lat (latent-table defns final-resolve graph)]
    {:locals locals :rounds (reduce max 1 (vals (:visits result)))
     :summaries-evaluated (:evaluations result) :converged? converged
     :coverage (assoc (:coverage program) :summaries-complete converged
                     :complete (and (= true (get-in program [:coverage :complete])) converged))
     :summaries
     (reduce (fn [m name]
       (let [loc (settle-applied (get locals name) (get lat name))
             resolved (reduce (fn [s k] (into s (resolve-calls defns flow k))) #{} (into [] (:calls loc)))]
         (assoc m name (assoc loc :edges resolved :latent (unmark (get lat name))
           :conditional-effects (contains? (:footprint (get locals name)) applied-marker))))) {} names)}))

(defn analyze
  "Whole-program authoritative summaries from the same prepared-program fixpoint
   used by incremental analysis. No previous evidence is trusted on this path."
  [src]
  (let [program (prepare-program src)]
    (:summaries (analyze-prepared program {} (set (keys (:bodies program)))))))

; ── the call/flow graph (for reachability / dead-code / impact) ──────────

(defn call-graph
  "{caller → #{callee fn-names}} — the resolved inter-procedural edges,
   including higher-order calls. A function reachable only through a parameter
   IS an edge here."
  [summaries]
  (reduce (fn [m [name s]] (assoc m name (:edges s))) {} (into [] summaries)))

(defn reachable
  "Every fn-name reachable from `roots` through the call graph (transitive)."
  [summaries roots]
  (let [g (call-graph summaries)]
    (loop [seen (set roots) frontier (into [] roots)]
      (if (empty? frontier)
        seen
        (let [n (first frontier)
              nexts (filter (fn [x] (not (contains? seen x))) (into [] (get g n #{})))]
          (recur (into seen nexts) (concat (rest frontier) nexts)))))))

(defn dead-fns
  "Functions never reached from `roots` — sound dead code, including through
   higher-order calls (a fn used only as a callback is correctly LIVE)."
  [summaries roots]
  (let [live (reachable summaries roots)]
    (filter (fn [name] (not (contains? live name)))
            (into [] (map first (into [] summaries))))))
