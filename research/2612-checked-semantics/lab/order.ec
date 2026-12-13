;; lab.order — laws a runtime's term order and table keys must obey.
;;
;; The native order lives in Rust (`compare_terms` in value.rs). Instead of trusting it,
;; state what it must satisfy and let lab.check search for a violation:
;;
;;   table-key    a row stored under k1 is found by k2 exactly when (= k1 k2)
;;   agrees-with= (compare a b) is 0 exactly when (= a b)
;;   antisymmetry (compare a b) and (compare b a) have opposite signs
;;   transitive   sorting three values never yields a < b, b < c, c < a
;;
;; Each law names the ordinary operation it protects, so a refutation is a
;; bug report a reader can replay: two values and the call that disagrees.

(ns lab.order
  (:require [lab.check :as c]))

;; ── neighbours: values that differ in exactly one leaf ──────────────

(defn mutate
  "`x` with one leaf replaced, so the shape (and size) usually survives."
  [r x]
  (cond
    (map? x) (if (empty? x) x
                 (let [k (c/pick! r (vec (keys x)))] (assoc x k (mutate r (get x k)))))
    (vector? x) (if (empty? x) x
                    (let [i (c/draw! r (count x))] (assoc x i (mutate r (nth x i)))))
    (seq? x) (apply list (mutate r (vec x)))
    (set? x) (conj (disj x (first x)) (c/pick! r c/scalars))
    :else (c/pick! r c/scalars)))

(defn pair! [r]
  (let [a (c/value! r 3)]
    [a (if (< (c/draw! r 10) 7) (mutate r a) (c/value! r 3))]))

(defn triple! [r]
  (let [[a b] (pair! r)] [a b (mutate r a)]))

;; ── tables: the operation that broke ────────────────────────────────

(defn finds?
  "Whether a :set table holding a row under `k1` answers a lookup of `k2`."
  [store! found? k1 k2]
  (store! :lab_keys k1)
  (found? :lab_keys k2))

(defn ets-put [tab k]
  (when (= :undefined (ets/info tab)) (ets/new tab (to-list [:set :public :named_table])))
  (ets/delete_all_objects tab)
  (ets/insert tab (tuple k :row)))

(defn ets-get [tab k] (not (empty? (ets/lookup tab k))))

(defn cmp
  "compare, with a refusal (compare is partial across types) as :throws."
  [a b]
  (try (compare a b) (catch _ :throws)))

(defn sign [n] (cond (neg? n) -1 (pos? n) 1 :else 0))

(def found
  "Witnesses earlier runs produced. Every check replays them first."
  [[{:a 1} {:a 2}]
   [#{} #{0}]
   [(with-meta [1] {:m 1}) (with-meta [2] {:m 1})]
   [:a 'a]
   [1 1.0]
   [nil :nil]])

(defn laws
  "The laws over one table implementation, as named checks."
  [{:keys [store! found?] :or {store! ets-put found? ets-get}}]
  [{:law :table-key
    :gen pair!
    :prop (fn [[a b]] (= (= a b) (finds? store! found? a b)))
    :says "a row stored under k1 is found by k2 exactly when (= k1 k2)"}
   {:law :agrees-with=
    :gen pair!
    ;; Only this direction: compare equates numbers across types by design,
    ;; so (compare [0.0] [0]) is 0 although the vectors are not =.
    :prop (fn [[a b]] (let [c (cmp a b)] (or (= c :throws) (not (= a b)) (zero? c))))
    :says "(compare a b) is 0 whenever (= a b), where compare answers"}
   {:law :antisymmetry
    :gen pair!
    :prop (fn [[a b]] (let [x (cmp a b) y (cmp b a)]
                        (if (or (= x :throws) (= y :throws))
                          (= x y)
                          (= (sign x) (- (sign y))))))
    :says "(compare a b) and (compare b a) have opposite signs, or both refuse"}
   {:law :transitive
    :gen triple!
    :prop (fn [xs] (let [s (try (sort xs) (catch _ nil))]
                     (or (nil? s)
                         (let [[a b c] s]
                           (every? #(or (= % :throws) (<= % 0)) [(cmp a b) (cmp b c) (cmp a c)])))))
    :says "sort puts three values in an order compare agrees with"}])

(defn check
  "Run every law over several seeds. Each result carries its verdict and
   the distinct minimal witnesses that refute it."
  ([] (check {}))
  ([table]
   (mapv (fn [law]
           (let [runs (mapv #(c/forall {:gen (:gen law) :prop (:prop law) :n 300 :seed %})
                            (range 1 9))
                 witnesses (vec (distinct (keep :witness runs)))
                 known (vec (remove #(c/holds? (:prop law) %) (if (= :table-key (:law law)) found [])))]
             (assoc (dissoc law :gen :prop)
                    :verdict (if (empty? witnesses) :checked :refuted)
                    :cases (* 300 (count runs))
                    :witnesses (vec (distinct (concat known witnesses))))))
         (laws table))))
