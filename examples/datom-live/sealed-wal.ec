(ns example.sealed-wal
  "Compare a published group with a later write that never reached sync."
  (:require [ec.data.durable :as d]))

(def opts {:layout :paged-ranges :wal-mode :sealed})
(defn fresh [] (str (ec.sys/tmp-dir) "/seal-" (ec.sys/pid) "-" (ec.sys/unique-id)))
(defn clock [] (ec.core.time/monotonic-time :microsecond))

(defn publish! [h]
  (d/put! h "hours" "3" false)
  (d/put! h "stage" "confirmed" false)
  (d/sync! h)
  (d/commit! h [[:put "hours" "10"] [:delete "stage"]] false)
  (assert (= "10" (d/get h "hours")))
  (assert (not (d/synced? h)))
  (println "Live writer sees ten hours. Only three hours are confirmed."))

(defn recover! [dir]
  (let [h (d/open dir)]
    (try
      (assert (= :sealed (:wal-mode (d/stats h))))
      (assert (= [["hours" "3"] ["stage" "confirmed"]] (d/range h nil nil)))
      (d/put! h "hours" "10" true)
      (finally (d/close h))))
  (let [h (d/open dir)]
    (try
      (assert (= "10" (d/get h "hours")))
      (println "Recovered three hours. Retried and confirmed ten.")
      (finally (d/close h)))))

(defn sample! [sealed? group]
  (let [dir (fresh) h (d/open dir (if sealed? opts {:layout :paged-ranges}))]
    (try
      (let [start (clock)]
        (dotimes [i 64]
          (d/put! h (str i) "value" (zero? (mod (inc i) group))))
        (let [elapsed (- (clock) start)]
          (assert (d/synced? h))
          (println :sealed sealed? :writes 64 :group group :elapsed-us elapsed)))
      (finally (d/close h)))
    (let [r (d/open dir)]
      (try
        (assert (= 64 (count (d/range r nil nil))))
        (finally (d/close r) (ec.io.files/rm-rf dir))))))

(case (ec.sys/env "DATOM_SEAL_PHASE")
  "power-cut"
  (let [dir (ec.sys/env "DATOM_SEAL_DIR") h (d/open dir opts)]
    (publish! h)
    (ec.io.files/write (str dir "/ready") "yes")
    (ec.system.process/sleep 120000)
    (throw (ex-info "Expected guest power loss" {})))
  "recover" (recover! (ec.sys/env "DATOM_SEAL_DIR"))
  (let [dir (fresh)]
    (try
      (let [h (d/open dir opts)]
        (publish! h)
        ;; Simulate process loss in this disposable store only. The normal
        ;; public close path syncs and publishes every remaining write.
        (ec.io.fd/close (:wal @(:state h))))
      (recover! dir)
      (finally (ec.io.files/rm-rf dir)))
    (when (= "1" (ec.sys/env "DATOM_TIMINGS"))
      (doseq [group [1 8] sealed? [false true true false false true]]
        (sample! sealed? group)))))
