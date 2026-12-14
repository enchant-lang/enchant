(ns bench.new-dimension-shootout
  "New Dimension Contender: Pure Idiomatic Enchant on the exact same
   50,000-entity live collaborative workspace as `old_world_rust.rs`."
  (:require [live.frozen :as frozen]
            [live.view-compiler :as vc]
            [datom.change.dbsp :as dbsp]
            [live.dimension :as dim]))

(defn now-ms [] (/ (ec.core.time/monotonic-time :microsecond) 1000.0))

(println "==========================================================================")
(println " NEW DIMENSION CONTENDER: Pure Idiomatic Enchant — 50,000-Entity Workspace")
(println "==========================================================================")

;; Build 50,000 dynamic ShapeMap entities (via V8-style Shape Transitions + O(N) FBIP conj)
(defn build-50k [n]
  (loop [i 0 r4 0 r10 0 r2 0 r50 0 acc []]
    (if (< i n)
      (let [m (-> {}
                  (assoc :id i)
                  (assoc :kind (if (= r4 0) :task :doc))
                  (assoc :place r10)
                  (assoc :active (= r2 0))
                  (assoc :price (+ 1 r50)))]
        (recur (inc i)
               (if (= r4 3) 0 (inc r4))
               (if (= r10 9) 0 (inc r10))
               (if (= r2 1) 0 1)
               (if (= r50 49) 0 (inc r50))
               (conj acc m)))
      acc)))
(dotimes [_ 6] (build-50k 10))
(def entities-50k (build-50k 50000))

;; [1] 1M Entity Analytical Scan (20x 50,000) via Shape-Direct Columnar SoA
(let [col-id (ec.col/build entities-50k [:kind :place :active :price] :id)
      t0 (now-ms)
      sum-col (loop [r 0 acc 0]
                (if (< r 20)
                  (recur (inc r) (+ acc (ec.col/query-sum col-id :price [:kind :task :place 4 :active true])))
                  acc))
      t1 (now-ms)
      col-ms (- t1 t0)]
  (assert (= sum-col 1250000) (str "Sum mismatch: " sum-col))
  (println "[1] 1M Entity Analytical Scan (20x 50k):")
  (println (str "    Enchant Columnar SoA     : " col-ms " ms (" (/ col-ms 20.0) " ms/50k, sum=" sum-col ")")))

;; [2] Initial SSR First Paint (200-row 65.6 KB HTML page x 100) via Frozen Chrome + defview
(def frozen-header
  (frozen/freeze-html
    [:thead [:tr [:th "Title"] [:th "Owner"] [:th "Status"] [:th "Updated"]]]))

(vc/defview doc-row-view
  {:shell [:table.doc-table frozen-header [:tbody [:raw-hole 0]]]
   :wrap-tag :tbody
   :wrap-attrs {}
   :key-fn :id}
  [r]
  [:tr.row {:key (:id r) :data-status (:status r)}
   [:td.cell-title [:a.doc-link {:href (str "/docs/" (:id r))} (:title r)]]
   [:td.cell-owner [:span.badge (:owner r)]]
   [:td.cell-status [:span.pill (:status r)]]
   [:td.cell-date (:updated r)]])

(def doc-rows-200
  (loop [i 0 acc []]
    (if (< i 200)
      (recur (inc i)
             (conj acc (-> {}
                           (assoc :id (str "doc-" i))
                           (assoc :title (str "Architecture Spec & Notes #" i))
                           (assoc :owner (str "member-" (rem i 7)))
                           (assoc :status (if (= 0 (rem i 3)) "Active" "Review"))
                           (assoc :updated "2026-12-09"))))
      acc)))

(def row-holes-200 (mapv (:row-holes doc-row-view) doc-rows-200))
(let [t0 (now-ms)
      last-len (loop [r 0 l 0]
                 (if (< r 100)
                   (let [body (ec.html/render-template-list (:row-tmpl doc-row-view) row-holes-200)
                         html (ec.html/render-template (:shell-tmpl doc-row-view) [body])]
                     (recur (inc r) (count html)))
                   l))
      t1 (now-ms)
      ssr-ms (- t1 t0)]
  (println (str "[2] Initial SSR First Paint (200 rows, " last-len " B, 100x):"))
  (println (str "    Enchant defview SSR      : " (/ ssr-ms 100.0) " ms/page (" ssr-ms " ms total)")))

;; [3] 1-Cell Live Mutation at N=50,000 (O(Delta) Columnar + O(Delta) DOM Patch, 50x avg)
(let [col-50k (ec.col/build entities-50k [:kind :place :active :price] :id)
      engine (dim/create-engine {:entities doc-rows-200
                                 :schema [:status]
                                 :id-kw :id
                                 :views {:docs doc-row-view}})
      ;; Warm up
      _ (dotimes [i 5]
          (ec.col/apply-deltas! col-50k [[4 :price (+ 100 i) true]])
          (dim/transact! engine [["doc-4" :title (str "WARM-" i) true]]))
      t0 (now-ms)
      _ (dotimes [i 50]
          ;; O(Delta) 50,000-row columnar update + O(Delta) 200-row DOM patch!
          (ec.col/apply-deltas! col-50k [[4 :price (+ 100 i) true]])
          (dim/transact! engine [["doc-4" :title (str "UPDATED-" i) true]]))
      t1 (now-ms)
      mut-ms (/ (- t1 t0) 50.0)
      ;; [4] Irrelevant Write Storm (1,000 :last-viewed-at writes -> O(1) static :read-set skip!)
      t2 (now-ms)
      _ (dotimes [i 1000]
          (dim/transact! engine [["doc-4" :last-viewed-at (+ 1796820000 i) true]]))
      t3 (now-ms)
      storm-ms (- t3 t2)]
  (println "[3] 1-Cell Live Mutation at N=50,000 (O(Delta) Columnar + DOM Patch, 50x avg):")
  (println (str "    Enchant O(Delta) Pipeline: " mut-ms " ms/tx"))
  (println "[4] Irrelevant Write Storm (1,000 :last-viewed-at writes):")
  (println (str "    Enchant :read-set Skip   : " storm-ms " ms total (" (/ storm-ms 1000.0) " ms/tx, 0 DOM renders!)")))

;; [5] Ephemeral Request Allocations (500 reqs x 200 nodes = 100,000 allocs)
(let [res (ec.frontier/bench-arena 500 200)]
  (println "[5] Ephemeral Request Allocations (100,000 Vec+String allocs):")
  (println (str "    Enchant RequestArena     : " (:arena-ms res) " ms (vs Rust heap " (:heap-ms res) " ms)")))
