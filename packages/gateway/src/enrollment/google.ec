(ns ^:native gateway.enrollment.google
  "One local desktop registration, independent consent and account lifetimes."
  (:require [bl.json :as json] [credential.store :as store]
            [credential.flow :as flow] [gateway :as broker]
            [gateway.catalog :as catalog]))

(def profiles
  {"google" {:title "Google Calendar" :purpose "Calendar availability"
             :scope "https://www.googleapis.com/auth/calendar.freebusy"}
   "google-drive" {:title "Google Drive" :purpose "Read file metadata"
                   :scope "https://www.googleapis.com/auth/drive.metadata.readonly"}
   "gmail" {:title "Gmail" :purpose "Read mail metadata"
            :scope "https://www.googleapis.com/auth/gmail.metadata"}})

(defn desktop-client [document]
  (let [app (get document "installed")
        id (get app "client_id") secret (get app "client_secret")]
    (when (and (string? id) (re-matches #"[A-Za-z0-9-]+\.apps\.googleusercontent\.com" id)
               (string? secret) (re-matches #"[A-Za-z0-9_-]+" secret))
      {:client-id id :client-secret secret})))

(defn register! [ks path]
  (try
    (when-let [client (desktop-client (json/decode (str (ec.io.files/read path))))]
      (store/-put (broker/credential-store ks) :registration "google" client)
      true)
    (catch e false)))

(defn registered [ks]
  (store/-get (broker/credential-store ks) :registration "google"))

(defn configuration [service client]
  (let [scope (get-in profiles [service :scope])]
    (when-not scope (throw (ex-info "Unknown Google profile" {})))
    (assoc client :redirect "http://127.0.0.1:0/callback" :scopes [scope]
                  :state (ec.io.crypto/hex-encode (crypto/strong_rand_bytes 24) :lower))))

(defn complete! [ks service client result]
  (let [grant (:ok result) scope (get-in profiles [service :scope])
        origin (get-in catalog/builtin [service :upstream])]
    (when (and scope origin (seq (:access grant)) (seq (:refresh grant))
               (= #{scope} (set (:scopes grant))))
      (broker/connect-oauth! ks service
        (assoc (select-keys grant [:access :refresh :token-type :expires-at :scopes])
               :origin origin) client)
      true)))

(defn login! [ks service]
  (try
    (if-let [client (registered ks)]
      (let [cfg (configuration service client) begun (flow/begin! cfg)
            opened (try (= 0 (second (ec.sys/cmd "xdg-open" [(:url begun)] {})))
                        (catch e false))]
        (if opened
          (if (complete! ks service client (flow/finish! cfg begun)) :saved :incomplete)
          (do (gen_tcp/close (:lsock begun)) :browser-unavailable)))
      :unregistered)
    (catch e :incomplete)))
