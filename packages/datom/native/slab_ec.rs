//! Frontier 4: Zero-Copy Cross-Process `TAG_IMMORTAL` / Columnar `mmap` Slabs (`ec.slab/*`).
//!
//! Exports a `ColumnarStore` into a self-describing, 8-byte-aligned, relocatable
//! binary slab (`ECSLAB01`) where column names and atom values use deterministic
//! 64-bit FNV-1a hashes (process-independent, zero intern-table coordination).
//!
//! A second OS process attaches the slab via `mmap(PROT_READ, MAP_SHARED)`:
//!   - **0 bytes copied**
//!   - **0 µs JSON/EDN parsing**
//!   - **Direct SIMD-friendly slice queries over shared kernel page cache**

use crate::columnar_ec::{get_store, ColVec};
use crate::mem::{mmap, munmap, MAP_FAILED, PROT_READ};
use crate::value::{atom_name, AtomId, Value};
use std::collections::HashMap;
use std::ffi::c_void;
use std::fs::File;
use std::io::Write;
use std::os::unix::io::AsRawFd;
use std::sync::{Arc, Mutex, OnceLock};

const SLAB_MAGIC: &[u8; 8] = b"ECSLAB01";
const SLAB_VERSION: u32 = 1;
const MAP_SHARED: i32 = 0x01;

#[inline]
pub fn fnv1a_64(bytes: &[u8]) -> u64 {
    let mut h: u64 = 0xcbf29ce484222325;
    for &b in bytes {
        h ^= b as u64;
        h = h.wrapping_mul(0x100000001b3);
    }
    h
}

#[inline]
pub fn atom_hash64(id: AtomId) -> u64 {
    let s = atom_name(id);
    fnv1a_64(s.as_bytes())
}

#[inline]
fn align8(n: usize) -> usize {
    (n + 7) & !7
}

#[derive(Debug, Clone, Copy)]
pub struct SlabColMeta {
    pub name_hash: u64,
    pub kind: u32, // 0 = Int64, 1 = AtomHash64, 2 = Bool8
    pub elem_size: u32,
    pub data_offset: usize,
    pub byte_len: usize,
}

