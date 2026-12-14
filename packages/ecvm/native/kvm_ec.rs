//! `ec.kvm/*` — the smallest Rust surface an Enchant hypervisor needs.
//!
//! Policy lives in Enchant (`packages/ecvm/src/*.ec`): VM layout, x86 boot state,
//! the vCPU exit loop, virtio devices, snapshots. This file only provides
//! what Enchant cannot express safely itself:
//!
//! - `ioctl` with an integer or a byte-struct argument (structs are packed in
//!   Enchant with `ec.data.bytes/pack` and returned as bytes),
//! - memory regions (guest RAM, `kvm_run`) behind integer handles, where every
//!   read and write is bounds-checked against the region. Guest-controlled
//!   offsets can only produce an error, never an out-of-bounds access,
//! - file I/O straight between a region and a file descriptor.

use crate::host_ec::value_to_string_loose;
use crate::value::Value;
use std::collections::{HashSet, VecDeque};
use std::ffi::CString;
use std::os::raw::{c_char, c_int, c_long, c_ulong, c_void};
#[cfg(any(target_os = "linux", target_os = "android"))]
use std::os::raw::c_uint;
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock};

extern "C" {
    fn open(path: *const c_char, flags: c_int, ...) -> c_int;
    fn close(fd: c_int) -> c_int;
    fn fsync(fd: c_int) -> c_int;
    fn ioctl(fd: c_int, req: c_ulong, ...) -> c_int;
    fn mmap(addr: *mut c_void, len: usize, prot: c_int, flags: c_int, fd: c_int, off: i64) -> *mut c_void;
    fn munmap(addr: *mut c_void, len: usize) -> c_int;
    fn ftruncate(fd: c_int, len: i64) -> c_int;
    fn pread(fd: c_int, buf: *mut c_void, n: usize, off: i64) -> isize;
    fn pwrite(fd: c_int, buf: *const c_void, n: usize, off: i64) -> isize;
    fn write(fd: c_int, buf: *const c_void, n: usize) -> isize;
    fn read(fd: c_int, buf: *mut c_void, n: usize) -> isize;
    fn lseek(fd: c_int, off: i64, whence: c_int) -> i64;
    fn syscall(num: c_long, ...) -> c_long;
    #[cfg(any(target_os = "linux", target_os = "android"))]
    fn getpid() -> c_int;
    #[cfg(any(target_os = "linux", target_os = "android"))]
    fn getppid() -> c_int;
    fn setpgid(pid: c_int, pgid: c_int) -> c_int;
    fn kill(pid: c_int, sig: c_int) -> c_int;
    #[cfg(any(target_os = "linux", target_os = "android"))]
    fn _exit(status: c_int) -> !;
    #[cfg(target_os = "linux")]
    fn __errno_location() -> *mut c_int;
    #[cfg(target_os = "android")]
    fn __errno() -> *mut c_int;
    #[cfg(any(target_os = "macos", target_os = "ios", target_os = "freebsd"))]
    fn __error() -> *mut c_int;
    fn pthread_self() -> c_ulong;
    fn pthread_kill(thread: c_ulong, sig: c_int) -> c_int;
    fn sigaction(sig: c_int, act: *const SigAction, old: *mut SigAction) -> c_int;
    fn poll(fds: *mut PollFd, n: c_ulong, timeout: c_int) -> c_int;
    #[cfg(any(target_os = "linux", target_os = "android"))]
    fn pipe2(fds: *mut c_int, flags: c_int) -> c_int;
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    fn pipe(fds: *mut c_int) -> c_int;
    fn waitpid(pid: c_int, status: *mut c_int, options: c_int) -> c_int;
    #[cfg(any(target_os = "linux", target_os = "android"))]
    fn eventfd(initval: c_uint, flags: c_int) -> c_int;
    fn socket(domain: c_int, ty: c_int, proto: c_int) -> c_int;
    fn bind(fd: c_int, addr: *const c_void, len: u32) -> c_int;
    fn listen(fd: c_int, backlog: c_int) -> c_int;
    fn connect(fd: c_int, addr: *const c_void, len: u32) -> c_int;
    #[cfg(any(target_os = "linux", target_os = "android"))]
    fn accept4(fd: c_int, addr: *mut c_void, len: *mut u32, flags: c_int) -> c_int;
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    fn accept(fd: c_int, addr: *mut c_void, len: *mut u32) -> c_int;
    fn fcntl(fd: c_int, cmd: c_int, ...) -> c_int;
    #[cfg(any(target_os = "linux", target_os = "android"))]
    fn copy_file_range(fd_in: c_int, off_in: *mut i64, fd_out: c_int, off_out: *mut i64, len: usize, flags: c_uint) -> isize;
}

/// glibc's `struct sigaction` (x86_64): handler, mask, flags, restorer.
#[repr(C)]
struct SigAction {
    handler: usize,
    mask: [u64; 16],
    flags: c_int,
    restorer: usize,
}

#[repr(C)]
struct PollFd {
    fd: c_int,
    events: i16,
    revents: i16,
}

#[cfg(any(target_os = "linux", target_os = "android"))]
const SIGUSR1: c_int = 10;
#[cfg(not(any(target_os = "linux", target_os = "android")))]
const SIGUSR1: c_int = 30;
const AF_VSOCK: c_int = 40;
const SOCK_STREAM: c_int = 1;
const SOCK_NONBLOCK: c_int = 0o4000;
const SOCK_CLOEXEC: c_int = 0o2000000;
const F_SETFD: c_int = 2;
const FD_CLOEXEC: c_int = 1;
const F_GETFL: c_int = 3;
const F_SETFL: c_int = 4;

/// struct sockaddr_vm: family, reserved, port, cid, zero[4].
fn sockaddr_vm(cid: u32, port: u32) -> [u8; 16] {
    let mut sa = [0u8; 16];
    sa[0..2].copy_from_slice(&(AF_VSOCK as u16).to_le_bytes());
    sa[4..8].copy_from_slice(&port.to_le_bytes());
    sa[8..12].copy_from_slice(&cid.to_le_bytes());
    sa
}

#[cfg(any(target_os = "linux", target_os = "android"))]
extern "C" {
    fn prctl(option: c_int, a2: c_ulong, a3: c_ulong, a4: c_ulong, a5: c_ulong) -> c_int;
}

unsafe fn prctl_nnp() -> c_int {
    #[cfg(any(target_os = "linux", target_os = "android"))]
    { prctl(38, 1, 0, 0, 0) } // PR_SET_NO_NEW_PRIVS
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    { -1 }
}

unsafe fn make_pipe_cloexec(fds: &mut [c_int; 2]) -> c_int {
    #[cfg(any(target_os = "linux", target_os = "android"))]
    { pipe2(fds.as_mut_ptr(), O_CLOEXEC) }
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    {
        let r = pipe(fds.as_mut_ptr());
        if r == 0 {
            let _ = fcntl(fds[0], F_SETFD, FD_CLOEXEC);
            let _ = fcntl(fds[1], F_SETFD, FD_CLOEXEC);
        }
        r
    }
}

unsafe fn accept_nb_cloexec(lfd: c_int, addr: *mut c_void, len: *mut u32) -> c_int {
    #[cfg(any(target_os = "linux", target_os = "android"))]
    { accept4(lfd, addr, len, SOCK_NONBLOCK | SOCK_CLOEXEC) }
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    {
        let fd = accept(lfd, addr, len);
        if fd >= 0 {
            let _ = fcntl(fd, F_SETFD, FD_CLOEXEC);
            let fl = fcntl(fd, F_GETFL);
            if fl >= 0 {
                let _ = fcntl(fd, F_SETFL, fl | O_NONBLOCK);
            }
        }
        fd
    }
}
const POLLIN: i16 = 1;
const SIGKILL: c_int = 9;
const WNOHANG: c_int = 1;
const ECHILD: i64 = 10;
#[cfg(any(target_os = "linux", target_os = "android"))]
const EAGAIN_ERRNO: i64 = 11;
#[cfg(not(any(target_os = "linux", target_os = "android")))]
const EAGAIN_ERRNO: i64 = 35;
#[cfg(any(target_os = "linux", target_os = "android"))]
const PR_SET_PDEATHSIG: c_int = 1;
#[cfg(any(target_os = "linux", target_os = "android"))]
const SYS_PIDFD_SEND_SIGNAL: c_long = 424;
#[cfg(any(target_os = "linux", target_os = "android"))]
const SYS_PIDFD_OPEN: c_long = 434;

