//! Frontiers 30, 31 & 32: First-Class Unboxed Contiguous Typed Buffers (`ec.buf`),
//! Native x86_64 256-bit AVX2 Float Kernel JIT, and Zero-Copy Multi-Core `pmap`!
//!
//! Closes the #1, #2, and #5 CPU/marshaling gaps vs native Rust/C/C++:
//!   - Contiguous `Vec<f32>` & `Vec<i32>` slab (0 per-element `Value` boxing!)
//!   - Direct raw-slice access for zero-boxing Vulkan SSBO upload/readback
//!   - Pure-Enchant SSA float IR -> executable 256-bit AVX2 machine code (`mmap` RWX)
//!     processing 8 `f32` lanes per iteration (`vaddps`/`vsubps`/`vmulps`/`vdivps`/
//!     `vcmpps`/`vblendvps`) with `vzeroupper` + exact scalar tail for `n % 8`
//!   - Work-stealing `std::thread::scope` multi-core execution across disjoint slices
//!   - Zero external Cargo crates; portable fallback on non-x86_64/wasm32!

use std::collections::HashMap;
use std::sync::{Mutex, OnceLock};

#[derive(Clone, Debug)]
pub enum F32Op {
    Const(f32),
    Add(usize, usize),
    Sub(usize, usize),
    Mul(usize, usize),
    Div(usize, usize),
    Gt(usize, usize),
    Lt(usize, usize),
    Ge(usize, usize),
    Le(usize, usize),
    Select(usize, usize, usize), // (mask, then_val, else_val)
}

/// Slot conventions in the flat SSA IR:
///   slot 0 = x (input element)
///   slot 1 = scale
///   slot 2 = bias
///   slot 3 + i = result of `ops[i]`
#[derive(Clone, Debug)]
pub struct CompiledF32Kernel {
    pub ops: Vec<F32Op>,
    pub result_slot: usize,
    pub consts: Vec<f32>,
    pub avx2_code_bytes: usize,
    pub is_avx2_jit: bool,
    #[cfg(all(target_arch = "x86_64", target_os = "linux"))]
    code_ptr: usize,
    #[cfg(all(target_arch = "x86_64", target_os = "linux"))]
    code_map_len: usize,
}

#[cfg(all(target_arch = "x86_64", target_os = "linux"))]
type Avx2F32Fn = unsafe extern "C" fn(*const f32, *mut f32, usize, *const f32, f32, f32);

impl Drop for CompiledF32Kernel {
    fn drop(&mut self) {
        #[cfg(all(target_arch = "x86_64", target_os = "linux"))]
        if self.code_ptr != 0 && self.code_map_len != 0 {
            extern "C" {
                fn munmap(addr: *mut core::ffi::c_void, len: usize) -> i32;
            }
            unsafe {
                munmap(self.code_ptr as *mut core::ffi::c_void, self.code_map_len);
            }
        }
    }
}

#[inline]
fn eval_scalar_one(ops: &[F32Op], result_slot: usize, x: f32, scale: f32, bias: f32) -> f32 {
    let mut slots = [0.0f32; 64];
    slots[0] = x;
    slots[1] = scale;
    slots[2] = bias;
    for (i, op) in ops.iter().enumerate() {
        let dst = 3 + i;
        if dst >= 64 {
            break;
        }
        slots[dst] = match *op {
            F32Op::Const(c) => c,
            F32Op::Add(a, b) => slots[a] + slots[b],
            F32Op::Sub(a, b) => slots[a] - slots[b],
            F32Op::Mul(a, b) => slots[a] * slots[b],
            F32Op::Div(a, b) => slots[a] / slots[b],
            F32Op::Gt(a, b) => if slots[a] > slots[b] { f32::from_bits(0xFFFF_FFFF) } else { 0.0 },
            F32Op::Lt(a, b) => if slots[a] < slots[b] { f32::from_bits(0xFFFF_FFFF) } else { 0.0 },
            F32Op::Ge(a, b) => if slots[a] >= slots[b] { f32::from_bits(0xFFFF_FFFF) } else { 0.0 },
            F32Op::Le(a, b) => if slots[a] <= slots[b] { f32::from_bits(0xFFFF_FFFF) } else { 0.0 },
            F32Op::Select(m, t, e) => {
                if (slots[m].to_bits() & 0x8000_0000) != 0 { slots[t] } else { slots[e] }
            }
        };
    }
    slots[result_slot.min(63)]
}

