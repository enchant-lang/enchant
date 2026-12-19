//! `ec.os/*` — Minimal, stateless raw Linux syscall bridge for Enchant PID 1.
//!
//! Zero threads, zero global maps, zero policy, zero external crates.
//! Everything (event loop, supervision, cgroups, Datom state, Nix config,
//! AF_UNIX control plane, in-VM HTTP dashboard) lives in pure Enchant.

use crate::host_ec::value_to_string_loose;
use crate::value::{HeapPayload, Value};
use std::ffi::CString;
use std::os::raw::{c_char, c_int, c_long, c_uint, c_ulong, c_void};
use std::os::unix::io::FromRawFd;
use std::os::unix::process::CommandExt;
use std::process::{Command, Stdio};

#[repr(C)]
struct SigSet([u64; 16]);

#[repr(C)]
struct SignalfdSiginfo {
    ssi_signo: u32,
    _rest: [u8; 124],
}

#[repr(C)]
struct PollFd {
    fd: c_int,
    events: i16,
    revents: i16,
}

#[cfg(any(target_os = "linux", target_os = "android"))]
#[repr(C)]
struct SockAddrUn {
    sun_family: u16,
    sun_path: [u8; 108],
}

#[cfg(not(any(target_os = "linux", target_os = "android")))]
#[repr(C)]
struct SockAddrUn {
    sun_len: u8,
    sun_family: u8,
    sun_path: [u8; 104],
}

fn make_un(path: &str) -> Result<(SockAddrUn, u32), String> {
    let bytes = path.as_bytes();
    #[cfg(any(target_os = "linux", target_os = "android"))]
    {
        if bytes.len() >= 108 {
            return Err("unix path too long".into());
        }
        let mut sa = SockAddrUn { sun_family: 1, sun_path: [0; 108] };
        sa.sun_path[..bytes.len()].copy_from_slice(bytes);
        Ok((sa, (2 + bytes.len() + 1) as u32))
    }
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    {
        if bytes.len() >= 104 {
            return Err("unix path too long".into());
        }
        let len = (2 + bytes.len() + 1) as u8;
        let mut sa = SockAddrUn { sun_len: len, sun_family: 1, sun_path: [0; 104] };
        sa.sun_path[..bytes.len()].copy_from_slice(bytes);
        Ok((sa, len as u32))
    }
}

#[repr(C)]
struct UCred {
    pid: i32,
    uid: u32,
    gid: u32,
}

#[cfg(any(target_os = "linux", target_os = "android"))]
#[repr(C)]
struct IoVec {
    iov_base: *mut c_void,
    iov_len: usize,
}

#[cfg(any(target_os = "linux", target_os = "android"))]
#[repr(C)]
struct MsgHdr {
    msg_name: *mut c_void,
    msg_namelen: u32,
    msg_iov: *mut IoVec,
    msg_iovlen: usize,
    msg_control: *mut c_void,
    msg_controllen: usize,
    msg_flags: c_int,
}

#[cfg(any(target_os = "linux", target_os = "android"))]
#[repr(C)]
struct CMsgHdr {
    cmsg_len: usize,
    cmsg_level: c_int,
    cmsg_type: c_int,
}

#[cfg(any(target_os = "linux", target_os = "android"))]
#[repr(C)]
struct CapHeader {
    version: u32,
    pid: c_int,
}

#[cfg(any(target_os = "linux", target_os = "android"))]
#[repr(C)]
struct RLimit {
    rlim_cur: u64,
    rlim_max: u64,
}

#[cfg(any(target_os = "linux", target_os = "android"))]
#[repr(C)]
#[derive(Clone, Copy)]
struct CapData {
    effective: u32,
    permitted: u32,
    inheritable: u32,
}

#[repr(C)]
struct InotifyEvent {
    wd: c_int,
    mask: u32,
    cookie: u32,
    len: u32,
}

