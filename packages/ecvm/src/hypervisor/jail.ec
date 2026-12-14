;; ecvm/hypervisor/jail.ec — what a VMM process may still do once its VM is running.
;;
;; The controller starts each VMM inside fresh user, network, IPC, UTS and
;; mount namespaces (no network at all). After restore, the VMM drops to this
;; syscall allowlist for good. Anything else returns EPERM: no sockets, no
;; exec, no fork, no ptrace, no mounts, no namespace changes, no bpf, no
;; io_uring, no perf.
;;
;; The filter is classic BPF assembled here; ec.kvm/seccomp! only installs it.
(ns ecvm.hypervisor.jail)

(def AUDIT-ARCH-X86-64 0xC000003E)
(def RET-KILL-PROCESS 0x80000000)
(def RET-ERRNO-EPERM 0x00050001)
(def RET-ALLOW 0x7fff0000)

(def BPF-LD-W-ABS 0x20)
(def BPF-JEQ-K 0x15)
(def BPF-RET-K 0x06)

;; x86_64 syscall numbers the VMM needs after restore.
(def ALLOWED
  {:read 0 :write 1 :close 3 :fstat 5 :poll 7 :lseek 8 :mmap 9 :mprotect 10
   :munmap 11 :brk 12 :rt_sigaction 13 :rt_sigprocmask 14 :rt_sigreturn 15
   :ioctl 16 :pread64 17 :pwrite64 18 :readv 19 :writev 20 :access 21
   :sched_yield 24 :mremap 25 :madvise 28 :nanosleep 35 :getpid 39
   :clone 56 :exit 60 :uname 63 :fcntl 72 :fsync 74 :fdatasync 75
   :ftruncate 77 :getcwd 79 :mkdir 83
   :readlink 89 :sigaltstack 131 :sched_getparam 143 :prctl 157 :arch_prctl 158 :gettid 186
   :futex 202 :sched_setaffinity 203 :sched_getaffinity 204 :getdents64 217 :set_tid_address 218
   :restart_syscall 219 :clock_gettime 228 :clock_nanosleep 230
   :exit_group 231 :epoll_wait 232 :epoll_ctl 233 :tgkill 234 :openat 257
   :newfstatat 262 :ppoll 271 :set_robust_list 273 :epoll_pwait 281
   :eventfd2 290 :epoll_create1 291 :pipe2 293 :prlimit64 302
   :getrandom 318 :memfd_create 319 :copy_file_range 326 :statx 332
   :rseq 334 :clone3 435})

(defn insn [code jt jf k] [:u16 code :u8 jt :u8 jf :u32 k])

(defn program [allowed]
  (let [nrs (vec (sort (vals allowed)))
        n (count nrs)]
    (ec.data.bytes/pack
     (vec (concat
           (insn BPF-LD-W-ABS 0 0 4)                        ; A = arch
           (insn BPF-JEQ-K 1 0 AUDIT-ARCH-X86-64)
           (insn BPF-RET-K 0 0 RET-KILL-PROCESS)            ; wrong ABI: kill
           (insn BPF-LD-W-ABS 0 0 0)                        ; A = syscall nr
           (mapcat (fn [i] (insn BPF-JEQ-K (- n i) 0 (nth nrs i))) (range n))
           (insn BPF-RET-K 0 0 RET-ERRNO-EPERM)
           (insn BPF-RET-K 0 0 RET-ALLOW))))))

(defn lock-down! []
  (ec.kvm/seccomp! (program ALLOWED)))

;; argv prefix for starting a VMM in fresh namespaces.
(def UNSHARE ["unshare" "--user" "--map-root-user" "--net" "--ipc" "--uts" "--mount" "--"])
