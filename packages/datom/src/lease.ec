(ns datom.lease
  "First-class native fenced leases and expiry facts in Datom.

   Replaces ad-hoc authority harnesses with queryable, time-travelable Datom
   entities carrying strictly monotonic fencing epochs (`:lease/epoch`) and
   explicit expiry facts (`:lease/expires-at`, `:db/expires-at`).

   Every lease transition (`acquire!`, `renew!`, `handoff!`, `release!`,
   `revoke!`) runs inside the connection's serialized writer turn and syncs
   durable stores before returning a token. Writes fenced by a lease use the
   native `:db/fence` transaction op in `datom.tx`, checking active state,
   owner, monotonic epoch, and expiry atomically inside the same commit."
  (:require [datom :as d]
            [datom.conn :as conn]
            [datom.index :as idx]
            [datom.store :as store]))

(def ^:private MAX-EPOCH 9223372036854775807)

(def schema
  "First-class schema for fenced leases, fenced transaction audit metadata,
   and general entity expiry facts (`:db/expires-at`, `:db/expired?`)."
  [{:db/ident :lease/resource     :db/valueType :db.type/string  :db/unique :db.unique/identity}
   {:db/ident :lease/owner        :db/valueType :db.type/string  :db/index true}
   {:db/ident :lease/epoch        :db/valueType :db.type/long}
   {:db/ident :lease/acquired-at  :db/valueType :db.type/long}
   {:db/ident :lease/expires-at   :db/valueType :db.type/long    :db/index true}
   {:db/ident :lease/state        :db/valueType :db.type/keyword :db/index true}
   {:db/ident :lease/metadata     :db/valueType :db.type/term}
   {:db/ident :lease/fenced-by    :db/valueType :db.type/string  :db/index true}
   {:db/ident :lease/fenced-epoch :db/valueType :db.type/long}
   {:db/ident :db/expires-at      :db/valueType :db.type/long    :db/index true}
   {:db/ident :db/expired?        :db/valueType :db.type/boolean :db/index true}])