// ── vCPU kick (SMP-capable, up to 64 vCPUs) ────────────────────────────
//
// A vCPU blocked in KVM_RUN must return when host input arrives or when
// another vCPU requests a snapshot/stop. Each vCPU thread registers its
// kvm_run.immediate_exit address in its slot; the signal handler sets that
// thread's immediate_exit so a kick landing just before KVM_RUN is not lost.
const MAX_VCPUS: usize = 64;
static KICK_FLAGS: [AtomicUsize; MAX_VCPUS] = [const { AtomicUsize::new(0) }; MAX_VCPUS];
static VCPU_THREADS: [AtomicU64; MAX_VCPUS] = [const { AtomicU64::new(0) }; MAX_VCPUS];

extern "C" fn on_kick(_sig: c_int) {
    let me = unsafe { pthread_self() } as u64;
    for i in 0..MAX_VCPUS {
        if VCPU_THREADS[i].load(Ordering::Relaxed) == me {
            let p = KICK_FLAGS[i].load(Ordering::SeqCst);
            if p != 0 {
                unsafe { std::ptr::write_volatile(p as *mut u8, 1) };
            }
            return;
        }
    }
    // Fallback for slot 0 if thread id not matched.
    let p = KICK_FLAGS[0].load(Ordering::SeqCst);
    if p != 0 {
        unsafe { std::ptr::write_volatile(p as *mut u8, 1) };
    }
}

fn kick_slot(slot: usize) {
    if slot >= MAX_VCPUS {
        return;
    }
    let p = KICK_FLAGS[slot].load(Ordering::SeqCst);
    if p != 0 {
        unsafe { std::ptr::write_volatile(p as *mut u8, 1) };
    }
    let t = VCPU_THREADS[slot].load(Ordering::SeqCst);
    if t != 0 {
        unsafe { pthread_kill(t as c_ulong, SIGUSR1) };
    }
}

// ── Explicit mutex handles for SMP device emulation ────────────────────
// Native rationale: SMP vCPU threads share mutable virtio/UART device state
// and perform non-idempotent I/O (disk writes, TAP frames, IRQ pulses) that
// cannot be retried inside a lock-free atom swap.
struct NativeLock {
    held: Mutex<bool>,
    cv: Condvar,
}

static LOCKS: Mutex<Vec<Arc<NativeLock>>> = Mutex::new(Vec::new());

// ── Structural zombie-free child process supervisor ────────────────────
// Native rationale: Linux only guarantees zero zombie processes when every
// spawned child is waited on immediately upon exit AND receives SIGKILL on
// parent death. Spawning from one immortal supervisor thread ties
// PR_SET_PDEATHSIG strictly to process lifetime (never to transient worker
// threads) and watches every child's pidfd so waitpid(pid) runs the instant
// it exits — even if the Enchant caller forgets, clears, or throws.
const REAP_CACHE_CAP: usize = 4096;

enum ReaperCmd {
    Spawn {
        argv: Vec<String>,
        reply: std::sync::mpsc::SyncSender<Result<(c_int, c_int, c_int), String>>,
    },
    KillTree {
        pid: c_int,
        sig: c_int,
        reply: std::sync::mpsc::SyncSender<bool>,
    },
}

struct ReaperClient {
    tx: Mutex<std::sync::mpsc::Sender<ReaperCmd>>,
    wake_fd: c_int,
}

static REAPER: OnceLock<ReaperClient> = OnceLock::new();
static ACTIVE_PIDS: Mutex<Option<HashSet<c_int>>> = Mutex::new(None);
static REAPED_STATUS: Mutex<Option<VecDeque<(c_int, c_int)>>> = Mutex::new(None);

fn record_reaped(pid: c_int, status: c_int) {
    {
        let mut active = ACTIVE_PIDS.lock().unwrap();
        if let Some(set) = active.as_mut() {
            set.remove(&pid);
        }
    }
    let mut cache = REAPED_STATUS.lock().unwrap();
    let q = cache.get_or_insert_with(VecDeque::new);
    if q.len() >= REAP_CACHE_CAP {
        q.pop_front();
    }
    q.push_back((pid, status));
}

fn take_reaped(pid: c_int) -> Option<c_int> {
    let mut cache = REAPED_STATUS.lock().unwrap();
    let q = cache.as_mut()?;
    let pos = q.iter().position(|(p, _)| *p == pid)?;
    q.remove(pos).map(|(_, st)| st)
}

fn is_active_spawned(pid: c_int) -> bool {
    let active = ACTIVE_PIDS.lock().unwrap();
    active.as_ref().map(|s| s.contains(&pid)).unwrap_or(false)
}

fn active_spawned_count() -> usize {
    let active = ACTIVE_PIDS.lock().unwrap();
    active.as_ref().map(|s| s.len()).unwrap_or(0)
}

