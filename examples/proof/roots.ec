(ns example.proof.roots (:require [logic.lean.modules :as modules]))

(let [[dir name :as args] (ec.sys/argv)
      _ (when-not (= 2 (count args)) (throw "Supply the Lean index directory and module"))
      index ((modules/reader dir) name)
      roots (get index "decls")]
  (when-not (and (= name (get index "module")) (= 5 (get index "version")) (map? roots) (seq roots))
    (throw "Expected a nonempty version 5 index for the requested module"))
  (doseq [argument (mapv modules/export-argument (sort (keys roots)))]
    (println argument)))
