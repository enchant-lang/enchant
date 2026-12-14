(ns example.authorized-work
  (:require [datom :as d] [integrations.sync.disclosure :as public] [gateway.client :as api] [integrations.preview :as access]
            [integrations.operation :as op] [integrations.sync.planner :as rel]
            [integrations.sync.connected :as cc] [bl.json :as json]
            [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.audit :as audit] [datom.replica.apply :as log]
            [datom.replica.ballot :as ballot] [datom.change.dbsp.grouped :as g]
            [datom.change.dbsp.subscription :as sub] [datom.change.dbsp.publication :as pub]))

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

;; Only the private host sees the provider paths and quorum cursors.
(defn counts! [ledger host q policy calendar]
  (let [root (store/fresh-path ".work")
        open (fn [n schema] (d/connect-with (disk/open (str root n) {:layout :paged-ranges}) schema))
        plan (a/causal-plan "work" {:owner :register :status :register})
        query (g/plan plan "workload" :owner :status)
        feed (sub/plan query "counts" ["busy" "free"])
        names ["a" "b" "c"] group (ballot/window-group "work" names 2)
        voters (mapv #(open % ballot/schema) names)
        dir (ballot/directory group (mapv ballot/local voters names))
        src (open "src" a/schema) view (open "view" g/schema)
        shadow (open "shadow" a/schema) index (open "index" g/schema)
        out (open "out" sub/schema)]
    (try
      (doseq [i (range 3)] (ballot/enroll! (nth voters i) group (nth names i)))
      (let [token (log/handoff! out "counts" 0 nil "east")
            label (fn [path] (name (last path)))
            previous (atom nil)
            channel
            (fn [facts grouped owner]
              (let [prior (atom nil)
                    ;; Sample the durable worker fence at each authority check.
                    grant (fn [] (sub/mirror-cursor! out owner feed) @policy)
                    project
                    (fn [paths]
                      (when (not= paths @previous)
                        (let [edits (into [] (comp (mapcat (fn [[job path]]
                                                             [[job :owner :put (first path)]
                                                              [(first path) :status :put (label path)]]))
                                                   (distinct)) paths)]
                          (a/accept! facts plan (a/prepare (d/db facts) plan (str "tick" (count @calls)) edits))
                          (g/advance! facts grouped query 8 16384 nil)
                          (pub/publish! dir feed out owner facts grouped [] nil)
                          (reset! previous paths)))
                      (reset! prior (pub/materialize! dir feed out owner @prior 2 :auto)))]
                (public/queued-counts ledger host q grant label project {"free" 1 "busy" 2} 60000)))
            east (channel src view token)
            queued ((:stage! east) 4 {})
            db (a/snapshot! src plan)
            cut (a/head db plan)
            _ (assert (:done? (audit/rebuild-page! db plan cut shadow 4)))
            ready (fn [] (sub/ready! out token feed shadow index [] nil))
            _ (assert (= :behind (try (ready) (catch e (:kind (ex-data e))))))
            _ (g/advance! shadow index query 8 16384 nil)
            owner (log/handoff! out "counts" (ready) token "west")
            stale ((:deliver! east) queued nil)
            _ (assert (= ["clear" []] [(:kind stale) (:edits stale)]))
            _ (println "East withheld its queued counts after West took over.")
            ;; A fresh authenticated stream begins with a complete snapshot.
            west (channel shadow index owner)
            stage (fn [] ((:stage! west) 4 {}))
            send! (:deliver! west)
            initial (send! (stage) nil)
            _ (swap! answers assoc [:calendar "/am"] :busy)
            _ (access/invalidate-read! ledger host calendar)
            changed (send! (stage) 1)
            resumed (send! (stage) nil)
            pending (stage)
            _ (decide! ledger host calendar :revoke)
            withdrawn (send! pending 3)]
        (assert (= [[2 0] [1 2]] (:edits initial)))
        (assert (= [[2 2] [1 -2]] (:edits changed)))
        (assert (= [[2 2] [1 0]] (:edits resumed)))
        (assert (= ["snapshot" "delta" "snapshot" "clear"] (mapv :kind [initial changed resumed withdrawn])))
        (assert (= [] (:edits withdrawn)))
        (assert (= 5 (count @calls)))
        (println "Dashboard frames" (mapv :edits [initial changed resumed withdrawn]))
        [initial changed resumed withdrawn])
      (finally
        (doseq [c (into voters [src view shadow index out])] (d/close! c))
        (doseq [n (into names ["src" "view" "shadow" "index" "out"]) ext ["" ".blobs"]]
          (ec.io.files/rm-rf (str root n ext)))))))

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
          (if (= "1" (ec.sys/env "DATOM_COUNTS"))
            (let [frames (counts! ledger host q policy calendar)]
              (when (= "1" (ec.sys/env "DATOM_BROWSER_TEST"))
                (let [[out code] (ec.sys/cmd "node" ["examples/datom-live/counts.cjs" (json/encode frames)])]
                  (println out)
                  (assert (= 0 code)))))
            (do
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
              (assert (= 5 (count @calls)))))))
      (finally (d/close! ledger)))))
