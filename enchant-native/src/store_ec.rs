//! Phase 3 / Wave 8 — Enchant-Native Demand-Paged `mmap` SSTable + WAL KV Store (`ec.store/*`).
//!
//! Zero external crates. Provides crash-safe, ACID-batched, lexicographically
//! sorted persistent storage with:
//!   - Tier 0: Demand-paged read-only `mmap` SSTable (`ec.snap`) + 64-entry sparse
//!     block offset index (`ec.idx`, ~1.08 MB for 8.7M keys -> 30x lower RSS!)
//!   - Tier 1: Hot delta `BTreeMap<Vec<u8>, Option<Vec<u8>>>` for WAL mutations
//!     since last checkpoint (`Some(v)` = put, `None` = tombstone)
//!   - Append-only CRC-32 verified Write-Ahead Log (`ec.wal`) with clean torn-tail recovery
//!   - Atomic multi-op batch commits (`commit!`) with `sync_data()` and `cas!`
//!   - Streaming 2-way merge forward AND reverse `range`, `prefix`, `count-range`,
//!     and single-pass streaming `checkpoint!` (`ec.snap.tmp` + `ec.idx.tmp` + fsync + rename)
//!
//! 100% wire-compatible with all existing `ec.snap` & `ec.wal` stores on disk.

use crate::host_ec::{value_bytes, value_to_string_loose};
use crate::value::Value;
use std::collections::{BTreeMap, HashMap};
use std::fs::{self, File, OpenOptions};
use std::io::{BufWriter, Seek, SeekFrom, Write};
use std::ops::Bound;
use std::os::fd::AsRawFd;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock, RwLock};

const WAL_MAGIC: [u8; 4] = *b"ECWL";
const SNAP_MAGIC: [u8; 4] = *b"ECSN";
const IDX_MAGIC: [u8; 4] = *b"ECIX";
const BLOCK_STRIDE: usize = 64;
const OP_PUT: u8 = 1;
const OP_DEL: u8 = 2;
const OP_BATCH: u8 = 3;

const PROT_READ: std::ffi::c_int = 1;
const MAP_PRIVATE: std::ffi::c_int = 2;
const MADV_DONTNEED: std::ffi::c_int = 4;

unsafe extern "C" {
    fn mmap(
        addr: *mut std::ffi::c_void,
        length: usize,
        prot: std::ffi::c_int,
        flags: std::ffi::c_int,
        fd: std::ffi::c_int,
        offset: i64,
    ) -> *mut std::ffi::c_void;
    fn munmap(addr: *mut std::ffi::c_void, length: usize) -> std::ffi::c_int;
    fn madvise(addr: *mut std::ffi::c_void, length: usize, advice: std::ffi::c_int) -> std::ffi::c_int;
}

// ============================================================================
// Pure-Rust IEEE CRC-32 (0 external crates, table-accelerated)
// ============================================================================

fn crc32_table() -> &'static [u32; 256] {
    static TBL: OnceLock<[u32; 256]> = OnceLock::new();
    TBL.get_or_init(|| {
        let mut t = [0u32; 256];
        for i in 0..256 {
            let mut c = i as u32;
            for _ in 0..8 {
                let mask = (c & 1).wrapping_neg();
                c = (c >> 1) ^ (0xEDB8_8320 & mask);
            }
            t[i] = c;
        }
        t
    })
}

struct Crc32(u32);

impl Crc32 {
    fn new() -> Self {
        Self(0xFFFF_FFFF)
    }
    #[inline]
    fn update(&mut self, data: &[u8]) {
        let tbl = crc32_table();
        let mut crc = self.0;
        for &b in data {
            crc = (crc >> 8) ^ tbl[((crc ^ (b as u32)) & 0xFF) as usize];
        }
        self.0 = crc;
    }
    fn finalize(self) -> u32 {
        !self.0
    }
}

fn crc32(data: &[u8]) -> u32 {
    let mut h = Crc32::new();
    h.update(data);
    h.finalize()
}

// ============================================================================
// Tier 0: Demand-Paged Read-Only `mmap` Snapshot (`ec.snap` + `ec.idx`)
// ============================================================================

pub struct MmapSnap {
    ptr: *const u8,
    len: usize,
    body_end: usize,
    count: usize,
    block_offsets: Vec<u64>,
    _file: File,
}

unsafe impl Send for MmapSnap {}
unsafe impl Sync for MmapSnap {}

impl Drop for MmapSnap {
    fn drop(&mut self) {
        if !self.ptr.is_null() && self.len > 0 {
            unsafe {
                munmap(self.ptr as *mut std::ffi::c_void, self.len);
            }
        }
    }
}

impl MmapSnap {
    #[inline]
    fn bytes(&self) -> &[u8] {
        unsafe { std::slice::from_raw_parts(self.ptr, self.len) }
    }

    #[inline]
    fn entry_at(&self, off: usize) -> Option<(&[u8], &[u8], usize)> {
        if off + 8 > self.body_end {
            return None;
        }
        let b = self.bytes();
        let klen = u32::from_le_bytes([b[off], b[off + 1], b[off + 2], b[off + 3]]) as usize;
        let vlen = u32::from_le_bytes([b[off + 4], b[off + 5], b[off + 6], b[off + 7]]) as usize;
        let start = off + 8;
        let end = start + klen + vlen;
        if end > self.body_end {
            return None;
        }
        Some((&b[start..start + klen], &b[start + klen..end], end))
    }

    #[inline]
    fn key_at(&self, off: usize) -> Option<&[u8]> {
        if off + 8 > self.body_end {
            return None;
        }
        let b = self.bytes();
        let klen = u32::from_le_bytes([b[off], b[off + 1], b[off + 2], b[off + 3]]) as usize;
        let start = off + 8;
        if start + klen > self.body_end {
            return None;
        }
        Some(&b[start..start + klen])
    }

    fn write_idx(idx_path: &Path, snap_len: usize, snap_crc: u32, count: usize, offsets: &[u64]) -> Result<(), String> {
        let tmp = idx_path.with_extension("idx.tmp");
        {
            let f = File::create(&tmp).map_err(|e| format!("ec.store write idx: {}", e))?;
            let mut w = BufWriter::with_capacity(64 * 1024, f);
            w.write_all(&IDX_MAGIC).map_err(|e| e.to_string())?;
            w.write_all(&(snap_len as u64).to_le_bytes()).map_err(|e| e.to_string())?;
            w.write_all(&snap_crc.to_le_bytes()).map_err(|e| e.to_string())?;
            w.write_all(&(count as u64).to_le_bytes()).map_err(|e| e.to_string())?;
            w.write_all(&(BLOCK_STRIDE as u32).to_le_bytes()).map_err(|e| e.to_string())?;
            w.write_all(&(offsets.len() as u64).to_le_bytes()).map_err(|e| e.to_string())?;
            for &o in offsets {
                w.write_all(&o.to_le_bytes()).map_err(|e| e.to_string())?;
            }
            w.flush().map_err(|e| e.to_string())?;
            let f = w.into_inner().map_err(|e| e.to_string())?;
            let _ = f.sync_all();
        }
        fs::rename(&tmp, idx_path).map_err(|e| e.to_string())
    }

    fn try_load_idx(idx_path: &Path, expected_len: usize, expected_crc: u32, expected_count: usize) -> Option<Vec<u64>> {
        let raw = fs::read(idx_path).ok()?;
        if raw.len() < 36 || raw[0..4] != IDX_MAGIC {
            return None;
        }
        let slen = u64::from_le_bytes(raw[4..12].try_into().ok()?) as usize;
        let scrc = u32::from_le_bytes(raw[12..16].try_into().ok()?);
        let cnt = u64::from_le_bytes(raw[16..24].try_into().ok()?) as usize;
        let stride = u32::from_le_bytes(raw[24..28].try_into().ok()?) as usize;
        let nblocks = u64::from_le_bytes(raw[28..36].try_into().ok()?) as usize;
        if slen != expected_len || scrc != expected_crc || cnt != expected_count || stride != BLOCK_STRIDE {
            return None;
        }
        if raw.len() != 36 + nblocks * 8 {
            return None;
        }
        let mut offsets = Vec::with_capacity(nblocks);
        for i in 0..nblocks {
            let p = 36 + i * 8;
            offsets.push(u64::from_le_bytes(raw[p..p + 8].try_into().ok()?));
        }
        Some(offsets)
    }

    fn open(snap_path: &Path, idx_path: &Path) -> Result<Self, String> {
        let f = File::open(snap_path).map_err(|e| format!("ec.store open snap: {}", e))?;
        let len = f.metadata().map_err(|e| e.to_string())?.len() as usize;
        if len < 12 {
            return Err("corrupt snapshot header".into());
        }
        let ptr = unsafe {
            mmap(
                std::ptr::null_mut(),
                len,
                PROT_READ,
                MAP_PRIVATE,
                f.as_raw_fd(),
                0,
            )
        };
        if ptr == (-1isize as *mut std::ffi::c_void) {
            return Err("ec.store mmap failed".into());
        }
        let bytes = unsafe { std::slice::from_raw_parts(ptr as *const u8, len) };
        if bytes[0..4] != SNAP_MAGIC {
            unsafe { munmap(ptr, len); }
            return Err("corrupt snapshot header".into());
        }
        let count = u32::from_le_bytes([bytes[4], bytes[5], bytes[6], bytes[7]]) as usize;
        let body_end = len - 4;
        let snap_crc = u32::from_le_bytes([
            bytes[body_end],
            bytes[body_end + 1],
            bytes[body_end + 2],
            bytes[body_end + 3],
        ]);

        let block_offsets = if let Some(cached) = Self::try_load_idx(idx_path, len, snap_crc, count) {
            cached
        } else {
            // Verify snapshot CRC + build sparse 64-entry offset table once, then release cold pages.
            if crc32(&bytes[..body_end]) != snap_crc {
                unsafe { munmap(ptr, len); }
                return Err("snapshot CRC mismatch".into());
            }
            let mut offsets = Vec::with_capacity((count / BLOCK_STRIDE) + 1);
            let mut pos = 8usize;
            for i in 0..count {
                if i % BLOCK_STRIDE == 0 {
                    offsets.push(pos as u64);
                }
                if pos + 8 > body_end {
                    unsafe { munmap(ptr, len); }
                    return Err("truncated snapshot entry".into());
                }
                let klen = u32::from_le_bytes([bytes[pos], bytes[pos + 1], bytes[pos + 2], bytes[pos + 3]]) as usize;
                let vlen = u32::from_le_bytes([bytes[pos + 4], bytes[pos + 5], bytes[pos + 6], bytes[pos + 7]]) as usize;
                pos += 8 + klen + vlen;
                if pos > body_end {
                    unsafe { munmap(ptr, len); }
                    return Err("truncated snapshot payload".into());
                }
            }
            let _ = Self::write_idx(idx_path, len, snap_crc, count, &offsets);
            unsafe { madvise(ptr, len, MADV_DONTNEED); }
            offsets
        };

        Ok(Self {
            ptr: ptr as *const u8,
            len,
            body_end,
            count,
            block_offsets,
            _file: f,
        })
    }

