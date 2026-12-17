//! Small OS kernel for Enchant libraries: file handles (`ec.io.fd/*`), CRC-32
//! (`ec.data.bytes/crc32`) and writer locks (`ec.system.process/lock`).
//!
//! These are the syscalls and the one checksum a durable store needs. The
//! store itself (`ec.data.durable`, WAL framing, snapshot format, merge
//! iteration, checkpoint) is Enchant source in `packages/ec/src/data/durable.ec`.

use crate::value::{HeapPayload, Value};
use std::fs::{File, OpenOptions};
use std::io::{Seek, SeekFrom, Write};
use std::os::unix::fs::{FileExt, OpenOptionsExt};
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::thread::ThreadId;

fn resource_kind(v: Option<&Value>) -> &'static str {
    match v {
        None => "missing",
        Some(val) if val.is_nil() => "nil",
        Some(val) if val.as_bool().is_some() => "boolean",
        Some(val) if val.as_int().is_some() => "integer",
        Some(val) if val.as_float().is_some() => "float",
        Some(val) if val.as_atom().is_some() => "keyword",
        Some(val) if val.as_symbol().is_some() => "symbol",
        Some(val) if val.is_map_like() => "map",
        Some(val) if val.is_atom_ref() => "atom",
        Some(val) => match val.as_heap().map(|h| &h.payload) {
            Some(HeapPayload::Vec(_)) => "vector",
            Some(HeapPayload::Str { .. }) => "string",
            Some(HeapPayload::Bytes { .. }) => "bytes",
            _ => "value",
        },
    }
}

