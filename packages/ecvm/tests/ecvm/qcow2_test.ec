;; QCOW2 v3 CoW backing overlays & writable virtio-blk tests (no KVM required).
(ns ecvm.qcow2-test
  (:require [ecvm.device.virtio :as v]
            [ecvm.device.peripherals :as dev]
            [ecvm.device.qcow2 :as qcow2]))

(def TMP (str "/tmp/ecvm-qcow2-test-" (ec.sys/pid)))
(ec.io.files/mkdir-p TMP)

(defn make-raw-base [path size]
  (let [fd (ec.kvm/open path :create)]
    (ec.kvm/ftruncate fd size)
    ;; Write distinct markers in cluster 0 (off 0), cluster 1 (off 65536), cluster 2 (off 131072)
    (ec.kvm/pwrite fd 0 (ec.data.bytes/pack [:bytes "BASE-CLUSTER-0-HEADER"]))
    (ec.kvm/pwrite fd 65536 (ec.data.bytes/pack [:bytes "BASE-CLUSTER-1-START"]))
    (ec.kvm/pwrite fd (+ 65536 4096) (ec.data.bytes/pack [:bytes "BASE-CLUSTER-1-MID4K"]))
    (ec.kvm/pwrite fd 131072 (ec.data.bytes/pack [:bytes "BASE-CLUSTER-2-DATA!"]))
    (ec.kvm/fsync fd)
    (ec.kvm/close fd)))

;; Drive one virtio-blk request on a real bounds-checked guest RAM region.
(defn blk-req! [vm dev-idx req-type sector data-bytes read-len]
  (let [mem (:mem vm)
        desc-addr 0x1000
        avail-addr 0x2000
        used-addr 0x3000
        hdr-addr 0x4000
        buf-addr 0x5000
        st-addr 0x18000
        q (get-in vm [:devs dev-idx :t :queues 0])
        aidx (if (= 1 (:ready q)) (v/avail-idx mem q) 0)
        vm (if (= 1 (:ready q))
             vm
             (do
               (ec.kvm/mem-zero! mem avail-addr 64)
               (ec.kvm/mem-zero! mem used-addr 64)
               (assoc-in vm [:devs dev-idx :t :queues 0]
                         {:num 16 :ready 1 :desc desc-addr :avail avail-addr :used used-addr :last-avail 0})))]
    ;; Write request header (type u32, reserved u32, sector u64)
    (ec.kvm/mem-write! mem hdr-addr (ec.data.bytes/pack [:u32 req-type :u32 0 :u64 sector]))
    (when data-bytes (ec.kvm/mem-write! mem buf-addr data-bytes))
    (ec.kvm/mem-put-u8! mem st-addr 0xff)
    (let [has-data? (or data-bytes (pos? (or read-len 0)))
          dlen (if data-bytes (ec.data.bytes/size data-bytes) (or read-len 0))
          dflags (if data-bytes v/DESC-F-NEXT (bit-or v/DESC-F-NEXT v/DESC-F-WRITE))]
      (if has-data?
        (do
          (ec.kvm/mem-write! mem desc-addr (ec.data.bytes/pack [:u64 hdr-addr :u32 16 :u16 v/DESC-F-NEXT :u16 1]))
          (ec.kvm/mem-write! mem (+ desc-addr 16) (ec.data.bytes/pack [:u64 buf-addr :u32 dlen :u16 dflags :u16 2]))
          (ec.kvm/mem-write! mem (+ desc-addr 32) (ec.data.bytes/pack [:u64 st-addr :u32 1 :u16 v/DESC-F-WRITE :u16 0])))
        (do
          (ec.kvm/mem-write! mem desc-addr (ec.data.bytes/pack [:u64 hdr-addr :u32 16 :u16 v/DESC-F-NEXT :u16 1]))
          (ec.kvm/mem-write! mem (+ desc-addr 16) (ec.data.bytes/pack [:u64 st-addr :u32 1 :u16 v/DESC-F-WRITE :u16 0]))))
      (ec.kvm/mem-put-u16! mem (+ avail-addr 4 (* 2 (mod aidx 16))) 0)
      (ec.kvm/mem-put-u16! mem (+ avail-addr 2) (inc aidx))
      (let [vm ((:notify (get-in vm [:devs dev-idx])) vm dev-idx 0)
            status (ec.kvm/mem-u8 mem st-addr)
            out (when (and (nil? data-bytes) (pos? (or read-len 0)))
                  (ec.kvm/mem-read mem buf-addr read-len))]
        [vm status out]))))

