(ns ec.api.settings-test
  (:require [enchant.broker.settings :as settings] [enchant.broker.station :as station]
            [enchant.broker :as broker] [ec.io.api.calendar :as cal] [bl.json :as json]
            [credential :as cred] [credential.store :as store] [credential.flow :as flow] [clojure.string :as str]))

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
    (ec.io.files/write file (json/encode {"installed" {"client_id" "test.apps.googleusercontent.com"
                                                 "client_secret" "fake" "token_uri" "https://ignored.example"}}))
    (assert (cal/register! ks file))
    (ec.io.files/rm file))
  (let [client (cal/registered ks) cfg (cal/configuration client) begun (flow/begin! cfg)]
    (assert (= "fake" (:client-secret client)))
    (assert (str/includes? (:url begun) "code_challenge="))
    (ec.system.process/spawn (fn [] (ec.http/request {:url (str (:redirect begun) "?state=" (:state cfg) "&code=test") :method "GET"})))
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
  (let [payload {"ok" [{"provider" "é"}]} f (station/frame payload)
        pieces (atom [(ec.data.bytes/part f 0 2) (ec.data.bytes/part f 2 (- (ec.data.bytes/size f) 2))])]
    (assert (= payload (station/receive! #(let [v (first @pieces)] (swap! pieces rest) v))))
    (assert (nil? (station/receive! #(ec.data.bytes/from-iolist [0 9 0 0])))))
  (finally (ec.io.files/rm-rf root)))
