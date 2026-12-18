;; ec/api/catalog.ec — what an API IS, as data.
;;
;; A service is a base URL plus the way a credential rides a request. Nothing
;; here holds a secret: the broker joins a service with the grant stored for
;; it (`credential.store`) at the moment of the call, so the spec can be
;; printed, diffed and shared.
;;
;;   :auth :bearer            Authorization: <token-type> <access>
;;   :auth {:header "x"}      x: <access>
;;   :auth {:query "key"}     ?key=<access>
;;   :auth :basic             Authorization: Basic base64(<access>)  ("user:pass")
;;   :auth :oauth2            connector/access! renews and writes back, then bearer
;;
;; A spec names its upstream with :upstream (:base is accepted too).
;;
;; Users add or override services in <home>/services.edn with the same shape.
(ns ^:native gateway.catalog)

(def builtin
  {"github"      {:upstream "https://api.github.com" :auth :bearer
                  :headers {"accept" "application/vnd.github+json"
                            "x-github-api-version" "2022-11-28"}
                  :doc "GitHub REST (personal access token)"}
   "gitlab"      {:upstream "https://gitlab.com/api/v4" :auth {:header "private-token"}
                  :doc "GitLab REST (personal access token)"}
   "anthropic"   {:upstream "https://api.anthropic.com" :auth {:header "x-api-key"}
                  :headers {"anthropic-version" "2023-06-01"}
                  :doc "Anthropic API (API key)"}
   "openai"      {:upstream "https://api.openai.com" :auth :bearer
                  :doc "OpenAI API (API key)"}
   "chatgpt"     {:upstream "https://api.openai.com" :auth :oauth2
                  :paths ["/v1/responses" "/v1/models"]
                  :doc "ChatGPT plan usage (Sign in with ChatGPT: `ec api login chatgpt`)"}
   "stripe"      {:upstream "https://api.stripe.com" :auth :bearer :encoding :form
                  :doc "Stripe API (secret key)"}
   "slack"       {:upstream "https://slack.com/api" :auth :bearer
                  :doc "Slack Web API (bot/user token)"}
   "cloudflare"  {:upstream "https://api.cloudflare.com/client/v4" :auth :bearer
                  :doc "Cloudflare API (API token)"}
   "huggingface" {:upstream "https://huggingface.co" :auth :bearer
                  :doc "Hugging Face Hub (access token)"}
   "google"      {:upstream "https://www.googleapis.com" :auth :oauth2
                  :doc "Google APIs (OAuth: `ec api login google`)"}
   "google-drive" {:upstream "https://www.googleapis.com" :auth :oauth2
                   :paths ["/drive/v3/"] :doc "Drive metadata (ec api login google-drive)"}
   "gmail" {:upstream "https://gmail.googleapis.com" :auth :oauth2
            :paths ["/gmail/v1/users/me/messages"] :doc "Mail metadata (ec api login gmail)"}
   "microsoft"   {:upstream "https://graph.microsoft.com" :auth :oauth2
                  :doc "Microsoft Graph (OAuth client)"}})

(defn- valid-name? [s]
  (and (string? s) (re-matches #"[a-z0-9][a-z0-9._-]{0,63}" s)))

(defn- valid-spec? [spec]
  (and (map? spec)
       (string? (or (:upstream spec) (:base spec)))
       (re-matches #"(https://[^/?#@\s]+|http://(127\.0\.0\.1|localhost)(:\d+)?)(/[^?#\s]*)?"
                   (or (:upstream spec) (:base spec)))
       (or (contains? #{:bearer :basic :oauth2} (:auth spec))
           (and (map? (:auth spec))
                (or (string? (:header (:auth spec))) (string? (:query (:auth spec))))))))

(defn merged
  "{:services {name spec} :invalid [name …]} — the built-in catalog with the
   user's `services.edn` laid over it. A user entry that is not a well-formed
   HTTPS spec is reported, never half-used: a credential must not ride to a
   base URL nobody can read off the file."
  [user]
  (reduce
    (fn [acc [k spec]]
      (let [n (name k)]
        (if (and (valid-name? n) (valid-spec? spec))
          (assoc-in acc [:services n] spec)
          (update acc :invalid conj n))))
    {:services builtin :invalid []}
    (seq (if (map? user) user {}))))
