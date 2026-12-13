//! Small OS kernel for Enchant libraries: file handles (`ec.io.fd/*`), CRC-32
//! (`ec.data.bytes/crc32`) and reentrant locks (`ec.runtime.process/lock`).
//!
//! These are the syscalls and the one checksum a durable store needs. The
//! store itself (`ec.data.store`, WAL framing, snapshot format, merge
//! iteration, checkpoint) is Enchant source in `src/ec/data/store.ec`.

use crate::value::Value;
use std::collections::HashMap;
use std::fs::{File, OpenOptions};
use std::io::{Seek, SeekFrom, Write};
use std::os::unix::fs::FileExt;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock, RwLock};
use std::thread::ThreadId;

// ── file handles ─────────────────────────────────────────────────────────────

struct Fd {
    file: Mutex<File>,
}

fn fds() -> &'static RwLock<HashMap<u64, Arc<Fd>>> {
    static FDS: OnceLock<RwLock<HashMap<u64, Arc<Fd>>>> = OnceLock::new();
    FDS.get_or_init(|| RwLock::new(HashMap::new()))
}

static NEXT_ID: AtomicU64 = AtomicU64::new(1);

fn fd_of(name: &str, v: Option<&Value>) -> Result<Arc<Fd>, String> {
    let id = v.and_then(|v| v.as_ref_id()).ok_or_else(|| format!("{name} expects a file handle"))?;
    fds().read().unwrap().get(&id).cloned().ok_or_else(|| format!("{name}: closed file handle"))
}

fn int_arg(name: &str, args: &[Value], i: usize) -> Result<u64, String> {
    args.get(i)
        .and_then(|v| v.as_int())
        .filter(|n| *n >= 0)
        .map(|n| n as u64)
        .ok_or_else(|| format!("{name}: argument {i} must be a non-negative integer"))
}

/// Map an I/O error to an Enchant condition keyword the caller can branch on.
fn io_err(name: &str, e: std::io::Error) -> String {
    format!("{name}: {e}")
}

// ── CRC-32 (IEEE, as zlib) ──────────────────────────────────────────────────

fn crc32_table() -> &'static [u32; 256] {
    static TBL: OnceLock<[u32; 256]> = OnceLock::new();
    TBL.get_or_init(|| {
        let mut t = [0u32; 256];
        for (i, slot) in t.iter_mut().enumerate() {
            let mut c = i as u32;
            for _ in 0..8 {
                let mask = (c & 1).wrapping_neg();
                c = (c >> 1) ^ (0xEDB8_8320 & mask);
            }
            *slot = c;
        }
        t
    })
}

/// zlib `crc32(prev, data)`: chainable over pieces.
pub fn crc32_update(prev: u32, data: &[u8]) -> u32 {
    let tbl = crc32_table();
    let mut crc = !prev;
    for &b in data {
        crc = (crc >> 8) ^ tbl[((crc ^ (b as u32)) & 0xFF) as usize];
    }
    !crc
}

// ── reentrant locks ─────────────────────────────────────────────────────────

pub struct ReLock {
    state: Mutex<(Option<ThreadId>, usize)>,
    cv: Condvar,
}

impl ReLock {
    fn acquire(&self) {
        let me = std::thread::current().id();
        let mut st = self.state.lock().unwrap();
        loop {
            match st.0 {
                None => {
                    *st = (Some(me), 1);
                    return;
                }
                Some(owner) if owner == me => {
                    st.1 += 1;
                    return;
                }
                Some(_) => st = self.cv.wait(st).unwrap(),
            }
        }
    }

    fn release(&self) {
        let mut st = self.state.lock().unwrap();
        st.1 = st.1.saturating_sub(1);
        if st.1 == 0 {
            st.0 = None;
            self.cv.notify_one();
        }
    }
}

fn locks() -> &'static RwLock<HashMap<u64, Arc<ReLock>>> {
    static LOCKS: OnceLock<RwLock<HashMap<u64, Arc<ReLock>>>> = OnceLock::new();
    LOCKS.get_or_init(|| RwLock::new(HashMap::new()))
}

/// A new reentrant lock handle (`ec.runtime.process/lock`).
pub fn new_lock() -> Value {
    let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
    locks().write().unwrap().insert(
        id,
        Arc::new(ReLock { state: Mutex::new((None, 0)), cv: Condvar::new() }),
    );
    Value::reference(id)
}

/// Run `f` while holding the lock (`ec.runtime.process/with-lock`). The lock
/// is released on every exit, including errors and non-local exits.
pub fn with_lock<R>(lock: &Value, f: impl FnOnce() -> Result<R, String>) -> Result<R, String> {
    let id = lock.as_ref_id().ok_or("ec.runtime.process/with-lock expects a lock")?;
    let l = locks()
        .read()
        .unwrap()
        .get(&id)
        .cloned()
        .ok_or("ec.runtime.process/with-lock: unknown lock")?;
    struct Guard(Arc<ReLock>);
    impl Drop for Guard {
        fn drop(&mut self) {
            self.0.release();
        }
    }
    l.acquire();
    let _g = Guard(l);
    f()
}

// ── dispatch ────────────────────────────────────────────────────────────────

