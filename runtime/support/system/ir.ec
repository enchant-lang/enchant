; ir.bl — the shared substrate for proof engines that read bl-ANF.
;
; ── Why this exists ──────────────────────────────────────────────────────
;
; The proof engines (footprint, termination, model, smt, typed) historically
; read the SURFACE reader-node tree — the s-expression before macro expansion.
; That made each engine re-implement a slice of the compiler: it had to know
; what `->`, `when`, `doto`, `if-let` mean, and it gave up (→ :opaque-world)
; on anything it had not taught itself. The compiler ALREADY expanded every
; macro and resolved every symbol when it produced bl-ANF. Reading the IR
; instead means one meaning for a program, computed once, by the compiler.
;
; This namespace is the vocabulary that reading holds in common:
;
;   * NODE ACCESS   — child-nodes, an op-agnostic structural view
;   * ALIAS ENV     — because ANF names every intermediate, a resource op
;                     sees a fresh local (`r`), not the global it stands for.
;                     The alias env carries {local-name → resource-it-aliases};
;                     a local bound to a COMPUTED value is not a nameable
;                     resource (→ :opaque-world), exactly the surface rule for
;                     a non-symbol argument.
;   * ANNOTATE      — write a proof into every node's :ann, EAGERLY (the
;                     descriptor boundary refuses a LazySeq).
;
; The field names below are the anf.bl vocabulary verbatim:
;   :tuple :elems · :map :pairs [[k v]…] · :struct :fields [[k v]…]
;   clause {:pats [pat…] :guard n|nil :body n} · pattern {:pop …}
; Getting these wrong silently walks nothing, so they live in ONE place.

(ns system.ir (:require [anf :as anf]))

