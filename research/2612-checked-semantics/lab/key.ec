;; lab.key — table keys that mean what `=` means.
;;
;; A :set table must find a row exactly when the lookup key is `=` to the
;; stored key. The native table compares keys with a hidden Rust order
;; (`compare_terms` in value.rs), which conflated maps of the same size and still
;; conflates :a with 'a, 1 with 1.0 and nil with :nil. Equality is the
;; contract, so derive the key from equality's own rules instead:
;;
;;   metadata is ignored          vectors and lists of equal items are equal
;;   0.0 and -0.0 are equal       1 and 1.0 are not
;;   maps and sets ignore order   keywords, symbols and strings never meet
;;
;; `key` returns a string, and strings compare correctly in every runtime
;; observed, so a table keyed this way is right even on a broken native order.

(ns lab.key)

(declare canon)

(defn- sorted-canon [xs] (vec (sort (map #(pr-str (canon %)) xs))))

(defn canon
  "A tagged tree with one spelling per equality class."
  [x]
  (cond
    (nil? x)        [:nil]
    (boolean? x)    [:bool x]
    (int? x)        [:int x]
    (float? x)      [:float (if (zero? x) 0.0 x)]
    (number? x)     [:num (str x)]
    (string? x)     [:str x]
    (keyword? x)    [:kw (str x)]
    (symbol? x)     [:sym (str x)]
    (map? x)        [:map (vec (sort (map (fn [[k v]] (pr-str [(canon k) (canon v)])) x)))]
    (set? x)        [:set (sorted-canon x)]
    (tuple? x)      [:tuple (mapv canon (vec x))]
    (sequential? x) [:seq (mapv canon x)]
    :else           [:printed (pr-str x)]))

(defn key [x] (pr-str (canon x)))

;; ── a :set table over canonical keys ────────────────────────────────

(defn put [tab k]
  (when (= :undefined (ets/info tab)) (ets/new tab (to-list [:set :public :named_table])))
  (ets/delete_all_objects tab)
  (ets/insert tab (tuple (key k) k)))

(defn found? [tab k] (not (empty? (ets/lookup tab (key k)))))
