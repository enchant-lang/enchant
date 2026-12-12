(ns ^:native ec.image
  (:require [ec.lens :as lens]))

;; ============================================================================
;; ec.image — Unified Bitemporal Reactive Database (Native `ec.store`,
;;            In-Memory CHAMP Map, and Incremental Browser WASM `ec.storage` WAL!)
;;
;; 100% pure Enchant (0 lines of Rust). Runs identically on Native Servers AND
;; inside `enchant-browser.wasm`:
;;   - O(1) current-head materialized `:current` world (no full replay on read!)
;;   - Exact historical `as-of` time-travel & `branch-from` speculative worlds
;;   - Native durable persistence via `ec.store/*` (`open-store-image`)
;;   - O(|Delta|) incremental per-tx browser offline WAL via `ec.storage/*`
;;     (`open-wasm-image`, backwards-compatible with single-blob snapshots)
;;   - Pure `apply-datoms` & `replay-datoms` helpers for deterministic optimistic
;;     rebase & server-rejection rollback
;;   - Binary ETF O(|Delta|) sync helpers (`encode-deltas-since` / `apply-encoded-deltas`)
;; ============================================================================

(defn apply-datoms
  "Purely apply a vector of datoms (`[[:add e a v] | [:retract e a]]`) onto `world`."
  [world datoms]
  (reduce (fn [w d]
            (let [op (first d)
                  e  (nth d 1)
                  a  (nth d 2)
                  v  (if (> (count d) 3) (nth d 3) nil)]
              (if (= op :add)
                (assoc-in w [e a] v)
                (let [cur (dissoc (or (get w e) {}) a)]
                  (if (empty? cur)
                    (dissoc w e)
                    (assoc w e cur))))))
          world
          datoms))

(defn- pad-tx-key [tx-id]
  (let [s   (str tx-id)
        pad (loop [acc s]
              (if (>= (count acc) 12)
                acc
                (recur (str "0" acc))))]
    (str "tx/" pad)))

(defn new-image
  "Create a fresh in-memory bitemporal `ec.image` (works on Native & WASM)."
  []
  {:backend :memory
   :tx-log  []
   :current {}
   :next-tx 1})

(defn- canonical [v]
  ;; Preserve EDN collection types while making map and set ordering portable.
  (cond
    (map? v) [:map (vec (sort-by pr-str (mapv (fn [[k x]] [(canonical k) (canonical x)]) v)))]
    (set? v) [:set (vec (sort-by pr-str (mapv canonical v)))]
    (vector? v) [:vector (mapv canonical v)]
    (list? v) [:list (mapv canonical v)]
    :else [:value v]))

(defn- entry-id [parent tx datoms window]
  (ec.crypto/hex-encode (ec.crypto/sha256 (ec.bytes/term-encode [parent tx window (canonical datoms)]))))

(defn- seal-entry [parent tx datoms window]
  (doseq [d datoms]
    (when-not (and (vector? d)
                   (case (first d) :add (= 4 (count d)) :retract (<= 3 (count d) 4) false))
      (throw "invalid image datom")))
  (when window
    (when-not (and (vector? window) (= 2 (count window))) (throw "invalid effective interval"))
    (ec.time/span (first window) (second window)))
  (let [e {:tx tx :datoms (vec datoms) :id (entry-id parent tx datoms window)}]
    (if window (assoc e :valid window) e)))

(defn- tip [entries]
  (when (seq entries) (nth entries (dec (count entries)))))

(defn- restore-entries [raw]
  (reduce (fn [entries e]
            (let [tx (inc (count entries))
                  parent (:id (tip entries))
                  sealed (seal-entry parent tx (:datoms e) (:valid e))]
              (when (or (not= tx (:tx e))
                        (and (:id e) (not= (:id e) (:id sealed))))
                (throw "image history is incomplete or corrupt"))
              (conj entries sealed)))
          [] raw))

(defn open-store-image
  "Open (or reload) a durable native bitemporal `ec.image` backed by `ec.store`."
  [dir]
  (let [sh (ec.store/open dir)]
    (try
      (let [rows (ec.store/prefix sh "tx/")
            entries (restore-entries (mapv (fn [pair] (ec.bytes/term-decode (second pair))) rows))]
        {:backend :store :dir dir :store sh :tx-log entries :next-tx (inc (count entries))
         :current (reduce (fn [w ent] (apply-datoms w (:datoms ent))) {} entries)})
      (catch e (ec.store/close sh) (throw e)))))

