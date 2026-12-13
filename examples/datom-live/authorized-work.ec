(ns example.authorized-work
  (:require [datom :as d] [ec.io.api.disclosure :as public] [ec.io.api :as api] [ec.io.api.access :as access]
            [ec.io.api.operation :as op] [ec.io.api.relationship :as rel]
            [connector.connected :as cc]))

;; Three synthetic providers. Two tasks share one owner and one calendar.
(defn lookup [service inputs outputs]
  (op/read-spec {:id (keyword service) :provider service :revision 1
                 :resources inputs :results outputs
                 :request (fn [id] {:method :get :path (str "/" id)})
                 :project (fn [_ body] (get body "value"))}))
(def catalog {"owner" (lookup "tasks" ["one" "two"] ["Ada"])
              "slot" (lookup "people" ["Ada"] ["am"])
              "free" (lookup "calendar" ["am"] [:busy :free])})
(def stages [{:operation "owner" :account "tasks"}
             {:operation "slot" :account "people" :from 0}
             {:operation "free" :account "calendar" :from 1}])
(defn bind [ledger spec]
  (access/bind-account!
    (cc/session ledger (keyword (:provider spec)) "demo" 1 120000)
    spec (first (access/choices (:resource spec)))))
(defn decide! [ledger host request action]
  (let [p (access/prepare host request)]
    (access/apply! ledger p (:expected (access/view (d/db ledger) p)) :owner action)))
(def answers (atom {[:tasks "/one"] "Ada" [:tasks "/two"] "Ada"
                    [:people "/Ada"] "am" [:calendar "/am"] :free}))
(def calls (atom []))
(defn reply [service request]
  (let [k [service (:path request)]]
    (swap! calls conj k)
    {:status 200 :body {"value" (get @answers k)}}))

(with-redefs [api/read-scope (fn [service & _] {:scope (str "mock-" service)})
              api/call reply]
  (let [ledger (access/open-ledger)]
    (try
      (let [host {:mode :personal :user "tester" :app "demo" :space "local"
                  :catalog catalog
                  :accounts (into {} (map (fn [spec] [(:provider spec) (bind ledger spec)]) (vals catalog)))}
            q (rel/graph host ["one" "two"] stages)
            calendar {:operation "free" :account "calendar" :resource "am"}
            policy (atom "tester.v1")
            moving (atom false)
            select? (fn [path]
                      ;; Simulate a grant disappearing during computation.
                      (when @moving
                        (reset! moving false)
                        (decide! ledger host calendar :revoke))
                      (= :free (last path)))
            tick (public/subscribe ledger host q (fn [] @policy) select? 10000)]
        (doseq [stage stages id (access/choices (:resource (get catalog (:operation stage))))]
          (decide! ledger host (assoc (dissoc stage :from) :resource id) :allow))
        (assert (empty? (:rows (tick 4 {"tasks" 1}))))
        (let [answer (tick 4 {}) warm (tick 4 {})]
          (println "Available tasks" (:added answer) "Warm calls" (- (count @calls) 4))
          (assert (= 4 (count @calls)))
          (assert (= #{"one" "two"} (:rows answer) (:rows warm)))
          (assert (empty? (:rows (public/display {} warm (:until warm)))))
          (access/invalidate-read! ledger host calendar)
          (reset! moving true)
          (let [withdraw (tick 4 {})]
            (println "Withdrawn before release" (:removed withdraw))
            (assert (= [[101 nil] [102 nil]]
                       (:edits (public/browser-frame withdraw {"one" 101 "two" 102}))))
            (assert (= 5 (count @calls)))
            (assert (= (:rows answer) (:removed withdraw)))
            (assert (empty? (:rows (public/display withdraw warm 0)))))
          (reset! policy nil)
          (assert (empty? (:rows (tick 4 {}))))
          (assert (= 5 (count @calls)))))
      (finally (d/close! ledger)))))
