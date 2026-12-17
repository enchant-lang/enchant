; live/diff.bl — a keyed structural diff of two hiccup trees → patch ops.
;
; ── Why this exists ───────────────────────────────────────────────────
;
; After first paint (live/hiccup), the socket holds the current hiccup VALUE.
; On every update it computes the next value (a pure `db → hiccup` call) and
; diffs the two trees into a minimal list of patch ops. The client applies
; them against the real DOM. This is the thing LiveView approximates by
; diffing rendered STRINGS; here we diff the tree with real keys, so a
; reorder moves DOM nodes instead of rewriting them.
;
; ── The op set (the wire; serialises to JSON via interop/->json) ──────
;
;   [:set-attr    path k v]         an attribute gained/changed
;   [:remove-attr path k]           an attribute dropped
;   [:text        path s]           a text node changed
;   [:replace     path subtree]     node kind (tag) changed — full swap
;   [:insert      path key subtree] a keyed child appeared
;   [:remove      path key]         a keyed child left
;   [:move        path key idx]     a keyed child moved to index `idx`
;
; `path` is a vector of child indices from the root ([] is the root itself).
; A keyed op names the child by its `:key`, not its index, because the whole
; point of keys is that an index is unstable under insert/remove/reorder.
;
; ── Keys: attr or metadata, one reader ────────────────────────────────
;
; A node's key is `:key` in its attrs map OR `^{:key …}` metadata on the
; vector (W0 made the latter reach runtime). `node-key` reads either, so a
; view author may write whichever reads better; the differ sees one thing.
;
; ── Correctness contract ──────────────────────────────────────────────
;
; `apply-ops` (below) is the reference semantics the JS client mirrors. The
; property the test pins: (apply-ops (diff a b) a) == b, for every pair of
; trees. So the ops are not merely "plausible" — applying them to the old
; tree reconstructs the new one exactly.

(ns live.diff (:require [live.hiccup :as hiccup]))

;; ── node accessors (a node is [:tag attrs? child*]) ─────────────────

(defn- element? [n] (and (vector? n) (> (count n) 0) (keyword? (first n))))
(defn- tag-of [n] (first n))
(defn- has-attrs? [n] (and (> (count n) 1) (map? (nth n 1))))
(defn- attrs-of [n] (if (has-attrs? n) (nth n 1) {}))
(defn- splice-children
  "Flatten a child list the way `hiccup->html` renders it: a SEQ or a vector
   group in child position splices (so `(for …)` and `(mapv …)` yield adjacent
   children), and a nil child is dropped. Written with `loop`/`recur` so it
   compiles cleanly to Tier-0 bytecode with FBIP `ConjMove`."
  [cs]
  (let [n (count cs)]
    (loop [i 0 acc []]
      (if (< i n)
        (let [c (nth cs i)]
          (cond
            (nil? c) (recur (+ i 1) acc)
            (vector? c)
              (if (and (> (count c) 0) (or (keyword? (first c)) (map? (first c))))
                (recur (+ i 1) (conj acc c))
                (let [sub (splice-children c)
                      sn (count sub)]
                  (recur (+ i 1)
                         (loop [j 0 a acc]
                           (if (< j sn) (recur (+ j 1) (conj a (nth sub j))) a)))))
            (or (seq? c) (list? c))
              (let [sub (splice-children (vec c))
                    sn (count sub)]
                (recur (+ i 1)
                       (loop [j 0 a acc]
                         (if (< j sn) (recur (+ j 1) (conj a (nth sub j))) a))))
            :else (recur (+ i 1) (conj acc c))))
        acc))))

(defn- children-of
  "A node's children as the DOM holds them: groups spliced, nils dropped, and
   a table section's rows/cells inside the <tbody>/<tr> the HTML parser infers
   (live.hiccup/parser-children — the renderer emits the same elements)."
  [n]
  (let [cs (splice-children (subvec n (if (has-attrs? n) 2 1)))
        section (hiccup/table-section (tag-of n))]
    (if (nil? section) cs (hiccup/parser-children section cs))))

