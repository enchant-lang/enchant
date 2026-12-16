(ns example.rollup
  "Move every open job to a new team without reading each job again."
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.query.live :as live]))

(def query '[:find ?team (sum ?amount) :with ?job
             :where [?job :job/amount ?amount] [?job :job/owner ?person]
                    [?person :person/team ?team] [:not [?job :job/done true]]])
(def schema (into live/schema
              [{:db/ident :job/amount :db/valueType :db.type/long :live/track true}
               {:db/ident :job/owner :db/valueType :db.type/ref :live/track true}
               {:db/ident :person/team :db/valueType :db.type/string :live/track true}
               {:db/ident :job/done :db/valueType :db.type/boolean :live/track true}]))
(def path (store/fresh-path ".rollup"))
(defn open [] (d/connect-with (disk/open path {:layout :paged-ranges}) schema))
(defn timed [label f]
  (let [start (ec.core.time/monotonic-time :microsecond)
        v (f) us (- (ec.core.time/monotonic-time :microsecond) start)]
    (println label (select-keys v [:rows :job-reads :owner-reads :pages]) :us us)
    v))

(try
  (let [c (open)]
    (try
      (d/transact! c [[:db/add 20 :person/team "North"]])
      (doseq [i (range 0 1024 128)]
        (d/load-facts! c (into [] (mapcat (fn [e] [[:db/add e :job/owner 20]
                                                   [:db/add e :job/amount 5]]))
                               (range (+ 100 i) (+ 228 i)))))
      (let [v (timed "Build" #(live/materialize (d/db c) query))]
        (assert (= :reference-rollup (get-in v [:plan :strategy])))
        (assert (= {20 [1024 5120]} (get-in v [:rollup :owners])))
        (assert (nil? (:groups v)))
        (live/save! c "hours" v)
        (let [saved (:live/checkpoint (d/entity (d/db c) [:live/key "hours"]))]
          (println "Checkpoint bytes including schema" (ec.data.bytes/size (ec.data.bytes/term-encode saved)))))
      (finally (d/close! c))))
  (let [c (open)]
    (try
      ;; A replacement reader missed the rename while offline.
      (d/transact! c [[:db/add 20 :person/team "West"]])
      (let [v (timed "Restore after rename" #(live/restore (d/db c) "hours" query))]
        (assert (= [#{["North" 5120]} #{["West" 5120]} 0 0]
                   [(:removed v) (:added v) (:job-reads v) (:pages v)]))
        ;; Both sides of the join change at once. Count the finished job once.
        (let [r (d/transact! c [[:db/add 100 :job/done true] [:db/add 20 :person/team "East"]])
              next (timed "Close one job and move everyone" #(live/advance v r))]
          (assert (= [#{["East" 5115]} 2] [(:rows next) (:job-reads next)]))
          ;; Outlive the 32 recent changes. The owner still holds the subtotal.
          (doseq [i (range 33)]
            (d/transact! c [[:db/add 20 :person/team (str "Team-" i)]]))
          (let [v (timed "After 33 renames" #(live/catch-up next (d/db c)))]
            (assert (= [#{["East" 5115]} #{["Team-32" 5115]} 0 1 0]
                       [(:removed v) (:rows v) (:job-reads v) (:owner-reads v) (:pages v)])))))
      (finally (d/close! c))))
  (finally (ec.io.files/rm-rf path) (ec.io.files/rm-rf (str path ".blobs"))))