extern "C" {
    fn getpid() -> c_int;
    fn sigemptyset(set: *mut SigSet) -> c_int;
    fn sigaddset(set: *mut SigSet, sig: c_int) -> c_int;
    fn pthread_sigmask(how: c_int, set: *const SigSet, old: *mut SigSet) -> c_int;
    #[cfg(any(target_os = "linux", target_os = "android"))]
    fn signalfd(fd: c_int, mask: *const SigSet, flags: c_int) -> c_int;
    #[cfg(any(target_os = "linux", target_os = "android"))]
    fn inotify_init1(flags: c_int) -> c_int;
    #[cfg(any(target_os = "linux", target_os = "android"))]
    fn inotify_add_watch(fd: c_int, pathname: *const c_char, mask: u32) -> c_int;
    fn read(fd: c_int, buf: *mut c_void, n: usize) -> isize;
    fn write(fd: c_int, buf: *const c_void, n: usize) -> isize;
    fn open(path: *const c_char, flags: c_int, ...) -> c_int;
    fn close(fd: c_int) -> c_int;
    fn fcntl(fd: c_int, cmd: c_int, ...) -> c_int;
    fn poll(fds: *mut PollFd, n: c_ulong, timeout: c_int) -> c_int;
    fn waitpid(pid: c_int, status: *mut c_int, options: c_int) -> c_int;
    fn kill(pid: c_int, sig: c_int) -> c_int;
    fn setsid() -> c_int;
    fn setuid(uid: u32) -> c_int;
    fn setgid(gid: u32) -> c_int;
    fn setgroups(size: usize, list: *const u32) -> c_int;
    fn chown(path: *const c_char, owner: u32, group: u32) -> c_int;
    fn umask(mask: u32) -> u32;
    #[cfg(any(target_os = "linux", target_os = "android"))]
    fn recvmsg(fd: c_int, msg: *mut c_void, flags: c_int) -> isize;
    #[cfg(any(target_os = "linux", target_os = "android"))]
    fn capset(hdr: *mut CapHeader, data: *const CapData) -> c_int;
    #[cfg(any(target_os = "linux", target_os = "android"))]
    fn setrlimit(resource: c_int, rlim: *const RLimit) -> c_int;
    #[cfg(any(target_os = "linux", target_os = "android"))]
    fn execvpe(file: *const c_char, argv: *const *const c_char, envp: *const *const c_char) -> c_int;
    #[cfg(any(target_os = "linux", target_os = "android"))]
    fn prctl(option: c_int, a2: c_ulong, a3: c_ulong, a4: c_ulong, a5: c_ulong) -> c_int;
    fn ioctl(fd: c_int, req: c_ulong, ...) -> c_int;
    #[cfg(any(target_os = "linux", target_os = "android"))]
    fn getsockopt(fd: c_int, level: c_int, opt: c_int, val: *mut c_void, len: *mut u32) -> c_int;
    #[cfg(any(target_os = "linux", target_os = "android"))]
    fn setsockopt(fd: c_int, level: c_int, opt: c_int, val: *const c_void, len: u32) -> c_int;
    #[cfg(any(target_os = "macos", target_os = "ios", target_os = "freebsd", target_os = "openbsd", target_os = "netbsd", target_os = "dragonfly"))]
    fn getpeereid(fd: c_int, euid: *mut u32, egid: *mut u32) -> c_int;
    fn socket(domain: c_int, ty: c_int, proto: c_int) -> c_int;
    fn bind(fd: c_int, addr: *const c_void, len: u32) -> c_int;
    fn sendto(fd: c_int, buf: *const c_void, len: usize, flags: c_int, addr: *const SockAddrUn, alen: u32) -> isize;
    fn recvfrom(fd: c_int, buf: *mut c_void, len: usize, flags: c_int, addr: *mut c_void, alen: *mut u32) -> isize;
    fn dup2(oldfd: c_int, newfd: c_int) -> c_int;
    fn unlink(path: *const c_char) -> c_int;
    #[cfg(any(target_os = "linux", target_os = "android"))]
    fn mount(src: *const c_char, tgt: *const c_char, fs: *const c_char, flags: c_ulong, data: *const c_void) -> c_int;
    #[cfg(any(target_os = "linux", target_os = "android"))]
    fn umount2(tgt: *const c_char, flags: c_int) -> c_int;
    fn sethostname(name: *const c_char, len: usize) -> c_int;
    fn sync();
    #[cfg(any(target_os = "linux", target_os = "android"))]
    fn reboot(cmd: c_int) -> c_int;
    #[cfg(any(target_os = "linux", target_os = "android"))]
    fn syscall(num: c_long, ...) -> c_long;
}

const SIG_BLOCK: c_int = 0;
const SFD_NONBLOCK: c_int = 0o4000;
const SFD_CLOEXEC: c_int = 0o2000000;
const IN_NONBLOCK: c_int = 0o4000;
const IN_CLOEXEC: c_int = 0o2000000;
const IN_MODIFY: u32 = 0x0000_0002;
const WNOHANG: c_int = 1;
const POLLIN: i16 = 1;
const O_RDWR: c_int = 2;
const O_WRONLY: c_int = 1;
#[cfg(any(target_os = "linux", target_os = "android"))]
const O_NONBLOCK: c_int = 0o4000;
#[cfg(not(any(target_os = "linux", target_os = "android")))]
const O_NONBLOCK: c_int = 0x0004;
#[cfg(any(target_os = "linux", target_os = "android"))]
const O_CLOEXEC: c_int = 0o2000000;
#[cfg(not(any(target_os = "linux", target_os = "android")))]
const O_CLOEXEC: c_int = 0x100_0000;
const F_DUPFD: c_int = 0;
const F_SETFD: c_int = 2;
const FD_CLOEXEC: c_int = 1;
const F_GETFL: c_int = 3;
const F_SETFL: c_int = 4;
const PR_SET_KEEPCAPS: c_int = 8;
const PR_SET_CHILD_SUBREAPER: c_int = 36;
const PR_SET_NO_NEW_PRIVS: c_int = 38;
const PR_CAP_AMBIENT: c_int = 47;
const PR_CAP_AMBIENT_RAISE: c_ulong = 2;
const SCM_CREDENTIALS: c_int = 2;
const LINUX_CAPABILITY_VERSION_3: u32 = 0x2008_0522;
const RLIMIT_NOFILE: c_int = 7;
#[cfg(any(target_os = "linux", target_os = "android"))]
const TIOCSCTTY: c_ulong = 0x540E;
#[cfg(not(any(target_os = "linux", target_os = "android")))]
const TIOCSCTTY: c_ulong = 0x2000_7461;
const SOL_SOCKET: c_int = 1;
const SO_PEERCRED: c_int = 17;
const SO_PASSCRED: c_int = 16;
const AF_UNIX: c_int = 1;
const SOCK_DGRAM: c_int = 2;
const SOCK_NONBLOCK: c_int = 0o4000;
const SOCK_CLOEXEC: c_int = 0o2000000;

unsafe fn open_dgram_socket(nonblock: bool) -> c_int {
    #[cfg(any(target_os = "linux", target_os = "android"))]
    {
        let flags = SOCK_DGRAM | SOCK_CLOEXEC | if nonblock { SOCK_NONBLOCK } else { 0 };
        socket(AF_UNIX, flags, 0)
    }
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    {
        let fd = socket(AF_UNIX, SOCK_DGRAM, 0);
        if fd >= 0 {
            let _ = fcntl(fd, F_SETFD, FD_CLOEXEC);
            if nonblock {
                let fl = fcntl(fd, F_GETFL);
                if fl >= 0 {
                    let _ = fcntl(fd, F_SETFL, fl | O_NONBLOCK);
                }
            }
        }
        fd
    }
}

// Syscalls added after Linux 5.1 share one number on every architecture,
// including 32-bit ARM (reMarkable 1 and 2).
const SYS_PIDFD_OPEN: c_long = 434;
const SYS_PIDFD_SEND_SIGNAL: c_long = 424;

