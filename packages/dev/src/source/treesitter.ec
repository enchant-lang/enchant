;; dev.source.treesitter — Zero-Link Universal Tree-sitter Grammar Manager.
;;
;; Drives Enchant's zero-crate `ec.ts/*` dlopen bridge (`packages/dev/native/treesitter_ec.rs`)
;; with persistent manifest caching (`~/.cache/enchant/treesitter/manifest.edn`),
;; instant discovery of system / Nix-store grammars, and optional on-demand
;; zero-link provisioning via `nix build --no-link --print-out-paths` for 100+
;; Tree-sitter languages.

(ns ^:native dev.source.treesitter
  "Dynamic Tree-sitter runtime & grammar discovery, Nix provisioning, and AST queries."
  (:require [clojure.edn :as edn]
            [clojure.string :as str]))

(def ^:private ext->lang-map
  {".ts" :ts ".mts" :ts ".cts" :ts
   ".tsx" :tsx
   ".js" :js ".mjs" :js ".cjs" :js ".jsx" :js
   ".py" :python ".pyi" :python
   ".rs" :rust
   ".go" :go
   ".json" :json
   ".c" :c ".h" :c
   ".cc" :cpp ".cpp" :cpp ".cxx" :cpp ".hpp" :cpp
   ".java" :java
   ".rb" :ruby
   ".sh" :bash ".bash" :bash
   ".yml" :yaml ".yaml" :yaml
   ".toml" :toml
   ".css" :css
   ".html" :html ".htm" :html
   ".sql" :sql
   ".nix" :nix
   ".zig" :zig
   ".ex" :elixir ".exs" :elixir
   ".lua" :lua
   ".kt" :kotlin ".kts" :kotlin
   ".swift" :swift
   ".scala" :scala
   ".hs" :haskell
   ".ml" :ocaml ".mli" :ocaml
   ".md" :markdown})

(def ^:private lang->grammar
  {:ts         {:gram "typescript" :nix "tree-sitter-typescript" :sym "tree_sitter_typescript"}
   :typescript {:gram "typescript" :nix "tree-sitter-typescript" :sym "tree_sitter_typescript"}
   :tsx        {:gram "tsx"        :nix "tree-sitter-tsx"        :sym "tree_sitter_tsx"}
   :js         {:gram "javascript" :nix "tree-sitter-javascript" :sym "tree_sitter_javascript"}
   :javascript {:gram "javascript" :nix "tree-sitter-javascript" :sym "tree_sitter_javascript"}
   :python     {:gram "python"     :nix "tree-sitter-python"     :sym "tree_sitter_python"}
   :rust       {:gram "rust"       :nix "tree-sitter-rust"       :sym "tree_sitter_rust"}
   :go         {:gram "go"         :nix "tree-sitter-go"         :sym "tree_sitter_go"}
   :json       {:gram "json"       :nix "tree-sitter-json"       :sym "tree_sitter_json"}
   :c          {:gram "c"          :nix "tree-sitter-c"          :sym "tree_sitter_c"}
   :cpp        {:gram "cpp"        :nix "tree-sitter-cpp"        :sym "tree_sitter_cpp"}
   :java       {:gram "java"       :nix "tree-sitter-java"       :sym "tree_sitter_java"}
   :ruby       {:gram "ruby"       :nix "tree-sitter-ruby"       :sym "tree_sitter_ruby"}
   :bash       {:gram "bash"       :nix "tree-sitter-bash"       :sym "tree_sitter_bash"}
   :yaml       {:gram "yaml"       :nix "tree-sitter-yaml"       :sym "tree_sitter_yaml"}
   :toml       {:gram "toml"       :nix "tree-sitter-toml"       :sym "tree_sitter_toml"}
   :css        {:gram "css"        :nix "tree-sitter-css"        :sym "tree_sitter_css"}
   :html       {:gram "html"       :nix "tree-sitter-html"       :sym "tree_sitter_html"}
   :sql        {:gram "sql"        :nix "tree-sitter-sql"        :sym "tree_sitter_sql"}
   :nix        {:gram "nix"        :nix "tree-sitter-nix"        :sym "tree_sitter_nix"}
   :zig        {:gram "zig"        :nix "tree-sitter-zig"        :sym "tree_sitter_zig"}
   :elixir     {:gram "elixir"     :nix "tree-sitter-elixir"     :sym "tree_sitter_elixir"}
   :lua        {:gram "lua"        :nix "tree-sitter-lua"        :sym "tree_sitter_lua"}})

