;; dev.source.polyglot — O(N) lossless structural span trees for non-Enchant files.
;;
;; Shares Enchant Edit's exact tree contract (`dev.source.syntax` / `dev.source.org`):
;;   tree: {:src :len :count :nodes :lines :errors :lang :basis}
;;   node: {:id :kind :start :end :parent :children ...}
;;
;; Uses single-pass linear `re-seq` tokenization (same strategy as `dev.source.syntax`)
;; covering TS/JS regex & template literals, Python triple-quoted docstrings, Rust
;; lifetimes & raw strings, comments, and JSON — so reading never throws and scales
;; linearly to multi-thousand-line open-source files in milliseconds.

(ns ^:native dev.source.polyglot
  "Lossless O(N) polyglot structural CST reader and reversible splice builder."
  (:require [clojure.string :as str]
            [dev.source.change :as ch]
            [dev.source.org :as org]
            [dev.source.syntax :as sx]))

(defn basis
  "SHA-256 content basis for `src`."
  [src]
  (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (str (or src "")))))

(defn detect-lang
  "Infer language keyword from a file path or explicit keyword."
  [path-or-lang]
  (if (keyword? path-or-lang)
    path-or-lang
    (let [p (str/lower-case (str (or path-or-lang "")))]
      (cond
        (or (str/ends-with? p ".ec.org") (str/ends-with? p ".bl.org") (str/ends-with? p ".org")) :org
        (or (str/ends-with? p ".ec") (str/ends-with? p ".bl") (str/ends-with? p ".clj")) :enchant
        (or (str/ends-with? p ".ts") (str/ends-with? p ".tsx") (str/ends-with? p ".mts")) :ts
        (or (str/ends-with? p ".js") (str/ends-with? p ".jsx") (str/ends-with? p ".mjs")) :js
        (str/ends-with? p ".rs") :rust
        (str/ends-with? p ".go") :go
        (str/ends-with? p ".py") :python
        (str/ends-with? p ".json") :json
        (or (str/ends-with? p ".yml") (str/ends-with? p ".yaml")) :yaml
        (str/ends-with? p ".toml") :toml
        (str/ends-with? p ".css") :css
        (str/ends-with? p ".sql") :sql
        :else :text))))

(defn line-starts
  "O(N) vector of 0-based codepoint offsets where each line of `src` starts."
  [src]
  (sx/line-starts src))

(defn offset->line
  "1-based line number for 0-based codepoint offset `pos`."
  [lines pos]
  (loop [lo 0 hi (dec (count lines))]
    (if (>= lo hi)
      (inc lo)
      (let [mid (quot (+ lo hi 1) 2)]
        (if (<= (nth lines mid) pos)
          (recur mid hi)
          (recur lo (dec mid)))))))

