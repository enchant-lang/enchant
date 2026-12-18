(ns ^:native gateway.enrollment.chatgpt
  "Sign in with ChatGPT (OpenAI OIDC + OAuth 2.0 PKCE + dynamic agent client).

   Supports BOTH:
     1. Zero-config dynamic registration (`client_id=dynamic_agent_client`,
        `agent_name_hint`, persistent `ext_agent_host_id`) for local/open-source
        apps — OpenAI mints a permanent `oaiapp_...` client ID on first sign-in,
        which is cached automatically in the sealed `credential.store`.
     2. Pre-registered OAuth apps (`OPENAI_OAUTH_CLIENT_ID` or `register!`)."
  (:require [clojure.string :as str]
            [bl.json :as json]
            [credential.oauth2 :as oauth]
            [credential.store :as store]
            [credential.flow :as flow]
            [gateway :as broker]
            [gateway.catalog :as catalog]))

(def REQUIRED-SCOPE "chatgpt.tokens.use.direct")
(def DEFAULT-APP-NAME "Enchant")

(def profile
  {:service "chatgpt"
   :title "ChatGPT"
   :purpose "Use your ChatGPT plan models via OpenAI Responses API"
   :auth-endpoint oauth/OPENAI-AUTH-ENDPOINT
   :token-endpoint oauth/OPENAI-TOKEN-ENDPOINT
   :resource oauth/OPENAI-API-RESOURCE
   :scopes oauth/CHATGPT-PLAN-SCOPES})

(defn- uuid-v4 []
  (let [hex (ec.io.crypto/hex-encode (crypto/strong_rand_bytes 16) :lower)]
    (str (subs hex 0 8) "-" (subs hex 8 12) "-4" (subs hex 13 16) "-a" (subs hex 17 20) "-" (subs hex 20 32))))

(defn host-id!
  "Return a stable, persistent `ext_agent_host_id` (`urn:uuid:...`) for this
   host, creating and sealing one on first use."
  [ks]
  (let [st (broker/credential-store ks)
        existing (try (store/-get st :registration "chatgpt-host-id") (catch _ nil))]
    (if (and (map? existing) (string? (:host-id existing)) (seq (:host-id existing)))
      (:host-id existing)
      (let [hid (str "urn:uuid:" (uuid-v4))]
        (store/-put st :registration "chatgpt-host-id" {:host-id hid})
        hid))))

