(ns datom.published-cut-test
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.apply :as log] [datom.replica.ballot :as b]
            [datom.change.dbsp.counts :as c] [datom.change.dbsp.publication :as pub]
            [dev.verify.model :as model]))

(defn refusal [f] (try (f) (catch e (:kind (ex-data e)))))
(def ranges (c/layout "two-desks" 1))
(def plan (pub/cut-plan ranges [0 1]))
(assert (= plan (pub/cut-plan ranges [1 0])))
(assert (= :invalid-groups (refusal #(pub/cut-plan ranges [0 0]))))
(assert (= :invalid-groups (refusal #(pub/cut-plan ranges (vec (range 513))))))
(def root (store/fresh-path ".published-cut"))
(defn open [path schema]
  (d/connect-with (disk/open (str root "/" path) {:layout :paged-ranges}) schema))
(def names ["a" "b" "c"])
(def board (b/cut-group "output" names))
(def inputs (b/count-group "private" names 2))
(defn voters [prefix group]
  (mapv (fn [name]
          (let [db (open (str prefix name) b/schema)]
            (b/enroll! db group name)
            db)) names))
(defn sample [owner]
  (into {} (map (fn [k] [k {:left (if (= owner k) [[k 7 1]] []) :right [[k 9 1]]}])) [0 1]))

(try
  (let [stores (voters "source" inputs) outputs (voters "view" board)
        cache (open "worker" c/schema)
        dir (b/directory inputs (mapv b/local stores names))
        [a w n] (mapv b/local outputs names)
        east (b/directory board [a w]) west (b/directory board [w n])
        check-majorities (fn [expected]
                           (let [proof (model/forall (model/gen-elements [[a w] [w n] [a n]])
                                         (fn [peers]
                                           (= expected (pub/published-cut! (b/directory board peers) plan)))
                                         {})]
                             (assert (= [:proven-bounded 3] [(:modality proof) (:tried proof)]))))
        attach (fn [k]
                 (let [p (c/partition-plan ranges k)
                       token (log/handoff! cache (:stream p) 0 nil "host")]
                   (pub/count-worker dir p cache token 1 :cpu)))
        workers (mapv attach [0 1])
        route (pub/worker-router ["host"] (fn [_ _ p] (nth workers (first (:groups p)))) 1)
        publish (fn [pool previous k]
                  (pub/publish-cut! pool plan previous (constantly dir) route (sample k)))
        latest #(pub/published-cut! west plan)]
    (try
      (assert (nil? (latest)))
      (assert (= :invalid-plan (refusal #(pub/published-cut! dir plan))))
      (assert (= :no-quorum (refusal #(pub/published-cut! (b/directory board [a]) plan))))
      (let [one (publish east nil 0)
            calls (atom 0)
            stop (fn [d p]
                   (when (= 2 (swap! calls inc)) (throw (ex-info "stopped" {:kind :stopped})))
                   (route d p))]
        (assert (= [1 {0 1 1 0}] [(:revision one) (:totals one)]))
        (assert (= one (latest) (publish west one 0)))
        (assert (= :stopped (refusal #(pub/publish-cut! east plan one (constantly dir) stop (sample 1)))))
        ;; Staging now has either two copies or none. No staging read
        ;; can substitute for the chosen dashboard.
        (let [raw (pub/read-partitions! ranges [0 1] (constantly dir) route)]
          (assert (contains? #{0 2} (reduce + 0 (vals (:totals raw))))))
        (check-majorities one)
        ;; The voter persists the decision but its accept reply is lost.
        ;; Recovery can also accept revision one at a new ballot number.
        (let [lost (atom [])
              silent (assoc n :call (fn [msg]
                                      (let [reply ((:call n) msg)]
                                        (if (and (= :accept (:op msg)) (= 2 (:revision msg)))
                                          (do (swap! lost conj (get-in reply [:state :value :revision])) nil)
                                          reply))))
              uncertain (b/directory board [w silent])]
          (assert (= :no-quorum (refusal #(publish uncertain one 1))))
          (assert (= [2] @lost)))
        (let [two (pub/published-cut! east plan)]
          (assert (= [2 {0 0 1 1}] [(:revision two) (:totals two)]))
          (check-majorities two)
          (assert (= :route-changed (refusal #(publish east one 0))))
          (assert (= two (publish east two 1)))
          ;; Pause East immediately before its result vote. West stages
          ;; a different answer and wins the same next revision.
          (let [advance b/advance! rival (atom nil)]
            (with-redefs [b/advance! (fn [pool stream build]
                                       (when (= pool east) (reset! rival (publish west two nil)))
                                       (advance pool stream build))]
              (assert (= :route-changed (refusal #(publish east two 0)))))
            (assert (= [3 {0 0 1 0}] [(:revision @rival) (:totals @rival)]))
            (check-majorities @rival))))
      (finally (doseq [db (conj (into stores outputs) cache)] (d/close! db)))))
  ;; Reopen only the output quorum. No local cache or source is needed.
  (let [dbs (mapv #(open (str "view" %) b/schema) ["a" "c"])]
    (try
      (let [pool (b/directory board (mapv b/local dbs ["a" "c"]))
            result (pub/published-cut! pool plan)]
        (assert (= [3 {0 0 1 0}] [(:revision result) (:totals result)])))
      (finally (doseq [db dbs] (d/close! db)))))
  (finally (ec.io.files/rm-rf root)))
