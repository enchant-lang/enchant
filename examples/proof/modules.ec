(ns example.proof.modules (:require [logic.lean.modules :as modules]))

(let [[dir root :as args] (ec.sys/argv)
      _ (when-not (= 2 (count args)) (throw "Supply the Lean index directory and root module"))
      emit! #(println (ec.data.json/encode %))]
  (emit! {:summary (modules/schedule root (modules/reader dir) emit!)}))