    fn get(&self, key: &[u8]) -> Option<&[u8]> {
        if self.count == 0 || self.block_offsets.is_empty() {
            return None;
        }
        // Binary search block_offsets for last block whose first key <= key
        let mut lo = 0usize;
        let mut hi = self.block_offsets.len();
        while lo < hi {
            let mid = lo + (hi - lo) / 2;
            let k = self.key_at(self.block_offsets[mid] as usize)?;
            if k <= key {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        if lo == 0 {
            return None;
        }
        let blk = lo - 1;
        let mut off = self.block_offsets[blk] as usize;
        let end_off = if blk + 1 < self.block_offsets.len() {
            self.block_offsets[blk + 1] as usize
        } else {
            self.body_end
        };
        while off < end_off {
            let (k, v, next) = self.entry_at(off)?;
            match k.cmp(key) {
                std::cmp::Ordering::Equal => return Some(v),
                std::cmp::Ordering::Greater => return None,
                std::cmp::Ordering::Less => off = next,
            }
        }
        None
    }

    /// Byte offset of first entry with key >= target (or > target if exclusive), or body_end.
    fn seek_lower(&self, target: &[u8], exclusive: bool) -> usize {
        if self.count == 0 || self.block_offsets.is_empty() {
            return self.body_end;
        }
        let mut lo = 0usize;
        let mut hi = self.block_offsets.len();
        while lo < hi {
            let mid = lo + (hi - lo) / 2;
            let Some(k) = self.key_at(self.block_offsets[mid] as usize) else {
                return self.body_end;
            };
            let below = if exclusive { k <= target } else { k < target };
            if below {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        let blk = lo.saturating_sub(1);
        let mut off = self.block_offsets[blk] as usize;
        while off < self.body_end {
            let Some((k, _, next)) = self.entry_at(off) else {
                return self.body_end;
            };
            let ok = if exclusive { k > target } else { k >= target };
            if ok {
                return off;
            }
            off = next;
        }
        self.body_end
    }

    /// Find the block index and entry index within that block for reverse iteration start.
    fn upper_block_index(&self, target: &[u8]) -> usize {
        if self.block_offsets.is_empty() {
            return 0;
        }
        let mut lo = 0usize;
        let mut hi = self.block_offsets.len();
        while lo < hi {
            let mid = lo + (hi - lo) / 2;
            let Some(k) = self.key_at(self.block_offsets[mid] as usize) else {
                break;
            };
            if k <= target {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        lo.saturating_sub(1)
    }

    fn read_block<'a>(&'a self, blk: usize, out: &mut Vec<(&'a [u8], &'a [u8])>) {
        out.clear();
        if blk >= self.block_offsets.len() {
            return;
        }
        let mut off = self.block_offsets[blk] as usize;
        let end_off = if blk + 1 < self.block_offsets.len() {
            self.block_offsets[blk + 1] as usize
        } else {
            self.body_end
        };
        while off < end_off {
            if let Some((k, v, next)) = self.entry_at(off) {
                out.push((k, v));
                off = next;
            } else {
                break;
            }
        }
    }
}

// ============================================================================
// Store Handle & 2-Tier Persistence Engine (MmapSnap + Delta BTreeMap + WAL)
// ============================================================================

struct StoreState {
    snap: Option<Arc<MmapSnap>>,
    delta: BTreeMap<Vec<u8>, Option<Vec<u8>>>,
}

impl StoreState {
    fn get<'a>(&'a self, key: &[u8]) -> Option<&'a [u8]> {
        if let Some(opt) = self.delta.get(key) {
            return opt.as_deref();
        }
        self.snap.as_ref().and_then(|s| s.get(key))
    }

    fn live_len(&self) -> usize {
        let base = self.snap.as_ref().map(|s| s.count).unwrap_or(0) as isize;
        let mut adj: isize = 0;
        for (k, opt) in &self.delta {
            let in_snap = self.snap.as_ref().and_then(|s| s.get(k)).is_some();
            match (in_snap, opt.is_some()) {
                (false, true) => adj += 1,
                (true, false) => adj -= 1,
                _ => {}
            }
        }
        (base + adj).max(0) as usize
    }

    fn visit_forward<F>(&self, lo: Bound<&[u8]>, hi: Bound<&[u8]>, mut f: F) -> Result<(), String>
    where
        F: FnMut(&[u8], &[u8]) -> Result<bool, String>,
    {
        let mut snap_off = match (&self.snap, lo) {
            (Some(s), Bound::Unbounded) => if s.count > 0 { 8 } else { s.body_end },
            (Some(s), Bound::Included(b)) => s.seek_lower(b, false),
            (Some(s), Bound::Excluded(b)) => s.seek_lower(b, true),
            (None, _) => 0,
        };
        let snap_end = self.snap.as_ref().map(|s| s.body_end).unwrap_or(0);

        let d_lo = match lo {
            Bound::Included(b) => Bound::Included(b.to_vec()),
            Bound::Excluded(b) => Bound::Excluded(b.to_vec()),
            Bound::Unbounded => Bound::Unbounded,
        };
        let d_hi = match hi {
            Bound::Included(b) => Bound::Included(b.to_vec()),
            Bound::Excluded(b) => Bound::Excluded(b.to_vec()),
            Bound::Unbounded => Bound::Unbounded,
        };
        let mut diter = self.delta.range((d_lo, d_hi)).peekable();
        let in_hi = |k: &[u8]| -> bool {
            match hi {
                Bound::Unbounded => true,
                Bound::Included(b) => k <= b,
                Bound::Excluded(b) => k < b,
            }
        };
        loop {
            let snap_cur = if let Some(ref s) = self.snap {
                if snap_off < snap_end {
                    match s.entry_at(snap_off) {
                        Some((sk, sv, next)) if in_hi(sk) => Some((sk, sv, next)),
                        _ => {
                            snap_off = snap_end;
                            None
                        }
                    }
                } else {
                    None
                }
            } else {
                None
            };
            let delta_cur = diter.peek().copied();

            match (snap_cur, delta_cur) {
                (None, None) => break,
                (Some((sk, sv, next)), None) => {
                    snap_off = next;
                    if !f(sk, sv)? {
                        break;
                    }
                }
                (None, Some((dk, dv))) => {
                    diter.next();
                    if let Some(val) = dv {
                        if !f(dk.as_slice(), val.as_slice())? {
                            break;
                        }
                    }
                }
                (Some((sk, sv, next)), Some((dk, dv))) => {
                    match sk.cmp(dk.as_slice()) {
                        std::cmp::Ordering::Less => {
                            snap_off = next;
                            if !f(sk, sv)? {
                                break;
                            }
                        }
                        std::cmp::Ordering::Equal => {
                            snap_off = next;
                            diter.next();
                            if let Some(val) = dv {
                                if !f(dk.as_slice(), val.as_slice())? {
                                    break;
                                }
                            }
                        }
                        std::cmp::Ordering::Greater => {
                            diter.next();
                            if let Some(val) = dv {
                                if !f(dk.as_slice(), val.as_slice())? {
                                    break;
                                }
                            }
                        }
                    }
                }
            }
        }
        Ok(())
    }

    fn visit_reverse<F>(&self, lo: Bound<&[u8]>, hi: Bound<&[u8]>, mut f: F) -> Result<(), String>
    where
        F: FnMut(&[u8], &[u8]) -> Result<bool, String>,
    {
        let in_lo = |k: &[u8]| -> bool {
            match lo {
                Bound::Unbounded => true,
                Bound::Included(b) => k >= b,
                Bound::Excluded(b) => k > b,
            }
        };
        let mut blk_buf: Vec<(&[u8], &[u8])> = Vec::with_capacity(BLOCK_STRIDE);
        let mut cur_blk: Option<usize> = match (&self.snap, hi) {
            (Some(s), Bound::Unbounded) if !s.block_offsets.is_empty() => Some(s.block_offsets.len() - 1),
            (Some(s), Bound::Included(b)) if !s.block_offsets.is_empty() => Some(s.upper_block_index(b)),
            (Some(s), Bound::Excluded(b)) if !s.block_offsets.is_empty() => Some(s.upper_block_index(b)),
            _ => None,
        };
        let mut blk_pos: usize = 0;

        fn load_next_blk<'a>(
            snap: Option<&'a MmapSnap>,
            hi: Bound<&[u8]>,
            cur_blk: &mut Option<usize>,
            blk_buf: &mut Vec<(&'a [u8], &'a [u8])>,
            blk_pos: &mut usize,
        ) {
            blk_buf.clear();
            *blk_pos = 0;
            if let (Some(s), Some(b)) = (snap, *cur_blk) {
                s.read_block(b, blk_buf);
                while let Some(&(k, _)) = blk_buf.last() {
                    let ok = match hi {
                        Bound::Unbounded => true,
                        Bound::Included(ub) => k <= ub,
                        Bound::Excluded(ub) => k < ub,
                    };
                    if !ok {
                        blk_buf.pop();
                    } else {
                        break;
                    }
                }
                *blk_pos = blk_buf.len();
                *cur_blk = if b > 0 { Some(b - 1) } else { None };
            }
        }

        // Prime first block with at least one entry in hi-bound
        while blk_pos == 0 && cur_blk.is_some() {
            load_next_blk(self.snap.as_deref(), hi, &mut cur_blk, &mut blk_buf, &mut blk_pos);
        }

        let d_lo = match lo {
            Bound::Included(b) => Bound::Included(b.to_vec()),
            Bound::Excluded(b) => Bound::Excluded(b.to_vec()),
            Bound::Unbounded => Bound::Unbounded,
        };
        let d_hi = match hi {
            Bound::Included(b) => Bound::Included(b.to_vec()),
            Bound::Excluded(b) => Bound::Excluded(b.to_vec()),
            Bound::Unbounded => Bound::Unbounded,
        };
        let mut diter = self.delta.range((d_lo, d_hi)).rev().peekable();

        loop {
            while blk_pos == 0 && cur_blk.is_some() {
                load_next_blk(self.snap.as_deref(), hi, &mut cur_blk, &mut blk_buf, &mut blk_pos);
            }
            let snap_cur = if blk_pos > 0 {
                let (sk, sv) = blk_buf[blk_pos - 1];
                if in_lo(sk) {
                    Some((sk, sv))
                } else {
                    blk_pos = 0;
                    cur_blk = None;
                    None
                }
            } else {
                None
            };
            let delta_cur = diter.peek().copied();

            match (snap_cur, delta_cur) {
                (None, None) => break,
                (Some((sk, sv)), None) => {
                    blk_pos -= 1;
                    if !f(sk, sv)? {
                        break;
                    }
                }
                (None, Some((dk, dv))) => {
                    diter.next();
                    if let Some(val) = dv {
                        if !f(dk.as_slice(), val.as_slice())? {
                            break;
                        }
                    }
                }
                (Some((sk, sv)), Some((dk, dv))) => {
                    match sk.cmp(dk.as_slice()) {
                        std::cmp::Ordering::Greater => {
                            blk_pos -= 1;
                            if !f(sk, sv)? {
                                break;
                            }
                        }
                        std::cmp::Ordering::Equal => {
                            blk_pos -= 1;
                            diter.next();
                            if let Some(val) = dv {
                                if !f(dk.as_slice(), val.as_slice())? {
                                    break;
                                }
                            }
                        }
                        std::cmp::Ordering::Less => {
                            diter.next();
                            if let Some(val) = dv {
                                if !f(dk.as_slice(), val.as_slice())? {
                                    break;
                                }
                            }
                        }
                    }
                }
            }
        }
        Ok(())
    }
}

pub struct EcStore {
    pub dir: PathBuf,
    pub wal_path: PathBuf,
    pub snap_path: PathBuf,
    pub idx_path: PathBuf,
    state: RwLock<StoreState>,
    pub wal: Mutex<File>,
    pub wal_records: AtomicU64,
    pub wal_bytes: AtomicU64,
}

impl EcStore {
    pub fn open(dir: &Path) -> Result<Self, String> {
        fs::create_dir_all(dir).map_err(|e| format!("ec.store/open({}): {}", dir.display(), e))?;
        let snap_path = dir.join("ec.snap");
        let idx_path = dir.join("ec.idx");
        let wal_path = dir.join("ec.wal");

        // 1. Memory-map atomic snapshot if present (demand-paged, ~1 MB sparse index for 8.7M keys!)
        let snap = if snap_path.is_file() {
            Some(Arc::new(MmapSnap::open(&snap_path, &idx_path)?))
        } else {
            None
        };

        // 2. Replay CRC-verified WAL records into delta BTreeMap
        let mut delta: BTreeMap<Vec<u8>, Option<Vec<u8>>> = BTreeMap::new();
        let (replayed, valid_bytes) = if wal_path.is_file() {
            Self::replay_wal(&wal_path, &mut delta)?
        } else {
            (0, 0)
        };

        let mut wal_file = OpenOptions::new()
            .create(true)
            .read(true)
            .write(true)
            .open(&wal_path)
            .map_err(|e| format!("ec.store/open wal: {}", e))?;
        let file_len = wal_file.metadata().map(|m| m.len()).unwrap_or(0);
        if file_len > valid_bytes {
            wal_file
                .set_len(valid_bytes)
                .map_err(|e| format!("ec.store/truncate torn tail: {}", e))?;
        }
        wal_file
            .seek(SeekFrom::End(0))
            .map_err(|e| format!("ec.store/seek wal: {}", e))?;

        Ok(Self {
            dir: dir.to_path_buf(),
            wal_path,
            snap_path,
            idx_path,
            state: RwLock::new(StoreState { snap, delta }),
            wal: Mutex::new(wal_file),
            wal_records: AtomicU64::new(replayed),
            wal_bytes: AtomicU64::new(valid_bytes),
        })
    }

    fn replay_wal(path: &Path, delta: &mut BTreeMap<Vec<u8>, Option<Vec<u8>>>) -> Result<(u64, u64), String> {
        let raw = fs::read(path).map_err(|e| e.to_string())?;
        let mut pos = 0usize;
        let mut count = 0u64;
        while pos + 9 <= raw.len() {
            if raw[pos..pos + 4] != WAL_MAGIC {
                break;
            }
            let op = raw[pos + 4];
            let payload_len =
                u32::from_le_bytes([raw[pos + 5], raw[pos + 6], raw[pos + 7], raw[pos + 8]]) as usize;
            let rec_end = pos + 9 + payload_len + 4;
            if rec_end > raw.len() {
                break;
            }
            let rec_crc = u32::from_le_bytes([
                raw[rec_end - 4],
                raw[rec_end - 3],
                raw[rec_end - 2],
                raw[rec_end - 1],
            ]);
            if crc32(&raw[pos..rec_end - 4]) != rec_crc {
                break;
            }
            let payload = &raw[pos + 9..pos + 9 + payload_len];
            match op {
                OP_PUT => {
                    if payload.len() >= 4 {
                        let klen = u32::from_le_bytes([payload[0], payload[1], payload[2], payload[3]]) as usize;
                        if 4 + klen <= payload.len() {
                            let k = payload[4..4 + klen].to_vec();
                            let v = payload[4 + klen..].to_vec();
                            delta.insert(k, Some(v));
                        }
                    }
                }
                OP_DEL => {
                    delta.insert(payload.to_vec(), None);
                }
                OP_BATCH => {
                    Self::apply_batch_payload(payload, delta);
                }
                _ => break,
            }
            pos = rec_end;
            count += 1;
        }
        Ok((count, pos as u64))
    }

    fn apply_batch_payload(payload: &[u8], delta: &mut BTreeMap<Vec<u8>, Option<Vec<u8>>>) {
        if payload.len() < 4 {
            return;
        }
        let n = u32::from_le_bytes([payload[0], payload[1], payload[2], payload[3]]) as usize;
        let mut p = 4usize;
        for _ in 0..n {
            if p + 9 > payload.len() {
                break;
            }
            let kind = payload[p];
            let klen = u32::from_le_bytes([payload[p + 1], payload[p + 2], payload[p + 3], payload[p + 4]]) as usize;
            let vlen = u32::from_le_bytes([payload[p + 5], payload[p + 6], payload[p + 7], payload[p + 8]]) as usize;
            p += 9;
            if p + klen + vlen > payload.len() {
                break;
            }
            let k = payload[p..p + klen].to_vec();
            let v = payload[p + klen..p + klen + vlen].to_vec();
            p += klen + vlen;
            if kind == OP_PUT {
                delta.insert(k, Some(v));
            } else if kind == OP_DEL {
                delta.insert(k, None);
            }
        }
    }

    fn append_wal(&self, op: u8, payload: &[u8], sync: bool) -> Result<(), String> {
        let mut frame = Vec::with_capacity(9 + payload.len() + 4);
        frame.extend_from_slice(&WAL_MAGIC);
        frame.push(op);
        frame.extend_from_slice(&(payload.len() as u32).to_le_bytes());
        frame.extend_from_slice(payload);
        let c = crc32(&frame);
        frame.extend_from_slice(&c.to_le_bytes());

        let mut wf = self.wal.lock().unwrap();
        wf.write_all(&frame).map_err(|e| format!("ec.store wal write: {}", e))?;
        if sync {
            wf.sync_data().map_err(|e| format!("ec.store wal sync: {}", e))?;
        }
        self.wal_records.fetch_add(1, Ordering::Relaxed);
        self.wal_bytes.fetch_add(frame.len() as u64, Ordering::Relaxed);
        Ok(())
    }

    pub fn get(&self, key: &[u8]) -> Option<Vec<u8>> {
        self.state.read().unwrap().get(key).map(|v| v.to_vec())
    }

    pub fn len(&self) -> usize {
        self.state.read().unwrap().live_len()
    }

    pub fn put(&self, key: Vec<u8>, val: Vec<u8>, sync: bool) -> Result<(), String> {
        let mut payload = Vec::with_capacity(4 + key.len() + val.len());
        payload.extend_from_slice(&(key.len() as u32).to_le_bytes());
        payload.extend_from_slice(&key);
        payload.extend_from_slice(&val);
        self.append_wal(OP_PUT, &payload, sync)?;
        self.state.write().unwrap().delta.insert(key, Some(val));
        Ok(())
    }

    pub fn delete(&self, key: &[u8], sync: bool) -> Result<(), String> {
        self.append_wal(OP_DEL, key, sync)?;
        self.state.write().unwrap().delta.insert(key.to_vec(), None);
        Ok(())
    }

    pub fn cas(&self, key: Vec<u8>, expected: Option<&[u8]>, new_val: Vec<u8>) -> Result<bool, String> {
        let mut st = self.state.write().unwrap();
        let cur = st.get(&key);
        if cur != expected {
            return Ok(false);
        }
        let mut payload = Vec::with_capacity(4 + key.len() + new_val.len());
        payload.extend_from_slice(&(key.len() as u32).to_le_bytes());
        payload.extend_from_slice(&key);
        payload.extend_from_slice(&new_val);
        self.append_wal(OP_PUT, &payload, true)?;
        st.delta.insert(key, Some(new_val));
        Ok(true)
    }

    pub fn commit_batch(&self, ops: &[(bool, Vec<u8>, Vec<u8>)], sync: bool) -> Result<usize, String> {
        let mut payload = Vec::new();
        payload.extend_from_slice(&(ops.len() as u32).to_le_bytes());
        for (is_put, k, v) in ops {
            payload.push(if *is_put { OP_PUT } else { OP_DEL });
            payload.extend_from_slice(&(k.len() as u32).to_le_bytes());
            payload.extend_from_slice(&(if *is_put { v.len() } else { 0 } as u32).to_le_bytes());
            payload.extend_from_slice(k);
            if *is_put {
                payload.extend_from_slice(v);
            }
        }
        self.append_wal(OP_BATCH, &payload, sync)?;
        let mut st = self.state.write().unwrap();
        for (is_put, k, v) in ops {
            if *is_put {
                st.delta.insert(k.clone(), Some(v.clone()));
            } else {
                st.delta.insert(k.clone(), None);
            }
        }
        Ok(ops.len())
    }

    pub fn visit_range<F>(&self, lo: Bound<&[u8]>, hi: Bound<&[u8]>, reverse: bool, f: F) -> Result<(), String>
    where
        F: FnMut(&[u8], &[u8]) -> Result<bool, String>,
    {
        let st = self.state.read().unwrap();
        if reverse {
            st.visit_reverse(lo, hi, f)
        } else {
            st.visit_forward(lo, hi, f)
        }
    }

    pub fn scan_range(
        &self,
        lo: Option<&[u8]>,
        hi: Option<&[u8]>,
        limit: Option<usize>,
    ) -> Vec<(Vec<u8>, Vec<u8>)> {
        let start = match lo {
            Some(b) => Bound::Included(b),
            None => Bound::Unbounded,
        };
        let end = match hi {
            Some(b) => Bound::Excluded(b),
            None => Bound::Unbounded,
        };
        let mut out = Vec::new();
        let _ = self.visit_range(start, end, false, |k, v| {
            if let Some(n) = limit {
                if out.len() >= n {
                    return Ok(false);
                }
            }
            out.push((k.to_vec(), v.to_vec()));
            Ok(true)
        });
        out
    }

    pub fn scan_prefix(&self, prefix: &[u8], limit: Option<usize>) -> Vec<(Vec<u8>, Vec<u8>)> {
        let mut out = Vec::new();
        let _ = self.visit_range(Bound::Included(prefix), Bound::Unbounded, false, |k, v| {
            if !k.starts_with(prefix) {
                return Ok(false);
            }
            if let Some(n) = limit {
                if out.len() >= n {
                    return Ok(false);
                }
            }
            out.push((k.to_vec(), v.to_vec()));
            Ok(true)
        });
        out
    }

    pub fn count_range(&self, lo: Option<&[u8]>, hi: Option<&[u8]>, limit: Option<usize>) -> usize {
        let start = match lo {
            Some(b) => Bound::Included(b),
            None => Bound::Unbounded,
        };
        let end = match hi {
            Some(b) => Bound::Excluded(b),
            None => Bound::Unbounded,
        };
        let mut cnt = 0usize;
        let _ = self.visit_range(start, end, false, |_k, _v| {
            if let Some(n) = limit {
                if cnt >= n {
                    return Ok(false);
                }
            }
            cnt += 1;
            Ok(true)
        });
        cnt
    }

    pub fn sync(&self) -> Result<(), String> {
        self.wal
            .lock()
            .unwrap()
            .sync_data()
            .map_err(|e| format!("ec.store/sync: {}", e))
    }

    pub fn checkpoint(&self) -> Result<(usize, u64), String> {
        // Hold WAL lock during compaction so no concurrent writes are lost
        let mut wf = self.wal.lock().unwrap();
        let tmp_path = self.dir.join("ec.snap.tmp");

        let (total_count, total_bytes, snap_crc, offsets) = {
            let st = self.state.read().unwrap();
            let count = st.live_len();
            let f = File::create(&tmp_path).map_err(|e| e.to_string())?;
            let mut w = BufWriter::with_capacity(256 * 1024, f);
            let mut hasher = Crc32::new();
            let mut hdr = [0u8; 8];
            hdr[0..4].copy_from_slice(&SNAP_MAGIC);
            hdr[4..8].copy_from_slice(&(count as u32).to_le_bytes());
            w.write_all(&hdr).map_err(|e| e.to_string())?;
            hasher.update(&hdr);

            let mut off: u64 = 8;
            let mut idx: usize = 0;
            let mut offsets = Vec::with_capacity((count / BLOCK_STRIDE) + 1);
            st.visit_forward(Bound::Unbounded, Bound::Unbounded, |k, v| {
                if idx % BLOCK_STRIDE == 0 {
                    offsets.push(off);
                }
                let mut kh = [0u8; 8];
                kh[0..4].copy_from_slice(&(k.len() as u32).to_le_bytes());
                kh[4..8].copy_from_slice(&(v.len() as u32).to_le_bytes());
                w.write_all(&kh).map_err(|e| e.to_string())?;
                w.write_all(k).map_err(|e| e.to_string())?;
                w.write_all(v).map_err(|e| e.to_string())?;
                hasher.update(&kh);
                hasher.update(k);
                hasher.update(v);
                off += 8 + (k.len() + v.len()) as u64;
                idx += 1;
                Ok(true)
            })?;
            let crc = hasher.finalize();
            w.write_all(&crc.to_le_bytes()).map_err(|e| e.to_string())?;
            w.flush().map_err(|e| e.to_string())?;
            let f = w.into_inner().map_err(|e| e.to_string())?;
            f.sync_all().map_err(|e| e.to_string())?;
            (idx, off + 4, crc, offsets)
        };

        fs::rename(&tmp_path, &self.snap_path).map_err(|e| e.to_string())?;
        let _ = MmapSnap::write_idx(&self.idx_path, total_bytes as usize, snap_crc, total_count, &offsets);
        let new_snap = Arc::new(MmapSnap::open(&self.snap_path, &self.idx_path)?);
        {
            let mut st = self.state.write().unwrap();
            st.snap = Some(new_snap);
            st.delta.clear();
        }
        wf.set_len(0).map_err(|e| e.to_string())?;
        wf.seek(SeekFrom::Start(0)).map_err(|e| e.to_string())?;
        wf.sync_data().map_err(|e| e.to_string())?;
        self.wal_records.store(0, Ordering::Relaxed);
        self.wal_bytes.store(0, Ordering::Relaxed);
        Ok((total_count, total_bytes))
    }
}

// ============================================================================

struct StoreRegistry {
    next_id: AtomicU64,
    stores: RwLock<HashMap<u64, Arc<EcStore>>>,
}

impl StoreRegistry {
    fn new() -> Self {
        Self {
            next_id: AtomicU64::new(1),
            stores: RwLock::new(HashMap::new()),
        }
    }
}

static STORES: OnceLock<StoreRegistry> = OnceLock::new();
fn reg() -> &'static StoreRegistry {
    STORES.get_or_init(StoreRegistry::new)
}

fn bytes_to_value(b: Vec<u8>) -> Value {
    match String::from_utf8(b) {
        Ok(s) => Value::string(&s),
        Err(e) => Value::bytes(&e.into_bytes()),
    }
}

pub fn dispatch_ec_store(name: &str, args: &[Value]) -> Result<Option<Value>, String> {
    if !name.starts_with("ec.store/") && !name.starts_with("ec.datalog/") {
        return Ok(None);
    }
    let val = match name {
        "ec.store/open" => {
            let dir = value_to_string_loose(&args[0]);
            let dp = Path::new(&dir);
            let is_legacy_fjall = dp.is_dir()
                && (dp.join("version").is_file() || dp.join("partitions").is_dir())
                && !dp.join("ec.wal").exists()
                && !dp.join("ec.snap").exists();
            if is_legacy_fjall {
                return Err(format!(
                    "refusing to open legacy BEAM fjall store in place at `{}` (no ec.wal); migrate a snapshot first",
                    dir
                ));
            }
            let store = Arc::new(EcStore::open(dp)?);
            let id = reg().next_id.fetch_add(1, Ordering::Relaxed);
            reg().stores.write().unwrap().insert(id, store);
            Value::reference(id)
        }
        "ec.store/close" => {
            if let Some(id) = args[0].as_ref_id() {
                if let Some(s) = reg().stores.write().unwrap().remove(&id) {
                    let _ = s.sync();
                }
            }
            Value::keyword("ok")
        }
        "ec.store/get" => {
            let id = args[0].as_ref_id().ok_or("ec.store/get expects store handle")?;
            let store = reg()
                .stores
                .read()
                .unwrap()
                .get(&id)
                .cloned()
                .ok_or("unknown store handle")?;
            let k = value_bytes(&args[1]);
            match store.get(&k) {
                Some(v) => bytes_to_value(v),
                None => args.get(2).cloned().unwrap_or_else(Value::nil),
            }
        }
        "ec.store/put!" => {
            let id = args[0].as_ref_id().ok_or("ec.store/put! expects store handle")?;
            let store = reg()
                .stores
                .read()
                .unwrap()
                .get(&id)
                .cloned()
                .ok_or("unknown store handle")?;
            let k = value_bytes(&args[1]);
            let v = value_bytes(&args[2]);
            let sync = args.get(3).and_then(|x| x.as_bool()).unwrap_or(false);
            store.put(k, v, sync)?;
            Value::keyword("ok")
        }
        "ec.store/delete!" => {
            let id = args[0].as_ref_id().ok_or("ec.store/delete! expects store handle")?;
            let store = reg()
                .stores
                .read()
                .unwrap()
                .get(&id)
                .cloned()
                .ok_or("unknown store handle")?;
            let k = value_bytes(&args[1]);
            let sync = args.get(2).and_then(|x| x.as_bool()).unwrap_or(false);
            store.delete(&k, sync)?;
            Value::keyword("ok")
        }
        "ec.store/cas!" => {
            let id = args[0].as_ref_id().ok_or("ec.store/cas! expects store handle")?;
            let store = reg()
                .stores
                .read()
                .unwrap()
                .get(&id)
                .cloned()
                .ok_or("unknown store handle")?;
            let k = value_bytes(&args[1]);
            let exp = if args[2].is_nil() {
                None
            } else {
                Some(value_bytes(&args[2]))
            };
            let new_v = value_bytes(&args[3]);
            let ok = store.cas(k, exp.as_deref(), new_v)?;
            Value::bool(ok)
        }
        "ec.store/commit!" => {
            let id = args[0].as_ref_id().ok_or("ec.store/commit! expects store handle")?;
            let store = reg()
                .stores
                .read()
                .unwrap()
                .get(&id)
                .cloned()
                .ok_or("unknown store handle")?;
            // ops is a vector or list of [:put k v] / {:put k v} / [:del k] / {:delete k}
            let mut ops: Vec<(bool, Vec<u8>, Vec<u8>)> = Vec::new();
            let mut items_vec: Vec<Value> = Vec::new();
            if let Some(h) = args[1].as_heap() {
                match &h.payload {
                    crate::value::HeapPayload::Vec(xs) => items_vec.extend(xs.iter().cloned()),
                    crate::value::HeapPayload::Cons(_, _) => {
                        let mut cur = args[1].clone();
                        while let Some(ch) = cur.as_heap() {
                            if let crate::value::HeapPayload::Cons(hd, tl) = &ch.payload {
                                items_vec.push(hd.clone());
                                cur = tl.clone();
                            } else { break; }
                        }
                    }
                    _ => {}
                }
            }
            for it in &items_vec {
                if let Some(ih) = it.as_heap() {
                    let parts_slice: Option<&[Value]> = match &ih.payload {
                        crate::value::HeapPayload::Vec(p) => Some(p.as_slice()),
                        crate::value::HeapPayload::Tuple(p) => Some(p.as_ref()),
                        _ => None,
                    };
                    if let Some(parts) = parts_slice {
                        if let Some(tag) = parts.first().and_then(|v| v.as_atom()) {
                            let tn = crate::value::atom_name(tag);
                            if tn == "put" && parts.len() >= 3 {
                                ops.push((true, value_bytes(&parts[1]), value_bytes(&parts[2])));
                            } else if (tn == "del" || tn == "delete") && parts.len() >= 2 {
                                ops.push((false, value_bytes(&parts[1]), Vec::new()));
                            }
                        }
                    }
                }
            }
            let sync = args.get(2).and_then(|x| x.as_bool()).unwrap_or(true);
            let n = store.commit_batch(&ops, sync)?;
            Value::int(n as i64)
        }
        "ec.store/prefix" => {
            let id = args[0].as_ref_id().ok_or("ec.store/prefix expects store handle")?;
            let store = reg()
                .stores
                .read()
                .unwrap()
                .get(&id)
                .cloned()
                .ok_or("unknown store handle")?;
            let pfx = value_bytes(&args[1]);
            let lim = args.get(2).and_then(|v| v.as_int()).map(|n| n.max(0) as usize);
            let rows: Vec<Value> = store
                .scan_prefix(&pfx, lim)
                .into_iter()
                .map(|(k, v)| Value::vec(vec![bytes_to_value(k), bytes_to_value(v)]))
                .collect();
            Value::vec(rows)
        }
        "ec.store/range" => {
            let id = args[0].as_ref_id().ok_or("ec.store/range expects store handle")?;
            let store = reg()
                .stores
                .read()
                .unwrap()
                .get(&id)
                .cloned()
                .ok_or("unknown store handle")?;
            let lo = if args.get(1).map(|v| v.is_nil()).unwrap_or(true) {
                None
            } else {
                Some(value_bytes(&args[1]))
            };
            let hi = if args.get(2).map(|v| v.is_nil()).unwrap_or(true) {
                None
            } else {
                Some(value_bytes(&args[2]))
            };
            let lim = args.get(3).and_then(|v| v.as_int()).map(|n| n.max(0) as usize);
            let rows: Vec<Value> = store
                .scan_range(lo.as_deref(), hi.as_deref(), lim)
                .into_iter()
                .map(|(k, v)| Value::vec(vec![bytes_to_value(k), bytes_to_value(v)]))
                .collect();
            Value::vec(rows)
        }
        "ec.store/keycodec-batch" => {
            // args[0]: list/vec of 5-tuples {e a v tx op}
            // args[1]: list/vec of lists/vecs of index tags (1=EAVT, 2=AEVT, 3=AVET, 4=VAET)
            fn to_items(v: &Value) -> Vec<Value> {
                if let Some(h) = v.as_heap() {
                    if let crate::value::HeapPayload::Vec(xs) = &h.payload {
                        return xs.clone();
                    }
                }
                let mut out = Vec::new();
                let mut cur = v.clone();
                while let Some(ch) = cur.as_heap() {
                    if let crate::value::HeapPayload::Cons(hd, tl) = &ch.payload {
                        out.push(hd.clone());
                        cur = tl.clone();
                    } else {
                        break;
                    }
                }
                out
            }
            let datoms = to_items(&args[0]);
            let taglists = to_items(&args[1]);
            if datoms.len() != taglists.len() {
                return Ok(Some(Value::nil()));
            }
            let mut out_keys: Vec<Value> = Vec::with_capacity(datoms.len() * 3);
            let mut buf: Vec<u8> = Vec::with_capacity(128);
            let mut ok = true;
            for (dt, tl) in datoms.iter().zip(taglists.iter()) {
                let fields = match dt.as_heap().map(|h| &h.payload) {
                    Some(crate::value::HeapPayload::Tuple(xs)) if xs.len() == 5 => xs,
                    _ => { ok = false; break; }
                };
                let (e, a, v, tx, op) = (&fields[0], &fields[1], &fields[2], &fields[3], &fields[4]);
                for tag_v in to_items(tl) {
                    let tag = tag_v.as_int().unwrap_or(0) as u8;
                    buf.clear();
                    buf.push(tag);
                    let comps: [&Value; 5] = match tag {
                        1 => [e, a, v, tx, op], // EAVT
                        2 => [a, e, v, tx, op], // AEVT
                        3 => [a, v, e, tx, op], // AVET
                        4 => [v, a, e, tx, op], // VAET
                        _ => { ok = false; break; }
                    };
                    for c in comps {
                        if !encode_key_component(c, &mut buf) {
                            ok = false;
                            break;
                        }
                    }
                    if !ok { break; }
                    out_keys.push(Value::bytes(&buf));
                }
                if !ok { break; }
            }
            if ok {
                Value::list_from_slice(&out_keys)
            } else {
                Value::nil()
            }
        }
        "ec.store/decode-slot" => {
            if args[0].is_nil() {
                Value::nil()
            } else {
                let raw = value_bytes(&args[0]);
                decode_datom_slot(&raw)?
            }
        }
        "ec.store/resolve-chunk" => {
            use std::ops::Bound;
            let id = args[0].as_ref_id().ok_or("ec.store/resolve-chunk expects store handle")?;
            let store = reg()
                .stores
                .read()
                .unwrap()
                .get(&id)
                .cloned()
                .ok_or("unknown store handle")?;
            let start = if args.get(1).map(|v| v.is_nil()).unwrap_or(true) { None } else { Some(value_bytes(&args[1])) };
            let after = if args.get(2).map(|v| v.is_nil()).unwrap_or(true) { None } else { Some(value_bytes(&args[2])) };
            let stop = if args.get(3).map(|v| v.is_nil()).unwrap_or(true) { None } else { Some(value_bytes(&args[3])) };
            let limit = args.get(4).and_then(|v| v.as_int()).unwrap_or(1024).max(0) as usize;
            let reverse = args.get(5).and_then(|v| v.as_bool()).unwrap_or(false);
            let pairs_mode = args.get(6).and_then(|v| v.as_bool()).unwrap_or(false);
            let max_bytes = args.get(7).and_then(|v| v.as_int()).map(|n| n.max(0) as usize);

            let lo_bound = if reverse {
                match start.as_deref() {
                    Some(k) => Bound::Included(k),
                    None => Bound::Unbounded,
                }
            } else {
                match (after.as_deref(), start.as_deref()) {
                    (Some(a), _) => Bound::Excluded(a),
                    (None, Some(s)) => Bound::Included(s),
                    (None, None) => Bound::Unbounded,
                }
            };
            let hi_bound = if reverse {
                match (after.as_deref(), stop.as_deref()) {
                    (Some(a), _) => Bound::Excluded(a),
                    (None, Some(e)) => Bound::Included(e),
                    (None, None) => Bound::Unbounded,
                }
            } else {
                match stop.as_deref() {
                    Some(e) => Bound::Included(e),
                    None => Bound::Unbounded,
                }
            };
            let mut decoded: Vec<Value> = Vec::new();
            let mut total_bytes = 0usize;
            let mut byte_limited = false;
            let mut last_key: Option<Vec<u8>> = None;
            store.visit_range(lo_bound, hi_bound, reverse, |k, v| {
                if decoded.len() >= limit {
                    return Ok(false);
                }
                let row_bytes = k.len() + v.len();
                if let Some(mb) = max_bytes {
                    if !decoded.is_empty() && total_bytes + row_bytes > mb {
                        byte_limited = true;
                        return Ok(false);
                    }
                }
                total_bytes += row_bytes;
                last_key = Some(k.to_vec());
                let dv = decode_datom_slot(v)?;
                if pairs_mode {
                    decoded.push(Value::tuple(vec![Value::bytes(k), dv]));
                } else {
                    decoded.push(dv);
                }
                Ok(true)
            })?;
            let n = decoded.len() as i64;
            let list_val = Value::list_from_slice(&decoded);
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::string("n"), Value::int(n));
            m = m.map_assoc(Value::string("last"), match last_key { Some(k) => Value::bytes(&k), None => Value::nil() });
            m = m.map_assoc(Value::string("datoms"), list_val.clone());
            m = m.map_assoc(Value::string("pairs"), list_val);
            m = m.map_assoc(Value::string("bytes"), Value::int(total_bytes as i64));
            m = m.map_assoc(Value::string("byte-limited"), Value::bool(byte_limited));
            m = m.map_assoc(Value::string("opaque-value"), Value::bool(false));
            m
        }
        "ec.store/resolve-prefixes" => {
            use std::ops::Bound;
            let id = args[0].as_ref_id().ok_or("ec.store/resolve-prefixes expects store handle")?;
            let store = reg()
                .stores
                .read()
                .unwrap()
                .get(&id)
                .cloned()
                .ok_or("unknown store handle")?;
            let mut ranges_vec: Vec<Value> = Vec::new();
            let mut cur = args[1].clone();
            if let Some(h) = cur.as_heap() {
                if let crate::value::HeapPayload::Vec(xs) = &h.payload {
                    ranges_vec.extend(xs.iter().cloned());
                } else {
                    while let Some(ch) = cur.as_heap() {
                        if let crate::value::HeapPayload::Cons(hd, tl) = &ch.payload {
                            ranges_vec.push(hd.clone());
                            cur = tl.clone();
                        } else {
                            break;
                        }
                    }
                }
            }
            let mut decoded: Vec<Value> = Vec::new();
            for r in &ranges_vec {
                let (lo_v, hi_v) = if let Some(rh) = r.as_heap() {
                    match &rh.payload {
                        crate::value::HeapPayload::Tuple(xs) if xs.len() >= 2 => (xs[0].clone(), xs[1].clone()),
                        crate::value::HeapPayload::Vec(xs) if xs.len() >= 2 => (xs[0].clone(), xs[1].clone()),
                        _ => continue,
                    }
                } else {
                    continue;
                };
                let lo_bytes = if lo_v.is_nil() { None } else { Some(value_bytes(&lo_v)) };
                let hi_bytes = if hi_v.is_nil() { None } else { Some(value_bytes(&hi_v)) };
                let lo_b = match lo_bytes.as_deref() { Some(b) => Bound::Included(b), None => Bound::Unbounded };
                let hi_b = match hi_bytes.as_deref() { Some(b) => Bound::Included(b), None => Bound::Unbounded };
                store.visit_range(lo_b, hi_b, false, |_k, v| {
                    decoded.push(decode_datom_slot(v)?);
                    Ok(true)
                })?;
            }
            let n = decoded.len() as i64;
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::string("n"), Value::int(n));
            m = m.map_assoc(Value::string("datoms"), Value::list_from_slice(&decoded));
            m
        }
        "ec.store/range-page" => {
            use std::ops::Bound;
            let id = args[0].as_ref_id().ok_or("ec.store/range-page expects store handle")?;
            let store = reg()
                .stores
                .read()
                .unwrap()
                .get(&id)
                .cloned()
                .ok_or("unknown store handle")?;
            let start = if args.get(1).map(|v| v.is_nil()).unwrap_or(true) { None } else { Some(value_bytes(&args[1])) };
            let after = if args.get(2).map(|v| v.is_nil()).unwrap_or(true) { None } else { Some(value_bytes(&args[2])) };
            let stop = if args.get(3).map(|v| v.is_nil()).unwrap_or(true) { None } else { Some(value_bytes(&args[3])) };
            let limit = args.get(4).and_then(|v| v.as_int()).unwrap_or(1024).max(0) as usize;
            let reverse = args.get(5).and_then(|v| v.as_bool()).unwrap_or(false);
            let max_bytes = args.get(6).and_then(|v| v.as_int()).map(|n| n.max(0) as usize);

            let lo_bound = if reverse {
                match start.as_deref() {
                    Some(k) => Bound::Included(k),
                    None => Bound::Unbounded,
                }
            } else {
                match (after.as_deref(), start.as_deref()) {
                    (Some(a), _) => Bound::Excluded(a),
                    (None, Some(s)) => Bound::Included(s),
                    (None, None) => Bound::Unbounded,
                }
            };
            let hi_bound = if reverse {
                match (after.as_deref(), stop.as_deref()) {
                    (Some(a), _) => Bound::Excluded(a),
                    (None, Some(e)) => Bound::Included(e),
                    (None, None) => Bound::Unbounded,
                }
            } else {
                match stop.as_deref() {
                    Some(e) => Bound::Included(e),
                    None => Bound::Unbounded,
                }
            };
            let mut entries = Vec::new();
            let mut total_bytes = 0usize;
            let mut byte_limited = false;
            let mut last_key: Option<Vec<u8>> = None;
            let mut has_more = false;
            store.visit_range(lo_bound, hi_bound, reverse, |k, v| {
                if entries.len() >= limit {
                    has_more = true;
                    return Ok(false);
                }
                let row_bytes = k.len() + v.len();
                if let Some(mb) = max_bytes {
                    if !entries.is_empty() && total_bytes + row_bytes > mb {
                        byte_limited = true;
                        has_more = true;
                        return Ok(false);
                    }
                }
                total_bytes += row_bytes;
                last_key = Some(k.to_vec());
                entries.push(Value::tuple(vec![Value::bytes(k), Value::bytes(v)]));
                Ok(true)
            })?;
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("entries"), Value::vec(entries));
            m = m.map_assoc(Value::keyword("last"), match last_key { Some(k) => Value::bytes(&k), None => Value::nil() });
            m = m.map_assoc(Value::keyword("done?"), Value::bool(!has_more));
            m = m.map_assoc(Value::keyword("byte-limited?"), Value::bool(byte_limited));
            m = m.map_assoc(Value::keyword("bytes"), Value::int(total_bytes as i64));
            m
        }
        "ec.store/count-range" => {
            let id = args[0].as_ref_id().ok_or("ec.store/count-range expects store handle")?;
            let store = reg()
                .stores
                .read()
                .unwrap()
                .get(&id)
                .cloned()
                .ok_or("unknown store handle")?;
            let lo = if args.get(1).map(|v| v.is_nil()).unwrap_or(true) {
                None
            } else {
                Some(value_bytes(&args[1]))
            };
            let hi = if args.get(2).map(|v| v.is_nil()).unwrap_or(true) {
                None
            } else {
                Some(value_bytes(&args[2]))
            };
            let lim = args.get(3).and_then(|v| v.as_int()).map(|n| n.max(0) as usize);
            Value::int(store.count_range(lo.as_deref(), hi.as_deref(), lim) as i64)
        }
        "ec.store/sync!" => {
            let id = args[0].as_ref_id().ok_or("ec.store/sync! expects store handle")?;
            let store = reg()
                .stores
                .read()
                .unwrap()
                .get(&id)
                .cloned()
                .ok_or("unknown store handle")?;
            store.sync()?;
            Value::keyword("ok")
        }
        "ec.store/checkpoint!" => {
            let id = args[0].as_ref_id().ok_or("ec.store/checkpoint! expects store handle")?;
            let store = reg()
                .stores
                .read()
                .unwrap()
                .get(&id)
                .cloned()
                .ok_or("unknown store handle")?;
            let (entries, bytes) = store.checkpoint()?;
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("entries"), Value::int(entries as i64));
            m = m.map_assoc(Value::keyword("bytes"), Value::int(bytes as i64));
            m
        }
        "ec.store/import-kv-file!" => {
            let id = args[0].as_ref_id().ok_or("ec.store/import-kv-file! expects store handle")?;
            let store = reg()
                .stores
                .read()
                .unwrap()
                .get(&id)
                .cloned()
                .ok_or("unknown store handle")?;
            let path = crate::host_ec::value_to_string_loose(&args[1]);
            let buf = std::fs::read(&path).map_err(|e| format!("import-kv-file! read {}: {}", path, e))?;
            let mut pos = 0usize;
            let mut ops: Vec<(bool, Vec<u8>, Vec<u8>)> = Vec::new();
            let mut count: i64 = 0;
            let mut total_bytes: i64 = 0;
            while pos < buf.len() {
                if pos + 4 > buf.len() {
                    return Err(format!("import-kv-file!: truncated klen at {}", pos));
                }
                let klen = u32::from_be_bytes(buf[pos..pos + 4].try_into().unwrap()) as usize;
                pos += 4;
                if pos + klen + 4 > buf.len() {
                    return Err(format!("import-kv-file!: truncated key/vlen at {}", pos));
                }
                let k = buf[pos..pos + klen].to_vec();
                pos += klen;
                let vlen = u32::from_be_bytes(buf[pos..pos + 4].try_into().unwrap()) as usize;
                pos += 4;
                if pos + vlen > buf.len() {
                    return Err(format!("import-kv-file!: truncated val at {}", pos));
                }
                let v = buf[pos..pos + vlen].to_vec();
                pos += vlen;
                total_bytes += (klen + vlen) as i64;
                count += 1;
                ops.push((true, k, v));
                if ops.len() >= 2000 {
                    store.commit_batch(&ops, false)?;
                    ops.clear();
                }
            }
            if !ops.is_empty() {
                store.commit_batch(&ops, false)?;
            }
            store.checkpoint()?;
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("count"), Value::int(count));
            m = m.map_assoc(Value::keyword("bytes"), Value::int(total_bytes));
            m
        }
        "ec.store/kv-digest" => {
            let id = args[0].as_ref_id().ok_or("ec.store/kv-digest expects store handle")?;
            let store = reg()
                .stores
                .read()
                .unwrap()
                .get(&id)
                .cloned()
                .ok_or("unknown store handle")?;
            let mut hasher = crate::host_ec::Sha256::new();
            let mut count: i64 = 0;
            let mut total_bytes: i64 = 0;
            store.visit_range(Bound::Unbounded, Bound::Unbounded, false, |k, v| {
                hasher.update(&(k.len() as u32).to_be_bytes());
                hasher.update(k);
                hasher.update(&(v.len() as u32).to_be_bytes());
                hasher.update(v);
                count += 1;
                total_bytes += (k.len() + v.len()) as i64;
                Ok(true)
            })?;
            let digest = hasher.finalize();
            let hex: String = digest.iter().map(|b| format!("{:02x}", b)).collect();
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("count"), Value::int(count));
            m = m.map_assoc(Value::keyword("bytes"), Value::int(total_bytes));
            m = m.map_assoc(Value::keyword("sha256"), Value::string(&hex));
            m
        }
        "ec.datalog/eval" | "ec.datalog/eval-magic" | "ec.datalog/eval-incremental" => {
            let rules = dl_parse_rules(&args[0])?;
            let mut rels: std::collections::HashMap<i64, std::collections::HashSet<Vec<i64>>> =
                std::collections::HashMap::new();
            let mut arities: std::collections::HashMap<i64, usize> = std::collections::HashMap::new();
            let (query_pred, seed_opt) = if name == "ec.datalog/eval-incremental" {
                dl_load_edb(&args[2], &mut rels, &mut arities);
                dl_load_edb(&args[3], &mut rels, &mut arities);
                (args[4].as_int().unwrap_or(0), None)
            } else if name == "ec.datalog/eval-magic" {
                dl_load_edb(&args[2], &mut rels, &mut arities);
                (args[3].as_int().unwrap_or(0), args[4].as_int())
            } else {
                dl_load_edb(&args[2], &mut rels, &mut arities);
                (args[3].as_int().unwrap_or(0), None)
            };
            dl_run_fixpoint(&rules, &mut rels, &mut arities);
            let arity = arities.get(&query_pred).copied().unwrap_or(0);
            let mut rows: Vec<Vec<i64>> = rels
                .remove(&query_pred)
                .map(|s| s.into_iter().collect())
                .unwrap_or_default();
            if let Some(seed) = seed_opt {
                rows.retain(|r| r.first().copied() == Some(seed));
            }
            rows.sort();
            let mut flat = Vec::with_capacity(rows.len() * arity);
            for r in rows {
                for x in r {
                    flat.push(Value::int(x));
                }
            }
            Value::tuple(vec![Value::int(arity as i64), Value::list_from_slice(&flat)])
        }
        "ec.store/filter-datoms" => {
            // (ec.store/filter-datoms candidates basis-t since-t history?)
            let basis_t = args.get(1).and_then(|v| v.as_int()).unwrap_or(i64::MAX);
            let since_t = args.get(2).and_then(|v| v.as_int());
            let history = args.get(3).and_then(|v| v.as_bool()).unwrap_or(false);

            let cands: Vec<Value> = match args.get(0).and_then(|v| v.as_heap()).map(|h| &h.payload) {
                Some(crate::value::HeapPayload::Vec(xs)) => xs.clone(),
                Some(crate::value::HeapPayload::Tuple(xs)) => xs.to_vec(),
                _ => {
                    let mut out = Vec::new();
                    let mut cur = args.get(0).cloned().unwrap_or_else(Value::nil);
                    while let Some(ch) = cur.as_heap() {
                        if let crate::value::HeapPayload::Cons(hd, tl) = &ch.payload {
                            out.push(hd.clone());
                            cur = tl.clone();
                        } else {
                            break;
                        }
                    }
                    out
                }
            };

            fn datom_fields<'a>(d: &'a Value) -> Option<&'a [Value]> {
                match d.as_heap().map(|h| &h.payload) {
                    Some(crate::value::HeapPayload::Vec(xs)) if xs.len() >= 5 => Some(xs.as_slice()),
                    Some(crate::value::HeapPayload::Tuple(xs)) if xs.len() >= 5 => Some(&xs[..]),
                    _ => None,
                }
            }

            if history {
                let mut out = Vec::with_capacity(cands.len());
                for d in cands {
                    if let Some(fs) = datom_fields(&d) {
                        let tx = fs[3].as_int().unwrap_or(0);
                        if tx <= basis_t && since_t.map_or(true, |st| tx > st) {
                            out.push(d);
                        }
                    }
                }
                Value::vec(out)
            } else {
                let mut has_retract = false;
                for d in &cands {
                    if let Some(fs) = datom_fields(d) {
                        if fs[4].as_bool() != Some(true) {
                            let tx = fs[3].as_int().unwrap_or(0);
                            if tx <= basis_t {
                                has_retract = true;
                                break;
                            }
                        }
                    }
                }
                if !has_retract {
                    let mut out = Vec::with_capacity(cands.len());
                    for d in cands {
                        if let Some(fs) = datom_fields(&d) {
                            let tx = fs[3].as_int().unwrap_or(0);
                            if tx <= basis_t
                                && since_t.map_or(true, |st| tx > st)
                                && fs[4].as_bool() == Some(true)
                            {
                                out.push(d);
                            }
                        }
                    }
                    Value::vec(out)
                } else {
                    let mut ea_max: HashMap<(Value, Value), i64> = HashMap::new();
                    let mut eav_max: HashMap<(Value, Value, Value), i64> = HashMap::new();
                    for d in &cands {
                        if let Some(fs) = datom_fields(d) {
                            if fs[4].as_bool() != Some(true) {
                                let tx = fs[3].as_int().unwrap_or(0);
                                if tx <= basis_t {
                                    let ea = (fs[0].clone(), fs[1].clone());
                                    ea_max.entry(ea).and_modify(|m| { if tx > *m { *m = tx; } }).or_insert(tx);
                                    let eav = (fs[0].clone(), fs[1].clone(), fs[2].clone());
                                    eav_max.entry(eav).and_modify(|m| { if tx > *m { *m = tx; } }).or_insert(tx);
                                }
                            }
                        }
                    }
                    let mut out = Vec::with_capacity(cands.len());
                    for d in cands {
                        if let Some(fs) = datom_fields(&d) {
                            let tx = fs[3].as_int().unwrap_or(0);
                            if tx <= basis_t
                                && since_t.map_or(true, |st| tx > st)
                                && fs[4].as_bool() == Some(true)
                            {
                                let ea_k = (fs[0].clone(), fs[1].clone());
                                let keep = match ea_max.get(&ea_k) {
                                    None => true,
                                    Some(&mr) if mr < tx => true,
                                    _ => {
                                        let eav_k = (fs[0].clone(), fs[1].clone(), fs[2].clone());
                                        match eav_max.get(&eav_k) {
                                            None => true,
                                            Some(&r) => r < tx,
                                        }
                                    }
                                };
                                if keep {
                                    out.push(d);
                                }
                            }
                        }
                    }
                    Value::vec(out)
                }
            }
        }
        "ec.store/hydrate-entity" => {
            // (ec.store/hydrate-entity eid datoms many-attrs-set)
            let eid = args.get(0).cloned().unwrap_or_else(Value::nil);
            let many_set: std::collections::HashSet<Value> = args
                .get(2)
                .map(|v| v.set_elems().into_iter().collect())
                .unwrap_or_default();
            let datoms: Vec<Value> = match args.get(1).and_then(|v| v.as_heap()).map(|h| &h.payload) {
                Some(crate::value::HeapPayload::Vec(xs)) => xs.clone(),
                Some(crate::value::HeapPayload::Tuple(xs)) => xs.to_vec(),
                _ => Vec::new(),
            };
            if datoms.is_empty() {
                Value::nil()
            } else {
                let mut m = Value::empty_map().map_assoc(Value::keyword("db/id"), eid);
                let mut many_acc: HashMap<Value, Vec<Value>> = HashMap::new();
                for d in &datoms {
                    let fs = match d.as_heap().map(|h| &h.payload) {
                        Some(crate::value::HeapPayload::Vec(xs)) if xs.len() >= 3 => xs.as_slice(),
                        Some(crate::value::HeapPayload::Tuple(xs)) if xs.len() >= 3 => &xs[..],
                        _ => continue,
                    };
                    let a = &fs[1];
                    let v = &fs[2];
                    if many_set.contains(a) {
                        many_acc.entry(a.clone()).or_default().push(v.clone());
                    } else {
                        m = m.map_assoc(a.clone(), v.clone());
                    }
                }
                for (a, vs) in many_acc {
                    m = m.map_assoc(a, Value::vec(vs));
                }
                m
            }
        }
        "ec.store/hydrate-entities" => {
            // (ec.store/hydrate-entities flat-datoms many-attrs-set) -> vec of entity maps
            let many_set: std::collections::HashSet<Value> = args
                .get(1)
                .map(|v| v.set_elems().into_iter().collect())
                .unwrap_or_default();
            let datoms: Vec<Value> = match args.get(0).and_then(|v| v.as_heap()).map(|h| &h.payload) {
                Some(crate::value::HeapPayload::Vec(xs)) => xs.clone(),
                Some(crate::value::HeapPayload::Tuple(xs)) => xs.to_vec(),
                _ => Vec::new(),
            };
            let mut order: Vec<Value> = Vec::new();
            let mut by_e: HashMap<Value, Vec<(Value, Value)>> = HashMap::new();
            for d in &datoms {
                let fs = match d.as_heap().map(|h| &h.payload) {
                    Some(crate::value::HeapPayload::Vec(xs)) if xs.len() >= 3 => xs.as_slice(),
                    Some(crate::value::HeapPayload::Tuple(xs)) if xs.len() >= 3 => &xs[..],
                    _ => continue,
                };
                let e = fs[0].clone();
                if !by_e.contains_key(&e) {
                    order.push(e.clone());
                }
                by_e.entry(e).or_default().push((fs[1].clone(), fs[2].clone()));
            }
            let db_id_kw = Value::keyword("db/id");
            let mut out = Vec::with_capacity(order.len());
            for eid in order {
                if let Some(pairs) = by_e.remove(&eid) {
                    let mut m = Value::empty_map().map_assoc(db_id_kw.clone(), eid);
                    let mut many_acc: HashMap<Value, Vec<Value>> = HashMap::new();
                    for (a, v) in pairs {
                        if many_set.contains(&a) {
                            many_acc.entry(a).or_default().push(v);
                        } else {
                            m = m.map_assoc(a, v);
                        }
                    }
                    for (a, vs) in many_acc {
                        m = m.map_assoc(a, Value::vec(vs));
                    }
                    out.push(m);
                }
            }
            Value::vec(out)
        }
        "ec.store/stats" => {
            let id = args[0].as_ref_id().ok_or("ec.store/stats expects store handle")?;
            let store = reg()
                .stores
                .read()
                .unwrap()
                .get(&id)
                .cloned()
                .ok_or("unknown store handle")?;
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("keys"), Value::int(store.len() as i64));
            m = m.map_assoc(Value::keyword("wal-records"), Value::int(store.wal_records.load(Ordering::Relaxed) as i64));
            m = m.map_assoc(Value::keyword("wal-bytes"), Value::int(store.wal_bytes.load(Ordering::Relaxed) as i64));
            m = m.map_assoc(Value::keyword("dir"), Value::string(&store.dir.to_string_lossy()));
            m
        }
        _ => return Ok(None),
    };
    Ok(Some(val))
}


