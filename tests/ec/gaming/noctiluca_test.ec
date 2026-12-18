(ec.sys/add-load-path "packages/gaming/src")
(ec.sys/add-load-path "apps/noctiluca/src")

(ns gaming.noctiluca-test
  (:require [clojure.test :refer [deftest is]]
            [gaming.hd2d.reef :as reef]
            [noctiluca :as game]))

(def first-tide [[2 0] [3 1] [5 2] [6 3] [-2 0]])
(def winning (into first-tide [[-1 0] [1 0] [7 1] [8 2] [9 3] [-2 0]
                               [-1 0] [2 0] [10 1] [11 2] [12 3] [-2 0]]))

(deftest growth
  (let [line (reef/scene [[0 0] [0 1] [0 2]])]
    (is (= [0] (:lit (reef/network line [4 -1 0]))))
    (is (= [0 1 2] (:lit (reef/network line [4 2 0])))))
  (is (= (game/frame 0 0 []) (game/frame 0 0 [[0 2] [9 3] [-2 0] [2 6]])))
  (let [s (game/frame 0 0 [])
        planted (game/frame 0 0 [[2 3]])]
    (is (= (- (:power planted) (:power s)) (get-in s [:gains 2 3]))))
  (is (= "lost" (:status (game/frame 0 0 [[18 3] [17 3] [16 3] [15 3] [-2 0]]))))
  (is (= "gift" (:status (game/frame 0 0 first-tide))))
  (let [next (game/frame 0 0 (conj first-tide [-1 0]))]
    (is (= 4 (:moves next)))
    (is (= -1 (nth (:board next) 1)))
    (is (= [0] (:blessings next)))))

(deftest arrangement
  (doseq [i (range 5)]
    (let [f (game/frame 0 i winning)
          events (:notes f)]
      (is (= "won" (:status f)))
      (is (= 42 (:power f)))
      (is (= (set (:lit f)) (set (map second events))))
      (is (every? (fn [[step _ _ pitch duration velocity]]
                    (and (<= 0 step) (< step (:length f))
                         (<= 0 pitch 127) (pos? duration) (pos? velocity))) events))
      (is (= (if (= i 4) 14 16) (:steps f))))))

(let [r (clojure.test/run-tests 'gaming.noctiluca-test)]
  (assert (and (= 2 (:test r)) (zero? (:fail r)) (zero? (:error r))) (str r)))