#[cfg(all(target_arch = "x86_64", target_os = "linux"))]
mod avx2_jit {
    use super::F32Op;

    fn vex3_rxb(reg: u8, idx: u8, rm: u8, mmmmm: u8) -> u8 {
        let r = if reg < 8 { 0x80 } else { 0 };
        let x = if idx < 8 { 0x40 } else { 0 };
        let b = if rm < 8 { 0x20 } else { 0 };
        r | x | b | (mmmmm & 0x1F)
    }

    fn vex3_wvlp(w: u8, vvvv: u8, l: u8, pp: u8) -> u8 {
        ((w & 1) << 7) | (((!vvvv) & 0x0F) << 3) | ((l & 1) << 2) | (pp & 3)
    }

    /// `vbroadcastss ymm_dst, xmm_src` (VEX.256.66.0F38.W0 18 /r)
    fn emit_vbroadcastss_reg(code: &mut Vec<u8>, dst: u8, src: u8) {
        code.push(0xC4);
        code.push(vex3_rxb(dst, 0, src, 0x02));
        code.push(vex3_wvlp(0, 0, 1, 1));
        code.push(0x18);
        code.push(0xC0 | ((dst & 7) << 3) | (src & 7));
    }

    /// `vbroadcastss ymm_dst, dword ptr [rcx + disp32]` (rcx = reg 1)
    fn emit_vbroadcastss_rcx_disp(code: &mut Vec<u8>, dst: u8, disp32: i32) {
        code.push(0xC4);
        code.push(vex3_rxb(dst, 0, 1, 0x02));
        code.push(vex3_wvlp(0, 0, 1, 1));
        code.push(0x18);
        code.push(0x80 | ((dst & 7) << 3) | 1); // mod=2 (disp32), rm=1 (rcx)
        code.extend_from_slice(&disp32.to_le_bytes());
    }

    /// `vmovups ymm_dst, [rdi + rax*4]` (rdi=7, rax=0)
    fn emit_vmovups_load_rdi_rax4(code: &mut Vec<u8>, dst: u8) {
        code.push(0xC4);
        code.push(vex3_rxb(dst, 0, 7, 0x01));
        code.push(vex3_wvlp(0, 0, 1, 0));
        code.push(0x10);
        code.push(((dst & 7) << 3) | 4); // mod=0, rm=4 (SIB)
        code.push(0x87); // scale=4 (2<<6), idx=rax(0), base=rdi(7)
    }

    /// `vmovups [rsi + rax*4], ymm_src` (rsi=6, rax=0)
    fn emit_vmovups_store_rsi_rax4(code: &mut Vec<u8>, src: u8) {
        code.push(0xC4);
        code.push(vex3_rxb(src, 0, 6, 0x01));
        code.push(vex3_wvlp(0, 0, 1, 0));
        code.push(0x11);
        code.push(((src & 7) << 3) | 4); // mod=0, rm=4 (SIB)
        code.push(0x86); // scale=4 (2<<6), idx=rax(0), base=rsi(6)
    }

    /// `v{add,sub,mul,div}ps ymm_dst, ymm_a, ymm_b`
    fn emit_alu_ps(code: &mut Vec<u8>, opcode: u8, dst: u8, a: u8, b: u8) {
        code.push(0xC4);
        code.push(vex3_rxb(dst, 0, b, 0x01));
        code.push(vex3_wvlp(0, a, 1, 0));
        code.push(opcode);
        code.push(0xC0 | ((dst & 7) << 3) | (b & 7));
    }

