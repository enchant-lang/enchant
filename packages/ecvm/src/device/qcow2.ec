;; ecvm/device/qcow2.ec — QCOW2 v2/v3 block image with Copy-on-Write backing chains.
;;
;; Supports:
;;   - Auto-detection via magic ("QFI\xfb"),
;;   - Recursive backing file chains (qcow2 -> qcow2 -> raw),
;;   - Lazy Copy-on-Write cluster allocation with valid refcount updates
;;     (compatible with `qemu-img info` and `qemu-img check`),
;;   - Direct guest-RAM reads/writes (ec.kvm/mem-pread! / mem-pwrite / mem-zero!),
;;   - Creating new QCOW2 v3 images and backing overlays without qemu-img.
(ns ecvm.device.qcow2
  (:require [clojure.string :as str]))

(def MAGIC 0x514649fb)
(def DEFAULT-CLUSTER-BITS 16) ; 64 KiB clusters
(def DEFAULT-REFCOUNT-ORDER 4) ; 16-bit refcounts
(def L2-CACHE-MAX 64) ; bounded L2 table cache (4 MiB max, ~32 GiB hot window)
(def OFLAG-ZERO 1)
(def OFLAG-COMPRESSED 0x4000000000000000)
(def L1-OFFSET-MASK 0x00fffffffffffe00)
(def L2-OFFSET-MASK 0x00fffffffffffe00)

;; ── Big-endian helpers ──────────────────────────────────────────────────

(defn be-u16 [b off]
  (bit-or (bit-shift-left (ec.data.bytes/u8 b off) 8)
          (ec.data.bytes/u8 b (+ off 1))))

(defn be-u32 [b off]
  (bit-or (bit-shift-left (ec.data.bytes/u8 b off) 24)
          (bit-shift-left (ec.data.bytes/u8 b (+ off 1)) 16)
          (bit-shift-left (ec.data.bytes/u8 b (+ off 2)) 8)
          (ec.data.bytes/u8 b (+ off 3))))

(defn be-u64 [b off]
  (bit-or (bit-shift-left (ec.data.bytes/u8 b off) 56)
          (bit-shift-left (ec.data.bytes/u8 b (+ off 1)) 48)
          (bit-shift-left (ec.data.bytes/u8 b (+ off 2)) 40)
          (bit-shift-left (ec.data.bytes/u8 b (+ off 3)) 32)
          (bit-shift-left (ec.data.bytes/u8 b (+ off 4)) 24)
          (bit-shift-left (ec.data.bytes/u8 b (+ off 5)) 16)
          (bit-shift-left (ec.data.bytes/u8 b (+ off 6)) 8)
          (ec.data.bytes/u8 b (+ off 7))))

(defn pack-be-u16 [x]
  (ec.data.bytes/pack [:u8 (bit-and (bit-shift-right x 8) 0xff)
                       :u8 (bit-and x 0xff)]))

(defn pack-be-u32 [x]
  (ec.data.bytes/pack [:u8 (bit-and (bit-shift-right x 24) 0xff)
                       :u8 (bit-and (bit-shift-right x 16) 0xff)
                       :u8 (bit-and (bit-shift-right x 8) 0xff)
                       :u8 (bit-and x 0xff)]))

;; Pack a non-negative physical offset/value with optional OFLAG_COPIED (bit 63).
(defn pack-be-u64 [x & [copied?]]
  (let [b0 (bit-and (bit-shift-right x 56) 0x7f)
        b0 (if copied? (bit-or b0 0x80) b0)]
    (ec.data.bytes/pack [:u8 b0
                         :u8 (bit-and (bit-shift-right x 48) 0xff)
                         :u8 (bit-and (bit-shift-right x 40) 0xff)
                         :u8 (bit-and (bit-shift-right x 32) 0xff)
                         :u8 (bit-and (bit-shift-right x 24) 0xff)
                         :u8 (bit-and (bit-shift-right x 16) 0xff)
                         :u8 (bit-and (bit-shift-right x 8) 0xff)
                         :u8 (bit-and x 0xff)])))

