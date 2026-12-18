//! Zero-crate PTY, Raw TTY, Pollable Unix Socket, and `libghostty-vt` FFI runtime for Enchant Native.
//!
//! Exposes `ec.pty/*`, `ec.tty/*`, `ec.vt/*`, and `ec.unix/*` to Enchant programs:
//!   - Lazy `dlopen("libghostty-vt.so")` with exact Ghostty VT C ABI (0 build-time C deps,
//!     0 MB RSS tax when unused, automatic built-in VT100/OSC133 fallback when absent).
//!   - Full dirty-row/cell ANSI viewport rendering via `ghostty_render_state_*`.
//!   - `:plain`, `:vt`, and `:html` screen formatting via `ghostty_formatter_*`.
//!   - Side-band OSC 133 / OSC 9 / OSC 777 / OSC 0/2 structured event capture.
//!   - `posix_openpt` / `fork` / `execvp` PTY spawning, non-blocking I/O, `TIOCSWINSZ` resize,
//!     and unified `poll()` across PTYs + Unix sockets + TTY stdin.

use std::collections::HashMap;
use std::env;
use std::ffi::{c_char, c_int, c_uint, c_ulong, c_void, CStr, CString};
use std::fmt::Write as FmtWrite;
use std::os::unix::ffi::OsStrExt;
use std::ptr;
use std::sync::atomic::{AtomicBool, AtomicI64, Ordering};
use std::sync::{Mutex, OnceLock};

use crate::host_ec::{value_bytes, value_to_string_loose};
use crate::value::{HeapPayload, Value};

// ── POSIX libc FFI (zero external crates; Linux/Android & macOS/BSD ABIs) ────

const O_RDWR: c_int = 2;
#[cfg(any(target_os = "linux", target_os = "android"))]
const O_NOCTTY: c_int = 0x100;
#[cfg(not(any(target_os = "linux", target_os = "android")))]
const O_NOCTTY: c_int = 0x20000;
#[cfg(any(target_os = "linux", target_os = "android"))]
const O_NONBLOCK: c_int = 0x800;
#[cfg(not(any(target_os = "linux", target_os = "android")))]
const O_NONBLOCK: c_int = 0x0004;
#[cfg(any(target_os = "linux", target_os = "android"))]
const O_CLOEXEC: c_int = 0x80000;
#[cfg(not(any(target_os = "linux", target_os = "android")))]
const O_CLOEXEC: c_int = 0x100_0000;
const F_GETFL: c_int = 3;
const F_SETFL: c_int = 4;
const F_SETFD: c_int = 2;
const FD_CLOEXEC: c_int = 1;

#[cfg(any(target_os = "linux", target_os = "android"))]
const TIOCSCTTY: c_ulong = 0x540E;
#[cfg(not(any(target_os = "linux", target_os = "android")))]
const TIOCSCTTY: c_ulong = 0x2000_7461;
#[cfg(any(target_os = "linux", target_os = "android"))]
const TIOCGWINSZ: c_ulong = 0x5413;
#[cfg(not(any(target_os = "linux", target_os = "android")))]
const TIOCGWINSZ: c_ulong = 0x4008_7468;
#[cfg(any(target_os = "linux", target_os = "android"))]
const TIOCSWINSZ: c_ulong = 0x5414;
#[cfg(not(any(target_os = "linux", target_os = "android")))]
const TIOCSWINSZ: c_ulong = 0x8008_7467;

const POLLIN: i16 = 0x0001;
const POLLOUT: i16 = 0x0004;
const POLLHUP: i16 = 0x0010;
const POLLERR: i16 = 0x0008;

const WNOHANG: c_int = 1;
const SIGWINCH: c_int = 28;
const SIGTERM: c_int = 15;
const SIGHUP: c_int = 1;
const SIGPIPE: c_int = 13;
const SIG_IGN: usize = 1;
const EINTR: c_int = 4;
#[cfg(any(target_os = "linux", target_os = "android"))]
const EAGAIN: c_int = 11;
#[cfg(not(any(target_os = "linux", target_os = "android")))]
const EAGAIN: c_int = 35;
#[cfg(any(target_os = "linux", target_os = "android"))]
const EINPROGRESS: c_int = 115;
#[cfg(not(any(target_os = "linux", target_os = "android")))]
const EINPROGRESS: c_int = 36;
const EIO: c_int = 5;

const AF_UNIX: c_int = 1;

const AF_INET: c_int = 2;
#[cfg(any(target_os = "linux", target_os = "android"))]
const SOL_SOCKET: c_int = 1;
#[cfg(not(any(target_os = "linux", target_os = "android")))]
const SOL_SOCKET: c_int = 0xffff;
#[cfg(any(target_os = "linux", target_os = "android"))]
const SO_REUSEADDR: c_int = 2;
#[cfg(not(any(target_os = "linux", target_os = "android")))]
const SO_REUSEADDR: c_int = 0x0004;
const SCM_RIGHTS: c_int = 1;

#[cfg(any(target_os = "linux", target_os = "android"))]
#[repr(C)]
struct SockAddrIn {
    sin_family: u16,
    sin_port: u16,
    sin_addr: u32,
    sin_zero: [u8; 8],
}

#[cfg(not(any(target_os = "linux", target_os = "android")))]
#[repr(C)]
struct SockAddrIn {
    sin_len: u8,
    sin_family: u8,
    sin_port: u16,
    sin_addr: u32,
    sin_zero: [u8; 8],
}

fn make_sockaddr_in(port: u16, addr: u32) -> SockAddrIn {
    #[cfg(any(target_os = "linux", target_os = "android"))]
    {
        SockAddrIn {
            sin_family: AF_INET as u16,
            sin_port: port.to_be(),
            sin_addr: addr,
            sin_zero: [0u8; 8],
        }
    }
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    {
        SockAddrIn {
            sin_len: std::mem::size_of::<SockAddrIn>() as u8,
            sin_family: AF_INET as u8,
            sin_port: port.to_be(),
            sin_addr: addr,
            sin_zero: [0u8; 8],
        }
    }
}

fn zero_sockaddr_in() -> SockAddrIn {
    #[cfg(any(target_os = "linux", target_os = "android"))]
    { SockAddrIn { sin_family: 0, sin_port: 0, sin_addr: 0, sin_zero: [0u8; 8] } }
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    { SockAddrIn { sin_len: 0, sin_family: 0, sin_port: 0, sin_addr: 0, sin_zero: [0u8; 8] } }
}

fn sockaddr_in_is_inet(sa: &SockAddrIn) -> bool {
    sa.sin_family as c_int == AF_INET
}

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

#[cfg(not(any(target_os = "linux", target_os = "android")))]
#[repr(C)]
struct MsgHdr {
    msg_name: *mut c_void,
    msg_namelen: u32,
    msg_iov: *mut IoVec,
    msg_iovlen: c_int,
    msg_control: *mut c_void,
    msg_controllen: u32,
    msg_flags: c_int,
}

#[cfg(any(target_os = "linux", target_os = "android"))]
#[repr(C)]
struct CMsgHdr {
    cmsg_len: usize,
    cmsg_level: c_int,
    cmsg_type: c_int,
}

#[cfg(not(any(target_os = "linux", target_os = "android")))]
#[repr(C)]
struct CMsgHdr {
    cmsg_len: u32,
    cmsg_level: c_int,
    cmsg_type: c_int,
}
const SOCK_STREAM: c_int = 1;
const SOCK_DGRAM: c_int = 2;
const SOCK_NONBLOCK: c_int = 0x800;
const SOCK_CLOEXEC: c_int = 0x80000;

const TCSANOW: c_int = 0;
const RTLD_LAZY: c_int = 0x0001;
const RTLD_LOCAL: c_int = 0x0000;

#[repr(C)]
#[derive(Clone, Copy, Default)]
struct Winsize {
    ws_row: u16,
    ws_col: u16,
    ws_xpixel: u16,
    ws_ypixel: u16,
}

#[repr(C)]
#[derive(Clone, Copy)]
struct PollFd {
    fd: c_int,
    events: i16,
    revents: i16,
}

#[cfg(any(target_os = "linux", target_os = "android"))]
#[repr(C)]
#[derive(Clone, Copy)]
struct Termios {
    c_iflag: u32,
    c_oflag: u32,
    c_cflag: u32,
    c_lflag: u32,
    c_line: u8,
    c_cc: [u8; 32],
    c_ispeed: u32,
    c_ospeed: u32,
}

