;; ecvm/device/peripherals.ec — virtio-blk (raw & QCOW2 CoW, RO or RW) and virtio-console.
(ns ecvm.device.peripherals
  (:require [ecvm.hypervisor.kvm :as k]
            [ecvm.device.virtio :as v]
            [ecvm.device.qcow2 :as qcow2]))

;; ── virtio-blk ──────────────────────────────────────────────────────────

(def BLK-F-RO (bit-shift-left 1 5))
(def BLK-F-FLUSH (bit-shift-left 1 9))
(def BLK-T-IN 0)
(def BLK-T-OUT 1)
(def BLK-T-FLUSH 4)
(def BLK-T-GET-ID 8)
(def BLK-S-OK 0)
(def BLK-S-IOERR 1)
(def BLK-S-UNSUPP 2)
(def MAX-SECTOR (bit-shift-right 0x7fffffffffffffff 9))

(defn blk-handle [vm idx descs]
  (let [mem (:mem vm)
        dev (get-in vm [:devs idx])
        disk (:disk dev)
        hdr (first descs)
        status (last descs)
        data (butlast (rest descs))
        [type _ sector] (ec.data.bytes/unpack (ec.kvm/mem-read mem (k/gpa->off (:addr hdr)) 16) 0 [:u32 :u32 :u64])
        bad-sector? (or (< sector 0) (> sector MAX-SECTOR))
        [st written]
        (cond
          (= type BLK-T-IN)
          (if bad-sector?
            [BLK-S-IOERR 0]
            (loop [ds data off (* sector 512) written 0]
              (if (empty? ds)
                [BLK-S-OK written]
                (let [d (first ds)
                      r (qcow2/read-to-mem! disk mem (k/gpa->off (:addr d)) off (:len d))]
                  (if (< r 0)
                    [BLK-S-IOERR written]
                    (recur (rest ds) (+ off (:len d)) (+ written (:len d))))))))

          (= type BLK-T-OUT)
          (if (or (not (:writable dev)) bad-sector?)
            [BLK-S-IOERR 0]
            (loop [ds data off (* sector 512)]
              (if (empty? ds)
                [BLK-S-OK 0]
                (let [d (first ds)
                      r (qcow2/write-from-mem! disk mem (k/gpa->off (:addr d)) off (:len d))]
                  (if (< r 0)
                    [BLK-S-IOERR 0]
                    (recur (rest ds) (+ off (:len d))))))))

          (= type BLK-T-GET-ID)
          (let [d (first data)
                id (ec.data.bytes/part (ec.data.bytes/pack [:bytes (:serial dev "ecvm") :zero 20]) 0 (min 20 (:len d)))]
            (ec.kvm/mem-write! mem (k/gpa->off (:addr d)) id)
            [BLK-S-OK (count id)])

          (= type BLK-T-FLUSH)
          (if (< (qcow2/flush! disk) 0) [BLK-S-IOERR 0] [BLK-S-OK 0])

          :else [BLK-S-UNSUPP 0])]
    (ec.kvm/mem-put-u8! mem (k/gpa->off (:addr status)) st)
    [vm (inc written)]))

;; Open a raw or QCOW2 (with backing overlay chain) block device.
;; By default read-only (matching existing EROFS :store/:work/:profile slots);
;; pass {:writable true} for read-write raw or CoW QCOW2 overlays.
(defn blk [path & [role opts]]
  (let [opts (if (map? role) role (or opts {}))
        role (if (map? role) (or (:role opts) :store) (or role :store))
        writable (boolean (:writable opts))
        disk (qcow2/open-disk path {:writable writable})
        features (cond-> (bit-or v/F-VERSION-1 BLK-F-FLUSH)
                   (not writable) (bit-or BLK-F-RO))]
    (v/attach
     {:name :blk :id 2 :nqueues 1 :fd (:fd disk) :size (:size disk)
      :disk disk :kind (:kind disk) :writable writable
      :path path :role role :serial (or (:serial opts) (name role))
      :features features
      :config (fn [dev] (ec.data.bytes/pack [:u64 (quot (+ (:size dev) 511) 512) :pad-to 64]))
      :notify (fn [vm idx _q]
                (let [[vm n] (v/drain vm idx 0 (fn [vm descs] (blk-handle vm idx descs)))]
                  (if (pos? n) (v/interrupt! vm idx (:irq! vm)) vm)))})))

;; ── virtio-console ──────────────────────────────────────────────────────
;;
;; Queue 0 (receiveq) carries host -> guest bytes, queue 1 (transmitq)
;; guest -> host. The guest sees /dev/hvc0.

(defn console-rx [vm idx]
  ;; Move pending host bytes into guest receive buffers.
  (let [pending (get-in vm [:devs idx :rx] [])]
    (if (empty? pending)
      vm
      (let [buf (ec.data.bytes/from-iolist pending)
            vm (assoc-in vm [:devs idx :rx] [])
            [vm left n]
            (loop [vm vm left buf n 0]
              (let [q (get-in vm [:devs idx :t :queues 0])]
                (if (or (zero? (ec.data.bytes/size left)) (not= 1 (:ready q))
                        (= (:last-avail q) (v/avail-idx (:mem vm) q)))
                  [vm left n]
                  (let [[vm left]
                        (let [mem (:mem vm)
                              head (v/avail-head mem q (:last-avail q))
                              d (first (v/chain mem q head))
                              k (min (:len d) (ec.data.bytes/size left))]
                          (ec.kvm/mem-write! mem (k/gpa->off (:addr d)) (ec.data.bytes/part left 0 k))
                          (v/push-used! mem q head k)
                          [(assoc-in vm [:devs idx :t :queues 0 :last-avail] (bit-and (inc (:last-avail q)) 0xffff))
                           (ec.data.bytes/part left k (- (ec.data.bytes/size left) k))])]
                    (recur vm left (inc n))))))
            vm (if (pos? (ec.data.bytes/size left)) (assoc-in vm [:devs idx :rx] [left]) vm)]
        (if (pos? n) (v/interrupt! vm idx (:irq! vm)) vm)))))

(defn console-send [vm idx bytes]
  (console-rx (update-in vm [:devs idx :rx] (fnil conj []) bytes) idx))

(defn console [on-output]
  (v/attach
   {:name :console :id 3 :nqueues 2 :features v/F-VERSION-1 :rx []
    :config (fn [_] (ec.data.bytes/pack [:zero 12]))
    :notify (fn [vm idx q]
              (if (= q 0)
                (console-rx vm idx)
                (let [[vm n] (v/drain vm idx 1
                                      (fn [vm descs]
                                        (let [out (ec.data.bytes/from-iolist
                                                   (map (fn [d] (ec.kvm/mem-read (:mem vm) (k/gpa->off (:addr d)) (:len d))) descs))]
                                          [(on-output vm out) 0])))]
                  (if (pos? n) (v/interrupt! vm idx (:irq! vm)) vm))))}))
