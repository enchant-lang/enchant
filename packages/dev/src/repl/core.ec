(ns ^:native dev.repl.core
  (:require [dev.source.edit :as edit]
            [dev.repl.inspector :as insp]
            [dev.source.transaction]))

;; ============================================================================
;; dev.repl.core — Interactive REPL & Smalltalk-Style Discoverability
;;
;; 100% pure Enchant. Built on tiny VM reflection seams (`ec.env/*`, `ec.idx/*`,
;; `ec.anf/inspect`, `dev.source.edit`, `dev.source.transaction`, `ec.realm/run-isolated`).
;;
;; Discoverability verbs (Smalltalk System Browser + Spotter + MethodFinder):
;;   - `doc`, `source`, `dir`, `apropos`, `find-doc`
;;   - `macroexpand-1`, `macroexpand-all`
;;   - `browse`        — live System Browser over namespaces / protocols / multimethods
;;   - `spotter`       — omnibox fuzzy search across vars, builtins, protocols, & ecidx
;;   - `senders`       — who calls this symbol (ecidx + live REPL source scan)
;;   - `implementors`  — which types/dispatch values implement a protocol or multimethod
;;   - `what-can`      — Smalltalk "what messages does this object understand?"
;;   - `find-fn`       — Smalltalk MethodFinder: search pure fns by input/output example!
;;   - `proof`         — live purity, AARA heap cap, & concolic witnesses for a var
;;   - `trace!` / `untrace!` / `trace-log` — live call tracing without editing files
;;   - `dirty`         — list vars created/modified in the REPL not yet saved to disk
;;   - `save-def!`     — promote a REPL definition to its .ec file via dev.source.edit + wb/tx
;;   - `capture-example!` — turn a live call + result into a `(dev.test/defexample ...)` test
;;   - `fork!`         — run a speculative experiment in an isolated realm (`:reap? true`)
;; ============================================================================

;; ── Helpers ─────────────────────────────────────────────────────────────────

(defn- sym-name-str [x]
  (cond
    (string? x)  x
    (keyword? x) (name x)
    :else        (str x)))

(defn- active-ns []
  (or (ec.system.process/pdict-get :repl/ns) (ec.env/current-ns)))

(defn split-qualified
  "Split `sym` (symbol or string) into `[ns-str short-str]`, resolving aliases
   against the active REPL namespace."
  [sym]
  (let [s   (sym-name-str sym)
        cur (active-ns)
        idx (ec.str/index-of s "/")]
    (if (and (int? idx) (> idx 0) (< (+ idx 1) (count s)))
      (let [prefix (ec.str/subs s 0 idx)
            short  (ec.str/subs s (+ idx 1) (count s))
            al     (get (ec.env/ns-aliases cur) prefix)]
        [(or al prefix) short])
      (let [refers (ec.env/ns-refers cur)
            ref-ns (get refers s)]
        (cond
          ref-ns                     [ref-ns s]
          (ec.ns/has-var? cur s)     [cur s]
          (ec.ns/has-var? "user" s)  ["user" s]
          (ec.ns/has-var? "core" s)  ["core" s]
          :else                      [cur s])))))

(defn edit-distance
  "Levenshtein edit distance between two short strings (used for fuzzy suggestions)."
  [a b]
  (let [la (count a)
        lb (count b)]
    (cond
      (= la 0) lb
      (= lb 0) la
      (> (abs (- la lb)) 6) (+ (abs (- la lb)) 6)
      :else
      (let [init-row (loop [j 0 r []]
                       (if (> j lb) r (recur (+ j 1) (conj r j))))]
        (loop [i 1 prev init-row]
          (if (> i la)
            (nth prev lb)
            (let [ca (ec.str/subs a (- i 1) i)
                  next-row
                  (loop [j 1 cur [i]]
                    (if (> j lb)
                      cur
                      (let [cb   (ec.str/subs b (- j 1) j)
                            cost (if (= ca cb) 0 1)
                            del  (+ (nth prev j) 1)
                            ins  (+ (nth cur (- j 1)) 1)
                            sub  (+ (nth prev (- j 1)) cost)
                            best (min del (min ins sub))]
                        (recur (+ j 1) (conj cur best)))))]
              (recur (+ i 1) next-row))))))))

