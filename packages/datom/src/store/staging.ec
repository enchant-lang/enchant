(ns datom.store.staging
  "Disk-backed staging for >16 MiB atomic Datom imports.

   Avoids buffering multi-megabyte transaction payloads in RAM or hitting single
   WAL frame caps by streaming CRC-32 framed chunks to a private staging
   directory on disk (`stage.bin` + atomic `manifest.ec`), verifying every chunk
   CRC-32 and SHA-256 digest before publication, writing chunk index entries
   under a reserved uncommitted transaction ID (`tx = prior + 1`, invisible to
   all readers at `basis-t <= prior`), and finally advancing `TX-COUNTER-KEY`
   and `@(:basis conn)` in ONE atomic synced commit.

   Crash safety:
   - Before writing any chunk into the store, a durable `staging/pending` record
     is synced and each chunk's realized datoms are recorded to `undo.bin`.
   - A crash before the final counter commit leaves zero facts visible to any
     reader (even after reopen).
   - `recover!` deletes every orphan index entry of an interrupted staged import
     and clears `staging/pending` so subsequent writes proceed cleanly.
   - Integrates with `datom.lease` so imports can be fenced by a monotonic lease."
  (:require [datom :as d]
            [datom.conn :as conn]
            [datom.db :as db]
            [datom.index :as idx]
            [datom.lease :as lease]
            [datom.schema.basis :as attr-basis]
            [datom.store :as store]
            [datom.tx :as tx]))

(def ^:private FILE-MAGIC "ECST")
(def ^:private CHUNK-MAGIC "CHUK")
(def ^:private HEADER-SIZE 16)
(def ^:private CHUNK-HEADER-SIZE 12)
(def ^:private DEFAULT-MAX-CHUNK-BYTES 4194304) ; 4 MiB per on-disk chunk frame
(def ^:private MAX-CHUNK-BYTES 16777216)        ; 16 MiB hard ceiling per single chunk

(def ^:private PENDING-KEY
  (ec.data.bytes/from-iolist [0 "staging/pending"]))

(defn- done-key [stage-id]
  (ec.data.bytes/from-iolist [0 "staging/done/" stage-id]))

(defn- refuse! [kind msg data]
  (throw (ex-info msg (assoc data :kind kind))))

(defn- sha256-hex [bytes]
  (ec.io.crypto/hex-encode (ec.io.crypto/sha256 bytes) :lower))

(defn- write-manifest! [dir manifest]
  (let [path (str dir "/manifest.ec")
        tmp (str dir "/manifest.ec.tmp")
        bytes (ec.data.bytes/term-encode manifest)
        crc (ec.data.bytes/crc32 bytes 0)
        framed (ec.data.bytes/concat
                 [(ec.data.bytes/pack [:bytes "ECSM" :u32 (ec.data.bytes/size bytes)])
                  bytes
                  (ec.data.bytes/pack [:u32 crc])])
        fd (ec.io.fd/open tmp :replace)]
    (try
      (ec.io.fd/append fd framed)
      (ec.io.fd/sync-all fd)
      (finally (ec.io.fd/close fd)))
    (ec.io.files/rename tmp path)
    (let [dfd (ec.io.fd/open dir :read)]
      (try (ec.io.fd/sync-all dfd) (finally (ec.io.fd/close dfd))))
    manifest))

