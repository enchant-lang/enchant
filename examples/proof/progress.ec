(ns example.proof.progress (:require [logic.lean.inventory :as inventory]))
(let [[source log limit :as args] (ec.sys/argv)]
  (when-not (= 3 (count args)) (throw "Supply an export, declaration audit log and reduction limit"))
  (println (ec.data.json/encode (inventory/progress (inventory/manifest source) log (parse-long limit)))))
