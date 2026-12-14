(ns ec.data.store
  "A durable, ordered key/value store, written in Enchant over `ec.io.fd`.

   On disk, a store directory holds three files, byte-compatible with every
   store the former Rust engine wrote:

     ec.wal   append-only log of CRC-32 framed records since the last checkpoint
     ec.snap  sorted snapshot: header, entries, CRC-32 trailer
     ec.idx   sparse index: the byte offset of every 64th snapshot entry

   In memory, the mutations since the last checkpoint live in a persistent
   B-tree (`ec.data.sorted`, the delta); a tombstone records a delete. Reads merge the delta over
   the snapshot. The snapshot is never loaded: a lookup binary-searches the
   sparse index and reads one block with `pread`, so the page cache, not the
   heap, holds the cold data.

   Keys order by bytes. Strings and byte buffers compare by their bytes, so a
   caller may use either.")

;; ── formats ─────────────────────────────────────────────────────────────────

(def ^:private WAL-MAGIC "ECWL")
(def ^:private SNAP-MAGIC "ECSN")
(def ^:private IDX-MAGIC "ECIX")
(def ^:private BLOCK-STRIDE 64)
(def ^:private OP-PUT 1)
(def ^:private OP-DEL 2)
(def ^:private OP-BATCH 3)
(def ^:private TOMB ::tombstone)
(def ^:private FLUSH-BYTES 262144)

(defn- size [b] (ec.data.bytes/size b))
(defn- part [b off n] (ec.data.bytes/part b off n))
(defn- u8 [b off] (ec.data.bytes/u8 b off))
(defn- u32 [b off] (ec.data.bytes/u32 b off))
(defn- u64 [b off] (ec.data.bytes/u64 b off))
(defn- pack [spec] (ec.data.bytes/pack spec))
(defn- cat-bytes [xs] (ec.data.bytes/concat xs))
(defn- cmp [a b] (ec.data.bytes/compare a b))
(defn- same? [a b]
  (if (or (nil? a) (nil? b)) (and (nil? a) (nil? b)) (= 0 (cmp a b))))

(defn- out-bytes
  "A stored value as callers have always received it: text when the bytes
   are valid UTF-8, a byte buffer otherwise. (`string?` cannot tell the two
   apart, and `=` does not equate them, so the check is on the bytes.)"
  [b]
  (if (ec.data.bytes/valid-utf8? b) (ec.data.bytes/to-string b) b))

(defn- ok! [result what]
  (if (and (vector? result) (= :error (first result)))
    (throw (ex-info (str "ec.data.store: " what ": " (second result))
                    {:reason :io :op what :detail (second result)}))
    result))

;; ── the delta (ec.data.sorted) ───────────────────────────────────────────

(def ^:private EMPTY-TREE ec.data.sorted/empty-tree)
(defn- above-lo? [k lo] (ec.data.sorted/above-lo? k lo))
(defn- below-hi? [k hi] (ec.data.sorted/below-hi? k hi))
(defn- empty-range? [lo hi] (ec.data.sorted/empty-range? lo hi))
(defn- lbound [ks k] (ec.data.sorted/lower-index ks k))
(defn- ubound [ks k] (ec.data.sorted/upper-index ks k))
(defn- tree-put [t k v] (ec.data.sorted/put t k v))
(defn- tree-get [t k] (ec.data.sorted/lookup t k))
(defn- tcur-seek [t bound fwd?] (ec.data.sorted/seek t bound fwd?))
(defn- tcur-key [c] (ec.data.sorted/cursor-key c))
(defn- tcur-val [c] (ec.data.sorted/cursor-val c))
(defn- tcur-next [c fwd?] (ec.data.sorted/advance c fwd?))

;; ── the snapshot ────────────────────────────────────────────────────────────

(defn- pread [fd off n] (ec.io.fd/pread fd off n))

(defn- read-file [path]
  (let [fd (ec.io.fd/open path :read)]
    (try (pread fd 0 (ec.io.fd/size fd))
         (finally (ec.io.fd/close fd)))))

(defn- write-file-durably!
  "Write `pieces` to `path` through a temporary sibling, fsync, then rename."
  [path tmp pieces]
  (let [fd (ec.io.fd/open tmp :replace)]
    (try
      (doseq [p pieces] (ec.io.fd/append fd p))
      (ec.io.fd/sync-all fd)
      (finally (ec.io.fd/close fd))))
  (ok! (ec.io.fs/rename tmp path) "rename"))

(defn- snap-key-at
  "The key of the snapshot entry at byte offset `off`."
  [snap off]
  (let [head (pread (:fd snap) off 72)
        klen (u32 head 0)]
    (if (<= (+ 8 klen) (size head))
      (part head 8 klen)
      (pread (:fd snap) (+ off 8) klen))))

(defn- block-end [snap blk]
  (let [offs (:offsets snap)]
    (if (< (inc blk) (count offs)) (nth offs (inc blk)) (:body-end snap))))

(defn- read-block
  "Entries [k v] of snapshot block `blk`, in key order."
  [snap blk]
  (let [start (nth (:offsets snap) blk)
        buf (pread (:fd snap) start (- (block-end snap blk) start))
        n (size buf)]
    (loop [pos 0 out []]
      (if (> (+ pos 8) n)
        out
        (let [kl (u32 buf pos) vl (u32 buf (+ pos 4)) ks (+ pos 8)]
          (if (> (+ ks kl vl) n)
            out
            (recur (+ ks kl vl) (conj out [(part buf ks kl) (part buf (+ ks kl) vl)]))))))))

(defn- block-count-below
  "How many blocks start with a key that `below?` accepts (a binary search
   over the sparse index; each probe reads one key)."
  [snap below?]
  (loop [lo 0 hi (count (:offsets snap))]
    (if (< lo hi)
      (let [mid (quot (+ lo hi) 2)]
        (if (below? (snap-key-at snap (nth (:offsets snap) mid)))
          (recur (inc mid) hi)
          (recur lo mid)))
      lo)))

