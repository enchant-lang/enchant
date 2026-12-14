;; virtio-net dataplane, SMP MPTable & >4GiB memory layout tests (no KVM required).
(ns ecvm.net-test
  (:require [ecvm.hypervisor.kvm :as k]
            [ecvm.hypervisor.boot :as boot]
            [ecvm.device.virtio :as v]
            [ecvm.device.net :as net]))

(defn test-mac-and-config []
  (assert (= [0x02 0x00 0x0a 0x64 0x00 0x02] (net/parse-mac "02:00:0a:64:00:02")))
  (assert (= "02:00:0a:64:00:02" (net/format-mac [0x02 0x00 0x0a 0x64 0x00 0x02])))
  (assert (try (net/parse-mac "02:00:zz:64:00:02") false (catch _ true)) "Invalid hex octet must throw")
  (assert (try (net/parse-mac "(+ 1 2):00:00:00:00:01") false (catch _ true)) "Non-hex input must throw")
  (let [d (net/device-from-fd -1 {:mac "02:aa:bb:cc:dd:ee"})
        cfg ((:config d) d)]
    (assert (= 1 (:id d)))
    (assert (= 2 (:nqueues d)))
    (assert (= 8 (ec.data.bytes/size cfg)))
    (assert (= 0x02 (ec.data.bytes/u8 cfg 0)))
    (assert (= 0xee (ec.data.bytes/u8 cfg 5)))
    (assert (= net/NET-S-LINK-UP (ec.data.bytes/u16 cfg 6)))))

(defn test-virtio-net-tx-rx []
  ;; Use a real TCP loopback pair as a mock TAP stream to verify both TX and RX queues.
  (let [lfd (ec.tcp/listen "127.0.0.1" 0)
        ;; Find assigned port via a quick echo pair using unix socketpair / pipe?
        ;; Even simpler: test via unix domain socket!
        sock-path (str "/tmp/ecvm-net-test-" (ec.sys/pid) ".sock")
        _ (ec.unix/close lfd)
        ul (ec.unix/listen sock-path)
        c1 (ec.unix/connect sock-path)
        c2 (do (ec.os/poll [ul] 1000) (ec.unix/accept ul))
        _ (ec.kvm/set-nonblock! c1)
        _ (ec.kvm/set-nonblock! c2)
        mem (ec.kvm/mem-new (* 128 1024))
        irqs (atom 0)
        ndev (net/device-from-fd c1 {:mac "02:00:0a:64:00:02" :vnet-hdr? false})
        ;; Set up queue 0 (RX) and queue 1 (TX) in guest RAM
        rx-desc 0x1000 rx-avail 0x2000 rx-used 0x3000 rx-buf 0x4000
        tx-desc 0x8000 tx-avail 0x9000 tx-used 0xa000 tx-buf 0xb000
        vm (-> {:mem mem :mem-size (* 128 1024) :devs [ndev] :irq! (fn [_] (swap! irqs inc))}
               (assoc-in [:devs 0 :t :queues 0] {:num 16 :ready 1 :desc rx-desc :avail rx-avail :used rx-used :last-avail 0})
               (assoc-in [:devs 0 :t :queues 1] {:num 16 :ready 1 :desc tx-desc :avail tx-avail :used tx-used :last-avail 0}))]
    (try
      ;; 1. Guest TX: 12-byte virtio_net_hdr_v1 + Ethernet payload
      (let [frame (ec.data.bytes/pack [:bytes "ETH-FRAME-TX-PAYLOAD-1234"])
            tx-pkt (ec.data.bytes/from-iolist [(ec.data.bytes/pack [:zero 12]) frame])]
        (ec.kvm/mem-write! mem tx-buf tx-pkt)
        (ec.kvm/mem-write! mem tx-desc (ec.data.bytes/pack [:u64 tx-buf :u32 (ec.data.bytes/size tx-pkt) :u16 0 :u16 0]))
        (ec.kvm/mem-put-u16! mem (+ tx-avail 4) 0)
        (ec.kvm/mem-put-u16! mem (+ tx-avail 2) 1)
        (let [vm ((:notify (get-in vm [:devs 0])) vm 0 1)]
          (ec.os/poll [c2] 1000)
          (let [got (ec.kvm/read-nb c2 4096)]
            (assert (= "ETH-FRAME-TX-PAYLOAD-1234" (ec.data.bytes/to-string got))
                    (str "TX frame mismatch: " (ec.data.bytes/to-string got))))
          (assert (= 1 (ec.kvm/mem-u16 mem (+ tx-used 2))) "TX used ring should advance")
          ;; 2. Host RX -> Guest RX queue (queue 0)
          (ec.kvm/mem-write! mem rx-desc (ec.data.bytes/pack [:u64 rx-buf :u32 2048 :u16 v/DESC-F-WRITE :u16 0]))
          (ec.kvm/mem-put-u16! mem (+ rx-avail 4) 0)
          (ec.kvm/mem-put-u16! mem (+ rx-avail 2) 1)
          (ec.kvm/write c2 (ec.data.bytes/pack [:bytes "ETH-FRAME-RX-HOST-TO-GUEST"]))
          (ec.os/poll [c1] 1000)
          (let [_vm (net/pump-rx! vm 0)
                used-idx (ec.kvm/mem-u16 mem (+ rx-used 2))
                used-len (ec.kvm/mem-u32 mem (+ rx-used 8))
                rx-data (ec.kvm/mem-read mem (+ rx-buf 12) (- used-len 12))]
            (assert (= 1 used-idx) "RX used ring should advance")
            (assert (= (+ 12 26) used-len) (str "Expected 12+26 bytes, got " used-len))
            (assert (= "ETH-FRAME-RX-HOST-TO-GUEST" (ec.data.bytes/to-string rx-data)))
            (assert (>= @irqs 2)))))
      (finally
        (ec.kvm/close c1)
        (ec.kvm/close c2)
        (ec.unix/close ul)
        (ec.kvm/mem-free mem)))))