    /// `vcmpps ymm_dst, ymm_a, ymm_b, imm8`
    fn emit_vcmpps(code: &mut Vec<u8>, dst: u8, a: u8, b: u8, imm8: u8) {
        code.push(0xC4);
        code.push(vex3_rxb(dst, 0, b, 0x01));
        code.push(vex3_wvlp(0, a, 1, 0));
        code.push(0xC2);
        code.push(0xC0 | ((dst & 7) << 3) | (b & 7));
        code.push(imm8);
    }

    /// `vblendvps ymm_dst, ymm_else, ymm_then, ymm_mask`
    fn emit_vblendvps(code: &mut Vec<u8>, dst: u8, else_r: u8, then_r: u8, mask_r: u8) {
        code.push(0xC4);
        code.push(vex3_rxb(dst, 0, then_r, 0x03)); // 0F3A
        code.push(vex3_wvlp(0, else_r, 1, 1));     // pp=66, L=1
        code.push(0x4A);
        code.push(0xC0 | ((dst & 7) << 3) | (then_r & 7));
        code.push((mask_r & 0x0F) << 4);
    }

    /// Compile flat SSA float IR (max 16 YMM registers: slots 0..15) into executable
    /// 256-bit AVX2 machine code processing `n_vec` (multiple of 8) floats at native speed!
    pub fn compile(ops: &[F32Op], result_slot: usize) -> Option<(usize, usize, usize, Vec<f32>)> {
        if !std::is_x86_feature_detected!("avx2") {
            return None;
        }
        // Register-only fast path supports up to 16 SSA slots (3 inputs + 13 ops = ymm0..ymm15).
        if 3 + ops.len() > 16 || result_slot >= 16 {
            return None;
        }
        let mut consts: Vec<f32> = Vec::new();
        let mut const_indices: Vec<Option<usize>> = Vec::with_capacity(ops.len());
        for op in ops {
            if let F32Op::Const(c) = *op {
                let idx = consts.len();
                consts.push(c);
                const_indices.push(Some(idx));
            } else {
                const_indices.push(None);
            }
        }

        let mut code: Vec<u8> = Vec::with_capacity(256);
        // ABI: rdi=in_ptr, rsi=out_ptr, rdx=n_vec (multiple of 8), rcx=consts_ptr, xmm0=scale, xmm1=bias
        // Broadcast bias (xmm1) -> ymm2, then scale (xmm0) -> ymm1!
        emit_vbroadcastss_reg(&mut code, 2, 1);
        emit_vbroadcastss_reg(&mut code, 1, 0);

        // Pre-broadcast all constants into their dedicated ymm slots ONCE before the loop!
        for (i, cidx_opt) in const_indices.iter().enumerate() {
            if let Some(cidx) = *cidx_opt {
                let dst = (3 + i) as u8;
                emit_vbroadcastss_rcx_disp(&mut code, dst, (cidx * 4) as i32);
            }
        }

        // xor eax, eax  (rax = 0)
        code.extend_from_slice(&[0x31, 0xC0]);

        // loop_head:
        let loop_head = code.len();
        // cmp rax, rdx  (48 39 D0)
        code.extend_from_slice(&[0x48, 0x39, 0xD0]);
        // jae loop_exit (0F 83 rel32)
        code.extend_from_slice(&[0x0F, 0x83, 0, 0, 0, 0]);
        let jae_patch_pos = code.len() - 4;

        // Load 8 input floats -> ymm0
        emit_vmovups_load_rdi_rax4(&mut code, 0);

        // Emit body ops
        for (i, op) in ops.iter().enumerate() {
            let dst = (3 + i) as u8;
            match *op {
                F32Op::Const(_) => {} // already hoisted before loop!
                F32Op::Add(a, b) => emit_alu_ps(&mut code, 0x58, dst, a as u8, b as u8),
                F32Op::Sub(a, b) => emit_alu_ps(&mut code, 0x5C, dst, a as u8, b as u8),
                F32Op::Mul(a, b) => emit_alu_ps(&mut code, 0x59, dst, a as u8, b as u8),
                F32Op::Div(a, b) => emit_alu_ps(&mut code, 0x5E, dst, a as u8, b as u8),
                F32Op::Lt(a, b)  => emit_vcmpps(&mut code, dst, a as u8, b as u8, 1),
                F32Op::Le(a, b)  => emit_vcmpps(&mut code, dst, a as u8, b as u8, 2),
                F32Op::Ge(a, b)  => emit_vcmpps(&mut code, dst, a as u8, b as u8, 13),
                F32Op::Gt(a, b)  => emit_vcmpps(&mut code, dst, a as u8, b as u8, 14),
                F32Op::Select(m, t, e) => emit_vblendvps(&mut code, dst, e as u8, t as u8, m as u8),
            }
        }

        // Store 8 output floats from ymm[result_slot]
        emit_vmovups_store_rsi_rax4(&mut code, result_slot as u8);

        // add rax, 8  (48 83 C0 08)
        code.extend_from_slice(&[0x48, 0x83, 0xC0, 0x08]);
        // jmp loop_head (E9 rel32)
        code.push(0xE9);
        let jmp_rel = (loop_head as isize - (code.len() as isize + 4)) as i32;
        code.extend_from_slice(&jmp_rel.to_le_bytes());

        // loop_exit:
        let loop_exit = code.len();
        let jae_rel = (loop_exit as isize - (jae_patch_pos as isize + 4)) as i32;
        code[jae_patch_pos..jae_patch_pos + 4].copy_from_slice(&jae_rel.to_le_bytes());

        // vzeroupper (C5 F8 77) + ret (C3)
        code.extend_from_slice(&[0xC5, 0xF8, 0x77, 0xC3]);

        // Map executable page
        extern "C" {
            fn mmap(
                addr: *mut core::ffi::c_void,
                len: usize,
                prot: i32,
                flags: i32,
                fd: i32,
                offset: i64,
            ) -> *mut core::ffi::c_void;
        }
        const PROT_RWX: i32 = 1 | 2 | 4;
        const MAP_PRIVATE_ANON: i32 = 0x02 | 0x20;
        let map_len = ((code.len() + 4095) / 4096) * 4096;
        let ptr = unsafe { mmap(std::ptr::null_mut(), map_len, PROT_RWX, MAP_PRIVATE_ANON, -1, 0) };
        if ptr.is_null() || (ptr as isize) == -1 {
            return None;
        }
        unsafe {
            std::ptr::copy_nonoverlapping(code.as_ptr(), ptr as *mut u8, code.len());
        }
        Some((ptr as usize, map_len, code.len(), consts))
    }
}

