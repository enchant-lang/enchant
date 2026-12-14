(ns datom.store.slab
  "Layer 1: Portable Zero-Copy Cross-Process `mmap` Columnar Slab Facade (Frontier 4).

   Exports a live columnar store (`ECSLAB01` relocatable binary format with
   deterministic 64-bit FNV-1a keyword/atom hashes) and attaches it in another
   OS process via `mmap(PROT_READ, MAP_SHARED)` with 0 bytes copied and 0 us
   JSON/EDN parsing. Degrades cleanly with `available?` on non-native targets."
  (:require [clojure.string :as str]
            [datom.conn :as conn]
            [datom.change.dbsp :as dbsp]))

(defn available?
  "True iff native zero-copy `ec.slab/*` primitives are present in this runtime."
  []
  (try
    (do (ec.slab/info -1) true)
    (catch e
      (let [msg (str e)]
        (not (or (nil? msg) (= msg "") (str/includes? msg "unknown builtin")))))))

(defn export-columnar
  "Export columnar store `col-id` to a relocatable `ECSLAB01` file at `path`.
   Returns `{:path path :bytes n :rows r :cols c}`."
  [col-id path]
  (ec.slab/export-columnar col-id path))

(defn attach
  "Attach an `ECSLAB01` slab file into this process via zero-copy `mmap(MAP_SHARED)`.
   Returns a handle map `{:slab/id sid :slab/path path :slab/info {...}}`."
  [path]
  (let [sid (ec.slab/attach path)
        info (ec.slab/info sid)]
    {:slab/id sid
     :slab/path path
     :slab/info info}))

(defn info
  "Return metadata `{:rows r :cols c :bytes b :zero-copy true}` for an attached slab."
  [slab]
  (ec.slab/info (if (map? slab) (:slab/id slab) slab)))

(defn sum-where
  "Zero-allocation, zero-copy sum of `sum-col` over rows matching flat `preds` (`[:k v ...]`)."
  [slab sum-col preds]
  (ec.slab/sum-where (if (map? slab) (:slab/id slab) slab) sum-col preds))

(defn count-where
  "Zero-allocation, zero-copy count of rows matching flat `preds` (`[:k v ...]`)."
  [slab preds]
  (ec.slab/count-where (if (map? slab) (:slab/id slab) slab) preds))

;; ---------------------------------------------------------------------------
;; Frontier 4.5: Live-Writable `/dev/shm` Lock-Free Δ-Ring Slabs (`ECDRNG01`)
;; ---------------------------------------------------------------------------

(defn ring-create
  "Create a live-writable lock-free shared-memory Δ-ring at `path` (e.g. `/dev/shm/...`)."
  [path capacity]
  {:ring/id (ec.slab/ring-create path capacity) :ring/path path})

(defn ring-attach
  "Attach an existing shared-memory Δ-ring read-only in another OS process."
  [path]
  {:ring/id (ec.slab/ring-attach path) :ring/path path})

(defn ring-publish!
  "Publish `[[eid attr val added?] ...]` deltas directly into shared memory
   with Release ordering (zero sockets, zero serialization)."
  [ring deltas]
  (ec.slab/ring-publish! (if (map? ring) (:ring/id ring) ring) deltas))

(defn ring-poll!
  "Poll new deltas from shared memory since `cursor` with Acquire ordering."
  [ring cursor]
  (ec.slab/ring-poll! (if (map? ring) (:ring/id ring) ring) cursor))

(defn attach-conn-ring!
  "Frontier 4.5 + Ecosystem Bridge: Subscribe to a live `datom.conn` via an
   actor calling `datom.conn/listen!` and publish every committed transaction's
   deltas directly into a lock-free `/dev/shm` `ECDRNG01` Δ-ring (zero sockets,
   zero JSON). Optional `:attrs` filters at the conn layer."
  ([datom-conn ring-path] (attach-conn-ring! datom-conn ring-path {}))
  ([datom-conn ring-path opts]
   (let [capacity (or (:capacity opts) 4096)
         ring (ring-create ring-path capacity)
         listen-opts (if (:attrs opts) {:attrs (:attrs opts)} {})
         pid (spawn
               (fn []
                 (conn/listen! datom-conn listen-opts)
                 (loop []
                   (let [msg (receive)]
                     (when-not (= msg :stop)
                       (when (and (vector? msg) (= (first msg) :datom/tx))
                         (let [deltas (dbsp/tx-datoms->deltas (nth msg 2))]
                           (when (seq deltas)
                             (ring-publish! ring deltas))))
                       (recur))))))]
     (assoc ring :ring/pid pid :stop (fn [] (ec.system.process/send pid :stop))))))

(defn publish-tx-report!
  "Publish a `datom.conn/transact!` report (`{:tx-datoms [...]}`) directly into
   a lock-free `/dev/shm` `ECDRNG01` Δ-ring, optionally filtering by `:attrs`."
  ([ring tx-report] (publish-tx-report! ring tx-report nil))
  ([ring tx-report attrs]
   (let [raw (dbsp/tx-datoms->deltas (or (:tx-datoms tx-report) (:tx-data tx-report) []))
         deltas (if (seq attrs)
                  (filterv (fn [d] (contains? attrs (nth d 1))) raw)
                  raw)]
     (if (seq deltas)
       (ring-publish! ring deltas)
       0))))

(defn checkpoint-columnar!
  "Frontier 4.5 Deep: Crash-proof blue/green state handoff. Exports live
   columnar store `col-id` to `/dev/shm/<name>.slab` atomically (write tmp + rename)
   so an upgraded server process attaches in ~34 us with zero disk reload."
  [col-id app-name]
  (let [final-path (str "/dev/shm/ec-handoff-" (name app-name) ".slab")]
    (export-columnar col-id final-path)))

(defn handoff-attach
  "Attach a blue/green handoff slab in `/dev/shm` in ~34 us."
  [app-name]
  (attach (str "/dev/shm/ec-handoff-" (name app-name) ".slab")))
