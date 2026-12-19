//! Stateless Wayland wire transport (`ec.wl/*`), first-party shader/framebuffer
//! compositor (`ec.gfx/*`), and built-in RFB 3.8 VNC server (`ec.rfb/*`).
//!
//! Zero external crates. All compositor policy, Wayland protocol state machines,
//! scrolling WM physics, Noctalia shell UI, and Datalog workspace rules live in
//! pure Enchant (`apps/enchantos/ecwm/src/ecwm.ec`).

use crate::host_ec::value_to_string_loose;
use crate::value::{HeapPayload, Value};
use std::collections::{HashMap, VecDeque};
use crate::pty_vt::{recv_rights, send_rights, unix_connect_nonblocking, unix_listen};
use std::os::unix::io::RawFd;
use std::sync::{Mutex, OnceLock};
use std::time::Instant;

// ── Minimal libc FFI (Linux/Android & macOS/BSD) ─────────────────────────────

#[cfg(any(target_os = "linux", target_os = "android"))]
#[repr(C)]
#[derive(Clone, Copy)]
struct SockAddrIn {
    sin_family: u16,
    sin_port: u16,
    sin_addr: u32,
    sin_zero: [u8; 8],
}

#[cfg(not(any(target_os = "linux", target_os = "android")))]
#[repr(C)]
#[derive(Clone, Copy)]
struct SockAddrIn {
    sin_len: u8,
    sin_family: u8,
    sin_port: u16,
    sin_addr: u32,
    sin_zero: [u8; 8],
}

fn ipv4_addr(host: &str) -> Option<u32> {
    let mut parts = host.split('.');
    let a: u8 = parts.next()?.parse().ok()?;
    let b: u8 = parts.next()?.parse().ok()?;
    let c: u8 = parts.next()?.parse().ok()?;
    let d: u8 = parts.next()?.parse().ok()?;
    if parts.next().is_some() {
        return None;
    }
    Some(u32::from_ne_bytes([a, b, c, d]))
}

fn make_sockaddr_in_addr(port: u16, sin_addr: u32) -> SockAddrIn {
    #[cfg(any(target_os = "linux", target_os = "android"))]
    { SockAddrIn { sin_family: AF_INET as u16, sin_port: port.to_be(), sin_addr, sin_zero: [0; 8] } }
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    { SockAddrIn { sin_len: std::mem::size_of::<SockAddrIn>() as u8, sin_family: AF_INET as u8, sin_port: port.to_be(), sin_addr, sin_zero: [0; 8] } }
}

fn make_sockaddr_in(port: u16) -> SockAddrIn {
    make_sockaddr_in_addr(port, 0)
}

const AF_INET: i32 = 2;
const SOCK_STREAM: i32 = 1;
const SOCK_NONBLOCK: i32 = 0o4000;
const SOCK_CLOEXEC: i32 = 0o2000000;
const F_SETFD: i32 = 2;
const FD_CLOEXEC: i32 = 1;
const F_GETFL: i32 = 3;
const F_SETFL: i32 = 4;
#[cfg(any(target_os = "linux", target_os = "android"))]
const O_NONBLOCK: i32 = 0o4000;
#[cfg(not(any(target_os = "linux", target_os = "android")))]
const O_NONBLOCK: i32 = 0x0004;
#[cfg(any(target_os = "linux", target_os = "android"))]
const SOL_SOCKET: i32 = 1;
#[cfg(not(any(target_os = "linux", target_os = "android")))]
const SOL_SOCKET: i32 = 0xffff;
#[cfg(any(target_os = "linux", target_os = "android"))]
const SO_REUSEADDR: i32 = 2;
#[cfg(not(any(target_os = "linux", target_os = "android")))]
const SO_REUSEADDR: i32 = 0x0004;
const IPPROTO_TCP: i32 = 6;
const TCP_NODELAY: i32 = 1;
#[cfg(any(target_os = "linux", target_os = "android"))]
const MSG_DONTWAIT: i32 = 0x40;
#[cfg(not(any(target_os = "linux", target_os = "android")))]
const MSG_DONTWAIT: i32 = 0x80;
#[cfg(any(target_os = "linux", target_os = "android"))]
const MSG_NOSIGNAL: i32 = 0x4000;
#[cfg(not(any(target_os = "linux", target_os = "android")))]
const MSG_NOSIGNAL: i32 = 0;
const PROT_READ: i32 = 1;
const PROT_WRITE: i32 = 2;
const MAP_SHARED: i32 = 1;
const MFD_CLOEXEC: u32 = 1;
#[cfg(any(target_os = "linux", target_os = "android"))]
const EAGAIN: i32 = 11;
#[cfg(not(any(target_os = "linux", target_os = "android")))]
const EAGAIN: i32 = 35;

extern "C" {
    fn socket(domain: i32, ty: i32, proto: i32) -> i32;
    fn bind(fd: i32, addr: *const core::ffi::c_void, len: u32) -> i32;
    fn listen(fd: i32, backlog: i32) -> i32;
    #[cfg(any(target_os = "linux", target_os = "android"))]
    fn accept4(fd: i32, addr: *mut core::ffi::c_void, len: *mut u32, flags: i32) -> i32;
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    fn accept(fd: i32, addr: *mut core::ffi::c_void, len: *mut u32) -> i32;
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    fn fcntl(fd: i32, cmd: i32, ...) -> i32;
    fn setsockopt(fd: i32, level: i32, opt: i32, val: *const core::ffi::c_void, len: u32) -> i32;
    fn recv(fd: i32, buf: *mut u8, len: usize, flags: i32) -> isize;
    fn send(fd: i32, buf: *const u8, len: usize, flags: i32) -> isize;
    fn close(fd: i32) -> i32;
    fn ftruncate(fd: i32, length: i64) -> i32;
    fn mmap(addr: *mut core::ffi::c_void, len: usize, prot: i32, flags: i32, fd: i32, off: i64) -> *mut core::ffi::c_void;
    fn munmap(addr: *mut core::ffi::c_void, len: usize) -> i32;
    #[cfg(target_os = "linux")]
    fn memfd_create(name: *const core::ffi::c_char, flags: u32) -> i32;
    #[cfg(target_os = "linux")]
    fn __errno_location() -> *mut i32;
    #[cfg(target_os = "android")]
    fn __errno() -> *mut i32;
    #[cfg(any(target_os = "macos", target_os = "ios", target_os = "freebsd"))]
    fn __error() -> *mut i32;
}

fn errno() -> i32 {
    #[cfg(target_os = "linux")]
    { unsafe { *__errno_location() } }
    #[cfg(target_os = "android")]
    { unsafe { *__errno() } }
    #[cfg(any(target_os = "macos", target_os = "ios", target_os = "freebsd"))]
    { unsafe { *__error() } }
    #[cfg(not(any(target_os = "linux", target_os = "android", target_os = "macos", target_os = "ios", target_os = "freebsd")))]
    { 0 }
}

unsafe fn make_tcp_nb_cloexec() -> i32 {
    #[cfg(any(target_os = "linux", target_os = "android"))]
    { socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0) }
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    {
        let fd = socket(AF_INET, SOCK_STREAM, 0);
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

unsafe fn accept_nb_cloexec(lfd: i32) -> i32 {
    #[cfg(any(target_os = "linux", target_os = "android"))]
    { accept4(lfd, std::ptr::null_mut(), std::ptr::null_mut(), SOCK_NONBLOCK | SOCK_CLOEXEC) }
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    {
        let cfd = accept(lfd, std::ptr::null_mut(), std::ptr::null_mut());
        if cfd >= 0 {
            let _ = fcntl(cfd, F_SETFD, FD_CLOEXEC);
            let fl = fcntl(cfd, F_GETFL);
            if fl >= 0 {
                let _ = fcntl(cfd, F_SETFL, fl | O_NONBLOCK);
            }
        }
        cfd
    }
}

#[cfg(target_os = "android")]
#[link(name = "android")]
extern "C" {
    fn ASharedMemory_create(name: *const core::ffi::c_char, size: usize) -> i32;
}

fn shared_fd(name: &std::ffi::CStr, size: usize) -> Result<i32, String> {
    #[cfg(target_os = "android")]
    let fd = unsafe { ASharedMemory_create(name.as_ptr(), size) };
    #[cfg(target_os = "linux")]
    let fd = unsafe { memfd_create(name.as_ptr(), MFD_CLOEXEC) };
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    let fd = {
        use std::os::unix::io::IntoRawFd;
        use std::sync::atomic::{AtomicU64, Ordering};
        static NEXT_SHM: AtomicU64 = AtomicU64::new(1);
        let id = NEXT_SHM.fetch_add(1, Ordering::Relaxed);
        let _ = name;
        let path = std::env::temp_dir().join(format!("enchant-shm-{}-{}", std::process::id(), id));
        let file = std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .create_new(true)
            .open(&path)
            .map_err(|e| format!("Wayland shared memory allocation failed: {e}"))?;
        let _ = std::fs::remove_file(&path);
        file.into_raw_fd()
    };
    if fd < 0 {
        return Err(format!("Wayland shared memory allocation failed: errno={}", errno()));
    }
    #[cfg(not(target_os = "android"))]
    if unsafe { ftruncate(fd, size as i64) } != 0 {
        let e = errno();
        unsafe { close(fd) };
        return Err(format!("Wayland shared memory resize failed: errno={e}"));
    }
    Ok(fd)
}



// ── Value helpers ────────────────────────────────────────────────────────────

fn as_i64(v: &Value, ctx: &str) -> Result<i64, String> {
    if let Some(n) = v.as_int() {
        return Ok(n);
    }
    if let Some(f) = v.as_float() {
        return Ok(f as i64);
    }
    Err(format!("{ctx}: expected int"))
}

fn as_f32(v: &Value, ctx: &str) -> Result<f32, String> {
    if let Some(f) = v.as_float() {
        return Ok(f as f32);
    }
    if let Some(n) = v.as_int() {
        return Ok(n as f32);
    }
    Err(format!("{ctx}: expected number"))
}

fn as_str(v: &Value, _ctx: &str) -> Result<String, String> {
    Ok(value_to_string_loose(v))
}

fn as_u32_vec(v: &Value, ctx: &str) -> Result<Vec<u32>, String> {
    if v.is_nil() {
        return Ok(Vec::new());
    }
    let mut out = Vec::new();
    if let Some(h) = v.as_heap() {
        match &h.payload {
            HeapPayload::Vec(items) => {
                for it in items.iter() {
                    out.push(as_i64(it, ctx)? as u32);
                }
                return Ok(out);
            }
            HeapPayload::Cons(_, _) => {
                let mut cur = v.clone();
                while let Some(ch) = cur.as_heap() {
                    if let HeapPayload::Cons(hd, tl) = &ch.payload {
                        out.push(as_i64(hd, ctx)? as u32);
                        cur = tl.clone();
                    } else {
                        break;
                    }
                }
                return Ok(out);
            }
            _ => {}
        }
    }
    Err(format!("{ctx}: expected vector/list of ints"))
}

fn map_f64(m: &Value, key: &str, default: f64) -> f64 {
    let v = m.map_get(&Value::keyword(key));
    if !v.is_nil() {
        if let Some(f) = v.as_float() {
            return f;
        }
        if let Some(n) = v.as_int() {
            return n as f64;
        }
    }
    default
}

fn map_u32(m: &Value, key: &str, default: u32) -> u32 {
    let v = m.map_get(&Value::keyword(key));
    if !v.is_nil() {
        if let Some(n) = v.as_int() {
            return n as u32;
        }
        if let Some(f) = v.as_float() {
            return f as u32;
        }
    }
    default
}

fn mk_map(pairs: Vec<(&str, Value)>) -> Value {
    let mut m = Value::empty_map();
    for (k, v) in pairs {
        m = m.map_assoc(Value::keyword(k), v);
    }
    m
}

// ── Global State Tables ──────────────────────────────────────────────────────

struct WlClientBuf {
    bytes: Vec<u8>,
    fds: VecDeque<RawFd>,
}

struct ShmPool {
    ptr: *mut u8,
    size: usize,
    fd: RawFd,
}
unsafe impl Send for ShmPool {}

struct Framebuffer {
    w: usize,
    h: usize,
    pixels: Vec<u32>,
    backdrop: Vec<u32>,
    scratch: Vec<u32>,
    shader_us: u64,
    blit_us: u64,
    frames: u64,
}

#[derive(PartialEq, Eq)]
enum RfbStage {
    WaitVersion,
    WaitSecType,
    WaitClientInit,
    Ready,
}

struct RfbClient {
    fd: RawFd,
    stage: RfbStage,
    in_buf: Vec<u8>,
    out_buf: VecDeque<u8>,
    prev_pixels: Vec<u32>,
    fb_w: usize,
    fb_h: usize,
    update_requested: bool,
    supports_rre: bool,
    supports_zlib: bool,
    zlib_started: bool,
    swap_rb: bool,
    closed: bool,
}

struct WsClient {
    fd: RawFd,
    upgraded: bool,
    in_buf: Vec<u8>,
    out_buf: VecDeque<u8>,
    closed: bool,
}

struct WlState {
    clients: HashMap<RawFd, WlClientBuf>,
    pools: HashMap<i64, ShmPool>,
    next_pool_id: i64,
    fbs: HashMap<i64, Framebuffer>,
    next_fb_id: i64,
    rfb_clients: HashMap<i64, RfbClient>,
    next_rfb_id: i64,
    ws_clients: HashMap<i64, WsClient>,
    next_ws_id: i64,
}

/// Lend a framebuffer's ARGB pixels to another display transport (e.g. `rm_ec`).
pub(crate) fn with_fb<R>(id: i64, f: impl FnOnce(usize, usize, &[u32]) -> R) -> Option<R> {
    let st = state().lock().unwrap();
    st.fbs.get(&id).map(|fb| f(fb.w, fb.h, &fb.pixels))
}

fn state() -> &'static Mutex<WlState> {
    static S: OnceLock<Mutex<WlState>> = OnceLock::new();
    S.get_or_init(|| {
        Mutex::new(WlState {
            clients: HashMap::new(),
            pools: HashMap::new(),
            next_pool_id: 1,
            fbs: HashMap::new(),
            next_fb_id: 1,
            rfb_clients: HashMap::new(),
            next_rfb_id: 1,
            ws_clients: HashMap::new(),
            next_ws_id: 1,
        })
    })
}

// ── Built-in 8x8 ASCII Bitmap Font (32..126) ─────────────────────────────────
// Crisp 8x8 glyphs (row-major, bit 7 = leftmost pixel).
include!("wl_font8x8.rs");

// ── Minimal Valid XKB US Evdev Keymap for Wayland Clients (foot & firefox) ───
const XKB_KEYMAP_US: &str = r#"xkb_keymap {
xkb_keycodes "evdev" {
    minimum = 8;
    maximum = 255;
    <ESC>  = 9;
    <AE01> = 10; <AE02> = 11; <AE03> = 12; <AE04> = 13; <AE05> = 14;
    <AE06> = 15; <AE07> = 16; <AE08> = 17; <AE09> = 18; <AE10> = 19;
    <AE11> = 20; <AE12> = 21; <BKSP> = 22; <TAB>  = 23;
    <AD01> = 24; <AD02> = 25; <AD03> = 26; <AD04> = 27; <AD05> = 28;
    <AD06> = 29; <AD07> = 30; <AD08> = 31; <AD09> = 32; <AD10> = 33;
    <AD11> = 34; <AD12> = 35; <RTRN> = 36; <LCTL> = 37;
    <AC01> = 38; <AC02> = 39; <AC03> = 40; <AC04> = 41; <AC05> = 42;
    <AC06> = 43; <AC07> = 44; <AC08> = 45; <AC09> = 46; <AC10> = 47;
    <AC11> = 48; <TLDE> = 49; <LFSH> = 50; <BKSL> = 51;
    <AB01> = 52; <AB02> = 53; <AB03> = 54; <AB04> = 55; <AB05> = 56;
    <AB06> = 57; <AB07> = 58; <AB08> = 59; <AB09> = 60; <AB10> = 61;
    <RTSH> = 62; <LALT> = 64; <SPCE> = 65; <CAPS> = 66;
    <UP>   = 111; <LEFT> = 113; <RGHT> = 114; <DOWN> = 116;
    <DELE> = 119; <HOME> = 110; <END>  = 115; <PGUP> = 112; <PGDN> = 117;
    <LWIN> = 133;
};
xkb_types "complete" {
    virtual_modifiers Alt,Super;
    type "ONE_LEVEL" { modifiers= none; level_name[Level1]= "Any"; };
    type "TWO_LEVEL" { modifiers= Shift; map[Shift]= Level2; level_name[Level1]= "Base"; level_name[Level2]= "Shift"; };
    type "ALPHABETIC" { modifiers= Shift+Lock; map[Shift]= Level2; map[Lock]= Level2; level_name[Level1]= "Base"; level_name[Level2]= "Caps"; };
};
xkb_compatibility "complete" {
    interpret Any+AnyOf(all) { action= SetMods(modifiers=modMapMods,clearLocks); };
};
xkb_symbols "pc+us" {
    key <ESC>  { [ Escape ] };
    key <AE01> { [ 1, exclam ] };
    key <AE02> { [ 2, at ] };
    key <AE03> { [ 3, numbersign ] };
    key <AE04> { [ 4, dollar ] };
    key <AE05> { [ 5, percent ] };
    key <AE06> { [ 6, asciicircum ] };
    key <AE07> { [ 7, ampersand ] };
    key <AE08> { [ 8, asterisk ] };
    key <AE09> { [ 9, parenleft ] };
    key <AE10> { [ 0, parenright ] };
    key <AE11> { [ minus, underscore ] };
    key <AE12> { [ equal, plus ] };
    key <BKSP> { [ BackSpace ] };
    key <TAB>  { [ Tab, ISO_Left_Tab ] };
    key <AD01> { [ q, Q ] }; key <AD02> { [ w, W ] }; key <AD03> { [ e, E ] };
    key <AD04> { [ r, R ] }; key <AD05> { [ t, T ] }; key <AD06> { [ y, Y ] };
    key <AD07> { [ u, U ] }; key <AD08> { [ i, I ] }; key <AD09> { [ o, O ] };
    key <AD10> { [ p, P ] }; key <AD11> { [ bracketleft, braceleft ] };
    key <AD12> { [ bracketright, braceright ] };
    key <RTRN> { [ Return ] };
    key <LCTL> { [ Control_L ] };
    key <AC01> { [ a, A ] }; key <AC02> { [ s, S ] }; key <AC03> { [ d, D ] };
    key <AC04> { [ f, F ] }; key <AC05> { [ g, G ] }; key <AC06> { [ h, H ] };
    key <AC07> { [ j, J ] }; key <AC08> { [ k, K ] }; key <AC09> { [ l, L ] };
    key <AC10> { [ semicolon, colon ] }; key <AC11> { [ apostrophe, quotedbl ] };
    key <TLDE> { [ grave, asciitilde ] };
    key <LFSH> { [ Shift_L ] };
    key <BKSL> { [ backslash, bar ] };
    key <AB01> { [ z, Z ] }; key <AB02> { [ x, X ] }; key <AB03> { [ c, C ] };
    key <AB04> { [ v, V ] }; key <AB05> { [ b, B ] }; key <AB06> { [ n, N ] };
    key <AB07> { [ m, M ] }; key <AB08> { [ comma, less ] };
    key <AB09> { [ period, greater ] }; key <AB10> { [ slash, question ] };
    key <RTSH> { [ Shift_R ] };
    key <LALT> { [ Alt_L ] };
    key <SPCE> { [ space ] };
    key <CAPS> { [ Caps_Lock ] };
    key <UP>   { [ Up ] }; key <LEFT> { [ Left ] };
    key <RGHT> { [ Right ] }; key <DOWN> { [ Down ] };
    key <DELE> { [ Delete ] }; key <HOME> { [ Home ] };
    key <END>  { [ End ] }; key <PGUP> { [ Prior ] }; key <PGDN> { [ Next ] };
    key <LWIN> { [ Super_L ] };
    modifier_map Shift   { <LFSH>, <RTSH> };
    modifier_map Lock    { <CAPS> };
    modifier_map Control { <LCTL> };
    modifier_map Mod1    { <LALT> };
    modifier_map Mod4    { <LWIN> };
};
};
"#;

