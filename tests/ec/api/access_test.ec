(ns ec.api.access-test
  (:require [integrations.preview :as a] [dev.connections.demo :as demo]
            [datom :as d] [integrations.sync.observation :as obs]
            [veritas :as v] [veritas.model :as vm]))

(def f (demo/fixture :personal (first demo/examples)))
(def h (:host f))
(def req (:request f))
(def p (a/prepare h req))
(def ledger (a/open-ledger))
(defn ticket [plan] (:expected (a/view (d/db ledger) plan)))
(defn act [plan role action] (a/apply! ledger plan (ticket plan) role action))
(defn call [executor] (a/run! ledger h req (ticket p) executor 100))
(def sent (atom 0))
(defn fake [request] (swap! sent inc) (demo/answer request))

;; Enumeration drives the form, request checks and fake response.
(doseq [example (take 2 demo/examples)
        mode [:personal :managed]]
  (let [scenario (demo/fixture mode example)]
    (doseq [resource (:resources scenario)]
      (let [request (assoc (:request scenario) :resource resource)
            plan (a/prepare (:host scenario) request)]
        (assert (a/accepts? (get-in plan [:spec :result]) (demo/answer request)))))))

(assert (nil? (a/choices (v/int-of 1 65))))
(assert (nil? (a/choices (v/string-of "" 0 30))))
(doseq [k [:role :url :app :principal :credential :headers :grant :mode]]
  (assert (= {:error :invalid-request} (a/prepare h (assoc req k "extra")))))
(assert (= {:error :missing-operation :action :request-provider}
           (a/prepare h (assoc req :operation "weather.forecast"))))
(assert (= :invalid-resource (:error (a/prepare h (assoc req :resource "other")))))
(assert (= :missing-account (:error (a/prepare h (assoc req :account "missing")))))
(assert (= :unsupported-contract (:error (a/prepare (assoc-in h [:catalog "calendar.free" :effect] :write) req))))
(assert (= :forbidden (:error (call fake))))
(assert (= 0 @sent))

(assert (= {:status :needs-consent :action :open-settings} (a/need (d/db ledger) h req)))
(def prior (ticket p))
(assert (= :once (:status (act p :owner :once))))
(assert (= {:status :ready} (a/need (d/db ledger) h req)))
(assert (= :needs-account (:status (a/need (d/db ledger) (assoc-in h [:accounts "Sam" :connected?] false) req))))
(def basis (d/basis-t (d/db ledger)))
(assert (= :stale-view (:error (a/apply! ledger p prior :owner :allow))))
(assert (= :forbidden (:error (act p :app :allow))))
(assert (= {:ok "Free from 2 to 3 pm" :revision 2} (call fake)))
(assert (= :forbidden (:error (call fake))))
(assert (= 1 @sent))
(assert (= :once (:status (a/current (d/as-of (d/db ledger) basis) p))))
(assert (= :spent (:status (a/current (d/db ledger) p))))
(defn observation [plan rev t]
  (obs/latest (d/db ledger) (a/context plan rev) ["calendar.free" "My calendar"] t))
(assert (false? (:observation/fresh? (observation p 2 99))))
(assert (:observation/fresh? (observation p 2 100)))
(assert (:observation/fresh? (observation p 2 159)))
(assert (false? (:observation/fresh? (observation p 2 160))))
(assert (nil? (observation p 3 100)))

(act p :owner :review)
(act p :owner :allow)
(doseq [other [(a/prepare (assoc h :app "Other") req)
               (a/prepare (assoc h :user "Else") req)
               (a/prepare (assoc h :space "Elsewhere") req)
               (a/prepare (assoc h :mode :managed) req)
               (a/prepare (assoc-in h [:catalog "calendar.free" :revision] "2") req)
               (a/prepare (assoc-in h [:accounts "Sam" :generation] 2) req)
               (a/prepare (assoc-in h [:accounts "Second"] (get-in h [:accounts "Sam"]))
                          (assoc req :account "Second"))
               (a/prepare h (assoc req :resource "Family calendar"))]]
  (assert (= :review (:status (a/current (d/db ledger) other))))
  (assert (nil? (observation other 2 100)))
  (assert (= :stale-view (:error (a/apply! ledger other (ticket p) :owner :allow)))))

