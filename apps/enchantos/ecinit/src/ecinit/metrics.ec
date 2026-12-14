(ns ecinit.metrics
  "Parse system counters and format memory for ecinit and system tools."
  (:require [clojure.string :as str]))

(defn to-int [s]
  (let [v (try (read-string (str/trim (str s))) (catch e nil))]
    (when (number? v) v)))

(defn fmt-bytes [b]
  (cond
    (nil? b) "-"
    (>= b 1048576) (str (quot b 1048576) "M")
    (>= b 1024) (str (quot b 1024) "K")
    :else (str b "B")))
