(ns example.parallel-repair
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.repair :as r]))

;; Four independently written timesheets. Simulate one slow connection
;; and three ordinary ones. Both destinations start empty.
(def p (a/causal-plan "timesheets" {:hours :counter}))
(def root (store/fresh-path ".timesheets"))
(def names ["north" "south" "east" "west"])
(def peers (mapv (fn [name] [name 1]) names))
(defn now [] (ec.core.time/monotonic-time :millisecond))
(defn open [name] (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) r/schema))
(def sources (mapv open names))

(defn connection [source name]
  (let [serve (r/serve source p name 1)]
    (fn [request]
      (ec.system.process/sleep (if (= name "north") 240 80))
      (serve request))))

(defn trial [label width endpoints authors]
  (let [target (open label)
        discover (fn [] peers)
        resolve-peer (fn [name epoch] (get endpoints [name epoch]))
        tick (if (= width 1)
               (r/service target p discover resolve-peer 1 4096)
               (r/parallel-service target p discover resolve-peer 1 4096 width))]
    (try
      (let [start (now) rows (tick 0) elapsed (- (now) start)
            ;; Discovery order is useful for reporting lag. The durable
            ;; destination log is what an incremental query must consume.
            page (a/changes! target p nil 4 16384)
            commits (mapv #(get authors (:id %)) (:batches page))
            hours (:value (a/inspect (d/db target) p "job" :hours))
            bytes (reduce + 0 (map :bytes rows))]
        (assert (:caught-up (r/progress nil rows)))
        (assert (= names (mapv #(first (:peer %)) rows)))
        (assert (= (set names) (set commits)))
        (assert (= 15 hours))
        (println label "commit order" commits "hours" hours "wire bytes" bytes "elapsed ms" elapsed)
        ;; A second pull from all four peers must produce no more deltas.
        (assert (:caught-up (r/progress nil (tick 1))))
        (assert (empty? (:batches (a/changes! target p (:through page) 4 16384))))
        bytes)
      (finally (d/close! target)))))

(try
  (let [edits (mapv (fn [c name hours]
                      (a/prepare (d/db c) p name [["job" :hours :add hours]]))
                    sources names [1 2 4 8])
        authors (zipmap (map :id edits) names)
        endpoints (zipmap peers (mapv connection sources names))]
    (doseq [i (range 4)] (a/accept! (nth sources i) p (nth edits i)))
    (println "Simulated waits in milliseconds" [240 80 80 80])
    (let [serial (trial "serial" 1 endpoints authors)
          parallel (trial "parallel" 2 endpoints authors)]
      (assert (= serial parallel))))
  (finally
    (doseq [c sources] (d/close! c))
    (doseq [name (into names ["serial" "parallel"]) suffix ["" ".blobs"]]
      (ec.io.files/rm-rf (str root name suffix)))))