(defn client-from-document
  "Extract a ChatGPT OAuth client registration from a map or JSON object.
   Supports public PKCE clients (`client_id` only) and confidential clients
   (`client_id` + optional `client_secret`)."
  [doc]
  (let [app (or (get doc "oauth") (get doc "installed") (get doc "web") doc)
        id (or (get app "client_id") (:client-id app))
        secret (or (get app "client_secret") (:client-secret app))
        redirect (or (get app "redirect_uri") (:redirect app))]
    (when (and (string? id) (re-matches #"[A-Za-z0-9._-]{6,128}" id)
               (not= id oauth/OPENAI-DYNAMIC-CLIENT-ID)
               (or (nil? secret) (= "" secret)
                   (and (string? secret) (re-matches #"[A-Za-z0-9._-]{6,256}" secret))))
      (cond-> {:client-id id
               :token-endpoint oauth/OPENAI-TOKEN-ENDPOINT
               :public-client? (or (nil? secret) (= "" secret))}
        (and (string? secret) (not= "" secret)) (assoc :client-secret secret)
        (and (string? redirect) (not= "" redirect)) (assoc :redirect redirect)))))

(defn register!
  "Save a permanent ChatGPT OAuth client registration (`oaiapp_...`) into the
   sealed credential store. Refuses the bootstrap placeholder `dynamic_agent_client`."
  [ks source]
  (try
    (let [client (cond
                   (map? source) (client-from-document source)
                   (and (string? source) (ec.io.files/exists? source))
                   (client-from-document (json/decode (str (ec.io.files/read source))))
                   (string? source) (client-from-document {"client_id" (str/trim source)})
                   :else nil)]
      (when client
        (store/-put (broker/credential-store ks) :registration "chatgpt" client)
        true))
    (catch _ false)))

(defn registered
  "Return the permanently registered ChatGPT OAuth client (`oaiapp_...`), if any."
  [ks]
  (or (store/-get (broker/credential-store ks) :registration "chatgpt")
      (when-let [id (ec.sys/env "OPENAI_OAUTH_CLIENT_ID")]
        (when-not (str/blank? id)
          (client-from-document
            {"client_id" id
             "client_secret" (ec.sys/env "OPENAI_OAUTH_CLIENT_SECRET")
             "redirect_uri" (ec.sys/env "OPENAI_OAUTH_REDIRECT_URI")})))))

(defn ensure-client!
  "Return the permanently registered client if present, OR a zero-config
   `dynamic_agent_client` bootstrap client with a persistent `ext_agent_host_id`."
  ([ks] (ensure-client! ks DEFAULT-APP-NAME))
  ([ks app-name]
   (or (registered ks)
       {:client-id oauth/OPENAI-DYNAMIC-CLIENT-ID
        :dynamic? true
        :agent-name-hint (or app-name DEFAULT-APP-NAME)
        :ext-agent-host-id (host-id! ks)
        :token-endpoint oauth/OPENAI-TOKEN-ENDPOINT
        :public-client? true})))

(defn configuration
  "Build a `credential.flow` configuration for Sign in with ChatGPT.
   Works for both loopback (`flow/begin!`) and web (`flow/begin-web`) flows,
   and automatically includes `agent_name_hint` + `ext_agent_host_id` when
   bootstrapping via `dynamic_agent_client`."
  ([client] (configuration client {}))
  ([client opts]
   (let [redirect (or (:redirect opts) (:redirect client) "http://127.0.0.1:0/oauth/chatgpt/callback")
         dynamic? (= (:client-id client) oauth/OPENAI-DYNAMIC-CLIENT-ID)
         public? (if (contains? opts :public-client?)
                   (:public-client? opts)
                   (or (:public-client? client) (str/blank? (str (:client-secret client)))))]
     (merge
       (cond-> {:client-id (:client-id client)
                :redirect redirect
                :scopes (or (:scopes opts) (:scopes profile))
                :auth-endpoint (or (:auth-endpoint opts) (:auth-endpoint profile))
                :token-endpoint (or (:token-endpoint opts) (:token-endpoint profile))
                :resource (or (:resource opts) (:resource profile))
                :public-client? public?
                :state (or (:state opts) (oauth/state))}
         (and dynamic? (or (:agent-name-hint opts) (:agent-name-hint client)))
         (assoc :agent-name-hint (or (:agent-name-hint opts) (:agent-name-hint client)))
         (or (:ext-agent-host-id opts) (:ext-agent-host-id client))
         (assoc :ext-agent-host-id (or (:ext-agent-host-id opts) (:ext-agent-host-id client)))
         (and (string? (:client-secret client)) (not= "" (:client-secret client)))
         (assoc :client-secret (:client-secret client)))
       (select-keys opts [:port :firm :principal :ttl-ms :login-hint :nonce :prompt])))))

(defn- issued-client-id [client grant claims]
  (let [aud (get claims "aud")
        aud-id (cond (string? aud) aud (sequential? aud) (first aud) :else nil)
        candidates [(:client-id grant) aud-id (:client-id client)]]
    (some (fn [c]
            (when (and (string? c) (not= "" c) (not= c oauth/OPENAI-DYNAMIC-CLIENT-ID))
              c))
          candidates)))

(defn complete!
  "Verify and persist a completed Sign in with ChatGPT token exchange into the
   gateway's sealed credential store (`broker/connect-oauth!`).
   Automatically caches any newly minted `oaiapp_...` client ID from dynamic
   registration so refreshes and future logins never re-register."
  [ks client result]
  (let [grant (:ok result)
        origin (get-in catalog/builtin ["chatgpt" :upstream])
        scopes (set (:scopes grant))
        claims (oauth/id-claims (:id-token grant))
        perm-cid (issued-client-id client grant claims)]
    (when (and origin (seq (:access grant)) (seq (:refresh grant))
               (or (empty? scopes) (contains? scopes REQUIRED-SCOPE)))
      (let [final-cid (or perm-cid (:client-id client))
            saved (cond-> (select-keys grant [:access :refresh :token-type :expires-at :scopes])
                    true (assoc :origin origin
                                :client-id final-cid
                                :token-endpoint (or (:token-endpoint grant) oauth/OPENAI-TOKEN-ENDPOINT))
                    (get claims "sub") (assoc :subject (get claims "sub"))
                    (get claims "email") (assoc :label (get claims "email")))
            stored-client (cond-> {:client-id final-cid
                                   :public-client? (boolean (:public-client? client))
                                   :token-endpoint (or (:token-endpoint client) oauth/OPENAI-TOKEN-ENDPOINT)}
                            (and (string? (:client-secret client)) (not= "" (:client-secret client)))
                            (assoc :client-secret (:client-secret client)))]
        ;; Persist permanent dynamically-issued oaiapp_... client ID for reuse
        (when (and perm-cid (nil? (registered ks)))
          (register! ks stored-client))
        (broker/connect-oauth! ks "chatgpt" saved stored-client)
        true))))

(defn login!
  "Run the zero-config local loopback Sign in with ChatGPT PKCE flow."
  ([ks] (login! ks DEFAULT-APP-NAME))
  ([ks app-name]
   (try
     (let [client (ensure-client! ks app-name)
           cfg (configuration client)
           begun (flow/begin! cfg)
           opened (try (= 0 (second (ec.sys/cmd "xdg-open" [(:url begun)] {})))
                       (catch _ false))]
       (if opened
         (if (complete! ks client (flow/finish! cfg begun)) :saved :incomplete)
         (do (gen_tcp/close (:lsock begun)) :browser-unavailable)))
     (catch _ :incomplete))))