(defn- snap-get [snap k]
  (when (and snap (pos? (count (:offsets snap))))
    (let [n (block-count-below snap (fn [fk] (<= (cmp fk k) 0)))]
      (when (pos? n)
        (let [rows (read-block snap (dec n))
              i (lbound (mapv first rows) k)]
          (when (and (< i (count rows)) (= 0 (cmp (first (nth rows i)) k)))
            (second (nth rows i))))))))

(defn- idx-offsets
  "The sparse index for a snapshot, when `ec.idx` describes exactly it."
  [idx-path snap-len snap-crc snap-count]
  (when (ec.io.fs/file? idx-path)
    (let [raw (read-file idx-path)]
      (when (and (>= (size raw) 36) (= IDX-MAGIC (ec.data.bytes/to-string (part raw 0 4)))
                 (= snap-len (u64 raw 4)) (= snap-crc (u32 raw 12))
                 (= snap-count (u64 raw 16)) (= BLOCK-STRIDE (u32 raw 24))
                 (= (size raw) (+ 36 (* 8 (u64 raw 28)))))
        (let [n (u64 raw 28)]
          (loop [i 0 out (transient [])]
            (if (< i n)
              (recur (inc i) (conj! out (u64 raw (+ 36 (* 8 i)))))
              (persistent! out))))))))

(defn- idx-pieces [snap-len snap-crc snap-count offsets]
  [(pack [:bytes IDX-MAGIC :u64 snap-len :u32 snap-crc :u64 snap-count
          :u32 BLOCK-STRIDE :u64 (count offsets)])
   (pack (vec (mapcat (fn [o] [:u64 o]) offsets)))])

(defn- scan-offsets!
  "Verify a snapshot's CRC and rebuild its sparse index from the entries."
  [fd len body-end snap-count]
  (let [crc (loop [pos 0 crc 0]
              (if (< pos body-end)
                (let [n (min 1048576 (- body-end pos))]
                  (recur (+ pos n) (ec.data.bytes/crc32 (pread fd pos n) crc)))
                crc))]
    (when-not (= crc (u32 (pread fd body-end 4) 0))
      (throw (ex-info "ec.data.store: snapshot CRC mismatch" {:reason :corrupt-snapshot})))
    (loop [i 0 pos 8 offs (transient [])]
      (if (< i snap-count)
        (do
          (when (> (+ pos 8) body-end)
            (throw (ex-info "ec.data.store: truncated snapshot entry" {:reason :corrupt-snapshot})))
          (let [h (pread fd pos 8)
                next (+ pos 8 (u32 h 0) (u32 h 4))]
            (when (> next body-end)
              (throw (ex-info "ec.data.store: truncated snapshot payload" {:reason :corrupt-snapshot})))
            (recur (inc i) next (if (= 0 (rem i BLOCK-STRIDE)) (conj! offs pos) offs))))
        [crc (persistent! offs)]))))