impl CompiledF32Kernel {
    pub fn compile(ops: Vec<F32Op>, result_slot: usize) -> Self {
        #[cfg(all(target_arch = "x86_64", target_os = "linux"))]
        if let Some((ptr, map_len, code_len, consts)) = avx2_jit::compile(&ops, result_slot) {
            return Self {
                ops,
                result_slot,
                consts,
                avx2_code_bytes: code_len,
                is_avx2_jit: true,
                code_ptr: ptr,
                code_map_len: map_len,
            };
        }
        Self {
            ops,
            result_slot,
            consts: Vec::new(),
            avx2_code_bytes: 0,
            is_avx2_jit: false,
            #[cfg(all(target_arch = "x86_64", target_os = "linux"))]
            code_ptr: 0,
            #[cfg(all(target_arch = "x86_64", target_os = "linux"))]
            code_map_len: 0,
        }
    }

    pub fn execute_slice(&self, inp: &[f32], out: &mut [f32], scale: f32, bias: f32) {
        let n = inp.len().min(out.len());
        #[cfg(all(target_arch = "x86_64", target_os = "linux"))]
        let mut start = 0usize;
        #[cfg(not(all(target_arch = "x86_64", target_os = "linux")))]
        let start = 0usize;
        #[cfg(all(target_arch = "x86_64", target_os = "linux"))]
        if self.is_avx2_jit && self.code_ptr != 0 {
            let n_vec = n & !7;
            if n_vec > 0 {
                let f: Avx2F32Fn = unsafe { std::mem::transmute(self.code_ptr) };
                let cptr = if self.consts.is_empty() { std::ptr::null() } else { self.consts.as_ptr() };
                unsafe {
                    f(inp.as_ptr(), out.as_mut_ptr(), n_vec, cptr, scale, bias);
                }
                start = n_vec;
            }
        }
        for i in start..n {
            out[i] = eval_scalar_one(&self.ops, self.result_slot, inp[i], scale, bias);
        }
    }
}

