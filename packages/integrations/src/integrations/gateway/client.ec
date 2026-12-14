;; ec/api.ec — call any connected API from any Enchant program.
;;
;;   (require '[integrations.gateway.client :as api])
;;   (api/get :github "/user")
;;   ;=> {:status 200 :headers {…} :body {"login" "…" …} :outcome :accepted}
;;   (api/post :anthropic "/v1/messages" {:model "…" :max_tokens 64 :messages […]})
;;   (api/call :stripe {:method :post :path "/v1/customers" :body {"email" "…"} :encoding :form})
;;
;; The program never sees a token. It talks to the per-user broker
;; (`ec api serve`) over a Unix socket; the broker identifies it from the
;; kernel, checks its grant, adds the credential and makes the request.
;; A refusal comes back as data with the exact command that fixes it:
;;
;;   {:error :not-granted :message "not granted: run  ec api grant github script:/…/app.ec"}
(ns ^:native integrations.gateway.client
  (:refer-clojure :exclude [get])
  (:require [integrations.gateway.protocol :as wire]))

(defn- send-rpc [req timeout-ms]
  ;; ec.broker/rpc is native: the runtime adds which realm/program is asking.
  (let [sock (wire/sock-path)
        body (:body req)
        req (if (wire/raw-bytes? body) (-> req (dissoc :body) (assoc :body-b64 (ec.io.crypto/b64-encode body))) req)
        r (ec.broker/rpc sock req timeout-ms)]
    (if (= :broker-unavailable (:error r))
      (assoc r :message (str "no API broker at " sock ": start one with  ec api serve"
                             "  (or keep it running:  work serve ec-api -- ec api serve)"))
      (wire/unpack-body r))))

(defn call
  "One request to `service`. `req`: {:method :get :path \"/x\" :query {} :headers {}
   :body v :encoding :json|:form|:bytes :account \"default\" :timeout-ms n}.
   → {:status :headers :body :outcome} | {:error kw :message str}."
  [service req]
  (send-rpc (assoc req :op :call :service (name service) :method (name (or (:method req) :get)))
       (+ 5000 (min 120000 (or (:timeout-ms req) 30000)))))

(defn get [service path & [opts]] (call service (assoc opts :method :get :path path)))
(defn delete [service path & [opts]] (call service (assoc opts :method :delete :path path)))
(defn post [service path body & [opts]] (call service (assoc opts :method :post :path path :body body)))
(defn put [service path body & [opts]] (call service (assoc opts :method :put :path path :body body)))
(defn patch [service path body & [opts]] (call service (assoc opts :method :patch :path path :body body)))

(defn ok?
  "Whether a reply is a 2xx response."
  [r]
  (and (int? (:status r)) (<= 200 (:status r) 299)))

(defn call!
  "Like `call`, but returns the body of a 2xx reply and throws `ex-info`
   carrying the whole reply otherwise."
  [service req]
  (let [r (call service req)]
    (if (ok? r)
      (:body r)
      (throw (ex-info (or (:message r) (str (name service) " " (or (:status r) (:error r))))
                      (dissoc r :headers))))))

(defn whoami
  "How the broker identifies this program — the id a grant names."
  []
  (send-rpc {:op :whoami} 5000))

(defn services
  "The services this program has been granted."
  []
  (send-rpc {:op :services} 5000))

(defn read-scope
  "Ask the broker for the current caller and connection partition for a
   permitted operation. This opaque value carries no authority. Recheck on every hit."
  ([service path] (read-scope service :get path))
  ([service method path]
   (send-rpc {:op :read-scope :service (name service) :method (name method) :path path} 5000)))
