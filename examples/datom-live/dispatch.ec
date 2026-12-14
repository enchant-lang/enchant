(ns example.dispatch
  (:require [datom :as d] [datom.store :as store] [datom.store-durable :as disk]
            [datom.replica.exchange :as exchange] [ec.runtime.cluster :as wire]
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
  (g/advance! facts view query 8 32768 nil)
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

(defn channel [ledger east compute]
  (let [host {:mode :personal :user "tester" :app "demo" :space "local" :catalog catalog
              :accounts (into {} (map (partial account ledger)) (vals catalog))}
        graph (rel/graph host people stages)
        box (public/queued-workload ledger host graph (fn [] "dispatcher.v1") last
                                    compute {"free" 1 "busy" 2} 60000
                                    (fn [] (sample east)))
        queue (fn [] ((:stage! box) 4 {}))
        send! (:deliver! box)]
    [host queue send!]))

(defn dashboard [ledger east facts view]
  (channel ledger east (partial project! facts view)))

(defn approve! [ledger host]
  (doseq [stage stages id (access/choices (:resource (get catalog (:operation stage))))]
    (decide! ledger host (assoc (dissoc stage :from) :resource id) :allow)))

(defn run! [ledger east west facts view]
  (let [[host queue send!] (dashboard ledger east facts view)]
    (approve! ledger host)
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

(def phase (ec.sys/env "DATOM_QUERY_PHASE"))
(def root (if phase (str (ec.sys/env "DATOM_QUERY_DIR") "/") (store/fresh-path ".dispatch")))
(defn open [name schema]
  (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) schema))
(defn demo! []
  (with-redefs [api/read-scope (fn [service & _] {:scope (str "mock-" service)}) api/call reply]
    (let [ledger (access/open-ledger) east (open "east" repair/schema) west (open "west" repair/schema)
          facts (open "facts" a/schema) view (open "view" g/schema)]
      (try (run! ledger east west facts view)
        (finally
          (doseq [c [ledger east west facts view]] (d/close! c))
          (doseq [s ["east" "west" "facts" "view"] ext ["" ".blobs"]]
            (ec.io.fs/rm-rf (str root s ext))))))))

;; Optional crash rehearsal. West never opens the private ledger.
(defn signal! [key] (ec.io.fs/write (str root key) "ready"))
(defn writer! []
  (let [west (open "west" repair/schema)
        [status listener] (ec.io.net/listen-unix (str root "source.sock") :line)]
    (try
      (assert (= :ok status))
      (assign! west "call" "call" "Ada")
      (assign! west "visit" "visit" "Lin")
      (signal! "listening")
      (let [serve (repair/serve west assignments "west" 1)]
        (doseq [[key person] [["saved" "Lin"] ["revoked" "Ada"]]]
          (assert (= :sent (exchange/serve-page! serve listener)))
          (loop []
            (when-not (ec.io.fs/exists? (str root "down-" key))
              (ec.runtime.process/sleep 25)
              (recur)))
          (assign! west key "mail" person)
          (assert (= person (get-in (sample west) [:links "mail"])))
          (println "West assigned mail to" person "while East was down")
          (signal! (str "accepted-" key)))
        (assert (= :sent (exchange/serve-page! serve listener))))
      (finally (ec.io.net/close listener) (d/close! west)))))

(defn interrupt! []
  (signal! phase)
  (ec.runtime.process/sleep 180000)
  (throw (ex-info "Expected supervisor interruption" {})))

(defn restart! [ledger east facts view]
  (let [fetch (exchange/page-client (str root "peer.sock"))
        [host queue send!] (dashboard ledger east facts view)
        read-view (fn [] (g/read! view query ["busy" "free"] 0))
        high (fn [] (:high (a/head (a/snapshot! facts private-plan) private-plan)))]
    (assert (zero? (:pending (repair/round! east assignments (fn [_ _] fetch) "west" 1 8 32768))))
    (case phase
      "saved"
      (do
        (approve! ledger host)
        (assert (= [[2 1] [1 1]] (:edits (send! (queue) nil))))
        (assert (= 4 @calls))
        (assign! east "move" "visit" "Ada")
        ;; Kill between the private fact commit and the DBSP update.
        (with-redefs [g/advance! (fn [& _]
                                   (assert (= 2 (high)))
                                   (assert (= 1 (:position (read-view))))
                                   (interrupt!))]
          (queue))
        (throw (ex-info "Missed fact commit" {})))
      "revoked"
      (do
        (assert (= 2 (high)))
        (assert (= 1 (get-in (read-view) [:through :high])))
        (assert (= {"visit" "Ada" "call" "Ada" "mail" "Lin"} (:links (sample east))))
        (let [frame (send! (queue) nil)]
          (assert (= ["snapshot" [[2 1] [1 2]]] [(:kind frame) (:edits frame)]))
          (assert (= 0 @calls))
          (assert (= 3 (high) (get-in (read-view) [:through :high])))
          (assert (= 2 (:position (read-view))))
          (println "Fresh dashboard recovered three tasks with zero provider calls"))
        ;; Terminate after durable revocation with an undelivered result.
        (let [read! g/read! staged (atom nil)]
          (with-redefs [g/read! (fn [& args]
                                  (let [result (apply read! args)]
                                    (reset! staged (:counts result))
                                    result))]
            (queue))
          (assert (= {"free" 2 "busy" 1} @staged)))
        (assert (= :revoked (:status (decide! ledger host calendar :revoke))))
        (interrupt!))
      "verify"
      (let [decision (access/current (d/db ledger) (access/prepare host calendar))
            frame (send! (queue) nil)]
        (assert (= :revoked (:status decision)))
        (assert (= {"visit" "Ada" "call" "Ada" "mail" "Ada"} (:links (sample east))))
        (assert (= ["clear" []] [(:kind frame) (:edits frame)]))
        (assert (= 0 @calls))
        (assert (= 3 (high)))
        (assert (= 2 (:position (read-view))))
        (println "Reopened after revocation. Cached counts remained private.")
        ;; A new approval must not inherit the old calendar observation.
        (swap! answers assoc [:calendar "/am"] "busy")
        (assert (= :review (:status (decide! ledger host calendar :review))))
        (assert (= :allowed (:status (decide! ledger host calendar :allow))))
        (let [[_ stage deliver] (dashboard ledger east facts view)
              restored (deliver (stage) nil)]
          (assert (= ["snapshot" [[2 3] [1 0]]] [(:kind restored) (:edits restored)]))
          (assert (= 1 @calls))
          (assert (= 4 (high) (get-in (read-view) [:through :high])))
          (assert (= 3 (:position (read-view))))
          (println "New approval refreshed only the changed calendar. All three tasks busy."))))))

;; In rolling mode one gateway holds the authority and public sequence.
;; Private immutable files carry ordinary repair pages and worker answers.
(defn ready? [key] (ec.io.fs/exists? (str root key)))
(defn page! [facts name start]
  (let [serve (repair/serve facts private-plan "gateway" 1)
        prefix (a/prefix-at (a/snapshot! facts private-plan) private-plan start)]
    (ec.io.fs/write (str root name)
      (serve [(repair/endpoint private-plan "gateway" 1) start prefix 8 32768]))
    (signal! (str name "-ready"))))

(defn compute! []
  (let [facts (open (str phase "-facts") repair/schema) view (open (str phase "-view") g/schema)
        publish (fn [page slot]
                  (let [fetch (fn [_] (ec.io.fs/read (str root page)))]
                    (assert (zero? (:pending (repair/round! facts private-plan
                                               (fn [_ _] fetch) "gateway" 1 8 32768))))
                    (let [answer (local! facts view (a/head (a/snapshot! facts private-plan) private-plan))]
                      (ec.io.fs/write (str root slot) (wire/encode-wire answer))
                      (signal! (str slot "-ready")))))]
    (try
      (if (= phase "first")
        (do (publish "initial" "old") (ec.runtime.process/sleep 180000))
        (do (publish "initial" "lagging")
            (loop []
              (when-not (ready? "tail-ready") (ec.runtime.process/sleep 20) (recur)))
            (publish "tail" "caught-up")))
      (finally (d/close! view) (d/close! facts)))))

(defn rolling! [ledger east facts view]
  (let [candidate (atom nil) route (atom nil)
        compute (fn [paths local]
                  (let [cut (update-facts! facts paths local)]
                    (if (g/at-cut? query labels cut @candidate)
                      (do (reset! route :worker) @candidate)
                      (do (reset! route :local) (local! facts view cut)))))
        [host queue send!] (channel ledger east compute)
        pos (atom 0) clock (fn [] (ec.lang.time/monotonic-time :millisecond))
        last-at (atom (clock)) gap (atom 0)
        check! (fn [expected busy free]
                 (let [frame (send! (queue) nil) now (clock)]
                   (assert (= [expected (swap! pos inc) "snapshot" [[2 busy] [1 free]]]
                              [@route (:position frame) (:kind frame) (:edits frame)]))
                   (assert (< (- now @last-at) 30000))
                   (swap! gap max (- now @last-at))
                   (reset! last-at now)))
        until! (fn [marker expected busy free]
                 (loop []
                   (check! expected busy free)
                   (when-not (ready? marker) (ec.runtime.process/sleep 20) (recur))))
        use! (fn [slot] (reset! candidate (wire/decode-wire (ec.io.fs/read (str root slot)))))]
    (approve! ledger host)
    (assign! east "call" "call" "Ada")
    (assign! east "visit" "visit" "Lin")
    (reset! last-at (clock))
    (check! :local 1 1)
    (page! facts "initial" 0)
    (until! "old-ready" :local 1 1)
    (use! "old")
    (check! :worker 1 1)
    (signal! "served")
    (until! "down" :worker 1 1)
    ;; Swap owners. Same totals, different input history.
    (assign! east "visit2" "visit" "Ada")
    (assign! east "call2" "call" "Lin")
    (check! :local 1 1)
    (signal! "fallback")
    (until! "lagging-ready" :local 1 1)
    (use! "lagging")
    (check! :local 1 1)
    (assign! east "new" "mail" "Ada")
    (check! :local 1 2)
    (assert (= 4 @calls))
    ;; One invalidation moves both of Ada's tasks during failover.
    (swap! answers assoc [:calendar "/am"] "busy")
    (access/invalidate-read! ledger host calendar)
    (check! :local 3 0)
    (page! facts "tail" 1)
    (until! "caught-up-ready" :local 3 0)
    (use! "caught-up")
    (check! :worker 3 0)
    (assert (= 5 @calls))
    (assert (= 4 (get-in @candidate [:through :high])))
    (assert (= 2 (:position @candidate)))
    (assert (= 4 (:position (g/read! view query labels 4))))
    (println "Authorized snapshots" @pos "maximum gap in ms" @gap "provider calls" @calls)
    (let [pending (queue)]
      (assert (= :revoked (:status (decide! ledger host calendar :revoke))))
      (assert (= "clear" (:kind (send! pending @pos))))
      (println "Revocation withdrew the replacement result."))))

(defn reader! []
  (let [ledger (access/open-ledger (disk/open (str root "ledger") {:layout :paged-ranges}))
        east (open "east" repair/schema) facts (open "facts" a/schema) view (open "view" g/schema)]
    (try
      (with-redefs [api/read-scope (fn [service & _] {:scope (str "mock-" service)}) api/call reply]
        ((if (= phase "gateway") rolling! restart!) ledger east facts view))
      (finally (doseq [c [ledger east facts view]] (d/close! c))))))

(cond
  (contains? #{"first" "next"} phase) (compute!)
  (= phase "writer") (writer!)
  phase (reader!)
  (or (= "1" (ec.sys/env "DATOM_DISPATCH_CRASH")) (= "1" (ec.sys/env "DATOM_DISPATCH_ROLLING")))
  (let [[output code] (ec.sys/cmd "python3" ["-B" "examples/datom-live/dispatch_crash.py"])]
    (println output)
    (when-not (zero? code) (throw (ex-info "Dispatch recovery failed" {:exit code}))))
  :else (demo!))
