(ns example.maintenance
  "Measure foreground maintenance while retaining an old Datom view."
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [ec.data.durable :as durable]))

(def schema [{:db/ident :job/score :db/valueType :db.type/long}])
(def total 10000000)
(def ids (mapv #(+ total %) (range 32)))
(defn job [i] (+ total 1 (mod (* 7 i) 31)))
(defn connect [path] (d/connect-with (disk/open path {:layout :paged-ranges}) schema))
(defn now [] (ec.core.time/monotonic-time :microsecond))
(defn score [db id] (:job/score (d/entity db id)))
(defn verify! [db expected]
  (let [rows (d/q '[:find ?e ?n :where [?e :job/score ?n]] db)]
    (assert (= 32 (count rows)))
    (assert (= expected (into {} rows)))))

(defn write! [c i]
  (let [id (job i)
        t (now)
        _ (d/transact! c [[:db/add total :job/score i] [:db/add id :job/score (- i)]])
        _ (store/sync! (:store c))
        written (now)
        view (d/db c)
        pair [(score view total) (score view id)]
        read-at (now)]
    (assert (= [i (- i)] pair))
    [(- written t) (- read-at written)]))

(defn summary [xs]
  (let [ordered (vec (sort xs)) n (count xs)]
    [(nth ordered (quot n 2)) (nth ordered (quot (* 99 (dec n)) 100)) (last ordered)]))

(defn maintain! [c turn]
  (let [s (:store c)
        compact? (zero? (mod turn 4))
        before (disk/stats s)
        start (now)
        result (if compact? (disk/compact-ranges! s) (disk/checkpoint! s))
        pause (- (now) start)
        after (disk/stats s)]
    (assert (= (:keys before) (:entries result) (:keys after)))
    (assert (zero? (:wal-bytes after)))
    (when compact? (assert (zero? (:reclaimable-bytes after))))
    (println turn (if compact? :compact :checkpoint)
             :pause-us pause :wal-bytes (:wal-bytes before) :written (:written result)
             :size (:bytes result) :reclaimable (:reclaimable-bytes after))
    [pause (:written result) (:wal-bytes before)]))

(defn exercise! [c rounds]
  (let [initial (zipmap ids (repeat 32 0))
        s (:store c)]
    (d/transact! c (mapv (fn [e] {:db/id e :job/score 0}) ids))
    (disk/checkpoint! s)
    (let [pinned (d/db c)
          batches (mapv (fn [turn]
                          (let [last-i (* turn 16)
                                times (mapv #(write! c %) (range (- last-i 15) (inc last-i)))
                                maintenance (maintain! c turn)]
                            (assert (= 0 (score pinned total)))
                            (assert (= 0 (score pinned (job last-i))))
                            (assert (= last-i (score (d/db c) total)))
                            [times maintenance])) (range 1 (inc rounds)))
          samples (into [] (mapcat first) batches)
          pauses (mapv second batches)
          expected (reduce (fn [m i] (assoc m total i (job i) (- i))) initial (range 1 (inc (* rounds 16))))]
      (verify! pinned initial)
      (verify! (d/db c) expected)
      (assert (= (:keys (disk/stats s)) (:entries (durable/verify-ranges! (:handle s)))))
      (println "Microseconds [median p99 max]" :commits (count samples)
               :write (summary (mapv first samples)) :read-pair (summary (mapv second samples)))
      (println :maintenance-us (transduce (map first) + 0 pauses)
               :written (transduce (map second) + 0 pauses)
               :wal-bytes (transduce (map last) + 0 pauses))
      expected)))

(let [path (store/fresh-path ".maintenance")
      rounds (case (ec.sys/env "DATOM_ROUNDS") "32" 32 "16" 16 8)]
  (try
    (let [c (connect path)
          expected (try (exercise! c rounds) (finally (d/close! c)))
          reader (connect path)]
      (try (verify! (d/db reader) expected)
           (println "Pinned, current and reopened scores verified.")
           (finally (d/close! reader))))
    (finally (ec.io.files/rm-rf path) (ec.io.files/rm-rf (str path ".blobs")))))
