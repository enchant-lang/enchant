;; tests/ec/rig/rig_test.ec — Comprehensive native tests for `rig`
;; (graph, modules, groups, composite keys, signals, plugins, Realms,
;; capability attenuation, CL restarts, O(Delta) sync!, DAG OTP supervision,
;; Datom/DBSP reactive watch, scoped child rigs, and deterministic simulation).

(ns ec.rig.rig-test
  (:require [ec.core.conditions :as conds]
            [auth.biscuit.crypto :as bc]
            [rig :as r]
            [rig.graph :as graph]
            [rig.signal :as sig]
            [rig.supervisor :as sup]
            [rig.state :as rstate]
            [rig.trace :as rtrace]))

(defn- assert-eq! [label actual expected]
  (when (not= actual expected)
    (throw (str "FAIL " label ": expected " (pr-str expected) " got " (pr-str actual)))))

(defn- wait-until! [pred timeout-ms]
  (let [deadline (+ (ec.core.time/system-time :millisecond) timeout-ms)]
    (loop []
      (cond
        (pred) true
        (>= (ec.core.time/system-time :millisecond) deadline) false
        :else (do (ec.os/poll [] 10) (recur))))))

;; ── 1. Pure Blueprint Algebra: env, profile, modules, groups, refset, check ──

(r/defmodule :test.rig/api-mod
  (fn [{:keys [port db]} _opts]
    {:test.rig/router {:db db :routes (r/refset :test.rig/route)}
     :test.rig/http   {:port port :router (r/ref :test.rig/router)}}))

(derive :test.rig/orders-route :test.rig/route)
(derive :test.rig/users-route :test.rig/route)