#[cfg(not(any(target_os = "linux", target_os = "android")))]
#[repr(C)]
#[derive(Clone, Copy)]
struct Termios {
    c_iflag: c_ulong,
    c_oflag: c_ulong,
    c_cflag: c_ulong,
    c_lflag: c_ulong,
    c_cc: [u8; 20],
    c_ispeed: c_ulong,
    c_ospeed: c_ulong,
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

extern "C" {
    fn getpeername(fd: c_int, addr: *mut c_void, len: *mut u32) -> c_int;
    fn getsockname(fd: c_int, addr: *mut c_void, len: *mut u32) -> c_int;
    #[cfg(target_os = "linux")]
    fn __errno_location() -> *mut c_int;
    #[cfg(target_os = "android")]
    fn __errno() -> *mut c_int;
    #[cfg(any(target_os = "macos", target_os = "ios", target_os = "freebsd"))]
    fn __error() -> *mut c_int;
    fn dlopen(filename: *const c_char, flags: c_int) -> *mut c_void;
    fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;
    fn dlclose(handle: *mut c_void) -> c_int;

    fn posix_openpt(flags: c_int) -> c_int;
    fn grantpt(fd: c_int) -> c_int;
    fn unlockpt(fd: c_int) -> c_int;
    fn ptsname(fd: c_int) -> *const c_char;
    fn open(path: *const c_char, oflag: c_int, ...) -> c_int;
    fn close(fd: c_int) -> c_int;
    fn read(fd: c_int, buf: *mut c_void, count: usize) -> isize;
    fn write(fd: c_int, buf: *const c_void, count: usize) -> isize;
    fn fcntl(fd: c_int, cmd: c_int, ...) -> c_int;
    fn ioctl(fd: c_int, request: c_ulong, ...) -> c_int;
    fn dup2(oldfd: c_int, newfd: c_int) -> c_int;
    fn fork() -> c_int;
    fn setsid() -> c_int;
    fn chdir(path: *const c_char) -> c_int;
    fn execvp(file: *const c_char, argv: *const *const c_char) -> c_int;
    fn _exit(status: c_int) -> !;
    fn waitpid(pid: c_int, status: *mut c_int, options: c_int) -> c_int;
    fn kill(pid: c_int, sig: c_int) -> c_int;
    fn tcgetpgrp(fd: c_int) -> c_int;
    fn poll(fds: *mut PollFd, nfds: c_ulong, timeout: c_int) -> c_int;
    fn isatty(fd: c_int) -> c_int;
    fn tcgetattr(fd: c_int, termios_p: *mut Termios) -> c_int;
    fn tcsetattr(fd: c_int, optional_actions: c_int, termios_p: *const Termios) -> c_int;
    fn cfmakeraw(termios_p: *mut Termios);
    fn signal(sig: c_int, handler: usize) -> usize;

    fn socket(domain: c_int, ty: c_int, protocol: c_int) -> c_int;
    fn bind(sockfd: c_int, addr: *const c_void, addrlen: u32) -> c_int;
    fn listen(sockfd: c_int, backlog: c_int) -> c_int;
    #[cfg(any(target_os = "linux", target_os = "android"))]
    fn accept4(sockfd: c_int, addr: *mut c_void, addrlen: *mut u32, flags: c_int) -> c_int;
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    fn accept(sockfd: c_int, addr: *mut c_void, addrlen: *mut u32) -> c_int;
    fn connect(sockfd: c_int, addr: *const c_void, addrlen: u32) -> c_int;
    fn unlink(path: *const c_char) -> c_int;
    fn chmod(path: *const c_char, mode: c_uint) -> c_int;
    fn setsockopt(sockfd: c_int, level: c_int, optname: c_int, optval: *const c_void, optlen: u32) -> c_int;
    fn sendmsg(sockfd: c_int, msg: *const c_void, flags: c_int) -> isize;
    fn recvmsg(sockfd: c_int, msg: *mut c_void, flags: c_int) -> isize;
}

fn errno() -> c_int {
    #[cfg(target_os = "linux")]
    { unsafe { *__errno_location() } }
    #[cfg(target_os = "android")]
    { unsafe { *__errno() } }
    #[cfg(any(target_os = "macos", target_os = "ios", target_os = "freebsd"))]
    { unsafe { *__error() } }
    #[cfg(not(any(target_os = "linux", target_os = "android", target_os = "macos", target_os = "ios", target_os = "freebsd")))]
    { 0 }
}

unsafe fn make_socket(domain: c_int, ty: c_int, nonblock: bool, cloexec: bool) -> c_int {
    #[cfg(any(target_os = "linux", target_os = "android"))]
    {
        let mut flags = ty;
        if nonblock { flags |= SOCK_NONBLOCK; }
        if cloexec { flags |= SOCK_CLOEXEC; }
        socket(domain, flags, 0)
    }
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    {
        let fd = socket(domain, ty, 0);
        if fd >= 0 {
            if cloexec {
                let _ = fcntl(fd, F_SETFD, FD_CLOEXEC);
            }
            if nonblock {
                set_nonblock(fd, true);
            }
        }
        fd
    }
}

unsafe fn accept_socket(lfd: c_int, nonblock: bool, cloexec: bool) -> c_int {
    #[cfg(any(target_os = "linux", target_os = "android"))]
    {
        let mut flags = 0;
        if nonblock { flags |= SOCK_NONBLOCK; }
        if cloexec { flags |= SOCK_CLOEXEC; }
        accept4(lfd, ptr::null_mut(), ptr::null_mut(), flags)
    }
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    {
        let cfd = accept(lfd, ptr::null_mut(), ptr::null_mut());
        if cfd >= 0 {
            if cloexec {
                let _ = fcntl(cfd, F_SETFD, FD_CLOEXEC);
            }
            if nonblock {
                set_nonblock(cfd, true);
            }
        }
        cfd
    }
}

fn set_nonblock(fd: c_int, nb: bool) {
    unsafe {
        let fl = fcntl(fd, F_GETFL);
        if fl >= 0 {
            let new_fl = if nb { fl | O_NONBLOCK } else { fl & !O_NONBLOCK };
            let _ = fcntl(fd, F_SETFL, new_fl);
        }
    }
}

fn write_all_fd(fd: c_int, mut data: &[u8]) -> Result<usize, c_int> {
    let total = data.len();
    // Backpressure budget: wait for POLLOUT (up to 30 × 1 s) instead of
    // spinning, so a large reply to a slow reader is delivered, not cut off.
    let mut spins = 0u32;
    while !data.is_empty() {
        let n = unsafe { write(fd, data.as_ptr() as *const c_void, data.len()) };
        if n > 0 {
            data = &data[n as usize..];
            spins = 0;
        } else if n == 0 {
            return Err(EIO);
        } else {
            let e = errno();
            if e == EINTR {
                continue;
            }
            if e == EAGAIN && spins < 30 {
                spins += 1;
                let mut p = PollFd { fd, events: POLLOUT, revents: 0 };
                unsafe { poll(&mut p, 1, 1000) };
                continue;
            }
            return Err(e);
        }
    }
    Ok(total)
}

// ── SIGWINCH + Raw TTY state ─────────────────────────────────────────────────

static SIGWINCH_FLAG: AtomicBool = AtomicBool::new(false);
static SIGPIPE_INIT: OnceLock<()> = OnceLock::new();

fn ignore_sigpipe() {
    SIGPIPE_INIT.get_or_init(|| unsafe { let _ = signal(SIGPIPE, SIG_IGN); });
}
static SAVED_TERMIOS: OnceLock<Mutex<Option<Termios>>> = OnceLock::new();

extern "C" fn sigwinch_handler(_sig: c_int) {
    SIGWINCH_FLAG.store(true, Ordering::SeqCst);
}

fn tty_raw_enter() -> Result<bool, String> {
    unsafe {
        if isatty(0) == 0 {
            return Ok(false);
        }
        let mut orig: Termios = std::mem::zeroed();
        if tcgetattr(0, &mut orig) != 0 {
            return Err(format!("tcgetattr failed: errno={}", errno()));
        }
        let mut slot = SAVED_TERMIOS.get_or_init(|| Mutex::new(None)).lock().unwrap();
        if slot.is_none() {
            *slot = Some(orig);
        }
        let mut raw = orig;
        cfmakeraw(&mut raw);
        raw.c_cc[6] = 1; // VMIN = 1 (with O_NONBLOCK: EAGAIN when idle, 0 only on true EOF)
        raw.c_cc[5] = 0; // VTIME = 0
        if tcsetattr(0, TCSANOW, &raw) != 0 {
            return Err(format!("tcsetattr raw failed: errno={}", errno()));
        }
        set_nonblock(0, true);
        signal(SIGWINCH, sigwinch_handler as *const () as usize);
        // Enter alt screen, enable SGR mouse (click + drag), bracketed paste, focus reporting
        let init = b"\x1b[?1049h\x1b[?1000h\x1b[?1002h\x1b[?1006h\x1b[?2004h\x1b[?1004h\x1b[2J\x1b[H";
        let _ = write_all_fd(1, init);
    }
    Ok(true)
}

// Line-editor raw mode (for `ec repl`): unlike `tty_raw_enter`, this keeps the
// normal screen, output processing (so "\n" still returns the carriage) and
// blocking reads. Only input is made raw: no line buffering, no echo, no
// CR->NL translation, and Ctrl-C / Ctrl-Z arrive as bytes, not signals.
// Native rationale: termios is a kernel ioctl interface; Enchant code cannot
// change terminal modes without this host call. Key decoding and editing stay
// in Enchant (`dev.repl.line-editor`).
static LINE_SAVED_TERMIOS: OnceLock<Mutex<Option<Termios>>> = OnceLock::new();

#[cfg(any(target_os = "linux", target_os = "android"))]
const VMIN_IDX: usize = 6;
#[cfg(any(target_os = "linux", target_os = "android"))]
const VTIME_IDX: usize = 5;
#[cfg(not(any(target_os = "linux", target_os = "android")))]
const VMIN_IDX: usize = 16;
#[cfg(not(any(target_os = "linux", target_os = "android")))]
const VTIME_IDX: usize = 17;

fn tty_line_enter() -> Result<bool, String> {
    unsafe {
        if isatty(0) == 0 {
            return Ok(false);
        }
        let mut orig: Termios = std::mem::zeroed();
        if tcgetattr(0, &mut orig) != 0 {
            return Err(format!("tcgetattr failed: errno={}", errno()));
        }
        let mut slot = LINE_SAVED_TERMIOS.get_or_init(|| Mutex::new(None)).lock().unwrap();
        if slot.is_none() {
            *slot = Some(orig);
        }
        let mut raw = orig;
        cfmakeraw(&mut raw);
        raw.c_oflag = orig.c_oflag; // keep OPOST/ONLCR: println output stays normal
        raw.c_cc[VMIN_IDX] = 1;
        raw.c_cc[VTIME_IDX] = 0;
        if tcsetattr(0, TCSANOW, &raw) != 0 {
            return Err(format!("tcsetattr line-raw failed: errno={}", errno()));
        }
    }
    Ok(true)
}

fn tty_line_exit() -> bool {
    unsafe {
        if let Some(m) = LINE_SAVED_TERMIOS.get() {
            if let Some(orig) = m.lock().unwrap().take() {
                let _ = tcsetattr(0, TCSANOW, &orig);
                return true;
            }
        }
    }
    false
}

fn tty_raw_exit() -> bool {
    unsafe {
        let cleanup = b"\x1b[?1004l\x1b[?2004l\x1b[?1006l\x1b[?1002l\x1b[?1000l\x1b[?25h\x1b[0m\x1b[?1049l";
        let _ = write_all_fd(1, cleanup);
        set_nonblock(0, false);
        if let Some(m) = SAVED_TERMIOS.get() {
            if let Some(orig) = m.lock().unwrap().take() {
                let _ = tcsetattr(0, TCSANOW, &orig);
                return true;
            }
        }
    }
    false
}

fn tty_size() -> (u16, u16) {
    unsafe {
        let mut ws = Winsize::default();
        if ioctl(1, TIOCGWINSZ, &mut ws) == 0 && ws.ws_row > 0 && ws.ws_col > 0 {
            return (ws.ws_row, ws.ws_col);
        }
        if ioctl(0, TIOCGWINSZ, &mut ws) == 0 && ws.ws_row > 0 && ws.ws_col > 0 {
            return (ws.ws_row, ws.ws_col);
        }
    }
    (24, 80)
}

// ── PTY Registry ─────────────────────────────────────────────────────────────

struct PtyProc {
    master_fd: c_int,
    child_pid: c_int,
    exited: Option<i32>,
}

impl Drop for PtyProc {
    fn drop(&mut self) {
        if self.master_fd >= 0 {
            unsafe {
                close(self.master_fd);
            }
            self.master_fd = -1;
        }
    }
}

static NEXT_ID: AtomicI64 = AtomicI64::new(1);
static PTYS: OnceLock<Mutex<HashMap<i64, PtyProc>>> = OnceLock::new();

fn ptys() -> &'static Mutex<HashMap<i64, PtyProc>> {
    PTYS.get_or_init(|| Mutex::new(HashMap::new()))
}

fn pty_spawn(
    cmd: &str,
    argv: &[String],
    rows: u16,
    cols: u16,
    cwd: Option<&str>,
    env_overrides: &[(String, String)],
) -> Result<(i64, c_int, c_int), String> {
    unsafe {
        let master = posix_openpt(O_RDWR | O_NOCTTY);
        if master < 0 {
            return Err(format!("posix_openpt failed: errno={}", errno()));
        }
        if grantpt(master) != 0 || unlockpt(master) != 0 {
            close(master);
            return Err(format!("grantpt/unlockpt failed: errno={}", errno()));
        }
        let sname_ptr = ptsname(master);
        if sname_ptr.is_null() {
            close(master);
            return Err("ptsname returned null".into());
        }
        let slave_name = CStr::from_ptr(sname_ptr).to_owned();
        let _ = fcntl(master, F_SETFD, FD_CLOEXEC);

        let ws = Winsize {
            ws_row: rows.max(1),
            ws_col: cols.max(1),
            ws_xpixel: 0,
            ws_ypixel: 0,
        };
        let _ = ioctl(master, TIOCSWINSZ, &ws);

        // Prepare C strings before fork
        let c_cmd = CString::new(cmd).map_err(|_| "invalid cmd")?;
        let mut c_args: Vec<CString> = Vec::with_capacity(argv.len() + 1);
        c_args.push(c_cmd.clone());
        for a in argv {
            c_args.push(CString::new(a.as_str()).map_err(|_| "invalid arg")?);
        }
        let mut c_argv_ptrs: Vec<*const c_char> = c_args.iter().map(|s| s.as_ptr()).collect();
        c_argv_ptrs.push(ptr::null());
        let c_cwd = match cwd {
            Some(d) if !d.is_empty() => Some(CString::new(d).map_err(|_| "invalid cwd")?),
            _ => None,
        };

        let pid = fork();
        if pid < 0 {
            close(master);
            return Err(format!("fork failed: errno={}", errno()));
        }
        if pid == 0 {
            // Child process
            let _ = setsid();
            let slave = open(slave_name.as_ptr(), O_RDWR);
            if slave < 0 {
                _exit(126);
            }
            let _ = ioctl(slave, TIOCSCTTY, 0 as c_int);
            let _ = ioctl(slave, TIOCSWINSZ, &ws);
            let _ = dup2(slave, 0);
            let _ = dup2(slave, 1);
            let _ = dup2(slave, 2);
            if slave > 2 {
                close(slave);
            }
            close(master);

            if let Some(ref d) = c_cwd {
                let _ = chdir(d.as_ptr());
            }
            env::set_var("TERM", "xterm-256color");
            env::set_var("COLORTERM", "truecolor");
            env::set_var("LOOM_MUX", "1");
            for (k, v) in env_overrides {
                if v.is_empty() && k.starts_with('-') {
                    env::remove_var(&k[1..]);
                } else {
                    env::set_var(k, v);
                }
            }
            execvp(c_cmd.as_ptr(), c_argv_ptrs.as_ptr());
            _exit(127);
        }

        // Parent
        set_nonblock(master, true);
        let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
        ptys().lock().unwrap().insert(
            id,
            PtyProc {
                master_fd: master,
                child_pid: pid,
                exited: None,
            },
        );
        Ok((id, pid, master))
    }
}

// ── Real `libghostty-vt.so` Lazy `dlopen` FFI ────────────────────────────────

type GhosttyResult = i32; // 0 = GHOSTTY_SUCCESS
type GhosttyTerminal = *mut c_void;
type GhosttyRenderState = *mut c_void;
type GhosttyRenderStateRowIterator = *mut c_void;
type GhosttyRenderStateRowCells = *mut c_void;
type GhosttyFormatter = *mut c_void;
type GhosttyCell = u64;

const GHOSTTY_TERMINAL_OPT_USERDATA: i32 = 0;
const GHOSTTY_TERMINAL_OPT_WRITE_PTY: i32 = 1;

const GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN: i32 = 6;
const GHOSTTY_TERMINAL_DATA_CURSOR_VISIBLE: i32 = 7;
const GHOSTTY_TERMINAL_DATA_MOUSE_TRACKING: i32 = 11;
const GHOSTTY_TERMINAL_DATA_TITLE: i32 = 12;

const GHOSTTY_RENDER_STATE_DATA_COLS: i32 = 1;
const GHOSTTY_RENDER_STATE_DATA_ROWS: i32 = 2;
const GHOSTTY_RENDER_STATE_DATA_DIRTY: i32 = 3;
const GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR: i32 = 4;
const GHOSTTY_RENDER_STATE_DATA_CURSOR_VISIBLE: i32 = 11;
const GHOSTTY_RENDER_STATE_DATA_CURSOR_VIEWPORT_HAS_VALUE: i32 = 14;
const GHOSTTY_RENDER_STATE_DATA_CURSOR_VIEWPORT_X: i32 = 15;
const GHOSTTY_RENDER_STATE_DATA_CURSOR_VIEWPORT_Y: i32 = 16;
const GHOSTTY_RENDER_STATE_OPTION_DIRTY: i32 = 0;

const GHOSTTY_RENDER_STATE_ROW_DATA_DIRTY: i32 = 1;
const GHOSTTY_RENDER_STATE_ROW_DATA_CELLS: i32 = 3;
const GHOSTTY_RENDER_STATE_ROW_OPTION_DIRTY: i32 = 0;

const GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW: i32 = 1;
const GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE: i32 = 2;
const GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR: i32 = 5;
const GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR: i32 = 6;
const GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_HAS_STYLING: i32 = 8;
const GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8: i32 = 9;

const GHOSTTY_CELL_DATA_WIDE: i32 = 3;
const GHOSTTY_CELL_WIDE_SPACER_TAIL: i32 = 2;
const GHOSTTY_CELL_WIDE_SPACER_HEAD: i32 = 3;

