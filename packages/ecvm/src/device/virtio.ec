;; ecvm/device/virtio.ec — virtio-mmio (v2) transport and split virtqueues.
;;
;; A device is a map:
;;   {:name :blk :id 2 :features <u64> :nqueues n :config (fn [dev] bytes)
;;    :notify (fn [vm idx q] vm)}
;; Transport state lives beside it under :t. Guest RAM is read only through
;; ec.kvm/mem-* on the guest region, so a bad descriptor address or length
;; from the guest raises an error instead of touching host memory.
(ns ecvm.device.virtio
  (:require [ecvm.hypervisor.kvm :as k]))

(def MMIO-BASE 0xd0000000)
(def MMIO-SIZE 0x1000)
(def IRQ-BASE 5)
(def QUEUE-MAX 256)
(def F-VERSION-1 (bit-shift-left 1 32))

(def DESC-F-NEXT 1)
(def DESC-F-WRITE 2)

(defn cmdline-for [n]
  (apply str (map (fn [i] (format " virtio_mmio.device=4K@0x%x:%d" (+ MMIO-BASE (* i MMIO-SIZE)) (+ IRQ-BASE i)))
                  (range n))))

(defn fresh-queue [] {:num QUEUE-MAX :ready 0 :desc 0 :avail 0 :used 0 :last-avail 0})

(defn attach [dev]
  (assoc dev :t {:status 0 :dfsel 0 :gfsel 0 :gfeat 0 :qsel 0 :isr 0
                 :queues (vec (repeat (:nqueues dev) (fresh-queue)))}))

;; ── Split virtqueue access ──────────────────────────────────────────────

(defn check-num [q]
  (when-not (and (number? (:num q)) (pos? (:num q)))
    (throw (ex-info "virtio: queue size must be at least 1" {:num (:num q)}))))

(defn avail-idx [mem q] (ec.kvm/mem-u16 mem (+ (k/gpa->off (:avail q)) 2)))

(defn avail-head [mem q i]
  (check-num q)
  (ec.kvm/mem-u16 mem (+ (k/gpa->off (:avail q)) 4 (* 2 (mod i (:num q))))))

(defn read-desc [mem q i]
  (when (>= i (:num q)) (throw (ex-info "virtio: descriptor index out of range" {:i i})))
  (let [[addr len flags next] (ec.data.bytes/unpack (ec.kvm/mem-read mem (+ (k/gpa->off (:desc q)) (* 16 i)) 16) 0 [:u64 :u32 :u16 :u16])]
    {:addr addr :len len :flags flags :next next}))

;; The descriptor chain starting at `head`, bounded by the queue size so a
;; looping chain from the guest cannot hang the VMM.
(defn chain [mem q head]
  (loop [i head acc [] n 0]
    (when (> n (:num q)) (throw (ex-info "virtio: descriptor chain loops" {})))
    (let [d (read-desc mem q i)
          acc (conj acc d)]
      (if (pos? (bit-and (:flags d) DESC-F-NEXT))
        (recur (:next d) acc (inc n))
        acc))))

(defn push-used! [mem q head len]
  (check-num q)
  (let [used (k/gpa->off (:used q))
        uidx (ec.kvm/mem-u16 mem (+ used 2))]
    (ec.kvm/mem-write! mem (+ used 4 (* 8 (mod uidx (:num q)))) (ec.data.bytes/pack [:u32 head :u32 len]))
    (ec.kvm/mem-put-u16! mem (+ used 2) (bit-and (inc uidx) 0xffff))))

;; Pop every available chain on queue `qi` of device `idx`, call
;; (handle vm chain) -> [vm used-len], publish used entries. Returns
;; [vm processed-count].
(defn pending [mem q]
  (bit-and (- (avail-idx mem q) (:last-avail q)) 0xffff))

(defn drain [vm idx qi handle]
  (let [mem (:mem vm)
        q0 (get-in vm [:devs idx :t :queues qi])]
    ;; A driver may never make more than `num` entries available at once
    ;; (virtio 1.2, 2.7.13). A guest that claims more would otherwise make us
    ;; walk up to 65535 chains per notification: refuse it instead.
    (when (and q0 (= 1 (:ready q0)) (> (pending mem q0) (:num q0)))
      (throw (ex-info "virtio: available index ran past the queue size" {:pending (pending mem q0) :num (:num q0)})))
    (loop [vm vm n 0]
      (let [q (get-in vm [:devs idx :t :queues qi])]
        (if (or (not= 1 (:ready q)) (= (:last-avail q) (avail-idx mem q)))
          [vm n]
          (let [head (avail-head mem q (:last-avail q))
                [vm used] (handle vm (chain mem q head))]
            (push-used! mem q head used)
            (recur (assoc-in vm [:devs idx :t :queues qi :last-avail] (bit-and (inc (:last-avail q)) 0xffff))
                   (inc n))))))))

