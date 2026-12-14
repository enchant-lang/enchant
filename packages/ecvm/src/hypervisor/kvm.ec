;; ecvm/hypervisor/kvm.ec — KVM ioctls as Enchant data.
;;
;; Request numbers are derived from Linux's _IOC encoding instead of being
;; copied as magic constants: (ioc dir nr size).
(ns ecvm.hypervisor.kvm)

(def IOC-NONE 0)
(def IOC-WRITE 1)
(def IOC-READ 2)

(defn ioc [dir nr size]
  (bit-or (bit-shift-left dir 30) (bit-shift-left size 16) (bit-shift-left 0xAE 8) nr))

(defn io   [nr] (ioc IOC-NONE nr 0))
(defn iow  [nr size] (ioc IOC-WRITE nr size))
(defn ior  [nr size] (ioc IOC-READ nr size))
(defn iowr [nr size] (ioc (bit-or IOC-READ IOC-WRITE) nr size))

;; struct sizes (x86_64)
(def SZ-REGS 144)
(def SZ-SREGS 312)
(def SZ-FPU 416)
(def SZ-LAPIC 1024)
(def SZ-XSAVE 4096)
(def SZ-XCRS 392)
(def SZ-EVENTS 64)
(def SZ-MPSTATE 4)
(def SZ-IRQCHIP 520)
(def SZ-PIT2 112)
(def SZ-CLOCK 48)
(def SZ-DEBUGREGS 128)

(def GET-API-VERSION (io 0x00))
(def CREATE-VM (io 0x01))
(def GET-MSR-INDEX-LIST (iowr 0x02 4))
(def GET-VCPU-MMAP-SIZE (io 0x04))
(def GET-SUPPORTED-CPUID (iowr 0x05 8))
(def CREATE-VCPU (io 0x41))
(def SET-USER-MEMORY-REGION (iow 0x46 32))
(def SET-TSS-ADDR (io 0x47))
(def SET-IDENTITY-MAP-ADDR (iow 0x48 8))
(def CREATE-IRQCHIP (io 0x60))
(def IRQ-LINE (iow 0x61 8))
(def GET-IRQCHIP (iowr 0x62 SZ-IRQCHIP))
(def SET-IRQCHIP (ior 0x63 SZ-IRQCHIP))
(def CREATE-PIT2 (iow 0x77 64))
(def SET-CLOCK (iow 0x7b SZ-CLOCK))
(def GET-CLOCK (ior 0x7c SZ-CLOCK))
(def RUN (io 0x80))
(def GET-REGS (ior 0x81 SZ-REGS))
(def SET-REGS (iow 0x82 SZ-REGS))
(def GET-SREGS (ior 0x83 SZ-SREGS))
(def SET-SREGS (iow 0x84 SZ-SREGS))
(def GET-MSRS (iowr 0x88 8))
(def SET-MSRS (iow 0x89 8))
(def GET-FPU (ior 0x8c SZ-FPU))
(def SET-FPU (iow 0x8d SZ-FPU))
(def GET-LAPIC (ior 0x8e SZ-LAPIC))
(def SET-LAPIC (iow 0x8f SZ-LAPIC))
(def SET-CPUID2 (iow 0x90 8))
(def GET-MP-STATE (ior 0x98 SZ-MPSTATE))
(def SET-MP-STATE (iow 0x99 SZ-MPSTATE))
(def GET-PIT2 (ior 0x9f SZ-PIT2))
(def SET-PIT2 (iow 0xa0 SZ-PIT2))
(def GET-VCPU-EVENTS (ior 0x9f SZ-EVENTS))
(def SET-VCPU-EVENTS (iow 0xa0 SZ-EVENTS))
(def GET-DEBUGREGS (ior 0xa1 SZ-DEBUGREGS))
(def SET-DEBUGREGS (iow 0xa2 SZ-DEBUGREGS))
(def GET-XSAVE (ior 0xa4 SZ-XSAVE))
(def SET-XSAVE (iow 0xa5 SZ-XSAVE))
(def GET-XCRS (ior 0xa6 SZ-XCRS))
(def SET-XCRS (iow 0xa7 SZ-XCRS))
(def KVMCLOCK-CTRL (io 0xad))

;; exit reasons
(def EXIT-IO 2)
(def EXIT-HLT 5)
(def EXIT-MMIO 6)
(def EXIT-SHUTDOWN 8)
(def EXIT-FAIL-ENTRY 9)
(def EXIT-INTR 10)
(def EXIT-INTERNAL-ERROR 17)
(def EXIT-SYSTEM-EVENT 24)

(def EINTR 4)
(def EAGAIN 11)

;; Guest physical memory gap reserved for virtio-mmio, IOAPIC and LAPIC.
;; RAM above 3.25 GiB is mapped starting at 4 GiB (slot 1).
(def MMIO-GAP-START 0xd0000000)
(def MMIO-GAP-END   0x100000000)
(def ^:private MMIO-GAP-SIZE  (- MMIO-GAP-END MMIO-GAP-START))

(defn gpa->off [gpa]
  (if (>= gpa MMIO-GAP-END)
    (- gpa MMIO-GAP-SIZE)
    gpa))

;; Return [[guest-phys-addr size mem-offset] ...] for a RAM buffer of `mem-size`.
(defn mem-slots [mem-size]
  (if (<= mem-size MMIO-GAP-START)
    [[0 mem-size 0]]
    [[0 MMIO-GAP-START 0]
     [MMIO-GAP-END (- mem-size MMIO-GAP-START) MMIO-GAP-START]]))

(defn check! [what r]
  (when (and (number? r) (< r 0))
    (throw (ex-info (str what " failed: errno " (- r)) {:what what :errno (- r)})))
  r)

(defn call! [fd req arg what]
  (check! what (ec.kvm/ioctl fd req arg)))

;; ioctl with a struct: returns the struct bytes after the call.
(defn call-struct! [fd req bytes what]
  (let [[r out] (ec.kvm/ioctl fd req bytes)]
    (check! what r)
    out))

(defn get-struct [fd req size what]
  (call-struct! fd req (ec.data.bytes/pack [:zero size]) what))

;; Replace bytes [off, off+len(new)) of b.
(defn splice [b off new]
  (ec.data.bytes/from-iolist [(ec.data.bytes/part b 0 off)
                         new
                         (ec.data.bytes/part b (+ off (ec.data.bytes/size new)) (- (ec.data.bytes/size b) off (ec.data.bytes/size new)))]))

(defn put-u64 [b off x] (splice b off (ec.data.bytes/pack [:u64 x])))
(defn put-u32 [b off x] (splice b off (ec.data.bytes/pack [:u32 x])))
(defn put-u16 [b off x] (splice b off (ec.data.bytes/pack [:u16 x])))