(defn align-up-pow2 [x align]
  (let [mask (dec align)]
    (bit-and (+ x mask) (bit-not mask))))

(defn pwrite-all! [fd off bytes]
  (let [n (ec.data.bytes/size bytes)
        r (ec.kvm/pwrite fd off bytes)]
    (when-not (= r n)
      (throw (ex-info "qcow2: short pwrite" {:off off :want n :got r})))
    r))

(defn pread-exact [fd off n]
  (let [b (ec.kvm/pread fd off n)]
    (if (= (ec.data.bytes/size b) n)
      b
      (ec.data.bytes/from-iolist [b (ec.data.bytes/pack [:zero (- n (ec.data.bytes/size b))])]))))

(defn dir-of [path]
  (let [i (str/last-index-of path "/")]
    (if i (subs path 0 i) ".")))

(defn resolve-backing-path [overlay-path backing-str]
  (if (str/starts-with? backing-str "/")
    backing-str
    (str (dir-of overlay-path) "/" backing-str)))

;; ── Detection & Header Parsing ──────────────────────────────────────────

(defn qcow2-fd? [fd]
  (let [sz (ec.kvm/fsize fd)]
    (and (>= sz 72)
         (= MAGIC (be-u32 (ec.kvm/pread fd 0 4) 0)))))

(defn qcow2-file? [path]
  (let [fd (ec.kvm/open path :readonly)]
    (if (< fd 0)
      false
      (try (qcow2-fd? fd)
           (finally (ec.kvm/close fd))))))

(defn parse-header [fd]
  (let [h (pread-exact fd 0 104)
        magic (be-u32 h 0)
        version (be-u32 h 4)]
    (when-not (= magic MAGIC)
      (throw (ex-info "qcow2: bad magic" {:magic magic})))
    (when-not (or (= version 2) (= version 3))
      (throw (ex-info "qcow2: unsupported version" {:version version})))
    (let [backing-off (be-u64 h 8)
          backing-sz (be-u32 h 16)
          cluster-bits (be-u32 h 20)
          size (be-u64 h 24)
          crypt (be-u32 h 32)
          l1-size (be-u32 h 36)
          l1-off (be-u64 h 40)
          rt-off (be-u64 h 48)
          rt-clusters (be-u32 h 56)
          incompat (if (= version 3) (be-u64 h 72) 0)
          refcount-order (if (= version 3) (be-u32 h 96) DEFAULT-REFCOUNT-ORDER)]
      (when-not (zero? crypt)
        (throw (ex-info "qcow2: encrypted images are not supported" {:crypt crypt})))
      (when (or (< cluster-bits 9) (> cluster-bits 21))
        (throw (ex-info "qcow2: invalid cluster_bits" {:cluster-bits cluster-bits})))
      (when (or (< refcount-order 0) (> refcount-order 6))
        (throw (ex-info "qcow2: invalid refcount_order" {:refcount-order refcount-order})))
      ;; Reject unknown incompatible feature bits (bit 0 = dirty, bit 1 = corrupt).
      (when-not (zero? (bit-and incompat (bit-not 3)))
        (throw (ex-info "qcow2: unsupported incompatible_features" {:incompat incompat})))
      (let [cluster-size (bit-shift-left 1 cluster-bits)
            l2-bits (- cluster-bits 3)
            l2-entries (bit-shift-left 1 l2-bits)
            refcount-bits (bit-shift-left 1 refcount-order)
            rb-bits (+ cluster-bits 3 (- refcount-order))
            refblock-entries (bit-shift-left 1 rb-bits)
            backing-name (when (and (pos? backing-off) (pos? backing-sz))
                           (ec.data.bytes/to-string (pread-exact fd backing-off backing-sz)))]
        {:version version
         :cluster-bits cluster-bits
         :cluster-size cluster-size
         :l2-bits l2-bits
         :l2-entries l2-entries
         :size size
         :l1-size l1-size
         :l1-off l1-off
         :rt-off rt-off
         :rt-clusters rt-clusters
         :refcount-order refcount-order
         :refcount-bits refcount-bits
         :rb-bits rb-bits
         :refblock-entries refblock-entries
         :backing-name backing-name}))))