#[repr(C)]
#[derive(Clone, Copy, Default)]
struct GhosttyColorRgb {
    r: u8,
    g: u8,
    b: u8,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
struct GhosttyString {
    ptr: *const u8,
    len: usize,
}

#[repr(C)]
#[derive(Clone, Copy)]
struct GhosttyBuffer {
    ptr: *mut u8,
    cap: usize,
    len: usize,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
struct GhosttyStyleColor {
    tag: i32,
    _pad: u32,
    value: u64,
}

#[repr(C)]
#[derive(Clone, Copy)]
struct GhosttyStyle {
    size: usize,
    fg_color: GhosttyStyleColor,
    bg_color: GhosttyStyleColor,
    underline_color: GhosttyStyleColor,
    bold: bool,
    italic: bool,
    faint: bool,
    blink: bool,
    inverse: bool,
    invisible: bool,
    strikethrough: bool,
    overline: bool,
    underline: c_int,
}

impl Default for GhosttyStyle {
    fn default() -> Self {
        Self {
            size: std::mem::size_of::<Self>(),
            fg_color: GhosttyStyleColor::default(),
            bg_color: GhosttyStyleColor::default(),
            underline_color: GhosttyStyleColor::default(),
            bold: false,
            italic: false,
            faint: false,
            blink: false,
            inverse: false,
            invisible: false,
            strikethrough: false,
            overline: false,
            underline: 0,
        }
    }
}

#[repr(C)]
#[derive(Clone, Copy)]
struct GhosttyFormatterScreenExtra {
    size: usize,
    cursor: bool,
    style: bool,
    hyperlink: bool,
    protection: bool,
    kitty_keyboard: bool,
    charsets: bool,
}

#[repr(C)]
#[derive(Clone, Copy)]
struct GhosttyFormatterTerminalExtra {
    size: usize,
    palette: bool,
    modes: bool,
    scrolling_region: bool,
    tabstops: bool,
    pwd: bool,
    keyboard: bool,
    screen: GhosttyFormatterScreenExtra,
}

#[repr(C)]
#[derive(Clone, Copy)]
struct GhosttyFormatterTerminalOptions {
    size: usize,
    emit: i32, // 0=PLAIN, 1=VT, 2=HTML
    unwrap: bool,
    trim: bool,
    extra: GhosttyFormatterTerminalExtra,
    selection: *const c_void,
}

#[repr(C)]
#[derive(Clone, Copy)]
struct GhosttyScrollViewport {
    tag: i32, // 0=TOP, 1=BOTTOM, 2=DELTA, 3=ROW
    _pad: u32,
    val0: i64,
    val1: u64,
}

type FnGhosttyFree = unsafe extern "C" fn(*const c_void, *mut u8, usize);
type FnTerminalNew = unsafe extern "C" fn(*const c_void, *mut GhosttyTerminal, u16, u16) -> GhosttyResult;
type FnTerminalFree = unsafe extern "C" fn(GhosttyTerminal);
type FnTerminalVtWrite = unsafe extern "C" fn(GhosttyTerminal, *const u8, usize);
type FnTerminalResize = unsafe extern "C" fn(GhosttyTerminal, u16, u16, u32, u32) -> GhosttyResult;
type FnTerminalGet = unsafe extern "C" fn(GhosttyTerminal, i32, *mut c_void) -> GhosttyResult;
type FnTerminalSet = unsafe extern "C" fn(GhosttyTerminal, i32, *const c_void) -> GhosttyResult;
type FnTerminalScrollViewport = unsafe extern "C" fn(GhosttyTerminal, GhosttyScrollViewport);

type FnRenderStateNew = unsafe extern "C" fn(*const c_void, *mut GhosttyRenderState) -> GhosttyResult;
type FnRenderStateFree = unsafe extern "C" fn(GhosttyRenderState);
type FnRenderStateUpdate = unsafe extern "C" fn(GhosttyRenderState, GhosttyTerminal) -> GhosttyResult;
type FnRenderStateGet = unsafe extern "C" fn(GhosttyRenderState, i32, *mut c_void) -> GhosttyResult;
type FnRenderStateSet = unsafe extern "C" fn(GhosttyRenderState, i32, *const c_void) -> GhosttyResult;

type FnRowIterNew = unsafe extern "C" fn(*const c_void, *mut GhosttyRenderStateRowIterator) -> GhosttyResult;
type FnRowIterFree = unsafe extern "C" fn(GhosttyRenderStateRowIterator);
type FnRowIterNext = unsafe extern "C" fn(GhosttyRenderStateRowIterator) -> bool;
type FnRowGet = unsafe extern "C" fn(GhosttyRenderStateRowIterator, i32, *mut c_void) -> GhosttyResult;
type FnRowSet = unsafe extern "C" fn(GhosttyRenderStateRowIterator, i32, *const c_void) -> GhosttyResult;

type FnRowCellsNew = unsafe extern "C" fn(*const c_void, *mut GhosttyRenderStateRowCells) -> GhosttyResult;
type FnRowCellsFree = unsafe extern "C" fn(GhosttyRenderStateRowCells);
type FnRowCellsNext = unsafe extern "C" fn(GhosttyRenderStateRowCells) -> bool;
type FnRowCellsGet = unsafe extern "C" fn(GhosttyRenderStateRowCells, i32, *mut c_void) -> GhosttyResult;
type FnCellGet = unsafe extern "C" fn(GhosttyCell, i32, *mut c_void) -> GhosttyResult;

type FnFormatterNew = unsafe extern "C" fn(
    *const c_void,
    *mut GhosttyFormatter,
    GhosttyTerminal,
    GhosttyFormatterTerminalOptions,
) -> GhosttyResult;
type FnFormatterAlloc =
    unsafe extern "C" fn(GhosttyFormatter, *const c_void, *mut *mut u8, *mut usize) -> GhosttyResult;
type FnFormatterFree = unsafe extern "C" fn(GhosttyFormatter);

struct GhosttyVtLib {
    _handle: *mut c_void,
    loaded_path: String,
    ghostty_free: FnGhosttyFree,
    terminal_new: FnTerminalNew,
    terminal_free: FnTerminalFree,
    terminal_vt_write: FnTerminalVtWrite,
    terminal_resize: FnTerminalResize,
    terminal_get: FnTerminalGet,
    terminal_set: FnTerminalSet,
    terminal_scroll_viewport: Option<FnTerminalScrollViewport>,
    render_state_new: FnRenderStateNew,
    render_state_free: FnRenderStateFree,
    render_state_update: FnRenderStateUpdate,
    render_state_get: FnRenderStateGet,
    render_state_set: FnRenderStateSet,
    row_iter_new: FnRowIterNew,
    row_iter_free: FnRowIterFree,
    row_iter_next: FnRowIterNext,
    row_get: FnRowGet,
    row_set: FnRowSet,
    row_cells_new: FnRowCellsNew,
    row_cells_free: FnRowCellsFree,
    row_cells_next: FnRowCellsNext,
    row_cells_get: FnRowCellsGet,
    cell_get: Option<FnCellGet>,
    formatter_new: Option<FnFormatterNew>,
    formatter_alloc: Option<FnFormatterAlloc>,
    formatter_free: Option<FnFormatterFree>,
}

unsafe impl Send for GhosttyVtLib {}
unsafe impl Sync for GhosttyVtLib {}

unsafe fn load_sym<T>(handle: *mut c_void, name: &str) -> Option<T> {
    let cname = CString::new(name).ok()?;
    let p = dlsym(handle, cname.as_ptr());
    if p.is_null() {
        None
    } else {
        Some(std::mem::transmute_copy(&p))
    }
}

static GHOSTTY_LIB: OnceLock<Option<GhosttyVtLib>> = OnceLock::new();

fn ghostty_lib() -> Option<&'static GhosttyVtLib> {
    GHOSTTY_LIB
        .get_or_init(|| {
            let mut candidates: Vec<String> = Vec::new();
            if let Ok(explicit) = env::var("LOOMUX_LIBGHOSTTY_VT") {
                if !explicit.is_empty() {
                    candidates.push(explicit);
                }
            }
            candidates.push("libghostty-vt.so".into());
            candidates.push("libghostty-vt.so.0".into());
            candidates.push("/run/current-system/sw/lib/libghostty-vt.so".into());
            if let Ok(home) = env::var("HOME") {
                candidates.push(format!("{home}/.nix-profile/lib/libghostty-vt.so"));
            }

            for path in candidates {
                let Ok(cpath) = CString::new(path.as_str()) else {
                    continue;
                };
                let handle = unsafe { dlopen(cpath.as_ptr(), RTLD_LAZY | RTLD_LOCAL) };
                if handle.is_null() {
                    continue;
                }
                unsafe {
                    let loaded = (|| -> Option<GhosttyVtLib> {
                        Some(GhosttyVtLib {
                            _handle: handle,
                            loaded_path: path.clone(),
                            ghostty_free: load_sym(handle, "ghostty_free")?,
                            terminal_new: load_sym(handle, "ghostty_terminal_new")?,
                            terminal_free: load_sym(handle, "ghostty_terminal_free")?,
                            terminal_vt_write: load_sym(handle, "ghostty_terminal_vt_write")?,
                            terminal_resize: load_sym(handle, "ghostty_terminal_resize")?,
                            terminal_get: load_sym(handle, "ghostty_terminal_get")?,
                            terminal_set: load_sym(handle, "ghostty_terminal_set")?,
                            terminal_scroll_viewport: load_sym(handle, "ghostty_terminal_scroll_viewport"),
                            render_state_new: load_sym(handle, "ghostty_render_state_new")?,
                            render_state_free: load_sym(handle, "ghostty_render_state_free")?,
                            render_state_update: load_sym(handle, "ghostty_render_state_update")?,
                            render_state_get: load_sym(handle, "ghostty_render_state_get")?,
                            render_state_set: load_sym(handle, "ghostty_render_state_set")?,
                            row_iter_new: load_sym(handle, "ghostty_render_state_row_iterator_new")?,
                            row_iter_free: load_sym(handle, "ghostty_render_state_row_iterator_free")?,
                            row_iter_next: load_sym(handle, "ghostty_render_state_row_iterator_next")?,
                            row_get: load_sym(handle, "ghostty_render_state_row_get")?,
                            row_set: load_sym(handle, "ghostty_render_state_row_set")?,
                            row_cells_new: load_sym(handle, "ghostty_render_state_row_cells_new")?,
                            row_cells_free: load_sym(handle, "ghostty_render_state_row_cells_free")?,
                            row_cells_next: load_sym(handle, "ghostty_render_state_row_cells_next")?,
                            row_cells_get: load_sym(handle, "ghostty_render_state_row_cells_get")?,
                            cell_get: load_sym(handle, "ghostty_cell_get"),
                            formatter_new: load_sym(handle, "ghostty_formatter_terminal_new"),
                            formatter_alloc: load_sym(handle, "ghostty_formatter_format_alloc"),
                            formatter_free: load_sym(handle, "ghostty_formatter_free"),
                        })
                    })();
                    if let Some(lib) = loaded {
                        return Some(lib);
                    }
                    dlclose(handle);
                }
            }
            None
        })
        .as_ref()
}

// ── Side-band OSC 133 / OSC 9 / OSC 777 / OSC 0/2 Scanner ────────────────────

#[derive(Clone, Debug)]
struct OscEvent {
    kind: &'static str,
    payload: String,
}

#[derive(Default)]
struct OscScanner {
    in_esc: bool,
    in_osc: bool,
    osc_esc: bool,
    buf: Vec<u8>,
}

impl OscScanner {
    fn feed(&mut self, bytes: &[u8]) -> Vec<OscEvent> {
        let mut events = Vec::new();
        for &b in bytes {
            if self.in_osc {
                if self.osc_esc {
                    self.osc_esc = false;
                    if b == b'\\' {
                        self.flush_osc(&mut events);
                        self.in_osc = false;
                        continue;
                    } else {
                        self.buf.push(0x1b);
                        self.buf.push(b);
                        continue;
                    }
                }
                if b == 0x07 {
                    self.flush_osc(&mut events);
                    self.in_osc = false;
                } else if b == 0x1b {
                    self.osc_esc = true;
                } else if self.buf.len() < 4096 {
                    self.buf.push(b);
                }
            } else if self.in_esc {
                self.in_esc = false;
                if b == b']' {
                    self.in_osc = true;
                    self.osc_esc = false;
                    self.buf.clear();
                }
            } else if b == 0x1b {
                self.in_esc = true;
            }
        }
        events
    }

    fn flush_osc(&mut self, out: &mut Vec<OscEvent>) {
        let s = String::from_utf8_lossy(&self.buf).into_owned();
        if let Some(rest) = s.strip_prefix("133;") {
            if rest.starts_with('A') {
                out.push(OscEvent { kind: "prompt-start", payload: rest.to_string() });
            } else if rest.starts_with('B') {
                out.push(OscEvent { kind: "cmd-start", payload: rest.to_string() });
            } else if rest.starts_with('C') {
                out.push(OscEvent { kind: "cmd-exec", payload: rest.to_string() });
            } else if rest.starts_with('D') {
                out.push(OscEvent { kind: "cmd-done", payload: rest.to_string() });
            }
        } else if let Some(rest) = s.strip_prefix("9;") {
            out.push(OscEvent { kind: "notify", payload: rest.to_string() });
        } else if let Some(rest) = s.strip_prefix("777;") {
            out.push(OscEvent { kind: "notify", payload: rest.to_string() });
        } else if let Some(rest) = s.strip_prefix("0;").or_else(|| s.strip_prefix("2;")) {
            out.push(OscEvent { kind: "title", payload: rest.to_string() });
        }
        self.buf.clear();
    }
}

// ── Built-in Fallback VT (used only if libghostty-vt.so is absent) ───────────

struct BuiltinVt {
    rows: u16,
    cols: u16,
    grid: Vec<Vec<char>>,
    cur_r: usize,
    cur_c: usize,
    dirty: bool,
    alt_screen: bool,
    esc_state: u8, // 0=normal, 1=ESC, 2=CSI, 3=OSC
    csi_buf: String,
}

impl BuiltinVt {
    fn new(rows: u16, cols: u16) -> Self {
        let r = rows.max(1) as usize;
        let c = cols.max(1) as usize;
        Self {
            rows: rows.max(1),
            cols: cols.max(1),
            grid: vec![vec![' '; c]; r],
            cur_r: 0,
            cur_c: 0,
            dirty: true,
            alt_screen: false,
            esc_state: 0,
            csi_buf: String::new(),
        }
    }

