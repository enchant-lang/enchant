(ns live.dimension
  "The Unified 'New Dimension' Engine — End-to-End O(Delta) Reactive Dataflow.

   Synthesizes the full modular hierarchy into one declarative runtime:
     - Layer 1 (`datom.change.dbsp`, `datom.store.columnar`, `datom.store.slab`, `datom.db.multiverse`)
     - Layer 2 (`live.frozen`, `live.dual-view`, `live.view-compiler`,
                `live.wire-patch`, `live.self-evolving`)
     - Frontier 1: Wire-Compiled 12-byte Slot Patching (`:wire-views`)
     - Frontier 2: O(Delta) Time-Travel & Zero-Copy Multiverse (`datom.db.multiverse`)
     - Frontier 3: DBSP-to-JIT Fused x86_64 Query Kernels (`compile-query`)
     - Frontier 4: Zero-Copy Cross-Process `mmap` Slab Export (`export-slab!`)
     - Frontier 5: Runtime-Guided Auto-Specialization (`query-sum-adaptive`)"
  (:require [datom.change.dbsp :as dbsp]
            [datom.store.columnar :as col]
            [datom.store.slab :as slab]
            [live.dual-view :as dual]
            [live.view-compiler :as vc]
            [live.wire-patch :as wp]
            [live.self-evolving :as se]
            [live.frozen :as frozen]))