enum ResolvedSlabPred<'a> {
    I64(&'a [i64], i64),
    U64(&'a [u64], u64),
    U8(&'a [u8], u8),
}

pub struct AttachedSlab {
    ptr: *const u8,
    len: usize,
    pub row_count: usize,
    pub alive_offset: usize,
    pub cols: HashMap<u64, SlabColMeta>,
}

unsafe impl Send for AttachedSlab {}
unsafe impl Sync for AttachedSlab {}

impl Drop for AttachedSlab {
    fn drop(&mut self) {
        if !self.ptr.is_null() && self.len > 0 {
            unsafe {
                munmap(self.ptr as *mut c_void, self.len);
            }
        }
    }
}

impl AttachedSlab {
    #[inline]
    fn alive_slice(&self) -> &[u8] {
        unsafe { std::slice::from_raw_parts(self.ptr.add(self.alive_offset), self.row_count) }
    }

    #[inline]
    fn col_i64(&self, meta: &SlabColMeta) -> &[i64] {
        unsafe {
            std::slice::from_raw_parts(
                self.ptr.add(meta.data_offset) as *const i64,
                self.row_count,
            )
        }
    }

    #[inline]
    fn col_u64(&self, meta: &SlabColMeta) -> &[u64] {
        unsafe {
            std::slice::from_raw_parts(
                self.ptr.add(meta.data_offset) as *const u64,
                self.row_count,
            )
        }
    }

    #[inline]
    fn col_u8(&self, meta: &SlabColMeta) -> &[u8] {
        unsafe {
            std::slice::from_raw_parts(self.ptr.add(meta.data_offset), self.row_count)
        }
    }

    /// Resolve predicate columns once into typed zero-copy mmap slices (0 heap mask alloc!).
    fn resolve_preds<'a>(&'a self, preds: &[(AtomId, Value)]) -> Option<Vec<ResolvedSlabPred<'a>>> {
        let mut out = Vec::with_capacity(preds.len());
        for (col_atom, target) in preds {
            let h = atom_hash64(*col_atom);
            let meta = self.cols.get(&h)?;
            match meta.kind {
                0 => out.push(ResolvedSlabPred::I64(
                    self.col_i64(meta),
                    target.as_int().unwrap_or(i64::MIN),
                )),
                1 => out.push(ResolvedSlabPred::U64(
                    self.col_u64(meta),
                    target.as_atom().map(atom_hash64).unwrap_or(u64::MAX),
                )),
                2 => out.push(ResolvedSlabPred::U8(
                    self.col_u8(meta),
                    if target.is_truthy() { 1u8 } else { 0u8 },
                )),
                _ => return None,
            }
        }
        Some(out)
    }

    /// Zero-allocation single-pass sum over mmap'd columnar slices.
    pub fn sum_where(&self, sum_col: AtomId, preds: &[(AtomId, Value)]) -> i64 {
        let h = atom_hash64(sum_col);
        let Some(meta) = self.cols.get(&h) else {
            return 0;
        };
        if meta.kind != 0 {
            return 0;
        }
        let Some(rpreds) = self.resolve_preds(preds) else {
            return 0;
        };
        let alive = self.alive_slice();
        let vals = self.col_i64(meta);
        let mut acc = 0i64;
        'row: for i in 0..self.row_count {
            if alive[i] == 0 {
                continue;
            }
            for rp in &rpreds {
                let ok = match rp {
                    ResolvedSlabPred::I64(xs, w) => xs[i] == *w,
                    ResolvedSlabPred::U64(xs, w) => xs[i] == *w,
                    ResolvedSlabPred::U8(xs, w) => xs[i] == *w,
                };
                if !ok {
                    continue 'row;
                }
            }
            acc = acc.wrapping_add(vals[i]);
        }
        acc
    }

    /// Zero-allocation single-pass count over mmap'd columnar slices.
    pub fn count_where(&self, preds: &[(AtomId, Value)]) -> usize {
        let Some(rpreds) = self.resolve_preds(preds) else {
            return 0;
        };
        let alive = self.alive_slice();
        let mut cnt = 0usize;
        'row: for i in 0..self.row_count {
            if alive[i] == 0 {
                continue;
            }
            for rp in &rpreds {
                let ok = match rp {
                    ResolvedSlabPred::I64(xs, w) => xs[i] == *w,
                    ResolvedSlabPred::U64(xs, w) => xs[i] == *w,
                    ResolvedSlabPred::U8(xs, w) => xs[i] == *w,
                };
                if !ok {
                    continue 'row;
                }
            }
            cnt += 1;
        }
        cnt
    }

    pub fn byte_len(&self) -> usize {
        self.len
    }
}

pub struct ExportStats {
    pub bytes: usize,
    pub rows: usize,
    pub cols: usize,
}

