(ns example.proof.reconstruction
  (:require [logic.proof :as proof] [logic.proof.term :as t]
            [logic.proof.query :as query] [logic.proof.reconstruction :as reconstruction]
            [logic.lean :as lean] [logic.kernel :as kernel]))

;; A solver supplies a case tree. The finished term has no imports.
(def a (t/variable "a" t/Bool))
(def b (t/variable "b" t/Bool))
(def problem (query/prove b {:assumptions [a (t/implies a b)]}))
(def result (reconstruction/check problem (:certificate (proof/produce problem))))
(when-not (= :checked (:status result)) (throw (pr-str result)))
(when-not (= 1 (count (ec.sys/argv)))
  (throw "Supply an output directory for the two exports"))
(doseq [[name body expected]
        [["modus" (:evidence result) {:status :checked :checked 1 :axioms []}]
         ["bad-modus" (:goal result) {:status :unverified :checked 0 :reason :conclusion}]]]
  (let [graph (lean/propose (lean/empty-graph) ["modus"] [] (:goal result) body)
        path (str (first (ec.sys/argv)) "/" name ".ndjson")]
    (ec.io.files/write path (lean/encode graph))
    (let [actual (kernel/replay-file path {})]
      (println name (pr-str (select-keys actual (keys expected))))
      (when-not (= expected (select-keys actual (keys expected)))
        (throw "Unexpected certificate replay result")))))
