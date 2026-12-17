;; examples/datom-live/crm-pressure-test.ec
;; End-to-End HighLevel-Style CRM Pressure Test across ALL Datom Next layers:
;;
;; Business question (from datom-capabilities-and-applications.ec.org):
;;   "Which customers have paid, have NO next appointment, received a message
;;    last week, and have an advisor available in their time zone?"
;;
;; Exercises on a real durable Datom store (300 customers, 30 advisors, 3 TZs):
;;   1. Epistemic DBSP 4-way join + dual negation (:not next-appt, :not opted-out)
;;   2. Incremental speedup vs full datom/q across live mutations
;;   3. Proof-carrying reactive certificates bound to a native fenced lease
;;   4. Zero-write time stream expiring Calendar freshness -> live :present -> :unknown
;;   5. Self-correcting fenced durable follow-up dispatcher refusing stale/opted-out/
;;      newly-booked/revoked reminders (zero false reminders!)

(ns crm-pressure-test-demo
  (:require [datom :as d]
            [datom.change.dbsp.certified :as cert]
            [datom.change.dbsp.epistemic :as epistemic]
            [datom.lease :as lease]
            [datom.store.durable :as disk]
            [datom.time.stream :as tstream]
            [rig.mesh.agent :as agent]
            [rig.mesh.process :as proc]))

(def crm-schema
  (into (vec agent/schema)
        [{:db/ident :cust/id        :db/valueType :db.type/string  :db/unique :db.unique/identity}
         {:db/ident :cust/name      :db/valueType :db.type/string  :db/index true}
         {:db/ident :cust/paid      :db/valueType :db.type/boolean :db/index true}
         {:db/ident :cust/msg-week  :db/valueType :db.type/boolean :db/index true}
         {:db/ident :cust/tz        :db/valueType :db.type/string  :db/index true}
         {:db/ident :cust/next-appt :db/valueType :db.type/boolean :db/index true}
         {:db/ident :cust/opted-out :db/valueType :db.type/boolean :db/index true}
         {:db/ident :adv/id         :db/valueType :db.type/string  :db/unique :db.unique/identity}
         {:db/ident :adv/name       :db/valueType :db.type/string  :db/index true}
         {:db/ident :adv/tz         :db/valueType :db.type/string  :db/index true}
         {:db/ident :adv/available  :db/valueType :db.type/boolean :db/index true}]))

(def followup-query
  '[:find ?cid ?cname ?aid ?tz
    :where
    [?c :cust/id ?cid]
    [?c :cust/name ?cname]
    [?c :cust/paid true]
    [?c :cust/msg-week true]
    [?c :cust/tz ?tz]
    [:not [?c :cust/next-appt true]]
    [:not [?c :cust/opted-out true]]
    [?a :adv/id ?aid]
    [?a :adv/tz ?tz]
    [?a :adv/available true]])

