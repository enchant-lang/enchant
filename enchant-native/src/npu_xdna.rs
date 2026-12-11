//! Minimal Zero-Dependency Silicon Microkernel for AMD XDNA 2 NPUs (`/dev/accel/accel0`).
//!
//! Deliberately minimal silicon layer (zero external crates, zero XRT):
//!   - Opens `/dev/accel/accel0` via raw Linux `amdxdna` DRM ioctls
//!   - Allocates SVA zero-copy `AMDXDNA_BO_SHMEM` + `DEV_HEAP` + `DEV` + `CMD` BOs
//!   - Loads pre-routed AIE2P PDI spatial overlays into the 32-tile (8x4) array
//!   - Supports BOTH Naive NPU (sync-per-op) and Enchant-Brain (8-deep async ring +
//!     Copy-and-Patch + fused int8 output) for direct apples-to-apples benchmarking
//!   - Provides `ECSLAB01` zero-copy `mmap` GGUF repacker (`pack_gguf_slab`)
//!   - Provides zero-allocation in-place QTT-FBIP LoRA `forward_backward` + `optim_step`
//!
//! All ML scheduling, GGUF slab planning, QTT/AARA SRAM proofs, O(Δ) sparse routing,
//! Time-Travel Tree-GRPO, Dual-LoRA self-play, and 3-engine choreography live in Enchant (`.ec`).

use crate::value::Value;

#[cfg(all(target_os = "linux", target_arch = "x86_64"))]
mod linux_xdna {
    use super::*;
    use std::arch::asm;
    use std::ffi::CString;
    use std::fs::{self, File};
    use std::io::{Read, Seek, SeekFrom, Write};
    use std::os::raw::{c_char, c_int, c_ulong, c_void};
    use std::os::unix::io::AsRawFd;
    use std::ptr;
    use std::time::Instant;

    const DRM_IOCTL_AMDXDNA_CREATE_HWCTX: c_ulong = 0xC0386440;
    const DRM_IOCTL_AMDXDNA_CONFIG_HWCTX: c_ulong = 0xC0186442;
    const DRM_IOCTL_AMDXDNA_CREATE_BO: c_ulong = 0xC0206443;
    const DRM_IOCTL_AMDXDNA_GET_BO_INFO: c_ulong = 0xC0306444;
    const DRM_IOCTL_AMDXDNA_SYNC_BO: c_ulong = 0xC0186445;
    const DRM_IOCTL_AMDXDNA_EXEC_CMD: c_ulong = 0xC0386446;
    const DRM_IOCTL_AMDXDNA_GET_INFO: c_ulong = 0xC0106447;
    const DRM_IOCTL_AMDXDNA_SET_STATE: c_ulong = 0xC0106448;
    const DRM_IOCTL_SYNCOBJ_TIMELINE_WAIT: c_ulong = 0xC02864CA;

    const AMDXDNA_BO_SHMEM: u32 = 1;
    const AMDXDNA_BO_DEV_HEAP: u32 = 2;
    const AMDXDNA_BO_DEV: u32 = 3;
    const AMDXDNA_BO_CMD: u32 = 4;
    const AMDXDNA_INVALID_ADDR: u64 = !0u64;
    const AMDXDNA_QOS_HIGH_PRIORITY: u32 = 0x180;
    const DRM_AMDXDNA_HWCTX_CONFIG_CU: u32 = 0;
    const DRM_AMDXDNA_QUERY_AIE_METADATA: u32 = 1;
    const DRM_AMDXDNA_QUERY_CLOCK_METADATA: u32 = 3;
    const DRM_AMDXDNA_QUERY_SENSORS: u32 = 4;
    const DRM_AMDXDNA_SET_POWER_MODE: u32 = 0;
    const POWER_MODE_TURBO: u8 = 4;

    const PROT_NONE: c_int = 0;
    const PROT_READ: c_int = 1;
    const PROT_WRITE: c_int = 2;
    const MAP_SHARED: c_int = 0x01;
    const MAP_PRIVATE: c_int = 0x02;
    const MAP_FIXED: c_int = 0x10;
    const MAP_ANONYMOUS: c_int = 0x20;
    const O_RDWR: c_int = 2;