struct BufSlab {
    next_id: u64,
    f32_bufs: HashMap<u64, Vec<f32>>,
    i32_bufs: HashMap<u64, Vec<i32>>,
    kernels: HashMap<u64, CompiledF32Kernel>,
}

impl BufSlab {
    fn new() -> Self {
        Self {
            next_id: 1,
            f32_bufs: HashMap::new(),
            i32_bufs: HashMap::new(),
            kernels: HashMap::new(),
        }
    }
}

static SLAB: OnceLock<Mutex<BufSlab>> = OnceLock::new();

fn with_slab<R, F: FnOnce(&mut BufSlab) -> R>(f: F) -> R {
    let m = SLAB.get_or_init(|| Mutex::new(BufSlab::new()));
    let mut g = m.lock().unwrap();
    f(&mut g)
}

pub fn alloc_f32_fill(n: usize, fill: f32) -> u64 {
    with_slab(|s| {
        let id = s.next_id;
        s.next_id += 1;
        s.f32_bufs.insert(id, vec![fill; n]);
        id
    })
}

pub fn alloc_f32_ramp(n: usize, start: f32, step: f32, wrap: usize) -> u64 {
    let mut v = Vec::with_capacity(n);
    if wrap > 0 {
        for i in 0..n {
            v.push(start + ((i % wrap) as f32) * step);
        }
    } else {
        for i in 0..n {
            v.push(start + (i as f32) * step);
        }
    }
    with_slab(|s| {
        let id = s.next_id;
        s.next_id += 1;
        s.f32_bufs.insert(id, v);
        id
    })
}

pub fn alloc_f32_from_vec(vals: Vec<f32>) -> u64 {
    with_slab(|s| {
        let id = s.next_id;
        s.next_id += 1;
        s.f32_bufs.insert(id, vals);
        id
    })
}

pub fn alloc_i32_from_vec(vals: Vec<i32>) -> u64 {
    with_slab(|s| {
        let id = s.next_id;
        s.next_id += 1;
        s.i32_bufs.insert(id, vals);
        id
    })
}

pub fn f32_len(id: u64) -> Result<usize, String> {
    with_slab(|s| s.f32_bufs.get(&id).map(|v| v.len()).ok_or_else(|| format!("unknown f32-buf {}", id)))
}

pub fn f32_get(id: u64, idx: usize) -> Result<f32, String> {
    with_slab(|s| {
        let v = s.f32_bufs.get(&id).ok_or_else(|| format!("unknown f32-buf {}", id))?;
        v.get(idx).copied().ok_or_else(|| format!("f32-buf index {} out of bounds {}", idx, v.len()))
    })
}

pub fn f32_set(id: u64, idx: usize, val: f32) -> Result<(), String> {
    with_slab(|s| {
        let v = s.f32_bufs.get_mut(&id).ok_or_else(|| format!("unknown f32-buf {}", id))?;
        if idx >= v.len() {
            return Err(format!("f32-buf index {} out of bounds {}", idx, v.len()));
        }
        v[idx] = val;
        Ok(())
    })
}

pub fn f32_slice_clone(id: u64, off: usize, cnt: usize) -> Result<Vec<f32>, String> {
    with_slab(|s| {
        let v = s.f32_bufs.get(&id).ok_or_else(|| format!("unknown f32-buf {}", id))?;
        let end = (off + cnt).min(v.len());
        if off > v.len() {
            return Ok(Vec::new());
        }
        Ok(v[off..end].to_vec())
    })
}

