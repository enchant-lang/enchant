; packages/compiler/src/js/build.ec — namespaces → ES modules, linked at build time.
;
; `(build {:roots ["apps/bl-ed"] :entry "ed.main" :out "out/bl-ed"})` reads the
; entry namespace, follows its `(:require …)` graph through the roots, compiles
; every namespace with the BEAM compiler to bl-ANF, emits each as one ES module
; (js.emit), and writes them under `:out/ns/` beside the runtime (rt.mjs,
; abi.mjs, leaves.mjs, env.mjs); there is no hand-written core.
;
; LINKING. Every `:global {ns name}` is resolved HERE, not at run time:
;   1. a top-level def of THAT namespace           → its local JS binding
;   2. a def of a namespace it requires (by alias)  → an import
;   3. a compiled `core`/`cpp` def or a seeded row  → the compiled module's
;                                                     export (the registry
;                                                     rt/seed-core filled,
;                                                     read through E.fetch!)
;   4. otherwise                                    → a BUILD ERROR naming the
;                                                     namespace, name and line
; There is no hand-written core to link to: core and rt are compiled
; namespaces like any other (PLAN-163 cutover).
;
; HOST FFI. `(js/name args…)` — a :remote with module `js` — calls the host
; function `name` that the page registers (`H.<name>`). The set of host
; functions is declared by the app (`:host` in its build config), so an
; unknown one is a build error too. That keeps the closed-world audit the
; actor target has, without its allowlist file.

(ns js.build
  (:require [js.emit :as e]
            [reader-node :as rn]
            [compiler :as compiler]
            [system.ir :as ir]
            [system.js :as native] [js.evidence :as evidence]
            [js.namespace-stage :as namespace-stage]
            [lower :as lower]
            [bl.json :as json]
            [js.cache :as cache] [proc.admission :as admission]))

; ─── reading a namespace ────────────────────────────────────────────────────

(defn- rn-tag [n] (rn/node-tag (rn/node-form n)))
(defn- rn-items [n] (rn/node-items n))
(defn- rn-name [n] (rn/node-name (rn/node-form n)))
(defn- sym? [n s] (and (= :symbol (rn-tag n)) (or (nil? s) (= s (rn-name n)))))
(defn- kw-node? [n s] (and (= :keyword (rn-tag n)) (= s (rn-name n))))