(defn- lc [s]
  (ec.str/downcase (str s)))

;; ── Core Introspection (`doc`, `source`, `dir`, `apropos`, `find-doc`) ─────

(defn var-info
  "Return structured metadata + live value info for `sym`."
  [sym]
  (let [[ns-s short-s] (split-qualified sym)
        m              (ec.env/var-meta ns-s short-s)
        val            (ec.ns/fetch ns-s short-s)
        src            (or (:source m)
                           (when (fn? val) (ec.fn/source val)))]
    {:ns        ns-s
     :name      short-s
     :qname     (str ns-s "/" short-s)
     :exists?   (or (some? m) (ec.ns/has-var? ns-s short-s))
     :doc       (:doc m)
     :arglists  (:arglists m)
     :file      (or (:file m) (ec.sys/source-path ns-s))
     :line      (:line m)
     :macro?    (boolean (:macro m))
     :private?  (boolean (:private m))
     :repl?     (boolean (:repl? m))
     :type-tag  (ec.env/type-tag val)
     :source    src}))

(defn doc
  "Return (and optionally format) documentation, arglists, and location for `sym`."
  [sym]
  (let [info (var-info sym)]
    (if (:exists? info)
      info
      ;; Fall back to checking builtins and protocols!
      (let [s      (sym-name-str sym)
            protos (ec.env/protocols)
            pms    (get protos s)
            b?     (some (fn [b] (= b s)) (ec.env/builtins))]
        (cond
          pms {:kind :protocol :name s :methods pms}
          b?  {:kind :builtin :name s :doc (str "Native Enchant builtin `" s "`")}
          :else {:exists? false :name s :error (str "No info found for " s)})))))

(defn source
  "Return the exact source string for `sym` (from REPL var_meta, live closure, or file)."
  [sym]
  (let [info (var-info sym)]
    (or (:source info)
        (when (and (:file info) (ec.io.files/exists? (:file info)))
          (let [file-src (ec.io.files/read (:file info))
                sp       (edit/find-form-span file-src (:name info))]
            (when sp
              (ec.str/subs file-src (:start sp) (+ (:start sp) (:len sp)))))))))

(defn dir
  "Return sorted public/defined symbol names in namespace `ns-sym` (resolves aliases)."
  ([] (dir (ec.env/current-ns)))
  ([ns-sym]
   (let [raw    (sym-name-str ns-sym)
         cur    (ec.env/current-ns)
         target (or (get (ec.env/ns-aliases cur) raw) raw)
         vars   (ec.env/ns-vars target)]
     (if (empty? vars)
       ;; Also allow `(dir "ec.io.net")` to list native host builtins under prefix!
       (let [pref (str target "/")]
         (vec (sort
                (mapv (fn [b] (ec.str/subs b (count pref) (count b)))
                      (filter (fn [b] (ec.str/starts-with? b pref))
                              (ec.env/builtins))))))
       vars))))

(defn apropos
  "Find all loaded vars AND native builtins whose name contains `substr` (case-insensitive)."
  [substr]
  (let [needle (lc substr)
        ns-hits (reduce (fn [acc ns-s]
                          (reduce (fn [a v]
                                    (if (ec.str/contains? (lc v) needle)
                                      (conj a {:qname (str ns-s "/" v) :ns ns-s :name v :kind :var})
                                      a))
                                  acc
                                  (ec.env/ns-vars ns-s)))
                        []
                        (ec.env/namespaces))
        b-hits  (reduce (fn [acc b]
                          (if (ec.str/contains? (lc b) needle)
                            (conj acc {:qname b :ns "builtin" :name b :kind :builtin})
                            acc))
                        []
                        (ec.env/builtins))]
    (vec (concat ns-hits b-hits))))

