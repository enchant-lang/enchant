(ns gen.chat
  (:require [bl.json :as json] [gateway.client :as gateway] [gen.chatgpt :as chatgpt-api]))

(def deepseek
  "DeepSeek's OpenAI-compatible endpoint. The first impl."
  {:provider :deepseek
   :base-url "https://api.deepseek.com"
   :model    "deepseek-flash"
   :key-env  "DEEPSEEK_API_KEY"})

(def chatgpt
  "Sign in with ChatGPT provider using OpenAI's Responses API (`stream: true`, `store: false`).
   Pair with `:gateway \"chatgpt\"`, `:connection conn`, or `:token access-token`."
  (chatgpt-api/provider))

(defn- ensure-apps []
  (Application/ensure_all_started :ssl)
  (Application/ensure_all_started :inets))

(defn- encode [v]
  (json/encode v))

(defn content-of
  "The assistant's text out of a chat-completions body.

   A reply cut off by the token budget before it said anything is NOT an
   empty answer: reasoning models (deepseek-flash) spend `max_tokens` on
   their hidden reasoning first, and a long context can exhaust it with no
   content at all. That comes back as {:error {:truncated usage}}, so a
   caller can raise the budget instead of acting on a silent \"\"."
  [body]
  (let [d  (if (map? body) body (json/decode body))
        cs (Map/get d "choices")]
    (if (or (nil? cs) (= :null cs) (empty? cs))
      {:error {:no-choices body}}
      (let [choice (first cs)
            msg (Map/get choice "message")
            text (Map/get msg "content")
            text (if (or (nil? text) (= :null text)) "" text)]
        (if (and (= "length" (Map/get choice "finish_reason")) (= "" (String/trim text)))
          {:error {:truncated (Map/get d "usage")}}
          {:ok text})))))

(defn- direct-chat [provider request]
  (ensure-apps)
  (let [key     (or (:key provider) (System/get_env (:key-env provider)))
        payload (encode request)
        url     (String/to_charlist (str (:base-url provider) "/chat/completions"))
        headers (list (tuple (String/to_charlist "authorization")
                             (String/to_charlist (str "Bearer " key))))
        r       (httpc/request :post (tuple url headers (String/to_charlist "application/json") payload)
                               (list (tuple :timeout (get provider :timeout-ms 180000)))
                               (list (tuple :body_format :binary)))]
    (if (= :ok (ec.core.collections.tuple/element-at-1 1 r))
      (let [resp   (ec.core.collections.tuple/element-at-1 2 r)
            status (ec.core.collections.tuple/element-at-1 2 (ec.core.collections.tuple/element-at-1 1 resp))
            body   (ec.core.collections.tuple/element-at-1 3 resp)]
        (if (= 200 status)
          (content-of body)
          {:error {:status status :body body}}))
      {:error {:transport (ec.core.collections.tuple/element-at-1 2 r)}})))

(defn- managed-chat [provider request]
  (let [reply (gateway/post (:gateway provider)
                            (or (:path provider) "/v1/chat/completions")
                            request (select-keys provider [:timeout-ms :account]))]
    (cond
      (:error reply) {:error {:transport (:error reply) :message (:message reply)}}
      (gateway/ok? reply) (content-of (:body reply))
      :else {:error (select-keys reply [:status :body])})))

(defn chat
  "Request an OpenAI-compatible completion (or OpenAI Responses API when
   `:api :responses` or `:provider :chatgpt` is set). Set :gateway to the
   service name to use ec api serve and its grants. :path defaults to
   /v1/chat/completions (or /v1/responses for ChatGPT). Direct providers use
   :base-url and :key/:token/:connection or :key-env. Returns {:ok text} or
   {:error details}."
  ([messages] (chat deepseek messages))
  ([provider messages]
   (if (or (= :responses (:api provider)) (= :chatgpt (:provider provider)))
     (chatgpt-api/chat provider messages)
     (let [request {:model (:model provider) :messages messages}
           request (if (:max-tokens provider) (assoc request :max_tokens (:max-tokens provider)) request)
           request (if (:stop provider) (assoc request :stop (to-list (:stop provider))) request)]
       (if (contains? provider :gateway)
         (managed-chat provider request)
         (direct-chat provider request))))))
