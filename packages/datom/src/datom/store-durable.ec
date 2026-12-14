;; datom/store-durable.ec — the durable Datom store over `ec.data.durable`.
;;
;; Implements the pluggable `datom.store/Store` port and its read protocols over
;; Enchant's own ordered key/value store (`ec.data.durable`: a CRC-32 WAL over a
;; block-indexed snapshot), with sibling content-addressed filesystem blobs
;; (`datom.blob-fs`). Values are `datom.value-codec` slots, decoded here, in
;; Enchant, as each row is read.

(ns datom.store-durable
  (:require [ec.data.durable] [datom.store]
            [datom.blob]
            [datom.blob-fs]
            [datom.value-codec]))

(defrecord DurableDatomStore [handle path])

(defn- encode-value [v]
  (datom.value-codec/encode-slot v))

(defn- decode-value [b]
  (when (some? b)
    (datom.value-codec/decode-slot b)))

(defn open
  "Open (or create) a durable Datom store at `path`. Takes the exclusive writer
   lock on its WAL; another open handle on `path` raises
   `{:reason :store-already-open}`. For private replica stores only,
   :replica-group-size 1..64 shares a seal among concurrent attribute edits.
   Requires :wal-mode :sealed. Local IDs are provisional until sync."
  ([path] (open path {}))
  ([path opts]
   (let [canon (ec.io.path/expand path) n (:replica-group-size opts)]
     (when (and (some? n) (not (and (int? n) (<= 1 n 64) (= :sealed (:wal-mode opts)))))
       (throw (ex-info "Expected a sealed replica group size of 1..64" {:kind :invalid-replica-group})))
     (cond-> (->DurableDatomStore (ec.data.durable/open canon opts) canon)
       n (assoc :replica-group {:count (atom 0) :limit n})))))

(defn compact-ranges! [store] (ec.data.durable/compact-ranges! (:handle store)))

(defn open-fresh
  "Open a fresh durable Datom store at a unique temporary path."
  []
  (open (datom.store/fresh-path ".ecdb")))

(defn sync!
  "Fsync the store's write-ahead log."
  [store]
  (ec.data.durable/sync! (:handle store))
  store)

(defn checkpoint!
  "Compact the WAL into a new snapshot. Returns `{:entries n :bytes b}`."
  [store]
  (ec.data.durable/checkpoint! (:handle store)))

(defn stats
  "Storage metrics `{:keys :wal-records :wal-bytes :dir}`."
  [store]
  (ec.data.durable/stats (:handle store)))

(defn close!
  "Sync and close the store, releasing its writer lock. Idempotent."
  [store]
  (ec.data.durable/close (:handle store))
  nil)

(defn- inclusive [k] (when (some? k) [k true]))

(defn- datoms-in
  "Every decoded datom with key in [lo, hi] (inclusive)."
  [store lo hi]
  (let [out (volatile! (transient []))]
    (ec.data.durable/visit (:handle store) (inclusive lo) (inclusive hi) false
                         (fn [_ v] (vswap! out conj! (decode-value v)) true))
    (persistent! @out)))

(defn- page
  "A page of decoded datoms under the store's cursor convention."
  [store start after hi limit reverse? max-bytes]
  (let [r (ec.data.durable/page (:handle store) start after hi limit reverse? max-bytes)]
    (assoc r :datoms (mapv (fn [e] (decode-value (nth e 1))) (:entries r)))))

(defn- encode-ops [ops]
  (mapv (fn [operation]
          (let [op (datom.store/checked-op operation)]
            (if (= (get op 0) :put)
              [:put (get op 1) (encode-value (get op 2))]
              [:delete (get op 1)])))
        ops))

(defn- guarded-commit! [store build key expected next-value]
  (when-not (and (int? next-value) (pos? next-value)
                 (or (nil? expected) (and (int? expected) (= next-value (inc expected)))))
    (throw (ex-info "Expected a counter increment" {:kind :invalid-counter-step})))
  ;; Compare the exact bytes observed, even for a legacy integer lane.
  ;; Absence and a persisted nil must never satisfy the same guard.
  (let [h (:handle store)
        raw (ec.data.durable/get h key nil)
        current (decode-value raw)]
    (when-not (and (if (nil? expected) (nil? raw)
                     (and (int? current) (= expected current)))
                   (ec.data.durable/commit!
                     h (conj (build) [:put key (encode-value next-value)])
                     true [key raw]))
      (throw (ex-info "Counter changed before commit" {:kind :counter-changed})))
    store))