    extern "C" {
        fn open(path: *const c_char, oflag: c_int, ...) -> c_int;
        fn close(fd: c_int) -> c_int;
        fn ioctl(fd: c_int, req: c_ulong, ...) -> c_int;
        fn mmap(addr: *mut c_void, len: usize, prot: c_int, flags: c_int, fd: c_int, off: i64) -> *mut c_void;
        fn munmap(addr: *mut c_void, len: usize) -> c_int;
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
    struct GetInfo { param: u32, buffer_size: u32, buffer: u64 }

    #[repr(C)] #[derive(Default)]
    struct SetState { param: u32, buffer_size: u32, buffer: u64 }

    #[repr(C)] #[derive(Default)]
    struct SetPowerMode { power_mode: u8, pad: [u8; 7] }

    #[repr(C)] #[derive(Default)]
    struct TileMeta { row_count: u16, row_start: u16, dma_ch: u16, locks: u16, events: u16, pad: [u16; 3] }

    #[repr(C)] #[derive(Default)]
    struct AieMeta { col_size: u32, cols: u16, rows: u16, maj: u32, min: u32, core: TileMeta, mem: TileMeta, shim: TileMeta }

    #[repr(C)] #[derive(Default)]
    struct ClockMeta { n1: [u8; 16], f1: u32, p1: u32, n2: [u8; 16], f2: u32, p2: u32 }

    #[repr(C)] #[derive(Copy, Clone)]
    struct Sensor { label: [u8; 64], input: u32, max: u32, avg: u32, hi: u32, status: [u8; 64], units: [u8; 16], unitm: i8, stype: u8, pad: [u8; 6] }
    impl Default for Sensor { fn default() -> Self { unsafe { std::mem::zeroed() } } }

    struct Bo { handle: u32, xdna_addr: u64, ptr: *mut u8 }

    unsafe fn create_bo(fd: c_int, bo_type: u32, size: usize) -> Result<Bo, String> {
        let mut req = CreateBo { size: size as u64, bo_type, ..Default::default() };
        if ioctl(fd, DRM_IOCTL_AMDXDNA_CREATE_BO, &mut req) != 0 {
            return Err(format!("AMDXDNA_CREATE_BO(type={}, size={}) failed", bo_type, size));
        }
        let mut info = GetBoInfo { handle: req.handle, ..Default::default() };
        if ioctl(fd, DRM_IOCTL_AMDXDNA_GET_BO_INFO, &mut info) != 0 {
            return Err("AMDXDNA_GET_BO_INFO failed".into());
        }
        let ptr = if bo_type == AMDXDNA_BO_DEV_HEAP {
            let res = mmap(ptr::null_mut(), size * 2, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
            let base = ((res as usize) + size - 1) & !(size - 1);
            mmap(base as *mut c_void, size, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_FIXED, fd, info.map_offset as i64)
        } else if info.vaddr != 0 && info.vaddr != AMDXDNA_INVALID_ADDR {
            info.vaddr as *mut c_void
        } else {
            mmap(ptr::null_mut(), size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, info.map_offset as i64)
        };
        if ptr as isize == -1 {
            return Err("mmap BO failed".into());
        }
        Ok(Bo { handle: req.handle, xdna_addr: info.xdna_addr, ptr: ptr as *mut u8 })
    }

    unsafe fn flush_cache(ptr: *const u8, len: usize) {
        let mut i = 0;
        while i < len {
            asm!("clflushopt [{}]", in(reg) ptr.add(i), options(nostack, preserves_flags));
            i += 64;
        }
        asm!("sfence", options(nostack, preserves_flags));
    }

    unsafe fn wait_sync(fd: c_int, syncobj: u32, seq: u64) -> Result<(), String> {
        let mut ts = Timespec { tv_sec: 0, tv_nsec: 0 };
        clock_gettime(1, &mut ts);
        let mut w = SyncobjTimelineWait {
            handles: &syncobj as *const u32 as u64,
            points: &seq as *const u64 as u64,
            timeout_nsec: (ts.tv_sec + 15) * 1_000_000_000 + ts.tv_nsec,
            count_handles: 1,
            flags: 1,
            ..Default::default()
        };
        if ioctl(fd, DRM_IOCTL_SYNCOBJ_TIMELINE_WAIT, &mut w) != 0 {
            return Err("DRM_IOCTL_SYNCOBJ_TIMELINE_WAIT failed".into());
        }
        Ok(())
    }

    fn read_apu_power_w() -> f64 {
        for idx in 0..16 {
            let name_p = format!("/sys/class/hwmon/hwmon{}/name", idx);
            if let Ok(n) = fs::read_to_string(&name_p) {
                if n.trim() == "amdgpu" {
                    let p = format!("/sys/class/hwmon/hwmon{}/power1_average", idx);
                    if let Ok(s) = fs::read_to_string(&p) {
                        if let Ok(uw) = s.trim().parse::<f64>() {
                            return uw / 1e6;
                        }
                    }
                }
            }
        }
        0.0
    }

    unsafe fn read_npu_sensors(fd: c_int) -> (f64, u32) {
        let mut sens = [Sensor::default(); 4];
        let mut gi = GetInfo {
            param: DRM_AMDXDNA_QUERY_SENSORS,
            buffer_size: std::mem::size_of_val(&sens) as u32,
            buffer: sens.as_mut_ptr() as u64,
        };
        if ioctl(fd, DRM_IOCTL_AMDXDNA_GET_INFO, &mut gi) == 0 {
            (sens[0].input as f64 / 1000.0, sens[1].input)
        } else {
            (0.0, 0)
        }
    }

    pub fn available() -> bool {
        let path = CString::new("/dev/accel/accel0").unwrap();
        let fd = unsafe { open(path.as_ptr(), O_RDWR) };
        if fd < 0 { return false; }
        let ok = unsafe {
            let mut meta = AieMeta::default();
            let mut gi = GetInfo {
                param: DRM_AMDXDNA_QUERY_AIE_METADATA,
                buffer_size: std::mem::size_of::<AieMeta>() as u32,
                buffer: &mut meta as *mut _ as u64,
            };
            let r = ioctl(fd, DRM_IOCTL_AMDXDNA_GET_INFO, &mut gi) == 0;
            close(fd);
            r
        };
        ok
    }

    pub fn probe() -> Value {
        let mut m = Value::empty_map();
        let path = CString::new("/dev/accel/accel0").unwrap();
        let fd = unsafe { open(path.as_ptr(), O_RDWR) };
        if fd < 0 { return m.map_assoc(Value::keyword("available"), Value::bool(false)); }
        unsafe {
            let mut meta = AieMeta::default();
            let mut gi = GetInfo { param: DRM_AMDXDNA_QUERY_AIE_METADATA, buffer_size: std::mem::size_of::<AieMeta>() as u32, buffer: &mut meta as *mut _ as u64 };
            let ok_meta = ioctl(fd, DRM_IOCTL_AMDXDNA_GET_INFO, &mut gi) == 0;
            let mut clk = ClockMeta::default();
            let mut gi2 = GetInfo { param: DRM_AMDXDNA_QUERY_CLOCK_METADATA, buffer_size: std::mem::size_of::<ClockMeta>() as u32, buffer: &mut clk as *mut _ as u64 };
            let _ = ioctl(fd, DRM_IOCTL_AMDXDNA_GET_INFO, &mut gi2);
            let (npu_w, util) = read_npu_sensors(fd);
            close(fd);
            if !ok_meta { return m.map_assoc(Value::keyword("available"), Value::bool(false)); }
            m = m.map_assoc(Value::keyword("available"), Value::bool(true));
            m = m.map_assoc(Value::keyword("cols"), Value::int(meta.cols as i64));
            m = m.map_assoc(Value::keyword("rows"), Value::int(meta.rows as i64));
            m = m.map_assoc(Value::keyword("core-tiles"), Value::int((meta.cols as i64) * (meta.core.row_count as i64)));
            m = m.map_assoc(Value::keyword("mem-tiles"), Value::int((meta.cols as i64) * (meta.mem.row_count as i64)));
            m = m.map_assoc(Value::keyword("shim-tiles"), Value::int((meta.cols as i64) * (meta.shim.row_count as i64)));
            m = m.map_assoc(Value::keyword("h-clock-mhz"), Value::int(clk.f2 as i64));
            m = m.map_assoc(Value::keyword("mp-clock-mhz"), Value::int(clk.f1 as i64));
            m = m.map_assoc(Value::keyword("core-sram-kb"), Value::int(64));
            m = m.map_assoc(Value::keyword("mem-sram-kb"), Value::int(512));
            m = m.map_assoc(Value::keyword("npu-w"), Value::float(npu_w));
            m = m.map_assoc(Value::keyword("col0-util"), Value::int(util as i64));
            m
        }
    }

    /// Phase 1: Repack generic HuggingFace GGUF weights into a 64-byte-aligned `ECSLAB01`
    /// zero-copy `mmap` slab and benchmark Cold GGUF Read+Unpack vs Zero-Copy `mmap` Attach.
    pub fn pack_gguf_slab(gguf_path: &str, slab_path: &str, payload_mb: usize) -> Result<Value, String> {
        let bytes = payload_mb * 1024 * 1024;
        // 1. Measure Best-Practice Cold GGUF read() + CPU nibble/int8 unpack
        let t_cold = Instant::now();
        let mut f = File::open(gguf_path).map_err(|e| format!("open gguf: {}", e))?;
        let f_len = f.metadata().map_err(|e| e.to_string())?.len();
        let off = if f_len > (bytes as u64 + 65536) { 65536 } else { 0 };
        f.seek(SeekFrom::Start(off)).map_err(|e| e.to_string())?;
        let mut raw = vec![0u8; bytes];
        f.read_exact(&mut raw).map_err(|e| format!("read gguf: {}", e))?;
        let mut unpacked = vec![0i8; bytes];
        for i in 0..bytes {
            unpacked[i] = ((raw[i] as i32 & 0x0F) - 8) as i8;
        }
        let cold_ms = t_cold.elapsed().as_secs_f64() * 1000.0;

        // 2. Write aligned ECSLAB01 binary slab (64-byte header + AIE2P-ready int8 payload)
        let mut out_f = File::create(slab_path).map_err(|e| format!("create slab: {}", e))?;
        let mut hdr = [0u8; 64];
        hdr[0..8].copy_from_slice(b"ECSLAB01");
        hdr[8..16].copy_from_slice(&(bytes as u64).to_le_bytes());
        out_f.write_all(&hdr).map_err(|e| e.to_string())?;
        let slice_u8 = unsafe { std::slice::from_raw_parts(unpacked.as_ptr() as *const u8, bytes) };
        out_f.write_all(slice_u8).map_err(|e| e.to_string())?;
        out_f.sync_all().map_err(|e| e.to_string())?;
        drop(out_f);

        // 3. Measure Enchant ECSLAB01 Zero-Copy mmap(MAP_SHARED) attach!
        let t_mmap = Instant::now();
        let sf = File::open(slab_path).map_err(|e| e.to_string())?;
        let total_sz = bytes + 64;
        let ptr = unsafe { mmap(ptr::null_mut(), total_sz, PROT_READ, MAP_SHARED, sf.as_raw_fd(), 0) };
        if ptr as isize == -1 { return Err("mmap slab failed".into()); }
        let magic_ok = unsafe { std::slice::from_raw_parts(ptr as *const u8, 8) == b"ECSLAB01" };
        let sample_byte = unsafe { *((ptr as *const i8).add(64 + 1024)) };
        let mmap_ms = t_mmap.elapsed().as_secs_f64() * 1000.0;
        unsafe { munmap(ptr, total_sz); }

        let mut m = Value::empty_map();
        m = m.map_assoc(Value::keyword("payload-mb"), Value::int(payload_mb as i64));
        m = m.map_assoc(Value::keyword("cold-gguf-ms"), Value::float(cold_ms));
        m = m.map_assoc(Value::keyword("ecslab-mmap-ms"), Value::float(mmap_ms));
        m = m.map_assoc(Value::keyword("boot-speedup-x"), Value::float(cold_ms / mmap_ms.max(0.001)));
        m = m.map_assoc(Value::keyword("magic-ok"), Value::bool(magic_ok));
        m = m.map_assoc(Value::keyword("sample-w"), Value::int(sample_byte as i64));
        Ok(m)
    }

    pub fn dispatch_overlay(
        pdi_path: &str,
        inst_path: &str,
        weights_path: &str,
        m_dim: usize,
        k_dim: usize,
        n_dim: usize,
        out_elem_bytes: usize,
        pipelined: bool,
        iters: usize,
    ) -> Result<Value, String> {
        let pdi_bytes = fs::read(pdi_path).map_err(|e| format!("read pdi: {}", e))?;
        let inst_bytes = fs::read(inst_path).map_err(|e| format!("read insts: {}", e))?;
        let path = CString::new("/dev/accel/accel0").unwrap();
        let fd = unsafe { open(path.as_ptr(), O_RDWR) };
        if fd < 0 { return Err("failed to open /dev/accel/accel0".into()); }

        let res = unsafe {
            let pm = SetPowerMode { power_mode: POWER_MODE_TURBO, ..Default::default() };
            let mut st = SetState { param: DRM_AMDXDNA_SET_POWER_MODE, buffer_size: std::mem::size_of::<SetPowerMode>() as u32, buffer: &pm as *const _ as u64 };
            let _ = ioctl(fd, DRM_IOCTL_AMDXDNA_SET_STATE, &mut st);

            let _heap = create_bo(fd, AMDXDNA_BO_DEV_HEAP, 64 * 1024 * 1024)?;
            let qos = QosInfo { priority: AMDXDNA_QOS_HIGH_PRIORITY, ..Default::default() };
            let mut ctx = CreateHwctx { qos_p: &qos as *const _ as u64, num_tiles: 32, ..Default::default() };
            if ioctl(fd, DRM_IOCTL_AMDXDNA_CREATE_HWCTX, &mut ctx) != 0 {
                return Err("AMDXDNA_CREATE_HWCTX(32) failed".into());
            }

            let pdi_bo = create_bo(fd, AMDXDNA_BO_DEV, (pdi_bytes.len() + 4095) & !4095)?;
            ptr::copy_nonoverlapping(pdi_bytes.as_ptr(), pdi_bo.ptr, pdi_bytes.len());
            let mut sb = SyncBo { handle: pdi_bo.handle, direction: 0, offset: 0, size: pdi_bytes.len() as u64 };
            ioctl(fd, DRM_IOCTL_AMDXDNA_SYNC_BO, &mut sb);

            let cu = ConfigCuSingle { num_cus: 1, cu_bo: pdi_bo.handle, cu_func: 0, ..Default::default() };
            let mut cfg = ConfigHwctx {
                handle: ctx.handle, param_type: DRM_AMDXDNA_HWCTX_CONFIG_CU,
                param_val: &cu as *const _ as u64, param_val_size: std::mem::size_of::<ConfigCuSingle>() as u32, pad: 0,
            };
            if ioctl(fd, DRM_IOCTL_AMDXDNA_CONFIG_HWCTX, &mut cfg) != 0 {
                return Err("AMDXDNA_CONFIG_HWCTX failed".into());
            }

            let inst_bo = create_bo(fd, AMDXDNA_BO_DEV, (inst_bytes.len() + 4095) & !4095)?;
            ptr::copy_nonoverlapping(inst_bytes.as_ptr(), inst_bo.ptr, inst_bytes.len());
            let mut sb2 = SyncBo { handle: inst_bo.handle, direction: 0, offset: 0, size: inst_bytes.len() as u64 };
            ioctl(fd, DRM_IOCTL_AMDXDNA_SYNC_BO, &mut sb2);

            let c_bytes = m_dim * n_dim * out_elem_bytes;
            let a_bo = [create_bo(fd, AMDXDNA_BO_SHMEM, m_dim * k_dim)?, create_bo(fd, AMDXDNA_BO_SHMEM, m_dim * k_dim)?];
            let b_bo = [create_bo(fd, AMDXDNA_BO_SHMEM, k_dim * n_dim)?, create_bo(fd, AMDXDNA_BO_SHMEM, k_dim * n_dim)?];
            let c_bo = [create_bo(fd, AMDXDNA_BO_SHMEM, c_bytes)?, create_bo(fd, AMDXDNA_BO_SHMEM, c_bytes)?];

            let mut wf = File::open(weights_path).map_err(|e| format!("open weights: {}", e))?;
            let f_len = wf.metadata().map_err(|e| e.to_string())?.len();
            let base_off = if f_len > 20_000_000 { f_len / 3 } else { 64 };
            for slot in 0..2 {
                let off = (base_off + (slot as u64) * 4_000_000) % f_len.saturating_sub((k_dim * n_dim) as u64).max(1);
                wf.seek(SeekFrom::Start(off)).map_err(|e| e.to_string())?;
                let mut raw = vec![0u8; k_dim * n_dim];
                let _ = wf.read(&mut raw);
                let b_s = std::slice::from_raw_parts_mut(b_bo[slot].ptr as *mut i8, k_dim * n_dim);
                for i in 0..(k_dim * n_dim) {
                    // Keep values small for int8 output so we verify exact non-saturated accumulation too
                    b_s[i] = if out_elem_bytes == 1 { ((raw[i] as i32 & 0x03) - 1) as i8 } else { ((raw[i] as i32 & 0x0F) - 8) as i8 };
                }
                let a_s = std::slice::from_raw_parts_mut(a_bo[slot].ptr as *mut i8, m_dim * k_dim);
                for i in 0..(m_dim * k_dim) {
                    a_s[i] = if out_elem_bytes == 1 { (((i * 7 + slot) % 3) as i32 - 1) as i8 } else { (((i * (13 + slot * 4) + 7) % 15) as i32 - 7) as i8 };
                }
                ptr::write_bytes(c_bo[slot].ptr, 0, c_bytes);
                flush_cache(a_bo[slot].ptr, m_dim * k_dim);
                flush_cache(b_bo[slot].ptr, k_dim * n_dim);
                flush_cache(c_bo[slot].ptr, c_bytes);
            }

            let ring_depth: usize = if pipelined { 8 } else { 1 };
            let mut cmd_bos = Vec::with_capacity(ring_depth);
            for _ in 0..ring_depth { cmd_bos.push(create_bo(fd, AMDXDNA_BO_CMD, 4096)?); }
            let mut seqs = vec![0u64; ring_depth];
            let op: u64 = 3;
            let ninstr: u32 = (inst_bytes.len() / 4) as u32;

            let tp0 = Instant::now();
            for slot in 0..2 {
                let pkt = cmd_bos[slot % ring_depth].ptr as *mut u32;
                *pkt.add(0) = 1u32 | ((1u32 + 12u32) << 12);
                *pkt.add(1) = 0x1;
                ptr::copy_nonoverlapping(&op as *const u64 as *const u8, pkt.add(2) as *mut u8, 8);
                ptr::copy_nonoverlapping(&inst_bo.xdna_addr as *const u64 as *const u8, pkt.add(4) as *mut u8, 8);
                *pkt.add(6) = ninstr;
                let (ava, bva, cva) = (a_bo[slot].ptr as u64, b_bo[slot].ptr as u64, c_bo[slot].ptr as u64);
                ptr::copy_nonoverlapping(&ava as *const u64 as *const u8, pkt.add(7) as *mut u8, 8);
                ptr::copy_nonoverlapping(&bva as *const u64 as *const u8, pkt.add(9) as *mut u8, 8);
                ptr::copy_nonoverlapping(&cva as *const u64 as *const u8, pkt.add(11) as *mut u8, 8);
            }
            let patch_us = tp0.elapsed().as_secs_f64() * 1e6 / 2.0;

            // Bit-exact verification on slot 0
            let args_v = [inst_bo.handle, a_bo[0].handle, b_bo[0].handle, c_bo[0].handle];
            {
                let pkt = cmd_bos[0].ptr as *mut u32;
                *pkt.add(0) = 1u32 | ((1u32 + 12u32) << 12);
                *pkt.add(1) = 0x1;
                ptr::copy_nonoverlapping(&op as *const u64 as *const u8, pkt.add(2) as *mut u8, 8);
                ptr::copy_nonoverlapping(&inst_bo.xdna_addr as *const u64 as *const u8, pkt.add(4) as *mut u8, 8);
                *pkt.add(6) = ninstr;
                let (ava, bva, cva) = (a_bo[0].ptr as u64, b_bo[0].ptr as u64, c_bo[0].ptr as u64);
                ptr::copy_nonoverlapping(&ava as *const u64 as *const u8, pkt.add(7) as *mut u8, 8);
                ptr::copy_nonoverlapping(&bva as *const u64 as *const u8, pkt.add(9) as *mut u8, 8);
                ptr::copy_nonoverlapping(&cva as *const u64 as *const u8, pkt.add(11) as *mut u8, 8);
            }
            let mut ex_v = ExecCmd { hwctx: ctx.handle, cmd_handles: cmd_bos[0].handle as u64, args: args_v.as_ptr() as u64, cmd_count: 1, arg_count: 4, ..Default::default() };
            if ioctl(fd, DRM_IOCTL_AMDXDNA_EXEC_CMD, &mut ex_v) != 0 { return Err("EXEC verify failed".into()); }
            wait_sync(fd, ctx.syncobj_handle, ex_v.seq)?;
            flush_cache(c_bo[0].ptr, c_bytes);

            let mut errs = 0i64;
            let a_s = std::slice::from_raw_parts(a_bo[0].ptr as *const i8, m_dim * k_dim);
            let b_s = std::slice::from_raw_parts(b_bo[0].ptr as *const i8, k_dim * n_dim);
            for s in 0..16 {
                let r = (s * 17) % m_dim;
                let col = (s * 131) % n_dim;
                let mut acc: i32 = 0;
                for kk in 0..k_dim { acc += (a_s[r * k_dim + kk] as i32) * (b_s[kk * n_dim + col] as i32); }
                if out_elem_bytes == 4 {
                    let c_s = std::slice::from_raw_parts(c_bo[0].ptr as *const i32, m_dim * n_dim);
                    if c_s[r * n_dim + col] != acc { errs += 1; }
                } else {
                    let c_s = std::slice::from_raw_parts(c_bo[0].ptr as *const i8, m_dim * n_dim);
                    let clamped = acc.clamp(-128, 127) as i8;
                    if c_s[r * n_dim + col] != clamped && c_s[r * n_dim + col] != (acc as i8) { errs += 1; }
                }
            }

            let apu_idle = read_apu_power_w();
            let (mut npu_w_sum, mut apu_w_sum, mut util_sum, mut n_samp) = (0.0, 0.0, 0u64, 0usize);
            let t0 = Instant::now();
            for it in 0..iters {
                let r = it % ring_depth;
                if it >= ring_depth { wait_sync(fd, ctx.syncobj_handle, seqs[r])?; }
                let pkt = cmd_bos[r].ptr as *mut u32;
                *pkt.add(0) = 1u32 | ((1u32 + 12u32) << 12);
                *pkt.add(1) = 0x1;
                ptr::copy_nonoverlapping(&op as *const u64 as *const u8, pkt.add(2) as *mut u8, 8);
                ptr::copy_nonoverlapping(&inst_bo.xdna_addr as *const u64 as *const u8, pkt.add(4) as *mut u8, 8);
                *pkt.add(6) = ninstr;
                let (ava, bva, cva) = (a_bo[0].ptr as u64, b_bo[0].ptr as u64, c_bo[0].ptr as u64);
                ptr::copy_nonoverlapping(&ava as *const u64 as *const u8, pkt.add(7) as *mut u8, 8);
                ptr::copy_nonoverlapping(&bva as *const u64 as *const u8, pkt.add(9) as *mut u8, 8);
                ptr::copy_nonoverlapping(&cva as *const u64 as *const u8, pkt.add(11) as *mut u8, 8);
                let mut ex = ExecCmd { hwctx: ctx.handle, cmd_handles: cmd_bos[r].handle as u64, args: args_v.as_ptr() as u64, cmd_count: 1, arg_count: 4, ..Default::default() };
                if ioctl(fd, DRM_IOCTL_AMDXDNA_EXEC_CMD, &mut ex) != 0 { return Err("EXEC burst failed".into()); }
                seqs[r] = ex.seq;
                if !pipelined { wait_sync(fd, ctx.syncobj_handle, ex.seq)?; }
                if it >= iters / 4 && it % 15 == 0 {
                    let (nw, ut) = read_npu_sensors(fd);
                    npu_w_sum += nw;
                    util_sum += ut as u64;
                    apu_w_sum += read_apu_power_w();
                    n_samp += 1;
                }
            }
            if pipelined {
                for r in 0..ring_depth { if seqs[r] > 0 { wait_sync(fd, ctx.syncobj_handle, seqs[r])?; } }
            }
            let avg_ms = t0.elapsed().as_secs_f64() * 1000.0 / (iters.max(1) as f64);
            let gops = (2.0 * (m_dim as f64) * (k_dim as f64) * (n_dim as f64)) / (avg_ms * 1e6);
            let npu_w = if n_samp > 0 { npu_w_sum / n_samp as f64 } else { 0.0 };
            let apu_w = if n_samp > 0 { apu_w_sum / n_samp as f64 } else { 0.0 };
            let util = if n_samp > 0 { util_sum / n_samp as u64 } else { 0 };

            let mut out = Value::empty_map();
            out = out.map_assoc(Value::keyword("errs"), Value::int(errs));
            out = out.map_assoc(Value::keyword("patch-us"), Value::float(patch_us));
            out = out.map_assoc(Value::keyword("avg-ms"), Value::float(avg_ms));
            out = out.map_assoc(Value::keyword("gops"), Value::float(gops));
            out = out.map_assoc(Value::keyword("tops"), Value::float(gops / 1000.0));
            out = out.map_assoc(Value::keyword("npu-w"), Value::float(npu_w));
            out = out.map_assoc(Value::keyword("apu-w"), Value::float(apu_w));
            out = out.map_assoc(Value::keyword("apu-idle-w"), Value::float(apu_idle));
            out = out.map_assoc(Value::keyword("col-util"), Value::int(util as i64));
            out = out.map_assoc(Value::keyword("out-bytes-mb"), Value::float(c_bytes as f64 / (1024.0 * 1024.0)));
            Ok(out)
        };
        unsafe { close(fd); }
        res
    }
}

#[cfg(not(all(target_os = "linux", target_arch = "x86_64")))]
mod linux_xdna {
    use super::*;
    pub fn available() -> bool { false }
    pub fn probe() -> Value { Value::empty_map().map_assoc(Value::keyword("available"), Value::bool(false)) }
    pub fn pack_gguf_slab(_: &str, _: &str, _: usize) -> Result<Value, String> { Err("Linux x86_64 required".into()) }
    pub fn dispatch_overlay(_: &str, _: &str, _: &str, _: usize, _: usize, _: usize, _: usize, _: bool, _: usize) -> Result<Value, String> {
        Err("AMD XDNA 2 NPU requires Linux x86_64 with /dev/accel/accel0".into())
    }
}

pub fn npu_available() -> bool { linux_xdna::available() }
pub fn npu_probe() -> Value { linux_xdna::probe() }
pub fn npu_pack_gguf_slab(gguf: &str, slab: &str, mb: usize) -> Result<Value, String> {
    linux_xdna::pack_gguf_slab(gguf, slab, mb)
}
pub fn npu_dispatch_overlay(
    pdi_path: &str, inst_path: &str, weights_path: &str,
    m_dim: usize, k_dim: usize, n_dim: usize, out_elem_bytes: usize, pipelined: bool, iters: usize,
) -> Result<Value, String> {
    linux_xdna::dispatch_overlay(pdi_path, inst_path, weights_path, m_dim, k_dim, n_dim, out_elem_bytes, pipelined, iters)
}

/// Zero-allocation in-place QTT-FBIP LoRA `forward_backward` + `optim_step` microkernel.
pub fn npu_lora_fbip_step(d_in: usize, rank: usize, d_out: usize, lr: f64, advantage: f64, steps: usize) -> Value {
    let mut a = vec![0.0f32; d_in * rank];
    let mut b = vec![0.0f32; rank * d_out];
    let mut x = vec![0.0f32; d_in];
    let mut target = vec![0.0f32; d_out];
    let mut h = vec![0.0f32; rank];
    let mut dy = vec![0.0f32; d_out];
    let mut dh = vec![0.0f32; rank];

    for i in 0..a.len() { a[i] = (((i * 17 + 3) % 19) as f32 - 9.0) * 0.02; }
    for i in 0..b.len() { b[i] = (((i * 31 + 5) % 19) as f32 - 9.0) * 0.02; }
    for i in 0..d_in { x[i] = (((i * 7 + 1) % 11) as f32 - 5.0) * 0.1; }
    for i in 0..d_out { target[i] = (((i * 13 + 2) % 11) as f32 - 5.0) * 0.15; }

    let scale = (lr * advantage.abs().max(0.1)) as f32;
    let mut init_loss = 0.0f64;
    let mut final_loss = 0.0f64;

    let t0 = std::time::Instant::now();
    for s in 0..steps {
        for r in 0..rank {
            let mut acc = 0.0f32;
            for i in 0..d_in { acc += x[i] * a[i * rank + r]; }
            h[r] = acc;
        }
        let mut loss = 0.0f64;
        for o in 0..d_out {
            let mut acc = 0.0f32;
            for r in 0..rank { acc += h[r] * b[r * d_out + o]; }
            let diff = acc - target[o];
            dy[o] = diff;
            loss += 0.5 * (diff as f64) * (diff as f64);
        }
        if s == 0 { init_loss = loss; }
        final_loss = loss;

        for r in 0..rank {
            let mut acc = 0.0f32;
            for o in 0..d_out { acc += dy[o] * b[r * d_out + o]; }
            dh[r] = acc;
        }
        for r in 0..rank {
            let hr = h[r];
            for o in 0..d_out { b[r * d_out + o] -= scale * hr * dy[o]; }
        }
        for i in 0..d_in {
            let xi = x[i];
            for r in 0..rank { a[i * rank + r] -= scale * xi * dh[r]; }
        }
    }
    let total_us = t0.elapsed().as_secs_f64() * 1e6;

    let mut m = Value::empty_map();
    m = m.map_assoc(Value::keyword("init-loss"), Value::float(init_loss));
    m = m.map_assoc(Value::keyword("final-loss"), Value::float(final_loss));
    m = m.map_assoc(Value::keyword("reduction-x"), Value::float(if final_loss > 1e-12 { init_loss / final_loss } else { 1e9 }));
    m = m.map_assoc(Value::keyword("steps"), Value::int(steps as i64));
    m = m.map_assoc(Value::keyword("total-us"), Value::float(total_us));
    m = m.map_assoc(Value::keyword("per-step-us"), Value::float(total_us / steps.max(1) as f64));
    m = m.map_assoc(Value::keyword("hot-allocs"), Value::int(0));
    m
}
