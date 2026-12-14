;; ecvm.ec — Enchant-native hypervisor (KVM).
;;
;;   enchant-native run packages/ecvm/src/ecvm.ec boot :kernel vmlinux :busybox busybox [:mem 256]
;;
;; Rust provides only ec.kvm/* (ioctl, bounds-checked memory regions, file
;; I/O). Everything else is here: VM layout, x86 boot state, the vCPU exit
;; loop, devices, snapshots and timing.
(ns ecvm
  (:require [clojure.string :as str]
            [ecvm.hypervisor.kvm :as k]
            [ecvm.hypervisor.boot :as boot]
            [ecvm.guest.cpio :as cpio]
            [ecvm.device.serial :as uart]
            [ecvm.device.virtio :as virtio]
            [ecvm.device.peripherals :as dev]
            [ecvm.hypervisor.snapshot :as snap]
            [ecvm.guest.erofs :as erofs]
            [ecvm.hypervisor.jail :as jail]
            [ecvm.device.vsock :as vsock]
            [ecvm.device.virtio :as v]))

(def MiB (* 1024 1024))
(def TSS-ADDR 0xfffbd000)
(def IDENTITY-MAP-ADDR 0xfffbc000)

(defn now-us [] (quot (ec.kvm/mono-ns) 1000))

(defn mark [vm label]
  (update vm :marks conj [label (now-us)]))

;; Events for a controller: ASCII GS + EDN + newline on stdout, interleaved
;; with the guest's console output.
(defn emit! [m]
  (ec.kvm/write 1 (ec.data.bytes/pack [:u8 29 :bytes (pr-str m) :u8 10])))

(defn since-start-ms [vm]
  (/ (- (now-us) (second (first (:marks vm)))) 1000.0))

;; ── VM creation ─────────────────────────────────────────────────────────

(defn create-vm [{:keys [mem-mib] :or {mem-mib 256}}]
  (let [t0 (now-us)
        kvm (k/check! "open /dev/kvm" (ec.kvm/open "/dev/kvm"))
        _ (when-not (= 12 (ec.kvm/ioctl kvm k/GET-API-VERSION 0)) (throw (ex-info "KVM API is not 12" {})))
        vmfd (k/call! kvm k/CREATE-VM 0 "KVM_CREATE_VM")
        _ (k/call! vmfd k/SET-TSS-ADDR TSS-ADDR "KVM_SET_TSS_ADDR")
        _ (k/call-struct! vmfd k/SET-IDENTITY-MAP-ADDR (ec.data.bytes/pack [:u64 IDENTITY-MAP-ADDR]) "SET_IDENTITY_MAP_ADDR")
        _ (k/call! vmfd k/CREATE-IRQCHIP 0 "KVM_CREATE_IRQCHIP")
        _ (k/call-struct! vmfd k/CREATE-PIT2 (ec.data.bytes/pack [:u32 0 :zero 60]) "KVM_CREATE_PIT2")
        size (* mem-mib MiB)]
    {:kvm kvm :vm vmfd :mem-size size :marks [[:start t0]]}))

(defn attach-memory! [vm mem]
  (k/call-struct! (:vm vm) k/SET-USER-MEMORY-REGION
                  (ec.data.bytes/pack [:u32 0 :u32 0 :u64 0 :u64 (:mem-size vm) :u64 (ec.kvm/mem-addr mem)])
                  "SET_USER_MEMORY_REGION")
  (assoc vm :mem mem))

(defn create-vcpu! [vm]
  (let [vcpu (k/call! (:vm vm) k/CREATE-VCPU 0 "KVM_CREATE_VCPU")
        size (ec.kvm/ioctl (:kvm vm) k/GET-VCPU-MMAP-SIZE 0)
        run (ec.kvm/mem-mmap vcpu size)]
    (assoc vm :vcpu vcpu :run run)))

(defn irq! [vm line level]
  (k/call-struct! (:vm vm) k/IRQ-LINE (ec.data.bytes/pack [:u32 line :u32 level]) "KVM_IRQ_LINE"))

(defn pulse-irq! [vm line]
  (irq! vm line 1)
  (irq! vm line 0))

;; ── Exit loop ───────────────────────────────────────────────────────────
;;
;; kvm_run: exit_reason @8; io {direction@32 size@33 port@34 count@36
;; data_offset@40}; mmio {phys_addr@32 data@40 len@48 is_write@52}.

(defn console-flush! [vm]
  (let [[u out] (uart/drain-out (:uart vm))]
    (when (seq out)
      (when (:echo vm) (ec.kvm/write 1 (ec.data.bytes/pack (vec (mapcat (fn [b] [:u8 b]) out))))))
    (assoc vm :uart u :console (into (:console vm []) out))))

(defn watch-marker [vm]
  (let [{:keys [marker console marker-seen]} vm]
    (if (and marker (not marker-seen) (>= (count console) (count marker)))
      (let [tail (ec.data.bytes/to-string (ec.data.bytes/pack (vec (mapcat (fn [b] [:u8 b]) (take-last (+ (count marker) 64) console)))))]
        (if (str/includes? tail marker)
          (-> vm (assoc :marker-seen true) (mark :ready))
          vm))
      vm)))

(defn handle-io [vm]
  (let [run (:run vm)
        dir (ec.kvm/mem-u8 run 32)
        size (ec.kvm/mem-u8 run 33)
        port (ec.kvm/mem-u16 run 34)
        cnt (ec.kvm/mem-u32 run 36)
        doff (ec.kvm/mem-u64 run 40)]
    (cond
      (and (>= port uart/BASE) (< port (+ uart/BASE 8)))
      (let [off (- port uart/BASE)]
        (if (= dir 1)
          (let [vm (reduce (fn [vm i]
                             (let [[u irq] (uart/uart-write (:uart vm) off (ec.kvm/mem-u8 run (+ doff (* i size))))]
                               (when irq (pulse-irq! vm uart/IRQ))
                               (assoc vm :uart u)))
                           vm (range cnt))]
            (if (= off 0) (watch-marker (console-flush! vm)) vm))
          (reduce (fn [vm i]
                    (let [[u b irq] (uart/uart-read (:uart vm) off)]
                      (ec.kvm/mem-put-u8! run (+ doff (* i size)) b)
                      (when irq (pulse-irq! vm uart/IRQ))
                      (assoc vm :uart u)))
                  vm (range cnt))))

      ;; i8042 reset line: the guest asked to reboot.
      (and (= port 0x64) (= dir 1) (= (ec.kvm/mem-u8 run doff) 0xfe))
      (assoc vm :stop :reset)

      ;; Everything else: writes are ignored, reads see an empty bus.
      (= dir 0)
      (do (ec.kvm/mem-write! run doff (ec.data.bytes/pack (vec (mapcat (fn [_] [:u8 0xff]) (range (* size cnt))))))
          vm)

      :else vm)))

(defn handle-mmio [vm]
  (let [run (:run vm)
        addr (ec.kvm/mem-u64 run 32)
        len (ec.kvm/mem-u32 run 48)
        write? (= 1 (ec.kvm/mem-u8 run 52))
        handler (some (fn [d] (when (and (>= addr (:base d)) (< addr (+ (:base d) (:size d)))) d)) (:mmio vm))]
    (if handler
      (if write?
        ((:write handler) vm (- addr (:base handler)) (ec.kvm/mem-read run 40 len))
        (let [[vm data] ((:read handler) vm (- addr (:base handler)) len)]
          (ec.kvm/mem-write! run 40 data)
          vm))
      (do (when-not write? (ec.kvm/mem-zero! run 40 8)) vm))))

(defn exit-name [r]
  (get {2 :io 5 :hlt 6 :mmio 8 :shutdown 9 :fail-entry 17 :internal-error 24 :system-event} r r))

(defn run-loop [vm]
  (loop [vm (assoc vm :exits (:exits vm 0))]
    (cond
      (:stop vm) vm
      (:want-snapshot vm) (recur (take-snapshot vm))
      :else
      (let [r (ec.kvm/ioctl (:vcpu vm) k/RUN 0)]
        (if (< r 0)
          (if (or (= r (- k/EINTR)) (= r (- k/EAGAIN)))
            (recur (if (:on-kick vm)
                     (do (ec.kvm/mem-put-u8! (:run vm) 1 0) ((:on-kick vm) vm))
                     vm))
            (assoc vm :stop {:error (- r)}))
          (let [reason (ec.kvm/mem-u32 (:run vm) 8)
                vm (update vm :exits inc)
                vm (if (:trace vm)
                     (update-in vm [:hist (if (= reason k/EXIT-IO)
                                            [:io (ec.kvm/mem-u16 (:run vm) 34) (ec.kvm/mem-u8 (:run vm) 32)]
                                            (if (= reason k/EXIT-MMIO) [:mmio (ec.kvm/mem-u64 (:run vm) 32)] reason))]
                                (fnil inc 0))
                     vm)]
            (cond
              ;; A guest that breaks its own devices (a refused descriptor, a
              ;; zero-size queue) stops its VM with the reason, not a crash.
              (= reason k/EXIT-IO) (recur (try (handle-io vm) (catch e (assoc vm :stop {:guest-fault (str (ex-message e))}))))
              (= reason k/EXIT-MMIO) (recur (try (handle-mmio vm) (catch e (assoc vm :stop {:guest-fault (str (ex-message e))}))))
              ;; reboot=t: the guest triple-faults on purpose to reboot.
              (= reason k/EXIT-SHUTDOWN) (assoc vm :stop :shutdown)
              (= reason k/EXIT-HLT) (assoc vm :stop :hlt)
              (= reason k/EXIT-SYSTEM-EVENT) (assoc vm :stop :system-event)
              (= reason k/EXIT-INTR) (recur vm)
              :else (assoc vm :stop {:exit (exit-name reason)
                                     :hw-reason (ec.kvm/mem-u64 (:run vm) 32)}))))))))

;; ── Assembling a bootable VM ────────────────────────────────────────────

(def BASE-CMDLINE
  (str "console=ttyS0 reboot=t panic=-1 nomodules 8250.nr_uarts=1 "
       "i8042.noaux i8042.nomux i8042.nopnp i8042.dumbkbd "
       "tsc=reliable no_timer_check"))

(defn wire-devices [vm devs]
  (let [vmfd (:vm vm)]
    (assoc vm :devs (vec devs)
           :mmio (mapv virtio/mmio-region (range (count devs)))
           :irq! (fn [line]
                   (k/call-struct! vmfd k/IRQ-LINE (ec.data.bytes/pack [:u32 line :u32 1]) "IRQ_LINE")
                   (k/call-struct! vmfd k/IRQ-LINE (ec.data.bytes/pack [:u32 line :u32 0]) "IRQ_LINE")))))

(defn boot-vm [{:keys [kernel initrd cmdline mem-mib echo marker devs]}]
  (let [devs (vec devs)
        cmdline (str cmdline (virtio/cmdline-for (count devs)))
        vm (wire-devices (create-vm {:mem-mib mem-mib}) devs)
        mem (ec.kvm/mem-new (:mem-size vm))
        vm (-> vm (attach-memory! mem) (mark :memory))
        entry (boot/load-elf! mem kernel)
        vm (mark vm :kernel)
        rd (when initrd (boot/load-initrd! mem (:mem-size vm) initrd))
        _ (boot/write-zero-page! mem (:mem-size vm) cmdline rd)
        _ (boot/write-page-tables! mem)
        _ (boot/write-gdt! mem)
        vm (create-vcpu! vm)
        _ (boot/setup-cpuid! (:kvm vm) (:vcpu vm) 0)
        _ (boot/setup-msrs! (:vcpu vm))
        _ (boot/setup-sregs! (:vcpu vm))
        _ (boot/setup-regs! (:vcpu vm) entry)
        _ (boot/setup-fpu! (:vcpu vm))
        _ (boot/setup-lapic! (:vcpu vm))]
    (-> vm
        (assoc :uart (uart/new-uart) :console [] :echo echo :marker marker)
        (mark :vcpu))))

;; ── M0: boot a kernel into a busybox initramfs and time it ──────────────

(def PROBE-INIT
  (str "#!/bin/busybox sh\n"
       "/bin/busybox mount -t proc proc /proc\n"
       "echo ECVM-READY $(/bin/busybox cut -d' ' -f1 /proc/uptime)\n"
       "/bin/busybox reboot -f\n"))

(defn probe-initrd [busybox]
  (cpio/archive [{:path "bin" :mode (cpio/dir 0x1ed)}
                 {:path "proc" :mode (cpio/dir 0x1ed)}
                 {:path "dev" :mode (cpio/dir 0x1ed)}
                 {:path "bin/busybox" :mode (cpio/reg 0x1ed) :data (cpio/file-bytes busybox)}
                 {:path "init" :mode (cpio/reg 0x1ed) :data PROBE-INIT}]))

;; ── M1: a guest agent on /dev/hvc0 ──────────────────────────────────────
;;
;; Host -> guest: one shell command per line. Guest -> host: the command's
;; output, then "\x1e<exit-code>\n". "\x1eREADY\n" announces the agent.

(def AGENT-INIT
  (str "#!/bin/busybox sh\n"
       "/bin/busybox --install -s /bin\n"
       "export PATH=/store/profile/bin:/bin HOME=/tmp\n"
       "mount -t proc proc /proc; mount -t sysfs sys /sys; mount -t devtmpfs dev /dev\n"
       "mkdir -p /store /tmp; mount -t tmpfs tmp /tmp\n"
       "[ -b /dev/vda ] && mount -t erofs -o ro /dev/vda /store\n"
       "[ -d /store/nix ] && mkdir -p /nix && mount --bind /store/nix /nix\n"
       "ip link set lo up 2>/dev/null\n"
       ;; image-provided environment: proxy for the vsock relay, CA bundle
       "[ -f /store/opt/ecvm/env.sh ] && . /store/opt/ecvm/env.sh\n"
       "[ -f /store/opt/ecvm/network/relay.ec ] && command -v ec >/dev/null && (ec run /store/opt/ecvm/network/relay.ec </dev/null >/dev/null 2>&1 &)\n"
       "exec 0</dev/hvc0 1>/dev/hvc0 2>&1\n"
       "stty raw -echo\n"
       "printf '\\036READY\\n'\n"
       "while IFS= read -r line; do\n"
       "  /bin/sh -c \"$line\" </dev/null\n"
       "  printf '\\036%d\\n' $?\n"
       "done\n"
       "reboot -f\n"))

;; Mount the job's folder (vdb) at /work, writable through a tmpfs overlay.
(def WORK-HELPER
  (str "#!/bin/sh\n"
       "[ -d /work/.ecvm ] && exit 0\n"
       "mkdir -p /work /run/work/ro /run/work/rw\n"
       "mount -t erofs -o ro /dev/vdb /run/work/ro || exit 1\n"
       "mount -t tmpfs work /run/work/rw && mkdir -p /run/work/rw/u /run/work/rw/w\n"
       "mount -t overlay work -o lowerdir=/run/work/ro/w,upperdir=/run/work/rw/u,workdir=/run/work/rw/w /work\n"
       "mkdir -p /work/.ecvm\n"))

(defn agent-initrd [busybox init]
  (cpio/archive [{:path "bin" :mode (cpio/dir 0x1ed)}
                 {:path "bin/ecvm-work" :mode (cpio/reg 0x1ed) :data WORK-HELPER}
                 {:path "proc" :mode (cpio/dir 0x1ed)}
                 {:path "sys" :mode (cpio/dir 0x1ed)}
                 {:path "dev" :mode (cpio/dir 0x1ed)}
                 {:path "bin/busybox" :mode (cpio/reg 0x1ed) :data (cpio/file-bytes busybox)}
                 {:path "init" :mode (cpio/reg 0x1ed) :data (if init (ec.io.files/read init) AGENT-INIT)}]))

(def RS 30) ; ASCII record separator
(def RS-STR (ec.data.bytes/to-string (ec.data.bytes/pack [:u8 RS])))

(defn count-results [vm out]
  (let [n (count (filter (fn [b] (= b RS)) (ec.data.bytes/to-list (ec.data.bytes/pack [:bytes out]))))]
    (if (and (pos? n) (:agent-ready vm) (not (:awaiting-ready vm)))
      (let [vm (update vm :results (fnil + 0) n)
            vm (if (:first-result vm)
                 vm
                 (let [vm (-> vm (assoc :first-result true) (mark :result))]
                   (emit! {:ev :first-result :ms (since-start-ms vm)})
                   vm))]
        (if (and (:exit-after-results vm) (>= (:results vm) (:exit-after-results vm)))
          (assoc vm :stop :done)
          vm))
      vm)))

(defn on-console-output [vm out]
  (ec.kvm/write 1 out)
  (if (and (not (:agent-ready vm)) (str/includes? (ec.data.bytes/to-string out) (str RS-STR "READY")))
    (let [vm (-> vm (assoc :agent-ready true) (mark :ready))]
      (emit! {:ev :ready :ms (since-start-ms vm)})
      (cond
        ;; Warm the guest page cache first, so the snapshot carries it.
        (and (:warm vm) (:snapshot-on-ready vm))
        (-> vm (assoc :awaiting-warm true)
            (dev/console-send (console-idx vm) (ec.data.bytes/pack [:bytes (str (:warm vm) " >/dev/null 2>&1\n")])))
        (:snapshot-on-ready vm) (assoc vm :want-snapshot (:snapshot-on-ready vm))
        :else vm))
    (if (and (:awaiting-warm vm) (str/includes? (ec.data.bytes/to-string out) RS-STR))
      (-> vm (dissoc :awaiting-warm) (mark :warmed) (assoc :want-snapshot (:snapshot-on-ready vm)))
      (count-results vm out))))

;; Snapshot at a quiescent point: we are between KVM_RUN calls.
(defn vsock-idx [vm]
  (first (keep-indexed (fn [i d] (when (= :vsock (:name d)) i)) (:devs vm))))

(defn take-snapshot [vm]
  (let [dir (:want-snapshot vm)
        vi (vsock-idx vm)
        ;; vhost owns the vsock rings: record where it is, then let it go on
        vm (if vi (assoc-in vm [:devs vi :vring-bases] (vsock/vring-bases (get-in vm [:devs vi]))) vm)
        r (snap/save! vm dir {:cmdline (:cmdline vm)})
        _ (when (and vi (get-in vm [:devs vi :running]))
            (ec.kvm/ioctl (get-in vm [:devs vi :vhost]) vsock/SET-RUNNING (ec.data.bytes/pack [:i32 1])))
        vm (-> vm (dissoc :want-snapshot) (mark :snapshot))]
    (emit! (assoc r :ev :snapshot))
    (if (:exit-after-snapshot vm) (assoc vm :stop :snapshotted) vm)))

(defn console-idx [vm]
  (first (keep-indexed (fn [i d] (when (= :console (:name d)) i)) (:devs vm))))

;; stdin -> guest agent. Called when a kick interrupts KVM_RUN.
(def GS 29) ; a line starting with ASCII GS is for ecvm, not the guest

(defn control [vm line]
  (let [[cmd arg] (str/split (str/trim line) #" " 2)]
    (case cmd
      "snapshot" (assoc vm :want-snapshot arg)
      "stop" (assoc vm :stop :requested)
      ;; Prove the jail: try what a compromised VMM would try.
      "selftest" (let [try-it (fn [f] (try (f) "ALLOWED" (catch e (str "denied: " (ex-message e)))))]
                   (emit! {:ev :selftest
                           :socket (try-it (fn [] (ec.tcp/listen "127.0.0.1" 0)))
                           :spawn (try-it (fn [] (ec.kvm/spawn ["/bin/sh" "-c" "true"])))})
                   vm)
      vm)))

(defn pump-stdin [vm]
  (let [b (ec.kvm/read-nb 0 65536)]
    (ec.kvm/kick-rearm (:rearm vm))
    (cond
      (= b :eof) (if (:exit-after-results vm) vm (assoc vm :stop :stdin-closed))
      (zero? (count b)) vm
      (= (ec.data.bytes/u8 b 0) GS) (reduce control vm
                                       (str/split-lines (ec.data.bytes/to-string (ec.data.bytes/part b 1 (dec (count b))))))
      :else (dev/console-send vm (console-idx vm) b))))

(defn serve-loop [vm opts]
  (ec.kvm/kick-setup (:run vm))
  (let [rearm (ec.kvm/kick-on-readable 0)
        _ (when (= (:jail opts) "true")
            (jail/lock-down!)
            (emit! {:ev :jailed :syscalls (count jail/ALLOWED)}))
        vm (assoc vm :rearm rearm :on-kick pump-stdin
                  :trace (= (:trace opts) "true")
                  :snapshot-on-ready (:snapshot opts)
                  :warm (:warm opts)
                  :exit-after-snapshot (= (:exit-after-snapshot opts) "true")
                  :exit-after-results (when (:exit-after-results opts) (read-string (:exit-after-results opts))))
        _ (when (:restored-from vm)
            (let [t0 (second (first (:marks vm)))]
              (emit! {:ev :restored :ms (since-start-ms vm) :snap (:restored-from vm)
                      :marks (mapv (fn [[l t]] [l (- t t0)]) (rest (:marks vm)))})))
        vm (mark (run-loop vm) :stopped)]
    (emit! {:ev :stopped :reason (str (:stop vm)) :exits (:exits vm) :ms (since-start-ms vm)})
    (when (= (:report opts) "true") (report-stderr vm))
    vm))

;; ── M3: restore ─────────────────────────────────────────────────────────

(defn rebuild-device [ds over]
  (let [d (case (:name ds)
            :console (dev/console on-console-output)
            :blk (if (get over (:role ds))
                   (assoc (dev/blk (get over (:role ds)) (:role ds)) :swapped true)
                   (dev/blk (:path ds) (or (:role ds) :store)))
            :vsock (assoc (vsock/device (or (:cid over) (:cid ds)))
                          :vring-bases (:vring-bases ds)
                          :was-running (:running ds)))]
    (assoc d :t (:t ds))))

;; After the CPU and devices are back: restart vhost under the new CID and
;; tell the guest; give a swapped work disk its new size.
(defn resume-devices [vm]
  (reduce (fn [vm i]
            (let [d (get-in vm [:devs i])]
              (cond
                (and (= :vsock (:name d)) (:was-running d)) (-> vm (vsock/start! i) (vsock/post-reset! i))
                (:swapped d) (v/config-changed! vm i (:irq! vm))
                :else vm)))
          vm (range (count (:devs vm)))))

(defn restore-vm [dir & [over]]
  (let [state (snap/load-state dir)
        size (:mem-size state)
        vm (mark (create-vm {:mem-mib (quot size MiB)}) :kvm)
        mem (snap/map-memory dir state)
        vm (mark vm :map)
        vm (-> vm (attach-memory! mem) (mark :memory))
        vm (create-vcpu! vm)
        _ (boot/setup-cpuid! (:kvm vm) (:vcpu vm) 0)
        vm (snap/restore-cpu! vm dir state)
        vm (mark vm :cpu)
        vm (wire-devices vm (mapv (fn [ds] (rebuild-device ds over)) (:devices state)))
        vm (resume-devices vm)]
    (-> vm
        (assoc :uart (:uart state) :console [] :agent-ready true :snapshot-of dir :restored-from dir)
        (mark :restored))))

(defn cmd-restore [opts]
  (serve-loop (restore-vm (:snap opts)) opts))

;; Warm pool member: compile everything, then block until the controller
;; says "\x1drestore DIR". Handoff cost is just the restore itself.
(defn cmd-standby [opts]
  (emit! {:ev :standby :pid (ec.sys/pid)})
  (let [line (loop [acc ""]
               (let [b (ec.kvm/read 0 4096)]
                 (if (zero? (count b))
                   nil
                   (let [acc (str acc (ec.data.bytes/to-string b))]
                     (if (str/includes? acc "\n") acc (recur acc))))))]
    (when line
      (let [i (str/index-of line "\n")
            first-line (subs line 0 i)
            rest-input (subs line (inc i))
            [cmd dir & kvs] (str/split (str/trim (str/replace first-line (ec.data.bytes/to-string (ec.data.bytes/pack [:u8 29])) "")) #" ")
            over (into {} (keep (fn [kv] (let [[k v] (str/split kv #"=" 2)]
                                           (case k "cid" [:cid (read-string v)] "work" [:work v] "profile" [:profile v] nil)))
                                kvs))]
        (when (= cmd "restore")
          (let [vm (restore-vm dir over)
                ;; input that arrived with the restore line goes straight to the guest
                vm (if (pos? (count rest-input))
                     (dev/console-send vm (console-idx vm) (ec.data.bytes/pack [:bytes rest-input]))
                     vm)]
            (serve-loop vm opts)))))))

(defn cmd-serve [opts]
  (let [devs (cond-> [(dev/console on-console-output)]
               (:disk opts) (conj (dev/blk (:disk opts) :store))
               ;; Restore can supply independent work and package disks.
               (:work-slot opts) (conj (dev/blk (:work-slot opts) :work))
               (:profile-slot opts) (conj (dev/blk (:profile-slot opts) :profile))
               (= "true" (:vsock opts)) (conj (vsock/device (if (:cid opts) (read-string (:cid opts)) 3))))
        vm (boot-vm {:kernel (:kernel opts)
                     :initrd (agent-initrd (:busybox opts) (:init opts))
                     :cmdline (str BASE-CMDLINE " quiet rdinit=/init")
                     :mem-mib (if (:mem opts) (read-string (:mem opts)) 256)
                     :echo (= (:echo opts) "true")
                     :devs devs})
        vm (assoc vm :cmdline "agent")]
    (serve-loop vm opts)))

(defn report-lines [vm]
  (let [marks (:marks vm)
        t0 (second (first marks))]
    (concat
     [(str "ecvm: stop=" (:stop vm) " exits=" (:exits vm))]
     (when (:hist vm)
       (map (fn [[k n]] (format "  exit %-28s %8d" (str k) n))
            (take 12 (sort-by (fn [[_ n]] (- n)) (:hist vm)))))
     (map (fn [[label t]] (format "  %-8s %8.2f ms" (name label) (/ (- t t0) 1000.0))) marks))))

(defn report [vm] (doseq [l (report-lines vm)] (println l)))

(defn report-stderr [vm]
  (ec.kvm/write 2 (ec.data.bytes/pack [:bytes (str (str/join "\n" (report-lines vm)) "\n")])))

(defn arg-map [args]
  (into {} (map (fn [[k v]] [(keyword (str/replace k #"^:" "")) v]) (partition 2 args))))

;; ── M2: package images ──────────────────────────────────────────────────

(defn profile-links [paths]
  (mapcat (fn [p]
            (let [[ok entries] (ec.io.files/ls-stat (str p "/bin"))]
              (if (= ok :ok)
                (map (fn [e] [:symlink (str "profile/bin/" (:name e)) (str p "/bin/" (:name e))]) entries)
                [])))
          paths))

;; :paths "store-path ..."  :extra "host-path=image-path,..."
(defn cmd-image [opts]
  (let [t0 (now-us)
        paths (remove str/blank? (str/split (or (:paths opts) "") #" "))
        extra (map (fn [pair] (str/split pair #"=" 2)) (remove str/blank? (str/split (or (:extra opts) "") #",")))
        specs (concat (erofs/closure-specs (concat paths (map first (filter (fn [[h _]] (str/starts-with? h "/nix/store/")) extra))))
                      (map (fn [[h i]] [:tree h i]) extra)
                      (profile-links paths)
                      (map (fn [[h i]] [:symlink (str "profile/bin/" (last (str/split i #"/"))) (str "/store/" i)])
                           (remove (fn [[h _]] (str/starts-with? h "/nix/store/")) extra)))
        r (erofs/build! (:out opts) specs)]
    (println (assoc r :ms (/ (- (now-us) t0) 1000.0)))))

;; A job's folder as a read-only image (it is mounted under a tmpfs overlay).
(defn cmd-image-dir [opts]
  (let [t0 (now-us)
        r (erofs/build! (:out opts) [[:tree (:src opts) "w"]])]
    ;; the tree lands at /w inside the image; ecvm-work mounts the image root
    (emit! (assoc r :ev :image :ms (/ (- (now-us) t0) 1000.0)))))

(defn env-sh [cacert]
  (str "export http_proxy=http://127.0.0.1:3128 https_proxy=http://127.0.0.1:3128\n"
       "export HTTP_PROXY=$http_proxy HTTPS_PROXY=$https_proxy\n"
       (when cacert
         (str "export SSL_CERT_FILE=" cacert "/etc/ssl/certs/ca-bundle.crt\n"
              "export GIT_SSL_CAINFO=$SSL_CERT_FILE NIX_SSL_CERT_FILE=$SSL_CERT_FILE\n"))))

;; A template: an image of Nix store paths (+ ec, relay, env), booted with a
;; store disk, an empty work slot and vsock, warmed, then snapshotted.
;; Optional :guest DIR adds /store/guest, :init FILE replaces PID 1,
;; :profile true reserves a second replaceable disk after /dev/vdb.
;;   template :out DIR :paths "..." :ec PATH :ec-deps "..." :kernel K :busybox B [:warm CMD] [:mem MiB]
(defn cmd-template [opts]
  (let [out (:out opts)
        _ (ec.io.files/mkdir-p out)
        split (fn [s] (remove str/blank? (str/split (or s "") #" ")))
        paths (split (:paths opts))
        cacert (first (filter (fn [p] (str/includes? p "cacert")) paths))
        relay (ec.io.files/read (str (ec.sys/cwd) "/ecvm/network/relay.ec"))
        specs (concat (erofs/closure-specs (concat paths (split (:ec-deps opts))))
                      (when (:ec opts) [[:tree (:ec opts) "opt/ec/bin/ec"]
                                        [:symlink "profile/bin/ec" "/store/opt/ec/bin/ec"]])
                      (when-let [guest (:guest opts)] [[:tree guest "guest"]])
                      [[:file "opt/ecvm/network/relay.ec" {:data relay}]
                       [:file "opt/ecvm/env.sh" {:data (env-sh cacert)}]]
                      (profile-links paths))
        img (erofs/build! (str out "/store.erofs") specs)
        empty (str out "/empty.img")
        fd (ec.kvm/open empty :create)]
    (ec.kvm/ftruncate fd 4096)
    (ec.kvm/close fd)
    (emit! (assoc img :ev :image))
    (cmd-serve (assoc opts :disk (str out "/store.erofs") :work-slot empty
                      :profile-slot (when (= "true" (:profile opts)) empty)
                      :vsock "true" :cid (or (:cid opts) "3")
                      :snapshot (str out "/snap") :exit-after-snapshot "true"))))

(defn cmd-boot [opts]
  (let [vm (boot-vm {:kernel (:kernel opts)
                     :initrd (probe-initrd (:busybox opts))
                     :cmdline (str BASE-CMDLINE " " (or (:cmdline opts) "quiet") " rdinit=/init")
                     :mem-mib (if (:mem opts) (read-string (:mem opts)) 256)
                     :echo (not= (:echo opts) "false")
                     :marker "ECVM-READY"})
        vm (assoc vm :trace (= (:trace opts) "true"))
        vm (run-loop vm)
        vm (mark vm :stopped)]
    (report vm)
    vm))

(defn -main [& args]
  (let [[cmd & rest] args
        opts (arg-map rest)]
    (case cmd
      "boot" (cmd-boot opts)
      "serve" (cmd-serve opts)
      "restore" (cmd-restore opts)
      "standby" (cmd-standby opts)
      "image" (cmd-image opts)
      "image-dir" (cmd-image-dir opts)
      "template" (cmd-template opts)
      (println "usage: ecvm boot :kernel PATH :busybox PATH [:mem MiB] [:cmdline STR]"))))

;; Run as a script with arguments; an image calls (apply ecvm/-main *command-line-args*).
(when (and (seq *command-line-args*) (not= "lib" (first *command-line-args*)))
  (apply -main *command-line-args*))