    fn resize(&mut self, rows: u16, cols: u16) {
        let r = rows.max(1) as usize;
        let c = cols.max(1) as usize;
        self.rows = rows.max(1);
        self.cols = cols.max(1);
        self.grid.resize(r, vec![' '; c]);
        for row in &mut self.grid {
            row.resize(c, ' ');
        }
        self.cur_r = self.cur_r.min(r - 1);
        self.cur_c = self.cur_c.min(c - 1);
        self.dirty = true;
    }

    fn feed(&mut self, bytes: &[u8]) {
        let s = String::from_utf8_lossy(bytes);
        for ch in s.chars() {
            match self.esc_state {
                1 => {
                    if ch == '[' {
                        self.esc_state = 2;
                        self.csi_buf.clear();
                    } else if ch == ']' {
                        self.esc_state = 3;
                    } else {
                        self.esc_state = 0;
                    }
                }
                2 => {
                    if ('@'..='~').contains(&ch) {
                        self.handle_csi(ch);
                        self.esc_state = 0;
                    } else {
                        self.csi_buf.push(ch);
                    }
                }
                3 => {
                    if ch == '\x07' || ch == '\\' {
                        self.esc_state = 0;
                    }
                }
                _ => match ch {
                    '\x1b' => self.esc_state = 1,
                    '\r' => self.cur_c = 0,
                    '\n' => {
                        if self.cur_r + 1 >= self.rows as usize {
                            self.grid.remove(0);
                            self.grid.push(vec![' '; self.cols as usize]);
                        } else {
                            self.cur_r += 1;
                        }
                    }
                    '\x08' => {
                        self.cur_c = self.cur_c.saturating_sub(1);
                    }
                    c if !c.is_control() => {
                        if self.cur_c >= self.cols as usize {
                            self.cur_c = 0;
                            if self.cur_r + 1 >= self.rows as usize {
                                self.grid.remove(0);
                                self.grid.push(vec![' '; self.cols as usize]);
                            } else {
                                self.cur_r += 1;
                            }
                        }
                        self.grid[self.cur_r][self.cur_c] = c;
                        self.cur_c += 1;
                    }
                    _ => {}
                },
            }
        }
        self.dirty = true;
    }

    fn handle_csi(&mut self, cmd: char) {
        let p = self.csi_buf.as_str();
        match cmd {
            'H' | 'f' => {
                let mut parts = p.split(';');
                let r = parts.next().and_then(|s| s.parse::<usize>().ok()).unwrap_or(1).saturating_sub(1);
                let c = parts.next().and_then(|s| s.parse::<usize>().ok()).unwrap_or(1).saturating_sub(1);
                self.cur_r = r.min(self.rows as usize - 1);
                self.cur_c = c.min(self.cols as usize - 1);
            }
            'J' => {
                for row in &mut self.grid {
                    row.fill(' ');
                }
            }
            'K' => {
                for x in self.cur_c..self.cols as usize {
                    self.grid[self.cur_r][x] = ' ';
                }
            }
            'h' if p == "?1049" => self.alt_screen = true,
            'l' if p == "?1049" => self.alt_screen = false,
            _ => {}
        }
    }

    fn render_viewport(&mut self, top_row: u16, left_col: u16, force_full: bool) -> (String, bool) {
        if !self.dirty && !force_full {
            return (String::new(), false);
        }
        self.dirty = false;
        let mut out = String::with_capacity(self.rows as usize * (self.cols as usize + 16));
        for (y, row) in self.grid.iter().enumerate() {
            let _ = write!(out, "\x1b[{};{}H\x1b[0m", top_row as usize + y, left_col as usize);
            for &ch in row {
                out.push(ch);
            }
        }
        (out, true)
    }

    fn plain(&self) -> String {
        self.grid
            .iter()
            .map(|r| r.iter().collect::<String>().trim_end().to_string())
            .collect::<Vec<_>>()
            .join("\n")
    }
}

// ── Ghostty VT Session Wrapper ───────────────────────────────────────────────

struct WritePtyBox {
    chunks: Vec<Vec<u8>>,
}

unsafe extern "C" fn ghostty_write_pty_cb(
    _term: GhosttyTerminal,
    userdata: *mut c_void,
    data: *const u8,
    len: usize,
) {
    if userdata.is_null() || data.is_null() || len == 0 {
        return;
    }
    let bx = &mut *(userdata as *mut WritePtyBox);
    let slice = std::slice::from_raw_parts(data, len);
    bx.chunks.push(slice.to_vec());
}

struct GhosttySession {
    lib: &'static GhosttyVtLib,
    term: GhosttyTerminal,
    rstate: GhosttyRenderState,
    row_iter: GhosttyRenderStateRowIterator,
    row_cells: GhosttyRenderStateRowCells,
    pty_box: Box<WritePtyBox>,
}

unsafe impl Send for GhosttySession {}

impl GhosttySession {
    fn new(lib: &'static GhosttyVtLib, rows: u16, cols: u16) -> Option<Self> {
        let mut term: GhosttyTerminal = ptr::null_mut();
        let mut rstate: GhosttyRenderState = ptr::null_mut();
        let mut row_iter: GhosttyRenderStateRowIterator = ptr::null_mut();
        let mut row_cells: GhosttyRenderStateRowCells = ptr::null_mut();
        unsafe {
            if (lib.terminal_new)(ptr::null(), &mut term, cols.max(1), rows.max(1)) != 0 || term.is_null() {
                return None;
            }
            if (lib.render_state_new)(ptr::null(), &mut rstate) != 0
                || (lib.row_iter_new)(ptr::null(), &mut row_iter) != 0
                || (lib.row_cells_new)(ptr::null(), &mut row_cells) != 0
            {
                if !row_cells.is_null() { (lib.row_cells_free)(row_cells); }
                if !row_iter.is_null() { (lib.row_iter_free)(row_iter); }
                if !rstate.is_null() { (lib.render_state_free)(rstate); }
                (lib.terminal_free)(term);
                return None;
            }
            let mut pty_box = Box::new(WritePtyBox { chunks: Vec::new() });
            let ud_ptr = (&mut *pty_box as *mut WritePtyBox) as *const c_void;
            let _ = (lib.terminal_set)(term, GHOSTTY_TERMINAL_OPT_USERDATA, ud_ptr);
            let _ = (lib.terminal_set)(
                term,
                GHOSTTY_TERMINAL_OPT_WRITE_PTY,
                ghostty_write_pty_cb as *const c_void,
            );
            Some(Self {
                lib,
                term,
                rstate,
                row_iter,
                row_cells,
                pty_box,
            })
        }
    }

    fn feed(&mut self, bytes: &[u8]) -> Vec<Vec<u8>> {
        self.pty_box.chunks.clear();
        unsafe {
            (self.lib.terminal_vt_write)(self.term, bytes.as_ptr(), bytes.len());
        }
        std::mem::take(&mut self.pty_box.chunks)
    }

    fn resize(&mut self, rows: u16, cols: u16) -> bool {
        unsafe { (self.lib.terminal_resize)(self.term, cols.max(1), rows.max(1), 0, 0) == 0 }
    }

    fn scroll(&mut self, tag: i32, delta: i64) {
        if let Some(f) = self.lib.terminal_scroll_viewport {
            let sv = GhosttyScrollViewport {
                tag,
                _pad: 0,
                val0: delta,
                val1: 0,
            };
            unsafe { f(self.term, sv) };
        }
    }

    fn alt_screen(&self) -> bool {
        let mut screen: i32 = 0;
        unsafe {
            let _ = (self.lib.terminal_get)(
                self.term,
                GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN,
                &mut screen as *mut i32 as *mut c_void,
            );
        }
        screen == 1
    }

    fn mouse_tracking(&self) -> bool {
        let mut mt: bool = false;
        unsafe {
            let _ = (self.lib.terminal_get)(
                self.term,
                GHOSTTY_TERMINAL_DATA_MOUSE_TRACKING,
                &mut mt as *mut bool as *mut c_void,
            );
        }
        mt
    }

    fn title(&self) -> String {
        let mut gs = GhosttyString::default();
        unsafe {
            if (self.lib.terminal_get)(
                self.term,
                GHOSTTY_TERMINAL_DATA_TITLE,
                &mut gs as *mut GhosttyString as *mut c_void,
            ) == 0
                && !gs.ptr.is_null()
                && gs.len > 0
            {
                let sl = std::slice::from_raw_parts(gs.ptr, gs.len);
                return String::from_utf8_lossy(sl).into_owned();
            }
        }
        String::new()
    }

    fn format(&self, emit: i32, unwrap: bool) -> Option<String> {
        let (Some(f_new), Some(f_alloc), Some(f_free)) =
            (self.lib.formatter_new, self.lib.formatter_alloc, self.lib.formatter_free)
        else {
            return None;
        };
        let opts = GhosttyFormatterTerminalOptions {
            size: std::mem::size_of::<GhosttyFormatterTerminalOptions>(),
            emit,
            unwrap,
            trim: true,
            extra: GhosttyFormatterTerminalExtra {
                size: std::mem::size_of::<GhosttyFormatterTerminalExtra>(),
                palette: false,
                modes: false,
                scrolling_region: false,
                tabstops: false,
                pwd: false,
                keyboard: false,
                screen: GhosttyFormatterScreenExtra {
                    size: std::mem::size_of::<GhosttyFormatterScreenExtra>(),
                    cursor: false,
                    style: false,
                    hyperlink: false,
                    protection: false,
                    kitty_keyboard: false,
                    charsets: false,
                },
            },
            selection: ptr::null(),
        };
        let mut fmt_handle: GhosttyFormatter = ptr::null_mut();
        unsafe {
            if f_new(ptr::null(), &mut fmt_handle, self.term, opts) != 0 || fmt_handle.is_null() {
                return None;
            }
            let mut out_ptr: *mut u8 = ptr::null_mut();
            let mut out_len: usize = 0;
            let rc = f_alloc(fmt_handle, ptr::null(), &mut out_ptr, &mut out_len);
            f_free(fmt_handle);
            if rc != 0 || out_ptr.is_null() {
                return None;
            }
            let slice = std::slice::from_raw_parts(out_ptr, out_len);
            let s = String::from_utf8_lossy(slice).into_owned();
            (self.lib.ghostty_free)(ptr::null(), out_ptr, out_len);
            Some(s)
        }
    }

