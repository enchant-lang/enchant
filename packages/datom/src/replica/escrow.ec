(ns datom.replica.escrow
  "Partitioned bounded-counter escrow quotas for offline Datom edge nodes.

   Enforces the exact conservation invariant without global write locks:
     Σ unspent(node) + Σ in-transit(transfers) + Σ consumed(node) == issued

   Each node spends only its own durable local allocation. Rebalancing debits
   the sender atomically BEFORE exposing an immutable transfer envelope that
   the receiver credits at most once (idempotent by `:transfer-id`). Retried
   spends and duplicate transfer deliveries never double-spend or inflate quota."
  (:require [datom :as d]
            [datom.conn :as conn]
            [datom.store :as store]))

(def schema
  "Schema for partitioned escrow pools, idempotent local spends, and transfer
   receipts."
  [{:db/ident :escrow/pool        :db/valueType :db.type/string :db/unique :db.unique/identity}
   {:db/ident :escrow/node        :db/valueType :db.type/string :db/index true}
   {:db/ident :escrow/issued      :db/valueType :db.type/long}
   {:db/ident :escrow/unspent     :db/valueType :db.type/long}
   {:db/ident :escrow/consumed    :db/valueType :db.type/long}
   {:db/ident :escrow/spend-id    :db/valueType :db.type/string :db/unique :db.unique/identity}
   {:db/ident :escrow/spend-pool  :db/valueType :db.type/string :db/index true}
   {:db/ident :escrow/spend-amt   :db/valueType :db.type/long}
   {:db/ident :escrow/transfer-id :db/valueType :db.type/string :db/unique :db.unique/identity}
   {:db/ident :escrow/tx-dir      :db/valueType :db.type/keyword}
   {:db/ident :escrow/tx-pool     :db/valueType :db.type/string :db/index true}
   {:db/ident :escrow/tx-from     :db/valueType :db.type/string}
   {:db/ident :escrow/tx-to       :db/valueType :db.type/string}
   {:db/ident :escrow/tx-amt      :db/valueType :db.type/long}
   {:db/ident :escrow/tx-digest   :db/valueType :db.type/string}])

(defn- transfer-digest [tid pool from to amount]
  (ec.io.crypto/hex-encode
    (ec.io.crypto/sha256 (pr-str ["datom.escrow.transfer/v1" tid pool from to amount]))
    :lower))

(defn- sync-if-durable! [conn]
  (when (store/durable? (:store conn))
    (store/sync! (:store conn))))

(defn read-pool
  "Read this node's local escrow state `{:pool :node :issued :unspent :consumed}`."
  [db pool]
  (when-let [eid (first (d/eids-by db :escrow/pool pool))]
    (let [m (d/pull db [:db/id :escrow/pool :escrow/node :escrow/issued
                        :escrow/unspent :escrow/consumed] eid)]
      (when (:escrow/pool m)
        {:eid (:db/id m)
         :pool (:escrow/pool m)
         :node (:escrow/node m)
         :issued (:escrow/issued m)
         :unspent (:escrow/unspent m)
         :consumed (:escrow/consumed m)}))))

(defn init-allocation!
  "Initialize this node's share of escrow `pool` with `initial-unspent` rights
   out of total cluster `total-issued`. Idempotent if called with the same values."
  [conn pool node-id initial-unspent total-issued]
  (when-not (and (string? pool) (string? node-id)
                 (int? initial-unspent) (>= initial-unspent 0)
                 (int? total-issued) (>= total-issued initial-unspent))
    (throw (ex-info "Invalid escrow allocation parameters"
                    {:kind :invalid-allocation :pool pool :unspent initial-unspent :issued total-issued})))
  (conn/serialized! conn
    (fn []
      (let [cur (read-pool (d/db conn) pool)]
        (if cur
          (if (and (= (:node cur) node-id) (= (:issued cur) total-issued))
            cur
            (throw (ex-info "Escrow pool already initialized with different parameters"
                            {:kind :pool-conflict :pool pool :current cur})))
          (do
            (d/transact! conn [{:db/id -1
                                :escrow/pool pool
                                :escrow/node node-id
                                :escrow/issued total-issued
                                :escrow/unspent initial-unspent
                                :escrow/consumed 0}])
            (sync-if-durable! conn)
            (read-pool (d/db conn) pool)))))))