(defn find-doc
  "Search loaded var names and docstrings for `substr` (case-insensitive)."
  [substr]
  (let [needle (lc substr)]
    (reduce (fn [acc ns-s]
              (reduce (fn [a v]
                        (let [m (ec.env/var-meta ns-s v)
                              d (or (:doc m) "")]
                          (if (or (ec.str/contains? (lc v) needle)
                                  (ec.str/contains? (lc d) needle))
                            (conj a {:qname (str ns-s "/" v) :doc d :arglists (:arglists m)})
                            a)))
                      acc
                      (ec.env/ns-vars ns-s)))
            []
            (ec.env/namespaces))))

(defn macroexpand-1 [form]
  (ec.env/macroexpand-1 form))

(defn macroexpand-all [form]
  (ec.env/macroexpand-all form))

;; ── Smalltalk-Style Discoverability (`browse`, `spotter`, `senders`,
;;    `implementors`, `what-can`, `find-fn`) ────────────────────────────────

(defn browse
  "Smalltalk System Browser in data form:
     (browse)            → overview of namespaces, protocols, multimethods, dirty REPL vars
     (browse :protocols) → all protocols + their methods & implementing types
     (browse :builtins)  → native builtins grouped by prefix
     (browse 'my.ns)     → every definition in `my.ns` with arglists, doc, file/line, repl?"
  ([]
   (let [nss    (ec.env/namespaces)
         protos (ec.env/protocols)
         mms    (ec.env/multimethods)]
     {:current-ns   (ec.env/current-ns)
      :namespaces   (mapv (fn [n] {:ns n :vars (count (ec.env/ns-vars n))}) nss)
      :protocols    (vec (sort (keys protos)))
      :multimethods (vec (sort (keys mms)))
      :builtin-count (count (ec.env/builtins))}))
  ([target]
   (cond
     (= target :protocols)
     (let [protos (ec.env/protocols)
           pimpls (ec.env/protocol-impls)]
       (reduce (fn [acc entry]
                 (let [pname   (first entry)
                       methods (second entry)]
                   (assoc acc pname
                          (mapv (fn [m] {:method m :types (or (get pimpls m) [])})
                                methods))))
               {}
               protos))

     (= target :multimethods)
     (ec.env/multimethods)

     (= target :builtins)
     (reduce (fn [acc b]
               (let [idx (ec.str/index-of b "/")
                     grp (if (and (int? idx) (> idx 0))
                           (ec.str/subs b 0 idx)
                           "core")]
                 (assoc acc grp (conj (or (get acc grp) []) b))))
             {}
             (ec.env/builtins))

     :else
     (let [raw    (sym-name-str target)
           cur    (ec.env/current-ns)
           ns-s   (or (get (ec.env/ns-aliases cur) raw) raw)
           vars   (ec.env/ns-vars ns-s)]
       {:ns      ns-s
        :file    (ec.sys/source-path ns-s)
        :aliases (ec.env/ns-aliases ns-s)
        :defs    (mapv (fn [v]
                         (let [m (ec.env/var-meta ns-s v)]
                           {:name     v
                            :arglists (:arglists m)
                            :doc      (:doc m)
                            :line     (:line m)
                            :macro?   (boolean (:macro m))
                            :private? (boolean (:private m))
                            :repl?    (boolean (:repl? m))}))
                       vars)}))))

(defn spotter
  "Smalltalk / Glamorous Toolkit Spotter: unified fuzzy search across live vars,
   native builtins, protocols, multimethods, and the semantic `ecidx` project index."
  ([query] (spotter query {}))
  ([query opts]
   (let [k        (or (:k opts) 10)
         needle   (lc query)
         live     (apropos query)
         protos   (reduce (fn [acc entry]
                            (let [pname (first entry)]
                              (if (ec.str/contains? (lc pname) needle)
                                (conj acc {:name pname :kind :protocol :methods (second entry)})
                                acc)))
                          []
                          (ec.env/protocols))
         mms      (reduce (fn [acc entry]
                            (let [mname (first entry)]
                              (if (ec.str/contains? (lc mname) needle)
                                (conj acc {:name mname :kind :multimethod :dispatch-vals (second entry)})
                                acc)))
                          []
                          (ec.env/multimethods))
         idx-hits (try (ec.idx/ask query {:k k}) (catch _ []))
         idx-syms (try (ec.idx/symbols query k) (catch _ []))]
     {:query        query
      :live-vars    (vec (take k live))
      :protocols    protos
      :multimethods mms
      :index-ask    idx-hits
      :index-syms   idx-syms})))

(def ^:private special-forms
  ;; Evaluator forms that are not vars (runtime/src/macro_eval.rs SpecialAtoms).
  ["ns" "comment" "declare" "quote" "do" "if" "when" "when-not" "and" "or"
   "cond" "case" "let" "if-let" "when-let" "loop" "recur" "lazy-seq" "try"
   "catch" "finally" "throw" "fn" "def" "defn" "defn-" "defmacro" "defprotocol"
   "defrecord" "deftype" "reify" "extend-type" "extend-protocol" "require"
   "receive" "set!" "var" "->" "->>"])

(defn- ns-var-names [ns-s]
  (try (vec (or (ec.env/ns-vars ns-s) [])) (catch _ [])))

(defn completions
  "Sorted names that start with `prefix` and can be typed in the current
  namespace, for Tab completion in `ec repl`.
  - `alias/part` or `some.ns/part` completes vars of that namespace, plus
    qualified builtins such as `ec.anf/inspect`.
  - A bare prefix completes the current namespace's vars and refers, core vars,
    builtins, special forms, and aliases / namespace names followed by `/`."
  [prefix]
  (let [p       (str prefix)
        cur     (active-ns)
        aliases (into {} (map vec (or (ec.env/ns-aliases cur) [])))
        slash   (ec.str/index-of p "/")
        starts? (fn [part] (fn [s] (ec.str/starts-with? (str s) part)))]
    (->> (if (and (some? slash) (pos? slash))
           (let [q    (subs p 0 slash)
                 part (subs p (inc slash))]
             (concat (map #(str q "/" %) (filter (starts? part) (ns-var-names (get aliases q q))))
                     (filter (starts? p) (ec.env/builtins))))
           (filter (starts? p)
                   (concat (ns-var-names cur)
                           (map #(if (sequential? %) (str (first %)) (str %))
                                (or (try (ec.env/ns-refers cur) (catch _ nil)) []))
                           (ns-var-names "core")
                           (ns-var-names "ec.core")
                           (remove #(ec.str/contains? % "/") (ec.env/builtins))
                           special-forms
                           (map #(str % "/") (keys aliases))
                           (when (ec.str/contains? p ".")
                             (map #(str % "/") (ec.env/namespaces))))))
         (map str)
         distinct
         sort
         vec)))

(defn senders
  "Smalltalk Ctrl+N (Senders): find callers of `sym` across `ecidx` AND live REPL-defined fns."
  [sym]
  (let [[ns-s short-s] (split-qualified sym)
        qname          (str ns-s "/" short-s)
        idx-callers    (try (ec.idx/callers qname) (catch _ []))
        ;; Also scan live REPL-defined var sources so unsaved interactive fns appear as senders!
        live-callers   (reduce (fn [acc n]
                                 (reduce (fn [a v]
                                           (let [m   (ec.env/var-meta n v)
                                                 src (or (:source m)
                                                         (let [fv (ec.ns/fetch n v)]
                                                           (when (fn? fv) (ec.fn/source fv))))]
                                             (if (and (string? src)
                                                      (not (and (= n ns-s) (= v short-s)))
                                                      (or (ec.str/contains? src (str "(" short-s " "))
                                                          (ec.str/contains? src (str "(" short-s ")"))
                                                          (ec.str/contains? src (str "(" qname " "))
                                                          (ec.str/contains? src (str "(" qname ")"))))
                                               (conj a {:qname (str n "/" v)
                                                        :ns    n
                                                        :name  v
                                                        :file  (:file m)
                                                        :line  (:line m)
                                                        :repl? (boolean (:repl? m))})
                                               a)))
                                         acc
                                         (ec.env/ns-vars n)))
                               []
                               (ec.env/namespaces))]
    {:target       qname
     :live-callers live-callers
     :index-callers idx-callers}))

(defn impact
  "Exact transitive reverse call-graph impact via `ecidx`."
  [sym]
  (let [[ns-s short-s] (split-qualified sym)
        qname          (str ns-s "/" short-s)]
    {:target   qname
     :impacted (try (ec.idx/impact qname) (catch _ []))}))

(defn implementors
  "Smalltalk Ctrl+M (Implementors): show all types implementing a protocol/method,
   or all dispatch values implementing a multimethod."
  [sym]
  (let [s      (sym-name-str sym)
        protos (ec.env/protocols)
        pimpls (ec.env/protocol-impls)
        mms    (ec.env/multimethods)]
    (cond
      (contains? protos s)
      {:kind    :protocol
       :name    s
       :methods (mapv (fn [m] {:method m :types (or (get pimpls m) [])})
                      (get protos s))}

      (contains? pimpls s)
      {:kind  :protocol-method
       :name  s
       :types (get pimpls s)}

      (contains? mms s)
      {:kind          :multimethod
       :name          s
       :dispatch-vals (get mms s)}

      :else
      {:kind :unknown :name s :matches (apropos s)})))

(defn what-can
  "Smalltalk 'what messages does this object understand?':
   given ANY live value `v`, returns its type tag, every protocol method it
   implements, its map/record keys (if map-like), and available inspector views."
  [v]
  {:type-tag         (ec.env/type-tag v)
   :protocol-methods (insp/protocol-methods-for v)
   :keys             (when (map? v) (vec (keys v)))
   :record-type      (when (map? v) (get v :__type))
   :inspector-views  (insp/views v)})

(def *safe-finder-ops*
  [[1 "inc" inc] [1 "dec" dec] [1 "abs" abs] [1 "not" not] [:any "str" str]
   [1 "count" count] [1 "empty?" empty?] [1 "first" first] [1 "second" second]
   [1 "rest" rest] [1 "last" last] [1 "reverse" reverse] [1 "vec" vec] [1 "keys" keys]
   [1 "vals" vals] [1 "sort" sort] [:any "+" +] [:any "-" -] [:any "*" *] [2 "min" min] [2 "max" max]
   [2 "=" =] [2 "not=" not=] [2 "<" <] [2 "<=" <=] [2 ">" >] [2 ">=" >=]
   [2 "get" get] [2 "nth" nth] [2 "conj" conj] [3 "assoc" assoc] [2 "dissoc" dissoc]
   [2 "contains?" contains?] [:any "concat" concat] [2 "take" take] [2 "drop" drop]
   [1 "ec.str/upcase" ec.str/upcase] [1 "ec.str/downcase" ec.str/downcase]
   [1 "ec.str/trim" ec.str/trim] [1 "ec.str/length" ec.str/length]
   [2 "ec.str/contains?" ec.str/contains?] [2 "ec.str/starts-with?" ec.str/starts-with?]
   [2 "ec.str/ends-with?" ec.str/ends-with?] [2 "ec.str/split" ec.str/split]
   [2 "ec.str/join" ec.str/join] [3 "ec.str/replace" ec.str/replace]])

(defn- matches-example? [f args expected]
  (try
    (= (apply f args) expected)
    (catch _ false)))

(defn find-fn
  "Smalltalk MethodFinder (search by example!):
   `(find-fn [arg1 arg2 ...] expected)` or `(find-fn [args...] expected opts)`
   Probes safe core/string functions + pure functions in the current/specified
   namespace against your example inputs and returns every function name whose
   output equals `expected`."
  ([args expected] (find-fn args expected {}))
  ([args expected opts]
   (let [argc     (count args)
         cur-ns   (active-ns)
         ns-list  (or (:namespaces opts)
                      (if (= cur-ns "user") ["user"] [cur-ns "user"]))
         core-hits (reduce (fn [acc entry]
                             (let [ar (nth entry 0)
                                   nm (nth entry 1)
                                   f  (nth entry 2)]
                               (if (and (or (= ar :any) (= ar argc))
                                        (matches-example? f args expected))
                                 (conj acc nm)
                                 acc)))
                           []
                           *safe-finder-ops*)
         ns-hits   (reduce (fn [acc ns-s]
                             (reduce (fn [a v]
                                       (let [val (ec.ns/fetch ns-s v)
                                             m   (ec.env/var-meta ns-s v)]
                                         ;; Only probe non-macro functions that don't end with `!`
                                         (if (and (fn? val)
                                                  (not (:macro m))
                                                  (not (ec.str/starts-with? v "*"))
                                                  (not (ec.str/ends-with? v "!"))
                                                  (matches-example? val args expected))
                                           (conj a (str ns-s "/" v))
                                           a)))
                                     acc
                                     (ec.env/ns-vars ns-s)))
                           []
                           ns-list)]
     {:args     args
      :expected expected
      :matches  (vec (concat ns-hits core-hits))})))

;; ── Proof & Live Call Tracing (`proof`, `trace!`, `untrace!`, `trace-log`) ─

(defn proof
  "Run `ec.anf/inspect` on the live definition of `sym` and return its purity,
   AARA heap certificates, and concolic witnesses."
  [sym]
  (let [src (source sym)]
    (if (string? src)
      (let [info (ec.anf/inspect src)]
        {:sym       (sym-name-str sym)
         :summaries (:summaries info)
         :witnesses (:witnesses (:deep info))
         :aara      (:aara (:deep info))})
      {:sym (sym-name-str sym) :error "no source available"})))

(def *traced-vars* (atom {}))
(def *trace-ring*  (atom []))

(defn clear-trace-log! []
  (reset! *trace-ring* [])
  :ok)

(defn trace-log
  ([] @*trace-ring*)
  ([n]
   (let [xs  @*trace-ring*
         len (count xs)]
     (if (> len n) (ec.vec/subvec xs (- len n) len) xs))))

(defn- record-trace! [entry]
  (swap! *trace-ring*
         (fn [xs]
           (let [next (conj xs entry)]
             (if (> (count next) 256)
               (ec.vec/subvec next 1 (count next))
               next)))))

(defn trace!
  "Wrap a live function var `sym` so every call records `{:fn :args :result :us}`
   into `*trace-ring*` without editing any source file."
  [sym]
  (let [[ns-s short-s] (split-qualified sym)
        qname          (str ns-s "/" short-s)
        orig           (ec.ns/fetch ns-s short-s)]
    (when-not (fn? orig)
      (throw (str "dev.repl.core/trace!: " qname " is not a live function")))
    (when-not (contains? @*traced-vars* qname)
      (swap! *traced-vars* assoc qname {:ns ns-s :name short-s :orig orig}))
    (let [base-orig (:orig (get @*traced-vars* qname))
          wrapper   (fn [& call-args]
                      (let [t0  (ec.core.time/monotonic :nanosecond)
                            res (try
                                  {:ok true :val (apply base-orig call-args)}
                                  (catch e
                                    {:ok false :err e}))
                            us  (/ (- (ec.core.time/monotonic :nanosecond) t0) 1000.0)]
                        (if (:ok res)
                          (do
                            (record-trace! {:fn qname :args (vec call-args) :result (:val res) :us us})
                            (:val res))
                          (do
                            (record-trace! {:fn qname :args (vec call-args) :error (str (:err res)) :us us})
                            (throw (:err res))))))]
      ;; Bind wrapper directly in target namespace without overwriting original source var_meta
      (let [old-meta (ec.env/var-meta ns-s short-s)
            prev-ns  (ec.env/set-ns! ns-s)]
        (try
          (eval (list 'def (symbol short-s) wrapper))
          (when old-meta
            (ec.env/set-var-meta! ns-s short-s (assoc old-meta :traced? true)))
          (finally
            (ec.env/set-ns! prev-ns))))
      {:traced qname})))

(defn untrace!
  "Restore original unwrapped function for `sym` (or all traced vars if no arg)."
  ([]
   (let [ks (vec (keys @*traced-vars*))]
     (mapv untrace! ks)))
  ([sym]
   (let [[ns-s short-s] (split-qualified sym)
         qname          (str ns-s "/" short-s)
         entry          (get @*traced-vars* qname)]
     (if entry
       (let [old-meta (ec.env/var-meta ns-s short-s)
             prev-ns  (ec.env/set-ns! ns-s)]
         (try
           (eval (list 'def (symbol short-s) (:orig entry)))
           (when old-meta
             (ec.env/set-var-meta! ns-s short-s (dissoc old-meta :traced?)))
           (finally
             (ec.env/set-ns! prev-ns)))
         (swap! *traced-vars* dissoc qname)
         {:untraced qname})
       {:untraced nil :note (str qname " was not traced")}))))

;; ── Live ↔ Source Promotion (`dirty`, `save-def!`, `capture-example!`, `fork!`)

(defn dirty
  "List all vars defined or redefined in the REPL that have not yet been synced to disk."
  ([]
   (reduce (fn [acc ns-s]
             (reduce (fn [a v]
                       (let [m (ec.env/var-meta ns-s v)]
                         (if (and (:repl? m)
                                  (string? (:source m))
                                  (not (ec.str/starts-with? v "*")))
                           (conj a {:ns ns-s :name v :qname (str ns-s "/" v) :source (:source m)})
                           a)))
                     acc
                     (ec.env/ns-vars ns-s)))
           []
           (ec.env/namespaces)))
  ([ns-sym]
   (let [ns-s (sym-name-str ns-sym)]
     (vec (filter (fn [x] (= (:ns x) ns-s)) (dirty))))))

(defn save-def!
  "Promote a live REPL definition `sym` directly into its `.ec` source file
   using AST-aware structural editing (`dev.source.edit`) + atomic rollback transaction
   (`dev.source.transaction`) + deep proof verification (`ec.anf/inspect`)."
  ([sym] (save-def! sym {}))
  ([sym opts]
   (let [[ns-s short-s] (split-qualified sym)
         src            (or (:code opts) (source (str ns-s "/" short-s)))
         target-file    (or (:file opts)
                            (:file (ec.env/var-meta ns-s short-s))
                            (ec.sys/source-path ns-s))]
     (when-not (string? src)
       (throw (str "dev.repl.core/save-def!: no source recorded for " ns-s "/" short-s)))
     (when-not (string? target-file)
       (throw (str "dev.repl.core/save-def!: cannot determine file for ns " ns-s " (pass {:file \"...\"})")))
     (when-not (:dry-run opts) (dev.source.transaction/recover-tx! (:root opts)))
     (let [existed   (ec.io.files/exists? target-file)
           orig      (if existed
                       (ec.io.files/read target-file)
                       (edit/append-definition target-file "" (str "(ns " ns-s ")")))
           existing  (edit/find-form-span (ec.anf/source-view target-file orig) short-s)
           correct-name (= [short-s] (mapv :name (:forms (ec.anf/inspect src))))
           next-src  (if-not correct-name orig
                       (if existing
                       (:source (edit/replace-defn-in-source target-file orig short-s src))
                       (edit/append-definition target-file orig src)))
           inspect-r (ec.anf/inspect (ec.anf/source-view target-file next-src))
           witnesses (:witnesses (:deep inspect-r))]
       (cond
         (not correct-name)
         {:ok false :error :wrong-definition :file target-file}
         (and (some? (:basis opts)) (not= (:basis opts) (ec.io.crypto/hex-encode (ec.io.crypto/sha256 orig))))
         {:ok false :error :stale-source :file target-file}
         (some #(= short-s (:fn %)) witnesses)
         {:ok false :error :rejected :file target-file :witnesses witnesses}
         (:dry-run opts)
         {:ok        true
          :dry-run   true
          :basis     (ec.io.crypto/hex-encode (ec.io.crypto/sha256 orig))
          :file      target-file
          :action    (if existing :replace :append)
          :symbol    (str ns-s "/" short-s)
          :witnesses witnesses}
         :else
         (let [tx0 (-> (dev.source.transaction/begin-tx (str "save-def:" ns-s "/" short-s))
                       (assoc :root (:root opts))
                       (dev.source.transaction/stage-write target-file next-src {:existed existed :content (when existed orig)}))
               tx1 (dev.source.transaction/commit-tx! tx0)
               old-m (or (ec.env/var-meta ns-s short-s) {})]
           (ec.env/set-var-meta! ns-s short-s (assoc old-m :file target-file :repl? false))
           {:ok        true
            :file      target-file
            :action    (if existing :replace :append)
            :symbol    (str ns-s "/" short-s)
            :witnesses witnesses
            :tx        tx1}))))))

(defn capture-example!
  "Freeze a live `(fn-sym args...) -> expected` call into a ready-to-run
   `(dev.test/defexample ...)` form (and optionally append it to `opts[:file]`)."
  ([fn-sym args expected] (capture-example! fn-sym args expected {}))
  ([fn-sym args expected opts]
   (let [fn-s   (sym-name-str fn-sym)
         label  (or (:name opts)
                    (str "example-" (ec.str/replace fn-s "/" "-") "-" (ec.sys/unique-id)))
         call-s (str "(" fn-s
                     (if (empty? args) "" (str " " (ec.str/join " " (mapv pr-str args))))
                     ")")
         form   (str "(dev.test/defexample " label "\n"
                     "  " call-s "\n"
                     "  " (pr-str expected) ")")]
     (if-let [f (:file opts)]
       (let [orig (if (ec.io.files/exists? f) (ec.io.files/read f) "")
             next (str (ec.str/trim-right orig) "\n\n" form "\n")
             tx   (dev.source.transaction/commit-tx! (dev.source.transaction/stage-write (dev.source.transaction/begin-tx (str "capture-example:" label)) f next))]
         {:ok true :name label :form form :file f :tx tx})
       {:ok true :name label :form form}))))

(defn fork!
  "Speculative 'What-If' REPL fork: execute `code` (or a 0-arity thunk) inside an
   isolated child realm (`ec.realm/run-isolated {:reap? true}`) so you can test
   risky changes without mutating the parent project realm."
  ([code-or-thunk] (fork! code-or-thunk {}))
  ([code-or-thunk opts]
   (let [realm-opts (merge {:reap? true :return-meta? true} opts)]
     (ec.realm/run-isolated
       realm-opts
       (fn []
         (if (fn? code-or-thunk)
           (code-or-thunk)
           (ec.eval/eval-captured (or (:ns opts) (ec.env/current-ns)) (str code-or-thunk))))))))


(defn install!
  "Freeze an Enchant file or project directory into a standalone native binary via ec install."
  ([target] (install! target {}))
  ([target opts]
   (let [bin (or (:ec-bin opts) "ec")
         parts (cond-> [bin "install" (str target)]
                 (:verify opts) (conj "--verify")
                 (:name opts)   (conj "--name" (str (:name opts)))
                 (:dir opts)    (conj "--dir" (str (:dir opts)))
                 (:json opts)   (conj "--json"))
         cmd (ec.str/join " " parts)]
     (ec.sys/shell cmd))))
