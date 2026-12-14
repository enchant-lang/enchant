(ns ec.data.durable
  "A durable, ordered key/value store, written in Enchant over `ec.io.fd`.

   The default layout retains the legacy files and adds a rebuildable index checksum:

     ec.wal   append-only log of CRC-32 framed records since the last drain
     ec.snap  sorted snapshot: header, entries, CRC-32 trailer
     ec.idx   sparse index: the byte offset of every 64th snapshot entry

   In memory, the mutations since the last drain live in a persistent
   B-tree (`ec.data.sorted`, the delta); a tombstone records a delete. Reads merge the delta over
   the snapshot. Open verifies its CRC in bounded chunks. A lookup searches
   the sparse index with pread and fetches only the matching payload.

   With :layout :ranges, the first checkpoint writes an ECR1 directory
   and an immutable page pack. Old binaries reject this layout. Subsequent
   opens recognize it automatically. Payload verification happens on access
   or via verify-ranges!. Compact explicitly to reclaim dead pages.
   :paged-ranges opts into ECR2 at checkpoint. It stores the directory
   in immutable checked nodes and reuses unchanged subtrees. Opening ECR1
   with this option upgrades its directory on the next checkpoint.

   Keys order by bytes. Strings and byte buffers compare by their bytes, so a
   caller may use either."
  (:require [ec.data.sorted] [ec.data.sorted.batch :as batch] [ec.data.ranges :as ranges]))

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
    (throw (ex-info (str "ec.data.durable: " what ": " (second result))
                    {:reason :io :op what :detail (second result)}))
    result))

;; ── the delta (ec.data.sorted) ───────────────────────────────────────────

(def ^:private EMPTY-TREE ec.data.sorted/empty-tree)
(defn- above-lo? [k lo] (ec.data.sorted/above-lo? k lo))
(defn- below-hi? [k hi] (ec.data.sorted/below-hi? k hi))
(defn- empty-range? [lo hi] (ec.data.sorted/empty-range? lo hi))
(defn- tree-put [t k v] (ec.data.sorted/put t k v))
(defn- tree-get [t k] (ec.data.sorted/lookup t k))
(defn- tcur-seek [t bound fwd?] (ec.data.sorted/seek t bound fwd?))
(defn- tcur-key [c] (ec.data.sorted/cursor-key c))
(defn- tcur-val [c] (ec.data.sorted/cursor-val c))
(defn- tcur-next [c fwd?] (ec.data.sorted/advance c fwd?))

;; ── the snapshot ────────────────────────────────────────────────────────────

(defn- pread [fd off n] (ec.io.fd/pread fd off n))

(defn- sync-dir! [dir]
  (let [fd (ec.io.fd/open dir :read)]
    (try (ec.io.fd/sync-all fd) (finally (ec.io.fd/close fd)))))

(defn- corrupt! [reason]
  (throw (ex-info (str "Invalid durable store " reason) {:reason reason})))

(defn- checked-read [fd off n]
  (let [b (pread fd off n)]
    (when-not (= n (size b)) (corrupt! :short-read))
    b))

(defn- offset-at [snap i]
  (u64 (checked-read (:idx snap) (+ 36 (* 8 i)) 8) 0))

(defn- block-end [snap blk]
  (if (< (inc blk) (:blocks snap)) (offset-at snap (inc blk)) (:body-end snap)))

;; Retain only keys and value locations. A one-row query must never
;; allocate the other 63 payloads, even when they span gigabytes.
(defn- row-at [snap pos end]
  (when (or (< pos 8) (> (+ pos 8) end)) (corrupt! :bad-offset))
  (let [h (checked-read (:fd snap) pos 8)
        kl (u32 h 0) vl (u32 h 4) start (+ pos 8 kl)]
    (when (> (+ start vl) end) (corrupt! :bad-length))
    [(checked-read (:fd snap) (+ pos 8) kl) start vl]))

(defn- row-value [snap row]
  (if (:generation snap) (ranges/value row)
    (checked-read (:fd snap) (nth row 1) (nth row 2))))

(defn- snap-key-at [snap off]
  (first (row-at snap off (:body-end snap))))

(defn- legacy-block [snap blk]
  (let [end (block-end snap blk)]
    (loop [pos (offset-at snap blk) out []]
      (if (= pos end)
        out
        (let [row (row-at snap pos end)]
          (when (>= (count out) BLOCK-STRIDE) (corrupt! :invalid-index))
          (recur (+ (nth row 1) (nth row 2)) (conj out row)))))))

(defn- read-block [snap blk]
  (if (:generation snap) (ranges/rows snap blk) (legacy-block snap blk)))

(defn- block-count-below
  "Count blocks starting below k, including equality when requested."
  [snap k inclusive?]
  (if (:dir-root snap)
    (ranges/count-below snap k inclusive?)
    (loop [lo 0 hi (:blocks snap)]
      (if (< lo hi)
        (let [mid (quot (+ lo hi) 2)
              c (if (:generation snap) (ranges/compare-first snap mid k)
                  (cmp (snap-key-at snap (offset-at snap mid)) k))]
          (if (if inclusive? (<= c 0) (neg? c))
            (recur (inc mid) hi)
            (recur lo mid)))
        lo))))

