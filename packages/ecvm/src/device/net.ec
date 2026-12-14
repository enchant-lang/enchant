;; ecvm/device/net.ec — virtio-net (v1.0+) backed by a Linux TAP device.
;;
;; Attaches to an existing or newly created TAP interface via /dev/net/tun
;; (supporting both single-queue and multi_queue / vnet_hdr TAPs, including
;; rootless user+net namespaces). Queue 0 is RX (TAP -> guest), queue 1 is
;; TX (guest -> TAP).
(ns ecvm.device.net
  (:require [clojure.string :as str]
            [ecvm.hypervisor.kvm :as k]
            [ecvm.device.virtio :as v]))

(def DEVICE-ID 1)
(def VNET-HDR-LEN 12) ; struct virtio_net_hdr_v1

;; Virtio-net feature & status bits
(def NET-F-MAC (bit-shift-left 1 5))
(def NET-F-STATUS (bit-shift-left 1 16))
(def NET-S-LINK-UP 1)

;; Linux TUN/TAP ioctls (_IOW('T', nr, 4))
(def TUNSETIFF 0x400454ca)
(def TUNSETOFFLOAD 0x400454d0)
(def TUNSETVNETHDRSZ 0x400454d8)

(def IFF-TAP 0x0002)
(def IFF-MULTI-QUEUE 0x0100)
(def IFF-NO-PI 0x1000)
(def IFF-VNET-HDR 0x4000)

(def DEFAULT-MAC [0x02 0x00 0x0a 0x64 0x00 0x02])

