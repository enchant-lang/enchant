(ns example.group-commit
  "Eight independent edit callers, one durable history, one incremental join."
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.change.dbsp.grouped :as g]
            [ec.data.durable :as durable] [clojure.string :as str]))

(def policy (a/plan "desk" {:owner :register :calendar :register}))
(def query (g/plan policy "availability" :owner :calendar))
(def opts {:layout :paged-ranges :wal-mode :sealed})
(defn clock [] (ec.core.time/monotonic-time :microsecond))
(defn edit [i]
  (a/envelope policy (str i)
    [(case i
       0 ["Ada" :calendar :put "free" []]
       1 ["Lin" :calendar :put "busy" []]
       [(str "job-" i) :owner :put (if (even? i) "Ada" "Lin") []])] nil))

(defn submit! [c e]
  (let [start (clock) r (a/accept! c policy e)]
    (assert (= (:id r) (:id e)))
    [(:position r) (:id r) (- (clock) start)]))

(defn run! [path width edits]
  (let [options (cond-> opts width (assoc :replica-group-size width))
        c (d/connect-with (disk/open path options) a/schema)
        publish durable/publish-end! seals (atom 0)]
    (try
      ;; Count only publications during the calls. Opening the database,
      ;; preparation, recovery and the join are outside the timer.
      (with-redefs [durable/publish-end! (fn [wal end] (publish wal end) (swap! seals inc))]
        (let [start (clock)
              receipts (into [] (mapcat
                          (fn [batch]
                            (let [jobs (mapv (fn [e] (Task/async #(submit! c e))) batch)]
                              (mapv #(Task/await % 30000) jobs)))) (partition-all 8 edits))
              elapsed (- (clock) start)]
          (assert (= (set (range 1 (inc (count edits)))) (set (map first receipts))))
          (assert (= (mapv :id edits) (mapv second receipts)))
          (println :width (or width :original) :edits (count edits) :seals @seals
                   :elapsed-us elapsed :slowest-us (apply max (map last receipts)))
          (let [ids (mapv second (sort-by first receipts))]
            (when (= "cut" (ec.sys/env "DATOM_GROUP_PHASE"))
              ;; Export the actual receipt order to the controller. Never close
              ;; or request another sync between acknowledgment and power loss.
              (ec.io.files/write (str path "/receipts") (str/join "," ids))
              (ec.system.process/sleep 120000)
              (throw (ex-info "Power cut missed" {})))
            ids)))
      (finally (d/close! c)))))

(defn verify! [path ids]
  (let [c (d/connect-with (disk/open path opts) a/schema)
        v (d/connect-with (disk/open (str path ".view") opts) g/schema)
        n (count ids) half (dec (quot n 2))]
    (try
      (let [page (a/changes! c policy nil 64 1048576)]
        (assert (= ids (mapv :id (:batches page)))))
      (assert (= n (get-in (g/advance! c v query 64 1048576 nil) [:through :high])))
      (assert (= 0 (:visited (g/advance! c v query 64 1048576 nil))))
      (let [counts (:counts (g/read! v query ["free" "busy"] n))]
        (assert (= {"free" half "busy" half} counts))
        (println :recovered n :assignments counts))
      (finally (d/close! v) (d/close! c)))))

(case (ec.sys/env "DATOM_GROUP_PHASE")
  "cut" (run! (ec.sys/env "DATOM_GROUP_DIR") 8 (mapv edit (range 8)))
  "recover" (let [ids (str/split (ec.sys/env "DATOM_GROUP_IDS") #",")]
              (assert (= (set (map (comp :id edit) (range 8))) (set ids)))
              (verify! (ec.sys/env "DATOM_GROUP_DIR") ids))
  (let [timed? (= "1" (ec.sys/env "DATOM_TIMINGS"))
        edits (mapv edit (range (if timed? 32 8)))]
    (doseq [width (if timed? [nil 1 8 1 8 nil 8 nil 1] [nil 1 8])]
      (let [path (store/fresh-path ".commit")]
        (try (verify! path (run! path width edits))
          (finally (doseq [suffix ["" ".blobs" ".view" ".view.blobs"]]
                     (ec.io.files/rm-rf (str path suffix)))))))))
