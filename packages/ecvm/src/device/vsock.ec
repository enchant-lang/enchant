;; ecvm/device/vsock.ec — virtio-vsock backed by the kernel's vhost-vsock.
;;
;; The guest's rx/tx virtqueues are serviced by /dev/vhost-vsock directly:
;; guest notifications reach it through a KVM ioeventfd, its interrupts reach
;; the guest through a KVM irqfd. The VMM (jailed, no sockets) only configures
;; vhost with ioctls on fds it opened before the jail. The event queue (2) is
;; the VMM's: after a restore it posts TRANSPORT_RESET so the guest re-reads
;; its (new, unique) CID.
;;
;; On the host, whoever listens on AF_VSOCK (the control plane) sees each
;; guest connection with that VM's CID.
(ns ecvm.device.vsock
  (:require [ecvm.hypervisor.kvm :as k]
            [ecvm.device.virtio :as v]))

(def DEVICE-ID 19)
(def VHOST 0xAF)
(defn vioc [dir nr size] (bit-or (bit-shift-left dir 30) (bit-shift-left size 16) (bit-shift-left VHOST 8) nr))

(def GET-FEATURES (vioc 2 0x00 8))
(def SET-FEATURES (vioc 1 0x00 8))
(def SET-OWNER (vioc 0 0x01 0))
(def SET-MEM-TABLE (vioc 1 0x03 8))
(def SET-VRING-NUM (vioc 1 0x10 8))
(def SET-VRING-ADDR (vioc 1 0x11 40))
(def SET-VRING-BASE (vioc 1 0x12 8))
(def GET-VRING-BASE (vioc 3 0x12 8))
(def SET-VRING-KICK (vioc 1 0x20 8))
(def SET-VRING-CALL (vioc 1 0x21 8))
(def SET-GUEST-CID (vioc 1 0x60 8))
(def SET-RUNNING (vioc 1 0x61 4))

(def KVM-IOEVENTFD (k/iow 0x79 64))
(def KVM-IRQFD (k/iow 0x76 32))
(def IOEVENTFD-DATAMATCH 1)

(def STATUS-DRIVER-OK 4)
(def EVENT-TRANSPORT-RESET 0)

(defn- call [fd req arg what]
  (let [r (ec.kvm/ioctl fd req arg)]
    (if (vector? r)
      (do (k/check! what (first r)) (second r))
      (k/check! what r))))

(defn host-features [vhost]
  (ec.data.bytes/u64 (call vhost GET-FEATURES (ec.data.bytes/pack [:u64 0]) "VHOST_GET_FEATURES") 0))

