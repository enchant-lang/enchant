;; dev.source.polyglot — Thin Enchant Edit Adapter over Tree-sitter, Syntax, and Org.
;;
;; Shares Enchant Edit's exact lossless span-tree contract:
;;   tree: {:src :len :count :nodes :lines :errors :imports :calls :lang :engine :basis}
;;   node: {:id :kind :name :qname :start :end :line :parent :children ...}
;;
;; Delegates Enchant to `dev.source.syntax`, Org to `dev.source.org`, and every
;; other language to pure-Enchant `dev.source.treesitter` (S-expression TSQuery).

(ns ^:native dev.source.polyglot
  "Lossless polyglot AST adapter (Tree-sitter / Syntax / Org) and reversible splice builder."
  (:require [clojure.string :as str]
            [dev.source.change :as ch]
            [dev.source.org :as org]
            [dev.source.syntax :as sx]
            [dev.source.treesitter :as ts]))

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
        :else (or (ts/detect-ext-lang p) :text)))))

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
                   {:id fid :kind (keyword head) :name (or nm head) :qname (or nm head)
                    :line (offset->line lines (:start nd))
                    :start (:start nd) :end (:end nd)}))))
           (sx/forms tree 0)))))

(defn- org-outline [tree]
  (let [lines (:lines tree)]
    (vec
     (keep (fn [nd]
             (when (contains? #{:section :block} (:kind nd))
               (let [nm (or (:title nd) (:lang nd) (name (:kind nd)))]
                 {:id (:id nd) :kind (:kind nd) :name nm :qname nm
                  :line (offset->line lines (:start nd))
                  :start (:start nd) :end (:end nd)})))
           (sort-by :start (vals (:nodes tree)))))))

(defn- ts-outline->tree [src lang tso]
  (let [n (count src)
        decls (vec (or (:decls tso) []))
        root {:id 0 :kind :root :start 0 :end n :parent nil :children (mapv :id decls) :line 1}
        nodes (reduce (fn [m d] (assoc m (:id d) (assoc d :parent 0 :children [])))
                      {0 root}
                      decls)]
    {:src src :len n :count (inc (count decls)) :nodes nodes :lines (line-starts src)
     :errors (vec (or (:errors tso) [])) :imports (vec (or (:imports tso) []))
     :calls (vec (or (:calls tso) [])) :lang lang :engine :tree-sitter :basis (basis src)}))

(defn read-tree
  "Read `src` for `lang-or-path` into Enchant Edit's lossless span-tree shape
   via `dev.source.syntax`, `dev.source.org`, or `dev.source.treesitter`."
  ([src lang-or-path] (read-tree src lang-or-path {}))
  ([src lang-or-path opts]
   (let [s (str (or src ""))
         lang (detect-lang lang-or-path)]
     (case lang
       :enchant (assoc (sx/read-tree s) :lang :enchant :engine :enchant :imports [] :calls [] :basis (basis s))
       :org     (assoc (org/read-tree s) :lang :org :engine :org :imports [] :calls [] :basis (basis s))
       (if-let [tso (ts/outline lang s opts)]
         (ts-outline->tree s lang tso)
         (let [n (count s)]
           {:src s :len n :count 1
            :nodes {0 {:id 0 :kind :root :start 0 :end n :parent nil :children [] :line 1}}
            :lines (line-starts s) :errors [] :imports [] :calls []
            :lang lang :engine :text :basis (basis s)}))))))

(defn ts-query
  "Execute a Tree-sitter S-expression query on `tree`."
  ([tree scm-query] (ts-query tree scm-query {}))
  ([tree scm-query opts]
   (ts/query (:lang tree) (:src tree) scm-query opts)))

(defn parse-ast
  "Return the named Tree-sitter AST for `tree`."
  ([tree] (parse-ast tree {}))
  ([tree opts]
   (ts/parse (:lang tree) (:src tree) opts)))

(defn balanced?
  "True when `tree` has zero syntax/delimiter errors."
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
               (cond-> {:id (:id nd) :kind (:kind nd) :name (:name nd)
                        :qname (or (:qname nd) (:name nd))
                        :line (:line nd) :start (:start nd) :end (:end nd)}
                 (:end-line nd)   (assoc :end-line (:end-line nd))
                 (:body-start nd) (assoc :body-start (:body-start nd))
                 (:body-end nd)   (assoc :body-end (:body-end nd))
                 (:ts-type nd)    (assoc :ts-type (:ts-type nd)))))
           (sort-by :start (vals (:nodes tree)))))))

