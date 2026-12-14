(ns bench.test-ecosystem-frontiers
  "End-to-end verification of the productized 3-layer modular hierarchy across
   Frontiers 1–5 and Enchant Live (`live.dimension`, `live.app`, `live.socket`)."
  (:require [clojure.string :as str]
            [datom.store.columnar :as col]
            [datom.store.slab :as slab]
            [datom.db.multiverse :as dm]
            [live.multiverse :as lmv]
            [live.wire-patch :as wp]
            [live.self-evolving :as se]
            [live.dimension :as dim]
            [live.app :as app]
            [live.socket :as sock]))

(defn assert-eq [label got want]
  (if (= got want)
    (println (str "  [PASS] " label " => " got))
    (throw (str "ASSERT FAILED: " label " | got=" got " want=" want))))

(println "=== ECOSYSTEM INTEGRATION TEST: MODULAR HIERARCHY (FRONTIERS 1–5) ===")

;; 1. Frontier 1: Wire-patch escaping + SSR mount HTML
(let [tpl (wp/compile-wire-template {:id "tasks" :tag :tr
                                     :holes [{:attr :title} {:attr :status}]})
      escaped (wp/encode-slot-patches tpl [[7 :title "a|b\nc\\d" true]])
      mount-html (wp/render-wire-mount-html tpl [{:id 7 :title "Ship" :status :open}] :id)]
  (assert-eq "wire-patch delimiter escaping" escaped "S|7|0|a\\pb\\nc\\\\d\n")
  (assert-eq "wire-view-result? predicate" (wp/wire-view-result? {:live/wire-view tpl :items []}) true)
  (assert-eq "render-wire-mount-html embeds runtime" (str/includes? mount-html "__ecWirePatch") true))

;; 2. Frontier 2 + 1: datom.db.multiverse + live.multiverse/rewind-with-wire-patch!
(let [tpl (wp/compile-wire-template {:id "mv" :tag :tr :holes [{:attr :score}]})
      w (dm/create-world [{:id 1 :score 10} {:id 2 :score 20}] [:score] :id)
      _ (dm/transact! w [[1 :score 99 true]])
      rw (lmv/rewind-with-wire-patch! w tpl 0)]
  (assert-eq "multiverse rewind restored entity score" (:score (dm/get-entity w 1)) 10)
  (assert-eq "rewind-with-wire-patch! emitted inverse frame" (get-in rw [:wire :frame]) "S|1|0|10\n"))

;; 3. Frontier 1 + 3 + 4 + 5 unified inside live.dimension
(let [entities [{:id 1 :status :open :priority 4 :score 100}
                {:id 2 :status :open :priority 2 :score 50}
                {:id 3 :status :done :priority 5 :score 200}]
      wtpl (wp/compile-wire-template {:id "dim-wire" :tag :tr :holes [{:attr :status} {:attr :score}]})
      eng (dim/create-engine {:entities entities
                              :schema [:status :priority :score]
                              :id-kw :id
                              :wire-views {:rows wtpl}
                              :jit-threshold 2})
      ;; Frontier 5 range-op immediate JIT promotion fix (call 1 exact!)
      r-range (dim/query-sum-adaptive eng :score [[:status := :open] [:priority :>= 3]])
      ;; Frontier 3 explicit compiled kernel stays live across dim/transact!
      cq (dim/compile-query eng :score [[:status := :open] [:priority :>= 3]])
      tx-res (dim/transact! eng [[1 :score 250 true]])
      after-delta (dim/run-compiled-query cq)
      ;; Frontier 4 zero-copy slab export + attach via datom.store.slab facade
      slab-path "/tmp/ec_eco_test.slab"
      _ (dim/export-slab! eng slab-path)
      attached (slab/attach slab-path)
      slab-sum (slab/sum-where attached :score [:status :open])]
  (assert-eq "dimension adaptive range query exact on call 1" (:value r-range) 100)
  (assert-eq "dimension adaptive range query promoted immediately" (:tier r-range) :promoted-to-jit-fused-x64)
  (assert-eq "dimension transact! emitted Frontier 1 wire-patch" (get-in tx-res [:wire-patches :rows :frame]) "S|1|1|250\n")
  (assert-eq "Frontier 3 compiled kernel live after transact!" after-delta 250)
  (assert-eq "Frontier 4 datom.store.slab zero-copy sum" slab-sum 300))

;; 4. Frontier 5: live.self-evolving/hot-reload-module! safety gate
(let [g (se/create-graph)
      _ (se/register-module! g :m/calc "(ns m.calc)\n(defn f [x] (+ x 1))")
      _ (se/register-view-deps! g :view/kpi ["f"])
      bad (se/hot-reload-module! g :m/calc "(ns m.calc)\n(defn f [x y] (+ x y))")
      good (se/hot-reload-module! g :m/calc "(ns m.calc)\n(defn f [x] (+ x 2))")]
  (assert-eq "anf-available? true" (se/anf-available?) true)
  (assert-eq "hot-reload rejects arity drift" (:reloaded? bad) false)
  (assert-eq "hot-reload accepts safe edit" (:reloaded? good) true)
  (assert-eq "hot-reload identifies affected view" (:affected-views good) [:view/kpi]))

(println "=== ALL ECOSYSTEM INTEGRATION ASSERTIONS PASSED ===")
