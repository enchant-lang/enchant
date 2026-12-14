//! Frontier Prototypes for Enchant Native:
//!   1. Inline Monomorphic x86_64 ShapeMap + Vec Field-Loader JIT (zero `extern "C"` call, zero RC)
//!   2. Thread-Local Request Bump Arena (`RequestArena`: 2-insn bump alloc, 1-insn bulk reset)
//!   3. Columnar SoA (Structure-of-Arrays) In-Process Datom Table with SIMD-friendly contiguous scans
//!
//! Designed as clean, self-contained, zero-regression prototypes to measure real
//! speedups and surface architectural insights before full runtime integration.

use crate::value::{intern_atom, AtomId, Value};
#[cfg(target_arch = "x86_64")]
use crate::value::{shape_slot, HeapObj, HeapPayload};
use std::cell::RefCell;
use std::collections::HashMap;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Instant;

// ── Frontier 1: Inline Monomorphic x86_64 ShapeMap + Vec JIT ─────────────────

#[cfg(target_arch = "x86_64")]
#[derive(Debug, Clone, Copy)]
pub struct VerifiedHeapLayout {
    pub disc_off: usize,
    pub shape_disc: u8,
    pub vec_disc: u8,
    pub payload_shape_off: usize,
    pub payload_values_ptr_off: usize,
    pub vec_ptr_off: usize,
    pub vec_len_off: usize,
}