(defn find-matches
  "Return all structural nodes in `tree` matching `target` (int id, `qname` like
   `Command.__init__`, `kind:name` like `impl:Buffer`, `name:line`, or plain `name`)."
  [tree target]
  (cond
    (int? target)
    (if-let [nd (get (:nodes tree) target)] [nd] [])

    (string? target)
    (let [items (outline tree)
          by-qname (filterv #(= target (:qname %)) items)]
      (if (seq by-qname)
        by-qname
        (let [ci (str/index-of target ":")
              by-colon (when ci
                         (let [lhs (subs target 0 ci)
                               rhs (subs target (inc ci))]
                           (if (re-matches #"\d+" rhs)
                             (let [ln (try (ec.data.json/decode rhs) (catch _ -1))]
                               (filterv #(and (or (= lhs (:name %)) (= lhs (:qname %)))
                                              (= ln (:line %)))
                                        items))
                             (filterv #(and (= lhs (name (:kind %)))
                                            (or (= rhs (:name %)) (= rhs (:qname %))))
                                      items))))]
          (if (seq by-colon)
            by-colon
            (filterv #(= target (:name %)) items)))))

    :else []))

(defn find-node
  "Find a structural node in `tree` by integer `:id`, `qname`, `kind:name`, `name:line`, or `:name`."
  [tree target]
  (first (find-matches tree target)))

(defn edit-node-change
  "Build a pure, reversible `dev.source.change` at `target` with `position`:
   `:replace` (default), `:before`, `:after`, or `:append-inside`.
   Verifies roundtrip invertibility and Tree-sitter syntax validity."
  ([tree target new-text] (edit-node-change tree target new-text :replace))
  ([tree target new-text position]
   (let [nd (find-node tree target)]
     (if-not nd
       {:error :node-not-found :target target}
       (let [src (:src tree)
             txt (str new-text)
             pos-kw (if (keyword? position) position (keyword (str/replace (str (or position "replace")) "_" "-")))
             change
             (case pos-kw
               :replace [[(:start nd) (:end nd) txt]]
               :before  [[(:start nd) (:start nd) (str txt "\n\n")]]
               :after   [[(:end nd) (:end nd) (str "\n\n" txt)]]
               :append-inside
               (let [end-pos (or (:body-end nd) (:end nd))]
                 (if (= :python (:lang tree))
                   [[end-pos end-pos (str "\n\n" txt)]]
                   (let [close-pos (loop [i (dec end-pos)]
                                     (if (<= i (:start nd))
                                       nil
                                       (if (= "}" (subs src i (inc i)))
                                         i
                                         (recur (dec i)))))]
                     (if close-pos
                       [[close-pos close-pos (str "\n" txt "\n")]]
                       [[end-pos end-pos (str "\n\n" txt)]]))))
               [[(:start nd) (:end nd) txt]])
             after (ch/apply-change src change)
             inv (ch/invert src change)
             roundtrip? (= src (ch/apply-change after inv))
             after-tree (read-tree after (:lang tree))]
         (if-not roundtrip?
           {:error :roundtrip-failed :target target}
           {:node nd :position pos-kw :basis (:basis tree) :after-basis (basis after)
            :change change :inverse inv :after after
            :balanced? (balanced? after-tree) :errors (:errors after-tree)}))))))

(defn replace-node-change
  "Build a pure, reversible `dev.source.change` replacing `target` with `new-text`."
  [tree target new-text]
  (edit-node-change tree target new-text :replace))
