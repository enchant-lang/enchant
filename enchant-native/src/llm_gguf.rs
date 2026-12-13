//! Zero-dependency in-process GGUF transformer engine (Qwen3 family, Q8_0 weights).
//!
//! This is the Enchant-native replacement for an external LLM server: the model file is
//! `mmap`ed read-only and executed inside the `enchant-native` process, with no HTTP hop,
//! no Python, and no second runtime.
//!
//! What it is, precisely (so numbers reported from it are attributable):
//!   - Engine      : CPU. AVX-512F f32 kernels when available, scalar otherwise.
//!   - Weights     : Q8_0 blocks (f16 scale + 32 x i8) decoded per row, never repacked.
//!   - Batching    : K rollouts share ONE weight pass per step (each weight row is decoded
//!                   once and dotted against K activation rows).
//!   - Prefix share: the prompt is prefilled once; every rollout reads the same prompt
//!                   KV cache and only owns its own tail.
//!   - GPU engine  : `GpuOpts` routes every weight matrix product to a Vulkan compute kernel that
//!                   Enchant emits itself (`ec.compute.backend.spirv.gemm`), with f32 weights resident in VRAM.
//!                   The same kernel carries the matrix products of `forward_backward`, so the
//!                   GPU engine can train (LoRA on the output projection) as well as sample.
//!   - NPU engine  : `NpuOpts` routes EVERY weight matrix product (q/k/v/o, SwiGLU gate/up/down
//!                   and the vocabulary projection) to the XDNA 2 tiles through
//!                   `npu_gemm::GemmSession`. RMSNorm, RoPE, SiLU, the attention softmax over the
//!                   KV cache and sampling stay on the CPU; `Counters` reports the exact
//!                   multiply-accumulate split so the claim is checkable.
//!
//! Architecture implemented: pre-norm RMSNorm, GQA attention with per-head q/k RMSNorm,
//! NEOX-layout RoPE, SwiGLU FFN, tied input/output embeddings (GGUF arch `qwen3`).

use std::collections::HashMap;
use std::fs::File;
use std::os::unix::io::AsRawFd;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::time::Instant;

extern "C" {
    fn mmap(addr: *mut std::os::raw::c_void, len: usize, prot: i32, flags: i32, fd: i32, off: i64) -> *mut std::os::raw::c_void;
}

// ---------------------------------------------------------------------------------------
// Raw pointer carriers for the worker pool. Accessed through methods so closures capture
// the whole (Sync) wrapper instead of the bare pointer field.
// ---------------------------------------------------------------------------------------
#[derive(Clone, Copy)]
struct MutPtr(*mut f32);
unsafe impl Sync for MutPtr {}
unsafe impl Send for MutPtr {}
impl MutPtr {
    #[inline(always)]
    fn get(&self) -> *mut f32 { self.0 }
}
#[derive(Clone, Copy)]
struct BytePtr(*const u8);
unsafe impl Sync for BytePtr {}
unsafe impl Send for BytePtr {}
impl BytePtr {
    #[inline(always)]
    fn get(&self) -> *const u8 { self.0 }
}

// ---------------------------------------------------------------------------------------
// Persistent worker pool (std only). One job at a time; the caller participates.
// ---------------------------------------------------------------------------------------
struct PoolState { job: Option<[usize; 2]>, n: usize, next: usize, remaining: usize }
struct PoolShared { m: Mutex<PoolState>, cv: Condvar, done: Condvar }
struct Pool { sh: Arc<PoolShared>, threads: usize, gate: Mutex<()> }

impl Pool {
    fn new(threads: usize) -> Pool {
        let sh = Arc::new(PoolShared {
            m: Mutex::new(PoolState { job: None, n: 0, next: 0, remaining: 0 }),
            cv: Condvar::new(),
            done: Condvar::new(),
        });
        for _ in 1..threads {
            let sh = sh.clone();
            std::thread::spawn(move || loop {
                let (raw, i) = {
                    let mut s = sh.m.lock().unwrap();
                    loop {
                        if let Some(j) = s.job {
                            if s.next < s.n {
                                let i = s.next;
                                s.next += 1;
                                break (j, i);
                            }
                        }
                        s = sh.cv.wait(s).unwrap();
                    }
                };
                let f: &(dyn Fn(usize) + Sync) = unsafe { std::mem::transmute(raw) };
                f(i);
                let mut s = sh.m.lock().unwrap();
                s.remaining -= 1;
                if s.remaining == 0 { sh.done.notify_all(); }
            });
        }
        Pool { sh, threads, gate: Mutex::new(()) }
    }

    /// Run `f(0..n)` across the pool and return when every chunk has finished.
    fn run(&self, n: usize, f: &(dyn Fn(usize) + Sync)) {
        if n == 0 { return; }
        if self.threads <= 1 || n == 1 {
            for i in 0..n { f(i); }
            return;
        }
        let _g = self.gate.lock().unwrap();
        let raw: [usize; 2] = unsafe { std::mem::transmute(f) };
        {
            let mut s = self.sh.m.lock().unwrap();
            s.job = Some(raw);
            s.n = n;
            s.next = 0;
            s.remaining = n;
        }
        self.sh.cv.notify_all();
        loop {
            let i = {
                let mut s = self.sh.m.lock().unwrap();
                if s.next >= s.n { break; }
                let i = s.next;
                s.next += 1;
                i
            };
            f(i);
            self.sh.m.lock().unwrap().remaining -= 1;
        }
        let mut s = self.sh.m.lock().unwrap();
        while s.remaining > 0 { s = self.sh.done.wait(s).unwrap(); }
        s.job = None;
    }
}

// ---------------------------------------------------------------------------------------
// Numeric kernels
// ---------------------------------------------------------------------------------------
fn f16_to_f32(h: u16) -> f32 {
    let s = ((h >> 15) as u32) << 31;
    let e = ((h >> 10) & 0x1f) as u32;
    let m = (h & 0x3ff) as u32;
    let bits = if e == 0 {
        if m == 0 { s } else {
            let (mut e2, mut m2) = (113u32, m);
            while m2 & 0x400 == 0 { m2 <<= 1; e2 -= 1; }
            s | (e2 << 23) | ((m2 & 0x3ff) << 13)
        }
    } else if e == 31 {
        s | 0x7f80_0000 | (m << 13)
    } else {
        s | ((e + 112) << 23) | (m << 13)
    };
    f32::from_bits(bits)
}

const Q8_BLOCK: usize = 34; // f16 scale + 32 x i8

unsafe fn decode_row_scalar(src: *const u8, cols: usize, out: *mut f32) {
    for blk in 0..cols / 32 {
        let p = src.add(blk * Q8_BLOCK);
        let d = f16_to_f32(u16::from_le_bytes([*p, *p.add(1)]));
        for j in 0..32 { *out.add(blk * 32 + j) = (*(p.add(2 + j) as *const i8)) as f32 * d; }
    }
}
unsafe fn dot_scalar(a: *const f32, b: *const f32, n: usize) -> f32 {
    let mut acc = [0f32; 8];
    let mut i = 0;
    while i + 8 <= n {
        for j in 0..8 { acc[j] += *a.add(i + j) * *b.add(i + j); }
        i += 8;
    }
    let mut s: f32 = acc.iter().sum();
    while i < n { s += *a.add(i) * *b.add(i); i += 1; }
    s
}

#[cfg(target_arch = "x86_64")]
mod simd {
    use super::{f16_to_f32, Q8_BLOCK};
    use std::arch::x86_64::*;

    #[target_feature(enable = "avx512f")]
    pub unsafe fn decode_row(src: *const u8, cols: usize, out: *mut f32) {
        for blk in 0..cols / 32 {
            let p = src.add(blk * Q8_BLOCK);
            let d = _mm512_set1_ps(f16_to_f32(u16::from_le_bytes([*p, *p.add(1)])));
            let q0 = _mm_loadu_si128(p.add(2) as *const __m128i);
            let q1 = _mm_loadu_si128(p.add(18) as *const __m128i);
            let o = out.add(blk * 32);
            _mm512_storeu_ps(o, _mm512_mul_ps(_mm512_cvtepi32_ps(_mm512_cvtepi8_epi32(q0)), d));
            _mm512_storeu_ps(o.add(16), _mm512_mul_ps(_mm512_cvtepi32_ps(_mm512_cvtepi8_epi32(q1)), d));
        }
    }

    /// `n` must be a multiple of 16.
    #[target_feature(enable = "avx512f")]
    pub unsafe fn dot1(a: *const f32, b: *const f32, n: usize) -> f32 {
        let (mut s0, mut s1) = (_mm512_setzero_ps(), _mm512_setzero_ps());
        let mut i = 0;
        while i + 32 <= n {
            s0 = _mm512_fmadd_ps(_mm512_loadu_ps(a.add(i)), _mm512_loadu_ps(b.add(i)), s0);
            s1 = _mm512_fmadd_ps(_mm512_loadu_ps(a.add(i + 16)), _mm512_loadu_ps(b.add(i + 16)), s1);
            i += 32;
        }
        while i < n {
            s0 = _mm512_fmadd_ps(_mm512_loadu_ps(a.add(i)), _mm512_loadu_ps(b.add(i)), s0);
            i += 16;
        }
        _mm512_reduce_add_ps(_mm512_add_ps(s0, s1))
    }

