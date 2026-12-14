;; ecvm/hypervisor/boot.ec — put a vCPU into 64-bit mode at a Linux kernel's entry point.
;;
;; Linux x86 64-bit boot protocol (Documentation/arch/x86/boot.rst): load the
;; vmlinux ELF segments at their physical addresses, build a zero page
;; (struct boot_params) with an E820 map and command line, identity-map the
;; first GiB, then enter startup_64 with %rsi = zero page.
(ns ecvm.hypervisor.boot
  (:require [ecvm.hypervisor.kvm :as k]))

;; Guest physical layout (low memory below 1 MiB, kernel at 16 MiB).
(def GDT-ADDR 0x500)
(def IDT-ADDR 0x520)
(def ZERO-PAGE 0x7000)
(def STACK-TOP 0x8ff0)
(def PML4 0x9000)
(def PDPT 0xa000)
(def PD 0xb000)
(def CMDLINE 0x20000)
(def CMDLINE-MAX 4096)
(def EBDA-START 0x9fc00)
(def HIMEM 0x100000)

;; ── ELF ─────────────────────────────────────────────────────────────────

;; Load PT_LOAD segments straight from the file into guest RAM.
;; Returns the entry point (a physical address for vmlinux).
(defn load-elf! [mem path]
  (let [fd (k/check! (str "open " path) (ec.kvm/open path))
        h (ec.kvm/pread fd 0 64)
        _ (when-not (= (ec.data.bytes/u32 h 0) 0x464c457f) (throw (ex-info (str path " is not ELF") {})))
        [entry phoff] (ec.data.bytes/unpack h 24 [:u64 :u64])
        [phentsize phnum] (ec.data.bytes/unpack h 54 [:u16 :u16])
        phs (ec.kvm/pread fd phoff (* phentsize phnum))]
    (dotimes [i phnum]
      (let [[ptype poff _vaddr paddr filesz memsz] (ec.data.bytes/unpack phs (* i phentsize) [:u32 4 :u64 :u64 :u64 :u64 :u64])]
        (when (= ptype 1)
          (let [n (ec.kvm/mem-pread! mem paddr fd poff filesz)]
            (when-not (= n filesz) (throw (ex-info "short kernel read" {:want filesz :got n}))))
          (when (> memsz filesz)
            (ec.kvm/mem-zero! mem (+ paddr filesz) (- memsz filesz))))))
    (ec.kvm/close fd)
    entry))

;; ── Page tables and GDT ─────────────────────────────────────────────────

(defn write-page-tables! [mem]
  (ec.kvm/mem-put-u64! mem PML4 (bit-or PDPT 3))
  (ec.kvm/mem-put-u64! mem PDPT (bit-or PD 3))
  ;; 512 x 2 MiB pages = identity map of the first GiB.
  (ec.kvm/mem-write! mem PD
                     (ec.data.bytes/from-iolist
                      (map (fn [i] (ec.data.bytes/pack [:u64 (bit-or (bit-shift-left i 21) 0x83)])) (range 512)))))

(defn gdt-entry [flags base limit]
  (bit-or (bit-shift-left (bit-and base 0xff000000) 32)
          (bit-shift-left (bit-and flags 0xf0ff) 40)
          (bit-shift-left (bit-and limit 0xf0000) 32)
          (bit-shift-left (bit-and base 0xffffff) 16)
          (bit-and limit 0xffff)))

(def GDT [(gdt-entry 0 0 0)
          (gdt-entry 0xa09b 0 0xfffff)   ; 0x08 64-bit code
          (gdt-entry 0xc093 0 0xfffff)   ; 0x10 data
          (gdt-entry 0x808b 0 0xfffff)]) ; 0x18 TSS

(defn bits [x shift mask] (bit-and (bit-shift-right x shift) mask))

;; struct kvm_segment (24 bytes) for GDT slot `idx`.
(defn segment [idx]
  (let [e (nth GDT idx)
        g (bits e 55 1)
        limit (bit-or (bits e 0 0xffff) (bit-shift-left (bits e 48 0xf) 16))
        limit (if (= g 1) (bit-or (bit-shift-left limit 12) 0xfff) limit)
        base (bit-or (bits e 16 0xffffff) (bit-shift-left (bits e 56 0xff) 24))]
    (ec.data.bytes/pack [:u64 base :u32 limit :u16 (* idx 8)
                    :u8 (bits e 40 0xf)   ; type
                    :u8 (bits e 47 1)     ; present
                    :u8 (bits e 45 3)     ; dpl
                    :u8 (bits e 54 1)     ; db
                    :u8 (bits e 44 1)     ; s
                    :u8 (bits e 53 1)     ; l
                    :u8 g
                    :u8 (bits e 52 1)     ; avl
                    :u8 0 :u8 0])))       ; unusable, padding

