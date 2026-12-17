(ns datom.deftx-inspect-proof-test
  (:require [clojure.datafy :as datafy]
            [datom :as d]
            [datom.inspect :as dinspect]
            [datom.tx :as tx]
            [dev.repl.inspector :as repl-insp]
            [dev.test :as t]
            [logic.lean :as lean]))

;; Pure deftx with contracts and provenance enabled.
(tx/deftx credit-account
  "Credit an account balance by a positive delta."
  {:reads #{:acct/balance}
   :writes #{:acct/balance}
   :pre (fn [_db _eid delta] (and (int? delta) (> delta 0)))
   :post (fn [ops] (= 1 (count ops)))
   :provenance? true}
  [db eid delta]
  (let [cur (or (:acct/balance (d/entity db eid)) 0)]
    [[:db/add eid :acct/balance (+ cur delta)]]))

;; Impure deftx opted out via :caps :any for testing prove-tx-fn! refusal.
(tx/deftx impure-side-effect
  {:caps :any}
  [_db path]
  (ec.io.files/exists? path)
  [])

;; Minimal valid Lean proof graph: Prop identity (forall (P : Prop), P -> P).
(defn- prop-identity-graph []
  (let [prop [:sort :zero]
        goal [:pi prop [:pi [:var 0] [:var 1]]]
        proof [:lambda prop [:lambda [:var 0] [:var 0]]]]
    (lean/propose (lean/empty-graph) ["Enchant" "creditInvariant"] [] goal proof)))

