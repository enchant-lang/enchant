; rt.bl — the runtime's PUBLIC namespace.
;
; This file is the runtime's face and nothing else: one defn per public name,
; each delegating to the sub-namespace that owns the decision. The folder beside
; it (`rt/`) carries the implementation, in the same shape the `krt` prototype
; proved out (kind · seq · eq · key · number · reduce · …).
;
; WHY A FACADE. The compiler, the `core` link table and every caller name a
; MODULE and a FUNCTION. A BL namespace `rt` emits `Elixir.BeamLisp.Ns.Rt`
; (`Emit.module_for/1`), so making this namespace the runtime means every
; existing seam — `mod-rt`, the link rows, literal `hash_key`, the `lib/**/*.ex`
; callers — names a real module with a real export surface, and nothing in the
; toolchain has to learn a new naming rule.
;
; The cost is one call per operation: facade → owner. That is deliberate and
; measured: it is the first thing P5 optimises, and it keeps the ownership
; boundary visible in a stack trace while the port is in flight.
;
; (Names appear here only once their owner exists. A facade that claimed a name
; it could not serve would fail at RUNTIME, not at compile time — the link table
; is consulted on invocation — so the surface is grown alongside the port.)

(ns rt)

;; ════ rt.raw ═══════════════════════════════════════════════════════════════════
; rt/raw.bl — the runtime's raw constructors, from BIFs alone.
;
; WHY THIS FILE EXISTS. A runtime cannot call the language it implements to
; build its own values: `(cons 1 xs)` is a PRELUDE function, `(list 1 2)` is a
; prelude function, and the prelude's init needs the primitives this package
; supplies. Anything the runtime builds therefore has to come from the BEAM
; itself.
;
; WHAT THE BEAM GIVES (measured, not assumed):
;   * `()` — the empty list is a READER literal, so it needs no constructor;
;   * `'(a b c)` — a quoted list compiles to a literal list, likewise free;
;   * a syntax-quoted list of unquotes, `` `(~a ~b) ``, is compiled by the
;     reader/compiler to literal cons cells (`anf/cons-cell`) onto `()`: no
;     prelude call, a fresh proper list;
;   * `erlang:'++'/2` with a one-element left operand is one cons in front of
;     its right operand, shared, whatever that operand is. The BEAM compiler
;     folds `[x] ++ xs` to `[x|xs]`; the native template does the same.
;
; So a cons is `(erlang/++ `(~x) xs)` and a tuple is `list_to_tuple` of a
; syntax-quoted list: one construction each, and the same text on both
; backends. (This used to be a five-BIF dance through make_tuple, setelement,
; tuple_to_list and lists:append/1.)



(defn empty-list
  "The empty list, as a term. The literal, not a call."
  []
  ())

(defn raw-cons
  "The cons cell `[x|xs]`: `[x]` appended in front of `xs`, whose spine is
   shared. `xs` need not be a list, exactly as for `[x|xs]`."
  [x xs]
  (ec.core.collections.seq/append `(~x) xs))

(defn raise-argument
  "Raise `%ArgumentError{message: msg}` — the exception the runtime's refusals
   have always been, so `ex-message` and a `catch ArgumentError` see one shape
   whichever runtime raised."
  [msg]
  (ec.core.conditions/error (Elixir.ArgumentError/exception msg)))

(defn tuple2
  "A 2-tuple, from a fresh two-element list."
  [a b]
  (ec.core.collections.tuple/from-list `(~a ~b)))

(defn tuple3 [a b c]
  (ec.core.collections.tuple/from-list `(~a ~b ~c)))

(defn list-of
  "A list of the given items, built left to right. Convenience for the small
   static tables the package needs to build at load time."
  [items]
  (lists/foldr (fn [x acc] (raw-cons x acc)) () items))


;; ════ rt.kind ══════════════════════════════════════════════════════════════════
; krt/kind.bl — the ONE classifier every runtime protocol dispatches on.
;
; Why this file exists: the Elixir runtime decides "what kind of thing is this"
; in at least five independent places — the clause heads of rt.ex's protocol
; functions, the `rank/1` table behind `compare`, the `call_shape/1` table
; behind `invoke`, the per-type `when is_bl_map(...)` exclusions, and the
; `guard-bifs`/`num-bifs` tables in the compiler. Each is maintained by hand and
; each can disagree with the others; Set's own moduledoc warns that rt's set
; clauses MUST precede its `is_bl_map` clauses "or count/seq/first read the
; struct's fields instead of the members" — an invariant enforced by comment.
;
; One classifier makes the ordering hazard structural instead of documentary: a
; struct can never be mistaken for a map because `kind` asks the struct first.
;
; This file is written with raw Erlang BIFs only. Every `erlang/...` call below
; lowers to a direct Core Erlang remote call; none of them routes through
; BeamLisp.Ns.Rt, so `krt` carries no dependency on the runtime it is replacing.
; (Writing `(= a b)` here would emit a linked call to BeamLisp.Ns.Rt.eqv/2 — the
; compiler's call-lowering shortcut — so equality is spelled `erlang/==`.) The
; one shared dependency is `rt.raw` — the BIF-level constructors a runtime needs
; so that it never calls the language it implements.
;
; EQUALITY OF KINDS uses `(erlang/== x MOD)`, not a `case` on literal atoms,
; because the module atoms are computed once at load time; a `case` would have
; to repeat each literal everywhere.
;
; REPAIRS over the first prototype (NATIVE-PLAN §5):
;   * predicates are now read off `kind` instead of sniffing field presence, so
;     `(vector? {:items 1})` is false — a plain map with a `:items` key used to
;     satisfy `vector?` while `kind` called it `:map`;
;   * every reserved tuple tag from `BeamLisp.Guards/@internal_tuple_tags` is
;     classified (not just symbol/blfn/remote/bl_vec), so `{:meta f m}`,
;     `{:bl_deftype …}` and `{:bl_reify …}` are no longer mistaken for data
;     tuples whose fields leak through `first`/`count`/`seq`;
;   * kinds are one public descriptor vector `representations`, and `struct-kind`
;     reads it — there is no second module→kind table to drift;
;   * unknown structs are `:opaque`; only structs registered as beam-lisp records
;     are `:record`.



;; ── registered representation modules ──────────────────────────────────────
; Computed once at load: `case` patterns elsewhere would have to repeat each
; literal atom in every clause.







; The reference types, from `lib/beam_lisp/refs.ex`. `BeamLisp.Guards.is_ref_type/1`
; names exactly these four modules — plus `Reduced` and `Decimal`, registered just
; above — as "the types that hold a value behind an indirection … none of them is a
; collection". The classifier has to know them by name for the same reason it
; knows Vector: `struct?` answers `not is_ref_type(x)`, so a struct it cannot
; recognise as a reference is reported as a struct a program may inspect — wrong
; for a ref cell, right for a `%Date{}`. Registering them here keeps ONE table:
; `Guards` holds the Elixir-side list, this holds the runtime-side one.





;; ── reserved tuple tags (the guards.ex authority, mirrored) ─────────────────
; `BeamLisp.Guards/@internal_tuple_tags` is the production single place that
; decides what is data and what is machinery. A reserved tag means the tuple is
; language machinery, not a positional data value: it must stay opaque to
; `first`/`rest`/`count`/`seq`. `reserved-tags` is public and `semantic_test`
; asserts it equals the host list, so the mirror cannot drift silently.












(defn kind-struct-mod
  "The `__struct__` module of `x`, or nil when `x` is not a struct. A struct IS
   a map on the BEAM, so this is where 'map' and 'struct' are separated — once,
   for every protocol in the runtime."
  [x]
  (cond
    (ec.core.types/map? x) (cond (ec.core.collections.map/has-key? :__struct__ x) (ec.core.collections.map/lookup :__struct__ x)
                            :else nil)
    :else nil))

(defn- literal-struct-kind
  "Every REGISTERED struct representation and its kind — THE table. Literal
   module atoms in a `cond` compile to a select on the atom: no load-time state,
   no `Env` lookup, nothing to keep in step. Adding a representation is one
   clause here and one in `registered-family`."
  [mod]
  (cond
    (ec.core.compare/equivalent? mod :"Elixir.BeamLisp.Vector") :vector
    (ec.core.compare/equivalent? mod :"Elixir.BeamLisp.LazySeq") :lazy
    (ec.core.compare/equivalent? mod :"Elixir.BeamLisp.Set") :set
    (ec.core.compare/equivalent? mod :"Elixir.BeamLisp.Sorted.SortedSet") :sorted-set
    (ec.core.compare/equivalent? mod :"Elixir.BeamLisp.Sorted.SortedMap") :sorted-map
    (ec.core.compare/equivalent? mod :"Elixir.BeamLisp.Decimal") :decimal
    (ec.core.compare/equivalent? mod :"Elixir.BeamLisp.Reduced") :reduced
    (ec.core.compare/equivalent? mod :"Elixir.BeamLisp.Atom") :ref-cell
    (ec.core.compare/equivalent? mod :"Elixir.BeamLisp.Volatile") :ref-cell
    (ec.core.compare/equivalent? mod :"Elixir.BeamLisp.Promise") :ref-cell
    (ec.core.compare/equivalent? mod :"Elixir.BeamLisp.Future") :ref-cell
    :else :not-registered))


(defn- struct-kind [mod]
  (let [k (literal-struct-kind mod)]
    (cond
      (ec.core.compare/equivalent? k :not-registered)
      (cond (BeamLisp.Record/record_module? mod) :record
            :else :opaque)
      :else k)))

(defn- tuple-kind [x]
  (cond
    (ec.core.compare/equivalent? 0 (ec.core.collections.tuple/size x)) :tuple
    :else (let [h (ec.core.collections.tuple/element-at-1 1 x)]
            (cond
              (ec.core.compare/equivalent? h :"$blfn") :blfn
              (ec.core.compare/equivalent? h :"$remote") :remote
              (ec.core.compare/equivalent? h :"$macro") :macro
              (ec.core.compare/equivalent? h :"$protocol") :protocol
              (ec.core.compare/equivalent? h :"$transient") :transient
              (ec.core.compare/equivalent? h :symbol) :symbol
              (ec.core.compare/equivalent? h :meta) :meta
              (ec.core.compare/equivalent? h :bl_deftype) :deftype
              (ec.core.compare/equivalent? h :bl_reify) :reify
              (ec.core.compare/equivalent? h :bl_vec) :opaque
              :else :tuple))))

(defn kind-kind
  "The single classification of a beam-lisp value.

   The order is load-bearing and belongs to exactly one place: nils and scalars
   first, then the CONTAINERS, then the rare leaf types. A struct is a map, so
   the struct check runs before the plain-map answer and can never be forgotten.

   The container tests come before `is_function`/`is_pid`/`is_port`/
   `is_reference` because a walk classifies collections on every step and
   essentially never classifies a pid. This order answers a vector in 7 tests
   where the scalar-first order took 13, and a list in 8 where it took 11. The
   tests are mutually exclusive — a term has one type — so the order is a pure
   cost decision, not a semantic one."
  [x]
  (cond
    (ec.core.compare/equivalent? x nil) :nil
    (ec.core.types/boolean? x) :bool
    (ec.core.types/atom? x) :atom
    (ec.core.types/integer? x) :int
    (ec.core.types/float? x) :float
    (ec.core.types/binary? x) :text
    (ec.core.types/map? x) (cond
                        (ec.core.collections.map/has-key? :__struct__ x)
                        (struct-kind (ec.core.collections.map/lookup :__struct__ x))
                        :else :map)
    (ec.core.types/list? x) :list
    (ec.core.types/tuple? x) (tuple-kind x)
    (ec.core.types/fn? x) :fn
    (ec.system.process/process? x) :pid
    (ec.core.types/port? x) :port
    (ec.system.process/ref? x) :ref
    :else :other))

;; ── kind predicates ────────────────────────────────────────────────────────
; Each is a one-line read of the one table, so no predicate can drift from the
; classifier. The first prototype sniffed field presence (`is_map_key :items`),
; which let a plain map answer `vector?` while `kind` answered `:map`.

(declare kind-family)

(defn- no-clause
  "RT's refusal for a value that has no clause: `FunctionClauseError` for a
   function, a tagged value, a number or a keyword; `ArgumentError` for a
   reference type. The port answered 0/nil for them — a silent wrong answer
   where RT raised, which is what the tests of opacity pin."
  [fname arity x]
  (cond
    (ec.core.compare/equivalent? (kind-kind x) :ref-cell)
      (raise-argument (ec.data.bytes/from-iolist
                        `(~fname ": " ~(Elixir.Kernel/inspect (ec.core.collections.map/lookup :__struct__ x)) " is a reference, not a collection")))
    :else
      (ec.core.conditions/error (Elixir.FunctionClauseError/exception
                      `(~(tuple2 :module :"Elixir.BeamLisp.Ns.Rt") ~(tuple2 :function (ec.data.codec/string-to-atom fname)) ~(tuple2 :arity arity))))))

(defn- struct-of?
  "True when `x` is a struct of module `mod` — the one test a hot leaf needs,
   without running the whole classifier."
  [x mod]
  (and (ec.core.types/map? x) (ec.core.compare/= mod (maps/get :__struct__ x nil))))

(defn- is-kind? [x kd] (ec.core.compare/equivalent? (kind-kind x) kd))

(defn kind-nil? [x] (is-kind? x :nil))
(defn kind-bool? [x] (is-kind? x :bool))
(defn kind-keyword? [x] (is-kind? x :atom))
(defn kind-symbol? [x]
  (if (and (ec.core.types/tuple? x) (ec.core.compare/equivalent? 3 (ec.core.collections.tuple/size x))
           (ec.core.compare/equivalent? :meta (ec.core.collections.tuple/element-at-1 1 x)))
    (kind-symbol? (ec.core.collections.tuple/element-at-1 2 x))
    (is-kind? x :symbol)))
(defn kind-string? [x] (is-kind? x :text))
(defn kind-fn? [x]
  (let [kd (kind-kind x)]
    (cond
      (ec.core.compare/equivalent? kd :fn) true
      (ec.core.compare/equivalent? kd :blfn) true
      (ec.core.compare/equivalent? kd :remote) true
      :else false)))
(defn kind-int? [x] (is-kind? x :int))
(defn kind-float? [x] (is-kind? x :float))
(defn kind-decimal? [x] (is-kind? x :decimal))
(defn kind-number? [x] (ec.core.compare/equivalent? (kind-family (kind-kind x)) :number))
(defn kind-vector? [x] (struct-of? x :"Elixir.BeamLisp.Vector"))
(defn kind-set? [x] (is-kind? x :set))
(defn kind-sorted-set? [x] (is-kind? x :sorted-set))
(defn kind-lazy? [x] (is-kind? x :lazy))
(defn kind-sorted-map? [x] (is-kind? x :sorted-map))
(defn kind-record? [x] (is-kind? x :record))
(defn kind-map? [x] (is-kind? x :map))
(defn kind-sequential? [x] (ec.core.compare/equivalent? (kind-family (kind-kind x)) :sequential))
(defn kind-ident? [x]
  (cond
    (ec.core.compare/equivalent? (kind-kind x) :atom) true
    (ec.core.compare/equivalent? (kind-kind x) :symbol) true
    :else false))
(defn kind-ref-type? [x]
  (cond
    (ec.core.compare/equivalent? (kind-kind x) :ref) true
    (ec.core.compare/equivalent? (kind-kind x) :port) true
    (ec.core.compare/equivalent? (kind-kind x) :pid) true
    (ec.core.compare/equivalent? (kind-kind x) :fn) true
    (ec.core.compare/equivalent? (kind-kind x) :blfn) true
    (ec.core.compare/equivalent? (kind-kind x) :remote) true
    :else false))
(defn kind-coll? [x]
  (cond
    (ec.core.compare/equivalent? (kind-kind x) :list) true
    (ec.core.compare/equivalent? (kind-kind x) :vector) true
    (ec.core.compare/equivalent? (kind-kind x) :lazy) true
    (ec.core.compare/equivalent? (kind-kind x) :set) true
    (ec.core.compare/equivalent? (kind-kind x) :sorted-set) true
    (ec.core.compare/equivalent? (kind-kind x) :map) true
    (ec.core.compare/equivalent? (kind-kind x) :sorted-map) true
    (ec.core.compare/equivalent? (kind-kind x) :record) true
    :else false))

;; ── semantic family ────────────────────────────────────────────────────────
; The comparison/equality family a kind belongs to. `krt.eq` orders and compares
; by family, not by kind, so a list, a vector and a lazy seq with the same
; elements are one value, and a set equals its sorted sibling. The registered
; struct families are read from the descriptors themselves. Primitive scalar
; families below have no separate descriptor to keep in sync.
(defn- registered-family
  "The comparison family of a REGISTERED struct kind — the other half of
   `literal-struct-kind`'s table."
  [kd]
  (cond
    (ec.core.compare/equivalent? kd :vector) :sequential
    (ec.core.compare/equivalent? kd :lazy) :sequential
    (ec.core.compare/equivalent? kd :set) :set
    (ec.core.compare/equivalent? kd :sorted-set) :set
    (ec.core.compare/equivalent? kd :sorted-map) :map
    (ec.core.compare/equivalent? kd :decimal) :number
    (ec.core.compare/equivalent? kd :reduced) :identity
    (ec.core.compare/equivalent? kd :ref-cell) :identity
    :else :opaque))

(defn kind-family
  "kind → family: the equality/ordering class a kind belongs to. `krt.eq`
   compares by family, so a list, a vector and a lazy seq with the same elements
   are one value, and a set equals its sorted sibling. A `cond` over literal
   atoms — no table, no `Env` lookup — because it is asked on every comparison."
  [kd]
  (cond
    (ec.core.compare/equivalent? kd :nil) :nil
    (ec.core.compare/equivalent? kd :bool) :bool
    (ec.core.compare/equivalent? kd :int) :number
    (ec.core.compare/equivalent? kd :float) :number
    (ec.core.compare/equivalent? kd :text) :text
    (ec.core.compare/equivalent? kd :symbol) :symbol
    (ec.core.compare/equivalent? kd :atom) :atom
    (ec.core.compare/equivalent? kd :list) :sequential
    (ec.core.compare/equivalent? kd :map) :map
    (ec.core.compare/equivalent? kd :record) :record
    (ec.core.compare/equivalent? kd :tuple) :tuple
    (ec.core.compare/equivalent? kd :meta) :meta
    (ec.core.compare/equivalent? kd :fn) :identity
    (ec.core.compare/equivalent? kd :blfn) :identity
    (ec.core.compare/equivalent? kd :remote) :identity
    (ec.core.compare/equivalent? kd :pid) :identity
    (ec.core.compare/equivalent? kd :port) :identity
    (ec.core.compare/equivalent? kd :ref) :identity
    :else (registered-family kd)))


;; ════ rt.call ══════════════════════════════════════════════════════════════════
; rt/call.bl — function invocation and callability.






;; Multi-fn construction
(defn call-multi-fn
  ([clauses]
   (tuple3 :"$blfn" clauses nil))
  ([clauses variadic]
   (tuple3 :"$blfn" clauses variadic)))

 ;; Helper to convert any seqable collection to an argument list.
(declare k-to-list)
(defn- seq-to-args
  "The argument spread shares the runtime's ONE seqability implementation.
   Lists/vectors/lazy sequences preserve their existing fast paths; sets, maps,
   records, tuples and text use k-to-list. Scalars decline through seq, rather
   than maintaining an inconsistent second collection whitelist in apply."
  [s]
  (cond
    (ec.core.compare/equivalent? s nil) ()
    (ec.core.types/list? s) s
    (struct-of? s :"Elixir.BeamLisp.Vector") (BeamLisp.Vector/to_list s)
    (struct-of? s :"Elixir.BeamLisp.LazySeq") (BeamLisp.LazySeq/to_list s)
    :else (k-to-list s)))

;; Error message
(defn- plural [n]
  (cond (ec.core.compare/equivalent? n 1) "" :else "s"))

(defn- call-describe [v]
  (cond
    (ec.core.types/integer? v) "a number"
    (ec.core.types/float? v) "a number"
    (ec.core.types/binary? v) "a string"
    (ec.core.compare/equivalent? nil v) "nil"
    (ec.core.types/boolean? v) "a boolean"
    (ec.core.types/list? v) "a list"
    (ec.core.types/map? v)
      (cond
        (ec.core.compare/equivalent? (maps/get :__struct__ v nil) :"Elixir.BeamLisp.LazySeq") "a lazy seq"
        (and (ec.core.types/atom? (maps/get :__struct__ v nil))
             (ec.core.compare/not= nil (maps/get :__struct__ v nil)))
          (cond (or (kind-ref-type? v) (ec.core.compare/equivalent? :ref-cell (kind-kind v))) "a reference" :else "an opaque host value")
        :else "a value")
    :else "a value"))

(defn- call-shape
  "RT's `call_shape/1`: `{kind help}` for a value that IS callable at some
   arity, nil for one that never is. The message names what the value accepts."
  [v]
  (cond
    (ec.core.types/fn? v)
      (tuple2 "fn" "a fn takes exactly the arguments its parameter list declares")
    (and (ec.core.types/tuple? v) (ec.core.compare/equivalent? 3 (ec.core.collections.tuple/size v))
         (ec.core.compare/equivalent? :"$blfn" (ec.core.collections.tuple/element-at-1 1 v)))
      (let [ks (lists/sort (maps/keys (ec.core.collections.tuple/element-at-1 2 v)))
            fixed (cond (ec.core.compare/equivalent? ks ()) nil
                        :else (lists/join "/" (lists/map (fn [a] (ec.data.codec/format-integer a)) ks)))
            var (ec.core.collections.tuple/element-at-1 3 v)]
        (tuple2 "fn"
          (cond
            (and (ec.core.compare/equivalent? nil fixed) (ec.core.types/tuple? var))
              (ec.data.bytes/from-iolist `("a variadic fn taking " ~(ec.data.codec/format-integer (ec.core.collections.tuple/element-at-1 1 var)) " or more arguments"))
            (ec.core.types/tuple? var)
              (ec.data.bytes/from-iolist `("a fn of " ~fixed " arguments, or " ~(ec.data.codec/format-integer (ec.core.collections.tuple/element-at-1 1 var)) " or more"))
            :else (ec.data.bytes/from-iolist `("a fn of " ~fixed " arguments")))))
    (and (ec.core.types/tuple? v) (ec.core.compare/equivalent? 3 (ec.core.collections.tuple/size v))
         (ec.core.compare/equivalent? :"$remote" (ec.core.collections.tuple/element-at-1 1 v)))
      (tuple2 "fn" (ec.data.bytes/from-iolist
                     `("a host fn " ~(Elixir.Kernel/inspect (ec.core.collections.tuple/element-at-1 2 v)) "." ~(ec.data.codec/atom-to-string (ec.core.collections.tuple/element-at-1 3 v)))))
    (ec.core.types/map? v)
      (let [m (maps/get :__struct__ v nil)]
        (cond
          (ec.core.compare/equivalent? m :"Elixir.BeamLisp.Vector") (tuple2 "vector" "a vector is a function of its index: ([10 20] 1)")
          (ec.core.compare/equivalent? m :"Elixir.BeamLisp.Set") (tuple2 "set" "a set is a function of its members: (#{1 2} 1)")
          (ec.core.compare/equivalent? m :"Elixir.BeamLisp.Sorted.SortedSet") (tuple2 "sorted set" "a sorted set is a function of its members")
          (ec.core.compare/equivalent? m :"Elixir.BeamLisp.Sorted.SortedMap") (tuple2 "sorted map" "a sorted map is a function of its keys: (sm :k)")
          (and (ec.core.types/atom? m) (ec.core.compare/not= m nil)) nil
          :else (tuple2 "map" "a map is a function of its keys: ({:a 1} :a), or with a default: ({:a 1} :zz :none)")))
    (and (ec.core.types/atom? v) (ec.core.compare/not= v nil) (ec.core.compare/not= v true) (ec.core.compare/not= v false))
      (tuple2 "keyword" "a keyword looks itself up in a map: (:a {:a 1})")
    :else nil))

(defn call-call-shape-error
  "The message for calling `v` with `arity` arguments — RT's, clause for clause."
  [v arity]
  (let [shape (call-shape v)]
    (cond
      (ec.core.compare/equivalent? nil shape)
        (ec.data.bytes/from-iolist
          `("cannot call " ~(Elixir.Kernel/inspect v `(~(tuple2 :limit 3) ~(tuple2 :printable_limit 40)))
            " — " ~(call-describe v) " is not a function"))
      :else
        (ec.data.bytes/from-iolist
          `("a " ~(ec.core.collections.tuple/element-at-1 1 shape) " called with " ~(ec.data.codec/format-integer arity)
            " argument" ~(plural arity) " — " ~(ec.core.collections.tuple/element-at-1 2 shape))))))

;; ── the call protocol ──────────────────────────────────────────────────────



(defn- facade-get
  "`get` for `invoke`'s keyword and map clauses — one implementation of indexing."
  ([m k] (coll-get m k nil))
  ([m k d] (coll-get m k d)))

(defn- bad-call [f arity]
  (raise-argument (call-call-shape-error f arity)))

(defn- invoke-multi
  "The multi-fn tag tuple: `fixed` is the arity→fn map, `variadic` is `{min, f}`
   or nil. RT's own clause, one for one — including the shape of the variadic
   call, which passes the first `min` arguments followed by the REST AS ONE
   LIST. That is what makes `str`'s `{0, fn args -> … end}` receive its whole
   argument list in a single parameter."
  [f args]
  (let [fixed (ec.core.collections.tuple/element-at-1 2 f)
        variadic (ec.core.collections.tuple/element-at-1 3 f)
        arity (ec.core.collections.seq/count args)]
    (cond
      (ec.core.collections.map/has-key? arity fixed)
      (ec.core.functions/apply (maps/get arity fixed) args)

      (ec.core.compare/equivalent? variadic nil)
      (bad-call f arity)

      :else
      (let [mn (ec.core.collections.tuple/element-at-1 1 variadic)
            vf (ec.core.collections.tuple/element-at-1 2 variadic)]
        (cond
          (ec.core.compare/>= arity mn)
          (ec.core.functions/apply vf
            (lists/append (lists/sublist args mn)
                    (raw-cons (lists/nthtail mn args) ())))
          :else (bad-call f arity))))))

;; THE INVOCATION GATE (T). Its guarantee: inside an admitted Source extent of
;; THIS process (a row of Env's protected `beam_lisp_source_extent_heads` table
;; keyed by the pid), every invoked callable and its actual arguments pass Env's
;; capture/target policy. Outside every extent it is a no-op. Env counts its
;; pid-keyed head rows in one atomics cell, published at its persistent_term
;; key when the table is created, and maintains the count in the table owner
;; (the only writer), so a zero count proves no process has an extent and the
;; gate costs one persistent_term read and one atomics read, with no ETS
;; lookup and no `function_exported`. A nonzero count, or no published cell
;; (early recovery, a Gambit host without Env custody), takes the full check
;; below, unchanged.
(defn- source-callable! [f]
 ;; Early recovery has no managed G preparation. New G refuses to prepare unless
 ;; this native gate exists, so the preboot compatibility edge grants no Source.
 (let [live (persistent_term/get :bl_source_extent_heads_live nil)]
  (when (or (ec.core.compare/equivalent? nil live) (ec.core.compare/not= 0 (atomics/get live 1)))
   (when (ec.core.functions/exported? :Elixir.BeamLisp.Env :check_source_callable! 1)
    (BeamLisp.Env/check_source_callable! f)))) f)

(defn- source-invocation! [f args]
 ;; One full callable+actual-arguments check. Old native recovery has no managed
 ;; Source admission; current prepare! requires every invocation-gate export.
 (let [live (persistent_term/get :bl_source_extent_heads_live nil)]
  (when (or (ec.core.compare/equivalent? nil live) (ec.core.compare/not= 0 (atomics/get live 1)))
   (cond
    (ec.core.functions/exported? :Elixir.BeamLisp.Env :check_source_invocation! 2)
      (BeamLisp.Env/check_source_invocation! f args)
    (ec.core.functions/exported? :Elixir.BeamLisp.Env :check_source_callable! 1)
      (BeamLisp.Env/check_source_callable! f)))) f)
(defn- source-invocation1! [f x]
 ;; Env guards its private Source head BEFORE building any argument list.
 (let [live (persistent_term/get :bl_source_extent_heads_live nil)]
  (when (or (ec.core.compare/equivalent? nil live) (ec.core.compare/not= 0 (atomics/get live 1)))
   (cond
    (ec.core.functions/exported? :Elixir.BeamLisp.Env :check_source_invocation1! 2)
      (BeamLisp.Env/check_source_invocation1! f x)
    (ec.core.functions/exported? :Elixir.BeamLisp.Env :check_source_callable! 1)
      (BeamLisp.Env/check_source_callable! f)))) f)
(defn- source-invocation2! [f a b]
 (let [live (persistent_term/get :bl_source_extent_heads_live nil)]
  (when (or (ec.core.compare/equivalent? nil live) (ec.core.compare/not= 0 (atomics/get live 1)))
   (cond
    (ec.core.functions/exported? :Elixir.BeamLisp.Env :check_source_invocation2! 3)
      (BeamLisp.Env/check_source_invocation2! f a b)
    (ec.core.functions/exported? :Elixir.BeamLisp.Env :check_source_callable! 1)
      (BeamLisp.Env/check_source_callable! f)))) f)

(defn call-invoke
  "Call `f` with the argument LIST `args`.

   A plain BEAM fn is answered first, by `erlang/is_function/1`: it IS the
   classifier's `:fn` clause, and the nine container/scalar tests above that
   clause in `kind-kind` are pure cost for the overwhelmingly common call.
   Every other value is classified once by `rt.kind/kind`, so the whole question
   \"what is this and how do I call it\" stays one read of the one classifier
   rather than a chain of `is_*` tests kept in the classifier's order.

   The clauses mirror `BeamLisp.Ns.Rt.invoke/2`: a plain fn, a multi-fn, a dynamic
   remote handle, a keyword (a function of maps), a vector (of its indices), a
   set (of its members), a sorted collection, and a plain map (of its keys).
   The port had the first three and treated a plain map as callable — both too
   permissive (a struct is a map, so a Vector was callable as a lookup) and too
   narrow (a keyword, a vector and a set were all uncallable). Nothing else is
   callable, and the last clause says so in a sentence rather than leaving the
   reader a host stack frame naming the wrong function."
  ([f] (call-invoke f ()))
  ([f args]
   (source-invocation! f args)
   (let [kd (cond (ec.core.types/fn? f) :fn :else (kind-kind f))
         n (ec.core.collections.seq/count args)]
     (cond
       ;; A plain fn: the overwhelmingly common case — and the ONE case the
       ;; classifier reaches only after nine container/scalar tests.
       ;; `erlang/is_function/1` IS the classifier's `:fn` clause (a fun has no
       ;; other kind), so a plain fn is answered directly and those nine tests
       ;; are never run; every other value is classified once by `kind-kind`,
       ;; exactly as before. `length(args)` is still bound eagerly above, so an
       ;; improper argument list still raises `badarg` before `apply`, and
       ;; `erlang:apply/2` still raises the BEAM's own arity refusal.
       (ec.core.compare/equivalent? kd :fn) (ec.core.functions/apply f args)

       (ec.core.compare/equivalent? kd :blfn) (invoke-multi f args)

       ;; Dynamic invocation of a host-module handle: the runtime half of the
       ;; capability gate, whose static half the compiler enforces. A handle
       ;; made at :global carries no authority into a capped env — the CALLING
       ;; env's grants decide. The port first applied the handle unchecked,
       ;; which let a capped sandbox call any module through a handle it was
       ;; given (caps_test: "a $remote handle created at :global cannot fire
       ;; inside a capped env", and the confused-deputy DOCTRINE test).
       (ec.core.compare/equivalent? kd :remote)
       (let [m (ec.core.collections.tuple/element-at-1 2 f) fun (ec.core.collections.tuple/element-at-1 3 f)]
         (cond
           (BeamLisp.Env/caps_allowed? m (BeamLisp.Env/op_of m fun))
           (if (and (ec.core.compare/equivalent? m :Elixir.System)
                    (or (ec.core.compare/equivalent? fun :get_env) (ec.core.compare/equivalent? fun :fetch_env)
                            (ec.core.compare/equivalent? fun :fetch_env!) (ec.core.compare/equivalent? fun :put_env) (ec.core.compare/equivalent? fun :delete_env)
                        (ec.core.compare/equivalent? fun :cmd) (ec.core.compare/equivalent? fun :shell)))
            (if (ec.core.functions/exported? :Elixir.BeamLisp.Env :os_env_call 2)
             (BeamLisp.Env/os_env_call fun args)
             (if (ec.core.compare/equivalent? :undefined (ec.system.process/pdict-get :bl-osenv-overlay))
              (ec.core.functions/apply m fun args) (ec.core.conditions/error :command_environment_host_unavailable)))
            (ec.core.functions/apply m fun args))
           :else (ec.core.conditions/error (Elixir.BeamLisp.CompileError/exception
                                 `(~(tuple2 :message
                                      (ec.data.bytes/from-iolist
                                        `("module " ~(Elixir.Kernel/inspect m) " is not granted in this environment "
                                          "(dynamic invocation of " ~(Elixir.Kernel/inspect m) "." ~(ec.data.codec/atom-to-string fun)
                                          "/" ~(ec.data.codec/format-integer n) " denied)"))))))))

       ;; Keywords are functions of maps: `(:a m)` is `(get m :a)`.
       (ec.core.compare/equivalent? kd :atom)
       (cond
         (ec.core.compare/equivalent? n 1) (facade-get (ec.core.collections.seq/first args) f)
         (ec.core.compare/equivalent? n 2) (facade-get (ec.core.collections.seq/first args) f (ec.core.collections.seq/first (ec.core.collections.seq/rest args)))
         :else (bad-call f n))

       ;; Vectors are functions of their indices: `([a b] 1)` is `(nth [a b] 1)`.
       (ec.core.compare/equivalent? kd :vector)
       (cond
         (ec.core.compare/equivalent? n 1)
         (if (ec.core.types/integer? (ec.core.collections.seq/first args))
          (BeamLisp.Vector/nth f (ec.core.collections.seq/first args))
          (raise-argument (ec.data.bytes/from-iolist
           (list "a vector indexes by integer, got " (Elixir.Kernel/inspect (ec.core.collections.seq/first args))))))
         :else (bad-call f n))

       ;; Sets are functions of their members: the member, or the default.
       ;; The answer is the STORED member, the canonical key (Q3): `(#{1} 1.0)`
       ;; is 1. `get` owns that, as it does for maps.
       (ec.core.compare/equivalent? kd :set)
       (cond
         (ec.core.compare/equivalent? n 1) (facade-get f (ec.core.collections.seq/first args))
         (ec.core.compare/equivalent? n 2) (facade-get f (ec.core.collections.seq/first args) (ec.core.collections.seq/first (ec.core.collections.seq/rest args)))
         :else (bad-call f n))

       (ec.core.compare/equivalent? kd :sorted-set)
       (cond
         (ec.core.compare/equivalent? n 1) (facade-get f (ec.core.collections.seq/first args))
         (ec.core.compare/equivalent? n 2) (facade-get f (ec.core.collections.seq/first args) (ec.core.collections.seq/first (ec.core.collections.seq/rest args)))
         :else (bad-call f n))

       (ec.core.compare/equivalent? kd :sorted-map)
       (cond
         (ec.core.compare/equivalent? n 1) (facade-get f (ec.core.collections.seq/first args))
         (ec.core.compare/equivalent? n 2) (facade-get f (ec.core.collections.seq/first args) (ec.core.collections.seq/first (ec.core.collections.seq/rest args)))
         :else (bad-call f n))

       ;; A plain map is a function of its keys. A struct never reaches here:
       ;; each has its own kind, which is the ordering hazard the classifier
       ;; removes for every protocol at once.
       (ec.core.compare/equivalent? kd :map)
       (cond
         (ec.core.compare/equivalent? n 1) (facade-get f (ec.core.collections.seq/first args))
         (ec.core.compare/equivalent? n 2) (facade-get f (ec.core.collections.seq/first args) (ec.core.collections.seq/first (ec.core.collections.seq/rest args)))
         :else (bad-call f n))

       :else (bad-call f n)))))