(let [cfg {:test.rig/env {:port (r/env "RIG_TEST_PORT" 8080 :int)
                          :debug? (r/env "RIG_TEST_DEBUG" false :bool)
                          :mode (r/profile {:dev :local :prod :cluster})}
           :test.rig/db {:mode (r/ref :test.rig/env :mode)}
           :test.rig/orders-route {:name :orders}
           [:test.rig/users-route :v2] {:name :users-v2}
           :test.rig/api-mod {:port (r/ref :test.rig/env :port)
                              :db (r/ref :test.rig/db)}
           ;; Explicit user key overrides module default!
           :test.rig/http {:port 9090}
           ;; Encapsulated group with local-ref
           :workers (r/group {:queue {:cap 64}
                              :runner {:q (r/local-ref :queue)
                                       :db (r/ref :test.rig/db)}})
           :unused (r/disabled)}
      chk (r/check cfg {:profile :prod :env {"RIG_TEST_PORT" "7777" "RIG_TEST_DEBUG" "true"}})
      exp (:expanded chk)]
  (assert-eq! "check valid blueprint" (:ok chk) true)
  (assert-eq! "env coerced int" (get-in exp [:test.rig/env :port]) 7777)
  (assert-eq! "env coerced bool" (get-in exp [:test.rig/env :debug?]) true)
  (assert-eq! "profile selected :prod" (get-in exp [:test.rig/env :mode]) :cluster)
  (assert-eq! "user key won over module default" (get-in exp [:test.rig/http :port]) 9090)
  (assert (contains? exp [:workers :queue]) "group flattened :queue")
  (assert (contains? exp [:workers :runner]) "group flattened :runner")
  (assert-eq! "local-ref rewritten to composite key"
              (get-in exp [[:workers :runner] :q])
              (r/ref [:workers :queue]))
  (assert (not (contains? exp :unused)) "disabled component omitted")
  ;; Parallel levels: :test.rig/env, :test.rig/orders-route, [:test.rig/users-route :v2], [:workers :queue] all level 0
  (assert (> (count (first (:levels chk))) 1) "independent roots share parallel level 0")

  ;; Config slicing: only & except
  (let [sliced (r/only cfg [:test.rig/db] {:profile :dev})
        trimmed (r/except cfg [:test.rig/db] {:profile :dev})]
    (assert-eq! "only keeps transitive deps" (set (keys sliced)) #{:test.rig/env :test.rig/db})
    (assert (not (contains? trimmed :test.rig/http)) "except drops transitive dependents of :db")
    (assert (contains? trimmed :test.rig/orders-route) "except keeps unrelated branches"))

  ;; Static check catches missing refs, cycles, and schema errors
  (let [bad-ref (r/check {:a {:b (r/ref :missing)}})
        bad-cyc (r/check {:a {:b (r/ref :b)} :b {:a (r/ref :a)}})
        bad-sch (r/check {:a {:rig/schema {:port :int} :port "not-an-int"}})]
    (assert-eq! "missing ref caught statically" (:error (first (:errors bad-ref))) :missing-ref)
    (assert-eq! "cycle caught statically" (:error (first (:errors bad-cyc))) :cycle)
    (assert-eq! "schema violation caught statically" (:error (first (:errors bad-sch))) :schema-violation)))

;; ── 2. Lifecycle Signals, Pre/Post Hooks, Plugins, Custom Signals & Realms ───

(let [events (atom [])
      leaked-view-id (atom nil)]
  (r/defsignal :test.rig/drain {:order :reverse})

  (let [cfg {:rig/plugins [{:name :audit-plugin
                            :pre-signal (fn [ctx] (swap! events conj [:pre (:signal ctx) (:key ctx)]) ctx)
                            :post-signal (fn [ctx] (swap! events conj [:post (:signal ctx) (:key ctx) (:ok ctx)]) ctx)}]
             :db {:rig/realm :isolated
                  :rig/pre-start (fn [_] (swap! events conj [:hook :pre-start :db]))
                  :rig/start (fn [_]
                               ;; Allocate a DBSP view inside this component's isolated Realm!
                               (let [vid (ec.data.views/new)]
                                 (ec.data.views/set-group! vid 1 10)
                                 (ec.data.views/delta! vid 1 1 99 1)
                                 (reset! leaked-view-id vid)
                                 {:db/vid vid :migrated? false}))
                  :rig/post-start (fn [inst _]
                                    (swap! events conj [:hook :post-start :db])
                                    (assoc inst :migrated? true))
                  :rig/stop (fn [_] (swap! events conj [:hook :stop :db]))
                  :rig/health (fn [_] :healthy)
                  :rig/signals {:test.rig/drain (fn [_ _ _] (swap! events conj [:drain :db]) :drained-db)}
                  :rig/view (fn [inst cap-spec _]
                              (case cap-spec
                                :read-only {:read-only true :migrated? (:migrated? inst)}
                                :forbidden :denied
                                inst))}
             :svc {:db (r/cap :db :read-only)
                   :rig/start (fn [{:keys [db]}]
                                (assert-eq! "post-start ran before dependent started" (:migrated? db) true)
                                (assert-eq! "capability view enforced read-only" (:read-only db) true)
                                (swap! events conj [:hook :start :svc])
                                {:ready true})
                   :rig/stop (fn [_] (swap! events conj [:hook :stop :svc]))
                   :rig/signals {:test.rig/drain (fn [_ _ _] (swap! events conj [:drain :svc]) :drained-svc)}}}
        sys (r/start! cfg)]
    (assert-eq! "svc started" (:ready (r/instance sys :svc)) true)
    ;; Custom reverse-order signal :test.rig/drain runs :svc BEFORE :db
    (let [dr (r/signal! sys :test.rig/drain)
          h (r/signal! sys :health)]
      (assert-eq! "drain results" (:results dr) {:svc :drained-svc :db :drained-db})
      (assert-eq! "health results" (:results h) {:db :healthy :svc :healthy})
      (let [drain-order (vec (keep #(when (= :drain (first %)) (second %)) @events))]
        (assert-eq! "reverse signal order" drain-order [:svc :db])))
    ;; Stop reaps :db's isolated Realm in O(1)!
    (r/stop! sys)
    (let [stop-order (vec (keep #(when (and (= :hook (first %)) (= :stop (second %))) (nth % 2)) @events))]
      (assert-eq! "reverse stop order" stop-order [:svc :db]))
    ;; Verify the Realm-owned DBSP view was deterministically reclaimed on stop!
    (let [after-err (try (ec.data.views/total @leaked-view-id 10) :still-alive (catch e (str e)))]
      (assert (string? after-err) "isolated Realm view reclaimed on stop!"))))

;; Capability attenuation: Ed25519 Biscuit fallback & explicit :denied failure
(let [cfg {:broker {:rig/start (fn [_] {:endpoint "gw"})}
           :client {:gw (r/cap :broker {:biscuit {:routes #{"deepseek"}}})
                    :rig/start (fn [{:keys [gw]}] gw)}}]
  (r/with-system [sys cfg]
    (let [c (r/instance sys :client)]
      (assert-eq! "biscuit cap token verifies cryptographically"
                  (bc/verify (:rig/public-key c) (:rig/biscuit c))
                  true))))

;; ── 3. Resumable Common Lisp Conditions & Restarts + Rollback ────────────────

;; 3a. :reconfigure restart fixes bad port IN PLACE without restarting :db!
(let [db-starts (atom 0)
      cfg {:db {:rig/start (fn [_] (swap! db-starts inc) {:conn :live})}
           :http {:port 80
                  :db (r/ref :db)
                  :rig/start (fn [{:keys [port]}]
                               (if (< port 1024)
                                 (throw (ex-info "port privileged" {:reason :port-in-use :port port}))
                                 {:listening port}))}}]
  (let [sys (conds/with-condition-handler
              (fn [c restarts]
                (if (and (= :rig/signal-failed (:type c))
                         (= :http (:key c))
                         (:reconfigure restarts))
                  [:invoke :reconfigure (assoc (:config c) :port 8080)]
                  [:invoke :rollback]))
              (fn [] (r/start! cfg)))]
    (try
      (assert-eq! "db started exactly once (not rolled back)" @db-starts 1)
      (assert-eq! "http resumed in place on port 8080" (:listening (r/instance sys :http)) 8080)
      (finally
        (r/stop! sys)))))

;; 3b. :optional? skips cleanly; unhandled required failure rolls back in reverse order
(let [stopped (atom [])
      cfg-opt {:db {:rig/start (fn [_] :ok) :rig/stop (fn [_] (swap! stopped conj :db))}
               :metrics {:rig/optional? true :rig/start (fn [_] (throw "metrics down"))}}
      cfg-fail {:a {:rig/start (fn [_] :a) :rig/stop (fn [_] (swap! stopped conj :a))}
                :b {:a (r/ref :a) :rig/start (fn [_] :b) :rig/stop (fn [_] (swap! stopped conj :b))}
                :c {:b (r/ref :b) :rig/start (fn [_] (throw "boom"))}}]
  (r/with-system [sys cfg-opt]
    (assert-eq! "optional component skipped" (:state (first (filter #(= :metrics (:key %)) (:components (r/status sys))))) :skipped))
  (reset! stopped [])
  (let [err (try (r/start! cfg-fail {:parallel? false}) nil (catch e e))]
    (assert (some? err) "required failure threw")
    (assert-eq! "rollback halted in reverse topo order" @stopped [:b :a])))

;; ── 4. O(Delta) Live Hot-Reload (`plan` & `sync!`) + Datom/DBSP `watch!` ─────

(let [db-starts (atom 0)
      http-starts (atom 0)
      http-reloads (atom 0)
      deltas (atom [])
      mk-cfg (fn [port route-ver]
               {:db {:url "mem://1"
                     :rig/start (fn [c] (swap! db-starts inc) {:id @db-starts :url (:url c)})}
                :routes {:ver route-ver
                         :rig/start (fn [c] {:ver (:ver c)})}
                :http {:port port
                       :db (r/ref :db)
                       :routes (r/ref :routes)
                       :rig/start (fn [c] (swap! http-starts inc) {:start-id @http-starts :port (:port c) :routes (:routes c)})
                       :rig/reload (fn [srv new-c old-c]
                                     (if (= (:port new-c) (:port old-c))
                                       (do (swap! http-reloads inc) (assoc srv :routes (:routes new-c)))
                                       :restart))}})
      sys (r/start! (mk-cfg 8080 1))
      w (r/watch! sys (fn [d] (swap! deltas conj d)))]
  (try
    ;; Change only :routes -> :db untouched, :http hot-reloaded in place!
    (let [p1 (r/plan sys (mk-cfg 8080 2))]
      (assert-eq! "plan keeps :db unchanged" (:unchanged p1) [:db])
      (assert-eq! "plan hot-reloads :http" (:reload p1) [:http])
      (r/sync! sys (mk-cfg 8080 2))
      (assert-eq! ":db never restarted" @db-starts 1)
      (assert-eq! ":http not restarted on route change" @http-starts 1)
      (assert-eq! ":http reloaded in place" @http-reloads 1)
      (assert-eq! ":http got new routes" (get-in (r/instance sys :http) [:routes :ver]) 2))

    ;; Change :port -> :http reload returns :restart -> clean restart while :db STILL untouched!
    (r/sync! sys (mk-cfg 9090 2))
    (assert-eq! ":db STILL untouched" @db-starts 1)
    (assert-eq! ":http restarted on port change" @http-starts 2)
    (assert-eq! ":http listening on new port" (:port (r/instance sys :http)) 9090)

    ;; Zero-polling DBSP watch observed sync deltas + Datom history recorded events
    (assert-eq! "status tracks all 3 distinct components" (:total (r/status sys)) 3)
    (assert (wait-until! #(> (count @deltas) 0) 2000) "DBSP watch received live sync deltas")
    (assert (>= (count (r/history sys :http)) 2) "bitemporal history recorded :http lifecycle")
    (finally
      ((:close! w))
      (r/stop! sys))))

;; ── 5. DAG-Aware OTP Supervision (`:rest-for-one`, actor `:DOWN`, intensity) ─

(let [starts (atom {:db 0 :http 0 :metrics 0 :worker 0})
      cfg {:db {:rig/supervise :rest-for-one
                :rig/start (fn [_] (swap! starts update :db inc) {:db-gen (:db @starts)})}
           :http {:db (r/ref :db)
                  :rig/start (fn [{:keys [db]}] (swap! starts update :http inc) {:http-gen (:http @starts) :db db})}
           :metrics {:rig/start (fn [_] (swap! starts update :metrics inc) {:m-gen (:metrics @starts)})}
           :worker {:rig/supervise :one-for-one
                    :rig/start (fn [_] (swap! starts update :worker inc) {:w-gen (:worker @starts)})}}
      sys (r/start! cfg {:max-restarts 2})]
  (try
    ;; Crash :db under :rest-for-one -> restarts :db AND :http, leaves :metrics & :worker untouched!
    (let [r1 (r/notify-crash! sys :db :conn-lost)]
      (assert-eq! "rest-for-one recovered" (:ok r1) true)
      (assert-eq! "rest-for-one restarted downstream DAG only" (:restarted r1) [:db :http])
      (assert-eq! ":metrics untouched" (:metrics @starts) 1)
      (assert-eq! ":worker untouched" (:worker @starts) 1)
      (assert-eq! ":http wired to new :db gen 2" (get-in (r/instance sys :http) [:db :db-gen]) 2))

    ;; Crash :worker under :one-for-one -> restarts ONLY :worker!
    (let [r2 (r/notify-crash! sys :worker :oom)]
      (assert-eq! "one-for-one restarted only :worker" (:restarted r2) [:worker])
      (assert-eq! ":db untouched" (:db @starts) 2))

    ;; Exceed restart intensity (max-restarts = 2) on :db -> escalates cleanly!
    (assert-eq! "2nd :db crash recovers" (:ok (r/notify-crash! sys :db :c2)) true)
    (let [r3 (r/notify-crash! sys :db :c3)]
      (assert-eq! "3rd :db crash escalates" (:escalated? r3) true))

    ;; Live actor PID monitoring via Process/monitor (:DOWN auto-recovery!)
    (let [victim (spawn (fn [] (receive :die (throw "crash") (after 2000 :ok))))]
      (sup/attach-pid! (:supervisor sys) :worker victim)
      (ec.system.process/send victim :die)
      (assert (wait-until! #(>= (:worker @starts) 3) 2000)
              "supervisor automatically recovered :worker on actor :DOWN"))
    (finally
      (r/stop! sys))))

;; ── 6. Scoped Child Systems (`with-scope`) ───────────────────────────────────

(let [parent-stopped? (atom false)
      child-stopped? (atom false)
      parent-cfg {:db {:rig/start (fn [_] {:conn "parent-db"})
                       :rig/stop (fn [_] (reset! parent-stopped? true))}}
      child-cfg {:tenant-svc {:db (r/ref :db)
                              :rig/realm :isolated
                              :rig/start (fn [{:keys [db]}] {:tenant "acme" :conn (:conn db)})
                              :rig/stop (fn [_] (reset! child-stopped? true))}}]
  (r/with-system [parent parent-cfg]
    (r/with-scope [child parent child-cfg]
      (assert-eq! "child inherited parent :db" (:conn (r/instance child :tenant-svc)) "parent-db"))
    (assert-eq! "child stopped cleanly on scope exit" @child-stopped? true)
    (assert-eq! "parent untouched when child stopped" @parent-stopped? false))
  (assert-eq! "parent stopped on outer exit" @parent-stopped? true))

;; ── 7. Deterministic Simulation Testing (`rig/simulate`) ─────────────────────

(let [sim-cfg {:db {:rig/realm :isolated
                    :rig/supervise :rest-for-one
                    :rig/start (fn [_] {:v 1})}
               :api {:db (r/ref :db)
                     :rig/start (fn [{:keys [db]}] {:ok true :db db})}
               :cache {:rig/start (fn [_] {:warm true})}}
      run1 (r/simulate sim-cfg {:seed 42
                                :faults [{:fail-once :api}
                                         {:at 2 :crash :db}
                                         {:at 3 :signal :health}
                                         {:random-crashes 2}]})
      run2 (r/simulate sim-cfg {:seed 42
                                :faults [{:fail-once :api}
                                         {:at 2 :crash :db}
                                         {:at 3 :signal :health}
                                         {:random-crashes 2}]})]
  (assert-eq! "simulation passed" (:ok run1) true)
  (assert-eq! "zero leaked isolated realms" (:leaked-realms run1) [])
  (assert (some #(= :condition-retry (:event %)) (:trace run1)) "fail-once recovered via CL :retry restart")
  (assert (some #(= :recovered (:event %)) (:trace run1)) "crash recovered via supervisor")
  (assert-eq! "same seed produces deterministic identical trace order"
              (mapv (fn [e] [(:tick e) (:event e) (:key e)]) (:trace run1))
              (mapv (fn [e] [(:tick e) (:event e) (:key e)]) (:trace run2))))

;; ── 8. Latest Datom Features: Composite Tuple Index, Time-Travel & ECR2 Store ─

(let [dir (str "/tmp/ec-rig-ecr2-" (ec.sys/pid) "-" (ec.sys/unique-id))
      cfg1 {:db {:v 1 :rig/start (fn [c] c)}
            :api {:db (r/ref :db) :rig/start (fn [c] c) :rig/reload (fn [_ n _] n)}}
      cfg2 {:db {:v 1 :rig/start (fn [c] c)}
            :api {:db (r/ref :db) :banner "v2" :rig/start (fn [c] c) :rig/reload (fn [_ n _] n)}}]
  (try
    (let [sys (r/start! cfg1 {:state-dir dir :sys-id "prod-1"})
          tr (:tracker sys)
          t1 (rstate/basis-t tr)]
      (assert-eq! "composite tuple AVET finds started comps"
                  (set (rstate/components-by-state tr :started))
                  #{:db :api})
      (r/sync! sys cfg2)
      ;; Time-travel as-of t1 shows :api was :started before sync! reloaded it!
      (let [snap-t1 (rstate/as-of tr t1)
            snap-now (rstate/status tr)
            api-t1 (:state (first (filter #(= :api (:key %)) (:components snap-t1))))
            api-now (:state (first (filter #(= :api (:key %)) (:components snap-now))))
            chg (rstate/component-changes tr :api :rig.comp/state)]
        (assert-eq! "as-of t1 sees :started" api-t1 :started)
        (assert-eq! "current sees :reloaded" api-now :reloaded)
        (assert (>= (count (filter :added chg)) 2) "datom/changes recorded state transition trail"))
      (r/stop! sys))
    ;; Reopen durable ECR2 store after stop! and verify history & stopped state survived!
    (let [tr2 (rstate/open! {:dir dir :sys-id "prod-1"})]
      (try
        (assert-eq! "ECR2 persisted both components" (:total (rstate/status tr2)) 2)
        (assert-eq! "ECR2 composite tuple AVET survived reopen"
                    (set (rstate/components-by-state tr2 :stopped))
                    #{:db :api})
        (assert (>= (count (rstate/history tr2 :api)) 2)
                "ECR2 persisted bitemporal lifecycle history across restart")
        (finally
          (rstate/close! tr2))))
    (finally
      (ec.io.files/rm-rf dir)
      (ec.io.files/rm-rf (str dir ".blobs")))))

;; ── 9. Component Freezing, Content-Addressed Datom Snapshots & Causal Trace ──

(let [cache-starts (atom 0)
      mk-cfg (fn [ver]
               {:cache {:ver ver
                        :rig/supervise :one-for-one
                        :rig/start (fn [c]
                                     (swap! cache-starts inc)
                                     {:ver (:ver c) :entries {"a" 1 "b" 2} :mode :live})
                        :rig/freeze (fn [inst] (assoc inst :mode :frozen))
                        :rig/thaw (fn [snap-val _cfg] (assoc snap-val :mode :live))}
                :api {:ver ver
                      :cache (r/ref :cache)
                      :rig/start (fn [c] {:ver (:ver c) :cache (:cache c)})
                      :rig/reload (fn [inst n _] (assoc inst :ver (:ver n)))}})
      sys (r/start! (mk-cfg 1))]
  (try
    (let [tr (:tracker sys)
          t1 (rstate/basis-t tr)
          ;; Freeze :cache -> captures SHA-256 snapshot in Datom, sets :frozen state!
          fr (r/freeze! sys :cache {:reason :debug-capture})
          snap (:snapshot fr)]
      (assert-eq! "freeze! ok" (:ok fr) true)
      (assert-eq! "freeze! hook ran" (:mode (r/instance sys :cache)) :frozen)
      (assert (string? (:digest snap)) "snapshot has SHA-256 digest")
      (assert-eq! "snapshot persisted in Datom" (:digest (r/snapshot sys :cache (:id snap))) (:digest snap))
      (assert-eq! "composite tuple AVET finds :frozen" (rstate/components-by-state tr :frozen) [:cache])

      ;; O(Delta) sync! pins frozen :cache while reloading :api!
      (let [pl (r/plan sys (mk-cfg 2))]
        (assert-eq! "plan reports :cache pinned under :frozen" (:frozen pl) [:cache])
        (assert-eq! "plan excludes :cache from restart" (:restart pl) []))
      (r/sync! sys (mk-cfg 2))
      (assert-eq! "frozen :cache did NOT restart on sync!" @cache-starts 1)
      (assert-eq! ":cache remained at ver 1 while frozen" (:ver (r/instance sys :cache)) 1)
      (assert-eq! ":api still hot-reloaded to ver 2" (:ver (r/instance sys :api)) 2)

      ;; Supervisor pauses automatic crash recovery while component is frozen!
      (let [cr (r/notify-crash! sys :cache :probe)]
        (assert-eq! "supervisor paused recovery for frozen component" (:frozen? cr) true)
        (assert-eq! "frozen :cache start count unchanged" @cache-starts 1))

      ;; Mutate snapshot restore test + thaw! restores :cache back to live :started!
      (let [th (r/thaw! sys :cache {:snapshot (:id snap)})]
        (assert-eq! "thaw! ok" (:ok th) true)
        (assert-eq! "thaw! hook ran" (:mode (r/instance sys :cache)) :live)
        (assert-eq! "thawed from saved snapshot id" (:thawed-from th) (:id snap))
        (assert-eq! "no frozen components remain" (rstate/components-by-state tr :frozen) []))

      ;; Custom trace event + HLC causal ancestry (`explain`) + Datom `trace-diff`!
      (let [custom-ev (r/trace-event! sys :cache :cache/miss {:key "z" :error :not-found})
            chain (r/explain sys (:eid custom-ev))
            ops (mapv :op chain)
            t2 (rstate/basis-t tr)
            tdiff (rtrace/trace-diff tr (:tracer sys) t1 t2)]
        (assert-eq! "causal chain starts at :start" (first ops) :start)
        (assert (some #(= :freeze %) ops) "causal chain includes :freeze")
        (assert (some #(= :thaw %) ops) "causal chain includes :thaw")
        (assert-eq! "causal chain ends at custom :cache/miss" (last ops) :cache/miss)
        (assert (seq (r/trace sys {:error? true})) "trace filter :error? finds error events")
        (assert (seq (:state-changes tdiff)) "trace-diff captures state changes between t1 and t2")))
    (finally
      (r/stop! sys))))

(println "ALL rig (graph, signal, supervisor, state, trace, freeze, sim) tests passed!")
:ok
