(ns ec.compat.harness-test
  (:require [clojure.test :refer [deftest is are testing run-ns-report]]
            [cljs.test :as cljs-t]
            [clojure.core-test.portability :as p]
            [sci.core :as sci]))

;; Verify Enchant-native Clojure compatibility primitives:
;; reader conditionals (#? / #?@), symbolic floats (##Inf / ##-Inf / ##NaN),
;; var/resolve/eval/in-ns, assoc/drop/nth guards, hierarchies, and clojure.test.

(deftest reader-conditionals-and-symbolic-floats
  (is (= :ec #?(:ec :ec :cljs :js :default :def)))
  (is (= :def #?(:cljs :js :default :def)))
  (is (= [1 2 3 4] [1 #?@(:ec [2 3] :default [9]) 4]))
  (is (= [1 4] [1 #?@(:cljs [2 3]) 4]))
  (is (> ##Inf 1e300))
  (is (< ##-Inf -1e300))
  (is (float? ##NaN))
  (is (NaN? ##NaN))
  (is (not (= ##NaN ##NaN)))
  (is (not (< ##NaN 0)))
  (is (not (> ##NaN 0)))
  (is (not (<= ##NaN 0)))
  (is (not (>= ##NaN 0)))
  (is (not (= 1 1.0)))
  (is (== 1 1.0 1N 1M 2/2))
  (is (= 5/6 (+ 1/2 1/3)))
  (is (= 1 (* 2/3 3/2)))
  (is (ratio? 3/4))
  (is (not (ratio? 4/2)))
  (is (= 3 (numerator 3/4)))
  (is (= 4 (denominator 3/4))))

(deftest eval-resolve-and-var-primitives
  (is (= 7 (eval '(+ 3 4))))
  (is (some? (resolve 'assoc)))
  (is (nil? (resolve 'definitely-not-a-real-symbol-xyz)))
  (is (= 6 (#'+ 1 2 3)))
  (is (= 42 (sci/eval-string "(+ 40 2)"))))

(deftest assoc-drop-nth-safety-guards
  (is (= {:a 1 :b 2} (assoc {:a 1} :b 2)))
  (is (= [10 20 30] (assoc [10 20] 2 30)))
  (is (thrown? Exception (assoc [] -1 0)))
  (is (thrown? Exception (assoc [1 2] 5 0)))
  (is (thrown? Exception (assoc {:a 1} :odd)))
  (is (thrown? Exception (assoc 42 :a 1)))
  (is (= [3 4] (into [] (drop 2) [1 2 3 4])))
  (is (thrown? Exception (nth [1 2] 5)))
  (is (= :nf (nth [1 2] 5 :nf)))
  (is (thrown? Exception (reset! (atom 1)))))

(deftest hierarchies-and-predicates
  (let [h (-> (make-hierarchy)
              (derive ::rect ::shape)
              (derive ::square ::rect))]
    (is (isa? h ::square ::rect))
    (is (isa? h ::square ::shape))
    (is (not (isa? h ::rect ::square)))
    (is (= #{::rect} (parents h ::square)))
    (is (= #{::rect ::shape} (ancestors h ::square)))
    (is (= #{::square ::rect} (descendants h ::shape)))
    (is (not (isa? (underive h ::square ::rect) ::square ::shape))))
  (is (p/lazy-seq? (iterate inc 0)))
  (is (p/big-int? 123456789012345678901234567890N))
  (is (uuid? (uuid "00000000-0000-0000-0000-000000000000")))
  (is (= 1.5M (bigdec "1.5"))))

(deftest table-driven-are-and-thrown-with-msg
  (are [x y] (= x y)
       3 (+ 1 2)
       6 (* 2 3)
       [1 2] (conj [1] 2))
  (is (thrown-with-msg? Exception #"out of bounds" (assoc [1] 5 0)))
  (is (p/thrown? (assoc 42 :k :v))))

(let [r (run-ns-report "ec.compat.harness-test")]
  (println (str "__EC_TEST_DETAIL__\t"
                (count (:passed r)) " deftests, "
                (:assertions r) " asserts"))
  (assert (= 0 (count (:failed r))))
  (assert (= 5 (count (:passed r)))))

:ok
