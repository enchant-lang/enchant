//! `ec.rm/*` — reMarkable Xochitl-grade EPD display and evdev input transport.
//!
//! Native rationale: Direct reMarkable EPD display control requires Linux
//! `SOCK_SEQPACKET` + POSIX shared memory (AppLoad `qtfb`), Linux `fbdev`
//! `MXCFB_SEND_UPDATE` ioctls (`/dev/fb0` on rM1 or rM2 via `rm2fb-client`),
//! or SysV IPC shared memory + message queue (`/swtfb.01` for `rm2fb-server`
//! on rM2), and stylus/touch hardware arrives via Linux `evdev` ioctls
//! (`EVIOCGNAME`, `EVIOCGBIT`, `EVIOCGABS`). This module contains only that
//! thin OS/wire transport, fast pixel/dither blitting, and raw input reading;
//! scene diffing, waveform scheduling, Bullet Journal, ink, and UI live in
//! Enchant (`apps/remarkable/src/remarkable/`).
//!
//! Zero external crates. Every wire struct is `repr(C)` so its layout matches
//! Linux / AppLoad / rm2fb C ABIs on armv7 (rM1/rM2), aarch64 (Paper Pro),
//! and x86_64 (host tests / simulator).

#[cfg(not(target_os = "linux"))]
pub fn dispatch(
    name: &str,
    _args: &[crate::value::Value],
) -> Result<Option<crate::value::Value>, String> {
    if name.starts_with("ec.rm/") {
        return Err(format!("{name}: only supported on Linux"));
    }
    Ok(None)
}

#[cfg(target_os = "linux")]
mod linux_impl {
    use crate::host_ec::value_to_string_loose;
    use crate::value::Value;
    use std::collections::HashMap;
    use std::ffi::{c_char, c_int, c_long, c_ulong, c_void, CString};
    use std::sync::{Mutex, OnceLock};

    extern "C" {
        fn socket(domain: c_int, ty: c_int, protocol: c_int) -> c_int;
        fn connect(fd: c_int, addr: *const c_void, len: u32) -> c_int;
        fn send(fd: c_int, buf: *const u8, len: usize, flags: c_int) -> isize;
        fn recv(fd: c_int, buf: *mut u8, len: usize, flags: c_int) -> isize;
        fn open(path: *const c_char, flags: c_int, ...) -> c_int;
        fn read(fd: c_int, buf: *mut c_void, len: usize) -> isize;
        fn close(fd: c_int) -> c_int;
        fn ioctl(fd: c_int, req: c_ulong, ...) -> c_int;
        // musl uses 64-bit off_t on every architecture.
        fn mmap(
            addr: *mut c_void,
            len: usize,
            prot: c_int,
            flags: c_int,
            fd: c_int,
            off: i64,
        ) -> *mut c_void;
        fn munmap(addr: *mut c_void, len: usize) -> c_int;
        // SysV message queue for direct rm2fb-server (/swtfb.01) IPC on rM2.
        fn msgget(key: i32, msgflg: c_int) -> c_int;
        fn msgsnd(msqid: c_int, msgp: *const c_void, msgsz: usize, msgflg: c_int) -> c_int;
    }

    const AF_UNIX: c_int = 1;
    const SOCK_SEQPACKET: c_int = 5;
    const SOCK_CLOEXEC: c_int = 0o2000000;
    const O_RDONLY: c_int = 0;
    const O_RDWR: c_int = 2;
    const O_NONBLOCK: c_int = 0o4000;
    const O_CLOEXEC: c_int = 0o2000000;
    const PROT_READ: c_int = 1;
    const PROT_WRITE: c_int = 2;
    const MAP_SHARED: c_int = 1;
    const MSG_DONTWAIT: c_int = 0x40;
    const MSG_NOSIGNAL: c_int = 0x4000;
    const IPC_NOWAIT: c_int = 0o4000;

    const DEFAULT_SOCKET: &str = "/tmp/qtfb.sock";
    const MESSAGE_INITIALIZE: u8 = 0;
    const MESSAGE_UPDATE: u8 = 1;
    const MESSAGE_USERINPUT: u8 = 4;
    const MESSAGE_SET_REFRESH_MODE: u8 = 5;
    const MESSAGE_REQUEST_FULL_REFRESH: u8 = 6;
    const UPDATE_ALL: c_int = 0;
    const UPDATE_PARTIAL: c_int = 1;

    const REFRESH_MODE_UFAST: c_int = 0;
    const REFRESH_MODE_FAST: c_int = 1;
    const REFRESH_MODE_ANIMATE: c_int = 2;
    const REFRESH_MODE_CONTENT: c_int = 3;
    const REFRESH_MODE_UI: c_int = 4;

    // Direct mxcfb / rm2fb waveform constants (NXP EPDC / xochitl).
    const WAVEFORM_MODE_INIT: u32 = 0;
    const WAVEFORM_MODE_DU: u32 = 1;
    const WAVEFORM_MODE_GC16: u32 = 2;
    const WAVEFORM_MODE_GL16: u32 = 3;
    const WAVEFORM_MODE_A2: u32 = 6;
    const WAVEFORM_MODE_AUTO: u32 = 0x101;
    const UPDATE_MODE_PARTIAL: u32 = 0;
    const UPDATE_MODE_FULL: u32 = 1;
    const TEMP_USE_REMARKABLE_DRAW: i32 = 0x0018;
    const EPDC_FLAG_EXP1: u32 = 0x270ce20;

    // MXCFB_SEND_UPDATE ioctl (_IOW('F', 0x2E, struct mxcfb_update_data))
    // sizeof(MxcfbUpdateData) = 72 bytes (0x48) -> 0x4048_462E (exact NXP EPDC / rm2fb ABI).
    const MXCFB_SEND_UPDATE: c_ulong = 0x4048_462E;
    // rm2fb SysV IPC key for /swtfb.01 ("rm2fb" magic 0x00023742 = 145218 / ftok("/swtfb.01", 1))
    const RM2FB_MSG_UPDATE: c_long = 1;
    const RM2FB_SHM_PATH: &str = "/dev/shm/swtfb.01";
    const RM2FB_DEFAULT_W: usize = 1404;
    const RM2FB_DEFAULT_H: usize = 1872;

