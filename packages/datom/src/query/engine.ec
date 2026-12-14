; datom/query/engine.bl — the join.
;
; ── How datalog actually evaluates ────────────────────────────────────
;
; A query is a set of clauses that must ALL hold. Evaluation carries a
; set of BINDING MAPS — each one a candidate answer, mapping variables to
; values:
;
;   [{?e 1 ?n "Ada"} {?e 2 ?n "Grace"}]
;
; Start with one empty binding (`[{}]` — no commitments, one candidate).
; Each clause then transforms the set: for every binding so far, find the
; datoms matching the clause under that binding, and emit one EXTENDED
; binding per match.
;
; Two things fall out of that, and they are the whole of datalog:
;
;   - a clause with a FREE variable multiplies the rows (each match is a
;     separate candidate) — that is the cartesian part
;   - a clause with an ALREADY-BOUND variable filters them (only datoms
;     agreeing with the existing binding survive) — that is the JOIN
;
; So there is no separate join operator. Two clauses sharing `?e` join on
; `?e` because the second clause's `?e` is already bound when it runs.
; Unification is just "does this datom agree with what we already know?"
;
; ── Why this is a nested-loop join, and when that matters ─────────────
;
; Each clause scans per binding, so cost is (rows so far) x (scan cost).
; The planner's job is to make `rows so far` small early — which is why
; clause ordering is a correctness-adjacent concern rather than a nicety.
;
; A hash join would beat this on large intermediate results. It is not
; here yet because the honest bottleneck at this stage is the per-scan
; cost, and a hash join over the same scans would not change the shape.
; Recorded rather than pretended away.

(ns datom.query.engine
  (:require [datom.db] [datom.index] [datom.store] [compiler.datalog.agg] [compiler.datalog.parse]
            [datom.query.plan] [datom.schema] [datom.query.analytic]
            [data.bounded-cache :as cache-data] [proc.work-budget :as budget]
            [datom.change.cache-validity :as validity] [compiler.datalog.relation :as relation]
            [compiler.datalog.rules] [compiler.datalog.read-plan :as read-plan]
            [datom.query.rank-demand :as rank-demand]
            [compiler.datalog.functions :as functions]))

;; ── unification ─────────────────────────────────────────────────────

(defn- flat-into
  "Flatten `(f x)` over `coll` into one vector, in O(total) — the
   non-quadratic form of `(into [] (mapcat f coll))`.

   `(into [] (mapcat f coll))` is QUADRATIC here, and measurably so: a
   micro-benchmark clocked it at 7.7s for 10k elements and 50s for 20k,
   against 8ms and 17ms for this form. `mapcat` yields a lazy seq per
   element and `into` copies its accumulator as it consumes them, so the
   per-clause fold over a binding set — the engine's inner loop — paid an
   O(n²) tax that dwarfed everything else (a two-pattern join over 4000
   rows spent 3.3s here). `datom.index/write-datoms` records the same trap
   and the same fix: `reduce` over the outer collection, `reduce conj` each
   element's rows onto ONE growing vector — no lazy seq, no recopy."
  [f coll]
  (reduce (fn [acc x] (reduce conj acc (f x))) [] coll))

