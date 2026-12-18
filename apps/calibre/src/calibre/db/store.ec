(ns calibre.db.store
  "Persistent & in-memory Datom library store with content-addressed DFile blobs,
   reactive listeners, bitemporal time-travel, and Multiverse speculative branches."
  (:require [clojure.string :as str]
            [ec.core.time]
            [datom]
            [datom.store.durable :as durable]
            [datom.blob.fs :as blob-fs]
            [datom.db.multiverse :as mv]
            [calibre.db.schema :as schema]))

(defn now-ms []
  (ec.core.time/system-time :millisecond))

(defn- gen-uuid []
  (let [hex (ec.io.crypto/hex-encode
             (ec.io.crypto/sha256 (str (ec.sys/pid) ":" (ec.sys/unique-id) ":" (now-ms)))
             :lower)]
    (str (subs hex 0 8) "-" (subs hex 8 12) "-4" (subs hex 13 16) "-a" (subs hex 17 20) "-" (subs hex 20 32))))

(defn open-library!
  "Open or create an Enchant Calibre library at `dir` (or pass `nil`/`:memory`
   for an ephemeral in-memory library). Returns a live library handle map."
  ([] (open-library! nil {}))
  ([dir] (open-library! dir {}))
  ([dir opts]
   (let [mem?  (or (nil? dir) (= dir :memory))
         name* (or (:name opts)
                   (if mem? "Memory Library" (last (remove str/blank? (str/split (str dir) #"/")))))
         st    (when-not mem?
                 (ec.io.files/mkdir-p (str dir))
                 (durable/open (str dir "/library.ecdb")))
         bs    (when-not mem?
                 (blob-fs/open (str dir "/blobs")))
         conn  (if mem?
                 (datom/connect schema/base-schema)
                 (datom/connect-with st schema/base-schema {:blobs bs}))
         db0   (datom/db conn)
         existing-uuid (ffirst (datom/q '[:find ?u :where [?e :library/uuid ?u]] db0))
         lib-uuid (or existing-uuid (gen-uuid))
         _     (when-not existing-uuid
                 (datom/transact! conn [{:db/id -1
                                         :library/uuid lib-uuid
                                         :library/name (str name*)
                                         :library/next-book-id 1}]))
         listeners (atom {})
         branches  (atom {})
         mv-world  (atom (mv/create-world [] [:book/id :book/rating :book/pages] :book/id))]
     {:dir        (when-not mem? (str dir))
      :memory?    mem?
      :name       (str name*)
      :uuid       lib-uuid
      :store      st
      :blobs      bs
      :conn       conn
      :listeners  listeners
      :branches   branches
      :mv-world   mv-world})))

(defn close-library!
  "Flush and cleanly close persistent store handles for `lib`."
  [lib]
  (when-let [st (:store lib)]
    (try (durable/sync! st) (catch _ nil))
    (try (durable/close! st) (catch _ nil)))
  :ok)

(defn db
  "Return the current immutable Datom DB snapshot for `lib`."
  [lib]
  (datom/db (:conn lib)))

(defn as-of
  "Return historical immutable Datom DB snapshot as of transaction `t`."
  [lib t]
  (datom/as-of (db lib) t))

(defn basis-t
  "Current monotonic transaction basis of `lib`."
  [lib]
  (datom/basis-t (db lib)))

(defn add-listener!
  "Subscribe `(fn [event] ...)` to library change events."
  [lib k f]
  (swap! (:listeners lib) assoc k f)
  k)

(defn remove-listener!
  "Unsubscribe listener `k`."
  [lib k]
  (swap! (:listeners lib) dissoc k)
  :ok)

(defn emit-event!
  "Broadcast a typed library event (`:book-created`, `:metadata-changed`,
   `:format-added`, `:formats-removed`, `:books-removed`, `:items-renamed`,
   `:items-removed`, `:book-edited`, `:notes-changed`, `:annotations-changed`,
   `:indexing-progress-changed`) to all listeners."
  [lib ev-type payload]
  (let [ev {:type ev-type :payload payload :at (now-ms) :basis-t (basis-t lib)}]
    (doseq [[_ f] @(:listeners lib)]
      (try (f ev) (catch _ nil)))
    ev))

(defn transact!
  "Commit `tx-data` to `lib` and sync durable WAL if persistent."
  [lib tx-data]
  (let [rep (datom/transact! (:conn lib) tx-data)]
    (when-let [st (:store lib)]
      (try (durable/sync! st) (catch _ nil)))
    rep))

(defn alloc-book-id!
  "Allocate the next monotonic integer `:book/id`."
  [lib]
  (let [d (db lib)
        ent (datom/entity d [:library/uuid (:uuid lib)])
        nxt (or (:library/next-book-id ent) 1)]
    (transact! lib [{:db/id (:db/id ent) :library/next-book-id (inc nxt)}])
    nxt))

;; ── Content-Addressed DFile Helpers ─────────────────────────────────────────

(defn stage-file
  "Stage `bytes-or-str` as a `:db.type/file` DFile descriptor for transaction."
  [bytes-or-str media-type]
  (datom/file bytes-or-str {:media-type (or media-type "application/octet-stream")}))

(defn read-file-bytes
  "Read bytes for a stored `:db.type/file` DFile descriptor from `lib`."
  [lib dfile]
  (when dfile
    (datom/file-bytes (db lib) dfile)))

(defn gc-orphan-blobs!
  "Sweep orphan blobs unreferenced by any live or historical file datom."
  [lib]
  (try (datom/gc-files! (:conn lib)) (catch _ {:swept 0})))

;; ── Multiverse Speculative Branching (Zero-Copy Bulk Preview & Checkpoints) ─

(defn fork-branch!
  "Create a named zero-copy speculative Multiverse branch for previewing bulk
   metadata edits, regex search-and-replace, polish, or Book Editor checkpoints."
  [lib branch-id label]
  (let [bid (str branch-id)
        d   (db lib)
        br  {:id bid
             :label (or label bid)
             :base-t (datom/basis-t d)
             :created-at (now-ms)
             :pending-ops (atom [])
             :mv-branch (mv/fork-branch @(:mv-world lib) bid)}]
    (swap! (:branches lib) assoc bid br)
    {:ok true :branch-id bid :label (:label br) :base-t (:base-t br)}))

(defn branch-stage!
  "Stage a speculative operation `{:op ... :book-id ... :before ... :after ... :tx-data [...]}`
   onto branch `branch-id` without mutating the live library."
  [lib branch-id op-record]
  (if-let [br (get @(:branches lib) (str branch-id))]
    (do
      (swap! (:pending-ops br) conj op-record)
      (when-let [bid (:book-id op-record)]
        (when-let [after (:after op-record)]
          (mv/branch-transact! (:mv-branch br)
                               (mapv (fn [[k v]] [bid k v true]) after))))
      {:ok true :branch-id (:id br) :staged (count @(:pending-ops br))})
    {:ok false :error (str "unknown branch: " branch-id)}))

(defn diff-branch
  "Inspect exact before/after diffs staged on speculative branch `branch-id`."
  [lib branch-id]
  (if-let [br (get @(:branches lib) (str branch-id))]
    (let [ops @(:pending-ops br)]
      {:ok true
       :branch-id (:id br)
       :label (:label br)
       :base-t (:base-t br)
       :ops-count (count ops)
       :changes (mapv #(select-keys % [:op :book-id :before :after :description]) ops)})
    {:ok false :error (str "unknown branch: " branch-id)}))

(defn commit-branch!
  "Atomically promote all staged tx-data on `branch-id` into the live Datom DB."
  [lib branch-id]
  (if-let [br (get @(:branches lib) (str branch-id))]
    (let [ops @(:pending-ops br)
          tx  (vec (mapcat :tx-data ops))]
      (when (seq tx)
        (transact! lib tx))
      (try (mv/commit-branch! @(:mv-world lib) (:mv-branch br)) (catch _ nil))
      (swap! (:branches lib) dissoc (:id br))
      (emit-event! lib :metadata-changed {:branch (:id br) :ops-count (count ops)})
      {:ok true :branch-id (:id br) :committed-ops (count ops) :basis-t (basis-t lib)})
    {:ok false :error (str "unknown branch: " branch-id)}))

(defn discard-branch!
  "Discard speculative branch `branch-id` with zero side effects on live DB."
  [lib branch-id]
  (swap! (:branches lib) dissoc (str branch-id))
  {:ok true :branch-id (str branch-id) :discarded true})