;; ── Disk Opening (Raw or QCOW2 with recursive backing chains) ───────────

(declare open-disk)

(defn- read-u64-table [fd off count]
  (if (zero? count)
    []
    (let [raw (pread-exact fd off (* count 8))]
      (mapv (fn [i] (be-u64 raw (* i 8))) (range count)))))

(defn open-qcow2 [path & [{:keys [writable]}]]
  (let [fd (if writable (ec.kvm/open path) (ec.kvm/open path :readonly))]
    (when (< fd 0)
      (throw (ex-info (str "qcow2: cannot open " path) {:errno (- fd)})))
    (let [hdr (parse-header fd)
          fsize (ec.kvm/fsize fd)
          l1 (read-u64-table fd (:l1-off hdr) (:l1-size hdr))
          rt-entries (bit-shift-left (:rt-clusters hdr) (:l2-bits hdr))
          reftable (read-u64-table fd (:rt-off hdr) rt-entries)
          backing (when-let [bname (:backing-name hdr)]
                    (open-disk (resolve-backing-path path bname) {:writable false}))]
      {:kind :qcow2
       :path path
       :fd fd
       :size (:size hdr)
       :writable (boolean writable)
       :hdr hdr
       :backing backing
       :state (atom {:l1 l1
                     :l2-cache {}
                     :reftable reftable
                     :next-alloc (align-up-pow2 fsize (:cluster-size hdr))})})))

(defn open-raw [path & [{:keys [writable]}]]
  (let [fd (if writable (ec.kvm/open path) (ec.kvm/open path :readonly))]
    (when (< fd 0)
      (throw (ex-info (str "disk: cannot open " path) {:errno (- fd)})))
    {:kind :raw
     :path path
     :fd fd
     :size (ec.kvm/fsize fd)
     :writable (boolean writable)}))

(defn open-disk [path & [opts]]
  (if (qcow2-file? path)
    (open-qcow2 path opts)
    (open-raw path opts)))

(defn close-disk! [disk]
  (when disk
    (when-let [b (:backing disk)] (close-disk! b))
    (when (and (:fd disk) (>= (:fd disk) 0))
      (ec.kvm/close (:fd disk)))))

;; ── Refcount & Cluster Allocation ───────────────────────────────────────

(defn- alloc-raw-cluster! [disk]
  (let [cs (:cluster-size (:hdr disk))
        fd (:fd disk)
        off (:next-alloc (swap! (:state disk) update :next-alloc + cs))
        host-off (- off cs)]
    ;; Extend file with a zeroed cluster so reads and qemu-img see full size.
    (ec.kvm/ftruncate fd off)
    host-off))

(defn- write-refcount-entry! [disk rb-off rb-idx val]
  (let [bits (:refcount-bits (:hdr disk))
        fd (:fd disk)]
    (case bits
      16 (pwrite-all! fd (+ rb-off (* rb-idx 2)) (pack-be-u16 val))
      8  (pwrite-all! fd (+ rb-off rb-idx) (ec.data.bytes/pack [:u8 (bit-and val 0xff)]))
      32 (pwrite-all! fd (+ rb-off (* rb-idx 4)) (pack-be-u32 val))
      64 (pwrite-all! fd (+ rb-off (* rb-idx 8)) (pack-be-u64 val))
      (throw (ex-info "qcow2: unsupported refcount_bits for write" {:bits bits})))))