;; invocable? checks if a value can be called with a specific arity.
;;
;; The clauses mirror `BeamLisp.Ns.Rt.invocable?/2` one for one, because the
;; compiler's call-head dispatch is the caller: it lets a local shadow a linked
;; global only when the local's value is actually callable, so a wrong answer
;; here silently re-routes a call. Three of the four defects this port had are
;; the kind a probe cannot see — a probe asks about the cases its author
;; thought of.
(defn call-invocable? [value arity]
  (cond
    ;; A plain fn: EXACT arity. (`fun_info(f, :arity)` returns the 2-tuple
    ;; `{:arity, n}`, so comparing it to an integer was always false — every
    ;; plain fn answered "not invocable". `is_function/2` is the question.)
    (ec.core.types/fn? value)
    (ec.core.types/fn? value arity)

    ;; An atom — which INCLUDES nil, true and false: RT's clause is
    ;; `when is_atom(kw)`, and `is_atom(nil)` is true.
    (ec.core.types/atom? value)
    (or (ec.core.compare/equivalent? arity 1) (ec.core.compare/equivalent? arity 2))

    ;; A multi-fn: the tag tuple built by multi-fn/1,2. `fixed` is the
    ;; arity→fn map; `variadic` is `{min, f}` or nil. RT has this clause and the
    ;; port simply did not, so every multi-fn answered false.
    (and (ec.core.types/tuple? value)
         (ec.core.compare/equivalent? 3 (ec.core.collections.tuple/size value))
         (ec.core.compare/equivalent? :"$blfn" (ec.core.collections.tuple/element-at-1 1 value))
         (ec.core.types/map? (ec.core.collections.tuple/element-at-1 2 value)))
    (or (ec.core.collections.map/has-key? arity (ec.core.collections.tuple/element-at-1 2 value))
        (and (let [v (ec.core.collections.tuple/element-at-1 3 value)]
               (and (ec.core.types/tuple? v)
                    (ec.core.compare/equivalent? 2 (ec.core.collections.tuple/size v))))
             (ec.core.compare/>= arity (ec.core.collections.tuple/element-at-1 1 (ec.core.collections.tuple/element-at-1 3 value)))))

    ;; A dynamic remote handle is invocable at ANY arity.
    (and (ec.core.types/tuple? value)
         (ec.core.compare/equivalent? 3 (ec.core.collections.tuple/size value))
         (ec.core.compare/equivalent? :"$remote" (ec.core.collections.tuple/element-at-1 1 value)))
    true

    :else false))

;; ── callback preparation ───────────────────────────────────────────────────
; A fold or a lazy map/filter invokes ONE callable once per element. `step`'s
; generic fallback runs the whole `call-invoke` protocol every time — classify
; the callable, build an argument list, look up a fixed arm, split a variadic
; rest list. `call-prepare-callback` moves that decision OUT of the loop: it
; resolves a NATIVE fun of the fixed arity the call site uses, so the hot path
; is the BEAM's direct call. It is the ONE shared preparation seam; the reduce
; walk (`reduce-callback`) and the map/filter entry points all route through it.
;
; Preparation is EFFECT-FREE and NONTHROWING. It calls nothing, so an invalid
; callable still fails only at its first INVOCATION (never on empty input), and
; a malformed arm keeps its own failure rather than falling through to another.

(defn- call-prepare-generic
  "The fallback `call-prepare-callback` keeps for a callable it cannot turn into
   a native arm: a native `n`-arity wrapper around the ORIGINAL `call-invoke`,
   so the same arguments reach the same protocol and the same failure the
   unprepared path would raise."
  [f n]
  (cond
    (ec.core.compare/equivalent? n 1) (fn [x] (call-invoke f (raw-cons x ())))
    :else (fn [acc x] (call-invoke f (raw-cons acc (raw-cons x ()))))))

(defn- call-prepare-native [original arm n]
 ;; Preparation stays effect-free; the actual invocation owns the restriction.
 ;; Keep fixed native arms direct rather than reclassifying them per element.
 (if (ec.core.compare/equivalent? n 1)
  (fn [x] (source-invocation1! original x) (arm x))
  (fn [acc x] (source-invocation2! original acc x) (arm acc x))))

(defn- call-prepare-callback
  "Normalize a callable for a FIXED arity `n` (1 or 2) into a native `n`-arity
   fun, so a hot call site pays the BEAM's direct call instead of the generic
   `call-invoke` protocol on every element. Resolved ONCE per traversal:

     · a native fun of arity `n`                      → itself, unchanged;
     · a well-formed `$blfn` tuple whose valid fixed arm is at `n`
                                                      → that arm;
     · a `$blfn` whose eligible variadic arm covers `n` (min ≤ n)
                                                      → a native adapter that
                                                        reproduces
                                                        `invoke-multi`'s exact
                                                        call: the first `min`
                                                        arguments then the REST
                                                        as ONE proper list;
     · anything else (keyword/map/set/vector/remote/opaque, a wrong arity, or a
       MALFORMED fixed/variadic descriptor)            → a native wrapper around
                                                        the ORIGINAL
                                                        `call-invoke`.

   A present-but-malformed fixed arm is NOT skipped for a variadic one — the
   wrapper preserves the fixed arm's own failure. The captured value is adapted
   privately: the registry tuple and the callable's identity are never replaced,
   so a later rebinding affects future captures, not this one."
  [f n]
  (cond
    (ec.core.types/fn? f n) (call-prepare-native f f n)

    (and (ec.core.types/tuple? f)
         (ec.core.compare/equivalent? 3 (ec.core.collections.tuple/size f))
         (ec.core.compare/equivalent? :"$blfn" (ec.core.collections.tuple/element-at-1 1 f)))
    (let [fixed (ec.core.collections.tuple/element-at-1 2 f)
          variadic (ec.core.collections.tuple/element-at-1 3 f)]
      (cond
        (ec.core.compare/equivalent? false (ec.core.types/map? fixed))
        (call-prepare-generic f n)

        (ec.core.collections.map/has-key? n fixed)
        (let [arm (maps/get n fixed)]
          (cond
            (ec.core.types/fn? arm n) (call-prepare-native f arm n)
            :else (call-prepare-generic f n)))

        (and (ec.core.types/tuple? variadic)
             (ec.core.compare/equivalent? 2 (ec.core.collections.tuple/size variadic))
             (ec.core.types/integer? (ec.core.collections.tuple/element-at-1 1 variadic))
             (ec.core.compare/>= (ec.core.collections.tuple/element-at-1 1 variadic) 0)
             (ec.core.types/fn? (ec.core.collections.tuple/element-at-1 2 variadic)
                                 (ec.core.numbers/+ (ec.core.collections.tuple/element-at-1 1 variadic) 1))
             (ec.core.compare/>= n (ec.core.collections.tuple/element-at-1 1 variadic)))
        (let [mn (ec.core.collections.tuple/element-at-1 1 variadic)
              vf (ec.core.collections.tuple/element-at-1 2 variadic)]
          (cond
            (ec.core.compare/equivalent? n 1)
            (cond
              (ec.core.compare/equivalent? mn 0) (fn [x] (source-invocation1! f x) (vf (raw-cons x ())))
              :else (fn [x] (source-invocation1! f x) (vf x ())))
            (ec.core.compare/equivalent? mn 0) (fn [acc x] (source-invocation2! f acc x) (vf (raw-cons acc (raw-cons x ()))))
            (ec.core.compare/equivalent? mn 1) (fn [acc x] (source-invocation2! f acc x) (vf acc (raw-cons x ())))
            :else (fn [acc x] (source-invocation2! f acc x) (vf acc x ()))))

        :else (call-prepare-generic f n)))

    :else (call-prepare-generic f n)))

;; apply-to: apply with seq argument
(defn call-apply-to [f args]
  (call-invoke f (seq-to-args args)))