fn decode_value_lane(raw: &[u8]) -> Result<Value, String> {
    if raw.is_empty() {
        return Ok(Value::nil());
    }
    let lane = raw[0];
    let body = &raw[1..];
    match lane {
        1 => {
            // LANE-LONG: 8B LE i64
            if body.len() != 8 {
                return Err(format!("decode_value_lane: LANE-LONG bad len {}", body.len()));
            }
            let n = i64::from_le_bytes(body.try_into().unwrap());
            Ok(Value::int(n))
        }
        2 => {
            // LANE-BOOL: 1B 0/1
            Ok(Value::bool(body.first().copied().unwrap_or(0) == 1))
        }
        3 => {
            // LANE-STR: raw UTF-8
            match std::str::from_utf8(body) {
                Ok(s) => Ok(Value::string(s)),
                Err(_) => Ok(Value::bytes(body)),
            }
        }
        4 => {
            // LANE-KEYWORD: raw UTF-8 keyword name (BEAM value-codec may include leading ':')
            let s = std::str::from_utf8(body).map_err(|_| "LANE-KEYWORD invalid utf8")?;
            let clean = s.strip_prefix(':').unwrap_or(s);
            Ok(Value::keyword(clean))
        }
        5 => {
            // LANE-FLOAT: 8B LE f64
            if body.len() != 8 {
                return Err(format!("decode_value_lane: LANE-FLOAT bad len {}", body.len()));
            }
            let f = f64::from_le_bytes(body.try_into().unwrap());
            Ok(Value::float(f))
        }
        255 => {
            // LANE-ESC: ETF term
            crate::host_ec::etf_decode_bytes(body)
        }
        other => Err(format!("decode_value_lane: unknown lane {}", other)),
    }
}

