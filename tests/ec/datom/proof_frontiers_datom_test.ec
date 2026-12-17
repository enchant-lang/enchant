(ns test.ec.datom.proof-frontiers-datom-test
  (:require [datom.db.multiverse :as mv]
            [logic.dbsp.prover :as dp]
            [logic.kernel :as kernel]
            [logic.multiverse.prover :as mp]
            [logic.neuro.discovery :as nd]))

;; ── Frontier #1: O(Δ) Certified DBSP Incremental Prover on real reverse.ndjson ──
(let [p (dp/open-export "tests/fixtures/lean/reverse.ndjson")
      cert1 (dp/certify-decl p "List.reverse_reverse")
      v1 (dp/verify-cert p cert1)]
  (assert (= 41 (:decl-count p)))
  (assert (:valid? v1) "initial SHA-256 reactive certificate must verify")
  ;; Proof-irrelevant edit: Δ = 0 downstream!
  (let [e1 (dp/apply-edit! p "List.reverse_reverse" {:new-body-hash "shorter-proof-v2"})
        v1-after (dp/verify-cert p cert1)
        v2-after (dp/verify-cert p (:cert e1))]
    (assert (:proof-irrelevant? e1))
    (assert (= 1 (:rechecked-count e1)) "proof-irrelevant edit must recheck ONLY 1 declaration")
    (assert (not (:valid? v1-after)) "retracted old proof cert must fail closed")
    (assert (:valid? v2-after) "new proof cert must verify"))
  ;; Transparent :def edit: propagates ONLY to exact causal cone
  (let [e2 (dp/apply-edit! p "List.reverseAux" {:new-body-hash "def-v2"})]
    (assert (not (:proof-irrelevant? e2)))
    (assert (< (:rechecked-count e2) (:total-decls e2)) "def edit must skip unaffected declarations")
    (assert (some #(= "List.reverse" %) (:rechecked e2)) "causal cone must include List.reverse")))

;; ── Frontier #5: Zero-Copy Multiverse Speculative Prover & Time-Travel Tactics ──
(let [prop [:sort :zero]
      goal-id [:pi prop [:pi [:var 0] [:var 1]]]
      good-pf [:lambda prop [:lambda [:var 0] [:var 0]]]
      bad-pf [:lambda prop [:var 0]]
      lemmas (into [{:id 0 :status :open :goal goal-id :proof nil :strategy nil}]
                   (mapv (fn [i] {:id (inc i) :status :proved :goal goal-id :proof good-pf :strategy :base})
                         (range 500)))
      w (mp/create-proof-world lemmas)
      tx0 (mv/current-tx w)
      strats [{:name :bad-1 :solve (fn [_ _] [[0 :status :proved true] [0 :proof bad-pf true] [0 :strategy :bad true]])}
              {:name :bad-2 :solve (fn [_ _] [[0 :status :proved true] [0 :proof bad-pf true] [0 :strategy :bad true]])}
              {:name :winner :solve (fn [_ _] [[0 :status :proved true] [0 :proof good-pf true] [0 :strategy :direct true]])}
              {:name :late :solve (fn [_ _] [[0 :status :proved true] [0 :proof good-pf true] [0 :strategy :late true]])}]
      res (mp/race-strategies! w 0 strats)
      tx1 (mv/current-tx w)]
  (assert (:won? res))
  (assert (= :winner (:winner res)))
  (assert (= 2 (count (:rejected res))) "both invalid branches must be rejected by kernel/check")
  (mp/rewind-proof! w tx0)
  (assert (= :open (:status (mv/get-entity w 0))) "rewind must restore :open state")
  (mp/fast-forward-proof! w tx1)
  (assert (= :proved (:status (mv/get-entity w 0))) "fast-forward must restore :proved state")
  (assert (seq (mp/proof-diff w tx0 tx1)) "temporal-diff must record exact delta"))

;; ── Frontier #6 & #7b: Live Neuro-Symbolic Premise Retrieval, Active Discovery, & Proof Mesh ──
(let [st (nd/index-export "tests/fixtures/lean/reverse.ndjson")
      nat [:const ["Nat"] []]
      eq-goal [:pi nat [:pi nat [:app [:app [:app [:const ["Eq"] [[:succ :zero]]] nat] [:var 1]] [:var 0]]]]
      hits (nd/retrieve-premises st eq-goal 5 {:head "Eq" :kind :thm})]
  (assert (pos? (count hits)) "hybrid Datalog+vector query must return Eq theorems")
  (nd/add-live-lemma! st ["User" "live_eq"] :thm eq-goal)
  (let [live-hits (nd/retrieve-premises st eq-goal 3 {:head "Eq" :kind :thm})]
    (assert (= "User.live_eq" (:name (first live-hits))) "live transactional lemma must rank #1 immediately")))

(let [base-vocab [[:is-eq? (fn [g] (= :eq (:head g)))]]
      pool [[:is-ground? (fn [g] (true? (:ground? g)))]
            [:has-ac? (fn [g] (true? (:ac? g)))]
            [:has-binder? (fn [g] (pos? (:binders g)))]]
      obs [[{:head :eq :ground? true  :ac? false :binders 0} :jit-reduce]
           [{:head :eq :ground? false :ac? true  :binders 2} :egraph-ac]
           [{:head :eq :ground? false :ac? false :binders 1} :whnf-congr]
           [{:head :pi :ground? false :ac? false :binders 2} :intro-tactic]]
      disc (nd/discover-tactic-router base-vocab pool obs)]
  (assert (= 1 (:initial-conflicts disc)))
  (assert (true? (:exact? disc)) "active discovery must refine vocabulary to exact 0-conflict router")
  (assert (= 4 (:quotient-size disc))))

(let [mesh (nd/mesh-verify-shards "tests/fixtures/lean/reverse.ndjson" kernel/classical [:peer-a :peer-b :peer-c :peer-d])]
  (assert (= :mesh-verified (:status mesh)))
  (assert (= 4 (:peers mesh)))
  (assert (= 41 (:total-checked mesh))))

(println "ALL proof_frontiers_datom_test checks passed!")