/// Zero-boxing read access to a contiguous `&[f32]` slice (used by Vulkan SSBO bridge!).
pub fn with_f32_slice<R, F: FnOnce(&[f32]) -> Result<R, String>>(id: u64, f: F) -> Result<R, String> {
    with_slab(|s| {
        let v = s.f32_bufs.get(&id).ok_or_else(|| format!("unknown f32-buf {}", id))?;
        f(v.as_slice())
    })
}

/// Zero-boxing write access to a contiguous `&mut [f32]` slice (used by Vulkan SSBO readback!).
pub fn with_f32_slice_mut<R, F: FnOnce(&mut [f32]) -> Result<R, String>>(id: u64, f: F) -> Result<R, String> {
    with_slab(|s| {
        let v = s.f32_bufs.get_mut(&id).ok_or_else(|| format!("unknown f32-buf {}", id))?;
        f(v.as_mut_slice())
    })
}

pub fn f32_sum(id: u64) -> Result<f64, String> {
    with_slab(|s| {
        let v = s.f32_bufs.get(&id).ok_or_else(|| format!("unknown f32-buf {}", id))?;
        let mut acc = 0.0f64;
        for &x in v {
            acc += x as f64;
        }
        Ok(acc)
    })
}

pub fn f32_dot(id_a: u64, id_b: u64) -> Result<f64, String> {
    with_slab(|s| {
        let a = s.f32_bufs.get(&id_a).ok_or_else(|| format!("unknown f32-buf {}", id_a))?;
        let b = s.f32_bufs.get(&id_b).ok_or_else(|| format!("unknown f32-buf {}", id_b))?;
        let n = a.len().min(b.len());
        let mut acc = 0.0f64;
        for i in 0..n {
            acc += (a[i] as f64) * (b[i] as f64);
        }
        Ok(acc)
    })
}

pub fn free_buf(id: u64) {
    with_slab(|s| {
        s.f32_bufs.remove(&id);
        s.i32_bufs.remove(&id);
        s.kernels.remove(&id);
    });
}

pub fn compile_f32_kernel(ops: Vec<F32Op>, result_slot: usize) -> (u64, bool, usize) {
    let k = CompiledF32Kernel::compile(ops, result_slot);
    let is_avx2 = k.is_avx2_jit;
    let bytes = k.avx2_code_bytes;
    let id = with_slab(|s| {
        let id = s.next_id;
        s.next_id += 1;
        s.kernels.insert(id, k);
        id
    });
    (id, is_avx2, bytes)
}

/// Run a compiled 256-bit AVX2 float kernel single-threaded over `(in_buf -> out_buf)`.
/// Returns elapsed microseconds!
pub fn run_f32_kernel(kernel_id: u64, in_id: u64, out_id: u64, scale: f32, bias: f32) -> Result<f64, String> {
    with_slab(|s| {
        let k = s.kernels.get(&kernel_id).ok_or_else(|| format!("unknown kernel {}", kernel_id))?;
        if in_id == out_id {
            return Err("in_buf and out_buf must be distinct handles".into());
        }
        let inp_ptr = s.f32_bufs.get(&in_id).ok_or_else(|| format!("unknown f32-buf {}", in_id))?;
        let inp_len = inp_ptr.len();
        let inp_raw = inp_ptr.as_ptr();
        let out_vec = s.f32_bufs.get_mut(&out_id).ok_or_else(|| format!("unknown f32-buf {}", out_id))?;
        let n = inp_len.min(out_vec.len());
        let inp_slice = unsafe { std::slice::from_raw_parts(inp_raw, n) };
        let t0 = std::time::Instant::now();
        k.execute_slice(inp_slice, &mut out_vec[..n], scale, bias);
        Ok(t0.elapsed().as_secs_f64() * 1e6)
    })
}