fn decode_datom_slot(raw: &[u8]) -> Result<Value, String> {
    if raw.is_empty() {
        return Ok(Value::nil());
    }
    match raw[0] {
        131 => crate::host_ec::etf_decode_bytes(raw),
        6 => {
            // LANE-DATOM: [6, e:8B LE, tx:8B LE, op:1B, alen:1B, a:alen UTF8, v:lane...]
            if raw.len() < 19 {
                return Err(format!("decode_datom_slot: truncated datom len={}", raw.len()));
            }
            let e = i64::from_le_bytes(raw[1..9].try_into().unwrap());
            let tx = i64::from_le_bytes(raw[9..17].try_into().unwrap());
            let op = raw[17] == 1;
            let a_len = raw[18] as usize;
            if 19 + a_len > raw.len() {
                return Err("decode_datom_slot: truncated attr".into());
            }
            let a_str = std::str::from_utf8(&raw[19..19 + a_len])
                .map_err(|_| "decode_datom_slot: invalid attr utf8")?;
            let a_clean = a_str.strip_prefix(':').unwrap_or(a_str);
            let v = decode_value_lane(&raw[19 + a_len..])?;
            Ok(Value::vec(vec![
                Value::int(e),
                Value::keyword(a_clean),
                v,
                Value::int(tx),
                Value::bool(op),
            ]))
        }
        _ => decode_value_lane(raw),
    }
}