(defn twin-root
  "Where a namespace's JS TWIN lives: packages/compiler/src/js/twin/<path>. A twin is the
   same namespace (same name, same public functions, same answers) written
   for the page, for a library whose BEAM implementation reaches what a page
   does not have (bl.json's NIF). The BEAM never loads it; a build always
   prefers it."
  []
  (str (Path/dirname (BeamLisp.Loader/source_path "js.build")) "/twin"))

(defn- literate? [path] (or (ends-with? path ".bl.org") (ends-with? path ".bl.md")))

(defn ns-path
  "The source file for namespace `ns` under one of `roots`, by the loader's own
   rule (`Loader/source_relatives`): the dotted spelling first, then Clojure's
   dash→underscore munging — `reader-node` is `reader-node.bl`, `ed.text` is
   `ed/text.bl`. A literate namespace (`.bl.org`, `.bl.md`) resolves too, as
   on the BEAM; `source-text` reads its tangled cells."
  [roots ns]
  (let [rels (filter (fn [r] (or (ends-with? r ".bl") (literate? r))) (BeamLisp.Loader/source_relatives ns))]
    (first (for [r (cons (twin-root) roots) rel rels :let [p (str r "/" rel)] :when (File/regular? p)] p))))

(defn source-text
  "The program text of a namespace file: the file itself, or a literate
   file's tangled `beam-lisp` cells exactly as the BEAM loader reads them."
  [path]
  (if (literate? path) (BeamLisp.Loader/read_source path) (File/read! path)))

(defn- ns-head
 "Project the compiler/AOT namespace header into the JS dependency table."
 [forms]
 (let [header (BeamLisp.AOT/namespace_header (first forms))]
  (when-not (= 1 (count header))
   (throw (ex-info "js.build: a namespace file must start with (ns …)" {:form (first forms)})))
  (let [name (first (Map/keys header)) requests (:require_specs (get header name))]
   {:ns name :requires (mapv (fn [request]
                             [(elem request 0) (or (elem request 1) (elem request 0))]) requests)})))

; ─── top-level forms → definitions ──────────────────────────────────────────

(defn- defn-like? [f] (and (= :list (rn-tag f)) (let [h (first (rn-items f))] (or (sym? h "defn") (sym? h "defn-")))))
(defn- def-like? [f] (and (= :list (rn-tag f)) (sym? (first (rn-items f)) "def")))
(defn defmacro? [f] (and (= :list (rn-tag f)) (sym? (first (rn-items f)) "defmacro")))
(defn- comment-form? [f] (and (= :list (rn-tag f)) (sym? (first (rn-items f)) "comment")))
(defn- declare-form? [f] (and (= :list (rn-tag f)) (sym? (first (rn-items f)) "declare")))

(defn- declaration-source [form]
  ;; JavaScript staging consumes the same inert declaration interpretation as
  ;; publication and contextual catalogs. No metadata or initializer runs here.
  (compiler/declaration-source form (BeamLisp.Compiler/new_env "js-declaration")))

(defn- wrap-pos [form like]
  (let [m (rn/node-pos like)]
    (if (nil? m) form (rn/meta-node form m))))

(defn- last-wins
  "A name defined twice keeps its LAST definition, at that position: the BEAM
   interns both and the later `intern` wins (rt.bl defines `sorted-set?` and
   `sorted-map?` twice). An ES module may export a name only once."
  [defs]
  (let [last-at (reduce (fn [m [i d]] (if (some? (:name d)) (assoc m (:name d) i) m))
                        {} (map-indexed (fn [i d] [i d]) defs))]
    (vec (keep (fn [[i d]] (when (or (nil? (:name d)) (= i (get last-at (:name d)))) d))
               (map-indexed (fn [i d] [i d]) defs)))))

(defn defn-value-form
  "A definition's function value with its original name/span and clauses.
   Docstrings and attribute maps are declaration data, not runtime arguments."
  [form]
  (wrap-pos (:value-form (declaration-source form)) form))

(defn- helper-value-form
  "A private staged defn keeps namespace dispatch for calls across its arities.
   A named fn's local self denotes one clause shape on BEAM; using that self
   for a defn helper would bypass the complete fixed/variadic dispatcher."
  [form]
  (let [value (:value-form (declaration-source form))]
    (wrap-pos (rn/list-node (cons (rn/sym-node "fn") (rest (rest (rn-items value))))) form)))

(defn definition-values
  "Definitions a file contributes, in order: {:name :private? :form :kind}.
   `defn` → `(fn name clauses…)`; `def` → its init form. Macros run in the
   BEAM compiler only (they shaped this ANF already), so they emit nothing."
  [forms]
  (last-wins
    (keep (fn [f]
            (cond
              (or (defn-like? f) (def-like? f))
                (let [declaration (declaration-source f)]
                  {:name (rn-name (:name declaration)) :kind (if (= "def" (:kind declaration)) :val :fn)
                   :private? (= :private (:visibility declaration))
                   :form (if (= "def" (:kind declaration)) (:value-form declaration)
                             (wrap-pos (:value-form declaration) f))})
              (or (defmacro? f) (comment-form? f) (declare-form? f)) nil
              (and (= :list (rn-tag f)) (sym? (first (rn-items f)) "ns")) nil
              :else {:name nil :kind :expr :form f}))
          forms)))

; ─── one namespace ──────────────────────────────────────────────────────────


(defn read-forms+text
  "[[node text]…] for every top-level form of `path`, in order. `text` is the
   exact source the READER CONSUMED for that form: the stream's remaining
   charlist before and after `read-next` share a tail, so the consumed prefix
   is everything up to the `identical?` cell — leading blanks/comments
   included (harmless to `eval_string`), the form's own end exact even when
   several forms share a line, or a syntax-quote shrinks the node's end
   position. No position metadata, no second parser."
  ([path] (read-forms+text path (source-text path)))
  ([path source]
  (loop [st (BeamLisp.Ns.Reader/stream source path) out []]
    (let [r (BeamLisp.Ns.Reader/read-next st)]
      (if (= :ok (first r))
        (let [st2 (nth r 2)
              stop (get st2 :chars)
              consumed (loop [c (:chars st) reversed (list)]
                         (if (or (ec.core.compare/= c (list)) (identical? c stop))
                           (lists/reverse reversed)
                           (recur (ec.core.collections.seq/rest c) (cons (ec.core.collections.seq/first c) reversed))))]
          (recur st2 (conj out [(second r) (unicode/characters_to_binary consumed)])))
        out)))))

(defn read-forms [path] (mapv first (read-forms+text path)))

(defn- node-symbols
  "Every symbol name appearing anywhere inside reader node `n`."
  [n]
  (let [f (rn/node-form n) t (rn/node-tag f)]
    (cond
      (= :symbol t) [(rn/node-name f)]
      (contains? #{:list :vector :map :set} t) (vec (mapcat node-symbols (rn/node-items f)))
      :else [])))

(defn- macro-helper-forms
  "The top-level `defn`/`defn-` forms (of `forms`) that the `defmacro`s
   `mforms` reach, transitively through other defn bodies."
  [forms mforms]
  (let [defns (filter defn-like? forms)
        by-name (into {} (map (fn [f] [(rn-name (second (rn-items f))) f]) defns))]
    (loop [todo (vec mforms) seen #{} out []]
      (if (empty? todo)
        out
        (let [syms (filter (fn [s] (and (contains? by-name s) (not (contains? seen s)))) (distinct (node-symbols (first todo))))]
          (recur (vec (concat (rest todo) (map (fn [s] (get by-name s)) syms)))
                 (into seen syms)
                 (into out (map (fn [s] (get by-name s)) syms))))))))


(defn- eval-staged-form [form env on-module]
  (if-not on-module
    (BeamLisp.Compiler/eval_form form env)
    (do
      (BeamLisp.Env/assert_native_framework_execution!)
      (let [node (BeamLisp.Compiler/compile form env)
            module (ec.data.codec/string-to-atom (str "Elixir.BeamLisp.Eval.M" (System/unique_integer (list :positive))))
            value (lower/eval-anf module node)]
        ;; The allocator identifies this evaluation, even when nested macro
        ;; expansion or a provider adds other code in the same VM.
        (when (ec.core.functions/loaded? module) (on-module module))
        value))))

(defn- stage-macro! [text name path on-module]
  (let [env (BeamLisp.Compiler/new_env name)]
    (if-not on-module
      (BeamLisp.Compiler/eval_string text env path)
      (do
        (BeamLisp.Env/assert_native_framework_execution!)
        (BeamLisp.Env/in_ns name)
        (doseq [form (BeamLisp.Reader/read_string text path)]
          (eval-staged-form form (assoc env :ns (BeamLisp.Env/current_ns)) on-module))
        (when (ec.core.functions/exported? :Elixir.BeamLisp.Link :settle 0)
          (BeamLisp.Link/settle))))))

(defn- stage-forms
  [path source texts options]
  (let [forms (mapv first texts)
        has-head? (and (= :list (rn-tag (first forms))) (sym? (first (rn-items (first forms))) "ns"))
        head (if has-head? (ns-head forms)
                 (if-let [fallback (:fallback-ns options)] {:ns fallback :requires []}
                   (ns-head forms)))
        body (if has-head? (vec (rest forms)) forms)
        ns (:ns head)
        ; STAGING (see `build`): this namespace's definitions live in the
        ; build's private env. Mark it loaded THERE so a name lookup that
        ; misses (a forward ref in a macro helper, a def-bound name) cannot
        ; make the loader run the whole namespace — top-level side effects
        ; included. Per-env: the live VM's loaded set is untouched.
        _ (BeamLisp.Env/mark_loaded ns)
        _ (when has-head? (namespace-stage/stage! (first forms) (second (first texts)) path))
        _ (when-let [after (:after-ns options)] (after ns))
        defs (definition-values (if-let [expand (:expand-top options)] (expand body ns path) body))
        cache-eligible? (every? (fn [d] (and (:name d) (not (BeamLisp.Env/bound? ns (:name d))))) defs)
        ; a placeholder only where THIS namespace lacks the name: interning nil
        ; over a LIVE definition (compiling `core` itself, or any ns this VM
        ; already runs) would break the very compiler doing the compiling.
        ; `bound?` would also count Core's fallback, so a namespace's own
        ; `(defn- key …)` got no placeholder and every call linked to core/key.
        _ (doseq [d defs]
            (when (and (some? (:name d)) (not (BeamLisp.Env/local_var? ns (:name d))))
              (BeamLisp.Env/intern ns (:name d) nil)))
        ; the namespace's OWN macros define its compile-time language: each

        ; `defmacro` is defined on the BEAM (its source span, in ITS ns) before
        ; the forms that use it compile. Not "evaluate the ns": a defmacro runs
        ; nothing but its own definition.
        ; A macro body that CALLS a defn of its ns needs that fn on the BEAM at
        ; expansion time: exactly the defn(s) the macros reach (transitively,
        ; by symbol), evaluated first, in source order. A defn only DEFINES;
        ; no other top-level form (def, side-effect expr) is ever run.
        mforms (filter defmacro? body)
        needed (macro-helper-forms body mforms)
        ; Helpers are private build-time values, not namespace publications.
        ; Mask inherited links before compiling forward helper references, but
        ; keep existing Core values usable by the compiler during staging.
        _ (doseq [f needed]
            (let [name (rn-name (second (rn-items f)))
                  value (when (BeamLisp.Env/bound? ns name) (BeamLisp.Env/fetch_exact! ns name))]
              (BeamLisp.Env/intern ns name value)))
        on-module (:on-staged-eval options)
        _ (doseq [[f text] (if has-head? (rest texts) texts)
                  :when (or (defmacro? f) (some (fn [n] (identical? n f)) needed))]
            (try
              (if (defmacro? f)
                (stage-macro! text ns path on-module)
                (BeamLisp.Env/intern ns (rn-name (second (rn-items f)))
                  (eval-staged-form (helper-value-form f)
                    (assoc (BeamLisp.Compiler/new_env ns) :file path :target :beam) on-module)))
                 (catch ex
                   (throw (ex-info (str path ": staging " (rn-name (second (rn-items f))) ": " (ex-message ex))
                                   {:path path :ns ns :form f})))))

        _ (when-let [after (:after-staging options)] (after {:ns ns :defs defs}))
        env (assoc (BeamLisp.Ns.Compiler/new_env ns) :target :js)]
    {:ns ns :path path :requires (:requires head) :js-interop? (:js-interop env)
     :texts texts :source source
     :source-sha256 (Base/encode16 (crypto/hash :sha256 source) (list (tuple :case :lower)))
     :env env :defs defs :cache-eligible? cache-eligible?}))

(defn prepare-ns
  "One namespace staging path for JavaScript lowering. Defines only macros and
   their statically referenced helpers, never application initializers. Caller
   owns Env isolation. :after-ns installs target links inside that isolation;
   :after-staging masks compile-time helper links before runtime lowering;
   :on-staged-eval records retained modules owned by successful macro and
   helper evaluations for the caller's staging lifetime;
   :fallback-ns supports headerless actor fragments during migration."
  ([path] (prepare-ns path {}))
  ([path options]
   (admission/check!)
   (let [source (source-text path)]
     (stage-forms path source (read-forms+text path source) options))))

(defn compile-prepared
  "Compile through one checked ANF path. Certified lexical source may reuse
   immutable ANF; custom checks and unsupported source retain compilation."
  ([prepared] (compile-prepared prepared {}))
  ([prepared options]
  (let [env (:env prepared) path (:path prepared)
        check (or (:check-node options)
                  (if (:js-interop env) runtime/extensions/check! identity))
        key (cache/key-for prepared options)
        cached (cache/fetch key)]
   (cache/note! (if cached :hits (if key :misses :declined)))
   (if cached
    (assoc (update cached :defs (fn [defs] (mapv (fn [d] (update d :node check)) defs)))
           :cache-status :hit :cache-key key)
    (let [compile-defs
          (fn []
            (mapv (fn [d]
                    (admission/check!)
                    (assoc d :node
                      (try (check (BeamLisp.Ns.Compiler/compile (:form d) env))
                           (catch ex
                             (throw (ex-info (str path ": " (or (:name d) "top-level form") ": " (ex-message ex))
                                             {:path path :name (:name d)}))))))
                  (:defs prepared)))
          ; The standard pass owns this ES module's generated names and
          ; declaration reads. A custom checker participates in the caller's
          ; live compilation between definitions.
          defs (if (:check-node options) (compile-defs)
                   (BeamLisp.Compiler/with_fresh_names
                     (fn [] (BeamLisp.Loader/with_declaration_snapshot compile-defs))))
          compiled (assoc (dissoc prepared :texts :env :source :cache-eligible?) :defs defs)]
      (assoc (cache/store! (when (= key (cache/key-for prepared options)) key) compiled) :cache-status (if key :miss :declined) :cache-key key))))))

(defn compile-ns
  "Compile staged namespace definitions to the common checked ANF."
  [path]
  (compile-prepared (prepare-ns path)))

; ─── linking ────────────────────────────────────────────────────────────────

(defn native-module-metadata
  "Link facts from the same checked compilation that emits the module. No
   application evaluation, source signature parser, or package export table."
  [compiled]
  {"abi" "bl"
   "native" (boolean (:js-interop? compiled))
   "exports" (into {} (keep (fn [d]
                             (when (and (:name d) (not (:private? d)))
                               (when-let [shape (ir/function-shape (:node d))]
                                 [(:name d) {"export" (str "d_" (e/mangle (:name d)))
                                             "arities" (vec (sort (:arities shape)))
                                             "variadic-min" (:variadic-min shape)}])))
                           (:defs compiled)))})

(def ^:private rt-mod :Elixir.BeamLisp.Ns.Rt)

(def ^:private rt-specific
  "Runtime functions the compiler calls DIRECTLY in an argument order of their
   own (packages/compiler/src/rt.ec documents each). They are linked to their compiled rt
   export/leaf, never to the BL core name that happens to share the word."
  #{"drop" "drop_clj" "apply_variadic" "apply_to" "map_multi"})


(defn rest-fns
  "#{[mod-name fname arity]}: every VARIADIC function the core link table
   names, at its rest-list arity (min + 1) — called with the rest packed as
   one trailing list, like a `__bl_v` clause."
  [core]
  (set (keep (fn [nm]
               (let [l (try (BeamLisp.Env/link "core" nm) (catch e :error))]
                 (when (and (ec.core.types/tuple? l) (= :ok (ec.core.collections.tuple/element-at-1 1 l)))
                   (let [info (ec.core.collections.tuple/element-at-1 2 l) var (ec.core.collections.tuple/element-at-1 3 info)
                         vf (when (ec.core.types/tuple? var) (e/atom-text (ec.core.collections.tuple/element-at-1 2 var)))]
                     ; an `rt:` entry (rt-specific) already takes the rest LIST
                     ; as its own last parameter: never spread it
                     (when (and (some? vf) (not (and (= rt-mod (ec.core.collections.tuple/element-at-1 1 info)) (contains? rt-specific vf))))
                       [(e/atom-text (ec.core.collections.tuple/element-at-1 1 info)) vf (inc (ec.core.collections.tuple/element-at-1 1 var))])))))
             (concat core ["+" "-" "*" "/" "<" ">" "<=" ">=" "==" "="]))))

(defn remote-link
  "THE link decision for a remote call `m:f/arity` that is not a built
   namespace, a stub or a host fn: [:leaf key] (L.LEAVES[key]) or nil
   (unresolved). There is ONE rule and ONE target: a leaf implements the
   BEAM primitive at its own arity, with the BEAM's calling convention
   (a rest arg is ONE trailing list). The static linker (link-ctx) and the
   eval-time linker (leaves.mjs `X`) both read THIS, so the two cannot drift
   (PLAN-163 structural fix 1)."
  [m f arity leaves]
  (let [lk (str (e/atom-text m) "/" (e/atom-text f) "/" arity)]
    (if (contains? leaves lk) [:leaf lk] nil)))

(defn core-links-module
  "ES-module text that seeds a JS page's registry with BEAM's core LINK table
   (`{:link \"core\" name}` rows, read from this VM's live table), so the
   compiler running in JS emits the same linked calls the BEAM compiler does
   (`(+ 1 2)` -> :arith), and `REST_FNS`: the variadic link fns at their
   rest-list arity - the ONE rest convention the eval-time linker uses too.
   `leaves` is accepted for the facade call shape but no core-key port is
   emitted any more: a remote that is not a compiled namespace or leaf is a
   link error. Schema (documented for abi.mjs/leaves.mjs/boot.mjs):
     LINKS    [[bl-name, {:mod, :fixed, :var}]]  (registry seed rows)
     REST_FNS [[mod, fun, arity]]               (rest-list call convention)
   Generated per build: one source, BEAM's."
  [core leaves]
  (let [rows (keep (fn [nm]
                     (let [l (try (BeamLisp.Env/link "core" nm) (catch e :error))]
                       (when (and (ec.core.types/tuple? l) (= :ok (ec.core.collections.tuple/element-at-1 1 l)))
                         [nm (ec.core.collections.tuple/element-at-1 2 l)])))
                   (sort (concat core ["+" "-" "*" "/" "<" ">" "<=" ">=" "==" "="])))
        triple (fn [info]
                 (let [mod (ec.core.collections.tuple/element-at-1 1 info) fixed (ec.core.collections.tuple/element-at-1 2 info) var (ec.core.collections.tuple/element-at-1 3 info)]
                   (str "R.tup([R.kw(" (e/js-str (e/atom-text mod)) "), R.hashMap("
                        (join ", " (map (fn [[a f]] (str a ", R.kw(" (e/js-str (e/atom-text f)) ")")) (sort-by first fixed)))
                        "), "
                        (if (nil? var) "null"
                          (str "R.tup([" (ec.core.collections.tuple/element-at-1 1 var) ", R.kw(" (e/js-str (e/atom-text (ec.core.collections.tuple/element-at-1 2 var))) ")])"))
                        "])")))]
    (str "// GENERATED by packages/compiler/src/js/build.ec (core-links-module) - do not edit.\n"
         "import * as R from \"./rt.mjs\";\n"
         "export const LINKS = [\n"
         (join ",\n" (map (fn [[nm info]] (str "  [" (e/js-str nm) ", " (triple info) "]")) rows))
         "\n];\n"
         "export const RETURN_CONSTRUCTOR_SHAPES = "
         (e/lit-js (BeamLisp.Server/return_constructor_shapes)
          {:runtime "R" :keyword (fn [k] (str "R.kw(" (e/js-str (e/atom-text k)) ")"))}) ";\n"
         "export const REST_FNS = [\n"
         (join ",\n" (map (fn [[m f a]] (str "  [" (e/js-str m) ", " (e/js-str f) ", " a "]")) (sort-by str (rest-fns core))))
         "\n];\n")))

(defn- seed-ref
  "A seeded core/cpp registry value, read at its use through Env's `fetch!`
   (the `E_` import) — Env's fetch cache, dropped on EVERY registry write
   (EPOCH), so a rebind is seen; there is no per-module name cache to go stale.

   A VALUE reference (`arity` nil) is the raw registry value - the `{:$blfn ...}`
   tuple itself - so `identical?`/`=` hold across namespaces, exactly as on the
   BEAM. A CALL reference (numeric arity) adapts it to one dispatcher per
   RAW value (`A.blfnFn` caches by the value, in the ABI), shared by every
   module; a rebind yields a new raw value (new dispatcher), and an
   already-captured one is never mutated."
  [ns nm arity & [exact?]]
  (let [fetch (str "E_[" (e/js-str (if exact? "fetch_exact!" "fetch!")) "](" (e/js-str ns) ", " (e/js-str nm) ")")]
    (if (nil? arity) fetch (str "A.blfnFn(" fetch ")"))))

(def ^:private raw-ctors
  "rt.bl's raw constructors, as the JS expression of the same value. Each is a
   FUNCTION value (a call site emits `f(args)`; a value use passes it)."
  {"raw-cons" "R.consRaw" "tuple2" "R.tuple2" "tuple3" "R.tuple3"
   "empty-list" "R.emptyList" "k-empty-list" "R.emptyList"})

(defn- exact-refer-ns [ns nm table]
  (loop [ns ns seen #{}]
    (if (or (contains? seen ns) (contains? (get table ns #{}) nm)) ns
      (if-let [source (BeamLisp.Env/refer_source ns nm)]
        (recur source (conj seen ns)) ns))))

(defn link-ctx
  "The emitter context for namespace `cns`: resolvers for globals and remotes.
   `table` maps ns -> set of def names; `host` the set of declared host fns;
   `missing` collects unresolved names. Values and calls both target compiled
   namespaces (core/cpp/rt/any required ns) or a leaf; the ONE callable ABI is
   `R.call*/callList` with compiled rt's `call-invoke` as the fallback."
  [cns table host missing leaves stubs used]
  (let [aliases (into {} (map (fn [[t a]] [a t]) (:requires cns)))
        own (get table (:ns cns))
        resolve (fn [ns nm arity & [exact?]]
                  (let [ns* (if exact? (exact-refer-ns ns nm table) (get aliases ns ns))]
                    (cond
                      ; rt's raw constructors (rt.bl rt.raw: `raw-cons`, `tuple2`,
                      ; `tuple3`) are spelled with BIF dances because rt.bl may not
                      ; write a literal; on JS each IS one constructor (PLAN-163 U3)
                      (and (= ns* "rt") (contains? raw-ctors nm)) (get raw-ctors nm)
                      (and (= ns* (:ns cns)) (contains? own nm)) (str "d_" (e/mangle nm))
                      (contains? (get table ns* #{}) nm) (do (swap! used conj ns*) (str "N_" (e/mangle ns*) ".d_" (e/mangle nm)))
                      ; core's own defn (`inc`, `update`) or rt's (`first`): the
                      ; compiled namespaces, never a JS core port
                      (and (not exact?) (contains? (get table "core" #{}) nm)) (do (swap! used conj "core") (str "N_core.d_" (e/mangle nm)))
                      ; a core/cpp name that is a SEED row (rt.bl
                      ; seed-rows/seed-closures: `str`, `map`, `+` ...) or a seed
                      ; closure, not a defn: read from the registry compiled rt
                      ; filled (rt/seed-core runs when the build loads), exactly
                      ; as Env.fetch! reads it on the BEAM
                      (and (contains? #{"core" "cpp"} ns*)
                           (if exact? (not= :error (BeamLisp.Env/fetch_exact ns* nm)) (BeamLisp.Env/bound? ns* nm))) (seed-ref ns* nm arity exact?)
                      ; A built namespace also sees core's seeded rows through
                      ; Env.fetch!'s fallback, including names qualified by a
                      ; macro template. An unbound name is never a seed.
                      (and (not exact?) (contains? table ns*)
                           (BeamLisp.Env/bound? "core" nm)) (seed-ref "core" nm arity)
                      ; a namespace the build deliberately leaves out (:stub):
                      ; reaching it at run time is a named error, not a build error
                      (contains? stubs ns*) (str "STUB(" (e/js-str (str ns* "/" nm)) ")")
                      :else (do (swap! missing conj [(:ns cns) ns nm]) (str "MISSING(" (e/js-str (str ns "/" nm)) ")")))))
        ; a namespace the VM already runs is linked by MODULE: the compiler
        ; emits `Ns.Foo.Bar/f` for its defs instead of a global. Map each
        ; built namespace's module back to its own JS defs.
        by-mod (into {} (mapcat (fn [ns] [[(BeamLisp.Link/module_for ns) ns]
                                            [(BeamLisp.Emit/base_module_for ns) ns]]) (keys table)))
        stub-mods (into {} (mapcat (fn [ns] [[(BeamLisp.Link/module_for ns) ns]
                                               [(BeamLisp.Emit/base_module_for ns) ns]]) stubs))
        base-name (fn [f] (let [n (e/atom-text f)] (if (ends-with? n "__bl_v") (subs n 0 (- (count n) 6)) n)))
        remote (fn [m f arity]
                 (cond
                   (and (= "rt" (get by-mod m)) (contains? raw-ctors (base-name f)))
                     (get raw-ctors (base-name f))
                   (and (contains? by-mod m) (contains? (get table (get by-mod m)) (base-name f)))
                     (let [ns* (get by-mod m) n (e/mangle (base-name f))
                           target (if (= ns* (:ns cns)) (str "d_" n) (do (swap! used conj ns*) (str "N_" (e/mangle ns*) ".d_" n)))]
                       ; `f__bl_v` is the variadic CLAUSE, called with its rest
                       ; args as ONE list (the BEAM ABI): the dispatcher's `.v`,
                       ; not the dispatcher (which would wrap that list again)
                       (if (ends-with? (e/atom-text f) "__bl_v") (str target ".v") target))
                   (contains? stub-mods m) (str "STUB(" (e/js-str (str (get stub-mods m) "/" (e/atom-text f))) ")")
                   (= m :js) (let [nm (e/atom-text f)]
                               (if (contains? host nm) (str "H[" (e/js-str nm) "]")
                                 (do (swap! missing conj [(:ns cns) "js" nm]) (str "MISSING(" (e/js-str (str "js/" nm)) ")"))))
                   :else (let [lk (str (e/atom-text m) "/" (e/atom-text f) "/" arity)
                               [kind key] (remote-link m f arity leaves)]
                           (cond
                             (= kind :leaf) (str "L.LEAVES[" (e/js-str key) "]")
                             ; collected like an unresolved global, so ONE build
                             ; lists every missing leaf instead of stopping at the first
                             :else (do (swap! missing conj [(:ns cns) "leaf" lk])
                                       (str "MISSING(" (e/js-str lk) ")"))))))
        rt-ref (fn [n] (if (= "rt" (:ns cns)) (str "d_" (e/mangle n))
                         (do (swap! used conj "rt") (str "N_rt.d_" (e/mangle n)))))]
    ; ONE callable ABI, always: a call through a non-JS-function value goes to
    ; compiled rt's own `call-invoke` (the BEAM's calling convention); `apply`
    ; spreads through rt's `seq-to-args`.
    {:ns (:ns cns) :resolve resolve :resolve-exact (fn [ns nm arity] (resolve ns nm arity true)) :remote remote :dest nil
     :invoke (rt-ref "call-invoke") :seq-to-args (rt-ref "seq-to-args") :receive "C.receive(rt)"}))

(defn ns-file
  "The file a compiled namespace is written to, relative to the out dir.
   Every namespace lives under ns/, so `rt` the NAMESPACE never overwrites
   rt.mjs the runtime (which keeps its name one level up)."
  [ns]
  (str "ns/" ns ".mjs"))

(defn- ns-file-from
  "The import specifier for namespace `ns` from a sibling compiled module."
  [ns]
  (str "./" ns ".mjs"))

(defn- sfn-arity
  "If `val-js` is a direct `C.sfn(\"name\", arity, ...)` expression, return its integer arity."
  [val-js]
  (when (and (string? val-js) (starts-with? val-js "C.sfn(\""))
    (let [parts (split val-js ", function(")]
      (when (>= (count parts) 2)
        (let [head (first parts)
              segs (split head ", ")
              last-seg (last segs)]
          (try (ec.data.codec/parse-integer last-seg) (catch _ nil)))))))

(defn- emit-module
  [cns table host missing leaves stubs order report direct-by-ns]
  (e/reset-state!)
  (let [used (atom (set (filter (fn [ns] (contains? table ns))
                                (map first (:requires cns)))))
        entry? (= (:ns cns) (last order))
        later (set (drop-while (fn [t] (not= t (:ns cns))) order))
        ; Seed direct-fns ONLY from strictly earlier modules (strictly acyclic DAG!)
        initial-direct (reduce (fn [acc [ns fns]]
                                 (if (contains? later ns)
                                   acc
                                   (let [prefix (str "N_" (e/mangle ns) ".d_")]
                                     (reduce (fn [m [nm ar]] (assoc m (str prefix (e/mangle nm)) ar)) acc fns))))
                               {} direct-by-ns)
        local-direct (atom initial-direct)
        exported-direct (atom {})
        ctx (assoc (link-ctx cns table host missing leaves stubs used)
                   :sync-proofs (:proofs report)
                   :direct-fns local-direct)
        def-chunks (mapv (fn [d]
                           (let [r (e/emit (:node d) (assoc ctx :fn-label (:name d)))
                                 lines (cond
                                         (= :fn (:kind d))
                                           (let [jname (str "d_" (e/mangle (:name d)))
                                                 ar (when (empty? (:lines r)) (sfn-arity (:val r)))]
                                             (when (some? ar)
                                               (swap! local-direct assoc jname ar)
                                               (swap! exported-direct assoc (:name d) ar))
                                             (concat (:lines r) (list (str "export const " jname " = " (:val r) ";"))))
                                         (= :val (:kind d))
                                           (concat (:lines r) (list (str "export const d_" (e/mangle (:name d)) " = " (:val r) ";")))
                                         :else (concat (:lines r) (if (nil? (:val r)) (list) (list (str (:val r) ";")))))]
                             {:name (:name d)
                              :jname (when (:name d) (str "d_" (e/mangle (:name d))))
                              :kind (:kind d)
                              :private? (:private? d)
                              :text (join "\n" lines)
                              :lines lines}))
                         (:defs cns))
        body (mapcat :lines def-chunks)
        ; Function values retain the common actor ABI. Their const bindings
        ; initialize in module order, so the dependency graph must be acyclic.
        kws (e/kw-decls)
        ; exactly the built namespaces this one REFERENCES — by :require or by
        ; MODULE name (`BeamLisp.Ns.Rt/x`: core calls rt without requiring
        ; it), recorded while linking the body above. Importing only those
        ; keeps the module graph the namespace graph: no artificial cycle.
        ; a namespace that comes LATER in load order (it depends on this one:
        ; rt is loaded before core, yet rt calls core/tuple) is reached
        ; through the late-bound module table, not a static import — an ES
        ; import cycle would let the later module's top-level code run
        ; against this one's uninitialized bindings (rt ⇄ core)
        imports (map (fn [t]
                       (if (contains? later t)
                         (str "const N_" (e/mangle t) " = L.lateModule(" (e/js-str t) ");")
                         (str "import * as N_" (e/mangle t) " from \"" (ns-file-from t) "\";")))
                     (sort @used))]
    (Process/put :bl_js_link_dependencies
      (assoc (or (Process/get :bl_js_link_dependencies) {}) (:ns cns) (vec (sort @used))))
    {:text (str "// GENERATED by packages/compiler/src/js/build.ec from " (:path cns) " — do not edit.\n"
         "import * as R from \"../rt.mjs\";\n"
         "import * as C from \"../actor/module.mjs\";\n"
         "import * as A from \"../abi.mjs\";\n"
         "import * as J from \"../interop.mjs\";\n"
         "import { H } from \"../host.mjs\";\n"
         "import * as L from \"../leaves.mjs\";\n"
         (join "\n" imports) "\n"
         "const MISSING = (n) => { throw new R.BLError(\"unresolved \" + n); };\n"
         "import { ENV as E_ } from \"../env.mjs\";\n"
         ; `core`'s top level calls seeded names (`str`, `map` …): rt/seed-core
         ; must have filled the registry first, as the BEAM boot does before
         ; the prelude loads. ns/seeded.mjs is that step.
         (if (= "core" (:ns cns)) "import \"./seeded.mjs\";\n" "")
         (if entry? "import \"./base.mjs\";\n" "")
         "const STUB = (n) => (...a) => { throw new R.BLError(n + \" is not part of this JS build (a :stub namespace)\"); };\n"
         (join "\n" kws) "\n\n"
         (join "\n" body) "\n"
         ; register this module by namespace AND by BEAM module name, so a
         ; late-bound reference (above) and `erlang/apply` of a module atom
         ; (`fun M:F/A`, rt's seed) both find its exports
         "import * as SELF_ from \"./" (str (:ns cns) ".mjs") "\";\n"
         "J.registerPublic(" (e/js-str (:ns cns)) ", {"
         (join ", " (map (fn [d] (str "[" (e/js-str (:name d)) "]: () => SELF_[" (e/js-str (str "d_" (e/mangle (:name d)))) "]"))
                          (filter (fn [d] (and (:name d) (not (:private? d)))) (:defs cns)))) "});\n"
         "L.registerNamespace(" (e/js-str (:ns cns)) ", " (e/js-str (name (BeamLisp.Link/module_for (:ns cns)))) ", SELF_);\n")
     :direct @exported-direct
     :chunks def-chunks}))

(defn emit-ns
  "One compiled namespace → ES module text. `order` is the build's load order
   (dependencies first)."
  [cns table host missing leaves stubs order]
  (admission/check!)
  (:text (emit-module cns table host missing leaves stubs order
                      (evidence/analyze (:ns cns) (:defs cns)) {})))

; ─── the build ──────────────────────────────────────────────────────────────


(defn- load-order
  "Namespaces reachable from `entry` (within `roots`), dependencies first."
  [roots entries stubs]
  (loop [todo (vec entries) seen #{} order [] compiled {} pending {}]
    (if (empty? todo)
      {:order order :compiled compiled}
      (let [ns (first todo)]
        (if (contains? seen ns)
          (recur (rest todo) seen order compiled pending)
          (let [path (if (contains? stubs ns) nil (ns-path roots ns))]
            (if (nil? path)
              (recur (rest todo) (conj seen ns) order compiled pending)   ; not ours: core or BEAM-only
              (let [{:keys [source texts head] :as parsed}
                      (or (get pending path)
                          (let [source (source-text path) texts (read-forms+text path source)]
                            {:source source :texts texts :head (ns-head (mapv first texts))}))
                    deps (vec (filter (fn [d] (and (not (contains? seen d)) (not (contains? stubs d)) (some? (ns-path roots d))))
                                      ; core's seed boundary imports rt even
                                      ; though its source has no :require. This
                                      ; edge must participate in load order too:
                                      ; otherwise rt imports core statically and
                                      ; seeded.mjs reads rt's uninitialized const.
                                      (concat (when (= ns "core") ["rt"])
                                              (map first (:requires head)))))]
                (if (empty? deps)
                  (do
                    (admission/check!)
                    (when-not (= source (source-text path))
                      (throw (ex-info "js.build: Source changed after dependency discovery" {:path path})))
                    (let [c (compile-prepared (stage-forms path source texts {}))]
                      (recur (rest todo) (conj seen ns) (conj order ns)
                             (assoc compiled ns c) (dissoc pending path))))
                  (recur (concat deps todo) seen order compiled (assoc pending path parsed)))))))))))

(def ^:private toolchain
  "The compiler's own namespaces. A library that calls into them by module
   (clojure.core-ext's `macroexpand-1` → `BeamLisp.Ns.Compiler`) does not pull
   the whole compiler into a page; a build that WANTS it names it (`--with`,
   as js.eval does), and otherwise the call is a named unresolved leaf."
  #{"compiler" "lower" "anf" "reader" "reader-node" "diag" "system.ir" "optimize"})

(defn- module-ns
  "The namespace a BEAM module atom's text names (`Elixir.BeamLisp.Ns.Clojure.String`
   → `clojure.string`), or nil when it is not a namespace. `module_for` is
   lossy in reverse (it only capitalises segments), so the candidate is the
   lower-cased segment path, CHECKED by mapping it forward again."
  [mod]
  (when (starts-with? mod "Elixir.BeamLisp.Ns.")
    (let [ns (lower-case (subs mod (count "Elixir.BeamLisp.Ns.")))]
      (when (= mod (ec.data.codec/atom-to-string (BeamLisp.Link/module_for ns))) ns))))

(defn- scan-matches [re text]
  (let [all (Regex/scan re text)]
    (mapv (fn [m] (vec (rest m))) all)))

(def ^:private re-local-ref (Regex/compile! "\\b(d_[A-Za-z0-9_$]+)\\b"))
(def ^:private re-mod-ref (Regex/compile! "\\bN_([A-Za-z0-9_$]+)\\.(d_[A-Za-z0-9_$]+)\\b"))
(def ^:private re-fetch-ref (Regex/compile! "E_\\[\"fetch[^\"]*\"\\]\\(\"([^\"]+)\", \"([^\"]+)\"\\)"))

(defn- rt-row-targets
  "Extract {:core {name #{rt-fun-names}} :cpp {name #{rt-fun-names}}} from rt's compiled seed-rows/seed-cpp-rows."
  [rt-unit]
  (let [extract-rows
        (fn [def-name]
          (let [d (first (filter (fn [x] (= def-name (:name x))) (:defs rt-unit)))
                walk (fn walk [node]
                       (cond
                         (map? node)
                           (if (and (= :lit (:op node)) (list? (:val node)) (seq (:val node)) (list? (first (:val node))))
                             (:val node)
                             (some walk (vals node)))
                         (or (vector? node) (list? node))
                           (some walk node)
                         :else nil))]
            (or (when d (walk (:node d))) (list))))
        index-rows
        (fn [rows]
          (reduce (fn [acc row]
                    (let [nm (nth row 0)
                          mod (nth row 1)
                          fixed (nth row 2)
                          variadic (nth row 3)]
                      (if (= mod :rt)
                        (let [funs (set (concat (map e/atom-text (vals fixed))
                                                (when (and (list? variadic) (>= (count variadic) 2))
                                                  [(e/atom-text (nth variadic 1))])))]
                          (update acc nm (fn [old] (into (or old #{}) funs))))
                        acc)))
                  {} rows))]
    {:core (index-rows (extract-rows "seed-rows"))
     :cpp (index-rows (extract-rows "seed-cpp-rows"))}))

(defn- tree-shake-plan
  "Compute {:keep {ns #{def-names}} :core-keep #{names} :cpp-keep #{names}} by
   BFS from entry public exports, runtime ABI hooks, and dynamic ENV fetches."
  [order compiled emitted entry]
  (let [mangle->ns (into {} (map (fn [ns] [(e/mangle ns) ns]) order))
        jname->name (into {} (map (fn [ns]
                                    [ns (into {} (keep (fn [c] (when (:jname c) [(:jname c) (:name c)]))
                                                       (:chunks (get emitted ns))))])
                                  order))
        chunk-map (into {} (map (fn [ns]
                                  [ns (into {} (keep (fn [c] (when (:name c) [(:name c) (:text c)]))
                                                     (:chunks (get emitted ns))))])
                                order))
        rt-targets (if-let [rt-u (get compiled "rt")] (rt-row-targets rt-u) {:core {} :cpp {}})
        rt-fun->name (fn [fname]
                       (let [jm (get jname->name "rt" {})
                             direct (str "d_" (e/mangle fname))
                             hyphen (str "d_" (e/mangle (String/replace fname "_" "-")))]
                         (or (get jm direct) (get jm hyphen))))
        entry-roots (keep (fn [c] (when (and (:name c) (not (:private? c))) [entry (:name c)]))
                          (:chunks (get emitted entry)))
        abi-roots (concat
                    (filter (fn [[ns nm]] (contains? (get chunk-map ns {}) nm))
                            [["rt" "call-invoke"] ["rt" "k-to-list"] ["rt" "get"]
                             ["rt" "seed-core-only"]])
                    (mapcat (fn [ns]
                              (keep (fn [c]
                                      (when (and (= :val (:kind c)) (:name c) (starts-with? (:name c) "_"))
                                        [ns (:name c)]))
                                    (:chunks (get emitted ns))))
                            order))
        init-texts (mapcat (fn [ns]
                             (map (fn [c] [ns (:text c)])
                                  (filter (fn [c] (nil? (:name c))) (:chunks (get emitted ns)))))
                           order)
        refs-of (fn [ns text]
                  (let [local-jm (get jname->name ns {})
                        locals (keep (fn [[jn]] (when-let [nm (get local-jm jn)] [ns nm]))
                                     (scan-matches re-local-ref text))
                        mods (keep (fn [[mns jn]]
                                     (when-let [tns (get mangle->ns mns)]
                                       (when-let [nm (get (get jname->name tns {}) jn)]
                                         [tns nm])))
                                   (scan-matches re-mod-ref text))
                        fetches (scan-matches re-fetch-ref text)]
                    {:defs (concat locals mods) :fetches fetches}))
        init-scanned (reduce (fn [[q ck pk] [ns txt]]
                               (let [{:keys [defs fetches]} (refs-of ns txt)]
                                 [(into q defs)
                                  (into ck (keep (fn [[fns fnm]] (when (= fns "core") fnm)) fetches))
                                  (into pk (keep (fn [[fns fnm]] (when (= fns "cpp") fnm)) fetches))]))
                             [(vec (concat entry-roots abi-roots)) #{} #{}]
                             init-texts)]
    (loop [queue (nth init-scanned 0)
           seen #{}
           core-keep (nth init-scanned 1)
           cpp-keep (nth init-scanned 2)
           expanded-core #{}
           expanded-cpp #{}]
      (let [new-core (remove expanded-core core-keep)
            new-cpp (remove expanded-cpp cpp-keep)]
        (cond
          (seq new-core)
            (let [extra (mapcat (fn [nm]
                                  (concat
                                    (when (contains? (get chunk-map "core" {}) nm) [["core" nm]])
                                    (keep (fn [fnm] (when-let [rnm (rt-fun->name fnm)] ["rt" rnm]))
                                          (get-in rt-targets [:core nm]))))
                                new-core)]
              (recur (into queue extra) seen core-keep cpp-keep (into expanded-core new-core) expanded-cpp))
          (seq new-cpp)
            (let [extra (mapcat (fn [nm]
                                  (keep (fn [fnm] (when-let [rnm (rt-fun->name fnm)] ["rt" rnm]))
                                        (get-in rt-targets [:cpp nm])))
                                new-cpp)]
              (recur (into queue extra) seen core-keep cpp-keep expanded-core (into expanded-cpp new-cpp)))
          (empty? queue)
            {:keep (reduce (fn [acc [ns nm]] (update acc ns (fn [s] (conj (or s #{}) nm)))) {} seen)
             :core-keep core-keep
             :cpp-keep cpp-keep}
          :else
            (let [[ns nm] (first queue)
                  rest-q (subvec queue 1)]
              (if (contains? seen [ns nm])
                (recur rest-q seen core-keep cpp-keep expanded-core expanded-cpp)
                (let [txt (get-in chunk-map [ns nm] "")
                      {:keys [defs fetches]} (refs-of ns txt)
                      next-ck (into core-keep (keep (fn [[fns fnm]] (when (= fns "core") fnm)) fetches))
                      next-pk (into cpp-keep (keep (fn [[fns fnm]] (when (= fns "cpp") fnm)) fetches))]
                  (recur (into rest-q (remove seen defs))
                         (conj seen [ns nm])
                         next-ck next-pk expanded-core expanded-cpp)))))))))

(defn build
  "Build `entry` and every namespace it requires under `roots` into `out`.
   opts: {:roots [dirs] :entry ns :out dir :core #{names} :leaves #{keys}
          :host #{names} :stub [ns] :with [ns]}.
   `core` is the BEAM seed link-name set (rt.bl seed-rows; the facade reads it
   from the live registry/link table), used only for the rest-list call
   convention. There is no hand-written core to link to: core and rt are
   compiled namespaces under `:with`.
   Returns {:modules [ns…] :bytes n :sources [path…]}; throws listing EVERY
   unresolved name."
  [opts]
  (let [{:keys [roots entry out core host]} opts
        _ (cache/reset-stats!)
        _ (Process/put :bl_js_link_dependencies {})
        leaves (or (:leaves opts) #{})
        stubs (set (or (:stub opts) []))
        ; `:with` adds namespaces reached only by MODULE name (no :require):
        ; the compiler calls `BeamLisp.Ns.Reader/read_string` directly.
        ; They load BEFORE the entry: they are what the entry reaches by
        ; module name (rt, core, the clojure prelude), i.e. its dependencies.

        ; The emitter executes system.ir while also compiling it as target
        ; source. Load the pipeline dependency before staging can mark that
        ; namespace loaded with target-only placeholders in its private fork.
        _ (BeamLisp.Loader/ensure_loaded "system.ir")
        ; Native diagnostics execute while system.js itself may be in the
        ; target graph. Its declaration data must exist before staging marks
        ; that namespace loaded with target-only forward placeholders.
        _ (BeamLisp.Loader/ensure_loaded "system.js")
        _ (BeamLisp.Loader/ensure_loaded "js.evidence")
        _ (BeamLisp.Loader/ensure_loaded "system.suspension")
        ; Shared patterns are also executed by this emitter while their source
        ; is staged for the browser compiler. Preserve the live implementation
        ; before target-only forward placeholders can shadow lazy loading.
        _ (BeamLisp.Loader/ensure_loaded "js.pattern")
        _ (e/set-rest-fns! (rest-fns (vec core)))
        ; Link, and follow module-name references: a call
        ; `BeamLisp.Ns.Clojure.String/upper-case` names a NAMESPACE (one whose
        ; source is under `roots`), which is compiled in like a :require —
        ; the BEAM would load it on that call. Repeat until nothing new.
        ; Each discovery attempt stages in a fresh fork: macros, helpers and
        ; loaded marks cannot affect the live VM or a later build.
        attempt (fn [entries]
                  (BeamLisp.Env/isolated
                    (fn []
                      (let [{:keys [order compiled]} (load-order roots entries stubs)
                            table (into {} (map (fn [ns] [ns (set (keep :name (:defs (get compiled ns))))]) order))
                            missing (atom [])
                            emitted (first
                                      (reduce (fn [[acc proofs-acc direct-acc] ns]
                                                (admission/check!)
                                                (let [unit (get compiled ns)
                                                      report (evidence/analyze ns (:defs unit) proofs-acc)
                                                      out-m (emit-module unit table host missing leaves stubs order report direct-acc)]
                                                  [(assoc acc ns {:text (:text out-m) :chunks (:chunks out-m) :report report})
                                                   (assoc proofs-acc ns (:proofs report))
                                                   (assoc direct-acc ns (:direct out-m))]))
                                              [{} {} {}] order))]
                        {:order order :compiled compiled :emitted emitted :missing @missing}))))
        first-try (attempt (concat (or (:with opts) []) [entry]))
        {:keys [order compiled emitted missing]}
          (loop [r first-try entries (concat (or (:with opts) []) [entry]) n 0]
            (let [extra (distinct (keep (fn [[_ kind nm]]
                                          (when (= kind "leaf")
                                            (let [ns (module-ns (first (split nm "/")))]
                                              (when (and (some? ns) (not (contains? (set (:order r)) ns))
                                                         (not (contains? toolchain ns))
                                                         (some? (ns-path roots ns)))
                                                ns))))
                                        (:missing r)))]
              (if (or (empty? extra) (> n 8)) r
                ; a discovered namespace loads BEFORE the entry (it is called by it)
                (let [entries2 (concat (butlast entries) extra [(last entries)])]
                  (recur (attempt entries2) entries2 (inc n))))))
        missing (atom missing)]
    (when (seq @missing)
      (throw (ex-info (str "js.build: " (count @missing) " unresolved name(s):\n"
                           (join "\n" (map (fn [[in ns nm]] (str "  in " in ": " ns "/" nm)) (sort-by str (distinct @missing)))))
                      {:missing @missing})))
    (admission/check!)
    (let [shake? (and (= true (:tree-shake? opts))
                      (not (contains? (set order) "js.eval"))
                      (not (contains? (set order) "compiler")))
          plan (when shake? (tree-shake-plan order compiled emitted entry))
          final-emitted
          (if-not shake?
            emitted
            (let [pruned-compiled
                  (into {} (map (fn [ns]
                                  (let [u (get compiled ns)
                                        kept (get-in plan [:keep ns] #{})]
                                    [ns (assoc u :defs
                                          (vec (filter (fn [d]
                                                         (cond
                                                           (nil? (:name d)) true
                                                           (= ns "rt") (and (not= "seed-core" (:name d)) (contains? kept (:name d)))
                                                           :else (contains? kept (:name d))))
                                                       (:defs u))))]))
                                order))
                  pruned-table (into {} (map (fn [ns] [ns (set (keep :name (:defs (get pruned-compiled ns))))]) order))
                  m2 (atom [])]
              (first
                (reduce (fn [[acc proofs-acc direct-acc] ns]
                          (admission/check!)
                          (let [unit (get pruned-compiled ns)
                                report (evidence/analyze ns (:defs unit) proofs-acc)
                                out-m (emit-module unit pruned-table host m2 leaves stubs order report direct-acc)]
                            [(assoc acc ns {:text (:text out-m) :report report})
                             (assoc proofs-acc ns (:proofs report))
                             (assoc direct-acc ns (:direct out-m))]))
                        [{} {} {}] order))))]
    (File/mkdir_p! out)
    (File/mkdir_p! (str out "/ns"))
    (File/write! (str out "/ns/seeded.mjs")
                 (if shake?
                   (str "// GENERATED by packages/compiler/src/js/build.ec — tree-shaken rt seed, before core loads.\n"
                        "import * as N_rt from \"./rt.mjs\";\n"
                        "import * as R from \"../rt.mjs\";\n"
                        "N_rt.d_seed_core_only(R.hashSet(" (join ", " (map e/js-str (sort (:core-keep plan))))
                        "), R.hashSet(" (join ", " (map e/js-str (sort (:cpp-keep plan)))) "));\n")
                   (str "// GENERATED by packages/compiler/src/js/build.ec — rt's seed-core, before core loads.\n"
                        "import * as N_rt from \"./rt.mjs\";\n"
                        "N_rt.d_seed_core();\n")))
    ; the base namespaces (`:with`: core, the clojure prelude …) are LOADED
    ; for their effects, as the BEAM boot loads them: clojure.core-ext
    ; interns `vector` into core when it loads. The entry imports this first.
    (File/write! (str out "/ns/base.mjs")
                 (str "// GENERATED by packages/compiler/src/js/build.ec — the base namespaces, loaded in order.\n"
                      (join "" (map (fn [ns] (str "import \"./" ns ".mjs\";\n"))
                                    (filter (fn [ns] (contains? (set order) ns)) (or (:with opts) []))))))
    (File/write! (str out "/native-modules.json")
                 (json/encode {"version" 1 "modules" (into {} (map (fn [ns] [ns (native-module-metadata (get compiled ns))]) order))}))
    (File/write! (str out "/evidence.json")
      (json/encode {:schema "bl.js.evidence" :version 1 :compiler (BeamLisp.AOTCache/compiler_key)
        :namespaces (into {} (map (fn [ns]
          [ns (evidence/provenance (get compiled ns) (:report (get final-emitted ns)))]) order))}))
    (File/write! (str out "/dependencies.json")
      (json/encode
       {:schema "bl.js.dependencies" :version 1
        :compiler (BeamLisp.AOTCache/compiler_key)
        :entry entry :roots (vec roots) :with (vec (or (:with opts) []))
        :host (vec (sort host)) :leaves (vec (sort leaves)) :stubs (vec (sort stubs))
        :cache (cache/stats)
        :namespaces (into {} (map (fn [ns]
          (let [unit (get compiled ns)]
           [ns {:path (:path unit)
                :source-sha256 (:source-sha256 unit)
                :requires (mapv first (:requires unit))
                :linked (get (Process/get :bl_js_link_dependencies) ns [])
                :cache-status (:cache-status unit) :cache-key (:cache-key unit)}])) order))}))
    (doseq [ns order] (File/write! (str out "/" (ns-file ns)) (:text (get final-emitted ns))))
    {:modules order :bytes (reduce + 0 (map (fn [ns] (count (:text (get final-emitted ns)))) order))
     :cache (cache/stats)
     :sources (mapv (fn [ns] (:path (get compiled ns))) order)})))


; ─── single-chunk ESM bundler (:bundle? true) ────────────────────────────────
;
; Flattens the 13 runtime ES modules + all compiled ns/*.mjs modules into one
; self-contained out/bundle.mjs so browsers fetch a single gzipped JS asset
; with zero sequential module-graph round trips and zero external bundler tools.

(def ^:private runtime-bundle-order
  [["lazy.mjs"            "M_lazy"]
   ["rt.mjs"              "M_rt"]
   ["env.mjs"             "M_env"]
   ["abi.mjs"             "M_abi"]
   ["native-values.mjs"   "M_nv"]
   ["interop.mjs"         "M_interop"]
   ["host.mjs"            "M_host"]
   ["host-leaves.mjs"     "M_hl"]
   ["portable-leaves.mjs" "M_pl"]
   ["core-links.mjs"      "M_cl"]
   ["actor/host.mjs"      "M_ah"]
   ["actor/module.mjs"    "M_am"]
   ["leaves.mjs"          "M_leaves"]])

(def ^:private runtime-mvar-map (into {} runtime-bundle-order))

(def ^:private re-imp-star (Regex/compile! "^import\\s+\\*\\s+as\\s+([A-Za-z_$][A-Za-z0-9_$]*)\\s+from\\s+[\"\']([^\"\']+)[\"\'];?$"))
(def ^:private re-imp-named (Regex/compile! "^import\\s+\\{([^}]+)\\}\\s+from\\s+[\"\']([^\"\']+)[\"\'];?$"))
(def ^:private re-exp-list (Regex/compile! "^export\\s+\\{([^}]+)\\};?$"))
(def ^:private re-exp-destr (Regex/compile! "^export\\s+const\\s+\\{([^}]+)\\}\\s*="))
(def ^:private re-exp-fn-cls (Regex/compile! "^export\\s+(?:async\\s+)?(?:function|class)\\s+([A-Za-z_$][A-Za-z0-9_$]*)"))
(def ^:private re-exp-var (Regex/compile! "^export\\s+(?:const|let|var)\\s+(.*)$"))
(def ^:private re-ident-lead (Regex/compile! "^\\s*([A-Za-z_$][A-Za-z0-9_$]*)"))

(defn- resolve-runtime-mvar [rel-file spec]
  (let [resolved (cond
                   (starts-with? spec "../") (subs spec 3)
                   (starts-with? spec "./")
                     (let [tail (subs spec 2)]
                       (if (starts-with? rel-file "actor/") (str "actor/" tail) tail))
                   :else spec)]
    (or (get runtime-mvar-map resolved)
        (throw (ex-info (str "js.build/bundle-single!: unknown runtime import " spec " in " rel-file)
                        {:file rel-file :spec spec :resolved resolved})))))

(defn- js-top-level-decls
  "Extract top-level variable names declared in `a = ..., b = ...`."
  [s]
  (let [n (count s)]
    (loop [i 0 depth 0 quote nil esc false seg-start 0 segs []]
      (if (= i n)
        (let [all (conj segs (subs s seg-start n))]
          (vec (keep (fn [seg]
                       (let [m (Regex/run re-ident-lead seg)]
                         (when (and (list? m) (>= (count m) 2)) (nth m 1))))
                     all)))
        (let [ch (subs s i (+ i 1))]
          (cond
            esc (recur (+ i 1) depth quote false seg-start segs)
            (some? quote)
              (cond
                (= ch "\\") (recur (+ i 1) depth quote true seg-start segs)
                (= ch quote) (recur (+ i 1) depth nil false seg-start segs)
                :else (recur (+ i 1) depth quote false seg-start segs))
            (or (= ch "\"") (= ch "'") (= ch "`"))
              (recur (+ i 1) depth ch false seg-start segs)
            (or (= ch "(") (= ch "[") (= ch "{"))
              (recur (+ i 1) (+ depth 1) nil false seg-start segs)
            (or (= ch ")") (= ch "]") (= ch "}"))
              (recur (+ i 1) (- depth 1) nil false seg-start segs)
            (and (= depth 0) (= ch ","))
              (recur (+ i 1) 0 nil false (+ i 1) (conj segs (subs s seg-start i)))
            :else
              (recur (+ i 1) depth nil false seg-start segs)))))))

(defn- parse-export-specifiers [inner]
  (vec (keep (fn [part]
               (let [p (trim part)]
                 (when-not (blank? p)
                   (let [pieces (split p " as ")]
                     (if (= 2 (count pieces))
                       (str (trim (nth pieces 1)) ": " (trim (nth pieces 0)))
                       (str p ": " p))))))
             (split inner ","))))

(defn- transform-runtime-module [rel-file mvar src]
  (let [lines (split src "\n")
        [out exps]
        (reduce
          (fn [[acc exps] line]
            (cond
              (starts-with? line "import ")
                (if-let [m (Regex/run re-imp-star line)]
                  [(conj acc (str "const " (nth m 1) " = " (resolve-runtime-mvar rel-file (nth m 2)) ";")) exps]
                  (if-let [m (Regex/run re-imp-named line)]
                    (let [items (String/replace (nth m 1) " as " ": ")
                          target (resolve-runtime-mvar rel-file (nth m 2))]
                      [(conj acc (str "const {" items "} = " target ";")) exps])
                    (throw (ex-info (str "js.build/bundle-single!: unsupported import in " rel-file ": " line) {}))))
              (starts-with? line "export ")
                (if-let [m (Regex/run re-exp-list line)]
                  [acc (into exps (parse-export-specifiers (nth m 1)))]
                  (if-let [m (Regex/run re-exp-destr line)]
                    (let [names (vec (keep (fn [p]
                                             (let [t (trim p)]
                                               (when-not (blank? t)
                                                 (let [ps (split t ":")]
                                                   (trim (last ps))))))
                                           (split (nth m 1) ",")))]
                      [(conj acc (subs line 7)) (into exps (map (fn [nm] (str nm ": " nm)) names))])
                    (if-let [m (Regex/run re-exp-fn-cls line)]
                      [(conj acc (subs line 7)) (conj exps (str (nth m 1) ": " (nth m 1)))]
                      (if-let [m (Regex/run re-exp-var line)]
                        (let [names (js-top-level-decls (nth m 1))]
                          [(conj acc (subs line 7)) (into exps (map (fn [nm] (str nm ": " nm)) names))])
                        (throw (ex-info (str "js.build/bundle-single!: unsupported export in " rel-file ": " line) {}))))))
              :else [(conj acc line) exps]))
          [[] []]
          lines)]
    (str "// --- runtime: " rel-file " ---\n"
         "(() => {\n"
         (join "\n" out) "\n"
         "Object.assign(" mvar ", {" (join ", " exps) "});\n"
         "})();\n")))

(defn- transform-ns-module [ns src]
  (let [mvar (str "N_" (e/mangle ns))
        lines (split src "\n")
        out (reduce
              (fn [acc line]
                (cond
                  (starts-with? line "import ") acc
                  (starts-with? line "const MISSING = ") acc
                  (starts-with? line "const STUB = ") acc
                  (starts-with? line "export const ")
                    (let [rest-line (subs line 13)
                          eq-idx (index-of rest-line " = ")]
                      (if (some? eq-idx)
                        (let [jname (subs rest-line 0 eq-idx)
                              rhs (subs rest-line (+ eq-idx 3))]
                          (conj acc (str "const " jname " = SELF_." jname " = " rhs)))
                        (conj acc (subs line 7))))
                  :else (conj acc line)))
              [] lines)]
    (str "// --- ns: " ns " ---\n"
         "(() => {\n"
         "const SELF_ = " mvar ";\n"
         (join "\n" out) "\n"
         "})();\n")))

(defn bundle-single!
  "Flatten runtime + compiled namespaces in `out` into one self-contained `out/bundle.mjs`."
  [out order]
  (let [rt-decls (str "const " (join ", " (map (fn [[_ mv]] (str mv " = {}")) runtime-bundle-order)) ";\n")
        rt-blocks (join "\n" (map (fn [[rel mv]]
                                     (transform-runtime-module rel mv (File/read! (str out "/" rel))))
                                   runtime-bundle-order))
        aliases (str "const R = M_rt, C = M_am, A = M_abi, J = M_interop, { H } = M_host, L = M_leaves, { ENV: E_ } = M_env;\n"
                     "const MISSING = (n) => { throw new R.BLError(\"unresolved \" + n); };\n"
                     "const STUB = (n) => (...a) => { throw new R.BLError(n + \" is not part of this JS build (a :stub namespace)\"); };\n")
        ns-decls (str "const " (join ", " (map (fn [ns] (str "N_" (e/mangle ns) " = {}")) order)) ";\n")
        order-set (set order)
        eval-order (vec (concat (when (contains? order-set "rt") ["rt"])
                                (when (File/regular? (str out "/ns/seeded.mjs")) [:seeded])
                                (when (contains? order-set "core") ["core"])
                                (filter (fn [ns] (and (not= ns "rt") (not= ns "core"))) order)))
        ns-blocks (join "\n"
                        (map (fn [item]
                               (if (= item :seeded)
                                 (let [slines (filter (fn [l] (not (starts-with? l "import ")))
                                                      (split (File/read! (str out "/ns/seeded.mjs")) "\n"))]
                                   (str "// --- ns: seeded ---\n(() => {\n" (join "\n" slines) "\n})();\n"))
                                 (transform-ns-module item (File/read! (str out "/" (ns-file item))))))
                             eval-order))
        footer (str "export const { requireNamespace, registerPublic, installNamespace, releaseNamespace, blToJS, jsToBL, convertToJS, convertToBL } = M_interop;\n"
                    "export { M_rt as rt, M_leaves as leaves, M_abi as abi, M_env as env, M_ah as actorHost, M_am as actorModule };\n")
        bundle-text (str "// GENERATED single-chunk BLJS bundle by packages/compiler/src/js/build.ec\n"
                         rt-decls rt-blocks "\n" aliases ns-decls ns-blocks "\n" footer)
        bundle-path (str out "/bundle.mjs")]
    (File/write! bundle-path bundle-text)
    {:path bundle-path :bytes (ec.str/byte-size bundle-text)}))