fn reaper_client() -> &'static ReaperClient {
    REAPER.get_or_init(|| {
        let (tx, rx) = std::sync::mpsc::channel::<ReaperCmd>();
        #[cfg(any(target_os = "linux", target_os = "android"))]
        let (wake_r, wake_w, is_efd) = {
            let efd = unsafe { eventfd(0, 0o4000 | 0o2000000) };
            if efd >= 0 {
                (efd, efd, true)
            } else {
                let mut p = [0 as c_int; 2];
                unsafe { make_pipe_cloexec(&mut p) };
                unsafe {
                    let fl0 = fcntl(p[0], F_GETFL);
                    fcntl(p[0], F_SETFL, fl0 | O_NONBLOCK);
                    let fl1 = fcntl(p[1], F_GETFL);
                    fcntl(p[1], F_SETFL, fl1 | O_NONBLOCK);
                }
                (p[0], p[1], false)
            }
        };
        #[cfg(not(any(target_os = "linux", target_os = "android")))]
        let (wake_r, wake_w, is_efd) = {
            let mut p = [0 as c_int; 2];
            unsafe { make_pipe_cloexec(&mut p) };
            unsafe {
                let fl0 = fcntl(p[0], F_GETFL);
                fcntl(p[0], F_SETFL, fl0 | O_NONBLOCK);
                let fl1 = fcntl(p[1], F_GETFL);
                fcntl(p[1], F_SETFL, fl1 | O_NONBLOCK);
            }
            (p[0], p[1], false)
        };

        std::thread::Builder::new()
            .name("ecvm-reaper".into())
            .spawn(move || {
                use std::os::unix::io::IntoRawFd;
                use std::os::unix::process::CommandExt;
                use std::process::{Command, Stdio};

                let mut watched: Vec<(c_int, c_int)> = Vec::new();
                loop {
                    let mut pfds: Vec<PollFd> = Vec::with_capacity(1 + watched.len());
                    pfds.push(PollFd { fd: wake_r, events: POLLIN, revents: 0 });
                    let mut has_fallback = false;
                    for &(_, pfd) in &watched {
                        if pfd >= 0 {
                            pfds.push(PollFd { fd: pfd, events: POLLIN, revents: 0 });
                        } else {
                            has_fallback = true;
                        }
                    }
                    let timeout = if has_fallback { 50 } else { -1 };
                    let _ = unsafe { poll(pfds.as_mut_ptr(), pfds.len() as c_ulong, timeout) };

                    // Drain wakeup fd.
                    if pfds[0].revents & POLLIN != 0 {
                        let mut buf = [0u8; 64];
                        if is_efd {
                            let _ = unsafe { read(wake_r, buf.as_mut_ptr() as *mut c_void, 8) };
                        } else {
                            while unsafe { read(wake_r, buf.as_mut_ptr() as *mut c_void, buf.len()) } > 0 {}
                        }
                    }

                    // Reap any child whose pidfd signaled (or via WNOHANG fallback).
                    let mut pfd_slot = 1usize;
                    let mut still_alive: Vec<(c_int, c_int)> = Vec::with_capacity(watched.len());
                    for (pid, pfd) in watched.drain(..) {
                        let signaled = if pfd >= 0 {
                            let rev = pfds[pfd_slot].revents;
                            pfd_slot += 1;
                            rev != 0
                        } else {
                            true
                        };
                        if signaled {
                            let mut st: c_int = 0;
                            let r = unsafe { waitpid(pid, &mut st, WNOHANG) };
                            if r == pid {
                                if pfd >= 0 {
                                    unsafe { close(pfd) };
                                }
                                record_reaped(pid, st);
                                continue;
                            } else if r < 0 && errno() == ECHILD {
                                // ECHILD: already reaped externally (e.g. reap-orphans).
                                if pfd >= 0 {
                                    unsafe { close(pfd) };
                                }
                                let mut active = ACTIVE_PIDS.lock().unwrap();
                                if let Some(set) = active.as_mut() {
                                    set.remove(&pid);
                                }
                                continue;
                            }
                        }
                        still_alive.push((pid, pfd));
                    }
                    watched = still_alive;

                    // Process queued spawn / kill requests.
                    while let Ok(cmd) = rx.try_recv() {
                        match cmd {
                            ReaperCmd::Spawn { argv, reply } => {
                                #[cfg(any(target_os = "linux", target_os = "android"))]
                                let parent_pid = unsafe { getpid() };
                                let mut command = Command::new(&argv[0]);
                                command
                                    .args(&argv[1..])
                                    .stdin(Stdio::piped())
                                    .stdout(Stdio::piped());
                                unsafe {
                                    command.pre_exec(move || {
                                        let _ = setpgid(0, 0);
                                        #[cfg(any(target_os = "linux", target_os = "android"))]
                                        {
                                            let _ = prctl(PR_SET_PDEATHSIG, SIGKILL as c_ulong, 0, 0, 0);
                                            if getppid() != parent_pid {
                                                _exit(137);
                                            }
                                        }
                                        Ok(())
                                    });
                                }
                                match command.spawn() {
                                    Ok(mut child) => {
                                        let pid = child.id() as c_int;
                                        let sin = child.stdin.take().unwrap().into_raw_fd();
                                        let sout = child.stdout.take().unwrap().into_raw_fd();
                                        unsafe {
                                            let fl = fcntl(sout, F_GETFL);
                                            fcntl(sout, F_SETFL, fl | O_NONBLOCK);
                                        }
                                        std::mem::forget(child);
                                        #[cfg(any(target_os = "linux", target_os = "android"))]
                                        let pfd = unsafe { syscall(SYS_PIDFD_OPEN, pid as c_long, 0 as c_long) } as c_int;
                                        #[cfg(not(any(target_os = "linux", target_os = "android")))]
                                        let pfd: c_int = -1;
                                        if pfd >= 0 {
                                            unsafe { let _ = fcntl(pfd, F_SETFD, FD_CLOEXEC); }
                                        }
                                        {
                                            let mut active = ACTIVE_PIDS.lock().unwrap();
                                            active.get_or_insert_with(HashSet::new).insert(pid);
                                        }
                                        watched.push((pid, pfd));
                                        let _ = reply.send(Ok((pid, sin, sout)));
                                    }
                                    Err(e) => {
                                        let _ = reply.send(Err(format!("ec.kvm/spawn {}: {}", argv[0], e)));
                                    }
                                }
                            }
                            ReaperCmd::KillTree { pid, sig, reply } => {
                                let found = watched.iter().find(|(p, _)| *p == pid).copied();
                                let ok = if let Some((p, pfd)) = found {
                                    // Kill the whole process group first, then the leader via race-free pidfd.
                                    let r1 = unsafe { kill(-p, sig) };
                                    #[cfg(any(target_os = "linux", target_os = "android"))]
                                    let r2 = if pfd >= 0 {
                                        unsafe { syscall(SYS_PIDFD_SEND_SIGNAL, pfd as c_long, sig as c_long, 0 as c_long, 0 as c_long) as c_int }
                                    } else {
                                        unsafe { kill(p, sig) }
                                    };
                                    #[cfg(not(any(target_os = "linux", target_os = "android")))]
                                    let r2 = {
                                        let _ = pfd;
                                        unsafe { kill(p, sig) }
                                    };
                                    r1 == 0 || r2 == 0
                                } else {
                                    false
                                };
                                let _ = reply.send(ok);
                            }
                        }
                    }
                }
            })
            .expect("ecvm-reaper thread");

        ReaperClient { tx: Mutex::new(tx), wake_fd: wake_w }
    })
}

fn reaper_wake(client: &ReaperClient) {
    let one: u64 = 1;
    let _ = unsafe { write(client.wake_fd, &one as *const u64 as *const c_void, 8) };
}

const O_RDONLY: c_int = 0;
const O_RDWR: c_int = 2;
#[cfg(any(target_os = "linux", target_os = "android"))]
const O_CREAT: c_int = 0o100;
#[cfg(not(any(target_os = "linux", target_os = "android")))]
const O_CREAT: c_int = 0x0200;
#[cfg(any(target_os = "linux", target_os = "android"))]
const O_TRUNC: c_int = 0o1000;
#[cfg(not(any(target_os = "linux", target_os = "android")))]
const O_TRUNC: c_int = 0x0400;
#[cfg(any(target_os = "linux", target_os = "android"))]
const O_NONBLOCK: c_int = 0o4000;
#[cfg(not(any(target_os = "linux", target_os = "android")))]
const O_NONBLOCK: c_int = 0x0004;
#[cfg(any(target_os = "linux", target_os = "android"))]
const O_CLOEXEC: c_int = 0o2000000;
#[cfg(not(any(target_os = "linux", target_os = "android")))]
const O_CLOEXEC: c_int = 0x100_0000;
const PROT_READ: c_int = 1;
const PROT_WRITE: c_int = 2;
const MAP_SHARED: c_int = 1;
const MAP_PRIVATE: c_int = 2;
const MAP_NORESERVE: c_int = 0x4000;
const MAP_FIXED: c_int = 0x10;
#[cfg(all(any(target_os = "linux", target_os = "android"), target_arch = "aarch64"))]
const SYS_MEMFD_CREATE: c_long = 279;
#[cfg(not(all(any(target_os = "linux", target_os = "android"), target_arch = "aarch64")))]
const SYS_MEMFD_CREATE: c_long = 319;
#[cfg(all(any(target_os = "linux", target_os = "android"), target_arch = "aarch64"))]
const SYS_SECCOMP: c_long = 277;
#[cfg(not(all(any(target_os = "linux", target_os = "android"), target_arch = "aarch64")))]
const SYS_SECCOMP: c_long = 317;
const MFD_CLOEXEC: c_long = 1;

fn errno() -> i64 {
    #[cfg(target_os = "linux")]
    { unsafe { *__errno_location() as i64 } }
    #[cfg(target_os = "android")]
    { unsafe { *__errno() as i64 } }
    #[cfg(any(target_os = "macos", target_os = "ios", target_os = "freebsd"))]
    { unsafe { *__error() as i64 } }
    #[cfg(not(any(target_os = "linux", target_os = "android", target_os = "macos", target_os = "ios", target_os = "freebsd")))]
    { 0 }
}

struct Region {
    ptr: usize,
    len: usize,
    fd: c_int,
    /// Set for copy-on-write views of a snapshot file (mem-open).
    source: Option<CString>,
    /// Ranges mapped from a delta file over the base (mem-apply!).
    overlays: Vec<(usize, usize)>,
}

static REGIONS: Mutex<Vec<Option<Region>>> = Mutex::new(Vec::new());

fn add_region(r: Region) -> i64 {
    let mut rs = REGIONS.lock().unwrap();
    if let Some(i) = rs.iter().position(|s| s.is_none()) {
        rs[i] = Some(r);
        return i as i64;
    }
    rs.push(Some(r));
    (rs.len() - 1) as i64
}

/// Run `f` on the bytes `[off, off+n)` of region `id`, or fail if out of range.
fn with_span<T>(id: i64, off: i64, n: usize, f: impl FnOnce(*mut u8) -> T) -> Result<T, String> {
    let rs = REGIONS.lock().unwrap();
    let r = rs
        .get(id as usize)
        .and_then(|o| o.as_ref())
        .ok_or_else(|| format!("ec.kvm: no memory region {}", id))?;
    if off < 0 || (off as u128) + (n as u128) > r.len as u128 {
        return Err(format!("ec.kvm: span {}+{} outside region {} of {} bytes", off, n, id, r.len));
    }
    Ok(f((r.ptr + off as usize) as *mut u8))
}