const INIT_SIGNALS: &[c_int] = &[1, 2, 10, 12, 15, 17, 30]; // HUP INT USR1 USR2 TERM CHLD PWR

fn init_sigset() -> SigSet {
    let mut s = SigSet([0; 16]);
    unsafe {
        sigemptyset(&mut s);
        for &sig in INIT_SIGNALS {
            sigaddset(&mut s, sig);
        }
    }
    s
}

pub fn init_mode() -> bool {
    (unsafe { getpid() } == 1) || std::env::var_os("ENCHANT_INIT").map_or(false, |v| v == "1")
}

/// Called first in `main` before any thread exists so all threads inherit the mask.
pub fn early_block_signals() {
    if !init_mode() {
        return;
    }
    let s = init_sigset();
    unsafe {
        pthread_sigmask(SIG_BLOCK, &s, std::ptr::null_mut());
    }
}

fn opt(m: &Value, k: &str) -> Option<Value> {
    let v = m.map_get(&Value::keyword(k));
    if v.is_nil() { None } else { Some(v) }
}

fn str_vec(v: &Value) -> Vec<String> {
    let mut out = Vec::new();
    if let Some(h) = v.as_heap() {
        match &h.payload {
            HeapPayload::Vec(xs) => out = xs.iter().map(value_to_string_loose).collect(),
            HeapPayload::Cons(_, _) => {
                let mut cur = v.clone();
                while let Some(ch) = cur.as_heap() {
                    if let HeapPayload::Cons(hd, tl) = &ch.payload {
                        out.push(value_to_string_loose(hd));
                        cur = tl.clone();
                    } else {
                        break;
                    }
                }
            }
            _ => {}
        }
    }
    out
}

fn int_vec(v: &Value) -> Vec<c_int> {
    let mut out = Vec::new();
    if let Some(h) = v.as_heap() {
        match &h.payload {
            HeapPayload::Vec(xs) => {
                for x in xs {
                    if let Some(n) = x.as_int() {
                        out.push(n as c_int);
                    }
                }
            }
            HeapPayload::Cons(_, _) => {
                let mut cur = v.clone();
                while let Some(ch) = cur.as_heap() {
                    if let HeapPayload::Cons(hd, tl) = &ch.payload {
                        if let Some(n) = hd.as_int() {
                            out.push(n as c_int);
                        }
                        cur = tl.clone();
                    } else {
                        break;
                    }
                }
            }
            _ => {}
        }
    }
    out
}

fn parse_cap_num(name: &str) -> Option<u32> {
    let s = name.trim().trim_start_matches(':').to_ascii_uppercase();
    match s.as_str() {
        "CAP_CHOWN" => Some(0),
        "CAP_DAC_OVERRIDE" => Some(1),
        "CAP_DAC_READ_SEARCH" => Some(2),
        "CAP_FOWNER" => Some(3),
        "CAP_FSETID" => Some(4),
        "CAP_KILL" => Some(5),
        "CAP_SETGID" => Some(6),
        "CAP_SETUID" => Some(7),
        "CAP_SETPCAP" => Some(8),
        "CAP_NET_BIND_SERVICE" => Some(10),
        "CAP_NET_BROADCAST" => Some(11),
        "CAP_NET_ADMIN" => Some(12),
        "CAP_NET_RAW" => Some(13),
        "CAP_IPC_LOCK" => Some(14),
        "CAP_SYS_MODULE" => Some(16),
        "CAP_SYS_RAWIO" => Some(17),
        "CAP_SYS_CHROOT" => Some(18),
        "CAP_SYS_PTRACE" => Some(19),
        "CAP_SYS_ADMIN" => Some(21),
        "CAP_SYS_NICE" => Some(23),
        "CAP_SYS_RESOURCE" => Some(24),
        "CAP_SYS_TIME" => Some(25),
        "CAP_AUDIT_WRITE" => Some(29),
        "CAP_BPF" => Some(39),
        _ => s.parse::<u32>().ok().filter(|&n| n < 64),
    }
}

