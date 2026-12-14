; datom/blob-fs.bl — the bytes port, on a filesystem.
;
; The default tier for a durable (fjall) database: a sibling directory
; `<db-path>.blobs`, so the database and its bytes move together. Also the
; `:tmp` opt-in for an in-memory database whose files are too large to keep
; on the heap.
;
; ── Layout ────────────────────────────────────────────────────────────
;
;   <dir>/ab/cd/abcd…<64 hex>     two levels of 256-way sharding, so a
;                                 million blobs never sit in one directory
;   <dir>/.tmp/…                  in-flight writes
;
; A write lands in `.tmp` and is `rename`d into place: rename is atomic on a
; POSIX filesystem, so a torn write is never visible under its final name —
; `-blob-has?` is `File.exists?`, and a half-written file does not exist.

(ns datom.blob.fs
  (:require [datom.blob] [datom.blob.retention :as retention] [datom.store.file] [datom.store]))

; `ephemeral?` — whether close! may delete the directory. True only for the
; `:tmp` opt-in, whose directory nobody else knows the name of. A directory
; the caller named (or the fjall sibling `<path>.blobs`) is durable data and
; is never removed by a close.
(defrecord BlobFs [dir ephemeral?])

(defn- unique-suffix
  "Unique across VMs and within one run (see datom.store/fresh-path for why
   all three components are needed)."
  []
  (str (ec.data.bytes/from-iolist (os/getpid))
       "_" (ec.core.time/monotonic-time :nanosecond)
       "_" (ec.system/unique-id (to-list [:positive]))))

(defn- native! [result]
 (when (and (ec.core.types/tuple? result) (= 2 (ec.core.collections.tuple/size result)) (= :error (elem result 0)))
  (throw (ex-info "Blob access requires generation custody" {:kind :generation-blob-ownership-required})))
 result)
(defn- native-ready! []
 (when-not (ec.core.functions/exported? :Elixir.BeamLisp.Native.Datom.StoreFjall :fjall_generation_blob_open 1)
  (BeamLisp.Loader/ensure_loaded "datom.store.fjall")))
(defn- writable-path! [dir]
 ;; Resolve the physical path at the native boundary, including aliases and
 ;; absent descendants. Lazy loading avoids a declaration cycle: store-fjall
 ;; requires this namespace, but no blob operation runs during its declaration.
 (native-ready!)
 (native! (BeamLisp.Native.Datom.StoreFjall/fjall_generation_blob_guard dir)))
(defn- writable! [bs]
 (if (:generation bs)
  (when-not (native! (BeamLisp.Native.Datom.StoreFjall/fjall_generation_blob_writable (:generation bs)))
   (throw (ex-info "Generation has no durable write admission" {:kind :generation-write-admission-required})))
  (writable-path! (:dir bs))))
(defn- owned-write! [result]
 (when (and (ec.core.types/tuple? result) (= 2 (ec.core.collections.tuple/size result)) (= :error (elem result 0)))
  (throw (ex-info "Owned blob write refused" {:kind :generation-blob-write-refused})))
 result)

(defn open
  "Open a filesystem blob store. Ordinary tiers are created at setup; declared
   generation tiers borrow their owner and stay absent until write admission.
   `:tmp` picks a fresh directory under the system temp dir."
  [dir]
  (let [ephemeral? (= dir :tmp)
        d (if ephemeral?
            (str (System/tmp_dir!) "/beam_lisp_blobs_" (unique-suffix))
            dir)]
    (native-ready!)
    (let [owned (native! (BeamLisp.Native.Datom.StoreFjall/fjall_generation_blob_open d))]
     (if owned
      (assoc (->BlobFs (elem owned 1) false) :generation (elem owned 0))
      (do (writable-path! d)
          (File/mkdir_p! d)
          (File/mkdir_p! (str d "/.tmp"))
          (->BlobFs d ephemeral?))))))

(defn- retention-identity [bs]
 ;; Filesystem identity also joins differently spelled aliases of one tier.
 (if (:generation bs)
  [:blob-generation (native! (BeamLisp.Native.Datom.StoreFjall/fjall_generation_blob_identity (:generation bs)))]
  (let [st (File/stat! (:dir bs))]
   [:blob-fs (:major_device st) (:minor_device st) (:inode st)])))