    /// One decoded weight row against four activation rows: the weight vector is loaded once.
    #[target_feature(enable = "avx512f")]
    pub unsafe fn dot4(w: *const f32, x: [*const f32; 4], n: usize) -> [f32; 4] {
        let (mut s0, mut s1, mut s2, mut s3) =
            (_mm512_setzero_ps(), _mm512_setzero_ps(), _mm512_setzero_ps(), _mm512_setzero_ps());
        let mut i = 0;
        while i < n {
            let wv = _mm512_loadu_ps(w.add(i));
            s0 = _mm512_fmadd_ps(wv, _mm512_loadu_ps(x[0].add(i)), s0);
            s1 = _mm512_fmadd_ps(wv, _mm512_loadu_ps(x[1].add(i)), s1);
            s2 = _mm512_fmadd_ps(wv, _mm512_loadu_ps(x[2].add(i)), s2);
            s3 = _mm512_fmadd_ps(wv, _mm512_loadu_ps(x[3].add(i)), s3);
            i += 16;
        }
        [_mm512_reduce_add_ps(s0), _mm512_reduce_add_ps(s1), _mm512_reduce_add_ps(s2), _mm512_reduce_add_ps(s3)]
    }

    /// y += a * x, `n` a multiple of 16.
    #[target_feature(enable = "avx512f")]
    pub unsafe fn axpy(a: f32, x: *const f32, y: *mut f32, n: usize) {
        let av = _mm512_set1_ps(a);
        let mut i = 0;
        while i < n {
            _mm512_storeu_ps(y.add(i), _mm512_fmadd_ps(av, _mm512_loadu_ps(x.add(i)), _mm512_loadu_ps(y.add(i))));
            i += 16;
        }
    }
}

#[derive(Clone, Copy)]
struct Kern { avx512: bool }
impl Kern {
    #[inline(always)]
    unsafe fn decode_row(&self, src: *const u8, cols: usize, out: *mut f32) {
        #[cfg(target_arch = "x86_64")]
        if self.avx512 { return simd::decode_row(src, cols, out); }
        decode_row_scalar(src, cols, out)
    }
    #[inline(always)]
    unsafe fn dot1(&self, a: *const f32, b: *const f32, n: usize) -> f32 {
        #[cfg(target_arch = "x86_64")]
        if self.avx512 && n % 16 == 0 { return simd::dot1(a, b, n); }
        dot_scalar(a, b, n)
    }
    #[inline(always)]
    unsafe fn dot4(&self, w: *const f32, x: [*const f32; 4], n: usize) -> [f32; 4] {
        #[cfg(target_arch = "x86_64")]
        if self.avx512 && n % 16 == 0 { return simd::dot4(w, x, n); }
        [dot_scalar(w, x[0], n), dot_scalar(w, x[1], n), dot_scalar(w, x[2], n), dot_scalar(w, x[3], n)]
    }
    #[inline(always)]
    unsafe fn axpy(&self, a: f32, x: *const f32, y: *mut f32, n: usize) {
        #[cfg(target_arch = "x86_64")]
        if self.avx512 && n % 16 == 0 { return simd::axpy(a, x, y, n); }
        for i in 0..n { *y.add(i) += a * *x.add(i); }
    }
}

// ---------------------------------------------------------------------------------------
// GGUF container
// ---------------------------------------------------------------------------------------
enum Meta { U(u64), I(i64), F(f64), B(bool), S(String), StrArr(Vec<String>), IntArr(Vec<i64>), Other }

struct Cur<'a> { b: &'a [u8], p: usize }
impl<'a> Cur<'a> {
    fn take(&mut self, n: usize) -> Result<&'a [u8], String> {
        if self.p + n > self.b.len() { return Err("gguf: truncated file".into()); }
        let s = &self.b[self.p..self.p + n];
        self.p += n;
        Ok(s)
    }
    fn u32(&mut self) -> Result<u32, String> { Ok(u32::from_le_bytes(self.take(4)?.try_into().unwrap())) }
    fn u64(&mut self) -> Result<u64, String> { Ok(u64::from_le_bytes(self.take(8)?.try_into().unwrap())) }
    fn string(&mut self) -> Result<String, String> {
        let n = self.u64()? as usize;
        Ok(String::from_utf8_lossy(self.take(n)?).into_owned())
    }
    fn scalar(&mut self, t: u32) -> Result<Meta, String> {
        Ok(match t {
            0 => Meta::U(self.take(1)?[0] as u64),
            1 => Meta::I(self.take(1)?[0] as i8 as i64),
            2 => Meta::U(u16::from_le_bytes(self.take(2)?.try_into().unwrap()) as u64),
            3 => Meta::I(i16::from_le_bytes(self.take(2)?.try_into().unwrap()) as i64),
            4 => Meta::U(self.u32()? as u64),
            5 => Meta::I(self.u32()? as i32 as i64),
            6 => Meta::F(f32::from_le_bytes(self.take(4)?.try_into().unwrap()) as f64),
            7 => Meta::B(self.take(1)?[0] != 0),
            8 => Meta::S(self.string()?),
            10 => Meta::U(self.u64()?),
            11 => Meta::I(self.u64()? as i64),
            12 => Meta::F(f64::from_le_bytes(self.take(8)?.try_into().unwrap())),
            _ => return Err(format!("gguf: unknown metadata type {}", t)),
        })
    }
    fn value(&mut self, t: u32) -> Result<Meta, String> {
        if t != 9 { return self.scalar(t); }
        let et = self.u32()?;
        let n = self.u64()? as usize;
        if et == 8 {
            let mut v = Vec::with_capacity(n);
            for _ in 0..n { v.push(self.string()?); }
            return Ok(Meta::StrArr(v));
        }
        let mut ints = Vec::with_capacity(n);
        let mut all_int = true;
        for _ in 0..n {
            match self.scalar(et)? {
                Meta::U(u) => ints.push(u as i64),
                Meta::I(i) => ints.push(i),
                _ => all_int = false,
            }
        }
        Ok(if all_int { Meta::IntArr(ints) } else { Meta::Other })
    }
}

struct TensorInfo { dims: Vec<usize>, ty: u32, off: usize }

/// A Q8_0 matrix living inside the mmap: `rows` output features, `cols` input features.
#[derive(Clone, Copy)]
struct QMat { ptr: *const u8, rows: usize, cols: usize, id: usize }

struct Layer {
    attn_norm: Vec<f32>, q: QMat, k: QMat, v: QMat, q_norm: Vec<f32>, k_norm: Vec<f32>, o: QMat,
    ffn_norm: Vec<f32>, gate: QMat, up: QMat, down: QMat,
}

// ---------------------------------------------------------------------------------------
// Byte-level BPE tokenizer (GGUF `tokenizer.ggml.model = gpt2`, pre-tokenizer `qwen2`)
// ---------------------------------------------------------------------------------------
pub struct Tokenizer {
    tokens: Vec<String>,
    ids: HashMap<String, u32>,
    merges: HashMap<String, u32>,
    specials: Vec<(String, u32)>,
    control: Vec<bool>,
    byte_char: [char; 256],
    char_byte: HashMap<char, u8>,
}

fn is_l(c: char) -> bool { c.is_alphabetic() }
fn is_n(c: char) -> bool { c.is_numeric() }

impl Tokenizer {
    fn new(tokens: Vec<String>, types: Vec<i64>, merges_list: Vec<String>) -> Tokenizer {
        let mut byte_char = ['\0'; 256];
        let mut char_byte = HashMap::new();
        let mut n = 0u32;
        for b in 0..256u32 {
            let c = if (33..=126).contains(&b) || (161..=172).contains(&b) || (174..=255).contains(&b) {
                char::from_u32(b).unwrap()
            } else {
                n += 1;
                char::from_u32(256 + n - 1).unwrap()
            };
            byte_char[b as usize] = c;
            char_byte.insert(c, b as u8);
        }
        let mut ids = HashMap::with_capacity(tokens.len());
        let mut specials = Vec::new();
        let mut control = vec![false; tokens.len()];
        for (i, t) in tokens.iter().enumerate() {
            ids.insert(t.clone(), i as u32);
            let ty = types.get(i).copied().unwrap_or(1);
            if ty == 3 || ty == 4 { specials.push((t.clone(), i as u32)); }
            if ty == 3 { control[i] = true; }
        }
        specials.sort_by(|a, b| b.0.len().cmp(&a.0.len()));
        let mut merges = HashMap::with_capacity(merges_list.len());
        for (rank, m) in merges_list.into_iter().enumerate() { merges.insert(m, rank as u32); }
        Tokenizer { tokens, ids, merges, specials, control, byte_char, char_byte }
    }

    /// One match of the `qwen2` pre-tokenizer at `i`; returns the exclusive end index.
    fn pre_token_end(c: &[char], i: usize) -> usize {
        let n = c.len();
        let ch = c[i];
        if ch == '\'' && i + 1 < n {
            let a = c[i + 1].to_ascii_lowercase();
            if i + 2 < n {
                let b = c[i + 2].to_ascii_lowercase();
                if (a == 'r' && b == 'e') || (a == 'v' && b == 'e') || (a == 'l' && b == 'l') { return i + 3; }
            }
            if matches!(a, 's' | 't' | 'm' | 'd') { return i + 2; }
        }
        {
            let mut j = i;
            if !is_l(ch) && !is_n(ch) && ch != '\r' && ch != '\n' { j += 1; }
            if j < n && is_l(c[j]) {
                while j < n && is_l(c[j]) { j += 1; }
                return j;
            }
        }
        if is_n(ch) { return i + 1; }
        {
            let mut j = i;
            if ch == ' ' { j += 1; }
            let s = j;
            while j < n && !c[j].is_whitespace() && !is_l(c[j]) && !is_n(c[j]) { j += 1; }
            if j > s {
                while j < n && (c[j] == '\r' || c[j] == '\n') { j += 1; }
                return j;
            }
        }
        if ch.is_whitespace() {
            let mut e = i;
            while e < n && c[e].is_whitespace() { e += 1; }
            if let Some(last_nl) = (i..e).rev().find(|&k| c[k] == '\r' || c[k] == '\n') { return last_nl + 1; }
            if e == n { return e; }
            if e - i > 1 { return e - 1; }
            return e;
        }
        i + 1
    }

