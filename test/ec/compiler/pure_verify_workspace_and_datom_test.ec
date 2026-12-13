(ns ec.compiler.pure-verify-workspace-and-datom-test
  (:require [ec.dev.check.verify :as v]
            [ec.dev.check.verify.workspace :as ws]
            [ec.dev.check.verify.datom-pack :as dp]
            [ec.dev.check.verify.model :as m]
            [ec.dev.check.test :as t]))

;; ============================================================================
;; 1. Multi-File Datalog Workspace Graph + Security Laws + Durable Proof Ledger
;; ============================================================================

(let [auth-src "
(ns app.auth)
(defn ^:pure normalize-role
  {:requires [(= (:role u) :admin)]
   :ensures  [(= % :admin)]}
  [u]
  (get u :role))

(defn grant! [db u]
  (datom/transact! db [[:db/add u :grant/role :admin]]))
"
      api-src "
(ns app.api
  (:require [app.auth :as auth]))

(defn handle-read [u]
  (auth/normalize-role u))

(defn handle-grant [db u]
  (auth/grant! db u))

(defn dynamic-dispatch [f x]
  (apply f [x]))
"
      fake-src "
(ns app.fake)
(defn fake-http [] :fake)
"
      w0 (v/new-workspace {"auth.ec" auth-src
                           "api.ec"  api-src
                           "fake.ec" fake-src})]
  ;; Datalog semi-naive transitive closure
  (t/assert-eq! "handle-grant reaches auth/grant!" (ws/reaches? w0 "app.api/handle-grant" "app.auth/grant!") true)
  (t/assert-eq! "handle-read reaches auth/normalize-role" (ws/reaches? w0 "app.api/handle-read" "app.auth/normalize-role") true)
  (t/assert-eq! "handle-read does not reach auth/grant!" (ws/reaches? w0 "app.api/handle-read" "app.auth/grant!") false)

  ;; Trusted-kernel interprocedural effect boundaries
  (t/assert-eq! "handle-read proved pure across modules"
                (:modality (v/check-effect-boundary w0 "app.api/handle-read" #{}))
                :proven)
  (t/assert-eq! "handle-grant refuted as pure (transitive :datom/write)"
                (:modality (v/check-effect-boundary w0 "app.api/handle-grant" #{}))
                :refuted)
  (t/assert-eq! "handle-grant proved within #{:datom/write}"
                (:modality (v/check-effect-boundary w0 "app.api/handle-grant" #{:datom/write}))
                :proven)
  (t/assert-eq! "dynamic-dispatch honestly reported :unknown (open apply)"
                (:modality (v/check-effect-boundary w0 "app.api/dynamic-dispatch" #{}))
                :unknown)

  ;; Architectural laws
  (t/assert-eq! "prod handle-read never reaches fake-http"
                (:modality (v/check-never-reaches w0 "app.api/handle-read" "app.fake/fake-http"))
                :proven)

  ;; Only app.auth may write to datom (using closed subset without dynamic-dispatch)
  (let [w-closed (v/apply-workspace-delta w0
                   {"api.ec" "(ns app.api (:require [app.auth :as auth]))\n(defn handle-read [u] (auth/normalize-role u))\n(defn handle-grant [db u] (auth/grant! db u))"})]
    (t/assert-eq! "only app.auth writes datom proved"
                  (:modality (v/check-only-ns-may-effect w-closed :datom/write #{"app.auth"}))
                  :proven)
    ;; Incremental no-op delta does 0 re-indexing
    (let [w-noop (v/apply-workspace-delta w-closed {"fake.ec" fake-src})]
      (t/assert-eq! "unchanged delta reindexes 0 files" (:reindexed w-noop) 0))

    ;; Durable Proof Ledger: transitive staleness + selective recheck
    (let [l0 (v/new-ledger)
          r1 (v/record-verdict! l0 w-closed
               {:id "vd-read"
                :claim "app.api/handle-read is pure"
                :about ["app.api/handle-read"]
                :verdict (v/check-effect-boundary w-closed "app.api/handle-read" #{})})
          r2 (v/record-verdict! (:ledger r1) w-closed
               {:id "vd-fake"
                :claim "app.fake/fake-http is pure"
                :about ["app.fake/fake-http"]
                :verdict (v/check-effect-boundary w-closed "app.fake/fake-http" #{})})
          l1 (:ledger r2)]
      (t/assert-eq! "0 stale verdicts before edit" (count (v/stale-verdicts l1 w-closed)) 0)
      ;; Edit ONLY `auth.ec` (transitive callee of `app.api/handle-read`, unrelated to `fake.ec`)
      (let [w-edited (v/apply-workspace-delta w-closed
                       {"auth.ec" "(ns app.auth)\n(defn ^:pure normalize-role {:requires [(= (:role u) :admin)] :ensures [(= % :admin)]} [u] (:role u))\n(defn grant! [db u] (datom/transact! db [[:db/add u :grant/role :admin]]))"})
            stales (v/stale-verdicts l1 w-edited)]
        (t/assert-eq! "delta reindexed exactly 1 file" (:reindexed w-edited) 1)
        (t/assert-eq! "exactly 1 transitive verdict went stale" (count stales) 1)
        (t/assert-eq! "stale verdict is vd-read (not vd-fake)" (:verdict/id (first stales)) "vd-read")
        (let [rechecked (v/recheck-stale! l1 w-edited)
              summary   (v/ledger-summary (:ledger rechecked) w-edited)]
          (t/assert-eq! "rechecked exactly 1 stale verdict" (count (:rechecked rechecked)) 1)
          (t/assert-eq! "0 stale verdicts after recheck" (:stale summary) 0)
          (t/assert-eq! "all 2 verdicts proven" (:proven summary) 2))))))

;; ============================================================================
;; 2. Datom Production Pack (`gen-db`, `tx-preserves?`, `reads-sound?`, `query-equiv?`)
;; ============================================================================

(let [acct-schema {:acct/bal    {:type :int :min 0 :max 20}
                   :acct/frozen {:type :bool}
                   :acct/parent {:type :ref :acyclic? true}}]

  ;; 2a. Schema-valid DB generator preserves acyclic refs and types
  (let [dbg (v/gen-db acct-schema {:max-entities 5})
        chk (v/forall dbg dp/valid-db? {:trials 40 :seed 11})]
    (t/assert-eq! "all generated Datom DBs satisfy schema + acyclic refs" (:modality chk) :witnessed))

  ;; 2b. `tx-preserves?`: safe withdraw preserves non-negative balances; buggy withdraw refuted & shrunk!
  (let [inv (fn [db]
              (every? (fn [e] (>= (or (:acct/bal (dp/entity db e)) 0) 0))
                      (dp/eids-with db :acct/bal)))
        safe-tx (fn [db amt]
                  (if-let [e (first (dp/eids-with db :acct/bal))]
                    (let [b (:acct/bal (dp/entity db e))]
                      (if (<= amt b)
                        (dp/apply-tx db [[:db/add e :acct/bal (- b amt)]])
                        db))
                    db))
        buggy-tx (fn [db amt]
                   (if-let [e (first (dp/eids-with db :acct/bal))]
                     (let [b (:acct/bal (dp/entity db e))]
                       ;; Bug: forgot guard (<= amt b)!
                       (dp/apply-tx db [[:db/add e :acct/bal (- b amt)]]))
                     db))
        r-ok  (v/tx-preserves? {:schema acct-schema :arg-gen (m/gen-int 1 10)
                                :tx-fn safe-tx :invariant-fn inv}
                               {:trials 60 :seed 9})
        r-bad (v/tx-preserves? {:schema acct-schema :arg-gen (m/gen-int 1 10)
                                :tx-fn buggy-tx :invariant-fn inv}
                               {:trials 60 :seed 9})]
    (t/assert-eq! "safe Datom tx preserves invariant" (:modality r-ok) :witnessed)
    (t/assert-eq! "buggy Datom tx refuted" (:modality r-bad) :refuted)
    (assert (<= (count (:datoms (:minimal-db r-bad))) 1)
            (str "buggy Datom DB should shrink to 1 datom, got " (:minimal-tx r-bad))))

  ;; 2c. `reads-sound?`: catches undeclared `:acct/frozen` read; passes when declared!
  (let [active-view (fn [db]
                      (count (filter (fn [e]
                                       (let [ent (dp/entity db e)]
                                         (and (> (or (:acct/bal ent) 0) 0)
                                              (not (:acct/frozen ent)))))
                                     (dp/eids-with db :acct/bal))))
        bad-reads (v/reads-sound? {:schema acct-schema
                                   :declared-reads #{:acct/bal}
                                   :view-fn active-view}
                                  {:trials 80 :seed 3})
        ok-reads  (v/reads-sound? {:schema acct-schema
                                   :declared-reads #{:acct/bal :acct/frozen}
                                   :view-fn active-view}
                                  {:trials 80 :seed 3})]
    (t/assert-eq! "missing :acct/frozen in :reads refuted" (:modality bad-reads) :refuted)
    (t/assert-eq! "identified exact undeclared attribute" (:undeclared-attr bad-reads) :acct/frozen)
    (t/assert-eq! "complete :reads passes reads-sound?" (:modality ok-reads) :witnessed))

  ;; 2d. `query-equiv?`: proves agreement vs catches subtle >= vs > mismatch!
  (let [q-ref (fn [db]
                (set (filter #(> (or (:acct/bal (dp/entity db %)) 0) 5)
                             (dp/eids-with db :acct/bal))))
        q-same (fn [db]
                 (set (keep (fn [[e a v]] (when (and (= a :acct/bal) (> v 5)) e))
                            (:datoms db))))
        q-bug  (fn [db]
                 (set (keep (fn [[e a v]] (when (and (= a :acct/bal) (>= v 5)) e))
                            (:datoms db))))
        r-eq  (v/query-equiv? {:schema acct-schema :q1-fn q-ref :q2-fn q-same} {:trials 60 :seed 4})
        r-neq (v/query-equiv? {:schema acct-schema :q1-fn q-ref :q2-fn q-bug}  {:trials 120 :seed 4})]
    (t/assert-eq! "equivalent queries agree" (:modality r-eq) :witnessed)
    (t/assert-eq! "boundary bug (>= 5 vs > 5) caught by query-equiv?" (:modality r-neq) :refuted)
    (assert (<= (count (:datoms (:minimal-db r-neq))) 1)
            (str "query-equiv counterexample shrinks to single datom, got " (:minimal-tx r-neq)))))

(println "ALL pure_verify_workspace_and_datom_test checks passed!")
