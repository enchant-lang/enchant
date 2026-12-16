(ns example.proof.compiled
  (:require [logic.lean.census :as census] [logic.lean.coverage :as coverage]))

(let [[plan listing :as args] (ec.sys/argv)]
  (when-not (= 2 (count args)) (throw "Supply a source schedule or --overlaps, then the compiled tables"))
  (println (ec.data.json/encode (if (= plan "--overlaps")
                                 (census/overlaps listing)
                                 (coverage/compiled-census plan listing)))))
