; codebase.bl — MVP-B: the codebase as a database.
;
; Graduated from research/p13c_datalog_checker (P13c) + typed (MVP-A)
; after their questions were answered. Source is FACTS; checks and
; program-comprehension questions are QUERIES over them:
;
;   [?d :fn/name "double"] [?d :fn/arity 1] [?d :fn/line 12]
;   [?d :fn/ret-tag "int"] [?d :fn/ret-source "annotated"]
;   [?c :call/caller "main"] [?c :call/callee "double"] [?c :call/line 34]
;
; Return types come from the REAL pipe: ^{:ret} annotations read from
; source meta (no loading required), falling back to typed/walk
; inference over the body. Queries shipped:
;
;   arity-mismatches · unknown-callees · reachable · impact (reverse
;   reachability: "what breaks if I change X") · find-by-type /
;   find-returning-only (L10: "which fns return string?") · require-cycles
;   (a cycle in the static :require graph — the shape of BUG-064's loader
;   deadlock — as named paths, without loading a namespace)
;
; Head forms the walker understands: defn/defn-/def (incl. multi-clause,
; docstrings, destructuring via typed), defmulti/defmethod, defprotocol/
; extend-type/extend-protocol, defserver, defnative. Unknown macros are
; expanded ONCE via Compiler/macroexpand_1 and the expansion walked —
; the call graph sees through ->> and friends.

(ns ^{:instr {:for "mcp" :kind :usage :order 25
              :title "Reachability: bind the target"
              :text "An impact/reachable answer is only honest when the target is bound via :in. A free variable inside (reaches ?who ?name) means \"reaches SOMETHING\" — every caller in the graph, not the callees of a named fn. code/ask binds the target for you; raw code/query with the % rules must bind it itself. This discipline lives here, in the namespace that owns the rules, and reaches your prompt because the indexer reads this annotation as a fact."}}
  codebase
  (:require [typed] [datom] [compiler] [compiler.datalog.relation] [compiler.datalog.shape :as shape]
           [datom.store.fjall] [datom.conn] [source-graph :as sg]
           [vm.paths :as paths] [env] [system.source :as source] [codebase.phase :as phase]
           [codebase.refactor :as refactor] [data.single-flight :as flight] [runtime.activity :as activity]
           [data.bounded-cache :as cache] [data.provenance :as provenance] [errors] [diag]))

(defn contextual-facts
 "Project a completed syntax-v1 expansion without reading or expanding again.
  Identity and phase remain separate from displayed Source names."
 [program] (phase/facts program))

(defn contextual-dependencies [program] (phase/dependencies program))
(defn contextual-impact [program declarations] (phase/impact program declarations))

(defn contextual-rename
 ([sources entry target name] (refactor/rename-program sources entry target name))
 ([sources entry libraries target name] (refactor/rename-program sources entry libraries target name)))

; --- schema -------------------------------------------------------------------