// ── Color & Pixel Math Helpers ───────────────────────────────────────────────

#[inline(always)]
fn blend_over(dst: u32, src: u32) -> u32 {
    let sa = (src >> 24) & 0xff;
    if sa == 0 {
        return dst;
    }
    if sa == 255 {
        return src | 0xff000000;
    }
    let inv = 255 - sa;
    let sr = (src >> 16) & 0xff;
    let sg = (src >> 8) & 0xff;
    let sb = src & 0xff;
    let dr = (dst >> 16) & 0xff;
    let dg = (dst >> 8) & 0xff;
    let db = dst & 0xff;
    let r = (sr * sa + dr * inv + 127) / 255;
    let g = (sg * sa + dg * inv + 127) / 255;
    let b = (sb * sa + db * inv + 127) / 255;
    0xff000000 | (r << 16) | (g << 8) | b
}

#[inline(always)]
fn scale_alpha(argb: u32, factor: f32) -> u32 {
    let a = (((argb >> 24) & 0xff) as f32 * factor.clamp(0.0, 1.0)) as u32;
    (a << 24) | (argb & 0x00ff_ffff)
}

#[inline(always)]
fn fast_sin(x: f32) -> f32 {
    // Bhaskara / parabolic fast sine (~0.001 accuracy, zero libm call)
    const INV_TAU: f32 = 1.0 / std::f32::consts::TAU;
    let mut t = x * INV_TAU;
    t -= t.floor();
    let u = t * 2.0 - 1.0; // [-1, 1]
    let y = 4.0 * u * (1.0 - u.abs());
    y * (0.775 + 0.225 * y.abs())
}

#[inline(always)]
fn fast_cos(x: f32) -> f32 {
    fast_sin(x + std::f32::consts::FRAC_PI_2)
}

#[inline(always)]
fn sdf_rounded_rect(px: f32, py: f32, hw: f32, hh: f32, r: f32) -> f32 {
    let qx = px.abs() - hw + r;
    let qy = py.abs() - hh + r;
    if qx <= 0.0 {
        return qy - r;
    }
    if qy <= 0.0 {
        return qx - r;
    }
    (qx * qx + qy * qy).sqrt() - r
}

// ── First-Party Shader Passes ────────────────────────────────────────────────

fn shader_aurora_mesh(fb: &mut Framebuffer, rx: usize, ry: usize, rw: usize, rh: usize, u: &Value) {
    let t = map_f64(u, "time", 0.0) as f32;
    let c0 = map_u32(u, "c0", 0xff080d18);
    let c1 = map_u32(u, "c1", 0xff162747);
    let c2 = map_u32(u, "c2", 0xff2b1c48);
    let grid = map_f64(u, "grid", 0.06) as f32;

    let r0 = ((c0 >> 16) & 0xff) as f32;
    let g0 = ((c0 >> 8) & 0xff) as f32;
    let b0 = (c0 & 0xff) as f32;
    let r1 = ((c1 >> 16) & 0xff) as f32;
    let g1 = ((c1 >> 8) & 0xff) as f32;
    let b1 = (c1 & 0xff) as f32;
    let r2 = ((c2 >> 16) & 0xff) as f32;
    let g2 = ((c2 >> 8) & 0xff) as f32;
    let b2 = (c2 & 0xff) as f32;

    let x1 = (rx + rw).min(fb.w);
    let y1 = (ry + rh).min(fb.h);
    let inv_w = 1.0 / (fb.w.max(1) as f32);
    let inv_h = 1.0 / (fb.h.max(1) as f32);

    // Ultra-fast 8x8 coarse aurora mesh with parabolic trig & slice fill (~0.35ms @ 1440x900)
    let grid_col = (((grid * 255.0) as u32) << 24) | 0x0088aaff;
    let mut y = ry;
    while y < y1 {
        let ny = (y as f32) * inv_h;
        let wy = fast_sin(ny * 4.2 + t * 0.35);
        let wy2 = fast_cos(ny * 2.6 - t * 0.22);
        let ny_fade = 0.45 * (1.0 - ny * 0.4);
        let by1 = (y + 8).min(y1);
        let mut x = rx;
        while x < x1 {
            let nx = (x as f32) * inv_w;
            let w1 = 0.5 + 0.5 * fast_sin(nx * 3.1 + wy * 0.8 + t * 0.28);
            let w2 = 0.5 + 0.5 * fast_cos(nx * 2.2 - ny * 1.9 + wy2 * 0.7 - t * 0.19);
            let a = (w1 * 0.65).clamp(0.0, 1.0);
            let b = (w2 * ny_fade).clamp(0.0, 1.0);
            let ia = 1.0 - a;
            let ib = 1.0 - b;
            let rr = (r0 * ia + r1 * a) * ib + r2 * b;
            let gg = (g0 * ia + g1 * a) * ib + g2 * b;
            let bb = (b0 * ia + b1 * a) * ib + b2 * b;
            let col = 0xff000000 | ((rr as u32) << 16) | ((gg as u32) << 8) | (bb as u32);
            let bx1 = (x + 8).min(x1);
            for yy in y..by1 {
                let row = yy * fb.w;
                fb.pixels[row + x..row + bx1].fill(col);
            }
            if grid > 0.0 && (x & 31) == 0 && (y & 31) == 0 {
                fb.pixels[y * fb.w + x] = blend_over(col, grid_col);
            }
            x += 8;
        }
        y += 8;
    }
}

fn shader_frosted_glass(fb: &mut Framebuffer, rx: usize, ry: usize, rw: usize, rh: usize, u: &Value) {
    let x0 = rx.min(fb.w);
    let y0 = ry.min(fb.h);
    let x1 = (rx + rw).min(fb.w);
    let y1 = (ry + rh).min(fb.h);
    if x1 <= x0 || y1 <= y0 {
        return;
    }
    let bw = x1 - x0;
    let bh = y1 - y0;
    let blur = (map_f64(u, "blur", 8.0) as usize).clamp(0, 24);
    let radius = map_f64(u, "radius", 12.0) as f32;
    let bg = map_u32(u, "bg", 0xcc101828);
    let border = map_u32(u, "border", 0x557aa2f7);
    let highlight = map_u32(u, "highlight", 0x26ffffff);

    // Separable O(N) sliding-window box blur into fb.scratch
    if blur > 0 {
        if fb.scratch.len() < bw * bh {
            fb.scratch.resize(bw * bh, 0);
        }
        // Horizontal pass -> scratch
        let diam = (2 * blur + 1) as u32;
        let inv_diam = (65536u32 + diam / 2) / diam;
        for ly in 0..bh {
            let row = (y0 + ly) * fb.w;
            let srow = ly * bw;
            let mut sr: u32 = 0;
            let mut sg: u32 = 0;
            let mut sb: u32 = 0;
            for k in 0..=(2 * blur) {
                let sx = (x0 + k).saturating_sub(blur).clamp(x0, x1 - 1);
                let p = fb.pixels[row + sx];
                sr += (p >> 16) & 0xff;
                sg += (p >> 8) & 0xff;
                sb += p & 0xff;
            }
            for lx in 0..bw {
                fb.scratch[srow + lx] =
                    0xff000000 | (((sr * inv_diam) >> 16) << 16) | (((sg * inv_diam) >> 16) << 8) | ((sb * inv_diam) >> 16);
                let sub_x = (x0 + lx).saturating_sub(blur).clamp(x0, x1 - 1);
                let add_x = (x0 + lx + blur + 1).clamp(x0, x1 - 1);
                let ps = fb.pixels[row + sub_x];
                let pa = fb.pixels[row + add_x];
                sr = sr + ((pa >> 16) & 0xff) - ((ps >> 16) & 0xff);
                sg = sg + ((pa >> 8) & 0xff) - ((ps >> 8) & 0xff);
                sb = sb + (pa & 0xff) - (ps & 0xff);
            }
        }
        // Vertical pass + SDF mask + glass tint + specular rim -> pixels
        let hw = (bw as f32) * 0.5;
        let hh = (bh as f32) * 0.5;
        for lx in 0..bw {
            let mut sr: u32 = 0;
            let mut sg: u32 = 0;
            let mut sb: u32 = 0;
            for k in 0..=(2 * blur) {
                let sy = k.saturating_sub(blur).min(bh - 1);
                let p = fb.scratch[sy * bw + lx];
                sr += (p >> 16) & 0xff;
                sg += (p >> 8) & 0xff;
                sb += p & 0xff;
            }
            for ly in 0..bh {
                let blurred =
                    0xff000000 | (((sr * inv_diam) >> 16) << 16) | (((sg * inv_diam) >> 16) << 8) | ((sb * inv_diam) >> 16);
                let px = (lx as f32) + 0.5 - hw;
                let py = (ly as f32) + 0.5 - hh;
                let d = sdf_rounded_rect(px, py, hw, hh, radius);
                if d <= 0.8 {
                    let dst_idx = (y0 + ly) * fb.w + (x0 + lx);
                    let cov = (0.5 - d).clamp(0.0, 1.0);
                    let mut col = blend_over(blurred, bg);
                    if ly <= 2 && d < -0.5 {
                        col = blend_over(col, highlight);
                    }
                    if d > -1.4 {
                        col = blend_over(col, border);
                    }
                    fb.pixels[dst_idx] = if cov < 0.99 {
                        blend_over(fb.pixels[dst_idx], scale_alpha(col, cov))
                    } else {
                        col
                    };
                }
                let sub_y = ly.saturating_sub(blur).min(bh - 1);
                let add_y = (ly + blur + 1).min(bh - 1);
                let ps = fb.scratch[sub_y * bw + lx];
                let pa = fb.scratch[add_y * bw + lx];
                sr = sr + ((pa >> 16) & 0xff) - ((ps >> 16) & 0xff);
                sg = sg + ((pa >> 8) & 0xff) - ((ps >> 8) & 0xff);
                sb = sb + (pa & 0xff) - (ps & 0xff);
            }
        }
    } else {
        let hw = (bw as f32) * 0.5;
        let hh = (bh as f32) * 0.5;
        for ly in 0..bh {
            let row = (y0 + ly) * fb.w;
            for lx in 0..bw {
                let d = sdf_rounded_rect((lx as f32) + 0.5 - hw, (ly as f32) + 0.5 - hh, hw, hh, radius);
                if d <= 0.8 {
                    let cov = (0.5 - d).clamp(0.0, 1.0);
                    let base = fb.pixels[row + x0 + lx];
                    let mut col = blend_over(base, bg);
                    if d > -1.4 {
                        col = blend_over(col, border);
                    }
                    fb.pixels[row + x0 + lx] = if cov < 0.99 {
                        blend_over(base, scale_alpha(col, cov))
                    } else {
                        col
                    };
                }
            }
        }
    }
}

fn shader_focus_aura(fb: &mut Framebuffer, rx: usize, ry: usize, rw: usize, rh: usize, u: &Value) {
    let spread = (map_f64(u, "spread", 14.0) as usize).clamp(2, 32);
    let radius = map_f64(u, "radius", 10.0) as f32;
    let color = map_u32(u, "color", 0x9938bdf8);
    let border = map_u32(u, "border", 0xff60a5fa);

    let ox0 = rx.saturating_sub(spread);
    let oy0 = ry.saturating_sub(spread);
    let ox1 = (rx + rw + spread).min(fb.w);
    let oy1 = (ry + rh + spread).min(fb.h);
    let cx = (rx as f32) + (rw as f32) * 0.5;
    let cy = (ry as f32) + (rh as f32) * 0.5;
    let hw = (rw as f32) * 0.5;
    let hh = (rh as f32) * 0.5;
    let sp = spread as f32;

    for y in oy0..oy1 {
        let row = y * fb.w;
        let py = (y as f32) + 0.5 - cy;
        for x in ox0..ox1 {
            // Skip deep interior for speed
            if x > rx + 4 && x + 4 < rx + rw && y > ry + 4 && y + 4 < ry + rh {
                continue;
            }
            let px = (x as f32) + 0.5 - cx;
            let d = sdf_rounded_rect(px, py, hw, hh, radius);
            if d > 0.0 && d < sp {
                let falloff = (1.0 - d / sp).powi(2);
                fb.pixels[row + x] = blend_over(fb.pixels[row + x], scale_alpha(color, falloff));
            } else if d <= 0.5 && d >= -2.0 {
                fb.pixels[row + x] = blend_over(fb.pixels[row + x], border);
            }
        }
    }
}

fn shader_frozen_tint(fb: &mut Framebuffer, rx: usize, ry: usize, rw: usize, rh: usize, u: &Value) {
    // A frozen cgroup's window: desaturated into ice blue, crossed by slow
    // 135-degree frost stripes, with an inner cold glow along its edges.
    let x0 = rx.min(fb.w);
    let y0 = ry.min(fb.h);
    let x1 = (rx + rw).min(fb.w);
    let y1 = (ry + rh).min(fb.h);
    if x1 <= x0 || y1 <= y0 {
        return;
    }
    let t = (map_f64(u, "time", 0.0) * 20.0) as usize;
    let glow = map_u32(u, "glow", 0xff38bdf8);
    const EDGE: usize = 38;
    // Glow alpha by distance from the nearest edge.
    let ramp: Vec<u32> = (0..EDGE)
        .map(|e| {
            let f = 1.0 - (e as f32) / (EDGE as f32);
            scale_alpha(glow, f * f * 0.55)
        })
        .collect();
    for y in y0..y1 {
        let row = y * fb.w;
        let ey = (y - y0).min(y1 - 1 - y);
        let mut phase = (x0 + y + 4096 * 24 - (t % 4096)) % 24;
        for x in x0..x1 {
            let p = fb.pixels[row + x];
            let luma = (((p >> 16) & 0xff) * 77 + ((p >> 8) & 0xff) * 150 + (p & 0xff) * 29) >> 8;
            let l6 = luma * 6;
            let mut col = 0xff000000
                | (((l6 + 240) / 10) << 16)
                | (((l6 + 640) / 10).min(255) << 8)
                | ((l6 + 920) / 10).min(255);
            if phase < 3 {
                col = blend_over(col, 0x247dd3fc);
            }
            phase += 1;
            if phase == 24 {
                phase = 0;
            }
            let e = ey.min(x - x0).min(x1 - 1 - x);
            if e < EDGE {
                col = blend_over(col, ramp[e]);
            }
            fb.pixels[row + x] = col;
        }
    }
}

fn shader_glow_pill(fb: &mut Framebuffer, rx: usize, ry: usize, rw: usize, rh: usize, u: &Value) {
    // A rounded control: translucent fill, 1px rim, optional top highlight and
    // an outer glow (the demo's `box-shadow: 0 0 12px accent`).
    if rw == 0 || rh == 0 {
        return;
    }
    let radius = map_f64(u, "radius", 6.0) as f32;
    let fill = map_u32(u, "fill", 0x0dffffff);
    let border = map_u32(u, "border", 0x14ffffff);
    let glow = map_u32(u, "glow", 0);
    let highlight = map_u32(u, "highlight", 0);
    let spread = if (glow >> 24) == 0 { 0.0f32 } else { (map_f64(u, "spread", 10.0) as f32).clamp(0.0, 28.0) };
    let sp = spread.ceil() as usize;
    let ox0 = rx.saturating_sub(sp).min(fb.w);
    let oy0 = ry.saturating_sub(sp).min(fb.h);
    let ox1 = (rx + rw + sp).min(fb.w);
    let oy1 = (ry + rh + sp).min(fb.h);
    let hw = (rw as f32) * 0.5;
    let hh = (rh as f32) * 0.5;
    let cx = (rx as f32) + hw;
    let cy = (ry as f32) + hh;
    // A shadow or halo alone (no fill, rim or highlight) never touches the
    // inside; skip it rather than evaluating the SDF there.
    let hollow = (fill >> 24) == 0 && (border >> 24) == 0 && (highlight >> 24) == 0;
    let rr = radius.ceil() as usize + 1;
    let (ix0, ix1) = (rx + rr, (rx + rw).saturating_sub(rr));
    let (iy0, iy1) = (ry + rr, (ry + rh).saturating_sub(rr));
    for y in oy0..oy1 {
        let row = y * fb.w;
        let py = (y as f32) + 0.5 - cy;
        let skip_row = hollow && y >= iy0 && y < iy1 && ix1 > ix0;
        let mut x = ox0;
        while x < ox1 {
            if skip_row && x == ix0 {
                x = ix1;
                continue;
            }
            let px = (x as f32) + 0.5 - cx;
            let d = sdf_rounded_rect(px, py, hw, hh, radius);
            let i = row + x;
            x += 1;
            if d > 0.5 {
                if spread > 0.0 && d < spread {
                    let f = 1.0 - d / spread;
                    fb.pixels[i] = blend_over(fb.pixels[i], scale_alpha(glow, f * f * 0.6));
                }
                continue;
            }
            if hollow {
                continue;
            }
            let cov = (0.5 - d).clamp(0.0, 1.0);
            let mut p = blend_over(fb.pixels[i], scale_alpha(fill, cov));
            if y == ry + 1 && d < -1.5 && (highlight >> 24) != 0 {
                p = blend_over(p, highlight);
            }
            if d > -1.25 {
                p = blend_over(p, scale_alpha(border, cov));
            }
            fb.pixels[i] = p;
        }
    }
}