pub fn dispatch(
    rt: &crate::macro_eval::EvalRuntime,
    name: &str,
    args: &[Value],
) -> Result<Option<Value>, String> {
    let v = match name {
        "ec.io.fd/open" => {
            let raw = crate::host_ec::value_to_string_loose(args.first().ok_or("ec.io.fd/open expects a path")?);
            let path = crate::host_ec::resolve_realm_fs_path(rt, &raw, name)?;
            let mode = args
                .get(1)
                .and_then(|v| v.as_atom())
                .map(crate::value::atom_name)
                .unwrap_or_else(|| "read".to_string());
            let mut o = OpenOptions::new();
            match mode.as_str() {
                "read" => o.read(true),
                "rw" => o.read(true).write(true).create(true),
                "replace" => o.read(true).write(true).create(true).truncate(true),
                other => return Err(format!("ec.io.fd/open: unknown mode :{other} (:read :rw :replace)")),
            };
            let file = o.open(&path).map_err(|e| io_err(&format!("ec.io.fd/open({path})"), e))?;
            let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
            fds().write().unwrap().insert(id, Arc::new(Fd { file: Mutex::new(file) }));
            Value::reference(id)
        }
        "ec.io.fd/close" => {
            if let Some(id) = args.first().and_then(|v| v.as_ref_id()) {
                fds().write().unwrap().remove(&id);
            }
            Value::keyword("ok")
        }
        "ec.io.fd/open?" => {
            let open = args
                .first()
                .and_then(|v| v.as_ref_id())
                .map(|id| fds().read().unwrap().contains_key(&id))
                .unwrap_or(false);
            Value::bool(open)
        }
        "ec.io.fd/try-lock" => {
            // Exclusive advisory lock. `false` means another open file
            // description holds it; any other failure is an error.
            let fd = fd_of(name, args.first())?;
            let f = fd.file.lock().unwrap();
            match f.try_lock() {
                Ok(()) => Value::bool(true),
                Err(std::fs::TryLockError::WouldBlock) => Value::bool(false),
                Err(std::fs::TryLockError::Error(e)) => return Err(io_err(name, e)),
            }
        }
        "ec.io.fd/size" => {
            let fd = fd_of(name, args.first())?;
            let f = fd.file.lock().unwrap();
            Value::int(f.metadata().map_err(|e| io_err(name, e))?.len() as i64)
        }
        "ec.io.fd/pread" => {
            let fd = fd_of(name, args.first())?;
            let off = int_arg(name, args, 1)?;
            let len = int_arg(name, args, 2)? as usize;
            let f = fd.file.lock().unwrap();
            let mut buf = vec![0u8; len];
            let mut got = 0usize;
            while got < len {
                match f.read_at(&mut buf[got..], off + got as u64) {
                    Ok(0) => break,
                    Ok(n) => got += n,
                    Err(e) if e.kind() == std::io::ErrorKind::Interrupted => {}
                    Err(e) => return Err(io_err(name, e)),
                }
            }
            buf.truncate(got);
            Value::bytes(&buf)
        }
        "ec.io.fd/append" => {
            let fd = fd_of(name, args.first())?;
            let data = args.get(1).ok_or("ec.io.fd/append expects bytes")?;
            let mut f = fd.file.lock().unwrap();
            let end = f.seek(SeekFrom::End(0)).map_err(|e| io_err(name, e))?;
            let n = crate::host_ec::with_value_bytes(data, |b| f.write_all(b).map(|_| b.len()))
                .map_err(|e| io_err(name, e))?;
            Value::int((end + n as u64) as i64)
        }
        "ec.io.fd/sync" => {
            let fd = fd_of(name, args.first())?;
            let f = fd.file.lock().unwrap();
            f.sync_data().map_err(|e| io_err(name, e))?;
            Value::keyword("ok")
        }
        "ec.io.fd/sync-all" => {
            let fd = fd_of(name, args.first())?;
            let f = fd.file.lock().unwrap();
            f.sync_all().map_err(|e| io_err(name, e))?;
            Value::keyword("ok")
        }
        "ec.io.fd/truncate" => {
            let fd = fd_of(name, args.first())?;
            let len = int_arg(name, args, 1)?;
            let f = fd.file.lock().unwrap();
            f.set_len(len).map_err(|e| io_err(name, e))?;
            Value::keyword("ok")
        }
        "ec.data.bytes/crc32" => {
            let data = args.first().ok_or("ec.data.bytes/crc32 expects bytes")?;
            let prev = args.get(1).and_then(|v| v.as_int()).unwrap_or(0) as u32;
            Value::int(crate::host_ec::with_value_bytes(data, |b| crc32_update(prev, b)) as i64)
        }
        "ec.data.bytes/compare" => {
            // Byte order over strings and byte buffers alike: -1, 0 or 1.
            let a = args.first().ok_or("ec.data.bytes/compare expects two values")?;
            let b = args.get(1).ok_or("ec.data.bytes/compare expects two values")?;
            let ord = crate::host_ec::with_value_bytes(a, |x| crate::host_ec::with_value_bytes(b, |y| x.cmp(y)));
            Value::int(ord as i64)
        }
        "ec.runtime.process/lock" => new_lock(),
        _ => return Ok(None),
    };
    Ok(Some(v))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crc32_matches_zlib_and_chains() {
        assert_eq!(crc32_update(0, b"123456789"), 0xCBF4_3926);
        assert_eq!(crc32_update(crc32_update(0, b"1234"), b"56789"), 0xCBF4_3926);
    }

    #[test]
    fn relock_is_reentrant_and_released_on_error() {
        let l = new_lock();
        let r: Result<(), String> = with_lock(&l, || with_lock(&l, || Err("boom".into())));
        assert!(r.is_err());
        let ok = std::thread::spawn(move || with_lock(&l, || Ok(1))).join().unwrap();
        assert_eq!(ok, Ok(1));
    }
}
