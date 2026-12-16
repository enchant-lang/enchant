(ns example.proof.exports (:require [logic.lean.coverage :as coverage]))

(defn- emit! [row] (println (ec.data.json/encode row)))

(let [argv (ec.sys/argv)
      jobs? (= "--jobs" (first argv))
      [plan listing owners roots :as args] (if jobs? (rest argv) argv)]
  (when-not (= 4 (count args))
    (throw "Supply [--jobs] schedule compiled-tables maximum-owners target-roots"))
  (let [summary (coverage/export-plan plan listing (parse-long owners) (parse-long roots)
                                     (when jobs? emit!))]
    (emit! (if jobs? {:summary summary} summary))))