fn clone_exec(spec: &Value) -> Result<Value, String> {
    let argv = str_vec(&opt(spec, "argv").ok_or("ec.os/clone-exec requires :argv")?);
    if argv.is_empty() {
        return Err("ec.os/clone-exec: empty :argv".into());
    }
    let mut cmd = Command::new(&argv[0]);
    cmd.args(&argv[1..]);
    let clear_env = opt(spec, "clear-env").map_or(false, |v| v.is_truthy());
    if clear_env {
        cmd.env_clear();
    }
    let mut env_pairs: Vec<(String, String)> = Vec::new();
    if !clear_env {
        for (k, v) in std::env::vars() {
            env_pairs.push((k, v));
        }
    }
    if let Some(env) = opt(spec, "env") {
        for (k, v) in env.map_entries() {
            let ks = value_to_string_loose(&k);
            let vs = value_to_string_loose(&v);
            cmd.env(&ks, &vs);
            env_pairs.retain(|(ek, _)| ek != &ks);
            env_pairs.push((ks, vs));
        }
    }
    if let Some(cwd) = opt(spec, "cwd") {
        cmd.current_dir(value_to_string_loose(&cwd));
    }

    let uid = opt(spec, "uid").and_then(|v| v.as_int()).map(|u| u as u32);
    let gid = opt(spec, "gid").and_then(|v| v.as_int()).map(|g| g as u32);
    let extra_gids: Vec<u32> = opt(spec, "extra-gids")
        .map(|v| int_vec(&v).into_iter().filter(|&x| x >= 0).map(|x| x as u32).collect())
        .unwrap_or_default();
    let ambient_caps: Vec<u32> = opt(spec, "ambient-caps")
        .map(|v| str_vec(&v).iter().filter_map(|s| parse_cap_num(s)).collect())
        .unwrap_or_default();
    let umask_val = opt(spec, "umask").and_then(|v| v.as_int()).map(|u| u as u32);
    #[cfg(any(target_os = "linux", target_os = "android"))]
    let limit_nofile = opt(spec, "limit-nofile").and_then(|v| v.as_int()).filter(|&n| n > 0).map(|n| n as u64);
    let drop_groups = uid.is_some() || gid.is_some();
    let no_new_privs = opt(spec, "no-new-privs").map_or(uid.is_some() && ambient_caps.is_empty(), |v| v.is_truthy());
    // When ambient caps or extra gids are requested, perform privilege drop inside pre_exec
    // AFTER PR_SET_KEEPCAPS=1 so Linux preserves permitted capabilities across setuid().
    let manual_priv_drop = !ambient_caps.is_empty() || !extra_gids.is_empty();
    if !manual_priv_drop {
        if let Some(g) = gid {
            cmd.gid(g);
        }
        if let Some(u) = uid {
            cmd.uid(u);
        }
    }

    let stdio_mode = opt(spec, "stdio").map(|v| value_to_string_loose(&v));
    let mut tty_fd_opt: Option<c_int> = None;
    match stdio_mode.as_deref() {
        Some(":console") | Some("console") => {
            cmd.stdin(Stdio::inherit()).stdout(Stdio::inherit()).stderr(Stdio::inherit());
        }
        Some(":tty") | Some("tty") => {
            if let Some(tp) = opt(spec, "tty") {
                let cpath = CString::new(value_to_string_loose(&tp)).map_err(|_| "bad tty path")?;
                let fd = unsafe { open(cpath.as_ptr(), O_RDWR | O_CLOEXEC) };
                if fd >= 0 {
                    tty_fd_opt = Some(fd);
                    unsafe {
                        let f1 = std::fs::File::from_raw_fd(fd);
                        let f2 = f1.try_clone().map_err(|e| e.to_string())?;
                        let f3 = f1.try_clone().map_err(|e| e.to_string())?;
                        cmd.stdin(Stdio::from(f1)).stdout(Stdio::from(f2)).stderr(Stdio::from(f3));
                    }
                }
            }
        }
        _ => {
            cmd.stdin(Stdio::null());
            if let Some(log) = opt(spec, "log") {
                let path = value_to_string_loose(&log);
                if let Some(dir) = std::path::Path::new(&path).parent() {
                    let _ = std::fs::create_dir_all(dir);
                }
                let f = std::fs::OpenOptions::new()
                    .create(true)
                    .append(true)
                    .open(&path)
                    .map_err(|e| format!("ec.os/clone-exec log {}: {}", path, e))?;
                let f2 = f.try_clone().map_err(|e| e.to_string())?;
                cmd.stdout(Stdio::from(f)).stderr(Stdio::from(f2));
            } else {
                cmd.stdout(Stdio::null()).stderr(Stdio::null());
            }
        }
    }

    let cgroup_procs: Option<CString> = opt(spec, "cgroup")
        .and_then(|v| CString::new(format!("{}/cgroup.procs", value_to_string_loose(&v))).ok());
    let inherit_fds = opt(spec, "inherit-fds").map(|v| int_vec(&v)).unwrap_or_default();
    let listen_fdnames = opt(spec, "listen-fdnames").map(|v| str_vec(&v)).unwrap_or_default();
    if !inherit_fds.is_empty() {
        cmd.env("LISTEN_FDS", inherit_fds.len().to_string());
        env_pairs.retain(|(k, _)| k != "LISTEN_FDS" && k != "LISTEN_PID" && k != "LISTEN_FDNAMES");
        env_pairs.push(("LISTEN_FDS".into(), inherit_fds.len().to_string()));
        if !listen_fdnames.is_empty() {
            let joined = listen_fdnames.join(":");
            cmd.env("LISTEN_FDNAMES", &joined);
            env_pairs.push(("LISTEN_FDNAMES".into(), joined));
        }
    }
    let want_setsid = opt(spec, "setsid").map_or(true, |v| v.is_truthy());
    let attach_ctty = tty_fd_opt.is_some();

    // Pre-allocate CStrings for direct execvpe when LISTEN_PID must equal the forked child PID.
    #[cfg(any(target_os = "linux", target_os = "android"))]
    let need_listen_pid_exec = !inherit_fds.is_empty();
    #[cfg(any(target_os = "linux", target_os = "android"))]
    let c_argv: Vec<CString> = if need_listen_pid_exec {
        argv.iter().map(|s| CString::new(s.as_str()).map_err(|_| "NUL in argv")).collect::<Result<_, _>>()?
    } else {
        Vec::new()
    };
    #[cfg(any(target_os = "linux", target_os = "android"))]
    let c_env_base: Vec<CString> = if need_listen_pid_exec {
        env_pairs.iter()
            .map(|(k, v)| CString::new(format!("{}={}", k, v)).map_err(|_| "NUL in env"))
            .collect::<Result<_, _>>()?
    } else {
        Vec::new()
    };
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    let _ = (&limit_nofile, &c_argv, &c_env_base);

    unsafe {
        cmd.pre_exec(move || {
            if want_setsid {
                setsid();
            }
            if attach_ctty {
                ioctl(0, TIOCSCTTY, 0);
            }
            if let Some(m) = umask_val {
                umask(m);
            }
            #[cfg(any(target_os = "linux", target_os = "android"))]
            if let Some(nf) = limit_nofile {
                let rl = RLimit { rlim_cur: nf, rlim_max: nf };
                let _ = setrlimit(RLIMIT_NOFILE, &rl);
            }
            if let Some(p) = &cgroup_procs {
                let fd = open(p.as_ptr(), O_WRONLY | O_CLOEXEC);
                if fd >= 0 {
                    let _ = write(fd, b"0".as_ptr() as *const c_void, 1);
                    close(fd);
                }
            }
            if manual_priv_drop {
                #[cfg(any(target_os = "linux", target_os = "android"))]
                if !ambient_caps.is_empty() {
                    let _ = prctl(PR_SET_KEEPCAPS, 1, 0, 0, 0);
                }
                if !extra_gids.is_empty() {
                    let _ = setgroups(extra_gids.len(), extra_gids.as_ptr());
                } else if drop_groups {
                    let _ = setgroups(0, std::ptr::null());
                }
                if let Some(g) = gid {
                    if setgid(g) != 0 {
                        return Err(std::io::Error::last_os_error());
                    }
                }
                if let Some(u) = uid {
                    if setuid(u) != 0 {
                        return Err(std::io::Error::last_os_error());
                    }
                }
                #[cfg(any(target_os = "linux", target_os = "android"))]
                if !ambient_caps.is_empty() {
                    let mut mask: u64 = 0;
                    for &c in &ambient_caps {
                        if c < 64 {
                            mask |= 1u64 << c;
                        }
                    }
                    let lo = (mask & 0xffff_ffff) as u32;
                    let hi = ((mask >> 32) & 0xffff_ffff) as u32;
                    let mut hdr = CapHeader { version: LINUX_CAPABILITY_VERSION_3, pid: 0 };
                    let data = [
                        CapData { effective: lo, permitted: lo, inheritable: lo },
                        CapData { effective: hi, permitted: hi, inheritable: hi },
                    ];
                    let _ = capset(&mut hdr, data.as_ptr());
                    for &c in &ambient_caps {
                        let _ = prctl(PR_CAP_AMBIENT, PR_CAP_AMBIENT_RAISE, c as c_ulong, 0, 0);
                    }
                }
            } else if drop_groups {
                let _ = setgroups(0, std::ptr::null());
            }

            // Safely relocate inherited fds to 3..3+N and clear FD_CLOEXEC so the exec'd child receives them.
            if !inherit_fds.is_empty() {
                let base_min = 3 + inherit_fds.len() as c_int;
                let mut staged: Vec<c_int> = Vec::with_capacity(inherit_fds.len());
                for &src_fd in &inherit_fds {
                    let tmp = fcntl(src_fd, F_DUPFD, base_min + 16);
                    staged.push(if tmp >= 0 { tmp } else { src_fd });
                }
                for (idx, &st_fd) in staged.iter().enumerate() {
                    let target_fd = 3 + idx as c_int;
                    if st_fd != target_fd {
                        dup2(st_fd, target_fd);
                        close(st_fd);
                    }
                    let _ = fcntl(target_fd, F_SETFD, 0);
                }
            }
            if no_new_privs {
                #[cfg(any(target_os = "linux", target_os = "android"))]
                let _ = prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0);
            }
            #[cfg(any(target_os = "linux", target_os = "android"))]
            if need_listen_pid_exec {
                let my_pid = getpid();
                let mut pid_buf = [0u8; 40];
                let prefix = b"LISTEN_PID=";
                let mut pos = prefix.len();
                pid_buf[..pos].copy_from_slice(prefix);
                let mut n = my_pid as u64;
                let mut digits = [0u8; 20];
                let mut dlen = 0usize;
                if n == 0 {
                    digits[0] = b'0';
                    dlen = 1;
                } else {
                    while n > 0 {
                        digits[dlen] = b'0' + (n % 10) as u8;
                        n /= 10;
                        dlen += 1;
                    }
                }
                for i in 0..dlen {
                    pid_buf[pos] = digits[dlen - 1 - i];
                    pos += 1;
                }
                pid_buf[pos] = 0;

                let mut argv_ptrs: Vec<*const c_char> = c_argv.iter().map(|c| c.as_ptr()).collect();
                argv_ptrs.push(std::ptr::null());
                let mut envp_ptrs: Vec<*const c_char> = c_env_base.iter().map(|c| c.as_ptr()).collect();
                envp_ptrs.push(pid_buf.as_ptr() as *const c_char);
                envp_ptrs.push(std::ptr::null());
                execvpe(argv_ptrs[0], argv_ptrs.as_ptr(), envp_ptrs.as_ptr());
                return Err(std::io::Error::last_os_error());
            }
            Ok(())
        });
    }

    let child = cmd.spawn().map_err(|e| format!("ec.os/clone-exec {}: {}", argv[0], e))?;
    let pid = child.id() as c_int;
    #[cfg(any(target_os = "linux", target_os = "android"))]
    let pidfd = unsafe { syscall(SYS_PIDFD_OPEN, pid as c_long, 0 as c_long) } as c_int;
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    let pidfd: c_int = -1;
    drop(child); // Do not wait or kill on drop.

    let mut m = Value::empty_map();
    m = m.map_assoc(Value::keyword("pid"), Value::int(pid as i64));
    m = m.map_assoc(
        Value::keyword("pidfd"),
        if pidfd >= 0 { Value::int(pidfd as i64) } else { Value::nil() },
    );
    Ok(m)
}

