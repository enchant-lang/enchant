(ns test.ec.datom.lease-test
  (:require [datom :as d]
            [datom.lease :as lease]
            [datom.store.durable :as disk]
            [dev.test]))

(def app-schema
  (into lease/schema
        [{:db/ident :work/id    :db/valueType :db.type/string :db/unique :db.unique/identity}
         {:db/ident :work/val   :db/valueType :db.type/long}
         {:db/ident :grant/name :db/valueType :db.type/string :db/unique :db.unique/identity}]))

(defn- catch-kind [f]
  (try (f) :no-error
       (catch e (or (:kind (ex-data e)) :other-error))))

;; ── 1. Monotonic epochs, contention, renewal, handoff, revocation & :db/fence ──
(let [c (d/connect app-schema)
      clock (atom 1000)
      opts {:now #(deref clock)}]
  (try
    (let [t1 (lease/acquire! c "orders" "east" 500 opts)
          auth1 (lease/authority-resolver c t1 opts)]
      (dev.test/assert-eq! "initial epoch is 1" (:epoch t1) 1)
      (dev.test/assert-eq! "expires-at is now + ttl" (:expires-at t1) 1500)
      (dev.test/assert-eq! "lease active at t=1000" (lease/active? (d/db c) t1 1000) true)
      (dev.test/assert-eq! "authority resolver pinned while active" (string? (auth1)) true)

      ;; Contention while unexpired refuses fail-closed
      (dev.test/assert-eq! "west refused while east holds live lease"
                           (catch-kind #(lease/acquire! c "orders" "west" 500 opts))
                           :lease-held)

      ;; Fenced write succeeds & stamps tx audit metadata
      (let [rep (lease/transact-fenced! c t1 [{:db/id -1 :work/id "w1" :work/val 10}] opts)
            tx-ent (d/entity (:db-after rep) (:tx rep))]
        (dev.test/assert-eq! "tx audit records fenced-by resource" (:lease/fenced-by tx-ent) "orders")
        (dev.test/assert-eq! "tx audit records fenced-epoch 1" (:lease/fenced-epoch tx-ent) 1)
        (dev.test/assert-eq! "fenced data committed"
                             (:work/val (d/entity (:db-after rep) [:work/id "w1"])) 10))

      ;; Direct native [:db/fence ...] op inside ordinary datom/transact! and datom/with
      (let [spec (d/with c [[:db/fence "orders" "east" 1 1200]
                            {:db/id -1 :work/id "w-spec" :work/val 99}])]
        (dev.test/assert-eq! "datom/with honours :db/fence"
                             (:work/val (d/entity (:db-after spec) [:work/id "w-spec"])) 99))

      ;; Renew extends expiry while preserving exact epoch
      (reset! clock 1400)
      (let [t1r (lease/renew! c t1 600 opts)]
        (dev.test/assert-eq! "renew keeps epoch 1" (:epoch t1r) 1)
        (dev.test/assert-eq! "renew extends expires-at to 2000" (:expires-at t1r) 2000))

      ;; Cooperative handoff bumps epoch to 2 and immediately fences east!
      (reset! clock 1600)
      (let [t2 (lease/handoff! c t1 "west" 500 opts)
            basis-before (d/basis-t (d/db c))]
        (dev.test/assert-eq! "handoff bumps epoch to 2" (:epoch t2) 2)
        (dev.test/assert-eq! "east authority resolver immediately nil" (auth1) nil)
        (dev.test/assert-eq! "stale east fenced write refused"
                             (catch-kind #(lease/transact-fenced! c t1 [{:db/id -1 :work/id "w-stale" :work/val 1}] opts))
                             :lease-fenced)
        (dev.test/assert-eq! "rejected fenced write leaves basis unchanged"
                             (d/basis-t (d/db c)) basis-before)
        (dev.test/assert-eq! "rejected fenced write committed nothing"
                             (d/entity (d/db c) [:work/id "w-stale"]) nil)

        ;; West succeeds at epoch 2
        (lease/transact-fenced! c t2 [{:db/id -1 :work/id "w1" :work/val 20}] opts)
        (dev.test/assert-eq! "west updated w1 to 20" (:work/val (d/entity (d/db c) [:work/id "w1"])) 20)

        ;; Expiry at t=2100 prevents both renew and fenced writes under epoch 2
        (reset! clock 2100)
        (dev.test/assert-eq! "expired west cannot renew under epoch 2"
                             (catch-kind #(lease/renew! c t2 500 opts))
                             :lease-expired)
        (dev.test/assert-eq! "expired west cannot write under epoch 2"
                             (catch-kind #(lease/transact-fenced! c t2 [{:db/id -1 :work/id "w1" :work/val 30}] opts))
                             :lease-expired)

        ;; Re-acquisition after expiry strictly bumps epoch to 3
        (let [t3 (lease/acquire! c "orders" "north" 500 opts)]
          (dev.test/assert-eq! "post-expiry acquire bumps epoch to 3" (:epoch t3) 3)
          ;; Release preserves epoch 3, next acquire bumps to 4
          (lease/release! c t3 opts)
          (dev.test/assert-eq! "released lease refuses write"
                               (catch-kind #(lease/transact-fenced! c t3 [{:db/id -1 :work/id "w1" :work/val 40}] opts))
                               :lease-inactive)
          (let [t4 (lease/acquire! c "orders" "east" 500 opts)]
            (dev.test/assert-eq! "post-release acquire bumps epoch to 4" (:epoch t4) 4)
            ;; Administrative revoke bumps epoch to 5 and fences t4 immediately
            (let [rev (lease/revoke! c "orders" opts)]
              (dev.test/assert-eq! "revoke bumps epoch to 5" (:epoch rev) 5)
              (dev.test/assert-eq! "revoked state" (:state rev) :revoked)
              (dev.test/assert-eq! "revoked t4 write refused"
                                   (catch-kind #(lease/transact-fenced! c t4 [{:db/id -1 :work/id "w1" :work/val 50}] opts))
                                   :lease-inactive)
              (let [t6 (lease/acquire! c "orders" "south" 500 opts)]
                (dev.test/assert-eq! "post-revoke acquire bumps epoch to 6" (:epoch t6) 6)))))))
    (finally (d/close! c))))

;; ── 2. Durable reopen preserves monotonic epochs + expiry facts & sweep ──
(let [path (str (ec.sys/tmp-dir) "/lease-durable-" (ec.sys/unique-id))]
  (try
    (let [c1 (d/connect-with (disk/open path {:layout :paged-ranges}) app-schema)]
      (try
        (let [t1 (lease/acquire! c1 "cluster-leader" "node-a" 1000 {:now 5000})]
          (dev.test/assert-eq! "durable epoch 1" (:epoch t1) 1)
          (lease/transact-fenced! c1 t1
            [(lease/with-expiry {:db/id -1 :grant/name "short-grant"} 5500)
             (lease/with-expiry {:db/id -2 :grant/name "long-grant"} 9000)
             {:db/id -3 :grant/name "permanent-grant"}]
            {:now 5100 :sync? true}))
        (finally (d/close! c1))))

    ;; Reopen in a fresh connection: epoch MUST remain monotonic across restart!
    (let [c2 (d/connect-with (disk/open path {:layout :paged-ranges}) app-schema)]
      (try
        (dev.test/assert-eq! "live grants at t=5200 include all 3"
                             (count (lease/live-entities (d/db c2) :grant/name 5200)) 3)
        (dev.test/assert-eq! "live grants at t=5600 drop short-grant"
                             (count (lease/live-entities (d/db c2) :grant/name 5600)) 2)
        ;; Sweep at t=6100 marks both lease and short-grant expired!
        (let [sw (lease/sweep-expired! c2 {:now 6100})]
          (dev.test/assert-eq! "swept expired lease" (:expired-leases sw) ["cluster-leader"])
          (dev.test/assert-eq! "swept 1 expired grant entity" (count (:expired-entities sw)) 1)
          (dev.test/assert-eq! "lease state persisted as :expired"
                               (:state (lease/read-lease (d/db c2) "cluster-leader")) :expired)
          (dev.test/assert-eq! "short-grant marked :db/expired? true"
                               (:db/expired? (d/entity (d/db c2) [:grant/name "short-grant"])) true))
        ;; Next acquisition after reopen + expiry MUST get epoch 2 (never resets to 1!)
        (let [t2 (lease/acquire! c2 "cluster-leader" "node-b" 1000 {:now 6200})]
          (dev.test/assert-eq! "reopened post-expiry epoch is 2" (:epoch t2) 2))
        ;; Sweep with :retract? true physically retracts long-grant at t=9500 while keeping history
        (let [sw2 (lease/sweep-expired! c2 {:now 9500 :retract? true})]
          (dev.test/assert-eq! "retracted long-grant at t=9500" (count (:expired-entities sw2)) 1)
          (dev.test/assert-eq! "long-grant absent in current db"
                               (d/entity (d/db c2) [:grant/name "long-grant"]) nil)
          (dev.test/assert-eq! "permanent-grant survives sweep"
                               (:grant/name (d/entity (d/db c2) [:grant/name "permanent-grant"]))
                               "permanent-grant"))
        (finally (d/close! c2))))
    (finally
      (ec.io.files/rm-rf path)
      (ec.io.files/rm-rf (str path ".blobs")))))

(println "[lease_test] PASS")