fn shader_crt(fb: &mut Framebuffer, rx: usize, ry: usize, rw: usize, rh: usize, u: &Value) {
    // CRT scanlines (one darker row in three) and a soft elliptical vignette.
    // The vignette is smooth, so it is evaluated once per 8x8 block and
    // folded into the scanline factor: one multiply per touched pixel, and
    // none in the clear centre of the rows between scanlines.
    let x0 = rx.min(fb.w);
    let y0 = ry.min(fb.h);
    let x1 = (rx + rw).min(fb.w);
    let y1 = (ry + rh).min(fb.h);
    if x1 <= x0 || y1 <= y0 {
        return;
    }
    let scan = (map_f64(u, "scan", 0.13) as f32).clamp(0.0, 0.6);
    let vig = (map_f64(u, "vignette", 0.42) as f32).clamp(0.0, 0.9);
    let smul = ((1.0 - scan) * 256.0) as u32;
    let ax = ((x1 - x0) as f32) * 0.5 * 1.2;
    let ay = ((y1 - y0) as f32) * 0.5;
    let cx = (x0 as f32) + ((x1 - x0) as f32) * 0.5;
    let cy = (y0 as f32) + ((y1 - y0) as f32) * 0.5;
    let (inner, outer) = (0.72f32, 1.30f32);
    let nbx = (x1 - x0 + 7) / 8;
    let mut vrow: Vec<u32> = vec![256; nbx];
    let mut by = y0;
    while by < y1 {
        let ny = ((by as f32) + 4.0 - cy) / ay;
        let ny2 = ny * ny;
        for (k, m) in vrow.iter_mut().enumerate() {
            let nx = (((x0 + k * 8) as f32) + 4.0 - cx) / ax;
            let r = (nx * nx + ny2).sqrt();
            *m = if vig > 0.0 && r > inner {
                let f = ((r - inner) / (outer - inner)).clamp(0.0, 1.0);
                ((1.0 - vig * f * f) * 256.0) as u32
            } else {
                256
            };
        }
        let by1 = (by + 8).min(y1);
        for y in by..by1 {
            let s = if scan > 0.0 && (y % 3) == 0 { smul } else { 256 };
            let row = y * fb.w;
            for (k, &vm) in vrow.iter().enumerate() {
                let m = (vm * s) >> 8;
                if m >= 256 {
                    continue;
                }
                let bx0 = x0 + k * 8;
                let bx1 = (bx0 + 8).min(x1);
                for p in &mut fb.pixels[row + bx0..row + bx1] {
                    let v = *p;
                    let rb = ((v & 0x00ff00ff) * m >> 8) & 0x00ff00ff;
                    let g = ((v & 0x0000ff00) * m >> 8) & 0x0000ff00;
                    *p = 0xff000000 | rb | g;
                }
            }
        }
        by = by1;
    }
}

fn shader_night_light(fb: &mut Framebuffer, rx: usize, ry: usize, rw: usize, rh: usize, u: &Value) {
    let warmth = (map_f64(u, "warmth", 0.0) as f32).clamp(0.0, 0.5);
    if warmth <= 0.005 {
        return;
    }
    let x0 = rx.min(fb.w);
    let y0 = ry.min(fb.h);
    let x1 = (rx + rw).min(fb.w);
    let y1 = (ry + rh).min(fb.h);
    let g_mul = ((1.0 - warmth * 0.22) * 256.0) as u32;
    let b_mul = ((1.0 - warmth * 0.52) * 256.0) as u32;
    for y in y0..y1 {
        let row = y * fb.w;
        for x in x0..x1 {
            let p = fb.pixels[row + x];
            let r = (p >> 16) & 0xff;
            let g = (((p >> 8) & 0xff) * g_mul) >> 8;
            let b = ((p & 0xff) * b_mul) >> 8;
            fb.pixels[row + x] = 0xff000000 | (r << 16) | (g << 8) | b;
        }
    }
}


fn shader_prism_cursor(fb: &mut Framebuffer, rx: usize, ry: usize, _rw: usize, _rh: usize, u: &Value) {
    // Tip is at (rx, ry). Renders:
    //  - Optional expanding click shockwave ring (ripple_r > 0)
    //  - Optional velocity comet droplet (trail_r > 0)
    //  - Main anti-aliased SDF Prism Arrow with obsidian core, luminous rim, and soft tip halo
    let accent = map_u32(u, "accent", 0xff38bdf8);
    let core = map_u32(u, "core", 0xff0b1220);
    let hover = map_f64(u, "hover", 0.0) as f32;
    let ripple_t = map_f64(u, "ripple", -1.0) as f32; // [0..1] when active
    let trail_r = map_f64(u, "trail_r", 0.0) as f32;

    let cx = rx as i32;
    let cy = ry as i32;

    // Trail orb mode (lightweight luminous comet droplet)
    if trail_r > 0.1 {
        let rad = (trail_r + 2.0) as i32;
        let x0 = (cx - rad).max(0) as usize;
        let y0 = (cy - rad).max(0) as usize;
        let x1 = (cx + rad + 1).min(fb.w as i32) as usize;
        let y1 = (cy + rad + 1).min(fb.h as i32) as usize;
        let alpha = map_f64(u, "alpha", 0.45) as f32;
        for y in y0..y1 {
            let row = y * fb.w;
            let dy = (y as f32) - (cy as f32);
            for x in x0..x1 {
                let dx = (x as f32) - (cx as f32);
                let d = (dx * dx + dy * dy).sqrt();
                if d < trail_r + 1.0 {
                    let f = ((1.0 - d / (trail_r + 1.0)).clamp(0.0, 1.0)).powi(2) * alpha;
                    fb.pixels[row + x] = blend_over(fb.pixels[row + x], scale_alpha(accent, f));
                }
            }
        }
        return;
    }

    // Expanding SDF click shockwave ring mode
    if ripple_t >= 0.0 && ripple_t <= 1.0 {
        let r = 4.0 + ripple_t * 24.0;
        let fade = (1.0 - ripple_t).powi(2) * 0.85;
        let rad = (r + 3.0) as i32;
        let x0 = (cx - rad).max(0) as usize;
        let y0 = (cy - rad).max(0) as usize;
        let x1 = (cx + rad + 1).min(fb.w as i32) as usize;
        let y1 = (cy + rad + 1).min(fb.h as i32) as usize;
        for y in y0..y1 {
            let row = y * fb.w;
            let dy = (y as f32) - (cy as f32);
            for x in x0..x1 {
                let dx = (x as f32) - (cx as f32);
                let dist = (dx * dx + dy * dy).sqrt();
                let ring = (dist - r).abs() - 1.1;
                if ring < 1.0 {
                    let cov = (0.8 - ring).clamp(0.0, 1.0) * fade;
                    fb.pixels[row + x] = blend_over(fb.pixels[row + x], scale_alpha(accent, cov));
                }
            }
        }
        return;
    }

    // Main Enchanted Prism Pointer (tip at 0,0; sleek kite/prism polygon)
    // Vertices: V0=(0,0), V1=(0,20), V2=(6.5,14.5), V3=(15.5,14.5)
    // Signed distance to a 4-vertex concave kite built from 2 triangles:
    //   T1 = (0,0)-(0,20)-(6.5,14.5), T2 = (0,0)-(6.5,14.5)-(15.5,14.5)
    let x0 = (cx - 10).max(0) as usize;
    let y0 = (cy - 10).max(0) as usize;
    let x1 = (cx + 26).min(fb.w as i32) as usize;
    let y1 = (cy + 28).min(fb.h as i32) as usize;
    let halo_r = if hover > 0.5 { 15.0f32 } else { 11.0f32 };

    #[inline(always)]
    fn edge_dist(px: f32, py: f32, ax: f32, ay: f32, bx: f32, by: f32) -> (f32, f32) {
        let ex = bx - ax;
        let ey = by - ay;
        let wx = px - ax;
        let wy = py - ay;
        let t = ((wx * ex + wy * ey) / (ex * ex + ey * ey)).clamp(0.0, 1.0);
        let dx = wx - ex * t;
        let dy = wy - ey * t;
        let cross = ex * wy - ey * wx;
        ((dx * dx + dy * dy).sqrt(), cross)
    }

    const VERTS: [(f32, f32); 4] = [(0.0, 0.0), (0.0, 21.0), (6.5, 15.0), (15.5, 15.0)];
    for y in y0..y1 {
        let row = y * fb.w;
        let py = (y as f32) - (cy as f32);
        for x in x0..x1 {
            let px = (x as f32) - (cx as f32);
            // Soft luminous halo around tip
            let td = (px * px + py * py).sqrt();
            if td < halo_r {
                let hf = (1.0 - td / halo_r).powi(2) * (if hover > 0.5 { 0.38 } else { 0.22 });
                fb.pixels[row + x] = blend_over(fb.pixels[row + x], scale_alpha(accent, hf));
            }
            // Exact polygon SDF
            let mut min_d = 1e9f32;
            let mut inside = false;
            for i in 0..4 {
                let (ax, ay) = VERTS[i];
                let (bx, by) = VERTS[(i + 1) & 3];
                let (d, _) = edge_dist(px, py, ax, ay, bx, by);
                if d < min_d { min_d = d; }
                // Ray-cast point-in-polygon
                if ((ay > py) != (by > py)) && (px < (bx - ax) * (py - ay) / (by - ay) + ax) {
                    inside = !inside;
                }
            }
            let sd = if inside { -min_d } else { min_d };
            if sd < 2.2 {
                // Subtle drop shadow outside
                if sd > 0.4 {
                    let sh = (1.0 - (sd - 0.4) / 1.8).clamp(0.0, 1.0) * 0.42;
                    fb.pixels[row + x] = blend_over(fb.pixels[row + x], scale_alpha(0xff000000, sh));
                } else {
                    let cov = (0.5 - sd).clamp(0.0, 1.0);
                    // Luminous accent rim (1.7px), glowing star core dot near (4.5, 10.5), deep obsidian body
                    let star_d = ((px - 4.8).powi(2) + (py - 10.5).powi(2)).sqrt();
                    let col = if sd > -1.75 {
                        accent
                    } else if star_d < 1.8 {
                        0xffffffff
                    } else if star_d < 3.4 {
                        blend_over(core, scale_alpha(accent, 0.55))
                    } else {
                        core
                    };
                    fb.pixels[row + x] = blend_over(fb.pixels[row + x], scale_alpha(col, cov));
                }
            }
        }
    }
}

fn shader_radial_gauge(fb: &mut Framebuffer, rx: usize, ry: usize, rw: usize, rh: usize, u: &Value) {
    let pct = (map_f64(u, "pct", 0.0) as f32).clamp(0.0, 1.0);
    let fg = map_u32(u, "fg", 0xff38bdf8);
    let track = map_u32(u, "track", 0x44ffffff);
    let thick = map_f64(u, "thick", 3.0) as f32;
    let cx = (rx as f32) + (rw as f32) * 0.5;
    let cy = (ry as f32) + (rh as f32) * 0.5;
    let rad = (rw.min(rh) as f32) * 0.5 - thick * 0.5 - 1.0;
    let x0 = rx.min(fb.w);
    let y0 = ry.min(fb.h);
    let x1 = (rx + rw).min(fb.w);
    let y1 = (ry + rh).min(fb.h);
    let tau = std::f32::consts::TAU;
    for y in y0..y1 {
        let row = y * fb.w;
        let dy = (y as f32) + 0.5 - cy;
        for x in x0..x1 {
            let dx = (x as f32) + 0.5 - cx;
            let dist = (dx * dx + dy * dy).sqrt();
            let ring_d = (dist - rad).abs() - thick * 0.5;
            if ring_d < 0.8 {
                let cov = (0.5 - ring_d).clamp(0.0, 1.0);
                // Angle starting at 12 o'clock, clockwise [0..1]
                let mut ang = dy.atan2(dx) + std::f32::consts::FRAC_PI_2;
                if ang < 0.0 {
                    ang += tau;
                }
                let col = if ang / tau <= pct { fg } else { track };
                fb.pixels[row + x] = blend_over(fb.pixels[row + x], scale_alpha(col, cov));
            }
        }
    }
}

// ── Text Drawing ─────────────────────────────────────────────────────────────

fn crc32_png(tag: &[u8; 4], data: &[u8]) -> u32 {
    let mut crc: u32 = 0xffff_ffff;
    for &b in tag.iter().chain(data.iter()) {
        crc ^= b as u32;
        for _ in 0..8 {
            if (crc & 1) != 0 {
                crc = (crc >> 1) ^ 0xedb8_8320;
            } else {
                crc >>= 1;
            }
        }
    }
    !crc
}

fn push_png_chunk(out: &mut Vec<u8>, tag: &[u8; 4], data: &[u8]) {
    out.extend_from_slice(&(data.len() as u32).to_be_bytes());
    out.extend_from_slice(tag);
    out.extend_from_slice(data);
    out.extend_from_slice(&crc32_png(tag, data).to_be_bytes());
}

fn encode_fb_png(w: u32, h: u32, pixels: &[u32]) -> Vec<u8> {
    let wu = w as usize;
    let hu = h as usize;
    let mut raw = Vec::with_capacity(hu * (1 + wu * 3));
    for y in 0..hu {
        raw.push(0); // filter type 0 (None)
        let row = y * wu;
        for x in 0..wu {
            let p = pixels[row + x];
            raw.push(((p >> 16) & 0xff) as u8);
            raw.push(((p >> 8) & 0xff) as u8);
            raw.push((p & 0xff) as u8);
        }
    }
    let z = crate::zlib_ec::zlib_compress(&raw);
    let mut ihdr = [0u8; 13];
    ihdr[0..4].copy_from_slice(&w.to_be_bytes());
    ihdr[4..8].copy_from_slice(&h.to_be_bytes());
    ihdr[8] = 8; // bit depth
    ihdr[9] = 2; // color type: RGB
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    let mut out = Vec::with_capacity(64 + z.len());
    out.extend_from_slice(b"\x89PNG\r\n\x1a\n");
    push_png_chunk(&mut out, b"IHDR", &ihdr);
    push_png_chunk(&mut out, b"IDAT", &z);
    push_png_chunk(&mut out, b"IEND", &[]);
    out
}

fn draw_text(fb: &mut Framebuffer, x: i32, y: i32, text: &str, argb: u32, scale: i32) {
    draw_text_clipped(fb, x, y, text, argb, scale, 0, 0, fb.w as i32, fb.h as i32);
}

fn draw_text_clipped(
    fb: &mut Framebuffer,
    x: i32,
    y: i32,
    text: &str,
    argb: u32,
    scale: i32,
    cx0: i32,
    cy0: i32,
    cw: i32,
    ch: i32,
) {
    let sc = scale.max(1);
    let min_x = cx0.max(0);
    let min_y = cy0.max(0);
    let max_x = (cx0 + cw).min(fb.w as i32);
    let max_y = (cy0 + ch).min(fb.h as i32);
    if min_x >= max_x || min_y >= max_y {
        return;
    }
    let mut cx = x;
    for ch_val in text.chars() {
        let glyph_w = 8 * sc;
        if cx >= max_x {
            break;
        }
        if cx + glyph_w > min_x {
            let glyph = font_glyph(ch_val);
            for (gy, &bits) in glyph.iter().enumerate() {
                if bits == 0 {
                    continue;
                }
                for gx in 0..8 {
                    if (bits & (0x80 >> gx)) != 0 {
                        for sy in 0..sc {
                            let py = y + (gy as i32) * sc + sy;
                            if py < min_y || py >= max_y {
                                continue;
                            }
                            let row = (py as usize) * fb.w;
                            for sx in 0..sc {
                                let px = cx + (gx as i32) * sc + sx;
                                if px >= min_x && px < max_x {
                                    fb.pixels[row + (px as usize)] =
                                        blend_over(fb.pixels[row + (px as usize)], argb);
                                }
                            }
                        }
                    }
                }
            }
        }
        cx += glyph_w;
    }
}

fn draw_rounded_rect_clipped(
    fb: &mut Framebuffer,
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    radius: f32,
    fill_argb: u32,
    border_argb: u32,
    border_w: f32,
    cx0: i32,
    cy0: i32,
    cw: i32,
    ch: i32,
) {
    if w <= 0 || h <= 0 {
        return;
    }
    let min_x = x.max(cx0).max(0);
    let min_y = y.max(cy0).max(0);
    let max_x = (x + w).min(cx0 + cw).min(fb.w as i32);
    let max_y = (y + h).min(cy0 + ch).min(fb.h as i32);
    if min_x >= max_x || min_y >= max_y {
        return;
    }
    let hw = (w as f32) * 0.5;
    let hh = (h as f32) * 0.5;
    let cx_mid = (x as f32) + hw;
    let cy_mid = (y as f32) + hh;
    let r = radius.max(0.0).min(hw.min(hh));
    let bw = border_w.max(0.0);
    let has_fill = (fill_argb >> 24) > 0;
    let has_border = bw > 0.0 && (border_argb >> 24) > 0;
    if !has_fill && !has_border {
        return;
    }
    let fill_opaque = (fill_argb >> 24) == 255;
    let margin = (r.max(bw + 1.0)).ceil() as i32 + 1;
    let in_y0 = (y + margin).clamp(min_y, max_y);
    let in_y1 = (y + h - margin).clamp(in_y0, max_y);
    let in_x0 = (x + margin).clamp(min_x, max_x);
    let in_x1 = (x + w - margin).clamp(in_x0, max_x);

    let paint_span = |fb: &mut Framebuffer, py: i32, sx0: i32, sx1: i32, dy: f32, qy: f32| {
        let row = (py as usize) * fb.w;
        for px in sx0..sx1 {
            let dx = ((px as f32) + 0.5 - cx_mid).abs() - (hw - r);
            let qx = dx.max(0.0);
            let dist = (qx * qx + qy * qy).sqrt() + dx.max(dy).min(0.0) - r;
            if dist > 0.75 {
                continue;
            }
            let outer_cov = (0.5 - dist).clamp(0.0, 1.0);
            let mut dst = fb.pixels[row + (px as usize)];
            if has_fill {
                let fa = (((fill_argb >> 24) as f32) * outer_cov) as u32;
                if fa > 0 {
                    dst = if fa == 255 {
                        fill_argb
                    } else {
                        blend_over(dst, (fa << 24) | (fill_argb & 0x00ff_ffff))
                    };
                }
            }
            if has_border && dist > -(bw + 0.75) {
                let inner_cov = (dist + bw + 0.5).clamp(0.0, 1.0);
                let cov = outer_cov * inner_cov;
                let ba = (((border_argb >> 24) as f32) * cov) as u32;
                if ba > 0 {
                    dst = blend_over(dst, (ba << 24) | (border_argb & 0x00ff_ffff));
                }
            }
            fb.pixels[row + (px as usize)] = dst;
        }
    };

    for py in min_y..max_y {
        let dy = ((py as f32) + 0.5 - cy_mid).abs() - (hh - r);
        let qy = dy.max(0.0);
        if py >= in_y0 && py < in_y1 && in_x0 < in_x1 {
            // Left border strip (SDF)
            if min_x < in_x0 {
                paint_span(fb, py, min_x, in_x0, dy, qy);
            }
            // Fast interior span (zero sqrt, SIMD fill when opaque, O(1) skip for outline-only)
            if has_fill {
                let row = (py as usize) * fb.w;
                let s = row + (in_x0 as usize);
                let e = row + (in_x1 as usize);
                if fill_opaque {
                    fb.pixels[s..e].fill(fill_argb);
                } else {
                    for p in &mut fb.pixels[s..e] {
                        *p = blend_over(*p, fill_argb);
                    }
                }
            }
            // Right border strip (SDF)
            if in_x1 < max_x {
                paint_span(fb, py, in_x1, max_x, dy, qy);
            }
        } else {
            paint_span(fb, py, min_x, max_x, dy, qy);
        }
    }
}

