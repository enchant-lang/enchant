(ns example.proof.census
  (:require [logic.lean.census :as census] [logic.lean.inventory :as inventory]))

(let [[module listing path :as args] (ec.sys/argv)
      _ (when-not (<= 2 (count args) 3)
          (throw "Supply a module and compiled inventory, optionally followed by an export to compare"))
      data (ec.data.json/decode (File/read! listing))]
  (if path
    (println (ec.data.json/encode (census/compare-export module data (inventory/manifest path))))
    (doseq [arg (census/arguments module data)] (println arg))))
