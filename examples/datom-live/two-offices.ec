(ns example.two-offices
  "Each office owns different facts. Both maintain the same private query."
  (:require [datom :as d] [datom.store :as store] [datom.store-durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.repair :as r]
            [datom.dbsp.grouped :as g]))

(def root (store/fresh-path ".offices"))
(def policy (a/plan "desk" {:task/owner :register :calendar/status :register}))
(def query (g/plan policy "workload" :task/owner :calendar/status))
(def groups ["free" "busy"])
(defn now [] (ec.lang.time/monotonic-time :millisecond))
(defn connect [name schema]
  (d/connect-with (disk/open (str root name) {:layout :paged-ranges :wal-budget 65536}) schema))
(defn office [name]
  {:name name :facts (connect name r/schema) :view (connect (str name "-counts") g/schema)})
(defn close! [site]
  (d/close! (:view site))
  (d/close! (:facts site)))
(defn refresh! [site n]
  (g/advance! (:facts site) (:view site) query 32 65536 nil)
  (:counts (g/read! (:view site) query groups n)))

(defn local! [site turn edits]
  (let [c (:facts site) nonce (str (:name site) "-" turn)
        edit (a/prepare (d/db c) policy nonce edits)
        receipt (a/accept! c policy edit)]
    (assert (not (:duplicate receipt)))
    (assert (:duplicate (a/accept! c policy edit)))
    (refresh! site (dec (* 2 turn)))))

(defn pull! [site peer turn]
  (let [name (:name peer) serve (r/serve (:facts peer) policy name 1)
        tick (r/service (:facts site) policy (fn [] [[name 1]]) (fn [_ _] serve) 32 65536)
        rows (tick 0)]
    (assert (:caught-up (r/progress nil rows)) (str rows))
    (refresh! site (* 2 turn))))

(defn both [f g]
  (let [left (Task/async f) right (Task/async g)]
    [(Task/await left 30000) (Task/await right 30000)]))

;; Independent reference for each local cut. A missing side of the join
;; contributes nothing until the first exchange.
(defn owner [i] (if (odd? i) "Ada" "Bo"))
(defn ada-status [i] (if (<= (mod (dec i) 4) 1) "free" "busy"))
(defn opposite [status] (if (= status "free") "busy" "free"))
(defn counts [task-turn calendar-turn]
  (let [empty-counts {"free" 0 "busy" 0} status (ada-status calendar-turn)]
    (if (zero? (min task-turn calendar-turn)) empty-counts
      (assoc empty-counts (if (= "Ada" (owner task-turn)) status (opposite status)) 1))))

(defn round! [east west i]
  (let [start (now)
        person (owner i) status (ada-status i)
        tasks [["job" :task/owner :put person]]
        calendars [["Ada" :calendar/status :put status]
                   ["Bo" :calendar/status :put (opposite status)]]
        local (both #(local! east i tasks) #(local! west i calendars))
        split (now)
        copy (Task/async #(disk/compact-ranges! (:store (:facts east))))
        results (both #(pull! east west i) #(pull! west east i))
        _ (Task/await copy 30000)
        expected (counts i i)]
    (assert (= [(counts i (dec i)) (counts (dec i) i)] local))
    (assert (= [expected expected] results))
    (println i :during-partition local :after-repair expected
             :write-and-project-ms (- split start) :repair-project-and-compact-ms (- (now) split))
    expected))

(defn exercise! [from n]
  (let [east (office "east") west (office "west")]
    (try
      (reduce (fn [_ i] (round! east west i)) nil (range from (inc n)))
      (finally (close! east) (close! west)))))

(defn recovered-ids [name expected n]
  (let [site (office name)]
    (try
      (assert (= expected (:counts (g/read! (:view site) query groups n))))
      (let [page (a/changes! (:facts site) policy nil 32 65536)
            ids (into #{} (map :id) (:batches page))]
        (assert (= (:through page) (:head page)))
        (assert (= n (count (:batches page)) (count ids)))
        (assert (= expected (refresh! site n)))
        ids)
      (finally (close! site)))))

(try
  (let [n (if (= "8" (ec.sys/env "DATOM_ROUNDS")) 8 2)
        half (quot n 2)
        _ (exercise! 1 half)
        _ (println "Reopening both offices and resuming their durable cursors.")
        expected (exercise! (inc half) n)]
    (assert (= (recovered-ids "east" expected (* 2 n))
               (recovered-ids "west" expected (* 2 n))))
    (println "Both durable views survived restart. Duplicate edits counted once."))
  (finally
    (doseq [name ["east" "west"] suffix ["" ".blobs" "-counts" "-counts.blobs"]]
      (ec.io.fs/rm-rf (str root name suffix)))))