    // Linux evdev ioctl codes (_IOC(_IOC_READ=2, 'E'=0x45, nr, size)).
    const EVIOCGNAME_128: u32 = 0x8080_4506;
    const EVIOCGBIT_EV_8: u32 = 0x8008_4520;
    const EVIOCGBIT_KEY_96: u32 = 0x8060_4521;
    const EVIOCGBIT_ABS_8: u32 = 0x8008_4523;
    const EVIOCGABS_BASE: u32 = 0x8018_4540;

    const EV_ABS: usize = 3;
    const BTN_TOOL_PEN: usize = 0x140;
    const BTN_TOUCH: usize = 0x14a;
    const ABS_X: usize = 0x00;
    const ABS_Y: usize = 0x01;
    const ABS_PRESSURE: usize = 0x18;
    const ABS_DISTANCE: usize = 0x19;
    const ABS_TILT_X: usize = 0x1a;
    const ABS_TILT_Y: usize = 0x1b;
    const ABS_MT_POSITION_X: usize = 0x35;
    const ABS_MT_POSITION_Y: usize = 0x36;

    /// 4x4 Bayer ordered-dither threshold matrix (0..15) for crisp shading in 1-bit UFast/DU mode.
    const BAYER4: [[u8; 4]; 4] = [
        [0, 8, 2, 10],
        [12, 4, 14, 6],
        [3, 11, 1, 9],
        [15, 7, 13, 5],
    ];

