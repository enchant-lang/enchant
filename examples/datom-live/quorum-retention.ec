(ns example.quorum-retention
  "Compare how much a replacement reads after the same sequence of shifts."
  (:require [datom :as d] [datom.store.durable :as disk]
            [datom.replica.apply :as log] [datom.replica.ballot :as b]
            [datom.change.dbsp.counts :as counts] [datom.change.dbsp.publication :as pub]))

(def names ["east" "witness" "west"])
(def plan (counts/plan "desk" [1]))
(def width 4)
(def timed? (= "1" (ec.sys/env "DATOM_TIMINGS")))
(def batches (if timed? 128 16))
(defn now [] (ec.core.time/monotonic-time :microsecond))

;; Hold the join support constant. Each new task replaces the previous
;; one. There are always two possible slots, so each answer must be two.
(defn step [worker previous]
  (let [{:keys [position receipt]} (:pin previous)
        task (inc position)
        changes (cond-> [[1 task 1]] (pos? position) (conj [1 position -1]))
        slots (if (zero? position) [[1 7 1] [1 8 1]] [])
        next ((:publish! worker) ["desk" task receipt changes slots])]
    (assert (= [2] (:totals next)))
    next))

(defn measure! [group]
  (let [root (str (ec.sys/tmp-dir) "/retention-" (ec.sys/pid) "-" (ec.sys/unique-id))
        open (fn [name schema]
               (d/connect-with (disk/open (str root "/" name) {:layout :paged-ranges}) schema))
        voters (mapv #(open % b/schema) names)
        [east witness west] (mapv b/local voters names)
        source (open "writer" counts/schema) copy (open "reader" counts/schema)
        stats #(disk/stats (:store (first voters)))]
    (try
      (doseq [i (range 3)] (b/enroll! (nth voters i) group (nth names i)))
      (let [from (b/directory group [east witness])
            to (b/directory group [west witness])
            writer (log/handoff! source "desk" 0 nil "writer")
            reader (log/handoff! copy "desk" 0 nil "reader")
            active (pub/count-worker from plan source writer 1 :cpu)
            start ((:follow! active)) initial (stats)
            t0 (now)
            end (reduce (fn [prior _] (step active prior)) start (range batches))
            t1 (now)
            storage (stats)
            ;; West has no cached receipts. Only the witness bridges the two pairs.
            t2 (now)
            base (if (:window group) (pub/seed-counts! to plan copy reader (inc width)) (:pin start))
            worker (pub/count-worker to plan copy reader 3 :cpu)
            recovered (loop []
                        (let [state ((:follow! worker))]
                          (if (zero? (:pending state)) state (recur))))
            t3 (now)
            replay (- batches (:position base))]
        (assert (= end recovered))
        (assert (= replay (if (:window group) width batches)))
        (println (:name group) "batches" batches "replayed" replay
                 "added voter keys" (- (:keys storage) (:keys initial)))
        (when timed?
          (println "Publish us" (- t1 t0) "Recover us" (- t3 t2)
                   "Voter WAL bytes added" (- (:wal-bytes storage) (:wal-bytes initial))))
        (:pin recovered))
      (finally
        (doseq [db (into voters [source copy])] (d/close! db))
        (ec.io.files/rm-rf root)))))

(let [history (measure! (b/group "full" names))
      latest (measure! (b/count-group "bounded" names width))]
  (assert (= history latest))
  (println "Same receipt and two matches on West."))
