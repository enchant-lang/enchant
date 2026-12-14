(ns datom.current-read
  "Read committed pair projections only with coverage for the requested snapshot."
  (:require [datom.derived :as derived] [datom.index :as index]
            [datom.store :as store] [datom.schema :as schema]))

(defn marker
  ([store a] (marker store a (derived/get-record store [:datom.attr-basis])))
  ([store a marks]
   (when-let [basis (get marks a)]
     (let [m (derived/get-record store [:datom.current/attribute a])]
       (when (= basis (:basis m)) m)))))

(defn- current? [db]
  (and (= :current (:filter-mode db)) (nil? (:since-t db))
       (nil? (:valid-at db)) (nil? (:valid-between db))))

(defn projected-values
  "Optional point-read fast path for an immutable current database view.
   nil means use the ordinary snapshot reader. Both coverage and pair basis
   are checked: a commit between the two reads cannot leak a newer value."
  [db e a]
  (when (current? db)
    (let [m (marker (:store db) a)
          p (when m (derived/get-record (:store db) [:datom.current/pair e a]))
          t (:basis-t db)]
      (when (and m p (= (:epoch m) (:epoch p)) (number? (:basis p))
                 (<= (:basis p) (:basis m)) (<= (:basis m) t))
        {:values (:values p)}))))

(defn- field [db eid a fields]
  (when-not (schema/many? (:schema db) a)
    (let [vs (:values (projected-values db eid a))]
      (when (and (vector? vs) (<= (count vs) 1))
        (if (seq vs) (assoc fields a (first vs)) fields)))))

(defn projected-entity
  "Seek one EAVT row per attribute on long histories. Return nil on any
   gap so the caller can use the complete snapshot fold. Preserve the
   index ordering of many-valued attributes by deferring those to the fold."
  [db eid]
  (let [s (:store db)]
    (when (and (current? db) (satisfies? store/PageScan s) (store/count-capable? s))
      (let [lo (index/key-prefix :eavt eid) hi (index/prefix-end lo)]
        ;; Limit speculative work on wide entities with little history.
        (when (:capped (store/count-range s lo hi 16))
          (loop [start lo fields {} remaining 8]
            (let [page (store/page-datoms s start nil hi 1)]
              (if-let [d (first (:datoms page))]
                (let [a (get d 1)]
                  (when (pos? remaining)
                    (when-let [next-fields (field db eid a fields)]
                      (recur (index/prefix-end (index/key-prefix :eavt eid a))
                             next-fields (dec remaining)))))
                (when (:end? page)
                  {:entity (when (seq fields) (assoc fields :db/id eid))})))))))))
