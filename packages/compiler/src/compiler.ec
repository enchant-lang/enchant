; compiler.bl — the bl-ANF compiler, written in beam-lisp.
;
; A compiler turns a program you wrote into something the machine can run.
; This one's target is bl-ANF: the one IR of the self-hosted toolchain. The
; pipeline is reader.bl (text -> forms) -> this file (forms -> bl-ANF nodes)
; -> lower.bl (bl-ANF -> Core Erlang -> BEAM). `eval_form` lowers and runs
; each form as run/0 of a throwaway module; AOT lowers whole namespaces into
; real modules. There is no Elixir-quoted layer on this path.
(ns compiler
  (:require [reader-node :as rn] [anf :as a] [lower :as lower] [diag :as diag]
            [server-clause :as server-clause]))

;; These private bindings operate on finite compiler data, not user sequences.
;; Their host implementation refuses deferred inputs without realizing them.
(defn- map
  ([f xs] (BeamLisp.CompilerData/eager_map f xs))
  ([f xs ys] (BeamLisp.CompilerData/eager_map f xs ys)))
(defn- mapcat [f xs] (BeamLisp.CompilerData/eager_mapcat f xs))
(defn- filter [f xs] (BeamLisp.CompilerData/eager_filter f xs))
(defn- concat [& xs] (BeamLisp.CompilerData/eager_concat xs))
(defn- distinct [xs] (BeamLisp.CompilerData/eager_distinct xs))

; ──────────────────────────────────────────────────────────────────────
; The compile environment
;
; A tiny map threaded through every compile step. `:ns` is the namespace whose
; variables an unqualified name resolves against; `:locals` is the set of names
; bound right here (function parameters, let bindings) which resolve to
; themselves rather than to a namespace variable.
; ─────────────────────────────────────────────────────────────────────────────

(defn new-env
  "Make a fresh compile environment for namespace `ns`.

   `:locals` starts empty: at the top level nothing is bound locally, so every
   name is a namespace variable until a `let` or a function parameter adds to
   it. `:recur` is nil until a `loop` (or, later, a function) sets a target for
   `recur` to jump back to. `:tail` says whether the form being compiled is in
   tail position — the last thing its enclosing body does — which is where
   `recur` is allowed."
  [ns]
  (let [grant (BeamLisp.Env/lookup (ec.core.collections.tuple/from-list (list :js-interop ns)))]
    {:ns ns :locals {} :recur nil :tail true :target :beam
     :js-interop (and (ec.core.types/tuple? grant) (= true (ec.core.collections.tuple/element-at-1 2 grant)))}))

(defn- position-key? [k]
  (case k :line true :col true :file true :offset true :end-line true :end-col true :end-offset true false))

(defn- positions-only?
  "Whether every key of map `m` is a reader location key."
  [m]
  (loop [it (maps/next (maps/iterator m))]
    (cond (ec.core.compare/= :none it) true
          (position-key? (ec.core.collections.tuple/element-at-1 1 it)) (recur (maps/next (ec.core.collections.tuple/element-at-1 3 it)))
          :else false)))

(defn- author-meta
  "Reader locations describe code, never the value that code evaluates to.
   These are the location keys from diag/position-keys, repeated here because
   the compiler must parse diag's own source before its vars can be interned.
   A map of locations only, what the reader attaches to most forms, has no
   author keys at all and is answered without rebuilding it."
  [m]
  (if (ec.core.types/map? m)
    (if (positions-only? m) {} (maps/without (list :line :col :file :offset :end-line :end-col :end-offset) m))
    {}))

(defn- with-ann
  "Stamp an ANF node's :ann with the source position the reader recorded on
   its form (:meta map with :line/:file). Lowering turns it into a cerl line
   annotation, so a runtime error's stack frame names the .bl file and line.
   Nodes built from thin air (macro output) carry no position — the honest
   answer to 'where did this come from' is nowhere."
  ([node m] (with-ann node m nil))
  ([node m env-file]
  (if (and (ec.core.types/map? m)
           (ec.core.types/integer? (maps/get :line m 0))
           (pos? (maps/get :line m 0)))
    ; Carry the FULL source span the reader recorded: :line and :file feed the
    ; cerl line annotation (runtime stack frames); :col is the column the reader
    ; captured. Lowering reads only :line/:file, so :col rides along untouched —
    ; available to engines (hover/evidence) and to any error reporter that wants
    ; a caret, without a second surface pass. A node with no column (macro
    ; output) simply omits the key.
    (let [col (maps/get :col m nil)
          end-line (maps/get :end-line m nil)
          end-col (maps/get :end-col m nil)
          ; :file from the reader meta, falling back to the env's file when the
          ; meta lacks it (in-memory read_string has no file; a real load does).
          file (or (maps/get :file m nil) env-file)
          base {:line (maps/get :line m) :file file}
          with-col (if (ec.core.types/integer? col) (assoc base :col col) base)
          with-span (if (and (ec.core.types/integer? end-line) (ec.core.types/integer? end-col))
                      (assoc with-col :end-line end-line :end-col end-col)
                      with-col)]
      ; MERGE onto any :ann the node already carries: a node built by a
      ; lower pass may already hold proof annotations (e.g. a loop scaffold's
      ; :decreasing trusted measure). Position augments those, never erases them.
      (assoc node :ann (maps/merge (or (:ann node) {}) with-span)))
    node)))

(defn- pos-env
  "Thread a form's source position into the compile environment.

   The reader wraps a form in a `:meta` node whose map carries `:line`/`:file`
   — where in the user's source this form was written. Copying those onto the
   env means every compile step below has them in hand, so when something is
   wrong the error can name the user's file and line instead of the compiler's
   own frames. Only sane values are copied (a positive integer line, a string
   file); a form with no position leaves the env untouched, and compiles
   exactly as before."
  [env m]
  (if (ec.core.types/map? m)
    ; A macro can attach a metadata map that carries only SOME position keys
    ; (e.g. `(with-meta form {:line 1})` — a line, no file), so read each key
    ; with a nil default rather than the 2-arg `maps/get`, which raises on a
    ; missing key. An absent or non-sane value simply leaves the env untouched.
    (let [line (maps/get :line m nil)
          file (maps/get :file m nil)
          e1 (if (and (ec.core.types/integer? line) (pos? line)) (assoc env :line line) env)]
      (if (ec.core.types/binary? file) (assoc e1 :file file) e1))
    env))

(defn- compile-error
  "Stop compiling and report a typed, source-located error.

   Raises a `BeamLisp.CompileError` — the same rich error the original compiler
   raised — carrying the message plus the `:file` and `:line` threaded onto the
   env by `pos-env`, and optionally the offending form. The message is prefixed
   with `file:line` when known, so the reader of the error sees WHERE in their
   own source the problem is, not a stack of compiler internals. Use this for
   every compile-time rejection instead of a bare `throw`: a `throw` becomes a
   generic runtime error with no position and no type, which is exactly the
   information a good error message must not lose.

   `env` is the current compile environment; `message` is the human sentence;
   `form` (optional) is the reader node the error is about."
  ([env message] (compile-error env message nil))
  ([env message form]
   (ec.core.conditions/error
     (BeamLisp.CompileError/exception
       (apply list
         (concat
           (list (ec.core.collections.tuple/from-list (list :message message)))
           (if (some? (:file env)) (list (ec.core.collections.tuple/from-list (list :file (:file env)))) (list))
           (if (some? (:line env)) (list (ec.core.collections.tuple/from-list (list :line (:line env)))) (list))
           (if (some? form) (list (ec.core.collections.tuple/from-list (list :form form))) (list))))))))

(defn- checked-context-env [env]
  ;; Presence selects contextual compilation, even when malformed data is
  ;; falsey. No public entry may turn an invalid table into ambient lookup.
  (when (maps/is_key :contextual-bindings env)
    (let [references (:contextual-bindings env)]
      (when-not (and (ec.core.types/map? references) (not (maps/is_key :__struct__ references)))
        (compile-error env "Invalid contextual reference table"))))
  ;; This setting is internal to one compile. Browser, managed, and
  ;; contextual entry points select their bindings independently.
  (if (and (ec.core.compare/= :beam (maps/get :target env :beam))
           (not (:managed-source env))
           (not (maps/is_key :contextual-bindings env))
           (ec.core.functions/exported? :Elixir.BeamLisp.Env :sealed? 0)
           (BeamLisp.Env/sealed?))
    (maps/put :sealed-linking? true env)
    (maps/remove :sealed-linking? env)))

(defn- compile-warning!
  "Report a survivable fact about the code being compiled: one line on stderr,
   prefixed with the user's file and line when the env knows them. The
   compilation continues. `:bl-compile-warnings` in the process dictionary is
   an io device that takes the warning instead of stderr (tests read it there)."
  [env message]
  (let [where (cond
                (and (some? (:file env)) (some? (:line env))) (str (:file env) ":" (:line env) ": ")
                (some? (:line env)) (str (:line env) ": ")
                :else "")
        device (let [d (ec.system.process/pdict-get :bl-compile-warnings)]
                 (if (= d :undefined) :standard_error d))]
    (io/put_chars device (str "warning: " where message "\n"))))

(defn- warn-otp-json!
  "A bare `json/encode` / `json/decode` is OTP's `:json` module. It cannot
   encode beam-lisp vectors, sets or keywords (vectors are tuples to it), so
   data that reads fine fails at run time with `unsupported_type` or `not a
   binary`. `bl.json` handles every beam-lisp value; point at it once per call
   site. A namespace that aliases `json` (`[bl.json :as json]`) never gets here."
  [env module fun argc]
  (when (and (= module :json) (contains? #{:encode :decode} fun) (= 1 argc)
             (not= "bl.json" (:ns env)))
    (compile-warning! env
      (str "json/" (ec.data.codec/atom-to-string fun) " is OTP's :json, which cannot encode beam-lisp "
           "vectors, sets or keywords. Use bl.json: (:require [bl.json :as json]), or call "
           "(erlang/apply :json :" (ec.data.codec/atom-to-string fun) " ...) to keep OTP's on purpose."))))

(defn- local?
  "Say whether `name` is bound locally in this environment (a parameter or a
   let binding), as opposed to being a namespace variable."
  [env name]
  (contains? (:locals env) name))

(defn- local-var
  "The Elixir variable a local `name` was bound to in this environment."
  [env name]
  (get (:locals env) name))

(defn- put-local
  "Add a local binding `name` -> Elixir variable `var` to the environment,
   returning the updated environment."
  [env name var]
  (assoc env :locals (assoc (:locals env) name var)))

(defn- notail
  "A copy of the environment with tail position turned OFF.

   Arguments to a call, the test of an `if`, and the non-last forms of a body
   are not in tail position, so `recur` is not allowed there. Threading this
   env into those places is what makes `recur must be in tail position` fire
   exactly where it should."
  [env]
  (assoc env :tail false))


; ── bl-ANF emission helpers (PLAN-086 E2) ────────────────────────────────────
;
; compile-node and the compile-* family emit bl-ANF nodes (packages/compiler/lib/anf.ec),
; not Elixir-quoted trees. The host modules the runtime calls live at fixed
; atoms; anf-list builds a LIST VALUE node (a cons chain) from a list of nodes.

; Immutable compiler-owned datum; public compatibility Var below remains mutable.
(defn- kernel-mod-erlang-literal [] (quote :erlang))

(def ^:private mod-erlang (kernel-mod-erlang-literal))
; Immutable compiler-owned datum; public compatibility Var below remains mutable.
(defn- kernel-mod-num-literal [] (quote :"Elixir.BeamLisp.Num"))

(def ^:private mod-num (kernel-mod-num-literal))

; Immutable compiler-owned datum; public compatibility Var below remains mutable.
(defn- kernel-num-bifs-literal [] (quote {:add :+ :sub :- :mul :* :div :/
   :lt :< :gt :> :le :"=<" :ge :>= :num_eq :==}))

(def ^:private num-bifs
  "BeamLisp.Num 2-arity names and the Erlang BIF each is on int/float — the
   inline fast path `linked-call` emits ahead of the tower call."
  (kernel-num-bifs-literal))
; Immutable compiler-owned datum; public compatibility Var below remains mutable.
(defn- kernel-mod-body-lower-literal [] (quote :"Elixir.BeamLisp.Ns.Body.Lower"))

(def ^:private mod-body-lower (kernel-mod-body-lower-literal))
; Immutable compiler-owned datum; public compatibility Var below remains mutable.
(defn- kernel-mod-rt-literal [] (quote :"Elixir.BeamLisp.Ns.Rt"))

(def ^:private mod-rt (kernel-mod-rt-literal))
; Immutable compiler-owned datum; public compatibility Var below remains mutable.
(defn- kernel-mod-env-literal [] (quote :"Elixir.BeamLisp.Env"))

(def ^:private mod-env (kernel-mod-env-literal))
; Fixed native entry; mutable Source Vars cannot redirect actor admission.
(defn- kernel-mod-execution-literal [] (quote :"Elixir.BeamLisp.Execution"))
; Immutable compiler-owned datum; public compatibility Var below remains mutable.
(defn- kernel-mod-vector-literal [] (quote :"Elixir.BeamLisp.Vector"))

(def ^:private mod-vector (kernel-mod-vector-literal))
; Immutable compiler-owned datum; public compatibility Var below remains mutable.
(defn- kernel-mod-set-literal [] (quote :"Elixir.BeamLisp.Set"))

(def ^:private mod-set (kernel-mod-set-literal))
; Immutable compiler-owned datum; public compatibility Var below remains mutable.
(defn- kernel-mod-record-literal [] (quote :"Elixir.BeamLisp.Record"))

(def ^:private mod-record (kernel-mod-record-literal))
; Immutable compiler-owned datum; public compatibility Var below remains mutable.
(defn- kernel-mod-exinfo-literal [] (quote :"Elixir.BeamLisp.ExInfo"))

(def ^:private mod-exinfo (kernel-mod-exinfo-literal))
; Immutable compiler-owned datum; public compatibility Var below remains mutable.
(defn- kernel-mod-exception-literal [] (quote :"Elixir.Exception"))

(def ^:private mod-exception (kernel-mod-exception-literal))
; Immutable compiler-owned datum; public compatibility Var below remains mutable.
(defn- kernel-mod-formmeta-literal [] (quote :"Elixir.BeamLisp.FormMeta"))

(def ^:private mod-formmeta (kernel-mod-formmeta-literal))
; Immutable compiler-owned datum; public compatibility Var below remains mutable.
(defn- kernel-mod-link-literal [] (quote :"Elixir.BeamLisp.Link"))

(def ^:private mod-link (kernel-mod-link-literal))
; Immutable compiler-owned datum; public compatibility Var below remains mutable.
(defn- kernel-mod-loader-literal [] (quote :"Elixir.BeamLisp.Loader"))

(def ^:private mod-loader (kernel-mod-loader-literal))
; Immutable compiler-owned datum; public compatibility Var below remains mutable.
(defn- kernel-mod-multi-literal [] (quote :"Elixir.BeamLisp.Multi"))

(def ^:private mod-multi (kernel-mod-multi-literal))
; Immutable compiler-owned datum; public compatibility Var below remains mutable.
(defn- kernel-mod-server-literal [] (quote :"Elixir.BeamLisp.Server"))

(def ^:private mod-server (kernel-mod-server-literal))
; Immutable compiler-owned datum; public compatibility Var below remains mutable.
(defn- kernel-mod-module-literal [] (quote :"Elixir.Module"))

(def ^:private mod-module (kernel-mod-module-literal))
; Immutable compiler-owned datum; public compatibility Var below remains mutable.
(defn- kernel-mod-code-literal [] (quote :"Elixir.Code"))

(def ^:private mod-code (kernel-mod-code-literal))

(defn- anf-list
  "A bl-ANF node that evaluates to the LIST of the given nodes' values."
  [nodes]
  (reduce (fn [acc n] (a/cons-cell n acc)) (a/empty-list-node) (reverse nodes)))

(defn- anf-invoke
  "The general beam-lisp call: BeamLisp.Ns.Rt.invoke(f, [args]) — handles plain
   fns, keywords, remote references, and the $blfn dispatch tuple."
  [f-node arg-nodes]
  (a/invoke f-node (anf-list arg-nodes)))

; ── fresh names ──────────────────────────────────────────────────────────────
;
; Every `let` binding, loop parameter and auto-gensym (`x#`) needs a name no
; other binding in the same emitted module can collide with. Those names are
; drawn from ONE counter, `fresh-seq`, which lives in the process dictionary
; of the compiling process and is RESET at the start of each compilation unit
; (`BeamLisp.AOT.compile_source/2` calls `reset-fresh!`).
;
; Why a per-unit counter and not `erlang/unique_integer`: unique_integer is
; VM-global, so the names — and therefore the beam bytes — depend on how much
; other compilation ran before this file. Two builds of the same source gave
; two different beams; a parallel build gave a third. A beam that is a pure
; function of its source is what makes the AOT cache, the byte-parity oracle
; and "did this edit change the output?" all mean something. A per-unit
; counter, reset per source, makes the emitted module deterministic.
;
; Why the process dictionary and not an atom: compilation is one process per
; unit, the counter is only ever read and bumped by that process, and a pdict
; read is ~free on the hot path where a var-per-binding is minted.

; Immutable compiler-owned datum; public compatibility Var below remains mutable.
(defn- kernel-fresh-key-literal [] (quote :"bl_fresh_seq"))

(def ^:private fresh-key (kernel-fresh-key-literal))

(defn reset-fresh!
  "Start this process's fresh-name counter over. Call once per compilation
   unit; the emitted names are then a function of the unit's source alone."
  []
  (ec.system.process/pdict-put (kernel-fresh-key-literal) 0)
  nil)

(defn- next-fresh!
  "The next number from this process's fresh-name counter (1, 2, 3 …)."
  []
  (let [cur (ec.system.process/pdict-get (kernel-fresh-key-literal))
        n (ec.core.numbers/+ (if (ec.core.compare/= cur :undefined) 0 cur) 1)]
    (ec.system.process/pdict-put (kernel-fresh-key-literal) n)
    n))

(defn- fresh-var
  "Invent a brand-new name for a local binding named `base`.

   Every `let` binding and loop parameter needs its own unique name, so nested
   bindings of the same source name do not collide. The name is a STRING
   (base plus the next number from `fresh-seq`) — bl-ANF :var/:let nodes carry
   string names, atomised at lowering. The differential oracle compares local
   variables by role, not by name."
  [base]
  (str base "_" (next-fresh!)))

(defn- compile-each
  "Compile a sequence of forms and return the results as a PLAIN list of
   bl-ANF nodes."
  [forms env]
  (map (fn [f] (compile-node f env)) forms))

(defn- compile-each-notail
  "Compile a sequence of forms with tail position turned off, as a plain list.
   Used for call and recur arguments, which are never in tail position."
  [forms env]
  (compile-each forms (notail env)))

; ─────────────────────────────────────────────────────────────────────────────
; Small helpers over reader forms and text
; ─────────────────────────────────────────────────────────────────────────────

(defn- has-slash?
  "Say whether a name is qualified: alias/var or Module/function.

   A name that IS `/` (the division operator) or merely starts with `/` is NOT
   qualified: the `/` there is the name itself, not a separator. Only a `/`
   with something before it splits a name into a module/alias and a member."
  [name]
  (and (String/contains? name "/") (not (String/starts_with? name "/"))))

(defn- uppercase-first?
  "Say whether the first character of `s` is an uppercase letter A\u2013Z, which is
   how a qualified name's prefix signals an Elixir module (`String/upcase`)
   rather than an Erlang one (`lists/reverse`)."
  [s]
  (let [c (first (ec.data.bytes/to-list s))]
    (and (>= c 65) (<= c 90))))

(defn- split-slash
  "Split a qualified name `a/b` into the pair [prefix suffix] at the first `/`.
   Preserve the UTF-8 spelling of the alias and member around the ASCII delimiter."
  [name]
  (let [parts (binary/split name "/")]
    [(ec.core.collections.seq/first parts) (ec.core.collections.seq/first (ec.core.collections.seq/rest parts))]))

(defn- split-dots
  "Split a dotted name like A.B.C into its parts at each `.` (here: A, B, C).
   Used to turn a catch's `Module.Name` into the atom segments an Elixir
   `:__aliases__` node carries."
  [name]
  (loop [s name acc (list)]
    (let [i (index-of s ".")]
      ; index-of yields nil (not -1) when there is no more `.`: that is the last
      ; segment, so emit it and stop.
      (if (nil? i)
        (reverse (cons s acc))
        (recur (subs s (inc i)) (cons (subs s 0 i) acc))))))

(defn- module-atom
  "Turn a qualified name's module prefix into the atom the BEAM uses for it.

   An Elixir module written `String` is really the atom `:\"Elixir.String\"`
   on the BEAM — the compiler prepends `Elixir.` to any prefix that starts
   with an uppercase letter. A lowercase prefix (`lists`, `erlang`) is an
   Erlang module and becomes the bare atom `:lists`."
  [prefix]
  (if (and (uppercase-first? prefix)
           (not (and (>= (ec.str/byte-size prefix) 7)
                     (= "Elixir." (ec.str/binary-part prefix 0 7)))))
    (ec.data.codec/string-to-atom (str "Elixir." prefix))
    (ec.data.codec/string-to-atom prefix)))

(defn- module-label
  "Render a host-module atom the way `inspect` does, for the caps error.
   An Elixir module atom `Elixir.File` prints as `File` (the `Elixir.` prefix
   stripped); an Erlang module atom `os` prints as `:os` (a leading colon).
   This avoids depending on `Kernel/inspect` inside the tier-0 compiler ns."
  [module]
  (let [s (ec.data.codec/atom-to-string module)]
    (if (and (> (ec.str/byte-size s) 7)
             (= "Elixir." (ec.str/binary-part s 0 7)))
      (ec.str/binary-part s 7 (- (ec.str/byte-size s) 7))
      (str ":" s))))

(defn- gate-remote!
  "The capability gate at COMPILE time: a qualified name resolving to a HOST
   module (Elixir `Foo/bar`, Erlang `:erlang/atom_to_binary`) is a remote call
   into the host — allowed only when the current env's caps grant that module.

   Rejecting HERE means denied code never becomes bytecode at all: the
   strongest form of the gate, zero runtime cost for static calls. Returns the
   `[:remote module fun]` target when allowed, else raises a compile error
   naming the module. Mirrors the genesis `gate_remote!`; the op is looked up
   so an op-scoped grant (e.g. `{File :read}`) is honoured."
  [env module fun]
  (if (BeamLisp.Env/caps_allowed? module (BeamLisp.Env/op_of module fun))
    (list :remote module fun)
    (compile-error env
      (str "module " (module-label module) " is not granted in this environment "
           "(this code runs under a capability-restricted environment)"))))

(defn- java-method-name
  "`.name` → `\"name\"` for a Java-method-shaped head: a leading `.`, not the
   `.-` field form, not the lone `.`, and a letter after the dot."
  [s]
  (if (and (> (count s) 1) (= 46 (first (ec.data.bytes/to-list s))) (not= 45 (second (ec.data.bytes/to-list s))))
    (subs s 1)
    nil))

(defn- java-ctor-class
  "`Class.` (trailing dot) → the qualified class when it is imported or a
   manifest class; nil otherwise."
  [env s]
  (let [n (count s)]
    (if (and (> n 1) (= 46 (lists/last (ec.data.bytes/to-list s))) (uppercase-first? s))
      (java-class-of env (subs s 0 (dec n)))
      nil)))

(defn- java-value-class
  "A bare symbol that is an imported class, or a `java.`-spelled one, used as
   a value; nil for anything else (a local shadows it — checked before)."
  [env name]
  (if (and (uppercase-first? name) (not (has-slash? name)))
    (java-class-of env name)
    nil))

(defn- dotted-var-ref
  "A fully-qualified DOTTED reference to a var in another namespace, JVM-class
   style: `datalog.parser.type.Function` → `[ns \"Function\"]` when `Function` is
   uppercase-first (a record/type name by convention), the prefix
   `datalog.parser.type` names a loaded namespace, and that namespace binds
   `Function`. This is how an unmodified Clojure source refers to a defrecord
   type by its class name (`(= (type x) datalog.parser.type.Function)`); datom
   spells the same value `datalog.parser.type/Function`, so the two are one var.

   Returns `[ns var]` or nil. Only fires for a dotted, slash-free, uppercase-tail
   symbol whose prefix is already a loaded namespace with that var — so an
   ordinary lowercase dotted name, or a class the java manifest owns, is
   untouched."
  [env name]
  (if (or (has-slash? name) (not (String/contains? name ".")))
    nil
    (let [parts (split-dots name)
          tail (lists/last parts)
          prefix (join "." (butlast parts))]
      (if (not (uppercase-first? tail))
        nil
        (do (try (BeamLisp.Loader/ensure_loaded prefix) (catch e nil))
            (if (BeamLisp.Env/bound? prefix tail) [prefix tail] nil))))))

(defn- java-class-of
  "The fully-qualified Java class a prefix names in `env`, or nil: an
   `:import`ed short name (`BigDecimal` → `java.math.BigDecimal`) or a
   spelled-out qualified class that the manifest knows (`java.math.BigDecimal`)."
  [env prefix]
  (or (let [t (BeamLisp.Env/import_target (:ns env) prefix)] (if (ec.core.types/binary? t) t nil))
      ; java.lang is imported everywhere in Clojure without a clause. The
      ; names are a FIXED set here (not a manifest question) so the boot
      ; compiler's own build — where the lib tier is not loadable yet — never
      ; asks; an unlisted java.lang class simply is not Java to us.
      (if (contains? (kernel-java-lang-classes-literal) prefix) (str "java.lang." prefix) nil)
      ; only a `java.`/`javax.`/`clojure.lang.` spelling asks the manifest —
      ; an Elixir module (`BeamLisp.Env`) must never load the lib tier from
      ; inside the boot compiler's own compilation.
      (and (java-spelled? prefix)
           (java-manifest "known-class?" (list prefix))
           prefix)))

; Immutable compiler-owned datum; public compatibility Var below remains mutable.
(defn- kernel-java-lang-classes-literal [] (quote #{"Long" "Double" "Boolean" "Character" "Math"
    "Throwable" "Exception" "RuntimeException" "NumberFormatException"
    "ArithmeticException" "IllegalArgumentException" "IllegalStateException"}))

(def ^:private java-lang-classes
  ; `String`, `Integer`, `Float` and `System` are ELIXIR modules this language
  ; calls into (`String/split` in core.bl); those stay host modules and their
  ; Java spellings reach the manifest only through an explicit `:import`.
  (kernel-java-lang-classes-literal))

(defn- java-spelled?
  [s]
  (or (String/starts_with? s "java.") (String/starts_with? s "javax.") (String/starts_with? s "clojure.lang.")))

(defn- java-manifest
  "Ask the interop manifest (`packages/dev/lib/java/manifest.ec`) a question by name.
   Artifact construction interprets its selected declarations as compiler
   data. Ordinary runtime compilation loads the manifest on first use."
  [fname args]
  (if (= :inactive (BeamLisp.AOT/sdk_constructor_binding_reference "java.manifest" fname))
    (do (BeamLisp.Loader/ensure_loaded "java.manifest")
        (BeamLisp.Ns.Rt/invoke (BeamLisp.Env/fetch! "java.manifest" fname) args))
    (BeamLisp.AOT/constructor_call! {} {} "java.manifest" fname args)))

(defn- manifest-answer->node
  "A manifest answer — `[:fn ns name]` or `[:lit v]` — as the ANF node that
   yields it: a global var reference, or the constant folded in."
  [answer]
  (let [kind (nth answer 0)]
    (if (= kind :lit)
      (a/lit (nth answer 1))
      (a/global-exact (nth answer 1) (nth answer 2)))))

(defn contextual-native-name?
  "Closed contextual-profile escape grammar. Source expansion and native
   target selection share it; ambient aliases/imports never extend this set."
  [name]
  (and (ec.core.types/binary? name)
       (or (starts-with? name "erlang/")
           ;; Fully qualified physical names carry no ambient alias lookup.
           ;; Recognition grants no execution authority: the Source dispatcher
           ;; still checks the exact SDK public MFA and current executable bytes.
           (and (starts-with? name "Elixir.") (String/contains? name "/")))))

(defn- slash-target
  "Decide what a qualified name `prefix/member` refers to.

   Returns [:var ns member] for a reference to a variable in another
   namespace, or [:remote module member] for a call into a host module. The
   order matters and matches how a name resolves: an ALIAS wins, then an
   UPPERCASE prefix is an Elixir module, then an existing NAMESPACE is a var
   (so `core/not` is the var `not` in ns `core`, not a call to a `core`
   module), and finally a lowercase unknown prefix is an Erlang module."
  [env name]
  (let [[written-prefix member] (split-slash name)
        canonical-core? (= "clojure.core" written-prefix)
        prefix (if canonical-core? "core" written-prefix)
        alias (when-not (or canonical-core? (:contextual-bindings env))
                (BeamLisp.Env/alias_target (:ns env) prefix))]
    (cond
      (:contextual-bindings env)
        (if (contextual-native-name? name)
          (gate-remote! env (if (= "erlang" prefix) :erlang (ec.data.codec/string-to-atom prefix))
                            (ec.data.codec/string-to-atom member))
          (compile-error env "Unlinked qualifier in contextual compilation"))
      ; an alias or an existing beam-lisp namespace resolves to a VAR — not a
      ; host escape — so it is never capability-gated.
      (some? alias) (list :var alias member)
      ; an IMPORTED Java class (`BigDecimal/ZERO`, `RoundingMode/HALF_EVEN`)
      ; resolves through the interop manifest — to a beam-lisp var or a
      ; constant — and never to a host module. A class the manifest does not
      ; know, or a static it does not list, is refused HERE with the list.
      (ec.core.types/binary? (java-class-of env prefix))
        (let [class (java-class-of env prefix)
              answer (java-manifest "static-target" (list class member))]
          (if (nil? answer)
            (compile-error env (java-manifest "explain-static" (list class member)))
            (list :java answer)))
      ; an UPPERCASE prefix is an Elixir host module; a lowercase unknown prefix
      ; is an Erlang host module. Both are remote calls into the host, so they
      ; pass through the compile-time capability gate before resolving.
      (uppercase-first? prefix)
        (gate-remote! env (module-atom prefix)
                          (ec.data.codec/string-to-atom member))
      (BeamLisp.Env/ns_exists? prefix) (list :var prefix member)
      ; A resolvable lowercase prefix is a BL namespace even before its first
      ; use. Record the same deferred dependency an aliased require would,
      ; including its original resolver dirs, without evaluating its initializer.
      ; Privacy/macro metadata still decides compilation, and exact fetch or
      ; ensure_ready initializes it at runtime. Before the runtime is seeded,
      ; declare_require preserves the ordinary eager boot ladder semantics.
      (BeamLisp.Loader/resolvable? prefix)
        (do (BeamLisp.Loader/declare_require prefix prefix (list))
            (list :var prefix member))
      :else (gate-remote! env (ec.data.codec/string-to-atom prefix)
                              (ec.data.codec/string-to-atom member)))))

; ─────────────────────────────────────────────────────────────────────────────
; Compiling a symbol
; ─────────────────────────────────────────────────────────────────────────────

;; This guard runs while the previous compiler is publishing this namespace
;; one declaration at a time. Its new data helper must already be available.
(defn- metadata-visibility [metadata]
  (if (= true (:private metadata)) :private :public))

