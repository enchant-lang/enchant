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
    fn setgroups(size: usize, list: *const u32) -> c_int;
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
const F_SETFD: c_int = 2;
const FD_CLOEXEC: c_int = 1;
const F_GETFL: c_int = 3;
const F_SETFL: c_int = 4;
const PR_SET_CHILD_SUBREAPER: c_int = 36;
const PR_SET_NO_NEW_PRIVS: c_int = 38;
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

#[cfg(target_arch = "x86_64")]
const SYS_PIDFD_OPEN: c_long = 434;
#[cfg(target_arch = "x86_64")]
const SYS_PIDFD_SEND_SIGNAL: c_long = 424;
#[cfg(target_arch = "aarch64")]
const SYS_PIDFD_OPEN: c_long = 434;
#[cfg(target_arch = "aarch64")]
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

fn clone_exec(spec: &Value) -> Result<Value, String> {
    let argv = str_vec(&opt(spec, "argv").ok_or("ec.os/clone-exec requires :argv")?);
    if argv.is_empty() {
        return Err("ec.os/clone-exec: empty :argv".into());
    }
    let mut cmd = Command::new(&argv[0]);
    cmd.args(&argv[1..]);
    if opt(spec, "clear-env").map_or(false, |v| v.is_truthy()) {
        cmd.env_clear();
    }
    if let Some(env) = opt(spec, "env") {
        for (k, v) in env.map_entries() {
            cmd.env(value_to_string_loose(&k), value_to_string_loose(&v));
        }
    }
    if let Some(cwd) = opt(spec, "cwd") {
        cmd.current_dir(value_to_string_loose(&cwd));
    }

    let uid = opt(spec, "uid").and_then(|v| v.as_int()).map(|u| u as u32);
    let gid = opt(spec, "gid").and_then(|v| v.as_int()).map(|g| g as u32);
    let drop_groups = uid.is_some() || gid.is_some();
    let no_new_privs = opt(spec, "no-new-privs").map_or(uid.is_some(), |v| v.is_truthy());
    if let Some(g) = gid {
        cmd.gid(g);
    }
    if let Some(u) = uid {
        cmd.uid(u);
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
    if !inherit_fds.is_empty() {
        cmd.env("LISTEN_FDS", inherit_fds.len().to_string());
    }
    let want_setsid = opt(spec, "setsid").map_or(true, |v| v.is_truthy());
    let attach_ctty = tty_fd_opt.is_some();

    unsafe {
        cmd.pre_exec(move || {
            if want_setsid {
                setsid();
            }
            if attach_ctty {
                ioctl(0, TIOCSCTTY, 0);
            }
            if let Some(p) = &cgroup_procs {
                let fd = open(p.as_ptr(), O_WRONLY | O_CLOEXEC);
                if fd >= 0 {
                    let _ = write(fd, b"0".as_ptr() as *const c_void, 1);
                    close(fd);
                }
            }
            if drop_groups {
                let _ = setgroups(0, std::ptr::null());
            }
            for (idx, &src_fd) in inherit_fds.iter().enumerate() {
                let target_fd = 3 + idx as c_int;
                if src_fd != target_fd {
                    dup2(src_fd, target_fd);
                }
            }
            if no_new_privs {
                #[cfg(any(target_os = "linux", target_os = "android"))]
                let _ = prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0);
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