#[cfg(target_arch = "x86_64")]
pub fn probe_heap_layout() -> Option<&'static VerifiedHeapLayout> {
    static LAYOUT: OnceLock<Option<VerifiedHeapLayout>> = OnceLock::new();
    LAYOUT
        .get_or_init(|| {
            // Probe exact byte offsets of HeapPayload::ShapeMap and HeapPayload::Vec
            // using sentinel values — 100% immune to Rust struct field reordering!
            let k1 = intern_atom("__probe_k1");
            let k2 = intern_atom("__probe_k2");
            let sid = crate::value::register_shape(&[k1, k2]);
            let v1 = Value::int(0x1234_5678);
            let v2 = Value::int(0x2345_6789);
            let sm = Value::shape_map(sid, vec![v1.clone(), v2.clone()]);
            let sm_base = (sm.raw_bits() & 0x0000_FFFF_FFFF_FFFF) as usize;
            let sm_obj_size = std::mem::size_of::<HeapObj>();

            // Find exact pointer to values slice & shape id inside HeapObj
            let (expected_vals_ptr, expected_sid) = match sm.as_heap().map(|h| &h.payload) {
                Some(HeapPayload::ShapeMap { shape, values }) => (values.as_ptr() as usize, shape.0),
                _ => return None,
            };

            let sid2 = crate::value::register_shape(&[k2, k1]);
            let sm2 = Value::shape_map(sid2, vec![v2.clone(), v1.clone()]);
            let sm2_base = (sm2.raw_bits() & 0x0000_FFFF_FFFF_FFFF) as usize;
            let expected_sid2 = sid2.0;
            let mut payload_shape_off = None;
            let mut payload_values_ptr_off = None;
            for off in (8..=sm_obj_size.saturating_sub(4)).step_by(4) {
                let val_u32 = unsafe { *((sm_base + off) as *const u32) };
                let val2_u32 = unsafe { *((sm2_base + off) as *const u32) };
                if val_u32 == expected_sid && val2_u32 == expected_sid2 && payload_shape_off.is_none() {
                    payload_shape_off = Some(off);
                }
            }
            for off in (0..=sm_obj_size.saturating_sub(8)).step_by(8) {
                let val_usize = unsafe { *((sm_base + off) as *const usize) };
                if val_usize == expected_vals_ptr && payload_values_ptr_off.is_none() {
                    payload_values_ptr_off = Some(off);
                }
            }

            // Probe HeapPayload::Vec ptr and len offsets
            let mut raw_v = Vec::with_capacity(11); raw_v.push(v1.clone()); raw_v.push(v2.clone()); raw_v.push(Value::int(3)); let vv = Value::vec(raw_v);
            let vv_base = (vv.raw_bits() & 0x0000_FFFF_FFFF_FFFF) as usize;
            let (expected_vptr, expected_vlen) = match vv.as_heap().map(|h| &h.payload) {
                Some(HeapPayload::Vec(xs)) => (xs.as_ptr() as usize, xs.len()),
                _ => return None,
            };
            let mut vec_ptr_off = None;
            let mut vec_len_off = None;
            for off in (0..=sm_obj_size.saturating_sub(8)).step_by(8) {
                let val_usize = unsafe { *((vv_base + off) as *const usize) };
                if val_usize == expected_vptr && vec_ptr_off.is_none() {
                    vec_ptr_off = Some(off);
                } else if val_usize == expected_vlen && vec_len_off.is_none() && off >= 8 {
                    vec_len_off = Some(off);
                }
            }

            // Probe exact HeapPayload enum discriminant byte offset & values!
            let cm = Value::empty_map();
            let sv = Value::string("probe-str");
            let cv = Value::cons(v1.clone(), Value::empty_list());
            let cm_base = (cm.raw_bits() & 0x0000_FFFF_FFFF_FFFF) as usize;
            let sv_base = (sv.raw_bits() & 0x0000_FFFF_FFFF_FFFF) as usize;
            let cv_base = (cv.raw_bits() & 0x0000_FFFF_FFFF_FFFF) as usize;
            let mut disc_found: Option<(usize, u8, u8)> = None;
            for off in 8..sm_obj_size {
                unsafe {
                    let b_sm1 = *((sm_base + off) as *const u8);
                    let b_sm2 = *((sm2_base + off) as *const u8);
                    let b_vec = *((vv_base + off) as *const u8);
                    let b_cm = *((cm_base + off) as *const u8);
                    let b_sv = *((sv_base + off) as *const u8);
                    let b_cv = *((cv_base + off) as *const u8);
                    if b_sm1 == b_sm2
                        && b_sm1 != b_vec
                        && b_sm1 != b_cm
                        && b_sm1 != b_sv
                        && b_sm1 != b_cv
                        && b_vec != b_cm
                        && b_vec != b_sv
                        && b_vec != b_cv
                        && b_cm != b_sv
                        && b_cm != b_cv
                        && b_sv != b_cv
                    {
                        disc_found = Some((off, b_sm1, b_vec));
                        break;
                    }
                }
            }
            let (disc_off, shape_disc, vec_disc) = disc_found?;

            let layout = VerifiedHeapLayout {
                disc_off,
                shape_disc,
                vec_disc,
                payload_shape_off: payload_shape_off?,
                payload_values_ptr_off: payload_values_ptr_off?,
                vec_ptr_off: vec_ptr_off?,
                vec_len_off: vec_len_off?,
            };
            // Self-verify roundtrip read!
            unsafe {
                let got_sid = *((sm_base + layout.payload_shape_off) as *const u32);
                let got_vptr = *((sm_base + layout.payload_values_ptr_off) as *const *const u64);
                let got_0 = *got_vptr;
                let got_1 = *got_vptr.add(1);
                let got_vp = *((vv_base + layout.vec_ptr_off) as *const *const u64);
                let got_vl = *((vv_base + layout.vec_len_off) as *const usize);
                if got_sid != expected_sid
                    || got_0 != v1.raw_bits()
                    || got_1 != v2.raw_bits()
                    || got_vl != 3
                    || *got_vp != v1.raw_bits()
                {
                    return None;
                }
            }
            Some(layout)
        })
        .as_ref()
}