(defn- private-var?
  "Say whether the var `name` in namespace `ns` was defined private (`defn-`,
   `^:private`). A private var records `{:private true}` in its metadata; a
   public one has no such flag. Mirrors the genesis `private_var?`."
  [ns name]
  (let [m (BeamLisp.Env/meta ns name)]
    (or (and (ec.core.functions/exported? :Elixir.BeamLisp.AOT :sdk_declaration_kind 2)
             (contains? #{:private :unavailable} (BeamLisp.AOT/sdk_declaration_kind ns name)))
        (and (ec.core.types/tuple? m)
             (= :ok (ec.core.collections.tuple/element-at-1 1 m))
             (= :private (metadata-visibility (ec.core.collections.tuple/element-at-1 2 m)))))))

(defn- reject-private!
  "Stop compiling with a clear error when `target-ns/var` is a PRIVATE var
   reached from a DIFFERENT namespace.

   Clojure enforces `defn-`/`^:private` at compile time in the RESOLVING
   namespace: `var: ns/name is not public`. Same-namespace qualified access
   stays legal (a namespace may name its own private vars). This is the single
   choke point both the value-fetch path (`compile-symbol`) and the
   direct-call shortcut (`compile-call`) route through, so a private linked fn
   cannot slip past via the remote-call fast path either — matching genesis
   `private_fetch_quoted` + `reject_private_link`."
  [env target-ns var]
  (when (and (not= target-ns (:ns env))
           (private-var? target-ns var)) (compile-error env (str "var " target-ns "/" var " is not public"))))

(defn- reject-private-static!
  "Refuse private cross-namespace access without initializing a provider.
   Actual checked expanded SDK declarations answer generated binding privacy;
   ordinary source metadata remains the fallback. Unknown bindings preserve
   the strict provider load/initializer guard. A function body table alone is
   never evidence that a generated name is public."
  [env target sym]
  (when-not (= target (:ns env))
    (let [constructor (when (ec.core.functions/exported? :Elixir.BeamLisp.AOT :sdk_constructor_declaration_kind 2)
                        (BeamLisp.AOT/sdk_constructor_declaration_kind target sym))
          checked (or constructor
                    (when (ec.core.functions/exported? :Elixir.BeamLisp.AOT :sdk_declaration_kind 2)
                      (BeamLisp.AOT/sdk_declaration_kind target sym)))]
      (cond
        (= :unavailable checked) (compile-error env (str "SDK declaration metadata is unavailable for " target "/" sym))
        (= :private checked) (compile-error env (str "var " target "/" sym " is not public"))
        (and constructor (contains? #{:public :value :macro} checked)) :ok
        (or (BeamLisp.Env/loaded_ns? target)
            (not= :error (BeamLisp.Env/lookup (tuple target sym))))
          (reject-private! env target sym)
        (contains? #{:public :value :macro} checked) :ok
        :else
        (let [kind (BeamLisp.Loader/source_decl target sym)]
          (cond
            (= :private kind) (compile-error env (str "var " target "/" sym " is not public"))
            (contains? #{:public :value :macro} kind) :ok
            :else (do (BeamLisp.Loader/load_provider target)
                      (reject-private! env target sym))))))))

(defn- require-js! [env]
  (when-not (= :js (:target env))
    (compile-error env "native JavaScript interop requires the JavaScript target"))
  (when-not (:js-interop env)
    (compile-error env (str "native JavaScript interop requires (ns ^:js " (:ns env) ")"))))

(defn- js-node [kind args env]
  (require-js! env)
  {:op :js :kind kind :args args :ann {}})

(defn- js-path [name env]
  (let [path (subs name 3)]
    (when-not (every? (fn [part]
                         (let [chars (ec.data.bytes/to-list part)
                               start? (fn [c] (or (= c 36) (= c 95) (and (>= c 65) (<= c 90)) (and (>= c 97) (<= c 122))))]
                           (and (seq chars) (start? (first chars))
                                (every? (fn [c] (or (start? c) (and (>= c 48) (<= c 57)))) (rest chars)))))
                       (split path "."))
      (compile-error env (str "invalid JavaScript global path: " name)))
    path))

(defn- compile-symbol
  "Turn a symbol into the tree that produces its VALUE.

   Three cases, in order:
     * a local (parameter or let binding) compiles to itself \u2014 handled by the
       caller, which holds the real Elixir variable; here we only reach the
       non-local cases;
     * a qualified name `Module/fun` or `alias/var` compiles to a remote
       function value or a variable fetch;
     * a plain name compiles to a namespace-variable fetch,
       `BeamLisp.Env.fetch!(ns, name)`.

   `name` is the symbol's text; `env` says which namespace to resolve against."
  [name env]
  (cond
    ; a local (let binding or parameter): usually its fresh var name; a named
    ; fn's own name stores the self-application NODE directly
    (local? env name)
      (let [lv (local-var env name)
            node (if (ec.core.types/binary? lv) (a/var lv) lv)
            reference (get-in env [:contextual-bindings name :reference])]
        (if reference (assoc-in node [:ann :binding-reference] reference) node))
    (contains? (:contextual-bindings env) name)
      (let [selected (get (:contextual-bindings env) name)]
        (when-not (and (not= :local (get-in selected [:declaration :visibility]))
                       (contains? #{:function :value} (get-in selected [:declaration :kind])))
          (compile-error env "Contextual reference was not linked into lexical scope"))
        (a/binding-value (:reference selected)))
    (and (:contextual-bindings env) (not (has-slash? name)))
      (compile-error env "Unlinked name in contextual compilation")
    (contains? #{"bl->js" "js->bl"} name)
      (assoc (js-node :helper (list) env) :helper name)
    (starts-with? name "js/")
      (assoc (js-node :global (list) env) :path (js-path name env))
    ; an imported Java class as a VALUE (`(instance? BigDecimal x)`): its
    ; beam-lisp type identity, folded in — the same value `(type x)` answers
    (ec.core.types/binary? (java-value-class env name))
      (let [class (java-value-class env name)
            answer (java-manifest "type-target" (list class))]
        (if (nil? answer)
          (compile-error env (str "class " class " has no runtime type in the interop manifest"))
          (manifest-answer->node answer)))
    (has-slash? name)
      (let [tgt (slash-target env name)]
        (when (and (:contextual-bindings env) (not= :remote (first tgt)))
          (compile-error env "Unlinked namespace value in contextual compilation"))
        (cond
          ; a Java static/constant through the manifest: the var or the literal
          (= :java (first tgt)) (manifest-answer->node (second tgt))
          (= :remote (first tgt))
          ; Module/fun as a VALUE: a runtime remote-function reference
          (a/remote (kernel-mod-rt-literal) :remote_fun (list (a/lit (second tgt)) (a/lit (nth tgt 2))))
          :else
          ; a var in another namespace: refuse a private one, else a reference
          (do (reject-private-static! env (second tgt) (nth tgt 2))
              (a/global-exact (second tgt) (nth tgt 2)))))
    ; a dotted class-name reference to a record/type in another ns
    ; (`datalog.parser.type.Function`): the same var as `…/Function`
    (some? (dotted-var-ref env name))
      (let [ref (dotted-var-ref env name)]
        (reject-private-static! env (first ref) (second ref))
        (a/global-exact (first ref) (second ref)))
    :else
      (let [reference (when (ec.core.functions/exported? :Elixir.BeamLisp.AOT :sdk_constructor_binding_reference 2)
                        (BeamLisp.AOT/sdk_constructor_binding_reference (:ns env) name))]
        ;; The producer already owns Source resolution. Preserve its answer in
        ;; ANF instead of making a phase consumer repeat inherited-name lookup.
        (if (vector? reference)
          (a/global-exact (first reference) (second reference))
          (a/global (:ns env) name)))))

; ─────────────────────────────────────────────────────────────────────────────
; Compiling collection literals
; ─────────────────────────────────────────────────────────────────────────────

(defn- compile-vector
  "Turn a vector literal like [1 2 3] into the tree that builds a beam-lisp
   vector value.

   A beam-lisp vector is a struct wrapping a tuple of its elements. The tree
   is the Elixir struct-construction syntax for `%BeamLisp.Vector{items: {..}}`
   with each element compiled in turn."
  [items env]
  (a/structt (kernel-mod-vector-literal)
             (list [(a/lit :items) (a/tup (compile-each items env))])))

(defn- self-keyed-literal?
  "Whether a map-literal key form is a keyword, string, integer, boolean, nil
   or quoted symbol: a key that is its own canonical key and its own
   representative."
  [k]
  (let [n (rn/node-form k)
        tag (rn/node-tag n)]
    (or (ec.core.compare/= :keyword tag)
        (and (ec.core.compare/= :scalar tag)
             (or (ec.core.types/integer? n) (ec.core.types/binary? n) (ec.core.types/atom? n)))
        (and (ec.core.compare/= :list tag)
             (let [items (rn/node-items n)]
               (and (= 2 (count items))
                    (ec.core.compare/= :symbol (rn/node-tag (rn/node-form (first items))))
                    (= "quote" (rn/node-name (rn/node-form (first items))))
                    (ec.core.compare/= :symbol (rn/node-tag (rn/node-form (second items))))))))))

(defn- compile-map
  "Turn a map literal like {:a 1} into the tree that builds a beam-lisp map.

   Every key is wrapped in `BeamLisp.Ns.Rt.hash_key(...)` so that keys compare
   the way beam-lisp expects (metadata on a key is invisible to equality, so
   it must be invisible to the map too). The result is Elixir's map syntax
   `%{k => v, ...}` with each key and value compiled."
  [pairs env]
  (if (every? (fn [pair] (self-keyed-literal? (first (ec.core.collections.tuple/to-list pair)))) pairs)
    (let [entries (apply list (map (fn [pair]
                                  (let [kv (ec.core.collections.tuple/to-list pair)
                                        k (compile-node (first kv) env)
                                        v (compile-node (second kv) env)]
                                    [(a/remote (kernel-mod-rt-literal) :hash_key (list k))
                                     v]))
                                pairs))]
      (a/mapp entries))
    ; a key that may not be its own canonical key (a float, a decimal, any
    ; expression): the runtime's key boundary keeps what was written as the
    ; stored representative (rt.bl, "stored representatives")
    (a/remote (kernel-mod-rt-literal) :map_lit
              (list (anf-list (apply list (mapcat (fn [pair]
                                                    (let [kv (ec.core.collections.tuple/to-list pair)]
                                                      [(compile-node (first kv) env)
                                                       (compile-node (second kv) env)]))
                                                  pairs)))))))

(defn- compile-set
  "Turn a set literal like #{1 2} into the tree that builds a beam-lisp set,
   `BeamLisp.Set.new([...])` with each member compiled."
  [items env]
  ;; Members in a canonical order. A set's member order is not part of its
  ;; meaning, but it is part of the emitted literal: a set that passed through
  ;; a macro arrives in hash order, which follows this VM's atom table, so two
  ;; builds of one source differed (measured: Env's `#{:function :value :class}`).
  ;; Sorting the READER forms is pure (no evaluation) and total over terms.
  (a/remote (kernel-mod-set-literal) :new (list (anf-list (compile-each (lists/sort (apply list items)) env)))))

; ─────────────────────────────────────────────────────────────────────────────
; Compiling a call
; ─────────────────────────────────────────────────────────────────────────────

(defn- linked-call
  "Try to build a DIRECT call to a linked function, or return nil.

   Some names are linked to a specific implementation: `+` to the Erlang BIF
   `:erlang.+`, `first` to `BeamLisp.Ns.Rt.first`, and so on. When a name is
   linked and the call's argument count matches, the call compiles to a direct
   `Module.function(args)` — no lookup, no dispatch, which is what makes hot
   loops fast. `link-info` is what `BeamLisp.Env/link` returned: a
   `{module, arity=>function-name map, variadic-or-nil}` triple. Returns the
   direct-call tree, or nil when the arity does not match (so the caller falls
   back to the general path).

   SELF-HOSTING LADDER: the 2-arity stays. Every `defn` here is `Link.defvar`'d
   while the PREVIOUS generation of this very namespace is still driving the
   compile, and defvar rebuilds the `BeamLisp.Ns.Compiler` shim from the defs
   seen so far — so a boot fn the running compiler calls mid-unit may GAIN an
   arity but must never lose one, or gen-N's `compile-call` finds its
   `linked-call/2` gone from the shim before gen-N+1 exists."
  ([link-info arg-nodes] (linked-call link-info arg-nodes nil))
  ([link-info arg-nodes env]
  (let [parts (ec.core.collections.tuple/to-list link-info)
        mod (first parts)
        fixed (second parts)
        variadic (nth parts 2)
        arity (count arg-nodes)]
    (cond
      ; the numeric tower, at the CANONICAL tier: a 2-arity link into
      ; BeamLisp.Num compiles to one :arith node — the tower name and the BIF
      ; it is on int/float, over the operands. The int/decimal dispatch (the
      ; is_map scaffold) is NOT emitted here: it is lowering's business
      ; (lower.bl), so every analysis between compile and emission reads the
      ; arithmetic itself. The call's own source position is stamped on the
      ; node; lower carries it onto the emitted BIF/tower calls, so a runtime
      ; error's frame is the user's line exactly as the inline scaffold's
      ; was.
      (and (= mod (kernel-mod-num-literal)) (= 2 arity) (contains? fixed arity)
           (contains? (kernel-num-bifs-literal) (get fixed arity)))
        (let [fname (get fixed arity)
              bif (get (kernel-num-bifs-literal) fname)
              line (if (ec.core.types/map? env) (:line env) nil)
              file (if (ec.core.types/map? env) (:file env) nil)
              at (fn [node] (if (ec.core.types/integer? line) (with-ann node {:line line :file file} file) node))]
          (at (a/arith fname bif arg-nodes)))
      ; a fixed arity match: Module.fname(args)
      (contains? fixed arity)
        (let [fname (get fixed arity)]
          (a/remote mod fname arg-nodes))
      ; a variadic match {min, fname}: pass the first `min` args plus the rest
      ; collected into a list — Module.fname(a1, ..., amin, [rest...])
      (and (ec.core.types/tuple? variadic)
           (>= arity (first (ec.core.collections.tuple/to-list variadic))))
        (let [vparts (ec.core.collections.tuple/to-list variadic)
              min (first vparts)
              fname (second vparts)
              fixed-args (apply list (take min arg-nodes))
              rest-args (apply list (drop min arg-nodes))]
          ; collect the trailing args into one list literal: f(a1..amin, [rest...])
          (a/remote mod fname
                    (apply list (concat fixed-args (list (anf-list rest-args))))))
      :else nil))))

(defn- sealed-link-info
  "The `{module, arity→fname, variadic-or-nil}` triple of a BL function VALUE
   when every arm is an exported function of one module (a defn's capture, or
   the `$blfn` tag `Emit/fn_value` builds), else nil."
  [v]
  (let [arm (fn [f n]
              (when (and (ec.core.types/fn? f n)
                         (= :external (ec.core.collections.tuple/element-at-1 2 (ec.core.functions/function-info f :type))))
                (list (ec.core.collections.tuple/element-at-1 2 (ec.core.functions/function-info f :module))
                      (ec.core.collections.tuple/element-at-1 2 (ec.core.functions/function-info f :name)))))]
    (cond
      (ec.core.types/fn? v)
        (let [n (ec.core.collections.tuple/element-at-1 2 (ec.core.functions/function-info v :arity)) mf (arm v n)]
          (when mf (tuple (first mf) {n (second mf)} nil)))
      (and (ec.core.types/tuple? v) (= 3 (ec.core.collections.tuple/size v))
           (= (ec.data.codec/string-to-atom "$blfn") (ec.core.collections.tuple/element-at-1 1 v))
           (ec.core.types/map? (ec.core.collections.tuple/element-at-1 2 v)))
        (let [fixed (maps/to_list (ec.core.collections.tuple/element-at-1 2 v))
              vrest (ec.core.collections.tuple/element-at-1 3 v)
              arms (map (fn [pair] (arm (ec.core.collections.tuple/element-at-1 2 pair) (ec.core.collections.tuple/element-at-1 1 pair))) fixed)
              varm (when (and (ec.core.types/tuple? vrest) (= 2 (ec.core.collections.tuple/size vrest)))
                     (arm (ec.core.collections.tuple/element-at-1 2 vrest) (inc (ec.core.collections.tuple/element-at-1 1 vrest))))
              mods (distinct (map first (if varm (cons varm arms) arms)))]
          (when (and (every? some? arms) (or (nil? vrest) (some? varm)) (= 1 (count mods)))
            (tuple (first mods)
                   (reduce (fn [m pair] (assoc m (ec.core.collections.tuple/element-at-1 1 (first pair)) (second (second pair))))
                           {} (map list fixed arms))
                   (when varm (tuple (ec.core.collections.tuple/element-at-1 1 vrest) (second varm))))))
      :else nil)))

(defn- sealed-call
  "N3 · sealed direct links. In a SEALED image (`BeamLisp.Env/seal!`, the
   release build flag) no var can be rebound, so a call whose `:global` callee
   selects an exported BL function compiles to the same static remote call a
   linked defn gets (`linked-call`), instead of fetching the var and invoking
   it. nil (keep the fetched global) in a dev image, for any other value and
   when the arity does not match. The answer comes from the var the runtime
   fetch would select (`Env/sealed_value`), which sealing makes immutable."
  [callee arg-nodes env]
  (when (and (maps/get :sealed-linking? env false) (ec.core.compare/= :global (:op callee)))
    (let [r (BeamLisp.Env/sealed_value (:ns callee) (:name callee) (= :exact (:lookup callee)))
          info (when (ec.core.types/tuple? r) (sealed-link-info (ec.core.collections.tuple/element-at-1 2 r)))]
      (when info (linked-call info arg-nodes env)))))

(defn- core-qualified
  "Map `clojure.core/x` to `core/x`, leaving every other name unchanged.

   A name written the Clojure way (`clojure.core/map`) refers to the same
   thing as beam-lisp's own `core/map`, so link lookup normalizes it first."
  [name]
  (if (String/starts_with? name "clojure.core/")
    (str "core/" (subs name (count "clojure.core/")))
    name))

(defn- macro-value
  "The expanding fn of a tagged macro value `v` — `{:\"$macro\", fn}` — or nil
   when `v` is anything else."
  [v]
  (when (and (ec.core.types/tuple? v) (>= (ec.core.collections.tuple/size v) 2)
             (= (ec.data.codec/string-to-atom "$macro") (ec.core.collections.tuple/element-at-1 1 v)))
    (ec.core.collections.tuple/element-at-1 2 v)))

(defn- name-provider
  "The `[provider-ns member]` a name would be resolved from when that provider
   is ANOTHER namespace, or nil.

   A qualified name resolves through the declaring namespace's alias table — an
   alias is registered when the `(ns …)` form runs, BEFORE its provider is
   initialized — else by its own prefix; a bare name through its `:refer`
   source. `core`/`sugar` and the namespace being compiled are never providers
   here: the first two are always initialized, and loading the third would be
   re-entrant."
  [ns name]
  (if (has-slash? name)
    (let [sv (split-slash name)
          prefix (first sv)]
      (if (lists/member prefix (list "core" "sugar" "clojure.core"))
        nil
        (let [at (BeamLisp.Env/alias_target ns prefix)]
          (if (and (nil? at) (uppercase-first? prefix))
            nil ; An unaliased host module is not a BL macro provider.
            (list (if (some? at) at prefix) (second sv))))))
    (let [src (BeamLisp.Env/refer_source ns name)]
      (if (or (nil? src) (= src "core") (= src "sugar"))
        nil
        (list src name)))))

(defn- macro-lookup
  "The macro FUNCTION bound to `name` in namespace `ns`, or nil when `name` is
   not a macro.

   A macro is stored as a variable whose value is the tagged pair
   `{:\"$macro\", fn}` — the tag says ‘this is a macro’ and the second element
   is the function that does the expanding. This looks the name up (normalized
   the same way calls are, so `clojure.core/x` finds `core/x`) and, when the
   value is that tagged pair, hands back just the function. Anything else —
   an ordinary value, an unbound name — yields nil.

   A miss in the registry may still name a macro of a DECLARED deferred
   provider. The provider's SOURCE metadata decides (see
   `BeamLisp.Loader/maybe_load_macro/2`), so an ordinary foreign function is
   never initialized merely because the compiler asked whether its call was a
   macro."
  [ns name]
  ; `peek`, not `fetch`: probing whether a name is a macro at COMPILE time must
  ; not materialize a `^:per-env` value. A per-env descriptor is never a macro,
  ; so it correctly falls through. Mirrors genesis `macro_for`.
  (let [staged (if (ec.core.functions/exported? :Elixir.BeamLisp.AOT :staged_macro_lookup 2)
                 (BeamLisp.AOT/staged_macro_lookup ns name) :inactive)]
  (if (and (ec.core.types/tuple? staged) (= :active (ec.core.collections.tuple/element-at-1 1 staged)))
   (ec.core.collections.tuple/element-at-1 2 staged)
  (let [q (core-qualified name)
        pv (name-provider ns name)
        pending (and (some? pv) (not= (first pv) ns)
                     (not (BeamLisp.Env/loaded_ns? (first pv)))
                     (= :error (BeamLisp.Env/lookup (tuple (first pv) (second pv)))))
        ordinary (and pending
                      (contains? #{:public :private}
                        (BeamLisp.Loader/source_decl (first pv) (second pv))))]
    ; An explicit refer may shadow a core macro. Do not expand that fallback
    ; while its ordinary provider is still deferred.
    (if ordinary
      nil
      (do
        (when pending (BeamLisp.Loader/maybe_load_macro (first pv) (second pv)))
        (let [r (BeamLisp.Env/peek ns q)]
          (when (and (ec.core.types/tuple? r) (= :ok (ec.core.collections.tuple/element-at-1 1 r)))
            (macro-value (ec.core.collections.tuple/element-at-1 2 r))))))))))

(defn- macro?
  "Say whether `name` names a macro visible in this environment's namespace.

   A macro is a variable whose value is tagged `{:\"$macro\", fn}`. When a call
   head is a macro, the call is expanded at compile time instead of being run
   — that is what makes `when`, `and`, `->`, and the rest work. Looked up
   through the same name normalization calls use."
  [env name]
  (let [kind (if (ec.core.functions/exported? :Elixir.BeamLisp.AOT :staged_macro_kind 2)
               (BeamLisp.AOT/staged_macro_kind (:ns env) name) :inactive)]
   (if (= :inactive kind) (some? (macro-lookup (:ns env) name)) (= :macro kind))))

(defn- call-macro-fn
  "The expanding function of call head `name` when `macro?` would say it is a
   macro, else nil: the same staged-kind decision, answered with the function
   so the compiler looks the head up once."
  [env name]
  (let [kind (if (ec.core.functions/exported? :Elixir.BeamLisp.AOT :staged_macro_kind 2)
               (BeamLisp.AOT/staged_macro_kind (:ns env) name) :inactive)]
   (when (or (= :inactive kind) (= :macro kind)) (macro-lookup (:ns env) name))))

(defn- deftype-field-name
  "The field name a `.-x` / `.x` head reads, or nil when `name` is not a
   deftype field-access head.

   `(.-x obj)` and `(.x obj)` both read the field `x` off a deftype instance.
   Returns the field string (x) with the leading `.-` or `.` stripped, or nil
   when the head is a plain name, a bare `.`/`.-`, or a slash-qualified symbol.
   The field must be non-empty so a lone `.` is never mistaken for a field read."
  [name]
  (cond
    (has-slash? name) nil
    (and (> (ec.str/byte-size name) 2) (= ".-" (ec.str/binary-part name 0 2)))
      (ec.str/binary-part name 2 (- (ec.str/byte-size name) 2))
    (and (> (ec.str/byte-size name) 1) (= "." (ec.str/binary-part name 0 1)))
      (ec.str/binary-part name 1 (dec (ec.str/byte-size name)))
    :else nil))

; The arities `RT.invoke/2` accepts for each callable KIND — the one table, in
; the language, because more than one layer asks it: the compiler (for a literal
; head), the type checker (for an inferred one), and the runtime's sentence
; (which carries a value-keyed copy of the same numbers, since at runtime there
; is a value and not a type tag).
;
; A kind ABSENT from this table is UNCHECKED — a fn, and a host handle, carry
; their own arity, so no caller may assume one for them. That absence is also
; why a union that may hold a fn is never arity-checked: the table answers
; nothing for it, and a check that guesses refuses a program that runs.
;
; NEVER get these numbers from the host. The compiler asks this table for every
; literal head, including inside a reload or a session compile, where a host
; call is not granted — and the failure is not an error at the call site but a
; degraded render three layers away (live.session's local re-render).
; Immutable compiler-owned datum; public compatibility Var below remains mutable.
(defn- kernel-ifn-arities-literal [] (quote {"kw" [1 2] "map" [1 2] "set" [1 2] "vector" [1]}))

(defn invocation-arities
  "Immutable callable-data arities owned by the compiler/runtime contract.
   Consumers call this function; ifn-arities remains a compatibility Var."
  [] (kernel-ifn-arities-literal))

(def ifn-arities
  (kernel-ifn-arities-literal))

(defn- literal-arity-ok?
  "Whether a LITERAL head of this reader tag can take `n` arguments.

   The arities are not restated here: they are `ifn-arities`, asked by the type
   tag this reader tag names, so the compiler cannot disagree with `invoke/2`
   about what a map takes. A literal's arities are known exactly, which is what
   makes an impossible one a compile-time fact."
  [tag n]
  (let [kind (case tag :vector "vector" :keyword "kw" (name tag))
        allowed (get (kernel-ifn-arities-literal) kind)]
    (if (nil? allowed) true (contains? (set allowed) n))))

(defn- literal-shape-value
  "A representative value for a callable literal tag, so a compile-time
   message can be built by the SAME code that builds the runtime one.

   The message for a wrong arity names the shape, never the value —
   `a map called with 0 arguments` — so the representative only has to BE
   that shape. Reading the real value out of the node would work too and
   would print nothing extra; an empty one cannot be mistaken for data."
  [tag]
  (case tag
    :vector []
    :set #{}
    :map {}
    :keyword :_))

(defn- boot-ns?
  "Whether `ns` belongs to the BOOT (codegen) tier.

   Those namespaces are initialized by the boot ladder before any author code
   runs, and the ladder itself has no loader to defer to — so a readiness guard
   on a call into one could only add cost. The tier membership is the same list
   `BeamLisp.Tiers/boot_namespaces` gives the AOT drift gate; it is read once
   per compile process and held as a set."
  [ns]
  ; `core` and `sugar` are the two namespaces EVERY program links into (most
  ; of the prelude resolves through them), so they are named here as well: a
  ; checkout whose tier directory cannot be listed must still never guard them.
  (if (or (= ns "core") (= ns "sugar"))
    true
    (let [k (tuple :"$bl_boot_ns_set" :set)
          cached (Process/get k nil)]
      (if (ec.core.compare/equivalent? nil cached)
        (let [tier (set (BeamLisp.Tiers/boot_namespaces))]
          (Process/put k tier)
          (contains? tier ns))
        (contains? cached ns)))))

(defn- ready-guard
  "Wrap a DIRECT cross-namespace call in the loader's readiness guard, so an
   AOT-baked `Module.fn(args)` initializes its namespace on FIRST use instead of
   running against an uninitialized one. `Loader/ensure_ready/1` answers from
   one registry read once the namespace is up.

   A call inside the CURRENT namespace needs no guard (its own code is already
   running), and neither does a call into the boot tier. A boot-tier CALLER
   may still reach an optional library (including reader-expanded forms), so
   its foreign nonboot callee needs the same readiness contract as any caller."
  [owner node env]
  (if (or (nil? owner)
          (= owner (:ns env))
          (and (ec.core.functions/exported? :Elixir.BeamLisp.AOT :constructor_metadata_compiling? 0)
               (BeamLisp.AOT/constructor_metadata_compiling?))
          (boot-ns? owner))
    node
    (a/doo (list (a/remote (kernel-mod-loader-literal) :ensure_ready (list (a/lit owner))) node))))

(defn- command-remote-call [module fun args]
 ;; Original System capability was checked by slash-target. Bind arguments
 ;; ONCE, in order, before either ABI branch; duplicated argument IR would make
 ;; nested calls exponential and could sample the overlay before arg effects.
 (if (and (= :Elixir.System module) (contains? #{:get_env :fetch_env :fetch_env! :put_env :delete_env :cmd :shell} fun))
  (let [target (case fun :get_env :os_get_env :fetch_env :os_fetch_env
                        :fetch_env! :os_fetch_env! :put_env :os_put_env :delete_env :os_delete_env
                        :cmd :os_cmd :shell :os_shell)
        names (map (fn [_] (fresh-var "command_arg")) args)
        values (map (fn [name] (a/var name)) names)
        available (a/remote (kernel-mod-erlang-literal) :function_exported (list (a/lit (kernel-mod-env-literal)) (a/lit target) (a/lit (count args))))
        overlay (a/remote (kernel-mod-erlang-literal) :get (list (a/lit :bl-osenv-overlay)))
        absent (a/remote (kernel-mod-erlang-literal) :== (list overlay (a/lit :undefined)))
        missing (a/remote (kernel-mod-erlang-literal) :error (list (a/lit :command_environment_host_unavailable)))
        branch (a/iff available (a/remote (kernel-mod-env-literal) target values)
                                (a/iff absent (a/remote module fun values) missing))]
   (reduce (fn [body pair] (a/lett (first pair) (second pair) body)) branch
           (reverse (map (fn [name arg] (list name arg)) names args))))
  (a/remote module fun args)))

(defn- compile-js-native [payload env]
  (require-js! env)
  (let [form (rn/node-form payload) tag (rn/node-tag form)]
    (cond
      (= tag :vector) (js-node :array (compile-each-notail (rn/node-items form) env) env)
      (= tag :map)
        (let [pairs (rn/node-items form)
              keys (map (fn [pair]
                          (let [k (rn/node-form (ec.core.collections.tuple/element-at-1 1 pair))]
                            (cond (= :keyword (rn/node-tag k)) (rn/node-name k)
                                  (string? k) k
                                  :else (compile-error env "#js object keys must be literal keywords or strings")))) pairs)]
          (when-not (= (count keys) (count (distinct keys)))
            (compile-error env "duplicate #js object property"))
          (assoc (js-node :object
                    (compile-each-notail (map (fn [p] (ec.core.collections.tuple/element-at-1 2 p)) pairs) env) env)
                 :keys (vec keys)))
      :else (compile-error env "js/native requires a map or vector"))))

(defn- compile-js-call [name args env]
  (require-js! env)
  (cond
    (= name "js/native")
      (do (when-not (= 1 (count args)) (compile-error env "js/native expects one literal"))
          (compile-js-native (first args) env))
    (= name "set!")
      (do
        (when-not (= 2 (count args)) (compile-error env "set! expects a property target and value"))
        (let [target (compile-node (first args) (notail env))]
          (when-not (and (= :js (:op target)) (contains? #{:get :index} (:kind target)))
            (compile-error env "set! requires a JavaScript property target"))
          (assoc target :kind :set :args (concat (:args target) (list (compile-node (second args) (notail env)))))))
    (contains? #{"aget" "aset" "bl->js" "js->bl" "js/undefined?"} name)
      (let [allowed (if (= name "aset") #{3} (if (= name "js->bl") #{1 3} (if (= name "aget") #{2} #{1})))]
        (when-not (contains? allowed (count args)) (compile-error env (str name " has invalid arity")))
        (js-node (get {"aget" :index "aset" :set "bl->js" :to-js "js->bl" :to-bl "js/undefined?" :undefined?} name)
                 (compile-each-notail args env) env))
    (starts-with? name ".-")
      (do (when-not (= 1 (count args)) (compile-error env "JavaScript property read expects one receiver"))
          (assoc (js-node :get (compile-each-notail args env) env) :property (subs name 2)))
    (starts-with? name ".")
      (do (when (empty? args) (compile-error env "JavaScript method call requires a receiver"))
          (assoc (js-node :method (compile-each-notail args env) env) :property (subs name 1)))
    :else
      (let [ctor (ends-with? name ".")
            path (js-path (if ctor (subs name 0 (dec (count name))) name) env)]
        (assoc (js-node (if ctor :new :call) (compile-each-notail args env) env) :path path))))

(defn- server-return-call [shape arguments]
 ;; Match the head-before-tail argument list used by anf-invoke. The last
 ;; binding is built first so the first argument becomes the outermost let.
 (if (empty? arguments) (a/lit (elem shape 0))
  (let [names (Enum/map arguments (fn [_] (fresh-var "return_arg")))
        result (a/tup (cons (a/lit (elem shape 0)) (Enum/map names (fn [name] (a/var name)))))]
   (Enum/reduce (Enum/reverse (Enum/zip names arguments)) result
     (fn [pair body] (a/lett (elem pair 0) (elem pair 1) body))))))

(defn- core-function-name?
  "Whether plain `name` (not local, not a contextual binding) resolves to the
   core namespace's definition of that name."
  [env name]
  (and (string? name) (not (has-slash? name)) (not (local? env name))
       (not (contains? (:contextual-bindings env) name))
       (let [lo (BeamLisp.Env/link_owner (:ns env) (core-qualified name))]
         (and (ec.core.types/tuple? lo) (= 3 (ec.core.collections.tuple/size lo)) (= "core" (ec.core.collections.tuple/element-at-1 2 lo))))))

(defn- tuple-construction-elements
  "The element forms of a call that only builds a tuple from them, or nil:
   `(tuple e…)` and `(erlang/list_to_tuple (list e…))` with core's `tuple` and
   `list`."
  [name args env]
  (cond
    (and (= name "tuple") (core-function-name? env "tuple")) (vec args)
    (and (= name "ec.core.collections.tuple/from-list") (= 1 (count args)))
      (let [arg (rn/node-form (first args))]
        (when (= :list (rn/node-tag arg))
          (let [items (rn/node-items arg) h (when (seq items) (rn/node-form (first items)))]
            (when (and h (= :symbol (rn/node-tag h)) (= "list" (rn/node-name h))
                       (core-function-name? env "list")
                       (= [:remote :erlang :list_to_tuple] (vec (slash-target env name))))
              (vec (rest items))))))
    :else nil))

(defn- compile-call
  "Turn a call form (head arg ...) into the tree that runs it.

   The kernel handles ordinary calls (special forms come later). Cases, in
   order:
     * a keyword head like (:a m): compiles to `RT.invoke(:a, [m])`, which
       looks the keyword up in its argument;
     * a qualified head `Module/fun`: compiles to a direct remote call
       `apply(Module, :fun, [args])`;
     * a plain name that is LINKED (like `+` or `map`): compiles to a direct
       `Module.function(args)` call when the argument count matches;
     * any other plain name: compiles to `RT.invoke(fetch(name), [args])`;
     * a compound head: compiles the head to a value and calls it.

   `items` is the whole form's children: the head followed by the arguments."
  [items env]
  (let [head (rn/node-form (first items))
        args (rest items)
        ; call arguments are never in tail position — a recur inside an
        ; argument is an error, so compile them with tail turned off
        name (when (ec.core.compare/= :symbol (rn/node-tag head)) (rn/node-name head))
        native? (and (some? name)
                     (or (= name "js/native") (= name "js/undefined?")
                         (and (or (= :js (:target env)) (:js-interop env))
                              (or (= name "set!") (starts-with? name ".")))
                         (and (:js-interop env) (starts-with? name "js/"))
                         (and (:js-interop env) (contains? #{"aget" "aset" "bl->js" "js->bl"} name))))
        tuple-elems (when-not native? (tuple-construction-elements name args env))
        arg-nodes (when-not (or native? tuple-elems) (compile-each-notail args env))
        tag (rn/node-tag head)]
    (if native? (compile-js-call name args env)
    (cond
      ; `(tuple a b)` and `(erlang/list_to_tuple (list a b))`, with core's
      ; `tuple`/`list`: the tuple itself, its elements compiled once, in order,
      ; instead of a list built and converted (the same value).
      (some? tuple-elems) (a/tup (compile-each-notail tuple-elems env))

      ; (7 1) — a literal head that cannot be called at all. The compiler can
      ; READ this head, so the mistake is knowable before the program runs,
      ; which is the whole reason to refuse it here: no stack, no arity
      ; guessing, a file:line in the message, and the SAME sentence the
      ; runtime raises for a head it could not see through.
      (ec.core.compare/= tag :scalar)
        (compile-error env
                       (BeamLisp.Ns.Rt/call_shape_error (rn/node-form head) (count args))
                       (first items))

      ; ({:a 1}) / ([1 2] 0 1) / (:a) — a callable literal with an arity it
      ; cannot take. Placed BEFORE the branches that compile these heads, and
      ; guarded so the legal arities still fall through to normal
      ; compilation: `(:a m)` and `({:a 1} :a)` are untouched.
      (and (contains? #{:map :vector :set :keyword} tag)
           (not (literal-arity-ok? tag (count args))))
        (compile-error env
                       (BeamLisp.Ns.Rt/call_shape_error (literal-shape-value tag) (count args))
                       (first items))

      ; (:keyword m ...) — the keyword looks itself up in its argument
      (ec.core.compare/= tag :keyword)
        (anf-invoke (a/lit (BeamLisp.AtomGuard/to_atom (rn/node-name head))) arg-nodes)

      ; (Module/fun args), (alias/var args), or (ns/var args)
      (and (ec.core.compare/= tag :symbol) (has-slash? (rn/node-name head)))
        (let [tgt (slash-target env (rn/node-name head))]
          (cond
            ; `(BigDecimal/valueOf x)`: call the manifest's fn; a constant
            ; in call position is the literal-head error it would be anywhere
            (= :java (first tgt))
              (let [answer (second tgt)]
                (if (= :lit (first answer))
                  (compile-error env (BeamLisp.Ns.Rt/call_shape_error (second answer) (count args)) (first items))
                  (anf-invoke (manifest-answer->node answer) arg-nodes)))
            (= :remote (first tgt))
            ; a host-module call: Module.fun(args) directly
            (do (warn-otp-json! env (second tgt) (nth tgt 2) (count args))
                (command-remote-call (second tgt) (nth tgt 2) arg-nodes))
            :else
            ; a var in another namespace: refuse a private one FIRST (before the
            ; linked direct-call shortcut, which bypasses the fetch path), then
            ; use the linked direct call when it is a linked defn, else invoke
            ; its fetched value
            (let [tns (second tgt) tvar (nth tgt 2)]
              (when (:contextual-bindings env)
                (compile-error env "Unlinked namespace call in contextual compilation" (first items)))
              (reject-private-static! env tns tvar)
              ;; The link is asked for the QUALIFIED name (`alias/member`), not for the
              ;; bare member in the alias's namespace. `link/2` appends core and sugar
              ;; to the candidates of a bare name; for a name with a slash it tries
              ;; exactly the namespace the alias means. While that namespace was
              ;; declared but not loaded (a demand-driven require) its row does not
              ;; exist yet, and the bare form fell through to core's function of the
              ;; same name: `(owner/count id)` answered the length of the id string
              ;; (BUG-111). Not found now means the fetched global, resolved at run time.
              ;; A provider that has not initialized has no row yet; its
              ;; declared interface gives the same triple (D), so the call is
              ;; the same artifact before and after the provider loads.
              (let [link (BeamLisp.Env/link (:ns env) (core-qualified (rn/node-name head)))
                    info (if (= link :error)
                           (declared-link env tns tvar)
                           (second (ec.core.collections.tuple/to-list link)))
                    direct (if (nil? info) nil (linked-call info arg-nodes env))]
                (if (some? direct)
                  (ready-guard tns direct env)
                  (let [callee (a/global-exact tns tvar)]
                    (or (sealed-call callee arg-nodes env) (anf-invoke callee arg-nodes))))))))

      ; (.method recv args…) — a Java instance method through the manifest.
      ; Keyed by method NAME (a call site names no class); the target is a
      ; beam-lisp fn called as `(f recv args…)`. Checked BEFORE the deftype
      ; field branch so `(.add a b)` is decimal addition, while a name the
      ; manifest does not list falls through: with one arg it is the field
      ; read it always was; with more it is an error naming the method.
      (and (ec.core.compare/= tag :symbol) (java-method-name (rn/node-name head))
           (not (empty? args))
           (or (some? (java-manifest "method-target" (list (java-method-name (rn/node-name head)))))
               (not= 1 (count args))))
        (let [mname (java-method-name (rn/node-name head))
              answer (java-manifest "method-target" (list mname))]
          (if (some? answer)
            (anf-invoke (manifest-answer->node answer) arg-nodes)
            (compile-error env (java-manifest "explain-method" (list mname)))))

      ; (Class. args…) — a Java constructor through the manifest.
      (and (ec.core.compare/= tag :symbol) (java-ctor-class env (rn/node-name head)))
        (let [class (java-ctor-class env (rn/node-name head))
              answer (java-manifest "ctor-target" (list class))]
          (if (nil? answer)
            (compile-error env (str "class " class " has no constructor in the interop manifest"))
            (anf-invoke (manifest-answer->node answer) arg-nodes)))

      ; deftype field access: `(.-x obj)` and `(.x obj)` both read field `x`
      ; off a deftype instance. Records have no field surface (keyword lookup
      ; is their access path), so this reaches only deftype values, via
      ; Record.deftype_field.
      (and (ec.core.compare/= tag :symbol) (= 1 (count args))
           (deftype-field-name (rn/node-name head)))
        (a/remote (kernel-mod-record-literal) :deftype_field
                  (list (first arg-nodes)
                        (a/lit (ec.data.codec/string-to-atom (deftype-field-name (rn/node-name head))))))

      ; Lexical binding decides call identity. A local is invoked regardless
      ; of its value's type or arity; failure cannot select an ambient global.
      ; This rule is shared by ordinary, bootstrap and contextual compilation.
      (ec.core.compare/= tag :symbol)
        (let [name (rn/node-name head)]
          (if (local? env name)
            (let [local-node (compile-symbol name env)
                  constructor (get-in local-node [:ann :server-return-constructor])]
              (if (and constructor (some #(= (count arg-nodes) %) (elem constructor 1)))
                (server-return-call constructor arg-nodes)
                (anf-invoke local-node arg-nodes)))
            (if (contains? (:contextual-bindings env) name)
              (anf-invoke (compile-symbol name env) arg-nodes)
            (let [_ (when (:contextual-bindings env)
                      (compile-error env "Unlinked call in contextual compilation" (first items)))
                  lo (BeamLisp.Env/link_owner (:ns env) (core-qualified name))
                  ;; A refer from a provider with no rows yet: its declared
                  ;; interface, so loading it later cannot change this call (D).
                  lo (if (ec.core.compare/equivalent? :error lo) (declared-refer-link env name) lo)
                  direct (if (ec.core.compare/equivalent? :error lo)
                           nil
                           (linked-call (ec.core.collections.tuple/element-at-1 3 lo) arg-nodes env))]
              (if (some? direct)
                (ready-guard (ec.core.collections.tuple/element-at-1 2 lo) direct env)
                (let [callee (compile-symbol name env)]
                  (or (sealed-call callee arg-nodes env) (anf-invoke callee arg-nodes))))))))

      ; (expr args) with a compound head — compile it, then call it
      :else
        (anf-invoke (compile-node head env) arg-nodes)))))

; ─────────────────────────────────────────────────────────────────────────────
; The one entry point
; ─────────────────────────────────────────────────────────────────────────────

; Immutable compiler-owned datum; public compatibility Var below remains mutable.
(defn- kernel-special-forms-literal [] (quote #{"ns" "if" "do" "throw" "try" "receive" "quote" "syntax-quote" "def" "defn" "defn-" "defmacro"
    "defmulti" "defmethod" "defprotocol" "extend-type" "extend-protocol" "satisfies?"
    "defrecord" "deftype" "reify" "defnative" "defserver"
    "let" "let*" "loop" "loop*" "fn" "fn*" "recur" "var"}))

(def special-forms
  "The names the compiler treats as special forms rather than function calls.
   A list whose head is one of these is compiled by its own rule."
  (kernel-special-forms-literal))

(defn- warn-special-name!
  "Warn, at the user's file and line, when a definition's NAME is a special form.
   A call `(loop* x)` always compiles as the special form, so such a var is
   reachable only through a qualified name (`my.ns/loop*`); an unqualified call
   compiles as the special form instead. Clojure accepts the definition and
   warns the same way, and qualified-only definitions (`act/do`, `anf/var`,
   `proc/defserver`) are real code, so this is a warning, not an error. Written
   to stderr once per definition. `kind` is the defining form (`defn`, …)."
  [kind name env]
  (when (and (ec.core.types/binary? name) (contains? (kernel-special-forms-literal) name)
             ; the toolchain's own qualified-only definitions (`anf/var`,
             ; `multi/satisfies?`, `proc/defserver`) are known and intended
             (not (contains? #{"anf" "proc" "proc.server" "host.multi" "host.emit"} (:ns env))))
    (compile-warning! env
      (str kind " " name ": `" name "` is a special form; an unqualified call `("
           name " ...)` compiles as the special form, not this var. Call it as "
           (:ns env) "/" name " or choose another name."))))

(defn- compile-body
  "Compile body forms into one bl-ANF node (a single form, or a :do)."
  [body env]
  (cond
    (empty? body) (a/lit nil)
    (empty? (rest body)) (compile-node (first body) env)
    :else (a/doo (apply list (map (fn [f] (compile-node f env)) body)))))

(defn- compile-if
  "Turn (if test then else) into the bl-ANF :if node."
  [test then else env]
  (let [test-node (compile-node test env)
        then-node (compile-node then env)
        else-node (if (nil? else) (a/lit nil) (compile-node else env))]
    (a/iff test-node then-node else-node)))

(defn- nest-lets
  "Wrap body-node in one :let per binding step. Each step is [name init-node]."
  [steps body-node]
  (reduce (fn [inner step]
            (a/lett (first step) (second step) inner))
          body-node (reverse steps)))

(defn- self-apply
  "Build the self-application scaffold a loop uses to call itself:
   the outer fn takes `self` and returns the inner fn; applied to itself,
   the inner closes over the recursive reference."
  [self inner-fn]
  (let [outer-fn (a/fnn (list (a/clause (list (a/pvar self)) nil inner-fn)))]
    ; `let self = (fn [self] inner) in (self self)` — the inner fn appears ONCE.
    ; The previous spelling, `let self = outer in inner`, spliced `inner-fn`
    ; a second time as the let body: every fn/loop DOUBLED its body in the
    ; emitted IR, and nested scaffolds compounded (a `for` = 3 scaffolds +
    ; a duplicated branch = ×24 per level; three nested `for` = ×13 824,
    ; four never finished compiling). One occurrence is the invariant the
    ; anf-linearity proof (system.linear) holds the compiler to.
    (a/lett self outer-fn (a/app (a/var self) (list (a/var self))))))

(defn- compile-recur
  "Turn (recur value ...) into a jump back to the enclosing loop or function.

   Two ways to re-enter: a loop or anonymous fn re-enters by self-application;
   a linked defn re-enters by a direct named self-call Module.fname(args),
   which the BEAM tail-call-optimizes. recur must be in tail position, inside a
   loop or fn, with the right number of values."
  [args env]
  (let [target (:recur env)]
    (cond
      (nil? target) (compile-error env "recur used with no enclosing loop or fn")
      (not (:tail env)) (compile-error env "recur must be in tail position")
      (not= (count args) (:arity target))
        (compile-error env (str "recur arity mismatch: target takes " (:arity target)
                                ", got " (count args)))
      :else
        (let [arg-nodes (compile-each-notail args env)]
          (if (contains? target :self-call)
            ; a linked defn: a direct named self-call Module.fname(args)
            (let [mf (:self-call target)]
              (a/remote (first mf) (second mf) arg-nodes))
            ; a loop / anonymous fn: re-enter by self-application
            (let [self (:self target)
                  self-app (a/app (a/var self) (list (a/var self)))]
              (a/app self-app arg-nodes)))))))

(defn- binding-vector-items
  "The items of the binding vector `bindings-form` that the special form `head`
   (`let`, `loop*`, …) opens with. Anything that is not a vector — a missing
   one, a string, a symbol — is a compile error at the user's file and line
   that names the form, not a crash inside the reader-node accessors."
  [head bindings-form env]
  (let [form (rn/node-form bindings-form)]
    (if (and (ec.core.types/tuple? form) (= :vector (rn/node-tag form)))
      (rn/node-items form)
      (compile-error env
        (str "`" head "` is a special form; it expects a binding vector, got "
             (if (nil? bindings-form) "nothing" (try (pr-str (rn/form form)) (catch _ "a non-vector form")))
             ". A var named `" head "` is reached only by its qualified name (ns/" head ").")
        bindings-form))))

(defn- binding-pairs
  "Split a binding vector's items into [pattern value] pairs.

   `env` is threaded only so a malformed binding vector reports with the user's
   file and line through `compile-error`."
  [items env]
  (if (odd? (count items))
    (compile-error env "binding forms must be even, each a pattern and a value")
    (loop [xs items acc (list)]
      (if (empty? xs)
        (reverse acc)
        (recur (rest (rest xs)) (cons (list (first xs) (second xs)) acc))))))

; ── destructuring ────────────────────────────────────────────────────────────
;
; A binding pattern can be more than a plain name. `[a b]` pulls the first two
; elements out of a sequence; `{:keys [x y]}` pulls named keys out of a map.
; Clojure compiles these into EXTRA plain bindings: bind the whole value to a
; temporary, then bind each name to a lookup into that temporary. So
; destructuring is not a new kind of step — it is a way to turn one fancy
; binding into several plain ones, which the existing `let` machinery then
; nests as usual.

(declare destructure-steps)

(defn- rt-nth-node
  "The node for `BeamLisp.Ns.Rt.nth(whole, i)` — the i-th element of a sequence."
  [whole-node i]
  (a/remote (kernel-mod-rt-literal) :nth (list whole-node (a/lit i))))

(defn- rt-get-node
  "The node for `BeamLisp.Ns.Rt.get(whole, key, default)` — a map lookup with a
   fallback used when the key is absent."
  [whole-node key default-node]
  (a/remote (kernel-mod-rt-literal) :get (list whole-node (a/lit key) default-node)))

(defn- rt-get-raw
  "Like rt-get-node, but the key is already a bl-ANF node."
  [whole-node key-node default-node]
  (a/remote (kernel-mod-rt-literal) :get (list whole-node key-node default-node)))

(defn- rt-drop-node
  "The node for the trailing part of a sequence after the first `n` elements —
   what an `& rest` parameter binds.

   Clojure binds an EXHAUSTED rest to nil, not to an empty list, so this is a
   :case over `RT.drop(whole, n)`: an empty result becomes nil, anything else
   is the remaining sequence. Matching Clojure here matters — `(when (next s))`
   loops depend on an exhausted rest being falsey."
  [whole-node n]
  ; a FIXED `dropped` var (not gensym'd), matching the existing compiler; it is
  ; scoped to this one :case so there is no collision
  (let [drop-call (a/remote (kernel-mod-rt-literal) :drop (list whole-node (a/lit n)))]
    (a/casee drop-call
             (list (a/clause (list (a/empty-list-pattern)) nil (a/lit nil))
                   (a/clause (list (a/pvar "dropped")) nil (a/var "dropped"))))))

(defn- symbol-pattern?
  "Say whether a pattern node is a plain symbol (a simple name binding) rather
   than a vector or map pattern."
  [pat]
  (= :symbol (rn/node-tag (rn/node-form pat))))

(defn- amp?
  "Say whether a pattern node is the `&` that marks a rest parameter."
  [pat]
  (and (symbol-pattern? pat) (= "&" (rn/node-name (rn/node-form pat)))))

(defn- destructure-symbol
  "Bind a plain-name pattern to `value-node`: one step, and the name recorded
   as a local."
  [name value-node env]
  (let [var (fresh-var name)]
    {:steps (list (list var value-node)) :env (put-local env name var)}))

(defn- destructure-vector
  "Expand a vector pattern `[a b & rest :as all]` against `whole-ast`.

   Each element binds to `RT.nth(whole-ast, i)` (recursively, so `[[a] b]`
   works by indexing into an index), an `& rest` name to the trailing sequence,
   and an `:as name` to the whole value. `whole-ast` is the expression for the
   value being taken apart — already a simple variable at the top level (the
   caller binds a temporary), or an `RT.nth(...)` expression when nested."
  [elems whole-node env]
  (loop [items elems i 0 acc {:steps (list) :env env}]
    (cond
      (empty? items) acc
      ; :as name  — bind the whole value to name. Must be the LAST TWO
      ; elements: a missing name or a trailing element is a silent mis-bind,
      ; so refuse loudly (the genesis Elixir compiler raised these; the port
      ; dropped them).
      (and (= :keyword (rn/node-tag (rn/node-form (first items))))
           (= "as" (rn/node-name (rn/node-form (first items)))))
        (cond
          (nil? (second items))
            (ec.core.conditions/error
              (RuntimeError/exception "\" :as \" in a vector binding must be followed by a name"))
          (not (empty? (rest (rest items))))
            (ec.core.conditions/error
              (RuntimeError/exception "\" :as \" in a vector binding must be its last two elements ([... :as name])"))
          (not= :symbol (rn/node-tag (rn/node-form (second items))))
            (ec.core.conditions/error
              (RuntimeError/exception "\" :as \" in a vector binding must name a symbol"))
          :else
            (let [name (rn/node-name (rn/node-form (second items)))
                  r (destructure-symbol name whole-node (:env acc))]
              (recur (rest (rest items)) i
                     {:steps (concat (:steps acc) (:steps r)) :env (:env r)})))
      ; & rest  — bind the trailing sequence
      (amp? (first items))
        (let [rest-pat (second items)
              drop-node (rt-drop-node whole-node i)]
          (if (symbol-pattern? rest-pat)
            ; a plain-name rest binds the trailing sequence directly
            (let [r (destructure-steps rest-pat drop-node (:env acc))]
              (recur (rest (rest items)) i
                     {:steps (concat (:steps acc) (:steps r)) :env (:env r)}))
            ; a COMPOSITE rest pattern: bind the trailing sequence to a temp
            ; ONCE, then destructure the pattern against that temp (so the
            ; drop expression is not re-evaluated for each nested name)
            (let [rest-var (fresh-var "rest")
                  r (destructure-steps rest-pat (a/var rest-var) (:env acc))]
              (recur (rest (rest items)) i
                     {:steps (concat (:steps acc)
                                     (cons (list rest-var drop-node) (:steps r)))
                      :env (:env r)}))))
      ; an ordinary element at position i
      :else
        (let [r (destructure-steps (first items) (rt-nth-node whole-node i) (:env acc))]
          (recur (rest items) (inc i)
                 {:steps (concat (:steps acc) (:steps r)) :env (:env r)})))))

(defn- kv-key
  "The key node of a map-node key/value pair (a 2-tuple)."
  [pair]
  (first (ec.core.collections.tuple/to-list pair)))

(defn- kv-val
  "The value node of a map-node key/value pair (a 2-tuple)."
  [pair]
  (second (ec.core.collections.tuple/to-list pair)))

(defn- keys-directive?
  "Whether a keyword name is a `:keys` directive — bare `keys`, or namespaced
   `some.ns/keys` (Clojure's namespaced-keys destructuring)."
  [kw-name]
  (or (= "keys" kw-name)
      (let [i (last-index-of kw-name "/")]
        (and (some? i) (= "keys" (subs kw-name (inc i)))))))

(defn- directive-namespace
  "The namespace part of a `some.ns/keys` directive, or nil for a bare `keys`."
  [kw-name]
  (let [i (last-index-of kw-name "/")]
    (if (nil? i) nil (subs kw-name 0 i))))

(defn- destructure-map
  "Expand a map pattern against `whole-ast`.

   Binds the whole value to a temporary, then each named key to a
   `RT.get(whole, key, default)`. Handles `{:keys [x y]}` (bind x and y to keys
   :x and :y), `{:as name}` (bind the whole value), `{:or {x 0}}` (defaults for
   absent keys), and `{local :key}` (bind local to the value at :key). `kvs` is
   the list of key/value pair tuples from the map pattern node."
  [kvs whole-node env]
  (let [whole-var whole-node
        ; collect :or defaults first so any binding can use them
        ors (reduce (fn [m pair]
                      (let [k (rn/node-form (kv-key pair))]
                        (if (and (= :keyword (rn/node-tag k)) (= "or" (rn/node-name k)))
                          (reduce (fn [mm orpair]
                                    (assoc mm (rn/node-name (rn/node-form (kv-key orpair)))
                                              (kv-val orpair)))
                                  m (rn/node-items (rn/node-form (kv-val pair))))
                          m)))
                    {} kvs)
        base {:steps (list) :env env}]
    (reduce
      (fn [acc pair]
        (let [k (rn/node-form (kv-key pair))
              v (kv-val pair)]
          (cond
            ; :keys [a b] — bind each symbol to its keyword key. A NAMESPACED
            ; `:some.ns/keys [a b]` binds `a` to the namespaced key `:some.ns/a`
            ; (Clojure's namespaced-keys destructuring, e.g. kontor's
            ; `{:kontor.ledger/keys [type]}` → local `type` from `:kontor.ledger/type`).
            ; The local name stays bare; only the lookup key carries the namespace.
            (and (= :keyword (rn/node-tag k)) (keys-directive? (rn/node-name k)))
              (let [kw-ns (directive-namespace (rn/node-name k))]
                (reduce (fn [a2 sym]
                          (let [name (rn/node-name (rn/node-form sym))
                                key-atom (ec.data.codec/string-to-atom
                                           (if (nil? kw-ns) name (str kw-ns "/" name)))
                                default (get ors name)
                                default-node (if (nil? default) (a/lit nil) (compile-node default (:env a2)))
                                r (destructure-symbol name
                                     (rt-get-node whole-var key-atom default-node)
                                     (:env a2))]
                            {:steps (concat (:steps a2) (:steps r)) :env (:env r)}))
                        acc (rn/node-items (rn/node-form v))))
            ; :strs [s t] — like :keys, but the lookup key is the STRING of
            ; each name (`{:strs [a]}` reads key "a"), not the keyword.
            (and (= :keyword (rn/node-tag k)) (= "strs" (rn/node-name k)))
              (reduce (fn [a2 sym]
                        (let [name (rn/node-name (rn/node-form sym))
                              default (get ors name)
                              default-node (if (nil? default) (a/lit nil) (compile-node default (:env a2)))
                              r (destructure-symbol name
                                   (rt-get-node whole-var name default-node)
                                   (:env a2))]
                          {:steps (concat (:steps a2) (:steps r)) :env (:env r)}))
                      acc (rn/node-items (rn/node-form v)))
            ; :as name — bind the whole value
            (and (= :keyword (rn/node-tag k)) (= "as" (rn/node-name k)))
              (let [name (rn/node-name (rn/node-form v))
                    r (destructure-symbol name whole-var (:env acc))]
                {:steps (concat (:steps acc) (:steps r)) :env (:env r)})
            ; :or — already collected
            (and (= :keyword (rn/node-tag k)) (= "or" (rn/node-name k)))
              acc
            ; Two spellings bind a single key. Clojure's canonical form is
            ; `{local :key}` (a binding PATTERN in the key slot, the lookup
            ; keyword in the value slot). The codebase also uses the mirror
            ; `{:key local}` (keyword in the key slot, the binding symbol in
            ; the value slot); both mean the same thing, so accept both.
            ; `{:key local}` — keyword key, symbol value: bind the VALUE symbol
            ; to a lookup of the KEY keyword. (Matches genesis exactly; without
            ; this branch the value symbol was compiled as a namespace var and
            ; failed with `undefined var`.)
            (and (= :keyword (rn/node-tag k))
                 (= :symbol (rn/node-tag (rn/node-form v))))
              (let [name (rn/node-name (rn/node-form v))
                    default (get ors name)
                    default-node (if (nil? default) (a/lit nil) (compile-node default (:env acc)))
                    r (destructure-symbol name
                         (rt-get-node whole-var (ec.data.codec/string-to-atom (rn/node-name k)) default-node)
                         (:env acc))]
                {:steps (concat (:steps acc) (:steps r)) :env (:env r)})
            ; `{local :key}` / `{[a b] :pair}` — a binding pattern in the key
            ; slot, the lookup key in the value slot. The pattern may be a plain
            ; symbol or a nested destructuring pattern, so recurse through
            ; destructure-steps rather than assuming a bare name.
            :else
              (let [key-node (rn/node-form v)
                    key-node-val (if (= :keyword (rn/node-tag key-node))
                                   (a/lit (ec.data.codec/string-to-atom (rn/node-name key-node)))
                                   (compile-node v (:env acc)))
                    pat-node (rn/node-form (kv-key pair))]
                ; When the binding pattern is a plain symbol (`{x 'k :or {x 9}}`
                ; or `{x :key}`), apply that symbol's :or default in the lookup
                ; — the same defaulting :keys/:strs get. A nested pattern
                ; (`{[a b] :pair}`) has no single name to default, so it recurses
                ; with no default, matching genesis.
                (if (= :symbol (rn/node-tag pat-node))
                  (let [name (rn/node-name pat-node)
                        default (get ors name)
                        default-node (if (nil? default) (a/lit nil) (compile-node default (:env acc)))
                        r (destructure-symbol name
                             (rt-get-raw whole-var key-node-val default-node)
                             (:env acc))]
                    {:steps (concat (:steps acc) (:steps r)) :env (:env r)})
                  (let [r (destructure-steps (kv-key pair)
                                             (rt-get-raw whole-var key-node-val (a/lit nil))
                                             (:env acc))]
                    {:steps (concat (:steps acc) (:steps r)) :env (:env r)}))))))
      base kvs)))

(defn- destructure-steps
  "Turn one binding pattern against `value-node` into a list of plain
   [fresh-name value-node] steps plus the updated environment.

   A plain name is one step. A vector pattern `[a b]` or a map pattern
   `{:keys [..]}` expands into several — a temporary for the whole value, then
   one step per destructured name. Nested patterns recurse."
  [pattern value-node env]
  (let [pat (rn/node-form pattern)
        tag (rn/node-tag pat)]
    (cond
      (= tag :symbol) (destructure-symbol (rn/node-name pat) value-node env)
      (= tag :vector) (destructure-vector (rn/node-items pat) value-node env)
      (= tag :map) (destructure-map (rn/node-items pat) value-node env)
      :else (compile-error env "unsupported binding pattern: expected a symbol, vector, or map" pattern))))

(defn- compile-let
  "Turn (let [pattern value ...] body...) into nested immediately-called fns.

   Each binding's value is compiled against the environment so far, then the
   binding's pattern is expanded into one or more plain steps (a plain name is
   one step; a vector or map pattern expands into several). The steps nest as
   immediately-called functions, and the body runs with all the bound names in
   scope."
  ([bindings-form body env] (compile-let "let" bindings-form body env))
  ([head bindings-form body env]
  (let [items (binding-vector-items head bindings-form env)
        pairs (binding-pairs items env)
        result (reduce
                 (fn [acc pair]
                   (let [e (:env acc)
                         init-node (compile-node (second pair) (notail e))]
                     (if (symbol-pattern? (first pair))
                       ; a plain name: one step, no temporary
                       (let [r (destructure-symbol (rn/node-name (rn/node-form (first pair)))
                                                   init-node e)]
                         {:steps (concat (:steps acc) (:steps r)) :env (:env r)})
                       ; a destructuring pattern: bind the value to a temporary
                       ; ONCE (so it is not recomputed for each name), then
                       ; index into that temporary
                       (let [whole-var (fresh-var "whole")
                             r (destructure-steps (first pair) (a/var whole-var) e)]
                         {:steps (concat (:steps acc)
                                         (cons (list whole-var init-node) (:steps r)))
                          :env (:env r)}))))
                 {:steps (list) :env env} pairs)
        final-env (:env result)
        steps (:steps result)
        body-node (compile-body body final-env)]
    (nest-lets steps body-node))))

(defn- compile-loop
  "Turn (loop [pattern value ...] body...) into a self-re-entrant function.

   A binding whose pattern is a plain name becomes a loop PARAMETER directly.
   A destructuring pattern (`[x :as xs]`, `{:keys [a]}`) instead binds a fresh
   `whole` parameter and emits destructure steps that run at the TOP of the
   body — so a `recur` that hands back a new value re-destructures it every
   iteration, exactly as the genesis `loop_bindings` does. This is what lets
   `(loop [[x :as xs] (list 1 2 3)] … (recur (rest xs)))` rebind x/xs each turn
   and terminate on the exhausted-rest nil."
  ([bindings-form body env] (compile-loop "loop" bindings-form body env))
  ([head bindings-form body env]
  (let [items (binding-vector-items head bindings-form env)
        pairs (binding-pairs items env)
        built (reduce
                (fn [acc pair]
                  (let [pat-node (first pair)
                        pat (rn/node-form pat-node)]
                    (if (= :symbol (rn/node-tag pat))
                      ; a plain name is a loop parameter
                      (let [name (rn/node-name pat)
                            var (fresh-var name)]
                        {:params (cons var (:params acc))
                         :args (cons (compile-node (second pair) (notail env)) (:args acc))
                         :steps (:steps acc)
                         :env (put-local (:env acc) name var)})
                      ; a destructuring pattern: a `whole` param + prelude steps
                      (let [whole (fresh-var "whole")
                            r (destructure-steps pat-node (a/var whole) (:env acc))]
                        {:params (cons whole (:params acc))
                         :args (cons (compile-node (second pair) (notail env)) (:args acc))
                         :steps (concat (:steps acc) (:steps r))
                         :env (:env r)}))))
                {:params (list) :args (list) :steps (list) :env env} pairs)
        params (reverse (:params built))
        arg-nodes (reverse (:args built))
        prelude-steps (:steps built)
        self (fresh-var "loop")
        loop-env (assoc (:env built) :recur {:self self :arity (count params)} :tail true)
        body-core (compile-body body loop-env)
        body-node (if (empty? prelude-steps)
                    body-core
                    (nest-lets prelude-steps body-core))
        inner-fn (a/fnn (list (a/clause (apply list (map (fn [v] (a/pvar v)) params)) nil body-node)))
        self-applied (self-apply self inner-fn)
        app (a/app self-applied arg-nodes)
        ; A ^{:decreasing …} measure on the bindings vector is a TRUSTED
        ; termination proof the author asserts. It is author metadata the
        ; compiler otherwise drops, so stamp it onto the scaffold's :ann here —
        ; the same channel that carries position and proofs. The termination
        ; engine then reads trust and location from the IR, with no second pass
        ; over the surface form. Lowering ignores unknown :ann keys.
        bmeta (rn/node-pos bindings-form)
        decreasing (when (and (ec.core.types/map? bmeta) (maps/is_key :decreasing bmeta))
                     (maps/get :decreasing bmeta))]
    (if (nil? decreasing)
      app
      (assoc app :ann (assoc (or (:ann app) {}) :decreasing decreasing))))))
(defn- compile-throw
  "Turn (throw x) into BeamLisp.ExInfo.raise_payload(x)."
  [x env]
  (a/remote (kernel-mod-exinfo-literal) :raise_payload (list (compile-node x (notail env)))))

; ---- pattern matching (receive) ----------------------------------------------
;
; A message pattern matches the shape of a value. beam-lisp patterns compile to
; Elixir match patterns, with one twist: a vector pattern `[a b]` matches BOTH
; an Erlang tuple `{a, b}` AND a beam-lisp `%Vector{}`, because a small vector
; is a tuple wrapped in a struct. So a pattern can produce SEVERAL alternative
; Elixir patterns; the caller emits one clause per alternative, sharing one
; body. `compile-pattern` returns [alternatives env-with-bindings].

; Immutable compiler-owned datum; public compatibility Var below remains mutable.
(defn- kernel-max-pattern-alternatives-literal [] (quote 64))

(def ^:private max-pattern-alternatives
  "The most Elixir clauses one beam-lisp pattern may expand into before the
   compiler refuses it. A vector pattern matches both a tuple and a vector, so
   alternatives double per nesting level; this ceiling (64) stops a deeply
   nested pattern from generating an explosion of clauses. Matches the genesis
   `@max_pattern_alternatives`."
  (kernel-max-pattern-alternatives-literal))

(declare compile-pattern)

(defn- pattern-product
  "Combine sub-pattern alternatives into the product of Elixir patterns.

   Each sub-pattern may have several alternatives; the result is every
   combination, threading the environment so all combinations share the same
   fresh binding variables. Returns [list-of-combos env]."
  [forms env]
  (let [built (reduce (fn [acc form]
                        (let [r (compile-pattern form (:env acc))]
                          {:alts (concat (:alts acc) (list (first r))) :env (second r)}))
                      {:alts (list) :env env}
                      forms)
        alt-lists (:alts built)
        ; count the product BEFORE building it. A vector pattern matches both a
        ; tuple and a beam-lisp vector, so each nesting level DOUBLES the count;
        ; seven levels deep is 128 combinations. Multiplying the child lengths
        ; answers 'how big would this get?' for a few integers, so an over-large
        ; pattern is refused instantly instead of exhausting the compiler while
        ; building the very list whose size is illegal. Mirrors the genesis
        ; `compile_alternatives` ceiling (max-pattern-alternatives).
        product-count (reduce (fn [n alts] (* n (count alts))) 1 alt-lists)
        _ (when (> product-count (kernel-max-pattern-alternatives-literal)) (compile-error env
              (str "this pattern nests too deeply: a vector pattern matches both a tuple and a "
                   "beam-lisp vector, and those alternatives multiply through nesting, so "
                   product-count " clauses would be generated (the ceiling is "
                   (kernel-max-pattern-alternatives-literal) "). Match the outer shape and destructure the "
                   "rest in the body with `let`.")))
        ; cartesian product of the alternative lists
        combos (reduce (fn [acc alts]
                         (apply list
                           (mapcat (fn [prefix]
                                     (map (fn [alt] (concat prefix (list alt))) alts))
                                   acc)))
                       (list (list))
                       alt-lists)]
    (list combos (:env built))))

(defn- compile-pattern
  "Compile a message pattern into [alternatives env].

   `_` matches anything (no binding); a symbol binds a fresh variable; a keyword
   or literal matches itself; `[p q]` matches a tuple OR a vector (both
   alternatives, for every combination of the items' own alternatives); `{:k p}`
   matches a map; `(quote datum)` matches literal data."
  [form env]
  (let [f (rn/node-form form)
        tag (rn/node-tag f)]
    (cond
      (and (= tag :symbol) (= "_" (rn/node-name f)))
        (list (list (a/pvar "_")) env)
      (= tag :symbol)
        (let [name (rn/node-name f) var (fresh-var name)]
          (list (list (a/pvar var)) (put-local env name var)))
      (= tag :keyword)
        (list (list (a/plit (ec.data.codec/string-to-atom (rn/node-name f)))) env)
      (= tag :vector)
        (let [pr (pattern-product (rn/node-items f) env)
              combos (first pr)
              alts (apply list
                     (mapcat (fn [pats]
                               (let [ps (apply list pats)]
                                 (list (a/ptuple ps)
                                       (a/pstruct (kernel-mod-vector-literal)
                                                  ; pstruct field keys are RAW
                                                  ; atoms (norm-pattern's
                                                  ; encoding; quote-pat and
                                                  ; lower-anf-pattern-key both
                                                  ; expect it), not plit nodes
                                                  (list [:items (a/ptuple ps)])))))
                             combos))]
          ; a vector matches a tuple OR a beam-lisp vector, so this doubles the
          ; child count. Refuse once the doubled alternatives cross the ceiling
          ; — the check the product-count in `pattern-product` cannot see,
          ; because the doubling happens HERE. Mirrors the genesis per-pattern
          ; `compile_pattern` length gate.
          (when (> (count alts) (kernel-max-pattern-alternatives-literal)) (compile-error env
              (str "this pattern nests too deeply: a vector pattern matches both a tuple and a "
                   "beam-lisp vector, and those alternatives multiply through nesting, so "
                   (count alts) " clauses would be generated (the ceiling is "
                   (kernel-max-pattern-alternatives-literal) "). Match the outer shape and destructure the "
                   "rest in the body with `let`.")))
          (list alts (second pr)))
      (= tag :map)
        (let [kvs (rn/node-items f)
              keys (apply list (map (fn [pair]
                                      (let [k (rn/node-form (kv-key pair))]
                                        ; map-pattern keys are :lit EXPRESSION
                                        ; nodes (norm-pattern's encoding:
                                        ; normalise of the key form), not plit
                                        (a/lit (ec.data.codec/string-to-atom (rn/node-name k)))))
                                    kvs))
              pr (pattern-product (apply list (map (fn [value] (kv-val value)) kvs)) env)
              combos (first pr)]
          (list (apply list
                  (map (fn [vals]
                         (a/pmap
                           (apply list
                             (loop [ks keys vs vals acc (list)]
                               (if (or (empty? ks) (empty? vs))
                                 (reverse acc)
                                 (recur (rest ks) (rest vs)
                                        (cons [(first ks) (first vs)] acc)))))))
                       combos))
                (second pr)))
      :else
        ; a number, string, boolean, or nil matches itself
        (list (list (a/plit f)) env))))

; ---- try / catch / finally ---------------------------------------------------
;
; `(try body... (catch e handler...) (finally cleanup...))` becomes an Elixir
; `try/catch/after`. The single catch clause catches ALL exit kinds, normalizes
; the raised value the way Clojure expects (a thrown value stays itself; an
; error becomes an exception struct; an exit becomes {:exit, v}), binds it to
; the handler's name, and runs the handler. A `finally` becomes the `after`
; block that always runs.

(defn- catch-clause-form?
  "Say whether a try sub-form is a (catch ...) clause."
  [form]
  (let [f (rn/node-form form)]
    (and (= :list (rn/node-tag f))
         (let [items (rn/node-items f)]
           (and (not (empty? items))
                (= :symbol (rn/node-tag (rn/node-form (first items))))
                (= "catch" (rn/node-name (rn/node-form (first items)))))))))

(defn- catch-raw-clause-form?
  "Say whether a try sub-form is a (catch-raw [kind reason stack] ...) clause."
  [form]
  (let [f (rn/node-form form)]
    (and (= :list (rn/node-tag f))
         (let [items (rn/node-items f)]
           (and (not (empty? items))
                (= :symbol (rn/node-tag (rn/node-form (first items))))
                (= "catch-raw" (rn/node-name (rn/node-form (first items)))))))))

(defn- finally-clause-form?
  "Say whether a try sub-form is a (finally ...) clause."
  [form]
  (let [f (rn/node-form form)]
    (and (= :list (rn/node-tag f))
         (let [items (rn/node-items f)]
           (and (not (empty? items))
                (= :symbol (rn/node-tag (rn/node-form (first items))))
                (= "finally" (rn/node-name (rn/node-form (first items)))))))))

(defn- anf-and2
  "Strict boolean AND of two nodes, lowered as the if-chain the normaliser
   uses for quoted `and`."
  [x y]
  (a/iff x y (a/lit false)))

(defn- catch-implicit-locals []
  {:stack (:frames (BeamLisp.CompilerData/catch_stack_bindings)) :kind "__EXCEPTION_KIND__"})

(defn catch-layout
  "Canonical normalized-catch roles. The optional type is a compiler literal;
   the exception binder and the two implicit locals belong to its handler."
  [form env]
  (let [items (rn/node-items (rn/node-form form))
        first-node (rn/node-form (second items))
        _ (when-not (= :symbol (rn/node-tag first-node))
            (compile-error env "catch requires a variable or Module.Name"))
        name (rn/node-name first-node)
        typed? (or (uppercase-first? name) (java-spelled? name))
        binder-index (if typed? 2 1)]
    (when-not (= :symbol (rn/node-tag (rn/node-form (nth items binder-index nil))))
      (compile-error env "catch requires an exception binding symbol"))
    {:binder-index binder-index :type-index (when typed? 1)
     :body-offset (if typed? 3 2) :implicit-locals (catch-implicit-locals)}))

(defn try-layout
  "Canonical try grouping over original Reader indexes. Both compilation and
   contextual expansion consume these roles; exception semantics stay here."
  [forms env]
  (let [parts (Enum/map (Enum/with_index forms)
                (fn [pair]
                  (let [form (elem pair 0)]
                    {:index (elem pair 1)
                     :kind (cond (catch-clause-form? form) :catch
                                 (catch-raw-clause-form? form) :catch-raw
                                 (finally-clause-form? form) :finally
                                 :else :body)})))
        indexes (fn [kind] (Enum/map (Enum/filter parts #(= kind (:kind %))) #(:index %)))
        raw-indexes (indexes :catch-raw) catches (indexes :catch)
        finallies (indexes :finally)]
    (when (and (seq raw-indexes) (or (seq catches) (next raw-indexes)))
      (compile-error env "try: a catch-raw clause is the ONLY catch of its try (no other catch, at most one catch-raw)"))
    (when (> (count finallies) 1)
      (compile-error env "try accepts at most one finally clause"))
    {:body-indexes (indexes :body) :raw-indexes raw-indexes
     :catch-indexes catches :finally-indexes finallies}))

(defn- catch-handler-node
  "Build the body a catch clause runs once it matches: bind the handler's name
   to the normalized exception value AND bind `__STACKTRACE__` to the frame
   list, then run the handler forms. Shared by the typed and untyped branches,
   mirroring the genesis `run_handler`.

   The frame list is not new work: `compile-try` already computes it for
   `Exception.normalize`. What was missing was a NAME for it. Without one the
   value reached the normalizer and nothing else, so a handler could read the
   exception and never where it came from — which is why every failure in the
   language arrived as a message with no location.

   `__STACKTRACE__` is Elixir's own name for exactly this value, so a reader who
   has caught an exception in Elixir already knows what it holds: a list of
   `{module, function, arity, location}` frames.

   `__EXCEPTION_KIND__` is the RAW Erlang catch class — `:throw`, `:error` or
   `:exit` — that `compile-try`'s single catch clause already patterns as
   `kind-var`. `e` is the FOLD of that class (a `:throw` keeps its value, an
   `:error` becomes `Exception.normalize`, an `:exit` becomes `{:exit, v}`), so
   the folded value alone cannot tell a raw `(erlang/throw exc)` from an
   `(erlang/error exc)` of the same struct — both normalize to the same
   exception. Binding the class here makes it nameable without changing the
   fold: the ANF is identical to before unless a handler actually reads it.
   Available in both the typed and untyped branches, exactly like
   `__STACKTRACE__`, and NOT visible outside a catch handler."
  [e-name handler-forms e-var kind-var env]
  (let [handler-var (fresh-var e-name)
        stk-var (fresh-var "stacktrace")
        implicit (catch-implicit-locals)
        handler-env (put-local (put-local (put-local env e-name handler-var)
                                          (:stack implicit) stk-var)
                               (:kind implicit) kind-var)
        handler-body (compile-body handler-forms handler-env)]
    (a/lett handler-var (a/var e-var)
            (a/lett stk-var (a/var (:frames (BeamLisp.CompilerData/catch_stack_bindings)))
                    handler-body))))

(defn- catch-cond-branch
  "Compile ONE (catch …) clause into a `cond` branch `[test] -> handler`.

   Two shapes, decided by the clause's first element:
     * `(catch e handler…)`         — an untyped catch-all: the test is `true`,
       so it matches every caught value. `e` binds the exception.
     * `(catch Module.Name e handler…)` — a typed catch: the test is
       `is_struct(e, Module.Name)`, so it matches only that exception struct;
       `e` binds it.
   A first element that is neither a bare variable nor a dotted Module.Name
   (e.g. `(catch :bad e …)`) is refused with the same message the genesis
   compiler raises, because a keyword/literal names no catchable shape."
  [catch-form e-var kind-var env]
  (let [layout (catch-layout catch-form env)
        items (rn/node-items (rn/node-form catch-form))
        first-node (rn/node-form (second items))
        first-tag (rn/node-tag first-node)]
    (if-not (= :symbol first-tag) (compile-error env (str "catch requires a variable or Module.Name, got a " (rn/node-tag first-node))) (let [name (rn/node-name first-node)]
        ; a typed catch: `Module.Name`, or a Java class spelled in full
        ; (`java.io.IOException`) which is lowercase-first but a class
        (if (some? (:type-index layout))
          ; typed: (catch Module.Name e handler…)
          (let [rest-items (rest (rest items))
                e-name (rn/node-name (rn/node-form (first rest-items)))
                handler-forms (rest rest-items)
                ; A JAVA exception class (`Exception`, `Throwable`,
                ; `NumberFormatException`, an imported one) goes through the
                ; interop manifest: `:any` is the untyped catch, a module atom
                ; is a struct match, `[:ex-info type]` matches an ExInfo by its
                ; `:type`. Only when the manifest does not know the name is it
                ; an Elixir module, as before. A name that LOOKS Java
                ; (imported, or `java.`/`clojure.lang.`-qualified) but is not in
                ; the table is refused with the table's list.
                imported (when-not (:contextual-bindings env)
                           (let [t (BeamLisp.Env/import_target (:ns env) name)] (if (ec.core.types/binary? t) t nil)))
                java-ish? (or (some? imported) (java-spelled? name)
                              (contains? #{"Exception" "Throwable" "RuntimeException" "ExceptionInfo"
                                           "NumberFormatException" "ArithmeticException"
                                           "IllegalArgumentException"} name))
                jmatch (if java-ish? (java-manifest "exception-match" (list (or imported name))) nil)
                _ (when (and java-ish? (nil? jmatch))
                    (compile-error env (java-manifest "explain-exception" (list (or imported name)))))
                ; the module the type names, as its BEAM atom
                mod-atom (cond
                           (nil? jmatch) (module-atom name)
                           (ec.core.types/atom? jmatch) jmatch
                           :else nil)
                struct-test (fn [m]
                              (anf-and2 (anf-and2 (a/remote (kernel-mod-erlang-literal) :is_map (list (a/var e-var)))
                                                  (a/remote (kernel-mod-erlang-literal) :is_map_key (list (a/lit :__struct__) (a/var e-var))))
                                        (a/remote (kernel-mod-erlang-literal) (ec.data.codec/string-to-atom "=:=")
                                                  (list (a/remote (kernel-mod-erlang-literal) :map_get (list (a/lit :__struct__) (a/var e-var)))
                                                        (a/lit m)))))
                ; `is_struct(e, Mod)` is a Kernel guard, not an :erlang BIF, so
                ; build its expansion directly: e is a map whose :__struct__ is
                ; exactly Mod. `and` lowers as the if-chain the normaliser uses.
                test (cond
                       (= jmatch :any) (a/lit true)
                       (some? mod-atom) (struct-test mod-atom)
                       ; [:ex-info type]: an ExInfo whose data carries :type
                       :else (anf-and2 (struct-test (ec.data.codec/string-to-atom "Elixir.BeamLisp.ExInfo"))
                                       (a/remote (kernel-mod-erlang-literal) (ec.data.codec/string-to-atom "=:=")
                                                 (list (a/remote (kernel-mod-rt-literal) :get
                                                                 (list (a/remote (ec.data.codec/string-to-atom "Elixir.BeamLisp.ExInfo") :ex_data (list (a/var e-var)))
                                                                       (a/lit :type) (a/lit nil)))
                                                       (a/lit (second jmatch))))))
                handler (catch-handler-node e-name handler-forms e-var kind-var env)]
            (a/clause (list test) nil handler))
          ; untyped: (catch e handler…)
          (let [handler-forms (rest (rest items))
                handler (catch-handler-node name handler-forms e-var kind-var env)]
            (a/clause (list (a/lit true)) nil handler)))))))

(defn- compile-catch-dispatch
  "Compile ALL of a try's catch clauses into a single `cond` dispatch.

   Each clause becomes one `cond` branch (typed or untyped, see
   `catch-cond-branch`); the FIRST branch whose test holds wins, so an earlier
   clause shadows a later one — the `first matching clause wins` rule. A final
   `true -> reraise` branch re-raises the original kind/value/stack when every
   clause is typed and none matched, so an unmatched typed catch propagates
   instead of being swallowed. Mirrors the genesis catch dispatch."
  [catches e-var kind-var value-var stack-var env]
  (let [branches (apply list (map (fn [c] (catch-cond-branch c e-var kind-var env)) catches))
        ;; This semantic operand distinguishes the compiler's raw catch value
        ;; from the public erlang:raise/3 frame-list API. It cannot live in
        ;; :ann: stripping an annotation must never change executable meaning.
        reraise (assoc (a/remote (kernel-mod-erlang-literal) :raise
                        (list (a/var kind-var) (a/var value-var) (a/var stack-var)))
                       :stack-format :raw)
        fallthrough (a/clause (list (a/lit true)) nil reraise)
        all-branches (apply list (concat branches (list fallthrough)))]
    ; the first branch whose test holds wins — a nested if-chain, exactly the
    ; normaliser's encoding of quoted `cond` (the last test is `true`)
    (let [init (:body (first (reverse all-branches)))]
      (reduce (fn [else cl]
                (a/iff (first (:pats cl)) (:body cl) else))
              init
              (rest (reverse all-branches))))))

(defn- after-clause-form?
  "Say whether a receive sub-form is an (after ms body) clause."
  [form]
  (let [f (rn/node-form form)]
    (and (= :list (rn/node-tag f))
         (let [items (rn/node-items f)]
           (and (not (empty? items))
                (= :symbol (rn/node-tag (rn/node-form (first items))))
                (= "after" (rn/node-name (rn/node-form (first items)))))))))

(defn- receive-clause-forms
  "Group a receive's forms into {pattern guard body} triples.

   Each clause is a pattern, an optional `:when guard`, then a single body
   form. Returns a list of {:pattern :guard :body}. A clause whose `:when`
   guard has no body form after it is refused (`env` carries the position)."
  [forms env]
  (loop [fs forms acc (list)]
    (if (empty? fs)
      (reverse acc)
      (let [pattern (first fs)
            after-pat (rest fs)
            gb (split-when after-pat env)      ; [guard-or-nil rest guarded?]
            guard (first gb)
            guarded? (nth gb 2)
            body-and-more (second gb)
            _ (when (and (some? guard) (empty? body-and-more)) (compile-error env "a receive clause needs a body after its `:when` guard"))
            body (first body-and-more)]
        (recur (rest body-and-more)
               (cons {:pattern pattern :guard guard :guarded? guarded? :body body} acc))))))

(defn receive-layout
  "Project the canonical receive grammar onto original Reader item indexes.
   Contextual expansion uses these roles to scope syntax without reparsing
   clauses. Compilation consumes the same parsed pattern/guard/body records."
  [forms env]
  (let [indexed (Enum/map (Enum/with_index forms) (fn [pair] [(elem pair 1) (elem pair 0)]))
        afters (Enum/filter indexed (fn [pair] (after-clause-form? (second pair))))
        normal (Enum/filter indexed (fn [pair] (not (after-clause-form? (second pair)))))
        parsed (receive-clause-forms (apply list (map second normal)) env)
        clauses
        (loop [remaining parsed positions normal output (list)]
          (if (empty? remaining) (reverse output)
            (let [clause (first remaining) guarded? (:guarded? clause)
                  body-offset (if guarded? 3 1)]
              (recur (rest remaining) (Enum/drop positions (inc body-offset))
                (cons (assoc clause
                        :pattern-index (first (first positions))
                        :guard-index (when guarded? (first (nth positions 2)))
                        :body-index (first (nth positions body-offset nil))) output)))))]
    {:clauses clauses :after-forms (apply list (map second afters))
     :after-indexes (apply list (map first afters))}))

(defn- compile-receive
  "Compile (receive pattern body... (after ms body)) into an Elixir receive.

   Each clause's pattern may match several shapes (a vector matches a tuple and
   a beam-lisp vector), so it expands to one `->` clause per alternative,
   sharing the clause's body. A `:when` guard rides on the clause head. An
   optional `(after ms body)` becomes the receive timeout."
  [forms env]
  (let [layout (receive-layout forms env)
        after-forms (:after-forms layout)
        clauses (:clauses layout)
        ; each clause -> one ANF clause per pattern alternative
        do-clauses (apply list
                     (mapcat (fn [cl]
                               (let [pr (compile-pattern (:pattern cl) env)
                                     pats (first pr)
                                     pat-env (second pr)
                                     guard-node (when (:guarded? cl)
                                                  (compile-guard (:guard cl) pat-env))
                                     body-node (compile-node (:body cl) pat-env)]
                                 (map (fn [pat]
                                        (a/clause (list pat) guard-node body-node))
                                      pats)))
                             clauses))]
    (if (empty? after-forms)
      (a/recv do-clauses nil nil)
      (let [af-items (rn/node-items (rn/node-form (first after-forms)))
            timeout (compile-node (second af-items) (notail env))
            after-body (compile-node (nth af-items 2) env)]
        (a/recv do-clauses timeout after-body)))))

(defn- compile-try
  "Compile (try body... (catch e h...) (finally f...)) into Elixir try/catch.

   A try with neither catch nor finally is just its body. Otherwise it builds a
   `try` with a single catch-all clause (normalizing the caught value) and an
   optional `after` block."
  [forms env]
  (let [forms (vec forms) layout (try-layout forms env)
        selected (fn [key] (Enum/map (get layout key) #(nth forms %)))
        raws (selected :raw-indexes) catches (selected :catch-indexes)
        finallies (selected :finally-indexes) body (selected :body-indexes)]
    (cond
      (seq raws)
      (compile-try-raw (first raws) body finallies env)

      :else
      (compile-try-normalized catches finallies body env))))

(defn- compile-try-raw
  "`(try body… (catch-raw [kind reason stack] handler…) (finally …)?)` — the
   exception exactly as the VM raised it: `kind` is the class atom (:error,
   :throw, :exit), `reason` the UNnormalized reason, and `stack` the frame
   LIST built from the VM's raw catch token. Unlike that ephemeral token, the
   list survives storage in a memo cell and `erlang:raise/3` can replay it.
   Every class is caught; the reason is not normalized. This is
   the runtime's own clause (memo cells record a failure and replay it to
   waiters) — user code wants `catch`."
  [raw-form body finallies env]
  (let [items (rn/node-items (rn/node-form raw-form))
        binder (rn/node-form (second items))
        names (if (= :vector (rn/node-tag binder))
                (map (fn [n] (rn/node-name (rn/node-form n))) (rn/node-items binder))
                nil)]
    (if-not (and (some? names) (= 3 (count names)))
      (compile-error env "catch-raw requires a binding vector [kind reason stack]")
      (let [body-node (compile-body body env)
            kind-var (fresh-var "kind")
            value-var (fresh-var "value")
            k-var (fresh-var (first names))
            r-var (fresh-var (second names))
            s-var (fresh-var (nth names 2))
            h-env (put-local (put-local (put-local env (first names) k-var)
                                        (second names) r-var)
                             (nth names 2) s-var)
            handler (a/lett k-var (a/var kind-var)
                      (a/lett r-var (a/var value-var)
                        (a/lett s-var (a/var (:frames (BeamLisp.CompilerData/catch_stack_bindings)))
                          (compile-body (rest (rest items)) h-env))))
            after-node (if (empty? finallies) nil
                         (compile-body (rest (rn/node-items (rn/node-form (first finallies))))
                                       (notail env)))]
        (a/tryy body-node
                (list (a/clause (list (a/pvar kind-var) (a/pvar value-var)) nil handler))
                after-node)))))

(defn- compile-try-normalized
  [catches finallies body env]
  (let []
    (if (and (empty? catches) (empty? finallies))
      (compile-body body env)
      (let [body-node (compile-body body env)
            kind-var (fresh-var "kind")
            value-var (fresh-var "value")
            e-var (fresh-var "e")
            stack-var (fresh-var "stack")
            ; e = case kind do :throw -> value; :error -> normalize; :exit -> {:exit,value}
            ; raw-stack is the raw catch value and frame-list the FRAME LIST —
            ; the lowerer binds both around every catch clause, and they are NOT
            ; interchangeable. The reraise below lowers to the `raw_raise`
            ; primop, which takes the raw form and SEGFAULTS the VM given a
            ; frame list. `__STACKTRACE__` is `primop build_stacktrace` applied
            ; to the raw, i.e. exactly what v3_core binds a `catch C:R:S`
            ; clause's `S` to. The lowerer emits Core Erlang itself and starts
            ; from `from_core` — the stage AFTER v3_core — so that rewrite had to
            ; be made there; before it, every handler held the raw
            ; `{Tag, Value, Info}` triple and no error could name its own site.
            stack-bindings (BeamLisp.CompilerData/catch_stack_bindings)
            raw-stack (a/var (:raw stack-bindings))
            frame-list (a/var (:frames stack-bindings))
            ; e = case kind do :throw -> value; :error -> normalize; :exit -> {:exit,value}
            normalize (a/casee (a/var kind-var)
                               (list (a/clause (list (a/plit :throw)) nil (a/var value-var))
                                     (a/clause (list (a/plit :error)) nil
                                               (a/remote (kernel-mod-exception-literal) :normalize
                                                         (list (a/lit :error) (a/var value-var) frame-list)))
                                     (a/clause (list (a/plit :exit)) nil
                                               (a/tup (list (a/lit :exit) (a/var value-var))))))
            ; the catch branch exists only when there ARE catch clauses (a try
            ; with only a finally emits just [body, after]); the lowerer binds
            ; the cerl vars `__STACKTRACE__` (frames) and `__STACKTRACE_RAW__`
            ; (raw) around every catch clause's body, and `kind-var` is the
            ; clause's own raw Class pattern — a handler reads it as
            ; `__EXCEPTION_KIND__` (see catch-handler-node)
            dispatch-body (if (empty? catches) nil
                            (compile-catch-dispatch catches e-var kind-var value-var stack-var env))
            catch-clauses (if (empty? catches) (list)
                            (list (a/clause (list (a/pvar kind-var) (a/pvar value-var))
                                            nil
                                            (a/lett stack-var raw-stack
                                                    (a/lett e-var normalize dispatch-body)))))
            after-node (if (empty? finallies) nil
                         (let [fin-items (rest (rn/node-items (rn/node-form (first finallies))))]
                           (compile-body fin-items (notail env))))]
        (a/tryy body-node catch-clauses after-node)))))

(defn- datum-in
  "Turn a reader form into the plain DATA value it denotes.

   This is what `quote` hands back: the form as data, not as running code. A
   symbol stays a symbol node, a list becomes a list of data, a vector becomes
   a real beam-lisp vector, a keyword becomes its atom, and a plain literal is
   itself. Source-location wrappers are peeled first.

   `code?` says the datum is CODE handed to a macro, not a quoted value: a set
   literal's members and a map literal's keys are then forms still to be
   evaluated, so they stay exactly as written. Canonicalising them (Q3) would
   rewrite the program: `(is #{(f 0.0) (f -0.0)})` would reach the macro as
   `#{(f 0)}`. The evaluated literal is keyed when it is built."
  [form code?]
  (case (rn/node-tag form)
      ; a metadata wrapper carries two kinds of key. POSITIONAL keys
      ; (:line/:col/:file) are the compiler's source channel and are dropped
      ; here (a {:meta list m} wrapper would break rest-based macros like `->`).
      ; AUTHOR keys (^{:key …}) ARE data and must survive the macro-argument
      ; boundary, exactly as they survive compile/2 — they re-attach to the
      ; datum'd VALUE. Vectors retain their metadata field; symbols use the
      ; existing form metadata wrapper. A defining macro must receive the
      ; name's author metadata, including ^:private. List metadata stays
      ; dropped so rest-based macros such as -> keep ordinary list inputs.
      ; Only a vector or a symbol keeps author metadata, so the position keys
      ; are filtered only for those: a list wrapper, the common case, skips it.
      :meta
        (let [base (datum-in (rn/node-form form) code?)
              m (when (or (vector? base) (ec.core.compare/= :symbol (rn/node-tag base))) (rn/node-pos form))
              author (if (ec.core.types/map? m) (author-meta m) {})]
          (if (and (ec.core.types/map? author)
                   (pos? (maps/size author)))
            ; Reader metadata values are reader forms, just like collection
            ; elements. Normalize them at the same data boundary: retaining a
            ; raw {:keyword name} here leaks syntax into otherwise plain data.
            ; An already datum'd map from data->form is stable under this walk.
            (BeamLisp.FormMeta/with_meta base
              (maps/from_list
                (Enum/map (maps/to_list author)
                  (fn [pair] (ec.core.collections.tuple/from-list
                               (list (ec.core.collections.tuple/element-at-1 1 pair)
                                     (datum-in (ec.core.collections.tuple/element-at-1 2 pair) code?)))))))
            base))
      :symbol form
      :keyword (ec.data.codec/string-to-atom (rn/node-name form))
      :list (Enum/map (rn/node-items form) (fn [value] (datum-in value code?)))
      :vector (BeamLisp.Vector/new (Enum/map (rn/node-items form) (fn [value] (datum-in value code?))))
      :set (let [members (Enum/map (rn/node-items form) (fn [value] (datum-in value code?)))]
             ; as CODE the members are kept exactly (BeamLisp.Set/new_exact);
             ; JS and an older host floor have no exact set and key them
             (if (and code? (ec.core.functions/exported? :Elixir.BeamLisp.Set :new_exact 1))
               (BeamLisp.Set/new_exact members)
               (BeamLisp.Set/new members)))
      :map
        ; build a plain map value from the key/value data. As DATA, each key
        ; goes through the key boundary (Q3), as an evaluated literal's does:
        ; `(get '{1.0 :x} 1)` is :x and `(keys '{1.0 :x})` is (1.0). As CODE,
        ; :maps.from_list keeps the raw keys.
        (if code?
          (maps/from_list
            (Enum/map (rn/node-items form)
              (fn [pair]
                (let [kv (ec.core.collections.tuple/to-list pair)]
                  (ec.core.collections.tuple/from-list
                    (list (datum-in (first kv) code?) (datum-in (second kv) code?)))))))
          (Enum/reduce (rn/node-items form) (maps/new)
            (fn [pair acc]
              (let [kv (ec.core.collections.tuple/to-list pair)]
                (BeamLisp.Ns.Rt/key_put acc (datum-in (first kv) code?) (datum-in (second kv) code?))))))
      form))

(defn datum
  "The quoted DATA a reader form denotes: `(datum-in form false)`."
  [form]
  (datum-in form false))

(defn- macro-datum
  "A macro's argument: the form as CODE, see `datum-in`."
  [form]
  (datum-in form true))

(defn- compile-quote
  "Turn (quote form) into the data the form denotes, as a literal value.

   `quote` says 'do not evaluate this — give it back as data'. The datum (the
   form as a plain value) embeds directly as a bl-ANF literal: the lowerer
   abstracts any ground term, so a quoted list, symbol, or literal is a
   constant in the compiled code."
  [form]
  (a/lit (datum form)))

(defn- compile-var
  "Turn `(var sym)` — the `#'sym` var-quote — into the var HANDLE `[ns name]`, the
   same 2-vector `alter-var-root`/`bound?`/`resolve` accept. The symbol resolves
   exactly as a value reference would: an alias or namespace prefix through
   `slash-target` (`dq/built-ins` → `[\"datahike.query\" \"built-ins\"]`), a bare
   name against the current namespace. A var-quote NAMES a var; it does not read
   its value, so this never fetches."
  [form env]
  (let [handle (fn [ns nm]
                 (a/structt (kernel-mod-vector-literal)
                            (list [(a/lit :items) (a/tup (list (a/lit ns) (a/lit nm)))])))
        name (rn/node-name form)]
    (if (has-slash? name)
      (let [tgt (slash-target env name)]
        (if (= :var (first tgt))
          (handle (second tgt) (nth tgt 2))
          (compile-error env (str "var: " name " does not name a beam-lisp var"))))
      (handle (:ns env) name))))

; ── guards ────────────────────────────────────────────────────────────────────
;
; A clause can carry a `:when` guard — a test the BEAM checks BEFORE running
; the clause body, using only side-effect-free operations. Because the BEAM
; evaluates guards specially, a guard is compiled in a RESTRICTED dialect:
; comparisons and type tests become direct `:erlang` calls, `and`/`or`/`not`
; become the short-circuit `andalso`/`orelse`/`not`, and a fixed set of
; predicates (`int?`, `pos?`, `nil?`, `vector?`, …) expand to their guard-safe
; definitions. Anything else is refused, matching what the BEAM allows.

(defn- erl-call
  "The node for a direct Erlang call `:mod.fun(args)` — the building block of
   guard expressions."
  [mod fun args]
  (a/remote mod fun args))

; Immutable compiler-owned datum; public compatibility Var below remains mutable.
(defn- kernel-guard-bifs-literal [] (quote {"="  ( :bif :erlang :== 2)   "==" ( :bif :erlang :== 2)
   "not=" ( :bif :erlang :"/=" 2)
   "<"  ( :bif :erlang :< 2)    ">"  ( :bif :erlang :> 2)
   "<=" ( :bif :erlang :"=<" 2) ">=" ( :bif :erlang :>= 2)
   "+"  ( :bif :erlang :+ 2)    "-"  ( :bif :erlang :- 2)
   "*"  ( :bif :erlang :* 2)    "rem" ( :bif :erlang :rem 2)
   "tuple-size" ( :bif :erlang :tuple_size 1)
   "int?" ( :bif :erlang :is_integer 1)
   "float?" ( :bif :erlang :is_float 1)
   "number?" ( :bif :erlang :is_number 1)
   "string?" ( :bif :erlang :is_binary 1)
   "tuple?" ( :bif :erlang :is_tuple 1)
   "list?" ( :bif :erlang :is_list 1)
   "pid?" ( :bif :erlang :is_pid 1)
   "ref?" ( :bif :erlang :is_reference 1)
   "port?" ( :bif :erlang :is_port 1)
   "fn?" ( :expand :guard_fn 1)
   "nil?" ( :expand :guard_nil 1)
   "some?" ( :expand :guard_some 1)
   "true?" ( :expand :guard_true 1)
   "keyword?" ( :expand :guard_keyword 1)
   "map?" ( :expand :guard_map 1)
   "vector?" ( :expand :guard_vector 1)
   "zero?" ( :expand :guard_zero 1)
   "pos?" ( :expand :guard_pos 1)
   "neg?" ( :expand :guard_neg 1)}))

(def ^:private guard-bifs
  "The guard vocabulary: each allowed name mapped to how it compiles. A
   `[:bif mod fun arity]` entry becomes a direct Erlang call; a
   `[:expand tag arity]` entry expands to a guard-safe expression built by
   guard-special."
  (kernel-guard-bifs-literal))

(defn guard-operator?
  "The canonical restricted guard dialect; these are compiler operators,
   not ordinary variable references or macro calls."
  [name]
  (or (contains? #{"and" "or" "not"} name)
      (contains? (kernel-guard-bifs-literal) name)))

(defn- g-and
  "Strict boolean AND of two guard nodes (the if-chain the normaliser uses
   for quoted `and`)."
  [a b]
  (anf-and2 a b))

(defn- g-or
  "Boolean OR of two guard nodes, as an if-chain (case-in-guard is legal
   Core Erlang)."
  [a b]
  (a/iff a (a/lit true) b))

(defn- g-eq3
  "Strict equality `a =:= b` between guard nodes."
  [a b]
  (a/remote (kernel-mod-erlang-literal) (ec.data.codec/string-to-atom "=:=" ) (list a b)))

(defn- g-ne3
  "Strict inequality `a =/= b` between guard nodes."
  [a b]
  (a/remote (kernel-mod-erlang-literal) (ec.data.codec/string-to-atom "=/=") (list a b)))

(defn- guard-special
  "Expand a guard predicate that no single Erlang BIF captures into a
   guard-safe expression. `tag` names the predicate; `args` are the already-
   compiled argument trees (each predicate takes one)."
  [tag args]
  (let [x (first args)]
    (cond
      (= tag :guard_nil) (erl-call :erlang (ec.data.codec/string-to-atom "=:=") (list x (a/lit nil)))
      (= tag :guard_some) (erl-call :erlang (ec.data.codec/string-to-atom "=/=") (list x (a/lit nil)))
      (= tag :guard_true) (erl-call :erlang (ec.data.codec/string-to-atom "=:=") (list x (a/lit true)))
      ; A guard cannot call the numeric tower, so a decimal is not positive
      ; in a guard; the function forms (`RT.pos?` → `Num.pos?`) agree by being
      ; the same term comparison, and a decimal there dispatches by struct.
      (= tag :guard_zero) (erl-call :erlang :== (list x (a/lit 0)))
      (= tag :guard_pos) (erl-call :erlang :> (list x (a/lit 0)))
      (= tag :guard_neg) (erl-call :erlang :< (list x (a/lit 0)))
      (= tag :guard_keyword)
        ; an atom that is not true/false/nil
        (g-and (erl-call :erlang :is_atom (list x))
               (g-and (g-ne3 x (a/lit true))
                      (g-and (g-ne3 x (a/lit false)) (g-ne3 x (a/lit nil)))))
      (= tag :guard_vector)
        ; a map carrying a :__struct__ of BeamLisp.Vector (left-nested and)
        (g-and (g-and (erl-call :erlang :is_map (list x))
                      (erl-call :erlang :is_map_key (list (a/lit :__struct__) x)))
               (g-eq3 (erl-call :erlang :map_get (list (a/lit :__struct__) x))
                      (a/lit (kernel-mod-vector-literal))))
      (= tag :guard_fn)
        (g-or (erl-call :erlang :is_function (list x))
              (g-and (erl-call :erlang :is_tuple (list x))
                     (g-and (erl-call :erlang :==
                                      (list (erl-call :erlang :tuple_size (list x)) (a/lit 3)))
                            (g-in-list (erl-call :erlang :element (list (a/lit 1) x))
                                       (list (ec.data.codec/string-to-atom "$blfn")
                                             (ec.data.codec/string-to-atom "$remote"))))))
      (= tag :guard_map)
        ; a plain map that is not one of the wrapper structs
        (let [wrapper-atoms (list (kernel-mod-vector-literal)
                                  (kernel-mod-set-literal)
                                  (ec.data.codec/string-to-atom "Elixir.BeamLisp.LazySeq")
                                  (ec.data.codec/string-to-atom "Elixir.BeamLisp.Sorted.SortedSet")
                                  (ec.data.codec/string-to-atom "Elixir.BeamLisp.Atom")
                                  (ec.data.codec/string-to-atom "Elixir.BeamLisp.Volatile")
                                  (ec.data.codec/string-to-atom "Elixir.BeamLisp.Promise")
                                  (ec.data.codec/string-to-atom "Elixir.BeamLisp.Future")
                                  (ec.data.codec/string-to-atom "Elixir.BeamLisp.Reduced"))
              has-struct (erl-call :erlang :is_map_key (list (a/lit :__struct__) x))
              struct-val (erl-call :erlang :map_get (list (a/lit :__struct__) x))
              in-wrappers (g-in-list struct-val wrapper-atoms)]
          (g-and (erl-call :erlang :is_map (list x))
                 (g-or (a/remote (kernel-mod-erlang-literal) :not (list has-struct))
                       (a/remote (kernel-mod-erlang-literal) :not (list in-wrappers)))))
      :else (throw (str "compiler: unknown guard expansion " tag)))))

(defn- g-in-list
  "Membership test `x in [a, b, …]` as a nested =:= if-chain — the guard-safe
   expansion of Elixir's `in` operator."
  [x atoms]
  (if (empty? atoms)
    (a/lit false)
    (a/iff (g-eq3 x (a/lit (first atoms)))
           (a/lit true)
           (g-in-list x (rest atoms)))))

(declare compile-guard)

(defn- guard-vocabulary
  "The guard vocabulary as a human-readable, comma-separated, backtick-quoted
   list — every allowed predicate/operator name, sorted. Named in the
   'not allowed in a guard' error so the reader learns what a guard MAY call
   instead of just what it may not. Matches the genesis `guard_vocabulary`."
  []
  (let [names (lists/sort (apply list (concat (maps/keys (kernel-guard-bifs-literal)) (list "and" "or" "not"))))]
    (reduce (fn [acc n]
              (let [quoted (str "`" n "`")]
                (if (= acc "") quoted (str acc ", " quoted))))
            "" names)))

(defn- compile-guard-list
  "Compile a guard call `(op args...)` into a guard-safe tree.

   `and`/`or`/`not` become the short-circuit `andalso`/`orelse`/`not`; a name
   in the guard vocabulary becomes its BIF call or its expansion; anything
   else is refused, matching the BEAM's rule that a guard calls no user code."
  [items env]
  (let [head (rn/node-form (first items))
        name (rn/node-name head)
        args (rest items)]
    (cond
      (= name "and")
        ; an if-chain, not erlang:andalso/2 (which does not exist — a call to
        ; it in a guard makes the guard silently fail). This is the same
        ; shape the normaliser gives genesis's quoted `:and`.
        (if (empty? args) (a/lit true)
          (reduce (fn [acc a] (g-and acc (compile-guard a env)))
                  (compile-guard (first args) env) (rest args)))
      (= name "or")
        (if (empty? args) (a/lit false)
          (reduce (fn [acc a] (g-or acc (compile-guard a env)))
                  (compile-guard (first args) env) (rest args)))
      (= name "not")
        (do (when-not (= 1 (count args)) (compile-error env "Guard `not` expects 1 argument"))
            (erl-call :erlang :not (list (compile-guard (first args) env))))
      (contains? (kernel-guard-bifs-literal) name)
        (let [entry (get (kernel-guard-bifs-literal) name)
              expected (if (= :bif (first entry)) (nth entry 3) (nth entry 2))
              _ (when-not (= expected (count args))
                  (compile-error env (str "Guard `" name "` expects " expected " argument(s)")))
              arg-nodes (apply list (map (fn [a] (compile-guard a env)) args))]
          (if (= :bif (first entry))
            (erl-call (second entry) (nth entry 2) arg-nodes)
            (guard-special (second entry) arg-nodes)))
      :else
        (compile-error env
          (str "`" name "` is not allowed in a guard. The BEAM evaluates guards without "
               "calling user code, so only side-effect-free tests are permitted: "
               (guard-vocabulary) ". Move the rest into the clause body.")))))

(defn- compile-guard
  "Compile one guard expression into a guard-safe Elixir tree.

   A bound local becomes its variable; a keyword becomes its atom; a number,
   string, or boolean is itself; a list is a guard call (see
   compile-guard-list). A name not bound by the clause head is refused — a
   guard can only see what the head binds."
  [form env]
  (let [f (rn/node-form form)
        tag (rn/node-tag f)]
    (cond
      (= tag :symbol)
        (if (local? env (rn/node-name f))
          (compile-symbol (rn/node-name f) env)
          (compile-error env (str "`" (rn/node-name f) "` is not bound by this clause's pattern")))
      (= tag :keyword) (a/lit (ec.data.codec/string-to-atom (rn/node-name f)))
      (= tag :list) (compile-guard-list (rn/node-items f) env)
      :else (a/lit f))))

(defn- guardable-env
  "Narrow an env so a guard may read ONLY the variables the clause head binds.

   A BEAM guard runs BEFORE the body, so it can see the head's own parameters
   but NOT a destructured name (those are bound by a body prelude that has not
   run yet) nor any outer local. `head-vars` is the list of parameter var-ASTs
   in the clause head; this keeps only the `:locals` entries whose variable is
   one of them, so a guard reading a destructured or unbound name is refused
   with 'not bound by this clause's pattern' instead of leaking an undefined
   variable from generated Elixir. Mirrors the genesis `guardable_env`."
  [env head-vars]
  (let [head-set (into #{} head-vars)]
    (assoc env :locals
           (maps/filter (fn [_name var] (contains? head-set var))
                        (:locals env)))))

(defn- amp-node?
  "Say whether a param node is the `&` marking the start of a rest parameter."
  [pform]
  (and (= :symbol (rn/node-tag (rn/node-form pform)))
       (= "&" (rn/node-name (rn/node-form pform)))))

(defn- split-variadic
  "Split a parameter list at `&` into [fixed-params rest-param-or-nil].

   `[a b]` -> [(a b) nil]; `[a & r]` -> [(a) r]. The rest parameter is the one
   form after `&` (a name or a destructuring pattern)."
  [param-forms]
  (loop [ps param-forms fixed (list)]
    (cond
      (empty? ps) [(reverse fixed) nil]
      (amp-node? (first ps))
        ; exactly one form may follow `&` — a name or one pattern
        (if (and (some? (second ps)) (empty? (rest (rest ps))))
          [(reverse fixed) (second ps)]
          (ec.core.conditions/error (RuntimeError/exception "& in params must be followed by exactly one parameter")))
      :else (recur (rest ps) (cons (first ps) fixed)))))

(defn- check-rest-pattern!
  "Refuse a MAP pattern in rest position.

   The rest is always a positional seq; destructuring it as a map would
   silently bind every key to nil (a seq is not a map) — a footgun, not a
   feature, so refuse loudly like the genesis Elixir compiler did."
  [rest-form]
  (when (= :map (rn/node-tag (rn/node-form rest-form)))
    (ec.core.conditions/error
      (RuntimeError/exception "& rest pattern cannot be a map: the rest is a positional seq; use a vector pattern (& [a b]) or destructure the map as a fixed param"))))

(defn- bind-param
  "Bind one parameter form to a fresh Elixir variable.

   A plain-name parameter binds that name directly and adds no body prelude.
   A destructuring parameter binds a fresh `whole` variable as the actual
   parameter and returns the steps that take it apart (to run at the top of
   the body). Returns {:param var :steps steps :env env}."
  [pform env]
  (if (symbol-pattern? pform)
    (let [name (rn/node-name (rn/node-form pform))
          var (fresh-var name)]
      {:param var :steps (list) :env (put-local env name var)})
    (let [whole-var (fresh-var "whole")
          r (destructure-steps pform (a/var whole-var) env)]
      {:param whole-var :steps (:steps r) :env (:env r)})))

(defn- clause-shape
  "The dispatch shape of a parameter list: [:fixed n] for `n` plain params, or
   [:variadic n] for `n` fixed params followed by an `& rest`. Two clauses with
   the same shape are dispatched together."
  [param-forms]
  (let [sv (split-variadic param-forms)]
    (if (nil? (second sv))
      (list :fixed (count (first sv)))
      (list :variadic (count (first sv))))))

(defn- compile-fn-clause
  "Compile one fn clause (its parameters, body, and self/name environment) into
   an inner `params -> body` Elixir clause node, plus its shape.

   Each parameter becomes an Elixir variable (destructuring ones prefix the
   body with match statements); a trailing `& rest` becomes one more ordinary
   parameter bound to the collected rest list. The body runs in tail position
   with the given recur target. Returns {:shape shape :clause ->node}."
  [param-forms guard body self fn-name nil-rest? base-env]
  (let [sv (split-variadic param-forms)
        fixed-forms (first sv)
        rest-form (second sv)
        ; bind fixed parameters left to right, collecting body-prelude steps
        fixed-built (reduce (fn [acc pform]
                              (let [b (bind-param pform (:env acc))]
                                {:params (cons (:param b) (:params acc))
                                 :steps (concat (:steps acc) (:steps b))
                                 :env (:env b)}))
                            {:params (list) :steps (list) :env base-env}
                            fixed-forms)
        ; a rest parameter is one more Elixir parameter (the collected list).
        ; For a macro (nil-rest?), an empty rest is normalized to nil rather
        ; than `[]`, so the actual parameter is a raw var and a body prelude
        ; binds the rest name to `if raw == [] then nil else raw`.
        rest-built
          (cond
            (nil? rest-form) fixed-built
            (and nil-rest? (symbol-pattern? rest-form))
              (let [rname (rn/node-name (rn/node-form rest-form))
                    raw (fresh-var "rest")
                    rest-var (fresh-var rname)
                    norm (a/iff (a/remote (kernel-mod-erlang-literal) :== (list (a/var raw) (a/empty-list-node)))
                                (a/lit nil)
                                (a/var raw))]
                {:params (cons raw (:params fixed-built))
                 :steps (concat (:steps fixed-built) (list (list rest-var norm)))
                 :env (put-local (:env fixed-built) rname rest-var)})
            ; a COMPOSITE rest pattern `[& [a b :as all]]`: the trailing args
            ; arrive as the actual parameter `raw`. Clojure binds an EXHAUSTED
            ; rest to nil, not `()`, and its variadic recursion relies on the
            ; base case seeing nil (an empty list is truthy, so `(when more …)`
            ; would loop forever). So normalize `raw == [] -> nil` FIRST, then
            ; destructure the pattern against that normalized value — every name
            ; (and an `:as`) binds nil when the rest is exhausted. This mirrors
            ; the genesis `compile_clause` pattern branch.
            (not (symbol-pattern? rest-form))
              (let [raw (fresh-var "rest")
                    rest-var (fresh-var "rest")
                    norm (a/iff (a/remote (kernel-mod-erlang-literal) :== (list (a/var raw) (a/empty-list-node)))
                                (a/lit nil)
                                (a/var raw))
                    _ (check-rest-pattern! rest-form)
                    r (destructure-steps rest-form (a/var rest-var) (:env fixed-built))]
                {:params (cons raw (:params fixed-built))
                 :steps (concat (:steps fixed-built)
                                (cons (list rest-var norm) (:steps r)))
                 :env (:env r)})
            :else
              (let [b (bind-param rest-form (:env fixed-built))]
                {:params (cons (:param b) (:params fixed-built))
                 :steps (concat (:steps fixed-built) (:steps b))
                 :env (:env b)}))
        params (reverse (:params rest-built))
        prelude-steps (:steps rest-built)
        arity (count params)
        ; a named fn binds its own name to self.(self) inside the body
        named-env (if (nil? fn-name)
                    (:env rest-built)
                    (let [self-app (a/app (a/var self) (list (a/var self)))]
                      (put-local (:env rest-built) fn-name self-app)))
        body-env (assoc (dissoc named-env :aot-normal-declaration-token)
                        :recur {:self self :arity arity} :tail true)
        body-node (compile-body body body-env)
        full-body (if (empty? prelude-steps)
                    body-node
                    (nest-lets prelude-steps body-node))
        ; a :when guard is compiled in the restricted guard dialect against the
        ; head's variables; a guard reads only the head's parameter variables
        ; (guardable-env), so a destructured or unbound name in the guard is
        ; refused rather than leaking an undefined variable.
        guard-node (if (nil? guard) nil
                     (compile-guard guard (guardable-env body-env params)))]
    {:shape (clause-shape param-forms)
     :clause (a/clause (apply list (map (fn [p] (a/pvar p)) params)) guard-node full-body)}))

(defn- split-when
  "Split a clause's forms into [guard body] at a leading `:when`.

   `(:when g rest...)` -> [g (rest...) true]; otherwise [nil forms false].
   The flag distinguishes a literal nil guard from the absence of a guard.
   The guard is the test that must hold before the body runs. A DANGLING
   `:when` — one with no guard expression after it — is refused here (rather
   than silently read as a body form) so `(defn f [x] :when)` is a clear
   compile error, not a mysterious runtime one. `env` carries the source
   position for that error."
  [forms env]
  (if (and (not (empty? forms))
           (= :keyword (rn/node-tag (rn/node-form (first forms))))
           (= "when" (rn/node-name (rn/node-form (first forms)))))
    (if (empty? (rest forms))
      (compile-error env "`:when` must be followed by a guard expression")
      (list (server-clause/guard-node (second forms) (rn/node-pos (first forms))) (rest (rest forms)) true))
    (list nil forms false)))

(defn- parse-fn-clauses
  "Pull the clauses out of a (fn ...) form's arguments.

   Two shapes: a single clause written inline `(fn [params] body...)`, or
   several clauses each wrapped in parentheses
   `(fn ([params] :when guard body...) ([params] body...))`. A clause may
   carry a `:when` guard between its parameters and its body. Returns a list
   of {:params param-forms :guard guard-or-nil :body body-forms}. A guarded
   clause with a guard but NO body after it is refused, so
   `(defn f [x] :when (int? x))` is a clear compile error. `env` carries the
   source position for these errors."
  [args env]
  (let [first-arg (rn/node-form (first args))
        check-body (fn [guard body]
                     (when (and (some? guard) (empty? body)) (compile-error env "a guarded clause needs a body after its `:when` guard")))]
    (if (= :vector (rn/node-tag first-arg))
      ; single inline clause
      (let [gb (split-when (rest args) env)]
        (check-body (first gb) (second gb))
        (list {:params (rn/node-items first-arg) :guard (first gb) :body (second gb)
               :guard-index (when (nth gb 2) 2) :body-offset (if (nth gb 2) 3 1)
               :clause-index nil}))
      ; several parenthesised clauses
      (Enum/map (Enum/with_index args)
       (fn [indexed]
             (let [clause (elem indexed 0) clause-form (rn/node-form clause)]
               ; A clause that is not a form means something UPSTREAM built this
               ; defn from values instead of nodes — a macro splicing names, or a
               ; form that was already evaluated. Without this guard the failure
               ; surfaces deep inside node-items as `tuple_to_list("n")`, which
               ; names neither the function nor the clause, and reads like a
               ; reader or compiler bug in files that are innocent.
               (when-not (ec.core.types/tuple? clause-form)
                 (compile-error env (str "defn clause must be a list, got " (pr-str clause-form)
                                        " — the clauses are " (pr-str (map (fn [arg] (rn/node-form arg)) args)))))
               (let [items (rn/node-items clause-form)
                     gb (split-when (rest items) env)]
                 (check-body (first gb) (second gb))
                 {:params (rn/node-items (rn/node-form (first items)))
                  :guard (first gb) :body (second gb)
                  :guard-index (when (nth gb 2) 2) :body-offset (if (nth gb 2) 3 1)
                  :clause-index (elem indexed 1)})))))))

(defn function-layout
  "Canonical fn name/clause grammar with original Reader item roles.
   Clause indexes address forms after the optional name. A nil clause index
   means inline parameters; guard/body indexes address that clause's items."
  [args env]
  (let [first-arg (rn/node-form (first args))
        name (when (= :symbol (rn/node-tag first-arg)) (rn/node-name first-arg))
        forms (if (nil? name) args (rest args))]
    {:name name :inline? (= :vector (rn/node-tag (rn/node-form (first forms))))
     :clauses (parse-fn-clauses forms env)}))

(defn- assemble-fn
  "Assemble compiled clauses into a function value.

   A single fixed-arity clause is just its own self-applied function. Anything
   with more than one arity, or a variadic clause, becomes a `$blfn` tagged
   tuple: `{:\"$blfn\", %{arity => fn}, variadic-or-nil}`, which the runtime
   dispatches on by argument count. Clauses of the same shape are grouped into
   one function with several `->` heads. `self-map` gives the shared self
   variable for each shape (all clauses of a shape recur into the same one)."
  [compiled self-map]
  (let [; group clause -> nodes by shape
        by-shape (reduce (fn [m c]
                           (assoc m (:shape c)
                                    (concat (get m (:shape c) (list)) (list (:clause c)))))
                         {} compiled)
        shapes (distinct (map (fn [c] (:shape c)) compiled))]
    (if (and (= 1 (count shapes))
             (= :fixed (first (first shapes))))
      ; one fixed arity: a bare self-applied fn
      (self-apply (get self-map (first shapes))
                  (a/fnn (apply list (get by-shape (first shapes)))))
      ; multiple arities and/or a variadic: a $blfn dispatch tuple
      (let [fixed-entries
            (apply list
              (map (fn [shape]
                     [(a/lit (second shape))
                      (self-apply (get self-map shape)
                                  (a/fnn (apply list (get by-shape shape))))])
                   (filter (fn [s] (= :fixed (first s))) shapes)))
            variadic-shape (first (filter (fn [s] (= :variadic (first s))) shapes))
            ; the variadic slot is the tuple {min, fn}
            variadic-node (if (nil? variadic-shape)
                            (a/lit nil)
                            (a/tup (list (a/lit (second variadic-shape))
                                         (self-apply (get self-map variadic-shape)
                                                     (a/fnn (apply list (get by-shape variadic-shape)))))))]
        ; the whole value is the tuple {:"$blfn", %{...}, variadic}
        (a/tup (list (a/lit (ec.data.codec/string-to-atom "$blfn"))
                     (a/mapp fixed-entries)
                     variadic-node))))))

(defn- compile-fn
  "Turn a (fn ...) form into a function value.

   Handles all shapes: `(fn [params] body)`, the named `(fn name [params]
   body)`, multi-clause `(fn ([a] ...) ([a b] ...))`, and variadic
   `(fn [a & rest] ...)`. Each distinct arity gets its own inner function; a
   function with more than one arity (or a variadic clause) becomes a `$blfn`
   dispatch tuple the runtime selects on by argument count."
  [args env]
  (compile-fn* args false env))

(defn- compile-fn*
  "The general fn compiler, with an explicit `nil-rest?` flag.

   `nil-rest?` is true only for macro functions, whose trailing `& rest` binds
   to nil (not `[]`) when there are no extra arguments. Ordinary fns keep the
   Clojure `()` empty rest."
  [args nil-rest? env]
  (let [layout (function-layout args env)
        fn-name (:name layout)
        clauses (:clauses layout)
        ; one shared self variable per distinct shape (all clauses of a shape
        ; recur into the same dispatcher)
        shapes (distinct (map (fn [c] (clause-shape (:params c))) clauses))
        self-map (reduce (fn [m s] (assoc m s (fresh-var "fnself"))) {} shapes)
        compiled (apply list
                   (map (fn [c]
                          (compile-fn-clause (:params c) (:guard c) (:body c)
                                             (get self-map (clause-shape (:params c)))
                                             fn-name nil-rest? env))
                        clauses))]
    (assemble-fn compiled self-map)))

; ---- syntax-quote (backtick, ~, ~@, x#) --------------------------------------
;
; A syntax-quote (written with a backtick) is a TEMPLATE for building a form.
; Most of it is data to reproduce as-is, but ~x (unquote) splices in the value
; of x, ~@xs (unquote-splicing) splices in each element of xs, and x# (auto-
; gensym) becomes a fresh unique name, stable within one template. Plain
; symbols resolve in the namespace that WROTE the template and are emitted
; qualified, so a macro can name its own helpers.
;
; `synq` builds the Elixir tree that CONSTRUCTS the templated form at run time,
; threading a gensym map g so repeated x# share one generated name.

(declare synq)

(defn- cons-cell
  "A cons node `[head | tail]` — the list-construction building block."
  [head tail]
  (a/cons-cell head tail))

(defn- gensym-hash?
  "Say whether a template symbol name ends in # (and is longer than one char),
   the auto-gensym marker x#."
  [name]
  (and (> (count name) 1)
       (= "#" (subs name (dec (count name)) (count name)))))

(defn syntax-quote-name
  "Resolve an auto-gensym name x# to a stable generated name within a template.
   Returns [resolved-name new-gensym-map]. A non-gensym name is unchanged. The
   same x# twice yields the same name."
  [name g]
  (if (gensym-hash? name)
    (if (contains? g name)
      (list (get g name) g)
      (let [base (subs name 0 (dec (count name)))
            gen (str base "__" (next-fresh!) "__auto")]
        (list gen (assoc g name gen))))
    (list name g)))

(defn- owner-ns
  "The namespace a var visible from ns actually lives in: ns itself when it is
   defined there, otherwise the namespace that referred it in."
  [ns name]
  (if (BeamLisp.Env/local_var? ns name)
    ns
    (or (BeamLisp.Env/refer_source ns name)
        (when (BeamLisp.Env/local_var? "core" name) "core")
        (when (BeamLisp.Env/local_var? "sugar" name) "sugar")
        ns)))

(defn syntax-quote-literal-name?
 "Names whose original syntax-quote spelling is independent of namespace lookup."
 [name]
 (or (has-slash? name) (gensym-hash? name)
     (and (> (count name) 6) (= "__auto" (subs name (- (count name) 6) (count name))))
     (and (> (count name) 3) (= "__c" (subs name (- (count name) 3) (count name))))
     (contains? (kernel-special-forms-literal) name)))

(defn- qualify-synq
  "Resolve a plain template symbol to the name it should expand to. A name with
   a slash, an auto-gensym, a special form, a template local, or a macro stays
   bare. A var the writing namespace defines or refers is qualified with the
   namespace that OWNS it. Anything else stays bare."
  [name env]
  (cond
    (syntax-quote-literal-name? name) name
    (local? env name) name
    ;; Contextual elaboration owns template spellings and selected references.
    ;; Even a data symbol must never discover authority through mutable Env,
    ;; staged macro lookup, namespace loading, or per-env materialization.
    (maps/is_key :contextual-bindings env) name
    (macro? env name) name
    :else
      (let [ns (:ns env)
            ; `peek`: resolving a syntax-quote name at COMPILE time must not
            ; materialize a `^:per-env` value — only test whether it binds.
            r (BeamLisp.Env/peek ns name)]
        (if (and (ec.core.types/tuple? r) (= :ok (ec.core.collections.tuple/element-at-1 1 r)))
          (let [owner (owner-ns ns name)]
            (str (if (= owner "core") "clojure.core" owner) "/" name))
          name))))

(defn- unquote-form?
  "Say whether a form is (unquote x), a ~x splice point."
  [form]
  (let [f (rn/node-form form)]
    (and (= :list (rn/node-tag f))
         (let [items (rn/node-items f)]
           (and (not (empty? items))
                (= :symbol (rn/node-tag (rn/node-form (first items))))
                (= "unquote" (rn/node-name (rn/node-form (first items)))))))))

(defn- splice-form?
  "Say whether a form is (unquote-splicing x), a ~@x splice point."
  [form]
  (let [f (rn/node-form form)]
    (and (= :list (rn/node-tag f))
         (let [items (rn/node-items f)]
           (and (not (empty? items))
                (= :symbol (rn/node-tag (rn/node-form (first items))))
                (= "unquote-splicing" (rn/node-name (rn/node-form (first items)))))))))

(defn- synq-list
  "Build the constructor for a template list's items, right to left. Each
   ordinary item is consed onto the growing tail; a ~@xs item splices its whole
   sequence with BeamLisp.Ns.Rt.splice. Returns [node new-gensym-map]."
  [items env g]
  (reduce (fn [acc item]
            (let [built-node (first acc)
                  gacc (second acc)]
              (if (splice-form? item)
                (let [x (second (rn/node-items (rn/node-form item)))]
                  (list (a/remote (kernel-mod-rt-literal) :splice
                                  (list (compile-node x (notail env)) built-node))
                        gacc))
                (let [r (synq item env gacc)]
                  (list (cons-cell (first r) built-node) (second r))))))
          (list (a/empty-list-node) g)
          (reverse items)))

(defn- nested-synq-form?
  "Say whether a template form is itself a `(syntax-quote inner)` — a backtick
   nested inside the enclosing backtick."
  [form]
  (let [f (rn/node-form form)]
    (and (= :list (rn/node-tag f))
         (let [items (rn/node-items f)]
           (and (not (empty? items))
                (= :symbol (rn/node-tag (rn/node-form (first items))))
                (= "syntax-quote" (rn/node-name (rn/node-form (first items)))))))))

(defn syntax-quote-role
 "The original quotation grammar, shared with contextual Source projection.
  This classifies data only; selected binding lookup stays with the expander."
 [form]
 (cond (unquote-form? form) :unquote
       (splice-form? form) :splice
       (nested-synq-form? form) :nested
       :else (rn/node-tag (rn/node-form form))))

(defn- synq
  "Build the bl-ANF node that constructs one templated form at run time.
   Returns [node new-gensym-map]."
  [form env g]
  (let [f (rn/node-form form)
        tag (syntax-quote-role form)]
    (cond
      (= :unquote tag)
        (list (compile-node (second (rn/node-items f)) (notail env)) g)
      ; a bare ~@x outside any list/vector template: refused (splicing makes
      ; sense only as a list item — synq-list's splice-form? branch). The
      ; genesis Elixir compiler raised this; the port dropped it.
      (= :splice tag)
        (ec.core.conditions/error
          (RuntimeError/exception "~@ is only valid inside a syntax-quoted list or vector"))
      ; a NESTED syntax-quote gets its OWN fresh gensym map: its `x#` symbols
      ; must be independent of the enclosing template's, so two sibling nested
      ; backticks each holding `x#` produce DIFFERENT generated names. The
      ; enclosing map `g` is threaded on unchanged. Mirrors the genesis
      ; nested-`syntax-quote` clause in synq_data.
      (= :nested tag)
        (let [inner (second (rn/node-items f))
              inner-r (synq inner env {})
              inner-node (first inner-r)
              sq-sym (a/lit (rn/->tuple (list :symbol "syntax-quote")))]
          (list (cons-cell sq-sym (cons-cell inner-node (a/empty-list-node))) g))
      (= tag :list)
        (synq-list (rn/node-items f) env g)
      (= tag :vector)
        (let [r (synq-list (rn/node-items f) env g)]
          (list (a/remote (kernel-mod-vector-literal) :new (list (first r))) (second r)))
      (= tag :map)
        (let [built (reduce (fn [acc pair]
                              (let [k (kv-key pair) v (kv-val pair)
                                    rk (synq k env (second acc))
                                    rv (synq v env (second rk))]
                                (list (cons [(first rk) (first rv)]
                                            (first acc))
                                      (second rv))))
                            (list (list) g)
                            (rn/node-items f))]
          (list (a/mapp (apply list (reverse (first built)))) (second built)))
      (= tag :symbol)
        (let [rg (syntax-quote-name (rn/node-name f) g)
              resolved (first rg)
              g2 (second rg)]
          (list (a/lit (rn/->tuple (list :symbol (qualify-synq resolved env)))) g2))
      (= tag :keyword)
        (list (a/lit (ec.data.codec/string-to-atom (rn/node-name f))) g)
      :else (list (a/lit f) g))))

(defn- compile-syntax-quote
  "Compile a (syntax-quote form) into the node that builds the templated form."
  [form env]
  (first (synq form env {})))

; ---- def and defn (var linking) ----------------------------------------------

;
; `(def x value)` records a namespace variable. `(defn name [params] body)`
; records a FUNCTION variable, but not as a closure — it emits real Elixir
; `def name(params), do: body` clauses into a per-namespace module, so a call
; to it is a direct BEAM function call (fast), and a self-call recurs by name
; (tail-call-optimized). `BeamLisp.Link.defvar` installs those clauses and
; regenerates the namespace module; the compiler's job is to build the clause
; data it takes.

; ---- dispatch and objects ----------------------------------------------------
;
; Multimethods, protocols, records, and types. These mostly hand work to
; runtime modules (BeamLisp.Multi for dispatch, BeamLisp.Record for structs):
; the compiler builds the DECLARATION, the runtime does the installation. That
; keeps the compiler small and the object system's behavior in one place.

(defn- multi-var-target
  "Resolve a protocol/multimethod name to the [ns name] where it lives.

   A bare name resolves to the namespace that defines or referred it; a
   qualified `alias/name` resolves through the alias. This is how
   `(extend-type T Proto ...)` finds the protocol var even when it was referred
   in from another namespace."
  [env name]
  (if (:contextual-bindings env)
   (if (has-slash? name)
    (let [[prefix var] (split-slash name)] (list (if (= "clojure.core" prefix) "core" prefix) var))
    (list (:ns env) name))
  (if (has-slash? name)
    (let [[prefix var] (split-slash name)
          target (or (BeamLisp.Env/alias_target (:ns env) prefix)
                     (if (= "clojure.core" prefix) "core" prefix))]
      (list target var))
    (if (BeamLisp.Env/local_var? (:ns env) name)
      (list (:ns env) name)
      (list (or (BeamLisp.Env/refer_source (:ns env) name) (:ns env)) name)))))

(defn- type-tag
  "The dispatch tag for a type in an `extend-type`/`defrecord` protocol block.

   A keyword tag (`:circle`) is its atom. A symbol naming a record or deftype
   module resolves to that module; any other symbol becomes a plain type tag
   (its atom)."
  [form env]
  (let [f (rn/node-form form)]
    (cond
      (= :keyword (rn/node-tag f)) (ec.data.codec/string-to-atom (rn/node-name f))
      (= :symbol (rn/node-tag f))
        (let [name (rn/node-name f)
              ; `peek`: resolving a type-tag symbol at COMPILE time must not
              ; materialize a per-env value. A descriptor is not an atom module.
              target (multi-var-target env name)
              declaration (BeamLisp.Env/lookup (tuple :class-declaration (first target) (second target)))
              descriptor (when (and (tuple? declaration) (= :ok (elem declaration 0))) (elem declaration 1))
              declared? (when descriptor (BeamLisp.Record/declaration_kind descriptor (first target) (second target)))
              r (BeamLisp.Env/peek (:ns env) name)
              bound-class (when (and (ec.core.types/tuple? r) (= :ok (ec.core.collections.tuple/element-at-1 1 r))
                                     (ec.core.types/atom? (ec.core.collections.tuple/element-at-1 2 r))
                                     (not (nil? (ec.core.collections.tuple/element-at-1 2 r)))
                                     (or (BeamLisp.Record/record_module? (ec.core.collections.tuple/element-at-1 2 r))
                                         (BeamLisp.Record/deftype_module? (ec.core.collections.tuple/element-at-1 2 r))))
                            (ec.core.collections.tuple/element-at-1 2 r))]
          ;; Only a later explicit binding to ANOTHER class module wins over
          ;; prelink metadata. A nil/non-class binding (e.g. the SDK
          ;; constructor view's nil mask) must not demote a declared type to
          ;; its bare symbol atom: dispatch keys on the record module, so a
          ;; bare-atom tag silently registers every impl under a dead key.
          (cond
            (and declared? (or (nil? bound-class) (= (:name descriptor) bound-class))) (:name descriptor)
            bound-class bound-class
            :else (ec.data.codec/string-to-atom name)))
      :else (compile-error env "expected a type tag (keyword) or struct module"))))

(defn- protocol-impl
  "Compile one `(method-name [args] body...)` implementation into a
   {method-name-string, fn-ast} tuple for a protocol's method map."
  [form env]
  (let [f (rn/node-form form)
        items (rn/node-items f)
        m (rn/node-name (rn/node-form (first items)))]
    (ec.core.collections.tuple/from-list
      (list m (compile-fn (apply list (parse-fn-clauses-as-args (rest items))) env)))))

(defn- protocol-impl-pair
  "protocol-impl's result as an a/mapp pair: [(a/lit name) fn-node]."
  [form env]
  (let [p (protocol-impl form env)]
    [(a/lit (first (ec.core.collections.tuple/to-list p)))
   (second (ec.core.collections.tuple/to-list p))]))

(defn- impls-map
  "The method-implementations map node for a group of (name [args] body) forms."
  [method-forms env]
  (a/mapp (apply list (map (fn [mf] (protocol-impl-pair mf env)) method-forms))))

(defn- parse-fn-clauses-as-args
  "Wrap a method body (a single `[params] body...` clause) as the argument list
   the fn compiler expects."
  [clause-items]
  clause-items)

(defn- with-doc-meta
  "Wrap a definition's AST so a leading docstring is written as var metadata
   AFTER the definition runs, mirroring `compile-defn*`:
   `value = <define>; Env.put_meta(ns, name, %{doc: …}); value`.

   `doc` nil (no docstring) returns the bare define-AST unchanged — a var with
   no metadata stays metadata-free, exactly as genesis does for a plain
   defprotocol/defmulti. This is what makes a protocol/multimethod docstring
   retrievable via the same `Env.meta`/doc resolution as a `defn` docstring."
  [define-node doc ns name]
  (if (nil? doc)
    define-node
    (a/lett "value" define-node
            (a/doo (list (a/remote (kernel-mod-env-literal) :put_meta
                                   (list (a/lit ns) (a/lit name)
                                         (a/mapp (list (list (a/lit :doc) (a/lit doc))))))
                         (a/var "value"))))))

(defn- compile-defmulti
  "Compile (defmulti name dispatch-fn) — or (defmulti name docstring dispatch-fn)
   — into a Multi.define_multi call, storing a leading docstring as var metadata.

   `more` is everything after the name: either `(dispatch)` or
   `(docstring dispatch)`. A leading string is the docstring (Clojure allows a
   docstring between the multimethod name and its dispatch fn); it is peeled
   off, the dispatch fn is compiled, and the docstring is recorded via
   `with-doc-meta`."
  [name-form more env]
  (let [name (rn/node-name (rn/node-form name-form))
        _ (warn-special-name! "defmulti" name env)
        has-doc (and (> (count more) 1)
                     (ec.core.types/binary? (rn/node-form (first more))))
        doc (when has-doc (rn/node-form (first more)))
        dispatch (if has-doc (second more) (first more))
        define-node (a/remote (kernel-mod-multi-literal) :define_multi
                              (list (a/lit (:ns env)) (a/lit name)
                                    (compile-node dispatch (notail env))))]
    (with-doc-meta define-node doc (:ns env) name)))

(defn- compile-defmethod
  "Compile (defmethod name dispatch-val [params] body...) into a
   Multi.add_method call. The method body is compiled as an ordinary fn."
  [name-form dispatch-val rest-forms env]
  (let [name (rn/node-name (rn/node-form name-form))
        tgt (multi-var-target env name)]
    (a/remote (kernel-mod-multi-literal) :add_method
              (list (a/lit (first tgt)) (a/lit (second tgt))
                    (compile-node dispatch-val (notail env))
                    (compile-fn (apply list rest-forms) env)))))

(defn- compile-defprotocol
  "Compile (defprotocol Name (method [args])...) into a Multi.define_protocol
   call listing the method names."
  [name-form method-forms env]
  (let [name (rn/node-name (rn/node-form name-form))
        ; a leading string between the name and the first method is a
        ; docstring: capture it, drop it from the method list, and store it as
        ; var metadata so `(doc Proto)` / `Env.meta` resolve it like a defn.
        has-doc (and (not (empty? method-forms))
                     (ec.core.types/binary? (rn/node-form (first method-forms))))
        doc (when has-doc (rn/node-form (first method-forms)))
        methods (if has-doc (rest method-forms) method-forms)
        method-names (apply list
                       (map (fn [mf]
                              (rn/node-name (rn/node-form (first (rn/node-items (rn/node-form mf))))))
                            methods))
        define-node (a/remote (kernel-mod-multi-literal) :define_protocol
                              (list (a/lit (:ns env)) (a/lit name) (a/lit method-names)))]
    (with-doc-meta define-node doc (:ns env) name)))

(defn- compile-extend-type
  "Compile (extend-type Type Protocol (method [args] body)...) into a
   Multi.extend_type call installing the method map for the type's tag."
  [type-form protocol-form method-forms env]
  (let [protocol (rn/node-name (rn/node-form protocol-form))
        tgt (multi-var-target env protocol)
        tag (type-tag type-form env)
        impls (impls-map method-forms env)]
    (a/remote (kernel-mod-multi-literal) :extend_type
              (list (a/lit (first tgt)) (a/lit (second tgt)) (a/lit tag) impls))))

(defn- compile-satisfies?
  "Compile (satisfies? Protocol value) into a Multi.satisfies? call."
  [protocol-form value-form env]
  (let [tgt (multi-var-target env (rn/node-name (rn/node-form protocol-form)))]
    (a/remote (kernel-mod-multi-literal) :satisfies?
              (list (a/lit (first tgt)) (a/lit (second tgt))
                    (compile-node value-form (notail env))))))

(defn- compile-extend-protocol
  "Compile (extend-protocol Protocol Type (method...)... Type2 (method...)...)
   into one Multi.extend_type call per type.

   The forms after the protocol alternate a TYPE (a keyword or symbol) and its
   method implementations (lists). Types are collected with the methods that
   follow each, and each group becomes an extend_type call."
  [protocol-form forms env]
  (let [protocol (rn/node-name (rn/node-form protocol-form))
        tgt (multi-var-target env protocol)
        ; walk the forms, grouping each type with the method-lists after it
        grouped (reduce (fn [acc mf]
                          (let [f (rn/node-form mf)]
                            (if (= :list (rn/node-tag f))
                              ; a method form: add to the current group
                              {:groups (:groups acc)
                               :type (:type acc)
                               :methods (concat (:methods acc) (list mf))}
                              ; a type form: close the previous group, start new
                              {:groups (if (nil? (:type acc))
                                         (:groups acc)
                                         (concat (:groups acc)
                                                 (list (list (:type acc) (:methods acc)))))
                               :type mf
                               :methods (list)})))
                        {:groups (list) :type nil :methods (list)}
                        forms)
        all-groups (if (nil? (:type grouped))
                     (:groups grouped)
                     (concat (:groups grouped)
                             (list (list (:type grouped) (:methods grouped)))))
        calls (apply list
                (map (fn [grp]
                       (let [type-form (first grp)
                             method-forms (second grp)
                             tag (type-tag type-form env)
                             impls (impls-map method-forms env)]
                         (a/remote (kernel-mod-multi-literal) :extend_type
                                   (list (a/lit (first tgt)) (a/lit (second tgt))
                                         (a/lit tag) impls))))
                     all-groups))]
    ; a single call is itself; several become a do block
    (if (= 1 (count calls))
      (first calls)
      (a/doo calls))))

(defn- group-proto-forms
  "Group protocol/method forms: each protocol symbol followed by its method
   lists. Returns a list of [protocol-form method-forms].

   Shared by reify (protocol Proto (m [args]...)...) and the extend-protocol
   grouping: a list is a method, anything else starts a new protocol group."
  [forms]
  (let [grouped (reduce (fn [acc mf]
                          (let [f (rn/node-form mf)]
                            (if (= :list (rn/node-tag f))
                              {:groups (:groups acc) :type (:type acc)
                               :methods (concat (:methods acc) (list mf))}
                              {:groups (if (nil? (:type acc)) (:groups acc)
                                         (concat (:groups acc) (list (list (:type acc) (:methods acc)))))
                               :type mf :methods (list)})))
                        {:groups (list) :type nil :methods (list)}
                        forms)]
    (if (nil? (:type grouped))
      (:groups grouped)
      (concat (:groups grouped) (list (list (:type grouped) (:methods grouped)))))))

(defn- compile-defnative
  "Compile (defnative \"crate\" (fn-name arity)...) into a vm.native/declare call.

   Declares that a set of functions in the current namespace are implemented by
   a native (Rust NIF) crate. The declaration lives in beam-lisp; the crate is
   the substrate. `signatures` is a list of {name, arity} tuples."
  [crate-form sig-forms env]
  ; a NIF is arbitrary host code entering the VM; INSTALLING one is a capability
  ; a restricted env must not hold. Only `:global`-capability code (caps = :all)
  ; may declare native functions — matching the genesis defnative gate. The
  ; the declaration policy is beam-lisp (vm.native); this gate is the language path.
  (when-not (= (BeamLisp.Env/caps) :all) (compile-error env
      (str "defnative is not available in a capability-restricted environment: "
           "a NIF is substrate, and only `:global`-capability code installs substrate")))
  (let [crate (rn/node-form crate-form)
        signatures (apply list
                     (map (fn [sf]
                            ; each signature must be (fn-name arity) — a
                            ; two-element list with a symbol name and an
                            ; integer arity. Anything else is a malformed
                            ; declaration; refuse it loudly instead of
                            ; crashing deep inside node accessors (genesis
                            ; raised this; the port dropped it).
                            (let [sf-form (rn/node-form sf)]
                              (if (and (= :list (rn/node-tag sf-form))
                                       (ec.core.compare/= 2 (count (rn/node-items sf-form)))
                                       (= :symbol (rn/node-tag (rn/node-form (first (rn/node-items sf-form)))))
                                       (ec.core.types/integer? (rn/node-form (second (rn/node-items sf-form)))))
                                (ec.core.collections.tuple/from-list
                                  (list (rn/node-name (rn/node-form (first (rn/node-items sf-form))))
                                        (rn/node-form (second (rn/node-items sf-form)))))
                                (ec.core.conditions/error
                                  (RuntimeError/exception
                                    (str "defnative: expected (fn-name arity), got "
                                         (pr-str (rn/form sf))))))))
                          sig-forms))]
    (a/doo (list
             (a/remote (kernel-mod-loader-literal) :ensure_loaded (list (a/lit "vm.native")))
             (anf-invoke (a/global-exact "vm.native" "declare")
                         (list (a/lit (:ns env)) (a/lit crate) (a/lit signatures)))))))

(defn- compile-reify
  "Compile (reify Protocol (method [args] body)... ) into an anonymous object.

   Makes a fresh unique tag with `make_ref()`, extends each named protocol for
   that tag with its method implementations, and returns the tagged object
   `{:bl_reify, tag, {}}` — a value that satisfies those protocols without a
   named type."
  [forms env]
  (let [groups (group-proto-forms forms)
        tag-var "tag"
        extends (map (fn [grp]
                       (let [proto (rn/node-name (rn/node-form (first grp)))
                             tgt (multi-var-target env proto)
                             method-forms (second grp)
                             impls (impls-map method-forms env)]
                         (a/remote (kernel-mod-multi-literal) :extend_type
                                   (list (a/lit (first tgt)) (a/lit (second tgt))
                                         (a/var tag-var) impls))))
                     groups)
        ; the reified value: {:bl_reify, tag, {}}
        reified (a/tup (list (a/lit :bl_reify) (a/var tag-var) (a/tup (list))))]
    ; tag = make_ref(); extends...; reified
    (a/lett tag-var (a/remote (kernel-mod-erlang-literal) :make_ref (list))
            (a/doo (apply list (concat extends (list reified)))))))

(defn- record-field-names
  "The field names of a record/deftype field vector, as strings."
  [fields-form]
  (apply list (map (fn [it] (rn/node-name (rn/node-form it)))
                   (rn/node-items (rn/node-form fields-form)))))

(defn- record-protocol-extends
  "Compile a record's inline protocol blocks into `Multi.extend_type` calls.

   In `(defrecord Rect [w h] Shape (area [s] ...) (perim [s] ...))` the trailing
   forms are a FLAT list that alternates a protocol NAME (a bare symbol) with
   the method implementations that follow it (each a `(name [args] body)`
   list), and a record may implement several protocols in a row. This groups
   the forms — every bare symbol starts a new protocol group, every list is a
   method of the group in progress — then emits one
   `BeamLisp.Multi.extend_type(pns, pname, mod, impls)` per protocol, where the
   dispatch tag is the record's own module `mod-var`. Mirrors the standalone
   `extend-type`, so a record implements a protocol exactly as an external
   `(extend-type Rect Shape ...)` would.

   `proto-forms` is the trailing form list; `mod-var` is the record module
   variable; `env` is the compile environment."
  [proto-forms mod-var env]
  ; fold the flat list into groups: [[proto-form (method-form ...)] ...]
  (let [grouped (reduce
                  (fn [acc pf]
                    (let [f (rn/node-form pf)]
                      (if (= :list (rn/node-tag f))
                        ; a method list: append to the group in progress (the last one)
                        (if (empty? acc)
                          acc  ; a leading method with no protocol — ignore (malformed)
                          (let [last-group (last acc)
                                init-groups (into [] (take (dec (count acc)) acc))]
                            (conj init-groups
                                  (list (first last-group)
                                        (concat (second last-group) (list pf))))))
                        ; a protocol name: start a new group
                        (conj (into [] acc) (list pf (list))))))
                  [] proto-forms)]
    (map (fn [group]
           (let [proto-form (first group)
                 method-forms (second group)
                 protocol (rn/node-name (rn/node-form proto-form))
                 tgt (multi-var-target env protocol)
                 impls (impls-map method-forms env)]
             (a/remote (kernel-mod-multi-literal) :extend_type
                       (list (a/lit (first tgt)) (a/lit (second tgt))
                             (a/var mod-var) impls))))
         grouped)))

(defn- class-source
 ([name-form fields-form proto-forms kind env]
  (class-source name-form fields-form proto-forms kind env nil))
 ([name-form fields-form proto-forms kind env module]
 ;; Ordinary publication, compiler prelinking and inert Source discovery share
 ;; this one class header and the original native descriptor producer.
 (when-not (and (= :symbol (rn/node-tag (rn/node-form name-form)))
                (= :vector (rn/node-tag (rn/node-form fields-form)))
                (every? #(= :symbol (rn/node-tag (rn/node-form %)))
                        (rn/node-items (rn/node-form fields-form))))
  (compile-error env "Class declaration requires a symbol name and a vector of field symbols"))
 (let [name (rn/node-name (rn/node-form name-form))
       fields (record-field-names fields-form)
       descriptor (if module
                    (BeamLisp.Record/declaration_descriptor (:ns env) name kind fields module)
                    (BeamLisp.Record/declaration_descriptor (:ns env) name kind fields))
       metadata (var-meta-map nil false (name-author-meta name-form))
       bindings (concat (list {:name (symbol name) :role :type}
                              {:name (symbol (str "->" name)) :role :positional-constructor})
                         (if (= :record kind)
                          (list {:name (symbol (str "map->" name)) :role :map-constructor}) (list)))]
  {:kind (if (= :record kind) "defrecord" "deftype")
   :name (rn/node-form name-form) :fields fields :metadata metadata
   :visibility (metadata-visibility metadata) :descriptor descriptor
   :bindings (apply list bindings) :protocol-forms (or proto-forms (list))})))

(defn- class-initialization-plan [source env]
 ;; Class publication, constructor values and inline extensions have one owner.
 ;; Namespace and lexical projections differ only in where those values bind.
 (let [mod-var "mod"
       bindings (map (fn [binding]
                       (assoc binding :node
                        (case (:role binding)
                         :type (a/var mod-var)
                         :positional-constructor (a/remote (kernel-mod-record-literal) :positional_ctor (list (a/var mod-var)))
                         :map-constructor (a/remote (kernel-mod-record-literal) :map_ctor (list (a/var mod-var))))))
                     (:bindings source))]
  {:namespace (:ns env) :module-variable mod-var :bindings bindings
   :publication (a/remote (kernel-mod-record-literal) :publish_declaration! (list (a/lit (:descriptor source))))
   :extensions (record-protocol-extends (:protocol-forms source) mod-var env)}))

(defn- class-namespace-node [plan]
 (let [mod-var (:module-variable plan)
       interns (map (fn [binding]
                      (a/remote (kernel-mod-env-literal) :intern
                       (list (a/lit (:namespace plan)) (a/lit (str (:name binding))) (:node binding))))
                    (:bindings plan))]
  (a/lett mod-var (:publication plan)
   (a/doo (apply list (concat interns (:extensions plan) (list (a/var mod-var))))))))

(defn- class-lexical-node [plan]
 ;; Build every constructor once before inline protocol registration, preserving
 ;; ordinary class order. The tuple is a lexical value, never a registry or Var.
 (let [frame "__class_bindings__"]
  (a/lett (:module-variable plan) (:publication plan)
   (a/lett frame (a/tup (map :node (:bindings plan)))
    (a/doo (apply list (concat (:extensions plan) (list (a/var frame)))))))))

(defn- compile-class-source [source env]
 (class-namespace-node (class-initialization-plan source env)))

(defn- compile-defrecord [name-form fields-form proto-forms kind env]
 (compile-class-source (class-source name-form fields-form proto-forms kind env) env))

; ---- defserver (real gen_server) ---------------------------------------------
;
; (defserver name (init [arg] body) (handle-call PAT [from state] body) ...)
(defn- server-constructor-node [shape]
 (let [tag (elem shape 0) arities (elem shape 1)
       fixed (a/mapp (Enum/map arities
               (fn [arity]
                (let [names (Enum/map (lists/seq 1 arity) (fn [_] (fresh-var "return")))
                      body (if (= 0 arity) (a/lit tag)
                             (a/tup (cons (a/lit tag) (Enum/map names (fn [name] (a/var name))))))]
                 (list (a/lit arity)
                       (a/fnn (list (a/clause (Enum/map names (fn [name] (a/pvar name))) nil body))))))))]
  (assoc (a/tup (list (a/lit :"$blfn") fixed (a/lit nil)))
         :ann {:server-return-constructor shape})))

(defn- server-body
  "Compile callbacks against the shared pure return-constructor model.
   Ordinary calls emit tuples; first-class captures remain Source-owned lambdas."
  [forms env]
  (let [shapes (BeamLisp.Server/return_constructor_shapes)
        ret-env (Enum/reduce (Map/to_list shapes) env
                  (fn [entry e] (put-local e (elem entry 0) (server-constructor-node (elem entry 1)))))]
    (compile-body forms ret-env)))

(defn- server-defn-clause [fname params guard body]
  {:op :defn-clause :fname fname
   :params (apply list (map (fn [p] {:pop :pvar :name p}) params))
   :guard guard :body body :ann {}})

(defn- server-input-pattern-vars [pattern]
  (case (:pop pattern)
    :pvar (if (= "_" (:name pattern)) (list) (list (:name pattern)))
    :ptuple (Enum/flat_map (:elems pattern) (fn [child] (server-input-pattern-vars child)))
    :pcons (concat (server-input-pattern-vars (:head pattern))
                   (server-input-pattern-vars (:tail pattern)))
    :palias (concat (server-input-pattern-vars (:a pattern))
                    (server-input-pattern-vars (:b pattern)))
    :pmap (Enum/flat_map (:pairs pattern) (fn [pair] (server-input-pattern-vars (second pair))))
    :pstruct (Enum/flat_map (:fields pattern) (fn [pair] (server-input-pattern-vars (second pair))))
    (list)))

(defn- server-input-check [module fname params guard]
  (let [names (Enum/sort (Enum/uniq (Enum/flat_map params (fn [pattern] (server-input-pattern-vars pattern)))))
        bindings (a/mapp (Enum/map names (fn [name] (list (a/lit name) (a/var name)))))
        check (a/remote :Elixir.BeamLisp.Env :check_server_inputs!
                       (list (a/lit module) (a/lit (list fname params guard)) bindings))]
    ;; Ordinary unmanaged development never loads an SDK dependency merely to
    ;; call a callback. Managed source entry was authenticated by Env already;
    ;; its private origin prevents clearing public G to bypass this boundary.
    (a/iff (a/remote :erlang :==
                    (list (a/remote :Elixir.Process :get (list (a/lit :bl_generation)))
                          (a/lit nil)))
           (a/lit :ok) check)))

(defn server-execution-target?
  "Canonical native actor-entry target emitted by this compiler. Recognition
   is analysis data only; class, operands and body still require exact checks."
  [module function]
  (and (= (kernel-mod-execution-literal) module) (= :invoke-actor! function)))

(defn- server-execution-body [module fname params guard body]
  ;; Observers remain observers. Init/terminate preserve their exact ownership
  ;; and cleanup ABI; input certificates cover declared dispatch bodies only.
  (let [body (if (contains? #{:handle_call :handle_cast :handle_info :handle_continue} fname)
               (a/doo (list (server-input-check module fname params guard) body)) body)]
    (if (contains? #{:init :handle_call :handle_cast :handle_info :handle_continue :terminate} fname)
      (a/remote (kernel-mod-execution-literal) :invoke-actor!
        (list (a/lit module) (a/lit fname) (a/fnn (list (a/clause (list) nil body)))))
      body)))

(defn- server-clause-defs
  "Compile one callback clause directly to canonical :defn-clause maps."
  [clause fname shape env module]
  (let [items (rn/node-items (rn/node-form clause)) rest-forms (rest items)]
    (if (= shape :vector)
      (let [params (rn/node-items (rn/node-form (first rest-forms))) body (rest rest-forms)
            built (reduce (fn [acc pform]
                            (let [b (bind-param pform (:env acc))]
                              {:params (cons (:param b) (:params acc))
                               :steps (concat (:steps acc) (:steps b)) :env (:env b)}))
                          {:params (list) :steps (list) :env env} params)
            head-vars (reverse (:params built)) init? (= fname :init)
            conveyed-var (fresh-var "bl_init_arg")
            entry-params (apply list (map (fn [p] {:pop :pvar :name p}) head-vars))
            inner-body (server-execution-body module fname entry-params nil
                         (nest-lets (:steps built) (server-body body (:env built))))
            with-unwrap (cond
                          (not init?) inner-body
                          (empty? head-vars) (a/doo (list (a/remote (kernel-mod-server-literal) :bind_init (list (a/var conveyed-var))) inner-body))
                          :else (a/lett (first head-vars) (a/remote (kernel-mod-server-literal) :bind_init (list (a/var conveyed-var))) inner-body))
            def-head-vars (if init? (list conveyed-var) head-vars)]
        (list (server-defn-clause fname def-head-vars nil with-unwrap)))
      (let [pat-form (first rest-forms)
            parsed (server-clause/read-tail (rest rest-forms))
            params-form (:params parsed) body (:body parsed)
            _ (when-not (= (count (rn/node-items params-form)) (if (= fname :handle_call) 2 1))
                (compile-error env "Server callback has the wrong parameter count"))
            pr (compile-pattern pat-form env) pats (first pr) msg-env (second pr)
            built (reduce (fn [acc pform]
                            (let [b (bind-param pform (:env acc))]
                              {:params (cons (:param b) (:params acc))
                               :steps (concat (:steps acc) (:steps b)) :env (:env b)}))
                          {:params (list) :steps (list) :env msg-env}
                          (rn/node-items (rn/node-form params-form)))
            head-vars (reverse (:params built))
            guard-env (guardable-env (:env built) (concat (maps/values (:locals msg-env)) head-vars))
            guard-node (when (:guarded? parsed) (compile-guard (:guard parsed) guard-env))
            body-node (nest-lets (:steps built) (server-body body (:env built)))]
        (map (fn [pat]
               (let [params (cons pat (apply list (map (fn [p] {:pop :pvar :name p}) head-vars)))]
                (with-ann {:op :defn-clause :fname fname :params params
                 :guard guard-node :body (server-execution-body module fname params guard-node body-node) :ann {}}
                 (rn/node-pos clause) (:file env)))) pats)))))

(defn- server-contract-defs
  "Reuse compiled clause heads/guards for admission. Only the bodies change;
   there is no source parser, pattern interpreter or business execution here."
  [grouped]
  (let [kinds (list [:call :handle_call :__bl_accept_call__ (list "_message" "_sender" "_state")]
                    [:cast :handle_cast :__bl_accept_cast__ (list "_message" "_state")]
                    [:info :handle_info :__bl_accept_info__ (list "_message" "_state")]
                    [:continue :handle_continue :__bl_accept_continue__ (list "_message" "_state")])
        checks (mapcat (fn [[kind callback check params]]
                         (concat (map (fn [cl] (assoc cl :fname check :body (a/lit true)))
                                      (get grouped callback (list)))
                                 (list (server-defn-clause check params nil (a/lit false))))) kinds)
        callbacks (reduce (fn [m [kind callback check params]]
                            (assoc m kind {:function check :arity (count params)
                                           :clauses (map (fn [cl] (select-keys cl [:params :guard :ann]))
                                                         (get grouped callback (list)))})) {} kinds)
        metadata {:version 1 :target :beam :scope :callback-admission
                  :origin :canonical-compiled-clauses :callbacks callbacks}]
    (concat checks (list (server-defn-clause :__bl_contract__ (list) nil (a/lit metadata))))))

(defn- server-client-defs [mod env]
  (let [gs (ec.data.codec/string-to-atom "Elixir.GenServer")
        remote (fn [m f xs] (a/remote m f (apply list (map (fn [name] (a/var name)) xs))))
        clause (fn [f ps body] (server-defn-clause f ps nil body))]
    (concat (list
      (clause :start (list "init_arg") (a/remote (kernel-mod-server-literal) :start (list (a/lit mod) (a/var "init_arg") (a/empty-list-node))))
      (clause :start (list "init_arg" "opts") (a/remote (kernel-mod-server-literal) :start (list (a/lit mod) (a/var "init_arg") (a/var "opts"))))
      (clause :start_link (list "init_arg") (a/remote (kernel-mod-server-literal) :start_link (list (a/lit mod) (a/var "init_arg") (a/empty-list-node))))
      (clause :start_link (list "init_arg" "opts") (a/remote (kernel-mod-server-literal) :start_link (list (a/lit mod) (a/var "init_arg") (a/var "opts"))))
      )
     ;; Managed Source uses SDK client boundaries. Its generated class must not
     ;; carry unused raw OTP adapters: the exact IR audit rightly refuses them.
     ;; The runtime/extensions/nonmanaged public client surface remains unchanged.
     (if (:managed-source env) (list)
      (list
      (clause :call (list "server" "request") (a/remote gs :call (list (a/var "server") (a/var "request") (a/lit 5000))))
      (clause :call (list "server" "request" "timeout") (remote gs :call (list "server" "request" "timeout")))
      (clause :cast (list "server" "request") (remote gs :cast (list "server" "request")))
      (clause :stop (list "server") (a/remote gs :stop (list (a/var "server") (a/lit :normal) (a/lit :infinity))))
      (clause :stop (list "server" "reason") (a/remote gs :stop (list (a/var "server") (a/var "reason") (a/lit :infinity))))
      (clause :stop (list "server" "reason" "timeout") (remote gs :stop (list "server" "reason" "timeout"))))))))

(defn- server-default-defs [cb module]
  (let [clause (fn [f ps body] (server-defn-clause f ps nil body))]
    (cond
      (= cb :init)
       (let [argument (fresh-var "bl_init_arg")
             body (server-execution-body module :init (list) nil
                    (a/tup (list (a/lit :ok) (a/lit {}))))]
        ;; OTP still requires init/1 when the declaration has no user init.
        ;; Claim the real start envelope before entering the same owned extent
        ;; as an explicit initializer; an empty state grants no actor authority.
        (list (clause :init (list argument)
          (a/doo (list (a/remote (kernel-mod-server-literal) :bind_init (list (a/var argument))) body)))))
      (= cb :handle_call) (list (clause :handle_call (list "msg" "_from" "state") (a/tup (list (a/lit :stop) (a/tup (list (a/lit :bad_call) (a/var "msg"))) (a/var "state")))))
      (= cb :handle_cast) (list (clause :handle_cast (list "msg" "state") (a/tup (list (a/lit :stop) (a/tup (list (a/lit :bad_cast) (a/var "msg"))) (a/var "state")))))
      (= cb :handle_info) (list (clause :handle_info (list "_msg" "state") (a/tup (list (a/lit :noreply) (a/var "state")))))
      (= cb :terminate) (list (clause :terminate (list "_reason" "_state") (a/lit :ok)))
      (= cb :code_change) (list (clause :code_change (list "_old_vsn" "state" "_extra") (a/tup (list (a/lit :ok) (a/var "state")))))
      :else (list))))

(defn- compile-defserver
  "Compile defserver through the canonical ANF module descriptor path."
  [name-form clauses env]
  (let [name (rn/node-name (rn/node-form name-form)) mod (BeamLisp.Server/module_for (:ns env) name)
        parts (reduce (fn [acc clause]
                        (let [hd (rn/node-name (rn/node-form (first (rn/node-items (rn/node-form clause)))))]
                          (if (= hd "invariant") (assoc acc :inv (cons clause (:inv acc)))
                            (assoc acc :cbs (cons clause (:cbs acc))))))
                      {:inv (list) :cbs (list)} clauses)
        clause-defs (map (fn [clause]
                           (let [cb-name (rn/node-name (rn/node-form (first (rn/node-items (rn/node-form clause)))))
                                 cb (BeamLisp.Server/callback cb-name)
                                 _ (when-not cb (compile-error env (str "Unknown defserver callback: " cb-name)))]
                             (list (first (ec.core.collections.tuple/to-list cb))
                                   (server-clause-defs clause (first (ec.core.collections.tuple/to-list cb)) (nth (ec.core.collections.tuple/to-list cb) 2) (dissoc env :aot-normal-declaration-token) mod))))
                         (reverse (:cbs parts)))
        inv-defs (mapcat (fn [c] (server-clause-defs c :__invariant__ :vector (dissoc env :aot-normal-declaration-token) mod)) (reverse (:inv parts)))
        grouped (reduce (fn [m cd] (assoc m (first cd) (concat (get m (first cd) (list)) (second cd)))) {} clause-defs)
        ordered (mapcat (fn [cb] (let [user (get grouped cb (list))] (if (empty? user) (server-default-defs cb mod) user)))
                        (BeamLisp.Server/callback_order))
        module-defs (apply list (concat ordered inv-defs (server-client-defs mod env) (server-contract-defs grouped)))
        exports (to-list (distinct (map (fn [d] [(:fname d) (count (:params d))]) module-defs)))
        descriptor (a/module mod module-defs exports (list [:behaviour (list :gen_server)]))
        create-node (a/remote (kernel-mod-body-lower-literal) :reload-descriptor! (list (a/lit descriptor)))]
    (a/doo (list create-node
                 (a/remote (kernel-mod-env-literal) :intern (list (a/lit (:ns env)) (a/lit name) (a/lit mod)))
                 (a/lit mod)))))

; ---- ns (namespace declaration) ----------------------------------------------
;
; (ns name (:require [other :as o] [lib :refer [x y]] ...)) declares and enters
; a namespace and loads/aliases/refers its dependencies. It compiles to a block
; that declares the namespace, enters it, runs the requires, installs aliases
; and refers, and returns the namespace name as an atom.

(defn- ns-clauses [clauses env]
 (try (BeamLisp.CompilerData/namespace_clauses clauses)
      (catch _ (compile-error env "Invalid namespace declaration"))))

(defn- parse-require-spec
  "The compiler and artifact producer share the bounded native Reader grammar."
  [spec env]
  (try
   (let [parsed (BeamLisp.CompilerData/namespace_require_spec spec)]
    (list (elem parsed 0) (elem parsed 1) (elem parsed 2)))
   (catch _ (compile-error env "Invalid :require specification"))))

(defn- ns-clause-head
  "The keyword naming an `(ns …)` clause — `\"require\"`, `\"import\"`,
   `\"refer-clojure\"` — or nil for a clause that does not start with one."
  [clause]
  (let [head (rn/node-form (first (rn/node-items (rn/node-form clause))))]
    (if (= :keyword (rn/node-tag head)) (rn/node-name head) nil)))

(defn- clause-specs
  "Every spec of every clause headed by `kw`, in source order."
  [kw clauses]
  (mapcat (fn [clause]
            (if (= kw (ns-clause-head clause))
              (rest (rn/node-items (rn/node-form clause)))
              (list)))
          clauses))

(defn- parse-import-spec
  "One `:import` spec as a finite list of `[short qualified]` pairs. Clojure
   allows `[java.math BigDecimal RoundingMode]` (a package then class names),
   `(java.util Date)` (same, as a list) and a bare `java.util.Date` symbol."
  [spec env]
  (let [f (rn/node-form spec)
        tag (rn/node-tag f)]
    (cond
      (= tag :symbol)
        (let [q (rn/node-name f)
              i (last-index-of q ".")]
          (if (nil? i)
            (compile-error env (str "invalid :import spec " q " (a bare class must be package-qualified)"))
            (list (list (subs q (inc i)) q))))
      (or (= tag :vector) (= tag :list))
        (let [items (rn/node-items f)
              pkg (rn/node-name (rn/node-form (first items)))]
          (if (empty? (rest items))
            (compile-error env (str "invalid :import spec [" pkg "] (no class names)"))
            (apply list
              (map (fn [c]
                     (let [short (rn/node-name (rn/node-form c))]
                       (list short (str pkg "." short))))
                   (rest items)))))
      :else (compile-error env "invalid :import spec"))))

(defn- parse-refer-clojure [specs env]
 (try (BeamLisp.CompilerData/namespace_core_excludes specs)
      (catch _ (compile-error env "Invalid :refer-clojure specification"))))

(defn- compile-ns
  "Compile (ns name clauses...) into the block that declares and enters the
   namespace and processes its :require, :import and :refer-clojure clauses.

   Emits: bind `ns` = name, declare it, enter it, load each required target,
   install aliases and refers, record class imports and core excludes, and
   return the namespace as an atom. The namespace is declared BEFORE requiring
   so a circular require finds it present.

   `:import` records `short → pkg.Class` on the namespace (`Env.add_import`)
   and loads nothing: which classes exist is the interop manifest's question,
   asked where the class is USED. `:refer-clojure :exclude` is recorded and
   otherwise a no-op — a same-ns def already shadows core here."
  [name-form clauses env]
  (let [name (rn/node-name (rn/node-form name-form))
        metadata (or (rn/node-pos name-form) {})
        js? (or (= true (:js metadata))
                (= :javascript (:interop metadata))
                (= "javascript" (when (= :keyword (rn/node-tag (:interop metadata))) (rn/node-name (:interop metadata)))))
        clauses (ns-clauses clauses env)
        specs (clause-specs "require" clauses)
        imports (BeamLisp.CompilerData/eager_concat (map (fn [s] (parse-import-spec s env)) (clause-specs "import" clauses)))
        import-ops (apply list
                     (map (fn [p] (a/remote (kernel-mod-env-literal) :add_import
                                            (list (a/lit name) (a/lit (first p)) (a/lit (second p)))))
                          imports))
        excludes (parse-refer-clojure (clause-specs "refer-clojure" clauses) env)
        exclude-ops (if (empty? excludes)
                      (list)
                      (list (a/remote (kernel-mod-env-literal) :add_core_excludes
                                      (list (a/lit name) (a/lit (apply list excludes))))))
        parsed (map (fn [s] (parse-require-spec s env)) specs)
        ; A spec that names an alias or an explicit refer list DECLARES its
        ; target: the alias and the dependency's search context are registered
        ; now, its top-level forms run on first use. A bare (effect-only) spec
        ; and a `:refer :all` (whose ns-time snapshot needs the provider's vars
        ; present) load now, as does everything in the preboot tier — a decision
        ; `Loader/declare_require/3` makes at RUN time, when this form runs, so
        ; the same source is eager during boot and demand-driven afterwards.
        loads (apply list
                (map (fn [p]
                       (let [target (first p)
                             alias (second p)
                             refer (nth p 2)
                             deferrable (or (some? alias)
                                            (and (not= :all refer) (not (empty? refer))))]
                         (if deferrable
                           (a/remote (kernel-mod-loader-literal) :declare_require
                                     (list (a/lit target) (a/lit alias) (a/lit refer)))
                           (a/remote (kernel-mod-loader-literal) :ensure_loaded (list (a/lit target))))))
                     parsed))
        ; aliases/refers accumulate in REVERSE spec order (the existing compiler
        ; prepends each spec's op-group), but ops WITHIN a spec stay forward.
        ; So build a per-spec op-list, reverse the outer, then flatten.
        alias-groups (map (fn [p]
                            (if (nil? (second p))
                              (list)
                              (list (a/remote (kernel-mod-env-literal) :add_alias
                                              (list (a/lit name) (a/lit (second p)) (a/lit (first p)))))))
                          parsed)
        aliases (BeamLisp.CompilerData/eager_concat (reverse alias-groups))
        refer-groups (map (fn [p]
                            (let [r (nth p 2)]
                              (cond
                                (= r :all)
                                  (list (a/remote (kernel-mod-env-literal) :add_refer_all (list (a/lit name) (a/lit (first p)))))
                                (empty? r) (list)
                                :else
                                  (apply list
                                    (map (fn [sym]
                                           ; a `:refer [x]` of a PRIVATE var from
                                           ; the required ns is refused at compile
                                           ; time, exactly like a qualified
                                           ; reference — a private var is not part
                                           ; of another namespace's public surface.
                                           (do (reject-private-static! env (first p) sym)
                                               (a/remote (kernel-mod-env-literal) :add_refer
                                                         (list (a/lit name) (a/lit sym) (a/lit (first p))))))
                                         r)))))
                          parsed)
        refers (BeamLisp.CompilerData/eager_concat (reverse refer-groups))
        ; bind `ns` once, like genesis's `ns = ...` assignment: the var reads
        ; keep the corpus (and any consumer walking the IR) on one shape
        nsvar (a/var "ns")]
    (a/lett "ns" (a/lit name)
            (a/doo (apply list
                     (concat (list (a/remote (kernel-mod-env-literal) :declare_ns (list nsvar))
                                   (a/remote (kernel-mod-env-literal) :in_ns (list nsvar))
                                   (a/remote (kernel-mod-env-literal) :put_key
                                     (list (a/lit (ec.core.collections.tuple/from-list (list :js-interop name))) (a/lit js?))))
                             loads
                             aliases
                             refers
                             import-ops
                             exclude-ops
                             (list (a/remote (ec.data.codec/string-to-atom "Elixir.String") :to_atom
                                             (list nsvar)))))))))

(defn- compile-def
  "Compile (def name value) or (def name \"doc\" value) into the tree that
   records a namespace variable.

   The value is compiled (not in tail position) and interned under the name in
   the current namespace with `BeamLisp.Env.intern`. A docstring wraps the
   result so the metadata is written after interning:
   `value = intern(...); Env.put_meta(ns, name, %{doc: ...}); value`."
  [args env]
  (let [header (value-header args)
        name (:name header) doc (:doc header) init (:value-form header)
        _ (warn-special-name! "def" name env)
        init-node (compile-node init (notail env))
        author (:author header)
        meta (var-meta-map doc false author)]
    (if (per-env-attr? author)
      (compile-per-env-def name init-node env meta)
      (let [intern-node (a/remote (kernel-mod-env-literal) :intern (list (a/lit (:ns env)) (a/lit name) init-node))]
        (if (nil? meta)
          intern-node
          (a/lett "value" intern-node
                  (a/doo (list (a/remote (kernel-mod-env-literal) :put_meta
                                         (list (a/lit (:ns env)) (a/lit name)
                                               (a/lit meta)))
                               (a/var "value")))))))))

(defn- per-env-attr?
  "Say whether a def's AUTHOR metadata carries `^:per-env` (the reader lowers it
   to the key `:per-env` => true). A per-env def registers a re-runnable init
   THUNK instead of a value, so each consuming namespace materializes its own
   instance on first read. Mirrors genesis `per_env_attr?`."
  [author]
  (and (ec.core.types/map? author)
       (= true (maps/get :per-env author false))))

(defn- compile-per-env-def
  "Compile a `^:per-env` value def: register a re-runnable init THUNK (not a
   value) with `BeamLisp.Env.define_per_env`, so each consuming env materializes
   its own instance on first read. The thunk is `fn -> init end`; wrapping the
   already-compiled initializer in a zero-arity fn anchors any closure it builds
   to a stable module, so the thunk stays callable across namespace churn.

   A marked def is opt-in and returns `:ok`, NOT the value — returning the value
   would force eager materialization at definition time. Mirrors genesis
   `compile_per_env_def`."
  [name init-node env meta]
  (let [thunk-node (a/fnn (list (a/clause (list) nil init-node)))
        define-node (a/remote (kernel-mod-env-literal) :define_per_env
                              (list (a/lit (:ns env)) (a/lit name) thunk-node))]
    (if (nil? meta)
      define-node
      (a/doo (list define-node
                   (a/remote (kernel-mod-env-literal) :put_meta
                             (list (a/lit (:ns env)) (a/lit name)
                                   (a/lit meta)))
                   (a/lit :ok))))))

(defn- function-clause [fname params guard body env]
 (with-ann {:op :defn-clause :fname fname :params params :guard guard :body body :ann {}}
           (maps/with (list :line :file) env)))

(defn- function-declaration [name entries metadata env]
 {:version 1 :kind :function-declaration :namespace (:ns env) :name name :entries entries
  :location (list (tuple :file (or (:file env) "nofile")) (tuple :line (or (:line env) 1)))
  :metadata metadata})

(defn- compile-defn-clause
  "Compile one defn clause into a def-clause entry {kind fixed-count fname def-ast}.

   Unlike an anonymous fn clause (a `->` inside a closure), a defn clause is a
   real named `def fname(params), do: body`. Parameters bind as Elixir
   variables (destructuring ones prefix the body with matches); a `& rest`
   becomes one more parameter. The body recurs by a direct named self-call to
   `mod.fname`, which the BEAM tail-call-optimizes. A variadic clause uses the
   function name `name__bl_v` so it does not collide with the fixed arities."
  [name param-forms guard body mod env]
  (let [sv (split-variadic param-forms)
        fixed-forms (first sv)
        rest-form (second sv)
        variadic? (some? rest-form)
        fname (if variadic?
                (ec.data.codec/string-to-atom (str name "__bl_v"))
                (ec.data.codec/string-to-atom name))
        fixed-built (reduce (fn [acc pform]
                              (let [b (bind-param pform (:env acc))]
                                {:params (cons (:param b) (:params acc))
                                 :steps (concat (:steps acc) (:steps b))
                                 :env (:env b)}))
                            {:params (list) :steps (list) :env env}
                            fixed-forms)
        rest-built (cond
                     (nil? rest-form) fixed-built
                     ; a plain-name rest binds the collected list directly
                     (symbol-pattern? rest-form)
                       (let [b (bind-param rest-form (:env fixed-built))]
                         {:params (cons (:param b) (:params fixed-built))
                          :steps (concat (:steps fixed-built) (:steps b))
                          :env (:env b)})
                     ; a COMPOSITE rest pattern `[& [a b :as all]]`: bind the
                     ; raw trailing args, normalize an exhausted `[]` rest to
                     ; nil (Clojure binds `&` to nil, not `()`, and variadic
                     ; recursion terminates on that nil), then destructure the
                     ; pattern against the normalized value so every name and
                     ; an `:as` bind nil when the rest is empty. Mirrors the
                     ; genesis `compile_clause` pattern branch.
                     :else
                       (let [raw (fresh-var "rest")
                             rest-var (fresh-var "rest")
                             ; bl-ANF, like the fn-clause composite-rest branch
                             ; above: a quoted ast-node tree here dies in
                             ; anf-quote-node with `op: nil`.
                             norm (a/iff (a/remote (kernel-mod-erlang-literal) :== (list (a/var raw) (a/empty-list-node)))
                                         (a/lit nil)
                                         (a/var raw))
                             _ (check-rest-pattern! rest-form)
                             r (destructure-steps rest-form (a/var rest-var) (:env fixed-built))]
                         {:params (cons raw (:params fixed-built))
                          :steps (concat (:steps fixed-built)
                                         (cons (list rest-var norm) (:steps r)))
                          :env (:env r)}))
        params (reverse (:params rest-built))
        prelude-steps (:steps rest-built)
        fixed-count (count fixed-forms)
        ; the fn can call itself by name; recur is a direct Module.fname call
        body-env (assoc (dissoc (:env rest-built) :aot-normal-declaration-token)
                        :recur {:self-call (list mod fname) :arity (count params)}
                        :tail true)
        ; E3: the clause is emitted DIRECTLY as a bl-ANF {:op :defn-clause}
        ; node — no quoted readback (normalise ∘ quote-node) anywhere on the
        ; defn path. Destructure preludes become nested :lets around the body,
        ; exactly the fn-clause spelling.
        body-node (nest-lets prelude-steps (compile-body body body-env))
        ; a guard sees ONLY the head's parameter variables — not the
        ; destructured names bound by the body prelude, which have not run when
        ; the BEAM evaluates the guard.
        guard-node (if (nil? guard) nil
                     (compile-guard guard (guardable-env body-env params)))
        ; params are always fresh plain vars (patterns compile to prelude
        ; steps), so the head is a list of pvar pattern nodes
        clause-node (function-clause fname (apply list (map (fn [p] {:pop :pvar :name p}) params))
                                     guard-node body-node env)
        kind (if variadic? :variadic :fixed)]
    ; entry shape Link.defvar wants: {kind, fixed-count, fname, clause-node}
    (ec.core.collections.tuple/from-list (list kind fixed-count fname clause-node))))

(defn- macro-fn-form
  "Build the anonymous-fn form for a macro's clauses.

   A macro is really a function that receives the call FORM and the call-site
   environment ahead of its declared parameters, so each clause's parameter
   vector gets `&form` and `&env` prepended. The clauses are assembled into a
   `(fn ...)`-shaped argument list for the ordinary fn compiler."
  [clauses]
  ; produce args shaped like the tail of (fn ([p...] body) ...): one
  ; parenthesised clause per macro clause, with &form/&env prepended
  (map (fn [c]
         (let [params (:params c)
               ; prepend &form and &env symbol nodes
               new-params (concat (list (rn/sym-node "&form") (rn/sym-node "&env")) params)
               body (:body c)
               guard (:guard c)]
           ; rebuild a clause form: (list [params...] :when guard? body...)
           (rn/list-node
             (concat (list (rn/->tuple (list :vector (apply list new-params))))
                     (if (nil? guard)
                       (apply list body)
                       (concat (list (rn/->tuple (list :keyword "when")) guard) (apply list body)))))))
       clauses))

(defn- macro-header [args env]
 ;; Publication and inert Source projection share the original datum-macro ABI.
 (let [name-form (first args) name (rn/node-name (rn/node-form name-form))
       more (rest args)
       has-doc (and (seq more) (ec.core.types/binary? (rn/node-form (first more))) (seq (rest more)))
       doc (when has-doc (rn/node-form (first more)))
       author (name-author-meta name-form)]
  (when (per-env-attr? author)
   (compile-error env (str "defmacro " name ": ^:per-env is only valid on a `def` value, not a macro")))
  {:name name :name-form name-form :metadata (var-meta-map doc false author)
   :clauses (parse-fn-clauses (if has-doc (rest more) more) env)}))

(defn- compile-defmacro
 "Publish a datum macro using the same header/clauses as canonical preparation."
 [args env]
 (let [name (rn/node-name (rn/node-form (first args)))
       _ (warn-special-name! "defmacro" name env)
       header (macro-header args env)
       fn-node (compile-fn* (apply list (macro-fn-form (:clauses header))) true env)
       macro-val (a/tup (list (a/lit (ec.data.codec/string-to-atom "$macro")) fn-node))
       intern-node (a/remote (kernel-mod-env-literal) :intern (list (a/lit (:ns env)) (a/lit name) macro-val))
       meta (:metadata header)]
  (if (nil? meta) intern-node
   (a/lett "value" intern-node
    (a/doo (list (a/remote (kernel-mod-env-literal) :put_meta
                   (list (a/lit (:ns env)) (a/lit name) (a/lit meta)))
                 (a/var "value")))))))

(defn- compile-defn
  "Compile (defn name [params] body...) — or its multi-clause form — into the
   tree that records a linked function variable.

   Each clause becomes a real `def` clause installed into the namespace's own
   module by `BeamLisp.Link.defvar`, so calls are direct and fast. Returns the
   `defvar` call tree, which at run time interns the function and returns it.
   A leading docstring is skipped (metadata handling is a later refinement)."
  [args env]
  (compile-defn* args false env))

(defn- name-author-meta
  "The AUTHOR metadata attached to a def/defn name, as a plain value map, or an
   empty map when there is none.

   The reader wraps a name carrying `^{:doc ...}` / `^:private` / `^:x` as
   `{:meta, {:symbol name}, m}`, where `m` mixes the SOURCE POSITION
   (:line/:col/:file) with the author keys. This drops the position keys and
   returns just the author keys — the same split `compile` does for a `:meta`
   form. `name-node` is the RAW first argument (before `node-form` peels the
   wrapper), so the metadata is still present."
  [name-node]
  (let [m (rn/node-pos name-node)]
    (if (ec.core.types/map? m)
      (author-meta m)
      {})))

(defn- var-meta-map
  "Build the plain metadata data map for a var, or nil when there is none.

   Author metadata is stored as data, never as compiler AST. Raw reader values
   become datums and lose exactly one intentional quote layer. Explicit
   docstrings and `defn-` privacy apply last and therefore override author
   metadata."
  [doc private? author]
  (let [author-entries (map (fn [k]
                              (ec.core.collections.tuple/from-list
                                (list k (lower-meta-value (maps/get k author)))))
                            (maps/keys author))
        doc-entries (if (nil? doc) (list)
                      (list (ec.core.collections.tuple/from-list (list :doc doc))))
        private-entries (if private?
                          (list (ec.core.collections.tuple/from-list (list :private true)))
                          (list))
        entries (concat author-entries doc-entries private-entries)]
    (if (empty? entries) nil (maps/from_list (to-list entries)))))

(defn- reader-form?
  "Say whether `v` is a RAW READER FORM (a tagged tuple straight from the
   reader: {:symbol …}, {:list …}, {:meta inner pos} …), as opposed to a
   plain runtime value a macro placed into metadata via `vary-meta`.

   Mirrors the genesis `bl_form?`: a tuple whose head is an atom is a reader
   node; anything else — a string, a number, a beam-lisp Vector struct — is
   already a value. Used to decide whether a metadata value must first be
   turned into DATA (`datum`) before it is escaped into AST."
  [v]
  (and (ec.core.types/tuple? v)
       (ec.core.types/atom? (first (ec.core.collections.tuple/to-list v)))))

(defn- strip-one-quote
  "Strip exactly ONE `quote` layer from a datum, matching genesis `unquote_data`.

   `^{:arglists '([x])}` reads its value as `(quote ([x]))`; once metadata is
   stored as DATA (not evaluated), that quote layer is intent — 'the datum,
   literally' — not content, so remove it. A datum that is not a two-element
   `(quote x)` list is returned unchanged."
  [data]
  (if (and (ec.core.types/list? data)
           (= 2 (count data))
           (ec.core.types/tuple? (first data))
           (= :symbol (first (ec.core.collections.tuple/to-list (first data))))
           (= "quote" (second (ec.core.collections.tuple/to-list (first data)))))
    (second data)
    data))

(defn- attr-kvs->map
  "Turn a `{:map …}` reader node written after a defn docstring into a plain
   metadata map `{key-atom => value-node}`.

   In `(defn f <docstring> {:inline (fn* [o] o)} [x] …)` Clojure's defn takes
   an optional metadata-map literal between the docstring and the parameter
   vector. Each key is a keyword node (lowered to its atom); each value is kept
   as its RAW reader node, so it merges uniformly with the `^{…}` author map
   and is later lowered to stored DATA by `lower-meta-value`, exactly as the
   genesis `attr_map`/`attr_value_ast` pair does."
  [map-node]
  (maps/from_list
    (apply list
      (map (fn [pair]
             (ec.core.collections.tuple/from-list
               (list (ec.data.codec/string-to-atom (rn/node-name (rn/node-form (kv-key pair))))
                     (kv-val pair))))
           (rn/node-items map-node)))))

(defn- lower-meta-value
  "Lower an author-metadata value to plain stored data.

   Raw reader forms first become datums; values supplied by macros are already
   data. Exactly one outer quote layer expresses literal metadata and is
   removed."
  [v]
  (strip-one-quote (if (reader-form? v) (datum v) v)))

(defn- prelink-info
  "The `{module, arity→fname, variadic-or-nil}` link triple `Link.defvar` will
   install for `name`'s `clauses` — computed from the clause shapes alone, so
   the link can be put BEFORE the clauses compile (see compile-defn*). One
   `{min fname__bl_v}` at most: a defn has at most one variadic clause shape."
  [mod name clauses]
  (let [shapes (distinct (map (fn [c] (clause-shape (:params c))) clauses))
        fixed (reduce (fn [m sh]
                        (if (= :fixed (first sh))
                          (assoc m (second sh) (ec.data.codec/string-to-atom name))
                          m))
                      {} shapes)
        variadic (some (fn [sh]
                         (when (= :variadic (first sh)) (ec.core.collections.tuple/from-list (list (second sh) (ec.data.codec/string-to-atom (str name "__bl_v"))))))
                       shapes)]
    (ec.core.collections.tuple/from-list (list mod fixed variadic))))

(defn- value-header [args]
  (let [more (rest args)
        has-doc (and (= 2 (count more)) (ec.core.types/binary? (rn/node-form (first more))))]
    {:name (rn/node-name (rn/node-form (first args))) :name-form (first args)
     :doc (when has-doc (rn/node-form (first more)))
     :value-form (if has-doc (second more) (first more))
     :author (name-author-meta (first args))}))

(defn- function-header [args]
  (let [more (rest args)
        has-doc (and (not (empty? more)) (ec.core.types/binary? (rn/node-form (first more))) (not (empty? (rest more))))
        after-doc (if has-doc (rest more) more)
        has-attr (and (seq after-doc) (= :map (rn/node-tag (rn/node-form (first after-doc)))))
        attrs (if has-attr (attr-kvs->map (rn/node-form (first after-doc))) {})]
    {:name (rn/node-name (rn/node-form (first args))) :name-form (first args)
     :has-doc has-doc :doc-form (when has-doc (first more))
     :doc (when has-doc (rn/node-form (first more)))
     :clauses (if has-attr (rest after-doc) after-doc)
     :author (maps/merge (name-author-meta (first args)) attrs)}))

(defn- checked-function-header [args private? env]
  (let [header (function-header args) name (:name header)
        kind (if private? "defn-" "defn") author (:author header) clauses (:clauses header)]
    (when (per-env-attr? author)
      (compile-error env (str kind " " name ": ^:per-env is only valid on a `def` value, not a function")))
    (cond
      (empty? clauses) (compile-error env (str kind " " name ": expected at least one parameter vector"))
      (ec.core.types/binary? (rn/node-form (first clauses)))
        (compile-error env (str kind " " name ": expected a parameter vector, got a string literal (a docstring must be followed by clauses)"))
      :else nil)
    (assoc header :metadata (var-meta-map (:doc header) private? author))))

(defn- defn-clauses-of
  "The parsed clauses of a `(defn name doc? attr? clauses…)` argument list —
   the same peeling `compile-defn*` does, factored so the two agree."
  [args env]
  (let [after-attr (:clauses (function-header args))]
    (if (or (empty? after-attr) (ec.core.types/binary? (rn/node-form (first after-attr))))
      nil
      (parse-fn-clauses after-attr env))))

;; ── A foreign call's link from the provider's DECLARED interface ────────────
;;
;; A direct call into another namespace bakes `{module, arity→fname, variadic}`.
;; That triple used to come only from the provider's registry row, which exists
;; once the provider is INITIALIZED. So the same source compiled to an exact
;; `:invoke` before `clojure.string` loaded and to a guarded direct call after:
;; compiled code depended on what the VM had loaded (D). The triple is a fact of
;; the provider's SOURCE: `Link.defvar` and AOT's prelink both derive it from
;; the clause shapes (`prelink-info`). When the provider is not initialized,
;; read those shapes from its source without evaluating anything, exactly as
;; `Loader/source_decls` reads macro/privacy facts. A name the scan cannot
;; account for (a definition another macro produced, a sourceless provider)
;; stays the fetched global, as before.

(defn- provider-source
  "The source text the deferred `provider` will initialize from, or nil: the
   first of the search dirs its `:require` was declared under (its ORIGINAL
   context, as `Loader/ensure_deferred` loads it) that holds it. Never loads."
  [provider dirs]
  (try
    (reduce (fn [found dir]
              (if (ec.core.types/binary? found) found
                (BeamLisp.Loader/with_search_dir dir (fn [] (BeamLisp.Loader/source_content provider)))))
            nil dirs)
    (catch _ nil)))

(defn- scan-declared-links
  "`{name → link triple}` for every top-level `defn`/`defn-` that `content`
   declares inside `(ns provider)`: the triple `prelink-info` computes, which is
   the one `Link.defvar` installs when the provider initializes."
  [provider content]
  (let [forms (try (BeamLisp.Ns.Reader/read_all content) (catch _ nil))
        mod (BeamLisp.Link/module_for provider)
        env (new-env provider)
        head-of (fn [items]
                  (when (and (not (empty? items)) (= :symbol (rn/node-tag (rn/node-form (first items)))))
                    (rn/node-name (rn/node-form (first items)))))
        named (fn [items]
                (when (and (not (empty? (rest items))) (= :symbol (rn/node-tag (rn/node-form (second items)))))
                  (rn/node-name (rn/node-form (second items)))))]
    (if-not (ec.core.types/list? forms) {}
      (second
        (reduce
          (fn [state form]
            (let [f (rn/node-form form)
                  items (when (= :list (rn/node-tag f)) (rn/node-items f))
                  head (when items (head-of items))
                  current (first state)]
              (cond
                (= "ns" head) [(named items) (second state)]
                (= "in-ns" head) [nil (second state)]
                (and (= provider current) (contains? #{"defn" "defn-"} head) (some? (named items)))
                  (let [name (named items)
                        clauses (try (defn-clauses-of (rest items) env) (catch _ nil))]
                    (if (nil? clauses) state
                      [current (assoc (second state) name (prelink-info mod name clauses))]))
                :else state)))
          [nil {}] forms)))))

(defn- declared-links
  "`scan-declared-links` of `provider`'s current source, memoized per process by
   the exact bytes (never by name or mtime alone), or nil without a source."
  [provider dirs]
  (let [content (provider-source provider dirs)]
    (when (ec.core.types/binary? content)
      (let [k (tuple :"$bl_declared_links" provider)
            digest (ec.io.crypto/sha256 content)
            hit (Process/get k nil)]
        (if (and (ec.core.types/tuple? hit) (= digest (ec.core.collections.tuple/element-at-1 1 hit)))
          (ec.core.collections.tuple/element-at-1 2 hit)
          (let [links (try (scan-declared-links provider content) (catch _ {}))]
            (Process/put k (tuple digest links))
            links))))))

(defn- realm-local-provider?
  "Whether `provider`, found under any of `dirs`, will load into a realm's own
   module (`R<key>` or `S<hash>`): `BeamLisp.Loader/ns_home` answers :realm, :shadow
   or :shared for the calling env's realm. Outside a realm it is never true."
  [provider dirs]
  (reduce (fn [found dir]
            (or found
                (contains? #{:realm :shadow :shared}
                  (BeamLisp.Loader/with_search_dir dir
                    (fn [] (BeamLisp.Loader/ns_home provider))))))
          false dirs))

(defn- declared-link
  "The link triple a call to `provider/member` must bake when the provider's
   registry has no link row yet, or nil (the call stays a fetched global).

   Consulted only for a provider the header DECLARED as a deferred requirement
   that is foreign, outside the boot tier and not initialized, and whose
   `member` is not yet a var at all. Once the provider has run, its own link
   rows (put from the same clause shapes) answer, and a var without a link row
   is a value, never a direct call. Either way the answer is a function of the
   provider's source, not of what has loaded. The emitted readiness guard
   initializes the provider before the direct call, as `ensure_deferred` would
   on the fetch path.

   Not for a managed generation compile (`:managed-source`): its admission
   (`reload.generation/check-anf!`) accepts a direct call only into a module of
   an already-analyzed namespace inventory, so there an unloaded provider stays
   the fetched global it always was."
  [env provider member]
  (when (and (not (:managed-source env))
             (ec.core.types/binary? provider) (not= provider (:ns env))
             (not (boot-ns? provider))
             (not (BeamLisp.Env/loaded_ns? provider)))
    (let [dirs (BeamLisp.Env/deferred_dirs provider)]
      (when (and (ec.core.types/list? dirs)
                 ;; A provider that will load into a realm's own module has no
                 ;; name yet: `Link/module_for` answers for a namespace the realm
                 ;; has not recorded, i.e. the PLATFORM's name, and the baked direct
                 ;; call would target a module that never exists ("module …Rn-lib
                 ;; is not available"). Such a call stays a fetched global.
                 (not (realm-local-provider? provider dirs))
                 (= :error (BeamLisp.Env/lookup (tuple provider member))))
        (let [links (declared-links provider dirs)]
          (when (ec.core.types/map? links) (get links member)))))))

(defn- declared-refer-link
  "`link_owner`'s `{:ok provider info}` for a bare `name` the current namespace
   `:refer`s from a provider whose link rows do not exist yet, or :error."
  [env name]
  (let [src (BeamLisp.Env/refer_source (:ns env) name)
        info (when (and (ec.core.types/binary? src) (not (contains? #{"core" "sugar"} src))
                        (= :error (BeamLisp.Env/lookup (tuple (:ns env) name))))
               (declared-link env src name))]
    (if (nil? info) :error (tuple :ok src info))))

(defn prelink-type
  "Install compiler-owned type metadata, never a runtime var/module/registry.
   Protocol dispatch tags can compile against a staged class before its initializer."
  [form ns]
  (let [node (rn/node-form form)]
    (when (and (= :list (rn/node-tag node)) (>= (count (rn/node-items node)) 3)
               (= :symbol (rn/node-tag (rn/node-form (first (rn/node-items node)))))
               (contains? #{"defrecord" "deftype"} (rn/node-name (rn/node-form (first (rn/node-items node))))))
      (let [items (rn/node-items node) head (rn/node-name (rn/node-form (first items)))
            name (rn/node-name (rn/node-form (second items)))
            kind (if (= "defrecord" head) :record :deftype)
            descriptor (:descriptor (class-source (second items) (nth items 2) (Enum/drop items 3)
                                                  kind (new-env ns)))]
        (BeamLisp.Env/put_key (tuple :class-declaration ns name) descriptor)
        true))))

(defn prelink_type [form ns] (prelink-type form ns))
(defn prelink-defn
  "If `form` is a top-level `(defn …)`/`(defn- …)`, install its link in `ns`
   NOW, before anything in the unit compiles, and return true; else false.

   Why: a call to a defn compiles to a direct `Module.fname(args)` iff the
   var is linked at that moment, else to `RT.invoke(fetch …)`. Within one
   file, `mplus` may call `bind` defined 6 lines LATER: in a fresh VM that
   call compiled slow (no link yet); in a VM that had compiled the file
   before, fast (the link survived). Same source, two beams — and the first
   build in every VM the slower. `AOT.compile_source` prelinks every defn in
   the unit before compiling any form, so forward references inside a file
   are direct calls, deterministically. Only the link is installed (the
   shape triple `Link.defvar` will put back); no var value — a call before
   the definition runs still fails loudly, as it should."
  [form ns]
  (let [f (rn/node-form form)]
    (prelink-type form ns)
    (if (and (= :list (rn/node-tag f))
             (let [items (rn/node-items f)]
               (and (not (empty? items))
                    (= :symbol (rn/node-tag (first items)))
                    (contains? #{"defn" "defn-"} (rn/node-name (first items)))
                    (not (empty? (rest items)))
                    (= :symbol (rn/node-tag (rn/node-form (second items)))))))
      (let [args (rest (rn/node-items f))
            name (rn/node-name (rn/node-form (first args)))
            clauses (defn-clauses-of args (new-env ns))]
        (if (nil? clauses)
          false
          (do (BeamLisp.Env/put_link ns name (prelink-info (BeamLisp.Link/module_for ns) name clauses))
              true)))
      false)))

(defn- prepare-defn*
  "Prepare the compiler-owned declaration data before publication. Nested
   closure definitions retain their expression semantics, not a linked unit."
  ([args private? env]
   (prepare-defn* args private? env (BeamLisp.Link/module_for (:ns env))))
  ([args private? env mod]
  (let [header (checked-function-header args private? env)
        name (:name header) kind (if private? "defn-" "defn")
        _ (warn-special-name! kind name env)
        has-doc (:has-doc header) rest-args (rest args)
        after-attr (:clauses header) author (:author header) doc (:doc header)
        ; A defn nested inside a scope that BINDS locals (a top-level
        ; `(let [x …] (defn f … x))`, as an unmodified Clojure source writes a
        ; closed-over helper) cannot become a top-level linked module fn: the
        ; link's body is a bare BEAM function and cannot see `x`. Clojure's own
        ; answer is that this `defn` is `(def f (fn … x))`, whose value CLOSES
        ; over the let. So when `env` has locals in scope, compile the clauses as
        ; an fn VALUE (which captures) and intern it under the name — the exact
        ; `def`-of-`fn` path, closure and all. A top-level defn (no locals) keeps
        ; the fast linked path unchanged.
        nested? (not (empty? (:locals env)))]
    (if nested?
      {:kind :expression :node (compile-def (cons (first args)
                         (concat (if has-doc (list (first rest-args)) (list))
                                 (list (rn/list-node (cons (rn/sym-node "fn") after-attr)))))
                   env)}
  (let [clauses (parse-fn-clauses after-attr env)
        ; PRE-LINK before compiling the clauses. A non-tail self-reference in
        ; a body — `(bind …)` inside `bind`, or `mplus` calling `bind` calling
        ; `mplus` — compiles to a direct `Module.fname(args)` iff the var is
        ; linked at that moment, else to a slow `RT.invoke(fetch …)`. The
        ; link is normally installed by `Link.defvar` AFTER the whole form
        ; runs, so a fresh VM emitted the slow form and a warm VM (the var
        ; linked by an earlier compile of the same file) the fast one: the
        ; SAME source gave two different beams, and the first build in every
        ; VM was the slower one. Installing the link from the clause shapes
        ; up front makes the emitted code a function of the source alone,
        ; and always the direct call. The link is exactly what defvar will
        ; put back (`Emit.fixed_variadic` over the same shapes).
        _ (when-not (:contextual-bindings env)
            (BeamLisp.Env/put_link (:ns env) name (prelink-info mod name clauses)))
        entries (apply list
                  (map (fn [c]
                         (compile-defn-clause name (:params c) (:guard c) (:body c) mod env))
                       clauses))
        meta (var-meta-map doc private? author)]
    (function-declaration name entries meta env))))))

(defn- compile-defn*
  "Interactive publication adapts the same declaration consumed by AOT.
   Clause compilation and metadata interpretation have one owner."
  [args private? env]
  (let [declaration (prepare-defn* args private? env)]
   (if (= :expression (:kind declaration)) (:node declaration)
    (let [defvar-node (a/remote (kernel-mod-link-literal) :defvar
                        (list (a/lit (:namespace declaration)) (a/lit (:name declaration))
                              (a/lit (:entries declaration)) (a/lit (:location declaration))))
          meta (:metadata declaration)]
     (if (nil? meta) defvar-node
      (a/lett "value" defvar-node
       (a/doo (list (a/remote (kernel-mod-env-literal) :put_meta
                      (list (a/lit (:namespace declaration)) (a/lit (:name declaration)) (a/lit meta)))
                    (a/var "value")))))))))

(defn- declaration-input [form env]
  (loop [form form env (checked-context-env env)]
   (if (= :meta (rn/node-tag form))
    (let [metadata (rn/node-pos form)
          author (if (ec.core.types/map? metadata) (maps/remove :tag (author-meta metadata)) {})]
     (when (seq author)
      (compile-error (pos-env env metadata) "Function declaration result metadata requires expression compilation"))
     (recur (rn/node-form form) (pos-env env metadata)))
    (let [items (when (= :list (rn/node-tag form)) (rn/node-items form))]
     {:form form :env env :args (rest items)
      :head (when (seq items) (rn/node-name (rn/node-form (first items))))}))))

(defn class-declaration-source
 "Project one class declaration without compilation, publication or registry
  mutation. Its exact descriptor and generated binding names have the SAME
  owner as ordinary class compilation and compiler prelink metadata. Protocol
  bodies remain Reader data. Optional physical target uses that same producer;
  logical names stay unchanged. Native/artifact custody is a separate obligation."
 ([form env] (class-declaration-source form env nil))
 ([form env module]
 (when-not (or (nil? module) (and (ec.core.types/atom? module) (not (contains? #{true false} module))))
  (compile-error env "Class Declaration Source requires an atom physical target"))
 (let [source (declaration-input form env) head (:head source) args (:args source)
       env (:env source)]
  (when-not (and (contains? #{"defrecord" "deftype"} head) (empty? (:locals env))
                 (>= (count args) 2))
   (compile-error env "Class Declaration Source requires a top-level defrecord or deftype"))
  (class-source (first args) (second args) (Enum/drop args 2)
                (if (= "defrecord" head) :record :deftype) env module))))

(defn prepare-class-declaration
 "Compile one checked class header and its inline methods through the SAME
  scaffold as ordinary defrecord/deftype. No class initializer is evaluated.
  Explicit physical target does not change logical binding names or provenance."
 ([form env] (prepare-class-declaration form env nil))
 ([form env module]
  (let [input (declaration-input form env) env (:env input)
        source (class-declaration-source form env module)
        plan (class-initialization-plan source env)]
   {:version 1 :kind :class-declaration :namespace (:ns env)
    :name (rn/node-name (:name source)) :module (get-in source [:descriptor :name])
    :descriptor (:descriptor source) :metadata (:metadata source) :bindings (:bindings source)
    :node (class-namespace-node plan) :lexical-node (class-lexical-node plan)
    :binding-slots (elem (Enum/map_reduce (:bindings source) 1
                      (fn [binding index] (tuple (assoc binding :index index) (+ 1 index)))) 0)})))

(defn declaration-source
  "Derive inert metadata and the value Reader form from a supported declaration.
   Header parsing is shared with publication/prelink preparation. No body is
   compiled, no Env link is installed and no initializer or metadata executes."
  [form env]
  (let [source (declaration-input form env) head (:head source) args (:args source)
        env (:env source)]
    (when-not (and (contains? #{"def" "defn" "defn-" "defsyntax" "defmacro"} head) (empty? (:locals env))
                   (= :symbol (rn/node-tag (rn/node-form (first args)))))
      (compile-error env "Declaration Source requires def, defn, defn-, defmacro or defsyntax"))
    (if (= "defmacro" head)
     (let [header (macro-header args env)]
      {:kind head :name (rn/node-form (:name-form header)) :metadata (:metadata header)
       :visibility (metadata-visibility (:metadata header))
       :value-form (rn/list-node (cons (rn/sym-node "fn") (macro-fn-form (:clauses header))))})
    (if (= "def" head)
      (let [header (value-header args)
            metadata (var-meta-map (:doc header) false (:author header))]
        (when-not (or (= 2 (count args))
                      (and (= 3 (count args)) (some? (:doc header))))
          (compile-error env "Value declaration requires one initializer"))
        {:kind head :name (rn/node-form (:name-form header))
         :metadata metadata :visibility (metadata-visibility metadata)
         :value-form (:value-form header)})
      (let [header (checked-function-header args (= "defn-" head) env)
            _ (parse-fn-clauses (:clauses header) env)
            name (rn/node-form (:name-form header))
            position (maps/with (list :line :col :file :offset :end-line :end-col :end-offset :tag)
                                (or (rn/node-pos (:name-form header)) {}))
            ;; Declaration metadata has been consumed above. A recursive fn's
            ;; lexical name retains positions/hints, not var metadata effects.
            local-name (if (empty? position) name (rn/meta-node name position))
            forms (if (= "defsyntax" head) (:clauses header)
                      (cons local-name (:clauses header)))]
        {:kind head :name (rn/node-form (:name-form header)) :metadata (:metadata header)
         :visibility (metadata-visibility (:metadata header))
         :value-form (rn/list-node (cons (rn/sym-node "fn") forms))})))))

(defn prepare-function-declaration
  "Prepare canonical clause/metadata data for an explicit physical target.
   The two-argument adapter selects the namespace module. This is target data,
   never publication or native execution authority."
  ([form env]
   (prepare-function-declaration form env (BeamLisp.Link/module_for (:ns env))))
  ([form env module]
   (let [source (declaration-input form env) head (:head source) env (:env source)]
    (when-not (and (ec.core.types/atom? module) (not (contains? #{nil true false} module)))
      (compile-error env "Function declaration requires a physical module atom"))
    (when-not (and (contains? #{"defn" "defn-"} head) (empty? (:locals env)))
      (compile-error env "Function declaration requires a top-level defn or defn-"))
    (prepare-defn* (:args source) (= "defn-" head) env module))))

(defn- checked-declaration-kind [head args]
  ;; The actual special-form compiler has accepted these arguments already.
  ;; Use the same existing metadata helpers as staged emission; no alias
  ;; spelling or definition-body presence is used.
  (let [author (name-author-meta (first args))
        remaining (rest args)
        remaining (if (and (seq remaining) (ec.core.types/binary? (rn/node-form (first remaining)))
                           (seq (rest remaining))) (rest remaining) remaining)
        attrs (if (and (contains? #{"defn" "defn-"} head) (seq remaining)
                       (= :map (rn/node-tag (rn/node-form (first remaining)))))
                (attr-kvs->map (rn/node-form (first remaining))) {})
        metadata (var-meta-map nil (= "defn-" head) (maps/merge author attrs))]
    (cond (and (ec.core.types/map? metadata) (= true (maps/get :private metadata false))) :private
          (= "defmacro" head) :macro
          (= "def" head) (if (per-env-attr? author) :public :value)
          :else :public)))

(defn- normal-declaration-node [head args node env]
  (let [collector (Process/get :bl_definition_collector)
        token (Map/get env :aot-normal-declaration-token)]
    (if (and (ec.core.types/integer? token) collector
             (= token (Map/get collector :declaration-token))
             (= (BeamLisp.Env/env_id) (Map/get collector :env)))
      (let [name (rn/node-name (rn/node-form (first args)))
            names (case head
                    "defrecord" (list name (str "->" name) (str "map->" name))
                    "deftype" (list name (str "->" name))
                    (list name))
            value (fresh-var "aot_declared_value")]
        ;; Only the transient normal producer eval form has this operation.
        ;; The definition runs exactly once; a non-taken branch records nothing.
        (a/lett value node
          (a/doo (list (a/remote :Elixir.BeamLisp.AOT :record_normal_declaration!
                        (list (a/lit token) (a/lit (:ns env)) (a/lit names)
                              (a/lit (checked-declaration-kind head args))
                              (a/lit head)))
                       (a/var value)))))
      node)))

(defn- compile-special
  "Compile a special form by name."
  [head args env]
  (cond
    (ec.core.compare/= head "if") (compile-if (first args) (second args)
                              (when (>= (count args) 3) (nth args 2)) env)
    (ec.core.compare/= head "do") (compile-body args env)
    (ec.core.compare/= head "throw") (compile-throw (first args) env)
    (ec.core.compare/= head "try") (compile-try args env)
    (ec.core.compare/= head "receive") (compile-receive args env)
    (ec.core.compare/= head "quote") (compile-quote (first args))
    (ec.core.compare/= head "var") (compile-var (first args) env)
    (ec.core.compare/= head "syntax-quote") (compile-syntax-quote (first args) env)
    (ec.core.compare/= head "ns") (compile-ns (first args) (rest args) env)
    (ec.core.compare/= head "def") (normal-declaration-node head args (compile-def args env) env)
    (ec.core.compare/= head "defn") (normal-declaration-node head args (compile-defn* args false env) env)
    (ec.core.compare/= head "defn-") (normal-declaration-node head args (compile-defn* args true env) env)
    (ec.core.compare/= head "defmacro") (normal-declaration-node head args (compile-defmacro args env) env)
    (ec.core.compare/= head "defmulti") (compile-defmulti (first args) (rest args) env)
    (ec.core.compare/= head "defmethod") (compile-defmethod (first args) (second args) (rest (rest args)) env)
    (ec.core.compare/= head "defprotocol") (compile-defprotocol (first args) (rest args) env)
    (ec.core.compare/= head "extend-type")
      (compile-extend-type (first args) (second args) (rest (rest args)) env)
    (ec.core.compare/= head "satisfies?") (compile-satisfies? (first args) (second args) env)
    (ec.core.compare/= head "extend-protocol") (compile-extend-protocol (first args) (rest args) env)
    (ec.core.compare/= head "defrecord") (normal-declaration-node head args (compile-defrecord (first args) (second args) (rest (rest args)) :record env) env)
    (ec.core.compare/= head "deftype") (normal-declaration-node head args (compile-defrecord (first args) (second args) (rest (rest args)) :deftype env) env)
    (ec.core.compare/= head "reify") (compile-reify args env)
    (ec.core.compare/= head "defnative") (compile-defnative (first args) (rest args) env)
    (ec.core.compare/= head "defserver") (normal-declaration-node head args (compile-defserver (first args) (rest args) env) env)
    (or (ec.core.compare/= head "let") (ec.core.compare/= head "let*")) (compile-let head (first args) (rest args) env)
    (or (ec.core.compare/= head "loop") (ec.core.compare/= head "loop*")) (compile-loop head (first args) (rest args) env)
    (or (ec.core.compare/= head "fn") (ec.core.compare/= head "fn*")) (compile-fn args env)
    (ec.core.compare/= head "recur") (compile-recur args env)
    :else (compile-error env (str "unknown special form `" head "`"))))

(defn- data->form
  "Turn a DATA value back into the reader form that denotes it — the exact
   inverse of `datum`.

   A macro is a function from data to data: it receives the call's parts as
   plain values and returns a new value that stands for the code to compile
   next. That returned value has to be turned back into reader-form shape so
   the compiler can lower it. This walks the value and rebuilds nodes:
     * a symbol node (already form-shaped) passes straight through;
     * a metadata wrapper `{:meta form m}` keeps its wrapper, rebuilding the
       form inside — a nil metadata is dropped (the bare form);
     * a beam-lisp vector becomes a `:vector` node; if it carries author
       metadata that metadata is re-wrapped so a later compile puts it back
       onto the value, exactly as Clojure preserves `^{...}` on returned data;
     * a set becomes a `:set` node, a list becomes a `:list` node;
     * a plain map becomes a `:map` node of rebuilt key/value pairs;
     * an atom that is not nil/true/false becomes a `:keyword` node;
     * any other literal (number, string, boolean, nil) is already itself."
  [d]
  (cond
    ; a reader node is a tuple whose head names its kind. A symbol node is
    ; already form-shaped; a meta wrapper rebuilds its inner form; any other
    ; tuple is an opaque literal value and passes through unchanged.
    (ec.core.types/tuple? d)
      (let [h (ec.core.collections.tuple/element-at-1 1 d)]
        (cond
          (ec.core.compare/= h :symbol) d
          (ec.core.compare/= h :meta)
            (let [f (ec.core.collections.tuple/element-at-1 2 d)
                  m (ec.core.collections.tuple/element-at-1 3 d)]
              (if (nil? m)
                (data->form f)
                (rn/meta-node (data->form f) (metadata-data->forms m))))
          :else d))

    ; a vector: rebuild the items, then re-wrap author metadata if present
    (vector? d)
      (let [vform (ec.core.collections.tuple/from-list
                    (list :vector
                          (lists/map (fn [value] (data->form value)) (BeamLisp.Vector/to_list d))))
            m (maps/get :meta d nil)]
        (if (and (ec.core.types/map? m) (pos? (ec.core.collections.map/size m)))
          (rn/meta-node vform (metadata-data->forms m))
          vform))

    ; a set: SORTED by reader form, for the same reason a map is (below). Its
    ; members enumerate in hash order, and atom hashes follow this VM's atom
    ; table, so an unsorted set literal made two generations of one source emit
    ; different literal tables (measured: AOT's pure-core-name set).
    (set? d)
      (ec.core.collections.tuple/from-list (list :set
                        (lists/sort
                          (lists/map (fn [value] (data->form value)) (BeamLisp.Set/to_list d)))))

    (ec.core.types/list? d)
      (ec.core.collections.tuple/from-list (list :list (lists/map (fn [value] (data->form value)) d)))

    ; a plain map (not one of the struct-backed values vector?/set? caught).
    ; SORTED by the reader-form key: an Erlang map enumerates atom keys in
    ; atom-INDEX order — the order the atoms were created in this VM — which
    ; differs between a serial and a parallel build, and would make the
    ; emitted `%{}` literal (hence the beam) depend on build history rather
    ; than on the source. Map semantics are unaffected by entry order.
    (map? d)
      (ec.core.collections.tuple/from-list
        (list :map
              (lists/sort
                (fn [a b] (ec.core.compare/<= (ec.core.collections.tuple/element-at-1 1 a) (ec.core.collections.tuple/element-at-1 1 b)))
                (Enum/map (maps/to_list d)
                  (fn [kv]
                    (ec.core.collections.tuple/from-list
                      (list (data->form (ec.core.collections.tuple/element-at-1 1 kv))
                            (data->form (ec.core.collections.tuple/element-at-1 2 kv)))))))))

    ; a keyword is an atom other than nil/true/false; its node carries the name
    (and (ec.core.types/atom? d) (some? d) (not= d true) (not= d false))
      (ec.core.collections.tuple/from-list (list :keyword (ec.data.codec/atom-to-string d)))

    :else d))

(defn- metadata-data->forms
  "Rebuild metadata expressions at the same boundary as collection elements.

   datum makes author metadata ordinary data. A returned macro form must undo
   that conversion too: (:id row) stored as a data list must become a call
   node, rather than compile as a literal list. Keys remain runtime keywords."
  [m]
  (maps/from_list
    (Enum/map (maps/to_list m)
      (fn [pair]
        (ec.core.collections.tuple/from-list
          (list (ec.core.collections.tuple/element-at-1 1 pair)
                (data->form (ec.core.collections.tuple/element-at-1 2 pair))))))))

(defn- macro-env
  "The `&env` a macro sees: the call site's locals as data.

   A macro can ask what names are bound where it was called — that is `&env`.
   beam-lisp locals are compiler variables, not inspectable values, so the
   useful surface is their NAMES. This builds a map from each local's symbol
   node to its name string, which is what a macro inspects with, e.g.,
   `(contains? &env 'x)`.

   Expansions in one scope see the same locals, so the last locals map and
   its `&env` are kept in this process and reused while the locals are equal."
  [env]
  (let [locals (:locals env) last (ec.system.process/pdict-get :bl_compiler_macro_env)]
    (if (and (ec.core.types/tuple? last) (ec.core.compare/= locals (ec.core.collections.tuple/element-at-1 1 last)))
      (ec.core.collections.tuple/element-at-1 2 last)
      (let [data (maps/from_list
                   (apply list
                     (map (fn [name]
                            (ec.core.collections.tuple/from-list (list (rn/sym-node name) name)))
                          (maps/keys locals))))]
        (ec.system.process/pdict-put :bl_compiler_macro_env (ec.core.collections.tuple/from-list (list locals data)))
        data))))

; ── gensym canonicalisation ──────────────────────────────────────────────────
;
; A macro's syntax-quote template mints `x#` names ONCE, when the macro's own
; `defmacro` is compiled: the `__N__auto` number is baked into the macro's
; body, so every expansion of `or` carries `or-tmp__847__auto` — the N the
; compiling process's counter was at back when `core.bl` compiled. That N is
; a function of core.bl's compile, not of the file now being compiled, so it
; leaks build history into every dependent's bytes: the same source emitted
; different beams depending on what compiled before it (35/303 beams differed
; run-to-run after locals were made deterministic; all 35 were this).
;
; Hygiene needs only that a template's gensym be DISTINCT from the user's
; names and from other templates' gensyms in the same expansion; it does not
; need the number to be the one minted at definition. So each expansion
; renames: walk the expanded form, and give every distinct baked `__N__auto`
; name a CANONICAL `base__M__c` name, M from THIS unit's counter. The `__c`
; marker (not `__auto`) is what makes the scheme total: a canonical name is
; never renamed again, so it is safe to re-expand a form that carries one,
; and the baked number the template happened to have is never consulted
; twice — it can change under our feet (a sibling in the same build wave
; recompiling `core.bl` re-interns every macro with new baked numbers) and
; the emitted names are still a function of this unit's source alone.
; Distinctness is preserved (the per-expansion map is 1:1).
;
; Order matters here, because this file is compiled by the compiler it
; defines: once `expand-macro` below is (re)defined, every later form's
; macro expansions run through it, and it calls `canonical-gensyms` →
; `renumber`. Both are therefore defined ABOVE it, as real fns.

(defn- gensym-digits? [digits]
  (loop [offset 0]
    (if (= offset (ec.str/byte-size digits)) true
      (let [digit (binary/at digits offset)]
        (if (and (>= digit 48) (<= digit 57)) (recur (inc offset)) false)))))

(defn- gensym-base
  "`base` of a BAKED template gensym `base__N__auto`, or nil when `name` is
   not one. A canonical `base__N__c` is deliberately NOT matched.
   Binary recognition carries no node-local regular-expression resource."
  [name]
  ;; Almost no symbol is a baked gensym. The suffix test below decides that
  ;; first: it is the same `__auto` (optionally plus one terminal LF) that the
  ;; byte-offset test requires, without measuring or slicing the name.
  (when (or (String/ends_with? name "__auto") (String/ends_with? name "__auto\n"))
  (let [size (ec.str/byte-size name)
        ;; The anchored pattern accepts exactly one terminal LF; its dot
        ;; excludes LF inside the nonempty base. All offsets count bytes.
        end (if (and (> size 0) (= 10 (binary/at name (dec size)))) (dec size) size)]
    (when (and (>= end 10) (= "__auto" (binary/part name (- end 6) 6)))
      (let [body (binary/part name 0 (- end 6))
            matches (binary/matches body "__")]
        (when (seq matches)
          (let [last-position (elem (lists/last matches) 0)
                ;; matches is non-overlapping. An odd underscore run leaves
                ;; one overlapping delimiter to the right of its last match.
                position (if (and (< (+ last-position 2) (ec.str/byte-size body))
                                  (= 95 (binary/at body (+ last-position 2))))
                           (inc last-position) last-position)
                digits-offset (+ position 2)
                digits-size (- (ec.str/byte-size body) digits-offset)]
            (when (and (> position 0) (> digits-size 0)
                       (= :nomatch (binary/match (binary/part body 0 position) "\n"))
                       (gensym-digits? (binary/part body digits-offset digits-size)))
              (binary/part body 0 position)))))))))

; Order matters here, because this file is compiled by the compiler it
; defines: the moment `expand-macro` below is (re)defined, every later
; form's macro expansions run through it — and it calls
; `canonical-gensyms` → `renumber` → `renumber*`. So all three must be REAL
; definitions before `expand-macro` is, which is why this block sits above
; it. `renumber` and `renumber*` are mutually recursive: declare one, define
; the other, then define the first.
(defn- renumber
  "Walk `node` threading the rename map `m` (baked name → canonical name).
   Returns a native tuple of the new node, the rename map, and whether anything
   inside was renamed. A subtree with no baked gensym is returned as it came,
   not rebuilt. One self-recursive fn: this file is compiled by the
   compiler it defines, so by the time the NEXT form after `expand-macro`
   expands a macro, everything `expand-macro` reaches must already be a real
   definition — a `declare`d placeholder would be called for real."
  [node m]
  (if (and (ec.core.types/tuple? node) (ec.core.compare/= :meta (ec.core.collections.tuple/element-at-1 1 node)))
    ; a positioned node: renumber what is inside, keep the position
    (let [inner (renumber (ec.core.collections.tuple/element-at-1 2 node) m)
          ren (ec.core.collections.tuple/element-at-1 1 inner)]
      ; Only a NODE can carry a position. A macro may splice a bare VALUE into
      ; its expansion — `(list "def" "value")` is such a value once evaluated
      ; — and a value has no :meta wrapper to keep. Re-wrapping it here built
      ; `{:meta, <value>, pos}`, which the compiler then read as a FORM and
      ; crashed on: `list_to_tuple` receiving an evaluated list is exactly how
      ; BUG-090 surfaced (packages/compiler/lib/ns_interface.ec:108). A value passes
      ; through untouched — it is not a node, so there is no position to keep.
      ;; "unchanged" is claimed only where rebuilding would give back an equal
      ;; node: a 3-element wrapper around an unchanged node.
      (cond
        (and (not (ec.core.collections.tuple/element-at-1 3 inner)) (ec.core.types/tuple? ren) (ec.core.compare/= 3 (ec.core.collections.tuple/size node)))
          (tuple node (ec.core.collections.tuple/element-at-1 2 inner) false)
        (ec.core.types/tuple? ren)
          (tuple (rn/meta-node ren (ec.core.collections.tuple/element-at-1 3 node)) (ec.core.collections.tuple/element-at-1 2 inner) true)
        :else (tuple ren (ec.core.collections.tuple/element-at-1 2 inner) true)))
    (let [tag (rn/node-tag node)]
      (cond
        (ec.core.compare/= tag :symbol)
          (let [name (rn/node-name node)
                base (gensym-base name)]
            (if (nil? base)
              (tuple node m false)
              (if (contains? m name)
                (tuple (ec.core.collections.tuple/from-list (list :symbol (get m name))) m true)
                (let [new (str base "__" (next-fresh!) "__c")]
                  (tuple (ec.core.collections.tuple/from-list (list :symbol new)) (assoc m name new) true)))))
        ; a (quote …) form is DATA: renaming symbols inside it changes the
        ; value the quote yields, not just hygiene. Leave it untouched.
        (and (ec.core.compare/= tag :list)
             (let [items (rn/node-items node)]
               (and (not (empty? items))
                    (ec.core.compare/= :symbol (rn/node-tag (rn/node-form (first items))))
                    (ec.core.compare/= "quote" (rn/node-name (rn/node-form (first items)))))))
          (tuple node m false)
        (or (ec.core.compare/= tag :list) (ec.core.compare/= tag :vector) (ec.core.compare/= tag :set))
          (loop [items (rn/node-items node) result (list) names m changed false]
            (if (ec.core.compare/equivalent? items (list))
              (if (or changed (not (ec.core.compare/= 2 (ec.core.collections.tuple/size node))))
                (tuple (ec.core.collections.tuple/from-list (list tag (lists/reverse result))) names true)
                (tuple node names false))
              (let [child (renumber (ec.core.collections.seq/first items) names)]
                (recur (ec.core.collections.seq/rest items) (cons (ec.core.collections.tuple/element-at-1 1 child) result)
                       (ec.core.collections.tuple/element-at-1 2 child) (or changed (ec.core.collections.tuple/element-at-1 3 child))))))
        (ec.core.compare/= tag :map)
          (loop [pairs (rn/node-items node) result (list) names m changed false]
            (if (ec.core.compare/equivalent? pairs (list))
              (if (or changed (not (ec.core.compare/= 2 (ec.core.collections.tuple/size node))))
                (tuple (ec.core.collections.tuple/from-list (list :map (lists/reverse result))) names true)
                (tuple node names false))
              (let [pair (ec.core.collections.seq/first pairs)
                    k (renumber (kv-key pair) names)
                    v (renumber (kv-val pair) (ec.core.collections.tuple/element-at-1 2 k))
                    entry (ec.core.collections.tuple/from-list (list (ec.core.collections.tuple/element-at-1 1 k) (ec.core.collections.tuple/element-at-1 1 v)))]
                (recur (ec.core.collections.seq/rest pairs) (cons entry result) (ec.core.collections.tuple/element-at-1 2 v)
                       (or changed (ec.core.collections.tuple/element-at-1 3 k) (ec.core.collections.tuple/element-at-1 3 v)
                           (not (ec.core.compare/= 2 (ec.core.collections.tuple/size pair))))))))
        :else (tuple node m false)))))

(defn- canonical-gensyms
  "Rename every template gensym in one expansion's result to a canonical name
   drawn from this unit's counter (see above). `form` is a reader form (the
   shape `data->form` returns).

   The rename map is PER EXPANSION and keyed on the BAKED name: within one
   expansion the same `x#` is the same baked name, so it maps to one
   canonical name (hygiene inside the template holds); across expansions the
   map is fresh, so it does not matter that the baked number can CHANGE mid
   unit — it does, whenever `core.bl` is recompiled by a sibling in the same
   build wave and its macros re-intern with new baked numbers. A canonical
   name (`__c`) is never in the map's domain, so a nested re-expansion of an
   already-canonical form passes it through unchanged."
  [form]
  (ec.core.collections.tuple/element-at-1 1 (renumber form {})))

(defn datum-macro-result
 "Bounded datum-v1 result conversion, sharing ordinary Reader conversion and
  deterministic template-gensym canonicalization. No evaluation or authority."
 [value]
 (BeamLisp.CompilerData/check_first_order! value
  {:max-nodes 65536 :max-bytes 1048576 :max-depth 128})
 (canonical-gensyms (data->form value)))

(defn- expand-macro
  "Run a macro once and turn its result back into a form.

   The macro function is called with the call as data: first the whole form,
   then the `&env` map, then each argument as its own datum — the arguments
   are handed over UNEVALUATED, because a macro works on code, not values. The
   value it returns is data, so `data->form` turns it back into a reader form
   ready to compile.

   `macro-fn` is the function from `macro-lookup`; `form` is the whole call
   node; `args` are the argument nodes; `env` is a fresh compile environment."
  [macro-fn form args env]
  (datum-macro-result
    (BeamLisp.Ns.Rt/invoke macro-fn
      (ec.core.collections.seq/append (list (macro-datum form) (macro-env env))
                 (Enum/map args (fn [value] (macro-datum value)))))))



(declare macroexpand-1-env)

(defn macroexpand-1
  "Expand a macro call by one step, or return the form unchanged.

   If `form` is a list whose head is a plain symbol naming a macro (and not a
   special form, which always wins), run that macro once and hand back what it
   produced. Anything else — a non-list, a list headed by a non-symbol, a
   special form, or an ordinary call — is returned exactly as given. This is
   the one place macro expansion happens; the compiler calls it, then compiles
   the result, and the language's own analysis tools call it to see through
   defining macros.

   Reader position/author wrappers are preserved on expansions and returned
   exactly unchanged for nonmacros. `form` is a reader node; `ns` is the
   namespace name whose macros are in scope."
  [form ns]
  (macroexpand-1-env form (new-env ns)))

(defn- macroexpand-1-env
  "Expand a macro call by one step against a REAL compile environment, so the
   macro's `&env` sees the call site's actual locals.

   Identical to `macroexpand-1` except the caller hands in the live env instead
   of just a namespace name. The compile path uses THIS so that a macro invoked
   inside `(defn f [x] (has-x?))` sees `x` in `&env`; the public
   `macroexpand-1` keeps its `(form ns)` shape for tooling that has no locals
   and delegates here with a fresh env."
  [form env]
  (if (= :meta (rn/node-tag form))
    ;; Match compile-node's reader-position boundary. Nonmacros must retain
    ;; their exact original wrapper; actual expansions retain its position and
    ;; author metadata while the macro sees the same bare &form/live &env.
    (let [inner (rn/node-form form)
          metadata (rn/node-pos form)
          expanded (macroexpand-1-env inner (pos-env env metadata))]
      (if (ec.core.compare/equivalent? inner expanded) form (rn/meta-node expanded metadata)))
  (let [items (when (= :list (rn/node-tag form)) (rn/node-items form))]
    (if (and (some? items)
             (not (empty? items))
             (= :symbol (rn/node-tag (first items))))
      (let [name (rn/node-name (first items))
            args (rest items)]
        (if (contains? (kernel-special-forms-literal) name)
          form
          (let [macro-fn (macro-lookup (:ns env) name)]
            (if (some? macro-fn)
              (expand-macro macro-fn form args env)
              form))))
      form))))

(defn- compile-node
  "Lower one reader form recursively after the public entry checked its context.

   This internal builder looks at what KIND of form it was
   handed and routes to the matching builder: a plain value is a literal, a
   collection literal builds its runtime value, a symbol resolves to a
   variable or remote reference, and a list is a call. Metadata wrappers are
   peeled first so the real form underneath is what gets compiled.

   `form` is a reader node (from reader.bl or the reader); `env` is a compile
   environment from `new-env`."
  [form env]
  (case (rn/node-tag form)
    ; a metadata wrapper carries two kinds of key. Positional keys
    ; (:line/:col/:file and span/offset keys) are source location — thread them into the env and
    ; compile the bare form. AUTHOR keys (anything else, e.g. `^{:key …}`) are
    ; USER DATA and must survive onto the value at run time, so the compiled
    ; value is wrapped in FormMeta.with-meta with the (compiled) author map.
    :meta
      (let [inner (rn/node-form form)
            m (rn/node-pos form)
            ; thread this form's source position (:line/:file) onto the env so
            ; every step below can name the user's file and line in an error
            penv (pos-env env m)
            ; `:tag` is a TYPE HINT (`^BigDecimal x`, `^String s`): advice to
            ; a JVM compiler, never data on the value. Dropped here, like the
            ; position keys, so a hint naming a class this language does not
            ; have is not compiled as an expression and does not survive as
            ; metadata that a `=` on the value would then see.
            author (if (ec.core.types/map? m)
                     (maps/remove :tag (author-meta m))
                     {})
            inner-node (with-ann (compile-node inner penv) m (:file penv))]
        (if (or (not (ec.core.types/map? author)) (zero? (ec.core.collections.map/size author)))
          inner-node
          (let [author-map (a/mapp
                             (apply list
                               (map (fn [k]
                                      [(a/lit k) (compile-node (maps/get k author) (notail penv))])
                                    (maps/keys author))))]
            (with-ann (a/remote (kernel-mod-formmeta-literal) :with_meta
                        (list inner-node author-map))
                      m (:file penv)))))

    ; keyword literal: its value is the interned atom. Intern it through the
    ; AtomGuard — NOT a raw `binary_to_atom` — so a novel keyword reaching the
    ; compiler directly (a macro building keyword forms, or any caller
    ; compiling forms without going through the reader's counter) still passes
    ; the atom-table safety guard instead of silently exhausting the table.
    :keyword (a/lit (BeamLisp.AtomGuard/to_atom (rn/node-name form)))

    ; collection literals
    :vector (compile-vector (rn/node-items form) env)
    :map    (compile-map (rn/node-items form) env)
    :set    (compile-set (rn/node-items form) env)

    ; a `#Name{:k v …}` / `#ns/Name{…}` record literal. The reader emits
    ; `{:record, name, kvs}`; resolve the name to its struct module at run
    ; time and build the record from the given (known) fields via
    ; Record.literal — the same runtime entry the genesis compiler uses.
    :record
      (let [parts (ec.core.collections.tuple/to-list (rn/node-form form))
            rec-name (second parts)
            kvs (nth parts 2)]
        (a/remote (kernel-mod-record-literal) :literal
                  (list (a/lit (:ns env)) (a/lit rec-name) (compile-map kvs env))))

    ; a symbol names a value
    :symbol
      (let [name (rn/node-name form)]
        ; a local resolves to itself; the kernel has no locals yet, so all
        ; symbols are namespace variables or remote references
        (compile-symbol name env))

    ; a list is a special form, a macro call, or an ordinary call
    ; (an empty list is just an empty list value)
    :list
      (let [items (rn/node-items form)]
        (if (empty? items)
          (a/empty-list-node)
          (let [head (rn/node-form (first items))
                name (when (ec.core.compare/= :symbol (rn/node-tag head)) (rn/node-name head))]
            (cond
              ; a special form has its own rule
              (and (some? name) (contains? (kernel-special-forms-literal) name))
                (compile-special name (rest items) env)
              ; a macro call: expand it once, then compile what it produced.
              ; The arguments are NOT pre-compiled — a macro receives them as
              ; data. `local?` names shadow macros, so a bound local wins. The
              ; head is resolved once and expanded with the function found.
              :else
              (let [macro-fn (when (and (some? name) (not (local? env name))) (call-macro-fn env name))]
                (cond
                  (nil? macro-fn) (compile-call items env)
                  (ec.core.compare/= :symbol (rn/node-tag (first items)))
                    (compile-node (expand-macro macro-fn form (rest items) env) env)
                  :else (compile-node (macroexpand-1-env form env) env)))))))

    ; a plain number, string, boolean, or nil is a literal
    (a/lit form)))

(defn compile
  "Validate the selected compilation context before lowering a Reader form.
   Evaluation and contextual adapters enter through this same boundary."
  [form env]
  (compile-node form (checked-context-env env)))

(defn with-fresh-names
  "Run one nested compilation with independent names and restore the caller's
   counter on every exit. The callback executes outside metadata custody."
  [action]
  (let [key (kernel-fresh-key-literal) previous (ec.system.process/pdict-get key)]
    (try
      (reset-fresh!)
      (ec.core.functions/apply action (list))
      (finally
        (if (ec.core.compare/= :undefined previous) (ec.system.process/clear-local key)
          (ec.system.process/pdict-put key previous))))))

(defn- compile-contextual-entry [form env kind]
 (if (= :expression kind) (compile form env)
  (let [source (declaration-input form env)]
   (when-not (and (= :datum-macro kind) (= "fn" (:head source)))
    (compile-error (:env source) "Contextual datum macro requires its canonical function form" form))
   ;; Reuse the SAME clause dispatcher and nil-rest normalization as defmacro.
   ;; No flag leaks into nested ordinary functions.
   (compile-fn* (:args source) true (:env source)))))

(defn- prepare-contextual-unit
  "Compile dependency-ordered selected definitions and an entry into one ANF
   body. Links are [internal-name Reader-form] pairs, owned by expansion's
   selected catalog. Each initializer sees only preceding links. No synthetic
   Reader let, namespace lookup, evaluator or publication is involved."
  ([form env references links] (prepare-contextual-unit form env references links :expression))
  ([form env references links kind]
  (with-fresh-names
   (fn []
    (let [env (checked-context-env (assoc env :contextual-bindings references))
          _ (when-not (ec.core.types/list? links) (compile-error env "Invalid contextual unit links"))
          ;; Validate the complete table before compiling any initializer.
          _ (Enum/reduce links #{}
              (fn [link seen]
               (when-not (and (ec.core.types/tuple? link) (= 2 (ec.core.collections.tuple/size link))
                              (ec.core.types/binary? (elem link 0)))
                (compile-error env "Invalid contextual unit link"))
               (let [name (elem link 0) selected (get references name)]
                (when-not (and selected (not (contains? seen name)) (not (local? env name))
                               (not= :local (get-in selected [:declaration :visibility]))
                               (contains? #{:function :value} (get-in selected [:declaration :kind])))
                 (compile-error env "Contextual unit link is not a unique selected global"))
                (a/binding-value (:reference selected))
                (conj seen name))))
          compiled (Enum/map_reduce links {}
                     (fn [link targets]
                      (let [name (elem link 0)
                            init (a/link-bindings (compile (elem link 1) (notail env)) targets)
                            variable (fresh-var name)
                            reference (get-in references [name :reference])]
                       (tuple {:name name :reference reference :slot variable :node init}
                              (assoc targets reference (a/var variable))))))
          body (a/link-bindings (compile-contextual-entry form env kind) (elem compiled 1))]
     {:version 2 :kind :compiled-contextual-unit :initializers (elem compiled 0)
      :steps (Enum/map (elem compiled 0) (fn [row] {:op :initialize :reference (:reference row)}))
      :entry body :exports (list)})))))

(defn compile-contextual-unit
 "Compile a complete selected unit to canonical ANF with no unresolved globals."
 [form env references links]
 (let [unit (prepare-contextual-unit form env references links)]
  (a/contextual-unit-entry unit)))

(defn compile-contextual-callable
 "Compile an explicitly parameterized selected expression to a closed callable.
  Constructor-session values are formal parameters, never free variables in a
  compiled unit. Dependency slots stay inside their parameter scope."
 ([form env references links parameters]
  (compile-contextual-callable form env references links parameters :expression))
 ([form env references links parameters kind]
 (when-not (contains? #{:expression :datum-macro} kind)
  (compile-error env "Invalid contextual callable kind"))
 (when-not (and (ec.core.types/list? parameters) (<= (count parameters) 255)
                (every? #(ec.core.types/binary? %) parameters) (= parameters (Enum/uniq parameters)))
  (compile-error env "Invalid contextual callable parameters"))
 (let [locals (Map/new (Enum/map parameters #(tuple % %)))
       unit (prepare-contextual-unit form (assoc env :locals locals) references links kind)
       body (a/contextual-unit-body unit (:entry unit))
       callable (a/fnn (list (a/clause (Enum/map parameters #(a/pvar %)) nil body)))]
  ;; Validate the actual closed callable before returning it. The constructor
  ;; interpreter supplies session-owned values at invocation; no native grant.
  (a/contextual-unit-entry {:version 2 :kind :compiled-contextual-unit
                           :initializers (list) :steps (list) :entry callable :exports (list)}))))

(defn compile-contextual
  "Compile an expanded expression through the canonical compiler. This analysis
   adapter preserves unresolved selected globals; complete unit preparation
   resolves them through ANF linkage before executable emission."
  [form env references]
  (with-fresh-names (fn [] (compile form (assoc env :contextual-bindings references)))))

(defn prepare-program-entry
  "Compile the selected unit with its expression scope, then represent run/0
   through the canonical declaration owner. No synthetic function grants recur
   scope or ambient prelinking."
  ([form env references] (prepare-program-entry form env references (list)))
  ([form env references links]
   (let [node (compile-contextual-unit form env references links)
         env (pos-env env (rn/node-pos form))
         clause (function-clause :run (list) nil node env)]
    (function-declaration "run" (list (tuple :fixed 0 :run clause)) nil env))))

(defn- unit-node-dependencies [node]
 ;; Reuse the executable grammar owner, including latent bodies and pattern
 ;; keys. Annotations and literal lookalikes cannot create dependencies.
 (Enum/uniq (Enum/flat_map (:edges (a/execution-dependencies (list node)))
  (fn [edge]
   (let [evidence (:evidence edge)]
    (if (and (= :captured-value (:kind edge)) (= :anf (get evidence 0)) (= :binding (get evidence 1)))
     (list (get evidence 2)) (list)))))))

(defn- unit-append-binding [row state]
 (let [row (select-keys row [:name :reference :slot :node])
       row (assoc row :node (a/link-bindings (:node row) (:targets state)))]
  (-> state
      (update :initializers #(conj % row))
      (update :steps #(conj % {:op :initialize :reference (:reference row)}))
      (assoc-in [:targets (:reference row)] (a/var (:slot row))))))

(defn- unit-require-function [reference table env state]
 (if (contains? (:targets state) reference) state
  (let [row (get table reference)]
   (when-not (and row (= :function (:kind row)))
    (compile-error env "Runtime initialization reads a value before its Source initialization"))
   (when (contains? (:active state) reference)
    (compile-error env "Cyclic runtime function initialization"))
   (let [state (reduce (fn [state dependency] (unit-require-function dependency table env state))
                 (update state :active #(conj % reference)) (unit-node-dependencies (:node row)))]
    (update (unit-append-binding row state) :active #(disj % reference))))))

(defn- unit-require-node [node table env state]
 (reduce (fn [state reference] (unit-require-function reference table env state))
         state (unit-node-dependencies node)))

(defn- class-binding-link? [value]
 (and (ec.core.types/map? value) (= :class-binding (:kind value))))

(defn- class-link-row [name selected data env]
 (when-not (and (ec.core.compare/= 1 (:version data))
                (= #{:version :kind :form :namespace :module :role} (set (keys data)))
                (ec.core.types/binary? (:namespace data))
                (ec.core.types/atom? (:module data)) (not (contains? #{nil true false} (:module data)))
                (= (:namespace data) (str (get-in selected [:declaration :namespace]))))
  (compile-error env "Invalid selected class binding link"))
 (let [source (class-declaration-source (:form data) (assoc env :ns (:namespace data)) (:module data))
       binding (first (filter #(= (:role data) (:role %)) (:bindings source)))
       declaration (:declaration selected) path (:path declaration)
       ordinal (first (filter #(= (:role data) (:role (elem % 0))) (Enum/with_index (:bindings source))))]
  (when-not (and binding (ec.core.types/list? path) (<= 1 (count path) 128)
                 (every? #(and (int? %) (<= 0 % 1073741823)) path)
                 (= (last path) (elem ordinal 1))
                 (= (:name binding) (:name declaration))
                 (= (:visibility source) (:visibility declaration))
                 (= (if (= :type (:role binding)) :value :function) (:kind declaration)))
   (compile-error env "Class link does not match its selected generated binding"))
  {:name name :reference (:reference selected) :kind :class-slot :slot (fresh-var name)
   :class-module (:module data) :class-data (dissoc data :role) :class-path (to-list (butlast path))
   :role (:role data) :source source}))

(defn- class-link-groups [rows env]
 (let [groups (Enum/group_by (Enum/filter rows #(= :class-slot (:kind %))) (fn [row] (:class-module row)))]
  (when (> (ec.core.collections.map/size groups) 128) (compile-error env "Too many contextual classes"))
  (Map/new (Enum/map (Enum/sort_by (Map/to_list groups) #(Atom/to_string (elem % 0)))
   (fn [entry]
    (let [module (elem entry 0) members (elem entry 1) first-row (first members)
          source (:source first-row) data (:class-data first-row)
          expected (:bindings source)
          _ (when-not (and (= (count expected) (count members))
                            (= (count members) (count (Enum/uniq (map :role members))))
                            (every? #(and (= data (:class-data %)) (= (:class-path first-row) (:class-path %))
                                          (= (get-in first-row [:reference :world]) (get-in % [:reference :world]))
                                          (= (get-in first-row [:reference :phase]) (get-in % [:reference :phase]))) members))
              (compile-error env "Incomplete or conflicting selected class binding group"))
          ordered (map (fn [binding]
                         (or (first (filter #(= (:role binding) (:role %)) members))
                             (compile-error env "Missing selected class binding role"))) expected)
          plan (class-initialization-plan source (assoc env :ns (:namespace data)))
          self-targets (Map/new (map (fn [row binding] (tuple (:reference row) (:node binding))) ordered (:bindings plan)))
          node (a/link-bindings (class-lexical-node plan) self-targets)]
     (tuple module {:module module :descriptor (:descriptor source) :rows ordered
                    :slot (fresh-var "class_frame") :node node})))))))

(defn- unit-append-class [group table env state]
 (when (contains? (:class-frames state) (:module group))
  (compile-error env "Repeated class initialization"))
 (let [state (unit-require-node (:node group) table env state)
       state (-> state
                 (update :class-frames #(conj % (:module group)))
                 (update :steps #(conj % {:op :capture :slot (:slot group)
                                          :node (a/link-bindings (:node group) (:targets state))})))]
  (Enum/reduce (Enum/with_index (:rows group)) state
   (fn [pair current]
    (let [row (elem pair 0) index (+ 1 (elem pair 1))
          row (assoc row :node (a/remote :erlang :element (list (a/lit index) (a/var (:slot group)))))]
     (unit-append-binding row current))))))

(defn- prepare-ordered-program-unit [env references links events]
 (with-fresh-names
  (fn []
   (let [env (checked-context-env (assoc env :contextual-bindings references))
         _ (when-not (and (ec.core.types/list? links) (ec.core.types/list? events))
             (compile-error env "Runtime initialization requires finite eager lists"))
         _ (BeamLisp.CompilerData/check_reader_data! (list links events))
         rows (Enum/map links
                (fn [link]
                 (when-not (and (ec.core.types/tuple? link) (= 2 (ec.core.collections.tuple/size link))
                                (ec.core.types/binary? (elem link 0)) (not= "" (elem link 0)))
                  (compile-error env "Invalid runtime initialization link"))
                 (let [name (elem link 0) descriptor (get references name)
                       reader (rn/node-form (elem link 1))
                       head (when (= :list (rn/node-tag reader)) (rn/node-form (first (rn/node-items reader))))]
                  (when-not (and descriptor (not (local? env name))
                                 (not= :local (get-in descriptor [:declaration :visibility]))
                                 (contains? #{:function :value} (get-in descriptor [:declaration :kind])))
                   (compile-error env "Runtime initialization is not a selected binding"))
                  (a/binding-value (:reference descriptor))
                  (if (class-binding-link? (elem link 1))
                   (class-link-row name descriptor (elem link 1) env)
                   (do
                  (when (and (= :function (get-in descriptor [:declaration :kind]))
                             (not (and (= :list (rn/node-tag reader))
                                       (= :symbol (rn/node-tag head)) (= "fn" (rn/node-name head)))))
                   (compile-error env "Runtime function initializer must be an actual function form"))
                  {:name name :reference (:reference descriptor) :kind (get-in descriptor [:declaration :kind])
                   :slot (fresh-var name) :node (compile (elem link 1) (notail env))})))))
         classes (class-link-groups rows env)
         table (Map/new (Enum/map rows #(tuple (:reference %) %)))
         names (Map/new (Enum/map rows #(tuple (:name %) (:reference %))))
         _ (when-not (and (ec.core.types/list? events) (= (count rows) (ec.core.collections.map/size table)) (= (count rows) (ec.core.collections.map/size names)))
             (compile-error env "Invalid runtime initialization table"))
         state (reduce
                 (fn [state event]
                  (case (:op event)
                   :initialize
                   (let [row (get table (get names (:name event)))]
                    (when-not (and row (not (contains? (:targets state) (:reference row))))
                     (compile-error env "Repeated or unknown runtime initializer"))
                    (if (= :class-slot (:kind row))
                     (unit-append-class (get classes (:class-module row)) table env state)
                     (unit-append-binding row (unit-require-node (:node row) table env state))))
                   :evaluate
                   (let [node (compile (:reader event) (notail env))
                         state (unit-require-node node table env state)]
                    (update state :steps #(conj % {:op :evaluate :node (a/link-bindings node (:targets state))})))
                   :capture
                   (let [node (compile (:reader event) (notail env))
                         state (unit-require-node node table env state)
                         slot (fresh-var "unit_result")]
                    (-> state
                        (update :steps #(conj % {:op :capture :slot slot :node (a/link-bindings node (:targets state))}))
                        (assoc :entry (a/var slot))))
                   (compile-error env "Unknown runtime initialization operation")))
                 {:initializers [] :steps [] :targets {} :active #{} :class-frames #{} :entry (a/lit nil)} events)
         state (reduce (fn [state row] (unit-require-function (:reference row) table env state)) state rows)]
    {:unit {:version 2 :kind :compiled-contextual-unit :initializers (to-list (:initializers state))
            :steps (to-list (:steps state)) :entry (:entry state) :exports (list)}
     :classes (map :descriptor (map second (Enum/sort_by (Map/to_list classes) #(Atom/to_string (elem % 0)))))}))))

(defn prepare-program-unit
 "Prepare one runtime unit graph and its canonical expression entry once.
  Export names are compiler-internal selected names derived by the catalog;
  values stay in the same lexical unit as their private dependencies."
 [form env references links exports events]
 (when-not (and (ec.core.types/list? exports) (= (count exports) (count (Enum/uniq exports))))
  (compile-error env "Invalid contextual export table"))
 (let [prepared (prepare-ordered-program-unit env references links events) unit (:unit prepared)
       targets (Map/new (Enum/map (:initializers unit) (fn [link] (tuple (:name link) (:reference link)))))
       exported (Enum/map exports
                  (fn [name]
                   (when-not (and (contains? targets name)
                                  (= :public (get-in references [name :declaration :visibility])))
                    (compile-error env "Contextual export is not a selected public runtime binding"))
                   (get targets name)))
       unit (assoc unit :exports exported)
       body (a/contextual-unit-entry unit)
       env (pos-env env (rn/node-pos form))
       clause (function-clause :run (list) nil body env)]
  {:unit unit :classes (:classes prepared) :declaration (function-declaration "run" (list (tuple :fixed 0 :run clause)) nil env)}))

(defn contextual-unit-factory
 "Project the same compiled graph as a first-class unit instance. Creating an
  instance executes its ordered module initialization once; its entry reads
  the captured result. These data grant no provenance, activation, admission
  or retirement authority."
 [unit]
 (a/contextual-unit-factory unit))

(defn contextual-unit-entry
 "Canonical ANF recipe projection, shared with phase facts and the factory."
 [unit] (a/contextual-unit-entry unit))

(defn contextual-unit-clauses
 "Physical factory/run ABI projected from the one compiled unit graph.
  The runtime adapter calls the factory and invokes its entry; it never
  recompiles Source, looks up a mutable var or initializes an export on call."
 [unit module]
 (when-not (and (ec.core.types/atom? module) (not (contains? #{nil true false} module)))
  (throw (ex-info "Invalid contextual unit module" {:kind :invalid-contextual-unit})))
 (let [instance (a/remote module :__bl_unit__ (list))
       entry (a/remote :maps :get (list (a/lit :entry) instance))]
  (list (function-clause :__bl_unit__ (list) nil (contextual-unit-factory unit) {})
        (function-clause :run (list) nil (a/invoke entry (a/empty-list-node)) {}))))

; ============================================================================
; Elixir-facing driver entry points (underscore names)
;
; These export from BeamLisp.Ns.Compiler under the SAME names the deleted
; genesis facade (lib/beam_lisp/compiler.ex) exported, so every host caller and
; every test reaches the self-hosted compiler with NO name churn and NO genesis
; behind them. The language now owns its own front door: read -> compile -> run.
; ============================================================================

(defn new_env
  "Host name for `new-env`: a fresh compile environment for namespace `ns`."
  [ns]
  (new-env ns))

(defn reset_fresh!
  "Host name for `reset-fresh!`: restart this process's fresh-name counter."
  []
  (reset-fresh!))

(defn with_fresh_names [action] (with-fresh-names action))

(defn prepare_class_declaration
 ([form env] (prepare-class-declaration form env))
 ([form env module] (prepare-class-declaration form env module)))

(defn prepare_function_declaration
  ([form env] (prepare-function-declaration form env))
  ([form env module] (prepare-function-declaration form env module)))

(defn prepare_program_entry
  ([form env references] (prepare-program-entry form env references))
  ([form env references links] (prepare-program-entry form env references links)))

(defn macroexpand_1
  "Host name for `macroexpand-1`: expand `form` once in namespace `ns`."
  [form ns]
  (macroexpand-1 form ns))

(defn prelink_defn
  "Host name for `prelink-defn`."
  [form ns]
  (prelink-defn form ns))


(defn- assert-native-evaluation! []
 ;; Old coherent recovery has no Source ingress helper. Current managed graphs
 ;; require it before preparation; this compatibility edge grants no Source.
 (when (ec.core.functions/exported? :Elixir.BeamLisp.Env :assert_native_framework_execution! 0)
  (BeamLisp.Env/assert_native_framework_execution!)))

(defn eval_form
  "Compile one reader `form` in `env` and RUN it, returning its value.

   The form compiles to bl-ANF, then eval-anf lowers it to a canonical module
   descriptor for run/0, compiles via descriptor->beam, loads the binary, and
   invokes run/0 — never interpreted — so `loop`/`recur` keep real
   tail-call optimisation. The module is KEPT loaded: a closure the form
   returns (a macro fn, a defn's value) lives in it."
  [form env]
  (assert-native-evaluation!)
  (let [node (compile form env)
        n (System/unique_integer (list :positive))
        modname (ec.data.codec/string-to-atom (str "Elixir.BeamLisp.Eval.M" n))]
    (lower/eval-anf modname node)))

(defn eval_form_record
  "`eval_form`, and also the form's compiled bytes and the namespace it ran
   between: `{:value v :beam b :module m}`. Used by the source recorder below."
  [form env]
  (assert-native-evaluation!)
  (let [node (compile form env)
        n (System/unique_integer (list :positive))
        modname (ec.data.codec/string-to-atom (str "Elixir.BeamLisp.Eval.M" n))
        r (lower/eval-anf-record modname node)]
    {:value (:value r) :beam (:beam r) :module modname}))

(defn settle-links!
  "Export definitions evaluated so far: one shim rebuild per namespace."
  []
  ; defs evaluated above may sit behind their shim's forwarding handler
  ; (Link/defvar skips per-def shim rebuilds, BUG-112): export them now, one
  ; rebuild per namespace for the whole source
  (when (ec.core.functions/exported? :Elixir.BeamLisp.Link :settle 0)
    (BeamLisp.Link/settle)))

(defn eval_string_forms
  "`eval_string`, and record what a REPLAY needs: for each form, its module,
   its compiled bytes, and the namespace it ran between. `run_eval_forms`
   re-runs those modules without reading or compiling again. Returns
   `{:value last :forms [{:module :beam :ns-before :ns-after} …]}`.

   Running the forms here is what makes compiling each one legal: a later form
   may use a macro or a link the earlier form established. The recording adds
   no effect of its own — the first evaluation is exactly `eval_string`'s."
  [source env file]
  (assert-native-evaluation!)
  (checked-context-env env)
  (BeamLisp.Env/in_ns (:ns env))
  (let [forms (BeamLisp.Ns.Reader/read_string source file)]
    (loop [remaining (to-list forms) value nil recorded []]
      (if (empty? remaining)
        (do (settle-links!) {:value value :forms recorded})
        (let [form (first remaining)
              ns-before (BeamLisp.Env/current_ns)
              r (eval_form_record form (assoc env :ns (BeamLisp.Env/current_ns)))]
          (recur (rest remaining) (:value r)
                 (conj recorded {:module (:module r) :beam (:beam r)
                                 :ns-before ns-before
                                 :ns-after (BeamLisp.Env/current_ns)})))))))

(defn run_eval_forms
  "Replay `eval_string_forms`'s record: bind each form's namespace, run its
   compiled module, bind the namespace it left behind, and return the last
   value. No form is read or compiled, and eval-anf's retention rule is
   unchanged (a closure-producing module stays loaded; the rest are released
   when run/0 returns)."
  [recorded]
  (let [v (reduce (fn [_ f]
                    (BeamLisp.Env/in_ns (:ns-before f))
                    (let [x (lower/run-eval-beam (:module f) (:beam f))]
                      (BeamLisp.Env/in_ns (:ns-after f))
                      x))
                  nil recorded)]
    (settle-links!)
    v))

(defn eval_string
  "Read, compile and evaluate every form in `source`; return the last value.

   `file` (or nil) is attached to each form's position metadata so generated
   modules and compile errors can name it. Enters `env`'s namespace first, and
   re-reads each form's namespace so mid-source `ns` switches take effect."
  [source env file]
  (:value (eval_string_forms source env file)))

(defn read_data
  "Read ONE top-level form of `source` as runtime DATA (never evaluated),
   atom-guarded. The single-form entry the model-tool path uses."
  [source]
  (BeamLisp.AtomGuard/check! source)
  (datum (BeamLisp.Ns.Reader/read_one source)))

(defn read_all_data
  "Read EVERY top-level form of `source` as runtime data — the plural of
   `read_data`, for files we wrote ourselves. Never evaluated, atom-guarded."
  [source]
  (BeamLisp.AtomGuard/check! source)
  ; eager list — read_all_data callers (the persist journal) index it concretely
  (to-list (map (fn [value] (datum value)) (to-list (BeamLisp.Ns.Reader/read_all source)))))

; ── hyphen-spelling aliases (public façade compatibility) ───────────────────
; The underscore forms above are the primary implementations; these aliases
; preserve the hyphenated spellings that external callers and the old
; compiler.bl delegation shim exported.
(defn eval-form [form env] (eval_form form env))
(defn eval-string [source env file] (eval_string source env file))
(defn read-data [source] (read_data source))
(defn read-all-data [source] (read_all_data source))
