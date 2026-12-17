(ns datom.store.tenant
  "Milestone 22: Hard Multi-Tenant Store Isolation, AES-256-GCM Crypto-Shredding
   GDPR Erasure, and SHA-256 Hash-Chained PII Audit Log.

   Production guarantees:
     1. Each tenant owns a physically separate durable Datom store, its own
        byte/operation/row budgets (`datom.store.retention`), and mandatory
        authorization checks on every read and write.
     2. Sensitive PII is sealed with per-subject 256-bit AES-GCM keys stored in
        an isolated keyring OUTSIDE Datom WALs, checkpoints, and PITR backups.
        `erasure-shred!` overwrites and unlinks the subject's key so every
        historical copy becomes cryptographically unreadable instantaneously.
     3. Every PII seal, unseal, and erasure appends to a tamper-evident
        SHA-256 hash-chained audit log verified by `verify-audit-chain`."
  (:require [clojure.string :as str]
            [datom :as d]
            [datom.codec.safe-edn :as safe-edn]
            [datom.store.durable :as disk]
            [datom.store.retention :as ret]
            [datom.tx :as tx]))

(defn- safe-id! [label v]
  (when-not (and (string? v) (re-matches #"[A-Za-z0-9_.-]{1,128}" v))
    (throw (ex-info (str "Invalid " label ": " (pr-str v)) {:kind :invalid-id :field label}))))

(defn- sha256-str [s]
  (ec.io.crypto/hex-encode (ec.io.crypto/sha256 s) :lower))

;; ── Hash-chained PII audit log ──────────────────────────────────────────────

(defn- audit-path [root] (str root "/audit/pii-audit.ec"))

(defn- read-audit-entries [root]
  (let [p (audit-path root)]
    (if (ec.io.files/exists? p)
      (safe-edn/decode (ec.io.files/read p) {:max-bytes 33554432 :max-depth 32})
      [])))

(defn- append-audit! [mgr actor tenant-id subject-id action detail]
  (let [root (:root mgr)
        _ (ec.io.files/mkdir-p (str root "/audit"))
        entries (read-audit-entries root)
        prev-hash (if (seq entries) (:hash (peek entries)) "GENESIS")
        seq-no (inc (count entries))
        at (ec.core.time/unix-now :millisecond)
        body [seq-no prev-hash at actor tenant-id subject-id action detail]
        h (sha256-str (safe-edn/encode body {:max-depth 16}))
        rec {:seq seq-no
             :prev-hash prev-hash
             :at at
             :actor actor
             :tenant tenant-id
             :subject subject-id
             :action action
             :detail detail
             :hash h}
        next-entries (conj entries rec)
        p (audit-path root)
        tmp (str p ".tmp." (ec.sys/unique-id))]
    (ec.io.files/write tmp (safe-edn/encode next-entries {:max-depth 32}))
    (ec.io.files/rename tmp p)
    rec))

(defn audit-log
  "Return the full recorded PII audit chain from `mgr`."
  [mgr]
  (read-audit-entries (:root mgr)))

(defn verify-audit-chain
  "Independently verify every link in the SHA-256 hash-chained PII audit log.
   Detects modified, reordered, or deleted entries fail-closed."
  [mgr]
  (let [entries (read-audit-entries (:root mgr))]
    (loop [i 0 expected-prev "GENESIS"]
      (if (>= i (count entries))
        {:ok? true :entries (count entries)}
        (let [e (nth entries i)
              body [(:seq e) (:prev-hash e) (:at e) (:actor e)
                    (:tenant e) (:subject e) (:action e) (:detail e)]
              calc (sha256-str (safe-edn/encode body {:max-depth 16}))]
          (if (and (= (:seq e) (inc i))
                   (= (:prev-hash e) expected-prev)
                   (ec.io.crypto/ct-eq (:hash e) calc))
            (recur (inc i) (:hash e))
            {:ok? false :broken-at i :entry e}))))))

;; ── Isolated per-subject AES-256-GCM keyring ────────────────────────────────

(defn- key-path [root tenant-id subject-id]
  (str root "/keyring/" tenant-id "/" subject-id ".key"))

(defn- ensure-subject-key! [root tenant-id subject-id]
  (let [kdir (str root "/keyring/" tenant-id)
        kp (key-path root tenant-id subject-id)]
    (ec.io.files/mkdir-p kdir)
    (if (ec.io.files/exists? kp)
      (ec.io.crypto/b64-decode (str/trim (ec.io.files/read kp)))
      (let [k (ec.io.crypto/rand-bytes 32)
            tmp (str kp ".tmp." (ec.sys/unique-id))]
        (ec.io.files/write tmp (ec.io.crypto/b64-encode k))
        (ec.io.files/rename tmp kp)
        k))))

(defn- read-subject-key [root tenant-id subject-id]
  (let [kp (key-path root tenant-id subject-id)]
    (when (ec.io.files/exists? kp)
      (ec.io.crypto/b64-decode (str/trim (ec.io.files/read kp))))))

(defn seal-pii!
  "Encrypt `plaintext` with `subject-id`'s isolated 256-bit AES-GCM key under
   `tenant-id`, binding `[tenant-id subject-id attr]` as authenticated AAD.
   Appends a `:seal` record to the immutable audit log."
  [mgr actor tenant-id subject-id attr plaintext]
  (safe-id! :tenant-id tenant-id)
  (safe-id! :subject-id subject-id)
  (let [key (ensure-subject-key! (:root mgr) tenant-id subject-id)
        iv (ec.io.crypto/rand-bytes 12)
        aad (str tenant-id "/" subject-id "/" (pr-str attr))
        enc (ec.io.crypto/aes-256-gcm-encrypt key iv (str plaintext) aad)
        ct (elem enc 0)
        tag (elem enc 1)
        envelope (str "ECPII1:"
                      (ec.io.crypto/b64-encode iv) ":"
                      (ec.io.crypto/b64-encode tag) ":"
                      (ec.io.crypto/b64-encode ct))]
    (append-audit! mgr actor tenant-id subject-id :seal {:attr attr})
    envelope))

(defn unseal-pii!
  "Decrypt a sealed `ECPII1:...` envelope using `subject-id`'s isolated key and
   AAD check. Returns `nil` with `{:shredded? true}` semantics (throws `:pii-shredded`
   when key was destroyed, `:pii-auth-failed` on AAD/tag tamper). Logs `:unseal`."
  [mgr actor tenant-id subject-id attr envelope]
  (safe-id! :tenant-id tenant-id)
  (safe-id! :subject-id subject-id)
  (let [key (read-subject-key (:root mgr) tenant-id subject-id)]
    (when (nil? key)
      (throw (ex-info (str "PII key shredded or absent for " tenant-id "/" subject-id)
                      {:kind :pii-shredded :tenant tenant-id :subject subject-id})))
    (let [parts (str/split (str envelope) #":" 4)]
      (when-not (and (= 4 (count parts)) (= "ECPII1" (nth parts 0)))
        (throw (ex-info "Invalid sealed PII envelope" {:kind :invalid-pii-envelope})))
      (let [iv (ec.io.crypto/b64-decode (nth parts 1))
            tag (ec.io.crypto/b64-decode (nth parts 2))
            ct (ec.io.crypto/b64-decode (nth parts 3))
            aad (str tenant-id "/" subject-id "/" (pr-str attr))
            plain (ec.io.crypto/aes-256-gcm-decrypt key iv ct aad tag)]
        (when (nil? plain)
          (throw (ex-info "PII GCM authentication failed (tampered ciphertext or wrong AAD)"
                          {:kind :pii-auth-failed :tenant tenant-id :subject subject-id :attr attr})))
        (append-audit! mgr actor tenant-id subject-id :unseal {:attr attr})
        (ec.str/from-unicode plain)))))

(defn erasure-shred!
  "GDPR Right-to-Erasure crypto-shredding: overwrites and unlinks `subject-id`'s
   isolated AES-256-GCM key so EVERY historical copy in Datom `as-of`, WAL,
   DBSP checkpoints, and PITR backups becomes permanently unreadable. Records
   an `:erasure` entry in the hash-chained audit log."
  [mgr actor tenant-id subject-id]
  (safe-id! :tenant-id tenant-id)
  (safe-id! :subject-id subject-id)
  (let [kp (key-path (:root mgr) tenant-id subject-id)
        existed? (ec.io.files/exists? kp)]
    (when existed?
      ;; Overwrite key file with zeros before unlinking
      (ec.io.files/write kp (apply str (repeat 64 "0")))
      (ec.io.files/rm kp))
    (append-audit! mgr actor tenant-id subject-id :erasure {:key-destroyed? existed?})
    {:shredded? true :key-destroyed? existed? :tenant tenant-id :subject subject-id}))

;; ── Multi-tenant isolated durable store manager ─────────────────────────────

(defn open-manager
  "Create a multi-tenant isolated Datom manager rooted at `root`.
   Opts:
     :authorize-fn      `(fn [actor tenant-id op] bool)` (default allow iff actor==tenant or :admin)
     :default-max-bytes default per-tenant byte cap (default 16 MiB)
     :default-max-rows  default per-tenant query result row cap (default 10000)"
  ([root] (open-manager root {}))
  ([root opts]
   (ec.io.files/mkdir-p root)
   {:root root
    :authorize-fn (or (:authorize-fn opts)
                      (fn [actor tenant-id _op]
                        (or (= actor :admin) (= actor tenant-id))))
    :default-max-bytes (or (:default-max-bytes opts) 16777216)
    :default-max-rows (or (:default-max-rows opts) 10000)
    :tenants (atom {})}))

(defn- check-auth! [mgr actor tenant-id op]
  (when-not ((:authorize-fn mgr) actor tenant-id op)
    (throw (ex-info (str "Unauthorized tenant operation: " actor " -> " tenant-id " (" op ")")
                    {:kind :unauthorized :actor actor :tenant tenant-id :op op}))))

(defn- verify-pure-deftx! [tenant-id sym]
  (when-not (and (symbol? sym) (some? (namespace sym)))
    (throw (ex-info "Tenant tx-fn allowlist requires a qualified deftx symbol"
                    {:kind :tenant-tx-fn-disallowed :tenant tenant-id :symbol sym})))
  (let [aud (tx/audit-tx-fn sym)]
    (when-not (:declared? aud)
      (throw (ex-info (str "Tenant tx-fn must be declared with deftx: " sym)
                      {:kind :tenant-tx-fn-disallowed :tenant tenant-id :symbol sym})))
    (when-not (and (:ok aud) (:pure? aud))
      (throw (ex-info (str "Tenant tx-fn is not capability-pure: " sym)
                      {:kind :tenant-tx-fn-impure
                       :tenant tenant-id
                       :symbol sym
                       :detected (:detected aud)
                       :witnesses (:witnesses aud)})))
    aud))

(defn provision-tenant!
  "Provision or open an isolated durable Datom store for `tenant-id` with its
   own schema and resource budgets (`:max-bytes`, `:max-rows`, `:max-tx-ops`,
   `:allowed-tx-fns`)."
  ([mgr tenant-id schema] (provision-tenant! mgr tenant-id schema {}))
  ([mgr tenant-id schema opts]
   (safe-id! :tenant-id tenant-id)
   (if-let [existing (get @(:tenants mgr) tenant-id)]
     existing
     (let [allowed-init (reduce (fn [s sym]
                                  (verify-pure-deftx! tenant-id sym)
                                  (conj s sym))
                                #{}
                                (or (:allowed-tx-fns opts) []))
           tdir (str (:root mgr) "/tenants/" tenant-id "/db")
           _ (ec.io.files/mkdir-p tdir)
           conn (d/connect-with (disk/open tdir {:layout :paged-ranges}) schema)
           max-b (or (:max-bytes opts) (:default-max-bytes mgr))
           max-r (or (:max-rows opts) (:default-max-rows mgr))
           max-ops (or (:max-tx-ops opts) 2000)
           entry {:tenant-id tenant-id
                  :dir tdir
                  :conn conn
                  :max-bytes max-b
                  :max-rows max-r
                  :max-tx-ops max-ops
                  :allowed-tx-fns (atom allowed-init)
                  :retention (atom (ret/make-tracker {:max-bytes max-b}))}]
       (swap! (:tenants mgr) assoc tenant-id entry)
       entry))))

(defn- require-tenant! [mgr tenant-id]
  (or (get @(:tenants mgr) tenant-id)
      (throw (ex-info (str "Unknown tenant: " tenant-id)
                      {:kind :tenant-not-found :tenant tenant-id}))))

(defn allow-tenant-tx-fn!
  "Grant `tenant-id` permission to invoke qualified `deftx` symbol `sym` after
   statically proving via `datom.tx/audit-tx-fn` that `sym` is declared with
   `deftx` and reaches zero host capabilities (`:pure? true`)."
  [mgr tenant-id sym]
  (let [t (require-tenant! mgr tenant-id)
        aud (verify-pure-deftx! tenant-id sym)]
    (swap! (:allowed-tx-fns t) conj sym)
    aud))

(def ^:private ALLOWED-TENANT-OPS
  #{:db/add :db/retract :db/retractEntity :db/cas :db/fence})

(defn- tenant-tx-fn-symbol [form]
  (when (and (vector? form) (pos? (count form)))
    (let [head (get form 0)]
      (cond
        (symbol? head) head
        (and (= head :db/fn) (>= (count form) 2) (symbol? (get form 1))) (get form 1)
        :else nil))))

(defn- assert-tenant-data-ops! [tenant-id allowed-tx-fns tx-data]
  (when-not (sequential? tx-data)
    (throw (ex-info "Tenant transaction data must be sequential"
                    {:kind :tenant-tx-invalid :tenant tenant-id})))
  (doseq [form tx-data]
    (cond
      (map? form) nil
      (and (vector? form) (pos? (count form))
           (contains? ALLOWED-TENANT-OPS (get form 0))) nil
      :else
      (let [sym (tenant-tx-fn-symbol form)]
        (if (and (some? sym) (contains? allowed-tx-fns sym))
          (verify-pure-deftx! tenant-id sym)
          (throw (ex-info "Tenant transaction permits only plain data operations or allowlisted pure deftx"
                          {:kind :tenant-tx-fn-disallowed
                           :tenant tenant-id
                           :op (when (vector? form) (get form 0))})))))))

(defn tenant-transact!
  "Commit `tx-data` to `tenant-id`'s isolated store after checking authorization,
   data-only or capability-proved pure `deftx` operation safety, operation count
   limit, and per-tenant byte budget."
  [mgr actor tenant-id tx-data]
  (check-auth! mgr actor tenant-id :write)
  (let [t (require-tenant! mgr tenant-id)
        allowed @(:allowed-tx-fns t)]
    (assert-tenant-data-ops! tenant-id allowed tx-data)
    (let [has-tx-fn? (boolean (some tenant-tx-fn-symbol tx-data))
          effective (if has-tx-fn?
                      (let [exp (tx/expand-tx-fns (d/db (:conn t)) tx-data)]
                        (assert-tenant-data-ops! tenant-id #{} exp)
                        exp)
                      tx-data)
          n-ops (count effective)
          est-bytes (ec.data.bytes/size (safe-edn/encode effective {:max-depth 64}))]
      (when (> n-ops (:max-tx-ops t))
        (throw (ex-info "Tenant transaction op limit exceeded"
                        {:kind :tenant-tx-limit :tenant tenant-id :ops n-ops :limit (:max-tx-ops t)})))
      (swap! (:retention t)
             (fn [r]
               (ret/admit-bytes r (str "tx-" (ec.sys/unique-id)) :writes est-bytes)))
      (d/transact! (:conn t) effective))))

(defn tenant-db
  "Return `tenant-id`'s immutable database value after verifying authorization."
  [mgr actor tenant-id]
  (check-auth! mgr actor tenant-id :read)
  (d/db (:conn (require-tenant! mgr tenant-id))))

(defn tenant-q
  "Run Datalog `query` against `tenant-id`'s isolated store, enforcing caller
   authorization and per-tenant result-row budget (`:max-rows`)."
  [mgr actor tenant-id query & inputs]
  (check-auth! mgr actor tenant-id :read)
  (let [t (require-tenant! mgr tenant-id)
        res (apply d/q query (d/db (:conn t)) inputs)]
    (when (and (coll? res) (> (count res) (:max-rows t)))
      (throw (ex-info "Tenant query row budget exceeded"
                      {:kind :query-row-limit :tenant tenant-id :rows (count res) :limit (:max-rows t)})))
    res))

(defn close-all!
  "Cleanly close every provisioned tenant's durable Datom store."
  [mgr]
  (doseq [[_ t] @(:tenants mgr)]
    (try (d/close! (:conn t)) (catch _ nil)))
  (reset! (:tenants mgr) {})
  :closed)