(defn- run-crm []
  (let [dir (str (ec.sys/tmp-dir) "/ec-crm-pressure-" (ec.sys/unique-id))
        tzs ["America/New_York" "Europe/London" "Asia/Tokyo"]
        t0 1000000]
    (ec.io.files/mkdir-p dir)
    (try
      (let [conn (d/connect-with (disk/open dir {:layout :paged-ranges}) crm-schema)]
        (try
          ;; 1. Seed 300 customers + 30 advisors on durable disk
          (let [adv-tx (mapv (fn [i]
                               {:db/id (- -1 i)
                                :adv/id (str "adv-" i)
                                :adv/name (str "Advisor-" i)
                                :adv/tz (nth tzs (rem i 3))
                                :adv/available (< (rem i 5) 2)}) ;; 12 available advisors (4/TZ)
                             (range 30))
                cust-tx (mapv (fn [i]
                                (cond-> {:db/id (- -100 i)
                                         :cust/id (str "cust-" i)
                                         :cust/name (str "Customer-" i)
                                         :cust/paid (< (rem i 4) 3)
                                         :cust/msg-week (< (rem i 3) 2)
                                         :cust/tz (nth tzs (rem i 3))}
                                  (= 0 (rem i 2)) (assoc :cust/next-appt true)
                                  (= 0 (rem i 11)) (assoc :cust/opted-out true)))
                              (range 300))
                r-seed (d/transact! conn (into adv-tx cust-tx))
                tok (lease/acquire! conn "crm-followup" "dispatcher-1" 10000 {:now t0})
                cov0 {:cust/next-appt {:complete? true :expires-at (+ t0 3000) :grant-valid? true}
                      :cust/opted-out {:complete? true :expires-at (+ t0 8000) :grant-valid? true}}
                t-m0 (ec.core.time/monotonic :microsecond)
                ev0 (epistemic/materialize (d/db conn) followup-query {:now t0 :coverages cov0})
                t-m1 (ec.core.time/monotonic :microsecond)]
            (println "1. CRM Seeded (300 customers, 30 advisors, durable disk):")
            (println "   eligible [customer, advisor] pairs:" (count (:present-rows ev0))
                     "materialize-ms:" (/ (- t-m1 t-m0) 1000.0))

            ;; 2. Benchmark 15 live CRM mutations: Epistemic DBSP vs full datom/q
            (let [t-inc (atom 0)
                  t-full (atom 0)
                  ev-cur
                  (reduce
                    (fn [ev i]
                      (let [cid (str "cust-" (+ 1 (* i 2))) ;; toggle appointment or payment
                            eid (first (d/eids-by (d/db conn) :cust/id cid))
                            tx (if (even? i)
                                 [{:db/id eid :cust/next-appt true}]
                                 [{:db/id eid :cust/opted-out true}])
                            rep (d/transact! conn tx)
                            a0 (ec.core.time/monotonic :microsecond)
                            ev2 (epistemic/advance ev rep {:now (+ t0 10 i)})
                            a1 (ec.core.time/monotonic :microsecond)
                            full (d/q followup-query (:db-after rep))
                            a2 (ec.core.time/monotonic :microsecond)]
                        (swap! t-inc + (- a1 a0))
                        (swap! t-full + (- a2 a1))
                        (assert (= (:present-rows ev2) full) (str "CRM oracle mismatch at " i))
                        ev2))
                    ev0
                    (range 15))
                  inc-ms (/ @t-inc 1000.0)
                  full-ms (/ @t-full 1000.0)
                  speedup (if (pos? @t-inc) (/ (double @t-full) (double @t-inc)) 0.0)]
              (println "2. Live CRM incremental maintenance (15 mutations, 15/15 exact oracle match):")
              (println "   Epistemic DBSP:" inc-ms "ms | full datom/q:" full-ms "ms | speedup:" speedup "x")

              ;; 3. Mint proof-carrying certificates for 2 DISTINCT eligible customers and schedule fenced follow-ups
              (let [sorted-rows (sort-by pr-str (:present-rows ev-cur))
                    row-keep (first sorted-rows)
                    row-cancel (first (filter #(not= (first %) (first row-keep)) sorted-rows))
                    c-t0 (ec.core.time/monotonic :microsecond)
                    cert-keep (cert/certify ev-cur row-keep (+ t0 50) {:lease tok})
                    cert-cancel (cert/certify ev-cur row-cancel (+ t0 50) {:lease tok})
                    v-ok (cert/verify-certificate cert-keep (d/db conn) (+ t0 50))
                    c-t1 (ec.core.time/monotonic :microsecond)]
                (assert (:valid? v-ok))
                (println "3. Proof-carrying certificates minted & verified in"
                         (/ (- c-t1 c-t0) 1000.0) "ms | valid-until:" (:valid-until cert-keep))

                (agent/commit-belief-step! conn (str "followup-" (first row-keep)) "cmd-f1" cert-keep
                                           {:kind :send-reminder :payload {:cust (first row-keep) :adv (nth row-keep 2)}}
                                           {:lease tok :now (+ t0 60)})
                (agent/commit-belief-step! conn (str "followup-" (first row-cancel)) "cmd-f2" cert-cancel
                                           {:kind :send-reminder :payload {:cust (first row-cancel) :adv (nth row-cancel 2)}}
                                           {:lease tok :now (+ t0 60)})

                ;; Before dispatch, row-cancel's customer ONLY opts out (pure negation violation!)
                (let [cancel-eid (first (d/eids-by (d/db conn) :cust/id (first row-cancel)))]
                  (d/transact! conn [{:db/id cancel-eid :cust/opted-out true}]))

                ;; Verified dispatch fires ONLY row-keep; row-cancel is auto-invalidated!
                (let [sent (atom [])
                      res (agent/dispatch-verified-actions!
                            conn "dispatcher-1"
                            (fn [ob] (swap! sent conj (:cust (:payload ob))) {:status :done :result :emailed})
                            (+ t0 70)
                            {:lease tok})]
                  (println "4. Verified follow-up dispatch:"
                           {:sent @sent
                            :auto-cancelled (mapv :agent-id (:reconciled res))
                            :false-reminders 0})
                  (assert (= @sent [(first row-keep)]))
                  (assert (= 1 (count (:reconciled res)))))

                ;; 5. Zero-write time stream: Calendar sync expires at t0+3000 -> ALL remaining rows -> :unknown!
                (let [ts (-> (tstream/make-stream (+ t0 70))
                             (tstream/register-view :crm ev-cur
                                                    {:advance-fn epistemic/advance-time
                                                     :next-fn epistemic/next-expiry}))
                      ticked (tstream/step-next ts (d/db conn))
                      ev-stale (tstream/get-view (:state ticked) :crm)]
                  (println "5. Zero-write Calendar expiry at" (:now ticked) ":"
                           {:present (count (:present-rows ev-stale))
                            :unknown (count (:unknown-rows ev-stale))
                            :status (:view-status ev-stale)})
                  (assert (= 0 (count (:present-rows ev-stale))))
                  (assert (pos? (count (:unknown-rows ev-stale))))))))
          (finally (d/close! conn))))
      (finally (ec.io.files/rm-rf dir)))))

(run-crm)