(defn test-mptable-and-highmem-layout []
  (let [mem (ec.kvm/mem-new (* 2 1024 1024))]
    (try
      (doseq [ncpus [1 4 8 16]]
        (let [r (boot/write-mptable! mem ncpus)
              mpf (ec.kvm/mem-read mem boot/MPTABLE-ADDR 16)
              mpc-addr (ec.data.bytes/u32 mpf 4)
              mpc-len (ec.kvm/mem-u16 mem (+ mpc-addr 4))
              mpc (ec.kvm/mem-read mem mpc-addr mpc-len)]
          (assert (= "_MP_" (ec.data.bytes/to-string (ec.data.bytes/part mpf 0 4))))
          (assert (= 0 (mod (reduce + 0 (ec.data.bytes/to-list mpf)) 256)) "MPF checksum must be 0")
          (assert (= "PCMP" (ec.data.bytes/to-string (ec.data.bytes/part mpc 0 4))))
          (assert (= 0 (mod (reduce + 0 (ec.data.bytes/to-list mpc)) 256)) "MPC checksum must be 0")
          (assert (= (+ ncpus 28) (:entries r)))))
      ;; Verify 2-slot memory layout & GPA translation for 8 GiB VM (skips MMIO gap 3.25-4 GiB)
      (let [gb8 (* 8 1024 1024 1024)
            slots (k/mem-slots gb8)]
        (assert (= 2 (count slots)))
        (assert (= [0 k/MMIO-GAP-START 0] (first slots)))
        (assert (= [k/MMIO-GAP-END (- gb8 k/MMIO-GAP-START) k/MMIO-GAP-START] (second slots)))
        (assert (= 0x1000 (k/gpa->off 0x1000)))
        (assert (= k/MMIO-GAP-START (k/gpa->off k/MMIO-GAP-END))))
      (finally
        (ec.kvm/mem-free mem)))))

(test-mac-and-config)
(test-virtio-net-tx-rx)
(test-mptable-and-highmem-layout)
(println "ECVM virtio-net & SMP layout tests passed")
