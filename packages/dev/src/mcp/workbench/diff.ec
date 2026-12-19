;; dev.mcp.workbench.diff — True Multi-Hunk Unified Diff Engine (Pure Enchant).
;;
;; Computes minimal line-level edits (Myers / LCS with common prefix/suffix
;; trimming and anchor splitting for large files) and groups changes into
;; standard unified diff hunks with 3 lines of context.

(ns ^:native dev.mcp.workbench.diff
  "Pure-Enchant unified hunk diff builder for Workbench edits."
  (:require [clojure.string :as str]))

(defn- split-lines-exact [s]
  (let [t (or s "")]
    (if (empty? t)
      []
      (vec (str/split-lines t)))))

(defn- lcs-ops
  "Compute minimal line diff ops `[:eq a-idx b-idx] | [:del a-idx] | [:add b-idx]`
   between vectors `a` and `b` over index ranges `[a0 a1)` and `[b0 b1)`."
  [a b a0 a1 b0 b1]
  (let [na (- a1 a0)
        nb (- b1 b0)]
    (cond
      (and (= na 0) (= nb 0)) []
      (= na 0) (mapv (fn [j] [:add (+ b0 j)]) (range nb))
      (= nb 0) (mapv (fn [i] [:del (+ a0 i)]) (range na))
      ;; Guard against O(na*nb) blowup on massive unanchored diffs: split by unique matching lines first.
      (> (* na nb) 250000)
      (let [freq-a (frequencies (subvec a a0 a1))
            freq-b (frequencies (subvec b b0 b1))
            pos-b (loop [j b0 m {}]
                    (if (>= j b1)
                      m
                      (let [ln (nth b j)]
                        (recur (inc j) (if (and (= 1 (get freq-a ln)) (= 1 (get freq-b ln)))
                                         (assoc m ln j)
                                         m)))))
            ;; Patience-style anchor pairs in increasing order of b-index
            pairs (loop [i a0 last-j -1 acc []]
                    (if (>= i a1)
                      acc
                      (let [j (get pos-b (nth a i))]
                        (if (and j (> j last-j))
                          (recur (inc i) j (conj acc [i j]))
                          (recur (inc i) last-j acc)))))]
        (if (empty? pairs)
          ;; No unique anchors: emit delete-then-add block cleanly
          (vec (concat (mapv (fn [i] [:del i]) (range a0 a1))
                       (mapv (fn [j] [:add j]) (range b0 b1))))
          (loop [ps pairs cur-a a0 cur-b b0 acc []]
            (if (empty? ps)
              (vec (concat acc (lcs-ops a b cur-a a1 cur-b b1)))
              (let [[ai bj] (first ps)
                    seg (if (> (* (- ai cur-a) (- bj cur-b)) 250000)
                          (vec (concat (mapv (fn [i] [:del i]) (range cur-a ai))
                                       (mapv (fn [j] [:add j]) (range cur-b bj))))
                          (lcs-ops a b cur-a ai cur-b bj))]
                (recur (rest ps) (inc ai) (inc bj)
                       (conj (vec (concat acc seg)) [:eq ai bj])))))))
      :else
      ;; Standard DP LCS table over trimmed sub-ranges (fast for <= 250k cells)
      (let [w (inc nb)
            dp (loop [i (dec na)
                      next-row (vec (repeat w 0))
                      rows (list (vec (repeat w 0)))]
                 (if (< i 0)
                   (vec rows)
                   (let [ai (nth a (+ a0 i))
                         cur (loop [j (dec nb) acc (list 0)]
                               (if (< j 0)
                                 (vec acc)
                                 (let [v (if (= ai (nth b (+ b0 j)))
                                           (inc (nth next-row (inc j)))
                                           (max (nth next-row j) (first acc)))]
                                   (recur (dec j) (conj acc v)))))]
                     (recur (dec i) cur (conj rows cur)))))]
        (loop [i 0 j 0 ops []]
          (cond
            (and (>= i na) (>= j nb)) ops
            (>= i na) (recur i (inc j) (conj ops [:add (+ b0 j)]))
            (>= j nb) (recur (inc i) j (conj ops [:del (+ a0 i)]))
            (= (nth a (+ a0 i)) (nth b (+ b0 j)))
            (recur (inc i) (inc j) (conj ops [:eq (+ a0 i) (+ b0 j)]))
            (>= (nth (nth dp (inc i)) j) (nth (nth dp i) (inc j)))
            (recur (inc i) j (conj ops [:del (+ a0 i)]))
            :else
            (recur i (inc j) (conj ops [:add (+ b0 j)]))))))))