(defn grammar-spec
  "Return `{:gram :nix :sym}` for any language keyword or string (supports 100+
   nixpkgs `tree-sitter-grammars.tree-sitter-<lang>` packages automatically)."
  [lang]
  (let [kw (if (keyword? lang) lang (keyword (str/lower-case (str (or lang "")))))]
    (or (get lang->grammar kw)
        (let [n (name kw)
              sym-n (str/replace n "-" "_")]
          (when (and (seq n) (not (contains? #{"enchant" "org" "text"} n)))
            {:gram n :nix (str "tree-sitter-" n) :sym (str "tree_sitter_" sym-n)})))))

(defn detect-ext-lang
  "Map file extension to a language keyword if known."
  [path]
  (let [p (str/lower-case (str (or path "")))
        dot (str/last-index-of p ".")]
    (when dot
      (get ext->lang-map (subs p dot)))))

(defn- cache-dir []
  (let [home (or (try (ec.sys/env "HOME") (catch _ nil)) "/tmp")]
    (str home "/.cache/enchant/treesitter")))

(defn- manifest-path []
  (str (cache-dir) "/manifest.edn"))

(def ^:private state-atom
  (atom {:lib nil :loaded #{} :attempted #{} :manifest nil}))

(defn- read-manifest []
  (or (:manifest @state-atom)
      (let [p (manifest-path)
            m (if (ec.io.files/exists? p)
                (try (edn/read-string (ec.io.files/read p)) (catch _ {}))
                {})]
        (swap! state-atom assoc :manifest (if (map? m) m {}))
        (if (map? m) m {}))))

(defn- save-manifest! [m]
  (swap! state-atom assoc :manifest m)
  (try
    (ec.io.files/mkdir-p (cache-dir))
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
        cached (:lib m)
        glob-dirs (try (ec.io.files/glob "/nix/store/*-tree-sitter-0.*") (catch _ []))
        glob-hits (vec (mapcat (fn [d] [(str d "/lib/libtree-sitter.so.0")
                                        (str d "/lib/libtree-sitter.so")])
                               glob-dirs))]
    (or (first-existing (concat [env-lib cached] glob-hits))
        (when allow-nix?
          (when-let [out-dir (nix-build-path "nixpkgs#tree-sitter")]
            (first-existing [(str out-dir "/lib/libtree-sitter.so.0")
                             (str out-dir "/lib/libtree-sitter.so")
                             (str out-dir "/lib/libtree-sitter.dylib")]))))))

(defn ensure-lib!
  "Ensure `libtree-sitter.so` is loaded via `ec.ts/load-lib!`."
  ([] (ensure-lib! {}))
  ([opts]
   (if-let [loaded (:lib @state-atom)]
     {:ok true :lib loaded}
     ;; Try default dynamic linker search path first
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

(defn- env-grammar-candidates [gram]
  (let [gpath (or (try (ec.sys/env "TREE_SITTER_GRAMMAR_PATH") (catch _ "")) "")
        dirs (remove str/blank? (str/split gpath #":"))]
    (vec (mapcat (fn [d]
                   [(str d "/libtree-sitter-" gram ".so")
                    (str d "/" gram ".so")
                    (str d "/tree-sitter-" gram "/parser")])
                 dirs))))

(defn- find-grammar-so [spec allow-nix?]
  (let [gram (:gram spec)
        m (read-manifest)
        cached (get-in m [:grammars gram])
        env-cands (env-grammar-candidates gram)
        nix-dirs (try (ec.io.files/glob (str "/nix/store/*-tree-sitter-" gram "-*")) (catch _ []))
        nix-globs (vec (mapcat (fn [d] [(str d "/parser")
                                        (str d "/lib/libtree-sitter-" gram ".so")])
                               nix-dirs))]
    (or (first-existing (concat [cached] env-cands nix-globs))
        (when allow-nix?
          (when-let [out-dir (nix-build-path (str "nixpkgs#tree-sitter-grammars." (:nix spec)))]
            (first-existing [(str out-dir "/parser")
                             (str out-dir "/lib/libtree-sitter-" gram ".so")]))))))

(defn ensure-grammar!
  "Ensure the Tree-sitter runtime and grammar for `lang` are loaded via `dlopen`.
   Checks manifest cache, `TREE_SITTER_GRAMMAR_PATH`, and `/nix/store`, and
   optionally fetches via `nix build --no-link` when `:allow-nix? true`."
  ([lang] (ensure-grammar! lang {}))
  ([lang opts]
   (if-let [spec (grammar-spec lang)]
     (let [gram (:gram spec)
           allow-nix? (boolean (:allow-nix? opts))]
       (if (contains? (:loaded @state-atom) gram)
         {:ok true :grammar gram :cached? true}
         (if (and (not allow-nix?) (contains? (:attempted @state-atom) gram))
           {:ok false :grammar gram :error "grammar unavailable"}
           (let [lib-r (ensure-lib! opts)]
             (if-not (:ok lib-r)
               (do (when-not allow-nix? (swap! state-atom update :attempted conj gram))
                   lib-r)
               (if-let [so (find-grammar-so spec allow-nix?)]
                 (let [lr (try (ec.ts/load-grammar! gram so (:sym spec))
                               (catch e {:ok false :error (str e)}))]
                   (if (:ok lr)
                     (do
                       (swap! state-atom update :loaded conj gram)
                       (let [m (read-manifest)]
                         (when (not= so (get-in m [:grammars gram]))
                           (save-manifest! (assoc-in m [:grammars gram] so))))
                       {:ok true :grammar gram :so so :symbol (:symbol lr)})
                     (do
                       (when-not allow-nix? (swap! state-atom update :attempted conj gram))
                       lr)))
                 (do
                   (when-not allow-nix? (swap! state-atom update :attempted conj gram))
                   {:ok false :grammar gram :error (str "no tree-sitter grammar .so found for " gram)})))))))
     {:ok false :error (str "no tree-sitter grammar spec for " lang)})))

(defn outline
  "Parse `src` with Tree-sitter for `lang`, returning `:decls`, `:imports`,
   `:calls`, `:errors`, and `:has-error?` (or `nil` when grammar unavailable)."
  ([lang src] (outline lang src {}))
  ([lang src opts]
   (let [gr (ensure-grammar! lang opts)]
     (when (:ok gr)
       (try (ec.ts/outline (:grammar gr) (str (or src "")))
            (catch _ nil))))))

(defn parse
  "Parse `src` into a named Tree-sitter AST vector (or error map)."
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
     :loaded (vec (sort (:loaded s)))
     :manifest-path (manifest-path)
     :cached-grammars (vec (sort (keys (or (:grammars m) {}))))}))
