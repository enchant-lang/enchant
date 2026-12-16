(ns example.online-maintenance
  "Launch synced writes as compaction starts copying rows."
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [ec.data.ranges :as ranges]))

(def schema [{:db/ident :job/score :db/valueType :db.type/long}])
(def id 10000000)
(def extended? (= "extended" (ec.sys/env "DATOM_MAINTENANCE")))
(def rounds (if extended? 32 5))
(def batch (if extended? 16 1))
(defn now [] (ec.core.time/monotonic-time :microsecond))
(defn connect [path] (d/connect-with (disk/open path {:layout :paged-ranges}) schema))
(defn target [mode i] (if (= mode :hot) id (+ id (mod (* 73 i) 512))))

(defn change! [c mode i]
  (let [e (target mode i) start (now)]
    (d/transact! c [[:db/add e :job/score i]])
    (store/sync! (:store c))
    (let [end (now)]
      (assert (= i (:job/score (d/entity (d/db c) e))))
      [start end])))

(defn compete! [c mode offset]
  (let [s (:store c) stage ranges/stage! job (atom nil)
        start (now)]
    ;; Start one foreground stream when the compactor starts copying.
    (with-redefs [ranges/stage!
                  (fn [dir snap delta tomb locate visit rebuild? paged?]
                    (stage dir snap delta tomb locate
                           (fn [emit]
                             (assert (nil? @job))
                             (reset! job (Task/async #(mapv (partial change! c mode)
                                                       (range offset (+ offset batch)))))
                             (visit emit))
                           rebuild? paged?))]
      (disk/compact-ranges! s))
    (let [published (now)
          timings (Task/await @job 15000)]
      (assert (= batch (count timings)))
      {:copy (- published start)
       :early (count (filter #(< (second %) published) timings))
       :writes (mapv (fn [[begin end]] (- end begin)) timings)})))

(defn verify! [db expected]
  (assert (= expected (into {} (d/q '[:find ?e ?v :where [?e :job/score ?v]] db)))))

(defn report [mode runs]
  (let [writes (vec (sort (mapcat :writes runs))) n (count writes)]
    (println mode :synced n :completed-before-return (transduce (map :early) + 0 runs)
             :write-us {:p50 (nth writes (quot (dec n) 2))
                        :p99 (nth writes (quot (* 99 n) 100)) :max (last writes)}
             :max-compaction-us (apply max (map :copy runs)))))

(doseq [mode (if extended? [:hot :spread] [:hot])]
  (let [path (store/fresh-path ".online")
        initial (into {} (map #(vector (+ id %) 0)) (range 512))
        expected (reduce (fn [m i] (assoc m (target mode i) i))
                         initial (range 1 (inc (* rounds batch))))]
    (try
      (let [c (connect path)]
        (try
          (d/transact! c (mapv (fn [n] {:db/id (+ id n) :job/score 0}) (range 512)))
          (disk/checkpoint! (:store c))
          (let [pinned (d/db c)
                runs (mapv #(compete! c mode (inc (* batch %))) (range rounds))]
            (verify! pinned initial)
            (verify! (d/db c) expected)
            (report mode runs))
          (finally (d/close! c))))
      (let [reader (connect path)]
        (try
          (verify! (d/db reader) expected)
          (disk/checkpoint! (:store reader))
          (assert (zero? (:wal-bytes (disk/stats (:store reader)))))
          (verify! (d/db reader) expected)
          (println "Pinned view, recovery and quiet checkpoint verified.")
          (finally (d/close! reader))))
      (finally (ec.io.files/rm-rf path) (ec.io.files/rm-rf (str path ".blobs"))))))
