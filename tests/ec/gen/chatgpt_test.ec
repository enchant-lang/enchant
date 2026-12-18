(ns ec.gen.chatgpt-test
  (:require [clojure.string :as str]
            [credential :as cred]
            [credential.oauth2 :as oauth]
            [credential.flow :as flow]
            [credential.pending :as pending]
            [credential.store :as store]
            [credential.connection :as conn]
            [gateway :as broker]
            [gateway.enrollment.chatgpt :as enroll]
            [dev.connections :as connections]
            [gen.chatgpt :as chatgpt]
            [gen.chat :as chat]))

;; ── 1. OpenAI OAuth2 PKCE URL & public client body ──────────────────────────

(let [v (oauth/verifier)
      c (oauth/challenge v)
      u (oauth/auth-url {:client-id "oaiapp_enchant_demo"
                         :redirect-uri "http://127.0.0.1:4141/oauth/chatgpt/callback"
                         :scopes oauth/CHATGPT-PLAN-SCOPES
                         :challenge c
                         :state "st-123"
                         :auth-endpoint oauth/OPENAI-AUTH-ENDPOINT
                         :resource oauth/OPENAI-API-RESOURCE})]
  (assert (str/starts-with? u "https://auth.openai.com/api/accounts/authorize?"))
  (assert (str/includes? u "client_id=oaiapp_enchant_demo"))
  (assert (str/includes? u "code_challenge_method=S256"))
  (assert (str/includes? u "chatgpt.tokens.use.direct"))
  (assert (str/includes? u "resource=https%3A%2F%2Fapi.openai.com%2Fv1"))
  (assert (not (str/includes? u "access_type=offline")))
  (let [ex-body (oauth/form-encode
                  (oauth/exchange-body {:client-id "oaiapp_enchant_demo"
                                        :code "ac_1"
                                        :verifier v
                                        :redirect-uri "http://127.0.0.1:4141/oauth/chatgpt/callback"}))
        rf-body (oauth/form-encode
                  (oauth/refresh-body {:client-id "oaiapp_enchant_demo"
                                       :refresh-token "rt_1"}))]
    (assert (not (str/includes? ex-body "client_secret")))
    (assert (str/includes? ex-body "code_verifier="))
    (assert (not (str/includes? rf-body "client_secret")))
    (assert (str/includes? rf-body "grant_type=refresh_token"))))

;; ── 2. Web PKCE flow (public client, OpenAI token endpoint) ─────────────────

(let [p (pending/mem-pending :test.chatgpt.pending)
      cfg {:client-id "oaiapp_studio"
           :redirect "http://127.0.0.1:4141/oauth/chatgpt/callback"
           :firm "local"
           :principal "studio"}
      begun (chatgpt/begin-web cfg p)
      seen-url (atom nil)
      seen-body (atom nil)]
  (assert (:ok begun))
  (assert (str/starts-with? (get-in begun [:ok :url]) oauth/OPENAI-AUTH-ENDPOINT))
  (let [finished (chatgpt/finish-web!
                   cfg
                   {"state" (get-in begun [:ok :state]) "code" "code-xyz"}
                   p
                   (fn [url body]
                     (reset! seen-url url)
                     (reset! seen-body body)
                     {:status 200
                      :body (ec.data.json/encode
                              {"access_token" "at_initial"
                               "refresh_token" "rt_initial"
                               "expires_in" 3600
                               "scope" (str/join " " oauth/CHATGPT-PLAN-SCOPES)})}))]
    (assert (= oauth/OPENAI-TOKEN-ENDPOINT @seen-url))
    (assert (not (str/includes? @seen-body "client_secret")))
    (assert (= "at_initial" (get-in finished [:ok :access])))
    (assert (= "rt_initial" (get-in finished [:ok :refresh])))
    (assert (= oauth/OPENAI-TOKEN-ENDPOINT (get-in finished [:ok :token-endpoint])))))

;; ── 3. Sealed store + gateway enrollment + dev.connections + auto-refresh ───

