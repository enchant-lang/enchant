(ns example.readers
  (:require [examples.datom-live.desk :as desk]
            [gateway.client :as api] [integrations.preview :as access]
            [integrations.sync.disclosure :as public] [integrations.sync.ownership :as gate]
            [integrations.sync.planner :as rel] [datom :as d] [datom.store :as store]
            [datom.store.durable :as disk] [datom.change.dbsp.grouped :as g]
            [datom.replica.attributes :as a] [datom.replica.ballot :as vote]
            [datom.replica.repair :as repair]))

;; Four views belonging to one dispatcher. Never share a batch across
;; principals, scopes or grant lifetimes. Only tickets stay in the host.
(def root (store/fresh-path ".readers"))
(def p desk/assignments)
(def reachable? (atom true))
(def checks (atom 0))
(defn open [name schema]
  (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) schema))

(defn dashboard [dir name tasks facts view ledger ask computes]
  (let [host (desk/bind-host ledger)
        graph (rel/graph host desk/people desk/stages)
        resolve (gate/resolver dir "feed" p "dispatch" name tasks)
        project (fn [paths local]
                  (swap! computes inc)
                  (desk/project! facts view paths local))]
    (desk/approve! ledger host)
    (when (= "east" name)
      (gate/bind-grants! dir "feed" p "dispatch" ledger host (desk/reads)))
    (public/queued-workload ledger host graph
                            (gate/require-grants dir "feed" p "dispatch" resolve ask 1000) last project
                            {"free" 1 "busy" 2} 60000 #(desk/sample tasks))))

(defn reader []
  (let [request (atom nil)]
    {:next request :poll (public/count-reader #{1 2} [(fn [] (@request))])}))

(defn offer! [box readers]
  (let [tickets ((:stage-readers! box) 4 {} (count readers))]
    (doseq [[client ticket] (map vector readers tickets)]
      (reset! (:next client) #((:deliver! box) ticket nil)))))

(defn check! [readers position expected]
  (let [jobs (mapv (fn [client] (Task/async (:poll client))) readers)]
    (doseq [job jobs]
      (let [frame (Task/await job 15000)]
        (assert (= [position (if (seq expected) "snapshot" "clear") expected]
                   [(:position frame) (:kind frame) (:edits frame)]))))))

;; Compare the same warm host and four fresh delivery checks either
;; way. Exclude transport and keep the order of delivery fixed.
(defn measure! [box]
  (let [now #(ec.core.time/monotonic-time :microsecond)
        release (fn [ticket]
                  (assert (= [[2 1] [1 2]] (:edits ((:deliver! box) ticket nil)))))
        trial (fn [shared?]
                (let [start (now)]
                  (if shared?
                    (doseq [t ((:stage-readers! box) 4 {} 4)] (release t))
                    (doseq [_ (range 4)] (release ((:stage! box) 4 {}))))
                  (- (now) start)))]
    (doseq [first? [false true false]]
      (let [a (trial first?) b (trial (not first?))]
        (println "Four snapshots in us, separate then shared" (if first? [b a] [a b]))))))

(defn east-ledger []
  (access/open-ledger (disk/open (str root "east-ledger") {:layout :paged-ranges})))

(defn calendar-status [ledger]
  (let [plan (access/prepare (desk/bind-host ledger) desk/calendar)]
    (:status (access/current (d/db ledger) plan))))

;; This stream is dedicated to this dispatcher's reviewed People and
;; Calendar query. Only a trusted host maps a grant to a stream.
(defn retire-from-east! [left ledgers]
  (let [[east west] ledgers]
    (let [decision (desk/decide! east (desk/bind-host east) desk/calendar :revoke)]
      (a/check (= :revoked (:status decision)) :revocation-not-recorded))
    ;; A new approval is for a new stream. Even if both events passed
    ;; while the monitor was down, the old stream must close on restart.
    (doseq [action [:review :allow]]
      (desk/decide! east (desk/bind-host east) desk/calendar action))
    (d/close! east)
    (let [reopened (east-ledger)]
      (try
        (assert (= :allowed (calendar-status reopened)))
        ;; Drop the first witness request. The same monitor must retry.
        (let [calls (atom 0)
              ask (get-in left [:peers 1 :call])
              route (assoc-in left [:peers 1 :call]
                      (fn [msg] (when (> (swap! calls inc) 1) (ask msg))))
              closed (gate/watch-grants! route "feed" p "dispatch" reopened 100)]
          (assert (and (map? closed) (nil? (:owner closed)) (> @calls 1))))
        (finally (d/close! reopened))))
    (assert (= :allowed (calendar-status west)))
    (println "Both ledgers allow Calendar. East retired the stream bound to the old approval.")))

(defn run! [left right east west east-box west-box ledgers]
  (let [all (mapv (fn [_] (reader)) (range 4))
        fast (subvec all 0 3) slow [(last all)]
        computes (atom 0)
        bench? (= "1" (ec.sys/env "DATOM_READERS_BENCH"))]
    (desk/assign! east "call" "call" "Ada")
    (desk/assign! east "visit" "visit" "Lin")
    (desk/assign! west "offline" "mail" "Ada")
    (let [first-owner (gate/assign-through! left "feed" p "dispatch" nil "east" east 1)
          initial (east-box computes)]
      (offer! initial all)
      (check! fast 1 [[2 1] [1 1]])
      (assert (= [1 4] [@computes @desk/calls]))
      (println "Three readers served. The fourth has not requested delivery.")
      (desk/pull! west east "east")
      (let [owner (gate/assign-through! right "feed" p "dispatch" first-owner "west" west 1)
            next-box (west-box computes)]
        (check! slow 1 [])
        (offer! next-box all)
        (check! all 2 [[2 1] [1 2]])
        (println "East withheld the late answer. All four readers resumed on West.")
        (when bench? (measure! next-box))
        ;; Lose the original ledger for just the second delivery.
        ;; All four tickets still share one private projection.
        (offer! next-box all)
        (check! [(first all)] 3 [[2 1] [1 2]])
        (reset! reachable? false)
        (check! [(second all)] 3 [])
        (reset! reachable? true)
        (check! (subvec all 2) 3 [[2 1] [1 2]])
        (println "One of four readers lost contact with the grant ledger. Only that view cleared.")
        (desk/assign! west "move" "visit" "Ada")
        (offer! next-box all)
        (check! fast 4 [[2 0] [1 3]])
        (let [current (gate/current! right "feed" p "dispatch")]
          (assert (= (:tenure owner) (:tenure current)))
          (retire-from-east! left ledgers)
          (assert (= (assoc current :owner nil :revision (inc (:revision current)))
                     (gate/current! right "feed" p "dispatch"))))
        (check! slow 4 [])
        (offer! next-box fast)
        (check! fast 5 [])
        (assert (= [(if bench? 19 4) (if bench? 38 14) 8] [@computes @checks @desk/calls]))
        (println "Withdrawal reached all readers. DBSP computations" @computes
                 "Grant checks" @checks
                 "Mock provider calls across both offices" @desk/calls)))))

(let [names ["a" "b" "c"] group (vote/gateway-group "desk" names)
      voters (mapv #(open % vote/schema) names)
      peers (mapv vote/local voters names)
      left (vote/directory group (subvec peers 0 2))
      right (vote/directory group (subvec peers 1 3))
      offices ["east" "west"]
      tasks (mapv #(open % repair/schema) offices)
      facts (mapv #(open (str % "-facts") a/schema) offices)
      views (mapv #(open (str % "-view") g/schema) offices)
      ledgers [(east-ledger) (access/open-ledger)]
      source (gate/grant-source left "feed" p "dispatch" (first ledgers))
      ask (fn [request] (swap! checks inc) (when @reachable? (source request)))
      box (fn [dir i] (partial dashboard dir (nth offices i) (nth tasks i)
                              (nth facts i) (nth views i) (nth ledgers i) ask))]
  (try
    (doseq [i (range 3)] (vote/enroll! (nth voters i) group (nth names i)))
    (with-redefs [api/read-scope (fn [service & _] {:scope (str "mock-" service)}) api/call desk/reply]
      (run! left right (first tasks) (second tasks) (box left 0) (box right 1) ledgers))
    (finally
      (doseq [c (concat voters tasks facts views ledgers)] (d/close! c))
      (doseq [name (concat names offices ["east-facts" "west-facts" "east-view" "west-view" "east-ledger"])
              suffix ["" ".blobs"]]
        (ec.io.files/rm-rf (str root name suffix))))))
