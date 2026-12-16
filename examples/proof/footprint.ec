(ns example.proof.footprint (:require [logic.kernel.bundle :as bundle]))
(println (ec.data.json/encode (bundle/footprint (vec (ec.sys/argv)))))
