(ns ec.data.term-order-laws-test)

;; Laws for the order behind ordered tables and sort (compare_terms in
;; value.rs), checked over every pair of an awkward pool. The domain is
;; finite and exhausted, so a pass means every pair below, not a sample.
;;
;;   table-key  a :set table holding a row under k1 finds it by k2
;;              exactly when (= k1 k2)
;;   sort       sorting two values gives the same result in either order,
;;              so values that are not = never tie, except where they differ
;;              only in numbers that are == (sort compares numbers by value,
;;              at any depth, as Clojure's compare does)
;;
;; The table law caught the auth cache returning another token's claims:
;; every two maps of one size were one key. The pool keeps every pair that
;; has ever failed. See research/2612-checked-semantics.

(defn- tagged [x] (with-meta x {:m 1}))

(def pool
  [0 1 -1 2 0.5 1.0 0.0 -0.0 2147483648
   nil true false :a :b :nil :true 'a 'b 'nil
   "" "a" "b" "nil" "日本" #"a"
   [] () [1] '(1) [1.0] [2] [1 2] (tuple 1) (tuple 1 2)
   #{} #{0} #{1} #{:a} #{'a} #{[1]}
   {} {:a 1} {:a 2} {'a 1} {:b 1} {[1] 2} {'(1) 2} (sorted-map :a 1)
   (tagged [1]) (tagged [2]) {:k (tagged [1])} {:k (tagged [2])}
   [(tagged {:a 1})] [(tagged {:a 2})]])

(ets/new :term_order_laws (to-list [:set :public :named_table]))

(defn- table-finds? [k1 k2]
  (ets/delete_all_objects :term_order_laws)
  (ets/insert :term_order_laws (tuple k1 :row))
  (not (empty? (ets/lookup :term_order_laws k2))))

(defn- by-value
  "x with every number replaced by its value as a double."
  [x]
  (cond (number? x) (double x)
        (map? x) (into {} (map (fn [[k v]] [(by-value k) (by-value v)]) x))
        (set? x) (set (map by-value x))
        (coll? x) (mapv by-value x)
        :else x))

(def laws
  {:table-key (fn [a b] (= (= a b) (table-finds? a b)))
   :sort      (fn [a b] (or (= (by-value a) (by-value b))
                            (= (sort [a b]) (sort [b a]))))})

(defn- show [x] (if (meta x) (str "^" (pr-str (meta x)) " " (pr-str x)) (pr-str x)))

(doseq [[law holds?] laws]
  (let [broken (for [a pool b pool :when (not (holds? a b))] [a b])]
    (assert (empty? broken)
            (str (name law) " fails for " (count broken) " of " (* (count pool) (count pool))
                 " pairs, e.g. "
                 (apply str (interpose "; " (map (fn [[a b]] (str (show a) " vs " (show b))) (take 5 broken))))))))

(println (str "term order laws: " (count laws) " laws over " (* (count pool) (count pool)) " pairs hold"))
