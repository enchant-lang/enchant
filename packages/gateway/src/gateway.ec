;; ec/api/broker.ec — every API this machine can reach, behind one socket.
;;
;; ── The one idea ─────────────────────────────────────────────────────
;;
;; A program asks for `POST /v1/messages` on `anthropic`. It never holds the
;; key. The broker learns WHO is asking from the kernel and the realm
;; (gateway.identity), decides WHETHER from the policy's uid grants and from
;; signed per-program grants (Biscuit: auth/issue, auth/authorize), finds the
;; credential where it lives (credential.store, sealed AES-256-GCM; OAuth
;; renews through connector/access!), and makes the request itself —
;; streaming the reply back byte-exact (gateway.relay).
;;
;; One socket speaks two protocols, told apart by the first byte:
;;   HTTP/1.1  `METHOD /<route>/<path>` — any SDK with a base URL
;;   EDN line  `{:op :call …}`          — gateway.client from Enchant programs
;; System mode adds loopback TCP (HTTP) with the caller's uid from
;; /proc/net/tcp. Every connection gets its own process; identity lookup
;; happens there, never in the acceptor.
;;
;; ── Where things live ────────────────────────────────────────────────
;;
;;   <home>/master.key          32 random bytes, 0600; derives the keys below
;;   <home>/credentials/        sealed connections (credential.store)
;;   <home>/grants/<id>.edn     per-program rights, each carrying its Biscuit
;;   <home>/services.edn        per-user routes laid over gateway.catalog
;;   <home>/audit.jsonl         one JSON line per decision (gateway.audit)
;;
;; <home> is $ENCHANT_API_HOME, else $XDG_STATE_HOME/enchant/api. With a
;; policy file (`ec api serve --policy FILE`, the service-gateway's
;; policy.edn) the broker is in system mode: routes and uid grants come from
;; that file, listeners from its :listen, and it is re-read when it changes.
(ns ^:native gateway
  (:require [clojure.string :as str]
            [clojure.edn :as edn]
            [auth]
            [auth.boundary.unix :as unix]
            [credential :as cred]
            [credential.store :as store]
            [credential.connection :as grant]
            [credential.session :as session]
            [ec.io.http :as transport]
            [bl.json :as json]
            [gateway.protocol :as wire]
            [gateway.policy :as policy]
            [gateway.identity :as identity]
            [gateway.http :as http]
            [gateway.dlp :as dlp]
            [gateway.relay :as relay]
            [gateway.audit :as events]))

;; ── places ───────────────────────────────────────────────────────────

(defn home [] (wire/home))
(defn sock-path [] (wire/sock-path))

(defn- parent [p] (subs p 0 (or (str/last-index-of p "/") 0)))

(defn- private-dir! [p]
  (ec.io.files/mkdir-p p)
  (ec.io.files/chmod p 448)                   ; 0700
  p)

(defn- now-ms [] (ec.core.time/system-time :millisecond))

(defn- read-edn [path default]
  (if (ec.io.files/exists? path)
    (try (edn/read-string (str (ec.io.files/read path))) (catch e default))
    default))

(defn- write-private! [path text]
  (private-dir! (parent path))
  (let [tmp (str path ".tmp")]
    (ec.io.files/write tmp text)
    (ec.io.files/chmod tmp 384)               ; 0600
    (ec.io.files/rename tmp path)))

;; ── keys ─────────────────────────────────────────────────────────────

(defn- master-key! []
  (let [p (str (private-dir! (home)) "/master.key")]
    (when-not (ec.io.files/exists? p)
      (write-private! p (ec.io.crypto/b64-encode (crypto/strong_rand_bytes 32))))
    (let [k (ec.io.crypto/b64-decode (str/trim (str (ec.io.files/read p))))]
      (when-not (= 32 (ec.str/byte-size k))
        (throw (ex-info (str "gateway.client: " p " is not a 32-byte key") {:error :apis.client/bad-master-key})))
      k)))

