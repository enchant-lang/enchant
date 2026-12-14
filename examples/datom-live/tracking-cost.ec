(ns example.tracking-cost
  "Should a dashboard pay for recent-change tracking? Compare the same edits both ways."
  (:require [datom :as d] [datom.query.live :as live] [datom.store :as store]
            [datom.store.durable :as disk]))

(def query '[:find (count ?j) :with ?s :where [?j :job/desk 7] [?s :slot/desk 7]])
(defn now [] (ec.core.time/monotonic-time :microsecond))
(def gaps [1 8 32 33 64])
(def edits (mapv #(vector [:db/add (+ 100 %) :job/desk 8]) (range 64)))

(defn write! [c]
  ;; Start with 512 jobs and one slot. Move a different job in each commit.
  (d/transact! c [[:db/add 90 :slot/desk 7]])
  (doseq [i (range 0 512 128)]
    (d/load-facts! c (mapv #(vector :db/add (+ 100 %) :job/desk 7) (range i (+ i 128)))))
  (let [s (:store c) before (disk/stats s) initial (d/basis-t (d/db c)) start (now)
        positions (mapv #(:tx (d/transact! c %)) edits)
        elapsed (- (now) start) after (disk/stats s)]
    (assert (apply < (into [initial] positions)))
    [elapsed (- (:wal-bytes after) (:wal-bytes before))
     (- (:keys after) (:keys before)) positions initial (- (:wal-records after) (:wal-records before))]))

(defn recover [db tracked? positions initial gap]
  ;; Known counts at each saved position follow directly from the workload.
  (let [t (if (= gap 64) initial (nth positions (- 63 gap)))
        checkpoint [t (+ 448 gap) 1]
        start (now) view (live/resume-product db query checkpoint)
        elapsed (- (now) start)]
    (assert (= [448 1] (:factors view)))
    (assert (= #{[448]} (:rows view)))
    (if (and tracked? (<= gap 32))
      (assert (= [0 (* 2 gap) gap] [(:pages view) (:probes view) (:visited view)]))
      (assert (and (pos? (:pages view)) (zero? (:probes view)))))
    elapsed))

(defn trial [tracked?]
  (let [path (store/fresh-path ".tracking")
        job {:db/ident :job/desk :db/valueType :db.type/long :db/index true}
        schema [(if tracked? (assoc job :live/track true) job)
                {:db/ident :slot/desk :db/valueType :db.type/long :db/index true}]
        open #(d/connect-with (disk/open path {:layout :paged-ranges}) schema)]
    (try
      (let [writer (open)
            [us bytes keys positions initial frames] (try (write! writer) (finally (d/close! writer)))
            reader (open)]
        (try
          (let [db (d/db reader)]
            (assert (= #{[448]} (d/q query db)))
            (println :tracking tracked? :write-us us :wal-bytes bytes :new-keys keys :frames frames
                     :resume-us (mapv #(recover db tracked? positions initial %) gaps)))
          (finally (d/close! reader))))
      (finally (ec.io.files/rm-rf path) (ec.io.files/rm-rf (str path ".blobs"))))))

(println "64 synced edits. Resume times after reopening, by number of missed edits" gaps)
(dotimes [i (parse-long (or (ec.sys/env "DATOM_TRIALS") "1"))]
  (trial (odd? i))
  (trial (even? i)))
