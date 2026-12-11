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

(defn open-store-image
  "Open (or reload) a durable native bitemporal `ec.image` backed by `ec.store`."
  [dir]
  (let [sh      (ec.store/open dir)
        rows    (ec.store/prefix sh "tx/")
        entries (mapv (fn [pair] (ec.bytes/term-decode (second pair))) rows)
        world   (reduce (fn [w ent] (apply-datoms w (:datoms ent))) {} entries)
        max-tx  (if (empty? entries) 0 (:tx (nth entries (- (count entries) 1))))]
    {:backend :store
     :dir     dir
     :store   sh
     :tx-log  entries
     :current world
     :next-tx (+ max-tx 1)}))

(defn open-wasm-image
  "Open (or reload) an offline-persistent browser WASM `ec.image` backed by
   incremental per-tx `ec.storage/*` WAL entries (O(|Delta|) per write!)."
  [storage-key]
  (let [meta-raw (ec.storage/get (str storage-key ":meta"))
        entries  (if (some? meta-raw)
                   (let [meta (ec.bytes/term-decode meta-raw)
                         n    (or (:latest-tx meta) 0)]
                     (loop [i 1 acc []]
                       (if (> i n)
                         acc
                         (let [raw (ec.storage/get (str storage-key ":tx:" i))]
                           (recur (+ i 1)
                                  (if (nil? raw)
                                    acc
                                    (conj acc (ec.bytes/term-decode raw))))))))
                   ;; Backwards-compatible read of legacy single-key log
                   (let [raw (ec.storage/get storage-key)]
                     (if (nil? raw) [] (ec.bytes/term-decode raw))))
        world    (reduce (fn [w ent] (apply-datoms w (:datoms ent))) {} entries)
        max-tx   (if (empty? entries) 0 (:tx (nth entries (- (count entries) 1))))]
    {:backend     :wasm-storage
     :storage-key storage-key
     :tx-log      entries
     :current     world
     :next-tx     (+ max-tx 1)}))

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

(defn transact
  "Commit `datoms` (`[[:add e a v] | [:retract e a]]`) atomically into `img`,
   persisting automatically in O(|Delta|) if backed by `:store` or `:wasm-storage`."
  [img datoms]
  (let [tx-id  (:next-tx img)
        entry  {:tx tx-id :datoms (vec datoms)}
        tx-log (conj (:tx-log img) entry)
        cur2   (apply-datoms (current-world img) datoms)
        img2   (assoc img
                      :tx-log  tx-log
                      :current cur2
                      :next-tx (+ tx-id 1))]
    (cond
      (and (= (:backend img) :store) (:store img))
      (ec.store/put! (:store img) (pad-tx-key tx-id) (ec.bytes/term-encode entry) true)

      (and (= (:backend img) :wasm-storage) (:storage-key img))
      (let [skey (:storage-key img)]
        (ec.storage/put! (str skey ":tx:" tx-id) (ec.bytes/term-encode entry))
        (ec.storage/put! (str skey ":meta") (ec.bytes/term-encode {:latest-tx tx-id})))

      :else nil)
    {:tx-id  tx-id
     :datoms (vec datoms)
     :image  img2}))

(defn transact-memory
  "Pure in-memory commit onto `img` WITHOUT touching disk or `ec.storage`
   (used for speculative optimistic overlays & rebases on top of confirmed state)."
  [img datoms]
  (if (empty? datoms)
    {:tx-id (latest-tx img) :datoms [] :image (assoc img :backend :memory)}
    (let [tx-id  (:next-tx img)
          entry  {:tx tx-id :datoms (vec datoms)}
          tx-log (conj (:tx-log img) entry)
          cur2   (apply-datoms (current-world img) datoms)]
      {:tx-id  tx-id
       :datoms (vec datoms)
       :image  (assoc img
                      :backend :memory
                      :tx-log  tx-log
                      :current cur2
                      :next-tx (+ tx-id 1))})))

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

(defn branch-from
  "Create an in-memory speculative branch of `img` forked at `base-tx`."
  [img base-tx]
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

(defn encode-deltas-since
  "Encode all datoms after `since-tx` into a compact binary ETF frame."
  [img since-tx]
  (ec.bytes/term-encode {:tx (latest-tx img) :datoms (deltas-since img since-tx)}))

(defn apply-encoded-deltas
  "Decode a binary ETF delta frame and commit its datoms into `img`."
  [img etf-bytes]
  (let [frame  (ec.bytes/term-decode etf-bytes)
        datoms (or (:datoms frame) [])]
    (if (empty? datoms)
      {:tx-id (latest-tx img) :datoms [] :image img :remote-tx (:tx frame)}
      (assoc (transact img datoms) :remote-tx (:tx frame)))))

;; ── Backwards-Compatible Lens Delegation (Canonical: `ec.lens`) ─────────────

(def project-editable lens/project-editable)
(def putback          lens/putback)