;; Wire vhost to this VM: memory table, rx/tx rings, kick and call eventfds.
(defn start! [vm idx]
  (let [dev (get-in vm [:devs idx])
        vhost (:vhost dev)
        mem (:mem vm)
        base (ec.kvm/mem-addr mem)
        mmio (+ v/MMIO-BASE (* idx v/MMIO-SIZE))
        gsi (+ v/IRQ-BASE idx)
        bases (or (:vring-bases dev) [0 0])]
    (let [slots (k/mem-slots (:mem-size vm))]
      (call vhost SET-FEATURES (ec.data.bytes/pack [:u64 (bit-and (get-in dev [:t :gfeat]) (:host-features dev))]) "VHOST_SET_FEATURES")
      (call vhost SET-MEM-TABLE
            (ec.data.bytes/pack
             (into [:u32 (count slots) :u32 0]
                   (mapcat (fn [[gpa sz moff]] [:u64 gpa :u64 sz :u64 (+ base moff) :u64 0]) slots)))
            "VHOST_SET_MEM_TABLE"))
    (let [fds (vec (for [q [0 1]]
                     (let [qs (get-in dev [:t :queues q])
                           kick (ec.kvm/eventfd)
                           callfd (ec.kvm/eventfd)]
                       (call vhost SET-VRING-NUM (ec.data.bytes/pack [:u32 q :u32 (:num qs)]) "VHOST_SET_VRING_NUM")
                       (call vhost SET-VRING-BASE (ec.data.bytes/pack [:u32 q :u32 (nth bases q)]) "VHOST_SET_VRING_BASE")
                       (call vhost SET-VRING-ADDR (ec.data.bytes/pack [:u32 q :u32 0
                                                                  :u64 (+ base (k/gpa->off (:desc qs)))
                                                                  :u64 (+ base (k/gpa->off (:used qs)))
                                                                  :u64 (+ base (k/gpa->off (:avail qs)))
                                                                  :u64 0]) "VHOST_SET_VRING_ADDR")
                       (call vhost SET-VRING-KICK (ec.data.bytes/pack [:u32 q :i32 kick]) "VHOST_SET_VRING_KICK")
                       (call vhost SET-VRING-CALL (ec.data.bytes/pack [:u32 q :i32 callfd]) "VHOST_SET_VRING_CALL")
                       ;; guest writes q to QueueNotify -> kernel signals `kick`
                       (k/call-struct! (:vm vm) KVM-IOEVENTFD
                                       (ec.data.bytes/pack [:u64 q :u64 (+ mmio 0x050) :u32 4 :i32 kick :u32 IOEVENTFD-DATAMATCH :zero 36])
                                       "KVM_IOEVENTFD")
                       [kick callfd])))]
      ;; one irqfd per device line is enough: both rings share the interrupt
      (doseq [[_ callfd] fds]
        (k/call-struct! (:vm vm) KVM-IRQFD (ec.data.bytes/pack [:u32 callfd :u32 gsi :u32 0 :u32 0 :zero 16]) "KVM_IRQFD"))
      (call vhost SET-GUEST-CID (ec.data.bytes/pack [:u64 (:cid dev)]) "VHOST_VSOCK_SET_GUEST_CID")
      (call vhost SET-RUNNING (ec.data.bytes/pack [:i32 1]) "VHOST_VSOCK_SET_RUNNING")
      (assoc-in vm [:devs idx :running] true))))

;; Ring positions vhost has consumed, for a snapshot. Stops the device.
(defn vring-bases [dev]
  (when (:running dev)
    (call (:vhost dev) SET-RUNNING (ec.data.bytes/pack [:i32 0]) "VHOST_VSOCK_SET_RUNNING")
    (vec (for [q [0 1]]
           (ec.data.bytes/u32 (call (:vhost dev) GET-VRING-BASE (ec.data.bytes/pack [:u32 q :u32 0]) "VHOST_GET_VRING_BASE") 4)))))

;; After a restore: tell the guest its transport reset, so it re-reads its CID.
(defn post-reset! [vm idx]
  (let [[vm n] (v/drain vm idx 2
                        (fn [vm descs]
                          (let [d (first descs)]
                            (ec.kvm/mem-write! (:mem vm) (k/gpa->off (:addr d)) (ec.data.bytes/pack [:u32 EVENT-TRANSPORT-RESET]))
                            [vm 4])))]
    (if (pos? n) (v/interrupt! vm idx (:irq! vm)) vm)))

(defn device [cid]
  (let [vhost (ec.kvm/open "/dev/vhost-vsock")]
    (when (< vhost 0) (throw (ex-info "vsock: cannot open /dev/vhost-vsock" {:errno (- vhost)})))
    (call vhost SET-OWNER 0 "VHOST_SET_OWNER")
    (let [hf (host-features vhost)]
      (v/attach
       {:name :vsock :id DEVICE-ID :nqueues 3 :vhost vhost :cid cid :host-features hf
        ;; VERSION_1 only: vhost also offers ACCESS_PLATFORM (IOMMU, needs an
        ;; IOTLB we do not run), LOG_ALL and SEQPACKET.
        :features (bit-and hf v/F-VERSION-1)
        ;; ISR must say "vring" so the guest looks at the rings vhost filled
        :isr-always 1
        :config (fn [dev] (ec.data.bytes/pack [:u64 (:cid dev)]))
        :on-status (fn [vm idx status]
                     (if (and (pos? (bit-and status STATUS-DRIVER-OK))
                              (not (get-in vm [:devs idx :running])))
                       (start! vm idx)
                       vm))
        ;; queues 0/1 go to vhost through ioeventfd; only the event queue lands here
        :notify (fn [vm idx q] vm)}))))
