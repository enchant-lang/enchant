(ns ec.rig.native-sim-test (:require [rig.native.sim :as s]))
(defn- ms [] (ec.core.time/monotonic-time :millisecond))
(defn- run [label n opts]
  (let [t0 (ms) r (s/fuzz n opts)]
    (println (str "__EC_TEST_DETAIL__\t" label ": " (pr-str (select-keys r [:ok :passed :steps :failing-seed]))
                  " in " (- (ms) t0) " ms"))
    (when-not (:ok r) (println (pr-str r)))
    (assert (:ok r))))
(run "crashes, failed starts, reordering" 60 {})
(run "the same, and 1 message in 6 lost" 60 {:loss-mod 6})
