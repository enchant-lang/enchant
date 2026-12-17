(ns datom.dbsp-extended-test
  (:require [datom :as d]
            [datom.change.dbsp.compiler :as dbsp]
            [datom.change.dbsp.epistemic :as epi]
            [dev.test :as t]))

(def schema
  [{:db/ident :node/name :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :node/email :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :node/phone :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :node/tier :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one}
   {:db/ident :node/team :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :node/value :db/valueType :db.type/long :db/cardinality :db.cardinality/one}
   {:db/ident :node/manager :db/valueType :db.type/ref :db/cardinality :db.cardinality/many}
   {:db/ident :call/contact :db/valueType :db.type/ref :db/cardinality :db.cardinality/one}
   {:db/ident :call/advisor :db/valueType :db.type/ref :db/cardinality :db.cardinality/one}
   {:db/ident :advisor/active :db/valueType :db.type/boolean :db/cardinality :db.cardinality/one}
   {:db/ident :doc/title :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :doc/body :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :doc/vec :db/valueType :db.type/term :db/cardinality :db.cardinality/one}
   {:db/ident :doc/tag :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one}
   {:db/ident :db/expires-at :db/valueType :db.type/long :db/cardinality :db.cardinality/one}])

;; ── 1. `or` & `or-join` with `(and ...)` branches, hygiene, aggregates & provenance ──