; The name attributes are AVET-indexed: every question here binds a name and
; asks "which entity has it?" — `[?d :fn/name ?callee]` inside a not-join runs
; once per call row, and without the index each run is a full column scan
; (quadratic in the codebase; ~60s for 28 files). With it, a prefix read.
(def SCHEMA
  [{:db/ident :fn/name        :db/valueType :db.type/string :db/index true}
   {:db/ident :fn/ns          :db/valueType :db.type/string}
   {:db/ident :fn/arity       :db/valueType :db.type/long}
   {:db/ident :fn/line        :db/valueType :db.type/long}
   {:db/ident :fn/variadic    :db/valueType :db.type/boolean}
   {:db/ident :fn/ret-tag     :db/valueType :db.type/string :db/index true}
   {:db/ident :fn/ret-source  :db/valueType :db.type/string}
   {:db/ident :call/caller    :db/valueType :db.type/string :db/index true}
   {:db/ident :call/callee    :db/valueType :db.type/string :db/index true}
   {:db/ident :call/arity     :db/valueType :db.type/long}
   {:db/ident :call/line      :db/valueType :db.type/long}
   ;; how many PER-ELEMENT loops (map/mapv/for/doseq/reduce/… — LOOP-HEADS)
   ;; enclose the call site, within its defn. 0 = straight-line. A store read
   ;; with depth ≥ 1 is one request per row of the enclosing collection: the
   ;; N+1 class, answered by `bl ask nplus1` as a query over these facts.
   {:db/ident :call/loop-depth :db/valueType :db.type/long :db/index true}
   ;; NAMESPACE-QUALIFIED call identity. `:fn/name`/`:call/callee` are written
   ;; FROM ONE SOURCE (`main`, `double`), so an edge to another namespace stops
   ;; at the border — the callee is a string no source ever writes as a caller.
   ;; These three columns mint the identity that crosses it: `:fn/qualified` is
   ;; `"ns/name"` for every definition, and a call carries the qualified CALLER
   ;; plus — when the source's `:require`/`:as`/`:refer` header can name it — the
   ;; qualified CALLEE. The raw spelling stays in `:call/callee`; the canonical
   ;; name travels beside it (see `reachable-qualified` / `dependency-cone`).
   {:db/ident :fn/qualified      :db/valueType :db.type/string :db/index true}
   {:db/ident :call/caller-qualified :db/valueType :db.type/string :db/index true}
   {:db/ident :call/callee-qualified :db/valueType :db.type/string :db/index true}
   ;; call-path loop cost (see `loop-context`): the syntactic loop depth plus
   ;; the depth of the local call path that reaches the caller.
   {:db/ident :call/effective-loop-depth :db/valueType :db.type/long :db/index true}
   {:db/ident :call/cost-coverage :db/valueType :db.type/string :db/index true}
   ;; require edges (the namespace graph as facts): one entity per edge, so a
   ;; cycle in the static `:require` graph is a QUERY over the same store —
   ;; answered by sg/cycles (require-cycles below), never by loading a
   ;; namespace. BUG-064's cold-AOT deadlock IS such a cycle; the build sees
   ;; these edges through the same parser (source-graph) that asserts them here.
   {:db/ident :ns/name        :db/valueType :db.type/string :db/index true}
   {:db/ident :ns/requires    :db/valueType :db.type/string :db/index true}
   ;; instruction fragments (mcp.instructions): an agent-facing instruction
   ;; COLOCATED with the namespace it describes, via ^{:instr …} on the ns or
   ;; defn NAME. The corpus file (mcp.instructions) asserts the same attrs —
   ;; one fact space, two authoring styles: in-place, or a separate document.
   {:db/ident :instr/id       :db/valueType :db.type/string :db/unique :db.unique/identity}
   {:db/ident :instr/for      :db/valueType :db.type/string :db/index true}
   {:db/ident :instr/kind     :db/valueType :db.type/keyword :db/index true}
   {:db/ident :instr/order    :db/valueType :db.type/long}
   {:db/ident :instr/title    :db/valueType :db.type/string}
   {:db/ident :instr/text     :db/valueType :db.type/string}
   ;; The OPTIONAL executable half of a fragment: a form the renderer shows as
   ;; a literate cell, so an idiom in a skill can be RUN rather than trusted
   ;; (mcp.skill's modules.bl.md, and the test that evaluates every cell).
   ;; Absent means no cell — never an empty one.
   {:db/ident :instr/code     :db/valueType :db.type/string}
   ;; Datom schema declarations extracted from source maps `{:db/ident :a/b ...}`
   ;; so whole-program queries can check unindexed filters & non-unique lookup refs.
   {:db/ident :schema/ident       :db/valueType :db.type/keyword :db/index true}
   {:db/ident :schema/valueType   :db/valueType :db.type/keyword}
   {:db/ident :schema/cardinality :db/valueType :db.type/keyword}
   {:db/ident :schema/unique      :db/valueType :db.type/keyword}
   {:db/ident :schema/index       :db/valueType :db.type/boolean}
   {:db/ident :schema/ns          :db/valueType :db.type/string :db/index true}
   {:db/ident :schema/line        :db/valueType :db.type/long}
   ;; Query & pull read-shape sites extracted from source forms
   {:db/ident :qsite/caller       :db/valueType :db.type/string :db/index true}
   {:db/ident :qsite/ns           :db/valueType :db.type/string :db/index true}
   {:db/ident :qsite/attr         :db/valueType :db.type/keyword :db/index true}
   {:db/ident :qsite/kind         :db/valueType :db.type/keyword :db/index true}
   {:db/ident :qsite/line         :db/valueType :db.type/long}])

; Heads that are NOT calls: special forms and the whitelisted macros the
; walker handles structurally. A name containing "/" is interop or an
; aliased var — resolved elsewhere, never "unknown".
(defn interop-name?
  "Interop or alias-qualified callees (contain a /) resolve elsewhere."
  [s]
  (some? (index-of s "/")))

(def FACTS-VERSION
  "The version of the fact schema, storage format or call-edge meaning these indexers emit.
   Part of every cache key beside the source hash: unchanged source still needs
   re-indexing when fact columns or call classification change."
  "facts-9")

;; The N+1 vocabulary lives in ONE home (`compiler.datalog.shape`, which both this
;; namespace and `deodorant` read), and this is the door to it.
;;
;; A bare `shape/LOOP-HEADS` at a use site cannot be used, and the reason is
;; narrower than it looks: this code runs in MORE THAN ONE Env. The durable
;; analysis path (`analyze-cached`, taken once the native backend is
;; initialised) evaluates the index in an Env seeded with the CORE only, so a
;; call-site reference to a std namespace's var raises `undefined var:
;; compiler.datalog.shape/LOOP-HEADS` — measured, with `[codebase :as cb] [typed :as tt]
;; [vm.paths]` and nothing else, while the same call in the CLI's Env succeeds.
;;
;; So the door ENSURES the home is initialised before reading it (the idiom is
;; `bl.search`'s and `bl.cli`'s), and remembers that it did. The alternative —
;; a copy of the sets in every consumer — is two homes for one vocabulary, and
;; the drift between them is a bug report about the tools rather than the code;
;; the other alternative, a bare var, is a tool that depends on which Env it
;; happens to run in.
(defn- vocab
  "`{:loops :reads :callee-name}` from `compiler.datalog.shape`, loaded if this Env has
   not initialised it."
  []
  (let [hit (ec.system.process/pdict-get :datalog-shape-vocab)]
    ; `erlang/get` answers :undefined for an unset key, NOT nil — so `some?`
    ; here would treat "no memo yet" as a hit and hand back :undefined, which
    ; `get` then reads as a vocabulary of nil: the lint stops firing and
    ; reports nothing, quietly. (The same trap `oracle.bl:289` documents.)
    (if (and (some? hit) (not= :undefined hit) (contains? hit :auth))
      hit
      (let [v (do (try (BeamLisp.Loader/ensure_loaded "compiler.datalog.shape")
                       (catch _ nil))
                  {:loops compiler.datalog.shape/LOOP-HEADS
                   :reads compiler.datalog.shape/STORE-READ-NAMES
                   :auth compiler.datalog.shape/EXPENSIVE-AUTH-NAMES
                   :wildcards compiler.datalog.shape/WILDCARD-READ-NAMES
                   :callee-name compiler.datalog.shape/callee-name})]
        (ec.system.process/pdict-put :datalog-shape-vocab v)
        v))))

(def special-heads
  #{"ns" "def" "fn" "if" "do" "quote" "syntax-quote" "let" "loop" "recur"
    "throw" "try" "receive" "and" "or" "when" "when-not" "cond" "doseq"
    "defn" "defn-" "defmacro" "defmulti" "defmethod" "defprotocol"
    "extend-type" "extend-protocol" "defrecord" "deftype" "reify"
    "defnative" "defserver" "satisfies?"})

; --- form plumbing (reader nodes; see typed for the shape rules) ------------------

(defn node-form [n] (typed/node-form n))
(defn node-tag [n] (typed/node-tag n))
(defn node-items [n] (typed/node-items n))
(defn node-name [n] (typed/node-name n))
(defn node-pos [n] (typed/node-pos n))

(defn line-of [n fallback]
  (let [p (node-pos n)]
    (if (nil? p) fallback (:line p))))

; --- meta → types ----------------------------------------------------------------

(defn name-annotation
  "The ^ map on a defn name node, as {kw → form-node}, or nil."
  [name-node]
  (if (= :meta (node-tag name-node))
    (nth (ec.core.collections.tuple/to-list name-node) 2)
    nil))

(defn annotated-ret
  "^{:ret T} from source meta → tagset, or nil. Meta values are form
   nodes; symbols double as data symbols, which is all type-expr needs."
  [name-node]
  (let [m (name-annotation name-node)]
    (if (and (map? m) (contains? m :ret))
      (typed/type-expr (:ret m))
      nil)))

(defn annotated-args
  "^{:args [T…]} → vector of tagsets, or nil."
  [name-node]
  (let [m (name-annotation name-node)]
    (if (and (map? m) (contains? m :args))
      (into [] (map (fn [a] (typed/type-expr a))
                    (node-items (node-form (:args m)))))
      nil)))

; --- instruction annotations (^{:instr …} — colocated agent instructions) -----

(defn node-data
  "A reader form node as plain data: a :map node → a real map (keyword keys),
   a :vector node → a vector, a :keyword node → a keyword, a :symbol node →
   its name string, a scalar through unchanged. Instruction annotations are
   DATA, never evaluated — this is the only reading they get."
  [n]
  (let [f (node-form n)
        tag (node-tag f)]
    (cond
      (= tag :scalar)  f
      (= tag :keyword) (keyword (second (ec.core.collections.tuple/to-list f)))
      (= tag :symbol)  (second (ec.core.collections.tuple/to-list f))
      (= tag :vector)  (into [] (map node-data (node-items f)))
      (= tag :list)    (to-list (map node-data (node-items f)))
      (= tag :map)
      ;; a map node's items are {k, v} Erlang tuples (reader pair-items),
      ;; not a flat k v k v sequence
      (reduce (fn [m pair]
                (assoc m (node-data (ec.core.collections.tuple/element-at-1 1 pair))
                         (node-data (ec.core.collections.tuple/element-at-1 2 pair))))
              {} (node-items f))
      :else nil)))

(defn annotated-instr
  "The ^{:instr …} annotation on a NAME node, as a plain map, or nil."
  [name-node]
  (let [m (name-annotation name-node)]
    (if (and (map? m) (contains? m :instr))
      (node-data (:instr m))
      nil)))

(defn instr-fact
  "One instruction fact from a parsed ^{:instr …} map. Defaults make the
   common case one key long: `:id` is ns/name, `:for` is the namespace itself,
   `:kind` is :usage, `:order` 50, `:title` ns/name. `:text` is the point —
   an annotation without it carries nothing. `:code` is the optional
   executable half. Returns nil for a shape that is not a map at all (a stray
   ^{:instr true} is not an instruction)."
  [ns-str name id frag]
  (if (not (map? frag))
    nil
    (let [fact {:db/id id
                :instr/id (str (or (get frag :id) (str ns-str "/" name)))
                :instr/for (str (or (get frag :for) ns-str))
                :instr/kind (or (get frag :kind) :usage)
                :instr/order (or (get frag :order) 50)
                :instr/title (str (or (get frag :title) (str ns-str "/" name)))
                :instr/text (str (or (get frag :text) ""))}
          code (get frag :code)]
      ;; Only a fragment that CARRIES a form gets the attribute: an empty
      ;; :instr/code would render as an empty cell, which the reader would
      ;; have to interpret.
      (if (nil? code) fact (assoc fact :instr/code (str code))))))

; --- call extraction -----------------------------------------------------------

(defn walk-children [caller ns-str node acc next-id]
  (source/walk-children caller ns-str node acc next-id))

(defn walk-calls
  ([caller ns-str node acc next-id]
   (source/walk-calls caller ns-str node acc next-id))
  ([caller ns-str node acc next-id bound]
   (source/walk-calls caller ns-str node acc next-id bound)))

(defn walk-calls-at
  ([caller ns-str node acc next-id hint]
   (source/walk-calls-at caller ns-str node acc next-id hint))
  ([caller ns-str node acc next-id hint depth]
   (source/walk-calls-at caller ns-str node acc next-id hint depth)))

; --- defn extraction ------------------------------------------------------------

(defn variadic? [params]
  (some (fn [p]
          (and (= :symbol (node-tag (node-form p)))
               (= "&" (node-name (node-form p)))))
        params))

(defn infer-clause-ret
  "typed/walk over a clause body, params bound to declared tags or any."
  [sigs clause args]
  (let [params (:params clause)
        env (if (nil? args)
              (reduce (fn [e p] (typed/bind-pattern e p typed/any)) {} params)
              (reduce (fn [e [p t]] (typed/bind-pattern e p t))
                      {} (map (fn [p t] [p t]) params args)))
        body (:body clause)]
    (reduce (fn [_ b] (typed/walk sigs env b)) typed/never body)))

(defn defn-facts
  "Facts for one defn/defn- form: fn entities (one per arity), ret-tag
   facts (annotated wins over inferred), every call in the bodies, and the
   colocated ^{:instr …} instruction fragment when the name carries one."
  ([sigs ns-str form next-fn-id next-call-id next-instr-id]
   (defn-facts sigs ns-str form next-fn-id next-call-id next-instr-id {}))
  ([sigs ns-str form next-fn-id next-call-id next-instr-id options]
  (let [f (typed/node-form form)
        items (node-items f)
        name-node (second items)
        name (node-name (node-form name-node))
        line (line-of form 0)
        [cname doc clauses] (typed/defn-clauses items)
        aret (annotated-ret name-node)
        aargs (annotated-args name-node)
        ainstr (annotated-instr name-node)
        by-arity (reduce (fn [m c]
                           (let [a (count (:params c))]
                             (assoc m a (conj (get m a []) c))))
                         {} clauses)
        ; fn facts
        [fn-facts fid]
          (reduce
            (fn [[facts i] [arity cs]]
              [(conj facts
                     {:db/id i :fn/name name :fn/ns ns-str
                      :fn/qualified (str ns-str "/" name)
                      :fn/arity arity :fn/line line
                      :fn/variadic (if (variadic? (:params (first cs))) true false)})
               (+ i 1)])
            [[] next-fn-id] by-arity)
        ; ret facts: annotation or inference. An `any` ret records
        ; NOTHING — unknown stays silent, and does not flood
        ; find-by-type with every tag.
        inferred (if (or (some? aret) (= :calls (:mode options)))
                   nil
                   (reduce (fn [acc c]
                             (typed/t-union acc (infer-clause-ret sigs c aargs)))
                           typed/never clauses))
        ret (if (some? aret) aret inferred)
        ret-src (if (some? aret) "annotated" "inferred")
        ret-tags (if (or (nil? ret) (= ret typed/all-tags))
                   []
                   (filter keyword? ret))
        [ret-facts fid2]
          (reduce (fn [[facts i] t]
                    [(conj facts {:db/id i :fn/name name :fn/ns ns-str
                                  :fn/qualified (str ns-str "/" name)
                                  :fn/ret-tag (str t) :fn/ret-source ret-src})
                     (+ i 1)])
                  [[] fid] ret-tags)
        ; call facts from every clause body
        [call-facts cid]
          (reduce
            (fn [[a i] c]
              (reduce (fn [[a2 i2] b] (walk-calls name ns-str b a2 i2))
                      [a i] (:body c)))
            [[] next-call-id] clauses)
        ; the colocated instruction fragment, when the name carries one
        ifact (instr-fact ns-str name next-instr-id ainstr)]
    {:fn (concat fn-facts ret-facts)
     :calls call-facts
     :instr (if (nil? ifact) [] [ifact])
     :next-fn fid2
     :next-call cid
     :next-instr (if (nil? ifact) next-instr-id (+ next-instr-id 1))})))

; --- other def-bearing forms ------------------------------------------------------

(defn method-body-facts
  "Calls inside defmethod/extend-type/defserver bodies, attributed to a
   synthetic caller name."
  [ns-str caller node acc next-id]
  (walk-calls caller ns-str node acc next-id))

; --- the index ---------------------------------------------------------------------

(defn requires-facts
  "One source's require edges as facts: `[{:db/id :ns/name :ns/requires} …]`,
   one entity per `:require` target, parsed by source-graph — the ONE parser,
   so what the build calls an edge and what a query calls an edge cannot drift.

   µs-cheap, so consumers derive them FRESH rather than trust them to a cache
   (see code.index/facts-for): the fn/call/instr streams cost seconds and earn
   their content-addressed stores; an edge list does not — and a stale cached
   one is a wrong graph the cycle check would swear by."
  [ns-str src]
  (let [[_ns requires] (sg/header src)]
    (vec (map-indexed (fn [i dep] {:db/id (+ 700000 i)
                                   :ns/name ns-str
                                   :ns/requires dep})
                      requires))))

(defn defn-form [form] (source/defn-form form))

;; --- alias-aware call identity -----------------------------------------------------
;;
;; A call written `alias/name`, or a bare `name` this source `:refer`s or DEFINES,
;; names a DEFINITION — but the fact recorded only the spelling, so a call across a
;; namespace border never joined the entity it named and the call graph stopped at
;; the border. The source's OWN ns header is the one authority for what a spelling
;; means (the same `:require`/`:as`/`:refer` table `source-graph` derives and the
;; compiler resolves through), so the canonical target is computed from it here, at
;; index time. The RAW spelling stays in `:call/callee` — `system.arity` reads the
;; head AS WRITTEN — and the canonical name travels beside it.
;;
;; Only what the header can name is attributed. A bare name this source neither
;; defines nor `:refer`s is core, a `:refer :all` import, or a dynamic call: left
;; unattributed, which the cone reports as explicit evidence rather than a claim.

(defn- qualified-callee
  "The fully-qualified name `written` denotes in this source, or nil when the
   header cannot say:
     alias/name   → target/name   the prefix is a required ns or an `:as` alias
     name         → ns/name       this source DEFINES it
     name         → target/name   this source `:refer`s it from target
   A bare name that is BOUND anywhere in the source is left unattributed — a
   `let`/param may shadow it, and a dynamic call is not a static edge. A
   qualified prefix the header does not name (interop, an unrequired ns) is left
   unattributed too: guessing would be a false positive the gate must not inherit."
  [aliases refers locals bound ns-str written]
  (let [s (binary/split written "/")]
    (if (= 2 (ec.core.collections.seq/count s))
      (let [prefix (ec.core.collections.seq/first s)
            nme (ec.core.collections.seq/first (ec.core.collections.seq/rest s))]
        (if (maps/is_key prefix aliases)
          (str (maps/get prefix aliases) "/" nme)
          nil))
      (if (contains? bound written)
        nil
        (cond
          (contains? locals written) (str ns-str "/" written)
          (maps/is_key written refers) (str (maps/get written refers) "/" written)
          :else nil)))))

(defn index-forms
  "All facts from a seq of top-level reader forms: {:fn :calls :instr}.

   Every call carries TWO names. `:call/callee` is the head AS WRITTEN (what
   `system.arity` resolves); `:call/callee-qualified` — added only when the
   source's ns header can name the target — is the `ns/name` of the definition
   it denotes, and `:call/caller-qualified` names the caller in that same space.
   Together they are the edge that crosses a namespace border
   (`reachable-qualified`, `dependency-cone`)."
  ([sigs ns-str forms] (index-forms sigs ns-str forms nil))
  ([sigs ns-str forms header]
   (index-forms sigs ns-str forms header {}))
  ([sigs ns-str forms header options]
  (let [h (or header [nil nil (maps/new) (maps/new) nil])
        aliases (nth h 2)
        refers (nth h 3)
        locals (set (keep defn-form forms))
        bound-of (source/bound-by-caller forms)
        annotate (fn [c]
                   (let [cq (qualified-callee aliases refers locals
                                              (get bound-of (:call/caller c) #{})
                                              ns-str (:call/callee c))
                         c2 (assoc c :call/caller-qualified
                                   (str ns-str "/" (:call/caller c)))]
                     (if (some? cq) (assoc c2 :call/callee-qualified cq) c2)))]
  (loop [fs forms fid 1000 cid 100000 iid 500000 fn-acc [] call-acc [] instr-acc []]
    (if (empty? fs)
      {:fn (vec fn-acc) :calls (mapv annotate call-acc) :instr (vec instr-acc)}
      (let [form (first fs)
            f (node-form form)
            defd (defn-form form)]
        (if (some? defd)
          (let [r (defn-facts sigs ns-str form fid cid iid options)]
            (recur (rest fs) (:next-fn r) (:next-call r) (:next-instr r)
                   (reduce conj fn-acc (:fn r)) (reduce conj call-acc (:calls r))
                   (reduce conj instr-acc (:instr r))))
          ; non-defn top level: record calls under "<top>"; an (ns …) form
          ; can still carry a colocated ^{:instr …} on its name.
          (let [[cf cid2] (walk-calls "<top>" ns-str form [] cid)
                is-ns (and (= :list (node-tag f))
                           (not (empty? (node-items f)))
                           (= :symbol (node-tag (node-form (first (node-items f)))))
                           (= "ns" (node-name (node-form (first (node-items f))))))
                ifact (if is-ns
                        (instr-fact ns-str "<ns>" iid
                                    (annotated-instr (second (node-items f))))
                        nil)]
            (recur (rest fs) fid cid2 (if (nil? ifact) iid (+ iid 1))
                   fn-acc (reduce conj call-acc cf)
                   (if (nil? ifact) instr-acc (conj instr-acc ifact)))))))))))

(defn loop-plan
  "Linear weighted call-graph plan. Kahn's remainder is exactly cycles and
   their descendants. Every acyclic edge is visited once; recursive contexts
   receive no finite depth claim. Parallel call edges retain their weights."
  [names edges]
  (let [nodes (reduce (fn [ns [from to _]] (conj (conj ns from) to)) (set names) edges)
        incoming (reduce (fn [m [_ to _]] (update m to (fn [n] (inc (or n 0))))) {} edges)
        outgoing (reduce (fn [m [from to w]] (update m from (fn [xs] (conj (or xs []) [to w])))) {} edges)
        ready (reduce (fn [q n] (if (zero? (get incoming n 0)) (queue/in n q) q)) (queue/new) nodes)]
    (loop [q ready pending incoming seen #{} depths {} visits 0]
      (if (queue/is_empty q)
        {:depths depths :unknown (set (remove seen nodes))
         :work {:vertices (count nodes) :edges (count edges) :edge-visits visits}}
        (let [[entry rest] (queue/out q) from (elem entry 1)
              after (reduce (fn [[q counts ds n] [to weight]]
                       (let [left (dec (get counts to))]
                         [(if (zero? left) (queue/in to q) q) (assoc counts to left)
                          (assoc ds to (max (get ds to 0) (+ (get depths from 0) weight))) (inc n)]))
                     [rest pending depths visits] (get outgoing from []))]
          (recur (get after 0) (get after 1) (conj seen from) (get after 2) (get after 3)))))))

(defn loop-context
  "Add potential local call-path loop depths to indexed facts.
   Syntactic depths stay unchanged. Recursive contexts make no finite-depth
   claim; callers outside this source remain outside the analysis."
  [ns-str facts]
  (let [names (set (map :fn/name (:fn facts)))
        local (fn [s]
                (cond
                  (contains? names s) s
                  (and (string? s) (String/starts_with? s (str ns-str "/")))
                    (let [n (String/replace_prefix s (str ns-str "/") "")]
                      (when (contains? names n) n))
                  :else nil))
        edges (keep (fn [c]
                      (let [to (local (:call/callee c))]
                        (when to [(:call/caller c) to (get c :call/loop-depth 0)])))
                    (:calls facts))
        plan (loop-plan names (vec edges))
        unknown (:unknown plan) depths (:depths plan)]
    (assoc facts :calls
      (mapv (fn [c]
              (let [caller (:call/caller c)]
                (if (contains? unknown caller)
                  (assoc (dissoc c :call/effective-loop-depth) :call/cost-coverage "recursive")
                  (assoc c :call/cost-coverage "local-context"
                           :call/effective-loop-depth
                           (+ (get depths caller 0) (get c :call/loop-depth 0))))))
            (:calls facts)))))


;; ── schema & query-site extraction (whole-program Datom audits) ───────

(defn- node-kw [n]
  (let [f (typed/node-form n)]
    (when (= :keyword (typed/node-tag f))
      (let [nm (typed/node-name f)]
        (keyword (if (and (string? nm) (String/starts_with? nm ":"))
                   (subs nm 1 (count nm))
                   nm))))))

(defn- node-bool [n]
  (let [f (typed/node-form n)]
    (when (boolean? f) f)))

(defn- node-line-of [n]
  (let [pos (typed/node-pos n)]
    (if (and (some? pos) (ec.core.types/tuple? pos)) (ec.core.collections.tuple/element-at-1 1 pos) 0)))

(defn- extract-schema-map [ns-str node]
  (let [f (typed/node-form node)]
    (when (= :map (typed/node-tag f))
      (let [pairs (typed/node-items f)
            kv (reduce (fn [m p]
                         (let [k (node-kw (first (ec.core.collections.tuple/to-list p)))
                               v (second (ec.core.collections.tuple/to-list p))]
                           (if (some? k) (assoc m k v) m)))
                       {} pairs)
            ident (when-let [iv (get kv :db/ident)] (node-kw iv))]
        (when (keyword? ident)
          (let [vt (when-let [v (get kv :db/valueType)] (node-kw v))
                card (when-let [v (get kv :db/cardinality)] (node-kw v))
                uniq (when-let [v (get kv :db/unique)] (node-kw v))
                idx (when-let [v (get kv :db/index)] (node-bool v))]
            (cond-> {:schema/ident ident :schema/ns ns-str :schema/line (node-line-of node)}
              (keyword? vt) (assoc :schema/valueType vt)
              (keyword? card) (assoc :schema/cardinality card)
              (keyword? uniq) (assoc :schema/unique uniq)
              (boolean? idx) (assoc :schema/index idx))))))))

(defn- pull-has-wildcard? [pat-node]
  (let [f (typed/node-form pat-node)
        ;; unwrap (quote [...])
        f (if (and (= :list (typed/node-tag f))
                   (= 2 (count (typed/node-items f)))
                   (= :symbol (typed/node-tag (typed/node-form (first (typed/node-items f)))))
                   (= "quote" (typed/node-name (typed/node-form (first (typed/node-items f))))))
            (typed/node-form (second (typed/node-items f)))
            f)]
    (when (= :vector (typed/node-tag f))
      (boolean
        (some (fn [el]
                (let [ef (typed/node-form el)
                      ;; handle (quote *)
                      ef (if (and (= :list (typed/node-tag ef))
                                  (= 2 (count (typed/node-items ef)))
                                  (= :symbol (typed/node-tag (typed/node-form (first (typed/node-items ef)))))
                                  (= "quote" (typed/node-name (typed/node-form (first (typed/node-items ef))))))
                           (typed/node-form (second (typed/node-items ef)))
                           ef)]
                  (or (and (= :symbol (typed/node-tag ef)) (= "*" (typed/node-name ef)))
                      (and (= :map (typed/node-tag ef))
                           (some (fn [p] (pull-has-wildcard? (second (ec.core.collections.tuple/to-list p))))
                                 (typed/node-items ef))))))
              (typed/node-items f))))))

(defn- qsite-from-query-vec [ns-str caller line qvec-node]
  ;; Inspect quoted query vector `[:find ... :where [?e :attr val] ...]`
  (let [qf (typed/node-form qvec-node)]
    (if (not= :vector (typed/node-tag qf))
      []
      (let [its (into [] (typed/node-items qf))
            ;; collect :in vars (bound inputs)
            in-vars (loop [i 0 mode nil acc #{}]
                      (if (>= i (count its))
                        acc
                        (let [el (get its i) kw (node-kw el)]
                          (cond
                            (some? kw) (recur (inc i) kw acc)
                            (= mode :in)
                              (let [ef (typed/node-form el)]
                                (if (and (= :symbol (typed/node-tag ef))
                                         (String/starts_with? (typed/node-name ef) "?"))
                                  (recur (inc i) mode (conj acc (typed/node-name ef)))
                                  (recur (inc i) mode acc)))
                            :else (recur (inc i) mode acc)))))]
        (loop [i 0 mode nil out []]
          (if (>= i (count its))
            out
            (let [el (get its i) kw (node-kw el)]
              (cond
                (some? kw) (recur (inc i) kw out)
                (= mode :where)
                  (let [ef (typed/node-form el)]
                    (if (and (= :vector (typed/node-tag ef)) (>= (count (typed/node-items ef)) 3))
                      (let [cits (into [] (typed/node-items ef))
                            e-node (typed/node-form (get cits 0))
                            a-kw (node-kw (get cits 1))
                            v-node (typed/node-form (get cits 2))
                            e-unbound? (and (= :symbol (typed/node-tag e-node))
                                            (String/starts_with? (typed/node-name e-node) "?")
                                            (not (contains? in-vars (typed/node-name e-node))))
                            v-bound? (cond
                                       (= :symbol (typed/node-tag v-node))
                                         (contains? in-vars (typed/node-name v-node))
                                       (= :keyword (typed/node-tag v-node)) true
                                       (or (string? v-node) (number? v-node) (boolean? v-node)) true
                                       :else false)]
                        (if (and (keyword? a-kw) e-unbound? v-bound?)
                          (recur (inc i) mode
                                 (conj out {:qsite/caller caller :qsite/ns ns-str
                                            :qsite/attr a-kw :qsite/kind :avet-filter
                                            :qsite/line (let [l (node-line-of el)] (if (pos? l) l line))}))
                          (recur (inc i) mode out)))
                      (recur (inc i) mode out)))
                :else (recur (inc i) mode out)))))))))

(defn- extract-schema-and-qsites [ns-str forms]
  (let [schemas (atom [])
        qsites (atom [])
        walk-node
          (fn walk-node [caller node]
            (let [f (typed/node-form node)
                  t (typed/node-tag f)]
              (cond
                (= t :map)
                  (do
                    (when-let [sm (extract-schema-map ns-str node)]
                      (swap! schemas conj sm))
                    (doseq [p (typed/node-items f)]
                      (walk-node caller (second (ec.core.collections.tuple/to-list p)))))
                (= t :vector)
                  (doseq [el (typed/node-items f)] (walk-node caller el))
                (= t :set)
                  (doseq [el (typed/node-items f)] (walk-node caller el))
                (= t :list)
                  (let [its (into [] (typed/node-items f))]
                    (when (seq its)
                      (let [head (typed/node-form (get its 0))
                            hname (when (= :symbol (typed/node-tag head)) (typed/node-name head))
                            cname (when (string? hname) ((:callee-name (vocab)) hname))
                            line (node-line-of node)
                            next-caller (if (and (contains? #{"defn" "defn-" "def"} hname)
                                                 (>= (count its) 2)
                                                 (= :symbol (typed/node-tag (typed/node-form (get its 1)))))
                                          (str ns-str "/" (typed/node-name (typed/node-form (get its 1))))
                                          caller)]
                        ;; 1. (datom/q '[:find ...] db ...)
                        (when (and (= cname "q") (>= (count its) 3))
                          (let [qarg (typed/node-form (get its 1))
                                qvec (if (and (= :list (typed/node-tag qarg))
                                              (= 2 (count (typed/node-items qarg)))
                                              (= :symbol (typed/node-tag (typed/node-form (first (typed/node-items qarg)))))
                                              (= "quote" (typed/node-name (typed/node-form (first (typed/node-items qarg))))))
                                       (second (typed/node-items qarg))
                                       (get its 1))]
                            (doseq [qs (qsite-from-query-vec ns-str next-caller line qvec)]
                              (swap! qsites conj qs))))
                        ;; 2. (datom/eids-by db :attr v) or (datom/datoms|count-datoms db :avet :attr ...)
                        (when (and (= cname "eids-by") (>= (count its) 3))
                          (when-let [a (node-kw (get its 2))]
                            (swap! qsites conj {:qsite/caller next-caller :qsite/ns ns-str
                                                :qsite/attr a :qsite/kind :avet-filter :qsite/line line})))
                        (when (and (contains? #{"datoms" "count-datoms"} cname) (>= (count its) 4))
                          (when (= :avet (node-kw (get its 2)))
                            (when-let [a (node-kw (get its 3))]
                              (swap! qsites conj {:qsite/caller next-caller :qsite/ns ns-str
                                                  :qsite/attr a :qsite/kind :avet-filter :qsite/line line}))))
                        ;; 3. (datom/pull db pat e) / (datom/pull-many db pat es)
                        (when (and (contains? #{"pull" "pull-many"} cname) (>= (count its) 4))
                          (when (pull-has-wildcard? (get its 2))
                            (swap! qsites conj {:qsite/caller next-caller :qsite/ns ns-str
                                                :qsite/attr :datom/wildcard :qsite/kind :pull-wildcard :qsite/line line}))
                          ;; Lookup ref `[:attr val]` in `pull` 3rd arg
                          (when (= cname "pull")
                            (let [ef (typed/node-form (get its 3))]
                              (when (and (= :vector (typed/node-tag ef)) (= 2 (count (typed/node-items ef))))
                                (when-let [a (node-kw (first (typed/node-items ef)))]
                                  (swap! qsites conj {:qsite/caller next-caller :qsite/ns ns-str
                                                      :qsite/attr a :qsite/kind :lookup-ref :qsite/line line}))))))
                        ;; 4. (datom/entity db [:attr val])
                        (when (and (= cname "entity") (>= (count its) 3))
                          (let [ef (typed/node-form (get its 2))]
                            (when (and (= :vector (typed/node-tag ef)) (= 2 (count (typed/node-items ef))))
                              (when-let [a (node-kw (first (typed/node-items ef)))]
                                (swap! qsites conj {:qsite/caller next-caller :qsite/ns ns-str
                                                    :qsite/attr a :qsite/kind :lookup-ref :qsite/line line})))))
                        (doseq [el (rest its)] (walk-node next-caller el)))))
                :else nil)))]
    (doseq [form forms] (walk-node (str ns-str "/<top>") form))
    {:schema (vec (map-indexed (fn [i m] (assoc m :db/id (+ 800000 i))) @schemas))
     :qsite  (vec (map-indexed (fn [i m] (assoc m :db/id (+ 900000 i))) @qsites))}))

(defn- index-source-uncached
  "Source text → {:fn […] :calls […] :instr […] :requires […]}.

   The text must BE text. A caller that read a file and passed the read's
   failure back — `(second (File/read path))` is `:enoent` for a missing
   file — got a `function_clause` from deep inside the reader, which named
   neither the namespace nor the path. Fail here instead, where both are
   still known."
  ([sigs ns-str src] (index-source-uncached sigs ns-str src {}))
  ([sigs ns-str src options]
  (when-not (string? src)
    (throw (ex-info "codebase/index-source: source is not a string"
                    {:ns ns-str :source src})))
  (when-not (and (map? options) (contains? #{:full :calls} (:mode options :full)))
    (throw (ex-info "codebase/index-source: unsupported indexing mode" {:options options})))
  (let [forms (BeamLisp.Reader/read_string src)
        header (sg/header*-nodes forms)
        requires (vec (map-indexed (fn [i dependency]
                         {:db/id (+ 700000 i) :ns/name ns-str :ns/requires dependency})
                         (nth header 1)))
        extra (extract-schema-and-qsites ns-str forms)
        facts (assoc (loop-context ns-str (index-forms sigs ns-str forms header options))
                     :requires requires
                     :schema (:schema extra)
                     :qsite (:qsite extra))]
    (if (= :calls (:mode options))
      (assoc facts :index-mode :calls :coverage {:returns :not-requested}) facts))))

(defn analysis-key
  "Persistent identity of the exact declared analysis inputs and qualified SDK.
   Opaque seed vocabularies decline caching instead of sharing a source-only key."
  [sigs ns-str src options]
  (when (string? src)
    (when-let [seeds (cache/fingerprint sigs)]
      (cache/fingerprint [FACTS-VERSION (BeamLisp.Tiers/priv_root) ns-str
                          (sha256-hex src) seeds options]))))

(def ^:private ^:per-env index-ready (atom false))
(defn- ready-index! []
  ;; Lazy provider publication must precede the evidence used for retention.
  (when-not @index-ready
    (BeamLisp.Loader/with_loading_session
      (fn [] (doseq [namespace ["source-graph" "reader-node" "system.source" "compiler.datalog.shape" "data.single-flight"]]
               (BeamLisp.Loader/ensure_loaded namespace))))
    (reset! index-ready true))
  (cache/ready! :codebase.facts))

(defn- index-source*
  "Share immutable facts by exact source, seed vocabulary, namespace and mode.
   Connections remain caller-owned. Unknown/opaque seeds use ordinary indexing;
   changed code cannot return a retained answer under old evidence."
  ([sigs ns-str src] (index-source* sigs ns-str src {}))
  ([sigs ns-str src options]
   (ready-index!)
   (let [revision (provenance/definition-revision)
         _ (activity/evidence! revision ["source-graph" "reader-node" "system.source" "compiler.datalog.shape"])
         seeds (cache/fingerprint sigs)
         key [FACTS-VERSION ns-str (when (string? src) (sha256-hex src)) seeds options]
         run (fn [] (index-source-uncached sigs ns-str src options))]
     (if (and revision seeds (string? src))
       (let [answer (flight/value :codebase.facts key revision run)]
         (if (= revision (provenance/definition-revision)) answer (do (activity/mark! :unstable) (activity/mark! :computed) (run))))
       (do (activity/mark! :computed) (run))))))

(defn index-source
  "Index exact source/seeds/mode with shared facts and optional scoped activity."
  ([sigs ns-str src] (index-source sigs ns-str src {}))
  ([sigs ns-str src options]
   (activity/with-operation :index {:subject ns-str :path (:path options) :source (when (string? src) (sha256-hex src))}
     (fn [] (index-source* sigs ns-str src (dissoc options :path))))))

(defn connect-codebase
  "A fresh datom conn with the codebase schema, plus `extra` definitions.

   The extra is what a CALLER's derivations need. `analyze-cached` fills columns
   into whatever connection it hands back, and the in-memory one has no store to
   recover a schema from — so passing the columns here is the difference between
   an uncached run that answers and one that raises `:unknown-attribute` on its
   first fill. Unavailability is not a reason to answer differently."
  ([] (connect-codebase []))
  ([extra] (datom/connect (concat SCHEMA extra))))

(defn transact-source! [conn sigs ns-str src]
  (let [facts (index-source sigs ns-str src)]
    (datom/transact! conn (concat (:fn facts) (:calls facts) (:instr facts) (:requires facts)
                                  (:schema facts) (:qsite facts)))
    facts))

; --- the analysis cache: content-addressed stores -------------------------------
;
; Indexing a source (parse -> facts) and transacting those facts into a store is
; the expensive part of code analysis — seconds for a large file, and it is
; re-paid every time even when the source has NOT changed. But a source's
; analysis is a pure function of its BYTES: same text -> same facts -> same
; datoms. So the analysis is CONTENT-ADDRESSABLE. We persist the fully-indexed
; datom store at a path keyed by sha256(source); an unchanged source reopens
; that store (tens of ms) instead of re-indexing (seconds). This is the
; analysis cache — an .olean/.beam-style compiled-analysis artifact, kept beside
; the project it describes (or in the host cache when that cannot be written to).
;
; Correctness never depends on the cache: a missing or stale entry just means a
; fresh index, and the reopened store is BYTE-IDENTICAL to a fresh one because
; the facts are a pure function of the source. The content hash is the sound
; invalidation key — change one byte and the path changes, so a stale artifact
; is never consulted.

(defn cache-available?
  "Whether the persistent fjall backend is USABLE in this process.

   The answer can be false for a backend that is merely NOT LOADED YET: the
   native's host module is created when the namespace that declares it is
   initialized, and nothing in this path forces that to have happened. Observed
   on `bl search -p runtime/support/code`: runs that happened to load the namespace in
   process reported true and served the corpus from the store (index 176 ms);
   runs that used the cached beams reported false and re-derived everything
   (index 11993 ms). Filed as BUG-044 — the load is the AOT path's business, not
   this probe's.

   Public because a command about to run uncached must be able to SAY so: see
   `bl.search`, which prints it. A silent 70x is the failure mode this exists to
   stop."
  []
  (datom.store.fjall/available?))

(defn- cache-writable?
  "Probe an exclusive disposable file: mkdir_p also succeeds for an existing
   read-only directory, which cannot accept a cache publication."
  [dir]
  (if (not= :ok (File/mkdir_p dir)) false
   (let [probe (Path/join dir (str ".write-probe-" (System/pid) "-"
                                  (ec.system/unique-id (list :positive))))
         opened (File/open probe (list :write :exclusive))]
    (if (not= :ok (elem opened 0)) false
     (try (= :ok (File/close (elem opened 1)))
          (finally (File/rm probe)))))))

(defn blanalysis-dir
  "Where the analysis stores live: with the project that owns the corpus.

   Four tiers, in order:
     0. `$BL_CACHE_DIR` — move the store, anywhere, for every caller at once. Set
        it and NOTHING else is consulted: not the project tier, not the host
        cache, not the `$BLANALYSIS_DIR` below it. This is the CI lever — the
        store goes on a volume, or into a scratch directory the job deletes —
        and it moves ONLY the store: the model lives under the cache root
        (`$XDG_CACHE_HOME/beam_lisp/models`), so `XDG_CACHE_HOME` is not a
        substitute for it. A relative value resolves against the command's cwd.
     1. `$BLANALYSIS_DIR` — the per-call spelling of the same idea, which tests
        and single commands use. Expanded the same way.
     2. `<project>/.local/bl/cache` — the project that owns `root`, beside the
        other per-checkout state (`.local/blrun`, `.local/bltest`). Artifacts
        derived from a tree belong to that tree: they are deleted with it, and
        two checkouts never read each other's stores.
     3. `$XDG_CACHE_HOME/beam_lisp/cache/<tree id>` — the HOST cache, for a
        project that cannot be written to: an installed drop, a mounted
        checkout, a CI read-only bind. Keyed by the same 16 hex a `bl` daemon
        uses to name a tree, so re-extracting a payload finds its analysis
        again instead of paying for it twice. Without this tier a read-only tree
        re-analyzes from source on every run — correct, and minutes of work.

   `root` is the corpus the caller is about to analyze; with none, the command's
   own directory. `vm.paths/cache-*` does the filesystem half — which project, and
   where the host cache is — and this decides the tier.

   Read PER CALL, not once at load — a test (or a build) that wants its own
   cache sets the variable and gets it, whether or not `codebase` was already
   loaded. A load-time `def` here meant the first loader of `codebase` fixed
   the directory for every later caller in the VM, and a suite asserting
   «first analyze is a miss» failed on every run after the first: the cache was
   doing its job.

   `.local/bl/` is gitignored and `bl doctor` reports the directory either way."
  ([] (blanalysis-dir nil))
  ([root]
   (let [forced (System/get_env "BL_CACHE_DIR")
         env (System/get_env "BLANALYSIS_DIR")
         base (or root (BeamLisp/cwd))
         project (paths/cache-project-dir base)]
     (cond
       (some? forced) (Path/expand forced (BeamLisp/cwd))
       (some? env) (Path/expand env (BeamLisp/cwd))
       (cache-writable? project) project
       :else (paths/cache-host-dir base)))))

(defn cache-path
  "The analysis store path for `ns-str` at content hash `sha`, in `root`'s
   project. The ns is in the name for legibility; the sha is what makes it
   sound — a byte-change moves the path, so a stale artifact is structurally
   unreachable."
  ([ns-str sha] (cache-path nil ns-str sha))
  ([root ns-str sha]
   (str (blanalysis-dir root) "/" ns-str "." sha ".fjall")))

(defn manifest-key
  "The identity of a corpus's analysis: the model that read it, and each
   source's content hash, IN ORDER, and this indexer's FACTS-VERSION. A
   persisted corpus from an older fact schema is never merged as fresh rows.

   Order is part of the key rather than an accident of the file system: `index!`
   gives source `i` the id band `(offset-for i)`, so the same files in another
   order are a different index — and a memo that ignored the order would hand
   back facts banded for a corpus that no longer exists.

   `entries` is `[[ns-string sha] …]`."
  [model-id entries]
  (sha256-hex
    (str (BeamLisp.Tiers/priv_root) "|" model-id "|" FACTS-VERSION "|"
         (join ";" (map (fn [e] (str (get e 0) " " (get e 1))) (to-list entries))))))

(defn manifest-path
  "The corpus memo for `key`, beside the per-file stores: same tier, same
   directory, same cap, same eviction — an entry is an artifact, whether it is a
   store, a loose analysis, or a whole corpus's worth of them."
  ([key] (manifest-path nil key))
  ([root key] (str (blanalysis-dir root) "/manifest." key ".term")))

(defn read-manifest
  "The memo for `key`: `{:value v}`, `{:absent true}` or `{:corrupt reason}`.

   THREE answers rather than nil, because a caller has to be able to tell a memo
   that is not there yet from one that is there and unreadable. The first is the
   normal cold path. The second is a fact about the disk, and the run that found
   it says so rather than quietly paying for the analysis a second time."
  ([key] (read-manifest nil key))
  ([root key]
   (let [p (manifest-path root key)]
     (if (File/exists? p)
       (try
         {:value (BeamLisp.Env/decode_data_term! (File/read! p))}
         (catch e {:corrupt (ex-message e)}))
       {:absent true}))))

(defn write-manifest!
  "Remember `value` as the memo for `key`. `{:ok path}` or `{:error reason}`.

   Written whole, so no reader ever sees half a memo, and named by content, so a
   stale one is unreachable rather than wrong. Failure is RETURNED, not raised:
   a corpus that cannot be written to — an installed drop, a read-only mount —
   is a corpus that re-derives, not a command that fails."
  ([key value] (write-manifest! nil key value))
  ([root key value]
   (try
    (let [path (manifest-path root key)
          temporary (str path ".tmp-" (System/pid) "-" (ec.system/unique-id (list :positive)))]
     (try
      (File/mkdir_p! (Path/dirname path))
      (File/write! temporary (ec.data.bytes/term-encode value) (list :exclusive))
      (File/rename! temporary path)
      {:ok path}
      (finally (File/rm temporary))))
    (catch e {:error (ex-message e)}))))

; --- derived columns ---------------------------------------------------------
;
; A source's ANALYSIS is cached above. Callers derive MORE from the same source
; — `code.semantic` adds a vector per function — and that derivation is the
; expensive half of a warm run: the reader pass and the model call are re-paid
; every time, while the facts come back from the store in milliseconds.
;
; A COLUMN is such a derivation, declared by the caller and remembered by the
; store:
;
;   {:ident   :fn/embedding          the attribute the column fills
;    :schema  [{:db/ident …}]        the attribute definitions it needs
;    :version "potion-…@1a2b3c4d"    what the store holds when it is fresh
;    :fill    (fn [db src] [datom …])}
;
; VERSION is the invalidation key and it belongs to the caller: for the
; embedding column it is the model's identity, so a new model refills the column
; without touching a single fact. A store written before the column existed and
; a column whose version moved are the SAME case — fill it, on the same store,
; keeping the facts — which is why an old artifact evolves instead of missing.
;
; The marker is ONE datom on entity 0, an id nothing else uses: codebase numbers
; facts from 1000 and 100000, and datom's own attribute entities start at 1.

(def FILLED-WITH
  "The attribute the marker datom carries: which column the store holds and at
   which version — `\"fn/embedding=potion-code-16M-v2@1a2b3c4d\"`.

   A string, because a datom's value must be one of the schema's value types.
   With a second column this becomes one marker attribute per column, which is
   a change here and nowhere else."
  {:db/ident :code/filled-with :db/valueType :db.type/string})

