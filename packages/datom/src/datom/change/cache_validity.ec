;; Pure proof for reusing an attribute artifact; unknown and future means miss.
(ns datom.change.cache-validity
  (:require [datom.schema] [datom.index :as index] [datom.db :as db] [datom.store :as store]
            [datom.schema.basis :as marks] [datom.schema.marks :as read-marks]
            [compiler.datalog.relation :as relation] [data.provenance :as provenance]))

(defn reusable?
  "A cached column built at `built` can describe `reader` only when the last
   known attribute write is positive and no later than its build. A future
   artifact is never evidence about a historical reader."
  [reader built mark]
  (and (ec.core.types/integer? reader) (ec.core.types/integer? built) (ec.core.types/integer? mark)
       (<= 0 built reader) (< 0 mark) (<= mark built)))

(def QUERY-NAMESPACES
  '("core" "sugar" "rt" "datom.db" "datom.index" "datom.schema" "datom.store"
    "datom.schema.basis" "datom.change.cache-validity" "datom.query.engine"
    "compiler.datalog.parse" "compiler.datalog.read-plan" "datom.query.plan" "compiler.datalog.agg"
    "compiler.datalog.relation" "datom.query.analytic" "compiler.datalog.rules"
    "datom.codec" "datom.store.ets" "datom.store.map" "datom.store.fjall" "datom.query.profile"
    "datom.schema.marks" "datom.index.derived" "datom.codec.value"
    "datom.blob" "datom.blob.ets" "datom.blob.fs" "datom.store.file"
    "compiler.datalog" "datom.query.explain" "datom.query.corpus" "compiler.datalog.fixpoint"
    "datom.index.vector" "datom.index.compound" "datom.index.coverage"
    "data.bounded-cache" "data.cache-budget" "data.cache-ring" "data.cache-pool"))

(defn definition-stamp
  "Compact receipt over the query implementation's fixed dependencies.
   Unrelated lazy loading cannot supersede an admitted stored-data query."
  [] (provenance/namespace-revision QUERY-NAMESPACES))

(defn- attribute-stamp [database s basis attr opts]
 (let [mark (marks/basis-t-for s attr nil)]
  (if (some? mark) mark
   (if (and (= true (:prove-empty? opts))
             (datom.schema/known? (:schema database) attr))
    (let [lo (index/key-prefix :aevt attr)
          page (store/page-datoms s lo nil (index/prefix-end lo) 1)]
     ;; Inspect ONE raw datom, not an entity group with unbounded history.
     ;; A pristine exhausted prefix proves absence even for an older reader.
     ;; Any history (including retractions/future facts) stays conservative.
     (if (and (empty? (:datoms page)) (= true (:end? page))) {:empty? true} basis))
    basis))))

(defn read-stamp
  "Attribute evidence for one current immutable view. Missing marks use the
   exact reader basis, recording unknown reads conservatively. With explicit
   `{:prove-empty? true}`, a missing mark may instead use a pure exhausted
   native raw attribute prefix as negative evidence. Historical or incomplete reads
   remain conservative. Future evidence and behavioral wrappers decline reuse."
  ([database attrs] (read-stamp database attrs {}))
  ([database attrs opts]
  (let [s (db/store-of database) basis (db/basis-t database)]
    (when (and (ec.core.functions/exported? :Elixir.BeamLisp.Env :namespace_generations 1)
               (= (store/identity-of s) (store/capability-target s))
               (= :current (:filter-mode database)) (nil? (:since-t database))
               (nil? (:valid-at database)) (nil? (:valid-between database)))
      (let [stamps (mapv (fn [a] (attribute-stamp database s basis a opts)) attrs)]
        (when (every? (fn [t] (or (= {:empty? true} t)
                                 (and (ec.core.types/integer? t) (<= 0 t basis)))) stamps)
          (when-let [providers (relation/stored-attributes-stamp attrs)]
            (when-let [generation (definition-stamp)] [generation stamps providers]))))))))


(def ^:private COUNT-RANGE-LIMIT 1000000000)

(defn- scan-attr-of [index components]
  (cond
    (or (= index :aevt) (= index :avet))
      (when (and (seq components) (keyword? (first components))) (first components))
    (or (= index :eavt) (= index :vaet))
      (when (and (seq components) (seq (rest components)) (keyword? (second components)))
        (second components))
    :else nil))

