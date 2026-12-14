(ns example.compact-copy
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.audit :as audit]))

;; Compare a counter's local history with its replicated history.
;; The source remains available to readers of old Datom transaction IDs.
(def p (a/causal-plan "time" {:hours :counter}))
(def path (store/fresh-path ".compact-copy"))
(defn open [name]
  (d/connect-with (disk/open (str path name) {:layout :paged-ranges}) a/schema))
(defn measure [c]
  (let [db (a/snapshot! c p)]
    {:edits (:high (a/head db p))
     :state-datoms (d/count-datoms (d/history db) :aevt :sync/state)
     :checkpoint-bytes (:bytes (disk/compact-ranges! (:store c)))}))

(def rounds (if (= "1" (ec.sys/env "DATOM_ROTATIONS")) 4 1))
(defn now [] (ec.core.time/monotonic-time :microsecond))
(defn rotate! [round offline]
  (let [original (open round) replacement (open (inc round))
        start (* 16 round) end (+ 16 start)]
    (try
      (let [edit (fn [i] (a/prepare (d/db original) p (str "shift-" i) [["job" :hours :add 1]]))
            first-id (:id (a/accept! original p (edit start)))
            pending (or offline (a/prepare (d/db original) p "offline" [["job" :hours :add 3]] first-id))]
        (doseq [i (range (inc start) end)] (a/accept! original p (edit i)))
        (let [db (a/snapshot! original p) cut (a/head db p)
              started (now) result (audit/compact-copy! db p cut replacement)
              elapsed (- (now) started)
              before (measure original) after (measure replacement)]
          (println "Original" before)
          (println "Replacement" after "copy including both audits (µs)" elapsed)
          (assert (= cut (:through result)))
          (assert (= end (:edits before) (:edits after)))
          (assert (= 1 (:state-datoms after)))
          (assert (= (a/changes! original p nil 64 131072)
                     (a/changes! replacement p nil 64 131072)))
          {:cut cut :offline pending}))
      (finally (d/close! original) (d/close! replacement)))))

(try
  (let [{:keys [cut offline]} (reduce (fn [last i] (rotate! i (:offline last))) nil (range rounds))
        replacement (open rounds) n (:high cut)]
    (try
      (assert (= #{["job" :hours n]} (:rows (audit/compare-cut (a/snapshot! replacement p) p))))
      (a/accept! replacement p offline)
      (assert (:duplicate (a/accept! replacement p offline)))
      (let [resumed (a/changes! replacement p cut 1 4096)
            delta (:delta (first (:batches resumed)))]
        (assert (= [[-1 ["job" :hours] n] [1 ["job" :hours] (+ n 3)]] delta))
        (println "Resuming at the saved cursor" delta))
      (finally (d/close! replacement))))
  (finally
    (doseq [i (range (inc rounds)) ext ["" ".blobs"]]
      (ec.io.files/rm-rf (str path i ext)))))