(defn- set-cluster-refcount! [disk cluster-idx]
  (let [{:keys [rb-bits refblock-entries rt-off cluster-bits]} (:hdr disk)
        fd (:fd disk)
        rt-idx (bit-shift-right cluster-idx rb-bits)
        rb-idx (bit-and cluster-idx (dec refblock-entries))
        st @(:state disk)
        rt (:reftable st)]
    (when (or (< rt-idx 0) (>= rt-idx (count rt)))
      (throw (ex-info "qcow2: refcount table full" {:rt-idx rt-idx :max (count rt)})))
    (let [rb-entry (nth rt rt-idx)
          rb-off (bit-and rb-entry L2-OFFSET-MASK)]
      (if (pos? rb-off)
        (write-refcount-entry! disk rb-off rb-idx 1)
        ;; Allocate a new refcount block cluster and record its own refcount.
        (let [new-rb (alloc-raw-cluster! disk)
              new-rb-cidx (bit-shift-right new-rb cluster-bits)
              rb-rt-idx (bit-shift-right new-rb-cidx rb-bits)
              rb-rb-idx (bit-and new-rb-cidx (dec refblock-entries))]
          (pwrite-all! fd (+ rt-off (* rt-idx 8)) (pack-be-u64 new-rb false))
          (swap! (:state disk) assoc-in [:reftable rt-idx] new-rb)
          (if (= rb-rt-idx rt-idx)
            (write-refcount-entry! disk new-rb rb-rb-idx 1)
            (set-cluster-refcount! disk new-rb-cidx))
          (write-refcount-entry! disk new-rb rb-idx 1))))))

(defn- alloc-cluster! [disk]
  (let [host-off (alloc-raw-cluster! disk)
        cidx (bit-shift-right host-off (:cluster-bits (:hdr disk)))]
    (set-cluster-refcount! disk cidx)
    host-off))

;; ── L1 / L2 Lookup & Allocation ─────────────────────────────────────────

;; In signed i64, bit 63 (OFLAG_COPIED) is set iff entry < 0.
(defn- copied-flag? [entry] (< entry 0))

(defn- get-l2-table [disk l1-idx]
  (let [st @(:state disk)
        l1-entry (nth (:l1 st) l1-idx 0)
        l2-off (bit-and l1-entry L1-OFFSET-MASK)]
    (when (pos? l2-off)
      (or (get (:l2-cache st) l1-idx)
          (let [entries (read-u64-table (:fd disk) l2-off (:l2-entries (:hdr disk)))]
            (swap! (:state disk)
                   (fn [s]
                     (let [c (if (>= (count (:l2-cache s)) L2-CACHE-MAX) {} (:l2-cache s))]
                       (assoc s :l2-cache (assoc c l1-idx entries)))))
            entries)))))

(defn- ensure-l2-table! [disk l1-idx]
  (when (or (< l1-idx 0) (>= l1-idx (:l1-size (:hdr disk))))
    (throw (ex-info "qcow2: L1 index out of range" {:l1-idx l1-idx :l1-size (:l1-size (:hdr disk))})))
  (let [st @(:state disk)
        l1-entry (nth (:l1 st) l1-idx 0)
        l2-off (bit-and l1-entry L1-OFFSET-MASK)
        l1-copied? (copied-flag? l1-entry)]
    (if (and (pos? l2-off) l1-copied?)
      [l2-off (get-l2-table disk l1-idx)]
      ;; Allocate fresh L2 table (or clone shared L2 table when OFLAG_COPIED=0).
      (let [new-l2 (alloc-cluster! disk)
            entries (if (pos? l2-off)
                      ;; Cloned L2 entries lose OFLAG_COPIED until copied on write.
                      (let [old-entries (read-u64-table (:fd disk) l2-off (:l2-entries (:hdr disk)))
                            cleared (mapv (fn [e] (bit-and e 0x7fffffffffffffff)) old-entries)]
                        (pwrite-all! (:fd disk) new-l2
                                     (ec.data.bytes/from-iolist (map (fn [e] (pack-be-u64 e false)) cleared)))
                        cleared)
                      (vec (repeat (:l2-entries (:hdr disk)) 0)))
            new-l1-entry (bit-or new-l2 -9223372036854775808)]
        (pwrite-all! (:fd disk) (+ (:l1-off (:hdr disk)) (* l1-idx 8)) (pack-be-u64 new-l2 true))
        (let [old-s @(:state disk)
              next-l1 (assoc (:l1 old-s) l1-idx new-l1-entry)
              base-cache (if (>= (count (:l2-cache old-s)) L2-CACHE-MAX) {} (:l2-cache old-s))]
          (reset! (:state disk) (assoc old-s :l1 next-l1 :l2-cache (assoc base-cache l1-idx entries))))
        [new-l2 entries]))))