(defn interrupt! [vm idx irq!]
  (irq! (+ IRQ-BASE idx))
  (update-in vm [:devs idx :t :isr] bit-or 1))

;; Configuration changed (e.g. a disk got new media): ISR bit 1.
(defn config-changed! [vm idx irq!]
  (irq! (+ IRQ-BASE idx))
  (update-in vm [:devs idx :t :isr] bit-or 2))

;; ── MMIO register file ──────────────────────────────────────────────────

(defn lo [x] (bit-and x 0xffffffff))
(defn hi [x] (bit-and (bit-shift-right x 32) 0xffffffff))
(defn set-lo [x v] (bit-or (bit-and x (bit-shift-left 0xffffffff 32)) (lo v)))
(defn set-hi [x v] (bit-or (lo x) (bit-shift-left (lo v) 32)))

(defn reg-read [dev off len]
  (let [t (:t dev)
        q (get (:queues t) (:qsel t))
        v (cond
            (>= off 0x100) nil
            :else (case off
                    0x000 0x74726976
                    0x004 2
                    0x008 (:id dev)
                    0x00c 0x45434e54        ; "ECNT"
                    0x010 (if (= (:dfsel t) 0) (lo (:features dev)) (hi (:features dev)))
                    0x034 (if q QUEUE-MAX 0)
                    0x044 (if q (:ready q) 0)
                    0x060 (bit-or (:isr t) (:isr-always dev 0))
                    0x070 (:status t)
                    0x0fc 0
                    0))]
    (if (nil? v)
      (let [cfg ((:config dev) dev)
            o (- off 0x100)]
        (ec.data.bytes/from-iolist [(ec.data.bytes/part cfg (min o (ec.data.bytes/size cfg)) len)
                               (ec.data.bytes/pack [:zero (max 0 (- len (max 0 (- (ec.data.bytes/size cfg) o))))])]))
      (ec.data.bytes/part (ec.data.bytes/pack [:u32 v :u32 0]) 0 len))))

(defn reg-write [dev off v]
  (let [qsel (get-in dev [:t :qsel])
        uq (fn [f] (update-in dev [:t :queues qsel] f))]
    (case off
      0x014 (assoc-in dev [:t :dfsel] v)
      0x020 (update-in dev [:t :gfeat] (fn [g] (if (= (get-in dev [:t :gfsel]) 0) (set-lo g v) (set-hi g v))))
      0x024 (assoc-in dev [:t :gfsel] v)
      0x030 (assoc-in dev [:t :qsel] v)
      0x038 (uq (fn [q] (assoc q :num (min v QUEUE-MAX))))
      0x044 (uq (fn [q] (assoc q :ready v)))
      0x064 (update-in dev [:t :isr] (fn [i] (bit-and i (bit-not v))))
      0x070 (if (= v 0)
              (attach dev)                      ; reset
              (assoc-in dev [:t :status] v))
      0x080 (uq (fn [q] (update q :desc set-lo v)))
      0x084 (uq (fn [q] (update q :desc set-hi v)))
      0x090 (uq (fn [q] (update q :avail set-lo v)))
      0x094 (uq (fn [q] (update q :avail set-hi v)))
      0x0a0 (uq (fn [q] (update q :used set-lo v)))
      0x0a4 (uq (fn [q] (update q :used set-hi v)))
      dev)))

;; MMIO region handlers for device slot `idx`, wired into ecvm's exit loop.
(defn mmio-region [idx]
  {:base (+ MMIO-BASE (* idx MMIO-SIZE))
   :size MMIO-SIZE
   :read (fn [vm off len] [vm (reg-read (get-in vm [:devs idx]) off len)])
   :write (fn [vm off data]
            (let [v (if (>= (ec.data.bytes/size data) 4) (ec.data.bytes/u32 data 0) (ec.data.bytes/u8 data 0))]
              (cond
                (= off 0x050) ((:notify (get-in vm [:devs idx])) vm idx v)
                ;; a device may act on status changes (vsock starts vhost on DRIVER_OK)
                (and (= off 0x070) (:on-status (get-in vm [:devs idx])))
                ((:on-status (get-in vm [:devs idx])) (update-in vm [:devs idx] reg-write off v) idx v)
                :else (update-in vm [:devs idx] reg-write off v))))})