(defn- reserve? [store k]
  (when-let [group (:replica-group store)]
    (and (= (:count group) (ec.runtime.process/pdict-get :datom.replica/reserving))
         (= 2 (ec.data.bytes/size k)) (zero? (ec.data.bytes/u8 k 0))
         (contains? #{101 116} (ec.data.bytes/u8 k 1)))))

(extend-protocol datom.store/PointBatch
  DurableDatomStore
  (-get-many [store ks]
    (when-let [slots (ec.data.durable/get-many (:handle store) ks)]
      (mapv decode-value slots))))

(extend-protocol datom.store/CounterBatch
  DurableDatomStore
  (-commit-with-counter [store ops key expected next-value]
    (guarded-commit! store #(encode-ops ops) key expected next-value)))

(extend-protocol datom.store/IndexedBatch
  DurableDatomStore
  (-commit-indexes [store build]
    (ec.data.durable/commit! (:handle store) (build datom.value-codec/encode-slot) false nil)
    store))

(extend-protocol datom.store/IndexedCounterBatch
  DurableDatomStore
  (-commit-indexed [store build [key expected next-value]]
    (guarded-commit! store #(build datom.value-codec/encode-slot) key expected next-value)))

(extend-type DurableDatomStore
  datom.store/Store

  (-get [store k]
    (decode-value (ec.data.durable/get (:handle store) k nil)))

  (-range [store lo hi]
    (let [out (volatile! (transient []))]
      (ec.data.durable/visit (:handle store) (inclusive lo) (inclusive hi) false
                           (fn [k v] (vswap! out conj! [(if (ec.data.bytes/valid-utf8? k) (ec.data.bytes/to-string k) k) (decode-value v)]) true))
      (persistent! @out)))

  (-put [store k v]
    (ec.data.durable/put! (:handle store) k (encode-value v) false)
    store)

  (-delete [store k]
    (ec.data.durable/delete! (:handle store) k false)
    store)

  (-update [store k f]
    ;; Optimistic: compare-and-set against the bytes read. A writer that loses
    ;; the race re-reads and re-applies f to the value that won.
    (loop []
      (let [raw (ec.data.durable/get (:handle store) k nil)
            next-v (f (decode-value raw))]
        ;; Only the replica transaction's two reservation keys may join
        ;; its seal. The compare still runs inside the WAL append lock.
        (if (if (reserve? store k)
              (ec.data.durable/commit! (:handle store) [[:put k (encode-value next-v)]] false [k raw])
              (ec.data.durable/cas! (:handle store) k raw (encode-value next-v)))
          [store next-v]
          (do (ec.runtime.system/yield) (recur))))))

  (-commit [store ops]
    (ec.data.durable/commit!
      (:handle store)
      (encode-ops ops)
      false)
    store))

(extend-protocol datom.store/Scan
  DurableDatomStore
  (-scan-datoms [store lo hi] (datoms-in store lo hi)))

(extend-protocol datom.store/MultiScan
  DurableDatomStore
  (-scan-prefixes [store bounds]
    (into [] (mapcat (fn [b] (datoms-in store (nth b 0) (nth b 1)))) bounds)))

(extend-protocol datom.store/Count
  DurableDatomStore
  (-count-range [store lo hi limit]
    (ec.data.durable/count-keys (:handle store) lo hi limit)))

(extend-protocol datom.store/PageScan
  DurableDatomStore
  (-scan-datoms-page [store start after hi limit]
    (let [r (page store start after hi limit false nil)]
      {:datoms (:datoms r) :last (:last r) :end? (not (:more? r))})))

(extend-protocol datom.store/OrderedPageScan
  DurableDatomStore
  (-ordered-page [store lo after hi limit direction max-bytes]
    (let [r (page store lo after hi limit (= direction :desc) max-bytes)]
      {:datoms (:datoms r)
       :bytes (:bytes r)
       :byte-limited? (:byte-limited? r)
       :last (:last r)
       :end? (not (:more? r))})))

(extend-protocol datom.store/FileBacked
  DurableDatomStore
  (-path-suffix [_store] ".ecdb"))

(extend-protocol datom.blob/DefaultBlobs
  DurableDatomStore
  (-default-blobs [store]
    (datom.blob-fs/open (str (:path store) ".blobs"))))

(extend-protocol datom.store/SyncedPrefix
  DurableDatomStore
  (-synced? [store] (ec.data.durable/synced? (:handle store))))

(extend-protocol datom.store/Durable
  DurableDatomStore
  (-sync [store] (sync! store)))

(extend-protocol datom.store/Closeable
  DurableDatomStore
  (-close [store] (close! store)))

(extend-protocol datom.store/Alive?
  DurableDatomStore
  (-alive? [store] (ec.data.durable/alive? (:handle store))))
