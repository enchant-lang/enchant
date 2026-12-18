(ec.sys/add-load-path "packages/gaming/src")

(ns gaming.leyforge-test
  "Comprehensive test suite for LEYFORGE (Cel-Shaded Fantasy Factorio) and the
   3-Tier Efficient 3-4+ Hour Thrill Proof Ecosystem (`gaming.thrill.ecosystem`)."
  (:require [clojure.test :refer [deftest is testing]]
            [gaming :as g]
            [gaming.leyforge.web :as lweb]
            [gaming.thrill.ecosystem :as eco]
            [ec.data.json :as json]))

(deftest leyforge-factory-and-novel-mechanics-test
  (testing "starter factory runs, smelts Solar Ingots, and zero-copy forecast never mutates live world"
    (let [f  (g/leyforge-create)
          fc (g/leyforge-forecast! f 240)]
      (is (= 0 (:tick @(:state f))))
      (is (pos? (get-in fc [:projected-per-min :sun-ingot] 0)))
      (dotimes [_ 260] (g/leyforge-step! f))
      (is (> (get-in @(:state f) [:delivered :sun-ingot] 0) 10))))

  (testing "Sky-Catapult launches Void-Glass across the turquoise river into Catcher Bowl"
    (let [f (g/leyforge-create)]
      (g/leyforge-place! f {:kind :extractor :x 14 :z 3 :dir :w})
      (g/leyforge-place! f {:kind :condenser :x 13 :z 3 :dir :w :recipe :void-glass})
      (g/leyforge-place! f {:kind :catapult  :x 12 :z 3 :dir :w})
      (g/leyforge-place! f {:kind :catcher   :x 8  :z 3 :dir :s})
      (g/leyforge-place! f {:kind :belt      :x 8  :z 4 :dir :s})
      (g/leyforge-place! f {:kind :belt      :x 8  :z 5 :dir :s})
      (dotimes [_ 300] (g/leyforge-step! f))
      (is (> (get-in @(:state f) [:delivered :void-glass] 0) 5)))))

(deftest efficient-4h-thrill-proof-ecosystem-test
  (testing "3-tier proof proves 3.5-4.5h continuous thrill, Flow, MTL, Z3 & multiverse spot-checks in < 5s"
    (let [p (g/prove-4h-thrill!)
          t1 (:tier1-dag p)
          t2 (:tier2-horizon p)
          t3 (:tier3-multiverse p)]
      (is (:proven? p))
      (is (and (>= (:duration-hours p) 3.5) (<= (:duration-hours p) 4.5)))
      (is (>= (:min-thrill p) 65.0))
      (is (>= (:avg-thrill p) 80.0))
      (is (= 6 (:max-dag-depth t1)))
      (is (= 18 (:milestones t1)))
      (is (:all-mtl-hold? t2))
      (is (or (:proven? (:z3-proof t2)) (not (:available? (:z3-proof t2)))))
      (is (:all-verified? t3))
      (is (< (:total-proof-ms p) 5000.0)))))

(deftest leyforge-http-api-test
  (testing "HTTP server serves cel-shaded WebGL2 client, health, 4h Z3 proof & /api/forecast"
    (let [h (lweb/make-handler)
          r-html (h {:method "GET" :path "/"})
          r-hlth (h {:method "GET" :path "/api/health"})
          r-prf  (h {:method "GET" :path "/api/proof"})
          r-fc   (h {:method "POST" :path "/api/forecast"
                     :body (json/encode {:machines [{:kind "extractor" :x 3 :z 4 :dir "e"}
                                                    {:kind "belt" :x 4 :z 4 :dir "e"}
                                                    {:kind "belt" :x 5 :z 4 :dir "s"}
                                                    {:kind "belt" :x 5 :z 5 :dir "s"}
                                                    {:kind "belt" :x 5 :z 6 :dir "e"}
                                                    {:kind "crucible" :x 6 :z 6 :dir "e" :recipe "sun-ingot"}
                                                    {:kind "belt" :x 7 :z 6 :dir "e"}]})})
          p-body (json/decode (:body r-prf))
          f-body (json/decode (:body r-fc))]
      (is (= 200 (:status r-html)))
      (is (clojure.string/includes? (:body r-html) "LEYFORGE"))
      (is (= 200 (:status r-hlth)))
      (is (= 200 (:status r-prf)))
      (is (= true (get p-body "proven?")))
      (is (= 200 (:status r-fc)))
      (is (pos? (get-in f-body ["projected-per-min" "sun-ingot"] 0))))))

(let [r (clojure.test/run-tests 'gaming.leyforge-test)]
  (assert (and (pos? (:test r 0))
               (zero? (:fail r 0))
               (zero? (:error r 0)))
          (str "Leyforge tests failed: " r))
  :ok)
