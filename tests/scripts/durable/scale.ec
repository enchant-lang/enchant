(ns durable.scale (:require [ec.data.durable :as d]))

(defn ms [] (ec.core.time/monotonic-time :millisecond))
(defn key-of [i] (str "page-" (+ 1000000000000 i)))
(def payload (loop [v "x" i 15] (if (zero? i) v (recur (str v v) (dec i)))))
;; The key suffix makes exchanging two otherwise valid payloads detectable.
(def padding (ec.str/binary-part payload 0 (- 32768 (ec.str/byte-size (key-of 0)))))
(defn value-of [i] (str padding (key-of i)))

(defn verify-sequence! [h n]
  (let [seen (atom 0)]
    (d/visit h nil nil false
      (fn [k v]
        (let [i @seen]
          (assert (zero? (ec.data.bytes/compare (key-of i) k)))
          (assert (zero? (ec.data.bytes/compare (if (= i (quot n 2)) "updated" (value-of i)) v)))
          (swap! seen inc)
          true)))
    (assert (= n @seen))))

(defn benchmark [mib]
  (assert (and (int? mib) (pos? mib)))
  (let [dir (str (ec.sys/tmp-dir) "/ranges-" (ec.sys/pid) "-" (ec.sys/unique-id))
        n (* 32 mib) start (ms) h (d/open dir {:layout :paged-ranges :wal-budget 16777216})]
    (try
      (try
        (dotimes [i mib]
          (d/commit! h (mapv (fn [j] (let [k (+ (* i 32) j)] [:put (key-of k) (value-of k)])) (range 32)) false))
        (let [initial (d/checkpoint! h) elapsed (- (ms) start)
              _ (d/put! h (key-of (quot n 2)) "updated" true)
              t (ms) changed (d/checkpoint! h)]
          (assert (= n (:entries initial) (:entries changed)))
          (assert (= :paged-ranges (:layout (d/stats h))))
          (assert (< (:written changed) 65536))
          (println {:rows n :load-ms elapsed :total-bytes (:bytes initial)
                    :update-ms (- (ms) t) :checkpoint-bytes-written (:written changed)}))
        (finally (d/close h)))
      (let [t (ms) h2 (d/open dir) opened (ms)]
        (try
          (assert (= "updated" (d/get h2 (key-of (quot n 2)))))
          (dotimes [i 128]
            (let [k (mod (* i 7919) n)]
              (when (not= k (quot n 2)) (assert (= (value-of k) (d/get h2 (key-of k)))))))
          (println {:open-ms (- opened t) :lookup-ms (- (ms) opened)})
          (let [start (ms)]
            (verify-sequence! h2 n)
            (println {:verified-rows n :full-read-ms (- (ms) start)}))
          (finally (d/close h2))))
      (finally (ec.io.files/rm-rf dir)))))
(benchmark (parse-long (or (ec.sys/env "MIB") "32")))
