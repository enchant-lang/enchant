;; dev.source.treesitter — Pure-Enchant Tree-sitter Engine over Minimal `ec.ts/*` ABI.
;;
;; All language semantics, S-expression TSQuery specs, qualified container naming,
;; import/call graph extraction, and `tags.scm` loading live in pure Enchant here
;; (live-reloadable in the REPL with zero Rust rebuilds). Native `treesitter_ec.rs`
;; provides ONLY raw `dlopen` (`load-lib!`, `load-grammar!`, `parse`, `query`).

(ns ^:native dev.source.treesitter
  "Pure-Enchant Tree-sitter S-expression query engine, grammar conductor, and graph extractor."
  (:require [clojure.edn :as edn]
            [clojure.string :as str]))

(def ^:private ext->lang-map
  {".ts" :ts ".mts" :ts ".cts" :ts ".tsx" :tsx
   ".js" :js ".mjs" :js ".cjs" :js ".jsx" :js
   ".py" :python ".pyi" :python ".pyw" :python ".pyj" :python ".recipe" :python ".pyx" :python ".pxd" :python
   ".rs" :rust ".go" :go ".json" :json ".jsonc" :json
   ".c" :c ".h" :c ".cc" :cpp ".cpp" :cpp ".cxx" :cpp ".hpp" :cpp ".hh" :cpp ".hxx" :cpp
   ".java" :java ".rb" :ruby ".sh" :bash ".bash" :bash ".zsh" :bash
   ".yml" :yaml ".yaml" :yaml ".toml" :toml ".css" :css
   ".html" :html ".htm" :html ".sql" :sql ".ddl" :sql ".nix" :nix
   ".zig" :zig ".ex" :elixir ".exs" :elixir ".lua" :lua
   ".kt" :kotlin ".kts" :kotlin ".swift" :swift ".scala" :scala
   ".hs" :haskell ".ml" :ocaml ".mli" :ocaml ".md" :markdown})

(def ^:private lang-aliases
  {:ts "typescript" :typescript "typescript" :tsx "tsx"
   :js "javascript" :javascript "javascript"
   :python "python" :rust "rust" :go "go" :json "json"})