fn encode_key_component(v: &Value, out: &mut Vec<u8>) -> bool {
    if let Some(b) = v.as_bool() {
        out.push(if b { 33u8 } else { 32u8 });
        return true;
    }
    if let Some(n) = v.as_int() {
        if (-9007199254740992i64..=9007199254740992i64).contains(&n) {
            out.push(48u8); // TAG-NUM
            let f = n as f64;
            let bits = f.to_bits();
            let ordered = if f >= 0.0 {
                bits | 0x8000_0000_0000_0000u64
            } else {
                !bits
            };
            out.extend_from_slice(&ordered.to_be_bytes());
            out.push(1u8); // exact marker
            return true;
        }
        return false;
    }
    if let Some(a) = v.as_atom() {
        let name = crate::value::atom_name(a);
        out.push(80u8); // TAG-KEYWORD
        for &byte in name.as_bytes() {
            out.push(byte);
            if byte == 0 {
                out.push(255u8);
            }
        }
        out.push(0u8);
        return true;
    }
    if let Some(s) = v.as_str_owned() {
        out.push(64u8); // TAG-STR
        for &byte in s.as_bytes() {
            out.push(byte);
            if byte == 0 {
                out.push(255u8);
            }
        }
        out.push(0u8);
        return true;
    }
    if let Some(h) = v.as_heap() {
        if let crate::value::HeapPayload::Bytes { buf, start, len } = &h.payload {
            let slice = &buf[*start as usize..(*start + *len) as usize];
            out.push(64u8); // TAG-STR
            for &byte in slice {
                out.push(byte);
                if byte == 0 {
                    out.push(255u8);
                }
            }
            out.push(0u8);
            return true;
        }
    }
    false
}


