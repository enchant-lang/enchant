;; datom/store-map.ec — the in-memory reference Store.
;;
;; A port with ONE implementation is a hypothesis. This is the control: a
;; persistent sorted map in an atom — no tables, no process ownership, no
;; files. If the Datom suite passes against it and against the durable store,
;; the port is genuine; where it does not, the failures are the leaks.
;;
;; The map is `ec.data.sorted`, the same B-tree the durable store keeps its
;; write delta in: a range read seeks to its lower bound in O(log n) and a
;; bounded count stops at its limit, without materialising the column.
;;
;; Not durable, not shared across processes: a reader holds an immutable
;; snapshot, and each write is one `swap!`.

(ns datom.store.map
  (:require [datom.store] [datom.blob] [datom.blob.ets]))

(defrecord MapStore [state])

(defn open
  "A fresh, empty in-memory store."
  []
  (->MapStore (atom ec.data.sorted/empty-tree)))

(defn- inclusive [k] (when (some? k) [k true]))

(extend-type MapStore
  datom.store/Store

  (-get [store k]
    (ec.data.sorted/lookup (deref (:state store)) k))

  (-range [store lo hi]
    (let [out (volatile! (transient []))]
      (ec.data.sorted/visit (deref (:state store)) (inclusive lo) (inclusive hi) false
                            (fn [k v] (vswap! out conj! [k v]) true))
      (persistent! @out)))

  (-put [store k v]
    (swap! (:state store) ec.data.sorted/put k v)
    store)

  (-delete [store k]
    (swap! (:state store) ec.data.sorted/del k)
    store)

  (-update [store k f]
    ;; Atomic read-modify-write; `swap!` retries on contention, so `f` must
    ;; be pure, as the port states.
    (let [updated (swap! (:state store)
                         (fn [t] (ec.data.sorted/put t k (f (ec.data.sorted/lookup t k)))))]
      [store (ec.data.sorted/lookup updated k)]))

  (-commit [store ops]
    ;; In order, in one `swap!`: `[[:delete k] [:put k 2]]` must end with the
    ;; value present, and no reader sees half a transaction.
    (swap! (:state store)
           (fn [t]
             (reduce (fn [t operation]
                       (let [op (datom.store/checked-op operation)]
                         (if (= (get op 0) :put)
                           (ec.data.sorted/put t (get op 1) (get op 2))
                           (ec.data.sorted/del t (get op 1)))))
                     t
                     ops)))
    store))

;; In memory, like store-ets: file bytes default to the memory tier.
(extend-protocol datom.blob/DefaultBlobs
  MapStore
  (-default-blobs [store] (datom.blob.ets/open)))

;; Keys only, from one immutable snapshot, stopping at `limit` without
;; reading the key after it.
(extend-protocol datom.store/Count
  MapStore
  (-count-range [store lo hi limit]
    (if (<= limit 0)
      {:count 0 :capped true}
      (let [n (volatile! 0)]
        (ec.data.sorted/visit (deref (:state store)) (inclusive lo) (inclusive hi) false
                              (fn [_ _] (vswap! n inc) (< @n limit)))
        {:count @n :capped (>= @n limit)}))))