/// Prototype 1: Compile a monomorphic x86_64 machine-code loop that iterates a `Value::Vec`
/// of `ShapeMap` entities, checks `shape_id` inline (1 `cmp` insn), loads `active` and `price`
/// directly via `[values_ptr + slot*8]` (zero `extern "C"` calls, zero `Arc` RC), and sums!
#[cfg(target_arch = "x86_64")]
pub fn bench_monomorphic_shape_jit(items: &Value, active_kw: AtomId, price_kw: AtomId, iters: usize) -> Result<(i64, f64), String> {
    let layout = probe_heap_layout().ok_or("failed to probe HeapObj layout")?;
    let (shape_id, active_slot, price_slot) = match items.as_heap().map(|h| &h.payload) {
        Some(HeapPayload::Vec(xs)) if !xs.is_empty() => match xs[0].as_heap().map(|h| &h.payload) {
            Some(HeapPayload::ShapeMap { shape, .. }) => {
                let aslot = shape_slot(*shape, active_kw).ok_or("active_kw not in shape")?;
                let pslot = shape_slot(*shape, price_kw).ok_or("price_kw not in shape")?;
                (shape.0, aslot, pslot)
            }
            _ => return Err("items[0] is not a ShapeMap".into()),
        },
        _ => return Err("items must be a non-empty Vec".into()),
    };

    // Emit native x86_64: fn(vec_bits: u64) -> i64
    // rdi = vec_bits -> mask 48-bit ptr
    // r8 = vec.as_ptr(), r9 = vec.len(), rcx = i = 0, rax = acc = 0
    // Loop:
    //   cmp rcx, r9; jge done
    //   mov rdx, [r8 + rcx*8]       ; elem Value bits
    //   and rdx, r10                ; 48-bit HeapObj* (r10 = 0x0000_FFFF_FFFF_FFFF)
    //   cmp dword [rdx + shape_off], shape_id; jne slow_deopt
    //   mov rsi, [rdx + vals_off]   ; Box<[Value]> data ptr
    //   mov r11, [rsi + active_slot*8]
    //   or r11, 1; cmp r11, FALSE_BITS; je skip
    //   mov r11, [rsi + price_slot*8]
    //   shl r11, 16; sar r11, 16    ; unbox 48-bit signed int
    //   add rax, r11
    // skip:
    //   inc rcx; jmp loop
    // done: ret
    let mut code: Vec<u8> = Vec::with_capacity(192);
    // r10 = PAYLOAD_MASK (0x0000_FFFF_FFFF_FFFF)
    code.extend_from_slice(&[0x49, 0xBA]);
    code.extend_from_slice(&0x0000_FFFF_FFFF_FFFFu64.to_le_bytes());
    // and rdi, r10
    code.extend_from_slice(&[0x4C, 0x21, 0xD7]);
    // mov r8, [rdi + vec_ptr_off]
    code.extend_from_slice(&[0x4C, 0x8B, 0x87]);
    code.extend_from_slice(&(layout.vec_ptr_off as i32).to_le_bytes());
    // mov r9, [rdi + vec_len_off]
    code.extend_from_slice(&[0x4C, 0x8B, 0x8F]);
    code.extend_from_slice(&(layout.vec_len_off as i32).to_le_bytes());
    // xor rcx, rcx; xor rax, rax
    code.extend_from_slice(&[0x48, 0x31, 0xC9, 0x48, 0x31, 0xC0]);

    let loop_off = code.len();
    // cmp rcx, r9; jge done
    code.extend_from_slice(&[0x4C, 0x39, 0xC9]);
    code.extend_from_slice(&[0x0F, 0x8D]);
    let jge_done_pos = code.len();
    code.extend_from_slice(&0i32.to_le_bytes());

    // mov rdx, [r8 + rcx*8]
    code.extend_from_slice(&[0x49, 0x8B, 0x14, 0xC8]);
    // and rdx, r10
    code.extend_from_slice(&[0x4C, 0x21, 0xD2]);
    // cmp dword [rdx + payload_shape_off], shape_id
    code.extend_from_slice(&[0x81, 0xBA]);
    code.extend_from_slice(&(layout.payload_shape_off as i32).to_le_bytes());
    code.extend_from_slice(&shape_id.to_le_bytes());
    // jne deopt
    code.extend_from_slice(&[0x0F, 0x85]);
    let jne_deopt_pos = code.len();
    code.extend_from_slice(&0i32.to_le_bytes());

    // mov rsi, [rdx + payload_values_ptr_off]
    code.extend_from_slice(&[0x48, 0x8B, 0xB2]);
    code.extend_from_slice(&(layout.payload_values_ptr_off as i32).to_le_bytes());

    // mov r11, [rsi + active_slot*8]
    code.extend_from_slice(&[0x4C, 0x8B, 0x9E]);
    code.extend_from_slice(&((active_slot * 8) as i32).to_le_bytes());
    // or r11, 1
    code.extend_from_slice(&[0x49, 0x83, 0xCB, 0x01]);
    // movabs rdx, 0x7FF8_0000_0000_0001 (SPECIAL_FALSE)
    code.extend_from_slice(&[0x48, 0xBA]);
    code.extend_from_slice(&0x7FF8_0000_0000_0001u64.to_le_bytes());
    // cmp r11, rdx; je skip
    code.extend_from_slice(&[0x49, 0x39, 0xD3]);
    code.extend_from_slice(&[0x0F, 0x84]);
    let je_skip_pos = code.len();
    code.extend_from_slice(&0i32.to_le_bytes());

    // mov r11, [rsi + price_slot*8]
    code.extend_from_slice(&[0x4C, 0x8B, 0x9E]);
    code.extend_from_slice(&((price_slot * 8) as i32).to_le_bytes());
    // shl r11, 16; sar r11, 16
    code.extend_from_slice(&[0x49, 0xC1, 0xE3, 16, 0x49, 0xC1, 0xFB, 16]);
    // add rax, r11
    code.extend_from_slice(&[0x4C, 0x01, 0xD8]);

    let skip_off = code.len();
    // inc rcx
    code.extend_from_slice(&[0x48, 0xFF, 0xC1]);
    // jmp loop_off
    code.push(0xE9);
    let jmp_back_pos = code.len();
    code.extend_from_slice(&0i32.to_le_bytes());

    let done_off = code.len();
    code.push(0xC3); // ret

    let deopt_off = code.len();
    // mov rax, -1; ret
    code.extend_from_slice(&[0x48, 0xC7, 0xC0, 0xFF, 0xFF, 0xFF, 0xFF, 0xC3]);

    // Patch relative branches
    let patch = |buf: &mut [u8], pos: usize, target: usize| {
        let rel = (target as isize - (pos as isize + 4)) as i32;
        buf[pos..pos + 4].copy_from_slice(&rel.to_le_bytes());
    };
    patch(&mut code, jge_done_pos, done_off);
    patch(&mut code, jne_deopt_pos, deopt_off);
    patch(&mut code, je_skip_pos, skip_off);
    patch(&mut code, jmp_back_pos, loop_off);

    let exec = crate::mem::ExecBuffer::from_code(&code)?;
    let f: extern "C" fn(u64) -> i64 = unsafe { std::mem::transmute(exec.as_ptr()) };
    let bits = items.raw_bits();

    let t0 = Instant::now();
    let mut sum = 0i64;
    for _ in 0..iters {
        sum = f(bits);
    }
    let ms = t0.elapsed().as_secs_f64() * 1000.0;
    Ok((sum, ms))
}

