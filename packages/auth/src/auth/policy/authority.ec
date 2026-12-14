;; Private operator configuration, never a network decoder.
(ns auth.policy.authority (:require [auth.boundary.protocol :as world] [clojure.edn :as edn]))
(defn private-data
 "Operator data only. Never use this EDN reader for a network body."
 [path]
 (let [stat (File/stat! path)]
  (when-not (and (= :regular (:type stat)) (= 0 (Bitwise/band (:mode stat) 63))
                 (<= (:size stat) world/MAX-REQUEST))
   (throw (ex-info "Service authority file must be private and bounded" {})))
  (edn/read-string (File/read! path))))