(defn open-wasm-image
  "Recover the legacy snapshot and all acknowledged incremental browser transactions.
   If browser storage evicted or failed to persist a trailing transaction (e.g.
   localStorage quota), recovers the longest valid contiguous prefix cleanly
   instead of bricking boot."
  [storage-key]
  (let [legacy  (ec.storage/get storage-key)
        prefix  (if legacy (try (ec.bytes/term-decode legacy) (catch _ [])) [])
        raw     (ec.storage/get (str storage-key ":meta"))
        head    (if raw
                  (try (or (:latest-tx (ec.bytes/term-decode raw)) (count prefix))
                       (catch _ (count prefix)))
                  (count prefix))
        raw-ent (loop [tx (inc (count prefix)) acc (vec prefix)]
                  (if (> tx head)
                    acc
                    (let [entry (ec.storage/get (str storage-key ":tx:" tx))]
                      (if-not entry
                        acc
                        (let [decoded (try (ec.bytes/term-decode entry) (catch _ nil))]
                          (if decoded
                            (recur (inc tx) (conj acc decoded))
                            acc))))))
        entries (try (restore-entries raw-ent) (catch _ []))
        eff-hd  (count entries)]
    (when (not= eff-hd head)
      (ec.storage/put! (str storage-key ":meta") (ec.bytes/term-encode {:latest-tx eff-hd})))
    {:backend :wasm-storage :storage-key storage-key :tx-log entries :next-tx (inc eff-hd)
     :current (reduce (fn [w ent] (apply-datoms w (:datoms ent))) {} entries)}))

(defn close-image!
  "Checkpoint and close an `ec.store`-backed image cleanly."
  [img]
  (when (and (= (:backend img) :store) (:store img))
    (ec.store/checkpoint! (:store img))
    (ec.store/close (:store img)))
  :closed)

(defn latest-tx
  "Return the latest committed transaction id (0 if empty)."
  [img]
  (- (:next-tx img) 1))

(defn current-world
  "O(1) read of the current materialized world state."
  [img]
  (if (contains? img :current)
    (:current img)
    (reduce (fn [w ent] (apply-datoms w (:datoms ent))) {} (:tx-log img))))

(defn- append-entry [img entry]
  (assoc img :tx-log (conj (:tx-log img) entry)
             :current (apply-datoms (current-world img) (:datoms entry))
             :next-tx (inc (:tx entry))))

(defn- persist! [img entries]
  (when (seq entries)
    (case (:backend img)
      :store
      (when-not (ec.store/commit! (:store img)
                  (mapv (fn [e] [:put (pad-tx-key (:tx e)) (ec.bytes/term-encode e)]) entries)
                  true [(pad-tx-key (:tx (first entries))) nil])
        (throw "image writer used a stale head"))
      :wasm-storage
      (let [key (:storage-key img)
            last-ok (reduce
                      (fn [acc e]
                        (let [tk (str key ":tx:" (:tx e))]
                          (ec.storage/put! tk (ec.bytes/term-encode e))
                          (if (some? (ec.storage/get tk)) (:tx e) acc)))
                      nil
                      entries)]
        (when last-ok
          (ec.storage/put! (str key ":meta") (ec.bytes/term-encode {:latest-tx last-ok}))))
      nil)))

(defn transact
  "Commit one ordered transaction and publish the new image after durable append."
  ([img datoms] (transact img datoms nil))
  ([img datoms window]
  (let [entry (seal-entry (:id (tip (:tx-log img))) (:next-tx img) datoms window)
        next-image (append-entry img entry)]
    (persist! img [entry])
    {:tx-id (:tx entry) :datoms (:datoms entry) :image next-image})))

(defn transact-memory
  "Apply an optimistic overlay without writing the backing store."
  [img datoms]
  (let [mem (assoc img :backend :memory)]
    (if (empty? datoms)
      {:tx-id (latest-tx img) :datoms [] :image mem}
      (transact mem datoms))))

