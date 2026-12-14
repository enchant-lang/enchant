;; Index encoding admission. Value-slot encoding and app dataVersion are separate.
(ns datom.codec.key (:require [datom.store :as store] [datom.codec :as codec]))

(def KEY (ec.data.bytes/from-iolist (list 0 107)))
(def CURRENT {:version (codec/supported-format-version! codec/INDEX-VERSION)})

(defn- refuse! [found reason]
 (let [version (when (ec.core.types/map? found) (maps/get :version found nil))]
  ;; Unknown metadata may contain unrelated data. Report only a bounded version,
  ;; never the descriptor's contents or a guessed downgrade/relabel operation.
  (throw (ex-info "Datom index format is not supported by this runtime"
           {:kind :incompatible-index-key-format :reason reason
            :expected-version (:version CURRENT)
            :found-version (when (and (ec.core.types/integer? version) (<= 0 version 65535)) version)
            :action :compatible-runtime-or-offline-inventory-required}))))

(defn check!
 "Read-only admission before schema/counter mutation or Db construction.
  A current descriptor is one point read. Missing/nil uses one exact-key probe
  and a bounded emptiness check; nonempty unversioned stores require conversion.
  Stored nil is corruption. The retained format1 encoder preserves legacy reads."
 [st]
 (let [found (store/-get st KEY)]
  (cond
   (ec.core.compare/= found CURRENT) :current
   (some? found) (refuse! found :unsupported-descriptor)
   :else
    (do
     (when (store/entry-present? st KEY) (refuse! nil :malformed-descriptor))
     (if (= 1 codec/INDEX-VERSION)
      :legacy
      (let [counted (store/count-range st nil nil 1)]
       (when (nil? counted) (refuse! nil :bounded-empty-check-required))
       (when (pos? (:count counted)) (refuse! nil :unversioned-nonempty-store))
       :empty))))))

(defn open!
 "Publish the current descriptor for a writable empty store before schema or
  counter mutation. Read-only empty stores defer initialization until admission.
  Existing nonempty unversioned stores require conversion."
 [st]
 (when (and (= :empty (check! st)) (store/write-admitted? st))
  (store/require-write-admission! st)
  (store/-update st KEY
   (fn [found]
    (when (and (some? found) (not (ec.core.compare/= found CURRENT)))
     (refuse! found :unsupported-descriptor))
    CURRENT))) st)

(defn check-side-key!
  "Guard the physical keyspace before side operations join the index batch.
   The transaction counter may only be written by the guarded counter step."
  [k counter?]
  ;; The durable store normalizes both UTF-8 strings and raw buffers
  ;; to bytes. Term equality can distinguish two forms of the same key.
  (when-not (ec.core.types/binary? k)
    (throw (ex-info "Expected a binary store key" {:kind :invalid-store-key})))
  (let [n (ec.str/byte-size k)
        tag (when (pos? n) (ec.data.bytes/u8 k 0))]
    (cond
      (and tag (<= 1 tag 4))
      (throw (ex-info "Side operation overlaps a covering index" {:kind :reserved-index-key}))
      (and (= 0 tag) (= 2 n))
      ;; The two-byte metadata keys are NUL followed by k for
      ;; format, e for entity allocation and t for transaction allocation.
      (let [code (ec.data.bytes/u8 k 1)]
        (cond
          (= (ec.data.bytes/u8 KEY 1) code)
          (throw (ex-info "Index format metadata is reserved for the storage upgrade protocol"
                          {:kind :reserved-index-format-key}))
          (or (= 101 code) (and (= 116 code) (not counter?)))
          (throw (ex-info "Counter metadata is reserved for allocation"
                          {:kind :reserved-counter-key})))))))

(defn checked-extra-ops
  "Validate side keys before encoding. Retain logical values by default."
  ([ops] (checked-extra-ops ops nil))
  ([ops encode]
   (mapv (fn [operation]
           (let [op (store/checked-op operation) k (get op 1)]
             (check-side-key! k false)
             (if (and encode (= :put (get op 0)))
               [:put k (encode (get op 2))]
               op))) ops)))