fn int_arg(args: &[Value], i: usize, name: &str) -> Result<i64, String> {
    args.get(i).and_then(|v| v.as_int()).ok_or_else(|| format!("{} expects an integer argument {}", name, i + 1))
}

/// Bytes, heap strings and inline short strings all count as bytes.
fn bytes_arg(args: &[Value], i: usize, name: &str) -> Result<Vec<u8>, String> {
    let v = args.get(i).ok_or_else(|| format!("{} expects bytes as argument {}", name, i + 1))?;
    if let Some(b) = v.as_bytes() {
        return Ok(b.to_vec());
    }
    if v.is_short_str() {
        let (buf, len) = v.short_str_bytes();
        return Ok(buf[..len].to_vec());
    }
    Err(format!("{} expects bytes as argument {}", name, i + 1))
}

fn map_region(len: usize, prot: c_int, flags: c_int, fd: c_int) -> Result<usize, String> {
    let p = unsafe { mmap(std::ptr::null_mut(), len, prot, flags, fd, 0) };
    if p as isize == -1 {
        return Err(format!("ec.kvm: mmap of {} bytes failed (errno {})", len, errno()));
    }
    Ok(p as usize)
}

fn path_arg(args: &[Value], i: usize, name: &str) -> Result<CString, String> {
    let s = value_to_string_loose(args.get(i).ok_or_else(|| format!("{} expects a path", name))?);
    CString::new(s).map_err(|_| format!("{}: path contains NUL", name))
}

