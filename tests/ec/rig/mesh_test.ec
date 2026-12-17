(ns test.ec.rig.mesh-test
  (:require [datom :as d]
            [datom.lease :as lease]
            [datom.store.staging :as staging]
            [logic.discover :as disc]
            [rig.mesh :as mesh]
            [dev.test]))

(def app-schema
  [{:db/ident :order/id     :db/valueType :db.type/string :db/unique :db.unique/identity}
   {:db/ident :order/status :db/valueType :db.type/keyword :db/index true}
   {:db/ident :order/amount :db/valueType :db.type/long}])

(let [dir (str (ec.sys/tmp-dir) "/rig-mesh-test-" (ec.sys/unique-id))
      stage-dir (str dir "/stage-1")
      topo {:dir dir
            :schema app-schema
            :provenance? true
            :nodes {:east {:role :primary}
                    :west {:role :replica :needs [:east]}}}]
  (try
    (let [m (mesh/start! topo)]
      (try
        ;; 1. Supervised topology health
        (let [st (mesh/status m)]
          (dev.test/assert-eq! "east is up and durable" [(:rig-status (:east st)) (:durable? (:east st))] [:up true])
          (dev.test/assert-eq! "west is up and durable" [(:rig-status (:west st)) (:durable? (:west st))] [:up true]))

        ;; 2. Native fenced lease + handoff + stale writer fencing
        (let [t1 (mesh/acquire-lease! m :east "orders" "east-worker" 10000 {:now 1000})]
          (dev.test/assert-eq! "east acquired epoch 1" (:epoch t1) 1)
          (mesh/transact-fenced! m :east t1
            [(lease/with-expiry {:db/id -1 :order/id "ord-1" :order/status :open :order/amount 42} 5000)]
            {:now 1100})
          (dev.test/assert-eq! "fenced write queryable via mesh/q"
                               (mesh/q m :east '[:find ?amt :where [?e :order/id "ord-1"] [?e :order/amount ?amt]])
                               #{[42]})
          ;; Handoff bumps epoch to 2 and immediately fences t1
          (let [t2 (mesh/handoff-lease! m :east t1 "west-worker" 10000 {:now 1200})]
            (dev.test/assert-eq! "handoff bumped epoch to 2" (:epoch t2) 2)
            (dev.test/assert-eq! "stale t1 fenced out"
                                 (try (mesh/transact-fenced! m :east t1 [{:db/id -1 :order/id "ord-bad" :order/amount 1}] {:now 1300})
                                      :unexpected
                                      (catch e (:kind (ex-data e))))
                                 :lease-fenced)
            ;; 3. Disk-backed atomic staged import fenced by t2
            (let [st (staging/open-stage stage-dir {:max-chunk-bytes 4096})]
              (doseq [i (range 4)]
                (staging/stage-batch! st [{:db/id -1 :order/id (str "bulk-" i) :order/status :imported :order/amount (* 10 i)}]))
              (staging/seal! st)
              (let [rec (mesh/import-stage! m :east stage-dir {:lease t2 :now 1400 :cleanup? true})]
                (dev.test/assert-eq! "staged import committed 4 orders" (:total-forms rec) 4)
                (dev.test/assert-eq! "all 4 imported orders queryable"
                                     (count (mesh/q m :east '[:find ?id :where [?e :order/status :imported] [?e :order/id ?id]]))
                                     4))))
          ;; Sweep expired order at t=6000
          (let [sw (mesh/sweep-expired! m :east {:now 6000})]
            (dev.test/assert-eq! "swept expired order entity" (count (:expired-entities sw)) 1)))

        ;; 4. Convergent multi-writer causal anti-entropy replication between :east and :west
        (mesh/put-register! m :east "desk-mode" "open-east")
        (mesh/put-register! m :west "desk-mode" "open-west")
        (let [synced (mesh/sync-all! m "desk-mode")]
          (dev.test/assert-eq! "east sees conflict with both concurrent values"
                               [(:status (:east synced)) (set (:values (:east synced)))]
                               [:conflict #{"open-east" "open-west"}])
          (dev.test/assert-eq! "west sees identical conflict frontier"
                               (:heads (:west synced)) (:heads (:east synced))))
        ;; Resolve conflict on east and converge west
        (mesh/put-register! m :east "desk-mode" "resolved-joint")
        (let [converged (mesh/sync-all! m "desk-mode")]
          (dev.test/assert-eq! "west converged to resolved value"
                               [(:status (:west converged)) (:values (:west converged))]
                               [:present ["resolved-joint"]]))

        ;; 5. Live DBSP causal provenance retraction inside supervised node
        (let [vocab [[:b0 (fn [[a _]] a)]]
              obs [[[0 0] 0] [[1 0] 1]]
              router (disc/compile-router vocab obs)]
          (mesh/transact! m :west (disc/state->tx "mesh-run" {:vocab vocab :observations obs :router router
                                                              :strategies [{:kind :refiner :goal :keep-mesh-strat}]}))
          (mesh/sync-provenance! m :west)
          (let [obs0 (ffirst (mesh/q m :west '[:find ?e :where [?e :discover/tier :observation] [?e :discover/sig "[0]"]]))
                q0 (ffirst (mesh/q m :west '[:find ?e :where [?e :discover/tier :quotient] [?e :discover/sig "[0]"]]))
                q1 (ffirst (mesh/q m :west '[:find ?e :where [?e :discover/tier :quotient] [?e :discover/sig "[1]"]]))]
            (mesh/transact! m :west [[:db/retractEntity obs0]])
            (mesh/sync-provenance! m :west)
            (let [dbw (mesh/db m :west)]
              (dev.test/assert-eq! "q0 auto-invalidated on observation retraction"
                                   [(:discover/mode (d/entity dbw q0)) (:discover/status (d/entity dbw q0))]
                                   [:fallback :invalidated])
              (dev.test/assert-eq! "q1 remains exact" (:discover/mode (d/entity dbw q1)) :exact)
              (dev.test/assert-eq! "Tier-3 strategy retained"
                                   (mesh/q m :west '[:find ?g :where [?e :discover/tier :strategy] [?e :discover/goal ?g]])
                                   #{[":keep-mesh-strat"]}))))
        (finally (mesh/close! m))))

    ;; 6. Reopen durable mesh on same dir: data + monotonic lease epochs survive restart!
    (let [m2 (mesh/start! topo)]
      (try
        (dev.test/assert-eq! "imported orders survived mesh restart"
                             (count (mesh/q m2 :east '[:find ?id :where [?e :order/status :imported] [?e :order/id ?id]]))
                             4)
        (dev.test/assert-eq! "replicated register survived mesh restart"
                             (:values (mesh/read-register m2 :west "desk-mode"))
                             ["resolved-joint"])
        ;; Previous epoch was 2 (expired at 11200); acquiring at t=20000 MUST yield epoch 3!
        (let [t3 (mesh/acquire-lease! m2 :east "orders" "restarted-east" 5000 {:now 20000})]
          (dev.test/assert-eq! "epoch strictly monotonic across mesh restart (3)" (:epoch t3) 3))
        (finally (mesh/close! m2))))
    (finally (ec.io.files/rm-rf dir))))

(println "[mesh_test] PASS")
