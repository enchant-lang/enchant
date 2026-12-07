//! Phase 3 — Enchant-Native Durable WAL + Snapshot KV Store (`ec.store/*`).
//!
//! Zero external crates. Provides crash-safe, ACID-batched, lexicographically
//! sorted persistent storage with:
//!   - Append-only CRC-32 verified Write-Ahead Log (`ec.wal`)
//!   - Atomic multi-op batch commits (`commit!`) with `sync_data()`
//!   - Compare-And-Swap (`cas!`)
//!   - Exact lexicographical `prefix` and `[lo, hi)` `range` scans + `count-range`
//!   - Atomic snapshot compaction (`checkpoint!` via `ec.snap.tmp` + fsync + rename)
//!   - Clean torn-tail recovery on `open`
//!
//! Used natively by `ec.store/*` and `ec.datom/*`, and bridged in pure Enchant
//! (`priv/std/ec/compat.ec`) for legacy `BeamLisp.Native.Datom.StoreFjall/*` / `fjall/*`.

use crate::host_ec::{value_bytes, value_to_string_loose};
use crate::value::Value;
use std::collections::{BTreeMap, HashMap};
use std::fs::{self, File, OpenOptions};
use std::io::{BufReader, Read, Seek, SeekFrom, Write};
use std::ops::Bound;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock, RwLock};

const WAL_MAGIC: [u8; 4] = *b"ECWL";
const SNAP_MAGIC: [u8; 4] = *b"ECSN";
const OP_PUT: u8 = 1;
const OP_DEL: u8 = 2;
const OP_BATCH: u8 = 3;

// ============================================================================
// Pure-Rust IEEE CRC-32 (0 external crates)
// ============================================================================

fn crc32(data: &[u8]) -> u32 {
    let mut crc: u32 = 0xFFFF_FFFF;
    for &b in data {
        crc ^= b as u32;
        for _ in 0..8 {
            let mask = (crc & 1).wrapping_neg();
            crc = (crc >> 1) ^ (0xEDB8_8320 & mask);
        }
    }
    !crc
}

// ============================================================================
// Store Handle & Persistence Engine
// ============================================================================

pub struct EcStore {
    pub dir: PathBuf,
    pub wal_path: PathBuf,
    pub snap_path: PathBuf,
    pub data: RwLock<BTreeMap<Vec<u8>, Vec<u8>>>,
    pub wal: Mutex<File>,
    pub wal_records: AtomicU64,
    pub wal_bytes: AtomicU64,
}