(let [base-path (str TMP "/base.raw")
      ov1-path (str TMP "/overlay1.qcow2")
      ov2-path (str TMP "/overlay2.qcow2")
      _ (make-raw-base base-path (* 512 1024))
      _ (assert (not (qcow2/qcow2-file? base-path)))
      info (qcow2/create-overlay! ov1-path base-path)
      _ (assert (= (* 512 1024) (:size info)))
      _ (assert (qcow2/qcow2-file? ov1-path))
      mem (ec.kvm/mem-new (* 256 1024))
      irqs (atom 0)
      ro-dev (dev/blk base-path :store)
      rw-dev (dev/blk ov1-path :data {:writable true})
      _ (assert (pos? (bit-and (:features ro-dev) dev/BLK-F-RO)) "RO disk must advertise BLK-F-RO")
      _ (assert (zero? (bit-and (:features rw-dev) dev/BLK-F-RO)) "RW disk must NOT advertise BLK-F-RO")
      vm {:mem mem :mem-size (* 256 1024) :devs [ro-dev rw-dev] :irq! (fn [_] (swap! irqs inc))}
      ;; 1. Writing to RO disk must fail with BLK-S-IOERR
      [vm st0 _] (blk-req! vm 0 dev/BLK-T-OUT 0 (ec.data.bytes/pack [:bytes "NOPE" :pad-to 512]) nil)
      _ (assert (= dev/BLK-S-IOERR st0) "RO disk should reject BLK-T-OUT")
      ;; 1b. Huge overflowing sector must fail cleanly with BLK-S-IOERR
      [vm st-ovf _] (blk-req! vm 1 dev/BLK-T-IN (+ dev/MAX-SECTOR 1) nil 512)
      _ (assert (= dev/BLK-S-IOERR st-ovf) "Overflowing sector must return BLK-S-IOERR")
      ;; 2. Reading untouched cluster 1 through QCOW2 overlay falls through to raw base
      [vm st1 out1] (blk-req! vm 1 dev/BLK-T-IN 128 nil 20)
      _ (assert (= dev/BLK-S-OK st1))
      _ (assert (= "BASE-CLUSTER-1-START" (ec.data.bytes/to-string out1)))
      ;; 3. Partial write to cluster 1 (at sector 128 = offset 65536) triggers CoW
      [vm st2 _] (blk-req! vm 1 dev/BLK-T-OUT 128 (ec.data.bytes/pack [:bytes "OVERLAY1-COW-WRITE!!" :pad-to 512]) nil)
      _ (assert (= dev/BLK-S-OK st2))
      [vm stf _] (blk-req! vm 1 dev/BLK-T-FLUSH 0 nil 0)
      _ (assert (= dev/BLK-S-OK stf))
      ;; 4. Verify overwritten start of cluster 1 AND untouched +4096 bytes of cluster 1 preserved!
      [vm st3 out3] (blk-req! vm 1 dev/BLK-T-IN 128 nil 20)
      _ (assert (= dev/BLK-S-OK st3))
      _ (assert (= "OVERLAY1-COW-WRITE!!" (ec.data.bytes/to-string out3)))
      [vm st4 out4] (blk-req! vm 1 dev/BLK-T-IN 136 nil 20)
      _ (assert (= dev/BLK-S-OK st4))
      _ (assert (= "BASE-CLUSTER-1-MID4K" (ec.data.bytes/to-string out4)))
      ;; 5. Cross-cluster write spanning cluster 1 -> cluster 2
      boundary-msg (ec.data.bytes/pack [:bytes "END-OF-C1" :pad-to 512 :bytes "START-OF-C2" :pad-to 1024])
      [vm st5 _] (blk-req! vm 1 dev/BLK-T-OUT 255 boundary-msg nil)
      _ (assert (= dev/BLK-S-OK st5))
      [vm st6 out6] (blk-req! vm 1 dev/BLK-T-IN 255 nil 1024)
      _ (assert (= dev/BLK-S-OK st6))
      _ (assert (= "END-OF-C1" (ec.data.bytes/to-string (ec.data.bytes/part out6 0 9))))
      _ (assert (= "START-OF-C2" (ec.data.bytes/to-string (ec.data.bytes/part out6 512 11))))
      ;; 6. Verify base.raw was NEVER modified!
      base-fd (ec.kvm/open base-path :readonly)
      base-c1 (ec.data.bytes/to-string (ec.kvm/pread base-fd 65536 20))
      base-c2 (ec.data.bytes/to-string (ec.kvm/pread base-fd 131072 20))
      _ (ec.kvm/close base-fd)
      _ (assert (= "BASE-CLUSTER-1-START" base-c1) "Base image cluster 1 was mutated!")
      _ (assert (= "BASE-CLUSTER-2-DATA!" base-c2) "Base image cluster 2 was mutated!")
      ;; 7. Chained overlay: overlay2.qcow2 -> overlay1.qcow2 -> base.raw
      _ (qcow2/create-overlay! ov2-path ov1-path)
      ov2 (qcow2/open-disk ov2-path {:writable true})
      _ (assert (= "BASE-CLUSTER-0-HEADER" (ec.data.bytes/to-string (qcow2/read-bytes ov2 0 21))))
      _ (assert (= "OVERLAY1-COW-WRITE!!" (ec.data.bytes/to-string (qcow2/read-bytes ov2 65536 20))))
      _ (assert (= "BASE-CLUSTER-1-MID4K" (ec.data.bytes/to-string (qcow2/read-bytes ov2 (+ 65536 4096) 20))))
      _ (assert (= "START-OF-C2" (ec.data.bytes/to-string (qcow2/read-bytes ov2 131072 11))))
      _ (qcow2/close-disk! ov2)
      _ (qcow2/close-disk! (:disk ro-dev))
      _ (qcow2/close-disk! (:disk rw-dev))
      _ (ec.kvm/mem-free mem)]
  (assert (pos? @irqs))
  (println "ECVM QCOW2 & writable virtio-blk tests passed"))