(defn spend!
  "Consume `amount` rights offline on this node under idempotent `spend-id`.
   - Exact retry returns `{:replayed? true ...}` without double-spending.
   - Conflicting amount reuse fails closed with `:spend-conflict`.
   - Insufficient local rights fail closed with `:insufficient-quota`."
  [conn pool spend-id amount]
  (when-not (and (string? pool) (string? spend-id) (int? amount) (pos? amount))
    (throw (ex-info "Invalid spend arguments" {:kind :invalid-spend :pool pool :spend-id spend-id :amount amount})))
  (conn/serialized! conn
    (fn []
      (let [db0 (d/db conn)]
        (if-let [seid (first (d/eids-by db0 :escrow/spend-id spend-id))]
          (let [prev (d/pull db0 [:escrow/spend-pool :escrow/spend-amt] seid)]
            (if (and (= pool (:escrow/spend-pool prev)) (= amount (:escrow/spend-amt prev)))
              {:replayed? true :pool pool :spend-id spend-id :amount amount
               :state (read-pool db0 pool)}
              (throw (ex-info "Spend ID reused with conflicting pool or amount"
                              {:kind :spend-conflict :spend-id spend-id :previous prev}))))
          (let [cur (read-pool db0 pool)]
            (when (nil? cur)
              (throw (ex-info (str "Unknown escrow pool: " pool) {:kind :pool-not-found :pool pool})))
            (when (< (:unspent cur) amount)
              (throw (ex-info (str "Insufficient local escrow quota on " (:node cur))
                              {:kind :insufficient-quota :pool pool :node (:node cur)
                               :available (:unspent cur) :requested amount})))
            (let [res (d/transact! conn [{:db/id (:eid cur)
                                          :escrow/unspent (- (:unspent cur) amount)
                                          :escrow/consumed (+ (:consumed cur) amount)}
                                         {:db/id -2
                                          :escrow/spend-id spend-id
                                          :escrow/spend-pool pool
                                          :escrow/spend-amt amount}])]
              (sync-if-durable! conn)
              {:replayed? false :pool pool :spend-id spend-id :amount amount
               :state (read-pool (:db-after res) pool)})))))))

(defn begin-transfer!
  "Atomically debit `amount` from this node's local unspent quota and return an
   immutable transfer envelope `{:transfer-id :pool :from :to :amount :digest}`
   for delivery to `to-node`. Idempotent on retry of `transfer-id`."
  [conn pool transfer-id to-node amount]
  (when-not (and (string? pool) (string? transfer-id) (string? to-node) (int? amount) (pos? amount))
    (throw (ex-info "Invalid transfer arguments" {:kind :invalid-transfer})))
  (conn/serialized! conn
    (fn []
      (let [db0 (d/db conn)]
        (if-let [teid (first (d/eids-by db0 :escrow/transfer-id transfer-id))]
          (let [prev (d/pull db0 [:escrow/tx-dir :escrow/tx-pool :escrow/tx-from
                                  :escrow/tx-to :escrow/tx-amt :escrow/tx-digest] teid)]
            (if (and (= :out (:escrow/tx-dir prev))
                     (= pool (:escrow/tx-pool prev))
                     (= to-node (:escrow/tx-to prev))
                     (= amount (:escrow/tx-amt prev)))
              {:replayed? true
               :transfer-id transfer-id
               :pool pool
               :from (:escrow/tx-from prev)
               :to to-node
               :amount amount
               :digest (:escrow/tx-digest prev)}
              (throw (ex-info "Transfer ID reused with conflicting payload"
                              {:kind :transfer-conflict :transfer-id transfer-id}))))
          (let [cur (read-pool db0 pool)]
            (when (nil? cur)
              (throw (ex-info (str "Unknown escrow pool: " pool) {:kind :pool-not-found :pool pool})))
            (when (= (:node cur) to-node)
              (throw (ex-info "Cannot transfer quota to self" {:kind :self-transfer})))
            (when (< (:unspent cur) amount)
              (throw (ex-info "Insufficient unspent quota to transfer"
                              {:kind :insufficient-quota :available (:unspent cur) :requested amount})))
            (let [dig (transfer-digest transfer-id pool (:node cur) to-node amount)]
              (d/transact! conn [{:db/id (:eid cur)
                                  :escrow/unspent (- (:unspent cur) amount)}
                                 {:db/id -2
                                  :escrow/transfer-id transfer-id
                                  :escrow/tx-dir :out
                                  :escrow/tx-pool pool
                                  :escrow/tx-from (:node cur)
                                  :escrow/tx-to to-node
                                  :escrow/tx-amt amount
                                  :escrow/tx-digest dig}])
              (sync-if-durable! conn)
              {:replayed? false
               :transfer-id transfer-id
               :pool pool
               :from (:node cur)
               :to to-node
               :amount amount
               :digest dig})))))))