impl EcStore {
    pub fn open(dir: &Path) -> Result<Self, String> {
        fs::create_dir_all(dir).map_err(|e| format!("ec.store/open({}): {}", dir.display(), e))?;
        let snap_path = dir.join("ec.snap");
        let wal_path = dir.join("ec.wal");
        let mut map = BTreeMap::new();

        // 1. Load atomic snapshot if present
        if snap_path.is_file() {
            Self::load_snapshot(&snap_path, &mut map)?;
        }

        // 2. Replay CRC-verified WAL records (truncate any torn crash tail cleanly)
        let (replayed, valid_bytes) = if wal_path.is_file() {
            Self::replay_wal(&wal_path, &mut map)?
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
            data: RwLock::new(map),
            wal: Mutex::new(wal_file),
            wal_records: AtomicU64::new(replayed),
            wal_bytes: AtomicU64::new(valid_bytes),
        })
    }

    fn load_snapshot(path: &Path, map: &mut BTreeMap<Vec<u8>, Vec<u8>>) -> Result<(), String> {
        let mut f = BufReader::new(File::open(path).map_err(|e| e.to_string())?);
        let mut raw = Vec::new();
        f.read_to_end(&mut raw).map_err(|e| e.to_string())?;
        if raw.len() < 12 || raw[0..4] != SNAP_MAGIC {
            return Err("corrupt snapshot header".into());
        }
        let body = &raw[..raw.len() - 4];
        let expected_crc = u32::from_le_bytes([
            raw[raw.len() - 4],
            raw[raw.len() - 3],
            raw[raw.len() - 2],
            raw[raw.len() - 1],
        ]);
        if crc32(body) != expected_crc {
            return Err("snapshot CRC mismatch".into());
        }
        let count = u32::from_le_bytes([raw[4], raw[5], raw[6], raw[7]]) as usize;
        let mut pos = 8usize;
        for _ in 0..count {
            if pos + 8 > body.len() {
                return Err("truncated snapshot entry".into());
            }
            let klen = u32::from_le_bytes([body[pos], body[pos + 1], body[pos + 2], body[pos + 3]]) as usize;
            let vlen = u32::from_le_bytes([body[pos + 4], body[pos + 5], body[pos + 6], body[pos + 7]]) as usize;
            pos += 8;
            if pos + klen + vlen > body.len() {
                return Err("truncated snapshot payload".into());
            }
            let k = body[pos..pos + klen].to_vec();
            let v = body[pos + klen..pos + klen + vlen].to_vec();
            pos += klen + vlen;
            map.insert(k, v);
        }
        Ok(())
    }

    fn replay_wal(path: &Path, map: &mut BTreeMap<Vec<u8>, Vec<u8>>) -> Result<(u64, u64), String> {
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
                // Torn tail record after crash — stop cleanly here
                break;
            }
            let rec_crc = u32::from_le_bytes([
                raw[rec_end - 4],
                raw[rec_end - 3],
                raw[rec_end - 2],
                raw[rec_end - 1],
            ]);
            if crc32(&raw[pos..rec_end - 4]) != rec_crc {
                // Corrupted tail record — stop cleanly at last good boundary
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
                            map.insert(k, v);
                        }
                    }
                }
                OP_DEL => {
                    map.remove(payload);
                }
                OP_BATCH => {
                    Self::apply_batch_payload(payload, map);
                }
                _ => break,
            }
            pos = rec_end;
            count += 1;
        }
        Ok((count, pos as u64))
    }

    fn apply_batch_payload(payload: &[u8], map: &mut BTreeMap<Vec<u8>, Vec<u8>>) {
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
                map.insert(k, v);
            } else if kind == OP_DEL {
                map.remove(&k);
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
        self.data.read().unwrap().get(key).cloned()
    }

    pub fn put(&self, key: Vec<u8>, val: Vec<u8>, sync: bool) -> Result<(), String> {
        let mut payload = Vec::with_capacity(4 + key.len() + val.len());
        payload.extend_from_slice(&(key.len() as u32).to_le_bytes());
        payload.extend_from_slice(&key);
        payload.extend_from_slice(&val);
        self.append_wal(OP_PUT, &payload, sync)?;
        self.data.write().unwrap().insert(key, val);
        Ok(())
    }

    pub fn delete(&self, key: &[u8], sync: bool) -> Result<(), String> {
        self.append_wal(OP_DEL, key, sync)?;
        self.data.write().unwrap().remove(key);
        Ok(())
    }

    pub fn cas(&self, key: Vec<u8>, expected: Option<&[u8]>, new_val: Vec<u8>) -> Result<bool, String> {
        let mut map = self.data.write().unwrap();
        let cur = map.get(&key).map(|v| v.as_slice());
        if cur != expected {
            return Ok(false);
        }
        let mut payload = Vec::with_capacity(4 + key.len() + new_val.len());
        payload.extend_from_slice(&(key.len() as u32).to_le_bytes());
        payload.extend_from_slice(&key);
        payload.extend_from_slice(&new_val);
        self.append_wal(OP_PUT, &payload, true)?;
        map.insert(key, new_val);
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
        let mut map = self.data.write().unwrap();
        for (is_put, k, v) in ops {
            if *is_put {
                map.insert(k.clone(), v.clone());
            } else {
                map.remove(k);
            }
        }
        Ok(ops.len())
    }

    pub fn scan_range(
        &self,
        lo: Option<&[u8]>,
        hi: Option<&[u8]>,
        limit: Option<usize>,
    ) -> Vec<(Vec<u8>, Vec<u8>)> {
        let map = self.data.read().unwrap();
        let start = match lo {
            Some(b) => Bound::Included(b.to_vec()),
            None => Bound::Unbounded,
        };
        let end = match hi {
            Some(b) => Bound::Excluded(b.to_vec()),
            None => Bound::Unbounded,
        };
        let iter = map.range((start, end));
        match limit {
            Some(n) => iter.take(n).map(|(k, v)| (k.clone(), v.clone())).collect(),
            None => iter.map(|(k, v)| (k.clone(), v.clone())).collect(),
        }
    }

    pub fn scan_prefix(&self, prefix: &[u8], limit: Option<usize>) -> Vec<(Vec<u8>, Vec<u8>)> {
        let map = self.data.read().unwrap();
        let iter = map
            .range(prefix.to_vec()..)
            .take_while(|(k, _)| k.starts_with(prefix));
        match limit {
            Some(n) => iter.take(n).map(|(k, v)| (k.clone(), v.clone())).collect(),
            None => iter.map(|(k, v)| (k.clone(), v.clone())).collect(),
        }
    }

    pub fn count_range(&self, lo: Option<&[u8]>, hi: Option<&[u8]>, limit: Option<usize>) -> usize {
        let map = self.data.read().unwrap();
        let start = match lo {
            Some(b) => Bound::Included(b.to_vec()),
            None => Bound::Unbounded,
        };
        let end = match hi {
            Some(b) => Bound::Excluded(b.to_vec()),
            None => Bound::Unbounded,
        };
        match limit {
            Some(n) => map.range((start, end)).take(n).count(),
            None => map.range((start, end)).count(),
        }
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
        let snap_entries: Vec<(Vec<u8>, Vec<u8>)> = self
            .data
            .read()
            .unwrap()
            .iter()
            .map(|(k, v)| (k.clone(), v.clone()))
            .collect();

        let mut buf = Vec::with_capacity(12 + snap_entries.len() * 32);
        buf.extend_from_slice(&SNAP_MAGIC);
        buf.extend_from_slice(&(snap_entries.len() as u32).to_le_bytes());
        for (k, v) in &snap_entries {
            buf.extend_from_slice(&(k.len() as u32).to_le_bytes());
            buf.extend_from_slice(&(v.len() as u32).to_le_bytes());
            buf.extend_from_slice(k);
            buf.extend_from_slice(v);
        }
        let c = crc32(&buf);
        buf.extend_from_slice(&c.to_le_bytes());

        let tmp_path = self.dir.join("ec.snap.tmp");
        {
            let mut tf = File::create(&tmp_path).map_err(|e| e.to_string())?;
            tf.write_all(&buf).map_err(|e| e.to_string())?;
            tf.sync_all().map_err(|e| e.to_string())?;
        }
        fs::rename(&tmp_path, &self.snap_path).map_err(|e| e.to_string())?;
        wf.set_len(0).map_err(|e| e.to_string())?;
        wf.seek(SeekFrom::Start(0)).map_err(|e| e.to_string())?;
        wf.sync_data().map_err(|e| e.to_string())?;
        self.wal_records.store(0, Ordering::Relaxed);
        self.wal_bytes.store(0, Ordering::Relaxed);
        Ok((snap_entries.len(), buf.len() as u64))
    }
}

