(ns design.sourcemap
  "Source-mapped visual selection & AST span algebra for Enchant Design.

   Runs identically in native `ec` and inside `enchant-browser.wasm`:
   - Scans Enchant source into an AST node table `[start end parent children]`
     directly compatible with `dev.source.selection/walk`, `step`, and `map-span`.
   - Stamps rendered Hiccup elements with `:data-design-path`, `:data-design-node`,
     `:data-design-span`, `:data-design-line`, and `:data-bl-src` (matching
     Enchant's `live.hiccup` / `live.dev-pin` convention).
   - Remaps active visual selections across edits via `dev.source.selection/map-span`
     and applies reversible surgical splices via `dev.source.change/apply-change`
     and `dev.source.change/invert`."
  (:require [dev.source.change    :as chg]
            [dev.source.selection :as sel]))

(def ^:private HICCUP-TAGS
  #{":div" ":span" ":button" ":input" ":textarea" ":select" ":option"
    ":h1" ":h2" ":h3" ":h4" ":h5" ":h6" ":p" ":a" ":label"
    ":section" ":header" ":footer" ":main" ":nav" ":article" ":aside"
    ":ul" ":ol" ":li" ":pre" ":code" ":table" ":thead" ":tbody" ":tr" ":th" ":td"
    ":form" ":img" ":svg" ":hr" ":strong" ":em" ":small"})

(defn- ws-char? [ch]
  (or (= ch " ") (= ch "\t") (= ch "\n") (= ch "\r") (= ch ",")))

(defn- delim-char? [ch]
  (or (= ch "(") (= ch ")") (= ch "[") (= ch "]") (= ch "{") (= ch "}")
      (= ch "\"") (= ch ";")))

(defn- build-line-starts [src]
  (let [n (count src)]
    (loop [i 0 acc [0]]
      (if (>= i n)
        acc
        (let [ch (ec.str/subs src i (+ i 1))]
          (if (= ch "\n")
            (recur (+ i 1) (conj acc (+ i 1)))
            (recur (+ i 1) acc)))))))

(defn offset->line-col
  "Map a 0-based codepoint offset to `{:line 1-based :col 1-based}`."
  [line-starts pos]
  (let [n (count line-starts)]
    (loop [lo 0 hi (- n 1)]
      (if (>= lo hi)
        (let [ls (nth line-starts lo)]
          {:line (+ lo 1) :col (+ 1 (- pos ls))})
        (let [mid (quot (+ lo hi 1) 2)]
          (if (<= (nth line-starts mid) pos)
            (recur mid hi)
            (recur lo (- mid 1))))))))

(defn- extract-first-token [s]
  (let [n (count s)
        start (loop [i 1]
                (cond (>= i n) n
                      (ws-char? (ec.str/subs s i (+ i 1))) (recur (+ i 1))
                      :else i))]
    (loop [j start]
      (if (or (>= j n)
              (ws-char? (ec.str/subs s j (+ j 1)))
              (delim-char? (ec.str/subs s j (+ j 1))))
        (ec.str/subs s start j)
        (recur (+ j 1))))))

(defn- extract-string-after [snippet marker]
  (let [idx (index-of snippet marker)]
    (when (some? idx)
      (let [n (count snippet)
            q1 (loop [i (+ idx (count marker))]
                 (cond (>= i n) nil
                       (= (ec.str/subs snippet i (+ i 1)) "\"") i
                       (or (= (ec.str/subs snippet i (+ i 1)) " ")
                           (= (ec.str/subs snippet i (+ i 1)) "\n")
                           (= (ec.str/subs snippet i (+ i 1)) "\t"))
                       (recur (+ i 1))
                       :else nil))]
        (when q1
          (loop [j (+ q1 1) esc false]
            (cond
              (>= j n) nil
              esc (recur (+ j 1) false)
              (= (ec.str/subs snippet j (+ j 1)) "\\") (recur (+ j 1) true)
              (= (ec.str/subs snippet j (+ j 1)) "\"") (ec.str/subs snippet (+ q1 1) j)
              :else (recur (+ j 1) false))))))))