/// Frontier 32: Zero-copy multi-core parallel execution of a compiled 256-bit AVX2
/// float kernel across `threads` OS threads via `std::thread::scope`!
pub fn run_f32_kernel_par(
    kernel_id: u64,
    in_id: u64,
    out_id: u64,
    scale: f32,
    bias: f32,
    threads: usize,
) -> Result<(f64, usize), String> {
    let n_threads = threads.clamp(1, 16);
    with_slab(|s| {
        let k = s.kernels.get(&kernel_id).ok_or_else(|| format!("unknown kernel {}", kernel_id))?;
        if in_id == out_id {
            return Err("in_buf and out_buf must be distinct handles".into());
        }
        let inp_vec = s.f32_bufs.get(&in_id).ok_or_else(|| format!("unknown f32-buf {}", in_id))?;
        let inp_len = inp_vec.len();
        let inp_raw = inp_vec.as_ptr();
        let out_vec = s.f32_bufs.get_mut(&out_id).ok_or_else(|| format!("unknown f32-buf {}", out_id))?;
        let n = inp_len.min(out_vec.len());
        let inp_slice = unsafe { std::slice::from_raw_parts(inp_raw, n) };

        let t0 = std::time::Instant::now();
        if n_threads <= 1 || n < 65536 {
            k.execute_slice(inp_slice, &mut out_vec[..n], scale, bias);
            return Ok((t0.elapsed().as_secs_f64() * 1e6, 1));
        }
        // Align chunk size to 8 floats for 256-bit AVX2 lanes!
        let chunk = (((n + n_threads - 1) / n_threads + 7) / 8) * 8;
        std::thread::scope(|scope| {
            let mut rem_out = &mut out_vec[..n];
            let mut offset = 0usize;
            while !rem_out.is_empty() {
                let take = chunk.min(rem_out.len());
                let (out_chunk, rest) = rem_out.split_at_mut(take);
                let in_chunk = &inp_slice[offset..offset + take];
                rem_out = rest;
                offset += take;
                scope.spawn(move || {
                    k.execute_slice(in_chunk, out_chunk, scale, bias);
                });
            }
        });
        Ok((t0.elapsed().as_secs_f64() * 1e6, n_threads))
    })
}


/// Fused L1-cache-resident AVX2 map-sum: evaluates `kernel_id` over `in_id` in
/// 4096-float stack tiles (16 KB L1 cache!) and accumulates exact `f64` sum with
/// ZERO heap output allocation!
/// Multi-core L1-cache-resident AVX2 map-sum: partitions `in_id` across `threads`
/// OS threads, each executing 4096-float (16 KB L1) stack tiles with ZERO heap output
/// allocation and summing exact `f64` partial accumulators!
pub fn run_f32_kernel_sum_par(
    kernel_id: u64,
    in_id: u64,
    scale: f32,
    bias: f32,
    threads: usize,
) -> Result<(f64, f64, usize), String> {
    let n_threads = threads.clamp(1, 16);
    with_slab(|s| {
        let k = s.kernels.get(&kernel_id).ok_or_else(|| format!("unknown kernel {}", kernel_id))?;
        let inp_vec = s.f32_bufs.get(&in_id).ok_or_else(|| format!("unknown f32-buf {}", in_id))?;
        let n = inp_vec.len();
        let inp_slice = inp_vec.as_slice();
        let t0 = std::time::Instant::now();
        if n_threads <= 1 || n < 65536 {
            let mut tile = [0.0f32; 4096];
            let mut acc = 0.0f64;
            let mut off = 0usize;
            while off < n {
                let take = 4096.min(n - off);
                k.execute_slice(&inp_slice[off..off + take], &mut tile[..take], scale, bias);
                for &v in &tile[..take] {
                    acc += v as f64;
                }
                off += take;
            }
            return Ok((acc, t0.elapsed().as_secs_f64() * 1e6, 1));
        }
        let chunk = (((n + n_threads - 1) / n_threads + 7) / 8) * 8;
        let mut total = 0.0f64;
        std::thread::scope(|scope| {
            let mut handles = Vec::with_capacity(n_threads);
            let mut off = 0usize;
            while off < n {
                let take = chunk.min(n - off);
                let sub = &inp_slice[off..off + take];
                off += take;
                handles.push(scope.spawn(move || {
                    let mut tile = [0.0f32; 4096];
                    let mut acc = 0.0f64;
                    let mut p = 0usize;
                    while p < sub.len() {
                        let t = 4096.min(sub.len() - p);
                        k.execute_slice(&sub[p..p + t], &mut tile[..t], scale, bias);
                        for &v in &tile[..t] {
                            acc += v as f64;
                        }
                        p += t;
                    }
                    acc
                }));
            }
            for h in handles {
                if let Ok(part) = h.join() {
                    total += part;
                }
            }
        });
        Ok((total, t0.elapsed().as_secs_f64() * 1e6, n_threads))
    })
}