(defn- group-hunks
  "Group diff ops into hunk ranges `[start-op end-op]` with `ctx` context lines."
  [ops ctx]
  (let [n (count ops)
        change-idxs (vec (keep-indexed (fn [i op] (when (not= :eq (first op)) i)) ops))]
    (if (empty? change-idxs)
      []
      (loop [xs (rest change-idxs)
             cur-s (max 0 (- (first change-idxs) ctx))
             cur-e (min n (+ (first change-idxs) ctx 1))
             acc []]
        (if (empty? xs)
          (conj acc [cur-s cur-e])
          (let [idx (first xs)
                ns (max 0 (- idx ctx))
                ne (min n (+ idx ctx 1))]
            (if (<= ns cur-e)
              (recur (rest xs) cur-s (max cur-e ne) acc)
              (recur (rest xs) ns ne (conj acc [cur-s cur-e])))))))))

(defn- format-hunk [a b ops s e]
  (let [slice (subvec ops s e)
        a-idxs (keep (fn [op] (case (first op) (:eq :del) (second op) nil)) slice)
        b-idxs (keep (fn [op] (case (first op) :eq (nth op 2) :add (second op) nil)) slice)
        a-cnt (count a-idxs)
        b-cnt (count b-idxs)
        a-start (if (seq a-idxs) (inc (first a-idxs)) 1)
        b-start (if (seq b-idxs) (inc (first b-idxs)) 1)
        hdr (str "@@ line " a-start " (-" a-start "," a-cnt " +" b-start "," b-cnt ") @@")
        body (mapv (fn [op]
                     (case (first op)
                       :eq  (str "  " (nth a (second op)))
                       :del (str "- " (nth a (second op)))
                       :add (str "+ " (nth b (second op)))))
                   slice)]
    (vec (cons hdr body))))

(defn build-diff-lines
  "Compute concise unified multi-hunk diff lines for `before` -> `after`
   with `context` lines of surrounding context (default 3)."
  ([before after] (build-diff-lines before after 3))
  ([before after context]
   (let [a (split-lines-exact before)
         b (split-lines-exact after)
         na (count a)
         nb (count b)
         ctx (max 0 (int (or context 3)))
         pre (loop [i 0]
               (if (and (< i na) (< i nb) (= (nth a i) (nth b i)))
                 (recur (inc i))
                 i))
         suf (loop [i 0]
               (if (and (< (+ pre i) na) (< (+ pre i) nb)
                        (= (nth a (- na 1 i)) (nth b (- nb 1 i))))
                 (recur (inc i))
                 i))]
     (if (and (= pre na) (= pre nb))
       []
       (let [a1 (- na suf)
             b1 (- nb suf)
             ;; Include up to `ctx` leading/trailing equal lines so hunks get real context
             pre-ctx (min pre ctx)
             suf-ctx (min suf ctx)
             lead-ops (mapv (fn [k] [:eq (+ (- pre pre-ctx) k) (+ (- pre pre-ctx) k)]) (range pre-ctx))
             mid-ops (lcs-ops a b pre a1 pre b1)
             trail-ops (mapv (fn [k] [:eq (+ a1 k) (+ b1 k)]) (range suf-ctx))
             all-ops (vec (concat lead-ops mid-ops trail-ops))
             hunks (group-hunks all-ops ctx)]
         (vec (mapcat (fn [[s e]] (format-hunk a b all-ops s e)) hunks)))))))
