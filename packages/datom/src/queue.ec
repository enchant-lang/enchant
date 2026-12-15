(ns datom.queue
  "The transaction layer of proc.queue. Callers own the connection, clock,
   dispatch policy and worker lifetime. Run external effects outside the writer."
  (:require [datom] [datom.conn :as dc] [datom.store :as ds]))

(def schema
  [{:db/ident :job/id :db/valueType :db.type/string :db/cardinality :db.cardinality/one
    :db/unique :db.unique/identity}
   {:db/ident :job/source-id :db/valueType :db.type/term :db/cardinality :db.cardinality/one}
   {:db/ident :job/enrollment :db/valueType :db.type/term :db/cardinality :db.cardinality/one
    :db/unique :db.unique/identity}
   {:db/ident :job/parent-id :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :job/protocol :db/valueType :db.type/long :db/cardinality :db.cardinality/one :db/index true}
   {:db/ident :job/required-generation :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :job/adoption :db/valueType :db.type/term :db/cardinality :db.cardinality/one}
   {:db/ident :job/adopted-payload :db/valueType :db.type/term :db/cardinality :db.cardinality/one}
   {:db/ident :job/generation :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :job/effects :db/valueType :db.type/term :db/cardinality :db.cardinality/one}
   {:db/ident :job/capacity :db/valueType :db.type/term :db/cardinality :db.cardinality/one}
   {:db/ident :queue.enrollment/key :db/valueType :db.type/term :db/unique :db.unique/identity}
   {:db/ident :queue.enrollment/fence :db/valueType :db.type/term :db/cardinality :db.cardinality/one}
   {:db/ident :job/deferral :db/valueType :db.type/term :db/cardinality :db.cardinality/one}
   {:db/ident :job/retry-base :db/valueType :db.type/long :db/cardinality :db.cardinality/one}
   {:db/ident :queue/fenced-generations :db/valueType :db.type/term :db/cardinality :db.cardinality/one}
   {:db/ident :queue/fenced-through :db/valueType :db.type/long :db/cardinality :db.cardinality/one}
   {:db/ident :job/attempt-id :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :queue/fenced-protocols :db/valueType :db.type/term :db/cardinality :db.cardinality/one}
   {:db/ident :job/of :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one}
   {:db/ident :job/server :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :job/state :db/valueType :db.type/keyword :db/cardinality :db.cardinality/one
    :db/index true}
   {:db/ident :job/at :db/valueType :db.type/long :db/cardinality :db.cardinality/one
    :db/index true}
   {:db/ident :job/attempts :db/valueType :db.type/long :db/cardinality :db.cardinality/one}
   {:db/ident :job/enqueued-at :db/valueType :db.type/long :db/cardinality :db.cardinality/one}
   {:db/ident :job/lease-until :db/valueType :db.type/long :db/cardinality :db.cardinality/one}
   ;; the lease's OWNER TOKEN: a fresh value per claim, so the process that
   ;; finishes a job must still hold it. A reclaimed job has a new token, and
   ;; the old worker's outcome is refused rather than written over the new one.
   {:db/ident :job/owner :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   ;; the Idempotency Key. UNIQUE, so a second enqueue of one payload cannot
   ;; make a second entity — and RETRACTED when the job settles, so the same
   ;; payload may be owed again once it is finished.
   {:db/ident :job/ticket :db/valueType :db.type/string :db/cardinality :db.cardinality/one
    :db/unique :db.unique/identity}
   {:db/ident :job/partition :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   ;; the job's own facts, as ONE value. `:db.type/term` rather than one
   ;; attribute per payload key: the queue cannot know a caller's attributes, and
   ;; a schema it invented for them would make every job kind a schema change.
   {:db/ident :job/diagnostic-context :db/valueType :db.type/term :db/cardinality :db.cardinality/one}
   {:db/ident :job/payload :db/valueType :db.type/term :db/cardinality :db.cardinality/one}
   {:db/ident :job/result :db/valueType :db.type/term :db/cardinality :db.cardinality/one}
   {:db/ident :job/last-failure :db/valueType :db.type/term :db/cardinality :db.cardinality/one}
   {:db/ident :job/last-error :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :job/finished-at :db/valueType :db.type/long :db/cardinality :db.cardinality/one}
   {:db/ident :queue/key :db/valueType :db.type/string :db/cardinality :db.cardinality/one
    :db/unique :db.unique/identity}
   {:db/ident :queue/dispatch-cursor :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
   {:db/ident :queue/decl :db/valueType :db.type/term :db/cardinality :db.cardinality/one}
   {:db/ident :queue/identity-receipt :db/valueType :db.type/term :db/cardinality :db.cardinality/one}])

(defn identity-token
  "A fresh attempt identity across worker and runtime restarts." []
  (Base/encode16 (ec.core.functions/apply :crypto :strong_rand_bytes (list 24))))

(defn sync-checkpoint!
  "Critical decisions require stable-storage sync before authorizing an external
   effect or code collection. Development memory fixtures report volatility."
  [c]
  (if (ds/durable? (:store c))
    (do (ds/sync! (:store c)) :stable) :volatile))

(defn claim-tx
  "The transaction that takes `job`, or nil when it is not claimable now.

   The CAS is the guard, and there are two of them because there are two ways to
   take a job: a `:queued` one (`:state` still `:queued`?) and an ORPHANED one —
   `:running` under a lease that has run out, where the only value that can tell
   two claimants apart is the lease itself (a CAS whose old equals its new would
   let both through)."
  [job now lease-ms]
  (let [token (identity-token)
        e (:db/id job)
        s (:job/state job)
        lease (:job/lease-until job)
        attempts (get job :job/attempts 0)]
    (cond
      (= s :queued)
        [[:db/cas e :job/state :queued :running]
         [:db/cas e :job/attempts (:job/attempts job) (inc attempts)]
         [:db/add e :job/lease-until (+ now lease-ms)]
         [:db/add e :job/owner token]
         [:db/add e :job/attempt-id token]
         [:db/add e :job/attempts (inc attempts)]]
      (and (= s :running) (or (nil? lease) (<= lease now)))
        [[:db/cas e :job/state :running :running]
         [:db/cas e :job/owner (:job/owner job) token]
         [:db/cas e :job/lease-until lease (+ now lease-ms)]
         [:db/add e :job/attempt-id token]
         [:db/add e :job/owner token]
         [:db/add e :job/attempts (inc attempts)]]
      :else nil)))

(defn owns-attempt?
  "Is this still the same live attempt at the instant of settlement?"
  [job claimed now]
  (and job (= :running (:job/state job))
       (= (:job/server claimed) (:job/server job))
       (= (:job/owner claimed) (:job/owner job))
       (= (:job/attempt-id claimed) (:job/attempt-id job))
       (some? (:job/owner claimed)) (> (:job/lease-until job 0) now)))

(defn commit-attempt!
  "Publish database effects only while this claimed attempt still owns its
   unexpired lease. Executes in the QUEUE store's writer; tx must target this
   same connection. External effects need their own provider idempotency and
   uncertain-outcome reconciliation. This reports a journal commit, not fsync;
   critical provider checkpoints use explicit sync. Returns a refusal without executing tx
   when an old worker lost ownership."
  [c clock claimed tx]
  (dc/serialized! c
    (fn []
      (let [now (clock) j (datom/entity (datom/db c) (:db/id claimed))]
        (if (owns-attempt? j claimed now)
          {:status :committed :report (datom/transact! c tx)}
          {:status :refused :kind :stale-attempt})))))

(defn- effect-transition!
  [c clock claimed step transition]
  (when-not (or (keyword? step) (and (string? step) (> (count step) 0) (<= (count step) 128)))
    (throw (ex-info "Effect step must be a keyword or short nonempty string" {:kind :invalid-effect})))
  (dc/serialized! c
    (fn []
      (let [job (datom/entity (datom/db c) (:db/id claimed))]
        (if-not (owns-attempt? job claimed (clock))
          {:status :refused :kind :stale-attempt}
          (let [[result effect] (transition (get (:job/effects job) step) job)]
            (when effect
              (datom/transact! c [[:db/add (:db/id claimed) :job/effects
                                  (assoc (:job/effects job {}) step effect)]]))
            (assoc result :durability (sync-checkpoint! c))))))))

(defn begin-effect!
  "Persist intent BEFORE provider submission. Returns :submit only for a fresh
   intent or an explicit provider-confirmed absence; repeated/unknown intents
   return :reconcile. Use the stable effect-id as provider idempotency key.
   A lost response never authorizes automatic resubmission."
  [c clock claimed step]
  (effect-transition! c clock claimed step
    (fn [prior job]
      (let [id (or (:effect-id prior)
                   (Base/encode16 (ec.core.functions/apply :crypto :hash
                     (list :sha256 (ec.data.bytes/term-encode [(:job/id job) step])))))]
        (cond
          (= :complete (:state prior)) [{:status :complete :effect prior} nil]
          (or (nil? prior) (= :absent (:state prior)))
            (let [effect {:state :intent :effect-id id :attempt-id (:job/attempt-id claimed)}]
              [{:status :submit :effect-id id} effect])
          :else [{:status :reconcile :effect prior :effect-id id} nil])))))

(defn record-effect!
  "Record a provider receipt or uncertain response under the current attempt.
   :submitted/:uncertain require subsequent reconciliation; :complete releases
   the checkpoint. Receipts are bounded durable data, not emitted as UI/logs."
  [c clock claimed step state receipt]
  (when-not (and (contains? #{:submitted :uncertain :complete} state) (map? receipt)
                (<= (ec.str/byte-size (ec.data.bytes/term-encode receipt)) 65536))
    (throw (ex-info "Invalid bounded provider receipt" {:kind :invalid-effect})))
  (effect-transition! c clock claimed step
    (fn [prior _]
      (when-not prior (throw (ex-info "Provider effect requires prior durable intent" {:kind :missing-effect-intent})))
      (when (and (= :complete (:state prior)) (not= :complete state))
        (throw (ex-info "Completed provider effects cannot regress" {:kind :effect-regression})))
      (let [next (assoc prior :state state :receipt receipt :recorded-by (:job/attempt-id claimed))]
        [{:status :recorded :effect next} next]))))

(defn reconcile-effect!
  "Persist the result of an explicit provider lookup. :absent is the only
   transition that permits another submission; :submitted/:complete retain
   provider receipts. The caller must actually reconcile using the effect-id,
   never infer absence merely from a timeout or deployment revision."
  [c clock claimed step outcome receipt]
  (when-not (and (contains? #{:absent :submitted :complete} outcome) (map? receipt)
                (<= (ec.str/byte-size (ec.data.bytes/term-encode receipt)) 65536))
    (throw (ex-info "Invalid provider reconciliation" {:kind :invalid-effect})))
  (effect-transition! c clock claimed step
    (fn [prior _]
      (when-not prior (throw (ex-info "Reconciliation needs prior intent" {:kind :missing-effect-intent})))
      (when (and (= :complete (:state prior)) (not= :complete outcome))
        (throw (ex-info "Completed provider effects cannot regress" {:kind :effect-regression})))
      (let [next (assoc prior :state outcome :receipt receipt :recorded-by (:job/attempt-id claimed))]
        [{:status :reconciled :effect next} next]))))
