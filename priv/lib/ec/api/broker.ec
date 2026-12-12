;; ec/api/broker.ec — every API this account can reach, behind one socket.
;;
;; ── The one idea ─────────────────────────────────────────────────────
;;
;; A program asks for `GET /user` on `github`. It never holds the token.
;; The broker learns WHO is asking from the kernel (SO_PEERCRED through
;; `auth.unix/peer!`, then /proc for the executable, script and systemd
;; unit), decides WHETHER from a signed per-program grant (a Biscuit token
;; minted with `auth/issue`, checked with `auth/authorize`), finds the
;; credential where it lives (`credential.store`, sealed AES-256-GCM), and
;; makes the request itself (`connector.transport/request!`). OAuth grants
;; renew and write back through `connector/access!`.
;;
;; ── Where things live ────────────────────────────────────────────────
;;
;;   <home>/master.key       32 random bytes, 0600; derives the two keys below
;;   <home>/credentials/     sealed grants per service/account (credential.store)
;;   <home>/grants/<id>.edn  per-program rights, each carrying its Biscuit token
;;   <home>/services.edn     optional user services laid over ec.api.catalog
;;   <home>/audit.log        one EDN line per decision; never a query or body
;;
;; <home> is $ENCHANT_API_HOME, else $XDG_STATE_HOME/enchant/api, else
;; ~/.local/state/enchant/api. The socket is $ENCHANT_API_SOCK, else
;; $XDG_RUNTIME_DIR/enchant/api.sock (0600 inside a 0700 directory).
;;
;; ── What the grant boundary is, honestly ─────────────────────────────
;;
;; In per-user mode the broker runs as you. A program you run as the same
;; Unix user cannot read a token out of the broker, its environment or its
;; logs, and cannot call a service it was not granted; but it could read
;; <home> itself, so the boundary contains mistakes and over-reach, not a
;; hostile process of your own uid. Running the broker as its own system
;; user (same code, ENCHANT_API_HOME/ENCHANT_API_SOCK pointed at its own
;; directories, ENCHANT_API_ALLOW_UIDS listing who may connect) makes the
;; store unreadable to callers and the grants a real boundary.
(ns ec.api.broker
  (:require [clojure.string :as str]
            [clojure.edn :as edn]
            [auth]
            [auth.unix :as unix]
            [credential :as cred]
            [credential.store :as store]
            [connector :as conn]
            [connector.transport :as transport]
            [bl.json :as json]
            [ec.api.catalog :as catalog]
            [ec.api.wire :as wire]))

;; ── places ───────────────────────────────────────────────────────────

(defn home [] (wire/home))
(defn sock-path [] (wire/sock-path))

(defn- parent [p] (subs p 0 (or (str/last-index-of p "/") 0)))

(defn- private-dir! [p]
  (ec.fs/mkdir-p p)
  (ec.fs/chmod p 448)                   ; 0700
  p)

(defn- now-ms [] (erlang/system_time :millisecond))

(defn- read-edn [path default]
  (if (ec.fs/exists? path)
    (try (edn/read-string (ec.fs/read path)) (catch e default))
    default))

(defn- write-private! [path text]
  (private-dir! (parent path))
  (let [tmp (str path ".tmp")]
    (ec.fs/write tmp text)
    (ec.fs/chmod tmp 384)               ; 0600
    (ec.fs/rename tmp path)))

;; ── keys ─────────────────────────────────────────────────────────────

(defn- master-key! []
  (let [p (str (private-dir! (home)) "/master.key")]
    (when-not (ec.fs/exists? p)
      (write-private! p (ec.crypto/b64-encode (crypto/strong_rand_bytes 32))))
    (let [k (ec.crypto/b64-decode (str/trim (ec.fs/read p)))]
      (when-not (= 32 (erlang/byte_size k))
        (throw (ex-info (str "ec.api: " p " is not a 32-byte key") {:error :ec.api/bad-master-key})))
      k)))

(defn keys!
  "The two working keys, derived from the one master so a single file is
   what you back up: the AES-256-GCM key that seals credentials, and the
   Ed25519 seed that signs grants."
  []
  (let [m (master-key!)
        seed (ec.crypto/hmac-sha256 m "ec.api/grant-root/v1")]
    {:store (ec.crypto/hmac-sha256 m "ec.api/credential-store/v1")
     :seed seed
     :public (auth/public seed)}))