    fn bpe(&self, word: &str, out: &mut Vec<u32>) {
        let mut parts: Vec<String> = word.bytes().map(|b| self.byte_char[b as usize].to_string()).collect();
        loop {
            let mut best: Option<(u32, usize)> = None;
            let mut key = String::new();
            for i in 0..parts.len().saturating_sub(1) {
                key.clear();
                key.push_str(&parts[i]);
                key.push(' ');
                key.push_str(&parts[i + 1]);
                if let Some(&r) = self.merges.get(&key) {
                    if best.map_or(true, |(br, _)| r < br) { best = Some((r, i)); }
                }
            }
            let Some((_, at)) = best else { break };
            let (a, b) = (parts[at].clone(), parts[at + 1].clone());
            let mut merged = Vec::with_capacity(parts.len());
            let mut i = 0;
            while i < parts.len() {
                if i + 1 < parts.len() && parts[i] == a && parts[i + 1] == b {
                    merged.push(format!("{}{}", a, b));
                    i += 2;
                } else {
                    merged.push(std::mem::take(&mut parts[i]));
                    i += 1;
                }
            }
            parts = merged;
        }
        for p in parts {
            match self.ids.get(&p) {
                Some(&id) => out.push(id),
                None => for ch in p.chars() {
                    if let Some(&id) = self.ids.get(&ch.to_string()) { out.push(id); }
                },
            }
        }
    }

    fn encode_plain(&self, text: &str, out: &mut Vec<u32>) {
        let c: Vec<char> = text.chars().collect();
        let mut i = 0;
        while i < c.len() {
            let e = Self::pre_token_end(&c, i);
            let w: String = c[i..e].iter().collect();
            self.bpe(&w, out);
            i = e;
        }
    }

    pub fn encode(&self, text: &str) -> Vec<u32> {
        let mut out = Vec::new();
        let mut rest = text;
        'outer: while !rest.is_empty() {
            let mut first: Option<(usize, usize, u32)> = None;
            for (s, id) in &self.specials {
                if let Some(pos) = rest.find(s.as_str()) {
                    if first.map_or(true, |(p, l, _)| pos < p || (pos == p && s.len() > l)) {
                        first = Some((pos, s.len(), *id));
                    }
                }
            }
            match first {
                Some((pos, len, id)) => {
                    self.encode_plain(&rest[..pos], &mut out);
                    out.push(id);
                    rest = &rest[pos + len..];
                }
                None => {
                    self.encode_plain(rest, &mut out);
                    break 'outer;
                }
            }
        }
        out
    }

    pub fn decode(&self, ids: &[u32]) -> String {
        let mut bytes = Vec::new();
        for &id in ids {
            let i = id as usize;
            if i >= self.tokens.len() || self.control[i] { continue; }
            for ch in self.tokens[i].chars() {
                match self.char_byte.get(&ch) {
                    Some(&b) => bytes.push(b),
                    None => {
                        let mut buf = [0u8; 4];
                        bytes.extend_from_slice(ch.encode_utf8(&mut buf).as_bytes());
                    }
                }
            }
        }
        String::from_utf8_lossy(&bytes).into_owned()
    }
}

// ---------------------------------------------------------------------------------------
// Model
// ---------------------------------------------------------------------------------------
#[derive(Default, Clone)]
struct LayerKv { k: Vec<f32>, v: Vec<f32> }

pub struct Model {
    pub path: String,
    pub name: String,
    pub n_layer: usize,
    pub d: usize,
    pub ff: usize,
    pub n_head: usize,
    pub n_kv: usize,
    pub hd: usize,
    pub vocab: usize,
    pub ctx: usize,
    pub file_bytes: usize,
    pub load_ms: f64,
    eps: f32,
    rope_base: f32,
    pub tok: Tokenizer,
    embd: QMat,
    out_norm: Vec<f32>,
    layers: Vec<Layer>,
    eos: Vec<u32>,
    kern: Kern,
    pool: Pool,
    npu: Option<Mutex<NpuState>>,
    gpu: Option<Mutex<GpuState>>,
    lora: Mutex<Option<Lora>>,
    capture: Mutex<Capture>,
    pub npu_build_ms: f64,
    pub ctr: Counters,
}

/// Where the arithmetic ran. MACs are useful multiply-accumulates (rows x in x out), so the
/// NPU figure excludes the padding rows and limb doubling the tiles also execute.
#[derive(Default)]
pub struct Counters {
    pub npu_macs: AtomicU64,
    pub gpu_macs: AtomicU64,
    pub cpu_macs: AtomicU64,
    pub npu_ns: AtomicU64,
    pub verified_cells: AtomicU64,
    pub mismatched_cells: AtomicU64,
    pub verify_matmuls_left: AtomicU64,
}

/// Host-supplied Vulkan entry points, so this file stays free of any GPU dependency.
#[derive(Clone, Copy)]
pub struct GpuApi {
    pub alloc: fn(&[f32]) -> Result<u64, String>,
    pub free: fn(u64) -> Result<(), String>,
    pub patch: fn(u64, usize, &[f32]) -> Result<f64, String>,
    pub dispatch: fn(&[u8], &[u64], u32) -> Result<f64, String>,
    pub read: fn(u64, usize, &mut [f32]) -> Result<f64, String>,
}
#[derive(Clone)]
pub struct GpuOpts { pub spv: Vec<u8>, pub local_x: usize, pub bt: usize, pub api: GpuApi }

struct GpuBuffer {
    id: u64,
    free: fn(u64) -> Result<(), String>,
}

impl GpuApi {
    fn buffer(&self, values: &[f32]) -> Result<GpuBuffer, String> {
        Ok(GpuBuffer { id: (self.alloc)(values)?, free: self.free })
    }
}

impl Drop for GpuBuffer {
    fn drop(&mut self) {
        let _ = (self.free)(self.id);
    }
}

struct GpuState {
    spv: Vec<u8>, local_x: usize, api: GpuApi,
    bt: usize, xt: Vec<f32>, yt: Vec<f32>,
    w: Vec<GpuBuffer>, x: GpuBuffer, y: GpuBuffer, cap: usize,
    params: HashMap<(usize, usize, usize), GpuBuffer>,
    dispatches: u64,
}
impl GpuState {
    /// y[b, rows] = x[b, cols] * W^T with W resident in VRAM as `w` (row-major rows x cols).
    /// Uses the batched kernel layout: xt[g][k][j], y[g][r][j], `bt` batch rows per group.
    /// Work per dispatch is capped so no single submission can run long enough to trip the
    /// driver's job timeout.
    fn gemm(&mut self, w: u64, rows: usize, cols: usize, x: &[f32], b: usize, y: &mut [f32]) -> Result<(), String> {
        const MAC_CAP: usize = 2_000_000_000;
        let bt = self.bt;
        if rows == 0 || cols == 0 || rows.max(cols) > self.cap / bt {
            return Err("GPU matrix tile exceeds the workspace dimensions".into());
        }
        let groups = b.div_ceil(bt);
        let per = (MAC_CAP / (rows * cols * bt)).min(self.cap / (cols * bt)).min(self.cap / (rows * bt)).max(1);
        let mut g0 = 0;
        while g0 < groups {
            let ng = (groups - g0).min(per);
            self.xt.clear();
            self.xt.resize(ng * cols * bt, 0.0);
            for g in 0..ng {
                for j in 0..bt {
                    let i = (g0 + g) * bt + j;
                    if i >= b { break; }
                    let xr = &x[i * cols..(i + 1) * cols];
                    let base = g * cols * bt + j;
                    for k in 0..cols { self.xt[base + k * bt] = xr[k]; }
                }
            }
            (self.api.patch)(self.x.id, 0, &self.xt)?;
            let cells = ng * rows;
            let key = (rows, cols, cells);
            let p = match self.params.get(&key) {
                Some(p) => p.id,
                None => {
                    let buffer = self.api.buffer(&[rows as f32, cols as f32, cells as f32, 0.0])?;
                    let id = buffer.id;
                    self.params.insert(key, buffer);
                    id
                }
            };
            (self.api.dispatch)(&self.spv, &[w, self.x.id, self.y.id, p], cells.div_ceil(self.local_x) as u32)?;
            self.yt.resize(ng * rows * bt, 0.0);
            (self.api.read)(self.y.id, 0, &mut self.yt)?;
            for g in 0..ng {
                for j in 0..bt {
                    let i = (g0 + g) * bt + j;
                    if i >= b { break; }
                    let yr = &mut y[i * rows..(i + 1) * rows];
                    let base = g * rows * bt + j;
                    for r in 0..rows { yr[r] = self.yt[base + r * bt]; }
                }
            }
            self.dispatches += 1;
            g0 += ng;
        }
        Ok(())
    }
}

/// LoRA adapter on the output projection: logits = (E + scale * B A) h.
/// `a` is [r][d]; `bt` is B transposed, [r][vocab], so it is a GEMM weight as stored.
struct Lora {
    r: usize, scale: f32,
    a: Vec<f32>, bt: Vec<f32>,
    ga: Vec<f32>, gbt: Vec<f32>, n_pos: u64,
    ma: Vec<f32>, va: Vec<f32>, mbt: Vec<f32>, vbt: Vec<f32>, t: u64,
    bt_gpu: Option<GpuBuffer>,
}

