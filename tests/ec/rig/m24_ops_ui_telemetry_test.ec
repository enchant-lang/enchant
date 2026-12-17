(ns test.ec.rig.m24-ops-ui-telemetry-test
  (:require [clojure.string :as str]
            [datom :as d]
            [datom.change.dbsp.epistemic :as epistemic]
            [datom.replica.raft :as raft]
            [datom.store.durable :as disk]
            [datom.store.retention :as ret]
            [dev.test]
            [rig.mesh.ops :as ops]
            [rig.mesh.process :as proc]))

(let [dir (str (ec.sys/tmp-dir) "/ec-m24-ops-" (ec.sys/unique-id))
      sch (into (vec proc/full-schema)
                [{:db/ident :cust/name      :db/valueType :db.type/string  :db/index true}
                 {:db/ident :cust/paid      :db/valueType :db.type/boolean :db/index true}
                 {:db/ident :cust/next-appt :db/valueType :db.type/boolean :db/index true}])
      q '[:find ?c ?name
          :where
          [?c :cust/name ?name]
          [?c :cust/paid true]
          [:not [?c :cust/next-appt true]]]]
  (ec.io.files/mkdir-p dir)
  (try
    (let [conn (d/connect-with (disk/open dir {:layout :paged-ranges}) sch)]
      (try
        (let [r0 (d/transact! conn [{:db/id -1 :cust/name "Alice" :cust/paid true}
                                    {:db/id -2 :cust/name "Bob"   :cust/paid true}])
              alice (get (:tempids r0) -1)
              ev0 (epistemic/materialize (:db-after r0) q
                                         {:now 1000
                                          :entity-coverages {[alice :cust/next-appt] {:complete? true :expires-at 2000}}})
              ;; 1. Epistemic LiveView Push Bridge: snapshot, reconnect noop, degraded patch, reconnect resnapshot
              snap (ops/epistemic-snapshot-frame :crm-followups ev0)
              noop (ops/reconnect-frame :crm-followups ev0 (:basis ev0))
              ev1 (epistemic/advance-time ev0 2000) ;; Alice calendar expires -> partially degraded!
              patch (ops/epistemic-patch-frame :crm-followups ev1)
              resnap (ops/reconnect-frame :crm-followups ev1 0)]
          (dev.test/assert-eq! "initial snapshot has 2 present" (:present-count snap) 2)
          (dev.test/assert-eq! "reconnect at current basis is :noop" (:op noop) :noop)
          (dev.test/assert-eq! "patch status is :partially-degraded" (:view-status patch) :partially-degraded)
          (dev.test/assert-eq! "patch carries honest UI badge for Alice"
                               (:badge (first (:added-unknown patch)))
                               "Source stale — refreshing")
          (dev.test/assert-eq! "stale client reconnect receives full resnapshot"
                               [(:op resnap) (:reconnected? resnap) (:present-count resnap) (:unknown-count resnap)]
                               [:snapshot true 1 1])

          ;; 2. Create 1 :uncertain outbox obligation + retention + Raft status -> collect metrics & Prometheus text
          (proc/step! conn "p1" "c1" {:x 1}
                      (fn [_ _ _] {:state {:ok true} :obligations [{:id "ob-1" :kind :email :payload {:to "a"}}]})
                      {:now 2000})
          (proc/dispatch-pending! conn "w1"
                                  (fn [_] (throw (ex-info "timeout" {:outcome :uncertain})))
                                  {:now 2010})
          (let [ret-st (:state (ret/sweep-stalled
                                 (-> (ret/make-tracker {:head-tx 50 :max-lag-tx 10})
                                     (ret/register-subscriber "slow" 5 1000))
                                 2000))
                raft-st (:state (raft/start-election (raft/init-node :east [:east])))
                metrics (ops/collect-metrics {:node "east-1"
                                              :conn conn
                                              :retention ret-st
                                              :raft raft-st
                                              :views {:crm ev1}})
                prom (ops/prometheus-text metrics)
                health (ops/health-report metrics)
                issue-kinds (set (map :kind (:issues health)))]
            (dev.test/assert-eq! "outbox shows 1 uncertain" (get-in metrics [:outbox :uncertain]) 1)
            (dev.test/assert-eq! "prometheus contains datom_basis_t" (str/includes? prom "datom_basis_t{node=\"east-1\"}") true)
            (dev.test/assert-eq! "prometheus contains datom_raft_is_leader" (str/includes? prom "datom_raft_is_leader{node=\"east-1\"} 1") true)
            (dev.test/assert-eq! "prometheus contains datom_dbsp_rows unknown" (str/includes? prom "datom_dbsp_rows{node=\"east-1\",view=\"crm\",state=\"unknown\"} 1") true)
            (dev.test/assert-eq! "health report is :degraded" (:status health) :degraded)
            (dev.test/assert-eq! "health detects all 3 operational warnings"
                                 issue-kinds
                                 #{:uncertain-outbox :expired-subscribers :degraded-epistemic-views})))
        (finally (d/close! conn))))
    (finally (ec.io.files/rm-rf dir))))

(println "PASS: m24_ops_ui_telemetry_test")
