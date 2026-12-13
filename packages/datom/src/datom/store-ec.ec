;; datom/store-ec.ec — the durable Datom store over `ec.data.store`.
;;
;; Implements the pluggable `datom.store/Store` port and its read protocols over
;; Enchant's own ordered key/value store (`ec.data.store`: a CRC-32 WAL over a
;; block-indexed snapshot), with sibling content-addressed filesystem blobs
;; (`datom.blob-fs`). Values are `datom.value-codec` slots, decoded here, in
;; Enchant, as each row is read.

(ns datom.store-ec
  (:require [datom.store]
            [datom.blob]
            [datom.blob-fs]
            [datom.value-codec]))

(defrecord EcDatomStore [handle path])

(defn- encode-value [v]
  (datom.value-codec/encode-slot v))

(defn- decode-value [b]
  (when (some? b)
    (datom.value-codec/decode-slot b)))

(defn open
  "Open (or create) a durable Datom store at `path`. Takes the exclusive writer
   lock on its WAL; another open handle on `path` raises
   `{:reason :store-already-open}`."
  [path]
  (let [canon (ec.io.path/expand path)]
    (->EcDatomStore (ec.data.store/open canon) canon)))

(defn open-fresh
  "Open a fresh durable Datom store at a unique temporary path."
  []
  (open (datom.store/fresh-path ".ecdb")))

(defn sync!
  "Fsync the store's write-ahead log."
  [store]
  (ec.data.store/sync! (:handle store))
  store)

(defn checkpoint!
  "Compact the WAL into a new snapshot. Returns `{:entries n :bytes b}`."
  [store]
  (ec.data.store/checkpoint! (:handle store)))

(defn stats
  "Storage metrics `{:keys :wal-records :wal-bytes :dir}`."
  [store]
  (ec.data.store/stats (:handle store)))

(defn close!
  "Sync and close the store, releasing its writer lock. Idempotent."
  [store]
  (ec.data.store/close (:handle store))
  nil)

(defn- inclusive [k] (when (some? k) [k true]))

(defn- datoms-in
  "Every decoded datom with key in [lo, hi] (inclusive)."
  [store lo hi]
  (let [out (volatile! (transient []))]
    (ec.data.store/visit (:handle store) (inclusive lo) (inclusive hi) false
                         (fn [_ v] (vswap! out conj! (decode-value v)) true))
    (persistent! @out)))

(defn- page
  "A page of decoded datoms under the store's cursor convention."
  [store start after hi limit reverse? max-bytes]
  (let [r (ec.data.store/page (:handle store) start after hi limit reverse? max-bytes)]
    (assoc r :datoms (mapv (fn [e] (decode-value (nth e 1))) (:entries r)))))

(extend-type EcDatomStore
  datom.store/Store

  (-get [store k]
    (decode-value (ec.data.store/get (:handle store) k nil)))

  (-range [store lo hi]
    (let [out (volatile! (transient []))]
      (ec.data.store/visit (:handle store) (inclusive lo) (inclusive hi) false
                           (fn [k v] (vswap! out conj! [k (decode-value v)]) true))
      (persistent! @out)))

  (-put [store k v]
    (ec.data.store/put! (:handle store) k (encode-value v) false)
    store)

  (-delete [store k]
    (ec.data.store/delete! (:handle store) k false)
    store)

  (-update [store k f]
    ;; Optimistic: compare-and-set against the bytes read. A writer that loses
    ;; the race re-reads and re-applies f to the value that won.
    (loop []
      (let [raw (ec.data.store/get (:handle store) k nil)
            next-v (f (decode-value raw))]
        (if (ec.data.store/cas! (:handle store) k raw (encode-value next-v))
          [store next-v]
          (do (ec.runtime.system/yield) (recur))))))

  (-commit [store ops]
    (ec.data.store/commit!
      (:handle store)
      (mapv (fn [operation]
              (let [op (datom.store/checked-op operation)]
                (if (= (get op 0) :put)
                  [:put (get op 1) (encode-value (get op 2))]
                  [:delete (get op 1)])))
            ops)
      false)
    store))

(extend-protocol datom.store/Scan
  EcDatomStore
  (-scan-datoms [store lo hi] (datoms-in store lo hi)))

(extend-protocol datom.store/MultiScan
  EcDatomStore
  (-scan-prefixes [store bounds]
    (into [] (mapcat (fn [b] (datoms-in store (nth b 0) (nth b 1)))) bounds)))

(extend-protocol datom.store/Count
  EcDatomStore
  (-count-range [store lo hi limit]
    (ec.data.store/count-keys (:handle store) lo hi limit)))

(extend-protocol datom.store/PageScan
  EcDatomStore
  (-scan-datoms-page [store start after hi limit]
    (let [r (page store start after hi limit false nil)]
      {:datoms (:datoms r) :last (:last r) :end? (not (:more? r))})))

(extend-protocol datom.store/OrderedPageScan
  EcDatomStore
  (-ordered-page [store lo after hi limit direction max-bytes]
    (let [r (page store lo after hi limit (= direction :desc) max-bytes)]
      {:datoms (:datoms r)
       :bytes (:bytes r)
       :byte-limited? (:byte-limited? r)
       :last (:last r)
       :end? (not (:more? r))})))

(extend-protocol datom.store/FileBacked
  EcDatomStore
  (-path-suffix [_store] ".ecdb"))

(extend-protocol datom.blob/DefaultBlobs
  EcDatomStore
  (-default-blobs [store]
    (datom.blob-fs/open (str (:path store) ".blobs"))))

(extend-protocol datom.store/Durable
  EcDatomStore
  (-sync [store] (sync! store)))

(extend-protocol datom.store/Closeable
  EcDatomStore
  (-close [store] (close! store)))

(extend-protocol datom.store/Alive?
  EcDatomStore
  (-alive? [store] (ec.data.store/alive? (:handle store))))