(defn- snap-open [snap-path idx-path]
  (let [fd (ec.io.fd/open snap-path :read)]
    (try
      (let [len (ec.io.fd/size fd)
            _ (when (< len 12)
                (throw (ex-info "ec.data.store: corrupt snapshot header" {:reason :corrupt-snapshot})))
            head (pread fd 0 8)
            _ (when-not (= SNAP-MAGIC (ec.data.bytes/to-string (part head 0 4)))
                (throw (ex-info "ec.data.store: corrupt snapshot header" {:reason :corrupt-snapshot})))
            snap-count (u32 head 4)
            body-end (- len 4)
            crc (u32 (pread fd body-end 4) 0)
            offsets (or (idx-offsets idx-path len crc snap-count)
                        (let [r (scan-offsets! fd len body-end snap-count)
                              offs (nth r 1)]
                          (try (write-file-durably! idx-path (str idx-path ".tmp")
                                                    (idx-pieces len crc snap-count offs))
                               (catch _ nil))
                          offs))]
        {:fd fd :len len :body-end body-end :count snap-count :offsets offsets})
      (catch e
        (ec.io.fd/close fd)
        (throw e)))))

;; A snapshot cursor is {:blk b :rows [[k v]..] :i i}.

(defn- scur-fix [snap c fwd?]
  (loop [c c]
    (let [i (:i c) rows (:rows c) b (:blk c)]
      (cond
        (if fwd? (< i (count rows)) (>= i 0)) c
        (if fwd? (< (inc b) (count (:offsets snap))) (pos? b))
        (let [nb ((if fwd? inc dec) b) nrows (read-block snap nb)]
          (recur {:blk nb :rows nrows :i (if fwd? 0 (dec (count nrows)))}))
        :else nil))))

(defn- scur-seek [snap bound fwd?]
  (when (and snap (pos? (count (:offsets snap))))
    (let [nblocks (count (:offsets snap))
          blk (cond
                fwd?
                (if (nil? bound)
                  0
                  (let [k (nth bound 0) incl? (nth bound 1)]
                    (max 0 (dec (block-count-below
                                 snap (fn [fk] (let [c (cmp fk k)] (if incl? (neg? c) (<= c 0)))))))))
                (nil? bound) (dec nblocks)
                :else (max 0 (dec (block-count-below
                                   snap (fn [fk] (<= (cmp fk (nth bound 0)) 0))))))
          rows (read-block snap blk)
          i (if (nil? bound)
              (if fwd? 0 (dec (count rows)))
              (let [ks (mapv first rows) k (nth bound 0) incl? (nth bound 1)]
                (if fwd?
                  (if incl? (lbound ks k) (ubound ks k))
                  (dec (if incl? (ubound ks k) (lbound ks k))))))]
      (scur-fix snap {:blk blk :rows rows :i i} fwd?))))

(defn- scur-entry [c] (nth (:rows c) (:i c)))
(defn- scur-next [snap c fwd?] (scur-fix snap (update c :i (if fwd? inc dec)) fwd?))

;; ── merge iteration ─────────────────────────────────────────────────────────

