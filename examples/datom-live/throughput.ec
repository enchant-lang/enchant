(ns example.throughput
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]))
(defn now [] (ec.core.time/monotonic-time :microsecond))
(defn open [path] (disk/open path {:layout :paged-ranges}))
(defn clean [path] (ec.io.files/rm-rf path))
(def schema [{:db/ident :job/score :db/valueType :db.type/long}
             {:db/ident :job/team :db/valueType :db.type/long}
             {:db/ident :job/name :db/valueType :db.type/string}])
(defn row [i]
  {:db/id (+ 10000000 i) :job/score (mod (* 17 i) 103)
   :job/team (mod i 8) :job/name (str "job-" i)})
(defn connect [path] (d/connect-with (open path) schema))
(defn run [mode n width]
  (let [path (store/fresh-path ".bench")
        batches (mapv (fn [i] (mapv row (range i (min n (+ i width))))) (map #(* % width) (range (quot (+ n (dec width)) width))))
        write (if (= :fresh mode) d/load-facts! d/transact!)]
    (try
      (let [c (connect path)
            ingest (try
                     (let [start (now)]
                       (doseq [batch batches]
                         (write c batch)
                         (store/sync! (:store c)))
                       (- (now) start))
                     (finally (d/close! c)))
            start (now) reader (connect path) reopened (now)]
        (try
          (let [db (d/db reader)
                samples (mapv (fn [j] (mod (* 31 j) n)) (range 16))
                before (now)
                results (mapv #(d/entity db (+ 10000000 %)) samples)
                after (now)]
            (doseq [[i actual] (mapv (fn [k] [(nth samples k) (nth results k)]) (range 16))]
              (assert (= (row i) (select-keys actual [:db/id :job/name :job/team :job/score]))))
            ;; Check the complete relation outside the read timer.
            (let [actual (d/q '[:find ?e ?score ?team ?name
                                :where [?e :job/score ?score] [?e :job/team ?team] [?e :job/name ?name]] db)
                  expected (set (map (fn [i] [(+ 10000000 i) (mod (* 17 i) 103) (mod i 8) (str "job-" i)])
                                     (range n)))]
              (assert (= n (count actual)))
              (assert (= expected (set actual))))
            (println mode :rows n :batch width :write-us ingest :reopen-us (- reopened start)
                     :read16-us (- after before))
            [ingest (- reopened start) (- after before)])
          (finally (d/close! reader))))
      (finally (clean path) (clean (str path ".blobs"))))))
;; Sync every transaction. Only use load-facts! with validated fresh IDs.
(defn stage-medians [rows]
  (let [mid (quot (count rows) 2)]
    (mapv (fn [column] (nth (sort (mapv #(nth % column) rows)) mid)) [0 1 2])))
(def size (case (ec.sys/env "DATOM_ROWS") "384" 384 "1536" 1536 96))
(def width (quot size 6))
(def cases (if (= "1" (ec.sys/env "DATOM_FRESH_ONLY"))
             [[:fresh width] [:fresh size]]
             [[:fresh width] [:fresh size] [:checked width] [:checked size]]))
(defn trial []
  (mapv (fn [[mode width]] (run mode size width)) cases))
(def trials (case (ec.sys/env "DATOM_TRIALS") "3" 3 "9" 9 1))
(if (> trials 1)
  (do
    (run :fresh 8 8)
    (let [results (mapv (fn [_] (trial)) (range trials))]
      (doseq [i (range (count cases))]
        (let [[mode width] (nth cases i)
              [write reopen reads] (stage-medians (mapv #(nth % i) results))]
          (println :median mode :rows size :batch width :write-us write
                   :reopen-us reopen :read16-us reads)))))
  (trial))
