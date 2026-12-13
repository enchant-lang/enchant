; typed.bl — MVP-A: the beam-lisp type checker.
;
; Graduated from research/p1_lattice + research/p2_positions +
; research/p3_guards after their questions were answered:
;   P1: tag lattice is small, fast, catches real shapes, 0 FPs.
;   P2: FormMeta positions survive end-to-end; macros whitelisted, never
;       expanded; evidence table {[line col] -> tagset} + hover.
;   P3: real corpus (guards.bl, destructuring.bl) checks silent; clause
;       reachability fires on dead clauses.
;
; Contract: sound warnings only. Unknown means silent (and, when the
; deferred-constraint list lands, retryable after later loads).
; A type is a SET OF TAGS. Meet is intersection; a disjoint meet at a
; required position is the one thing we warn about.
;
; Entry points:
;   (typed/check-source src ns)  -> {:warnings [...] :evidence {...}}
;   (typed/hover ev line col)    -> human-readable type at a position
;
; Spike-grade honesty: warnings/evidence live in atoms (the production
; checker will thread them); the macro whitelist is small by design.

(ns typed
  (:require [reader-node :as rn] [compiler] [diag] [system.js :as native-js]))

(def all-tags #{:int :float :kw :string :bool :map :vec :set :fn :nil :sym :seq :list :js-object :js-array :undefined})
(def any all-tags)
(def never #{})

(defn t-union [a b] (set (concat a b)))
(defn t-meet [a b] (set (filter (fn [t] (contains? a t)) b)))
(defn t-sub? [a b] (every? (fn [t] (contains? b t)) a))

; Type EXPRESSIONS (P0 convention: annotations are data).
;   int, string, …     a tag
;   number             int ∪ float
;   any                the top
;   (U a b …)          a union
;   (fn [a…] r)        fn — shallow in v1: the tag, not the columns
(defn type-expr [e]
  (cond
    (and (symbol? e) (= (str e) "any"))    any
    (and (symbol? e) (= (str e) "number")) #{:int :float}
    (symbol? e)
      (let [t (keyword (str e))]
        (if (contains? all-tags t) #{t} any))
    (and (list? e) (= (str (first e)) "U"))
      (reduce (fn [acc x] (t-union acc (type-expr x))) never (rest e))
    :else any))

; --- guard narrowing ---------------------------------------------------------
;
; The whitelist. Each predicate maps to the EXACT tag set it accepts, so
; both branches are sound: then = meet, else = difference. An unlisted
; guard narrows nothing, warns nothing.

(def guard-tags
  {'int?     #{:int}
   'float?   #{:float}
   'number?  #{:int :float}
   'string?  #{:string}
   'keyword? #{:kw}
   'symbol?  #{:sym}
   'map?     #{:map}
   'vector?  #{:vec}
   'set?     #{:set}
   'fn?      #{:fn}
   'boolean? #{:bool}
   'nil?     #{:nil}
   'list?    #{:list}
   'seq?     #{:seq :list}
   ; Value predicates do not claim an entire type. In particular, a false
   ; zero?/pos?/neg? branch still contains numbers, so subtraction is unsound.
   'some?    #{:int :float :kw :string :bool :map :vec :set :fn :sym :js-object :js-array :undefined}})

(defn t-diff [a b] (set (filter (fn [t] (not (contains? b t))) a)))

(defn lit-type [x]
  (cond
    (int? x)     #{:int}
    (float? x)   #{:float}
    (string? x)  #{:string}
    (keyword? x) #{:kw}
    (symbol? x)  #{:sym}
    (= x true)   #{:bool}
    (= x false)  #{:bool}
    (nil? x)     #{:nil}
    (map? x)     #{:map}
    (vector? x)  #{:vec}
    (list? x)    #{:list}
    (set? x)     #{:set}
    (fn? x)      #{:fn}
    :else        any))

; --- the driver: annotations flow through the REAL pipe (P0) ------------------
;
; The demo file is run first (its defs + ^ meta land in Env), then checked
; from source data. Signatures come from Env.meta — nothing is re-declared
; for the checker's benefit.

(defn sigs-from-env
  "The {name → {:args [tagset…] :ret tagset}} table for `ns`, from the
   ^{:args :ret} metadata the compiler already stores (P0)."
  [ns]
  (reduce
    (fn [acc name]
      (let [m (BeamLisp.Env/meta ns name)]
        (if (and (not (= m :error)) (contains? (second m) :args))
          (let [mm (second m)]
            (assoc acc name
                   {:args (into [] (map type-expr (:args mm)))
                    :ret  (type-expr (:ret mm))}))
          acc)))
    {}
    (BeamLisp.Env/public_names ns)))

; A small core seed table — P6 owns the full survey; the spike seeds only
; what the demo calls.
(def core-sigs
  {"+"    {:args [#{:int :float} #{:int :float}] :ret #{:int :float}}
   "*"    {:args [#{:int :float} #{:int :float}] :ret #{:int :float}}
   "str"  {:args [any] :ret #{:string}}
   "get"  {:args [#{:map :vec :set} any] :ret any}
   "-"    {:args [#{:int :float} #{:int :float}] :ret #{:int :float}}
   "count" {:args [any] :ret #{:int}}
   "max"  {:args [#{:int :float} #{:int :float}] :ret #{:int :float}}
   "pr-str" {:args [any] :ret #{:string}}
   "println" {:args [any] :ret #{:nil}}})

; P6: the empirical seed tables. Format = the one P1 established:
; {"name" {:args [tagset…] :ret tagset}}. SOUND-CONSERVATIVE: a fn is
; seeded only when its return tag is certain (verified against the
; runtime, research/p6_interop); anything doubtful stays unseeded, which
; means any, which means silent. Elixir-module seeds key on the exact
; "Module/fn" string the reader produces for interop heads.

(def collection-callback-tags
  "The runtime's callable data values, as well as ordinary functions."
  #{:fn :kw :map :vec :set})

(def core-seeds-v2
  {"map"      {:args [collection-callback-tags any] :ret #{:seq}}
   "filter"   {:args [collection-callback-tags any] :ret #{:seq}}
   "remove"   {:args [collection-callback-tags any] :ret #{:seq}}
   "keep"     {:args [collection-callback-tags any] :ret #{:seq}}
   "mapcat"   {:args [collection-callback-tags any] :ret #{:seq}}
   "concat"   {:args [any] :ret #{:seq}}
   "take"     {:args [#{:int} any] :ret #{:seq}}
   "drop"     {:args [#{:int} any] :ret #{:seq}}
   "distinct" {:args [any] :ret #{:seq}}
   "dedupe"   {:args [any] :ret #{:seq}}
   "reverse"  {:args [any] :ret #{:seq}}
   "range"    {:args [] :ret #{:seq}}
   "repeat"   {:args [any] :ret #{:seq}}
   "iterate"  {:args [collection-callback-tags any] :ret #{:seq}}
   "keys"     {:args [#{:map}] :ret #{:seq}}
   "vals"     {:args [#{:map}] :ret #{:seq}}
   "sort"     {:args [any] :ret #{:list}}
   "mapv"     {:args [collection-callback-tags any] :ret #{:vec}}
   "filterv"  {:args [collection-callback-tags any] :ret #{:vec}}
   "vec"      {:args [any] :ret #{:vec}}
   "vector"   {:args [] :ret #{:vec}}
   "name"     {:args [any] :ret #{:string}}
   "keyword"  {:args [any] :ret #{:kw}}
   "symbol"   {:args [any] :ret #{:sym}}
   "boolean"  {:args [any] :ret #{:bool}}
   "not"      {:args [any] :ret #{:bool}}
   "contains?" {:args [any any] :ret #{:bool}}
   "empty?"   {:args [any] :ret #{:bool}}
   "every?"   {:args [collection-callback-tags any] :ret #{:bool}}
   "inc"      {:args [#{:int :float}] :ret #{:int :float}}
   "dec"      {:args [#{:int :float}] :ret #{:int :float}}
   "abs"      {:args [#{:int :float}] :ret #{:int :float}}
   "merge"    {:args [#{:map}] :ret #{:map}}
   "assoc"    {:args [#{:map}] :ret #{:map}}
   "dissoc"   {:args [#{:map}] :ret #{:map}}
   "select-keys" {:args [#{:map} any] :ret #{:map}}
   "zipmap"   {:args [any any] :ret #{:map}}
   "set"      {:args [any] :ret #{:set}}
   "pr-str"   {:args [] :ret #{:string}}
   "join"     {:args [any any] :ret #{:string}}
   "apply"    {:args [#{:fn}] :ret any}})

(def host-seeds
  {"String/upcase"   {:args [#{:string}] :ret #{:string}}
   "String/downcase" {:args [#{:string}] :ret #{:string}}
   "String/trim"     {:args [#{:string}] :ret #{:string}}
   "String/split"    {:args [#{:string}] :ret #{:list}}
   "String/length"   {:args [#{:string}] :ret #{:int}}
   "String/contains?" {:args [#{:string} any] :ret #{:bool}}
   "Map/get"         {:args [#{:map} any] :ret any}
   "Map/keys"        {:args [#{:map}] :ret #{:list}}
   "Map/values"      {:args [#{:map}] :ret #{:list}}
   "Map/merge"       {:args [#{:map} #{:map}] :ret #{:map}}
   "Enum/sum"        {:args [any] :ret #{:int :float}}
   "Enum/map"        {:args [any #{:fn}] :ret #{:list}}
   "Enum/count"      {:args [any] :ret #{:int}}
   "Enum/join"       {:args [any] :ret #{:string}}
   "Enum/sort"       {:args [any] :ret #{:list}}
   "Enum/filter"     {:args [any #{:fn}] :ret #{:list}}
   "Enum/reduce"     {:args [any any #{:fn}] :ret any}
   "Base/encode64"   {:args [#{:string}] :ret #{:string}}
   "Base/decode64"   {:args [#{:string}] :ret any}
   "File/read"       {:args [#{:string}] :ret any}
   "File/write"      {:args [#{:string} any] :ret any}
   "length"          {:args [any] :ret #{:int}}
   "datom/pull"             {:args [any any any] :ret #{:map :nil}}
   "datom/pull-many"        {:args [any any any] :ret #{:vec}}
   "datom/datoms"           {:args [any #{:kw}] :ret #{:vec}}
   "datom/count-datoms"     {:args [any #{:kw}] :ret #{:int}}
   "datom/eids-by"          {:args [any #{:kw} any] :ret #{:vec}}
   "datom/entity"           {:args [any any] :ret #{:map :nil}}
   "datom/basis-t"          {:args [any] :ret #{:int}}
   "auth/prepare"           {:args [any any] :ret #{:map :nil}}
   "auth/authorize"         {:args [any any #{:map}] :ret #{:map}}
   "auth/authorize-prepared" {:args [any #{:map}] :ret #{:map}}})



; --- node plumbing -----------------------------------------------------------
;
; Reader nodes are Elixir tuples: {:meta, node, pos} / {:list, items} /
; {:vector, items} / {:symbol, name} / {:map, pairs}. Scalars pass through.

; The node accessors and builders now live in reader-node.bl, shared with
; the codebase indexer and the self-hosted compiler so all three agree on
; what a reader node IS. These thin forwarders keep typed's own call sites
; (which say node-tag, node-form, … unqualified) working unchanged.
(defn node-tag [n] (rn/node-tag n))
(defn node-form [n] (rn/node-form n))
(defn node-items [n] (rn/node-items n))
(defn node-pos [n] (rn/node-pos n))
(defn node-name [n] (rn/node-name n))
(defn ->tuple [xs] (rn/->tuple xs))
(defn sym-node [s] (rn/sym-node s))
(defn list-node [items] (rn/list-node items))
(defn meta-node [n pos] (rn/meta-node n pos))

(defn ordinary-bound-names
  "Ordinary top-level bindings shadow ambient macros and core signatures."
  [forms]
  (reduce (fn [out node]
            (let [form (node-form node)]
              (if (= :list (node-tag form))
                (let [items (node-items form) head (node-form (first items))
                      name (when (= :symbol (node-tag head)) (node-name head))]
                  (if (and name (not= name "defmacro")
                           (or (String/starts_with? name "def") (= name "declare")))
                    (reduce (fn [acc n]
                              (let [n (node-form n)]
                                (if (= :symbol (node-tag n)) (conj acc (node-name n)) acc)))
                            out (if (= name "declare") (rest items) (take 1 (rest items)))) out)) out)))
          #{} forms))

; --- state --------------------------------------------------------------------

; Per-CALL state, stashed in the process dictionary. These atoms were VM-global
; ((def warnings (atom []))) and check-source-with never reset them, so every
; typed check in a VM accumulated into the NEXT caller's report — the suite's
; phantom diagnostics (BUG-041: six warnings from a source the caller never
; checked). ward forks share an atom through the env chain, so scoping by env
; would not have been enough; the process is the unit ward actually isolates.

(def ^:private state-key :bl-typed-check-state)
(def ^:private ambient-key :bl-typed-ambient-state)

(defn- fresh-state [] {:warnings (atom []) :evidence (atom {})})

(defn- state
  "The current check's {:warnings :evidence} atoms, installed by
   check-source-with. Outside a check, the PROCESS-ambient pair: an engine
   warning recorded between checks (a positionless diagnostic the compiler
   could not place) belongs to this process's session, not to a shared VM
   table — ward gives every file its own worker process, so ambient state is
   file-scoped in a suite and session-scoped in a live editor."
  []
  ; erlang/get's miss is the atom :undefined, not nil — some? alone would
  ; accept it and (:warnings :undefined) is nil (measured: swap! on nil).
  (let [s (ec.system.process/pdict-get state-key)]
    (if (or (nil? s) (ec.core.compare/= s :undefined))
      (let [a (ec.system.process/pdict-get ambient-key)]
        (if (or (nil? a) (ec.core.compare/= a :undefined))
          (let [fresh (fresh-state)]
            (ec.system.process/pdict-put ambient-key fresh)
            fresh)
          a))
      s)))

(defn ambient-warnings
  "The warnings this PROCESS recorded outside any check — the engine's
   session table. lsp/diagnostics merges them so a positionless engine
   diagnostic reaches the wire instead of vanishing (or crashing didOpen)."
  []
  (let [a (ec.system.process/pdict-get ambient-key)]
    (if (or (nil? a) (ec.core.compare/= a :undefined))
      []
      (deref (:warnings a)))))

(defn warn!
  "Record a diagnostic of the given KIND about FORM at POS — a VALUE in the
   tree's one diagnostic shape (diag.bl), never a formatted sentence. The kind
   is what a consumer dispatches on, the positions are what a renderer
   underlines, the form is the source as the user wrote it. Severity :warning:
   the checker reports provable facts, it does not stop a program.

   A positionless warning (the engine's, when a form carries no :ann) keeps
   line 0 / col 0 — the vocabulary's sentinel for a missing source location,
   which is a case the editor's diagnostic list must still carry."
  ;; NB: no backticks in this docstring, and that is not style. The boot tier is
  ;; rebuilt BY THE FLOOR — a previous generation's reader — so a tier source has
  ;; to be readable by an older reader than the one in this tree. The floor's
  ;; string scanner loses its place at a backtick inside a string, which turned
  ;; this docstring into a form carrying bare symbols (no, source, location) and
  ;; crashed the compiler in node-items on a one-letter argument, naming neither
  ;; this file nor this form (measured, BUG-090). This paragraph itself was left
  ;; as bare code by 0e5e114a — the un-commented note is what kept the tier from
  ;; compiling; a comment is the shape that survives the floor's reader.
  [kind msg pos form]
  (swap! (:warnings (state))
         (fn [ws]
           (conj ws
                 (diag/warning kind msg
                               (if (nil? pos) {:line 0 :col 0} pos)
                               {:form (pr-str form)})))))

(defn record! [pos type]
  (if (nil? pos)
    nil
    (swap! (:evidence (state)) (fn [ev] (assoc ev [(:line pos) (:col pos)] type)))))

; --- the walker -----------------------------------------------------------------

(declare walk)

(defn- shadowed-call? [env name]
  (or (contains? env name) (contains? (:shadowed (state)) name)))

(defn- walk-template
  "Template constructors are data; only unquoted expressions execute. Mirrors synq."
  [sigs env node]
  (let [form (node-form node) tag (node-tag form)]
    (cond
      (= tag :meta) (walk-template sigs env form)
      (= tag :list)
        (let [items (node-items form) head (node-form (first items))
              name (when (= :symbol (node-tag head)) (node-name head))]
          (if (contains? #{"unquote" "unquote-splicing"} name)
            (walk sigs env (second items))
            (reduce (fn [_ n] (walk-template sigs env n)) nil items)))
      (contains? #{:vector :set} tag)
        (reduce (fn [_ n] (walk-template sigs env n)) nil (node-items form))
      (= tag :map)
        (reduce (fn [_ pair]
                  (walk-template sigs env (elem pair 0))
                  (walk-template sigs env (elem pair 1))) nil (node-items form))
      :else nil)))

(defn eff-pos
  "Position for warnings: the node's own, else the enclosing meta
   wrapper's (threaded through the env by the :meta case — synthesized
   nodes from threading honestly have none of their own)."
  [env node]
  (let [p (node-pos node)]
    (if (nil? p) (:__pos env) p)))

(defn binding-key
  "A contextual ANF reference is keyed by its selected binding and phase.
   Its printed spelling never borrows a legacy name-based fact."
  [n]
  (when (ec.core.types/map? n) (get-in n [:ann :binding-reference :id])))

(defn sym-type [env n]
  (get env (or (binding-key n) (node-name n)) any))

(defn call-sig [sigs n] (get sigs (or (binding-key n) (node-name n)) nil))

(def ^:private callable-tags
  "The types a value of which can be CALLED — `RT.invoke/2`'s clause list in
   type words. A head whose inferred type is disjoint from this set cannot be
   called at all."
  #{:fn :kw :map :vec :set})

(defn- ifn-kind
  "The type tag as the arity table names it. `:vec` is the one that differs:
   the reader and the type checker say `vec`, the invoke table says `vector`."
  [t]
  (if (= t :vec) "vector" (name t)))

(defn- arity-words [allowed]
  (let [as (sort (into [] allowed))]
    (if (= 1 (count as)) (str (first as)) (join " or " (to-list (map str as))))))

(defn- check-head-callable
  "Warn when a computed HEAD cannot be called, or cannot take this many
   arguments.

   This is the layer neither of the others can reach. `compile-call` refuses a
   head it can READ and `invoke/2` refuses a value it is handed, but the head
   that is a NAME — `(count (sigs))`, one paren too many — is invisible to
   both until the call is reached. Inference already knows a `let`-bound
   literal's type, so seeing it costs one lookup here.

   It warns rather than refuses, and it stays silent about `any`: inference is
   sound but partial, and a checker that can be WRONG about a correct program
   is worse than a quiet one.

   The message is built from TYPES, not from a value — a checker has only the
   type — in the same shape the runtime uses, so the two read as one story:
   what was called, with how many arguments, and what it takes."
  [env head arg-types pos whole]
  (let [t (sym-type env head)
        n (count arg-types)
        nm (node-name head)]
    (if (= t any)
      nil
      (let [callable (t-meet t callable-tags)]
        (if (empty? callable)
          (warn! :not-callable
                 (str nm " is " (pr-str (sort (into [] t))) ", which cannot be called")
                 pos whole)
          ; The arities come from the invoke table, asked per type. A fn (and
          ; a handle) answers nil there — "its arity is not the type's
          ; business" — so a union that may hold one is never arity-checked:
          ; `(get handlers :create)` is such a union, and `(performer shared
          ; payload principal)` in live/socket.bl calls one of those correctly
          ; with three arguments. The corpus scan is what caught that.
          (let [arities (map (fn [k] (get (compiler/invocation-arities) (ifn-kind k))) callable)
                unknown (some (fn [a] (nil? a)) arities)
                allowed (set (mapcat (fn [a] (or a (list))) arities))]
            (if (and (not unknown)
                     (seq allowed)
                     (not (contains? allowed n)))
              (warn! :arity
                     (str nm " is called with " n " argument" (if (= 1 n) "" "s")
                          " — a " (join " or " (to-list (map str (sort (to-list callable)))))
                          " takes " (arity-words allowed))
                     pos whole)
              nil)))))))

(defn- predicate-tags [env name]
 ;; A spelling borrows Core facts only while it still denotes Core. Local
 ;; values and source definitions must never inherit a builtin's refinement.
 (when-not (or (contains? env name) (contains? (:shadowed (state)) name))
  (get guard-tags (symbol name))))

(defn- observe-call! [head actual signature pos]
 (when-let [collector (:obligations (state))]
  (let [declared (:args signature)
        pairs (map (fn [a d] [a d]) actual declared)
        refused (some (fn [[a d]] (and (seq a) (empty? (t-meet a d)))) pairs)
        proved (and signature (= (count actual) (count declared))
                    (every? (fn [[a d]] (t-sub? a d)) pairs))]
   (swap! collector conj
    {:status (cond refused :refused proved :proved :else :unknown)
     :reason (cond refused :disjoint-argument-type proved :signature-constraint
                    (nil? signature) :signature-unavailable
                    (not= (count actual) (count declared)) :arity-required
                    :else :argument-type)
     :callee (if (= :symbol (node-tag head)) (node-name head) "<dynamic>")
     :position (diag/whole pos) :actual actual :declared declared}))))


;; ── schema-aware Datom typing ────────────────────────────────────────

(def ^:private SCHEMA-VALUE-TAGS
  {:db.type/string  #{:string}
   :db.type/long    #{:int}
   :db.type/double  #{:float}
   :db.type/float   #{:float}
   :db.type/boolean #{:bool}
   :db.type/keyword #{:kw}
   :db.type/ref     #{:int}
   :db.type/instant #{:int}})

(defn schema-type-map
  "Build `{attr-kw {:value-tags #{...} :pulled-tags #{...} :unique? bool :indexed? bool :many? bool}}`
   from a sequence of Datom schema definition maps."
  [schema-defs]
  (reduce
    (fn [m d]
      (let [ident (:db/ident d)]
        (if (keyword? ident)
          (let [vtags (get SCHEMA-VALUE-TAGS (:db/valueType d) any)
                many? (= :db.cardinality/many (:db/cardinality d))
                ptags (t-union (if many? #{:vec} vtags) #{:nil})
                uniq? (some? (:db/unique d))
                idx?  (or (= true (:db/index d)) uniq? (= :db.type/ref (:db/valueType d)))]
            (assoc m ident {:value-tags vtags :pulled-tags ptags
                            :unique? uniq? :indexed? idx? :many? many?}))
          m)))
    {}
    (or schema-defs [])))

(defn- kw-of-node [n]
  (let [f (node-form n)]
    (when (= :keyword (node-tag f))
      (let [nm (node-name f)]
        (keyword (if (and (string? nm) (String/starts_with? nm ":"))
                   (subs nm 1 (count nm))
                   nm))))))

(defn- schema-node-type [env n]
  (let [f (node-form n)
        tag (node-tag f)]
    (cond
      (= tag :keyword) #{:kw}
      (= tag :symbol)  (get env (node-name f) any)
      (= tag :vector)  #{:vec}
      (= tag :map)     #{:map}
      (= tag :set)     #{:set}
      :else            (lit-type f))))

(defn- check-datom-schema-call! [schema env hname args arg-types pos whole]
  (when (seq schema)
    (let [cname (let [i (index-of hname "/")]
                  (if (some? i) (subs hname (+ i 1) (count hname)) hname))]
      ;; 1. Lookup ref [:attr val] in pull (arg 2) or entity (arg 1)
      (when (or (and (= cname "pull") (>= (count args) 3))
                (and (= cname "entity") (>= (count args) 2)))
        (let [e-node (if (= cname "pull") (nth args 2) (nth args 1))
              ef (node-form e-node)]
          (when (and (= :vector (node-tag ef)) (= 2 (count (node-items ef))))
            (let [ref-items (into [] (node-items ef))
                  a (kw-of-node (get ref-items 0))
                  spec (when a (get schema a))]
              (when spec
                (when-not (:unique? spec)
                  (warn! :non-unique-lookup-ref
                         (str hname ": lookup ref " (pr-str a)
                              " is not :db/unique in schema")
                         (or (node-pos e-node) pos) e-node))
                (let [v-node (get ref-items 1)
                      vt (schema-node-type env v-node)]
                  (when (and (not= vt any) (empty? (t-meet vt (:value-tags spec))))
                    (warn! :schema-type-mismatch
                           (str hname ": lookup ref " (pr-str a) " expects "
                                (pr-str (sort (into [] (:value-tags spec))))
                                ", got " (pr-str (sort (into [] vt))))
                           (or (node-pos v-node) pos) v-node))))))))
      ;; 2. (datom/eids-by db :attr val)
      (when (and (= cname "eids-by") (>= (count args) 3))
        (let [a (kw-of-node (nth args 1))
              spec (when a (get schema a))
              actual (get arg-types 2 nil)]
          (when spec
            (when-not (:indexed? spec)
              (warn! :unindexed-eids-by
                     (str hname ": attribute " (pr-str a)
                          " is not indexed (:db/index true / :db/unique / ref)")
                     pos whole))
            (when (and (some? actual) (not (empty? actual))
                       (empty? (t-meet actual (:value-tags spec))))
              (warn! :schema-type-mismatch
                     (str hname ": attribute " (pr-str a) " expects "
                          (pr-str (sort (into [] (:value-tags spec))))
                          ", got " (pr-str (sort (into [] actual))))
                     pos whole))))))))

(defn walk-call [sigs env items pos whole]
  (let [head (first items)
        args (into [] (rest items))
        arg-types (into [] (map (fn [a] (walk sigs env a)) args))]
    (if (= :keyword (node-tag (node-form head)))
      (if (and (= 1 (count arg-types))
               (empty? (t-meet (first arg-types) #{:map})))
        (warn! :keyword-call
               (str "keyword " (node-name (node-form head))
                    " called on a value that is provably not a map")
               pos whole)
        nil)
      nil)
    (if (= :symbol (node-tag head))
      (let [hname (node-name head)
            schema (or (:__schema env) (:schema (ec.system.process/pdict-get state-key)))
            _ (when schema (check-datom-schema-call! schema env hname args arg-types pos whole))
            sig (when-not (contains? env hname) (call-sig sigs head))]
        (observe-call! head arg-types sig pos)
        (if (nil? sig)
          (do (check-head-callable env head arg-types pos whole) any)
          (do
            (doall
              (map-indexed
                (fn [i declared]
                  (let [actual (get arg-types i nil)]
                    (if (and (some? actual) (not (empty? actual))
                             (empty? (t-meet actual declared)))
                      (warn! :type-mismatch
                             (str (node-name head) ": argument " (+ i 1) " is "
                                  (pr-str (sort (into [] actual)))
                                  ", declared "
                                  (pr-str (sort (into [] declared))))
                             pos whole)
                      nil)))
                (:args sig)))
            (if (and (= "get" hname) (>= (count args) 2) (or (:__schema env) (:schema (ec.system.process/pdict-get state-key))))
              (if-let [spec (get (or (:__schema env) (:schema (ec.system.process/pdict-get state-key))) (kw-of-node (nth args 1)))]
                (:pulled-tags spec)
                (:ret sig))
              (:ret sig)))))
      (do
        (observe-call! head arg-types nil pos)
        (if-let [spec (and (= :keyword (node-tag (node-form head)))
                           (>= (count args) 1)
                           (get (or (:__schema env) (:schema (ec.system.process/pdict-get state-key))) (kw-of-node head)))]
          (:pulled-tags spec)
          any)))))

(defn walk-if [sigs env items pos whole]
  (let [test (second items)
        then (nth items 2)
        else (get (into [] items) 3 nil)]
    (walk sigs env test)
    (let [[then-env else-env]
          (if (and (= :list (node-tag (node-form test)))
                   (= 2 (count (node-items test)))
                   (= :symbol (node-tag (node-form (first (node-items test)))))
                   (= :symbol (node-tag (node-form (second (node-items test))))))
            (let [pred (node-name (first (node-items test)))
                  x    (node-name (second (node-items test)))
                  tags (predicate-tags env pred)]
              (if (nil? tags)
                [env env]
                (let [cur (get env x any)
                      in  (t-meet cur tags)
                      ;; A nonzero number is still numeric. Only a full type
                      ;; predicate licenses removing the whole type on false.
                      out (if (contains? #{"zero?" "pos?" "neg?"} pred) cur (t-diff cur tags))]
                  (if (empty? in)
                    (warn! :unreachable-branch
                           (str "branch unreachable: " x " is provably not "
                                (pr-str (sort (into [] tags))))
                           (let [p (node-pos test)] (if (nil? p) (:__pos env) p))
                           test)
                    nil)
                  [(assoc env x in) (assoc env x out)])))
            [env env])]
      (t-union (walk sigs then-env then)
                 (if (nil? else) never (walk sigs else-env else))))))

(defn walk-let [sigs env bindings body]
  (let [bs (node-items (node-form bindings))
        env2 (loop [xs bs e env]
               (if (empty? xs)
                 e
                 (recur (rest (rest xs))
                        (assoc e (node-name (first xs))
                                 (walk sigs e (second xs))))))]
    (reduce (fn [_ b] (walk sigs env2 b)) never body)))

; Threading: (-> x (f a) g) is walked AS (g (f x a)) — but every
; synthesized call borrows the position of the form the user wrote.
; This is the InfoTree move: elaborated, position-attributed.

(defn desugar-thread
  "Returns the nested call the thread means, with each synthesized call
   wrapped in {:meta, _, pos} carrying the position of the STEP the user
   wrote — InfoTree-style: elaborated, position-attributed. `first?`:
   -> inserts at arg 1, ->> at the end."
  [first? x steps]
  (loop [acc x
         ss steps]
    (if (empty? ss)
      acc
      (let [s (first ss)
            pos (node-pos s)
            core (node-form s)]
        (if (= :list (node-tag core))
          (let [its (node-items core)
                args (if first?
                       (concat [(first its)] [acc] (rest its))
                       (concat [(first its)] (rest its) [acc]))
                syn (list-node (apply list args))]
            (recur (if (nil? pos) syn (meta-node syn pos))
                   (rest ss)))
          (let [syn (list-node (list s acc))]
            (recur (if (nil? pos) syn (meta-node syn pos))
                   (rest ss))))))))

(defn walk-cond [sigs env pairs]
  (loop [ps pairs acc never]
    (if (empty? ps)
      acc
      (do
        (walk sigs env (first ps))
        (recur (rest (rest ps))
               (t-union acc (walk sigs env (second ps))))))))

(def specials #{"if" "let" "do" "fn" "quote" "loop"})

(defn walk [sigs env node]
  (let [tag (node-tag node)]
    (cond
      (= tag :meta)
        (let [pos (node-pos node)
              ty  (walk sigs (assoc env :__pos pos)
                        (second (ec.core.collections.tuple/to-list node)))]
          (record! pos ty)
          ty)

      (= tag :symbol) (sym-type env node)

      (= tag :vector)
        (do (doall (map (fn [x] (walk sigs env x)) (node-items node)))
            #{:vec})

      (= tag :keyword) #{:kw}

      (= tag :set)
        (do (doall (map (fn [x] (walk sigs env x)) (node-items node)))
            #{:set})

      (= tag :map)
        (do (doall (map (fn [p] (walk sigs env (second (ec.core.collections.tuple/to-list p))))
                        (node-items node)))
            #{:map})

      (= tag :list)
        (let [items (node-items node)
              head  (first items)
              pos   (eff-pos env node)
              hname (if (= :symbol (node-tag head)) (node-name head) "")]
          (cond
            (= hname "js/native")
              (do (walk sigs env (second items))
                  (if (= :vector (node-tag (node-form (second items)))) #{:js-array} #{:js-object}))
            (= hname "if")   (walk-if sigs env items pos node)
            (= hname "let")  (walk-let sigs env (second items) (rest (rest items)))
            (= hname "do")   (reduce (fn [_ b] (walk sigs env b)) never (rest items))
            (= hname "quote") #{:sym}
            (= hname "syntax-quote")
              (do (walk-template sigs env (second items)) any)

            (shadowed-call? env hname) (walk-call sigs env items pos node)

            ; whitelisted macros — walked structurally, NEVER expanded
            (= hname "when")
              (walk-if sigs env
                       (apply list [head (second items)
                                    (list-node
                                      (apply list
                                             (concat [(sym-node "do")]
                                                     (rest (rest items)))))])
                       pos node)
            (= hname "when-not")
              (walk-if sigs env
                       (list head (second items) nil
                             (list-node
                               (apply list
                                      (concat [(sym-node "do")]
                                              (rest (rest items))))))
                       pos node)
            (= hname "cond") (walk-cond sigs env (rest items))
            (= hname "and")
              (do (doall (map (fn [x] (walk sigs env x)) (rest items)))
                  (t-union #{:bool} any))
            (= hname "or")
              (do (doall (map (fn [x] (walk sigs env x)) (rest items)))
                  any)
            (= hname "->")
              (walk sigs env (desugar-thread true (second items) (rest (rest items))))
            (= hname "->>")
              (walk sigs env (desugar-thread false (second items) (rest (rest items))))

            (= hname "doseq")
              (let [bs (node-items (node-form (second items)))
                    coll (second bs)
                    _    (walk sigs env coll)
                    env2 (bind-pattern env (first bs) any)]
                (doall (map (fn [b] (walk sigs env2 b)) (rest (rest items))))
                #{:nil})

            ; Raw Source does not select a transformer or grant its execution.
            ; An unknown head may be syntax whose operands are data: neither
            ; load its provider nor diagnose those operands as runtime calls.
            ; Selected expansion belongs to the contextual compiler pipeline.
            :else
              (if (and (= :symbol (node-tag head))
                       (not (contains? env hname))
                       (nil? (call-sig sigs head)))
                (do (observe-call! head (mapv (fn [_] any) (rest items)) nil pos)
                    any)
                (walk-call sigs env items pos node))))

      :else (lit-type node))))

; --- P3: patterns, clauses, reachability ------------------------------------------
;
; bind-pattern: destructuring binds without lying. A pattern gives no
; tag information about its targets at this tier (map VALUES are any),
; so every bound symbol gets the value's type or any — sound, silent.

(defn bind-pattern [env pat ty]
  (let [p (node-form pat)
        tg (node-tag p)]
    (cond
      (= tg :symbol)
        (let [n (node-name p)]
          (if (= n "&") env (assoc env n ty)))

      (= tg :vector)
        (reduce (fn [e x] (bind-pattern e x any)) env (node-items p))

      (= tg :map)
        (reduce
          (fn [e pair]
            (let [k (node-form (first (ec.core.collections.tuple/to-list pair)))
                  v (second (ec.core.collections.tuple/to-list pair))]
              (if (and (= :keyword (node-tag k))
                       (contains? #{"keys" "as" "or"} (node-name k)))
                (cond
                  (= "keys" (node-name k))
                    (reduce (fn [e2 s] (bind-pattern e2 s any))
                            e (node-items (node-form v)))
                  (= "as" (node-name k)) (bind-pattern e v any)
                  :else e)
                (bind-pattern e k any))))
          env (node-items p))

      :else env)))

; Clause analysis. A defn is ([name] docstring? CLAUSE+) where each
; clause is ([params…] :when guard? body…) — or the params vector
; directly for the single-clause spelling.

(defn parse-clause [c]
  (let [its    (node-items c)
        params (first its)
        after  (rest its)
        has-guard (and (not (empty? after))
                       (= :keyword (node-tag (node-form (first after))))
                       (= "when" (node-name (node-form (first after)))))]
    {:params (node-items (node-form params))
     :guard  (if has-guard (second after) nil)
     :body   (if has-guard (rest (rest after)) after)
     :node   c}))

(defn defn-clauses
  "[name docstring-or-nil [clauses]] — single-clause spelling included."
  [items]
  (let [name  (node-name (node-form (second items)))
        rest1 (rest (rest items))
        [doc rest2] (if (and (not (empty? rest1))
                             (string? (first rest1)))
                      [(first rest1) (rest rest1)]
                      [nil rest1])]
    [name doc
     (if (and (not (empty? rest2))
              (= :list (node-tag (node-form (first rest2)))))
       (map parse-clause rest2)
       [(parse-clause (list-node (apply list rest2)))])]))

; guard-claim: the tags a clause guard FULLY claims for its param —
; sound coverage only. An exact whitelisted predicate claims its tags;
; (or …) of exact predicates claims the union; `and` claims NOTHING
; (it matches an unknown SUBSET of the meet). A missing guard claims
; everything — which is what makes later same-arity clauses dead.

(defn guard-claim
 ([guard pname] (guard-claim guard pname {}))
 ([guard pname env]
  (if (nil? guard)
    all-tags
    (let [g (node-form guard)]
      (if (not (= :list (node-tag g)))
        #{}
        (let [its (node-items g)
              h   (node-form (first its))]
          (cond
            (not (= :symbol (node-tag h))) #{}
            (= "and" (node-name h)) #{}
            (= "or" (node-name h))
              (reduce (fn [acc d] (t-union acc (guard-claim d pname env)))
                      #{} (rest its))
            :else
              (if (and (= 2 (count its))
                       (= :symbol (node-tag (node-form (second its))))
                       (= pname (node-name (node-form (second its)))))
                (or (predicate-tags env (node-name h)) #{})
                #{}))))))))

; guard-narrow: the param's type INSIDE the clause body. Meet over and-
; conjuncts, union over or-disjuncts, exact for a bare predicate.

(defn guard-narrow
 ([guard pname cur] (guard-narrow guard pname cur {}))
 ([guard pname cur env]
  (if (nil? guard)
    cur
    (let [g (node-form guard)]
      (if (not (= :list (node-tag g)))
        cur
        (let [its (node-items g)
              h   (node-form (first its))]
          (if (not (= :symbol (node-tag h)))
            cur
            (let [hn (node-name h)]
              (cond
                (= hn "and")
                  (reduce (fn [c d] (guard-narrow d pname c env)) cur (rest its))
                (= hn "or")
                  (reduce (fn [acc d]
                            (t-union acc (guard-narrow d pname never env)))
                          never (rest its))
                :else
                  (if (and (= 2 (count its))
                           (= :symbol (node-tag (node-form (second its))))
                           (= pname (node-name (node-form (second its)))))
                    (let [tags (predicate-tags env hn)]
                      (if (nil? tags) cur (t-meet cur tags)))
                    cur))))))))))

; check-defn: reachability across same-arity clauses + narrowed bodies.
; Coverage claims are single-param only — multi-param coverage is a
; product the spike does not compute (claims nothing, warns nothing).

(defn check-defn [sigs items pos]
  (let [[name _ clauses] (defn-clauses items)
        sig  (get sigs name nil)
        base (fn [c]
               (if (and (some? sig) (= 1 (count (:params c))))
                 (bind-pattern {} (first (:params c))
                               (first (:args sig)))
                 (reduce (fn [e p] (bind-pattern e p any))
                         {} (:params c))))]
    (when-let [definitions (:definitions (state))]
      (swap! definitions assoc name {:clauses (count clauses)}))
    (loop [cs clauses claimed #{}]
      (if (empty? cs)
        nil
        (let [c (first cs)
              single-sym (and (= 1 (count (:params c)))
                              (= :symbol (node-tag
                                           (node-form (first (:params c))))))
              pname (if single-sym
                      (node-name (node-form (first (:params c)))) nil)]
          (if (and single-sym (t-sub? all-tags claimed))
            (warn! :unreachable-clause
                   (str name ": clause unreachable — earlier clauses "
                        "already cover every tag")
                   (node-pos (:node c)) (:node c))
            nil)
          (let [env0 (base c)
                env1 (if single-sym
                       (assoc env0 pname
                              (guard-narrow (:guard c) pname
                                            (get env0 pname any) env0))
                       env0)]
            (let [returns (doall (map (fn [b] (walk sigs env1 b)) (:body c)))]
             (when-let [definitions (:definitions (state))]
              (swap! definitions update-in [name :returns]
                     #(conj (or % []) (or (last returns) #{:nil}))))))
          (recur (rest cs)
                 (if single-sym
                   (t-union claimed (guard-claim (:guard c) pname (base c)))
                   claimed)))))))

; --- entry ---------------------------------------------------------------------------------------------------

(defn check-source
  "Walk top-level forms — source text or parsed forms. defn bodies get
   params bound from the ^{:args} annotation via the P0 pipe
   (sigs-from-env)."
  [src ns]
  (check-source-with src ns (merge core-seeds-v2 host-seeds)))

(defn- source-definitions [forms]
 (set (mapcat (fn [form]
  (let [form (node-form form)]
   (if-not (= :list (node-tag form)) []
    (let [items (node-items form) head (node-form (first items))
          name (when (= :symbol (node-tag head)) (node-name head))]
     (cond
      (= "do" name) (source-definitions (rest items))
      (contains? #{"def" "defn" "defn-" "declare"} name)
       (keep (fn [item] (let [item (node-form item)]
                         (when (= :symbol (node-tag item)) (node-name item))))
             (if (= "declare" name) (rest items) [(second items)]))
      :else []))))) forms)))

(defn check-source-with
  "check-source with an explicit seed table (P6 measures with/without)."
  ([src ns seeds] (check-source-with src ns seeds {}))
  ([src ns seeds options]
  ; Install THIS call's atoms; restore the caller's (if any) on the way out, so
  ; a check nested inside another check resumes the outer one.
  (let [st (cond-> {:warnings (atom []) :evidence (atom {})}
             (:schema options) (assoc :schema (:schema options))
             (:coverage options) (assoc :obligations (atom []) :definitions (atom {})))
        prev (ec.system.process/pdict-get state-key)]
    (ec.system.process/pdict-put state-key st)
    (try
      (let [forms (if (string? src) (BeamLisp.Reader/read_string src) src)
            seeded (merge core-sigs seeds)
            names (concat (keys seeded) (map node-name (keys guard-tags)))
            shadowed (into (into (source-definitions forms) (ordinary-bound-names forms))
                            (filter #(BeamLisp.Env/local_var? ns %) names))
            sigs (merge (reduce dissoc seeded shadowed) (sigs-from-env ns))]
    (ec.system.process/pdict-put state-key (assoc st :shadowed shadowed))
    (doall
      (map
        (fn [form]
          (let [f (if (= :meta (node-tag form))
                    (second (ec.core.collections.tuple/to-list form))
                    form)]
            (cond
              (not (= :list (node-tag f)))
                (walk sigs {} form)

              ; ns is compile-time plumbing: (:require …) clauses are
              ; keyword-headed lists in DSL position, NOT kw-calls.
              ; (P8's corpus caught this FP.)
              (= "ns" (node-name (node-form (first (node-items f)))))
                nil

              (and (= :symbol (node-tag (node-form (first (node-items f)))))
                   (contains? #{"defn" "defn-" "defmacro"}
                              (node-name (node-form (first (node-items f))))))
                (do (check-defn sigs (node-items f) (node-pos form))
                    never)

              :else (walk sigs (if-let [sch (:schema options)] {:__schema sch} {}) form))))
          forms))
      (cond-> {:warnings (deref (:warnings st)) :evidence (deref (:evidence st))}
       (:coverage options) (assoc :obligations @(:obligations st)
                                 :definitions @(:definitions st))))
      (finally (ec.system.process/pdict-put state-key prev))))))

(defn check-source-result
 "Explicit signature/type evidence, not permission to execute or a proof of
  effects or ownership. Missing signatures, partial argument types and unknown
  inferred values remain obligations. Editor check-source keeps its interface."
 ([src ns] (check-source-result src ns (merge core-seeds-v2 host-seeds)))
 ([src ns seeds]
  (try
   (let [result (check-source-with src ns seeds {:coverage true})
         unknown-values (into [] (keep (fn [[position tags]]
                              (when (= any tags)
                               {:status :unknown :reason :inferred-any :position position}))
                            (:evidence result)))
         unknown-returns (mapcat (fn [[name definition]]
                            (keep (fn [tags]
                                    (when (= any tags)
                                     {:status :unknown :reason :return-type :definition name}))
                                  (:returns definition))) (:definitions result))
         obligations (into (into (:obligations result) unknown-values) unknown-returns)
         counts (frequencies (map :status obligations))
         unknown (get counts :unknown 0)
         refused (or (pos? (get counts :refused 0))
                      (some #(contains? #{:type-mismatch :not-callable :arity :keyword-call} (:kind %))
                            (:warnings result)))]
    (assoc result :status (cond refused :refused (pos? unknown) :unknown :else :proved)
                  :obligations obligations :diagnostics (:warnings result)
                  :coverage {:scope :signature-and-inferred-types
                             :definitions (count (:definitions result))
                             :clauses (reduce + 0 (map :clauses (vals (:definitions result))))
                             :constraints (count obligations) :unknown unknown
                             :complete (= 0 unknown)}))
   (catch error
    {:status :error :coverage {:complete false} :obligations []
     :diagnostics [(diag/error :type-analysis-error
                      (str "Type analysis failed: " (ex-message error)) {} {})]}))))

(defn hover
  "The L1/L12 demo: type at [line col], delaborated for a human."
  [ev line col]
  (let [ty (get ev [line col] nil)]
    (if (nil? ty)
      "∅ no evidence"
      (pr-str (sort (into [] ty))))))

(defn check-js-ir
  "Definite native-JS boundary mismatches, with system.ir source evidence."
  [node]
  {:warnings (native-js/check node)})


(defn check-source-with-schema
  "Schema-aware static type check: checks `src` with Datom schema definitions
   (either a vector of `{:db/ident ...}` maps or a precomputed `schema-type-map`).
   Catches non-unique lookup refs, unindexed `eids-by`, schema valueType
   mismatches, and downstream misuse of pulled attribute types."
  [src ns schema-defs]
  (let [smap (if (map? schema-defs) schema-defs (schema-type-map schema-defs))]
    (check-source-with src ns (merge core-seeds-v2 host-seeds) {:schema smap})))