// ── RFB Keysym -> Linux Evdev Keycode + ASCII ────────────────────────────────

fn keysym_to_evdev(ks: u32) -> u32 {
    if ks < 128 {
        return match ks as u8 {
            b'1' | b'!' => 2,  b'2' | b'@' => 3,  b'3' | b'#' => 4,  b'4' | b'$' => 5,
            b'5' | b'%' => 6,  b'6' | b'^' => 7,  b'7' | b'&' => 8,  b'8' | b'*' => 9,
            b'9' | b'(' => 10, b'0' | b')' => 11, b'-' | b'_' => 12, b'=' | b'+' => 13,
            b'q' | b'Q' => 16, b'w' | b'W' => 17, b'e' | b'E' => 18, b'r' | b'R' => 19,
            b't' | b'T' => 20, b'y' | b'Y' => 21, b'u' | b'U' => 22, b'i' | b'I' => 23,
            b'o' | b'O' => 24, b'p' | b'P' => 25, b'[' | b'{' => 26, b']' | b'}' => 27,
            b'a' | b'A' => 30, b's' | b'S' => 31, b'd' | b'D' => 32, b'f' | b'F' => 33,
            b'g' | b'G' => 34, b'h' | b'H' => 35, b'j' | b'J' => 36, b'k' | b'K' => 37,
            b'l' | b'L' => 38, b';' | b':' => 39, b'\'' | b'"' => 40, b'`' | b'~' => 41,
            b'\\' | b'|' => 43,
            b'z' | b'Z' => 44, b'x' | b'X' => 45, b'c' | b'C' => 46, b'v' | b'V' => 47,
            b'b' | b'B' => 48, b'n' | b'N' => 49, b'm' | b'M' => 50, b',' | b'<' => 51,
            b'.' | b'>' => 52, b'/' | b'?' => 53, b' ' => 57,
            _ => 0,
        };
    }
    match ks {
        0xff1b => 1,
        0xff08 => 14,
        0xff09 | 0xfe20 => 15,
        0xff0d => 28,
        0xffe3 | 0xffe4 => 29,
        0xffe1 => 42,
        0xffe2 => 54,
        0xffe9 | 0xffea => 56,
        0xffe5 => 58,
        0xff50 => 102,
        0xff52 => 103,
        0xff55 => 104,
        0xff51 => 105,
        0xff53 => 106,
        0xff57 => 107,
        0xff54 => 108,
        0xff56 => 109,
        0xffff => 111,
        0xffeb | 0xffec => 125,
        _ => 0,
    }
}


// ── Fast Zero-Crate LZ77 + Fixed-Huffman Deflate (RFC 1951) for RFB Zlib (6) ─

struct BitWriter {
    out: Vec<u8>,
    buf: u64,
    nbits: u32,
}

impl BitWriter {
    fn new(cap: usize) -> Self {
        Self { out: Vec::with_capacity(cap), buf: 0, nbits: 0 }
    }
    #[inline(always)]
    fn put_lsb(&mut self, val: u32, n: u32) {
        self.buf |= (val as u64) << self.nbits;
        self.nbits += n;
        while self.nbits >= 8 {
            self.out.push((self.buf & 0xff) as u8);
            self.buf >>= 8;
            self.nbits -= 8;
        }
    }
    #[inline(always)]
    fn put_msb(&mut self, val: u32, n: u32) {
        let rev = val.reverse_bits() >> (32 - n);
        self.put_lsb(rev, n);
    }
    #[inline(always)]
    fn emit_lit(&mut self, b: u8) {
        if b < 144 {
            self.put_msb(0x30 + b as u32, 8);
        } else {
            self.put_msb(0x190 + (b as u32 - 144), 9);
        }
    }
    #[inline(always)]
    fn emit_len(&mut self, len: usize) {
        const LBASE: [u16; 29] = [
            3,4,5,6,7,8,9,10,11,13,15,17,19,23,27,31,
            35,43,51,59,67,83,99,115,131,163,195,227,258
        ];
        const LEXTRA: [u8; 29] = [
            0,0,0,0,0,0,0,0,1,1,1,1,2,2,2,2,
            3,3,3,3,4,4,4,4,5,5,5,5,0
        ];
        let l = len.clamp(3, 258) as u16;
        let mut idx = 0usize;
        while idx + 1 < 29 && LBASE[idx + 1] <= l {
            idx += 1;
        }
        let sym = 257 + idx as u32;
        if sym <= 279 {
            self.put_msb(sym - 256, 7);
        } else {
            self.put_msb(0xc0 + (sym - 280), 8);
        }
        let ex = LEXTRA[idx] as u32;
        if ex > 0 {
            self.put_lsb((l - LBASE[idx]) as u32, ex);
        }
    }
    #[inline(always)]
    fn emit_dist(&mut self, dist: usize) {
        const DBASE: [u16; 30] = [
            1,2,3,4,5,7,9,13,17,25,33,49,65,97,129,193,
            257,385,513,769,1025,1537,2049,3073,4097,6145,8193,12289,16385,24577
        ];
        const DEXTRA: [u8; 30] = [
            0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,6,
            7,7,8,8,9,9,10,10,11,11,12,12,13,13
        ];
        let d = dist.clamp(1, 32768) as u16;
        let mut idx = 0usize;
        while idx + 1 < 30 && DBASE[idx + 1] <= d {
            idx += 1;
        }
        self.put_msb(idx as u32, 5);
        let ex = DEXTRA[idx] as u32;
        if ex > 0 {
            self.put_lsb((d - DBASE[idx]) as u32, ex);
        }
    }
    fn sync_flush(&mut self) {
        // EOB (256 = 7 zero bits)
        self.put_msb(0, 7);
        // Empty stored block (BFINAL=0, BTYPE=00) + byte align + 00 00 ff ff
        self.put_lsb(0, 3);
        if self.nbits > 0 {
            self.out.push((self.buf & 0xff) as u8);
            self.buf = 0;
            self.nbits = 0;
        }
        self.out.extend_from_slice(&[0x00, 0x00, 0xff, 0xff]);
    }
}

fn rfb_zlib_compress_rect(src: &[u8], write_header: bool) -> Vec<u8> {
    let mut bw = BitWriter::new(src.len() / 4 + 32);
    if write_header {
        bw.out.push(0x78);
        bw.out.push(0x01);
    }
    // BFINAL=0, BTYPE=01 (fixed Huffman)
    bw.put_lsb(0b010, 3);

    const HBITS: usize = 13;
    const HSIZE: usize = 1 << HBITS;
    let mut head = [u32::MAX; HSIZE];
    let n = src.len();
    let mut i = 0usize;
    while i < n {
        if i + 4 <= n {
            let v = u32::from_ne_bytes([src[i], src[i+1], src[i+2], src[i+3]]);
            let h = ((v.wrapping_mul(0x1e35a7bd)) >> (32 - HBITS)) as usize;
            let prev = head[h] as usize;
            head[h] = i as u32;
            if prev < i && (i - prev) <= 32768 && src[prev..prev+4] == src[i..i+4] {
                let max_l = (n - i).min(258);
                let mut l = 4usize;
                while l < max_l && src[prev + l] == src[i + l] {
                    l += 1;
                }
                bw.emit_len(l);
                bw.emit_dist(i - prev);
                i += l;
                continue;
            }
        }
        bw.emit_lit(src[i]);
        i += 1;
    }
    bw.sync_flush();
    bw.out
}


// ── Zero-Crate RFC 6455 WebSocket + Wayland-Damage Raw-Deflate Stream ────────

fn sha1_digest(data: &[u8]) -> [u8; 20] {
    let mut h: [u32; 5] = [0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0];
    let mut msg = data.to_vec();
    let bit_len = (data.len() as u64) * 8;
    msg.push(0x80);
    while (msg.len() % 64) != 56 { msg.push(0); }
    msg.extend_from_slice(&bit_len.to_be_bytes());
    for chunk in msg.chunks_exact(64) {
        let mut w = [0u32; 80];
        for i in 0..16 {
            w[i] = u32::from_be_bytes(chunk[i*4..i*4+4].try_into().unwrap());
        }
        for i in 16..80 {
            w[i] = (w[i-3] ^ w[i-8] ^ w[i-14] ^ w[i-16]).rotate_left(1);
        }
        let (mut a, mut b, mut c, mut d, mut e) = (h[0], h[1], h[2], h[3], h[4]);
        for i in 0..80 {
            let (f, k) = match i {
                0..=19 => ((b & c) | ((!b) & d), 0x5A827999u32),
                20..=39 => (b ^ c ^ d, 0x6ED9EBA1u32),
                40..=59 => ((b & c) | (b & d) | (c & d), 0x8F1BBCDCu32),
                _ => (b ^ c ^ d, 0xCA62C1D6u32),
            };
            let temp = a.rotate_left(5).wrapping_add(f).wrapping_add(e).wrapping_add(k).wrapping_add(w[i]);
            e = d; d = c; c = b.rotate_left(30); b = a; a = temp;
        }
        h[0] = h[0].wrapping_add(a); h[1] = h[1].wrapping_add(b);
        h[2] = h[2].wrapping_add(c); h[3] = h[3].wrapping_add(d);
        h[4] = h[4].wrapping_add(e);
    }
    let mut out = [0u8; 20];
    for i in 0..5 { out[i*4..i*4+4].copy_from_slice(&h[i].to_be_bytes()); }
    out
}

fn b64_encode(data: &[u8]) -> String {
    const T: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity((data.len() + 2) / 3 * 4);
    for ch in data.chunks(3) {
        let b0 = ch[0] as u32;
        let b1 = if ch.len() > 1 { ch[1] as u32 } else { 0 };
        let b2 = if ch.len() > 2 { ch[2] as u32 } else { 0 };
        let n = (b0 << 16) | (b1 << 8) | b2;
        out.push(T[((n >> 18) & 63) as usize] as char);
        out.push(T[((n >> 12) & 63) as usize] as char);
        out.push(if ch.len() > 1 { T[((n >> 6) & 63) as usize] as char } else { '=' });
        out.push(if ch.len() > 2 { T[(n & 63) as usize] as char } else { '=' });
    }
    out
}

fn deflate_raw_final(src: &[u8]) -> Vec<u8> {
    let mut bw = BitWriter::new(src.len() / 4 + 32);
    // BFINAL=1, BTYPE=01 (fixed Huffman) — decodable natively by browser DecompressionStream('deflate-raw')!
    bw.put_lsb(0b011, 3);
    const HBITS: usize = 13;
    const HSIZE: usize = 1 << HBITS;
    let mut head = [u32::MAX; HSIZE];
    let n = src.len();
    let mut i = 0usize;
    while i < n {
        if i + 4 <= n {
            let v = u32::from_ne_bytes([src[i], src[i+1], src[i+2], src[i+3]]);
            let h = ((v.wrapping_mul(0x1e35a7bd)) >> (32 - HBITS)) as usize;
            let prev = head[h] as usize;
            head[h] = i as u32;
            if prev < i && (i - prev) <= 32768 && src[prev..prev+4] == src[i..i+4] {
                let max_l = (n - i).min(258);
                let mut l = 4usize;
                while l < max_l && src[prev + l] == src[i + l] { l += 1; }
                bw.emit_len(l);
                bw.emit_dist(i - prev);
                i += l;
                continue;
            }
        }
        bw.emit_lit(src[i]);
        i += 1;
    }
    bw.put_msb(0, 7); // EOB (256)
    if bw.nbits > 0 {
        bw.out.push((bw.buf & 0xff) as u8);
    }
    bw.out
}

fn ws_flush(c: &mut WsClient) {
    while !c.out_buf.is_empty() {
        let (a, _) = c.out_buf.as_slices();
        let n = unsafe { send(c.fd, a.as_ptr(), a.len(), MSG_DONTWAIT | MSG_NOSIGNAL) };
        if n > 0 {
            c.out_buf.drain(..(n as usize));
        } else if n < 0 && errno() == EAGAIN {
            break;
        } else {
            c.closed = true;
            break;
        }
    }
}

fn ws_queue_frame(c: &mut WsClient, opcode: u8, payload: &[u8]) {
    c.out_buf.push_back(0x80 | opcode);
    let len = payload.len();
    if len < 126 {
        c.out_buf.push_back(len as u8);
    } else if len <= 65535 {
        c.out_buf.push_back(126);
        c.out_buf.extend(&(len as u16).to_be_bytes());
    } else {
        c.out_buf.push_back(127);
        c.out_buf.extend(&(len as u64).to_be_bytes());
    }
    c.out_buf.extend(payload);
    ws_flush(c);
}

fn rfb_flush(c: &mut RfbClient) {
    while !c.out_buf.is_empty() {
        let (a, _) = c.out_buf.as_slices();
        let n = unsafe { send(c.fd, a.as_ptr(), a.len(), MSG_DONTWAIT | MSG_NOSIGNAL) };
        if n > 0 {
            c.out_buf.drain(..(n as usize));
        } else if n < 0 && errno() == EAGAIN {
            break;
        } else {
            c.closed = true;
            break;
        }
    }
}

fn rfb_push_server_init(c: &mut RfbClient) {
    let w = c.fb_w as u16;
    let h = c.fb_h as u16;
    c.out_buf.extend(&w.to_be_bytes());
    c.out_buf.extend(&h.to_be_bytes());
    // PixelFormat: 32bpp, depth 24, little-endian (0), true-colour (1),
    // max R/G/B = 255, shifts R=16, G=8, B=0 (matches ARGB8888 LE directly!)
    let pf: [u8; 16] = [
        32, 24, 0, 1,
        0, 255, 0, 255, 0, 255,
        16, 8, 0,
        0, 0, 0,
    ];
    c.out_buf.extend(&pf);
    let name = b"EnchantOS ecwm";
    c.out_buf.extend(&(name.len() as u32).to_be_bytes());
    c.out_buf.extend(name);
}

// ── Main Dispatcher ──────────────────────────────────────────────────────────

