; beam-lisp prelude — jank-flavored Clojure, self-hosted on the BEAM.
;
; These defs compile through the same pipeline as user code; the only
; primitives they lean on are seeded by `rt` (packages/compiler/lib/rt.ec).
; Long-term this file converges on jank's own core.jank — same
; language, same names, same semantics.
;
; The `(ns core)` head is load-bearing, not decoration: it makes
; `mix compile.beam_lisp` emit this file as `BeamLisp.Ns.Core` with a
; `__bl_init__/0` hook, so `BeamLisp.init/0` loads the prelude from a
; `.beam` (~20ms) instead of recompiling 65KB of source on every boot
; (~6s). Without it, these defs compiled into the `user` namespace and
; no core module was ever produced.

(ns core)

(defn identity "Returns its argument unchanged." [x] x)

(defn inc [x] (+ x 1))
(defn dec [x] (- x 1))

(defn nil?
  "True exactly for nil — and for a `{:meta nil m}` reader wrapper, which is
   nil carrying metadata and is `=` to nil. The common answers stay cheap: nil
   is the identity test, and a non-tuple can never be a metadata wrapper, so
   only a tuple reaches the equality protocol (whose fast path unwraps the
   wrapper). This is `=`'s answer, not a truthiness test: a `{:meta nil m}`
   wrapper is nil? but still a truthy value, and some? complements nil?."
  [x]
  (cond
    (ec.core.compare/= x nil) true
    (ec.core.types/tuple? x) (= x nil)
    :else false))
(defn not= [a b] (not (= a b)))
(defn some? [x] (not (nil? x)))
; `is?` reads as intent when discriminating a sum-type arm: (is? (:on mode))
; = "the :on arm is present". A straight alias of some? — (:tag x) is nil unless
; x is that arm, so presence IS the discriminant, in plain bl and in the checker.
(defn is? [x] (some? x))
(defn boolean? "true exactly for `true` and `false`." [x] (or (= x true) (= x false)))

; --- clojure.core numeric/boolean predicates (were compat-only) ---
(defn integer? "clojure.core `integer?`: an integer." [x] (ec.core.types/integer? x))
(defn true? "true exactly for the value true." [x] (ec.core.compare/= x true))
(defn false? "true exactly for the value false." [x] (ec.core.compare/= x false))
(defn double? "clojure.core `double?`: a float (BEAM floats are doubles)." [x] (ec.core.types/float? x))
(defn pos-int? "a positive integer." [x] (and (ec.core.types/integer? x) (ec.core.compare/> x 0)))
(defn neg-int? "a negative integer." [x] (and (ec.core.types/integer? x) (ec.core.compare/< x 0)))
(defn nat-int? "a non-negative integer." [x] (and (ec.core.types/integer? x) (ec.core.compare/>= x 0)))

; --- sequences (RT prims) ---
; map/filter/range/take/drop & friends are seeded Elixir prims (see
; BeamLisp.Ns.Rt), not defs here: they are *hybrid* — a realized input
; (list/vector) flows through the strict Enum path, a LazySeq input
; composes lazily, so `(take 5 (map f (range)))` never realizes more
; than it needs. `reduce`/`every?`/`second`/`zipmap` stay self-hosted.

(defn reduce
  ([f xs]
    ; fold without an initial accumulator: `(reduce f [x y z])` ≡ `(f (f x y) z)`;
    ; empty coll calls `(f)` — this is what comp's `(reduce comp (list* f g fs))` needs.
    (if (empty? xs)
      (f)
      (reduce f (first xs) (rest xs))))
  ([f acc xs]
    ; One representation-directed storage walk. Root LazySeq retains its
    ; intrinsic memo/sentinel path, without an extra head read.
    ;
    ; For other inputs, :compat envelopes user accumulators and consults the
    ; live core/reduced? after each callback and at exhaustion. A rebinding
    ; during traversal takes effect; a halting payload is dereferenced once.
    ; The adapter also preserves unsupported improper-tail count errors and
    ; the existing single-nil callback for a nonempty foreign struct.
    ;
    ; The nonlazy empty? boundary preserves root refusals and initial Reduced
    ; handling. Collection-specific walks stay in RT, not a second core loop.

    (if (BeamLisp.LazySeq/lazy? xs)
      (BeamLisp.Ns.Rt/k-reduce f acc xs)
      (if (empty? xs)
        (if (reduced? acc) (deref acc) acc)
        (BeamLisp.Ns.Rt/k-reduce f acc xs :compat)))))

(defn second [xs] (let [[_ b] xs] b))

; key/val read a `[k v]` map entry (as seq/find yield); `some` returns
; the first logical-true result of a predicate. These mirror jank's
; core.jank (slices 12/08) so upstream fns like merge-with that call
; them resolve from `core` at call time.
(defn key [e] (first e))
(defn val [e] (second e))

(defn some
  "Returns the first logical true value of (selector x) for any x in coll,
   else nil."
  [selector coll]
  ; One kernel fold that HALTS at the first truthy answer: `selector` runs on
  ; the same prefix, in the same order, as the `seq`/`first`/`next` walk did,
  ; without re-classifying the collection at every step.
  (BeamLisp.Ns.Rt/k-reduce
    (fn [_ x] (let [v (selector x)] (if v (BeamLisp.Ns.Rt/reduced v) nil)))
    nil coll))

(defn complement
  "Takes a fn f and returns a fn that takes the same arguments as f and
   returns the opposite truth value."
  [f]
  (fn
    ([] (not (f)))
    ([x] (not (f x)))
    ([x y] (not (f x y)))
    ([x y & zs] (not (apply f x y zs)))))

(defn list [& xs] xs)

(defn zipmap
  "Builds a map from parallel keys and values.

   Uses `assoc` rather than a raw `Map/put`: keys must be normalized for
   hashing (metadata is invisible to `=`, so it must be invisible to
   lookup), and `assoc` is where that happens."
  ( [ks vs]
    (loop [ks ks vs vs acc {}]
      (if (empty? ks)
        acc
        (recur (rest ks) (rest vs) (assoc acc (first ks) (first vs)))))))

(defn every?
  ( [f xs]
    (if (empty? xs)
      true
      (if (f (first xs))
        (every? f (rest xs))
        false))))

; the two negations Clojure ships alongside every?/some — pure derivations.
(defn not-every? [f xs] (not (every? f xs)))
(defn not-any?   [f xs] (nil? (some f xs)))

; --- lazy sequences ---
; `lazy-seq` wraps its body in a thunk; BeamLisp.LazySeq realizes it at
; most once and caches the result. The body should return nil (empty)
; or a cons whose tail is again a lazy seq.
(defmacro lazy-seq [& body]
  `(BeamLisp.LazySeq/from_fun (fn [] ~@body)))

; `delay` defers its body to the first `force`, then remembers the value.
; It is the value-shaped sibling of `lazy-seq`: same native memo cell, so
; concurrent forces of one delay run the body once, but a delay is not a seq
; and its value is returned as-is (a vector stays a vector). `@d` forces too.
(defmacro delay [& body]
  `(BeamLisp.Deferred/delay (fn [] ~@body)))