(assert (= :invalid-result (:error (call (fn [_] "unexpected body")))))
(assert (= :access-changed
           (:error (call (fn [r] (act p :owner :revoke) (demo/answer r))))))
(assert (= :forbidden (:error (call fake))))
(assert (= 1 @sent))
(assert (= 1 (count (d/q '[:find ?id :where [?id :observation/key ?k]] (d/db ledger)))))

(def m (demo/fixture :managed (first demo/examples)))
(def mp (a/prepare (:host m) (:request m)))
(assert (= :forbidden (:error (act mp :owner :allow))))
(assert (= :forbidden (:error (act mp :admin :approve))))
(assert (= :pending (:status (act mp :owner :ask))))
(assert (= :forbidden (:error (act mp :owner :approve))))
(def pending (ticket mp))
(act mp :owner :cancel)
(assert (= :stale-view (:error (a/apply! ledger mp pending :admin :approve))))
(act mp :owner :ask)
(assert (= :allowed (:status (act mp :admin :approve))))
(assert (:ok (a/run! ledger (:host m) (:request m) (ticket mp) fake 200)))
(assert (= :revoked (:status (act mp :owner :revoke))))

;; A new service only supplies data and a trusted executor. Its missing
;; operation becomes discoverable without granting it on installation.
(def forecast {:operation "weather.forecast" :resource "Rabat" :account "Local"})
(assert (= :request-provider (:action (a/need (d/db ledger) h forecast))))
(def weather
  (-> h
      (assoc-in [:catalog "weather.forecast"]
                {:revision "1" :provider "Weather" :effect :read
                 :resource (v/one-of "Rabat" "Tangier") :result (v/one-of "rain" "clear")})
      (assoc-in [:accounts "Local"] {:provider "Weather" :generation 1 :connected? false})))
(def wp (a/prepare weather forecast))
(assert (= :sign-in (:action (a/need (d/db ledger) weather forecast))))
(assert (= :forbidden (:error (act wp :owner :link))))
(act wp :provider :link)
(assert (= :needs-consent (:status (a/need (d/db ledger) weather forecast))))
(act wp :owner :once)
(assert (= "clear" (:ok (a/run! ledger weather forecast (ticket wp) (fn [_] "clear") 300))))
(assert (= :needs-consent (:status (a/need (d/db ledger) weather forecast))))
(act wp :owner :review)
(act wp :owner :once)
(assert (= :invalid-result (:error (a/run! ledger weather forecast (ticket wp) (fn [_] "unrecognized") 310))))
(assert (= :spent (:status (a/current (d/db ledger) wp))))

;; Independent reference model counts remaining uses. Replay every short
;; combination including refused actions. This covers this finite domain only.
(defn command [role action reference]
  {:next (fn [budget _] (reference budget))
   :run (fn [state _] (swap! state #(or (a/step p % role action) %)))})
(def permissions
  (vm/model "read budget"
    {:state 0 :init (fn [] (atom {:status :review :revision 0}))
     :commands {:once (command :owner :once (fn [_] 1))
                :allow (command :owner :allow (fn [_] 9))
                :deny (command :owner :deny (fn [_] 0))
                :run (command :app :run (fn [b] (max 0 (dec b))))
                :revoke (command :owner :revoke (fn [_] 0))}
     :invariants {:same-admission
                  (fn [budget state] (= (pos? budget) (some? (a/step p @state :app :run))))}}))
(def attempts (v/one-of :run :revoke))
(def paths (v/gen-enumerate (v/tuple-of (v/one-of :once :allow :deny) attempts attempts attempts)))
(assert (= 24 (count paths)))
(doseq [path paths]
  (let [verdict (vm/replay permissions (mapv (fn [x] [x nil]) path))]
    (assert (:ok verdict) (pr-str [path verdict]))))
:ok