pub fn dispatch(name: &str, args: &[Value]) -> Result<Option<Value>, String> {
    match name {
        // ════════════════════════════════════════════════════════════════════
        // ec.wl/* — Wayland wire transport & SHM pools
        // ════════════════════════════════════════════════════════════════════
        "ec.wl/listen" => {
            if args.len() != 1 {
                return Err("ec.wl/listen expects (path)".into());
            }
            let path = as_str(&args[0], "ec.wl/listen")?;
            let fd = unix_listen(&path, 0o777)?;
            Ok(Some(Value::int(fd as i64)))
        }

        "ec.wl/connect" => {
            if args.len() != 1 {
                return Err("ec.wl/connect expects (path)".into());
            }
            let path = as_str(&args[0], "ec.wl/connect")?;
            let fd = unix_connect_nonblocking(&path)?;
            state()
                .lock()
                .unwrap()
                .clients
                .insert(fd, WlClientBuf { bytes: Vec::new(), fds: VecDeque::new() });
            Ok(Some(Value::int(fd as i64)))
        }

        "ec.wl/create-shm" => {
            if args.len() != 1 {
                return Err("ec.wl/create-shm expects (size)".into());
            }
            let size = usize::try_from(as_i64(&args[0], "ec.wl/create-shm")?)
                .ok().filter(|n| *n > 0).ok_or("ec.wl/create-shm: size must be > 0")?;
            let fd = shared_fd(c"ec-wl-shm", size)?;
            let ptr = unsafe {
                mmap(
                    std::ptr::null_mut(),
                    size,
                    PROT_READ | PROT_WRITE,
                    MAP_SHARED,
                    fd,
                    0,
                )
            };
            if ptr as isize == -1 {
                let e = errno();
                unsafe { close(fd) };
                return Err(format!("ec.wl/create-shm mmap failed: errno={e}"));
            }
            let mut st = state().lock().unwrap();
            let pid = st.next_pool_id;
            st.next_pool_id += 1;
            st.pools.insert(pid, ShmPool { ptr: ptr as *mut u8, size, fd });
            Ok(Some(mk_map(vec![
                ("fd", Value::int(fd as i64)),
                ("pool-id", Value::int(pid)),
                ("size", Value::int(size as i64)),
            ])))
        }

        "ec.wl/copy-fb-to-shm" => {
            if args.len() < 2 || args.len() > 3 {
                return Err("ec.wl/copy-fb-to-shm expects (fb-id pool-id [byte-offset])".into());
            }
            let fid = as_i64(&args[0], "ec.wl/copy-fb-to-shm")?;
            let pid = as_i64(&args[1], "ec.wl/copy-fb-to-shm")?;
            let byte_off = if args.len() == 3 {
                as_i64(&args[2], "ec.wl/copy-fb-to-shm")?.max(0) as usize
            } else {
                0
            };
            let st = state().lock().unwrap();
            let fb = st.fbs.get(&fid).ok_or("ec.wl/copy-fb-to-shm: unknown fb")?;
            let pool = st.pools.get(&pid).ok_or("ec.wl/copy-fb-to-shm: unknown pool")?;
            let nbytes = fb.pixels.len() * 4;
            if byte_off + nbytes > pool.size {
                return Err(format!(
                    "ec.wl/copy-fb-to-shm: pool too small ({} < {})",
                    pool.size,
                    byte_off + nbytes
                ));
            }
            unsafe {
                std::ptr::copy_nonoverlapping(
                    fb.pixels.as_ptr() as *const u8,
                    pool.ptr.add(byte_off),
                    nbytes,
                );
            }
            Ok(Some(Value::bool(true)))
        }

        // Copy only the given rectangles of a framebuffer into a shm slot of the
        // same geometry (stride = fb width): incremental presents touch the
        // pixels that changed, not the whole screen.
        "ec.wl/copy-fb-rects-to-shm" => {
            if args.len() != 4 {
                return Err("ec.wl/copy-fb-rects-to-shm expects (fb-id pool-id byte-offset [x y w h ...])".into());
            }
            let fid = as_i64(&args[0], "ec.wl/copy-fb-rects-to-shm")?;
            let pid = as_i64(&args[1], "ec.wl/copy-fb-rects-to-shm")?;
            let byte_off = as_i64(&args[2], "ec.wl/copy-fb-rects-to-shm")?.max(0) as usize;
            let rects = as_u32_vec(&args[3], "ec.wl/copy-fb-rects-to-shm")?;
            let st = state().lock().unwrap();
            let fb = st.fbs.get(&fid).ok_or("ec.wl/copy-fb-rects-to-shm: unknown fb")?;
            let pool = st.pools.get(&pid).ok_or("ec.wl/copy-fb-rects-to-shm: unknown pool")?;
            if byte_off + fb.pixels.len() * 4 > pool.size {
                return Err("ec.wl/copy-fb-rects-to-shm: pool too small".into());
            }
            for r in rects.chunks_exact(4) {
                let (x0, y0) = ((r[0] as usize).min(fb.w), (r[1] as usize).min(fb.h));
                let x1 = (x0 + r[2] as usize).min(fb.w);
                let y1 = (y0 + r[3] as usize).min(fb.h);
                if x1 <= x0 { continue; }
                for y in y0..y1 {
                    let i = y * fb.w + x0;
                    unsafe {
                        std::ptr::copy_nonoverlapping(
                            fb.pixels.as_ptr().add(i) as *const u8,
                            pool.ptr.add(byte_off + i * 4),
                            (x1 - x0) * 4,
                        );
                    }
                }
            }
            Ok(Some(Value::bool(true)))
        }

        "ec.wl/accept" => {
            if args.len() != 1 {
                return Err("ec.wl/accept expects (listen-fd)".into());
            }
            let lfd = as_i64(&args[0], "ec.wl/accept")? as RawFd;
            let cfd = unsafe { accept_nb_cloexec(lfd) };
            if cfd < 0 {
                return Ok(Some(Value::nil()));
            }
            state().lock().unwrap().clients.insert(cfd, WlClientBuf { bytes: Vec::new(), fds: VecDeque::new() });
            Ok(Some(Value::int(cfd as i64)))
        }

        "ec.wl/close-client" => {
            if args.len() != 1 {
                return Err("ec.wl/close-client expects (fd)".into());
            }
            let fd = as_i64(&args[0], "ec.wl/close-client")? as RawFd;
            if let Some(buf) = state().lock().unwrap().clients.remove(&fd) {
                for rfd in buf.fds {
                    unsafe { close(rfd) };
                }
            }
            unsafe { close(fd) };
            Ok(Some(Value::bool(true)))
        }

        "ec.wl/recv" => {
            if args.len() != 1 {
                return Err("ec.wl/recv expects (client-fd)".into());
            }
            let fd = as_i64(&args[0], "ec.wl/recv")? as RawFd;
            let mut tmp = [0u8; 16384];

            let mut st = state().lock().unwrap();
            let entry = st.clients.entry(fd).or_insert_with(|| WlClientBuf { bytes: Vec::new(), fds: VecDeque::new() });
            let mut eof = false;
            loop {
                let mut fds = Vec::new();
                let n = match recv_rights(fd, &mut tmp, &mut fds, MSG_DONTWAIT) {
                    Ok(n) => n,
                    Err(e) => { eof = e != EAGAIN; break; }
                };
                if n == 0 {
                    eof = true;
                    break;
                }
                entry.bytes.extend_from_slice(&tmp[..n]);
                entry.fds.extend(fds);
                if n < tmp.len() { break; }
            }

            let mut msgs = Vec::new();
            let mut pos = 0usize;
            while pos + 8 <= entry.bytes.len() {
                let obj = u32::from_ne_bytes(entry.bytes[pos..pos + 4].try_into().unwrap());
                let size_op = u32::from_ne_bytes(entry.bytes[pos + 4..pos + 8].try_into().unwrap());
                let op = (size_op & 0xffff) as u32;
                let size = ((size_op >> 16) & 0xffff) as usize;
                if size < 8 || (size & 3) != 0 {
                    eof = true;
                    break;
                }
                if pos + size > entry.bytes.len() {
                    break;
                }
                let n_words = (size - 8) / 4;
                let mut words = Vec::with_capacity(n_words);
                for i in 0..n_words {
                    let o = pos + 8 + i * 4;
                    let w = u32::from_ne_bytes(entry.bytes[o..o + 4].try_into().unwrap());
                    words.push(Value::int(w as i64));
                }
                pos += size;
                msgs.push(mk_map(vec![
                    ("obj", Value::int(obj as i64)),
                    ("op", Value::int(op as i64)),
                    ("words", Value::vec(words)),
                ]));
            }
            if pos > 0 {
                entry.bytes.drain(..pos);
            }
            let fds_out: Vec<Value> = entry.fds.drain(..).map(|f| Value::int(f as i64)).collect();
            if eof && msgs.is_empty() {
                return Ok(Some(Value::keyword("eof")));
            }
            Ok(Some(mk_map(vec![
                ("msgs", Value::vec(msgs)),
                ("fds", Value::vec(fds_out)),
                ("eof", Value::bool(eof)),
            ])))
        }

        "ec.wl/send" => {
            if args.len() < 4 || args.len() > 5 {
                return Err("ec.wl/send expects (fd obj op words [fds])".into());
            }
            let fd = as_i64(&args[0], "ec.wl/send")? as RawFd;
            let obj = as_i64(&args[1], "ec.wl/send")? as u32;
            let op = as_i64(&args[2], "ec.wl/send")? as u32;
            let words = as_u32_vec(&args[3], "ec.wl/send")?;
            let fds: Vec<RawFd> = if args.len() == 5 {
                as_u32_vec(&args[4], "ec.wl/send")?.into_iter().map(|x| x as RawFd).collect()
            } else {
                Vec::new()
            };
            let size = (8 + words.len() * 4) as u32;
            let mut buf = Vec::with_capacity(size as usize);
            buf.extend_from_slice(&obj.to_ne_bytes());
            buf.extend_from_slice(&((size << 16) | (op & 0xffff)).to_ne_bytes());
            for w in words {
                buf.extend_from_slice(&w.to_ne_bytes());
            }
            let sent = send_rights(fd, &buf, &fds, MSG_DONTWAIT | MSG_NOSIGNAL);
            Ok(Some(Value::bool(sent.is_ok())))
        }

        "ec.wl/pack-str" => {
            if args.len() != 1 {
                return Err("ec.wl/pack-str expects (str)".into());
            }
            let s = as_str(&args[0], "ec.wl/pack-str")?;
            let bytes = s.as_bytes();
            let len_with_nul = bytes.len() + 1;
            let padded = (len_with_nul + 3) & !3;
            let mut tmp = vec![0u8; padded];
            tmp[..bytes.len()].copy_from_slice(bytes);
            let mut out = Vec::with_capacity(1 + padded / 4);
            out.push(Value::int(len_with_nul as i64));
            for chunk in tmp.chunks_exact(4) {
                let w = u32::from_ne_bytes(chunk.try_into().unwrap());
                out.push(Value::int(w as i64));
            }
            Ok(Some(Value::vec(out)))
        }

        "ec.wl/unpack-str" => {
            if args.len() != 2 {
                return Err("ec.wl/unpack-str expects (words idx)".into());
            }
            let words = as_u32_vec(&args[0], "ec.wl/unpack-str")?;
            let idx = as_i64(&args[1], "ec.wl/unpack-str")? as usize;
            if idx >= words.len() {
                return Ok(Some(mk_map(vec![("str", Value::string("")), ("next", Value::int(idx as i64))])));
            }
            let slen = words[idx] as usize;
            let n_words = (slen + 3) / 4;
            let mut bytes = Vec::with_capacity(n_words * 4);
            for i in 0..n_words {
                if idx + 1 + i < words.len() {
                    bytes.extend_from_slice(&words[idx + 1 + i].to_ne_bytes());
                }
            }
            let actual = slen.saturating_sub(1).min(bytes.len());
            let s = String::from_utf8_lossy(&bytes[..actual]).to_string();
            Ok(Some(mk_map(vec![
                ("str", Value::string(&s)),
                ("next", Value::int((idx + 1 + n_words) as i64)),
            ])))
        }

        "ec.wl/mmap-pool" => {
            if args.len() != 2 {
                return Err("ec.wl/mmap-pool expects (fd size)".into());
            }
            let fd = as_i64(&args[0], "ec.wl/mmap-pool")? as RawFd;
            let size = as_i64(&args[1], "ec.wl/mmap-pool")? as usize;
            let ptr = unsafe { mmap(std::ptr::null_mut(), size.max(1), PROT_READ, MAP_SHARED, fd, 0) as *mut u8 };
            if ptr as isize == -1 {
                return Err(format!("ec.wl/mmap-pool failed: errno={}", errno()));
            }
            let mut st = state().lock().unwrap();
            let id = st.next_pool_id;
            st.next_pool_id += 1;
            st.pools.insert(id, ShmPool { ptr, size, fd });
            Ok(Some(Value::int(id)))
        }

        "ec.wl/resize-pool" => {
            if args.len() != 2 {
                return Err("ec.wl/resize-pool expects (pool-id new-size)".into());
            }
            let id = as_i64(&args[0], "ec.wl/resize-pool")?;
            let new_size = as_i64(&args[1], "ec.wl/resize-pool")? as usize;
            let mut st = state().lock().unwrap();
            if let Some(p) = st.pools.get_mut(&id) {
                unsafe { munmap(p.ptr as *mut core::ffi::c_void, p.size) };
                let ptr = unsafe { mmap(std::ptr::null_mut(), new_size.max(1), PROT_READ, MAP_SHARED, p.fd, 0) as *mut u8 };
                if ptr as isize == -1 {
                    return Err(format!("ec.wl/resize-pool failed: errno={}", errno()));
                }
                p.ptr = ptr;
                p.size = new_size;
                return Ok(Some(Value::bool(true)));
            }
            Ok(Some(Value::bool(false)))
        }

        "ec.wl/munmap-pool" => {
            if args.len() != 1 {
                return Err("ec.wl/munmap-pool expects (pool-id)".into());
            }
            let id = as_i64(&args[0], "ec.wl/munmap-pool")?;
            if let Some(p) = state().lock().unwrap().pools.remove(&id) {
                unsafe {
                    munmap(p.ptr as *mut core::ffi::c_void, p.size);
                    close(p.fd);
                }
            }
            Ok(Some(Value::bool(true)))
        }

        "ec.wl/keymap-fd" => {
            let data = XKB_KEYMAP_US.as_bytes();
            let size = data.len() + 1; // newly allocated shared memory supplies the trailing NUL
            let fd = shared_fd(c"ecwm-xkb", size)?;
            let ptr = unsafe { mmap(std::ptr::null_mut(), size, PROT_WRITE, MAP_SHARED, fd, 0) };
            if ptr as isize == -1 {
                let e = errno();
                unsafe { close(fd) };
                return Err(format!("ec.wl/keymap-fd mmap failed: errno={e}"));
            }
            unsafe {
                std::ptr::copy_nonoverlapping(data.as_ptr(), ptr.cast(), data.len());
                munmap(ptr, size);
            }
            Ok(Some(mk_map(vec![
                ("fd", Value::int(fd as i64)),
                ("size", Value::int(size as i64)),
            ])))
        }

        // ════════════════════════════════════════════════════════════════════
        // ec.gfx/* — Framebuffer, First-Party Shaders & SHM Blitting
        // ════════════════════════════════════════════════════════════════════
        "ec.gfx/create" => {
            if args.len() != 2 {
                return Err("ec.gfx/create expects (w h)".into());
            }
            let w = as_i64(&args[0], "ec.gfx/create")? as usize;
            let h = as_i64(&args[1], "ec.gfx/create")? as usize;
            let mut st = state().lock().unwrap();
            let id = st.next_fb_id;
            st.next_fb_id += 1;
            st.fbs.insert(
                id,
                Framebuffer {
                    w,
                    h,
                    pixels: vec![0xff080d18; w * h],
                    backdrop: Vec::new(),
                    scratch: Vec::new(),
                    shader_us: 0,
                    blit_us: 0,
                    frames: 0,
                },
            );
            Ok(Some(Value::int(id)))
        }

        "ec.gfx/fill-rect" => {
            if args.len() != 6 {
                return Err("ec.gfx/fill-rect expects (fb x y w h argb)".into());
            }
            let fid = as_i64(&args[0], "ec.gfx/fill-rect")?;
            let x = as_i64(&args[1], "ec.gfx/fill-rect")?;
            let y = as_i64(&args[2], "ec.gfx/fill-rect")?;
            let w = as_i64(&args[3], "ec.gfx/fill-rect")?;
            let h = as_i64(&args[4], "ec.gfx/fill-rect")?;
            let argb = as_i64(&args[5], "ec.gfx/fill-rect")? as u32;
            let mut st = state().lock().unwrap();
            if let Some(fb) = st.fbs.get_mut(&fid) {
                let x0 = x.max(0) as usize;
                let y0 = y.max(0) as usize;
                let x1 = (x + w).clamp(0, fb.w as i64) as usize;
                let y1 = (y + h).clamp(0, fb.h as i64) as usize;
                let opaque = (argb >> 24) == 0xff;
                for yy in y0..y1 {
                    let row = yy * fb.w;
                    if opaque {
                        fb.pixels[row + x0..row + x1].fill(argb);
                    } else {
                        for xx in x0..x1 {
                            fb.pixels[row + xx] = blend_over(fb.pixels[row + xx], argb);
                        }
                    }
                }
            }
            Ok(Some(Value::bool(true)))
        }

        "ec.gfx/shader" => {
            if args.len() != 7 {
                return Err("ec.gfx/shader expects (fb kind x y w h uniforms)".into());
            }
            let fid = as_i64(&args[0], "ec.gfx/shader")?;
            let kind = as_str(&args[1], "ec.gfx/shader")?;
            let x = as_i64(&args[2], "ec.gfx/shader")?.max(0) as usize;
            let y = as_i64(&args[3], "ec.gfx/shader")?.max(0) as usize;
            let w = as_i64(&args[4], "ec.gfx/shader")?.max(0) as usize;
            let h = as_i64(&args[5], "ec.gfx/shader")?.max(0) as usize;
            let uniforms = &args[6];
            let t0 = Instant::now();
            let mut st = state().lock().unwrap();
            if let Some(fb) = st.fbs.get_mut(&fid) {
                match kind.as_str() {
                    "aurora-mesh" => shader_aurora_mesh(fb, x, y, w, h, uniforms),
                    "frosted-glass" => shader_frosted_glass(fb, x, y, w, h, uniforms),
                    "focus-aura" => shader_focus_aura(fb, x, y, w, h, uniforms),
                    "frozen-tint" => shader_frozen_tint(fb, x, y, w, h, uniforms),
                    "night-light" => shader_night_light(fb, x, y, w, h, uniforms),
                    "radial-gauge" => shader_radial_gauge(fb, x, y, w, h, uniforms),
                    "prism-cursor" => shader_prism_cursor(fb, x, y, w, h, uniforms),
                    "glow-pill" => shader_glow_pill(fb, x, y, w, h, uniforms),
                    "crt" => shader_crt(fb, x, y, w, h, uniforms),
                    _ => return Err(format!("ec.gfx/shader: unknown shader :{kind}")),
                }
                fb.shader_us += t0.elapsed().as_micros() as u64;
            }
            Ok(Some(Value::bool(true)))
        }

        "ec.gfx/blit-shm" => {
            // (fb pool-id offset sw sh stride fmt dx dy cx cy cw ch)
            if args.len() != 13 {
                return Err("ec.gfx/blit-shm expects 13 args".into());
            }
            let fid = as_i64(&args[0], "ec.gfx/blit-shm")?;
            let pid = as_i64(&args[1], "ec.gfx/blit-shm")?;
            let offset = as_i64(&args[2], "ec.gfx/blit-shm")?.max(0) as usize;
            let sw = as_i64(&args[3], "ec.gfx/blit-shm")?.max(0) as usize;
            let sh = as_i64(&args[4], "ec.gfx/blit-shm")?.max(0) as usize;
            let stride = as_i64(&args[5], "ec.gfx/blit-shm")?.max(0) as usize;
            let fmt = as_i64(&args[6], "ec.gfx/blit-shm")? as u32;
            let dx = as_i64(&args[7], "ec.gfx/blit-shm")?;
            let dy = as_i64(&args[8], "ec.gfx/blit-shm")?;
            let cx = as_i64(&args[9], "ec.gfx/blit-shm")?;
            let cy = as_i64(&args[10], "ec.gfx/blit-shm")?;
            let cw = as_i64(&args[11], "ec.gfx/blit-shm")?;
            let ch = as_i64(&args[12], "ec.gfx/blit-shm")?;

            let t0 = Instant::now();
            let mut st = state().lock().unwrap();
            let pool_info = st.pools.get(&pid).map(|p| (p.ptr, p.size));
            if let (Some((ptr, psize)), Some(fb)) = (pool_info, st.fbs.get_mut(&fid)) {
                let clip_x0 = cx.max(0);
                let clip_y0 = cy.max(0);
                let clip_x1 = (cx + cw).min(fb.w as i64);
                let clip_y1 = (cy + ch).min(fb.h as i64);
                let opaque = fmt == 1; // WL_SHM_FORMAT_XRGB8888 = 1, ARGB8888 = 0
                for sy in 0..sh {
                    let py = dy + sy as i64;
                    if py < clip_y0 || py >= clip_y1 {
                        continue;
                    }
                    let src_row_off = offset + sy * stride;
                    if src_row_off + sw * 4 > psize {
                        break;
                    }
                    let dst_row = (py as usize) * fb.w;
                    let src_ptr = unsafe { ptr.add(src_row_off) as *const u32 };
                    let sx_start = (clip_x0 - dx).max(0) as usize;
                    let sx_end = (clip_x1 - dx).clamp(0, sw as i64) as usize;
                    if opaque && sx_end > sx_start {
                        let count = sx_end - sx_start;
                        let dst_start = dst_row + (dx + sx_start as i64) as usize;
                        let src_slice = unsafe { std::slice::from_raw_parts(src_ptr.add(sx_start), count) };
                        let dst_slice = &mut fb.pixels[dst_start..dst_start + count];
                        for (d, &sp) in dst_slice.iter_mut().zip(src_slice.iter()) {
                            *d = sp | 0xff000000;
                        }
                    } else {
                        for sx in sx_start..sx_end {
                            let px = (dx + sx as i64) as usize;
                            let sp = unsafe { *src_ptr.add(sx) };
                            fb.pixels[dst_row + px] = blend_over(fb.pixels[dst_row + px], sp);
                        }
                    }
                }
                fb.blit_us += t0.elapsed().as_micros() as u64;
            }
            Ok(Some(Value::bool(true)))
        }

        "ec.gfx/draw-text" => {
            if args.len() != 6 {
                return Err("ec.gfx/draw-text expects (fb x y text argb scale)".into());
            }
            let fid = as_i64(&args[0], "ec.gfx/draw-text")?;
            let x = as_i64(&args[1], "ec.gfx/draw-text")? as i32;
            let y = as_i64(&args[2], "ec.gfx/draw-text")? as i32;
            let text = as_str(&args[3], "ec.gfx/draw-text")?;
            let argb = as_i64(&args[4], "ec.gfx/draw-text")? as u32;
            let scale = as_i64(&args[5], "ec.gfx/draw-text")? as i32;
            if let Some(fb) = state().lock().unwrap().fbs.get_mut(&fid) {
                draw_text(fb, x, y, &text, argb, scale);
            }
            Ok(Some(Value::bool(true)))
        }

        "ec.gfx/draw-text-clipped" => {
            if args.len() != 10 {
                return Err("ec.gfx/draw-text-clipped expects (fb x y text argb scale cx cy cw ch)".into());
            }
            let fid = as_i64(&args[0], "ec.gfx/draw-text-clipped")?;
            let x = as_i64(&args[1], "ec.gfx/draw-text-clipped")? as i32;
            let y = as_i64(&args[2], "ec.gfx/draw-text-clipped")? as i32;
            let text = as_str(&args[3], "ec.gfx/draw-text-clipped")?;
            let argb = as_i64(&args[4], "ec.gfx/draw-text-clipped")? as u32;
            let scale = as_i64(&args[5], "ec.gfx/draw-text-clipped")? as i32;
            let cx = as_i64(&args[6], "ec.gfx/draw-text-clipped")? as i32;
            let cy = as_i64(&args[7], "ec.gfx/draw-text-clipped")? as i32;
            let cw = as_i64(&args[8], "ec.gfx/draw-text-clipped")? as i32;
            let ch = as_i64(&args[9], "ec.gfx/draw-text-clipped")? as i32;
            if let Some(fb) = state().lock().unwrap().fbs.get_mut(&fid) {
                draw_text_clipped(fb, x, y, &text, argb, scale, cx, cy, cw, ch);
            }
            Ok(Some(Value::bool(true)))
        }

        "ec.gfx/font-info" => {
            let (avail, list) = crate::ft_font::font_info();
            let mut m = Value::empty_map();
            for (k, p) in list {
                m = m.map_assoc(Value::keyword(&k), Value::string(&p));
            }
            Ok(Some(mk_map(vec![
                ("freetype?", Value::bool(avail)),
                ("fonts", m),
            ])))
        }

        "ec.gfx/load-font!" => {
            if args.len() != 2 {
                return Err("ec.gfx/load-font! expects (font-kind path)".into());
            }
            let kind = crate::ft_font::FontKind::parse(&as_str(&args[0], "ec.gfx/load-font!")?);
            let path = as_str(&args[1], "ec.gfx/load-font!")?;
            let ok = crate::ft_font::load_font(kind, &path)?;
            Ok(Some(Value::bool(ok)))
        }

        "ec.gfx/measure-text" => {
            if args.len() != 3 {
                return Err("ec.gfx/measure-text expects (text font-kind px)".into());
            }
            let text = as_str(&args[0], "ec.gfx/measure-text")?;
            let kind = crate::ft_font::FontKind::parse(&as_str(&args[1], "ec.gfx/measure-text")?);
            let px = as_i64(&args[2], "ec.gfx/measure-text")?.clamp(8, 160) as u32;
            let (w, h, asc, desc) = crate::ft_font::measure_text(&text, kind, px);
            Ok(Some(mk_map(vec![
                ("w", Value::int(w as i64)),
                ("h", Value::int(h as i64)),
                ("ascent", Value::int(asc as i64)),
                ("descent", Value::int(desc as i64)),
            ])))
        }

        "ec.gfx/draw-text-aa" => {
            if args.len() != 11 {
                return Err("ec.gfx/draw-text-aa expects (fb x y text argb font-kind px cx cy cw ch)".into());
            }
            let fid = as_i64(&args[0], "ec.gfx/draw-text-aa")?;
            let x = as_i64(&args[1], "ec.gfx/draw-text-aa")? as i32;
            let y = as_i64(&args[2], "ec.gfx/draw-text-aa")? as i32;
            let text = as_str(&args[3], "ec.gfx/draw-text-aa")?;
            let argb = as_i64(&args[4], "ec.gfx/draw-text-aa")? as u32;
            let kind = crate::ft_font::FontKind::parse(&as_str(&args[5], "ec.gfx/draw-text-aa")?);
            let px = as_i64(&args[6], "ec.gfx/draw-text-aa")?.clamp(8, 160) as u32;
            let cx = as_i64(&args[7], "ec.gfx/draw-text-aa")? as i32;
            let cy = as_i64(&args[8], "ec.gfx/draw-text-aa")? as i32;
            let cw = as_i64(&args[9], "ec.gfx/draw-text-aa")? as i32;
            let ch = as_i64(&args[10], "ec.gfx/draw-text-aa")? as i32;
            if let Some(fb) = state().lock().unwrap().fbs.get_mut(&fid) {
                let drew = crate::ft_font::draw_text_aa(
                    &mut fb.pixels, fb.w, fb.h, x, y, &text, argb, kind, px, cx, cy, cw, ch,
                );
                if !drew {
                    let sc = (px / 10).max(1) as i32;
                    draw_text_clipped(fb, x, y, &text, argb, sc, cx, cy, cw, ch);
                }
            }
            Ok(Some(Value::bool(true)))
        }

        // (ec.gfx/draw-stroke fb x0 y0 x1 y1 radius argb) -> [bx by bw bh] or nil
        "ec.gfx/draw-stroke" => {
            if args.len() != 7 {
                return Err("ec.gfx/draw-stroke expects (fb x0 y0 x1 y1 radius argb)".into());
            }
            let fid = as_i64(&args[0], "ec.gfx/draw-stroke")?;
            let x0 = as_f32(&args[1], "ec.gfx/draw-stroke")?;
            let y0 = as_f32(&args[2], "ec.gfx/draw-stroke")?;
            let x1 = as_f32(&args[3], "ec.gfx/draw-stroke")?;
            let y1 = as_f32(&args[4], "ec.gfx/draw-stroke")?;
            let radius = as_f32(&args[5], "ec.gfx/draw-stroke")?;
            let argb = as_i64(&args[6], "ec.gfx/draw-stroke")? as u32;
            if let Some(fb) = state().lock().unwrap().fbs.get_mut(&fid) {
                if let Some((bx, by, bw, bh)) = crate::ft_font::draw_stroke(
                    &mut fb.pixels, fb.w, fb.h, x0, y0, x1, y1, radius, argb,
                ) {
                    return Ok(Some(Value::vec(vec![
                        Value::int(bx as i64),
                        Value::int(by as i64),
                        Value::int(bw as i64),
                        Value::int(bh as i64),
                    ])));
                }
            }
            Ok(Some(Value::nil()))
        }

        // (ec.gfx/draw-circle fb cx cy radius argb) -> [bx by bw bh] or nil
        "ec.gfx/draw-circle" => {
            if args.len() != 5 {
                return Err("ec.gfx/draw-circle expects (fb cx cy radius argb)".into());
            }
            let fid = as_i64(&args[0], "ec.gfx/draw-circle")?;
            let cx = as_f32(&args[1], "ec.gfx/draw-circle")?;
            let cy = as_f32(&args[2], "ec.gfx/draw-circle")?;
            let radius = as_f32(&args[3], "ec.gfx/draw-circle")?;
            let argb = as_i64(&args[4], "ec.gfx/draw-circle")? as u32;
            if let Some(fb) = state().lock().unwrap().fbs.get_mut(&fid) {
                if let Some((bx, by, bw, bh)) = crate::ft_font::draw_circle(
                    &mut fb.pixels, fb.w, fb.h, cx, cy, radius, argb,
                ) {
                    return Ok(Some(Value::vec(vec![
                        Value::int(bx as i64),
                        Value::int(by as i64),
                        Value::int(bw as i64),
                        Value::int(bh as i64),
                    ])));
                }
            }
            Ok(Some(Value::nil()))
        }

        // (ec.gfx/blit-alpha fb x y w h alpha-bytes argb [cx cy cw ch]) -> bool
        // Native rationale: blends a pure-Enchant rasterized 8-bit coverage mask
        // into the framebuffer's contiguous ARGB slice in one pass.
        "ec.gfx/blit-alpha" => {
            if args.len() != 7 && args.len() != 11 {
                return Err("ec.gfx/blit-alpha expects (fb x y w h alpha-bytes argb [cx cy cw ch])".into());
            }
            let fid = as_i64(&args[0], "ec.gfx/blit-alpha")?;
            let x = as_i64(&args[1], "ec.gfx/blit-alpha")? as i32;
            let y = as_i64(&args[2], "ec.gfx/blit-alpha")? as i32;
            let w = as_i64(&args[3], "ec.gfx/blit-alpha")?.max(0) as usize;
            let h = as_i64(&args[4], "ec.gfx/blit-alpha")?.max(0) as usize;
            let argb = as_i64(&args[6], "ec.gfx/blit-alpha")? as u32;
            let owned_alpha: Vec<u8>;
            let alpha_slice: &[u8] = if let Some(b) = args[5].as_bytes() {
                b
            } else {
                owned_alpha = crate::host_ec::value_bytes(&args[5]);
                &owned_alpha
            };
            if w == 0 || h == 0 || alpha_slice.len() < w * h {
                return Ok(Some(Value::bool(false)));
            }
            if let Some(fb) = state().lock().unwrap().fbs.get_mut(&fid) {
                let (cx0, cy0, cw, ch) = if args.len() == 11 {
                    (
                        as_i64(&args[7], "ec.gfx/blit-alpha")? as i32,
                        as_i64(&args[8], "ec.gfx/blit-alpha")? as i32,
                        as_i64(&args[9], "ec.gfx/blit-alpha")? as i32,
                        as_i64(&args[10], "ec.gfx/blit-alpha")? as i32,
                    )
                } else {
                    (0, 0, fb.w as i32, fb.h as i32)
                };
                crate::ft_font::blit_alpha_mask(
                    &mut fb.pixels, fb.w, fb.h, x, y, w, h, alpha_slice, argb, cx0, cy0, cw, ch,
                );
                return Ok(Some(Value::bool(true)));
            }
            Ok(Some(Value::bool(false)))
        }

        // (ec.gfx/blit-run fb x y run argb cx cy cw ch) -> bool
        // Native rationale: composites a pure-Enchant shaped glyph run
        // `[[dx dy w h alpha-bytes] ...]` into the framebuffer under one lock.
        "ec.gfx/blit-run" => {
            if args.len() != 9 {
                return Err("ec.gfx/blit-run expects (fb x y run argb cx cy cw ch)".into());
            }
            let fid = as_i64(&args[0], "ec.gfx/blit-run")?;
            let x = as_i64(&args[1], "ec.gfx/blit-run")? as i32;
            let y = as_i64(&args[2], "ec.gfx/blit-run")? as i32;
            let argb = as_i64(&args[4], "ec.gfx/blit-run")? as u32;
            let cx0 = as_i64(&args[5], "ec.gfx/blit-run")? as i32;
            let cy0 = as_i64(&args[6], "ec.gfx/blit-run")? as i32;
            let cw = as_i64(&args[7], "ec.gfx/blit-run")? as i32;
            let ch = as_i64(&args[8], "ec.gfx/blit-run")? as i32;
            let items = match args[3].as_heap().map(|h| &h.payload) {
                Some(crate::value::HeapPayload::Vec(xs)) => xs,
                _ => return Err("ec.gfx/blit-run: run must be a vector".into()),
            };
            if let Some(fb) = state().lock().unwrap().fbs.get_mut(&fid) {
                for item in items {
                    if let Some(crate::value::HeapPayload::Vec(g)) = item.as_heap().map(|h| &h.payload) {
                        if g.len() >= 5 {
                            let dx = g[0].as_int().unwrap_or(0) as i32;
                            let dy = g[1].as_int().unwrap_or(0) as i32;
                            let gw = g[2].as_int().unwrap_or(0).max(0) as usize;
                            let gh = g[3].as_int().unwrap_or(0).max(0) as usize;
                            if let Some(alpha) = g[4].as_bytes() {
                                if gw > 0 && gh > 0 && alpha.len() >= gw * gh {
                                    crate::ft_font::blit_alpha_mask(
                                        &mut fb.pixels, fb.w, fb.h,
                                        x + dx, y + dy, gw, gh, alpha, argb, cx0, cy0, cw, ch,
                                    );
                                }
                            }
                        }
                    }
                }
                return Ok(Some(Value::bool(true)));
            }
            Ok(Some(Value::bool(false)))
        }

        "ec.gfx/drop-shadow" => {
            if !(12..=13).contains(&args.len()) {
                return Err("ec.gfx/drop-shadow expects (fb x y w h radius blur alpha cx cy cw ch [tint])".into());
            }
            let fid = as_i64(&args[0], "ec.gfx/drop-shadow")?;
            let x = as_i64(&args[1], "ec.gfx/drop-shadow")? as i32;
            let y = as_i64(&args[2], "ec.gfx/drop-shadow")? as i32;
            let w = as_i64(&args[3], "ec.gfx/drop-shadow")? as i32;
            let h = as_i64(&args[4], "ec.gfx/drop-shadow")? as i32;
            let radius = args[5].as_float().or_else(|| args[5].as_int().map(|n| n as f64)).unwrap_or(8.0) as f32;
            let blur = args[6].as_float().or_else(|| args[6].as_int().map(|n| n as f64)).unwrap_or(14.0) as f32;
            let alpha = as_i64(&args[7], "ec.gfx/drop-shadow")?.clamp(0, 255) as u8;
            let cx = as_i64(&args[8], "ec.gfx/drop-shadow")? as i32;
            let cy = as_i64(&args[9], "ec.gfx/drop-shadow")? as i32;
            let cw = as_i64(&args[10], "ec.gfx/drop-shadow")? as i32;
            let ch = as_i64(&args[11], "ec.gfx/drop-shadow")? as i32;
            let tint = match args.get(12) {
                Some(value) => as_i64(value, "ec.gfx/drop-shadow")? as u32,
                None => 0,
            };
            if let Some(fb) = state().lock().unwrap().fbs.get_mut(&fid) {
                crate::ft_font::draw_drop_shadow(
                    &mut fb.pixels, fb.w, fb.h, x, y, w, h, radius, blur, alpha, tint, cx, cy, cw, ch,
                );
            }
            Ok(Some(Value::bool(true)))
        }

        "ec.gfx/rounded-rect" => {
            if args.len() != 13 {
                return Err("ec.gfx/rounded-rect expects 13 args (fb x y w h radius fill border bw cx cy cw ch)".into());
            }
            let fid = as_i64(&args[0], "ec.gfx/rounded-rect")?;
            let x = as_i64(&args[1], "ec.gfx/rounded-rect")? as i32;
            let y = as_i64(&args[2], "ec.gfx/rounded-rect")? as i32;
            let w = as_i64(&args[3], "ec.gfx/rounded-rect")? as i32;
            let h = as_i64(&args[4], "ec.gfx/rounded-rect")? as i32;
            let radius = args[5].as_float().or_else(|| args[5].as_int().map(|n| n as f64)).unwrap_or(0.0) as f32;
            let fill = as_i64(&args[6], "ec.gfx/rounded-rect")? as u32;
            let border = as_i64(&args[7], "ec.gfx/rounded-rect")? as u32;
            let bw = args[8].as_float().or_else(|| args[8].as_int().map(|n| n as f64)).unwrap_or(0.0) as f32;
            let cx = as_i64(&args[9], "ec.gfx/rounded-rect")? as i32;
            let cy = as_i64(&args[10], "ec.gfx/rounded-rect")? as i32;
            let cw = as_i64(&args[11], "ec.gfx/rounded-rect")? as i32;
            let ch = as_i64(&args[12], "ec.gfx/rounded-rect")? as i32;
            if let Some(fb) = state().lock().unwrap().fbs.get_mut(&fid) {
                draw_rounded_rect_clipped(fb, x, y, w, h, radius, fill, border, bw, cx, cy, cw, ch);
            }
            Ok(Some(Value::bool(true)))
        }

        "ec.gfx/resize!" => {
            if args.len() != 3 {
                return Err("ec.gfx/resize! expects (fb w h)".into());
            }
            let fid = as_i64(&args[0], "ec.gfx/resize!")?;
            let w = as_i64(&args[1], "ec.gfx/resize!")?.max(1) as usize;
            let h = as_i64(&args[2], "ec.gfx/resize!")?.max(1) as usize;
            if let Some(fb) = state().lock().unwrap().fbs.get_mut(&fid) {
                fb.w = w;
                fb.h = h;
                fb.pixels.resize(w * h, 0xff14171d);
                return Ok(Some(Value::bool(true)));
            }
            Ok(Some(Value::bool(false)))
        }

        "ec.gfx/read-pixel" => {
            if args.len() != 3 {
                return Err("ec.gfx/read-pixel expects (fb x y)".into());
            }
            let fid = as_i64(&args[0], "ec.gfx/read-pixel")?;
            let x = as_i64(&args[1], "ec.gfx/read-pixel")? as usize;
            let y = as_i64(&args[2], "ec.gfx/read-pixel")? as usize;
            let st = state().lock().unwrap();
            if let Some(fb) = st.fbs.get(&fid) {
                if x < fb.w && y < fb.h {
                    return Ok(Some(Value::int(fb.pixels[y * fb.w + x] as i64)));
                }
            }
            Ok(Some(Value::nil()))
        }

        "ec.gfx/write-ppm" => {
            if args.len() != 2 {
                return Err("ec.gfx/write-ppm expects (fb path)".into());
            }
            let fid = as_i64(&args[0], "ec.gfx/write-ppm")?;
            let path = as_str(&args[1], "ec.gfx/write-ppm")?;
            let st = state().lock().unwrap();
            let fb = st.fbs.get(&fid).ok_or("ec.gfx/write-ppm: unknown fb")?;
            let mut out = Vec::with_capacity(32 + fb.w * fb.h * 3);
            use std::io::Write;
            let _ = write!(&mut out, "P6\n{} {}\n255\n", fb.w, fb.h);
            for &p in &fb.pixels {
                out.push(((p >> 16) & 0xff) as u8);
                out.push(((p >> 8) & 0xff) as u8);
                out.push((p & 0xff) as u8);
            }
            std::fs::write(&path, &out).map_err(|e| format!("ec.gfx/write-ppm: {}", e))?;
            Ok(Some(Value::bool(true)))
        }

        "ec.gfx/write-png" => {
            if args.len() != 2 {
                return Err("ec.gfx/write-png expects (fb path)".into());
            }
            let fid = as_i64(&args[0], "ec.gfx/write-png")?;
            let path = as_str(&args[1], "ec.gfx/write-png")?;
            let st = state().lock().unwrap();
            let fb = st.fbs.get(&fid).ok_or("ec.gfx/write-png: unknown fb")?;
            let png = encode_fb_png(fb.w as u32, fb.h as u32, &fb.pixels);
            std::fs::write(&path, &png).map_err(|e| format!("ec.gfx/write-png: {}", e))?;
            Ok(Some(Value::bool(true)))
        }

        "ec.gfx/load-gpu-ssbo!" => {
            if args.len() != 2 {
                return Err("ec.gfx/load-gpu-ssbo! expects (fb ssbo-id)".into());
            }
            let fid = as_i64(&args[0], "ec.gfx/load-gpu-ssbo!")?;
            let ssbo_id = as_i64(&args[1], "ec.gfx/load-gpu-ssbo!")? as u64;
            let t0 = Instant::now();
            let mut st = state().lock().unwrap();
            let fb = st.fbs.get_mut(&fid).ok_or("ec.gfx/load-gpu-ssbo!: unknown fb")?;
            let us = crate::runtime::vulkan_compute::read_u32_ssbo_into_slice(
                ssbo_id,
                0,
                &mut fb.pixels,
            )?;
            fb.shader_us += t0.elapsed().as_micros() as u64;
            Ok(Some(Value::float(us)))
        }

        // (copy-rect dst src x y w h): copy a region between two framebuffers
        // of the same size — restoring a composited layer under a moving cursor.
        "ec.gfx/copy-rect" => {
            if args.len() != 6 {
                return Err("ec.gfx/copy-rect expects (dst src x y w h)".into());
            }
            let dst = as_i64(&args[0], "ec.gfx/copy-rect")?;
            let src = as_i64(&args[1], "ec.gfx/copy-rect")?;
            let (x, y, w, h) = (
                as_i64(&args[2], "ec.gfx/copy-rect")?.max(0) as usize,
                as_i64(&args[3], "ec.gfx/copy-rect")?.max(0) as usize,
                as_i64(&args[4], "ec.gfx/copy-rect")?.max(0) as usize,
                as_i64(&args[5], "ec.gfx/copy-rect")?.max(0) as usize,
            );
            if dst == src {
                return Ok(Some(Value::bool(true)));
            }
            let mut st = state().lock().unwrap();
            // Take src out of the table so both framebuffers can be borrowed.
            let s = st.fbs.remove(&src).ok_or("ec.gfx/copy-rect: unknown src fb")?;
            let res = match st.fbs.get_mut(&dst) {
                None => Err("ec.gfx/copy-rect: unknown dst fb".to_string()),
                Some(d) if d.w != s.w || d.h != s.h => {
                    Err("ec.gfx/copy-rect: framebuffers differ in size".to_string())
                }
                Some(d) => {
                    let x1 = (x + w).min(s.w);
                    let y1 = (y + h).min(s.h);
                    if x < x1 {
                        for r in y.min(y1)..y1 {
                            let o = r * s.w;
                            d.pixels[o + x..o + x1].copy_from_slice(&s.pixels[o + x..o + x1]);
                        }
                    }
                    Ok(x < x1 && y < y1)
                }
            };
            st.fbs.insert(src, s);
            Ok(Some(Value::bool(res?)))
        }

        "ec.gfx/save-backdrop" => {
            if args.len() != 1 {
                return Err("ec.gfx/save-backdrop expects (fb)".into());
            }
            let fid = as_i64(&args[0], "ec.gfx/save-backdrop")?;
            if let Some(fb) = state().lock().unwrap().fbs.get_mut(&fid) {
                if fb.backdrop.len() != fb.pixels.len() {
                    fb.backdrop.resize(fb.pixels.len(), 0);
                }
                fb.backdrop.copy_from_slice(&fb.pixels);
            }
            Ok(Some(Value::bool(true)))
        }

        "ec.gfx/restore-backdrop" => {
            if args.len() != 1 {
                return Err("ec.gfx/restore-backdrop expects (fb)".into());
            }
            let fid = as_i64(&args[0], "ec.gfx/restore-backdrop")?;
            let t0 = Instant::now();
            let mut st = state().lock().unwrap();
            if let Some(fb) = st.fbs.get_mut(&fid) {
                if fb.backdrop.len() == fb.pixels.len() {
                    fb.pixels.copy_from_slice(&fb.backdrop);
                    fb.shader_us += t0.elapsed().as_micros() as u64;
                    return Ok(Some(Value::bool(true)));
                }
            }
            Ok(Some(Value::bool(false)))
        }

        "ec.gfx/stats" => {
            if args.len() != 1 {
                return Err("ec.gfx/stats expects (fb)".into());
            }
            let fid = as_i64(&args[0], "ec.gfx/stats")?;
            let mut st = state().lock().unwrap();
            if let Some(fb) = st.fbs.get_mut(&fid) {
                fb.frames += 1;
                let res = mk_map(vec![
                    ("w", Value::int(fb.w as i64)),
                    ("h", Value::int(fb.h as i64)),
                    ("shader-us", Value::int(fb.shader_us as i64)),
                    ("blit-us", Value::int(fb.blit_us as i64)),
                    ("frames", Value::int(fb.frames as i64)),
                ]);
                fb.shader_us = 0;
                fb.blit_us = 0;
                return Ok(Some(res));
            }
            Ok(Some(Value::nil()))
        }

        // ════════════════════════════════════════════════════════════════════
        // ec.rfb/* — Built-in RFB 3.8 VNC Server
        // ════════════════════════════════════════════════════════════════════
        "ec.rfb/listen" => {
            if args.len() != 1 {
                return Err("ec.rfb/listen expects (port)".into());
            }
            let port = as_i64(&args[0], "ec.rfb/listen")? as u16;
            let fd = unsafe { make_tcp_nb_cloexec() };
            if fd < 0 {
                return Err(format!("ec.rfb/listen socket failed: errno={}", errno()));
            }
            let one: i32 = 1;
            unsafe {
                setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one as *const i32 as *const core::ffi::c_void, 4);
            }
            let addr = make_sockaddr_in(port);
            if unsafe { bind(fd, &addr as *const SockAddrIn as *const core::ffi::c_void, std::mem::size_of::<SockAddrIn>() as u32) } < 0 {
                let e = errno();
                unsafe { close(fd) };
                return Err(format!("ec.rfb/listen bind failed: errno={e}"));
            }
            if unsafe { listen(fd, 16) } < 0 {
                let e = errno();
                unsafe { close(fd) };
                return Err(format!("ec.rfb/listen listen failed: errno={e}"));
            }
            Ok(Some(Value::int(fd as i64)))
        }

        "ec.rfb/accept" => {
            if args.len() != 3 {
                return Err("ec.rfb/accept expects (listen-fd w h)".into());
            }
            let lfd = as_i64(&args[0], "ec.rfb/accept")? as RawFd;
            let w = as_i64(&args[1], "ec.rfb/accept")? as usize;
            let h = as_i64(&args[2], "ec.rfb/accept")? as usize;
            let cfd = unsafe { accept_nb_cloexec(lfd) };
            if cfd < 0 {
                return Ok(Some(Value::nil()));
            }
            let one: i32 = 1;
            unsafe {
                setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &one as *const i32 as *const core::ffi::c_void, 4);
            }
            let mut client = RfbClient {
                fd: cfd,
                stage: RfbStage::WaitVersion,
                in_buf: Vec::new(),
                out_buf: VecDeque::new(),
                prev_pixels: Vec::new(),
                fb_w: w,
                fb_h: h,
                update_requested: false,
                supports_rre: false,
                supports_zlib: false,
                zlib_started: false,
                swap_rb: false,
                closed: false,
            };
            client.out_buf.extend(b"RFB 003.008\n");
            rfb_flush(&mut client);
            let mut st = state().lock().unwrap();
            let cid = st.next_rfb_id;
            st.next_rfb_id += 1;
            st.rfb_clients.insert(cid, client);
            Ok(Some(mk_map(vec![
                ("id", Value::int(cid)),
                ("fd", Value::int(cfd as i64)),
            ])))
        }

        "ec.rfb/poll-events" => {
            if args.len() != 1 {
                return Err("ec.rfb/poll-events expects (cid)".into());
            }
            let cid = as_i64(&args[0], "ec.rfb/poll-events")?;
            let mut st = state().lock().unwrap();
            let c = match st.rfb_clients.get_mut(&cid) {
                Some(c) => c,
                None => return Ok(Some(Value::vec(vec![mk_map(vec![("type", Value::keyword("closed"))])]))),
            };
            let mut tmp = [0u8; 4096];
            loop {
                let n = unsafe { recv(c.fd, tmp.as_mut_ptr(), tmp.len(), MSG_DONTWAIT) };
                if n > 0 {
                    c.in_buf.extend_from_slice(&tmp[..(n as usize)]);
                } else if n == 0 {
                    c.closed = true;
                    break;
                } else {
                    if errno() != EAGAIN {
                        c.closed = true;
                    }
                    break;
                }
            }

            let mut events = Vec::new();
            loop {
                match c.stage {
                    RfbStage::WaitVersion => {
                        if c.in_buf.len() < 12 {
                            break;
                        }
                        if !c.in_buf.starts_with(b"RFB ") {
                            c.closed = true;
                            break;
                        }
                        c.in_buf.drain(..12);
                        // 1 security type: None (1)
                        c.out_buf.extend(&[1u8, 1u8]);
                        c.stage = RfbStage::WaitSecType;
                    }
                    RfbStage::WaitSecType => {
                        if c.in_buf.is_empty() {
                            break;
                        }
                        c.in_buf.drain(..1);
                        // SecurityResult: OK (0u32)
                        c.out_buf.extend(&[0u8, 0, 0, 0]);
                        c.stage = RfbStage::WaitClientInit;
                    }
                    RfbStage::WaitClientInit => {
                        if c.in_buf.is_empty() {
                            break;
                        }
                        c.in_buf.drain(..1);
                        rfb_push_server_init(c);
                        c.stage = RfbStage::Ready;
                        events.push(mk_map(vec![("type", Value::keyword("ready"))]));
                    }
                    RfbStage::Ready => {
                        if c.in_buf.is_empty() {
                            break;
                        }
                        match c.in_buf[0] {
                            0 => {
                                // SetPixelFormat (20 bytes): byte 14=red_shift, 15=green_shift, 16=blue_shift
                                if c.in_buf.len() < 20 { break; }
                                let r_shift = c.in_buf[14];
                                let b_shift = c.in_buf[16];
                                c.swap_rb = r_shift == 0 && b_shift == 16;
                                c.in_buf.drain(..20);
                            }
                            2 => {
                                // SetEncodings (4 + 4*n bytes)
                                if c.in_buf.len() < 4 { break; }
                                let n = u16::from_be_bytes([c.in_buf[2], c.in_buf[3]]) as usize;
                                if c.in_buf.len() < 4 + n * 4 { break; }
                                for i in 0..n {
                                    let off = 4 + i * 4;
                                    let enc = i32::from_be_bytes([c.in_buf[off], c.in_buf[off+1], c.in_buf[off+2], c.in_buf[off+3]]);
                                    if enc == 2 {
                                        c.supports_rre = true;
                                    } else if enc == 6 {
                                        c.supports_zlib = true;
                                    }
                                }
                                c.in_buf.drain(..(4 + n * 4));
                            }
                            3 => {
                                // FramebufferUpdateRequest (10 bytes)
                                if c.in_buf.len() < 10 { break; }
                                let inc = c.in_buf[1] != 0;
                                c.in_buf.drain(..10);
                                c.update_requested = true;
                                if !inc {
                                    c.prev_pixels.clear();
                                }
                                events.push(mk_map(vec![
                                    ("type", Value::keyword("fb-req")),
                                    ("inc", Value::bool(inc)),
                                ]));
                            }
                            4 => {
                                // KeyEvent (8 bytes)
                                if c.in_buf.len() < 8 { break; }
                                let down = c.in_buf[1] != 0;
                                let ks = u32::from_be_bytes([c.in_buf[4], c.in_buf[5], c.in_buf[6], c.in_buf[7]]);
                                c.in_buf.drain(..8);
                                let kc = keysym_to_evdev(ks);
                                events.push(mk_map(vec![
                                    ("type", Value::keyword("key")),
                                    ("down", Value::bool(down)),
                                    ("keysym", Value::int(ks as i64)),
                                    ("keycode", Value::int(kc as i64)),
                                ]));
                            }
                            5 => {
                                // PointerEvent (6 bytes)
                                if c.in_buf.len() < 6 { break; }
                                let mask = c.in_buf[1];
                                let x = u16::from_be_bytes([c.in_buf[2], c.in_buf[3]]) as i64;
                                let y = u16::from_be_bytes([c.in_buf[4], c.in_buf[5]]) as i64;
                                c.in_buf.drain(..6);
                                events.push(mk_map(vec![
                                    ("type", Value::keyword("pointer")),
                                    ("mask", Value::int(mask as i64)),
                                    ("x", Value::int(x)),
                                    ("y", Value::int(y)),
                                ]));
                            }
                            6 => {
                                // ClientCutText (8 + len)
                                if c.in_buf.len() < 8 { break; }
                                let len = u32::from_be_bytes([c.in_buf[4], c.in_buf[5], c.in_buf[6], c.in_buf[7]]) as usize;
                                if c.in_buf.len() < 8 + len { break; }
                                c.in_buf.drain(..(8 + len));
                            }
                            _ => {
                                c.closed = true;
                                break;
                            }
                        }
                    }
                }
            }
            rfb_flush(c);
            if c.closed {
                let fd = c.fd;
                st.rfb_clients.remove(&cid);
                unsafe { close(fd) };
                events.push(mk_map(vec![("type", Value::keyword("closed"))]));
            }
            Ok(Some(Value::vec(events)))
        }

        "ec.rfb/send-frame" => {
            if args.len() != 2 {
                return Err("ec.rfb/send-frame expects (cid fb-id)".into());
            }
            let cid = as_i64(&args[0], "ec.rfb/send-frame")?;
            let fid = as_i64(&args[1], "ec.rfb/send-frame")?;
            let mut st = state().lock().unwrap();
            let st_ref = &mut *st;
            let fb = match st_ref.fbs.get(&fid) {
                Some(f) => f,
                None => return Ok(Some(Value::bool(false))),
            };
            let c = match st_ref.rfb_clients.get_mut(&cid) {
                Some(c) => c,
                None => return Ok(Some(Value::bool(false))),
            };
            rfb_flush(c);
            if c.stage != RfbStage::Ready || !c.update_requested || c.out_buf.len() > 2 * 1024 * 1024 {
                return Ok(Some(Value::bool(false)));
            }
            // 64x64 Dirty-Tile Coalescing + Solid-Tile RRE (encoding 2 = 820x smaller!)
            let w = fb.w;
            let h = fb.h;
            let full_refresh = c.prev_pixels.len() != fb.pixels.len();
            if full_refresh {
                c.prev_pixels.resize(fb.pixels.len(), 0);
            }
            const TILE: usize = 64;
            let mut rects: Vec<(usize, usize, usize, usize, Option<u32>)> = Vec::new();
            let mut ty = 0usize;
            while ty < h {
                let th = TILE.min(h - ty);
                let mut tx = 0usize;
                while tx < w {
                    let tw = TILE.min(w - tx);
                    let mut dirty = full_refresh;
                    if !dirty {
                        for y in ty..(ty + th) {
                            let row = y * w;
                            if fb.pixels[row + tx..row + tx + tw] != c.prev_pixels[row + tx..row + tx + tw] {
                                dirty = true;
                                break;
                            }
                        }
                    }
                    if dirty {
                        let first_px = fb.pixels[ty * w + tx];
                        let mut solid = c.supports_rre;
                        for y in ty..(ty + th) {
                            let row = y * w;
                            let src = &fb.pixels[row + tx..row + tx + tw];
                            c.prev_pixels[row + tx..row + tx + tw].copy_from_slice(src);
                            if solid && src.iter().any(|&p| p != first_px) {
                                solid = false;
                            }
                        }
                        if solid {
                            rects.push((tx, ty, tw, th, Some(first_px)));
                        } else if let Some(last) = rects.last_mut() {
                            // Horizontally coalesce adjacent non-solid tiles on the same row
                            if last.4.is_none() && last.1 == ty && last.3 == th && last.0 + last.2 == tx {
                                last.2 += tw;
                            } else {
                                rects.push((tx, ty, tw, th, None));
                            }
                        } else {
                            rects.push((tx, ty, tw, th, None));
                        }
                    }
                    tx += TILE;
                }
                ty += TILE;
            }
            if rects.is_empty() {
                return Ok(Some(Value::bool(false)));
            }
            let nrects = rects.len() as u16;
            c.out_buf.extend(&[0u8, 0]);
            c.out_buf.extend(&nrects.to_be_bytes());
            for (rx, ry, rw, rh, solid_px) in rects {
                c.out_buf.extend(&(rx as u16).to_be_bytes());
                c.out_buf.extend(&(ry as u16).to_be_bytes());
                c.out_buf.extend(&(rw as u16).to_be_bytes());
                c.out_buf.extend(&(rh as u16).to_be_bytes());
                #[inline(always)]
                fn px_out(p: u32, swap_rb: bool) -> u32 {
                    if swap_rb {
                        (p & 0xff00_ff00) | ((p & 0x00ff_0000) >> 16) | ((p & 0x0000_00ff) << 16)
                    } else {
                        p
                    }
                }
                if let Some(bg) = solid_px {
                    c.out_buf.extend(&2i32.to_be_bytes()); // RRE encoding = 2 (0 subrects)
                    c.out_buf.extend(&0u32.to_be_bytes());
                    c.out_buf.extend(&px_out(bg, c.swap_rb).to_le_bytes());
                } else if c.supports_zlib {
                    let mut raw_strip = Vec::with_capacity(rw * rh * 4);
                    for y in ry..(ry + rh) {
                        let row = y * w;
                        let slice = &fb.pixels[row + rx..row + rx + rw];
                        if c.swap_rb {
                            for &p in slice {
                                raw_strip.extend_from_slice(&px_out(p, true).to_le_bytes());
                            }
                        } else {
                            let byte_slice = unsafe {
                                std::slice::from_raw_parts(slice.as_ptr() as *const u8, slice.len() * 4)
                            };
                            raw_strip.extend_from_slice(byte_slice);
                        }
                    }
                    let comp = rfb_zlib_compress_rect(&raw_strip, !c.zlib_started);
                    c.zlib_started = true;
                    c.out_buf.extend(&6i32.to_be_bytes()); // Zlib encoding = 6
                    c.out_buf.extend(&(comp.len() as u32).to_be_bytes());
                    c.out_buf.extend(&comp);
                } else {
                    c.out_buf.extend(&0i32.to_be_bytes()); // Raw encoding = 0
                    for y in ry..(ry + rh) {
                        let row = y * w;
                        let slice = &fb.pixels[row + rx..row + rx + rw];
                        if c.swap_rb {
                            for &p in slice {
                                c.out_buf.extend(&px_out(p, true).to_le_bytes());
                            }
                        } else {
                            let byte_slice = unsafe {
                                std::slice::from_raw_parts(slice.as_ptr() as *const u8, slice.len() * 4)
                            };
                            c.out_buf.extend(byte_slice);
                        }
                    }
                }
            }
            c.update_requested = false;
            rfb_flush(c);
            Ok(Some(Value::bool(true)))
        }

        "ec.rfb/flush" => {
            if args.len() != 1 {
                return Err("ec.rfb/flush expects (cid)".into());
            }
            let cid = as_i64(&args[0], "ec.rfb/flush")?;
            let mut st = state().lock().unwrap();
            if let Some(c) = st.rfb_clients.get_mut(&cid) {
                rfb_flush(c);
                return Ok(Some(Value::bool(!c.out_buf.is_empty())));
            }
            Ok(Some(Value::bool(false)))
        }

        // ════════════════════════════════════════════════════════════════════
        // ec.ws/* — Native Wayland-Damage Delta WebSocket Server (Zero websockify!)
        // ════════════════════════════════════════════════════════════════════
        "ec.ws/listen" => {
            if args.is_empty() || args.len() > 2 {
                return Err("ec.ws/listen expects (port [ipv4-address])".into());
            }
            let port = as_i64(&args[0], "ec.ws/listen")? as u16;
            let host_ip = match args.get(1) {
                Some(h) if !h.is_nil() => ipv4_addr(&as_str(h, "ec.ws/listen")?)
                    .ok_or("ec.ws/listen: expected an IPv4 address like 127.0.0.1")?,
                _ => 0,
            };
            let fd = unsafe { make_tcp_nb_cloexec() };
            if fd < 0 { return Err(format!("ec.ws/listen socket failed: errno={}", errno())); }
            let one: i32 = 1;
            unsafe { setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one as *const i32 as *const core::ffi::c_void, 4); }
            let addr = make_sockaddr_in_addr(port, host_ip);
            if unsafe { bind(fd, &addr as *const SockAddrIn as *const core::ffi::c_void, std::mem::size_of::<SockAddrIn>() as u32) } < 0 {
                let e = errno(); unsafe { close(fd) }; return Err(format!("ec.ws/listen bind failed: errno={e}"));
            }
            if unsafe { listen(fd, 16) } < 0 {
                let e = errno(); unsafe { close(fd) }; return Err(format!("ec.ws/listen listen failed: errno={e}"));
            }
            Ok(Some(Value::int(fd as i64)))
        }

        "ec.ws/accept" => {
            if args.len() != 1 { return Err("ec.ws/accept expects (listen-fd)".into()); }
            let lfd = as_i64(&args[0], "ec.ws/accept")? as RawFd;
            let cfd = unsafe { accept_nb_cloexec(lfd) };
            if cfd < 0 { return Ok(Some(Value::nil())); }
            let one: i32 = 1;
            unsafe { setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &one as *const i32 as *const core::ffi::c_void, 4); }
            let mut st = state().lock().unwrap();
            let cid = st.next_ws_id;
            st.next_ws_id += 1;
            st.ws_clients.insert(cid, WsClient { fd: cfd, upgraded: false, in_buf: Vec::new(), out_buf: VecDeque::new(), closed: false });
            Ok(Some(mk_map(vec![("id", Value::int(cid)), ("fd", Value::int(cfd as i64))])))
        }

        "ec.ws/poll" => {
            if args.is_empty() || args.len() > 2 { return Err("ec.ws/poll expects (cid [serve-http?])".into()); }
            let cid = as_i64(&args[0], "ec.ws/poll")?;
            let serve_http = args.get(1).map(|v| v.is_truthy()).unwrap_or(false);
            let mut st = state().lock().unwrap();
            let c = match st.ws_clients.get_mut(&cid) {
                Some(c) => c,
                None => return Ok(Some(Value::vec(vec![mk_map(vec![("type", Value::keyword("closed"))])]))),
            };
            let mut tmp = [0u8; 8192];
            loop {
                let n = unsafe { recv(c.fd, tmp.as_mut_ptr(), tmp.len(), MSG_DONTWAIT) };
                if n > 0 { c.in_buf.extend_from_slice(&tmp[..(n as usize)]); }
                else if n == 0 { c.closed = true; break; }
                else { if errno() != EAGAIN { c.closed = true; } break; }
            }
            let mut events = Vec::new();
            if !c.upgraded {
                if let Some(pos) = c.in_buf.windows(4).position(|w| w == b"\r\n\r\n") {
                    let req = String::from_utf8_lossy(&c.in_buf[..pos]).to_string();
                    c.in_buf.drain(..(pos + 4));
                    let mut key = String::new();
                    for line in req.lines() {
                        if let Some(rest) = line.strip_prefix("Sec-WebSocket-Key:").or_else(|| line.strip_prefix("sec-websocket-key:")) {
                            key = rest.trim().to_string();
                        }
                    }
                    if !key.is_empty() {
                        let mut concat = key.into_bytes();
                        concat.extend_from_slice(b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
                        let accept = b64_encode(&sha1_digest(&concat));
                        let resp = format!(
                            "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {accept}\r\n\r\n"
                        );
                        c.out_buf.extend(resp.as_bytes());
                        ws_flush(c);
                        c.upgraded = true;
                        events.push(mk_map(vec![("type", Value::keyword("ready"))]));
                    } else if serve_http {
                        let first = req.lines().next().unwrap_or("");
                        let mut parts = first.split_whitespace();
                        let method = parts.next().unwrap_or("GET");
                        let path = parts.next().unwrap_or("/");
                        events.push(mk_map(vec![
                            ("type", Value::keyword("http")),
                            ("method", Value::string(method)),
                            ("path", Value::string(path)),
                        ]));
                    } else {
                        c.closed = true;
                    }
                }
            }
            if c.upgraded {
                loop {
                    if c.in_buf.len() < 2 { break; }
                    let opcode = c.in_buf[0] & 0x0f;
                    let masked = (c.in_buf[1] & 0x80) != 0;
                    let mut plen = (c.in_buf[1] & 0x7f) as usize;
                    let mut off = 2usize;
                    if plen == 126 {
                        if c.in_buf.len() < 4 { break; }
                        plen = u16::from_be_bytes([c.in_buf[2], c.in_buf[3]]) as usize;
                        off = 4;
                    } else if plen == 127 {
                        if c.in_buf.len() < 10 { break; }
                        plen = u64::from_be_bytes(c.in_buf[2..10].try_into().unwrap()) as usize;
                        off = 10;
                    }
                    let mask_len = if masked { 4 } else { 0 };
                    if c.in_buf.len() < off + mask_len + plen { break; }
                    let mask = if masked { [c.in_buf[off], c.in_buf[off+1], c.in_buf[off+2], c.in_buf[off+3]] } else { [0; 4] };
                    let mut payload = c.in_buf[off + mask_len..off + mask_len + plen].to_vec();
                    if masked {
                        for (i, b) in payload.iter_mut().enumerate() { *b ^= mask[i & 3]; }
                    }
                    c.in_buf.drain(..(off + mask_len + plen));
                    match opcode {
                        1 => { // Text
                            let txt = String::from_utf8_lossy(&payload).to_string();
                            events.push(mk_map(vec![("type", Value::keyword("msg")), ("text", Value::string(&txt))]));
                        }
                        8 => { c.closed = true; break; }
                        9 => { ws_queue_frame(c, 10, &payload); } // Pong
                        _ => {}
                    }
                }
            }
            ws_flush(c);
            if c.closed {
                let fd = c.fd;
                st.ws_clients.remove(&cid);
                unsafe { close(fd) };
                events.push(mk_map(vec![("type", Value::keyword("closed"))]));
            }
            Ok(Some(Value::vec(events)))
        }

        "ec.ws/send-text" => {
            if args.len() != 2 { return Err("ec.ws/send-text expects (cid text)".into()); }
            let cid = as_i64(&args[0], "ec.ws/send-text")?;
            let txt = as_str(&args[1], "ec.ws/send-text")?;
            let mut st = state().lock().unwrap();
            if let Some(c) = st.ws_clients.get_mut(&cid) {
                if c.upgraded && c.out_buf.len() < 4 * 1024 * 1024 {
                    ws_queue_frame(c, 1, txt.as_bytes());
                    return Ok(Some(Value::bool(true)));
                }
            }
            Ok(Some(Value::bool(false)))
        }

        "ec.ws/send-damage" => {
            // (cid wid pool-id offset sw sh stride fmt dx dy dw dh)
            if args.len() != 12 { return Err("ec.ws/send-damage expects 12 args".into()); }
            let cid = as_i64(&args[0], "ec.ws/send-damage")?;
            let wid = as_str(&args[1], "ec.ws/send-damage")?;
            let pid = as_i64(&args[2], "ec.ws/send-damage")?;
            let offset = as_i64(&args[3], "ec.ws/send-damage")?.max(0) as usize;
            let sw = as_i64(&args[4], "ec.ws/send-damage")?.max(0) as usize;
            let sh = as_i64(&args[5], "ec.ws/send-damage")?.max(0) as usize;
            let stride = as_i64(&args[6], "ec.ws/send-damage")?.max(0) as usize;
            let fmt = as_i64(&args[7], "ec.ws/send-damage")? as u32;
            let dx = (as_i64(&args[8], "ec.ws/send-damage")?.max(0) as usize).min(sw);
            let dy = (as_i64(&args[9], "ec.ws/send-damage")?.max(0) as usize).min(sh);
            let dw = (as_i64(&args[10], "ec.ws/send-damage")?.max(0) as usize).min(sw.saturating_sub(dx));
            let dh = (as_i64(&args[11], "ec.ws/send-damage")?.max(0) as usize).min(sh.saturating_sub(dy));
            if dw == 0 || dh == 0 {
                return Ok(Some(mk_map(vec![("raw", Value::int(0)), ("wire", Value::int(0))])));
            }
            let mut st = state().lock().unwrap();
            let pool_info = st.pools.get(&pid).map(|p| (p.ptr, p.size));
            let upgraded = st.ws_clients.get(&cid).map(|c| c.upgraded && c.out_buf.len() < 4 * 1024 * 1024).unwrap_or(false);
            if let (Some((ptr, psize)), true) = (pool_info, upgraded) {
                let opaque = fmt == 1;
                let mut rgba = Vec::with_capacity(dw * dh * 4);
                for row_i in 0..dh {
                    let sy = dy + row_i;
                    let src_off = offset + sy * stride + dx * 4;
                    if src_off + dw * 4 > psize { break; }
                    let src_ptr = unsafe { ptr.add(src_off) as *const u32 };
                    let slice = unsafe { std::slice::from_raw_parts(src_ptr, dw) };
                    for &p in slice {
                        // wl_shm BGRA -> browser Canvas RGBA directly!
                        let r = ((p >> 16) & 0xff) as u8;
                        let g = ((p >> 8) & 0xff) as u8;
                        let b = (p & 0xff) as u8;
                        let a = if opaque { 255u8 } else { ((p >> 24) & 0xff) as u8 };
                        rgba.extend_from_slice(&[r, g, b, a]);
                    }
                }
                let raw_len = rgba.len();
                let comp = deflate_raw_final(&rgba);
                let wid_b = wid.as_bytes();
                let mut pkt = Vec::with_capacity(14 + wid_b.len() + comp.len());
                pkt.push(1u8); // packet type 1 = Wayland surface damage delta
                pkt.push(wid_b.len() as u8);
                pkt.extend_from_slice(wid_b);
                pkt.extend_from_slice(&(sw as u16).to_be_bytes());
                pkt.extend_from_slice(&(sh as u16).to_be_bytes());
                pkt.extend_from_slice(&(dx as u16).to_be_bytes());
                pkt.extend_from_slice(&(dy as u16).to_be_bytes());
                pkt.extend_from_slice(&(dw as u16).to_be_bytes());
                pkt.extend_from_slice(&(dh as u16).to_be_bytes());
                pkt.extend_from_slice(&comp);
                let wire_len = pkt.len();
                if let Some(c) = st.ws_clients.get_mut(&cid) {
                    ws_queue_frame(c, 2, &pkt); // Binary frame
                }
                return Ok(Some(mk_map(vec![("raw", Value::int(raw_len as i64)), ("wire", Value::int(wire_len as i64))])));
            }
            Ok(Some(mk_map(vec![("raw", Value::int(0)), ("wire", Value::int(0))])))
        }

        "ec.ws/send-http" => {
            if args.len() != 4 { return Err("ec.ws/send-http expects (cid status content-type body)".into()); }
            let cid = as_i64(&args[0], "ec.ws/send-http")?;
            let status = as_i64(&args[1], "ec.ws/send-http")?;
            let ctype = as_str(&args[2], "ec.ws/send-http")?;
            let body_bytes: Vec<u8> = if let Some(b) = args[3].as_bytes() {
                b.to_vec()
            } else {
                as_str(&args[3], "ec.ws/send-http")?.into_bytes()
            };
            let reason = match status {
                200 => "OK",
                404 => "Not Found",
                400 => "Bad Request",
                _ => "OK",
            };
            let head = format!(
                "HTTP/1.1 {status} {reason}\r\nContent-Type: {ctype}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                body_bytes.len()
            );
            let mut st = state().lock().unwrap();
            if let Some(c) = st.ws_clients.get_mut(&cid) {
                c.out_buf.extend(head.as_bytes());
                c.out_buf.extend(&body_bytes);
                ws_flush(c);
                return Ok(Some(Value::bool(true)));
            }
            Ok(Some(Value::bool(false)))
        }

        "ec.ws/send-frame" => {
            // (ec.ws/send-frame cid fb x y w h [:grey|:rgb])
            if args.len() != 6 && args.len() != 7 {
                return Err("ec.ws/send-frame expects (cid fb x y w h [:grey|:rgb])".into());
            }
            let cid = as_i64(&args[0], "ec.ws/send-frame")?;
            let fid = as_i64(&args[1], "ec.ws/send-frame")?;
            let x = as_i64(&args[2], "ec.ws/send-frame")?.max(0) as usize;
            let y = as_i64(&args[3], "ec.ws/send-frame")?.max(0) as usize;
            let w = as_i64(&args[4], "ec.ws/send-frame")?.max(0) as usize;
            let h = as_i64(&args[5], "ec.ws/send-frame")?.max(0) as usize;
            let rgb_mode = args.get(6).map(|v| {
                as_str(v, "ec.ws/send-frame").map(|s| s.trim_start_matches(':') == "rgb").unwrap_or(false)
            }).unwrap_or(false);
            let mut st = state().lock().unwrap();
            let upgraded = st.ws_clients.get(&cid).map(|c| c.upgraded && c.out_buf.len() < 4 * 1024 * 1024).unwrap_or(false);
            let payload = if upgraded {
                st.fbs.get(&fid).and_then(|fb| {
                    let x1 = (x + w).min(fb.w);
                    let y1 = (y + h).min(fb.h);
                    if x >= x1 || y >= y1 {
                        return None;
                    }
                    let cw = x1 - x;
                    let ch = y1 - y;
                    let raw = if rgb_mode {
                        let mut out = Vec::with_capacity(cw * ch * 3);
                        for row in y..y1 {
                            for &p in &fb.pixels[row * fb.w + x..row * fb.w + x1] {
                                out.push(((p >> 16) & 0xff) as u8);
                                out.push(((p >> 8) & 0xff) as u8);
                                out.push((p & 0xff) as u8);
                            }
                        }
                        out
                    } else {
                        let mut out = Vec::with_capacity(cw * ch);
                        for row in y..y1 {
                            for &p in &fb.pixels[row * fb.w + x..row * fb.w + x1] {
                                let r = ((p >> 16) & 0xff) as u16;
                                let g = ((p >> 8) & 0xff) as u16;
                                let b = (p & 0xff) as u16;
                                out.push(((r * 77 + g * 150 + b * 29) >> 8) as u8);
                            }
                        }
                        out
                    };
                    let comp = deflate_raw_final(&raw);
                    let mut pkt = Vec::with_capacity(8 + comp.len());
                    pkt.extend_from_slice(&(x as u16).to_le_bytes());
                    pkt.extend_from_slice(&(y as u16).to_le_bytes());
                    pkt.extend_from_slice(&(cw as u16).to_le_bytes());
                    pkt.extend_from_slice(&(ch as u16).to_le_bytes());
                    pkt.extend_from_slice(&comp);
                    Some(pkt)
                })
            } else {
                None
            };
            if let Some(pkt) = payload {
                if let Some(c) = st.ws_clients.get_mut(&cid) {
                    ws_queue_frame(c, 2, &pkt);
                    return Ok(Some(Value::bool(true)));
                }
            }
            Ok(Some(Value::bool(false)))
        }

        "ec.ws/flush" => {
            if args.len() != 1 { return Err("ec.ws/flush expects (cid)".into()); }
            let cid = as_i64(&args[0], "ec.ws/flush")?;
            let mut st = state().lock().unwrap();
            if let Some(c) = st.ws_clients.get_mut(&cid) {
                ws_flush(c);
                return Ok(Some(Value::bool(!c.out_buf.is_empty())));
            }
            Ok(Some(Value::bool(false)))
        }

        _ => Ok(None),
    }
}
