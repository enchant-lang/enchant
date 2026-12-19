(ns vc.polyglot
  "Polyglot Tree-sitter + Pure-Enchant Structural Parser for Non-Lisp Languages.

   Emits the exact same keyed top-level form structure `{:forms [{:key :leading :text :full :kind :name}] :trailing str}`
   as `vc.merge/parse-top-forms`, powering:
     - Mergiraf-style zero-conflict structural 3-way merge for TypeScript, JavaScript,
       Rust, Python, Go, C/C++, and Java (sibling edits & additions merge cleanly!)
     - Unison-lite `:def/*` structural indexing, `evc diff` def summaries, `def(\"...\")`
       revsets, and `evc logic` culprit / conflict-free merge planning!

   Uses Enchant's native Tree-sitter (`ec.ts/*`) engine automatically whenever available
   on the runtime + grammar `.so` is cached, with a fast, comment/string/escape-aware
   pure-Enchant structural parser fallback so polyglot structural merging works out of
   the box on every machine with zero external dependencies."
  (:require [clojure.string :as str]))

;; ── Language Detection ──────────────────────────────────────────────────────

(def ^:private EXT-LANG
  {".ts"   :ts   ".tsx"  :ts   ".mts"  :ts
   ".js"   :js   ".jsx"  :js   ".mjs"  :js   ".cjs" :js
   ".rs"   :rs
   ".py"   :py
   ".go"   :go
   ".c"    :c    ".h"    :c    ".cc"   :cpp  ".cpp" :cpp  ".hpp" :cpp
   ".java" :java})

(defn detect-lang
  "Return language keyword (`:ts`, `:js`, `:rs`, `:py`, `:go`, `:c`, `:cpp`, `:java`) or nil."
  [path]
  (when (string? path)
    (let [low (str/lower-case path)
          dot (str/last-index-of low ".")]
      (when (some? dot)
        (get EXT-LANG (subs low dot))))))

(defn polyglot-file? [path]
  (some? (detect-lang path)))

;; ── Semantic Key Extraction for Top-Level Declarations ──────────────────────

(defn- clean-decl-header
  "Extract the first non-comment, non-blank header line(s) of a declaration for key classification."
  [text]
  (let [lines (str/split (or text "") "\n")
        kept (remove (fn [l]
                       (let [t (str/trim l)]
                         (or (empty? t)
                             (str/starts-with? t "//")
                             (str/starts-with? t "/*")
                             (str/starts-with? t "*")
                             (str/starts-with? t "#")
                             (str/starts-with? t "@")
                             (str/starts-with? t "#["))))
                     lines)]
    (str/trim (str/join " " (take 3 kept)))))