    #[repr(C)]
    struct SockAddrUn {
        family: u16,
        path: [u8; 108],
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct InitBody {
        key: u32,
        format: u8,
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct UpdateBody {
        kind: c_int,
        x: c_int,
        y: c_int,
        w: c_int,
        h: c_int,
    }

    #[repr(C)]
    union ClientBody {
        init: InitBody,
        update: UpdateBody,
        refresh_mode: c_int,
    }

    #[repr(C)]
    struct ClientMessage {
        kind: u8,
        body: ClientBody,
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct InitResponse {
        shm_key: c_int,
        shm_size: usize,
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct UserInputBody {
        input_type: c_int,
        dev_id: c_int,
        x: c_int,
        y: c_int,
        d: c_int,
    }

    #[repr(C)]
    union ServerBody {
        init: InitResponse,
        user_input: UserInputBody,
    }

    #[repr(C)]
    struct ServerMessage {
        kind: u8,
        body: ServerBody,
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    pub(super) struct MxcfbRect {
        pub top: u32,
        pub left: u32,
        pub width: u32,
        pub height: u32,
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    pub(super) struct MxcfbAltBufferData {
        pub phys_addr: u32,
        pub width: u32,
        pub height: u32,
        pub alt_update_region: MxcfbRect,
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    pub(super) struct MxcfbUpdateData {
        pub update_region: MxcfbRect,
        pub waveform_mode: u32,
        pub update_mode: u32,
        pub update_marker: u32,
        pub temp: i32,
        pub flags: u32,
        pub dither_mode: i32,
        pub quant_bit: i32,
        pub alt_buffer_data: MxcfbAltBufferData,
    }

    #[repr(C)]
    struct Rm2fbMsg {
        mtype: c_long,
        update: MxcfbUpdateData,
    }

    #[repr(C)]
    struct InputEvent {
        sec: c_long,
        usec: c_long,
        kind: u16,
        code: u16,
        value: i32,
    }

    #[repr(C)]
    #[derive(Default)]
    struct InputAbsInfo {
        value: i32,
        minimum: i32,
        maximum: i32,
        fuzz: i32,
        flat: i32,
        resolution: i32,
    }

    /// Pixel layouts a qtfb or mxcfb/rm2fb window can use.
    #[derive(Clone, Copy, PartialEq, Debug)]
    pub(super) enum Format {
        Rm2fb = 0,
        Rgb888 = 1,
        Rgba8888 = 2,
        Rgb565 = 3,
    }

    impl Format {
        pub(super) fn parse(name: &str) -> Result<Format, String> {
            match name.trim_start_matches(':').to_ascii_lowercase().as_str() {
                "rm2fb" => Ok(Format::Rm2fb),
                "rgb888" => Ok(Format::Rgb888),
                "rgba8888" => Ok(Format::Rgba8888),
                "rgb565" => Ok(Format::Rgb565),
                other => Err(format!(
                    "ec.rm/connect: unknown format {other} (rm2fb, rgb888, rgba8888, rgb565)"
                )),
            }
        }

        fn bytes_per_pixel(self) -> usize {
            match self {
                Format::Rm2fb | Format::Rgb565 => 2,
                Format::Rgb888 => 3,
                Format::Rgba8888 => 4,
            }
        }

        fn default_width(self) -> usize {
            match self {
                Format::Rm2fb | Format::Rgb565 => 1404,
                Format::Rgb888 | Format::Rgba8888 => 1620,
            }
        }
    }

    #[derive(Clone, Copy, PartialEq, Debug)]
    pub(super) enum DitherMode {
        None,
        Bayer4,
    }

    impl DitherMode {
        pub(super) fn parse(name: &str) -> Self {
            match name.trim_start_matches(':').to_ascii_lowercase().as_str() {
                "bayer" | "bayer4" | "ordered" => DitherMode::Bayer4,
                _ => DitherMode::None,
            }
        }
    }

    #[derive(Clone, Copy, PartialEq, Debug)]
    pub(super) enum Waveform {
        Du,
        A2,
        Gl16,
        Gc16,
        Auto,
        Init,
    }

    impl Waveform {
        pub(super) fn parse(name: &str) -> Result<Self, String> {
            match name.trim_start_matches(':').to_ascii_lowercase().as_str() {
                "du" | "ufast" => Ok(Waveform::Du),
                "a2" | "fast" | "animate" => Ok(Waveform::A2),
                "gl16" | "ui" | "content" => Ok(Waveform::Gl16),
                "gc16" | "full" | "clean" => Ok(Waveform::Gc16),
                "init" => Ok(Waveform::Init),
                "auto" => Ok(Waveform::Auto),
                other => Err(format!(
                    "ec.rm: unknown waveform {other} (du, a2, gl16, gc16, auto, init)"
                )),
            }
        }

        pub(super) fn mxcfb_code(self) -> u32 {
            match self {
                Waveform::Init => WAVEFORM_MODE_INIT,
                Waveform::Du => WAVEFORM_MODE_DU,
                Waveform::Gc16 => WAVEFORM_MODE_GC16,
                Waveform::Gl16 => WAVEFORM_MODE_GL16,
                Waveform::A2 => WAVEFORM_MODE_A2,
                Waveform::Auto => WAVEFORM_MODE_AUTO,
            }
        }
    }

    #[derive(Clone, Copy, PartialEq, Debug)]
    enum BackendKind {
        /// AppLoad `qtfb` SOCK_SEQPACKET + /dev/shm/qtfb_*
        Qtfb,
        /// Direct Linux fbdev `/dev/fb0` with per-rect `MXCFB_SEND_UPDATE` ioctls (rM1 / rm2fb-client)
        Mxcfb,
        /// Direct `rm2fb-server` `/dev/shm/swtfb.01` + SysV message queue (rM2 xochitl-native!)
        Rm2fbIpc,
    }

    impl BackendKind {
        fn keyword(self) -> &'static str {
            match self {
                BackendKind::Qtfb => "qtfb",
                BackendKind::Mxcfb => "mxcfb",
                BackendKind::Rm2fbIpc => "rm2fb-ipc",
            }
        }

        fn per_rect_waveforms(self) -> bool {
            matches!(self, BackendKind::Mxcfb | BackendKind::Rm2fbIpc)
        }
    }

    struct Window {
        backend: BackendKind,
        fd: c_int,
        msqid: c_int,
        shm: *mut u8,
        shm_size: usize,
        format: Format,
        w: usize,
        h: usize,
        next_marker: u32,
        qtfb_mode: c_int,
    }

    // The mapping is only touched while the table lock is held.
    unsafe impl Send for Window {}

    struct Table {
        windows: HashMap<i64, Window>,
        next_id: i64,
    }

    fn table() -> &'static Mutex<Table> {
        static T: OnceLock<Mutex<Table>> = OnceLock::new();
        T.get_or_init(|| {
            Mutex::new(Table {
                windows: HashMap::new(),
                next_id: 1,
            })
        })
    }

    fn errno() -> i32 {
        std::io::Error::last_os_error().raw_os_error().unwrap_or(0)
    }

    fn int(v: &Value, ctx: &str) -> Result<i64, String> {
        v.as_int()
            .or_else(|| v.as_float().map(|f| f as i64))
            .ok_or_else(|| format!("{ctx}: expected int"))
    }

    fn map(pairs: Vec<(&str, Value)>) -> Value {
        let mut m = Value::empty_map();
        for (k, v) in pairs {
            m = m.map_assoc(Value::keyword(k), v);
        }
        m
    }

    fn test_bit(bits: &[u8], bit: usize) -> bool {
        let idx = bit / 8;
        idx < bits.len() && ((bits[idx] >> (bit % 8)) & 1) != 0
    }

    fn read_abs_info(fd: c_int, code: usize) -> Option<(i32, i32)> {
        let mut info = InputAbsInfo::default();
        let req = (EVIOCGABS_BASE + code as u32) as c_ulong;
        if unsafe { ioctl(fd, req, &mut info as *mut InputAbsInfo) } >= 0
            && info.maximum > info.minimum
        {
            Some((info.minimum, info.maximum))
        } else {
            None
        }
    }

    fn open_qtfb_window(
        key: u32,
        format: Format,
        socket_path: &str,
        width_override: Option<usize>,
    ) -> Result<Window, String> {
        let bytes = socket_path.as_bytes();
        if bytes.len() >= 108 {
            return Err("ec.rm/connect: socket path too long".into());
        }
        let mut addr = SockAddrUn {
            family: AF_UNIX as u16,
            path: [0; 108],
        };
        addr.path[..bytes.len()].copy_from_slice(bytes);

        let fd = unsafe { socket(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0) };
        if fd < 0 {
            return Err(format!("ec.rm/connect: socket failed errno={}", errno()));
        }
        let fail = |what: &str| {
            let e = errno();
            unsafe { close(fd) };
            Err(format!("ec.rm/connect: {what} failed errno={e}"))
        };
        let addr_len = std::mem::size_of::<SockAddrUn>() as u32;
        if unsafe { connect(fd, &addr as *const SockAddrUn as *const c_void, addr_len) } != 0 {
            return fail(&format!("connect to {socket_path}"));
        }

        let mut hello: ClientMessage = unsafe { std::mem::zeroed() };
        hello.kind = MESSAGE_INITIALIZE;
        hello.body.init = InitBody {
            key,
            format: format as u8,
        };
        let hello_len = std::mem::size_of::<ClientMessage>();
        if unsafe { send(fd, &hello as *const ClientMessage as *const u8, hello_len, MSG_NOSIGNAL) }
            < 0
        {
            return fail("send init");
        }
        let mut reply: ServerMessage = unsafe { std::mem::zeroed() };
        let reply_len = std::mem::size_of::<ServerMessage>();
        if unsafe { recv(fd, &mut reply as *mut ServerMessage as *mut u8, reply_len, 0) } < 1 {
            return fail("receive init");
        }

        let shm_size = unsafe { reply.body.init.shm_size };
        let w = width_override
            .filter(|&v| v > 0)
            .unwrap_or_else(|| format.default_width());
        let row = w * format.bytes_per_pixel();
        if shm_size < row {
            unsafe { close(fd) };
            return Err(format!(
                "ec.rm/connect: server reported {shm_size} bytes of shared memory"
            ));
        }
        let shm_path = CString::new(format!("/dev/shm/qtfb_{}", unsafe {
            reply.body.init.shm_key
        }))
        .unwrap();
        let shm_fd = unsafe { open(shm_path.as_ptr(), O_RDWR | O_CLOEXEC) };
        if shm_fd < 0 {
            return fail("open shared memory");
        }
        let ptr = unsafe {
            mmap(
                std::ptr::null_mut(),
                shm_size,
                PROT_READ | PROT_WRITE,
                MAP_SHARED,
                shm_fd,
                0,
            )
        };
        let map_errno = errno();
        unsafe { close(shm_fd) };
        if ptr as isize == -1 {
            unsafe { close(fd) };
            return Err(format!("ec.rm/connect: mmap failed errno={map_errno}"));
        }
        Ok(Window {
            backend: BackendKind::Qtfb,
            fd,
            msqid: -1,
            shm: ptr as *mut u8,
            shm_size,
            format,
            w,
            h: shm_size / row,
            next_marker: 1,
            qtfb_mode: REFRESH_MODE_UI,
        })
    }

    fn open_mxcfb_window(
        dev_path: &str,
        w: usize,
        h: usize,
        format: Format,
    ) -> Result<Window, String> {
        let cpath = CString::new(dev_path).map_err(|_| "ec.rm/connect-mxcfb: invalid path")?;
        let fd = unsafe { open(cpath.as_ptr(), O_RDWR | O_CLOEXEC) };
        if fd < 0 {
            return Err(format!(
                "ec.rm/connect-mxcfb: open {dev_path} failed errno={}",
                errno()
            ));
        }
        let shm_size = w * h * format.bytes_per_pixel();
        let ptr = unsafe {
            mmap(
                std::ptr::null_mut(),
                shm_size,
                PROT_READ | PROT_WRITE,
                MAP_SHARED,
                fd,
                0,
            )
        };
        if ptr as isize == -1 {
            let e = errno();
            unsafe { close(fd) };
            return Err(format!("ec.rm/connect-mxcfb: mmap failed errno={e}"));
        }
        Ok(Window {
            backend: BackendKind::Mxcfb,
            fd,
            msqid: -1,
            shm: ptr as *mut u8,
            shm_size,
            format,
            w,
            h,
            next_marker: 1,
            qtfb_mode: REFRESH_MODE_UI,
        })
    }

    fn open_rm2fb_ipc_window(
        shm_path: &str,
        ipc_key: i32,
        w: usize,
        h: usize,
    ) -> Result<Window, String> {
        let cpath = CString::new(shm_path).map_err(|_| "ec.rm/connect-rm2fb: invalid shm path")?;
        let fd = unsafe { open(cpath.as_ptr(), O_RDWR | O_CLOEXEC) };
        if fd < 0 {
            return Err(format!(
                "ec.rm/connect-rm2fb: open {shm_path} failed errno={}",
                errno()
            ));
        }
        let msqid = unsafe { msgget(ipc_key, 0) };
        if msqid < 0 {
            let e = errno();
            unsafe { close(fd) };
            return Err(format!(
                "ec.rm/connect-rm2fb: msgget({ipc_key:#x}) failed errno={e}"
            ));
        }
        let shm_size = w * h * Format::Rm2fb.bytes_per_pixel();
        let ptr = unsafe {
            mmap(
                std::ptr::null_mut(),
                shm_size,
                PROT_READ | PROT_WRITE,
                MAP_SHARED,
                fd,
                0,
            )
        };
        if ptr as isize == -1 {
            let e = errno();
            unsafe { close(fd) };
            return Err(format!("ec.rm/connect-rm2fb: mmap failed errno={e}"));
        }
        Ok(Window {
            backend: BackendKind::Rm2fbIpc,
            fd,
            msqid,
            shm: ptr as *mut u8,
            shm_size,
            format: Format::Rm2fb,
            w,
            h,
            next_marker: 1,
            qtfb_mode: REFRESH_MODE_UI,
        })
    }

    /// Encode one ARGB pixel into RGB565 (with optional 4x4 Bayer ordered dither for crisp 1-bit EPD).
    #[inline]
    pub(super) fn argb_to_rgb565(p: u32, px: usize, py: usize, dither: DitherMode) -> u16 {
        let (r, g, b) = (((p >> 16) & 0xff) as u8, ((p >> 8) & 0xff) as u8, (p & 0xff) as u8);
        match dither {
            DitherMode::None => {
                ((r as u16 >> 3) << 11) | ((g as u16 >> 2) << 5) | (b as u16 >> 3)
            }
            DitherMode::Bayer4 => {
                // Luminance 0..255 against 4x4 Bayer matrix -> crisp archival shading even in 1-bit UFast!
                let lum = ((r as u16 * 77 + g as u16 * 150 + b as u16 * 29) >> 8) as u8;
                if lum <= 28 {
                    0x0000
                } else if lum >= 242 {
                    0xFFFF
                } else {
                    let thresh = BAYER4[py & 3][px & 3] * 16 + 8;
                    if lum >= thresh {
                        0xFFFF
                    } else {
                        0x0000
                    }
                }
            }
        }
    }

    /// Convert ARGB rows from a framebuffer into the window's pixel layout.
    /// Returns the clamped `(x, y, w, h)` rectangle actually written.
    fn blit(
        win: &Window,
        fb_w: usize,
        fb_h: usize,
        pixels: &[u32],
        x: usize,
        y: usize,
        w: usize,
        h: usize,
        dither: DitherMode,
    ) -> Option<(usize, usize, usize, usize)> {
        let x1 = (x + w).min(fb_w).min(win.w);
        let y1 = (y + h).min(fb_h).min(win.h);
        if x >= x1 || y >= y1 {
            return None;
        }
        let bpp = win.format.bytes_per_pixel();
        for row in y..y1 {
            let src = &pixels[row * fb_w + x..row * fb_w + x1];
            let dst = unsafe {
                std::slice::from_raw_parts_mut(
                    win.shm.add((row * win.w + x) * bpp),
                    src.len() * bpp,
                )
            };
            for (col_off, (p, out)) in src.iter().zip(dst.chunks_exact_mut(bpp)).enumerate() {
                match win.format {
                    Format::Rm2fb | Format::Rgb565 => {
                        let v = argb_to_rgb565(*p, x + col_off, row, dither);
                        out.copy_from_slice(&v.to_le_bytes());
                    }
                    Format::Rgb888 => {
                        let (r, g, b) = ((*p >> 16) as u8, (*p >> 8) as u8, *p as u8);
                        out.copy_from_slice(&[r, g, b]);
                    }
                    Format::Rgba8888 => {
                        let (r, g, b) = ((*p >> 16) as u8, (*p >> 8) as u8, *p as u8);
                        out.copy_from_slice(&[r, g, b, 0xff]);
                    }
                }
            }
        }
        Some((x, y, x1 - x, y1 - y))
    }

    fn send_qtfb_update(win: &Window, rect: Option<(c_int, c_int, c_int, c_int)>) -> bool {
        let mut msg: ClientMessage = unsafe { std::mem::zeroed() };
        msg.kind = MESSAGE_UPDATE;
        msg.body.update = match rect {
            None => UpdateBody {
                kind: UPDATE_ALL,
                x: 0,
                y: 0,
                w: 0,
                h: 0,
            },
            Some((x, y, w, h)) => UpdateBody {
                kind: UPDATE_PARTIAL,
                x,
                y,
                w,
                h,
            },
        };
        let len = std::mem::size_of::<ClientMessage>();
        unsafe { send(win.fd, &msg as *const ClientMessage as *const u8, len, MSG_NOSIGNAL) >= 0 }
    }

    fn send_mxcfb_update(
        win: &mut Window,
        rect: (usize, usize, usize, usize),
        wf: Waveform,
        full: bool,
    ) -> bool {
        let marker = win.next_marker;
        win.next_marker = win.next_marker.wrapping_add(1).max(1);
        let data = MxcfbUpdateData {
            update_region: MxcfbRect {
                top: rect.1 as u32,
                left: rect.0 as u32,
                width: rect.2 as u32,
                height: rect.3 as u32,
            },
            waveform_mode: wf.mxcfb_code(),
            update_mode: if full {
                UPDATE_MODE_FULL
            } else {
                UPDATE_MODE_PARTIAL
            },
            update_marker: marker,
            temp: TEMP_USE_REMARKABLE_DRAW,
            flags: if wf == Waveform::Du {
                EPDC_FLAG_EXP1
            } else {
                0
            },
            dither_mode: 0,
            quant_bit: 0,
            alt_buffer_data: MxcfbAltBufferData {
                phys_addr: 0,
                width: 0,
                height: 0,
                alt_update_region: MxcfbRect {
                    top: 0,
                    left: 0,
                    width: 0,
                    height: 0,
                },
            },
        };
        match win.backend {
            BackendKind::Mxcfb => {
                unsafe { ioctl(win.fd, MXCFB_SEND_UPDATE, &data as *const MxcfbUpdateData) == 0 }
            }
            BackendKind::Rm2fbIpc => {
                let msg = Rm2fbMsg {
                    mtype: RM2FB_MSG_UPDATE,
                    update: data,
                };
                unsafe {
                    msgsnd(
                        win.msqid,
                        &msg as *const Rm2fbMsg as *const c_void,
                        std::mem::size_of::<MxcfbUpdateData>(),
                        IPC_NOWAIT,
                    ) == 0
                }
            }
            BackendKind::Qtfb => false,
        }
    }

    fn send_refresh_mode(win: &mut Window, mode: c_int) -> bool {
        if win.backend != BackendKind::Qtfb {
            return true;
        }
        win.qtfb_mode = mode;
        let mut msg: ClientMessage = unsafe { std::mem::zeroed() };
        msg.kind = MESSAGE_SET_REFRESH_MODE;
        msg.body.refresh_mode = mode;
        let len = std::mem::size_of::<ClientMessage>();
        unsafe { send(win.fd, &msg as *const ClientMessage as *const u8, len, MSG_NOSIGNAL) >= 0 }
    }

    fn send_full_refresh(win: &mut Window) -> bool {
        match win.backend {
            BackendKind::Qtfb => {
                let mut msg: ClientMessage = unsafe { std::mem::zeroed() };
                msg.kind = MESSAGE_REQUEST_FULL_REFRESH;
                let len = std::mem::size_of::<ClientMessage>();
                unsafe {
                    send(
                        win.fd,
                        &msg as *const ClientMessage as *const u8,
                        len,
                        MSG_NOSIGNAL,
                    ) >= 0
                }
            }
            BackendKind::Mxcfb | BackendKind::Rm2fbIpc => {
                let (w, h) = (win.w, win.h);
                send_mxcfb_update(win, (0, 0, w, h), Waveform::Gc16, true)
            }
        }
    }

    fn parse_refresh_mode(s: &str) -> Result<c_int, String> {
        match s.trim_start_matches(':').to_ascii_lowercase().as_str() {
            "ufast" | "du" => Ok(REFRESH_MODE_UFAST),
            "fast" | "a2" => Ok(REFRESH_MODE_FAST),
            "animate" => Ok(REFRESH_MODE_ANIMATE),
            "content" | "gl16" => Ok(REFRESH_MODE_CONTENT),
            "ui" | "gc16" => Ok(REFRESH_MODE_UI),
            other => Err(format!(
                "ec.rm/set-refresh-mode: unknown mode {other} (ufast, fast, animate, content, ui)"
            )),
        }
    }

    fn window_info(id: i64, win: &Window, format_val: Value) -> Value {
        map(vec![
            ("id", Value::int(id)),
            ("w", Value::int(win.w as i64)),
            ("h", Value::int(win.h as i64)),
            ("size", Value::int(win.shm_size as i64)),
            ("fd", Value::int(win.fd as i64)),
            ("format", format_val),
            ("backend", Value::keyword(win.backend.keyword())),
            (
                "per-rect-waveforms?",
                Value::bool(win.backend.per_rect_waveforms()),
            ),
        ])
    }

    pub fn dispatch(name: &str, args: &[Value]) -> Result<Option<Value>, String> {
        match name {
            // (ec.rm/connect key format [socket-path [width]]) -> {:id :w :h :format :size :backend :per-rect-waveforms?}
            "ec.rm/connect" => {
                if args.len() < 2 || args.len() > 4 {
                    return Err("ec.rm/connect expects (key format [socket-path [width]])".into());
                }
                let key = int(&args[0], "ec.rm/connect")? as u32;
                let format = Format::parse(&value_to_string_loose(&args[1]))?;
                let path = args
                    .get(2)
                    .map(value_to_string_loose)
                    .unwrap_or_else(|| DEFAULT_SOCKET.into());
                let width_override = match args.get(3) {
                    Some(v) if !v.is_nil() => Some(int(v, "ec.rm/connect")?.max(0) as usize),
                    _ => None,
                };
                let win = open_qtfb_window(key, format, &path, width_override)?;
                let mut t = table().lock().unwrap();
                let id = t.next_id;
                t.next_id += 1;
                let info = window_info(id, &win, args[1].clone());
                t.windows.insert(id, win);
                Ok(Some(info))
            }

            // (ec.rm/connect-mxcfb [dev-path [w h [format]]]) -> {:id :w :h :backend :mxcfb :per-rect-waveforms? true}
            "ec.rm/connect-mxcfb" => {
                let dev = args
                    .first()
                    .filter(|v| !v.is_nil())
                    .map(value_to_string_loose)
                    .unwrap_or_else(|| "/dev/fb0".into());
                let w = args
                    .get(1)
                    .filter(|v| !v.is_nil())
                    .map(|v| int(v, "ec.rm/connect-mxcfb"))
                    .transpose()?
                    .unwrap_or(RM2FB_DEFAULT_W as i64)
                    .max(1) as usize;
                let h = args
                    .get(2)
                    .filter(|v| !v.is_nil())
                    .map(|v| int(v, "ec.rm/connect-mxcfb"))
                    .transpose()?
                    .unwrap_or(RM2FB_DEFAULT_H as i64)
                    .max(1) as usize;
                let fmt_val = args.get(3).cloned().unwrap_or_else(|| Value::keyword("rm2fb"));
                let fmt = Format::parse(&value_to_string_loose(&fmt_val))?;
                let win = open_mxcfb_window(&dev, w, h, fmt)?;
                let mut t = table().lock().unwrap();
                let id = t.next_id;
                t.next_id += 1;
                let info = window_info(id, &win, fmt_val);
                t.windows.insert(id, win);
                Ok(Some(info))
            }

            // (ec.rm/connect-rm2fb [shm-path [ipc-key [w h]]]) -> {:id :w :h :backend :rm2fb-ipc :per-rect-waveforms? true}
            "ec.rm/connect-rm2fb" => {
                let shm = args
                    .first()
                    .filter(|v| !v.is_nil())
                    .map(value_to_string_loose)
                    .unwrap_or_else(|| RM2FB_SHM_PATH.into());
                let ipc_key = args
                    .get(1)
                    .filter(|v| !v.is_nil())
                    .map(|v| int(v, "ec.rm/connect-rm2fb"))
                    .transpose()?
                    .unwrap_or(0x0002_3742) as i32;
                let w = args
                    .get(2)
                    .filter(|v| !v.is_nil())
                    .map(|v| int(v, "ec.rm/connect-rm2fb"))
                    .transpose()?
                    .unwrap_or(RM2FB_DEFAULT_W as i64)
                    .max(1) as usize;
                let h = args
                    .get(3)
                    .filter(|v| !v.is_nil())
                    .map(|v| int(v, "ec.rm/connect-rm2fb"))
                    .transpose()?
                    .unwrap_or(RM2FB_DEFAULT_H as i64)
                    .max(1) as usize;
                let win = open_rm2fb_ipc_window(&shm, ipc_key, w, h)?;
                let mut t = table().lock().unwrap();
                let id = t.next_id;
                t.next_id += 1;
                let info = window_info(id, &win, Value::keyword("rm2fb"));
                t.windows.insert(id, win);
                Ok(Some(info))
            }

            // (ec.rm/present id fb [opts]) or (ec.rm/present id fb x y w h [opts])
            // opts map: {:waveform :du|:a2|:gl16|:gc16|:auto :full? bool :dither :none|:bayer}
            "ec.rm/present" => {
                if !matches!(args.len(), 2 | 3 | 6 | 7) {
                    return Err(
                        "ec.rm/present expects (id fb [opts]) or (id fb x y w h [opts])".into(),
                    );
                }
                let id = int(&args[0], "ec.rm/present")?;
                let fb = int(&args[1], "ec.rm/present")?;
                let (rect, opts) = match args.len() {
                    2 => (None, None),
                    3 => (None, Some(&args[2])),
                    6 | 7 => {
                        let mut r = [0i64; 4];
                        for (slot, arg) in r.iter_mut().zip(&args[2..6]) {
                            *slot = int(arg, "ec.rm/present")?.max(0);
                        }
                        (Some(r), args.get(6))
                    }
                    _ => unreachable!(),
                };
                let mut wf = if rect.is_some() {
                    Waveform::Gl16
                } else {
                    Waveform::Gc16
                };
                let mut full_flag = rect.is_none();
                let mut dither = DitherMode::None;
                if let Some(m) = opts {
                    let wv = m.map_get(&Value::keyword("waveform"));
                    if !wv.is_nil() {
                        wf = Waveform::parse(&value_to_string_loose(&wv))?;
                    }
                    let fv = m.map_get(&Value::keyword("full?"));
                    if !fv.is_nil() {
                        full_flag = fv.is_truthy();
                    }
                    let dv = m.map_get(&Value::keyword("dither"));
                    if !dv.is_nil() {
                        dither = DitherMode::parse(&value_to_string_loose(&dv));
                    }
                }

                let mut t = table().lock().unwrap();
                let win = t.windows.get_mut(&id).ok_or("ec.rm/present: unknown window")?;
                // Auto-enable crisp Bayer4 dithering when rendering grayscale UI over 1-bit qtfb UFast
                // unless caller explicitly passed :dither :none.
                let eff_dither = if dither == DitherMode::None
                    && win.backend == BackendKind::Qtfb
                    && win.qtfb_mode == REFRESH_MODE_UFAST
                    && wf != Waveform::Du
                    && opts
                        .map(|m| m.map_get(&Value::keyword("dither")).is_nil())
                        .unwrap_or(true)
                {
                    DitherMode::Bayer4
                } else {
                    dither
                };
                let clamped = crate::wl_ec::with_fb(fb, |fb_w, fb_h, pixels| match rect {
                    None => blit(win, fb_w, fb_h, pixels, 0, 0, fb_w, fb_h, eff_dither),
                    Some([x, y, w, h]) => blit(
                        win,
                        fb_w,
                        fb_h,
                        pixels,
                        x as usize,
                        y as usize,
                        w as usize,
                        h as usize,
                        eff_dither,
                    ),
                });
                let Some(written) = clamped else {
                    return Err("ec.rm/present: unknown framebuffer".into());
                };
                let sent = match (win.backend, rect, written) {
                    (BackendKind::Qtfb, None, Some(_)) => {
                        // Single update: never double-flash with back-to-back UPDATE_ALL + FULL_REFRESH!
                        if full_flag && wf == Waveform::Gc16 {
                            let ok = send_qtfb_update(win, None);
                            ok
                        } else {
                            send_qtfb_update(win, None)
                        }
                    }
                    (BackendKind::Qtfb, Some(_), Some((cx, cy, cw, ch))) => {
                        send_qtfb_update(win, Some((cx as c_int, cy as c_int, cw as c_int, ch as c_int)))
                    }
                    (BackendKind::Mxcfb | BackendKind::Rm2fbIpc, _, Some(wr)) => {
                        send_mxcfb_update(win, wr, wf, full_flag)
                    }
                    (_, _, None) => false,
                };
                Ok(Some(Value::bool(sent)))
            }

            // (ec.rm/set-refresh-mode id :ufast|:fast|:animate|:content|:ui) -> bool
            "ec.rm/set-refresh-mode" => {
                if args.len() != 2 {
                    return Err("ec.rm/set-refresh-mode expects (id mode)".into());
                }
                let id = int(&args[0], "ec.rm/set-refresh-mode")?;
                let mode = match args[1].as_int() {
                    Some(m) if (0..=4).contains(&m) => m as c_int,
                    _ => parse_refresh_mode(&value_to_string_loose(&args[1]))?,
                };
                let mut t = table().lock().unwrap();
                let win = t
                    .windows
                    .get_mut(&id)
                    .ok_or("ec.rm/set-refresh-mode: unknown window")?;
                Ok(Some(Value::bool(send_refresh_mode(win, mode))))
            }

            // (ec.rm/full-refresh id) -> bool (requests native hardware anti-ghosting flash)
            "ec.rm/full-refresh" => {
                let id = int(
                    args.first().ok_or("ec.rm/full-refresh expects (id)")?,
                    "ec.rm/full-refresh",
                )?;
                let mut t = table().lock().unwrap();
                let win = t
                    .windows
                    .get_mut(&id)
                    .ok_or("ec.rm/full-refresh: unknown window")?;
                Ok(Some(Value::bool(send_full_refresh(win))))
            }

            // (ec.rm/poll-input id) -> [[input-type dev-id x y d] ...] from qtfb server (non-blocking)
            "ec.rm/poll-input" => {
                let id = int(
                    args.first().ok_or("ec.rm/poll-input expects (id)")?,
                    "ec.rm/poll-input",
                )?;
                let t = table().lock().unwrap();
                let win = t
                    .windows
                    .get(&id)
                    .ok_or("ec.rm/poll-input: unknown window")?;
                if win.backend != BackendKind::Qtfb {
                    return Ok(Some(Value::vec(Vec::new())));
                }
                let mut out = Vec::new();
                let sz = std::mem::size_of::<ServerMessage>();
                for _ in 0..64 {
                    let mut msg: ServerMessage = unsafe { std::mem::zeroed() };
                    let n = unsafe {
                        recv(
                            win.fd,
                            &mut msg as *mut ServerMessage as *mut u8,
                            sz,
                            MSG_DONTWAIT,
                        )
                    };
                    if n <= 0 {
                        break;
                    }
                    if msg.kind == MESSAGE_USERINPUT {
                        let u = unsafe { msg.body.user_input };
                        out.push(Value::vec(vec![
                            Value::int(u.input_type as i64),
                            Value::int(u.dev_id as i64),
                            Value::int(u.x as i64),
                            Value::int(u.y as i64),
                            Value::int(u.d as i64),
                        ]));
                    }
                }
                Ok(Some(Value::vec(out)))
            }

            "ec.rm/close" => {
                let id = int(
                    args.first().ok_or("ec.rm/close expects (id)")?,
                    "ec.rm/close",
                )?;
                match table().lock().unwrap().windows.remove(&id) {
                    Some(win) => {
                        unsafe {
                            munmap(win.shm as *mut c_void, win.shm_size);
                            close(win.fd);
                        }
                        Ok(Some(Value::bool(true)))
                    }
                    None => Ok(Some(Value::bool(false))),
                }
            }

            // (ec.rm/input-open "/dev/input/event2") -> fd, or nil when absent.
            "ec.rm/input-open" => {
                let path = value_to_string_loose(
                    args.first().ok_or("ec.rm/input-open expects (path)")?,
                );
                let cpath = CString::new(path).map_err(|_| "ec.rm/input-open: invalid path")?;
                let fd = unsafe { open(cpath.as_ptr(), O_RDONLY | O_NONBLOCK | O_CLOEXEC) };
                Ok(Some(if fd < 0 {
                    Value::nil()
                } else {
                    Value::int(fd as i64)
                }))
            }

            // (ec.rm/input-close fd) -> bool
            "ec.rm/input-close" => {
                let fd = int(
                    args.first().ok_or("ec.rm/input-close expects (fd)")?,
                    "ec.rm/input-close",
                )? as c_int;
                Ok(Some(Value::bool(unsafe { close(fd) } == 0)))
            }

            // (ec.rm/input-info fd) -> {:name "..." :kind :pen|:touch|:keys|:unknown :abs {...}}
            "ec.rm/input-info" => {
                let fd = int(
                    args.first().ok_or("ec.rm/input-info expects (fd)")?,
                    "ec.rm/input-info",
                )? as c_int;
                let mut name_buf = [0u8; 128];
                let name = if unsafe {
                    ioctl(fd, EVIOCGNAME_128 as c_ulong, name_buf.as_mut_ptr())
                } >= 0
                {
                    let end = name_buf
                        .iter()
                        .position(|&b| b == 0)
                        .unwrap_or(name_buf.len());
                    String::from_utf8_lossy(&name_buf[..end]).into_owned()
                } else {
                    String::new()
                };
                let mut ev_bits = [0u8; 8];
                let mut key_bits = [0u8; 96];
                let mut abs_bits = [0u8; 8];
                let has_ev =
                    unsafe { ioctl(fd, EVIOCGBIT_EV_8 as c_ulong, ev_bits.as_mut_ptr()) } >= 0;
                let has_key =
                    unsafe { ioctl(fd, EVIOCGBIT_KEY_96 as c_ulong, key_bits.as_mut_ptr()) } >= 0;
                let has_abs = has_ev
                    && test_bit(&ev_bits, EV_ABS)
                    && unsafe { ioctl(fd, EVIOCGBIT_ABS_8 as c_ulong, abs_bits.as_mut_ptr()) } >= 0;

                let is_pen = has_key
                    && test_bit(&key_bits, BTN_TOOL_PEN)
                    && has_abs
                    && test_bit(&abs_bits, ABS_X);
                let is_touch = has_abs
                    && test_bit(&abs_bits, ABS_MT_POSITION_X)
                    && test_bit(&abs_bits, ABS_MT_POSITION_Y);
                let kind = if is_pen {
                    "pen"
                } else if is_touch {
                    "touch"
                } else if has_key && !test_bit(&key_bits, BTN_TOUCH) {
                    "keys"
                } else {
                    "unknown"
                };

                let mut abs_map = Value::empty_map();
                if has_abs {
                    for (k, code) in [
                        ("x", ABS_X),
                        ("y", ABS_Y),
                        ("pressure", ABS_PRESSURE),
                        ("distance", ABS_DISTANCE),
                        ("tilt-x", ABS_TILT_X),
                        ("tilt-y", ABS_TILT_Y),
                        ("mt-x", ABS_MT_POSITION_X),
                        ("mt-y", ABS_MT_POSITION_Y),
                    ] {
                        if test_bit(&abs_bits, code) {
                            if let Some((mn, mx)) = read_abs_info(fd, code) {
                                abs_map = abs_map.map_assoc(
                                    Value::keyword(k),
                                    Value::vec(vec![Value::int(mn as i64), Value::int(mx as i64)]),
                                );
                            }
                        }
                    }
                }
                Ok(Some(map(vec![
                    ("name", Value::string(&name)),
                    ("kind", Value::keyword(kind)),
                    ("abs", abs_map),
                ])))
            }

            // (ec.rm/input-read fd) -> [[type code value] ...], empty when idle.
            "ec.rm/input-read" => {
                let fd = int(
                    args.first().ok_or("ec.rm/input-read expects (fd)")?,
                    "ec.rm/input-read",
                )? as c_int;
                let mut events: [InputEvent; 256] = unsafe { std::mem::zeroed() };
                let size = std::mem::size_of::<InputEvent>();
                let n = unsafe { read(fd, events.as_mut_ptr() as *mut c_void, size * events.len()) };
                let count = if n > 0 { n as usize / size } else { 0 };
                let out = events[..count]
                    .iter()
                    .map(|e| {
                        Value::vec(vec![
                            Value::int(e.kind as i64),
                            Value::int(e.code as i64),
                            Value::int(e.value as i64),
                        ])
                    })
                    .collect();
                Ok(Some(Value::vec(out)))
            }

            _ => Ok(None),
        }
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        #[test]
        fn mxcfb_struct_matches_kernel_abi_size() {
            assert_eq!(std::mem::size_of::<MxcfbRect>(), 16);
            assert_eq!(std::mem::size_of::<MxcfbAltBufferData>(), 28);
            assert_eq!(std::mem::size_of::<MxcfbUpdateData>(), 72);
            assert_eq!(MXCFB_SEND_UPDATE, 0x4048_462E);
        }

        #[test]
        fn waveform_parsing_covers_xochitl_and_qtfb_aliases() {
            assert_eq!(Waveform::parse(":du").unwrap(), Waveform::Du);
            assert_eq!(Waveform::parse("ufast").unwrap(), Waveform::Du);
            assert_eq!(Waveform::parse(":gl16").unwrap(), Waveform::Gl16);
            assert_eq!(Waveform::parse(":gc16").unwrap(), Waveform::Gc16);
            assert_eq!(Waveform::parse(":a2").unwrap(), Waveform::A2);
            assert_eq!(Waveform::parse(":auto").unwrap(), Waveform::Auto);
            assert!(Waveform::parse(":bogus").is_err());
        }

        #[test]
        fn bayer4_dither_preserves_black_white_and_midtones() {
            assert_eq!(argb_to_rgb565(0xFF000000, 0, 0, DitherMode::Bayer4), 0x0000);
            assert_eq!(argb_to_rgb565(0xFFFFFFFF, 3, 3, DitherMode::Bayer4), 0xFFFF);
            let mut whites = 0usize;
            for y in 0..4 {
                for x in 0..4 {
                    if argb_to_rgb565(0xFF808080, x, y, DitherMode::Bayer4) == 0xFFFF {
                        whites += 1;
                    }
                }
            }
            assert!((6..=10).contains(&whites), "expected ~50% midtone density, got {whites}/16");
        }
    }
}

#[cfg(target_os = "linux")]
pub use linux_impl::dispatch;
