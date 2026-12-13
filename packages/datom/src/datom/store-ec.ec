;; datom/store-ec.ec — Native Enchant durable Datom storage backend (`ec.data.store/*`).
;;
;; Implements the pluggable `datom.store/Store` port and its fast-path read/scan
;; protocols directly over Enchant-native's zero-dependency demand-paged `mmap`
;; SSTable + CRC-32 WAL engine (`ec.data.store/*`), with sibling content-addressed
;; filesystem blobs (`datom.blob-fs`).
;;
;; Wire-compatible with `datom.value-codec` slots and `ec.data.store/resolve-chunk`.

(ns datom.store-ec
  (:require [datom.store]
            [datom.blob]
            [datom.blob-fs]
            [datom.value-codec]))

(def ^:private CHUNK-ROWS 2048)

(defrecord EcDatomStore [handle path open?])

(defn- encode-value [v]
  (datom.value-codec/encode-slot v))

(defn- decode-value [b]
  (when (some? b)
    (datom.value-codec/decode-slot b)))

(defn- lock-error? [err]
  (let [msg (str err)]
    (or (ec.str/contains? msg "writer lock")
        (ec.str/contains? msg "would block")
        (ec.str/contains? msg "already open"))))

(defn open
  "Open (or create) a durable Enchant-native Datom store at `path`.
   Takes an exclusive OS writer lock on the WAL; raises typed
   `{:reason :store-already-open}` if another open handle owns `path`."
  [path]
  (let [canon (ec.io.path/expand path)]
    (try
      (let [h (ec.data.store/open canon)]
        (->EcDatomStore h canon (atom true)))
      (catch e
        (if (lock-error? e)
          (throw (ex-info (str "Store is already open: " canon)
                          {:reason :store-already-open
                           :path canon
                           :locked-path canon}))
          (throw e))))))

(defn open-fresh
  "Open a fresh durable Enchant-native Datom store at a unique temporary path."
  []
  (open (datom.store/fresh-path ".ecdb")))

(defn sync!
  "Flush and fsync the store's write-ahead log to durable storage."
  [store]
  (ec.data.store/sync! (:handle store))
  store)

(defn checkpoint!
  "Compact the WAL into a demand-paged `mmap` SSTable (`ec.snap` + `ec.idx`).
   Returns `{:entries n :bytes b}`."
  [store]
  (ec.data.store/checkpoint! (:handle store)))

(defn stats
  "Return storage metrics `{:keys :wal-records :wal-bytes :dir}`."
  [store]
  (ec.data.store/stats (:handle store)))

(defn close!
  "Sync and close the store, releasing its exclusive OS writer lock. Idempotent."
  [store]
  (when @(:open? store)
    (reset! (:open? store) false)
    (try (ec.data.store/sync! (:handle store)) (catch _ nil))
    (ec.data.store/close (:handle store)))
  nil)

(defn- pair->vec [p]
  (if (tuple? p)
    [(elem p 0) (elem p 1)]
    p))

(extend-type EcDatomStore
  datom.store/Store

  (-get [store k]
    (decode-value (ec.data.store/get (:handle store) k nil)))

  (-range [store lo hi]
    (loop [acc [] start lo after nil]
      (let [res (ec.data.store/resolve-chunk (:handle store) start after hi CHUNK-ROWS false true nil)
            n (get res "n")]
        (if (nil? n)
          (throw (ex-info (str "ec.data.store range scan failed: " res) {:lo lo :hi hi}))
          (let [last-k (get res "last")
                batch (mapv pair->vec (get res "pairs"))]
            (if (or (nil? last-k) (< n CHUNK-ROWS))
              (into acc batch)
              (recur (into acc batch) nil last-k)))))))

  (-put [store k v]
    (ec.data.store/put! (:handle store) k (encode-value v) false)
    store)

  (-delete [store k]
    (ec.data.store/delete! (:handle store) k false)
    store)

  (-update [store k f]
    (loop [attempt 0]
      (let [raw (ec.data.store/get (:handle store) k nil)
            next-v (f (decode-value raw))
            encoded (encode-value next-v)]
        (if (ec.data.store/cas! (:handle store) k raw encoded)
          [store next-v]
          (do
            (when (> attempt 8) (Process/sleep 1))
            (recur (inc attempt)))))))

  (-commit [store ops]
    (let [encoded (mapv (fn [operation]
                          (let [op (datom.store/checked-op operation)]
                            (if (= (get op 0) :put)
                              [:put (get op 1) (encode-value (get op 2))]
                              [:delete (get op 1)])))
                        ops)]
      (ec.data.store/commit! (:handle store) encoded false))
    store))

(extend-protocol datom.store/Scan
  EcDatomStore
  (-scan-datoms [store lo hi]
    (loop [acc [] start lo after nil]
      (let [res (ec.data.store/resolve-chunk (:handle store) start after hi CHUNK-ROWS false false nil)
            n (get res "n")]
        (if (nil? n)
          (throw (ex-info (str "ec.data.store datom scan failed: " res) {:lo lo :hi hi}))
          (let [last-k (get res "last")
                batch (vec (get res "datoms"))]
            (if (or (nil? last-k) (< n CHUNK-ROWS))
              (into acc batch)
              (recur (into acc batch) nil last-k))))))))

(extend-protocol datom.store/MultiScan
  EcDatomStore
  (-scan-prefixes [store bounds]
    (let [res (ec.data.store/resolve-prefixes (:handle store) bounds)
          n (get res "n")]
      (if (nil? n)
        (throw (ex-info (str "ec.data.store multi-prefix scan failed: " res) {:bounds (count bounds)}))
        (vec (get res "datoms"))))))

(extend-protocol datom.store/Count
  EcDatomStore
  (-count-range [store lo hi limit]
    (ec.data.store/count-range-capped (:handle store) lo hi limit)))

(extend-protocol datom.store/PageScan
  EcDatomStore
  (-scan-datoms-page [store start after hi limit]
    (let [res (ec.data.store/resolve-chunk (:handle store) start after hi limit false false nil)
          n (get res "n")]
      (if (nil? n)
        (throw (ex-info (str "ec.data.store datom page failed: " res)
                        {:start start :after after :hi hi :limit limit}))
        {:datoms (vec (get res "datoms"))
         :last (get res "last")
         :end? (< n limit)}))))

(extend-protocol datom.store/OrderedPageScan
  EcDatomStore
  (-ordered-page [store lo after hi limit direction max-bytes]
    (let [reverse? (= direction :desc)
          res (ec.data.store/resolve-chunk (:handle store)
                                      (if (or reverse? (nil? after)) lo nil)
                                      after hi limit reverse? false max-bytes)
          n (get res "n")]
      (when (nil? n)
        (throw (ex-info "ec.data.store ordered datom page failed" {:result res})))
      (if (get res "opaque-value")
        {:refused :opaque-value :datoms [] :bytes (get res "bytes")}
        {:datoms (vec (get res "datoms"))
         :bytes (get res "bytes")
         :byte-limited? (get res "byte-limited")
         :last (get res "last")
         :end? (and (not (get res "byte-limited")) (< n limit))}))))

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
  (-alive? [store]
    (and @(:open? store) (ec.data.store/alive? (:handle store)))))
