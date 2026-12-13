(ns durable.scale (:require [ec.data.durable :as d]))

(defn ms [] (ec.lang.time/monotonic-time :millisecond))
(defn key-of [i] (str "page-" (+ 1000000000000 i)))
(def payload (loop [v "x" i 15] (if (zero? i) v (recur (str v v) (dec i)))))
(defn benchmark [mib]
  (let [dir (str (ec.sys/tmp-dir) "/ranges-" (ec.sys/pid) "-" (ec.sys/unique-id))
        n (* 32 mib) start (ms) h (d/open dir {:layout :ranges :wal-budget 16777216})]
    (try
      (try
        (dotimes [i mib]
          (d/commit! h (mapv (fn [j] [:put (key-of (+ (* i 32) j)) payload]) (range 32)) false))
        (let [initial (d/checkpoint! h) elapsed (- (ms) start)
              _ (d/put! h (key-of (quot n 2)) "updated" true)
              t (ms) changed (d/checkpoint! h)]
          (assert (= n (:entries initial) (:entries changed)))
          (println {:rows n :load-ms elapsed :total-bytes (:bytes initial)
                    :update-ms (- (ms) t) :checkpoint-bytes-written (:written changed)}))
        (finally (d/close h)))
      (let [t (ms) h2 (d/open dir) opened (ms)]
        (try
          (assert (= "updated" (d/get h2 (key-of (quot n 2)))))
          (dotimes [i 128]
            (let [k (mod (* i 7919) n)]
              (when (not= k (quot n 2)) (assert (= payload (d/get h2 (key-of k)))))))
          (println {:open-ms (- opened t) :lookup-ms (- (ms) opened)})
          (finally (d/close h2))))
      (finally (ec.io.fs/rm-rf dir)))))
(benchmark (parse-long (or (ec.sys/env "MIB") "32")))