(defn as-of
  "Return the exact immutable world snapshot at `max-tx`. O(1) at live head!"
  [img max-tx]
  (if (>= max-tx (latest-tx img))
    (current-world img)
    (reduce (fn [world entry]
              (if (<= (:tx entry) max-tx)
                (apply-datoms world (:datoms entry))
                world))
            {}
            (:tx-log img))))

(defn world-at
  "Materialize the world known at transaction basis for an effective instant."
  [img basis instant]
  (when-not (and (int? basis) (<= 0 basis) (<= basis (latest-tx img)) (int? instant))
    (throw "unknown image coordinate"))
  (reduce (fn [w e]
            (let [window (:valid e)]
              (if (or (nil? window)
                      (ec.time/contains-instant? (ec.time/span (first window) (second window)) instant))
                (apply-datoms w (:datoms e)) w)))
          {} (subvec (:tx-log img) 0 basis)))

(defn branch-from
  "Create an in-memory speculative branch of `img` forked at `base-tx`."
  [img base-tx]
  (when (or (not (int? base-tx)) (< base-tx 0) (> base-tx (latest-tx img)))
    (throw "unknown image basis"))
  (let [sub-log (vec (filter (fn [e] (<= (:tx e) base-tx)) (:tx-log img)))
        w       (reduce (fn [acc ent] (apply-datoms acc (:datoms ent))) {} sub-log)]
    {:backend :memory
     :tx-log  sub-log
     :current w
     :next-tx (+ base-tx 1)}))

(defn deltas-since
  "Return ONLY O(|Delta|) datoms committed after `since-tx`."
  [img since-tx]
  (vec (mapcat :datoms (filter (fn [e] (> (:tx e) since-tx)) (:tx-log img)))))

(defn history-frame
  "Ordered transactions after a known basis, including the identity of their parent."
  [img basis]
  (when (or (not (int? basis)) (< basis 0) (> basis (latest-tx img)))
    (throw "unknown image basis"))
  {:version 2 :basis basis :parent (when (pos? basis) (:id (nth (:tx-log img) (dec basis))))
   :tx (latest-tx img) :entries (subvec (:tx-log img) basis)})

(defn apply-history [img frame]
  (let [basis (:basis frame)
        entries (:entries frame)
        log (:tx-log img)
        head (latest-tx img)]
    (when-not (and (= 2 (:version frame)) (vector? entries) (int? basis)
                   (<= 0 basis) (<= basis head) (= (:tx frame) (+ basis (count entries)))
                   (= (:parent frame) (when (pos? basis) (:id (nth log (dec basis))))))
      (throw "image history basis mismatch"))
    ;; Validate the complete batch, including overlaps, before the first write.
    (loop [i 0 parent (:parent frame)]
      (when (< i (count entries))
        (let [e (nth entries i)
              tx (+ basis i 1)]
          (when-not (and (= tx (:tx e)) (vector? (:datoms e))
                         (= e (seal-entry parent tx (:datoms e) (:valid e)))
                         (or (> tx head) (= e (nth log (dec tx)))))
            (throw "divergent or corrupt image transaction"))
          (recur (inc i) (:id e)))))
    (let [fresh (subvec entries (min (count entries) (- head basis)))
          next-image (reduce append-entry img fresh)]
      (persist! img fresh)
      {:image next-image :tx-id (latest-tx next-image) :remote-tx (:tx frame)
       :datoms (vec (mapcat :datoms fresh))})))

(defn encode-deltas-since [img basis]
  (ec.bytes/term-encode (history-frame img basis)))

(defn apply-encoded-deltas [img bytes]
  (let [frame (ec.bytes/term-decode bytes)]
    (if (contains? frame :version)
      (apply-history img frame)
      ;; Legacy projection frames contain no transaction boundaries.
      (let [datoms (:datoms frame)]
        (when-not (and (int? (:tx frame)) (vector? datoms))
          (throw "invalid image delta frame"))
        (assoc (if (empty? datoms)
                 {:image img :tx-id (latest-tx img) :datoms []}
                 (transact img datoms))
               :remote-tx (:tx frame) :projection-only true)))))

;; ── Backwards-Compatible Lens Delegation (Canonical: `ec.lens`) ─────────────

(def project-editable lens/project-editable)
(def putback          lens/putback)