(defn- extract-last-literal-text [snippet]
  ;; Find the last double-quoted literal not preceded by :class / :style / :on-click / :key / :placeholder
  (let [n (count snippet)]
    (loop [i 0 in-str false esc false q-start 0 best nil]
      (if (>= i n)
        best
        (let [ch (ec.str/subs snippet i (+ i 1))]
          (cond
            esc (recur (+ i 1) in-str false q-start best)
            in-str
            (cond
              (= ch "\\") (recur (+ i 1) true true q-start best)
              (= ch "\"")
              (let [lit (ec.str/subs snippet (+ q-start 1) i)
                    pre-start (max 0 (- q-start 18))
                    pre (ec.str/subs snippet pre-start q-start)
                    attr-val? (or (ec.str/contains? pre ":class")
                                  (ec.str/contains? pre ":style")
                                  (ec.str/contains? pre ":on-")
                                  (ec.str/contains? pre ":data-")
                                  (ec.str/contains? pre ":key")
                                  (ec.str/contains? pre ":placeholder"))]
                (recur (+ i 1) false false 0
                       (if (and (not attr-val?) (> (count lit) 0) (<= (count lit) 48))
                         lit
                         best)))
              :else (recur (+ i 1) true false q-start best))
            (= ch "\"") (recur (+ i 1) true false i best)
            :else (recur (+ i 1) false false q-start best)))))))

(defn index-source
  "Scan Enchant source into a `dev.source.selection`-compatible AST node table
   plus Hiccup element metadata for visual source-mapping."
  [src]
  (let [s (str (or src ""))
        n (count s)
        line-starts (build-line-starts s)
        ;; Node 0 is the root document span [0 n 0 children]
        nodes (atom [[0 n 0 []]])
        metas (atom [{:kind :root :tag nil :line 1 :col 1}])
        add-node! (fn [start end parent kind]
                    (let [id (count @nodes)
                          lc (offset->line-col line-starts start)]
                      (swap! nodes conj [start end parent []])
                      (swap! nodes update-in [parent 3] conj id)
                      (swap! metas conj {:kind kind :line (:line lc) :col (:col lc)})
                      id))
        close-node! (fn [id end]
                      (swap! nodes assoc-in [id 1] end))]
    (loop [i 0 stack [0] in-str false esc false comment false]
      (if (>= i n)
        nil
        (let [ch (ec.str/subs s i (+ i 1))]
          (cond
            esc
            (recur (+ i 1) stack in-str false comment)

            comment
            (if (= ch "\n")
              (recur (+ i 1) stack in-str false false)
              (recur (+ i 1) stack in-str false true))

            in-str
            (cond
              (= ch "\\") (recur (+ i 1) stack true true false)
              (= ch "\"") (recur (+ i 1) stack false false false)
              :else       (recur (+ i 1) stack true false false))

            (= ch "\"")
            (recur (+ i 1) stack true false false)

            (= ch ";")
            (recur (+ i 1) stack false false true)

            (or (= ch "(") (= ch "[") (= ch "{"))
            (let [kind (cond (= ch "[") :vec (= ch "{") :map :else :list)
                  parent (peek stack)
                  id (add-node! i (+ i 1) parent kind)]
              (recur (+ i 1) (conj stack id) false false false))

            (or (= ch ")") (= ch "]") (= ch "}"))
            (if (> (count stack) 1)
              (let [id (peek stack)]
                (close-node! id (+ i 1))
                (recur (+ i 1) (pop stack) false false false))
              (recur (+ i 1) stack false false false))

            :else
            (recur (+ i 1) stack false false false)))))

    ;; Enrich :vec nodes that begin with a Hiccup keyword tag
    (let [tree @nodes
          raw-metas @metas
          node-count (count tree)
          enriched
          (loop [id 0 m-acc [] h-acc []]
            (if (>= id node-count)
              {:meta m-acc :hiccup h-acc}
              (let [nd (nth tree id)
                    m  (nth raw-metas id)
                    start (nth nd 0)
                    end   (nth nd 1)]
                (if (and (= (:kind m) :vec) (> (- end start) 2))
                  (let [snippet (ec.str/subs s start end)
                        tok (extract-first-token snippet)]
                    (if (contains? HICCUP-TAGS tok)
                      (let [tag-name (ec.str/subs tok 1 (count tok))
                            cls (extract-string-after snippet ":class")
                            ev  (or (extract-string-after snippet ":on-click")
                                    (extract-string-after snippet ":on-input")
                                    (extract-string-after snippet ":on-change"))
                            txt (extract-last-literal-text snippet)
                            m2 (assoc m :hiccup? true :tag tag-name
                                        :class-hint cls :ev-hint ev :text-hint txt
                                        :node-id id :start start :end end)]
                        (recur (+ id 1) (conj m-acc m2) (conj h-acc m2)))
                      (recur (+ id 1) (conj m-acc m) h-acc)))
                  (recur (+ id 1) (conj m-acc m) h-acc)))))]
      {:source s
       :line-starts line-starts
       :tree tree
       :meta (:meta enriched)
       :hiccup-nodes (:hiccup enriched)})))

