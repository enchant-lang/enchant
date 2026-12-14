(ns cli (:require [ecvm.guest.workspace :as c] [agents :as agents]))
(let [[mode arg folder task] *command-line-args*]
  (case mode
    "config" (println (ec.data.json/encode (c/config arg)))
    "api" (println (ec.data.json/encode (c/api (ec.data.json/decode arg))))
    "swarm" (agents/batch (read-string arg) task folder)))