// ── Frontier 2: Thread-Local Request Bump Arena ──────────────────────────────

pub struct RequestArena {
    buf: Vec<u8>,
    pos: usize,
}

impl RequestArena {
    pub fn with_capacity(bytes: usize) -> Self {
        Self {
            buf: vec![0u8; bytes],
            pos: 0,
        }
    }

    #[inline]
    pub fn reset(&mut self) {
        self.pos = 0;
    }

    #[inline]
    pub fn alloc_aligned(&mut self, size: usize, align: usize) -> Option<*mut u8> {
        let aligned = (self.pos + align - 1) & !(align - 1);
        let end = aligned + size;
        if end > self.buf.len() {
            return None;
        }
        self.pos = end;
        Some(unsafe { self.buf.as_mut_ptr().add(aligned) })
    }

    #[inline]
    pub fn alloc_u64_slice(&mut self, len: usize) -> Option<&mut [u64]> {
        let ptr = self.alloc_aligned(len * 8, 8)? as *mut u64;
        Some(unsafe { std::slice::from_raw_parts_mut(ptr, len) })
    }

    #[inline]
    pub fn alloc_str(&mut self, s: &str) -> Option<&str> {
        let bytes = s.as_bytes();
        let ptr = self.alloc_aligned(bytes.len(), 1)?;
        unsafe {
            std::ptr::copy_nonoverlapping(bytes.as_ptr(), ptr, bytes.len());
            Some(std::str::from_utf8_unchecked(std::slice::from_raw_parts(ptr, bytes.len())))
        }
    }
}

