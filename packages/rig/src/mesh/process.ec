(ns ^:native rig.mesh.process
  "Datom-backed durable processes that outlive their PID.

   Combines:
     - Idempotent command receipts (`:cmd/id` + canonical SHA-256 payload digest)
       so retries return the recorded outcome and conflicting payload reuse fails
       closed.
     - Single-transaction atomic commit of `{state, receipt, outbox obligations,
       deadline :db/expires-at}` optionally gated by native `[:db/fence ...]`.
     - Durable parked waiters with `:db/expires-at` deadlines that survive process
       death and store reopen and fire deterministically at most once.
     - Crash-safe outbox obligations (`:pending -> :claimed -> :done/:failed/:uncertain`)
       decoupling external side effects from state transitions."
  (:require [datom :as d]
            [datom.codec.safe-edn :as safe-edn]
            [datom.lease :as lease]))

(def schema
  "Schema for durable Datom processes, idempotent command receipts, and outbox
   obligations. Combine with `datom.lease/schema` when using fenced leases."
  [;; Process entity
   {:db/ident :proc/id          :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :proc/type        :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :proc/version     :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :proc/state       :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :proc/seq         :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :proc/status      :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :proc/updated-at  :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :proc/wait-key    :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/index true}
   ;; Durable command receipt
   {:db/ident :cmd/id           :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :cmd/proc-id      :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :cmd/digest       :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :cmd/seq          :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :cmd/result       :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :cmd/status       :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one}
   {:db/ident :cmd/at           :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   ;; Durable outbox obligation
   {:db/ident :outbox/id        :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/unique :db.unique/identity}
   {:db/ident :outbox/proc-id   :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :outbox/cmd-id    :db/valueType :db.type/string  :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :outbox/kind      :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :outbox/payload   :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :outbox/status    :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :outbox/attempts  :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}
   {:db/ident :outbox/claimed-by :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :outbox/result    :db/valueType :db.type/string  :db/cardinality :db.cardinality/one}
   {:db/ident :outbox/at        :db/valueType :db.type/long    :db/cardinality :db.cardinality/one}])

(def full-schema
  "Combined process + lease/expiry schema for standalone installation."
  (into (vec lease/schema) schema))

(defn- now-ms [opts]
  (let [n (:now opts)]
    (if (int? n) n (ec.core.time/unix-now :millisecond))))

(defn- encode-edn [v]
  (safe-edn/encode v {:max-depth 64}))

(defn- decode-edn [s]
  (when (string? s)
    (safe-edn/decode s {:max-bytes 4194304 :max-depth 64})))

(defn payload-digest
  "Canonical SHA-256 hex digest of an arbitrary EDN command payload."
  [payload]
  (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (encode-edn payload)) :lower))

(defn- validate-id! [label v]
  (when-not (and (string? v) (pos? (count v)))
    (throw (ex-info (str label " must be a non-empty string")
                    {:kind :invalid-arg :field label :value v}))))

(defn read-process
  "Read the durable state map of process `proc-id` from database value `db`,
   or `nil` if it has not been created yet."
  [db proc-id]
  (when-let [eid (first (d/eids-by db :proc/id proc-id))]
    (let [m (d/pull db [:db/id :proc/id :proc/type :proc/version :proc/state
                        :proc/seq :proc/status :proc/updated-at :proc/wait-key
                        :db/expires-at] eid)]
      (when (:proc/id m)
        {:eid (:db/id m)
         :id (:proc/id m)
         :type (:proc/type m)
         :version (:proc/version m)
         :state (decode-edn (:proc/state m))
         :seq (:proc/seq m)
         :status (:proc/status m)
         :updated-at (:proc/updated-at m)
         :wait-key (:proc/wait-key m)
         :deadline-at (:db/expires-at m)}))))

(defn read-receipt
  "Read durable command receipt for `command-id` from `db`, or `nil`."
  [db command-id]
  (when-let [eid (first (d/eids-by db :cmd/id command-id))]
    (let [m (d/pull db [:db/id :cmd/id :cmd/proc-id :cmd/digest :cmd/seq
                        :cmd/result :cmd/status :cmd/at] eid)]
      (when (:cmd/id m)
        {:eid (:db/id m)
         :command-id (:cmd/id m)
         :proc-id (:cmd/proc-id m)
         :digest (:cmd/digest m)
         :seq (:cmd/seq m)
         :result (decode-edn (:cmd/result m))
         :status (:cmd/status m)
         :at (:cmd/at m)}))))