/// Export a live `ColumnarStore` to a relocatable, 8-byte-aligned binary slab file.
pub fn export_columnar(store_id: u64, path: &str) -> Result<ExportStats, String> {
    let store_arc = get_store(store_id).ok_or("ec.slab/export-columnar: unknown store id")?;
    let store = store_arc.lock().unwrap();
    let row_count = store.len;
    let col_count = store.cols.len();

    // Header (32 bytes) + Directory (col_count * 32 bytes)
    let header_len = 32usize;
    let dir_len = col_count * 32usize;
    let alive_offset = align8(header_len + dir_len);
    let mut cursor = align8(alive_offset + row_count);

    // Prepare column payloads & directory entries
    let mut atom_hash_cache: HashMap<u32, u64> = HashMap::new();
    let mut dir_entries: Vec<SlabColMeta> = Vec::with_capacity(col_count);
    let mut payloads: Vec<Vec<u8>> = Vec::with_capacity(col_count);

    for (&col_atom, col_vec) in &store.cols {
        let name_hash = atom_hash64(col_atom);
        let (kind, elem_size, bytes) = match col_vec {
            ColVec::Int64(xs) => {
                let mut b = Vec::with_capacity(xs.len() * 8);
                for &v in xs {
                    b.extend_from_slice(&v.to_le_bytes());
                }
                (0u32, 8u32, b)
            }
            ColVec::Atom32(xs) => {
                let mut b = Vec::with_capacity(xs.len() * 8);
                for &a in xs {
                    let h = if a == u32::MAX {
                        u64::MAX
                    } else {
                        *atom_hash_cache
                            .entry(a)
                            .or_insert_with(|| atom_hash64(AtomId(a)))
                    };
                    b.extend_from_slice(&h.to_le_bytes());
                }
                (1u32, 8u32, b)
            }
            ColVec::Bool8(xs) => (2u32, 1u32, xs.clone()),
        };
        let byte_len = bytes.len();
        dir_entries.push(SlabColMeta {
            name_hash,
            kind,
            elem_size,
            data_offset: cursor,
            byte_len,
        });
        cursor = align8(cursor + byte_len);
        payloads.push(bytes);
    }

    let total_len = cursor;
    let mut out = vec![0u8; total_len];

    // Write Header
    out[0..8].copy_from_slice(SLAB_MAGIC);
    out[8..12].copy_from_slice(&SLAB_VERSION.to_le_bytes());
    out[12..16].copy_from_slice(&(col_count as u32).to_le_bytes());
    out[16..24].copy_from_slice(&(row_count as u64).to_le_bytes());
    out[24..32].copy_from_slice(&(alive_offset as u64).to_le_bytes());

    // Write Directory
    for (i, meta) in dir_entries.iter().enumerate() {
        let base = header_len + i * 32;
        out[base..base + 8].copy_from_slice(&meta.name_hash.to_le_bytes());
        out[base + 8..base + 12].copy_from_slice(&meta.kind.to_le_bytes());
        out[base + 12..base + 16].copy_from_slice(&meta.elem_size.to_le_bytes());
        out[base + 16..base + 24].copy_from_slice(&(meta.data_offset as u64).to_le_bytes());
        out[base + 24..base + 32].copy_from_slice(&(meta.byte_len as u64).to_le_bytes());
    }

    // Write Alive bitmap
    out[alive_offset..alive_offset + row_count].copy_from_slice(&store.alive[..row_count]);

    // Write Column payloads
    for (meta, bytes) in dir_entries.iter().zip(payloads.iter()) {
        out[meta.data_offset..meta.data_offset + meta.byte_len].copy_from_slice(bytes);
    }

    let mut f = File::create(path).map_err(|e| format!("ec.slab/export-columnar: {}", e))?;
    f.write_all(&out)
        .map_err(|e| format!("ec.slab/export-columnar write: {}", e))?;

    Ok(ExportStats {
        bytes: total_len,
        rows: row_count,
        cols: col_count,
    })
}

/// Zero-copy attach a relocatable slab file into this process via `mmap(PROT_READ, MAP_SHARED)`.
pub fn attach_slab(path: &str) -> Result<AttachedSlab, String> {
    let f = File::open(path).map_err(|e| format!("ec.slab/attach open: {}", e))?;
    let meta = f
        .metadata()
        .map_err(|e| format!("ec.slab/attach metadata: {}", e))?;
    let len = meta.len() as usize;
    if len < 32 {
        return Err("ec.slab/attach: slab file too small".into());
    }
    let ptr = unsafe {
        mmap(
            std::ptr::null_mut(),
            len,
            PROT_READ,
            MAP_SHARED,
            f.as_raw_fd(),
            0,
        )
    };
    if ptr == MAP_FAILED {
        return Err("ec.slab/attach: mmap failed".into());
    }
    let bytes = unsafe { std::slice::from_raw_parts(ptr as *const u8, len) };
    if &bytes[0..8] != SLAB_MAGIC {
        unsafe {
            munmap(ptr, len);
        }
        return Err("ec.slab/attach: invalid magic".into());
    }
    let version = u32::from_le_bytes(bytes[8..12].try_into().unwrap());
    if version != SLAB_VERSION {
        unsafe {
            munmap(ptr, len);
        }
        return Err(format!("ec.slab/attach: unsupported version {}", version));
    }
    let col_count = u32::from_le_bytes(bytes[12..16].try_into().unwrap()) as usize;
    let row_count = u64::from_le_bytes(bytes[16..24].try_into().unwrap()) as usize;
    let alive_offset = u64::from_le_bytes(bytes[24..32].try_into().unwrap()) as usize;

    let mut cols = HashMap::with_capacity(col_count);
    for i in 0..col_count {
        let base = 32 + i * 32;
        if base + 32 > len {
            unsafe {
                munmap(ptr, len);
            }
            return Err("ec.slab/attach: truncated directory".into());
        }
        let name_hash = u64::from_le_bytes(bytes[base..base + 8].try_into().unwrap());
        let kind = u32::from_le_bytes(bytes[base + 8..base + 12].try_into().unwrap());
        let elem_size = u32::from_le_bytes(bytes[base + 12..base + 16].try_into().unwrap());
        let data_offset = u64::from_le_bytes(bytes[base + 16..base + 24].try_into().unwrap()) as usize;
        let byte_len = u64::from_le_bytes(bytes[base + 24..base + 32].try_into().unwrap()) as usize;
        if data_offset + byte_len > len {
            unsafe {
                munmap(ptr, len);
            }
            return Err("ec.slab/attach: truncated column payload".into());
        }
        cols.insert(
            name_hash,
            SlabColMeta {
                name_hash,
                kind,
                elem_size,
                data_offset,
                byte_len,
            },
        );
    }

    Ok(AttachedSlab {
        ptr: ptr as *const u8,
        len,
        row_count,
        alive_offset,
        cols,
    })
}

