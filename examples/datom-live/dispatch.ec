(ns example.dispatch
  (:require [datom :as d] [datom.store :as store] [datom.store-durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.repair :as repair]
            [datom.dbsp.grouped :as g] [ec.io.api :as api] [connector.connected :as cc]
            [ec.io.api.operation :as op] [ec.io.api.access :as access]
            [ec.io.api.relationship :as rel] [ec.io.api.disclosure :as public]))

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
(defn project! [facts view paths local]
  (let [db (a/snapshot! facts private-plan)
        changed (fn [[s k x]]
                  (when (not= x (:value (a/inspect db private-plan s k))) [s k :put x]))
        edits (into [] (keep changed)
                (concat (map (fn [job] [job :owner (get (:links local) job)]) tasks)
                        (map (fn [person] [person :status (last (get paths person))]) people)))]
    (when (seq edits)
      (a/accept! facts private-plan (a/prepare db private-plan (str "tick" (:high (a/head db private-plan))) edits)))
    (let [cut (a/head (a/snapshot! facts private-plan) private-plan)
          _ (g/advance! facts view query 8 32768 nil)
          result (g/read! view query ["free" "busy"] (:high cut))]
      (assert (= cut (:through result)))
      result)))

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

(defn run! [ledger east west facts view]
  (let [host {:mode :personal :user "tester" :app "demo" :space "local" :catalog catalog
              :accounts (into {} (map (partial account ledger)) (vals catalog))}
        graph (rel/graph host people stages)
        box (public/queued-workload ledger host graph (fn [] "dispatcher.v1") last
                                    (partial project! facts view) {"free" 1 "busy" 2} 60000
                                    (fn [] (sample east)))
        queue (fn [] ((:stage! box) 4 {}))
        send! (:deliver! box)]
    (doseq [stage stages id (access/choices (:resource (get catalog (:operation stage))))]
      (decide! ledger host (assoc (dissoc stage :from) :resource id) :allow))
    (assign! east "call" "call" "Ada")
    (assign! east "visit" "visit" "Lin")
    (pull! west east "east")
    (let [first-frame (send! (queue) nil)
          pending (queue)]
      (assert (= [[2 1] [1 1]] (:edits first-frame)))
      (assign! west "offline" "mail" "Ada")
      (assign! east "move" "visit" "Ada")
      (pull! east west "west")
      (pull! west east "east")
      (assert (= (:links (sample east)) (:links (sample west))))
      (assert (= "clear" (:kind (send! pending 1))))
      (let [merged (send! (queue) 2)]
        (assert (= ["snapshot" [[2 0] [1 3]]] [(:kind merged) (:edits merged)]))
        (assert (= 4 @calls))
        (println "After offline assignments, busy and free" (:edits merged) "Provider calls" @calls)))
    (swap! answers assoc [:calendar "/am"] "busy")
    (access/invalidate-read! ledger host calendar)
    (let [delta (send! (queue) 3)]
      (assert (= ["delta" [[2 3] [1 -3]]] [(:kind delta) (:edits delta)]))
      (println "Calendar delta" (:edits delta) "Provider calls" @calls))
    (assign! west "change" "visit" "Lin")
    (assign! east "cancel" "visit" nil)
    (pull! east west "west")
    (assert (= :conflict (:status (a/inspect (d/db east) assignments "visit" :owner))))
    (assert (= "clear" (:kind (send! (queue) 4))))
    (assign! east "resolve" "visit" nil)
    (assert (= [[2 2] [1 0]] (:edits (send! (queue) 5))))
    (let [pending (queue)]
      (decide! ledger host calendar :revoke)
      (assert (= "clear" (:kind (send! pending 6))))
      (assert (= 5 @calls))
      (println "Conflict withheld, cancellation applied, revoked calendar withdrawn."))))

(def root (store/fresh-path ".dispatch"))
(defn open [name schema]
  (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) schema))
(with-redefs [api/read-scope (fn [service & _] {:scope (str "mock-" service)}) api/call reply]
  (let [ledger (access/open-ledger) east (open "east" repair/schema) west (open "west" repair/schema)
        facts (open "facts" a/schema) view (open "view" g/schema)]
    (try (run! ledger east west facts view)
      (finally
        (doseq [c [ledger east west facts view]] (d/close! c))
        (doseq [s ["east" "west" "facts" "view"] ext ["" ".blobs"]]
          (ec.io.fs/rm-rf (str root s ext)))))))
