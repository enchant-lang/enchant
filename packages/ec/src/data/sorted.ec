(ns ec.data.sorted
  "A persistent sorted map on byte order: a B-tree with 64-way nodes.

   Keys are strings or byte buffers and order by their bytes
   (`ec.data.bytes/compare`). Insert, lookup and delete cost O(log n); a cursor
   seeks to a bound in O(log n) and steps in O(1) amortised, forward or back.
   `ec.data.store` and `ec.data.durable` keep write deltas here, and in-memory Datom stores use
   it directly.

   A bound is nil (unbounded) or [key inclusive?].")

(def ^:private NODE-MAX 64)

(def empty-tree
  "The empty map."
  {:leaf? true :ks [] :vs []})

(defn cmp
  "Byte order: negative, zero or positive."
  [a b]
  (ec.data.bytes/compare a b))

;; ── bounds ──────────────────────────────────────────────────────────────────

(defn above-lo?
  "Whether `k` satisfies lower bound `lo`."
  [k lo]
  (or (nil? lo)
      (let [c (cmp k (nth lo 0))] (if (nth lo 1) (>= c 0) (> c 0)))))

(defn below-hi?
  "Whether `k` satisfies upper bound `hi`."
  [k hi]
  (or (nil? hi)
      (let [c (cmp k (nth hi 0))] (if (nth hi 1) (<= c 0) (< c 0)))))

(defn empty-range?
  "Whether no key can satisfy both bounds."
  [lo hi]
  (and (some? lo) (some? hi)
       (let [c (cmp (nth lo 0) (nth hi 0))]
         (if (and (nth lo 1) (nth hi 1)) (> c 0) (>= c 0)))))

;; ── sorted vector search ────────────────────────────────────────────────────

(defn lower-index
  "First index in sorted vector `ks` whose key is >= k."
  [ks k]
  (loop [lo 0 hi (count ks)]
    (if (< lo hi)
      (let [mid (quot (+ lo hi) 2)]
        (if (neg? (cmp (nth ks mid) k)) (recur (inc mid) hi) (recur lo mid)))
      lo)))

(defn upper-index
  "First index in sorted vector `ks` whose key is > k."
  [ks k]
  (loop [lo 0 hi (count ks)]
    (if (< lo hi)
      (let [mid (quot (+ lo hi) 2)]
        (if (pos? (cmp (nth ks mid) k)) (recur lo mid) (recur (inc mid) hi)))
      lo)))

(defn- vins [v i x] (into (conj (subvec v 0 i) x) (subvec v i)))
(defn- vdel [v i] (into (subvec v 0 i) (subvec v (inc i))))

;; ── nodes ───────────────────────────────────────────────────────────────────
;; A leaf is {:leaf? true :ks [k..] :vs [v..]}. An inner node is
;; {:ks [sep..] :cs [child..]}: every key in child i is below sep i, and every
;; key in child i+1 is at or above it. Deletion only removes leaf entries, so a
;; leaf may run empty; separators stay valid bounds and cursors skip empties.

(defn- split-leaf [n]
  (let [ks (:ks n) c (count ks)]
    (if (<= c NODE-MAX)
      [n]
      (let [h (quot c 2) vs (:vs n)]
        [{:leaf? true :ks (subvec ks 0 h) :vs (subvec vs 0 h)}
         (nth ks h)
         {:leaf? true :ks (subvec ks h) :vs (subvec vs h)}]))))

(defn- split-inner [n]
  (let [cs (:cs n)]
    (if (<= (count cs) NODE-MAX)
      [n]
      (let [ks (:ks n) h (quot (count ks) 2)]
        [{:ks (subvec ks 0 h) :cs (subvec cs 0 (inc h))}
         (nth ks h)
         {:ks (subvec ks (inc h)) :cs (subvec cs (inc h))}]))))

(defn- node-put [n k v]
  (if (:leaf? n)
    (let [ks (:ks n) i (lower-index ks k)]
      (if (and (< i (count ks)) (= 0 (cmp (nth ks i) k)))
        [(assoc n :vs (assoc (:vs n) i v))]
        (split-leaf {:leaf? true :ks (vins ks i k) :vs (vins (:vs n) i v)})))
    (let [ks (:ks n) i (upper-index ks k) r (node-put (nth (:cs n) i) k v)]
      (if (= 1 (count r))
        [(assoc n :cs (assoc (:cs n) i (nth r 0)))]
        (split-inner {:ks (vins ks i (nth r 1))
                      :cs (vins (assoc (:cs n) i (nth r 0)) (inc i) (nth r 2))})))))

(defn put
  "`t` with `k` mapped to `v`."
  [t k v]
  (let [r (node-put t k v)]
    (if (= 1 (count r)) (nth r 0) {:ks [(nth r 1)] :cs [(nth r 0) (nth r 2)]})))

(defn del
  "`t` without key `k`."
  [t k]
  (if (:leaf? t)
    (let [ks (:ks t) i (lower-index ks k)]
      (if (and (< i (count ks)) (= 0 (cmp (nth ks i) k)))
        (assoc t :ks (vdel ks i) :vs (vdel (:vs t) i))
        t))
    (let [i (upper-index (:ks t) k)
          child (nth (:cs t) i)
          child2 (del child k)]
      (if (identical? child child2) t (assoc t :cs (assoc (:cs t) i child2))))))

(defn lookup
  "The value at `k`, or nil."
  [t k]
  (if (:leaf? t)
    (let [ks (:ks t) i (lower-index ks k)]
      (when (and (< i (count ks)) (= 0 (cmp (nth ks i) k)))
        (nth (:vs t) i)))
    (recur (nth (:cs t) (upper-index (:ks t) k)) k)))

;; ── cursors ─────────────────────────────────────────────────────────────────
;; A cursor is {:ns [node..] :is [index..]}: the path from the root to a leaf,
;; the child index at each inner node and the entry index at the leaf.

(defn- descend [ns is n last?]
  (if (:leaf? n)
    {:ns (conj ns n) :is (conj is (if last? (dec (count (:ks n))) 0))}
    (let [i (if last? (dec (count (:cs n))) 0)]
      (recur (conj ns n) (conj is i) (nth (:cs n) i) last?))))

(defn- settle
  "Move a cursor whose leaf index is outside its leaf to the next entry in
   the walking direction; nil past the end."
  [c fwd?]
  (loop [c c]
    (let [ns (:ns c) is (:is c) d (dec (count ns)) i (nth is d)]
      (if (if fwd? (< i (count (:ks (nth ns d)))) (>= i 0))
        c
        (let [l (loop [l (dec d)]
                  (cond
                    (neg? l) nil
                    (let [j (nth is l)] (if fwd? (< (inc j) (count (:cs (nth ns l)))) (pos? j))) l
                    :else (recur (dec l))))]
          (when (some? l)
            (let [j ((if fwd? inc dec) (nth is l))]
              (recur (descend (subvec ns 0 (inc l)) (assoc (subvec is 0 (inc l)) l j)
                              (nth (:cs (nth ns l)) j) (not fwd?))))))))))

(defn seek
  "A cursor at the first entry inside `bound`: forward from a lower bound,
   or backward (`fwd?` false) from an upper one. Nil when none."
  [t bound fwd?]
  (if (nil? bound)
    (settle (descend [] [] t (not fwd?)) fwd?)
    (let [k (nth bound 0) incl? (nth bound 1)
          pick (if fwd?
                 (fn [ks] (if incl? (lower-index ks k) (upper-index ks k)))
                 (fn [ks] (dec (if incl? (upper-index ks k) (lower-index ks k)))))
          child (if (or fwd? incl?) (fn [ks] (upper-index ks k)) (fn [ks] (lower-index ks k)))]
      (loop [n t ns [] is []]
        (if (:leaf? n)
          (settle {:ns (conj ns n) :is (conj is (pick (:ks n)))} fwd?)
          (let [i (child (:ks n))]
            (recur (nth (:cs n) i) (conj ns n) (conj is i))))))))

(defn cursor-key [c]
  (let [d (dec (count (:ns c)))] (nth (:ks (nth (:ns c) d)) (nth (:is c) d))))

(defn cursor-val [c]
  (let [d (dec (count (:ns c)))] (nth (:vs (nth (:ns c) d)) (nth (:is c) d))))

(defn advance
  "The cursor at the next entry in the walking direction, or nil."
  [c fwd?]
  (let [d (dec (count (:ns c)))]
    (settle (assoc c :is (update (:is c) d (if fwd? inc dec))) fwd?)))

(defn visit
  "Call (f k v) on each entry between `lo` and `hi`, in key order or in
   reverse when `rev?`, until f returns false."
  [t lo hi rev? f]
  (when-not (empty-range? lo hi)
    (let [fwd? (not rev?)
          inside? (if fwd? (fn [k] (below-hi? k hi)) (fn [k] (above-lo? k lo)))]
      (loop [c (seek t (if fwd? lo hi) fwd?)]
        (when (and c (inside? (cursor-key c)) (f (cursor-key c) (cursor-val c)))
          (recur (advance c fwd?))))))
  nil)
