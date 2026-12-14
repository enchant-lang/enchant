(ns config (:require [ecvm.guest.workspace :as workspace]))
(println (ec.data.json/encode (workspace/config (first *command-line-args*))))