(let [root (str "/tmp/enchant-chatgpt-test-" (ec.io.crypto/hex-encode (crypto/strong_rand_bytes 8) :lower))
      prev (ec.sys/env "ENCHANT_API_HOME")]
  (try
    (ec.sys/set-env! "ENCHANT_API_HOME" root)
    (broker/use-policy! nil)
    (let [ks (broker/keys!)
          route (get (:services (broker/services)) "chatgpt")]
      (assert (= "https://api.openai.com" (:upstream route)))
      (assert (= :oauth2 (:auth route)))
      (assert (enroll/register! ks "oaiapp_test_client"))
      (let [client (enroll/registered ks)]
        (assert (= "oaiapp_test_client" (:client-id client)))
        (assert (:public-client? client))
        (assert (enroll/complete! ks client
                  {:ok {:access "at_1"
                        :refresh "rt_1"
                        :token-type "Bearer"
                        :expires-at (+ (ec.core.time/system-time :millisecond) 3600000)
                        :scopes (set oauth/CHATGPT-PLAN-SCOPES)
                        :token-endpoint oauth/OPENAI-TOKEN-ENDPOINT}}))
        ;; Verify dev.connections lists chatgpt as saved
        (let [snap (connections/snapshot false "chatgpt" nil)
              row (connections/selected snap)]
          (assert (= "chatgpt" (:id row)))
          (assert (= "saved" (:status row)))
          (assert (connections/detail (assoc snap :detail true) row)))
        ;; Verify gateway resolves bearer header
        (assert (= "Bearer at_1"
                   (get-in (broker/credential-for ks route) [:headers "authorization"])))
        ;; Force expiry and verify credential.connection/access! refreshes against OpenAI endpoint
        ;; and writes back rotated refresh token
        (let [st (broker/credential-store ks)
              saved (store/-get st :connection "chatgpt")
              _ (store/-put st :connection "chatgpt" (assoc saved :expires-at 1))
              handle {:store st :service :connection :account-id "chatgpt" :client client}
              refresh-url (atom nil)
              refreshed (conn/access! handle
                          (fn [url body]
                            (reset! refresh-url url)
                            (assert (str/includes? body "refresh_token=rt_1"))
                            (assert (not (str/includes? body "client_secret")))
                            {:status 200
                             :body (ec.data.json/encode
                                     {"access_token" "at_2"
                                      "refresh_token" "rt_2"
                                      "expires_in" 3600
                                      "scope" (str/join " " oauth/CHATGPT-PLAN-SCOPES)})}))]
          (assert (= oauth/OPENAI-TOKEN-ENDPOINT @refresh-url))
          (assert (= "at_2" (get-in refreshed [:ok :access])))
          (assert (= "rt_2" (:refresh (store/-get st :connection "chatgpt")))))))
    (finally
      (when prev (ec.sys/set-env! "ENCHANT_API_HOME" prev))
      (try (ec.io.files/rm-rf root) (catch _ nil)))))

;; ── 3b. Zero-config dynamic_agent_client bootstrap & permanent oaiapp_ cache ─

(let [root (str "/tmp/enchant-chatgpt-dyn-" (ec.io.crypto/hex-encode (crypto/strong_rand_bytes 8) :lower))
      prev (ec.sys/env "ENCHANT_API_HOME")]
  (try
    (ec.sys/set-env! "ENCHANT_API_HOME" root)
    (broker/use-policy! nil)
    (let [ks (broker/keys!)
          p (pending/mem-pending :test.chatgpt.dynamic.pending)
          dyn (enroll/ensure-client! ks "Enchant Design")
          hid (:ext-agent-host-id dyn)]
      (assert (= oauth/OPENAI-DYNAMIC-CLIENT-ID (:client-id dyn)))
      (assert (:dynamic? dyn))
      (assert (str/starts-with? hid "urn:uuid:"))
      ;; Persistent host id stays identical across calls
      (assert (= hid (enroll/host-id! ks)))
      (let [cfg (enroll/configuration dyn {:redirect "http://127.0.0.1:4141/oauth/chatgpt/callback"
                                           :firm "local" :principal "design"})
            begun (chatgpt/begin-web cfg p)
            auth-u (get-in begun [:ok :url])
            exchanged-body (atom nil)]
        (assert (str/includes? auth-u "client_id=dynamic_agent_client"))
        (assert (str/includes? auth-u "agent_name_hint=Enchant+Design"))
        (assert (str/includes? auth-u "ext_agent_host_id=urn%3Auuid%3A"))
        ;; Callback carries newly issued permanent oaiapp_... client_id
        (let [fin (chatgpt/finish-web!
                    cfg
                    {"state" (get-in begun [:ok :state])
                     "code" "dyn-code-1"
                     "client_id" "oaiapp_minted_999"}
                    p
                    (fn [_url body]
                      (reset! exchanged-body body)
                      {:status 200
                       :body (ec.data.json/encode
                               {"access_token" "at_dyn"
                                "refresh_token" "rt_dyn"
                                "expires_in" 3600
                                "scope" (str/join " " oauth/CHATGPT-PLAN-SCOPES)})}))]
          ;; Token exchange MUST use newly minted oaiapp_..., NOT dynamic_agent_client
          (assert (str/includes? @exchanged-body "client_id=oaiapp_minted_999"))
          (assert (str/includes? @exchanged-body "resource=https%3A%2F%2Fapi.openai.com%2Fv1"))
          (assert (enroll/complete! ks dyn fin))
          ;; Permanent client ID is now cached; next ensure-client! reuses it (no longer dynamic)
          (let [next-client (enroll/ensure-client! ks "Enchant Design")]
            (assert (= "oaiapp_minted_999" (:client-id next-client)))
            (assert (not (:dynamic? next-client)))))))
    (finally
      (when prev (ec.sys/set-env! "ENCHANT_API_HOME" prev))
      (try (ec.io.files/rm-rf root) (catch _ nil)))))

