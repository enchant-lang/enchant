(ns ^:native rig.mesh.world
  "Distributed Multi-World Bridge (`rig.mesh.world`) connecting `datom.world`
   with `datom.store.tenant` (PII redaction + hash-chained audit log),
   `datom.store.segments`, `datom.replica.raft`, and `rig.mesh.ops`.

   Enables:
     - Cross-node `$mesh` virtual Datalog world where partitioned peers
       explicitly degrade to `:unknown` instead of blocking.
     - Tenant-safe cross-tenant inspection (`inspect-tenant-safe!`) that
       automatically appends an immutable audit-chain record and masks
       shredded (`[SHREDDED]`) and sealed (`[SEALED-PII]`) fields.
     - `speculate-mesh`: Speculative Forward Blast Radius across live cluster
       views, durable outbox rules, and lenses."
  (:require [datom :as d]
            [datom.change.dbsp.epistemic :as epi]
            [datom.store.segments :as segs]
            [datom.store.tenant :as tenant]
            [datom.world :as world]
            [rig.mesh.ops :as ops]))

(defn- safe-peer-summary [peer]
  (let [reachable? (not= false (:reachable? peer))]
    {:id (str (or (:id peer) (:node peer) "peer"))
     :role (if reachable? (or (:role peer) :follower) :unknown)
     :term (int (or (:term peer) 0))
     :lag (int (or (:lag peer) 0))
     :status (cond
               (not reachable?) :unknown
               (pos? (or (:corrupt-segments peer) 0)) :unhealthy
               (> (or (:lag peer) 0) 5) :degraded
               :else :healthy)
     :corrupt-segments (int (or (:corrupt-segments peer) 0))}))

(defn cluster-world
  "Build a queryable virtual `$mesh` Datalog DB across Raft peers and tenant
   summaries. Unreachable peers degrade honestly to `:mesh/status :unknown`."
  [{:keys [peers tenants]}]
  (world/mesh-world
    {:peers (mapv safe-peer-summary (or peers []))
     :tenants (mapv (fn [t]
                      {:tenant-id (str (:tenant-id t))
                       :status (or (:status t) (if (pos? (or (:outbox-uncertain t) 0)) :degraded :healthy))
                       :outbox-uncertain (int (or (:outbox-uncertain t) 0))})
                    (or tenants []))}))

(defn- redact-entity-map [m shredded?]
  (reduce-kv
    (fn [acc k v]
      (cond
        shredded? (assoc acc k (if (= k :db/id) v "[SHREDDED]"))
        (and (map? v) (contains? v :ciphertext) (contains? v :iv)) (assoc acc k "[SEALED-PII]")
        :else (assoc acc k v)))
    {}
    m))

(defn inspect-tenant-safe!
  "Audit-logged, PII-safe cross-tenant entity inspection for `ec mesh top` / `web`.
   Records an immutable hash-chained entry in `tenant-reg`'s audit log and masks
   shredded subjects (`[SHREDDED]`) and sealed envelopes (`[SEALED-PII]`)."
  [tenant-reg tenant-id actor entity-map subject-id]
  (let [info (get-in tenant-reg [:tenants tenant-id])
        shredded? (boolean (contains? (or (:shredded info) #{}) subject-id))
        redacted (redact-entity-map entity-map shredded?)
        audit-entry {:at (ec.core.time/unix-now :millisecond)
                     :actor (str actor)
                     :tenant-id tenant-id
                     :subject-id subject-id
                     :op :mesh/inspect-tenant
                     :shredded? shredded?}
        prev-hash (or (:hash (peek (or (:audit-log tenant-reg) []))) "genesis")
        digest (ec.io.crypto/hex-encode
                 (ec.io.crypto/sha256 (pr-str [prev-hash (:actor audit-entry) tenant-id subject-id (:op audit-entry)]))
                 :lower)
        chained (assoc audit-entry :prev-hash prev-hash :hash digest)
        reg2 (update tenant-reg :audit-log (fnil conj []) chained)]
    {:tenant-reg reg2
     :tenant-id tenant-id
     :subject-id subject-id
     :shredded? shredded?
     :entity redacted
     :audit chained}))

(defn speculate-mesh
  "Run `datom.world/speculate` over a mesh context (`{:conn :views :now :lenses
   :outbox-rules :code-meta :peers :tenants}`), enriching the blast radius with
   virtual `$lineage`, `$code`, and `$mesh` world summaries."
  [ctx spec]
  (let [db (or (:db ctx) (when (:conn ctx) (d/db (:conn ctx))))
        blast (world/speculate (assoc ctx :db db) spec)
        after-views (reduce-kv (fn [m vid vd] (assoc m vid (:after-view vd))) {} (:views blast))
        ldb (world/lineage-world after-views)
        cdb (world/code-world (or (:code-meta ctx) {}))
        mdb (cluster-world {:peers (:peers ctx) :tenants (:tenants ctx)})]
    (assoc blast
           :worlds {:lineage ldb :code cdb :mesh mdb})))