// ── Native Datalog Fixpoint Engine (`ec.datalog/*`, 0 external crates) ──────
#[derive(Clone)]
enum DlTerm {
    Var(usize),
    Const(i64),
}

#[derive(Clone)]
struct DlAtom {
    pred: i64,
    terms: Vec<DlTerm>,
}

#[derive(Clone)]
enum DlBody {
    Rel(DlAtom),
    Comp { op: i64, args: Vec<DlTerm>, out: DlTerm },
}

#[derive(Clone)]
struct DlRule {
    head: DlAtom,
    body: Vec<DlBody>,
}

fn dl_list_items(v: &Value) -> Vec<Value> {
    if let Some(h) = v.as_heap() {
        if let crate::value::HeapPayload::Vec(xs) = &h.payload {
            return xs.clone();
        }
    }
    let mut out = Vec::new();
    let mut cur = v.clone();
    while let Some(ch) = cur.as_heap() {
        if let crate::value::HeapPayload::Cons(hd, tl) = &ch.payload {
            out.push(hd.clone());
            cur = tl.clone();
        } else {
            break;
        }
    }
    out
}

fn dl_tuple_elems(v: &Value) -> Option<&[Value]> {
    if let Some(h) = v.as_heap() {
        match &h.payload {
            crate::value::HeapPayload::Tuple(xs) => return Some(xs),
            crate::value::HeapPayload::Vec(xs) => return Some(xs),
            _ => {}
        }
    }
    None
}

