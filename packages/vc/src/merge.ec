(ns vc.merge
  "Algebraic Conflict Trees (Jujutsu-style Merge = A - B + C), Patience-anchored
   line 3-way merge, Mergiraf-style structural S-expression 3-way merge for Enchant/Lisp
   files, and O(1)-short-circuiting recursive Git tree merge."
  (:require [clojure.string :as str]
            [vc.store :as obj]
            [vc.polyglot :as poly]))

;; ── 1. JJ-Style Algebraic Conflict Algebra ──────────────────────────────────
;;
;; A conflict value is a multiset expression `{:adds [v ...] :removes [v ...]}`
;; representing `v1 - b1 + v2 ...`. Identical pairs in `:adds` and `:removes`
;; cancel out commutatively & associatively. When only 1 element remains in
;; `:adds` and `:removes` is empty, the conflict is resolved!

(defn- remove-one [v x]
  (loop [i 0 acc [] removed? false]
    (if (>= i (count v))
      acc
      (let [cur (nth v i)]
        (if (and (not removed?) (= cur x))
          (recur (inc i) acc true)
          (recur (inc i) (conj acc cur) removed?))))))

(defn simplify-merge
  "Cancel identical terms between `:adds` and `:removes`.
   Returns `{:resolved? true :value v}` or `{:resolved? false :conflict {:adds [...] :removes [...]}}`."
  [{:keys [adds removes]}]
  (let [[rem-adds rem-rems]
        (reduce (fn [[as rs] r]
                  (if (some #(= % r) as)
                    [(remove-one as r) rs]
                    [as (conj rs r)]))
                [(vec adds) []]
                (or removes []))]
    (if (and (= 1 (count rem-adds)) (empty? rem-rems))
      {:resolved? true :value (first rem-adds)}
      {:resolved? false :conflict {:adds rem-adds :removes rem-rems}})))

(defn merge-algebraic
  "Combine `ours` and `theirs` relative to `base` algebraically (`ours - base + theirs`)."
  [base ours theirs]
  (simplify-merge {:adds [ours theirs] :removes [base]}))

;; ── 2. Patience-Anchored Line Diff & 3-Way Merge ────────────────────────────

(defn- split-lines [s]
  (if (or (nil? s) (empty? s))
    []
    (let [parts (str/split s "\n")
          ;; Preserve trailing newline distinction cleanly
          has-nl? (str/ends-with? s "\n")]
      (if has-nl? (conj parts "") parts))))

(defn- join-lines [ls]
  (if (empty? ls)
    ""
    (str/join "\n" ls)))

(defn- unique-line-positions
  "Map line -> index ONLY for lines occurring exactly once in `lines` (Patience anchor)."
  [lines]
  (let [counts (reduce (fn [m l] (assoc m l (inc (get m l 0)))) {} lines)]
    (loop [i 0 m {}]
      (if (>= i (count lines))
        m
        (let [l (nth lines i)]
          (recur (inc i) (if (= 1 (get counts l)) (assoc m l i) m)))))))

(defn- patience-lis
  "Longest Increasing Subsequence over pairs `[a-idx b-idx]` sorted by `a-idx`."
  [pairs]
  (if (empty? pairs)
    []
    (let [n (count pairs)
          ;; Dynamic programming LIS over b-idx
          [lens prevs]
          (loop [i 0 lens [] prevs []]
            (if (>= i n)
              [lens prevs]
              (let [bi (second (nth pairs i))
                    [best-len best-p]
                    (loop [j 0 bl 1 bp -1]
                      (if (>= j i)
                        [bl bp]
                        (if (and (< (second (nth pairs j)) bi)
                                 (> (inc (nth lens j)) bl))
                          (recur (inc j) (inc (nth lens j)) j)
                          (recur (inc j) bl bp))))]
                (recur (inc i) (conj lens best-len) (conj prevs best-p)))))
          best-end (loop [i 0 best-i 0 best-l 0]
                     (if (>= i n)
                       best-i
                       (let [l (nth lens i)]
                         (if (> l best-l) (recur (inc i) i l) (recur (inc i) best-i best-l)))))]
      (loop [cur best-end acc []]
        (if (< cur 0)
          (vec (reverse acc))
          (recur (nth prevs cur) (conj acc (nth pairs cur))))))))

(defn- lcs-anchors
  "Compute matching index pairs `[a-i b-i]` between `a` and `b` using Patience unique anchors
   first, falling back to trim-prefix/suffix + bounded DP for non-unique sub-slices."
  [a b]
  (let [na (count a) nb (count b)]
    (cond
      (or (zero? na) (zero? nb)) []
      (= a b) (mapv (fn [i] [i i]) (range na))
      :else
      ;; Trim common prefix & suffix first (O(N))
      (let [pre (loop [i 0]
                  (if (and (< i na) (< i nb) (= (nth a i) (nth b i)))
                    (recur (inc i))
                    i))
            suf (loop [k 0]
                  (if (and (< (+ pre k) na) (< (+ pre k) nb)
                           (= (nth a (- na 1 k)) (nth b (- nb 1 k))))
                    (recur (inc k))
                    k))
            pre-pairs (mapv (fn [i] [i i]) (range pre))
            suf-pairs (mapv (fn [k] [(+ (- na suf) k) (+ (- nb suf) k)]) (range suf))
            sa (subvec a pre (- na suf))
            sb (subvec b pre (- nb suf))
            ua (unique-line-positions sa)
            ub (unique-line-positions sb)
            common-unique (vec (keep (fn [[line ia]]
                                       (when-let [ib (get ub line)] [ia ib]))
                                     (sort-by second (seq ua))))
            anchors (patience-lis common-unique)
            mid-pairs
            (if (seq anchors)
              (let [with-bounds (conj anchors [(count sa) (count sb)])]
                (loop [idx 0 pa 0 pb 0 acc []]
                  (if (>= idx (count with-bounds))
                    acc
                    (let [[aa ab] (nth with-bounds idx)
                          sub-m (if (and (< pa aa) (< pb ab))
                                  (mapv (fn [[x y]] [(+ pre pa x) (+ pre pb y)])
                                        (lcs-anchors (subvec sa pa aa) (subvec sb pb ab)))
                                  [])
                          acc2 (into acc sub-m)
                          acc3 (if (< idx (count anchors))
                                 (conj acc2 [(+ pre aa) (+ pre ab)])
                                 acc2)]
                      (recur (inc idx) (inc aa) (inc ab) acc3)))))
              ;; Small fallback DP when no unique lines exist
              (if (<= (* (count sa) (count sb)) 40000)
                (let [m (count sa) n2 (count sb)
                      ;; Compute LCS table bottom-up
                      dp (loop [i (dec m) rows (assoc (vec (repeat (inc m) (vec (repeat (inc n2) 0)))) m (vec (repeat (inc n2) 0)))]
                           (if (< i 0)
                             rows
                             (let [next-row (nth rows (inc i))
                                   row (loop [j (dec n2) r (vec (repeat (inc n2) 0))]
                                         (if (< j 0)
                                           r
                                           (let [v (if (= (nth sa i) (nth sb j))
                                                     (inc (nth next-row (inc j)))
                                                     (max (nth next-row j) (nth r (inc j))))]
                                             (recur (dec j) (assoc r j v)))))]
                               (recur (dec i) (assoc rows i row)))))]
                  (loop [i 0 j 0 acc []]
                    (if (or (>= i m) (>= j n2))
                      acc
                      (cond
                        (= (nth sa i) (nth sb j)) (recur (inc i) (inc j) (conj acc [(+ pre i) (+ pre j)]))
                        (>= (nth (nth dp (inc i)) j) (nth (nth dp i) (inc j))) (recur (inc i) j acc)
                        :else (recur i (inc j) acc)))))
                []))]
        (vec (concat pre-pairs mid-pairs suf-pairs))))))

(defn diff-lines
  "Compute diff hunks between strings `a` and `b`.
   Returns vector of `{:op :equal|:delete|:insert :lines [...]}`."
  [a-str b-str]
  (let [a (split-lines a-str)
        b (split-lines b-str)
        anchors (conj (lcs-anchors a b) [(count a) (count b)])]
    (loop [idx 0 pa 0 pb 0 acc []]
      (if (>= idx (count anchors))
        acc
        (let [[aa ab] (nth anchors idx)
              acc (if (< pa aa) (conj acc {:op :delete :lines (subvec a pa aa)}) acc)
              acc (if (< pb ab) (conj acc {:op :insert :lines (subvec b pb ab)}) acc)
              acc (if (< idx (dec (count anchors)))
                    (if (and (seq acc) (= :equal (:op (peek acc))))
                      (let [last-h (peek acc)]
                        (conj (pop acc) (update last-h :lines conj (nth a aa))))
                      (conj acc {:op :equal :lines [(nth a aa)]}))
                    acc)]
          (recur (inc idx) (inc aa) (inc ab) acc))))))

(defn format-unified-diff
  "Render a git-style unified diff string for `path` between `old-str` and `new-str`."
  [path old-str new-str]
  (let [hunks (diff-lines (or old-str "") (or new-str ""))
        changed? (some #(not= :equal (:op %)) hunks)]
    (if-not changed?
      ""
      (let [header (str "--- a/" path "\n+++ b/" path "\n")
            body (str/join "\n"
                   (mapcat (fn [{:keys [op lines]}]
                             (case op
                               :equal  (let [n (count lines)]
                                         (if (<= n 6)
                                           (mapv #(str " " %) lines)
                                           (concat (mapv #(str " " %) (take 3 lines))
                                                   ["@@ ... @@"]
                                                   (mapv #(str " " %) (take-last 3 lines)))))
                               :delete (mapv #(str "-" %) lines)
                               :insert (mapv #(str "+" %) lines)))
                           hunks))]
        (str header body "\n")))))

(defn render-conflict-text
  "Render a JJ-style algebraic conflict block showing base, ours, and theirs."
  [base ours theirs]
  (str "<<<<<<< Conflict\n"
       "+++++++ Side A\n"
       (or ours "")
       (when (and (seq ours) (not (str/ends-with? ours "\n"))) "\n")
       "%%%%%%% Base\n"
       (or base "")
       (when (and (seq base) (not (str/ends-with? base "\n"))) "\n")
       "+++++++ Side B\n"
       (or theirs "")
       (when (and (seq theirs) (not (str/ends-with? theirs "\n"))) "\n")
       ">>>>>>> Conflict ends\n"))

(defn- diff-regions
  "Map base line ranges `[b0 b1]` -> replacement lines in `side`."
  [base side]
  (let [anchors (conj (lcs-anchors base side) [(count base) (count side)])]
    (loop [idx 0 pb 0 ps 0 acc []]
      (if (>= idx (count anchors))
        acc
        (let [[ab as] (nth anchors idx)
              changed? (or (< pb ab) (< ps as))
              acc (if changed?
                    (conj acc {:b0 pb :b1 ab :lines (subvec side ps as)})
                    acc)]
          (recur (inc idx) (inc ab) (inc as) acc))))))

(defn merge-lines
  "3-way line merge of `base-str`, `ours-str`, `theirs-str`.
   Returns `{:ok? bool :text str :conflicts n}`."
  [base-str ours-str theirs-str]
  (cond
    (= ours-str theirs-str) {:ok? true :text ours-str :conflicts 0}
    (= ours-str base-str)   {:ok? true :text theirs-str :conflicts 0}
    (= theirs-str base-str) {:ok? true :text ours-str :conflicts 0}
    :else
    (let [base (split-lines (or base-str ""))
          ours (split-lines (or ours-str ""))
          theirs (split-lines (or theirs-str ""))
          r-o (diff-regions base ours)
          r-t (diff-regions base theirs)]
      ;; Walk base lines merging non-overlapping edits from ours and theirs
      (loop [bi 0 oi 0 ti 0 out [] conflicts 0]
        (let [eo (when (< oi (count r-o)) (nth r-o oi))
              et (when (< ti (count r-t)) (nth r-t ti))]
          (cond
            (and (nil? eo) (nil? et))
            (let [tail (if (< bi (count base)) (subvec base bi) [])]
              {:ok? (zero? conflicts)
               :text (join-lines (into out tail))
               :conflicts conflicts})

            ;; Emit unmodified base lines up to next edit start
            (let [next-b (min (if eo (:b0 eo) (count base))
                              (if et (:b0 et) (count base)))]
              (< bi next-b))
            (let [next-b (min (if eo (:b0 eo) (count base))
                              (if et (:b0 et) (count base)))]
              (recur next-b oi ti (into out (subvec base bi next-b)) conflicts))

            ;; Only ours starts here (and doesn't overlap theirs)
            (and eo (or (nil? et) (< (:b1 eo) (:b0 et))
                        (and (= (:b1 eo) (:b0 et)) (not= (:b0 eo) (:b0 et)))))
            (recur (:b1 eo) (inc oi) ti (into out (:lines eo)) conflicts)

            ;; Only theirs starts here (and doesn't overlap ours)
            (and et (or (nil? eo) (< (:b1 et) (:b0 eo))
                        (and (= (:b1 et) (:b0 eo)) (not= (:b0 et) (:b0 eo)))))
            (recur (:b1 et) oi (inc ti) (into out (:lines et)) conflicts)

            ;; Overlapping edit region!
            :else
            (let [end-b (max (:b1 eo) (:b1 et))
                  ;; Advance any additional regions covered by [bi, end-b]
                  [oi2 end-b] (loop [k (inc oi) eb end-b]
                                (if (and (< k (count r-o)) (<= (:b0 (nth r-o k)) eb))
                                  (recur (inc k) (max eb (:b1 (nth r-o k))))
                                  [k eb]))
                  [ti2 end-b] (loop [k (inc ti) eb end-b]
                                (if (and (< k (count r-t)) (<= (:b0 (nth r-t k)) eb))
                                  (recur (inc k) (max eb (:b1 (nth r-t k))))
                                  [k eb]))
                  reconstruct (fn [regions idx0 idx1]
                                (loop [b bi k idx0 acc []]
                                  (if (>= k idx1)
                                    (into acc (if (< b end-b) (subvec base b end-b) []))
                                    (let [reg (nth regions k)
                                          acc (into acc (if (< b (:b0 reg)) (subvec base b (:b0 reg)) []))
                                          acc (into acc (:lines reg))]
                                      (recur (:b1 reg) (inc k) acc)))))
                  o-chunk (reconstruct r-o oi oi2)
                  t-chunk (reconstruct r-t ti ti2)
                  b-chunk (subvec base bi end-b)]
              (if (= o-chunk t-chunk)
                (recur end-b oi2 ti2 (into out o-chunk) conflicts)
                (let [marker (render-conflict-text (join-lines b-chunk) (join-lines o-chunk) (join-lines t-chunk))]
                  (recur end-b oi2 ti2 (into out (split-lines (str/trim-newline marker))) (inc conflicts)))))))))))

;; ── 3. Mergiraf-Style Structural S-Expression 3-Way Merge (.ec/.clj/.bl) ───

(def ^:private sexp-exts #{".ec" ".bl" ".clj" ".cljc" ".cljs" ".edn"})

(defn sexp-file? [path]
  (some #(str/ends-with? path %) sexp-exts))

(defn- scan-sexp-end
  "Given source string `s` with an opening delimiter at `start`, return index
   immediately after the matching closing delimiter (handling strings, escapes, comments)."
  [s start]
  (let [n (count s)]
    (loop [i start depth 0 in-str? false esc? false in-comment? false]
      (if (>= i n)
        n
        (let [ch (subs s i (inc i))]
          (cond
            in-comment?
            (recur (inc i) depth false false (not= ch "\n"))

            in-str?
            (cond
              esc?       (recur (inc i) depth true false false)
              (= ch "\\") (recur (inc i) depth true true false)
              (= ch "\"") (recur (inc i) depth false false false)
              :else      (recur (inc i) depth true false false))

            (= ch ";")
            (recur (inc i) depth false false true)

            (= ch "\"")
            (recur (inc i) depth true false false)

            (or (= ch "(") (= ch "[") (= ch "{"))
            (recur (inc i) (inc depth) false false false)

            (or (= ch ")") (= ch "]") (= ch "}"))
            (let [nd (dec depth)]
              (if (<= nd 0) (inc i) (recur (inc i) nd false false false)))

            :else
            (recur (inc i) depth false false false)))))))

(defn- extract-form-id
  "Extract a semantic key like `[:defn \"bump\"]` from a top-level S-expression string,
   or `[:raw sha256]` for anonymous forms."
  [form-text]
  (let [trimmed (str/trim form-text)]
    (if (str/starts-with? trimmed "(")
      (let [m (re-find #"^\(\s*(ns|defn-?|defmacro|defprotocol|defrecord|defmulti|defonce|def|deftest|extend-protocol|extend-type)\s+(?:\^[^\s]+\s+)*([^\s()\[\]{}\"]+)" trimmed)]
        (if m
          [(keyword (nth m 1)) (nth m 2)]
          [:anon (ec.io.crypto/hex-encode (ec.io.crypto/sha256 trimmed))]))
      [:anon (ec.io.crypto/hex-encode (ec.io.crypto/sha256 trimmed))])))

(defn parse-top-level-forms
  "Split an Enchant/Clojure file into a vector of top-level form records:
   `{:key [:defn \"foo\"] :text \"...\" :leading \"comments/ws\" :full \"leading+text\"}`
   plus `:trailing` whitespace/comments."
  [src]
  (let [n (count src)]
    (loop [i 0 lead-start 0 forms []]
      (if (>= i n)
        {:forms forms :trailing (subs src lead-start n)}
        (let [ch (subs src i (inc i))]
          (cond
            (or (= ch " ") (= ch "\t") (= ch "\n") (= ch "\r") (= ch ","))
            (recur (inc i) lead-start forms)

            (= ch ";")
            (let [nl (str/index-of src "\n" i)
                  nxt (if nl (inc nl) n)]
              (recur nxt lead-start forms))

            (or (= ch "(") (= ch "[") (= ch "{"))
            (let [end (scan-sexp-end src i)
                  leading (subs src lead-start i)
                  body (subs src i end)
                  k (extract-form-id body)]
              (recur end end (conj forms {:key k :leading leading :text body :full (str leading body)})))

            :else
            ;; Unexpected bare token at top level: consume until whitespace
            (let [end (loop [j (inc i)]
                        (if (or (>= j n) (#{" " "\t" "\n" "\r"} (subs src j (inc j))))
                          j
                          (recur (inc j))))
                  leading (subs src lead-start i)
                  body (subs src i end)]
              (recur end end (conj forms {:key [:raw (ec.io.crypto/hex-encode (ec.io.crypto/sha256 body))]
                                          :leading leading :text body :full (str leading body)})))))))))

(defn- merge-parsed-forms
  "Mergiraf-style keyed 3-way structural form merge over `{:forms [...] :trailing str}`."
  [bp op tp]
  (let [b-map (into {} (map (fn [f] [(:key f) f]) (:forms bp)))
        o-map (into {} (map (fn [f] [(:key f) f]) (:forms op)))
        t-map (into {} (map (fn [f] [(:key f) f]) (:forms tp)))
        ;; Preserve stable order: base order, then new ours forms, then new theirs forms
        all-keys (vec (distinct (concat (mapv :key (:forms bp))
                                        (mapv :key (:forms op))
                                        (mapv :key (:forms tp)))))]
    (let [[merged-parts conflicts]
          (reduce
            (fn [[acc c] k]
              (let [bf (get b-map k)
                    of (get o-map k)
                    tf (get t-map k)
                    bt (:full bf)
                    ot (:full of)
                    tt (:full tf)]
                (cond
                  ;; Identical in both sides (including both deleted)
                  (= ot tt)
                  [(if ot (conj acc ot) acc) c]

                  ;; Only theirs changed/added/deleted
                  (= ot bt)
                  [(if tt (conj acc tt) acc) c]

                  ;; Only ours changed/added/deleted
                  (= tt bt)
                  [(if ot (conj acc ot) acc) c]

                  ;; Both modified the same form differently -> line-merge inside that form
                  (and (some? ot) (some? tt))
                  (let [lm (merge-lines (or bt "") ot tt)]
                    [(conj acc (:text lm)) (+ c (:conflicts lm))])

                  ;; Modify/delete conflict on this single form
                  :else
                  [(conj acc (render-conflict-text (or bt "") (or ot "") (or tt ""))) (inc c)])))
            [[] 0]
            all-keys)
          trailing (cond
                     (= (:trailing op) (:trailing tp)) (:trailing op)
                     (= (:trailing op) (:trailing bp)) (:trailing tp)
                     :else (:trailing op))]
      {:ok? (zero? conflicts)
       :text (str (apply str merged-parts) trailing)
       :conflicts conflicts
       :structural? true})))

(defn merge-sexp-text
  "Mergiraf-style structural 3-way merge for Enchant/Clojure source files!
   Two branches adding different `defn`s or editing different forms in the same file
   merge cleanly with ZERO conflicts."
  [base-str ours-str theirs-str]
  (cond
    (= ours-str theirs-str) {:ok? true :text ours-str :conflicts 0 :structural? true}
    (= ours-str base-str)   {:ok? true :text theirs-str :conflicts 0 :structural? true}
    (= theirs-str base-str) {:ok? true :text ours-str :conflicts 0 :structural? true}
    :else
    (merge-parsed-forms (parse-top-level-forms (or base-str ""))
                        (parse-top-level-forms (or ours-str ""))
                        (parse-top-level-forms (or theirs-str "")))))

(defn merge-polyglot-text
  "Polyglot Tree-sitter / structural 3-way merge for TS, JS, Rust, Python, Go, C/C++, Java!
   Sibling function/class/struct/impl edits and additions in the same file merge with ZERO conflicts."
  [lang base-str ours-str theirs-str]
  (cond
    (= ours-str theirs-str) {:ok? true :text ours-str :conflicts 0 :structural? true :lang lang}
    (= ours-str base-str)   {:ok? true :text theirs-str :conflicts 0 :structural? true :lang lang}
    (= theirs-str base-str) {:ok? true :text ours-str :conflicts 0 :structural? true :lang lang}
    :else
    (let [bp (poly/parse-polyglot-forms lang (or base-str ""))
          op (poly/parse-polyglot-forms lang (or ours-str ""))
          tp (poly/parse-polyglot-forms lang (or theirs-str ""))]
      (assoc (merge-parsed-forms bp op tp)
             :lang lang
             :engine (or (:engine bp) :structural)))))

;; ── 4. Recursive Git Tree 3-Way Merge (O(1) Short-Circuit on Subtree OIDs) ──

(defn- entries-by-name [entries]
  (into {} (map (fn [e] [(:name e) e]) (or entries []))))

(defn- merge-blobs!
  "3-way merge of blob OIDs for `path`. Uses structural merge for `.ec`/`.clj`/`.bl`
   and Patience line merge for other text files. Records algebraic conflict metadata
   if unresolved so rebases & merges NEVER abort."
  [store path base-e ours-e theirs-e]
  (let [b-oid (:oid base-e)
        o-oid (:oid ours-e)
        t-oid (:oid theirs-e)
        mode (or (:mode ours-e) (:mode theirs-e) "100644")
        alg (merge-algebraic b-oid o-oid t-oid)]
    (if (:resolved? alg)
      {:entry (when-let [v (:value alg)] {:mode mode :oid v :type :blob})
       :conflict nil}
      ;; Attempt content-level merge if both sides have blobs
      (let [b-str (when b-oid (obj/read-blob-string store b-oid))
            o-str (when o-oid (obj/read-blob-string store o-oid))
            t-str (when t-oid (obj/read-blob-string store t-oid))]
        (if (and (some? o-str) (some? t-str))
          (let [lang (poly/detect-lang path)
                res (cond
                      (sexp-file? path) (merge-sexp-text (or b-str "") o-str t-str)
                      (some? lang)      (merge-polyglot-text lang (or b-str "") o-str t-str)
                      :else             (merge-lines (or b-str "") o-str t-str))
                new-oid (obj/write-blob! store (:text res))]
            {:entry {:mode mode :oid new-oid :type :blob}
             :conflict (when-not (:ok? res)
                         {:adds [o-oid t-oid] :removes (if b-oid [b-oid] [])
                          :mode mode :markers-oid new-oid})})
          ;; Add/delete or binary conflict -> store algebraic conflict & materialize markers
          (let [marker-txt (render-conflict-text (or b-str "") (or o-str "") (or t-str ""))
                new-oid (obj/write-blob! store marker-txt)]
            {:entry {:mode mode :oid new-oid :type :blob}
             :conflict {:adds (vec (remove nil? [o-oid t-oid]))
                        :removes (if b-oid [b-oid] [])
                        :mode mode
                        :markers-oid new-oid}}))))))

(defn merge-trees!
  "Recursively 3-way merge Git trees `base-tree`, `ours-tree`, `theirs-tree`.
   Short-circuits untouched subtrees in O(1) by tree OID equality!
   Returns `{:tree-oid hex :conflicts {path conflict-map}}`."
  ([store base-tree ours-tree theirs-tree]
   (merge-trees! store "" base-tree ours-tree theirs-tree))
  ([store prefix base-tree ours-tree theirs-tree]
   (cond
     (= ours-tree theirs-tree) {:tree-oid ours-tree :conflicts {}}
     (= ours-tree base-tree)   {:tree-oid theirs-tree :conflicts {}}
     (= theirs-tree base-tree) {:tree-oid ours-tree :conflicts {}}
     :else
     (let [bm (entries-by-name (when base-tree (obj/read-tree store base-tree)))
           om (entries-by-name (when ours-tree (obj/read-tree store ours-tree)))
           tm (entries-by-name (when theirs-tree (obj/read-tree store theirs-tree)))
           names (vec (sort (distinct (concat (keys bm) (keys om) (keys tm)))))]
       (let [[out-entries conflicts]
             (reduce
               (fn [[entries confs] nm]
                 (let [be (get bm nm)
                       oe (get om nm)
                       te (get tm nm)
                       path (if (empty? prefix) nm (str prefix "/" nm))]
                   (cond
                     (= oe te)
                     [(if oe (conj entries oe) entries) confs]

                     (= oe be)
                     [(if te (conj entries te) entries) confs]

                     (= te be)
                     [(if oe (conj entries oe) entries) confs]

                     ;; Both sides have a subtree -> recurse!
                     (and (or (nil? be) (= :tree (:type be)))
                          (or (nil? oe) (= :tree (:type oe)))
                          (or (nil? te) (= :tree (:type te))))
                     (let [sub (merge-trees! store path (:oid be) (:oid oe) (:oid te))]
                       [(if (:tree-oid sub)
                          (conj entries {:mode "40000" :name nm :oid (:tree-oid sub) :type :tree})
                          entries)
                        (merge confs (:conflicts sub))])

                     ;; Blob (or file/dir) conflict
                     :else
                     (let [{:keys [entry conflict]} (merge-blobs! store path be oe te)]
                       [(if entry (conj entries (assoc entry :name nm)) entries)
                        (if conflict (assoc confs path conflict) confs)]))))
               [[] {}]
               names)]
         {:tree-oid (obj/write-tree! store out-entries)
          :conflicts conflicts})))))
