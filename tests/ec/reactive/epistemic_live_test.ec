(ns reactive.epistemic-live-test
  (:require [clojure.string :as str]
            [datom :as d]
            [datom.change.dbsp.epistemic :as epi]
            [dev.test :as t]
            [live.epistemic :as lepi]
            [rig.mesh.inspect :as minspect]))

(def schema
  [{:db/ident :cust/name :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :cust/arr  :db/valueType :db.type/long   :db/cardinality :db.cardinality/one}
   {:db/ident :cust/appt :db/valueType :db.type/string :db/cardinality :db.cardinality/one}])

(let [conn (d/connect schema)
      r0 (d/transact! conn [{:db/id -1 :cust/name "Alice" :cust/arr 12000}
                            {:db/id -2 :cust/name "Bob"   :cust/arr 8000}])
      alice-id (get (:tempids r0) -1)
      bob-id (get (:tempids r0) -2)
      q '[:find ?e ?name ?arr
          :where
          [?e :cust/name ?name]
          [?e :cust/arr ?arr]
          [:not [?e :cust/appt _]]]
      ;; Alice's calendar expires at t=5000; Bob stays healthy
      ev0 (epi/materialize (d/db conn) q
                           {:now 1000
                            :entity-coverages {[alice-id :cust/appt] {:complete? true :expires-at 5000}}})
      sock0 (lepi/mount-socket :crm-outreach ev0 {:db (d/db conn) :conn conn :title "CRM Outreach"})]

  ;; 1. Opt-out DevTools & Dev Pin are ON by default in dev
  (t/assert-eq! "devtools enabled by default in dev" (:devtools? (:projection sock0)) true)
  (t/assert-eq! "dev-pin enabled by default in dev" (:dev-pin? (:projection sock0)) true)
  (t/assert-eq! "initial mount emits :snapshot frame" (:op (:last-frame sock0)) :snapshot)
  (t/assert-eq! "initial mount has 2 present rows" (:present-count (:last-frame sock0)) 2)
  (t/assert-eq! "web-tree compiles cleanly via ui.render.web" (vector? (:tree (:web-tree (:projection sock0)))) true)
  (t/assert-eq! "web-tree emits CSS string" (string? (:css (:web-tree (:projection sock0)))) true)
  (t/assert-eq! "web-tree preserves Dev Pin causal attributes"
                (str/includes? (pr-str (:tree (:web-tree (:projection sock0)))) ":data-ec-epistemic") true)

  ;; 2. Advance logical clock past t=5000 -> Alice degrades to :unknown, Bob stays :present (O(Δ)!)
  (let [ev1 (epi/advance-time ev0 6000)
        sock1 (lepi/step-socket sock0 ev1 {:db (d/db conn)})]
    (t/assert-eq! "step emits :patch frame" (:op (:last-frame sock1)) :patch)
    (t/assert-eq! "view-status is :partially-degraded" (:view-status (:last-frame sock1)) :partially-degraded)
    (t/assert-eq! "Bob stays :present while Alice is :unknown" (:present-count (:last-frame sock1)) 1)
    (t/assert-eq! "Alice appears in :unknown with honest badge"
                  (:badge (first (:added-unknown (:last-frame sock1)))) "Source stale — refreshing")
    ;; Bob's row subtree was reused by pointer identity in live.reactive-view!
    (t/assert-eq! "unchanged Bob row reused by live.reactive-view" (>= (:reused-rows (:projection sock1)) 1) true)

    ;; 3. Reconnect catch-up semantics
    (let [noop-f (lepi/reconnect-socket sock1 (:basis ev1))
          snap-f (lepi/reconnect-socket sock1 0)]
      (t/assert-eq! "reconnect at exact basis -> :noop" (:op noop-f) :noop)
      (t/assert-eq! "reconnect at stale basis -> consistent :snapshot" (:op snap-f) :snapshot)
      (t/assert-eq! "stale reconnect flagged :reconnected? true" (:reconnected? snap-f) true))

    ;; 4. Click Alice's :unknown row -> opens Moldable Causal Inspector Drawer!
    (let [sock2 (lepi/handle-intent sock1 [:intent :inspect/nav {:axis :unknown :row [alice-id "Alice" 12000]}])
          sock3 (lepi/handle-intent sock2 [:intent :inspect/tab {:view :supports}])
          sock4 (lepi/handle-intent sock3 [:intent :inspect/pin-bundle {}])]
      (t/assert-eq! "inspect/nav succeeds with depth 2" (:depth (:last-outcome sock2)) 2)
      (t/assert-eq! "drawer target is Alice's epistemic unknown provenance"
                    (:epistemic-state (:value (last (:columns (:inspect-stream sock2))))) :unknown)
      (t/assert-eq! "switching tab to :supports succeeds" (:view (:last-outcome sock3)) :supports)
      (t/assert-eq! "Pin Causal Bundle captures Dev Pin causal handoff"
                    (:kind (:last-pin-bundle sock4)) :dev-pin/causal-bundle)
      (t/assert-eq! "Pin Causal Bundle preserves exact basis-t"
                    (:basis-t (:last-pin-bundle sock4)) (:basis ev1))
      (t/assert-eq! "web-tree with open drawer compiles cleanly"
                    (vector? (:tree (:web-tree (:projection sock4)))) true))

    ;; 5. Opt-out check: `:devtools? false` disables drawer, dev-pin tags, and denies inspect intents
    (let [sock-off (lepi/mount-socket :crm-prod ev1 {:devtools? false})
          denied (lepi/handle-intent sock-off [:intent :inspect/open {}])]
      (t/assert-eq! "opt-out disables devtools" (:devtools? (:projection sock-off)) false)
      (t/assert-eq! "opt-out disables dev-pin" (:dev-pin? (:projection sock-off)) false)
      (t/assert-eq! "opt-out refuses inspect intents" (:status (:last-outcome denied)) :denied))))

(println "ALL EPISTEMIC LIVEVIEW & OPT-OUT MOLDABLE DEVTOOLS TESTS PASSED")
