;; Pure-Enchant `clojure.inspector` implementation.
;; Portable data-structure inspection helpers matching `clojure.inspector`.

(ns clojure.inspector)

(defn atom?
  "Returns true if x is not a collection (scalar/atomic value)."
  [x]
  (not (coll? x)))

(defn collection-tag
  "Returns a keyword classifying x: :entry, :seqable, or :simple."
  [x]
  (cond
    (and (vector? x) (= 2 (count x)) (:__map_entry (meta x))) :entry
    (or (map? x) (set? x) (sequential? x)) :seqable
    :else :simple))

(defn is-leaf
  "Returns true if node has no children (is atomic or empty)."
  [node]
  (or (atom? node) (empty? node)))

(defn get-child-count
  "Returns the number of children of node."
  [node]
  (if (atom? node) 0 (count node)))

(defn get-child
  "Returns the index-th child of parent."
  [parent index]
  (cond
    (vector? parent) (nth parent index)
    (map? parent) (nth (seq parent) index)
    (coll? parent) (nth (seq parent) index)
    :else nil))

(defn list-provider
  "Returns a map describing list/tabular inspection metadata for data."
  [data]
  {:data data
   :count (get-child-count data)
   :get-value (fn [idx] (get-child data idx))})

(defn old-table-model
  "Returns a pure-data table model for a sequence of homogeneous maps or vectors."
  [data]
  (let [rows (vec data)
        cols (if (and (seq rows) (map? (first rows)))
               (vec (keys (first rows)))
               (if (and (seq rows) (sequential? (first rows)))
                 (vec (range (count (first rows))))
                 []))]
    {:columns cols
     :rows rows
     :row-count (count rows)
     :col-count (count cols)}))

(defn inspect
  "Returns a structured inspection map describing x."
  [x]
  {:value x
   :tag (collection-tag x)
   :leaf? (is-leaf x)
   :child-count (get-child-count x)})

(defn inspect-tree
  "Returns a recursive tree representation of x."
  [x]
  (if (is-leaf x)
    {:value x :leaf? true}
    {:value x
     :leaf? false
     :children (mapv inspect-tree (seq x))}))

(defn inspect-table
  "Returns a table model for inspecting sequential tabular data."
  [data]
  (old-table-model data))