/// Hidden states and sampled actions of the last `rollouts` call, kept for `forward_backward`.
#[derive(Default)]
struct Capture { hs: Vec<Vec<f32>>, acts: Vec<Vec<u32>> }

pub struct TrainStats { pub positions: u64, pub loss: f64, pub mean_logp: f64, pub ms: f64, pub gpu_dispatches: u64 }

#[derive(Clone)]
pub struct NpuOpts { pub pdi: String, pub insts: String, pub m_rows: usize, pub verify_matmuls: u64 }

struct NpuMat { units: Vec<usize>, scales: Vec<f32>, nk: usize, nn: usize }
struct NpuState { sess: crate::npu_gemm::GemmSession, mats: Vec<NpuMat> }

#[derive(Clone, Copy)]
struct P<T>(*mut T);
unsafe impl<T> Sync for P<T> {}
unsafe impl<T> Send for P<T> {}
impl<T> P<T> {
    #[inline(always)]
    fn get(&self) -> *mut T { self.0 }
}
unsafe impl Send for Model {}
unsafe impl Sync for Model {}

pub struct GenOpts {
    pub temps: Vec<f32>,
    pub max_tokens: usize,
    pub top_k: usize,
    pub top_p: f32,
    pub seed: u64,
    pub think: bool,
    pub system: Option<String>,
    pub raw: bool,
    /// Keep final hidden states and sampled tokens so `forward_backward` can use them.
    pub capture: bool,
}
impl Default for GenOpts {
    fn default() -> Self {
        GenOpts { temps: vec![0.6], max_tokens: 96, top_k: 20, top_p: 0.95, seed: 1, think: false, system: None, raw: false, capture: false }
    }
}

pub struct GenOut {
    pub texts: Vec<String>,
    pub tokens: Vec<usize>,
    pub finished: Vec<bool>,
    pub prompt_tokens: usize,
    pub prefill_ms: f64,
    pub decode_ms: f64,
    pub steps: usize,
    pub threads: usize,
    pub avx512: bool,
    pub engine: &'static str,
    pub gpu_macs: u64,
    pub gpu_dispatches: u64,
    pub npu_macs: u64,
    pub cpu_macs: u64,
    pub npu_ms: f64,
    pub npu_dispatches: u64,
    pub verified_cells: u64,
    pub mismatched_cells: u64,
}

struct Rng(u64);
impl Rng {
    fn next_f32(&mut self) -> f32 {
        self.0 ^= self.0 >> 12;
        self.0 ^= self.0 << 25;
        self.0 ^= self.0 >> 27;
        ((self.0.wrapping_mul(0x2545_F491_4F6C_DD1D) >> 40) as f32) / (1u64 << 24) as f32
    }
}

impl Model {
    pub fn load(path: &str) -> Result<Model, String> { Self::load_with(path, None) }

    pub fn load_with(path: &str, npu: Option<NpuOpts>) -> Result<Model, String> { Self::load_accel(path, npu, None) }

    pub fn load_accel(path: &str, npu: Option<NpuOpts>, gpu: Option<GpuOpts>) -> Result<Model, String> {
        let t0 = Instant::now();
        let f = File::open(path).map_err(|e| format!("open {}: {}", path, e))?;
        let len = f.metadata().map_err(|e| e.to_string())?.len() as usize;
        let base = unsafe { mmap(std::ptr::null_mut(), len, 1, 2, f.as_raw_fd(), 0) };
        if base as isize == -1 { return Err("mmap gguf failed".into()); }
        let bytes: &'static [u8] = unsafe { std::slice::from_raw_parts(base as *const u8, len) };
        let mut c = Cur { b: bytes, p: 0 };
        if c.take(4)? != b"GGUF" { return Err("not a GGUF file".into()); }
        let ver = c.u32()?;
        if ver < 2 { return Err(format!("unsupported GGUF version {}", ver)); }
        let n_tensors = c.u64()? as usize;
        let n_kv = c.u64()? as usize;
        let mut meta: HashMap<String, Meta> = HashMap::new();
        for _ in 0..n_kv {
            let k = c.string()?;
            let t = c.u32()?;
            let v = c.value(t)?;
            meta.insert(k, v);
        }
        let mut tensors: HashMap<String, TensorInfo> = HashMap::new();
        for _ in 0..n_tensors {
            let name = c.string()?;
            let nd = c.u32()? as usize;
            let mut dims = Vec::with_capacity(nd);
            for _ in 0..nd { dims.push(c.u64()? as usize); }
            let ty = c.u32()?;
            let off = c.u64()? as usize;
            tensors.insert(name, TensorInfo { dims, ty, off });
        }
        let align = match meta.get("general.alignment") { Some(Meta::U(a)) => *a as usize, _ => 32 };
        let data0 = (c.p + align - 1) / align * align;

        let arch = match meta.get("general.architecture") { Some(Meta::S(s)) => s.clone(), _ => String::new() };
        if arch != "qwen3" { return Err(format!("unsupported GGUF architecture `{}` (this engine implements qwen3)", arch)); }
        let geti = |k: &str| -> Result<usize, String> {
            match meta.get(&format!("{}.{}", arch, k)) {
                Some(Meta::U(u)) => Ok(*u as usize),
                Some(Meta::I(i)) => Ok(*i as usize),
                _ => Err(format!("gguf: missing {}.{}", arch, k)),
            }
        };
        let getf = |k: &str, dflt: f64| match meta.get(&format!("{}.{}", arch, k)) { Some(Meta::F(f)) => *f, _ => dflt };
        let (n_layer, d, ff) = (geti("block_count")?, geti("embedding_length")?, geti("feed_forward_length")?);
        let (n_head, n_kvh) = (geti("attention.head_count")?, geti("attention.head_count_kv")?);
        let hd = geti("attention.key_length").unwrap_or(d / n_head);
        let ctx = geti("context_length").unwrap_or(4096);
        let eps = getf("attention.layer_norm_rms_epsilon", 1e-6) as f32;
        let rope_base = getf("rope.freq_base", 10000.0) as f32;

        let next_id = std::cell::Cell::new(0usize);
        let qmat = |name: &str| -> Result<QMat, String> {
            let t = tensors.get(name).ok_or(format!("gguf: missing tensor {}", name))?;
            if t.ty != 8 { return Err(format!("tensor {} is ggml type {}, this engine needs Q8_0 (8)", name, t.ty)); }
            if t.dims.len() != 2 || t.dims[0] % 32 != 0 { return Err(format!("tensor {} has unsupported shape {:?}", name, t.dims)); }
            let (cols, rows) = (t.dims[0], t.dims[1]);
            if data0 + t.off + rows * (cols / 32) * Q8_BLOCK > len { return Err(format!("tensor {} runs past end of file", name)); }
            let id = next_id.get();
            next_id.set(id + 1);
            Ok(QMat { ptr: unsafe { bytes.as_ptr().add(data0 + t.off) }, rows, cols, id })
        };
        let fvec = |name: &str| -> Result<Vec<f32>, String> {
            let t = tensors.get(name).ok_or(format!("gguf: missing tensor {}", name))?;
            if t.ty != 0 { return Err(format!("tensor {} is ggml type {}, expected F32", name, t.ty)); }
            let n: usize = t.dims.iter().product();
            let s = bytes.get(data0 + t.off..data0 + t.off + n * 4).ok_or(format!("tensor {} runs past end of file", name))?;
            Ok(s.chunks_exact(4).map(|b| f32::from_le_bytes(b.try_into().unwrap())).collect())
        };
        let mut layers = Vec::with_capacity(n_layer);
        for l in 0..n_layer {
            let p = |s: &str| format!("blk.{}.{}", l, s);
            layers.push(Layer {
                attn_norm: fvec(&p("attn_norm.weight"))?,
                q: qmat(&p("attn_q.weight"))?,
                k: qmat(&p("attn_k.weight"))?,
                v: qmat(&p("attn_v.weight"))?,
                q_norm: fvec(&p("attn_q_norm.weight"))?,
                k_norm: fvec(&p("attn_k_norm.weight"))?,
                o: qmat(&p("attn_output.weight"))?,
                ffn_norm: fvec(&p("ffn_norm.weight"))?,
                gate: qmat(&p("ffn_gate.weight"))?,
                up: qmat(&p("ffn_up.weight"))?,
                down: qmat(&p("ffn_down.weight"))?,
            });
        }
        let embd = qmat("token_embd.weight")?;
        let out_norm = fvec("output_norm.weight")?;
        if ff > MAX_COLS || d > MAX_COLS || n_head * hd > MAX_COLS { return Err("model wider than engine MAX_COLS".into()); }

        let tokens = match meta.remove("tokenizer.ggml.tokens") { Some(Meta::StrArr(v)) => v, _ => return Err("gguf: missing tokenizer tokens".into()) };
        let types = match meta.remove("tokenizer.ggml.token_type") { Some(Meta::IntArr(v)) => v, _ => Vec::new() };
        let merges = match meta.remove("tokenizer.ggml.merges") { Some(Meta::StrArr(v)) => v, _ => return Err("gguf: missing tokenizer merges".into()) };
        let tok = Tokenizer::new(tokens, types, merges);
        let mut eos = Vec::new();
        for k in ["tokenizer.ggml.eos_token_id", "tokenizer.ggml.bos_token_id"] {
            if let Some(Meta::U(u)) = meta.get(k) { eos.push(*u as u32); }
        }
        if let Some(&id) = tok.ids.get("<|im_end|>") { eos.push(id); }
        if let Some(&id) = tok.ids.get("<|endoftext|>") { eos.push(id); }

        #[cfg(target_arch = "x86_64")]
        let avx512 = std::is_x86_feature_detected!("avx512f") && std::env::var("ENCHANT_LLM_SCALAR").is_err();
        #[cfg(not(target_arch = "x86_64"))]
        let avx512 = false;
        let threads = std::env::var("ENCHANT_LLM_THREADS").ok().and_then(|s| s.parse().ok())
            .unwrap_or_else(|| std::thread::available_parallelism().map(|n| n.get()).unwrap_or(1))
            .max(1);
        let name = match meta.get("general.name") { Some(Meta::S(s)) => s.clone(), _ => arch.clone() };
        let mut m = Model {
            path: path.to_string(), name, n_layer, d, ff, n_head, n_kv: n_kvh, hd, vocab: embd.rows, ctx,
            file_bytes: len, load_ms: 0.0,
            eps, rope_base,
            tok, embd, out_norm, layers, eos,
            kern: Kern { avx512 },
            pool: Pool::new(threads),
            npu: None,
            gpu: None,
            lora: Mutex::new(None),
            capture: Mutex::new(Capture::default()),
            npu_build_ms: 0.0,
            ctr: Counters::default(),
        };
        m.load_ms = t0.elapsed().as_secs_f64() * 1000.0;
        if let Some(o) = npu {
            let t1 = Instant::now();
            m.attach_npu(&o)?;
            m.npu_build_ms = t1.elapsed().as_secs_f64() * 1000.0;
        }
        if let Some(o) = gpu {
            let t1 = Instant::now();
            m.attach_gpu(o)?;
            m.npu_build_ms = t1.elapsed().as_secs_f64() * 1000.0;
        }
        Ok(m)
    }

