(ns ^:native gen.chatgpt
  "Sign in with ChatGPT (OpenAI OAuth 2.0 PKCE + Responses API) provider for `gen`.

   Supports three credential paths so callers can choose their trust boundary:
     1. `:gateway \"chatgpt\"`     — routes through `ec api serve` (`gateway.client`);
                                   this process never touches OAuth tokens.
     2. `:connection conn`       — uses `credential.connection/access!` directly,
                                   auto-renewing expiring tokens & writing back
                                   rotated refresh tokens under a lock.
     3. `:token \"...\"` / env   — direct bearer OAuth access token (or API key).

   ChatGPT plan-usage tokens (`chatgpt.tokens.use.direct` scope with
   `resource=https://api.openai.com/v1`) target `POST /v1/responses` with
   `\"stream\": true` and `\"store\": false`."
  (:require [clojure.string :as str]
            [credential :as cred]
            [credential.oauth2 :as oauth]
            [credential.flow :as flow]
            [credential.connection :as conn]
            [gateway.client :as gateway]))

(def DEFAULT-BASE-URL "https://api.openai.com")
(def DEFAULT-PATH "/v1/responses")
(def DEFAULT-MODELS-PATH "/v1/models")
(def DEFAULT-MODEL "gpt-6.2-sol")

(def OAUTH-AUTH-ENDPOINT oauth/OPENAI-AUTH-ENDPOINT)
(def OAUTH-TOKEN-ENDPOINT oauth/OPENAI-TOKEN-ENDPOINT)
(def OAUTH-RESOURCE oauth/OPENAI-API-RESOURCE)
(def OAUTH-SCOPES oauth/CHATGPT-PLAN-SCOPES)

(defn provider
  "Build a ChatGPT Responses API provider map.
   Options: :gateway, :connection, :token, :key, :key-env, :model, :base-url,
   :path, :timeout-ms, :stream, :store, :reasoning-effort."
  ([] (provider {}))
  ([opts]
   (merge {:provider :chatgpt
           :api :responses
           :base-url DEFAULT-BASE-URL
           :path DEFAULT-PATH
           :model (or (ec.sys/env "OPENAI_CHATGPT_MODEL") DEFAULT-MODEL)
           :stream true
           :store false
           :timeout-ms 180000}
          opts)))

(defn from-gateway
  "Provider backed by `ec api serve` (`ec api login chatgpt` + `ec api grant chatgpt ...`)."
  ([] (from-gateway {}))
  ([opts] (provider (assoc opts :gateway (or (:gateway opts) "chatgpt")))))

(defn from-connection
  "Provider backed by a `credential.connection` handle `{:store :service :account-id :client}`."
  ([connection] (from-connection connection {}))
  ([connection opts] (provider (assoc opts :connection connection))))

;; ── Web OAuth helpers (delegating to credential.flow + credential.pending) ──

(defn web-config
  "Build a `credential.flow/begin-web` config pre-populated for Sign in with ChatGPT."
  [opts]
  (let [secret (:client-secret opts)
        public? (if (contains? opts :public-client?)
                  (:public-client? opts)
                  (or (nil? secret) (= "" secret)))]
    (merge {:auth-endpoint OAUTH-AUTH-ENDPOINT
            :token-endpoint OAUTH-TOKEN-ENDPOINT
            :resource OAUTH-RESOURCE
            :scopes OAUTH-SCOPES
            :public-client? public?}
           opts)))

(defn begin-web
  "Mint a Sign in with ChatGPT web OAuth PKCE attempt in `pending`."
  [cfg pending]
  (flow/begin-web (web-config cfg) pending))

(defn finish-web!
  "Finish a Sign in with ChatGPT web OAuth callback and trade the code for tokens."
  ([cfg params pending] (flow/finish-web! (web-config cfg) params pending))
  ([cfg params pending post!] (flow/finish-web! (web-config cfg) params pending post!)))

;; ── Responses API wire format (pure, offline-testable) ──────────────────────

(defn- msg-role [m]
  (let [r (or (:role m) (get m "role") "user")]
    (if (keyword? r) (name r) (str r))))

(defn- msg-content [m]
  (str (or (:content m) (get m "content") "")))