    /// Render visible viewport into positioned ANSI escape sequences using Ghostty's dirty-row state.
    fn render_viewport(
        &mut self,
        top_row: u16,
        left_col: u16,
        force_full: bool,
    ) -> (String, bool, u16, u16, bool) {
        unsafe {
            let _ = (self.lib.render_state_update)(self.rstate, self.term);
            let mut dirty_state: i32 = 0;
            let _ = (self.lib.render_state_get)(
                self.rstate,
                GHOSTTY_RENDER_STATE_DATA_DIRTY,
                &mut dirty_state as *mut i32 as *mut c_void,
            );
            let mut cur_vis: bool = true;
            let _ = (self.lib.render_state_get)(
                self.rstate,
                GHOSTTY_RENDER_STATE_DATA_CURSOR_VISIBLE,
                &mut cur_vis as *mut bool as *mut c_void,
            );
            let mut cur_has: bool = false;
            let _ = (self.lib.render_state_get)(
                self.rstate,
                GHOSTTY_RENDER_STATE_DATA_CURSOR_VIEWPORT_HAS_VALUE,
                &mut cur_has as *mut bool as *mut c_void,
            );
            let mut cur_x: u16 = 0;
            let mut cur_y: u16 = 0;
            if cur_has {
                let _ = (self.lib.render_state_get)(
                    self.rstate,
                    GHOSTTY_RENDER_STATE_DATA_CURSOR_VIEWPORT_X,
                    &mut cur_x as *mut u16 as *mut c_void,
                );
                let _ = (self.lib.render_state_get)(
                    self.rstate,
                    GHOSTTY_RENDER_STATE_DATA_CURSOR_VIEWPORT_Y,
                    &mut cur_y as *mut u16 as *mut c_void,
                );
            } else {
                cur_vis = false;
            }

            if dirty_state == 0 && !force_full {
                return (String::new(), false, cur_y, cur_x, cur_vis);
            }

            let mut cols: u16 = 80;
            let mut rows: u16 = 24;
            let _ = (self.lib.render_state_get)(
                self.rstate,
                GHOSTTY_RENDER_STATE_DATA_COLS,
                &mut cols as *mut u16 as *mut c_void,
            );
            let _ = (self.lib.render_state_get)(
                self.rstate,
                GHOSTTY_RENDER_STATE_DATA_ROWS,
                &mut rows as *mut u16 as *mut c_void,
            );

            let _ = (self.lib.render_state_get)(
                self.rstate,
                GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR,
                &mut self.row_iter as *mut GhosttyRenderStateRowIterator as *mut c_void,
            );

            let full = force_full || dirty_state == 2;
            let mut out = String::with_capacity(rows as usize * (cols as usize + 24));
            let mut row_idx: u16 = 0;
            let mut utf8_buf = [0u8; 64];
            let mut rendered_any = false;

            while (self.lib.row_iter_next)(self.row_iter) {
                let mut row_dirty: bool = false;
                let _ = (self.lib.row_get)(
                    self.row_iter,
                    GHOSTTY_RENDER_STATE_ROW_DATA_DIRTY,
                    &mut row_dirty as *mut bool as *mut c_void,
                );
                if full || row_dirty {
                    rendered_any = true;
                    let _ = write!(out, "\x1b[{};{}H\x1b[0m", top_row + row_idx, left_col);
                    let _ = (self.lib.row_get)(
                        self.row_iter,
                        GHOSTTY_RENDER_STATE_ROW_DATA_CELLS,
                        &mut self.row_cells as *mut GhosttyRenderStateRowCells as *mut c_void,
                    );

                    // Track active SGR to minimize escape overhead per row
                    let mut cur_fg: Option<(u8, u8, u8)> = None;
                    let mut cur_bg: Option<(u8, u8, u8)> = None;
                    let mut cur_flags: u8 = 0;

                    while (self.lib.row_cells_next)(self.row_cells) {
                        // Skip wide-character spacer tails so we never double-advance the cursor
                        if let Some(cell_get) = self.lib.cell_get {
                            let mut raw_cell: GhosttyCell = 0;
                            if (self.lib.row_cells_get)(
                                self.row_cells,
                                GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW,
                                &mut raw_cell as *mut GhosttyCell as *mut c_void,
                            ) == 0
                            {
                                let mut wide: i32 = 0;
                                if cell_get(raw_cell, GHOSTTY_CELL_DATA_WIDE, &mut wide as *mut i32 as *mut c_void) == 0
                                    && (wide == GHOSTTY_CELL_WIDE_SPACER_TAIL || wide == GHOSTTY_CELL_WIDE_SPACER_HEAD)
                                {
                                    continue;
                                }
                            }
                        }

                        let mut has_styling = false;
                        let _ = (self.lib.row_cells_get)(
                            self.row_cells,
                            GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_HAS_STYLING,
                            &mut has_styling as *mut bool as *mut c_void,
                        );

                        let mut want_fg: Option<(u8, u8, u8)> = None;
                        let mut want_bg: Option<(u8, u8, u8)> = None;
                        let mut want_flags: u8 = 0;

                        if has_styling {
                            let mut fg = GhosttyColorRgb::default();
                            if (self.lib.row_cells_get)(
                                self.row_cells,
                                GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR,
                                &mut fg as *mut GhosttyColorRgb as *mut c_void,
                            ) == 0
                            {
                                want_fg = Some((fg.r, fg.g, fg.b));
                            }
                            let mut bg = GhosttyColorRgb::default();
                            if (self.lib.row_cells_get)(
                                self.row_cells,
                                GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR,
                                &mut bg as *mut GhosttyColorRgb as *mut c_void,
                            ) == 0
                            {
                                want_bg = Some((bg.r, bg.g, bg.b));
                            }
                            let mut style = GhosttyStyle::default();
                            if (self.lib.row_cells_get)(
                                self.row_cells,
                                GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE,
                                &mut style as *mut GhosttyStyle as *mut c_void,
                            ) == 0
                            {
                                if style.bold { want_flags |= 1; }
                                if style.faint { want_flags |= 2; }
                                if style.italic { want_flags |= 4; }
                                if style.underline != 0 { want_flags |= 8; }
                                if style.inverse { want_flags |= 16; }
                                if style.strikethrough { want_flags |= 32; }
                            }
                        }

                        if want_flags != cur_flags || want_fg != cur_fg || want_bg != cur_bg {
                            if want_flags == 0 && want_fg.is_none() && want_bg.is_none() {
                                out.push_str("\x1b[0m");
                            } else {
                                out.push_str("\x1b[0");
                                if (want_flags & 1) != 0 { out.push_str(";1"); }
                                if (want_flags & 2) != 0 { out.push_str(";2"); }
                                if (want_flags & 4) != 0 { out.push_str(";3"); }
                                if (want_flags & 8) != 0 { out.push_str(";4"); }
                                if (want_flags & 16) != 0 { out.push_str(";7"); }
                                if (want_flags & 32) != 0 { out.push_str(";9"); }
                                if let Some((r, g, b)) = want_fg {
                                    let _ = write!(out, ";38;2;{};{};{}", r, g, b);
                                }
                                if let Some((r, g, b)) = want_bg {
                                    let _ = write!(out, ";48;2;{};{};{}", r, g, b);
                                }
                                out.push('m');
                            }
                            cur_flags = want_flags;
                            cur_fg = want_fg;
                            cur_bg = want_bg;
                        }

                        let mut gbuf = GhosttyBuffer {
                            ptr: utf8_buf.as_mut_ptr(),
                            cap: utf8_buf.len(),
                            len: 0,
                        };
                        let rc = (self.lib.row_cells_get)(
                            self.row_cells,
                            GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8,
                            &mut gbuf as *mut GhosttyBuffer as *mut c_void,
                        );
                        if rc == 0 && gbuf.len > 0 {
                            if let Ok(s) = std::str::from_utf8(&utf8_buf[..gbuf.len]) {
                                out.push_str(s);
                            } else {
                                out.push(' ');
                            }
                        } else {
                            out.push(' ');
                        }
                    }

                    let clean_row = false;
                    let _ = (self.lib.row_set)(
                        self.row_iter,
                        GHOSTTY_RENDER_STATE_ROW_OPTION_DIRTY,
                        &clean_row as *const bool as *const c_void,
                    );
                }
                row_idx += 1;
            }

            let clean_global: i32 = 0;
            let _ = (self.lib.render_state_set)(
                self.rstate,
                GHOSTTY_RENDER_STATE_OPTION_DIRTY,
                &clean_global as *const i32 as *const c_void,
            );

            (out, rendered_any, cur_y, cur_x, cur_vis)
        }
    }
}

impl Drop for GhosttySession {
    fn drop(&mut self) {
        unsafe {
            (self.lib.row_cells_free)(self.row_cells);
            (self.lib.row_iter_free)(self.row_iter);
            (self.lib.render_state_free)(self.rstate);
            (self.lib.terminal_free)(self.term);
        }
    }
}

enum VtBackend {
    Ghostty(GhosttySession),
    Builtin(BuiltinVt),
}

struct VtInstance {
    backend: VtBackend,
    osc: OscScanner,
    title: String,
}

static VTS: OnceLock<Mutex<HashMap<i64, VtInstance>>> = OnceLock::new();

fn vts() -> &'static Mutex<HashMap<i64, VtInstance>> {
    VTS.get_or_init(|| Mutex::new(HashMap::new()))
}

// ── Value Helpers ────────────────────────────────────────────────────────────

fn val_to_items(v: &Value) -> Vec<Value> {
    let mut out = Vec::new();
    if let Some(h) = v.as_heap() {
        match &h.payload {
            HeapPayload::Vec(items) => {
                out.extend(items.iter().cloned());
                return out;
            }
            HeapPayload::Cons(head, tail) => {
                out.push(head.clone());
                let mut cur = tail.clone();
                while let Some(ch) = cur.as_heap() {
                    if let HeapPayload::Cons(hd, tl) = &ch.payload {
                        out.push(hd.clone());
                        cur = tl.clone();
                    } else {
                        break;
                    }
                }
                return out;
            }
            _ => {}
        }
    }
    out
}

fn make_sockaddr_un(path: &str) -> Result<(SockAddrUn, u32), String> {
    let bytes = std::ffi::OsStr::new(path).as_bytes();
    #[cfg(any(target_os = "linux", target_os = "android"))]
    {
        if bytes.is_empty() || bytes.len() >= 108 || bytes.contains(&0) {
            return Err(format!("invalid unix socket path: {}", path));
        }
        let mut sa = SockAddrUn {
            sun_family: AF_UNIX as u16,
            sun_path: [0u8; 108],
        };
        sa.sun_path[..bytes.len()].copy_from_slice(bytes);
        let len = (2 + bytes.len() + 1) as u32;
        Ok((sa, len))
    }
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    {
        if bytes.is_empty() || bytes.len() >= 104 || bytes.contains(&0) {
            return Err(format!("invalid unix socket path: {}", path));
        }
        let len = (2 + bytes.len() + 1) as u8;
        let mut sa = SockAddrUn {
            sun_len: len,
            sun_family: AF_UNIX as u8,
            sun_path: [0u8; 104],
        };
        sa.sun_path[..bytes.len()].copy_from_slice(bytes);
        Ok((sa, len as u32))
    }
}


pub(crate) fn unix_listen(path: &str, mode: c_uint) -> Result<c_int, String> {
    ignore_sigpipe();
    let (sa, sa_len) = make_sockaddr_un(path)?;
    let cpath = CString::new(path).map_err(|_| "invalid path")?;
    unsafe {
        let _ = unlink(cpath.as_ptr());
        let fd = make_socket(AF_UNIX, SOCK_STREAM, true, true);
        if fd < 0 {
            return Err(format!("unix socket failed: errno={}", errno()));
        }
        if bind(fd, &sa as *const SockAddrUn as *const c_void, sa_len) != 0 {
            let e = errno();
            close(fd);
            return Err(format!("unix bind({}) failed: errno={}", path, e));
        }
        let _ = chmod(cpath.as_ptr(), mode);
        if listen(fd, 64) != 0 {
            let e = errno();
            close(fd);
            return Err(format!("unix listen({}) failed: errno={}", path, e));
        }
        Ok(fd)
    }
}

pub(crate) fn unix_connect_nonblocking(path: &str) -> Result<c_int, String> {
    ignore_sigpipe();
    connect_unix_addr(path, make_sockaddr_un(path)?, true)
}

fn connect_unix_addr(
    path: &str,
    (addr, len): (SockAddrUn, u32),
    nonblocking: bool,
) -> Result<c_int, String> {
    let fd = unsafe { make_socket(AF_UNIX, SOCK_STREAM, nonblocking, true) };
    if fd < 0 {
        return Err(format!("unix socket failed: errno={}", errno()));
    }
    if unsafe { connect(fd, &addr as *const SockAddrUn as *const c_void, len) } != 0 {
        let e = errno();
        if !(nonblocking && (e == EINPROGRESS || e == EAGAIN)) {
            unsafe { close(fd) };
            return Err(format!("unix connect({path}) failed: errno={e}"));
        }
    }
    if !nonblocking {
        set_nonblock(fd, true);
    }
    Ok(fd)
}

fn cmsg_align(len: usize) -> usize {
    #[cfg(any(target_os = "linux", target_os = "android"))]
    let align = std::mem::size_of::<usize>();
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    let align = std::mem::size_of::<u32>();
    (len + align - 1) & !(align - 1)
}

fn parse_ipv4(host: &str) -> u32 {
    if host.is_empty() || host == "0.0.0.0" {
        return 0;
    }
    if host == "localhost" {
        return u32::from_ne_bytes([127, 0, 0, 1]);
    }
    let parts: Vec<u8> = host.split('.').filter_map(|p| p.parse::<u8>().ok()).collect();
    if parts.len() == 4 {
        u32::from_ne_bytes([parts[0], parts[1], parts[2], parts[3]])
    } else {
        u32::from_ne_bytes([127, 0, 0, 1])
    }
}

// Linux limits a single SCM_RIGHTS message to 253 descriptors. Keep the
// ancillary buffer word-aligned for cmsghdr on both supported Android ABIs.
const MAX_RIGHTS: usize = 253;
const RIGHTS_WORDS: usize = (std::mem::size_of::<CMsgHdr>()
    + MAX_RIGHTS * std::mem::size_of::<c_int>())
.div_ceil(std::mem::size_of::<usize>());
#[cfg(any(target_os = "linux", target_os = "android"))]
const MSG_CMSG_CLOEXEC: c_int = 0x40000000;
#[cfg(not(any(target_os = "linux", target_os = "android")))]
const MSG_CMSG_CLOEXEC: c_int = 0;

pub(crate) fn send_rights(
    fd: c_int,
    bytes: &[u8],
    fds: &[c_int],
    flags: c_int,
) -> Result<(), c_int> {
    const EINVAL: c_int = 22;
    if fds.len() > MAX_RIGHTS {
        return Err(EINVAL);
    }
    let header = cmsg_align(std::mem::size_of::<CMsgHdr>());
    let size = header + std::mem::size_of_val(fds);
    let mut control = [0usize; RIGHTS_WORDS];
    let mut iov = IoVec {
        iov_base: bytes.as_ptr() as *mut c_void,
        iov_len: bytes.len(),
    };
    let mut msg: MsgHdr = unsafe { std::mem::zeroed() };
    msg.msg_iov = &mut iov;
    msg.msg_iovlen = 1;
    if !fds.is_empty() {
        let ptr = control.as_mut_ptr().cast::<u8>();
        unsafe {
            ptr.cast::<CMsgHdr>().write(CMsgHdr {
                cmsg_len: size as _,
                cmsg_level: SOL_SOCKET,
                cmsg_type: SCM_RIGHTS,
            });
            ptr::copy_nonoverlapping(fds.as_ptr(), ptr.add(header).cast::<c_int>(), fds.len());
        }
        msg.msg_control = ptr.cast();
        msg.msg_controllen = cmsg_align(size) as _;
    }
    let n = unsafe { sendmsg(fd, &msg as *const MsgHdr as *const c_void, flags) };
    if n < 0 {
        return Err(errno());
    }
    // Descriptors accompany the first byte. Continue a short write without
    // attaching them again.
    if n == 0 && !bytes.is_empty() {
        return Err(EIO);
    }
    write_all_fd(fd, &bytes[n as usize..]).map(|_| ())
}