(defn credential-store [ks]
  (store/store-sealed (str (home) "/credentials") (:store ks)))

(defn services []
  (catalog/merged (read-edn (str (home) "/services.edn") {})))

(def CLIENT-ACCOUNT "__client__")

;; ── who is asking: kernel evidence, then /proc ───────────────────────

(defn- proc-link [pid what]
  (let [r (ec.fs/read-link (str "/proc/" pid "/" what))]
    (when (and (vector? r) (= :ok (first r))) (second r))))

(defn- argv-of [pid]
  (let [raw (try (str (ec.fs/read (str "/proc/" pid "/cmdline"))) (catch e ""))]
    (vec (remove empty? (str/split raw "\u0000")))))

(defn- basename [p] (let [i (str/last-index-of p "/")] (if i (subs p (inc i)) p)))

(defn interpreter-exe?
  "Whether `exe` runs other programs (so granting it grants all of them)."
  [exe]
  (let [b (basename (or exe ""))]
    (or (contains? #{"enchant-native" "ec" "bl" "beam.smp" "node" "bash" "sh" "ruby" "perl" "deno" "bun"} b)
        (str/starts-with? b "python"))))

(defn- absolute [cwd p]
  (ec.fs/expand-path (if (str/starts-with? p "/") p (str cwd "/" p))))

(defn- script-of
  "For an interpreter, the program is the first argument that names an
   existing file — `enchant-native run app.ec`, `python3 tool.py`."
  [exe argv cwd]
  (when (and (interpreter-exe? exe) cwd)
    (some (fn [a]
            (when-not (str/starts-with? a "-")
              (let [p (absolute cwd a)]
                (when (ec.fs/file? p) p))))
          (rest argv))))

(defn- unit-of
  "The systemd service a process runs in (`work serve` services, user
   units), from its cgroup path. Nil for the user manager itself."
  [pid]
  (let [raw (try (str (ec.fs/read (str "/proc/" pid "/cgroup"))) (catch e ""))
        path (some (fn [l] (when (str/starts-with? l "0::") (subs l 3))) (str/split-lines raw))
        seg (when path (basename (str/trim path)))]
    (when (and seg (str/ends-with? seg ".service") (not (str/starts-with? seg "user@")))
      seg)))

(defn identify
  "Everything the broker may say about process `pid`, most specific id first.
   Ids: script:<abs path> (interpreted programs), exe:<abs path>, unit:<name>."
  [pid]
  (let [exe (proc-link pid "exe")
        cwd (proc-link pid "cwd")
        argv (argv-of pid)
        script (script-of exe argv cwd)
        unit (unit-of pid)
        ids (vec (concat (when script [(str "script:" script)])
                         (when exe [(str "exe:" exe)])
                         (when unit [(str "unit:" unit)])))]
    {:pid pid :exe exe :script script :unit unit :ids ids
     :program (first ids) :interpreter (interpreter-exe? exe)}))

;; ── grants: one signed Biscuit per program × service ─────────────────

(defn- grants-dir [] (str (home) "/grants"))