;; ── Hiccup Tree Source-Mapping ──────────────────────────────────────────────

(defn- extract-direct-text [kids]
  (let [s (apply str (keep (fn [k] (when (or (string? k) (number? k)) (str k))) kids))]
    (ec.str/trim s)))

(defn- score-hiccup-candidate [cand tag-name cls ev-term direct-text]
  (if (not= (:tag cand) tag-name)
    -1
    (let [s0 10
          s1 (if (and ev-term (:ev-hint cand))
               (cond
                 (= ev-term (:ev-hint cand)) (+ s0 120)
                 (ec.str/starts-with? ev-term (:ev-hint cand)) (+ s0 70)
                 :else s0)
               s0)
          s2 (if (and cls (:class-hint cand))
               (cond
                 (= cls (:class-hint cand)) (+ s1 55)
                 (or (ec.str/contains? cls (:class-hint cand))
                     (ec.str/contains? (:class-hint cand) cls)) (+ s1 28)
                 :else s1)
               s1)
          s3 (if (and (not= "" direct-text) (:text-hint cand))
               (cond
                 (= direct-text (:text-hint cand)) (+ s2 80)
                 (ec.str/contains? direct-text (:text-hint cand)) (+ s2 35)
                 :else s2)
               s2)]
      s3)))

(defn- match-hiccup-node [hiccup-nodes used-atom tag-name cls ev-term direct-text]
  (let [used @used-atom
        best (reduce
               (fn [acc cand]
                 (let [sc (score-hiccup-candidate cand tag-name cls ev-term direct-text)]
                   (if (< sc 0)
                     acc
                     (let [bonus (if (contains? used (:node-id cand)) 0 6)
                           total (+ sc bonus)]
                       (if (or (nil? acc) (> total (:score acc)))
                         {:score total :cand cand}
                         acc)))))
               nil
               hiccup-nodes)]
    (when best
      (swap! used-atom conj (:node-id (:cand best)))
      (:cand best))))