;; Classify a cluster: [:data host-off copied?] | [:zero] | [:unallocated]
(defn- lookup-cluster [disk cluster-idx]
  (let [{:keys [l2-bits l2-entries l1-size]} (:hdr disk)
        l1-idx (bit-shift-right cluster-idx l2-bits)
        l2-idx (bit-and cluster-idx (dec l2-entries))]
    (if (or (< l1-idx 0) (>= l1-idx l1-size))
      [:unallocated]
      (if-let [l2 (get-l2-table disk l1-idx)]
        (let [e (nth l2 l2-idx 0)]
          (cond
            (not (zero? (bit-and e OFLAG-COMPRESSED)))
            (throw (ex-info "qcow2: compressed clusters are not supported" {:cluster cluster-idx}))
            (not (zero? (bit-and e OFLAG-ZERO))) [:zero]
            :else (let [hoff (bit-and e L2-OFFSET-MASK)]
                    (if (pos? hoff) [:data hoff (copied-flag? e)] [:unallocated]))))
        [:unallocated]))))

;; ── Byte-level read (for CoW partial cluster copy from backing chain) ───

(defn read-bytes [disk off n]
  (let [n (if (< off 0) 0 (min n (max 0 (- (:size disk) off))))]
    (cond
      (<= n 0) (ec.data.bytes/pack [])
      (= :raw (:kind disk)) (pread-exact (:fd disk) off n)
      :else
      (let [{:keys [cluster-bits cluster-size]} (:hdr disk)]
        (loop [pos off left n parts []]
          (if (<= left 0)
            (ec.data.bytes/from-iolist parts)
            (let [cidx (bit-shift-right pos cluster-bits)
                  in-c (bit-and pos (dec cluster-size))
                  take-n (min left (- cluster-size in-c))
                  [kind hoff] (lookup-cluster disk cidx)
                  chunk (case kind
                          :data (pread-exact (:fd disk) (+ hoff in-c) take-n)
                          :zero (ec.data.bytes/pack [:zero take-n])
                          :unallocated (if-let [b (:backing disk)]
                                         (read-bytes b pos take-n)
                                         (ec.data.bytes/pack [:zero take-n])))]
              (recur (+ pos take-n) (- left take-n) (conj parts chunk)))))))))

;; ── Guest-RAM I/O (zero-copy direct pread/pwrite on allocated clusters) ─

(defn read-to-mem! [disk mem guest-addr disk-off len]
  (let [avail (if (< disk-off 0) 0 (min len (max 0 (- (:size disk) disk-off))))]
    (when (< avail len)
      (ec.kvm/mem-zero! mem (+ guest-addr avail) (- len avail)))
    (if (<= avail 0)
      0
      (if (= :raw (:kind disk))
        (let [r (ec.kvm/mem-pread! mem guest-addr (:fd disk) disk-off avail)]
          (if (< r 0) r len))
        (let [{:keys [cluster-bits cluster-size]} (:hdr disk)]
          (loop [g guest-addr pos disk-off left avail]
            (if (<= left 0)
              len
              (let [cidx (bit-shift-right pos cluster-bits)
                    in-c (bit-and pos (dec cluster-size))
                    take-n (min left (- cluster-size in-c))
                    [kind hoff] (lookup-cluster disk cidx)
                    r (case kind
                        :data (ec.kvm/mem-pread! mem g (:fd disk) (+ hoff in-c) take-n)
                        :zero (do (ec.kvm/mem-zero! mem g take-n) take-n)
                        :unallocated (if-let [b (:backing disk)]
                                       (read-to-mem! b mem g pos take-n)
                                       (do (ec.kvm/mem-zero! mem g take-n) take-n)))]
                (if (< r 0)
                  r
                  (recur (+ g take-n) (+ pos take-n) (- left take-n)))))))))))

