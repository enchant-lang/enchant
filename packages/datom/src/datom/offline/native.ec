(ns datom.offline.native
  (:require [datom.offline.layout :as layout] [ec.data.durable] [ec.data.store]))

(defn- verify-index-slots! [handle read-key visit]
  (let [read-slot (fn [k] (when-let [raw (read-key handle k nil)] (layout/checked-slot raw)))
        descriptor (read-slot layout/FORMAT-KEY)
        basis (read-slot layout/TX-KEY)
        version (:version descriptor)
        counts (atom {})]
    (when-not (or (ec.lang.compare/= descriptor {:version 1})
                  (ec.lang.compare/= descriptor {:version 2}))
      (layout/refuse! :offline-unsupported-source-format))
    (when-not (and (int? basis) (>= basis (dec layout/FIRST-TX)))
      (layout/refuse! :offline-invalid-counter))
    (visit handle [(layout/bytes [1]) true] [(layout/bytes [5]) false] false
      (fn [key raw]
        (let [idx (get layout/INDEXES (layout/byte-at key 0))
              fact (layout/checked-datom raw basis)
              expected (try (layout/key-for version idx fact)
                            (catch _ (layout/refuse! :offline-invalid-datom)))]
          (when-not (zero? (ec.data.bytes/compare key expected))
            (layout/refuse-with! :offline-source-key-mismatch {:index idx}))
          (swap! counts update idx (fnil inc 0))
          true)))
    {:basis basis :source-format version :checked @counts}))

(defn check-durable!
  "On a quiescent datom.store-durable copy, compare each existing index key
   with its strict decoded slot. Includes both snapshot layouts and WAL.
   Cannot detect missing rows or values lost identically on both sides."
  [store]
  (verify-index-slots! (:handle store) ec.data.durable/get ec.data.durable/visit))

(defn check-store-ec!
  "Same check on a quiescent datom.store-ec copy."
  [store]
  (verify-index-slots! (:handle store) ec.data.store/get ec.data.store/visit))
