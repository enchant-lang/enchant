(ns example.team-counts
  "How much work does an offline dashboard need after a team changes?"
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.query.live :as live]))

(def query '[:find ?team (count ?job)
             :where [?job :owner ?person] [?person :team ?team] [:not [?job :done true]]])
(def schema (into live/schema
              (map (fn [[k t]] {:db/ident k :db/valueType t :live/track true}))
              [[:owner :db.type/ref] [:team :db.type/string] [:done :db.type/boolean]]))
(defn now [] (ec.core.time/monotonic-time :microsecond))
(defn trial [n]
  (let [path (store/fresh-path ".team-counts")
        open #(d/connect-with (disk/open path {:layout :paged-ranges}) schema)]
    (try
      (let [c (open)]
        (try
          (d/transact! c [[:db/add 20 :team "East"]])
          ;; Generate at most one page of input at a time.
          (doseq [i (range 0 n 128)]
            (d/load-facts! c (into [] (map #(vector :db/add (+ 100 %) :owner 20))
                                   (range i (+ i 128)))))
          (let [v (live/materialize (d/db c) query)]
            (assert (= #{["East" n]} (:rows v)))
            (live/save! c "desk" v))
          (finally (d/close! c))))
      (let [c (open)]
        (try
          (d/transact! c [[:db/add 20 :team "West"]])
          (let [start (now) v (live/restore (d/db c) "desk" query) elapsed (- (now) start)]
            (assert (= [#{["West" n]} 0 0] [(:rows v) (:job-reads v) (:pages v)]))
            (println "Jobs" n "restore us" elapsed "owner reads" (:owner-reads v)
                     "job reads" (:job-reads v))
            (let [times (loop [i 0 v v times []]
                          (if (= i 100) (vec (sort times))
                            (let [t (now)
                                  r (d/transact! c [[:db/add (+ 100 i) :done true]])
                                  next (live/advance v r) us (- (now) t)]
                              (assert (= #{["West" (- n i 1)]} (:rows next)))
                              (recur (inc i) next (conj times us)))))]
              (println "100 checked writes with dashboard update, us p50/p95/p99"
                       (mapv #(nth times %) [49 94 98]))))
          (finally (d/close! c))))
      (finally (ec.io.files/rm-rf path) (ec.io.files/rm-rf (str path ".blobs"))))))

(doseq [n (if (= "1" (ec.sys/env "DATOM_SCALE")) [128 1024 8192] [128])]
  (trial n))