(defn- ensure-writable-cluster! [disk cidx full-overwrite?]
  (let [[kind hoff copied?] (lookup-cluster disk cidx)]
    (if (and (= kind :data) copied?)
      hoff
      (let [{:keys [cluster-bits cluster-size l2-bits l2-entries]} (:hdr disk)
            l1-idx (bit-shift-right cidx l2-bits)
            l2-idx (bit-and cidx (dec l2-entries))
            [l2-off _] (ensure-l2-table! disk l1-idx)
            new-off (alloc-cluster! disk)
            new-l2-entry (bit-or new-off -9223372036854775808)]
        ;; Copy-on-Write: if not overwriting the entire cluster, materialize existing
        ;; bytes (from shared cluster or backing chain) before applying the guest write.
        (when (not full-overwrite?)
          (cond
            (and (= kind :data) (pos? hoff))
            (pwrite-all! (:fd disk) new-off (pread-exact (:fd disk) hoff cluster-size))
            (and (= kind :unallocated) (:backing disk))
            (let [base-bytes (read-bytes (:backing disk) (bit-shift-left cidx cluster-bits) cluster-size)]
              (when (pos? (ec.data.bytes/size base-bytes))
                (pwrite-all! (:fd disk) new-off base-bytes)))))
        (pwrite-all! (:fd disk) (+ l2-off (* l2-idx 8)) (pack-be-u64 new-off true))
        (swap! (:state disk) assoc-in [:l2-cache l1-idx l2-idx] new-l2-entry)
        new-off))))

(defn write-from-mem! [disk mem guest-addr disk-off len]
  (cond
    (not (:writable disk)) -30 ; EROFS
    (or (< disk-off 0) (< len 0) (> (+ disk-off len) (:size disk))) -28 ; ENOSPC / out of bounds
    (zero? len) 0
    (= :raw (:kind disk))
    (let [r (ec.kvm/mem-pwrite mem guest-addr (:fd disk) disk-off len)]
      (if (< r 0) r len))
    :else
    (let [{:keys [cluster-bits cluster-size]} (:hdr disk)]
      (loop [g guest-addr pos disk-off left len]
        (if (<= left 0)
          len
          (let [cidx (bit-shift-right pos cluster-bits)
                in-c (bit-and pos (dec cluster-size))
                take-n (min left (- cluster-size in-c))
                full? (and (zero? in-c) (= take-n cluster-size))
                hoff (ensure-writable-cluster! disk cidx full?)
                r (ec.kvm/mem-pwrite mem g (:fd disk) (+ hoff in-c) take-n)]
            (if (< r 0)
              r
              (recur (+ g take-n) (+ pos take-n) (- left take-n)))))))))

(defn flush! [disk]
  (if (:writable disk)
    (ec.kvm/fsync (:fd disk))
    0))

;; ── Creating QCOW2 v3 Images & Backing Overlays ─────────────────────────