pub fn dispatch(name: &str, args: &[Value]) -> Result<Option<Value>, String> {
    let v = match name {
        "ec.os/pid1?" => Value::bool(unsafe { getpid() } == 1),
        "ec.os/init-mode?" => Value::bool(init_mode()),
        "ec.os/subreaper!" => {
            #[cfg(any(target_os = "linux", target_os = "android"))]
            { Value::bool(unsafe { prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0) } == 0) }
            #[cfg(not(any(target_os = "linux", target_os = "android")))]
            { Value::bool(false) }
        }
        "ec.os/signalfd" => {
            #[cfg(any(target_os = "linux", target_os = "android"))]
            {
                let s = init_sigset();
                let fd = unsafe { signalfd(-1, &s, SFD_NONBLOCK | SFD_CLOEXEC) };
                if fd < 0 {
                    return Err(format!("signalfd: {}", std::io::Error::last_os_error()));
                }
                Value::int(fd as i64)
            }
            #[cfg(not(any(target_os = "linux", target_os = "android")))]
            {
                return Err("signalfd is only supported on Linux".into());
            }
        }
        "ec.os/read-signal" => {
            let fd = args.first().and_then(|v| v.as_int()).ok_or("ec.os/read-signal expects fd")? as c_int;
            let mut info = SignalfdSiginfo { ssi_signo: 0, _rest: [0; 124] };
            let r = unsafe { read(fd, &mut info as *mut _ as *mut c_void, std::mem::size_of::<SignalfdSiginfo>()) };
            if r as usize == std::mem::size_of::<SignalfdSiginfo>() {
                Value::int(info.ssi_signo as i64)
            } else {
                Value::nil()
            }
        }
        "ec.os/clone-exec" => clone_exec(args.first().ok_or("ec.os/clone-exec expects spec map")?)?,
        "ec.os/waitid" => {
            let target = args.first().and_then(|v| v.as_int()).unwrap_or(-1) as c_int;
            let mut st: c_int = 0;
            let r = unsafe { waitpid(target, &mut st, WNOHANG) };
            if r > 0 {
                let sig = st & 0x7f;
                let mut m = Value::empty_map();
                m = m.map_assoc(Value::keyword("pid"), Value::int(r as i64));
                if sig == 0 {
                    m = m.map_assoc(Value::keyword("code"), Value::int(((st >> 8) & 0xff) as i64));
                    m = m.map_assoc(Value::keyword("signal"), Value::nil());
                } else {
                    m = m.map_assoc(Value::keyword("code"), Value::nil());
                    m = m.map_assoc(Value::keyword("signal"), Value::int(sig as i64));
                }
                m
            } else {
                Value::nil()
            }
        }
        "ec.os/pidfd-signal" => {
            #[cfg(any(target_os = "linux", target_os = "android"))]
            {
                let pfd = args.first().and_then(|v| v.as_int()).ok_or("ec.os/pidfd-signal expects pidfd")? as c_long;
                let sig = args.get(1).and_then(|v| v.as_int()).unwrap_or(15) as c_long;
                Value::bool(unsafe { syscall(SYS_PIDFD_SEND_SIGNAL, pfd, sig, 0 as c_long, 0 as c_long) } == 0)
            }
            #[cfg(not(any(target_os = "linux", target_os = "android")))]
            {
                let _ = args;
                Value::bool(false)
            }
        }
        "ec.os/kill" => {
            let pid = args.first().and_then(|v| v.as_int()).ok_or("ec.os/kill expects pid")? as c_int;
            let sig = args.get(1).and_then(|v| v.as_int()).unwrap_or(15) as c_int;
            Value::bool(unsafe { kill(pid, sig) } == 0)
        }
        "ec.os/peercred" => {
            let fd = args.first().and_then(|v| v.as_int()).ok_or("ec.os/peercred expects fd")? as c_int;
            #[cfg(any(target_os = "linux", target_os = "android"))]
            {
                let mut cred = UCred { pid: -1, uid: u32::MAX, gid: u32::MAX };
                let mut len = std::mem::size_of::<UCred>() as u32;
                let r = unsafe { getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &mut cred as *mut _ as *mut c_void, &mut len) };
                if r == 0 {
                    let mut m = Value::empty_map();
                    m = m.map_assoc(Value::keyword("pid"), Value::int(cred.pid as i64));
                    m = m.map_assoc(Value::keyword("uid"), Value::int(cred.uid as i64));
                    m = m.map_assoc(Value::keyword("gid"), Value::int(cred.gid as i64));
                    m
                } else {
                    Value::nil()
                }
            }
            #[cfg(any(target_os = "macos", target_os = "ios", target_os = "freebsd", target_os = "openbsd", target_os = "netbsd", target_os = "dragonfly"))]
            {
                let mut uid: u32 = u32::MAX;
                let mut gid: u32 = u32::MAX;
                let r = unsafe { getpeereid(fd, &mut uid, &mut gid) };
                if r == 0 {
                    let mut m = Value::empty_map();
                    m = m.map_assoc(Value::keyword("pid"), Value::nil());
                    m = m.map_assoc(Value::keyword("uid"), Value::int(uid as i64));
                    m = m.map_assoc(Value::keyword("gid"), Value::int(gid as i64));
                    m
                } else {
                    Value::nil()
                }
            }
            #[cfg(not(any(
                target_os = "linux",
                target_os = "android",
                target_os = "macos",
                target_os = "ios",
                target_os = "freebsd",
                target_os = "openbsd",
                target_os = "netbsd",
                target_os = "dragonfly"
            )))]
            {
                let _ = fd;
                Value::nil()
            }
        }
        "ec.os/inotify-init" => {
            #[cfg(any(target_os = "linux", target_os = "android"))]
            {
                let fd = unsafe { inotify_init1(IN_NONBLOCK | IN_CLOEXEC) };
                if fd < 0 { Value::nil() } else { Value::int(fd as i64) }
            }
            #[cfg(not(any(target_os = "linux", target_os = "android")))]
            { Value::nil() }
        }
        "ec.os/inotify-watch" => {
            #[cfg(any(target_os = "linux", target_os = "android"))]
            {
                let ifd = args.first().and_then(|v| v.as_int()).ok_or("ec.os/inotify-watch expects ifd")? as c_int;
                let path = CString::new(value_to_string_loose(args.get(1).ok_or("path")?)).map_err(|_| "bad path")?;
                let mask = args.get(2).and_then(|v| v.as_int()).map(|m| m as u32).unwrap_or(IN_MODIFY);
                let wd = unsafe { inotify_add_watch(ifd, path.as_ptr(), mask) };
                if wd < 0 { Value::nil() } else { Value::int(wd as i64) }
            }
            #[cfg(not(any(target_os = "linux", target_os = "android")))]
            {
                let _ = args;
                Value::nil()
            }
        }
        "ec.os/inotify-drain" => {
            let ifd = args.first().and_then(|v| v.as_int()).ok_or("ec.os/inotify-drain expects ifd")? as c_int;
            let mut buf = [0u8; 4096];
            let mut out = Vec::new();
            loop {
                let n = unsafe { read(ifd, buf.as_mut_ptr() as *mut c_void, buf.len()) };
                if n <= 0 { break; }
                let mut off = 0usize;
                let hdr = std::mem::size_of::<InotifyEvent>();
                while off + hdr <= n as usize {
                    let ev = unsafe { &*(buf.as_ptr().add(off) as *const InotifyEvent) };
                    out.push(Value::int(ev.wd as i64));
                    off += hdr + ev.len as usize;
                }
            }
            Value::vec(out)
        }
        "ec.os/poll" => {
            let fds = args.first().map(int_vec).unwrap_or_default();
            let timeout = args.get(1).and_then(|v| v.as_int()).unwrap_or(100) as c_int;
            let mut pfds: Vec<PollFd> = fds.into_iter().map(|fd| PollFd { fd, events: POLLIN, revents: 0 }).collect();
            let n = unsafe { poll(pfds.as_mut_ptr(), pfds.len() as c_ulong, timeout) };
            let mut ready = Vec::new();
            if n > 0 {
                for p in &pfds {
                    if p.revents != 0 {
                        ready.push(Value::int(p.fd as i64));
                    }
                }
            }
            Value::vec(ready)
        }
        "ec.os/dgram-listen" => {
            let path = value_to_string_loose(args.first().ok_or("ec.os/dgram-listen expects path")?);
            let cpath = CString::new(path.as_str()).map_err(|_| "bad path")?;
            let (sa, alen) = make_un(&path)?;
            unsafe {
                let _ = unlink(cpath.as_ptr());
                let fd = open_dgram_socket(true);
                if fd < 0 {
                    return Err(format!("dgram socket: {}", std::io::Error::last_os_error()));
                }
                #[cfg(any(target_os = "linux", target_os = "android"))]
                {
                    let one: c_int = 1;
                    let _ = setsockopt(fd, SOL_SOCKET, SO_PASSCRED, &one as *const c_int as *const c_void, 4);
                }
                if bind(fd, &sa as *const SockAddrUn as *const c_void, alen) != 0 {
                    let e = std::io::Error::last_os_error();
                    close(fd);
                    return Err(format!("dgram bind {}: {}", path, e));
                }
                Value::int(fd as i64)
            }
        }
        "ec.os/dgram-recv" => {
            let fd = args.first().and_then(|v| v.as_int()).ok_or("ec.os/dgram-recv expects fd")? as c_int;
            let mut buf = [0u8; 4096];
            let n = unsafe { recvfrom(fd, buf.as_mut_ptr() as *mut c_void, buf.len(), 0, std::ptr::null_mut(), std::ptr::null_mut()) };
            if n > 0 {
                Value::string(&String::from_utf8_lossy(&buf[..n as usize]))
            } else {
                Value::nil()
            }
        }
        "ec.os/dgram-recv-cred" => {
            let fd = args.first().and_then(|v| v.as_int()).ok_or("ec.os/dgram-recv-cred expects fd")? as c_int;
            #[cfg(any(target_os = "linux", target_os = "android"))]
            {
                let mut buf = [0u8; 4096];
                let mut cbuf = [0u64; 16]; // 128-byte aligned control buffer for SCM_CREDENTIALS
                let mut iov = IoVec { iov_base: buf.as_mut_ptr() as *mut c_void, iov_len: buf.len() };
                let mut hdr = MsgHdr {
                    msg_name: std::ptr::null_mut(),
                    msg_namelen: 0,
                    msg_iov: &mut iov,
                    msg_iovlen: 1,
                    msg_control: cbuf.as_mut_ptr() as *mut c_void,
                    msg_controllen: std::mem::size_of_val(&cbuf),
                    msg_flags: 0,
                };
                let n = unsafe { recvmsg(fd, &mut hdr as *mut MsgHdr as *mut c_void, 0) };
                if n > 0 {
                    let mut pid: Option<i64> = None;
                    let mut uid: Option<i64> = None;
                    let mut gid: Option<i64> = None;
                    let align = std::mem::size_of::<usize>();
                    let cmsg_hdr_len = ((std::mem::size_of::<CMsgHdr>() + align - 1) / align) * align;
                    let mut off = 0usize;
                    let base = cbuf.as_ptr() as *const u8;
                    while off + std::mem::size_of::<CMsgHdr>() <= hdr.msg_controllen {
                        let ch = unsafe { &*(base.add(off) as *const CMsgHdr) };
                        if ch.cmsg_len < std::mem::size_of::<CMsgHdr>() || off + ch.cmsg_len > hdr.msg_controllen {
                            break;
                        }
                        if ch.cmsg_level == SOL_SOCKET && ch.cmsg_type == SCM_CREDENTIALS
                            && ch.cmsg_len >= cmsg_hdr_len + std::mem::size_of::<UCred>()
                        {
                            let uc = unsafe { &*(base.add(off + cmsg_hdr_len) as *const UCred) };
                            pid = Some(uc.pid as i64);
                            uid = Some(uc.uid as i64);
                            gid = Some(uc.gid as i64);
                            break;
                        }
                        let step = ((ch.cmsg_len + align - 1) / align) * align;
                        if step == 0 { break; }
                        off += step;
                    }
                    let mut m = Value::empty_map();
                    m = m.map_assoc(Value::keyword("msg"), Value::string(&String::from_utf8_lossy(&buf[..n as usize])));
                    m = m.map_assoc(Value::keyword("pid"), pid.map_or_else(Value::nil, Value::int));
                    m = m.map_assoc(Value::keyword("uid"), uid.map_or_else(Value::nil, Value::int));
                    m = m.map_assoc(Value::keyword("gid"), gid.map_or_else(Value::nil, Value::int));
                    m
                } else {
                    Value::nil()
                }
            }
            #[cfg(not(any(target_os = "linux", target_os = "android")))]
            {
                let mut buf = [0u8; 4096];
                let n = unsafe { recvfrom(fd, buf.as_mut_ptr() as *mut c_void, buf.len(), 0, std::ptr::null_mut(), std::ptr::null_mut()) };
                if n > 0 {
                    let mut m = Value::empty_map();
                    m = m.map_assoc(Value::keyword("msg"), Value::string(&String::from_utf8_lossy(&buf[..n as usize])));
                    m = m.map_assoc(Value::keyword("pid"), Value::nil());
                    m = m.map_assoc(Value::keyword("uid"), Value::nil());
                    m = m.map_assoc(Value::keyword("gid"), Value::nil());
                    m
                } else {
                    Value::nil()
                }
            }
        }
        "ec.os/chown" => {
            let path = CString::new(value_to_string_loose(args.first().ok_or("ec.os/chown expects path")?)).map_err(|_| "bad path")?;
            let uid = args.get(1).and_then(|v| v.as_int()).map(|u| u as u32).unwrap_or(u32::MAX);
            let gid = args.get(2).and_then(|v| v.as_int()).map(|g| g as u32).unwrap_or(u32::MAX);
            Value::bool(unsafe { chown(path.as_ptr(), uid, gid) } == 0)
        }
        "ec.os/dgram-send" => {
            let path = value_to_string_loose(args.first().ok_or("ec.os/dgram-send expects path")?);
            let msg = value_to_string_loose(args.get(1).ok_or("ec.os/dgram-send expects msg")?);
            let (sa, alen) = make_un(&path)?;
            unsafe {
                let fd = open_dgram_socket(false);
                if fd < 0 { return Ok(Some(Value::bool(false))); }
                let n = sendto(fd, msg.as_ptr() as *const c_void, msg.len(), 0, &sa, alen);
                close(fd);
                Value::bool(n == msg.len() as isize)
            }
        }
        "ec.os/close-fd" => {
            let fd = args.first().and_then(|v| v.as_int()).ok_or("ec.os/close-fd expects fd")? as c_int;
            if fd >= 0 { unsafe { close(fd); } }
            Value::bool(true)
        }
        "ec.os/mount" => {
            #[cfg(any(target_os = "linux", target_os = "android"))]
            {
                let src = CString::new(value_to_string_loose(args.first().ok_or("src")?)).map_err(|_| "bad src")?;
                let tgt = CString::new(value_to_string_loose(args.get(1).ok_or("target")?)).map_err(|_| "bad target")?;
                let fst = CString::new(value_to_string_loose(args.get(2).ok_or("fstype")?)).map_err(|_| "bad fstype")?;
                let flags = args.get(3).and_then(|v| v.as_int()).unwrap_or(0) as c_ulong;
                let data_c = args.get(4).filter(|v| !v.is_nil()).and_then(|v| CString::new(value_to_string_loose(v)).ok());
                let data_ptr = data_c.as_ref().map_or(std::ptr::null(), |c| c.as_ptr() as *const c_void);
                let r = unsafe { mount(src.as_ptr(), tgt.as_ptr(), fst.as_ptr(), flags, data_ptr) };
                Value::bool(r == 0)
            }
            #[cfg(not(any(target_os = "linux", target_os = "android")))]
            {
                let _ = args;
                Value::bool(false)
            }
        }
        "ec.os/umount" => {
            #[cfg(any(target_os = "linux", target_os = "android"))]
            {
                let tgt = CString::new(value_to_string_loose(args.first().ok_or("target")?)).map_err(|_| "bad target")?;
                let flags = args.get(1).and_then(|v| v.as_int()).unwrap_or(0) as c_int;
                Value::bool(unsafe { umount2(tgt.as_ptr(), flags) } == 0)
            }
            #[cfg(not(any(target_os = "linux", target_os = "android")))]
            {
                let _ = args;
                Value::bool(false)
            }
        }
        "ec.os/sethostname" => {
            let h = value_to_string_loose(args.first().ok_or("hostname")?);
            let r = unsafe { sethostname(h.as_ptr() as *const c_char, h.len()) };
            Value::bool(r == 0)
        }
        "ec.os/getpid" => {
            Value::int(unsafe { getpid() } as i64)
        }
        "ec.os/watchdog-open" => {
            let path = CString::new(value_to_string_loose(args.first().ok_or("path")?)).map_err(|_| "bad path")?;
            let timeout = args.get(1).and_then(|v| v.as_int()).unwrap_or(30) as c_int;
            unsafe {
                let fd = open(path.as_ptr(), O_WRONLY | O_CLOEXEC, 0);
                if fd < 0 { return Ok(Some(Value::nil())); }
                // WDIOC_SETTIMEOUT = 0xc0045706
                let mut t = timeout;
                let _ = ioctl(fd, 0xc004_5706 as c_ulong, &mut t as *mut c_int);
                Value::int(fd as i64)
            }
        }
        "ec.os/watchdog-ping" => {
            let fd = args.first().and_then(|v| v.as_int()).unwrap_or(-1) as c_int;
            if fd < 0 { return Ok(Some(Value::bool(false))); }
            let one: [u8; 1] = [b'1'];
            let n = unsafe { write(fd, one.as_ptr() as *const c_void, 1) };
            Value::bool(n == 1)
        }
        "ec.os/watchdog-close" => {
            let fd = args.first().and_then(|v| v.as_int()).unwrap_or(-1) as c_int;
            if fd >= 0 {
                let vbyte: [u8; 1] = [b'V'];
                unsafe {
                    let _ = write(fd, vbyte.as_ptr() as *const c_void, 1);
                    close(fd);
                }
            }
            Value::bool(true)
        }
        "ec.os/sync" => {
            unsafe { sync() };
            Value::bool(true)
        }
        "ec.os/reboot" => {
            let how = args.first().map(value_to_string_loose).unwrap_or_else(|| "poweroff".into());
            let _cmd: c_uint = match how.trim_start_matches(':') {
                "reboot" => 0x0123_4567,
                "halt" => 0xCDEF_0123,
                _ => 0x4321_FEDC,
            };
            unsafe { sync() };
            #[cfg(any(target_os = "linux", target_os = "android"))]
            if unsafe { getpid() } == 1 {
                unsafe { reboot(_cmd as c_int) };
                return Err(format!("reboot: {}", std::io::Error::last_os_error()));
            }
            std::process::exit(0);
        }
        _ => return Ok(None),
    };
    Ok(Some(v))
}
