(ns example.join-cost
  "Warm, in-memory catch-up of a grouped join with an exclusion."
  (:require [datom :as d] [datom.query.live :as live]))

(def query '[:find ?team (sum ?amount) :with ?job
             :where [?job :job/amount ?amount] [?job :job/owner ?person]
                    [?person :person/team ?team] [:not [?job :job/done true]]])
(def people 128)
(defn now [] (ec.core.time/monotonic-time :microsecond))

(defn trial [track]
  (let [c (d/connect [{:db/ident :job/amount :db/valueType :db.type/long}
                      {:db/ident :job/owner :db/valueType :db.type/ref :db/index true}
                      {:db/ident :person/team :db/valueType :db.type/string :live/track track}
                      {:db/ident :job/done :db/valueType :db.type/boolean :live/track track}])]
    (try
      ;; One job per person. Both updates invalidate the same group.
      (d/transact! c (mapv (fn [i] {:db/id (+ 100 i) :person/team "South"}) (range people)))
      (d/transact! c (mapv (fn [i] {:db/id (+ 500 i) :job/owner (+ 100 i)
                                    :job/amount 5 :job/done false}) (range people)))
      (let [old (live/materialize (d/db c) query)]
        (d/transact! c [[:db/add 100 :person/team "West"] [:db/add 501 :job/done true]])
        (let [db (d/db c)
              run (fn [_]
                    (let [start (now) view (live/catch-up old db) us (- (now) start)]
                      (assert (= #{["West" 5] ["South" (* 5 (- people 2))]} (:rows view)))
                      (assert (= (if track 2 0) (:entity-seeds view)))
                      us))]
          (assert (live/verify! (live/catch-up old db) db))
          (println :tracking track :catch-up-us (mapv run (range 5)))))
      (finally (d/close! c)))))

(doseq [track (if (= "1" (ec.sys/env "DATOM_REVERSE")) [true false] [false true])]
  (trial track))
