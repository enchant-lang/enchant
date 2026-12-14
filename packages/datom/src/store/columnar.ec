(ns datom.store.columnar
  "Layer 1: Schema-Driven Columnar SoA Projection + Fused x86_64 Query JIT (Frontier 3).

   Combines:
     - Lazy snapshot-cached columnar projections (`ec.col/build` via Shape-Direct transposition)
     - Branchless SIMD-friendly equality scans (`sum-where`, `count-where`)
     - Runtime DBSP-to-JIT fused x86_64 native kernels (`compile-query`, `run-compiled-query`)
       that stay live across `O(Delta)` mutations with zero recompilation."
  (:require [datom.store.slab :as slab]))

(defonce ^:private !cache (atom {}))

(defn project
  "Return the cached columnar table handle for `[snapshot-key schema]`, building
   it lazily from `(entities-fn)` on cache miss (and evicting stale entries for
   the same schema when `snapshot-key` advances)."
  ([snapshot-key schema entities-fn]
   (project snapshot-key schema :id entities-fn))
  ([snapshot-key schema id-kw entities-fn]
   (let [cache-key [snapshot-key schema]
         hit (get @!cache cache-key)]
     (if hit
       hit
       (let [entities (entities-fn)
             tbl-id (ec.col/build entities schema id-kw)
             entry {:tbl-id tbl-id :snapshot snapshot-key :schema schema :count (count entities)}]
         (swap! !cache (fn [m]
                         (let [pruned (reduce (fn [acc [k v]]
                                                (if (= (:schema v) schema)
                                                  acc
                                                  (assoc acc k v)))
                                              {}
                                              m)]
                           (assoc pruned cache-key entry))))
         entry)))))

(defn sum-where
  "Branchless SIMD-friendly sum of `sum-col` over rows matching flat `preds` (`[:k v ...]`)."
  [proj sum-col preds]
  (ec.col/query-sum (if (map? proj) (:tbl-id proj) proj) sum-col preds))

(defn count-where
  "Branchless SIMD-friendly count of rows matching flat `preds` (`[:k v ...]`)."
  [proj preds]
  (ec.col/query-count (if (map? proj) (:tbl-id proj) proj) preds))

(defn compile-query
  "Compile a declarative query `(sum-col-or-nil, [[col op val] ...])` directly into
   a fused x86_64 RX machine-code kernel (`Frontier 3`). Supports `:=`, `:!=`,
   `:>`, `:>=`, `:<`, `:<=`. Stays live across `ec.col/apply-deltas!` updates."
  [proj sum-col preds]
  (let [tid (if (map? proj) (:tbl-id proj) proj)
        qid (ec.col/compile-query tid sum-col preds)]
    {:col/query-id qid :col/tbl-id tid :col/sum-col sum-col :col/preds preds}))

(defn run-compiled-query
  "Execute a compiled x86_64 fused query kernel against live columnar buffers."
  [compiled-q]
  (ec.col/run-compiled-query (if (map? compiled-q) (:col/query-id compiled-q) compiled-q)))

(defn export-slab!
  "Export this columnar projection to a zero-copy cross-process `ECSLAB01` file."
  [proj path]
  (slab/export-columnar (if (map? proj) (:tbl-id proj) proj) path))

(defn clear-cache!
  []
  (reset! !cache {}))

(defn query-info
  "Inspect compiled query kernel metadata `{:avx2? bool :code-bytes n :preds k}`."
  [compiled-q]
  (ec.col/query-info (if (map? compiled-q) (:col/query-id compiled-q) compiled-q)))

(defn arm64-kernel-words
  "Return the emitted AArch64 (ARM64) machine-code instruction words for `compiled-q`."
  [compiled-q]
  (ec.col/arm64-kernel-words (if (map? compiled-q) (:col/query-id compiled-q) compiled-q)))