(defn- visit-state
  "Call (f k v) for each live entry in [lo, hi] in key order (reverse order
   when `rev?`), until f returns false. Delta entries shadow the snapshot."
  [st lo hi rev? f]
  (when-not (empty-range? lo hi)
    (let [fwd? (not rev?)
          snap (:snap st)
          tree (:delta st)
          start (if fwd? lo hi)
          inside? (if fwd? (fn [k] (below-hi? k hi)) (fn [k] (above-lo? k lo)))
          before? (if fwd? (fn [c] (neg? c)) (fn [c] (pos? c)))]
      (loop [s (scur-seek snap start fwd?)
             d (tcur-seek tree start fwd?)]
        (let [se (when s (let [e (scur-entry s)] (when (inside? (nth e 0)) e)))
              dk (when d (let [k (tcur-key d)] (when (inside? k) k)))]
          (cond
            (and (nil? se) (nil? dk)) nil

            (or (nil? dk) (and se (before? (cmp (nth se 0) dk))))
            (when (f (nth se 0) (nth se 1))
              (recur (scur-next snap s fwd?) d))

            :else
            (let [v (tcur-val d)
                  s2 (if (and se (= 0 (cmp (nth se 0) dk))) (scur-next snap s fwd?) s)]
              (if (= v TOMB)
                (recur s2 (tcur-next d fwd?))
                (when (f dk v)
                  (recur s2 (tcur-next d fwd?)))))))))))

(defn- live-count
  "Live keys: the snapshot's count, plus delta puts of new keys, minus
   delta deletes of snapshot keys."
  [st]
  (let [snap (:snap st)]
    (loop [c (tcur-seek (:delta st) nil true) n (if snap (:count snap) 0)]
      (if (nil? c)
        (max 0 n)
        (let [tomb? (= TOMB (tcur-val c))
              in-snap? (some? (snap-get snap (tcur-key c)))]
          (recur (tcur-next c true)
                 (cond (and tomb? in-snap?) (dec n)
                       (and (not tomb?) (not in-snap?)) (inc n)
                       :else n)))))))

;; ── the write-ahead log ─────────────────────────────────────────────────────

(defn- frame
  "One WAL record: magic, op, payload length, payload, CRC-32 of the rest."
  [op payload]
  (let [head (pack [:bytes WAL-MAGIC :u8 op :u32 (size payload)])
        crc (ec.data.bytes/crc32 payload (ec.data.bytes/crc32 head 0))]
    (cat-bytes [head payload (pack [:u32 crc])])))

(defn- put-payload [k v]
  (cat-bytes [(pack [:u32 (size k)]) k v]))

;; Append the three segments directly. Flattening one sequence per operation
;; repeatedly copies the accumulated batch on the native runtime.
(defn- batch-payload [ops]
  (loop [i 0 parts [(pack [:u32 (count ops)])] chunks []]
    (if (= i (count ops))
      (if (empty? chunks) (cat-bytes parts)
        (cat-bytes (conj chunks (cat-bytes parts))))
      (let [op (nth ops i) put? (= :put (nth op 0))
            k (nth op 1) v (if put? (nth op 2) "")
            next (conj parts (pack [:u8 (if put? OP-PUT OP-DEL) :u32 (size k) :u32 (size v)]) k v)]
        (if (>= (count next) 384)
          (recur (inc i) [] (conj chunks (cat-bytes next)))
          (recur (inc i) next chunks))))))

(defn- apply-batch [tree payload]
  (let [n (if (>= (size payload) 4) (u32 payload 0) 0)
        len (size payload)]
    (loop [i 0 p 4 t tree]
      (if (or (>= i n) (> (+ p 9) len))
        t
        (let [kind (u8 payload p) kl (u32 payload (+ p 1)) vl (u32 payload (+ p 5)) ks (+ p 9)]
          (if (> (+ ks kl vl) len)
            t
            (recur (inc i) (+ ks kl vl)
                   (cond
                     (= kind OP-PUT) (tree-put t (part payload ks kl) (part payload (+ ks kl) vl))
                     (= kind OP-DEL) (tree-put t (part payload ks kl) TOMB)
                     :else t))))))))

