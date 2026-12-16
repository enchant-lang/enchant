(ns example.proof.replay (:require [logic.kernel :as kernel]))

;; Set ENCHANT_LEAN_EXPORT to replay a different local file. Only these
;; explicitly selected policies can admit axioms. Never trust file metadata.
(def path (ec.sys/env "ENCHANT_LEAN_EXPORT" "tests/fixtures/lean/prime.ndjson"))
(def policy (kernel/policy (ec.sys/env "ENCHANT_LEAN_POLICY" "propext")))
(def limit (parse-long (ec.sys/env "ENCHANT_LEAN_REDUCTION_LIMIT" "30000")))
(def audit? (= "1" (ec.sys/env "ENCHANT_LEAN_AUDIT" "0")))
(def workers (parse-long (ec.sys/env "ENCHANT_LEAN_WORKERS" "1")))
(def result
  (if audit?
    (kernel/audit-file path policy limit #(println (ec.data.json/encode %)) workers)
    (kernel/replay-file path policy limit)))
(if audit?
  (println (ec.data.json/encode {:summary result}))
  (println (pr-str (select-keys result [:status :checked :declaration :reason :index :weight
                                        :peak-reduction :cache-entries :reduction-limit :axioms :compiler-proof-authority]))))
(when-not (= :checked (:status result))
  (throw "Incomplete Lean replay"))
