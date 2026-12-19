(ns gaming.water-test
  (:require [clojure.test :refer [deftest is]]
            [gaming.render.water :as water]))

(deftest plane-symmetry
  (doseq [level [-130 0 42] y [-300 0 60 200]]
    (is (water/law-involution level y))
    (is (= (- y level) (- level (water/mirror-y level y))))
    (is (= level (water/mirror-y level level)))))

(deftest target-budgets
  (is (= {"depth" 2048 "limit" 1024 "scale" 0.65} (water/options {})))
  (is (= {"depth" 1024 "limit" 512 "scale" 0.5}
         (water/options {:shadow-size 1024 :reflection-limit 512 :reflection-scale 0.5})))
  (doseq [bad [{:shadow-size 0} {:shadow-size 512.5} {:reflection-limit 8192}
               {:reflection-scale 0} {:reflection-scale 1.1}]]
    (is (try (water/options bad) false (catch Exception _ true)))))
