;; ecvm/hypervisor/snapshot.ec — capture and restore a whole VM.
;;
;; A snapshot directory holds:
;;   mem.bin      guest RAM, sparse (all-zero pages are holes)
;;   <blob>.bin   KVM state structs, treated as opaque bytes
;;   state.edn    MSR values, device state, layout, lineage
;;
;; Restore maps guest RAM MAP_PRIVATE from a base file, so every VM shares
;; the base's pages (and its warm page cache) and copies a page only when it
;; writes. A snapshot of a restored VM stores only its dirty pages (a delta)
;; plus the base it came from: forks of forks stay one level deep.
(ns ecvm.hypervisor.snapshot
  (:require [clojure.string :as str]
            [ecvm.hypervisor.kvm :as k]
            [ecvm.guest.cpio :as cpio]))

(def VCPU-BLOBS
  [[:regs k/GET-REGS k/SET-REGS k/SZ-REGS]
   [:sregs k/GET-SREGS k/SET-SREGS k/SZ-SREGS]
   [:fpu k/GET-FPU k/SET-FPU k/SZ-FPU]
   [:xsave k/GET-XSAVE k/SET-XSAVE k/SZ-XSAVE]
   [:xcrs k/GET-XCRS k/SET-XCRS k/SZ-XCRS]
   [:lapic k/GET-LAPIC k/SET-LAPIC k/SZ-LAPIC]
   [:mp-state k/GET-MP-STATE k/SET-MP-STATE k/SZ-MPSTATE]
   [:events k/GET-VCPU-EVENTS k/SET-VCPU-EVENTS k/SZ-EVENTS]
   [:debugregs k/GET-DEBUGREGS k/SET-DEBUGREGS k/SZ-DEBUGREGS]])

;; Firecracker's restore order: CPUID first (done by the caller), then
;; mp_state, regs, sregs, xsave, xcrs, debugregs, lapic, msrs, events.
(def RESTORE-ORDER [:mp-state :regs :sregs :fpu :xsave :xcrs :debugregs :lapic])

(defn write-file! [path bytes]
  (let [fd (ec.kvm/open path :create)]
    (ec.kvm/pwrite fd 0 bytes)
    (ec.kvm/close fd)))

;; ── MSRs ────────────────────────────────────────────────────────────────

(defn msr-index-list [kvm]
  (let [[r b] (ec.kvm/ioctl kvm k/GET-MSR-INDEX-LIST (ec.data.bytes/pack [:u32 1024 :zero 4096]))]
    (k/check! "GET_MSR_INDEX_LIST" r)
    (let [n (ec.data.bytes/u32 b 0)]
      (vec (ec.data.bytes/unpack b 4 (vec (repeat n :u32)))))))

(defn msrs-struct [pairs]
  (ec.data.bytes/pack (into [:u32 (count pairs) :u32 0]
                       (mapcat (fn [[i v]] [:u32 i :u32 0 :u64 v]) pairs))))

;; Read MSRs one at a time and keep only those this vCPU can read.
(defn read-msrs [kvm vcpu]
  (vec (keep (fn [idx]
               (let [[r b] (ec.kvm/ioctl vcpu k/GET-MSRS (msrs-struct [[idx 0]]))]
                 (when (= r 1) [idx (ec.data.bytes/u64 b 16)])))
             (msr-index-list kvm))))

;; ── VM-level interrupt state ────────────────────────────────────────────

(defn get-irqchip [vmfd chip]
  (k/call-struct! vmfd k/GET-IRQCHIP (ec.data.bytes/pack [:u32 chip :zero (- k/SZ-IRQCHIP 4)]) "GET_IRQCHIP"))

;; ── Capture ─────────────────────────────────────────────────────────────

(defn device-state [d]
  (cond-> {:name (:name d) :t (:t d)}
    (:path d) (assoc :path (:path d))
    (:role d) (assoc :role (:role d))
    (:writable d) (assoc :writable true)
    (:ifname d) (assoc :ifname (:ifname d))
    (:mac-str d) (assoc :mac (:mac-str d))
    (:cid d) (assoc :cid (:cid d))
    (:vring-bases d) (assoc :vring-bases (:vring-bases d))
    (:running d) (assoc :running true)))

(defn- vcpu-blob-path [dir idx nm]
  (if (zero? idx)
    (str dir "/" (name nm) ".bin")
    (str dir "/vcpu" idx "-" (name nm) ".bin")))