(let [fn-sym 'datom.deftx-inspect-proof-test/credit-account
      impure-sym 'datom.deftx-inspect-proof-test/impure-side-effect
      schema [{:db/ident :acct/name :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
              {:db/ident :acct/balance :db/valueType :db.type/long :db/cardinality :db.cardinality/one}]]

  ;; ── 1. K10 Proof Ledger on deftx ──
  (tx/clear-proof! fn-sym)
  (let [impure-res (tx/prove-tx-fn! impure-sym)]
    (t/assert-eq! "impure deftx refused by prove-tx-fn!" (:status impure-res) :impure)
    (t/assert-eq! "impure deftx ok is false" (:ok impure-res) false))

  (let [pure-res (tx/prove-tx-fn! fn-sym)]
    (t/assert-eq! "default prove-tx-fn! audits pure deftx" (:status pure-res) :audited-pure)
    (t/assert-eq! "default prove-tx-fn! ok is true" (:ok pure-res) true))

  ;; Replay a genuine Lean proof graph through logic.kernel/replay!
  (let [k10-res (tx/prove-tx-fn! fn-sym {:graph (prop-identity-graph)
                                         :policy "none"
                                         :claim "balance monotonicity"})]
    (t/assert-eq! "Lean proof graph replay verifies deftx" (:status k10-res) :verified)
    (t/assert-eq! "k10 proof ok is true" (:ok k10-res) true)
    (t/assert-eq! "k10 proof digest is 64-char sha256" (count (:proof-digest k10-res)) 64)
    (let [prf (tx/tx-fn-proof fn-sym)]
      (t/assert-eq! "tx-fn-proof reports :verified" (:status prf) :verified)
      (t/assert-eq! "tx-fn-proof reports fresh?" (:fresh? prf) true)
      (t/assert-eq! "tx-fn-proof checked 1 declaration" (:checked prf) 1)))

  ;; ── 2. Transact with built-in :db.tx/fn, :db.tx/fnDigest, :db.tx/proofStatus, :db.tx/proofDigest ──
  (let [conn (d/connect schema)
        r1 (d/transact! conn [{:db/id -1 :acct/name "Treasury" :acct/balance 100}])
        eid (get (:tempids r1) -1)
        r2 (d/transact! conn [[fn-sym eid 50]])
        tx2 (:tx r2)
        db-now (d/db conn)
        ctx {:db db-now :conn conn}]
    (t/assert-eq! "deftx updated account balance" (:acct/balance (d/entity db-now eid)) 150)

    ;; ── 3. M25 datom.inspect: DB -> :tx-fns view -> Entity History -> Tx -> deftx -> Proof ──
    (let [df-db (dinspect/datafy-value db-now ctx)
          db-views (dinspect/available-views db-now ctx)
          tx-fns-view (dinspect/render-view db-now :tx-fns ctx)
          df-ent (datafy/nav df-db [:entity eid] nil)
          hist-view (dinspect/render-view df-ent :history ctx)
          tx2-ev (first (filter #(= tx2 (:tx %)) (:events hist-view)))
          df-tx (datafy/nav df-ent [:tx tx2] nil)
          prov-view (dinspect/render-view df-tx :provenance ctx)
          df-fn (datafy/nav df-tx :tx-fn nil)
          contract-v (dinspect/render-view df-fn :contract ctx)
          audit-v (dinspect/render-view df-fn :audit ctx)
          proof-v (dinspect/render-view df-fn :proof ctx)
          txs-v (dinspect/render-view df-fn :txs ctx)
          roundtrip-tx (datafy/nav df-fn [:tx tx2] nil)]

      (t/assert-eq! "DB available-views includes :tx-fns"
                    (boolean (some #{:tx-fns} db-views)) true)
      (t/assert-eq! "DB :tx-fns view includes credit-account"
                    (boolean (some #(= fn-sym (:symbol %)) (:tx-fns tx-fns-view))) true)
      (t/assert-eq! "DB :tx-fns view renders Loom hiccup" (vector? (:hiccup tx-fns-view)) true)

      (t/assert-eq! "entity history event carries :tx-fn" (:tx-fn tx2-ev) (str fn-sym))
      (t/assert-eq! "entity history event carries :proof-status :verified" (:proof-status tx2-ev) :verified)

      (t/assert-eq! "datafy-tx reports :tx-fn symbol" (:tx-fn df-tx) fn-sym)
      (t/assert-eq! "datafy-tx reports no digest drift" (:digest-drift? df-tx) false)
      (t/assert-eq! "datafy-tx reports :proof-status :verified" (:proof-status df-tx) :verified)
      (t/assert-eq! "datafy-tx :provenance renders Loom hiccup" (vector? (:hiccup prov-view)) true)

      (t/assert-eq! "nav :tx-fn from tx reaches :datom/tx-fn" (:datom.inspect/kind df-fn) :datom/tx-fn)
      (t/assert-eq! "deftx :contract shows :writes #{:acct/balance}" (:writes contract-v) #{:acct/balance})
      (t/assert-eq! "deftx :contract shows :has-pre? and :has-post?"
                    [(:has-pre? contract-v) (:has-post? contract-v)] [true true])
      (t/assert-eq! "deftx :audit shows :pure? true" (:pure? audit-v) true)
      (t/assert-eq! "deftx :proof shows :verified and :fresh?"
                    [(:status proof-v) (:fresh? proof-v)] [:verified true])
      (t/assert-eq! "deftx :txs lists tx2" (:tx-ids txs-v) [tx2])
      (t/assert-eq! "nav [:tx tx2] from deftx round-trips to tx2" (:tx-id roundtrip-tx) tx2)

      ;; REPL inspector integration
      (let [insp-fn (repl-insp/inspect df-fn {:view :proof})
            insp-tx (repl-insp/inspect df-tx {:view :provenance})]
        (t/assert-eq! "REPL inspector recognizes :datom/tx-fn" (:type-tag insp-fn) :datom/tx-fn)
        (t/assert-eq! "REPL inspector recognizes :datom/tx" (:type-tag insp-tx) :datom/tx)))

    ;; ── 4. Digest-Drift & Stale Proof Invalidation ──
    (let [old-digest (tx/tx-fn-digest fn-sym)]
      ;; Attach a proof receipt pinned to a deliberately different digest to simulate code drift.
      (tx/attach-proof! fn-sym {:status :verified :digest "0000000000000000000000000000000000000000000000000000000000000000"})
      (let [stale-prf (tx/tx-fn-proof fn-sym)]
        (t/assert-eq! "mismatched digest flips tx-fn-proof to :stale" (:status stale-prf) :stale)
        (t/assert-eq! "stale proof reports fresh? false" (:fresh? stale-prf) false))
      ;; Restore fresh proof and verify digest matches again
      (tx/attach-proof! fn-sym {:status :verified :digest old-digest})
      (t/assert-eq! "re-attached matching digest restores :verified" (:status (tx/tx-fn-proof fn-sym)) :verified))
    (tx/clear-proof! fn-sym)))

(println "ALL DEFTX MOLDABLE INSPECT & K10 PROOF LEDGER TESTS PASSED")