pub fn dispatch(name: &str, args: &[Value]) -> Result<Option<Value>, String> {
    let v = match name {
        // (ec.kvm/open path) / (ec.kvm/open path :create) / (ec.kvm/open path :readonly) -> fd or -errno
        "ec.kvm/open" => {
            let p = path_arg(args, 0, name)?;
            let mode = args.get(1).map(|v| value_to_string_loose(v).trim_start_matches(':').to_string());
            let fd = match mode.as_deref() {
                Some("create") => unsafe { open(p.as_ptr(), O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600 as c_int) },
                Some("readonly") => unsafe { open(p.as_ptr(), O_RDONLY | O_CLOEXEC, 0o600 as c_int) },
                _ => {
                    let mut fd = unsafe { open(p.as_ptr(), O_RDWR | O_CLOEXEC, 0o600 as c_int) };
                    if fd < 0 {
                        fd = unsafe { open(p.as_ptr(), O_RDONLY | O_CLOEXEC) };
                    }
                    fd
                }
            };
            Value::int(if fd < 0 { -errno() } else { fd as i64 })
        }
        "ec.kvm/close" => {
            let fd = int_arg(args, 0, name)?;
            Value::int(unsafe { close(fd as c_int) } as i64)
        }
        "ec.kvm/fsync" => {
            let fd = int_arg(args, 0, name)? as c_int;
            let r = unsafe { fsync(fd) };
            Value::int(if r < 0 { -errno() } else { 0 })
        }
        "ec.kvm/set-nonblock!" => {
            let fd = int_arg(args, 0, name)? as c_int;
            let fl = unsafe { fcntl(fd, F_GETFL) };
            if fl < 0 {
                Value::int(-errno())
            } else {
                let r = unsafe { fcntl(fd, F_SETFL, fl | O_NONBLOCK) };
                Value::int(if r < 0 { -errno() } else { 0 })
            }
        }
        // (ec.kvm/write-nb fd bytes) -> bytes written, 0 on EAGAIN, or -errno.
        "ec.kvm/write-nb" => {
            let fd = int_arg(args, 0, name)? as c_int;
            let b = bytes_arg(args, 1, name)?;
            let r = unsafe { write(fd, b.as_ptr() as *const c_void, b.len()) };
            if r < 0 {
                let e = errno();
                if e == EAGAIN_ERRNO { Value::int(0) } else { Value::int(-e) }
            } else {
                Value::int(r as i64)
            }
        }
        // (ec.kvm/ioctl fd req int) -> ret | -errno
        // (ec.kvm/ioctl fd req bytes) -> [ret bytes-after-call]
        "ec.kvm/ioctl" => {
            let fd = int_arg(args, 0, name)? as c_int;
            let req = int_arg(args, 1, name)? as c_ulong;
            match args.get(2) {
                Some(a) if a.as_bytes().is_some() || a.is_short_str() => {
                    let mut buf = bytes_arg(args, 2, name)?;
                    let r = unsafe { ioctl(fd, req, buf.as_mut_ptr()) };
                    let r = if r < 0 { -errno() } else { r as i64 };
                    Value::vec(vec![Value::int(r), Value::bytes(&buf)])
                }
                other => {
                    let arg = other.and_then(|v| v.as_int()).unwrap_or(0) as c_ulong;
                    let r = unsafe { ioctl(fd, req, arg) };
                    Value::int(if r < 0 { -errno() } else { r as i64 })
                }
            }
        }
        // (ec.kvm/mem-new size) -> region id; anonymous memfd, MAP_SHARED.
        "ec.kvm/mem-new" => {
            let len = int_arg(args, 0, name)? as usize;
            let tag = CString::new("ecvm-ram").unwrap();
            let fd = unsafe { syscall(SYS_MEMFD_CREATE, tag.as_ptr(), MFD_CLOEXEC) } as c_int;
            if fd < 0 || unsafe { ftruncate(fd, len as i64) } != 0 {
                return Err(format!("ec.kvm/mem-new: memfd of {} bytes failed (errno {})", len, errno()));
            }
            let ptr = map_region(len, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_NORESERVE, fd)?;
            Value::int(add_region(Region { ptr, len, fd, source: None, overlays: Vec::new() }))
        }
        // (ec.kvm/mem-open path size) -> region id; copy-on-write view of a file.
        // This is snapshot restore: N VMs map one file and diverge page by page.
        "ec.kvm/mem-open" => {
            let p = path_arg(args, 0, name)?;
            let len = int_arg(args, 1, name)? as usize;
            let fd = unsafe { open(p.as_ptr(), O_RDONLY | O_CLOEXEC) };
            if fd < 0 {
                return Err(format!("ec.kvm/mem-open: cannot open {:?} (errno {})", p, errno()));
            }
            let ptr = map_region(len, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_NORESERVE, fd)?;
            Value::int(add_region(Region { ptr, len, fd, source: Some(p), overlays: Vec::new() }))
        }
        // (ec.kvm/mem-mmap fd size) -> region id; e.g. a vCPU's kvm_run page.
        "ec.kvm/mem-mmap" => {
            let fd = int_arg(args, 0, name)? as c_int;
            let len = int_arg(args, 1, name)? as usize;
            let ptr = map_region(len, PROT_READ | PROT_WRITE, MAP_SHARED, fd)?;
            Value::int(add_region(Region { ptr, len, fd: -1, source: None, overlays: Vec::new() }))
        }
        "ec.kvm/mem-free" => {
            let id = int_arg(args, 0, name)?;
            let mut rs = REGIONS.lock().unwrap();
            if let Some(slot) = rs.get_mut(id as usize) {
                if let Some(r) = slot.take() {
                    unsafe {
                        munmap(r.ptr as *mut c_void, r.len);
                        if r.fd >= 0 {
                            close(r.fd);
                        }
                    }
                }
            }
            Value::bool(true)
        }
        // Host address of a region, for KVM_SET_USER_MEMORY_REGION only.
        "ec.kvm/mem-addr" => {
            let id = int_arg(args, 0, name)?;
            Value::int(with_span(id, 0, 0, |p| p as i64)?)
        }
        // The base file a copy-on-write region was mapped from, or nil.
        "ec.kvm/mem-source" => {
            let id = int_arg(args, 0, name)?;
            let rs = REGIONS.lock().unwrap();
            let r = rs.get(id as usize).and_then(|o| o.as_ref()).ok_or("ec.kvm/mem-source: no region")?;
            match &r.source {
                Some(p) => Value::string(&p.to_string_lossy()),
                None => Value::nil(),
            }
        }
        // (ec.kvm/mem-apply! id delta-path) — copy a delta's data extents into
        // the region at the same offsets. -> bytes applied.
        // (ec.kvm/mem-apply! id delta-path) — map a delta's data extents over
        // the region (MAP_PRIVATE|MAP_FIXED at the same offsets). Nothing is
        // copied: a page is read only when the guest touches it. -> bytes mapped.
        "ec.kvm/mem-apply!" => {
            let id = int_arg(args, 0, name)?;
            let p = path_arg(args, 1, name)?;
            let fd = unsafe { open(p.as_ptr(), O_RDONLY | O_CLOEXEC) };
            if fd < 0 {
                return Err(format!("ec.kvm/mem-apply!: cannot open {:?} (errno {})", p, errno()));
            }
            // Extents come from the snapshot's state when known; otherwise ask
            // the filesystem (slow on a freshly written btrfs file).
            let given: Option<Vec<(usize, usize)>> = args.get(2).and_then(|v| v.as_heap()).and_then(|h| match &h.payload {
                crate::value::HeapPayload::Vec(xs) => Some(xs.iter().filter_map(|e| match e.as_heap().map(|h| &h.payload) {
                    Some(crate::value::HeapPayload::Vec(p)) if p.len() == 2 => Some((p[0].as_int()? as usize, p[1].as_int()? as usize)),
                    _ => None,
                }).collect()),
                _ => None,
            });
            let mut rs = REGIONS.lock().unwrap();
            let r = rs.get_mut(id as usize).and_then(|o| o.as_mut()).ok_or("ec.kvm/mem-apply!: no region")?;
            let mut off: i64 = 0;
            let mut total = 0i64;
            let mut queue = given.map(|g| g.into_iter());
            loop {
                let (start, len) = if let Some(q) = queue.as_mut() {
                    match q.next() {
                        Some(e) => e,
                        None => break,
                    }
                } else {
                    let data = unsafe { lseek(fd, off, SEEK_DATA) };
                    if data < 0 || data as usize >= r.len {
                        break;
                    }
                    let hole = unsafe { lseek(fd, data, SEEK_HOLE) }.min(r.len as i64);
                    (data as usize, (hole - data) as usize)
                };
                if start % PAGE != 0 || len % PAGE != 0 || start + len > r.len {
                    unsafe { close(fd) };
                    return Err("ec.kvm/mem-apply!: extent outside the region or not page aligned".into());
                }
                let data = start as i64;
                let hole = (start + len) as i64;
                let want = (r.ptr + start) as *mut c_void;
                let got = unsafe { mmap(want, len, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_FIXED | MAP_NORESERVE, fd, data) };
                if got != want {
                    unsafe { close(fd) };
                    return Err(format!("ec.kvm/mem-apply!: overlay mmap failed (errno {})", errno()));
                }
                r.overlays.push((start, len));
                total += len as i64;
                off = hole;
            }
            unsafe { close(fd) };
            Value::int(total)
        }
        "ec.kvm/mem-len" => {
            let id = int_arg(args, 0, name)?;
            let rs = REGIONS.lock().unwrap();
            let r = rs.get(id as usize).and_then(|o| o.as_ref()).ok_or("ec.kvm/mem-len: no region")?;
            Value::int(r.len as i64)
        }
        "ec.kvm/mem-read" => {
            let (id, off, n) = (int_arg(args, 0, name)?, int_arg(args, 1, name)?, int_arg(args, 2, name)? as usize);
            with_span(id, off, n, |p| Value::bytes(unsafe { std::slice::from_raw_parts(p, n) }))?
        }
        "ec.kvm/mem-write!" => {
            let (id, off) = (int_arg(args, 0, name)?, int_arg(args, 1, name)?);
            let b = bytes_arg(args, 2, name)?;
            with_span(id, off, b.len(), |p| unsafe { std::ptr::copy_nonoverlapping(b.as_ptr(), p, b.len()) })?;
            Value::int(b.len() as i64)
        }
        "ec.kvm/mem-zero!" => {
            let (id, off, n) = (int_arg(args, 0, name)?, int_arg(args, 1, name)?, int_arg(args, 2, name)? as usize);
            with_span(id, off, n, |p| unsafe { std::ptr::write_bytes(p, 0, n) })?;
            Value::int(n as i64)
        }
        "ec.kvm/mem-u8" | "ec.kvm/mem-u16" | "ec.kvm/mem-u32" | "ec.kvm/mem-u64" => {
            let n = width(name);
            let (id, off) = (int_arg(args, 0, name)?, int_arg(args, 1, name)?);
            with_span(id, off, n, |p| {
                let mut b = [0u8; 8];
                unsafe { std::ptr::copy_nonoverlapping(p, b.as_mut_ptr(), n) };
                Value::int(u64::from_le_bytes(b) as i64)
            })?
        }
        "ec.kvm/mem-put-u8!" | "ec.kvm/mem-put-u16!" | "ec.kvm/mem-put-u32!" | "ec.kvm/mem-put-u64!" => {
            let n = width(name);
            let (id, off, x) = (int_arg(args, 0, name)?, int_arg(args, 1, name)?, int_arg(args, 2, name)?);
            let b = (x as u64).to_le_bytes();
            with_span(id, off, n, |p| unsafe { std::ptr::copy_nonoverlapping(b.as_ptr(), p, n) })?;
            Value::int(x)
        }
        // (ec.kvm/mem-pread! id off fd file-off n) -> bytes read | -errno
        "ec.kvm/mem-pread!" => {
            let (id, off, fd, foff, n) = io_args(args, name)?;
            with_span(id, off, n, |p| {
                let r = unsafe { pread(fd, p as *mut c_void, n, foff) };
                Value::int(if r < 0 { -errno() } else { r as i64 })
            })?
        }
        "ec.kvm/mem-pwrite" => {
            let (id, off, fd, foff, n) = io_args(args, name)?;
            with_span(id, off, n, |p| {
                let r = unsafe { pwrite(fd, p as *const c_void, n, foff) };
                Value::int(if r < 0 { -errno() } else { r as i64 })
            })?
        }
        // (ec.kvm/mem-save id path) — whole region to a file. All-zero pages
        // are skipped so the file stays sparse.
        "ec.kvm/mem-save" => {
            let id = int_arg(args, 0, name)?;
            let p = path_arg(args, 1, name)?;
            let rs = REGIONS.lock().unwrap();
            let r = rs.get(id as usize).and_then(|o| o.as_ref()).ok_or("ec.kvm/mem-save: no region")?;
            // -> [bytes-written [[offset length] ...]]: the extents let a restore
            // map the delta without asking the filesystem where its data is.
            let (n, ex) = save_region(r, &p)?;
            Value::vec(vec![
                Value::int(n),
                Value::vec(ex.into_iter().map(|(o, l)| Value::vec(vec![Value::int(o as i64), Value::int(l as i64)])).collect()),
            ])
        }
        // (ec.kvm/pread fd off n) -> bytes (short at EOF)
        "ec.kvm/pread" => {
            let (fd, off, n) = (int_arg(args, 0, name)? as c_int, int_arg(args, 1, name)?, int_arg(args, 2, name)? as usize);
            let mut buf = vec![0u8; n];
            let r = unsafe { pread(fd, buf.as_mut_ptr() as *mut c_void, n, off) };
            if r < 0 {
                return Err(format!("ec.kvm/pread: errno {}", errno()));
            }
            Value::bytes(&buf[..r as usize])
        }
        "ec.kvm/fsize" => {
            let fd = int_arg(args, 0, name)? as c_int;
            let n = unsafe { lseek(fd, 0, 2) };
            Value::int(if n < 0 { -errno() } else { n })
        }
        // (ec.kvm/kick-setup run-region [vcpu-idx]) — arm immediate_exit kicks for this vCPU thread.
        "ec.kvm/kick-setup" => {
            let id = int_arg(args, 0, name)?;
            let slot = args.get(1).and_then(|v| v.as_int()).unwrap_or(0) as usize;
            if slot >= MAX_VCPUS {
                return Err(format!("ec.kvm/kick-setup: vcpu index {} >= {}", slot, MAX_VCPUS));
            }
            let p = with_span(id, 1, 1, |p| p as usize)?;
            KICK_FLAGS[slot].store(p, Ordering::SeqCst);
            VCPU_THREADS[slot].store(unsafe { pthread_self() } as u64, Ordering::SeqCst);
            // No SA_RESTART: KVM_RUN returns EINTR.
            let act = SigAction { handler: on_kick as *const () as usize, mask: [0; 16], flags: 0, restorer: 0 };
            unsafe {
                sigaction(SIGUSR1, &act, std::ptr::null_mut());
            }
            Value::bool(true)
        }
        "ec.kvm/kick-clear!" => {
            let slot = args.first().and_then(|v| v.as_int()).unwrap_or(0) as usize;
            if slot < MAX_VCPUS {
                VCPU_THREADS[slot].store(0, Ordering::SeqCst);
                KICK_FLAGS[slot].store(0, Ordering::SeqCst);
            }
            Value::bool(true)
        }
        "ec.kvm/kick!" => {
            let slot = args.first().and_then(|v| v.as_int()).unwrap_or(0) as usize;
            kick_slot(slot);
            Value::bool(true)
        }
        "ec.kvm/kick-all!" => {
            for slot in 0..MAX_VCPUS {
                if VCPU_THREADS[slot].load(Ordering::SeqCst) != 0 {
                    kick_slot(slot);
                }
            }
            Value::bool(true)
        }
        // (ec.kvm/mutex-new) -> lock id
        "ec.kvm/mutex-new" => {
            let mut locks = LOCKS.lock().unwrap();
            let id = locks.len() as i64;
            locks.push(Arc::new(NativeLock { held: Mutex::new(false), cv: Condvar::new() }));
            Value::int(id)
        }
        "ec.kvm/mutex-lock!" => {
            let id = int_arg(args, 0, name)? as usize;
            let lock = {
                let locks = LOCKS.lock().unwrap();
                locks.get(id).cloned().ok_or_else(|| format!("ec.kvm/mutex-lock!: no mutex {}", id))?
            };
            let mut guard = lock.held.lock().unwrap();
            while *guard {
                guard = lock.cv.wait(guard).unwrap();
            }
            *guard = true;
            Value::bool(true)
        }
        "ec.kvm/mutex-unlock!" => {
            let id = int_arg(args, 0, name)? as usize;
            let lock = {
                let locks = LOCKS.lock().unwrap();
                locks.get(id).cloned().ok_or_else(|| format!("ec.kvm/mutex-unlock!: no mutex {}", id))?
            };
            let mut guard = lock.held.lock().unwrap();
            *guard = false;
            lock.cv.notify_one();
            Value::bool(true)
        }
        // (ec.kvm/kick-on-readable fd-or-fds) -> rearm-fd. A watcher thread kicks
        // vCPU 0 when any watched fd is readable, then waits for (ec.kvm/kick-rearm r)
        // so unread input does not cause a kick storm.
        "ec.kvm/kick-on-readable" => {
            let mut fds: Vec<c_int> = Vec::new();
            match args.first() {
                Some(v) if v.as_int().is_some() => fds.push(v.as_int().unwrap() as c_int),
                Some(v) => {
                    if let Some(h) = v.as_heap() {
                        if let crate::value::HeapPayload::Vec(xs) = &h.payload {
                            for x in xs {
                                if let Some(fd) = x.as_int() {
                                    fds.push(fd as c_int);
                                }
                            }
                        }
                    }
                }
                None => return Err("ec.kvm/kick-on-readable expects an fd or vector of fds".into()),
            }
            if fds.is_empty() {
                return Err("ec.kvm/kick-on-readable expects at least one fd".into());
            }
            let mut p = [0 as c_int; 2];
            if unsafe { make_pipe_cloexec(&mut p) } != 0 {
                return Err(format!("ec.kvm/kick-on-readable: pipe failed (errno {})", errno()));
            }
            let (rearm_r, rearm_w) = (p[0], p[1]);
            std::thread::spawn(move || {
                let mut active_fds = fds;
                loop {
                    if active_fds.is_empty() {
                        unsafe { close(rearm_r) };
                        return;
                    }
                    let mut pfds: Vec<PollFd> = active_fds
                        .iter()
                        .map(|&fd| PollFd { fd, events: POLLIN, revents: 0 })
                        .collect();
                    if unsafe { poll(pfds.as_mut_ptr(), pfds.len() as c_ulong, -1) } < 0 {
                        continue;
                    }
                    kick_slot(0);
                    // Remove fds that hung up/errored after delivering one final kick.
                    active_fds.retain(|&fd| {
                        pfds.iter()
                            .find(|pf| pf.fd == fd)
                            .map(|pf| (pf.revents & !POLLIN) == 0)
                            .unwrap_or(false)
                    });
                    if active_fds.is_empty() {
                        unsafe { close(rearm_r) };
                        return;
                    }
                    let mut b = [0u8; 1];
                    if unsafe { read(rearm_r, b.as_mut_ptr() as *mut c_void, 1) } <= 0 {
                        unsafe { close(rearm_r) };
                        return;
                    }
                }
            });
            Value::int(rearm_w as i64)
        }
        "ec.kvm/kick-rearm" => {
            let fd = int_arg(args, 0, name)? as c_int;
            let b = [1u8];
            Value::int(unsafe { write(fd, b.as_ptr() as *const c_void, 1) } as i64)
        }
        // (ec.kvm/read-nb fd max) -> bytes, empty when nothing is ready.
        "ec.kvm/read-nb" => {
            let fd = int_arg(args, 0, name)? as c_int;
            let max = int_arg(args, 1, name)? as usize;
            let mut pf = PollFd { fd, events: POLLIN, revents: 0 };
            if unsafe { poll(&mut pf, 1, 0) } <= 0 {
                return Ok(Some(Value::bytes(&[])));
            }
            let mut buf = vec![0u8; max];
            let r = unsafe { read(fd, buf.as_mut_ptr() as *mut c_void, max) };
            if r == 0 {
                return Ok(Some(Value::keyword("eof")));
            }
            Value::bytes(&buf[..r.max(0) as usize])
        }
        "ec.kvm/pwrite" => {
            let fd = int_arg(args, 0, name)? as c_int;
            let off = int_arg(args, 1, name)?;
            let b = bytes_arg(args, 2, name)?;
            let r = unsafe { pwrite(fd, b.as_ptr() as *const c_void, b.len(), off) };
            Value::int(if r < 0 { -errno() } else { r as i64 })
        }
        "ec.kvm/ftruncate" => {
            let fd = int_arg(args, 0, name)? as c_int;
            let len = int_arg(args, 1, name)?;
            Value::int(unsafe { ftruncate(fd, len) } as i64)
        }
        // (ec.kvm/copy-range in-fd in-off out-fd out-off len) -> bytes copied.
        // copy_file_range: a reflink on btrfs/xfs, in-kernel copy elsewhere.
        "ec.kvm/copy-range" => {
            let fin = int_arg(args, 0, name)? as c_int;
            let mut oin = int_arg(args, 1, name)?;
            let fout = int_arg(args, 2, name)? as c_int;
            let mut oout = int_arg(args, 3, name)?;
            let mut left = int_arg(args, 4, name)? as usize;
            let mut total = 0i64;
            while left > 0 {
                #[cfg(any(target_os = "linux", target_os = "android"))]
                let r = unsafe { copy_file_range(fin, &mut oin, fout, &mut oout, left, 0) };
                #[cfg(not(any(target_os = "linux", target_os = "android")))]
                let r: isize = -1;
                if r <= 0 {
                    // Fallback for filesystems or kernels without support.
                    let mut buf = vec![0u8; left.min(1 << 20)];
                    let n = unsafe { pread(fin, buf.as_mut_ptr() as *mut c_void, buf.len(), oin) };
                    if n <= 0 {
                        break;
                    }
                    let w = unsafe { pwrite(fout, buf.as_ptr() as *const c_void, n as usize, oout) };
                    if w != n {
                        return Err(format!("ec.kvm/copy-range: write failed (errno {})", errno()));
                    }
                    oin += n as i64;
                    oout += n as i64;
                    left -= n as usize;
                    total += n as i64;
                    continue;
                }
                left -= r as usize;
                total += r as i64;
            }
            Value::int(total)
        }
        // (ec.kvm/spawn ["prog" "arg" ...]) -> [pid stdin-fd stdout-fd]
        // Spawned via the immortal ecvm-reaper thread with setpgid(0,0),
        // PR_SET_PDEATHSIG(SIGKILL) and pidfd auto-reaping so zombie processes
        // and orphaned children are structurally impossible.
        "ec.kvm/spawn" => {
            let argv: Vec<String> = match args.first().and_then(|v| v.as_heap()) {
                Some(h) => match &h.payload {
                    crate::value::HeapPayload::Vec(xs) => xs.iter().map(value_to_string_loose).collect(),
                    _ => Vec::new(),
                },
                None => Vec::new(),
            };
            if argv.is_empty() {
                return Err("ec.kvm/spawn expects a non-empty argv vector".into());
            }
            let client = reaper_client();
            let (rtx, rrx) = std::sync::mpsc::sync_channel(1);
            client
                .tx
                .lock()
                .unwrap()
                .send(ReaperCmd::Spawn { argv, reply: rtx })
                .map_err(|_| "ec.kvm/spawn: reaper thread stopped".to_string())?;
            reaper_wake(client);
            let (pid, sin, sout) = rrx
                .recv()
                .map_err(|_| "ec.kvm/spawn: reaper dropped reply".to_string())??;
            Value::vec(vec![Value::int(pid as i64), Value::int(sin as i64), Value::int(sout as i64)])
        }
        // (ec.kvm/reap pid) -> exit status, or nil while it still runs.
        // Children spawned by ec.kvm/spawn are already reaped in the kernel by
        // ecvm-reaper the instant they exit; this returns their cached status.
        "ec.kvm/reap" => {
            let pid = int_arg(args, 0, name)? as c_int;
            if let Some(st) = take_reaped(pid) {
                Value::int(st as i64)
            } else if is_active_spawned(pid) {
                Value::nil()
            } else {
                let mut st: c_int = 0;
                let r = unsafe { waitpid(pid, &mut st, WNOHANG) };
                if r == pid { Value::int(st as i64) } else { Value::nil() }
            }
        }
        // (ec.kvm/kill-tree pid [sig]) -> bool. Signals the child's process
        // group (-pid) and the child itself via its race-free pidfd.
        "ec.kvm/kill-tree" => {
            let pid = int_arg(args, 0, name)? as c_int;
            let sig = args.get(1).and_then(|v| v.as_int()).unwrap_or(SIGKILL as i64) as c_int;
            if is_active_spawned(pid) {
                let client = reaper_client();
                let (rtx, rrx) = std::sync::mpsc::sync_channel(1);
                let sent = client
                    .tx
                    .lock()
                    .unwrap()
                    .send(ReaperCmd::KillTree { pid, sig, reply: rtx })
                    .is_ok();
                if sent {
                    reaper_wake(client);
                    Value::bool(rrx.recv().unwrap_or(false))
                } else {
                    Value::bool(false)
                }
            } else {
                // Already reaped or unknown: never signal an already-reaped pid (PID reuse risk).
                Value::bool(false)
            }
        }
        // (ec.kvm/reap-orphans) -> [[pid status] ...]: non-blocking sweep of
        // any adopted subreaper orphans.
        "ec.kvm/reap-orphans" => {
            let mut out = Vec::new();
            loop {
                let mut st: c_int = 0;
                let r = unsafe { waitpid(-1, &mut st, WNOHANG) };
                if r <= 0 {
                    break;
                }
                if is_active_spawned(r) {
                    record_reaped(r, st);
                }
                out.push(Value::vec(vec![Value::int(r as i64), Value::int(st as i64)]));
            }
            Value::vec(out)
        }
        // (ec.kvm/die-with-parent! [expected-ppid]) -> bool. Arms
        // PR_SET_PDEATHSIG(SIGKILL) so this process cannot outlive its parent.
        "ec.kvm/die-with-parent!" => {
            #[cfg(any(target_os = "linux", target_os = "android"))]
            {
                let expected = args.first().and_then(|v| v.as_int()).map(|x| x as c_int);
                let r = unsafe { prctl(PR_SET_PDEATHSIG, SIGKILL as c_ulong, 0, 0, 0) };
                if r == 0 {
                    if let Some(ppid) = expected {
                        if unsafe { getppid() } != ppid {
                            unsafe { _exit(137) };
                        }
                    }
                }
                Value::bool(r == 0)
            }
            #[cfg(not(any(target_os = "linux", target_os = "android")))]
            {
                Value::bool(false)
            }
        }
        // (ec.kvm/spawned-count) -> live children currently tracked by ecvm-reaper.
        "ec.kvm/spawned-count" => Value::int(active_spawned_count() as i64),
        // (ec.kvm/seccomp! bpf-bytes) — install a classic-BPF seccomp filter
        // (built in Enchant) on every thread of this process (TSYNC), after
        // setting no_new_privs. Irreversible.
        "ec.kvm/seccomp!" => {
            let prog = bytes_arg(args, 0, name)?;
            if prog.len() % 8 != 0 || prog.is_empty() || prog.len() / 8 > 4096 {
                return Err("ec.kvm/seccomp!: program must be 1..4096 8-byte instructions".into());
            }
            #[repr(C)]
            struct SockFprog {
                len: u16,
                filter: *const u8,
            }
            let fp = SockFprog { len: (prog.len() / 8) as u16, filter: prog.as_ptr() };
            unsafe {
                if prctl_nnp() != 0 {
                    return Err(format!("ec.kvm/seccomp!: no_new_privs failed (errno {})", errno()));
                }
                // seccomp(SECCOMP_SET_MODE_FILTER, SECCOMP_FILTER_FLAG_TSYNC, &prog)
                let r = syscall(SYS_SECCOMP, 1 as c_long, 1 as c_long, &fp as *const SockFprog);
                if r != 0 {
                    return Err(format!("ec.kvm/seccomp!: filter rejected ({} errno {})", r, errno()));
                }
            }
            Value::bool(true)
        }
        // (ec.kvm/eventfd) -> non-blocking eventfd, for ioeventfd/irqfd/vhost.
        "ec.kvm/eventfd" => {
            #[cfg(any(target_os = "linux", target_os = "android"))]
            { Value::int(unsafe { eventfd(0, 0o4000 | 0o2000000) } as i64) }
            #[cfg(not(any(target_os = "linux", target_os = "android")))]
            { Value::int(-1) }
        }
        // AF_VSOCK stream sockets. CID 2 is the host; a guest is reached by its CID.
        // (ec.kvm/vsock-listen port) -> fd (non-blocking)
        "ec.kvm/vsock-listen" => {
            let port = int_arg(args, 0, name)? as u32;
            let cid = args.get(1).and_then(|v| v.as_int()).unwrap_or(-1) as u32; // VMADDR_CID_ANY
            let fd = unsafe { socket(AF_VSOCK, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0) };
            if fd < 0 {
                return Err(format!("ec.kvm/vsock-listen: socket (errno {})", errno()));
            }
            let sa = sockaddr_vm(cid, port);
            if unsafe { bind(fd, sa.as_ptr() as *const c_void, 16) } != 0 || unsafe { listen(fd, 128) } != 0 {
                let e = errno();
                unsafe { close(fd) };
                return Err(format!("ec.kvm/vsock-listen {}: errno {}", port, e));
            }
            Value::int(fd as i64)
        }
        // (ec.kvm/vsock-connect cid port) -> fd (blocking connect, then non-blocking)
        "ec.kvm/vsock-connect" => {
            let cid = int_arg(args, 0, name)? as u32;
            let port = int_arg(args, 1, name)? as u32;
            let fd = unsafe { socket(AF_VSOCK, SOCK_STREAM | SOCK_CLOEXEC, 0) };
            if fd < 0 {
                return Err(format!("ec.kvm/vsock-connect: socket (errno {})", errno()));
            }
            let sa = sockaddr_vm(cid, port);
            if unsafe { connect(fd, sa.as_ptr() as *const c_void, 16) } != 0 {
                let e = errno();
                unsafe { close(fd) };
                return Err(format!("ec.kvm/vsock-connect {}:{}: errno {}", cid, port, e));
            }
            unsafe {
                let fl = fcntl(fd, F_GETFL);
                fcntl(fd, F_SETFL, fl | O_NONBLOCK);
            }
            Value::int(fd as i64)
        }
        // (ec.kvm/vsock-accept lfd) -> [fd peer-cid] or nil when none is pending
        "ec.kvm/vsock-accept" => {
            let lfd = int_arg(args, 0, name)? as c_int;
            let mut sa = [0u8; 16];
            let mut len: u32 = 16;
            let fd = unsafe { accept_nb_cloexec(lfd, sa.as_mut_ptr() as *mut c_void, &mut len) };
            if fd < 0 {
                Value::nil()
            } else {
                let cid = u32::from_le_bytes([sa[8], sa[9], sa[10], sa[11]]);
                Value::vec(vec![Value::int(fd as i64), Value::int(cid as i64)])
            }
        }
        // (ec.kvm/resolve host) -> first IPv4 address as a dotted string, or nil.
        "ec.kvm/resolve" => {
            use std::net::ToSocketAddrs;
            let host = value_to_string_loose(args.first().ok_or("ec.kvm/resolve expects a host")?);
            match (host.as_str(), 0u16).to_socket_addrs() {
                Ok(mut it) => match it.find(|a| a.is_ipv4()) {
                    Some(a) => Value::string(&a.ip().to_string()),
                    None => Value::nil(),
                },
                Err(_) => Value::nil(),
            }
        }
        // (ec.kvm/tcp-connect ip port) -> non-blocking fd once connected, or -errno.
        "ec.kvm/tcp-connect" => {
            use std::os::unix::io::IntoRawFd;
            let ip = value_to_string_loose(args.first().ok_or("ec.kvm/tcp-connect expects ip")?);
            let port = int_arg(args, 1, name)? as u16;
            let addr: std::net::SocketAddr = format!("{}:{}", ip, port).parse().map_err(|_| "ec.kvm/tcp-connect: bad address")?;
            match std::net::TcpStream::connect_timeout(&addr, std::time::Duration::from_secs(10)) {
                Ok(s) => {
                    let _ = s.set_nonblocking(true);
                    Value::int(s.into_raw_fd() as i64)
                }
                Err(e) => Value::int(-(e.raw_os_error().unwrap_or(5) as i64)),
            }
        }
        "ec.kvm/write" => {
            let fd = int_arg(args, 0, name)? as c_int;
            let b = bytes_arg(args, 1, name)?;
            Value::int(unsafe { write(fd, b.as_ptr() as *const c_void, b.len()) } as i64)
        }
        // (ec.kvm/read fd max) -> bytes (empty on EOF/EAGAIN)
        "ec.kvm/read" => {
            let fd = int_arg(args, 0, name)? as c_int;
            let max = int_arg(args, 1, name)? as usize;
            let mut buf = vec![0u8; max];
            let r = unsafe { read(fd, buf.as_mut_ptr() as *mut c_void, max) };
            Value::bytes(&buf[..r.max(0) as usize])
        }
        "ec.kvm/now-ns" => {
            let t = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap();
            Value::int(t.as_nanos() as i64)
        }
        "ec.kvm/mono-ns" => {
            static START: std::sync::OnceLock<std::time::Instant> = std::sync::OnceLock::new();
            let s = START.get_or_init(std::time::Instant::now);
            Value::int(s.elapsed().as_nanos() as i64)
        }
        _ => return Ok(None),
    };
    Ok(Some(v))
}