(defn read-manifest
  "Read and CRC-verify `manifest.ec` in staging directory `dir`."
  [dir]
  (let [path (str dir "/manifest.ec")]
    (when-not (ec.io.files/file? path)
      (refuse! :missing-manifest "Staging manifest not found" {:dir dir}))
    (let [fd (ec.io.fd/open path :read)]
      (try
        (let [len (ec.io.fd/size fd)]
          (when (< len 12)
            (refuse! :corrupt-manifest "Truncated staging manifest" {:dir dir :len len}))
          (let [head (ec.io.fd/pread fd 0 8)
                magic (ec.data.bytes/to-string (ec.data.bytes/part head 0 4))
                plen (ec.data.bytes/u32 head 4)]
            (when (or (not= magic "ECSM") (not= (+ 12 plen) len))
              (refuse! :corrupt-manifest "Invalid staging manifest framing" {:dir dir :magic magic}))
            (let [body (ec.io.fd/pread fd 8 plen)
                  crc (ec.data.bytes/u32 (ec.io.fd/pread fd (+ 8 plen) 4) 0)]
              (when-not (= crc (ec.data.bytes/crc32 body 0))
                (refuse! :corrupt-manifest "Staging manifest CRC mismatch" {:dir dir}))
              (ec.data.bytes/term-decode body))))
        (finally (ec.io.fd/close fd))))))

(defn- append-frame! [fd seq-no payload]
  (let [plen (ec.data.bytes/size payload)
        head (ec.data.bytes/pack [:bytes CHUNK-MAGIC :u32 seq-no :u32 plen])
        crc (ec.data.bytes/crc32 payload (ec.data.bytes/crc32 head 0))
        frame (ec.data.bytes/concat [head payload (ec.data.bytes/pack [:u32 crc])])]
    (ec.io.fd/append fd frame)
    (ec.data.bytes/size frame)))

(defn- read-payload [fd off plen]
  (let [b (ec.io.fd/pread fd off plen)]
    (when-not (= plen (ec.data.bytes/size b))
      (refuse! :corrupt-stage "Short chunk payload read" {:off off :plen plen}))
    b))

(defn- stream-chunks!
  "Stream verified CRC-32 chunks from `file-path`, invoking `(f seq-no payload-bytes)`."
  [file-path f]
  (let [fd (ec.io.fd/open file-path :read)]
    (try
      (let [len (ec.io.fd/size fd)]
        (when (< len HEADER-SIZE)
          (refuse! :corrupt-stage "Truncated staging file header" {:path file-path :len len}))
        (let [hdr (ec.io.fd/pread fd 0 HEADER-SIZE)
              magic (ec.data.bytes/to-string (ec.data.bytes/part hdr 0 4))
              ver (ec.data.bytes/u32 hdr 4)]
          (when (or (not= magic FILE-MAGIC) (not= ver 1))
            (refuse! :corrupt-stage "Invalid staging file header" {:path file-path :magic magic :version ver}))
          (loop [pos HEADER-SIZE expected-seq 0]
            (if (= pos len)
              expected-seq
              (do
                (when (> (+ pos CHUNK-HEADER-SIZE 4) len)
                  (refuse! :corrupt-stage "Truncated chunk frame header" {:path file-path :pos pos}))
                (let [chead (ec.io.fd/pread fd pos CHUNK-HEADER-SIZE)
                      cmagic (ec.data.bytes/to-string (ec.data.bytes/part chead 0 4))
                      seq-no (ec.data.bytes/u32 chead 4)
                      plen (ec.data.bytes/u32 chead 8)
                      end (+ pos CHUNK-HEADER-SIZE plen 4)]
                  (when (or (not= cmagic CHUNK-MAGIC) (not= seq-no expected-seq)
                            (> plen MAX-CHUNK-BYTES) (> end len))
                    (refuse! :corrupt-stage "Corrupt chunk frame"
                             {:path file-path :seq seq-no :expected expected-seq :plen plen}))
                  (let [payload (read-payload fd (+ pos CHUNK-HEADER-SIZE) plen)
                        crc (ec.data.bytes/u32 (ec.io.fd/pread fd (+ pos CHUNK-HEADER-SIZE plen) 4) 0)
                        calc (ec.data.bytes/crc32 payload (ec.data.bytes/crc32 chead 0))]
                    (when-not (= crc calc)
                      (refuse! :corrupt-stage "Chunk CRC mismatch" {:path file-path :seq seq-no}))
                    (f seq-no payload)
                    (recur end (inc expected-seq)))))))))
      (finally (ec.io.fd/close fd)))))