(defn messages->responses-request
  "Translate standard chat `messages` ([{:role :content} ...]) into an OpenAI
   Responses API payload compliant with ChatGPT plan-usage rules (`stream: true`,
   `store: false`). System/developer messages are hoisted to `:instructions`."
  [prov messages]
  (let [ms (vec (or messages []))
        sys-parts (vec (keep (fn [m]
                               (when (contains? #{"system" "developer"} (msg-role m))
                                 (msg-content m)))
                             ms))
        input-items (vec (keep (fn [m]
                                 (let [r (msg-role m)]
                                   (when-not (contains? #{"system" "developer"} r)
                                     {:role (if (= r "assistant") "assistant" "user")
                                      :content (msg-content m)})))
                               ms))
        instructions (or (:instructions prov)
                         (when (seq sys-parts) (str/join "\n\n" sys-parts)))
        base {:model (or (:model prov) DEFAULT-MODEL)
              :input (if (seq input-items) input-items [{:role "user" :content ""}])
              :stream (if (contains? prov :stream) (boolean (:stream prov)) true)
              :store (if (contains? prov :store) (boolean (:store prov)) false)}]
    (cond-> base
      (and (string? instructions) (not (str/blank? instructions)))
      (assoc :instructions instructions)
      (:reasoning-effort prov)
      (assoc :reasoning {:effort (if (keyword? (:reasoning-effort prov))
                                   (name (:reasoning-effort prov))
                                   (str (:reasoning-effort prov)))}))))

(defn- extract-output-text [resp-map]
  (cond
    (string? (get resp-map "output_text")) (get resp-map "output_text")
    (sequential? (get resp-map "output"))
    (let [chunks (for [item (get resp-map "output")
                       :when (map? item)
                       part (let [c (get item "content")] (if (sequential? c) c []))
                       :when (and (map? part) (string? (get part "text")))]
                   (get part "text"))]
      (when (seq chunks) (apply str chunks)))
    :else nil))

(defn parse-sse
  "Parse an OpenAI Responses API Server-Sent Events stream body into
   `{:ok text :usage u :response-id id :events n}` or `{:error details}`."
  ([body] (parse-sse body nil))
  ([body on-delta]
   (let [lines (str/split-lines (str (or body "")))
         acc (reduce
               (fn [st line]
                 (let [trimmed (str/trim line)]
                   (if (str/starts-with? trimmed "data:")
                     (let [raw (str/trim (subs trimmed 5))]
                       (if (or (= "" raw) (= "[DONE]" raw))
                         st
                         (let [ev (try (ec.data.json/decode raw) (catch _ nil))]
                           (if-not (map? ev)
                             st
                             (let [t (get ev "type")
                                   st (update st :events inc)]
                               (cond
                                 (= t "response.output_text.delta")
                                 (let [d (str (or (get ev "delta") ""))]
                                   (when (and on-delta (not= "" d)) (on-delta d))
                                   (update st :deltas conj d))

                                 (= t "response.output_text.done")
                                 (if (and (empty? (:deltas st)) (string? (get ev "text")))
                                   (assoc st :done-text (get ev "text"))
                                   st)

                                 (= t "response.completed")
                                 (let [r (get ev "response")]
                                   (cond-> st
                                     (map? r) (assoc :completed r)
                                     (get r "id") (assoc :response-id (get r "id"))
                                     (get r "usage") (assoc :usage (get r "usage"))))

                                 (or (= t "response.failed") (= t "error"))
                                 (assoc st :err (or (get ev "error")
                                                    (get-in ev ["response" "error"])
                                                    ev))

                                 :else st))))))
                     st)))
               {:deltas [] :events 0}
               lines)]
     (cond
       (:err acc) {:error (:err acc)}
       :else
       (let [text (cond
                    (seq (:deltas acc)) (apply str (:deltas acc))
                    (string? (:done-text acc)) (:done-text acc)
                    (map? (:completed acc)) (or (extract-output-text (:completed acc)) "")
                    :else nil)]
         (if (some? text)
           (cond-> {:ok text :events (:events acc)}
             (:response-id acc) (assoc :response-id (:response-id acc))
             (:usage acc) (assoc :usage (:usage acc)))
           {:error {:no-output-text true :events (:events acc)}}))))))

(defn content-of
  "Decode an OpenAI Responses API reply — either SSE text (`stream: true`)
   or a JSON response body (`stream: false`) — into `{:ok text}` or `{:error …}`."
  ([body] (content-of body nil))
  ([body on-delta]
   (cond
     (map? body)
     (if-let [err (get body "error")]
       {:error err}
       (if-let [txt (extract-output-text body)]
         (cond-> {:ok txt}
           (get body "id") (assoc :response-id (get body "id"))
           (get body "usage") (assoc :usage (get body "usage")))
         {:error {:no-output-text body}}))

     (string? body)
     (let [trimmed (str/trim body)]
       (cond
         (= "" trimmed) {:error {:empty-body true}}
         (or (str/starts-with? trimmed "event:")
             (str/starts-with? trimmed "data:")
             (str/includes? trimmed "\ndata:"))
         (parse-sse body on-delta)
         :else
         (let [m (try (ec.data.json/decode trimmed) (catch _ nil))]
           (if (map? m)
             (content-of m on-delta)
             {:error {:unparseable-body (subs trimmed 0 (min 200 (count trimmed)))}}))))

     :else {:error {:invalid-body body}})))

;; ── Transport & credential resolution ───────────────────────────────────────

(defn- default-http-request [req]
  (ec.http/request req))

(defn- resolve-token [prov]
  (cond
    (:connection prov)
    (let [r (conn/access! (:connection prov))]
      (if (cred/good? r)
        {:ok (:access (cred/ok r)) :via :connection}
        {:error {:credential (:error r) :disposition (:disposition r)}}))

    (and (string? (:token prov)) (not (str/blank? (:token prov))))
    {:ok (:token prov) :via :token}

    (and (string? (:key prov)) (not (str/blank? (:key prov))))
    {:ok (:key prov) :via :key}

    :else
    (let [env-tok (or (when (:key-env prov) (ec.sys/env (:key-env prov)))
                      (ec.sys/env "OPENAI_ACCESS_TOKEN")
                      (ec.sys/env "OPENAI_API_KEY"))]
      (if (and (string? env-tok) (not (str/blank? env-tok)))
        {:ok env-tok :via :env}
        {:error {:missing-credential "Sign in with ChatGPT or provide :connection, :gateway, or :token"}}))))

(defn- direct-responses [prov payload opts]
  (let [req! (or (:request! opts) (:request! prov) default-http-request)
        on-delta (or (:on-delta opts) (:on-delta prov))
        url (str (str/replace (or (:base-url prov) DEFAULT-BASE-URL) #"/+$" "")
                 (or (:path prov) DEFAULT-PATH))
        timeout (or (:timeout-ms prov) 180000)
        send-once (fn [tok]
                    (req! {:method "POST"
                           :url url
                           :headers {"authorization" (str "Bearer " tok)
                                     "content-type" "application/json"
                                     "accept" (if (:stream payload) "text/event-stream" "application/json")}
                           :body (ec.data.json/encode payload)
                           :timeout-ms timeout}))
        tok-res (resolve-token prov)]
    (if (:error tok-res)
      tok-res
      (let [r1 (send-once (:ok tok-res))
            ;; On 401 with a managed credential.connection, force-renew once and retry.
            r (if (and (= 401 (:status r1)) (:connection prov))
                (let [renewed (conn/renew! (:connection prov))]
                  (if (cred/good? renewed)
                    (send-once (:access (cred/ok renewed)))
                    r1))
                r1)]
        (cond
          (and (int? (:status r)) (<= 200 (:status r) 299))
          (content-of (:body r) on-delta)
          (:error r)
          {:error {:transport (:error r) :status (:status r) :body (:body r)}}
          :else
          {:error {:status (:status r) :body (:body r)}})))))

(defn- managed-responses [prov payload opts]
  (let [on-delta (or (:on-delta opts) (:on-delta prov))
        reply (gateway/post (:gateway prov)
                            (or (:path prov) DEFAULT-PATH)
                            payload
                            (select-keys prov [:timeout-ms :account]))]
    (cond
      (:error reply) {:error {:transport (:error reply) :message (:message reply)}}
      (gateway/ok? reply) (content-of (:body reply) on-delta)
      :else {:error (select-keys reply [:status :body])})))

(defn- non-text-model? [id]
  (let [s (str/lower-case (str (or id "")))]
    (or (str/includes? s "embedding")
        (str/includes? s "whisper")
        (str/includes? s "tts")
        (str/includes? s "transcribe")
        (str/includes? s "moderation")
        (str/includes? s "dall-e")
        (str/includes? s "gpt-image")
        (str/includes? s "sora")
        (str/includes? s "realtime")
        (str/includes? s "audio")
        (str/includes? s "babbage")
        (str/includes? s "davinci"))))

(defn- model-rank [id]
  (let [s (str/lower-case (str (or id "")))]
    (cond
      (str/starts-with? s "gpt-6.3") 0
      (str/starts-with? s "gpt-6.2") 1
      (str/starts-with? s "gpt-6.1") 2
      (str/starts-with? s "gpt-6")   3
      (str/starts-with? s "gpt-5")   4
      (str/starts-with? s "o4")      5
      (str/starts-with? s "o3")      6
      (str/starts-with? s "gpt-4")   7
      :else 8)))

(defn parse-models
  "Decode a `GET /v1/models` JSON response into `{:ok [{:id ... :label ...} ...]}`.
   Handles BOTH ChatGPT plan-usage shape (`{\"models\":[{\"slug\" ... \"display_name\" ... \"visibility\":\"list\" \"priority\":1}]}`)
   and standard Platform API shape (`{\"data\":[{\"id\" ...}]}`)."
  [body]
  (let [m (cond (map? body) body
                (string? body) (try (ec.data.json/decode body) (catch _ nil))
                :else nil)
        rows (when (map? m) (or (get m "models") (get m "data")))]
    (if-not (sequential? rows)
      {:error {:invalid-models-body body}}
      (let [has-vis? (boolean (some #(and (map? %) (string? (get % "visibility"))) rows))
            usable (->> rows
                        (filter map?)
                        (filter (fn [r]
                                  (let [id (or (get r "slug") (get r "id"))
                                        vis (get r "visibility")
                                        api-ok (get r "supported_in_api")]
                                    (and (string? id)
                                         (not (non-text-model? id))
                                         (not= false api-ok)
                                         (or (not has-vis?) (nil? vis) (= vis "list"))))))
                        (sort-by (fn [r]
                                   (let [id (or (get r "slug") (get r "id"))
                                         prio (get r "priority")]
                                     [(if (number? prio) prio (+ 100 (model-rank id)))
                                      (- (or (get r "created") 0))
                                      id])))
                        (mapv (fn [r]
                                (let [id (or (get r "slug") (get r "id"))
                                      label (or (get r "display_name") id)]
                                  (cond-> {:id id :label label}
                                    (get r "description") (assoc :description (get r "description"))
                                    (number? (get r "priority")) (assoc :priority (get r "priority"))
                                    (get r "created") (assoc :created (get r "created"))
                                    (get r "owned_by") (assoc :owned-by (get r "owned_by")))))))]
        {:ok usable}))))

(defn list-models
  "Query `GET /v1/models` using the provider's ChatGPT OAuth credential
   (`:gateway`, `:connection`, or `:token`) to discover available models."
  ([] (list-models (provider) {}))
  ([prov] (list-models prov {}))
  ([prov opts]
   (let [p (provider prov)]
     (if (contains? p :gateway)
       (let [reply (gateway/get (:gateway p)
                                (or (:models-path p) DEFAULT-MODELS-PATH)
                                (select-keys p [:timeout-ms :account]))]
         (cond
           (:error reply) {:error {:transport (:error reply) :message (:message reply)}}
           (gateway/ok? reply) (parse-models (:body reply))
           :else {:error (select-keys reply [:status :body])}))
       (let [req! (or (:request! opts) (:request! p) default-http-request)
             url (str (str/replace (or (:base-url p) DEFAULT-BASE-URL) #"/+$" "")
                      (or (:models-path p) DEFAULT-MODELS-PATH))
             timeout (or (:timeout-ms p) 30000)
             send-once (fn [tok]
                         (req! {:method "GET"
                                :url url
                                :headers {"authorization" (str "Bearer " tok)
                                          "accept" "application/json"}
                                :timeout-ms timeout}))
             tok-res (resolve-token p)]
         (if (:error tok-res)
           tok-res
           (let [r1 (send-once (:ok tok-res))
                 r (if (and (= 401 (:status r1)) (:connection p))
                     (let [renewed (conn/renew! (:connection p))]
                       (if (cred/good? renewed)
                         (send-once (:access (cred/ok renewed)))
                         r1))
                     r1)]
             (if (and (int? (:status r)) (<= 200 (:status r) 299))
               (parse-models (:body r))
               {:error {:status (:status r) :body (:body r)}}))))))))

(defn chat
  "Send `messages` to OpenAI's Responses API using Sign in with ChatGPT
   (or an OpenAI API key). Returns `{:ok text ...}` or `{:error details}`."
  ([messages] (chat (provider) messages {}))
  ([prov messages] (chat prov messages {}))
  ([prov messages opts]
   (let [p (provider prov)
         payload (messages->responses-request p messages)]
     (if (contains? p :gateway)
       (managed-responses p payload opts)
       (direct-responses p payload opts)))))