; `derived` builds a value computed from other references (atoms or deriveds).
; `(derived [a b] body)` recomputes body only when @a or @b actually changes;
; inside body each dep name is bound to its CURRENT dereferenced value. Reading
; is pull-based: `swap!`-ing a dependency costs nothing, and the recompute
; happens on the next `@d`. Staleness flows through a chain of deriveds on
; demand. No push, no glitch-freedom guarantee -- like Clojure's add-watch.
(defmacro derived [deps & body]
  `(BeamLisp.Reactive/derive
     [~@deps]
     (fn [] (let [~@(mapcat (fn [d] [d (list 'deref d)]) deps)]
              ~@body))))

; --- control flow, as macros ---
; The macro system earns its keep here: cond/case/when/and/or are
; not compiler features, they're beam-lisp code that writes
; beam-lisp code. Auto-gensym (`x#` inside a backquote, `(gensym)`) is
; what keeps their temporaries from capturing user locals.

(defmacro cond [& clauses]
  (if (empty? clauses)
    nil
    (if (= (first clauses) :else)
      (second clauses)
      `(if ~(first clauses)
         ~(second clauses)
         (cond ~@(rest (rest clauses)))))))

(defmacro when [test & body]
  `(if ~test (do ~@body) nil))

(defmacro when-not [test & body]
  `(if ~test nil (do ~@body)))

; --- the z3 fragment forms, so a predicate reads the SAME in bl and SMT ---
; veritas escalates z3 → enumerate → sample; a predicate that falls to the bl
; fallback MUST still evaluate. `ite` and `=>` are z3 primitives; give them a bl
; meaning so the same source is honest in both evaluators (no spurious refute).

; z3's (ite c t e) is a LAZY conditional — delegate to `if`, which already only
; evaluates the taken branch. Aliasing keeps the two semantics identical.
(defmacro ite [c t e]
  `(if ~c ~t ~e))

; logical implication (=> a b) ≡ (or (not a) b). A macro so it stays lazy in b,
; matching z3's classical implication over bools.
(defmacro => [a b]
  `(or (not ~a) ~b))

(defmacro declare
  "Defines each name as an unbound var, so a function may refer to another
   defined later in the file. Clojure marks these ^:declared; here the point
   is simply that the var EXISTS at compile time — mutually recursive
   definitions and forward references (which navigator libraries lean on
   heavily) need the name to resolve before its value is known."
  [& names]
  ; a name that already HAS a var (a warm VM recompiling the file — the
  ; toolchain rebuilds lower.bl while the lowerer is live) keeps its value:
  ; resetting it to nil would swap a running pipeline's fn for a placeholder
  ; mid-compile (PLAN-086 E2: `(declare lower-anf)` nil-ed the lowerer the
  ; new eval_form was about to call). First declaration still interns the var
  ; (value nil) so forward references resolve.
  ; the current ns IS the caller's ns: macros expand while the calling file
  ; compiles, with in_ns already set by its (ns …) form
  (let [ns (BeamLisp.Env/current_ns)]
    `(do ~@(map (fn [n] `(when-not (BeamLisp.Env/local_var? ~ns ~(str n))
                           (def ~n nil)))
                names))))

(defmacro defonce
  "Define `name` to `expr` unless the var already exists in this namespace — the
   guard is the var itself, so a reload keeps the live value. A session that
   holds durable state (a catalog, a build phase, a connection pool) wants this:
   re-loading its ns must not reset the state to cold.

   Core-level (not a compat/clojure extra) because state that must survive a
   reload is a beam-lisp need, not a Clojure-compatibility one — vm.* namespaces
   reach for it, and nothing that boots should have to require the compat tier
   to keep its own state alive."
  [name expr]
  (let [ns (BeamLisp.Env/current_ns)]
    `(if (BeamLisp.Env/local_var? ~ns ~(str name))
       (BeamLisp.Env/fetch! ~ns ~(str name))
       (def ~name ~expr))))

(defmacro and [& xs]
  (if (empty? xs)
    true
    (if (empty? (rest xs))
      (first xs)
      ; bind once: short-circuit yields the falsy value itself
      `(let [and-tmp# ~(first xs)]
         (if and-tmp# (and ~@(rest xs)) and-tmp#)))))

(defmacro or [& xs]
  (if (empty? xs)
    nil
    (if (empty? (rest xs))
      (first xs)
      ; bind once so the first form is not evaluated twice
      `(let [or-tmp# ~(first xs)]
         (if or-tmp# or-tmp# (or ~@(rest xs)))))))

(defn mod
  "Modulus of num and div. Truncates toward negative infinity. Defined
   in terms of rem and corrected to the divisor's sign — the two differ
   on mixed-sign operands, rem keeping the dividend's sign. Placed here,
   after `or`, because it compiles the `or` macro above it."
  [num div]
  (let [m (rem num div)]
    (if (or (zero? m) (= (pos? num) (pos? div)))
      m
      (+ m div))))

(defn case-pairs [g clauses]
  (loop [cs clauses acc ()]
    (cond
      (empty? cs) (lists/reverse acc)
      (empty? (rest cs)) (lists/reverse (cons (first cs) (cons :else acc)))
      :else (recur (rest (rest cs))
                   (cons (second cs)
                         (cons (list (quote =) g (first cs)) acc))))))

(defmacro case [e & clauses]
  ; The condition and the case-pairs built below must share the same
  ; temp, so make it an explicit gensym instead of a `#` symbol.
  (let [g (gensym "case-val")]
    `(let [~g ~e]
       (cond ~@(case-pairs g clauses)))))

; --- error handling, as interop wrappers ---
; throw/try raise exceptions via BeamLisp.ExInfo; these recover the
; payload (ex-data/ex-message) exactly as Clojure's counterparts do.
(defn ex-info [msg data] (BeamLisp.ExInfo/ex_info msg data))
(defn ex-data [e] (BeamLisp.ExInfo/ex_data e))
(defn ex-message [e] (BeamLisp.ExInfo/ex_message e))
;; The Erlang original behind a runtime error (`:terminated`, `:epipe`,
;; `:badarg`, …), nil for anything else. ex-message renders it into prose, and
;; prose is a poor key: "Erlang error: :terminated" and the reader's
;; "unterminated collection" share a word. Ask the SHAPE when the difference
;; matters — a closed pipe is not a syntax error.
(defn ex-original [e] (BeamLisp.ExInfo/ex_original e))

; --- docstrings ---
; `doc` prints a var's docstring in roughly Clojure's shape. It
; resolves through the same alias/refer/core rules the compiler uses
; (BeamLisp.Env/doc_string/2) and accepts the quoted-symbol datum
; `(doc 'name)` hands over.
(defn doc [sym]
  (let [res (BeamLisp.Env/doc_string (BeamLisp.Env/current_ns) sym)]
    (if (nil? res)
      (println "No doc found")
      (do
        (println "-------------------------")
        (println (str (get res :ns nil) "/" (get res :name nil)))
        (println (str "  " (get res :doc nil)))))))

; --- reader sugar & concurrency ---
; `@x` reads as a call to whatever the reader-macro table maps `@`
; to. The mapping is registered here — in beam-lisp, rebindably —
; not wired into the reader (Clojure's @ is likewise reader sugar
; over deref).
(reader-macro! "@" (quote deref))

(defmacro future
  "Run body on a new process; (deref f) or @f waits for the result."
  [& body]
  `(BeamLisp.Refs/future_exec (fn [] ~@body)))

(defn spawn
  "Start `thunk` on a new process and return its pid.

   Unlike raw `ec.system.process/spawn`, this CONVEYS the caller's environment into the
   child — the same binding-conveyance `future` and `promise` use. A child
   started with raw `ec.system.process/spawn` gets an empty process dictionary, so it
   resolves its vars and capabilities at `:global`; spawned inside an isolated
   env (a test, a sandbox, an example run under ward) it cannot see the
   namespace that spawned it and blocks or crashes. `spawn` binds the parent's
   env first, so the child runs in the SAME world as its parent — exactly as
   Clojure conveys dynamic bindings across a `future`. Prefer `spawn` over
   `ec.system.process/spawn` for any process that calls back into beam-lisp code."
  [thunk]
  (BeamLisp.Refs/spawn_exec thunk))

(defn spawn-link
  "Like `spawn`, but LINKS the new process to the caller (an exit in either
   propagates to the other), conveying the caller's env into the child."
  [thunk]
  (BeamLisp.Refs/spawn_exec thunk :link))

(defn spawn-monitor
  "Like `spawn`, but MONITORS the new process, returning `[pid ref]` — the
   caller receives a `{:DOWN ref :process pid reason}` message when it exits.
   Conveys the caller's env into the child."
  [thunk]
  (BeamLisp.Refs/spawn_exec thunk :monitor))

; --- form metadata ---
; meta/with-meta on FORM DATA (what a macro receives). Runtime value
; metadata lives in BeamLisp.Meta (lazy seqs, documented no-op on plain
; values); forms get a compiler-controlled {:meta, form, m} wrapper that
; the compiler strips before codegen, so a meta-carrying form compiles
; identically. This is the surface jank's threading macros and doto use:
; `(with-meta <new-form> (meta form))` carries source info across the
; macro boundary.
(defn meta [form] (BeamLisp.FormMeta/meta form))
(defn with-meta [form m] (BeamLisp.FormMeta/with_meta form m))
(defn vary-meta
  "vary-meta obj f & args: returns obj with metadata replaced by
   (apply f (meta obj) args). The 2-arity delegates to
   BeamLisp.FormMeta/vary_meta unchanged (existing callers depend on
   it); the variadic form is Clojure's — it builds the new metadata
   itself and hands it to the same underlying setter, so
   (vary-meta x assoc :k v) works."
  ([form f] (BeamLisp.FormMeta/vary_meta form f))
  ([form f & args] (with-meta form (apply f (meta form) args))))

; --- macro authoring ---
; Same as (next (next x)), used by the macro-authoring surface and doseq.
(defn nnext [x] (next (next x)))

; A qualified name is one string with a single `/` in it: `a/b` names
; `b` in `a`. Both halves of the split are wanted often enough --- and
; are easy enough to get subtly wrong --- that the rule lives in one
; place and `name`/`namespace` are the two views of it.
;
; The `/` var is the one name that is NOT a qualification: `(name '/)`
; is "/", not an empty name in an empty namespace. Guarding on a length
; of 1 keeps that case out of the split rather than special-casing it
; afterwards.
(defn- qualified-parts [s]
  (let [parts (binary/split s "/")]
    (when (and (= (count parts) 2) (pos? (count (first parts)))) parts)))

; `name` is the unqualified name of a keyword, symbol or string ---
; Clojure's name, which drops the namespace. str/1 does not yet render
; symbol tuples (a BeamLisp.Ns.Rt gap), so macro tooling that must
; stringify a symbol goes through here.
(defn- named-form [value]
  (loop [x value]
    (if (and (ec.core.types/tuple? x) (= 3 (ec.core.collections.tuple/size x))
             (= :meta (ec.core.collections.tuple/element-at-1 1 x)))
      (recur (ec.core.collections.tuple/element-at-1 2 x)) x)))

(defn name [x]
  (let [x (named-form x)
        s (if (symbol? x) (ec.core.collections.tuple/element-at-1 2 x) (str x))
        parts (qualified-parts s)]
    (if parts (second parts) s)))

; `namespace` is the other half: the qualifier, or nil when there is
; none. Returning nil rather than "" is the contract callers branch on.
(defn namespace [x]
  (let [x (named-form x)
        s (if (symbol? x) (ec.core.collections.tuple/element-at-1 2 x) (str x))
        parts (qualified-parts s)]
    (when parts (first parts))))

; `keyword` builds a keyword from a name, or from a namespace and a
; name. It is the constructor half of `name`/`namespace`, and the
; roundtrip is the contract: (keyword (namespace k) (name k)) is k for
; every keyword k.
;
; Passing a keyword through returns it unchanged, as Clojure does, so
; (keyword (keyword "a")) is stable rather than doubly-prefixed.
; Both arities go through cpp/jank.runtime.keyword, which routes the
; intern through the atom guard --- a keyword built at runtime comes
; from data, and a loop interning one atom per input row is exactly how
; the atom table fills. A full table aborts the VM uncatchably, so this
; must never reach a bare String.to_atom.
(defn keyword
  ([value] (let [x (named-form value)] (if (keyword? x)
         x
         (cpp/jank.runtime.keyword nil (if (symbol? x) (ec.core.collections.tuple/element-at-1 2 x) (str x))))))
  ([ns n] (cpp/jank.runtime.keyword (name ns) (name n))))

; assert-macro-args: validates a macro's argument shape, throwing naming
; the failing macro. A beam-lisp equivalent of jank's core.jank
; definition (upstream uses ^:private and reader-level metadata, which
; the reader does not read yet — so this is beam-lisp-side text, not a
; vendored fixture). `&form` is the enclosing macro's call form, bound by
; the compiler to every macro; `(first &form)` is the failing macro's name.
(defmacro assert-macro-args [& pairs]
  (if (empty? pairs)
    nil
    (let [more (nnext pairs)]
      (list 'do
            (list 'when-not (first pairs)
                  (list 'throw
                        (list 'ex-info
                              (list 'str (list 'name (list 'first '&form)) " requires "
                                    (second pairs) " in " (list 'BeamLisp.Env/current_ns) ":")
                              {})))
            (if (empty? more)
              nil
              (list* 'assert-macro-args more))))))

; if-let / when-let / if-not — the same shapes as jank's core.jank.
; Defined here (not only as vendored fixtures) so user code and the
; memoize/doseq slices resolve them through the core fallback.
(defmacro if-let
  ([bindings then]
   `(if-let ~bindings ~then nil))
  ([bindings then else & oldform]
   (assert-macro-args
     (vector? bindings) "a vector for its binding"
     (nil? oldform) "1 or 2 forms after binding vector"
     (= 2 (count bindings)) "exactly 2 forms in binding vector")
   (let [form (get bindings 0)
         tst (get bindings 1)]
     `(let [temp# ~tst]
        (if temp#
          (let [~form temp#]
            ~then)
          ~else)))))

(defmacro when-let [bindings & body]
  (assert-macro-args
    (vector? bindings) "a vector for its binding"
    (= 2 (count bindings)) "exactly 2 forms in binding vector")
  (let [form (get bindings 0)
        tst (get bindings 1)]
    `(let [temp# ~tst]
       (when temp#
         (let [~form temp#]
           ~@body)))))

(defmacro when-first
  "Evaluates body with x bound to the first element of coll, when coll
   has a first element. Unlike when-let, the test is (seq coll) rather
   than the element itself, so a leading nil or false in the collection
   still runs the body — the question asked is 'is there an element?',
   not 'is the element truthy?'."
  [bindings & body]
  (assert-macro-args
    (vector? bindings) "a vector for its binding"
    (= 2 (count bindings)) "exactly 2 forms in binding vector")
  (let [x (get bindings 0)
        coll (get bindings 1)]
    `(let [xs# (seq ~coll)]
       (when xs#
         (let [~x (first xs#)]
           ~@body)))))

(defmacro if-not
  ([test then] `(if-not ~test ~then nil))
  ([test then else]
   `(if (not ~test) ~then ~else)))

; --- doseq's chunking deps ---
; jank implements these over its seq protocol and cpp/ runtime; beam-lisp
; has immutable, unchunked seqs, so each is the honest beam-lisp
; equivalent. chunked-seq? is always false, so doseq always takes the
; non-chunked path; the chunk prims exist only so its emitted form
; resolves.
(defn int [x] (ec.core.numbers/truncate x))
(defn unchecked-inc [x] (inc x))
(defn fresh-seq [o] o)
(defn next-in-place [o] (next o))
(defn chunked-seq? [o] false)
(defn chunk-first [s] (first s))
(defn chunk-rest [s] (rest s))
; `for`'s inner-most loop also emits the chunk-buffer chunk-append
; chunk chunk-cons quartet for its chunked branch — same story as
; above: chunked-seq? is always false, so the branch is dead and these
; are never called, but the emitted form must resolve. Honest no-op
; stubs: build, fill, seal, and chain a "chunk" that is just its own
; sequence.
(defn chunk-buffer [n] [])
(defn chunk-append [b x] (conj b x))
(defn chunk [b] b)
(defn chunk-cons [c s] (cons c s))

; --- seq helpers & threading (jank core.jank, self-hosted) ---
; The building blocks upstream's conditional-threading macros are written
; on: butlast/nthrest/last (the seq cuts), partition and interleave (the
; pair-builder the macro bodies splice), the thread macros ->/->> their
; expansions emit, and the assert/*assert* pair that guards argument
; checks. Each is the upstream core.jank definition, so the vendored
; slices 41/53..57/64 load and behave unmodified.

(defn reverse
  "Return a seq of the items in coll, in reverse order. Always a list,
  as in Clojure — (reverse [1 2]) is (2 1), not [2 1]."
  [coll]
  ;; A vector or a list is reversed directly: the public `reduce` consults the
  ;; live `reduced?` after every element (1.7 µs each), and the step here never
  ;; halts. A list's lazy tail, and anything else, keeps the `reduce` rule.
  (cond
    (vector? coll) (lists/reverse (BeamLisp.Vector/to_list coll))
    (ec.core.types/list? coll)
    (loop [xs coll acc ()]
      (cond
        (ec.core.compare/= xs ()) acc
        (ec.core.types/list? xs) (recur (ec.core.collections.seq/rest xs) (cons (ec.core.collections.seq/first xs) acc))
        :else (reduce (fn [acc x] (cons x acc)) acc xs)))
    :else (reduce (fn [acc x] (cons x acc)) (list) coll)))

(defn last
  "Return the last item in coll, in linear time."
  [s]
  (if (vector? s)
    (let [n (count s)] (if (zero? n) nil (nth s (dec n))))
    (loop [s s]
      (if (next s)
        (recur (next s))
        (first s)))))

(defn butlast
  "Return a seq of all but the last item in coll, in linear time."
  [s]
  ; nil (not an empty seq) for 0- or 1-element colls, like Clojure.
  ; The accumulator is a list built in reverse, so the result is a seq
  ; even when the input was a vector — (butlast [1 2 3]) is (1 2), not
  ; [1 2], and beam-lisp keeps those distinct.
  (loop [ret (list) s s]
    (if (next s)
      (recur (cons (first s) ret) (next s))
      (seq (reverse ret)))))

(defn nthrest
  "Returns the nth rest of coll, coll when n is 0."
  [coll n]
  (loop [coll coll n n]
    (if (pos? n)
      (if (seq coll)
        (recur (rest coll) (dec n))
        (or (seq coll) ()))
      coll)))

; --- the one chunked lazy engine -------------------------------------------
; Every lazy producer below, and the `for` macro, has the same shape: walk an
; input, emit a bounded chunk, wrap the tail in a fresh thunk. They share ONE
; engine here instead of one bespoke `(rest s)` walker each.
;
; WHY. A lazy-seq element is a shared memo cell, and creating or exchanging
; one costs time proportional to what its thunk captured — `BeamLisp.LazyMemo`
; walks the closure environment for dependencies and copies it into an
; `OwnedEnv` on every exchange. A per-element thunk that closes over
; `(rest s)` therefore captures the whole unconsumed tail and turns a linear
; producer quadratic (measured: `distinct` 1901->11592 ms over n 4000->8000).
; Normalising the input once (`lazy-input`) and emitting up to
; `(BeamLisp.LazySeq/chunk_size)` elements per cell leaves a cell holding only
; the step fn, a small state and a cursor — the shape `rt`'s `lazy-map` and
; `lazy-filter` already use.

(defn lazy-input
  "The normalised input the chunked lazy producers walk: `LazySeq.input` over
   `seq`, so a long list becomes a `SeqCursor` (O(1) to copy), a short one
   stays a list, and a set / sorted coll / record / map becomes the ordered
   element list `seq` yields — vectors for map entries, so destructuring keeps
   working exactly as it did when these producers walked `(seq coll)`
   directly. Public because `for`'s expansion normalises with it too, and that
   expansion runs in the caller's namespace."
  [coll]
  (BeamLisp.LazySeq/input (seq coll)))

(defn- prepend-all
  "Prepend `xs` (in order) onto the reversed accumulator `acc`. A step's
   outputs are a proper list (the `chunked` contract), walked with the list
   BIFs: this runs once per step of every chunked producer."
  [xs acc]
  (loop [xs xs acc acc]
    (cond
      (ec.core.compare/equivalent? xs ()) acc
      (ec.core.types/list? xs) (recur (ec.core.collections.seq/rest xs) (cons (ec.core.collections.seq/first xs) acc))
      (empty? xs) acc
      :else (recur (rest xs) (cons (first xs) acc)))))

(defn- chunked-run
  "Run `step` at most `n` times, or until it signals exhaustion. Returns an
   Erlang `{elems state cursor}` tuple; `cursor` is nil when `step` signalled
   exhaustion.

   The budget counts STEPS, never outputs. A step consumes a bounded amount of
   input (one element, one partition) and may emit nothing, so a chunk always
   seals after a bounded walk: `(first (keep f (range)))` terminates, and a
   filtering producer whose matches are sparse costs one cell per 32 inputs
   rather than one unbounded walk per 32 matches. A chunk that emitted nothing
   is still sealed (the engine loops, not the consumer), so an empty cell never
   exists."
  [step state coll n acc]
  (cond
    (ec.core.compare/<= n 0) (ec.core.collections.tuple/from-list (list (lists/reverse acc) state coll))
    :else
    (let [r (step state coll)]
      (cond
        (ec.core.compare/equivalent? r nil) (ec.core.collections.tuple/from-list (list (lists/reverse acc) state nil))
        :else
        (chunked-run step (ec.core.collections.tuple/element-at-1 2 r) (ec.core.collections.tuple/element-at-1 3 r) (ec.core.numbers/- n 1)
                     (prepend-all (ec.core.collections.tuple/element-at-1 1 r) acc))))))

(declare chunked)

(declare chunked-continue)
(defn- chunked-realise
  "One cell's worth of `chunked`: run chunks until one emits (or the input
   ends), then chain the rest. Looping HERE, rather than chaining an empty
   chunk, keeps every cell non-empty without an unbounded single step."
  [step state input]
  (let [r (chunked-run step state input (BeamLisp.LazySeq/chunk_size) ())
        elems (ec.core.collections.tuple/element-at-1 1 r)
        st (ec.core.collections.tuple/element-at-1 2 r)
        cursor (ec.core.collections.tuple/element-at-1 3 r)]
    (cond
      (nil? cursor) elems
      (ec.core.compare/equivalent? elems ()) (chunked-realise step st cursor)
      :else (BeamLisp.LazySeq/chain elems (fn [] (chunked-continue step st cursor))))))

(defn- chunked
  "The chunked lazy producer engine — `rt`'s `lazy-map`/`lazy-filter`
   generalised. `input` is a `lazy-input`-normalised cursor; `step` is called
   as `(step state input)` and returns nil at exhaustion, else the Erlang
   tuple `{outputs state' input'}`: `outputs` a (possibly empty) list of
   elements to emit, `state'` threaded to the next call, `input'` the cursor
   to continue at. Up to `chunk_size` elements share one memo cell, and the
   cell captures only the step fn, the state and the cursor."
  [step state input]
  ;; `step` closes over the producer's user fn; share it ONCE per chain so the
  ;; per-cell thunks capture a handle, not the fn's environment
  ;; (`BeamLisp.LazySeq/share_callback`).
  (chunked-continue (BeamLisp.LazySeq/share_callback step) state input))

(defn- chunked-continue [step state input]
  (BeamLisp.LazySeq/new (fn [] (chunked-realise step state input))))

(defn- interleave-step
  "One round of `interleave`: the head of every cursor. Returns an Erlang
   `{heads tails}` tuple, or nil when ANY input is exhausted — the shortest
   coll ends the seq, as in Clojure."
  [cursors]
  (loop [cs cursors heads () tails ()]
    (cond
      (empty? cs) (ec.core.collections.tuple/from-list (list (reverse heads) (reverse tails)))
      :else
      (let [c (BeamLisp.LazySeq/cell (first cs))]
        (cond
          (nil? c) nil
          :else (recur (rest cs) (cons (ec.core.collections.seq/first c) heads) (cons (ec.core.collections.seq/rest c) tails)))))))

(defn- interleave-cursors
  "The chunked body of `interleave`, over a list of normalised inputs."
  [cursors]
  (chunked
    (fn [cs _]
      (let [r (interleave-step cs)]
        (cond
          (nil? r) nil
          :else (ec.core.collections.tuple/from-list
                  (list (ec.core.collections.tuple/element-at-1 1 r) (ec.core.collections.tuple/element-at-1 2 r) true)))))
    cursors
    true))

(defn- take-upto
  "Collect up to `n` elements from the cursor `s`, in order. Returns an
   Erlang `{elems rest}` tuple; `rest` is nil when the input ran out first."
  [n s]
  (loop [i n s s acc ()]
    (cond
      (ec.core.compare/equivalent? i 0) (ec.core.collections.tuple/from-list (list (reverse acc) s))
      :else
      (let [c (BeamLisp.LazySeq/cell s)]
        (cond
          (nil? c) (ec.core.collections.tuple/from-list (list (reverse acc) nil))
          :else (recur (ec.core.numbers/- i 1) (ec.core.collections.seq/rest c) (cons (ec.core.collections.seq/first c) acc)))))))

(defn- cursor-drop
  "The cursor `k` elements on from `s` (nil when it runs out)."
  [k s]
  (loop [i k s s]
    (cond
      (ec.core.compare/equivalent? i 0) s
      :else
      (let [c (BeamLisp.LazySeq/cell s)]
        (cond
          (nil? c) nil
          :else (recur (ec.core.numbers/- i 1) (ec.core.collections.seq/rest c)))))))

(defn- partition-by-run
  "The run beginning at `x` (whose f-value is `fv`), read on from the cursor
   `t` just past x. Returns an Erlang `{run rest pending}` tuple: `rest` is
   nil when the input ends, else the cursor at the first element that does NOT
   belong to the run, and `pending` a `(y fy t2)` list for that element. Its
   f-value was computed HERE to tell it starts a new run; handing it forward
   is what keeps f called exactly once per element instead of twice at every
   run boundary."
  [f fv x t]
  (loop [s t acc (list x)]
    (let [c (BeamLisp.LazySeq/cell s)]
      (cond
        (nil? c) (ec.core.collections.tuple/from-list (list (reverse acc) nil nil))
        :else
        (let [y (ec.core.collections.seq/first c)
              fy (f y)
              t2 (ec.core.collections.seq/rest c)]
          (cond
            (= fy fv) (recur t2 (cons y acc))
            :else (ec.core.collections.tuple/from-list (list (reverse acc) s (list y fy t2)))))))))

(defn interleave
  "Returns a lazy seq of the first item in each coll, then the second etc.
   Stops at the shortest coll. Chunked: up to `(BeamLisp.LazySeq/chunk_size)`
   elements per shared memo cell, so a walk over a long coll stays linear."
  ([] ())
  ([c1] (lazy-seq c1))
  ([c1 c2] (interleave-cursors (list (lazy-input c1) (lazy-input c2))))
  ([c1 c2 & colls]
   ; `conj` has only 1- and 2-arity links here, so the cursor list is
   ; built with `cons` rather than Clojure's variadic `(conj colls c2 c1)`.
   (interleave-cursors
     (cons (lazy-input c1) (cons (lazy-input c2) (map lazy-input colls))))))

(defn partition
  "Returns a lazy sequence of lists of n items each, at offsets step
   apart. If step is not supplied, defaults to n, i.e. the partitions
   do not overlap. If a pad collection is supplied, use its elements as
   necessary to complete last partition upto n items. In case there are
   not enough padding elements, return a partition with less than n items.

   Chunked: each step builds one partition straight off the cursor, so no
   thunk captures the unconsumed tail and no partition re-walks its input."
  ([n coll]
   (partition n n coll))
  ([n step coll]
   (chunked
     (fn [_ s]
       (let [r (take-upto n s)
             p (ec.core.collections.tuple/element-at-1 1 r)]
         (cond
           (ec.core.compare/equivalent? (count p) n)
           (ec.core.collections.tuple/from-list
             (list (list p) nil
                   (if (ec.core.compare/equivalent? step n) (ec.core.collections.tuple/element-at-1 2 r) (cursor-drop step s))))
           :else nil)))
     nil
     (lazy-input coll)))
  ([n step pad coll]
   (chunked
     (fn [_ s]
       (let [r (take-upto n s)
             p (ec.core.collections.tuple/element-at-1 1 r)
             k (count p)]
         (cond
           (ec.core.compare/equivalent? k 0) nil
           (ec.core.compare/equivalent? k n)
           (ec.core.collections.tuple/from-list
             (list (list p) nil
                   (if (ec.core.compare/equivalent? step n) (ec.core.collections.tuple/element-at-1 2 r) (cursor-drop step s))))
           :else (ec.core.collections.tuple/from-list (list (list (take n (concat p pad))) nil nil)))))
     nil
     (lazy-input coll))))

(defmacro ->
  "Threads the expr through the forms. Inserts x as the
   second item in the first form, making a list of it if it is not a
   list already. If there are more forms, inserts the first form as the
   second item in second form, etc."
  [x & forms]
  (loop [x x
         forms forms]
    (if (empty? forms)
      x
      (let [form (first forms)
            threaded (if (seq? form)
                       (with-meta `(~(first form) ~x ~@(next form)) (meta form))
                       (list form x))]
        (recur threaded (rest forms))))))

(defmacro ->>
  "Threads the expr through the forms. Inserts x as the
   last item in the first form, making a list of it if it is not a
   list already. If there are more forms, inserts the first form as the
   last item in second form, etc."
  [x & forms]
  (loop [x x
         forms forms]
    (if (empty? forms)
      x
      (let [form (first forms)
            threaded (if (seq? form)
                       (with-meta `(~(first form) ~@(next form) ~x) (meta form))
                       (list form x))]
        (recur threaded (rest forms))))))

; --- assertion ---
; *assert* is a plain var defaulting to true. beam-lisp has no `binding`
; form yet, so re-defining it would shadow, not dynamically rebind —
; this is the honest minimum, and it is enough for the assert macro
; below, which reads *assert* at expansion time. A future binding form
; would upgrade it to true dynamic semantics.
(def *assert* true)

(defmacro assert
  "Evaluates expr and throws an exception if it does not evaluate to
   logical true."
  ([x]
   (when *assert*
     (list `when-not x
           (list 'throw (list `ex-info
                              "assertion failed"
                              {:assertion (pr-str x)})))))
  ([x message]
   (when *assert*
     (list `when-not x
           (list 'throw (list `ex-info
                              "assertion failed"
                              {:assertion (pr-str x)
                               :message message}))))))

; --- sequence & collection gaps that real use has exposed ---
; These are the core fns ordinary programs reach for that neither the
; RT prims above nor the defs so far cover. Each is written in beam-lisp
; — this file exists so the language feeds itself — and each follows the
; hybrid seq convention the neighbours use: lazy when it composes (built
; on lazy-seq), strict-but-honest when an immutable array forces it.
; `distinct` was the trigger: a real program died on it, which is how the
; rest of this batch earns its place.

(defn- distinct-fresh
  "The elements of `xs` whose flag in `fresh` is true, in order."
  [xs fresh]
  (loop [xs xs fresh fresh acc ()]
    (cond
      (ec.core.compare/equivalent? xs ()) (reverse acc)
      (ec.core.collections.seq/first fresh) (recur (ec.core.collections.seq/rest xs) (ec.core.collections.seq/rest fresh) (cons (ec.core.collections.seq/first xs) acc))
      :else (recur (ec.core.collections.seq/rest xs) (ec.core.collections.seq/rest fresh) acc))))

(declare distinct-from)

(defn- distinct-realise
  "One cell of `distinct`: read up to `chunk_size` inputs, compute their keys,
   then admit the whole batch to the native seen set in ONE call. Every
   fallible step (forcing the input, `keyfn`) runs before the admit, so a
   thrown attempt admits nothing and its retry sees the same set. An all-dup
   batch loops in place: no cell is empty."
  [keyfn seen s]
  (let [r (take-upto (BeamLisp.LazySeq/chunk_size) s)
        xs (ec.core.collections.tuple/element-at-1 1 r)
        rest (ec.core.collections.tuple/element-at-1 2 r)
        keys (loop [xs xs acc ()]
               (cond
                 (ec.core.compare/equivalent? xs ()) (reverse acc)
                 :else (recur (ec.core.collections.seq/rest xs)
                              (cons (BeamLisp.Ns.Rt/hash_key (keyfn (ec.core.collections.seq/first xs))) acc))))
        elems (distinct-fresh xs (BeamLisp.LazyMemo/seen_admit seen keys))]
    (cond
      (nil? rest) elems
      (ec.core.compare/equivalent? elems ()) (distinct-realise keyfn seen rest)
      :else (BeamLisp.LazySeq/chain elems (fn [] (distinct-from keyfn seen rest))))))

(defn- distinct-from [keyfn seen s]
  (BeamLisp.LazySeq/new (fn [] (distinct-realise keyfn seen s))))

(defn distinct
  "Returns a lazy seq of the elements of coll with duplicates removed.
   First occurrence wins: order is preserved, so this is dedup by
   position, never a set abstraction leaking out. Accepts a keyfn that
   decides equality between elements.

   O(n) for the whole walk. The keys seen so far live in ONE native set
   (`BeamLisp.LazyMemo/seen`) that every chunk's cell captures as an O(1)
   handle; each key is copied once, when it is admitted. (A persistent set
   threaded through the continuation made every cell copy the whole set:
   O(n²/32).) Keys compare as a set's do — through `hash_key`, so metadata is
   invisible."
  ([coll] (distinct identity coll))
  ([keyfn coll] (distinct-from keyfn (BeamLisp.LazyMemo/seen) (lazy-input coll))))

(defn dedupe
  "Returns a lazy seq with consecutive duplicate elements removed:
   (dedupe [1 1 2 2 3]) is (1 2 3). Unlike distinct it only collapses a
   run, so 1s separated by 2s both survive. Chunked, and the single previous
   element is the only state carried between chunks."
  [coll]
  (chunked
    (fn [prev s]
      (let [c (BeamLisp.LazySeq/cell s)]
        (cond
          (nil? c) nil
          :else
          (let [x (ec.core.collections.seq/first c)]
            (cond
              (and (not (empty? prev)) (= (first prev) x))
              (ec.core.collections.tuple/from-list (list () prev (ec.core.collections.seq/rest c)))
              :else (ec.core.collections.tuple/from-list
                      (list (list x) (list x) (ec.core.collections.seq/rest c))))))))
    ()
    (lazy-input coll)))

(defn split-at
  "Returns a vector [(take n coll) (drop n coll)]."
  [n coll]
  [(take n coll) (drop n coll)])

(defn split-with
  "Returns a vector [(take-while pred coll) (drop-while pred coll)]."
  [pred coll]
  [(take-while pred coll) (drop-while pred coll)])

(defn interpose
  "Returns a lazy seq of coll with sep inserted between each element:
   (interpose :x [1 2 3]) is (1 :x 2 :x 3).
   Not Clojure's `(drop 1 (interleave (repeat sep) coll))` idiom: it builds
   the seq directly so it stays one lazy-seq node (the Clojure form yields a
   partially-realized improper list, which beam-lisp's doall/printer now
   handle but which is heavier than necessary here). Chunked: after the first
   element a step emits the separator and the next element together."
  [sep coll]
  (chunked
    (fn [started? s]
      (let [c (BeamLisp.LazySeq/cell s)]
        (cond
          (nil? c) nil
          :else
          (let [x (ec.core.collections.seq/first c)
                t (ec.core.collections.seq/rest c)]
            (cond
              (nil? started?)
                (ec.core.collections.tuple/from-list (list (list x) true t))
              :else
                (ec.core.collections.tuple/from-list (list (list sep x) true t)))))))
    nil
    (lazy-input coll)))

(defn flatten
  "Takes any nested combination of seqable things and returns their
   contents as a single flat seq. The root itself is dropped, exactly as
   Clojure's does: (flatten 5) is empty."
  [x]
  ;; One stack walk that keeps the leaves. Filtering `tree-seq`'s node list
  ;; lazily copied every SUBTREE into the filter's cells (a copy does not keep
  ;; sharing): O(n²) for a deep tree, over the lazy cache budget at depth 5000.
  (loop [stack (if (sequential? x) (BeamLisp.Ns.Rt/k-to-list (seq x)) ()) acc ()]
    (if (ec.core.compare/= stack ())
      (lists/reverse acc)
      (let [n (ec.core.collections.seq/first stack) more (ec.core.collections.seq/rest stack)]
        (if (sequential? n)
          (recur (ec.core.collections.seq/append (BeamLisp.Ns.Rt/k-to-list (seq n)) more) acc)
          (recur more (cons n acc)))))))

(defn repeatedly
  "Takes a fn of no args, presumably with side effects, and returns a lazy
   seq of its results. (take n (repeatedly f)) is what bounds it. Chunked:
   forcing one element calls f at most `(BeamLisp.LazySeq/chunk_size)` times."
  [f]
  (chunked
    (fn [st _] (ec.core.collections.tuple/from-list (list (list (f)) st true)))
    nil
    true))

(defn memoize
  "Returns a function that remembers f's result for each argument list. The
   cache is one shared atom of {args -> delay}, so concurrent callers agree on
   one delay per key (the atom serializes the table update) and forcing that
   delay runs f once per key (the memo cell serializes the computation). A
   throwing f is retryable; keys compare by value, so pass values, not
   closures, as arguments."
  [f]
  (let [cache (atom {})]
    (fn [& args]
      ; Fast path: a hit only READS the table. Only a miss swaps, and the
      ; swap re-checks under serialization so two racing misses still agree
      ; on one delay (the loser sees the winner's and discards its own).
      (let [m @cache
            d (if (contains? m args)
                (get m args)
                (get (swap! cache
                            (fn [m2]
                              (if (contains? m2 args)
                                m2
                                (assoc m2 args (delay (apply f args))))))
                     args))]
        (force d)))))

(defn max-key
  "Returns the x for which (k x) is greatest. Ties resolve to the first."
  ([k x] x)
  ([k x y] (if (pos? (compare (k y) (k x))) y x))
  ([k x y & more]
   (reduce (fn [mx z] (max-key k mx z)) (max-key k x y) more)))

(defn min-key
  "Returns the x for which (k x) is least. Ties resolve to the first."
  ([k x] x)
  ([k x y] (if (neg? (compare (k y) (k x))) y x))
  ([k x y & more]
   (reduce (fn [mn z] (min-key k mn z)) (min-key k x y) more)))

; --- map utilities ---
; beam-lisp maps are plain Elixir maps; these walk them through the
; seq-of-entries view (each entry a [k v] vector) that key/val above
; already read, so map code never touches Erlang internals.

(defn reduce-kv
  "Applies (f acc k v) over every key/value pair in coll. For a map k is
   each key and v its value; for a vector the keys are the indices, so
   (reduce-kv (fn [acc i x] ...) init [a b]) folds over i=0,1 — matching
   Clojure's contract, which upstream's update-keys/update-vals build on.
   A plain left fold: unlike reduce it does not honor `reduced`."
  [f init coll]
  (if (vector? coll)
    (loop [acc init i 0]
      (if (< i (count coll))
        (recur (f acc i (nth coll i)) (inc i))
        acc))
    (reduce (fn [acc e] (f acc (key e) (val e))) init (seq coll))))

; --- transducers & into ---
; `transduce` and `into` are the collection layer's confluence point: the
; 3-arity `into` pipes an xform through `transduce`, and both respect the
; transientable?/transient/conj!/persistent! fast path for collections that
; can take one (the vendored slice_99 into defines the same shape — this is
; core's copy so user code and splitv-at/mapv resolve `into` from core).

(defn transduce
  "reduce with a transformation of rf (xf). If init is not supplied, (rf)
   is called to produce it. Returns the result of applying the transformed
   xf to init and the first item in coll, then the rest."
  ([xform rf coll]
   (transduce xform rf (rf) coll))
  ([xform rf init coll]
   (let [f (xform rf)
         ret (reduce f init coll)]
     (f ret))))

(def TRANSIENT-THRESHOLD
  "Above this many items, `into` switches to a transient accumulator.

   Measured, not guessed. `transient`/`persistent!` pay a FIXED cost per
   call — a `make_ref`, a list round trip, and a full trie rebuild — and
   `conj!` pays `Process.get`/`Process.put` per element, which the
   transient module's own docs measure at ~2.7x slower than plain `conj`.
   The transient only repays that overhead on genuinely large inputs:

     from size      1      5     20    100    500   2000   10000
     transient  10089us 1217   3440   9333  55093 125790  546260
     plain        210us  653   1760   8695  44742  78085  645377

   So the old unconditional transient path made the COMMON case — adding
   a few items — up to 88x slower, and quadratically so when `into` was
   called per element in a reduce. Choosing by the size of `from` (what
   is being added) rather than the type of `to` puts the fast path where
   the calls actually are."
  8192)

(defn into
  "Returns a new coll consisting of to-coll with all of the items of
   from-coll conjoined. A transducer may be supplied."
  ([]
   [])
  ([to]
   to)
  ([to from]
   ; `vector?`/`map?`/`set?` guard the `count`: counting a LAZY seq would
   ; force it, which `into` must not do just to pick an accumulator.
   (if (and (transientable? to)
            (or (vector? from) (map? from) (set? from))
            (>= (count from) TRANSIENT-THRESHOLD))
     (with-meta (persistent! (reduce conj! (transient to) from)) (meta to))
     (reduce conj to from)))
  ([to xform from]
   (if (transientable? to)
     (with-meta (persistent! (transduce xform conj! (transient to) from)) (meta to))
     (transduce xform conj to from))))

(defn update-keys
  "Returns a map with f applied to each key."
  [m f]
  (reduce (fn [acc e] (assoc acc (f (key e)) (val e))) {} (seq m)))

(defn update-vals
  "Returns a map with f applied to each value."
  [m f]
  (reduce (fn [acc e] (assoc acc (key e) (f (val e)))) {} (seq m)))

(defn select-keys
  "Returns a map containing only the entries whose key is in ks."
  [m ks]
  (reduce (fn [acc k]
            (if (contains? m k) (assoc acc k (get m k)) acc))
          {} ks))

(defn empty-like
  "An empty collection of the same KIND as `coll`.

   Used where a fn rebuilds a map and must not silently change its type
   (`merge`, and anything else that folds entries into a fresh accumulator).
   Unknown kinds fall back to `{}`, which is the historical behaviour."
  [coll]
  (cond
    (sorted-map? coll) (sorted-map)
    (sorted-set? coll) (sorted-set)
    (set? coll) (set [])
    (vector? coll) []
    :else {}))

(defn merge
  "Returns a map with the rest of the maps conj-ed onto the first; a later
   key wins. nil maps are skipped, so (merge nil {:a 1}) is {:a 1}, and
   merging nothing at all is nil rather than {} — Clojure's contract, which
   lets (apply merge maps) work on an empty seq. A record merges as the map
   it is, yielding a plain map: the result carries keys the record's type
   never declared, so it cannot stay that type."
  [& maps]
  (reduce (fn [acc m]
            (cond
              (nil? m) acc
              ; Seed the accumulator with an EMPTY COLLECTION OF THE SAME
              ; KIND rather than a literal {}: merging into a sorted map
              ; must stay sorted, or `(merge sorted-cfg overrides)` would
              ; silently lose the ordering the caller chose it for.
              (nil? acc) (reduce (fn [a e] (assoc a (key e) (val e))) (empty-like m) (seq m))
              :else (reduce (fn [a e] (assoc a (key e) (val e))) acc (seq m))))
          nil maps))

(defn merge-with
  "Returns a map that consists of the rest of the maps conj-ed onto the
   first, with (f val-in-result val-in-later) resolving keys that appear
   in more than one map. Later maps win the merge when f is not called."
  [f & maps]
  (reduce (fn [acc m]
            (reduce (fn [a e]
                      (let [k (key e) v (val e)]
                        (if (contains? a k)
                          (assoc a k (f (get a k) v))
                          (assoc a k v))))
                    acc (seq m)))
          {} maps))

(defn mapcat
  "Returns the concatenation of (f x ...) for each x (in lockstep over
   several colls, as map does). Over a lazy seq it is lazy, so
   `(take 3 (mapcat f (range)))` returns; over a realised coll every (f x)
   is computed up front, as it always was."
  [f & colls]
  ;; A REALISED coll keeps the historical timing: every (f x) runs now, as
  ;; `(apply concat (map f coll))` did, and only the concatenation is lazy.
  ;; 460 call sites may lean on those effects (the JS emitter did: it read
  ;; its interned constants after a `mapcat` of emissions). A lazy input,
  ;; possibly infinite, yields lazily.
  (cond
    (next colls)
      (BeamLisp.Ns.Rt/lazy-cat
        (BeamLisp.Ns.Rt/map-multi f (first colls) (BeamLisp.Ns.Rt/k-to-list (next colls))))
    (BeamLisp.LazySeq/lazy? (first colls)) (BeamLisp.Ns.Rt/lazy-cat (map f (first colls)))
    :else (apply concat (map f (first colls)))))

(defn keep
  "Returns a lazy seq of the non-nil results of (f x) for x in coll —
   filter and map in one pass. Only nil is dropped: a `false` result is kept.
   Chunked, so the walk stays linear."
  [f coll]
  (chunked
    (fn [_ s]
      (let [c (BeamLisp.LazySeq/cell s)]
        (cond
          (nil? c) nil
          :else
          (let [x (f (ec.core.collections.seq/first c))]
            (ec.core.collections.tuple/from-list
              (list (if (nil? x) () (list x)) nil (ec.core.collections.seq/rest c)))))))
    nil
    (lazy-input coll)))

(defn keep-indexed
  "Returns a lazy seq of the non-nil results of (f i x), where i is the
   zero-based index of x in coll. Chunked; the index counts every element of
   the input, including the ones f rejects."
  [f coll]
  (chunked
    (fn [i s]
      (let [c (BeamLisp.LazySeq/cell s)]
        (cond
          (nil? c) nil
          :else
          (let [x (f i (ec.core.collections.seq/first c))]
            (ec.core.collections.tuple/from-list
              (list (if (nil? x) () (list x)) (inc i) (ec.core.collections.seq/rest c)))))))
    0
    (lazy-input coll)))

(defn map-indexed
  "Returns a lazy seq of (f i x), where i is the zero-based index of x in
   coll.

   The counterpart of `keep-indexed`, which kept only the non-nil
   results; this keeps every one. Both belong here — having only the
   filtering half meant reaching for a hand-rolled index fold whenever a
   position mattered and nil was a legitimate result.

   Chunked, like the other producers: up to `(BeamLisp.LazySeq/chunk_size)`
   results per shared memo cell."
  [f coll]
  (chunked
    (fn [i s]
      (let [c (BeamLisp.LazySeq/cell s)]
        (cond
          (nil? c) nil
          :else (let [x (ec.core.collections.seq/first c)]
                  (ec.core.collections.tuple/from-list
                    (list (list (f i x)) (inc i) (ec.core.collections.seq/rest c)))))))
    0
    (lazy-input coll)))

(defn partition-by
  "Applies f to each value in coll, splitting it each time f returns a new
   value. Returns a lazy seq of partitions, each a list of consecutive
   elements sharing one f-result. f is called exactly ONCE per element (as in
   Clojure) — the run is built single-pass off the cursor rather than by
   re-walking the input with take-while/drop-while, which called f twice per
   element and captured the unconsumed tail. The one f-value that ends a run
   is carried in the step state to open the next run, so no element is
   evaluated twice."
  [f coll]
  (chunked
    (fn [state s]
      (let [p (cond
                (ec.core.compare/equivalent? state :start)
                  (let [c (BeamLisp.LazySeq/cell s)]
                    (cond
                      (nil? c) nil
                      :else (let [x (ec.core.collections.seq/first c)]
                              (list x (f x) (ec.core.collections.seq/rest c)))))
                :else state)]
        (cond
          (nil? p) nil
          :else
          (let [r (partition-by-run f (second p) (first p) (nth p 2))
                pend (ec.core.collections.tuple/element-at-1 3 r)]
            (ec.core.collections.tuple/from-list
              (list (list (ec.core.collections.tuple/element-at-1 1 r))
                    pend
                    (if (nil? pend) nil true)))))))
    :start
    (lazy-input coll)))

(defn frequencies
  "Returns a map from distinct items in coll to the number of times each
   appears."
  [coll]
  (reduce (fn [counts x] (assoc counts x (inc (get counts x 0)))) {} coll))

(defn not-empty
  "Returns coll if it is non-empty, else nil."
  [coll]
  (when (seq coll) coll))

; peek/pop treat the stack-like end of a collection: a vector's last
; element, a list's first. beam-lisp has no O(1) tail view on a vector,
; so pop rebuilds — O(n), the honest cost of an immutable array without
; a shared tail.
(defn peek
  "Returns the last item in a vector, or the first item in a list.

   An ORDERED collection is not a stack — Clojure defines peek/pop on
   list, queue and vector only, and raises otherwise. Without the guard
   the fallback answers `first`, which looks like a feature (the smallest
   member!) while being a different operation wearing the same name."
  [coll]
  (cond
    (sorted? coll)
      (throw (ex-info (str "peek: a " (if (sorted-map? coll) "sorted map" "sorted set")
                           " is not a stack (use first / last-key)")
                      {:coll coll}))
    (vector? coll) (last coll)
    :else (first coll)))

(defn pop
  "Returns a collection with the last item of a vector (or the first of a
   list) removed. Popping an empty collection throws, as in Clojure."
  [coll]
  (cond
    ; See `peek`: not a stack. `pop` was the worse of the two — it
    ; returned a plain LIST, silently changing the collection's type as
    ; well as its meaning.
    (sorted? coll)
    (throw (ex-info (str "pop: a " (if (sorted-map? coll) "sorted map" "sorted set")
                         " is not a stack (use " (if (sorted-map? coll) "dissoc" "disj") ")")
                    {:coll coll}))

    (empty? coll)
    (throw (ex-info (if (vector? coll) "Can't pop empty vector" "Can't pop empty list") {}))

    (vector? coll)
    (reduce (fn [v x] (conj v x)) [] (butlast coll))

    :else (rest coll)))

(defn subvec
  "Returns a vector of the items in v from start (inclusive) to end
   (exclusive). Copies element-wise: beam-lisp vectors are immutable
   arrays with no shared tail, so this is O(end-start), not the O(1)
   Clojure slice."
  ([v start] (subvec v start (count v)))
  ([v start end]
   (loop [i start acc []]
     (if (< i end)
       (recur (inc i) (conj acc (nth v i)))
       acc))))

; --- for: list comprehension ------------------------------------------------
; Clojure's `for`, re-derived for the BEAM rather than ported from jank. The
; ported version carried Clojure's chunked-seq fast path — dead here (every
; beam-lisp seq is unchunked, `chunked-seq?` is constant false) — and so
; spliced the body expression into TWO branches. With the compiler's own
; scaffolding that made a `for` emit its body ×24 (see compiler `self-apply`),
; and nested `for`s multiplied: three deep was ×13 824, four never compiled.
;
; The invariant this definition keeps, and system.linear checks over every
; macro in core: THE BODY EXPRESSION APPEARS EXACTLY ONCE IN THE EXPANSION.
; Each binding group is one lazy iterator over its seq; modifiers nest
; inward (:let binds, :when skips by re-entering the loop, :while ends the
; group); an inner group's iterator is concatenated lazily onto the outer's
; continuation. Rightmost-fastest order, laziness, and destructuring binding
; forms are exactly Clojure's.
;
; Each group's iterator is CHUNKED, the same idea as the producers above: it
; walks a `lazy-input`-normalised cursor and emits up to
; `(BeamLisp.LazySeq/chunk_size)` results per shared memo cell. The thunk
; that carries the group's continuation therefore holds a cursor plus a small
; accumulator, never the raw unconsumed input — which is what kept a `for`
; over a long coll quadratic. An outermost group emits the body directly; an
; outer group emits one inner iterator per element and concatenates them at
; the chunk boundary. `(take 3 (for [x (range)] x))` forces one chunk.
(defmacro for
  "List comprehension. Takes a vector of one or more
   binding-form/collection-expr pairs, each followed by zero or more
   modifiers, and yields a lazy sequence of evaluations of expr.
   Collections are iterated in a nested fashion, rightmost fastest,
   and nested coll-exprs can refer to bindings created in prior
   binding-forms.  Supported modifiers are: :let [binding-form expr ...],
   :while test, :when test.

   (take 100 (for [x (range 100000000) y (range 1000000) :while (< y x)] [x y]))"
  [seq-exprs body-expr]
  (assert-macro-args
    (vector? seq-exprs) "a vector for its binding"
    (even? (count seq-exprs)) "an even number of forms in binding vector")
  (let [; [[bind expr [mod-k mod-v] …] …] — one group per binding pair
        to-groups (fn [seq-exprs]
                    (reduce (fn [groups [k v]]
                              (if (keyword? k)
                                (conj (pop groups) (conj (peek groups) [k v]))
                                (conj groups [k v])))
                            [] (partition 2 seq-exprs)))
        err (fn [& msg] (throw (apply str msg)))
        ; one group → the chunked iterator fn over its normalised seq.
        ; `emit` is the code that consumes ONE element and emits for it —
        ; the body (outermost group) or the inner iterator (an outer group);
        ; it is the only place the body expression appears.
        ; `top?` marks the outermost group, the one built once per `for`.
        ; Its chunk loop is a SHARED callback (`LazySeq/share_callback`) taking
        ; itself as its first argument, so each chunk's thunk captures a handle
        ; and the cursor, not the body's environment: a body closing over a big
        ; map copied it twice per 32 elements. Inner groups are built per outer
        ; element and keep the plain shape.
        emit-group (fn emit-group [[[bind expr & mod-pairs] & next-groups] top?]
                     (let [giter (gensym "iter__")
                           gself (gensym "self__")
                           again (fn [s] (if top? `(lazy-seq (~gself ~gself ~s)) `(~giter ~s)))
                           gs (gensym "s__")
                           gacc (gensym "acc__")
                           gn (gensym "n__")
                           gc (gensym "c__")
                           tails `(ec.core.collections.seq/rest ~gc)
                           ; An empty inner iterator contributes nil, never
                           ; a second copy of the step: every element spends
                           ; one unit of budget through ONE recur.
                           emit (if next-groups
                                  (let [[_ next-expr] (first next-groups)]
                                    `(let [inner# ~(emit-group next-groups false)
                                           ys# (seq (inner# (lazy-input ~next-expr)))]
                                       (recur ~tails (if ys# (cons ys# ~gacc) ~gacc) (dec ~gn))))
                                  `(recur ~tails (cons ~body-expr ~gacc) (dec ~gn)))
                           ; a skip SPENDS budget, like an emit: the chunk
                           ; is bounded by inputs walked, so a sparse :when
                           ; over an infinite coll still seals a chunk.
                           skip `(recur ~tails ~gacc (dec ~gn))
                           ; end the group: hand back what the chunk holds, an
                           ; outer group's inner iterators concatenated in ONE
                           ; FLAT `concat`. A nested `(concat y1 (concat y2 …))`
                           ; looks lazier but is pulled 32 elements deep by rt's
                           ; CHUNKED concat, and with a lazily generated tail it
                           ; never bottoms out: `(take 4 (for [x (range) y [0 1
                           ; 2]] [x y]))` walked the whole chain into the lazy
                           ; cache budget. One flat concat pulls only its first
                           ; inputs, and touches the tail only when they run out.
                           stop (if next-groups
                                  `(apply concat (reverse ~gacc))
                                  `(if (empty? ~gacc) nil (reverse ~gacc)))
                           ; chunk full: same, but the continuation is the
                           ; next chunk's iterator, so the tail stays lazy.
                           ; An all-skip chunk restarts the loop in place,
                           ; so no cell is ever an empty chain link.
                           flush (if next-groups
                                   `(if (empty? ~gacc)
                                      (recur ~gs () (BeamLisp.LazySeq/chunk_size))
                                      (apply concat (reverse (cons ~(again gs) ~gacc))))
                                   `(if (empty? ~gacc)
                                      (recur ~gs () (BeamLisp.LazySeq/chunk_size))
                                      (BeamLisp.LazySeq/chain (reverse ~gacc)
                                                              (fn [] ~(if top? `(~gself ~gself ~gs) `(~giter ~gs))))))
                           do-mod (fn do-mod [[[k v] & etc]]
                                    (cond
                                      (nil? k) emit
                                      (= k :let) `(let ~v ~(do-mod etc))
                                      (= k :while) `(if ~v ~(do-mod etc) ~stop)
                                      (= k :when) `(if ~v ~(do-mod etc) ~skip)
                                      :else (err "Invalid 'for' keyword " k)))]
                       (let [chunk-loop `(loop [~gs ~gs ~gacc () ~gn (BeamLisp.LazySeq/chunk_size)]
                                           (if (pos? ~gn)
                                             (let [~gc (BeamLisp.LazySeq/cell ~gs)]
                                               (if (ec.core.compare/equivalent? nil ~gc)
                                                 ~stop
                                                 (let [~bind (ec.core.collections.seq/first ~gc)]
                                                   ~(do-mod mod-pairs))))
                                             ~flush))]
                         (if top?
                           `(let [step# (BeamLisp.LazySeq/share_callback (fn [~gself ~gs] ~chunk-loop))]
                              (fn [s#] (lazy-seq (step# step# s#))))
                           `(fn ~giter [~gs] (lazy-seq ~chunk-loop))))))]
    `(let [iter# ~(emit-group (to-groups seq-exprs) true)]
       (iter# (lazy-input ~(second seq-exprs))))))

; --- wave 27: the prims Specter and faithful programs reach for ---
; Ten small gaps that gate the Specter slices: type/instance? (type
; identity), symbol (reader-faithful construction), sequence (seq that
; is () on empty), keys/vals (map projection in seq order), and
; vec/subs/dissoc/unreduced (collection & string edges). Each is
; written in beam-lisp, on the same RT prims the neighbours use — the
; file feeds itself, and none needs a runtime primitive.

(defn type
  "The type identity of x: the record/deftype module for a user type,
   else the keyword tag BeamLisp.Multi.type_of dispatches protocols on
   (:integer :float :binary :boolean :nil :keyword :list :vector :seq
   :map :fn :tuple :pid :reference). This is the ONE vocabulary — the
   same tags extend-type/extend-protocol key on — so (type o) answers
   exactly what protocol dispatch would ask. Clojure's (:type (meta x))
   first branch has no beam-lisp analogue: runtime values carry no
   :type metadata (meta/with-meta are form-level), so type is type_of."
  [x]
  (BeamLisp.Multi/type_of x))

(defn instance?
  "True when x is an instance of type t. t is a type identity from the
   type vocabulary: a record/deftype module, or one of the builtin
   keyword tags type returns — the check is (= (type x) t), exactly the
   equality a protocol dispatch performs. Builtins are named by their
   keyword tag: (instance? :vector v), (instance? :map m),
   (instance? :integer 5). User types by their module: (instance? Pt r)."
  [t x]
  (= (type x) t))

(defn symbol
  "Builds a symbol whose datum is exactly what the reader yields for a
   quoted symbol — the tagged tuple {:symbol, name} — so a symbol built
   at runtime is indistinguishable from one read from source. The
   2-arity (symbol ns name) yields a namespaced symbol (name string
   \"ns/name\", as the reader reads foo/bar); a nil or empty ns yields
   the bare name symbol, matching Clojure's (symbol nil \"x\")."
  ([x]
   (if (symbol? x) x
     (ec.core.collections.tuple/from-list (list :symbol (if (string? x) x (name x))))))
  ([ns x]
   (if (or (nil? ns) (= (str ns) ""))
     (symbol x)
     (ec.core.collections.tuple/from-list (list :symbol (str (name ns) "/" (name x)))))))

(defn sequence
  "Like seq, but returns () on an empty coll where seq returns nil —
   the whole reason Clojure keeps them apart. Always an actual seq (a
   lazy seq over the coll), never the coll itself — Clojure's sequence
   is a LazySeq, not the vector it wraps. The 2-arity applies a
   transducer to coll and seqs the result, () when it yields nothing."
  ([coll]
   (map identity (or (seq coll) ())))
  ([xform coll]
   (map identity (or (seq (transduce xform conj [] coll)) ()))))

(defn keys
  "The keys of a map, in the same order seq yields its entries — nil for
   an empty or nil map, as in Clojure. A record's seq iterates its
   public fields, so (keys some-record) reads the field names. Order is
   consistent with vals: (zipmap (keys m) (vals m)) round-trips m."
  [m]
  (when (seq m) (map key (seq m))))

(defn vals
  "The values of a map, in the same order seq yields its entries — nil
   for an empty or nil map. Pairs with keys: (zipmap (keys m) (vals m))
   round-trips m."
  [m]
  (when (seq m) (map val (seq m))))

(defn vec
  "Creates a new vector of coll's contents: nil → [], a lazy seq →
   realized (the seq layer is chunked at 32), a set → its members, a
   map → its [k v] entries.

   Builds the vector in ONE pass rather than conj-ing element by element.
   Each `conj` returns a fresh struct and, past 32 elements, walks the
   trie — so the incremental route cost 3-7x more and scaled worse:

     N          500    1000    2000    4000
     conj-wise 3081us 10261   31935   62741
     one-pass   637us  1732    7195    9342

   This matters more than it looks: `mapv` and `filterv` are `(vec (map
   …))` and `(vec (filter …))`, so every eager collection traversal in
   the language paid it."
  [coll]
  (if (vector? coll)
    coll
    (BeamLisp.Vector/new (BeamLisp.Ns.Rt/k-to-list coll))))

(defn subs
  "The substring of s from start (inclusive) to end (default (count s))
   exclusive. Indices are char-based, matching count (so multi-byte
   characters are not split). An out-of-range or inverted index raises,
   as in Clojure's StringIndexOutOfBounds."
  ([s start] (subs s start (count s)))
  ([s start end]
   (if (or (neg? start) (> end (count s)) (< end start))
     (throw (ex-info (str "subs: index out of range " start " " end
                          " for length " (count s)) {}))
     (String/slice s start (- end start)))))

(defn unreduced
  "If x is a Reduced — reduce's early-exit sentinel — returns its
   wrapped value; otherwise returns x unchanged."
  [x]
  (if (reduced? x) (deref x) x))

;; A reference struct is a struct-is-a-map hazard: it passes no plain-
;; map check yet Map/delete would silently peel its fields. Collection
;; fns RAISE on references (wave-1 rule); dissoc, which edits a value
;; directly, needs the same guard instead of reopening the hole.
(defn ref-type?
  "True when x is one of the reference structs (Atom, Volatile, Promise,
   Future, Reduced) — a value behind an indirection, never a collection.
   The module atoms are reached by name (String/to_atom) because a
   qualified symbol in a set literal resolves as a var, not a module."
  [x]
  (contains? #{(String/to_atom "Elixir.BeamLisp.Atom")
              (String/to_atom "Elixir.BeamLisp.Volatile")
              (String/to_atom "Elixir.BeamLisp.Promise")
              (String/to_atom "Elixir.BeamLisp.Future")
              (String/to_atom "Elixir.BeamLisp.Reduced")}
             (type x)))

(defn dissoc
  "Returns a map without the given keys (variadic). nil → nil, as in
   Clojure. On a record, dissoc'ing a declared field yields a PLAIN map
   — Clojure's contract — and the struct's __struct__ marker is dropped
   too, so the result is a real map, never a half-broken struct.
   Dissoc'ing a non-declared key (an assoc'd extra) keeps it a record.
   A reference struct raises, like the other collection fns. Any other
   non-map value is returned unchanged (Clojure's identity behaviour)."
  ([m] m)
  ([m k]
   (cond
     (nil? m) nil
     (ref-type? m)
       (throw (ex-info (str "dissoc: " (type m) " is a reference, not a collection") {}))
     ; An ordered map's entries live in a tree, not in struct fields:
     ; Map/delete would edit the STRUCT (leaving the key present), so
     ; sorted maps dispatch to a tree-aware delete. This clause must
     ; precede the record and map? clauses — a sorted map answers true
     ; to map?, and is a struct besides.
     (sorted-map? m) (sorted-dissoc m k)
     (BeamLisp.Record/record? m)
       (if (contains? (set (BeamLisp.Record/fields_of (type m))) k)
         (Map/delete (Map/delete m k) :__struct__)
         (Map/delete m k))
     ; keys are value-equal (Q3): `(dissoc {1 :x} 1.0)` is `{}`, and a stored
     ; representative goes with its key (rt.bl, "stored representatives").
     (map? m) (BeamLisp.Ns.Rt/key_del m k)
     :else m))
  ([m k & ks] (reduce (fn [acc x] (dissoc acc x)) (dissoc m k) ks)))

;; ============================================================================
;; Nested access, higher-order composition, and the string namespace.
;;
;; These are core Clojure vocabulary that beam-lisp was missing. Audited by
;; probing the live runtime (see PLAN-021): of 66 everyday fns, 22 were absent
;; — get-in/assoc-in/update-in/update, mapv/filterv, group-by/sort-by/remove,
;; comp/partial/constantly/juxt, letfn, and the whole `str` surface.
;;
;; Written HERE, in beam-lisp, rather than as rt.ex primitives: each one is a
;; few lines over existing primitives, and a core written in the language is
;; the flagship argument for the language. Anything genuinely hot can move to
;; rt.ex later WITHOUT changing these contracts.
;; ============================================================================

(defn to-list
  "A plain Erlang list from any beam-lisp collection: vector, list, lazy seq,
   set, or nil. The normalizing step every Elixir `Enum/*` call needs, since
   Enum does not know BeamLisp.Vector.

   Exists in `optics` too (deliberately duplicated there so that namespace
   stays standalone); this is the core copy every other fn uses."
  [c]
  (cond
    (nil? c) (list)
    (vector? c) (BeamLisp.Vector/to_list c)
    ; Direct rather than via Enum: the members are already a MapSet, so
    ; this answers without a protocol dispatch.
    (set? c) (BeamLisp.Set/to_list c)
    (BeamLisp.LazySeq/lazy? c) (BeamLisp.Ns.Rt/k-to-list c)
    ; Via `seq`, not `Enum/to_list`: a map entry must come back as a
    ; beam-lisp VECTOR `[k v]`, which is what `seq` produces and what
    ; every consumer expects. `Enum/to_list` yields raw Erlang 2-tuples,
    ; so `to-list` and `seq` disagreed about the same map — and `vec`
    ; leaked tuples into user data.
    (map? c) (BeamLisp.Ns.Rt/seq c)
    ; A string is a collection of single-character strings, matching what
    ; `count` and `subs` already assume. Falling through to `:else`
    ; returned the string itself, so `(into [] "ab")` answered `[nil]` —
    ; silently wrong, which is worse than the crash it replaced.
    (string? c) (String/graphemes c)
    :else c))

;; ── nested access ───────────────────────────────────────────────────────────
;; The `not-found` arities matter: `(get-in m ks)` returning nil is ambiguous
;; between "absent" and "present but nil", and callers that need to tell the
;; difference otherwise reach for `contains?` at every level.

(defn get-in
  "The value at path `ks` in a nested associative structure, or `not-found`
   (default nil) when any level is absent. An empty path returns `m` itself."
  ([m ks] (get-in m ks nil))
  ([m ks not-found]
   ;; Native structs implement lookup without being collections. Membership
   ;; cannot decide whether their field is absent or present with a nil value.
   (let [missing (ec.system.process/make-ref)]
     (loop [cur m path (seq ks)]
       (cond
         (nil? path) cur
         (nil? cur) not-found
         :else
         (let [value (get cur (first path) missing)]
           (if (identical? value missing) not-found
             (recur value (next path)))))))))

(defn assoc-in
  "Associate `v` at path `ks`, creating intermediate MAPS as needed.
   `(assoc-in {} [:a :b] 1)` → `{:a {:b 1}}`."
  [m ks v]
  (let [k (first ks)
        rest-ks (next ks)]
    (if (nil? rest-ks)
      (assoc m k v)
      (assoc m k (assoc-in (get m k {}) rest-ks v)))))

(defn update
  "Apply `f` to the value at key `k`, with any extra args. The key may be
   absent: `f` then receives nil, as in Clojure."
  ([m k f] (assoc m k (f (get m k))))
  ([m k f a] (assoc m k (f (get m k) a)))
  ([m k f a b] (assoc m k (f (get m k) a b)))
  ([m k f a b & more] (assoc m k (apply f (get m k) a b more))))

(defn update-in
  "Apply `f` to the value at path `ks`, creating intermediate maps as needed."
  ([m ks f]
   (let [k (first ks) rest-ks (next ks)]
     (if (nil? rest-ks)
       (assoc m k (f (get m k)))
       (assoc m k (update-in (get m k {}) rest-ks f)))))
  ([m ks f & args]
   (update-in m ks (fn [x] (apply f x args)))))

;; ── eager collection variants ───────────────────────────────────────────────
;; map/filter are LAZY here (wave 10). `mapv`/`filterv` force to a vector,
;; which is what you want when the result is about to be indexed or counted.

; `mapv`/`filterv` are EAGER by contract, so they never build a lazy node. The
; old `(vec (map …))` minted a memo cell, walked its captured environment for
; cycle edges, claimed its fold recipe and published the result — ~3 800
; reductions to map 10 elements — only to throw the node away. One kernel fold
; does the same work: `f`/`pred` once per element, left to right, the same
; exception at the same element, and the same element order in the vector.
(defn mapv
  "Like `map`, but returns a VECTOR (eager)."
  ([f coll]
   (BeamLisp.Vector/new
     (lists/reverse
       (BeamLisp.Ns.Rt/k-reduce (fn [acc x] (ec.core.collections.seq/append (list (f x)) acc)) () coll))))
  ([f c1 c2] (vec (map f c1 c2))))

(defn filterv
  "Like `filter`, but returns a VECTOR (eager)."
  [pred coll]
  (BeamLisp.Vector/new
    (lists/reverse
      (BeamLisp.Ns.Rt/k-reduce (fn [acc x] (if (pred x) (ec.core.collections.seq/append (list x) acc) acc)) () coll))))

(defn remove
  "The complement of `filter`: elements for which `(pred x)` is falsey."
  [pred coll]
  (filter (fn [x] (not (pred x))) coll))

(defn group-by
  "A map of `(f x)` → vector of the x's yielding it. Insertion order within
   each group is preserved."
  [f coll]
  (reduce (fn [acc x]
            (let [k (f x)]
              (assoc acc k (conj (get acc k []) x))))
          {}
          coll))

(defn sort-by
  "A sorted SEQUENCE of `coll`, ordered by `(keyfn item)`. The 3-arity takes a
   comparator `(cmp a b)` over the KEYS returning a NEGATIVE number, zero, or
   a positive number — the three-way shape `sort` and `compare` use, NOT a
   boolean predicate. Passing `<` here silently mis-sorts: `sort` tests the
   result with `<= 0`, and `true` fails that, so every pair compares as
   greater-than and the input comes back in an arbitrary order (observed).

   Built on `sort` rather than on `Enum/sort_by` so the return type is a plain
   list, matching both `sort` and Clojure. Returning a vector here broke two
   tests that pin jank's own vendored `sort-by` (`tests/fixtures/jank/`), which
   delegates to `sort` and is byte-for-byte upstream: the fixture is the
   SPECIFICATION, so core bends to it, never the reverse."
  ([keyfn coll] (sort-by keyfn compare coll))
  ([keyfn cmp coll]
   ;; Each key is computed ONCE (decorate, stable sort, undecorate): the
   ;; comparator used to call `keyfn` twice per comparison, 2·n·log n calls.
   (lists/map (fn [pair] (ec.core.collections.tuple/element-at-1 1 pair))
     (sort (fn [a b] (cmp (ec.core.collections.tuple/element-at-1 2 a) (ec.core.collections.tuple/element-at-1 2 b)))
           ;; eager: a lazy `map` here made memo cells for a finite sort
           ;; (tests/bl/datom/zone_test.bl runs sort-by with no lazy budget)
           (mapv (fn [x] (tuple x (keyfn x))) coll)))))

;; ── function composition ────────────────────────────────────────────────────

(defn comp
  "Compose fns right-to-left: `((comp f g) x)` = `(f (g x))`.
   Zero args yields `identity`, matching Clojure."
  ([] identity)
  ([f] f)
  ([f g] (fn [& args] (f (apply g args))))
  ([f g h] (fn [& args] (f (g (apply h args)))))
  ([f g h & fs]
   (let [all (concat (list f g h) fs)]
     (fn [& args]
       (let [rf (reverse all)]
         (reduce (fn [acc fun] (fun acc))
                 (apply (first rf) args)
                 (rest rf)))))))

(defn partial
  "Partially apply `f` to the leading `args`."
  ([f] f)
  ([f a] (fn [& more] (apply f a more)))
  ([f a b] (fn [& more] (apply f a b more)))
  ([f a b c] (fn [& more] (apply f a b c more)))
  ([f a b c & more] (fn [& later] (apply f (concat (list a b c) more later)))))

(defn constantly
  "A fn of any arity that always returns `x`."
  [x]
  (fn [& _] x))

(defn juxt
  "A fn returning a VECTOR of each supplied fn applied to the args:
   `((juxt a b) x)` → `[(a x) (b x)]`."
  ([f] (fn [& args] [(apply f args)]))
  ([f g] (fn [& args] [(apply f args) (apply g args)]))
  ([f g h] (fn [& args] [(apply f args) (apply g args) (apply h args)]))
  ([f g h & fs]
   (let [all (concat (list f g h) fs)]
     (fn [& args] (vec (map (fn [fun] (apply fun args)) all))))))

;; ── strings ─────────────────────────────────────────────────────────────────
;; Named without a `str/` prefix because beam-lisp has no namespace aliasing
;; for core; these live alongside `str` itself. Every one delegates to Elixir's
;; String module, so they are GRAPHEME-correct — the same property that made
;; spell.ui's editing honest where the jank original counted codepoints.

(defn join
  "Join `coll` into a string. The 1-arity concatenates; the 2-arity puts
   `sep` between elements. Arg order is Clojure's (sep first), NOT Elixir's."
  ([coll] (Enum/join (to-list coll) ""))
  ([sep coll] (Enum/join (to-list coll) sep)))

(defn split
  "Split `s` on `re-or-str`, returning a vector of parts."
  [s sep]
  (vec (String/split s sep)))

(defn trim
  "Trim leading and trailing whitespace."
  [s]
  (String/trim s))

(defn triml [s] (String/trim_leading s))
(defn trimr [s] (String/trim_trailing s))

(defn starts-with?
  "Does `s` begin with `prefix`?"
  [s prefix]
  (String/starts_with? s prefix))

(defn ends-with?
  "Does `s` end with `suffix`?"
  [s suffix]
  (String/ends_with? s suffix))

(defn includes?
  "Does `s` contain `sub`?"
  [s sub]
  (String/contains? s sub))

(defn upper-case [s] (String/upcase s))
(defn lower-case [s] (String/downcase s))

(defn blank?
  "True for nil, \"\", or a string of only whitespace. The check a form
   validator actually wants — `(empty? \"  \")` is false and misleads."
  [s]
  (cond
    (nil? s) true
    (not (string? s)) false
    :else (= "" (String/trim s))))

(defn replace-str
  "Replace EVERY occurrence of `match` in `s` with `replacement`.
   Named `replace-str` because Clojure's `replace` is the collection fn."
  [s match replacement]
  (String/replace s match replacement))

;; ── hashing ─────────────────────────────────────────────────────────────────

(defn sha256-hex
  "Lowercase hex SHA-256 of a string. The stable identity used for contract
   fingerprints, so it must agree byte-for-byte with other runtimes' SHA-256."
  [s]
  (String/downcase (Base/encode16 (crypto/hash :sha256 s))))

(defmacro letfn
  "Bind local functions, MUTUALLY RECURSIVE, then evaluate body:

     (letfn [(even2? [n] (if (= n 0) true  (odd2? (dec n))))
             (odd2?  [n] (if (= n 0) false (even2? (dec n))))]
       (even2? 10))

   Why not `let` + `fn`: a `let` binding cannot see its own name, let alone a
   sibling declared later, so a recursive local written with `let` fails with
   an unbound-var error at call time. Each fn is therefore bound to a
   placeholder first and REBOUND to a closure that resolves its siblings
   through the same scope — the standard letrec construction.

   Implemented with an atom holding the function table: every body resolves a
   sibling by NAME at call time, so declaration order does not matter and a
   cycle of any length works."
  [bindings & body]
  (assert-macro-args
    (vector? bindings) "a vector of (name [args] body) forms")
  ;; A lone function has no siblings. Named fn provides recursion even
  ;; after escape, without pinning a closure table in the atom hub.
  (if (= 1 (count bindings))
    (let [spec (first bindings)
          name (first spec)]
      `(let [~name (fn ~name ~@(rest spec))]
         ~@body))
    (let [specs (vec (map (fn [spec]
                       {:name (first spec)
                        :argv (second spec)
                        :body (rest (rest spec))})
                     bindings))
          ;; Sibling rebinding only needs names. Retaining every full body in
          ;; each of N sibling walks makes compiler-data admission quadratic.
          names (vec (map :name specs))
          tbl (gensym "letfn-tbl")
          ;; Every generated scope has identical immutable sibling lookups.
          ;; Build their syntax once; splice it into each scope without rerunning
          ;; a constructor over all siblings for every function declaration.
          rebindings (vec (mapcat (fn [sibling]
                                    [sibling
                                     `(get (deref ~tbl) ~(keyword (str sibling)))])
                                  names))]
      `(let [~tbl (atom {})]
         ;; each entry closes over the TABLE, not over its siblings directly,
         ;; so a call resolves the current definition of any sibling.
         ~@(map (fn [s]
                  `(swap! ~tbl assoc
                          ~(keyword (str (get s :name)))
                          (fn ~(get s :argv)
                            ;; rebind every sibling name inside the body
                            (let [~@rebindings]
                              ~@(get s :body)))))
                specs)
         (let [~@rebindings]
           ~@body)))))
(defn index-of
  "The index of the first occurrence of `sub` in `s`, or nil when absent.

   nil rather than -1: a sentinel index is a number that arithmetic will happily
   consume, so `(subs s (index-of s x))` on a miss silently reads from the end
   instead of failing. nil forces the caller to decide, and `if-let`/`when-let`
   make that ergonomic.

   Character indices, not bytes — `String/split` and `subs` are grapheme-aware
   here, so mixing a byte offset into them would corrupt any non-ASCII string."
  [s sub]
  ;; NB `String/split` wants a keyword LIST for options, not a map: a map
  ;; raises FunctionClauseError rather than being coerced.
  (let [parts (String/split s sub (list [:parts 2]))]
    (if (= 1 (count parts))
      nil
      (count (first parts)))))

(defn last-index-of
  "The index of the LAST occurrence of `sub` in `s`, or nil when absent."
  [s sub]
  (let [parts (String/split s sub)]
    (if (= 1 (count parts))
      nil
      (- (count s) (count (last parts)) (count sub)))))

;; ── tuples ──────────────────────────────────────────────────────────────────
;; beam-lisp has no tuple LITERAL, but the BEAM is made of tuples: every OTP
;; reply, every `:httpc` response, every `{:ok, v}` from Elixir arrives as one.
;; Without these, interop means reaching for `ec.core.collections.tuple/element-at-1` with 1-based
;; indices in the middle of otherwise 0-based code — which is exactly the kind
;; of off-by-one that survives review.

(defn tuple?
  "True for an Erlang tuple."
  [x]
  (ec.core.types/tuple? x))

(defn elem
  "The element at 0-based index `i` of tuple `t`.

   ZERO-based, matching Elixir's `elem/2` and every other accessor here, NOT
   Erlang's 1-based `element/2`. Mixing the two conventions in one codebase is a
   reliable source of off-by-one bugs, so the boundary is converted once, here."
  [t i]
  (ec.core.collections.tuple/element-at-1 (inc i) t))

(defn tuple-size
  "The number of elements in a tuple."
  [t]
  (ec.core.collections.tuple/size t))

(defn tuple
  "Build a tuple from the given values: `(tuple :ok 1)` → `{:ok, 1}`."
  [& xs]
  ; A call site's rest args are ALWAYS a proper list, and `to-list` of a list
  ; is that list — but asking `to-list` costs ~80 reductions of `nil?`/
  ; `vector?`/`set?` dispatch, and `tuple` is on the runtime's own hot path
  ; (every `Env/fetch!` builds two). Only an `apply` over a non-list needs it.
  (ec.core.collections.tuple/from-list (if (ec.core.types/list? xs) xs (to-list xs))))

(defn tuple->vec
  "A tuple as a vector, for when it is more convenient to index or map over."
  [t]
  (vec (ec.core.collections.tuple/to-list t)))

;; ── side-effecting iteration ────────────────────────────────────────────────
;; `map` is LAZY here, so `(map send! xs)` sends NOTHING until something forces
;; the seq — a silent no-op that looks like working code. These force.

(defn run!
  "Apply `f` to every element for side effects, eagerly. Returns nil.
   The eager counterpart to `map` when the result is not wanted."
  [f coll]
  (reduce (fn [_ x] (f x) nil) nil coll)
  nil)

(defmacro dotimes
  "Evaluate body with index from zero below n; evaluate n once and return nil."
  [bindings & body]
  (assert-macro-args
   (vector? bindings) "a vector for its binding"
   (= 2 (count bindings)) "exactly two forms in its binding vector"
   (symbol? (first bindings)) "a symbol for its index")
  (let [raw-idx (first bindings) index (if (= raw-idx (quote _)) (gensym "dotimes__") raw-idx) limit (second bindings)]
   `(let [limit# ~limit]
     (loop [~index 0]
      (when (< ~index limit#)
       ~@body
       (recur (inc ~index)))))))

(defmacro doseq
  "Bind each element of `coll` to `binding` and evaluate `body` for effect:

     (doseq [d deltas] (send! target d))

   Returns nil. Exists because `(map f xs)` is lazy: without forcing, a loop
   written with map performs NO side effects, which reads as a bug in whatever
   was supposed to receive them rather than in the loop."
  [bindings & body]
  (assert-macro-args
    (vector? bindings) "a vector binding"
    (even? (count bindings)) "an even number of forms in the binding vector")
  ; Effects must not depend on optional memo admission. Each binding group
  ; folds eagerly; :while halts only that group's fold, and :when skips only
  ; its current value. The rightmost binding still runs fastest.
  (if (and (= 2 (count bindings)) (not (keyword? (get bindings 0))))
    (let [sym (get bindings 0) coll (get bindings 1)]
      `(run! (fn [~sym] ~@body) ~coll))
    (let [groups (reduce (fn [groups [k v]]
                           (if (keyword? k)
                             (conj (pop groups) (conj (peek groups) [k v]))
                             (conj groups [k v]))) [] (partition 2 bindings))
          emit-group (fn emit-group [groups]
                       (if (seq groups)
                         (let [[bind expr & mod-pairs] (first groups)
                               emit (emit-group (next groups))
                               do-mod (fn do-mod [[[k v] & more]]
                                        (cond
                                          (nil? k) emit
                                          (= k :let) `(let ~v ~(do-mod more))
                                          (= k :when) `(when ~v ~(do-mod more))
                                          (= k :while) `(if ~v ~(do-mod more) (reduced nil))
                                          :else (throw (str "Invalid 'doseq' keyword " k))))]
                           `(do (reduce (fn [_# ~bind] ~(do-mod mod-pairs)) nil ~expr) nil))
                         `(do ~@body nil)))]
      (emit-group groups))))

;; ── ordered collections ─────────────────────────────────────────────────────
;;
;; `sorted-map` / `sorted-set` are the ORDERED siblings of `{}` / `set`. A
;; hashed collection answers "is x present?"; an ordered one also answers
;; "everything between A and B, in order" — which is the whole basis of an
;; index range scan, and why these exist (PLAN-033).
;;
;; The substrate is `:gb_trees` (BeamLisp.Sorted): O(log n) ops and an
;; iterator that STARTS at an arbitrary key, so `subseq` over a narrow range
;; never walks the keys below it. The vocabulary lives here; Elixir keeps
;; only what genuinely needs the tree.

(defn sorted-map
  "An ordered map from flat key/value args: `(sorted-map :b 2 :a 1)`.

   Iteration, `seq`, `first`, `keys` and printing are all in KEY ORDER — a
   plain `{}` is insertion-ordered by accident of the BEAM's map
   implementation, which is not a contract to rely on. Reach for this
   whenever the order is part of the meaning rather than a coincidence."
  [& kvs]
  (sorted-map-of (partition 2 (or kvs '()))))

(defn sorted-set
  "An ordered set: `(sorted-set 3 1 2)` → `#{1 2 3}`.

   `first` is the SMALLEST member and `last-key` the largest, both O(log n)
   rather than a full scan — the property that makes range work cheap."
  [& xs]
  (sorted-set-of (or xs '())))

(defn into-sorted-map
  "A sorted map built from a collection of `[k v]` entries.
   The collection-taking counterpart to the variadic `sorted-map`."
  [entries]
  (sorted-map-of entries))

(defn into-sorted-set
  "A sorted set of a collection's distinct elements.
   The collection-taking counterpart to the variadic `sorted-set`."
  [coll]
  (sorted-set-of coll))

(defn range-of
  "Ascending elements of a sorted collection between INCLUSIVE bounds.

   `nil` means unbounded on that side, so `(range-of s 10 nil)` is
   everything from 10 up. A sorted set yields members; a sorted map yields
   `[k v]` entries.

   The scan begins AT the lower bound rather than filtering from the start,
   so cost is proportional to the RESULT, not the collection. This is the
   primitive an EAV index scan is built from — `[?e :person/age ?a]` with
   `?a` bounded becomes exactly this call."
  [coll start stop]
  (subseq coll start stop))

(defn reverse-range-of
  "As `range-of`, descending. Bounds stay `[start stop]` in ASCENDING terms —
   `(reverse-range-of s 1 3)` yields 3, 2, 1 — so swapping `range-of` for
   this one never changes WHICH elements come back, only their order."
  [coll start stop]
  (rsubseq coll start stop))

;; ── numeric core ────────────────────────────────────────────────────────────
;;
;; `max-key` and `min-key` shipped without the simpler fns they are named
;; after, and `mod`/`rem` shipped without `quot` (FEAT-006). Each is a
;; one-liner over existing primitives; none needs Elixir.

(defn max
  "The greatest of its arguments.

   Variadic, as in Clojure. Comparison is numeric, so `(max 1.5 2)` is 2
   across int and float."
  ([x] x)
  ([x y] (if (> x y) x y))
  ([x y & more] (reduce (fn [a b] (if (> a b) a b)) (if (> x y) x y) more)))

(defn min
  "The least of its arguments. Variadic, as in Clojure."
  ([x] x)
  ([x y] (if (< x y) x y))
  ([x y & more] (reduce (fn [a b] (if (< a b) a b)) (if (< x y) x y) more)))

(defn abs
  "Absolute value, preserving int/float type."
  [x]
  (if (neg? x) (- x) x))

(defn quot
  "Truncating integer division — the companion to `mod` and `rem`.

   Truncates TOWARD ZERO, so `(quot -7 2)` is -3 where `mod` would floor
   to -4. That difference is the reason both exist."
  [n d]
  (ec.core.numbers/quot n d))

;; ── the primitives' docs, from the runtime's own vars ─────────────────────────
;;
;; `rt/seed-core` seeds the primitives into this namespace BEFORE the prelude
;; loads, so they have no `defn` here and nothing for `doc` to read: `conj`,
;; `assoc`, `range` … answered "(no docstring)". The runtime is a beam-lisp
;; namespace, so its public defns carry their docstrings as var metadata like any
;; other; this copies each one onto the `core` name it seeds. One pass over the
;; seeded names, at load, from memory — no source file is read.

(def ^:private prim-docs-installed
  "Whether the primitives' docs were attached during this load.

   The attach is the INIT of a def on purpose. A namespace's AOT module
   initializes its DEFINITIONS; a bare top-level expression in the file is not
   run on that path, and the prelude is loaded AOT in every normal boot, so a
   bare form would be dead code in practice."
  (do
    (doseq [row (BeamLisp.Env/match (ec.core.collections.tuple/from-list (list (ec.core.collections.tuple/from-list (list "rt" :$1)) :_)))]
      (let [n (first row)
            m (BeamLisp.Env/meta "rt" n)
            d (when (and (ec.core.types/tuple? m) (= :ok (ec.core.collections.tuple/element-at-1 1 m))) (:doc (ec.core.collections.tuple/element-at-1 2 m)))
            own (BeamLisp.Env/meta "core" n)]
        (when (and d
                   (let [r (try (BeamLisp.Env/peek "core" n) (catch _e nil))] (and (ec.core.types/tuple? r) (= :ok (first r))))
                   (not (and (ec.core.types/tuple? own) (= :ok (ec.core.collections.tuple/element-at-1 1 own)) (:doc (ec.core.collections.tuple/element-at-1 2 own)))))
          (BeamLisp.Env/put_meta "core" n {:doc d}))))
    true))

;; ── require, and the namespace table it writes ────────────────────────────────
;;
;; `(require …)` is the `(:require …)` clause of `ns` as a function, for the
;; namespace that is current when it RUNS: a REPL session's `user`, a harness
;; task's namespace, a script. It does what the compiled clause does
;; (compiler.bl `compile-ns`): load the target, then record aliases and refers
;; in `BeamLisp.Env`. Later forms compile against that table, so an alias made
;; at the prompt holds in the next form, exactly as after `(ns user (:require …))`.
;;
;; Unlike the clause it always loads now, rather than declaring a deferred load:
;; at a prompt the reader wants the failure on this line, not at first use.
;; A refused request changes nothing — every check runs before the first write.

(defn- require-name [x] (if (string? x) x (str x)))

(defn- require-near
  "Up to five loaded namespaces whose names share the last segment of `target`
   or start with its first one: the reader's next guess."
  [target]
  (let [parts (String/split target ".")
        tail (last parts)
        head (first parts)]
    (vec (take 5 (sort (filter (fn [n] (or (some? (index-of n tail)) (starts-with? n (str head "."))))
                               (BeamLisp.Env/namespaces)))))))

(defn- require-present? [target]
  (or (some? (BeamLisp.Loader/source_path target))
      (some? (some (fn [n] (when (= n target) n)) (BeamLisp.Env/namespaces)))))

(defn- require-reload!
  "Reload `target` from its source through the coherent reload bundle
   (`reload/stage` then `reload/commit`), so a reload that does not fit is
   refused whole and the running code stays as it was."
  [target]
  (let [src (BeamLisp.Loader/source_content target)]
    (when (nil? src)
      (throw (ex-info (str "Cannot reload " target ": it has no source file")
                      {:kind :require/no-source :ns (symbol target)})))
    (BeamLisp.Loader/ensure_loaded "reload")
    (BeamLisp.Ns.Rt/invoke (BeamLisp.Env/fetch! "reload" "stage") (list target src))
    (let [r (BeamLisp.Ns.Rt/invoke (BeamLisp.Env/fetch! "reload" "commit") (list))]
      (when (and (map? r) (contains? #{:held :blocked} (:status r)))
        (throw (ex-info (str "Reload of " target " refused: " (pr-str (:errors r)))
                        {:kind :require/reload-refused :ns (symbol target) :errors (:errors r)})))
      r)))

(defn- require-specs
  "Flatten Clojure's prefix lists: `[clojure string [set :as s]]` names
   `clojure.string` and `[clojure.set :as s]`. Any other spec is itself."
  [spec]
  (if (and (vector? spec) (> (count spec) 1)
           (not (keyword? (second spec))))
    (let [prefix (require-name (first spec))]
      (map (fn [s]
             (if (vector? s)
               (vec (cons (symbol (str prefix "." (require-name (first s)))) (rest s)))
               (symbol (str prefix "." (require-name s)))))
           (rest spec)))
    (list spec)))

(defn- require-plan
  "Check one spec against the namespace table without writing anything:
   {:target :aliases [[alias target]…] :refer :all|[name…]|nil :load? bool}."
  [here spec]
  (let [parts (if (vector? spec) spec [spec])
        target (require-name (first parts))
        opts (apply hash-map (rest parts))
        as (get opts :as)
        as-alias (get opts :as-alias)
        refer (get opts :refer)
        aliases (vec (map (fn [a] [(require-name a) target]) (remove nil? [as as-alias])))]
    (doseq [[a t] aliases]
      (let [prev (BeamLisp.Env/alias_target here a)]
        (when (and (some? prev) (not= prev t))
          (throw (ex-info (str "Alias " a " already exists in namespace " here ", aliasing " prev)
                          {:kind :require/alias-taken :alias (symbol a) :target (symbol prev)})))))
    {:target target :aliases aliases :refer refer :load? (nil? as-alias)}))

(defn require
  "Load namespaces and make their names available in the current namespace,
   with Clojure's `require` semantics. Each argument is a spec or a flag:

     (require 'clojure.string)                    load it
     (require '[clojure.string :as s])            … and alias it
     (require '[clojure.string :refer [join]])    … and refer names
     (require '[clojure.string :refer :all])      … every public name
     (require '[clojure.string :as-alias s])      alias without loading
     (require '[clojure [string :as s] set])      a prefix list
     (require 'my.ns :reload)                     reload from source

   A spec's namespace may live in a .bl, .bl.md or .bl.org file; a literate
   module's cells are its namespace. Requiring a loaded namespace again only
   updates aliases and refers. `:reload-all` reloads the named namespace like
   `:reload`; its dependencies are not reloaded. Throws ex-info with `:kind`
   :require/not-found (with `:near` guesses), :require/alias-taken,
   :require/not-public or :require/reload-refused, before changing anything.
   Returns nil."
  [& args]
  (let [here (BeamLisp.Env/current_ns)
        flags (set (filter keyword? args))
        reload? (or (contains? flags :reload) (contains? flags :reload-all))
        specs (mapcat require-specs (remove keyword? args))
        plans (vec (map (fn [s] (require-plan here s)) specs))]
    (doseq [p plans]
      (when (:load? p)
        (let [t (:target p)
              missing (fn [] (ex-info (str "Could not locate " t " (.bl, .bl.md or .bl.org) on the source path")
                                      {:kind :require/not-found :ns (symbol t) :near (require-near t)}))]
          (if reload?
            (require-reload! t)
            ;; the loader refuses an unknown namespace with a plain error; say it
            ;; as data (`:kind`, `:near`) and let every other failure through
            (try (BeamLisp.Loader/ensure_loaded t)
                 (catch e
                   (if (and (not (require-present? t))
                            (starts-with? (str (ex-message e)) "namespace not found"))
                     (throw (missing))
                     (throw e)))))
          (when-not (require-present? t) (throw (missing))))))
    (doseq [p plans]
      (let [r (:refer p) t (:target p)]
        (when (and (some? r) (not= :all r))
          (let [pub (set (BeamLisp.Env/public_names t))
                missing (vec (remove (fn [s] (contains? pub (require-name s))) r))]
            (when (not (empty? missing))
              (throw (ex-info (str "Not public in " t ": " (pr-str missing))
                              {:kind :require/not-public :ns (symbol t) :names missing})))))))
    (doseq [p plans]
      (let [r (:refer p) t (:target p)]
        (doseq [[a target] (:aliases p)] (BeamLisp.Env/add_alias here a target))
        (cond
          (= :all r) (BeamLisp.Env/add_refer_all here t)
          (some? r) (doseq [s r] (BeamLisp.Env/add_refer here (require-name s) t)))))
    nil))

(defn all-ns
  "Every namespace that exists in this image, as sorted symbols."
  []
  (map symbol (sort (BeamLisp.Env/namespaces))))

(defn find-ns
  "The namespace named `sym` as a symbol, or nil when none exists."
  [sym]
  (let [n (require-name sym)]
    (when (some (fn [x] (= x n)) (BeamLisp.Env/namespaces)) (symbol n))))

(defn ns-publics
  "The public vars of namespace `sym`: a map of each name to its qualified
   symbol, `{join clojure.string/join …}`."
  [sym]
  (let [n (require-name sym)]
    (into {} (map (fn [v] [(symbol v) (symbol n v)]) (BeamLisp.Env/public_names n)))))

(defn ns-aliases
  "The aliases recorded in namespace `sym` (default: the current one): a map
   of alias symbol to namespace symbol."
  ([] (ns-aliases (BeamLisp.Env/current_ns)))
  ([sym]
   (let [n (require-name sym)
         rows (BeamLisp.Env/match (ec.core.collections.tuple/from-list
                                   (list (ec.core.collections.tuple/from-list (list :alias n :$1)) :_)))]
     (into {} (map (fn [row]
                     (let [a (first row)]
                       [(symbol a) (symbol (BeamLisp.Env/alias_target n a))]))
                   rows)))))

;; Upgrade hot collection/metadata functions to first-class kernel primitives
;; (`Value::Prim`) when linked in the host kernel, while recording every pure
;; Enchant reference implementation in an ephemeral fallback registry (shaken
;; to empty in production `.ecimg` snapshots; used by differential oracles and
;; cross-target synthesizers).
(when-let [p (try (ec.kernel/prim :meta) (catch _ nil))] (def meta p))
(when-let [p (try (ec.kernel/prim :with-meta) (catch _ nil))] (def with-meta p))

(def __ec_prim_fallbacks (with-meta (atom {}) {:ec.image/ephemeral true}))

(defn prim-fallbacks
  "Return the ephemeral map of canonical primitive name -> pure-Enchant fallback closure,
   or look up a single fallback by name string/keyword."
  ([] @__ec_prim_fallbacks)
  ([k] (get @__ec_prim_fallbacks (if (keyword? k) (ec.str/slice (str k) 1) (str k)))))

(defn register-prim-fallback!
  "Record `pure-fn` as the pure-Enchant reference fallback for primitive `prim-name`,
   returning the native `Value::Prim` if linked in the host kernel or `pure-fn` otherwise."
  [prim-name pure-fn]
  (let [k (if (keyword? prim-name) (ec.str/slice (str prim-name) 1) (str prim-name))]
    (swap! __ec_prim_fallbacks assoc k pure-fn)
    (or (try (ec.kernel/prim k) (catch _ nil)) pure-fn)))

(def mapv (register-prim-fallback! :mapv mapv))
(def filterv (register-prim-fallback! :filterv filterv))
(def keep (register-prim-fallback! :keep keep))
(def some (register-prim-fallback! :some some))
(def every? (register-prim-fallback! :every? every?))
(def group-by (register-prim-fallback! :group-by group-by))
(def reduce (register-prim-fallback! :reduce reduce))
(def reverse (register-prim-fallback! :reverse reverse))

;; Universal protocol-driven I/O (`slurp` / `spit`).
;; Only the open protocols and thin lazy delegations live in `core.ec`;
;; URI parsing, charset codecs, and HTTP redirects lazy-load from `ec.io.slurp`.
(defprotocol Slurpable
  :extend-via-metadata true
  (slurp-from [source opts] "Read all content from `source` as a string."))

(defprotocol Spittable
  :extend-via-metadata true
  (spit-to [sink content opts] "Write `content` to `sink`, returning nil."))

(defn slurp
  "Opens a reader on `f` and reads all its contents, returning a string.
   Delegates lazily to `ec.io.slurp/slurp`."
  [f & opts]
  (apply ec.io.slurp/slurp f opts))

(defn spit
  "Opposite of `slurp`. Writes `content` to `f`, returning `nil`.
   Delegates lazily to `ec.io.slurp/spit`."
  [f content & opts]
  (apply ec.io.slurp/spit f content opts))
(def into (register-prim-fallback! :into into))
(def vec (register-prim-fallback! :vec vec))
(def second (register-prim-fallback! :second second))