(defn- init-framed-file! [file-path]
  (let [fd (ec.io.fd/open file-path :replace)]
    (ec.io.fd/append fd (ec.data.bytes/pack [:bytes FILE-MAGIC :u32 1 :u64 0]))
    (ec.io.fd/sync-all fd)
    fd))

;; ── Public disk-staging lifecycle ───────────────────────────────────────────

(defn open-stage
  "Create a new disk-backed staging directory at `dir` (or a fresh sibling dir
   when `dir` is nil). Returns a stage handle whose chunks stream directly to
   `stage.bin` on disk with bounded RAM.

   Opts:
     :stage-id        custom unique stage identifier string
     :max-chunk-bytes max encoded bytes per chunk frame (default 4 MiB, max 16 MiB)"
  ([dir] (open-stage dir {}))
  ([dir opts]
   (let [stage-id (or (:stage-id opts)
                      (str "stage-" (ec.io.crypto/hex-encode (ec.io.crypto/rand-bytes 12) :lower)))
         root (or dir (str (ec.sys/tmp-dir) "/datom-staging-" stage-id))
         max-chunk (or (:max-chunk-bytes opts) DEFAULT-MAX-CHUNK-BYTES)]
     (when-not (and (int? max-chunk) (<= 1024 max-chunk MAX-CHUNK-BYTES))
       (refuse! :invalid-stage-opts "max-chunk-bytes must be between 1 KiB and 16 MiB"
                {:max-chunk-bytes max-chunk}))
     (ec.io.files/mkdir-p root)
     (let [bin-path (str root "/stage.bin")
           fd (init-framed-file! bin-path)
           manifest {:version 1
                     :stage-id stage-id
                     :state :open
                     :chunks 0
                     :total-bytes 0
                     :total-forms 0
                     :chunk-digests []
                     :digest nil}]
       (write-manifest! root manifest)
       {:stage-id stage-id
        :dir root
        :bin-path bin-path
        :max-chunk-bytes max-chunk
        :fd fd
        :state (atom manifest)}))))

(defn stage-batch!
  "Stream one batch of Datom transaction forms (`tx-data`, a vector of maps or
   `[:db/add ...]` / `[:db/retract ...]` ops) directly to disk as a CRC-32
   framed chunk. Automatically splits oversized batches if they exceed
   `:max-chunk-bytes`. Never retains payload bytes in RAM."
  [stage tx-data]
  (when-not (vector? tx-data)
    (refuse! :invalid-batch "stage-batch! expects a vector of transaction forms" {}))
  (let [st @(:state stage)]
    (when-not (= :open (:state st))
      (refuse! :stage-closed "Cannot append to a sealed or closed stage"
               {:stage-id (:stage-id stage) :state (:state st)}))
    (when (seq tx-data)
      (let [encoded (ec.data.bytes/term-encode tx-data)
            bsize (ec.data.bytes/size encoded)
            cap (:max-chunk-bytes stage)]
        (if (and (> bsize cap) (> (count tx-data) 1))
          (let [mid (quot (count tx-data) 2)]
            (stage-batch! stage (subvec tx-data 0 mid))
            (stage-batch! stage (subvec tx-data mid)))
          (do
            (when (> bsize MAX-CHUNK-BYTES)
              (refuse! :oversize-form "Single transaction form exceeds 16 MiB chunk cap"
                       {:bytes bsize :limit MAX-CHUNK-BYTES}))
            (let [seq-no (:chunks st)
                  _ (append-frame! (:fd stage) seq-no encoded)
                  dig (sha256-hex encoded)]
              (swap! (:state stage)
                     (fn [m]
                       (-> m
                           (update :chunks inc)
                           (update :total-bytes + bsize)
                           (update :total-forms + (count tx-data))
                           (update :chunk-digests conj dig)))))))))
    (select-keys @(:state stage) [:stage-id :chunks :total-bytes :total-forms])))

