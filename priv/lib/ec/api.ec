;; ec/api.ec — call any connected API from any Enchant program.
;;
;;   (require '[ec.api :as api])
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
(ns ec.api
  (:refer-clojure :exclude [get])
  (:require [ec.api.wire :as wire]))

(defn- rpc [req timeout-ms]
  (let [sock (wire/sock-path)
        fd (ec.unix/try-connect sock)]
    (if (nil? fd)
      {:error :broker-unavailable
       :message (str "no API broker at " sock ": start one with  ec api serve"
                     "  (or keep it running:  work serve ec-api -- ec api serve)")}
      (try
        (if (wire/write-value! fd req)
          (let [r (wire/read-value! fd timeout-ms)]
            (if (:error r) {:error (:error r)} (wire/unpack-body (:ok r))))
          {:error :broker-closed})
        (finally (ec.unix/close fd))))))

(defn call
  "One request to `service`. `req`: {:method :get :path \"/x\" :query {} :headers {}
   :body v :encoding :json|:form|:bytes :account \"default\" :timeout-ms n}.
   → {:status :headers :body :outcome} | {:error kw :message str}."
  [service req]
  (rpc (assoc req :op :call :service (name service) :method (name (or (:method req) :get)))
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
  (rpc {:op :whoami} 5000))

(defn services
  "The services this program has been granted."
  []
  (rpc {:op :services} 5000))
