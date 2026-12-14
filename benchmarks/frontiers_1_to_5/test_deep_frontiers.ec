(ns bench.test-deep-frontiers
  "End-to-end verification of all Deep Frontiers (1, 2, 4.5, 5) + Dev Pin integration."
  (:require [live.wire-patch :as wp]
            [datom.db.multiverse :as mv]
            [datom.store.slab :as slab]
            [live.self-evolving :as se]
            [live.dev-pin :as pin]))

(defn assert-eq [label got want]
  (if (= got want)
    (println (str "  [PASS] " label " => " got))
    (throw (str "ASSERT FAILED: " label " | got=" got " want=" want))))

(println "=== DEEP FRONTIERS VERIFICATION (1, 2, 4.5, 5 + DEV-PIN) ===")

;; 1. Frontier 1 Deep: Bi-directional wire decoding + Offline Slot CRDT merge
(let [tpl (wp/compile-wire-template {:id "crdt" :tag :tr :holes [{:attr :title} {:attr :status}]})
      orig [[42 :title "Ship|Fast\nNow\\1" true] [42 :status "done" true]]
      frame (wp/encode-slot-patches tpl orig)
      decoded (wp/decode-slot-patches tpl frame)
      merged (wp/merge-offline-slot-crdt [[42 :title "Server Title" true] [42 :status "open" true]]
                                         [[42 :status "done" true]]
                                         :client-wins)]
  (assert-eq "bi-directional wire encode -> decode round-trip" decoded orig)
  (assert-eq "offline slot CRDT preserves disjoint + client-wins" (count merged) 2))

;; 2. Frontier 2 Deep: Temporal Diffing (visual git blame) + Speculative Commit
(let [w (mv/create-world [{:id 1 :score 10 :status :open}] [:score :status] :id)
      _ (mv/transact! w [[1 :score 50 true]])
      _ (mv/transact! w [[1 :score 90 true] [1 :status :done true]])
      tdiff (mv/temporal-diff w 0 2)
      ;; Speculative commit: reject negative score, accept positive score
      b-bad (mv/fork-branch w "bad-click")
      _ (mv/branch-transact! b-bad [[1 :score -5 true]])
      r-bad (mv/speculative-commit! w b-bad (fn [br] (if (< (:score (mv/branch-get br 1)) 0)
                                                       {:ok? false :reason :negative-score}
                                                       {:ok? true})))
      b-good (mv/fork-branch w "good-click")
      _ (mv/branch-transact! b-good [[1 :score 120 true]])
      r-good (mv/speculative-commit! w b-good (fn [br] (if (< (:score (mv/branch-get br 1)) 0)
                                                         {:ok? false :reason :negative-score}
                                                         {:ok? true})))]
  (assert-eq "temporal-diff tx0->tx2 net changes" (count tdiff) 2)
  (assert-eq "speculative-commit rejects invalid overlay" (:committed? r-bad) false)
  (assert-eq "speculative-commit commits valid overlay" (:committed? r-good) true)
  (assert-eq "world reflects only valid speculative commit" (:score (mv/get-entity w 1)) 120))

;; 3. Frontier 4.5 Deep: Crash-proof blue/green handoff + Polyglot /dev/shm Ring
(let [col-id (ec.col/build [{:id 1 :score 100} {:id 2 :score 250}] [:score] :id)
      _ (slab/checkpoint-columnar! col-id :demo-app)
      attached (slab/handoff-attach :demo-app)
      sum-v (slab/sum-where attached :score [])
      ;; Also publish 100 deltas to /dev/shm/ec_deep_polyglot.ring for Python 3 reader!
      ring (slab/ring-create "/dev/shm/ec_deep_polyglot.ring" 256)
      ds (loop [i 0 acc []] (if (>= i 100) acc (recur (+ i 1) (conj acc [(+ 1000 i) :score (* (+ i 1) 10) true]))))
      seq-end (slab/ring-publish! ring ds)]
  (assert-eq "blue/green /dev/shm handoff sum" sum-v 350)
  (assert-eq "polyglot ring published 100 deltas" seq-end 100))

;; 4. Frontier 5 Deep: Executable Architectural Invariants + Shadow Canary + Dev Pin
(let [g (se/create-graph)
      _ (se/register-module! g :app/views "(ns app.views)\n(defn render-card [x] (+ x 1))")
      _ (se/add-invariant! g {:id :no-io-in-views :mod :app/views :rule :forbid-callees :callees #{"spit" "sh"}})
      _ (pin/register-dimension-graph! g)
      w (mv/create-world [{:id 1 :score 10}] [:score] :id)
      ;; Violates :no-io-in-views invariant!
      r-inv-fail (se/shadow-canary-reload! g w :app/views
                   "(ns app.views)\n(defn render-card [x] (spit \"/tmp/x\" x))"
                   (fn [_shadow] {:ok? true}))
      ;; Passes invariant, fails shadow canary!
      r-canary-fail (se/shadow-canary-reload! g w :app/views
                      "(ns app.views)\n(defn render-card [x] (+ x 2))"
                      (fn [_shadow] {:ok? false :reason :latency-regression}))
      ;; Passes BOTH invariant and shadow canary!
      r-pass (se/shadow-canary-reload! g w :app/views
               "(ns app.views)\n(defn render-card [x] (+ x 2))"
               (fn [shadow]
                 (mv/branch-transact! shadow [[1 :score 99 true]])
                 {:ok? (= 99 (:score (mv/branch-get shadow 1)))}))]
  (assert-eq "executable architecture blocks IO in views" (:stage r-inv-fail) :invariant-gate)
  (assert-eq "shadow canary blocks regressing reload" (:stage r-canary-fail) :shadow-canary-failed)
  (assert-eq "shadow canary approves clean reload" (:reloaded? r-pass) true)
  (assert-eq "live world untouched by shadow canary" (:score (mv/get-entity w 1)) 10))

(println "=== ALL DEEP FRONTIERS ASSERTIONS PASSED ===")