(defn- row-index
  "First key at least k, or strictly greater for an upper bound."
  [rows k upper?]
  (loop [lo 0 hi (count rows)]
    (if (= lo hi) lo
      (let [mid (quot (+ lo hi) 2)
            c (cmp (first (nth rows mid)) k)]
        (if (or (neg? c) (and upper? (zero? c)))
          (recur (inc mid) hi)
          (recur lo mid))))))

(defn- lookup-view [snap]
  ;; Reuse one verified directory leaf within this access only.
  (cond-> snap (:dir-root snap) (assoc :dir-window (volatile! nil))))

(defn- snap-row [snap k]
  (when (and snap (pos? (:blocks snap)))
    (let [snap (lookup-view snap) n (block-count-below snap k true)]
      (when (pos? n)
        (if (:generation snap)
          (let [rows (ranges/rows snap (dec n)) i (row-index rows k false)]
            (when (and (< i (count rows)) (zero? (cmp k (first (nth rows i))))) (nth rows i)))
          (let [blk (dec n) end (block-end snap blk)]
          (loop [pos (offset-at snap blk)]
            (when (< pos end)
              (let [row (row-at snap pos end) c (cmp (first row) k)]
                (cond (zero? c) row
                      (neg? c) (recur (+ (nth row 1) (nth row 2)))))))))))))

(defn- snap-get [snap k]
  (when-let [row (snap-row snap k)] (row-value snap row)))

(defn- checksum [fd len]
  (loop [pos 0 crc 0]
    (if (< pos len)
      (let [n (min 1048576 (- len pos))]
        (recur (+ pos n) (ec.data.bytes/crc32 (checked-read fd pos n) crc)))
      crc)))

(defn- index-header [len crc n]
  (pack [:bytes IDX-MAGIC :u64 len :u32 crc :u64 n :u32 BLOCK-STRIDE
         :u64 (quot (+ n (dec BLOCK-STRIDE)) BLOCK-STRIDE)]))

(defn- begin-index [path]
  (let [idx (ec.io.fd/open (str path ".tmp") :replace)]
    (ec.io.fd/append idx (index-header 0 0 0))
    idx))

(defn- finish-index! [path idx len crc n]
  ;; ECIX stays byte-compatible. The optional checksum covers the header
  ;; and all offsets, so a stale or damaged index can always be discarded.
  (ec.io.fd/write-at idx 0 (index-header len crc n))
  (ec.io.fd/sync-all idx)
  (let [sum (checksum idx (ec.io.fd/size idx))
        tmp (str path ".crc.tmp")
        fd (ec.io.fd/open tmp :replace)]
    (try (ec.io.fd/append fd (pack [:u32 sum]))
         (ec.io.fd/sync-all fd)
         (finally (ec.io.fd/close fd)))
    (ok! (ec.io.fs/rename (str path ".tmp") path) "publish index")
    (ok! (ec.io.fs/rename tmp (str path ".crc")) "publish index checksum"))
  idx)

(defn- matching-index [path len crc n blocks]
  (let [check-path (str path ".crc")]
    (when (and (ec.io.fs/file? path) (ec.io.fs/file? check-path))
      (let [fd (ec.io.fd/open path :read)
            check (ec.io.fd/open check-path :read)
            expected (try (pread check 0 4) (finally (ec.io.fd/close check)))
            bytes (+ 36 (* 8 blocks))]
        (if (and (= 4 (size expected)) (= bytes (ec.io.fd/size fd))
                 (same? (index-header len crc n) (pread fd 0 36))
                 (= (u32 expected 0) (checksum fd bytes)))
          fd
          (do (ec.io.fd/close fd) nil))))))

(defn- rebuild-index! [fd path len crc n]
  (let [idx (begin-index path) end (- len 4)]
    (loop [i 0 pos 8]
      (if (< i n)
        (let [h (checked-read fd pos 8)
              next (+ pos 8 (u32 h 0) (u32 h 4))]
          (when (> next end) (corrupt! :truncated-snapshot))
          (when (zero? (rem i BLOCK-STRIDE)) (ec.io.fd/append idx (pack [:u64 pos])))
          (recur (inc i) next))
        (when-not (= pos end) (corrupt! :invalid-count))))
    (finish-index! path idx len crc n)))

(defn- snap-open [snap-path idx-path verify?]
  (let [fd (ec.io.fd/open snap-path :read)]
    (try
      (let [len (ec.io.fd/size fd)
            _ (when (< len 12)
                (throw (ex-info "ec.data.durable: corrupt snapshot header" {:reason :corrupt-snapshot})))
            head (pread fd 0 8)
            _ (when-not (= SNAP-MAGIC (ec.data.bytes/to-string (part head 0 4)))
                (throw (ex-info "ec.data.durable: corrupt snapshot header" {:reason :corrupt-snapshot})))
            snap-count (u32 head 4)
            body-end (- len 4)
            crc (u32 (pread fd body-end 4) 0)
            blocks (quot (+ snap-count (dec BLOCK-STRIDE)) BLOCK-STRIDE)
            _ (when (and verify? (not= crc (checksum fd body-end))) (corrupt! :snapshot-crc))
            idx (or (matching-index idx-path len crc snap-count blocks)
                    (rebuild-index! fd idx-path len crc snap-count))]

        {:fd fd :len len :body-end body-end :count snap-count :blocks blocks :idx idx})
      (catch e
        (ec.io.fd/close fd)
        (throw e)))))

