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
    if !name.starts_with("ec.store/") {
        return Ok(None);
    }
    let val = match name {
        "ec.store/open" => {
            let dir = value_to_string_loose(&args[0]);
            let store = Arc::new(EcStore::open(Path::new(&dir))?);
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
            // ops is a vector of [:put k v] or [:del k]
            let mut ops: Vec<(bool, Vec<u8>, Vec<u8>)> = Vec::new();
            if let Some(h) = args[1].as_heap() {
                if let crate::value::HeapPayload::Vec(items) = &h.payload {
                    for it in items {
                        if let Some(ih) = it.as_heap() {
                            if let crate::value::HeapPayload::Vec(parts) = &ih.payload {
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
