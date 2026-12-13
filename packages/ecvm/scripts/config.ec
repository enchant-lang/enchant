(ns config (:require [ecvm.workspace :as workspace]))
(println (ec.data.codec.json/encode (workspace/config (first *command-line-args*))))