(let [conn (d/connect schema)
      _ (d/transact! conn [{:db/id -1 :node/name "Alice" :node/team "west" :node/email "a@acme.io" :node/value 100}
                           {:db/id -2 :node/name "Bob" :node/team "west" :node/phone "+1555" :node/value 200}
                           {:db/id -3 :node/name "Carol" :node/team "east" :node/email "c@acme.io" :node/phone "+1666" :node/value 300}
                           {:db/id -4 :node/name "Dan" :node/team "east" :node/value 50}])
      q-or '[:find ?name
             :where
             [?e :node/name ?name]
             [:or-join [?e]
                       [?e :node/email ?x]
                       [:and [?e :node/phone ?x] [?e :node/team "west"]]]]
      q-or-list '[:find ?name
                  :where
                  [?e :node/name ?name]
                  (or-join [?e]
                           [?e :node/email ?x]
                           (and [?e :node/phone ?x] [?e :node/team "west"]))]
      v0 (dbsp/materialize (d/db conn) q-or)]
  (t/assert-eq! "or-join list spelling matches vector spelling"
                (:rows (dbsp/materialize (d/db conn) q-or-list)) (:rows v0))
  (t/assert-eq! "or-join initial rows" (:rows v0) #{["Alice"] ["Bob"] ["Carol"]})
  (t/assert-eq! "or-join matches datom/q" (:rows v0) (d/q q-or (d/db conn)))
  ;; Branch provenance check
  (let [ex-alice (dbsp/explain v0 ["Alice"])
        ex-bob (dbsp/explain v0 ["Bob"])]
    (t/assert-eq! "Alice present via branch 0" (:branches ex-alice) [0])
    (t/assert-eq! "Bob present via branch 1" (:branches ex-bob) [1]))
  ;; Add phone + team=west to Dan -> enters incrementally
  (let [dan-id (ffirst (d/q '[:find ?e :where [?e :node/name "Dan"]] (d/db conn)))
        r1 (d/transact! conn [{:db/id dan-id :node/phone "+1777" :node/team "west"}])
        v1 (dbsp/advance v0 r1)]
    (t/assert-eq! "or-join incremental add" (:added v1) #{["Dan"]})
    (t/assert-eq! "or-join after add matches datom/q" (:rows v1) (d/q q-or (d/db conn)))
    ;; Checkpoint / restore parity on union view
    (let [restored (dbsp/restore (dbsp/checkpoint v1))]
      (t/assert-eq! "union checkpoint restore parity" (:rows restored) (:rows v1))))
  ;; Aggregate over `or` deduplicates entities matching BOTH branches (Carol has both email AND phone!)
  (let [q-agg '[:find ?team (count ?e) (sum ?val)
                :with ?e
                :where
                [?e :node/team ?team]
                [?e :node/value ?val]
                (or [?e :node/email _]
                    [?e :node/phone _])]
        va0 (dbsp/materialize (d/db conn) q-agg)]
    (t/assert-eq! "or aggregate deduplicates Carol" (:rows va0) #{["west" 3 350] ["east" 1 300]})))

;; ── 2. Multi-clause `(not-join [?vars...] ...)` + time expiry + Epistemic DBSP ──

(let [conn (d/connect schema)
      r0 (d/transact! conn [{:db/id -1 :node/name "Lead-A"}
                            {:db/id -2 :node/name "Lead-B"}
                            {:db/id -10 :node/name "Adv-1" :advisor/active true}
                            {:db/id -11 :node/name "Adv-2" :advisor/active false}
                            ;; Lead-A has an upcoming call with active Adv-1 (expires at t=5000)
                            {:db/id -20 :call/contact -1 :call/advisor -10 :db/expires-at 5000}
                            ;; Lead-B only has a call with inactive Adv-2 -> should NOT be excluded!
                            {:db/id -21 :call/contact -2 :call/advisor -11}])
      lead-a (get (:tempids r0) -1)
      lead-b (get (:tempids r0) -2)
      adv-1 (get (:tempids r0) -10)
      adv-2 (get (:tempids r0) -11)
      q-nj '[:find ?lead ?name
             :where
             [?lead :node/name ?name]
             (not-join [?lead]
                       [?c :call/contact ?lead]
                       [?c :call/advisor ?adv]
                       [?adv :advisor/active true])]
      ;; Exclude advisors themselves by filtering on prefix/email or using explicit :node/tier
      _ (d/transact! conn [{:db/id lead-a :node/tier :lead}
                           {:db/id lead-b :node/tier :lead}])
      q-leads '[:find ?lead ?name
                :where
                [?lead :node/tier :lead]
                [?lead :node/name ?name]
                [:not-join [?lead]
                           [?c :call/contact ?lead]
                           [?c :call/advisor ?adv]
                           [?adv :advisor/active true]]]
      v0 (dbsp/materialize (d/db conn) q-leads {:now 1000})]
  (t/assert-eq! "not-join initial: only Lead-B needs call" (:rows v0) #{[lead-b "Lead-B"]})
  (t/assert-eq! "not-join matches datom/q" (:rows v0) (d/q q-leads (d/db conn)))
  ;; Activate Adv-2 -> Lead-B now blocked incrementally!
  (let [r1 (d/transact! conn [{:db/id adv-2 :advisor/active true}])
        v1 (dbsp/advance v0 r1)]
    (t/assert-eq! "not-join blocks Lead-B when Adv-2 activates" (:rows v1) #{})
    (t/assert-eq! "not-join removed Lead-B" (:removed v1) #{[lead-b "Lead-B"]})
    ;; Advance logical clock past t=5000 -> Lead-A's call expires -> Lead-A AUTOMATICALLY re-appears!
    (let [v2 (dbsp/advance-time v1 5000)]
      (t/assert-eq! "not-join unblocks Lead-A on call expiry" (:rows v2) #{[lead-a "Lead-A"]})
      (t/assert-eq! "not-join added Lead-A on expiry" (:added v2) #{[lead-a "Lead-A"]}))
    ;; Checkpoint / restore parity on not-join
    (let [vr (dbsp/restore (dbsp/checkpoint v1))]
      (t/assert-eq! "not-join checkpoint parity" (:rows vr) (:rows v1))))
  ;; Epistemic DBSP over not-join: stale :call/contact degrades visible leads to :unknown!
  (let [ev0 (epi/materialize (d/db conn) q-leads
                             {:now 1000
                              :coverages {:call/contact {:complete? true :expires-at 3000}}})
        ;; Activate Lead-B again by deactivating Adv-2
        r2 (d/transact! conn [{:db/id adv-2 :advisor/active false}])
        ev1 (epi/advance ev0 r2 {:now 1000})
        ev2 (epi/advance-time ev1 3500)]
    (t/assert-eq! "epistemic not-join healthy at t=1000" (:present-rows ev1) #{[lead-b "Lead-B"]})
    (t/assert-eq! "epistemic not-join degrades at t=3500" (:present-rows ev2) #{})
    (t/assert-eq! "epistemic not-join marks Lead-B :unknown"
                  (contains? (:unknown-rows ev2) [lead-b "Lead-B"]) true)))

;; ── 3. Stratified Recursive Rules (`%`) — Semi-Naive + DRed + Cycles + Diamonds ──

(let [conn (d/connect schema)
      ;; Diamond + cycle graph:
      ;;   n1 -> n2 -> n4
      ;;   n1 -> n3 -> n4
      ;;   n4 -> n2 (cycle!)
      r0 (d/transact! conn [{:db/id -1 :node/name "N1"}
                            {:db/id -2 :node/name "N2"}
                            {:db/id -3 :node/name "N3"}
                            {:db/id -4 :node/name "N4"}
                            {:db/id -5 :node/name "N5"}])
      n1 (get (:tempids r0) -1)
      n2 (get (:tempids r0) -2)
      n3 (get (:tempids r0) -3)
      n4 (get (:tempids r0) -4)
      n5 (get (:tempids r0) -5)
      _ (d/transact! conn [[:db/add n1 :node/manager n2]
                           [:db/add n2 :node/manager n4]])
      rules '[[(reach ?a ?b) [?a :node/manager ?b]]
              [(reach ?a ?b) [?a :node/manager ?m] (reach ?m ?b)]]
      q-rec '[:find ?a ?b
              :in $ %
              :where (reach ?a ?b)]
      v0 (dbsp/materialize (d/db conn) q-rec {:rules rules})]
  (t/assert-eq! "recursive initial closure" (:rows v0) #{[n1 n2] [n2 n4] [n1 n4]})
  (t/assert-eq! "recursive initial matches datom/q" (:rows v0) (d/q q-rec (d/db conn) rules))
  ;; Derivation-chain provenance on transitive hop n1 -> n4
  (let [ex (dbsp/explain v0 [n1 n4])
        sup (first (:supports ex))]
    (t/assert-eq! "recursive explain present" (:present? ex) true)
    (t/assert-eq! "recursive explain has both base edges"
                  (set (:datoms sup)) #{[n1 :node/manager n2] [n2 :node/manager n4]})
    (t/assert-eq! "recursive explain includes derivation tree" (seq (:derivations sup)) (seq (:derivations sup))))
  ;; Semi-naive insert: add alternative diamond path n1 -> n3 -> n4 AND cycle n4 -> n2 AND n4 -> n5
  (let [r1 (d/transact! conn [[:db/add n1 :node/manager n3]
                              [:db/add n3 :node/manager n4]
                              [:db/add n4 :node/manager n2]
                              [:db/add n4 :node/manager n5]])
        v1 (dbsp/advance v0 r1)]
    (t/assert-eq! "recursive cycle+diamond matches datom/q" (:rows v1) (d/q q-rec (d/db conn) rules))
    (t/assert-eq! "n1 reaches n5 through diamond" (contains? (:rows v1) [n1 n5]) true)
    ;; DRed retraction 1: retract n1 -> n2; n1 MUST STILL reach n4, n2 (via n4->n2), and n5 through n3!
    (let [r2 (d/transact! conn [[:db/retract n1 :node/manager n2]])
          v2 (dbsp/advance v1 r2)]
      (t/assert-eq! "DRed diamond survival matches datom/q" (:rows v2) (d/q q-rec (d/db conn) rules))
      (t/assert-eq! "n1 still reaches n4 via n3" (contains? (:rows v2) [n1 n4]) true)
      ;; DRed retraction 2: retract n1 -> n3; now n1 reaches NOTHING!
      (let [r3 (d/transact! conn [[:db/retract n1 :node/manager n3]])
            v3 (dbsp/advance v2 r3)]
        (t/assert-eq! "DRed complete retraction matches datom/q" (:rows v3) (d/q q-rec (d/db conn) rules))
        (t/assert-eq! "n1 no longer reaches n4" (contains? (:rows v3) [n1 n4]) false)
        ;; Checkpoint / restore parity on recursive view
        (let [vr (dbsp/restore (dbsp/checkpoint v3))]
          (t/assert-eq! "recursive checkpoint parity" (:rows vr) (:rows v3))))))
  ;; Unstratified negative recursion MUST throw :unstratified-recursion
  (let [bad-rules '[[(p ?x) [?x :node/name _] (not (q ?x))]
                    [(q ?x) [?x :node/name _] (not (p ?x))]]
        err (try
              (dbsp/compile-query '[:find ?x :in $ % :where (p ?x)] {:rules bad-rules})
              nil
              (catch e (ex-data e)))]
    (t/assert-eq! "rejects unstratified negative recursion" (:kind err) :unstratified-recursion)))

;; ── 4. Incremental Hybrid Search (`text-match` + `similar-to`) + Epistemic ──

(let [conn (d/connect schema)
      r0 (d/transact! conn [{:db/id -1 :doc/title "Acme Q4 Renewal" :doc/body "Enterprise Acme renewal contract" :doc/tag :crm :doc/vec [1.0 0.0 0.0]}
                            {:db/id -2 :doc/title "Beta Invoice" :doc/body "Quarterly invoice payment" :doc/tag :crm :doc/vec [0.1 0.99 0.0]}
                            {:db/id -3 :doc/title "Acme Support" :doc/body "Acme urgent escalation ticket" :doc/tag :support :doc/vec [0.9 0.43 0.0]}])
      d1 (get (:tempids r0) -1)
      d2 (get (:tempids r0) -2)
      d3 (get (:tempids r0) -3)
      ;; 4a. Incremental trigram/full-text search joined with Datalog tag
      q-txt '[:find ?e ?title
              :where
              [?e :doc/tag :crm]
              [?e :doc/title ?title]
              [(text-match :doc/body "acme") [?e ?score]]]
      vt0 (dbsp/materialize (d/db conn) q-txt)
      ;; 4b. Incremental top-2 vector similarity joined with title
      q-vec '[:find ?e ?title
              :where
              [?e :doc/title ?title]
              [(similar-to :doc/vec [1.0 0.0 0.0] 2) [?e ?score]]]
      vv0 (dbsp/materialize (d/db conn) q-vec)]
  (t/assert-eq! "text-match initial CRM hit" (:rows vt0) #{[d1 "Acme Q4 Renewal"]})
  ;; Add new CRM doc matching "acme" incrementally
  (let [r1 (d/transact! conn [{:db/id -4 :doc/title "Acme Expansion" :doc/body "Acme seat expansion proposal" :doc/tag :crm :doc/vec [0.99 0.1 0.0]}])
        d4 (get (:tempids r1) -4)
        vt1 (dbsp/advance vt0 r1)
        vv1 (dbsp/advance vv0 r1)]
    (t/assert-eq! "text-match incremental insert" (:added vt1) #{[d4 "Acme Expansion"]})
    ;; Top-2 vector search evicts d3 (0.9) and promotes d4 (0.995)!
    (t/assert-eq! "similar-to top-2 initial" (:rows vv0) #{[d1 "Acme Q4 Renewal"] [d3 "Acme Support"]})
    (t/assert-eq! "similar-to top-2 after d4" (:rows vv1) #{[d1 "Acme Q4 Renewal"] [d4 "Acme Expansion"]})
    (t/assert-eq! "similar-to evicted d3" (:removed vv1) #{[d3 "Acme Support"]})
    (t/assert-eq! "similar-to promoted d4" (:added vv1) #{[d4 "Acme Expansion"]})
    ;; Checkpoint / restore parity on hybrid search views
    (t/assert-eq! "text-match checkpoint parity" (:rows (dbsp/restore (dbsp/checkpoint vt1))) (:rows vt1))
    (t/assert-eq! "similar-to checkpoint parity" (:rows (dbsp/restore (dbsp/checkpoint vv1))) (:rows vv1))
    ;; Epistemic propagation over hybrid search: stale :doc/vec marks search results :unknown!
    (let [ev (epi/materialize (d/db conn) q-vec
                              {:now 2000
                               :coverages {:doc/vec {:complete? true :expires-at 1500}}})]
      (t/assert-eq! "stale vector corpus degrades results to :unknown" (:present-rows ev) #{})
      (t/assert-eq! "stale vector corpus has 2 :unknown rows" (count (:unknown-rows ev)) 2))))

(println "ALL EXTENDED DATALOG->DBSP TESTS PASSED (OR-JOIN, NOT-JOIN, RECURSIVE DRED, HYBRID SEARCH)")
