(ns example.budget
  "How much of a recent checkpoint must the next budget drain write again?"
  (:require [ec.data.durable :as d] [ec.data.ranges :as ranges]))

(defn now [] (ec.core.time/monotonic-time :microsecond))
(defn key-of [n] (str "job-" (+ 10000 n)))
(def budget 540000)
(def value (apply str (repeat 1024 "v")))
(def next-value (apply str (repeat 32768 "x")))

(defn run! []
  (let [dir (str (ec.sys/tmp-dir) "/budget-" (ec.sys/pid) "-" (ec.sys/unique-id))
        stage ranges/stage! writes (atom [])]
    (try
      (let [h (d/open dir {:layout :paged-ranges :wal-budget budget})]
        (try
          (d/commit! h (mapv (fn [i] [:put (key-of i) value]) (range 512)))
          ;; Arrange for a small update to land between staging and publication.
          (with-redefs [ranges/stage!
                        (fn [& args]
                          (let [result (apply stage args)]
                            (swap! writes conj (:written result))
                            (when (= 1 (count @writes))
                              (d/put! h (key-of 3) "updated" true))
                            result))]
            (d/checkpoint! h)
            (let [used (:wal-bytes (d/stats h)) start (now)]
              (d/put! h "next" next-value true)
              (let [elapsed (- (now) start)]
                (assert (< used budget (+ used 32768)))
                (assert (= 2 (count @writes)))
                (assert (< (* 4 (second @writes)) (first @writes)))
                (assert (= 1 (:wal-records (d/stats h))))
                (println :wal-before used :checkpoint-bytes (first @writes)
                         :drain-bytes (second @writes) :synced-write-us elapsed))))
          (finally (d/close h))))
      (let [r (d/open dir)]
        (try
          (assert (= 513 (:keys (d/stats r))))
          (doseq [i (range 512)]
            (assert (= (if (= i 3) "updated" value) (d/get r (key-of i)))))
          (assert (= next-value (d/get r "next")))
          (finally (d/close r))))
      (finally (ec.io.files/rm-rf dir)))))

(dotimes [_ 3] (run!))
(println "All 513 keys verified after each reopen.")