static SLABS: OnceLock<Mutex<Vec<Arc<AttachedSlab>>>> = OnceLock::new();

pub fn register_slab(slab: AttachedSlab) -> u64 {
    let reg = SLABS.get_or_init(|| Mutex::new(Vec::new()));
    let mut g = reg.lock().unwrap();
    let id = g.len() as u64;
    g.push(Arc::new(slab));
    id
}

pub fn get_slab(id: u64) -> Option<Arc<AttachedSlab>> {
    let reg = SLABS.get_or_init(|| Mutex::new(Vec::new()));
    reg.lock().unwrap().get(id as usize).cloned()
}

// ============================================================================
// Frontier 4.5: Live-Writable `/dev/shm` Lock-Free Shared-Memory Δ-Ring (`ECDRNG01`)
// ============================================================================
// Header (64 bytes, cache-line aligned):
//   [0..8]   magic = b"ECDRNG01"
//   [8..12]  version = 1 (u32)
//   [12..16] capacity (u32, power of 2)
//   [16..24] write_seq (AtomicU64: Release on publish, Acquire on poll)
// Slots (capacity * 32 bytes starting at offset 64):
//   [0..8]   eid: i64
//   [8..16]  attr_hash: u64 (FNV-1a 64-bit)
//   [16..24] val_i64: i64 (raw i64 or FNV-1a 64-bit atom hash)
//   [24..32] flags: u64 (bit 0 = added?, bit 1 = val_is_atom_hash?)

use crate::mem::PROT_WRITE;
use std::fs::OpenOptions;
use std::sync::atomic::{AtomicU64, Ordering};

const RING_MAGIC: &[u8; 8] = b"ECDRNG01";
const RING_HEADER_LEN: usize = 64;
const RING_SLOT_LEN: usize = 32;

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct RingSlot {
    pub eid: i64,
    pub attr_hash: u64,
    pub val_i64: i64,
    pub flags: u64,
}

pub struct SharedDeltaRing {
    ptr: *mut u8,
    len: usize,
    pub capacity: usize,
    pub writable: bool,
}

unsafe impl Send for SharedDeltaRing {}
unsafe impl Sync for SharedDeltaRing {}

impl Drop for SharedDeltaRing {
    fn drop(&mut self) {
        if !self.ptr.is_null() && self.len > 0 {
            unsafe {
                munmap(self.ptr as *mut c_void, self.len);
            }
        }
    }
}

impl SharedDeltaRing {
    #[inline]
    fn seq_atomic(&self) -> &AtomicU64 {
        unsafe { &*(self.ptr.add(16) as *const AtomicU64) }
    }

    #[inline]
    fn slot_ptr(&self, idx: usize) -> *mut RingSlot {
        let off = RING_HEADER_LEN + (idx & (self.capacity - 1)) * RING_SLOT_LEN;
        unsafe { self.ptr.add(off) as *mut RingSlot }
    }

    pub fn publish(&self, deltas: &[(i64, AtomId, Value, bool)]) -> Result<u64, String> {
        if !self.writable {
            return Err("ec.slab/ring-publish!: ring is read-only".into());
        }
        let mut seq = self.seq_atomic().load(Ordering::Relaxed);
        for (eid, attr, val, added) in deltas {
            let attr_hash = atom_hash64(*attr);
            let (val_i64, is_atom) = if let Some(a) = val.as_atom() {
                (atom_hash64(a) as i64, true)
            } else if let Some(b) = val.as_bool() {
                (if b { 1 } else { 0 }, false)
            } else {
                (val.as_int().unwrap_or(0), false)
            };
            let flags = (if *added { 1u64 } else { 0u64 }) | (if is_atom { 2u64 } else { 0u64 });
            let slot = RingSlot {
                eid: *eid,
                attr_hash,
                val_i64,
                flags,
            };
            unsafe {
                std::ptr::write_volatile(self.slot_ptr(seq as usize), slot);
            }
            seq = seq.wrapping_add(1);
        }
        self.seq_atomic().store(seq, Ordering::Release);
        Ok(seq)
    }