(def MARKER-ID
  "The entity the marker datom lives on — below every id in use."
  0)

(defn- filled-with
  "The marker string this store carries, or nil when it carries none."
  [db]
  (let [rows (into [] (datom/q '[:find ?v :where [?e :code/filled-with ?v]] db))]
    (if (empty? rows) nil (get (first rows) 0))))

(defn- column-marker
  "What the store says once `col` is fresh."
  [col]
  (str (name (:ident col)) "=" (:version col)))

(defn- fill-columns!
  "Bring every column in `columns` up to its `:version`, on `conn`. Returns
   `{ident :cached|:filled}`.

   A column whose marker already matches costs one query and NOTHING else: the
   source is not read again and the model is not called again. That is the whole
   point of a column, and it is why the caller gets this map back — a run that
   re-derived everything and a run that re-derived nothing must not look alike.

   The fill is handed the db and the source, and answers with datoms. It runs
   ONLY when the marker moved, so a fill that is expensive (a model, say) is
   paid once per source per version rather than once per run."
  [conn src columns]
  (loop [cs (to-list columns) filled {}]
    (if (empty? cs)
      filled
      (let [col (first cs)
            marker (column-marker col)]
        (if (= marker (filled-with (datom/db conn)))
          (recur (rest cs) (assoc filled (:ident col) :cached))
          (do
            (datom/transact! conn
                             (concat ((:fill col) (datom/db conn) src)
                                     [{:db/id MARKER-ID
                                       (:db/ident FILLED-WITH) marker}]))
            (recur (rest cs) (assoc filled (:ident col) :filled))))))))

(defn analyze-cached
  "A codebase connection for `ns-str`'s `src`, using the content-addressed
   analysis store. Returns `{:conn :db :hit :sha}`.

   HIT (the artifact for this exact source exists): reopen the persistent store
   — tens of ms, no indexing, no transacting. The datoms are already there and
   byte-identical to a fresh index.

   MISS (no artifact, or the fjall backend is absent): open a fresh persistent
   store (or an in-memory one if fjall is unavailable), index + transact the
   source, and — when persistent — sync it to disk so the NEXT run hits. Either
   way the returned db answers every codebase query identically.

   `sigs` are the type seeds `index-source` needs; `ns-str` names the source;
   `src` is its text.

   `opts` has two keys. `:root` is the corpus the source came from, which
   decides WHERE the store lives (`blanalysis-dir`) — with none it is the
   command's own directory. `:columns` are derivations from the same source,
   filled into the SAME store and remembered there by version (see the column
   section above); the result reports each as `:cached` — the store already held
   it, and the fill did not run — or `:filled`."
  ([sigs ns-str src] (analyze-cached sigs ns-str src {}))
  ([sigs ns-str src opts]
  (let [identity (analysis-key sigs ns-str src {})
        sha (or (when identity (Base/encode16 identity (list (tuple :case :lower))))
                (sha256-hex (str FACTS-VERSION "\n" src)))
        columns (:columns opts [])
        ; The store follows the SOURCES, not the shell that invoked the command:
        ; a corpus in another tree cannot scatter its stores into the cwd.
        root (:root opts)
        ; Every definition the columns need, plus the marker attribute. BOTH
        ; branches install it: the durable one so the store can hold the column,
        ; the in-memory one so the fill can write it at all. Safe to pass on a
        ; HIT — `connect-with` writes only what the store does not already carry,
        ; so this costs nothing when the column is there, and it is what EVOLVES
        ; a store written before the column existed.
        column-schema (concat (mapcat :schema columns) [FILLED-WITH])]
    (if-not (and identity (cache-available?) (cache-writable? (blanalysis-dir root)))
      ; no persistent backend, or a directory we cannot write: index fresh into
      ; an in-memory conn (uncached)
      (let [conn (connect-codebase column-schema)]
        (transact-source! conn sigs ns-str src)
        ; No store to remember anything in: fill the columns into this conn, so
        ; the answers match a cached run's exactly. The SAME schema the durable
        ; path installs, for the SAME reason: a column's fill writes attributes
        ; it declared, and a connection that never heard of them rejects the
        ; transaction — the uncached path would be broken rather than slow.
        {:conn conn :db (datom/db conn) :hit false :sha sha
         :columns (fill-columns! conn src columns)})
      (let [path (cache-path root ns-str sha)]
        (if (= true (File/exists? path))
          ; HIT: reopen the persistent store. The schema is recovered from the
          ; store's own datoms; the columns' definitions ride along because
          ; `connect-with` writes only the ones the store does not carry —
          ; re-passing a recovered definition would create a SECOND attribute
          ; entity for a unique ident and be rejected.
          (let [store (datom.store.fjall/open path)
                conn (datom.conn/connect-with store column-schema)]
            {:conn conn :db (datom/db conn) :hit true :sha sha
             :columns (fill-columns! conn src columns)})
          ; MISS: open a fresh persistent store, index + persist. The directory
          ; is already there — `cache-writable?` asked for it above.
          (do
            (let [store (datom.store.fjall/open path)
                  conn (datom.conn/connect-with store (concat SCHEMA column-schema))]
              (transact-source! conn sigs ns-str src)
              ; The facts go durable BEFORE the column is attempted: when the
              ; fill raises (no model yet), the analysis it depends on is
              ; already cached for the run that has one.
              (datom.store.fjall/sync! store)
              (let [columns (fill-columns! conn src columns)]
                (datom.store.fjall/sync! store)
                {:conn conn :db (datom/db conn) :hit false :sha sha
                 :columns columns})))))))))

; --- the queries ----------------------------------------------------------------

(def REACH
  '[[(calls ?from ?to) [?c :call/caller ?from] [?c :call/callee ?to]]
    [(reaches ?a ?b) (calls ?a ?b)]
    [(reaches ?a ?b) (calls ?a ?x) (reaches ?x ?b)]])

; The SAME edges flipped. The native magic-sets kernel demand-scopes on a
; predicate's FIRST argument, so a reverse (impact) question asked of REACH
; pins position 1 and cannot be demand-scoped; asked of REACH-REV it pins
; position 0 and can. impact(b) = the forward cone of b in the flipped
; graph: (reaches-r b a) ⟺ a transitively calls b. Without this, every
; impact query materialised and decoded the FULL closure and filtered it
; afterwards — measured 200 s on a 7875-edge graph vs milliseconds scoped.
(def REACH-REV
  '[[(calls-r ?to ?from) [?c :call/caller ?from] [?c :call/callee ?to]]
    [(reaches-r ?b ?a) (calls-r ?b ?a)]
    [(reaches-r ?b ?a) (calls-r ?b ?x) (reaches-r ?x ?a)]])
; The RESOLVED call graph walks on the namespace-qualified identity
; `:fn/qualified` mints (`reachable-qualified`, below). REACH chains on the bare
; names ONE source writes (`main` → `double`), so an edge to another namespace
; names a callee no source ever writes as a caller and the chain stops at the
; border; the qualified graph — `app.view/render` → `lib.data/format-row` →
; `lib.data/label` — continues into the callee's OWN calls. It is walked in bl,
; not as a datalog rule set: a dependency question must answer in any Env, and
; the native rules kernel is not always loaded (measured: `:nif_not_loaded`).

; The two "whole-codebase" questions are each ONE pass over calls joined against
; ONE pass over definitions, with the join done as set lookups in beam-lisp. A
; `[:not-join …]` per call row re-runs its sub-query once per row, so the
; datalog-only spelling is quadratic in the number of calls (a minute for a few
; dozen files); two linear scans and a set difference are the same relation.

(defn- all-calls
  "Every call row as [caller callee arity line]."
  [db]
  (datom/q '[:find ?caller ?callee ?n ?line
             :where
             [?c :call/caller ?caller]
             [?c :call/callee ?callee]
             [?c :call/arity ?n]
             [?c :call/line ?line]]
           db))

