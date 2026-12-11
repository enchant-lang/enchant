//! Persistent AMD XDNA 2 GEMM session over raw `amdxdna` DRM ioctls (zero XRT, zero crates).
//!
//! One hardware context holds one pre-routed 32-tile overlay computing
//!     C[M, 1024] (int32) = A[M, 1024] (int8) x B[1024, 1024] (int8)
//! and stays open for the life of the process. Weight matrices are cut into 1024x1024
//! "units" that live in device-visible buffers; a dispatch only patches three pointers
//! into a command packet, so any weight unit can be multiplied by any activation buffer
//! without recompiling or reloading the overlay. Dispatches are pipelined through an
//! 8-deep ring so the tiles are never idle while the CPU prepares the next packet.

use std::ffi::CString;
use std::os::raw::{c_char, c_int, c_ulong, c_void};

pub const UNIT: usize = 1024;
const RING: usize = 8;

const IOCTL_CREATE_HWCTX: c_ulong = 0xC0386440;
const IOCTL_CONFIG_HWCTX: c_ulong = 0xC0186442;
const IOCTL_CREATE_BO: c_ulong = 0xC0206443;
const IOCTL_GET_BO_INFO: c_ulong = 0xC0306444;
const IOCTL_SYNC_BO: c_ulong = 0xC0186445;
const IOCTL_EXEC_CMD: c_ulong = 0xC0386446;
const IOCTL_SET_STATE: c_ulong = 0xC0106448;
const IOCTL_SYNCOBJ_TIMELINE_WAIT: c_ulong = 0xC02864CA;

const BO_SHMEM: u32 = 1;
const BO_DEV_HEAP: u32 = 2;
const BO_DEV: u32 = 3;
const BO_CMD: u32 = 4;
const INVALID_ADDR: u64 = !0u64;

extern "C" {
    fn open(path: *const c_char, oflag: c_int, ...) -> c_int;
    fn close(fd: c_int) -> c_int;
    fn ioctl(fd: c_int, req: c_ulong, ...) -> c_int;
    fn mmap(addr: *mut c_void, len: usize, prot: c_int, flags: c_int, fd: c_int, off: i64) -> *mut c_void;
    fn clock_gettime(clk_id: c_int, tp: *mut Timespec) -> c_int;
}

#[repr(C)]
struct Timespec { tv_sec: i64, tv_nsec: i64 }
#[repr(C)] #[derive(Default)]
struct QosInfo { gops: u32, fps: u32, dma_bw: u32, latency: u32, frame_t: u32, priority: u32 }
#[repr(C)] #[derive(Default)]
struct CreateHwctx {
    ext: u64, ext_flags: u64, qos_p: u64, umq_bo: u32, log_bo: u32,
    max_opc: u32, num_tiles: u32, mem_size: u32, umq_db: u32, handle: u32, syncobj_handle: u32,
}
#[repr(C)] #[derive(Default)]
struct ConfigHwctx { handle: u32, param_type: u32, param_val: u64, param_val_size: u32, pad: u32 }
#[repr(C)] #[derive(Default)]
struct ConfigCuSingle { num_cus: u16, pad: [u16; 3], cu_bo: u32, cu_func: u8, pad2: [u8; 3] }
#[repr(C)] #[derive(Default)]
struct CreateBo { flags: u64, vaddr: u64, size: u64, bo_type: u32, handle: u32 }
#[repr(C)] #[derive(Default)]
struct GetBoInfo { ext: u64, ext_flags: u64, handle: u32, pad: u32, map_offset: u64, vaddr: u64, xdna_addr: u64 }
#[repr(C)] #[derive(Default)]
struct SyncBo { handle: u32, direction: u32, offset: u64, size: u64 }
#[repr(C)] #[derive(Default)]
struct ExecCmd {
    ext: u64, ext_flags: u64, hwctx: u32, cmd_type: u32,
    cmd_handles: u64, args: u64, cmd_count: u32, arg_count: u32, seq: u64,
}
#[repr(C)] #[derive(Default)]
struct SyncobjTimelineWait {
    handles: u64, points: u64, timeout_nsec: i64, count_handles: u32, flags: u32, first_signaled: u32, pad: u32,
}
#[repr(C)] #[derive(Default)]
struct SetState { param: u32, buffer_size: u32, buffer: u64 }
#[repr(C)] #[derive(Default)]
struct SetPowerMode { power_mode: u8, pad: [u8; 7] }