pub(crate) fn recv_rights(
    fd: c_int,
    bytes: &mut [u8],
    fds: &mut Vec<c_int>,
    flags: c_int,
) -> Result<usize, c_int> {
    let mut control = [0usize; RIGHTS_WORDS];
    let mut iov = IoVec {
        iov_base: bytes.as_mut_ptr().cast(),
        iov_len: bytes.len(),
    };
    let mut msg: MsgHdr = unsafe { std::mem::zeroed() };
    msg.msg_iov = &mut iov;
    msg.msg_iovlen = 1;
    msg.msg_control = control.as_mut_ptr().cast();
    msg.msg_controllen = std::mem::size_of_val(&control) as _;
    let n = unsafe {
        recvmsg(
            fd,
            &mut msg as *mut MsgHdr as *mut c_void,
            flags | MSG_CMSG_CLOEXEC,
        )
    };
    if n < 0 {
        return Err(errno());
    }
    let header = cmsg_align(std::mem::size_of::<CMsgHdr>());
    let ctrl_len = msg.msg_controllen as usize;
    let mut offset = 0;
    while offset + header <= ctrl_len {
        let ptr = unsafe { control.as_ptr().cast::<u8>().add(offset) };
        let cmsg = unsafe { &*ptr.cast::<CMsgHdr>() };
        let cmsg_len = cmsg.cmsg_len as usize;
        if cmsg_len < header || cmsg_len > ctrl_len - offset {
            break;
        }
        if cmsg.cmsg_level == SOL_SOCKET && cmsg.cmsg_type == SCM_RIGHTS {
            let count = (cmsg_len - header) / std::mem::size_of::<c_int>();
            let recv_fds = unsafe {
                std::slice::from_raw_parts(ptr.add(header).cast::<c_int>(), count)
            };
            #[cfg(not(any(target_os = "linux", target_os = "android")))]
            for &rfd in recv_fds {
                unsafe { let _ = fcntl(rfd, F_SETFD, FD_CLOEXEC); }
            }
            fds.extend_from_slice(recv_fds);
        }
        offset += cmsg_align(cmsg_len);
    }
    Ok(n as usize)
}

fn scm_send_fds(sock_fd: c_int, fds: &[c_int], meta: &[u8]) -> Result<(), String> {
    let header = (meta.len() as u32).to_le_bytes();
    send_rights(sock_fd, &header, fds, 0)
        .map_err(|e| format!("sendmsg SCM_RIGHTS failed: errno={e}"))?;
    write_all_fd(sock_fd, meta).map_err(|e| format!("handoff meta write failed: errno={e}"))?;
    Ok(())
}

/// sd_notify(3) with optional SCM_RIGHTS fds (FDSTORE=1). Returns Ok(false)
/// when not started by a service manager.
fn sd_notify_fds(state: &[u8], fds: &[c_int]) -> Result<bool, String> {
    let path = match std::env::var("NOTIFY_SOCKET") {
        Ok(p) if !p.is_empty() => p,
        _ => return Ok(false),
    };
    #[cfg(any(target_os = "linux", target_os = "android"))]
    let (sa, len) = {
        let bytes = path.as_bytes();
        if bytes.len() >= 107 {
            return Err(format!("NOTIFY_SOCKET too long: {}", path));
        }
        let mut sa = SockAddrUn { sun_family: AF_UNIX as u16, sun_path: [0u8; 108] };
        let len = if bytes[0] == b'@' {
            // Abstract namespace: leading NUL, no trailing NUL counted.
            sa.sun_path[1..bytes.len()].copy_from_slice(&bytes[1..]);
            (2 + bytes.len()) as u32
        } else {
            sa.sun_path[..bytes.len()].copy_from_slice(bytes);
            (2 + bytes.len() + 1) as u32
        };
        (sa, len)
    };
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    let (sa, len) = make_sockaddr_un(&path)?;
    let fd = unsafe { make_socket(AF_UNIX, SOCK_DGRAM, false, true) };
    if fd < 0 {
        return Err(format!("notify socket failed: errno={}", errno()));
    }
    if unsafe { connect(fd, &sa as *const SockAddrUn as *const c_void, len) } != 0 {
        let e = errno();
        unsafe { close(fd); }
        return Err(format!("notify connect({}) failed: errno={}", path, e));
    }
    let fds_bytes = fds.len() * std::mem::size_of::<c_int>();
    let hdr_len = cmsg_align(std::mem::size_of::<CMsgHdr>());
    let total_ctrl = if fds.is_empty() { 0 } else { cmsg_align(hdr_len + fds_bytes) };
    let mut ctrl = vec![0usize; total_ctrl.div_ceil(std::mem::size_of::<usize>())];
    if !fds.is_empty() {
        unsafe {
            let cmsg = ctrl.as_mut_ptr() as *mut CMsgHdr;
            (*cmsg).cmsg_len = (hdr_len + fds_bytes) as _;
            (*cmsg).cmsg_level = SOL_SOCKET;
            (*cmsg).cmsg_type = SCM_RIGHTS;
            let data_ptr = ctrl.as_mut_ptr().cast::<u8>().add(hdr_len) as *mut c_int;
            ptr::copy_nonoverlapping(fds.as_ptr(), data_ptr, fds.len());
        }
    }
    let mut iov = IoVec { iov_base: state.as_ptr() as *mut c_void, iov_len: state.len() };
    let msg = MsgHdr {
        msg_name: ptr::null_mut(),
        msg_namelen: 0,
        msg_iov: &mut iov,
        msg_iovlen: 1,
        msg_control: if total_ctrl > 0 { ctrl.as_mut_ptr() as *mut c_void } else { ptr::null_mut() },
        msg_controllen: total_ctrl as _,
        msg_flags: 0,
    };
    let n = unsafe { sendmsg(fd, &msg as *const MsgHdr as *const c_void, 0) };
    let e = errno();
    unsafe { close(fd); }
    if n < 0 {
        return Err(format!("sd_notify sendmsg failed: errno={}", e));
    }
    Ok(true)
}

fn scm_recv_fds(sock_fd: c_int) -> Result<(Vec<c_int>, Vec<u8>), String> {
    set_nonblock(sock_fd, false);
    let mut len_hdr = [0u8; 4];
    let mut out_fds = Vec::new();
    let mut received = recv_rights(sock_fd, &mut len_hdr, &mut out_fds, 0)
        .map_err(|e| format!("recvmsg SCM_RIGHTS failed: errno={e}"))?;
    while received > 0 && received < len_hdr.len() {
        let rest = &mut len_hdr[received..];
        let n = unsafe { read(sock_fd, rest.as_mut_ptr().cast(), rest.len()) };
        if n < 0 && errno() == EINTR {
            continue;
        }
        if n <= 0 {
            break;
        }
        received += n as usize;
    }
    if received != len_hdr.len() {
        for fd in out_fds {
            unsafe {
                close(fd);
            }
        }
        return Err("incomplete descriptor handoff header".into());
    }
    for fd in &out_fds {
        set_nonblock(*fd, true);
    }
    let meta_len = u32::from_le_bytes(len_hdr) as usize;
    let mut meta = vec![0u8; meta_len.min(16 * 1024 * 1024)];
    let mut got = 0usize;
    while got < meta.len() {
        let r = unsafe {
            read(
                sock_fd,
                meta[got..].as_mut_ptr() as *mut c_void,
                meta.len() - got,
            )
        };
        if r <= 0 {
            break;
        }
        got += r as usize;
    }
    meta.truncate(got);
    Ok((out_fds, meta))
}

// ── Public Dispatch Entrypoint ───────────────────────────────────────────────