(defn- vm-vcpu-fds [vm]
  (if-let [vs (:vcpus vm)]
    (mapv :fd vs)
    [(:vcpu vm)]))

(defn save! [vm dir extra]
  (let [t0 (ec.kvm/mono-ns)
        _ (ec.io.files/mkdir-p dir)
        vcpu-fds (vm-vcpu-fds vm)
        ncpus (count vcpu-fds)
        [mem-bytes extents] (ec.kvm/mem-save (:mem vm) (str dir "/mem.bin"))
        _ (dotimes [i ncpus]
            (let [vfd (nth vcpu-fds i)]
              (doseq [[nm getter _ size] VCPU-BLOBS]
                (write-file! (vcpu-blob-path dir i nm) (k/get-struct vfd getter size (str "GET " nm))))))
        _ (doseq [chip [0 1 2]]
            (write-file! (str dir "/irqchip" chip ".bin") (get-irqchip (:vm vm) chip)))
        _ (write-file! (str dir "/pit2.bin") (k/get-struct (:vm vm) k/GET-PIT2 k/SZ-PIT2 "GET_PIT2"))
        _ (write-file! (str dir "/clock.bin") (k/get-struct (:vm vm) k/GET-CLOCK k/SZ-CLOCK "GET_CLOCK"))
        all-msrs (mapv (fn [vfd] (read-msrs (:kvm vm) vfd)) vcpu-fds)
        state {:version 1
               :vcpus ncpus
               :mem-size (:mem-size vm)
               ;; set when mem.bin is a delta over this base file
               :base (ec.kvm/mem-source (:mem vm))
               :extents extents
               :msrs (first all-msrs)
               :vcpu-msrs all-msrs
               :uart (:uart vm)
               :devices (mapv device-state (:devs vm))
               :parent (:snapshot-of vm)
               :taken-ns (ec.kvm/now-ns)
               :extra extra}]
    (write-file! (str dir "/state.edn") (ec.data.bytes/pack [:bytes (pr-str state)]))
    {:dir dir :vcpus ncpus :mem-bytes mem-bytes :ms (/ (- (ec.kvm/mono-ns) t0) 1e6)}))

;; ── Restore ─────────────────────────────────────────────────────────────

(defn map-memory [dir state]
  (if-let [base (:base state)]
    (let [mem (ec.kvm/mem-open base (:mem-size state))]
      (ec.kvm/mem-apply! mem (str dir "/mem.bin") (:extents state))
      mem)
    (ec.kvm/mem-open (str dir "/mem.bin") (:mem-size state))))

(defn load-state [dir]
  (read-string (ec.data.bytes/to-string (cpio/file-bytes (str dir "/state.edn")))))

(defn blob [dir nm & [idx]]
  (cpio/file-bytes (vcpu-blob-path dir (or idx 0) nm)))

(defn- restore-one-vcpu! [vcpu dir idx pairs]
  (doseq [nm RESTORE-ORDER]
    (let [[_ _ setter _] (first (filter (fn [b] (= (first b) nm)) VCPU-BLOBS))]
      (k/call-struct! vcpu setter (blob dir nm idx) (str "SET " nm))))
  (let [[r _] (ec.kvm/ioctl vcpu k/SET-MSRS (msrs-struct pairs))]
    (when-not (= r (count pairs))
      (throw (ex-info "SET_MSRS stopped early" {:vcpu idx :set r :of (count pairs) :at (nth pairs (max 0 r) nil)}))))
  (k/call-struct! vcpu k/SET-VCPU-EVENTS (blob dir :events idx) "SET events"))

;; vm must already have its VM fd, irqchip, PIT and vCPU(s) (with CPUID set).
(defn restore-cpu! [vm dir state]
  (let [vcpu-fds (vm-vcpu-fds vm)
        all-msrs (or (:vcpu-msrs state) [(:msrs state)])]
    (dotimes [i (count vcpu-fds)]
      (restore-one-vcpu! (nth vcpu-fds i) dir i (nth all-msrs i (:msrs state))))
    (doseq [chip [0 1 2]]
      (k/call-struct! (:vm vm) k/SET-IRQCHIP (blob dir (str "irqchip" chip)) "SET_IRQCHIP"))
    (k/call-struct! (:vm vm) k/SET-PIT2 (blob dir :pit2) "SET_PIT2")
    (k/call-struct! (:vm vm) k/SET-CLOCK
                    ;; flags must be 0 on SET_CLOCK
                    (k/put-u32 (blob dir :clock) 8 0)
                    "SET_CLOCK")
    vm))