struct Bo { handle: u32, xdna_addr: u64, ptr: *mut u8 }

unsafe fn create_bo(fd: c_int, bo_type: u32, size: usize) -> Result<Bo, String> {
    let mut req = CreateBo { size: size as u64, bo_type, ..Default::default() };
    if ioctl(fd, IOCTL_CREATE_BO, &mut req) != 0 {
        return Err(format!("AMDXDNA_CREATE_BO(type={}, size={}) failed", bo_type, size));
    }
    let mut info = GetBoInfo { handle: req.handle, ..Default::default() };
    if ioctl(fd, IOCTL_GET_BO_INFO, &mut info) != 0 { return Err("AMDXDNA_GET_BO_INFO failed".into()); }
    let ptr = if bo_type == BO_DEV_HEAP {
        let res = mmap(std::ptr::null_mut(), size * 2, 0, 0x02 | 0x20, -1, 0);
        let base = ((res as usize) + size - 1) & !(size - 1);
        mmap(base as *mut c_void, size, 3, 0x01 | 0x10, fd, info.map_offset as i64)
    } else if info.vaddr != 0 && info.vaddr != INVALID_ADDR {
        info.vaddr as *mut c_void
    } else {
        mmap(std::ptr::null_mut(), size, 3, 0x01, fd, info.map_offset as i64)
    };
    if ptr as isize == -1 { return Err("mmap BO failed".into()); }
    Ok(Bo { handle: req.handle, xdna_addr: info.xdna_addr, ptr: ptr as *mut u8 })
}

/// The NPU's DMA is not cache-coherent with the CPU: write back before it reads,
/// and drop stale lines before the CPU reads what it wrote.
pub unsafe fn flush_cache(ptr: *const u8, len: usize) {
    #[cfg(target_arch = "x86_64")]
    {
        let mut i = 0;
        while i < len {
            std::arch::asm!("clflushopt [{}]", in(reg) ptr.add(i), options(nostack, preserves_flags));
            i += 64;
        }
        std::arch::asm!("sfence", options(nostack, preserves_flags));
    }
    #[cfg(not(target_arch = "x86_64"))]
    { let _ = (ptr, len); }
}

pub struct GemmSession {
    fd: c_int,
    ctx: u32,
    syncobj: u32,
    inst_handle: u32,
    inst_addr: u64,
    ninstr: u32,
    cmd: Vec<Bo>,
    c: Vec<Bo>,
    a: Vec<Bo>,
    units: Vec<Bo>,
    /// Activation rows per dispatch (the overlay's M).
    pub m: usize,
    pub dispatches: u64,
    pub bad_states: u64,
}
unsafe impl Send for GemmSession {}

