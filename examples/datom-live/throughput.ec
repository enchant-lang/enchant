(ns example.throughput
  (:require [datom :as d] [datom.store :as store] [datom.store-durable :as disk]))
(defn now [] (ec.lang.time/monotonic-time :microsecond))
(defn open [path] (disk/open path {:layout :paged-ranges}))
(defn clean [path] (ec.io.fs/rm-rf path))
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
            (assert (= n (count (d/q '[:find ?e :where [?e :job/score ?v]] db))))
            (println mode :rows n :batch width :write-us ingest :reopen-us (- reopened start)
                     :read16-us (- after before)))
          (finally (d/close! reader))))
      (finally (clean path) (clean (str path ".blobs"))))))
;; Sync every transaction. Only use load-facts! with validated fresh IDs.
(doseq [mode [:fresh :checked] width [16 96]] (run mode 96 width))