pub fn dispatch(name: &str, args: &[Value]) -> Result<Option<Value>, String> {
    let res = match name {
        // ── ec.pty/* ─────────────────────────────────────────────────────
        "ec.pty/spawn" => {
            let cmd = value_to_string_loose(args.first().ok_or("ec.pty/spawn expects cmd")?);
            let argv_vals = args.get(1).map(val_to_items).unwrap_or_default();
            let argv: Vec<String> = argv_vals.iter().map(value_to_string_loose).collect();
            let mut rows: u16 = 24;
            let mut cols: u16 = 80;
            let mut cwd: Option<String> = None;
            let mut env_overrides: Vec<(String, String)> = Vec::new();
            if let Some(opts) = args.get(2) {
                let r = opts.map_get(&Value::keyword("rows"));
                if let Some(n) = r.as_int() { rows = n.clamp(1, 500) as u16; }
                let c = opts.map_get(&Value::keyword("cols"));
                if let Some(n) = c.as_int() { cols = n.clamp(1, 500) as u16; }
                let d = opts.map_get(&Value::keyword("cwd"));
                if !d.is_nil() { cwd = Some(value_to_string_loose(&d)); }
                let e = opts.map_get(&Value::keyword("env"));
                if !e.is_nil() {
                    for (k, v) in e.map_entries() {
                        env_overrides.push((value_to_string_loose(&k), value_to_string_loose(&v)));
                    }
                }
            }
            let (id, pid, fd) = pty_spawn(&cmd, &argv, rows, cols, cwd.as_deref(), &env_overrides)?;
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("id"), Value::int(id));
            m = m.map_assoc(Value::keyword("pid"), Value::int(pid as i64));
            m = m.map_assoc(Value::keyword("fd"), Value::int(fd as i64));
            m
        }
        "ec.pty/read" => {
            let id = args.first().and_then(|v| v.as_int()).ok_or("ec.pty/read expects pty id")?;
            let max_bytes = args.get(1).and_then(|v| v.as_int()).unwrap_or(65536).clamp(1, 1024 * 1024) as usize;
            let fd = {
                let map = ptys().lock().unwrap();
                map.get(&id).map(|p| p.master_fd).unwrap_or(-1)
            };
            if fd < 0 {
                Value::keyword("eof")
            } else {
                let mut buf = vec![0u8; max_bytes];
                let n = unsafe { read(fd, buf.as_mut_ptr() as *mut c_void, buf.len()) };
                if n > 0 {
                    Value::bytes(&buf[..n as usize])
                } else if n == 0 {
                    Value::keyword("eof")
                } else {
                    let e = errno();
                    if e == EAGAIN || e == EINTR {
                        Value::nil()
                    } else {
                        Value::keyword("eof")
                    }
                }
            }
        }
        "ec.pty/write" => {
            let id = args.first().and_then(|v| v.as_int()).ok_or("ec.pty/write expects pty id")?;
            let data = value_bytes(args.get(1).ok_or("ec.pty/write expects data")?);
            let fd = {
                let map = ptys().lock().unwrap();
                map.get(&id).map(|p| p.master_fd).unwrap_or(-1)
            };
            if fd < 0 {
                Value::int(-1)
            } else {
                match write_all_fd(fd, &data) {
                    Ok(n) => Value::int(n as i64),
                    Err(_) => Value::int(-1),
                }
            }
        }
        "ec.pty/resize" => {
            let id = args.first().and_then(|v| v.as_int()).ok_or("ec.pty/resize expects pty id")?;
            let rows = args.get(1).and_then(|v| v.as_int()).unwrap_or(24).clamp(1, 500) as u16;
            let cols = args.get(2).and_then(|v| v.as_int()).unwrap_or(80).clamp(1, 500) as u16;
            let info = {
                let map = ptys().lock().unwrap();
                map.get(&id).map(|p| (p.master_fd, p.child_pid))
            };
            if let Some((fd, pid)) = info {
                let ws = Winsize { ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0 };
                unsafe {
                    let _ = ioctl(fd, TIOCSWINSZ, &ws);
                    let fg = tcgetpgrp(fd);
                    if fg > 0 {
                        let _ = kill(-fg, SIGWINCH);
                    } else if pid > 0 {
                        let _ = kill(pid, SIGWINCH);
                    }
                }
                Value::bool(true)
            } else {
                Value::bool(false)
            }
        }
        "ec.pty/alive?" => {
            let id = args.first().and_then(|v| v.as_int()).ok_or("ec.pty/alive? expects pty id")?;
            let mut map = ptys().lock().unwrap();
            let mut m = Value::empty_map();
            if let Some(p) = map.get_mut(&id) {
                if p.exited.is_none() {
                    let mut st: c_int = 0;
                    let r = unsafe { waitpid(p.child_pid, &mut st, WNOHANG) };
                    if r > 0 {
                        let code = if (st & 0x7f) == 0 { (st >> 8) & 0xff } else { 128 + (st & 0x7f) };
                        p.exited = Some(code);
                    } else if r < 0 {
                        p.exited = Some(-1);
                    }
                }
                match p.exited {
                    None => {
                        m = m.map_assoc(Value::keyword("alive"), Value::bool(true));
                        m = m.map_assoc(Value::keyword("exit-code"), Value::nil());
                    }
                    Some(code) => {
                        m = m.map_assoc(Value::keyword("alive"), Value::bool(false));
                        m = m.map_assoc(Value::keyword("exit-code"), Value::int(code as i64));
                    }
                }
            } else {
                m = m.map_assoc(Value::keyword("alive"), Value::bool(false));
                m = m.map_assoc(Value::keyword("exit-code"), Value::nil());
            }
            m
        }
        "ec.pty/kill" => {
            let id = args.first().and_then(|v| v.as_int()).ok_or("ec.pty/kill expects pty id")?;
            let sig = args.get(1).and_then(|v| v.as_int()).unwrap_or(SIGTERM as i64) as c_int;
            let pid = ptys().lock().unwrap().get(&id).map(|p| p.child_pid);
            if let Some(pid) = pid {
                if pid > 0 { unsafe {
                    let _ = kill(-pid, sig);
                    let _ = kill(pid, sig);
                } }
                Value::bool(true)
            } else {
                Value::bool(false)
            }
        }
        "ec.pty/close" => {
            let id = args.first().and_then(|v| v.as_int()).ok_or("ec.pty/close expects pty id")?;
            let removed = ptys().lock().unwrap().remove(&id);
            if let Some(p) = removed {
                if p.exited.is_none() && p.child_pid > 0 {
                    unsafe {
                        let _ = kill(p.child_pid, SIGHUP);
                        let mut st: c_int = 0;
                        let _ = waitpid(p.child_pid, &mut st, WNOHANG);
                    }
                }
                Value::bool(true)
            } else {
                Value::bool(false)
            }
        }
        "ec.pty/poll" => {
            let pty_ids = args.first().map(val_to_items).unwrap_or_default();
            let extra_fds = args.get(1).map(val_to_items).unwrap_or_default();
            let timeout_ms = args.get(2).and_then(|v| v.as_int()).unwrap_or(16).clamp(0, 60_000) as c_int;

            let mut pfds: Vec<PollFd> = Vec::with_capacity(pty_ids.len() + extra_fds.len());
            let mut pty_map: Vec<(usize, i64)> = Vec::new();
            let mut fd_map: Vec<(usize, i64)> = Vec::new();

            {
                let map = ptys().lock().unwrap();
                for v in &pty_ids {
                    if let Some(id) = v.as_int() {
                        if let Some(p) = map.get(&id) {
                            if p.master_fd >= 0 {
                                pty_map.push((pfds.len(), id));
                                pfds.push(PollFd { fd: p.master_fd, events: POLLIN, revents: 0 });
                            }
                        }
                    }
                }
            }
            for v in &extra_fds {
                if let Some(fd) = v.as_int() {
                    if fd >= 0 {
                        fd_map.push((pfds.len(), fd));
                        pfds.push(PollFd { fd: fd as c_int, events: POLLIN, revents: 0 });
                    }
                }
            }

            if !pfds.is_empty() {
                unsafe {
                    let _ = poll(pfds.as_mut_ptr(), pfds.len() as c_ulong, timeout_ms);
                }
            } else if timeout_ms > 0 {
                std::thread::sleep(std::time::Duration::from_millis(timeout_ms as u64));
            }

            let mut ready_ptys = Vec::new();
            for (idx, id) in pty_map {
                if (pfds[idx].revents & (POLLIN | POLLHUP | POLLERR)) != 0 {
                    ready_ptys.push(Value::int(id));
                }
            }
            let mut ready_fds = Vec::new();
            for (idx, fd) in fd_map {
                if (pfds[idx].revents & (POLLIN | POLLHUP | POLLERR)) != 0 {
                    ready_fds.push(Value::int(fd));
                }
            }
            let sw = SIGWINCH_FLAG.swap(false, Ordering::SeqCst);
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("ptys"), Value::vec(ready_ptys));
            m = m.map_assoc(Value::keyword("fds"), Value::vec(ready_fds));
            m = m.map_assoc(Value::keyword("sigwinch"), Value::bool(sw));
            m
        }

        // ── ec.tty/* ─────────────────────────────────────────────────────
        "ec.tty/raw-enter" => Value::bool(tty_raw_enter()?),
        "ec.tty/raw-exit" => Value::bool(tty_raw_exit()),
        "ec.tty/line-enter" => Value::bool(tty_line_enter()?),
        "ec.tty/line-exit" => Value::bool(tty_line_exit()),
        "ec.tty/isatty?" => Value::bool(unsafe { isatty(0) != 0 && isatty(1) != 0 }),
        "ec.tty/stdout-tty?" => Value::bool(unsafe { isatty(1) != 0 }),
        "ec.tty/size" => {
            let (rows, cols) = tty_size();
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("rows"), Value::int(rows as i64));
            m = m.map_assoc(Value::keyword("cols"), Value::int(cols as i64));
            m
        }
        "ec.tty/read" => {
            let max_bytes = args.first().and_then(|v| v.as_int()).unwrap_or(4096).clamp(1, 65536) as usize;
            let mut buf = vec![0u8; max_bytes];
            let n = unsafe { read(0, buf.as_mut_ptr() as *mut c_void, buf.len()) };
            if n > 0 {
                Value::bytes(&buf[..n as usize])
            } else if n == 0 {
                // On a TTY with VMIN=0, read() returns 0 when idle rather than EAGAIN.
                // Confirm genuine EOF via poll(POLLHUP) before reporting :eof.
                let mut pfd = PollFd { fd: 0, events: POLLIN, revents: 0 };
                let is_tty = unsafe { isatty(0) != 0 };
                if is_tty {
                    unsafe { let _ = poll(&mut pfd as *mut PollFd, 1, 0); }
                    if (pfd.revents & (POLLHUP | POLLERR)) != 0 {
                        Value::keyword("eof")
                    } else {
                        Value::nil()
                    }
                } else {
                    Value::keyword("eof")
                }
            } else {
                let e = errno();
                if e == EAGAIN || e == EINTR {
                    Value::nil()
                } else {
                    Value::keyword("eof")
                }
            }
        }
        "ec.tty/write" => {
            let data = value_bytes(args.first().ok_or("ec.tty/write expects data")?);
            match write_all_fd(1, &data) {
                Ok(n) => Value::int(n as i64),
                Err(_) => Value::int(-1),
            }
        }
        "ec.tty/sigwinch?" => Value::bool(SIGWINCH_FLAG.swap(false, Ordering::SeqCst)),

        // ── ec.unix/* (non-blocking, pollable AF_UNIX sockets) ───────────
        "ec.unix/listen" => {
            let path = value_to_string_loose(args.first().ok_or("ec.unix/listen expects path")?);
            Value::int(unix_listen(&path, 0o600)? as i64)
        }
        "ec.unix/accept" => {
            let lfd = args.first().and_then(|v| v.as_int()).ok_or("ec.unix/accept expects fd")? as c_int;
            let cfd = unsafe { accept_socket(lfd, true, true) };
            if cfd >= 0 {
                Value::int(cfd as i64)
            } else {
                Value::nil()
            }
        }
        "ec.unix/try-connect" | "ec.unix/connect" => {
            ignore_sigpipe();
            let path = value_to_string_loose(args.first().ok_or("ec.unix/connect expects path")?);
            let addr = make_sockaddr_un(&path)?;
            match connect_unix_addr(&path, addr, false) {
                Ok(fd) => Value::int(fd as i64),
                Err(_) if name == "ec.unix/try-connect" => Value::nil(),
                Err(err) => return Err(err),
            }
        }
        "ec.unix/read" => {
            let fd = args.first().and_then(|v| v.as_int()).ok_or("ec.unix/read expects fd")? as c_int;
            let max_bytes = args.get(1).and_then(|v| v.as_int()).unwrap_or(65536).clamp(1, 1024 * 1024) as usize;
            let mut buf = vec![0u8; max_bytes];
            let n = unsafe { read(fd, buf.as_mut_ptr() as *mut c_void, buf.len()) };
            if n > 0 {
                Value::bytes(&buf[..n as usize])
            } else if n == 0 {
                Value::keyword("eof")
            } else {
                let e = errno();
                if e == EAGAIN || e == EINTR {
                    Value::nil()
                } else {
                    Value::keyword("eof")
                }
            }
        }
        "ec.unix/write" => {
            let fd = args.first().and_then(|v| v.as_int()).ok_or("ec.unix/write expects fd")? as c_int;
            let data = value_bytes(args.get(1).ok_or("ec.unix/write expects data")?);
            match write_all_fd(fd, &data) {
                Ok(n) => Value::int(n as i64),
                Err(_) => Value::keyword("closed"),
            }
        }
        "ec.unix/close" => {
            let fd = args.first().and_then(|v| v.as_int()).ok_or("ec.unix/close expects fd")? as c_int;
            if fd >= 0 {
                unsafe { close(fd); }
            }
            Value::bool(true)
        }

        // ── ec.pty/handoff-* (Zero-drop SCM_RIGHTS live PTY fd handoff) ─
        "ec.sd/notify" => {
            // (ec.sd/notify "FDSTORE=1\nFDNAME=x" [pty-id ...]) -> true when sent
            let state = args.first().map(value_bytes).unwrap_or_default();
            let ids = args.get(1).map(val_to_items).unwrap_or_default();
            let mut fds = Vec::new();
            {
                let map = ptys().lock().unwrap();
                for v in &ids {
                    if let Some(p) = v.as_int().and_then(|id| map.get(&id)) {
                        if p.master_fd >= 0 {
                            fds.push(p.master_fd);
                        }
                    }
                }
            }
            if fds.len() != ids.len() {
                return Err("ec.sd/notify: unknown or closed pty id".into());
            }
            Value::bool(sd_notify_fds(&state, &fds)?)
        }
        "ec.sd/listen-fds" => {
            // fds handed over by the service manager (socket activation and
            // the fd store): [{:fd n :name s}]. Consumed once.
            let mine = std::env::var("LISTEN_PID").ok().and_then(|p| p.parse::<u32>().ok()) == Some(std::process::id());
            let n = if mine {
                std::env::var("LISTEN_FDS").ok().and_then(|v| v.parse::<i64>().ok()).unwrap_or(0)
            } else {
                0
            };
            if !(0..=65536).contains(&n) {
                return Err("Invalid LISTEN_FDS".into());
            }
            let names: Vec<String> = std::env::var("LISTEN_FDNAMES")
                .map(|v| v.split(':').map(|s| s.to_string()).collect())
                .unwrap_or_default();
            std::env::remove_var("LISTEN_PID");
            std::env::remove_var("LISTEN_FDS");
            std::env::remove_var("LISTEN_FDNAMES");
            let mut out = Vec::new();
            for i in 0..n {
                let fd = (3 + i) as c_int;
                if unsafe { fcntl(fd, F_SETFD, FD_CLOEXEC) } < 0 { return Err("Invalid inherited descriptor".into()); }
                let mut m = Value::empty_map();
                m = m.map_assoc(Value::keyword("fd"), Value::int(fd as i64));
                m = m.map_assoc(Value::keyword("name"), Value::string(names.get(i as usize).map(|s| s.as_str()).unwrap_or("")));
                out.push(m);
            }
            Value::vec(out)
        }
        "ec.pty/adopt" => {
            // (ec.pty/adopt fd pid) -> pty id for a PTY master fd received from elsewhere
            let fd = args.first().and_then(|v| v.as_int()).ok_or("ec.pty/adopt expects fd")? as c_int;
            let pid = args.get(1).and_then(|v| v.as_int()).unwrap_or(0) as c_int;
            if fd < 3 || unsafe { isatty(fd) } == 0 {
                return Err("ec.pty/adopt expects a terminal descriptor".into());
            }
            let mut table = ptys().lock().unwrap();
            if table.values().any(|p| p.master_fd == fd) {
                return Err("PTY already adopted".into());
            }
            let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
            table.insert(id, PtyProc { master_fd: fd, child_pid: pid, exited: None });
            Value::int(id)
        }
        "ec.pty/handoff-send" => {
            ignore_sigpipe();
            let sock_path = value_to_string_loose(args.first().ok_or("ec.pty/handoff-send expects sock-path")?);
            let pty_ids = args.get(1).map(val_to_items).unwrap_or_default();
            let meta = args.get(2).map(value_bytes).unwrap_or_default();
            let (sa, sa_len) = make_sockaddr_un(&sock_path)?;
            let fd = unsafe { make_socket(AF_UNIX, SOCK_STREAM, false, true) };
            if fd < 0 {
                return Err(format!("handoff socket failed: errno={}", errno()));
            }
            if unsafe { connect(fd, &sa as *const SockAddrUn as *const c_void, sa_len) } != 0 {
                let e = errno();
                unsafe { close(fd); }
                return Err(format!("handoff connect({}) failed: errno={}", sock_path, e));
            }
            let mut fds = Vec::new();
            {
                let map = ptys().lock().unwrap();
                for v in &pty_ids {
                    if let Some(id) = v.as_int() {
                        if let Some(p) = map.get(&id) {
                            if p.master_fd >= 0 {
                                fds.push(p.master_fd);
                            }
                        }
                    }
                }
            }
            let r = scm_send_fds(fd, &fds, &meta);
            unsafe { close(fd); }
            r?;
            // Detach master fds cleanly without sending SIGHUP to live children!
            {
                let mut map = ptys().lock().unwrap();
                for v in &pty_ids {
                    if let Some(id) = v.as_int() {
                        if let Some(mut p) = map.remove(&id) {
                            if p.master_fd >= 0 {
                                unsafe { close(p.master_fd); }
                                p.master_fd = -1;
                            }
                        }
                    }
                }
            }
            Value::int(fds.len() as i64)
        }
        "ec.pty/handoff-recv" => {
            ignore_sigpipe();
            let lfd = args.first().and_then(|v| v.as_int()).ok_or("ec.pty/handoff-recv expects listen fd")? as c_int;
            let pids_arg = args.get(1).map(val_to_items).unwrap_or_default();
            let mut cfd: c_int = -1;
            for _ in 0..200 {
                cfd = unsafe { accept_socket(lfd, false, true) };
                if cfd >= 0 { break; }
                std::thread::sleep(std::time::Duration::from_millis(10));
            }
            if cfd < 0 {
                return Err("ec.pty/handoff-recv timed out waiting for Gen-1".into());
            }
            let (fds, meta) = scm_recv_fds(cfd)?;
            unsafe { close(cfd); }
            let mut registered = Vec::with_capacity(fds.len());
            {
                let mut map = ptys().lock().unwrap();
                for (i, fd) in fds.into_iter().enumerate() {
                    let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
                    let pid = pids_arg.get(i).and_then(|v| v.as_int()).unwrap_or(0) as c_int;
                    map.insert(id, PtyProc { master_fd: fd, child_pid: pid, exited: None });
                    let mut pm = Value::empty_map();
                    pm = pm.map_assoc(Value::keyword("id"), Value::int(id));
                    pm = pm.map_assoc(Value::keyword("fd"), Value::int(fd as i64));
                    pm = pm.map_assoc(Value::keyword("pid"), Value::int(pid as i64));
                    registered.push(pm);
                }
            }
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("ptys"), Value::vec(registered));
            m = m.map_assoc(Value::keyword("meta"), Value::string(&String::from_utf8_lossy(&meta)));
            m
        }

        // ── ec.tcp/* (non-blocking, pollable AF_INET sockets for Web & Mesh) ─
        "ec.tcp/listen" => {
            ignore_sigpipe();
            let host = args.first().map(value_to_string_loose).unwrap_or_else(|| "127.0.0.1".into());
            let port = args.get(1).and_then(|v| v.as_int()).ok_or("ec.tcp/listen expects port")? as u16;
            unsafe {
                let fd = make_socket(AF_INET, SOCK_STREAM, true, true);
                if fd < 0 {
                    return Err(format!("tcp socket failed: errno={}", errno()));
                }
                let opt: c_int = 1;
                let _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &opt as *const c_int as *const c_void, 4);
                let sa = make_sockaddr_in(port, parse_ipv4(&host));
                if bind(fd, &sa as *const SockAddrIn as *const c_void, std::mem::size_of::<SockAddrIn>() as u32) != 0 {
                    let e = errno();
                    close(fd);
                    return Err(format!("tcp bind({}:{}) failed: errno={}", host, port, e));
                }
                if listen(fd, 64) != 0 {
                    let e = errno();
                    close(fd);
                    return Err(format!("tcp listen({}:{}) failed: errno={}", host, port, e));
                }
                Value::int(fd as i64)
            }
        }
        "ec.tcp/peer-uid" => {
            // The uid owning the other end of a loopback IPv4 connection, from
            // /proc/net/tcp: the row whose local = our peer and remote = us, in
            // ESTABLISHED (01). Exactly one row or nil; never a guess.
            let fd = args.first().and_then(|v| v.as_int()).ok_or("ec.tcp/peer-uid expects fd")? as c_int;
            let mut me = zero_sockaddr_in();
            let mut peer = zero_sockaddr_in();
            let mut l1 = std::mem::size_of::<SockAddrIn>() as u32;
            let mut l2 = l1;
            let ok = unsafe {
                getsockname(fd, &mut me as *mut _ as *mut c_void, &mut l1) == 0
                    && getpeername(fd, &mut peer as *mut _ as *mut c_void, &mut l2) == 0
            };
            if !ok || !sockaddr_in_is_inet(&me) || !sockaddr_in_is_inet(&peer) {
                Value::nil()
            } else {
                // /proc prints addr as the raw u32 in host order, port as host-order hex.
                let key = |a: u32, p: u16| format!("{:08X}:{:04X}", a, u16::from_be(p));
                let want_local = key(peer.sin_addr, peer.sin_port);
                let want_remote = key(me.sin_addr, me.sin_port);
                let table = std::fs::read_to_string("/proc/net/tcp").unwrap_or_default();
                let mut found: Vec<i64> = Vec::new();
                for line in table.lines().skip(1) {
                    let f: Vec<&str> = line.split_whitespace().collect();
                    if f.len() > 7 && f[1] == want_local && f[2] == want_remote && f[3] == "01" {
                        if let Ok(uid) = f[7].parse::<i64>() {
                            found.push(uid);
                        }
                    }
                }
                if found.len() == 1 { Value::int(found[0]) } else { Value::nil() }
            }
        }
        "ec.tcp/accept" => {
            let lfd = args.first().and_then(|v| v.as_int()).ok_or("ec.tcp/accept expects fd")? as c_int;
            let cfd = unsafe { accept_socket(lfd, true, true) };
            if cfd >= 0 { Value::int(cfd as i64) } else { Value::nil() }
        }
        "ec.tcp/peer" => {
            // (ec.tcp/peer fd) -> "a.b.c.d" of an accepted AF_INET connection, or nil
            let fd = args.first().and_then(|v| v.as_int()).ok_or("ec.tcp/peer expects fd")? as c_int;
            let mut sa = zero_sockaddr_in();
            let mut len = std::mem::size_of::<SockAddrIn>() as u32;
            let r = unsafe { getpeername(fd, &mut sa as *mut SockAddrIn as *mut c_void, &mut len) };
            if r != 0 || !sockaddr_in_is_inet(&sa) {
                Value::nil()
            } else {
                let b = sa.sin_addr.to_ne_bytes();
                Value::string(&format!("{}.{}.{}.{}", b[0], b[1], b[2], b[3]))
            }
        }
        "ec.tcp/connect" => {
            ignore_sigpipe();
            let host = args.first().map(value_to_string_loose).unwrap_or_else(|| "127.0.0.1".into());
            let port = args.get(1).and_then(|v| v.as_int()).ok_or("ec.tcp/connect expects port")? as u16;
            unsafe {
                let fd = make_socket(AF_INET, SOCK_STREAM, false, true);
                if fd < 0 {
                    return Err(format!("tcp socket failed: errno={}", errno()));
                }
                let sa = make_sockaddr_in(port, parse_ipv4(&host));
                if connect(fd, &sa as *const SockAddrIn as *const c_void, std::mem::size_of::<SockAddrIn>() as u32) != 0 {
                    let e = errno();
                    close(fd);
                    return Err(format!("tcp connect({}:{}) failed: errno={}", host, port, e));
                }
                set_nonblock(fd, true);
                Value::int(fd as i64)
            }
        }

        // ── ec.vt/* (libghostty-vt.so + built-in fallback) ───────────────
        "ec.vt/backend" => {
            let mut m = Value::empty_map();
            if let Some(lib) = ghostty_lib() {
                m = m.map_assoc(Value::keyword("backend"), Value::keyword("libghostty-vt"));
                m = m.map_assoc(Value::keyword("path"), Value::string(&lib.loaded_path));
            } else {
                m = m.map_assoc(Value::keyword("backend"), Value::keyword("builtin"));
                m = m.map_assoc(Value::keyword("path"), Value::nil());
            }
            m
        }
        "ec.vt/new" => {
            let rows = args.first().and_then(|v| v.as_int()).unwrap_or(24).clamp(1, 500) as u16;
            let cols = args.get(1).and_then(|v| v.as_int()).unwrap_or(80).clamp(1, 500) as u16;
            let backend = if let Some(lib) = ghostty_lib() {
                if let Some(sess) = GhosttySession::new(lib, rows, cols) {
                    VtBackend::Ghostty(sess)
                } else {
                    VtBackend::Builtin(BuiltinVt::new(rows, cols))
                }
            } else {
                VtBackend::Builtin(BuiltinVt::new(rows, cols))
            };
            let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
            vts().lock().unwrap().insert(
                id,
                VtInstance {
                    backend,
                    osc: OscScanner::default(),
                    title: String::new(),
                },
            );
            Value::int(id)
        }
        "ec.vt/feed" => {
            let id = args.first().and_then(|v| v.as_int()).ok_or("ec.vt/feed expects vt id")?;
            let data = value_bytes(args.get(1).ok_or("ec.vt/feed expects data")?);
            let mut map = vts().lock().unwrap();
            let inst = map.get_mut(&id).ok_or("unknown vt id")?;
            let osc_evs = inst.osc.feed(&data);
            for ev in &osc_evs {
                if ev.kind == "title" {
                    inst.title = ev.payload.clone();
                }
            }
            let pty_writes = match &mut inst.backend {
                VtBackend::Ghostty(g) => g.feed(&data),
                VtBackend::Builtin(b) => {
                    b.feed(&data);
                    Vec::new()
                }
            };
            let (alt_screen, title) = match &inst.backend {
                VtBackend::Ghostty(g) => {
                    let t = g.title();
                    (g.alt_screen(), if t.is_empty() { inst.title.clone() } else { t })
                }
                VtBackend::Builtin(b) => (b.alt_screen, inst.title.clone()),
            };
            let osc_vals: Vec<Value> = osc_evs
                .into_iter()
                .map(|ev| {
                    let mut em = Value::empty_map();
                    em = em.map_assoc(Value::keyword("kind"), Value::keyword(ev.kind));
                    em = em.map_assoc(Value::keyword("payload"), Value::string(&ev.payload));
                    em
                })
                .collect();
            let pw_vals: Vec<Value> = pty_writes.into_iter().map(|c| Value::bytes(&c)).collect();
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("dirty"), Value::bool(true));
            m = m.map_assoc(Value::keyword("osc"), Value::vec(osc_vals));
            m = m.map_assoc(Value::keyword("pty-writes"), Value::vec(pw_vals));
            m = m.map_assoc(Value::keyword("alt-screen"), Value::bool(alt_screen));
            m = m.map_assoc(Value::keyword("title"), Value::string(&title));
            m
        }
        "ec.vt/resize" => {
            let id = args.first().and_then(|v| v.as_int()).ok_or("ec.vt/resize expects vt id")?;
            let rows = args.get(1).and_then(|v| v.as_int()).unwrap_or(24).clamp(1, 500) as u16;
            let cols = args.get(2).and_then(|v| v.as_int()).unwrap_or(80).clamp(1, 500) as u16;
            let mut map = vts().lock().unwrap();
            let ok = if let Some(inst) = map.get_mut(&id) {
                match &mut inst.backend {
                    VtBackend::Ghostty(g) => g.resize(rows, cols),
                    VtBackend::Builtin(b) => {
                        b.resize(rows, cols);
                        true
                    }
                }
            } else {
                false
            };
            Value::bool(ok)
        }
        "ec.vt/render-viewport" => {
            let id = args.first().and_then(|v| v.as_int()).ok_or("ec.vt/render-viewport expects vt id")?;
            let top_row = args.get(1).and_then(|v| v.as_int()).unwrap_or(1).clamp(1, 500) as u16;
            let left_col = args.get(2).and_then(|v| v.as_int()).unwrap_or(1).clamp(1, 500) as u16;
            let force_full = args.get(3).and_then(|v| v.as_bool()).unwrap_or(false);
            let mut map = vts().lock().unwrap();
            let inst = map.get_mut(&id).ok_or("unknown vt id")?;
            let (ansi, dirty, cur_r, cur_c, cur_vis, mouse_track, alt_screen, title) = match &mut inst.backend {
                VtBackend::Ghostty(g) => {
                    let (a, d, r, c, v) = g.render_viewport(top_row, left_col, force_full);
                    let t = g.title();
                    (a, d, r, c, v, g.mouse_tracking(), g.alt_screen(), if t.is_empty() { inst.title.clone() } else { t })
                }
                VtBackend::Builtin(b) => {
                    let (a, d) = b.render_viewport(top_row, left_col, force_full);
                    (a, d, b.cur_r as u16, b.cur_c as u16, true, false, b.alt_screen, inst.title.clone())
                }
            };
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("ansi"), Value::string(&ansi));
            m = m.map_assoc(Value::keyword("dirty"), Value::bool(dirty));
            m = m.map_assoc(Value::keyword("cursor-row"), Value::int(cur_r as i64));
            m = m.map_assoc(Value::keyword("cursor-col"), Value::int(cur_c as i64));
            m = m.map_assoc(Value::keyword("cursor-visible"), Value::bool(cur_vis));
            m = m.map_assoc(Value::keyword("mouse-tracking"), Value::bool(mouse_track));
            m = m.map_assoc(Value::keyword("alt-screen"), Value::bool(alt_screen));
            m = m.map_assoc(Value::keyword("title"), Value::string(&title));
            m
        }
        "ec.vt/format" => {
            let id = args.first().and_then(|v| v.as_int()).ok_or("ec.vt/format expects vt id")?;
            let mode = args.get(1).map(value_to_string_loose).unwrap_or_else(|| "plain".into());
            let unwrap = args.get(2).and_then(|v| v.as_bool()).unwrap_or(false);
            let emit = match mode.trim_start_matches(':') {
                "vt" | "ansi" => 1,
                "html" => 2,
                _ => 0,
            };
            let map = vts().lock().unwrap();
            let inst = map.get(&id).ok_or("unknown vt id")?;
            let s = match &inst.backend {
                VtBackend::Ghostty(g) => g.format(emit, unwrap).unwrap_or_default(),
                VtBackend::Builtin(b) => b.plain(),
            };
            Value::string(&s)
        }
        "ec.vt/scroll" => {
            let id = args.first().and_then(|v| v.as_int()).ok_or("ec.vt/scroll expects vt id")?;
            let arg = args.get(1).ok_or("ec.vt/scroll expects delta or :top/:bottom")?;
            let (tag, delta) = if let Some(n) = arg.as_int() {
                (2, n)
            } else {
                match value_to_string_loose(arg).trim_start_matches(':') {
                    "top" => (0, 0),
                    _ => (1, 0),
                }
            };
            let mut map = vts().lock().unwrap();
            if let Some(inst) = map.get_mut(&id) {
                if let VtBackend::Ghostty(g) = &mut inst.backend {
                    g.scroll(tag, delta);
                }
                Value::bool(true)
            } else {
                Value::bool(false)
            }
        }
        "ec.vt/free" => {
            let id = args.first().and_then(|v| v.as_int()).ok_or("ec.vt/free expects vt id")?;
            Value::bool(vts().lock().unwrap().remove(&id).is_some())
        }
        _ => return Ok(None),
    };
    Ok(Some(res))
}