(defn- classify-declaration
  "Infer `[kind name]` semantic identity from a top-level declaration string `text`."
  [lang text idx]
  (let [hdr (clean-decl-header text)]
    (or
      (case lang
        (:ts :js)
        (cond
          (re-find #"^(?:export\s+)?(?:default\s+)?(?:async\s+)?function\s+([A-Za-z_$][A-Za-z0-9_$]*)" hdr)
          (let [[_ nm] (re-find #"^(?:export\s+)?(?:default\s+)?(?:async\s+)?function\s+([A-Za-z_$][A-Za-z0-9_$]*)" hdr)]
            [:fn nm])
          (re-find #"^(?:export\s+)?(?:default\s+)?(?:abstract\s+)?class\s+([A-Za-z_$][A-Za-z0-9_$]*)" hdr)
          (let [[_ nm] (re-find #"^(?:export\s+)?(?:default\s+)?(?:abstract\s+)?class\s+([A-Za-z_$][A-Za-z0-9_$]*)" hdr)]
            [:class nm])
          (re-find #"^(?:export\s+)?interface\s+([A-Za-z_$][A-Za-z0-9_$]*)" hdr)
          (let [[_ nm] (re-find #"^(?:export\s+)?interface\s+([A-Za-z_$][A-Za-z0-9_$]*)" hdr)]
            [:interface nm])
          (re-find #"^(?:export\s+)?type\s+([A-Za-z_$][A-Za-z0-9_$]*)" hdr)
          (let [[_ nm] (re-find #"^(?:export\s+)?type\s+([A-Za-z_$][A-Za-z0-9_$]*)" hdr)]
            [:type nm])
          (re-find #"^(?:export\s+)?(?:const|let|var)\s+([A-Za-z_$][A-Za-z0-9_$]*)" hdr)
          (let [[_ nm] (re-find #"^(?:export\s+)?(?:const|let|var)\s+([A-Za-z_$][A-Za-z0-9_$]*)" hdr)]
            [:const nm])
          (str/starts-with? hdr "import ")
          [:import hdr]
          :else nil)

        :rs
        (cond
          (re-find #"^(?:pub(?:\([^)]*\))?\s+)?(?:async\s+)?(?:unsafe\s+)?(?:const\s+)?fn\s+([A-Za-z_][A-Za-z0-9_]*)" hdr)
          (let [[_ nm] (re-find #"^(?:pub(?:\([^)]*\))?\s+)?(?:async\s+)?(?:unsafe\s+)?(?:const\s+)?fn\s+([A-Za-z_][A-Za-z0-9_]*)" hdr)]
            [:fn nm])
          (re-find #"^(?:pub(?:\([^)]*\))?\s+)?struct\s+([A-Za-z_][A-Za-z0-9_]*)" hdr)
          (let [[_ nm] (re-find #"^(?:pub(?:\([^)]*\))?\s+)?struct\s+([A-Za-z_][A-Za-z0-9_]*)" hdr)]
            [:struct nm])
          (re-find #"^(?:pub(?:\([^)]*\))?\s+)?enum\s+([A-Za-z_][A-Za-z0-9_]*)" hdr)
          (let [[_ nm] (re-find #"^(?:pub(?:\([^)]*\))?\s+)?enum\s+([A-Za-z_][A-Za-z0-9_]*)" hdr)]
            [:enum nm])
          (re-find #"^(?:pub(?:\([^)]*\))?\s+)?trait\s+([A-Za-z_][A-Za-z0-9_]*)" hdr)
          (let [[_ nm] (re-find #"^(?:pub(?:\([^)]*\))?\s+)?trait\s+([A-Za-z_][A-Za-z0-9_]*)" hdr)]
            [:trait nm])
          (re-find #"^(?:unsafe\s+)?impl(?:<[^>]*>)?\s+([A-Za-z0-9_:<>\s]+?)\s*\{" hdr)
          (let [[_ nm] (re-find #"^(?:unsafe\s+)?impl(?:<[^>]*>)?\s+([A-Za-z0-9_:<>\s]+?)\s*\{" hdr)]
            [:impl (str/trim nm)])
          (re-find #"^(?:pub(?:\([^)]*\))?\s+)?(?:const|static|type|mod)\s+([A-Za-z_][A-Za-z0-9_]*)" hdr)
          (let [[_ nm] (re-find #"^(?:pub(?:\([^)]*\))?\s+)?(?:const|static|type|mod)\s+([A-Za-z_][A-Za-z0-9_]*)" hdr)]
            [:item nm])
          (str/starts-with? hdr "use ")
          [:use hdr]
          :else nil)

        :go
        (cond
          ;; Method receiver: func (r *Recv) Name(...)
          (re-find #"^func\s+\([^)]*\*?([A-Za-z_][A-Za-z0-9_]*)\)\s+([A-Za-z_][A-Za-z0-9_]*)" hdr)
          (let [[_ recv nm] (re-find #"^func\s+\([^)]*\*?([A-Za-z_][A-Za-z0-9_]*)\)\s+([A-Za-z_][A-Za-z0-9_]*)" hdr)]
            [:method (str recv "." nm)])
          (re-find #"^func\s+([A-Za-z_][A-Za-z0-9_]*)" hdr)
          (let [[_ nm] (re-find #"^func\s+([A-Za-z_][A-Za-z0-9_]*)" hdr)]
            [:fn nm])
          (re-find #"^type\s+([A-Za-z_][A-Za-z0-9_]*)" hdr)
          (let [[_ nm] (re-find #"^type\s+([A-Za-z_][A-Za-z0-9_]*)" hdr)]
            [:type nm])
          (str/starts-with? hdr "package ")
          [:package hdr]
          (str/starts-with? hdr "import ")
          [:import hdr]
          :else nil)

        :py
        (cond
          (re-find #"^(?:async\s+)?def\s+([A-Za-z_][A-Za-z0-9_]*)" hdr)
          (let [[_ nm] (re-find #"^(?:async\s+)?def\s+([A-Za-z_][A-Za-z0-9_]*)" hdr)]
            [:def nm])
          (re-find #"^class\s+([A-Za-z_][A-Za-z0-9_]*)" hdr)
          (let [[_ nm] (re-find #"^class\s+([A-Za-z_][A-Za-z0-9_]*)" hdr)]
            [:class nm])
          (re-find #"^([A-Za-z_][A-Za-z0-9_]*)\s*=" hdr)
          (let [[_ nm] (re-find #"^([A-Za-z_][A-Za-z0-9_]*)\s*=" hdr)]
            [:assign nm])
          (or (str/starts-with? hdr "import ") (str/starts-with? hdr "from "))
          [:import hdr]
          :else nil)

        (:c :cpp :java)
        (cond
          (re-find #"\b(?:class|struct|enum|interface)\s+([A-Za-z_][A-Za-z0-9_]*)" hdr)
          (let [[_ nm] (re-find #"\b(?:class|struct|enum|interface)\s+([A-Za-z_][A-Za-z0-9_]*)" hdr)]
            [:type nm])
          (re-find #"([A-Za-z_][A-Za-z0-9_]*)\s*\([^;]*\)\s*\{" hdr)
          (let [[_ nm] (re-find #"([A-Za-z_][A-Za-z0-9_]*)\s*\([^;]*\)\s*\{" hdr)]
            [:fn nm])
          (str/starts-with? hdr "#include")
          [:include hdr]
          :else nil)

        nil)
      [:anon idx])))

;; ── Optional Native Tree-sitter AST Extractor (Enchant 0.79+ `ec.ts/*`) ─────

(def ^:private ts-cache (atom {:checked? false :available? false :grammars {}}))

(def ^:private TS-GRAMMAR-INFO
  {:ts   {:gram "typescript" :sym "tree_sitter_typescript"}
   :js   {:gram "javascript" :sym "tree_sitter_javascript"}
   :rs   {:gram "rust"       :sym "tree_sitter_rust"}
   :py   {:gram "python"     :sym "tree_sitter_python"}
   :go   {:gram "go"         :sym "tree_sitter_go"}
   :c    {:gram "c"          :sym "tree_sitter_c"}
   :cpp  {:gram "cpp"        :sym "tree_sitter_cpp"}
   :java {:gram "java"       :sym "tree_sitter_java"}})

(defn- first-existing [paths]
  (first (filter #(and (string? %) (ec.io.files/file? %)) paths)))

(defn- ensure-ts-grammar [lang]
  (let [st @ts-cache]
    (when-not (:checked? st)
      (let [ok? (try
                  (let [glob-dirs (try (ec.io.files/glob "/nix/store/*-tree-sitter-*-lib") (catch _ []))
                        cands (concat ["/usr/lib/libtree-sitter.so.0" "/usr/lib/libtree-sitter.so"
                                       "/usr/lib/x86_64-linux-gnu/libtree-sitter.so.0"]
                                      (mapcat (fn [d] [(str d "/lib/libtree-sitter.so.0")
                                                       (str d "/lib/libtree-sitter.so")])
                                              glob-dirs))
                        lib-p (first-existing cands)
                        res (when lib-p (ec.ts/load-lib! lib-p))]
                    (boolean (and (map? res) (:ok res))))
                  (catch _ false))]
        (swap! ts-cache assoc :checked? true :available? ok?)))
    (when (:available? @ts-cache)
      (if (contains? (:grammars @ts-cache) lang)
        (get-in @ts-cache [:grammars lang])
        (let [info (get TS-GRAMMAR-INFO lang)
              loaded (when info
                       (try
                         (let [dirs (try (ec.io.files/glob (str "/nix/store/*-tree-sitter-" (:gram info) "-*")) (catch _ []))
                               so-p (first-existing (mapcat (fn [d] [(str d "/parser")
                                                                     (str d "/lib/libtree-sitter-" (:gram info) ".so")])
                                                            dirs))
                               res (when so-p (ec.ts/load-grammar! (:gram info) so-p (:sym info)))]
                           (when (and (map? res) (:ok res))
                             (:gram info)))
                         (catch _ nil)))]
          (swap! ts-cache assoc-in [:grammars lang] loaded)
          loaded)))))

(def ^:private TS-TRIVIA-TYPES
  #{"comment" "line_comment" "block_comment" "doc_comment" "shebang"})

(defn- try-treesitter-forms
  "Extract exact top-level declaration spans using Enchant's native `ec.ts/*` Tree-sitter
   engine when available on this host. Leading comments stay attached to the following
   declaration as `:leading` trivia. Returns nil cleanly if unavailable or parse errors occur."
  [lang src]
  (when-let [gram (ensure-ts-grammar lang)]
    (try
      (let [parsed (ec.ts/parse gram src)]
        (when (and (map? parsed) (:ok parsed) (not (:has-error? parsed)))
          (let [nodes (or (:nodes parsed) [])
                root (when (seq nodes) (nth nodes 0))
                child-ids (or (:children root) [])
                decl-nodes (vec (remove #(contains? TS-TRIVIA-TYPES (:type %))
                                        (mapv #(nth nodes %) child-ids)))
                n (count src)]
            (when (seq decl-nodes)
              (loop [cs decl-nodes prev 0 idx 0 forms []]
                (if (empty? cs)
                  {:forms forms
                   :trailing (if (< prev n) (subs src prev n) "")
                   :engine :tree-sitter}
                  (let [ch (first cs)
                        s (max prev (or (:start ch) prev))
                        e (min n (or (:end ch) s))
                        leading (subs src prev s)
                        txt (subs src s e)
                        [k nm] (classify-declaration lang txt idx)]
                    (recur (rest cs) e (inc idx)
                           (conj forms {:key [k nm] :kind k :name (str nm)
                                        :leading leading :text txt :full (str leading txt)})))))))))
      (catch _ nil))))

;; ── Pure-Enchant Brace-Block Structural Parser (TS, JS, Rust, Go, C/C++, Java)

(defn- skip-brace-string [s i n quote-ch]
  (loop [j (inc i)]
    (cond
      (>= j n) n
      (= (subs s j (inc j)) "\\") (recur (+ j 2))
      (= (subs s j (inc j)) quote-ch) (inc j)
      :else (recur (inc j)))))

(defn- skip-line-comment [s i n]
  (loop [j i]
    (if (or (>= j n) (= (subs s j (inc j)) "\n"))
      (min n (inc j))
      (recur (inc j)))))

(defn- skip-block-comment [s i n]
  (loop [j (+ i 2)]
    (cond
      (>= j n) n
      (and (< (inc j) n) (= (subs s j (+ j 2)) "*/")) (+ j 2)
      :else (recur (inc j)))))

(defn- parse-brace-forms
  "Split brace-delimited source (`:ts`, `:js`, `:rs`, `:go`, `:c`, `:cpp`, `:java`)
   into keyed top-level declarations, preserving exact leading whitespace/comments."
  [lang src]
  (let [s (or src "")
        n (count s)]
    (loop [i 0 forms [] idx 0]
      ;; Consume leading whitespace & standalone comments before declaration start
      (let [start
            (loop [j i]
              (if (>= j n)
                n
                (let [ch (subs s j (inc j))]
                  (cond
                    (or (= ch " ") (= ch "\t") (= ch "\n") (= ch "\r")) (recur (inc j))
                    (and (< (inc j) n) (= (subs s j (+ j 2)) "//")) (recur (skip-line-comment s j n))
                    (and (< (inc j) n) (= (subs s j (+ j 2)) "/*")) (recur (skip-block-comment s j n))
                    :else j))))]
        (if (>= start n)
          {:forms forms :trailing (subs s i n) :engine :structural}
          ;; Scan to end of this top-level declaration:
          ;;   - ends at `;` when brace/paren/bracket depth == 0
          ;;   - OR ends at closing `}` returning brace depth from 1 -> 0 (plus optional trailing `;`)
          ;;   - OR ends at newline for `#include` / `package` / single-line Go/TS statements when depth == 0
          (let [line-oriented? (or (= lang :go)
                                   (= (subs s start (min n (+ start 8))) "#include")
                                   (= (subs s start (min n (+ start 7))) "#define")
                                   (= (subs s start (min n (+ start 7))) "#pragma"))
                end
                (loop [j start brace 0 paren 0 brk 0 saw-brace? false]
                  (if (>= j n)
                    n
                    (let [ch (subs s j (inc j))]
                      (cond
                        (and (< (inc j) n) (= (subs s j (+ j 2)) "//"))
                        (recur (skip-line-comment s j n) brace paren brk saw-brace?)

                        (and (< (inc j) n) (= (subs s j (+ j 2)) "/*"))
                        (recur (skip-block-comment s j n) brace paren brk saw-brace?)

                        (or (= ch "\"") (= ch "`"))
                        (recur (skip-brace-string s j n ch) brace paren brk saw-brace?)

                        ;; Single-quote string (avoid Rust lifetimes like `'a`!)
                        (and (= ch "'") (not= lang :rs))
                        (recur (skip-brace-string s j n "'") brace paren brk saw-brace?)

                        (= ch "{") (recur (inc j) (inc brace) paren brk true)
                        (= ch "(") (recur (inc j) brace (inc paren) brk saw-brace?)
                        (= ch "[") (recur (inc j) brace paren (inc brk) saw-brace?)
                        (= ch ")") (recur (inc j) brace (max 0 (dec paren)) brk saw-brace?)
                        (= ch "]") (recur (inc j) brace paren (max 0 (dec brk)) saw-brace?)

                        (= ch "}")
                        (let [nb (max 0 (dec brace))]
                          (if (and (zero? nb) (zero? paren) (zero? brk) saw-brace?)
                            ;; Include an immediate trailing `;` (e.g. `export const f = () => {};`)
                            (let [after (inc j)]
                              (if (and (< after n) (= (subs s after (inc after)) ";"))
                                (inc after)
                                after))
                            (recur (inc j) nb paren brk saw-brace?)))

                        (and (= ch ";") (zero? brace) (zero? paren) (zero? brk))
                        (inc j)

                        ;; Go single-line decls / C preprocessor directives end at `\n` when depth == 0
                        (and line-oriented? (= ch "\n") (zero? brace) (zero? paren) (zero? brk) (not saw-brace?))
                        j

                        :else
                        (recur (inc j) brace paren brk saw-brace?)))))
                leading (subs s i start)
                txt (subs s start end)
                [k nm] (classify-declaration lang txt idx)]
            (recur end
                   (conj forms {:key [k nm] :kind k :name (str nm)
                                :leading leading :text txt :full (str leading txt)})
                   (inc idx))))))))

;; ── Pure-Enchant Indent-Block Structural Parser (Python) ────────────────────

(defn- py-line-indent [line]
  (let [n (count line)]
    (loop [i 0]
      (if (and (< i n) (or (= (subs line i (inc i)) " ") (= (subs line i (inc i)) "\t")))
        (recur (inc i))
        i))))

(defn- py-starts-top-block? [line]
  (and (zero? (py-line-indent line))
       (let [t (str/trim line)]
         (and (not (empty? t))
              (not (str/starts-with? t "#"))))))

(defn- count-triple-quotes [line q3]
  (let [n (count line)]
    (loop [i 0 c 0]
      (if (> (+ i 3) n)
        c
        (if (= (subs line i (+ i 3)) q3)
          (recur (+ i 3) (inc c))
          (recur (inc i) c))))))

(defn- parse-python-forms
  "Split Python source into keyed top-level blocks (`def`, `async def`, `class`,
   decorated blocks, imports, top-level assignments), preserving exact leading trivia."
  [src]
  (let [s (or src "")
        lines (str/split s "\n")
        n (count lines)
        ;; Attach `\n` to every line except possibly the last
        raw-lines (mapv (fn [idx]
                          (let [l (nth lines idx)]
                            (if (< idx (dec n)) (str l "\n") l)))
                        (range n))]
    (loop [i 0 forms [] idx 0]
      ;; Collect leading blank/comment lines
      (let [start (loop [j i]
                    (if (>= j n)
                      n
                      (let [t (str/trim (nth lines j))]
                        (if (or (empty? t) (str/starts-with? t "#"))
                          (recur (inc j))
                          j))))]
        (if (>= start n)
          {:forms forms :trailing (apply str (subvec raw-lines i n)) :engine :structural}
          ;; Include leading `@decorator` lines with the following `def`/`class`!
          (let [first-t (str/trim (nth lines start))
                is-block? (or (str/starts-with? first-t "def ")
                              (str/starts-with? first-t "async def ")
                              (str/starts-with? first-t "class ")
                              (str/starts-with? first-t "@"))
                end (if-not is-block?
                      (inc start)
                      (loop [j (inc start) in-q3 nil saw-def? (not (str/starts-with? first-t "@"))]
                        (if (>= j n)
                          n
                          (let [l (nth lines j)
                                t (str/trim l)
                                q-next (cond
                                         in-q3 (if (odd? (count-triple-quotes l in-q3)) nil in-q3)
                                         (odd? (count-triple-quotes l "\"\"\"")) "\"\"\""
                                         (odd? (count-triple-quotes l "'''")) "'''"
                                         :else nil)]
                            (cond
                              (or in-q3 q-next) (recur (inc j) q-next saw-def?)
                              (empty? t) (recur (inc j) nil saw-def?)
                              (and (not saw-def?) (or (str/starts-with? t "@")
                                                      (str/starts-with? t "def ")
                                                      (str/starts-with? t "async def ")
                                                      (str/starts-with? t "class ")))
                              (recur (inc j) nil (not (str/starts-with? t "@")))
                              (pos? (py-line-indent l)) (recur (inc j) nil saw-def?)
                              :else j)))))
                ;; Trim trailing blank lines off the block so they become the NEXT block's leading trivia!
                trimmed-end (loop [e end]
                              (if (and (> e (inc start)) (str/blank? (nth lines (dec e))))
                                (recur (dec e))
                                e))
                leading (apply str (subvec raw-lines i start))
                txt (apply str (subvec raw-lines start trimmed-end))
                [k nm] (classify-declaration :py txt idx)]
            (recur trimmed-end
                   (conj forms {:key [k nm] :kind k :name (str nm)
                                :leading leading :text txt :full (str leading txt)})
                   (inc idx))))))))

;; ── Public Polyglot API ─────────────────────────────────────────────────────

(defn parse-polyglot-forms
  "Parse top-level structural forms for `lang` (`:ts`, `:js`, `:rs`, `:py`, `:go`, `:c`, `:cpp`, `:java`).
   Prefers Enchant's native Tree-sitter engine when available, with zero-dependency structural fallback."
  [lang src]
  (or (try-treesitter-forms lang src)
      (if (= lang :py)
        (parse-python-forms src)
        (parse-brace-forms lang src))))

(defn extract-polyglot-defs
  "Extract `[{:ns lang :name nm :kind k :hash sha256}]` for named top-level declarations
   in `path` / `src` (for Datom `:def/*` indexing, structural `evc diff`, and `evc logic`)."
  [path src]
  (when-let [lang (detect-lang path)]
    (let [{:keys [forms]} (parse-polyglot-forms lang (or src ""))
          ns-name (name lang)]
      (vec (keep (fn [{:keys [kind name text]}]
                   (when (and (not= kind :anon) (not= kind :import) (not= kind :use)
                              (not= kind :include) (not= kind :package)
                              (seq name))
                     {:ns ns-name
                      :name name
                      :kind kind
                      :hash (ec.io.crypto/hex-encode (ec.io.crypto/sha256 text))}))
                 forms)))))
