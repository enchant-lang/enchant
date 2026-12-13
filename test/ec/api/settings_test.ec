(ns ec.api.settings-test
  (:require [enchant.broker.settings :as settings] [enchant.broker.station :as station]
            [enchant.broker :as broker] [ec.io.api.calendar :as cal] [ec.io.api.google :as google] [bl.json :as json]
            [connector :as connector] [credential :as cred] [credential.store :as store] [credential.flow :as flow] [clojure.string :as str]))

(def root (str "/tmp/enchant-settings-" (ec.io.crypto/hex-encode (crypto/strong_rand_bytes 12) :lower)))
(ec.sys/set-env! "ENCHANT_API_HOME" root)
(broker/use-policy! nil)
(def ks (broker/keys!))
(defn route [id] (get (:services (broker/services)) id))
(defn state [] (settings/snapshot false "github" nil))
(defn act [s op] (settings/event (settings/event s [:vault :ask op]) [:vault :apply op]))

(try
  (assert (= "absent" (:status (settings/selected (state)))))
  (assert (settings/view (state)))
  (assert (not (broker/add-bearer-service! "api.example.test/path")))
  (assert (broker/add-bearer-service! "api.example.test"))
  (assert (not (broker/add-bearer-service! "api.example.test")))
  (assert (= "https://api.example.test" (:upstream (route "api.example.test"))))
  (settings/save-key! (state) (settings/selected (state)) "bad\nkey")
  (assert (empty? (broker/connected ks)))
  (settings/save-key! (state) (settings/selected (state)) "fixture-secret")
  (assert (= "Bearer fixture-secret" (get-in (broker/credential-for ks (route "github")) [:headers "authorization"])))
  (assert (:error (broker/credential-for ks (assoc (route "github") :upstream "https://other.example"))))
  (assert (empty? (broker/own-secrets (assoc ks :vault-resolver station/material))))
  (let [[gemini calendar] (settings/station-rows [{:id "google"} {:id "google-calendar"}]
                             [{:id "g" :program "daybook" :service "google" :token "hidden"}])]
    (assert (empty? (:grants gemini)))
    (assert (= [{:id "g" :program "daybook"}] (:grants calendar))))
  (let [g (broker/grant! ks "fixture" "github" ["get"]) s (state)]
    (assert (= "saved" (:status (settings/selected s))))
    (assert (not (str/includes? (pr-str s) (:token g))))
    (assert (not (str/includes? (pr-str s) "fixture-secret")))
    (assert (= s (settings/event s [:vault :apply :remove])))
    (assert (= "absent" (:status (settings/selected (act s :remove)))))
    (assert (empty? (broker/grants)))
    (assert (:error (broker/credential-for ks (route "github")))))
  (let [file (str root "/desktop.json")]
    (assert (not (cal/desktop-client {"web" {}})))
    (ec.io.fs/write file (json/encode {"installed" {"client_id" "test.apps.googleusercontent.com"
                                                 "client_secret" "fake" "token_uri" "https://ignored.example"}}))
    (assert (cal/register! ks file))
    (ec.io.fs/rm file))
  (let [client (cal/registered ks) cfg (cal/configuration client) begun (flow/begin! cfg)]
    (assert (= "fake" (:client-secret client)))
    (assert (str/includes? (:url begun) "code_challenge="))
    (ec.runtime.process/spawn (fn [] (ec.http/request {:url (str (:redirect begun) "?state=" (:state cfg) "&code=test") :method "GET"})))
    (let [result (flow/finish! cfg begun
                   (fn [url body]
                     (assert (str/includes? body "code_verifier="))
                     {:status 200 :body (json/encode {"access_token" "access-fixture" "refresh_token" "refresh-fixture"
                                         "expires_in" 3600 "scope" cal/scope "id_token" "discard"})}))]
      (assert (not (cal/complete! ks client (assoc-in result [:ok :scopes] #{"wrong"}))))
      (assert (cal/complete! ks client result))
      (let [saved (store/-get (broker/credential-store ks) :connection "google")]
        (assert (= "refresh-fixture" (:refresh saved)))
        (let [renewed (:ok (cred/refresh! saved client
                             (fn [url body] {:status 200 :body (json/encode {"access_token" "next" "expires_in" 3600})})))]
          (assert (= "next" (:access renewed)))
          (assert (= "https://www.googleapis.com" (:origin renewed)))
          (assert (= "refresh-fixture" (:refresh renewed))))
        (assert (not (:raw saved)))
        (assert (not (:id-token saved))))
      (assert (= "Bearer access-fixture" (get-in (broker/credential-for ks (route "google")) [:headers "authorization"])))))
  (doseq [service ["google-drive" "gmail"]]
    (let [client (cal/registered ks) cfg (google/configuration service client)
          grant {:access "metadata-fixture" :refresh "metadata-refresh" :scopes (:scopes cfg)}
          screen (fn [] (settings/snapshot false service nil))]
      (assert (= service (:id (settings/selected (screen)))))
      (assert (not (google/complete! ks service client {:ok (assoc grant :scopes [cal/scope])})))
      (assert (google/complete! ks service client {:ok grant}))
      (assert (= "saved" (:status (settings/selected (screen)))))
      (assert (= "Bearer metadata-fixture"
                 (get-in (broker/credential-for ks (route service)) [:headers "authorization"])))
      (assert (settings/detail (assoc (screen) :detail true) (settings/selected (screen))))
      (assert (= "absent" (:status (settings/selected (act (screen) :remove)))))
      (assert (store/-get (broker/credential-store ks) :connection "google"))))
  ;; Resolve the Calendar OAuth fixture with the same signed program grant
  ;; that Settings displays. No provider request is needed for this check.
  (let [program "fixture-calendar"
        caller {:program program :ids [program] :uid 1000}
        ask (fn [] (broker/handle-edn ks caller
                     {:op :read-scope :service "google" :method "post" :path "/calendar/v3/freeBusy"}))
        google (fn [] (settings/snapshot false "google" nil))]
    (assert (= :not-granted (:error (ask))))
    (let [g (broker/grant! ks program "google" ["post"])
          first-scope (:scope (ask))
          screen (google)]
      (assert (and (string? first-scope) (seq first-scope)))
      (assert (= [(:id g)] (mapv :id (:grants (settings/selected screen)))))
      (assert (not (str/includes? (pr-str screen) "access-fixture")))
      (let [st (broker/credential-store ks)
            g (store/-get st :connection "google")
            c {:store st :service :connection :account-id "google" :client (cal/registered ks)
               :expected-id (:connection-id g)}
            calls (atom 0) outcomes (atom [])
            token (fn [scope] {:status 200 :body (json/encode {"access_token" "rotated"
                                                               "scope" scope "expires_in" 3600})})
            refresh (fn [_ _] (swap! calls inc) (ec.runtime.process/sleep 30) (token cal/scope))
            expire (fn [] (store/-put st :connection "google"
                              (assoc (store/-get st :connection "google") :expires-at 1)))]
        (expire)
        (doseq [_ (range 4)]
          (ec.runtime.process/spawn
            (fn [] (let [reply (connector/access! c refresh)]
                     (swap! outcomes conj (get-in reply [:ok :access]))))))
        (loop [n 0]
          (when (and (< (count @outcomes) 4) (< n 500))
            (ec.runtime.process/sleep 10) (recur (inc n))))
        (assert (= 1 @calls))
        (assert (= ["rotated" "rotated" "rotated" "rotated"] @outcomes))
        (assert (= first-scope (:scope (ask))))
        (expire)
        (assert (:ok (connector/access! c (fn [_ _] (token "different-scope")))))
        (assert (not= first-scope (:scope (ask))))
        (expire)
        (assert (= :stale-grant
                   (:error (connector/access! c (fn [_ _]
                              (broker/disconnect! ks "google") (token cal/scope))))))
        (assert (nil? (store/-get st :connection "google")))
        (broker/connect-oauth! ks "google" g (:client c))
        (assert (= :stale-grant (:error (connector/access! c refresh)))))
      (settings/event screen [:vault :revoke (:id g)])
      (assert (= :not-granted (:error (ask))))
      (broker/grant! ks program "google" ["post"])
      (let [second-scope (:scope (ask))]
        (assert (and (string? second-scope) (not= first-scope second-scope))))
      (assert (= "absent" (:status (settings/selected (act (google) :remove)))))
      (assert (= :not-granted (:error (ask))))
      (assert (nil? (store/-get (broker/credential-store ks) :connection "google")))))
  (let [payload {"ok" [{"provider" "é"}]} f (station/frame payload)
        pieces (atom [(ec.data.bytes/part f 0 2) (ec.data.bytes/part f 2 (- (ec.data.bytes/size f) 2))])]
    (assert (= payload (station/receive! #(let [v (first @pieces)] (swap! pieces rest) v))))
    (assert (nil? (station/receive! #(ec.data.bytes/from-iolist [0 9 0 0])))))
  (finally (ec.io.fs/rm-rf root)))
