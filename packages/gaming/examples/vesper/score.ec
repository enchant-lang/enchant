(ns gaming.examples.vesper.score
  "Compile Vesper's foundry and level rules for the offline player."
  (:require [ec.data.json :as json]))

;; Port bits represent amber, dew and a clear exit, respectively.

(defn- strike [heat ports]
  (if (and (zero? heat) (= ports 7))
    {:fire true :next 3}
    {:fire false :next (max 0 (dec heat))}))

(defn- transitions [heat] (mapv (fn [ports] (strike heat ports)) (range 8)))

(println
 (json/encode
  {:cycle (mapv transitions (range 4))
   :beat 480 :window 12 :target 5 :unlock 3 :chords 2
   :sites [[3 0] [6 0] [4 4] [7 4]]
   :nodes [[0 0] [0 4] [10 2] [5 2]]}))
