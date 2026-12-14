;; A monotone join: older observations cannot erase newer or unrelated writes.
;; Also hosts the process-local read-footprint tracker so every Datom read path
;; (db scans, pull, attr-basis, query caches, LiveView renders, datom/memo)
;; can record and compose exact `{store-id -> :all | #{attr ...}}` dependencies
;; with zero circular dependencies.
(ns datom.schema.marks)

(defn merge-marks [current incoming]
  (reduce (fn [m e]
            (let [a (get e 0) tx (get e 1) known (get m a)]
              (if (and (ec.core.types/integer? tx) (<= 0 tx)
                       (or (nil? known) (> tx known)))
                (assoc m a tx) m)))
          current (into [] incoming)))

;; ── process-local read-footprint tracker ────────────────────────────

(def ^:private TRACKER-KEY :datom_read_tracker)
(def ^:private SUPPRESS-KEY :datom_read_tracker_suppress_raw)

(defn tracking?
  "True when an enclosing `with-tracking` is recording Datom reads in this process."
  []
  (map? (ec.system.process/pdict-get TRACKER-KEY)))

(defn raw-suppressed?
  "True while `datom.query.pull` is performing its own internal `:eavt` entity-facet
   read and will record the pattern's exact attribute footprint itself."
  []
  (= true (ec.system.process/pdict-get SUPPRESS-KEY)))

(defn record-attr!
  "Record that this process read `attr` from `store-id`. No-op when not tracking."
  [store-id attr]
  (let [cur (ec.system.process/pdict-get TRACKER-KEY)]
    (when (and (map? cur) (some? store-id) (keyword? attr))
      (let [existing (get cur store-id)]
        (when (not= existing :all)
          (when (or (nil? existing) (not (contains? existing attr)))
            (ec.system.process/pdict-put TRACKER-KEY
                        (assoc cur store-id (conj (or existing #{}) attr))))))))
  nil)

(defn record-all!
  "Record an unbounded/wildcard read on `store-id` (fail closed). No-op when not tracking."
  [store-id]
  (let [cur (ec.system.process/pdict-get TRACKER-KEY)]
    (when (and (map? cur) (some? store-id))
      (when (not= (get cur store-id) :all)
        (ec.system.process/pdict-put TRACKER-KEY (assoc cur store-id :all)))))
  nil)

(defn merge-reads
  "Monotone join of two read-footprint maps `{store-id -> :all | #{attr ...}}`.
   `:all` is absorbing (fail closed)."
  [a b]
  (cond
    (empty? a) b
    (empty? b) a
    :else
    (reduce (fn [acc entry]
              (let [sid (key entry)
                    v (val entry)
                    cur (get acc sid)]
                (cond
                  (or (= cur :all) (= v :all)) (assoc acc sid :all)
                  (nil? cur) (assoc acc sid v)
                  :else (assoc acc sid (into cur v)))))
            a
            b)))

(defn with-tracking
  "Run `(f)` while recording every Datom read made on this process.
   Returns `{:value result :reads {store-id -> :all | #{attr ...}}}`.
   Nested calls automatically propagate their captured reads to any enclosing
   tracker so inner memoized/sub-renders never hide dependencies."
  [f]
  (let [prev (ec.system.process/pdict-get TRACKER-KEY)
        had-prev? (map? prev)]
    (ec.system.process/pdict-put TRACKER-KEY {})
    (let [out (try
                (let [v (f)
                      r (ec.system.process/pdict-get TRACKER-KEY)]
                  {:value v :reads (if (map? r) r {})})
                (catch e
                  (let [r (ec.system.process/pdict-get TRACKER-KEY)
                        reads (if (map? r) r {})]
                    (if had-prev?
                      (ec.system.process/pdict-put TRACKER-KEY (merge-reads prev reads))
                      (ec.system.process/clear-local TRACKER-KEY))
                    (throw e))))]
      (if had-prev?
        (ec.system.process/pdict-put TRACKER-KEY (merge-reads prev (:reads out)))
        (ec.system.process/clear-local TRACKER-KEY))
      out)))

(defn without-raw-scan
  "Run `(f)` while suppressing raw `:eavt` scan recording (used exclusively by
   `datom.query.pull` when it records the pattern's exact attribute footprint itself)."
  [f]
  (let [prev (ec.system.process/pdict-get SUPPRESS-KEY)]
    (ec.system.process/pdict-put SUPPRESS-KEY true)
    (try
      (f)
      (finally
        (if (or (nil? prev) (= :undefined prev))
          (ec.system.process/clear-local SUPPRESS-KEY)
          (ec.system.process/pdict-put SUPPRESS-KEY prev))))))