;; Create a valid, spec-compliant QCOW2 v3 image (optionally backed by `backing`).
;; Passes `qemu-img info` and `qemu-img check` with zero errors or leaks.
(defn create! [path size-bytes & [{:keys [backing cluster-bits]}]]
  (let [cb (or cluster-bits DEFAULT-CLUSTER-BITS)
        _ (when (or (< cb 9) (> cb 21))
            (throw (ex-info "qcow2/create!: cluster_bits must be 9..21" {:cluster-bits cb})))
        _ (when (< size-bytes 0)
            (throw (ex-info "qcow2/create!: size must be non-negative" {:size size-bytes})))
        cs (bit-shift-left 1 cb)
        l2-bits (- cb 3)
        l2-entries (bit-shift-left 1 l2-bits)
        n-clusters (bit-shift-right (+ size-bytes (dec cs)) cb)
        l1-size (max 1 (bit-shift-right (+ n-clusters (dec l2-entries)) l2-bits))
        l1-bytes (* l1-size 8)
        l1-clusters (bit-shift-right (+ l1-bytes (dec cs)) cb)
        rt-off cs                   ; cluster 1
        rb-off (* 2 cs)             ; cluster 2
        l1-off (* 3 cs)             ; cluster 3..
        total-clusters (+ 3 l1-clusters)
        backing-bytes (when backing (ec.data.bytes/pack [:bytes backing]))
        backing-off (if backing-bytes 104 0)
        backing-sz (if backing-bytes (ec.data.bytes/size backing-bytes) 0)
        fd (ec.kvm/open path :create)]
    (when (< fd 0)
      (throw (ex-info (str "qcow2/create!: cannot create " path) {:errno (- fd)})))
    (try
      (when (> (+ 104 backing-sz) cs)
        (throw (ex-info "qcow2/create!: backing path too long for header cluster" {:len backing-sz})))
      (ec.kvm/ftruncate fd (* total-clusters cs))
      ;; Cluster 0: v3 header (104 bytes) + optional backing filename
      (let [hdr (ec.data.bytes/from-iolist
                 [(pack-be-u32 MAGIC)
                  (pack-be-u32 3)                      ; version 3
                  (pack-be-u64 backing-off false)
                  (pack-be-u32 backing-sz)
                  (pack-be-u32 cb)
                  (pack-be-u64 size-bytes false)
                  (pack-be-u32 0)                      ; crypt_method
                  (pack-be-u32 l1-size)
                  (pack-be-u64 l1-off false)
                  (pack-be-u64 rt-off false)
                  (pack-be-u32 1)                      ; refcount_table_clusters
                  (pack-be-u32 0)                      ; nb_snapshots
                  (pack-be-u64 0 false)                ; snapshots_offset
                  (pack-be-u64 0 false)                ; incompatible_features
                  (pack-be-u64 0 false)                ; compatible_features
                  (pack-be-u64 0 false)                ; autoclear_features
                  (pack-be-u32 DEFAULT-REFCOUNT-ORDER) ; refcount_order = 4 (16-bit)
                  (pack-be-u32 104)])]                 ; header_length
        (pwrite-all! fd 0 hdr)
        (when backing-bytes
          (pwrite-all! fd 104 backing-bytes)))
      ;; Cluster 1: refcount table entry 0 -> cluster 2
      (pwrite-all! fd rt-off (pack-be-u64 rb-off false))
      ;; Cluster 2: refcount block marks clusters 0..(total-clusters - 1) as refcount 1
      (pwrite-all! fd rb-off
                   (ec.data.bytes/from-iolist
                    (map (fn [_] (pack-be-u16 1)) (range total-clusters))))
      ;; Cluster 3..: L1 table is already zero-filled by ftruncate
      (ec.kvm/fsync fd)
      {:path path :size size-bytes :backing backing :cluster-size cs :l1-size l1-size}
      (finally
        (ec.kvm/close fd)))))

;; Create a CoW QCOW2 v3 overlay backed by `backing-path` (raw or qcow2).
(defn create-overlay! [overlay-path backing-path & [opts]]
  (let [base (open-disk backing-path {:writable false})
        size (or (:size opts) (:size base))]
    (close-disk! base)
    (create! overlay-path size (assoc opts :backing backing-path))))
