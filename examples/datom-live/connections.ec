(ns example.connections
  (:require [datom :as d] [datom.query.live :as live] [gateway.client :as api] [integrations.preview :as access]
            [integrations.operation :as op] [integrations.sync.planner :as rel]
            [integrations.sync.connected :as cc]))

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
                    [:people "/Ada"] "am" [:calendar "/am"] :busy}))
(def calls (atom []))
(defn reply [service request]
  (let [k [service (:path request)]]
    (swap! calls conj k)
    {:status 200 :body {"value" (get @answers k)}}))

;; Keep only the answer to "which local tasks can be scheduled?".
;; The private host maps each complete tick to a replacement set.
(defn schedule! [tasks view tick]
  (let [edits (mapv (fn [[name id]]
                      (if (= :free (last (get (:rows tick) name)))
                        [:db/add id :task/ready true]
                        [:db/retract id :task/ready true]))
                    [["one" 10] ["two" 11]])
        report (d/transact! tasks edits)
        v (live/advance view report)]
    (assert (live/verify! v (d/db tasks)))
    (println "Ready hours" (:rows v) "Added" (:added v) "Removed" (:removed v))
    v))

(with-redefs [api/read-scope (fn [service & _] {:scope (str "mock-" service)})
              api/call reply]
  (let [ledger (access/open-ledger)
        tasks (d/connect [{:db/ident :task/hours :db/valueType :db.type/long}
                          {:db/ident :task/ready :db/valueType :db.type/boolean}])]
    (try
      (let [host {:mode :personal :user "tester" :app "demo" :space "local"
                  :catalog catalog
                  :accounts (into {} (map (fn [spec] [(:provider spec) (bind ledger spec)]) (vals catalog)))}
            q (rel/graph host ["one" "two"] stages)
            calendar {:operation "free" :account "calendar" :resource "am"}]
        (rel/listen! ledger)
        (println "Catalog" (op/describe host))
        (println "Upper bounds before any provider calls" (:explain q))
        ;; Simulate the owner's decisions only in this isolated fixture.
        (doseq [stage stages id (access/choices (:resource (get catalog (:operation stage))))]
          (assert (= :allowed (:status (decide! ledger host (assoc (dissoc stage :from) :resource id) :allow)))))
        (d/transact! tasks [{:db/id 10 :task/hours 3} {:db/id 11 :task/hours 5}])
        (let [q-hours '[:find (sum ?hours) :with ?task
                        :where [?task :task/hours ?hours] [?task :task/ready true]]
              initial (live/materialize (d/db tasks) q-hours)
              paused (rel/run-graph! ledger host q nil 4 {"tasks" 1})
              _ (assert (and (= "tasks" (:deferred paused)) (= {} (:rows paused))
                             (= 1 (count @calls))))
              first-tick (rel/run-graph! ledger host q paused 4 {"tasks" 1})
              warm (rel/run-graph! ledger host q first-tick 4 {"calendar" 0})]
          (println "First slice" (:spent paused) "Resumed" (:sources first-tick) "Warm" (:sources warm) "Calls" @calls)
          (assert (= 4 (count @calls)))
          (assert (= {:continued 4} (:sources warm)))
          (assert (= ["Ada" "am" :busy] (get-in warm [:rows "one"])))
          (println "Health" (rel/inspect-graph ledger host warm))
          (swap! answers assoc [:calendar "/am"] :free)
          (access/invalidate-read! ledger host calendar)
          (let [changed (rel/next-graph! ledger host q warm 4 {} 200)
                ready (schedule! tasks initial changed)
                history (rel/trace-at (d/as-of (d/db ledger) (:basis warm)) warm)]
            (println "Earlier" history "Now" (:rows changed))
            (assert (= (:rows warm) (:rows history)))
            (assert (= ["Ada" "am" :free] (get-in changed [:rows "two"])))
            (assert (= 5 (count @calls)))
            (decide! ledger host calendar :revoke)
            (let [withdrawn (rel/next-graph! ledger host q changed 4 {} 200)
                  hidden (schedule! tasks ready withdrawn)]
              (assert (= #{[8]} (:added ready) (:removed hidden)))
              (assert (empty? (:rows hidden)))
              (println "After revocation" withdrawn)
              (assert (= {} (:rows withdrawn)))
              (assert (= 5 (count @calls)))))))
      (finally (d/close! tasks) (d/unlisten! ledger) (d/close! ledger)))))