(defn read-obligation
  "Read durable outbox obligation `outbox-id` from `db`, or `nil`."
  [db outbox-id]
  (when-let [eid (first (d/eids-by db :outbox/id outbox-id))]
    (let [m (d/pull db [:db/id :outbox/id :outbox/proc-id :outbox/cmd-id
                        :outbox/kind :outbox/payload :outbox/status
                        :outbox/attempts :outbox/claimed-by :outbox/result
                        :outbox/at :db/expires-at] eid)]
      (when (:outbox/id m)
        {:eid (:db/id m)
         :id (:outbox/id m)
         :proc-id (:outbox/proc-id m)
         :cmd-id (:outbox/cmd-id m)
         :kind (:outbox/kind m)
         :payload (decode-edn (:outbox/payload m))
         :status (:outbox/status m)
         :attempts (:outbox/attempts m)
         :claimed-by (:outbox/claimed-by m)
         :result (decode-edn (:outbox/result m))
         :at (:outbox/at m)
         :expires-at (:db/expires-at m)}))))

(defn list-obligations
  "List durable outbox obligations from `db`. Optional filters:
     :proc-id   restrict to one process
     :status    restrict to one status keyword (e.g. :pending, :done, :uncertain)"
  ([db] (list-obligations db {}))
  ([db opts]
   (let [eids (cond
                (:proc-id opts) (d/eids-by db :outbox/proc-id (:proc-id opts))
                (:status opts)  (d/eids-by db :outbox/status (:status opts))
                :else           (mapv first (d/q '[:find ?e :where [?e :outbox/id _]] db)))
         want-status (:status opts)
         want-proc (:proc-id opts)]
     (->> eids
          (keep (fn [eid]
                  (let [oid (:outbox/id (d/pull db [:outbox/id] eid))]
                    (when oid (read-obligation db oid)))))
          (filter (fn [o]
                    (and (or (nil? want-status) (= want-status (:status o)))
                         (or (nil? want-proc) (= want-proc (:proc-id o))))))
          (sort-by (fn [o] [(:at o) (:id o)]))
          vec))))

(defn- fence-op [opts now]
  (when-let [tok (:lease opts)]
    (when-not (lease/valid-token? tok)
      (throw (ex-info "Invalid :lease token passed to rig.mesh.process"
                      {:kind :invalid-lease-token :token tok})))
    [:db/fence (:resource tok) (:owner tok) (:epoch tok) now]))

(defn step!
  "Execute one durable, idempotent state transition for `proc-id` under `command-id`.

   `decide-fn` is a pure function `(fn [current-proc payload ctx] decision)` where
   `current-proc` is the prior process map (or nil on creation) and `decision` is:
     {:state       next-state-edn
      :result      caller-result-edn
      :status      :active | :waiting | :completed | :failed   (default :active)
      :type        process-type-kw                             (default prior or :process)
      :version     integer-version                             (default prior or 1)
      :wait        {:key \"...\" :deadline-at ms}               (optional when :waiting)
      :obligations [{:id \"...\" :kind :kw :payload edn :expires-at ms} ...]
      :extra-tx    [...]}
   or `{:refuse reason :result ...}` to record a durable business refusal that
   advances `:proc/seq` without mutating `:proc/state`.

   Opts:
     :now     explicit timestamp in ms (default wall clock)
     :lease   optional `datom.lease` token for atomic `[:db/fence ...]` gating

   Returns `{:replayed? bool :proc-id ... :command-id ... :seq n :status kw
             :state ... :result ... :obligations [...] :tx-basis n}`."
  ([conn proc-id command-id payload decide-fn]
   (step! conn proc-id command-id payload decide-fn {}))
  ([conn proc-id command-id payload decide-fn opts]
   (validate-id! :proc-id proc-id)
   (validate-id! :command-id command-id)
   (let [now (now-ms opts)
         digest (payload-digest payload)
         db0 (d/db conn)
         existing (read-receipt db0 command-id)]
     (if existing
       (if (and (= (:digest existing) digest)
                (= (:proc-id existing) proc-id))
         (let [cur (read-process db0 proc-id)]
           {:replayed? true
            :proc-id proc-id
            :command-id command-id
            :seq (:seq existing)
            :status (:status existing)
            :state (:state cur)
            :result (:result existing)
            :obligations (filterv #(= command-id (:cmd-id %))
                                  (list-obligations db0 {:proc-id proc-id}))
            :tx-basis (d/basis-t db0)})
         (throw (ex-info (str "Command ID reused with conflicting payload or process: " command-id)
                         {:kind :command-conflict
                          :command-id command-id
                          :expected-proc (:proc-id existing)
                          :actual-proc proc-id
                          :expected-digest (:digest existing)
                          :actual-digest digest})))
       (let [prior (read-process db0 proc-id)
             prior-seq (or (:seq prior) 0)
             next-seq (inc prior-seq)
             decision (decide-fn prior payload {:now now :proc-id proc-id :command-id command-id :seq next-seq})
             refused? (some? (:refuse decision))
             next-status (cond
                           refused? (or (:status prior) :active)
                           (:status decision) (:status decision)
                           :else :active)
             next-state (if refused? (:state prior) (:state decision))
             next-type (or (:type decision) (:type prior) :process)
             next-version (or (:version decision) (:version prior) 1)
             cmd-status (if refused? :refused :accepted)
             cmd-result (if (contains? decision :result)
                          (:result decision)
                          (if refused? {:refused (:refuse decision)} nil))
             wait-spec (when-not refused? (:wait decision))
             wait-key (:key wait-spec)
             deadline-at (:deadline-at wait-spec)
             obligations (if refused? [] (vec (or (:obligations decision) [])))
             proc-ref (or (:eid prior) -1)
             proc-map (cond-> {:db/id proc-ref
                               :proc/id proc-id
                               :proc/type next-type
                               :proc/version next-version
                               :proc/state (encode-edn next-state)
                               :proc/seq next-seq
                               :proc/status next-status
                               :proc/updated-at now}
                        (string? wait-key) (assoc :proc/wait-key wait-key)
                        (int? deadline-at) (assoc :db/expires-at deadline-at))
             retractions (cond-> []
                           (and (:eid prior) (:wait-key prior) (nil? wait-key))
                           (conj [:db/retract (:eid prior) :proc/wait-key (:wait-key prior)])
                           (and (:eid prior) (:deadline-at prior) (nil? deadline-at))
                           (conj [:db/retract (:eid prior) :db/expires-at (:deadline-at prior)]))
             receipt-map {:db/id -2
                          :cmd/id command-id
                          :cmd/proc-id proc-id
                          :cmd/digest digest
                          :cmd/seq next-seq
                          :cmd/result (encode-edn cmd-result)
                          :cmd/status cmd-status
                          :cmd/at now}
             ob-maps (vec
                       (map-indexed
                         (fn [i ob]
                           (let [oid (or (:id ob) (str command-id "/ob/" i))]
                             (validate-id! :outbox/id oid)
                             (cond-> {:db/id (- -10 i)
                                      :outbox/id oid
                                      :outbox/proc-id proc-id
                                      :outbox/cmd-id command-id
                                      :outbox/kind (or (:kind ob) :effect)
                                      :outbox/payload (encode-edn (:payload ob))
                                      :outbox/status :pending
                                      :outbox/attempts 0
                                      :outbox/at now}
                               (int? (:expires-at ob)) (assoc :db/expires-at (:expires-at ob)))))
                         obligations))
             fence (fence-op opts now)
             tx-data (cond-> []
                       fence (conj fence)
                       true (into retractions)
                       true (conj proc-map)
                       true (conj receipt-map)
                       (seq ob-maps) (into ob-maps)
                       (and (not refused?) (seq (:extra-tx decision))) (into (:extra-tx decision)))
             res (d/transact! conn tx-data)
             db1 (:db-after res)]
         {:replayed? false
          :proc-id proc-id
          :command-id command-id
          :seq next-seq
          :status cmd-status
          :proc-status next-status
          :state next-state
          :result cmd-result
          :obligations (filterv #(= command-id (:cmd-id %))
                                (list-obligations db1 {:proc-id proc-id}))
          :tx-basis (d/basis-t db1)})))))

(defn overdue-processes
  "Return all durable processes in `:waiting` status whose `:db/expires-at`
   deadline is <= `now`."
  ([db] (overdue-processes db (ec.core.time/unix-now :millisecond)))
  ([db now]
   (let [eids (d/eids-by db :proc/status :waiting)]
     (->> eids
          (keep (fn [eid]
                  (let [pid (:proc/id (d/pull db [:proc/id] eid))]
                    (when pid
                      (let [p (read-process db pid)]
                        (when (and p (int? (:deadline-at p)) (<= (:deadline-at p) now))
                          p))))))
          (sort-by (fn [p] [(:deadline-at p) (:id p)]))
          vec))))

(defn fire-deadlines!
  "Recover and fire every overdue `:waiting` process deadline (<= `now`).
   Uses a deterministic timeout `command-id` keyed by `[proc-id seq deadline-at]`
   so crashes or duplicate sweeps execute each deadline transition at most once."
  ([conn on-timeout-fn] (fire-deadlines! conn on-timeout-fn {}))
  ([conn on-timeout-fn opts]
   (let [now (now-ms opts)
         due (overdue-processes (d/db conn) now)]
     (mapv (fn [p]
             (let [cmd-id (str (:id p) "/timeout/" (:seq p) "/" (:deadline-at p))]
               (step! conn (:id p) cmd-id
                      {:event :timeout :wait-key (:wait-key p) :deadline-at (:deadline-at p) :fired-at now}
                      on-timeout-fn
                      (assoc opts :now now))))
           due))))

(defn claim-obligation!
  "Claim a `:pending` outbox obligation for execution by `worker-id`, bumping
   `:outbox/attempts`. Optional `:lease` fences the claim atomically."
  ([conn outbox-id worker-id] (claim-obligation! conn outbox-id worker-id {}))
  ([conn outbox-id worker-id opts]
   (validate-id! :outbox-id outbox-id)
   (validate-id! :worker-id worker-id)
   (let [now (now-ms opts)
         db0 (d/db conn)
         ob (read-obligation db0 outbox-id)]
     (when (nil? ob)
       (throw (ex-info (str "Unknown outbox obligation: " outbox-id)
                       {:kind :obligation-not-found :id outbox-id})))
     (when (not= :pending (:status ob))
       (throw (ex-info (str "Outbox obligation is not pending: " outbox-id)
                       {:kind :obligation-not-pending :id outbox-id :status (:status ob)})))
     (let [fence (fence-op opts now)
           tx (cond-> [{:db/id (:eid ob)
                        :outbox/status :claimed
                        :outbox/attempts (inc (or (:attempts ob) 0))
                        :outbox/claimed-by worker-id
                        :outbox/at now}]
                fence (into [fence]))
           res (d/transact! conn tx)]
       (read-obligation (:db-after res) outbox-id)))))

(defn settle-obligation!
  "Settle a `:claimed` or `:pending` outbox obligation to `:done`, `:failed`,
   `:uncertain`, or back to `:pending` (for safe retry)."
  ([conn outbox-id new-status result]
   (settle-obligation! conn outbox-id new-status result {}))
  ([conn outbox-id new-status result opts]
   (when-not (contains? #{:done :failed :uncertain :pending} new-status)
     (throw (ex-info (str "Invalid outbox status: " new-status)
                     {:kind :invalid-outbox-status :status new-status})))
   (let [now (now-ms opts)
         db0 (d/db conn)
         ob (read-obligation db0 outbox-id)]
     (when (nil? ob)
       (throw (ex-info (str "Unknown outbox obligation: " outbox-id)
                       {:kind :obligation-not-found :id outbox-id})))
     (let [fence (fence-op opts now)
           tx (cond-> [{:db/id (:eid ob)
                        :outbox/status new-status
                        :outbox/result (encode-edn result)
                        :outbox/at now}]
                fence (into [fence]))
           res (d/transact! conn tx)]
       (read-obligation (:db-after res) outbox-id)))))

(defn dispatch-pending!
  "Claim and execute all `:pending` outbox obligations matching `opts` using
   `exec-fn` `(fn [ob] {:status :done|:failed|:uncertain :result ...})` (or a
   plain value treated as `:done`). Never re-executes `:done` or `:uncertain`
   obligations so ambiguous external calls require explicit reconciliation."
  ([conn worker-id exec-fn] (dispatch-pending! conn worker-id exec-fn {}))
  ([conn worker-id exec-fn opts]
   (let [pending (list-obligations (d/db conn) (assoc opts :status :pending))]
     (mapv (fn [ob]
             (let [claimed (claim-obligation! conn (:id ob) worker-id opts)]
               (try
                 (let [raw (exec-fn claimed)
                       st (if (and (map? raw) (contains? #{:done :failed :uncertain :pending} (:status raw)))
                            (:status raw)
                            :done)
                       val (if (and (map? raw) (contains? raw :result)) (:result raw) raw)]
                   (settle-obligation! conn (:id claimed) st val opts))
                 (catch e
                   (let [d (or (ex-data e) {})
                         st (if (= :uncertain (:outcome d)) :uncertain :failed)]
                     (settle-obligation! conn (:id claimed) st
                                         {:error (ex-message e) :data d} opts))))))
           pending))))

(defn migrate-process!
  "Zero-downtime workflow version migration: atomically upgrades `proc-id` from
   `from-version` to `to-version` using pure `(transform-fn old-state)` while
   preserving `:proc/status`, `:proc/wait-key`, `:db/expires-at`, and all
   pending outbox obligations. Fails closed with `:version-mismatch` if the
   process is not at `from-version`, and supports optional `:lease` fencing."
  ([conn proc-id from-version to-version transform-fn]
   (migrate-process! conn proc-id from-version to-version transform-fn {}))
  ([conn proc-id from-version to-version transform-fn opts]
   (validate-id! :proc-id proc-id)
   (let [now (now-ms opts)
         db0 (d/db conn)
         cur (read-process db0 proc-id)]
     (when (nil? cur)
       (throw (ex-info (str "Unknown process for migration: " proc-id)
                       {:kind :process-not-found :proc-id proc-id})))
     (when (= to-version (:version cur))
       ;; Idempotent replay when already migrated
       {:migrated? false :already-at-version? true :process cur})
     (when (and (not= to-version (:version cur))
                (not= from-version (:version cur)))
       (throw (ex-info (str "Process version mismatch: expected " from-version ", found " (:version cur))
                       {:kind :version-mismatch :proc-id proc-id
                        :expected from-version :actual (:version cur)})))
     (if (= to-version (:version cur))
       {:migrated? false :already-at-version? true :process cur}
       (let [next-state (transform-fn (:state cur))
             fence (fence-op opts now)
             tx (cond-> [{:db/id (:eid cur)
                          :proc/version to-version
                          :proc/state (encode-edn next-state)
                          :proc/updated-at now}]
                  fence (into [fence]))
             res (d/transact! conn tx)]
         {:migrated? true
          :already-at-version? false
          :from-version from-version
          :to-version to-version
          :process (read-process (:db-after res) proc-id)})))))

(defn reconcile-uncertain!
  "Inspect all `:uncertain` outbox obligations matching `opts` using provider
   `lookup-fn` `(fn [ob] {:outcome :confirmed|:not-found|:still-uncertain ...})`:
     - `:confirmed`        -> settles `:done` (never double-sends!)
     - `:not-found`        -> resets to `:pending` (safe idempotent retry!)
     - `:still-uncertain`  -> keeps `:uncertain` and returns in `:operator-queue`"
  ([conn lookup-fn] (reconcile-uncertain! conn lookup-fn {}))
  ([conn lookup-fn opts]
   (let [uncertain (list-obligations (d/db conn) (assoc opts :status :uncertain))]
     (reduce
       (fn [acc ob]
         (let [res (lookup-fn ob)]
           (case (:outcome res)
             :confirmed
             (do (settle-obligation! conn (:id ob) :done
                                     {:reconciled :confirmed :provider-ref (:provider-ref res)} opts)
                 (update acc :confirmed conj (:id ob)))

             :not-found
             (do (settle-obligation! conn (:id ob) :pending
                                     {:reconciled :not-found :safe-retry true} opts)
                 (update acc :requeued conj (:id ob)))

             (update acc :operator-queue conj
                     {:id (:id ob) :proc-id (:proc-id ob) :kind (:kind ob)
                      :reason (or (:reason res) :unresolvable)}))))
       {:confirmed [] :requeued [] :operator-queue []}
       uncertain))))