fn dl_parse_term(v: &Value) -> Result<DlTerm, String> {
    let xs = dl_tuple_elems(v).ok_or("dl: term must be 2-tuple")?;
    if xs.len() < 2 {
        return Err("dl: term tuple too short".into());
    }
    let tag = xs[0].as_int().unwrap_or(0);
    let val = xs[1].as_int().unwrap_or(0);
    if tag == 0 {
        Ok(DlTerm::Var(val.max(0) as usize))
    } else {
        Ok(DlTerm::Const(val))
    }
}

fn dl_parse_atom(v: &Value) -> Result<DlAtom, String> {
    let xs = dl_tuple_elems(v).ok_or("dl: atom must be 2-tuple")?;
    if xs.len() < 2 {
        return Err("dl: atom tuple too short".into());
    }
    let pred = xs[0].as_int().unwrap_or(0);
    let terms = dl_list_items(&xs[1])
        .iter()
        .map(dl_parse_term)
        .collect::<Result<Vec<_>, _>>()?;
    Ok(DlAtom { pred, terms })
}

fn dl_parse_rules(v: &Value) -> Result<Vec<DlRule>, String> {
    let mut out = Vec::new();
    for r in dl_list_items(v) {
        let xs = dl_tuple_elems(&r).ok_or("dl: rule must be 2-tuple")?;
        let head = dl_parse_atom(&xs[0])?;
        let mut body = Vec::new();
        for item in dl_list_items(&xs[1]) {
            let bxs = dl_tuple_elems(&item).ok_or("dl: body item must be tuple")?;
            let tag = bxs[0].as_int().unwrap_or(0);
            if tag == 0 {
                body.push(DlBody::Rel(dl_parse_atom(&bxs[1])?));
            } else {
                let op = bxs[1].as_int().unwrap_or(0);
                let args = dl_list_items(&bxs[2])
                    .iter()
                    .map(dl_parse_term)
                    .collect::<Result<Vec<_>, _>>()?;
                let out_t = dl_parse_term(&bxs[3])?;
                body.push(DlBody::Comp { op, args, out: out_t });
            }
        }
        out.push(DlRule { head, body });
    }
    Ok(out)
}