(defn parse-mac [mac]
  (cond
    (nil? mac) DEFAULT-MAC
    (vector? mac)
    (do (when-not (= 6 (count mac))
          (throw (ex-info "virtio-net: MAC vector must have 6 bytes" {:mac mac})))
        (mapv (fn [b] (bit-and b 0xff)) mac))
    (string? mac)
    (let [parts (str/split (str/trim mac) #":")]
      (when-not (and (= 6 (count parts))
                     (every? (fn [p] (re-matches #"[0-9a-fA-F]{2}" p)) parts))
        (throw (ex-info (str "virtio-net: invalid MAC address " mac) {:mac mac})))
      (mapv (fn [p] (read-string (str "0x" p))) parts))
    :else (throw (ex-info "virtio-net: invalid MAC" {:mac mac}))))

(defn format-mac [bytes]
  (str/join ":" (map (fn [b] (format "%02x" (bit-and b 0xff))) bytes)))

(defn- pack-ifreq [ifname flags]
  (let [name-str (or ifname "")
        name-bytes (ec.data.bytes/pack [:bytes name-str])
        n (min 15 (ec.data.bytes/size name-bytes))
        padded (ec.data.bytes/from-iolist [(ec.data.bytes/part name-bytes 0 n)
                                           (ec.data.bytes/pack [:zero (- 16 n)])])]
    (ec.data.bytes/from-iolist [padded (ec.data.bytes/pack [:u16 flags :zero 22])])))

(defn- extract-ifname [ifreq]
  (let [raw (ec.data.bytes/part ifreq 0 16)
        bs (ec.data.bytes/to-list raw)
        cut (take-while pos? bs)]
    (ec.data.bytes/to-string (ec.data.bytes/pack (vec (mapcat (fn [b] [:u8 b]) cut))))))

;; Open /dev/net/tun and attach/create TAP `ifname`.
;; Probes vnet_hdr + single/multi_queue flags automatically so pre-created
;; TAPs (e.g. `ip tuntap add dev vmtap0 mode tap multi_queue vnet_hdr`) work
;; seamlessly alongside freshly created TAP interfaces.
(defn open-tap! [ifname]
  (let [fd (ec.kvm/open "/dev/net/tun")]
    (when (< fd 0)
      (throw (ex-info (str "virtio-net: cannot open /dev/net/tun (errno " (- fd) ")") {:errno (- fd)})))
    (let [attempts [[(bit-or IFF-TAP IFF-NO-PI IFF-VNET-HDR) true]
                    [(bit-or IFF-TAP IFF-NO-PI IFF-VNET-HDR IFF-MULTI-QUEUE) true]
                    [(bit-or IFF-TAP IFF-NO-PI) false]
                    [(bit-or IFF-TAP IFF-NO-PI IFF-MULTI-QUEUE) false]]
          res (loop [xs attempts last-err nil]
                (if (empty? xs)
                  {:err last-err}
                  (let [[flags vnet?] (first xs)
                        [r out] (ec.kvm/ioctl fd TUNSETIFF (pack-ifreq ifname flags))]
                    (if (>= r 0)
                      {:fd fd :ifname (extract-ifname out) :vnet-hdr? vnet? :flags flags}
                      (recur (rest xs) (- r))))))]
      (if (:err res)
        (do (ec.kvm/close fd)
            (throw (ex-info (str "virtio-net: TUNSETIFF " ifname " failed (errno " (:err res) ")")
                            {:ifname ifname :errno (:err res)})))
        (do
          (when (:vnet-hdr? res)
            (ec.kvm/ioctl fd TUNSETVNETHDRSZ (ec.data.bytes/pack [:i32 VNET-HDR-LEN]))
            (ec.kvm/ioctl fd TUNSETOFFLOAD 0))
          (ec.kvm/set-nonblock! fd)
          res)))))

;; ── RX / TX Virtqueue Dataplane ─────────────────────────────────────────

(defn- write-chain! [mem descs pkt]
  (let [total (ec.data.bytes/size pkt)]
    (loop [ds descs off 0]
      (if (or (empty? ds) (>= off total))
        off
        (let [d (first ds)
              writable? (pos? (bit-and (:flags d) v/DESC-F-WRITE))]
          (if-not writable?
            (recur (rest ds) off)
            (let [k (min (:len d) (- total off))]
              (ec.kvm/mem-write! mem (k/gpa->off (:addr d)) (ec.data.bytes/part pkt off k))
              (recur (rest ds) (+ off k)))))))))

(defn- normalize-rx-packet [raw vnet-hdr?]
  (if vnet-hdr?
    ;; Without MRG_RXBUF, virtio_net_hdr_v1.num_buffers (bytes 10..12) must be 0.
    (if (>= (ec.data.bytes/size raw) VNET-HDR-LEN)
      (k/put-u16 raw 10 0)
      raw)
    (ec.data.bytes/from-iolist [(ec.data.bytes/pack [:zero VNET-HDR-LEN]) raw])))

;; Drain available frames from the TAP fd into guest RX queue (queue 0).
;; Bounded to 64 frames per kick so RX traffic cannot starve the vCPU loop.
(defn pump-rx! [vm idx]
  (let [dev (get-in vm [:devs idx])
        fd (:fd dev)
        vnet-hdr? (:vnet-hdr? dev)
        mem (:mem vm)]
    (loop [vm vm n 0]
      (let [q (get-in vm [:devs idx :t :queues 0])]
        (if (or (>= n 64) (not= 1 (:ready q)) (= (:last-avail q) (v/avail-idx mem q)))
          (if (pos? n) (v/interrupt! vm idx (:irq! vm)) vm)
          (let [raw (ec.kvm/read-nb fd 65562)]
            (if (or (= raw :eof) (zero? (ec.data.bytes/size raw)))
              (if (pos? n) (v/interrupt! vm idx (:irq! vm)) vm)
              (let [pkt (normalize-rx-packet raw vnet-hdr?)
                    head (v/avail-head mem q (:last-avail q))
                    descs (v/chain mem q head)
                    written (write-chain! mem descs pkt)]
                (v/push-used! mem q head written)
                (recur (assoc-in vm [:devs idx :t :queues 0 :last-avail]
                                 (bit-and (inc (:last-avail q)) 0xffff))
                       (inc n))))))))))

(defn- tx-handle [vm idx descs]
  (let [dev (get-in vm [:devs idx])
        mem (:mem vm)
        pkt (ec.data.bytes/from-iolist
             (keep (fn [d]
                     (when (zero? (bit-and (:flags d) v/DESC-F-WRITE))
                       (ec.kvm/mem-read mem (k/gpa->off (:addr d)) (:len d))))
                   descs))
        sz (ec.data.bytes/size pkt)]
    (when (>= sz VNET-HDR-LEN)
      (let [wire (if (:vnet-hdr? dev)
                   pkt
                   (ec.data.bytes/part pkt VNET-HDR-LEN (- sz VNET-HDR-LEN)))]
        (when (pos? (ec.data.bytes/size wire))
          (ec.kvm/write-nb (:fd dev) wire))))
    [vm 0]))

;; Build a virtio-net device around an already-opened fd (TAP or test socket).
(defn device-from-fd [fd & [{:keys [mac ifname vnet-hdr?]}]]
  (let [mac-bytes (parse-mac mac)]
    (v/attach
     {:name :net :id DEVICE-ID :nqueues 2 :fd fd
      :ifname (or ifname "tap0") :vnet-hdr? (boolean vnet-hdr?)
      :mac mac-bytes :mac-str (format-mac mac-bytes)
      :features (bit-or v/F-VERSION-1 NET-F-MAC NET-F-STATUS)
      :config (fn [dev]
                (ec.data.bytes/pack
                 (into (vec (mapcat (fn [b] [:u8 b]) (:mac dev)))
                       [:u16 NET-S-LINK-UP])))
      :notify (fn [vm idx q]
                (if (= q 0)
                  (pump-rx! vm idx)
                  (let [[vm n] (v/drain vm idx 1 (fn [vm descs] (tx-handle vm idx descs)))]
                    (if (pos? n) (v/interrupt! vm idx (:irq! vm)) vm))))})))

;; Open TAP interface `ifname` and return a ready virtio-net device map.
(defn device [ifname & [opts]]
  (let [{:keys [fd ifname vnet-hdr?]} (open-tap! ifname)]
    (device-from-fd fd (assoc (or opts {}) :ifname ifname :vnet-hdr? vnet-hdr?))))
