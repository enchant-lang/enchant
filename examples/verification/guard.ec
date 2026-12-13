(ns example.guard (:require [ec.dev.check.verify.admission :as a]))
;; A reservation of two cannot start when only one slot is available.
(def request {:delta -2 :bindings [{:name :ticket :grade 1 :uses 1}]})
(doseq [minimum [1 2]]
  (let [r (a/check-counter (assoc request :guard minimum))]
    (println "Minimum available" minimum
             (select-keys r [:modality :witness :sufficient-guard :scope]))))