(def ^:private brace-openers {"{" [:brace "}"] "[" [:bracket "]"] "(" [:paren ")"]})
(def ^:private brace-closers #{"}" "]" ")"})

(def ^:private ts-token-re
  #"(?:(?://[^\n]*)|(?:/\*[\s\S]*?\*/)|(?:[=(\[,:;!?&|{}\n][ \t]*/(?:\\[^\n]|\[(?:\\[^\n]|[^\]\n])*\]|[^/*\\\n])(?:\\[^\n]|\[(?:\\[^\n]|[^\]\n])*\]|[^/\\\n])*/[a-z]*)|(?:\"(?:\\[\s\S]|[^\"\\])*\")|(?:'(?:\\[\s\S]|[^'\\])*')|(?:`(?:\\[\s\S]|[^`\\])*`)|(?:[\{\}\[\]\(\)])|(?:[^/\"'`\{\}\[\]\(\)=,:;!?&|\n]+)|(?:[\s\S]))")

(def ^:private py-token-re
  #"(?:(?:\"\"\"[\s\S]*?\"\"\")|(?:'''[\s\S]*?''')|(?:\"(?:\\[\s\S]|[^\"\\])*\")|(?:'(?:\\[\s\S]|[^'\\])*')|(?:#[^\n]*)|(?:[\{\}\[\]\(\)])|(?:[^\"'#\{\}\[\]\(\)]+)|(?:[\s\S]))")

(def ^:private rust-token-re
  #"(?:(?://[^\n]*)|(?:/\*[\s\S]*?\*/)|(?:r##\"[\s\S]*?\"##)|(?:r#\"[\s\S]*?\"#)|(?:r\"[^\"]*\")|(?:\"(?:\\[\s\S]|[^\"\\])*\")|(?:'(?:\\(?:x[0-9a-fA-F]{2}|u\{[0-9a-fA-F_]+\}|[\s\S])|[^'\\\n])')|(?:'[_a-zA-Z][_a-zA-Z0-9]*)|(?:[\{\}\[\]\(\)])|(?:[^/\"'r\{\}\[\]\(\)]+)|(?:[\s\S]))")

(def ^:private json-token-re
  #"(?:(?:\"(?:\\[\s\S]|[^\"\\])*\")|(?:[\{\}\[\]\(\)])|(?:[^\"\{\}\[\]\(\)]+)|(?:[\s\S]))")

(def ^:private generic-token-re
  #"(?:(?://[^\n]*)|(?:/\*[\s\S]*?\*/)|(?:\"(?:\\[\s\S]|[^\"\\])*\")|(?:'(?:\\[\s\S]|[^'\\])*')|(?:`(?:\\[\s\S]|[^`\\])*`)|(?:[\{\}\[\]\(\)])|(?:[^/\"'`\{\}\[\]\(\)]+)|(?:[\s\S]))")

(defn- token-re-for [lang]
  (case lang
    (:ts :js) ts-token-re
    :python   py-token-re
    :rust     rust-token-re
    :json     json-token-re
    generic-token-re))

(defn- handle-delim [c pos n lines nodes next-id stack errors braces]
  (cond
    (contains? brace-openers c)
    (let [[kind closer] (get brace-openers c)
          pid (:id (first stack))
          nd {:id next-id :kind kind :start pos :open-end (inc pos) :end n
              :close-start nil :parent pid :children [] :line (offset->line lines pos)}
          ns2 (-> nodes
                  (assoc next-id nd)
                  (update-in [pid :children] conj next-id))
          br2 (if (= kind :brace) (conj braces next-id) braces)]
      [ns2 (inc next-id) (cons {:id next-id :closer closer} stack) errors br2])

    (contains? brace-closers c)
    (let [top (first stack)]
      (if (= c (:closer top))
        (let [fid (:id top)
              ns2 (update nodes fid assoc :close-start pos :end (inc pos))]
          [ns2 next-id (rest stack) errors braces])
        (let [pid (:id top)
              err-nd {:id next-id :kind :error :start pos :end (inc pos) :parent pid
                      :children [] :error :unmatched :line (offset->line lines pos)}
              ns2 (-> nodes
                      (assoc next-id err-nd)
                      (update-in [pid :children] conj next-id))]
          [ns2 (inc next-id) stack
           (conj errors {:id next-id :kind :error :error :unmatched :start pos})
           braces])))

    :else
    [nodes next-id stack errors braces]))

(defn- scan-brace-tree
  "O(N) single-pass lossless delimiter tree ignoring strings, regexes, and comments."
  [src lang lines]
  (let [n (count src)
        root {:id 0 :kind :root :start 0 :end n :parent nil :children [] :line 1}
        toks (re-seq (token-re-for lang) src)
        ts-like? (contains? #{:ts :js} lang)]
    (loop [xs toks
           pos 0
           nodes {0 root}
           next-id 1
           stack [{:id 0 :closer nil}]
           errors []
           braces []]
      (if (empty? xs)
        (let [[final-nodes final-errs]
              (reduce (fn [[ns es] frame]
                        (if (= 0 (:id frame))
                          [ns es]
                          [(assoc-in ns [(:id frame) :error] :unclosed)
                           (conj es {:id (:id frame) :kind (get-in ns [(:id frame) :kind])
                                     :error :unclosed :start (get-in ns [(:id frame) :start])})]))
                      [nodes errors]
                      (butlast stack))]
          {:src src :len n :count next-id :nodes final-nodes :lines lines
           :errors final-errs :brace-ids braces :lang lang :basis (basis src)})
        (let [tok (first xs)
              tlen (count tok)
              next-pos (+ pos tlen)]
          (cond
            (= tlen 1)
            (if (or (contains? brace-openers tok) (contains? brace-closers tok))
              (let [[ns2 nid2 st2 es2 br2] (handle-delim tok pos n lines nodes next-id stack errors braces)]
                (recur (rest xs) next-pos ns2 nid2 st2 es2 br2))
              (recur (rest xs) next-pos nodes next-id stack errors braces))

            ;; TS/JS regex token that absorbed a leading delimiter like `(/.../` or `{/.../`
            (and ts-like? (> tlen 2)
                 (let [c0 (subs tok 0 1)]
                   (or (contains? brace-openers c0) (contains? brace-closers c0))))
            (let [c0 (subs tok 0 1)
                  [ns2 nid2 st2 es2 br2] (handle-delim c0 pos n lines nodes next-id stack errors braces)]
              (recur (rest xs) next-pos ns2 nid2 st2 es2 br2))

            :else
            (recur (rest xs) next-pos nodes next-id stack errors braces)))))))

(defn- decl-regex [lang]
  (case lang
    (:ts :js) #"(?m)^([ \t]*)(?:export\s+)?(?:default\s+)?(?:declare\s+)?(?:abstract\s+)?(?:async\s+)?(function\*?|class|interface|type|enum|const|let)\s+([A-Za-z_$][A-Za-z0-9_$]*)"
    :rust     #"(?m)^([ \t]*)(?:pub(?:\([^)]*\))?\s+)?(?:async\s+)?(?:unsafe\s+)?(?:const\s+)?(fn|struct|enum|trait|impl|type|mod|const)\s+([A-Za-z_][A-Za-z0-9_]*)"
    :go       #"(?m)^([ \t]*)(func|type|var|const)\s+(?:\([^)]*\)\s*)?([A-Za-z_][A-Za-z0-9_]*)"
    :python   #"(?m)^([ \t]*)(?:async\s+)?(def|class)\s+([A-Za-z_][A-Za-z0-9_]*)"
    nil))

(defn- indent-block-end [line-vec lines line-idx base-indent]
  (let [total (count line-vec)]
    (loop [li (inc line-idx)
           last-nonblank-end (+ (nth lines line-idx) (count (nth line-vec line-idx)))]
      (if (>= li total)
        last-nonblank-end
        (let [line-txt (nth line-vec li)
              ls (nth lines li)]
          (if (str/blank? line-txt)
            (recur (inc li) last-nonblank-end)
            (let [ind (count (or (re-find #"^[ \t]*" line-txt) ""))]
              (if (<= ind base-indent)
                last-nonblank-end
                (recur (inc li) (+ ls (count line-txt)))))))))))

(defn- first-brace-after
  "Binary-search sorted `:brace-ids` in O(log B) for the first `{...}` starting in [pos, max-pos]."
  [tree pos max-pos]
  (let [bids (:brace-ids tree)
        nodes (:nodes tree)
        cnt (count bids)]
    (when (pos? cnt)
      (loop [lo 0 hi (dec cnt) ans nil]
        (if (> lo hi)
          ans
          (let [mid (quot (+ lo hi) 2)
                nd (get nodes (nth bids mid))
                s (:start nd)]
            (cond
              (< s pos) (recur (inc mid) hi ans)
              (<= s max-pos) (recur lo (dec mid) nd)
              :else (recur lo (dec mid) ans))))))))

(defn- extract-json-decls [tree]
  (let [src (:src tree)
        lines (:lines tree)
        root-kids (get-in tree [:nodes 0 :children])
        top-obj (first (filter #(= :brace (:kind (get (:nodes tree) %))) root-kids))]
    (if-not top-obj
      []
      (let [obj (get (:nodes tree) top-obj)
            child-by-start (into {} (keep (fn [cid]
                                            (let [c (get (:nodes tree) cid)]
                                              [(:start c) c]))
                                          (:children obj)))
            body (ch/slice src (inc (:start obj)) (dec (:end obj)))
            base-off (inc (:start obj))
            toks (re-seq json-token-re body)]
        (loop [xs toks off base-off depth 0 acc []]
          (if (empty? xs)
            acc
            (let [tok (first xs)
                  tlen (count tok)]
              (cond
                (or (= tok "{") (= tok "["))
                (recur (rest xs) (+ off tlen) (inc depth) acc)
                (or (= tok "}") (= tok "]"))
                (recur (rest xs) (+ off tlen) (max 0 (dec depth)) acc)
                (and (= depth 0) (str/starts-with? tok "\"") (> tlen 1))
                (let [kname (subs tok 1 (dec tlen))
                      ;; Look ahead for `: <value>` in remaining tokens
                      after-key (rest xs)
                      colon-skip (loop [ys after-key p (+ off tlen)]
                                   (if (empty? ys)
                                     nil
                                     (let [y (first ys) yl (count y)]
                                       (if (str/includes? y ":")
                                         (let [ci (str/index-of y ":")
                                               rem-s (subs y (inc ci))
                                               trimmed (str/triml rem-s)
                                               val-off (+ p ci 1 (- (count rem-s) (count trimmed)))]
                                           (if (seq trimmed)
                                             {:ys (cons trimmed (rest ys)) :off val-off}
                                             {:ys (rest ys) :off (+ p yl)}))
                                         (if (str/blank? y)
                                           (recur (rest ys) (+ p yl))
                                           nil)))))]
                  (if-not colon-skip
                    (recur (rest xs) (+ off tlen) depth acc)
                    (let [vs (:off colon-skip)
                          box (get child-by-start vs)
                          ve (if box
                               (:end box)
                               (let [vtok (first (:ys colon-skip))]
                                 (if (and vtok (str/starts-with? vtok "\""))
                                   (+ vs (count vtok))
                                   (let [raw (or vtok "")
                                         cut (or (str/index-of raw ",") (str/index-of raw "\n") (count raw))]
                                     (+ vs (count (str/trimr (subs raw 0 cut))))))))]
                      (recur (rest xs) (+ off tlen) depth
                             (conj acc {:kind :json-entry :name kname :start off :end ve
                                        :line (offset->line lines off)})))))
                :else
                (recur (rest xs) (+ off tlen) depth acc)))))))))

(defn- extract-decls [tree]
  (let [lang (:lang tree)
        src (:src tree)
        lines (:lines tree)]
    (cond
      (= lang :json) (extract-json-decls tree)
      (nil? (decl-regex lang)) []
      :else
      (let [re (decl-regex lang)
            line-vec (vec (str/split-lines src))
            n (count src)]
        (vec
         (keep-indexed
          (fn [li line-txt]
            (when-let [m (re-find re line-txt)]
              (let [ls (nth lines li)
                    le (+ ls (count line-txt))
                    indent-str (nth m 1)
                    kw-kind (nth m 2)
                    sym-name (nth m 3)
                    local-var? (and (> (count indent-str) 0)
                                    (contains? #{"const" "let" "var"} kw-kind))]
                (when-not local-var?
                  (let [start (+ ls (count indent-str))
                        end-pos
                        (if (= lang :python)
                          (indent-block-end line-vec lines li (count indent-str))
                          (if-let [brace (first-brace-after tree start (min n (+ le 240)))]
                            (:end brace)
                            le))]
                    {:kind (keyword kw-kind) :name sym-name :start start :end end-pos
                     :line (inc li)})))))
          line-vec))))))

(defn- attach-decls [tree]
  (let [decls (extract-decls tree)]
    (reduce (fn [t d]
              (let [id (:count t)
                    nd (assoc d :id id :parent 0 :children [])]
                (-> t
                    (assoc :count (inc id))
                    (assoc-in [:nodes id] nd)
                    (update-in [:nodes 0 :children] conj id))))
            (assoc tree :decls [])
            decls)))

(defn- enchant-outline [tree]
  (let [src (:src tree)
        lines (:lines tree)]
    (vec
     (keep (fn [fid]
             (let [nd (sx/node tree fid)
                   head (sx/head-text tree fid)]
               (when (and (= :list (:kind nd))
                          (contains? #{"defn" "defn-" "def" "defmacro" "defprotocol" "defrecord" "ns"} head))
                 (let [fs (sx/forms tree fid)
                       nm-nd (when (> (count fs) 1) (sx/node tree (nth fs 1)))
                       nm (when nm-nd (ch/slice src (:start nm-nd) (:end nm-nd)))]
                   {:id fid :kind (keyword head) :name (or nm head)
                    :line (offset->line lines (:start nd))
                    :start (:start nd) :end (:end nd)}))))
           (sx/forms tree 0)))))

(defn- org-outline [tree]
  (let [lines (:lines tree)]
    (vec
     (keep (fn [nd]
             (when (contains? #{:section :block} (:kind nd))
               {:id (:id nd)
                :kind (:kind nd)
                :name (or (:title nd) (:lang nd) (name (:kind nd)))
                :line (offset->line lines (:start nd))
                :start (:start nd) :end (:end nd)}))
           (sort-by :start (vals (:nodes tree)))))))

(defn read-tree
  "Read `src` for `lang-or-path` into Enchant Edit's lossless span-tree shape in O(N)."
  [src lang-or-path]
  (let [s (str (or src ""))
        lang (detect-lang lang-or-path)]
    (case lang
      :enchant (assoc (sx/read-tree s) :lang :enchant :basis (basis s))
      :org     (assoc (org/read-tree s) :lang :org :basis (basis s))
      (let [lines (line-starts s)
            base (scan-brace-tree s lang lines)]
        (attach-decls base)))))

(defn balanced?
  "True when `tree` has zero structural delimiter errors."
  [tree]
  (empty? (:errors tree)))

(defn outline
  "Concise structural outline of declarations/sections in `tree`."
  [tree]
  (case (:lang tree)
    :enchant (enchant-outline tree)
    :org     (org-outline tree)
    (vec
     (keep (fn [nd]
             (when (:name nd)
               {:id (:id nd) :kind (:kind nd) :name (:name nd)
                :line (:line nd) :start (:start nd) :end (:end nd)}))
           (sort-by :start (vals (:nodes tree)))))))

(defn find-node
  "Find a structural node in `tree` by integer `:id` or declaration `:name`."
  [tree target]
  (cond
    (int? target) (get (:nodes tree) target)
    (string? target) (first (filter #(= target (:name %)) (outline tree)))
    :else nil))

(defn replace-node-change
  "Build a pure, reversible `dev.source.change` replacing `target` (node id or name)
   with `new-text`. Verifies roundtrip invertibility before returning."
  [tree target new-text]
  (let [nd (find-node tree target)]
    (if-not nd
      {:error :node-not-found :target target}
      (let [src (:src tree)
            change [[(:start nd) (:end nd) (str new-text)]]
            after (ch/apply-change src change)
            inv (ch/invert src change)
            roundtrip? (= src (ch/apply-change after inv))
            after-tree (read-tree after (:lang tree))]
        (if-not roundtrip?
          {:error :roundtrip-failed :target target}
          {:node nd
           :basis (:basis tree)
           :after-basis (basis after)
           :change change
           :inverse inv
           :after after
           :balanced? (balanced? after-tree)
           :errors (:errors after-tree)})))))