(defn create-engine
  "Create a unified reactive dataflow engine:
     {:entities   [...]          initial entity maps (ShapeMaps)
      :schema     [:kind ...]    columnar analytical schema
      :id-kw      :id            entity primary key
      :views      {:docs view1}  map of view-key -> `defview` descriptor
      :wire-views {:rows wtpl}   optional Frontier 1 wire-patch templates
      :jit-threshold 3           optional Frontier 5 auto-JIT threshold}"
  [{:keys [entities schema id-kw views wire-views jit-threshold]}]
  (let [stream (dbsp/create-stream entities schema (or id-kw :id))
        view-entries (vec (map (fn [[vk v]] [vk v (:read-set v)]) (or views {})))
        wire-entries (vec (map (fn [[wk wt]] [wk wt (:read-set wt)]) (or wire-views {})))
        all-read-attrs (reduce (fn [acc [_ _ rs]] (into acc rs))
                               (reduce (fn [acc [_ _ rs]] (into acc rs)) #{} view-entries)
                               wire-entries)
        view-states (atom (reduce (fn [acc [vk view]]
                                    (assoc acc vk (dual/update-live view nil entities)))
                                  {}
                                  (or views {})))
        col-id (:col-id stream)
        adaptive-runner (se/create-adaptive-runner col-id (or jit-threshold 3))]
    {:stream stream
     :col-id col-id
     :adaptive-runner adaptive-runner
     :views (or views {})
     :wire-views (or wire-views {})
     :view-entries view-entries
     :wire-entries wire-entries
     :all-read-attrs all-read-attrs
     :view-states view-states}))

(defn ssr-page
  "Render initial HTTP GET HTML for `view-key` using pre-compiled static HTML
   templates inside a request-scoped bump arena."
  [engine view-key]
  (frozen/with-request-arena
    (fn []
      (let [view (get (:views engine) view-key)
            items (dbsp/current-entities (:stream engine))]
        (dual/render-ssr view items)))))

(defn query-sum
  "Run a branchless SIMD columnar sum over the O(Delta)-maintained SoA store."
  [engine sum-col preds]
  (dbsp/query-sum (:stream engine) sum-col preds))

(defn query-count
  "Run a branchless SIMD columnar count over the O(Delta)-maintained SoA store."
  [engine preds]
  (dbsp/query-count (:stream engine) preds))

(defn compile-query
  "Frontier 3: Compile a declarative columnar query `(sum-col, [[col op val] ...])`
   directly into a live fused x86_64 RX machine-code kernel over this engine."
  [engine sum-col preds]
  (col/compile-query (:col-id engine) sum-col preds))

(defn run-compiled-query
  "Execute a Frontier 3 compiled x86_64 kernel against this engine's live columns."
  [compiled-q]
  (col/run-compiled-query compiled-q))

(defn query-sum-adaptive
  "Frontier 5 + 3: Execute a columnar sum query that auto-promotes to a fused
   x86_64 native kernel once hot (or immediately for range predicates)."
  [engine sum-col preds]
  (se/run-adaptive-sum (:adaptive-runner engine) sum-col preds))

(defn export-slab!
  "Frontier 4: Export this engine's live columnar table to a zero-copy `ECSLAB01`
   mmap file for instant cross-process attachment."
  [engine path]
  (slab/export-columnar (:col-id engine) path))

(defn- any-attr-in-set?
  [deltas attr-set]
  (let [n (count deltas)]
    (loop [i 0]
      (if (< i n)
        (if (contains? attr-set (nth (nth deltas i) 1))
          true
          (recur (inc i)))
        false))))

(defn transact!
  "Ingest Datom deltas `[[eid attr val added?] ...]` and propagate them end-to-end:
     1. O(Delta) in-place update of the columnar SoA store (live x86_64 kernels stay valid!).
     2. O(1) union read-set fast-path — skips ALL view work on irrelevant writes.
     3. O(Delta) incremental DOM patches for affected `dual-view`s AND 12-byte
        Frontier 1 wire-patch frames for affected `:wire-views`."
  [engine deltas]
  (let [tx-res (dbsp/transact-deltas! (:stream engine) deltas)]
    (if-not (any-attr-in-set? deltas (:all-read-attrs engine))
      {:tx (:tx tx-res)
       :applied (:applied tx-res)
       :changed-attrs (:changed-attrs tx-res)
       :patches {}
       :wire-patches {}
       :skipped (into (set (keys (:views engine))) (keys (:wire-views engine)))}
      (let [changed-attrs (:changed-attrs tx-res)
            entries (:view-entries engine)
            ne (count entries)
            wentries (:wire-entries engine)
            nw (count wentries)
            items (when (> ne 0) (dbsp/current-entities (:stream engine)))
            prev-states @(:view-states engine)
            [next-states patches skipped1]
            (loop [i 0 ns prev-states ps {} sk #{}]
              (if (< i ne)
                (let [entry (nth entries i)
                      vk (nth entry 0)
                      view (nth entry 1)
                      rs (nth entry 2)]
                  (if (or (nil? rs) (empty? rs) (any-attr-in-set? deltas rs))
                    (let [st (dual/update-live view (get ns vk) items)]
                      (recur (inc i)
                             (assoc ns vk st)
                             (assoc ps vk (:ops st))
                             sk))
                    (recur (inc i) ns ps (conj sk vk))))
                [ns ps sk]))
            [wire-patches skipped2]
            (loop [i 0 wp-map {} sk skipped1]
              (if (< i nw)
                (let [entry (nth wentries i)
                      wk (nth entry 0)
                      wtpl (nth entry 1)
                      rs (nth entry 2)]
                  (if (or (nil? rs) (empty? rs) (any-attr-in-set? deltas rs))
                    (recur (inc i)
                           (assoc wp-map wk (wp/encode-slot-patches-batch wtpl deltas))
                           sk)
                    (recur (inc i) wp-map (conj sk wk))))
                [wp-map sk]))]
        (when (> ne 0)
          (reset! (:view-states engine) next-states))
        {:tx (:tx tx-res)
         :applied (:applied tx-res)
         :changed-attrs changed-attrs
         :patches patches
         :wire-patches wire-patches
         :skipped skipped2}))))

(defn attach-conn!
  "Bridge a live `datom.conn` commit stream directly into this `live.dimension`
   engine, passing `:all-read-attrs` to `datom.conn/listen!` so irrelevant
   transactions never even wake the engine actor!"
  ([engine conn] (attach-conn! engine conn nil))
  ([engine conn on-patch]
   (dbsp/attach-conn!
     (:stream engine)
     conn
     {:attrs (:all-read-attrs engine)
      :on-delta (fn [_tx-res deltas]
                  (let [res (transact! engine deltas)]
                    (when (and on-patch (or (seq (:patches res)) (seq (:wire-patches res))))
                      (on-patch res))))})))