#[cfg(test)]
mod unix_transport_tests {
    use super::{recv_rights, scm_recv_fds, scm_send_fds, send_rights};
    use std::io::Read;
    use std::os::fd::{AsRawFd, FromRawFd};
    use std::os::unix::net::UnixStream;

    #[test]
    fn wayland_bytes_and_framed_handoffs_use_the_same_descriptor_transport() {
        let (tx, rx) = UnixStream::pair().unwrap();
        let file = std::fs::File::open("/dev/zero").unwrap();
        let mut data = [0; 16];
        let mut fds = Vec::new();
        send_rights(tx.as_raw_fd(), b"wire", &[file.as_raw_fd()], 0).unwrap();
        let n = recv_rights(rx.as_raw_fd(), &mut data, &mut fds, 0).unwrap();
        assert_eq!(&data[..n], b"wire");
        assert_eq!(fds.len(), 1);
        let passed = unsafe { std::fs::File::from_raw_fd(fds[0]) };
        scm_send_fds(tx.as_raw_fd(), &[passed.as_raw_fd()], b"meta").unwrap();
        let (fds, meta) = scm_recv_fds(rx.as_raw_fd()).unwrap();
        assert_eq!(meta, b"meta");
        assert_eq!(fds.len(), 1);
        let mut again = unsafe { std::fs::File::from_raw_fd(fds[0]) };
        let mut byte = [1];
        again.read_exact(&mut byte).unwrap();
        assert_eq!(byte, [0]);
    }
}
