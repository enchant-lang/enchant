(ns cli (:require [ecvm.workspace :as c] [agents :as agents]))
(let [[mode arg folder task] *command-line-args*]
  (case mode
    "config" (println (ec.data.codec.json/encode (c/config arg)))
    "api" (println (ec.data.codec.json/encode (c/api (ec.data.codec.json/decode arg))))
    "swarm" (agents/batch (read-string arg) task folder)))