(defn install!
  "Idempotently install `datom.lease/schema` on `conn`."
  [c]
  (let [installed (d/schema c)
        missing (filterv #(nil? (get installed (:db/ident %))) schema)]
    (when (seq missing)
      (d/install-schema! c missing)))
  c)

(defn- refuse! [kind msg data]
  (throw (ex-info msg (assoc data :kind kind))))

(defn- valid-label? [s]
  (and (string? s) (<= 1 (count s) 256)))

(defn- now-ms [opts]
  (let [n (:now opts)]
    (cond
      (fn? n) (n)
      (int? n) n
      :else (ec.core.time/system-time :millisecond))))

(defn- sync-if-durable! [c opts]
  (when (and (not= false (:sync? opts))
             (store/durable? (:store c)))
    (store/sync! (:store c))))

(defn valid-token?
  "Return true iff `token` is a well-formed lease token map."
  [token]
  (and (map? token)
       (valid-label? (:resource token))
       (valid-label? (:owner token))
       (int? (:epoch token)) (<= 1 (:epoch token) MAX-EPOCH)
       (int? (:acquired-at token))
       (int? (:expires-at token))))

(defn read-lease
  "Read the current lease map for `resource` from immutable database value `db`,
   or nil if no lease has ever been created for `resource`."
  [db resource]
  (when-let [ent (d/entity db [:lease/resource resource])]
    (cond-> {:db/id (:db/id ent)
             :resource (:lease/resource ent)
             :owner (:lease/owner ent)
             :epoch (:lease/epoch ent)
             :acquired-at (:lease/acquired-at ent)
             :expires-at (:lease/expires-at ent)
             :state (:lease/state ent)}
      (contains? ent :lease/metadata)
      (assoc :metadata (:lease/metadata ent)))))

(defn active?
  "Pure check against immutable `db`:
   - `(active? db resource now)` — true iff `resource` has an active, unexpired lease.
   - `(active? db token now)` — true iff `token`'s exact `[resource owner epoch]` is
     currently active and strictly unexpired at `now`."
  ([db resource-or-token]
   (active? db resource-or-token (ec.core.time/system-time :millisecond)))
  ([db resource-or-token now]
   (if (map? resource-or-token)
     (if-not (valid-token? resource-or-token)
       false
       (let [cur (read-lease db (:resource resource-or-token))]
         (boolean
           (and cur
                (= :active (:state cur))
                (= (:owner resource-or-token) (:owner cur))
                (= (:epoch resource-or-token) (:epoch cur))
                (int? (:expires-at cur))
                (> (:expires-at cur) now)))))
     (let [cur (read-lease db resource-or-token)]
       (boolean
         (and cur
              (= :active (:state cur))
              (int? (:expires-at cur))
              (> (:expires-at cur) now)))))))

(defn- token-from-tx [resource owner epoch acquired-at expires-at metadata]
  (cond-> {:resource resource
           :owner owner
           :epoch epoch
           :acquired-at acquired-at
           :expires-at expires-at}
    (some? metadata) (assoc :metadata metadata)))

(defn acquire!
  "Atomically acquire an exclusive fenced lease on `resource` for `owner`
   valid for `ttl-ms` milliseconds.

   Succeeds when no active unexpired lease exists (absent, `:released`,
   `:revoked`, `:expired`, or `expires-at <= now`), strictly incrementing
   `:lease/epoch`. Refuses fail-closed with `:lease-held` when another live
   owner holds the lease.

   Opts:
     :now        int or `(fn [] ms)` clock override
     :metadata   optional bounded term metadata attached to the lease
     :reentrant? allow same owner to re-acquire with a bumped epoch (default false)
     :sync?      fsync durable store before returning (default true)"
  ([c resource owner ttl-ms] (acquire! c resource owner ttl-ms {}))
  ([c resource owner ttl-ms opts]
   (when-not (and (valid-label? resource) (valid-label? owner)
                  (int? ttl-ms) (pos? ttl-ms))
     (refuse! :invalid-lease "Invalid lease acquisition arguments"
              {:resource resource :owner owner :ttl-ms ttl-ms}))
   (conn/serialized! c
     (fn []
       (let [now (now-ms opts)
             cur (read-lease (d/db c) resource)
             live? (and cur (= :active (:state cur)) (> (:expires-at cur) now))
             same-owner? (and live? (= owner (:owner cur)))]
         (when (and live? (not (and same-owner? (:reentrant? opts))))
           (refuse! :lease-held "Lease is currently held and unexpired"
                    {:resource resource :owner (:owner cur)
                     :epoch (:epoch cur) :expires-at (:expires-at cur) :now now}))
         (let [prev-epoch (or (:epoch cur) 0)]
           (when (= prev-epoch MAX-EPOCH)
             (refuse! :epoch-exhausted "Lease epoch counter exhausted" {:resource resource}))
           (let [next-epoch (inc prev-epoch)
                 exp (+ now ttl-ms)
                 meta (:metadata opts)
                 row (cond-> {:db/id -1
                              :lease/resource resource
                              :lease/owner owner
                              :lease/epoch next-epoch
                              :lease/acquired-at now
                              :lease/expires-at exp
                              :lease/state :active}
                       (some? meta) (assoc :lease/metadata meta))]
             (d/transact! c [row])
             (sync-if-durable! c opts)
             (token-from-tx resource owner next-epoch now exp meta))))))))

(defn renew!
  "Atomically extend `token`'s expiry by `ttl-ms` while keeping its exact
   `:lease/epoch`. Refuses fail-closed if the lease was superseded, released,
   revoked, or has already expired (`expires-at <= now`)."
  ([c token ttl-ms] (renew! c token ttl-ms {}))
  ([c token ttl-ms opts]
   (when-not (and (valid-token? token) (int? ttl-ms) (pos? ttl-ms))
     (refuse! :invalid-lease "Invalid lease renewal arguments" {:token token :ttl-ms ttl-ms}))
   (conn/serialized! c
     (fn []
       (let [now (now-ms opts)
             res (:resource token)
             cur (read-lease (d/db c) res)]
         (cond
           (nil? cur)
           (refuse! :lease-missing "Cannot renew missing lease" {:resource res})

           (not= :active (:state cur))
           (refuse! :lease-inactive "Cannot renew inactive lease"
                    {:resource res :state (:state cur) :epoch (:epoch cur)})

           (or (not= (:owner token) (:owner cur))
               (not= (:epoch token) (:epoch cur)))
           (refuse! :lease-fenced "Cannot renew superseded lease"
                    {:resource res :expected-epoch (:epoch token) :actual-epoch (:epoch cur)
                     :expected-owner (:owner token) :actual-owner (:owner cur)})

           (<= (:expires-at cur) now)
           (refuse! :lease-expired "Cannot renew expired lease without bumping epoch"
                    {:resource res :epoch (:epoch cur) :expires-at (:expires-at cur) :now now})

           :else
           (let [exp (+ now ttl-ms)]
             (d/transact! c [[:db/add (:db/id cur) :lease/expires-at exp]])
             (sync-if-durable! c opts)
             (assoc token :expires-at exp))))))))

(defn handoff!
  "Cooperatively transfer an active, unexpired lease from `token` to
   `new-owner` in one atomic writer turn, strictly incrementing `:lease/epoch`
   so `token` is immediately fenced out."
  ([c token new-owner ttl-ms] (handoff! c token new-owner ttl-ms {}))
  ([c token new-owner ttl-ms opts]
   (when-not (and (valid-token? token) (valid-label? new-owner) (int? ttl-ms) (pos? ttl-ms))
     (refuse! :invalid-lease "Invalid lease handoff arguments"
              {:token token :new-owner new-owner :ttl-ms ttl-ms}))
   (conn/serialized! c
     (fn []
       (let [now (now-ms opts)
             res (:resource token)
             cur (read-lease (d/db c) res)]
         (cond
           (nil? cur)
           (refuse! :lease-missing "Cannot hand off missing lease" {:resource res})

           (not= :active (:state cur))
           (refuse! :lease-inactive "Cannot hand off inactive lease"
                    {:resource res :state (:state cur)})

           (or (not= (:owner token) (:owner cur))
               (not= (:epoch token) (:epoch cur)))
           (refuse! :lease-fenced "Cannot hand off superseded lease"
                    {:resource res :expected-epoch (:epoch token) :actual-epoch (:epoch cur)})

           (<= (:expires-at cur) now)
           (refuse! :lease-expired "Cannot hand off expired lease"
                    {:resource res :expires-at (:expires-at cur) :now now})

           (= (:epoch cur) MAX-EPOCH)
           (refuse! :epoch-exhausted "Lease epoch counter exhausted" {:resource res})

           :else
           (let [next-epoch (inc (:epoch cur))
                 exp (+ now ttl-ms)
                 meta (if (contains? opts :metadata) (:metadata opts) (:metadata cur))
                 row (cond-> {:db/id (:db/id cur)
                              :lease/owner new-owner
                              :lease/epoch next-epoch
                              :lease/acquired-at now
                              :lease/expires-at exp
                              :lease/state :active}
                       (some? meta) (assoc :lease/metadata meta))]
             (d/transact! c [row])
             (sync-if-durable! c opts)
             (token-from-tx res new-owner next-epoch now exp meta))))))))

(defn release!
  "Voluntarily release `token` while preserving its monotonic `:lease/epoch`
   so any subsequent acquisition strictly advances the epoch."
  ([c token] (release! c token {}))
  ([c token opts]
   (when-not (valid-token? token)
     (refuse! :invalid-lease "Invalid lease release token" {:token token}))
   (conn/serialized! c
     (fn []
       (let [now (now-ms opts)
             res (:resource token)
             cur (read-lease (d/db c) res)]
         (cond
           (nil? cur)
           (refuse! :lease-missing "Cannot release missing lease" {:resource res})

           (or (not= (:owner token) (:owner cur))
               (not= (:epoch token) (:epoch cur)))
           (refuse! :lease-fenced "Cannot release superseded lease"
                    {:resource res :expected-epoch (:epoch token) :actual-epoch (:epoch cur)})

           (= :released (:state cur))
           {:resource res :epoch (:epoch cur) :state :released}

           (not= :active (:state cur))
           (refuse! :lease-inactive "Cannot release non-active lease"
                    {:resource res :state (:state cur)})

           :else
           (do
             (d/transact! c [[:db/add (:db/id cur) :lease/state :released]
                             [:db/add (:db/id cur) :lease/expires-at now]])
             (sync-if-durable! c opts)
             {:resource res :epoch (:epoch cur) :state :released})))))))

(defn revoke!
  "Administratively revoke the lease for `resource`, bumping `:lease/epoch`
   and marking `:lease/state :revoked` so any in-flight holder is immediately
   fenced out even before a successor acquires."
  ([c resource] (revoke! c resource {}))
  ([c resource opts]
   (when-not (valid-label? resource)
     (refuse! :invalid-lease "Invalid lease resource" {:resource resource}))
   (conn/serialized! c
     (fn []
       (let [now (now-ms opts)
             cur (read-lease (d/db c) resource)]
         (when (nil? cur)
           (refuse! :lease-missing "Cannot revoke missing lease" {:resource resource}))
         (when (= (:epoch cur) MAX-EPOCH)
           (refuse! :epoch-exhausted "Lease epoch counter exhausted" {:resource resource}))
         (let [next-epoch (inc (:epoch cur))]
           (d/transact! c [[:db/add (:db/id cur) :lease/state :revoked]
                           [:db/add (:db/id cur) :lease/epoch next-epoch]
                           [:db/add (:db/id cur) :lease/expires-at now]])
           (sync-if-durable! c opts)
           {:resource resource :epoch next-epoch :state :revoked}))))))

(defn transact-fenced!
  "Commit `tx-data` atomically guarded by `token`'s native `:db/fence` check.
   Refuses fail-closed before any datom is realized if `token` has been
   superseded, released, revoked, or expired. Records `:lease/fenced-by` and
   `:lease/fenced-epoch` on the transaction entity."
  ([c token tx-data] (transact-fenced! c token tx-data {}))
  ([c token tx-data opts]
   (when-not (valid-token? token)
     (refuse! :invalid-lease "Invalid lease token for fenced write" {:token token}))
   (let [now (now-ms opts)
         fence-op [:db/fence (:resource token) (:owner token) (:epoch token) now]
         full-tx (into [fence-op] tx-data)
         report (d/transact! c full-tx)]
     (when (and (:sync? opts) (store/durable? (:store c)))
       (store/sync! (:store c)))
     report)))

(defn authority-resolver
  "Drop-in authority resolver replacing ad-hoc authority harnesses.
   Returns a 0-arity function yielding a deterministic pinned authority digest
   while `token` remains active and strictly unexpired, or nil once fenced,
   released, revoked, or expired."
  ([c token] (authority-resolver c token {}))
  ([c token opts]
   (when-not (valid-token? token)
     (refuse! :invalid-lease "Invalid lease token for authority resolver" {:token token}))
   (let [pin (str "lease.v1:"
                  (ec.io.crypto/hex-encode
                    (ec.io.crypto/sha256
                      (str (:resource token) "/" (:owner token) "/" (:epoch token)))
                    :lower))]
     (fn []
       (when (active? (d/db c) token (now-ms opts))
         pin)))))

;; ── First-class expiry facts ────────────────────────────────────────────────

(defn with-expiry
  "Attach a first-class `:db/expires-at` expiry fact (epoch ms) to transaction map `m`."
  [m expires-at]
  (when-not (and (map? m) (int? expires-at))
    (refuse! :invalid-expiry "with-expiry expects a map and integer epoch ms"
             {:expires-at expires-at}))
  (assoc m :db/expires-at expires-at))

(defn expired?
  "Return true iff entity `eid` in `db` has an expiry fact (`:db/expires-at`
   or `:lease/expires-at`) at or before `now`, or is marked `:db/expired? true`."
  ([db eid] (expired? db eid (ec.core.time/system-time :millisecond)))
  ([db eid now]
   (if-let [ent (d/entity db eid)]
     (boolean
       (or (true? (:db/expired? ent))
           (and (int? (:db/expires-at ent)) (<= (:db/expires-at ent) now))
           (and (int? (:lease/expires-at ent)) (<= (:lease/expires-at ent) now))))
     false)))

(defn live-entities
  "Return vector of entity IDs holding `attr` in `db` whose `:db/expires-at`
   is either absent or strictly greater than `now` (and not `:db/expired? true`)."
  ([db attr] (live-entities db attr (ec.core.time/system-time :millisecond)))
  ([db attr now]
   (let [eids (distinct (mapv idx/-e (d/datoms db :aevt attr)))]
     (filterv (fn [e] (not (expired? db e now))) eids))))

(defn expired-entities
  "Return vector of entity IDs with `:db/expires-at <= now` not yet marked `:db/expired? true`."
  ([db] (expired-entities db (ec.core.time/system-time :millisecond)))
  ([db now]
   (let [ds (d/datoms db :avet :db/expires-at)]
     (reduce (fn [acc dt]
               (let [e (idx/-e dt) exp (idx/-v dt)]
                 (if (and (int? exp) (<= exp now)
                          (not (true? (:db/expired? (d/entity db e)))))
                   (conj acc e)
                   acc)))
             []
             ds))))

(defn expired-leases
  "Return vector of active lease maps whose `:lease/expires-at <= now`."
  ([db] (expired-leases db (ec.core.time/system-time :millisecond)))
  ([db now]
   (let [ds (d/datoms db :avet :lease/expires-at)]
     (reduce (fn [acc dt]
               (let [e (idx/-e dt) exp (idx/-v dt)]
                 (if (and (int? exp) (<= exp now))
                   (let [ent (d/entity db e)]
                     (if (= :active (:lease/state ent))
                       (conj acc {:db/id e
                                  :resource (:lease/resource ent)
                                  :owner (:lease/owner ent)
                                  :epoch (:lease/epoch ent)
                                  :expires-at exp})
                       acc))
                   acc)))
             []
             ds))))

(defn sweep-expired!
  "Atomically record expiry transitions at `now`:
   - Marks all expired `:active` leases as `:lease/state :expired` (preserving
     their monotonic `:lease/epoch`!).
   - For entities with `:db/expires-at <= now`: either retracts them
     (`:retract? true`) or marks `:db/expired? true` (default).
   Returns `{:expired-leases [...] :expired-entities [...] :tx tx-or-nil}`."
  ([c] (sweep-expired! c {}))
  ([c opts]
   (conn/serialized! c
     (fn []
       (let [now (now-ms opts)
             db (d/db c)
             leases (expired-leases db now)
             ents (expired-entities db now)
             lease-ops (mapv (fn [l] [:db/add (:db/id l) :lease/state :expired]) leases)
             ent-ops (if (:retract? opts)
                       (mapv (fn [e] [:db/retractEntity e]) ents)
                       (mapv (fn [e] [:db/add e :db/expired? true]) ents))
             all-ops (into lease-ops ent-ops)]
         (if (empty? all-ops)
           {:expired-leases [] :expired-entities [] :tx nil}
           (let [rep (d/transact! c all-ops)]
             (sync-if-durable! c opts)
             {:expired-leases (mapv :resource leases)
              :expired-entities ents
              :tx (:tx rep)})))))))
