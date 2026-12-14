(ns example.online-maintenance
  "Time a synced transaction launched as compaction starts copying rows."
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [ec.data.ranges :as ranges]))

(def schema [{:db/ident :job/score :db/valueType :db.type/long}])
(def id 10000000)
(defn now [] (ec.core.time/monotonic-time :microsecond))
(defn connect [path] (d/connect-with (disk/open path {:layout :paged-ranges}) schema))
(defn score [db] (:job/score (d/entity db id)))

(defn change! [c i]
  (let [start (now)]
    (d/transact! c [[:db/add id :job/score i]])
    (store/sync! (:store c))
    (assert (= i (score (d/db c))))
    [start (now)]))

(defn compete! [c i]
  (let [s (:store c) stage ranges/stage! job (atom nil)
        start (now)]
    ;; Instrument the beginning of the full scan. No sleeps or extra
    ;; waits in the copy loop. Only the benchmark redefines this function.
    (with-redefs [ranges/stage!
                  (fn [dir snap delta tomb locate visit rebuild? paged?]
                    (stage dir snap delta tomb locate
                           (fn [emit]
                             (reset! job (Task/async #(change! c i)))
                             (visit emit))
                           rebuild? paged?))]
      (disk/compact-ranges! s))
    (let [published (now)
          [begin end] (Task/await @job 15000)]
      (assert (= i (score (d/db c))))
      (println i :compaction-us (- published start) :transaction-us (- end begin)
               :completed-before-return? (< end published))
      (< end published))))

(let [path (store/fresh-path ".online")]
  (try
    (let [c (connect path)]
      (try
        (d/transact! c (mapv (fn [n] {:db/id (+ id n) :job/score 0}) (range 512)))
        (disk/checkpoint! (:store c))
        (let [pinned (d/db c)
              early (transduce (map #(if (compete! c %) 1 0)) + 0 (range 1 6))]
          (assert (= 0 (score pinned)))
          (println early "of 5 synced transactions finished before compaction returned."))
        (finally (d/close! c))))
    (let [reader (connect path)]
      (try
        (assert (= 5 (score (d/db reader))))
        (disk/checkpoint! (:store reader))
        (assert (zero? (:wal-bytes (disk/stats (:store reader)))))
        (assert (= 5 (score (d/db reader))))
        (println "Pinned view, recovery and quiet checkpoint verified.")
        (finally (d/close! reader))))
    (finally (ec.io.files/rm-rf path) (ec.io.files/rm-rf (str path ".blobs")))))