thread_local! {
    static REQ_ARENA: RefCell<RequestArena> = RefCell::new(RequestArena::with_capacity(4 * 1024 * 1024));
}

/// Benchmark 2: Compare `requests` x `nodes_per_req` temporary Hiccup-like node allocations
/// via standard Rust heap (`Vec<Value>` + `String`) vs `RequestArena` (2-insn bump + 1-insn reset).
pub fn bench_request_arena(requests: usize, nodes_per_req: usize) -> (f64, f64, usize) {
    // 1. Standard heap allocation (idiomatic Rust / Arc-based Value)
    let t0 = Instant::now();
    let mut heap_acc = 0usize;
    for r in 0..requests {
        let mut nodes: Vec<(String, Vec<u64>)> = Vec::with_capacity(nodes_per_req);
        for i in 0..nodes_per_req {
            let s = format!("row-{}-{}", r, i);
            let attrs = vec![i as u64, (i + 1) as u64, (i + 2) as u64, (i + 3) as u64];
            heap_acc = heap_acc.wrapping_add(s.len() + attrs.len());
            nodes.push((s, attrs));
        }
        drop(nodes);
    }
    let heap_ms = t0.elapsed().as_secs_f64() * 1000.0;

    // 2. Thread-local RequestArena bump + 1-instruction bulk reset
    let t1 = Instant::now();
    let mut arena_acc = 0usize;
    REQ_ARENA.with(|cell| {
        let mut arena = cell.borrow_mut();
        for _ in 0..requests {
            arena.reset();
            for i in 0..nodes_per_req {
                if let Some(slen) = arena.alloc_str("row-item-title").map(|s| s.len()) {
                    if let Some(attrs) = arena.alloc_u64_slice(4) {
                        attrs[0] = i as u64;
                        attrs[1] = (i + 1) as u64;
                        attrs[2] = (i + 2) as u64;
                        attrs[3] = (i + 3) as u64;
                        arena_acc = arena_acc.wrapping_add(slen + attrs.len());
                    }
                }
            }
        }
    });
    let arena_ms = t1.elapsed().as_secs_f64() * 1000.0;
    (heap_ms, arena_ms, heap_acc ^ arena_acc)
}

// ── Frontier 5: In-Process Columnar Datom SoA + SIMD-Friendly Scans ──────────

pub struct ColumnarTable {
    pub eids: Vec<u64>,
    pub record_type: Vec<u32>,
    pub entity_place: Vec<u64>,
    pub num_val: Vec<i64>,
    pub active: Vec<u8>,
}

