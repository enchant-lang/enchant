(ns example.count-product
  "Count all job and slot combinations at desk seven without retaining pairs."
  (:require [datom :as d] [datom.query.live :as live] [datom.store :as store]
            [datom.store.durable :as disk]))

;; Without :with, Datalog deduplicates jobs before counting.
(def query '[:find (count ?job) :with ?slot
             :where [?job :job/desk 7] [?slot :slot/desk 7]])
(def schema (into live/schema
              [{:db/ident :job/desk :db/valueType :db.type/long :db/index true :live/track true}
               {:db/ident :slot/desk :db/valueType :db.type/long :db/index true :live/track true}]))
(def path (store/fresh-path ".hot-key"))
(defn open [] (d/connect-with (disk/open path {:layout :paged-ranges}) schema))
(defn timed [label f]
  (let [start (ec.core.time/monotonic-time :microsecond) view (f)
        elapsed (- (ec.core.time/monotonic-time :microsecond) start)]
    (println label (select-keys view [:rows :factors :visited :pages :probes]) "microseconds" elapsed)
    view))

(try
  (let [c (open)]
    (try
      ;; Every entity in these small bulk loads is new.
      (doseq [i (range 0 1024 128)]
        (d/load-facts! c (into [] (mapcat (fn [n] [[:db/add (+ 100 n) :job/desk 7]
                                                [:db/add (+ 2100 n) :slot/desk 7]]))
                               (range i (+ i 128)))))
      (let [v (timed "Build" #(live/materialize (d/db c) query))
            _ (assert (= :count-product (get-in v [:plan :strategy])))
            _ (assert (= #{[1048576]} (:rows v)))
            report (d/transact! c [[:db/retract 100 :job/desk 7] [:db/retract 2100 :slot/desk 7]])
            next (timed "Remove a job and a slot" #(live/advance v report))]
        (assert (= #{[1046529]} (:rows next)))
        (assert (= [0 2] [(:pages next) (:visited next)]))
        (live/save! c "desk" next)
        (let [saved (:live/checkpoint (d/entity (d/db c) [:live/key "desk"]))]
          (assert (not (contains? saved :groups)))
          (println "Checkpoint bytes including schema" (ec.data.bytes/size (ec.data.bytes/term-encode saved)))))
      (finally (d/close! c))))
  (let [c (open)]
    (try
      (let [recover #(live/restore (d/db c) "desk" query)
            v (timed "Reopen" recover)]
        (assert (= [1023 1023] (:factors v)))
        (assert (zero? (:pages v)))
        ;; Miss a transaction notification. Probe just the changed job at desk seven.
        (d/transact! c [[:db/add 100 :job/desk 7]])
        (let [fresh (timed "Recover missed change" recover)]
          (assert (= [1024 1023] (:factors fresh)))
          (assert (= [1 0 2] [(:visited fresh) (:pages fresh) (:probes fresh)]))))
      (finally (d/close! c))))
  (finally (ec.io.files/rm-rf path) (ec.io.files/rm-rf (str path ".blobs"))))
