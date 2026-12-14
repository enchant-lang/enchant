(ns durable.sparse (:require [ec.data.durable :as d]))
(let [path (ec.sys/env "STORE_DIR") h (d/open path)
      k "a-key-longer-than-twenty-bytes"]
  (try
    (assert (= "sentinel" (d/get h k)))
    (d/put! h "other" "v" true)
    (d/checkpoint! h)
    (let [seen (atom [])]
      (d/visit h nil nil false
        (fn [key v]
          (when (empty? @seen) (d/compact-ranges! h))
          (swap! seen conj (ec.data.bytes/to-string v)) true))
      (assert (= ["sentinel" "v"] @seen)))
    (finally (d/close h)))
  (let [r (d/open path)]
    (try (assert (= [[k "sentinel"] ["other" "v"]] (d/range r nil nil)))
         (finally (d/close r)))))