impl ColumnarTable {
    pub fn from_entities(entities: &[Value]) -> Self {
        let n = entities.len();
        let mut eids = Vec::with_capacity(n);
        let mut record_type = Vec::with_capacity(n);
        let mut entity_place = Vec::with_capacity(n);
        let mut num_val = Vec::with_capacity(n);
        let mut active = Vec::with_capacity(n);

        let a_id = intern_atom("id");
        let a_kind = intern_atom("kind");
        let a_place = intern_atom("place");
        let a_price = intern_atom("price");
        let a_active = intern_atom("active");

        for e in entities {
            let id = e.map_get_atom(a_id).as_int().unwrap_or(0) as u64;
            let kt = e.map_get_atom(a_kind).as_atom().map(|a| a.0).unwrap_or(0);
            let pl = e.map_get_atom(a_place).as_int().unwrap_or(0) as u64;
            let pr = e.map_get_atom(a_price).as_int().unwrap_or(0);
            let ac = if e.map_get_atom(a_active).is_truthy() { 1u8 } else { 0u8 };
            eids.push(id);
            record_type.push(kt);
            entity_place.push(pl);
            num_val.push(pr);
            active.push(ac);
        }
        Self {
            eids,
            record_type,
            entity_place,
            num_val,
            active,
        }
    }

    /// Branchless SIMD-friendly sum over contiguous typed columns (`opt-level=3` auto-vectorizes).
    #[inline(never)]
    pub fn sum_where(&self, want_type: u32, want_place: u64) -> i64 {
        let n = self.eids.len();
        let rt = &self.record_type[..n];
        let pl = &self.entity_place[..n];
        let ac = &self.active[..n];
        let nv = &self.num_val[..n];
        let mut sum = 0i64;
        for i in 0..n {
            let m = ((rt[i] == want_type) as i64)
                & ((pl[i] == want_place) as i64)
                & (ac[i] as i64);
            sum += nv[i] * m;
        }
        sum
    }

    #[inline(never)]
    pub fn count_where(&self, want_type: u32, want_place: u64) -> usize {
        let n = self.eids.len();
        let rt = &self.record_type[..n];
        let pl = &self.entity_place[..n];
        let ac = &self.active[..n];
        let mut cnt = 0usize;
        for i in 0..n {
            let m = ((rt[i] == want_type) as usize)
                & ((pl[i] == want_place) as usize)
                & (ac[i] as usize);
            cnt += m;
        }
        cnt
    }
}

static COL_TABLES: OnceLock<Mutex<HashMap<u64, Arc<ColumnarTable>>>> = OnceLock::new();
static NEXT_COL_ID: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);

pub fn col_register(tbl: ColumnarTable) -> u64 {
    let id = NEXT_COL_ID.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let m = COL_TABLES.get_or_init(|| Mutex::new(HashMap::new()));
    m.lock().unwrap().insert(id, Arc::new(tbl));
    id
}

pub fn col_get(id: u64) -> Option<Arc<ColumnarTable>> {
    let m = COL_TABLES.get_or_init(|| Mutex::new(HashMap::new()));
    m.lock().unwrap().get(&id).cloned()
}

// ============================================================================
// Productized Frontier 5: General-Purpose Schema-Driven Columnar SoA Engine
// ============================================================================
//
// Works on ANY Enchant entity map schema (`[:kind :place :active :price ...]`),
// zero domain hardcoding in Rust. Auto-infers contiguous column types
// (`Int64`, `Atom32`, `Bool8`) and executes branchless SIMD-friendly scans.

pub enum ColVec {
    Int64(Vec<i64>),
    Atom32(Vec<u32>),
    Bool8(Vec<u8>),
}

pub struct DynamicColumnarTable {
    pub len: usize,
    pub cols: std::collections::HashMap<AtomId, ColVec>,
}

