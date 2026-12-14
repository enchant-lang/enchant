(ns example.mixed
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.change.current :as current] [datom.db :as db]))

;; Each commit changes the shared total and one of 31 jobs. Read both
;; immediately, then verify the whole relation after closing and reopening.
(def schema [{:db/ident :job/score :db/valueType :db.type/long}])
(def total 10000000)
(defn now [] (ec.core.time/monotonic-time :microsecond))
(defn connect [path] (d/connect-with (disk/open path {:layout :paged-ranges}) schema))
(defn clean [path] (ec.io.files/rm-rf path))
(defn job [i] (+ total 1 (mod (* 7 i) 31)))
(defn score [snapshot mode id]
  (if (= mode :entity)
    (:job/score (d/entity snapshot id))
    (if-let [pair (current/projected-values snapshot id :job/score)]
      (first (:values pair))
      (db/attr-value snapshot id :job/score))))
(defn summary [samples]
  (let [xs (vec (sort samples)) n (count xs)]
    [(nth xs (quot n 2)) (nth xs (quot (* 99 (dec n)) 100)) (last xs)]))
(def initial (mapv (fn [i] {:db/id (+ total i) :job/score 0}) (range 32)))
(defn run [mode n]
  (let [path (store/fresh-path ".mixed")
        steps (mapv (fn [i] [[:db/add total :job/score i] [:db/add (job i) :job/score (- i)]])
                    (range 1 (inc n)))
        expected (reduce (fn [m i] (assoc m total i (job i) (- i)))
                         (zipmap (map :db/id initial) (repeat 32 0)) (range 1 (inc n)))]
    (try
      (let [writer (connect path)
            result
            (try
              (d/transact! writer initial)
              (store/sync! (:store writer))
              (let [pinned (d/db writer)
                    start (now)
                    samples (mapv (fn [tx]
                                    (let [i (last (first tx)) id (second (second tx))
                                          begin (now)
                                          _ (d/transact! writer tx)
                                          _ (store/sync! (:store writer))
                                          written (now)
                                          snapshot (d/db writer)
                                          a (score snapshot mode total)
                                          b (score snapshot mode id)
                                          end (now)]
                                      (assert (= i a))
                                      (assert (= (- i) b))
                                      [(- written begin) (- end written)])) steps)
                    elapsed (- (now) start)]
                (assert (= 0 (score pinned mode total)))
                (assert (= 0 (score pinned mode (job n))))
                [elapsed (summary (mapv first samples)) (summary (mapv second samples))])
              (finally (d/close! writer)))
            before (now) reader (connect path) reopen (- (now) before)]
        (try
          (let [rows (d/q '[:find ?e ?score :where [?e :job/score ?score]] (d/db reader))]
            (assert (= 32 (count rows)))
            (assert (= expected (into {} rows)))
            (println mode :commits n :elapsed-us (first result)
                     :write-us (second result) :read-pair-us (nth result 2) :reopen-us reopen))
          (finally (d/close! reader))))
      (finally (clean path) (clean (str path ".blobs"))))))
(def steps (case (ec.sys/env "DATOM_COMMITS") "128" 128 "512" 512 32))
(def trials (case (ec.sys/env "DATOM_TRIALS") "3" 3 1))
(println "Write and read-pair times are [median p99 maximum] in microseconds.")
(when (> trials 1) (run :field 4) (run :entity 4))
(doseq [trial (range trials)]
  (doseq [mode (if (zero? (mod trial 2)) [:field :entity] [:entity :field])]
    (run mode steps)))
