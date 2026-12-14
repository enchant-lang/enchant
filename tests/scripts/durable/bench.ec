(ns durable.bench (:require [ec.data.durable :as d] [ec.data.store :as old]))
(defn micros [] (ec.core.time/monotonic-time :microsecond))
(defn trial [label open! batch! checkpoint! lookup close!]
  (let [dir (str (ec.sys/tmp-dir) "/bench-" (ec.sys/pid) "-" label "-" (ec.sys/unique-id))
        n (parse-long (or (ec.sys/env "ROWS") "10000"))
        h (open! dir)
        begin (micros)]
    (dotimes [i (quot n 100)]
      (batch! h (mapv (fn [j] [:put (str "k" (+ (* i 100) j)) "0123456789abcdef"]) (range 100)) true))
    (let [written (micros) _ (checkpoint! h) compacted (micros)
          _ (close! h) h2 (open! dir) opened (micros)
          timings (sort (mapv (fn [i]
                                (let [key (str "k" (mod (* i 7919) n)) t (micros)]
                                  (assert (= "0123456789abcdef" (lookup h2 key)))
                                  (- (micros) t))) (range 1000)))]
      (println label {:rows n :write-us (- written begin) :checkpoint-us (- compacted written)
                      :reopen-us (- opened compacted) :get-p50-us (nth timings 500)
                      :get-p99-us (nth timings 990)})
      (close! h2)
      (ec.io.files/rm-rf dir))))
(trial "legacy" old/open old/commit! old/checkpoint! old/get old/close)
(trial "durable" d/open d/commit! d/checkpoint! d/get d/close)