impl GemmSession {
    /// `a_slots` activation buffers of `m x 1024` int8 are created (one per K-slice a caller needs at once).
    pub fn open(pdi_path: &str, inst_path: &str, m: usize, a_slots: usize) -> Result<GemmSession, String> {
        let pdi = std::fs::read(pdi_path).map_err(|e| format!("read {}: {}", pdi_path, e))?;
        let inst = std::fs::read(inst_path).map_err(|e| format!("read {}: {}", inst_path, e))?;
        let path = CString::new("/dev/accel/accel0").unwrap();
        let fd = unsafe { open(path.as_ptr(), 2) };
        if fd < 0 { return Err("cannot open /dev/accel/accel0 (amdxdna NPU)".into()); }
        unsafe {
            let pm = SetPowerMode { power_mode: 4, ..Default::default() };
            let mut st = SetState { param: 0, buffer_size: std::mem::size_of::<SetPowerMode>() as u32, buffer: &pm as *const _ as u64 };
            let _ = ioctl(fd, IOCTL_SET_STATE, &mut st);

            let _heap = create_bo(fd, BO_DEV_HEAP, 64 * 1024 * 1024)?;
            let qos = QosInfo { priority: 0x180, ..Default::default() };
            let mut ctx = CreateHwctx { qos_p: &qos as *const _ as u64, num_tiles: 32, ..Default::default() };
            if ioctl(fd, IOCTL_CREATE_HWCTX, &mut ctx) != 0 { close(fd); return Err("AMDXDNA_CREATE_HWCTX(32 tiles) failed".into()); }

            let pdi_bo = create_bo(fd, BO_DEV, (pdi.len() + 4095) & !4095)?;
            std::ptr::copy_nonoverlapping(pdi.as_ptr(), pdi_bo.ptr, pdi.len());
            let mut sb = SyncBo { handle: pdi_bo.handle, direction: 0, offset: 0, size: pdi.len() as u64 };
            ioctl(fd, IOCTL_SYNC_BO, &mut sb);
            let cu = ConfigCuSingle { num_cus: 1, cu_bo: pdi_bo.handle, cu_func: 0, ..Default::default() };
            let mut cfg = ConfigHwctx {
                handle: ctx.handle, param_type: 0,
                param_val: &cu as *const _ as u64, param_val_size: std::mem::size_of::<ConfigCuSingle>() as u32, pad: 0,
            };
            if ioctl(fd, IOCTL_CONFIG_HWCTX, &mut cfg) != 0 { close(fd); return Err("AMDXDNA_CONFIG_HWCTX failed".into()); }

            let inst_bo = create_bo(fd, BO_DEV, (inst.len() + 4095) & !4095)?;
            std::ptr::copy_nonoverlapping(inst.as_ptr(), inst_bo.ptr, inst.len());
            let mut sb2 = SyncBo { handle: inst_bo.handle, direction: 0, offset: 0, size: inst.len() as u64 };
            ioctl(fd, IOCTL_SYNC_BO, &mut sb2);

            let mut cmd = Vec::new();
            let mut c = Vec::new();
            for _ in 0..RING {
                cmd.push(create_bo(fd, BO_CMD, 4096)?);
                let cb = create_bo(fd, BO_SHMEM, m * UNIT * 4)?;
                std::ptr::write_bytes(cb.ptr, 0, m * UNIT * 4);
                flush_cache(cb.ptr, m * UNIT * 4);
                c.push(cb);
            }
            let mut a = Vec::new();
            for _ in 0..a_slots {
                let ab = create_bo(fd, BO_SHMEM, m * UNIT)?;
                std::ptr::write_bytes(ab.ptr, 0, m * UNIT);
                flush_cache(ab.ptr, m * UNIT);
                a.push(ab);
            }
            Ok(GemmSession {
                fd, ctx: ctx.handle, syncobj: ctx.syncobj_handle,
                inst_handle: inst_bo.handle, inst_addr: inst_bo.xdna_addr, ninstr: (inst.len() / 4) as u32,
                cmd, c, a, units: Vec::new(), m, dispatches: 0, bad_states: 0,
            })
        }
    }

    /// Allocate one zeroed 1024x1024 int8 weight unit, laid out `[k][n]`. Fill it, then `flush_unit`.
    pub fn add_unit(&mut self) -> Result<(usize, *mut i8), String> {
        let bo = unsafe { create_bo(self.fd, BO_SHMEM, UNIT * UNIT)? };
        let p = bo.ptr as *mut i8;
        self.units.push(bo);
        Ok((self.units.len() - 1, p))
    }
    pub fn flush_unit(&self, idx: usize) { unsafe { flush_cache(self.units[idx].ptr, UNIT * UNIT) } }
    pub fn unit_ptr(&self, idx: usize) -> *const i8 { self.units[idx].ptr as *const i8 }
    pub fn unit_count(&self) -> usize { self.units.len() }
    pub fn a_ptr(&self, slot: usize) -> *mut i8 { self.a[slot].ptr as *mut i8 }
    pub fn flush_a(&self, slot: usize, rows: usize) { unsafe { flush_cache(self.a[slot].ptr, rows * UNIT) } }