;; A snapshot cursor is {:blk b :rows [[k v]..] :i i}.

(defn- scur-fix [snap c fwd?]
  (loop [c c]
    (let [i (:i c) rows (:rows c) b (:blk c)]
      (cond
        (if fwd? (< i (count rows)) (>= i 0)) c
        (if fwd? (< (inc b) (:blocks snap)) (pos? b))
        (let [nb ((if fwd? inc dec) b) nrows (read-block snap nb)]
          (recur {:blk nb :rows nrows :i (if fwd? 0 (dec (count nrows)))}))
        :else nil))))

(defn- scur-seek [snap bound fwd?]
  (when (and snap (pos? (:blocks snap)))
    (let [nblocks (:blocks snap)
          blk (if (nil? bound)
                (if fwd? 0 (dec nblocks))
                (max 0 (dec (block-count-below snap (nth bound 0)
                                                (not (and fwd? (nth bound 1)))))))
          rows (read-block snap blk)
          i (if (nil? bound)
              (if fwd? 0 (dec (count rows)))
              (let [[k incl?] bound]
                (if fwd?
                  (row-index rows k (not incl?))
                  (dec (row-index rows k incl?)))))]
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
          snap (lookup-view (:snap st))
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

            ;; No later snapshot key can shadow the remaining delta.
            ;; A forward capped count can finish by walking its leaves.
            (and (nil? se) (:count-tail st)) ((:count-tail st) d)

            (or (nil? dk) (and se (before? (cmp (nth se 0) dk))))
            (when (cond
                    (:locations? st) (f (first se) nil se)
                    (:keys-only? st) (f (first se) nil)
                    :else (f (first se) (row-value snap se)))
              (recur (scur-next snap s fwd?) d))

            :else
            (let [v (tcur-val d)
                  s2 (if (and se (= 0 (cmp (nth se 0) dk))) (scur-next snap s fwd?) s)]
              (if (= v TOMB)
                (recur s2 (tcur-next d fwd?))
                (when (if (:locations? st) (f dk v nil) (f dk v))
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
              in-snap? (some? (snap-row snap (tcur-key c)))]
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

;; Let the native byte concatenation walk header/key/value segments.
;; Bound the number of segment vectors while preserving WAL order.
(defn- pack-row [[k v]]
  (if (not= v TOMB)
    [(ec.data.bytes/pack [:u8 OP-PUT :u32 (ec.data.bytes/size k) :u32 (ec.data.bytes/size v)]) k v]
    [(ec.data.bytes/pack [:u8 OP-DEL :u32 (ec.data.bytes/size k) :u32 0]) k]))

(defn- edit-payload [ops]
  (let [n (count ops) head (ec.data.bytes/pack [:u32 n])]
    (if (<= n 256)
      (cat-bytes [head (mapv pack-row ops)])
      (loop [i 0 chunks [head]]
        (if (= i n) (cat-bytes chunks)
          (let [end (min n (+ i 256))
                rows (mapv pack-row (subvec ops i end))]
            (recur end (conj chunks (cat-bytes rows)))))))))

(def ^:private batch-window 4096)

(defn- apply-ops [tree edits]
  (let [n (count edits)]
    (cond
      (< n 256) (reduce (fn [t [k v]] (tree-put t k v)) tree edits)
      (<= n batch-window) (batch/put-batch tree edits)
      :else
      (loop [t tree i 0]
        (if (= i n) t
          (let [end (min (+ i batch-window) n)]
            (recur (batch/put-batch t (subvec edits i end)) end)))))))

;; Prepend while decoding. Reverse each window exactly once before
;; applying it, so the last write wins within and across windows.
(defn- apply-batch [tree payload]
  (let [len (size payload) n (u32 payload 0)]
    (loop [i 0 p 4 t tree edits '()]
      (if (= i n)
        (if (= p len) (batch/put-batch t (reverse edits)) (corrupt! :batch-trailer))
        (let [ks (+ p 9)
              _ (when (> ks len) (corrupt! :batch-header))
              kind (u8 payload p) kl (u32 payload (+ p 1)) vl (u32 payload (+ p 5))
              end (+ ks kl vl)]
          (when (> end len) (corrupt! :batch-length))
          (let [v (cond (= kind OP-PUT) (part payload (+ ks kl) vl)
                        (and (= kind OP-DEL) (zero? vl)) TOMB
                        :else (corrupt! :batch-op))
                pending (conj edits [(part payload ks kl) v])]
            (if (zero? (mod (inc i) batch-window))
              (recur (inc i) end (batch/put-batch t (reverse pending)) '())
              (recur (inc i) end t pending))))))))

(def ^:private MAX-FRAME 67108864)

;; ECW2 reserves the first page for the published end of the WAL.
;; Keep payload writes off the header page. Frame offsets in stats and
;; budgets remain relative to the first payload byte.
(def ^:private SEAL-PAGE 4096)
(defn- seal-bytes [end]
  (let [body (pack [:bytes "ECW2" :u64 end])]
    (cat-bytes [body (pack [:u32 (ec.data.bytes/crc32 body 0)])])))

(defn- sealed-end [wal len]
  (when (< len SEAL-PAGE) (corrupt! :short-sealed-wal))
  (let [header (checked-read wal 0 16)
        end (u64 header 4)]
    (when-not (and (<= SEAL-PAGE end len) (same? header (seal-bytes end)))
      (corrupt! :invalid-wal-seal))
    end))

(defn- publish-end! [wal end]
  (ec.io.fd/write-at wal 0 (seal-bytes end))
  (ec.io.fd/sync wal))

(defn- sync-log! [st]
  (let [wal (:wal st)]
    (ec.io.fd/sync wal)
    (when (:sealed? st)
      (publish-end! wal (+ SEAL-PAGE (:wal-bytes st))))))

(defn- drain-log! [st]
  ;; Only after the new snapshot and its directory entry are durable.
  ;; Retire the old prefix before shrinking the file it describes.
  (let [wal (:wal st)]
    (when (:sealed? st) (publish-end! wal SEAL-PAGE))
    (ec.io.fd/truncate wal (if (:sealed? st) SEAL-PAGE 0))
    (ec.io.fd/sync wal)))

(defn- replay [wal start len]
  ;; Report the last complete frame. For a sealed WAL the caller requires
  ;; exact coverage of the published prefix, even on a short final record.
  (loop [pos start n 0 t EMPTY-TREE]
      (if (> (+ pos 9) len)
        [t n pos]
        (let [head (checked-read wal pos 9)
              op (u8 head 4) plen (u32 head 5) end (+ pos 13 plen)]
          (when-not (= WAL-MAGIC (ec.data.bytes/to-string (part head 0 4))) (corrupt! :wal-magic))
          (if (> end len)
            [t n pos]
            (let [_ (when (> plen MAX-FRAME) (corrupt! :oversize-frame))
                  payload (checked-read wal (+ pos 9) plen)
                  checksum (u32 (checked-read wal (- end 4) 4) 0)]
              (when-not (= checksum (ec.data.bytes/crc32 payload (ec.data.bytes/crc32 head 0)))
                (corrupt! :wal-crc))
              (recur end (inc n)
                     (cond
                       (= op OP-PUT)
                       (let [kl (u32 payload 0)]
                         (when (> (+ 4 kl) plen) (corrupt! :invalid-put))
                         (tree-put t (part payload 4 kl) (part payload (+ 4 kl) (- plen 4 kl))))
                       (= op OP-DEL) (tree-put t payload TOMB)
                       (= op OP-BATCH) (apply-batch t payload)
                       :else (corrupt! :invalid-operation)))))))))

;; ── handles ─────────────────────────────────────────────────────────────────

(defn- path [dir file] (str dir "/" file))

(defn- legacy-fjall? [dir]
  (and (ec.io.fs/dir? dir)
       (or (ec.io.fs/file? (path dir "version")) (ec.io.fs/dir? (path dir "partitions")))
       (not (ec.io.fs/exists? (path dir "ec.wal")))
       (not (ec.io.fs/exists? (path dir "ec.snap")))))

(defn- live! [h]
  (let [st @(:state h)]
    (when (:failed? st) (corrupt! :reopen-required))
    (when-not (:open? st)
      (throw (ex-info "ec.data.durable: closed store handle" {:reason :closed :dir (:dir h)})))
    st))

(defn- raw-bytes [x] (ec.data.bytes/part x 0 (ec.data.bytes/size x)))

(defn- legacy-checkpoint! [h]
  (let [st (live! h)
        dir (:dir h)
        snap-path (path dir "ec.snap")
        tmp-path (path dir "ec.snap.tmp")
        n (live-count st)
        _ (when (> n 4294967295) (corrupt! :snapshot-count-overflow))
        idx-path (path dir "ec.idx")
        idx (begin-index idx-path)
        fd (ec.io.fd/open tmp-path :replace)
        header (pack [:bytes SNAP-MAGIC :u32 n])
        acc (volatile! {:crc (ec.data.bytes/crc32 header 0) :off 8 :i 0
                        :buf [] :buffered 0})]
    (try
      (ec.io.fd/append fd header)
      (visit-state st nil nil false
                   (fn [k v]
                     (let [a @acc
                           head (pack [:u32 (size k) :u32 (size v)])
                           len (+ 8 (size k) (size v))
                           a2 (assoc a :off (+ (:off a) len) :i (inc (:i a))
                                     :buf (conj (:buf a) head k v)
                                     :buffered (+ (:buffered a) len))]
                       (when (zero? (rem (:i a) BLOCK-STRIDE))
                         (ec.io.fd/append idx (pack [:u64 (:off a)])))
                       (if (or (>= (:buffered a2) FLUSH-BYTES)
                               (zero? (rem (:i a2) BLOCK-STRIDE))
                               (= n (:i a2)))
                         (let [chunk (cat-bytes (:buf a2))]
                           (ec.io.fd/append fd chunk)
                           (vreset! acc (assoc a2 :buf [] :buffered 0
                                               :crc (ec.data.bytes/crc32 chunk (:crc a2)))))
                         (vreset! acc a2))
                       true)))
      (let [a @acc]
        (ec.io.fd/append fd (pack [:u32 (:crc a)]))
        (ec.io.fd/sync-all fd))
      (finally (ec.io.fd/close fd)))
    (let [a @acc
          total (+ (:off a) 4)]
      (when-not (= n (:i a)) (corrupt! :count-mismatch))
      (finish-index! idx-path idx total (:crc a) n)
      (ok! (ec.io.fs/rename tmp-path snap-path) "rename snapshot")
      (let [snap (snap-open snap-path (path dir "ec.idx") false)]
        (sync-dir! dir)
        (try
          (drain-log! st)
          (catch e (swap! (:state h) assoc :failed? true) (throw e)))
        (swap! (:state h) assoc :snap snap :delta EMPTY-TREE :wal-records 0 :wal-bytes 0))
      {:entries (:i a) :bytes total})))

;; Persist evidence of the format before dropping WAL coverage. A pack
;; alone is ambiguous because a first checkpoint may die before publication.
(defn- mark-ranges! [dir]
  (let [marker (path dir "ec.ranges")]
    (when-not (ec.io.fs/file? marker)
      (let [fd (ec.io.fd/open marker :rw)]
        (try (ec.io.fd/sync fd) (finally (ec.io.fd/close fd))))
      (sync-dir! dir))))

(defn- range-layout? [h st]
  (or (contains? #{:ranges :paged-ranges} (:layout h)) (:generation (:snap st))))

(defn- stage-ranges! [h st compact?]
  (let [old (:snap st) dir (:dir h)
        generation (:generation old)
        rebuild? (or compact? (nil? generation))
        locate (fn [snap k] (max 0 (dec (block-count-below snap k true))))
        result (ranges/stage! dir old (:delta st) TOMB locate
                 (fn [emit] (visit-state st nil nil false emit)) rebuild? (= :paged-ranges (:layout h)))]
    (sync-dir! dir)
    result))

;; The maintenance lock excludes other publishers and close. The append
;; lock protects only the cut and publication during explicit maintenance.
(defn- publish-ranges! [h cut result]
  (let [st (live! h) dir (:dir h) root (path dir "ec.snap")
        generation (:generation (:snap cut))
        changed? (not= (:wal-bytes st) (:wal-bytes cut))]
    (when (and changed? (nil? (:staged-tail st))) (corrupt! :missing-staged-tail))
    (try
      ;; A racing append keeps the entire WAL. Reapplying the
      ;; prefix is idempotent (absolute puts and deletes, including CAS).
      ;; Sync it before publishing so a torn prefix cannot mask the tail.
      (when (and (or changed? (:sealed? st)) (not (:wal-synced? st))) (sync-log! st))
      (ok! (ec.io.fs/rename (path dir "ec.snap.tmp") root) "publish range directory")
      (sync-dir! dir)
      (let [snap (ranges/load-root dir root)]
        (mark-ranges! dir)
        (when-not changed?
          (drain-log! st))
        (reset! (:state h)
                (cond-> (assoc (dissoc st :staged-tail) :snap snap :wal-synced? true
                               :delta (if changed? (:staged-tail st) EMPTY-TREE))
                  (not changed?) (assoc :wal-records 0 :wal-bytes 0))))
      (catch e (swap! (:state h) assoc :failed? true) (throw e)))
    (when (and generation (not= generation (:generation result)))
      ;; Open readers retain the old inode.
      (ec.io.fs/rm (path dir (str "ec.pages." generation))))
    result))

(defn- with-maintenance [h f]
  (ec.runtime.process/with-lock (:maintenance h) f))

(defn- maintain! [h compact?]
  (with-maintenance h
    (fn []
      (let [cut (ec.runtime.process/with-lock (:lock h)
                  (fn []
                    (let [st (live! h)]
                      ;; The original delta remains visible until publication.
                      ;; Mirror only subsequent edits for the next snapshot.
                      (when (range-layout? h st)
                        (swap! (:state h) assoc :staged-tail EMPTY-TREE))
                      st)))]
        (cond
          (range-layout? h cut)
          (try
            (let [result (stage-ranges! h cut compact?)]
              (ec.runtime.process/with-lock (:lock h) #(publish-ranges! h cut result)))
            (catch e
              ;; Discard only the mirror. The full delta includes all appends.
              (ec.runtime.process/with-lock (:lock h) #(swap! (:state h) dissoc :staged-tail))
              (throw e)))
          compact? (throw (ex-info "Open with :layout :ranges to convert a legacy snapshot" {}))
          :else (ec.runtime.process/with-lock (:lock h) #(legacy-checkpoint! h)))))))

(defn compact-ranges!
  "Stream a pinned cut into a fresh pack while appends continue within
   the WAL budget. Requires space for both generations."
  [h]
  (maintain! h true))

(defn- raw-get [st k]
  (let [dv (tree-get (:delta st) k)]
    (cond (= dv TOMB) nil (some? dv) dv :else (snap-get (:snap st) k))))

(defn- append-locked! [h op payload sync? apply-fn]
  (let [st (live! h)
        fr (frame op payload)
        ;; Publish this flag only with the completed append below.
        ;; Every unsynced append invalidates the previous receipt.
        next-state (cond-> (-> st (assoc :wal-synced? (boolean sync?))
                                (update :delta apply-fn)
                                (update :wal-records inc)
                                (update :wal-bytes + (size fr)))
                     (:staged-tail st) (update :staged-tail apply-fn))]
    (try
      (ec.io.fd/append (:wal st) fr)
      (when sync? (sync-log! next-state))
      (reset! (:state h) next-state)
      :ok
      (catch e
        ;; A partial append cannot safely be followed by another frame.
        (swap! (:state h) assoc :failed? true)
        (throw e)))))

(defn- guarded-write! [h op payload sync? apply-fn guard]
  (let [attempt
        (fn [exclusive?]
          (let [st (live! h)
                full? (and (pos? (:wal-bytes st))
                           (> (+ (:wal-bytes st) 13 (size payload)) (or (:wal-budget h) MAX-FRAME)))]
            (cond
              (and guard (not (same? (raw-get st (nth guard 0)) (nth guard 1)))) nil
              (> (size payload) MAX-FRAME) (corrupt! :oversize-frame)
              (and full? (not exclusive?)) :retry
              :else
              (do
                (when full?
                  (if (range-layout? h st)
                    (publish-ranges! h st (stage-ranges! h st false))
                    (legacy-checkpoint! h)))
                (append-locked! h op payload sync? apply-fn)))))
        result (ec.runtime.process/with-lock (:lock h) #(attempt false))]
    ;; Never wait for maintenance while holding the append lock. Recheck
    ;; both guard and budget after waiting, before accepting the frame.
    (if (= :retry result)
      (with-maintenance h
        (fn [] (ec.runtime.process/with-lock (:lock h) #(attempt true))))
      result)))

(defn- write! [h op payload sync? apply-fn]
  (guarded-write! h op payload sync? apply-fn nil))

(defn- recover-log! [dir wal range?]
  (let [len (ec.io.fd/size wal)
        marker (path dir "ec.sealed")
        marked? (ec.io.fs/file? marker)
        header? (and (>= len 4) (same? (checked-read wal 0 4) (pack [:bytes "ECW2"])))
        sealed? (or marked? header?)]
    (when (and sealed? (not range?)) (corrupt! :missing-range-root))
    (let [physical len
          start (if sealed? SEAL-PAGE 0)
          end (if sealed? (sealed-end wal physical) physical)
          [tree n valid] (replay wal start end)]
      (when (and sealed? (not= valid end)) (corrupt! :incomplete-sealed-frame))
      (when (and sealed? (not marked?))
        (let [fd (ec.io.fd/open marker :rw)]
          (try (ec.io.fd/sync fd) (finally (ec.io.fd/close fd))))
        (sync-dir! dir))
      ;; Never modify the file until the entire protected prefix passed.
      (when (> physical valid)
        (ec.io.fd/truncate wal valid)
        (when sealed? (ec.io.fd/sync wal)))
      {:delta tree :wal-records n :wal-bytes (- valid start) :sealed? sealed?})))

(defn- activate-seal! [h layout]
  ;; Even older ec.data.store runtimes refuse the range marker. Without
  ;; it they could truncate the unfamiliar header as an incomplete tail.
  (let [st (live! h) wal (:wal st)]
    (when (or (pos? (:wal-bytes st))
              (and (:snap st) (not (:generation (:snap st)))))
      (corrupt! :checkpoint-before-sealing))
    (when-not (:snap st) (maintain! (assoc h :layout layout) false))
    (ec.io.fd/truncate wal SEAL-PAGE)
    (publish-end! wal SEAL-PAGE)
    (let [log (recover-log! (:dir h) wal true)]
      (swap! (:state h) merge log {:wal-synced? false}))))

(defn- open-locked [dir requested-layout]
  (when (legacy-fjall? dir)
    (throw (ex-info (str "refusing to open legacy BEAM fjall store in place at `" dir
                         "` (no ec.wal); migrate a snapshot first")
                    {:reason :legacy-store :dir dir})))
  (ok! (ec.io.fs/mkdir-p dir) "mkdir")
  (sync-dir! (ec.io.path/dirname (ec.io.path/expand dir)))
  (let [wal-path (path dir "ec.wal")
        marked? (ec.io.fs/file? (path dir "ec.ranges"))
        _ (when (and (or marked? (ec.io.fs/file? (path dir "ec.sealed"))) (not (ec.io.fs/file? wal-path))) (corrupt! :missing-wal))
        wal (ec.io.fd/open wal-path :rw)]
    (if-not (ec.io.fd/try-lock wal)
      (do (ec.io.fd/close wal) nil)
      (try
        (let [_ (sync-dir! dir)
              snap-path (path dir "ec.snap")
              snap (when (ec.io.fs/file? snap-path)
                     (let [fd (ec.io.fd/open snap-path :read)
                           magic (try (ec.data.bytes/to-string (pread fd 0 4))
                                      (finally (ec.io.fd/close fd)))]
                       (if (ranges/range-root? magic) (ranges/load-root dir snap-path)
                         (snap-open snap-path (path dir "ec.idx") true))))
              _ (when (and marked? (nil? (:generation snap))) (corrupt! :missing-range-root))
              _ (when (:generation snap) (mark-ranges! dir))
              log (recover-log! dir wal (:generation snap))
              h {:ec.data.durable/dir dir
                 :dir dir
                 :maintenance (ec.runtime.process/lock)
                 :lock (ec.runtime.process/lock)
                 :state (atom (assoc log :open? true :wal wal :snap snap))}]
          (when (and requested-layout (not (:sealed? log)))
            (activate-seal! h requested-layout))
          h)
        (catch e
          (ec.io.fd/close wal)
          (throw e))))))

(defn try-open
  "Return nil on writer contention. All other failures raise."
  [dir] (open-locked dir false))

(defn open
  "Single writer. Checkpoint before the WAL would exceed :wal-budget
   (64 MiB by default). A single atomic frame may exceed that target.
   :wal-mode :sealed requires a fresh store or a drained range WAL. It discards
   unpublished frames on restart, including valid unsynced writes. Sync or
   close before relying on a write. Never downgrade to a legacy reader."
  ([dir] (open dir {}))
  ([dir opts]
   (let [budget (or (:wal-budget opts) MAX-FRAME)]
     (when-not (contains? #{nil :ranges :paged-ranges} (:layout opts)) (corrupt! :invalid-layout))
     (when-not (and (int? budget) (pos? budget)) (corrupt! :invalid-budget))
     (when-not (contains? #{nil :sealed} (:wal-mode opts)) (corrupt! :invalid-wal-mode))
     (if-let [h (open-locked dir (when (= :sealed (:wal-mode opts)) (or (:layout opts) :paged-ranges)))]
       (assoc h :wal-budget budget :layout (:layout opts))
       (throw (ex-info "Store is already open" {:reason :store-already-open :path dir}))))))

(defn alive?
  "Whether `h` is an open store handle."
  [h]
  (boolean (and (map? h) (:state h) (:open? @(:state h)))))

(defn close
  "Sync and close the store, releasing its writer lock. Idempotent."
  [h]
  (when (alive? h)
    (with-maintenance h
      (fn []
        (ec.runtime.process/with-lock (:lock h)
          (fn []
            (let [st @(:state h)]
              (when (:open? st)
                (try
                  (when-not (:failed? st) (sync-log! st))
                  (finally
                    (ec.io.fd/close (:wal st))
                    ;; Readers own snapshot handles until their last reference drops.
                    (swap! (:state h) assoc :open? false :delta EMPTY-TREE :snap nil))))))))))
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

(defn- batch-point [st page k]
  (let [dv (tree-get (:delta st) k) snap (:snap st)]
    (cond
      (= dv TOMB) nil
      (some? dv) dv
      (not (:generation snap)) (snap-get snap k)
      (zero? (:blocks snap)) nil
      :else
      (let [prior @page
            rows (if (and (seq prior) (<= (cmp (ffirst prior) k) 0)
                          (<= (cmp k (first (peek prior))) 0))
                   prior
                   (let [view (lookup-view snap)
                         n (block-count-below view k true)]
                     (when (pos? n)
                       (vreset! page (ranges/rows view (dec n))))))
            i (row-index rows k false)]
        (when (and (< i (count rows)) (zero? (cmp k (first (nth rows i)))))
          (ranges/value (nth rows i)))))))

(defn get-many
  "Read up to 64 keys from one captured state in order. Missing keys
   produce nil slots. Decline the entire batch with nil above 1 MiB
   of value bytes. Only reuse a verified page within this call."
  [h ks]
  (when-not (and (vector? ks) (<= (count ks) 64))
    (throw (ex-info "Expected at most 64 point keys" {:reason :invalid-batch})))
  (let [st (live! h) page (volatile! nil)]
    (loop [i 0 left 1048576 out []]
      (if (= i (count ks)) out
        (let [v (batch-point st page (nth ks i))
              remaining (if (nil? v) left (- left (size v)))]
          (when (<= 0 remaining)
            (recur (inc i) remaining (conj out (when-not (nil? v) (out-bytes v))))))))))

(defn put!
  "Write `v` at `k`; with `sync?`, fsync the WAL before returning."
  ([h k v] (put! h k v false))
  ([h k v sync?]
   (write! h OP-PUT (put-payload k v) sync? (fn [t] (tree-put t (raw-bytes k) (raw-bytes v))))))

(defn delete!
  "Delete key `k`."
  ([h k] (delete! h k false))
  ([h k sync?]
   (write! h OP-DEL k sync? (fn [t] (tree-put t (raw-bytes k) TOMB)))))

(defn cas!
  "Write `new-v` at `k` only when its current value equals `expected` (nil
   meaning absent). Durable before returning. Returns whether it wrote."
  [h k expected new-v]
  (boolean (guarded-write! h OP-PUT (put-payload k new-v) true
                           (fn [t] (tree-put t (raw-bytes k) (raw-bytes new-v))) [k expected])))

(defn- op-form
  "Normalize once for WAL encoding and tree insertion. Values are always
   byte buffers, so the private tombstone cannot collide with a put."
  [op]
  (let [n (count op) tag (when (pos? n) (nth op 0))]
    (cond
      (and (= tag :put) (>= n 3)) [(raw-bytes (nth op 1)) (raw-bytes (nth op 2))]
      (and (contains? #{:del :delete} tag) (>= n 2)) [(raw-bytes (nth op 1)) TOMB]
      :else (corrupt! :invalid-operation))))

(defn commit!
  "Apply `ops` ([:put k v] / [:delete k]) atomically as one WAL record.
   `sync?` defaults to true. With `guard` [k expected], commit only when key
   k holds `expected` (nil meaning absent). Returns the number of operations,
   or nil when the guard refused."
  ([h ops] (commit! h ops true nil))
  ([h ops sync?] (commit! h ops sync? nil))
  ([h ops sync? guard]
   (let [ops (mapv op-form ops)]
     (when (guarded-write! h OP-BATCH (edit-payload ops) sync?
                           (fn [t] (apply-ops t ops)) guard)
       (count ops)))))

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
    (let [st (live! h)]
      (visit-state (assoc st :locations? true) (:lo opts) (:hi opts) (:reverse? opts)
           (fn [k v location]
             (let [a @acc
                   row (+ (size k) (if location (nth location 2) (size v)))]
               (cond
                 (and limit (>= (:n a) limit)) (do (vswap! acc assoc :more? true) false)
                 (and max-bytes
                      (or strict? (pos? (:n a)))
                      (> row (- max-bytes (:bytes a))))
                 (do (vswap! acc assoc :byte-limited? true :more? true) false)
                 :else
                 (let [value (if location (row-value (:snap st) location) v)]
                   (vreset! acc (assoc a :entries (conj! (:entries a) [k value]) :n (inc (:n a))
                                         :bytes (+ (:bytes a) row) :last k))
                   true))))))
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
    (let [n (volatile! 0)
          tail (fn [cursor]
                 (vswap! n + (batch/count-through cursor hi (- limit @n) TOMB)))]
      (visit-state (assoc (live! h) :keys-only? true :count-tail tail)
                   (when (some? lo) [lo true]) (when (some? hi) [hi true]) false
                   (fn [_ _] (vswap! n inc) (< @n limit)))
      {:count @n :capped (>= @n limit)})))

(defn- excl-bound [k] (when (some? k) [k false]))
(defn- incl-bound [k] (when (some? k) [k true]))

(defn count-range
  "Count live keys in [lo, hi) (hi exclusive), at most `limit`."
  ([h lo hi] (count-range h lo hi nil))
  ([h lo hi limit]
   (let [n (volatile! 0)]
     (visit-state (assoc (live! h) :keys-only? true) (incl-bound lo) (excl-bound hi) false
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
    [(incl-bound start)
     (if (and after (or (nil? stop) (<= (cmp after stop) 0))) [after false] (incl-bound stop))]
    [(if (and after (or (nil? start) (>= (cmp after start) 0))) [after false] (incl-bound start))
     (incl-bound stop)]))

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

(defn synced?
  "True only when the currently published state has completed sync.
   Capture a read basis before asking. The next append can invalidate
   this evidence for newer reads. A reopened WAL needs a fresh sync."
  [h]
  (true? (:wal-synced? (live! h))))

(defn sync!
  "Ensure the current WAL prefix is synced. Under the same append lock,
   reuse a completed sync only until the next write. Reopened files always
   start unconfirmed. Close and recover after an IO failure."
  [h]
  (ec.runtime.process/with-lock (:lock h)
    (fn []
      (let [st (live! h)]
        (when-not (:wal-synced? st)
          (try
            (sync-log! st)
            (swap! (:state h) assoc :wal-synced? true)
            (catch e
              (swap! (:state h) assoc :failed? true)
              (throw e)))))))
  :ok)

(defn checkpoint!
  "Publish a snapshot of the captured cut. Range layouts retain the WAL
   if writes overlap staging. A quiet checkpoint drains it."
  [h]
  (maintain! h false))

(defn stats
  "{:keys :wal-records :wal-bytes :dir}"
  [h]
  (let [st (live! h)]
    (cond-> {:keys (live-count st) :wal-records (:wal-records st) :wal-bytes (:wal-bytes st) :dir (:dir h)}
      (:sealed? st) (assoc :wal-mode :sealed)
      (get-in st [:snap :generation])
      (assoc :layout (if (get-in st [:snap :dir-root]) :paged-ranges :ranges) :pages (get-in st [:snap :blocks])
             :reclaimable-bytes (- (get-in st [:snap :pack-end]) (get-in st [:snap :live])
                                   (or (get-in st [:snap :dir-live]) 0))))))

(defn verify-ranges!
  "Verify the current on-disk range snapshot without applying the WAL delta."
  [h]
  (let [snap (:snap (live! h))]
    (when-not (:generation snap) (corrupt! :no-range-snapshot))
    (ranges/verify! snap)))