    fn all_mats(&self) -> Vec<QMat> {
        let mut all: Vec<QMat> = Vec::new();
        for l in &self.layers { all.extend_from_slice(&[l.q, l.k, l.v, l.o, l.gate, l.up, l.down]); }
        all.push(self.embd);
        all.sort_by_key(|q| q.id);
        all
    }

    /// Decode every Q8_0 matrix to f32 and make it resident in VRAM.
    fn attach_gpu(&mut self, o: GpuOpts) -> Result<(), String> {
        if !(1..=1024).contains(&o.local_x) || o.bt == 0 {
            return Err("GPU local-x must be in 1..=1024 and bt must be positive".into());
        }
        let cap = 65535usize * o.local_x.min(64);
        let mut w = Vec::new();
        for (i, q) in self.all_mats().iter().enumerate() {
            if q.id != i { return Err("gpu: unexpected matrix layout".into()); }
            let (rows, cols, rb) = (q.rows, q.cols, q.cols / 32 * Q8_BLOCK);
            if rows.max(cols) > cap / o.bt {
                return Err(format!("GPU tile of width {} exceeds workspace for {rows}x{cols} matrix", o.bt));
            }
            let mut dense = vec![0f32; rows * cols];
            let (dp, wp, kern) = (MutPtr(dense.as_mut_ptr()), BytePtr(q.ptr), self.kern);
            let nch = (self.pool.threads * 8).min(rows).max(1);
            self.pool.run(nch, &|c| unsafe {
                for r in (c * rows / nch)..((c + 1) * rows / nch) {
                    kern.decode_row(wp.get().add(r * rb), cols, dp.get().add(r * cols));
                }
            });
            w.push(o.api.buffer(&dense)?);
        }
        let x = o.api.buffer(&vec![0f32; cap])?;
        let y = o.api.buffer(&vec![0f32; cap])?;
        self.gpu = Some(Mutex::new(GpuState { spv: o.spv, local_x: o.local_x, api: o.api, bt: o.bt, xt: Vec::new(), yt: Vec::new(), w, x, y, cap, params: HashMap::new(), dispatches: 0 }));
        Ok(())
    }
    pub fn gpu_matrices(&self) -> usize { self.gpu.as_ref().map_or(0, |g| g.lock().unwrap().w.len()) }

    /// Re-quantise every Q8_0 matrix to int8 with one scale per output channel and place it in
    /// device-visible 1024x1024 units laid out `[in][out]`, which is what the overlay streams.
    fn attach_npu(&mut self, o: &NpuOpts) -> Result<(), String> {
        use crate::npu_gemm::{GemmSession, UNIT};
        let mut all: Vec<QMat> = Vec::new();
        for l in &self.layers { all.extend_from_slice(&[l.q, l.k, l.v, l.o, l.gate, l.up, l.down]); }
        all.push(self.embd);
        all.sort_by_key(|q| q.id);
        let max_k = all.iter().map(|q| q.cols / UNIT).max().unwrap_or(1);
        let mut sess = GemmSession::open(&o.pdi, &o.insts, o.m_rows, max_k)?;
        let mut mats = Vec::with_capacity(all.len());
        for (i, w) in all.iter().enumerate() {
            if w.id != i || w.cols % UNIT != 0 { return Err("npu: unexpected matrix layout".into()); }
            let (nk, nn) = (w.cols / UNIT, (w.rows + UNIT - 1) / UNIT);
            let mut units = Vec::with_capacity(nk * nn);
            let mut ptrs: Vec<P<i8>> = Vec::with_capacity(nk * nn);
            for _ in 0..nk * nn {
                let (idx, p) = sess.add_unit()?;
                units.push(idx);
                ptrs.push(P(p));
            }
            let mut scales = vec![0f32; w.rows];
            let (sp, wp, kern) = (P(scales.as_mut_ptr()), BytePtr(w.ptr), self.kern);
            let (rows, cols, rb) = (w.rows, w.cols, w.cols / 32 * Q8_BLOCK);
            let ptrs_ref = &ptrs;
            let nch = (self.pool.threads * 8).min(rows).max(1);
            self.pool.run(nch, &|c| unsafe {
                let mut buf = [0f32; MAX_COLS];
                for r in (c * rows / nch)..((c + 1) * rows / nch) {
                    kern.decode_row(wp.get().add(r * rb), cols, buf.as_mut_ptr());
                    let mut mx = 0f32;
                    for v in &buf[..cols] { mx = mx.max(v.abs()); }
                    let s = if mx > 0.0 { mx / 127.0 } else { 1.0 };
                    *sp.get().add(r) = s;
                    let inv = 1.0 / s;
                    let (ns, n) = (r / UNIT, r % UNIT);
                    for ks in 0..nk {
                        let up = ptrs_ref[ks * nn + ns].get();
                        for k in 0..UNIT { *up.add(k * UNIT + n) = (buf[ks * UNIT + k] * inv).round() as i8; }
                    }
                }
            });
            for &u in &units { sess.flush_unit(u); }
            mats.push(NpuMat { units, scales, nk, nn });
        }
        self.ctr.verify_matmuls_left.store(o.verify_matmuls, Ordering::Relaxed);
        self.npu = Some(Mutex::new(NpuState { sess, mats }));
        Ok(())
    }