;; ── 4. Responses API payload, SSE parsing, and gen.chat dispatch ────────────

(let [req (chatgpt/messages->responses-request
            {:model "gpt-5.4"}
            [{:role "system" :content "You emit Enchant UI."}
             {:role "user" :content "Build a counter"}])]
  (assert (= "gpt-5.4" (:model req)))
  (assert (= "You emit Enchant UI." (:instructions req)))
  (assert (= true (:stream req)))
  (assert (= false (:store req)))
  (assert (= [{:role "user" :content "Build a counter"}] (:input req))))

(let [sse (str "event: response.created\n"
               "data: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_1\"}}\n\n"
               "event: response.output_text.delta\n"
               "data: {\"type\":\"response.output_text.delta\",\"delta\":\"{:title \\\"Hi\\\"\"}\n\n"
               "event: response.output_text.delta\n"
               "data: {\"type\":\"response.output_text.delta\",\"delta\":\" :ok true}\"}\n\n"
               "event: response.completed\n"
               "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_1\",\"usage\":{\"total_tokens\":42}}}\n\n")
      chunks (atom [])
      parsed (chatgpt/content-of sse (fn [d] (swap! chunks conj d)))]
  (assert (= "{:title \"Hi\" :ok true}" (:ok parsed)))
  (assert (= "resp_1" (:response-id parsed)))
  (assert (= 42 (get-in parsed [:usage "total_tokens"])))
  (assert (= 2 (count @chunks))))

;; ── 5. Live /v1/models discovery & visibility/modality filtering ────────────

(let [models-json (ec.data.json/encode
                    {"data" [{"id" "text-embedding-3-large" "created" 1700000000}
                             {"id" "gpt-6.2-sol" "created" 1796000000 "visibility" "list"}
                             {"id" "gpt-6.3-astra" "created" 1797000000 "visibility" "list"}
                             {"id" "gpt-6-hidden-internal" "created" 1797100000 "visibility" "hide"}
                             {"id" "gpt-6.1-terra" "created" 1795000000 "visibility" "list"}]})
      res (chatgpt/list-models
            {:token "oauth_tok_demo"
             :request! (fn [r]
                         (assert (= "GET" (:method r)))
                         (assert (= "https://api.openai.com/v1/models" (:url r)))
                         {:status 200 :body models-json})})]
  (assert (= ["gpt-6.3-astra" "gpt-6.2-sol" "gpt-6.1-terra"]
             (mapv :id (:ok res)))))

;; Also verify ChatGPT plan-usage {"models": [{"slug" ... "display_name" ... "priority" ...}]} shape
(let [plan-models (ec.data.json/encode
                    {"models" [{"slug" "gpt-6.2-sol" "display_name" "GPT-6.2-Sol" "visibility" "list" "priority" 2 "supported_in_api" true}
                               {"slug" "gpt-6.3-astra" "display_name" "GPT-6.3-Astra" "visibility" "list" "priority" 1 "supported_in_api" true}
                               {"slug" "gpt-internal" "display_name" "Internal" "visibility" "hide" "priority" 0 "supported_in_api" true}]})
      res (chatgpt/parse-models plan-models)]
  (assert (= [{:id "gpt-6.3-astra" :label "GPT-6.3-Astra" :priority 1}
              {:id "gpt-6.2-sol" :label "GPT-6.2-Sol" :priority 2}]
             (:ok res))))

;; Dispatch through gen.chat/chat using a fake request! seam
(let [seen (atom nil)
      prov (merge chat/chatgpt
                  {:token "oauth_tok_demo"
                   :model "gpt-5.4"
                   :request! (fn [r]
                               (reset! seen r)
                               {:status 200
                                :body (str "data: {\"type\":\"response.output_text.delta\",\"delta\":\"hello from chatgpt\"}\n\n"
                                           "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r2\"}}\n\n")})})
      reply (chat/chat prov [{:role "system" :content "sys"} {:role "user" :content "ping"}])]
  (assert (= {:ok "hello from chatgpt" :events 2 :response-id "r2"} reply))
  (assert (= "https://api.openai.com/v1/responses" (:url @seen)))
  (assert (= "Bearer oauth_tok_demo" (get-in @seen [:headers "authorization"]))))
