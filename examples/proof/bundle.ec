(ns example.proof.bundle (:require [logic.kernel :as kernel]))

(let [policy (kernel/policy (ec.sys/env "ENCHANT_LEAN_POLICY" "none"))
      limit (parse-long (ec.sys/env "ENCHANT_LEAN_REDUCTION_LIMIT" "30000"))
      workers (parse-long (ec.sys/env "ENCHANT_LEAN_WORKERS" "1"))
      emit (when (= "1" (ec.sys/env "ENCHANT_LEAN_AUDIT" "0"))
             (fn [row] (println (ec.data.json/encode row))))
      report (kernel/replay-bundle (vec (ec.sys/argv)) policy limit emit workers)]
  (println (ec.data.json/encode report))
  (when-not (= :checked (:status report))
    (throw "Incomplete bundle replay")))
