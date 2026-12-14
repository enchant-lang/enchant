;; Pure-Enchant `clojure.walk` implementation.
;; Zero BEAM references; preserves collection types, comparators, and metadata.

(ns clojure.walk)

(defn walk
  "Traverses form, an arbitrary data structure. inner and outer are functions.
   Applies inner to each element of form, building up a data structure of the
   same type, then applies outer to the result."
  [inner outer form]
  (cond
    (list? form)
    (outer (with-meta (apply list (map inner form)) (meta form)))

    (seq? form)
    (outer (with-meta (doall (map inner form)) (meta form)))

    (record? form)
    (outer (with-meta (reduce (fn [r [k v]] (conj r (inner [k v]))) form form) (meta form)))

    (map? form)
    (outer (with-meta (into (empty form)
                            (map (fn [[k v]] (inner [k v])) form))
                      (meta form)))

    (coll? form)
    (outer (with-meta (into (empty form) (map inner form)) (meta form)))

    :else (outer form)))

(defn postwalk
  "Performs a depth-first, post-order traversal of form."
  [f form]
  (walk (partial postwalk f) f form))

(defn prewalk
  "Like postwalk, but does pre-order traversal."
  [f form]
  (walk (partial prewalk f) identity (f form)))

(defn postwalk-demo
  "Demonstrates the behavior of postwalk by printing each form as it is walked."
  [form]
  (postwalk (fn [x] (print "Walked: ") (prn x) x) form))

(defn prewalk-demo
  "Demonstrates the behavior of prewalk by printing each form as it is walked."
  [form]
  (prewalk (fn [x] (print "Walked: ") (prn x) x) form))

(defn transform-keys
  "Recursively transforms all map keys in form using the function t."
  [m t]
  (let [f (fn [[k v]] [(t k) v])]
    (postwalk (fn [x] (if (map? x) (into (empty x) (map f x)) x)) m)))

(defn keywordize-keys
  "Recursively transforms all map keys from strings to keywords."
  [m]
  (transform-keys m (fn [k] (if (string? k) (keyword k) k))))

(defn stringify-keys
  "Recursively transforms all map keys from keywords to strings."
  [m]
  (transform-keys m (fn [k] (if (keyword? k) (name k) k))))

(defn prewalk-replace
  "Recursively transforms form by replacing keys in smap with their values."
  [smap form]
  (prewalk (fn [x] (if (contains? smap x) (get smap x) x)) form))

(defn postwalk-replace
  "Recursively transforms form by replacing keys in smap with their values."
  [smap form]
  (postwalk (fn [x] (if (contains? smap x) (get smap x) x)) form))

(defn macroexpand-all
  "Recursively performs all possible macroexpansions in form."
  [form]
  (prewalk (fn [x] (if (seq? x) (macroexpand x) x)) form))
