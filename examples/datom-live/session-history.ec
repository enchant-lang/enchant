(ns example.session-history
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.routing :as r]))

;; Small by default. The extended run goes beyond the old session limit.
(def n (if (= "extended" (ec.sys/env "DATOM_SESSION")) 4097 8))
(def p (a/causal-plan "timesheet" {:hours :counter}))
(def root (store/fresh-path ".history"))
(defn open [suffix schema]
  (d/connect-with (disk/open (str root suffix) {:layout :paged-ranges}) schema))
(defn now [] (ec.core.time/monotonic-time :millisecond))
(def edits [["job" :hours :add 1]])
(defn saved-bytes [client]
  (let [s (r/status client)]
    (assert (and (= 1 (count (:floor s))) (empty? (:pending s))))
    (ec.data.bytes/size (ec.data.bytes/term-encode s))))
(defn run! [start end expected]
  (let [source (open "source" a/schema) out (open "out" r/schema)
        node (r/local source p "desk" "local")
        client (r/client out p "daily" (fn [] {:epoch 1 :nodes [node]}) 1)]
    (try
      (let [base (a/snapshot! source p)
            _ (assert (= start (:high (a/head base p))))
            before (now)]
        ;; Counters have no observed cell tags. The outbox supplies every
        ;; causal predecessor, including the first one after reopening.
        (loop [i start size expected]
          (if (= i end)
            (let [db (:db (r/read! client [])) total (:value (a/inspect db p "job" :hours))]
              (assert (= end total (:high (a/head db p))))
              (assert (= size (saved-bytes client)))
              (when (pos? start)
                (r/stage-next! client base "entry-0" edits)
                (assert (= :idle (:status (r/deliver! client)))))
              (println :confirmed total :session-state-bytes size :elapsed-ms (- (now) before))
              size)
            (let [id (r/stage-next! client base (str "entry-" i) edits)
                  result (r/deliver! client)]
              (assert (and (= :confirmed (:status result)) (= id (:id result))))
              (when (zero? (mod (inc i) 256))
                (assert (= size (saved-bytes client)))
                (println :confirmed (inc i) :elapsed-ms (- (now) before)))
              (recur (inc i) (or size (saved-bytes client)))))))
      (finally (d/close! source) (d/close! out)))))

(try
  (let [size (run! 0 (dec n) nil)]
    (println "Reopening the source and outbox.")
    (run! (dec n) n size))
  (finally
    (doseq [name ["source" "out"] suffix ["" ".blobs"]]
      (ec.io.files/rm-rf (str root name suffix)))))