    pub fn engine(&self) -> &'static str {
        if self.gpu.is_some() { "gpu-vulkan" } else if self.npu.is_some() { "npu-xdna2" } else if self.kern.avx512 { "cpu-avx512f" } else { "cpu-scalar" }
    }
    pub fn npu_units(&self) -> usize { self.npu.as_ref().map_or(0, |n| n.lock().unwrap().sess.unit_count()) }
    pub fn npu_rows(&self) -> usize { self.npu.as_ref().map_or(0, |n| n.lock().unwrap().sess.m) }

    /// y = x * W^T on the NPU. Activations are quantised per row to 15 bits and split into two
    /// int8 limbs (x ~ a * (128 * hi + lo)), so each activation row occupies two overlay rows and
    /// the result is recombined exactly from two int32 outputs.
    fn matmul_npu(&self, st: &mut NpuState, w: &QMat, x: &[f32], b: usize, y: &mut [f32]) {
        use crate::npu_gemm::UNIT;
        let NpuState { sess, mats } = st;
        let mat = &mats[w.id];
        let (rows, cols, nk, nn) = (w.rows, w.cols, mat.nk, mat.nn);
        let cap = sess.m / 2;
        let verify = self.ctr.verify_matmuls_left.load(Ordering::Relaxed) > 0;
        if verify { self.ctr.verify_matmuls_left.fetch_sub(1, Ordering::Relaxed); }
        let jobs: Vec<(usize, usize)> = (0..nk * nn).map(|j| (j / nn, mat.units[j])).collect();
        let t0 = Instant::now();
        let mut i0 = 0;
        while i0 < b {
            let nb = (b - i0).min(cap);
            let mut ascale = vec![0f32; nb];
            for i in 0..nb {
                let xr = &x[(i0 + i) * cols..(i0 + i + 1) * cols];
                let mx = xr.iter().fold(0f32, |m, v| m.max(v.abs()));
                let a = if mx > 0.0 { mx / 16000.0 } else { 1.0 };
                ascale[i] = a;
                let inv = 1.0 / a;
                for ks in 0..nk {
                    let ap = sess.a_ptr(ks);
                    for k in 0..UNIT {
                        let v = (xr[ks * UNIT + k] * inv).round() as i32;
                        let hi = (v + 64) >> 7;
                        unsafe {
                            *ap.add((2 * i) * UNIT + k) = hi as i8;
                            *ap.add((2 * i + 1) * UNIT + k) = (v - (hi << 7)) as i8;
                        }
                    }
                }
            }
            for ks in 0..nk { sess.flush_a(ks, 2 * nb); }
            for v in y[i0 * rows..(i0 + nb) * rows].iter_mut() { *v = 0.0; }
            let a_ptrs: Vec<*const i8> = (0..nk).map(|ks| sess.a_ptr(ks) as *const i8).collect();
            let b_ptrs: Vec<*const i8> = jobs.iter().map(|&(_, u)| sess.unit_ptr(u)).collect();
            let ctr = &self.ctr;
            let res = sess.run(&jobs, 2 * nb, |j, c| {
                let (ks, ns) = (j / nn, j % nn);
                let ncols = (rows - ns * UNIT).min(UNIT);
                for i in 0..nb {
                    let hi = &c[(2 * i) * UNIT..(2 * i) * UNIT + ncols];
                    let lo = &c[(2 * i + 1) * UNIT..(2 * i + 1) * UNIT + ncols];
                    let yr = &mut y[(i0 + i) * rows + ns * UNIT..(i0 + i) * rows + ns * UNIT + ncols];
                    for n in 0..ncols { yr[n] += hi[n] as f32 * 128.0 + lo[n] as f32; }
                }
                if verify {
                    // Exact integer reference on the CPU for every cell the NPU returned.
                    let (ap, bp) = (a_ptrs[ks], b_ptrs[j]);
                    let mut acc = [0i32; 1024];
                    let mut bad = 0u64;
                    for r in 0..2 * nb {
                        acc.iter_mut().for_each(|v| *v = 0);
                        for k in 0..UNIT {
                            let a = unsafe { *ap.add(r * UNIT + k) } as i32;
                            if a == 0 { continue; }
                            let brow = unsafe { std::slice::from_raw_parts(bp.add(k * UNIT), UNIT) };
                            for n in 0..UNIT { acc[n] += a * brow[n] as i32; }
                        }
                        for n in 0..UNIT { if acc[n] != c[r * UNIT + n] { bad += 1; } }
                    }
                    ctr.verified_cells.fetch_add((2 * nb * UNIT) as u64, Ordering::Relaxed);
                    ctr.mismatched_cells.fetch_add(bad, Ordering::Relaxed);
                }
            });
            if let Err(e) = res { panic!("NPU dispatch failed: {}", e); }
            for i in 0..nb {
                let a = ascale[i];
                let yr = &mut y[(i0 + i) * rows..(i0 + i + 1) * rows];
                for r in 0..rows { yr[r] *= a * mat.scales[r]; }
            }
            i0 += nb;
        }
        self.ctr.npu_ns.fetch_add(t0.elapsed().as_nanos() as u64, Ordering::Relaxed);
        self.ctr.npu_macs.fetch_add((b * rows * cols) as u64, Ordering::Relaxed);
    }

    pub fn threads(&self) -> usize { self.pool.threads }
    pub fn avx512(&self) -> bool { self.kern.avx512 }

    /// y[b, rows] = x[b, cols] * W^T. Each weight row is decoded once for all `b`.
    fn matmul(&self, w: &QMat, x: &[f32], b: usize, y: &mut [f32]) -> Result<(), String> {
        let (rows, cols) = (w.rows, w.cols);
        debug_assert!(x.len() >= b * cols && y.len() >= b * rows);
        if let Some(gpu) = &self.gpu {
            let mut g = gpu.lock().unwrap();
            let wh = g.w[w.id].id;
            g.gemm(wh, rows, cols, x, b, y)?;
            self.ctr.gpu_macs.fetch_add((b * rows * cols) as u64, Ordering::Relaxed);
            return Ok(());
        }
        if let Some(npu) = &self.npu {
            self.matmul_npu(&mut npu.lock().unwrap(), w, x, b, y);
            return Ok(());
        }
        self.ctr.cpu_macs.fetch_add((b * rows * cols) as u64, Ordering::Relaxed);
        let rb = cols / 32 * Q8_BLOCK;
        let (yp, xp, wp, kern) = (MutPtr(y.as_mut_ptr()), MutPtr(x.as_ptr() as *mut f32), BytePtr(w.ptr), self.kern);
        let nch = rows.min(self.pool.threads * 4).max(1);
        self.pool.run(nch, &|c| unsafe {
            let (r0, r1) = (c * rows / nch, (c + 1) * rows / nch);
            let mut buf = [0f32; MAX_COLS];
            let (y, x) = (yp.get(), xp.get() as *const f32);
            for r in r0..r1 {
                kern.decode_row(wp.get().add(r * rb), cols, buf.as_mut_ptr());
                let mut bi = 0;
                while bi + 4 <= b {
                    let o = kern.dot4(buf.as_ptr(), [x.add(bi * cols), x.add((bi + 1) * cols), x.add((bi + 2) * cols), x.add((bi + 3) * cols)], cols);
                    for j in 0..4 { *y.add((bi + j) * rows + r) = o[j]; }
                    bi += 4;
                }
                while bi < b {
                    *y.add(bi * rows + r) = kern.dot1(buf.as_ptr(), x.add(bi * cols), cols);
                    bi += 1;
                }
            }
        });
        Ok(())
    }

    fn rmsnorm(&self, x: &[f32], w: &[f32], out: &mut [f32]) {
        let n = w.len();
        for (xi, oi) in x.chunks_exact(n).zip(out.chunks_exact_mut(n)) {
            let ss: f32 = xi.iter().map(|v| v * v).sum();
            let s = 1.0 / (ss / n as f32 + self.eps).sqrt();
            for j in 0..n { oi[j] = xi[j] * s * w[j]; }
        }
    }

    fn rope(&self, v: &mut [f32], pos: usize) {
        let half = self.hd / 2;
        let scale = self.rope_base.powf(-2.0 / self.hd as f32);
        let mut cs = [(0f32, 0f32); MAX_COLS / 2];
        let mut theta = pos as f32;
        for c in cs.iter_mut().take(half) {
            *c = (theta.cos(), theta.sin());
            theta *= scale;
        }
        for head in v.chunks_exact_mut(self.hd) {
            for i in 0..half {
                let (c, s) = cs[i];
                let (x0, x1) = (head[i], head[i + half]);
                head[i] = x0 * c - x1 * s;
                head[i + half] = x0 * s + x1 * c;
            }
        }
    }

    /// Advance a set of rows `(seq, pos, token)` one layer stack. Rows of one sequence must be
    /// position-ordered and continue that sequence's cache. Returns logits for `want` rows.
    fn forward(
        &self, base: Option<&[LayerKv]>, base_len: usize, tails: &mut [Vec<LayerKv>],
        rows: &[(usize, usize, u32)], want: &[usize],
    ) -> Result<(Vec<f32>, Vec<f32>), String> {
        let (b, d, hd, ff) = (rows.len(), self.d, self.hd, self.ff);
        let (qd, kd) = (self.n_head * hd, self.n_kv * hd);
        let group = self.n_head / self.n_kv;
        let kern = self.kern;
        let mut h = vec![0f32; b * d];
        let erb = d / 32 * Q8_BLOCK;
        for (i, &(_, _, t)) in rows.iter().enumerate() {
            unsafe { kern.decode_row(self.embd.ptr.add(t as usize * erb), d, h[i * d..].as_mut_ptr()); }
        }
        let mut xn = vec![0f32; b * d];
        let (mut q, mut k, mut v) = (vec![0f32; b * qd], vec![0f32; b * kd], vec![0f32; b * kd]);
        let mut qn = vec![0f32; b * qd];
        let mut kn = vec![0f32; b * kd];
        let mut att = vec![0f32; b * qd];
        let mut o = vec![0f32; b * d];
        let (mut g, mut u) = (vec![0f32; b * ff], vec![0f32; b * ff]);
        let scale = 1.0 / (hd as f32).sqrt();

        for (l, ly) in self.layers.iter().enumerate() {
            self.rmsnorm(&h, &ly.attn_norm, &mut xn);
            self.matmul(&ly.q, &xn, b, &mut q)?;
            self.matmul(&ly.k, &xn, b, &mut k)?;
            self.matmul(&ly.v, &xn, b, &mut v)?;
            self.rmsnorm(&q, &ly.q_norm, &mut qn);
            self.rmsnorm(&k, &ly.k_norm, &mut kn);
            for (i, &(s, pos, _)) in rows.iter().enumerate() {
                self.rope(&mut qn[i * qd..(i + 1) * qd], pos);
                self.rope(&mut kn[i * kd..(i + 1) * kd], pos);
                let t = &mut tails[s][l];
                debug_assert_eq!(base_len * 0 + t.k.len() / kd + if base.is_some() { base_len } else { 0 }, pos);
                t.k.extend_from_slice(&kn[i * kd..(i + 1) * kd]);
                t.v.extend_from_slice(&v[i * kd..(i + 1) * kd]);
            }
            {
                let tails_ro: &[Vec<LayerKv>] = tails;
                let blen = if base.is_some() { base_len } else { 0 };
                let (ap, qp) = (MutPtr(att.as_mut_ptr()), MutPtr(qn.as_mut_ptr()));
                self.pool.run(b, &|i| unsafe {
                    let (s, pos, _) = rows[i];
                    let tail = &tails_ro[s][l];
                    let n_ctx = pos + 1;
                    self.ctr.cpu_macs.fetch_add((2 * n_ctx * qd) as u64, Ordering::Relaxed);
                    let mut sc = vec![0f32; n_ctx];
                    let out = ap.get().add(i * qd);
                    std::ptr::write_bytes(out, 0, qd);
                    for hh in 0..(qd / hd) {
                        let kvh = hh / group;
                        let qv = qp.get().add(i * qd + hh * hd) as *const f32;
                        let mut mx = f32::NEG_INFINITY;
                        for t in 0..n_ctx {
                            let kp = if t < blen { base.unwrap()[l].k.as_ptr().add(t * kd + kvh * hd) }
                                     else { tail.k.as_ptr().add((t - blen) * kd + kvh * hd) };
                            let sv = kern.dot1(qv, kp, hd) * scale;
                            sc[t] = sv;
                            if sv > mx { mx = sv; }
                        }
                        let mut z = 0f32;
                        for t in 0..n_ctx { sc[t] = (sc[t] - mx).exp(); z += sc[t]; }
                        let zi = 1.0 / z;
                        for t in 0..n_ctx {
                            let vp = if t < blen { base.unwrap()[l].v.as_ptr().add(t * kd + kvh * hd) }
                                     else { tail.v.as_ptr().add((t - blen) * kd + kvh * hd) };
                            kern.axpy(sc[t] * zi, vp, out.add(hh * hd), hd);
                        }
                    }
                });
            }
            self.matmul(&ly.o, &att, b, &mut o)?;
            for i in 0..b * d { h[i] += o[i]; }
            self.rmsnorm(&h, &ly.ffn_norm, &mut xn);
            self.matmul(&ly.gate, &xn, b, &mut g)?;
            self.matmul(&ly.up, &xn, b, &mut u)?;
            for i in 0..b * ff {
                let x = g[i];
                g[i] = x / (1.0 + (-x).exp()) * u[i];
            }
            self.matmul(&ly.down, &g, b, &mut o)?;
            for i in 0..b * d { h[i] += o[i]; }
        }
        if want.is_empty() { return Ok((Vec::new(), Vec::new())); }
        let mut hn = vec![0f32; want.len() * d];
        for (j, &i) in want.iter().enumerate() {
            self.rmsnorm(&h[i * d..(i + 1) * d], &self.out_norm, &mut hn[j * d..(j + 1) * d]);
        }
        let mut logits = vec![0f32; want.len() * self.vocab];
        self.matmul(&self.embd, &hn, want.len(), &mut logits)?;
        self.add_lora(&hn, want.len(), &mut logits);
        Ok((logits, hn))
    }

    /// logits += scale * B (A h) for each row.
    fn add_lora(&self, hn: &[f32], n: usize, logits: &mut [f32]) {
        let guard = self.lora.lock().unwrap();
        let Some(l) = guard.as_ref() else { return };
        let (d, v, kern) = (self.d, self.vocab, self.kern);
        let (lp, hp) = (MutPtr(logits.as_mut_ptr()), MutPtr(hn.as_ptr() as *mut f32));
        let (ap, bp) = (MutPtr(l.a.as_ptr() as *mut f32), MutPtr(l.bt.as_ptr() as *mut f32));
        let (r, scale) = (l.r, l.scale);
        self.pool.run(n, &|j| unsafe {
            for ri in 0..r {
                let z = kern.dot1(ap.get().add(ri * d), hp.get().add(j * d), d) * scale;
                kern.axpy(z, bp.get().add(ri * v), lp.get().add(j * v), v);
            }
        });
        self.ctr.cpu_macs.fetch_add((n * r * (d + v)) as u64, Ordering::Relaxed);
    }

    /// Create (or reset) the LoRA adapter: A ~ small deterministic noise, B = 0, so the policy starts unchanged.
    pub fn lora_init(&self, r: usize, scale: f32, seed: u64) -> Result<(), String> {
        if r == 0 || r % 4 != 0 { return Err("lora rank must be a positive multiple of 4".into()); }
        let (d, v) = (self.d, self.vocab);
        let mut rng = Rng(seed | 1);
        let a: Vec<f32> = (0..r * d).map(|_| (rng.next_f32() - 0.5) * 2.0 / (d as f32).sqrt()).collect();
        let bt = vec![0f32; r * v];
        let bt_gpu = match &self.gpu { Some(g) => Some(g.lock().unwrap().api.buffer(&bt)?), None => None };
        *self.lora.lock().unwrap() = Some(Lora {
            r, scale, a, bt, ga: vec![0.0; r * d], gbt: vec![0.0; r * v], n_pos: 0,
            ma: vec![0.0; r * d], va: vec![0.0; r * d], mbt: vec![0.0; r * v], vbt: vec![0.0; r * v], t: 0, bt_gpu,
        });
        Ok(())
    }

    /// GRPO policy gradient for the last captured rollouts: loss = -sum_i adv_i * sum_t log p(tok_t | h_t).
    /// Accumulates gradients for the LoRA; `optim_step` applies them. The two vocabulary-sized
    /// matrix products (logits = E h, and B^T g) go through the engine's GEMM, i.e. the GPU kernel
    /// on the GPU engine.
    pub fn forward_backward(&self, adv: &[f32]) -> Result<TrainStats, String> {
        let t0 = Instant::now();
        let cap = self.capture.lock().unwrap();
        if cap.acts.len() != adv.len() { return Err(format!("forward_backward: {} advantages for {} captured rollouts", adv.len(), cap.acts.len())); }
        let mut guard = self.lora.lock().unwrap();
        let l = guard.as_mut().ok_or("forward_backward: call lora-init! first")?;
        let (d, v, r) = (self.d, self.vocab, l.r);
        let d0 = self.gpu.as_ref().map_or(0, |g| g.lock().unwrap().dispatches);
        let mut pos: Vec<(usize, usize)> = Vec::new();
        for (i, acts) in cap.acts.iter().enumerate() {
            if adv[i] != 0.0 { for t in 0..acts.len() { pos.push((i, t)); } }
        }
        let chunk = 24usize;
        let (mut loss, mut logp_sum) = (0f64, 0f64);
        let mut h = vec![0f32; chunk * d];
        let mut z = vec![0f32; chunk * r];
        let mut g = vec![0f32; chunk * v];
        let mut btg = vec![0f32; chunk * r];
        for ch in pos.chunks(chunk) {
            let n = ch.len();
            for (j, &(i, t)) in ch.iter().enumerate() { h[j * d..(j + 1) * d].copy_from_slice(&cap.hs[i][t * d..(t + 1) * d]); }
            self.matmul(&self.embd, &h[..n * d], n, &mut g[..n * v])?;
            for j in 0..n {
                for ri in 0..r {
                    let zr = unsafe { self.kern.dot1(l.a.as_ptr().add(ri * d), h.as_ptr().add(j * d), d) };
                    z[j * r + ri] = zr;
                    unsafe { self.kern.axpy(zr * l.scale, l.bt.as_ptr().add(ri * v), g.as_mut_ptr().add(j * v), v); }
                }
            }
            // softmax -> g = adv * (p - onehot), in place, one row per pool chunk
            let gp = MutPtr(g.as_mut_ptr());
            let stats: Vec<Mutex<f64>> = (0..n).map(|_| Mutex::new(0.0)).collect();
            let (cap_ref, stats_ref) = (&*cap, &stats);
            self.pool.run(n, &|j| unsafe {
                let row = std::slice::from_raw_parts_mut(gp.get().add(j * v), v);
                let (i, t) = ch[j];
                let tok = cap_ref.acts[i][t] as usize;
                let mx = row.iter().fold(f32::NEG_INFINITY, |m, x| m.max(*x));
                let mut zsum = 0f64;
                for x in row.iter_mut() { *x = (*x - mx).exp(); zsum += *x as f64; }
                let lp = ((row[tok] as f64) / zsum).max(1e-30).ln();
                *stats_ref[j].lock().unwrap() = lp;
                let a = adv[i] / zsum as f32;
                for x in row.iter_mut() { *x *= a; }
                row[tok] -= adv[i];
            });
            for (j, &(i, _)) in ch.iter().enumerate() {
                let lp = *stats[j].lock().unwrap();
                logp_sum += lp;
                loss -= adv[i] as f64 * lp;
            }
            // B^T g  (r x vocab weight against vocab-wide rows)
            match (&self.gpu, &l.bt_gpu) {
                (Some(gpu), Some(bh)) => {
                    gpu.lock().unwrap().gemm(bh.id, r, v, &g[..n * v], n, &mut btg[..n * r])?;
                    self.ctr.gpu_macs.fetch_add((n * r * v) as u64, Ordering::Relaxed);
                }
                _ => {
                    for j in 0..n { for ri in 0..r {
                        btg[j * r + ri] = unsafe { self.kern.dot1(l.bt.as_ptr().add(ri * v), g.as_ptr().add(j * v), v) };
                    } }
                    self.ctr.cpu_macs.fetch_add((n * r * v) as u64, Ordering::Relaxed);
                }
            }
            // dA[ri] += scale * btg[j][ri] * h_j ;  dBt[ri] += scale * z[j][ri] * g_j
            for j in 0..n { for ri in 0..r { unsafe {
                self.kern.axpy(l.scale * btg[j * r + ri], h.as_ptr().add(j * d), l.ga.as_mut_ptr().add(ri * d), d);
                self.kern.axpy(l.scale * z[j * r + ri], g.as_ptr().add(j * v), l.gbt.as_mut_ptr().add(ri * v), v);
            } } }
            l.n_pos += n as u64;
        }
        let np = pos.len().max(1) as f64;
        Ok(TrainStats {
            positions: pos.len() as u64, loss: loss / np, mean_logp: logp_sum / np,
            ms: t0.elapsed().as_secs_f64() * 1000.0,
            gpu_dispatches: self.gpu.as_ref().map_or(0, |g| g.lock().unwrap().dispatches) - d0,
        })
    }

    /// Adam step on the accumulated LoRA gradients; returns (positions used, gradient L2 norm).
    pub fn optim_step(&self, lr: f32) -> Result<(u64, f64), String> {
        let mut guard = self.lora.lock().unwrap();
        let l = guard.as_mut().ok_or("optim_step: call lora-init! first")?;
        if l.n_pos == 0 { return Ok((0, 0.0)); }
        let inv = 1.0 / l.n_pos as f32;
        l.t += 1;
        let (b1, b2) = (0.9f32, 0.999f32);
        let (c1, c2) = (1.0 - b1.powi(l.t as i32), 1.0 - b2.powi(l.t as i32));
        let mut norm = 0f64;
        let mut adam = |p: &mut [f32], g: &mut [f32], m: &mut [f32], vv: &mut [f32]| {
            for i in 0..p.len() {
                let gi = g[i] * inv;
                norm += (gi as f64) * (gi as f64);
                m[i] = b1 * m[i] + (1.0 - b1) * gi;
                vv[i] = b2 * vv[i] + (1.0 - b2) * gi * gi;
                p[i] -= lr * (m[i] / c1) / ((vv[i] / c2).sqrt() + 1e-8);
                g[i] = 0.0;
            }
        };
        adam(&mut l.a, &mut l.ga, &mut l.ma, &mut l.va);
        adam(&mut l.bt, &mut l.gbt, &mut l.mbt, &mut l.vbt);
        let used = l.n_pos;
        l.n_pos = 0;
        if let (Some(gpu), Some(bh)) = (&self.gpu, &l.bt_gpu) { (gpu.lock().unwrap().api.patch)(bh.id, 0, &l.bt)?; }
        Ok((used, norm.sqrt()))
    }


    fn sample(&self, logits: &[f32], temp: f32, top_k: usize, top_p: f32, rng: &mut Rng) -> u32 {
        if temp <= 0.0 || top_k <= 1 {
            let mut bi = 0;
            for i in 1..logits.len() { if logits[i] > logits[bi] { bi = i; } }
            return bi as u32;
        }
        let k = top_k.min(logits.len());
        let mut top: Vec<(f32, u32)> = Vec::with_capacity(k + 1);
        for (i, &l) in logits.iter().enumerate() {
            if top.len() < k || l > top[top.len() - 1].0 {
                let at = top.iter().position(|&(v, _)| l > v).unwrap_or(top.len());
                top.insert(at, (l, i as u32));
                if top.len() > k { top.pop(); }
            }
        }
        let mx = top[0].0;
        let mut z = 0f32;
        for t in top.iter_mut() { t.0 = ((t.0 - mx) / temp).exp(); z += t.0; }
        let mut keep = top.len();
        let mut acc = 0f32;
        for (i, t) in top.iter().enumerate() {
            acc += t.0 / z;
            if acc >= top_p { keep = i + 1; break; }
        }
        let zk: f32 = top[..keep].iter().map(|t| t.0).sum();
        let mut r = rng.next_f32() * zk;
        for t in &top[..keep] {
            r -= t.0;
            if r <= 0.0 { return t.1; }
        }
        top[keep - 1].1
    }

    pub fn chat_prompt(&self, user: &str, system: Option<&str>, think: bool) -> String {
        let mut s = String::new();
        if let Some(sys) = system { s.push_str(&format!("<|im_start|>system\n{}<|im_end|>\n", sys)); }
        s.push_str(&format!("<|im_start|>user\n{}<|im_end|>\n<|im_start|>assistant\n", user));
        if !think { s.push_str("<think>\n\n</think>\n\n"); }
        s
    }

    /// K rollouts of one prompt: one shared prefill, then K-wide batched decode.
    pub fn rollouts(&self, prompt: &str, o: &GenOpts) -> Result<GenOut, String> {
        let text = if o.raw { prompt.to_string() } else { self.chat_prompt(prompt, o.system.as_deref(), o.think) };
        let ids = self.tok.encode(&text);
        if ids.is_empty() { return Err("empty prompt".into()); }
        let kk = o.temps.len().max(1);
        if ids.len() + o.max_tokens > self.ctx { return Err("prompt + max_tokens exceeds model context".into()); }

        let snap = |c: &AtomicU64| c.load(Ordering::Relaxed);
        let (m0, c0, n0s, v0, x0) = (snap(&self.ctr.npu_macs), snap(&self.ctr.cpu_macs), snap(&self.ctr.npu_ns),
                                     snap(&self.ctr.verified_cells), snap(&self.ctr.mismatched_cells));
        let d0 = self.npu.as_ref().map_or(0, |n| n.lock().unwrap().sess.dispatches);
        let (g0, gd0) = (snap(&self.ctr.gpu_macs), self.gpu.as_ref().map_or(0, |g| g.lock().unwrap().dispatches));
        let t0 = Instant::now();
        let mut base = vec![vec![LayerKv::default(); self.n_layer]];
        let rows: Vec<(usize, usize, u32)> = ids.iter().enumerate().map(|(p, &t)| (0, p, t)).collect();
        let (first, first_h) = self.forward(None, 0, &mut base, &rows, &[rows.len() - 1])?;
        let base = base.pop().unwrap();
        let prefill_ms = t0.elapsed().as_secs_f64() * 1000.0;

        let t1 = Instant::now();
        let n0 = ids.len();
        let mut tails: Vec<Vec<LayerKv>> = (0..kk).map(|_| vec![LayerKv::default(); self.n_layer]).collect();
        let mut rngs: Vec<Rng> = (0..kk).map(|i| Rng(o.seed.wrapping_mul(0x9E37_79B9_7F4A_7C15).wrapping_add(i as u64 * 0xD1B5_4A32_D192_ED03) | 1)).collect();
        let mut outs: Vec<Vec<u32>> = vec![Vec::new(); kk];
        let mut cap = Capture { hs: vec![Vec::new(); kk], acts: vec![Vec::new(); kk] };
        let mut finished = vec![false; kk];
        let temp_of = |i: usize| o.temps.get(i).copied().unwrap_or(0.6);
        let mut active: Vec<usize> = Vec::new();
        for i in 0..kk {
            let t = self.sample(&first, temp_of(i), o.top_k, o.top_p, &mut rngs[i]);
            if o.capture { cap.hs[i].extend_from_slice(&first_h); cap.acts[i].push(t); }
            if self.eos.contains(&t) { finished[i] = true; } else { outs[i].push(t); active.push(i); }
        }
        let mut steps = 0;
        while !active.is_empty() {
            active.retain(|&i| outs[i].len() < o.max_tokens);
            if active.is_empty() { break; }
            let rows: Vec<(usize, usize, u32)> = active.iter().map(|&i| (i, n0 + outs[i].len() - 1, *outs[i].last().unwrap())).collect();
            let want: Vec<usize> = (0..rows.len()).collect();
            let (logits, hn) = self.forward(Some(&base), n0, &mut tails, &rows, &want)?;
            steps += 1;
            let mut still = Vec::with_capacity(active.len());
            for (j, &i) in active.iter().enumerate() {
                let t = self.sample(&logits[j * self.vocab..(j + 1) * self.vocab], temp_of(i), o.top_k, o.top_p, &mut rngs[i]);
                if o.capture { cap.hs[i].extend_from_slice(&hn[j * self.d..(j + 1) * self.d]); cap.acts[i].push(t); }
                if self.eos.contains(&t) { finished[i] = true; } else { outs[i].push(t); still.push(i); }
            }
            active = still;
        }
        let decode_ms = t1.elapsed().as_secs_f64() * 1000.0;
        if o.capture { *self.capture.lock().unwrap() = cap; }
        Ok(GenOut {
            texts: outs.iter().map(|v| self.tok.decode(v)).collect(),
            tokens: outs.iter().map(|v| v.len()).collect(),
            finished,
            prompt_tokens: n0,
            prefill_ms,
            decode_ms,
            steps,
            threads: self.pool.threads,
            avx512: self.kern.avx512,
            engine: self.engine(),
            gpu_macs: snap(&self.ctr.gpu_macs) - g0,
            gpu_dispatches: self.gpu.as_ref().map_or(0, |g| g.lock().unwrap().dispatches) - gd0,
            npu_macs: snap(&self.ctr.npu_macs) - m0,
            cpu_macs: snap(&self.ctr.cpu_macs) - c0,
            npu_ms: (snap(&self.ctr.npu_ns) - n0s) as f64 / 1e6,
            npu_dispatches: self.npu.as_ref().map_or(0, |n| n.lock().unwrap().sess.dispatches) - d0,
            verified_cells: snap(&self.ctr.verified_cells) - v0,
            mismatched_cells: snap(&self.ctr.mismatched_cells) - x0,
        })
    }
}

const MAX_COLS: usize = 4096;

// ---------------------------------------------------------------------------------------
// Process-wide model registry (handles are small integers handed to Enchant code)
// ---------------------------------------------------------------------------------------
static MODELS: Mutex<Vec<Arc<Model>>> = Mutex::new(Vec::new());

pub fn load_model(path: &str, npu: Option<NpuOpts>, gpu: Option<GpuOpts>) -> Result<(usize, Arc<Model>), String> {
    let want = if gpu.is_some() { "gpu-vulkan" } else if npu.is_some() { "npu-xdna2" } else { "cpu" };
    let mut reg = MODELS.lock().unwrap();
    if let Some(i) = reg.iter().position(|m| m.path == path && (m.engine() == want || (want == "cpu" && m.engine().starts_with("cpu")))) {
        return Ok((i, reg[i].clone()));
    }
    let m = Arc::new(Model::load_accel(path, npu, gpu)?);
    reg.push(m.clone());
    Ok((reg.len() - 1, m))
}

pub fn get_model(id: usize) -> Result<Arc<Model>, String> {
    MODELS.lock().unwrap().get(id).cloned().ok_or_else(|| format!("ec.llm: no model with id {}", id))
}