; ── opaque top ────────────────────────────────────────────────────────────
;
; A resource we cannot name (a computed value, an unknown callee's world)
; collapses to this single top. Engines that care (footprint) treat it as
; conflicting with everything; engines that do not simply ignore it.
(def opaque-world :opaque-world)

; ── node access ─────────────────────────────────────────────────────────

(defn node? [n] (and (map? n) (contains? n :op)))

(defn program-clauses
  "All clauses of a prepared program function, with the legacy single-body
   entry accepted at this shared data boundary."
  [d]
  (if (seq (:clauses d)) (:clauses d) [{:params (:params d) :body (:body d)}]))

(defn global-key
  "Semantic identity for a global analysis edge or resource. Exact members
   carry a tagged namespace/name pair; lexical program names retain their
   existing spelling. No qualified member can borrow a bare-name proof."
  [node]
  (cond (= :binding (:op node)) [:phase-binding (:reference node)]
        (= :global (:op node))
          (if (= :exact (:lookup node)) [:qualified-global (:ns node) (:name node)] (:name node))))

; ── the canonical numeric op ─────────────────────────────────────────────
;
; compiler.bl emits a 2-arity core numeric op as ONE node —
;   {:op :arith :fun <BeamLisp.Num name> :bif <erlang BIF> :args (x y)}
; — and the int/decimal dispatch (the is_map scaffold) exists ONLY in
; lower.bl, at emission. So an analysis never matches a dispatch shape: the
; arithmetic is the node. `arith-bif` hands back the BIF reading for the
; engines whose invariants are integer-only (the prover, the termination
; checker, the type checker never reason about decimals).

(defn arith-bif
  "If `node` is a canonical `:arith`, the equivalent `{:op :remote :mod
   :erlang :fun op :args [x y]}` over the operand nodes; else `node`
   unchanged. Idempotent — and a RENAME, not a pattern match: the dispatch
   has not happened at this tier, so there is no shape here that can rot."
  [node]
  (if (and (map? node) (= :arith (:op node)))
    {:op :remote :mod :erlang :fun (:bif node) :args (:args node) :ann (:ann node)}
    node))


(defn op [n] (:op n))

(defn child-nodes
  "Shared eager executable-child traversal. The ANF grammar owns operand
   shapes; unknown operations refuse instead of silently hiding effects."
  [node] (anf/executable-children node))

(defn- finite-concat [& xs] (apply concat xs))

; ── pattern variables (for scope shadowing) ───────────────────────────────

(defn pattern-vars
  "Every :pvar name bound by pattern `p`, recursively. A clause binding these
   introduces COMPUTED locals: any alias of the same name must be shadowed."
  [p] (anf/pattern-vars p))

(defn clause-pattern-vars
  "Every var bound across all of a clause's :pats."
  [cl]
  (mapcat pattern-vars (:pats cl)))

(defn pattern-expressions
  "Executable pattern operands from the canonical grammar, excluding binders."
  [pattern] (anf/pattern-expressions pattern))

; ── alias environment ──────────────────────────────────────────────────────
;
; env : {local-name(binary) → resource-name(binary) | :opaque-world}
; A resource is nameable when it is a GLOBAL (its author name) or a local that
; ALIASES a global. Anything else — a computed value — is unnameable.

(def empty-aliases {})

(defn resource-of
  "The resource named by argument node `a0` under alias env `aliases`:
   a :global's author name, a :var's alias (or opaque if the local is a
   computed value), else :opaque-world."
  [aliases a0]
  (cond
    (nil? a0) opaque-world
    (contains? #{:global :binding} (:op a0)) (global-key a0)
    (= :var (:op a0)) (get aliases (:name a0) opaque-world)
    :else opaque-world))

(defn alias-for
  "What a let-bound local stands for when its init is a pure reference:
   a global's name, or the alias the init var already carries. nil when the
   init is a COMPUTED value (the local is then not a nameable resource)."
  [aliases init]
  (cond
    (contains? #{:global :binding} (:op init)) (global-key init)
    (= :var (:op init))    (get aliases (:name init))
    :else nil))

(defn let-env
  "The alias env for a :let body: bind the new local to what its init aliases,
   or shadow any prior alias of that name when the init is computed."
  [aliases let-node]
  (let [al (alias-for aliases (:init let-node))]
    (if (nil? al) (dissoc aliases (:name let-node)) (assoc aliases (:name let-node) al))))

(defn clause-env
  "The alias env inside a clause body: every pattern var is a computed local,
   so shadow any alias it collides with."
  [aliases cl]
  (reduce (fn [al v] (dissoc al v)) aliases (clause-pattern-vars cl)))

; ── loop desugaring recognition ────────────────────────────────────────────
;
; The compiler lowers `(loop [v INIT…] BODY)` / `(recur V…)` to a Y-combinator
; self-application (compiler.bl self-apply/compile-recur):
;
;   loop  → (apply (let loop_N (fn [self] (fn [v…] BODY')) …) INIT…)
;   recur → (apply (apply (var loop_N) [(var loop_N)]) V…)
;
; Both engines that read loops (footprint, termination) must see through this
; plumbing, so the recognisers live here in the shared substrate.

(defn- self-fn? [n]
  (and (map? n) (= :fn (:op n)) (= 1 (count (:clauses n)))
       (= 1 (count (:pats (first (:clauses n)))))))

(defn self-scaffold?
  "Is `n` the compiler's self-application scaffold?
   (let self (fn [self] INNER) (apply (var self) [(var self)]))
   — the ONE shape every fn and loop is emitted through (compiler `self-apply`).
   INNER appears exactly once, as the outer fn's body; the let body is the
   knot `(self self)`. (Before the linearity fix the let body was a second
   copy of INNER — the shape system.linear now forbids.)"
  [n]
  (and (map? n) (= :let (:op n)) (self-fn? (:init n))
       (let [b (:body n) cl (first (:clauses (:init n))) p (first (:pats cl))]
         (and (nil? (:guard cl)) (= :pvar (:pop p)) (= (:name n) (:name p))
              (= :fn (:op (:body cl)))
              (map? b) (= :apply (:op b)) (map? (:fn b)) (= :var (:op (:fn b)))
              (= (:name n) (:name (:fn b))) (= 1 (count (:args b)))
              (= :var (:op (first (:args b)))) (= (:name n) (:name (first (:args b))))))))

(defn scaffold-inner
  "The INNER fn of a self scaffold (the compiled fn/loop body-fn)."
  [n]
  (:body (first (:clauses (:init n)))))

(defn anf-loop?
  "Is `n` a compiled loop scaffold?
   (apply SELF-SCAFFOLD inits) where the scaffold's inner is the loop fn."
  [n]
  (and (map? n) (= :apply (:op n))
       (let [f (:fn n)]
         (and (self-scaffold? f) (= :fn (:op (scaffold-inner f)))))))

(defn loop-parts
  "{:self :vars :body :inits} of a recognised loop scaffold `n`."
  [n]
  (let [f (:fn n)
        inner (scaffold-inner f)
        clause (first (:clauses inner))]
    {:self  (:name f)
     :vars  (map :name (:pats clause))
     :body  (:body clause)
     :inits (:args n)}))

(defn recur?
  "Is `n` a back-edge to loop `self`? (apply (apply (var self) [(var self)]) V…).
   With `self` nil, matches the structural shape of ANY recur."
  ([n] (recur? n nil))
  ([n self]
   (and (map? n) (= :apply (:op n))
        (let [g (:fn n)]
          (and (map? g) (= :apply (:op g)) (map? (:fn g)) (= :var (:op (:fn g)))
               (or (nil? self) (= self (:name (:fn g)))))))))

(defn recur-vals
  "The next-value NODES of a recur (its outer apply args)."
  [n]
  (:args n))

; ── canonical call-site reading ────────────────────────────────────────────
;
; A call appears in bl-ANF in exactly three shapes, and every engine that asks
; "who is called, with what arguments" must read them ONE way — or a rewrite
; that changes the shape (RT.invoke → a native :apply) silently drops calls,
; flow and effects from whichever engine still matches only the old spelling.
;
;   :invoke  RT.invoke(f, CONS)
;     the general CALLABLE ABI. `f` is a callable VALUE — a fn, a keyword, a
;     map/set, or the $blfn dispatch tuple — and the argument nodes are the
;     cells of the cons chain. Arity and dispatch are decided at RUNTIME by
;     RT.invoke/2 (compiler `anf-invoke`).
;   :apply   {:op :apply :fn f :args [n…]}
;     a NATIVE function-value application: `f` is a fn value and the args are
;     the ALREADY-UNPACKED nodes (not cons-packed). This is the shape a
;     direct-call rewrite produces from the :invoke above.
;   :remote  {:op :remote :mod M :fun F :args [n…]}
;     a RESOLVED host/primitive call: module, function and arity are exact.
;
; :mode keeps the CALLABLE ABI distinct from a native :apply — they are not
; the same operation (the ABI may accept a keyword/map/set and check arity at
; runtime; a native apply is a raw function application). Facts such as arity
; come from the ARGUMENTS read here; an author :ann is never consulted.
;
; The compiled loop scaffold, its recur back-edge and the self scaffold's own
; knot are :apply TERMS but CONTROL, not calls (anf-loop?/recur?/knot?).
; call-site answers nil for them, so no engine mistakes re-entry for a call.

(def inv-mod :Elixir.BeamLisp.Ns.Rt)

(defn knot?
  "(apply (var s) [(var s)]) — the self scaffold's own knot, `(self self)`:
   structurally the same local applied to itself, the fn/loop re-entry point.
   A genuine callable-ABI `(f f)` is an :invoke, never this; only a
   direct-call rewrite could emit the native form, and it does not target a
   bare self-application — so this reading stays sound over compiler output."
  [n]
  (let [f (:fn n) args (:args n)]
    (and (= :apply (:op n)) (map? f) (= :var (:op f))
         (= 1 (count args))
         (let [a (first args)] (and (map? a) (= :var (:op a)) (= (:name f) (:name a)))))))

(defn cons-args
  "The heads of a proper ANF cons chain as a vector, stopping at the first
   non-cons cell (:enil yields []). The canonical unpacking of the argument
   chain RT.invoke carries."
  [chain]
  (loop [n chain acc []]
    (if (and (map? n) (= :cons (:op n)))
      (recur (:tail n) (conj acc (:head n)))
      acc)))

(defn cons-tail
  "The tail an ANF cons chain ends in when it is NOT `:enil` (a computed list,
   e.g. a variable), else nil."
  [chain]
  (loop [n chain]
    (cond
      (and (map? n) (= :cons (:op n))) (recur (:tail n))
      (and (map? n) (= :enil (:op n))) nil
      :else n)))

(defn- unpack-invocation [chain]
  (loop [node chain args []]
    (if (and (map? node) (= :cons (:op node)))
      (recur (:tail node) (conj args (:head node)))
      (if (and (map? node) (= :enil (:op node))) (tuple args nil)
        (tuple args node)))))

(defn call-site
  "Canonical reading of a CALL node `n`, else nil. One uniform map for the
   three call shapes (RT.invoke / native :apply / resolved :remote):

     {:mode   :invoke | :apply | :remote
      :callee c          ; the callee NODE (:invoke's f / :apply's :fn), or nil
      :args   [node…]    ; the ARGUMENT nodes (the cons chain unpacked for :invoke)
      :mod M :fun F      ; the resolved target (:remote only)
      :arity  n}         ; (count args) — read from the arguments, never :ann

   nil when `n` is not a call — including the compiled loop scaffold, its recur
   back-edge and the self scaffold's knot, which are :apply terms but CONTROL."
  [n]
  (let [op (:op n)]
   (cond
    (= :invoke op)
      (let [[args tail] (unpack-invocation (:arguments n))]
        ;; A computed argument list still contributes its tail expression,
        ;; while its actual arity remains unknown.
        (if (nil? tail)
          {:mode :invoke :callee (:callee n) :args args :mod nil :fun nil :arity (count args)}
          {:mode :invoke :callee (:callee n) :args (conj args tail) :heads args :rest tail
           :mod nil :fun nil :arity nil}))
    (= :remote op)
      (let [as (vec (:args n))]
        {:mode :remote :callee nil :args as
         :mod (:mod n) :fun (:fun n) :arity (count as)})
    (= :apply op)
      (if (or (anf-loop? n) (recur? n) (knot? n))
        nil
        (let [as (vec (:args n))]
          {:mode :apply :callee (:fn n) :args as
           :mod nil :fun nil :arity (count as)}))
    :else nil)))

; ── annotate: write a proof onto the IR ────────────────────────────────────

(defn- eager [xs] (apply list xs))

(defn ann-put
  "Return node `n` with key `k` = `v` added to its :ann. A no-op on non-nodes."
  [n k v]
  (if (node? n) (assoc n :ann (assoc (or (:ann n) {}) k v)) n))

(defn ann-get [n k] (get (:ann n) k))

(declare rewrite rewrite-child)
(defn rewrite
  "Bottom-up rewrite of executable ANF nodes. Literals and annotation payloads
   are opaque data, even when a quoted map happens to contain :op. Collections
   are rebuilt eagerly so the checked descriptor never receives lazy children."
  [f n]
  (if (not (node? n)) n
    (let [rebuilt (if (= :lit (:op n)) n
                    (reduce (fn [m field]
                              (if (= field :ann) m
                                (assoc m field (rewrite-child f (get m field)))))
                            n (keys n)))]
      (f rebuilt))))
(defn- rewrite-child [f x]
  (cond
    (node? x) (rewrite f x)
    (and (map? x) (contains? x :pop))
      (anf/map-pattern-expressions (fn [key] (rewrite f key)) x)
    (and (map? x) (contains? x :body) (contains? x :pats))
      (assoc x :pats (rewrite-child f (:pats x))
               :guard (rewrite f (:guard x)) :body (rewrite f (:body x)))
    (list? x) (eager (map (fn [y] (rewrite-child f y)) x))
    (vector? x) (into [] (map (fn [y] (rewrite-child f y)) x))
    :else x))
(defn annotate
  "Recursively store (f node) at (:ann node) k, through the shared ANF rewrite.
   Bottom-up: f can read child annotations. Literal data is never executable."
  [f k n]
  (rewrite (fn [node] (ann-put node k (f node))) n))

(defn- literal-count? [node]
 (and (= :lit (:op node)) (ec.core.types/integer? (:val node)) (>= (:val node) 0)))

(defn- dispatch-layout [node]
 (when (and (= :tuple (:op node)) (= 3 (count (:elems node))))
  (let [[head fixed variadic] (:elems node) pairs (:pairs fixed)]
   (when (and (= :lit (:op head)) (ec.core.compare/= :"$blfn" (:val head))
               (= :map (:op fixed)) (ec.core.types/list? pairs)
               (every? (fn [pair] (and (or (ec.core.types/list? pair) (vector? pair))
                                      (= 2 (count pair)) (literal-count? (first pair)))) pairs)
               (or (and (= :lit (:op variadic)) (nil? (:val variadic)))
                   (and (= :tuple (:op variadic)) (= 2 (count (:elems variadic)))
                        (literal-count? (first (:elems variadic))))))
    (let [keys (mapv (fn [pair] (:val (first pair))) pairs)]
     (when (= keys (vec (distinct keys)))
      {:fixed pairs :variadic (when (= :tuple (:op variadic))
                               {:minimum (:val (first (:elems variadic)))
                                :function (second (:elems variadic))})}))))))

(defn blfn-value?
 "Recognize the exact tagged dispatch container, not a printed tag spelling.
  function-shape separately checks that each slot has its required native arity."
 [node] (some? (dispatch-layout node)))

(defn- native-function-shape [node remaining]
 (when (> remaining 0)
  (cond
   (= :fn (:op node))
    (when (and (ec.core.types/list? (:clauses node))
                (every? (fn [cl] (ec.core.types/list? (:pats cl))) (:clauses node)))
     (let [arities (set (map (fn [cl] (count (:pats cl))) (:clauses node)))]
      (when (= 1 (count arities)) {:arities arities})))
   (self-scaffold? node) (native-function-shape (scaffold-inner node) (dec remaining))
   (= :let (:op node)) (native-function-shape (:body node) (dec remaining))
   (= :do (:op node)) (native-function-shape (last (:stmts node)) (dec remaining))
   :else nil)))

(defn- function-shape-bounded [node remaining]
 (when (> remaining 0)
   (cond
    (= :fn (:op node)) (native-function-shape node remaining)
    (self-scaffold? node) (native-function-shape (scaffold-inner node) (dec remaining))
    (= :tuple (:op node))
     (when-let [layout (dispatch-layout node)]
      (let [fixed (:fixed layout) variadic (:variadic layout)
           valid? (fn [value arity]
                    (= {:arities #{arity}} (native-function-shape value (dec remaining))))]
      (when (and (every? (fn [pair] (valid? (second pair) (:val (first pair)))) fixed)
                  (or (nil? variadic) (valid? (:function variadic) (inc (:minimum variadic)))))
       (cond-> {:arities (set (map (fn [pair] (:val (first pair))) fixed))}
        (some? variadic) (assoc :variadic-min (:minimum variadic))))))
    (= :let (:op node)) (function-shape-bounded (:body node) (dec remaining))
    (= :do (:op node)) (function-shape-bounded (last (:stmts node)) (dec remaining))
    :else nil)))

(defn function-shape
  "Static callable arities over canonical ANF. Nil means unknown, never zero
   arities. Binding a closure does not execute its initialization. Both actor and
   native linking use this contract instead of re-reading source signatures.
   Malformed dispatch, inconsistent native clauses or more than 256 wrappers
   return unknown. Counts prove arity only, not purity or successful matching."
  [node]
  (function-shape-bounded node 256))

(defn accepts-arity?
  "Whether a known callable contract accepts n arguments. Unknown shapes fail
   closed; fixed and variadic entrypoints share this decision at every linker."
  [shape n]
  (and (ec.core.types/integer? n) (>= n 0) (some? shape)
       (or (contains? (:arities shape) n)
           (and (ec.core.types/integer? (:variadic-min shape)) (>= (:variadic-min shape) 0)
                (>= n (:variadic-min shape))))))
