(ec.sys/add-load-path "packages/gaming/src")
(ns gaming.batch-test
  (:require [clojure.test :refer [deftest is]]
            [gaming.render.batch :as batch]))

(defn- accepted? [attrs data]
  (try (batch/triangles attrs ["m" "wh" "light"] data "vs" "fs" "atlas")
       true (catch Exception _ false)))

(deftest interleaved-layout
  (is (= {"stride" 20 "attributes" [["p" 3 0] ["uv" 2 12]]}
         (batch/layout [["p" 3] ["uv" 2]])))
  (doseq [attrs [[] [["x" 1] ["x" 2]] [["x" 1.5]] [["" 1]] [["x" 0]] [["x" 5]]
                 (mapv (fn [i] [(str "a" i) 4]) (range 16))]]
    (is (not (accepted? attrs (vec (repeat 192 0)))))))

(deftest triangle-boundaries
  (doseq [a (range 1 5) b (range 1 5) n (range 50)]
    (is (= (and (pos? n) (zero? (mod n (* 3 (+ a b)))))
           (accepted? [["p" a] ["uv" b]] (vec (repeat n 0))))))
  (doseq [bad [nil "1" 1e39 -1e39]]
    (is (not (accepted? [["x" 1]] [0 bad 1]))))
  (is (= 3 (get (batch/triangles [["x" 1]] ["m" "wh" "light"] [0 1 2] "vs" "fs" "atlas") "count"))))
