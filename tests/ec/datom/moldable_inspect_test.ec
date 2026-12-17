(ns datom.moldable-inspect-test
  (:require [clojure.datafy :as datafy]
            [datom :as d]
            [datom.change.dbsp.epistemic :as epi]
            [datom.inspect :as dinspect]
            [dev.repl.inspector :as repl-insp]
            [dev.test :as t]
            [rig.mesh.inspect :as minspect]
            [rig.mesh.process :as proc]))

(def schema
  (into dinspect/moldable-view-schema
        (into proc/process-schema
              [{:db/ident :org/name :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
               {:db/ident :cust/name :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
               {:db/ident :cust/org :db/valueType :db.type/ref :db/cardinality :db.cardinality/one}
               {:db/ident :cust/arr :db/valueType :db.type/long :db/cardinality :db.cardinality/one}
               {:db/ident :cust/appt :db/valueType :db.type/string :db/cardinality :db.cardinality/one}])))

(let [conn (d/connect schema)
      r1 (d/transact! conn [{:db/id -1 :org/name "Acme Corp"}
                            {:db/id -2 :cust/name "Alice" :cust/org -1 :cust/arr 12000}
                            {:db/id -3 :cust/name "Bob" :cust/org -1 :cust/arr 4000 :cust/appt "2026-12-20"}])
      org-id (get (:tempids r1) -1)
      alice-id (get (:tempids r1) -2)
      bob-id (get (:tempids r1) -3)
      t1 (:tx r1)
      ;; Update Alice ARR at t2 so bitemporal `as-of` can distinguish t1 vs t2!
      r2 (d/transact! conn [{:db/id alice-id :cust/arr 25000}])
      t2 (:tx r2)
      q-needs-appt '[:find ?e ?name ?arr
                     :where
                     [?e :cust/name ?name]
                     [?e :cust/arr ?arr]
                     [:not [?e :cust/appt _]]]
      ;; Epistemic view: Alice's :cust/appt coverage expires at t=5000 (still healthy at t=1000)
      ev-ok (epi/materialize (d/db conn) q-needs-appt
                             {:now 1000
                              :entity-coverages {[alice-id :cust/appt] {:complete? true :expires-at 5000}}})
      ev-stale (epi/advance-time ev-ok 6000)
      ctx {:db (d/db conn) :conn conn :views {:needs-appt ev-ok}}]

  ;; ── 1. 4-Axis `nav`: Structural (ref) + Bitemporal (`as-of`) + Forward Blast Radius (`:affects`) ──
  (let [df-db (dinspect/datafy-value (d/db conn) ctx)
        df-alice (datafy/nav df-db [:entity alice-id] nil)
        df-org (datafy/nav df-alice :cust/org (:cust/org df-alice))
        df-alice-t1 (datafy/nav df-alice [:as-of t1] nil)
        affects (datafy/nav df-alice :affects nil)]
    (t/assert-eq! "structural ref-nav reaches Acme Corp" (:org/name df-org) "Acme Corp")
    (t/assert-eq! "current Alice ARR is 25000" (:cust/arr df-alice) 25000)
    (t/assert-eq! "bitemporal as-of t1 Alice ARR was 12000" (:cust/arr df-alice-t1) 12000)
    (t/assert-eq! "entity history has multiple events" (> (:datom/history-count df-alice) 2) true)
    (t/assert-eq! "forward blast-radius :affects finds :needs-appt view"
                  (get affects :needs-appt) [[alice-id "Alice" 25000]]))

  ;; ── 2. Causal & Epistemic `nav` on Epistemic DBSP View ──
  (let [df-ok (dinspect/datafy-value ev-ok ctx)
        prov (datafy/nav df-ok [:present [alice-id "Alice" 25000]] nil)
        first-datom (first (:datoms (first (:supports prov))))
        jumped-ent (datafy/nav prov :datom first-datom)
        df-stale (dinspect/datafy-value ev-stale ctx)
        unk-prov (datafy/nav df-stale [:unknown [alice-id "Alice" 25000]] nil)]
    (t/assert-eq! "causal nav on :present row returns provenance" (:present? prov) true)
    (t/assert-eq! "causal nav from base datom jumps to entity Alice" (:cust/name jumped-ent) "Alice")
    (t/assert-eq! "epistemic nav on :unknown row explains stale expiry" (:epistemic-state unk-prov) :unknown)
    (t/assert-eq! "epistemic nav carries honest UI badge" (:badge unk-prov) "Source stale — refreshing"))

  ;; ── 3. Datom-Stored Living Moldable Views (`:mesh.view/*`) ──
  (dinspect/define-view! conn
    {:id :vip-customers
     :title "VIP Customers (>10k ARR)"
     :for-type :datom/db
     :query '[:find ?name ?arr :where [?e :cust/name ?name] [?e :cust/arr ?arr] [(> ?arr 10000)]]})
  (let [db-now (d/db conn)
        views (dinspect/available-views db-now)
        rendered (dinspect/render-view db-now :stored/vip-customers)]
    (t/assert-eq! "stored view auto-discovered in available-views"
                  (boolean (some #{:stored/vip-customers} views)) true)
    (t/assert-eq! "stored view renders live VIP rows + Loom hiccup"
                  (:present rendered) [["Alice" 25000]])
    (t/assert-eq! "stored view includes portable Loom hiccup" (vector? (:hiccup rendered)) true))

  ;; ── 4. Live Reactive `stream-datafy` with Miller-Column Scrubbing ──
  (let [s0 (dinspect/open-stream (fn [c] (:db c)) {:db (d/db conn)})
        s1 (dinspect/stream-nav s0 [:entity alice-id])
        s2 (dinspect/stream-scrub s1 t1)]
    (t/assert-eq! "stream column 1 shows live Alice ARR 25000" (:cust/arr (:value (last (:columns s1)))) 25000)
    (t/assert-eq! "stream scrubbed to t1 shows historical Alice ARR 12000" (:cust/arr (:value (last (:columns s2)))) 12000))

  ;; ── 5. `dev.repl.inspector` REPL/MCP Integration (uses `datafy`/`nav` + moldable views!) ──
  (let [insp-ev (repl-insp/inspect ev-stale {:view :unknowns})
        insp-drill (repl-insp/inspect ev-ok {:path [[:present [alice-id "Alice" 25000]]] :view :supports})]
    (t/assert-eq! "REPL inspector sees :datom/epistemic-view" (:type-tag insp-ev) :datom/epistemic-view)
    (t/assert-eq! "REPL inspector lists moldable views" (boolean (some #{:unknowns} (:views insp-ev))) true)
    (t/assert-eq! "REPL inspector drills via causal nav into provenance supports"
                  (:present? (:data insp-drill)) true))

  ;; ── 6. `rig.mesh.inspect` Root Node + Declarative Closed-Vocabulary `:mesh/actions` ──
  (let [mctx {:node "crm-west-1" :conn conn :views {:needs-appt ev-stale}}
        mesh-df (minspect/datafy-mesh mctx)
        health-v (dinspect/render-view mesh-df :health mctx)
        act-res (minspect/dispatch-action! mctx
                  [:define-view! {:id :all-orgs :title "All Orgs" :for-type :mesh/node
                                  :query '[:find ?n :where [?e :org/name ?n]]}])]
    (t/assert-eq! "mesh node reports degraded due to stale epistemic view" (:status mesh-df) :degraded)
    (t/assert-eq! "mesh health view has portable Loom hiccup" (vector? (:hiccup health-v)) true)
    (t/assert-eq! "declarative action :define-view! succeeds" (:ok act-res) true)
    (let [mesh-df2 (minspect/datafy-mesh mctx)
          sv (dinspect/render-view mesh-df2 :stored/all-orgs mctx)]
      (t/assert-eq! "newly transacted view appears immediately on mesh node!" (:present sv) [["Acme Corp"]]))))

(println "ALL MOLDABLE DATAFY / 4-AXIS NAV / MESH INSPECT TESTS PASSED")
