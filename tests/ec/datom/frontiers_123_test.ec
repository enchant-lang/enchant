(ns test.ec.datom.frontiers-123-test
  (:require [datom :as d]
            [datom.change.dbsp.certified :as cert]
            [datom.change.dbsp.compiler :as dbsp]
            [datom.change.dbsp.epistemic :as epistemic]
            [datom.change.dbsp.provenance :as prov]
            [datom.lease :as lease]
            [datom.store.durable :as disk]
            [datom.time.stream :as tstream]
            [dev.test]
            [rig.mesh.agent :as agent]
            [rig.mesh.process :as proc]))

(defn- temp-dir [tag]
  (let [p (str (ec.sys/tmp-dir) "/ec-f123-" tag "-" (ec.sys/unique-id))]
    (ec.io.files/mkdir-p p)
    p))

(defn- cleanup-dir! [p]
  (when (and p (ec.io.files/exists? p))
    (ec.io.files/rm-rf p)))

(def crm-schema
  (into (vec agent/schema)
        [{:db/ident :cust/name      :db/valueType :db.type/string  :db/index true}
         {:db/ident :cust/paid      :db/valueType :db.type/boolean :db/index true}
         {:db/ident :cust/tz        :db/valueType :db.type/string  :db/index true}
         {:db/ident :cust/msg-week  :db/valueType :db.type/boolean :db/index true}
         {:db/ident :cust/next-appt :db/valueType :db.type/boolean :db/index true}
         {:db/ident :cust/opted-out :db/valueType :db.type/boolean :db/index true}
         {:db/ident :adv/name       :db/valueType :db.type/string  :db/index true}
         {:db/ident :adv/tz         :db/valueType :db.type/string  :db/index true}
         {:db/ident :adv/available  :db/valueType :db.type/boolean :db/index true}]))