fn resource<'a, T: Send + Sync + 'static>(op: &str, v: Option<&'a Value>) -> Result<&'a T, String> {
    match v.and_then(Value::as_heap).map(|h| &h.payload) {
        Some(HeapPayload::Resource(r)) => r
            .downcast_ref()
            .ok_or_else(|| format!("{op}: wrong resource type")),
        _ => Err(format!(
            "{op}: expected native resource (got {})",
            resource_kind(v)
        )),
    }
}

type Handle = Mutex<Option<Arc<File>>>;

fn fd_of(name: &str, v: Option<&Value>) -> Result<Arc<File>, String> {
    resource::<Handle>(name, v)?
        .lock()
        .unwrap()
        .clone()
        .ok_or_else(|| format!("{name}: closed file handle"))
}

fn int_arg(name: &str, args: &[Value], i: usize) -> Result<u64, String> {
    args.get(i)
        .and_then(|v| v.as_int())
        .filter(|n| *n >= 0)
        .map(|n| n as u64)
        .ok_or_else(|| format!("{name}: argument {i} must be a non-negative integer"))
}

/// Keep the operation alongside the original OS diagnostic.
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

struct ReLock {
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

fn new_lock() -> Value {
    Value::alloc(HeapPayload::Resource(Arc::new(ReLock {
        state: Mutex::new((None, 0)),
        cv: Condvar::new(),
    })))
}

// Nested transactions on the same thread may use the same handle.
// The resource belongs to the Enchant value, including across error exits.
pub fn with_lock<R>(lock: &Value, f: impl FnOnce() -> Result<R, String>) -> Result<R, String> {
    struct Guard<'a>(&'a ReLock);
    impl Drop for Guard<'_> {
        fn drop(&mut self) {
            self.0.release();
        }
    }
    let l = resource::<ReLock>("ec.system.process/with-lock", Some(lock))?;
    l.acquire();
    let _guard = Guard(l);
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
            let raw = crate::host_ec::value_to_string_loose(
                args.first().ok_or("ec.io.fd/open expects a path")?,
            );
            let path = crate::host_ec::resolve_realm_fs_path(rt, &raw, name)?;
            let mode = args
                .get(1)
                .and_then(|v| v.as_atom())
                .map(crate::value::atom_name)
                .unwrap_or_else(|| "read".to_string());
            let mut o = OpenOptions::new();
            o.mode(0o600);
            match mode.as_str() {
                "read" => o.read(true),
                "rw" => o.read(true).write(true).create(true),
                "replace" => o.read(true).write(true).create(true).truncate(true),
                other => {
                    return Err(format!(
                        "ec.io.fd/open: unknown mode :{other} (:read :rw :replace)"
                    ))
                }
            };
            let file = o
                .open(&path)
                .map_err(|e| io_err(&format!("ec.io.fd/open({path})"), e))?;
            Value::alloc(HeapPayload::Resource(Arc::new(Mutex::new(Some(Arc::new(
                file,
            ))))))
        }
        "ec.io.fd/close" => {
            resource::<Handle>(name, args.first())?.lock().unwrap().take();
            Value::keyword("ok")
        }
        "ec.io.fd/open?" => Value::bool(fd_of(name, args.first()).is_ok()),
        "ec.io.fd/try-lock" => {
            // Exclusive advisory lock. `false` means another open file
            // description holds it; any other failure is an error.
            let fd = fd_of(name, args.first())?;
            let f = &*fd;
            match f.try_lock() {
                Ok(()) => Value::bool(true),
                Err(std::fs::TryLockError::WouldBlock) => Value::bool(false),
                Err(std::fs::TryLockError::Error(e)) => return Err(io_err(name, e)),
            }
        }
        "ec.io.fd/size" => {
            let fd = fd_of(name, args.first())?;
            let f = &*fd;
            Value::int(f.metadata().map_err(|e| io_err(name, e))?.len() as i64)
        }
        "ec.io.fd/pread" => {
            let fd = fd_of(name, args.first())?;
            let off = int_arg(name, args, 1)?;
            let len = int_arg(name, args, 2)? as usize;
            let f = &*fd;
            if len > 64 * 1024 * 1024 {
                return Err("pread exceeds 64 MiB".into());
            }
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
        "ec.io.fd/write-at" => {
            let fd = fd_of(name, args.first())?;
            let off = int_arg(name, args, 1)?;
            let data = args.get(2).ok_or("ec.io.fd/write-at expects bytes")?;
            crate::host_ec::with_value_bytes(data, |b| fd.write_all_at(b, off))
                .map_err(|e| io_err(name, e))?;
            Value::keyword("ok")
        }
        "ec.io.fd/append" => {
            // Keep seek + write indivisible for users sharing this handle.
            let guard = resource::<Handle>(name, args.first())?.lock().unwrap();
            let fd = guard.as_ref().ok_or("append on closed file")?;
            let data = args.get(1).ok_or("ec.io.fd/append expects bytes")?;
            let mut f = fd.as_ref();
            let end = f.seek(SeekFrom::End(0)).map_err(|e| io_err(name, e))?;
            let n = crate::host_ec::with_value_bytes(data, |b| f.write_all(b).map(|_| b.len()))
                .map_err(|e| io_err(name, e))?;
            Value::int((end + n as u64) as i64)
        }
        "ec.io.fd/sync" => {
            let fd = fd_of(name, args.first())?;
            let f = &*fd;
            f.sync_data().map_err(|e| io_err(name, e))?;
            Value::keyword("ok")
        }
        "ec.io.fd/sync-all" => {
            let fd = fd_of(name, args.first())?;
            let f = &*fd;
            f.sync_all().map_err(|e| io_err(name, e))?;
            Value::keyword("ok")
        }
        "ec.io.fd/truncate" => {
            let fd = fd_of(name, args.first())?;
            let len = int_arg(name, args, 1)?;
            let f = &*fd;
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
            let a = args
                .first()
                .ok_or("ec.data.bytes/compare expects two values")?;
            let b = args
                .get(1)
                .ok_or("ec.data.bytes/compare expects two values")?;
            let ord = crate::host_ec::with_value_bytes(a, |x| {
                crate::host_ec::with_value_bytes(b, |y| x.cmp(y))
            });
            Value::int(ord as i64)
        }
        "ec.system.process/lock" | "ec.system.process/raw-lock" => new_lock(),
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
        assert_eq!(
            crc32_update(crc32_update(0, b"1234"), b"56789"),
            0xCBF4_3926
        );
    }

    #[test]
    fn lock_released_on_error() {
        let l = new_lock();
        let r: Result<(), String> = with_lock(&l, || with_lock(&l, || Err("boom".into())));
        assert!(r.is_err());
        let ok = std::thread::spawn(move || with_lock(&l, || Ok(1)))
            .join()
            .unwrap();
        assert_eq!(ok, Ok(1));
    }
}
