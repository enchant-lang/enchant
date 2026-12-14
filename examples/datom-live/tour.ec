(ns example.tour)
;; Give each example a fresh process, just as if run individually.
(doseq [demo ["query" "cache" "connections" "restart" "handoff" "hot-key" "paths" "workers"
             "atomic-write" "attributes" "repair" "repair-budget" "parallel-repair" "shared-prefix" "restore" "compact-copy" "rebuild" "retention" "resume" "rolling" "grouped" "partitioned-query" "query-handoff" "remember" "subscription" "midpage" "mirror" "takeover" "window" "generation" "move-query" "authorized-work" "evidence"]]
  (println (str "\n── " demo " ──"))
  (let [[out code] (ec.sys/cmd "./bin/ec" ["run" (str "examples/datom-live/" demo ".ec")])]
    (println out)
    (when-not (zero? code)
      (throw (ex-info "Example failed" {:example demo :exit code})))))
(println "Interactive board: ec run examples/datom-live/dashboard.ec")