(defn write-gdt! [mem]
  (ec.kvm/mem-write! mem GDT-ADDR (ec.data.bytes/from-iolist (map (fn [e] (ec.data.bytes/pack [:u64 e])) GDT)))
  (ec.kvm/mem-put-u64! mem IDT-ADDR 0))

;; ── vCPU registers ──────────────────────────────────────────────────────

(def CR0-PE 0x1)
(def CR0-PG 0x80000000)
(def CR4-PAE 0x20)
(def EFER-LME 0x100)
(def EFER-LMA 0x400)

(defn setup-sregs! [vcpu]
  (let [s (k/get-struct vcpu k/GET-SREGS k/SZ-SREGS "GET_SREGS")
        code (segment 1)
        data (segment 2)
        tss (segment 3)
        ;; cs ds es fs gs ss tr ldt, 24 bytes each
        s (k/splice s 0 code)
        s (reduce (fn [s off] (k/splice s off data)) s [24 48 72 96 120])
        s (k/splice s 144 tss)
        s (k/splice s 192 (ec.data.bytes/pack [:u64 GDT-ADDR :u16 (dec (* 8 (count GDT))) :zero 6]))
        s (k/splice s 208 (ec.data.bytes/pack [:u64 IDT-ADDR :u16 7 :zero 6]))
        [cr0] (ec.data.bytes/unpack s 224 [:u64])
        [cr4] (ec.data.bytes/unpack s 248 [:u64])
        [efer] (ec.data.bytes/unpack s 264 [:u64])
        s (k/put-u64 s 224 (bit-or cr0 CR0-PE CR0-PG))
        s (k/put-u64 s 240 PML4)
        s (k/put-u64 s 248 (bit-or cr4 CR4-PAE))
        s (k/put-u64 s 264 (bit-or efer EFER-LME EFER-LMA))]
    (k/call-struct! vcpu k/SET-SREGS s "SET_SREGS")))

(defn setup-regs! [vcpu entry]
  ;; rax rbx rcx rdx rsi rdi rsp rbp r8..r15 rip rflags
  (k/call-struct! vcpu k/SET-REGS
                  (ec.data.bytes/pack [:u64 0 :u64 0 :u64 0 :u64 0
                                  :u64 ZERO-PAGE :u64 0 :u64 STACK-TOP :u64 STACK-TOP
                                  :zero 64
                                  :u64 entry :u64 2])
                  "SET_REGS"))

(defn setup-fpu! [vcpu]
  (k/call-struct! vcpu k/SET-FPU
                  (ec.data.bytes/pack [:zero 128 :u16 0x37f :zero 278 :u32 0x1f80 :pad-to k/SZ-FPU])
                  "SET_FPU"))

(defn setup-msrs! [vcpu]
  ;; IA32_MISC_ENABLE.fast-strings; SYSENTER/STAR/LSTAR... start at zero.
  (let [msrs [[0x174 0] [0x175 0] [0x176 0] [0xc0000081 0] [0xc0000082 0]
              [0xc0000083 0] [0xc0000084 0] [0xc0000102 0] [0x10 0] [0x1a0 1]]
        b (ec.data.bytes/pack (into [:u32 (count msrs) :u32 0]
                               (mapcat (fn [[i v]] [:u32 i :u32 0 :u64 v]) msrs)))
        [r _] (ec.kvm/ioctl vcpu k/SET-MSRS b)]
    (when-not (= r (count msrs)) (throw (ex-info "SET_MSRS incomplete" {:set r})))))

;; LINT0 = ExtINT (legacy PIC through the LAPIC), LINT1 = NMI.
(defn setup-lapic! [vcpu]
  (let [l (k/get-struct vcpu k/GET-LAPIC k/SZ-LAPIC "GET_LAPIC")
        lint0 (ec.data.bytes/u32 l 0x350)
        lint1 (ec.data.bytes/u32 l 0x360)
        l (k/put-u32 l 0x350 (bit-or (bit-and lint0 (bit-not 0x700)) (bit-shift-left 7 8)))
        l (k/put-u32 l 0x360 (bit-or (bit-and lint1 (bit-not 0x700)) (bit-shift-left 4 8)))]
    (k/call-struct! vcpu k/SET-LAPIC l "SET_LAPIC")))