impl DynamicColumnarTable {
    pub fn from_entities_schema(entities: &[Value], schema: &[AtomId]) -> Self {
        let n = entities.len();
        let mut cols = std::collections::HashMap::with_capacity(schema.len());
        for &col_atom in schema {
            // Infer column kind from first non-nil value
            let mut kind = 0u8; // 0 = Int64, 1 = Atom32, 2 = Bool8
            for e in entities {
                let v = e.map_get_atom(col_atom);
                if !v.is_nil() {
                    if v.as_atom().is_some() {
                        kind = 1;
                    } else if v.as_bool().is_some() {
                        kind = 2;
                    } else {
                        kind = 0;
                    }
                    break;
                }
            }
            let cv = match kind {
                1 => {
                    let mut buf = Vec::with_capacity(n);
                    for e in entities {
                        buf.push(e.map_get_atom(col_atom).as_atom().map(|a| a.0).unwrap_or(u32::MAX));
                    }
                    ColVec::Atom32(buf)
                }
                2 => {
                    let mut buf = Vec::with_capacity(n);
                    for e in entities {
                        buf.push(if e.map_get_atom(col_atom).is_truthy() { 1u8 } else { 0u8 });
                    }
                    ColVec::Bool8(buf)
                }
                _ => {
                    let mut buf = Vec::with_capacity(n);
                    for e in entities {
                        buf.push(e.map_get_atom(col_atom).as_int().unwrap_or(0));
                    }
                    ColVec::Int64(buf)
                }
            };
            cols.insert(col_atom, cv);
        }
        Self { len: n, cols }
    }

    #[inline]
    fn eval_mask(&self, preds: &[(AtomId, Value)]) -> Vec<u8> {
        let mut mask = vec![1u8; self.len];
        for (col_atom, target) in preds {
            let Some(col) = self.cols.get(col_atom) else {
                mask.fill(0);
                return mask;
            };
            match col {
                ColVec::Atom32(xs) => {
                    let want = target.as_atom().map(|a| a.0).unwrap_or(u32::MAX);
                    for i in 0..self.len {
                        mask[i] &= (xs[i] == want) as u8;
                    }
                }
                ColVec::Bool8(xs) => {
                    let want = if target.is_truthy() { 1u8 } else { 0u8 };
                    for i in 0..self.len {
                        mask[i] &= (xs[i] == want) as u8;
                    }
                }
                ColVec::Int64(xs) => {
                    let want = target.as_int().unwrap_or(i64::MIN);
                    for i in 0..self.len {
                        mask[i] &= (xs[i] == want) as u8;
                    }
                }
            }
        }
        mask
    }

    pub fn sum_where_preds(&self, sum_col: AtomId, preds: &[(AtomId, Value)]) -> i64 {
        let Some(ColVec::Int64(vals)) = self.cols.get(&sum_col) else {
            return 0;
        };
        let mask = self.eval_mask(preds);
        let mut acc = 0i64;
        for i in 0..self.len {
            acc = acc.wrapping_add((-(mask[i] as i64)) & vals[i]);
        }
        acc
    }

    pub fn count_where_preds(&self, preds: &[(AtomId, Value)]) -> usize {
        let mask = self.eval_mask(preds);
        let mut cnt = 0usize;
        for i in 0..self.len {
            cnt += mask[i] as usize;
        }
        cnt
    }
}

static DYN_COL_TABLES: OnceLock<Mutex<Vec<Arc<DynamicColumnarTable>>>> = OnceLock::new();

pub fn dyn_col_register(tbl: DynamicColumnarTable) -> u64 {
    let reg = DYN_COL_TABLES.get_or_init(|| Mutex::new(Vec::new()));
    let mut g = reg.lock().unwrap();
    let id = g.len() as u64;
    g.push(Arc::new(tbl));
    id
}

pub fn dyn_col_get(id: u64) -> Option<Arc<DynamicColumnarTable>> {
    let reg = DYN_COL_TABLES.get_or_init(|| Mutex::new(Vec::new()));
    reg.lock().unwrap().get(id as usize).cloned()
}
