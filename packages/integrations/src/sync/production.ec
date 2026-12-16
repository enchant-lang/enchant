(ns integrations.sync.production
  "Milestone 23: Production External-Provider Infrastructure.

   Closes Production Gap 3 (real OAuth vault, rate limits, webhooks, and
   `:uncertain` reconciliation):
     1. AES-256-GCM Encrypted OAuth Token Vault (`open-vault`, `put-token!`,
        `get-token`, `revoke-token!`, `refresh-if-needed!`) — zero plaintext
        secrets on disk or in Datom, expiry-skew refresh, fail-closed revocation.
     2. Per-Tenant Provider Rate Limiter & Circuit Breaker (`make-limiter`,
        `check-and-take`, `record-429`, `record-failure`, `record-success`)
        honoring `Retry-After` and preventing retry storms.
     3. Authenticated Webhook Admission & Deduplication (`webhook-schema`,
        `sign-webhook`, `verify-webhook`, `admit-webhook!`) with constant-time
        HMAC-SHA256, replay-window timestamp check, and durable Datom receipts.
     4. `:uncertain` External Effect Reconciler (`reconcile-uncertain`) that
        resolves ambiguous timeouts via provider lookup into `:confirmed -> :done`,
        `:not-found -> :pending` (safe retry), or explicit operator review."
  (:require [clojure.string :as str]
            [datom :as d]
            [datom.codec.safe-edn :as safe-edn]))

;; ── 1. AES-256-GCM Encrypted OAuth Token Vault ──────────────────────────────

(defn- vault-file [dir tenant provider account]
  (str dir "/" tenant "__" provider "__" account ".tok"))

(defn open-vault
  "Open an AES-256-GCM encrypted OAuth token vault in `dir` protected by
   32-byte `master-key` (never written into Datom or vault files)."
  [dir master-key]
  (when (not= 32 (ec.data.bytes/size master-key))
    (throw (ex-info "Vault master-key must be exactly 32 bytes"
                    {:kind :invalid-master-key :size (ec.data.bytes/size master-key)})))
  (ec.io.files/mkdir-p dir)
  {:dir dir :master-key master-key})