(defn count-datoms
  "Count visible datoms matching `(index & components)` in `db`.

   When `db` is a plain current latest view over an append-only attribute
   (proven never retracted or excised via `datom.schema.basis/append-only-attr?`),
   uses the native key-only `datom.store/count-range` scan with zero value
   decoding or tuple allocation. Fails closed to `(count (datom.db/datoms ...))`
   for retracted attributes, legacy untracked stores, historical/valid-time
   views, or non-transparent store wrappers.

   Always records the read footprint in `datom.schema.marks` when tracking."
  [db index & components]
  (let [s (db/store-of db)
        sid (store/identity-of s)
        attr (scan-attr-of index components)]
    (when (and (read-marks/tracking?) (not (read-marks/raw-suppressed?)))
      (if (some? attr)
        (read-marks/record-attr! sid attr)
        (read-marks/record-all! sid)))
    (let [fast? (and (some? attr)
                     (= :current (:filter-mode db))
                     (nil? (:since-t db))
                     (nil? (:valid-at db))
                     (nil? (:valid-between db))
                     (= sid (store/capability-target s))
                     (marks/append-only-attr? s attr))]
      (if fast?
        (let [mark (marks/write-basis-t-for s attr nil)
              bt (db/basis-t db)]
          (cond
            (and (ec.core.types/integer? mark) (<= mark bt))
              (let [lo (apply index/key-prefix index (or components '()))
                    hi (index/prefix-end lo)
                    res (store/count-range s lo hi COUNT-RANGE-LIMIT)]
                (if (:capped res)
                  (count (apply db/datoms db index components))
                  (:count res)))
            (nil? mark)
              ;; Never written: verify 0 raw keys in O(1) before falling back.
              (let [lo (apply index/key-prefix index (or components '()))
                    hi (index/prefix-end lo)
                    res (store/count-range s lo hi 1)]
                (if (and (= 0 (:count res)) (not (:capped res)))
                  0
                  (count (apply db/datoms db index components))))
            :else
              (count (apply db/datoms db index components))))
        (count (apply db/datoms db index components))))))

(defn record-read-attrs!
  "Replay a closed attribute set into the process-local read-footprint tracker
   when active (used on `:datom.query.results` cache hits so enclosing
   `datom/memo` and LiveView auto-narrowing never miss cached query reads)."
  [database attrs]
  (when (and (read-marks/tracking?) (not (read-marks/raw-suppressed?)) (seq attrs))
    (let [sid (store/identity-of (db/store-of database))]
      (doseq [a attrs]
        (read-marks/record-attr! sid a)))))

(defn first-datom
  "Return the first visible datom matching `(index & components)` in `db`, or nil.

   When `db` is a plain current view over an append-only attribute (proven
   never retracted or excised via `datom.schema.basis/append-only-attr?`), reads
   a single raw datom via `datom.store/page-datoms` (`limit = 1`) in O(1)
   without scanning the column. Fails closed to `(first (apply db/datoms ...))`
   on retracted, historical, or non-transparent views. Always records the read
   footprint in `datom.schema.marks` when tracking."
  [db index & components]
  (let [s (db/store-of db)
        sid (store/identity-of s)
        attr (scan-attr-of index components)]
    (when (and (read-marks/tracking?) (not (read-marks/raw-suppressed?)))
      (if (some? attr)
        (read-marks/record-attr! sid attr)
        (read-marks/record-all! sid)))
    (let [fast? (and (some? attr)
                     (= :current (:filter-mode db))
                     (nil? (:since-t db))
                     (nil? (:valid-at db))
                     (nil? (:valid-between db))
                     (= sid (store/capability-target s))
                     (marks/append-only-attr? s attr))]
      (if fast?
        (let [mark (marks/write-basis-t-for s attr nil)
              bt (db/basis-t db)]
          (cond
            (and (ec.core.types/integer? mark) (<= mark bt))
              (let [lo (apply index/key-prefix index (or components '()))
                    hi (index/prefix-end lo)
                    page (store/page-datoms s lo nil hi 1)
                    ds (:datoms page)]
                (cond
                  (and (empty? ds) (= true (:end? page))) nil
                  (and (seq ds) (= true (nth (first ds) 4)) (<= (nth (first ds) 3) bt)) (first ds)
                  :else (first (apply db/datoms db index components))))
            (nil? mark)
              (let [lo (apply index/key-prefix index (or components '()))
                    hi (index/prefix-end lo)
                    page (store/page-datoms s lo nil hi 1)]
                (if (and (empty? (:datoms page)) (= true (:end? page)))
                  nil
                  (first (apply db/datoms db index components))))
            :else
              (first (apply db/datoms db index components))))
        (first (apply db/datoms db index components))))))