(defn text-layout
  "Preorder mount paths whose text boundaries HTML parsing loses. Each layout
   names the original text fragments; nil marks an element sibling. Restoring
   these boundaries keeps SSR and programmatically rendered patch paths equal."
  [tree]
  (let [text? (fn [x] (not (element? x)))
        lost? (fn [children]
                (loop [xs (seq children) previous-text? false]
                  (if (nil? xs) false
                    (let [x (first xs) current-text? (text? x)]
                      (if (and current-text? (or previous-text? (= "" (str x)))) true
                        (recur (next xs) current-text?))))))
        walk (fn walk [path node]
               (if (element? node)
                 (let [children (children-of node)
                       own (if (lost? children)
                             [[path (mapv #(when (text? %) (str %)) children)]] [])]
                   (reduce (fn [out [i child]] (into out (walk (conj path i) child)))
                           own (map-indexed (fn [i child] [i child]) children)))
                 []))]
    (walk [] tree)))

(defn node-key
  "A node's stable identity: `:key` in its attrs, else `^{:key …}` vector
   metadata, else nil. One reader so the differ never cares which the
   author wrote."
  [n]
  (cond
    (not (vector? n)) nil
    (contains? (attrs-of n) :key) (get (attrs-of n) :key)
    :else (get (meta n) :key)))

(defn- all-keyed?
  "Whether every element in `nodes` carries a key. An EMPTY list is keyed
   (vacuously): a keyed list that appears from nothing, or empties out, still
   reconciles by key."
  [nodes]
  (reduce (fn [_ n] (if (nil? (node-key n)) (reduced false) true)) true nodes))

;; ── attribute diff ──────────────────────────────────────────────────
;;
;; `:key` is identity, not a DOM attribute, so it is excluded from the attr
;; diff (it never renders — live/hiccup strips it). Every other key is
;; compared: present-and-changed → :set-attr; gone → :remove-attr.
;;
;; The comparison is over the attributes AS THE DOM HOLDS THEM. The tag
;; shorthand is part of the element's attributes: `[:span.x {:class "y"}]`
;; renders class="x y" (live.hiccup/render-attrs puts the shorthand's classes
;; ahead of :class, and an explicit :id ahead of the shorthand's). A :set-attr
;; replaces the DOM attribute wholesale, so it has to carry that merged value:
;; diffing the bare :class shipped "z" for a toggle and wiped the tag's `x`,
;; and dropping :class shipped a :remove-attr that took `x` with it.

(defn- shorthand? [tag]
  (let [s (name tag)] (or (some? (index-of s ".")) (some? (index-of s "#")))))

(defn- bare-tag
  "The element name alone: `:span.x#a` → `:span`."
  [tag]
  (if (shorthand? tag) (keyword (:tag (hiccup/parse-tag tag))) tag))

(defn- dom-attrs
  "`attrs` with the tag shorthand folded in exactly as the renderer folds it:
   classes concatenate (shorthand first, then :class), an explicit :id wins.
   A tag without shorthand returns `attrs` itself."
  [tag attrs]
  (if-not (shorthand? tag)
    attrs
    (let [sh (hiccup/parse-tag tag)
          c (get attrs :class)
          cls (join " " (concat (:classes sh) (if (nil? c) [] [c])))
          id (or (get attrs :id) (:id sh))
          a (if (= cls "") (dissoc attrs :class) (assoc attrs :class cls))]
      (if (nil? id) (dissoc a :id) (assoc a :id id)))))

(defn- attr-ops
  [path tag old-attrs new-attrs]
  (let [oa (dom-attrs tag (dissoc old-attrs :key :live/memo)) na (dom-attrs tag (dissoc new-attrs :key :live/memo))
        changed (reduce (fn [out kv]
                          (let [k (first kv) v (second kv)]
                            (if (= (get oa k :live.diff/absent) v) out
                              (conj out [:set-attr path (name k) v])))) [] (seq na))]
    (reduce (fn [out kv]
              (let [k (first kv)]
                (if (contains? na k) out (conj out [:remove-attr path (name k)]))))
            changed (seq oa))))

;; ── the wire form of a subtree ──────────────────────────────────────
;;
;; An [:insert]/[:replace] ships a whole subtree, and the client renders it
;; from JSON, where a seq and an element are both arrays and a keyword tag and
;; a text are both strings. A child group that leads with TEXT —
;; `[:p (list "a" [:b "c"])]` — therefore arrived as ["p",["a",["b","c"]]], and
;; its group reads as an element named "a" (InvalidCharacterError for any text
;; with a space: the patch is lost and the page goes blank). Metadata does not
;; cross JSON either, so a `^{:key …}` row inside the subtree lost its identity
;; and every later keyed op on it named nothing. The first paint never had
;; either problem because hiccup->html splices and renders meta keys. `wire`
;; hands the client the same tree the renderer saw: groups spliced at every
;; depth, nils dropped, a metadata key moved into the attrs, and a leaf that
;; JSON would not render as its text (a keyword, a boolean) stringified as
;; hiccup->html stringifies it.

(defn wire
  "A subtree in the shape it crosses the wire: every child group spliced,
   nils dropped, metadata keys written as `:key` attrs, odd leaves as text."
  [n]
  (cond
    (element? n)
      (let [a (dissoc (attrs-of n) :live/memo)
            k (if (contains? a :key) nil (get (meta n) :key))
            head (cond (some? k) [(tag-of n) (assoc a :key k)]
                       (has-attrs? n) [(tag-of n) a]
                       :else [(tag-of n)])]
        (into head (map wire (children-of n))))
    (or (nil? n) (string? n) (number? n) (vector? n)) n
    :else (str n)))

;; ── keyed child reconcile ───────────────────────────────────────────
;;
;; Match children by key. A key present only in NEW is an insert; only in
;; OLD is a remove; in both at a different index is a move; in both at the
;; same index recurses (its content may still have changed). Order: removes
;; first (so indices the client computes for inserts/moves are against the
;; surviving set), then inserts/moves/recursion walked in NEW order.

(defn- index-by-key [nodes]
  (loop [i 0 out {}]
    (if (= i (count nodes)) out
      (recur (+ i 1) (assoc out (node-key (nth nodes i)) i)))))

;; Patience sorting: O(n log n) comparisons, with predecessor links to recover
;; an actual increasing subsequence. A large unchanged keyed list must not pay
;; quadratic work just because one row's contents changed.
(defn- lower-bound [v tails x]
  (loop [lo 0 hi (count tails)]
    (if (= lo hi) lo
      (let [mid (quot (+ lo hi) 2)]
        (if (< (nth v (nth tails mid)) x)
          (recur (+ mid 1) hi)
          (recur lo mid))))))

(defn- lis-set [v]
  (let [n (count v)]
    (if (= n 0) #{}
      (let [result
              (loop [i 0 tails [] prev [] best 0]
                (if (= i n) {:prev prev :best best}
                  (let [at (lower-bound v tails (nth v i))
                        predecessor (if (= at 0) -1 (nth tails (- at 1)))
                        extends (= at (count tails))]
                    (recur (+ i 1)
                           (if extends (conj tails i) (assoc tails at i))
                           (conj prev predecessor)
                           (if extends i best)))))
            prev (:prev result)]
        (loop [i (:best result) out #{}]
          (if (= i -1) out
            (recur (nth prev i) (conj out (nth v i)))))))))

(defn- keyed-child-ops
  [path old-children new-children diff-fn]
  ;; Fast path: when old and new have the same length and matching keys in order
  ;; (the overwhelming majority of LiveView updates), reconcile in one linear
  ;; scan with zero hash-map or LIS allocations and O(1) skips on identical items.
  (let [oc (count old-children)
        nc (count new-children)
        fast (when (= oc nc)
               (loop [i 0 out []]
                 (if (= i nc)
                   out
                   (let [o (nth old-children i)
                         n (nth new-children i)]
                     (if (or (identical? o n) (ec.core.compare/= o n))
                       (recur (+ i 1) out)
                       (if (= (node-key o) (node-key n))
                         (let [inner (diff-fn (conj path i) o n)]
                           (recur (+ i 1) (if (empty? inner) out (into out inner))))
                         nil))))))]
    (if (some? fast)
      fast
      (let [old-idx (index-by-key old-children)
        new-idx (index-by-key new-children)
        removes (reduce (fn [out n]
                          (let [k (node-key n)]
                            (if (contains? new-idx k) out (conj out [:remove path k]))))
                        [] old-children)
        kept-old-indices (reduce (fn [out n]
                                  (let [k (node-key n)]
                                    (if (contains? old-idx k) (conj out (get old-idx k)) out)))
                                [] new-children)
        anchors (lis-set kept-old-indices)]
    ;; Strict accumulation: closures in lazy mapcat used to capture both
    ;; complete child lists, maps and recursive differ on every lazy cell.
    (loop [i 0 out removes]
      (if (= i (count new-children)) out
        (let [n (nth new-children i) k (node-key n)]
          (if (contains? old-idx k)
            (let [oi (get old-idx k)
                  o (nth old-children oi)
                  next (if (or (identical? o n) (ec.core.compare/= o n))
                         out
                         (let [inner (diff-fn (conj path i) o n)]
                           (if (empty? inner) out (into out inner))))]
              (recur (+ i 1) (if (contains? anchors oi) next (conj next [:move path k i]))))
            ;; `wire` writes a metadata key into the attrs: identity must
            ;; survive JSON, or a later keyed op on this node names nothing
            (recur (+ i 1) (conj out [:insert path k i (wire n)]))))))))))

;; ── positional child reconcile (no keys) ────────────────────────────

;; Positional reconcile pairs children by INDEX. It is correct only for the
;; overlap [0, min): beyond it, a longer NEW list has genuinely-new trailing
;; children (an :insert, never a :replace of a nonexistent index) and a longer
;; OLD list has trailing children to drop (a :remove-at, never a blanking
;; :text). Emitting :replace/:text on an out-of-range index silently DROPS the
;; extra node — the bug keys exist to avoid. Length/order changes without keys
;; are handled correctly here, but sub-optimally (every shifted child re-diffs
;; in place); `warn-unkeyed` flags exactly that case so a view author adds keys.
(defn- positional-child-ops
  [path old-children new-children diff-fn]
  (let [oc (count old-children) nc (count new-children) overlap (min oc nc)
        paired (loop [i 0 out []]
                 (if (= i overlap) out
                   (let [o (nth old-children i) n (nth new-children i)]
                     (if (or (identical? o n) (ec.core.compare/= o n))
                       (recur (+ i 1) out)
                       (let [inner (diff-fn (conj path i) o n)]
                         (recur (+ i 1) (if (empty? inner) out (into out inner))))))))
        inserts (loop [i overlap out paired]
                  (if (= i nc) out
                    (recur (+ i 1) (conj out [:insert path nil i (wire (nth new-children i))]))))]
    ;; High indices first keep lower removal targets valid in the DOM.
    (loop [i (- oc 1) out inserts]
      (if (< i overlap) out
        (recur (- i 1) (conj out [:remove-at path i]))))))

;; ── self-awareness: warn when a diffed list should be keyed ─────────
;;
;; A hiccup tree is DATA the differ reconciles by re-running the view and
;; comparing. When a list of sibling elements changes length or order and the
;; children carry no `:key`, the differ falls back to positional reconcile:
;; still correct (the property test holds), but it re-diffs every shifted child
;; in place instead of moving a node. beam-lisp can SEE this happening — so it
;; says so, once, pointing at the parent tag, so the author adds keys where it
;; actually matters. Silence it with `(set-keyless-warning! false)`.

(def ^:private warn-flag :live.diff/warned-keyless)
(def ^:private warn-enabled (atom true))

(defn set-keyless-warning!
  "Enable/disable the dev warning about unkeyed diffed lists (default on)."
  [on?]
  (reset! warn-enabled on?))

(defn- warn-keyless! [tag old-n new-n]
  ;; fire at most once per process — a nudge, not a per-frame flood
  (when (and @warn-enabled (nil? (Process/get warn-flag)))
    (Process/put warn-flag true)
    (try
      (ec.core.functions/apply :io :put_chars
        (list :standard_error
          (str "\n[loom/diff] a <" (name tag) "> child list changed length ("
               old-n " → " new-n ") without :key on its children.\n"
               "           The view still renders correctly, but it is being\n"
               "           reconciled POSITIONALLY — add a :key to each child so a\n"
               "           reorder MOVES a node instead of re-diffing it in place.\n"
               "           e.g. (for [x xs] (row {:key (:id x)} …))\n"
               "           (silence: (live.diff/set-keyless-warning! false))\n\n")))
      (catch _ nil))))

;; ── the diff ────────────────────────────────────────────────────────

(defn same-region? [a b]
  (= (select-keys a [:kind :id]) (select-keys b [:kind :id])))

(defn diff
  "Structural diff of two hiccup nodes at `path` (default root []), a vector
   of patch ops. Applying them to `old` reconstructs `new` exactly."
  ([old new] (diff [] old new))
  ([path old new] (diff path old new nil))
  ([path old new ordered-children]
   (cond
     ;; O(1) pointer/bit identity short-circuit (single VM Op::Identical instruction)
     (identical? old new) []
     ;; Native BEAM/JS exact structural equality: 1 C-level check skips unchanged
     ;; subtrees without allocating children-of/attrs-of/splice-children vectors!
     (ec.core.compare/= old new) []
     ;; Opt-in O(1) subtree memoization via :live/memo key (e.g. Datom basis/tx tuple)
     (and (element? old) (element? new)
          (= (tag-of old) (tag-of new))
          (let [mo (:live/memo (attrs-of old))]
            (and (some? mo) (= mo (:live/memo (attrs-of new))))))
       []
     ;; both text (string/number): a text replacement
     (and (not (element? old)) (not (element? new))
          (not (vector? old)) (not (vector? new)))
       (if (= old new) [] [[:text path (if (nil? new) "" (str new))]])
     ;; kind changed (text↔element, or different tag): a full replace
     (or (not (element? old)) (not (element? new))
         (not= (tag-of old) (tag-of new)))
       [[:replace path (wire new)]]
     ;; A region owns its descendants. Its portable driver receives the whole
     ;; semantic projection and reconciles against pending browser input.
     ;; The reference semantics still reconstruct the complete target tree.
     (or (:live/region (attrs-of old)) (:live/region (attrs-of new)))
       [[(if (same-region? (:live/region (attrs-of old)) (:live/region (attrs-of new))) :region :replace)
         path (wire new)]]
     ;; same tag: diff attrs, then children. `into []` REALIZES the op seq:
     ;; `concat`/`mapcat` are lazy, and a lazy seq that reaches the wire
     ;; (interop/->json) has no Jason encoder — the ops must be a plain
     ;; vector before they leave this fn.
     :else
       (let [oc (children-of old)
             nc (children-of new)
             ;; keyed reconcile needs keys on BOTH sides. With keys on one
             ;; side only (an unkeyed empty-state swapped for a keyed list),
             ;; the keyed path would emit `[:remove path nil]` for each old
             ;; child — which names no node, so the client removes nothing
             ;; and the old children linger as zombies under the new ones.
             ;; Positional reconcile is always correct; keys only make it
             ;; minimal.
             keyed (and (all-keyed? oc) (all-keyed? nc))
             ;; warn only where keys would actually help: an UNKEYED list of
             ;; several element children whose length changed — the exact case
             ;; that reconciles positionally when it wanted to move nodes.
             _ (when (and (nil? ordered-children) (not keyed)
                          (not= (count oc) (count nc))
                          (> (max (count oc) (count nc)) 1)
                          (element? old))
                 (warn-keyless! (tag-of old) (count oc) (count nc)))
             child-ops (cond ordered-children (ordered-children path oc nc)
                             keyed (keyed-child-ops path oc nc diff)
                             :else (positional-child-ops path oc nc diff))]
         (into (if (ec.core.compare/= (attrs-of old) (attrs-of new)) []
                 (if (= (attrs-of old) (attrs-of new)) []
                   (attr-ops path (tag-of old) (attrs-of old) (attrs-of new))))
               child-ops)))))

;; ── apply-ops: the REFERENCE semantics (mirrored by the JS client) ──
;;
;; Not used in production (the client applies ops to the DOM); it exists so
;; the property test can assert (apply-ops (diff a b) a) == b, and so the
;; wire contract has an executable definition the JS is a port of.

(defn- get-at [node path]
  (if (empty? path)
    node
    (let [children (children-of node)
          i (first path)]
      (get-at (nth children i) (rest path)))))

(defn- update-children [node f]
  (let [t (tag-of node)
        a (attrs-of node)
        cs (f (children-of node))]
    (into [t a] cs)))

(defn- update-at [node path f]
  (if (empty? path)
    (f node)
    (update-children node
      (fn [cs]
        (let [i (first path)]
          (into [] (map-indexed
                     (fn [j c] (if (= j i) (update-at c (rest path) f) c))
                     cs)))))))

(defn- apply-op [tree op]
  (let [kind (first op) path (second op)]
    (cond
      (= kind :set-attr)
        (update-at tree path (fn [n]
          (into [(tag-of n) (assoc (attrs-of n) (keyword (nth op 2)) (nth op 3))]
                (children-of n))))
      (= kind :remove-attr)
        (update-at tree path (fn [n]
          (into [(tag-of n) (dissoc (attrs-of n) (keyword (nth op 2)))]
                (children-of n))))
      (= kind :text)
        (if (empty? path) (nth op 2)
          (update-at tree (butlast path) (fn [n]
            (update-children n (fn [cs]
              (let [i (last path)]
                (into [] (map-indexed (fn [j c] (if (= j i) (nth op 2) c)) cs))))))))
      (or (= kind :replace) (= kind :region))
        (if (empty? path) (nth op 2)
          (update-at tree (butlast path) (fn [n]
            (update-children n (fn [cs]
              (let [i (last path)]
                (into [] (map-indexed (fn [j c] (if (= j i) (nth op 2) c)) cs))))))))
      (= kind :remove)
        (update-at tree path (fn [n]
          (update-children n (fn [cs]
            (filterv (fn [c] (not= (node-key c) (nth op 2))) cs)))))
      (= kind :insert)
        ;; insert the subtree (nth op 4) at index (nth op 3). Inserts are
        ;; applied in NEW order, so inserting at the target index builds the
        ;; right positions; the move pass then fixes any anchor ordering.
        (update-at tree path (fn [n]
          (update-children n (fn [cs]
            (let [idx (nth op 3) sub (nth op 4)]
              (into [] (concat (take idx cs) [sub] (drop idx cs))))))))
      (= kind :move)
        tree  ;; a move is a reorder; final positions are fixed by the pass below
      :else tree)))

(defn normalize
  "Rewrite a tree so every element has an EXPLICIT attrs map. `apply-ops`
   reconstructs in this form (its `update-children` always re-emits the
   attrs slot), so comparing a reconstruction to a target means comparing
   normalized to normalized — structural equality, not the incidental
   presence of an empty `{}`. Text/number nodes pass through.

   The tag shorthand is folded into the attrs the way the DOM holds it
   (`[:span.x {:class \"y\"}]` → `[:span {:class \"x y\"}]`): attr ops carry
   DOM values (see `dom-attrs`), so the comparison is over what a browser
   would show, not over which spelling the view chose.

   `:key` is excluded from the comparison: it is IDENTITY, not content —
   the differ may legitimately attach a key attr to an inserted subtree
   (see keyed-child-ops) without that counting as a difference."
  [node]
  (if (element? node)
    (let [t (tag-of node)
          a (attrs-of node)
          sh? (shorthand? t)
          bt (if sh? (keyword (:tag (hiccup/parse-tag t))) t)
          da (dissoc (if sh? (dom-attrs t a) a) :key :live/memo)
          cs (children-of node)
          n (count cs)]
      (loop [i 0 acc [bt da]]
        (if (< i n)
          (recur (+ i 1) (conj acc (normalize (nth cs i))))
          acc)))
    node))

(when-let [p (try (ec.kernel/prim :ec.html/normalize) (catch _ nil))]
  (def normalize p))

(defn- dom-form
  "`normalize`, but KEEPING identity (an attr or metadata key becomes a :key
   attr): the shape `apply-ops` patches, so a :set-attr's DOM value lands on
   DOM attrs and a keyed op still finds its child."
  [node]
  (if (element? node)
    (let [t (tag-of node)
          a0 (attrs-of node)
          sh? (shorthand? t)
          bt (if sh? (keyword (:tag (hiccup/parse-tag t))) t)
          k (node-key node)
          a (dissoc (if sh? (dom-attrs t a0) a0) :live/memo)]
      (reduce (fn [acc c] (conj acc (dom-form c)))
              [bt (if (nil? k) a (assoc a :key k))]
              (children-of node)))
    node))

;; Structural (child-order) vs deep (in-place) op kinds. Structural ops
;; rebuild a parent's child list; deep ops mutate a node found by path. They
;; are applied in that order — structure first, so deep ops' NEW-index paths
;; land on the reordered tree, exactly as a DOM client patches attributes
;; after it has reconciled the keyed children.
(defn- structural-op? [op] (contains? #{:remove :remove-at :insert :move} (first op)))

;; Positional structural ops (`:remove-at idx`, `:insert path nil idx sub`)
;; are index-based, not key-based: reconcile by splicing. Removes apply high
;; index first (so lower indices stay valid), then inserts apply low index
;; first (each builds the growing list). This is the no-keys counterpart to
;; the keyed anchor-fill below.
(defn- rebuild-children-positional
  [old-children ops]
  (let [;; descending index order so each splice keeps lower indices valid.
        ;; NB: `(sort > …)` does not reliably descend here — sort ascending then
        ;; reverse.
        remove-idxs (reverse (sort (into [] (mapcat (fn [op] (if (= (first op) :remove-at) [(nth op 2)] [])) ops))))
        after-remove (reduce (fn [cs i] (into [] (concat (take i cs) (drop (+ i 1) cs))))
                             (into [] old-children) remove-idxs)
        insert-ops (sort-by (fn [op] (nth op 3))
                            (filterv (fn [op] (= (first op) :insert)) ops))]
    (reduce (fn [cs op]
              (let [idx (nth op 3) sub (nth op 4)]
                (into [] (concat (take idx cs) [sub] (drop idx cs)))))
            after-remove insert-ops)))

(defn- positional-ops?
  "Whether this parent's structural ops are positional (index-based) rather
   than keyed — the two never mix for one parent (the diff picks one path)."
  [ops]
  (reduce (fn [_ op]
            (if (or (= (first op) :remove-at)
                    (and (= (first op) :insert) (nil? (nth op 2))))
              (reduced true) false))
          false ops))

(defn- rebuild-children
  "Rebuild one parent's child vector from its structural ops. Keyed ops use
   anchor-fill (minimal-move reconciliation); positional ops splice by index."
  [old-children ops]
  (if (positional-ops? ops)
    (rebuild-children-positional old-children ops)
  (let [removed (reduce (fn [s op] (if (= (first op) :remove) (conj s (nth op 2)) s))
                        #{} ops)
        survivors (filterv (fn [c] (not (contains? removed (node-key c)))) old-children)
        moves (filterv (fn [op] (= (first op) :move)) ops)
        inserts (filterv (fn [op] (= (first op) :insert)) ops)
        moved-keys (reduce (fn [s op] (conj s (nth op 2))) #{} moves)
        ;; index → node it must occupy
        placed (merge
                 (reduce (fn [m op]
                           (let [k (nth op 2) idx (nth op 3)
                                 node (first (filterv (fn [c] (= (node-key c) k)) survivors))]
                             (assoc m idx node)))
                         {} moves)
                 (reduce (fn [m op] (assoc m (nth op 3) (nth op 4))) {} inserts))
        ;; anchors: survivors that did not move, in their existing order
        anchors (filterv (fn [c] (not (contains? moved-keys (node-key c)))) survivors)
        total (+ (count anchors) (count placed))]
    (loop [i 0 ai 0 acc []]
      (if (= i total)
        acc
        (if (contains? placed i)
          (recur (+ i 1) ai (conj acc (get placed i)))
          (recur (+ i 1) (+ ai 1) (conj acc (nth anchors ai)))))))))

(defn- apply-structural [tree ops]
  ;; Group structural ops by parent path and apply them SHALLOWEST FIRST, in
  ;; wire order. Every path the differ emits under a list indexes that list's
  ;; NEW children (`keyed-child-ops` recurses with `(conj path i)`, i the new
  ;; index), so an inner parent's path is only valid AFTER its outer list has
  ;; been rebuilt. Deepest-first rebuilt `[1 0]` before the outer `:remove` of
  ;; child 0 — i.e. the OLD child 1, one row late — and the patch converged on
  ;; the wrong rows (measured 2026-10-01 in a consumer's day screen: a picker
  ;; under every row below a removed one kept an option the server dropped).
  (let [by-path (reduce (fn [m op]
                          (let [p (second op)]
                            (if (contains? m p) (assoc m p (conj (get m p) op))
                                (assoc m p [op]))))
                        {} ops)
        paths (sort-by count (into [] (keys by-path)))]
    (reduce (fn [t p]
              (update-at t p (fn [n]
                              (update-children n (fn [cs] (rebuild-children cs (get by-path p)))))))
            tree paths)))

(defn apply-ops
  "Apply patch ops to a tree, reconstructing the diff's target. The reference
   semantics the JS client mirrors: reconcile keyed children (anchor-fill),
   then patch attributes/text on the reordered tree."
  [ops tree]
  (let [structural (filterv structural-op? ops)
        deep (filterv (fn [op] (not (structural-op? op))) ops)
        reordered (apply-structural (dom-form tree) structural)
        patched (reduce apply-op reordered deep)]
    (normalize patched)))