;; ── Frontier 1 & 2: Zero-Write Time Stream + Epistemic DBSP ─────────────────
(let [conn (d/connect crm-schema)
      q '[:find ?cname ?aname
          :where
          [?c :cust/name ?cname]
          [?c :cust/paid true]
          [?c :cust/msg-week true]
          [?c :cust/tz ?tz]
          [:not [?c :cust/next-appt true]]
          [:not [?c :cust/opted-out true]]
          [?a :adv/name ?aname]
          [?a :adv/tz ?tz]
          [?a :adv/available true]]]
  (try
    (let [r0 (d/transact! conn
                          [{:db/id -1 :cust/name "Alice" :cust/paid true :cust/msg-week true :cust/tz "UTC"}
                           {:db/id -2 :cust/name "Bob"   :cust/paid true :cust/msg-week true :cust/tz "UTC" :cust/next-appt true}
                           {:db/id -3 :adv/name "Sam"    :adv/tz "UTC" :adv/available true :db/expires-at 3000}])
          tok (lease/acquire! conn "crm-dispatcher" "node-1" 1500 {:now 1000}) ;; expires at 2500
          cov0 {:cust/next-appt {:complete? true :expires-at 2000 :grant-valid? true}
                :cust/opted-out {:complete? true :expires-at 5000 :grant-valid? true}}
          ev0 (epistemic/materialize (d/db conn) q {:now 1000 :coverages cov0})
          basis-before (d/basis-t (d/db conn))]

      ;; Initial state at t=1000: Alice+Sam is :present, Bob+Sam is :absent-complete
      (dev.test/assert-eq! "initial present row" (:present-rows ev0) #{["Alice" "Sam"]})
      (dev.test/assert-eq! "initial unknown empty" (:unknown-rows ev0) {})
      (dev.test/assert-eq! "Bob is provably absent" (:state (epistemic/query-row ev0 ["Bob" "Sam"])) :absent-complete)
      (dev.test/assert-eq! "matches oracle at t=1000"
                           (select-keys ev0 [:present-rows :unknown-rows :view-status])
                           (epistemic/eval-epistemic-oracle (d/db conn) q cov0 1000))

      ;; Wire into Frontier 1 unified zero-write time stream!
      (let [ts0 (-> (tstream/make-stream 1000)
                    (tstream/register-view :followup ev0
                                           {:advance-fn epistemic/advance-time
                                            :next-fn epistemic/next-expiry})
                    (tstream/register-observation :cal-sync :cust/next-appt 2000)
                    (tstream/register-deadline :sla-check 2200 :sla {:cust "Alice"}))]
        ;; Next exact deadline is t=2000 (calendar coverage expires!)
        (dev.test/assert-eq! "next deadline is 2000" (tstream/next-deadline ts0 (d/db conn)) 2000)

        ;; Step 1 -> t=2000: calendar expires -> Alice+Sam smoothly degrades :present -> :unknown!
        (let [t1 (tstream/step-next ts0 (d/db conn))
              ts1 (:state t1)
              ev1 (tstream/get-view ts1 :followup)
              kinds1 (set (map :kind (:events t1)))]
          (dev.test/assert-eq! "stepped to t=2000" (:now t1) 2000)
          (dev.test/assert-eq! "emitted view-retracted & observation-expired"
                               kinds1 #{:view-retracted :observation-expired})
          (dev.test/assert-eq! "Alice+Sam moved to :unknown on stale calendar"
                               (:state (epistemic/query-row ev1 ["Alice" "Sam"])) :unknown)
          (dev.test/assert-eq! "stale reason preserved"
                               (:reasons (epistemic/query-row ev1 ["Alice" "Sam"])) [:stale-expired])
          (dev.test/assert-eq! "matches oracle at t=2000"
                               (select-keys ev1 [:present-rows :unknown-rows :view-status])
                               (epistemic/eval-epistemic-oracle (d/db conn) q cov0 2000))
          ;; ZERO Datom writes occurred!
          (dev.test/assert-eq! "zero Datom writes on time tick" (d/basis-t (d/db conn)) basis-before)

          ;; Step 2 -> t=2200: SLA deadline fires
          (let [t2 (tstream/step-next ts1 (d/db conn))
                ts2 (:state t2)]
            (dev.test/assert-eq! "stepped to t=2200" (:now t2) 2200)
            (dev.test/assert-eq! "SLA deadline fired" (mapv :deadline-id (:events t2)) [:sla-check])

            ;; Step 3 -> t=2500: lease expires (zero-write detection!)
            (let [t3 (tstream/step-next ts2 (d/db conn))
                  ts3 (:state t3)]
              (dev.test/assert-eq! "stepped to t=2500" (:now t3) 2500)
              (dev.test/assert-eq! "lease-expired event emitted"
                                   (mapv (juxt :kind :resource :epoch) (:events t3))
                                   [[:lease-expired "crm-dispatcher" (:epoch tok)]])

              ;; Refresh calendar coverage to t=6000 -> Alice+Sam flips right back to :present!
              (let [ev-recovered (epistemic/update-coverage
                                   (tstream/get-view ts3 :followup)
                                   {:cust/next-appt {:complete? true :expires-at 6000 :grant-valid? true}}
                                   2500)
                    ts3b (tstream/update-view ts3 :followup ev-recovered)]
                (dev.test/assert-eq! "recovered to :present" (:present-rows ev-recovered) #{["Alice" "Sam"]})

                ;; Step 4 -> t=3000: Advisor Sam's :db/expires-at fires -> row vanishes completely!
                (let [t4 (tstream/step-next ts3b (d/db conn))
                      ev4 (tstream/get-view (:state t4) :followup)]
                  (dev.test/assert-eq! "stepped to t=3000" (:now t4) 3000)
                  (dev.test/assert-eq! "advisor expiry retracted row" (:present-rows ev4) #{})
                  (dev.test/assert-eq! "still zero Datom writes" (d/basis-t (d/db conn)) basis-before))))))))
    (finally (d/close! conn))))

;; ── Frontier 3: Proof-Carrying Certificates & Self-Correcting Durable Agents ─
(let [dir (temp-dir "certified-agents")
      q-obs '[:find ?run ?sig ?ans
              :where
              [?o :discover/tier :observation]
              [?o :discover/run ?run]
              [?o :discover/sig ?sig]
              [?o :discover/answer ?ans]]]
  (try
    (let [conn (d/connect-with (disk/open dir {:layout :paged-ranges}) crm-schema)]
      (try
        (let [t0 10000
              tok1 (lease/acquire! conn "agent-fleet" "agent-host-1" 5000 {:now t0})
              r0 (d/transact! conn
                              [{:db/id -1 :discover/tier :observation :discover/run "r1" :discover/vocab "v1"
                                :discover/sig "sig-A" :discover/input "in-A" :discover/answer "ans-A"
                                :db/expires-at (+ t0 4000)}
                               {:db/id -2 :discover/tier :observation :discover/run "r1" :discover/vocab "v1"
                                :discover/sig "sig-B" :discover/input "in-B" :discover/answer "ans-B"
                                :db/expires-at (+ t0 4000)}
                               {:db/id -3 :discover/tier :quotient :discover/run "r1" :discover/vocab "v1"
                                :discover/sig "sig-A" :discover/mode :exact :discover/answer "ans-A"
                                :discover/support 1 :discover/derived-from [-1]}
                               {:db/id -4 :discover/tier :quotient :discover/run "r1" :discover/vocab "v1"
                                :discover/sig "sig-B" :discover/mode :exact :discover/answer "ans-B"
                                :discover/support 1 :discover/derived-from [-2]}
                               {:db/id -5 :discover/tier :strategy :discover/run "r1" :discover/answer "keep-tier3"}])
              obs-a (get (:tempids r0) -1)
              ev0 (epistemic/materialize (:db-after r0) q-obs {:now t0})
              cert-a (cert/certify ev0 ["r1" "sig-A" "ans-A"] t0 {:lease tok1})
              cert-b (cert/certify ev0 ["r1" "sig-B" "ans-B"] t0 {:lease tok1})]

          ;; Verify certificates: valid now, tampered fails, expired fails
          (let [v-a (cert/verify-certificate cert-a (d/db conn) t0)]
            (when-not (:valid? v-a) (println "cert-a verify failed:" v-a :cert cert-a))
            (dev.test/assert-eq! "cert-a valid at t0" (:valid? v-a) true))
          (dev.test/assert-eq! "cert-a valid-until = min(obs expiry, lease expiry)" (:valid-until cert-a) (+ t0 4000))
          (dev.test/assert-eq! "tampered cert rejected"
                               (:reasons (cert/verify-certificate (assoc cert-a :answer ["hacked"]) (d/db conn) t0))
                               [:tampered-digest])
          (dev.test/assert-eq! "expired cert rejected"
                               (:reasons (cert/verify-certificate cert-a (d/db conn) (+ t0 4000)))
                               [:certificate-expired])

          ;; Commit two durable fenced agent plans backed by cert-a and cert-b
          (agent/commit-belief-step! conn "agent-A" "plan-A-1" cert-a
                                     {:kind :send-offer :payload {:target "sig-A"}}
                                     {:lease tok1 :now (+ t0 10)})
          (agent/commit-belief-step! conn "agent-B" "plan-B-1" cert-b
                                     {:kind :send-offer :payload {:target "sig-B"}}
                                     {:lease tok1 :now (+ t0 10)})

          ;; Refuses committing a plan backed by an invalid/expired belief!
          (let [bad-err (try
                          (agent/commit-belief-step! conn "agent-C" "plan-C-1" cert-a
                                                     {:kind :send-offer :payload {}}
                                                     {:lease tok1 :now (+ t0 4500)})
                          nil
                          (catch e (ex-data e)))]
            (dev.test/assert-eq! "expired belief refuses plan commit" (:kind bad-err) :belief-invalid))

          ;; Counterexample arrives for obs-a BEFORE outbox dispatch!
          (let [pstate (atom (prov/index-db (d/db conn)))
                _ (prov/retract-observation! conn pstate obs-a)
                dispatched-targets (atom [])
                res (agent/dispatch-verified-actions!
                      conn "agent-host-1"
                      (fn [ob]
                        (swap! dispatched-targets conj (:target (:payload ob)))
                        {:status :done :result :sent})
                      (+ t0 50)
                      {:lease tok1})
                pa (proc/read-process (d/db conn) "agent-A")
                pb (proc/read-process (d/db conn) "agent-B")
                tier3 (d/q '[:find ?n :where [?e :discover/tier :strategy] [?e :discover/answer ?n]] (d/db conn))]
            ;; agent-A auto-invalidated & cancelled (NEVER fired!), agent-B fired cleanly!
            (dev.test/assert-eq! "only agent-A invalidated" (mapv :agent-id (:reconciled res)) ["agent-A"])
            (dev.test/assert-eq! "agent-A reason is :support-retracted"
                                 (:reasons (first (:reconciled res))) [:support-retracted])
            (dev.test/assert-eq! "agent-A transitioned to :needs-replan" (:stage (:state pa)) :needs-replan)
            (dev.test/assert-eq! "agent-B stayed :planned" (:stage (:state pb)) :planned)
            (dev.test/assert-eq! "only sig-B external action executed!" @dispatched-targets ["sig-B"])
            (dev.test/assert-eq! "Tier-3 strategy preserved" tier3 #{["keep-tier3"]})))
        (finally (d/close! conn))))
    (finally (cleanup-dir! dir))))

(println "PASS: frontiers_123_test")