fn width(name: &str) -> usize {
    if name.contains("u8") {
        1
    } else if name.contains("u16") {
        2
    } else if name.contains("u32") {
        4
    } else {
        8
    }
}

fn io_args(args: &[Value], name: &str) -> Result<(i64, i64, c_int, i64, usize), String> {
    Ok((
        int_arg(args, 0, name)?,
        int_arg(args, 1, name)?,
        int_arg(args, 2, name)? as c_int,
        int_arg(args, 3, name)?,
        int_arg(args, 4, name)? as usize,
    ))
}

const SEEK_DATA: c_int = 3;
const SEEK_HOLE: c_int = 4;
const PAGE: usize = 4096;

fn write_page_range(out: c_int, r: &Region, off: usize, n: usize) -> Result<(), String> {
    let mut done = 0usize;
    while done < n {
        let w = unsafe { pwrite(out, (r.ptr + off + done) as *const c_void, n - done, (off + done) as i64) };
        if w <= 0 {
            return Err(format!("ec.kvm/mem-save: write failed (errno {})", errno()));
        }
        done += w as usize;
    }
    Ok(())
}

/// Save a region to `path`, writing only data that exists:
/// - a memfd region: the allocated extents (SEEK_DATA/SEEK_HOLE),
/// - a copy-on-write view of a base file: a delta of just the pages this VM
///   dirtied (anonymous pages in /proc/self/pagemap), holes elsewhere. Restore
///   maps the base again and applies the delta (ec.kvm/mem-apply!), so every
///   fork shares the base's warm page cache instead of a cold copy.
/// Returns the number of bytes written.
fn save_region(r: &Region, path: &CString) -> Result<(i64, Vec<(usize, usize)>), String> {
    let out = unsafe { open(path.as_ptr(), O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600 as c_int) };
    if out < 0 {
        return Err(format!("ec.kvm/mem-save: cannot create {:?} (errno {})", path, errno()));
    }
    let mut written = 0i64;
    let mut extents: Vec<(usize, usize)> = Vec::new();
    let note = |o: usize, len: usize, ex: &mut Vec<(usize, usize)>| {
        if let Some(last) = ex.last_mut() {
            if last.0 + last.1 == o {
                last.1 += len;
                return;
            }
        }
        ex.push((o, len));
    };
    let res = (|| -> Result<(), String> {
        unsafe { ftruncate(out, r.len as i64) };
        match &r.source {
            None => {
                let mut off: i64 = 0;
                loop {
                    let data = unsafe { lseek(r.fd, off, SEEK_DATA) };
                    if data < 0 || data as usize >= r.len {
                        break;
                    }
                    let hole = unsafe { lseek(r.fd, data, SEEK_HOLE) }.min(r.len as i64);
                    write_page_range(out, r, data as usize, (hole - data) as usize)?;
                    note(data as usize, (hole - data) as usize, &mut extents);
                    written += hole - data;
                    off = hole;
                }
            }
            Some(_) => {
                // A delta: only the pages this VM wrote since it was mapped
                // from its base file, at their own offsets (the rest are holes).
                let pm = CString::new("/proc/self/pagemap").unwrap();
                let pfd = unsafe { open(pm.as_ptr(), O_RDONLY | O_CLOEXEC) };
                if pfd < 0 {
                    return Err(format!("ec.kvm/mem-save: pagemap (errno {})", errno()));
                }
                let pages = r.len / PAGE;
                let chunk = 4096usize;
                let mut buf = vec![0u64; chunk];
                let mut i = 0usize;
                while i < pages {
                    let n = chunk.min(pages - i);
                    let off = ((r.ptr / PAGE + i) * 8) as i64;
                    let got = unsafe { pread(pfd, buf.as_mut_ptr() as *mut c_void, n * 8, off) };
                    if got < (n * 8) as isize {
                        unsafe { close(pfd) };
                        return Err("ec.kvm/mem-save: short pagemap read".into());
                    }
                    let mut j = 0usize;
                    while j < n {
                        let e = buf[j];
                        let present = e >> 63 & 1 == 1;
                        let file_or_shared = e >> 61 & 1 == 1;
                        if present && !file_or_shared {
                            // coalesce runs of dirty pages
                            let start = j;
                            while j < n && (buf[j] >> 63 & 1 == 1) && (buf[j] >> 61 & 1 == 0) {
                                j += 1;
                            }
                            let o = (i + start) * PAGE;
                            let len = (j - start) * PAGE;
                            write_page_range(out, r, o, len)?;
                            note(o, len, &mut extents);
                            written += len as i64;
                        } else {
                            j += 1;
                        }
                    }
                    i += n;
                }
                unsafe { close(pfd) };
                // Pages still mapped from an earlier delta look file-backed in
                // pagemap but belong to this VM's state: write them too.
                for &(o, len) in &r.overlays {
                    write_page_range(out, r, o, len)?;
                    written += len as i64;
                }
                // overlays and dirty pages may interleave: merge into one sorted list
                let mut all: Vec<(usize, usize)> = extents.drain(..).chain(r.overlays.iter().cloned()).collect();
                all.sort();
                for (o, len) in all {
                    if let Some(last) = extents.last_mut() {
                        if o <= last.0 + last.1 {
                            let end = (o + len).max(last.0 + last.1);
                            last.1 = end - last.0;
                            continue;
                        }
                    }
                    extents.push((o, len));
                }
            }
        }
        Ok(())
    })();
    unsafe { close(out) };
    res.map(|_| (written, extents))
}