(defn grammar-spec
  "Return `{:gram :nix :sym}` for any language keyword or string (100+ nixpkgs grammars)."
  [lang]
  (let [kw (if (keyword? lang) lang (keyword (str/lower-case (str (or lang "")))))
        n (or (get lang-aliases kw) (name kw))]
    (when (and (seq n) (not (contains? #{"enchant" "org" "text"} n)))
      {:gram n :nix (str "tree-sitter-" n) :sym (str "tree_sitter_" (str/replace n "-" "_"))})))

(defn detect-ext-lang [path]
  (let [p (str/lower-case (str (or path "")))
        dot (str/last-index-of p ".")]
    (when dot (get ext->lang-map (subs p dot)))))

;; ── Pure-Enchant S-Expression Tree-sitter Queries (Live-Extensible!) ────────

(def ^:private default-queries
  {"typescript"
   (str "(export_statement declaration: [(function_declaration name: (identifier) @name body: (_)? @body) (class_declaration name: (_) @name body: (_)? @body) (interface_declaration name: (_) @name body: (_)? @body) (type_alias_declaration name: (_) @name) (enum_declaration name: (_) @name body: (_)? @body) (lexical_declaration (variable_declarator name: (identifier) @name value: (_)? @body))] @inner) @def.export\n"
        "(function_declaration name: (identifier) @name body: (_)? @body) @def.function\n"
        "(class_declaration name: (_) @name body: (_)? @body) @def.class\n"
        "(method_definition name: (_) @name body: (_)? @body) @def.method\n"
        "(interface_declaration name: (_) @name body: (_)? @body) @def.interface\n"
        "(type_alias_declaration name: (_) @name) @def.type\n"
        "(enum_declaration name: (_) @name body: (_)? @body) @def.enum\n"
        "(program (lexical_declaration (variable_declarator name: (identifier) @name value: (_)? @body)) @def.const)\n"
        "(import_statement source: (string) @import.mod) @import\n"
        "(call_expression function: (_) @call)")

   "javascript"
   (str "(export_statement declaration: [(function_declaration name: (identifier) @name body: (_)? @body) (class_declaration name: (_) @name body: (_)? @body) (lexical_declaration (variable_declarator name: (identifier) @name value: (_)? @body))] @inner) @def.export\n"
        "(function_declaration name: (identifier) @name body: (_)? @body) @def.function\n"
        "(class_declaration name: (_) @name body: (_)? @body) @def.class\n"
        "(method_definition name: (_) @name body: (_)? @body) @def.method\n"
        "(program (lexical_declaration (variable_declarator name: (identifier) @name value: (_)? @body)) @def.const)\n"
        "(import_statement source: (string) @import.mod) @import\n"
        "(call_expression function: (_) @call)")

   "python"
   (str "(decorated_definition definition: [(function_definition name: (identifier) @name body: (_) @body) (class_definition name: (identifier) @name body: (_) @body)] @inner) @def.decorated\n"
        "(function_definition name: (identifier) @name body: (_) @body) @def.function\n"
        "(class_definition name: (identifier) @name body: (_) @body) @def.class\n"
        "(import_statement) @import\n"
        "(import_from_statement module_name: (_)? @import.mod) @import\n"
        "(call function: (_) @call)")

   "rust"
   (str "(function_item name: (identifier) @name body: (_)? @body) @def.function\n"
        "(function_signature_item name: (identifier) @name) @def.function\n"
        "(struct_item name: (type_identifier) @name body: (_)? @body) @def.struct\n"
        "(enum_item name: (type_identifier) @name body: (_)? @body) @def.enum\n"
        "(trait_item name: (type_identifier) @name body: (_)? @body) @def.trait\n"
        "(impl_item trait: (_)? @trait type: (_) @name body: (_)? @body) @def.impl\n"
        "(mod_item name: (identifier) @name body: (_)? @body) @def.mod\n"
        "(type_item name: (type_identifier) @name) @def.type\n"
        "(const_item name: (identifier) @name) @def.const\n"
        "(use_declaration argument: (_) @import.mod) @import\n"
        "(call_expression function: (_) @call)")

   "go"
   (str "(function_declaration name: (identifier) @name body: (_)? @body) @def.function\n"
        "(method_declaration name: (field_identifier) @name body: (_)? @body) @def.method\n"
        "(type_spec name: (type_identifier) @name) @def.type\n"
        "(import_spec path: (_) @import.mod) @import\n"
        "(call_expression function: (_) @call)")

   "json"
   "(document (object (pair key: (string) @name value: (_) @body) @def.json-entry))"})

(def ^:private custom-queries (atom {}))

(defn register-query!
  "Register or override a Tree-sitter S-expression query for `grammar` live in the REPL."
  [grammar scm]
  (swap! custom-queries assoc (str grammar) (str scm))
  :ok)

;; Noisy stdlib/builtin calls omitted from Datom call-graph edges so graphs stay fast & high-signal.
(def ^:private noisy-callees
  #{"len" "str" "int" "float" "bool" "list" "dict" "set" "tuple" "type" "isinstance" "issubclass"
    "getattr" "setattr" "hasattr" "super" "print" "range" "enumerate" "zip" "map" "filter" "sorted"
    "reversed" "min" "max" "sum" "any" "all" "next" "iter" "repr" "id" "ord" "chr" "bytes" "open"
    "format" "append" "extend" "get" "items" "keys" "values" "pop" "update" "join" "split" "strip"
    "lstrip" "rstrip" "lower" "upper" "startswith" "endswith" "replace" "encode" "decode"
    "console.log" "console.error" "console.warn" "Object.keys" "Object.entries" "Object.values"
    "Object.assign" "Array.isArray" "Boolean" "String" "Number" "Symbol" "Promise.resolve" "Promise.reject"
    "Some" "None" "Ok" "Err" "Box::new" "Vec::new" "String::from"})

(defn- noisy-call? [callee]
  (let [s (str (or callee ""))
        tail (if (str/includes? s ".") (last (str/split s #"\.")) s)]
    (or (str/blank? s) (> (count s) 80) (str/includes? s "\n")
        (contains? noisy-callees s)
        (contains? noisy-callees tail))))

;; ── Persistent Manifest & Zero-Link Grammar Discovery ───────────────────────

(defn- cache-dir []
  (str (or (try (ec.sys/env "HOME") (catch _ nil)) "/tmp") "/.cache/enchant/treesitter"))

(defn- manifest-path [] (str (cache-dir) "/manifest.edn"))

(def ^:private state-atom (atom {:lib nil :loaded {} :attempted #{} :manifest nil}))

(defn- read-manifest []
  (or (:manifest @state-atom)
      (let [p (manifest-path)
            m (if (ec.io.files/exists? p)
                (try (edn/read-string (ec.io.files/read p)) (catch _ {}))
                {})
            clean (if (map? m) m {})]
        (swap! state-atom assoc :manifest clean)
        clean)))

(defn- save-manifest! [m]
  (swap! state-atom assoc :manifest m)
  (try (ec.io.files/mkdir-p (cache-dir))
       (ec.io.files/write (manifest-path) (pr-str m))
       (catch _ nil))
  m)

(defn- first-existing [paths]
  (first (filter #(and (string? %) (seq %) (ec.io.files/exists? %) (not (ec.io.files/dir? %))) paths)))

(defn- nix-build-path [attr]
  (let [[out code] (try (ec.sys/cmd "nix" ["build" "--no-link" "--print-out-paths" attr]
                                    {:stderr_to_stdout false})
                        (catch _ ["" 1]))]
    (when (= 0 code)
      (let [p (str/trim (or (first (str/split-lines (or out ""))) ""))]
        (when (and (seq p) (ec.io.files/exists? p)) p)))))

(defn- find-lib-path [allow-nix?]
  (let [m (read-manifest)
        env-lib (try (ec.sys/env "EC_TREESITTER_LIB") (catch _ nil))
        glob-dirs (try (ec.io.files/glob "/nix/store/*-tree-sitter-0.*") (catch _ []))
        glob-hits (vec (mapcat (fn [d] [(str d "/lib/libtree-sitter.so.0")
                                        (str d "/lib/libtree-sitter.so")])
                               glob-dirs))]
    (or (first-existing (concat [env-lib (:lib m)] glob-hits))
        (when allow-nix?
          (when-let [d (nix-build-path "nixpkgs#tree-sitter")]
            (first-existing [(str d "/lib/libtree-sitter.so.0")
                             (str d "/lib/libtree-sitter.so")
                             (str d "/lib/libtree-sitter.dylib")]))))))

(defn ensure-lib!
  ([] (ensure-lib! {}))
  ([opts]
   (if-let [loaded (:lib @state-atom)]
     {:ok true :lib loaded}
     (let [r0 (try (ec.ts/load-lib!) (catch _ {:ok false}))]
       (if (:ok r0)
         (do (swap! state-atom assoc :lib (:lib r0)) r0)
         (if-let [p (find-lib-path (boolean (:allow-nix? opts)))]
           (let [r1 (try (ec.ts/load-lib! p) (catch e {:ok false :error (str e)}))]
             (when (:ok r1)
               (swap! state-atom assoc :lib p)
               (save-manifest! (assoc (read-manifest) :lib p)))
             r1)
           {:ok false :error "libtree-sitter not found"}))))))

(defn- find-grammar-so [spec allow-nix?]
  (let [gram (:gram spec)
        m (read-manifest)
        gpath (or (try (ec.sys/env "TREE_SITTER_GRAMMAR_PATH") (catch _ "")) "")
        env-cands (vec (mapcat (fn [d] [(str d "/libtree-sitter-" gram ".so")
                                        (str d "/" gram ".so")
                                        (str d "/tree-sitter-" gram "/parser")])
                               (remove str/blank? (str/split gpath #":"))))
        nix-dirs (try (ec.io.files/glob (str "/nix/store/*-tree-sitter-" gram "-*")) (catch _ []))
        nix-globs (vec (mapcat (fn [d] [(str d "/parser")
                                        (str d "/lib/libtree-sitter-" gram ".so")])
                               nix-dirs))]
    (or (first-existing (concat [(get-in m [:grammars gram])] env-cands nix-globs))
        (when allow-nix?
          (when-let [d (nix-build-path (str "nixpkgs#tree-sitter-grammars." (:nix spec)))]
            (first-existing [(str d "/parser")
                             (str d "/lib/libtree-sitter-" gram ".so")]))))))

(defn ensure-grammar!
  "Load Tree-sitter runtime & grammar `.so` for `lang` via `dlopen` (cached in manifest.edn)."
  ([lang] (ensure-grammar! lang {}))
  ([lang opts]
   (if-let [spec (grammar-spec lang)]
     (let [gram (:gram spec)
           allow-nix? (boolean (:allow-nix? opts))]
       (if-let [so (get-in @state-atom [:loaded gram])]
         {:ok true :grammar gram :so so :cached? true}
         (if (and (not allow-nix?) (contains? (:attempted @state-atom) gram))
           {:ok false :grammar gram :error "grammar unavailable"}
           (let [lib-r (ensure-lib! opts)]
             (if-not (:ok lib-r)
               (do (when-not allow-nix? (swap! state-atom update :attempted conj gram)) lib-r)
               (if-let [so (find-grammar-so spec allow-nix?)]
                 (let [lr (try (ec.ts/load-grammar! gram so (:sym spec))
                               (catch e {:ok false :error (str e)}))]
                   (if (:ok lr)
                     (do
                       (swap! state-atom assoc-in [:loaded gram] so)
                       (let [m (read-manifest)]
                         (when (not= so (get-in m [:grammars gram]))
                           (save-manifest! (assoc-in m [:grammars gram] so))))
                       {:ok true :grammar gram :so so :symbol (:symbol lr)})
                     (do (when-not allow-nix? (swap! state-atom update :attempted conj gram)) lr)))
                 (do (when-not allow-nix? (swap! state-atom update :attempted conj gram))
                     {:ok false :grammar gram :error (str "no grammar .so found for " gram)})))))))
     {:ok false :error (str "no grammar spec for " lang)})))

;; ── Pure-Enchant Query Execution -> Outline, Qualified Names & Code Graph ───

(defn- simplify-type [s]
  (let [t (str/trim (str (or s "")))
        no-gen (first (str/split t #"<"))]
    (str/trim (last (str/split (or no-gen t) #"::")))))

(defn- infer-kind [def-cap inner-cap]
  (let [cn (:name def-cap)
        it (or (:type inner-cap) (:type def-cap) "")]
    (cond
      (= cn "def.json-entry") :json-entry
      (or (= cn "def.export") (= cn "def.decorated"))
      (cond
        (str/includes? it "class")     :class
        (str/includes? it "interface") :interface
        (str/includes? it "type")      :type
        (str/includes? it "enum")      :enum
        (str/includes? it "function")  :function
        (str/includes? it "lexical")   :const
        :else :symbol)
      (str/starts-with? cn "def.") (keyword (subs cn 4))
      :else :symbol)))

(defn- strip-quotes [s]
  (let [t (str/trim (str (or s "")))]
    (if (and (>= (count t) 2)
             (or (and (str/starts-with? t "\"") (str/ends-with? t "\""))
                 (and (str/starts-with? t "'") (str/ends-with? t "'"))))
      (subs t 1 (dec (count t)))
      t)))

(defn- annotate-qnames [decls]
  (let [containers #{:class :impl :trait :mod :interface :struct :enum}]
    (loop [xs (sort-by :start decls) stack [] out []]
      (if (empty? xs)
        out
        (let [d (first xs)
              s (:start d)
              st2 (vec (filter #(and (< (:start %) s) (> (:end %) s)) stack))
              qn (if (seq st2) (str (str/join "." (map :name st2)) "." (:name d)) (:name d))
              d2 (assoc d :id (inc (count out)) :qname qn)
              st3 (if (contains? containers (:kind d2)) (conj st2 d2) st2)]
          (recur (rest xs) st3 (conj out d2)))))))

(defn- enclosing-decl [decls pos]
  (let [hits (filter #(and (<= (:start %) pos) (>= (:end %) pos)) decls)]
    (when (seq hits)
      (:qname (last hits)))))

(defn- query-for-grammar [gram so-path]
  (or (get @custom-queries gram)
      (get default-queries gram)
      (when (= gram "tsx") (get default-queries "typescript"))
      ;; Any of 100+ other grammars: auto-load its shipped `queries/tags.scm`!
      (when (string? so-path)
        (let [tags-p (str (ec.io.path/dirname so-path) "/queries/tags.scm")]
          (when (ec.io.files/exists? tags-p)
            (try (ec.io.files/read tags-p) (catch _ nil)))))))

(defn- extract-from-matches [matches]
  (let [raw-decls (atom {})
        imports (atom [])
        raw-calls (atom [])]
    (doseq [m matches]
      (let [caps (:captures m)
            by-name (into {} (map (fn [c] [(:name c) c]) caps))
            def-cap (first (filter #(or (str/starts-with? (:name %) "def.")
                                        (str/starts-with? (:name %) "definition."))
                                   caps))]
        (cond
          def-cap
          (when-let [nm-cap (or (get by-name "name")
                                (first (filter #(str/includes? (:name %) "name") caps)))]
            (let [inner (get by-name "inner")
                  body (get by-name "body")
                  tr (get by-name "trait")
                  kind (infer-kind def-cap inner)
                  raw-nm (strip-quotes (:text nm-cap))
                  nm (if (and (= kind :impl) tr)
                       (str (simplify-type raw-nm) ":" (simplify-type (:text tr)))
                       (if (= kind :impl) (simplify-type raw-nm) raw-nm))
                  ;; Key by inner start so `export_statement` / `decorated_definition` subsumes inner match
                  dedup-k [(:start (or inner def-cap)) nm]
                  prev (get @raw-decls dedup-k)
                  entry (cond-> {:kind kind :ts-type (:type (or inner def-cap))
                                 :name nm :line (:line def-cap) :end-line (:end-line def-cap)
                                 :start (:start def-cap) :end (:end def-cap)}
                          body (assoc :body-start (:start body) :body-end (:end body)))]
              (when (or (nil? prev) (< (:start entry) (:start prev)))
                (swap! raw-decls assoc dedup-k entry))))

          (get by-name "import")
          (let [ic (get by-name "import")
                mc (get by-name "import.mod")]
            (swap! imports conj {:module (strip-quotes (or (:text mc) (:text ic)))
                                 :text (:text ic) :line (:line ic)}))

          (get by-name "call")
          (let [cc (get by-name "call")
                callee (str/trim (str (or (:text cc) "")))]
            (when-not (noisy-call? callee)
              (swap! raw-calls conj {:callee callee :pos (:start cc) :line (:line cc)}))))))
    (let [decls (annotate-qnames (vals @raw-decls))
          calls (loop [xs @raw-calls seen #{} out []]
                  (if (empty? xs)
                    out
                    (let [c (first xs)
                          caller (or (enclosing-decl decls (:pos c)) "<module>")
                          k [caller (:callee c)]]
                      (if (contains? seen k)
                        (recur (rest xs) seen out)
                        (recur (rest xs) (conj seen k)
                               (conj out {:caller caller :callee (:callee c) :line (:line c)}))))))]
      {:decls decls :imports @imports :calls calls})))

(defn outline
  "Parse `src` with Tree-sitter for `lang` using pure-Enchant S-expression queries,
   returning `:decls`, `:imports`, `:calls`, `:errors`, and `:has-error?`."
  ([lang src] (outline lang src {}))
  ([lang src opts]
   (let [gr (ensure-grammar! lang opts)]
     (when (:ok gr)
       (let [gram (:grammar gr)
             s (str (or src ""))
             scm (query-for-grammar gram (:so gr))]
         (if scm
           (let [qr (try (ec.ts/query gram s scm 8000) (catch _ nil))]
             (when (:ok qr)
               (let [extracted (extract-from-matches (:matches qr))
                     errs (if (:has-error? qr)
                            (or (:errors (try (ec.ts/parse gram s 64 20000) (catch _ nil))) [])
                            [])]
                 (assoc extracted :ok true :lang gram :engine :tree-sitter
                        :has-error? (boolean (:has-error? qr)) :errors errs))))
           ;; Unknown grammar without tags.scm: parse raw AST cleanly
           (let [pr (try (ec.ts/parse gram s 6 4000) (catch _ nil))]
             (when (:ok pr)
               {:ok true :lang gram :engine :tree-sitter :has-error? (:has-error? pr)
                :decls [] :imports [] :calls [] :errors (or (:errors pr) [])}))))))))

(defn outline-batch
  "Parse a batch of `{:lang :src}` entries in parallel using `ec.ts/query-batch`
   (falling back cleanly to sequential `outline` if native batch is unavailable).
   Returns a vector aligned 1-to-1 with `items` (nil for unsupported grammars)."
  ([items] (outline-batch items {}))
  ([items opts]
   (if (empty? items)
     []
     (let [prepped (mapv (fn [it]
                           (let [gr (ensure-grammar! (:lang it) opts)]
                             (if (:ok gr)
                               (let [gram (:grammar gr)
                                     scm (query-for-grammar gram (:so gr))]
                                 {:ok true :gram gram :scm scm :src (str (or (:src it) "")) :lang (:lang it)})
                               {:ok false :lang (:lang it)})))
                         items)
           q-indices (vec (keep-indexed (fn [i p] (when (and (:ok p) (:scm p)) i)) prepped))
           q-args (mapv (fn [i]
                          (let [p (nth prepped i)]
                            [(:gram p) (:src p) (:scm p) 8000]))
                        q-indices)
           batch-res (when (seq q-args)
                       (try (ec.ts/query-batch q-args) (catch _ nil)))
           out (atom (vec (repeat (count items) nil)))]
       (if (vector? batch-res)
         (do
           (doseq [[b-idx orig-idx] (map-indexed vector q-indices)]
             (let [p (nth prepped orig-idx)
                   qr (nth batch-res b-idx)]
               (when (:ok qr)
                 (let [extracted (extract-from-matches (:matches qr))
                       errs (if (:has-error? qr)
                              (or (:errors (try (ec.ts/parse (:gram p) (:src p) 64 20000) (catch _ nil))) [])
                              [])]
                   (swap! out assoc orig-idx
                          (assoc extracted :ok true :lang (:gram p) :engine :tree-sitter
                                 :has-error? (boolean (:has-error? qr)) :errors errs))))))
           ;; Handle any grammars that had no `scm` query via raw AST fallback
           (doseq [[i p] (map-indexed vector prepped)]
             (when (and (:ok p) (nil? (:scm p)))
               (swap! out assoc i (outline (:lang p) (:src p) opts))))
           @out)
         ;; Fallback when running against a binary without `ec.ts/query-batch`
         (mapv (fn [it] (outline (:lang it) (:src it) opts)) items))))))

(defn parse
  "Parse `src` into a named Tree-sitter AST vector."
  ([lang src] (parse lang src {}))
  ([lang src opts]
   (let [gr (ensure-grammar! lang opts)]
     (if-not (:ok gr)
       gr
       (try (ec.ts/parse (:grammar gr) (str (or src ""))
                         (or (:max-depth opts) 64)
                         (or (:max-nodes opts) 20000))
            (catch e {:ok false :error (str e)}))))))

(defn query
  "Execute a Tree-sitter S-expression `scm-query` against `src` for `lang`."
  ([lang src scm-query] (query lang src scm-query {}))
  ([lang src scm-query opts]
   (let [gr (ensure-grammar! lang opts)]
     (if-not (:ok gr)
       gr
       (try (ec.ts/query (:grammar gr) (str (or src "")) (str scm-query)
                         (or (:max-matches opts) 500))
            (catch e {:ok false :error (str e)}))))))

(defn status
  "Return loaded Tree-sitter runtime & cached grammar status."
  []
  (let [s @state-atom
        m (read-manifest)]
    {:lib (:lib s)
     :loaded (vec (sort (keys (:loaded s))))
     :manifest-path (manifest-path)
     :cached-grammars (vec (sort (keys (or (:grammars m) {}))))}))