// ============================================================================
// Global Store Registry & `ec.store/*` Native Dispatch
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

            let g = store.data.read().unwrap();
            let lo_bound = if reverse {
                match start {
                    Some(k) => Bound::Included(k),
                    None => Bound::Unbounded,
                }
            } else {
                match (after.clone(), start) {
                    (Some(a), _) => Bound::Excluded(a),
                    (None, Some(s)) => Bound::Included(s),
                    (None, None) => Bound::Unbounded,
                }
            };
            let hi_bound = if reverse {
                match (after, stop) {
                    (Some(a), _) => Bound::Excluded(a),
                    (None, Some(e)) => Bound::Included(e),
                    (None, None) => Bound::Unbounded,
                }
            } else {
                match stop {
                    Some(e) => Bound::Included(e),
                    None => Bound::Unbounded,
                }
            };
            let mut decoded: Vec<Value> = Vec::new();
            let mut total_bytes = 0usize;
            let mut byte_limited = false;
            let mut last_key: Option<Vec<u8>> = None;
            let iter: Box<dyn Iterator<Item = (&Vec<u8>, &Vec<u8>)>> = if reverse {
                Box::new(g.range((lo_bound, hi_bound)).rev())
            } else {
                Box::new(g.range((lo_bound, hi_bound)))
            };
            for (k, v) in iter {
                if decoded.len() >= limit {
                    break;
                }
                let row_bytes = k.len() + v.len();
                if let Some(mb) = max_bytes {
                    if !decoded.is_empty() && total_bytes + row_bytes > mb {
                        byte_limited = true;
                        break;
                    }
                }
                total_bytes += row_bytes;
                last_key = Some(k.clone());
                let dv = decode_datom_slot(v)?;
                if pairs_mode {
                    decoded.push(Value::tuple(vec![Value::bytes(k), dv]));
                } else {
                    decoded.push(dv);
                }
            }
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
            let g = store.data.read().unwrap();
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
                let lo_b = if lo_v.is_nil() { Bound::Unbounded } else { Bound::Included(value_bytes(&lo_v)) };
                let hi_b = if hi_v.is_nil() { Bound::Unbounded } else { Bound::Included(value_bytes(&hi_v)) };
                for (_k, v) in g.range((lo_b, hi_b)) {
                    decoded.push(decode_datom_slot(v)?);
                }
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

            let g = store.data.read().unwrap();
            let lo_bound = if reverse {
                match start {
                    Some(k) => Bound::Included(k),
                    None => Bound::Unbounded,
                }
            } else {
                match (after, start) {
                    (Some(a), _) => Bound::Excluded(a),
                    (None, Some(s)) => Bound::Included(s),
                    (None, None) => Bound::Unbounded,
                }
            };
            let hi_bound = if reverse {
                match (&args.get(2), stop) {
                    (Some(av), _) if !av.is_nil() => Bound::Excluded(value_bytes(av)),
                    (_, Some(e)) => Bound::Included(e),
                    _ => Bound::Unbounded,
                }
            } else {
                match stop {
                    Some(e) => Bound::Included(e),
                    None => Bound::Unbounded,
                }
            };
            let mut entries = Vec::new();
            let mut total_bytes = 0usize;
            let mut byte_limited = false;
            let mut last_key: Option<Vec<u8>> = None;
            let mut has_more = false;
            let iter: Box<dyn Iterator<Item = (&Vec<u8>, &Vec<u8>)>> = if reverse {
                Box::new(g.range((lo_bound, hi_bound)).rev())
            } else {
                Box::new(g.range((lo_bound, hi_bound)))
            };
            for (k, v) in iter {
                if entries.len() >= limit {
                    has_more = true;
                    break;
                }
                let row_bytes = k.len() + v.len();
                if let Some(mb) = max_bytes {
                    if !entries.is_empty() && total_bytes + row_bytes > mb {
                        byte_limited = true;
                        has_more = true;
                        break;
                    }
                }
                total_bytes += row_bytes;
                last_key = Some(k.clone());
                entries.push(Value::tuple(vec![Value::bytes(k), Value::bytes(v)]));
            }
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
            let g = store.data.read().unwrap();
            let mut hasher = crate::host_ec::Sha256::new();
            let mut count: i64 = 0;
            let mut total_bytes: i64 = 0;
            for (k, v) in g.iter() {
                hasher.update(&(k.len() as u32).to_be_bytes());
                hasher.update(k);
                hasher.update(&(v.len() as u32).to_be_bytes());
                hasher.update(v);
                count += 1;
                total_bytes += (k.len() + v.len()) as i64;
            }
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
            m = m.map_assoc(Value::keyword("keys"), Value::int(store.data.read().unwrap().len() as i64));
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
