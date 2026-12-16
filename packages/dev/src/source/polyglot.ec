;; dev.source.polyglot — lossless structural span trees for non-Enchant files.
;;
;; Shares Enchant Edit's exact tree contract (`dev.source.syntax` / `dev.source.org`):
;;   tree: {:src :len :count :nodes :lines :errors :lang :basis}
;;   node: {:id :kind :start :end :parent :children ...}
;;
;; Source text stays ground truth; reading never throws. Every edit produces a
;; pure reversible `dev.source.change` splice vector `[[from to text] ...]` with
;; exact inverse and SHA-256 basis so any TypeScript, Rust, Go, Python, or JSON
;; file can participate in Enchant's basis-checked, transactional editing pipeline.

(ns ^:native dev.source.polyglot
  "Lossless polyglot structural CST reader and reversible splice builder."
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
  "Vector of 0-based codepoint offsets where each line of `src` starts."
  [src]
  (let [n (count src)]
    (loop [i 0 acc [0]]
      (let [nl (str/index-of src "\n" i)]
        (if (nil? nl)
          acc
          (let [nxt (inc nl)]
            (if (<= nxt n) (recur nxt (conj acc nxt)) acc)))))))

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

(defn- hash-comment-lang? [lang]
  (contains? #{:python :yaml :toml} lang))

(defn- scan-string-end [src n pos quote-ch]
  (loop [i (inc pos)]
    (if (>= i n)
      n
      (let [c (ch/slice src i (inc i))]
        (cond
          (= c "\\") (recur (+ i 2))
          (= c quote-ch) (inc i)
          :else (recur (inc i)))))))

(defn- scan-line-end [src n pos]
  (let [nl (str/index-of src "\n" pos)]
    (if nl nl n)))

(defn- scan-block-comment-end [src n pos]
  (let [close (str/index-of src "*/" (+ pos 2))]
    (if close (+ close 2) n)))

(def ^:private brace-openers {"{" [:brace "}"] "[" [:bracket "]"] "(" [:paren ")"]})
(def ^:private brace-closers #{"}" "]" ")"})

(defn- scan-brace-tree
  "Single-pass lossless delimiter tree ignoring strings and comments."
  [src lang lines]
  (let [n (count src)
        hash-c? (hash-comment-lang? lang)
        root {:id 0 :kind :root :start 0 :end n :parent nil :children [] :line 1}]
    (loop [i 0
           nodes {0 root}
           next-id 1
           stack [{:id 0 :closer nil}]
           errors []]
      (if (>= i n)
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
           :errors final-errs :lang lang :basis (basis src)})
        (let [c (ch/slice src i (inc i))
              c2 (when (< (inc i) n) (ch/slice src i (+ i 2)))
              top (first stack)]
          (cond
            (or (= c "\"") (= c "'") (= c "`"))
            (recur (scan-string-end src n i c) nodes next-id stack errors)

            (and (not= lang :json) (= c2 "//"))
            (recur (scan-line-end src n (+ i 2)) nodes next-id stack errors)

            (and (not= lang :json) (= c2 "/*"))
            (recur (scan-block-comment-end src n i) nodes next-id stack errors)

            (and hash-c? (= c "#"))
            (recur (scan-line-end src n (inc i)) nodes next-id stack errors)

            (contains? brace-openers c)
            (let [[kind closer] (get brace-openers c)
                  pid (:id top)
                  nd {:id next-id :kind kind :start i :open-end (inc i) :end n
                      :close-start nil :parent pid :children [] :line (offset->line lines i)}
                  ns2 (-> nodes
                          (assoc next-id nd)
                          (update-in [pid :children] conj next-id))]
              (recur (inc i) ns2 (inc next-id) (cons {:id next-id :closer closer} stack) errors))

            (contains? brace-closers c)
            (if (= c (:closer top))
              (let [fid (:id top)
                    ns2 (update nodes fid assoc :close-start i :end (inc i))]
                (recur (inc i) ns2 next-id (rest stack) errors))
              (let [pid (:id top)
                    err-nd {:id next-id :kind :error :start i :end (inc i) :parent pid
                            :children [] :error :unmatched :line (offset->line lines i)}
                    ns2 (-> nodes
                            (assoc next-id err-nd)
                            (update-in [pid :children] conj next-id))]
                (recur (inc i) ns2 (inc next-id) stack
                       (conj errors {:id next-id :kind :error :error :unmatched :start i}))))

            :else
            (recur (inc i) nodes next-id stack errors)))))))

(defn- decl-regex [lang]
  (case lang
    (:ts :js) #"(?m)^([ \t]*)(?:export\s+)?(?:default\s+)?(?:async\s+)?(function\*?|class|interface|type|enum|const|let)\s+([A-Za-z_$][A-Za-z0-9_$]*)"
    :rust     #"(?m)^([ \t]*)(?:pub(?:\([^)]*\))?\s+)?(?:async\s+)?(?:unsafe\s+)?(fn|struct|enum|trait|impl|type|mod|const)\s+([A-Za-z_][A-Za-z0-9_]*)"
    :go       #"(?m)^([ \t]*)(func|type|var|const)\s+(?:\([^)]*\)\s*)?([A-Za-z_][A-Za-z0-9_]*)"
    :python   #"(?m)^([ \t]*)(?:async\s+)?(def|class)\s+([A-Za-z_][A-Za-z0-9_]*)"
    nil))

(defn- indent-block-end [src lines line-idx base-indent]
  (let [total (count lines)
        n (count src)]
    (loop [li (inc line-idx) last-nonblank-end (if (< (inc line-idx) total) (dec (nth lines (inc line-idx))) n)]
      (if (>= li total)
        last-nonblank-end
        (let [ls (nth lines li)
              le (if (< (inc li) total) (dec (nth lines (inc li))) n)
              line-txt (ch/slice src ls le)]
          (if (str/blank? line-txt)
            (recur (inc li) last-nonblank-end)
            (let [ind (count (or (re-find #"^[ \t]*" line-txt) ""))]
              (if (<= ind base-indent)
                last-nonblank-end
                (recur (inc li) le)))))))))

(defn- first-brace-after [tree pos max-pos]
  (let [cands (filter (fn [nd]
                        (and (= :brace (:kind nd))
                             (>= (:start nd) pos)
                             (<= (:start nd) max-pos)))
                      (vals (:nodes tree)))]
    (first (sort-by :start cands))))

(defn- extract-json-decls [tree]
  (let [src (:src tree)
        lines (:lines tree)
        root-kids (get-in tree [:nodes 0 :children])
        top-obj (first (filter #(= :brace (:kind (get (:nodes tree) %))) root-kids))]
    (if-not top-obj
      []
      (let [obj (get (:nodes tree) top-obj)
            n (:end obj)]
        (loop [i (inc (:start obj)) acc []]
          (if (>= i (dec n))
            acc
            (let [c (ch/slice src i (inc i))]
              (cond
                (= c "\"")
                (let [ke (scan-string-end src n i "\"")
                      kname (ch/slice src (inc i) (dec ke))
                      colon (str/index-of src ":" ke)]
                  (if (and colon (< colon n))
                    (let [vs (loop [p (inc colon)]
                               (if (and (< p n) (re-matches #"\s" (ch/slice src p (inc p))))
                                 (recur (inc p))
                                 p))
                          child-box (first (filter #(and (= top-obj (:parent %)) (= vs (:start %)))
                                                   (vals (:nodes tree))))
                          ve (cond
                               child-box (:end child-box)
                               (and (< vs n) (= "\"" (ch/slice src vs (inc vs)))) (scan-string-end src n vs "\"")
                               :else (loop [p vs]
                                       (if (or (>= p (dec n))
                                               (contains? #{"," "}" "\n"} (ch/slice src p (inc p))))
                                         p
                                         (recur (inc p)))))]
                      (recur (max (inc vs) ve)
                             (conj acc {:kind :json-entry :name kname :start i :end ve
                                        :line (offset->line lines i)})))
                    (recur ke acc)))

                (contains? brace-openers c)
                (let [box (first (filter #(= i (:start %)) (vals (:nodes tree))))]
                  (recur (if box (:end box) (inc i)) acc))

                :else
                (recur (inc i) acc)))))))))

(defn- extract-decls [tree]
  (let [lang (:lang tree)
        src (:src tree)
        lines (:lines tree)]
    (cond
      (= lang :json) (extract-json-decls tree)
      (nil? (decl-regex lang)) []
      :else
      (let [re (decl-regex lang)
            total-lines (count lines)
            n (count src)]
        (vec
         (keep-indexed
          (fn [li ls]
            (let [le (if (< (inc li) total-lines) (dec (nth lines (inc li))) n)
                  line-txt (ch/slice src ls le)]
              (when-let [m (re-find re line-txt)]
                (let [indent-str (nth m 1)
                      kw-kind (nth m 2)
                      sym-name (nth m 3)
                      local-var? (and (> (count indent-str) 0)
                                      (contains? #{"const" "let" "var"} kw-kind))]
                  (when-not local-var?
                    (let [start (+ ls (count indent-str))
                          end-pos
                          (if (= lang :python)
                            (indent-block-end src lines li (count indent-str))
                            (if-let [brace (first-brace-after tree start (min n (+ le 240)))]
                              (:end brace)
                              le))]
                      {:kind (keyword kw-kind) :name sym-name :start start :end end-pos
                       :line (inc li)}))))))
          lines))))))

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
                :start (:start nd)
                :end (:end nd)}))
           (sort-by :start (vals (:nodes tree)))))))

(defn read-tree
  "Read `src` for `lang-or-path` into Enchant Edit's lossless span-tree shape."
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