(defn credit-transfer!
  "Verify and credit an incoming transfer envelope at most once on the target
   node. Duplicate delivery returns `{:replayed? true ...}` with zero inflation."
  [conn envelope]
  (let [{:keys [transfer-id pool from to amount digest]} envelope
        expected-dig (transfer-digest transfer-id pool from to amount)]
    (when-not (and (string? transfer-id) (string? pool) (string? from) (string? to)
                   (int? amount) (pos? amount) (= digest expected-dig))
      (throw (ex-info "Invalid or tampered escrow transfer envelope"
                      {:kind :invalid-transfer-envelope :envelope envelope})))
    (conn/serialized! conn
      (fn []
        (let [db0 (d/db conn)
              cur (read-pool db0 pool)]
          (when (nil? cur)
            (throw (ex-info (str "Unknown escrow pool: " pool) {:kind :pool-not-found :pool pool})))
          (when (not= (:node cur) to)
            (throw (ex-info "Transfer recipient mismatch"
                            {:kind :recipient-mismatch :expected (:node cur) :actual to})))
          (if-let [teid (first (d/eids-by db0 :escrow/transfer-id transfer-id))]
            (let [prev (d/pull db0 [:escrow/tx-dir :escrow/tx-digest] teid)]
              (if (and (= :in (:escrow/tx-dir prev)) (= digest (:escrow/tx-digest prev)))
                {:replayed? true :transfer-id transfer-id :state cur}
                (throw (ex-info "Transfer ID conflict on receiver"
                                {:kind :transfer-conflict :transfer-id transfer-id}))))
            (let [res (d/transact! conn [{:db/id (:eid cur)
                                          :escrow/unspent (+ (:unspent cur) amount)}
                                         {:db/id -2
                                          :escrow/transfer-id transfer-id
                                          :escrow/tx-dir :in
                                          :escrow/tx-pool pool
                                          :escrow/tx-from from
                                          :escrow/tx-to to
                                          :escrow/tx-amt amount
                                          :escrow/tx-digest digest}])]
              (sync-if-durable! conn)
              {:replayed? false :transfer-id transfer-id
               :state (read-pool (:db-after res) pool)})))))))

(defn check-conservation
  "Audit a collection of node databases `dbs` and `in-transit-envelopes` for
   `pool`. Returns `{:conserved? bool :issued :unspent :in-transit :consumed :per-node}`."
  [dbs pool in-transit-envelopes]
  (let [states (mapv #(read-pool % pool) dbs)
        issued (:issued (first states))
        unspent (reduce + 0 (map :unspent states))
        consumed (reduce + 0 (map :consumed states))
        ;; Deduplicate in-transit envelopes by transfer-id and exclude any already credited
        credited-ids (set (mapcat (fn [db]
                                    (keep (fn [eid]
                                            (let [m (d/pull db [:escrow/transfer-id :escrow/tx-dir :escrow/tx-pool] eid)]
                                              (when (and (= :in (:escrow/tx-dir m)) (= pool (:escrow/tx-pool m)))
                                                (:escrow/transfer-id m))))
                                          (d/eids-by db :escrow/tx-pool pool)))
                                  dbs))
        unique-transit (vals (reduce (fn [m env]
                                       (if (and (= pool (:pool env))
                                                (not (contains? credited-ids (:transfer-id env))))
                                         (assoc m (:transfer-id env) env)
                                         m))
                                     {}
                                     in-transit-envelopes))
        in-transit (reduce + 0 (map :amount unique-transit))
        nonneg? (every? #(and (>= (:unspent %) 0) (>= (:consumed %) 0)) states)]
    {:conserved? (and nonneg? (= (+ unspent in-transit consumed) issued))
     :issued issued
     :unspent unspent
     :in-transit in-transit
     :consumed consumed
     :per-node (mapv #(select-keys % [:node :unspent :consumed]) states)}))