    pub fn poll(&self, cursor: u64) -> (u64, Vec<RingSlot>) {
        let latest = self.seq_atomic().load(Ordering::Acquire);
        if latest <= cursor {
            return (latest, Vec::new());
        }
        let count = (latest - cursor).min(self.capacity as u64) as usize;
        let start = latest - count as u64;
        let mut out = Vec::with_capacity(count);
        for s in start..latest {
            let slot = unsafe { std::ptr::read_volatile(self.slot_ptr(s as usize)) };
            out.push(slot);
        }
        (latest, out)
    }
}

pub fn ring_create(path: &str, requested_cap: usize) -> Result<SharedDeltaRing, String> {
    let cap = requested_cap.max(16).next_power_of_two();
    let total_len = RING_HEADER_LEN + cap * RING_SLOT_LEN;
    let f = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(true)
        .open(path)
        .map_err(|e| format!("ec.slab/ring-create open: {}", e))?;
    f.set_len(total_len as u64)
        .map_err(|e| format!("ec.slab/ring-create set_len: {}", e))?;
    let ptr = unsafe {
        mmap(
            std::ptr::null_mut(),
            total_len,
            PROT_READ | PROT_WRITE,
            MAP_SHARED,
            f.as_raw_fd(),
            0,
        )
    };
    if ptr == MAP_FAILED {
        return Err("ec.slab/ring-create: mmap failed".into());
    }
    let bytes = unsafe { std::slice::from_raw_parts_mut(ptr as *mut u8, total_len) };
    bytes[0..8].copy_from_slice(RING_MAGIC);
    bytes[8..12].copy_from_slice(&1u32.to_le_bytes());
    bytes[12..16].copy_from_slice(&(cap as u32).to_le_bytes());
    bytes[16..24].copy_from_slice(&0u64.to_le_bytes());
    Ok(SharedDeltaRing {
        ptr: ptr as *mut u8,
        len: total_len,
        capacity: cap,
        writable: true,
    })
}

pub fn ring_attach(path: &str) -> Result<SharedDeltaRing, String> {
    let f = File::open(path).map_err(|e| format!("ec.slab/ring-attach open: {}", e))?;
    let len = f
        .metadata()
        .map_err(|e| format!("ec.slab/ring-attach meta: {}", e))?
        .len() as usize;
    if len < RING_HEADER_LEN {
        return Err("ec.slab/ring-attach: file too small".into());
    }
    let ptr = unsafe {
        mmap(
            std::ptr::null_mut(),
            len,
            PROT_READ,
            MAP_SHARED,
            f.as_raw_fd(),
            0,
        )
    };
    if ptr == MAP_FAILED {
        return Err("ec.slab/ring-attach: mmap failed".into());
    }
    let bytes = unsafe { std::slice::from_raw_parts(ptr as *const u8, len) };
    if &bytes[0..8] != RING_MAGIC {
        unsafe {
            munmap(ptr, len);
        }
        return Err("ec.slab/ring-attach: invalid magic".into());
    }
    let cap = u32::from_le_bytes(bytes[12..16].try_into().unwrap()) as usize;
    if cap == 0 || !cap.is_power_of_two() || RING_HEADER_LEN + cap * RING_SLOT_LEN > len {
        unsafe {
            munmap(ptr, len);
        }
        return Err("ec.slab/ring-attach: invalid capacity".into());
    }
    Ok(SharedDeltaRing {
        ptr: ptr as *mut u8,
        len,
        capacity: cap,
        writable: false,
    })
}

static DELTA_RINGS: OnceLock<Mutex<Vec<Arc<SharedDeltaRing>>>> = OnceLock::new();

pub fn register_ring(r: SharedDeltaRing) -> u64 {
    let reg = DELTA_RINGS.get_or_init(|| Mutex::new(Vec::new()));
    let mut g = reg.lock().unwrap();
    let id = g.len() as u64;
    g.push(Arc::new(r));
    id
}

pub fn get_ring(id: u64) -> Option<Arc<SharedDeltaRing>> {
    let reg = DELTA_RINGS.get_or_init(|| Mutex::new(Vec::new()));
    reg.lock().unwrap().get(id as usize).cloned()
}