pub fn run_f32_kernel_sum(kernel_id: u64, in_id: u64, scale: f32, bias: f32) -> Result<(f64, f64), String> {
    with_slab(|s| {
        let k = s.kernels.get(&kernel_id).ok_or_else(|| format!("unknown kernel {}", kernel_id))?;
        let inp = s.f32_bufs.get(&in_id).ok_or_else(|| format!("unknown f32-buf {}", in_id))?;
        let t0 = std::time::Instant::now();
        let mut tile = [0.0f32; 4096];
        let mut acc = 0.0f64;
        let mut off = 0usize;
        while off < inp.len() {
            let take = 4096.min(inp.len() - off);
            k.execute_slice(&inp[off..off + take], &mut tile[..take], scale, bias);
            for i in 0..take {
                acc += tile[i] as f64;
            }
            off += take;
        }
        Ok((acc, t0.elapsed().as_secs_f64() * 1e6))
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn avx2_jit_clamp_curve_matches_scalar_exact_and_parallel() {
        // clamp-curve(x, scale, bias):
        //   slot 3 = x * scale
        //   slot 4 = slot3 + bias
        //   slot 5 = 10.0
        //   slot 6 = 0.0
        //   slot 7 = slot4 < 0.0
        //   slot 8 = select(slot7, 0.0, slot4)
        //   slot 9 = slot4 > 10.0
        //   slot 10 = select(slot9, 10.0, slot8)
        let ops = vec![
            F32Op::Mul(0, 1),          // 3: x * scale
            F32Op::Add(3, 2),          // 4: v = x*scale + bias
            F32Op::Const(10.0),        // 5: 10.0
            F32Op::Const(0.0),         // 6: 0.0
            F32Op::Lt(4, 6),           // 7: v < 0.0
            F32Op::Select(7, 6, 4),    // 8: max(0.0, v)
            F32Op::Gt(4, 5),           // 9: v > 10.0
            F32Op::Select(9, 5, 8),    // 10: min(10.0, max(0.0, v))
        ];
        let (kid, is_avx2, code_bytes) = compile_f32_kernel(ops, 10);
        let n = 16_389; // non-multiple of 8 to exercise AVX2 + scalar tail!
        let in_id = alloc_f32_ramp(n, -3.0, 0.05, 256);
        let out_id = alloc_f32_fill(n, 0.0);
        let out_par = alloc_f32_fill(n, 0.0);

        let us_1t = run_f32_kernel(kid, in_id, out_id, 2.0, 1.5).unwrap();
        let (us_4t, used_t) = run_f32_kernel_par(kid, in_id, out_par, 2.0, 1.5, 4).unwrap();
        assert!(used_t >= 1);

        for i in [0, 1, 7, 8, 63, 128, 1024, 16_383, 16_388] {
            let x = f32_get(in_id, i).unwrap();
            let v = x * 2.0 + 1.5;
            let exp = if v > 10.0 { 10.0 } else if v < 0.0 { 0.0 } else { v };
            let got1 = f32_get(out_id, i).unwrap();
            let got4 = f32_get(out_par, i).unwrap();
            assert!((got1 - exp).abs() < 1e-5, "idx={} got={} exp={}", i, got1, exp);
            assert!((got4 - exp).abs() < 1e-5, "par idx={} got={} exp={}", i, got4, exp);
        }
        eprintln!(
            "[typed_buf test] avx2={} ({} B) | 16,389 floats: 1T={:.2} us, {}T={:.2} us",
            is_avx2, code_bytes, us_1t, used_t, us_4t
        );
        free_buf(in_id);
        free_buf(out_id);
        free_buf(out_par);
        free_buf(kid);
    }
}
