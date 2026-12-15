;; examples/rig/run.ec — Single-node Rig walkthrough:
;; static check, Realm isolation, capability views, O(Delta) zero-downtime
;; sync!, DAG-aware :rest-for-one recovery, scoped child systems, and DST.
;;
;; Run: ./bin/ec run examples/rig/run.ec

(ns examples.rig.run
  (:require [rig :as r]))

(let [db-starts (atom 0)
      http-reloads (atom 0)
      mk-cfg (fn [port route-ver]
               {:env {:port (r/env "PORT" port :int)
                      :mode (r/profile {:dev :local :prod :cluster})}
                :db {:mode (r/ref :env :mode)
                     :rig/realm :isolated
                     :rig/supervise :rest-for-one
                     :rig/start (fn [c]
                                  (let [gen (swap! db-starts inc)]
                                    {:gen gen :mode (:mode c) :rows {"hello" "enchant"}}))
                     :rig/view (fn [db cap _]
                                 (if (= cap :read-only)
                                   {:read-only true :gen (:gen db) :rows (:rows db)}
                                   db))}
                :routes {:ver route-ver
                         :rig/start (fn [c] {:ver (:ver c)})}
                :http {:port (r/ref :env :port)
                       :db (r/cap :db :read-only)
                       :routes (r/ref :routes)
                       :rig/start (fn [c] {:port (:port c) :db (:db c) :routes (:routes c)})
                       :rig/reload (fn [srv new-c old-c]
                                     (if (= (:port new-c) (:port old-c))
                                       (do (swap! http-reloads inc) (assoc srv :routes (:routes new-c)))
                                       :restart))}
                :metrics {:rig/start (fn [_] {:enabled true})}})]

  ;; 1. Static pre-flight validation (zero side effects)
  (let [chk (r/check (mk-cfg 8080 1) {:profile :dev})]
    (println "1. Static check:" (:ok chk) "| topo levels:" (:levels chk)))

  ;; 2. Boot, hot-reload in place, recover from :db crash, and run scoped child rig
  (r/with-system [sys (mk-cfg 8080 1) {:profile :dev}]
    (println "2. Booted:" (select-keys (r/status sys) [:total :counts]))
    (println "   HTTP db view:" (get-in (r/instance sys :http) [:db :read-only]))

    ;; O(Delta) sync! updates :routes -> reloads :http in place, leaves :db untouched!
    (println "3. Plan for route v2:" (r/plan sys (mk-cfg 8080 2)))
    (r/sync! sys (mk-cfg 8080 2))
    (println "   After sync!: db starts =" @db-starts "| http in-place reloads =" @http-reloads)

    ;; DAG-aware :rest-for-one recovery: crashing :db restarts :db + :http, NOT :metrics
    (let [rec (r/notify-crash! sys :db :simulated-disconnect)]
      (println "4. Supervised recovery:" (:strategy rec) "restarted =" (:restarted rec)))

    ;; Freeze :db in place with content-addressed Datom snapshot, inspect causal trace, then thaw!
    (let [fr (r/freeze! sys :db {:reason :demo-maintenance})
          ev (r/trace-event! sys :db :demo/inspected {:snap (get-in fr [:snapshot :id])})]
      (println "5. Frozen :db snapshot:" (get-in fr [:snapshot :id])
               "| causal chain ops:" (mapv :op (r/explain sys (:eid ev))))
      (r/thaw! sys :db {:snapshot (get-in fr [:snapshot :id])}))

    ;; Scoped child rig (e.g. per-tenant workspace) inherits :db and auto-reaps on exit
    (r/with-scope [tenant sys {:tenant/job {:db (r/cap :db :read-only)
                                            :rig/realm :isolated
                                            :rig/start (fn [{:keys [db]}] {:tenant "acme" :db-gen (:gen db)})}}]
      (println "6. Scoped child rig:" (r/instance tenant :tenant/job))))

  ;; 3. Seeded deterministic fault simulation
  (let [sim (r/simulate (mk-cfg 8080 1)
                        {:seed 42
                         :faults [{:fail-once :http}
                                  {:at 2 :crash :db}
                                  {:at 3 :signal :health}]})]
    (println "7. DST simulation:" {:ok (:ok sim) :leaked-realms (:leaked-realms sim) :events (count (:trace sim))})))