(defn- owned-reader [bs sha]
 (native! (BeamLisp.Native.Datom.StoreFjall/fjall_generation_blob_reader (:generation bs) (datom.store.file/sha-hex sha))))
(defn- owned-chunk [reader]
 (native! (BeamLisp.Native.Datom.StoreFjall/fjall_generation_blob_chunk reader 65536)))
(defn- owned-get [bs sha]
 (when-let [reader (owned-reader bs sha)]
  (try
   (loop [parts []]
    (let [chunk (owned-chunk reader) parts (conj parts (elem chunk 0))]
     (if (elem chunk 1) (ec.data.bytes/from-iolist (to-list parts)) (recur parts))))
   (finally (native! (BeamLisp.Native.Datom.StoreFjall/fjall_generation_blob_reader_close reader))))))
(defn- owned-shas [bs]
 (let [scan (native! (BeamLisp.Native.Datom.StoreFjall/fjall_generation_blob_scan (:generation bs)))]
  (try
   (loop [result []]
    (let [page (native! (BeamLisp.Native.Datom.StoreFjall/fjall_generation_blob_page scan 512))
          result (into result (map #(binary/decode_hex %) (elem page 0)))]
     (if (elem page 1) result (recur result))))
   (finally (native! (BeamLisp.Native.Datom.StoreFjall/fjall_generation_blob_scan_close scan))))))

(defn- shard-dir [bs hex]
  (str (:dir bs) "/" (ec.str/binary-part hex 0 2) "/" (ec.str/binary-part hex 2 2)))

(defn- path-for [bs sha]
  (let [hex (datom.store.file/sha-hex sha)]
    (str (shard-dir bs hex) "/" hex)))

(defn- ls
  "Directory entries as a vector of names, [] when absent."
  [p]
  (if (= true (File/dir? p)) (into [] (to-list (File/ls! p))) []))

(extend-type BlobFs
  datom.blob/BlobStore

  (-blob-put [bs sha bytes]
    (writable! bs)
    (if (:generation bs)
     (do (owned-write! (BeamLisp.Native.Datom.StoreFjall/fjall_generation_blob_put (:generation bs) (datom.store.file/sha-hex sha) bytes)) bs)
     (let [final (path-for bs sha)]
      (if (= true (File/exists? final))
        bs                                   ; idempotent: content-addressed
        (let [tmp (str (:dir bs) "/.tmp/" (datom.store.file/sha-hex sha) "_" (unique-suffix))]
          (File/mkdir_p! (shard-dir bs (datom.store.file/sha-hex sha)))
          (File/write! tmp bytes)
          (File/rename! tmp final)
          bs)))))

  (-blob-get [bs sha]
    (if (:generation bs) (owned-get bs sha)
     (let [p (path-for bs sha)]
      (if (= true (File/exists? p)) (File/read! p) nil))))

  (-blob-has? [bs sha]
    (if (:generation bs)
     (native! (BeamLisp.Native.Datom.StoreFjall/fjall_generation_blob_has (:generation bs) (datom.store.file/sha-hex sha)))
     (= true (File/exists? (path-for bs sha)))))

  (-blob-delete [bs sha]
    (writable! bs)
    (retention/with-delete! (retention-identity bs)
     (fn []
      (if (:generation bs)
       (owned-write! (BeamLisp.Native.Datom.StoreFjall/fjall_generation_blob_delete (:generation bs) (datom.store.file/sha-hex sha)))
       (let [p (path-for bs sha)] (when (File/exists? p) (File/rm! p)))) bs)))

  (-blob-shas [bs]
    (if (:generation bs) (owned-shas bs)
     (into []
          (mapcat (fn [l1]
                    (mapcat (fn [l2]
                              (mapv (fn [nm] (binary/decode_hex nm))
                                    (ls (str (:dir bs) "/" l1 "/" l2))))
                            (ls (str (:dir bs) "/" l1))))
                  (filterv (fn [nm] (not (= nm ".tmp"))) (ls (:dir bs))))))))

;; Extending from the protocol side, as store-fjall does for FileBacked: two
;; `extend-type BlobFs` blocks would collide under AOT.
(extend-protocol datom.blob/BlobUrl
  BlobFs
  (-blob-url [bs sha opts]
   (let [bs (if (:generation bs)
              (assoc bs :dir (native! (BeamLisp.Native.Datom.StoreFjall/fjall_generation_blob_identity (:generation bs))))
              bs)]
    (str "file://" (path-for bs sha)))))

(def ^:private CHUNK-BYTES 65536)

;; Owned streams pin their reader and generation until EOF or resource drop,
;; independently of the blob handle. Legacy streams use positional reads and
;; hold no descriptor between chunks. Both can be consumed by another process.
(extend-protocol datom.blob/BlobStream
  BlobFs
  (-blob-stream [bs sha]
   (if (:generation bs)
    (when-let [reader (owned-reader bs sha)]
     ((fn next-chunk []
       (lazy-seq
        (let [chunk (owned-chunk reader) bytes (elem chunk 0)]
         (when (pos? (ec.str/byte-size bytes))
          (cons bytes (when-not (elem chunk 1) (next-chunk)))))))))
    (let [p (path-for bs sha)]
      (if (= true (File/exists? p))
        ((fn next-chunk [offset]
           (lazy-seq
             (let [fd (File/open! p (to-list [:read :binary :raw]))
                   r (try (ec.core.functions/apply :file :pread (list fd offset CHUNK-BYTES))
                          (finally (File/close fd)))]
               (cond (= r :eof) nil
                     (= :ok (elem r 0)) (cons (elem r 1) (next-chunk (+ offset (ec.str/byte-size (elem r 1)))))
                     :else (throw (ex-info "Blob stream read failed" {})))))) 0)
        nil)))))

;; A `:tmp` directory is deleted on close; a named one is durable and kept.
;; Idempotent: `rm_rf` of an absent directory is fine.
(extend-protocol datom.store/Closeable
  BlobFs
  (-close [bs]
    (if (:generation bs)
     (native! (BeamLisp.Native.Datom.StoreFjall/fjall_generation_blob_close (:generation bs)))
     (when (and (:ephemeral? bs) (File/exists? (:dir bs)))
     (do (writable-path! (:dir bs))
      (retention/with-delete! (retention-identity bs) #(File/rm_rf! (:dir bs))))))
    nil))


(extend-protocol datom.blob/BlobImport
  BlobFs
  (-blob-import [bs path opts]
    (writable! bs)
    (if (:generation bs)
     (let [result (owned-write! (BeamLisp.Native.Datom.StoreFjall/fjall_generation_blob_import (:generation bs) path))]
      (datom.store.file/->DFile (binary/decode_hex (elem result 0)) (elem result 1) (:media-type opts)))
     (let [tmp (str (:dir bs) "/.tmp/import_" (unique-suffix))
          input (File/open! path (to-list [:read :binary :raw]))
          output (try (File/open! tmp (to-list [:write :binary :raw]))
                      (catch e (File/close input) (throw e)))]
      (try
        (let [result (loop [hash (crypto/hash_init :sha256) size 0]
                       (let [r (ec.core.functions/apply :file :read (list input 65536))]
                         (cond
                           (= r :eof) {:sha (crypto/hash_final hash) :size size}
                           (= :ok (elem r 0))
                           (let [bytes (elem r 1) written (ec.core.functions/apply :file :write (list output bytes))]
                             (when (not= :ok written) (throw (ex-info "Blob import write failed" {})))
                             (recur (crypto/hash_update hash bytes) (+ size (ec.str/byte-size bytes))))
                           :else (throw (ex-info "Blob import read failed" {})))))
              _ (when (not= :ok (ec.core.functions/apply :file :sync (list output)))
                  (throw (ex-info "Blob import sync failed" {})))
              _ (File/close output)
              final (path-for bs (:sha result))]
          (File/mkdir_p! (Path/dirname final))
          (if (File/exists? final) (File/rm! tmp) (File/rename! tmp final))
          (datom.store.file/->DFile (:sha result) (:size result) (:media-type opts)))
        (finally (File/close input) (File/close output)
                 (when (File/exists? tmp) (File/rm tmp))))))))

(extend-protocol datom.blob/BlobRetention
 BlobFs
 (-retain-blobs [bs] (retention/acquire! (retention-identity bs)))
 (-release-blobs [bs pin] (retention/release! (retention-identity bs) pin))
 (-blobs-retained? [bs] (retention/retained? (retention-identity bs))))
