(ns example.resume
  (:require [datom :as d] [datom.store.durable :as disk]
            [datom.replica.repair :as r] [datom.replica.attributes :as a]))

;; Two histories claim the same source identity. Only the first is genuine.
(def p (a/plan "desk" {:hours :counter}))
(def root (str (ec.sys/tmp-dir) "/resume-" (ec.sys/pid) "-" (ec.sys/unique-id)))
(defn open [name] (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) r/schema))
(defn hours [c] (:value (a/inspect (d/db c) p "task" :hours)))
(defn pull [target resolve]
  (try (r/round! target p resolve "west" 1 2 8192)
       (catch e (or (:kind (ex-data e)) (throw e)))))

(let [west (open "-west") fork (open "-fork")
      good (r/serve west p "west" 1) bad (r/serve fork p "west" 1)]
  (try
    (doseq [[source n] [[west 1] [west 2] [fork 10] [fork 20]]]
      (a/accept! source p (a/prepare (d/db source) p (str n) [["task" :hours :add n]])))
    ;; Lose authorization partway through a two-edit page.
    (let [east (open "-east")]
      (try
        (assert (= :revoked (pull east (fn [_ _] (when (nil? (hours east)) good)))))
        (assert (= 1 (hours east)))
        (println "Interrupted after the first edit. Hours" (hours east))
        (finally (d/close! east))))
    (let [east (open "-east")]
      (try
        (assert (= :diverged (pull east (fn [_ _] bad))))
        (assert (= 1 (hours east)))
        (println "Rejected the replacement history after restart.")
        (let [reply (pull east (fn [_ _] good))
              log (a/changes! east p nil 4 8192)]
          (assert (= [2 0 1] [(:through reply) (:pending reply) (count (:changes reply))]))
          (assert (= [1 2] (mapv :position (:batches log))))
          (assert (= 3 (hours east)))
          (println "Resumed with one edit. Hours" (hours east))
          (println "Durable signed changes" (mapv :delta (:batches log))))
        (finally (d/close! east))))
    (finally
      (d/close! west) (d/close! fork)
      (doseq [name ["-west" "-east" "-fork"] ext ["" ".blobs"]]
        (ec.io.files/rm-rf (str root name ext))))))