(defn grants []
  (let [d (grants-dir)]
    (if (ec.fs/dir? d)
      (->> (ec.fs/ls d)
           (filter #(str/ends-with? % ".edn"))
           (keep #(read-edn (str d "/" %) nil))
           (filter map?)
           (sort-by :at)
           vec)
      [])))

(defn- grant-id [program service]
  (subs (ec.crypto/hex-encode (ec.crypto/sha256 (str program "\n" service)) :lower) 0 12))

(defn grant!
  "Let `program` (an id from `identify`) call `service` with `ops`
   (lower-case HTTP methods, or [\"*\"] for any). Replaces an earlier grant
   for the same pair. → the stored grant record."
  [ks program service ops]
  (let [ops (vec (distinct (map str/lower-case ops)))
        facts (vec (concat [["program" program]]
                           (if (some #{"*"} ops)
                             [["any_right" service]]
                             (map (fn [op] ["right" service op]) ops))))
        token (auth/encode-base64 (auth/issue (:seed ks) facts))
        g {:id (grant-id program service) :program program :service service
           :ops ops :at (now-ms) :token token}]
    (write-private! (str (grants-dir) "/" (:id g) ".edn") (pr-str g))
    g))

(defn revoke! [id]
  (let [p (str (grants-dir) "/" id ".edn")]
    (when (and (re-matches #"[0-9a-f]{12}" (str id)) (ec.fs/exists? p))
      (ec.fs/rm p)
      true)))

(defn- q [body] {:head {:name "q" :terms []} :body body :exprs [] :symbols []})
(defn- p [n & vars] {:name n :terms (mapv (fn [v] {:var v}) vars)})

(def ^:private RIGHT-CHECK
  ;; check if caller($p), program($p), service($s), operation($o), right($s, $o)
  ;;       or caller($p), program($p), service($s), any_right($s)
  {:kind 0
   :queries [(q [(p "caller" 1) (p "program" 1) (p "service" 2) (p "operation" 3) (p "right" 2 3)])
             (q [(p "caller" 1) (p "program" 1) (p "service" 2) (p "any_right" 2)])]})

(defn authorize
  "The grant that lets a caller with `ids` perform `op` on `service`, or nil.
   Only tokens signed by this broker's root count; the .edn fields around a
   token are labels for people, the token is the decision."
  [ks ids service op]
  (let [ctx (auth/context
              {:facts (vec (concat (map (fn [id] ["caller" id]) ids)
                                   [["service" service] ["operation" op]]))
               :checks [RIGHT-CHECK]
               :policies [(auth/allow [])]})]
    (some (fn [g]
            (when (= service (:service g))
              (let [tok (try (auth/decode-base64 (:token g)) (catch e nil))]
                (when (and tok (= :allow (:verdict (auth/authorize (:public ks) tok ctx))))
                  g))))
          (grants))))

;; ── audit ────────────────────────────────────────────────────────────

(defn audit! [entry]
  (let [p (str (home) "/audit.log")]
    (try
      (when-not (ec.fs/exists? p) (write-private! p ""))
      (ec.fs/append p (str (pr-str (assoc entry :at (now-ms))) "\n"))
      (catch e nil))))

(defn audit-tail [n]
  (let [p (str (home) "/audit.log")]
    (if (ec.fs/exists? p)
      (->> (ec.fs/read-lines p)
           (keep #(try (edn/read-string %) (catch e nil)))
           (take-last n)
           vec)
      [])))

;; ── credentials ──────────────────────────────────────────────────────

(defn connect!
  "Store `secret` for `service` (and `account`, default \"default\") in the
   sealed store. Token services only; OAuth services use `ec api login`."
  [ks service account secret]
  (store/-put (credential-store ks) (keyword service) account
              {:kind :token :service (keyword service) :access secret
               :token-type "Bearer" :connected-at (now-ms)}))

(defn disconnect! [ks service account]
  (store/-delete (credential-store ks) (keyword service) account))

(defn connected
  "[[service account] …] held in the store — names only."
  [ks]
  (vec (remove (fn [[_ a]] (= a CLIENT-ACCOUNT)) (store/-list (credential-store ks)))))

(defn- auth-material
  "How the stored credential rides this request → {:headers {} :query {}}
   or {:error kw}. The secret exists only inside this value, inside the
   broker, for the duration of one request."
  [ks spec service account]
  (let [st (credential-store ks)
        svc (keyword service)
        scheme (:auth spec)]
    (if (= scheme :oauth2)
      (let [c (conn/open {:service svc}
                         {:service svc :account-id account :store st
                          :client (store/-get st svc CLIENT-ACCOUNT)})
            r (conn/access! c)]
        (if (cred/good? r)
          {:headers {"authorization" (cred/bearer (cred/ok r))} :conn c}
          {:error (or (:error r) :not-connected)}))
      (let [g (store/-get st svc account)
            secret (:access g)]
        (cond
          (not (string? secret)) {:error :not-connected}
          (= scheme :bearer) {:headers {"authorization" (cred/bearer g)}}
          (= scheme :basic) {:headers {"authorization" (str "Basic " (ec.crypto/b64-encode secret))}}
          (:header scheme) {:headers {(str/lower-case (:header scheme)) secret}}
          (:query scheme) {:query {(:query scheme) secret}}
          :else {:error :unsupported-auth})))))

;; ── one call ─────────────────────────────────────────────────────────

(def METHODS #{"get" "head" "post" "put" "patch" "delete"})

(def ^:private STRIPPED
  #{"authorization" "proxy-authorization" "cookie" "host" "content-length"
    "connection" "transfer-encoding" "x-api-key" "private-token"})

(defn- caller-headers [spec hs]
  (let [own (some-> (:auth spec) :header str/lower-case)]
    (into {}
          (keep (fn [[k v]]
                  (let [k (str/lower-case (name k))]
                    (when-not (or (contains? STRIPPED k) (= k own)
                                  (re-find #"[\r\n]" (str v)))
                      [k (str v)]))))
          (if (map? hs) hs {}))))

(defn- query-string [m]
  (str/join "&" (map (fn [[k v]] (str (URI/encode_www_form (name k)) "=" (URI/encode_www_form (str v))))
                     (seq m))))

(defn- target-url
  "base + path (+ query). The path is relative to the service's base and may
   not name another host: the credential only ever goes where the spec says."
  [spec path query]
  (when (and (string? path) (re-matches #"/[^\s#]*" path) (not (str/starts-with? path "//")))
    (let [qs (query-string (or query {}))
          url (str (str/replace (:base spec) #"/+$" "") path)]
      (cond (= qs "") url
            (str/includes? url "?") (str url "&" qs)
            :else (str url "?" qs)))))

(defn- decode-body [resp]
  (let [ct (str (get (:headers resp) "content-type" ""))
        b (:body resp)]
    (if (and (string? b) (not (wire/raw-bytes? b)) (str/includes? ct "json") (not= "" b))
      (try (json/decode b) (catch e b))
      b)))

(defn- upstream! [spec req material]
  (let [method (keyword (:method req))
        url (target-url spec (:path req) (merge (:query req) (:query material)))
        body (:body req)
        encoding (or (:encoding req) (:encoding spec) :json)]
    (if (nil? url)
      {:error :bad-path}
      (let [r (transport/request!
                {:method method :url url
                 :headers (merge {"user-agent" "enchant-api/1"}
                                 (:headers spec)
                                 (caller-headers spec (:headers req))
                                 (:headers material))
                 :body (if (and (nil? body) (not (contains? #{:get :head :delete} method))) "" body)
                 :encoding (if (and (nil? body) (not (contains? #{:get :head :delete} method))) :bytes encoding)
                 :decode :raw
                 :timeout-ms (min 120000 (max 1000 (or (:timeout-ms req) 30000)))
                 :max-bytes (min (* 16 1024 1024) (or (:max-bytes req) (* 8 1024 1024)))})]
        (if (and (= 0 (:status r)) (:error r))
          {:error :upstream :detail (:error r) :outcome (:outcome r)}
          {:status (:status r)
           :headers (dissoc (:headers r) "set-cookie")
           :body (decode-body r)
           :outcome (:outcome r)})))))

(defn- hint [ident service op]
  (str "not granted: run  ec api grant " service " " (or (:program ident) "<program>")
       (when-not (= op "get") (str " --ops " op))))

(defn call
  "Authorize and perform one request for the process described by `ident`."
  [ks ident req]
  (let [{:keys [services]} (services)
        service (str (:service req))
        spec (get services service)
        op (str/lower-case (name (or (:method req) :get)))
        account (or (:account req) "default")
        base {:program (:program ident) :service service :method op
              :path (first (str/split (str (:path req)) #"\?"))}]
    (cond
      (nil? spec) {:error :unknown-service :message (str "no service named " service)}
      (not (contains? METHODS op)) {:error :bad-method}
      (empty? (:ids ident)) {:error :unidentified}
      :else
      (let [g (authorize ks (:ids ident) service op)]
        (if (nil? g)
          (do (audit! (assoc base :verdict :deny :ids (:ids ident)))
              {:error :not-granted :program (:program ident) :ids (:ids ident)
               :message (hint ident service op)})
          (let [m (auth-material ks spec service account)]
            (if (:error m)
              (do (audit! (assoc base :verdict :allow :grant (:id g) :error (:error m)))
                  {:error (:error m)
                   :message (if (= :not-connected (:error m))
                              (str service " is not connected: run  ec api "
                                   (if (= :oauth2 (:auth spec)) "login " "connect ") service)
                              (str "credential unavailable: " (:error m)))})
              (let [t0 (erlang/monotonic_time :millisecond)
                    r0 (upstream! spec (assoc req :method op) m)
                    ;; a 401 on an OAuth grant: renew once and retry, the
                    ;; server's clock beats ours (connector/renew! writes back)
                    r (if (and (= 401 (:status r0)) (:conn m)
                               (contains? #{"get" "head"} op)
                               (cred/good? (conn/renew! (:conn m))))
                        (upstream! spec (assoc req :method op) (auth-material ks spec service account))
                        r0)]
                (audit! (assoc base :verdict :allow :grant (:id g)
                               :status (:status r) :error (:error r)
                               :ms (- (erlang/monotonic_time :millisecond) t0)))
                r))))))))

;; ── the socket ───────────────────────────────────────────────────────

(defn- self-uid []
  (let [line (some #(when (str/starts-with? % "Uid:") %)
                   (str/split-lines (str (ec.fs/read "/proc/self/status"))))]
    (when line (parse-long (second (str/split (str/trim line) #"\s+"))))))

(defn- allowed-uids []
  (let [own (self-uid)
        extra (keep parse-long (str/split (or (ec.sys/env "ENCHANT_API_ALLOW_UIDS") "") #"[ ,]+"))]
    (set (cons own extra))))

(defn- scoped
  "Ids for a peer of another uid carry that uid (`uid1000:exe:/…`): a shared
   binary is one program per user, never one grant for all of them."
  [ident peer own-uid]
  (if (= (:uid peer) own-uid)
    ident
    (let [ids (mapv #(str "uid" (:uid peer) ":" %) (:ids ident))]
      (assoc ident :ids ids :program (first ids)))))

(defn handle
  "One request value from a verified peer → one reply value."
  [ks peer req]
  (let [ident (scoped (identify (:pid peer)) peer (:own-uid peer))]
    (case (:op req)
      :ping {:ok true}
      :whoami {:ok true :program (:program ident) :ids (:ids ident)
               :interpreter (:interpreter ident)}
      :services {:ok true
                 :granted (vec (distinct (keep (fn [g] (when (some #{(:program g)} (:ids ident)) (:service g)))
                                               (grants))))}
      :call (call ks ident req)
      {:error :unknown-op})))

(defn- serve-conn [ks uids own cfd]
  (try
    (let [peer (try (unix/peer! cfd) (catch e nil))]
      (wire/write-value!
        cfd
        (cond
          (nil? peer) {:error :no-peer-credentials}
          (not (contains? uids (:uid peer))) {:error :forbidden-uid}
          :else
          (let [r (wire/read-value! cfd 30000)]
            (if (:error r)
              {:error (:error r)}
              (if (map? (:ok r))
                (wire/pack-body (try (handle ks (assoc peer :own-uid own) (:ok r))
                                     (catch e {:error :broker-failure :message (ex-message e)})))
                {:error :malformed}))))))
    (finally (ec.unix/close cfd))))

(defn serve!
  "Run the broker in the foreground: accept, verify, spawn one process per
   connection. Blocks forever."
  []
  (let [ks (keys!)
        sock (sock-path)
        own (self-uid)
        uids (allowed-uids)
        shared? (> (count uids) 1)]
    (private-dir! (parent sock))
    (let [lfd (ec.unix/listen sock)]
      ;; Serving other uids: the socket must be reachable; who may use it is
      ;; still decided per connection from the kernel's peer credentials.
      (when shared?
        (ec.fs/chmod (parent sock) 493)   ; 0755
        (ec.fs/chmod sock 438))           ; 0666
      (println (str "ec api: listening on " sock " (state " (home) ")"
                    (when shared? (str " for uids " (pr-str (sort uids))))))
      (loop []
        (ec.os/poll [lfd] 1000)
        (loop []
          (when-let [cfd (ec.unix/accept lfd)]
            (ec.proc/spawn (fn [] (serve-conn ks uids own cfd)))
            (recur)))
        (recur)))))
