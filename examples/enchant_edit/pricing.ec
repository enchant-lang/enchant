(ns pricing
  (:require [clojure.string :as str]))

;; Prices for a small shop. Open this file in the editor and try:
;;   j / k / h / l   walk the tree        >  <   pull in / push out a form
;;   T               pipeline ⇄ nested    e      evaluate a form
;;   ?               every key

(def tax-rate 0.2)

(defn rate-for
  "The discount for a day of the month: busy days get none."
  [day]
  (if (> day 25) 0.1 0.0))

(defn line-total [{:keys [qty unit-price]}]
  (* qty unit-price))

(defn ^:pure price [sale]
  (let [base (:amount sale)]
    (* base (- 1 (rate-for (:day sale))))))

(defn invoice-total [lines]
  (reduce + (map line-total (filter (fn [l] (pos? (:qty l))) lines))))

(defn receipt [lines]
  (str/join "\n" (map (fn [l] (str (:name l) "  " (line-total l))) lines)))

(comment
  (invoice-total [{:name "tea" :qty 2 :unit-price 3}
                  {:name "cake" :qty 1 :unit-price 4}]))
