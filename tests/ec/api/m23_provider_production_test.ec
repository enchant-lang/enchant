(ns test.ec.api.m23-provider-production-test
  (:require [datom :as d]
            [datom.lease :as lease]
            [dev.test]
            [integrations.sync.production :as prod]
            [rig.mesh.process :as proc]))

(let [dir (str (ec.sys/tmp-dir) "/ec-m23-prod-" (ec.sys/unique-id))
      master-key (ec.io.crypto/rand-bytes 32)]
  (ec.io.files/mkdir-p dir)
  (try
    ;; 1. Encrypted OAuth Token Vault (zero plaintext on disk, auto-refresh, revocation)
    (let [v (prod/open-vault (str dir "/vault") master-key)]
      (prod/put-token! v "acme" "google" "cal-1"
                       {:access-token "ya29.secret-1"
                        :refresh-token "1//refresh-1"
                        :expires-at 20000
                        :scopes ["calendar.readonly"]})
      ;; Raw file on disk MUST NOT contain plaintext secret!
      (let [raw (ec.io.files/read (str dir "/vault/acme__google__cal-1.tok"))]
        (dev.test/assert-eq! "no plaintext access-token on disk"
                             (clojure.string/includes? raw "ya29.secret-1") false))
      ;; Wrong master key fails closed via GCM authentication
      (let [bad-v (prod/open-vault (str dir "/vault") (ec.io.crypto/rand-bytes 32))
            bad-err (try (prod/get-token bad-v "acme" "google" "cal-1") nil (catch e (ex-data e)))]
        (dev.test/assert-eq! "wrong master key fails GCM auth" (:kind bad-err) :vault-auth-failed))
      ;; Refresh triggers when within skew window (now=15000, skew=10000 -> exp 20000 <= 25000)
      (let [r-fresh (prod/refresh-if-needed! v "acme" "google" "cal-1" 5000
                                             (fn [_] (throw (ex-info "should not refresh" {})))
                                             {:skew-ms 10000})
            r-ref (prod/refresh-if-needed! v "acme" "google" "cal-1" 15000
                                           (fn [rt]
                                             (dev.test/assert-eq! "got refresh token" rt "1//refresh-1")
                                             {:access-token "ya29.secret-2"
                                              :refresh-token "1//refresh-2"
                                              :expires-at 80000})
                                           {:skew-ms 10000})]
        (dev.test/assert-eq! "not refreshed while fresh" (:refreshed? r-fresh) false)
        (dev.test/assert-eq! "refreshed near expiry" (:refreshed? r-ref) true)
        (dev.test/assert-eq! "new access token persisted"
                             (:access-token (prod/get-token v "acme" "google" "cal-1"))
                             "ya29.secret-2"))
      ;; Revocation permanently blocks token retrieval
      (prod/revoke-token! v "acme" "google" "cal-1")
      (let [rev-err (try (prod/get-token v "acme" "google" "cal-1") nil (catch e (ex-data e)))]
        (dev.test/assert-eq! "revoked token refused fail-closed" (:kind rev-err) :token-revoked)))

    ;; 2. Per-Tenant Provider Rate Limiter, 429 Retry-After, & Circuit Breaker
    (let [l0 (prod/make-limiter {:capacity 2 :refill-per-sec 1 :failure-threshold 2 :cooldown-ms 5000})
          t1 (prod/check-and-take l0 "acme" :google 1000)
          t2 (prod/check-and-take (:state t1) "acme" :google 1000)
          t3 (prod/check-and-take (:state t2) "acme" :google 1000)
          ;; Separate tenant :beta unaffected by :acme exhaustion!
          b1 (prod/check-and-take (:state t3) "beta" :google 1000)
          ;; 429 Retry-After blocks until backoff expires
          l429 (prod/record-429 (:state b1) "beta" :google 1000 3000)
          b2 (prod/check-and-take l429 "beta" :google 2500)
          ;; 2 consecutive failures open circuit breaker!
          lc (-> (:state b2)
                 (prod/record-failure "acme" :twilio 1000)
                 (prod/record-failure "acme" :twilio 1001))
          cb (prod/check-and-take lc "acme" :twilio 2000)]
      (dev.test/assert-eq! "burst 1 allowed" (:allowed? t1) true)
      (dev.test/assert-eq! "burst 2 allowed" (:allowed? t2) true)
      (dev.test/assert-eq! "3rd request rate-limited" (:reason t3) :rate-limited)
      (dev.test/assert-eq! "other tenant unaffected" (:allowed? b1) true)
      (dev.test/assert-eq! "429 Retry-After honored" (:reason b2) :retry-after)
      (dev.test/assert-eq! "circuit breaker opened" (:reason cb) :circuit-open))

    ;; 3. Authenticated Webhook Admission (HMAC + Replay Window + Durable Dedup)
    (let [conn (d/connect prod/webhook-schema)
          secret "whsec_live_12345"
          body "{\"event\":\"appt.booked\",\"id\":\"ev-99\"}"
          sig (prod/sign-webhook secret 50000 body)]
      (try
        (let [a1 (prod/admit-webhook! conn secret :calendar "ev-99" 50000 body sig 50010)
              a2 (prod/admit-webhook! conn secret :calendar "ev-99" 50000 body sig 50020)
              bad-sig (try (prod/admit-webhook! conn secret :calendar "ev-100" 50000 body "deadbeef" 50010)
                           nil (catch e (ex-data e)))
              old-ts (try (prod/admit-webhook! conn secret :calendar "ev-101" 1000 body (prod/sign-webhook secret 1000 body) 500000)
                          nil (catch e (ex-data e)))]
          (dev.test/assert-eq! "first webhook admitted" (:admitted? a1) true)
          (dev.test/assert-eq! "duplicate webhook deduped" (:duplicate? a2) true)
          (dev.test/assert-eq! "forged signature rejected" (:reason bad-sig) :invalid-signature)
          (dev.test/assert-eq! "replayed old timestamp rejected" (:reason old-ts) :timestamp-outside-window))
        (finally (d/close! conn))))

    ;; 4. Zero-Downtime Workflow Migration (v1 -> v2) + :uncertain Outbox Reconciler
    (let [conn (d/connect proc/full-schema)]
      (try
        (let [tok (lease/acquire! conn "wf" "worker-1" 10000 {:now 1000})]
          (proc/step! conn "journey-1" "cmd-1" {:customer "Ada"}
                      (fn [_ p ctx]
                        {:type :crm-journey
                         :version 1
                         :state {:customer (:customer p) :step :intro}
                         :status :waiting
                         :wait {:key "reply" :deadline-at (+ (:now ctx) 5000)}
                         :obligations [{:id "ob-confirm" :kind :stripe-charge :payload {:amt 50}}
                                       {:id "ob-retry"   :kind :twilio-sms    :payload {:msg "hi"}}
                                       {:id "ob-review"  :kind :gmail-send    :payload {:subj "yo"}}]})
                      {:lease tok :now 1000})

          ;; Upgrade parked v1 process to v2 without losing wait-key, deadline, or pending outbox!
          (let [bad-mig (try (proc/migrate-process! conn "journey-1" 99 100 identity {:lease tok :now 1010})
                             nil (catch e (ex-data e)))
                mig (proc/migrate-process! conn "journey-1" 1 2
                                           (fn [st] (assoc st :channel :sms-and-email :migrated? true))
                                           {:lease tok :now 1020})
                p2 (:process mig)]
            (dev.test/assert-eq! "wrong source version rejected" (:kind bad-mig) :version-mismatch)
            (dev.test/assert-eq! "migrated to version 2" (:version p2) 2)
            (dev.test/assert-eq! "waiting status & deadline preserved" [(:status p2) (:deadline-at p2)] [:waiting 6000])
            (dev.test/assert-eq! "state transformed cleanly" (:channel (:state p2)) :sms-and-email))

          ;; Simulate all 3 obligations timing out to :uncertain -> reconcile each outcome!
          (proc/dispatch-pending! conn "worker-1"
                                  (fn [_] (throw (ex-info "timeout" {:outcome :uncertain})))
                                  {:lease tok :now 1030})
          (let [rec (proc/reconcile-uncertain!
                      conn
                      (fn [ob]
                        (case (:id ob)
                          "ob-confirm" {:outcome :confirmed :provider-ref "ch_123"}
                          "ob-retry"   {:outcome :not-found}
                          {:outcome :still-uncertain :reason :gmail-no-message-id}))
                      {:lease tok :now 1040})]
            (dev.test/assert-eq! "confirmed settled :done" (:confirmed rec) ["ob-confirm"])
            (dev.test/assert-eq! "not-found requeued :pending" (:requeued rec) ["ob-retry"])
            (dev.test/assert-eq! "unresolvable sent to operator queue"
                                 (mapv :id (:operator-queue rec)) ["ob-review"])
            (dev.test/assert-eq! "ob-confirm status is :done"
                                 (:status (proc/read-obligation (d/db conn) "ob-confirm")) :done)
            (dev.test/assert-eq! "ob-retry status reset to :pending"
                                 (:status (proc/read-obligation (d/db conn) "ob-retry")) :pending)))
        (finally (d/close! conn))))
    (finally (ec.io.files/rm-rf dir))))

(println "PASS: m23_provider_production_test")