(defn annotate-hiccup
  "Walk a normalized Hiccup tree and stamp every element with source-map
   attributes (`:data-design-path`, `:data-design-tag`, `:data-design-node`,
   `:data-design-span`, `:data-design-line`, `:data-bl-src`).
   When `inspect?` is true, highlights `selected-path` and preserves canvas
   clickability for element selection."
  [tree src-index selected-path inspect?]
  (let [h-nodes (or (:hiccup-nodes src-index) [])
        used (atom #{})]
    (letfn [(walk-node [node path]
              (cond
                (and (vector? node) (> (count node) 0) (keyword? (first node)))
                (let [tag (first node)
                      tag-name (name tag)
                      has-attrs? (and (> (count node) 1) (map? (second node)))
                      attrs (if has-attrs? (second node) {})
                      kids  (if has-attrs? (subvec node 2) (subvec node 1))
                      cls   (or (:class attrs) "")
                      ev    (or (:data-ev-click attrs) (:data-ev-input attrs) (:data-ev-change attrs)
                                (:on-click attrs) (:on-input attrs) (:on-change attrs))
                      dtext (extract-direct-text kids)
                      hit   (match-hiccup-node h-nodes used tag-name cls ev dtext)
                      nid   (if hit (:node-id hit) 0)
                      sp    (if hit (str (:start hit) ":" (:end hit)) "0:0")
                      ln    (if hit (str (:line hit) ":" (:col hit)) "1:1")
                      sel?  (and (some? selected-path) (= path selected-path))
                      cls2  (if sel?
                              (if (= "" cls) "ds-selected-node" (str cls " ds-selected-node"))
                              cls)
                      a0    (assoc attrs
                              :data-design-path path
                              :data-design-tag tag-name
                              :data-design-node (str nid)
                              :data-design-span sp
                              :data-design-line ln
                              :data-bl-src (str "design.ec:" ln "|path:" path))
                      a1    (if (not= "" cls2) (assoc a0 :class cls2) a0)
                      a2    (if sel? (assoc a1 :data-design-selected "1") a1)
                      a3    (if (and inspect? (not= tag :input) (not= tag :textarea) (not= tag :select))
                              ;; In Inspect Mode, clicking any element selects it instead of firing app:*
                              (assoc a2 :data-ev-click (str "select-node:" path "|" nid "|" tag-name))
                              (if inspect?
                                (assoc a2 :data-ev-click (str "select-node:" path "|" nid "|" tag-name))
                                a2))
                      kids2 (vec (map-indexed
                                   (fn [idx child]
                                     (walk-node child (str path "." idx)))
                                   kids))]
                  (into [tag a3] kids2))

                (vector? node)
                (vec (map-indexed
                       (fn [idx child]
                         (walk-node child (str path "." idx)))
                       node))

                :else node))]
      (walk-node tree "0"))))

;; ── Selection Resolution, AST Walking & Reversible Splice Algebra ───────────

(defn resolve-selection
  "Build a rich selection descriptor for AST `node-id` (and optional canvas `path`)."
  [src-index path node-id]
  (let [tree (:tree src-index)
        metas (:meta src-index)
        src (:source src-index)
        cnt (count tree)
        nid (if (and (number? node-id) (>= node-id 0) (< node-id cnt))
              (int node-id)
              0)
        nd (nth tree nid)
        m  (nth metas nid)
        start (nth nd 0)
        end   (nth nd 1)
        parent (nth nd 2)
        kids   (nth nd 3)
        snippet (if (and (>= start 0) (<= end (count src)) (<= start end))
                  (chg/slice src start end)
                  "")]
    {:path (or path "0")
     :node-id nid
     :span [start end]
     :line (or (:line m) 1)
     :col  (or (:col m) 1)
     :kind (or (:kind m) :vec)
     :tag  (or (:tag m) (name (or (:kind m) :form)))
     :class-hint (:class-hint m)
     :ev-hint (:ev-hint m)
     :text-hint (:text-hint m)
     :parent-id parent
     :child-count (count kids)
     :snippet snippet}))

(defn walk-selection
  "Walk selection through the AST using `dev.source.selection/step`
   (0 = prev sibling, 1 = first child, 2 = parent, 3 = next sibling)."
  [src-index current-sel direction]
  (let [tree (:tree src-index)
        cur-id (or (:node-id current-sel) 0)
        [next-id _s _e] (sel/step tree cur-id direction)]
    (resolve-selection src-index (:path current-sel) next-id)))

(defn apply-span-edit
  "Apply a direct surgical replacement at `(:span selection)` using
   `dev.source.change/apply-change` + `invert` and remap the selection bookmark
   through `dev.source.selection/map-span`."
  [src current-sel replacement]
  (let [[a b] (:span current-sel)
        change [[a b replacement]]
        next-src (chg/apply-change src change)
        inverse  (chg/invert src change)
        new-span (sel/map-span change [a b])
        next-idx (index-source next-src)
        ;; Find deepest AST node matching the remapped span start
        new-nid (loop [id (- (count (:tree next-idx)) 1) best 0]
                  (if (<= id 0)
                    best
                    (let [nd (nth (:tree next-idx) id)
                          s0 (nth nd 0)
                          e0 (nth nd 1)]
                      (if (and (<= s0 (first new-span)) (>= e0 (second new-span)))
                        id
                        (recur (- id 1) best)))))]
    {:source next-src
     :change change
     :inverse inverse
     :mapped-span new-span
     :selection (resolve-selection next-idx (:path current-sel) new-nid)}))

(defn build-scoped-prompt
  "Build a source-mapped prompt scoped tightly to the selected element's AST span."
  [src current-sel instruction]
  (let [[a b] (or (:span current-sel) [0 0])
        snip (or (:snippet current-sel) "")
        tag  (or (:tag current-sel) "element")
        ln   (or (:line current-sel) 1)
        col  (or (:col current-sel) 1)
        path (or (:path current-sel) "0")]
    (str "TARGETED VISUAL EDIT (Source-Mapped Selection):\n"
         "- Selected element: <" tag "> at canvas path `" path "`\n"
         "- Exact source location: line " ln ", col " col " (codepoint span [" a ".." b "])\n"
         "- Exact selected Enchant form:\n" snip "\n\n"
         "Requested change to this selected element:\n"
         instruction "\n\n"
         "Keep the rest of the Enchant app intact unless needed to support this edit. "
         "Return the complete updated Enchant map `{...}`.\n\n"
         "Current complete Enchant app source:\n" src)))