(defn seal!
  "Fsync `stage.bin`, compute the overall SHA-256 stage digest, atomically
   publish sealed `manifest.ec`, and close the staging write descriptor.
   Returns the sealed stage descriptor map."
  [stage]
  (let [st @(:state stage)]
    (when-not (= :open (:state st))
      (refuse! :stage-closed "Stage is not open" {:stage-id (:stage-id stage) :state (:state st)}))
    (try
      (ec.io.fd/sync-all (:fd stage))
      (finally
        (ec.io.fd/close (:fd stage))))
    (let [overall (sha256-hex (ec.data.bytes/term-encode (:chunk-digests st)))
          sealed (assoc st :state :sealed :digest overall)]
      (write-manifest! (:dir stage) sealed)
      (reset! (:state stage) sealed)
      {:stage-id (:stage-id sealed)
       :dir (:dir stage)
       :chunks (:chunks sealed)
       :total-bytes (:total-bytes sealed)
       :total-forms (:total-forms sealed)
       :digest overall})))

(defn abort-stage!
  "Close and discard an unsealed or sealed staging directory on disk."
  [stage-or-dir]
  (let [dir (if (map? stage-or-dir) (:dir stage-or-dir) stage-or-dir)]
    (when (and (map? stage-or-dir) (:fd stage-or-dir))
      (try (ec.io.fd/close (:fd stage-or-dir)) (catch _ nil)))
    (when (and (string? dir) (ec.io.files/exists? dir))
      (ec.io.files/rm-rf dir))
    :aborted))