(defn keys!
  "The working keys, derived from the one master so a single file is what
   you back up: the AES-256-GCM key that seals credentials and the Ed25519
   seed that signs grants."
  []
  (let [m (master-key!)
        ;; Persisted key-derivation labels must survive namespace migrations.
        seed (ec.io.crypto/hmac-sha256 m "ec.api/grant-root/v1")]
    {:store (ec.io.crypto/hmac-sha256 m "ec.api/credential-store/v1")
     :seed seed
     :public (auth/public seed)}))

(defn credential-store [ks]
  (store/store-sealed (str (home) "/credentials") (:store ks)))

;; ── policy ───────────────────────────────────────────────────────────

(def ^:private POLICY-PATH (atom nil))
(def ^:private LOADER (atom nil))

(defn use-policy!
  "Serve from `path` (system mode), or nil for per-user mode."
  [path]
  (reset! POLICY-PATH path)
  (reset! LOADER (policy/loader path (str (home) "/services.edn"))))

(defn current-policy []
  (when (nil? @LOADER) (use-policy! @POLICY-PATH))
  (@LOADER))

(defn services
  "{:services {name route} :invalid [...]} — for listings."
  []
  (let [p (current-policy)] {:services (:routes p) :invalid (:invalid p)}))

(defn add-bearer-service! [host]
  (let [path (str (home) "/services.edn")
        specs (if (ec.io.files/exists? path) (read-edn path nil) {})]
    (when (and (nil? @POLICY-PATH) (map? specs) (string? host)
               (<= (count host) 63)
               (re-matches #"[a-z0-9][a-z0-9-]*(\.[a-z0-9][a-z0-9-]*)*\.[a-z]{2,}" host)
               (not (contains? (:services (services)) host))
               (not (contains? specs host)))
      (write-private! path (pr-str (assoc specs host {:auth :bearer :upstream (str "https://" host)})))
      (use-policy! nil)
      true)))

;; ── connections: named credentials ───────────────────────────────────
;;
;; A route's :pool names connections ("claude-max", "anthropic-api"); in
;; per-user mode `ec api connect github` makes the connection "github".

(def ^:private CONN :connection)
(def ^:private CLIENT :connection-client)

(defn- new-connection-id []
  (ec.io.crypto/hex-encode (crypto/strong_rand_bytes 16) :lower))

(defn- update-connection! [ks name f]
  (let [st (credential-store ks)]
    (session/coordinate! {:store st :service CONN :account-id name} :update (fn [] (f st)))))

(defn connect!
  "Store a token/API key as connection `name`. Optional `style`
   {:header \"x-api-key\" :prefix \"\"} overrides the route's :auth."
  ([ks name secret] (connect! ks name secret nil))
  ([ks name secret style]
   (update-connection! ks name
     (fn [st]
       (store/-put st CONN name
         (merge {:kind :token :access secret :token-type "Bearer"
                 :connected-at (now-ms) :connection-id (new-connection-id)}
                (select-keys style [:header :prefix :origin])))
       (store/-delete st CLIENT name)))))

(defn connect-oauth!
  "Replace a grant and its client as one account lifetime."
  [ks name grant client]
  (update-connection! ks name
    (fn [st]
      ;; Interruption between the two writes leaves the account disconnected.
      (store/-delete st CONN name)
      (store/-put st CLIENT name client)
      (store/-put st CONN name (assoc grant :service CONN :account-id name :connection-id (new-connection-id))))))

(defn disconnect! [ks name]
  (update-connection! ks name
    (fn [st] (store/-delete st CONN name) (store/-delete st CLIENT name))))

(defn connected
  "Connection names held — never their contents."
  [ks]
  (vec (keep (fn [[svc n]] (when (= svc CONN) n)) (store/-list (credential-store ks)))))

(def ^:private SECRETS (atom {:stamp nil :list []}))

(defn- store-stamp []
  (let [d (str (home) "/credentials/connection")]
    (when (ec.io.files/dir? d)
      (vec (sort (map (fn [f] [f (let [r (ec.io.files/stat (str d "/" f))] (when (vector? r) (:mtime (second r))))])
                      (ec.io.files/ls d)))))))

(defn own-secrets
  "Every secret this broker holds (for DLP), cached until the store changes."
  [ks]
  ;; Station scrubs the response where it holds the credential. Do not
  ;; decrypt unrelated local credentials when using the isolated vault.
  (if (:vault-resolver ks) []
    (let [stamp (store-stamp) cur @SECRETS]
    (if (and (some? (:stamp cur)) (= stamp (:stamp cur)))
      (:list cur)
      (let [st (credential-store ks)
            xs (vec (keep (fn [n] (let [g (try (store/-get st CONN n) (catch e nil))]
                                    (when (string? (:access g)) (:access g))))
                          (connected ks)))]
        (reset! SECRETS {:stamp stamp :list xs})
        xs)))))

(defn- material
  "How connection `name` rides a request on `route` → {:headers {} :query {}}
   or {:error kw}. The secret lives only in this value, in this process, for
   one request."
  [ks route name]
  (let [st (credential-store ks)
        g (try (store/-get st CONN name) (catch e nil))
        scheme (or (when (:header g) {:header (:header g) :prefix (:prefix g)}) (:auth route) :bearer)]
    (assoc
      (cond
        (nil? g) {:error :not-connected}
        (and (:origin g) (not= (:origin g) (:upstream route))) {:error :origin-changed}
        (or (= scheme :oauth2) (:refresh g))
        (let [c {:service CONN :account-id name :store st
                 :client (try (store/-get st CLIENT name) (catch e nil))}
              r (grant/access! (assoc c :expected-id (:connection-id g)))]
          (if (cred/good? r)
            {:headers {"authorization" (cred/bearer (cred/ok r))} :conn c
             :oauth-scopes (vec (sort (:scopes (cred/ok r))))}
            {:error (or (:error r) :not-connected)}))
        (not (string? (:access g))) {:error :not-connected}
        (= scheme :bearer) {:headers {"authorization" (cred/bearer g)}}
        (= scheme :basic) {:headers {"authorization" (str "Basic " (ec.io.crypto/b64-encode (:access g)))}}
        (:header scheme) {:headers {(str/lower-case (:header scheme)) (str (or (:prefix scheme) "") (:access g))}}
        (:query scheme) {:query {(:query scheme) (:access g)}}
        :else {:error :unsupported-auth})
      :connection-id (:connection-id g))))

(defn credential-for
  "The first connection in the route's pool that can serve → material with
   :connection, or {:error …}. Pool order is failover order; provider
   plugins decide when to move on."
  [ks route]
  (if-let [resolve (:vault-resolver ks)]
    (resolve route)
    (or (some (fn [n] (let [m (material ks route n)] (when-not (:error m) (assoc m :connection n))))
            (:pool route))
      {:error :not-connected})))

;; ── grants: one signed Biscuit per program × route ───────────────────

(defn- grants-dir [] (str (home) "/grants"))

(defn grants []
  (let [d (grants-dir)]
    (if (ec.io.files/dir? d)
      (->> (ec.io.files/ls d)
           (filter #(str/ends-with? % ".edn"))
           (keep #(read-edn (str d "/" %) nil))
           (filter map?)
           (sort-by :at)
           vec)
      [])))

(defn- grant-id [program service]
  (subs (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (str program "\n" service)) :lower) 0 12))

(defn grant!
  "Let `program` (an id from gateway.identity) call route `service` with
   `ops` (lower-case methods, or [\"*\"]). Replaces an earlier grant for the
   same pair. → the stored grant record."
  [ks program service ops]
  (let [ops (vec (distinct (map str/lower-case ops)))
        facts (vec (concat [["program" program]]
                           (if (some #{"*"} ops)
                             [["any_right" service]]
                             (map (fn [op] ["right" service op]) ops))))
        token (auth/encode-base64 (auth/issue (:seed ks) facts))
        g {:id (grant-id program service) :program program :service service
           :ops ops :at (now-ms) :token token :issuance (new-connection-id)}]
    (write-private! (str (grants-dir) "/" (:id g) ".edn") (pr-str g))
    g))

(defn revoke! [id]
  (let [p (str (grants-dir) "/" id ".edn")]
    (when (and (re-matches #"[0-9a-f]{12}" (str id)) (ec.io.files/exists? p))
      (ec.io.files/rm p)
      true)))

(defn- q [body] {:head {:name "q" :terms []} :body body :exprs [] :symbols []})
(defn- pred [n & vars] {:name n :terms (mapv (fn [v] {:var v}) vars)})

(def ^:private RIGHT-CHECK
  ;; check if caller($p), program($p), service($s), operation($o), right($s, $o)
  ;;       or caller($p), program($p), service($s), any_right($s)
  {:kind 0
   :queries [(q [(pred "caller" 1) (pred "program" 1) (pred "service" 2) (pred "operation" 3) (pred "right" 2 3)])
             (q [(pred "caller" 1) (pred "program" 1) (pred "service" 2) (pred "any_right" 2)])]})

(defn authorize
  "The signed grant letting a caller with `ids` perform `op` on `service`,
   or nil. Only tokens signed by this broker's root count."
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

(defn permit
  "Why `ident` may use `route` with `op`: {:by :policy} (the uid holds the
   route in the policy), {:by :grant :grant id :issuance generation}, or nil."
  [ks pol ident route op]
  (if (contains? (policy/uid-routes pol (:uid ident)) route)
    {:by :policy}
    (when-let [g (authorize ks (:ids ident) route op)]
      ;; The stable grant ID identifies the settings row across reissues.
      ;; Scope cached observations to this particular authorization.
      {:by :grant :grant (:id g) :issuance (or (:issuance g) (:at g))})))

(defn hint [ident route op]
  (str "not granted: run  ec api grant " route " " (or (:program ident) "<program>")
       (when-not (= op "get") (str " --ops " op))))

;; ── audit tail (for the CLI) ─────────────────────────────────────────

(defn audit-path [pol] (or (get-in pol [:listen :audit]) (str (home) "/audit.jsonl")))

(defn audit-tail [n]
  (let [p (audit-path (current-policy))]
    (if (ec.io.files/exists? p)
      (->> (ec.io.files/read-lines p)
           (keep #(try (into {} (map (fn [[k v]] [(keyword k) v]) (json/decode %)))
                       (catch e nil)))
           (take-last n)
           vec)
      [])))

;; ── the EDN protocol (gateway.client from Enchant programs) ──────────────────

(defn- decode-body [ct b]
  (let [t (when (some? b) (ec.data.bytes/utf8 b))]
    (cond (nil? b) nil
          (nil? t) b
          (and (str/includes? (str ct) "json") (not= "" t)) (try (json/decode t) (catch e t))
          :else t)))

(defn- cache-partition [ks ident service route why m]
  ;; A vault placeholder must never be used as an account identity.
  (when (and (:store ks) (not (:vault-resolver ks)))
    (let [key (ec.io.crypto/hmac-sha256 (:store ks) "ec.api/read-scope/v1")
          scope [(:uid ident) (:program ident) (:ids ident) service route why
                 (:connection m) (:connection-id m)
                 (if (and (:connection-id m) (seq (:oauth-scopes m)))
                   [:oauth (:oauth-scopes m)] [(:headers m) (:query m)])]]
      (ec.io.crypto/hex-encode (ec.io.crypto/hmac-sha256 key (pr-str scope)) :lower))))

(defn- route-scope [ks pol ident service route op]
  (cond
    (or (:vault-resolver ks) (nil? (:store ks))) {:error :cache-identity-unavailable}
    :else
    (if-let [why (permit ks pol ident service op)]
      (let [m (credential-for ks route)]
        (if (:error m)
          {:error (:error m)}
          {:scope (cache-partition ks ident service route why m)}))
      {:error :not-granted})))

(defn- still-bound? [ks ident service op path expected]
  ;; Re-evaluate the actual request, including opaque pagination paths.
  ;; No saved decision from before the network wait authorizes release.
  (try
    (let [pol (current-policy) route (get-in pol [:routes service])]
      (and route (policy/allowed? route op path)
           (= expected (:scope (route-scope ks pol ident service route op)))))
    (catch _ false)))

(defn call
  "Authorize and perform one EDN-protocol request (buffered reply)."
  [ks ident req]
  (let [pol (current-policy)
        route-name (str (:service req))
        route (get-in pol [:routes route-name])
        op (str/lower-case (name (or (:method req) :get)))
        path (str (:path req))
        ev {:uid (:uid ident) :program (:program ident) :route route-name :method op
            :path (first (str/split path #"\?")) :proto :edn}]
    (cond
      (nil? route) {:error :unknown-service :message (str "no route named " route-name)}
      (not (contains? #{"get" "head" "post" "put" "patch" "delete"} op)) {:error :bad-method}
      (not (and (re-matches #"/[^\s#]*" path) (not (str/starts-with? path "//")))) {:error :bad-path}
      (and (contains? req :max-bytes)
           (not (and (int? (:max-bytes req)) (<= 0 (:max-bytes req))))) {:error :bad-limit}
      (not (policy/allowed? route op path))
      (do (events/emit! (assoc ev :verdict :deny :reason :path)) {:error :path-not-allowed})
      :else
      (let [why (permit ks pol ident route-name op)]
        (if (nil? why)
          (do (events/emit! (assoc ev :verdict :deny :ids (:ids ident)))
              {:error :not-granted :program (:program ident) :ids (:ids ident)
               :message (hint ident route-name op)})
          (let [material (credential-for ks route)
                m (if (and (not (:error material)) (:expected-scope req)
                           (not= (:expected-scope req)
                                 (cache-partition ks ident route-name route why material)))
                    {:error :connection-changed} material)]
            (if (:error m)
              (do (events/emit! (assoc ev :verdict :allow :error (:error m)))
                  {:error (:error m)
                   :message (str "Connect " route-name " in ec api settings" (when (:vault-resolver ks) " --station"))})
              (let [t0 (ec.core.time/monotonic-time :millisecond)
                    body (:body req)
                    method (keyword op)
                    no-body? (and (nil? body) (not (contains? #{:get :head :delete} method)))
                    r (transport/request!
                        {:method method
                         :url (relay/target-url (or (:gateway m) (:upstream route)) path (merge (:query req) (:query m)))
                         :headers (merge {"user-agent" "enchant-api/1"}
                                         (relay/upstream-headers
                                           (into {} (map (fn [[k v]] [(str/lower-case (name k)) (str v)]) (:headers req)))
                                           (:headers route) (:headers m)))
                         :body (if no-body? "" body)
                         :encoding (if no-body? :bytes (or (:encoding req) (:encoding route) :json))
                         :decode :raw
                         :timeout-ms (min 120000 (max 1000 (or (:timeout-ms req) 30000)))
                         :max-bytes (min (* 16 1024 1024) (or (:max-bytes req) (* 8 1024 1024)))})
                    out (cond
                          (and (:expected-scope req)
                               (not (still-bound? ks ident route-name op path (:expected-scope req))))
                          ;; The provider might have accepted a command. Do not
                          ;; disclose its response or invite a blind retry.
                          {:error :connection-changed :outcome :uncertain}
                          (and (= 0 (:status r)) (:error r))
                          {:error :upstream :detail (:error r) :outcome (:outcome r)}
                          :else
                          (let [scrub (dlp/scrubber (own-secrets ks))
                                b (when (some? (:body r)) (ec.data.bytes/concat (scrub (:body r)) (scrub :end)))]
                            {:status (:status r)
                             :headers (dissoc (:headers r) "set-cookie")
                             :body (decode-body (get (:headers r) "content-type") b)
                             :outcome (:outcome r)}))]
                (events/emit! (assoc ev :verdict :allow :by (:by why) :grant (:grant why)
                                     :connection (:connection m) :status (:status out) :error (:error out)
                                     :ms (- (ec.core.time/monotonic-time :millisecond) t0)))
                out))))))))

(defn- read-scope [ks ident req]
  ;; Cache hits still require a currently permitted operation and an available
  ;; credential. Never return credential material or a reusable grant.
  (let [pol (current-policy) service (:service req) path (:path req)
        route (get-in pol [:routes service])
        op (:method req)]
    (cond
      (or (nil? route) (not (contains? #{"get" "post"} op)) (not (string? path))
          (not (re-matches #"/[a-zA-Z0-9_/-]+" path)) (str/starts-with? path "//")
          (not (policy/allowed? route op path))) {:error :path-not-allowed}
      :else (route-scope ks pol ident service route op))))

(defn handle-edn [ks ident req]
  (let [req (if (string? (:body-b64 req))
              (-> req (dissoc :body-b64) (assoc :body (ec.io.crypto/b64-decode (:body-b64 req)) :encoding :bytes))
              req)]
  (case (:op req)
    :ping {:ok true}
    :whoami {:ok true :program (:program ident) :ids (:ids ident) :uid (:uid ident)
             :interpreter (:interpreter ident)}
    :services {:ok true
               :granted (vec (distinct (concat (policy/uid-routes (current-policy) (:uid ident))
                                               (keep (fn [g] (when (some #{(:program g)} (:ids ident)) (:service g)))
                                                     (grants)))))}
    :read-scope (read-scope ks ident req)
    :call (call ks ident req)
    {:error :unknown-op})))

;; ── the HTTP protocol (any SDK with a base URL) ──────────────────────

(defn handle-http
  "One HTTP request from an identified caller, start to finish."
  [ks ident fd first-bytes]
  (let [req (http/read-request! fd 30000 first-bytes)]
    (cond
      (= :closed (:error req)) nil
      (:error req) (http/error! fd (:error req) "invalid_request_error" (:reason req))
      (and (= "GET" (:method req)) (= "/health" (:target req)))
      (do (http/write-head! fd 200 {"content-type" "text/plain"}) (http/write-body! fd "ok"))
      :else
      (let [pol (current-policy)
            r (policy/route-for pol (:target req))
            op (str/lower-case (:method req))
            ev {:uid (:uid ident) :program (:program ident) :method op :proto :http
                :route (:route r) :path (when r (first (str/split (:path r) #"\?")))
                :bytes-in (ec.data.bytes/size (:body req))}]
        (cond
          (nil? r) (http/error! fd 404 "not_found_error" "no such route")
          (not (policy/allowed? (:spec r) (:method req) (:path r)))
          (do (events/emit! (assoc ev :verdict :deny :reason :path))
              (http/error! fd 403 "permission_error" (str "path not allowed on route " (:route r))))
          :else
          (let [why (permit ks pol ident (:route r) op)]
            (if (nil? why)
              (do (events/emit! (assoc ev :verdict :deny :ids (:ids ident)))
                  (http/error! fd 403 "permission_error" (hint ident (:route r) op)))
              (let [m (credential-for ks (:spec r))
                    secrets (own-secrets ks)
                    scan (dlp/scan (:body req) secrets)
                    mode (:dlp (:spec r))]
                (cond
                  (:error m)
                  (do (events/emit! (assoc ev :verdict :allow :error (:error m)))
                      (http/error! fd 503 "api_error" (str (:route r) " has no usable connection")))
                  (and (= mode :block) (pos? (:hits scan)))
                  (do (events/emit! (assoc ev :verdict :deny :reason :dlp :dlp (:hits scan)))
                      (http/error! fd 422 "dlp_blocked" "request contains secret material"))
                  :else
                  (let [t0 (ec.core.time/monotonic-time :millisecond)
                        body (if (and (= mode :redact) (pos? (:hits scan))) (:body scan) (:body req))
                        out (relay/forward!
                              fd
                              {:method (:method req)
                               :url (relay/target-url (or (:gateway m) (:upstream (:spec r))) (:path r) (:query m))
                               :headers (merge {"user-agent" (get (:headers req) "user-agent" "enchant-api/1")}
                                               (relay/upstream-headers (:headers req) (:headers (:spec r)) (:headers m)))
                               :body body}
                              secrets 600000)
                        sent (cond
                               (:whole out) (relay/deliver-whole! fd out)
                               (not (:committed out))
                               (do (http/error! fd (if (= :timeout (:error out)) 504 502) "api_error"
                                                (str "upstream " (name (or (:error out) :failed))))
                                   0)
                               :else (:bytes-out out))]
                    (events/emit! (assoc ev :verdict :allow :by (:by why) :grant (:grant why)
                                         :connection (:connection m) :status (:status out)
                                         :error (:error out) :bytes-out sent
                                         :dlp (when (pos? (:hits scan)) (:hits scan))
                                         :ms (- (ec.core.time/monotonic-time :millisecond) t0)))))))))))))

;; ── connections in, one process each ─────────────────────────────────

(defn- self-uid []
  (let [line (some #(when (str/starts-with? % "Uid:") %)
                   (str/split-lines (str (ec.io.files/read "/proc/self/status"))))]
    (when line (parse-long (second (str/split (str/trim line) #"\s+"))))))

(defn- allowed-uids [pol own]
  (set (concat [own]
               (keys (:users pol))
               (keep parse-long (str/split (or (ec.sys/env "ENCHANT_API_ALLOW_UIDS") "") #"[ ,]+")))))

(defn- serve-conn
  "Identify the peer, sniff the protocol, answer, close. `kind` is :unix or :tcp."
  [ks own kind fd]
  (try
    (let [peer (case kind
                 :unix (try (unix/peer! fd) (catch e nil))
                 :tcp (when-let [uid (ec.tcp/peer-uid fd)] {:uid uid}))
          pol (current-policy)]
      (cond
        (nil? peer) nil
        (not (contains? (allowed-uids pol own) (:uid peer))) (wire/write-value! fd {:error :forbidden-uid})
        :else
        (let [first-bytes (wire/read-some! fd 30000)]
          (when (and (some? first-bytes) (pos? (ec.data.bytes/size first-bytes)))
            (if (= "{" (ec.data.bytes/utf8 (ec.data.bytes/part first-bytes 0 1)))
              (let [r (wire/read-value-from! fd first-bytes 30000)]
                (wire/write-value!
                  fd
                  (if (:error r)
                    {:error (:error r)}
                    (let [req (:ok r)]
                      (if (map? req)
                        (let [ident (identity/scoped (identity/identify peer (:realm req)) own)]
                          (wire/pack-body (try (handle-edn ks ident req)
                                               (catch e {:error :broker-failure :message (ex-message e)}))))
                        {:error :malformed})))))
              (let [ident (identity/scoped (identity/identify peer) own)]
                (try (handle-http ks ident fd first-bytes)
                     (catch e (try (http/error! fd 500 "api_error" "broker failure") (catch e2 nil))))))))))
    (finally (ec.unix/close fd))))

(def ^:private RUNNING (atom #{}))

(defn- accept-loop [lfd accept-fn kind ks own]
  (swap! RUNNING conj lfd)
  (loop []
    (when (contains? @RUNNING lfd)
      (ec.os/poll [lfd] 250)
      (loop []
        (when-let [cfd (accept-fn lfd)]
          (ec.system.process/spawn (fn [] (serve-conn ks own kind cfd)))
          (recur)))
      (recur)))
  (ec.unix/close lfd))

(defn stop!
  "Stop accepting on every listener of this broker (in-flight requests finish)."
  []
  (reset! RUNNING #{})
  :ok)

(defn serve-with! [policy-path resolver]
  (use-policy! policy-path)
  (let [ks (assoc (keys!) :vault-resolver resolver)
        pol (current-policy)
        own (self-uid)
        sock (or (get-in pol [:listen :unix]) (sock-path))
        tcp (get-in pol [:listen :tcp])
        shared? (> (count (allowed-uids pol own)) 1)]
    (when (:policy-error pol)
      (throw (ex-info "Cannot load API policy with a routes map" {:path policy-path})))
    (when (and resolver (or policy-path shared? tcp))
      (throw (ex-info "The personal vault requires a single-user broker" {})))
    (events/start! (audit-path pol))
    (private-dir! (parent sock))
    (let [lfd (ec.unix/listen sock)]
      ;; Serving other uids: the socket must be reachable; who may use it is
      ;; decided per connection from the kernel's peer credentials.
      (when shared?
        (ec.io.files/chmod (parent sock) 493)   ; 0755
        (ec.io.files/chmod sock 438))           ; 0666
      (when tcp
        (let [tfd (ec.tcp/listen "127.0.0.1" tcp)]
          (ec.system.process/spawn (fn [] (accept-loop tfd ec.tcp/accept :tcp ks own)))))
      (println (str "ec api: listening on " sock (when tcp (str " and 127.0.0.1:" tcp))
                    " (" (if (:system? pol) (str "policy " policy-path) "per-user") ", state " (home) ")"))
      (accept-loop lfd ec.unix/accept :unix ks own))))

(defn serve! [policy-path] (serve-with! policy-path nil))