(defn- replay
  "Replay every intact WAL record. Returns [tree records valid-bytes]; the
   first torn or corrupt record ends the log."
  [raw]
  (let [len (size raw)]
    (loop [pos 0 n 0 t EMPTY-TREE]
      (if (or (> (+ pos 9) len) (not= WAL-MAGIC (ec.data.bytes/to-string (part raw pos 4))))
        [t n pos]
        (let [op (u8 raw (+ pos 4))
              plen (u32 raw (+ pos 5))
              end (+ pos 9 plen 4)]
          (if (or (> end len)
                  (not= (u32 raw (- end 4)) (ec.data.bytes/crc32 (part raw pos (+ 9 plen)) 0)))
            [t n pos]
            (let [payload (part raw (+ pos 9) plen)
                  t2 (cond
                       (= op OP-PUT) (let [kl (u32 payload 0)]
                                       (if (<= (+ 4 kl) plen)
                                         (tree-put t (part payload 4 kl) (part payload (+ 4 kl) (- plen 4 kl)))
                                         t))
                       (= op OP-DEL) (tree-put t payload TOMB)
                       (= op OP-BATCH) (apply-batch t payload)
                       :else nil)]
              (if (nil? t2)
                [t n pos]
                (recur end (inc n) t2)))))))))

;; ── handles ─────────────────────────────────────────────────────────────────

(defn- path [dir file] (str dir "/" file))

(defn- legacy-fjall? [dir]
  (and (ec.io.fs/dir? dir)
       (or (ec.io.fs/file? (path dir "version")) (ec.io.fs/dir? (path dir "partitions")))
       (not (ec.io.fs/exists? (path dir "ec.wal")))
       (not (ec.io.fs/exists? (path dir "ec.snap")))))

(defn- live! [h]
  (let [st @(:state h)]
    (when-not (:open? st)
      (throw (ex-info "ec.data.store: closed store handle" {:reason :closed :dir (:dir h)})))
    st))

(defn- write! [h op payload sync? apply-fn]
  (ec.runtime.process/with-lock (:lock h)
    (fn []
      (let [st (live! h)
            fr (frame op payload)]
        (ec.io.fd/append (:wal st) fr)
        (when sync? (ec.io.fd/sync (:wal st)))
        (swap! (:state h) (fn [s] (-> s
                                      (update :delta apply-fn)
                                      (update :wal-records inc)
                                      (update :wal-bytes + (size fr)))))
        :ok))))

(defn open
  "Open (or create) the store in directory `dir`. Takes the exclusive writer
   lock on its WAL; another open handle on the same directory raises
   `{:reason :store-already-open}`."
  [dir]
  (when (ec.io.fs/file? (path dir "ec.sealed"))
    (throw (ex-info "Sealed WAL requires ec.data.durable" {:reason :sealed-wal})))
  (when (ec.io.fs/file? (path dir "ec.ranges"))
    (throw (ex-info "Range store requires ec.data.durable" {:reason :range-store})))
  (when (legacy-fjall? dir)
    (throw (ex-info (str "refusing to open legacy BEAM fjall store in place at `" dir
                         "` (no ec.wal); migrate a snapshot first")
                    {:reason :legacy-store :dir dir})))
  (ok! (ec.io.fs/mkdir-p dir) "mkdir")
  (let [wal-path (path dir "ec.wal")
        wal (ec.io.fd/open wal-path :rw)]
    (when-not (ec.io.fd/try-lock wal)
      (ec.io.fd/close wal)
      (throw (ex-info (str "Store is already open: " dir)
                      {:reason :store-already-open :path dir :locked-path wal-path})))
    (try
      ;; Recheck under the lock, including interrupted format activation.
      ;; The legacy reader otherwise mistakes an ECW2 header for a torn tail.
      (when (or (ec.io.fs/file? (path dir "ec.sealed"))
                (and (>= (ec.io.fd/size wal) 4)
                     (= "ECW2" (ec.data.bytes/to-string (pread wal 0 4)))))
        (throw (ex-info "Sealed WAL requires ec.data.durable" {:reason :sealed-wal})))
      (let [snap-path (path dir "ec.snap")
            snap (when (ec.io.fs/file? snap-path) (snap-open snap-path (path dir "ec.idx")))
            r (replay (pread wal 0 (ec.io.fd/size wal)))
            valid (nth r 2)]
        (when (> (ec.io.fd/size wal) valid)
          (ec.io.fd/truncate wal valid))
        {:ec.data.store/dir dir
         :dir dir
         :lock (ec.runtime.process/lock)
         :state (atom {:open? true :wal wal :snap snap :delta (nth r 0)
                       :wal-records (nth r 1) :wal-bytes valid})})
      (catch e
        (ec.io.fd/close wal)
        (throw e)))))