    unsafe fn wait(&self, seq: u64) -> Result<(), String> {
        let mut ts = Timespec { tv_sec: 0, tv_nsec: 0 };
        clock_gettime(1, &mut ts);
        let mut w = SyncobjTimelineWait {
            handles: &self.syncobj as *const u32 as u64,
            points: &seq as *const u64 as u64,
            timeout_nsec: (ts.tv_sec + 15) * 1_000_000_000 + ts.tv_nsec,
            count_handles: 1, flags: 1, ..Default::default()
        };
        if ioctl(self.fd, IOCTL_SYNCOBJ_TIMELINE_WAIT, &mut w) != 0 { return Err("NPU dispatch timed out (syncobj wait failed)".into()); }
        Ok(())
    }

    /// Run `jobs` = (activation slot, weight unit) through the ring. `sink(job_index, c)` receives the
    /// first `rows` rows of each result, `c[row * 1024 + n]`, in submission order.
    pub fn run(&mut self, jobs: &[(usize, usize)], rows: usize, mut sink: impl FnMut(usize, &[i32])) -> Result<(), String> {
        let mut pending: [Option<(usize, u64)>; RING] = [None; RING];
        let rows = rows.min(self.m);
        unsafe {
            for (j, &(a_slot, unit)) in jobs.iter().enumerate() {
                let r = j % RING;
                if let Some((pj, seq)) = pending[r].take() { self.collect(r, pj, seq, rows, &mut sink)?; }
                let pkt = self.cmd[r].ptr as *mut u32;
                *pkt.add(0) = 1u32 | ((1u32 + 12u32) << 12);
                *pkt.add(1) = 0x1;
                let op: u64 = 3;
                std::ptr::copy_nonoverlapping(&op as *const u64 as *const u8, pkt.add(2) as *mut u8, 8);
                std::ptr::copy_nonoverlapping(&self.inst_addr as *const u64 as *const u8, pkt.add(4) as *mut u8, 8);
                *pkt.add(6) = self.ninstr;
                let (av, bv, cv) = (self.a[a_slot].ptr as u64, self.units[unit].ptr as u64, self.c[r].ptr as u64);
                std::ptr::copy_nonoverlapping(&av as *const u64 as *const u8, pkt.add(7) as *mut u8, 8);
                std::ptr::copy_nonoverlapping(&bv as *const u64 as *const u8, pkt.add(9) as *mut u8, 8);
                std::ptr::copy_nonoverlapping(&cv as *const u64 as *const u8, pkt.add(11) as *mut u8, 8);
                let args = [self.inst_handle, self.a[a_slot].handle, self.units[unit].handle, self.c[r].handle];
                let mut ex = ExecCmd {
                    hwctx: self.ctx, cmd_handles: self.cmd[r].handle as u64, args: args.as_ptr() as u64,
                    cmd_count: 1, arg_count: 4, ..Default::default()
                };
                if ioctl(self.fd, IOCTL_EXEC_CMD, &mut ex) != 0 { return Err("AMDXDNA_EXEC_CMD failed".into()); }
                self.dispatches += 1;
                pending[r] = Some((j, ex.seq));
            }
            let n = jobs.len();
            for off in 0..RING {
                let r = (n + off) % RING;
                if let Some((pj, seq)) = pending[r].take() { self.collect(r, pj, seq, rows, &mut sink)?; }
            }
        }
        Ok(())
    }

    unsafe fn collect(&mut self, r: usize, job: usize, seq: u64, rows: usize, sink: &mut impl FnMut(usize, &[i32])) -> Result<(), String> {
        self.wait(seq)?;
        if (*(self.cmd[r].ptr as *const u32)) & 0xF != 4 { self.bad_states += 1; }
        flush_cache(self.c[r].ptr, rows * UNIT * 4);
        sink(job, std::slice::from_raw_parts(self.c[r].ptr as *const i32, rows * UNIT));
        Ok(())
    }
}

impl Drop for GemmSession {
    fn drop(&mut self) { unsafe { close(self.fd); } }
}
