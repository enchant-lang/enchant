(ns example.proof.incremental
  (:require [dev.verify.replay :as replay] [logic.kernel :as kernel] [datom :as d]))

;; Run again against the same directory to observe durable index matches.
;; Every fresh process has to recover the judgments from the proof terms.
(let [[directory revision & paths] (ec.sys/argv)
      _ (when-not (and directory revision (seq paths))
          (throw "Expected ledger directory, build revision and one or more Lean exports"))
      conn (replay/open directory)]
  (try
    (let [workers (parse-long (ec.sys/env "ENCHANT_LEAN_WORKERS" "1"))
          run (replay/checker conn revision kernel/propext 30000 workers)]
      (doseq [phase [:cold :warm]]
        (let [result (run paths)]
          (println (ec.data.json/encode (assoc result :phase phase)))
          (when-not (= :checked (:status result)) (throw "Incomplete incremental replay")))))
    (finally (d/close! conn))))