(defn alive?
  "Whether `h` is an open store handle."
  [h]
  (boolean (and (map? h) (:state h) (:open? @(:state h)))))

(defn close
  "Sync and close the store, releasing its writer lock. Idempotent."
  [h]
  (when (alive? h)
    (ec.runtime.process/with-lock (:lock h)
      (fn []
        (let [st @(:state h)]
          (when (:open? st)
            (try (ec.io.fd/sync (:wal st)) (catch _ nil))
            (ec.io.fd/close (:wal st))
            (when-let [s (:snap st)] (ec.io.fd/close (:fd s)))
            (swap! (:state h) assoc :open? false :delta EMPTY-TREE :snap nil))))))
  :ok)

(defn- lookup [h k default]
  (let [st (live! h)
        dv (tree-get (:delta st) k)]
    (cond
      (= dv TOMB) default
      (some? dv) (out-bytes dv)
      :else (let [sv (snap-get (:snap st) k)] (if (some? sv) (out-bytes sv) default)))))

;; `get` and `range` shadow core names. Each arity calls a private helper
;; rather than itself, so no call goes through the core intrinsic.
(defn get
  "The value at key `k`, or `default` (nil)."
  ([h k] (lookup h k nil))
  ([h k default] (lookup h k default)))

(defn put!
  "Write `v` at `k`; with `sync?`, fsync the WAL before returning."
  ([h k v] (put! h k v false))
  ([h k v sync?]
   (write! h OP-PUT (put-payload k v) sync? (fn [t] (tree-put t k v)))))

(defn delete!
  "Delete key `k`."
  ([h k] (delete! h k false))
  ([h k sync?]
   (write! h OP-DEL k sync? (fn [t] (tree-put t k TOMB)))))

(defn- raw-get [st k]
  (let [dv (tree-get (:delta st) k)]
    (cond (= dv TOMB) nil (some? dv) dv :else (snap-get (:snap st) k))))

(defn cas!
  "Write `new-v` at `k` only when its current value equals `expected` (nil
   meaning absent). Durable before returning. Returns whether it wrote."
  [h k expected new-v]
  (ec.runtime.process/with-lock (:lock h)
    (fn []
      (let [st (live! h)]
        (if (same? (raw-get st k) expected)
          (do (write! h OP-PUT (put-payload k new-v) true (fn [t] (tree-put t k new-v))) true)
          false)))))