(def CPUID-ENTRY 40)
(def CPUID-MAX 128)

;; Pass through what KVM supports, pinning the APIC id to the vCPU index
;; and setting the hypervisor bit.
(defn setup-cpuid! [kvm vcpu idx]
  (let [b (k/call-struct! kvm k/GET-SUPPORTED-CPUID
                          (ec.data.bytes/pack [:u32 CPUID-MAX :u32 0 :zero (* CPUID-MAX CPUID-ENTRY)])
                          "GET_SUPPORTED_CPUID")
        n (ec.data.bytes/u32 b 0)
        entries (map (fn [i]
                       (let [off (+ 8 (* i CPUID-ENTRY))
                             [f index flags eax ebx ecx edx] (ec.data.bytes/unpack b off [:u32 :u32 :u32 :u32 :u32 :u32 :u32])
                             [ebx ecx] (if (= f 1)
                                         [(bit-or (bit-and ebx 0x00ffffff) (bit-shift-left idx 24))
                                          (bit-or ecx (bit-shift-left 1 31))]
                                         [ebx ecx])]
                         (ec.data.bytes/pack [:u32 f :u32 index :u32 flags :u32 eax :u32 ebx :u32 ecx :u32 edx :zero 12])))
                     (range n))]
    (k/call-struct! vcpu k/SET-CPUID2
                    (ec.data.bytes/from-iolist (cons (ec.data.bytes/pack [:u32 n :u32 0]) entries))
                    "SET_CPUID2")))

;; ── Zero page ───────────────────────────────────────────────────────────

(defn write-zero-page! [mem mem-size cmdline initrd]
  (let [cmd (ec.data.bytes/pack [:bytes cmdline :u8 0])
        e820 [[0 EBDA-START 1] [HIMEM (- mem-size HIMEM) 1]]]
    (when (> (ec.data.bytes/size cmd) CMDLINE-MAX) (throw (ex-info "kernel command line too long" {})))
    (ec.kvm/mem-write! mem CMDLINE cmd)
    (ec.kvm/mem-zero! mem ZERO-PAGE 4096)
    (ec.kvm/mem-put-u8! mem (+ ZERO-PAGE 0x1e8) (count e820))
    (ec.kvm/mem-put-u16! mem (+ ZERO-PAGE 0x1fe) 0xaa55)          ; boot_flag
    (ec.kvm/mem-put-u32! mem (+ ZERO-PAGE 0x202) 0x53726448)      ; "HdrS"
    (ec.kvm/mem-put-u8! mem (+ ZERO-PAGE 0x210) 0xff)             ; type_of_loader
    (ec.kvm/mem-put-u8! mem (+ ZERO-PAGE 0x211) 0x01)             ; loadflags: LOADED_HIGH
    (ec.kvm/mem-put-u32! mem (+ ZERO-PAGE 0x228) CMDLINE)         ; cmd_line_ptr
    (ec.kvm/mem-put-u32! mem (+ ZERO-PAGE 0x230) 0x1000000)       ; kernel_alignment
    (ec.kvm/mem-put-u32! mem (+ ZERO-PAGE 0x238) (dec (ec.data.bytes/size cmd))) ; cmdline_size
    (when initrd
      (ec.kvm/mem-put-u32! mem (+ ZERO-PAGE 0x218) (:addr initrd))
      (ec.kvm/mem-put-u32! mem (+ ZERO-PAGE 0x21c) (:size initrd)))
    (dotimes [i (count e820)]
      (let [[addr size type] (nth e820 i)]
        (ec.kvm/mem-write! mem (+ ZERO-PAGE 0x2d0 (* i 20)) (ec.data.bytes/pack [:u64 addr :u64 size :u32 type]))))))

;; Place an initramfs at the top of RAM, page aligned.
(defn load-initrd! [mem mem-size bytes]
  (let [size (ec.data.bytes/size bytes)
        addr (bit-and (- mem-size size) (bit-not 0xfff))]
    (ec.kvm/mem-write! mem addr bytes)
    {:addr addr :size size}))