(defn- distinct-rows
  "First-occurrence deduplication of a finite materialized relation.
   Query execution must not ask optional lazy memo admission to traverse
   rows it already owns. Set membership retains core distinct's equality."
  [rows]
  (:rows (reduce (fn [state row]
                  (if (contains? (:seen state) row) state
                    {:seen (conj (:seen state) row)
                     :rows (conj (:rows state) row)}))
                {:seen #{} :rows []} rows)))

(defn unify-term
  "Extend `bindings` so `term` matches `value`, or nil if it cannot.

   Three cases, and the third is the join:
     - a wildcard matches anything and binds nothing
     - an unbound variable binds to the value
     - a BOUND variable (or a constant) must EQUAL the value, else no match

   nil means `no match`, distinct from `{}` which means `matched, bound
   nothing`."
  [bindings term value]
  (cond
    (compiler.datalog.parse/blank? term) bindings
    (compiler.datalog.parse/variable? term)
      (if (contains? bindings term)
        (if (= (get bindings term) value) bindings nil)
        (assoc bindings term value))
    :else (if (= term value) bindings nil)))

(defn unify-pattern
  "Extend `bindings` so `clause` matches `datom`, or nil.

   Terms unify left to right, and a failure anywhere aborts — so
   `[?e :person/name ?e]` correctly matches only datoms whose entity and
   value are equal, without any special handling for the repeated
   variable."
  [bindings clause datom]
  ;; Reserve a conservative binding/data charge BEFORE extending the map.
  ;; Every hash/cartesian/unification fallback shares this same admission.
  (when (budget/current)
    (budget/spend-current! 1 (+ 128 (ec.data.bytes/encoded-size bindings) (ec.data.bytes/encoded-size datom))))
  (let [terms (datom.query.plan/pattern-terms clause)
        values [(datom.index/-e datom) (datom.index/-a datom) (datom.index/-v datom)
                (datom.index/-tx datom)]]
    (reduce (fn [acc i]
              (if (nil? acc)
                nil
                (unify-term acc (get terms i) (get values i))))
            bindings
            [0 1 2 3])))

;; ── clause evaluation ───────────────────────────────────────────────

(defn- resolve-term
  "A term's value under `bindings`, or the term itself when it is a
   constant."
  [bindings term]
  (if (compiler.datalog.parse/variable? term) (get bindings term) term))

;; ── computed-relation patterns ──────────────────────────────────────
;;
;; A pattern whose ATTRIBUTE is a registered computed relation
;; (`[?a :~similar ?b]`) is not a datom scan — its tuples are produced by the
;; relation's provider. This is what makes a computed relation join and
;; recurse in the ATTRIBUTE spelling, indistinguishable from a stored edge:
;; `[?a :cites ?b]` and `[?a :~similar ?b]` sit side by side in a `:where`.
;;
;; The pattern `[?e :~rel ?v ?more…]` maps to the provider's output tuple
;; `[?e ?v ?more…]` (the attribute keyword is dropped — it named the relation,
;; not a column). A bound `?e` upstream drives the prefilter set, giving the
;; :bb / :fb access modes for free, exactly as in the call spelling.

(defn- resolved-attr
  "The attribute of `clause` under `bindings`: the keyword written literally,
   or the value a variable attribute is bound to. This is what makes a
   relation-POLYMORPHIC pattern `[?a ?rel ?b]` work — `?rel` bound to a
   relation ident (from `:in`, a catalog query, or an upstream clause) is
   resolved here, so recursion can traverse whatever relation the query
   selected."
  [bindings clause]
  (let [a (get clause 1)]
    (cond
      (keyword? a) a
      (and (compiler.datalog.parse/variable? a) (contains? bindings a)) (get bindings a)
      :else nil)))

(defn- computed-pattern?
  "Whether `clause`'s attribute — literal or resolved through `bindings` —
   names a registered computed relation."
  [bindings clause]
  (and (vector? clause)
       (> (count clause) 1)
       (let [a (resolved-attr bindings clause)]
         (and (keyword? a) (compiler.datalog.relation/computed? a)))))

(defn- eval-computed-pattern
  "Evaluate `[?e :~rel ?v …]` via the relation provider, unifying each output
   tuple against the pattern's non-attribute terms `[?e ?v …]`.

   An attribute-spelled relation carries NO operator arguments in the clause
   (`[?a :~similar ?b]` names only the relation). Its arguments — which
   embedding column, k, threshold — are fixed at `defrelation` time in the
   spec's `:args`. This is exactly why an adjacency relation reads as a plain
   edge: the parameters are part of the relation's identity, not the query."
  [db bindings clause]
  (let [ident (resolved-attr bindings clause)
        spec (compiler.datalog.relation/relation ident)
        ; the value terms are the pattern minus the attribute slot
        out-terms (into [] (concat [(get clause 0)] (into [] (drop 2 clause))))
        entity-term (get clause 0)
        ; the primary value term is the first slot AFTER the attribute
        value-term (if (> (count clause) 2) (get clause 2) nil)
        ; what the query already knows about each column: a bound value or nil.
        ; BOTH slots are read now, so a value-bound query ([?a :~rel "x"] or a
        ; row where ?b is already bound) reaches the provider as :fb / :bb and
        ; the provider can serve the reverse/probe mode with the actual value.
        bound-of (fn [term]
                   (if (and (compiler.datalog.parse/variable? term)
                            (contains? bindings term))
                     (get bindings term)
                     ; a literal in the slot is itself a bound value
                     (if (and (some? term) (not (compiler.datalog.parse/variable? term)))
                       term
                       nil)))
        bnds (compiler.datalog.relation/bounds (bound-of entity-term) (bound-of value-term))
        args (or (get spec :args) [])
        rows (compiler.datalog.relation/eval-relation db ident args bnds)]
    (flat-into (fn [row]
                 (let [b (unify-tuple bindings out-terms row)]
                   (if (nil? b) [] [b])))
               rows)))

(defn- note-scan-work! [rows]
  (when-let [work (Process/get :datom_query_scan_work)]
    (Process/put :datom_query_scan_work (+ work rows))))

(defn eval-pattern
  "Every extension of `bindings` under which `clause` holds.

   The scan is chosen by the planner and bounded by whatever is already
   known, so a clause with `?e` bound reads one entity's datoms rather
   than the database. A pattern whose attribute is a COMPUTED relation is
   routed to its provider instead of a datom scan."
  [db bindings clause]
  (if (computed-pattern? bindings clause)
    (eval-computed-pattern db bindings clause)
    (let [selection (datom.query.plan/index-for (datom.db/schema-of db) bindings clause)
          index (get selection 0)
          components (get selection 1)
          candidates (apply datom.db/datoms db index components)]
      (note-scan-work! (count candidates))
      (filterv some? (mapv (fn [d] (unify-pattern bindings clause d)) candidates)))))

(defn- call-form
  "The `(f arg …)` inside a predicate clause."
  [clause]
  (get clause 0))

(defn- eval-expr
  "A term's value under `bindings`: a variable reads its binding; a LIST
   is a nested CALL — a predicate clause is an expression, so
   `[(not (contains? ?xs ?x))]` composes the way ordinary code does;
   `(quote …)` is data; anything else is a literal.

   Historically a nested list passed through as a LITERAL, which made
   `[(not (contains? …))]` hand `not` a truthy list and silently filter
   every row — the worst failure mode, a wrong answer with no signal."
  [bindings term resolve-fn]
  (cond
    (compiler.datalog.parse/variable? term) (get bindings term)
    (and (list? term) (= (first term) 'quote)) (second term)
    (list? term)
      (let [op (first term)
            f (resolve-fn op)]
        (if (nil? f)
          (throw (ex-info (str "unknown predicate: " op) {:form term}))
          (apply f (mapv (fn [t] (eval-expr bindings t resolve-fn))
                         (into [] (rest term))))))
    :else term))

(defn eval-predicate
  "`bindings` if the predicate holds, else nothing.

   A predicate clause is `[(op arg …)]`: the op is resolved in the
   calling namespace's scope, and its arguments are terms resolved
   against the bindings. Predicates FILTER — they never bind.

   The two-element form `[(f arg …) ?out]` is a FUNCTION clause: it
   binds `?out` to the call's result, which is how computed values enter
   a query."
  [bindings clause resolve-fn]
  (let [form (call-form clause)
        op (first form)
        args (mapv (fn [t] (eval-expr bindings t resolve-fn)) (into [] (rest form)))
        f (resolve-fn op)]
    (if (nil? f)
      (throw (ex-info (str "unknown predicate: " op) {:clause clause}))
      (let [result (apply f args)]
        (if (> (count clause) 1)
          ; function clause: bind the output term to the result
          (let [out (get clause 1)
                extended (unify-term bindings out result)]
            (if (nil? extended) [] [extended]))
          ; predicate clause: keep the binding only when truthy
          (if result [bindings] []))))))

;; ── the driver ──────────────────────────────────────────────────────

(defn- unify-tuple
  "Unify an OUTPUT TUPLE `[?a ?b …]` against a value vector element-wise.

   The generating analytic clauses bind a tuple — `similar-to` binds
   `[?e ?score]` — so the single-term `unify-term` is not enough. Each
   position unifies independently and a mismatch anywhere fails the whole
   row, which is what makes a PRE-BOUND `?e` filter (the entity must both
   be a near neighbour AND already agree with what upstream clauses bound)."
  [bindings out-terms values]
  (if (not (= (count out-terms) (count values)))
    nil
    (reduce (fn [acc i]
              (if (nil? acc)
                nil
                (unify-term acc (get out-terms i) (get values i))))
            bindings
            (range (count out-terms)))))

(defn eval-analytic
  "Evaluate a generating analytic clause — `similar-to` (and, in later
   waves, `cluster`/`community`/`project-2d`).

   Shape: `[(op arg…) [out…]]`. The op reads the store and yields a
   sequence of output tuples; each tuple is unified against the output
   terms, extending `bindings` into zero or more rows. A free output
   variable is BOUND by the result (the generating case, multiplying
   rows); an already-bound one FILTERS (the pre-filtered case — score only
   the entities upstream already selected, which is the join a bolt-on
   vector store cannot do)."
  [db bindings clause resolve-fn]
  (let [form (get clause 0)
        op (first form)
        out (get clause 1)
        out-terms (if (vector? out) out [out])
        ; The output terms travel WITH the call: when the first output (the
        ; entity) is already bound, `similar-to` restricts its corpus to that
        ; entity so a bound-?e clause SCORES the candidate set rather than
        ; running a global top-k and filtering afterwards — the difference
        ; between a true prefilter and a post-filter (an entity ranked below
        ; the global k would otherwise be dropped from its own bound set).
        rows (datom.query.analytic/eval-op db bindings op (into [] (rest form)) out-terms)]
    (flat-into (fn [row]
                 (let [b (unify-tuple bindings out-terms row)]
                   (if (nil? b) [] [b])))
               rows)))

(def ^:private DB-BUILTINS #{(symbol "get-else") (symbol "missing?")})

(defn- builtin-clause?
  "Whether `clause` invokes a database builtin — a call form `[(op $ …) …]` whose
   op is `get-else` or `missing?`. These read the db, so they are intercepted
   before the plain predicate path."
  [clause]
  (and (vector? clause)
       (seq clause)
       (list? (get clause 0))
       (contains? DB-BUILTINS (first (get clause 0)))))

(defn- eval-builtin
  "Evaluate a database builtin against `db`:
     `[(get-else $ ?e ?a default) ?v]` — bind ?v to the entity's value for the
        attribute, or `default` when it has none (a FUNCTION clause);
     `[(missing? $ ?e ?a)]` — keep the binding only when the entity has NO value
        for the attribute (a PREDICATE clause).
   The `$` argument is the source; datom reads the query's own `db` (a single
   default source), so `$` is accepted positionally and ignored."
  [db bindings clause resolve-fn]
  (let [form (get clause 0)
        op (first form)
        ; args after the source `$`: e, a, (default)
        rest-args (into [] (rest (rest form)))
        e (eval-expr bindings (get rest-args 0) resolve-fn)
        a (eval-expr bindings (get rest-args 1) resolve-fn)
        values (mapv datom.index/-v (datom.db/datoms db :eavt e a))]
    (cond
      (= op (symbol "get-else"))
        (let [default (eval-expr bindings (get rest-args 2) resolve-fn)
              v (if (empty? values) default (first values))
              out (get clause 1)
              extended (unify-term bindings out v)]
          (if (nil? extended) [] [extended]))
      (= op (symbol "missing?"))
        (if (empty? values) [bindings] [])
      :else [])))

(defn eval-clause
  "Apply one clause to one binding, yielding zero or more bindings.

   `rules-rel` maps each user-defined rule NAME to its materialised
   relation (a set of value tuples), or is empty when the query uses no
   rules. A clause invoking a rule reads that relation — the rules were
   evaluated to a fixpoint before the main query began (see `q`), so a
   recursive query becomes an ordinary relation read here."
  [db bindings clause resolve-fn rules-rel]
  (cond
    (compiler.datalog.parse/pattern-clause? clause)
      (eval-pattern db bindings clause)
    ; analytic BEFORE predicate: an analytic clause is structurally a
    ; function clause, so it must be claimed here or the plain function
    ; path would try to resolve `similar-to` as an ordinary function.
    (compiler.datalog.parse/analytic-clause? clause)
      (eval-analytic db bindings clause resolve-fn)
    ; a rule INVOCATION — also a call form, so it must be claimed before the
    ; plain predicate path, and only when its name is a defined rule.
    (and (seq rules-rel)
         (compiler.datalog.parse/rule-invocation? clause (set (mapv key rules-rel))))
      (let [call (compiler.datalog.parse/rule-invocation-call clause)]
        (compiler.datalog.rules/relation-for rules-rel
                                        (first call)
                                        (into [] (rest call))
                                        bindings))
    ; database BUILTINS — call forms whose op reads the DB (`get-else`,
    ; `missing?`). They must be claimed before the plain predicate path, which
    ; has no db handle. These are Datomic's database functions, the ones
    ; kontor's invariant queries use.
    (builtin-clause? clause)
      (eval-builtin db bindings clause resolve-fn)
    (compiler.datalog.parse/predicate-clause? clause)
      (eval-predicate bindings clause resolve-fn)
    (compiler.datalog.parse/rule-clause? clause)
      (eval-rule db bindings clause resolve-fn rules-rel)
    :else (throw (ex-info "unrecognised clause" {:clause clause}))))

(defn eval-rule
  "`:or`, `:not` and `:and` over sub-clauses.

   `:not` is the interesting one: it succeeds when the sub-clauses yield
   NOTHING, and it binds nothing — negation-as-failure. It must therefore
   run with its variables already bound, or it asks a question with no
   answer (`is there no ?x` over an unbound `?x` is either trivially true
   or meaningless). The planner emits it once its inputs are ready."
  [db bindings clause resolve-fn rules-rel]
  (let [op (get clause 0)
        subs (into [] (rest clause))]
    (cond
      (= op :and)
        ; Sub-clauses are ORDERED before evaluation, exactly as top-level
        ; clauses are. Without it, `[:and [(> ?a 40)] [?e :p/age ?a]]`
        ; ran the predicate first against an unbound `?a` — nil compared
        ; against 40, no filtering, every row survived.
        (reduce (fn [acc sub]
                  (flat-into (fn [b] (eval-clause db b sub resolve-fn rules-rel)) acc))
                [bindings]
                (datom.query.plan/order-clauses (mapv key bindings) subs))

      (= op :or)
        ; Any sub-clause succeeding keeps the binding. Distinct, because
        ; two branches matching the same way must not double a row.
        (into [] (distinct-rows (flat-into (fn [sub] (eval-clause db bindings sub resolve-fn rules-rel))
                                      subs)))

      (= op :not)
        (let [matches (reduce (fn [acc sub]
                                (flat-into (fn [b] (eval-clause db b sub resolve-fn rules-rel)) acc))
                              [bindings]
                              (datom.query.plan/order-clauses (mapv key bindings) subs))]
          (if (empty? matches) [bindings] []))

      ; ── the -join forms ──────────────────────────────────────
      ;
      ; `[:or-join [?e] ...]` and `[:not-join [?e] ...]` name the
      ; variables that connect the sub-query to the outer one. Every
      ; OTHER variable inside is local.
      ;
      ; This is what makes the plain forms usable at all. `:or` requires
      ; its branches to bind identical variables, because a row that
      ; exists in one branch and not another has no meaning; that rules
      ; out the common case of two branches reaching the same entity by
      ; different routes:
      ;
      ;   [:or-join [?person]
      ;     [?person :via/email ?x]
      ;     [?person :via/phone ?y]]
      ;
      ; Here `?x` and `?y` are local, only `?person` escapes, and the
      ; branches agree on what they contribute. Without `or-join` this
      ; query cannot be written.
      (= op :or-join)
        (let [shared (into [] (first subs))
              branches (into [] (rest subs))
              ; Keep only the shared variables' bindings on the way OUT,
              ; so a branch's local variables do not leak into the outer
              ; binding set and accidentally constrain later clauses.
              project (fn [b] (select-keys b (into (into [] (mapv key bindings)) shared)))]
          (into [] (distinct-rows
                     (mapv project
                           (flat-into (fn [sub] (eval-clause db bindings sub resolve-fn rules-rel))
                                      branches)))))

      ; `not-join` is negation with an explicit scope: it asks whether
      ; the sub-query has any answer for the SHARED variables, ignoring
      ; whatever else it binds internally. Plain `:not` requires every
      ; variable inside to be pre-bound; this one does not, which is what
      ; lets you say `no order exists for this customer` without naming
      ; the order.
      (= op :not-join)
        (let [shared (into [] (first subs))
              body (into [] (rest subs))
              scoped (select-keys bindings shared)
              matches (reduce (fn [acc sub]
                                (flat-into (fn [b] (eval-clause db b sub resolve-fn rules-rel)) acc))
                              [scoped]
                              (datom.query.plan/order-clauses shared body))]
          (if (empty? matches) [bindings] []))

      :else (throw (ex-info (str "unknown rule operator: " op) {:clause clause})))))

;; ── the per-clause trace (the engine's own instrumentation) ───────────
;;
;; `datom.query.explain` answers "what does this query's PLAN cost" before it runs,
;; from the query text and the schema. This answers "what did each clause
;; ACTUALLY read", from the run — the second half of the picture, and the one
;; that catches a plan that is fine on paper and quadratic in fact (a count of
;; store requests cannot see the work BETWEEN them; see cost_test.bl).
;;
;; The collector lives in the PROCESS DICTIONARY, not a dynamic var (this
;; dialect has no `binding`), following the same idiom as `oracle`'s memo:
;; one private key, plain `put`/`get`, and a `with-` helper for save/restore.
;; The cost when nothing is tracing is ONE dictionary read per CLAUSE — never
;; per row — so the hot path pays nothing measurable for the hook existing.

(def ^:private TRACE-KEY :datom-query-trace)

(defn trace-on!
  "Collect a per-clause trace into `collector` (an atom holding a vector) for
   queries evaluated by this process. Returns the collector."
  [collector] (ec.system.process/pdict-put TRACE-KEY collector) collector)

(defn trace-off! [] (ec.system.process/pdict-put TRACE-KEY nil) :off)

(defn- record-scan! [fact]
  ;; Actual execution work matters even when negation returns an empty answer.
  ;; This ephemeral counter is independent of opt-in profiling and never conveyed.
  (note-scan-work! (:candidates fact))
  (let [c (ec.system.process/pdict-get TRACE-KEY)]
    (when (and (some? c) (not= :undefined c))
      (swap! c (fn [v] (conj v fact))))
    nil))

(defn with-trace
  "Run `f` with a per-clause trace on, restoring the previous collector. Returns
   `[result facts]`. `datom.query.profile/analyze` is this, plus a counted store."
  [f]
  (let [prev (ec.system.process/pdict-get TRACE-KEY)
        c (atom [])]
    (ec.system.process/pdict-put TRACE-KEY c)
    (try (let [r (f)] [r (deref c)])
         (finally (ec.system.process/pdict-put TRACE-KEY prev)))))

(defn- range-scan-or-full
  "A BOUNDED scan when a later comparison predicate constrains this
   pattern's value on an indexed attribute, else the ordinary full scan.

   `[?e :person/age ?a] [(> ?a 30)]` reads only the ages above 30 rather
   than the whole column and filtering afterwards. The predicate still
   runs \u2014 the bound narrows what is read, it does not replace the test \u2014
   so an off-by-one in the bounds cannot produce a wrong answer, only a
   slower one. That is the property that makes this optimisation safe to
   have.

   Only for AVET-indexed attributes: the bound is a byte range over the
   value's encoding, and an unindexed attribute is not sorted by value.
   Only for integers, for the same reason the codec refuses to order
   unknown types."
  [db index components clause remaining common]
  (let [terms (datom.query.plan/pattern-terms clause)
        a (get terms 1)
        v (get terms 2)
        schema (datom.db/schema-of db)
        bounds (if (and (compiler.datalog.parse/variable? v)
                        (not (compiler.datalog.parse/variable? a))
                        (datom.schema/indexed? schema a)
                        (nil? (get (or common {}) v)))
                 (datom.query.plan/range-bounds-for v remaining)
                 nil)
        low (if (nil? bounds) nil (get bounds 0))
        high (if (nil? bounds) nil (get bounds 1))
        usable? (and (some? bounds)
                     (or (nil? low) (int? (get low 0)))
                     (or (nil? high) (int? (get high 0)))
                     (= index :aevt))]
    (if usable?
      ; AVET orders by [attribute value ...], so a value window is a
      ; prefix-bounded scan there \u2014 not in AEVT, whose next component is
      ; the entity.
      (datom.db/range-datoms db :avet [a]
                             (if (nil? low) nil (get low 0))
                             (if (nil? high) nil (get high 0)))
      (apply datom.db/datoms db index components))))

(def SEMI-JOIN-MAX
  "The most distinct join values a semi-join reads by prefix before the
   engine prefers one column scan. Above this the prefix list itself is the
   cost, so this is a hard ceiling — one input to the gate, not the gate.

   It WAS the whole gate until 2026-09-23, and that was measured wrong: a
   692-row column joined by 685 entities was read as 685 prefixes instead of
   one scan — the /activity screen, 23.7M reductions read the old way and
   67.3M read this way, SAME answer (FUP-118 W2d). The missing fact was the
   size of the TARGET column, and it cannot be inferred from an earlier
   clause's scan: a query's first scan may be of a column two rows wide while
   the semi-join targets a column two hundred rows wide (that gate was
   written, tested and reverted). So the size is now asked of the column
   itself, through the substrate's bounded key count (`datom.store/Count`,
   native `count-range` — keys only, no decode, stopped early)."
  4096)

(def SEMI-JOIN-ALLOWANCE
  "Prefix lists this short are taken as a semi-join WITHOUT probing the
   column: below this the whole join is a handful of seeks, and the probe that
   would judge them costs about what they do. An absolute allowance is the
   honest shape for a decision this close to free — the same argument
   `clause-cost` makes for a predictable constant over a clever estimate.

   It also keeps the request count of a small join exactly what it was: an
   unprobed semi-join is ONE store operation."
  64)

(def SEMI-JOIN-PREFIX-RATIO
  "How many rows of a scanned column one bound prefix must be worth.

   A prefix is a native seek plus its decode; a column row is one row of one
   sequential scan. The measured exchange rate on the real corpus is ~16 000
   reductions per prefix against ~1 000 per row, so the true break-even is
   nearer 16 — and this is deliberately LOWER. The wins `cost_test` already
   contracts are ROW-COUNT wins (a selective join whose answer grows with its
   binding set), and at 16 a 200-binding join over a 400-row column would flip
   to a full scan reading MORE rows than the join it replaced. 2 settles the
   measured regression — 685 prefixes over 692 rows now scans the column —
   and flips nothing that is already contracted."
  2)

(defn- semi-join-selection
  "How to read `clause` for a join variable at `position` that is bound in
   every row: `[index component-vectors]` — one prefix per distinct bound
   value — or nil when no index prefix-scans on that position.

   The shapes, by which position the join variable occupies:
     entity (0)   → EAVT [e] or [e a] when the attribute is a constant
     value  (2)   → AVET [a v] when the attribute is constant and indexed;
                    VAET [v] when the attribute is unbound and every value
                    is an entity id (a ref)
   An attribute-position join (`[?e ?a _]` over bound `?a`) has no prefix
   index and falls back to the column path."
  [schema common terms position values]
  (let [a (get terms 1)
        a-const? (and (not (compiler.datalog.parse/variable? a))
                      (not (compiler.datalog.parse/blank? a)))
        a-bound (cond a-const? a
                      (compiler.datalog.parse/variable? a) (get common a)
                      :else nil)]
    (cond
      (= position 0)
        (if (some? a-bound)
          [:eavt (mapv (fn [v] [v a-bound]) values)]
          [:eavt (mapv (fn [v] [v]) values)])
      (= position 2)
        (cond
          (and (some? a-bound) (datom.schema/indexed? schema a-bound))
            [:avet (mapv (fn [v] [a-bound v]) values)]
          (and (nil? a-bound) (every? int? values))
            [:vaet (mapv (fn [v] [v]) values)]
          :else nil)
      :else nil)))

(defn- semi-join-worth-it?
  "Whether a semi-join over `prefix-count` bound values beats one scan of the
   clause's OWN column.

   The column's size is asked OF THE COLUMN, never inferred: bounding it by
   what an earlier clause happened to scan was written, tested and reverted,
   because the target may be two rows wide or two hundred thousand (FUP-118
   W2d). So this asks the substrate for a bounded KEY count over exactly the
   range the ordinary column scan would read — `datom.store/count-range`, which
   decodes no value and builds no datom — with the limit set to the break-even.
   The moment `prefixes x SEMI-JOIN-PREFIX-RATIO` keys have been seen the
   answer is settled and the walk stops, so the probe is O(prefixes) rather
   than O(column).

   Three answers:
     · few prefixes (≤ `SEMI-JOIN-ALLOWANCE`) → true, and nothing is asked
     · no bounded counter on this substrate → true (the constant gate this
       always had: an unanswerable question must not become a guess)
     · otherwise → true only when the column is at least
       `prefixes x SEMI-JOIN-PREFIX-RATIO` rows wide"
  [db common clause prefix-count]
  (if (<= prefix-count SEMI-JOIN-ALLOWANCE)
    true
    (let [schema (datom.db/schema-of db)
          ; The very selection the column path would use, so the probe measures
          ; the column that path would pay for — same index, same prefix.
          selection (datom.query.plan/index-for schema common clause)
          prefix (apply datom.index/key-prefix (get selection 0) (get selection 1))
          limit (* prefix-count SEMI-JOIN-PREFIX-RATIO)
          probe (datom.store/count-range (datom.db/store-of db)
                                         prefix (datom.index/prefix-end prefix) limit)]
      (if (nil? probe)
        true
        ; `:capped` is the whole answer: the range holds AT LEAST `limit`
        ; keys, so the column is at least `prefixes x ratio` wide — one prefix
        ; per row it would spend is worth it. A walk that ran the range out
        ; (`:capped` false) measured the WHOLE column and found it narrower:
        ; scan it.
        (get probe :capped)))))

(defn- pattern-scan-once
  "Every extension of EVERY binding in `bindings` under `clause`, using a
   SINGLE store scan.

   Two shapes of that single scan. When the join variable is bound in EVERY
   row — to different values, one entity per row — the clause is read as a
   SEMI-JOIN: one multi-prefix request over the distinct bound values, so
   the store hands back only the datoms of the rows being joined. Otherwise
   the clause is scanned once, bounded by what is common to every row, and
   hash-joined in memory. Same answer either way; the semi-join is what
   makes a 1 760-row join over a 64 708-row column read 3 520 datoms
   instead of 129 416.

   The nested-loop form asked the store once per binding row, so a
   two-clause join over N entities issued N+1 range reads \u2014 measured
   exactly, with a counting store: 11 ranges at N=10, 41 at N=40.
   Against ETS a range is a local call and that is merely wasteful.
   Against a NETWORKED store it is N+1 round trips, which is the
   difference between a query that fits in one packet and half a second
   of latency.

   Here the clause is scanned ONCE, bounded only by what is common to
   every row, and the rows are matched against the result in memory. The
   scan is chosen from the terms already bound in ALL bindings, so it
   stays as narrow as the nested version whenever the bound positions
   agree \u2014 which is the usual case, since the planner orders clauses so
   the join variable is bound first.

   Answers are identical either way; only the number of store operations
   changes.

   WHICH of the two is not decided by the prefix count alone. N prefixes are
   N seeks, so they only win against a column WIDER than they are worth — and
   the column's width is measured, not guessed (`semi-join-worth-it?`). A
   column the size of its binding set is scanned: /activity joined a 692-row
   audit column by 685 entities, and 685 seeks to avoid one scan cost 2.8x the
   reductions (67.3M against 23.7M, same 53 rows; FUP-118 W2d)."
  [db bindings clause remaining]
  (let [; Bind only what every row agrees on: a term bound to the SAME
        ; value across all rows can narrow the scan, one that varies
        ; cannot.
        common (reduce (fn [acc b]
                         (if (nil? acc)
                           b
                           (reduce (fn [m k]
                                     (if (= (get b k) (get acc k)) m (dissoc m k)))
                                   acc
                                   (mapv key acc))))
                       nil
                       bindings)
        terms (datom.query.plan/pattern-terms clause)
        ; Shared bound variables form the hash key; one varying position
        ; also selects an optional indexed semi-join read.
        ; Every shared bound position constrains a match. Hashing only the
        ; first variable makes a constant entity key hide a selective value
        ; key, and makes multi-column joins quadratic inside one bucket.
        join-vars (into [] (distinct-rows
                     (filterv (fn [v] (and (compiler.datalog.parse/variable? v)
                                           (every? (fn [b] (contains? b v)) bindings)))
                              terms)))
        varying-join-var (first (filterv (fn [v] (not (contains? (or common {}) v))) join-vars))
        join-var (or varying-join-var (first join-vars))
        join-position (if (nil? join-var)
                        nil
                        (loop [i 0]
                          (if (>= i (count terms))
                            nil
                            (if (= (get terms i) join-var) i (recur (+ i 1))))))
        ; The semi-join read: the join variable bound in EVERY row, to values
        ; the common bound does not already pin, few enough to list.
        join-values (if (and (some? join-var)
                             (not (contains? (or common {}) join-var))
                             (every? (fn [b] (contains? b join-var)) bindings))
                      (into [] (distinct-rows (mapv (fn [b] (get b join-var)) bindings)))
                      nil)
        semi-selection (if (and (some? join-values)
                               (<= (count join-values) SEMI-JOIN-MAX)
                               ; only a store that answers N prefixes in ONE
                               ; request: anything else is N+1 in disguise.
                               (datom.store/multi-scan? (datom.db/store-of db)))
                          (semi-join-selection (datom.db/schema-of db) (or common {})
                                               terms join-position join-values)
                          nil)
        ; ... and only when N prefixes beat one scan of THIS column. The
        ; column's own size decides (bounded key probe, `semi-join-worth-it?`),
        ; never another clause's scan: a 692-row column joined by 685 entities
        ; is one scan, and an earlier clause's width says nothing about it.
        semi (if (and (some? semi-selection)
                      (semi-join-worth-it? db (or common {}) clause (count join-values)))
               semi-selection
               nil)
        ; The read this clause will make, named once so the trace can report
        ; the SHAPE rather than only the rows: a semi-join and a column scan
        ; can return the same candidates and differ by 36x in what the store
        ; was asked for.
        shape (if (some? semi) :multiscan :scan)
        selection (if (some? semi)
                    semi
                    (datom.query.plan/index-for (datom.db/schema-of db) (or common {}) clause))
        read-index (get selection 0)
        read-components (get selection 1)
        prefixes (if (some? semi) (count (get semi 1)) 0)
        candidates (if (some? semi)
                     (datom.db/datoms-many db read-index read-components)
                     (range-scan-or-full db read-index read-components clause remaining common))
        ; The result, bound once so the trace can report rows in and out —
        ; the figure that shows work done BETWEEN store requests, which no
        ; request count can see.
        result (if (nil? join-var)
      ; Nothing shared: this is a cartesian product, and every candidate
      ; must be tried against every row. Rare, and inherently quadratic
      ; in the SIZE OF THE ANSWER rather than in wasted work.
      (flat-into (fn [b]
                   (filterv some?
                            (mapv (fn [d] (unify-pattern b clause d)) candidates)))
                 bindings)
      ; A real HASH JOIN. One scan produced the candidates; now bucket
      ; them by ALL shared bound variables ONCE, and each binding row consults its own
      ; bucket instead of the whole set.
      ;
      ; Without this the join was one scan and then N x M unification
      ; attempts — 250,000 of them for 500 entities, of which 499,500
      ; failed. Reducing the store operations to a constant had made the
      ; I/O honest while leaving the CPU quadratic, which is why a join
      ; that reads 2 ranges still took 5 seconds.
      (try
      (let [position join-position
            value-at (fn [d]
                       (cond (= position 0) (datom.index/-e d)
                             (= position 1) (datom.index/-a d)
                             (= position 2) (datom.index/-v d)
                             :else (datom.index/-tx d)))
            positions (mapv (fn [v]
                              (first (filterv (fn [i] (= v (get terms i))) [0 1 2 3])))
                            join-vars)
            ; The semantic projection follows language equality: 1 and 1.0,
            ; or a list and a vector, must land in the same bucket. Raw BEAM
            ; map keys do not have this property. Collisions still unify.
            datom-key (if (= 1 (count join-vars))
                        (fn [d] (BeamLisp.Ns.Rt/semantic-key (value-at d)))
                        (fn [d] (BeamLisp.Ns.Rt/semantic-key
                                  (mapv (fn [i] (get d i)) positions))))
            binding-key (if (= 1 (count join-vars))
                          (fn [b] (BeamLisp.Ns.Rt/semantic-key (get b join-var)))
                          (fn [b] (BeamLisp.Ns.Rt/semantic-key
                                    (mapv (fn [v] (get b v)) join-vars))))
            buckets (reduce (fn [acc d]
                              (let [_ (when (budget/current) (budget/spend-current! 1 (+ 64 (ec.data.bytes/encoded-size d))))
                                    k (datom-key d)]
                                (assoc acc k (conj (or (get acc k) []) d))))
                            {}
                            candidates)]
        (flat-into (fn [b]
                     (filterv some?
                              (mapv (fn [d] (unify-pattern b clause d))
                                    (or (get buckets (binding-key b)) []))))
                   bindings))
      ; Runtime-local / lazy values have no finite semantic key. Declining
      ; hashing preserves ordinary unification rather than inventing equality
      ; for them or forcing a lazy input solely to optimize the join.
      (catch _key-error
        ;; Managed work must never swallow exhaustion and restart as a
        ;; cartesian fallback. Unknown semantic keys refuse in this fragment.
        (when (budget/current) (throw _key-error))
        (flat-into (fn [b]
                     (filterv some? (mapv (fn [d] (unify-pattern b clause d)) candidates)))
                   bindings))))]
    (record-scan! {:clause clause
                   :shape shape
                   :index read-index
                   :components read-components
                   :prefixes prefixes
                   :join-var join-var
                   :join-vars join-vars
                   :join-position join-position
                   :candidates (count candidates)
                   :rows-in (count bindings)
                   :rows-out (count result)})
    result))

(defn- builtin-scan-once
  "Batch a database builtin (`get-else` or `missing?`) across all `bindings`
   in ONE store read instead of N individual `:eavt` lookups.

   Chooses between one `:aevt` column scan (when all rows ask for the same
   attribute and the column is smaller than the semi-join) and one
   `datoms-many :eavt` semi-join (when the store supports multi-scan and
   distinct `[e a]` pairs fit within `SEMI-JOIN-MAX`). Falls back to
   per-row `eval-builtin` only when attributes vary across rows and the
   store cannot multi-scan."
  [db bindings clause resolve-fn]
  (let [form (get clause 0)
        op (first form)
        rest-args (into [] (rest (rest form)))
        e-expr (get rest-args 0)
        a-expr (get rest-args 1)
        rows (mapv (fn [b]
                     [b (eval-expr b e-expr resolve-fn)
                        (eval-expr b a-expr resolve-fn)])
                   bindings)
        distinct-pairs (into [] (distinct-rows (mapv (fn [r] [(get r 1) (get r 2)]) rows)))
        first-a (get (first rows) 2)
        single-a (when (and (keyword? first-a)
                            (every? (fn [r] (= (get r 2) first-a)) rows))
                   first-a)
        n-pairs (count distinct-pairs)
        can-multi? (and (<= n-pairs SEMI-JOIN-MAX)
                        (datom.store/multi-scan? (datom.db/store-of db)))
        use-aevt? (and (some? single-a)
                       (or (not can-multi?)
                           ;; Probe whether the whole `:aevt` column is small
                           ;; enough to beat `n-pairs` individual `:eavt` seeks.
                           (let [lo (datom.index/key-prefix :aevt single-a)
                                 hi (datom.index/prefix-end lo)
                                 probe (datom.store/count-range (datom.db/store-of db)
                                         lo hi (max 64 (* 2 n-pairs)))]
                             (not (:capped? probe)))))]
    (if (and (not use-aevt?) (not can-multi?))
      (flat-into (fn [b] (eval-builtin db b clause resolve-fn)) bindings)
      (let [candidates (if use-aevt?
                         (datom.db/datoms db :aevt single-a)
                         (datom.db/datoms-many db :eavt distinct-pairs))
            _ (when-let [w (Process/get :datom_query_scan_work)]
                (Process/put :datom_query_scan_work (+ w (count candidates))))
            ;; Keep FIRST value per `[e a]`, matching `(first values)` in `eval-builtin`
            ;; (both `:aevt` and `:eavt` order values identically within `[e a]`).
            by-ea (reduce (fn [m d]
                            (let [k [(datom.index/-e d) (datom.index/-a d)]]
                              (if (contains? m k) m (assoc m k (datom.index/-v d)))))
                          {}
                          candidates)]
        (cond
          (= op (symbol "get-else"))
            (let [def-expr (get rest-args 2)
                  out (get clause 1)]
              (reduce (fn [acc r]
                        (let [b (get r 0)
                              k [(get r 1) (get r 2)]
                              v (if (contains? by-ea k)
                                  (get by-ea k)
                                  (eval-expr b def-expr resolve-fn))
                              ext (unify-term b out v)]
                          (if (nil? ext) acc (conj acc ext))))
                      []
                      rows))
          (= op (symbol "missing?"))
            (reduce (fn [acc r]
                      (let [k [(get r 1) (get r 2)]]
                        (if (contains? by-ea k) acc (conj acc (get r 0)))))
                    []
                    rows)
          :else [])))))

(defn run-clauses
  "Fold every clause over the binding set.

   A PATTERN clause is evaluated with one scan for the whole binding set
   (see `pattern-scan-once`), and DB builtins (`get-else`, `missing?`)
   batch across all bindings via `builtin-scan-once`. Everything else —
   predicates, functions, rules — is per-binding, because those are pure
   computation over a row and cost the store nothing."
  [db initial clauses resolve-fn rules-rel]
  (get (reduce (fn [state clause]
                 (let [bindings (get state 0)
                       ; The clauses still to come. A pattern can use a
                       ; LATER comparison predicate as a scan bound — the
                       ; planner puts predicates after the pattern that
                       ; binds their input, so the bound is always ahead.
                       later (into [] (rest (get state 1)))
                       ; A COMPUTED-relation pattern (`[?a :~similar ?b]`)
                       ; is a pattern shape but not a datom scan, so it does
                       ; NOT take the hash-join fast path — it routes through
                       ; eval-clause -> eval-pattern -> its provider.
                       next-bindings
                         (cond
                           (empty? bindings) []
                           (and (compiler.datalog.parse/pattern-clause? clause)
                                (not (computed-pattern? (first bindings) clause)))
                             (pattern-scan-once db bindings clause later)
                           (and (builtin-clause? clause)
                                (> (count bindings) 1))
                             (builtin-scan-once db bindings clause resolve-fn)
                           :else
                             (flat-into (fn [b] (eval-clause db b clause resolve-fn rules-rel))
                                        bindings))]
                   [next-bindings later]))
               [initial (into [] clauses)]
               clauses)
       0))

;; ── the public entry ────────────────────────────────────────────────

(defn- ns-resolve
  "Resolve a predicate op the way ordinary code in `source-ns` would:
   the querying namespace first, then refers, aliases, and finally
   `core` — `Env.fetch`'s candidate order, the same resolution the
   compiler applies to the code the query sits inside. A predicate is
   part of the caller's program; resolving it anywhere else made a
   helper defn'd next to the query an \"unknown predicate\".

   `str` rather than `name`: a qualified op `their.ns/f` keeps its
   qualifier so alias resolution can see it."
  [source-ns op]
  (functions/resolve-op op
    (fn [] (let [r (BeamLisp.Env/source_public_fetch source-ns (str op))]
             (if (= r :error) nil (second r))))))

(defn- bind-inputs
  "The initial binding ROWS implied by `:in` and the supplied arguments.

   Each form contributes differently, and the difference is the point:

     ?x        scalar     -> one row, one variable bound
     [?x ...]  collection -> ONE ROW PER VALUE
     [?x ?y]   tuple      -> one row, several variables
     [[?x ?y]] relation   -> one row per input row

   A collection or relation MULTIPLIES the rows, which is exactly how
   `IN (...)` and `join against this external table` are expressed
   without building query text or running the query N times.

   Rows multiply across forms, so two collections give the cartesian
   product \u2014 the same semantics as two patterns that share no variable."
  [forms supplied]
  (reduce
    (fn [rows pair]
      (let [form (get pair 0)
            value (get pair 1)
            extend (fn [row m] (merge row m))]
        (cond
          (compiler.datalog.parse/variable? form)
            (mapv (fn [row] (extend row {form value})) rows)

          (compiler.datalog.parse/collection-binding? form)
            (let [v (get form 0)]
              (flat-into (fn [row]
                           (mapv (fn [x] (extend row {v x})) (into [] value)))
                         rows))

          (compiler.datalog.parse/relation-binding? form)
            (let [vars (into [] (get form 0))]
              (flat-into (fn [row]
                                 (mapv (fn [tuple]
                                         ; EVERY row must match the binding
                                         ; width. A short row bound its
                                         ; missing variables to nil, which
                                         ; then matched nothing and quietly
                                         ; dropped out \u2014 a malformed input
                                         ; silently reducing the answer set
                                         ; rather than being reported.
                                         (let [vals (into [] tuple)]
                                           (if (= (count vars) (count vals))
                                             (extend row (zipmap vars vals))
                                             (throw (ex-info "relation input row does not match its binding form"
                                                             {:form form :row tuple
                                                              :expected (count vars)
                                                              :given (count vals)})))))
                                       (into [] value)))
                               rows))

          (compiler.datalog.parse/tuple-binding? form)
            (let [vars (into [] form)
                  vals (into [] value)]
              (if (= (count vars) (count vals))
                (mapv (fn [row] (extend row (zipmap vars vals))) rows)
                (throw (ex-info "tuple input does not match its binding form"
                                {:form form :value value
                                 :expected (count vars) :given (count vals)}))))

          :else (throw (ex-info "unrecognised :in binding form" {:form form})))))
    [{}]
    (mapv (fn [i] [(get forms i) (get supplied i)])
          (loop [i 0 acc []]
            (if (>= i (count forms)) acc (recur (+ i 1) (conj acc i)))))))

(def PLAN-CACHE-MAX
  "Distinct query forms the plan memo holds. Past this the oldest go.
   1 024 covers every literal query an application has; a program that
   templates values INTO the form (rather than binding them through `:in`)
   churns through it harmlessly. Entries also have a retained-data bound."
  1024)

(def PLAN-CACHE-ENTRY-MAX
  "Maximum charged retained bytes per query plan (1024 entries: <=64 MiB)."
  65536)

(def ^:private PLAN-CACHE
  "`{query-form → {:parsed :planned :in-forms}}` plus an insertion ring.
   Parse + validate + plan measured ~0.45 ms of a ~0.86 ms point query —
   half of every call, for a form that is a literal in the source. Keyed by
   the query VALUE, so the same form from any caller is one entry."
  (BeamLisp.LazyMemo/create_ref {:entries {} :order (queue/new) :misses 0}))

(def ^:private PLAN-HITS (BeamLisp.LazyMemo/create_ref 0))

(defn- count-plan-hit! []
 ;; A hit updates only an immediate integer, never the retained plan map.
 ;; Native CAS preserves concurrent readers without a Source callback argument.
 (loop []
  (let [current (BeamLisp.LazyMemo/read_versioned PLAN-HITS)
        result (BeamLisp.LazyMemo/exchange_version PLAN-HITS
                 (elem current 0) (inc (elem current 1)) :keep)]
   (case result :ok :ok :retry (recur)
    (throw (ex-info "Invalid private query hit transition" {:kind :invalid-plan-cache-transition}))))))

(defn- offer-plan [state query entry charge]
 (let [entries (Map/get state :entries)
       admitted? (and (ec.core.types/integer? charge) (> charge 0)
                      (<= charge PLAN-CACHE-ENTRY-MAX))
       added? (and admitted? (not (maps/is_key query entries)))
       entries (if added? (Map/put entries query entry) entries)
       order (if added? (queue/in query (Map/get state :order)) (Map/get state :order))
       popped (when (> (ec.core.collections.map/size entries) PLAN-CACHE-MAX) (queue/out order))
       entries (if popped (Map/delete entries (elem (elem popped 0) 1)) entries)
       order (if popped (elem popped 1) order)]
  (Map/merge state
   {:entries entries :order order :misses (inc (Map/get state :misses))
    :largest-entry-bytes (max (Map/get state :largest-entry-bytes 0) (or charge 0))
    :declined (+ (Map/get state :declined 0)
                 (if (or (nil? charge) (> charge PLAN-CACHE-ENTRY-MAX)) 1 0))})))

(defn- update-plan-cache! [operation query entry charge]
 ;; This private cell holds only charged finite plan data. Its closed metadata
 ;; operations accept neither an application callback nor a caller-selected
 ;; cell. Generic swap! would send the entire unrelated memo through Source's
 ;; callable-argument guard even for a one-counter hit; cache growth must not
 ;; consume an application's callback budget. Actual query callbacks retain
 ;; their ordinary invocation checks. CAS retries preserve concurrent updates.
 (loop []
  (let [current (BeamLisp.LazyMemo/read_versioned PLAN-CACHE)
        version (elem current 0) state (elem current 1)
        next (case operation
               :offer (offer-plan state query entry charge)
               :rank-watch (let [entries (Map/get state :entries) old (Map/get entries query)]
                             (if old (Map/put state :entries
                                       (Map/put entries query (Map/put old :rank-watch? true))) state))
               :result-cache (let [entries (Map/get state :entries) old (Map/get entries query)]
                               (if old (Map/put state :entries
                                         (Map/put entries query (Map/put old :result-cache? true))) state)))
        result (BeamLisp.LazyMemo/exchange_version PLAN-CACHE version next :keep)]
   (case result :ok :ok :retry (recur)
    (throw (ex-info "Invalid private query plan cache transition" {:kind :invalid-plan-cache-transition}))))))

(defn plan-cache-stats
  "`{:size :hits :misses}` — for tests and `datom/explain`."
  []
  (let [c (BeamLisp.LazyMemo/read PLAN-CACHE)]
    {:size (count (:entries c)) :hits (BeamLisp.LazyMemo/read PLAN-HITS) :misses (:misses c)
     :declined (or (:declined c) 0) :largest-entry-bytes (or (:largest-entry-bytes c) 0)
     :max-entry-bytes PLAN-CACHE-ENTRY-MAX}))

(defn- prepare
  "The parsed, validated and planned form of `query`, from the memo when
   this exact form has been seen. Throws `invalid query` exactly as the
   unmemoised path did — an invalid form is never cached."
  [query]
  ;; Keep ownership in the private cell. Reader-local snapshots need separate
  ;; admission and lifetime evidence before replacing this authoritative read.
  (let [hit (get (:entries (BeamLisp.LazyMemo/read PLAN-CACHE)) query)]
    (if (some? hit)
      (do (count-plan-hit!)
          hit)
      (let [parsed (compiler.datalog.parse/parse query)
            problems (into (compiler.datalog.parse/validate parsed)
                           (compiler.datalog.agg/validate-find (:find parsed)))]
        (if (seq problems)
          (throw (ex-info "invalid query" {:problems problems}))
          (let [entry {:parsed parsed
                       :planned (datom.query.plan/plan parsed)
                       :in-forms (compiler.datalog.parse/input-forms parsed)
                       :result-cache? false :rank-watch? false}]
            (let [charge (cache-data/footprint (tuple query entry))]
              (update-plan-cache! :offer query entry charge))
            entry))))))

(defn watch-rank-query!
  "Mark a bounded prepared plan for optional fallback telemetry. Ordinary cheap
   query forms never normalize store/retained keys for index economics."
  [query]
  (prepare query)
  (update-plan-cache! :rank-watch query nil nil)
  :ok)

(defn- execute-prepared* [prepared db inputs]
  (let [parsed (:parsed prepared)]
    (do
      (let [; `input-forms` includes the `%` rules source, so arguments line
            ; up positionally; `binding-forms` (variables only) is what
            ; `bind-inputs` consumes. When a `%` form is present we split its
            ; argument off, materialise the rules to a fixpoint, and thread
            ; the resulting relations into evaluation.
            in-forms (:in-forms prepared)
            supplied (into [] (or inputs '()))
            _ (when (not (= (count in-forms) (count supplied)))
                (throw (ex-info "wrong number of query inputs"
                                {:expected (count in-forms)
                                 :given (count supplied)
                                 :forms in-forms})))
            ; pair each input form with its argument, then separate the rules
            ; argument (the one whose form is `%`) from the binding arguments.
            rules-arg (loop [i 0]
                        (cond
                          (>= i (count in-forms)) nil
                          (compiler.datalog.parse/rules-var? (get in-forms i)) (get supplied i)
                          :else (recur (+ i 1))))
            _ (functions/guard! (:where parsed) rules-arg relation/relation)
            binding-forms (filterv (fn [f] (not (compiler.datalog.parse/rules-var? f))) in-forms)
            binding-args (filterv some?
                                  (mapv (fn [i]
                                          (if (compiler.datalog.parse/rules-var? (get in-forms i))
                                            nil
                                            [(get supplied i)]))
                                        ;; The query has finitely many input
                                        ;; forms, including none. A lazy range
                                        ;; still claims optional memo admission
                                        ;; when forced, even for zero inputs.
                                        (loop [i 0 indices []]
                                          (if (>= i (count in-forms)) indices
                                            (recur (+ i 1) (conj indices i))))))
            binding-args (mapv (fn [w] (get w 0)) binding-args)
            initial (bind-inputs binding-forms binding-args)
            ; FEAT-025: call-site adornment. Find every rule invocation in
            ; the where tree; positions bound by a constant or an :in input
            ; at EVERY call site become seeds, so body predicates over head
            ; args evaluate during materialisation instead of never firing.
            ; Multi-row inputs (tuple sources) skip seeding — conservative,
            ; never under-compute a call site.
            seeds (if (and (some? rules-arg) (= 1 (count initial)))
                    (compiler.datalog.rules/invocation-seeds
                      rules-arg (:where parsed) (get (into [] initial) 0))
                    {})
            ; materialise the rules (if any) to their least fixpoint BEFORE
            ; the main query runs. `eval-plain` is the callback the rules
            ; engine uses for ordinary (non-invocation) clauses — an
            ; `eval-clause` with no rules, since invocations are expanded by
            ; the rules engine itself against the in-progress relations.
            ; Predicates resolve in the QUERYING namespace — the same
            ; scope the query text sits in — captured here at entry.
            source-ns (BeamLisp.Env/current_ns)
            resolve-fn (fn [op] (ns-resolve source-ns op))
            rules-rel (if (some? rules-arg)
                        (compiler.datalog.rules/materialise
                          db rules-arg
                          (fn [d b clause] (eval-clause d b clause resolve-fn {}))
                          (or (:all seeds) {})
                          (or (:query seeds) {}))
                        {})
            planned (:planned prepared)
            find-elements (:find parsed)
            kind0 (compiler.datalog.parse/find-kind parsed)
            elements0 (cond
                        (= kind0 :scalar) [(get find-elements 0)]
                        (or (= kind0 :collection) (= kind0 :tuple)) (get find-elements 0)
                        :else find-elements)
            collector0 (ec.system.process/pdict-get TRACE-KEY)
            tracing0? (and (some? collector0) (not= :undefined collector0))
            ;; Single-pattern `(count ?e)` fast path: when there is 1 initial
            ;; binding row, 1 plain pattern clause `[?e :attr val]` (or `[?e :attr _]`
            ;; for cardinality-one), no `:with`, no rules, and not tracing, count
            ;; directly via `validity/count-datoms` (key-only `count-range` for
            ;; append-only attributes — zero datom decoding).
            fast-count
              (when (and (not tracing0?)
                         (= 1 (count initial))
                         (empty? (or (:with parsed) []))
                         (nil? rules-arg)
                         (= 1 (count (:where planned)))
                         (= 1 (count elements0))
                         (compiler.datalog.agg/aggregate-form? (get elements0 0))
                         (= 'count (compiler.datalog.agg/aggregate-op (get elements0 0))))
                (let [c (get (:where planned) 0)
                      b0 (get initial 0)
                      cnt-var (compiler.datalog.agg/aggregate-variable (get elements0 0))]
                  (when (and (compiler.datalog.parse/pattern-clause? c)
                             (<= 2 (count c) 3)
                             (not (computed-pattern? b0 c))
                             (= cnt-var (get c 0))
                             (not (contains? b0 cnt-var)))
                    (let [raw-a (get c 1)
                          a (if (compiler.datalog.parse/variable? raw-a) (get b0 raw-a) raw-a)
                          sch (datom.db/schema-of db)]
                      (when (and (keyword? a) (nil? (relation/relation a)))
                        (if (= 2 (count c))
                          ;; `[?e :attr]` -> each entity appears once iff cardinality-one
                          (when (not (datom.schema/many? sch a))
                            (validity/count-datoms db :aevt a))
                          (let [raw-v (get c 2)
                                v-bound? (and (compiler.datalog.parse/variable? raw-v)
                                              (contains? b0 raw-v))
                                v-const? (and (not (compiler.datalog.parse/variable? raw-v))
                                              (not (compiler.datalog.parse/blank? raw-v)))]
                            (cond
                              (and (or v-bound? v-const?) (datom.schema/indexed? sch a))
                                (validity/count-datoms db :avet a (if v-bound? (get b0 raw-v) raw-v))
                              (and (not v-bound?) (not v-const?)
                                   (not= raw-v cnt-var)
                                   (not (datom.schema/many? sch a)))
                                (validity/count-datoms db :aevt a)
                              :else nil))))))))
            ;; Single-pattern `:scalar` (`.`) / `:tuple` (`[?a ?b]`) early-exit
            ;; fast path: stops on the very first visible datom in O(1) via
            ;; `validity/first-datom` instead of scanning the entire column.
            fast-first
              (when (and (nil? fast-count)
                         (not tracing0?)
                         (= 1 (count initial))
                         (empty? (or (:with parsed) []))
                         (nil? rules-arg)
                         (= 1 (count (:where planned)))
                         (or (= kind0 :scalar) (= kind0 :tuple))
                         (not (compiler.datalog.agg/has-aggregates? elements0)))
                (let [c (get (:where planned) 0)
                      b0 (get initial 0)]
                  (when (and (compiler.datalog.parse/pattern-clause? c)
                             (<= 2 (count c) 3)
                             (not (computed-pattern? b0 c)))
                    (let [raw-e (get c 0)
                          raw-a (get c 1)
                          raw-v (when (= 3 (count c)) (get c 2))
                          a (if (compiler.datalog.parse/variable? raw-a) (get b0 raw-a) raw-a)
                          e-var? (compiler.datalog.parse/variable? raw-e)
                          v-var? (and (= 3 (count c)) (compiler.datalog.parse/variable? raw-v))
                          same-ev? (and e-var? v-var? (= raw-e raw-v))
                          e-bound? (and e-var? (contains? b0 raw-e))
                          e-const? (and (not e-var?) (not (compiler.datalog.parse/blank? raw-e)))
                          v-bound? (and v-var? (contains? b0 raw-v))
                          v-const? (and (= 3 (count c)) (not v-var?) (not (compiler.datalog.parse/blank? raw-v)))
                          sch (datom.db/schema-of db)]
                      (when (and (keyword? a) (nil? (relation/relation a)) (not same-ev?))
                        (let [e-val (cond e-bound? (get b0 raw-e) e-const? raw-e :else nil)
                              v-val (cond v-bound? (get b0 raw-v) v-const? raw-v :else nil)
                              d (cond
                                  (and (or e-bound? e-const?) (or v-bound? v-const?))
                                    (let [found (validity/first-datom db :eavt e-val a)]
                                      (if (and found (= (nth found 2) v-val)) found
                                          ;; multi-valued eavt needs fallback when first != v-val
                                          (if found :fallback nil)))
                                  (or e-bound? e-const?)
                                    (validity/first-datom db :eavt e-val a)
                                  (and (or v-bound? v-const?) (datom.schema/indexed? sch a))
                                    (validity/first-datom db :avet a v-val)
                                  (and (not v-bound?) (not v-const?))
                                    (validity/first-datom db :aevt a)
                                  :else :fallback)]
                          (when (not= d :fallback)
                            (if (nil? d)
                              {:hit? true :value nil}
                              (let [b1 (cond-> b0
                                         (and e-var? (not e-bound?)) (assoc raw-e (nth d 0))
                                         (and v-var? (not v-bound?)) (assoc raw-v (nth d 2)))
                                    fvars (compiler.datalog.parse/find-variables parsed)
                                    row (mapv (fn [v] (get b1 v)) fvars)]
                                {:hit? true
                                 :value (if (= kind0 :scalar) (get row 0) row)})))))))))]
        (cond
          (some? fast-count)
          {:value (if (= 0 fast-count)
                    (cond
                      (= kind0 :scalar) nil
                      (= kind0 :collection) []
                      (= kind0 :tuple) nil
                      :else #{})
                    (cond
                      (= kind0 :scalar) fast-count
                      (= kind0 :collection) [fast-count]
                      (= kind0 :tuple) [fast-count]
                      :else #{[fast-count]}))
           :work (max 1 fast-count)}
          (:hit? fast-first)
          {:value (:value fast-first) :work 1}
          :else
          (let [bindings (run-clauses db initial (:where planned) resolve-fn rules-rel)]
        ; With an aggregate present, the fold runs over the raw BINDINGS
        ; rather than over projected tuples — projecting first would
        ; collapse rows that differ only in an aggregated variable, and
        ; `[:find ?city (count ?e)]` would count one person per city.
        ; The engine joins the same way for every find spec and aggregate; only
        ; the final PROJECTION differs. `kind` (Datomic's find specs) reshapes
        ; the row set: :relation a SET, :scalar `.` one value, :collection a
        ; VECTOR of the first column, :tuple the first row.
        (let [kind (compiler.datalog.parse/find-kind parsed)
              ; the actual find ELEMENTS, unwrapped from a collection/tuple
              ; vector spelling so an aggregate inside `[(sum ?x) ...]` is seen
              elements (cond
                         (= kind :scalar) [(get find-elements 0)]
                         (or (= kind :collection) (= kind :tuple)) (get find-elements 0)
                         :else find-elements)
              rows (if (compiler.datalog.agg/has-aggregates? elements)
                     ; aggregate FOLDS the raw bindings; `:with` variables keep
                     ; rows an aggregate would otherwise collapse (ADR-162).
                     (into [] (compiler.datalog.agg/aggregate elements bindings (or (:with parsed) [])))
                     (mapv (fn [b] (mapv (fn [v] (get b v)) (compiler.datalog.parse/find-variables parsed)))
                           bindings))]
          {:value (cond
                    (= kind :scalar) (if (empty? rows) nil (get (first rows) 0))
                    (= kind :collection) (into [] (distinct-rows (mapv (fn [r] (get r 0)) rows)))
                    (= kind :tuple) (if (empty? rows) nil (first rows))
                    :else (set rows))
           :work (max (count bindings) (count initial))})))))))

(defn- execute-prepared [prepared database inputs]
  (let [previous (Process/get :datom_query_scan_work)]
    (Process/put :datom_query_scan_work 0)
    (try
      (let [result (execute-prepared* prepared database inputs)
            scanned (Process/get :datom_query_scan_work)
            ;; A selective join can do substantial work and still return one
            ;; row. Learn that work too, while leaving ordinary tiny point
            ;; queries on their existing cheap admission path.
            selective? (>= scanned (max 128 (* 8 (max 1 (:work result)))))]
        (if (or selective? (nil? (:value result))
                (and (or (sequential? (:value result)) (set? (:value result))
                         (map? (:value result)))
                     (empty? (:value result))))
          (assoc result :work (max (:work result) scanned))
          result))
      (finally
        (if previous (Process/put :datom_query_scan_work previous)
          (Process/delete :datom_query_scan_work))))))

(defn- flat-read-attrs [parsed]
  ;; This is a closed execution subset, not an assertion about arbitrary code.
  ;; No arbitrary functions, computed relations, rules, pull or raw DB escape.
  ;; Built-in aggregate folds are engine-owned and bind the same dependencies.
  (let [clauses (:where parsed)
        kind (compiler.datalog.parse/find-kind parsed)
        elements (cond (= kind :scalar) [(first (:find parsed))]
                       (= kind :collection) [(first (first (:find parsed)))]
                       (= kind :tuple) (first (:find parsed))
                       :else (:find parsed))]
    (when (and (<= 1 (count clauses) 64)
               (every? (fn [x] (or (compiler.datalog.parse/variable? x)
                                  (compiler.datalog.agg/aggregate-form? x))) elements)
               (every? (fn [f] (or (compiler.datalog.parse/variable? f)
                                  (compiler.datalog.parse/collection-binding? f)))
                       (compiler.datalog.parse/input-forms parsed))
               (every? (fn [c]
                         (and (compiler.datalog.parse/pattern-clause? c)
                              (<= 3 (count c) 4)
                              (keyword? (get c 1))
                              (nil? (relation/relation (get c 1))))) clauses))
      (vec (distinct-rows (mapv (fn [c] (get c 1)) clauses))))))

(defn- supplied-rules-input [parsed supplied]
  (let [forms (compiler.datalog.parse/input-forms parsed)
        values (into [] supplied)]
    (loop [i 0]
      (cond
        (>= i (count forms)) nil
        (compiler.datalog.parse/rules-var? (get forms i)) (get values i)
        :else (recur (+ i 1))))))

(defn- plain-read-attrs
  ([parsed] (plain-read-attrs parsed nil))
  ([parsed supplied]
   (let [rules (when supplied (supplied-rules-input parsed supplied))]
     (if (some? rules)
       (read-plan/attributes-with-rules parsed rules)
       (or (flat-read-attrs parsed) (read-plan/attributes parsed))))))

(defn- finite-cache-inputs? [parsed supplied]
  ;; Collection and rule input semantics are owned by bind-inputs; cache only
  ;; concrete finite vectors/lists. Lazy/external input producers keep authoritative reads.
  (let [forms (compiler.datalog.parse/input-forms parsed)]
    (and (= (count forms) (count supplied))
         (let [values (into [] supplied)]
           (loop [i 0]
             (if (>= i (count forms)) true
               (let [form (get forms i) value (get values i)]
                 (if (or (compiler.datalog.parse/variable? form)
                         (and (compiler.datalog.parse/collection-binding? form)
                              (or (vector? value) (ec.core.types/list? value)))
                         (and (compiler.datalog.parse/rules-var? form)
                              (vector? value)))
                   (recur (+ i 1)) false))))))))

(defn q-uncached
  "Authoritative execution for profiling/parity checks, without result reuse."
  [query db & inputs]
  (functions/check-query! query)
  (datom.query.analytic/ensure-registered!)
  (:value (execute-prepared (prepare query) db inputs)))

(defn q
  "Ordinary queries automatically reuse supported, nontrivial pattern joins.
   Unknown code and temporal views retain authoritative execution."
  [query db & inputs]
  (functions/check-query! query)
  (datom.query.analytic/ensure-registered!)
  (let [prepared (prepare query)
        ;; Admission also precedes a result-cache hit. A plan prepared by a
        ;; trusted caller must never grant a later external query its authority.
        _ (when (functions/restricted?)
            (let [forms (:in-forms prepared) supplied (vec inputs)
                  rules (loop [i 0]
                          (cond (>= i (count forms)) nil
                                (compiler.datalog.parse/rules-var? (nth forms i)) (get supplied i)
                                :else (recur (inc i))))]
              (functions/guard! (:where (:parsed prepared)) rules relation/relation)))
        ordinary-start (when (:rank-watch? prepared) (ec.core.time/monotonic-time :microsecond))
        collector (ec.system.process/pdict-get TRACE-KEY)
        tracing? (and (some? collector) (not= :undefined collector))
        attrs (when (and (not tracing?) (:result-cache? prepared)
                         (finite-cache-inputs? (:parsed prepared) inputs))
                (plain-read-attrs (:parsed prepared) inputs))
        stamp (when attrs (validity/read-stamp db attrs))
        key (when stamp [::result (datom.db/view-key (assoc db :basis-t 0)) query inputs])
        hit (when stamp (cache-data/lookup :datom.query.results key stamp))]
    ;; Lookup is not a transaction with code publication. Recheck evidence
    ;; before returning a retained model result; a racing reload must miss.
    (if (and (:hit? hit) (= stamp (validity/read-stamp db attrs)))
      (do (validity/record-read-attrs! db attrs)
          (when (:rank-watch? prepared)
            (rank-demand/record-ordinary!
              (cache-data/key-data (datom.store/identity-of (datom.db/store-of db)) 0)
              query inputs (- (ec.core.time/monotonic-time :microsecond) ordinary-start)))
          (:value hit))
      (let [watch? (and (:rank-watch? prepared) (Process/whereis :datom.query.rank-demand))
            started (when watch? (ec.core.time/monotonic-time :microsecond))
            executed (execute-prepared prepared db inputs) result (:value executed)]
        (when watch?
          (rank-demand/record-ordinary!
            (cache-data/key-data (datom.store/identity-of (datom.db/store-of db)) 0)
            query inputs (- (ec.core.time/monotonic-time :microsecond) ordinary-start))
          (rank-demand/record-scan!
            (cache-data/key-data (datom.store/identity-of (datom.db/store-of db)) 0)
            query inputs {:elapsed-us (- (ec.core.time/monotonic-time :microsecond) started)
                          :work-steps (:work executed)
                          :rows (cond (nil? result) 0
                                      (or (sequential? result) (set? result) (map? result)) (count result)
                                      :else 1) :basis (datom.db/basis-t db)}))
        ;; Small and unsupported queries never pay retained-key normalization.
        ;; Learn only from actual work; the hint is bounded by the plan ring.
        (when (and (not tracing?) (>= (:work executed) 32)
                   (finite-cache-inputs? (:parsed prepared) inputs))
          (when-let [attrs (or attrs (plain-read-attrs (:parsed prepared) inputs))]
            (when-not (:result-cache? prepared)
              (update-plan-cache! :result-cache query nil nil))
            ;; First use learns the work hint only. Retention requires
            ;; evidence from BEFORE execution, including empty reads and code.
            (when stamp
              ;; Owner initialization may publish code; compare afterwards.
              (cache-data/ready! :datom.query.results)
              (when-let [after (validity/read-stamp db attrs)]
                (when (= stamp after)
                  (cache-data/put! :datom.query.results key after result))))))
        result))))