(defn put-token!
  "Encrypt and atomically persist OAuth token map `{:access-token :refresh-token
   :expires-at :scopes}` for `[tenant provider account]`."
  [vault tenant provider account token-map]
  (let [iv (ec.io.crypto/rand-bytes 12)
        aad (str "vault/v1/" tenant "/" provider "/" account)
        plain (safe-edn/encode (assoc token-map :revoked? false) {:max-depth 16})
        enc (ec.io.crypto/aes-256-gcm-encrypt (:master-key vault) iv plain aad)
        env (safe-edn/encode {:magic "ECTOK/1"
                              :iv (ec.io.crypto/b64-encode iv)
                              :tag (ec.io.crypto/b64-encode (elem enc 1))
                              :ct (ec.io.crypto/b64-encode (elem enc 0))}
                             {:max-depth 8})
        path (vault-file (:dir vault) tenant provider account)
        tmp (str path ".tmp." (ec.sys/unique-id))]
    (ec.io.files/write tmp env)
    (ec.io.files/rename tmp path)
    {:stored? true :tenant tenant :provider provider :account account
     :expires-at (:expires-at token-map)}))

(defn get-token
  "Decrypt and return OAuth token map for `[tenant provider account]`, or `nil`
   if absent. Fails closed on GCM authentication failure or revocation."
  [vault tenant provider account]
  (let [path (vault-file (:dir vault) tenant provider account)]
    (when (ec.io.files/exists? path)
      (let [env (safe-edn/decode (ec.io.files/read path) {:max-bytes 131072 :max-depth 8})
            _ (when-not (and (map? env) (= "ECTOK/1" (:magic env)))
                (throw (ex-info "Corrupt vault token file" {:kind :vault-corrupted})))
            iv (ec.io.crypto/b64-decode (:iv env))
            tag (ec.io.crypto/b64-decode (:tag env))
            ct (ec.io.crypto/b64-decode (:ct env))
            aad (str "vault/v1/" tenant "/" provider "/" account)
            plain (ec.io.crypto/aes-256-gcm-decrypt (:master-key vault) iv ct aad tag)]
        (when (nil? plain)
          (throw (ex-info "Vault token GCM authentication failed" {:kind :vault-auth-failed})))
        (let [tok (safe-edn/decode (ec.str/from-unicode plain) {:max-bytes 131072 :max-depth 16})]
          (when (:revoked? tok)
            (throw (ex-info "OAuth token has been revoked"
                            {:kind :token-revoked :tenant tenant :provider provider :account account})))
          tok)))))

(defn revoke-token!
  "Mark token revoked AND overwrite its secrets with empty strings atomically."
  [vault tenant provider account]
  (let [iv (ec.io.crypto/rand-bytes 12)
        aad (str "vault/v1/" tenant "/" provider "/" account)
        plain (safe-edn/encode {:revoked? true :revoked-at (ec.core.time/unix-now :millisecond)} {:max-depth 8})
        enc (ec.io.crypto/aes-256-gcm-encrypt (:master-key vault) iv plain aad)
        env (safe-edn/encode {:magic "ECTOK/1"
                              :iv (ec.io.crypto/b64-encode iv)
                              :tag (ec.io.crypto/b64-encode (elem enc 1))
                              :ct (ec.io.crypto/b64-encode (elem enc 0))}
                             {:max-depth 8})
        path (vault-file (:dir vault) tenant provider account)
        tmp (str path ".tmp." (ec.sys/unique-id))]
    (ec.io.files/write tmp env)
    (ec.io.files/rename tmp path)
    {:revoked? true :tenant tenant :provider provider :account account}))

(defn refresh-if-needed!
  "Return a fresh OAuth token at logical time `now`. If `(:expires-at tok) <= (+ now skew-ms)`,
   invokes `refresh-fn` `(fn [refresh-token] new-token-map)`, re-encrypts into the
   vault, and returns `{:refreshed? true :token ...}`."
  ([vault tenant provider account now refresh-fn]
   (refresh-if-needed! vault tenant provider account now refresh-fn {:skew-ms 60000}))
  ([vault tenant provider account now refresh-fn opts]
   (let [tok (get-token vault tenant provider account)]
     (when (nil? tok)
       (throw (ex-info "No OAuth token in vault"
                       {:kind :token-missing :tenant tenant :provider provider :account account})))
     (let [skew (or (:skew-ms opts) 60000)
           exp (:expires-at tok)]
       (if (and (int? exp) (<= exp (+ now skew)))
         (let [fresh (refresh-fn (:refresh-token tok))]
           (put-token! vault tenant provider account fresh)
           {:refreshed? true :token (assoc fresh :revoked? false)})
         {:refreshed? false :token tok})))))

;; ── 2. Per-Tenant Provider Rate Limiter & Circuit Breaker ───────────────────

(defn make-limiter
  "Create a pure per-[tenant provider] token-bucket rate limiter & circuit breaker.
   Opts:
     :capacity            bucket burst capacity (default 10)
     :refill-per-sec      tokens refilled per second (default 5)
     :failure-threshold   consecutive failures before circuit opens (default 3)
     :cooldown-ms         circuit open cooldown duration (default 30000)"
  ([] (make-limiter {}))
  ([opts]
   {:capacity (or (:capacity opts) 10)
    :refill-per-sec (or (:refill-per-sec opts) 5)
    :failure-threshold (or (:failure-threshold opts) 3)
    :cooldown-ms (or (:cooldown-ms opts) 30000)
    :buckets {}}))

(defn check-and-take
  "Attempt to consume 1 request token for `[tenant provider]` at `now`.
   Returns `{:allowed? true :state next-st :remaining n}` or
   `{:allowed? false :reason :rate-limited|:retry-after|:circuit-open :retry-at ms :state st}`."
  [lim tenant provider now]
  (let [k [tenant provider]
        cap (:capacity lim)
        b (or (get-in lim [:buckets k])
              {:tokens cap :last-refill now :retry-after 0 :failures 0 :open-until 0})
        elapsed-ms (max 0 (- now (:last-refill b)))
        refilled (min cap (+ (:tokens b) (quot (* elapsed-ms (:refill-per-sec lim)) 1000)))
        b1 (assoc b :tokens refilled :last-refill now)]
    (cond
      (> (:open-until b1) now)
      {:allowed? false :reason :circuit-open :retry-at (:open-until b1)
       :state (assoc-in lim [:buckets k] b1)}

      (> (:retry-after b1) now)
      {:allowed? false :reason :retry-after :retry-at (:retry-after b1)
       :state (assoc-in lim [:buckets k] b1)}

      (<= (:tokens b1) 0)
      {:allowed? false :reason :rate-limited :retry-at (+ now (quot 1000 (max 1 (:refill-per-sec lim))))
       :state (assoc-in lim [:buckets k] b1)}

      :else
      (let [b2 (update b1 :tokens dec)]
        {:allowed? true :remaining (:tokens b2)
         :state (assoc-in lim [:buckets k] b2)}))))

(defn record-429
  "Honor an upstream HTTP 429 `retry-after-ms` backoff for `[tenant provider]`."
  [lim tenant provider now retry-after-ms]
  (let [k [tenant provider]
        until (+ now (max 0 retry-after-ms))]
    (update-in lim [:buckets k]
               (fn [b]
                 (assoc (or b {:tokens 0 :last-refill now :failures 0 :open-until 0})
                        :retry-after until :tokens 0)))))

(defn record-failure
  "Record an upstream failure; opens circuit breaker when `:failures >= threshold`."
  [lim tenant provider now]
  (let [k [tenant provider]
        thresh (:failure-threshold lim)
        cd (:cooldown-ms lim)]
    (update-in lim [:buckets k]
               (fn [b]
                 (let [b0 (or b {:tokens (:capacity lim) :last-refill now :retry-after 0 :failures 0 :open-until 0})
                       f2 (inc (:failures b0))]
                   (cond-> (assoc b0 :failures f2)
                     (>= f2 thresh) (assoc :open-until (+ now cd))))))))

(defn record-success
  "Reset failure streak and close circuit breaker on a healthy upstream response."
  [lim tenant provider]
  (let [k [tenant provider]]
    (update-in lim [:buckets k]
               (fn [b]
                 (when b (assoc b :failures 0 :open-until 0))))))

;; ── 3. Authenticated Webhook Admission & Durable Deduplication ──────────────

(def webhook-schema
  "Datom schema for durable webhook deduplication receipts."
  [{:db/ident :webhook/id          :db/valueType :db.type/string :db/unique :db.unique/identity}
   {:db/ident :webhook/provider    :db/valueType :db.type/keyword :db/index true}
   {:db/ident :webhook/received-at :db/valueType :db.type/long}
   {:db/ident :webhook/digest      :db/valueType :db.type/string}])

(defn sign-webhook
  "Compute canonical HMAC-SHA256 webhook signature over `timestamp-ms` + `raw-body`."
  [secret timestamp-ms raw-body]
  (ec.io.crypto/hex-encode
    (ec.io.crypto/hmac-sha256 secret (str timestamp-ms "." raw-body))
    :lower))

(defn verify-webhook
  "Verify HMAC-SHA256 webhook signature in constant time AND enforce replay
   timestamp window (`|now - timestamp-ms| <= max-skew-ms`)."
  ([secret timestamp-ms raw-body signature now]
   (verify-webhook secret timestamp-ms raw-body signature now {:max-skew-ms 300000}))
  ([secret timestamp-ms raw-body signature now opts]
   (let [max-skew (or (:max-skew-ms opts) 300000)
         skew (if (>= now timestamp-ms) (- now timestamp-ms) (- timestamp-ms now))
         expected (sign-webhook secret timestamp-ms raw-body)]
     (cond
       (> skew max-skew)
       {:valid? false :reason :timestamp-outside-window :skew-ms skew}

       (not (and (string? signature) (ec.io.crypto/ct-eq signature expected)))
       {:valid? false :reason :invalid-signature}

       :else
       {:valid? true :digest (ec.io.crypto/hex-encode (ec.io.crypto/sha256 raw-body) :lower)}))))

(defn admit-webhook!
  "Verify signature + timestamp window and durably admit webhook `event-id` into
   Datom `conn` at most once. Duplicate deliveries return `{:admitted? false
   :duplicate? true}` without re-triggering downstream work."
  ([conn secret provider event-id timestamp-ms raw-body signature now]
   (admit-webhook! conn secret provider event-id timestamp-ms raw-body signature now {}))
  ([conn secret provider event-id timestamp-ms raw-body signature now opts]
   (let [ver (verify-webhook secret timestamp-ms raw-body signature now opts)]
     (when-not (:valid? ver)
       (throw (ex-info (str "Webhook rejected: " (:reason ver))
                       {:kind :webhook-rejected :reason (:reason ver) :event-id event-id})))
     (let [wid (str (name provider) "/" event-id)
           db0 (d/db conn)]
       (if (first (d/eids-by db0 :webhook/id wid))
         {:admitted? false :duplicate? true :webhook-id wid}
         (do
           (d/transact! conn [{:db/id -1
                               :webhook/id wid
                               :webhook/provider provider
                               :webhook/received-at now
                               :webhook/digest (:digest ver)}])
           {:admitted? true :duplicate? false :webhook-id wid :digest (:digest ver)}))))))

;; ── 4. `:uncertain` External Effect Reconciler ──────────────────────────────

(defn reconcile-uncertain
  "Pure reconciliation decision for an `:uncertain` outbox obligation `ob` given
   a provider lookup result:
     {:outcome :confirmed :provider-ref ...}       => {:next-status :done :result ...}
     {:outcome :not-found}                         => {:next-status :pending :result {:safe-retry true}}
     {:outcome :still-uncertain :reason ...}       => {:next-status :uncertain :needs-operator-review? true ...}"
  [ob lookup-res]
  (case (:outcome lookup-res)
    :confirmed
    {:id (:id ob)
     :next-status :done
     :needs-operator-review? false
     :result {:reconciled :confirmed :provider-ref (:provider-ref lookup-res)}}

    :not-found
    {:id (:id ob)
     :next-status :pending
     :needs-operator-review? false
     :result {:reconciled :not-found :safe-retry true}}

    {:id (:id ob)
     :next-status :uncertain
     :needs-operator-review? true
     :result {:reconciled :still-uncertain :reason (or (:reason lookup-res) :unresolvable)}}))
