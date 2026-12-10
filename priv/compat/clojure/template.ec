;; Pure-Enchant `clojure.template` (`apply-template`, `do-template`).

(ns clojure.template)

(defn- subst-tree [m form]
  (cond
    (contains? m form) (get m form)
    (vector? form) (mapv (fn [x] (subst-tree m x)) form)
    (set? form) (into #{} (map (fn [x] (subst-tree m x)) form))
    (map? form) (into {} (map (fn [[k v]] [(subst-tree m k) (subst-tree m v)]) form))
    (seq? form) (apply list (map (fn [x] (subst-tree m x)) form))
    :else form))

(defn apply-template [argv expr values]
  (subst-tree (zipmap argv values) expr))

(defmacro do-template [argv expr & values]
  (let [c (count argv)]
    `(do ~@(map (fn [row] (apply-template argv expr row))
                (partition c values)))))