fn dl_load_edb(
    v: &Value,
    rels: &mut std::collections::HashMap<i64, std::collections::HashSet<Vec<i64>>>,
    arities: &mut std::collections::HashMap<i64, usize>,
) {
    for entry in dl_list_items(v) {
        if let Some(xs) = dl_tuple_elems(&entry) {
            if xs.len() >= 3 {
                let pred = xs[0].as_int().unwrap_or(0);
                let arity = xs[1].as_int().unwrap_or(0).max(0) as usize;
                arities.insert(pred, arity);
                let flat: Vec<i64> = dl_list_items(&xs[2])
                    .into_iter()
                    .map(|x| x.as_int().unwrap_or(0))
                    .collect();
                let set = rels.entry(pred).or_default();
                if arity > 0 {
                    for chunk in flat.chunks_exact(arity) {
                        set.insert(chunk.to_vec());
                    }
                }
            }
        }
    }
}

fn dl_eval_body(
    rule: &DlRule,
    idx: usize,
    env: &mut Vec<Option<i64>>,
    rels: &std::collections::HashMap<i64, std::collections::HashSet<Vec<i64>>>,
    out_rows: &mut Vec<Vec<i64>>,
) {
    if idx == rule.body.len() {
        let mut row = Vec::with_capacity(rule.head.terms.len());
        for t in &rule.head.terms {
            match *t {
                DlTerm::Const(c) => row.push(c),
                DlTerm::Var(s) => match env.get(s).copied().flatten() {
                    Some(val) => row.push(val),
                    None => return,
                },
            }
        }
        out_rows.push(row);
        return;
    }
    match &rule.body[idx] {
        DlBody::Rel(atom) => {
            let Some(facts) = rels.get(&atom.pred) else { return; };
            for fact in facts {
                if fact.len() != atom.terms.len() {
                    continue;
                }
                let mut bound_here: Vec<usize> = Vec::new();
                let mut ok = true;
                for (t, &fv) in atom.terms.iter().zip(fact.iter()) {
                    match *t {
                        DlTerm::Const(c) => {
                            if c != fv {
                                ok = false;
                                break;
                            }
                        }
                        DlTerm::Var(slot) => {
                            if slot >= env.len() {
                                env.resize(slot + 1, None);
                            }
                            match env[slot] {
                                Some(existing) => {
                                    if existing != fv {
                                        ok = false;
                                        break;
                                    }
                                }
                                None => {
                                    env[slot] = Some(fv);
                                    bound_here.push(slot);
                                }
                            }
                        }
                    }
                }
                if ok {
                    dl_eval_body(rule, idx + 1, env, rels, out_rows);
                }
                for slot in bound_here {
                    env[slot] = None;
                }
            }
        }
        DlBody::Comp { op, args, out } => {
            let mut vals = Vec::with_capacity(args.len());
            for a in args {
                match *a {
                    DlTerm::Const(c) => vals.push(c),
                    DlTerm::Var(s) => match env.get(s).copied().flatten() {
                        Some(v) => vals.push(v),
                        None => return,
                    },
                }
            }
            let computed = match (*op, vals.as_slice()) {
                (0, [a, b]) => a.wrapping_add(*b),
                (1, [a, b]) => a.wrapping_sub(*b),
                (2, [a, b]) => a.wrapping_mul(*b),
                (3, [a, b]) => (*a).min(*b),
                (4, [a, b]) => (*a).max(*b),
                (10, [a, b]) => if a < b { 1 } else { 0 },
                (11, [a, b]) => if a <= b { 1 } else { 0 },
                (12, [a, b]) => if a > b { 1 } else { 0 },
                (13, [a, b]) => if a >= b { 1 } else { 0 },
                (14, [a, b]) => if a == b { 1 } else { 0 },
                (15, [a, b]) => if a != b { 1 } else { 0 },
                _ => return,
            };
            // Comparison ops (10..=15) filter if out is Const(1) or bind if Var
            match *out {
                DlTerm::Const(c) => {
                    if computed == c {
                        dl_eval_body(rule, idx + 1, env, rels, out_rows);
                    }
                }
                DlTerm::Var(slot) => {
                    if slot >= env.len() {
                        env.resize(slot + 1, None);
                    }
                    match env[slot] {
                        Some(existing) => {
                            if existing == computed {
                                dl_eval_body(rule, idx + 1, env, rels, out_rows);
                            }
                        }
                        None => {
                            env[slot] = Some(computed);
                            dl_eval_body(rule, idx + 1, env, rels, out_rows);
                            env[slot] = None;
                        }
                    }
                }
            }
        }
    }
}

fn dl_run_fixpoint(
    rules: &[DlRule],
    rels: &mut std::collections::HashMap<i64, std::collections::HashSet<Vec<i64>>>,
    arities: &mut std::collections::HashMap<i64, usize>,
) {
    for r in rules {
        arities.entry(r.head.pred).or_insert(r.head.terms.len());
    }
    let mut env: Vec<Option<i64>> = vec![None; 32];
    loop {
        let mut changed = false;
        let mut derived: Vec<(i64, Vec<Vec<i64>>)> = Vec::new();
        for r in rules {
            let mut rows = Vec::new();
            env.fill(None);
            dl_eval_body(r, 0, &mut env, rels, &mut rows);
            if !rows.is_empty() {
                derived.push((r.head.pred, rows));
            }
        }
        for (pred, rows) in derived {
            let set = rels.entry(pred).or_default();
            for row in rows {
                if set.insert(row) {
                    changed = true;
                }
            }
        }
        if !changed {
            break;
        }
    }
}
