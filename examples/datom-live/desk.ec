(ns examples.datom-live.desk
  (:require [datom :as d]
            [datom.replica.attributes :as a] [datom.replica.repair :as repair]
            [datom.change.dbsp.grouped :as g] [gateway.client :as api] [integrations.sync.connected :as cc]
            [integrations.operation :as op] [integrations.preview :as access]
            [integrations.sync.planner :as rel] [integrations.sync.disclosure :as public]))

;; Our dispatchers can assign work offline. Only the private dashboard host
;; joins these assignments to People and Calendar. Neither API is real here.
(def tasks ["call" "visit" "mail"])
(def people ["Ada" "Lin"])
(def assignments (a/causal-plan "desk" {:owner :register}))
(def private-plan (a/causal-plan "private" {:owner :register :status :register}))
(def query (g/plan private-plan "availability" :owner :status))
(defn assign! [c nonce task person]
  (a/accept! c assignments (a/prepare (d/db c) assignments nonce [[task :owner :put person]])))
(defn pull! [to from peer]
  (let [serve (repair/serve from assignments peer 1)]
    (assert (zero? (:pending (repair/round! to assignments (fn [_ _] serve) peer 1 8 32768))))))

(defn sample [c]
  (let [db (a/snapshot! c assignments)
        owner (fn [task]
                (let [r (a/inspect db assignments task :owner)]
                  (a/check (not= :conflict (:status r)) :unresolved)
                  (when-let [person (:value r)] [task person])))]
    {:cut (a/head db assignments) :links (into {} (keep owner) tasks)}))

;; Write only changed links or labels. A cleared link retracts its old
;; contribution. Read the maintained counts at the current private cut.
(defn update-facts! [facts paths local]
  (let [db (a/snapshot! facts private-plan)
        changed (fn [[s k x]]
                  (when (not= x (:value (a/inspect db private-plan s k))) [s k :put x]))
        edits (into [] (keep changed)
                (concat (map (fn [job] [job :owner (get (:links local) job)]) tasks)
                        (map (fn [person] [person :status (last (get paths person))]) people)))]
    (when (seq edits)
      (a/accept! facts private-plan (a/prepare db private-plan (str "tick" (:high (a/head db private-plan))) edits)))
    (a/head (a/snapshot! facts private-plan) private-plan)))

(def labels ["free" "busy"])
(defn local! [facts view cut]
  (g/advance! facts view query 8 32768 nil cut)
  (let [result (g/candidate! view query labels)]
    (a/check (g/at-cut? query labels cut result) :behind)
    result))

(defn project! [facts view paths local]
  (local! facts view (update-facts! facts paths local)))

(defn lookup [service inputs outputs]
  (op/read-spec {:id (keyword service) :provider service :revision 1
                 :resources inputs :results outputs
                 :request (fn [id] {:method :get :path (str "/" id)})
                 :project (fn [_ body] (get body "value"))}))
(def catalog {"slot" (lookup "people" people ["am" "pm"])
              "free" (lookup "calendar" ["am" "pm"] ["busy" "free"])})
(def stages [{:operation "slot" :account "people"}
             {:operation "free" :account "calendar" :from 0}])
(def calendar {:operation "free" :account "calendar" :resource "am"})
(def answers (atom {[:people "/Ada"] "am" [:people "/Lin"] "pm"
                    [:calendar "/am"] "free" [:calendar "/pm"] "busy"}))
(def calls (atom 0))
(defn reply [service request]
  (swap! calls inc)
  {:status 200 :body {"value" (get @answers [service (:path request)])}})
(defn account [ledger spec]
  (let [service (:provider spec)]
    [service (access/bind-account! (cc/session ledger (keyword service) "demo" 1 120000)
                                   spec (first (access/choices (:resource spec))))]))
(defn decide! [ledger host request action]
  (let [p (access/prepare host request)]
    (access/apply! ledger p (:expected (access/view (d/db ledger) p)) :owner action)))

(defn bind-host [ledger]
  {:mode :personal :user "tester" :app "demo" :space "local" :catalog catalog
   :accounts (into {} (map (partial account ledger)) (vals catalog))})

(defn workload [ledger host source compute authority warm?]
  (let [graph (rel/graph host people stages)
        aliases {"free" 1 "busy" 2} local #(sample source)]
    (if warm?
      (public/warm-workload! ledger host graph authority last compute aliases 60000 local 4 {})
      (public/queued-workload ledger host graph authority last compute aliases 60000 local))))

(defn authorized [ledger host east compute authority]
  (let [box (workload ledger host east compute authority false)
        queue (fn [] ((:stage! box) 4 {}))
        send! (:deliver! box)]
    [host queue send!]))

(defn channel [ledger east compute]
  (authorized ledger (bind-host ledger) east compute (fn [] "dispatcher.v1")))

(defn dashboard [ledger east facts view]
  (channel ledger east (partial project! facts view)))

;; Cover every possible branch, even if today's join reaches only one.
(defn reads []
  (vec (for [stage stages id (access/choices (:resource (get catalog (:operation stage))))]
         (assoc (dissoc stage :from) :resource id))))

(defn approve! [ledger host]
  (doseq [request (reads)] (decide! ledger host request :allow)))