(defn- defined-arities
  "{name #{arity …}} over every definition, plus the set of variadic names."
  [db]
  (let [rows (datom/q '[:find ?name ?arity ?variadic
                        :where
                        [?d :fn/name ?name]
                        [?d :fn/arity ?arity]
                        [?d :fn/variadic ?variadic]]
                      db)]
    (reduce (fn [acc row]
              (let [[name arity variadic] (vec row)]
                (-> acc
                    (update-in [:arities name] (fn [s] (conj (or s #{}) arity)))
                    (update :variadic (fn [s] (if variadic (conj s name) s))))))
            {:arities {} :variadic #{}}
            rows)))

(defn nplus1
  "Store reads issued from inside a per-element loop: `[caller callee line depth]`,
   sorted by caller then line.

   The N+1 CLASS as a question over facts: every `:call/*` row whose callee
   is a datom read with syntactic or inherited loop depth ≥ 1 may issue one
   store request per row. Inherited context covers local helpers; recursive
   and external call contexts remain partial rather than a finite cost proof. deodorant's `datalog/n+1-read` smell
   reports the same sites file by file at lint time; this is the whole-corpus
   view, answerable from the indexed store in milliseconds."
  [db]
  (let [{:keys [reads callee-name]} (vocab)
        rows (concat
               (datom/q '[:find ?caller ?callee ?line ?d :where
                          [?c :call/loop-depth ?d] [(>= ?d 1)]
                          [?c :call/caller ?caller] [?c :call/callee ?callee]
                          [?c :call/line ?line]] db)
               (datom/q '[:find ?caller ?callee ?line ?d :where
                          [?c :call/effective-loop-depth ?d] [(>= ?d 1)]
                          [?c :call/caller ?caller] [?c :call/callee ?callee]
                          [?c :call/line ?line]] db))
        sites (reduce (fn [m row]
                        (let [[caller callee line depth] (vec row)
                              k [caller callee line]
                              old (get m k)]
                          (if (contains? reads (callee-name callee))
                            (assoc m k [caller callee line (max depth (if old (nth old 3) 0))])
                            m))) {} rows)]
    (sort (vals sites))))

(defn arity-mismatches
  "Calls whose callee is defined but never at the called arity
   (variadic fns excluded — their min-arity check is v2)."
  [db]
  (let [defs (defined-arities db)
        arities (:arities defs)
        variadic (:variadic defs)]
    (sort (into []
      (filter (fn [row]
                (let [[_ callee n _] (vec row)
                      known (get arities callee)]
                  (and known
                       (not (contains? variadic callee))
                       (not (contains? known n)))))
              (all-calls db))))))

(defn unknown-callees
  "Calls to names that are never defn'd, not core, not interop/aliased."
  [db core-names]
  (let [defined (:arities (defined-arities db))]
    (sort (into []
      (map (fn [row] (let [[caller callee _ line] (vec row)] [caller callee line]))
        (filter (fn [row]
                  (let [[_ callee _ _] (vec row)]
                    (and (not (contains? defined callee))
                         (not (contains? core-names callee))
                         (not (interop-name? callee)))))
                (all-calls db)))))))

(defn require-cycles
  "Every require cycle among the indexed namespaces, as named closed paths
   (ns … ns) — the static shape of BUG-064's cold-AOT loader deadlock, found
   WITHOUT loading a namespace. The edges are the `:ns/requires` facts; the
   detection is source-graph/cycles, the ONE owner of cycle knowledge — this
   is the query-side door to it, not a second implementation. An empty result
   is the only good answer."
  [db]
  (let [rows (datom/q '[:find ?n ?d :where [?e :ns/name ?n] [?e :ns/requires ?d]] db)
        edges (reduce (fn [m row]
                        (let [[n d] (vec row)]
                          (update m n (fn [deps] (conj (vec (or deps [])) d)))))
                      {} rows)]
    (sg/cycles (sort (keys edges)) (fn [n] (get edges n [])))))

; ── reaches as a first-class relation (the unification) ──────────────────────
;
; The transitive closure of the call graph is ONE relation, :~reaches, whose
; three access modes ARE the three questions asked of a call graph:
;   [?a :~reaches ?b] ?a bound  → reachable(a)  (:bf, what a depends on)
;   [?a :~reaches ?b] ?b bound  → impact(b)     (:fb, what breaks if b changes)
;   [?a :~reaches ?b] both      → reaches?(a,b) (:bb, does a reach b?)
; So `reachable` and `impact` are not two functions with two closures — they are
; two adornments of one relation, and the relation composes inside any query.

(defn reaches-provider
  "The :~reaches provider: transitive-closure edges of the call graph, served in
   whichever access mode the query demanded. `bounds` = {:e from :v to}; each
   bound slot seeds the REACH fixpoint so only the relevant cone is computed
   (the native magic/scoped path), never the whole closure when a seed exists.
     :bf  from bound → forward cone   [from ?to]
     :fb  to   bound → reverse cone   [?from to]
     :bb  both bound → probe          [from to] if from reaches to, else []
     :ff  neither    → the full closure"
  [db mode bounds args]
  (let [from (get bounds :e)
        to (get bounds :v)]
    (cond
      (and (some? from) (some? to))
        ; probe: is `to` in from's forward cone?
        (let [cone (into [] (datom/q '[:find ?b :in $ % ?a :where (reaches ?a ?b)]
                                     db REACH from))]
          (if (some (fn [r] (= (get r 0) to)) cone) [[from to]] []))
      (some? from)
        (mapv (fn [r] [from (get r 0)])
              (into [] (datom/q '[:find ?b :in $ % ?a :where (reaches ?a ?b)]
                                db REACH from)))
      (some? to)
        ; reverse cone: asked of the FLIPPED rules so the bound slot is the
        ; first argument and the magic-sets kernel computes only the cone.
        (mapv (fn [r] [(get r 0) to])
              (into [] (datom/q '[:find ?a :in $ % ?b :where (reaches-r ?b ?a)]
                                db REACH-REV to)))
      :else
        (mapv (fn [r] [(get r 0) (get r 1)])
              (into [] (datom/q '[:find ?a ?b :in $ % :where (reaches ?a ?b)]
                                db REACH))))))

(defn register-reaches!
  "Register :~reaches over the call graph. Idempotent (re-registration replaces).
   Returns :~reaches. Call once before using the relation in a query; the
   codebase helpers `reachable`/`impact` register on demand."
  []
  (compiler.datalog.relation/register-relation! :~reaches
    {:arity 2 :modes #{:bf :fb :bb} :extension :derived
     :maintenance :recompute
     :tags #{:codebase :graph}
     :doc "transitive closure of the call graph (caller reaches callee)"
     :provider reaches-provider}))

(defn reachable
  "Every fn transitively reachable FROM `from` — what `from` depends on. The
   forward (:bf) access mode of the :~reaches relation."
  [db from]
  (register-reaches!)
  (sort (into []
    (datom/q '[:find ?to :in $ ?from :where [?from :~reaches ?to]]
             db from))))

(defn impact
  "Every fn that transitively calls `name` — what breaks if `name` changes. The
   reverse (:fb) access mode of the :~reaches relation."
  [db name]
  (register-reaches!)
  (sort (into []
    (datom/q '[:find ?who :in $ ?name :where [?who :~reaches ?name]]
             db name))))
(defn reachable-qualified
  "Every fully-qualified fn transitively reachable FROM `from` over the RESOLVED
   call graph — the cross-namespace counterpart of `reachable`, keyed by
   `:fn/qualified` (`\"ns/name\"`). An edge with no resolved target (core,
   interop, `:refer :all`, a shadowed or dynamic call) is absent here;
   `dependency-cone` reports those as named evidence."
  [db from]
  (let [edges (reduce (fn [m r]
                        (let [f (get r 0) t (get r 1)]
                          (update m f (fn [s] (conj (or s #{}) t)))))
                      {}
                      (datom/q '[:find ?from ?to
                                 :where
                                 [?c :call/caller-qualified ?from]
                                 [?c :call/callee-qualified ?to]] db))]
    (sort (vec
      (loop [frontier (vec (get edges from #{}))
             seen (into #{from} (get edges from #{}))]
        (if (empty? frontier)
          (disj seen from)
          (let [fresh (reduce (fn [acc n]
                                (reduce (fn [a t] (if (contains? seen t) a (conj a t)))
                                        acc (get edges n #{})))
                              #{} frontier)]
            (recur (vec fresh) (into seen fresh)))))))))

(defn dependency-cone
  "Fail-closed dependency evidence for the fully-qualified fn `root` (`ns/name`,
   the identity `:fn/qualified` mints): its whole transitive call cone, every
   edge marked with whether it resolved to an indexed definition.

   `{:root :reached :calls :complete}`
     :reached   every qualified name in the cone, `root` included
     :calls     one row per call site whose caller is in the cone:
                {:caller :callee :callee-qualified :line :status}
                :defined    the canonical target IS an indexed definition
                :undefined  a canonical target is NOT defined in this corpus
                :unresolved no canonical target exists (core, interop,
                            `:refer :all`, a shadowed name, a dynamic call)
     :root-defined whether the requested function itself was indexed
     :complete  true only when root is indexed AND every call is :defined

   `:complete false` is the honest answer for a cone that leaves the indexed
   corpus: the missing evidence is in `:calls`, one named site at a time, and a
   placement gate must refuse rather than treat the resolved part as the whole."
  [db root]
  (let [reached (reachable-qualified db root)
        nodes (into #{root} reached)
        defined (into #{} (map (fn [r] (get r 0)))
                      (datom/q '[:find ?q :where [?d :fn/qualified ?q]] db))
        cqs (reduce (fn [m r] (assoc m (get r 0) (get r 1)))
                    {} (datom/q '[:find ?c ?q :where [?c :call/callee-qualified ?q]] db))
        rows (datom/q '[:find ?c ?caller ?callee ?line
                        :where
                        [?c :call/caller-qualified ?caller]
                        [?c :call/callee ?callee]
                        [?c :call/line ?line]] db)
        classified
          (into []
            (map (fn [r]
                  (let [e (get r 0) caller (get r 1) callee (get r 2) line (get r 3)
                        cq (get cqs e)
                        status (cond
                                 (nil? cq) :unresolved
                                 (contains? defined cq) :defined
                                 :else :undefined)]
                    {:caller caller :callee callee
                     :callee-qualified cq :line line :status status})))
            (filter (fn [r] (contains? nodes (get r 1))) rows))]
    {:root root
     :root-defined (contains? defined root)
     :reached (vec (sort nodes))
     :calls classified
     :complete (and (contains? defined root)
                    (every? (fn [c] (= :defined (:status c))) classified))}))

(defn find-by-type
  "Fns whose return MAY include `tag` (string, e.g. \"string\") — L10."
  [db tag]
  (sort (into []
    (datom/q '[:find ?name ?src
               :in $ ?wanted
               :where
               [?d :fn/name ?name]
               [?d :fn/ret-tag ?wanted]
               [?d :fn/ret-source ?src]]
             db tag))))

(defn find-returning-only
  "Fns whose return is entirely within `tags` (a set of strings).

   Two linear reads and a filter, not a `:not-join`: a nested sub-query
   re-runs once per outer row, so the datalog-only spelling is quadratic
   in the number of definitions. The same relation, with no rescan."
  [db tags]
  (let [rows (datom/q '[:find ?name ?t
                        :where
                        [?d :fn/name ?name]
                        [?d :fn/ret-tag ?t]]
                      db)
        by-name (reduce (fn [m row]
                          (let [[n t] (vec row)]
                            (update m n (fn [s] (conj (or s #{}) t)))))
                        {} rows)
        ok (filter (fn [e] (every? (fn [t] (contains? tags t)) (val e)))
                   (seq by-name))]
    (sort (into [] (map (fn [e] [(key e)]) ok)))))

(defn core-callee-names
  "The always-defined set: native core/sugar fallback names, plus this ns's."
  [ns-str]
  (set (concat (env/implicit-names)
               (BeamLisp.Env/public_names ns-str))))


;; ── whole-program Datom & Auth static audits ──────────────────────────

(defn- offset-fact-id [base m]
  (if (and (map? m) (ec.core.types/integer? (:db/id m)))
    (if (< (:db/id m) 0)
      (assoc m :db/id (- (:db/id m) base))
      (assoc m :db/id (- 0 (+ base (:db/id m) 1))))
    m))

(defn transact-sources!
  "Index and transact a sequence of `[ns-str src]` pairs in bounded batches
   with disjoint per-file tempids (much faster than one transaction per file)."
  [conn sigs ns-src-pairs]
  (let [pairs (vec ns-src-pairs)
        n (count pairs)]
    (loop [i 0]
      (when (< i n)
        (let [end (min n (+ i 32))
              tx (loop [j i acc []]
                   (if (>= j end)
                     acc
                     (let [[ns-str src] (nth pairs j)
                           facts (index-source sigs ns-str src)
                           base (* (+ (- j i) 1) 1000000)
                           add-all (fn [a xs] (reduce (fn [a2 x] (conj a2 (offset-fact-id base x))) a xs))]
                       (recur (inc j)
                              (-> acc
                                  (add-all (:fn facts))
                                  (add-all (:calls facts))
                                  (add-all (:instr facts))
                                  (add-all (:requires facts))
                                  (add-all (:schema facts))
                                  (add-all (:qsite facts)))))))]
          (when (seq tx) (datom/transact! conn tx)))
        (recur (+ i 32))))))

(defn- reverse-call-graph
  "Build `{:rows all-call-rows :rev {callee -> #{callers...}}}` in one pass."
  [db]
  (let [rows (datom/q '[:find ?cq ?caller ?callee ?calleeq
                        :where [?c :call/caller ?caller]
                               [?c :call/callee ?callee]
                               [(get-else $ ?c :call/caller-qualified ?caller) ?cq]
                               [(get-else $ ?c :call/callee-qualified ?callee) ?calleeq]]
                      db)
        rev (reduce (fn [m row]
                      (let [[cq caller callee calleeq] (vec row)]
                        (-> m
                            (update calleeq (fn [s] (conj (or s #{}) cq)))
                            (update callee (fn [s] (conj (or s #{}) cq))))))
                    {} rows)]
    {:rows rows :rev rev}))

(defn- reverse-bfs-chains
  "O(V + E) level-by-level multi-source reverse BFS from `seeds`
   (`{node -> {:kind k :sink s :chain [...]}}`) backwards along `rev-edges`
   up to `max-depth` hops. Computes shortest sink chains for EVERY reachable
   caller in one single pass."
  [rev-edges seeds max-depth]
  (loop [frontier (vec (keys seeds))
         dist seeds
         depth 0]
    (if (or (empty? frontier) (>= depth max-depth))
      dist
      (let [[nf nd]
            (reduce (fn [[q d] node]
                      (let [info (get d node)]
                        (reduce (fn [[q2 d2] caller]
                                  (if (contains? d2 caller)
                                    [q2 d2]
                                    [(conj q2 caller)
                                     (assoc d2 caller
                                            {:kind (:kind info)
                                             :sink (:sink info)
                                             :chain (into [caller] (:chain info))})]))
                                [q d]
                                (get rev-edges node))))
                    [[] dist]
                    frontier)]
        (recur nf nd (inc depth))))))

(defn transitive-nplus1
  "Cross-namespace transitive N+1 detector over the indexed codebase DB.
   Uses a single O(V + E) reverse multi-source BFS to find every call site
   inside a per-element loop (`:call/loop-depth >= 1`) that directly OR
   transitively reaches a Datom store read (`STORE-READ-NAMES`) or expensive
   auth operation (`EXPENSIVE-AUTH-NAMES`).

   Returns a sorted vector of `{:caller :callee :line :depth :kind :chain}`."
  [db]
  (let [{:keys [reads auth callee-name]} (vocab)
        {:keys [rows rev]} (reverse-call-graph db)
        sink-kind (fn [raw]
                    (let [cn (callee-name raw)]
                      (cond
                        (contains? reads cn) :datom-read
                        (contains? auth cn) :auth-op
                        :else nil)))
        seeds (reduce (fn [m row]
                        (let [[_ _ callee calleeq] (vec row)
                              k (sink-kind callee)]
                          (if k
                            (-> m
                                (assoc calleeq {:kind k :sink callee :chain [callee]})
                                (assoc callee  {:kind k :sink callee :chain [callee]}))
                            m)))
                      {} rows)
        reach (reverse-bfs-chains rev seeds 8)
        loop-sites (datom/q '[:find ?cq ?caller ?callee ?calleeq ?line ?d
                              :where [?c :call/loop-depth ?d] [(>= ?d 1)]
                                     [?c :call/caller ?caller]
                                     [?c :call/callee ?callee]
                                     [?c :call/line ?line]
                                     [(get-else $ ?c :call/caller-qualified ?caller) ?cq]
                                     [(get-else $ ?c :call/callee-qualified ?callee) ?calleeq]]
                            db)]
    (vec
      (sort-by (fn [r] [(:caller r) (:line r) (:callee r)])
        (keep
          (fn [row]
            (let [[cq _caller callee calleeq line depth] (vec row)
                  direct (sink-kind callee)]
              (if direct
                {:caller cq :callee callee :line line :depth depth
                 :kind direct :chain [cq callee]}
                (when-let [info (or (get reach calleeq) (get reach callee))]
                  {:caller cq :callee callee :line line :depth depth
                   :kind (:kind info)
                   :chain (into [cq] (:chain info))}))))
          loop-sites)))))

(defn- schema-index-map [db]
  (let [rows (datom/q '[:find ?ident ?vt ?uniq ?idx
                        :where [?s :schema/ident ?ident]
                               [(get-else $ ?s :schema/valueType :unknown) ?vt]
                               [(get-else $ ?s :schema/unique :none) ?uniq]
                               [(get-else $ ?s :schema/index false) ?idx]]
                      db)]
    (reduce (fn [m row]
              (let [[ident vt uniq idx] (vec row)
                    prev (get m ident)]
                (assoc m ident
                       {:ident ident
                        :valueType (if (not= :unknown vt) vt (:valueType prev))
                        :unique (if (not= :none uniq) uniq (:unique prev))
                        :index (or (= true idx) (= true (:index prev)))})))
            {}
            rows)))

(defn unindexed-query-filters
  "Bound-value query filters (`[?e :attr val]` / `eids-by` / `:avet`) whose
   attribute is declared in the codebase schema WITHOUT `:db/index true`,
   `:db/unique`, or `:db.type/ref` — causing full-column scans."
  [db]
  (let [smap (schema-index-map db)
        sites (datom/q '[:find ?caller ?ns ?attr ?line
                         :where [?q :qsite/kind :avet-filter]
                                [?q :qsite/caller ?caller]
                                [?q :qsite/ns ?ns]
                                [?q :qsite/attr ?attr]
                                [?q :qsite/line ?line]]
                       db)]
    (vec
      (sort-by (fn [r] [(:ns r) (:line r) (:attr r)])
        (keep (fn [row]
                (let [[caller ns attr line] (vec row)
                      spec (get smap attr)]
                  (when (and spec
                             (not (:index spec))
                             (nil? (:unique spec))
                             (not= :db.type/ref (:valueType spec)))
                    {:caller caller :ns ns :attr attr :line line
                     :kind :unindexed-filter})))
              sites)))))

(defn invalid-lookup-refs
  "Lookup refs `[:attr val]` in `datom/pull` or `datom/entity` whose attribute
   is declared in the codebase schema WITHOUT `:db/unique` — a guaranteed runtime
   error caught statically."
  [db]
  (let [smap (schema-index-map db)
        sites (datom/q '[:find ?caller ?ns ?attr ?line
                         :where [?q :qsite/kind :lookup-ref]
                                [?q :qsite/caller ?caller]
                                [?q :qsite/ns ?ns]
                                [?q :qsite/attr ?attr]
                                [?q :qsite/line ?line]]
                       db)]
    (vec
      (sort-by (fn [r] [(:ns r) (:line r) (:attr r)])
        (keep (fn [row]
                (let [[caller ns attr line] (vec row)
                      spec (get smap attr)]
                  (when (and spec (nil? (:unique spec)))
                    {:caller caller :ns ns :attr attr :line line
                     :kind :non-unique-lookup-ref})))
              sites)))))

(defn wildcard-degradations
  "Functions that directly or transitively perform a wildcard Datom read
   (`datom/entity`, `datom/entity-datoms`, `datom/basis-t`, or `datom/pull '[*]`),
   forcing LiveView auto-narrowing and `datom/memo` to fail closed to `:all`.
   Uses O(V + E) reverse multi-source BFS. Returns sorted `{:fn :sink :chain}`."
  [db]
  (let [{:keys [wildcards callee-name]} (vocab)
        {:keys [rows rev]} (reverse-call-graph db)
        pull-wild-fns (set (map first (datom/q '[:find ?caller
                                                 :where [?q :qsite/kind :pull-wildcard]
                                                        [?q :qsite/caller ?caller]] db)))
        all-fns (set (map first (datom/q '[:find ?q :where [?f :fn/qualified ?q]] db)))
        wild-seeds (merge
                     (reduce (fn [m row]
                               (let [[_ _ callee calleeq] (vec row)]
                                 (if (contains? wildcards (callee-name callee))
                                   (-> m
                                       (assoc calleeq {:kind :wildcard :sink callee :chain [callee]})
                                       (assoc callee  {:kind :wildcard :sink callee :chain [callee]}))
                                   m)))
                             {} rows)
                     (reduce (fn [m f]
                               (assoc m f {:kind :wildcard :sink "pull '[*]" :chain [f "pull '[*]"]}))
                             {} pull-wild-fns))
        reach (reverse-bfs-chains rev wild-seeds 8)]
    (vec
      (sort-by :fn
        (keep (fn [fn-q]
                (when-let [info (get reach fn-q)]
                  {:fn fn-q :sink (:sink info) :chain (:chain info)}))
              all-fns)))))

(defn- caller-ns [caller]
  (when (string? caller)
    (let [i (index-of caller "/")]
      (if (some? i) (subs caller 0 i) nil))))

(defn audit-diagnostics
  "Whole-program Datom/Auth audit findings as standard `diag` records suitable
   for `errors/render`."
  [db]
  (let [n1 (mapv (fn [r]
                   (let [ns-name (or (caller-ns (:caller r)) "<unknown>")
                         line (max 1 (or (:line r) 1))]
                     (diag/warning :transitive-n+1
                                   (str "Transitive N+1 (" (name (:kind r)) ") inside loop: "
                                        (join " -> " (:chain r)))
                                   {:line line :col 1 :file ns-name}
                                   {})))
                 (transitive-nplus1 db))
        ui (mapv (fn [r]
                   (let [line (max 1 (or (:line r) 1))]
                     (diag/warning :unindexed-query-filter
                                   (str "Bound filter on unindexed attribute " (pr-str (:attr r))
                                        " — add :db/index true to avoid a full-column scan")
                                   {:line line :col 1 :file (:ns r)}
                                   {})))
                 (unindexed-query-filters db))
        lr (mapv (fn [r]
                   (let [line (max 1 (or (:line r) 1))]
                     (diag/error :non-unique-lookup-ref
                                 (str "Lookup ref uses " (pr-str (:attr r))
                                      ", which has no :db/unique in schema (runtime failure)")
                                 {:line line :col 1 :file (:ns r)}
                                 {})))
                 (invalid-lookup-refs db))]
    (into (into n1 ui) lr)))

(defn render-audit
  "Render `audit-diagnostics` through `errors/render` with caret source excerpts
   when `src-by-ns` supplies the namespace's text, and zero raw machine tuples."
  ([db] (render-audit db {}))
  ([db src-by-ns]
   (mapv (fn [d]
           (let [ns-key (or (:file d) "<source>")
                 src (get src-by-ns ns-key)]
             (if (string? src)
               (errors/render ns-key src d)
               (str ns-key ":" (or (:line d) 1) ": " (:msg d)))))
         (audit-diagnostics db))))