;; apply-variadic: variadic apply
(defn call-apply-variadic [f arg1 rest-list]
  (let [all-args (ec.core.collections.seq/append `(~arg1) rest-list)
        reversed (ec.core.functions/apply :lists :reverse (raw-cons all-args ()))
        seq-arg (ec.core.collections.seq/first reversed)
        leading-rev (ec.core.collections.seq/rest reversed)
        leading (ec.core.functions/apply :lists :reverse (raw-cons leading-rev ()))]
    (call-invoke f (ec.core.collections.seq/append leading (seq-to-args seq-arg)))))

;; remote-fun: create a remote function handle
(defn- to-text
  "Elixir's `\"#{x}\"` for the values an error message names: an atom's name,
   a binary as itself, anything else through `inspect`."
  [x]
  (cond (ec.core.types/atom? x) (ec.data.codec/atom-to-string x)
        (ec.core.types/binary? x) x
        (ec.core.types/integer? x) (ec.data.codec/format-integer x)
        :else (Elixir.Kernel/inspect x)))

(defn- compile-error [msg]
  (ec.core.conditions/error (Elixir.BeamLisp.CompileError/exception `(~(tuple2 :message msg)))))

(defn call-remote-fun
  "RT's `remote_fun/2`: creating a host-module handle is itself interop, so it
   is gated — a capped env cannot even FORGE a handle (`invoke` checks again,
   since handles travel between processes). Both refusals are
   `BeamLisp.CompileError`, as RT's were: the port raised a bare tuple, which a
   `rescue BeamLisp.CompileError` did not catch."
  [module fun]
  (cond
    (ec.core.compare/equivalent? false (BeamLisp.Env/caps_allowed? module (BeamLisp.Env/op_of module fun)))
      (compile-error (ec.data.bytes/from-iolist
                       `("module " ~(Elixir.Kernel/inspect module) " is not granted in this environment")))
    (ec.core.compare/equivalent? false (Code/ensure_loaded? module))
      (compile-error (ec.data.bytes/from-iolist
                       `("unresolved qualified name " ~(to-text module) "/" ~(to-text fun)
                         ": no namespace or alias named " ~(Elixir.Kernel/inspect module)
                         " is in scope, and no such module is loadable. A lowercase prefix means Erlang interop"
                         " — if you meant a beam-lisp namespace, require or alias it first.")))
    :else (tuple3 :"$remote" module fun)))

;; Type predicates
(defn call-seq? [x]
  (cond
    (and (ec.core.types/map? x)
         (ec.core.collections.map/has-key? :"__struct__" x)
         (ec.core.compare/equivalent? (ec.core.collections.map/lookup :"__struct__" x) :"Elixir.BeamLisp.LazySeq"))
    true
    (ec.core.types/list? x) (ec.core.compare/equivalent? false (ec.core.compare/equivalent? () x))
    :else false))

(defn call-list? [x]
  (ec.core.types/list? x))

(defn call-struct?
  "A user/foreign BEAM struct — a bl record OR a foreign struct. FALSE for
   beam-lisp's own collection structs and for its reference types.

   The set is exactly what `kind` already knows: `:record` and `:opaque` (a
   foreign struct), plus `:decimal`, which RT also calls a struct. It is NOT
   \"everything carrying a `__struct__`\" — Vector, Set, SortedMap, SortedSet,
   LazySeq, Reduced and the four reference cells all carry one and are none of
   them a struct a program inspects.

   This used to be an exclusion LIST of module atoms: a second table beside the
   classifier's, and it had already drifted. It excluded Decimal (RT includes
   it, and the oracle caught the disagreement) and said nothing at all about the
   reference cells, which only the classifier knows."
  [x]
  (cond
    (ec.core.compare/equivalent? false (ec.core.types/map? x)) false
    (ec.core.compare/equivalent? false (ec.core.collections.map/has-key? :"__struct__" x)) false
    :else
    (let [kd (kind-kind x)]
      (cond
        (ec.core.compare/equivalent? kd :decimal) true
        (ec.core.compare/equivalent? kd :record) true
        (ec.core.compare/equivalent? kd :opaque) true
        :else false))))

(defn call-map?
  "RT's `map?`: a plain map, a sorted map, or a bl record — in RT a record is a
   user-facing map. NOT the classifier's `map?`, which answers for the plain map
   alone. Two different questions; this file answers RT's."
  [x]
  (let [kd (kind-kind x)]
    (cond
      (ec.core.compare/equivalent? kd :map) true
      (ec.core.compare/equivalent? kd :sorted-map) true
      (ec.core.compare/equivalent? kd :record) true
      :else false)))

(defn call-set?
  "RT's `set?`: a set — hashed or ordered."
  [x]
  (let [kd (kind-kind x)]
    (cond
      (ec.core.compare/equivalent? kd :set) true
      (ec.core.compare/equivalent? kd :sorted-set) true
      :else false)))

(defn call-associative?
  "RT's `associative?`: a value fields can be read from by key or index — a bl
   map, a record, a foreign struct, or a vector. Written as one read of the
   classifier, so the non-associative structs (Set, SortedSet, LazySeq, the
   reference cells) are excluded by not being listed."
  [x]
  (let [kd (kind-kind x)]
    (cond
      (ec.core.compare/equivalent? kd :map) true
      (ec.core.compare/equivalent? kd :sorted-map) true
      (ec.core.compare/equivalent? kd :vector) true
      (ec.core.compare/equivalent? kd :decimal) true
      (ec.core.compare/equivalent? kd :record) true
      (ec.core.compare/equivalent? kd :opaque) true
      :else false)))

(defn call-transientable?
  "RT's `transientable?/1`: a vector, a set, a record and a plain map have a
   transient view; ordered collections, lazy seqs and reference types do not."
  [x]
  (let [kd (kind-kind x)]
    (cond
      (ec.core.compare/equivalent? kd :vector) true
      (ec.core.compare/equivalent? kd :set) true
      (ec.core.compare/equivalent? kd :map) true
      (ec.core.compare/equivalent? kd :record) true
      (ec.core.compare/equivalent? kd :opaque) true
      :else false)))

(defn call-sorted? [x]
  (cond
    (and (ec.core.types/map? x)
         (ec.core.collections.map/has-key? :"__struct__" x))
    (let [mod (ec.core.collections.map/lookup :"__struct__" x)]
      (cond
        (ec.core.compare/equivalent? mod :"Elixir.BeamLisp.Sorted.SortedMap") true
        (ec.core.compare/equivalent? mod :"Elixir.BeamLisp.Sorted.SortedSet") true
        :else false))
    :else false))

(defn call-identical? [a b]
  (ec.core.compare/= a b))

(defn call-not-
  "Clojure `not`: true for exactly nil and false."
  [x]
  (or (ec.core.compare/equivalent? x false) (ec.core.compare/equivalent? x nil)))

(defn call-boolean [x]
  (and (ec.core.compare/equivalent? false (ec.core.compare/equivalent? x nil))
       (ec.core.compare/equivalent? false (ec.core.compare/equivalent? x false))))


;; ════ rt.seq ═══════════════════════════════════════════════════════════════════
; rt/seq.bl — the sequence protocol, dispatched on one classifier.
;
; Every function here asks `rt.kind/kind` what it is holding, once, and then
; answers. The Elixir runtime answers the same questions in the clause heads of
; `seq`, `first`, `rest`, `next`, `count`, `nth`, `empty?` — seven independent
; multi-clause functions that must each be edited when a type is added, and
; whose comments carry the ordering rule ("both of these are structs, and a
; struct is a map — they MUST precede the is_bl_map clause or count returns the
; number of struct fields"). One classifier makes that ordering a property of
; the code rather than a property of the reviewer.
;
; CONSTRUCTION is `rt.raw` — the BIF-level constructors: raw `cons/2`, `empty-list/0`,
; `tuple2/2`, `tuple3/3`. The
; first prototype rebuilt lists from `make_tuple`/`setelement`/`tuple_to_list`
; plus `lists:append/1` (a one-element `append` copies only its first sublist,
; so it happened to be an O(1) cons). Direct constructors state the intent and
; remove the dance; the compiler already knows how to emit a Core cons cell.
;
; TWO REPAIRS over the first prototype (NATIVE-PLAN §5):
;
;   * LIST EMPTINESS IS O(1). The prototype tested `(= 0 (length x))`, which
;     walks the whole spine just to learn whether a head exists, making `first`
;     and `seq` linear in the list. Empty is now a term compare against the
;     empty list (`erlang/==`), which the BEAM answers from the type tag:
;     a cons is never `[]`, so the answer is constant time.
;
;   * LAZY `nth` IS BOUNDED. The prototype realized the WHOLE lazy sequence
;     through `k-to-list` to take one element — unbounded work for a bounded
;     question, and an infinite loop on an infinite seq. It now forces exactly
;     the required prefix (i+1 cells, or until the seq ends) and returns nil
;     for a negative index without forcing anything.



;; ── construction ───────────────────────────────────────────────────────────
; The empty list is written `()` — a READER LITERAL, which the compiler emits
; as an `:enil` node with no variable resolution at all.
;
; It used to be a namespace `def` (`(def ^:private EMPTY …)`). A `def` VALUE is
; not a linked name — it has no arity, so the link table holds no row for it —
; so each reference compiled to a `:global` node and cost TWO `BeamLisp.Env`
; lookups. Measured on the comparison path, that difference alone was 405 -> 42
; ns per element.

(defn- seq-one [x] `(~x))
(defn- seq-two [a b] `(~a ~b))

(defn- empty-list?
  "O(1): a list is empty exactly when it IS the empty list. `=:=` against the
   `()` literal is one tag test on both backends; nothing that is not a list
   is `()`. Hot callers write the test inline instead of calling this."
  [xs]
  (ec.core.compare/= xs ()))

(defn k-empty-list [] ())

(declare k-to-list)

(defn k-cons
  "RT's `cons/2`: onto nil, a list, a vector (its elements) or a lazy seq.
   Anything else has no clause — a set, a map, a string was a
   FunctionClauseError in RT, and still is."
  [x xs]
  (cond
    (ec.core.types/list? xs) (ec.core.collections.seq/append `(~x) xs)
    (ec.core.compare/equivalent? xs nil) `(~x)
    (struct-of? xs :"Elixir.BeamLisp.Vector") (raw-cons x (BeamLisp.Vector/to_list xs))
    (struct-of? xs :"Elixir.BeamLisp.LazySeq") (raw-cons x xs)
    :else (ec.core.conditions/error (Elixir.FunctionClauseError/exception
                          `(~(tuple2 :module :"Elixir.BeamLisp.Ns.Rt") ~(tuple2 :function :cons) ~(tuple2 :arity 2))))))

(defn seq-entry
  "A 2-element vector — the shape a map's seq yields (Clojure's MapEntry)."
  [kk v]
  (BeamLisp.Vector/new (raw-cons kk (raw-cons v ()))))

(defn- rev [xs] (ec.core.functions/apply :lists :reverse (seq-one xs)))

;; ── entries for the map-shaped kinds ───────────────────────────────────────

(defn pairs->entries
  "A list of {k, v} tuples into a list of entry vectors."
  [pairs]
  (loop [acc () ps pairs]
    (cond
      (empty-list? ps) (rev acc)
      :else (let [pr (ec.core.collections.seq/first ps)]
              (recur (k-cons (seq-entry (ec.core.collections.tuple/element-at-1 1 pr) (ec.core.collections.tuple/element-at-1 2 pr)) acc)
                     (ec.core.collections.seq/rest ps))))))

(declare map-pairs map-size)

(defn- map-entries [m] (pairs->entries (map-pairs m)))
(defn- sorted-entries [m] (pairs->entries (BeamLisp.Sorted/map_to_list m)))

(defn- record-entries [r]
  ; Records retain assoc'd extension fields; only the implementation tag is hidden.
  (map-entries (ec.core.functions/apply :maps :remove (seq-two :__struct__ r))))

(defn- tuple-entries [t] (pairs->entries (ec.core.collections.tuple/to-list t)))

;; ── the sequence protocol ──────────────────────────────────────────────────

(defn k-seq
  "The seq of `x`: itself when non-empty, nil when empty. A string seqs to
   single-character strings, a tuple to its elements, a map to its entries."
  [x]
  (let [kd (kind-kind x)]
    (cond
      (ec.core.compare/equivalent? kd :nil) nil
      (ec.core.compare/equivalent? kd :list) (cond (empty-list? x) nil :else x)
      (ec.core.compare/equivalent? kd :text) (k-seq (String/graphemes x))
      (ec.core.compare/equivalent? kd :vector) (cond (ec.core.compare/equivalent? 0 (BeamLisp.Vector/count x)) nil :else x)
      (ec.core.compare/equivalent? kd :lazy) (cond (ec.core.compare/equivalent? nil (BeamLisp.LazySeq/cell x)) nil :else x)
      (ec.core.compare/equivalent? kd :set) (k-seq (BeamLisp.Set/to_list x))
      (ec.core.compare/equivalent? kd :sorted-set) (k-seq (BeamLisp.Sorted/set_to_list x))
      (ec.core.compare/equivalent? kd :sorted-map) (k-seq (sorted-entries x))
      (ec.core.compare/equivalent? kd :map) (k-seq (map-entries x))
      (ec.core.compare/equivalent? kd :record) (k-seq (record-entries x))
      (ec.core.compare/equivalent? kd :tuple) (k-seq (ec.core.collections.tuple/to-list x))
      (ec.core.compare/equivalent? kd :opaque) (k-seq (map-entries (maps/remove :__struct__ x)))
      :else (no-clause "seq" 1 x))))

(defn k-first [x]
  ; A LIST IS CHECKED FIRST, without classifying. `is_list` is one tag test on
  ; the BEAM and lists are the common sequential value in bl code, so this skips
  ; a call into the classifier on the hot path. Everything else still goes
  ; through the one classifier, which is what keeps a struct from being read as
  ; a map.
  (cond
    (ec.core.types/list? x) (cond (ec.core.compare/= x ()) nil :else (ec.core.collections.seq/first x))
    (ec.core.compare/equivalent? x nil) nil
    ; `(struct-of? x Vector)`, written with the literal module: one identity test.
    (and (ec.core.types/map? x) (ec.core.compare/= (maps/get :__struct__ x nil) :"Elixir.BeamLisp.Vector"))
    (BeamLisp.Vector/first x)
    :else
    (let [kd (kind-kind x)]
      (cond
        (ec.core.compare/equivalent? kd :nil) nil
        (ec.core.compare/equivalent? kd :list) nil
        ; the first grapheme, without splitting the whole string
        (ec.core.compare/equivalent? kd :text) (let [g (String/next_grapheme x)]
                               (cond (ec.core.compare/equivalent? g nil) nil :else (ec.core.collections.tuple/element-at-1 1 g)))
        (ec.core.compare/equivalent? kd :vector) (cond (ec.core.compare/equivalent? 0 (BeamLisp.Vector/count x)) nil
                                     :else (BeamLisp.Vector/nth x 0))
        (ec.core.compare/equivalent? kd :lazy) (let [c (BeamLisp.LazySeq/cell x)]
                               (cond (ec.core.compare/equivalent? nil c) nil :else (ec.core.collections.seq/first c)))
        (ec.core.compare/equivalent? kd :set) (k-first (BeamLisp.Set/to_list x))
        (ec.core.compare/equivalent? kd :sorted-set) (k-first (BeamLisp.Sorted/set_to_list x))
        (ec.core.compare/equivalent? kd :sorted-map) (k-first (sorted-entries x))
        (ec.core.compare/equivalent? kd :map) (k-first (map-entries x))
        (ec.core.compare/equivalent? kd :record) (k-first (record-entries x))
        (ec.core.compare/equivalent? kd :tuple) (cond (ec.core.compare/equivalent? 0 (ec.core.collections.tuple/size x)) nil
                                    :else (ec.core.collections.tuple/element-at-1 1 x))
        (ec.core.compare/equivalent? kd :ref-cell) (no-clause "first" 1 x)
        :else nil))))

(defn k-rest
  "The tail as a sequence; empty (never nil) for a non-collection."
  [x]
  (cond
    (ec.core.types/list? x) (cond (ec.core.compare/= x ()) () :else (ec.core.collections.seq/rest x))
    (ec.core.compare/equivalent? x nil) ()
    :else (k-rest-classified x)))

(defn- k-rest-classified [x]
  (let [kd (kind-kind x)]
    (cond
      (ec.core.compare/equivalent? kd :nil) ()
      (ec.core.compare/equivalent? kd :list) (cond (empty-list? x) ()
                                 :else (ec.core.collections.seq/rest x))
      (ec.core.compare/equivalent? kd :text) (let [s (k-seq x)]
                             (cond (ec.core.compare/equivalent? nil s) () :else (ec.core.collections.seq/rest s)))
      (ec.core.compare/equivalent? kd :vector) (k-rest (BeamLisp.Vector/to_list x))
      (ec.core.compare/equivalent? kd :lazy) (let [c (BeamLisp.LazySeq/cell x)]
                             (cond (ec.core.compare/equivalent? nil c) () :else (ec.core.collections.seq/rest c)))
      (ec.core.compare/equivalent? kd :set) (k-rest (BeamLisp.Set/to_list x))
      (ec.core.compare/equivalent? kd :sorted-set) (k-rest (BeamLisp.Sorted/set_to_list x))
      (ec.core.compare/equivalent? kd :sorted-map) (k-rest (sorted-entries x))
      (ec.core.compare/equivalent? kd :map) (k-rest (map-entries x))
      (ec.core.compare/equivalent? kd :record) (k-rest (record-entries x))
      (ec.core.compare/equivalent? kd :tuple) (let [s (ec.core.collections.tuple/to-list x)]
                              (cond (empty-list? s) () :else (ec.core.collections.seq/rest s)))
      (ec.core.compare/equivalent? kd :ref-cell) (no-clause "rest" 1 x)
      :else ())))

(defn k-next
  "`(seq (rest x))`: nil when nothing remains.

   A LIST and a VECTOR are answered without the classify-twice walk. The rest
   of either is a list, whose seq is itself or nil. `(seq v)` of a vector is
   the vector, so a `(loop [s (seq v)] … (next s))` walk asks this for EVERY
   step after the first."
  [x]
  (cond
    (ec.core.types/list? x) (cond (empty-list? x) nil
                             :else (let [t (ec.core.collections.seq/rest x)]
                                     (cond (ec.core.types/list? t) (cond (empty-list? t) nil :else t)
                                           :else (k-seq t))))
    (struct-of? x :"Elixir.BeamLisp.Vector")
      (let [t (k-rest (BeamLisp.Vector/to_list x))]
        (cond (empty-list? t) nil :else t))
    :else (k-seq (k-rest x))))

(declare k-count)

; The fold toolkit lives with `k-reduce` at the bottom of the file — it needs
; `step`, which is defined there — but `k-count`/`k-to-list` and the lazy
; producers above need it first, so the names are reserved here.
(declare lazy-fold-claim lazy-fold-claimed lazy-fold-source lazy-reduce-source)
(declare reduce-reduced? reduce-reduced unwrap k-fold k-reduce)

(defn- count-list [xs]
  (loop [ys xs n 0]
    (cond
      (ec.core.compare/equivalent? ys ()) n
      (ec.core.types/list? ys) (recur (ec.core.collections.seq/rest ys) (ec.core.numbers/+ n 1))
      :else (ec.core.numbers/+ n (k-count ys)))))

(defn k-count [x]
  (cond
    (struct-of? x :"Elixir.BeamLisp.Vector") (BeamLisp.Vector/count x)
    (ec.core.types/list? x) (count-list x)
    :else (k-count-classified x)))

(defn- lazy-count
  "Count a lazy seq. A node whose pending fold recipe this process CLAIMS is
   counted straight from its source (no memo cell per element, no capture
   copied) and realised as it goes (`lazy-fold-claimed`); anything else —
   already realised, claimed by another consumer, or recipe-less — walks the
   shared memo cells, which reads the fulfilled answer instead of recomputing
   it."
  [x]
  (let [claim (lazy-fold-claim x)]
    (cond
      (ec.core.compare/equivalent? claim nil) (BeamLisp.LazySeq/count x)
      :else (ec.core.collections.seq/count
              (ec.core.collections.tuple/element-at-1 2 (lazy-fold-claimed x claim (fn [a _] a) nil))))))

(defn- k-count-classified [x]
  (let [kd (kind-kind x)]
    (cond
      (ec.core.compare/equivalent? kd :nil) 0
      (ec.core.compare/equivalent? kd :list) (count-list x)
      (ec.core.compare/equivalent? kd :text) (String/length x)
      (ec.core.compare/equivalent? kd :vector) (BeamLisp.Vector/count x)
      (ec.core.compare/equivalent? kd :lazy) (lazy-count x)
      (ec.core.compare/equivalent? kd :set) (BeamLisp.Set/count x)
      (ec.core.compare/equivalent? kd :sorted-set) (BeamLisp.Sorted/set_count x)
      (ec.core.compare/equivalent? kd :sorted-map) (BeamLisp.Sorted/map_count x)
      (ec.core.compare/equivalent? kd :map) (map-size x)
      (ec.core.compare/equivalent? kd :record) (ec.core.numbers/- (ec.core.collections.map/size x) 1)
      (ec.core.compare/equivalent? kd :tuple) (ec.core.collections.tuple/size x)
      (ec.core.compare/equivalent? kd :opaque) (ec.core.numbers/- (ec.core.collections.map/size x) 1)
      :else (no-clause "count" 1 x))))

(declare k-nth)

(defn- nth-list
  "Iterative `nth` over a cons chain — no recursion depth, no length call.
   A negative or exhausted index answers nil."
  [xs i]
  (loop [ys xs k i]
    (cond
      (ec.core.compare/equivalent? false (ec.core.types/list? ys)) (k-nth ys k)
      (ec.core.compare/equivalent? ys ()) nil
      (ec.core.compare/equivalent? k 0) (ec.core.collections.seq/first ys)
      :else (recur (ec.core.collections.seq/rest ys) (ec.core.numbers/- k 1)))))

(defn- nth-lazy
  "Force exactly the prefix `nth` needs and no more: at most i+1 cells, then
   stop. A lazy seq that never ends still answers index i (unlike the first
   prototype, which realized the whole seq through `k-to-list`)."
  [l i]
  (loop [cell (BeamLisp.LazySeq/cell l) k i]
    (cond
      (ec.core.compare/equivalent? cell nil) nil
      (ec.core.compare/equivalent? k 0) (ec.core.collections.seq/first cell)
      :else (recur (BeamLisp.LazySeq/cell (ec.core.collections.seq/rest cell)) (ec.core.numbers/- k 1)))))

(defn- in-range?
  "Whether index `i` addresses an element of `x`.

   This is the question `nth/3` exists to answer. `nth` returns nil both for an
   absent element and for a present-but-nil one, so a caller wanting a DEFAULT
   cannot tell the two apart without asking the bounds — and asking the bounds
   at every call site is what the explicit default saves the caller from having
   to remember."
  [x i]
  (cond
    (ec.core.compare/equivalent? x nil) false
    (if (ec.core.types/integer? i) false true) false
    (ec.core.compare/< i 0) false
    (ec.core.types/list? x) (ec.core.compare/< i (ec.core.collections.seq/count x))
    (ec.core.types/binary? x) (ec.core.compare/< i (ec.str/byte-size x))
    :else
    (let [kd (kind-kind x)]
      (cond
        (ec.core.compare/equivalent? kd :vector) (ec.core.compare/< i (k-count x))
        (ec.core.compare/equivalent? kd :lazy) (ec.core.compare/< i (k-count x))
        :else false))))

(defn- lists-at
  "`Enum.at/2` on a list, which RT's `nth` is: a negative index counts from the
   end, out of range is nil."
  [xs i]
  (cond
    (ec.core.compare/equivalent? false (ec.core.types/integer? i)) (ec.core.conditions/error (Elixir.FunctionClauseError/exception
                                                            `(~(tuple2 :module :"Elixir.Enum") ~(tuple2 :function :at) ~(tuple2 :arity 2))))
    (ec.core.compare/>= i 0) (nth-list xs i)
    :else (let [n (ec.core.numbers/+ (count-list xs) i)]
            (cond (ec.core.compare/< n 0) nil :else (nth-list xs n)))))

(defn- nth-refuse
  "RT's `nth/2` has clauses for nil, lists, vectors, data tuples and lazy seqs
   only; everything else — a string, a map, a set, a fn — raised."
  [x]
  (ec.core.conditions/error (Elixir.FunctionClauseError/exception
                  `(~(tuple2 :module :"Elixir.BeamLisp.Ns.Rt") ~(tuple2 :function :nth) ~(tuple2 :arity 2)))))

(defn k-nth
  ; FAST PATHS FIRST. A list or a vector with a non-negative integer index is
  ; the common access; it is answered here by exactly what the clauses below
  ; reach for it (`lists-at` → `nth-list`, `struct-of?` → `Vector/nth`), with
  ; inline type tests and no classifier. Every other input takes those clauses.
  ([x i]
   (cond
    (ec.core.types/list? x) (cond (and (ec.core.types/integer? i) (ec.core.compare/>= i 0)) (nth-list x i)
                             :else (lists-at x i))
    (and (ec.core.types/integer? i) (ec.core.compare/>= i 0) (ec.core.types/map? x)
         (ec.core.compare/= (maps/get :__struct__ x nil) :"Elixir.BeamLisp.Vector"))
    (BeamLisp.Vector/nth x i)
    (ec.core.compare/equivalent? false (ec.core.types/integer? i)) (cond (ec.core.compare/equivalent? x nil) nil
                                                  (struct-of? x :"Elixir.BeamLisp.Vector") (BeamLisp.Vector/nth x i)
                                                  (ec.core.compare/equivalent? (kind-kind x) :tuple) nil
                                                  (ec.core.compare/equivalent? (kind-kind x) :lazy) nil
                                                  :else (nth-refuse x))
    (ec.core.compare/< i 0) (cond (ec.core.compare/equivalent? x nil) nil
                         (struct-of? x :"Elixir.BeamLisp.Vector") nil
                         (ec.core.compare/equivalent? (kind-kind x) :tuple) nil
                         (ec.core.compare/equivalent? (kind-kind x) :lazy) nil
                         :else (nth-refuse x))
    (struct-of? x :"Elixir.BeamLisp.Vector") (BeamLisp.Vector/nth x i)
    :else
    (let [kd (kind-kind x)]
      (cond
        (ec.core.compare/equivalent? kd :nil) nil
        (ec.core.compare/equivalent? kd :list) (nth-list x i)
        (ec.core.compare/equivalent? kd :vector) (BeamLisp.Vector/nth x i)
        (ec.core.compare/equivalent? kd :lazy) (nth-lazy x i)
        (ec.core.compare/equivalent? kd :tuple) (cond (ec.core.compare/< i (ec.core.collections.tuple/size x)) (ec.core.collections.tuple/element-at-1 (ec.core.numbers/+ i 1) x)
                                    :else nil)
        :else (nth-refuse x)))))

  ([x i default]
   (let [v (cond
             (and (ec.core.types/integer? i) (ec.core.compare/>= i 0))
             (cond (ec.core.types/list? x) (nth-list x i)
                   (and (ec.core.types/map? x) (ec.core.compare/= (maps/get :__struct__ x nil) :"Elixir.BeamLisp.Vector")) (BeamLisp.Vector/nth x i)
                   :else (k-nth x i))
             :else (k-nth x i))]
     (cond
       (ec.core.compare/equivalent? v nil) (cond (in-range? x i) nil :else default)
       :else v))))

(defn k-empty? [x]
  (cond
    (ec.core.types/list? x) (ec.core.compare/= x ())
    (ec.core.compare/equivalent? x nil) true
    (and (ec.core.types/map? x) (ec.core.compare/= (maps/get :__struct__ x nil) :"Elixir.BeamLisp.Vector"))
    (ec.core.compare/equivalent? 0 (BeamLisp.Vector/count x))
    :else (k-empty-classified x)))

(defn- k-empty-classified [x]
  (let [kd (kind-kind x)]
    (cond
      (ec.core.compare/equivalent? kd :nil) true
      (ec.core.compare/equivalent? kd :list) (empty-list? x)
      (ec.core.compare/equivalent? kd :lazy) (ec.core.compare/equivalent? nil (BeamLisp.LazySeq/cell x))
      :else (ec.core.compare/equivalent? 0 (k-count x)))))

(defn- to-list-memo
  "The memo walk behind `k-to-list`: force one cell at a time and share every
   answer. This is what `doall` is defined to do — it REALISES the memo."
  [x]
  (let [s (k-seq x)]
    (loop [acc () ys s]
      (cond
        (ec.core.compare/equivalent? ys nil) (rev acc)
        :else (recur (k-cons (k-first ys) acc) (k-next ys))))))

(defn k-to-list
  "Realize a sequence as a proper list. The one place a lazy seq is forced.
   A lazy node whose pending fold recipe this process CLAIMS is realized through
   the recipe: the same list, built and published without a memo cell per
   element. Anything else walks the shared cells, so an already-realised seq —
   or one another consumer already claimed — is not recomputed."
  [x]
  (let [claim (lazy-fold-claim x)]
    (cond
      ; a vector is already realised: its element list, without a cell walk
      (struct-of? x :"Elixir.BeamLisp.Vector") (BeamLisp.Vector/to_list x)
      (ec.core.compare/equivalent? claim nil) (to-list-memo x)
      :else (ec.core.collections.tuple/element-at-1 2 (lazy-fold-claimed x claim (fn [a _] a) nil)))))

; `doall` is defined to REALISE: it publishes every cell so a second consumer
; reads the shared answers. It therefore walks the memo, never a fold recipe —
; the recipe is for consumers that walk the seq once and discard it.
(defn k-doall [x] (to-list-memo x))

(defn k-take
  "The first `n` elements as a list. For `n <= 0` it returns the empty list
   WITHOUT touching the collection — no `k-seq`, so a lazy seq is not forced
   even once. For `n > 0` it forces exactly the cells it yields and does not
   ask for the next cell after the nth, so a lazy seq pays for n cells, not
   n+1."
  [n x]
  (cond
    (ec.core.compare/<= n 0) (k-empty-list)
    :else
    (loop [acc () i n ys (k-seq x)]
      (cond
        (ec.core.compare/equivalent? ys nil) (rev acc)
        :else (let [acc2 (k-cons (k-first ys) acc)
                    i2 (ec.core.numbers/- i 1)]
                (cond
                  (ec.core.compare/equivalent? i2 0) (rev acc2)
                  :else (recur acc2 i2 (k-next ys))))))))

(defn k-drop
  "RT's `drop_from/2`. `n <= 0` hands back the collection itself as a sequence
   (nil → `()`, a vector → its list, a list or lazy seq untouched — no
   forcing); `n > 0` steps through `LazySeq.cell`, which is what makes a
   string drop by grapheme and a set or map by member."
  [n x]
  (cond
    (ec.core.compare/<= n 0)
      (cond (ec.core.compare/equivalent? x nil) ()
            (struct-of? x :"Elixir.BeamLisp.Vector") (BeamLisp.Vector/to_list x)
            :else x)
    :else
      (loop [i n ys x]
        (let [c (BeamLisp.LazySeq/cell ys)]
          (cond
            (ec.core.compare/equivalent? c nil) ()
            (ec.core.compare/equivalent? i 0) c
            :else (recur (ec.core.numbers/- i 1) (ec.core.collections.seq/rest c)))))))

(defn k-splice
  "RT's `splice/2` for `~@`: a vector or list spreads, nil is empty, and
   anything else goes through `Enum.to_list` — so a spliced map yields its raw
   `{k, v}` entries, as the macros that splice maps have always seen."
  [spliced tail]
  (ec.core.collections.seq/append
    (cond
      (ec.core.compare/equivalent? spliced nil) ()
      (ec.core.types/list? spliced) spliced
      (struct-of? spliced :"Elixir.BeamLisp.Vector") (BeamLisp.Vector/to_list spliced)
      :else (Enum/to_list spliced))
    tail))

(defn k-list-star
  "RT's `list_star/2` — the VARIADIC clause of `list*`, so `rest` is the rest
   of the call's arguments and its LAST element is the seq that is spread:
   `(list* a b [c d])` is `(list-star a (b [c d]))` → `(a b c d)`. The port first
   read `rest` as the seq itself and so never spread anything: `(list* 'f
   more)` built `(f (x y))` instead of `(f x y)`, and core's recursive
   `assert-macro-args` expanded to a call of its own arguments."
  [x rest]
  (if (ec.core.compare/equivalent? rest ())
    (k-seq x)
    (let [rev (lists/reverse (ec.core.collections.seq/append `(~x) rest))]
      (ec.core.collections.seq/append (lists/reverse (ec.core.collections.seq/rest rev)) (seq-to-args (ec.core.collections.seq/first rev))))))


;; ════ rt.hash ══════════════════════════════════════════════════════════════════
; rt/hash.bl — the value a hash boundary sees: the CANONICAL KEY.
;
; THE LAW (Q3, research/native-seed/speed/keys/DECISION.md): two keys are the
; same key of a map, set or sorted collection exactly when `(= k1 k2)`. The
; stores themselves (BEAM maps, `MapSet`, `gb_trees`) compare raw terms, so
; every key is replaced, at every key boundary, by ONE canonical representative
; of its `=` class. Equal keys are then the identical term, so they also hash
; equal; nothing about the store or the value layout changes.
;
; THE REPRESENTATIVE.
;   * metadata is invisible to `=`, so it is stripped, recursively;
;   * an integral number (int, float or decimal) is the INTEGER: 1.0 -> 1,
;     -0.0 -> 0, 1.00M -> 1;
;   * a non-integral decimal whose value a binary64 float holds exactly is that
;     FLOAT (1.50M -> 1.5); any other decimal drops trailing zeros (0.10M ->
;     0.1M) and is never rounded to a float (0.1M stays 0.1M: (= 0.1M 0.1) is
;     false);
;   * a non-integral float is itself;
;   * collections, tuples and records are rebuilt from canonical elements.
;
; THE COMMON CASE MUST NOT ALLOCATE OR WALK. An integer, keyword or string is
; answered by its type test before anything else (1, 2 and 3 guards), and a
; composite that needs nothing is returned AS ITSELF, not rebuilt: the walk
; only proves that, descending no further than the first value to change.

;; ── representation predicates ──────────────────────────────────────────────
; Literal module atoms, like the classifier: comparing against a literal is
; free, and naming a table costs two Env lookups per call — on the hottest path
; there is.

(defn- hash-struct-mod [x]
  (cond (ec.core.types/map? x) (maps/get :"__struct__" x nil)
        :else nil))

(defn- dense-items?
  "A vector's `:items` is a dense tuple, OR a 5-tuple tagged `:bl_vec` for the
   trie form."
  [t]
  (and (ec.core.types/tuple? t)
       (ec.core.compare/equivalent? false (and (ec.core.compare/equivalent? 5 (ec.core.collections.tuple/size t))
                             (ec.core.compare/equivalent? :bl_vec (ec.core.collections.tuple/element-at-1 1 t))))))

(defn- meta-wrapper? [x]
  (and (ec.core.types/tuple? x) (ec.core.compare/equivalent? 3 (ec.core.collections.tuple/size x))
       (ec.core.compare/equivalent? :meta (ec.core.collections.tuple/element-at-1 1 x))))

(declare key-dirty?)

(declare hash-hash-key)

(declare pow10)

;; ── canonical numbers ──────────────────────────────────────────────────────
; Each `*-canon` answers nil when its argument is ALREADY canonical, and the
; replacement otherwise, so one computation serves both the walk ("does
; anything change?") and the rebuild. nil is never a canonical number.

(defn- float-canon
  "An integral float's equal integer (0.0 and -0.0 are 0), else nil. `trunc`
   is exact and Erlang compares an integer with a float exactly, so this holds
   for every finite float, 1.0e300 included."
  [f]
  (let [t (ec.core.numbers/truncate f)]
    (cond (ec.core.compare/equivalent? t f) t :else nil)))

(defn- decimal-float
  "The binary64 float equal to `n / 2^s` (n odd, s >= 1), or nil when there is
   none: an odd numerator needs every significand bit, so it must be below
   2^53, and the last bit must be at or above 2^-1074. Both divisions are then
   exact IEEE divisions of exact operands; 2^s is split above 2^1000 so its
   float stays finite."
  [n s]
  (cond
    (ec.core.compare/>= (ec.core.numbers/abs n) 9007199254740992) nil
    (ec.core.compare/> s 1074) nil
    (ec.core.compare/<= s 1000) (ec.core.numbers// n (ec.core.numbers/shift-left 1 s))
    :else (ec.core.numbers// (ec.core.numbers// n (ec.core.numbers/shift-left 1 537)) (ec.core.numbers/shift-left 1 (ec.core.numbers/- s 537)))))

(defn- decimal-fraction
  "`d` reduced to `u/10^s` (u not divisible by 10, s >= 1): the float with
   that exact value when one exists, else the decimal without its trailing
   zeros — nil when that is `d` itself."
  [d u s reduced?]
  ; u/10^s is dyadic iff 5^s divides u; then it is (u/5^s)/2^s with an ODD
  ; numerator (an even one would make u divisible by 10).
  (let [p5 (ec.core.numbers/quot (pow10 s) (ec.core.numbers/shift-left 1 s))
        f (cond (ec.core.compare/equivalent? 0 (ec.core.numbers/rem u p5)) (decimal-float (ec.core.numbers/quot u p5) s)
                :else nil)]
    (cond
      (ec.core.compare/not= nil f) f
      reduced? nil
      :else (BeamLisp.Decimal/of u s))))

(defn- decimal-canon [d]
  (let [u (BeamLisp.Decimal/unscaled d)
        s (BeamLisp.Decimal/scale d)]
    (cond
      (ec.core.compare/<= s 0) (ec.core.numbers/* u (pow10 (ec.core.numbers/- 0 s)))
      (ec.core.compare/equivalent? u 0) 0
      :else
      (loop [uu u ss s]
        (cond
          (ec.core.compare/equivalent? ss 0) uu
          (ec.core.compare/equivalent? 0 (ec.core.numbers/rem uu 10)) (recur (ec.core.numbers/quot uu 10) (ec.core.numbers/- ss 1))
          :else (decimal-fraction d uu ss (ec.core.compare/equivalent? ss s)))))))

;; ── the walk: does anything inside change? ─────────────────────────────────

(defn- key-dirty-list? [xs]
  (loop [ys xs]
    (cond
      (ec.core.compare/equivalent? ys ()) false
      (ec.core.types/list? ys) (cond (key-dirty? (ec.core.collections.seq/first ys)) true
                                :else (recur (ec.core.collections.seq/rest ys)))
      :else false)))

(defn- key-dirty-tuple?
  "Whether any element of tuple `t`, from 1-based position `from`, changes."
  [t from]
  (loop [i from]
    (cond
      (ec.core.compare/> i (ec.core.collections.tuple/size t)) false
      (key-dirty? (ec.core.collections.tuple/element-at-1 i t)) true
      :else (recur (ec.core.numbers/+ i 1)))))

(defn- key-dirty-map? [m]
  ; a map that stores representatives (see "stored representatives") holds
  ; a non-canonical key by definition
  (cond
    (ec.core.collections.map/has-key? :"$bl/key-reps" m) true
    :else
  (loop [iter (maps/iterator m)]
    (let [nx (maps/next iter)]
      (cond
        (ec.core.compare/equivalent? nx :none) false
        (key-dirty? (ec.core.collections.tuple/element-at-1 1 nx)) true
        (key-dirty? (ec.core.collections.tuple/element-at-1 2 nx)) true
        :else (recur (ec.core.collections.tuple/element-at-1 3 nx)))))))

(defn- vector-dirty? [x]
  (cond
    (ec.core.compare/not= nil (maps/get :meta x nil)) true
    ; no `:items` field: the JS target's vector (PLAN-163 C2)
    (ec.core.compare/equivalent? false (ec.core.collections.map/has-key? :items x)) (key-dirty-list? (BeamLisp.Vector/to_list x))
    :else (let [items (ec.core.collections.map/lookup :items x)]
            (cond (dense-items? items) (key-dirty-tuple? items 1)
                  :else (key-dirty-list? (BeamLisp.Vector/to_list x))))))

(defn- key-dirty?
  "Whether `x`'s canonical key differs from `x`. Integers, keywords and strings
   answer on their own type test, first."
  [x]
  (cond
    (ec.core.types/integer? x) false
    (ec.core.types/atom? x) false
    (ec.core.types/binary? x) false
    (ec.core.types/float? x) (ec.core.compare/not= nil (float-canon x))
    (ec.core.types/tuple? x) (cond (meta-wrapper? x) true :else (key-dirty-tuple? x 1))
    (ec.core.types/map? x)
    (let [mod (hash-struct-mod x)]
      (cond
        (ec.core.compare/equivalent? mod nil) (key-dirty-map? x)
        (ec.core.compare/equivalent? mod :"Elixir.BeamLisp.Vector") (vector-dirty? x)
        (ec.core.compare/equivalent? mod :"Elixir.BeamLisp.Set") (key-dirty-list? (BeamLisp.Set/to_list x))
        (ec.core.compare/equivalent? mod :"Elixir.BeamLisp.Decimal") (ec.core.compare/not= nil (decimal-canon x))
        ; a record's field VALUES are data (`=` compares them); any other
        ; struct is opaque and keys as itself
        (BeamLisp.Record/record_module? mod) (key-dirty-map? x)
        :else false))
    (ec.core.types/list? x) (key-dirty-list? x)
    :else false))

;; ── the hash key ───────────────────────────────────────────────────────────

(defn- canon-list [xs] (k-to-list (map (fn [e] (hash-hash-key e)) xs)))

(defn- normalize-map
  "Every key and value canonical. Also right for a record: its field names and
   `__struct__` tag are atoms, which are their own keys."
  [m]
  (maps/from_list (k-to-list
                    (map (fn [pair] (tuple2 (hash-hash-key (ec.core.collections.tuple/element-at-1 1 pair))
                                            (hash-hash-key (ec.core.collections.tuple/element-at-1 2 pair))))
                         (maps/to_list (maps/remove :"$bl/key-reps" m))))))

(defn- canon-vector [x]
  (cond
    (ec.core.compare/equivalent? false (vector-dirty? x)) x
    (ec.core.compare/equivalent? false (ec.core.collections.map/has-key? :items x))
      (BeamLisp.Vector/new (canon-list (BeamLisp.Vector/to_list x)))
    :else
    (let [items (ec.core.collections.map/lookup :items x)
          bare (cond (ec.core.compare/equivalent? nil (ec.core.collections.map/lookup :meta x)) x
                     :else (maps/put :meta nil x))]
      (cond
        (dense-items? items)
          (cond (key-dirty-tuple? items 1)
                  (maps/put :items (ec.core.collections.tuple/from-list (canon-list (ec.core.collections.tuple/to-list items))) bare)
                :else bare)
        (key-dirty-list? (BeamLisp.Vector/to_list x))
          (BeamLisp.Vector/new (canon-list (BeamLisp.Vector/to_list x)))
        :else bare))))

(defn hash-hash-key
  "The canonical key of `x`: equal under `=` iff the identical term, and the
   SAME term returned whenever nothing had to change (see the section header)."
  [x]
  (cond
    (ec.core.types/integer? x) x
    (ec.core.types/atom? x) x
    (ec.core.types/binary? x) x
    (ec.core.types/float? x) (let [c (float-canon x)] (cond (ec.core.compare/equivalent? nil c) x :else c))
    (ec.core.types/tuple? x)
    (cond (meta-wrapper? x) (hash-hash-key (ec.core.collections.tuple/element-at-1 2 x))
          (key-dirty-tuple? x 1) (ec.core.collections.tuple/from-list (canon-list (ec.core.collections.tuple/to-list x)))
          :else x)
    (ec.core.types/map? x)
    (let [mod (hash-struct-mod x)]
      (cond
        (ec.core.compare/equivalent? mod nil) (cond (key-dirty-map? x) (normalize-map x) :else x)
        (ec.core.compare/equivalent? mod :"Elixir.BeamLisp.Vector") (canon-vector x)
        (ec.core.compare/equivalent? mod :"Elixir.BeamLisp.Set")
          (cond (key-dirty-list? (BeamLisp.Set/to_list x))
                  (BeamLisp.Set/new (canon-list (BeamLisp.Set/to_list x)))
                :else x)
        (ec.core.compare/equivalent? mod :"Elixir.BeamLisp.Decimal")
          (let [c (decimal-canon x)] (cond (ec.core.compare/equivalent? nil c) x :else c))
        (BeamLisp.Record/record_module? mod) (cond (key-dirty-map? x) (normalize-map x) :else x)
        :else x))
    (ec.core.types/list? x) (cond (key-dirty-list? x) (canon-list x) :else x)
    :else x))



;; ── stored representatives ─────────────────────────────────────────────────
; THE LAW, second half (Clojure's): a set member or a map key is the value AS
; IT WAS FIRST INSERTED. Lookup, equality, hashing and order go by the
; canonical key above; what `seq`, `keys`, `first`, printing and `find` show
; is the stored representative. `(conj #{} 100.50M)` holds 100.50M (scale 2),
; not the float 100.5; `(conj #{1.0} 1)` still holds 1.0.
;
; THE STORE. Plain maps stay plain BEAM maps keyed by the canonical key, so
; `get`, `contains?` and the raw `maps:get` of interop are unchanged. A key
; whose representative differs from its canonical key (an integral float, a
; decimal, -0.0, a composite holding one) records the representative in ONE
; hidden entry, `:"$bl/key-reps"` => #{canonical => representative}. A set
; struct keeps the same table in an optional `:reps` field (host/set.bl);
; sorted collections store the representative in the tree (host/sorted.bl).
;
; THE COMMON CASE COSTS NOTHING. A key that is its own canonical key (a
; keyword, string, integer, any term with no float/decimal/metadata inside) is
; put exactly as before; `count`, `seq` and `dissoc` pay one `is_map_key` on
; an atom to learn that the table is absent. Metadata is NOT kept: a
; representative is the key with its metadata stripped, as in v2026.11.

(declare key-put map-pairs key-strip)

(defn- key-strip-list [xs]
  (cond
    (ec.core.types/list? xs)
    (let [ys (k-to-list (lists/map (fn [e] (key-strip e)) xs))]
      (cond (ec.core.compare/= ys xs) xs :else ys))
    :else xs))

(defn- key-strip
  "`x` with its metadata stripped everywhere, numbers exactly as written; `x`
   itself when there is none."
  [x]
  (cond
    (ec.core.types/integer? x) x
    (ec.core.types/atom? x) x
    (ec.core.types/binary? x) x
    (ec.core.types/float? x) x
    (ec.core.types/tuple? x)
    (cond (meta-wrapper? x) (key-strip (ec.core.collections.tuple/element-at-1 2 x))
          :else (let [xs (ec.core.collections.tuple/to-list x) ys (key-strip-list xs)]
                  (cond (ec.core.compare/= ys xs) x :else (ec.core.collections.tuple/from-list ys))))
    (ec.core.types/map? x)
    (let [mod (hash-struct-mod x)]
      (cond
        (ec.core.compare/equivalent? mod nil)
          (let [ps (map-pairs x)
                qs (lists/map (fn [p] (tuple2 (key-strip (ec.core.collections.tuple/element-at-1 1 p)) (key-strip (ec.core.collections.tuple/element-at-1 2 p)))) ps)]
            (cond (ec.core.compare/= ps qs) x
                  :else (lists/foldl (fn [p acc] (key-put acc (ec.core.collections.tuple/element-at-1 1 p) (ec.core.collections.tuple/element-at-1 2 p))) (maps/new) qs)))
        (ec.core.compare/equivalent? mod :"Elixir.BeamLisp.Vector")
          (let [xs (BeamLisp.Vector/to_list x) ys (key-strip-list xs)]
            (cond (ec.core.compare/not= ys xs) (BeamLisp.Vector/new ys)
                  (ec.core.compare/equivalent? nil (maps/get :meta x nil)) x
                  (ec.core.collections.map/has-key? :items x) (maps/put :meta nil x)
                  :else (BeamLisp.Vector/new xs)))
        (ec.core.compare/equivalent? mod :"Elixir.BeamLisp.Set")
          (let [xs (BeamLisp.Set/to_list x) ys (key-strip-list xs)]
            (cond (ec.core.compare/= ys xs) x :else (BeamLisp.Set/new ys)))
        (BeamLisp.Record/record_module? mod)
          (maps/map (fn [f v] (cond (ec.core.compare/equivalent? f :__struct__) v :else (key-strip v))) x)
        :else x))
    (ec.core.types/list? x) (key-strip-list x)
    :else x))

(defn key_rep
  "The representative to store for key `k` whose canonical key is `hk`, or nil
   when the canonical key itself is what was written (the common case)."
  [k hk]
  (cond
    (ec.core.compare/= hk k) nil
    :else (let [r (key-strip k)]
            (cond (ec.core.compare/= r hk) nil :else r))))

(defn- key-stored
  "What a sorted collection stores for `k`: its representative, or `hk`."
  [k hk]
  (cond
    (ec.core.compare/= hk k) k
    :else (let [r (key_rep k hk)] (cond (ec.core.compare/equivalent? nil r) hk :else r))))

(defn- key-put
  "`(assoc m k v)` on a plain map. A new key's representative is recorded
   when it differs from the canonical key; an existing key keeps the one it
   has (the first inserted wins), only the value changes."
  [m k v]
  (let [hk (hash-hash-key k)]
    (cond
      (ec.core.compare/= hk k) (maps/put hk v m)
      (ec.core.collections.map/has-key? hk m) (maps/put hk v m)
      :else
      (let [r (key_rep k hk)]
        (cond
          (ec.core.compare/equivalent? nil r) (maps/put hk v m)
          :else (maps/put :"$bl/key-reps"
                          (maps/put hk r (maps/get :"$bl/key-reps" m (maps/new)))
                          (maps/put hk v m)))))))

(defn- key-del
  "`(dissoc m k)` on a plain map, its representative included. A raw map
   built outside the key paths may hold the exact term instead, so both go."
  [m k]
  (let [hk (hash-hash-key k)
        d (cond (ec.core.compare/= hk k) (maps/remove hk m) :else (maps/remove k (maps/remove hk m)))]
    (cond
      (ec.core.collections.map/has-key? :"$bl/key-reps" d)
      (let [reps (ec.core.collections.map/lookup :"$bl/key-reps" d)]
        (cond
          (ec.core.compare/equivalent? false (ec.core.collections.map/has-key? hk reps)) d
          (ec.core.compare/equivalent? 1 (ec.core.collections.map/size reps)) (maps/remove :"$bl/key-reps" d)
          :else (maps/put :"$bl/key-reps" (maps/remove hk reps) d)))
      :else d)))

(defn- map-size [m]
  (cond (ec.core.collections.map/has-key? :"$bl/key-reps" m) (ec.core.numbers/- (ec.core.collections.map/size m) 1)
        :else (ec.core.collections.map/size m)))

(defn- map-pairs
  "A plain map's `{key, value}` pairs, each key its stored representative."
  [m]
  (cond
    (ec.core.collections.map/has-key? :"$bl/key-reps" m)
    (let [reps (ec.core.collections.map/lookup :"$bl/key-reps" m)]
      (lists/map (fn [p] (let [k (ec.core.collections.tuple/element-at-1 1 p)]
                           (cond (ec.core.collections.map/has-key? k reps) (tuple2 (ec.core.collections.map/lookup k reps) (ec.core.collections.tuple/element-at-1 2 p))
                                 :else p)))
                 (maps/to_list (maps/remove :"$bl/key-reps" m))))
    :else (maps/to_list m)))

(defn- map-stored-key
  "The key `m` stores for canonical key `hk`."
  [m hk]
  (cond
    (ec.core.collections.map/has-key? :"$bl/key-reps" m) (maps/get hk (ec.core.collections.map/lookup :"$bl/key-reps" m) hk)
    :else hk))

;; the exported key boundary, for host modules and compiled literals
(defn key_put [m k v] (key-put m k v))
(defn key_del [m k] (key-del m k))
(defn key_pairs [m] (map-pairs m))

(defn map_lit
  "A map literal whose keys are not all keywords, strings or integers:
   `kvs` is the flat key/value list, in source order."
  [kvs]
  (loop [m (maps/new) xs kvs]
    (cond
      (ec.core.compare/equivalent? xs ()) m
      :else (recur (key-put m (ec.core.collections.seq/first xs) (ec.core.collections.seq/first (ec.core.collections.seq/rest xs))) (ec.core.collections.seq/rest (ec.core.collections.seq/rest xs))))))

;; ════ rt.number ════════════════════════════════════════════════════════════════
; rt/number.bl — the ONE exact rational projection for finite numbers.
;
; WHY. The first prototype ordered numbers with a MIXTURE: `Num.cmp/2` for
; int/float, `Decimal.compare/2` (through `Decimal.from_float/1`) for
; decimal/float. `from_float/1` is the shortest decimal that ROUND-TRIPS, not
; the float's exact value, so the two halves disagree about the same pair and
; `=` stops being transitive at the boundaries — a float beside the integer it
; rounded from, and beside a decimal with more digits than the float can hold.
; The key projection had the same split, so values the order called equal could
; produce different keys (and values it called different could collide).
;
; THE PROJECTION. Every finite number becomes one EXACT rational
; `{numerator, denominator}`:
;
;   int      n        -> n / 1
;   float    f        -> Float.ratio/1          (the IEEE value, exactly)
;   decimal  U/10^S   -> unscaled / 10^scale
;
; then reduced by gcd with a POSITIVE denominator and zero canonicalised to
; 0/1. There is NO approximation anywhere: no shortest-decimal, no
; float-to-string round-trip. `0.1` (the float) is
; 3602879701896397/36028797018963968 while `0.1M` is 1/10 — the order says so,
; and so does the key.
;
; BOTH CONSUMERS read this one projection: `rt.eq` orders numbers with
; `num-cmp` (cross-multiplication `na*db` vs `nb*da`, exact for arbitrary
; precision integers, no common denominator materialised) and `rt.key` builds
; `{:num, numerator, denominator}` with `num-key`. Because both read the SAME
; reduced rational, "the order says 0" and "the keys are equal" are one
; predicate over numbers.
;
; Construction uses `rt.raw` and BIFs plus `Float.ratio/1`; no
; `BeamLisp.Ns.Rt` and no `Decimal` module — a decimal's `:unscaled`/`:scale`
; fields are read directly. `erlang/gcd/2` is not a BIF; gcd is Euclid below.



(defn- number-refuse [x why]
  (ec.core.conditions/error (tuple3 :"$krt-number/unsupported" why x)))

;; ── exact integer helpers ──────────────────────────────────────────────────
(defn- gcd
  "Euclid on non-negative integers. `erlang/gcd/2` is not a BIF."
  [a b]
  (loop [x a y b]
    (cond
      (ec.core.compare/equivalent? y 0) x
      :else (recur y (ec.core.numbers/rem x y)))))

(defn- pow10 [n]
  (loop [i n acc 1]
    (cond
      (ec.core.compare/equivalent? i 0) acc
      :else (recur (ec.core.numbers/- i 1) (ec.core.numbers/* acc 10)))))

(defn- reduce-ratio
  "`{n, d}` in lowest terms with a positive denominator; zero is 0/1."
  [n d]
  (cond
    (ec.core.compare/equivalent? n 0) (tuple2 0 1)
    :else
    (let [neg (ec.core.compare/< d 0)
          nn (cond neg (ec.core.numbers/- 0 n) :else n)
          dd (cond neg (ec.core.numbers/- 0 d) :else d)
          g (gcd (ec.core.numbers/abs nn) dd)]
      (tuple2 (ec.core.numbers/quot nn g) (ec.core.numbers/quot dd g)))))

;; ── the projection ─────────────────────────────────────────────────────────
(defn ratio
  "The exact reduced rational `{numerator, denominator}` of a finite number:
   int -> n/1, float -> the IEEE value via `Float.ratio/1`, decimal ->
   unscaled/10^scale. The denominator is positive. Raises for a non-number."
  [x]
  (let [kd (kind-kind x)]
    (cond
      (ec.core.compare/equivalent? kd :int) (tuple2 x 1)
      (ec.core.compare/equivalent? kd :float)
      (let [r (Float/ratio x)]
        (reduce-ratio (ec.core.collections.tuple/element-at-1 1 r) (ec.core.collections.tuple/element-at-1 2 r)))
      (ec.core.compare/equivalent? kd :decimal)
      (let [u (BeamLisp.Decimal/unscaled x)
            s (BeamLisp.Decimal/scale x)]
        (cond
          (ec.core.compare/equivalent? s 0) (tuple2 u 1)
          (ec.core.compare/< s 0) (tuple2 (ec.core.numbers/* u (pow10 (ec.core.numbers/- 0 s))) 1)
          :else (reduce-ratio u (pow10 s))))
      :else (number-refuse x :not-a-finite-number))))

(defn number-num-cmp
  "Three-way compare of two finite numbers on their EXACT rational values, by
   cross-multiplication. Exact for arbitrary precision integers and identical
   for every int/float/decimal triple, so the order is transitive."
  [a b]
  (let [ra (ratio a) rb (ratio b)
        l (ec.core.numbers/* (ec.core.collections.tuple/element-at-1 1 ra) (ec.core.collections.tuple/element-at-1 2 rb))
        r (ec.core.numbers/* (ec.core.collections.tuple/element-at-1 1 rb) (ec.core.collections.tuple/element-at-1 2 ra))]
    (cond
      (ec.core.compare/< l r) -1
      (ec.core.compare/> l r) 1
      :else 0)))

(defn number-num-key
  "The canonical hash key of a finite number: `{:num, numerator, denominator}`
   over the same reduced rational `num-cmp` orders by. Hence equal numbers
   always produce equal keys. (Keys are canonical, NOT injective: a lookup must
   still compare values, and an order-preserving codec is a separate, unimplemented
   concern — see rt.key.)"
  [x]
  (let [r (ratio x)]
    (tuple3 :num (ec.core.collections.tuple/element-at-1 1 r) (ec.core.collections.tuple/element-at-1 2 r))))


;; ════ rt.eq ════════════════════════════════════════════════════════════════════
; rt/eq.bl — equality and ordering, from ONE comparison.
;
; The claim this file makes: if `=` is defined as `(compare a b) == 0` and
; `compare` is one function over one classifier, then "= and compare disagree"
; stops being a bug you can have. It becomes a property of the code.
;
; The current runtime has two independent implementations. `RT.eqv/2` is a
; `cond` over type predicates; `RT.compare/2` is a `rank/1` table plus
; `cmp_same/2` plus Erlang's own term order. BUG-018 was found because the two
; disagreed about tuples; BUG-019 is the same defect one type family up.
;
; POLICY. Comparison is by SEMANTIC FAMILY, not by kind (`rt.kind/family`).
; This prototype deliberately chooses a NEW policy (NATIVE-PLAN §3-4), not the
; production compatibility policy:
;
;   * `:sequential` — list, vector and lazy seq are ONE value family. Two of
;     them are equal when their elements are equal, element by element, stopping
;     at the first difference. A lazy seq is realised only as far as the walk
;     reaches; it is never eagerly realised. Equal INFINITE sequences do not
;     terminate, which is the honest cost of streaming equality.
;   * `:number` — int, float and decimal are one numeric family, compared on
;     their EXACT rational value (`rt.number/ratio`): a float by its IEEE value
;     (`Float.ratio/1`), a decimal by unscaled/10^scale, an int as n/1. The
;     comparison is cross-multiplication, exact for arbitrary precision
;     integers. `Num.cmp/2` is NOT consulted and the shortest decimal that
;     round-trips (`Decimal.from_float`) is NOT used: `0.1` and `0.1M` are
;     different numbers, the honest reading and the only one transitive beside a
;     large float integer.
;   * `:set` — set and sorted-set are equal when they hold the same elements;
;     `:map` — map and sorted-map when they hold the same entries. Sortedness is
;     a storage property, not part of a value's identity.
;   * `:record` — a record equals only a record of the SAME type with equal
;     fields (Clojure's rule); a record is not a plain map. The fields are ALL
;     the map's keys except `__struct__`, so a key assoc'd onto the record after
;     construction is part of its value — `Record.fields_of` alone would
;     silently drop it.
;   * `:tuple` — data tuples compare by ARITY first, then element-wise, matching
;     Erlang and the datom codec (BUG-005). A tuple is not a vector.
;   * metadata is ignored wherever it can ride: a vector's `:meta` never reaches
;     the walk, and a `{:meta form m}` reader wrapper compares as its `form`
;     (recursively), so a wrapper and the bare value it wraps are ONE value.
;   * identities (`fn`/`blfn`/`remote`/`pid`/`port`/`ref`/`reduced`) and opaque
;     values (`macro`/`protocol`/`transient`/`deftype`/`reify`/unknown structs)
;     have no value order, so they fall back to Erlang's TOTAL term order — never
;     a silent 0, which is what BUG-018 was. Two distinct functions now compare
;     -1 and 1 in the two directions, not 1 and 1.
;
; Construction uses `rt.raw` (raw cons/tuple) and BIFs only; the file
; imports nothing from the runtime it classifies.



(declare k-compare)

;; ── shared constants and helpers ───────────────────────────────────────────
; `[]`, built once. A proper list walk ends here, and comparing against this is
; O(1) — where `(length xs)` in the loop condition would make every walk
; quadratic on exactly the vector sizes P0 asks about.
; The empty list is a READER LITERAL here, not a `def`: a `def` VALUE has no
; link row (it has no arity), so each reference would cost two `BeamLisp.Env`
; lookups — and this file references it inside per-element loops.

(defn- erlang-order [a b]
  (cond
    (ec.core.compare/equivalent? a b) 0
    (ec.core.compare/< a b) -1
    :else 1))

;; ── numbers ────────────────────────────────────────────────────────────────
; All three numeric kinds project to ONE exact rational (`rt.number/ratio`) and
; compare by cross-multiplication, so an int, a float and a decimal share one
; order — including at the 2^53 boundary, where the float's rounding and the
; integer part company. See rt.number for the projection and the proof.
(defn- eq-num-cmp [a b] (number-num-cmp a b))

;; ── sequences ──────────────────────────────────────────────────────────────
; `finite-list` materialises a finite sequence ONCE. It is only used when
; neither operand is lazy (or after a lazy walk has already excluded that), so
; this is not an eager realisation of a lazy value — those go through walk-cmp.
(defn- finite-list [x]
  (let [kd (kind-kind x)]
    (cond
      (ec.core.compare/equivalent? kd :list) x
      (ec.core.compare/equivalent? kd :vector) (BeamLisp.Vector/to_list x)
      (ec.core.compare/equivalent? kd :tuple) (ec.core.collections.tuple/to-list x)
      :else (k-to-list x))))

; A proper list ends at (). `is_list/1` is true for improper lists too, so
; this also separates `[1 2 | lazy]` (which walk-cmp must handle) from data.
(defn- proper? [xs]
  (cond
    (ec.core.compare/equivalent? xs ()) true
    (ec.core.types/list? xs) (proper? (ec.core.collections.seq/rest xs))
    :else false))

(defn- step-cmp
  "The distance between two ELEMENTS — 0, -1 or 1 — or nil when the fast path
   cannot PROVE an answer and the full comparison must decide.

   This exists because `k-compare` is the wrong thing to call once per element.
   Measured, per element: a call into `k-compare` costs `unwrap-meta` twice,
   `kind` twice and `family` twice — 1.5–2.2us — and `family` alone measures
   459–607ns. Almost every step of a real walk is one of five cases that need
   none of it: the elements are identical, or both are integers, atoms, binaries
   or floats, where the BEAM's own term order IS the semantic order.

   SOUNDNESS: every clause returns only a decision it can prove; `nil` means
   defer. Nothing is approximated. The deferring cases are exactly where
   representation and value come apart — a number against a number of a
   different representation (`1` vs `1.0` vs `1M`), NaN, metadata wrappers, and
   any pair from different families — and those reach `k-compare`, the authority.
   Floats compare both directions and defer when neither holds, which is what NaN
   needs."
  [a b]
  (cond
    (ec.core.compare/equivalent? a b) 0
    (and (ec.core.types/integer? a) (ec.core.types/integer? b))
    (cond (ec.core.compare/< a b) -1 :else 1)
    (and (ec.core.types/atom? a) (ec.core.types/atom? b))
    (cond (ec.core.compare/< a b) -1 :else 1)
    (and (ec.core.types/binary? a) (ec.core.types/binary? b))
    (cond (ec.core.compare/< a b) -1 :else 1)
    (and (ec.core.types/float? a) (ec.core.types/float? b) (ec.core.compare/< a b)) -1
    (and (ec.core.types/float? a) (ec.core.types/float? b) (ec.core.compare/< b a)) 1
    :else nil))

(defn- element-cmp
  "One step of a walk: the provable answer, or the full comparison."
  [a b]
  (let [c (step-cmp a b)]
    (cond (ec.core.compare/equivalent? c nil) (k-compare a b) :else c)))

(declare walk-cmp)

(defn- list-cmp
  "Cons-walking comparison. A cell whose TAIL is not a list — a cons onto a lazy
   seq, what `interpose`/`interleave` build — hands the rest of both walks to
   `walk-cmp`, which realises one cell at a time; `erlang/hd` on the lazy tail
   was the crash ((= (interpose :x [1 2 3]) '(1 :x 2 :x 3)), wave25).

   `()` is bound to a LOCAL before the loop on purpose. A reference to a
   namespace `def` is resolved through `BeamLisp.Env` — measured with eprof, as
   `atomics:get/2` plus `persistent_term:get/2` per reference, ~0.4us. Referencing
   it inside the loop cost 2 lookups per element, which was the whole of the
   ~380ns/element the comparison step could not otherwise account for: 2000 env
   lookups for a 1000-element walk. One lookup for the walk instead."
  [xs ys]
  (let [e0 ()]
    (loop [xs xs ys ys]
      (cond
        (ec.core.compare/equivalent? xs e0) (cond (ec.core.compare/equivalent? ys e0) 0 :else -1)
        (ec.core.compare/equivalent? ys e0) 1
        (or (ec.core.compare/equivalent? false (ec.core.types/list? xs)) (ec.core.compare/equivalent? false (ec.core.types/list? ys)))
          (walk-cmp xs ys)
        :else (let [c (element-cmp (ec.core.collections.seq/first xs) (ec.core.collections.seq/first ys))]
                (cond (ec.core.compare/equivalent? c 0) (recur (ec.core.collections.seq/rest xs) (ec.core.collections.seq/rest ys))
                      :else c))))))

; The lazy walk: realise one cell at a time, stop at the first difference.
(defn- walk-cmp [a b]
  (loop [xs (k-seq a) ys (k-seq b)]
    (cond
      (ec.core.compare/equivalent? xs nil) (cond (ec.core.compare/equivalent? ys nil) 0 :else -1)
      (ec.core.compare/equivalent? ys nil) 1
      :else (let [c (element-cmp (k-first xs) (k-first ys))]
              (cond (ec.core.compare/equivalent? c 0) (recur (k-next xs) (k-next ys))
                    :else c)))))

(defn- vec-cmp
  "Two vectors: convert through the HOST representation, then use the list walk.

   This looks like the realization that A1 removed, and the difference is worth
   stating: A1 removed `finite-list`, which built lists with the RUNTIME's own
   `cons` at ~700 ns per element — two full copies, to answer a question usually
   decided by the first element. `BeamLisp.Vector/to_list` is a host function
   over the vector's own items, an order of magnitude cheaper than the element it
   feeds, and it lands the comparison on `list-cmp`, which walks cons cells with
   `hd`/`tl` — 22 ns per element, against 90 for stepping a vector through the
   seq protocol (measured: the step is k-first+k-next, two calls and a
   classification each, and it DOMINATES the comparison — the comparison logic
   adds 7 ns on top of it).

   The order is unchanged: the elements come out in the same sequence, and
   `list-cmp` is the same element-by-element comparison."
  [a b]
  (list-cmp (BeamLisp.Vector/to_list a) (BeamLisp.Vector/to_list b)))

(defn- seq-cmp
  "Two sequences.

   LISTS walk cons cells; VECTORS convert once through the host representation
   and take the same list path; anything else (lazy, sets, tuples) is walked in
   place by `walk-cmp`. The prototype realised EVERYTHING into lists first and
   then walked the copies, which is why a comparison differing at the FIRST
   element cost 70% of one differing at the last (400us against 1.39ms for 1000
   elements). That is gone; what remains is the one conversion that pays for
   itself."
  [a b]
  (cond
    (ec.core.compare/equivalent? (kind-kind a) :lazy) (walk-cmp a b)
    (ec.core.compare/equivalent? (kind-kind b) :lazy) (walk-cmp a b)
    (and (kind-vector? a) (kind-vector? b)) (vec-cmp a b)
    (and (ec.core.types/list? a) (ec.core.types/list? b)) (list-cmp a b)
    :else (walk-cmp a b)))

;; ── unordered collections ──────────────────────────────────────────────────
; Insertion sort. O(n^2) on the collection size; enough for the finite
; collections this prototype compares, and it compares WHOLE elements, which the
; first prototype did not: keying on `(first entry)` made every scalar element's
; key `nil`, so a set was never actually ordered and could not equal its sorted
; sibling. Sorting both operands by the same total order makes unordered
; equality order-insensitive.
(defn- insert-entry [sorted e]
  (cond
    (ec.core.compare/equivalent? sorted ()) (k-cons e (k-empty-list))
    :else (let [h (ec.core.collections.seq/first sorted)]
            (cond
              (ec.core.compare/< 0 (k-compare h e)) (k-cons e sorted)
              :else (k-cons h (insert-entry (ec.core.collections.seq/rest sorted) e))))))

(defn- sort-elems [es]
  (loop [acc (k-empty-list) rest es]
    (cond
      (ec.core.compare/equivalent? rest ()) acc
      :else (recur (insert-entry acc (ec.core.collections.seq/first rest)) (ec.core.collections.seq/rest rest)))))

(defn- coll-cmp [a b]
  (let [ca (k-count a) cb (k-count b)]
    (cond
      (ec.core.compare/equivalent? ca cb) (seq-cmp (sort-elems (k-to-list a)) (sort-elems (k-to-list b)))
      (ec.core.compare/< ca cb) -1
      :else 1)))

;; ── records ────────────────────────────────────────────────────────────────
; A record's identity includes its type. Two records of different types are
; never equal even with identical fields; a record is never equal to a plain map
; (which `:map` handles alone). The fields are every map key except `__struct__`
; — NOT `Record.fields_of`, which names only the declared fields and would let a
; key assoc'd after construction ride invisibly.
(defn- eq-record-fields [r]
  (loop [acc (k-empty-list)
         ps (ec.core.functions/apply :maps :to_list (raw-cons r (empty-list)))]
    (cond
      (ec.core.compare/equivalent? ps ()) acc
      :else
      (let [pr (ec.core.collections.seq/first ps)
            f (ec.core.collections.tuple/element-at-1 1 pr)]
        (cond
          (ec.core.compare/equivalent? f :__struct__) (recur acc (ec.core.collections.seq/rest ps))
          :else (recur (k-cons (seq-entry f (ec.core.collections.tuple/element-at-1 2 pr)) acc)
                       (ec.core.collections.seq/rest ps)))))))

(defn- record-cmp [a b]
  (let [ma (ec.core.collections.map/lookup :__struct__ a) mb (ec.core.collections.map/lookup :__struct__ b)]
    (cond
      (ec.core.compare/equivalent? ma mb) (seq-cmp (sort-elems (eq-record-fields a)) (sort-elems (eq-record-fields b)))
      :else (erlang-order ma mb))))

;; ── tuples ─────────────────────────────────────────────────────────────────
; Arity first, then element-wise — Erlang's rule and the datom codec's.
(defn- tuple-cmp [a b]
  (let [sa (ec.core.collections.tuple/size a) sb (ec.core.collections.tuple/size b)]
    (cond
      (ec.core.compare/< sa sb) -1
      (ec.core.compare/> sa sb) 1
      :else (seq-cmp a b))))

;; ── family dispatch ────────────────────────────────────────────────────────
(defn- same-family [fam a b]
  (cond
    (ec.core.compare/equivalent? fam :nil) 0
    (ec.core.compare/equivalent? fam :bool) (cond (ec.core.compare/equivalent? a b) 0 (ec.core.compare/equivalent? a true) 1 :else -1)
    (ec.core.compare/equivalent? fam :number) (eq-num-cmp a b)
    (ec.core.compare/equivalent? fam :text) (erlang-order a b)
    (ec.core.compare/equivalent? fam :atom) (erlang-order a b)
    (ec.core.compare/equivalent? fam :symbol) (erlang-order (ec.core.collections.tuple/element-at-1 2 a) (ec.core.collections.tuple/element-at-1 2 b))
    (ec.core.compare/equivalent? fam :sequential) (seq-cmp a b)
    (ec.core.compare/equivalent? fam :set) (coll-cmp a b)
    (ec.core.compare/equivalent? fam :map) (coll-cmp a b)
    (ec.core.compare/equivalent? fam :record) (record-cmp a b)
    (ec.core.compare/equivalent? fam :tuple) (tuple-cmp a b)
    (ec.core.compare/equivalent? fam :meta) (k-compare (ec.core.collections.tuple/element-at-1 2 a) (ec.core.collections.tuple/element-at-1 2 b))
    :else (erlang-order a b)))

(defn- family-rank [fam]
  (cond
    (ec.core.compare/equivalent? fam :nil) 0
    (ec.core.compare/equivalent? fam :bool) 1
    (ec.core.compare/equivalent? fam :number) 2
    (ec.core.compare/equivalent? fam :text) 3
    (ec.core.compare/equivalent? fam :symbol) 4
    (ec.core.compare/equivalent? fam :atom) 5
    (ec.core.compare/equivalent? fam :sequential) 6
    (ec.core.compare/equivalent? fam :set) 7
    (ec.core.compare/equivalent? fam :map) 8
    (ec.core.compare/equivalent? fam :record) 9
    ;; Preserve the durable datom key ABI: opaque identities precede tuples.
    ;; Moving storage tags would make existing indexed values unreachable.
    (ec.core.compare/equivalent? fam :identity) 10
    (ec.core.compare/equivalent? fam :meta) 11
    (ec.core.compare/equivalent? fam :tuple) 12
    :else 13))

(defn rank
  "The rank of a KIND's family. Kept kind-indexed because the first prototype's
   `rank` took a kind; the policy table is `family-rank`."
  [kd]
  (family-rank (kind-family kd)))

(defn- unwrap-meta
  "A `{:meta form m}` reader wrapper is `form` carrying metadata: unwrap it —
   and any wrapper nested inside — so comparison never sees the wrapper. (A
   vector struct's `:meta` is a different carrier: its kind stays `:vector` and
   the field never reaches the walk.)"
  [x]
  ; Exactly `(erlang/== (kind-kind x) :meta)`: a non-empty tuple whose first
  ; element is `:meta` (the reserved tags are distinct atoms), tested in
  ; place instead of classifying the whole value.
  (cond
    (ec.core.types/tuple? x)
    (cond
      (ec.core.compare/equivalent? 0 (ec.core.collections.tuple/size x)) x
      (ec.core.compare/equivalent? :meta (ec.core.collections.tuple/element-at-1 1 x)) (unwrap-meta (ec.core.collections.tuple/element-at-1 2 x))
      :else x)
    :else x))

(defn k-compare
  "A total order over every value the language can hold. Metadata wrappers are
   unwrapped first, so a wrapper and the bare value it wraps compare equal. Two
   values of the same family compare INSIDE that family (so a vector and a list
   with equal elements are 0); different families compare by `family-rank`,
   which is injective, so a cross-family pair is never 0 and the order is
   antisymmetric and total."
  [a b]
  (cond
    ; IDENTITY IS DISTANCE ZERO — and it is a term compare, so the BEAM answers
    ; it from the type tags without walking one element of a collection.
    ; Measured before this clause existed: comparing a 1000-element vector with
    ; ITSELF took 1.52 ms against the Elixir runtime's 11 ns (137 810x), because
    ; the walk re-derived what the term was already saying. Reflexivity is not a
    ; heuristic here — a value compared with itself IS zero under this order,
    ; including NaN, whose equality is false but whose position is fixed.
    (ec.core.compare/equivalent? a b) 0

    ; THE SAME IDEA, ONE LEVEL DOWN. For a pair whose representation IS its
    ; value, the BEAM's own term order answers the semantic question and the
    ; whole classify-then-dispatch chain is unnecessary. This is the top-level
    ; twin of `step-cmp` in the walk, and it matters because `compare` is called
    ; once per SORT COMPARISON, not once per operation.
    ;
    ; Deferring, not approximating: every clause below is an exact correspondence
    ; (integers order by value, binaries by term order, floats by value), and a
    ; pair that is not covered falls through to the full comparison. Atoms need
    ; care — `nil` and the booleans are atoms too, and they sit in different
    ; FAMILIES from a keyword, so the term order would answer a cross-family
    ; question that `family-rank` owns; the atom clause below excludes them.
    (and (ec.core.types/integer? a) (ec.core.types/integer? b))
    (cond (ec.core.compare/< a b) -1 :else 1)
    (and (ec.core.types/binary? a) (ec.core.types/binary? b))
    (cond (ec.core.compare/< a b) -1 :else 1)
    (and (ec.core.types/float? a) (ec.core.types/float? b) (ec.core.compare/< a b)) -1
    (and (ec.core.types/float? a) (ec.core.types/float? b) (ec.core.compare/< b a)) 1
    ; Two keywords (atoms other than nil and the booleans, which sit in their
    ; own families) are one family, ordered by the term order: `same-family`'s
    ; `:atom` row, answered without classifying either side.
    (and (ec.core.types/atom? a) (ec.core.types/atom? b)
         (ec.core.compare/not= a nil) (ec.core.compare/not= b nil)
         (ec.core.compare/equivalent? false (ec.core.types/boolean? a)) (ec.core.compare/equivalent? false (ec.core.types/boolean? b)))
    (cond (ec.core.compare/< a b) -1 :else 1)

    :else
    ; Each family is `(kind-family (kind-kind v))`, with the scalar kinds
    ; answered in place in `kind-kind`'s order: an atom that is not nil or a
    ; boolean is `:atom`, an integer `:number`, a binary `:text`, a list
    ; `:sequential`. Everything else is classified.
    (let [a (unwrap-meta a)
          b (unwrap-meta b)
          fa (cond (ec.core.compare/equivalent? a nil) :nil (ec.core.types/boolean? a) :bool (ec.core.types/atom? a) :atom
                   (ec.core.types/integer? a) :number (ec.core.types/binary? a) :text (ec.core.types/list? a) :sequential
                   :else (kind-family (kind-kind a)))
          fb (cond (ec.core.compare/equivalent? b nil) :nil (ec.core.types/boolean? b) :bool (ec.core.types/atom? b) :atom
                   (ec.core.types/integer? b) :number (ec.core.types/binary? b) :text (ec.core.types/list? b) :sequential
                   :else (kind-family (kind-kind b)))]
      (cond
        (ec.core.compare/equivalent? fa fb) (same-family fa a b)
        (ec.core.compare/< (family-rank fa) (family-rank fb)) -1
        :else 1))))

(defn k-eqv
  "`=`. Defined by the order. Finite numbers compare by their exact values:
   `(= 1.5M 1.50M)` is true, while `(= 0.1M 0.1)` is false because the
   Float's IEEE value differs. Decimal scale remains representation information;
   `decimal/same-representation?` asks whether coefficient and scale both agree."
  [a b]
  (cond
    ; THE LEAF FAST PATH. `=` is the most-called predicate in the language —
    ; `nil?`, `some?`, `not=` and every `(= k (:id e))` reach it — and the
    ; general answer below costs `unwrap-meta`, `kind` and `family` per side
    ; (~40 reductions) to say what one term test already knows. Each clause is
    ; an EXACT correspondence with `k-compare`, never an approximation:
    ;   * identical terms are distance 0 (k-compare's own first clause);
    ;   * an atom (nil, a boolean, a keyword) is only ever equal to itself or
    ;     to a `{:meta …}` wrapper of itself — no struct, number, string,
    ;     list or map shares an atom's family — so an atom against anything
    ;     but a TUPLE is decided here, and the tuple case (a possible wrapper)
    ;     defers to the full comparison.
    ;   * an integer or a binary is never equal to an integer, a binary or a
    ;     list it is not identical to (k-compare orders such a pair by value or
    ;     by family), so those pairs are decided here too; a float, a decimal
    ;     or a `{:meta …}` wrapper on the other side defers.
    (ec.core.compare/= a b) true
    (ec.core.types/atom? a) (cond (ec.core.types/tuple? b) (ec.core.compare/equivalent? 0 (k-compare a b)) :else false)
    (ec.core.types/atom? b) (cond (ec.core.types/tuple? a) (ec.core.compare/equivalent? 0 (k-compare a b)) :else false)
    (ec.core.types/integer? a)
    (cond (ec.core.types/integer? b) false (ec.core.types/binary? b) false (ec.core.types/list? b) false
          :else (ec.core.compare/equivalent? 0 (k-compare a b)))
    (ec.core.types/binary? a)
    (cond (ec.core.types/binary? b) false (ec.core.types/integer? b) false (ec.core.types/list? b) false
          :else (ec.core.compare/equivalent? 0 (k-compare a b)))
    :else (ec.core.compare/equivalent? 0 (k-compare a b))))


;; ════ rt.coll ══════════════════════════════════════════════════════════════════
; rt/coll.bl — collection operations dispatched on representation.



;; ── helpers ────────────────────────────────────────────────────────────────

(defn- coll-entry [kk v]
  (BeamLisp.Vector/new (raw-cons kk (raw-cons v ()))))

(defn- coll-hash-key [k]
  "The key boundary, asked once: every key is its canonical representative
   (rt.hash), or `(= a b)` is true while `{a :x}` cannot find `b` — metadata,
   `1` against `1.0`, `1.5M` against `1.50M`. The implementation belongs to rt.hash and
   is not duplicated here — this used to forward to the HOST runtime's
   `hash_key`, the module this cutover deletes (and the forwarder is named in
   prose nowhere else on purpose: `gap.bl` scans for that module's name and
   cannot tell a call from a docstring)."
  (hash-hash-key k))

(defn- sorted-add
  "Add `v` to a sorted set: ordered by its canonical key, stored as written."
  [s v]
  (let [hk (hash-hash-key v)] (BeamLisp.Sorted/set_add_key s hk (key-stored v hk))))

(defn- sorted-put
  "Put `k` into a sorted map: ordered by its canonical key, stored as written
   when new; an existing key keeps its stored form."
  [m k v]
  (let [hk (hash-hash-key k)] (BeamLisp.Sorted/map_put_key m hk (key-stored k hk) v)))

;; ── GET ────────────────────────────────────────────────────────────────────

(defn coll-get
  "RT's `get/3`, clause for clause. A vector is a struct and so also a map —
   index access is decided before any map clause. A transient map reads through
   to its live state (`frequencies`/`group-by` do `(get transient k d)`). A
   reference type REFUSES: it is not a collection. Anything that is not a
   lookup target answers the default, never an error.

   Keys are value-equal (Q3): the canonical key is looked up, and a set answers
   its STORED member. A map built outside the key paths (interop, a quoted
   literal) may hold a raw non-canonical key, so a miss on a key that is not
   its own canonical form also tries the exact raw term."
  ([m key] (coll-get m key nil))
  ([m key default]
   (let [kd (kind-kind m)]
     (cond
       (ec.core.compare/equivalent? kd :vector)
         (if (and (ec.core.types/integer? key) (ec.core.compare/>= key 0) (ec.core.compare/< key (BeamLisp.Vector/count m)))
          (BeamLisp.Vector/nth m key) default)
       (ec.core.compare/equivalent? kd :map)
         (let [hk (coll-hash-key key)]
           (cond (ec.core.compare/= hk key) (maps/get hk m default)
                 :else (maps/get hk m (maps/get key m default))))
       (ec.core.compare/equivalent? kd :nil) default
       (ec.core.compare/equivalent? kd :set) (BeamLisp.Set/get m key default)
       (ec.core.compare/equivalent? kd :sorted-map) (BeamLisp.Sorted/map_get m (coll-hash-key key) default)
       (ec.core.compare/equivalent? kd :sorted-set) (BeamLisp.Sorted/set_get m (coll-hash-key key) default)
       (ec.core.compare/equivalent? kd :transient)
         (cond (ec.core.compare/equivalent? :map (ec.core.collections.tuple/element-at-1 2 m)) (BeamLisp.Transient/get m key default)
               :else default)
       (ec.core.compare/equivalent? kd :record)
         (cond (ec.core.compare/equivalent? key :__struct__) default :else (maps/get key m default))
       (ec.core.compare/equivalent? kd :ref-cell)
         (raise-argument (ec.data.bytes/from-iolist
                           `("get: " ~(Elixir.Kernel/inspect (ec.core.collections.map/lookup :__struct__ m))
                             " is a reference, not a collection")))
       (and (ec.core.types/map? m) (ec.core.types/atom? (maps/get :__struct__ m nil)))
         (maps/get key m default)
       :else default))))

;; ── CONJ ───────────────────────────────────────────────────────────────────

(defn- bad-map-entry [entry n]
  (raise-argument (ec.data.bytes/from-iolist
                    `("conj on a map takes a two-element entry, got " ~(ec.data.codec/format-integer n)
                      " elements: " ~(print-print-str entry)))))

(defn- entry-kv
  "A `[k v]` map entry as `{k, v}`: a 2-vector, a 2-list or a 2-tuple — or nil."
  [e]
  (cond
    (and (struct-of? e :"Elixir.BeamLisp.Vector") (ec.core.compare/equivalent? 2 (BeamLisp.Vector/count e)))
      (tuple2 (BeamLisp.Vector/nth e 0) (BeamLisp.Vector/nth e 1))
    (and (ec.core.types/list? e) (ec.core.compare/not= e ()) (ec.core.types/list? (ec.core.collections.seq/rest e)) (ec.core.compare/not= (ec.core.collections.seq/rest e) ())
         (ec.core.compare/equivalent? (ec.core.collections.seq/rest (ec.core.collections.seq/rest e)) ()))
      (tuple2 (ec.core.collections.seq/first e) (ec.core.collections.seq/first (ec.core.collections.seq/rest e)))
    :else nil))

(defn coll-conj
  "RT's `conj/2`, clause for clause: prepend to a list, append to a vector,
   add to a set, put a `[k v]` entry into a map. A value that has no conj — a
   reference, a non-entry into a map — refuses rather than growing a struct."
  ([x] x)
  ([x v]
   (cond
     ; A list and a vector, the common targets, are answered before the
     ; classifier: `kind-kind` says :list and :vector for exactly these.
     (ec.core.types/list? x) (raw-cons v x)
     (and (ec.core.types/map? x) (ec.core.compare/= (maps/get :__struct__ x nil) :"Elixir.BeamLisp.Vector")) (BeamLisp.Vector/conj x v)
     :else
     (let [kd (kind-kind x)]
     (cond
       (ec.core.compare/equivalent? kd :nil) (raw-cons v ())
       (ec.core.compare/equivalent? kd :list) (raw-cons v x)
       (ec.core.compare/equivalent? kd :vector) (BeamLisp.Vector/conj x v)
       (ec.core.compare/equivalent? kd :lazy) (raw-cons v x)
       (ec.core.compare/equivalent? kd :set) (BeamLisp.Set/add x v)
       (ec.core.compare/equivalent? kd :sorted-set) (sorted-add x v)
       (ec.core.compare/equivalent? kd :sorted-map)
         (let [kv (entry-kv v)]
           (cond (ec.core.compare/not= kv nil)
                   (sorted-put x (ec.core.collections.tuple/element-at-1 1 kv) (ec.core.collections.tuple/element-at-1 2 kv))
                 :else (raise-argument (ec.data.bytes/from-iolist
                                         `("conj on a sorted map expects a [k v] entry, got: " ~(Elixir.Kernel/inspect v))))))
       (ec.core.compare/equivalent? kd :ref-cell)
         (raise-argument (ec.data.bytes/from-iolist
                           `("conj: " ~(Elixir.Kernel/inspect (ec.core.collections.map/lookup :__struct__ x)) " is a reference, not a collection")))
       (ec.core.compare/equivalent? kd :map)
         (cond
           (and (ec.core.types/tuple? v) (ec.core.compare/equivalent? 2 (ec.core.collections.tuple/size v)))
             (key-put x (ec.core.collections.tuple/element-at-1 1 v) (ec.core.collections.tuple/element-at-1 2 v))
           (ec.core.compare/not= nil (entry-kv v))
             (let [kv (entry-kv v)] (key-put x (ec.core.collections.tuple/element-at-1 1 kv) (ec.core.collections.tuple/element-at-1 2 kv)))
           (ec.core.types/list? v) (bad-map-entry v (ec.core.collections.seq/count v))
           (struct-of? v :"Elixir.BeamLisp.Vector") (bad-map-entry v (BeamLisp.Vector/count v))
           ; a scalar is not an entry of any length: RT had no clause for it
           :else (ec.core.conditions/error (Elixir.FunctionClauseError/exception
                                 `(~(tuple2 :module :"Elixir.BeamLisp.Ns.Rt") ~(tuple2 :function :conj) ~(tuple2 :arity 2)))))
       ; RT: a struct accepts a [k v] ENTRY — a record adds it, any other
       ; struct refuses by name; a non-entry has no clause at all
       (ec.core.compare/equivalent? kd :record)
         (let [kv (entry-kv v)]
           (cond (ec.core.compare/not= kv nil) (maps/put (ec.core.collections.tuple/element-at-1 1 kv) (ec.core.collections.tuple/element-at-1 2 kv) x)
                 :else (ec.core.conditions/error (Elixir.FunctionClauseError/exception
                                 `(~(tuple2 :module :"Elixir.BeamLisp.Ns.Rt") ~(tuple2 :function :conj) ~(tuple2 :arity 2))))))
       (and (ec.core.types/map? x) (ec.core.types/atom? (maps/get :__struct__ x nil)))
         (cond (ec.core.compare/not= nil (entry-kv v)) (raise-argument "conj with a map entry is not supported on a struct")
               :else (ec.core.conditions/error (Elixir.FunctionClauseError/exception
                                 `(~(tuple2 :module :"Elixir.BeamLisp.Ns.Rt") ~(tuple2 :function :conj) ~(tuple2 :arity 2)))))
       ; a string, a number, a fn: RT had no conj clause for them
       :else (ec.core.conditions/error (Elixir.FunctionClauseError/exception
                             `(~(tuple2 :module :"Elixir.BeamLisp.Ns.Rt") ~(tuple2 :function :conj) ~(tuple2 :arity 2)))))))))

;; ── CONTAINS? ──────────────────────────────────────────────────────────────

(defn coll-contains? [coll key]
  (let [kd (kind-kind coll)]
    (cond
      (ec.core.compare/equivalent? kd :vector) (and (ec.core.types/integer? key) (ec.core.compare/>= key 0) (ec.core.compare/< key (BeamLisp.Vector/count coll)))
      (ec.core.compare/equivalent? kd :set) (BeamLisp.Set/member? coll key)
      (ec.core.compare/equivalent? kd :sorted-set) (BeamLisp.Sorted/set_member? coll (coll-hash-key key))
      (ec.core.compare/equivalent? kd :sorted-map) (BeamLisp.Sorted/map_has_key? coll (coll-hash-key key))
      (ec.core.compare/equivalent? kd :ref-cell)
        (raise-argument (ec.data.bytes/from-iolist
                          `("contains?: " ~(Elixir.Kernel/inspect (ec.core.collections.map/lookup :__struct__ coll)) " is a reference, not a collection")))
      (ec.core.compare/equivalent? kd :record) (cond (ec.core.compare/equivalent? key :__struct__) false :else (ec.core.collections.map/has-key? key coll))
      (ec.core.compare/equivalent? kd :map)
        (let [hk (coll-hash-key key)]
          (cond (ec.core.collections.map/has-key? hk coll) true
                (ec.core.compare/= hk key) false
                :else (ec.core.collections.map/has-key? key coll)))
      :else false)))

;; ── ASSOC ──────────────────────────────────────────────────────────────────

(defn coll-assoc
  "RT's `assoc/3`, clause for clause. A set and a reference REFUSE (assoc would
   add a field to the struct); a record refuses its internal `:__struct__` key."
  [coll key val]
  (let [kd (kind-kind coll)]
    (cond
      (ec.core.compare/equivalent? kd :vector) (BeamLisp.Vector/assoc coll key val)
      (ec.core.compare/equivalent? kd :set) (raise-argument "assoc not supported on a set")
      (ec.core.compare/equivalent? kd :sorted-map) (sorted-put coll key val)
      (ec.core.compare/equivalent? kd :sorted-set) (raise-argument "assoc not supported on a sorted set")
      (ec.core.compare/equivalent? kd :ref-cell)
        (raise-argument (ec.data.bytes/from-iolist
                          `("assoc: " ~(Elixir.Kernel/inspect (ec.core.collections.map/lookup :__struct__ coll)) " is a reference, not a collection")))
      (ec.core.compare/equivalent? kd :record)
        (cond (ec.core.compare/equivalent? key :__struct__)
                (raise-argument "assoc on the internal :__struct__ key is not allowed on a record")
              :else (maps/put key val coll))
      (ec.core.compare/equivalent? kd :map) (key-put coll key val)
      (ec.core.compare/equivalent? kd :nil) (key-put (maps/new) key val)
      (and (ec.core.types/map? coll) (ec.core.types/atom? (maps/get :__struct__ coll nil)))
        (cond (ec.core.compare/equivalent? key :__struct__) (maps/put key val coll)
              :else (raise-argument "assoc not supported on a struct"))
      :else (ec.core.conditions/error (Elixir.FunctionClauseError/exception
                            `(~(tuple2 :module :"Elixir.BeamLisp.Ns.Rt") ~(tuple2 :function :assoc) ~(tuple2 :arity 3)))))))

(defn coll-conj-variadic
  "`(conj coll x & xs)`: x then each of `rest` (a list), in order."
  [coll x rest]
  (loop [acc (coll-conj coll x) xs rest]
    (cond
      (ec.core.compare/equivalent? xs ()) acc
      :else (recur (coll-conj acc (ec.core.collections.seq/first xs)) (ec.core.collections.seq/rest xs)))))

(defn coll-disj-variadic
  "`(disj set k & ks)`: remove k then each of `rest` (a list)."
  [coll k rest]
  (loop [acc (coll-disj coll k) ks rest]
    (cond
      (ec.core.compare/equivalent? ks ()) acc
      :else (recur (coll-disj acc (ec.core.collections.seq/first ks)) (ec.core.collections.seq/rest ks)))))

(defn coll-assoc-variadic [coll key val rest]
  (cond (ec.core.compare/not= 0 (ec.core.numbers/rem (ec.core.collections.seq/count rest) 2))
          (raise-argument "assoc expects an even number of key/value arguments")
        :else nil)
  (loop [acc (coll-assoc coll key val) ks rest]
    (cond
      (ec.core.compare/equivalent? ks ()) acc
      :else
      (let [k (ec.core.collections.seq/first ks)
            v (ec.core.collections.seq/first (ec.core.collections.seq/rest ks))
            ks2 (ec.core.collections.seq/rest (ec.core.collections.seq/rest ks))]
        (recur (coll-assoc acc k v) ks2)))))

;; ── FIND ───────────────────────────────────────────────────────────────────

(defn coll-find
  "The `[key value]` entry for `key`, whose key is the STORED (canonical) key:
   `(find {1 :x} 1.0)` is `[1 :x]` (Q3)."
  [m key]
  (let [kd (kind-kind m)]
    (cond
      (ec.core.compare/equivalent? kd :ref-cell) (no-clause "find" 2 m)
      (ec.core.compare/equivalent? kd :sorted-map)
      (let [e (BeamLisp.Sorted/map_entry m (coll-hash-key key))]
        (cond (ec.core.compare/equivalent? nil e) nil
              :else (coll-entry (ec.core.collections.tuple/element-at-1 1 e) (ec.core.collections.tuple/element-at-1 2 e))))
      (ec.core.compare/equivalent? kd :record)
      (cond (ec.core.compare/equivalent? key :__struct__) nil
            (ec.core.collections.map/has-key? key m) (coll-entry key (maps/get key m))
            :else nil)
      (ec.core.compare/equivalent? kd :map)
      (let [hk (coll-hash-key key)]
        (cond (ec.core.collections.map/has-key? hk m) (coll-entry (map-stored-key m hk) (maps/get hk m))
              (ec.core.compare/= hk key) nil
              (ec.core.collections.map/has-key? key m) (coll-entry key (maps/get key m))
              :else nil))
      :else nil)))

;; ── SET ────────────────────────────────────────────────────────────────────

(defn coll-set [coll]
  (let [kd (kind-kind coll)]
    (cond
      (ec.core.compare/equivalent? kd :set) coll
      :else (BeamLisp.Set/new (k-to-list (k-seq coll))))))

;; ── DISJ ───────────────────────────────────────────────────────────────────

(defn coll-disj [coll elem]
  (let [kd (kind-kind coll)]
    (cond
      (ec.core.compare/equivalent? kd :set) (BeamLisp.Set/del coll elem)
      (ec.core.compare/equivalent? kd :sorted-set) (BeamLisp.Sorted/set_del coll (coll-hash-key elem))
      :else coll)))

;; ── PEEK ───────────────────────────────────────────────────────────────────

(defn coll-peek [coll]
  (let [kd (kind-kind coll)]
    (cond
      (ec.core.compare/equivalent? kd :vector)
      (let [xs (BeamLisp.Vector/to_list coll)]
        (cond (ec.core.compare/equivalent? xs ()) nil
              :else (ec.core.functions/apply :lists :last (raw-cons xs ()))))
      (ec.core.compare/equivalent? kd :nil) nil
      ; an ordered collection is not a STACK: `(peek sorted-set)` answering the
      ; smallest element would be a different operation wearing the same name
      (ec.core.compare/equivalent? kd :sorted-set) (raise-argument "peek: a sorted set is not a stack (use first / last-key)")
      (ec.core.compare/equivalent? kd :sorted-map) (raise-argument "peek: a sorted map is not a stack (use first / last-entry)")
      :else (k-first coll))))

;; ── POP ────────────────────────────────────────────────────────────────────

(defn coll-pop [coll]
  (let [kd (kind-kind coll)]
    (cond
      (ec.core.compare/equivalent? kd :vector)
      (let [xs (BeamLisp.Vector/to_list coll)]
        (cond (ec.core.compare/equivalent? xs ()) (raise-argument "Can't pop empty vector")
              :else (BeamLisp.Vector/new (ec.core.functions/apply :lists :droplast (raw-cons xs ())))))
      (ec.core.compare/equivalent? kd :list)
      (cond (ec.core.compare/equivalent? coll ()) (raise-argument "Can't pop empty list")
            :else (ec.core.collections.seq/rest coll))
      (ec.core.compare/equivalent? kd :nil) (raise-argument "Can't pop empty list")
      (ec.core.compare/equivalent? kd :sorted-set) (raise-argument "pop: a sorted set is not a stack (use disj)")
      (ec.core.compare/equivalent? kd :sorted-map) (raise-argument "pop: a sorted map is not a stack (use dissoc)")
      :else (k-rest coll))))

;; ── LAST-KEY ──────────────────────────────────────────────────────────────

(defn coll-last-key [coll]
  (let [kd (kind-kind coll)]
    (cond
      (ec.core.compare/equivalent? kd :sorted-map) (BeamLisp.Sorted/last_key coll)
      (ec.core.compare/equivalent? kd :sorted-set) (BeamLisp.Sorted/last_key coll)
      :else nil)))

;; ── LAST-ENTRY ────────────────────────────────────────────────────────────

(defn coll-last-entry [coll]
  (let [kd (kind-kind coll)]
    (cond
      (ec.core.compare/equivalent? kd :sorted-map)
      (let [e (BeamLisp.Sorted/last_entry coll)]
        (cond (ec.core.compare/equivalent? e nil) nil
              :else (coll-entry (ec.core.collections.tuple/element-at-1 1 e) (ec.core.collections.tuple/element-at-1 2 e))))
      :else nil)))

;; ── CONCAT ─────────────────────────────────────────────────────────────────
; `concat` is a LAZY sequence producer, so it lives in rt.lazy beside `map` and
; `range` — it used to be a one-line forwarder to `BeamLisp.Ns.Rt/concat`, the
; module this cutover deletes.

;; ── SORT ───────────────────────────────────────────────────────────────────

(defn- comparator-le
  "Bridge a Clojure comparator to `:lists.sort`'s `a =< b` contract.

   A boolean result is used directly — `true` means \"a before b\", which is
   exactly a `<`-style predicate. A number means `=< 0`. Anything else is
   `false`, which is RT's own fallback and not an accident: every non-number term
   (atom, tuple, pid, list, map, binary) is GREATER than every number in Erlang's
   term order, so `result =< 0` is false for all of them.

   Without the boolean case `(sort > coll)` silently mis-sorts: `true =< 0` is
   false for every pair, so nothing orders. That is the fidelity gap RT's own
   comment records against `(sort-by val > freqs)`."
  [r]
  (cond
    (ec.core.types/boolean? r) r
    (ec.core.types/number? r) (ec.core.compare/<= r 0)
    :else false))

(defn coll-sort
  "`(sort coll)` / `(sort comp coll)` — a stable sorted list.

   `comp` may be a 3-way comparator (returns a number, like `compare`) or a
   boolean predicate (like `<`), which is Clojure's contract for both `sort` and
   `sort-by`."
  ([coll]
   (let [xs (k-to-list (k-seq coll))
         le (fn [a b] (ec.core.compare/<= (k-compare a b) 0))]
     (ec.core.functions/apply :lists :sort (raw-cons le (raw-cons xs ())))))
  ([comp coll]
   (let [xs (k-to-list (k-seq coll))
         ; a plain 2-arity fun is called directly: `call-invoke` would build an
         ; argument list per comparison only to apply the same fun to it
         le (cond
              (ec.core.types/fn? comp 2) (fn [a b] (source-invocation2! comp a b) (comparator-le (comp a b)))
              :else (fn [a b]
                      (comparator-le (call-invoke comp (raw-cons a (raw-cons b ()))))))]
     (ec.core.functions/apply :lists :sort (raw-cons le (raw-cons xs ()))))))


;; ════ rt.key ═══════════════════════════════════════════════════════════════════
; rt/key.bl — the finite semantic key projection: a CANONICAL HASH KEY.
;
; WHAT THIS IS. `semantic-key` maps a value to a portable term such that EQUAL
; values (under `rt.eq/k-eqv`) always map to EQUAL keys:
;
;   (= a b)  =>  (= (semantic-key a) (semantic-key b))
;
; That implication is the whole contract. It is what a hash table, a datom key
; or a set membership test needs to be reproducible across VM images. It is NOT
; an order-preserving encoding: key order carries NO meaning, and this file does
; not provide an ordinal codec. `BeamLisp.Sorted.encode_key/1` — the production
; ORDER-PRESERVING encoder — has NO counterpart here; an ordinal codec over the
; semantic family policy is UNIMPLEMENTED and is a separate piece of work.
;
; NOT INJECTIVE, AND THAT IS LOAD-BEARING. Keys are canonical, not unique: the
; converse of the implication above is NOT promised, so two distinct values can
; collide on one key (as any finite projection does). A store keyed by
; `semantic-key` MUST compare the values on a collision; key equality alone is
; never value equality. `semantic-hash` inherits exactly this and says so.
;
; WHAT IS PORTABLE. A key exists only for values whose meaning survives leaving
; this VM image:
;
;   nil · booleans · keywords · text · symbols · numbers (int/float/decimal)
;   · lists · vectors · tuples · sets · maps · sorted-set/sorted-map · records
;
; METADATA IS IGNORED, recursively: a vector's `:meta` never enters the key and
; a reader wrapper `{:meta form m}` keys by `form` alone — so it keys EQUAL to
; the bare value, matching `=` and set membership.
;
; WHAT IS NOT PORTABLE, and is REFUSED rather than encoded (nested too):
;
;   * lazy sequences — a key would have to realise them, and an infinite one
;     would hang. The finite-key domain explicitly excludes them;
;   * runtime-local identities — `fn`/`blfn`/`remote`/`pid`/`port`/`ref` and the
;     `Reduced` sentinel;
;   * opaque values — `macro`/`protocol`/`transient`/`deftype`/`reify` and any
;     struct that is neither a registered representation nor a registered
;     record.
;
; Refusal is `erlang:error/1` with `{:"$krt-key/unsupported", why, value}`, so a
; caller cannot mistake a refused value for an empty key. This is deliberately
; NOT "encode everything by Erlang term order": a portable storage format and a
; runtime identity are different things, and pretending otherwise is how an
; index stops being reproducible across images (NATIVE-PLAN §4.6).
;
; NUMBERS share ONE exact rational projection with `rt.eq` (`rt.number`): a
; float by its IEEE value (`Float.ratio/1`), a decimal by unscaled/10^scale, an
; int as n/1, reduced by gcd with a positive denominator. The key is
; `{:num, numerator, denominator}`. `1`, `1.0` and `1M` all key as `{:num, 1, 1}`
; while `0.1` (the float) and `0.1M` do NOT collide — the same reading the order
; uses. The shortest decimal that round-trips (`Decimal.from_float`) is not used:
; it disagrees with the float's exact value and so disagreed with the order.
;
; MAPS AND SETS. A map's/set's key is the SORTED list of its entry keys (a map
; entry is `{key-key, value-key}`); sorting uses the same `rt.eq` order, so a
; hashed collection and its sorted sibling project to one key. The sort is a
; MULTISET sort — duplicates are preserved, never merged — so cardinality is not
; silently collapsed by the projection. (A set built through the key paths
; already holds one member per `=` class, Q3: `#{1 1.0}` IS `#{1}`; a raw
; MapSet with two equal members would key as two.) Two DIFFERENT collections
; can still collide on one key (the not-injective caveat), so a lookup must
; compare the values.
;
; Construction uses `rt.raw` (raw cons/tuple) and BIFs only. The
; projection is `semantic-key`, NOT `key`: an unqualified `(key x)` inside this
; namespace resolves to core's map lookup, which returns nil instead of refusing.
; The name is the contract.



(declare semantic-key)

(defn- key-refuse [x why]
  (ec.core.conditions/error (tuple3 :"$krt-key/unsupported" why x)))

;; ── canonical finite lists ─────────────────────────────────────────────────
; `()` is a reader literal, not a `def`: a `def` VALUE has no link row, so each
; reference costs two `BeamLisp.Env` lookups.

(defn- insert-key [sorted k]
  (cond
    (ec.core.compare/equivalent? sorted ()) (raw-cons k (empty-list))
    :else (let [h (ec.core.collections.seq/first sorted)]
            (cond
              (ec.core.compare/< 0 (k-compare h k)) (raw-cons k sorted)
              :else (raw-cons h (insert-key (ec.core.collections.seq/rest sorted) k))))))

; Insertion sort into a list. It is a MULTISET sort: a key equal to an existing
; one is placed AFTER it, never merged, so the canonical form keeps cardinality
; (two distinct elements with equal keys stay two entries).
(defn- sort-keys [ks]
  (loop [acc (empty-list) rest ks]
    (cond
      (ec.core.compare/equivalent? rest ()) acc
      :else (recur (insert-key acc (ec.core.collections.seq/first rest)) (ec.core.collections.seq/rest rest)))))

; A proper list of values into a list of keys, preserving order. An improper
; list (`[1 2 | lazy]`) is refused: its tail is not a portable sequence.
(defn- key-list [lst]
  (cond
    (ec.core.compare/equivalent? lst ()) (empty-list)
    (ec.core.types/list? lst)
    (raw-cons (semantic-key (ec.core.collections.seq/first lst)) (key-list (ec.core.collections.seq/rest lst)))
    :else (key-refuse lst :improper-sequence)))

;; ── numbers ────────────────────────────────────────────────────────────────
; The ONE exact rational projection shared with `rt.eq` (rt.number): int n/1,
; float via `Float.ratio/1`, decimal unscaled/10^scale, reduced by gcd with a
; positive denominator. `num-key` returns `{:num, numerator, denominator}`.
(defn- key-num-key [x] (number-num-key x))

;; ── entries ────────────────────────────────────────────────────────────────
(defn- entry-key [pair]
  (tuple2 (semantic-key (ec.core.collections.tuple/element-at-1 1 pair))
                         (semantic-key (ec.core.collections.tuple/element-at-1 2 pair))))

(defn- entry-keys [pairs]
  (cond
    (ec.core.compare/equivalent? pairs ()) (empty-list)
    (ec.core.types/list? pairs)
    (raw-cons (entry-key (ec.core.collections.seq/first pairs)) (entry-keys (ec.core.collections.seq/rest pairs)))
    :else (key-refuse pairs :improper-entries)))


; Every map key except `__struct__` — the declared fields AND anything assoc'd
; onto the record. `Record.fields_of` would list only the declared fields and
; drop the rest, so a record and its assoc'd sibling would collide.
(defn- field-keys [pairs]
  (cond
    (ec.core.compare/equivalent? pairs ()) (empty-list)
    :else (let [pr (ec.core.collections.seq/first pairs)
                f (ec.core.collections.tuple/element-at-1 1 pr)]
            (cond
              (ec.core.compare/equivalent? f :__struct__) (field-keys (ec.core.collections.seq/rest pairs))
              :else (raw-cons
                      (tuple2 f (semantic-key (ec.core.collections.tuple/element-at-1 2 pr)))
                      (field-keys (ec.core.collections.seq/rest pairs)))))))

;; ── the projection ─────────────────────────────────────────────────────────
(defn semantic-key
  "The portable semantic key of `x`, or a raise when `x` has none. Equal values
   (under `rt.eq/k-eqv`) always produce equal keys; the converse is NOT promised
   — a key collision is not equality, so a lookup MUST still compare values.
   Metadata is ignored everywhere, including the `{:meta form m}` wrapper, which
   keys as its `form`."
  [x]
  (let [kd (kind-kind x)]
    (cond
      (ec.core.compare/equivalent? kd :nil) (tuple2 :nil nil)
      (ec.core.compare/equivalent? kd :bool) (tuple2 :bool x)
      (ec.core.compare/equivalent? kd :atom) (tuple2 :atom (ec.data.codec/atom-to-string x :utf8))
      (ec.core.compare/equivalent? kd :text) (tuple2 :text x)
      (ec.core.compare/equivalent? kd :symbol) (tuple2 :symbol (ec.core.collections.tuple/element-at-1 2 x))
      (ec.core.compare/equivalent? kd :int) (key-num-key x)
      (ec.core.compare/equivalent? kd :float) (key-num-key x)
      (ec.core.compare/equivalent? kd :decimal) (key-num-key x)
      (ec.core.compare/equivalent? kd :meta) (semantic-key (ec.core.collections.tuple/element-at-1 2 x))
      (ec.core.compare/equivalent? kd :list) (tuple2 :seq (key-list x))
      (ec.core.compare/equivalent? kd :vector)
      (tuple2 :seq (key-list (BeamLisp.Vector/to_list x)))
      (ec.core.compare/equivalent? kd :tuple)
      (tuple3 :tuple (ec.core.collections.tuple/size x) (key-list (ec.core.collections.tuple/to-list x)))
      (ec.core.compare/equivalent? kd :set)
      (tuple2 :set (sort-keys (key-list (BeamLisp.Set/to_list x))))
      (ec.core.compare/equivalent? kd :sorted-set)
      (tuple2 :set (sort-keys (key-list (BeamLisp.Sorted/set_to_list x))))
      (ec.core.compare/equivalent? kd :map)
      (tuple2 :map (sort-keys (entry-keys (map-pairs x))))
      (ec.core.compare/equivalent? kd :sorted-map)
      (tuple2 :map (sort-keys (entry-keys (BeamLisp.Sorted/map_to_list x))))
      (ec.core.compare/equivalent? kd :record)
      (let [mod (ec.core.collections.map/lookup :__struct__ x)]
        (tuple3 :record mod (sort-keys (field-keys (map-pairs x)))))
      (ec.core.compare/equivalent? kd :lazy) (key-refuse x :lazy-sequence)
      (ec.core.compare/equivalent? kd :fn) (key-refuse x :runtime-identity)
      (ec.core.compare/equivalent? kd :blfn) (key-refuse x :runtime-identity)
      (ec.core.compare/equivalent? kd :remote) (key-refuse x :runtime-identity)
      (ec.core.compare/equivalent? kd :pid) (key-refuse x :runtime-identity)
      (ec.core.compare/equivalent? kd :port) (key-refuse x :runtime-identity)
      (ec.core.compare/equivalent? kd :ref) (key-refuse x :runtime-identity)
      (ec.core.compare/equivalent? kd :reduced) (key-refuse x :runtime-identity)
      :else (key-refuse x :opaque))))

(defn semantic-hash
  "A hash of the semantic key, equal for equal values. It never establishes
   equality: two keys can collide, so a lookup must still compare the values."
  [x]
  (ec.core.functions/apply :ec.io.crypto :term-hash (raw-cons (semantic-key x) (empty-list))))

(defn portable?
  "True when `semantic-key` can be computed for `x` — and, because projection
   recurses, for everything nested inside it."
  [x]
  (try
    (do (semantic-key x) true)
    (catch _e false)))


;; ════ rt.lazy ══════════════════════════════════════════════════════════════════
; rt/lazy.bl — lazy sequences and infinite iterators.
;
; Laziness is an OBSERVABLE property: a `map` must not realize its input, and
; must not lose it when something else does. `doall` FORCES and returns its
; argument; `dorun` forces and discards (returns nil). The representations are
; `BeamLisp.LazySeq` (built with `LazySeq.new/1` or `LazySeq.chain/2`) and
; ordinary lists with a lazy tail (what `cons x lazy` yields).
;
; CHUNKING: several operations batch elements into chunks (up to `chunk_size`)
; before wrapping the tail in a new thunk, so a consumer that stops early never
; realizes more than one chunk past the point it stopped. This is the shape
; `lib/beam_lisp/rt.ex`'s `lazy_map`, `lazy_filter` and `take_while_seg` use.










;; ── small list constructors ───────────────────────────────────────────────
(defn- lazy-one [x] (raw-cons x ()))
(defn- lazy-two [a b] (raw-cons a (raw-cons b ())))

;; ── invoke: call a function with arguments ────────────────────────────────
(defn- lazy-invoke
  "Apply `f` to the given arguments. Fast path: a raw Erlang fun. Fallback: the
   runtime's call-shape dispatcher, for BL multi-arity fns and other callables."
  [f args]
  (cond
    (ec.core.types/fn? f) (do (source-invocation! f args) (ec.core.functions/apply f args))
    :else (call-invoke f args)))

(defn invoke1
  "Call a single argument. A native unary function needs no argument list,
   and its argument still passes the Source invocation gate."
  [f x]
  (cond
    (ec.core.types/fn? f 1) (do (source-invocation1! f x) (f x))
    :else (lazy-invoke f (raw-cons x ()))))

;; ── seqable: coerce a collection to a seqable form ────────────────────────
(defn- seqable
  "RT's `seqable/1`: the form the lazy walkers (map, filter, …) consume. A set
   and the ordered collections iterate their MEMBERS in order, a record its
   public entries; everything else passes through to `LazySeq.input`. The port
   first returned `x` unchanged, so `(map f sorted-set)` walked the struct and
   died in `hd` — found by the suite (sorted_test, examples/sorted.ec)."
  [x]
  (let [kd (kind-kind x)]
    (cond
      (ec.core.compare/equivalent? kd :nil) ()
      (ec.core.compare/equivalent? kd :set) (BeamLisp.Set/to_list x)
      (ec.core.compare/equivalent? kd :sorted-set) (BeamLisp.Sorted/set_to_list x)
      (ec.core.compare/equivalent? kd :sorted-map) (sorted-entries x)
      (ec.core.compare/equivalent? kd :record) (record-entries x)
      ;; A plain map or a string is realised to its entries/graphemes ONCE, so
      ;; `LazySeq/input` makes a native cursor of it. Left as itself, the first
      ;; force turned it into a heap list and every chunk cell captured (and
      ;; copied) the whole remaining list: O(n²/32).
      ;; A map's elements are its `[k v]` entry vectors, what `mapv` and `seq`
      ;; see (tests/bl/leaf_cost_test.bl).
      (ec.core.compare/equivalent? kd :map) (map-entries x)
      (ec.core.compare/equivalent? kd :text) (BeamLisp.LazySeq/to_list x)
      :else x)))

;; ── map: apply f to each element, lazily ───────────────────────────────────
(declare map-chunk lazy-map)

(defn lazy--map [f coll]
  "Map `f` over a collection lazily. The result is a lazy seq that applies `f`
   to each element as it is consumed; forcing only the prefix that is demanded."
  (lazy-map (BeamLisp.LazySeq/share_callback (call-prepare-callback f 1))
            (BeamLisp.LazySeq/input (seqable coll))))

(defn- lazy-map [f coll]
  ; The fold recipe folds the SOURCE (a cursor or list, not a memo cell), so a
  ; `count`/`reduce`/`vec` over the result pays one `f` call per element and no
  ; cell — which is what removes the captured-environment cost from the env
  ; bench rows. Forcing still goes through `BeamLisp.LazySeq/cell`, so laziness
  ; and the chunked shape are untouched.
  (BeamLisp.LazySeq/new
    (fn []
      (let [cell (BeamLisp.LazySeq/cell coll)]
        (cond
          (ec.core.compare/equivalent? nil cell) nil
          :else
          (let [h (ec.core.collections.seq/first cell)
                t (ec.core.collections.seq/rest cell)
                f-h (invoke1 f h)
                chunk-size (BeamLisp.LazySeq/chunk_size)
                result (map-chunk f (raw-cons f-h ()) t (ec.core.numbers/- chunk-size 1))]
            (let [acc (ec.core.collections.tuple/element-at-1 1 result)
                  rest (ec.core.collections.tuple/element-at-1 2 result)]
              (cond
                (ec.core.compare/equivalent? nil rest) (lists/reverse acc)
                :else (lists/reverse acc
                         (lazy-map f rest))))))))
    (fn [rf init]
      (lazy-reduce-source
        (fn [acc x] (rf acc (invoke1 f x)))
        init
        coll))))

(defn- map-chunk [f acc coll n]
  "Collect up to n elements from coll, applying f to each, accumulating in
   REVERSE. Returns [reversed-accumulator rest]; rest is nil when the input
   ran out. The caller finishes the chunk ONCE (see `lazy-map`):
   `lists/reverse/1` for an exhausted chunk, `lists/reverse/2` onto the tail
   node for a continuing one, so an emitted element is consed once instead of
   twice."
  (cond
    (ec.core.compare/equivalent? n 0) (tuple2 acc coll)
    :else
    (let [cell (BeamLisp.LazySeq/cell coll)]
      (cond
        (ec.core.compare/equivalent? nil cell) (tuple2 acc nil)
        :else
        (let [h (ec.core.collections.seq/first cell)
              t (ec.core.collections.seq/rest cell)
              f-h (invoke1 f h)]
          (map-chunk f (raw-cons f-h acc) t (ec.core.numbers/- n 1)))))))

;; ── map-multi: map over multiple collections ───────────────────────────────
(declare lazy-multi-map)

(defn lazy-map-multi [f c1 rest-colls]
  "Map `f` over multiple collections, stopping when the shortest ends.
   Applies `f` to one element from each collection."
  (let [wrapped (lists/map (fn [c] (BeamLisp.LazySeq/input c))
                         (raw-cons c1 rest-colls))]
    (lazy-multi-map (BeamLisp.LazySeq/share_callback f) wrapped)))

(defn- lazy-multi-map [f colls]
  (BeamLisp.LazySeq/new
    (fn []
      (let [seqs (lists/map (fn [seq]
                            (cond
                              (ec.core.types/map? seq)
                              (cond
                                (ec.core.collections.map/has-key? :"__struct__" seq)
                                (BeamLisp.LazySeq/cell seq)
                                :else (k-seq seq))
                              :else (k-seq seq)))
                          colls)]
        (cond
          (lists/any (fn [seq] (ec.core.compare/equivalent? nil seq)) seqs)
          nil
          :else
          (let [args (lists/map (fn [seq] (ec.core.collections.seq/first seq)) seqs)]
            (raw-cons (lazy-invoke f args)
              (lazy-multi-map f
                (lists/map (fn [seq] (ec.core.collections.seq/rest seq)) seqs)))))))
      ; Lockstep through the sources' CELLS — `LazySeq.cell` is the one
      ; accessor that understands a SeqCursor, a list, a vector and a lazy node
      ; alike — so the result folds without ever forming a cell of its own. The
      ; fold stops at the shortest source, as the seq walk does.
      (fn [rf init]
        (loop [acc init ss colls]
          (let [cells (lists/map (fn [s] (BeamLisp.LazySeq/cell s)) ss)]
            (cond
              (lists/any (fn [c] (ec.core.compare/equivalent? c nil)) cells) acc
              :else
              (let [args (lists/map (fn [c] (ec.core.collections.seq/first c)) cells)
                    acc2 (rf acc (lazy-invoke f args))]
                (cond
                  (reduce-reduced? acc2) acc2
                  :else (recur acc2 (lists/map (fn [c] (ec.core.collections.seq/rest c)) cells))))))))))

;; ── filter: select elements matching a predicate ──────────────────────────
(declare filter-chunk lazy-filter-realise lazy-filter*)

(defn lazy-filter [pred coll]
  "Filter `coll` with `pred`, lazily. Returns a lazy seq of elements for which
   `pred` returns a truthy value."
  (lazy-filter* (BeamLisp.LazySeq/share_callback (call-prepare-callback pred 1))
                (BeamLisp.LazySeq/input (seqable coll))))

(defn- lazy-filter* [pred coll]
  (let [coll (BeamLisp.LazySeq/input coll)]
    (BeamLisp.LazySeq/new
      (fn [] (lazy-filter-realise pred coll))
      ; The fold keeps only matching elements, so the source's cells never form.
      (fn [rf init]
        (lazy-reduce-source
          (fn [acc x]
            (cond
              (invoke1 pred x) (rf acc x)
              :else acc))
          init
          coll)))))

(defn- lazy-filter-realise [pred coll]
  "One cell of `filter`: scan up to `chunk_size` INPUTS (never 'until 32
   matches' — a sparse predicate over an infinite coll must still seal a
   chunk), looping in place past an all-reject scan so no cell is empty.

   `filter-chunk` hands back a REVERSED accumulator; the chunk is finished
   ONCE here — `lists/reverse/1` when the input ran out, `lists/reverse/2`
   onto the tail node otherwise. An all-reject scan (empty accumulator) keeps
   scanning IN PLACE rather than publishing an empty chunk, and so never
   allocates the tail until a matching element exists."
  (let [r (filter-chunk pred () coll (BeamLisp.LazySeq/chunk_size))
        acc (ec.core.collections.tuple/element-at-1 1 r)
        rest (ec.core.collections.tuple/element-at-1 2 r)]
    (cond
      (ec.core.compare/equivalent? nil rest) (lists/reverse acc)
      (ec.core.compare/equivalent? () acc) (lazy-filter-realise pred rest)
      :else (lists/reverse acc
               (lazy-filter* pred rest)))))

(defn- filter-chunk [pred acc coll n]
  "Scan up to n INPUT elements, keeping those matching pred (accumulated in
   REVERSE). Returns {reversed-accumulator rest}; rest is nil when the input ran
   out. The caller finishes the chunk once (see `lazy-filter-realise`) and NEVER
   reverses an empty accumulator onto a tail."
  (cond
    (ec.core.compare/equivalent? n 0) (tuple2 acc coll)
    :else
    (let [cell (BeamLisp.LazySeq/cell coll)]
      (cond
        (ec.core.compare/equivalent? nil cell) (tuple2 acc nil)
        :else
        (let [h (ec.core.collections.seq/first cell)]
          (filter-chunk pred
                        (cond (invoke1 pred h) (raw-cons h acc) :else acc)
                        (ec.core.collections.seq/rest cell) (ec.core.numbers/- n 1)))))))

;; ── filter-xform: transducer version of filter ─────────────────────────────
(defn lazy-filter-xform [pred]
  "Transducer arity of filter. Returns a function that wraps a reducing function."
  (fn [rf]
    (call-multi-fn
      (maps/put 0 (fn [] (lazy-invoke rf ()))
              (maps/put 1 (fn [result] (lazy-invoke rf (lazy-one result)))
                (maps/put 2 (fn [result input]
                              (cond
                                (lazy-invoke pred (lazy-one input))
                                (lazy-invoke rf (lazy-two result input))
                                :else result))
                  (maps/new)))))))

;; ── map-xform: transducer version of map ───────────────────────────────────
(defn lazy-map-xform [f]
  "Transducer arity of map. Returns a function that wraps a reducing function."
  (fn [rf]
    (call-multi-fn
      (maps/put 0 (fn [] (lazy-invoke rf ()))
              (maps/put 1 (fn [result] (lazy-invoke rf (lazy-one result)))
                (maps/put 2 (fn [result input]
                              (lazy-invoke rf (lazy-two result (lazy-invoke f (lazy-one input)))))
                  (maps/new)))))))

;; ── take-xform: transducer that takes first n elements ──────────────────────
(defn lazy-take-xform [n]
  "Transducer that passes through the first n inputs, then stops."
  (fn [rf]
    (let [nv (BeamLisp.Refs/volatile n)]
      (call-multi-fn
        (maps/put 0 (fn [] (lazy-invoke rf ()))
                (maps/put 1 (fn [result] (lazy-invoke rf (lazy-one result)))
                  (maps/put 2 (fn [result input]
                                (let [cur (BeamLisp.Refs/deref nv)
                                      _ (BeamLisp.Refs/vreset! nv (ec.core.numbers/- cur 1))]
                                  (cond
                                    (ec.core.compare/> cur 0) (lazy-invoke rf (lazy-two result input))
                                    :else result)))
                    (maps/new))))))))

;; ── take-while: lazy seq of leading elements matching predicate ────────────
(declare take-while-build take-while-seg)

(defn lazy-take-while [pred coll]
  "Lazy seq of leading elements from coll for which pred is truthy. Stops at
   the first falsy pred result."
  (let [pred (BeamLisp.LazySeq/share_callback pred)
        input (BeamLisp.LazySeq/input (seqable coll))]
    (BeamLisp.LazySeq/new
      (fn [] (take-while-seg pred input))
      ; The fold BOUNDS an infinite source: on the first falsy pred it wraps
      ; the accumulator in a Reduced, which stops the source fold at that
      ; element — no further element is read. The wrapper is peeled by the
      ; caller, so the fold's value is the ordinary accumulator.
      (fn [rf init]
        (lazy-reduce-source
          (fn [acc x]
            (cond
              (lazy-invoke pred (lazy-one x)) (rf acc x)
              :else (reduce-reduced acc)))
          init
          input)))))

(defn- take-while-seg [pred coll]
  "Chunked version that collects up to chunk_size consecutive matching elements."
  (let [chunk-size (BeamLisp.LazySeq/chunk_size)
        result (take-while-build pred coll () chunk-size)]
    (cond
      (ec.core.compare/equivalent? :empty result) nil
      :else
      (let [elems (ec.core.collections.tuple/element-at-1 1 result)
            rest (ec.core.collections.tuple/element-at-1 2 result)]
        (cond
          (ec.core.compare/equivalent? nil rest) elems
          :else (BeamLisp.LazySeq/chain elems
                   (fn [] (take-while-seg pred rest))))))))

(defn- take-while-build [pred coll acc n]
  "Build a chunk of matching elements. Returns :empty, or [elements rest]."
  (cond
    (ec.core.compare/equivalent? n 0)
    (cond
      (ec.core.compare/equivalent? acc ()) :empty
      :else (tuple2 (lists/reverse acc) coll))
    :else
    (let [cell (BeamLisp.LazySeq/cell coll)]
      (cond
        (ec.core.compare/equivalent? nil cell)
        (cond
          (ec.core.compare/equivalent? acc ()) :empty
          :else (tuple2 (lists/reverse acc) nil))
        :else
        (let [h (ec.core.collections.seq/first cell)
              t (ec.core.collections.seq/rest cell)]
          (cond
            (lazy-invoke pred (lazy-one h))
            (take-while-build pred t (raw-cons h acc) (ec.core.numbers/- n 1))
            :else
            (cond
              (ec.core.compare/equivalent? acc ()) :empty
              :else (tuple2 (lists/reverse acc) nil))))))))

;; ── drop-while: drop elements while predicate is truthy ──────────────────────
(declare drop-while-skip)

(defn lazy-drop-while [pred coll]
  "Lazy seq with leading elements removed where pred is truthy. Returns the
   first element where pred is falsy and everything after it."
  (let [pred (BeamLisp.LazySeq/share_callback pred)
        input (BeamLisp.LazySeq/input (seqable coll))]
    (BeamLisp.LazySeq/new
      (fn [] (drop-while-skip pred input))
      ; One volatile carries the phase: while dropping, a matching element is
      ; skipped without touching the accumulator; the first miss flips the
      ; phase and every element after it is folded. The pred runs once per
      ; element in order, as the cell walk does.
      (fn [rf init]
        (let [dropping (BeamLisp.Refs/volatile true)]
          (lazy-reduce-source
            (fn [acc x]
              (cond
                (BeamLisp.Refs/deref dropping)
                (cond
                  (lazy-invoke pred (lazy-one x)) acc
                  :else (do (BeamLisp.Refs/vreset! dropping false) (rf acc x)))
                :else (rf acc x)))
            init
            input))))))

(defn- drop-while-skip [pred coll]
  "Skip leading elements while pred is truthy, returning the rest."
  (let [cell (BeamLisp.LazySeq/cell coll)]
    (cond
      (ec.core.compare/equivalent? nil cell) nil
      :else
      (let [h (ec.core.collections.seq/first cell)
            t (ec.core.collections.seq/rest cell)]
        (cond
          (lazy-invoke pred (lazy-one h))
          (drop-while-skip pred t)
          :else (raw-cons h t))))))

;; ── range: infinite or bounded integer sequence ──────────────────────────
(declare range-chunk range-build)

(defn lazy-range
  ([] (lazy-range 0 nil))
  ([end_] (lazy-range 0 end_))
  ([start end_]
   (BeamLisp.LazySeq/new
     (fn [] (range-chunk start end_))
     ; A generator's fold is a plain counter loop — no source to walk, no cell
     ; to publish. `end_` nil is the infinite range, bounded only by a consumer
     ; step that returns a Reduced.
     (fn [rf init]
       (loop [i start acc init]
         (cond
           (ec.core.compare/and (ec.core.compare/equivalent? false (ec.core.compare/equivalent? end_ nil)) (ec.core.compare/>= i end_)) acc
           :else
           (let [acc2 (rf acc i)]
             (cond
               (reduce-reduced? acc2) acc2
               :else (recur (ec.core.numbers/+ i 1) acc2)))))))))

(defn- range-chunk [start end_]
  "Build one chunk of integers (up to chunk_size) with a lazy tail if not
   exhausted. `range-build` hands back a REVERSED accumulator; the chunk is
   finished ONCE here — `lists/reverse/1` when the range ran out,
   `lists/reverse/2` onto the tail node for a continuing chunk."
  (cond
    (ec.core.compare/and (ec.core.compare/equivalent? false (ec.core.compare/equivalent? end_ nil)) (ec.core.compare/>= start end_))
    nil
    :else
    (let [chunk-size (BeamLisp.LazySeq/chunk_size)
          result (range-build start end_ () chunk-size)]
      (let [acc (ec.core.collections.tuple/element-at-1 1 result)
            next (ec.core.collections.tuple/element-at-1 2 result)]
        (cond
          (ec.core.compare/equivalent? nil next) (lists/reverse acc)
          :else (lists/reverse acc
                   (BeamLisp.LazySeq/new (fn [] (range-chunk next end_)))))))))

(defn- range-build [i end_ acc n]
  "Accumulate integers from i until end_ or chunk is full, in REVERSE. Returns
   [reversed-accumulator next]."
  (cond
    (ec.core.compare/equivalent? n 0) (tuple2 acc i)
    :else
    (cond
      (ec.core.compare/and (ec.core.compare/equivalent? false (ec.core.compare/equivalent? end_ nil)) (ec.core.compare/>= i end_))
      (tuple2 acc nil)
      :else
      (range-build (ec.core.numbers/+ i 1) end_ (raw-cons i acc) (ec.core.numbers/- n 1)))))

;; ── iterate: infinite sequence x, (f x), (f (f x)), ... ───────────────────
(declare iterate-from)

(defn lazy-iterate [f x]
  "Infinite lazy seq starting with x, then (f x), (f (f x)), etc."
  (let [f (BeamLisp.LazySeq/share_callback f)]
  (BeamLisp.LazySeq/new
    (fn [] (iterate-from f x))
    ; The generator's fold applies f in the same order the cell walk does, so
    ; the elements agree; an infinite seq is bounded only by a consumer step
    ; returning a Reduced.
    (fn [rf init]
      (loop [x x acc init]
        (let [acc2 (rf acc x)]
          (cond
            (reduce-reduced? acc2) acc2
            :else (recur (lazy-invoke f (lazy-one x)) acc2))))))))

(defn- iterate-from [f x]
  "Generate the next element: x, then tail is the infinite iteration of f."
  (raw-cons x
    (BeamLisp.LazySeq/new
      (fn [] (iterate-from f (lazy-invoke f (lazy-one x)))))))

;; ── repeat: infinite or bounded repetition ──────────────────────────────────
(declare repeat-from)

(defn lazy-repeat
  ([x] (BeamLisp.LazySeq/new
         (fn [] (repeat-from x))
         (fn [rf init]
           (loop [acc init]
             (let [acc2 (rf acc x)]
               (cond
                 (reduce-reduced? acc2) acc2
                 :else (recur acc2)))))))
  ([n x] (lists/duplicate (ec.core.numbers/max n 0) x)))

(defn- repeat-from [x]
  "Generate an infinite repetition of x, one chunk of `chunk_size` copies per
   memo cell (it was one cell per element: a memo create and a copy of `x`
   for each)."
  (BeamLisp.LazySeq/chain (lists/duplicate (BeamLisp.LazySeq/chunk_size) x)
                          (fn [] (repeat-from x))))

;; ── cycle: repeat a collection forever ─────────────────────────────────────
(declare cycle-from)

(defn lazy-cycle [coll]
  "Infinite lazy seq repeating the elements of coll forever. Returns nil
   (empty seq) if coll is empty."
  (let [input (BeamLisp.LazySeq/input coll)]
    (let [cell (BeamLisp.LazySeq/cell input)]
      (cond
        (ec.core.compare/equivalent? nil cell) nil
        :else (BeamLisp.LazySeq/new
                (fn [] (cycle-from input input))
                ; Re-walk the source for each lap until the consumer halts. The
                ; source is immutable (a cursor or list) or a memoised lazy seq,
                ; so a later lap replays it; a halt returns the Reduced as-is
                ; for the caller to peel.
                (fn [rf init]
                  (loop [acc init]
                    (let [acc2 (lazy-fold-source rf acc input)]
                      (cond
                        (reduce-reduced? acc2) acc2
                        :else (recur acc2))))))))))

(defn- cycle-from [current original]
  "One chunk of the cycle: up to `chunk_size` elements from `current`,
   restarting at `original` (non-empty, checked by `lazy-cycle`) when it ends,
   then the next chunk. It was one memo cell per element."
  (loop [cur current n (BeamLisp.LazySeq/chunk_size) acc ()]
    (cond
      (ec.core.compare/equivalent? n 0) (BeamLisp.LazySeq/chain (lists/reverse acc) (fn [] (cycle-from cur original)))
      :else
      (let [cell (BeamLisp.LazySeq/cell cur)]
        (cond
          (ec.core.compare/equivalent? nil cell) (recur original n acc)
          :else (recur (ec.core.collections.seq/rest cell) (ec.core.numbers/- n 1) (raw-cons (ec.core.collections.seq/first cell) acc)))))))

;; ── doall: force a lazy seq and return it ────────────────────────────────
(defn lazy-doall [x]
  "Force a lazy seq to completion and return it. Improper lists (lazy tail)
   are realized to proper lists. Non-lazy values are returned unchanged."
  (cond
    (ec.core.types/map? x)
    (cond
      (ec.core.compare/equivalent? (maps/get :"__struct__" x nil)
        :"Elixir.BeamLisp.LazySeq")
      (BeamLisp.LazySeq/to_list x)
      :else x)
    (ec.core.types/list? x)
    (cond
      (is-improper? x)
      (BeamLisp.LazySeq/to_list x)
      :else x)
    :else x))

(defn- is-improper? [xs]
  "Check if xs is an improper list (ends in a LazySeq, not nil or [])."
  (cond
    (ec.core.types/list? xs)
    (cond
      (ec.core.compare/equivalent? () xs) false
      :else
      (let [t (ec.core.collections.seq/rest xs)]
        (is-improper-tail? t)))
    :else false))

(defn- is-improper-tail? [tail]
  "Check if tail is a LazySeq (improper) or a proper list terminator."
  (cond
    (ec.core.compare/equivalent? nil tail) false
    (ec.core.compare/equivalent? () tail) false
    (ec.core.types/map? tail)
    (cond
      (ec.core.compare/equivalent? (maps/get :"__struct__" tail nil)
        :"Elixir.BeamLisp.LazySeq")
      true
      :else false)
    (ec.core.types/list? tail)
    (is-improper-tail? (ec.core.collections.seq/rest tail))
    :else false))

;; ── dorun: force a lazy seq for side effects ───────────────────────────────
(defn lazy-dorun [x]
  "Force a lazy seq for side effects only, returning nil. Only lazy seqs are
   forced; other values return nil unchanged."
  (cond
    (ec.core.types/map? x)
    (cond
      (ec.core.compare/equivalent? (maps/get :"__struct__" x nil)
        :"Elixir.BeamLisp.LazySeq")
      (do (BeamLisp.LazySeq/run x) nil)
      :else nil)
    :else nil))

;; ── subseq: subsequence of a sorted collection ──────────────────────────────
(defn lazy-subseq [coll start stop]
  "Ascending-order subsequence of coll from start to stop (both inclusive for
   keys >= start and < stop). Works on sorted maps and sets."
  (range-seq coll start stop :asc))

;; ── rsubseq: descending subsequence ────────────────────────────────────────
(defn lazy-rsubseq [coll start stop]
  "Descending-order subsequence of coll from start to stop."
  (range-seq coll start stop :desc))

;; ── range-seq: backing implementation for subseq / rsubseq ────────────────
(defn- range-seq [coll start stop dir]
  "Extract a subsequence from a sorted collection. Uses nil as unbounded marker."
  (let [lo (cond (ec.core.compare/equivalent? start nil) :unbounded :else (tuple2 :bound start))
        hi (cond (ec.core.compare/equivalent? stop nil) :unbounded :else (tuple2 :bound stop))
        entries (cond
                  (ec.core.compare/equivalent? dir :asc)
                  (ec.core.functions/apply :"Elixir.BeamLisp.Sorted"
                    ;; `subseq_entries/3` takes the two bounds as SEPARATE
                    ;; arguments. Packing them into one tuple made this a
                    ;; two-argument call to a three-arity function, so every
                    ;; `subseq` on an ordered collection raised
                    ;; FunctionClauseError — and nothing saw it, because the
                    ;; differential matrix had no ordered collection in it.
                    :subseq_entries `(~coll ~lo ~hi))
                  :else
                  (ec.core.functions/apply :"Elixir.BeamLisp.Sorted"
                    :rsubseq_entries `(~coll ~lo ~hi)))]
    (let [struct (maps/get :"__struct__" coll nil)]
      (cond
        (ec.core.compare/equivalent? struct :"Elixir.BeamLisp.Sorted.SortedSet")
        (lists/map (fn [e] (ec.core.collections.tuple/element-at-1 1 e)) entries)
        (ec.core.compare/equivalent? struct :"Elixir.BeamLisp.Sorted.SortedMap")
        (lists/map (fn [e]
                  (let [k (ec.core.collections.tuple/element-at-1 1 e) v (ec.core.collections.tuple/element-at-1 2 e)]
                    (BeamLisp.Vector/new (raw-cons k (raw-cons v ())))))
            entries)
        :else entries))))

;; ── tree-seq: depth-first traversal of a tree ──────────────────────────────
(defn lazy-tree-seq [branch? children root]
  "Depth-first traversal: yields root, then each subtree reachable through
   children. Uses branch? to decide if a node has children. Realized eagerly."
  ; One explicit stack of pending nodes, so the walk is O(n). The recursive
  ; `flatmap` it replaced appended every subtree's list at each level:
  ; O(n · depth). Callbacks are called in the same preorder as before.
  (let [branch? (call-prepare-callback branch? 1)
        children (call-prepare-callback children 1)]
    (loop [stack (lazy-one root) acc ()]
      (cond
        (ec.core.compare/equivalent? stack ()) (lists/reverse acc)
        :else
        (let [node (ec.core.collections.seq/first stack)
              more (ec.core.collections.seq/rest stack)]
          (cond
            (invoke1 branch? node)
            (recur (ec.core.collections.seq/append (k-to-list (seqable (invoke1 children node))) more)
                   (raw-cons node acc))
            :else (recur more (raw-cons node acc))))))))

;; ── concat: one lazy seq from a list of collections ────────────────────────
;
; Laziness here is the CONTRACT, not a nicety: `(concat (list 1 2) (range))`
; must yield 1 and 2 without forcing the infinite tail, and entering a source
; only when the previous one runs out is what makes that true.
;
; This replaced a forwarder to `BeamLisp.Ns.Rt/concat` — a call into the module the
; cutover deletes, which the differential gate could not see because a
; forwarder ANSWERS CORRECTLY right up until the flip. RT's version is chunked
; (up to 32 elements from ONE source per chunk, the remaining sources held in a
; native cursor), which is an answer to a quadratic-tail problem and not to a
; semantic one. A slow-but-right concat can be measured against the host's; a
; fast-but-wrong one cannot.


(declare concat-chunk)

(defn- concat-next-seq
  "The next NON-EMPTY input from the cursor as `{cell cursor'}`, or nil when
   every input is spent. An empty input (nil, [], an exhausted lazy seq) is
   skipped here, so a chunk never ends merely because the next input is empty."
  [cursor]
  (loop [cursor cursor]
    (let [cell (BeamLisp.SeqCursor/cell cursor)]
      (cond
        (ec.core.compare/equivalent? cell nil) nil
        :else
          (let [s (ec.core.collections.seq/first cell)
                rest (ec.core.collections.seq/rest cell)
                c (BeamLisp.LazySeq/cell s)]
            (cond (ec.core.compare/equivalent? c nil) (recur rest)
                  :else (tuple2 c rest)))))))

(defn- concat-pull
  "Drain up to `n` elements into `acc` (reversed). An exhausted `cur` ENDS the
   chunk at the input boundary; `cur` = nil takes the next input from the
   cursor. → `{elems cur cursor}`, or :empty when nothing at all remains."
  [cur cursor n acc]
  (loop [cur cur cursor cursor n n acc acc]
    (cond
      (ec.core.compare/equivalent? n 0) (tuple3 (lists/reverse acc) cur cursor)
      (ec.core.compare/equivalent? cur nil)
        (let [nx (concat-next-seq cursor)]
          (cond
            (ec.core.compare/equivalent? nx nil) (cond (ec.core.compare/equivalent? acc ()) :empty
                                     :else (tuple3 (lists/reverse acc) nil cursor))
            :else (let [c (ec.core.collections.tuple/element-at-1 1 nx)]
                    (recur (ec.core.collections.seq/rest c) (ec.core.collections.tuple/element-at-1 2 nx) (ec.core.numbers/- n 1) (raw-cons (ec.core.collections.seq/first c) acc)))))
      :else
        (let [c (BeamLisp.LazySeq/cell cur)]
          (cond
            (ec.core.compare/equivalent? c nil) (tuple3 (lists/reverse acc) nil cursor)
            :else (recur (ec.core.collections.seq/rest c) cursor (ec.core.numbers/- n 1) (raw-cons (ec.core.collections.seq/first c) acc)))))))

(defn- concat-chunk
  "RT's `concat_chunk/2`: ONE lazy node per CHUNK of up to `chunk_size`
   elements, not one per element. The port first built a node per element —
   a memo cell each — and `(count (mapcat (fn [x] [x]) (range 8000)))` went
   from linear to quadratic: 559 ms at 1000, 2366 ms at 2000, and the
   linearity test timed out at 8000."
  [cur cursor]
  (let [r (concat-pull cur cursor (BeamLisp.LazySeq/chunk_size) ())]
    (cond
      (ec.core.compare/equivalent? r :empty) nil
      :else
        (let [elems (ec.core.collections.tuple/element-at-1 1 r)
              cur2 (ec.core.collections.tuple/element-at-1 2 r)
              cursor2 (ec.core.collections.tuple/element-at-1 3 r)]
          (cond
            ; an EMPTY chunk with inputs left: the previous input ended exactly
            ; on a chunk boundary — advance, never end the seq here
            (and (ec.core.compare/equivalent? elems ()) (ec.core.compare/equivalent? cur2 nil)) (concat-chunk nil cursor2)
            (and (ec.core.compare/equivalent? cur2 nil) (ec.core.compare/equivalent? nil (BeamLisp.SeqCursor/cell cursor2))) elems
            :else (BeamLisp.LazySeq/chain elems (fn [] (concat-chunk cur2 cursor2))))))))

(defn lazy-concat
  "Concatenate a list of collections into one lazy seq — RT's `concat/1`: each
   input through `LazySeq.input`, all of them behind one `SeqCursor`."
  [seqs]
  (let [inputs (lists/map (fn [x] (BeamLisp.LazySeq/input x)) (k-to-list seqs))
        cursor (BeamLisp.SeqCursor/new inputs)]
    (BeamLisp.LazySeq/new
      (fn [] (concat-chunk nil cursor))
      ; Fold each input in order, stopping the whole concat when the consumer's
      ; step halts: the raw source fold returns the Reduced, so the next input
      ; is never entered.
      (fn [rf init]
        (loop [acc init ss inputs]
          (cond
            (empty-list? ss) acc
            :else
            (let [acc2 (lazy-fold-source rf acc (ec.core.collections.seq/first ss))]
              (cond
                (reduce-reduced? acc2) acc2
                :else (recur acc2 (ec.core.collections.seq/rest ss))))))))))

;; ── cat: one lazy seq from a (lazy) seq of collections ─────────────────────
; `concat`'s chunking with the inputs themselves a seq, walked lazily, so
; `mapcat` over an infinite or huge coll enters an input only when the one
; before it runs out. `(apply concat (map f coll))` realised every `(f x)`
; before yielding anything, and never returned over `(range)`.

(declare cat-chunk)

(defn- cat-next
  "The next NON-EMPTY input of `outer` as `{cell outer'}`, or nil."
  [outer]
  (loop [outer outer]
    (let [oc (BeamLisp.LazySeq/cell outer)]
      (cond
        (ec.core.compare/equivalent? oc nil) nil
        :else
        (let [c (BeamLisp.LazySeq/cell (BeamLisp.LazySeq/input (ec.core.collections.seq/first oc)))]
          (cond (ec.core.compare/equivalent? c nil) (recur (ec.core.collections.seq/rest oc))
                :else (tuple2 c (ec.core.collections.seq/rest oc))))))))

(defn- cat-chunk
  "Up to `chunk_size` elements per memo cell, crossing input boundaries."
  [cur outer]
  (loop [cur cur outer outer n (BeamLisp.LazySeq/chunk_size) acc ()]
    (cond
      (ec.core.compare/equivalent? n 0) (BeamLisp.LazySeq/chain (lists/reverse acc) (fn [] (cat-chunk cur outer)))
      (ec.core.compare/equivalent? cur nil)
        (let [nx (cat-next outer)]
          (cond
            (ec.core.compare/equivalent? nx nil) (cond (ec.core.compare/equivalent? acc ()) nil :else (lists/reverse acc))
            :else (let [c (ec.core.collections.tuple/element-at-1 1 nx)]
                    (recur (ec.core.collections.seq/rest c) (ec.core.collections.tuple/element-at-1 2 nx) (ec.core.numbers/- n 1) (raw-cons (ec.core.collections.seq/first c) acc)))))
      :else
        (let [c (BeamLisp.LazySeq/cell cur)]
          (cond
            (ec.core.compare/equivalent? c nil) (recur nil outer n acc)
            :else (recur (ec.core.collections.seq/rest c) outer (ec.core.numbers/- n 1) (raw-cons (ec.core.collections.seq/first c) acc)))))))

(defn lazy-cat
  "A lazy seq of every element of every collection in the seq `outer`."
  [outer]
  (BeamLisp.LazySeq/new
    (fn [] (cat-chunk nil outer))
    ; Fold each input in turn; a halt inside one stops the outer fold too.
    (fn [rf init]
      (lazy-fold-source
        (fn [acc s] (lazy-fold-source rf acc (BeamLisp.LazySeq/input s)))
        init outer))))


;; ════ rt.num ═══════════════════════════════════════════════════════════════════
; rt/num.bl — numeric operations and predicates.
;
; Numbers include integers, floats, and Decimals. The predicates here handle
; totality: they answer a boolean on any value, not just numbers, but the
; behaviour on non-numbers follows the Elixir runtime's own — read it first.
;
; `nan?` is a special case: a float answering true when it is not equal to
; itself (the NaN property). `promoting-inc` and `ratio?` interact with Decimal
; promotion and the absence of a Ratio type, respectively — read the Elixir
; implementations before changing these.



;; ── decimal helpers ───────────────────────────────────────────────────────
; Decimals are maps with :unscaled and :scale fields. `Decimal.signum` returns
; -1, 0, or 1 corresponding to negative, zero, or positive. We call it directly.

(defn- decimal-signum [d]
  "The sign of a Decimal: -1, 0, or 1. Delegates to Decimal.signum."
  (BeamLisp.Decimal/signum d))

(defn- is-decimal? [x]
  "True when x is a Decimal struct. Checks for :__struct__ == BeamLisp.Decimal."
  (cond
    (ec.core.types/map? x)
    (cond
      (ec.core.collections.map/has-key? :__struct__ x)
      (ec.core.compare/equivalent? (ec.core.collections.map/lookup :__struct__ x)
                 (ec.data.codec/string-to-atom "Elixir.BeamLisp.Decimal" :utf8))
      :else false)
    :else false))

;; ── remainder ──────────────────────────────────────────────────────────────
; Erlang's rem and the jank/Clojure semantics are the same: the remainder has
; the sign of the dividend. rem(-7, 3) is -1 (not 2).

(defn num-rem
  "Remainder of a/b with the sign of the dividend.

   Delegates to erlang/rem, which matches Clojure's rem: rem(-7, 3) => -1.
   Raises when b is zero or when the operands are not integers."
  [a b]
  (ec.core.numbers/rem a b))

;; ── bitwise not ────────────────────────────────────────────────────────────

(defn num-bit-not
  "Bitwise NOT of an integer. Raises on a non-integer."
  [x]
  (ec.core.numbers/bit-not x))

;; ── even and odd ───────────────────────────────────────────────────────────
; Both delegate to rem and answer true/false for any integer or non-integer.
; On non-integers, rem raises (e.g. (rem "str" 2) errors), so even? and odd?
; propagate that error.

(defn num-even?
  "True when x is an even integer. Raises on a non-integer."
  [x]
  (ec.core.compare/equivalent? (num-rem x 2) 0))

(defn num-odd?
  "True when x is an odd integer. Raises on a non-integer."
  [x]
  (ec.core.compare/not= (num-rem x 2) 0))

;; ── NaN detection ──────────────────────────────────────────────────────────
; Only floats can be NaN (a float is NaN iff it is not equal to itself).
; Everything else answers false.

(defn num-nan?
  "True when x is a floating-point NaN. Always false for non-floats."
  [x]
  (cond
    (ec.core.types/float? x) (ec.core.compare/not= x x)
    :else false))

;; ── numeric predicates (sign and zero) ─────────────────────────────────────
; These follow the Elixir runtime semantics from BeamLisp.Num:
; - For integers and floats, direct comparison (e.g. x > 0, x == 0, x < 0).
; - For Decimals, use Decimal.signum (returns -1, 0, or 1) and compare.
; - For other values, attempt the comparison anyway (may raise or return false).

(defn num-zero?
  "True when x is numerically zero.

   For integers/floats: x == 0.
   For Decimals: Decimal.signum(x) == 0.
   For other values: erlang.==(x, 0) (may raise or return false)."
  [x]
  (cond
    (ec.core.types/number? x) (ec.core.compare/equivalent? x 0)
    (is-decimal? x) (ec.core.compare/equivalent? (decimal-signum x) 0)
    :else (ec.core.compare/equivalent? x 0)))

(defn num-pos?
  "True when x is numerically positive.

   For integers/floats: x > 0.
   For Decimals: Decimal.signum(x) > 0.
   For other values: erlang.>(x, 0) (may raise or return false)."
  [x]
  (cond
    (ec.core.types/number? x) (ec.core.compare/> x 0)
    (is-decimal? x) (ec.core.compare/> (decimal-signum x) 0)
    :else (ec.core.compare/> x 0)))

(defn num-neg?
  "True when x is numerically negative.

   For integers/floats: x < 0.
   For Decimals: Decimal.signum(x) < 0.
   For other values: erlang.<(x, 0) (may raise or return false)."
  [x]
  (cond
    (ec.core.types/number? x) (ec.core.compare/< x 0)
    (is-decimal? x) (ec.core.compare/< (decimal-signum x) 0)
    :else (ec.core.compare/< x 0)))

;; ── promotion and ratios ───────────────────────────────────────────────────

(defn num-promoting-inc
  "Increment x by 1, promoting through any numeric tower as needed.

   For integers, the result is an integer. For Decimals, adds 1 (exact).
   The promotion jank's C++ `inc'` performs is inherent in the Decimal
   representation; no extra step is needed."
  [x]
  (ec.core.numbers/+ x 1))

(defn num-ratio?
  "True when x is a ratio (exact rational). Always false for beam-lisp.

   beam-lisp has no Ratio type (no exact rationals). This mirrors jank's
   `cpp/jank.runtime.is_ratio`, which detects a type that does not exist
   in the target runtime."
  [_]
  false)


;; ════ rt.print ═════════════════════════════════════════════════════════════════
; rt/print.bl — printing and stringification.
;
; The printer is part of the bootstrap seed's required set — the compiler calls
; `print_str` directly — and it is the one group with no host implementation to
; delegate to: `BeamLisp.Ns.Rt`'s printer IS the printer, so this file has to be
; right on its own.
;
; ── the idioms, MEASURED, because the ported version used six that do not work ─
;
;   (erlang/apply :string :concat [a b])   the third argument is a BL VECTOR — a
;       struct — so `:erlang.apply/3` raises badarg before the call happens; and
;       `:string.concat/2` wants TWO charlists, not binaries, so it would raise
;       even with a real list.
;   (erlang/string:find s "/")             that is the module `erlang` and the
;       function `"string:find"`, not `:string.find/2`. Undefined.
;   (erlang/apply :erlang :inspect [x])    `:erlang.inspect/1` does not exist.
;   (erlang/apply :erlang :to_string [x])  nor does that.
;   (erlang/apply (:BeamLisp.Vector :to_list) [x])  a keyword applied to a
;       module name, which is a map lookup, not a call.
;   (erlang/== [] x)                       `[]` is an EMPTY VECTOR in BL source,
;       not the empty list — so this never matched, the `tl` of an empty list
;       raised badarg, and the printer died on `()`.
;
; What replaces them, all of it checked by running it:
;   `iolist_to_binary/1` for concatenation — ONE primitive, any number of parts;
;   `Elixir.Kernel/inspect/1` for the opaque fallback, which is what RT's own
;   printer calls; the representation modules directly for their own types; and
;   `()` for the empty list.
;
; DISPATCH is `rt.kind/kind`, one read per value, so the ordering hazard the
; classifier exists to remove — a struct is a map, a set is a struct — cannot
; come back as a printed form.



;; ── the two primitives every printed string is built from ──────────────────

(defn- cat
  "Join parts. `iolist_to_binary/1` takes ONE list of parts, so this is `iodata`
   and not a fold, and it is the only concatenation in this file."
  [& parts]
  (ec.data.bytes/from-iolist parts))

(defn- inspect-str
  "The opaque fallback: a foreign struct, a tuple, a pid — a value the language
   has no printed syntax for. `inspect` is honest about it and BOUNDED, so a
   megabyte of data cannot flood a log at the moment someone is reading it to
   find out what went wrong."
  [x]
  (Elixir.Kernel/inspect x))

(defn- map-join
  "Join `(f x)` for each `x` in the LIST `xs`, with `sep` between. Written as a
   loop rather than handed to `Enum.map_join`, so no BL function has to cross
   into Elixir's enumerable protocol."
  [sep xs f]
  ; iodata collected in REVERSE and flattened ONCE: re-concatenating the
  ; accumulated binary per element copied it every time — quadratic, and in a
  ; heap-bounded process `(apply str (range 1000000))` then allocated far past
  ; the bound RT's `Enum.map_join` stays within (resource_bounds_test).
  (loop [ys xs acc () started false]
    (cond
      (if (ec.core.types/list? ys) false true) (ec.data.bytes/from-iolist (lists/reverse acc))
      (ec.core.compare/equivalent? ys ()) (ec.data.bytes/from-iolist (lists/reverse acc))
      :else
      (let [s (f (ec.core.collections.seq/first ys))]
        (recur (ec.core.collections.seq/rest ys)
               (cond started (raw-cons s (raw-cons sep acc)) :else (raw-cons s acc))
               true)))))

(declare print-print-str print-print-readably)

;; ── a possibly-infinite seq prints BOUNDED ─────────────────────────────────

(defn- print-seq
  "At most 20 elements, then ` …`. Shared by the lazy and improper-list paths:
   an infinite interleave must never hang the printer, which is the one place a
   reader is already looking because something is wrong."
  [l]
  (let [r (BeamLisp.LazySeq/sample l 20)
        elems (ec.core.collections.tuple/element-at-1 1 r)
        trunc (ec.core.collections.tuple/element-at-1 2 r)]
    (cat "(" (map-join " " elems (fn [v] (print-print-readably v))) (cond trunc " …" :else "") ")")))

(defn- improper?
  "A list whose tail is a LazySeq — a partially-realized seq. `()` is the empty
   LIST; `[]` is an empty VECTOR and is not the same term."
  [xs]
  (loop [x xs]
    (cond
      (ec.core.compare/equivalent? x nil) false
      (ec.core.compare/equivalent? x ()) false
      (ec.core.types/list? x)
      (let [t (ec.core.collections.seq/rest x)]
        (cond
          (ec.core.types/map? t) (ec.core.compare/equivalent? (maps/get :"__struct__" t nil) :"Elixir.BeamLisp.LazySeq")
          :else (recur t)))
      :else false)))

;; ── map and record bodies ─────────────────────────────────────────────────

(defn- print-pairs
  "A list of `{k, v}` tuples as `k v`, joined by `, `."
  [pairs]
  (map-join ", " pairs
    (fn [p]
      (cat (print-print-readably (ec.core.collections.tuple/element-at-1 1 p))
           " "
           (print-print-readably (ec.core.collections.tuple/element-at-1 2 p))))))

(defn- print-record-fields [x]
  (print-pairs
    (lists/filter (fn [p] (ec.core.compare/not= :"__struct__" (ec.core.collections.tuple/element-at-1 1 p)))
            (maps/to_list x))))

;; ── the printer ───────────────────────────────────────────────────────────

(defn print-print-str
  "Print a value non-readably, in the syntax the reader reads back."
  [x]
  (let [kd (kind-kind x)]
    (cond
      (ec.core.compare/equivalent? kd :vector)
      (cat "[" (map-join " " (BeamLisp.Vector/to_list x) (fn [v] (print-print-readably v))) "]")

      (ec.core.compare/equivalent? kd :blfn)
      (cond
        (ec.core.compare/equivalent? (ec.core.collections.tuple/element-at-1 3 x) nil) "#fn[multi-arity]"
        :else "#fn[variadic]")

      (ec.core.compare/equivalent? kd :remote)
      (cat "#fn[" (ec.data.codec/atom-to-string (ec.core.collections.tuple/element-at-1 2 x)) "/" (ec.data.codec/atom-to-string (ec.core.collections.tuple/element-at-1 3 x)) "]")

      (ec.core.compare/equivalent? kd :text) x

      (ec.core.compare/equivalent? kd :symbol) (ec.core.collections.tuple/element-at-1 2 x)

      (and (ec.core.compare/equivalent? kd :meta) (ec.core.compare/equivalent? 3 (ec.core.collections.tuple/size x)))
      (print-print-str (ec.core.collections.tuple/element-at-1 2 x))

      (ec.core.compare/equivalent? kd :nil) "nil"

      (ec.core.compare/equivalent? kd :bool)
      (cond (ec.core.compare/equivalent? x true) "true" :else "false")

      (ec.core.compare/equivalent? kd :atom) (cat ":" (ec.data.codec/atom-to-string x :utf8))

      (ec.core.compare/equivalent? kd :list)
      (cond
        (improper? x) (print-seq x)
        :else (cat "(" (map-join " " x (fn [v] (print-print-readably v))) ")"))

      (ec.core.compare/equivalent? kd :lazy) (print-seq x)

      (ec.core.compare/equivalent? kd :set)
      (cat "#{" (map-join " " (BeamLisp.Set/to_list x) (fn [v] (print-print-readably v))) "}")

      (ec.core.compare/equivalent? kd :sorted-set)
      (cat "#{" (map-join " " (BeamLisp.Sorted/set_to_list x) (fn [v] (print-print-readably v))) "}")

      (ec.core.compare/equivalent? kd :sorted-map)
      (cat "{" (print-pairs (BeamLisp.Sorted/map_to_list x)) "}")

      ;; A reference is NOT a map: printing one as a map would leak its backing
      ;; process (`{:pid #PID…}`) at exactly the moment a reader is trying to
      ;; find out what the value actually is.
      (ec.core.compare/equivalent? kd :ref-cell) (inspect-str x)
      (ec.core.compare/equivalent? kd :reduced) (inspect-str x)

      ;; A decimal prints as the literal it reads from, so `pr-str` round-trips
      ;; and the scale stays visible in the output.
      (ec.core.compare/equivalent? kd :decimal) (BeamLisp.Decimal/to_literal x)

      ;; A record prints as the TAGGED literal the reader lowers back into a
      ;; record; a plain map print would come back as a map and break record
      ;; equality, which is the whole reason a record is not just a map.
      (ec.core.compare/equivalent? kd :record)
      (let [info (BeamLisp.Record/info (maps/get :"__struct__" x nil))]
        (cat "#" (ec.core.collections.tuple/element-at-1 2 info) "/" (ec.core.collections.tuple/element-at-1 3 info)
             "{" (print-record-fields x) "}"))

      (ec.core.compare/equivalent? kd :map)
      (cat "{" (print-pairs (map-pairs x)) "}")

      ;; A tuple, a foreign struct, a pid, a port, a plain fn — opaque. Hand it
      ;; to `inspect` rather than ENUMERATE it: asking the map path to walk a
      ;; struct yields fields, not pairs, and the printer would die on the very
      ;; value it was asked to describe.
      :else (inspect-str x))))

(defn print-print-readably
  "Print a value readably: a string is QUOTED and a decimal keeps its `M`, so
   `pr-str` then `read` round-trips. `print-str` is the non-readable sibling."
  [x]
  (cond
    (ec.core.types/binary? x) (inspect-str x)
    :else (print-print-str x)))

;; ── stringification ───────────────────────────────────────────────────────

(defn to-str
  "Clojure's `toString` for ONE value: what each argument of `str` contributes.

   A decimal prints PLAIN (`\"1.50\"`) where `pr-str` keeps the literal
   (`1.50M`); a symbol prints as its name, which is what jank's keyword
   constructor needs; a keyword prints WITHOUT its colon.
   A collection or tuple falls back to the printer, so `(str {:a 1})` is
   \"{:a 1}\" rather than a String.Chars crash — maps, vectors, lists and lazy
   seqs have no String.Chars impl on the BEAM, and `print-str` is exactly the
   printer that knows their syntax.

   The scalar kinds are answered before classifying, in `kind-kind`'s order;
   each clause is that kind's row below."
  [x]
  (cond
    (ec.core.types/binary? x) x
    (ec.core.compare/equivalent? x nil) ""
    (ec.core.types/boolean? x) (cond (ec.core.compare/equivalent? x true) "true" :else "false")
    (ec.core.types/atom? x) (ec.data.codec/atom-to-string x :utf8)
    (ec.core.types/integer? x) (ec.data.codec/format-integer x)
    :else
    (let [kd (kind-kind x)]
      (cond
        (ec.core.compare/equivalent? kd :nil) ""
        (ec.core.compare/equivalent? kd :decimal) (BeamLisp.Decimal/to_plain_string x)
        (ec.core.compare/equivalent? kd :text) x
        (ec.core.compare/equivalent? kd :atom) (ec.data.codec/atom-to-string x :utf8)
        (ec.core.compare/equivalent? kd :bool) (cond (ec.core.compare/equivalent? x true) "true" :else "false")
        (ec.core.compare/equivalent? kd :symbol) (ec.core.collections.tuple/element-at-1 2 x)
        (and (ec.core.compare/equivalent? kd :meta) (ec.core.compare/equivalent? 3 (ec.core.collections.tuple/size x)))
        (to-str (ec.core.collections.tuple/element-at-1 2 x))
        (ec.core.compare/equivalent? kd :int) (ec.data.codec/format-integer x)
        (ec.core.compare/equivalent? kd :float) (ec.data.codec/format-float x `(~:short))
        :else (print-print-str x)))))

(defn str-0
  "RT's `str/0`.

   The contract exports it at ZERO arity because it is a VALUE, not a call: the
   `core` link table maps the name `str` to this function, the compiler passes
   that value to `invoke`, and the CALL SITE's argument count is what selects the
   variadic clause. So `(str a b c)` and `(str)` are the same function, and the
   variadic clause receives its whole argument list as ONE parameter — the shape
   `rt.call/invoke-multi` implements."
  []
  (call-multi-fn (maps/new) (tuple2 0 (fn [args] (map-join "" args (fn [v] (to-str v)))))))

;; ── printing to stdout ────────────────────────────────────────────────────

(defn- write-line
  "Write `s` to standard output followed by a newline.

   `io:puts/1` DOES NOT EXIST — it was never part of the `io` module's surface,
   and the call to it failed at RUNTIME on the first `println` anywhere in the
   language. That is what made the whole cutover look blocked on a mystery: the
   failing name is spelled as two separate atoms, `:io :puts`, so no search for
   `io/puts`, `io.puts` or `io:puts` could see it, and a stack trace of the
   failure named the CALL but not its site. `io:format/2` with `~ts~n` is the
   native spelling of the same write."
  [s]
  (io/format "~ts~n" `(~s)))

(defn print-println
  "Print with a newline. Arity 0 prints a BLANK LINE, as Clojure's does — it is
   how you space output, and an example that has to write `(println \"\")`
   instead reads like a workaround for a missing arity."
  ([] (write-line ""))
  ([x] (write-line (print-print-str x)))
  ([x & rest] (print-println-multi x rest)))

(defn print-println-multi
  "Print several values on one line, space-separated."
  [x rest-list]
  (write-line (map-join " " (raw-cons x rest-list) (fn [v] (print-print-str v)))))

;; ── names ─────────────────────────────────────────────────────────────────

(defn- parts-on [s] (Elixir.String/split s "/"))

(defn- name-part
  "The part after the first `/`, or the whole thing when there is none."
  [n]
  (let [ps (parts-on n)]
    (cond
      (ec.core.compare/equivalent? 1 (ec.core.collections.seq/count ps)) n
      :else (ec.core.collections.seq/first (ec.core.collections.seq/rest ps)))))

(defn- ns-part
  "The part before the first `/`, or nil when there is none."
  [n]
  (let [ps (parts-on n)]
    (cond
      (ec.core.compare/equivalent? 1 (ec.core.collections.seq/count ps)) nil
      :else (ec.core.collections.seq/first ps))))

(defn- print-named-form [value]
  (if (and (ec.core.types/tuple? value) (ec.core.compare/equivalent? 3 (ec.core.collections.tuple/size value))
           (ec.core.compare/equivalent? :meta (ec.core.collections.tuple/element-at-1 1 value)))
    (print-named-form (ec.core.collections.tuple/element-at-1 2 value)) value))

(defn print-name-of
  "jank's `cpp/jank.runtime.name`: the name String of a string, symbol or
   keyword; nil for anything else. A STRING is returned whole — only a symbol or
   a keyword is split, because only those can carry a namespace."
  [value]
  (let [x (print-named-form value)]
  (cond
    (ec.core.types/binary? x) x
    (ec.core.types/tuple? x)
    (cond
      (and (ec.core.compare/>= (ec.core.collections.tuple/size x) 2) (ec.core.compare/equivalent? (ec.core.collections.tuple/element-at-1 1 x) :symbol))
      (name-part (ec.core.collections.tuple/element-at-1 2 x))
      :else nil)
    (and (ec.core.types/atom? x)
         (if (ec.core.types/boolean? x) false true)
         (ec.core.compare/not= x nil))
    (name-part (ec.data.codec/atom-to-string x :utf8))
    :else nil)))

(defn print-namespace-of
  "jank's `cpp/jank.runtime.namespace_`: the namespace String of a symbol or
   keyword, or nil. A STRING has no namespace here — this is the asymmetry with
   `name-of`, and the oracle checks it."
  [value]
  (let [x (print-named-form value)]
  (cond
    (ec.core.types/tuple? x)
    (cond
      (and (ec.core.compare/>= (ec.core.collections.tuple/size x) 2) (ec.core.compare/equivalent? (ec.core.collections.tuple/element-at-1 1 x) :symbol))
      (ns-part (ec.core.collections.tuple/element-at-1 2 x))
      :else nil)
    (and (ec.core.types/atom? x)
         (if (ec.core.types/boolean? x) false true)
         (ec.core.compare/not= x nil))
    (ns-part (ec.data.codec/atom-to-string x :utf8))
    :else nil)))

(defn print-keyword-of
  "jank's `cpp/jank.runtime.keyword`: a keyword from a namespace and a name.
   When the namespace is nil and the name itself reads `ns/name`, the name is
   split; otherwise the two are joined as given.

   Interning goes through `BeamLisp.AtomGuard`, not `String.to_atom/1`: a
   keyword built at RUNTIME comes from data, and a loop interning one atom per
   input row fills the atom table, which aborts the VM uncatchably."
  [ns name]
  (cond
    (ec.core.types/tuple? name)
    (cond
      (and (ec.core.compare/>= (ec.core.collections.tuple/size name) 2) (ec.core.compare/equivalent? (ec.core.collections.tuple/element-at-1 1 name) :symbol))
      (print-keyword-of ns (ec.core.collections.tuple/element-at-1 2 name))
      :else nil)

    (ec.core.types/binary? name)
    (let [nm (cond (ec.core.types/binary? name) name :else (ec.data.codec/atom-to-string name :utf8))
          nsp (cond (ec.core.compare/equivalent? ns nil) nil
                    (ec.core.types/binary? ns) ns
                    :else (ec.data.codec/atom-to-string ns :utf8))
          ps (parts-on nm)
          split (cond (ec.core.compare/equivalent? nsp nil) (cond (ec.core.compare/equivalent? 2 (ec.core.collections.seq/count ps)) (tuple2 (ec.core.collections.seq/first ps) (ec.core.collections.seq/first (ec.core.collections.seq/rest ps)))
                                                :else (tuple2 nil nm))
                      :else (tuple2 nsp nm))
          final-ns (ec.core.collections.tuple/element-at-1 1 split)
          final-name (ec.core.collections.tuple/element-at-1 2 split)]
      (BeamLisp.AtomGuard/to_atom
        (cond (ec.core.compare/equivalent? final-ns nil) final-name
              :else (cat final-ns "/" final-name))))

    :else nil))

(defn print-gensym
  "A fresh symbol datum for hand-written macros, in the `__N__auto` shape that
   syntax-quote's `x#` auto-gensyms share."
  ([] (print-gensym "G"))
  ([prefix]
   (let [p (cond (ec.core.types/binary? prefix) prefix
                 :else (ec.data.codec/atom-to-string prefix :utf8))]
     (tuple2 :symbol
       (cat p "__"
            (ec.data.codec/format-integer (Elixir.System/unique_integer `(~:positive)))
            "__auto")))))


;; ════ rt.read ══════════════════════════════════════════════════════════════════
; rt/read.bl — reader macros and data-reader registries.
;
; These functions manage two tables: one mapping single-char dispatch strings to
; reader macro names, and one mapping tag names to data-reader function symbols.
; Both are stored in BeamLisp.Env, the shared key-value store.
;
; KEY DIFFERENCE BETWEEN THE TWO:
;  - reader_macro/reader_macro!: stores and returns the NAME STRING
;  - data_reader/data_reader!: stores and returns the WHOLE {:symbol, name} tuple
;
; `read-data` is the sole entry point to the reader, used by spell.run to load
; source as pure data — never evaluated, never compiled.



(defn read-read-data
  "Read ONE form from a string of source, as data, without evaluation.

   Returns the form if the read succeeds; raises SyntaxError if not."
  [source]
  (BeamLisp.Compiler/read_data source))

(defn read-reader-macro
  "The reader macro registered for a dispatch character, or :error.

   Returns {:ok name} when a macro is registered under the char string,
   :error when no macro is found. The name is a string."
  [char]
  (BeamLisp.Env/lookup (tuple2 :reader_macro char)))

(defn read-reader-macro!
  "Register a reader macro for a dispatch character.

   Takes a char string and a symbol like 'my-reader, and stores the mapping
   so #char[...] reads as (my-reader [...]).

   Returns the name STRING extracted from the symbol."
  [char sym]
  (let [name (ec.core.collections.tuple/element-at-1 2 sym)]
    (do
      (BeamLisp.Env/put_key (tuple2 :reader_macro char) name)
      name)))

(defn read-data-reader
  "The data-reader registered for a tag name, or :error.

   A tag is the dispatch name in #tag[...] / #tag{...} literals. This function
   looks up the registered reader function for the tag.

   Returns {:ok {:symbol name}} when registered, :error when not found."
  [tag]
  (BeamLisp.Env/lookup (tuple2 :data_reader tag)))

(defn read-data-reader!
  "Register a data-reader for a tag name.

   Takes a tag string and a symbol like 'my-reader, and stores the mapping
   so #tag[...] reads as (my-reader [...]).

   Returns the reader symbol (the whole {:symbol, name} tuple)."
  [tag sym]
  (do
    (BeamLisp.Env/put_key (tuple2 :data_reader tag) sym)
    sym))


;; ════ rt.reduce ════════════════════════════════════════════════════════════════
; rt/reduce.bl — one traversal protocol, selected once per collection.
;
; `k-reduce` asks `rt.kind/kind` ONE time, then walks the representation it
; found directly:
;
;   list   → the cons spine (hd/tl), no length call, no copy
;   vector → the small tuple, or the trie's leaves then its tail buffer, in
;            order — NEVER `BeamLisp.Vector/to_list`
;   lazy   → the memo cell contract: force the next cell only when an element
;            is actually consumed; a `reduced` step stops before the next force
;   map    → `maps:iterator`/`maps:next`, no entry list materialized
;   other  → the generic seq protocol (`rt.seq`) for sets, sorted collections,
;            records, tuples and text
;
; EARLY TERMINATION. The step function may return `(BeamLisp.Ns.Rt/reduced v)` (or
; a bare `%BeamLisp.Reduced{}`); the fold returns `v` unwrapped at that point
; and performs NO further callback and NO further lazy force. This mirrors
; `BeamLisp.Ns.Rt/reduce`, which peels the sentinel at the halting point.
;
; CALLBACKS. A raw Erlang fun of arity 2 — which is what a single-clause BL
; `(fn [acc x] …)` compiles to — is applied with `erlang:apply/2`, no runtime
; hop. Anything else callable (a BL `$blfn` multi-arity/variadic fn, a keyword,
; a map, a vector) is dispatched through `BeamLisp.Ns.Rt.invoke/2`. That fallback
; is reached through a COMPUTED module atom, so it adds no static import to
; this module — but it IS a runtime dependency on RT and is recorded here
; deliberately: the fast path has no RT edge, the general path does.
;
; POLICY. `k-fold`/`k-reduce` take a 4th argument selecting the fold's boundary
; rule; the 3-arity is `:kernel`. `:kernel` is the representation walk's own
; rule: an improper cons chain stops at its first non-lazy, non-list tail, and a
; foreign opaque struct folds the entries `k-seq` yields. `:compat` is the
; historical public `core/reduce` rule over the SAME single walk: a supported
; collection used as a tail still folds, an UNSUPPORTED tail raises the same
; `count`-shaped `empty?` refusal it always did (after the prefix, no replay),
; and a foreign opaque struct folds ONE `nil` callback when non-empty (and none
; when the tag is its only field). See `reduce-tail` / `reduce-opaque`.
;
; The vector walk mirrors `lib/beam_lisp/vector.ex`: a small vector stores its
; elements directly as the `items` tuple; a trie stores `{bl_vec, cnt, shift,
; root, tail}` and `leaves_to_list(root, div(shift,5))` is the ordered leaf
; sequence, with `tail` appended last. We fold the same sequence without
; building it.



; `()` is a reader literal, not a `def`: a `def` VALUE has no link row, so each
; reference costs two `BeamLisp.Env` lookups — and this file has several inside
; per-element loops.



;; ── small list constructors (raw intrinsics) ───────────────────────────────
(defn- reduce-one [x] (raw-cons x ()))
(defn- reduce-two [a b] (raw-cons a (raw-cons b ())))

;; ── the reduced sentinel ───────────────────────────────────────────────────
(defn reduce-reduced?
  "Whether `x` is the reduced sentinel.

   The check names the module LITERALLY, the way the classifier names its
   registered kinds. The prototype resolved this through
   `Krt.Specialized/reduced?`, a descriptor-generated module that does not exist
   outside the prototype — so every reduce over a collection raised
   `function Krt.Specialized.reduced?/1 is undefined`, which the differential
   oracle never saw because none of its cases reaches a reducing step. A
   scaling probe found it while asking a different question, which is the
   argument for having more than one instrument."
  [x]
  (and (ec.core.types/map? x)
       (ec.core.compare/equivalent? (maps/get :"__struct__" x nil) :"Elixir.BeamLisp.Reduced")))

(defn- unwrap [x] (ec.core.collections.map/lookup :value x))

(defn reduce-reduced
  "Wrap `x` so a fold stops early with it — jank's `cpp/jank.runtime.reduced`.

   The sentinel is a `BeamLisp.Reduced` struct built from BIF-level maps, the
   same way the classifier names its kinds: no map literal, because a map
   literal lowers through `BeamLisp.Ns.Rt.hash_key` and this file must not import
   the runtime it replaces. `reduce` peels it at the halting point, so a caller
   never sees the wrapper.

   This was missing while `k-reduce` and `reduced?` were already here: the fold
   could RECOGNISE the sentinel but nothing could MAKE one, which is exactly the
   half of the contract a probe that only folds cannot see."
  [x]
  (maps/put :value x
    (maps/put :"__struct__" :"Elixir.BeamLisp.Reduced" (maps/new))))

(defn reduce-reduce
  "`(reduce f init coll)` — the public fold; `k-reduce` is its implementation.

   Two names on purpose: `k-reduce` is the kernel's, spelled with the `k-` prefix
   every other representation-directed walk in this package uses, and `reduce`
   is the name the contract exports and every caller writes."
  [f init coll]
  (k-reduce f init coll))

;; ── the step callback ──────────────────────────────────────────────────────
(defn- step
  "Apply `f` to `(acc, x)`. Fast path: a raw 2-arity fun. Fallback: the
   runtime's call-shape dispatcher, for BL multi-arity fns and other callables."
  [f acc x]
  (cond
    (ec.core.types/fn? f 2) (do (source-invocation2! f acc x) (f acc x))
    :else (call-invoke f `(~acc ~x))))

;; ── representation-directed walks ──────────────────────────────────────────
(declare reduce-lazy reduce-tail)

(defn- reduce-list [f acc xs policy]
  (loop [acc acc ys xs]
    (cond
      (ec.core.compare/equivalent? false (ec.core.types/list? ys)) (reduce-tail f acc ys policy)
      (ec.core.compare/equivalent? ys ()) acc
      :else
      (let [acc2 (step f acc (ec.core.collections.seq/first ys))]
        (cond
          (reduce-reduced? acc2) acc2
          :else (recur acc2 (ec.core.collections.seq/rest ys)))))))

(defn- reduce-tail
  "Fold the non-list tail of a cons chain according to `policy` (see
   `reduce-list`). `:kernel` — the 3-arity kernel default — stops at the tail
   and returns the accumulator. `:compat` — the historical public
   `core/reduce` rule — reproduces the old generic loop's step at the tail:
   `empty?` FIRST (so an unsupported tail raises `count`'s FunctionClauseError,
   and never after a halting step), then `first` steps and `rest` — a proper
   list for every supported representation — resumes the one spine walk. No
   element of the already-folded prefix is replayed. A lazy tail was already
   folded in either mode."
  [f acc ys policy]
  (cond
    (ec.core.compare/equivalent? (kind-kind ys) :lazy) (reduce-lazy f acc ys)
    (ec.core.compare/equivalent? policy :kernel) acc
    (k-empty? ys) acc
    :else
    (let [acc2 (step f acc (k-first ys))]
      (cond
        (reduce-reduced? acc2) acc2
        :else (reduce-list f acc2 (k-rest ys) policy)))))

(defn- reduce-lazy [f acc l]
  (loop [acc acc cell (BeamLisp.LazySeq/cell l)]
    (cond
      (ec.core.compare/equivalent? cell nil) acc
      :else
      (let [acc2 (step f acc (ec.core.collections.seq/first cell))]
        (cond
          (reduce-reduced? acc2) acc2
          :else (recur acc2 (BeamLisp.LazySeq/cell (ec.core.collections.seq/rest cell))))))))

(defn- reduce-tuple-elems
  "Fold every element of a dense tuple (a small vector's `items`, or a trie
   leaf)."
  [f acc t]
  (let [n (ec.core.collections.tuple/size t)]
    (loop [i 0 acc acc]
      (cond
        (ec.core.compare/>= i n) acc
        :else
        (let [acc2 (step f acc (ec.core.collections.tuple/element-at-1 (ec.core.numbers/+ i 1) t))]
          (cond
            (reduce-reduced? acc2) acc2
            :else (recur (ec.core.numbers/+ i 1) acc2)))))))

(defn- trie-items?
  "The trie tag test from `vector.ex`: a 5-tuple tagged `:bl_vec` with a count
   above the small-vector bound. A small vector's `items` tuple never has this
   shape for a value a caller could not already confuse in the runtime."
  [items]
  (cond
    (ec.core.types/tuple? items)
    (cond
      (ec.core.compare/equivalent? 5 (ec.core.collections.tuple/size items))
      (cond
        (ec.core.compare/equivalent? (ec.core.collections.tuple/element-at-1 1 items) :bl_vec)
        (cond
          (ec.core.types/integer? (ec.core.collections.tuple/element-at-1 2 items))
          (ec.core.compare/> (ec.core.collections.tuple/element-at-1 2 items) 32)
          :else false)
        :else false)
      :else false)
    :else false))

(defn- reduce-trie-node
  "Fold the leaves under `node`, in order. `depth` counts node levels from the
   root to a leaf (`div(shift,5)`), matching `vector.ex:leaves_to_list`."
  [f acc node depth]
  (cond
    (ec.core.compare/equivalent? depth 0) (reduce-tuple-elems f acc node)
    :else
    (let [n (ec.core.collections.tuple/size node)]
      (loop [i 0 acc acc]
        (cond
          (ec.core.compare/>= i n) acc
          :else
          (let [child (ec.core.collections.tuple/element-at-1 (ec.core.numbers/+ i 1) node)]
            (cond
              (ec.core.compare/equivalent? child nil) (recur (ec.core.numbers/+ i 1) acc)
              :else
              (let [acc2 (reduce-trie-node f acc child (ec.core.numbers/- depth 1))]
                (cond
                  (reduce-reduced? acc2) acc2
                  :else (recur (ec.core.numbers/+ i 1) acc2))))))))))

(defn- reduce-vector
  "Fold a vector. The BEAM vector's `:items` (a dense tuple or a `:bl_vec`
   trie) is walked in place, allocating nothing. A host whose vector keeps
   its elements elsewhere (the JS target: no `:items` field, PLAN-163 C2)
   folds the element list `BeamLisp.Vector/to_list` gives — one guard BIF on
   the BEAM path, the representation owned by the Vector module everywhere."
  [f acc v]
  (cond
    (ec.core.compare/equivalent? false (ec.core.collections.map/has-key? :items v))
    (reduce-tuple-elems f acc (ec.core.collections.tuple/from-list (BeamLisp.Vector/to_list v)))
    :else
  (let [items (ec.core.collections.map/lookup :items v)]
    (cond
      (trie-items? items)
      (let [shift (ec.core.collections.tuple/element-at-1 3 items)
            root (ec.core.collections.tuple/element-at-1 4 items)
            tail (ec.core.collections.tuple/element-at-1 5 items)
            acc1 (reduce-trie-node f acc root (ec.core.numbers/quot shift 5))]
        (cond
          (reduce-reduced? acc1) acc1
          :else (reduce-tuple-elems f acc1 tail)))
      :else (reduce-tuple-elems f acc items)))))

(defn- reduce-map
  "Iterate a plain map directly. Entries are the same `[k v]` vectors the seq
   protocol yields (`rt.seq/entry`), so `k-reduce` and `k-seq` agree."
  [f acc m]
  (cond
    (ec.core.collections.map/has-key? :"$bl/key-reps" m)
    ; stored representatives: walk the pairs that carry them
    (loop [ps (map-pairs m) acc acc]
      (cond
        (ec.core.compare/equivalent? ps ()) acc
        :else
        (let [p (ec.core.collections.seq/first ps)
              acc2 (step f acc (seq-entry (ec.core.collections.tuple/element-at-1 1 p) (ec.core.collections.tuple/element-at-1 2 p)))]
          (cond
            (reduce-reduced? acc2) acc2
            :else (recur (ec.core.collections.seq/rest ps) acc2)))))
    :else
  (loop [iter (ec.core.functions/apply :maps :iterator (reduce-one m)) acc acc]
    (let [nx (ec.core.functions/apply :maps :next (reduce-one iter))]
      (cond
        (ec.core.compare/equivalent? nx :none) acc
        :else
        (let [acc2 (step f acc (seq-entry (ec.core.collections.tuple/element-at-1 1 nx) (ec.core.collections.tuple/element-at-1 2 nx)))]
          (cond
            (reduce-reduced? acc2) acc2
            :else (recur (ec.core.collections.tuple/element-at-1 3 nx) acc2))))))))

(defn- reduce-seq [f acc coll]
  (loop [acc acc ys (k-seq coll)]
    (cond
      (ec.core.compare/equivalent? ys nil) acc
      :else
      (let [acc2 (step f acc (k-first ys))]
        (cond
          (reduce-reduced? acc2) acc2
          :else (recur acc2 (k-next ys)))))))

(defn- reduce-opaque
  "Fold a foreign (non-beam-lisp) struct the way the historical public
   `core/reduce` did: `first` has no opaque clause, so the step sees `nil`, and
   `rest` is empty — exactly ONE callback, and none at all when the struct has
   no fields beyond its tag. Reached only from the `:compat` boundary; the
   kernel's own rule (`:kernel`) folds the entries `k-seq` yields instead."
  [f acc coll]
  (cond
    (k-empty? coll) acc
    :else (step f acc (k-first coll))))

;; ── the fold recipe toolkit ────────────────────────────────────────────────
; A lazy producer may attach a fold recipe (`BeamLisp.LazySeq.new/2`): a
; 2-arity fn that folds the seq's elements straight from its SOURCE. The
; toolkit below is what a recipe is built from, and it decides WHEN a recipe
; may be used at all.
;
; `lazy-fold-claim` is the one rule AND the ownership: only a node whose head
; cell is still `:pending` may be folded from source, and the claim that
; establishes it is the same `:running` attempt an ordinary force takes — so a
; concurrent force and a concurrent fold agree on one owner, and the loser waits
; on (or reads) the winner's answer instead of running the producer a second
; time. A claim the ceiling refuses raises before any effect runs. Once
; ANYTHING is realised (or claimed elsewhere) the memo walk is used instead, so
; an element already published keeps its shared value and a side-effecting `f`
; is not re-run for it. What a fold means for a claimed node — the elements are
; realised ONCE and published, or handed back on a halt — is on
; `BeamLisp.LazySeq`.

(defn- reduce-cursor
  "Fold a `SeqCursor` — native, chunked storage for a finite eager input. It
   carries no memo cell, so this is a plain walk of `SeqCursor.cell`."
  [f acc cursor]
  (loop [acc acc cell (BeamLisp.SeqCursor/cell cursor)]
    (cond
      (ec.core.compare/equivalent? cell nil) acc
      :else
      (let [acc2 (step f acc (ec.core.collections.seq/first cell))]
        (cond
          (reduce-reduced? acc2) acc2
          :else (recur acc2 (BeamLisp.SeqCursor/cell (ec.core.collections.seq/rest cell))))))))

(defn lazy-fold-source
  "Fold `rf` over a producer's SOURCE, RAW: a step returning a `Reduced` stops
   the fold and the sentinel is returned as-is, so a recipe can tell a halt from
   an exhausted source (concat, cycle). A `SeqCursor` is walked directly;
   everything else goes through `k-fold`, which consults a nested LazySeq's own
   recipe. `rf` is a raw 2-arity fun."
  [rf init source]
  (cond
    (struct-of? source :"Elixir.BeamLisp.SeqCursor") (reduce-cursor rf init source)
    :else (k-fold rf init source)))

(defn lazy-reduce-source
  "`lazy-fold-source`, with the `Reduced` peeled — what a recipe whose fold
   simply propagates a halt uses, so its value is the ordinary accumulator."
  [rf init source]
  (let [out (lazy-fold-source rf init source)]
    (cond (reduce-reduced? out) (unwrap out) :else out)))

(defn- lazy-fold-claim
  "Claim a LazySeq's pending fold recipe for THIS process (see
   `BeamLisp.LazySeq/claim_recipe`), or nil when there is nothing to claim — not
   a LazySeq, no recipe, or the recipe is no longer pending because the cell was
   realised, claimed by another consumer, failed or made terminal. nil is the
   caller's signal to use the memo-cell walk, which reads whatever the cell now
   holds (or waits on the consumer that holds it)."
  [x]
  (cond
    (ec.core.compare/equivalent? false (struct-of? x :"Elixir.BeamLisp.LazySeq")) nil
    :else (BeamLisp.LazySeq/claim_recipe x)))

(defn- lazy-fold-claimed
  "Fold the CLAIMED node `l` through its recipe and REALISE it: every element
   the recipe yields is also collected, and a fold that runs to the end
   publishes the complete list as the node's shared answer — a second consumer
   then reads the memo instead of re-running the producer (the realise-once
   contract Clojure's `seq-reduce` keeps: a side-effecting `f` under `map` runs
   once per element, however many folds).

   `claim` is `{:claimed attempt pending}`, so the cell is ALREADY `:running`
   under this process: no other force or fold can run the producer now, and
   every way out publishes through the ordinary attempt protocol. A fold that
   runs to the end calls `complete_attempt`, whose ceiling verdict is the same
   one the equivalent force reaches and whose refusal leaves the cell TERMINAL
   (a later `count`/`first` fails fast rather than re-running the producer). A
   recipe that FAILS calls `fail_attempt`: the class, the unnormalized reason
   and the raw frames are recorded against the node's ORIGINAL thunk and
   re-raised here, and every waiter replays the same failure. A consumer that
   halts calls `release_recipe`, which hands the cell back `:pending` (a prefix
   may never be published as the whole seq) and re-dispatches any waiter.

   The halt is carried IN the accumulator (`{acc buf halted?}`), never read
   off the recipe's return: a recipe that propagates a halt through
   `lazy-reduce-source` peels the `Reduced` before returning, and a partial
   list published as the whole seq would be a wrong answer forever after.

   Returns `{acc elems}`: `acc` is the step's accumulator (a `Reduced` when it
   halted) and `elems` the published list (nil when halted)."
  [l claim f acc]
  (let [attempt (ec.core.collections.tuple/element-at-1 2 claim)
        pending (ec.core.collections.tuple/element-at-1 3 claim)
        thunk (ec.core.collections.tuple/element-at-1 2 pending)
        recipe (ec.core.collections.tuple/element-at-1 3 pending)
        produced
        (BeamLisp.LazySeq/capture_attempt
          (fn []
            (let [out (lazy-invoke recipe
                        (lazy-two
                          (fn [p x]
                            (let [a2 (step f (ec.core.collections.tuple/element-at-1 1 p) x)
                                  buf (raw-cons x (ec.core.collections.tuple/element-at-1 2 p))]
                              (cond
                                (reduce-reduced? a2)
                                (reduce-reduced (tuple (unwrap a2) buf true))
                                :else (tuple a2 buf false))))
                          (tuple acc () false)))]
              (cond (reduce-reduced? out) (unwrap out) :else out))))]
    (cond
      (ec.core.compare/equivalent? :failed (ec.core.collections.tuple/element-at-1 1 produced))
      (BeamLisp.LazySeq/fail_attempt l attempt thunk
        (ec.core.collections.tuple/element-at-1 2 produced) (ec.core.collections.tuple/element-at-1 3 produced) (ec.core.collections.tuple/element-at-1 4 produced))

      (ec.core.collections.tuple/element-at-1 3 (ec.core.collections.tuple/element-at-1 2 produced))
      (do
        (BeamLisp.LazySeq/release_recipe l attempt pending)
        (tuple (reduce-reduced (ec.core.collections.tuple/element-at-1 1 (ec.core.collections.tuple/element-at-1 2 produced))) nil))

      :else
      (let [p (ec.core.collections.tuple/element-at-1 2 produced)
            elems (ec.core.functions/apply :lists :reverse (list (ec.core.collections.tuple/element-at-1 2 p)))]
        (BeamLisp.LazySeq/complete_attempt l attempt elems)
        (tuple (ec.core.collections.tuple/element-at-1 1 p) elems)))))

(defn- lazy-fold
  "Reduce with an arbitrary callable through the memo-cell walk. A consumer may
   return Reduced: a recipe cannot resume from its collected prefix, so restoring
   it to pending would repeat producer effects on the next read. The chunked
   thunk path publishes each realized prefix before calling the reducer.

   Trusted non-halting count/materialization consumers still use the claimed
   full-fold recipe; this boundary does not assume a user callable is pure or
   incapable of halting."
  [f acc l]
  (reduce-lazy f acc l))

;; ── the one entry point ────────────────────────────────────────────────────
(defn k-fold
  "`k-reduce`'s walk, WITHOUT peeling the `Reduced` sentinel, so a fold recipe
   that must know its consumer halted can read it (see `lazy-fold-source`).
   Prefer `k-reduce`. The 4-arity carries the tail/opaque POLICY (see
   `reduce-list`): the 3-arity is `:kernel`, the representation walk's own rule,
   unchanged; `:compat` is the historical public `core/reduce` rule."
  ([f init coll] (k-fold f init coll :kernel))
  ([f init coll policy]
   (let [kd (kind-kind coll)]
     (cond
       (ec.core.compare/equivalent? kd :list) (reduce-list f init coll policy)
       (ec.core.compare/equivalent? kd :vector) (reduce-vector f init coll)
       (ec.core.compare/equivalent? kd :lazy) (lazy-fold f init coll)
       (ec.core.compare/equivalent? kd :map) (reduce-map f init coll)
       (ec.core.compare/equivalent? kd :nil) init
       (ec.core.compare/equivalent? kd :opaque) (cond (ec.core.compare/equivalent? policy :compat) (reduce-opaque f init coll)
                                    :else (reduce-seq f init coll))
       :else (reduce-seq f init coll)))))

(defn- compat-reduced?
  "The LIVE public `core/reduced?`, fetched at each call so a rebinding made
   mid-fold (by the step fn or by a prior predicate) is honoured exactly as the
   historical loop's late-bound `(reduced? acc)` was. A raw arity-1 fn is
   applied directly; any other callable goes through `call-invoke`."
  [x]
  (let [p (BeamLisp.Env/fetch! "core" "reduced?")]
    (cond
      (ec.core.types/fn? p 1) (do (source-invocation1! p x) (p x))
      :else (call-invoke p (reduce-one x)))))

(defn- compat-finish
  "Resolve a `:compat` fold's outcome. The kernel only ever saw OUR values:
   `{:$reduce_acc acc}` (exhausted) or the intrinsic Reduced holding
   `{:$reduce_halt v}` (the public predicate already said stop; `v` is the
   already-dereferenced payload, returned with no second predicate or peel).
   Exhaustion unwraps the user acc and runs the historical final LIVE
   predicate/deref once."
  [out]
  (let [r (cond (reduce-reduced? out) (unwrap out) :else out)]
    (cond
      (ec.core.compare/equivalent? (ec.core.collections.tuple/element-at-1 1 r) :"$reduce_halt") (ec.core.collections.tuple/element-at-1 2 r)
      :else
      (let [acc (ec.core.collections.tuple/element-at-1 2 r)]
        (cond (compat-reduced? acc) (BeamLisp.Refs/deref acc)
              :else acc)))))

(defn reduce-callback
  "The step callback `(acc x)` as ONE native 2-arity fun, prepared ONCE per
   traversal — see `call-prepare-callback`. A native 2-arity `f` is returned
   itself; a fixed `$blfn` arm becomes that arm; an eligible variadic arm
   becomes a native adapter reproducing `invoke-multi` exactly; anything else
   is wrapped around the ORIGINAL `call-invoke`. Building it calls nothing, so
   an invalid `f` still fails only at its first step (never on empty input),
   and the original failure is preserved."
  [f]
  (call-prepare-callback f 2))

(defn k-reduce
  "`(reduce f init coll)`: fold `f` as `(f acc x)` over `coll`, returning the
   accumulator. Dispatch happens once, on the collection's kind; the walk is
   then representation-directed. A step returning a `Reduced` stops the fold
   immediately — no further callback, no further lazy force — and its value is
   returned unwrapped. Arbitrary lazy reducers walk shared memo cells, publishing
   realized prefixes before callbacks so effects and early termination replay
   safely. Trusted count/materialization consumers have a separate recipe path.

   The 4-arity threads the POLICY `k-fold` takes (see `reduce-list`); the
   3-arity is `:kernel`, whose behaviour is unchanged.

   `:compat` keeps the ONE `k-fold` traversal and adapts only the accumulator:
   the kernel folds an internal envelope `{:$reduce_acc acc}`, so a user value
   the kernel's own sentinel test would take for Reduced (but live
   `core/reduced?` rejects) can never halt it. Per element: unwrap, call `f`
   once, THEN ask the live `core/reduced?`; truthy → `BeamLisp.Refs/deref` once
   and return the intrinsic Reduced carrying `{:$reduce_halt payload}`; else
   re-envelope.

   `mode` (5-arity, explicit, additive; every ordinary call is `:normalized`):
   `:normalized` selects the callback representation ONCE per traversal with
   `reduce-callback` and then runs the SAME walks. It is representation
   mechanics only — the generic wrapper delegates to the same `call-invoke`,
   creating it never invokes `f`, and the live `reduced?` fetch is untouched.
   `:baseline` keeps the raw `f` as the differential ORACLE the prototype test
   compares against; the ordinary arities PREPARE, because
   `reduce-callback`/`call-prepare-callback` preserve the outcome and the
   errors exactly while removing the per-element dispatch."
  ([f init coll] (k-reduce f init coll :kernel :normalized))
  ([f init coll policy] (k-reduce f init coll policy :normalized))
  ([f init coll policy mode]
   (let [cb (cond (ec.core.compare/equivalent? mode :normalized) (reduce-callback f) :else f)]
     (cond
       (ec.core.compare/equivalent? policy :compat)
       (compat-finish
         (k-fold (fn [env x]
                   (let [r (step cb (ec.core.collections.tuple/element-at-1 2 env) x)]
                     (cond
                       (compat-reduced? r)
                       (reduce-reduced (tuple :"$reduce_halt" (BeamLisp.Refs/deref r)))
                       :else (tuple :"$reduce_acc" r))))
                 (tuple :"$reduce_acc" init) coll policy))
       :else
       (let [out (k-fold cb init coll policy)]
         (cond
           (reduce-reduced? out) (unwrap out)
           :else out))))))


;; ════ rt.sorted ════════════════════════════════════════════════════════════════
; rt/sorted.bl — ordered maps and sets.
;
; The comparison used to order elements is the RUNTIME's ordering (`rt.eq/k-compare`),
; not the host's term order — a sorted set built with the wrong order answers
; membership wrongly. All creation functions delegate to BeamLisp.Sorted, which
; uses :gb_trees with the runtime's comparator.



;; ── set construction ───────────────────────────────────────────────────────

(defn sorted-sorted-set
  "Build an ordered set from variadic arguments, adding each in order.

   A new set is empty; each argument is added through `set_add`, which uses
   the runtime's comparison to place it. The final order is the output of the
   comparator, not the argument order."
  [args]
  (let [xs (k-to-list args)]
    (loop [s (BeamLisp.Sorted/set_new ()) ys xs]
      (cond
        (ec.core.compare/equivalent? ys ()) s
        :else (recur (sorted-add s (ec.core.collections.seq/first ys)) (ec.core.collections.seq/rest ys))))))

(defn sorted-sorted-set-of
  "Build an ordered set from a collection's distinct elements.

   Every element in the collection is added; duplicates are automatically
   eliminated by the set structure. The final order is the output of the
   comparator."
  [coll]
  (let [xs (k-to-list coll)]
    (loop [s (BeamLisp.Sorted/set_new ()) ys xs]
      (cond
        (ec.core.compare/equivalent? ys ()) s
        :else (recur (sorted-add s (ec.core.collections.seq/first ys)) (ec.core.collections.seq/rest ys))))))

;; ── map construction ───────────────────────────────────────────────────────

(defn sorted-sorted-map
  "Build an ordered map from variadic key/value arguments.

   Syntax: `(sorted-map k1 v1 k2 v2 …)`. Raises ArgumentError if an odd
   number of arguments is provided (i.e., a key without a value)."
  [args]
  (let [xs (k-to-list args)]
    (loop [m (BeamLisp.Sorted/map_new ()) ps xs]
      (cond
        (ec.core.compare/equivalent? ps ()) m
        (ec.core.compare/equivalent? (ec.core.collections.seq/rest ps) ())
        (raise-argument (ec.data.bytes/from-iolist `("sorted-map: no value supplied for key " ~(Elixir.Kernel/inspect (ec.core.collections.seq/first ps)))))
        :else (let [k (ec.core.collections.seq/first ps) v (ec.core.collections.seq/first (ec.core.collections.seq/rest ps))]
                (recur (sorted-put m k v) (ec.core.collections.seq/rest (ec.core.collections.seq/rest ps))))))))

(defn sorted-sorted-map-of
  "RT's `sorted_map_of/1`: an ordered map from a collection of `[k v]` entries,
   each a 2-element vector or a 2-element list; anything else refuses."
  [coll]
  (lists/foldl
    (fn [e m]
      (cond
        (and (struct-of? e :"Elixir.BeamLisp.Vector")
             (ec.core.compare/equivalent? 2 (BeamLisp.Vector/count e)))
          (sorted-put m (BeamLisp.Vector/nth e 0) (BeamLisp.Vector/nth e 1))
        (and (ec.core.types/list? e) (ec.core.compare/not= e ()) (ec.core.types/list? (ec.core.collections.seq/rest e))
             (ec.core.compare/not= (ec.core.collections.seq/rest e) ()) (ec.core.compare/equivalent? (ec.core.collections.seq/rest (ec.core.collections.seq/rest e)) ()))
          (sorted-put m (ec.core.collections.seq/first e) (ec.core.collections.seq/first (ec.core.collections.seq/rest e)))
        :else
          (raise-argument (ec.data.bytes/from-iolist
                            `("sorted-map-of: not a [k v] entry: " ~(Elixir.Kernel/inspect e))))))
    (BeamLisp.Sorted/map_new ())
    (k-to-list coll)))

;; ── predicates ─────────────────────────────────────────────────────────────

(defn sorted-sorted-set?
  "True only for an ordered set (a sorted map answers false)."
  [x]
  (cond
    (ec.core.types/map? x)
    (cond
      (ec.core.collections.map/has-key? :__struct__ x)
      (let [m (ec.core.collections.map/lookup :__struct__ x)]
        (ec.core.compare/equivalent? m (ec.data.codec/string-to-atom "Elixir.BeamLisp.Sorted.SortedSet" :utf8)))
      :else false)
    :else false))

(defn sorted-sorted-map?
  "True only for an ordered map (a sorted set answers false)."
  [x]
  (cond
    (ec.core.types/map? x)
    (cond
      (ec.core.collections.map/has-key? :__struct__ x)
      (let [m (ec.core.collections.map/lookup :__struct__ x)]
        (ec.core.compare/equivalent? m (ec.data.codec/string-to-atom "Elixir.BeamLisp.Sorted.SortedMap" :utf8)))
      :else false)
    :else false))

;; ── mutation ───────────────────────────────────────────────────────────────

(defn sorted-sorted-dissoc
  "An ordered map without key k (idempotent).

   Exists because `dissoc` in `runtime/bootstrap/core.ec` uses `Map/delete`, which on a
   SortedMap would delete a struct FIELD rather than a tree entry. core.bl
   dispatches here for ordered maps specifically."
  [m k]
  (cond
    (sorted-sorted-map? m) (BeamLisp.Sorted/map_delete m (hash-hash-key k))
    :else (raise-argument (ec.data.bytes/from-iolist `("sorted-dissoc: expected a sorted map, got " ~(Elixir.Kernel/inspect m))))))

;; ════ rt — the public surface ════════════════════════════════════════════
;; ── classification ─────────────────────────────────────────────────────────
; One classifier answers every "what kind of thing is this". Predicates read it
; rather than sniffing shapes, so a struct can never be mistaken for a map (the
; rule `lib/beam_lisp/set.ex` records as a comment: set clauses MUST precede
; `is_bl_map`, or count/seq/first read the struct's fields).

(defn kind [x] (kind-kind x))
(defn family [kd] (kind-family kd))

(defn nil? [x] (kind-nil? x))
(defn bool? [x] (kind-bool? x))
(defn string? [x] (kind-string? x))
(defn keyword? [x] (kind-keyword? x))
(defn symbol? [x] (kind-symbol? x))
(defn fn?
  "`fn?`: a function value — a compiled fn, a tagged multi-arity fn, or a remote reference." [x] (kind-fn? x))
(defn int? [x] (kind-int? x))
(defn float?
  "jank's `float?`: true for floating-point values. On the BEAM that is `is_float/1`; upstream jank spells the derived predicate `double?`." [x] (kind-float? x))
(defn decimal? [x] (kind-decimal? x))
(defn number? [x] (kind-number? x))
(defn vector? [x] (kind-vector? x))
(defn set?
  "`set?`: true for a set — hashed or ordered." [x] (call-set? x))
(defn sorted-set?
  "`sorted-set?`: true only for an ordered SET (a sorted map answers false)." [x] (kind-sorted-set? x))
(defn lazy? [x] (kind-lazy? x))
(defn sorted-map?
  "`sorted-map?`: true only for an ordered MAP (a sorted set answers false)." [x] (kind-sorted-map? x))
(defn record? [x] (kind-record? x))
(defn map? [x] (call-map? x))
(defn sequential?
  "`sequential?`: a list, vector, or lazy seq — never a map, set, or string." [x] (kind-sequential? x))
(defn ident?
  "`ident?`: a keyword or a symbol." [x] (kind-ident? x))
(defn ref-type? [x] (kind-ref-type? x))
(defn coll? [x] (kind-coll? x))


;; ── the sequence protocol ─────────────────────────────────────────────────
; One classifier decides what `x` is; every operation below asks it once. The
; Elixir runtime answers the same questions in the clause heads of seven
; independent multi-clause functions, each carrying the ordering rule as a
; comment.

(defn first [x] (k-first x))
(defn rest [x] (k-rest x))
(defn next
  "Clojure `next` ≡ `(seq (rest coll))`: nil when the remainder is empty,
   where `rest` returns an empty seq. Every recursive seq function in
   core.jank tests `(if (next xs) …)`, so the nil-vs-empty split is the
   contract. Over a LazySeq it forces exactly one cell and returns the tail
   without realizing the next one." [x] (k-next x))
(defn seq
  "Clojure `seq`: nil for empty, the collection (or the lazy seq) otherwise." [x] (k-seq x))
(defn count [x] (k-count x))
(defn nth
  "Lenient element access for sequential destructuring: nil-safe, out-of-range gives nil."
  ; `k-nth`'s fast paths, so the common access costs no second call.
  ([x i]
   (cond
     (and (ec.core.types/integer? i) (ec.core.compare/>= i 0))
     (cond (ec.core.types/list? x) (nth-list x i)
           (and (ec.core.types/map? x) (ec.core.compare/= (maps/get :__struct__ x nil) :"Elixir.BeamLisp.Vector"))
           (BeamLisp.Vector/nth x i)
           :else (k-nth x i))
     :else (k-nth x i)))
  ([x i default] (k-nth x i default)))
(defn empty? [x] (k-empty? x))
(defn take
  "Clojure `take`: force minimally, return a realized list." [n x] (k-take n x))
(defn drop
  "RT's `drop/2`, in RT's argument order `(coll, n)` — NOT Clojure's. The
   compiler's sequential destructuring emits `(mod-rt/drop whole n)` for `[a &
   more]`; Clojure's `(drop n coll)` is `drop_clj`, the var `core/drop` is
   seeded with. The port had this as `[n x]`, which the oracle could not see:
   its row called both runtimes in the same wrong order."
  [coll n] (k-drop n coll))
(defn cons [x xs] (k-cons x xs))
(defn splice [spliced tail] (k-splice spliced tail))
(defn list-star [x xs] (k-list-star x xs))
(defn list-star-0 [] nil)

; `doall`/`dorun` are NOT here yet on purpose: the Elixir runtime's `doall`
; FORCES its argument and returns it unchanged, while the kernel's `k-doall`
; returns a realized list. The oracle caught that mis-mapping. They belong with
; the lazy group, where forcing and return shape are decided together.

;; ── one comparison, one equality ───────────────────────────────────────────
; `=` is DEFINED as `(compare a b) == 0`, so the two can never disagree — which
; is the whole bug class (BUG-018/019) this cutover removes by construction.
; In the Elixir runtime they are two hand-ordered tables that have to be kept in
; step.

(defn compare
  "`(compare a b)` — a total order over the common beam-lisp types,
   mirroring Clojure: nil < false < true < numbers < strings < symbols <
   keywords < collections < anything else. Within a type, natural order
   (numeric, lexicographic, element-wise for collections). Not covered:
   the JVM-specific interop cases (chars, regexes, other Java types) —
   those fall to a generic rank." [a b] (k-compare a b))
(defn eqv [a b] (k-eqv a b))

;; ── the ported surface ─────────────────────────────────────────────────────
; Grown name by name, alongside the implementation that owns each one. A name
; appears here only when its owner exists — the link table is consulted on
; INVOCATION, never at compile time, so a facade that claimed a name it could
; not serve would fail at runtime and nowhere else.
;
; `rt.read` is deliberately ABSENT: its owner exists and loads, but it answers
; wrongly (its probe raises), and a name in the facade has to answer.
;
; ALSO ABSENT, each because the differential gate disagrees with it (counts are
; failures out of 24 corpus values, measured before removal):
;
;   the printer group   print-str 23, print-readably 24, name-of 24,
;                       namespace-of 24 — the port is unfinished
;   invocable?          28 across two arities: it answers true where the runtime
;                       being replaced answers false, so it is too permissive.
;                       SEED-CRITICAL, and the reason a name does not get wired
;                       because a probe passed.
;   sort                7 — returns lists of vectors where the runtime returns
;                       2-tuple entries, and () where it returns []
;   struct?, associative?  1 each — both answer false for a Decimal, which the
;                       runtime answers true for
;
; The per-group probes these came from all PASSED. Their corpora were written by
; the same worker that wrote the code, over the values it happened to think of;
; the 24-value corpus here was written first and is broader. A test and its
; subject sharing an author is not a test.

;; calls
(defn invoke [f args] (call-invoke f args))
(defn multi-fn
  ([clauses] (call-multi-fn clauses))
  ([clauses spec] (call-multi-fn clauses spec)))
(defn call-shape-error [f arity] (call-call-shape-error f arity))
(defn remote-fun [m f] (call-remote-fun m f))
(defn apply-to [f args] (call-apply-to f args))
(defn apply-variadic [f n args] (call-apply-variadic f n args))
(defn boolean
  "`boolean`: coercive truthiness — `true` for anything but `nil`/`false`." [x] (call-boolean x))
(defn seq?
  "`seq?`: a sequence — a proper list or a lazy seq, never a vector." [x] (call-seq? x))
(defn list?
  "`list?`: a proper list (incl. the empty list) — never a vector, map, or nil." [x] (call-list? x))
(defn transientable?
  "jank's `transientable?`: whether a collection supports `(transient coll)`.
   Mirrors `BeamLisp.Transient.transient/1` exactly, so it can never lie and
   silently send `into` down the wrong path: beam-lisp vectors, sets, and maps
   (a map on the BEAM is any struct or plain map) get a transient view; lists,
   lazy seqs, and non-collections do not. `(transient coll)` and this predicate
   must stay in lockstep — a drift here is exactly the silent-slow/ silent-wrong
   bug the doc warns about." [x] (call-transientable? x))
(defn sorted?
  "`sorted?`: true for an ordered map or set." [x] (call-sorted? x))
(defn identical? [a b] (call-identical? a b))
(defn not- [x] (call-not- x))
(defn invocable? [v arity] (call-invocable? v arity))
(defn struct?
  "`struct?`: a user/foreign BEAM struct — a bl record OR a foreign struct (a
   `%Date{}`, `%ReqLLM.Response{}`). FALSE for beam-lisp's own collection
   structs (vector, set, sorted map/set, lazy-seq) and reference types, which
   are the language's values rather than structs a program inspects." [x] (call-struct? x))
(defn associative?
  "`associative?`: a value fields can be read from by key or index — a bl map,
   a bl record, a foreign struct, or a vector. The predicate to branch on when
   the question is \"can I `get` into this?\", where `map?` is the wrong one
   because it excludes foreign structs that `Map/get` reads fine." [x] (call-associative? x))

;; collections
(defn get
  ([m key] (coll-get m key))
  ([m key default] (coll-get m key default)))
(defn conj
  "Clojure `conj`: prepend to a list, append to a vector — one item or many,
   `(conj coll x & xs)`, each added in order as by repeated `conj`."
  ([coll] (coll-conj coll))
  ; `coll-conj`'s fast paths, so the common call costs no second call.
  ([coll x]
   (cond
     (ec.core.types/list? coll) (raw-cons x coll)
     (and (ec.core.types/map? coll) (ec.core.compare/= (maps/get :__struct__ coll nil) :"Elixir.BeamLisp.Vector"))
     (BeamLisp.Vector/conj coll x)
     :else (coll-conj coll x)))
  ([coll x & xs] (coll-conj-variadic coll x xs)))
(defn contains?
  "`contains?`: KEY membership for maps, index-in-range for vectors — never
   value membership (the classic Clojure trap)." [coll k] (coll-contains? coll k))
(defn assoc
  "Clojure `assoc`: maps get a key update, vectors an index update (append at count)." [m k v] (coll-assoc m k v))
(defn assoc-variadic [m k v ks] (coll-assoc-variadic m k v ks))
(defn disj
  "`(disj set x & xs)` — the set without x (and xs); idempotent."
  ([s] s)
  ([s k] (coll-disj s k))
  ([s k & ks] (coll-disj-variadic s k ks)))
(defn set
  "`(set coll)` — a set of the distinct elements of coll; a set input is returned unchanged." [coll] (coll-set coll))
(defn find
  "`find`: the map entry for `k` in map `m` as a `[key value]` vector, else nil." [coll k] (coll-find coll k))
(defn peek [coll] (coll-peek coll))
(defn pop [coll] (coll-pop coll))
(defn last-key
  "`(last-key coll)` — the largest key/member, or nil when empty. O(log n)." [coll] (coll-last-key coll))
(defn last-entry
  "`(last-entry m)` — the largest `[k v]` entry of a sorted map, or nil." [coll] (coll-last-entry coll))

;; numbers
(defn rem
  "Clojure `rem`: the remainder of a/b, with the sign of the *dividend* a.
   This is deliberately not `mod` (sign of the divisor) — the two differ on
   negative operands, which is why upstream defines `mod` in terms of `rem`.
   Elixir's `rem` is Erlang's, which is exactly Clojure's: rem(-7, 3) is -1." [a b] (num-rem a b))
(defn bit-not [x] (num-bit-not x))
(defn even? [x] (num-even? x))
(defn odd? [x] (num-odd? x))
(defn nan? [x] (num-nan? x))
(defn zero? [x] (num-zero? x))
(defn pos? [x] (num-pos? x))
(defn neg? [x] (num-neg? x))
(defn promoting-inc [x] (num-promoting-inc x))
(defn ratio? [x] (num-ratio? x))

;; the hash boundary
(defn hash-key [x] (hash-hash-key x))

;; the fold
(defn reduce [f init coll] (reduce-reduce f init coll))
(defn reduced
  "jank's `cpp/jank.runtime.reduced`: wrap x so a `reduce` terminates early with it." [x] (reduce-reduced x))
(defn reduced?
  "jank's `cpp/jank.runtime.is_reduced`: true exactly for a reduced wrapper." [x] (reduce-reduced? x))

;; printing, names and stringification
; Both spellings live here, like everything else: the kebab name is what
; beam-lisp source writes, the snake name is what the compiler's literal
; lowers, the `core` link table and `lib/**/*.ex` write. Writing only the
; snake one is a real defect and it was MINE — `rt/name-of` raised
; "undefined var" from BL while the contract's `name_of` worked.
; `str` is exported at ZERO arity because in the Elixir runtime it is a VALUE:
; the `core` link table maps the name to `str/0`, and the call site's argument
; count is what selects the variadic clause inside `multi_fn`. `to-str/1` is not
; here — RT keeps it private, and the contract does not name it.
(defn print-str [x] (print-print-str x))
(defn print-readably [x] (print-print-readably x))
(defn println
  ([] (print-println))
  ([x] (print-println x)))
(defn println-multi [x rest] (print-println-multi x rest))
(defn name-of [x] (print-name-of x))
(defn namespace-of [x] (print-namespace-of x))
(defn keyword-of [ns name] (print-keyword-of ns name))
(defn gensym
  ([] (print-gensym))
  ([prefix] (print-gensym prefix)))
(defn str [] (str-0))
(defn str_v
  "The LINKED `str`: the call site's arguments as one list, exactly what the
   variadic clause of `str-0`'s value receives."
  [args]
  (map-join "" args (fn [v] (to-str v))))

; `drop-clj` is the Clojure-ordered `(drop n coll)`, which is the order the
; `core` link table binds the name `drop` to; the compiler lowers `:drop`
; directly. Both spellings name the same walk here, and the oracle checks it.
;; the reader's two registries
; A reader macro is keyed by a single dispatch CHARACTER and stores the NAME;
; a data reader is keyed by a TAG NAME and stores the WHOLE symbol. The
; asymmetry is RT's and is the kind of thing a reader of either function has to
; be told, so it is stated here rather than discovered.
(defn read-data
  "`(read-data s)` — read ONE form of source as DATA. Never evaluates.

   This is the seam a model-written definition crosses (`spell.run`): source
   arrives as text, and the only safe thing to do with text is READ it — the
   reader's atom guard (PLAN-009) bounds what reading can intern, and no form
   is ever compiled or called. Errors raise SyntaxError, which the ladder
   catches and reports as a rung-1 refusal." [source] (read-read-data source))
(defn reader-macro [char] (read-reader-macro char))
(defn reader-macro! [char sym] (read-reader-macro! char sym))
(defn data-reader [tag] (read-data-reader tag))
(defn data-reader!
  "`(data-reader! \"d\" 'datom/read-query)` registers a data-reader so
   `#d[…]` reads as `(datom/read-query […])`. Rebindable, like
   `reader-macro!`, and registered from beam-lisp source rather than wired
   into the reader." [tag sym] (read-data-reader! tag sym))

(defn drop-clj [n coll] (k-drop n coll))

;; laziness
(defn map [f coll] (lazy--map f coll))
(defn map-multi [f c1 rest] (lazy-map-multi f c1 rest))
(defn filter [pred coll] (lazy-filter pred coll))

(defn core_filter_2?
  "Whether invocation at arity two selects the runtime's filter intrinsic.
   Compare actual captures, not an Env name or author-supplied proof marker."
  [f]
  (let [intrinsic (ec.core.functions/capture :Elixir.BeamLisp.Ns.Rt :filter 2)]
    (cond
      (ec.core.types/fn? f 2) (ec.core.compare/= f intrinsic)
      (and (ec.core.types/tuple? f) (ec.core.compare/equivalent? 3 (ec.core.collections.tuple/size f))
           (ec.core.compare/equivalent? :"$blfn" (ec.core.collections.tuple/element-at-1 1 f))
           (ec.core.types/map? (ec.core.collections.tuple/element-at-1 2 f)))
        (ec.core.compare/= intrinsic (maps/get 2 (ec.core.collections.tuple/element-at-1 2 f) nil))
      :else false)))
(defn take-while [pred coll] (lazy-take-while pred coll))
(defn drop-while [pred coll] (lazy-drop-while pred coll))
(defn doall
  "`(doall coll)` fully realizes a lazy seq, returning it. A
   partially-realized improper list (`[h | LazySeq]` — what cons onto a
   lazy tail yields) is realized to a proper list too, so a lazy
   interleave / interpose result survives doall and the printer; a proper
   list is returned unchanged." [coll] (lazy-doall coll))
(defn dorun
  "`(dorun coll)` forces a lazy seq for side effects, returning nil." [coll] (lazy-dorun coll))
(defn map-xform [f] (lazy-map-xform f))
(defn filter-xform [pred] (lazy-filter-xform pred))
(defn take-xform [n] (lazy-take-xform n))
(defn iterate
  "`(iterate f x)` yields x, (f x), (f (f x)), … forever, lazily." [f x] (lazy-iterate f x))
(defn repeat
  "`(repeat x)` is infinite and lazy; `(repeat n x)` is a realized list."
  ([x] (lazy-repeat x))
  ([n x] (lazy-repeat n x)))
(defn cycle
  "`(cycle coll)` repeats `coll` forever, lazily." [coll] (lazy-cycle coll))
(defn range
  "`(range)` is an infinite lazy seq. Bounded `(range end)` and
   `(range start end)` are lazy too, so `(take 5 (map f (range 1000000)))`
   realizes only the chunk `take` asks for instead of every element. An
   empty or exhausted range is an empty lazy seq (`()`), not a `[]` vector."
  ([] (lazy-range))
  ([end] (lazy-range end))
  ([start end] (lazy-range start end)))
(defn subseq
  "`(subseq coll start stop)` — ascending elements between inclusive bounds.

   `nil` bounds are unbounded. A sorted set yields members; a sorted map
   yields `[k v]` entries. The scan starts AT the lower bound rather than
   filtering from the beginning — the property index range-scans need." [coll start stop] (lazy-subseq coll start stop))
(defn rsubseq
  "`(rsubseq coll start stop)` — as `subseq`, descending." [coll start stop] (lazy-rsubseq coll start stop))
(defn tree-seq
  "`(tree-seq branch? children root)` — depth-first traversal of the tree
   rooted at `root`, yielding `root` then each child subtree in turn.
   Realized eagerly (a finite flatten input); Clojure's is lazy, but the
   emitted sequence is identical." [branch? children root] (lazy-tree-seq branch? children root))


;; sorting and concatenation
; `sort` and `concat` are the two collection operations whose RESULT is a
; sequence the caller walks, so both live with the laziness group: `concat`
; yields lazily and `sort` returns a list.
(defn sort
  "`(sort coll)` / `(sort comp coll)` — a stable sorted seq (a list)."
  ([coll] (coll-sort coll))
  ([comp coll] (coll-sort comp coll)))
(defn concat
  "`(concat & seqs)` — a lazy seq of every input, in order." [seqs] (lazy-concat seqs))

;; sorted collections
(defn sorted-set [coll] (sorted-sorted-set coll))
(defn sorted-set-of
  "`(sorted-set-of coll)` — an ordered set of a collection's distinct elements." [coll] (sorted-sorted-set-of coll))
(defn sorted-set? [x] (sorted-sorted-set? x))
(defn sorted-map [coll] (sorted-sorted-map coll))
(defn sorted-map-of
  "`(sorted-map-of coll)` — an ordered map from a collection of `[k v]` entries." [coll] (sorted-sorted-map-of coll))
(defn sorted-map? [x] (sorted-sorted-map? x))
(defn sorted-dissoc
  "`(sorted-dissoc m k)` — an ordered map without `k` (idempotent).

   Exists because `dissoc` in `runtime/bootstrap/core.ec` reaches for `Map/delete`, which
   on a SortedMap would delete a struct FIELD (or silently no-op) rather
   than a tree entry — leaving the key still present. core dispatches here
   for ordered maps." [m k] (sorted-sorted-dissoc m k))

;; ── the two spellings of one member ────────────────────────────────────────
; A member of a BL namespace is an Erlang atom spelled as it was written, so
; `(defn hash-key …)` exports `hash-key`. Nothing munges: `slash-target`
; (compiler.bl:442) passes the member text through literally whether it resolved
; the prefix to a namespace or to a host module. But the compiler's OWN literal
; lowers name the runtime with `_` (`:hash_key` at :592, `:invoke` at :199,
; `:nth` at :1012, `:drop` at :1036, `:splice` at :2406), every `lib/**/*.ex`
; caller does (`RT.invoke/2`, `RT.hash_key/1`, `RT.seed_core/0`), and the VALUES
; of the `core` link table do (`"print-str" => :print_str`).
;
; So after the cutover the module is named two ways by two conventions that both
; genuinely exist, and a name it does not export is a call site that breaks at
; RUNTIME, not at compile time — the link table is consulted on invocation. An
; alias costs one line and no runtime (it delegates straight to the owner, like
; the kebab line above it); a missing export costs a broken build.
;
; (The deeper fix is to munge at the boundary the way Clojure munges `-` to `_`
; for the JVM, so there is ONE spelling in source. That is a change to `Emit`
; with bootstrap-wide blast radius, and it does not belong inside a cutover that
; has to land green. Noted, not smuggled in.)

(defn apply_to [f args] (call-apply-to f args))
(defn apply_variadic [f n args] (call-apply-variadic f n args))
(defn assoc_variadic [m k v ks] (coll-assoc-variadic m k v ks))
(defn conj_variadic [coll x xs] (coll-conj-variadic coll x xs))
(defn disj_variadic [coll k ks] (coll-disj-variadic coll k ks))
(defn bit_not [x] (num-bit-not x))
(defn call_shape_error [f arity] (call-call-shape-error f arity))
(defn drop_while [pred coll] (lazy-drop-while pred coll))
(defn filter_xform [pred] (lazy-filter-xform pred))
(defn hash_key [x] (hash-hash-key x))
(defn last_entry [coll] (coll-last-entry coll))
(defn last_key [coll] (coll-last-key coll))
(defn list_star [x xs] (k-list-star x xs))
(defn map_xform [f] (lazy-map-xform f))
(defn multi_fn
  ([clauses] (call-multi-fn clauses))
  ([clauses spec] (call-multi-fn clauses spec)))
(defn not_ [x] (call-not- x))
(defn promoting_inc [x] (num-promoting-inc x))
(defn remote_fun [m f] (call-remote-fun m f))
(defn sorted_dissoc [m k] (sorted-sorted-dissoc m k))
(defn sorted_map [coll] (sorted-sorted-map coll))
(defn sorted_map? [x] (sorted-sorted-map? x))
(defn sorted_map_of [coll] (sorted-sorted-map-of coll))
(defn sorted_set [coll] (sorted-sorted-set coll))
(defn sorted_set? [x] (sorted-sorted-set? x))
(defn sorted_set_of [coll] (sorted-sorted-set-of coll))
(defn take_while [pred coll] (lazy-take-while pred coll))
(defn take_xform [n] (lazy-take-xform n))
(defn tree_seq [branch? children root] (lazy-tree-seq branch? children root))
(defn map_multi [f c1 rest] (lazy-map-multi f c1 rest))
(defn print_str [x] (print-print-str x))
(defn print_readably [x] (print-print-readably x))
(defn println_multi [x rest] (print-println-multi x rest))
(defn name_of [x] (print-name-of x))
(defn namespace_of [x] (print-namespace-of x))
(defn keyword_of [ns name] (print-keyword-of ns name))
(defn drop_clj [n coll] (k-drop n coll))
(defn list_star_0 [] nil)
(defn read_data [source] (read-read-data source))
(defn reader_macro [char] (read-reader-macro char))
(defn reader_macro! [char sym] (read-reader-macro! char sym))
(defn data_reader [tag] (read-data-reader tag))
(defn data_reader! [tag sym] (read-data-reader! tag sym))



;; ── `seed_core` — the `core` table ───────────────────────────────────────
;
; Every name the prelude, the interop layer and the `cpp/*` slices resolve
; before any `.bl` has loaded. Two mechanisms, one table:
;
;   VALUE  `Env/intern` binds a var whose value is a CALLABLE; a call site that
;          is not linked goes through `invoke`, which reads the arity out of it.
;   LINK   `Env/put_link` writes `{module, %{arity => fun}, {min, fun} | nil}`;
;          the compiler turns a BARE call at a linked arity into a direct remote
;          call and never consults `invoke`.
;
; A row is `(name module fixed variadic how)`: `module` is `:rt` for this
; namespace or a host module atom, `fixed` maps arity → exported function,
; `variadic` is `(min fun)` or nil, and `how` says whether the row seeds the
; value, the link, or both. VALUE and LINK are derived from the same row, so
; they cannot drift; where they genuinely differ (`assoc` links only its fixed
; arity, `map`'s link has no transducer arity) the name has two rows.
;
; RULES THE TABLE ENCODES, each paid for once:
;   * A link at ONE arity makes the other arities unreachable — `invoke` is not
;     consulted. So `filter` has no link row; `take` links BOTH its arities.
;   * A value is a plain capture exactly when it has one fixed arity and no
;     variadic clause, otherwise the `{:"$blfn", fixed, {min, f}}` tag —
;     `Emit.fn_value/3`'s rule, so a seeded value and a compiled `defn` value
;     are the same shape.
;   * Every module is an ATOM. A link row is compiled into every namespace that
;     calls the name; a binary module there is an ANF validation failure in
;     code that never mentions the runtime.
;   * Nothing here runs at load. Loading `rt` must never touch `core`.

(defn- seed-rows
  "The `core` table. A FUNCTION returning a quoted literal, not a `def`: the
   literal is a constant in the beam, so `seed-core` reads it with no `Env`
   lookup — which matters because `seed-core` runs before anything, `rt`'s own
   init included, has interned a single var."
  []
  '(("identical?" :rt {2 :identical?} nil :both)
    ("first" :rt {1 :first} nil :both)
    ("rest" :rt {1 :rest} nil :both)
    ("seq" :rt {1 :seq} nil :both)
    ("next" :rt {1 :next} nil :both)
    ("count" :rt {1 :count} nil :both)
    ("empty?" :rt {1 :empty?} nil :both)
    ("cons" :rt {2 :cons} nil :both)
    ("conj" :rt {1 :conj 2 :conj} (2 :conj_variadic) :both)
    ("nth" :rt {2 :nth 3 :nth} nil :both)
    ("get" :rt {2 :get 3 :get} nil :both)
    ("assoc" :rt {3 :assoc} (3 :assoc_variadic) :value)
    ("assoc" :rt {3 :assoc} nil :link)
    ("apply" :rt {2 :apply_to} (2 :apply_variadic) :both)
    ("list*" :rt {0 :list_star_0} (1 :list_star) :both)
    ("println" :rt {0 :println 1 :println} (1 :println_multi) :value)
    ("pr-str" :rt {1 :print_readably} nil :both)
    ("print-str" :rt {1 :print_str} nil :both)
    ("gensym" :rt {0 :gensym 1 :gensym} nil :both)
    ("map" :rt {1 :map_xform 2 :map} (2 :map_multi) :value)
    ("map" :rt {2 :map} (2 :map_multi) :link)
    ("filter" :rt {1 :filter_xform 2 :filter} nil :value)
    ("range" :rt {0 :range 1 :range 2 :range} nil :both)
    ("iterate" :rt {2 :iterate} nil :both)
    ("repeat" :rt {1 :repeat 2 :repeat} nil :both)
    ("cycle" :rt {1 :cycle} nil :both)
    ("concat" :rt {} (0 :concat) :value)
    ; `str` stays a VALUE (seed-closures puts the multi-fn) and is ALSO linked:
    ; a bare `(str a b)` compiles to one direct `str_v([a, b])` instead of an
    ; `Env/fetch!` + `invoke` per call — the most-fetched var of a page render.
    ("str" :rt {} (0 :str_v) :link)
    ("take" :rt {1 :take_xform 2 :take} nil :both)
    ("drop" :rt {2 :drop_clj} nil :both)
    ("take-while" :rt {2 :take_while} nil :both)
    ("drop-while" :rt {2 :drop_while} nil :both)
    ("doall" :rt {1 :doall} nil :both)
    ("dorun" :rt {1 :dorun} nil :both)
    ("not" :rt {1 :not_} nil :both)
    ("even?" :rt {1 :even?} nil :both)
    ("odd?" :rt {1 :odd?} nil :both)
    ("zero?" :rt {1 :zero?} nil :both)
    ("pos?" :rt {1 :pos?} nil :both)
    ("neg?" :rt {1 :neg?} nil :both)
    ("rem" :rt {2 :rem} nil :value)
    ("rem" :erlang {2 :rem} nil :link)
    ("float?" :rt {1 :float?} nil :both)
    ("transientable?" :rt {1 :transientable?} nil :both)
    ("fn?" :rt {1 :fn?} nil :both)
    ("seq?" :rt {1 :seq?} nil :both)
    ("boolean" :rt {1 :boolean} nil :both)
    ("find" :rt {2 :find} nil :both)
    ("contains?" :rt {2 :contains?} nil :both)
    ("keyword?" :rt {1 :keyword?} nil :both)
    ("symbol?" :rt {1 :symbol?} nil :both)
    ("string?" :rt {1 :string?} nil :both)
    ("number?" :rt {1 :number?} nil :both)
    ("int?" :rt {1 :int?} nil :both)
    ("map?" :rt {1 :map?} nil :both)
    ("struct?" :rt {1 :struct?} nil :both)
    ("associative?" :rt {1 :associative?} nil :both)
    ("vector?" :rt {1 :vector?} nil :both)
    ("list?" :rt {1 :list?} nil :both)
    ("coll?" :rt {1 :coll?} nil :both)
    ("ident?" :rt {1 :ident?} nil :both)
    ("set" :rt {1 :set} nil :both)
    ("set?" :rt {1 :set?} nil :both)
    ("disj" :rt {1 :disj 2 :disj} (2 :disj_variadic) :both)
    ("sequential?" :rt {1 :sequential?} nil :both)
    ("sorted-map-of" :rt {1 :sorted_map_of} nil :both)
    ("sorted-set-of" :rt {1 :sorted_set_of} nil :both)
    ("sorted?" :rt {1 :sorted?} nil :both)
    ("last-key" :rt {1 :last_key} nil :both)
    ("last-entry" :rt {1 :last_entry} nil :both)
    ("subseq" :rt {3 :subseq} nil :both)
    ("rsubseq" :rt {3 :rsubseq} nil :both)
    ("sorted-map?" :rt {1 :sorted_map?} nil :both)
    ("sorted-set?" :rt {1 :sorted_set?} nil :both)
    ("sorted-dissoc" :rt {2 :sorted_dissoc} nil :both)
    ("tree-seq" :rt {3 :tree_seq} nil :both)
    ("compare" :rt {2 :compare} nil :both)
    ("sort" :rt {1 :sort 2 :sort} nil :both)
    ("reduced" :rt {1 :reduced} nil :value)
    ("reduced?" :rt {1 :reduced?} nil :value)
    ("reader-macro!" :rt {2 :reader_macro!} nil :both)
    ("data-reader!" :rt {2 :data_reader!} nil :both)
    ("read-data" :rt {1 :read_data} nil :both)
    ;; the numeric tower: values are the variadic closures below; the 2-arity
    ;; call sites link straight into BeamLisp.Num (Erlang spells `<=` as `=<`,
    ;; so no row names an :erlang comparison)
    ("+" :Elixir.BeamLisp.Num {2 :add} nil :link)
    ("-" :Elixir.BeamLisp.Num {1 :neg 2 :sub} nil :link)
    ("*" :Elixir.BeamLisp.Num {2 :mul} nil :link)
    ("/" :Elixir.BeamLisp.Num {2 :div} nil :link)
    ("<" :Elixir.BeamLisp.Num {2 :lt} nil :link)
    (">" :Elixir.BeamLisp.Num {2 :gt} nil :link)
    ("<=" :Elixir.BeamLisp.Num {2 :le} nil :link)
    (">=" :Elixir.BeamLisp.Num {2 :ge} nil :link)
    ("==" :Elixir.BeamLisp.Num {2 :num_eq} nil :link)
    ("=" :rt {2 :eqv} nil :link)
    ;; reference types
    ("atom" :Elixir.BeamLisp.Refs {1 :atom} nil :both)
    ("deref" :Elixir.BeamLisp.Refs {1 :deref 3 :deref} nil :both)
    ("swap!" :Elixir.BeamLisp.Refs {2 :swap!} (2 :swap!) :both)
    ("reset!" :Elixir.BeamLisp.Refs {2 :reset!} nil :both)
    ("compare-and-set!" :Elixir.BeamLisp.Refs {3 :compare_and_set!} nil :both)
    ("add-watch" :Elixir.BeamLisp.Refs {3 :add_watch!} nil :both)
    ("remove-watch" :Elixir.BeamLisp.Refs {2 :remove_watch!} nil :both)
    ("promise" :Elixir.BeamLisp.Refs {0 :promise} nil :both)
    ("deliver" :Elixir.BeamLisp.Refs {2 :deliver} nil :both)
    ("force" :Elixir.BeamLisp.Deferred {1 :force} nil :both)
    ("realized?" :Elixir.BeamLisp.Deferred {1 :realized?} nil :both)
    ("delay?" :Elixir.BeamLisp.Deferred {1 :delay?} nil :both)
    ("derived?" :Elixir.BeamLisp.Reactive {1 :derived?} nil :both)
    ("future?" :Elixir.BeamLisp.Refs {1 :future?} nil :both)
    ("future-cancel" :Elixir.BeamLisp.Refs {1 :future_cancel} nil :both)
    ("volatile!" :Elixir.BeamLisp.Refs {1 :volatile} nil :value)
    ("vreset!" :Elixir.BeamLisp.Refs {2 :vreset!} nil :value)
    ("vswap!" :Elixir.BeamLisp.Refs {2 :vswap!} (2 :vswap!) :value)
    ("volatile?" :Elixir.BeamLisp.Refs {1 :volatile?} nil :value)
    ;; transients
    ("transient" :Elixir.BeamLisp.Transient {1 :transient} nil :both)
    ("persistent!" :Elixir.BeamLisp.Transient {1 :persistent!} nil :both)
    ("conj!" :Elixir.BeamLisp.Transient {1 :conj! 2 :conj!} nil :both)
    ("assoc!" :Elixir.BeamLisp.Transient {3 :assoc!} nil :both)
    ("dissoc!" :Elixir.BeamLisp.Transient {2 :dissoc!} nil :both)
    ("hash-map" :Elixir.BeamLisp.Transient {0 :hash_map_empty} (2 :hash_map) :both)
    ;; the BEAM-native band: supervision and the generic process verbs
    ;; (`gen_server:call` works on any gen_server, so the bare names are ours)
    ("supervise" :Elixir.BeamLisp.Supervisor {2 :supervise 3 :supervise} nil :value)
    ("worker" :Elixir.BeamLisp.Supervisor {2 :worker 3 :worker} nil :value)
    ("start" :Elixir.BeamLisp.Server {1 :start 2 :start 3 :start} nil :value)
    ("start-link" :Elixir.BeamLisp.Server {1 :start_link 2 :start_link 3 :start_link} nil :value)
    ("call" :Elixir.BeamLisp.Server {2 :call 3 :call} nil :value)
    ("cast" :Elixir.BeamLisp.Server {2 :cast} nil :value)
    ("stop" :Elixir.BeamLisp.Server {1 :stop 2 :stop} nil :value)
    ("link" :erlang {1 :link} nil :value)))

; `cpp/*` interop: jank calls its C++ primitives under the `cpp` namespace, so
; the qualified name maps onto a BEAM function with the same semantics and
; upstream core.jank slices load unchanged. Values only.
(defn- seed-cpp-rows
  []
  '(("jank.runtime.name" :rt {1 :name_of} nil)
    ("jank.runtime.namespace_" :rt {1 :namespace_of} nil)
    ("jank.runtime.keyword" :rt {2 :keyword_of} nil)
    ("jank.runtime.reduce" :rt {3 :reduce} nil)
    ("jank.runtime.reduced" :rt {1 :reduced} nil)
    ("jank.runtime.is_reduced" :rt {1 :reduced?} nil)
    ("jank.runtime.peek" :rt {1 :peek} nil)
    ("jank.runtime.pop" :rt {1 :pop} nil)
    ("jank.runtime.promoting_inc" :rt {1 :promoting_inc} nil)
    ("jank.runtime.is_integer" :rt {1 :int?} nil)
    ("jank.runtime.is_ratio" :rt {1 :ratio?} nil)
    ("jank.runtime.is_big_decimal" :rt {1 :decimal?} nil)
    ("jank.runtime.is_sorted" :rt {1 :sorted?} nil)
    ("jank.runtime.is_nan" :rt {1 :nan?} nil)
    ("jank.runtime.is_list" :rt {1 :list?} nil)
    ("jank.runtime.volatile_" :Elixir.BeamLisp.Refs {1 :volatile} nil)
    ("jank.runtime.vreset" :Elixir.BeamLisp.Refs {2 :vreset!} nil)
    ("jank.runtime.vswap" :Elixir.BeamLisp.Refs {2 :vswap! 3 :vswap!} nil)
    ("jank.runtime.is_volatile" :Elixir.BeamLisp.Refs {1 :volatile?} nil)
    ("jank.runtime.bit_not" :rt {1 :bit_not} nil)))

(defn- row-module [m] (if (ec.core.compare/equivalent? m :rt) :"Elixir.BeamLisp.Ns.Rt" m))

(defn- row-variadic [v] (if (ec.core.types/list? v) (ec.core.collections.tuple/from-list v) nil))

(defn- fn-value
  "The callable a row names — `Emit.fn_value/3`'s rule, over external funs, so
   a seeded value and a compiled `defn` value have one shape."
  [mod fixed variadic]
  (let [capture (fn [a f] (ec.core.functions/capture mod f a))]
    (if (and (ec.core.compare/equivalent? 1 (ec.core.collections.map/size fixed)) (ec.core.compare/equivalent? nil variadic))
      (let [pair (ec.core.collections.seq/first (maps/to_list fixed))]
        (capture (ec.core.collections.tuple/element-at-1 1 pair) (ec.core.collections.tuple/element-at-1 2 pair)))
      (multi-fn (maps/map (fn [a f] (capture a f)) fixed)
                (if (ec.core.compare/equivalent? nil variadic)
                  nil
                  (let [mn (ec.core.collections.tuple/element-at-1 1 variadic)]
                    (tuple2 mn (capture (ec.core.numbers/+ mn 1) (ec.core.collections.tuple/element-at-1 2 variadic)))))))))

(defn- seed-row [ns row how]
  (let [name (lists/nth 1 row)
        mod (row-module (lists/nth 2 row))
        fixed (lists/nth 3 row)
        variadic (row-variadic (lists/nth 4 row))]
    (when (ec.core.compare/not= how :link)
      (BeamLisp.Env/intern ns name (fn-value mod fixed variadic)))
    (when (ec.core.compare/not= how :value)
      (BeamLisp.Env/put_link ns name (tuple3 mod fixed variadic)))))

; `(< 1 2 3)` is a chain: 1 < 2 AND 2 < 3.
(defn- chain-of
  "`(< a b c)` is `(and (< a b) (< b c))`: `op` over each adjacent pair,
   stopping at the first false."
  [op]
  (multi-fn {1 (fn [_] true)
             2 (fn [a b] (op a b))}
            (tuple2 1 (fn [x rest]
              (loop [a x ys rest]
                (cond
                  (ec.core.compare/equivalent? ys ()) true
                  (op a (ec.core.collections.seq/first ys)) (recur (ec.core.collections.seq/first ys) (ec.core.collections.seq/rest ys))
                  :else false))))))

(defn- fold-left [op x rest]
  (lists/foldl (fn [e acc] (op acc e)) x rest))

(defn- seed-closures
  "The `core` values that are closures over a host operation rather than an
   export: the variadic arithmetic and comparison chains, `str`, and the process
   verbs that thread the calling namespace or a fixed argument."
  []
  (let [put (fn [name v] (BeamLisp.Env/intern "core" name v))
        add2 (fn [a b] (BeamLisp.Num/add a b))
        mul2 (fn [a b] (BeamLisp.Num/mul a b))
        sub2 (fn [a b] (BeamLisp.Num/sub a b))
        div2 (fn [a b] (BeamLisp.Num/div a b))]
    (put "+" (multi-fn {0 (fn [] 0)
                        1 (fn [x] (BeamLisp.Num/add 0 x))
                        2 add2
                        3 (fn [a b c] (BeamLisp.Num/add (BeamLisp.Num/add a b) c))}
                       (tuple2 0 (fn [args] (fold-left add2 0 args)))))
    (put "*" (multi-fn {0 (fn [] 1)
                        1 (fn [x] (BeamLisp.Num/mul 1 x))
                        2 mul2
                        3 (fn [a b c] (BeamLisp.Num/mul (BeamLisp.Num/mul a b) c))}
                       (tuple2 0 (fn [args] (fold-left mul2 1 args)))))
    (put "-" (multi-fn {1 (fn [x] (BeamLisp.Num/neg x))
                        2 sub2
                        3 (fn [a b c] (BeamLisp.Num/sub (BeamLisp.Num/sub a b) c))}
                       (tuple2 1 (fn [x rest]
                         (if (ec.core.compare/equivalent? rest ()) (BeamLisp.Num/neg x) (fold-left sub2 x rest))))))
    (put "/" (multi-fn {1 (fn [x] (BeamLisp.Num/div 1 x))
                        2 div2
                        3 (fn [a b c] (BeamLisp.Num/div (BeamLisp.Num/div a b) c))}
                       (tuple2 1 (fn [x rest]
                         (if (ec.core.compare/equivalent? rest ()) (BeamLisp.Num/div 1 x) (fold-left div2 x rest))))))
    (put "<" (chain-of (fn [a b] (BeamLisp.Num/lt a b))))
    (put ">" (chain-of (fn [a b] (BeamLisp.Num/gt a b))))
    (put "<=" (chain-of (fn [a b] (BeamLisp.Num/le a b))))
    (put ">=" (chain-of (fn [a b] (BeamLisp.Num/ge a b))))
    (put "==" (chain-of (fn [a b] (BeamLisp.Num/num_eq a b))))
    (put "=" (chain-of (fn [a b] (eqv a b))))
    ; `str` is a VALUE: the call site's argument count selects the variadic
    ; clause inside the multi-fn, so the constructor is called once, here.
    (put "str" (str))
    (put "trace" (multi-fn {2 (fn [sym h] (BeamLisp.Trace/trace (BeamLisp.Env/current_ns) sym h))
                            3 (fn [sym h opts] (BeamLisp.Trace/trace (BeamLisp.Env/current_ns) sym h opts))}))
    (put "untrace" (fn [sym] (BeamLisp.Trace/untrace (BeamLisp.Env/current_ns) sym)))
    (put "monitor" (fn [p] (ec.system.process/watch :process p)))
    (put "kill" (fn [p] (ec.system.process/exit p :kill)))))

(defn seed-core
  "Seed `core` (and `cpp`) with the primitives, BEFORE the prelude loads — the
   prelude's own init calls them. Writes into the CURRENT env, so a forked env
   can hold a whole second table (that is how `seed-diff.bl` checks this one)."
  []
  (lists/foreach (fn [row] (seed-row "core" row (lists/last row))) (seed-rows))
  (lists/foreach (fn [row] (seed-row "cpp" row :value)) (seed-cpp-rows))
  (seed-closures)
  :ok)

(defn seed-core-only
  "Seed only the requested `core` and `cpp` names (for tree-shaken JS builds)."
  [core-keep cpp-keep]
  (lists/foreach
    (fn [row]
      (when (BeamLisp.Set/member? core-keep (lists/nth 1 row))
        (seed-row "core" row :value)))
    (seed-rows))
  (lists/foreach
    (fn [row]
      (when (BeamLisp.Set/member? cpp-keep (lists/nth 1 row))
        (seed-row "cpp" row :value)))
    (seed-cpp-rows))
  (seed-closures)
  :ok)

;; ── the contract's spelling ───────────────────────────────────────────────
; `lib/beam_lisp.ex` calls `seed_core/0`: an underscore, like the rest of the
; contract. Both spellings are exports of this module.
(defn seed_core [] (seed-core))
