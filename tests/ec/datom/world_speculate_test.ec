(ns datom.world-speculate-test
  (:require [clojure.string :as str]
            [datom :as d]
            [datom.change.dbsp.epistemic :as epi]
            [datom.world :as world]
            [dev.test :as t]
            [ec.data.lens :as lens]))

(def schema
  [{:db/ident :cust/name   :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :cust/arr    :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :cust/tier   :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one}
   {:db/ident :cust/appt   :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :cust/secret :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :db/expires-at :db/valueType :db.type/long  :db/cardinality :db.cardinality/one}])

(let [conn (d/connect schema)
      r0 (d/transact! conn [{:db/id -1 :cust/name "Alice" :cust/arr 18000 :cust/tier :enterprise}
                            {:db/id -2 :cust/name "Bob"   :cust/arr 6000  :cust/tier :growth :cust/appt "2026-12-20"}
                            {:db/id -3 :cust/name "Carol" :cust/arr 24000 :cust/tier :enterprise :cust/appt "2026-12-22" :db/expires-at 5000}])
      alice (get (:tempids r0) -1)
      bob   (get (:tempids r0) -2)
      carol (get (:tempids r0) -3)
      db0   (d/db conn)
      q-vip '[:find ?e ?name ?arr
              :where [?e :cust/name ?name] [?e :cust/arr ?arr] [(>= ?arr 15000)]]
      q-outreach '[:find ?e ?name
                   :where [?e :cust/name ?name] [:not [?e :cust/appt _]]]
      ev-vip (epi/materialize db0 q-vip {:now 1000})
      ev-out (epi/materialize db0 q-outreach
                              {:now 1000
                               :entity-coverages {[alice :cust/appt] {:complete? true :expires-at 4000}}})
      arr-lens (lens/make-lens identity identity #(and (int? %) (>= % 0) (<= % 1000000)))
      ctx {:db db0
           :views {:vip ev-vip :outreach ev-out}
           :now 1000
           :lenses {:cust/arr arr-lens}
           :outbox-rules [{:id :send-reminder
                           :view-id :outreach
                           :on :added
                           :effect "enqueue-reminder-email"
                           :describe (fn [[e nm]] (str "Would email " nm " (eid=" e ")"))}]
           :code-meta {:vip {:file "crm/views.ec" :line 42 :fn "vip-accounts" :proof-status :proved :heap-bound-bytes 128}
                       :outreach {:file "crm/views.ec" :line 78 :fn "needs-outreach" :proof-status :proved :heap-bound-bytes 256}}}]

  ;; ── 1. Speculative Fact What-If + Blocked Side-Effects (zero writes to $shared!) ──
  (let [blast (world/speculate ctx
                {:label "Promote Bob ARR & cancel Bob appt"
                 :tx-data [[:db/add bob :cust/arr 20000]
                           [:db/retract bob :cust/appt "2026-12-20"]]})]
    (t/assert-eq! "vip adds Bob speculatively" (get-in blast [:views :vip :added-present]) [[bob "Bob" 20000]])
    (t/assert-eq! "outreach adds Bob speculatively" (get-in blast [:views :outreach :added-present]) [[bob "Bob"]])
    (t/assert-eq! "blocked side-effect caught before firing!" (count (:blocked-side-effects blast)) 1)
    (t/assert-eq! "blocked effect status" (:status (first (:blocked-side-effects blast))) :blocked-in-sandbox)
    ;; Authoritative $shared DB MUST be 100% untouched!
    (t/assert-eq! "$shared untouched (Bob still 6000)" (:cust/arr (d/pull (d/db conn) [:cust/arr] bob)) 6000)
    ;; Freeze as self-contained .ec regression test!
    (let [src (world/freeze-as-test blast {:ns "datom.frozen-test-check"})]
      (t/assert-eq! "frozen test contains ns and assert-eq!"
                    (and (str/includes? src "(ns datom.frozen-test-check")
                         (str/includes? src "world/speculate"))
                    true)))

  ;; ── 2. Bidirectional Lens Putback Validation (valid vs invariant violation) ──
  (let [b-bad (world/speculate ctx {:label "Negative ARR"
                                    :lens-edit {:lens-id :cust/arr :eid alice :attr :cust/arr :value -500}})
        b-ok  (world/speculate ctx {:label "Drop Alice below VIP"
                                    :lens-edit {:lens-id :cust/arr :eid alice :attr :cust/arr :value 9000}})]
    (t/assert-eq! "lens rejects negative ARR" (:ok (:lens-verdict b-bad)) false)
    (t/assert-eq! "blast marks unsafe on lens error" (get-in b-bad [:summary :safe-to-commit?]) false)
    (t/assert-eq! "valid lens edit drops Alice from VIP"
                  (get-in b-ok [:views :vip :removed-present]) [[alice "Alice" 18000]]))

  ;; ── 3. Zero-Write Time Travel Forward (+4500ms) + Chaos Fault Injection ──
  (let [b-time (world/speculate ctx {:label "Fast-forward +4500ms" :advance-time-ms 4500})
        b-chaos (world/speculate ctx {:label "Revoke :cust/appt provider"
                                      :coverage-faults {:attr {:cust/appt {:grant-valid? false}}}})]
    ;; At t=5500: Alice's calendar expires (>4000) -> :unknown; Carol entity expires (>5000) -> retracted from VIP!
    (t/assert-eq! "time-jump degrades Alice to :unknown in outreach"
                  (count (get-in b-time [:views :outreach :newly-unknown])) 1)
    (t/assert-eq! "time-jump retracts expired Carol from VIP"
                  (get-in b-time [:views :vip :removed-present]) [[carol "Carol" 24000]])
    (t/assert-eq! "chaos fault marks outreach degraded"
                  (get-in b-chaos [:views :outreach :after-status]) :degraded))

  ;; ── 4. Live Security / Principal Visibility Diff (Admin vs Sales Rep) ──
  (let [pdiff (world/diff-principals ev-vip
                :admin (fn [_] true)
                :sales-rep (fn [[_ _ arr]] (< arr 20000)))]
    (t/assert-eq! "admin sees Carol exclusively" (:only-a pdiff) [[carol "Carol" 24000]])
    (t/assert-eq! "both see Alice" (:shared pdiff) [[alice "Alice" 18000]]))

  ;; ── 5. Virtual Queryable Worlds ($lineage, $code, $mesh) + Datalog `query-affects` ──
  (let [ldb (world/lineage-world (:views ctx))
        cdb (world/code-world (:code-meta ctx))
        mdb (world/mesh-world {:peers [{:id "node-a" :role :leader :term 4 :lag 0 :status :healthy}
                                       {:id "node-c" :role :follower :term 4 :lag 9 :status :unknown}]
                               :tenants [{:tenant-id "acme" :status :degraded :outbox-uncertain 2}]})
        aff (world/query-affects ldb cdb alice)
        degraded-peers (d/q '[:find ?p :where [?e :mesh/peer-id ?p] [?e :mesh/status :unknown]] mdb)]
    (t/assert-eq! "Datalog query-affects finds both :vip and :outreach for Alice"
                  (set (map :view-id aff)) #{:vip :outreach})
    (t/assert-eq! "query-affects joins compiler proof metadata"
                  (get-in (first aff) [:code :proof-status]) :proved)
    (t/assert-eq! "virtual $mesh world surfaces partitioned peer :unknown"
                  degraded-peers #{["node-c"]}))

  ;; ── 6. Multiplayer Synced Debug Room (`$room`) ──
  (let [room (world/room-open "inc-42" "othman")
        _ (world/room-dispatch! room [:join "agent-antigravity"])
        _ (world/room-dispatch! room [:focus [:row :outreach [alice "Alice"]]])
        _ (world/room-dispatch! room [:as-of (:tx r0)])
        snap (world/room-snapshot room)]
    (t/assert-eq! "room tracks both human and agent participants" (:participants snap) ["agent-antigravity" "othman"])
    (t/assert-eq! "room shares live focus" (:focus snap) [:row :outreach [alice "Alice"]])
    (t/assert-eq! "room shares as-of scrubber" (:as-of snap) (:tx r0)))

  ;; ── 7. Fenced Commit (`commit-speculation!`) + TOCTOU Drift Protection ──
  (let [b1 (world/speculate ctx {:label "Update Alice ARR" :tx-data [[:db/add alice :cust/arr 21000]]})
        ;; Concurrent write advances $shared basis -> TOCTOU fence MUST reject b1!
        _ (d/transact! conn [[:db/add bob :cust/arr 7000]])
        c-drift (world/commit-speculation! conn b1)
        ;; Re-speculate on latest basis -> commits cleanly!
        b2 (world/speculate (assoc ctx :db (d/db conn)) {:label "Update Alice ARR fresh" :tx-data [[:db/add alice :cust/arr 21000]]})
        c-ok (world/commit-speculation! conn b2)]
    (t/assert-eq! "TOCTOU fence rejects drifted speculation" (:error c-drift) :basis-drift)
    (t/assert-eq! "fresh speculation commits cleanly" (:ok c-ok) true)
    (t/assert-eq! "Alice ARR updated in $shared" (:cust/arr (d/pull (d/db conn) [:cust/arr] alice)) 21000)))

(println "ALL DATOM.WORLD MULTI-WORLD & SPECULATIVE BLAST-RADIUS TESTS PASSED")