(defn verify-stage!
  "Verify a sealed staging directory chunk-by-chunk on disk in bounded RAM:
   checks manifest CRC, chunk count, per-chunk CRC-32, per-chunk SHA-256,
   total encoded bytes, and overall SHA-256 digest. Returns verified manifest."
  [stage-or-dir]
  (let [dir (if (map? stage-or-dir) (:dir stage-or-dir) stage-or-dir)
        manifest (read-manifest dir)
        bin-path (str dir "/stage.bin")]
    (when-not (contains? #{:sealed :committing :committed} (:state manifest))
      (refuse! :stage-not-sealed "Staging directory must be sealed before verification"
               {:dir dir :state (:state manifest)}))
    (let [digests (volatile! [])
          bytes-seen (volatile! 0)
          n (stream-chunks! bin-path
              (fn [_seq payload]
                (vswap! bytes-seen + (ec.data.bytes/size payload))
                (vswap! digests conj (sha256-hex payload))))]
      (when-not (= n (:chunks manifest))
        (refuse! :corrupt-stage "Chunk count disagrees with manifest"
                 {:expected (:chunks manifest) :actual n}))
      (when-not (= @bytes-seen (:total-bytes manifest))
        (refuse! :corrupt-stage "Total byte size disagrees with manifest"
                 {:expected (:total-bytes manifest) :actual @bytes-seen}))
      (when-not (= @digests (:chunk-digests manifest))
        (refuse! :corrupt-stage "Chunk digests disagree with manifest" {:dir dir}))
      (let [overall (sha256-hex (ec.data.bytes/term-encode @digests))]
        (when-not (= overall (:digest manifest))
          (refuse! :corrupt-stage "Stage overall digest mismatch" {:dir dir})))
      manifest)))

;; ── Crash recovery (rollback of interrupted multi-chunk staging) ────────────

(defn- delete-datom-batch! [store schema datoms]
  (when (seq datoms)
    (let [ops (vec (mapcat (fn [d] (idx/delete-ops schema d)) datoms))]
      (when (seq ops)
        (store/-commit store ops)))))

(defn- rollback-tx-via-undo! [store schema undo-path target-tx]
  (let [removed (volatile! 0)]
    (stream-chunks! undo-path
      (fn [_seq payload]
        (let [datoms (ec.data.bytes/term-decode payload)
              mine (filterv (fn [d] (= target-tx (idx/-tx d))) datoms)]
          (delete-datom-batch! store schema mine)
          (vswap! removed + (count mine)))))
    @removed))

(defn- rollback-tx-via-scan! [store schema target-tx]
  (let [lo (ec.data.bytes/from-iolist [idx/IDX-EAVT])
        hi (idx/prefix-end lo)
        removed (volatile! 0)]
    (if (store/ordered-page-capable? store)
      (loop [after nil]
        (let [page (store/ordered-page store lo after hi 512 :asc 262144)
              ds (:datoms page)
              mine (filterv (fn [d] (= target-tx (idx/-tx d))) ds)]
          (delete-datom-batch! store schema mine)
          (vswap! removed + (count mine))
          (when-not (:end? page)
            (recur (:last page)))))
      (let [all (idx/scan store :eavt)
            mine (filterv (fn [d] (= target-tx (idx/-tx d))) all)]
        (delete-datom-batch! store schema mine)
        (vswap! removed + (count mine))))
    @removed))

(defn pending-import
  "Return the pending interrupted staged import metadata on `conn`, or nil."
  [c]
  (store/-get (:store c) PENDING-KEY))

(defn recover!
  "Roll back any interrupted staged import left by a crash before atomic
   publication. Removes every orphan datom written under the uncommitted
   import transaction ID and clears the `staging/pending` marker.
   Idempotent and safe when no staged import is pending."
  [c]
  (conn/serialized! c
    (fn []
      (let [s (:store c)
            pending (store/-get s PENDING-KEY)]
        (if (nil? pending)
          {:status :clean :removed-datoms 0}
          (let [sch (d/schema c)
                target-tx (:tx pending)
                undo-path (when (:dir pending) (str (:dir pending) "/undo.bin"))
                removed (if (and undo-path (ec.io.files/file? undo-path))
                          (try (rollback-tx-via-undo! s sch undo-path target-tx)
                               (catch _ (rollback-tx-via-scan! s sch target-tx)))
                          (rollback-tx-via-scan! s sch target-tx))]
            (store/-commit s [[:delete PENDING-KEY]])
            (when (store/durable? s)
              (store/sync! s))
            {:status :rolled-back
             :stage-id (:stage-id pending)
             :tx target-tx
             :removed-datoms removed}))))))

;; ── Atomic multi-chunk commit ───────────────────────────────────────────────

(defn- check-lease-if-given! [c opts]
  (when-let [token (:lease opts)]
    (let [now (if (fn? (:now opts)) ((:now opts))
                  (or (:now opts) (ec.core.time/system-time :millisecond)))]
      (when-not (lease/active? (d/db c) token now)
        (refuse! :lease-fenced "Staged import refused: lease is not active or expired"
                 {:resource (:resource token) :owner (:owner token) :epoch (:epoch token)})))))

(defn- realize-chunk [c store schema import-tx tx-data tempid-cache]
  (let [ops (tx/expand schema tx-data)
        ;; Re-use cross-chunk tempid mappings if provided
        ops-mapped (if (seq @tempid-cache)
                     (mapv (fn [op]
                             (let [e (get op 1)
                                   a (get op 2)
                                   e2 (if (and (tx/tempid? e) (contains? @tempid-cache e))
                                        (get @tempid-cache e) e)
                                   v2 (if (and (>= (count op) 4)
                                               (datom.schema/ref? schema a)
                                               (tx/tempid? (get op 3))
                                               (contains? @tempid-cache (get op 3)))
                                        (get @tempid-cache (get op 3))
                                        (when (>= (count op) 4) (get op 3)))]
                               (if (>= (count op) 4)
                                 (assoc op 1 e2 3 v2)
                                 (assoc op 1 e2))))
                           ops)
                     ops)
        resolved (tx/resolve-tempids-batched store schema ops-mapped
                   (fn [n] (conn/allocate-entity-ids! c n)))
        resolved-ops (get resolved 0)
        new-tempids (get resolved 1)
        _ (when (seq new-tempids) (swap! tempid-cache merge new-tempids))
        expanded0 (tx/expand-store-ops store schema resolved-ops)
        tuple-ops (tx/derive-tuple-ops store schema expanded0)
        expanded (into expanded0 tuple-ops)
        problems (tx/validate store schema expanded)]
    (when (seq problems)
      (refuse! :invalid-staged-data "Staged chunk rejected by schema" {:problems problems}))
    (let [with-self (mapv (fn [op] (if (= (get op 1) tx/TX-SELF) (assoc op 1 import-tx) op)) expanded)
          before (datom.change.current/transaction-reader store with-self)
          datoms (tx/realize-with-reader before schema import-tx with-self)]
      (tx/check-identity-owners! store schema datoms)
      datoms)))

(defn commit-stage!
  "Atomically import a sealed disk-backed stage (`stage` handle or directory path)
   into Datom connection `c` under ONE transaction ID, supporting >16 MiB (and
   >64 MiB) payloads in bounded RAM with crash rollback safety.

   Opts:
     :lease              optional `datom.lease` token fencing this import
     :now                clock override (int or fn) for lease validation
     :shared-tempids?    preserve negative tempid identity across chunks (default false)
     :cleanup?           remove staging directory after successful commit (default false)
     :fail-after-chunk   test-only fault injection: abort after writing chunk N
                         (BEFORE atomic publication) to exercise crash recovery."
  ([c stage-or-dir] (commit-stage! c stage-or-dir {}))
  ([c stage-or-dir opts]
   (let [dir (if (map? stage-or-dir) (:dir stage-or-dir) stage-or-dir)
         manifest (verify-stage! dir)
         stage-id (:stage-id manifest)
         bin-path (str dir "/stage.bin")
         undo-path (str dir "/undo.bin")
         fail-after (:fail-after-chunk opts)]
     (conn/serialized! c
       (fn []
         (let [s (:store c)
               sch (d/schema c)
               db-before (d/db c)]
           ;; Refuse if a previous interrupted import has not been recovered
           (when (some? (store/-get s PENDING-KEY))
             (refuse! :pending-import-exists
                      "An interrupted staged import exists; call datom.store.staging/recover! first"
                      {:pending (store/-get s PENDING-KEY)}))
           ;; Idempotent replay check: already committed stage-id returns its receipt
           (if-let [already (store/-get s (done-key stage-id))]
             (assoc already :idempotent? true)
             (do
               (check-lease-if-given! c opts)
               (let [prior-raw (store/-get s conn/TX-COUNTER-KEY)
                     basis (db/basis-t db-before)
                     import-tx (if (nil? prior-raw) conn/FIRST-TX (inc prior-raw))
                     touched-attrs (volatile! #{})
                     retracted-attrs (volatile! #{})
                     datom-count (volatile! 0)
                     tempid-cache (atom {})
                     undo-fd (init-framed-file! undo-path)]
                 ;; Record durable pending marker BEFORE mutating any index
                 (store/-commit s [[:put PENDING-KEY {:stage-id stage-id
                                                      :tx import-tx
                                                      :dir dir
                                                      :chunks (:chunks manifest)
                                                      :bytes (:total-bytes manifest)
                                                      :prior-tx prior-raw}]])
                 (when (store/durable? s) (store/sync! s))
                 (try
                   ;; Stream chunk-by-chunk in bounded RAM under uncommitted import-tx
                   (stream-chunks! bin-path
                     (fn [seq-no payload]
                       (when-not (:shared-tempids? opts) (reset! tempid-cache {}))
                       (let [tx-data (ec.data.bytes/term-decode payload)
                             datoms (realize-chunk c s sch import-tx tx-data tempid-cache)]
                         (when (seq datoms)
                           ;; Record undo chunk on disk BEFORE writing to store
                           (append-frame! undo-fd seq-no (ec.data.bytes/term-encode datoms))
                           (ec.io.fd/sync undo-fd)
                           ;; Write covering index entries at uncommitted import-tx
                           (idx/write-datoms s sch datoms [] nil)
                           (vswap! datom-count + (count datoms))
                           (doseq [dt datoms]
                             (let [a (idx/-a dt)]
                               (vswap! touched-attrs conj a)
                               (when (idx/retraction? dt)
                                 (vswap! retracted-attrs conj a)))))
                         (when (and (int? fail-after) (= seq-no fail-after))
                           (refuse! :injected-crash "Simulated crash before atomic publication"
                                    {:stage-id stage-id :chunk seq-no :tx import-tx})))))
                   ;; Re-verify lease right before final atomic publication!
                   (check-lease-if-given! c opts)
                   (let [now (ec.core.time/system-time :millisecond)
                         tx-meta-datoms
                         (cond-> [[import-tx :db/txInstant now import-tx true]]
                           (and (:lease opts) (datom.schema/known? sch :lease/fenced-by))
                           (conj [import-tx :lease/fenced-by (:resource (:lease opts)) import-tx true])
                           (and (:lease opts) (datom.schema/known? sch :lease/fenced-epoch))
                           (conj [import-tx :lease/fenced-epoch (:epoch (:lease opts)) import-tx true]))
                         changed (disj @touched-attrs :db/txInstant)
                         receipt {:stage-id stage-id
                                  :tx import-tx
                                  :chunks (:chunks manifest)
                                  :total-bytes (:total-bytes manifest)
                                  :total-forms (:total-forms manifest)
                                  :datoms (+ @datom-count (count tx-meta-datoms))
                                  :digest (:digest manifest)}
                         extra-ops [[:delete PENDING-KEY]
                                    [:put (done-key stage-id) receipt]]
                         commit-final
                         (fn [marks]
                           (let [all-extra (into marks extra-ops)]
                             (if (store/counter-batch? s)
                               (idx/write-datoms s sch tx-meta-datoms all-extra
                                                 [conn/TX-COUNTER-KEY prior-raw import-tx])
                               (do
                                 (idx/write-datoms s sch tx-meta-datoms all-extra nil)
                                 (store/-put s conn/TX-COUNTER-KEY import-tx)))))]
                     ;; Atomic publication: attr-basis marks + txInstant + clear pending + advance TX-COUNTER-KEY!
                     (if (store/counter-batch? s)
                       (attr-basis/record-ops s changed import-tx @retracted-attrs commit-final)
                       (commit-final (attr-basis/record-ops s changed import-tx @retracted-attrs)))
                     (when (store/durable? s) (store/sync! s))
                     (conn/publish-staged-basis! c import-tx db-before tx-meta-datoms)
                     (write-manifest! dir (assoc manifest :state :committed :tx import-tx))
                     (when (:cleanup? opts)
                       (ec.io.files/rm-rf dir))
                     receipt)
                   (finally
                     (try (ec.io.fd/close undo-fd) (catch _ nil)))))))))))))

(defn import-stream!
  "Convenience wrapper: open a disk stage, invoke `(produce! stage-batch-fn)`
   to stream arbitrarily large (>16 MiB) batches to disk, seal, verify, and
   atomically commit to `c`."
  ([c produce!] (import-stream! c produce! {}))
  ([c produce! opts]
   (let [stage (open-stage (:staging-dir opts) opts)]
     (try
       (produce! (fn [batch] (stage-batch! stage batch)))
       (seal! stage)
       (commit-stage! c stage (assoc opts :cleanup? (get opts :cleanup? true)))
       (catch e
         (when-not (:keep-on-error? opts)
           (try (ec.io.fd/close (:fd stage)) (catch _ nil)))
         (throw e))))))
