(ns api.scope-release-test
  (:require [gateway :as broker] [gateway.audit :as audit] [ec.io.http :as http]
            [dev.verify.model :as model]))

;; The real scope function binds the grant issuance, route and connection
;; incarnation. Renewing the same OAuth connection keeps that identity.
(defn release-law [[method change]]
  (let [ks {:store (ec.io.crypto/sha256 "fixture")}
        ident {:uid 1 :program "fixture" :ids ["fixture"]}
        request {:service "calendar" :path "/items" :method method}
        policy (atom {:routes {"calendar" {:upstream "https://example.test"}}})
        grant (atom {:by :grant :grant "schedule" :issuance 1})
        account (atom {:connection "desk" :connection-id "one" :oauth-scopes ["calendar"]})
        sent (atom 0)]
    (with-redefs [broker/current-policy (fn [] @policy)
                  broker/permit (fn [& _] @grant)
                  broker/credential-for (fn [& _] @account)
                  broker/own-secrets (fn [_] [])
                  audit/emit! (fn [_] nil)
                  http/request!
                  (fn [_]
                    (swap! sent inc)
                    (case change
                      :stable nil
                      :renew (swap! account assoc :headers {"fixture" "refreshed"})
                      :revoke (reset! grant nil)
                      :reissue (swap! grant assoc :issuance 2)
                      :reroute (swap! policy assoc-in [:routes "calendar" :upstream] "https://other.test")
                      :remove (reset! policy {})
                      :disconnect (reset! account {:error :not-connected})
                      :replace (swap! account assoc :connection-id "two")
                      :narrow (swap! account assoc :oauth-scopes []))
                    {:status 200 :headers {"fixture" "response"} :body "private" :outcome :accepted})]
      (let [scope (:scope (broker/handle-edn ks ident (assoc request :op :read-scope)))
            response (broker/call ks ident (assoc request :expected-scope scope :path "/items?page=two"))]
        (and (string? scope) (= 1 @sent)
             (if (contains? #{:stable :renew} change)
               (= [200 "private"] [(:status response) (:body response)])
               (= {:error :connection-changed :outcome :uncertain} response)))))))

(let [cases (vec (for [method ["get" "post"]
                       change [:stable :renew :revoke :reissue :reroute :remove :disconnect :replace :narrow]]
                   [method change]))
      result (model/forall (model/gen-elements cases) release-law {})]
  (assert (= [:proven-bounded 18] [(:modality result) (:tried result)])))
