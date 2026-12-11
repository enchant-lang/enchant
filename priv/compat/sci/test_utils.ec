;; Enchant-native adapter for `sci.test-utils`.

(ns ^:native sci.test-utils
  (:require [clojure.test :as t]
            [sci.core :as sci]))

(def native? true)

(defn eval*
  ([form] (eval* form {}))
  ([form opts]
   (if (string? form)
     (sci/eval-string form opts)
     (sci/eval-string (pr-str form) opts))))

(defn submap? [m1 m2]
  (if (and (map? m1) (map? m2))
    (every? (fn [[k v]]
              (and (contains? m2 k)
                   (if (map? v)
                     (submap? v (get m2 k))
                     (= v (get m2 k)))))
            m1)
    (= m1 m2)))

(defmacro assert-submap [m r]
  `(t/is (sci.test-utils/submap? ~m ~r)))