(defn- op-form
  "[:put k v] or [:delete k nil] from a vector or tuple operation."
  [op]
  (let [n (count op) tag (when (pos? n) (nth op 0))]
    (cond
      (and (= tag :put) (>= n 3)) [:put (nth op 1) (nth op 2)]
      (and (contains? #{:del :delete} tag) (>= n 2)) [:delete (nth op 1) nil]
      :else nil)))

(defn commit!
  "Apply `ops` ([:put k v] / [:delete k]) atomically as one WAL record.
   `sync?` defaults to true. With `guard` [k expected], commit only when key
   k holds `expected` (nil meaning absent). Returns the number of operations,
   or nil when the guard refused."
  ([h ops] (commit! h ops true nil))
  ([h ops sync?] (commit! h ops sync? nil))
  ([h ops sync? guard]
   (let [ops (vec (keep op-form ops))]
     (ec.runtime.process/with-lock (:lock h)
       (fn []
         (let [st (live! h)]
           (if (and guard (not (same? (raw-get st (nth guard 0)) (nth guard 1))))
             nil
             (do
               (write! h OP-BATCH (batch-payload ops) sync?
                       (fn [t] (reduce (fn [t op]
                                         (tree-put t (nth op 1) (if (= :put (nth op 0)) (nth op 2) TOMB)))
                                       t ops)))
               (count ops)))))))))

(defn visit
  "Call (f k v) on each live entry between `lo` and `hi` in key order, or
   reverse order when `rev?`, until f returns false. A bound is nil
   (unbounded) or [key inclusive?]. Keys and values arrive as stored bytes."
  [h lo hi rev? f]
  (visit-state (live! h) lo hi rev? f)
  nil)

(defn scan
  "A bounded page of live entries. Options:
     :lo / :hi           bounds, nil or [key inclusive?]
     :reverse?           walk from :hi down
     :limit              most entries to return (nil: no limit)
     :max-bytes          byte budget for keys plus values
     :strict-bytes?      apply the budget to the first entry too, so a short
                         budget leaves the cursor where it was
   Returns {:entries [[k v]..] :last k :bytes n :byte-limited? b :more? b}."
  [h opts]
  (let [limit (:limit opts)
        max-bytes (:max-bytes opts)
        strict? (:strict-bytes? opts)
        acc (volatile! {:entries (transient []) :n 0 :bytes 0 :last nil
                        :byte-limited? false :more? false})]
    (visit h (:lo opts) (:hi opts) (:reverse? opts)
           (fn [k v]
             (let [a @acc
                   row (+ (size k) (size v))]
               (cond
                 (and limit (>= (:n a) limit)) (do (vswap! acc assoc :more? true) false)
                 (and max-bytes
                      (or strict? (pos? (:n a)))
                      (> row (- max-bytes (:bytes a))))
                 (do (vswap! acc assoc :byte-limited? true :more? true) false)
                 :else
                 (do (vreset! acc (assoc a :entries (conj! (:entries a) [k v]) :n (inc (:n a))
                                         :bytes (+ (:bytes a) row) :last k))
                     true)))))
    (let [a @acc]
      {:entries (persistent! (:entries a)) :last (:last a) :bytes (:bytes a)
       :byte-limited? (:byte-limited? a) :more? (:more? a)})))

(defn count-keys
  "Count the live keys in [lo, hi] (both inclusive, nil unbounded), stopping
   at `limit`. Returns {:count n :capped b}: :capped means the range holds at
   least `limit` keys, and no key past the limit is read."
  [h lo hi limit]
  (if (<= limit 0)
    {:count 0 :capped true}
    (let [n (volatile! 0)]
      (visit h (when (some? lo) [lo true]) (when (some? hi) [hi true]) false
             (fn [_ _] (vswap! n inc) (< @n limit)))
      {:count @n :capped (>= @n limit)})))

(defn- excl-bound [k] (when (some? k) [k false]))
(defn- incl-bound [k] (when (some? k) [k true]))

(defn count-range
  "Count live keys in [lo, hi) (hi exclusive), at most `limit`."
  ([h lo hi] (count-range h lo hi nil))
  ([h lo hi limit]
   (let [n (volatile! 0)]
     (visit h (incl-bound lo) (excl-bound hi) false
            (fn [_ _] (if (and limit (>= @n limit)) false (do (vswap! n inc) true))))
     @n)))

(defn- range-entries [h lo hi limit]
  (mapv (fn [e] [(out-bytes (nth e 0)) (out-bytes (nth e 1))])
        (:entries (scan h {:lo (incl-bound lo) :hi (excl-bound hi) :limit limit}))))

(defn range
  "Entries [k v] with lo <= k < hi, at most `limit`."
  ([h lo hi] (range-entries h lo hi nil))
  ([h lo hi limit] (range-entries h lo hi limit)))

(defn- prefix-of? [k pfx]
  (let [n (size pfx)]
    (and (>= (size k) n) (= 0 (cmp (part k 0 n) pfx)))))

(defn prefix
  "Entries [k v] whose key starts with `pfx`, at most `limit`."
  ([h pfx] (prefix h pfx nil))
  ([h pfx limit]
   (let [out (volatile! (transient []))
         n (volatile! 0)]
     (visit h [pfx true] nil false
            (fn [k v]
              (if (or (not (prefix-of? k pfx)) (and limit (>= @n limit)))
                false
                (do (vswap! out conj! [(out-bytes k) (out-bytes v)]) (vswap! n inc) true))))
     (persistent! @out))))

(defn- page-bounds
  "Bounds for a cursor page: forward from `start` (or after `after`) up to
   `stop`; in reverse from `stop` (or before `after`) down to `start`."
  [start after stop rev?]
  (if rev?
    [(incl-bound start) (if (some? after) [after false] (incl-bound stop))]
    [(if (some? after) [after false] (incl-bound start)) (incl-bound stop)]))

(defn range-page
  "A cursor page of raw entries. The first entry is always admitted; later
   entries stop at `max-bytes`. Returns
   {:entries [[k v]..] :last k :done? b :byte-limited? b :bytes n}."
  [h start after stop limit rev? max-bytes]
  (let [b (page-bounds start after stop rev?)
        r (scan h {:lo (nth b 0) :hi (nth b 1) :reverse? rev? :limit limit :max-bytes max-bytes})]
    {:entries (:entries r) :last (:last r) :done? (not (:more? r))
     :byte-limited? (:byte-limited? r) :bytes (:bytes r)}))

(defn page
  "A cursor page under a strict byte budget (the first entry included), as
   the Datom page protocols require. Same arguments as `range-page`."
  [h start after stop limit rev? max-bytes]
  (let [b (page-bounds start after stop rev?)]
    (scan h {:lo (nth b 0) :hi (nth b 1) :reverse? rev? :limit limit
             :max-bytes max-bytes :strict-bytes? true})))

(defn sync!
  "Fsync the WAL."
  [h]
  (ec.io.fd/sync (:wal (live! h)))
  :ok)

(defn checkpoint!
  "Compact the WAL into a new snapshot and index, then empty the WAL.
   Returns {:entries n :bytes b}."
  [h]
  (ec.runtime.process/with-lock (:lock h)
    (fn []
      (let [st (live! h)
            dir (:dir h)
            snap-path (path dir "ec.snap")
            tmp-path (path dir "ec.snap.tmp")
            n (live-count st)
            fd (ec.io.fd/open tmp-path :replace)
            header (pack [:bytes SNAP-MAGIC :u32 n])
            acc (volatile! {:crc (ec.data.bytes/crc32 header 0) :off 8 :i 0
                            :offsets (transient []) :buf [header] :buffered 8})]
        (try
          (visit-state st nil nil false
                       (fn [k v]
                         (let [a @acc
                               head (pack [:u32 (size k) :u32 (size v)])
                               crc (ec.data.bytes/crc32 v (ec.data.bytes/crc32 k (ec.data.bytes/crc32 head (:crc a))))
                               len (+ 8 (size k) (size v))
                               a2 (assoc a :crc crc :off (+ (:off a) len) :i (inc (:i a))
                                         :offsets (if (= 0 (rem (:i a) BLOCK-STRIDE))
                                                    (conj! (:offsets a) (:off a))
                                                    (:offsets a))
                                         :buf (conj (:buf a) head k v)
                                         :buffered (+ (:buffered a) len))]
                           (if (>= (:buffered a2) FLUSH-BYTES)
                             (do (ec.io.fd/append fd (cat-bytes (:buf a2)))
                                 (vreset! acc (assoc a2 :buf [] :buffered 0)))
                             (vreset! acc a2))
                           true)))
          (let [a @acc]
            (ec.io.fd/append fd (cat-bytes (conj (:buf a) (pack [:u32 (:crc a)]))))
            (ec.io.fd/sync-all fd))
          (finally (ec.io.fd/close fd)))
        (let [a @acc
              total (+ (:off a) 4)
              offsets (persistent! (:offsets a))]
          (ok! (ec.io.fs/rename tmp-path snap-path) "rename snapshot")
          (try (write-file-durably! (path dir "ec.idx") (path dir "ec.idx.tmp")
                                    (idx-pieces total (:crc a) (:i a) offsets))
               (catch _ nil))
          (let [snap (snap-open snap-path (path dir "ec.idx"))]
            (when-let [old (:snap st)] (ec.io.fd/close (:fd old)))
            (ec.io.fd/truncate (:wal st) 0)
            (ec.io.fd/sync (:wal st))
            (swap! (:state h) assoc :snap snap :delta EMPTY-TREE :wal-records 0 :wal-bytes 0))
          {:entries (:i a) :bytes total})))))

(defn stats
  "{:keys :wal-records :wal-bytes :dir}"
  [h]
  (let [st (live! h)]
    {:keys (live-count st) :wal-records (:wal-records st) :wal-bytes (:wal-bytes st) :dir (:dir h)}))
