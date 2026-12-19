//! Enchant-Native Host Kernel (`ec.*`) — Zero External Crates.
//!
//! Provides the minimal, capability-shaped native OS/syscall/byte primitives for
//! Enchant (`ec.sys`, `ec.io.files`, `ec.str`, `ec.re`, `ec.data.json`, `ec.io.crypto`,
//! `ec.core.time`, `ec.table`, `ec.system.process`, `ec.io.net`).
//!
//! Higher-level path manipulation, `proc.server`/`proc.bus`/`proc.reg`, and
//! legacy BEAM/Elixir compatibility (`File/*`, `Path/*`, `String/*`, `Regex/*`,
//! `System/*`, `Process/*`, `ec.core.*`, `ets/*`, `gen_tcp/*`, `bl.json/*`) are
//! layered on top in pure Enchant (`runtime/library/ec/*.ec`).

pub use crate::civil_time::{datetime_map_from_unix, datetime_to_unix, parse_iso8601, strftime};
use crate::value::{atom_name, intern_atom, register_shape, AtomId, HeapPayload, ShapeId, Value};
use std::collections::{HashMap, VecDeque};
use std::fs::{self, OpenOptions};
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicI64, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock, RwLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};


// ============================================================================
// 1. Monotonic & Unique Counters + Process Global Registry
// ============================================================================

static PROCESS_START: OnceLock<Instant> = OnceLock::new();
static UNIQUE_COUNTER: AtomicI64 = AtomicI64::new(1);
static SCRIPT_ARGV: OnceLock<RwLock<Vec<String>>> = OnceLock::new();

pub fn init_process_clock() {
    let _ = PROCESS_START.get_or_init(Instant::now);
}

pub fn set_script_argv(argv: Vec<String>) {
    let lock = SCRIPT_ARGV.get_or_init(|| RwLock::new(Vec::new()));
    *lock.write().unwrap() = argv;
}

pub fn get_script_argv() -> Vec<String> {
    SCRIPT_ARGV
        .get_or_init(|| RwLock::new(Vec::new()))
        .read()
        .unwrap()
        .clone()
}

pub fn monotonic_ns() -> i64 {
    let start = PROCESS_START.get_or_init(Instant::now);
    start.elapsed().as_nanos() as i64
}

pub fn system_ns() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos() as i64
}

pub fn scale_ns(ns: i64, unit: &str) -> i64 {
    match unit {
        "second" | "seconds" => ns / 1_000_000_000,
        "millisecond" | "millisecond_utc" | "milliseconds" => ns / 1_000_000,
        "microsecond" | "microseconds" => ns / 1_000,
        "nanosecond" | "nanoseconds" | "native" => ns,
        _ => ns / 1_000_000,
    }
}

pub fn next_unique_int() -> i64 {
    UNIQUE_COUNTER.fetch_add(1, Ordering::Relaxed)
}

// ============================================================================
// 2. Zero-Dependency Pure-Rust SHA-256 + Base64 + Hex + Streaming Hasher
// ============================================================================

pub use crate::digest::{hex_encode, Sha256};

static HASH_STATES: OnceLock<Mutex<HashMap<u64, Sha256>>> = OnceLock::new();
static NEXT_HASH_ID: AtomicU64 = AtomicU64::new(1);



pub fn b64_encode(bytes: &[u8]) -> String {
    const TAB: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(((bytes.len() + 2) / 3) * 4);
    let mut i = 0;
    while i < bytes.len() {
        let b0 = bytes[i] as u32;
        let b1 = if i + 1 < bytes.len() { bytes[i + 1] as u32 } else { 0 };
        let b2 = if i + 2 < bytes.len() { bytes[i + 2] as u32 } else { 0 };
        let triple = (b0 << 16) | (b1 << 8) | b2;
        out.push(TAB[((triple >> 18) & 0x3f) as usize] as char);
        out.push(TAB[((triple >> 12) & 0x3f) as usize] as char);
        if i + 1 < bytes.len() {
            out.push(TAB[((triple >> 6) & 0x3f) as usize] as char);
        } else {
            out.push('=');
        }
        if i + 2 < bytes.len() {
            out.push(TAB[(triple & 0x3f) as usize] as char);
        } else {
            out.push('=');
        }
        i += 3;
    }
    out
}

pub fn b64_decode(s: &str) -> Result<Vec<u8>, String> {
    fn val(b: u8) -> Option<u8> {
        match b {
            b'A'..=b'Z' => Some(b - b'A'),
            b'a'..=b'z' => Some(b - b'a' + 26),
            b'0'..=b'9' => Some(b - b'0' + 52),
            b'+' | b'-' => Some(62),
            b'/' | b'_' => Some(63),
            _ => None,
        }
    }
    let clean: Vec<u8> = s
        .bytes()
        .filter(|b| !b.is_ascii_whitespace())
        .collect();
    let mut out = Vec::with_capacity(clean.len() * 3 / 4);
    let mut i = 0;
    while i < clean.len() {
        let c0 = *clean.get(i).unwrap_or(&b'=');
        let c1 = *clean.get(i + 1).unwrap_or(&b'=');
        let c2 = *clean.get(i + 2).unwrap_or(&b'=');
        let c3 = *clean.get(i + 3).unwrap_or(&b'=');
        let v0 = val(c0).ok_or_else(|| "invalid base64".to_string())? as u32;
        let v1 = val(c1).ok_or_else(|| "invalid base64".to_string())? as u32;
        let v2 = if c2 == b'=' { 0 } else { val(c2).ok_or("invalid base64")? as u32 };
        let v3 = if c3 == b'=' { 0 } else { val(c3).ok_or("invalid base64")? as u32 };
        let triple = (v0 << 18) | (v1 << 12) | (v2 << 6) | v3;
        out.push(((triple >> 16) & 0xff) as u8);
        if c2 != b'=' {
            out.push(((triple >> 8) & 0xff) as u8);
        }
        if c3 != b'=' {
            out.push((triple & 0xff) as u8);
        }
        i += 4;
    }
    Ok(out)
}

fn iolist_size_hint(v: &Value) -> usize {
    if v.is_nil() || v.is_empty_list() {
        return 0;
    }
    if v.is_short_str() {
        return v.short_str_bytes().1;
    }
    if v.as_int().is_some() {
        return 1;
    }
    if let Some(h) = v.as_heap() {
        match &h.payload {
            HeapPayload::Str { len, .. } | HeapPayload::Bytes { len, .. } => return *len as usize,
            HeapPayload::Vec(xs) => return xs.iter().map(iolist_size_hint).sum(),
            HeapPayload::Cons(hd, tl) => {
                let mut total = iolist_size_hint(hd);
                let mut cur = tl.clone();
                while let Some(ch) = cur.as_heap() {
                    if let HeapPayload::Cons(h2, t2) = &ch.payload {
                        total += iolist_size_hint(h2);
                        cur = t2.clone();
                    } else {
                        total += iolist_size_hint(&cur);
                        break;
                    }
                }
                return total;
            }
            _ => {}
        }
    }
    8
}

fn flatten_iolist(v: &Value, out: &mut Vec<u8>) {
    if v.is_nil() || v.is_empty_list() {
        return;
    }
    if v.is_short_str() {
        let (buf, len) = v.short_str_bytes();
        out.extend_from_slice(&buf[..len]);
        return;
    }
    if let Some(i) = v.as_int() {
        out.push((i & 0xFF) as u8);
        return;
    }
    if let Some(h) = v.as_heap() {
        match &h.payload {
            HeapPayload::Str { buf, start, len } | HeapPayload::Bytes { buf, start, len } => {
                out.extend_from_slice(&buf[*start as usize..(*start + *len) as usize]);
                return;
            }
            HeapPayload::Vec(xs) => {
                for x in xs { flatten_iolist(x, out); }
                return;
            }
            HeapPayload::Cons(_, _) => {
                let mut cur = v.clone();
                while let Some(ch) = cur.as_heap() {
                    if let HeapPayload::Cons(hd, tl) = &ch.payload {
                        flatten_iolist(hd, out);
                        cur = tl.clone();
                    } else {
                        flatten_iolist(&cur, out);
                        break;
                    }
                }
                return;
            }
            _ => {}
        }
    }
    out.extend_from_slice(value_to_string_loose(v).as_bytes());
}

/// Which program a runtime is running, as the runtime itself knows it:
/// `(tenant, entry)` per realm id, with a process-wide default for the
/// single-program case (`ec run app.ec`). This is what `gateway.client/rpc` states to
/// the API broker; Enchant code cannot set it.
static REALM_PROGRAMS: std::sync::OnceLock<Mutex<HashMap<u64, (String, String)>>> = std::sync::OnceLock::new();

fn realm_programs() -> &'static Mutex<HashMap<u64, (String, String)>> {
    REALM_PROGRAMS.get_or_init(|| Mutex::new(HashMap::new()))
}

pub fn set_realm_program(realm_id: u64, tenant: &str, entry: &Path) {
    let abs = if entry.is_absolute() {
        entry.to_path_buf()
    } else {
        std::env::current_dir().map(|c| c.join(entry)).unwrap_or_else(|_| entry.to_path_buf())
    };
    let abs = fs::canonicalize(&abs).unwrap_or(abs);
    realm_programs()
        .lock()
        .unwrap()
        .insert(realm_id, (tenant.to_string(), abs.to_string_lossy().into_owned()));
}

pub fn realm_program(realm_id: u64) -> Option<(String, String)> {
    let m = realm_programs().lock().unwrap();
    m.get(&realm_id).cloned().or_else(|| m.get(&u64::MAX).cloned())
}

/// The process-wide default program (realm id sentinel `u64::MAX`).
pub fn set_process_program(entry: &Path) {
    set_realm_program(u64::MAX, "main", entry);
}

/// Replace every lazy sequence inside an iolist with a realized vector.
fn realize_iolist(rt: &mut crate::macro_eval::EvalRuntime, v: &Value) -> Result<Value, String> {
    match v.payload_ref() {
        Some(HeapPayload::LazySeq(_)) | Some(HeapPayload::Cons(_, _)) => {
            let items = rt.seq_to_vec_forced(v)?;
            let mut out = Vec::with_capacity(items.len());
            for x in &items {
                out.push(realize_iolist(rt, x)?);
            }
            Ok(Value::vec(out))
        }
        Some(HeapPayload::Vec(xs)) if xs.iter().any(|x| matches!(x.payload_ref(), Some(HeapPayload::LazySeq(_)) | Some(HeapPayload::Cons(_, _)) | Some(HeapPayload::Vec(_)))) => {
            let xs = xs.clone();
            let mut out = Vec::with_capacity(xs.len());
            for x in &xs {
                out.push(realize_iolist(rt, x)?);
            }
            Ok(Value::vec(out))
        }
        _ => Ok(v.clone()),
    }
}

pub fn value_bytes(v: &Value) -> Vec<u8> {
    if let Some(s) = v.as_str_owned() {
        return s.into_bytes();
    }
    if let Some(h) = v.as_heap() {
        match &h.payload {
            HeapPayload::Bytes { buf, start, len } => {
                return buf[*start as usize..(*start + *len) as usize].to_vec();
            }
            HeapPayload::Vec(xs) => {
                let mut out = Vec::new();
                for x in xs {
                    if let Some(n) = x.as_int() {
                        if (0..=255).contains(&n) {
                            out.push(n as u8);
                        }
                    } else {
                        out.extend_from_slice(&value_bytes(x));
                    }
                }
                return out;
            }
            HeapPayload::Cons(_, _) => {
                let mut out = Vec::new();
                let mut cur = v.clone();
                while let Some(ch) = cur.as_heap() {
                    if let HeapPayload::Cons(hd, tl) = &ch.payload {
                        if let Some(n) = hd.as_int() {
                            if (0..=255).contains(&n) {
                                out.push(n as u8);
                            }
                        } else {
                            out.extend_from_slice(&value_bytes(hd));
                        }
                        cur = tl.clone();
                    } else {
                        break;
                    }
                }
                return out;
            }
            _ => {}
        }
    }
    if v.is_empty_list() {
        return Vec::new();
    }
    format!("{}", v).into_bytes()
}

pub fn value_to_string_loose(v: &Value) -> String {
    if let Some(s) = v.as_str_owned() {
        return s;
    }
    if let Some(h) = v.as_heap() {
        match &h.payload {
            HeapPayload::Bytes { buf, start, len } => {
                return String::from_utf8_lossy(&buf[*start as usize..(*start + *len) as usize])
                    .into_owned();
            }
            HeapPayload::Cons(_, _) => {
                // Erlang charlist support!
                let mut chars = String::new();
                let mut cur = v.clone();
                let mut ok = true;
                while !cur.is_empty_list() {
                    if let Some(ch) = cur.as_heap() {
                        if let HeapPayload::Cons(hd, tl) = &ch.payload {
                            if let Some(cp) = hd.as_int().and_then(|n| char::from_u32(n as u32)) {
                                chars.push(cp);
                                cur = tl.clone();
                                continue;
                            }
                        }
                    }
                    ok = false;
                    break;
                }
                if ok {
                    return chars;
                }
            }
            _ => {}
        }
    }
    if v.is_empty_list() {
        return String::new();
    }
    if let Some(a) = v.as_atom() {
        return atom_name(a);
    }
    format!("{}", v)
}

// ============================================================================
// 3. Zero-Dependency RFC 8259 JSON Encoder & Decoder (`ec.data.json/*`)
// ============================================================================

pub(crate) fn escape_json_str(s: &str, out: &mut String) {
    out.push('"');
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\x08' => out.push_str("\\b"),
            '\x0c' => out.push_str("\\f"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => {
                out.push_str(&format!("\\u{:04x}", c as u32));
            }
            c => out.push(c),
        }
    }
    out.push('"');
}

pub fn json_encode(v: &Value) -> Result<String, String> {
    let mut out = String::with_capacity(128);
    json_encode_into(v, &mut out)?;
    Ok(out)
}

fn json_encode_into(v: &Value, out: &mut String) -> Result<(), String> {
    if v.is_nil() {
        out.push_str("null");
        return Ok(());
    }
    if let Some(b) = v.as_bool() {
        out.push_str(if b { "true" } else { "false" });
        return Ok(());
    }
    if let Some(n) = v.as_int() {
        out.push_str(&n.to_string());
        return Ok(());
    }
    if let Some(f) = v.as_float() {
        if f.is_finite() {
            let s = format!("{}", f);
            out.push_str(&s);
        } else {
            out.push_str("null");
        }
        return Ok(());
    }
    if let Some(a) = v.as_atom() {
        escape_json_str(&atom_name(a), out);
        return Ok(());
    }
    if let Some(sym) = v.as_symbol() {
        escape_json_str(&atom_name(sym), out);
        return Ok(());
    }
    if let Some(s) = v.as_str_owned() {
        escape_json_str(&s, out);
        return Ok(());
    }
    if v.is_empty_list() {
        out.push_str("[]");
        return Ok(());
    }
    if let Some(h) = v.as_heap() {
        match &h.payload {
            HeapPayload::Int64(n) => {
                out.push_str(&n.to_string());
                return Ok(());
            }
            HeapPayload::BigInt(b) => {
                out.push_str(&format!("{}", b));
                return Ok(());
            }
            HeapPayload::Decimal(d) => {
                out.push_str(&format!("{}", d));
                return Ok(());
            }
            HeapPayload::Bytes { buf, start, len } => {
                let s = String::from_utf8_lossy(&buf[*start as usize..(*start + *len) as usize]);
                escape_json_str(&s, out);
                return Ok(());
            }
            HeapPayload::Vec(xs) => {
                out.push('[');
                for (i, x) in xs.iter().enumerate() {
                    if i > 0 { out.push(','); }
                    json_encode_into(x, out)?;
                }
                out.push(']');
                return Ok(());
            }
            HeapPayload::Set(n) => {
                let mut ps = Vec::with_capacity(n.count);
                n.collect_entries(&mut ps);
                out.push('[');
                for (i, (_, x)) in ps.iter().enumerate() {
                    if i > 0 { out.push(','); }
                    json_encode_into(x, out)?;
                }
                out.push(']');
                return Ok(());
            }
            HeapPayload::Tuple(xs) => {
                out.push('[');
                for (i, x) in xs.iter().enumerate() {
                    if i > 0 {
                        out.push(',');
                    }
                    json_encode_into(x, out)?;
                }
                out.push(']');
                return Ok(());
            }
            HeapPayload::Cons(_, _) => {
                out.push('[');
                let mut cur = v.clone();
                let mut first = true;
                while let Some(ch) = cur.as_heap() {
                    if let HeapPayload::Cons(hd, tl) = &ch.payload {
                        if !first {
                            out.push(',');
                        }
                        first = false;
                        json_encode_into(hd, out)?;
                        cur = tl.clone();
                    } else {
                        break;
                    }
                }
                out.push(']');
                return Ok(());
            }
            HeapPayload::ChampMap(_) | HeapPayload::ShapeMap { .. } => {
                let mut entries: Vec<(String, Value)> = v
                    .map_entries()
                    .into_iter()
                    .map(|(k, val)| {
                        let ks = if let Some(s) = k.as_str_owned() {
                            s
                        } else if let Some(a) = k.as_atom() {
                            atom_name(a)
                        } else if let Some(sym) = k.as_symbol() {
                            atom_name(sym)
                        } else {
                            format!("{}", k)
                        };
                        (ks, val)
                    })
                    .collect();
                entries.sort_by(|a, b| a.0.cmp(&b.0));
                out.push('{');
                for (i, (k, val)) in entries.iter().enumerate() {
                    if i > 0 {
                        out.push(',');
                    }
                    escape_json_str(k, out);
                    out.push(':');
                    json_encode_into(val, out)?;
                }
                out.push('}');
                return Ok(());
            }
            _ => {
                escape_json_str(&format!("{}", v), out);
                return Ok(());
            }
        }
    }
    out.push_str("null");
    Ok(())
}

struct JsonParser<'a> {
    source: &'a str,
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> JsonParser<'a> {
    fn new(s: &'a str) -> Self {
        Self {
            source: s,
            bytes: s.as_bytes(),
            pos: 0,
        }
    }

    fn skip_ws(&mut self) {
        while self.pos < self.bytes.len() {
            match self.bytes[self.pos] {
                b' ' | b'\t' | b'\r' | b'\n' => self.pos += 1,
                _ => break,
            }
        }
    }

    fn peek(&self) -> Option<u8> {
        self.bytes.get(self.pos).copied()
    }

    fn parse_val(&mut self) -> Result<Value, String> {
        self.skip_ws();
        let b = self.peek().ok_or_else(|| "unexpected EOF in JSON".to_string())?;
        match b {
            b'n' => {
                if self.bytes[self.pos..].starts_with(b"null") {
                    self.pos += 4;
                    Ok(Value::nil())
                } else {
                    Err("invalid JSON literal".into())
                }
            }
            b't' => {
                if self.bytes[self.pos..].starts_with(b"true") {
                    self.pos += 4;
                    Ok(Value::bool(true))
                } else {
                    Err("invalid JSON literal".into())
                }
            }
            b'f' => {
                if self.bytes[self.pos..].starts_with(b"false") {
                    self.pos += 5;
                    Ok(Value::bool(false))
                } else {
                    Err("invalid JSON literal".into())
                }
            }
            b'"' => Ok(Value::string(&self.parse_string()?)),
            b'[' => self.parse_array(),
            b'{' => self.parse_object(),
            b'-' | b'0'..=b'9' => self.parse_number(),
            c => Err(format!("unexpected JSON byte: '{}'", c as char)),
        }
    }

    fn parse_hex4(&mut self) -> Result<u16, String> {
        if self.pos + 4 > self.bytes.len() {
            return Err("truncated \\u escape".into());
        }
        let s = std::str::from_utf8(&self.bytes[self.pos..self.pos + 4])
            .map_err(|_| "invalid utf8 in \\u escape".to_string())?;
        self.pos += 4;
        u16::from_str_radix(s, 16).map_err(|_| format!("invalid hex escape: {}", s))
    }

    fn parse_string(&mut self) -> Result<String, String> {
        if self.peek() != Some(b'"') {
            return Err("expected '\"'".into());
        }
        self.pos += 1;
        let mut out = String::new();
        while self.pos < self.bytes.len() {
            let b = self.bytes[self.pos];
            if b == b'"' {
                self.pos += 1;
                return Ok(out);
            }
            if b == b'\\' {
                self.pos += 1;
                let esc = *self.bytes.get(self.pos).ok_or("unterminated escape")?;
                self.pos += 1;
                match esc {
                    b'"' => out.push('"'),
                    b'\\' => out.push('\\'),
                    b'/' => out.push('/'),
                    b'b' => out.push('\x08'),
                    b'f' => out.push('\x0c'),
                    b'n' => out.push('\n'),
                    b'r' => out.push('\r'),
                    b't' => out.push('\t'),
                    b'u' => {
                        let code = self.parse_hex4()?;
                        if (0xD800..=0xDBFF).contains(&code) {
                            if self.pos + 2 <= self.bytes.len()
                                && self.bytes[self.pos] == b'\\'
                                && self.bytes[self.pos + 1] == b'u'
                            {
                                self.pos += 2;
                                let low = self.parse_hex4()?;
                                if (0xDC00..=0xDFFF).contains(&low) {
                                    let combined = 0x10000
                                        + (((code as u32 - 0xD800) << 10) | (low as u32 - 0xDC00));
                                    if let Some(ch) = char::from_u32(combined) {
                                        out.push(ch);
                                        continue;
                                    }
                                }
                            }
                            out.push('\u{FFFD}');
                        } else if let Some(ch) = char::from_u32(code as u32) {
                            out.push(ch);
                        } else {
                            out.push('\u{FFFD}');
                        }
                    }
                    other => out.push(other as char),
                }
            } else if b < 0x80 {
                out.push(b as char);
                self.pos += 1;
            } else {
                // The input is already UTF-8. Check the cursor boundary
                // without validating the rest of the document again.
                let rem = self.source.get(self.pos..)
                    .ok_or_else(|| "invalid UTF-8 in JSON string".to_string())?;
                let ch = rem.chars().next().unwrap();
                out.push(ch);
                self.pos += ch.len_utf8();
            }
        }
        Err("unterminated JSON string".into())
    }

    fn parse_array(&mut self) -> Result<Value, String> {
        self.pos += 1; // '['
        let mut items = Vec::new();
        self.skip_ws();
        if self.peek() == Some(b']') {
            self.pos += 1;
            return Ok(Value::vec(items));
        }
        loop {
            items.push(self.parse_val()?);
            self.skip_ws();
            match self.peek() {
                Some(b',') => {
                    self.pos += 1;
                }
                Some(b']') => {
                    self.pos += 1;
                    return Ok(Value::vec(items));
                }
                _ => return Err("expected ',' or ']' in JSON array".into()),
            }
        }
    }

    fn parse_object(&mut self) -> Result<Value, String> {
        self.pos += 1; // '{'
        let mut map = Value::empty_map();
        self.skip_ws();
        if self.peek() == Some(b'}') {
            self.pos += 1;
            return Ok(map);
        }
        loop {
            self.skip_ws();
            let k = self.parse_string()?;
            self.skip_ws();
            if self.peek() != Some(b':') {
                return Err("expected ':' in JSON object".into());
            }
            self.pos += 1;
            let v = self.parse_val()?;
            map = map.map_assoc(Value::string(&k), v);
            self.skip_ws();
            match self.peek() {
                Some(b',') => {
                    self.pos += 1;
                }
                Some(b'}') => {
                    self.pos += 1;
                    return Ok(map);
                }
                _ => return Err("expected ',' or '}' in JSON object".into()),
            }
        }
    }

    fn parse_number(&mut self) -> Result<Value, String> {
        let start = self.pos;
        if self.peek() == Some(b'-') {
            self.pos += 1;
        }
        let mut is_float = false;
        while let Some(b) = self.peek() {
            match b {
                b'0'..=b'9' => self.pos += 1,
                b'.' | b'e' | b'E' => {
                    is_float = true;
                    self.pos += 1;
                }
                b'+' | b'-' if self.pos > start && matches!(self.bytes[self.pos - 1], b'e' | b'E') => {
                    self.pos += 1;
                }
                _ => break,
            }
        }
        let s = std::str::from_utf8(&self.bytes[start..self.pos])
            .map_err(|_| "invalid number utf8".to_string())?;
        if is_float {
            let f: f64 = s.parse().map_err(|_| format!("invalid JSON float: {}", s))?;
            Ok(Value::float(f))
        } else if let Ok(n) = s.parse::<i64>() {
            Ok(Value::int(n))
        } else if let Ok(bi) = crate::numeric::BigInt::parse_decimal(s) {
            Ok(Value::bigint(bi))
        } else {
            let f: f64 = s.parse().map_err(|_| format!("invalid JSON number: {}", s))?;
            Ok(Value::float(f))
        }
    }
}

pub fn json_decode(s: &str) -> Result<Value, String> {
    let mut p = JsonParser::new(s);
    let v = p.parse_val()?;
    p.skip_ws();
    if p.pos != p.bytes.len() {
        return Err(format!("trailing bytes in JSON at pos {}", p.pos));
    }
    Ok(v)
}

// ============================================================================
// 4. Zero-Dependency Regex Engine (`ec.re/*`)
// ============================================================================

#[derive(Clone, Debug)]
enum ReClassItem {
    Single(char),
    Range(char, char),
    Digit,
    NonDigit,
    Word,
    NonWord,
    Space,
    NonSpace,
}

#[derive(Clone, Debug)]
enum ReNode {
    Empty,
    Literal(char),
    Any,
    Class { negated: bool, items: Vec<ReClassItem> },
    StartLine,
    EndLine,
    StartText,
    EndText,
    WordBound(bool), // true = \b, false = \B
    Seq(Vec<ReNode>),
    Alt(Vec<ReNode>),
    Repeat { inner: Box<ReNode>, min: usize, max: Option<usize>, lazy: bool },
    Group { index: Option<usize>, inner: Box<ReNode>, case_insensitive: Option<bool>, dot_all: Option<bool>, multi_line: Option<bool> },
    LookAhead { positive: bool, inner: Box<ReNode> },
    LookBehind { positive: bool, inner: Box<ReNode> },
}

#[derive(Clone, Debug)]
pub struct EcRegex {
    pub pattern: String,
    root: ReNode,
    group_count: usize,
    case_insensitive: bool,
    multi_line: bool,
    dot_all: bool,
}

#[derive(Clone, Copy)]
struct ReFlags {
    ci: bool,
    ml: bool,
    dot_all: bool,
}

fn is_word_char(c: char) -> bool {
    c.is_ascii_alphanumeric() || c == '_'
}

fn match_char_ci(a: char, b: char, ci: bool) -> bool {
    if a == b {
        return true;
    }
    if ci {
        a.to_ascii_lowercase() == b.to_ascii_lowercase()
    } else {
        false
    }
}

fn match_class(c: char, negated: bool, items: &[ReClassItem], ci: bool) -> bool {
    let mut hit = false;
    for item in items {
        let m = match item {
            ReClassItem::Single(x) => match_char_ci(c, *x, ci),
            ReClassItem::Range(lo, hi) => {
                if ci {
                    let lc = c.to_ascii_lowercase();
                    let llo = lo.to_ascii_lowercase();
                    let lhi = hi.to_ascii_lowercase();
                    (lc >= llo && lc <= lhi) || (c >= *lo && c <= *hi)
                } else {
                    c >= *lo && c <= *hi
                }
            }
            ReClassItem::Digit => c.is_ascii_digit(),
            ReClassItem::NonDigit => !c.is_ascii_digit(),
            ReClassItem::Word => is_word_char(c),
            ReClassItem::NonWord => !is_word_char(c),
            ReClassItem::Space => c.is_whitespace(),
            ReClassItem::NonSpace => !c.is_whitespace(),
        };
        if m {
            hit = true;
            break;
        }
    }
    if negated { !hit } else { hit }
}

struct ReParser {
    chars: Vec<char>,
    pos: usize,
    groups: usize,
    flags: ReFlags,
}

impl ReParser {
    fn new(pat: &str) -> Self {
        let mut p = pat;
        loop {
            if let Some(rest) = p.strip_prefix("(*UTF8)")
                .or_else(|| p.strip_prefix("(*UTF)"))
                .or_else(|| p.strip_prefix("(*UCP)"))
                .or_else(|| p.strip_prefix("(*CRLF)"))
                .or_else(|| p.strip_prefix("(*LF)"))
                .or_else(|| p.strip_prefix("(*ANYCRLF)"))
            {
                p = rest;
            } else {
                break;
            }
        }
        Self {
            chars: p.chars().collect(),
            pos: 0,
            groups: 0,
            flags: ReFlags { ci: false, ml: false, dot_all: false },
        }
    }

    fn peek(&self) -> Option<char> {
        self.chars.get(self.pos).copied()
    }

    fn next(&mut self) -> Option<char> {
        let c = self.peek()?;
        self.pos += 1;
        Some(c)
    }

    fn parse_alt(&mut self) -> Result<ReNode, String> {
        let mut branches = vec![self.parse_seq()?];
        while self.peek() == Some('|') {
            self.pos += 1;
            branches.push(self.parse_seq()?);
        }
        if branches.len() == 1 {
            Ok(branches.pop().unwrap())
        } else {
            Ok(ReNode::Alt(branches))
        }
    }

    fn parse_seq(&mut self) -> Result<ReNode, String> {
        let mut nodes = Vec::new();
        while let Some(c) = self.peek() {
            if c == ')' || c == '|' {
                break;
            }
            if let Some(atom) = self.parse_atom()? {
                let node = self.parse_quantifier(atom)?;
                nodes.push(node);
            }
        }
        if nodes.is_empty() {
            Ok(ReNode::Empty)
        } else if nodes.len() == 1 {
            Ok(nodes.pop().unwrap())
        } else {
            Ok(ReNode::Seq(nodes))
        }
    }

    fn parse_quantifier(&mut self, inner: ReNode) -> Result<ReNode, String> {
        let Some(c) = self.peek() else { return Ok(inner); };
        let (min, max) = match c {
            '*' => { self.pos += 1; (0, None) }
            '+' => { self.pos += 1; (1, None) }
            '?' => { self.pos += 1; (0, Some(1)) }
            '{' => {
                let save = self.pos;
                self.pos += 1;
                if let Some((lo, hi)) = self.try_parse_braces() {
                    (lo, hi)
                } else {
                    self.pos = save;
                    return Ok(inner);
                }
            }
            _ => return Ok(inner),
        };
        let lazy = if self.peek() == Some('?') {
            self.pos += 1;
            true
        } else {
            false
        };
        Ok(ReNode::Repeat {
            inner: Box::new(inner),
            min,
            max,
            lazy,
        })
    }

    fn try_parse_braces(&mut self) -> Option<(usize, Option<usize>)> {
        let mut lo_s = String::new();
        while let Some(c) = self.peek() {
            if c.is_ascii_digit() {
                lo_s.push(c);
                self.pos += 1;
            } else {
                break;
            }
        }
        if lo_s.is_empty() {
            return None;
        }
        let lo: usize = lo_s.parse().ok()?;
        match self.peek() {
            Some('}') => {
                self.pos += 1;
                Some((lo, Some(lo)))
            }
            Some(',') => {
                self.pos += 1;
                if self.peek() == Some('}') {
                    self.pos += 1;
                    return Some((lo, None));
                }
                let mut hi_s = String::new();
                while let Some(c) = self.peek() {
                    if c.is_ascii_digit() {
                        hi_s.push(c);
                        self.pos += 1;
                    } else {
                        break;
                    }
                }
                if self.peek() == Some('}') && !hi_s.is_empty() {
                    self.pos += 1;
                    let hi: usize = hi_s.parse().ok()?;
                    Some((lo, Some(hi)))
                } else {
                    None
                }
            }
            _ => None,
        }
    }

    fn parse_escape_char(&mut self) -> Result<ReNode, String> {
        let esc = self.next().ok_or("trailing backslash in regex")?;
        Ok(match esc {
            'd' => ReNode::Class { negated: false, items: vec![ReClassItem::Digit] },
            'D' => ReNode::Class { negated: false, items: vec![ReClassItem::NonDigit] },
            'w' => ReNode::Class { negated: false, items: vec![ReClassItem::Word] },
            'W' => ReNode::Class { negated: false, items: vec![ReClassItem::NonWord] },
            's' => ReNode::Class { negated: false, items: vec![ReClassItem::Space] },
            'S' => ReNode::Class { negated: false, items: vec![ReClassItem::NonSpace] },
            'b' => ReNode::WordBound(true),
            'B' => ReNode::WordBound(false),
            'A' => ReNode::StartText,
            'z' | 'Z' => ReNode::EndText,
            'n' => ReNode::Literal('\n'),
            'r' => ReNode::Literal('\r'),
            't' => ReNode::Literal('\t'),
            'e' => ReNode::Literal('\x1b'),
            'x' => {
                if self.pos + 2 <= self.chars.len() {
                    let hex: String = self.chars[self.pos..self.pos + 2].iter().collect();
                    if let Ok(v) = u8::from_str_radix(&hex, 16) {
                        self.pos += 2;
                        return Ok(ReNode::Literal(v as char));
                    }
                }
                ReNode::Literal('x')
            }
            other => ReNode::Literal(other),
        })
    }

    fn parse_class(&mut self) -> Result<ReNode, String> {
        self.pos += 1; // '['
        let negated = if self.peek() == Some('^') {
            self.pos += 1;
            true
        } else {
            false
        };
        let mut items = Vec::new();
        let mut first = true;
        while let Some(c) = self.next() {
            if c == ']' && !first {
                return Ok(ReNode::Class { negated, items });
            }
            first = false;
            let item = if c == '\\' {
                let esc = self.next().ok_or("unterminated escape in [...]")?;
                match esc {
                    'd' => ReClassItem::Digit,
                    'D' => ReClassItem::NonDigit,
                    'w' => ReClassItem::Word,
                    'W' => ReClassItem::NonWord,
                    's' => ReClassItem::Space,
                    'S' => ReClassItem::NonSpace,
                    'n' => ReClassItem::Single('\n'),
                    'r' => ReClassItem::Single('\r'),
                    't' => ReClassItem::Single('\t'),
                    'e' => ReClassItem::Single('\x1b'),
                    'x' => {
                        if self.pos + 2 <= self.chars.len() {
                            let hex: String = self.chars[self.pos..self.pos + 2].iter().collect();
                            if let Ok(v) = u8::from_str_radix(&hex, 16) {
                                self.pos += 2;
                                ReClassItem::Single(v as char)
                            } else {
                                ReClassItem::Single('x')
                            }
                        } else {
                            ReClassItem::Single('x')
                        }
                    }
                    other => ReClassItem::Single(other),
                }
            } else {
                ReClassItem::Single(c)
            };
            if let ReClassItem::Single(lo) = item {
                if self.peek() == Some('-') && self.chars.get(self.pos + 1) != Some(&']') {
                    self.pos += 1; // '-'
                    if let Some(hi_raw) = self.next() {
                        let hi = if hi_raw == '\\' {
                            match self.next().unwrap_or(hi_raw) {
                                'n' => '\n',
                                'r' => '\r',
                                't' => '\t',
                                'e' => '\x1b',
                                'x' => {
                                    if self.pos + 2 <= self.chars.len() {
                                        let hex: String = self.chars[self.pos..self.pos + 2].iter().collect();
                                        if let Ok(v) = u8::from_str_radix(&hex, 16) {
                                            self.pos += 2;
                                            v as char
                                        } else {
                                            'x'
                                        }
                                    } else {
                                        'x'
                                    }
                                }
                                o => o,
                            }
                        } else {
                            hi_raw
                        };
                        items.push(ReClassItem::Range(lo, hi));
                        continue;
                    }
                }
            }
            items.push(item);
        }
        Err("unterminated character class [...]".into())
    }

    fn parse_atom(&mut self) -> Result<Option<ReNode>, String> {
        let Some(c) = self.peek() else { return Ok(None); };
        match c {
            '.' => { self.pos += 1; Ok(Some(ReNode::Any)) }
            '^' => { self.pos += 1; Ok(Some(ReNode::StartLine)) }
            '$' => { self.pos += 1; Ok(Some(ReNode::EndLine)) }
            '\\' => { self.pos += 1; Ok(Some(self.parse_escape_char()?)) }
            '[' => Ok(Some(self.parse_class()?)),
            '(' => {
                self.pos += 1;
                if self.peek() == Some('?') {
                    self.pos += 1;
                    if self.peek() == Some('=') || self.peek() == Some('!') {
                        let positive = self.next() == Some('=');
                        let inner = self.parse_alt()?;
                        if self.next() != Some(')') {
                            return Err("unterminated lookahead group".into());
                        }
                        return Ok(Some(ReNode::LookAhead {
                            positive,
                            inner: Box::new(inner),
                        }));
                    }
                    if self.peek() == Some('<')
                        && matches!(self.chars.get(self.pos + 1), Some('=') | Some('!'))
                    {
                        self.pos += 1;
                        let positive = self.next() == Some('=');
                        let inner = self.parse_alt()?;
                        if self.next() != Some(')') {
                            return Err("unterminated lookbehind group".into());
                        }
                        return Ok(Some(ReNode::LookBehind {
                            positive,
                            inner: Box::new(inner),
                        }));
                    }
                    if self.peek() == Some(':') {
                        self.pos += 1;
                        let inner = self.parse_alt()?;
                        if self.next() != Some(')') {
                            return Err("unterminated (?:...) group".into());
                        }
                        return Ok(Some(ReNode::Group {
                            index: None,
                            inner: Box::new(inner),
                            case_insensitive: None,
                            dot_all: None,
                            multi_line: None,
                        }));
                    }
                    // Inline flags (?i), (?m), (?s), (?i:...), (?u)
                    let mut ci = None;
                    let mut ml = None;
                    let mut ds = None;
                    let mut neg = false;
                    while let Some(fc) = self.peek() {
                        match fc {
                            '-' => { neg = true; self.pos += 1; }
                            'i' => { ci = Some(!neg); self.pos += 1; }
                            'm' => { ml = Some(!neg); self.pos += 1; }
                            's' => { ds = Some(!neg); self.pos += 1; }
                            'u' | 'U' | 'x' => { self.pos += 1; }
                            ':' => {
                                self.pos += 1;
                                let inner = self.parse_alt()?;
                                if self.next() != Some(')') {
                                    return Err("unterminated (?flags:...) group".into());
                                }
                                return Ok(Some(ReNode::Group {
                                    index: None,
                                    inner: Box::new(inner),
                                    case_insensitive: ci,
                                    dot_all: ds,
                                    multi_line: ml,
                                }));
                            }
                            ')' => {
                                self.pos += 1;
                                if let Some(v) = ci { self.flags.ci = v; }
                                if let Some(v) = ml { self.flags.ml = v; }
                                if let Some(v) = ds { self.flags.dot_all = v; }
                                return Ok(None);
                            }
                            _ => break,
                        }
                    }
                    // Fallback: ignore unsupported (?=...) prefix gracefully
                    let inner = self.parse_alt()?;
                    if self.peek() == Some(')') { self.pos += 1; }
                    return Ok(Some(inner));
                }
                self.groups += 1;
                let idx = self.groups;
                let inner = self.parse_alt()?;
                if self.next() != Some(')') {
                    return Err("unterminated (...) group".into());
                }
                Ok(Some(ReNode::Group {
                    index: Some(idx),
                    inner: Box::new(inner),
                    case_insensitive: None,
                    dot_all: None,
                    multi_line: None,
                }))
            }
            _ => {
                self.pos += 1;
                Ok(Some(ReNode::Literal(c)))
            }
        }
    }
}

impl EcRegex {
    pub fn compile(pattern: &str, opts: &str) -> Result<Self, String> {
        let mut p = ReParser::new(pattern);
        if opts.contains('i') { p.flags.ci = true; }
        if opts.contains('m') { p.flags.ml = true; }
        if opts.contains('s') { p.flags.dot_all = true; }
        let root = p.parse_alt()?;
        Ok(Self {
            pattern: pattern.to_string(),
            root,
            group_count: p.groups,
            case_insensitive: p.flags.ci,
            multi_line: p.flags.ml,
            dot_all: p.flags.dot_all,
        })
    }

    fn exec_at(
        &self,
        chars: &[char],
        start: usize,
    ) -> Option<(usize, Vec<Option<(usize, usize)>>)> {
        self.exec_from(chars, start, false)
    }

    fn exec_from(
        &self,
        chars: &[char],
        start: usize,
        whole: bool,
    ) -> Option<(usize, Vec<Option<(usize, usize)>>)> {
        let flags = ReFlags {
            ci: self.case_insensitive,
            ml: self.multi_line,
            dot_all: self.dot_all,
        };
        let mut caps = vec![None; self.group_count + 1];
        caps[0] = Some((start, start));
        let mut steps = 0usize;
        // Reject a partial path while alternation and repetition can still backtrack.
        let end = Self::eval_node(
            &self.root,
            chars,
            start,
            flags,
            &mut caps,
            &mut steps,
            &mut |end_pos, _, _| (!whole || end_pos == chars.len()).then_some(end_pos),
        )?;
        caps[0] = Some((start, end));
        Some((end, caps))
    }

    fn eval_node(
        node: &ReNode,
        chars: &[char],
        pos: usize,
        flags: ReFlags,
        caps: &mut Vec<Option<(usize, usize)>>,
        steps: &mut usize,
        cont: &mut dyn FnMut(usize, &mut Vec<Option<(usize, usize)>>, &mut usize) -> Option<usize>,
    ) -> Option<usize>
    {
        *steps += 1;
        if *steps > 200_000 {
            return None;
        }
        match node {
            ReNode::Empty => cont(pos, caps, steps),
            ReNode::Literal(c) => {
                if pos < chars.len() && match_char_ci(chars[pos], *c, flags.ci) {
                    cont(pos + 1, caps, steps)
                } else {
                    None
                }
            }
            ReNode::Any => {
                if pos < chars.len() && (flags.dot_all || chars[pos] != '\n') {
                    cont(pos + 1, caps, steps)
                } else {
                    None
                }
            }
            ReNode::Class { negated, items } => {
                if pos < chars.len() && match_class(chars[pos], *negated, items, flags.ci) {
                    cont(pos + 1, caps, steps)
                } else {
                    None
                }
            }
            ReNode::StartText => {
                if pos == 0 { cont(pos, caps, steps) } else { None }
            }
            ReNode::EndText => {
                if pos == chars.len() { cont(pos, caps, steps) } else { None }
            }
            ReNode::StartLine => {
                if pos == 0 || (flags.ml && chars[pos - 1] == '\n') {
                    cont(pos, caps, steps)
                } else {
                    None
                }
            }
            ReNode::EndLine => {
                if pos == chars.len() || (flags.ml && chars[pos] == '\n') {
                    cont(pos, caps, steps)
                } else {
                    None
                }
            }
            ReNode::WordBound(want_bound) => {
                let left = pos > 0 && is_word_char(chars[pos - 1]);
                let right = pos < chars.len() && is_word_char(chars[pos]);
                let is_b = left != right;
                if is_b == *want_bound { cont(pos, caps, steps) } else { None }
            }
            ReNode::Seq(items) => Self::eval_seq(items, 0, chars, pos, flags, caps, steps, cont),
            ReNode::Alt(branches) => {
                let saved = caps.clone();
                for b in branches {
                    *caps = saved.clone();
                    if let Some(res) = Self::eval_node(b, chars, pos, flags, caps, steps, cont) {
                        return Some(res);
                    }
                }
                *caps = saved;
                None
            }
            ReNode::Group { index, inner, case_insensitive, dot_all, multi_line } => {
                let mut nf = flags;
                if let Some(v) = case_insensitive { nf.ci = *v; }
                if let Some(v) = dot_all { nf.dot_all = *v; }
                if let Some(v) = multi_line { nf.ml = *v; }
                if let Some(idx) = *index {
                    let prev = caps[idx];
                    let res = Self::eval_node(inner, chars, pos, nf, caps, steps, &mut |end_pos, caps_inner, steps_inner| {
                        caps_inner[idx] = Some((pos, end_pos));
                        cont(end_pos, caps_inner, steps_inner)
                    });
                    if res.is_none() {
                        caps[idx] = prev;
                    }
                    res
                } else {
                    Self::eval_node(inner, chars, pos, nf, caps, steps, cont)
                }
            }
            ReNode::Repeat { inner, min, max, lazy } => {
                Self::eval_repeat(inner, *min, *max, *lazy, 0, chars, pos, flags, caps, steps, cont)
            }
            ReNode::LookAhead { positive, inner } => {
                let matched = match inner.as_ref() {
                    ReNode::Class { negated, items } => {
                        pos < chars.len() && match_class(chars[pos], *negated, items, flags.ci)
                    }
                    ReNode::Literal(c) => {
                        pos < chars.len() && match_char_ci(chars[pos], *c, flags.ci)
                    }
                    ReNode::Any => {
                        pos < chars.len() && (flags.dot_all || chars[pos] != '\n')
                    }
                    _ => {
                        let saved = caps.clone();
                        let m = Self::eval_node(inner, chars, pos, flags, caps, steps, &mut |end_pos, _, _| Some(end_pos)).is_some();
                        if !*positive || !m {
                            *caps = saved;
                        }
                        m
                    }
                };
                if matched == *positive {
                    cont(pos, caps, steps)
                } else {
                    None
                }
            }
            ReNode::LookBehind { positive, inner } => {
                let matched = match inner.as_ref() {
                    ReNode::Class { negated, items } => {
                        pos > 0 && match_class(chars[pos - 1], *negated, items, flags.ci)
                    }
                    ReNode::Literal(c) => {
                        pos > 0 && match_char_ci(chars[pos - 1], *c, flags.ci)
                    }
                    ReNode::Any => {
                        pos > 0 && (flags.dot_all || chars[pos - 1] != '\n')
                    }
                    _ => {
                        let saved = caps.clone();
                        let mut m = false;
                        let min_start = pos.saturating_sub(16);
                        for start in (min_start..=pos).rev() {
                            let mut tmp_caps = saved.clone();
                            let ok = Self::eval_node(inner, chars, start, flags, &mut tmp_caps, steps, &mut |end_pos, _, _| {
                                if end_pos == pos { Some(end_pos) } else { None }
                            }).is_some();
                            if ok {
                                m = true;
                                if *positive { *caps = tmp_caps; }
                                break;
                            }
                        }
                        if !m { *caps = saved; }
                        m
                    }
                };
                if matched == *positive {
                    cont(pos, caps, steps)
                } else {
                    None
                }
            }
        }
    }

    fn eval_seq(
        items: &[ReNode],
        idx: usize,
        chars: &[char],
        pos: usize,
        flags: ReFlags,
        caps: &mut Vec<Option<(usize, usize)>>,
        steps: &mut usize,
        cont: &mut dyn FnMut(usize, &mut Vec<Option<(usize, usize)>>, &mut usize) -> Option<usize>,
    ) -> Option<usize>
    {
        if idx >= items.len() {
            return cont(pos, caps, steps);
        }
        Self::eval_node(&items[idx], chars, pos, flags, caps, steps, &mut |next_pos, caps2, steps2| {
            Self::eval_seq(items, idx + 1, chars, next_pos, flags, caps2, steps2, cont)
        })
    }

    fn unwrap_single_atom(node: &ReNode, mut flags: ReFlags) -> Option<(&ReNode, ReFlags)> {
        let mut cur = node;
        loop {
            match cur {
                ReNode::Literal(_) | ReNode::Any | ReNode::Class { .. } => return Some((cur, flags)),
                ReNode::Group { index: None, inner, case_insensitive, dot_all, multi_line } => {
                    if let Some(v) = case_insensitive { flags.ci = *v; }
                    if let Some(v) = dot_all { flags.dot_all = *v; }
                    if let Some(v) = multi_line { flags.ml = *v; }
                    cur = inner;
                }
                ReNode::Seq(items) if items.len() == 1 => {
                    cur = &items[0];
                }
                _ => return None,
            }
        }
    }

    #[inline]
    fn match_single_atom(node: &ReNode, ch: char, flags: ReFlags) -> bool {
        match node {
            ReNode::Literal(c) => match_char_ci(ch, *c, flags.ci),
            ReNode::Any => flags.dot_all || ch != '\n',
            ReNode::Class { negated, items } => match_class(ch, *negated, items, flags.ci),
            _ => false,
        }
    }

    fn is_start_anchored(node: &ReNode, multi_line: bool) -> bool {
        match node {
            ReNode::StartText => true,
            ReNode::StartLine => !multi_line,
            ReNode::Seq(items) => items.first().map_or(false, |n| Self::is_start_anchored(n, multi_line)),
            ReNode::Group { inner, multi_line: ml, .. } => Self::is_start_anchored(inner, ml.unwrap_or(multi_line)),
            _ => false,
        }
    }

    fn eval_repeat(
        inner: &ReNode,
        min: usize,
        max: Option<usize>,
        lazy: bool,
        count: usize,
        chars: &[char],
        pos: usize,
        flags: ReFlags,
        caps: &mut Vec<Option<(usize, usize)>>,
        steps: &mut usize,
        cont: &mut dyn FnMut(usize, &mut Vec<Option<(usize, usize)>>, &mut usize) -> Option<usize>,
    ) -> Option<usize>
    {
        // Fast O(1)-stack iterative path for single-char atoms (Literal, Any, Class, and unwrapped non-capturing groups).
        if count == 0 {
            if let Some((atom, aflags)) = Self::unwrap_single_atom(inner, flags) {
                let avail = chars.len().saturating_sub(pos);
                let limit = max.map_or(avail, |m| m.min(avail));
                let mut matched = 0usize;
                while matched < limit && Self::match_single_atom(atom, chars[pos + matched], aflags) {
                    matched += 1;
                }
                if matched < min {
                    return None;
                }
                if lazy {
                    for k in min..=matched {
                        *steps += 1;
                        if *steps > 200_000 { return None; }
                        let saved = caps.clone();
                        if let Some(r) = cont(pos + k, caps, steps) {
                            return Some(r);
                        }
                        *caps = saved;
                    }
                    return None;
                } else {
                    for k in (min..=matched).rev() {
                        *steps += 1;
                        if *steps > 200_000 { return None; }
                        let saved = caps.clone();
                        if let Some(r) = cont(pos + k, caps, steps) {
                            return Some(r);
                        }
                        *caps = saved;
                    }
                    return None;
                }
            }
        }

        // Guard recursion depth for compound repeats so no input can ever overflow the thread stack.
        let can_more = max.map_or(true, |m| count < m) && count < 192;
        if lazy {
            if count >= min {
                let saved = caps.clone();
                if let Some(r) = cont(pos, caps, steps) {
                    return Some(r);
                }
                *caps = saved;
            }
            if can_more {
                return Self::eval_node(inner, chars, pos, flags, caps, steps, &mut |next_pos, caps2, steps2| {
                    if next_pos == pos && count >= min {
                        return None;
                    }
                    Self::eval_repeat(inner, min, max, lazy, count + 1, chars, next_pos, flags, caps2, steps2, cont)
                });
            }
            None
        } else {
            if can_more {
                let saved = caps.clone();
                if let Some(r) = Self::eval_node(inner, chars, pos, flags, caps, steps, &mut |next_pos, caps2, steps2| {
                    if next_pos == pos && count >= min {
                        return None;
                    }
                    Self::eval_repeat(inner, min, max, lazy, count + 1, chars, next_pos, flags, caps2, steps2, cont)
                }) {
                    return Some(r);
                }
                *caps = saved;
            }
            if count >= min {
                cont(pos, caps, steps)
            } else {
                None
            }
        }
    }

    pub fn is_match(&self, text: &str) -> bool {
        self.find_first(text).is_some()
    }

    pub fn find_first(&self, text: &str) -> Option<Vec<Option<String>>> {
        self.captures(text, false)
    }

    pub fn captures(&self, text: &str, whole: bool) -> Option<Vec<Option<String>>> {
        let chars: Vec<char> = text.chars().collect();
        let max_start = if whole || Self::is_start_anchored(&self.root, self.multi_line) { 0 } else { chars.len() };
        for start in 0..=max_start {
            if let Some((_, caps)) = self.exec_from(&chars, start, whole) {
                let out = caps
                    .into_iter()
                    .map(|c| c.map(|(a, b)| chars[a..b].iter().collect()))
                    .collect();
                return Some(out);
            }
        }
        None
    }

    pub fn find_first_spans(&self, text: &str) -> Option<Vec<Option<(usize, usize)>>> {
        let chars: Vec<char> = text.chars().collect();
        let mut byte_offs: Vec<usize> = text.char_indices().map(|(i, _)| i).collect();
        byte_offs.push(text.len());
        let max_start = if Self::is_start_anchored(&self.root, self.multi_line) { 0 } else { chars.len() };
        for start in 0..=max_start {
            if let Some((_, caps)) = self.exec_at(&chars, start) {
                let out = caps
                    .into_iter()
                    .map(|c| c.map(|(a, b)| (byte_offs[a], byte_offs[b] - byte_offs[a])))
                    .collect();
                return Some(out);
            }
        }
        None
    }

    pub fn scan(&self, text: &str) -> Vec<Vec<Option<String>>> {
        let chars: Vec<char> = text.chars().collect();
        let mut results = Vec::new();
        let mut i = 0;
        while i <= chars.len() {
            if let Some((end, caps)) = self.exec_at(&chars, i) {
                let row = caps
                    .into_iter()
                    .map(|c| c.map(|(a, b)| chars[a..b].iter().collect()))
                    .collect();
                results.push(row);
                i = if end > i { end } else { i + 1 };
            } else {
                i += 1;
            }
        }
        results
    }

    pub fn replace(&self, text: &str, replacement: &str, global: bool) -> String {
        let chars: Vec<char> = text.chars().collect();
        let mut out = String::with_capacity(text.len());
        let mut i = 0;
        while i <= chars.len() {
            if let Some((end, caps)) = self.exec_at(&chars, i) {
                // Expand \1 / $1 backreferences in replacement
                let rchars: Vec<char> = replacement.chars().collect();
                let mut r = 0;
                while r < rchars.len() {
                    if (rchars[r] == '\\' || rchars[r] == '$')
                        && r + 1 < rchars.len()
                        && rchars[r + 1].is_ascii_digit()
                    {
                        let idx = (rchars[r + 1] as u8 - b'0') as usize;
                        if let Some(Some((a, b))) = caps.get(idx) {
                            for &ch in &chars[*a..*b] {
                                out.push(ch);
                            }
                        }
                        r += 2;
                    } else if rchars[r] == '\\' && r + 1 < rchars.len() && rchars[r + 1] == '\\' {
                        out.push('\\');
                        r += 2;
                    } else {
                        out.push(rchars[r]);
                        r += 1;
                    }
                }
                if !global {
                    for &ch in &chars[end..] {
                        out.push(ch);
                    }
                    return out;
                }
                if end == i {
                    if i < chars.len() {
                        out.push(chars[i]);
                    }
                    i += 1;
                } else {
                    i = end;
                }
            } else {
                if i < chars.len() {
                    out.push(chars[i]);
                }
                i += 1;
            }
        }
        out
    }

    pub fn split(&self, text: &str, parts: Option<usize>) -> Vec<String> {
        self.split_opts(text, parts, false, false)
    }

    pub fn split_opts(
        &self,
        text: &str,
        parts: Option<usize>,
        include_captures: bool,
        trim: bool,
    ) -> Vec<String> {
        let chars: Vec<char> = text.chars().collect();
        let mut out = Vec::new();
        let mut last = 0;
        let mut i = 0;
        let mut splits = 0usize;
        while i <= chars.len() {
            if let Some(limit) = parts {
                if splits + 1 >= limit {
                    break;
                }
            }
            if let Some((end, caps)) = self.exec_at(&chars, i) {
                let seg: String = chars[last..i].iter().collect();
                if !trim || !seg.is_empty() {
                    out.push(seg);
                }
                if include_captures {
                    for g in caps.iter().skip(1) {
                        if let Some((gs, ge)) = g {
                            let cseg: String = chars[*gs..*ge].iter().collect();
                            if !trim || !cseg.is_empty() {
                                out.push(cseg);
                            }
                        }
                    }
                }
                splits += 1;
                last = end;
                i = if end > i { end } else { i + 1 };
            } else {
                i += 1;
            }
        }
        let tail: String = chars[last..].iter().collect();
        if !trim || !tail.is_empty() {
            out.push(tail);
        }
        out
    }
}

#[cfg(test)]
mod whole_regex_tests {
    use super::EcRegex;

    #[test]
    fn alternation_can_reconsider_a_successful_prefix() {
        let re = EcRegex::compile("(a|aa)", "").unwrap();
        assert_eq!(re.find_first("aa").unwrap()[1].as_deref(), Some("a"));
        assert_eq!(re.captures("aa", true).unwrap()[1].as_deref(), Some("aa"));
        assert!(re.captures("ba", true).is_none());
        assert!(re.captures("aaa", true).is_none());
        assert!(re.is_match("ba"));
    }

    #[test]
    fn reluctant_repetition_includes_the_last_character() {
        let re = EcRegex::compile("(.*?)([0-9]+)?", "").unwrap();
        let groups = re.captures("λβ12", true).unwrap();
        assert_eq!(groups[1].as_deref(), Some("λβ"));
        assert_eq!(groups[2].as_deref(), Some("12"));
        assert_eq!(re.captures("", true).unwrap()[0].as_deref(), Some(""));
        assert_eq!(re.find_first("λβ12").unwrap()[0].as_deref(), Some(""));
    }

    #[test]
    fn full_match_boundary_is_independent_of_line_mode() {
        let re = EcRegex::compile("(?m)^a$", "").unwrap();
        assert!(re.is_match("a\nb"));
        assert!(re.captures("a\nb", true).is_none());
        assert!(re.captures("b\na", true).is_none());
        assert!(re.captures("a", true).is_some());
    }
}

static REGEX_CACHE: OnceLock<RwLock<HashMap<String, Arc<EcRegex>>>> = OnceLock::new();

pub fn get_or_compile_regex(pat: &str, opts: &str) -> Result<Arc<EcRegex>, String> {
    let key = if opts.is_empty() {
        pat.to_string()
    } else {
        format!("{}\0{}", pat, opts)
    };
    let cache = REGEX_CACHE.get_or_init(|| RwLock::new(HashMap::new()));
    if let Some(re) = cache.read().unwrap().get(&key) {
        return Ok(Arc::clone(re));
    }
    let compiled = Arc::new(EcRegex::compile(pat, opts)?);
    let mut w = cache.write().unwrap();
    if w.len() < 4096 {
        w.insert(key, Arc::clone(&compiled));
    }
    Ok(compiled)
}

// ============================================================================
// 6. Concurrent Named In-Memory Tables (`ec.table/*` -> ETS equivalent)
// ============================================================================

pub struct TableStore {
    tables: RwLock<HashMap<(u64, AtomId), Arc<RwLock<std::collections::BTreeMap<crate::value::OrdValue, Value>>>>>,
}

impl TableStore {
    fn new() -> Self {
        Self { tables: RwLock::new(HashMap::new()) }
    }

    pub fn create(&self, realm_id: u64, name: AtomId) -> AtomId {
        if self.tables.read().unwrap().contains_key(&(realm_id, name)) {
            return name;
        }
        let mut w = self.tables.write().unwrap();
        w.entry((realm_id, name))
            .or_insert_with(|| Arc::new(RwLock::new(std::collections::BTreeMap::new())));
        name
    }

    pub fn create_anon(&self, realm_id: u64, hint: &str) -> AtomId {
        let id = next_unique_int();
        let nm = intern_atom(&format!("__ec_tid_{}_{}", hint, id));
        let mut w = self.tables.write().unwrap();
        w.insert((realm_id, nm), Arc::new(RwLock::new(std::collections::BTreeMap::new())));
        nm
    }

    pub fn drop_table(&self, realm_id: u64, name: AtomId) -> bool {
        self.tables.write().unwrap().remove(&(realm_id, name)).is_some()
    }

    pub fn reap_realm(&self, realm_id: u64) -> usize {
        if realm_id == 0 {
            return 0;
        }
        let mut w = self.tables.write().unwrap();
        let before = w.len();
        w.retain(|&(rid, _), _| rid != realm_id);
        before - w.len()
    }

    pub fn clear(&self, realm_id: u64, name: AtomId) -> bool {
        if let Some(t) = self.tables.read().unwrap().get(&(realm_id, name)).cloned() {
            t.write().unwrap().clear();
            true
        } else {
            false
        }
    }

    pub fn size(&self, realm_id: u64, name: AtomId) -> Option<usize> {
        let t = self.tables.read().unwrap().get(&(realm_id, name)).cloned()?;
        let sz = t.read().unwrap().len();
        Some(sz)
    }

    pub fn whereis(&self, realm_id: u64, name: AtomId) -> Option<AtomId> {
        if self.tables.read().unwrap().contains_key(&(realm_id, name)) {
            Some(name)
        } else {
            None
        }
    }

    pub fn get(&self, realm_id: u64, name: AtomId, key: &Value) -> Option<Value> {
        let tab = self.tables.read().unwrap().get(&(realm_id, name)).cloned()?;
        let x = tab.read().unwrap().get(&crate::value::OrdValue(key.clone())).cloned();
        x
    }

    pub fn put(&self, realm_id: u64, name: AtomId, key: Value, val: Value) -> bool {
        let tab = self.tables.read().unwrap().get(&(realm_id, name)).cloned();
        if let Some(t) = tab {
            t.write().unwrap().insert(crate::value::OrdValue(key), val);
            true
        } else {
            false
        }
    }

    pub fn put_new(&self, realm_id: u64, name: AtomId, key: Value, val: Value) -> bool {
        let tab = self.tables.read().unwrap().get(&(realm_id, name)).cloned();
        if let Some(t) = tab {
            let mut g = t.write().unwrap();
            let ok = crate::value::OrdValue(key);
            if g.contains_key(&ok) {
                false
            } else {
                g.insert(ok, val);
                true
            }
        } else {
            false
        }
    }

    fn take(&self, realm_id: u64, name: AtomId, key: &Value, expected: Option<&Value>) -> Option<Value> {
        let tab = self.tables.read().unwrap().get(&(realm_id, name)).cloned()?;
        let mut rows = tab.write().unwrap();
        let k = crate::value::OrdValue(key.clone());
        if let Some(want) = expected {
            if crate::value::OrdValue(rows.get(&k)?.clone()) != crate::value::OrdValue(want.clone()) {
                return None;
            }
        }
        rows.remove(&k)
    }

    pub fn delete(&self, realm_id: u64, name: AtomId, key: &Value) -> bool {
        self.take(realm_id, name, key, None).is_some()
    }

    pub fn first_key(&self, realm_id: u64, name: AtomId) -> Option<Value> {
        let tab = self.tables.read().unwrap().get(&(realm_id, name)).cloned()?;
        let g = tab.read().unwrap();
        g.keys().next().map(|k| k.0.clone())
    }

    pub fn last_key(&self, realm_id: u64, name: AtomId) -> Option<Value> {
        let tab = self.tables.read().unwrap().get(&(realm_id, name)).cloned()?;
        let g = tab.read().unwrap();
        g.keys().next_back().map(|k| k.0.clone())
    }

    pub fn next_key(&self, realm_id: u64, name: AtomId, key: &Value) -> Option<Value> {
        use std::ops::Bound;
        let tab = self.tables.read().unwrap().get(&(realm_id, name)).cloned()?;
        let g = tab.read().unwrap();
        let k = crate::value::OrdValue(key.clone());
        g.range((Bound::Excluded(k), Bound::Unbounded)).next().map(|(nk, _)| nk.0.clone())
    }

    pub fn prev_key(&self, realm_id: u64, name: AtomId, key: &Value) -> Option<Value> {
        use std::ops::Bound;
        let tab = self.tables.read().unwrap().get(&(realm_id, name)).cloned()?;
        let g = tab.read().unwrap();
        let k = crate::value::OrdValue(key.clone());
        g.range((Bound::Unbounded, Bound::Excluded(k))).next_back().map(|(pk, _)| pk.0.clone())
    }

    pub fn entries(&self, realm_id: u64, name: AtomId) -> Vec<(Value, Value)> {
        if let Some(t) = self.tables.read().unwrap().get(&(realm_id, name)).cloned() {
            t.read().unwrap().iter().map(|(k, v)| (k.0.clone(), v.clone())).collect()
        } else {
            Vec::new()
        }
    }
}



pub struct JitConstHub {
    next_id: AtomicU64,
    cells: RwLock<HashMap<(u64, u64), Arc<crate::jit_cnp::GenPinnedConstant>>>,
}

impl JitConstHub {
    fn new() -> Self {
        Self {
            next_id: AtomicU64::new(1),
            cells: RwLock::new(HashMap::new()),
        }
    }

    pub fn create(&self, realm_id: u64, init: i64) -> u64 {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        self.cells
            .write()
            .unwrap()
            .insert((realm_id, id), Arc::new(crate::jit_cnp::GenPinnedConstant::new(init)));
        id
    }

    pub fn get(&self, realm_id: u64, id: u64) -> Option<Arc<crate::jit_cnp::GenPinnedConstant>> {
        self.cells.read().unwrap().get(&(realm_id, id)).cloned()
    }

    pub fn reap_realm(&self, realm_id: u64) {
        if realm_id != 0 {
            self.cells.write().unwrap().retain(|&(rid, _), _| rid != realm_id);
        }
    }
}

static JIT_CONST_HUB: OnceLock<JitConstHub> = OnceLock::new();
pub fn jit_const_hub() -> &'static JitConstHub {
    JIT_CONST_HUB.get_or_init(JitConstHub::new)
}

pub struct DbspHub {
    next_id: AtomicU64,
    views: RwLock<HashMap<(u64, u64), Mutex<crate::reactive::dbsp::DbspJoinSum>>>,
}

impl DbspHub {
    fn new() -> Self {
        Self {
            next_id: AtomicU64::new(1),
            views: RwLock::new(HashMap::new()),
        }
    }

    pub fn create(&self, realm_id: u64) -> u64 {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        self.views
            .write()
            .unwrap()
            .insert((realm_id, id), Mutex::new(crate::reactive::dbsp::DbspJoinSum::new()));
        id
    }

    pub fn drop_view(&self, realm_id: u64, id: u64) -> bool {
        self.views.write().unwrap().remove(&(realm_id, id)).is_some()
    }

    pub fn reap_realm(&self, realm_id: u64) -> usize {
        if realm_id == 0 {
            return 0;
        }
        let mut w = self.views.write().unwrap();
        let before = w.len();
        w.retain(|&(rid, _), _| rid != realm_id);
        before - w.len()
    }
}

static DBSP_HUB: OnceLock<DbspHub> = OnceLock::new();
pub fn dbsp_hub() -> &'static DbspHub {
    DBSP_HUB.get_or_init(DbspHub::new)
}

static TABLES: OnceLock<TableStore> = OnceLock::new();
pub fn tables() -> &'static TableStore {
    TABLES.get_or_init(TableStore::new)
}

// ============================================================================
// 7. Actors, Mailboxes, Monitors, Timers, OS Ports & AF_UNIX/TCP Sockets
// ============================================================================

/// Phase 1: Tag-Indexed FIFO Mailbox Queue (O(1) selective receive for tagged tuples/vecs,
/// zero Vec-clone snapshots on receive, exact FIFO ordering preserved via monotonic seq_id!).
pub struct IndexedMailboxQueue {
    next_seq: u64,
    items: VecDeque<(u64, Value)>,
    by_tag: HashMap<u32, VecDeque<u64>>, // head AtomId -> FIFO queue of seq_ids
}

impl IndexedMailboxQueue {
    fn new() -> Self {
        Self {
            next_seq: 1,
            items: VecDeque::new(),
            by_tag: HashMap::new(),
        }
    }

    #[inline]
    fn extract_head_atom(v: &Value) -> Option<u32> {
        let h = v.as_heap()?;
        match &h.payload {
            HeapPayload::Tuple(xs) => xs.first().and_then(|x| x.as_atom()).map(|a| a.0),
            HeapPayload::Vec(xs) => xs.first().and_then(|x| x.as_atom()).map(|a| a.0),
            _ => None,
        }
    }

    pub fn push_back(&mut self, msg: Value) {
        let seq = self.next_seq;
        self.next_seq += 1;
        if let Some(tag_id) = Self::extract_head_atom(&msg) {
            self.by_tag.entry(tag_id).or_default().push_back(seq);
        }
        self.items.push_back((seq, msg));
    }

    pub fn pop_front(&mut self) -> Option<Value> {
        let (seq, v) = self.items.pop_front()?;
        if let Some(tag_id) = Self::extract_head_atom(&v) {
            if let Some(q) = self.by_tag.get_mut(&tag_id) {
                while let Some(&front) = q.front() {
                    if front <= seq { q.pop_front(); } else { break; }
                }
                if q.is_empty() { self.by_tag.remove(&tag_id); }
            }
        }
        Some(v)
    }

    #[inline]
    pub fn len(&self) -> usize {
        self.items.len()
    }

    #[inline]
    pub fn is_empty(&self) -> bool {
        self.items.is_empty()
    }

    #[inline]
    pub fn get_at(&self, idx: usize) -> Option<(u64, Value)> {
        self.items.get(idx).map(|(s, v)| (*s, v.clone()))
    }

    /// Strictly O(1) bounded-batch candidate lookup for selective receive clauses!
    /// Takes at most `limit` oldest matching `(seq_id, Value)` entries >= `min_seq` in exact FIFO order,
    /// avoiding O(N^2) cloning when draining thousands of same-tag messages!
    /// Returns `(candidates, has_more_past_batch, next_seq_watermark)`.
    pub fn candidates_for_tags(&mut self, tags: &[u32], min_seq: u64, limit: usize) -> (Vec<(u64, Value)>, bool, u64) {
        let mut seqs: Vec<u64> = Vec::new();
        let mut has_more = false;
        for &t in tags {
            if let Some(q) = self.by_tag.get(&t) {
                // Binary search first entry >= min_seq inside sorted FIFO tag queue!
                let start = q.partition_point(|&s| s < min_seq);
                let take = (q.len().saturating_sub(start)).min(limit);
                if start + take < q.len() {
                    has_more = true;
                }
                for i in start..(start + take) {
                    seqs.push(q[i]);
                }
            }
        }
        if seqs.is_empty() {
            return (Vec::new(), false, self.next_seq);
        }
        seqs.sort_unstable();
        seqs.dedup();
        if seqs.len() > limit {
            seqs.truncate(limit);
            has_more = true;
        }
        let watermark = if has_more {
            seqs.last().copied().unwrap_or(min_seq) + 1
        } else {
            self.next_seq
        };
        let mut out = Vec::with_capacity(seqs.len());
        for s in seqs {
            if let Ok(pos) = self.items.binary_search_by_key(&s, |(sq, _)| *sq) {
                out.push((s, self.items[pos].1.clone()));
            }
        }
        (out, has_more, watermark)
    }

    pub fn remove_by_seq(&mut self, seq: u64) -> Option<Value> {
        let pos = self.items.binary_search_by_key(&seq, |(sq, _)| *sq).ok()?;
        let (_, v) = self.items.remove(pos)?;
        if let Some(tag_id) = Self::extract_head_atom(&v) {
            if let Some(q) = self.by_tag.get_mut(&tag_id) {
                q.retain(|&s| s != seq);
                if q.is_empty() { self.by_tag.remove(&tag_id); }
            }
        }
        Some(v)
    }

    pub fn next_seq(&self) -> u64 {
        self.next_seq
    }

    pub fn clear_and_shrink(&mut self) {
        self.items.clear();
        self.items.shrink_to_fit();
        self.by_tag.clear();
        self.by_tag.shrink_to_fit();
    }
}

pub struct Mailbox {
    io_leader: AtomicU64,
    last_wall_ms: AtomicI64,
    pub queue: Mutex<IndexedMailboxQueue>,
    pub cv: Condvar,
    pub alive: AtomicBool,
    pub kill_flag: AtomicBool,
    pub trap_exit: AtomicBool,
    pub realm_id: AtomicU64,
    pub links: Mutex<Vec<u64>>,
    pub monitors: Mutex<Vec<(u64, u64)>>, // (ref_id, watcher_pid)
    pub pdict: Mutex<HashMap<Value, Value>>,
}

impl Mailbox {
    fn new(realm_id: u64) -> Self {
        Self {
            io_leader: AtomicU64::new(0),
            last_wall_ms: AtomicI64::new(0),
            queue: Mutex::new(IndexedMailboxQueue::new()),
            cv: Condvar::new(),
            alive: AtomicBool::new(true),
            kill_flag: AtomicBool::new(false),
            trap_exit: AtomicBool::new(false),
            realm_id: AtomicU64::new(realm_id),
            links: Mutex::new(Vec::new()),
            monitors: Mutex::new(Vec::new()),
            pdict: Mutex::new(HashMap::new()),
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum PacketMode {
    Raw,
    Packet4,
    Line,
}

pub enum SocketInner {
    UnixListener(UnixListener),
    TcpListener(TcpListener),
    UnixStream { reader: Mutex<BufReader<UnixStream>>, writer: Mutex<UnixStream> },
    TcpStream { reader: Mutex<BufReader<TcpStream>>, writer: Mutex<TcpStream> },
    TlsStream { tls: Mutex<crate::tls_ec::TlsServerStream> },
}

pub struct SocketHandle {
    pub inner: SocketInner,
    pub packet: PacketMode,
    pub owner_pid: AtomicU64,
    pub pending: Mutex<Vec<u8>>,
    pub closed: std::sync::atomic::AtomicBool,
}

pub struct PortHandle {
    owner_pid: u64,
    pub stdin: Mutex<Option<std::process::ChildStdin>>,
    pub child: Mutex<Option<Child>>,
    pub packet: PacketMode,
}

pub struct ProcHub {
    next_pid: AtomicU64,
    next_ref: AtomicU64,
    next_sock: AtomicU64,
    next_port: AtomicU64,
    next_realm: AtomicU64,
    procs: RwLock<HashMap<u64, Arc<Mailbox>>>,
    monitors_by_ref: RwLock<HashMap<u64, u64>>, // ref_id -> target_pid for O(1) demonitor!
    names: RwLock<HashMap<(u64, AtomId), u64>>,
    aliases: RwLock<HashMap<u64, u64>>,
    sockets: RwLock<HashMap<u64, Arc<SocketHandle>>>,
    ports: RwLock<HashMap<u64, Arc<PortHandle>>>,
}

impl ProcHub {
    fn new() -> Self {
        let mut procs = HashMap::new();
        procs.insert(1, Arc::new(Mailbox::new(0)));
        Self {
            next_pid: AtomicU64::new(2),
            next_ref: AtomicU64::new(1),
            next_sock: AtomicU64::new(1),
            next_port: AtomicU64::new(1),
            next_realm: AtomicU64::new(1),
            procs: RwLock::new(procs),
            monitors_by_ref: RwLock::new(HashMap::new()),
            names: RwLock::new(HashMap::new()),
            aliases: RwLock::new(HashMap::new()),
            sockets: RwLock::new(HashMap::new()),
            ports: RwLock::new(HashMap::new()),
        }
    }

    pub fn alloc_realm_id(&self) -> u64 {
        self.next_realm.fetch_add(1, Ordering::Relaxed)
    }

    pub fn alloc_pid(&self) -> (u64, Arc<Mailbox>) {
        self.alloc_pid_in_realm(0)
    }

    pub fn alloc_pid_in_realm(&self, realm_id: u64) -> (u64, Arc<Mailbox>) {
        let pid = self.next_pid.fetch_add(1, Ordering::Relaxed);
        let mb = Arc::new(Mailbox::new(realm_id));
        self.procs.write().unwrap().insert(pid, Arc::clone(&mb));
        crate::runtime::flight_recorder::record(crate::runtime::flight_recorder::EVENT_SPAWN, pid as u32, realm_id as u16);
        (pid, mb)
    }

    pub fn live_count(&self) -> usize {
        self.procs.read().unwrap().len()
    }

    pub fn is_killed(&self, pid: u64) -> bool {
        self.mailbox(pid)
            .map(|mb| mb.kill_flag.load(Ordering::Acquire))
            .unwrap_or(false)
    }

    pub fn set_trap_exit(&self, pid: u64, flag: bool) -> bool {
        if let Some(mb) = self.mailbox(pid) {
            mb.trap_exit.swap(flag, Ordering::AcqRel)
        } else {
            false
        }
    }

    /// Bidirectional OTP link between `a` and `b`.
    pub fn link(&self, a: u64, b: u64) -> bool {
        if a == b {
            return true;
        }
        let (Some(mba), Some(mbb)) = (self.mailbox(a), self.mailbox(b)) else {
            // Target already dead -> notify `a` with noproc if trapping, else exit `a`
            if let Some(mba) = self.mailbox(a) {
                if mba.trap_exit.load(Ordering::Acquire) {
                    let msg = Value::tuple(vec![
                        Value::keyword("EXIT"),
                        Value::pid(b),
                        Value::keyword("noproc"),
                    ]);
                    self.send(&Value::pid(a), msg);
                } else {
                    self.finish_pid(a, Value::keyword("noproc"));
                }
            }
            return false;
        };
        if !mbb.alive.load(Ordering::Acquire) {
            if mba.trap_exit.load(Ordering::Acquire) {
                let msg = Value::tuple(vec![
                    Value::keyword("EXIT"),
                    Value::pid(b),
                    Value::keyword("noproc"),
                ]);
                self.send(&Value::pid(a), msg);
            } else {
                self.finish_pid(a, Value::keyword("noproc"));
            }
            return false;
        }
        {
            let mut la = mba.links.lock().unwrap();
            if !la.contains(&b) { la.push(b); }
        }
        {
            let mut lb = mbb.links.lock().unwrap();
            if !lb.contains(&a) { lb.push(a); }
        }
        true
    }

    pub fn unlink(&self, a: u64, b: u64) {
        if let Some(mba) = self.mailbox(a) {
            mba.links.lock().unwrap().retain(|&p| p != b);
        }
        if let Some(mbb) = self.mailbox(b) {
            mbb.links.lock().unwrap().retain(|&p| p != a);
        }
    }

    /// Ward structural reaping: terminates & reaps 100% of actors (even unlinked!) in `realm_id`
    /// plus disposes all realm-scoped acyclic TAG_ATOM_REF handles.
    pub fn reap_realm(&self, realm_id: u64) -> usize {
        if realm_id == 0 {
            return 0;
        }
        let pids: Vec<u64> = {
            let procs = self.procs.read().unwrap();
            procs
                .iter()
                .filter(|(_, mb)| mb.realm_id.load(Ordering::Acquire) == realm_id)
                .map(|(&pid, _)| pid)
                .collect()
        };
        let n = pids.len();
        for pid in pids {
            self.finish_pid(pid, Value::keyword("killed"));
        }
        realm_programs().lock().unwrap().remove(&realm_id);
        let _ = crate::value::dispose_realm_atoms(realm_id);
        let _ = tables().reap_realm(realm_id);
        {
            let mut names = self.names.write().unwrap();
            names.retain(|&(rid, _), _| rid != realm_id);
        }
        let _ = crate::web_ec::reap_pubsub_realm(realm_id);
        let _ = dbsp_hub().reap_realm(realm_id);
        jit_const_hub().reap_realm(realm_id);
        n
    }

    pub fn live_count_in_realm(&self, realm_id: u64) -> usize {
        self.procs
            .read()
            .unwrap()
            .values()
            .filter(|mb| mb.alive.load(Ordering::Acquire) && mb.realm_id.load(Ordering::Acquire) == realm_id)
            .count()
    }

    pub fn mailbox(&self, pid: u64) -> Option<Arc<Mailbox>> {
        self.procs.read().unwrap().get(&pid).cloned()
    }

    pub fn make_ref(&self) -> u64 {
        self.next_ref.fetch_add(1, Ordering::Relaxed)
    }

    pub fn make_alias(&self, pid: u64) -> u64 {
        let rid = self.make_ref();
        self.aliases.write().unwrap().insert(rid, pid);
        rid
    }

    pub fn remove_alias(&self, rid: u64) -> bool {
        self.aliases.write().unwrap().remove(&rid).is_some()
    }

    pub fn send(&self, target: &Value, msg: Value) -> Value {
        self.send_in_realm(0, target, msg)
    }

    pub fn send_in_realm(&self, realm_id: u64, target: &Value, msg: Value) -> Value {
        let pid = if let Some(p) = target.as_pid() {
            Some(p)
        } else if let Some(rid) = target.as_ref_id() {
            self.aliases.read().unwrap().get(&rid).copied()
        } else if let Some(a) = target.as_atom() {
            self.whereis_in_realm(realm_id, a)
        } else {
            None
        };
        if let Some(p) = pid {
            if let Some(mb) = self.mailbox(p) {
                {
                    let mut q = mb.queue.lock().unwrap();
                    q.push_back(msg.clone());
                    mb.cv.notify_all();
                }
                crate::runtime::fiber_sched::fiber_scheduler().notify_mailbox(p);
            }
        }
        msg
    }

    pub fn register(&self, name: AtomId, pid: u64) -> bool {
        self.register_in_realm(0, name, pid)
    }

    pub fn register_in_realm(&self, realm_id: u64, name: AtomId, pid: u64) -> bool {
        self.names.write().unwrap().insert((realm_id, name), pid);
        true
    }

    pub fn whereis(&self, name: AtomId) -> Option<u64> {
        self.whereis_in_realm(0, name)
    }

    pub fn whereis_in_realm(&self, realm_id: u64, name: AtomId) -> Option<u64> {
        let pid = self.names.read().unwrap().get(&(realm_id, name)).copied()?;
        if self.is_alive(pid) {
            Some(pid)
        } else {
            self.names.write().unwrap().remove(&(realm_id, name));
            None
        }
    }

    pub fn is_alive(&self, pid: u64) -> bool {
        self.mailbox(pid)
            .map(|mb| mb.alive.load(Ordering::Acquire))
            .unwrap_or(false)
    }

    pub fn monitor(&self, watcher: u64, target: u64) -> u64 {
        let r = self.make_ref();
        if let Some(mb) = self.mailbox(target) {
            if mb.alive.load(Ordering::Acquire) {
                mb.monitors.lock().unwrap().push((r, watcher));
                self.monitors_by_ref.write().unwrap().insert(r, target);
                return r;
            }
        }
        // Target already dead -> immediately send :DOWN
        let down = Value::tuple(vec![
            Value::keyword("DOWN"),
            Value::reference(r),
            Value::keyword("process"),
            Value::pid(target),
            Value::keyword("noproc"),
        ]);
        self.send(&Value::pid(watcher), down);
        r
    }

    /// Phase 1: Strictly O(1) demonitor via `monitors_by_ref` reverse index!
    pub fn demonitor(&self, ref_id: u64) {
        let target_opt = self.monitors_by_ref.write().unwrap().remove(&ref_id);
        if let Some(target) = target_opt {
            if let Some(mb) = self.mailbox(target) {
                let mut mons = mb.monitors.lock().unwrap();
                mons.retain(|(r, _)| *r != ref_id);
            }
        }
    }

    /// Exit/kill a process: sets `kill_flag` (preempts loops & wakes blocked `receive`),
    /// frees mailbox/queue/pdict, cleans O(1) monitor index, notifies monitors (:DOWN),
    /// and propagates bidirectional OTP links (`:EXIT` if trapping, else cascades exit!).
    pub fn finish_pid(&self, pid: u64, reason: Value) {
        let is_kill = reason.as_atom().map(atom_name).as_deref() == Some("kill");
        let is_normal = reason.as_atom().map(atom_name).as_deref() == Some("normal");
        // Unregister any names and aliases pointing to this pid
        {
            let mut names = self.names.write().unwrap();
            names.retain(|_, &mut p| p != pid);
        }
        {
            let mut aliases = self.aliases.write().unwrap();
            aliases.retain(|_, &mut p| p != pid);
        }
        crate::runtime::fiber_sched::fiber_scheduler().unregister_actor(pid);
        // Remove exited process from ProcHub so Mailbox, unread queue, and pdict are freed!
        let mb_opt = self.procs.write().unwrap().remove(&pid);
        if let Some(mb) = mb_opt {
            crate::runtime::flight_recorder::record(if is_kill { crate::runtime::flight_recorder::EVENT_KILL } else { crate::runtime::flight_recorder::EVENT_EXIT }, pid as u32, 0);
            mb.kill_flag.store(true, Ordering::Release);
            mb.alive.store(false, Ordering::Release);
            {
                let mut q = mb.queue.lock().unwrap();
                q.clear_and_shrink();
            }
            {
                let mut pd = mb.pdict.lock().unwrap();
                pd.clear();
                pd.shrink_to_fit();
            }
            mb.cv.notify_all();

            // Notify monitors (:DOWN) and clean O(1) reverse index
            let mons: Vec<(u64, u64)> = {
                let mut g = mb.monitors.lock().unwrap();
                std::mem::take(&mut *g)
            };
            if !mons.is_empty() {
                let mut mbr = self.monitors_by_ref.write().unwrap();
                for (r, _) in &mons {
                    mbr.remove(r);
                }
            }
            let effective_reason = if is_kill { Value::keyword("killed") } else { reason.clone() };
            for (r, watcher) in mons {
                let down = Value::tuple(vec![
                    Value::keyword("DOWN"),
                    Value::reference(r),
                    Value::keyword("process"),
                    Value::pid(pid),
                    effective_reason.clone(),
                ]);
                self.send(&Value::pid(watcher), down);
            }

            // Propagate bidirectional OTP links!
            let peers: Vec<u64> = {
                let mut lg = mb.links.lock().unwrap();
                std::mem::take(&mut *lg)
            };
            for peer in peers {
                if let Some(pmb) = self.mailbox(peer) {
                    pmb.links.lock().unwrap().retain(|&p| p != pid);
                    if !is_normal || is_kill {
                        if pmb.trap_exit.load(Ordering::Acquire) {
                            let exit_msg = Value::tuple(vec![
                                Value::keyword("EXIT"),
                                Value::pid(pid),
                                effective_reason.clone(),
                            ]);
                            self.send(&Value::pid(peer), exit_msg);
                        } else {
                            self.finish_pid(peer, effective_reason.clone());
                        }
                    }
                }
            }
        }
        maybe_trim_heap();
    }

    /// Schedule a delayed message on the single-thread hierarchical TimerService (0 OS threads per timer!).
    pub fn send_after(&self, target: Value, msg: Value, delay_ms: u64) -> u64 {
        let r = self.make_ref();
        crate::runtime::timing_wheel::timer_service().schedule(r, target, msg, delay_ms);
        r
    }

    /// Cancel a pending `send_after` timer in O(1).
    pub fn cancel_timer(&self, ref_id: u64) -> bool {
        crate::runtime::timing_wheel::timer_service().cancel(ref_id)
    }

    // ── Sockets (`ec.io.net/*`) ─────────────────────────────────────────

    pub fn insert_socket(&self, handle: SocketHandle) -> u64 {
        let id = self.next_sock.fetch_add(1, Ordering::Relaxed);
        self.sockets.write().unwrap().insert(id, Arc::new(handle));
        id
    }

    pub fn get_socket(&self, id: u64) -> Option<Arc<SocketHandle>> {
        self.sockets.read().unwrap().get(&id).cloned()
    }

    pub fn remove_socket(&self, id: u64) {
        self.sockets.write().unwrap().remove(&id);
    }

    // ── OS Ports (`ec.system.process/port-*`) ──────────────────────────────────

    pub fn open_port(
        &self,
        owner_pid: u64,
        exe: &str,
        args: &[String],
        packet: PacketMode,
    ) -> Result<u64, String> {
        let mut child = Command::new(exe)
            .args(args)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|e| format!("open_port({}): {}", exe, e))?;
        let stdin = child.stdin.take();
        let stdout = child.stdout.take();
        let port_id = self.next_port.fetch_add(1, Ordering::Relaxed);
        let handle = Arc::new(PortHandle {
            owner_pid,
            stdin: Mutex::new(stdin),
            child: Mutex::new(Some(child)),
            packet,
        });
        self.ports.write().unwrap().insert(port_id, Arc::clone(&handle));
        let port_val = Value::port(port_id);
        let owner_val = Value::pid(owner_pid);

        if let Some(mut out) = stdout {
            let h_clone = Arc::clone(&handle);
            std::thread::spawn(move || {
                match packet {
                    PacketMode::Packet4 => {
                        let mut len_buf = [0u8; 4];
                        while out.read_exact(&mut len_buf).is_ok() {
                            let n = u32::from_be_bytes(len_buf) as usize;
                            let mut payload = vec![0u8; n];
                            if out.read_exact(&mut payload).is_err() {
                                break;
                            }
                            let s = String::from_utf8_lossy(&payload).into_owned();
                            let msg = Value::vec(vec![
                                port_val.clone(),
                                Value::vec(vec![Value::keyword("data"), Value::string(&s)]),
                            ]);
                            procs().send(&owner_val, msg);
                        }
                    }
                    PacketMode::Line => {
                        let mut reader = BufReader::new(out);
                        let mut line = String::new();
                        loop {
                            line.clear();
                            match reader.read_line(&mut line) {
                                Ok(0) | Err(_) => break,
                                Ok(_) => {
                                    let trimmed = line.trim_end_matches(&['\r', '\n'][..]);
                                    let msg = Value::vec(vec![
                                        port_val.clone(),
                                        Value::vec(vec![
                                            Value::keyword("data"),
                                            Value::vec(vec![Value::keyword("eol"), Value::string(trimmed)]),
                                        ]),
                                    ]);
                                    procs().send(&owner_val, msg);
                                }
                            }
                        }
                    }
                    PacketMode::Raw => {
                        let mut buf = [0u8; 8192];
                        loop {
                            match out.read(&mut buf) {
                                Ok(0) | Err(_) => break,
                                Ok(n) => {
                                    let s = String::from_utf8_lossy(&buf[..n]).into_owned();
                                    let msg = Value::vec(vec![
                                        port_val.clone(),
                                        Value::vec(vec![Value::keyword("data"), Value::string(&s)]),
                                    ]);
                                    procs().send(&owner_val, msg);
                                }
                            }
                        }
                    }
                }
                let code = h_clone
                    .child
                    .lock()
                    .unwrap()
                    .as_mut()
                    .and_then(|c| c.wait().ok())
                    .and_then(|s| s.code())
                    .unwrap_or(0);
                let exit_msg = Value::vec(vec![
                    port_val.clone(),
                    Value::vec(vec![Value::keyword("exit_status"), Value::int(code as i64)]),
                ]);
                procs().send(&owner_val, exit_msg);
            });
        }
        Ok(port_id)
    }

    pub fn port_command(&self, port_id: u64, data: &[u8]) -> Result<(), String> {
        let h = self
            .ports
            .read()
            .unwrap()
            .get(&port_id)
            .cloned()
            .ok_or_else(|| "unknown port".to_string())?;
        let mut guard = h.stdin.lock().unwrap();
        let stdin = guard.as_mut().ok_or_else(|| "port stdin closed".to_string())?;
        if h.packet == PacketMode::Packet4 {
            let len = (data.len() as u32).to_be_bytes();
            stdin.write_all(&len).map_err(|e| e.to_string())?;
        }
        stdin.write_all(data).map_err(|e| e.to_string())?;
        stdin.flush().map_err(|e| e.to_string())?;
        Ok(())
    }

    pub fn port_close(&self, port_id: u64) {
        if let Some(h) = self.ports.write().unwrap().remove(&port_id) {
            *h.stdin.lock().unwrap() = None;
            if let Some(mut c) = h.child.lock().unwrap().take() {
                let _ = c.kill();
                let _ = c.wait();
            }
        }
    }
}

static PROCS: OnceLock<ProcHub> = OnceLock::new();
pub fn procs() -> &'static ProcHub {
    PROCS.get_or_init(ProcHub::new)
}

static HEAP_TRIM_COUNTER: AtomicU64 = AtomicU64::new(0);

#[cfg(all(target_os = "linux", target_env = "gnu"))]
unsafe extern "C" {
    fn mallopt(param: std::ffi::c_int, value: std::ffi::c_int) -> std::ffi::c_int;
    fn malloc_trim(pad: usize) -> std::ffi::c_int;
}

/// Bound glibc heap arenas & trim threshold at startup so multi-threaded actors
/// and per-request HTTP threads never accumulate hundreds of MB of idle arena pages.
pub fn init_allocator_tuning() {
    #[cfg(all(target_os = "linux", target_env = "gnu"))]
    unsafe {
        const M_TRIM_THRESHOLD: std::ffi::c_int = -1;
        const M_ARENA_MAX: std::ffi::c_int = -8;
        mallopt(M_ARENA_MAX, 2);
        mallopt(M_TRIM_THRESHOLD, 128 * 1024);
    }
}

/// Periodically return freed heap pages to the OS (amortized O(1) — every 64 exited actors/requests).
pub fn maybe_trim_heap() {
    #[cfg(all(target_os = "linux", target_env = "gnu"))]
    {
        let n = HEAP_TRIM_COUNTER.fetch_add(1, Ordering::Relaxed);
        if (n & 63) == 63 {
            unsafe {
                malloc_trim(0);
            }
        }
    }
}

// ============================================================================
// 8. AF_UNIX, TCP & Server-TLS Socket Operations (`ec.io.net/*`, `ec.tls/*`)
// ============================================================================

unsafe extern "C" {
    fn getsockopt(
        sockfd: std::ffi::c_int,
        level: std::ffi::c_int,
        optname: std::ffi::c_int,
        optval: *mut std::ffi::c_void,
        optlen: *mut u32,
    ) -> std::ffi::c_int;
    fn shutdown(sockfd: std::ffi::c_int, how: std::ffi::c_int) -> std::ffi::c_int;
    fn poll(fds: *mut PollFd, nfds: u64, timeout: std::ffi::c_int) -> std::ffi::c_int;
}

#[repr(C)]
struct PollFd {
    fd: std::ffi::c_int,
    events: i16,
    revents: i16,
}

fn socket_addr_to_tuple(addr: std::net::SocketAddr) -> Value {
    let ip_val = match addr.ip() {
        std::net::IpAddr::V4(v4) => {
            let o = v4.octets();
            Value::tuple(vec![
                Value::int(o[0] as i64),
                Value::int(o[1] as i64),
                Value::int(o[2] as i64),
                Value::int(o[3] as i64),
            ])
        }
        std::net::IpAddr::V6(v6) => {
            let segs = v6.segments();
            Value::tuple(segs.iter().map(|&x| Value::int(x as i64)).collect())
        }
    };
    Value::tuple(vec![ip_val, Value::int(addr.port() as i64)])
}

fn raw_bytes_to_value(bytes: Vec<u8>) -> Value {
    match std::str::from_utf8(&bytes) {
        Ok(s) => Value::string(s),
        Err(_) => Value::bytes(&bytes),
    }
}

fn new_socket_handle(inner: SocketInner, packet: PacketMode, owner_pid: u64) -> SocketHandle {
    SocketHandle {
        inner,
        packet,
        owner_pid: AtomicU64::new(owner_pid),
        pending: Mutex::new(Vec::new()),
        closed: std::sync::atomic::AtomicBool::new(false),
    }
}

fn parse_packet_mode(mode_val: Option<&Value>) -> PacketMode {
    let Some(v) = mode_val else { return PacketMode::Raw; };
    if let Some(n) = v.as_int() {
        if n == 4 {
            return PacketMode::Packet4;
        }
    }
    if let Some(a) = v.as_atom() {
        match atom_name(a).as_str() {
            "line" => return PacketMode::Line,
            "packet4" => return PacketMode::Packet4,
            _ => {}
        }
    }
    PacketMode::Raw
}

pub fn net_listen_unix(path: &str, packet: PacketMode, owner_pid: u64) -> Value {
    let _ = fs::remove_file(path);
    if let Some(parent) = Path::new(path).parent() {
        let _ = fs::create_dir_all(parent);
    }
    match UnixListener::bind(path) {
        Ok(listener) => {
            let id = procs().insert_socket(new_socket_handle(
                SocketInner::UnixListener(listener),
                packet,
                owner_pid,
            ));
            Value::tuple(vec![Value::keyword("ok"), Value::socket(id)])
        }
        Err(e) => Value::tuple(vec![Value::keyword("error"), Value::string(&e.to_string())]),
    }
}

pub fn net_listen_tcp(host: &str, port: u16, packet: PacketMode, owner_pid: u64) -> Value {
    match TcpListener::bind((host, port)) {
        Ok(listener) => {
            let id = procs().insert_socket(new_socket_handle(
                SocketInner::TcpListener(listener),
                packet,
                owner_pid,
            ));
            Value::tuple(vec![Value::keyword("ok"), Value::socket(id)])
        }
        Err(e) => Value::tuple(vec![Value::keyword("error"), Value::string(&e.to_string())]),
    }
}

pub fn net_accept(sock_id: u64, owner_pid: u64) -> Value {
    let Some(h) = procs().get_socket(sock_id) else {
        return Value::tuple(vec![Value::keyword("error"), Value::keyword("closed")]);
    };
    let packet = h.packet;
    match &h.inner {
        SocketInner::UnixListener(l) => match l.accept() {
            Ok((stream, _)) => {
                let reader_stream = match stream.try_clone() {
                    Ok(s) => s,
                    Err(e) => return Value::tuple(vec![Value::keyword("error"), Value::string(&e.to_string())]),
                };
                let cid = procs().insert_socket(new_socket_handle(
                    SocketInner::UnixStream {
                        reader: Mutex::new(BufReader::new(reader_stream)),
                        writer: Mutex::new(stream),
                    },
                    packet,
                    owner_pid,
                ));
                Value::tuple(vec![Value::keyword("ok"), Value::socket(cid)])
            }
            Err(_) if h.closed.load(Ordering::Acquire) => {
                Value::tuple(vec![Value::keyword("error"), Value::keyword("closed")])
            }
            Err(e) => Value::tuple(vec![Value::keyword("error"), Value::string(&e.to_string())]),
        },
        SocketInner::TcpListener(l) => match l.accept() {
            Ok((stream, _)) => {
                let reader_stream = match stream.try_clone() {
                    Ok(s) => s,
                    Err(e) => return Value::tuple(vec![Value::keyword("error"), Value::string(&e.to_string())]),
                };
                let cid = procs().insert_socket(new_socket_handle(
                    SocketInner::TcpStream {
                        reader: Mutex::new(BufReader::new(reader_stream)),
                        writer: Mutex::new(stream),
                    },
                    packet,
                    owner_pid,
                ));
                Value::tuple(vec![Value::keyword("ok"), Value::socket(cid)])
            }
            Err(_) if h.closed.load(Ordering::Acquire) => {
                Value::tuple(vec![Value::keyword("error"), Value::keyword("closed")])
            }
            Err(e) => Value::tuple(vec![Value::keyword("error"), Value::string(&e.to_string())]),
        },
        _ => Value::tuple(vec![Value::keyword("error"), Value::keyword("einval")]),
    }
}

pub fn net_connect_unix(path: &str, packet: PacketMode, owner_pid: u64) -> Value {
    match UnixStream::connect(path) {
        Ok(stream) => {
            let reader_stream = match stream.try_clone() {
                Ok(s) => s,
                Err(e) => return Value::tuple(vec![Value::keyword("error"), Value::string(&e.to_string())]),
            };
            let id = procs().insert_socket(new_socket_handle(
                SocketInner::UnixStream {
                    reader: Mutex::new(BufReader::new(reader_stream)),
                    writer: Mutex::new(stream),
                },
                packet,
                owner_pid,
            ));
            Value::tuple(vec![Value::keyword("ok"), Value::socket(id)])
        }
        Err(e) => Value::tuple(vec![Value::keyword("error"), Value::string(&e.to_string())]),
    }
}

pub fn net_connect_tcp(host: &str, port: u16, packet: PacketMode, owner_pid: u64, timeout_ms: Option<u64>) -> Value {
    use std::net::ToSocketAddrs;
    let stream_res = if let Some(ms) = timeout_ms {
        match (host, port).to_socket_addrs().ok().and_then(|mut it| it.next()) {
            Some(addr) => TcpStream::connect_timeout(&addr, Duration::from_millis(ms.max(1))),
            None => Err(std::io::Error::new(std::io::ErrorKind::NotFound, "resolve failed")),
        }
    } else {
        TcpStream::connect((host, port))
    };
    match stream_res {
        Ok(stream) => {
            let reader_stream = match stream.try_clone() {
                Ok(s) => s,
                Err(e) => return Value::tuple(vec![Value::keyword("error"), Value::string(&e.to_string())]),
            };
            let id = procs().insert_socket(new_socket_handle(
                SocketInner::TcpStream {
                    reader: Mutex::new(BufReader::new(reader_stream)),
                    writer: Mutex::new(stream),
                },
                packet,
                owner_pid,
            ));
            Value::tuple(vec![Value::keyword("ok"), Value::socket(id)])
        }
        Err(e) => Value::tuple(vec![Value::keyword("error"), Value::string(&e.to_string())]),
    }
}

pub fn net_send(sock_id: u64, data: &[u8]) -> Value {
    let Some(h) = procs().get_socket(sock_id) else {
        return Value::tuple(vec![Value::keyword("error"), Value::keyword("closed")]);
    };
    let write_framed = |w: &mut dyn Write| -> std::io::Result<()> {
        if h.packet == PacketMode::Packet4 {
            let len = (data.len() as u32).to_be_bytes();
            w.write_all(&len)?;
        }
        w.write_all(data)?;
        w.flush()
    };
    let res: Result<(), ()> = match &h.inner {
        SocketInner::UnixStream { writer, .. } => {
            let mut g = writer.lock().unwrap();
            write_framed(&mut *g).map_err(|_| ())
        }
        SocketInner::TcpStream { writer, .. } => {
            let mut g = writer.lock().unwrap();
            write_framed(&mut *g).map_err(|_| ())
        }
        SocketInner::TlsStream { tls } => {
            let mut g = tls.lock().unwrap();
            g.write_all(data).map_err(|_| ())
        }
        _ => return Value::tuple(vec![Value::keyword("error"), Value::keyword("einval")]),
    };
    match res {
        Ok(()) => Value::keyword("ok"),
        Err(()) => Value::tuple(vec![Value::keyword("error"), Value::keyword("closed")]),
    }
}

fn read_framed<R: BufRead>(reader: &mut R, mode: PacketMode, req_len: usize) -> std::io::Result<Option<Vec<u8>>> {
    match mode {
        PacketMode::Packet4 => {
            let mut hdr = [0u8; 4];
            match reader.read_exact(&mut hdr) {
                Ok(()) => {}
                Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => return Ok(None),
                Err(e) => return Err(e),
            }
            let n = u32::from_be_bytes(hdr) as usize;
            if n > 64 * 1024 * 1024 {
                return Err(std::io::Error::new(std::io::ErrorKind::InvalidData, "packet too large"));
            }
            let mut body = vec![0u8; n];
            reader.read_exact(&mut body)?;
            Ok(Some(body))
        }
        PacketMode::Line => {
            let mut line = Vec::new();
            let n = reader.read_until(b'\n', &mut line)?;
            if n == 0 {
                return Ok(None);
            }
            Ok(Some(line))
        }
        PacketMode::Raw => {
            if req_len > 0 {
                let mut body = vec![0u8; req_len];
                match reader.read_exact(&mut body) {
                    Ok(()) => Ok(Some(body)),
                    Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => Ok(None),
                    Err(e) => Err(e),
                }
            } else {
                let mut buf = [0u8; 8192];
                let n = reader.read(&mut buf)?;
                if n == 0 {
                    Ok(None)
                } else {
                    Ok(Some(buf[..n].to_vec()))
                }
            }
        }
    }
}

pub fn net_unrecv(sock_id: u64, data: &[u8]) -> Value {
    let Some(h) = procs().get_socket(sock_id) else {
        return Value::tuple(vec![Value::keyword("error"), Value::keyword("closed")]);
    };
    let mut pend = h.pending.lock().unwrap();
    if pend.is_empty() {
        pend.extend_from_slice(data);
    } else {
        let mut combined = Vec::with_capacity(data.len() + pend.len());
        combined.extend_from_slice(data);
        combined.extend_from_slice(&pend);
        *pend = combined;
    }
    Value::keyword("ok")
}

pub fn net_recv(sock_id: u64, req_len: usize, timeout_ms: Option<u64>) -> Value {
    let Some(h) = procs().get_socket(sock_id) else {
        return Value::tuple(vec![Value::keyword("error"), Value::keyword("closed")]);
    };
    // Drain any `unrecv` pending bytes first for Raw mode
    if h.packet == PacketMode::Raw {
        let mut pend = h.pending.lock().unwrap();
        if !pend.is_empty() {
            if req_len == 0 || pend.len() <= req_len {
                let bytes = std::mem::take(&mut *pend);
                return Value::tuple(vec![Value::keyword("ok"), raw_bytes_to_value(bytes)]);
            } else {
                let bytes: Vec<u8> = pend.drain(..req_len).collect();
                return Value::tuple(vec![Value::keyword("ok"), raw_bytes_to_value(bytes)]);
            }
        }
    }
    let dur = timeout_ms.map(Duration::from_millis);
    match &h.inner {
        SocketInner::UnixStream { reader, .. } => {
            let mut g = reader.lock().unwrap();
            let _ = g.get_ref().set_read_timeout(dur);
            match read_framed(&mut *g, h.packet, req_len) {
                Ok(Some(bytes)) => Value::tuple(vec![Value::keyword("ok"), raw_bytes_to_value(bytes)]),
                Ok(None) => Value::tuple(vec![Value::keyword("error"), Value::keyword("closed")]),
                Err(e) if e.kind() == std::io::ErrorKind::WouldBlock || e.kind() == std::io::ErrorKind::TimedOut => {
                    Value::tuple(vec![Value::keyword("error"), Value::keyword("timeout")])
                }
                Err(_) => Value::tuple(vec![Value::keyword("error"), Value::keyword("closed")]),
            }
        }
        SocketInner::TcpStream { reader, .. } => {
            let mut g = reader.lock().unwrap();
            let _ = g.get_ref().set_read_timeout(dur);
            match read_framed(&mut *g, h.packet, req_len) {
                Ok(Some(bytes)) => Value::tuple(vec![Value::keyword("ok"), raw_bytes_to_value(bytes)]),
                Ok(None) => Value::tuple(vec![Value::keyword("error"), Value::keyword("closed")]),
                Err(e) if e.kind() == std::io::ErrorKind::WouldBlock || e.kind() == std::io::ErrorKind::TimedOut => {
                    Value::tuple(vec![Value::keyword("error"), Value::keyword("timeout")])
                }
                Err(_) => Value::tuple(vec![Value::keyword("error"), Value::keyword("closed")]),
            }
        }
        SocketInner::TlsStream { tls } => {
            let mut g = tls.lock().unwrap();
            match g.read_chunk(req_len, timeout_ms) {
                Ok(Some(bytes)) => Value::tuple(vec![Value::keyword("ok"), raw_bytes_to_value(bytes)]),
                Ok(None) => Value::tuple(vec![Value::keyword("error"), Value::keyword("closed")]),
                Err(_) => Value::tuple(vec![Value::keyword("error"), Value::keyword("closed")]),
            }
        }
        _ => Value::tuple(vec![Value::keyword("error"), Value::keyword("einval")]),
    }
}

pub fn net_port(sock_id: u64) -> Value {
    let Some(h) = procs().get_socket(sock_id) else {
        return Value::tuple(vec![Value::keyword("error"), Value::keyword("closed")]);
    };
    let port_opt = match &h.inner {
        SocketInner::TcpListener(l) => l.local_addr().ok().map(|a| a.port()),
        SocketInner::TcpStream { writer, .. } => writer.lock().unwrap().local_addr().ok().map(|a| a.port()),
        SocketInner::TlsStream { tls } => tls.lock().unwrap().local_addr().map(|a| a.port()),
        _ => None,
    };
    match port_opt {
        Some(p) => Value::tuple(vec![Value::keyword("ok"), Value::int(p as i64)]),
        None => Value::tuple(vec![Value::keyword("error"), Value::keyword("einval")]),
    }
}

pub fn net_peername(sock_id: u64) -> Value {
    let Some(h) = procs().get_socket(sock_id) else {
        return Value::tuple(vec![Value::keyword("error"), Value::keyword("closed")]);
    };
    let addr_opt = match &h.inner {
        SocketInner::TcpStream { writer, .. } => writer.lock().unwrap().peer_addr().ok(),
        SocketInner::TlsStream { tls } => tls.lock().unwrap().peer_addr(),
        _ => None,
    };
    match addr_opt {
        Some(a) => Value::tuple(vec![Value::keyword("ok"), socket_addr_to_tuple(a)]),
        None => Value::tuple(vec![Value::keyword("error"), Value::keyword("einval")]),
    }
}

pub fn net_sockname(sock_id: u64) -> Value {
    let Some(h) = procs().get_socket(sock_id) else {
        return Value::tuple(vec![Value::keyword("error"), Value::keyword("closed")]);
    };
    let addr_opt = match &h.inner {
        SocketInner::TcpListener(l) => l.local_addr().ok(),
        SocketInner::TcpStream { writer, .. } => writer.lock().unwrap().local_addr().ok(),
        SocketInner::TlsStream { tls } => tls.lock().unwrap().local_addr(),
        _ => None,
    };
    match addr_opt {
        Some(a) => Value::tuple(vec![Value::keyword("ok"), socket_addr_to_tuple(a)]),
        None => Value::tuple(vec![Value::keyword("error"), Value::keyword("einval")]),
    }
}

pub fn net_getsockopt_raw(sock_id: u64, level: i32, optname: i32, buf_len: usize) -> Value {
    use std::os::fd::AsRawFd;
    let Some(h) = procs().get_socket(sock_id) else {
        return Value::tuple(vec![Value::keyword("error"), Value::keyword("closed")]);
    };
    let fd_opt: Option<std::ffi::c_int> = match &h.inner {
        SocketInner::UnixStream { writer, .. } => Some(writer.lock().unwrap().as_raw_fd()),
        SocketInner::TcpStream { writer, .. } => Some(writer.lock().unwrap().as_raw_fd()),
        SocketInner::UnixListener(l) => Some(l.as_raw_fd()),
        SocketInner::TcpListener(l) => Some(l.as_raw_fd()),
        _ => None,
    };
    let Some(fd) = fd_opt else {
        return Value::tuple(vec![Value::keyword("error"), Value::keyword("einval")]);
    };
    getsockopt_fd_raw(fd, level, optname, buf_len)
}

/// `getsockopt` on a raw descriptor (the `ec.unix/*` fds), same result shape
/// as the socket-handle form: `[:ok bytes]` | `[:error errno-ish]`.
pub fn getsockopt_fd_raw(fd: std::ffi::c_int, level: i32, optname: i32, buf_len: usize) -> Value {
    let cap = buf_len.min(4096);
    let mut buf = vec![0u8; cap];
    let mut len = cap as u32;
    let rc = unsafe {
        getsockopt(
            fd,
            level as std::ffi::c_int,
            optname as std::ffi::c_int,
            buf.as_mut_ptr() as *mut std::ffi::c_void,
            &mut len,
        )
    };
    if rc == 0 {
        buf.truncate((len as usize).min(cap));
        Value::tuple(vec![
            Value::keyword("ok"),
            Value::tuple(vec![
                Value::keyword("raw"),
                Value::int(level as i64),
                Value::int(optname as i64),
                Value::bytes(&buf),
            ]),
        ])
    } else {
        Value::tuple(vec![Value::keyword("error"), Value::keyword("einval")])
    }
}

pub fn net_setopts_active_once(sock_id: u64, is_ssl_tag: bool) -> Value {
    let Some(h) = procs().get_socket(sock_id) else {
        return Value::tuple(vec![Value::keyword("error"), Value::keyword("closed")]);
    };
    let sock_val = if is_ssl_tag {
        Value::tuple(vec![Value::keyword("sslsocket"), Value::socket(sock_id)])
    } else {
        Value::socket(sock_id)
    };
    let data_tag = if is_ssl_tag { "ssl" } else { "tcp" };
    let closed_tag = if is_ssl_tag { "ssl_closed" } else { "tcp_closed" };

    std::thread::spawn(move || {
        // Check pending unrecv bytes first
        {
            let mut pend = h.pending.lock().unwrap();
            if !pend.is_empty() {
                let bytes = std::mem::take(&mut *pend);
                let owner = h.owner_pid.load(Ordering::Acquire);
                procs().send(
                    &Value::pid(owner),
                    Value::tuple(vec![Value::keyword(data_tag), sock_val, raw_bytes_to_value(bytes)]),
                );
                return;
            }
        }
        let read_res: Option<Vec<u8>> = match &h.inner {
            SocketInner::UnixStream { reader, .. } => {
                let mut g = reader.lock().unwrap();
                let _ = g.get_ref().set_read_timeout(None);
                read_framed(&mut *g, h.packet, 0).ok().flatten()
            }
            SocketInner::TcpStream { reader, .. } => {
                let mut g = reader.lock().unwrap();
                let _ = g.get_ref().set_read_timeout(None);
                read_framed(&mut *g, h.packet, 0).ok().flatten()
            }
            SocketInner::TlsStream { tls } => {
                let fd = tls.lock().unwrap().raw_fd();
                loop {
                    if h.closed.load(Ordering::Acquire) {
                        break;
                    }
                    let mut pfd = PollFd { fd, events: 0x0001, revents: 0 }; // POLLIN
                    let rc = unsafe { poll(&mut pfd, 1, 50) };
                    if rc > 0 {
                        if h.closed.load(Ordering::Acquire) {
                            break;
                        }
                        let mut g = tls.lock().unwrap();
                        let res = g.read_chunk(0, Some(50)).ok().flatten();
                        let owner = h.owner_pid.load(Ordering::Acquire);
                        match res {
                            Some(bytes) => {
                                procs().send(
                                    &Value::pid(owner),
                                    Value::tuple(vec![Value::keyword(data_tag), sock_val, raw_bytes_to_value(bytes)]),
                                );
                            }
                            None => {
                                procs().send(
                                    &Value::pid(owner),
                                    Value::tuple(vec![Value::keyword(closed_tag), sock_val]),
                                );
                            }
                        }
                        return;
                    } else if rc < 0 {
                        break;
                    }
                }
                return;
            }
            _ => None,
        };
        let owner = h.owner_pid.load(Ordering::Acquire);
        match read_res {
            Some(bytes) => {
                procs().send(
                    &Value::pid(owner),
                    Value::tuple(vec![Value::keyword(data_tag), sock_val, raw_bytes_to_value(bytes)]),
                );
            }
            None => {
                procs().send(
                    &Value::pid(owner),
                    Value::tuple(vec![Value::keyword(closed_tag), sock_val]),
                );
            }
        }
    });
    Value::keyword("ok")
}

pub fn net_ssl_handshake(
    sock_id: u64,
    cert_path: &str,
    key_path: &str,
    timeout_ms: Option<u64>,
    owner_pid: u64,
) -> Value {
    let Some(h) = procs().get_socket(sock_id) else {
        return Value::tuple(vec![Value::keyword("error"), Value::keyword("closed")]);
    };
    let pre_bytes = {
        let mut pend = h.pending.lock().unwrap();
        std::mem::take(&mut *pend)
    };
    let tcp_clone = match &h.inner {
        SocketInner::TcpStream { writer, .. } => match writer.lock().unwrap().try_clone() {
            Ok(t) => t,
            Err(e) => return Value::tuple(vec![Value::keyword("error"), Value::string(&e.to_string())]),
        },
        _ => return Value::tuple(vec![Value::keyword("error"), Value::keyword("einval")]),
    };
    match crate::tls_ec::TlsServerStream::handshake(tcp_clone, cert_path, key_path, pre_bytes, timeout_ms) {
        Ok(tls_stream) => {
            let tls_id = procs().insert_socket(new_socket_handle(
                SocketInner::TlsStream { tls: Mutex::new(tls_stream) },
                h.packet,
                owner_pid,
            ));
            // Remove the underlying raw TCP socket entry so double-close won't race
            procs().remove_socket(sock_id);
            let ssl_sock = Value::tuple(vec![Value::keyword("sslsocket"), Value::socket(tls_id)]);
            Value::tuple(vec![Value::keyword("ok"), ssl_sock])
        }
        Err(e) => Value::tuple(vec![Value::keyword("error"), Value::string(&e)]),
    }
}

pub fn net_close(sock_id: u64) -> Value {
    use std::os::fd::AsRawFd;
    if let Some(h) = procs().get_socket(sock_id) {
        h.closed.store(true, Ordering::Release);
        match &h.inner {
            SocketInner::UnixStream { writer, .. } => {
                let g = writer.lock().unwrap();
                let _ = g.shutdown(std::net::Shutdown::Both);
            }
            SocketInner::TcpStream { writer, .. } => {
                let g = writer.lock().unwrap();
                let _ = g.shutdown(std::net::Shutdown::Both);
            }
            SocketInner::TcpListener(l) => {
                unsafe { shutdown(l.as_raw_fd(), 2); }
            }
            SocketInner::UnixListener(l) => {
                unsafe { shutdown(l.as_raw_fd(), 2); }
            }
            SocketInner::TlsStream { tls } => {
                let mut g = tls.lock().unwrap();
                g.shutdown();
            }
        }
    }
    procs().remove_socket(sock_id);
    Value::keyword("ok")
}

// ============================================================================
// 9. Glob / Wildcard Matching (`ec.io.files/glob`)
// ============================================================================

fn glob_match_seg(pat: &str, text: &str) -> bool {
    let p: Vec<char> = pat.chars().collect();
    let t: Vec<char> = text.chars().collect();
    let (mut pi, mut ti) = (0, 0);
    let (mut star_p, mut star_t) = (None, 0);
    while ti < t.len() {
        if pi < p.len() && (p[pi] == '?' || p[pi] == t[ti]) {
            pi += 1;
            ti += 1;
        } else if pi < p.len() && p[pi] == '*' {
            star_p = Some(pi);
            star_t = ti;
            pi += 1;
        } else if let Some(sp) = star_p {
            pi = sp + 1;
            star_t += 1;
            ti = star_t;
        } else {
            return false;
        }
    }
    while pi < p.len() && p[pi] == '*' {
        pi += 1;
    }
    pi == p.len()
}

pub fn fs_glob(pattern: &str) -> Vec<String> {
    let path = Path::new(pattern);
    let parent = path.parent().unwrap_or_else(|| Path::new("."));
    let file_pat = path.file_name().and_then(|s| s.to_str()).unwrap_or("*");
    let dir = if parent.as_os_str().is_empty() { Path::new(".") } else { parent };
    let mut out = Vec::new();
    if let Ok(rd) = fs::read_dir(dir) {
        for entry in rd.flatten() {
            if let Some(name) = entry.file_name().to_str() {
                if glob_match_seg(file_pat, name) {
                    out.push(entry.path().to_string_lossy().into_owned());
                }
            }
        }
    }
    out.sort();
    out
}

struct StatShapeCache {
    shape_id: ShapeId,
    kw_directory: Value,
    kw_symlink: Value,
    kw_regular: Value,
    kw_other: Value,
}

fn stat_shape_cache() -> &'static StatShapeCache {
    static CACHE: OnceLock<StatShapeCache> = OnceLock::new();
    CACHE.get_or_init(|| {
        let keys = [
            intern_atom("size"),
            intern_atom("type"),
            intern_atom("mode"),
            intern_atom("mtime"),
            intern_atom("ctime"),
            intern_atom("uid"),
            intern_atom("gid"),
        ];
        StatShapeCache {
            shape_id: register_shape(&keys),
            kw_directory: Value::keyword("directory"),
            kw_symlink: Value::keyword("symlink"),
            kw_regular: Value::keyword("regular"),
            kw_other: Value::keyword("other"),
        }
    })
}

fn stat_to_map(meta: &fs::Metadata) -> Value {
    let cache = stat_shape_cache();
    let ftype = if meta.is_dir() {
        cache.kw_directory.clone()
    } else if meta.file_type().is_symlink() {
        cache.kw_symlink.clone()
    } else if meta.is_file() {
        cache.kw_regular.clone()
    } else {
        cache.kw_other.clone()
    };
    Value::shape_map(
        cache.shape_id,
        vec![
            Value::int(meta.len() as i64),
            ftype,
            Value::int(meta.mode() as i64),
            Value::int(meta.mtime()),
            Value::int(meta.ctime()),
            Value::int(meta.uid() as i64),
            Value::int(meta.gid() as i64),
        ],
    )
}

fn write_value_bytes<W: Write>(v: &Value, mut out: W) -> std::io::Result<()> {
    if v.is_short_str() {
        let (buf, len) = v.short_str_bytes();
        out.write_all(&buf[..len])?;
        return out.flush();
    }
    if let Some(h) = v.as_heap() {
        match &h.payload {
            HeapPayload::Str { buf, start, len } | HeapPayload::Bytes { buf, start, len } => {
                out.write_all(&buf[*start as usize..(*start + *len) as usize])?;
                return out.flush();
            }
            _ => {}
        }
    }
    let s = value_to_string_loose(v);
    out.write_all(s.as_bytes())?;
    out.flush()
}

pub(crate) fn with_value_bytes<R>(v: &Value, f: impl FnOnce(&[u8]) -> R) -> R {
    if v.is_short_str() {
        let (buf, len) = v.short_str_bytes();
        return f(&buf[..len]);
    }
    if let Some(h) = v.as_heap() {
        match &h.payload {
            HeapPayload::Str { buf, start, len } | HeapPayload::Bytes { buf, start, len } => {
                return f(&buf[*start as usize..(*start + *len) as usize]);
            }
            _ => {}
        }
    }
    let owned = value_bytes(v);
    f(&owned)
}

fn iolist_byte_len_hint(v: &Value) -> usize {
    if v.is_nil() || v.is_empty_list() {
        return 0;
    }
    if v.is_short_str() {
        return v.short_str_bytes().1;
    }
    if v.as_int().is_some() {
        return 1;
    }
    if let Some(h) = v.as_heap() {
        match &h.payload {
            HeapPayload::Str { len, .. } | HeapPayload::Bytes { len, .. } => return *len as usize,
            HeapPayload::Vec(xs) => return xs.iter().map(iolist_byte_len_hint).sum(),
            HeapPayload::Cons(hd, tl) => {
                let mut total = iolist_byte_len_hint(hd);
                let mut cur = tl;
                while let Some(ch) = cur.as_heap() {
                    if let HeapPayload::Cons(h2, t2) = &ch.payload {
                        total += iolist_byte_len_hint(h2);
                        cur = t2;
                    } else {
                        total += iolist_byte_len_hint(cur);
                        return total;
                    }
                }
                if !cur.is_nil() && !cur.is_empty_list() {
                    total += iolist_byte_len_hint(cur);
                }
                return total;
            }
            _ => {}
        }
    }
    8
}

fn flatten_iolist_into(v: &Value, out: &mut Vec<u8>) {
    if v.is_nil() || v.is_empty_list() {
        return;
    }
    if v.is_short_str() {
        let (buf, len) = v.short_str_bytes();
        out.extend_from_slice(&buf[..len]);
        return;
    }
    if let Some(i) = v.as_int() {
        out.push((i & 0xFF) as u8);
        return;
    }
    if let Some(h) = v.as_heap() {
        match &h.payload {
            HeapPayload::Str { buf, start, len } | HeapPayload::Bytes { buf, start, len } => {
                out.extend_from_slice(&buf[*start as usize..(*start + *len) as usize]);
                return;
            }
            HeapPayload::Vec(xs) => {
                for x in xs {
                    flatten_iolist_into(x, out);
                }
                return;
            }
            HeapPayload::Cons(hd, tl) => {
                flatten_iolist_into(hd, out);
                let mut cur = tl;
                while let Some(ch) = cur.as_heap() {
                    if let HeapPayload::Cons(h2, t2) = &ch.payload {
                        flatten_iolist_into(h2, out);
                        cur = t2;
                    } else {
                        flatten_iolist_into(cur, out);
                        return;
                    }
                }
                if !cur.is_nil() && !cur.is_empty_list() {
                    flatten_iolist_into(cur, out);
                }
                return;
            }
            _ => {}
        }
    }
    out.extend_from_slice(value_to_string_loose(v).as_bytes());
}

fn write_iolist_bytes<W: Write>(v: &Value, mut out: W) -> std::io::Result<()> {
    if v.is_nil() || v.is_empty_list() {
        return Ok(());
    }
    if v.is_short_str() {
        let (buf, len) = v.short_str_bytes();
        out.write_all(&buf[..len])?;
        return out.flush();
    }
    if let Some(i) = v.as_int() {
        out.write_all(&[(i & 0xFF) as u8])?;
        return out.flush();
    }
    if let Some(h) = v.as_heap() {
        match &h.payload {
            HeapPayload::Str { buf, start, len } | HeapPayload::Bytes { buf, start, len } => {
                out.write_all(&buf[*start as usize..(*start + *len) as usize])?;
                return out.flush();
            }
            _ => {}
        }
    }
    let mut buf = Vec::with_capacity(iolist_byte_len_hint(v));
    flatten_iolist_into(v, &mut buf);
    if !buf.is_empty() {
        out.write_all(&buf)?;
    }
    out.flush()
}

fn borrow_str_loose<'a>(
    v: &'a Value,
    short_buf: &'a mut [u8; 5],
    owned: &'a mut String,
) -> &'a str {
    if let Some(s) = v.as_str(short_buf) {
        s
    } else {
        *owned = value_to_string_loose(v);
        owned.as_str()
    }
}

// ============================================================================
// 10. Unified Enchant-Native Primitive Dispatcher (`ec.*`)
// ============================================================================

/// Execute any `ec.*` native capability primitive.
/// Returns `Ok(Some(val))` if handled, `Ok(None)` if not an `ec.*` primitive,
/// or `Err(msg)` on runtime error (convertible to Enchant exception by caller).

// ============================================================================
// Native Multi-Tenant Realms (`ec.realm/*`)
// ============================================================================

#[derive(Clone)]
struct RealmEntry {
    spec: Value,
    services: HashMap<String, Value>,
}

fn realm_hub() -> &'static RwLock<HashMap<String, RealmEntry>> {
    static HUB: OnceLock<RwLock<HashMap<String, RealmEntry>>> = OnceLock::new();
    HUB.get_or_init(|| RwLock::new(HashMap::new()))
}

fn realm_to_value(id: &str, entry: &RealmEntry) -> Value {
    let mut svcs = Value::empty_map();
    for (slot, val) in &entry.services {
        svcs = svcs.map_assoc(Value::keyword(slot), val.clone());
    }
    let mut m = entry.spec.clone();
    if m.is_nil() {
        m = Value::empty_map();
    }
    m = m.map_assoc(Value::keyword("id"), Value::string(id));
    m = m.map_assoc(Value::keyword("state"), Value::keyword("running"));
    m = m.map_assoc(Value::keyword("services"), svcs);
    m
}

fn encode_packed_expr_val(v: &Value, pt: &mut crate::reactive::packed_tree::PackedTree) -> Result<(), String> {
    if let Some(n) = v.as_int() {
        pt.push_lit(n);
        return Ok(());
    }
    if let Some(h) = v.as_heap() {
        let xs_opt: Option<&[Value]> = match &h.payload { crate::value::HeapPayload::Vec(v) => Some(v.as_slice()), crate::value::HeapPayload::Tuple(t) => Some(t.as_ref()), _ => None };
        if let Some(xs) = xs_opt {
            if let Some(tag_v) = xs.first() {
                let tag = tag_v.as_atom().map(atom_name).unwrap_or_default();
                match tag.as_str() {
                    "lit" if xs.len() == 2 => {
                        let n = xs[1].as_int().ok_or("ec.packed/encode-expr :lit expects int")?;
                        pt.push_lit(n);
                        return Ok(());
                    }
                    "add" if xs.len() == 3 => {
                        pt.push_op(crate::reactive::packed_tree::TAG_ADD);
                        encode_packed_expr_val(&xs[1], pt)?;
                        encode_packed_expr_val(&xs[2], pt)?;
                        return Ok(());
                    }
                    "sub" if xs.len() == 3 => {
                        pt.push_op(crate::reactive::packed_tree::TAG_SUB);
                        encode_packed_expr_val(&xs[1], pt)?;
                        encode_packed_expr_val(&xs[2], pt)?;
                        return Ok(());
                    }
                    "mul" if xs.len() == 3 => {
                        pt.push_op(crate::reactive::packed_tree::TAG_MUL);
                        encode_packed_expr_val(&xs[1], pt)?;
                        encode_packed_expr_val(&xs[2], pt)?;
                        return Ok(());
                    }
                    "xor" if xs.len() == 3 => {
                        pt.push_op(crate::reactive::packed_tree::TAG_XOR);
                        encode_packed_expr_val(&xs[1], pt)?;
                        encode_packed_expr_val(&xs[2], pt)?;
                        return Ok(());
                    }
                    _ => {}
                }
            }
        }
    }
    Err("ec.packed/encode-expr expects int or [:lit/:add/:sub/:mul/:xor ...]".into())
}

fn value_to_f64_vec(v: &Value) -> Result<Vec<f64>, String> {
    let items = crate::macro_eval::as_vec_items(v).ok_or("expected vector of numbers")?;
    let mut out = Vec::with_capacity(items.len());
    for it in items {
        let x = it
            .as_float()
            .or_else(|| it.as_int().map(|i| i as f64))
            .ok_or("expected float or int element")?;
        out.push(x);
    }
    Ok(out)
}

fn f64_vec_to_value(xs: Vec<f64>) -> Value {
    Value::vec(xs.into_iter().map(Value::float).collect())
}


/// Format any Enchant `Value` back into canonical readable EDN/Enchant source
/// so live `defn` closures can be passed directly to `ec.anf/inspect`, `compute.simd`,
/// `compute.backend.spirv`, and `ec.gpu.place` without duplicating source strings!
fn value_to_edn(v: &Value, out: &mut String) {
    if v.is_nil() {
        out.push_str("nil");
    } else if let Some(b) = v.as_bool() {
        out.push_str(if b { "true" } else { "false" });
    } else if let Some(n) = v.as_int() {
        out.push_str(&n.to_string());
    } else if let Some(f) = v.as_float() {
        let s = format!("{}", f);
        out.push_str(&s);
        if !s.contains('.') && !s.contains('e') && !s.contains('E') {
            out.push_str(".0");
        }
    } else if let Some(a) = v.as_atom() {
        out.push(':');
        out.push_str(&atom_name(a));
    } else if let Some(sym) = v.as_symbol() {
        out.push_str(&atom_name(sym));
    } else if let Some(st) = v.as_str_owned() {
        out.push('"');
        for ch in st.chars() {
            match ch {
                '"' => out.push_str("\\\""),
                '\\' => out.push_str("\\\\"),
                '\n' => out.push_str("\\n"),
                '\r' => out.push_str("\\r"),
                '\t' => out.push_str("\\t"),
                c => out.push(c),
            }
        }
        out.push('"');
    } else if v.is_empty_list() {
        out.push_str("()");
    } else if let Some(h) = v.as_heap() {
        match &h.payload {
            HeapPayload::Vec(xs) => {
                out.push('[');
                for (i, x) in xs.iter().enumerate() {
                    if i > 0 { out.push(' '); }
                    value_to_edn(x, out);
                }
                out.push(']');
            }
            HeapPayload::Tuple(xs) => {
                out.push_str("(tuple");
                for x in xs.iter() {
                    out.push(' ');
                    value_to_edn(x, out);
                }
                out.push(')');
            }
            HeapPayload::Cons(_, _) => {
                out.push('(');
                let mut cur = v.clone();
                let mut first = true;
                while let Some(ch) = cur.as_heap() {
                    if let HeapPayload::Cons(hd, tl) = &ch.payload {
                        if !first { out.push(' '); }
                        first = false;
                        value_to_edn(hd, out);
                        cur = tl.clone();
                        continue;
                    }
                    break;
                }
                out.push(')');
            }
            HeapPayload::ChampMap(_) | HeapPayload::ShapeMap { .. } => {
                out.push('{');
                for (i, (k, val)) in v.map_entries().iter().enumerate() {
                    if i > 0 { out.push(' '); }
                    value_to_edn(k, out);
                    out.push(' ');
                    value_to_edn(val, out);
                }
                out.push('}');
            }
            _ => out.push_str(&format!("{}", v)),
        }
    } else {
        out.push_str(&format!("{}", v));
    }
}

fn live_fn_to_defn_source(val: &Value, rt: &crate::macro_eval::EvalRuntime) -> Option<String> {
    let ufn_arc: Arc<crate::macro_eval::UserFn>;
    let ufn: &crate::macro_eval::UserFn = if let Some(h) = val.as_heap() {
        match &h.payload {
            HeapPayload::Closure { func_id, .. } => {
                ufn_arc = rt.get_user_fn(*func_id as usize);
                ufn_arc.as_ref()
            }
            HeapPayload::BoxedClosure(arc) => arc.downcast_ref::<crate::macro_eval::UserFn>()?,
            _ => return None,
        }
    } else {
        return None;
    };
    let name = ufn.name.map(atom_name).unwrap_or_else(|| "anon".to_string());
    let mut out = format!("(defn {}", name);
    if ufn.clauses.len() == 1 {
        let cl = &ufn.clauses[0];
        out.push_str(" [");
        for (i, p) in cl.params.iter().enumerate() {
            if i > 0 { out.push(' '); }
            value_to_edn(p, &mut out);
        }
        if let Some(ref vp) = cl.variadic {
            if !cl.params.is_empty() { out.push(' '); }
            out.push_str("& ");
            value_to_edn(vp, &mut out);
        }
        out.push(']');
        for b in &cl.body {
            out.push(' ');
            value_to_edn(b, &mut out);
        }
    } else {
        for cl in &ufn.clauses {
            out.push_str(" ([");
            for (i, p) in cl.params.iter().enumerate() {
                if i > 0 { out.push(' '); }
                value_to_edn(p, &mut out);
            }
            out.push(']');
            for b in &cl.body {
                out.push(' ');
                value_to_edn(b, &mut out);
            }
            out.push(')');
        }
    }
    out.push(')');
    Some(out)
}

fn inspect_source_to_value(src_str: &str) -> Result<Value, String> {
    use crate::reader::{FormKind, LineIndex, Reader, ReaderArena};
    let src = src_str.as_bytes();
    let lidx = LineIndex::build(src);
    let mut rarena = ReaderArena::new();
    let forms = Reader::read_all(src, &mut rarena).map_err(|e| format!("parse error at {}: {}", e.offset, e.msg))?;

    let mut form_vals = Vec::new();
    for &fid in &forms {
        let fk = rarena.forms[fid.0 as usize];
        let fsp = rarena.spans[fid.0 as usize];
        let (sl, sc) = lidx.line_col(fsp.start);
        let (el, ec) = lidx.line_col(fsp.start + fsp.len);
        let (head, name) = if let FormKind::List { start, len } = fk {
            let ch = rarena.child_slice(start, len);
            let h = ch
                .first()
                .and_then(|&id| match rarena.forms[id.0 as usize] {
                    FormKind::Symbol(r) => Some(rarena.slice_str(src, r).to_string()),
                    _ => None,
                })
                .unwrap_or_default();
            let nm = ch
                .get(1)
                .and_then(|&id| match rarena.forms[id.0 as usize] {
                    FormKind::Symbol(r) | FormKind::Keyword(r) | FormKind::Str(r) => {
                        Some(rarena.slice_str(src, r).to_string())
                    }
                    _ => None,
                })
                .unwrap_or_default();
            (h, nm)
        } else {
            (String::new(), String::new())
        };
        let mut fm = Value::empty_map();
        fm = fm.map_assoc(Value::keyword("head"), Value::string(&head));
        fm = fm.map_assoc(Value::keyword("name"), Value::string(&name));
        fm = fm.map_assoc(Value::keyword("start"), Value::int(fsp.start as i64));
        fm = fm.map_assoc(Value::keyword("len"), Value::int(fsp.len as i64));
        fm = fm.map_assoc(Value::keyword("line"), Value::int(sl as i64));
        fm = fm.map_assoc(Value::keyword("col"), Value::int(sc as i64));
        fm = fm.map_assoc(Value::keyword("end-line"), Value::int(el as i64));
        fm = fm.map_assoc(Value::keyword("end-col"), Value::int(ec as i64));
        form_vals.push(fm);
    }

    let mut arena = crate::anf::AnfArena::new();
    let unit = crate::anf::Compiler::compile_unit(src, &rarena, &forms, &mut arena);
    let ft = crate::facts::FactTable::analyze_and_optimize(&mut arena, &unit.defs);

    let mut sum_vals = Vec::new();
    for sm in &ft.summaries {
        let mut m = Value::empty_map();
        m = m.map_assoc(Value::keyword("name"), Value::string(&sm.name));
        m = m.map_assoc(Value::keyword("pure"), Value::bool(sm.pure));
        m = m.map_assoc(Value::keyword("unbox?"), Value::bool(sm.unbox_eligible));
        m = m.map_assoc(Value::keyword("egglog-rewrites"), Value::int(sm.egglog_rewrites as i64));
        m = m.map_assoc(Value::keyword("ret-tag"), Value::string(&format!("{:?}", sm.ret_tag)));
        let bp: Vec<Value> = sm.borrow_params.iter().map(|&b| Value::bool(b)).collect();
        m = m.map_assoc(Value::keyword("borrow-params"), Value::vec(bp));
        sum_vals.push(m);
    }

    let deep = crate::analysis::deep_verify::deep_verify_source_bytes("<inspect>", src)?;
    let mut inv_vals = Vec::new();
    let mut aara_vals = Vec::new();
    for fr in &deep.fn_reports {
        for (ic, ok) in &fr.invariant_certs {
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("fn"), Value::string(&ic.fn_name));
            m = m.map_assoc(Value::keyword("var"), Value::string(&ic.var_name));
            m = m.map_assoc(Value::keyword("inv-lo"), Value::int(ic.inv_lo));
            m = m.map_assoc(Value::keyword("inv-hi"), Value::int(ic.inv_hi));
            m = m.map_assoc(Value::keyword("proved"), Value::bool(*ok));
            inv_vals.push(m);
        }
        if let Some((ref ac, ok)) = fr.aara_cert {
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("fn"), Value::string(&ac.fn_name));
            m = m.map_assoc(Value::keyword("max-bytes"), Value::int(ac.proven_max_bytes as i64));
            m = m.map_assoc(Value::keyword("alloc-sites"), Value::int(ac.alloc_sites as i64));
            m = m.map_assoc(Value::keyword("max-iters"), Value::int(ac.max_iters as i64));
            m = m.map_assoc(Value::keyword("proved"), Value::bool(ok));
            aara_vals.push(m);
        }
    }
    let mut wit_vals = Vec::new();
    for w in &deep.concolic_witnesses {
        let mut m = Value::empty_map();
        m = m.map_assoc(Value::keyword("fn"), Value::string(&w.fn_name));
        m = m.map_assoc(Value::keyword("hazard"), Value::string(w.hazard));
        m = m.map_assoc(Value::keyword("witness"), Value::string(&w.witness_input));
        m = m.map_assoc(Value::keyword("explanation"), Value::string(&w.explanation));
        wit_vals.push(m);
    }

    let mut deep_map = Value::empty_map();
    deep_map = deep_map.map_assoc(Value::keyword("invariants"), Value::vec(inv_vals));
    deep_map = deep_map.map_assoc(Value::keyword("aara"), Value::vec(aara_vals));
    deep_map = deep_map.map_assoc(Value::keyword("witnesses"), Value::vec(wit_vals));
    deep_map = deep_map.map_assoc(Value::keyword("qtt-linear"), Value::int(deep.linear_qtt_params as i64));
    deep_map = deep_map.map_assoc(Value::keyword("qtt-total"), Value::int(deep.total_qtt_params as i64));
    let mut qtt_fn_vals = Vec::with_capacity(deep.fn_reports.len());
    for fr in &deep.fn_reports {
        let tot = fr.qtt_cert.param_grades.len();
        let lin = fr.qtt_cert.param_grades.iter().filter(|g| g.1 == crate::analysis::proof_kernel::QttGrade::One).count();
        let mut qm = Value::empty_map();
        qm = qm.map_assoc(Value::keyword("fn"), Value::string(&fr.fn_name));
        qm = qm.map_assoc(Value::keyword("linear-params"), Value::int(lin as i64));
        qm = qm.map_assoc(Value::keyword("total-params"), Value::int(tot as i64));
        qm = qm.map_assoc(Value::keyword("all-linear?"), Value::bool(tot > 0 && lin == tot));
        qtt_fn_vals.push(qm);
    }
    deep_map = deep_map.map_assoc(Value::keyword("qtt-fns"), Value::vec(qtt_fn_vals));

    let mut out = Value::empty_map();
    out = out.map_assoc(Value::keyword("forms"), Value::vec(form_vals));
    out = out.map_assoc(Value::keyword("summaries"), Value::vec(sum_vals));
    out = out.map_assoc(Value::keyword("deep"), deep_map);
    Ok(out)
}

pub(crate) fn resolve_realm_fs_path(
    rt: &crate::macro_eval::EvalRuntime,
    raw: &str,
    op: &str,
) -> Result<String, String> {
    let w = rt.world.read().unwrap();
    let pb = PathBuf::from(raw);
    let resolved = if pb.is_absolute() {
        pb
    } else if let Some(ref cwd) = w.cwd {
        cwd.join(pb)
    } else {
        pb
    };
    if let Some(ref caps) = w.caps {
        caps.check_fs_path(&resolved, op)?;
    }
    Ok(resolved.to_string_lossy().into_owned())
}

// Installed by the CLI. Embedders can use the runtime without linking the daemon.
type McpService = fn(&[Value], &crate::macro_eval::EvalRuntime) -> Result<Option<Value>, String>;
pub(crate) static MCP_SERVICE: OnceLock<McpService> = OnceLock::new();

pub fn dispatch_ec_native(
    name: &str,
    args: &[Value],
    rt: &mut crate::macro_eval::EvalRuntime,
) -> Result<Option<Value>, String> {
    if name.starts_with("ec.buf/") {
        if let Some(value) = crate::byte_buf::dispatch(name, args)? {
            return Ok(Some(value));
        }
    }
    if !crate::macro_eval::is_host_namespace(name) {
        return Ok(None);
    }
    if name.starts_with("ec.sd/") || name == "ec.pty/adopt" {
        // Only the host can adopt or send inherited descriptors.
        if rt.world.read().unwrap().caps.is_some() {
            return Err(format!(":capability-denied {}", name));
        }
        return crate::pty_vt::dispatch(name, args);
    }
    if name.starts_with("ec.pty/") || name.starts_with("ec.tty/") || name.starts_with("ec.vt/") || name.starts_with("ec.unix/") || name.starts_with("ec.tcp/") {
        // Raw sockets are network authority and a pty spawns processes: a
        // tenant without those capabilities must not reach them here either.
        if let Some(ref caps) = rt.world.read().unwrap().caps {
            if name.starts_with("ec.unix/") || name.starts_with("ec.tcp/") {
                caps.check_net(name)?;
            } else if name.starts_with("ec.pty/") {
                caps.check_cmd(name)?;
            }
        }
        return crate::pty_vt::dispatch(name, args);
    }
    if name.starts_with("ec.os/") {
        if rt.world.read().unwrap().caps.is_some() {
            return Err(format!(":capability-denied {}", name));
        }
        return crate::os_ec::dispatch(name, args);
    }
    if name.starts_with("ec.kvm/") {
        if rt.world.read().unwrap().caps.is_some() {
            return Err(format!(":capability-denied {}", name));
        }
        return crate::kvm_ec::dispatch(name, args);
    }
    if name.starts_with("ec.data.bytes/") {
        if let Some(value) = crate::struct_pack::dispatch(name, args)? {
            return Ok(Some(value));
        }
    }
    if name.starts_with("ec.gl/") {
        if let Some(res) = crate::gl_ec::eval_gl_prim(name, args) { return res.map(Some); }
    }
    if name.starts_with("ec.font/") {
        if let Some(res) = crate::ft_font::eval_font_prim(name, args) { return res.map(Some); }
    }
    if name.starts_with("ec.wl/") || name.starts_with("ec.gfx/") || name.starts_with("ec.rfb/") || name.starts_with("ec.ws/") {
        if rt.world.read().unwrap().caps.is_some() {
            return Err(format!(":capability-denied {}", name));
        }
        return crate::wl_ec::dispatch(name, args);
    }
    if name.starts_with("ec.rm/") {
        if rt.world.read().unwrap().caps.is_some() {
            return Err(format!(":capability-denied {}", name));
        }
        return crate::rm_ec::dispatch(name, args);
    }
    if name == "ec.mcp/call" {
        if rt.world.read().unwrap().caps.is_some() {
            return Err(format!(":capability-denied {}", name));
        }
        let service = MCP_SERVICE.get().ok_or("ec.mcp/call requires the Enchant daemon")?;
        return service(args, rt);
    }
    let self_pid = rt.self_pid;
    let realm_id = rt.realm_id;

    // Fail-closed RI-5 TenantCaps chokepoint for cmd & net/tls primitives.
    if name == "ec.sys/cmd" || name == "ec.sys/shell" || name.starts_with("ec.io.net/") || name.starts_with("ec.tls/") {
        if let Some(ref caps) = rt.world.read().unwrap().caps {
            if name == "ec.sys/cmd" || name == "ec.sys/shell" {
                caps.check_cmd(name)?;
            } else {
                caps.check_net(name)?;
            }
        }
    }

    let res = match name {
        "ec.frontier/bench-mono-shape-jit" => {
            let active_kw = args[1].as_atom().ok_or("bench-mono-shape-jit: arg 1 must be keyword")?;
            let price_kw = args[2].as_atom().ok_or("bench-mono-shape-jit: arg 2 must be keyword")?;
            let iters = args[3].as_int().ok_or("bench-mono-shape-jit: arg 3 must be int")? as usize;
            #[cfg(target_arch = "x86_64")]
            {
                let (sum, ms) = crate::frontiers::bench_monomorphic_shape_jit(&args[0], active_kw, price_kw, iters)?;
                let mut m = Value::empty_map();
                m = m.map_assoc(Value::keyword("sum"), Value::int(sum));
                m = m.map_assoc(Value::keyword("ms"), Value::float(ms));
                m
            }
            #[cfg(not(target_arch = "x86_64"))]
            {
                let _ = (&args[0], active_kw, price_kw, iters);
                return Err("bench-mono-shape-jit: x86_64 only".into());
            }
        }
        "ec.frontier/bench-arena" => {
            let reqs = args[0].as_int().ok_or("bench-arena: arg 0 must be int")? as usize;
            let nodes = args[1].as_int().ok_or("bench-arena: arg 1 must be int")? as usize;
            let (heap_ms, arena_ms, checksum) = crate::frontiers::bench_request_arena(reqs, nodes);
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("heap-ms"), Value::float(heap_ms));
            m = m.map_assoc(Value::keyword("arena-ms"), Value::float(arena_ms));
            m = m.map_assoc(Value::keyword("checksum"), Value::int(checksum as i64));
            m
        }
        "ec.col/from-entities" => {
            let slice: &[Value] = match args[0].as_heap().map(|h| &h.payload) {
                Some(HeapPayload::Vec(xs)) => xs.as_slice(),
                _ => return Err("ec.col/from-entities: expected vector of entity maps".into()),
            };
            let tbl = crate::frontiers::ColumnarTable::from_entities(slice);
            let id = crate::frontiers::col_register(tbl);
            Value::int(id as i64)
        }
        "ec.col/sum-where" => {
            let id = args[0].as_int().ok_or("ec.col/sum-where: expected table id")? as u64;
            let want_type = args[1].as_atom().map(|a| a.0).unwrap_or(0);
            let want_place = args[2].as_int().unwrap_or(0) as u64;
            let tbl = crate::frontiers::col_get(id).ok_or("ec.col/sum-where: unknown table id")?;
            Value::int(tbl.sum_where(want_type, want_place))
        }
        "ec.col/count-where" => {
            let id = args[0].as_int().ok_or("ec.col/count-where: expected table id")? as u64;
            let want_type = args[1].as_atom().map(|a| a.0).unwrap_or(0);
            let want_place = args[2].as_int().unwrap_or(0) as u64;
            let tbl = crate::frontiers::col_get(id).ok_or("ec.col/count-where: unknown table id")?;
            Value::int(tbl.count_where(want_type, want_place) as i64)
        }
        "ec.col/build" => {
            let entities: &[Value] = match args[0].as_heap().map(|h| &h.payload) {
                Some(HeapPayload::Vec(xs)) => xs.as_slice(),
                _ => return Err("ec.col/build: arg 0 must be vector of entity maps".into()),
            };
            let schema: Vec<AtomId> = match args[1].as_heap().map(|h| &h.payload) {
                Some(HeapPayload::Vec(xs)) => xs.iter().filter_map(|v| v.as_atom()).collect(),
                _ => return Err("ec.col/build: arg 1 must be vector of column keywords".into()),
            };
            let id_atom = args.get(2).and_then(|v| v.as_atom());
            let store = crate::columnar_ec::ColumnarStore::build(entities, &schema, id_atom);
            let id = crate::columnar_ec::register_store(store);
            Value::int(id as i64)
        }
        "ec.col/apply-deltas!" => {
            let id = args[0].as_int().ok_or("ec.col/apply-deltas!: expected table id")? as u64;
            let mut deltas: Vec<(i64, AtomId, Value, bool)> = Vec::new();
            if let Some(h) = args[1].as_heap() {
                if let HeapPayload::Vec(rows) = &h.payload {
                    for row in rows {
                        if let Some(rh) = row.as_heap() {
                            if let HeapPayload::Vec(tup) = &rh.payload {
                                if tup.len() >= 4 {
                                    if let (Some(eid), Some(attr)) = (tup[0].as_int(), tup[1].as_atom()) {
                                        deltas.push((eid, attr, tup[2].clone(), tup[3].is_truthy()));
                                    }
                                }
                            }
                        }
                    }
                }
            }
            let store = crate::columnar_ec::get_store(id).ok_or("ec.col/apply-deltas!: unknown table id")?;
            let applied = store.lock().unwrap().apply_deltas(&deltas);
            Value::int(applied as i64)
        }
        "ec.col/stats" => {
            let id = args[0].as_int().ok_or("ec.col/stats: expected table id")? as u64;
            let store = crate::columnar_ec::get_store(id).ok_or("ec.col/stats: unknown table id")?;
            let g = store.lock().unwrap();
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("len"), Value::int(g.len as i64));
            m = m.map_assoc(Value::keyword("shape-fast-hits"), Value::int(g.shape_fast_hits as i64));
            m
        }
        "ec.col/query-sum" => {
            let id = args[0].as_int().ok_or("ec.col/query-sum: expected table id")? as u64;
            let sum_col = args[1].as_atom().ok_or("ec.col/query-sum: arg 1 must be sum column kw")?;
            let mut preds: Vec<(AtomId, Value)> = Vec::new();
            if let Some(h) = args[2].as_heap() {
                if let HeapPayload::Vec(xs) = &h.payload {
                    for pair in xs.chunks_exact(2) {
                        if let Some(a) = pair[0].as_atom() {
                            preds.push((a, pair[1].clone()));
                        }
                    }
                }
            }
            let store = crate::columnar_ec::get_store(id).ok_or("ec.col/query-sum: unknown table id")?;
            let ans = store.lock().unwrap().sum_where(sum_col, &preds);
            Value::int(ans)
        }
        "ec.col/query-count" => {
            let id = args[0].as_int().ok_or("ec.col/query-count: expected table id")? as u64;
            let mut preds: Vec<(AtomId, Value)> = Vec::new();
            if let Some(h) = args[1].as_heap() {
                if let HeapPayload::Vec(xs) = &h.payload {
                    for pair in xs.chunks_exact(2) {
                        if let Some(a) = pair[0].as_atom() {
                            preds.push((a, pair[1].clone()));
                        }
                    }
                }
            }
            let store = crate::columnar_ec::get_store(id).ok_or("ec.col/query-count: unknown table id")?;
            let ans = store.lock().unwrap().count_where(&preds);
            Value::int(ans as i64)
        }
        "ec.col/compile-query" => {
            // (ec.col/compile-query store-id sum-col-or-nil [[col op val] ...])
            let id = args[0].as_int().ok_or("ec.col/compile-query: expected store id")? as u64;
            let sum_col = if args[1].is_nil() { None } else { args[1].as_atom() };
            let mut preds: Vec<(AtomId, crate::query_jit_ec::PredOp, Value)> = Vec::new();
            if let Some(h) = args[2].as_heap() {
                if let HeapPayload::Vec(rows) = &h.payload {
                    for row in rows {
                        if let Some(rh) = row.as_heap() {
                            if let HeapPayload::Vec(xs) = &rh.payload {
                                if xs.len() == 3 {
                                    if let (Some(col), Some(op_a)) = (xs[0].as_atom(), xs[1].as_atom()) {
                                        let op_name = crate::value::atom_name(op_a);
                                        let op = crate::query_jit_ec::PredOp::from_atom_name(&op_name)
                                            .ok_or_else(|| format!("ec.col/compile-query: unknown op {}", op_name))?;
                                        preds.push((col, op, xs[2].clone()));
                                    }
                                } else if xs.len() == 2 {
                                    if let Some(col) = xs[0].as_atom() {
                                        preds.push((col, crate::query_jit_ec::PredOp::Eq, xs[1].clone()));
                                    }
                                }
                            }
                        }
                    }
                }
            }
            let cq = crate::query_jit_ec::compile_query(id, sum_col, &preds)?;
            let qid = crate::query_jit_ec::register_query(cq);
            Value::int(qid as i64)
        }
        "ec.col/run-compiled-query" => {
            let qid = args[0].as_int().ok_or("ec.col/run-compiled-query: expected query id")? as u64;
            let q = crate::query_jit_ec::get_query(qid).ok_or("ec.col/run-compiled-query: unknown query id")?;
            let ans = crate::query_jit_ec::run_compiled_query(&q)?;
            Value::int(ans)
        }
        "ec.col/query-info" => {
            let qid = args[0].as_int().ok_or("ec.col/query-info: expected query id")? as u64;
            let q = crate::query_jit_ec::get_query(qid).ok_or("ec.col/query-info: unknown query id")?;
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("avx2?"), Value::bool(q.avx2_enabled));
            m = m.map_assoc(Value::keyword("code-bytes"), Value::int(q.code_bytes as i64));
            m = m.map_assoc(Value::keyword("preds"), Value::int(q.preds.len() as i64));
            m
        }
        "ec.col/arm64-kernel-words" => {
            let qid = args[0].as_int().ok_or("ec.col/arm64-kernel-words: expected query id")? as u64;
            let q = crate::query_jit_ec::get_query(qid).ok_or("ec.col/arm64-kernel-words: unknown query id")?;
            let words = crate::query_jit_ec::emit_arm64_fused_kernel_words(q.sum_col.is_some(), &q.preds);
            Value::vec(words.into_iter().map(|w| Value::int(w as i64)).collect())
        }
        "ec.slab/ring-create" => {
            let path = args[0].as_str_owned().ok_or("ec.slab/ring-create: expected path")?;
            let cap = args[1].as_int().unwrap_or(1024) as usize;
            let r = crate::slab_ec::ring_create(&path, cap)?;
            Value::int(crate::slab_ec::register_ring(r) as i64)
        }
        "ec.slab/ring-attach" => {
            let path = args[0].as_str_owned().ok_or("ec.slab/ring-attach: expected path")?;
            let r = crate::slab_ec::ring_attach(&path)?;
            Value::int(crate::slab_ec::register_ring(r) as i64)
        }
        "ec.slab/ring-publish!" => {
            let rid = args[0].as_int().ok_or("ec.slab/ring-publish!: expected ring id")? as u64;
            let mut deltas: Vec<(i64, AtomId, Value, bool)> = Vec::new();
            if let Some(h) = args[1].as_heap() {
                if let HeapPayload::Vec(rows) = &h.payload {
                    for row in rows {
                        if let Some(rh) = row.as_heap() {
                            if let HeapPayload::Vec(xs) = &rh.payload {
                                if xs.len() >= 4 {
                                    if let (Some(eid), Some(attr)) = (xs[0].as_int(), xs[1].as_atom()) {
                                        deltas.push((eid, attr, xs[2].clone(), xs[3].is_truthy()));
                                    }
                                }
                            }
                        }
                    }
                }
            }
            let ring = crate::slab_ec::get_ring(rid).ok_or("ec.slab/ring-publish!: unknown ring id")?;
            let seq = ring.publish(&deltas)?;
            Value::int(seq as i64)
        }
        "ec.slab/ring-poll!" => {
            let rid = args[0].as_int().ok_or("ec.slab/ring-poll!: expected ring id")? as u64;
            let cursor = args[1].as_int().unwrap_or(0).max(0) as u64;
            let ring = crate::slab_ec::get_ring(rid).ok_or("ec.slab/ring-poll!: unknown ring id")?;
            let (new_seq, slots) = ring.poll(cursor);
            let mut out_deltas: Vec<Value> = Vec::with_capacity(slots.len());
            for sl in slots {
                out_deltas.push(Value::vec(vec![
                    Value::int(sl.eid),
                    Value::int(sl.attr_hash as i64),
                    Value::int(sl.val_i64),
                    Value::bool((sl.flags & 1) != 0),
                ]));
            }
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("cursor"), Value::int(new_seq as i64));
            m = m.map_assoc(Value::keyword("count"), Value::int(out_deltas.len() as i64));
            m = m.map_assoc(Value::keyword("deltas"), Value::vec(out_deltas));
            m
        }
        "ec.slab/export-columnar" => {
            let store_id = args[0].as_int().ok_or("ec.slab/export-columnar: expected store id")? as u64;
            let path = args[1].as_str_owned().ok_or("ec.slab/export-columnar: expected path string")?;
            let st = crate::slab_ec::export_columnar(store_id, &path)?;
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("path"), Value::string(&path));
            m = m.map_assoc(Value::keyword("bytes"), Value::int(st.bytes as i64));
            m = m.map_assoc(Value::keyword("rows"), Value::int(st.rows as i64));
            m = m.map_assoc(Value::keyword("cols"), Value::int(st.cols as i64));
            m
        }
        "ec.slab/attach" => {
            let path = args[0].as_str_owned().ok_or("ec.slab/attach: expected path string")?;
            let slab = crate::slab_ec::attach_slab(&path)?;
            let sid = crate::slab_ec::register_slab(slab);
            Value::int(sid as i64)
        }
        "ec.slab/info" => {
            let sid = args[0].as_int().ok_or("ec.slab/info: expected slab id")? as u64;
            let slab = crate::slab_ec::get_slab(sid).ok_or("ec.slab/info: unknown slab id")?;
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("rows"), Value::int(slab.row_count as i64));
            m = m.map_assoc(Value::keyword("cols"), Value::int(slab.cols.len() as i64));
            m = m.map_assoc(Value::keyword("bytes"), Value::int(slab.byte_len() as i64));
            m = m.map_assoc(Value::keyword("zero-copy"), Value::bool(true));
            m
        }
        "ec.slab/sum-where" => {
            let sid = args[0].as_int().ok_or("ec.slab/sum-where: expected slab id")? as u64;
            let sum_col = args[1].as_atom().ok_or("ec.slab/sum-where: expected sum col kw")?;
            let mut preds: Vec<(AtomId, Value)> = Vec::new();
            if let Some(h) = args[2].as_heap() {
                if let HeapPayload::Vec(xs) = &h.payload {
                    for pair in xs.chunks_exact(2) {
                        if let Some(a) = pair[0].as_atom() {
                            preds.push((a, pair[1].clone()));
                        }
                    }
                }
            }
            let slab = crate::slab_ec::get_slab(sid).ok_or("ec.slab/sum-where: unknown slab id")?;
            Value::int(slab.sum_where(sum_col, &preds))
        }
        "ec.slab/count-where" => {
            let sid = args[0].as_int().ok_or("ec.slab/count-where: expected slab id")? as u64;
            let mut preds: Vec<(AtomId, Value)> = Vec::new();
            if let Some(h) = args[1].as_heap() {
                if let HeapPayload::Vec(xs) = &h.payload {
                    for pair in xs.chunks_exact(2) {
                        if let Some(a) = pair[0].as_atom() {
                            preds.push((a, pair[1].clone()));
                        }
                    }
                }
            }
            let slab = crate::slab_ec::get_slab(sid).ok_or("ec.slab/count-where: unknown slab id")?;
            Value::int(slab.count_where(&preds) as i64)
        }
        "ec.anf/analyze-source" => {
            let src_str = args[0].as_str_owned().ok_or("ec.anf/analyze-source: expected source string")?;
            let src = src_str.as_bytes();
            let mut r_arena = crate::reader::ReaderArena::new();
            let mut a_arena = crate::anf::AnfArena::new();
            match crate::reader::Reader::read_all(src, &mut r_arena) {
                Err(e) => {
                    let mut m = Value::empty_map();
                    m = m.map_assoc(Value::keyword("ok"), Value::bool(false));
                    m = m.map_assoc(Value::keyword("error"), Value::string(&e.msg));
                    m = m.map_assoc(Value::keyword("offset"), Value::int(e.offset as i64));
                    m
                }
                Ok(forms) => {
                    let unit = crate::anf::Compiler::compile_unit(src, &r_arena, &forms, &mut a_arena);
                    let facts = crate::facts::FactTable::analyze_and_optimize(&mut a_arena, &unit.defs);
                    // Collect callees across the compiled unit's ANF nodes
                    let mut all_callees: std::collections::BTreeSet<String> = std::collections::BTreeSet::new();
                    for node in &a_arena.nodes {
                        if let crate::anf::AnfNode::Call { callee, .. } = node {
                            if let crate::anf::AnfNode::Global { name: sym, .. } | crate::anf::AnfNode::Var { sym, .. } = a_arena.nodes[callee.0 as usize] {
                                all_callees.insert(a_arena.sym_str(sym).to_string());
                            }
                        }
                    }
                    let mut defs_vec: Vec<Value> = Vec::with_capacity(facts.summaries.len());
                    for sum in &facts.summaries {
                        let mut dm = Value::empty_map();
                        dm = dm.map_assoc(Value::keyword("name"), Value::string(&sum.name));
                        dm = dm.map_assoc(Value::keyword("arity"), Value::int(sum.param_tags.len() as i64));
                        dm = dm.map_assoc(Value::keyword("pure?"), Value::bool(sum.pure));
                        dm = dm.map_assoc(Value::keyword("unbox?"), Value::bool(sum.unbox_eligible));
                        defs_vec.push(dm);
                    }
                    let callees_vec: Vec<Value> = all_callees.into_iter().map(|c| Value::string(&c)).collect();
                    let mut m = Value::empty_map();
                    m = m.map_assoc(Value::keyword("ok"), Value::bool(true));
                    m = m.map_assoc(Value::keyword("ns"), Value::string(&unit.ns));
                    m = m.map_assoc(Value::keyword("nodes"), Value::int(unit.nodes_emitted as i64));
                    m = m.map_assoc(Value::keyword("defs"), Value::vec(defs_vec));
                    m = m.map_assoc(Value::keyword("callees"), Value::vec(callees_vec));
                    m
                }
            }
        }
        "ec.anf/compile-js" => {
            let src_str = args[0].as_str_owned().ok_or("ec.anf/compile-js: expected source string")?;
            let src = src_str.as_bytes();
            let mut r_arena = crate::reader::ReaderArena::new();
            let mut a_arena = crate::anf::AnfArena::new();
            match crate::reader::Reader::read_all(src, &mut r_arena) {
                Err(e) => {
                    let mut m = Value::empty_map();
                    m = m.map_assoc(Value::keyword("ok"), Value::bool(false));
                    m = m.map_assoc(Value::keyword("error"), Value::string(&e.msg));
                    m
                }
                Ok(forms) => {
                    let unit = crate::anf::Compiler::compile_unit(src, &r_arena, &forms, &mut a_arena);
                    let js = crate::lower_js::JsEmitter::emit_unit(&a_arena, &unit);
                    let mut m = Value::empty_map();
                    m = m.map_assoc(Value::keyword("ok"), Value::bool(true));
                    m = m.map_assoc(Value::keyword("ns"), Value::string(&unit.ns));
                    m = m.map_assoc(Value::keyword("nodes"), Value::int(unit.nodes_emitted as i64));
                    m = m.map_assoc(Value::keyword("js"), Value::string(&js));
                    m
                }
            }
        }
        "ec.mem/freeze" => {
            crate::arena_ec::freeze_immortal(args[0].clone())
        }
        "ec.mem/arena-reset!" => {
            crate::arena_ec::arena_reset();
            Value::nil()
        }
        "ec.mem/arena-stats" => {
            let (used, cap, resets, bytes, objs) = crate::arena_ec::arena_stats();
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("used"), Value::int(used as i64));
            m = m.map_assoc(Value::keyword("cap"), Value::int(cap as i64));
            m = m.map_assoc(Value::keyword("resets"), Value::int(resets as i64));
            m = m.map_assoc(Value::keyword("bytes"), Value::int(bytes as i64));
            m = m.map_assoc(Value::keyword("objs"), Value::int(objs as i64));
            m
        }
        "ec.mem/arena-str" => {
            let s = args[0].as_str_owned().unwrap_or_else(|| format!("{}", args[0]));
            crate::arena_ec::arena_alloc_str(&s)
        }
        "ec.mem/arena-vec" => {
            let xs: Vec<Value> = match args[0].as_heap().map(|h| &h.payload) {
                Some(HeapPayload::Vec(v)) => v.clone(),
                _ => args.to_vec(),
            };
            crate::arena_ec::arena_alloc_vec(xs)
        }
        "ec.mem/arena?" => {
            Value::bool(args[0].is_arena())
        }
        "ec.mem/promote" => {
            crate::arena_ec::promote_if_arena(args[0].clone())
        }
        // ── ec.sys/* ─────────────────────────────────────────────────
        "ec.sys/env" => {
            let k = value_to_string_loose(&args[0]);
            let overlay = rt.world.read().unwrap().env_overlay.get(&k).cloned();
            if let Some(v) = overlay {
                Value::string(&v)
            } else {
                match std::env::var(&k) {
                    Ok(v) => Value::string(&v),
                    Err(_) => args.get(1).cloned().unwrap_or_else(Value::nil),
                }
            }
        }
        "ec.sys/fetch-env!" => {
            let k = value_to_string_loose(&args[0]);
            let overlay = rt.world.read().unwrap().env_overlay.get(&k).cloned();
            if let Some(v) = overlay {
                Value::string(&v)
            } else {
                match std::env::var(&k) {
                    Ok(v) => Value::string(&v),
                    Err(_) => return Err(format!("could not fetch environment variable \"{}\"", k)),
                }
            }
        }
        "ec.sys/envs" => {
            let mut m = Value::empty_map();
            for (k, v) in std::env::vars() {
                m = m.map_assoc(Value::string(&k), Value::string(&v));
            }
            for (k, v) in &rt.world.read().unwrap().env_overlay {
                m = m.map_assoc(Value::string(k), Value::string(v));
            }
            m
        }
        "ec.sys/runtime-id" => {
            static ID: OnceLock<Result<String, String>> = OnceLock::new();
            let id = ID.get_or_init(|| {
                #[cfg(target_os = "linux")]
                let path = std::path::PathBuf::from("/proc/self/exe");
                #[cfg(not(target_os = "linux"))]
                let path = std::env::current_exe().map_err(|e| e.to_string())?;
                let bytes = fs::read(path).map_err(|e| e.to_string())?;
                Ok(hex_encode(&Sha256::digest(&bytes), true))
            });
            Value::string(id.as_ref().map_err(Clone::clone)?)
        }
        "ec.sys/argv" => {
            let av: Vec<Value> = get_script_argv().into_iter().map(|s| Value::string(&s)).collect();
            Value::vec(av)
        }
        "ec.sys/cwd" => {
            if let Some(ref p) = rt.world.read().unwrap().cwd {
                Value::string(&p.to_string_lossy())
            } else {
                let p = std::env::current_dir().map_err(|e| e.to_string())?;
                Value::string(&p.to_string_lossy())
            }
        }
        "ec.sys/find-exec" => {
            let prog = value_to_string_loose(&args[0]);
            if prog.contains('/') {
                let p = Path::new(&prog);
                if p.is_file() {
                    Value::string(&prog)
                } else {
                    Value::nil()
                }
            } else {
                let path_var = std::env::var("PATH").unwrap_or_default();
                let mut found = Value::nil();
                for dir in path_var.split(':') {
                    let cand = Path::new(dir).join(&prog);
                    if cand.is_file() {
                        if let Ok(m) = fs::metadata(&cand) {
                            if (m.mode() & 0o111) != 0 {
                                found = Value::string(&cand.to_string_lossy());
                                break;
                            }
                        }
                    }
                }
                found
            }
        }
        "ec.sys/cmd" => {
            let prog = value_to_string_loose(&args[0]);
            let mut cmd_args: Vec<String> = Vec::new();
            if let Some(a1) = args.get(1) {
                if let Some(h) = a1.as_heap() {
                    if let HeapPayload::Vec(xs) = &h.payload {
                        cmd_args = xs.iter().map(value_to_string_loose).collect();
                    } else if let HeapPayload::Cons(_, _) = &h.payload {
                        let mut cur = a1.clone();
                        while let Some(ch) = cur.as_heap() {
                            if let HeapPayload::Cons(hd, tl) = &ch.payload {
                                cmd_args.push(value_to_string_loose(hd));
                                cur = tl.clone();
                            } else {
                                break;
                            }
                        }
                    }
                }
            }
            let mut command = Command::new(&prog);
            command.args(&cmd_args);
            let mut merge_stderr = false;
            if let Some(opts) = args.get(2) {
                if opts.map_get(&Value::keyword("stderr_to_stdout")).is_truthy() {
                    merge_stderr = true;
                }
                let cd = opts.map_get(&Value::keyword("cd"));
                if !cd.is_nil() {
                    command.current_dir(value_to_string_loose(&cd));
                }
                let env_val = opts.map_get(&Value::keyword("env"));
                if !env_val.is_nil() {
                    if let Some(h) = env_val.as_heap() {
                        match &h.payload {
                            HeapPayload::ChampMap(_) | HeapPayload::ShapeMap { .. } => {
                                for (k, v) in env_val.map_entries() {
                                    if v.is_nil() {
                                        command.env_remove(value_to_string_loose(&k));
                                    } else {
                                        command.env(value_to_string_loose(&k), value_to_string_loose(&v));
                                    }
                                }
                            }
                            HeapPayload::Vec(xs) => {
                                for pair in xs {
                                    if let Some(ph) = pair.as_heap() {
                                        let slice_opt: Option<&[Value]> = match &ph.payload {
                                            HeapPayload::Vec(kv) => Some(kv.as_slice()),
                                            HeapPayload::Tuple(kv) => Some(kv.as_ref()),
                                            _ => None,
                                        };
                                        if let Some(kv) = slice_opt {
                                            if kv.len() >= 2 {
                                                let k = value_to_string_loose(&kv[0]);
                                                if kv[1].is_nil() {
                                                    command.env_remove(&k);
                                                } else {
                                                    command.env(&k, value_to_string_loose(&kv[1]));
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                            _ => {}
                        }
                    }
                }
            }
            let input = args.get(2).map(|opts| opts.map_get(&Value::keyword("stdin")))
                .filter(|v| !v.is_nil());
            let out = if let Some(data) = input {
                let raw = value_bytes(&data);
                let mut child = command.stdin(Stdio::piped()).stdout(Stdio::piped())
                    .stderr(Stdio::piped()).spawn().map_err(|e| format!("ec.sys/cmd({prog}): {e}"))?;
                let mut stdin = child.stdin.take().ok_or("missing command stdin")?;
                // Drain output concurrently so a full pipe cannot block the child.
                let writer = std::thread::spawn(move || stdin.write_all(&raw));
                let output = child.wait_with_output().map_err(|e| e.to_string())?;
                let written = writer.join().map_err(|_| "command stdin writer failed")?;
                if output.status.success() { written.map_err(|e| e.to_string())?; }
                output
            } else {
                command.output().map_err(|e| format!("ec.sys/cmd({prog}): {e}"))?
            };
            let mut text = String::from_utf8_lossy(&out.stdout).into_owned();
            if merge_stderr && !out.stderr.is_empty() {
                text.push_str(&String::from_utf8_lossy(&out.stderr));
            }
            let code = out.status.code().unwrap_or(-1) as i64;
            Value::vec(vec![Value::string(&text), Value::int(code)])
        }
        "ec.sys/shell" => {
            let a0 = args.first().ok_or_else(|| "ec.sys/shell requires a program argument".to_string())?;
            let prog = value_to_string_loose(a0);
            let mut cmd_args: Vec<String> = Vec::new();
            if let Some(a1) = args.get(1) {
                if let Some(h) = a1.as_heap() {
                    if let HeapPayload::Vec(xs) = &h.payload {
                        cmd_args = xs.iter().map(value_to_string_loose).collect();
                    } else if let HeapPayload::Cons(_, _) = &h.payload {
                        let mut cur = a1.clone();
                        while let Some(ch) = cur.as_heap() {
                            if let HeapPayload::Cons(hd, tl) = &ch.payload {
                                cmd_args.push(value_to_string_loose(hd));
                                cur = tl.clone();
                            } else {
                                break;
                            }
                        }
                    }
                }
            }
            let mut command = Command::new(&prog);
            command.args(&cmd_args);
            if let Some(opts) = args.get(2) {
                let cd = opts.map_get(&Value::keyword("cd"));
                if !cd.is_nil() {
                    command.current_dir(value_to_string_loose(&cd));
                }
                let env_val = opts.map_get(&Value::keyword("env"));
                if !env_val.is_nil() {
                    for (k, v) in env_val.map_entries() {
                        if v.is_nil() {
                            command.env_remove(value_to_string_loose(&k));
                        } else {
                            command.env(value_to_string_loose(&k), value_to_string_loose(&v));
                        }
                    }
                }
            }
            let status = command
                .status()
                .map_err(|e| format!("ec.sys/shell({}): {}", prog, e))?;
            Value::int(status.code().unwrap_or(-1) as i64)
        }
        "ec.sys/exit" => {
            let code = args.first().and_then(|v| v.as_int()).unwrap_or(0) as i32;
            std::process::exit(code);
        }
        "ec.sys/write-out" => {
            let a0 = args.first().ok_or_else(|| "ec.sys/write-out requires 1 argument".to_string())?;
            let _ = write_value_bytes(a0, std::io::stdout().lock());
            Value::keyword("ok")
        }
        "ec.sys/write-err" => {
            let a0 = args.first().ok_or_else(|| "ec.sys/write-err requires 1 argument".to_string())?;
            let _ = write_value_bytes(a0, std::io::stderr().lock());
            Value::keyword("ok")
        }
        "ec.sys/write-iolist" => {
            let a0 = args.first().ok_or_else(|| "ec.sys/write-iolist requires 1 argument".to_string())?;
            let _ = write_iolist_bytes(a0, std::io::stdout().lock());
            Value::keyword("ok")
        }
        "ec.sys/write-iolist-err" => {
            let a0 = args.first().ok_or_else(|| "ec.sys/write-iolist-err requires 1 argument".to_string())?;
            let _ = write_iolist_bytes(a0, std::io::stderr().lock());
            Value::keyword("ok")
        }
        "compiler.jit/pre-jit-stats" => {
            let st = crate::ec_vm::last_pre_jit_stats();
            Value::empty_map()
                .map_assoc(Value::keyword("compiled-arities"), Value::int(st.compiled_arities as i64))
                .map_assoc(Value::keyword("code-bytes"), Value::int(st.total_code_bytes as i64))
                .map_assoc(Value::keyword("compile-us"), Value::int(st.compile_us as i64))
        }
        "compute.simd/alloc-ramp" => {
            let n = args.first().and_then(|v| v.as_int()).unwrap_or(0).max(0) as usize;
            let start = args.get(1).and_then(|v| v.as_float().or_else(|| v.as_int().map(|i| i as f64))).unwrap_or(0.0) as f32;
            let step = args.get(2).and_then(|v| v.as_float().or_else(|| v.as_int().map(|i| i as f64))).unwrap_or(1.0) as f32;
            let wrap = args.get(3).and_then(|v| v.as_int()).unwrap_or(0).max(0) as usize;
            Value::int(crate::runtime::typed_buf::alloc_f32_ramp(n, start, step, wrap) as i64)
        }
        "compute.simd/alloc-fill" => {
            let n = args.first().and_then(|v| v.as_int()).unwrap_or(0).max(0) as usize;
            let fill = args.get(1).and_then(|v| v.as_float().or_else(|| v.as_int().map(|i| i as f64))).unwrap_or(0.0) as f32;
            Value::int(crate::runtime::typed_buf::alloc_f32_fill(n, fill) as i64)
        }
        "compute.simd/sum" => {
            let id = args.first().and_then(|v| v.as_int()).ok_or("compute.simd/sum requires buf-id")? as u64;
            Value::float(crate::runtime::typed_buf::f32_sum(id)?)
        }
        "compute.simd/dot" => {
            let a = args.first().and_then(|v| v.as_int()).ok_or("compute.simd/dot requires (a b)")? as u64;
            let b = args.get(1).and_then(|v| v.as_int()).ok_or("compute.simd/dot requires (a b)")? as u64;
            Value::float(crate::runtime::typed_buf::f32_dot(a, b)?)
        }
        "compute.simd/fused-affine-clamp-sum" => {
            // Egglog-fused single-pass AVX2 JIT kernel: sum(clamp(scale * x + bias, lo, hi))
            // Runs 8-wide AVX2 FMA + VMAXPS/VMINPS with zero intermediate buffer allocation!
            use crate::runtime::typed_buf::{F32Op, compile_f32_kernel, run_f32_kernel_sum};
            let in_id = args.first().and_then(|v| v.as_int()).ok_or("requires (buf scale bias lo hi)")? as u64;
            let scale = args.get(1).and_then(|v| v.as_float().or_else(|| v.as_int().map(|i| i as f64))).unwrap_or(1.0) as f32;
            let bias = args.get(2).and_then(|v| v.as_float().or_else(|| v.as_int().map(|i| i as f64))).unwrap_or(0.0) as f32;
            let lo = args.get(3).and_then(|v| v.as_float().or_else(|| v.as_int().map(|i| i as f64))).unwrap_or(0.0) as f32;
            let hi = args.get(4).and_then(|v| v.as_float().or_else(|| v.as_int().map(|i| i as f64))).unwrap_or(1.0) as f32;
            let ops = vec![
                F32Op::Mul(0, 1),        // slot 3: x * scale
                F32Op::Add(3, 2),        // slot 4: x * scale + bias
                F32Op::Const(lo),        // slot 5: lo
                F32Op::Const(hi),        // slot 6: hi
                F32Op::Lt(4, 5),         // slot 7: y < lo
                F32Op::Select(7, 5, 4),  // slot 8: max(y, lo)
                F32Op::Gt(8, 6),         // slot 9: y2 > hi
                F32Op::Select(9, 6, 8),  // slot 10: clamp(y, lo, hi)
            ];
            let (kid, is_avx2, code_bytes) = compile_f32_kernel(ops, 10);
            let (sum, run_us) = run_f32_kernel_sum(kid, in_id, scale, bias)?;
            Value::empty_map()
                .map_assoc(Value::keyword("sum"), Value::float(sum))
                .map_assoc(Value::keyword("avx2?"), Value::bool(is_avx2))
                .map_assoc(Value::keyword("code-bytes"), Value::int(code_bytes as i64))
                .map_assoc(Value::keyword("run-us"), Value::float(run_us))
        }
        "compute.simd/fused-affine-clamp-sum-auto" => {
            use crate::runtime::typed_buf::{F32Op, compile_f32_kernel, f32_len, run_f32_kernel_sum_par};
            let in_id = args.first().and_then(|v| v.as_int()).ok_or("requires (buf scale bias lo hi)")? as u64;
            let scale = args.get(1).and_then(|v| v.as_float().or_else(|| v.as_int().map(|i| i as f64))).unwrap_or(1.0) as f32;
            let bias = args.get(2).and_then(|v| v.as_float().or_else(|| v.as_int().map(|i| i as f64))).unwrap_or(0.0) as f32;
            let lo = args.get(3).and_then(|v| v.as_float().or_else(|| v.as_int().map(|i| i as f64))).unwrap_or(-1.0e30) as f32;
            let hi = args.get(4).and_then(|v| v.as_float().or_else(|| v.as_int().map(|i| i as f64))).unwrap_or(1.0e30) as f32;
            let n = f32_len(in_id)?;
            let threads = if n >= 65536 {
                std::thread::available_parallelism().map(|t| t.get().min(8)).unwrap_or(4)
            } else {
                1
            };
            let ops = vec![
                F32Op::Mul(0, 1),
                F32Op::Add(3, 2),
                F32Op::Const(lo),
                F32Op::Const(hi),
                F32Op::Lt(4, 5),
                F32Op::Select(7, 5, 4),
                F32Op::Gt(8, 6),
                F32Op::Select(9, 6, 8),
            ];
            let (kid, is_avx2, code_bytes) = compile_f32_kernel(ops, 10);
            let (sum, run_us, used_threads) = run_f32_kernel_sum_par(kid, in_id, scale, bias, threads)?;
            let tier = if used_threads > 1 { "avx2-par" } else if is_avx2 { "avx2-1t" } else { "scalar-tile" };
            Value::empty_map()
                .map_assoc(Value::keyword("sum"), Value::float(sum))
                .map_assoc(Value::keyword("avx2?"), Value::bool(is_avx2))
                .map_assoc(Value::keyword("threads"), Value::int(used_threads as i64))
                .map_assoc(Value::keyword("tier"), Value::keyword(tier))
                .map_assoc(Value::keyword("code-bytes"), Value::int(code_bytes as i64))
                .map_assoc(Value::keyword("run-us"), Value::float(run_us))
        }
        "ec.io.files/watch-open" => {
            #[cfg(target_os = "linux")]
            {
                unsafe extern "C" {
                    fn inotify_init1(flags: i32) -> i32;
                }
                const IN_NONBLOCK: i32 = 0o4000;
                const IN_CLOEXEC: i32 = 0o2000000;
                let fd = unsafe { inotify_init1(IN_NONBLOCK | IN_CLOEXEC) };
                if fd < 0 {
                    Value::vec(vec![Value::keyword("error"), Value::string("inotify_init1 failed")])
                } else {
                    Value::vec(vec![Value::keyword("ok"), Value::int(fd as i64)])
                }
            }
            #[cfg(not(target_os = "linux"))]
            {
                Value::vec(vec![Value::keyword("error"), Value::string("inotify only supported on linux")])
            }
        }
        "ec.io.files/watch-add" => {
            #[cfg(target_os = "linux")]
            {
                unsafe extern "C" {
                    fn inotify_add_watch(fd: i32, pathname: *const std::ffi::c_char, mask: u32) -> i32;
                }
                const IN_MODIFY_CREATE_DELETE_MOVE: u32 = 0x0000_0002 | 0x0000_0100 | 0x0000_0200 | 0x0000_0040 | 0x0000_0080 | 0x0000_0008;
                let fd = args.first().and_then(|v| v.as_int()).ok_or("ec.io.files/watch-add requires (fd path)")? as i32;
                let path_s = value_to_string_loose(args.get(1).ok_or("ec.io.files/watch-add requires (fd path)")?);
                let cpath = std::ffi::CString::new(path_s).map_err(|_| "invalid path")?;
                let wd = unsafe { inotify_add_watch(fd, cpath.as_ptr(), IN_MODIFY_CREATE_DELETE_MOVE) };
                if wd < 0 {
                    Value::vec(vec![Value::keyword("error"), Value::string("inotify_add_watch failed")])
                } else {
                    Value::vec(vec![Value::keyword("ok"), Value::int(wd as i64)])
                }
            }
            #[cfg(not(target_os = "linux"))]
            {
                Value::vec(vec![Value::keyword("error"), Value::string("inotify only supported on linux")])
            }
        }
        "ec.io.files/watch-poll" => {
            #[cfg(target_os = "linux")]
            {
                unsafe extern "C" {
                    fn read(fd: i32, buf: *mut core::ffi::c_void, count: usize) -> isize;
                }
                let fd = args.first().and_then(|v| v.as_int()).ok_or("ec.io.files/watch-poll requires (fd)")? as i32;
                let mut buf = [0u8; 4096];
                let n = unsafe { read(fd, buf.as_mut_ptr() as *mut core::ffi::c_void, buf.len()) };
                let mut events = Vec::new();
                if n > 0 {
                    let mut off = 0usize;
                    let total = n as usize;
                    while off + 16 <= total {
                        let wd = i32::from_ne_bytes([buf[off], buf[off+1], buf[off+2], buf[off+3]]);
                        let mask = u32::from_ne_bytes([buf[off+4], buf[off+5], buf[off+6], buf[off+7]]);
                        let name_len = u32::from_ne_bytes([buf[off+12], buf[off+13], buf[off+14], buf[off+15]]) as usize;
                        off += 16;
                        let end = (off + name_len).min(total);
                        let raw_name = &buf[off..end];
                        let nul = raw_name.iter().position(|&b| b == 0).unwrap_or(raw_name.len());
                        let name_s = String::from_utf8_lossy(&raw_name[..nul]).into_owned();
                        off = end;
                        if !name_s.is_empty() {
                            events.push(
                                Value::empty_map()
                                    .map_assoc(Value::keyword("wd"), Value::int(wd as i64))
                                    .map_assoc(Value::keyword("mask"), Value::int(mask as i64))
                                    .map_assoc(Value::keyword("name"), Value::string(&name_s))
                            );
                        }
                    }
                }
                Value::vec(events)
            }
            #[cfg(not(target_os = "linux"))]
            {
                Value::vec(vec![])
            }
        }
        "ec.io.files/watch-close" => {
            #[cfg(target_os = "linux")]
            {
                unsafe extern "C" {
                    fn close(fd: i32) -> i32;
                }
                let fd = args.first().and_then(|v| v.as_int()).ok_or("ec.io.files/watch-close requires (fd)")? as i32;
                unsafe { close(fd); }
                Value::keyword("ok")
            }
            #[cfg(not(target_os = "linux"))]
            {
                Value::keyword("ok")
            }
        }
        "compute.simd/free" => {
            let id = args.first().and_then(|v| v.as_int()).ok_or("compute.simd/free requires buf-id")? as u64;
            crate::runtime::typed_buf::free_buf(id);
            Value::keyword("ok")
        }
        "dev.verify/check-source" => {
            let (label, src) = match args.len() {
                1 => ("<eval>".to_string(), value_to_string_loose(&args[0])),
                2 => (value_to_string_loose(&args[0]), value_to_string_loose(&args[1])),
                _ => return Err("dev.verify/check-source requires (src) or (label src)".to_string()),
            };
            let rep = crate::analysis::verify::verify_source_bytes(&label, src.as_bytes())?;
            let findings: Vec<Value> = rep.findings.into_iter().map(|f| {
                Value::empty_map()
                    .map_assoc(Value::keyword("severity"), Value::string(f.severity))
                    .map_assoc(Value::keyword("rule"), Value::string(f.rule))
                    .map_assoc(Value::keyword("fn"), Value::string(&f.fn_name))
                    .map_assoc(Value::keyword("message"), Value::string(&f.message))
            }).collect();
            Value::empty_map()
                .map_assoc(Value::keyword("defs"), Value::int(rep.defs as i64))
                .map_assoc(Value::keyword("pure-defs"), Value::int(rep.pure_defs as i64))
                .map_assoc(Value::keyword("unbox-defs"), Value::int(rep.unbox_eligible as i64))
                .map_assoc(Value::keyword("findings"), Value::vec(findings))
        }
        "ec.sys/unique-id" => Value::int(next_unique_int()),
        "ec.sys/pid" => Value::string(&std::process::id().to_string()),
        "ec.sys/tmp-dir" => Value::string(&std::env::temp_dir().to_string_lossy()),
        "ec.sys/set-env!" => {
            let k = value_to_string_loose(&args[0]);
            if realm_id > 0 {
                let mut w = rt.world.write().unwrap();
                if let Some(ref caps) = w.caps {
                    if !caps.allow_env_write {
                        return Err(":capability-denied ec.sys/set-env!".into());
                    }
                }
                if args.get(1).map(|v| v.is_nil()).unwrap_or(true) {
                    w.env_overlay.remove(&k);
                } else {
                    w.env_overlay.insert(k, value_to_string_loose(&args[1]));
                }
            } else if args.get(1).map(|v| v.is_nil()).unwrap_or(true) {
                std::env::remove_var(&k);
            } else {
                std::env::set_var(&k, value_to_string_loose(&args[1]));
            }
            Value::keyword("ok")
        }

        // ── ec.io.files/* (realm cwd-resolved + RI-5 TenantCaps checked) ───
        "ec.io.files/read" => {
            let p = resolve_realm_fs_path(rt, &value_to_string_loose(&args[0]), name)?;
            let bytes = fs::read(&p).map_err(|e| format!("ec.io.files/read({}): {}", p, e))?;
            match String::from_utf8(bytes) {
                Ok(s) => Value::string(&s),
                Err(e) => Value::bytes(&e.into_bytes()),
            }
        }
        "ec.io.files/write" => {
            let p = resolve_realm_fs_path(rt, &value_to_string_loose(&args[0]), name)?;
            with_value_bytes(&args[1], |data| fs::write(&p, data))
                .map_err(|e| format!("ec.io.files/write({}): {}", p, e))?;
            Value::keyword("ok")
        }
        "ec.io.files/append" => {
            let p = resolve_realm_fs_path(rt, &value_to_string_loose(&args[0]), name)?;
            let mut f = OpenOptions::new()
                .create(true)
                .append(true)
                .open(&p)
                .map_err(|e| format!("ec.io.files/append({}): {}", p, e))?;
            with_value_bytes(&args[1], |data| f.write_all(data)).map_err(|e| e.to_string())?;
            Value::keyword("ok")
        }
        "ec.io.files/exists?" => {
            let p = resolve_realm_fs_path(rt, &value_to_string_loose(&args[0]), name)?;
            Value::bool(Path::new(&p).exists())
        }
        "ec.io.files/dir?" => {
            let p = resolve_realm_fs_path(rt, &value_to_string_loose(&args[0]), name)?;
            Value::bool(Path::new(&p).is_dir())
        }
        "ec.io.files/file?" => {
            let p = resolve_realm_fs_path(rt, &value_to_string_loose(&args[0]), name)?;
            Value::bool(Path::new(&p).is_file())
        }
        "ec.io.files/ls" => {
            let p = resolve_realm_fs_path(rt, &value_to_string_loose(&args[0]), name)?;
            let names = fast_ls_names(&p).map_err(|e| format!("ec.io.files/ls({}): {}", p, e))?;
            Value::vec(names.into_iter().map(|s| Value::string(&s)).collect())
        }
        "ec.io.files/ls-stat" => {
            let p = resolve_realm_fs_path(rt, &value_to_string_loose(&args[0]), name)?;
            let opts = args.get(1);
            let follow = opts
                .map(|o| {
                    o.map_get(&Value::keyword("follow")).is_truthy()
                        || o.map_get(&Value::keyword("dereference")).is_truthy()
                })
                .unwrap_or(false);
            let read_links = opts
                .map(|o| o.map_get(&Value::keyword("read-links")).is_truthy())
                .unwrap_or(false);
            let check_links = opts
                .map(|o| o.map_get(&Value::keyword("check-links")).is_truthy())
                .unwrap_or(false);
            let all = opts
                .map(|o| {
                    let v = o.map_get(&Value::keyword("all"));
                    if v.is_nil() { true } else { v.is_truthy() }
                })
                .unwrap_or(true);
            let include_dots = opts
                .map(|o| o.map_get(&Value::keyword("include-dots")).is_truthy())
                .unwrap_or(false);
            let resolve_names = opts
                .map(|o| {
                    let v = o.map_get(&Value::keyword("resolve-names"));
                    if v.is_nil() { true } else { v.is_truthy() }
                })
                .unwrap_or(true);
            fs_ls_stat(&p, follow, read_links, check_links, all, include_dots, resolve_names)
        }
        "ec.io.files/mkdir" => {
            let p = resolve_realm_fs_path(rt, &value_to_string_loose(&args[0]), name)?;
            fs::create_dir(&p).map_err(|e| format!("ec.io.files/mkdir({}): {}", p, e))?;
            Value::keyword("ok")
        }
        "ec.io.files/mkdir-p" => {
            let p = resolve_realm_fs_path(rt, &value_to_string_loose(&args[0]), name)?;
            fs::create_dir_all(&p).map_err(|e| format!("ec.io.files/mkdir-p({}): {}", p, e))?;
            Value::keyword("ok")
        }
        "ec.io.files/rm" => {
            let p = resolve_realm_fs_path(rt, &value_to_string_loose(&args[0]), name)?;
            match fs::remove_file(&p) {
                Ok(()) => Value::keyword("ok"),
                Err(e) => Value::vec(vec![Value::keyword("error"), Value::string(&e.to_string())]),
            }
        }
        "ec.io.files/rm-rf" => {
            let p = resolve_realm_fs_path(rt, &value_to_string_loose(&args[0]), name)?;
            let path = Path::new(&p);
            if !path.exists() {
                Value::vec(vec![Value::keyword("ok"), Value::vec(vec![])])
            } else if path.is_dir() {
                match fs::remove_dir_all(path) {
                    Ok(()) => Value::vec(vec![Value::keyword("ok"), Value::vec(vec![Value::string(&p)])]),
                    Err(e) => Value::vec(vec![Value::keyword("error"), Value::string(&e.to_string())]),
                }
            } else {
                match fs::remove_file(path) {
                    Ok(()) => Value::vec(vec![Value::keyword("ok"), Value::vec(vec![Value::string(&p)])]),
                    Err(e) => Value::vec(vec![Value::keyword("error"), Value::string(&e.to_string())]),
                }
            }
        }
        "ec.io.files/rename" => {
            let src = resolve_realm_fs_path(rt, &value_to_string_loose(&args[0]), name)?;
            let dst = resolve_realm_fs_path(rt, &value_to_string_loose(&args[1]), name)?;
            match fs::rename(&src, &dst) {
                Ok(()) => Value::keyword("ok"),
                Err(e) => Value::vec(vec![Value::keyword("error"), Value::string(&e.to_string())]),
            }
        }
        "ec.io.files/stat" => {
            let p = resolve_realm_fs_path(rt, &value_to_string_loose(&args[0]), name)?;
            match fs::metadata(&p) {
                Ok(m) => Value::vec(vec![Value::keyword("ok"), stat_to_map(&m)]),
                Err(e) => Value::vec(vec![Value::keyword("error"), Value::string(&e.to_string())]),
            }
        }
        "ec.io.files/lstat" => {
            let p = resolve_realm_fs_path(rt, &value_to_string_loose(&args[0]), name)?;
            match fs::symlink_metadata(&p) {
                Ok(m) => Value::vec(vec![Value::keyword("ok"), stat_to_map(&m)]),
                Err(e) => Value::vec(vec![Value::keyword("error"), Value::string(&e.to_string())]),
            }
        }
        "ec.io.files/read-link" => {
            let p = resolve_realm_fs_path(rt, &value_to_string_loose(&args[0]), name)?;
            match fs::read_link(&p) {
                Ok(t) => Value::vec(vec![Value::keyword("ok"), Value::string(&t.to_string_lossy())]),
                Err(e) => Value::vec(vec![Value::keyword("error"), Value::string(&e.to_string())]),
            }
        }
        "ec.io.files/symlink" => {
            let target = resolve_realm_fs_path(rt, &value_to_string_loose(&args[0]), name)?;
            let link = resolve_realm_fs_path(rt, &value_to_string_loose(&args[1]), name)?;
            match std::os::unix::fs::symlink(&target, &link) {
                Ok(()) => Value::keyword("ok"),
                Err(e) => Value::vec(vec![Value::keyword("error"), Value::string(&e.to_string())]),
            }
        }
        "ec.io.files/sync" => {
            let p = resolve_realm_fs_path(rt, &value_to_string_loose(&args[0]), name)?;
            let f = fs::File::open(&p).map_err(|e| format!("ec.io.files/sync({}): {}", p, e))?;
            f.sync_all().map_err(|e| format!("ec.io.files/sync({}): {}", p, e))?;
            Value::keyword("ok")
        }
        "ec.io.files/chmod" => {
            let p = resolve_realm_fs_path(rt, &value_to_string_loose(&args[0]), name)?;
            let mode = args[1].as_int().unwrap_or(0o644) as u32;
            fs::set_permissions(&p, fs::Permissions::from_mode(mode))
                .map_err(|e| format!("ec.io.files/chmod({}): {}", p, e))?;
            Value::keyword("ok")
        }
        "ec.io.files/read-lines" => {
            let p = resolve_realm_fs_path(rt, &value_to_string_loose(&args[0]), name)?;
            let text = fs::read_to_string(&p).map_err(|e| format!("ec.io.files/read-lines({}): {}", p, e))?;
            let lines: Vec<Value> = text.split_inclusive('\n').map(Value::string).collect();
            Value::vec(lines)
        }
        "ec.io.files/glob" => {
            let pat = value_to_string_loose(&args[0]);
            Value::vec(fs_glob(&pat).into_iter().map(|s| Value::string(&s)).collect())
        }
        "ec.io.files/expand-path" => {
            let p = value_to_string_loose(&args[0]);
            let base = args.get(1).map(value_to_string_loose);
            let expanded = expand_path_native(&p, base.as_deref());
            Value::string(&expanded)
        }

        // ── ec.str/* ─────────────────────────────────────────────────
        "ec.str/trim" => Value::string(value_to_string_loose(&args[0]).trim()),
        "ec.str/trim-left" => Value::string(value_to_string_loose(&args[0]).trim_start()),
        "ec.str/trim-right" => Value::string(value_to_string_loose(&args[0]).trim_end()),
        "ec.str/downcase" => Value::string(&value_to_string_loose(&args[0]).to_lowercase()),
        "ec.str/upcase" => Value::string(&value_to_string_loose(&args[0]).to_uppercase()),
        "ec.str/starts-with?" => {
            let s = value_to_string_loose(&args[0]);
            let p = value_to_string_loose(&args[1]);
            Value::bool(s.starts_with(&p))
        }
        "ec.str/ends-with?" => {
            let s = value_to_string_loose(&args[0]);
            let p = value_to_string_loose(&args[1]);
            Value::bool(s.ends_with(&p))
        }
        "ec.str/contains?" => {
            let s = value_to_string_loose(&args[0]);
            let sub = value_to_string_loose(&args[1]);
            Value::bool(s.contains(&sub))
        }
        "ec.str/index-of" => {
            let s = value_to_string_loose(&args[0]);
            let sub = value_to_string_loose(&args[1]);
            let from_char = args.get(2).and_then(|v| v.as_int()).unwrap_or(0).max(0) as usize;
            let chars: Vec<char> = s.chars().collect();
            if from_char > chars.len() {
                Value::nil()
            } else {
                let tail: String = chars[from_char..].iter().collect();
                if let Some(byte_idx) = tail.find(&sub) {
                    let char_off = tail[..byte_idx].chars().count();
                    Value::int((from_char + char_off) as i64)
                } else {
                    Value::nil()
                }
            }
        }
        "ec.str/last-index-of" => {
            let s = value_to_string_loose(&args[0]);
            let sub = value_to_string_loose(&args[1]);
            if let Some(byte_idx) = s.rfind(&sub) {
                Value::int(s[..byte_idx].chars().count() as i64)
            } else {
                Value::nil()
            }
        }
        "ec.str/split" => {
            let mut s_buf = [0u8; 5];
            let mut s_owned = String::new();
            let s = borrow_str_loose(&args[0], &mut s_buf, &mut s_owned);
            if args.len() == 1 {
                let parts: Vec<Value> = s.split_whitespace().map(Value::string).collect();
                Value::vec(parts)
            } else if let Some(pat) = args[1].as_regex() {
                let re = get_or_compile_regex(pat, "")?;
                let limit = args.get(2).and_then(|v| v.as_int()).map(|n| n as usize);
                Value::vec(re.split(s, limit).into_iter().map(|p| Value::string(&p)).collect())
            } else {
                let mut sep_buf = [0u8; 5];
                let mut sep_owned = String::new();
                let sep = borrow_str_loose(&args[1], &mut sep_buf, &mut sep_owned);
                let (trim, parts_lim) = if let Some(o) = args.get(2) {
                    (
                        o.map_get(&Value::keyword("trim")).is_truthy(),
                        o.map_get(&Value::keyword("parts")).as_int().map(|n| n as usize),
                    )
                } else {
                    (false, None)
                };
                let vals: Vec<Value> = if let Some(n) = parts_lim {
                    s.splitn(n, sep)
                        .filter(|p| !trim || !p.is_empty())
                        .map(Value::string)
                        .collect()
                } else if sep.is_empty() {
                    let mut cbuf = [0u8; 4];
                    s.chars()
                        .map(|c| Value::string(c.encode_utf8(&mut cbuf)))
                        .collect()
                } else {
                    s.split(sep)
                        .filter(|p| !trim || !p.is_empty())
                        .map(Value::string)
                        .collect()
                };
                Value::vec(vals)
            }
        }
        "ec.str/join" => {
            let (sep, coll) = if args.len() >= 2 {
                (value_to_string_loose(&args[0]), &args[1])
            } else if args.len() == 1 {
                (String::new(), &args[0])
            } else {
                return Err("ec.str/join expects 1 or 2 args".into());
            };
            Value::string(&fast_str_join(&sep, coll, rt)?)
        }
        "ec.str/replace" => {
            let s = value_to_string_loose(&args[0]);
            let rep = value_to_string_loose(&args[2]);
            if let Some(pat) = args[1].as_regex() {
                let re = get_or_compile_regex(pat, "")?;
                let global = args
                    .get(3)
                    .map(|o| !o.map_get(&Value::keyword("global")).as_bool().unwrap_or(true) == false)
                    .unwrap_or(true);
                Value::string(&re.replace(&s, &rep, global))
            } else {
                let pat = value_to_string_loose(&args[1]);
                Value::string(&s.replace(&pat, &rep))
            }
        }
        "ec.str/byte-size" => Value::int(value_bytes(&args[0]).len() as i64),
        "ec.str/length" => Value::int(value_to_string_loose(&args[0]).chars().count() as i64),
        "ec.str/codepoints" => {
            let s = value_to_string_loose(&args[0]);
            let cps: Vec<Value> = s.chars().map(|c| Value::int(c as i64)).collect();
            Value::list_from_slice(&cps)
        }
        "ec.str/graphemes" => {
            let s = value_to_string_loose(&args[0]);
            let gs: Vec<Value> = s.chars().map(|c| Value::string(&c.to_string())).collect();
            Value::vec(gs)
        }
        "ec.str/byte-slice" => {
            let text = args.first().and_then(Value::as_str_owned).ok_or("expected UTF-8 string")?;
            let start = args.get(1).and_then(|v| v.as_int()).ok_or("expected byte offset")? as usize;
            let end = args.get(2).and_then(|v| v.as_int()).ok_or("expected byte offset")? as usize;
            Value::string(text.get(start..end).ok_or("invalid UTF-8 byte span")?)
        }
        "ec.str/subs" => {
            let s = value_to_string_loose(&args[0]);
            let chars: Vec<char> = s.chars().collect();
            let start = args[1].as_int().unwrap_or(0).clamp(0, chars.len() as i64) as usize;
            let end = args
                .get(2)
                .and_then(|v| v.as_int())
                .unwrap_or(chars.len() as i64)
                .clamp(start as i64, chars.len() as i64) as usize;
            let sub: String = chars[start..end].iter().collect();
            Value::string(&sub)
        }
        "ec.str/slice" => {
            let s = value_to_string_loose(&args[0]);
            let chars: Vec<char> = s.chars().collect();
            let len = chars.len() as i64;
            let mut start = args[1].as_int().unwrap_or(0);
            if start < 0 {
                start = (len + start).max(0);
            }
            let take = args.get(2).and_then(|v| v.as_int()).unwrap_or(len - start).max(0);
            let s_idx = (start as usize).min(chars.len());
            let e_idx = (s_idx + take as usize).min(chars.len());
            let sub: String = chars[s_idx..e_idx].iter().collect();
            Value::string(&sub)
        }
        "ec.str/last" => {
            let s = value_to_string_loose(&args[0]);
            match s.chars().last() {
                Some(c) => Value::string(&c.to_string()),
                None => Value::nil(),
            }
        }
        "ec.str/parse-int" => {
            let s = value_to_string_loose(&args[0]);
            let trimmed = s.trim();
            let base = args.get(1).and_then(|v| v.as_int()).unwrap_or(10) as u32;
            let mut end = 0;
            let bytes = trimmed.as_bytes();
            if !bytes.is_empty() && (bytes[0] == b'-' || bytes[0] == b'+') {
                end = 1;
            }
            while end < bytes.len() && (bytes[end] as char).is_digit(base) {
                end += 1;
            }
            if end == 0 || (end == 1 && (bytes[0] == b'-' || bytes[0] == b'+')) {
                Value::keyword("error")
            } else {
                match i64::from_str_radix(&trimmed[..end], base) {
                    Ok(n) => Value::tuple(vec![Value::int(n), Value::string(&trimmed[end..])]),
                    Err(_) => Value::keyword("error"),
                }
            }
        }
        "ec.str/parse-float" => {
            let s = value_to_string_loose(&args[0]);
            match s.trim().parse::<f64>() {
                Ok(f) => Value::float(f),
                Err(_) => Value::nil(),
            }
        }
        "ec.str/pad-leading" => {
            let s = value_to_string_loose(&args[0]);
            let count = args.get(1).and_then(|v| v.as_int()).unwrap_or(0).max(0) as usize;
            let pad = args.get(2).map(value_to_string_loose).unwrap_or_else(|| " ".to_string());
            let cur_len = s.chars().count();
            if cur_len >= count || pad.is_empty() {
                Value::string(&s)
            } else {
                let need = count - cur_len;
                let mut out = String::with_capacity(s.len() + need * pad.len());
                let pad_chars: Vec<char> = pad.chars().collect();
                for i in 0..need {
                    out.push(pad_chars[i % pad_chars.len()]);
                }
                out.push_str(&s);
                Value::string(&out)
            }
        }
        "ec.str/binary-part" => {
            let raw = value_bytes(&args[0]);
            let start = args.get(1).and_then(|v| v.as_int()).unwrap_or(0);
            let len = args.get(2).and_then(|v| v.as_int()).unwrap_or(0);
            let (s_idx, e_idx) = if len >= 0 {
                (start.max(0) as usize, (start + len).max(0) as usize)
            } else {
                ((start + len).max(0) as usize, start.max(0) as usize)
            };
            let s_clamped = s_idx.min(raw.len());
            let e_clamped = e_idx.min(raw.len()).max(s_clamped);
            let slice = &raw[s_clamped..e_clamped];
            match std::str::from_utf8(slice) {
                Ok(txt) => Value::string(txt),
                Err(_) => Value::bytes(slice),
            }
        }
        "ec.str/from-unicode" => {
            fn push_uni(v: &Value, out: &mut String) {
                if v.is_nil() || v.is_empty_list() { return; }
                if let Some(i) = v.as_int() {
                    if let Some(ch) = char::from_u32(i as u32) {
                        out.push(ch);
                    }
                    return;
                }
                if let Some(s) = v.as_str_owned() {
                    out.push_str(&s);
                    return;
                }
                if let Some(h) = v.as_heap() {
                    match &h.payload {
                        HeapPayload::Str { buf, start, len } | HeapPayload::Bytes { buf, start, len } => {
                            out.push_str(&String::from_utf8_lossy(&buf[*start as usize..(*start + *len) as usize]));
                        }
                        HeapPayload::Vec(xs) => {
                            for x in xs.iter() { push_uni(x, out); }
                        }
                        HeapPayload::Cons(_, _) => {
                            let mut cur = v.clone();
                            while let Some(ch) = cur.as_heap() {
                                if let HeapPayload::Cons(hd, tl) = &ch.payload {
                                    push_uni(hd, out);
                                    cur = tl.clone();
                                } else { break; }
                            }
                        }
                        _ => {}
                    }
                }
            }
            let mut out = String::new();
            push_uni(&args[0], &mut out);
            Value::string(&out)
        }
        "ec.data.bytes/from-iolist" => {
            // Lazy sequences (map/concat/for results) are realized first;
            // otherwise they would be flattened as their printed form.
            let input = realize_iolist(rt, &args[0])?;
            let mut out = Vec::with_capacity(iolist_size_hint(&input));
            flatten_iolist(&input, &mut out);
            raw_bytes_to_value(out)
        }
        "ec.data.bytes/to-list" => {
            let raw = value_bytes(&args[0]);
            let items: Vec<Value> = raw.into_iter().map(|b| Value::int(b as i64)).collect();
            Value::list_from_slice(&items)
        }
        "ec.data.bytes/at" => {
            let pos = args.get(1).and_then(|v| v.as_int()).unwrap_or(0) as usize;
            with_value_bytes(&args[0], |raw| {
                raw.get(pos).map(|&byte| Value::int(byte as i64)).ok_or_else(|| {
                    format!("ec.data.bytes/at: index {} out of bounds (len={})", pos, raw.len())
                })
            })?
        }
        "ec.data.bytes/copy" => {
            let raw = value_bytes(&args[0]);
            let n = args.get(1).and_then(|v| v.as_int()).unwrap_or(1).max(0) as usize;
            let mut out = Vec::with_capacity(raw.len() * n);
            for _ in 0..n { out.extend_from_slice(&raw); }
            Value::bytes(&out)
        }
        "ec.data.bytes/part" => {
            let start = args.get(1).and_then(|v| v.as_int()).unwrap_or(0);
            let len = args.get(2).and_then(|v| v.as_int()).unwrap_or(0);
            let end = start.saturating_add(len);
            with_value_bytes(&args[0], |raw| {
                let begin = (start.min(end).max(0) as usize).min(raw.len());
                let limit = (start.max(end).max(0) as usize).min(raw.len());
                Value::bytes(&raw[begin..limit])
            })
        }
        "ec.data.bytes/encode-unsigned" => {
            let mut buf = if let Some(n) = args[0].as_int().filter(|n| *n >= 0) {
                let len = (64 - n.leading_zeros()).div_ceil(8).max(1) as usize;
                n.to_le_bytes()[..len].to_vec()
            } else {
                let n = args[0].as_bigint().filter(|n| !n.neg)
                    .ok_or("encode-unsigned requires a nonnegative integer")?;
                magnitude_le(&n)
            };
            if !args.get(1).and_then(|v| v.as_atom()).is_some_and(|a| atom_name(a) == "little") {
                buf.reverse();
            }
            Value::bytes(&buf)
        }
        "ec.data.bytes/decode-unsigned" => {
            let mut raw = value_bytes(&args[0]);
            if !args.get(1).and_then(|v| v.as_atom()).is_some_and(|a| atom_name(a) == "little") {
                raw.reverse();
            }
            integer_from_le(&raw, false)
        }
        "ec.data.bytes/hex-decode" => {
            let s = value_to_string_loose(&args[0]);
            let bytes = s.as_bytes();
            let mut out = Vec::with_capacity(bytes.len() / 2);
            let mut i = 0;
            while i + 1 < bytes.len() {
                let hi = (bytes[i] as char).to_digit(16).unwrap_or(0);
                let lo = (bytes[i + 1] as char).to_digit(16).unwrap_or(0);
                out.push(((hi << 4) | lo) as u8);
                i += 2;
            }
            Value::bytes(&out)
        }
        "ec.data.bytes/zlib-compress" => {
            let raw = value_bytes(&args[0]);
            Value::bytes(&crate::zlib_ec::zlib_compress(&raw))
        }
        "ec.data.bytes/zlib-uncompress" => {
            let raw = value_bytes(&args[0]);
            let out = crate::zlib_ec::zlib_uncompress(&raw)?;
            match std::str::from_utf8(&out) {
                Ok(s) => Value::string(s),
                Err(_) => Value::bytes(&out),
            }
        }
        "ec.data.bytes/gzip" => {
            let raw = value_bytes(&args[0]);
            Value::bytes(&crate::zlib_ec::gzip_compress(&raw))
        }
        "ec.data.bytes/gunzip" => {
            let raw = value_bytes(&args[0]);
            let out = crate::zlib_ec::gzip_uncompress(&raw)?;
            match std::str::from_utf8(&out) {
                Ok(s) => Value::string(s),
                Err(_) => Value::bytes(&out),
            }
        }
        "ec.data.bytes/term-encode" => {
            let mut out = vec![131u8];
            etf_encode_term(&args[0], &mut out);
            Value::bytes(&out)
        }
        "ec.data.bytes/decode-persisted" => {
            let [bytes, records] = args else { return Err("expected bytes and record table".into()); };
            let raw = value_bytes(bytes);
            if raw.len() > 16_777_216 || raw.first() != Some(&131) || !records.is_map_like() {
                return Err("invalid persisted data".into());
            }
            let mut pos = 1;
            let value = decode_term_inner(&raw, &mut pos, Some(records), 0, &mut 131_072)?;
            if pos != raw.len() { return Err("trailing persisted data".into()); }
            value
        }
        "ec.data.bytes/term-decode" => {
            let raw = value_bytes(&args[0]);
            if raw.first() == Some(&131u8) {
                let mut pos = 1usize;
                etf_decode_term(&raw, &mut pos)?
            } else {
                return Err(format!("ec.data.bytes/term-decode: invalid ETF header (len={})", raw.len()));
            }
        }
        "ec.data.bytes/size" => with_value_bytes(&args[0], |raw| Value::int(raw.len() as i64)),
        "ec.data.bytes/concat" => {
            // [a b ...] → one raw binary, byte-for-byte, whatever the encoding.
            let mut out = Vec::new();
            for a in args {
                with_value_bytes(a, |raw| out.extend_from_slice(raw));
            }
            Value::bytes(&out)
        }
        "ec.data.bytes/index-of" => {
            // [hay needle from?] → first byte offset ≥ from, or nil.
            let needle = value_bytes(&args[1]);
            let from = args.get(2).and_then(|v| v.as_int()).unwrap_or(0).max(0) as usize;
            with_value_bytes(&args[0], |hay| {
                if needle.is_empty() || from > hay.len() {
                    return if needle.is_empty() { Value::int(from.min(hay.len()) as i64) } else { Value::nil() };
                }
                match hay[from..].windows(needle.len()).position(|w| w == needle.as_slice()) {
                    Some(i) => Value::int((from + i) as i64),
                    None => Value::nil(),
                }
            })
        }
        "ec.data.bytes/replace-all" => {
            // [hay needle with] → every occurrence replaced, byte-exact.
            let needle = value_bytes(&args[1]);
            let with = value_bytes(&args[2]);
            with_value_bytes(&args[0], |hay| {
                if needle.is_empty() {
                    return Value::bytes(hay);
                }
                let mut out = Vec::with_capacity(hay.len());
                let mut i = 0;
                while i < hay.len() {
                    if hay.len() - i >= needle.len() && &hay[i..i + needle.len()] == needle.as_slice() {
                        out.extend_from_slice(&with);
                        i += needle.len();
                    } else {
                        out.push(hay[i]);
                        i += 1;
                    }
                }
                Value::bytes(&out)
            })
        }
        "ec.data.bytes/utf8" => {
            // raw bytes → string when valid UTF-8, else nil (never lossy).
            let raw = value_bytes(&args[0]);
            match String::from_utf8(raw) {
                Ok(s) => Value::string(&s),
                Err(_) => Value::nil(),
            }
        }
        "ec.data.bytes/valid-utf8?" => {
            let raw = value_bytes(&args[0]);
            Value::bool(std::str::from_utf8(&raw).is_ok())
        }
        "ec.str/binary-match" => {
            let hay = value_bytes(&args[0]);
            let pat = value_bytes(&args[1]);
            if pat.is_empty() {
                Value::tuple(vec![Value::int(0), Value::int(0)])
            } else if let Some(pos) = hay.windows(pat.len()).position(|w| w == pat.as_slice()) {
                Value::tuple(vec![Value::int(pos as i64), Value::int(pat.len() as i64)])
            } else {
                Value::keyword("nomatch")
            }
        }

        // ── ec.re/* ──────────────────────────────────────────────────
        "ec.re/regex?" => Value::bool(matches!(
            args.first().and_then(|v| v.as_heap()).map(|h| &h.payload),
            Some(HeapPayload::Regex(_))
        )),
        "ec.re/compile" => {
            // A pattern must be a string or a regex. Coercing anything else
            // loosely turns an absent pattern into the literal source of its
            // printed form, which then silently matches ordinary text.
            let first = args.first().ok_or("ec.re/compile expects a pattern")?;
            let is_regex = matches!(first.as_heap().map(|h| &h.payload), Some(HeapPayload::Regex(_)));
            if !is_regex && first.as_str_owned().is_none() {
                return Err(format!("ec.re/compile expects a string or regex pattern, got {}", first));
            }
            if is_regex && args.len() < 2 {
                first.clone()
            } else {
                let pat = first.as_regex().map(|r| r.to_string()).unwrap_or_else(|| value_to_string_loose(first));
                let opts = args.get(1).map(value_to_string_loose).unwrap_or_default();
                let full = if opts.is_empty() {
                    pat
                } else {
                    format!("(?{}){}", opts, pat)
                };
                let _ = get_or_compile_regex(&full, "")?;
                Value::regex(&full)
            }
        }
        "ec.re/match?" => {
            let pat = args[0]
                .as_regex()
                .map(|s| s.to_string())
                .unwrap_or_else(|| value_to_string_loose(&args[0]));
            let text = value_to_string_loose(&args[1]);
            let re = get_or_compile_regex(&pat, "")?;
            Value::bool(re.is_match(&text))
        }
        "ec.re/find" | "ec.re/find-full" => {
            let pat = args[0]
                .as_regex()
                .map(|s| s.to_string())
                .unwrap_or_else(|| value_to_string_loose(&args[0]));
            let text = value_to_string_loose(&args[1]);
            let re = get_or_compile_regex(&pat, "")?;
            match re.captures(&text, name == "ec.re/find-full") {
                None => Value::nil(),
                Some(mut caps) => {
                    while caps.len() > 1 && caps.last().map(|c| c.is_none()).unwrap_or(false) {
                        caps.pop();
                    }
                    Value::vec(
                        caps.into_iter()
                            .map(|c| Value::string(c.as_deref().unwrap_or("")))
                            .collect(),
                    )
                }
            }
        }
        "ec.re/find-index" => {
            let pat = args[0]
                .as_regex()
                .map(|s| s.to_string())
                .unwrap_or_else(|| value_to_string_loose(&args[0]));
            let text = value_to_string_loose(&args[1]);
            let re = get_or_compile_regex(&pat, "")?;
            match re.find_first_spans(&text) {
                None => Value::nil(),
                Some(mut caps) => {
                    while caps.len() > 1 && caps.last().map(|c| c.is_none()).unwrap_or(false) {
                        caps.pop();
                    }
                    Value::vec(
                        caps.into_iter()
                            .map(|c| match c {
                                Some((s, len)) => Value::tuple(vec![Value::int(s as i64), Value::int(len as i64)]),
                                None => Value::tuple(vec![Value::int(-1), Value::int(0)]),
                            })
                            .collect(),
                    )
                }
            }
        }
        "ec.re/scan" => {
            let pat = args[0]
                .as_regex()
                .map(|s| s.to_string())
                .unwrap_or_else(|| value_to_string_loose(&args[0]));
            let text = value_to_string_loose(&args[1]);
            let re = get_or_compile_regex(&pat, "")?;
            let rows: Vec<Value> = re
                .scan(&text)
                .into_iter()
                .map(|caps| {
                    Value::vec(
                        caps.into_iter()
                            .map(|c| c.map(|s| Value::string(&s)).unwrap_or_else(Value::nil))
                            .collect(),
                    )
                })
                .collect();
            Value::vec(rows)
        }
        "ec.re/replace" => {
            let pat = args[0]
                .as_regex()
                .map(|s| s.to_string())
                .unwrap_or_else(|| value_to_string_loose(&args[0]));
            let text = value_to_string_loose(&args[1]);
            let rep = value_to_string_loose(&args[2]);
            let global = args.get(3).and_then(|v| v.as_bool()).unwrap_or(true);
            let re = get_or_compile_regex(&pat, "")?;
            Value::string(&re.replace(&text, &rep, global))
        }
        "ec.re/split" => {
            let pat = args[0]
                .as_regex()
                .map(|s| s.to_string())
                .unwrap_or_else(|| value_to_string_loose(&args[0]));
            let text = value_to_string_loose(&args[1]);
            let mut limit: Option<usize> = None;
            let mut include_captures = false;
            let mut trim = false;
            if let Some(opt) = args.get(2) {
                if let Some(n) = opt.as_int() {
                    limit = Some(n.max(1) as usize);
                } else {
                    let pv = opt.map_get(&Value::keyword("parts"));
                    if let Some(n) = pv.as_int() {
                        limit = Some(n.max(1) as usize);
                    }
                    if opt.map_get(&Value::keyword("include-captures")).is_truthy()
                        || opt.map_get(&Value::keyword("include_captures")).is_truthy()
                    {
                        include_captures = true;
                    }
                    if opt.map_get(&Value::keyword("trim")).is_truthy() {
                        trim = true;
                    }
                }
            }
            let re = get_or_compile_regex(&pat, "")?;
            Value::vec(
                re.split_opts(&text, limit, include_captures, trim)
                    .into_iter()
                    .map(|s| Value::string(&s))
                    .collect(),
            )
        }

        // ── ec.data.json/* ────────────────────────────────────────────────
        "ec.data.json/encode" => Value::string(&json_encode(&args[0])?),
        "ec.data.json/decode" => json_decode(&value_to_string_loose(&args[0]))?,

        // ── ec.io.crypto/* ──────────────────────────────────────────────
        "ec.io.crypto/term-hash" => {
            let range = args.get(1).and_then(|v| v.as_int());
            Value::int(crate::phash2_ec::phash2(&args[0], range))
        }
        "ec.io.crypto/sha256" => {
            let digest = Sha256::digest(&value_bytes(&args[0]));
            Value::bytes(&digest)
        }
        "ec.io.crypto/hash-init" => {
            let id = NEXT_HASH_ID.fetch_add(1, Ordering::Relaxed);
            HASH_STATES
                .get_or_init(|| Mutex::new(HashMap::new()))
                .lock()
                .unwrap()
                .insert(id, Sha256::new());
            Value::reference(id)
        }
        "ec.io.crypto/hash-update" => {
            let id = args[0].as_ref_id().ok_or("ec.io.crypto/hash-update expects hash state ref")?;
            let bytes = value_bytes(&args[1]);
            let mut map = HASH_STATES.get_or_init(|| Mutex::new(HashMap::new())).lock().unwrap();
            let st = map.get_mut(&id).ok_or("unknown hash state")?;
            st.update(&bytes);
            args[0].clone()
        }
        "ec.io.crypto/hash-final" => {
            let id = args[0].as_ref_id().ok_or("ec.io.crypto/hash-final expects hash state ref")?;
            let st = HASH_STATES
                .get_or_init(|| Mutex::new(HashMap::new()))
                .lock()
                .unwrap()
                .remove(&id)
                .ok_or("unknown hash state")?;
            Value::bytes(&st.finalize())
        }
        "ec.io.crypto/hex-encode" => {
            let lower = args
                .get(1)
                .and_then(|v| v.as_atom())
                .map(|a| atom_name(a) != "upper")
                .unwrap_or(true);
            Value::string(&hex_encode(&value_bytes(&args[0]), lower))
        }
        "ec.io.crypto/b64-encode" => Value::string(&b64_encode(&value_bytes(&args[0]))),
        "ec.io.crypto/b64url-encode" => {
            let pad = args.get(1).map(|v| v.is_truthy()).unwrap_or(true);
            let mut enc = b64_encode(&value_bytes(&args[0]))
                .replace('+', "-")
                .replace('/', "_");
            if !pad {
                enc = enc.trim_end_matches('=').to_string();
            }
            Value::string(&enc)
        }
        "ec.io.crypto/rand-bytes" => {
            let n = args.first().and_then(|v| v.as_int()).unwrap_or(32).clamp(0, 1024 * 1024) as usize;
            let mut buf = vec![0u8; n];
            if n > 0 {
                let mut f = fs::File::open("/dev/urandom").map_err(|e| format!("ec.io.crypto/rand-bytes: {}", e))?;
                f.read_exact(&mut buf).map_err(|e| format!("ec.io.crypto/rand-bytes: {}", e))?;
            }
            Value::bytes(&buf)
        }
        "ec.io.crypto/b64url-decode" => {
            let mut s = value_to_string_loose(&args[0])
                .replace('-', "+")
                .replace('_', "/");
            while s.len() % 4 != 0 {
                s.push('=');
            }
            let raw = b64_decode(&s)?;
            Value::bytes(&raw)
        }
        "ec.io.crypto/b64-decode" => {
            let bytes = b64_decode(&value_to_string_loose(&args[0]))?;
            match String::from_utf8(bytes) {
                Ok(s) => Value::string(&s),
                Err(e) => Value::bytes(&e.into_bytes()),
            }
        }
        "ec.io.crypto/pbkdf2-hmac" => {
            let pw = value_bytes(&args[0]);
            let salt = value_bytes(&args[1]);
            let iters = args.get(2).and_then(|v| v.as_int()).unwrap_or(1000).max(1) as u32;
            let dk_len = args.get(3).and_then(|v| v.as_int()).unwrap_or(32).clamp(1, 1024) as usize;
            let dk = crate::ed25519_ec::pbkdf2_hmac_sha256(&pw, &salt, iters, dk_len);
            Value::bytes(&dk)
        }
        "ec.io.crypto/hmac-sha256" => {
            let key = value_bytes(&args[0]);
            let data = value_bytes(&args[1]);
            Value::bytes(&crate::ed25519_ec::hmac_sha256(&key, &data))
        }
        "ec.io.crypto/aes-256-gcm-encrypt" => {
            // [key iv plain aad] → [ciphertext tag]
            let key = value_bytes(args.first().ok_or("aes-256-gcm-encrypt expects key")?);
            let iv = value_bytes(args.get(1).ok_or("aes-256-gcm-encrypt expects iv")?);
            let plain = value_bytes(args.get(2).ok_or("aes-256-gcm-encrypt expects plaintext")?);
            let aad = args.get(3).map(value_bytes).unwrap_or_default();
            match crate::tls_ec::aes_256_gcm(true, &key, &iv, &aad, &plain, None)? {
                Some((ct, tag)) => Value::tuple(vec![Value::bytes(&ct), Value::bytes(&tag)]),
                None => return Err("aes-256-gcm-encrypt failed".into()),
            }
        }
        "ec.io.crypto/aes-256-gcm-decrypt" => {
            // [key iv ciphertext aad tag] → plaintext | nil (authentication failed)
            let key = value_bytes(args.first().ok_or("aes-256-gcm-decrypt expects key")?);
            let iv = value_bytes(args.get(1).ok_or("aes-256-gcm-decrypt expects iv")?);
            let ct = value_bytes(args.get(2).ok_or("aes-256-gcm-decrypt expects ciphertext")?);
            let aad = args.get(3).map(value_bytes).unwrap_or_default();
            let tag = value_bytes(args.get(4).ok_or("aes-256-gcm-decrypt expects tag")?);
            match crate::tls_ec::aes_256_gcm(false, &key, &iv, &aad, &ct, Some(&tag))? {
                Some((plain, _)) => Value::bytes(&plain),
                None => Value::nil(),
            }
        }
        "ec.io.crypto/ct-eq" => {
            let a = value_bytes(&args[0]);
            let b = value_bytes(&args[1]);
            Value::bool(crate::ed25519_ec::ct_eq(&a, &b))
        }
        "ec.io.crypto/ed25519-keypair" => {
            let seed_raw = if let Some(s) = args.first().filter(|v| !v.is_nil()) {
                value_bytes(s)
            } else {
                let mut buf = [0u8; 32];
                let mut f = fs::File::open("/dev/urandom").map_err(|e| format!("ed25519-keypair: {}", e))?;
                f.read_exact(&mut buf).map_err(|e| format!("ed25519-keypair: {}", e))?;
                buf.to_vec()
            };
            if seed_raw.len() != 32 {
                return Err(format!("ec.io.crypto/ed25519-keypair: expected 32-byte seed, got {}", seed_raw.len()));
            }
            let seed: [u8; 32] = seed_raw.try_into().unwrap();
            let pk = crate::ed25519_ec::public_from_seed(&seed);
            Value::tuple(vec![Value::bytes(&pk), Value::bytes(&seed)])
        }
        "ec.io.crypto/ed25519-sign" => {
            let msg = value_bytes(&args[0]);
            let seed_raw = value_bytes(&args[1]);
            if seed_raw.len() < 32 {
                return Err(format!("ec.io.crypto/ed25519-sign: expected 32-byte seed, got {}", seed_raw.len()));
            }
            let seed: [u8; 32] = seed_raw[..32].try_into().unwrap();
            Value::bytes(&crate::ed25519_ec::sign(&seed, &msg))
        }
        "ec.io.crypto/ed25519-verify" => {
            let msg = value_bytes(&args[0]);
            let sig_raw = value_bytes(&args[1]);
            let pk_raw = value_bytes(&args[2]);
            if sig_raw.len() != 64 || pk_raw.len() != 32 {
                Value::bool(false)
            } else {
                let sig: [u8; 64] = sig_raw.try_into().unwrap();
                let pk: [u8; 32] = pk_raw.try_into().unwrap();
                Value::bool(crate::ed25519_ec::verify(&pk, &msg, &sig))
            }
        }
        "ec.io.crypto/x25519-keypair" => {
            let priv_raw = if let Some(s) = args.first().filter(|v| !v.is_nil()) {
                value_bytes(s)
            } else {
                let mut buf = [0u8; 32];
                let mut f = fs::File::open("/dev/urandom").map_err(|e| format!("x25519-keypair: {}", e))?;
                f.read_exact(&mut buf).map_err(|e| format!("x25519-keypair: {}", e))?;
                buf.to_vec()
            };
            if priv_raw.len() != 32 {
                return Err(format!("ec.io.crypto/x25519-keypair: expected 32-byte key, got {}", priv_raw.len()));
            }
            let sk: [u8; 32] = priv_raw.try_into().unwrap();
            let pk = crate::ed25519_ec::x25519_basepoint(&sk);
            Value::tuple(vec![Value::bytes(&pk), Value::bytes(&sk)])
        }
        "ec.io.crypto/x25519-shared" => {
            let sk_raw = value_bytes(&args[0]);
            let pk_raw = value_bytes(&args[1]);
            if sk_raw.len() != 32 || pk_raw.len() != 32 {
                return Err(format!("ec.io.crypto/x25519-shared: expected 32-byte keys, got {} and {}", sk_raw.len(), pk_raw.len()));
            }
            let sk: [u8; 32] = sk_raw.try_into().unwrap();
            let pk: [u8; 32] = pk_raw.try_into().unwrap();
            Value::bytes(&crate::ed25519_ec::x25519(&sk, &pk))
        }
        "ec.io.crypto/openssh-aead-encrypt" => {
            let key_raw = value_bytes(&args[0]);
            let seqno = args[1].as_int().unwrap_or(0) as u32;
            let pkt_raw = value_bytes(&args[2]);
            if key_raw.len() != 64 {
                return Err(format!("ec.io.crypto/openssh-aead-encrypt: expected 64-byte key, got {}", key_raw.len()));
            }
            let key: [u8; 64] = key_raw.try_into().unwrap();
            let wire = crate::ed25519_ec::openssh_aead_encrypt(&key, seqno, &pkt_raw)?;
            Value::bytes(&wire)
        }
        "ec.io.crypto/openssh-aead-decrypt-len" => {
            let key_raw = value_bytes(&args[0]);
            let seqno = args[1].as_int().unwrap_or(0) as u32;
            let len_raw = value_bytes(&args[2]);
            if key_raw.len() != 64 || len_raw.len() != 4 {
                return Err("ec.io.crypto/openssh-aead-decrypt-len: bad key/len size".into());
            }
            let key: [u8; 64] = key_raw.try_into().unwrap();
            let enc_len: [u8; 4] = len_raw.try_into().unwrap();
            Value::int(crate::ed25519_ec::openssh_aead_decrypt_len(&key, seqno, &enc_len) as i64)
        }
        "ec.io.crypto/openssh-aead-decrypt" => {
            let key_raw = value_bytes(&args[0]);
            let seqno = args[1].as_int().unwrap_or(0) as u32;
            let len_raw = value_bytes(&args[2]);
            let body_raw = value_bytes(&args[3]);
            let tag_raw = value_bytes(&args[4]);
            if key_raw.len() != 64 || len_raw.len() != 4 || tag_raw.len() != 16 {
                return Err("ec.io.crypto/openssh-aead-decrypt: bad input sizes".into());
            }
            let key: [u8; 64] = key_raw.try_into().unwrap();
            let enc_len: [u8; 4] = len_raw.try_into().unwrap();
            let tag: [u8; 16] = tag_raw.try_into().unwrap();
            match crate::ed25519_ec::openssh_aead_decrypt(&key, seqno, &enc_len, &body_raw, &tag) {
                Ok(plain) => Value::tuple(vec![Value::keyword("ok"), Value::bytes(&plain)]),
                Err(e) => Value::tuple(vec![Value::keyword("error"), Value::string(&e)]),
            }
        }
        // ── ec.android/* (native JNI bridge on Android, mock/capture on host) ──
        "ec.android/attached?" => Value::bool(crate::android_jni::is_attached()),
        "ec.android/bridge-call" => {
            let req = value_bytes(&args[0]);
            match crate::android_jni::bridge_call(&req) {
                Ok(resp) => {
                    let v = match String::from_utf8(resp) {
                        Ok(s) => Value::string(&s),
                        Err(e) => Value::bytes(&e.into_bytes()),
                    };
                    Value::tuple(vec![Value::keyword("ok"), v])
                }
                Err(e) if e == "not_on_android" => {
                    Value::tuple(vec![Value::keyword("error"), Value::keyword("not_on_android")])
                }
                Err(e) => Value::tuple(vec![Value::keyword("error"), Value::string(&e)]),
            }
        }
        "ec.android/set-root!" => {
            let json = value_bytes(&args[0]);
            let tr = args.get(1).map(value_to_string_loose).unwrap_or_else(|| "none".into());
            match crate::android_jni::set_root_json(&json, &tr) {
                Ok(()) => Value::keyword("ok"),
                Err(e) => Value::tuple(vec![Value::keyword("error"), Value::string(&e)]),
            }
        }
        "ec.android/set-theme!" => {
            let json = value_bytes(&args[0]);
            match crate::android_jni::set_theme_json(&json) {
                Ok(()) => Value::keyword("ok"),
                Err(e) => Value::tuple(vec![Value::keyword("error"), Value::string(&e)]),
            }
        }
        "ec.android/ui-call" => {
            let op = value_to_string_loose(&args[0]);
            let payload = args.get(1).map(value_bytes).unwrap_or_else(|| b"{}".to_vec());
            match crate::android_jni::ui_call(&op, &payload) {
                Ok(resp) => {
                    let s = String::from_utf8_lossy(&resp).into_owned();
                    Value::tuple(vec![Value::keyword("ok"), Value::string(&s)])
                }
                Err(e) => Value::tuple(vec![Value::keyword("error"), Value::string(&e)]),
            }
        }
        "ec.android/set-mock!" => {
            let on = args.first().map(|v| v.is_truthy()).unwrap_or(true);
            crate::android_jni::host_capture().lock().unwrap().mock_attached = on;
            Value::bool(on)
        }
        "ec.android/capture-state" => {
            let cap = crate::android_jni::host_capture().lock().unwrap();
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("root-count"), Value::int(cap.root_count as i64));
            if let Some((ref r, ref tr)) = cap.last_root {
                m = m.map_assoc(Value::keyword("last-root"), Value::string(r));
                m = m.map_assoc(Value::keyword("last-transition"), Value::string(tr));
            }
            if let Some(ref th) = cap.last_theme {
                m = m.map_assoc(Value::keyword("last-theme"), Value::string(th));
            }
            m = m.map_assoc(Value::keyword("ui-call-count"), Value::int(cap.ui_calls.len() as i64));
            m = m.map_assoc(Value::keyword("bridge-call-count"), Value::int(cap.bridge_calls.len() as i64));
            m
        }
        "ec.io.crypto/phash" => {
            use std::hash::{Hash, Hasher};
            let mut hasher = std::collections::hash_map::DefaultHasher::new();
            args[0].hash(&mut hasher);
            let h = hasher.finish();
            let range = args.get(1).and_then(|v| v.as_int()).unwrap_or(1 << 27) as u64;
            Value::int((h % range.max(1)) as i64)
        }

        // ── ec.core.time/* ────────────────────────────────────────────────
        "ec.core.time/unix-now" => {
            let unit_owned = args.first().and_then(|v| v.as_atom()).map(atom_name);
            let unit = unit_owned.as_deref().unwrap_or("second");
            Value::int(scale_ns(system_ns(), unit))
        }
        "ec.core.time/monotonic" => {
            let unit_owned = args.first().and_then(|v| v.as_atom()).map(atom_name);
            let unit = unit_owned.as_deref().unwrap_or("millisecond");
            Value::int(scale_ns(monotonic_ns(), unit))
        }
        "ec.core.time/from-unix" => {
            let n = args[0].as_int().unwrap_or(0);
            let unit_owned = args.get(1).and_then(|v| v.as_atom()).map(atom_name);
            let unit = unit_owned.as_deref().unwrap_or("second");
            Value::vec(vec![Value::keyword("ok"), datetime_map_from_unix(n, unit)])
        }
        "ec.core.time/to-unix" => {
            let unit_owned = args.get(1).and_then(|v| v.as_atom()).map(atom_name);
            let unit = unit_owned.as_deref().unwrap_or("second");
            Value::int(datetime_to_unix(&args[0], unit))
        }
        "ec.core.time/from-iso8601" => match parse_iso8601(&value_to_string_loose(&args[0])) {
            Ok((dt, off)) => {
                Value::vec(vec![Value::keyword("ok"), dt, Value::int(off)])
            }
            Err(e) => Value::vec(vec![Value::keyword("error"), Value::string(&e)]),
        },
        "ec.core.time/strftime" => {
            let is_map = matches!(
                args.first().and_then(|v| v.as_heap()).map(|h| &h.payload),
                Some(HeapPayload::ChampMap(_) | HeapPayload::ShapeMap { .. })
            );
            if !is_map {
                return Err(
                    "ec.core.time/strftime: expected a datetime map as first argument (hint: ec.core.time/from-unix returns [:ok map])"
                        .to_string(),
                );
            }
            let fmt = value_to_string_loose(&args[1]);
            Value::string(&strftime(&args[0], &fmt))
        }

        // ── ec.table/* ───────────────────────────────────────────────
        "ec.table/new" | "ec.table/raw-new" => {
            let name = args[0].as_atom().unwrap_or_else(|| intern_atom(&value_to_string_loose(&args[0])));
            tables().create(realm_id, name);
            Value::keyword(&atom_name(name))
        }
        "ec.table/new-anon" => {
            let hint = args.first().map(value_to_string_loose).unwrap_or_else(|| "tab".to_string());
            let id = tables().create_anon(realm_id, &hint);
            Value::keyword(&atom_name(id))
        }
        "ec.table/drop" | "ec.table/raw-drop" => {
            let name = args[0].as_atom().unwrap_or_else(|| intern_atom(&value_to_string_loose(&args[0])));
            Value::bool(tables().drop_table(realm_id, name))
        }
        "ec.table/clear" => {
            let name = args[0].as_atom().unwrap_or_else(|| intern_atom(&value_to_string_loose(&args[0])));
            Value::bool(tables().clear(realm_id, name))
        }
        "ec.table/size" => {
            let name = args[0].as_atom().unwrap_or_else(|| intern_atom(&value_to_string_loose(&args[0])));
            match tables().size(realm_id, name) {
                Some(n) => Value::int(n as i64),
                None => Value::keyword("undefined"),
            }
        }
        "ec.table/whereis" => {
            let name = args[0].as_atom().unwrap_or_else(|| intern_atom(&value_to_string_loose(&args[0])));
            match tables().whereis(realm_id, name) {
                Some(id) => Value::keyword(&atom_name(id)),
                None => Value::keyword("undefined"),
            }
        }
        "ec.table/get" => {
            let name = args[0].as_atom().unwrap_or_else(|| intern_atom(&value_to_string_loose(&args[0])));
            tables()
                .get(realm_id, name, &args[1])
                .unwrap_or_else(|| args.get(2).cloned().unwrap_or_else(Value::nil))
        }
        "ec.table/put" => {
            let name = args[0].as_atom().unwrap_or_else(|| intern_atom(&value_to_string_loose(&args[0])));
            Value::bool(tables().put(realm_id, name, args[1].clone(), args[2].clone()))
        }
        "ec.table/put-new" => {
            let name = args[0].as_atom().unwrap_or_else(|| intern_atom(&value_to_string_loose(&args[0])));
            Value::bool(tables().put_new(realm_id, name, args[1].clone(), args[2].clone()))
        }
        "ec.table/take" => {
            if !(2..=3).contains(&args.len()) {
                return Err("ec.table/take expects a table, key and optional expected row".into());
            }
            let name = args[0].as_atom().unwrap_or_else(|| intern_atom(&value_to_string_loose(&args[0])));
            tables().take(realm_id, name, &args[1], args.get(2)).unwrap_or_else(Value::nil)
        }
        "ec.table/delete" => {
            let name = args[0].as_atom().unwrap_or_else(|| intern_atom(&value_to_string_loose(&args[0])));
            Value::bool(tables().delete(realm_id, name, &args[1]))
        }
        "ec.table/first" => {
            let name = args[0].as_atom().unwrap_or_else(|| intern_atom(&value_to_string_loose(&args[0])));
            tables().first_key(realm_id, name).unwrap_or_else(|| Value::keyword("$end_of_table"))
        }
        "ec.table/last" => {
            let name = args[0].as_atom().unwrap_or_else(|| intern_atom(&value_to_string_loose(&args[0])));
            tables().last_key(realm_id, name).unwrap_or_else(|| Value::keyword("$end_of_table"))
        }
        "ec.table/next" => {
            let name = args[0].as_atom().unwrap_or_else(|| intern_atom(&value_to_string_loose(&args[0])));
            tables().next_key(realm_id, name, &args[1]).unwrap_or_else(|| Value::keyword("$end_of_table"))
        }
        "ec.table/prev" => {
            let name = args[0].as_atom().unwrap_or_else(|| intern_atom(&value_to_string_loose(&args[0])));
            tables().prev_key(realm_id, name, &args[1]).unwrap_or_else(|| Value::keyword("$end_of_table"))
        }
        "ec.table/entries" => {
            let name = args[0].as_atom().unwrap_or_else(|| intern_atom(&value_to_string_loose(&args[0])));
            let rows: Vec<Value> = tables()
                .entries(realm_id, name)
                .into_iter()
                .map(|(k, v)| Value::tuple(vec![k, v]))
                .collect();
            Value::vec(rows)
        }

        // ── ec.system.process/* (non-spawn primitives; `ec.system.process/spawn` handled in EvalRuntime) ─
        "ec.system/info" => {
            let key = value_to_string_loose(args.first().ok_or("expected system field")?);
            match key.as_str() {
                "schedulers_online" | "schedulers" | "logical_processors" | "logical_processors_online" =>
                    Value::int(std::thread::available_parallelism().map(|n| n.get() as i64).unwrap_or(1)),
                "endian" => Value::keyword(if cfg!(target_endian = "little") { "little" } else { "big" }),
                "wordsize" => Value::int(std::mem::size_of::<usize>() as i64),
                "system_architecture" => Value::string(&format!("{}-{}", std::env::consts::ARCH, std::env::consts::OS)),
                "process_count" => Value::int(procs().live_count_in_realm(realm_id) as i64),
                "port_count" => Value::int(procs().ports.read().unwrap().len() as i64),
                "atom_count" => Value::int(crate::value::atom_count() as i64),
                _ => Value::keyword("undefined"),
            }
        }
        "ec.system/statistics" => {
            if args.first().map(value_to_string_loose).as_deref() != Some("wall_clock") {
                return Err("expected :wall_clock".into());
            }
            let mb = procs().mailbox(self_pid).ok_or("unknown process")?;
            let now = monotonic_ns() / 1_000_000;
            let last = mb.last_wall_ms.swap(now, Ordering::Relaxed);
            Value::tuple(vec![Value::int(now), Value::int(now - last)])
        }
        "ec.system/yield" => { std::thread::yield_now(); Value::bool(true) }
        "ec.system/collect" => {
            // Reference-counted values are released on drop. There is no forced heap sweep.
            Value::bool(false)
        }
        "ec.system.process/info" => {
            let [pid, item] = args else { return Err("expected process and field".into()) };
            let Some(mb) = pid.as_pid().and_then(|id| procs().mailbox(id))
                .filter(|mb| mb.realm_id.load(Ordering::Acquire) == realm_id) else {
                return Ok(Some(Value::keyword("undefined")));
            };
            let value = match value_to_string_loose(item).as_str() {
                "message_queue_len" => Value::int(mb.queue.lock().unwrap().len() as i64),
                "status" => Value::keyword(if mb.alive.load(Ordering::Acquire) { "running" } else { "exited" }),
                _ => return Ok(Some(Value::keyword("undefined"))),
            };
            Value::tuple(vec![item.clone(), value])
        }
        "ec.system.process/list-active" => {
            let mut ids: Vec<_> = procs().procs.read().unwrap().iter()
                .filter(|(_, mb)| mb.alive.load(Ordering::Acquire) && mb.realm_id.load(Ordering::Acquire) == realm_id)
                .map(|(&id, _)| id).collect();
            ids.sort_unstable();
            Value::list_from_slice(&ids.into_iter().map(Value::pid).collect::<Vec<_>>())
        }
        "ec.system.process/io-leader" => {
            match args {
                [] => {
                    let mb = procs().mailbox(self_pid).ok_or("unknown process")?;
                    let leader = mb.io_leader.load(Ordering::Acquire);
                    Value::pid(if leader == 0 { self_pid } else { leader })
                }
                [leader, pid] => {
                    let leader = leader.as_pid().ok_or("expected leader pid")?;
                    let mb = pid.as_pid().and_then(|id| procs().mailbox(id)).ok_or("unknown process")?;
                    if mb.realm_id.load(Ordering::Acquire) != realm_id ||
                        !procs().mailbox(leader).is_some_and(|m| m.realm_id.load(Ordering::Acquire) == realm_id) {
                        return Err("expected processes in the current realm".into());
                    }
                    mb.io_leader.store(leader, Ordering::Release);
                    Value::bool(true)
                }
                _ => return Err("expected no arguments or leader and process".into()),
            }
        }
        "ec.system.process/port-info" => {
            let [port, item] = args else { return Err("expected port and field".into()) };
            let id = port.as_port().ok_or("expected port")?;
            match procs().ports.read().unwrap().get(&id) {
                Some(handle) if value_to_string_loose(item) == "connected" =>
                    Value::tuple(vec![item.clone(), Value::pid(handle.owner_pid)]),
                _ => Value::keyword("undefined"),
            }
        }
        "ec.system.process/unregister" => {
            let name = args.first().ok_or("expected process name")?;
            let key = name.as_atom().unwrap_or_else(|| intern_atom(&value_to_string_loose(name)));
            Value::bool(procs().names.write().unwrap().remove(&(realm_id, key)).is_some())
        }
        "ec.system.process/self" => Value::pid(self_pid),
        "ec.system.process/pid?" => Value::bool(args[0].as_pid().is_some()),
        "ec.system.process/ref?" => Value::bool(args[0].as_ref_id().is_some()),
        "ec.system.process/make-ref" => Value::reference(procs().make_ref()),
        "ec.system.process/alias" => Value::reference(procs().make_alias(self_pid)),
        "ec.system.process/unalias" => {
            let ok = args[0].as_ref_id().map(|rid| procs().remove_alias(rid)).unwrap_or(false);
            Value::bool(ok)
        }
        "ec.system.process/send" => procs().send_in_realm(realm_id, &args[0], args[1].clone()),
        "ec.system.process/send-after" => {
            let target = args[0].clone();
            let msg = args[1].clone();
            let ms = args[2].as_int().unwrap_or(0).max(0) as u64;
            Value::reference(procs().send_after(target, msg, ms))
        }
        "ec.system.process/cancel-timer" => {
            let ok = args.first().and_then(|v| v.as_ref_id()).map(|r| procs().cancel_timer(r)).unwrap_or(false);
            Value::bool(ok)
        }
        "ec.mem/freeze-world-constants!" => {
            let n = crate::ecimg::promote_world_constants_immortal(&mut rt.world.write().unwrap());
            Value::int(n as i64)
        }
        "ec.mem/slab-burst" => {
            let count = args.first().and_then(|v| v.as_int()).unwrap_or(1000).max(0) as usize;
            let cap = args.get(1).and_then(|v| v.as_int()).unwrap_or(256 * 1024).max(65536) as usize;
            let mut arena = crate::runtime::modal_arena::RegionArena::new(cap);
            let mut allocated = 0usize;
            let mut hit_cap = false;
            for _ in 0..count {
                match arena.alloc_32() {
                    Ok(_) => allocated += 1,
                    Err(_) => {
                        hit_cap = true;
                        break;
                    }
                }
            }
            let bytes = arena.allocated_bytes;
            let slabs_dropped = arena.kill_reclaim_all();
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("allocated"), Value::int(allocated as i64));
            m = m.map_assoc(Value::keyword("bytes"), Value::int(bytes as i64));
            m = m.map_assoc(Value::keyword("slabs-reclaimed"), Value::int(slabs_dropped as i64));
            m = m.map_assoc(Value::keyword("cap-enforced"), Value::bool(hit_cap));
            m
        }
        "ec.mem/freeze-immortal" => {
            args.first().map(|v| v.promote_immortal()).unwrap_or_else(Value::nil)
        }
        "ec.mem/immortal?" => {
            Value::bool(args.first().map(|v| v.is_immortal()).unwrap_or(false))
        }
        "ec.mem/reset-fbip-stats!" => {
            crate::value::reset_fbip_counters();
            Value::keyword("ok")
        }
        "ec.mem/collect!" => Value::int(crate::value::collect_atom_cycles() as i64),
        "ec.mem/stats" => {
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("fbip-reuse-hits"), Value::int(crate::value::FBIP_REUSE_HITS.load(Ordering::Relaxed) as i64));
            m = m.map_assoc(Value::keyword("fbip-clones"), Value::int(crate::value::FBIP_CLONES.load(Ordering::Relaxed) as i64));
            m = m.map_assoc(Value::keyword("immortal-objects"), Value::int(crate::value::IMMORTAL_OBJECTS.load(Ordering::Relaxed) as i64));
            for (key, count) in crate::value::retention_stats() {
                m = m.map_assoc(Value::keyword(key), Value::int(count));
            }
            m = m.map_assoc(Value::keyword("live-procs"), Value::int(procs().live_count() as i64));
            m
        }
        "compute.ml/dot" => {
            let a = value_to_f64_vec(&args[0])?;
            let b = value_to_f64_vec(&args[1])?;
            Value::float(crate::runtime::tensor_simd::dot_f64(&a, &b))
        }
        "compute.ml/matmul" => {
            let a = value_to_f64_vec(&args[0])?;
            let b = value_to_f64_vec(&args[1])?;
            let m = args[2].as_int().unwrap_or(0).max(0) as usize;
            let k = args[3].as_int().unwrap_or(0).max(0) as usize;
            let n = args[4].as_int().unwrap_or(0).max(0) as usize;
            let c = crate::runtime::tensor_simd::matmul_f64(&a, &b, m, k, n)?;
            f64_vec_to_value(c)
        }
        "compute.ml/relu" => {
            let a = value_to_f64_vec(&args[0])?;
            f64_vec_to_value(crate::runtime::tensor_simd::relu_f64(&a))
        }
        "compute.ml/linear-backward-native" => {
            let x = value_to_f64_vec(&args[0])?;
            let w = value_to_f64_vec(&args[1])?;
            let dy = value_to_f64_vec(&args[2])?;
            let m = args[3].as_int().unwrap_or(0).max(0) as usize;
            let k = args[4].as_int().unwrap_or(0).max(0) as usize;
            let n = args[5].as_int().unwrap_or(0).max(0) as usize;
            let (dx, dw) = crate::runtime::tensor_simd::linear_backward_f64(&x, &w, &dy, m, k, n)?;
            let mut out = Value::empty_map();
            out = out.map_assoc(Value::keyword("dx"), f64_vec_to_value(dx));
            out = out.map_assoc(Value::keyword("dw"), f64_vec_to_value(dw));
            out
        }
        "dev.migrate/transform-source" => {
            let path = args.first().and_then(Value::as_str_owned).ok_or("expected source path")?;
            let src = args.get(1).and_then(Value::as_str_owned).ok_or("expected source text")?;
            let migrate = args.get(2).and_then(Value::as_bool).unwrap_or(false);
            Value::string(&crate::smell::transform(std::path::Path::new(&path), &src, migrate)?)
        }
        "ec.anf/source-view" => {
            let path = args.first().and_then(Value::as_str_owned).ok_or("expected source path")?;
            let text = args.get(1).and_then(Value::as_str_owned).ok_or("expected source text")?;
            let view = match crate::literate::source_kind(std::path::Path::new(&path)) {
                Some(crate::literate::SourceKind::LiterateOrg) => crate::literate::extract_org_cells(text.as_bytes()),
                Some(crate::literate::SourceKind::LiterateMd) => crate::literate::extract_md_cells(text.as_bytes()),
                _ => return Ok(Some(Value::string(&text))),
            };
            // Keep ANF byte offsets usable against the original UTF-8 document.
            let mut aligned = text.into_bytes();
            for (raw, code) in aligned.split_mut(|&b| b == b'\n').zip(view.split(|&b| b == b'\n')) {
                if code.is_empty() { raw.fill(b' '); }
            }
            Value::string(std::str::from_utf8(&aligned).map_err(|e| e.to_string())?)
        }
        "ec.anf/inspect" => {
            let src = if let Some(s) = live_fn_to_defn_source(&args[0], rt) {
                s
            } else {
                value_to_string_loose(&args[0])
            };
            inspect_source_to_value(&src)?
        }
        "ec.fn/source" => {
            if let Some(s) = live_fn_to_defn_source(&args[0], rt) {
                Value::string(&s)
            } else if args[0].as_str_owned().is_some() {
                args[0].clone()
            } else {
                Value::nil()
            }
        }
        "ec.idx/reload!" => {
            let idx_path = args
                .first()
                .filter(|v| !v.is_nil())
                .map(value_to_string_loose)
                .unwrap_or_else(|| ".enchant-cache/code.ecidx".to_string());
            let loaded = reload_cached_ecidx(std::path::Path::new(&idx_path));
            Value::empty_map()
                .map_assoc(Value::keyword("ok"), Value::bool(loaded > 0))
                .map_assoc(Value::keyword("records"), Value::int(loaded as i64))
                .map_assoc(Value::keyword("path"), Value::string(&idx_path))
        }
        "ec.idx/candidates" => {
            // Native rationale: inner 24k-fn BM25 + 256-d cosine scan runs in ~5 ms in Rust;
            // pure Enchant (`dev.ask.concepts` + `dev.ask.rank`) owns expansion, RRF, priors & diversity.
            let weighted_val = args.first().cloned().unwrap_or_else(|| Value::vec(Vec::new()));
            let opts = args.get(1).cloned().unwrap_or_else(Value::empty_map);
            let top_k = opts.map_get(&Value::keyword("k")).as_int().unwrap_or(120).max(1) as usize;
            let pure_only = opts.map_get(&Value::keyword("pure")).is_truthy();
            let include_private = opts.map_get(&Value::keyword("include_private")).is_truthy()
                || opts.map_get(&Value::keyword("all")).is_truthy();
            let ns_prefix = opts.map_get(&Value::keyword("ns")).as_str_owned();
            let idx_path = opts
                .map_get(&Value::keyword("index"))
                .as_str_owned()
                .unwrap_or_else(|| ".enchant-cache/code.ecidx".to_string());
            let mut weighted: Vec<(String, f32)> = Vec::new();
            if let Some(h) = weighted_val.as_heap() {
                if let HeapPayload::Vec(xs) = &h.payload {
                    for pair in xs {
                        if let Some(ph) = pair.as_heap() {
                            if let HeapPayload::Vec(p) = &ph.payload {
                                if p.len() >= 2 {
                                    let tok = value_to_string_loose(&p[0]);
                                    let w = p[1].as_float().or_else(|| p[1].as_int().map(|i| i as f64)).unwrap_or(1.0) as f32;
                                    if !tok.is_empty() {
                                        weighted.push((tok, w));
                                    }
                                }
                            }
                        }
                    }
                }
            }
            with_cached_ecidx(std::path::Path::new(&idx_path), |idx, _| {
                let cands = idx.raw_candidates(
                    &weighted,
                    &crate::semantic::SearchFilter {
                        ns_prefix,
                        pure_only,
                        include_private,
                        arity: None,
                        top_k,
                    },
                );
                let mut out = Vec::with_capacity(cands.len());
                for c in cands {
                    let first_doc = c.docstring.lines().next().unwrap_or("").trim();
                    let m = Value::empty_map()
                        .map_assoc(Value::keyword("qname"), Value::string(&c.qname))
                        .map_assoc(Value::keyword("ns"), Value::string(&c.ns))
                        .map_assoc(Value::keyword("name"), Value::string(&c.name))
                        .map_assoc(Value::keyword("kind"), Value::string(if c.is_module { "module" } else { "fn" }))
                        .map_assoc(Value::keyword("visibility"), Value::string(c.visibility))
                        .map_assoc(Value::keyword("arity"), Value::int(c.arity as i64))
                        .map_assoc(Value::keyword("doc"), Value::string(first_doc))
                        .map_assoc(Value::keyword("bm25"), Value::float(c.bm25_score as f64))
                        .map_assoc(Value::keyword("sem"), Value::float(c.sem_score as f64))
                        .map_assoc(Value::keyword("pure"), Value::bool(c.pure))
                        .map_assoc(Value::keyword("is_module"), Value::bool(c.is_module))
                        .map_assoc(Value::keyword("is_private"), Value::bool(c.is_private))
                        .map_assoc(Value::keyword("file"), Value::string(&c.file))
                        .map_assoc(Value::keyword("line"), Value::int(c.line as i64));
                    out.push(m);
                }
                Value::vec(out)
            })
        }
        "ec.idx/modules" => {
            let prefix = args.first().filter(|v| !v.is_nil()).map(value_to_string_loose).unwrap_or_default();
            let opts = args.get(1).cloned().unwrap_or_else(Value::empty_map);
            let include_all = opts.map_get(&Value::keyword("all")).is_truthy();
            let idx_path = opts
                .map_get(&Value::keyword("index"))
                .as_str_owned()
                .unwrap_or_else(|| ".enchant-cache/code.ecidx".to_string());
            with_cached_ecidx(std::path::Path::new(&idx_path), |idx, _| {
                let mut out = Vec::new();
                for r in &idx.records {
                    if !r.is_module {
                        continue;
                    }
                    let vis = crate::semantic::record_visibility(r);
                    if !include_all && vis != "public" {
                        continue;
                    }
                    if !prefix.is_empty() && r.ns != prefix && !r.ns.starts_with(&format!("{}.", prefix)) {
                        continue;
                    }
                    let first_doc = r.docstring.lines().next().unwrap_or("").trim();
                    let m = Value::empty_map()
                        .map_assoc(Value::keyword("name"), Value::string(&r.ns))
                        .map_assoc(Value::keyword("doc"), Value::string(first_doc))
                        .map_assoc(Value::keyword("visibility"), Value::string(vis))
                        .map_assoc(Value::keyword("fn_count"), Value::int(r.arity as i64))
                        .map_assoc(Value::keyword("file"), Value::string(&r.file))
                        .map_assoc(Value::keyword("line"), Value::int(r.line as i64));
                    out.push(m);
                }
                Value::vec(out)
            })
        }
        "ec.idx/doc" => {
            let target = args.first().map(value_to_string_loose).unwrap_or_default();
            let idx_path = args
                .get(1)
                .filter(|v| !v.is_nil())
                .map(value_to_string_loose)
                .unwrap_or_else(|| ".enchant-cache/code.ecidx".to_string());
            with_cached_ecidx(std::path::Path::new(&idx_path), |idx, _| {
                if let Some(&id) = idx.by_qname.get(&target) {
                    let r = &idx.records[id];
                    Value::empty_map()
                        .map_assoc(Value::keyword("ok"), Value::bool(true))
                        .map_assoc(Value::keyword("qname"), Value::string(&r.qname))
                        .map_assoc(Value::keyword("ns"), Value::string(&r.ns))
                        .map_assoc(Value::keyword("name"), Value::string(&r.name))
                        .map_assoc(Value::keyword("kind"), Value::string(if r.is_module { "module" } else { "fn" }))
                        .map_assoc(Value::keyword("visibility"), Value::string(crate::semantic::record_visibility(r)))
                        .map_assoc(Value::keyword("arity"), Value::int(r.arity as i64))
                        .map_assoc(Value::keyword("pure"), Value::bool(r.pure))
                        .map_assoc(Value::keyword("doc"), Value::string(&r.docstring))
                        .map_assoc(Value::keyword("file"), Value::string(&r.file))
                        .map_assoc(Value::keyword("line"), Value::int(r.line as i64))
                } else {
                    Value::empty_map()
                        .map_assoc(Value::keyword("ok"), Value::bool(false))
                        .map_assoc(Value::keyword("error"), Value::string(&format!("not found in index: {}", target)))
                }
            })
        }
        "ec.idx/ask" => {
            let query = args.first().map(value_to_string_loose).unwrap_or_default();
            let opts = args.get(1).cloned().unwrap_or_else(Value::empty_map);
            let top_k = opts.map_get(&Value::keyword("k")).as_int().unwrap_or(10).max(1) as usize;
            let pure_only = opts.map_get(&Value::keyword("pure")).is_truthy();
            let include_private = opts.map_get(&Value::keyword("include_private")).is_truthy()
                || opts.map_get(&Value::keyword("all")).is_truthy();
            let ns_prefix = opts.map_get(&Value::keyword("ns")).as_str_owned();
            let idx_path = opts
                .map_get(&Value::keyword("index"))
                .as_str_owned()
                .unwrap_or_else(|| ".enchant-cache/code.ecidx".to_string());
            with_cached_ecidx(std::path::Path::new(&idx_path), |idx, _| {
                let hits = idx.search_query(
                    &query,
                    &crate::semantic::SearchFilter {
                        ns_prefix,
                        pure_only,
                        include_private,
                        arity: None,
                        top_k,
                    },
                );
                let mut out = Vec::with_capacity(hits.len());
                for h in hits {
                    let first_doc = h.docstring.lines().next().unwrap_or("").trim();
                    let m = Value::empty_map()
                        .map_assoc(Value::keyword("qname"), Value::string(&h.qname))
                        .map_assoc(Value::keyword("kind"), Value::string(if h.is_module { "module" } else { "fn" }))
                        .map_assoc(Value::keyword("visibility"), Value::string(h.visibility))
                        .map_assoc(Value::keyword("arity"), Value::int(h.arity as i64))
                        .map_assoc(Value::keyword("doc"), Value::string(first_doc))
                        .map_assoc(Value::keyword("score"), Value::float(h.score as f64))
                        .map_assoc(Value::keyword("sem"), Value::float(h.sem_score as f64))
                        .map_assoc(Value::keyword("bm25"), Value::float(h.bm25_score as f64))
                        .map_assoc(Value::keyword("pure"), Value::bool(h.pure))
                        .map_assoc(Value::keyword("file"), Value::string(&h.file))
                        .map_assoc(Value::keyword("line"), Value::int(h.line as i64));
                    out.push(m);
                }
                Value::vec(out)
            })
        }
        "ec.idx/callers" | "ec.idx/impact" => {
            let transitive = name == "ec.idx/impact";
            let target = args.first().map(value_to_string_loose).unwrap_or_default();
            let idx_path = args
                .get(1)
                .filter(|v| !v.is_nil())
                .map(value_to_string_loose)
                .unwrap_or_else(|| ".enchant-cache/code.ecidx".to_string());
            with_cached_ecidx(std::path::Path::new(&idx_path), |idx, rev| {
                let mut visited: std::collections::BTreeSet<usize> = std::collections::BTreeSet::new();
                let mut queue: std::collections::VecDeque<String> = std::collections::VecDeque::new();
                queue.push_back(target.clone());
                if let Some((_, short)) = target.split_once('/') {
                    queue.push_back(short.to_string());
                }
                while let Some(cur) = queue.pop_front() {
                    if let Some(cids) = rev.get(&cur) {
                        for &cid in cids {
                            if visited.insert(cid) && transitive {
                                queue.push_back(idx.records[cid].qname.clone());
                            }
                        }
                    }
                    if !transitive {
                        continue;
                    }
                }
                let mut out = Vec::with_capacity(visited.len());
                for cid in visited {
                    let r = &idx.records[cid];
                    let m = Value::empty_map()
                        .map_assoc(Value::keyword("qname"), Value::string(&r.qname))
                        .map_assoc(Value::keyword("ns"), Value::string(&r.ns))
                        .map_assoc(Value::keyword("name"), Value::string(&r.name))
                        .map_assoc(Value::keyword("file"), Value::string(&r.file))
                        .map_assoc(Value::keyword("line"), Value::int(r.line as i64))
                        .map_assoc(Value::keyword("pure"), Value::bool(r.pure));
                    out.push(m);
                }
                Value::vec(out)
            })
        }
        "ec.idx/symbols" => {
            let filter_s = args.first().filter(|v| !v.is_nil()).map(value_to_string_loose);
            let limit = args.get(1).and_then(|v| v.as_int()).unwrap_or(100).max(1) as usize;
            let idx_path = args
                .get(2)
                .filter(|v| !v.is_nil())
                .map(value_to_string_loose)
                .unwrap_or_else(|| ".enchant-cache/code.ecidx".to_string());
            with_cached_ecidx(std::path::Path::new(&idx_path), |idx, _| {
                let mut out = Vec::new();
                for r in &idx.records {
                    if let Some(ref f) = filter_s {
                        if !r.qname.contains(f.as_str())
                            && !r.file.contains(f.as_str())
                            && !r.docstring.contains(f.as_str())
                        {
                            continue;
                        }
                    }
                    let m = Value::empty_map()
                        .map_assoc(Value::keyword("qname"), Value::string(&r.qname))
                        .map_assoc(Value::keyword("ns"), Value::string(&r.ns))
                        .map_assoc(Value::keyword("name"), Value::string(&r.name))
                        .map_assoc(Value::keyword("arity"), Value::int(r.arity as i64))
                        .map_assoc(Value::keyword("file"), Value::string(&r.file))
                        .map_assoc(Value::keyword("line"), Value::int(r.line as i64))
                        .map_assoc(Value::keyword("pure"), Value::bool(r.pure))
                        .map_assoc(Value::keyword("doc"), Value::string(&r.docstring));
                    out.push(m);
                    if out.len() >= limit {
                        break;
                    }
                }
                Value::vec(out)
            })
        }
        "ec.kernel/check-invariant" => {
            let m = &args[0];
            let g = |k: &str, d: i64| m.map_get(&Value::keyword(k)).as_int().unwrap_or(d);
            let cert = crate::analysis::proof_kernel::InvariantCert {
                fn_name: value_to_string_loose(&m.map_get(&Value::keyword("fn"))),
                var_name: value_to_string_loose(&m.map_get(&Value::keyword("var"))),
                init_lo: g("init-lo", 0),
                init_hi: g("init-hi", 0),
                step_lo: g("step-lo", 0),
                step_hi: g("step-hi", 0),
                max_steps: g("max-steps", 0).max(0) as u64,
                inv_lo: g("inv-lo", 0),
                inv_hi: g("inv-hi", 0),
                safety_lo: g("safety-lo", crate::analysis::proof_kernel::I48_MIN),
                safety_hi: g("safety-hi", crate::analysis::proof_kernel::I48_MAX),
                pdr_frames: g("frames", 2).max(1) as usize,
            };
            match crate::analysis::proof_kernel::check_invariant_cert(&cert) {
                crate::analysis::proof_kernel::KernelVerdict::Proved => {
                    let mut out = Value::empty_map();
                    out = out.map_assoc(Value::keyword("proved"), Value::bool(true));
                    out
                }
                crate::analysis::proof_kernel::KernelVerdict::Rejected(why) => {
                    let mut out = Value::empty_map();
                    out = out.map_assoc(Value::keyword("proved"), Value::bool(false));
                    out = out.map_assoc(Value::keyword("reason"), Value::string(why));
                    out
                }
            }
        }
        "ec.kernel/check-aara" => {
            let m = &args[0];
            let g = |k: &str, d: i64| m.map_get(&Value::keyword(k)).as_int().unwrap_or(d).max(0) as u64;
            let cert = crate::analysis::proof_kernel::AaraHeapCert {
                fn_name: value_to_string_loose(&m.map_get(&Value::keyword("fn"))),
                alloc_sites: g("alloc-sites", 0),
                max_iters: g("max-iters", 1),
                bytes_per_obj: g("bytes-per-obj", 64),
                proven_max_bytes: g("max-bytes", 0),
            };
            match crate::analysis::proof_kernel::check_aara_cert(&cert) {
                crate::analysis::proof_kernel::KernelVerdict::Proved => {
                    let mut out = Value::empty_map();
                    out = out.map_assoc(Value::keyword("proved"), Value::bool(true));
                    out
                }
                crate::analysis::proof_kernel::KernelVerdict::Rejected(why) => {
                    let mut out = Value::empty_map();
                    out = out.map_assoc(Value::keyword("proved"), Value::bool(false));
                    out = out.map_assoc(Value::keyword("reason"), Value::string(why));
                    out
                }
            }
        }
        "compute.gpu/compile-spirv" => {
            let raw = args.first().ok_or("compute.gpu/compile-spirv expects bytes")?;
            let bytes: Vec<u8> = match raw.as_heap().map(|h| &h.payload) {
                Some(HeapPayload::Bytes { buf, start, len }) => {
                    buf[(*start as usize)..((*start + *len) as usize)].to_vec()
                }
                Some(HeapPayload::Str { buf, start, len }) => {
                    buf[(*start as usize)..((*start + *len) as usize)].to_vec()
                }
                _ => return Err("compute.gpu/compile-spirv expects a byte buffer".into()),
            };
            let rep = crate::runtime::vulkan_compute::compile_spirv_shader(&bytes)?;
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("available"), Value::bool(rep.available));
            m = m.map_assoc(Value::keyword("valid-spirv"), Value::bool(rep.valid_spirv));
            m = m.map_assoc(Value::keyword("shader-ok"), Value::bool(rep.shader_ok));
            m = m.map_assoc(Value::keyword("byte-len"), Value::int(rep.byte_len as i64));
            m = m.map_assoc(Value::keyword("word-count"), Value::int(rep.word_count as i64));
            m = m.map_assoc(
                Value::keyword("gpus"),
                Value::vec(rep.gpus.iter().map(|g| Value::string(g)).collect()),
            );
            m = m.map_assoc(Value::keyword("compile-us"), Value::float(rep.compile_us));
            m = m.map_assoc(Value::keyword("rss-before-mb"), Value::float(rep.rss_before_mb));
            m = m.map_assoc(Value::keyword("rss-after-mb"), Value::float(rep.rss_after_mb));
            m = m.map_assoc(Value::keyword("lib-path"), Value::string(&rep.lib_path));
            m = m.map_assoc(Value::keyword("reason"), Value::string(&rep.reason));
            m
        }
        "ec.mpk/zero-copy-transfer" => {
            let raw = args.first().ok_or("ec.mpk/zero-copy-transfer expects string or bytes")?;
            let bytes: Vec<u8> = match raw.as_heap().map(|h| &h.payload) {
                Some(HeapPayload::Bytes { buf, start, len }) => buf[(*start as usize)..((*start + *len) as usize)].to_vec(),
                Some(HeapPayload::Str { buf, start, len }) => buf[(*start as usize)..((*start + *len) as usize)].to_vec(),
                _ => return Err("ec.mpk/zero-copy-transfer expects string or bytes".into()),
            };
            let rep = crate::runtime::mpk::zero_copy_cross_realm_transfer(&bytes)?;
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("hw-mpk"), Value::bool(rep.hw_mpk));
            m = m.map_assoc(Value::keyword("pkey-a"), Value::int(rep.pkey_a as i64));
            m = m.map_assoc(Value::keyword("pkey-b"), Value::int(rep.pkey_b as i64));
            m = m.map_assoc(Value::keyword("bytes"), Value::int(rep.bytes as i64));
            m = m.map_assoc(Value::keyword("transfer-ns"), Value::float(rep.transfer_ns));
            m = m.map_assoc(Value::keyword("checksum"), Value::int((rep.checksum & 0x7FFF_FFFF_FFFF) as i64));
            m = m.map_assoc(Value::keyword("payload"), Value::bytes(&rep.received));
            m
        }
        "ec.npu/available?" => Value::bool(crate::npu_xdna::npu_available()),
        "ec.npu/probe" => crate::npu_xdna::npu_probe(),
        "ec.npu/pack-gguf-slab!" => {
            let gguf = value_to_string_loose(args.first().ok_or("ec.npu/pack-gguf-slab! expects gguf_path")?);
            let slab = value_to_string_loose(args.get(1).ok_or("ec.npu/pack-gguf-slab! expects slab_path")?);
            let mb = args.get(2).and_then(|v| v.as_int()).unwrap_or(64) as usize;
            crate::npu_xdna::npu_pack_gguf_slab(&gguf, &slab, mb)?
        }
        "ec.npu/dispatch-overlay!" => {
            let pdi = value_to_string_loose(args.first().ok_or("ec.npu/dispatch-overlay! expects pdi_path")?);
            let inst = value_to_string_loose(args.get(1).ok_or("ec.npu/dispatch-overlay! expects inst_path")?);
            let weights = value_to_string_loose(args.get(2).ok_or("ec.npu/dispatch-overlay! expects weights_path")?);
            let m = args.get(3).and_then(|v| v.as_int()).unwrap_or(256) as usize;
            let k = args.get(4).and_then(|v| v.as_int()).unwrap_or(2560) as usize;
            let n = args.get(5).and_then(|v| v.as_int()).unwrap_or(2560) as usize;
            let out_bytes = args.get(6).and_then(|v| v.as_int()).unwrap_or(4) as usize;
            let pipelined = args.get(7).map(|v| v.is_truthy()).unwrap_or(true);
            let iters = args.get(8).and_then(|v| v.as_int()).unwrap_or(300) as usize;
            crate::npu_xdna::npu_dispatch_overlay(&pdi, &inst, &weights, m, k, n, out_bytes, pipelined, iters)?
        }
        "ec.npu/lora-step!" => {
            let d_in = args.first().and_then(|v| v.as_int()).unwrap_or(256) as usize;
            let rank = args.get(1).and_then(|v| v.as_int()).unwrap_or(16) as usize;
            let d_out = args.get(2).and_then(|v| v.as_int()).unwrap_or(256) as usize;
            let lr = args.get(3).and_then(|v| v.as_float().or_else(|| v.as_int().map(|i| i as f64))).unwrap_or(0.05);
            let adv = args.get(4).and_then(|v| v.as_float().or_else(|| v.as_int().map(|i| i as f64))).unwrap_or(1.0);
            let steps = args.get(5).and_then(|v| v.as_int()).unwrap_or(20) as usize;
            crate::npu_xdna::npu_lora_fbip_step(d_in, rank, d_out, lr, adv, steps)
        }
        #[cfg(unix)]
        "ec.llm/load!" => {
            let path = value_to_string_loose(args.first().ok_or("ec.llm/load! expects gguf_path")?);
            // (ec.llm/load! path)                          -> CPU engine
            // (ec.llm/load! path {:engine :npu :pdi .. :insts .. :m-rows 256 :verify-matmuls 0})
            let npu = match args.get(1) {
                Some(o) if value_to_string_loose(&o.map_get(&Value::keyword("engine"))).trim_start_matches(':') == "npu" => {
                    Some(crate::llm_gguf::NpuOpts {
                        pdi: value_to_string_loose(&o.map_get(&Value::keyword("pdi"))),
                        insts: value_to_string_loose(&o.map_get(&Value::keyword("insts"))),
                        m_rows: o.map_get(&Value::keyword("m-rows")).as_int().unwrap_or(256) as usize,
                        verify_matmuls: o.map_get(&Value::keyword("verify-matmuls")).as_int().unwrap_or(0) as u64,
                    })
                }
                _ => None,
            };
            // (ec.llm/load! path {:engine :gpu :spv <compute.backend.spirv.gemm kernel bytes> :local-x 64})
            let gpu = match args.get(1) {
                Some(o) if value_to_string_loose(&o.map_get(&Value::keyword("engine"))).trim_start_matches(':') == "gpu" => {
                    let raw = o.map_get(&Value::keyword("spv"));
                    let spv: Vec<u8> = match raw.as_heap().map(|h| &h.payload) {
                        Some(HeapPayload::Bytes { buf, start, len }) => buf[(*start as usize)..((*start + *len) as usize)].to_vec(),
                        Some(HeapPayload::Str { buf, start, len }) => buf[(*start as usize)..((*start + *len) as usize)].to_vec(),
                        _ => return Err("ec.llm/load! :engine :gpu expects :spv SPIR-V bytes (see compute.backend.spirv.gemm)".into()),
                    };
                    Some(crate::llm_gguf::GpuOpts {
                        spv,
                        local_x: o.map_get(&Value::keyword("local-x")).as_int().unwrap_or(64) as usize,
                        bt: o.map_get(&Value::keyword("bt")).as_int().unwrap_or(16) as usize,
                        api: crate::llm_gguf::GpuApi {
                            alloc: crate::runtime::vulkan_compute::alloc_ssbo,
                            free: crate::runtime::vulkan_compute::free_ssbo,
                            patch: crate::runtime::vulkan_compute::patch_ssbo,
                            dispatch: crate::runtime::vulkan_compute::dispatch_compute,
                            read: crate::runtime::vulkan_compute::read_ssbo_into,
                        },
                    })
                }
                _ => None,
            };
            let (id, m) = crate::llm_gguf::load_model(&path, npu, gpu)?;
            let mut out = Value::empty_map();
            out = out.map_assoc(Value::keyword("id"), Value::int(id as i64));
            out = out.map_assoc(Value::keyword("name"), Value::string(&m.name));
            out = out.map_assoc(Value::keyword("path"), Value::string(&m.path));
            out = out.map_assoc(Value::keyword("layers"), Value::int(m.n_layer as i64));
            out = out.map_assoc(Value::keyword("d-model"), Value::int(m.d as i64));
            out = out.map_assoc(Value::keyword("d-ff"), Value::int(m.ff as i64));
            out = out.map_assoc(Value::keyword("heads"), Value::int(m.n_head as i64));
            out = out.map_assoc(Value::keyword("kv-heads"), Value::int(m.n_kv as i64));
            out = out.map_assoc(Value::keyword("vocab"), Value::int(m.vocab as i64));
            out = out.map_assoc(Value::keyword("file-mb"), Value::float(m.file_bytes as f64 / 1048576.0));
            out = out.map_assoc(Value::keyword("load-ms"), Value::float(m.load_ms));
            out = out.map_assoc(Value::keyword("threads"), Value::int(m.threads() as i64));
            out = out.map_assoc(Value::keyword("engine"), Value::keyword(m.engine()));
            out = out.map_assoc(Value::keyword("on-npu"), Value::bool(m.npu_units() > 0));
            out = out.map_assoc(Value::keyword("npu-weight-units"), Value::int(m.npu_units() as i64));
            out = out.map_assoc(Value::keyword("npu-rows"), Value::int(m.npu_rows() as i64));
            out = out.map_assoc(Value::keyword("npu-build-ms"), Value::float(m.npu_build_ms));
            out = out.map_assoc(Value::keyword("on-gpu"), Value::bool(m.gpu_matrices() > 0));
            out = out.map_assoc(Value::keyword("gpu-matrices"), Value::int(m.gpu_matrices() as i64));
            out = out.map_assoc(Value::keyword("accel-build-ms"), Value::float(m.npu_build_ms));
            out
        }
        #[cfg(unix)]
        "ec.llm/tokenize" => {
            let h = args.first().ok_or("ec.llm/tokenize expects model")?;
            let id = h.as_int().or_else(|| h.map_get(&Value::keyword("id")).as_int()).ok_or("ec.llm/tokenize: bad model handle")?;
            let text = value_to_string_loose(args.get(1).ok_or("ec.llm/tokenize expects text")?);
            let m = crate::llm_gguf::get_model(id as usize)?;
            Value::vec(m.tok.encode(&text).into_iter().map(|t| Value::int(t as i64)).collect())
        }
        #[cfg(unix)]
        "ec.llm/rollouts!" => {
            let h = args.first().ok_or("ec.llm/rollouts! expects model")?;
            let id = h.as_int().or_else(|| h.map_get(&Value::keyword("id")).as_int()).ok_or("ec.llm/rollouts!: bad model handle")?;
            let prompt = value_to_string_loose(args.get(1).ok_or("ec.llm/rollouts! expects prompt")?);
            let m = crate::llm_gguf::get_model(id as usize)?;
            let mut o = crate::llm_gguf::GenOpts::default();
            if let Some(opts) = args.get(2) {
                let num = |k: &str| { let v = opts.map_get(&Value::keyword(k)); v.as_float().or_else(|| v.as_int().map(|i| i as f64)) };
                let tv = opts.map_get(&Value::keyword("temps"));
                if let Ok(ts) = value_to_f64_vec(&tv) { if !ts.is_empty() { o.temps = ts.into_iter().map(|t| t as f32).collect(); } }
                if let Some(k) = num("k") {
                    let base = o.temps.clone();
                    o.temps = (0..(k as usize).max(1)).map(|i| base[i % base.len()]).collect();
                }
                if let Some(v) = num("max-tokens") { o.max_tokens = v as usize; }
                if let Some(v) = num("top-k") { o.top_k = v as usize; }
                if let Some(v) = num("top-p") { o.top_p = v as f32; }
                if let Some(v) = num("seed") { o.seed = v as u64; }
                if let Some(b) = opts.map_get(&Value::keyword("think")).as_bool() { o.think = b; }
                if let Some(b) = opts.map_get(&Value::keyword("raw")).as_bool() { o.raw = b; }
                if let Some(b) = opts.map_get(&Value::keyword("capture")).as_bool() { o.capture = b; }
                if let Some(s) = opts.map_get(&Value::keyword("system")).as_str_owned() { o.system = Some(s); }
            }
            let g = m.rollouts(&prompt, &o)?;
            let total: usize = g.tokens.iter().sum();
            let dec_s = (g.decode_ms / 1000.0).max(1e-9);
            let mut out = Value::empty_map();
            out = out.map_assoc(Value::keyword("texts"), Value::vec(g.texts.iter().map(|t| Value::string(t)).collect()));
            out = out.map_assoc(Value::keyword("tokens"), Value::vec(g.tokens.iter().map(|&t| Value::int(t as i64)).collect()));
            out = out.map_assoc(Value::keyword("finished"), Value::vec(g.finished.iter().map(|&b| Value::bool(b)).collect()));
            out = out.map_assoc(Value::keyword("temps"), Value::vec(o.temps.iter().map(|&t| Value::float(t as f64)).collect()));
            out = out.map_assoc(Value::keyword("k"), Value::int(g.texts.len() as i64));
            out = out.map_assoc(Value::keyword("seed"), Value::int(o.seed as i64));
            out = out.map_assoc(Value::keyword("prompt-tokens"), Value::int(g.prompt_tokens as i64));
            out = out.map_assoc(Value::keyword("total-tokens"), Value::int(total as i64));
            out = out.map_assoc(Value::keyword("steps"), Value::int(g.steps as i64));
            out = out.map_assoc(Value::keyword("prefill-ms"), Value::float(g.prefill_ms));
            out = out.map_assoc(Value::keyword("decode-ms"), Value::float(g.decode_ms));
            out = out.map_assoc(Value::keyword("wall-ms"), Value::float(g.prefill_ms + g.decode_ms));
            out = out.map_assoc(Value::keyword("tok-s"), Value::float(total as f64 / dec_s));
            out = out.map_assoc(Value::keyword("steps-s"), Value::float(g.steps as f64 / dec_s));
            out = out.map_assoc(Value::keyword("threads"), Value::int(g.threads as i64));
            let macs = (g.npu_macs + g.cpu_macs + g.gpu_macs).max(1) as f64;
            out = out.map_assoc(Value::keyword("gpu-macs"), Value::float(g.gpu_macs as f64));
            out = out.map_assoc(Value::keyword("gpu-mac-share"), Value::float(g.gpu_macs as f64 / macs));
            out = out.map_assoc(Value::keyword("gpu-dispatches"), Value::int(g.gpu_dispatches as i64));
            out = out.map_assoc(Value::keyword("engine"), Value::keyword(g.engine));
            out = out.map_assoc(Value::keyword("on-npu"), Value::bool(g.npu_macs > 0));
            out = out.map_assoc(Value::keyword("npu-macs"), Value::float(g.npu_macs as f64));
            out = out.map_assoc(Value::keyword("cpu-macs"), Value::float(g.cpu_macs as f64));
            out = out.map_assoc(Value::keyword("npu-mac-share"), Value::float(g.npu_macs as f64 / macs));
            out = out.map_assoc(Value::keyword("npu-ms"), Value::float(g.npu_ms));
            out = out.map_assoc(Value::keyword("npu-dispatches"), Value::int(g.npu_dispatches as i64));
            out = out.map_assoc(Value::keyword("verified-cells"), Value::int(g.verified_cells as i64));
            out = out.map_assoc(Value::keyword("mismatched-cells"), Value::int(g.mismatched_cells as i64));
            out
        }
        #[cfg(unix)]
        "ec.llm/lora-init!" => {
            // (ec.llm/lora-init! model {:rank 8 :scale 1.0 :seed 1})  B = 0, so the policy starts unchanged
            let h = args.first().ok_or("ec.llm/lora-init! expects model")?;
            let id = h.as_int().or_else(|| h.map_get(&Value::keyword("id")).as_int()).ok_or("ec.llm/lora-init!: bad model handle")?;
            let m = crate::llm_gguf::get_model(id as usize)?;
            let empty = Value::empty_map();
            let o = args.get(1).unwrap_or(&empty);
            let num = |k: &str, d: f64| { let v = o.map_get(&Value::keyword(k)); v.as_float().or_else(|| v.as_int().map(|i| i as f64)).unwrap_or(d) };
            let (rank, scale, seed) = (num("rank", 8.0) as usize, num("scale", 1.0) as f32, num("seed", 1.0) as u64);
            m.lora_init(rank, scale, seed)?;
            let mut out = Value::empty_map();
            out = out.map_assoc(Value::keyword("rank"), Value::int(rank as i64));
            out = out.map_assoc(Value::keyword("params"), Value::int((rank * (m.d + m.vocab)) as i64));
            out
        }
        #[cfg(unix)]
        "ec.llm/forward-backward!" => {
            // (ec.llm/forward-backward! model advantages) over the rollouts last sampled with {:capture true}
            let h = args.first().ok_or("ec.llm/forward-backward! expects model")?;
            let id = h.as_int().or_else(|| h.map_get(&Value::keyword("id")).as_int()).ok_or("ec.llm/forward-backward!: bad model handle")?;
            let m = crate::llm_gguf::get_model(id as usize)?;
            let adv: Vec<f32> = value_to_f64_vec(args.get(1).ok_or("ec.llm/forward-backward! expects advantages")?)?.into_iter().map(|a| a as f32).collect();
            let st = m.forward_backward(&adv)?;
            let mut out = Value::empty_map();
            out = out.map_assoc(Value::keyword("positions"), Value::int(st.positions as i64));
            out = out.map_assoc(Value::keyword("loss"), Value::float(st.loss));
            out = out.map_assoc(Value::keyword("mean-logp"), Value::float(st.mean_logp));
            out = out.map_assoc(Value::keyword("ms"), Value::float(st.ms));
            out = out.map_assoc(Value::keyword("gpu-dispatches"), Value::int(st.gpu_dispatches as i64));
            out = out.map_assoc(Value::keyword("engine"), Value::keyword(m.engine()));
            out
        }
        #[cfg(unix)]
        "ec.llm/optim-step!" => {
            // (ec.llm/optim-step! model {:lr 1e-3})  Adam over the accumulated LoRA gradients
            let h = args.first().ok_or("ec.llm/optim-step! expects model")?;
            let id = h.as_int().or_else(|| h.map_get(&Value::keyword("id")).as_int()).ok_or("ec.llm/optim-step!: bad model handle")?;
            let m = crate::llm_gguf::get_model(id as usize)?;
            let lr = args.get(1).map(|o| o.map_get(&Value::keyword("lr"))).and_then(|v| v.as_float().or_else(|| v.as_int().map(|i| i as f64))).unwrap_or(1e-3) as f32;
            let (used, norm) = m.optim_step(lr)?;
            let mut out = Value::empty_map();
            out = out.map_assoc(Value::keyword("positions"), Value::int(used as i64));
            out = out.map_assoc(Value::keyword("grad-norm"), Value::float(norm));
            out = out.map_assoc(Value::keyword("lr"), Value::float(lr as f64));
            out
        }
        "compute.gpu/info" => {
            let (gpus, mpk_dma) = crate::runtime::vulkan_compute::gpu_info();
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("available"), Value::bool(!gpus.is_empty()));
            m = m.map_assoc(Value::keyword("mpk-dma?"), Value::bool(mpk_dma));
            m = m.map_assoc(
                Value::keyword("gpus"),
                Value::vec(gpus.iter().map(|g| Value::string(g)).collect()),
            );
            m
        }
        "compute.gpu/alloc-ssbo" => {
            let v = args.first().ok_or("compute.gpu/alloc-ssbo expects a numeric vector")?;
            let items = match v.as_heap().map(|h| &h.payload) {
                Some(HeapPayload::Vec(xs)) => xs,
                _ => return Err("compute.gpu/alloc-ssbo expects a vector".into()),
            };
            let mut floats = Vec::with_capacity(items.len());
            for x in items {
                let f = x.as_float().or_else(|| x.as_int().map(|i| i as f64)).unwrap_or(0.0);
                floats.push(f as f32);
            }
            let id = crate::runtime::vulkan_compute::alloc_ssbo(&floats)?;
            Value::int(id as i64)
        }
        "compute.gpu/patch-ssbo!" => {
            let id = args.first().and_then(|v| v.as_int()).ok_or("compute.gpu/patch-ssbo! expects handle")? as u64;
            let off = args.get(1).and_then(|v| v.as_int()).ok_or("compute.gpu/patch-ssbo! expects offset")? as usize;
            let v = args.get(2).ok_or("compute.gpu/patch-ssbo! expects numeric vector")?;
            let items = match v.as_heap().map(|h| &h.payload) {
                Some(HeapPayload::Vec(xs)) => xs,
                _ => return Err("compute.gpu/patch-ssbo! expects a vector".into()),
            };
            let mut floats = Vec::with_capacity(items.len());
            for x in items {
                let f = x.as_float().or_else(|| x.as_int().map(|i| i as f64)).unwrap_or(0.0);
                floats.push(f as f32);
            }
            let us = crate::runtime::vulkan_compute::patch_ssbo(id, off, &floats)?;
            Value::float(us)
        }
        "compute.gpu/dispatch!" => {
            let raw = args.first().ok_or("compute.gpu/dispatch! expects SPIR-V bytes")?;
            let spv_bytes: Vec<u8> = match raw.as_heap().map(|h| &h.payload) {
                Some(HeapPayload::Bytes { buf, start, len }) => buf[(*start as usize)..((*start + *len) as usize)].to_vec(),
                Some(HeapPayload::Str { buf, start, len }) => buf[(*start as usize)..((*start + *len) as usize)].to_vec(),
                _ => return Err("compute.gpu/dispatch! expects SPIR-V byte buffer".into()),
            };
            let binds_v = args.get(1).ok_or("compute.gpu/dispatch! expects bindings vector")?;
            let binds_items = match binds_v.as_heap().map(|h| &h.payload) {
                Some(HeapPayload::Vec(xs)) => xs,
                _ => return Err("compute.gpu/dispatch! bindings must be a vector".into()),
            };
            let mut binds = Vec::with_capacity(binds_items.len());
            for b in binds_items {
                binds.push(b.as_int().ok_or("compute.gpu/dispatch! binding must be int handle")? as u64);
            }
            let gx = args.get(2).and_then(|v| v.as_int()).unwrap_or(1).max(1) as u32;
            let us = crate::runtime::vulkan_compute::dispatch_compute(&spv_bytes, &binds, gx)?;
            Value::float(us)
        }
        "compute.gpu/read-ssbo" => {
            let id = args.first().and_then(|v| v.as_int()).ok_or("compute.gpu/read-ssbo expects handle")? as u64;
            let off = args.get(1).and_then(|v| v.as_int()).unwrap_or(0).max(0) as usize;
            let cnt = args.get(2).and_then(|v| v.as_int()).ok_or("compute.gpu/read-ssbo expects count")?.max(0) as usize;
            let fs = crate::runtime::vulkan_compute::read_ssbo(id, off, cnt)?;
            Value::vec(fs.into_iter().map(|f| Value::float(f as f64)).collect())
        }
        "compute.gpu/alloc-u32-ssbo" => {
            let v = args.first().ok_or("compute.gpu/alloc-u32-ssbo expects int count or int vector")?;
            if let Some(n) = v.as_int() {
                let vals = vec![0u32; n.max(0) as usize];
                Value::int(crate::runtime::vulkan_compute::alloc_u32_ssbo(&vals)? as i64)
            } else {
                let items = match v.as_heap().map(|h| &h.payload) {
                    Some(HeapPayload::Vec(xs)) => xs,
                    _ => return Err("compute.gpu/alloc-u32-ssbo expects an int count or vector".into()),
                };
                let mut vals = Vec::with_capacity(items.len());
                for x in items {
                    vals.push(x.as_int().unwrap_or(0).max(0) as u32);
                }
                Value::int(crate::runtime::vulkan_compute::alloc_u32_ssbo(&vals)? as i64)
            }
        }
        "compute.gpu/patch-u32-ssbo!" => {
            let id = args.first().and_then(|v| v.as_int()).ok_or("compute.gpu/patch-u32-ssbo! expects handle")? as u64;
            let off = args.get(1).and_then(|v| v.as_int()).ok_or("compute.gpu/patch-u32-ssbo! expects offset")? as usize;
            let v = args.get(2).ok_or("compute.gpu/patch-u32-ssbo! expects int vector")?;
            let items = match v.as_heap().map(|h| &h.payload) {
                Some(HeapPayload::Vec(xs)) => xs,
                _ => return Err("compute.gpu/patch-u32-ssbo! expects a vector".into()),
            };
            let mut vals = Vec::with_capacity(items.len());
            for x in items {
                vals.push(x.as_int().unwrap_or(0).max(0) as u32);
            }
            Value::float(crate::runtime::vulkan_compute::patch_u32_ssbo(id, off, &vals)?)
        }
        "compute.gpu/patch-scattered!" => {
            let id = args.first().and_then(|v| v.as_int()).ok_or("compute.gpu/patch-scattered! expects handle")? as u64;
            let v = args.get(1).ok_or("compute.gpu/patch-scattered! expects vector of [idx val] pairs")?;
            let items = match v.as_heap().map(|h| &h.payload) {
                Some(HeapPayload::Vec(xs)) => xs,
                _ => return Err("compute.gpu/patch-scattered! expects a vector".into()),
            };
            let mut pairs = Vec::with_capacity(items.len());
            for pval in items {
                if let Some(HeapPayload::Vec(pair)) = pval.as_heap().map(|h| &h.payload) {
                    if pair.len() >= 2 {
                        let idx = pair[0].as_int().unwrap_or(0).max(0) as usize;
                        let fv = pair[1].as_float().or_else(|| pair[1].as_int().map(|i| i as f64)).unwrap_or(0.0) as f32;
                        pairs.push((idx, fv));
                    }
                }
            }
            Value::float(crate::runtime::vulkan_compute::patch_scattered_ssbo(id, &pairs)?)
        }
        "compute.gpu/dispatch-indirect!" => {
            let raw = args.first().ok_or("compute.gpu/dispatch-indirect! expects SPIR-V bytes")?;
            let spv_bytes: Vec<u8> = match raw.as_heap().map(|h| &h.payload) {
                Some(HeapPayload::Bytes { buf, start, len }) => buf[(*start as usize)..((*start + *len) as usize)].to_vec(),
                Some(HeapPayload::Str { buf, start, len }) => buf[(*start as usize)..((*start + *len) as usize)].to_vec(),
                _ => return Err("compute.gpu/dispatch-indirect! expects SPIR-V byte buffer".into()),
            };
            let binds_v = args.get(1).ok_or("compute.gpu/dispatch-indirect! expects bindings vector")?;
            let binds_items = match binds_v.as_heap().map(|h| &h.payload) {
                Some(HeapPayload::Vec(xs)) => xs,
                _ => return Err("compute.gpu/dispatch-indirect! bindings must be a vector".into()),
            };
            let mut binds = Vec::with_capacity(binds_items.len());
            for b in binds_items {
                binds.push(b.as_int().ok_or("compute.gpu/dispatch-indirect! binding must be int")? as u64);
            }
            let gx = args.get(2).and_then(|v| v.as_int()).unwrap_or(1).max(1) as u32;
            Value::float(crate::runtime::vulkan_compute::dispatch_indirect(&spv_bytes, &binds, gx)?)
        }
        "compute.gpu/mpk-zero-copy-dma" => {
            let v = args.first().ok_or("compute.gpu/mpk-zero-copy-dma expects numeric vector")?;
            let items = match v.as_heap().map(|h| &h.payload) {
                Some(HeapPayload::Vec(xs)) => xs,
                _ => return Err("compute.gpu/mpk-zero-copy-dma expects a vector".into()),
            };
            let mut floats = Vec::with_capacity(items.len());
            for x in items {
                floats.push(x.as_float().or_else(|| x.as_int().map(|i| i as f64)).unwrap_or(0.0) as f32);
            }
            let rep = crate::runtime::vulkan_compute::mpk_zero_copy_gpu_dma(&floats)?;
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("available"), Value::bool(rep.available));
            m = m.map_assoc(Value::keyword("hw-mpk"), Value::bool(rep.hw_mpk));
            m = m.map_assoc(Value::keyword("pkey"), Value::int(rep.pkey as i64));
            m = m.map_assoc(Value::keyword("elem-count"), Value::int(rep.elem_count as i64));
            m = m.map_assoc(Value::keyword("byte-len"), Value::int(rep.byte_len as i64));
            m = m.map_assoc(Value::keyword("dma-us"), Value::float(rep.dma_us));
            m = m.map_assoc(Value::keyword("exact-match"), Value::bool(rep.exact_match));
            m = m.map_assoc(Value::keyword("gpu"), Value::string(&rep.gpu_name));
            m = m.map_assoc(Value::keyword("reason"), Value::string(&rep.reason));
            m
        }
        "ec.mpk/lru-touch!" => {
            let rid = args.first().and_then(|v| v.as_int()).ok_or("ec.mpk/lru-touch! expects realm-id")? as u64;
            let (pk, hit, cap) = crate::runtime::mpk::mpk_lru_touch(rid);
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("pkey"), Value::int(pk as i64));
            m = m.map_assoc(Value::keyword("hit?"), Value::bool(hit));
            m = m.map_assoc(Value::keyword("capacity"), Value::int(cap as i64));
            m
        }
        "ec.mpk/lru-stats" => {
            let (cap, active, hits, misses, evictions) = crate::runtime::mpk::mpk_lru_stats();
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("capacity"), Value::int(cap as i64));
            m = m.map_assoc(Value::keyword("active"), Value::int(active as i64));
            m = m.map_assoc(Value::keyword("hits"), Value::int(hits as i64));
            m = m.map_assoc(Value::keyword("misses"), Value::int(misses as i64));
            m = m.map_assoc(Value::keyword("evictions"), Value::int(evictions as i64));
            m
        }
        "compute.gpu/alloc-i32-ssbo" => {
            let v = args.first().ok_or("compute.gpu/alloc-i32-ssbo expects int vector")?;
            let items = match v.as_heap().map(|h| &h.payload) {
                Some(HeapPayload::Vec(xs)) => xs,
                _ => return Err("compute.gpu/alloc-i32-ssbo expects a vector".into()),
            };
            let vals: Vec<i32> = items.iter().map(|x| x.as_int().unwrap_or(0) as i32).collect();
            Value::int(crate::runtime::vulkan_compute::alloc_i32_ssbo(&vals)? as i64)
        }
        "compute.gpu/patch-i32-ssbo!" => {
            let id = args.first().and_then(|v| v.as_int()).ok_or("compute.gpu/patch-i32-ssbo! expects handle")? as u64;
            let off = args.get(1).and_then(|v| v.as_int()).ok_or("compute.gpu/patch-i32-ssbo! expects offset")? as usize;
            let v = args.get(2).ok_or("compute.gpu/patch-i32-ssbo! expects int vector")?;
            let items = match v.as_heap().map(|h| &h.payload) {
                Some(HeapPayload::Vec(xs)) => xs,
                _ => return Err("compute.gpu/patch-i32-ssbo! expects a vector".into()),
            };
            let vals: Vec<i32> = items.iter().map(|x| x.as_int().unwrap_or(0) as i32).collect();
            Value::float(crate::runtime::vulkan_compute::patch_i32_ssbo(id, off, &vals)?)
        }
        "compute.gpu/read-i32-ssbo" => {
            let id = args.first().and_then(|v| v.as_int()).ok_or("compute.gpu/read-i32-ssbo expects handle")? as u64;
            let off = args.get(1).and_then(|v| v.as_int()).unwrap_or(0).max(0) as usize;
            let cnt = args.get(2).and_then(|v| v.as_int()).ok_or("compute.gpu/read-i32-ssbo expects count")?.max(0) as usize;
            let vals = crate::runtime::vulkan_compute::read_i32_ssbo(id, off, cnt)?;
            Value::vec(vals.into_iter().map(|v| Value::int(v as i64)).collect())
        }
        "compute.gpu/alloc-mpk-ring" => {
            let cap = args.first().and_then(|v| v.as_int()).unwrap_or(1024).max(1) as usize;
            let (id, pkey, hw_mpk) = crate::runtime::vulkan_compute::alloc_mpk_ring(cap)?;
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("id"), Value::int(id as i64));
            m = m.map_assoc(Value::keyword("pkey"), Value::int(pkey as i64));
            m = m.map_assoc(Value::keyword("hw-mpk"), Value::bool(hw_mpk));
            m
        }
        "compute.gpu/write-mpk-ring!" => {
            let id = args.first().and_then(|v| v.as_int()).ok_or("compute.gpu/write-mpk-ring! expects ring id")? as u64;
            let v = args.get(1).ok_or("compute.gpu/write-mpk-ring! expects numeric vector")?;
            let items = match v.as_heap().map(|h| &h.payload) {
                Some(HeapPayload::Vec(xs)) => xs,
                _ => return Err("compute.gpu/write-mpk-ring! expects a vector".into()),
            };
            let floats: Vec<f32> = items.iter().map(|x| x.as_float().or_else(|| x.as_int().map(|i| i as f64)).unwrap_or(0.0) as f32).collect();
            let (dma_us, exact) = crate::runtime::vulkan_compute::write_and_dma_mpk_ring(id, &floats)?;
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("dma-us"), Value::float(dma_us));
            m = m.map_assoc(Value::keyword("exact-match"), Value::bool(exact));
            m
        }
        "compute.gpu/free-mpk-ring!" => {
            let id = args.first().and_then(|v| v.as_int()).ok_or("compute.gpu/free-mpk-ring! expects ring id")? as u64;
            crate::runtime::vulkan_compute::free_mpk_ring(id)?;
            Value::keyword("ok")
        }
        "compute.gpu/dispatch-graph!" => {
            let steps_v = args.first().ok_or("compute.gpu/dispatch-graph! expects steps vector")?;
            let repeats = args.get(1).and_then(|v| v.as_int()).unwrap_or(1).max(1) as u32;
            let step_items = match steps_v.as_heap().map(|h| &h.payload) {
                Some(HeapPayload::Vec(xs)) => xs,
                _ => return Err("compute.gpu/dispatch-graph! steps must be a vector".into()),
            };
            let mut steps: Vec<(Vec<u8>, Vec<u64>, u32)> = Vec::with_capacity(step_items.len());
            for st in step_items {
                let bytes_val = st.map_get(&Value::keyword("bytes"));
                let bytes = match bytes_val.as_heap().map(|h| &h.payload) {
                    Some(HeapPayload::Bytes { buf, start, len }) => buf[(*start as usize)..((*start + *len) as usize)].to_vec(),
                    _ => return Err("compute.gpu/dispatch-graph! :bytes must be byte buffer".into()),
                };
                let binds_val = st.map_get(&Value::keyword("bindings"));
                let bind_items = match binds_val.as_heap().map(|h| &h.payload) {
                    Some(HeapPayload::Vec(xs)) => xs,
                    _ => return Err("compute.gpu/dispatch-graph! :bindings must be vector".into()),
                };
                let mut binds = Vec::with_capacity(bind_items.len());
                for b in bind_items {
                    binds.push(b.as_int().ok_or("compute.gpu/dispatch-graph! binding must be int")? as u64);
                }
                let groups = st.map_get(&Value::keyword("groups"))
                    .as_int()
                    .unwrap_or(1)
                    .max(1) as u32;
                steps.push((bytes, binds, groups));
            }
            Value::float(crate::runtime::vulkan_compute::dispatch_graph(&steps, repeats)?)
        }
        "compute.gpu/alloc-ssbo-buf" => {
            let bid = args.first().and_then(|v| v.as_int()).ok_or("compute.gpu/alloc-ssbo-buf expects buf id")? as u64;
            Value::int(crate::runtime::vulkan_compute::alloc_ssbo_from_buf(bid)? as i64)
        }
        "compute.gpu/patch-ssbo-buf!" => {
            let sid = args.first().and_then(|v| v.as_int()).ok_or("compute.gpu/patch-ssbo-buf! expects ssbo id")? as u64;
            let off = args.get(1).and_then(|v| v.as_int()).unwrap_or(0).max(0) as usize;
            let bid = args.get(2).and_then(|v| v.as_int()).ok_or("compute.gpu/patch-ssbo-buf! expects buf id")? as u64;
            Value::float(crate::runtime::vulkan_compute::patch_ssbo_from_buf(sid, off, bid)?)
        }
        "compute.gpu/read-ssbo-buf!" => {
            let sid = args.first().and_then(|v| v.as_int()).ok_or("compute.gpu/read-ssbo-buf! expects ssbo id")? as u64;
            let off = args.get(1).and_then(|v| v.as_int()).unwrap_or(0).max(0) as usize;
            let bid = args.get(2).and_then(|v| v.as_int()).ok_or("compute.gpu/read-ssbo-buf! expects buf id")? as u64;
            let cnt = args.get(3).and_then(|v| v.as_int()).ok_or("compute.gpu/read-ssbo-buf! expects count")?.max(0) as usize;
            Value::float(crate::runtime::vulkan_compute::read_ssbo_to_buf(sid, off, bid, cnt)?)
        }
        "ec.buf/f32-fill" => {
            let n = args.first().and_then(|v| v.as_int()).unwrap_or(0).max(0) as usize;
            let fill = args.get(1).and_then(|v| v.as_float().or_else(|| v.as_int().map(|i| i as f64))).unwrap_or(0.0) as f32;
            Value::int(crate::runtime::typed_buf::alloc_f32_fill(n, fill) as i64)
        }
        "ec.buf/f32-ramp" => {
            let n = args.first().and_then(|v| v.as_int()).unwrap_or(0).max(0) as usize;
            let start = args.get(1).and_then(|v| v.as_float().or_else(|| v.as_int().map(|i| i as f64))).unwrap_or(0.0) as f32;
            let step = args.get(2).and_then(|v| v.as_float().or_else(|| v.as_int().map(|i| i as f64))).unwrap_or(1.0) as f32;
            let wrap = args.get(3).and_then(|v| v.as_int()).unwrap_or(0).max(0) as usize;
            Value::int(crate::runtime::typed_buf::alloc_f32_ramp(n, start, step, wrap) as i64)
        }
        "ec.buf/f32-from-vec" => {
            let v = args.first().ok_or("ec.buf/f32-from-vec expects vector")?;
            let items = match v.as_heap().map(|h| &h.payload) {
                Some(HeapPayload::Vec(xs)) => xs,
                _ => return Err("ec.buf/f32-from-vec expects a vector".into()),
            };
            let floats: Vec<f32> = items.iter().map(|x| x.as_float().or_else(|| x.as_int().map(|i| i as f64)).unwrap_or(0.0) as f32).collect();
            Value::int(crate::runtime::typed_buf::alloc_f32_from_vec(floats) as i64)
        }
        "ec.buf/f32-len" => {
            let id = args.first().and_then(|v| v.as_int()).ok_or("ec.buf/f32-len expects buf id")? as u64;
            Value::int(crate::runtime::typed_buf::f32_len(id)? as i64)
        }
        "ec.buf/f32-get" => {
            let id = args.first().and_then(|v| v.as_int()).ok_or("ec.buf/f32-get expects buf id")? as u64;
            let idx = args.get(1).and_then(|v| v.as_int()).unwrap_or(0).max(0) as usize;
            Value::float(crate::runtime::typed_buf::f32_get(id, idx)? as f64)
        }
        "ec.buf/f32-set!" => {
            let id = args.first().and_then(|v| v.as_int()).ok_or("ec.buf/f32-set! expects buf id")? as u64;
            let idx = args.get(1).and_then(|v| v.as_int()).unwrap_or(0).max(0) as usize;
            let val = args.get(2).and_then(|v| v.as_float().or_else(|| v.as_int().map(|i| i as f64))).unwrap_or(0.0) as f32;
            crate::runtime::typed_buf::f32_set(id, idx, val)?;
            Value::keyword("ok")
        }
        "ec.buf/f32-slice" => {
            let id = args.first().and_then(|v| v.as_int()).ok_or("ec.buf/f32-slice expects buf id")? as u64;
            let off = args.get(1).and_then(|v| v.as_int()).unwrap_or(0).max(0) as usize;
            let cnt = args.get(2).and_then(|v| v.as_int()).unwrap_or(0).max(0) as usize;
            let vals = crate::runtime::typed_buf::f32_slice_clone(id, off, cnt)?;
            Value::vec(vals.into_iter().map(|f| Value::float(f as f64)).collect())
        }
        "ec.buf/f32-sum" => {
            let id = args.first().and_then(|v| v.as_int()).ok_or("ec.buf/f32-sum expects buf id")? as u64;
            Value::float(crate::runtime::typed_buf::f32_sum(id)?)
        }
        "ec.buf/f32-dot" => {
            let a = args.first().and_then(|v| v.as_int()).ok_or("ec.buf/f32-dot expects buf a")? as u64;
            let b = args.get(1).and_then(|v| v.as_int()).ok_or("ec.buf/f32-dot expects buf b")? as u64;
            Value::float(crate::runtime::typed_buf::f32_dot(a, b)?)
        }
        "ec.buf/free!" => {
            let id = args.first().and_then(|v| v.as_int()).ok_or("ec.buf/free! expects id")? as u64;
            crate::runtime::typed_buf::free_buf(id);
            Value::keyword("ok")
        }
        "ec.buf/compile-kernel" => {
            use crate::runtime::typed_buf::F32Op;
            let ops_v = args.first().ok_or("ec.buf/compile-kernel expects ops vector")?;
            let res_slot = args.get(1).and_then(|v| v.as_int()).unwrap_or(0).max(0) as usize;
            let items = match ops_v.as_heap().map(|h| &h.payload) {
                Some(HeapPayload::Vec(xs)) => xs,
                _ => return Err("ec.buf/compile-kernel expects a vector of op specs".into()),
            };
            let mut ops = Vec::with_capacity(items.len());
            for it in items {
                let parts = match it.as_heap().map(|h| &h.payload) {
                    Some(HeapPayload::Vec(xs)) if !xs.is_empty() => xs,
                    _ => return Err("ec.buf/compile-kernel op must be vector".into()),
                };
                let tag_s = parts[0].as_atom().map(atom_name).unwrap_or_default();
                let tag = tag_s.as_str();
                let op = match tag {
                    "const" => {
                        let c = parts.get(1).and_then(|v| v.as_float().or_else(|| v.as_int().map(|i| i as f64))).unwrap_or(0.0) as f32;
                        F32Op::Const(c)
                    }
                    "add" => F32Op::Add(parts.get(1).and_then(|v| v.as_int()).unwrap_or(0) as usize, parts.get(2).and_then(|v| v.as_int()).unwrap_or(0) as usize),
                    "sub" => F32Op::Sub(parts.get(1).and_then(|v| v.as_int()).unwrap_or(0) as usize, parts.get(2).and_then(|v| v.as_int()).unwrap_or(0) as usize),
                    "mul" => F32Op::Mul(parts.get(1).and_then(|v| v.as_int()).unwrap_or(0) as usize, parts.get(2).and_then(|v| v.as_int()).unwrap_or(0) as usize),
                    "div" => F32Op::Div(parts.get(1).and_then(|v| v.as_int()).unwrap_or(0) as usize, parts.get(2).and_then(|v| v.as_int()).unwrap_or(0) as usize),
                    "gt"  => F32Op::Gt (parts.get(1).and_then(|v| v.as_int()).unwrap_or(0) as usize, parts.get(2).and_then(|v| v.as_int()).unwrap_or(0) as usize),
                    "lt"  => F32Op::Lt (parts.get(1).and_then(|v| v.as_int()).unwrap_or(0) as usize, parts.get(2).and_then(|v| v.as_int()).unwrap_or(0) as usize),
                    "ge"  => F32Op::Ge (parts.get(1).and_then(|v| v.as_int()).unwrap_or(0) as usize, parts.get(2).and_then(|v| v.as_int()).unwrap_or(0) as usize),
                    "le"  => F32Op::Le (parts.get(1).and_then(|v| v.as_int()).unwrap_or(0) as usize, parts.get(2).and_then(|v| v.as_int()).unwrap_or(0) as usize),
                    "select" => F32Op::Select(
                        parts.get(1).and_then(|v| v.as_int()).unwrap_or(0) as usize,
                        parts.get(2).and_then(|v| v.as_int()).unwrap_or(0) as usize,
                        parts.get(3).and_then(|v| v.as_int()).unwrap_or(0) as usize,
                    ),
                    _ => return Err(format!("ec.buf/compile-kernel: unknown op :{}", tag)),
                };
                ops.push(op);
            }
            let (id, is_avx2, code_bytes) = crate::runtime::typed_buf::compile_f32_kernel(ops, res_slot);
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("id"), Value::int(id as i64));
            m = m.map_assoc(Value::keyword("avx2?"), Value::bool(is_avx2));
            m = m.map_assoc(Value::keyword("code-bytes"), Value::int(code_bytes as i64));
            m
        }
        "ec.buf/run-kernel!" => {
            let kid = args.first().and_then(|v| v.as_int()).ok_or("ec.buf/run-kernel! expects kernel id")? as u64;
            let in_id = args.get(1).and_then(|v| v.as_int()).ok_or("ec.buf/run-kernel! expects in buf id")? as u64;
            let out_id = args.get(2).and_then(|v| v.as_int()).ok_or("ec.buf/run-kernel! expects out buf id")? as u64;
            let sc = args.get(3).and_then(|v| v.as_float().or_else(|| v.as_int().map(|i| i as f64))).unwrap_or(1.0) as f32;
            let bi = args.get(4).and_then(|v| v.as_float().or_else(|| v.as_int().map(|i| i as f64))).unwrap_or(0.0) as f32;
            Value::float(crate::runtime::typed_buf::run_f32_kernel(kid, in_id, out_id, sc, bi)?)
        }
        "ec.buf/run-kernel-sum!" => {
            let kid = args.first().and_then(|v| v.as_int()).ok_or("ec.buf/run-kernel-sum! expects kernel id")? as u64;
            let in_id = args.get(1).and_then(|v| v.as_int()).ok_or("ec.buf/run-kernel-sum! expects in buf id")? as u64;
            let sc = args.get(2).and_then(|v| v.as_float().or_else(|| v.as_int().map(|i| i as f64))).unwrap_or(1.0) as f32;
            let bi = args.get(3).and_then(|v| v.as_float().or_else(|| v.as_int().map(|i| i as f64))).unwrap_or(0.0) as f32;
            let (sum, us) = crate::runtime::typed_buf::run_f32_kernel_sum(kid, in_id, sc, bi)?;
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("sum"), Value::float(sum));
            m = m.map_assoc(Value::keyword("us"), Value::float(us));
            m
        }
        "ec.buf/run-kernel-par!" => {
            let kid = args.first().and_then(|v| v.as_int()).ok_or("ec.buf/run-kernel-par! expects kernel id")? as u64;
            let in_id = args.get(1).and_then(|v| v.as_int()).ok_or("ec.buf/run-kernel-par! expects in buf id")? as u64;
            let out_id = args.get(2).and_then(|v| v.as_int()).ok_or("ec.buf/run-kernel-par! expects out buf id")? as u64;
            let sc = args.get(3).and_then(|v| v.as_float().or_else(|| v.as_int().map(|i| i as f64))).unwrap_or(1.0) as f32;
            let bi = args.get(4).and_then(|v| v.as_float().or_else(|| v.as_int().map(|i| i as f64))).unwrap_or(0.0) as f32;
            let threads = args.get(5).and_then(|v| v.as_int()).unwrap_or(4).max(1) as usize;
            let (us, used) = crate::runtime::typed_buf::run_f32_kernel_par(kid, in_id, out_id, sc, bi, threads)?;
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("us"), Value::float(us));
            m = m.map_assoc(Value::keyword("threads"), Value::int(used as i64));
            m
        }
        "compute.gpu/free-ssbo!" => {
            let id = args.first().and_then(|v| v.as_int()).ok_or("compute.gpu/free-ssbo! expects handle")? as u64;
            crate::runtime::vulkan_compute::free_ssbo(id)?;
            Value::keyword("ok")
        }
        "compiler.jit/tier-stats" => {
            if std::env::var_os("ENCHANT_DUMP_HOT").is_some() {
                crate::ec_vm::dump_hot_jit_report(rt);
            }
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("compiled-fns"), Value::int(crate::jit_cnp::AUTO_TIER_COMPILED.load(Ordering::Relaxed) as i64));
            m = m.map_assoc(Value::keyword("jit-calls"), Value::int(crate::jit_cnp::AUTO_TIER_CALLS.load(Ordering::Relaxed) as i64));
            m = m.map_assoc(Value::keyword("deopts"), Value::int(crate::jit_cnp::AUTO_TIER_DEOPTS.load(Ordering::Relaxed) as i64));
            m = m.map_assoc(Value::keyword("inlined-fns"), Value::int(crate::jit_cnp::AUTO_TIER_INLINED.load(Ordering::Relaxed) as i64));
            m
        }
        "compiler.jit/reset-tier-stats!" => {
            crate::jit_cnp::AUTO_TIER_COMPILED.store(0, Ordering::Relaxed);
            crate::jit_cnp::AUTO_TIER_CALLS.store(0, Ordering::Relaxed);
            crate::jit_cnp::AUTO_TIER_DEOPTS.store(0, Ordering::Relaxed);
            crate::jit_cnp::AUTO_TIER_INLINED.store(0, Ordering::Relaxed);
            Value::keyword("ok")
        }
        "compiler.jit/specialize-const" => {
            let init = args[0].as_int().unwrap_or(0);
            let id = jit_const_hub().create(realm_id, init);
            Value::int(id as i64)
        }
        "compiler.jit/call-const" => {
            let id = args[0].as_int().unwrap_or(0) as u64;
            let cell = jit_const_hub()
                .get(realm_id, id)
                .ok_or_else(|| format!("compiler.jit/call-const: unknown handle {}", id))?;
            #[cfg(target_arch = "x86_64")]
            {
                let st = cell.get_or_specialize()?;
                Value::int((st.fn_ptr)())
            }
            #[cfg(not(target_arch = "x86_64"))]
            {
                Value::int(cell.generation() as i64)
            }
        }
        "compiler.jit/update-const!" => {
            let id = args[0].as_int().unwrap_or(0) as u64;
            let new_val = args[1].as_int().unwrap_or(0);
            let cell = jit_const_hub()
                .get(realm_id, id)
                .ok_or_else(|| format!("compiler.jit/update-const!: unknown handle {}", id))?;
            Value::int(cell.update(new_val) as i64)
        }
        "ec.data.views/new" => {
            Value::int(dbsp_hub().create(realm_id) as i64)
        }
        "ec.data.views/drop!" => {
            let vid = args[0].as_int().unwrap_or(0) as u64;
            Value::bool(dbsp_hub().drop_view(realm_id, vid))
        }
        "ec.data.views/set-group!" => {
            let vid = args[0].as_int().unwrap_or(0) as u64;
            let jkey = args[1].as_int().unwrap_or(0) as u32;
            let grp = args[2].as_int().unwrap_or(0) as u16;
            let hub = dbsp_hub().views.read().unwrap();
            if let Some(m) = hub.get(&(realm_id, vid)) {
                m.lock().unwrap().set_group(jkey, grp);
                Value::keyword("ok")
            } else {
                return Err(format!("ec.data.views/set-group!: unknown view {}", vid));
            }
        }
        "ec.data.views/delta!" => {
            let vid = args[0].as_int().unwrap_or(0) as u64;
            let row_id = args[1].as_int().unwrap_or(0) as u32;
            let jkey = args[2].as_int().unwrap_or(0) as u32;
            let val = args[3].as_int().unwrap_or(0);
            let weight = args.get(4).and_then(|v| v.as_int()).unwrap_or(1);
            let hub = dbsp_hub().views.read().unwrap();
            if let Some(m) = hub.get(&(realm_id, vid)) {
                match m.lock().unwrap().apply_delta_patch(row_id, jkey, val, weight) {
                    Some((grp, delta_amt, new_total)) => {
                        let mut out = Value::empty_map();
                        out = out.map_assoc(Value::keyword("group"), Value::int(grp as i64));
                        out = out.map_assoc(Value::keyword("delta"), Value::int(delta_amt));
                        out = out.map_assoc(Value::keyword("total"), Value::int(new_total));
                        out
                    }
                    None => Value::nil(),
                }
            } else {
                return Err(format!("ec.data.views/delta!: unknown view {}", vid));
            }
        }
        "ec.data.views/total" => {
            let vid = args[0].as_int().unwrap_or(0) as u64;
            let grp = args[1].as_int().unwrap_or(0) as u16;
            let hub = dbsp_hub().views.read().unwrap();
            if let Some(m) = hub.get(&(realm_id, vid)) {
                Value::int(m.lock().unwrap().group_total(grp))
            } else {
                return Err(format!("ec.data.views/total: unknown view {}", vid));
            }
        }
        "ec.data.views/totals" => {
            let vid = args[0].as_int().unwrap_or(0) as u64;
            let hub = dbsp_hub().views.read().unwrap();
            if let Some(m) = hub.get(&(realm_id, vid)) {
                let mut out = Value::empty_map();
                for (g, t) in m.lock().unwrap().all_totals() {
                    out = out.map_assoc(Value::int(g as i64), Value::int(t));
                }
                out
            } else {
                return Err(format!("ec.data.views/totals: unknown view {}", vid));
            }
        }
        "ec.packed/encode-expr" => {
            let mut pt = crate::reactive::packed_tree::PackedTree::new();
            encode_packed_expr_val(&args[0], &mut pt)?;
            Value::bytes(&pt.bytes)
        }
        "ec.packed/eval" => {
            let raw = value_bytes(&args[0]);
            let v = crate::reactive::packed_tree::eval_bytes(&raw).map_err(|e| e.to_string())?;
            Value::int(v)
        }
        "ec.system.process/sched-stats" => {
            let st = crate::runtime::fiber_sched::fiber_scheduler().stats();
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("workers"), Value::int(st.workers as i64));
            m = m.map_assoc(Value::keyword("live-fibers"), Value::int(st.live_fibers as i64));
            m = m.map_assoc(Value::keyword("spawned-total"), Value::int(st.spawned_total as i64));
            m = m.map_assoc(Value::keyword("dispatched-msgs"), Value::int(st.dispatched_msgs as i64));
            m = m.map_assoc(Value::keyword("completed-tasks"), Value::int(st.completed_tasks as i64));
            m
        }
        "ec.sys/io-uring-batch" => {
            let n = args.first().and_then(|v| v.as_int()).unwrap_or(16).max(1) as u32;
            let (ok, completed, features) = crate::runtime::io_uring_reactor::smoke_test_io_uring_batch(n);
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("ok"), Value::bool(ok));
            m = m.map_assoc(Value::keyword("completed"), Value::int(completed as i64));
            m = m.map_assoc(Value::keyword("features"), Value::int(features as i64));
            m
        }
        "ec.sys/hw-caps" => {
            let (io_uring, io_uring_feats) = crate::runtime::io_probe::probe_io_uring();
            let mpk = crate::runtime::mpk::is_mpk_supported();
            let mut m = Value::empty_map();
            m = m.map_assoc(Value::keyword("io-uring"), Value::bool(io_uring));
            m = m.map_assoc(Value::keyword("io-uring-features"), Value::int(io_uring_feats as i64));
            m = m.map_assoc(Value::keyword("mpk"), Value::bool(mpk));
            m
        }
        "ec.trace/reset!" => {
            crate::runtime::flight_recorder::reset();
            Value::bool(true)
        }
        "ec.trace/snapshot" => {
            let limit = args.first().and_then(|v| v.as_int()).unwrap_or(64).clamp(1, 4096) as usize;
            let evs = crate::runtime::flight_recorder::snapshot(limit);
            let mut out = Vec::with_capacity(evs.len());
            for ev in evs {
                let mut m = Value::empty_map();
                m = m.map_assoc(Value::keyword("ts-ns"), Value::int(ev.ts_ns as i64));
                m = m.map_assoc(Value::keyword("subject"), Value::int(ev.subject_id as i64));
                m = m.map_assoc(Value::keyword("kind"), Value::keyword(crate::runtime::flight_recorder::event_kind_name(ev.kind)));
                m = m.map_assoc(Value::keyword("detail"), Value::int(ev.detail as i64));
                out.push(m);
            }
            Value::vec(out)
        }
        "ec.system.process/sleep" => {
            if args[0].as_atom().map(|a| atom_name(a) == "infinity").unwrap_or(false) {
                loop {
                    std::thread::sleep(Duration::from_secs(3600));
                }
            }
            let ms = args[0].as_int().unwrap_or(0).max(0) as u64;
            if ms > 0 {
                std::thread::sleep(Duration::from_millis(ms));
            }
            Value::keyword("ok")
        }
        "ec.system.process/register" => {
            let name = args[0].as_atom().unwrap_or_else(|| intern_atom(&value_to_string_loose(&args[0])));
            let pid = args[1].as_pid().unwrap_or(self_pid);
            Value::bool(procs().register_in_realm(realm_id, name, pid))
        }
        "ec.system.process/whereis" => {
            let name = args[0].as_atom().unwrap_or_else(|| intern_atom(&value_to_string_loose(&args[0])));
            match procs().whereis_in_realm(realm_id, name) {
                Some(p) => Value::pid(p),
                None => Value::nil(),
            }
        }
        "ec.system.process/alive?" => {
            let alive = args[0].as_pid().map(|p| procs().is_alive(p)).unwrap_or(false);
            Value::bool(alive)
        }
        "ec.system.process/monitor" => {
            let target = args[0].as_pid().or_else(|| args[0].as_atom().and_then(|a| procs().whereis_in_realm(realm_id, a))).unwrap_or(0);
            Value::reference(procs().monitor(self_pid, target))
        }
        "ec.system.process/demonitor" => {
            if let Some(r) = args[0].as_ref_id() {
                procs().demonitor(r);
            }
            Value::bool(true)
        }
        "ec.system.process/exit" => {
            if let Some(pid) = args[0].as_pid() {
                let reason = args.get(1).cloned().unwrap_or_else(|| Value::keyword("normal"));
                let is_kill = reason.as_atom().map(atom_name).as_deref() == Some("kill");
                if !is_kill {
                    if let Some(mb) = procs().mailbox(pid) {
                        if mb.trap_exit.load(Ordering::Acquire) {
                            let msg = Value::tuple(vec![
                                Value::keyword("EXIT"),
                                Value::pid(self_pid),
                                reason,
                            ]);
                            procs().send(&Value::pid(pid), msg);
                            return Ok(Some(Value::bool(true)));
                        }
                    }
                }
                procs().finish_pid(pid, reason);
            }
            Value::bool(true)
        }
        "ec.system.process/link" => {
            let ok = args.first().and_then(|v| v.as_pid()).map(|t| procs().link(self_pid, t)).unwrap_or(false);
            Value::bool(ok)
        }
        "ec.system.process/unlink" => {
            if let Some(t) = args.first().and_then(|v| v.as_pid()) {
                procs().unlink(self_pid, t);
            }
            Value::bool(true)
        }
        "ec.system.process/trap-exit" => {
            let flag = args.first().map(|v| v.is_truthy()).unwrap_or(false);
            Value::bool(procs().set_trap_exit(self_pid, flag))
        }
        "ec.system.process/live-count" => Value::int(procs().live_count() as i64),
        "ec.system.process/reap-realm" => {
            let rid = args.first().and_then(|v| v.as_int()).unwrap_or(0) as u64;
            Value::int(procs().reap_realm(rid) as i64)
        }
        "ec.atom/dispose!" => {
            let ok = args.first().map(crate::value::atom_dispose).unwrap_or(false);
            Value::bool(ok)
        }
        "ec.atom/live-count" => Value::int(crate::value::atom_live_count() as i64),
        "ec.system.process/pdict-get" if args.is_empty() => {
            let mb = procs().mailbox(self_pid).ok_or("unknown process")?;
            let rows: Vec<_> = mb.pdict.lock().unwrap().iter()
                .map(|(k,v)| Value::tuple(vec![k.clone(),v.clone()])).collect();
            Value::list_from_slice(&rows)
        }
        "ec.system.process/pdict-get" => {
            if let Some(mb) = procs().mailbox(self_pid) {
                mb.pdict
                    .lock()
                    .unwrap()
                    .get(&args[0])
                    .cloned()
                    .unwrap_or_else(|| args.get(1).cloned().unwrap_or_else(Value::nil))
            } else {
                Value::nil()
            }
        }
        "ec.system.process/pdict-put" => {
            if let Some(mb) = procs().mailbox(self_pid) {
                mb
                    .pdict
                    .lock()
                    .unwrap()
                    .insert(args[0].clone(), args[1].clone())
                    .unwrap_or_else(Value::nil)
            } else {
                Value::nil()
            }
        }
        "ec.system.process/pdict-delete" => {
            if let Some(mb) = procs().mailbox(self_pid) {
                mb
                    .pdict
                    .lock()
                    .unwrap()
                    .remove(&args[0])
                    .unwrap_or_else(Value::nil)
            } else {
                Value::nil()
            }
        }
        "ec.system.process/port-open" => {
            let exe = value_to_string_loose(&args[0]);
            let mut pargs = Vec::new();
            if let Some(av) = args.get(1) {
                if let Some(h) = av.as_heap() {
                    if let HeapPayload::Vec(xs) = &h.payload {
                        pargs = xs.iter().map(value_to_string_loose).collect();
                    }
                }
            }
            let packet = parse_packet_mode(args.get(2));
            let pid = procs().open_port(self_pid, &exe, &pargs, packet)?;
            Value::port(pid)
        }
        "ec.system.process/port-send" => {
            let id = args[0].as_port().ok_or("ec.system.process/port-send expects port")?;
            procs().port_command(id, &value_bytes(&args[1]))?;
            Value::bool(true)
        }

        // ── ec.realm/* (native isolated multi-tenant realm registry) ─
        "ec.realm/create" => {
            let spec = args[0].clone();
            let id = value_to_string_loose(&spec.map_get(&Value::keyword("id")));
            if id.is_empty() {
                return Err("ec.realm/create requires :id".into());
            }
            let mut hub = realm_hub().write().unwrap();
            let entry = hub.entry(id.clone()).or_insert_with(|| RealmEntry {
                spec: spec.clone(),
                services: HashMap::new(),
            });
            entry.spec = spec;
            realm_to_value(&id, entry)
        }
        "ec.realm/get" => {
            let id = value_to_string_loose(&args[0]);
            let hub = realm_hub().read().unwrap();
            match hub.get(&id) {
                Some(entry) => realm_to_value(&id, entry),
                None => Value::nil(),
            }
        }
        "ec.realm/list" => {
            let hub = realm_hub().read().unwrap();
            let items: Vec<Value> = hub
                .iter()
                .map(|(id, entry)| realm_to_value(id, entry))
                .collect();
            Value::vec(items)
        }
        "ec.realm/put-service!" => {
            let id = value_to_string_loose(&args[0]);
            let slot = value_to_string_loose(&args[1]);
            let val = args[2].clone();
            let mut hub = realm_hub().write().unwrap();
            let entry = hub.entry(id.clone()).or_insert_with(|| RealmEntry {
                spec: Value::empty_map(),
                services: HashMap::new(),
            });
            entry.services.insert(slot, val.clone());
            val
        }
        "ec.realm/get-service" => {
            let id = value_to_string_loose(&args[0]);
            let slot = value_to_string_loose(&args[1]);
            let hub = realm_hub().read().unwrap();
            hub.get(&id)
                .and_then(|e| e.services.get(&slot))
                .cloned()
                .unwrap_or_else(Value::nil)
        }
        "ec.realm/del-service!" => {
            let id = value_to_string_loose(&args[0]);
            let slot = value_to_string_loose(&args[1]);
            let mut hub = realm_hub().write().unwrap();
            if let Some(entry) = hub.get_mut(&id) {
                entry.services.remove(&slot);
            }
            Value::keyword("ok")
        }
        "ec.realm/drain!" => {
            let id = value_to_string_loose(&args[0]);
            let removed = realm_hub().write().unwrap().remove(&id);
            match removed {
                Some(entry) => Value::vec(entry.services.into_values().collect()),
                None => Value::vec(Vec::new()),
            }
        }

        "ec.system.process/port-close" => {
            if let Some(id) = args[0].as_port() {
                procs().port_close(id);
            }
            Value::bool(true)
        }

        // ── ec.io.net/* ─────────────────────────────────────────────────
        "ec.io.net/listen-unix" => {
            let path = value_to_string_loose(&args[0]);
            let packet = parse_packet_mode(args.get(1));
            net_listen_unix(&path, packet, self_pid)
        }
        "ec.io.net/listen-tcp" => {
            let host = value_to_string_loose(&args[0]);
            let port = args[1].as_int().unwrap_or(0) as u16;
            let packet = parse_packet_mode(args.get(2));
            net_listen_tcp(&host, port, packet, self_pid)
        }
        "ec.io.net/accept" => {
            let id = args[0].as_socket().ok_or("ec.io.net/accept expects socket")?;
            net_accept(id, self_pid)
        }
        "ec.io.net/connect-unix" => {
            let path = value_to_string_loose(&args[0]);
            let packet = parse_packet_mode(args.get(1));
            net_connect_unix(&path, packet, self_pid)
        }
        "ec.io/read-line" => {
            // Rust (unlike C stdio) does not flush stdout before reading stdin,
            // so a prompt written with `print` would stay invisible until the
            // next newline. Flush first, like C's line-buffered stdin/stdout pair.
            let _ = std::io::stdout().flush();
            let mut line = String::new();
            match std::io::stdin().read_line(&mut line) {
                Ok(0) => Value::keyword("eof"),
                Ok(_) => Value::string(&line),
                Err(_) => Value::keyword("eof"),
            }
        }
        "ec.io.net/connect-tcp" => {
            let host = value_to_string_loose(&args[0]);
            let port = args[1].as_int().unwrap_or(0) as u16;
            let packet = parse_packet_mode(args.get(2));
            let timeout = args.get(3).and_then(|v| v.as_int()).map(|n| n.max(0) as u64);
            net_connect_tcp(&host, port, packet, self_pid, timeout)
        }
        "ec.io.net/send" => {
            let id = args[0].as_socket().ok_or("ec.io.net/send expects socket")?;
            net_send(id, &value_bytes(&args[1]))
        }
        "ec.io.net/recv" => {
            let id = args[0].as_socket().ok_or("ec.io.net/recv expects socket")?;
            let req_len = args.get(1).and_then(|v| v.as_int()).unwrap_or(0).max(0) as usize;
            let timeout = args.get(2).and_then(|v| v.as_int()).map(|n| n.max(0) as u64);
            net_recv(id, req_len, timeout)
        }
        "ec.io.net/unrecv" => {
            let id = args[0].as_socket().ok_or("ec.io.net/unrecv expects socket")?;
            net_unrecv(id, &value_bytes(&args[1]))
        }
        "ec.io.net/port" => {
            let id = args[0].as_socket().ok_or("ec.io.net/port expects socket")?;
            net_port(id)
        }
        "ec.io.net/peername" => {
            let id = args[0].as_socket().ok_or("ec.io.net/peername expects socket")?;
            net_peername(id)
        }
        "ec.io.net/sockname" => {
            let id = args[0].as_socket().ok_or("ec.io.net/sockname expects socket")?;
            net_sockname(id)
        }
        "ec.io.net/getsockopt-raw" => {
            let level = args[1].as_int().unwrap_or(0) as i32;
            let optname = args[2].as_int().unwrap_or(0) as i32;
            let buflen = args[3].as_int().unwrap_or(0).max(0) as usize;
            match (args[0].as_socket(), args[0].as_int()) {
                (Some(id), _) => net_getsockopt_raw(id, level, optname, buflen),
                (None, Some(fd)) if fd >= 0 && fd <= i32::MAX as i64 => {
                    getsockopt_fd_raw(fd as std::ffi::c_int, level, optname, buflen)
                }
                _ => return Err("ec.io.net/getsockopt-raw expects socket or fd".into()),
            }
        }
        "ec.io.net/setopts-active-once" => {
            let id = args[0].as_socket().ok_or("ec.io.net/setopts-active-once expects socket")?;
            let is_ssl = args.get(1).map(|v| v.is_truthy()).unwrap_or(false);
            net_setopts_active_once(id, is_ssl)
        }
        "ec.tls/handshake" => {
            let id = args[0].as_socket().ok_or("ec.tls/handshake expects socket")?;
            let cert = value_to_string_loose(&args[1]);
            let key = value_to_string_loose(&args[2]);
            let timeout = args.get(3).and_then(|v| v.as_int()).map(|n| n.max(0) as u64);
            net_ssl_handshake(id, &cert, &key, timeout, self_pid)
        }
        "ec.io.net/close" => {
            if let Some(id) = args[0].as_socket() {
                net_close(id)
            } else {
                Value::keyword("ok")
            }
        }
        "ec.io.net/controlling-process" => {
            if let (Some(id), Some(pid)) = (args[0].as_socket(), args[1].as_pid()) {
                if let Some(h) = procs().get_socket(id) {
                    h.owner_pid.store(pid, Ordering::Release);
                }
            }
            Value::keyword("ok")
        }

        _ => return Ok(None),
    };
    Ok(Some(res))
}

fn expand_path_native(p: &str, base: Option<&str>) -> String {
    let mut path = if let Some(rest) = p.strip_prefix("~/") {
        let home = std::env::var("HOME").unwrap_or_else(|_| "/".into());
        PathBuf::from(home).join(rest)
    } else if p == "~" {
        PathBuf::from(std::env::var("HOME").unwrap_or_else(|_| "/".into()))
    } else {
        let pb = PathBuf::from(p);
        if pb.is_absolute() {
            pb
        } else {
            let cwd = match base {
                Some(b) => PathBuf::from(expand_path_native(b, None)),
                None => std::env::current_dir().unwrap_or_else(|_| PathBuf::from("/")),
            };
            cwd.join(pb)
        }
    };
    // Lexical normalization (resolves `.` and `..` without failing on nonexistent paths)
    let mut comps: Vec<std::ffi::OsString> = Vec::new();
    let is_abs = path.is_absolute();
    for c in path.components() {
        use std::path::Component;
        match c {
            Component::RootDir => {}
            Component::CurDir => {}
            Component::ParentDir => {
                comps.pop();
            }
            Component::Normal(seg) => comps.push(seg.to_os_string()),
            Component::Prefix(pr) => comps.push(pr.as_os_str().to_os_string()),
        }
    }
    path = if is_abs { PathBuf::from("/") } else { PathBuf::new() };
    for seg in comps {
        path.push(seg);
    }
    let s = path.to_string_lossy().into_owned();
    if s.is_empty() { "/".into() } else { s }
}


fn magnitude_le(n: &crate::numeric::BigInt) -> Vec<u8> {
    let mut bytes: Vec<u8> = n.limbs.iter().flat_map(|word| word.to_le_bytes()).collect();
    if bytes.is_empty() {
        bytes.push(0);
    }
    while bytes.len() > 1 && bytes.last() == Some(&0) {
        bytes.pop();
    }
    bytes
}

fn integer_from_le(bytes: &[u8], negative: bool) -> Value {
    let mut limbs: Vec<u32> = bytes.chunks(4).map(|chunk| {
        let mut word = [0; 4];
        word[..chunk.len()].copy_from_slice(chunk);
        u32::from_le_bytes(word)
    }).collect();
    while limbs.last() == Some(&0) {
        limbs.pop();
    }
    Value::bigint(crate::numeric::BigInt { neg: negative && !limbs.is_empty(), limbs })
}

fn etf_encode_term(v: &Value, out: &mut Vec<u8>) {
    if v.is_nil() {
        out.push(119); // SMALL_ATOM_UTF8_EXT
        out.push(3);
        out.extend_from_slice(b"nil");
        return;
    }
    if let Some(b) = v.as_bool() {
        let s = if b { b"true".as_slice() } else { b"false".as_slice() };
        out.push(119);
        out.push(s.len() as u8);
        out.extend_from_slice(s);
        return;
    }
    if let Some(n) = v.as_int() {
        if (0..=255).contains(&n) {
            out.push(97); // SMALL_INTEGER_EXT
            out.push(n as u8);
        } else if n >= i32::MIN as i64 && n <= i32::MAX as i64 {
            out.push(98); // INTEGER_EXT
            out.extend_from_slice(&(n as i32).to_be_bytes());
        } else {
            out.push(110); // SMALL_BIG_EXT
            let (sign, mag): (u8, u64) = if n < 0 {
                (1, n.unsigned_abs())
            } else {
                (0, n as u64)
            };
            let mut bytes = mag.to_le_bytes().to_vec();
            while bytes.len() > 1 && *bytes.last().unwrap() == 0 {
                bytes.pop();
            }
            out.push(bytes.len() as u8);
            out.push(sign);
            out.extend_from_slice(&bytes);
        }
        return;
    }
    if let Some(n) = v.as_bigint() {
        if let Some(small) = n.to_i64() {
            return etf_encode_term(&Value::int(small), out);
        }
        let bytes = magnitude_le(&n);
        if let Ok(len) = u8::try_from(bytes.len()) {
            out.extend_from_slice(&[110, len]);
        } else {
            out.push(111);
            out.extend_from_slice(&(bytes.len() as u32).to_be_bytes());
        }
        out.push(u8::from(n.neg));
        out.extend_from_slice(&bytes);
        return;
    }
    if let Some(f) = v.as_float() {
        out.push(70); // NEW_FLOAT_EXT
        out.extend_from_slice(&f.to_be_bytes());
        return;
    }
    if let Some(a) = v.as_atom() {
        let name = crate::value::atom_name(a);
        let b = name.as_bytes();
        if b.len() <= 255 {
            out.push(119); // SMALL_ATOM_UTF8_EXT
            out.push(b.len() as u8);
        } else {
            out.push(118); // ATOM_UTF8_EXT
            out.extend_from_slice(&(b.len() as u16).to_be_bytes());
        }
        out.extend_from_slice(b);
        return;
    }
    if let Some(s) = v.as_symbol() {
        let name = crate::value::atom_name(s);
        out.push(116); // MAP_EXT (2 entries)
        out.extend_from_slice(&2u32.to_be_bytes());
        etf_encode_term(&Value::keyword("__struct__"), out);
        etf_encode_term(&Value::keyword("Elixir.BeamLisp.Symbol"), out);
        etf_encode_term(&Value::keyword("name"), out);
        etf_encode_term(&Value::string(&name), out);
        return;
    }
    if v.is_empty_list() {
        out.push(106); // NIL_EXT
        return;
    }
    if let Some(s) = v.as_str_owned() {
        let b = s.as_bytes();
        out.push(109); // BINARY_EXT
        out.extend_from_slice(&(b.len() as u32).to_be_bytes());
        out.extend_from_slice(b);
        return;
    }
    if let Some(h) = v.as_heap() {
        match &h.payload {
            HeapPayload::Bytes { buf, start, len } => {
                let slice = &buf[*start as usize..(*start + *len) as usize];
                out.push(109); // BINARY_EXT
                out.extend_from_slice(&(slice.len() as u32).to_be_bytes());
                out.extend_from_slice(slice);
                return;
            }
            HeapPayload::Tuple(xs) => {
                if xs.len() <= 255 {
                    out.push(104); // SMALL_TUPLE_EXT
                    out.push(xs.len() as u8);
                } else {
                    out.push(105); // LARGE_TUPLE_EXT
                    out.extend_from_slice(&(xs.len() as u32).to_be_bytes());
                }
                for x in xs {
                    etf_encode_term(x, out);
                }
                return;
            }
            HeapPayload::Vec(xs) => {
                // Standard BeamLisp vector struct: %{__struct__: Elixir.BeamLisp.Vector, items: {e1, ...}}
                out.push(116); // MAP_EXT
                out.extend_from_slice(&2u32.to_be_bytes());
                etf_encode_term(&Value::keyword("__struct__"), out);
                etf_encode_term(&Value::keyword("Elixir.BeamLisp.Vector"), out);
                etf_encode_term(&Value::keyword("items"), out);
                if xs.len() <= 255 {
                    out.push(104);
                    out.push(xs.len() as u8);
                } else {
                    out.push(105);
                    out.extend_from_slice(&(xs.len() as u32).to_be_bytes());
                }
                for x in xs {
                    etf_encode_term(x, out);
                }
                return;
            }
            HeapPayload::Set(n) => {
                let mut ps = Vec::with_capacity(n.count);
                n.collect_entries(&mut ps);
                out.push(116); // MAP_EXT
                out.extend_from_slice(&2u32.to_be_bytes());
                etf_encode_term(&Value::keyword("__struct__"), out);
                etf_encode_term(&Value::keyword("Elixir.MapSet"), out);
                etf_encode_term(&Value::keyword("map"), out);
                out.push(116);
                out.extend_from_slice(&(ps.len() as u32).to_be_bytes());
                for (_, x) in &ps {
                    etf_encode_term(x, out);
                    out.push(106); // []
                }
                return;
            }
            HeapPayload::Cons(_, _) => {
                let mut items = Vec::new();
                let mut cur = v.clone();
                while let Some(ch) = cur.as_heap() {
                    if let HeapPayload::Cons(hd, tl) = &ch.payload {
                        items.push(hd.clone());
                        cur = tl.clone();
                        continue;
                    }
                    break;
                }
                out.push(108); // LIST_EXT
                out.extend_from_slice(&(items.len() as u32).to_be_bytes());
                for it in &items {
                    etf_encode_term(it, out);
                }
                etf_encode_term(&cur, out);
                return;
            }
            HeapPayload::ChampMap(_) | HeapPayload::ShapeMap { .. } => {
                let entries = v.map_entries();
                out.push(116); // MAP_EXT
                out.extend_from_slice(&(entries.len() as u32).to_be_bytes());
                for (k, val) in &entries {
                    etf_encode_term(k, out);
                    etf_encode_term(val, out);
                }
                return;
            }
            HeapPayload::SortedMap { entries, .. } => {
                out.push(116); // MAP_EXT
                out.extend_from_slice(&(entries.len() as u32).to_be_bytes());
                for (k, val) in entries {
                    etf_encode_term(k, out);
                    etf_encode_term(val, out);
                }
                return;
            }
            HeapPayload::SortedSet { elems, .. } => {
                out.push(116); // MAP_EXT
                out.extend_from_slice(&2u32.to_be_bytes());
                etf_encode_term(&Value::keyword("__struct__"), out);
                etf_encode_term(&Value::keyword("Elixir.MapSet"), out);
                etf_encode_term(&Value::keyword("map"), out);
                out.push(116);
                out.extend_from_slice(&(elems.len() as u32).to_be_bytes());
                for x in elems {
                    etf_encode_term(x, out);
                    out.push(106); // []
                }
                return;
            }
            // Metadata is not data: a record's type travels only when the
            // caller tags it first (`datom.codec.value` does, in Enchant).
            HeapPayload::WithMeta(inner, _meta) => {
                etf_encode_term(inner, out);
                return;
            }
            _ => {}
        }
    }
    let fallback = format!("{}", v);
    let b = fallback.as_bytes();
    out.push(109);
    out.extend_from_slice(&(b.len() as u32).to_be_bytes());
    out.extend_from_slice(b);
}

pub(crate) fn etf_decode_term(data: &[u8], pos: &mut usize) -> Result<Value, String> {
    decode_term_inner(data, pos, None, 0, &mut 0)
}

// Offline Datom reads must bound allocations before constructing collections.
// Ordinary term decoding retains its existing wire format and compression.
fn decode_term_inner(data: &[u8], pos: &mut usize, records: Option<&Value>,
                     depth: usize, remaining: &mut usize) -> Result<Value, String> {
    if *pos >= data.len() {
        return Err("etf: unexpected EOF".into());
    }
    if records.is_some() {
        if depth > 64 || *remaining == 0 { return Err("persisted data budget exceeded".into()); }
        *remaining -= 1;
    }
    let tag = data[*pos];
    *pos += 1;
    match tag {
        97 => {
            // SMALL_INTEGER_EXT
            if *pos >= data.len() { return Err("etf: truncated u8".into()); }
            let b = data[*pos];
            *pos += 1;
            Ok(Value::int(b as i64))
        }
        98 => {
            // INTEGER_EXT
            if *pos + 4 > data.len() { return Err("etf: truncated i32".into()); }
            let n = i32::from_be_bytes(data[*pos..*pos + 4].try_into().unwrap());
            *pos += 4;
            Ok(Value::int(n as i64))
        }
        70 => {
            // NEW_FLOAT_EXT
            if *pos + 8 > data.len() { return Err("etf: truncated f64".into()); }
            let f = f64::from_be_bytes(data[*pos..*pos + 8].try_into().unwrap());
            *pos += 8;
            Ok(Value::float(f))
        }
        110 | 111 => {
            // SMALL_BIG_EXT / LARGE_BIG_EXT
            let nbytes = if tag == 110 {
                if *pos >= data.len() { return Err("etf: truncated small_big".into()); }
                let n = data[*pos] as usize;
                *pos += 1;
                n
            } else {
                if *pos + 4 > data.len() { return Err("etf: truncated large_big".into()); }
                let n = u32::from_be_bytes(data[*pos..*pos + 4].try_into().unwrap()) as usize;
                *pos += 4;
                n
            };
            if data.len() - *pos <= nbytes { return Err("etf: truncated big body".into()); }
            let sign = data[*pos];
            if sign > 1 { return Err("etf: invalid integer sign".into()); }
            *pos += 1;
            let bytes = &data[*pos..*pos + nbytes];
            *pos += nbytes;
            Ok(integer_from_le(bytes, sign == 1))
        }
        100 | 115 | 118 | 119 => {
            // ATOM_EXT / SMALL_ATOM_EXT / ATOM_UTF8_EXT / SMALL_ATOM_UTF8_EXT
            let len = if tag == 115 || tag == 119 {
                if *pos >= data.len() { return Err("etf: truncated small atom".into()); }
                let n = data[*pos] as usize;
                *pos += 1;
                n
            } else {
                if *pos + 2 > data.len() { return Err("etf: truncated atom".into()); }
                let n = u16::from_be_bytes(data[*pos..*pos + 2].try_into().unwrap()) as usize;
                *pos += 2;
                n
            };
            if *pos + len > data.len() { return Err("etf: truncated atom body".into()); }
            let name = String::from_utf8_lossy(&data[*pos..*pos + len]).into_owned();
            *pos += len;
            match name.as_str() {
                "nil" => Ok(Value::nil()),
                "true" => Ok(Value::bool(true)),
                "false" => Ok(Value::bool(false)),
                _ => Ok(Value::keyword(&name)),
            }
        }
        109 => {
            // BINARY_EXT
            if *pos + 4 > data.len() { return Err("etf: truncated binary len".into()); }
            let len = u32::from_be_bytes(data[*pos..*pos + 4].try_into().unwrap()) as usize;
            *pos += 4;
            if *pos + len > data.len() { return Err("etf: truncated binary body".into()); }
            let slice = &data[*pos..*pos + len];
            *pos += len;
            match std::str::from_utf8(slice) {
                Ok(s) => Ok(Value::string(s)),
                Err(_) => Ok(Value::bytes(slice)),
            }
        }
        106 => Ok(Value::empty_list()), // NIL_EXT
        107 => {
            // STRING_EXT (list of u8 ints)
            if *pos + 2 > data.len() { return Err("etf: truncated string_ext".into()); }
            let len = u16::from_be_bytes(data[*pos..*pos + 2].try_into().unwrap()) as usize;
            *pos += 2;
            if *pos + len > data.len() { return Err("etf: truncated string_ext body".into()); }
            if records.is_some() {
                *remaining = remaining.checked_sub(len).ok_or("persisted string too long")?;
            }
            let items: Vec<Value> = data[*pos..*pos + len].iter().map(|&b| Value::int(b as i64)).collect();
            *pos += len;
            Ok(Value::list_from_slice(&items))
        }
        108 => {
            // LIST_EXT
            if *pos + 4 > data.len() { return Err("etf: truncated list len".into()); }
            let len = u32::from_be_bytes(data[*pos..*pos + 4].try_into().unwrap()) as usize;
            *pos += 4;
            if records.is_some() && len >= *remaining { return Err("persisted list too long".into()); }
            let mut items = Vec::with_capacity(len);
            for _ in 0..len {
                items.push(decode_term_inner(data, pos, records, depth + 1, remaining)?);
            }
            let tail = decode_term_inner(data, pos, records, depth + 1, remaining)?;
            let mut acc = tail;
            for item in items.into_iter().rev() {
                acc = Value::cons(item, acc);
            }
            Ok(acc)
        }
        104 | 105 => {
            // SMALL_TUPLE_EXT / LARGE_TUPLE_EXT
            let arity = if tag == 104 {
                if *pos >= data.len() { return Err("etf: truncated tuple arity".into()); }
                let n = data[*pos] as usize;
                *pos += 1;
                n
            } else {
                if *pos + 4 > data.len() { return Err("etf: truncated large tuple arity".into()); }
                let n = u32::from_be_bytes(data[*pos..*pos + 4].try_into().unwrap()) as usize;
                *pos += 4;
                n
            };
            if records.is_some() && arity > *remaining { return Err("persisted tuple too long".into()); }
            let mut items = Vec::with_capacity(arity);
            for _ in 0..arity {
                items.push(decode_term_inner(data, pos, records, depth + 1, remaining)?);
            }
            Ok(Value::tuple(items))
        }
        116 => {
            // MAP_EXT
            if *pos + 4 > data.len() { return Err("etf: truncated map arity".into()); }
            let arity = u32::from_be_bytes(data[*pos..*pos + 4].try_into().unwrap()) as usize;
            *pos += 4;
            let mut m = Value::empty_map();
            for _ in 0..arity {
                let k = decode_term_inner(data, pos, records, depth + 1, remaining)?;
                let v = decode_term_inner(data, pos, records, depth + 1, remaining)?;
                m = m.map_assoc(k, v);
            }
            if records.is_some() && m.map_len() != arity { return Err("duplicate persisted key".into()); }
            // Reconstruct native BeamLisp structs transparently!
            let st = m.map_get(&Value::keyword("__struct__"));
            if let Some(a) = st.as_atom() {
                match crate::value::atom_name(a).as_str() {
                    "Elixir.BeamLisp.Vector" => {
                        let items = m.map_get(&Value::keyword("items"));
                        if let Some(h) = items.as_heap() {
                            if let HeapPayload::Tuple(xs) = &h.payload {
                                return Ok(Value::vec(xs.to_vec()));
                            }
                        }
                    }
                    "Elixir.MapSet" | "Elixir.BeamLisp.Set" => {
                        let inner = m.map_get(&Value::keyword("map"));
                        let ks: Vec<Value> = inner.map_entries().into_iter().map(|(k, _)| k).collect();
                        return Ok(Value::set(ks));
                    }
                    "Elixir.BeamLisp.Symbol" => {
                        let nm = value_to_string_loose(&m.map_get(&Value::keyword("name")));
                        return Ok(Value::symbol(&nm));
                    }
                    _ => {}
                }
            }
            if let Some(table) = records {
                let key = Value::keyword("__struct__");
                if m.map_contains_key(&key) {
                    let fields = table.map_get(&st).map_get(&Value::keyword("fields"));
                    if !fields.is_set_like() || m.map_entries().iter().any(|(k, _)| k != &key && !fields.set_contains(k)) {
                        return Err("undeclared persisted record".into());
                    }
                }
            }
            Ok(m)
        }
        80 if records.is_none() => {
            // COMPRESSED_TERM: 4B BE uncompressed size + zlib stream
            if *pos + 4 > data.len() {
                return Err("etf: truncated compressed header".into());
            }
            *pos += 4;
            let uncomp = crate::zlib_ec::zlib_uncompress(&data[*pos..])?;
            *pos = data.len();
            let mut sub_pos = 0usize;
            etf_decode_term(&uncomp, &mut sub_pos)
        }
        other => Err(format!("etf: unsupported tag {}", other)),
    }
}

pub(crate) fn etf_decode_bytes(raw: &[u8]) -> Result<Value, String> {
    if raw.first() == Some(&131u8) {
        let mut pos = 1usize;
        etf_decode_term(raw, &mut pos)
    } else {
        Err(format!("etf_decode_bytes: invalid ETF header (len={})", raw.len()))
    }
}

#[cfg(test)]
mod host_perf_tests {
    use super::*;

    #[test]
    fn json_cursor_preserves_multibyte_strings_and_escape_boundaries() {
        let value = "éل日本😶e\u{301}\"\n\\".repeat(4096);
        let encoded = json_encode(&Value::string(&value)).unwrap();
        assert_eq!(json_decode(&encoded).unwrap().as_str_owned(), Some(value));
        let escaped = r#""λ\uD83D\uDE00\t京""#;
        assert_eq!(json_decode(escaped).unwrap().as_str_owned().unwrap(), "λ😀\t京");
        // A malformed escape can leave the byte cursor inside a scalar.
        assert_eq!(json_decode(r#""\é""#).unwrap_err(), "invalid UTF-8 in JSON string");
        assert!(json_decode("\"λ").is_err());
    }

    #[test]
    fn stat_to_map_uses_cached_shape_and_preserves_all_fields() {
        let meta = fs::metadata(".").expect("stat cwd");
        let m = stat_to_map(&meta);
        assert_eq!(m.map_get(&Value::keyword("type")), Value::keyword("directory"));
        assert_eq!(m.map_get(&Value::keyword("size")).as_int(), Some(meta.len() as i64));
        assert_eq!(m.map_get(&Value::keyword("mode")).as_int(), Some(meta.mode() as i64));
        assert_eq!(m.map_get(&Value::keyword("mtime")).as_int(), Some(meta.mtime()));
        assert_eq!(m.map_get(&Value::keyword("ctime")).as_int(), Some(meta.ctime()));
        assert_eq!(m.map_get(&Value::keyword("uid")).as_int(), Some(meta.uid() as i64));
        assert_eq!(m.map_get(&Value::keyword("gid")).as_int(), Some(meta.gid() as i64));
        assert_eq!(m.map_len(), 7);
    }

    #[test]
    fn byte_access_respects_subviews_fallbacks_and_clamped_ranges() {
        let mut rt = crate::macro_eval::EvalRuntime::new(true);
        let view = Value::bytes_arc(std::sync::Arc::from(&b"xabcdefy"[..]), 1, 6);
        let list = Value::vec(b"abcdef".iter().map(|b| Value::int(*b as i64)).collect());
        for input in [view, Value::string("abcdef"), list] {
            let mut call = |name: &str, args: &[Value]| dispatch_ec_native(name, args, &mut rt).unwrap().unwrap();
            assert_eq!(call("ec.data.bytes/at", &[input.clone(), Value::int(1)]).as_int(), Some(98));
            let mut part = |start, len| {
                value_bytes(&call("ec.data.bytes/part", &[input.clone(), Value::int(start), Value::int(len)]))
            };
            assert_eq!(part(4, -3), b"bcd");
            assert_eq!(part(2, i64::MAX), b"cdef");
            assert!(part(-1, i64::MIN).is_empty());
            assert!(dispatch_ec_native("ec.data.bytes/at", &[input, Value::int(6)], &mut rt).is_err());
        }
    }

    #[test]
    fn write_value_bytes_handles_short_str_heap_str_and_raw_bytes() {
        let mut out = Vec::new();
        write_value_bytes(&Value::string("hi"), &mut out).unwrap();
        write_value_bytes(&Value::string(" world from heap"), &mut out).unwrap();
        write_value_bytes(&Value::bytes(b"\xff\x00!"), &mut out).unwrap();
        assert_eq!(out, b"hi world from heap\xff\x00!");
    }

    #[test]
    fn write_iolist_bytes_flattens_nested_vecs_cons_and_leaves() {
        let mut out = Vec::new();
        // Flat leaf fast paths
        write_iolist_bytes(&Value::string("ok"), &mut out).unwrap();
        write_iolist_bytes(&Value::int(b':' as i64), &mut out).unwrap();
        write_iolist_bytes(&Value::string(" heap "), &mut out).unwrap();
        write_iolist_bytes(&Value::bytes(b"\xfe\xff"), &mut out).unwrap();
        // Nested Vec + Cons + Nil + ShortStr + HeapStr + Int
        let nested = Value::vec(vec![
            Value::nil(),
            Value::string("["),
            Value::list_from_slice(&[
                Value::string("a"),
                Value::string(", "),
                Value::string("longer"),
            ]),
            Value::int(b']' as i64),
            Value::empty_list(),
        ]);
        assert_eq!(iolist_byte_len_hint(&nested), 11);
        write_iolist_bytes(&nested, &mut out).unwrap();
        assert_eq!(out, b"ok: heap \xfe\xff[a, longer]");
    }

    #[test]
    fn datetime_from_unix_uses_cached_shape_and_roundtrips() {
        // 2024-02-29 12:34:56 UTC (leap day)
        let ts = 1709210096i64;
        let dt = datetime_map_from_unix(ts, "second");
        assert_eq!(dt.map_len(), 9);
        assert_eq!(dt.map_get(&Value::keyword("__type")), Value::keyword("datetime"));
        assert_eq!(dt.map_get(&Value::keyword("year")).as_int(), Some(2024));
        assert_eq!(dt.map_get(&Value::keyword("month")).as_int(), Some(2));
        assert_eq!(dt.map_get(&Value::keyword("day")).as_int(), Some(29));
        assert_eq!(dt.map_get(&Value::keyword("hour")).as_int(), Some(12));
        assert_eq!(dt.map_get(&Value::keyword("minute")).as_int(), Some(34));
        assert_eq!(dt.map_get(&Value::keyword("second")).as_int(), Some(56));
        assert_eq!(dt.map_get(&Value::keyword("microsecond")).as_int(), Some(0));
        assert_eq!(dt.map_get(&Value::keyword("unix_s")).as_int(), Some(ts));
        assert_eq!(datetime_to_unix(&dt, "second"), ts);
        assert_eq!(strftime(&dt, "%Y-%m-%d %H:%M:%S %b %Z"), "2024-02-29 12:34:56 Feb UTC");
        let dt_single = datetime_map_from_unix(1709600000, "second"); // 2024-03-05
        assert_eq!(strftime(&dt_single, "%b %e"), "Mar  5");
    }

    #[test]
    fn strftime_builtin_rejects_non_map_input() {
        let mut rt = crate::macro_eval::EvalRuntime::new(true);
        let bad_tuple = Value::vec(vec![Value::keyword("ok"), datetime_map_from_unix(0, "second")]);
        let err = dispatch_ec_native("ec.core.time/strftime", &[bad_tuple, Value::string("%Y")], &mut rt)
            .expect_err("expected strftime to reject [:ok map] tuple");
        assert!(err.contains("expected a datetime map"), "unexpected err: {}", err);
    }
}

struct LsStatShapeCache {
    shape_id: ShapeId,
    kw_directory: Value,
    kw_symlink: Value,
    kw_regular: Value,
    kw_other: Value,
}

fn ls_stat_shape_cache() -> &'static LsStatShapeCache {
    static CACHE: OnceLock<LsStatShapeCache> = OnceLock::new();
    CACHE.get_or_init(|| {
        let keys = [
            intern_atom("name"),
            intern_atom("size"),
            intern_atom("type"),
            intern_atom("mode"),
            intern_atom("mtime"),
            intern_atom("ctime"),
            intern_atom("uid"),
            intern_atom("gid"),
            intern_atom("nlink"),
            intern_atom("blocks"),
            intern_atom("user"),
            intern_atom("group"),
            intern_atom("link-target"),
            intern_atom("broken-link"),
            intern_atom("link-is-dir"),
        ];
        LsStatShapeCache {
            shape_id: register_shape(&keys),
            kw_directory: Value::keyword("directory"),
            kw_symlink: Value::keyword("symlink"),
            kw_regular: Value::keyword("regular"),
            kw_other: Value::keyword("other"),
        }
    })
}

struct RawLsEntry {
    name: String,
    size: i64,
    ftype_idx: u8, // 0=dir, 1=symlink, 2=regular, 3=other
    mode: i64,
    mtime: i64,
    ctime: i64,
    uid: i64,
    gid: i64,
    nlink: i64,
    blocks: i64,
    link_target: Option<String>,
    broken_link: bool,
    link_is_dir: bool,
}

#[cfg(unix)]
fn resolve_uid_name_cached(uid: u32, cache: &mut std::collections::HashMap<u32, Value>) -> Value {
    if let Some(v) = cache.get(&uid) {
        return v.clone();
    }
    // BSD/macOS `struct passwd` includes `pw_change`, `pw_class`, and `pw_expire`
    // (larger than Linux's 7-field struct); include tail padding so `getpwuid_r`
    // never overflows `pwd` on any Unix target.
    #[allow(dead_code)]
    #[repr(C)]
    struct Passwd {
        pw_name: *mut std::ffi::c_char,
        pw_passwd: *mut std::ffi::c_char,
        pw_uid: u32,
        pw_gid: u32,
        pw_gecos: *mut std::ffi::c_char,
        pw_dir: *mut std::ffi::c_char,
        pw_shell: *mut std::ffi::c_char,
        _platform_tail: [usize; 8],
    }
    extern "C" {
        fn getpwuid_r(
            uid: u32,
            pwd: *mut Passwd,
            buf: *mut std::ffi::c_char,
            buflen: usize,
            result: *mut *mut Passwd,
        ) -> std::ffi::c_int;
    }
    let mut pwd = std::mem::MaybeUninit::<Passwd>::zeroed();
    let mut buf = [0u8; 1024];
    let mut res: *mut Passwd = std::ptr::null_mut();
    let name = unsafe {
        if getpwuid_r(
            uid,
            pwd.as_mut_ptr(),
            buf.as_mut_ptr() as *mut std::ffi::c_char,
            buf.len(),
            &mut res,
        ) == 0
            && !res.is_null()
            && !(*res).pw_name.is_null()
        {
            std::ffi::CStr::from_ptr((*res).pw_name)
                .to_string_lossy()
                .into_owned()
        } else {
            uid.to_string()
        }
    };
    let val = Value::string(&name);
    cache.insert(uid, val.clone());
    val
}

#[cfg(unix)]
fn resolve_gid_name_cached(gid: u32, cache: &mut std::collections::HashMap<u32, Value>) -> Value {
    if let Some(v) = cache.get(&gid) {
        return v.clone();
    }
    #[repr(C)]
    struct Group {
        gr_name: *mut std::ffi::c_char,
        gr_passwd: *mut std::ffi::c_char,
        gr_gid: u32,
        gr_mem: *mut *mut std::ffi::c_char,
    }
    extern "C" {
        fn getgrgid_r(
            gid: u32,
            grp: *mut Group,
            buf: *mut std::ffi::c_char,
            buflen: usize,
            result: *mut *mut Group,
        ) -> std::ffi::c_int;
    }
    let mut grp = std::mem::MaybeUninit::<Group>::zeroed();
    let mut buf = [0u8; 1024];
    let mut res: *mut Group = std::ptr::null_mut();
    let name = unsafe {
        if getgrgid_r(
            gid,
            grp.as_mut_ptr(),
            buf.as_mut_ptr() as *mut std::ffi::c_char,
            buf.len(),
            &mut res,
        ) == 0
            && !res.is_null()
            && !(*res).gr_name.is_null()
        {
            std::ffi::CStr::from_ptr((*res).gr_name)
                .to_string_lossy()
                .into_owned()
        } else {
            gid.to_string()
        }
    };
    let val = Value::string(&name);
    cache.insert(gid, val.clone());
    val
}

fn stat_single_ls_entry(
    base: &Path,
    name: String,
    follow: bool,
    read_links: bool,
    check_links: bool,
) -> Option<RawLsEntry> {
    let full = base.join(&name);
    let meta = if follow {
        fs::metadata(&full).ok()?
    } else {
        fs::symlink_metadata(&full).ok()?
    };
    let is_symlink = meta.file_type().is_symlink();
    let ftype_idx = if meta.is_dir() {
        0
    } else if is_symlink {
        1
    } else if meta.is_file() {
        2
    } else {
        3
    };
    let link_target = if is_symlink && read_links {
        fs::read_link(&full)
            .ok()
            .map(|t| t.to_string_lossy().into_owned())
    } else {
        None
    };
    let (broken_link, link_is_dir) = if is_symlink && check_links {
        match fs::metadata(&full) {
            Ok(tm) => (false, tm.is_dir()),
            Err(_) => (true, false),
        }
    } else {
        (false, false)
    };
    Some(RawLsEntry {
        name,
        size: meta.len() as i64,
        ftype_idx,
        mode: meta.mode() as i64,
        mtime: meta.mtime(),
        ctime: meta.ctime(),
        uid: meta.uid() as i64,
        gid: meta.gid() as i64,
        nlink: meta.nlink() as i64,
        blocks: meta.blocks() as i64,
        link_target,
        broken_link,
        link_is_dir,
    })
}

fn raw_ls_entry_to_value(
    e: RawLsEntry,
    cache: &LsStatShapeCache,
    resolve_names: bool,
    uid_cache: &mut std::collections::HashMap<u32, Value>,
    gid_cache: &mut std::collections::HashMap<u32, Value>,
) -> Value {
    let ftype = match e.ftype_idx {
        0 => cache.kw_directory.clone(),
        1 => cache.kw_symlink.clone(),
        2 => cache.kw_regular.clone(),
        _ => cache.kw_other.clone(),
    };
    let lt = match e.link_target {
        Some(ref s) => Value::string(s),
        None => Value::nil(),
    };
    let (user_val, group_val) = if resolve_names {
        #[cfg(unix)]
        {
            (
                resolve_uid_name_cached(e.uid as u32, uid_cache),
                resolve_gid_name_cached(e.gid as u32, gid_cache),
            )
        }
        #[cfg(not(unix))]
        {
            (Value::string(&e.uid.to_string()), Value::string(&e.gid.to_string()))
        }
    } else {
        (Value::nil(), Value::nil())
    };
    Value::shape_map(
        cache.shape_id,
        vec![
            Value::string(&e.name),
            Value::int(e.size),
            ftype,
            Value::int(e.mode),
            Value::int(e.mtime),
            Value::int(e.ctime),
            Value::int(e.uid),
            Value::int(e.gid),
            Value::int(e.nlink),
            Value::int(e.blocks),
            user_val,
            group_val,
            lt,
            Value::bool(e.broken_link),
            Value::bool(e.link_is_dir),
        ],
    )
}

#[cfg(all(target_os = "linux", any(target_arch = "x86_64", target_arch = "aarch64")))]
mod linux_dir_fast {
    use super::RawLsEntry;
    use std::ffi::{c_char, c_int, c_long, c_void};
    use std::os::unix::io::RawFd;

    #[cfg(target_arch = "x86_64")]
    const SYS_GETDENTS64: c_long = 217;
    #[cfg(target_arch = "x86_64")]
    const SYS_READLINKAT: c_long = 267;
    #[cfg(target_arch = "x86_64")]
    const SYS_STATX: c_long = 332;

    #[cfg(target_arch = "aarch64")]
    const SYS_GETDENTS64: c_long = 61;
    #[cfg(target_arch = "aarch64")]
    const SYS_READLINKAT: c_long = 78;
    #[cfg(target_arch = "aarch64")]
    const SYS_STATX: c_long = 291;

    const AT_SYMLINK_NOFOLLOW: c_int = 0x100;
    const STATX_BASIC_STATS: u32 = 0x7ff;
    const S_IFMT: u16 = 0xf000;
    const S_IFDIR: u16 = 0x4000;
    const S_IFREG: u16 = 0x8000;
    const S_IFLNK: u16 = 0xa000;
    pub(super) const ENOSYS: i32 = 38;

    #[repr(C)]
    #[derive(Copy, Clone, Default)]
    pub(super) struct StatxTimestamp {
        tv_sec: i64,
        tv_nsec: u32,
        __reserved: i32,
    }

    #[repr(C)]
    #[derive(Copy, Clone)]
    pub(super) struct Statx {
        stx_mask: u32,
        stx_blksize: u32,
        stx_attributes: u64,
        pub(super) stx_nlink: u32,
        pub(super) stx_uid: u32,
        pub(super) stx_gid: u32,
        pub(super) stx_mode: u16,
        __spare0: [u16; 1],
        stx_ino: u64,
        pub(super) stx_size: u64,
        pub(super) stx_blocks: u64,
        stx_attributes_mask: u64,
        stx_atime: StatxTimestamp,
        stx_btime: StatxTimestamp,
        pub(super) stx_ctime: StatxTimestamp,
        pub(super) stx_mtime: StatxTimestamp,
        stx_rdev_major: u32,
        stx_rdev_minor: u32,
        stx_dev_major: u32,
        stx_dev_minor: u32,
        stx_mnt_id: u64,
        stx_dio_mem_align: u32,
        stx_dio_offset_align: u32,
        __spare3: [u64; 12],
    }

    extern "C" {
        fn syscall(num: c_long, ...) -> c_long;
    }

    #[inline]
    fn with_cstr<R>(name: &str, f: impl FnOnce(*const c_char) -> R) -> Option<R> {
        let bytes = name.as_bytes();
        if bytes.contains(&0) {
            return None;
        }
        if bytes.len() < 256 {
            let mut stack = [0u8; 256];
            stack[..bytes.len()].copy_from_slice(bytes);
            stack[bytes.len()] = 0;
            Some(f(stack.as_ptr() as *const c_char))
        } else {
            let mut heap = Vec::with_capacity(bytes.len() + 1);
            heap.extend_from_slice(bytes);
            heap.push(0);
            Some(f(heap.as_ptr() as *const c_char))
        }
    }

    pub(super) fn read_dir_names_fd(dir_fd: RawFd, all: bool) -> std::io::Result<Vec<String>> {
        let mut names: Vec<String> = Vec::new();
        let mut buf = vec![0u8; 32 * 1024];
        loop {
            let n = unsafe {
                syscall(
                    SYS_GETDENTS64,
                    dir_fd as c_long,
                    buf.as_mut_ptr() as *mut c_void,
                    buf.len(),
                )
            };
            if n < 0 {
                return Err(std::io::Error::last_os_error());
            }
            let n = n as usize;
            if n == 0 {
                break;
            }
            let mut pos = 0usize;
            while pos + 19 <= n {
                let reclen = u16::from_ne_bytes([buf[pos + 16], buf[pos + 17]]) as usize;
                if reclen < 19 || pos + reclen > n {
                    break;
                }
                let name_slice = &buf[pos + 19..pos + reclen];
                let nul_idx = name_slice
                    .iter()
                    .position(|&b| b == 0)
                    .unwrap_or(name_slice.len());
                let raw = &name_slice[..nul_idx];
                pos += reclen;
                if raw.is_empty() || raw == b"." || raw == b".." {
                    continue;
                }
                if !all && raw[0] == b'.' {
                    continue;
                }
                let s = match std::str::from_utf8(raw) {
                    Ok(valid) => valid.to_owned(),
                    Err(_) => String::from_utf8_lossy(raw).into_owned(),
                };
                names.push(s);
            }
        }
        Ok(names)
    }

    #[inline]
    fn statx_at(dir_fd: RawFd, name: &str, follow: bool) -> Result<Statx, i32> {
        let flags = if follow { 0 } else { AT_SYMLINK_NOFOLLOW };
        let mut stx = std::mem::MaybeUninit::<Statx>::zeroed();
        let rc = with_cstr(name, |c_name| unsafe {
            syscall(
                SYS_STATX,
                dir_fd as c_long,
                c_name,
                flags as c_long,
                STATX_BASIC_STATS as c_long,
                stx.as_mut_ptr(),
            )
        })
        .ok_or(22)?; // EINVAL
        if rc == 0 {
            Ok(unsafe { stx.assume_init() })
        } else {
            Err(std::io::Error::last_os_error().raw_os_error().unwrap_or(2))
        }
    }

    fn readlink_at(dir_fd: RawFd, name: &str) -> Option<String> {
        with_cstr(name, |c_name| {
            let mut stack = [0u8; 512];
            let n = unsafe {
                syscall(
                    SYS_READLINKAT,
                    dir_fd as c_long,
                    c_name,
                    stack.as_mut_ptr() as *mut c_char,
                    stack.len(),
                )
            };
            if n < 0 {
                return None;
            }
            let n = n as usize;
            if n < stack.len() {
                return Some(match std::str::from_utf8(&stack[..n]) {
                    Ok(valid) => valid.to_owned(),
                    Err(_) => String::from_utf8_lossy(&stack[..n]).into_owned(),
                });
            }
            // Fallback for symlinks >= 512 bytes
            let mut cap = 4096usize;
            loop {
                let mut heap = vec![0u8; cap];
                let m = unsafe {
                    syscall(
                        SYS_READLINKAT,
                        dir_fd as c_long,
                        c_name,
                        heap.as_mut_ptr() as *mut c_char,
                        heap.len(),
                    )
                };
                if m < 0 {
                    return None;
                }
                let m = m as usize;
                if m < cap || cap >= 65536 {
                    heap.truncate(m);
                    return Some(match String::from_utf8(heap) {
                        Ok(s) => s,
                        Err(e) => String::from_utf8_lossy(&e.into_bytes()).into_owned(),
                    });
                }
                cap *= 2;
            }
        })?
    }

    pub(super) fn stat_single_ls_entry_fd(
        dir_fd: RawFd,
        name: String,
        follow: bool,
        read_links: bool,
        check_links: bool,
    ) -> Result<Option<RawLsEntry>, i32> {
        let stx = match statx_at(dir_fd, &name, follow) {
            Ok(s) => s,
            Err(e) if e == ENOSYS => return Err(ENOSYS),
            Err(_) => return Ok(None),
        };
        let fmt = stx.stx_mode & S_IFMT;
        let is_symlink = fmt == S_IFLNK;
        let ftype_idx = match fmt {
            S_IFDIR => 0,
            S_IFLNK => 1,
            S_IFREG => 2,
            _ => 3,
        };
        let link_target = if is_symlink && read_links {
            readlink_at(dir_fd, &name)
        } else {
            None
        };
        let (broken_link, link_is_dir) = if is_symlink && check_links {
            match statx_at(dir_fd, &name, true) {
                Ok(tm) => (false, (tm.stx_mode & S_IFMT) == S_IFDIR),
                Err(_) => (true, false),
            }
        } else {
            (false, false)
        };
        Ok(Some(RawLsEntry {
            name,
            size: stx.stx_size as i64,
            ftype_idx,
            mode: stx.stx_mode as i64,
            mtime: stx.stx_mtime.tv_sec,
            ctime: stx.stx_ctime.tv_sec,
            uid: stx.stx_uid as i64,
            gid: stx.stx_gid as i64,
            nlink: stx.stx_nlink as i64,
            blocks: stx.stx_blocks as i64,
            link_target,
            broken_link,
            link_is_dir,
        }))
    }
}

fn fast_ls_names(dir: &str) -> std::io::Result<Vec<String>> {
    #[cfg(all(target_os = "linux", any(target_arch = "x86_64", target_arch = "aarch64")))]
    {
        use std::os::unix::io::AsRawFd;
        let dir_file = fs::File::open(dir)?;
        let mut names = linux_dir_fast::read_dir_names_fd(dir_file.as_raw_fd(), true)?;
        names.sort_unstable();
        return Ok(names);
    }
    #[cfg(not(all(target_os = "linux", any(target_arch = "x86_64", target_arch = "aarch64"))))]
    {
        let mut names: Vec<String> = fs::read_dir(dir)?
            .flatten()
            .map(|e| e.file_name().to_string_lossy().into_owned())
            .collect();
        names.sort_unstable();
        Ok(names)
    }
}

fn fs_ls_stat(
    dir: &str,
    follow: bool,
    read_links: bool,
    check_links: bool,
    all: bool,
    include_dots: bool,
    resolve_names: bool,
) -> Value {
    #[cfg(all(target_os = "linux", any(target_arch = "x86_64", target_arch = "aarch64")))]
    {
        use std::os::unix::io::AsRawFd;
        let dir_file = match fs::File::open(dir) {
            Ok(f) => f,
            Err(e) => return Value::vec(vec![Value::keyword("error"), Value::string(&e.to_string())]),
        };
        let dir_fd = dir_file.as_raw_fd();
        let mut names = match linux_dir_fast::read_dir_names_fd(dir_fd, all) {
            Ok(n) => n,
            Err(e) => return Value::vec(vec![Value::keyword("error"), Value::string(&e.to_string())]),
        };
        names.sort_unstable();
        if include_dots {
            let mut with_dots = Vec::with_capacity(names.len() + 2);
            with_dots.push(".".to_string());
            with_dots.push("..".to_string());
            with_dots.extend(names);
            names = with_dots;
        }
        let base = Path::new(dir);
        let raw_entries: Vec<RawLsEntry> = if names.len() >= 256 {
            let n_threads = std::thread::available_parallelism()
                .map(|n| n.get().min(8))
                .unwrap_or(2)
                .max(1);
            let chunk_size = (names.len() + n_threads - 1) / n_threads;
            let mut out = Vec::with_capacity(names.len());
            std::thread::scope(|s| {
                let mut handles = Vec::with_capacity(n_threads);
                for chunk in names.chunks_mut(chunk_size) {
                    handles.push(s.spawn(move || {
                        let mut part = Vec::with_capacity(chunk.len());
                        let mut use_fallback = false;
                        for nm_slot in chunk.iter_mut() {
                            let nm = std::mem::take(nm_slot);
                            if use_fallback {
                                if let Some(e) =
                                    stat_single_ls_entry(base, nm, follow, read_links, check_links)
                                {
                                    part.push(e);
                                }
                                continue;
                            }
                            match linux_dir_fast::stat_single_ls_entry_fd(
                                dir_fd,
                                nm,
                                follow,
                                read_links,
                                check_links,
                            ) {
                                Ok(Some(e)) => part.push(e),
                                Ok(None) => {}
                                Err(linux_dir_fast::ENOSYS) => {
                                    // Re-stat via portable fallback
                                    use_fallback = true;
                                }
                                Err(_) => {}
                            }
                        }
                        part
                    }));
                }
                for h in handles {
                    if let Ok(part) = h.join() {
                        out.extend(part);
                    }
                }
            });
            out
        } else {
            let mut out = Vec::with_capacity(names.len());
            let mut use_fallback = false;
            for nm in names {
                if use_fallback {
                    if let Some(e) = stat_single_ls_entry(base, nm, follow, read_links, check_links)
                    {
                        out.push(e);
                    }
                    continue;
                }
                let nm_backup = if out.is_empty() { Some(nm.clone()) } else { None };
                match linux_dir_fast::stat_single_ls_entry_fd(
                    dir_fd,
                    nm,
                    follow,
                    read_links,
                    check_links,
                ) {
                    Ok(Some(e)) => out.push(e),
                    Ok(None) => {}
                    Err(linux_dir_fast::ENOSYS) => {
                        use_fallback = true;
                        if let Some(b_nm) = nm_backup {
                            if let Some(e) =
                                stat_single_ls_entry(base, b_nm, follow, read_links, check_links)
                            {
                                out.push(e);
                            }
                        }
                    }
                    Err(_) => {}
                }
            }
            out
        };
        drop(dir_file);
        let cache = ls_stat_shape_cache();
        let mut uid_cache: std::collections::HashMap<u32, Value> = std::collections::HashMap::new();
        let mut gid_cache: std::collections::HashMap<u32, Value> = std::collections::HashMap::new();
        let vals: Vec<Value> = raw_entries
            .into_iter()
            .map(|e| raw_ls_entry_to_value(e, cache, resolve_names, &mut uid_cache, &mut gid_cache))
            .collect();
        return Value::vec(vec![Value::keyword("ok"), Value::vec(vals)]);
    }

    #[cfg(not(all(target_os = "linux", any(target_arch = "x86_64", target_arch = "aarch64"))))]
    {
        let rd = match fs::read_dir(dir) {
            Ok(r) => r,
            Err(e) => return Value::vec(vec![Value::keyword("error"), Value::string(&e.to_string())]),
        };
        let mut names: Vec<String> = Vec::new();
        for entry in rd.flatten() {
            let nm = entry.file_name().to_string_lossy().into_owned();
            if !all && nm.starts_with('.') {
                continue;
            }
            names.push(nm);
        }
        names.sort_unstable();
        if include_dots {
            let mut with_dots = Vec::with_capacity(names.len() + 2);
            with_dots.push(".".to_string());
            with_dots.push("..".to_string());
            with_dots.extend(names);
            names = with_dots;
        }

        let base = Path::new(dir);
        let raw_entries: Vec<RawLsEntry> = if names.len() >= 256 {
            let n_threads = std::thread::available_parallelism()
                .map(|n| n.get().min(8))
                .unwrap_or(2)
                .max(1);
            let chunk_size = (names.len() + n_threads - 1) / n_threads;
            let mut out = Vec::with_capacity(names.len());
            std::thread::scope(|s| {
                let mut handles = Vec::with_capacity(n_threads);
                for chunk in names.chunks_mut(chunk_size) {
                    handles.push(s.spawn(move || {
                        let mut part = Vec::with_capacity(chunk.len());
                        for nm_slot in chunk.iter_mut() {
                            let nm = std::mem::take(nm_slot);
                            if let Some(e) =
                                stat_single_ls_entry(base, nm, follow, read_links, check_links)
                            {
                                part.push(e);
                            }
                        }
                        part
                    }));
                }
                for h in handles {
                    if let Ok(part) = h.join() {
                        out.extend(part);
                    }
                }
            });
            out
        } else {
            let mut out = Vec::with_capacity(names.len());
            for nm in names {
                if let Some(e) = stat_single_ls_entry(base, nm, follow, read_links, check_links) {
                    out.push(e);
                }
            }
            out
        };

        let cache = ls_stat_shape_cache();
        let mut uid_cache: std::collections::HashMap<u32, Value> = std::collections::HashMap::new();
        let mut gid_cache: std::collections::HashMap<u32, Value> = std::collections::HashMap::new();
        let vals: Vec<Value> = raw_entries
            .into_iter()
            .map(|e| raw_ls_entry_to_value(e, cache, resolve_names, &mut uid_cache, &mut gid_cache))
            .collect();
        Value::vec(vec![Value::keyword("ok"), Value::vec(vals)])
    }
}

#[inline]
fn append_val_str_bytes(v: &Value, out: &mut Vec<u8>) {
    if v.is_nil() {
        return;
    }
    if v.is_short_str() {
        let (buf, len) = v.short_str_bytes();
        out.extend_from_slice(&buf[..len]);
        return;
    }
    if let Some(h) = v.as_heap() {
        match &h.payload {
            HeapPayload::Str { buf, start, len } | HeapPayload::Bytes { buf, start, len } => {
                out.extend_from_slice(&buf[*start as usize..(*start + *len) as usize]);
                return;
            }
            _ => {}
        }
    }
    out.extend_from_slice(value_to_string_loose(v).as_bytes());
}

fn fast_str_join(sep: &str, coll: &Value, rt: &mut crate::macro_eval::EvalRuntime) -> Result<String, String> {
    if coll.is_nil() || coll.is_empty_list() {
        return Ok(String::new());
    }
    let sep_bytes = sep.as_bytes();
    if let Some(h) = coll.as_heap() {
        match &h.payload {
            HeapPayload::Vec(xs) => {
                if xs.is_empty() {
                    return Ok(String::new());
                }
                let mut est = sep_bytes.len().saturating_mul(xs.len().saturating_sub(1));
                for x in xs {
                    if x.is_short_str() {
                        est += x.short_str_bytes().1;
                    } else if let Some(xh) = x.as_heap() {
                        match &xh.payload {
                            HeapPayload::Str { len, .. } | HeapPayload::Bytes { len, .. } => {
                                est += *len as usize;
                            }
                            _ => est += 8,
                        }
                    } else {
                        est += 8;
                    }
                }
                let mut buf = Vec::with_capacity(est);
                for (i, x) in xs.iter().enumerate() {
                    if i > 0 && !sep_bytes.is_empty() {
                        buf.extend_from_slice(sep_bytes);
                    }
                    append_val_str_bytes(x, &mut buf);
                }
                return Ok(String::from_utf8(buf)
                    .unwrap_or_else(|e| String::from_utf8_lossy(&e.into_bytes()).into_owned()));
            }
            HeapPayload::Cons(_, _) | HeapPayload::LazySeq(_) => {
                let mut buf = Vec::with_capacity(64);
                let mut first = true;
                let mut append = |x: &Value| {
                    if !first {
                        buf.extend_from_slice(sep_bytes);
                    }
                    first = false;
                    append_val_str_bytes(x, &mut buf);
                };
                let mut cur = coll.clone();
                loop {
                    match cur.payload_ref() {
                        Some(HeapPayload::Cons(head, tail)) => {
                            append(head);
                            cur = tail.clone();
                        }
                        Some(HeapPayload::LazySeq(_)) => cur = rt.force_lazy(&cur)?,
                        Some(HeapPayload::Vec(tail)) => {
                            for x in tail {
                                append(x);
                            }
                            break;
                        }
                        Some(_) => {
                            for x in rt.seq_to_vec_forced(&cur)? {
                                append(&x);
                            }
                            break;
                        }
                        None => break,
                    }
                }
                return Ok(String::from_utf8(buf)
                    .unwrap_or_else(|e| String::from_utf8_lossy(&e.into_bytes()).into_owned()));
            }
            _ => {}
        }
    }
    Ok(value_to_string_loose(coll))
}

#[cfg(test)]
mod str_join_and_ls_stat_tests {
    use super::*;

    #[test]
    fn fast_str_join_handles_vec_list_short_and_heap_strings() {
        let mut rt = crate::macro_eval::EvalRuntime::new(true);
        let v = Value::vec(vec![
            Value::string("a"),
            Value::string("hello world"),
            Value::int(42),
            Value::string("z"),
        ]);
        assert_eq!(fast_str_join("\n", &v, &mut rt).unwrap(), "a\nhello world\n42\nz");
        assert_eq!(fast_str_join("", &v, &mut rt).unwrap(), "ahello world42z");
        assert_eq!(fast_str_join(",", &Value::vec(vec![]), &mut rt).unwrap(), "");
        let lst = Value::list_from_slice(&[Value::string("x"), Value::string("y")]);
        assert_eq!(fast_str_join(":", &lst, &mut rt).unwrap(), "x:y");
    }

    #[test]
    fn native_join_forces_lazy_roots_and_tails() {
        let mut rt = crate::macro_eval::EvalRuntime::new(true);
        for (source, expected) in [
            (r#"(ec.str/join "," (lazy-seq (cons 1 (lazy-seq [2 3]))))"#, "1,2,3"),
            (r#"(ec.str/join (cons 1 (lazy-seq [2 3])))"#, "123"),
            (r#"(ec.str/join "," (lazy-seq []))"#, ""),
            (r#"(ec.str/join "," (lazy-seq #{7}))"#, "7"),
        ] {
            assert_eq!(rt.eval_source(source.as_bytes()).unwrap(), Value::string(expected));
        }
        assert!(rt.eval_source(br#"(ec.str/join "," (lazy-seq (throw "failed")))"#).is_err());
    }

    #[test]
    fn fs_ls_stat_returns_sorted_shaped_entries_and_filters_dotfiles() {
        let tmp = std::env::temp_dir().join(format!("ec_ls_stat_test_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(tmp.join("sub")).unwrap();
        fs::write(tmp.join("b.txt"), b"12345").unwrap();
        fs::write(tmp.join(".hidden"), b"x").unwrap();
        let _ = std::os::unix::fs::symlink("b.txt", tmp.join("lnk"));

        let res = fs_ls_stat(tmp.to_str().unwrap(), false, true, true, false, false, true);
        let items = match &res.as_heap().unwrap().payload {
            HeapPayload::Vec(xs) => {
                assert_eq!(xs[0], Value::keyword("ok"));
                match &xs[1].as_heap().unwrap().payload {
                    HeapPayload::Vec(es) => es.clone(),
                    _ => panic!("expected vec of entries"),
                }
            }
            _ => panic!("expected [:ok [...]]"),
        };
        let names: Vec<String> = items
            .iter()
            .map(|e| e.map_get(&Value::keyword("name")).as_str_owned().unwrap())
            .collect();
        assert_eq!(names, vec!["b.txt", "lnk", "sub"]);
        assert_eq!(items[0].map_get(&Value::keyword("size")).as_int(), Some(5));
        assert_eq!(items[1].map_get(&Value::keyword("type")), Value::keyword("symlink"));
        assert_eq!(items[1].map_get(&Value::keyword("link-target")).as_str_owned().as_deref(), Some("b.txt"));
        assert_eq!(items[1].map_get(&Value::keyword("broken-link")).as_bool(), Some(false));
        assert_eq!(items[2].map_get(&Value::keyword("type")), Value::keyword("directory"));
        assert!(items[0].map_get(&Value::keyword("nlink")).as_int().unwrap_or(0) >= 1);
        assert!(items[0].map_get(&Value::keyword("blocks")).as_int().is_some());
        assert!(!items[0].map_get(&Value::keyword("user")).as_str_owned().unwrap_or_default().is_empty());
        assert!(!items[0].map_get(&Value::keyword("group")).as_str_owned().unwrap_or_default().is_empty());

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn flatten_iolist_handles_short_str_heap_str_ints_and_nested_vecs() {
        let iolist = Value::vec(vec![
            Value::string("hi"),
            Value::string(" "),
            Value::vec(vec![
                Value::string("from heap"),
                Value::int(b'!' as i64),
                Value::nil(),
            ]),
            Value::string("\n"),
        ]);
        let hint = iolist_size_hint(&iolist);
        assert_eq!(hint, 14);
        let mut out = Vec::with_capacity(hint);
        flatten_iolist(&iolist, &mut out);
        assert_eq!(out, b"hi from heap!\n");
    }
}

struct CachedEcidx {
    path: PathBuf,
    idx: crate::semantic::CodeSearchIndex,
    rev: HashMap<String, Vec<usize>>,
}

static CACHED_ECIDX: OnceLock<Mutex<Option<CachedEcidx>>> = OnceLock::new();

fn build_rev_graph(idx: &crate::semantic::CodeSearchIndex) -> HashMap<String, Vec<usize>> {
    let mut rev: HashMap<String, Vec<usize>> = HashMap::new();
    for (i, r) in idx.records.iter().enumerate() {
        for c in &r.callees {
            rev.entry(c.clone()).or_default().push(i);
            if let Some((_, short)) = c.split_once('/') {
                rev.entry(short.to_string()).or_default().push(i);
            }
        }
    }
    rev
}

fn load_or_refresh_ecidx(path: &std::path::Path) -> crate::semantic::CodeSearchIndex {
    let default_p = std::path::Path::new(crate::ecidx::DEFAULT_ECIDX_PATH);
    if path == default_p {
        crate::ecidx::build_or_load_for_tool(None, &[], std::path::Path::new("."))
            .map(|(i, _)| i)
            .unwrap_or_else(|_| crate::semantic::CodeSearchIndex::from_records(Vec::new(), 0, false, None, 0.0))
    } else {
        crate::ecidx::load_fast_readonly(path)
            .map(|(i, _)| i)
            .unwrap_or_else(|_| crate::semantic::CodeSearchIndex::from_records(Vec::new(), 0, false, None, 0.0))
    }
}

fn reload_cached_ecidx(path: &std::path::Path) -> usize {
    let idx = load_or_refresh_ecidx(path);
    let n = idx.records.len();
    let rev = build_rev_graph(&idx);
    let cell = CACHED_ECIDX.get_or_init(|| Mutex::new(None));
    *cell.lock().unwrap() = Some(CachedEcidx {
        path: path.to_path_buf(),
        idx,
        rev,
    });
    n
}

fn with_cached_ecidx<R, F>(path: &std::path::Path, f: F) -> R
where
    F: FnOnce(&crate::semantic::CodeSearchIndex, &HashMap<String, Vec<usize>>) -> R,
{
    let cell = CACHED_ECIDX.get_or_init(|| Mutex::new(None));
    let mut guard = cell.lock().unwrap();
    let needs_load = match guard.as_ref() {
        Some(c) => c.path != path,
        None => true,
    };
    if needs_load {
        let idx = load_or_refresh_ecidx(path);
        let rev = build_rev_graph(&idx);
        *guard = Some(CachedEcidx {
            path: path.to_path_buf(),
            idx,
            rev,
        });
    }
    let c = guard.as_ref().unwrap();
    f(&c.idx, &c.rev)
}

#[cfg(test)]
mod fs_tests {
    use super::*;

    fn as_vec_slice(v: &Value) -> &[Value] {
        match &v.as_heap().expect("heap vec").payload {
            HeapPayload::Vec(xs) => xs,
            _ => panic!("expected Vec"),
        }
    }

    #[test]
    fn fast_ls_and_ls_stat_match_std_metadata_across_types_symlinks_and_errors() {
        use std::os::unix::fs::symlink;
        let tmp = std::env::temp_dir().join(format!("ec_fstatat_test_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(tmp.join("subdir")).unwrap();
        fs::write(tmp.join("alpha.txt"), b"hello world").unwrap();
        fs::write(tmp.join(".hidden"), b"secret").unwrap();
        let long_name = "l".repeat(200) + ".txt";
        fs::write(tmp.join(&long_name), b"long").unwrap();
        symlink("alpha.txt", tmp.join("link_file")).unwrap();
        symlink("subdir", tmp.join("link_dir")).unwrap();
        symlink("nonexistent_target", tmp.join("link_broken")).unwrap();

        let dir_str = tmp.to_string_lossy().to_string();

        // 1. fast_ls_names: sorted, includes dotfiles, excludes "." and ".."
        let ls_names = fast_ls_names(&dir_str).unwrap();
        let mut expected_names = vec![
            ".hidden".to_string(),
            "alpha.txt".to_string(),
            long_name.clone(),
            "link_broken".to_string(),
            "link_dir".to_string(),
            "link_file".to_string(),
            "subdir".to_string(),
        ];
        expected_names.sort();
        assert_eq!(ls_names, expected_names);

        // Error on non-existent path and on regular file (ENOTDIR)
        assert!(fast_ls_names(&format!("{}/does_not_exist", dir_str)).is_err());
        assert!(fast_ls_names(&tmp.join("alpha.txt").to_string_lossy()).is_err());

        // 2. fs_ls_stat with all=true, include_dots=true, read_links=true, check_links=true
        let res = fs_ls_stat(&dir_str, false, true, true, true, true, false);
        let top = as_vec_slice(&res);
        assert_eq!(top[0], Value::keyword("ok"));
        let items = as_vec_slice(&top[1]);
        assert_eq!(items.len(), expected_names.len() + 2);
        assert_eq!(items[0].map_get(&Value::keyword("name")).as_str_owned().as_deref(), Some("."));
        assert_eq!(items[1].map_get(&Value::keyword("name")).as_str_owned().as_deref(), Some(".."));

        for item in &items[2..] {
            let nm = item.map_get(&Value::keyword("name")).as_str_owned().unwrap();
            let std_meta = fs::symlink_metadata(tmp.join(&nm)).unwrap();
            assert_eq!(item.map_get(&Value::keyword("size")).as_int(), Some(std_meta.len() as i64), "size mismatch for {}", nm);
            assert_eq!(item.map_get(&Value::keyword("mode")).as_int(), Some(std_meta.mode() as i64), "mode mismatch for {}", nm);
            assert_eq!(item.map_get(&Value::keyword("mtime")).as_int(), Some(std_meta.mtime()), "mtime mismatch for {}", nm);
            assert_eq!(item.map_get(&Value::keyword("ctime")).as_int(), Some(std_meta.ctime()), "ctime mismatch for {}", nm);
            assert_eq!(item.map_get(&Value::keyword("uid")).as_int(), Some(std_meta.uid() as i64), "uid mismatch for {}", nm);
            assert_eq!(item.map_get(&Value::keyword("gid")).as_int(), Some(std_meta.gid() as i64), "gid mismatch for {}", nm);
            if nm == "link_file" {
                assert_eq!(item.map_get(&Value::keyword("type")), Value::keyword("symlink"));
                assert_eq!(item.map_get(&Value::keyword("link-target")).as_str_owned().as_deref(), Some("alpha.txt"));
                assert_eq!(item.map_get(&Value::keyword("broken-link")), Value::bool(false));
                assert_eq!(item.map_get(&Value::keyword("link-is-dir")), Value::bool(false));
            } else if nm == "link_dir" {
                assert_eq!(item.map_get(&Value::keyword("type")), Value::keyword("symlink"));
                assert_eq!(item.map_get(&Value::keyword("link-target")).as_str_owned().as_deref(), Some("subdir"));
                assert_eq!(item.map_get(&Value::keyword("broken-link")), Value::bool(false));
                assert_eq!(item.map_get(&Value::keyword("link-is-dir")), Value::bool(true));
            } else if nm == "link_broken" {
                assert_eq!(item.map_get(&Value::keyword("type")), Value::keyword("symlink"));
                assert_eq!(item.map_get(&Value::keyword("link-target")).as_str_owned().as_deref(), Some("nonexistent_target"));
                assert_eq!(item.map_get(&Value::keyword("broken-link")), Value::bool(true));
                assert_eq!(item.map_get(&Value::keyword("link-is-dir")), Value::bool(false));
            }
        }

        // 3. follow=true dereferences link_file -> regular (size 11) and link_dir -> directory, skips broken link
        let follow_res = fs_ls_stat(&dir_str, true, false, false, false, false, false);
        let f_items = as_vec_slice(&as_vec_slice(&follow_res)[1]);
        let f_map: std::collections::HashMap<String, &Value> = f_items
            .iter()
            .map(|v| (v.map_get(&Value::keyword("name")).as_str_owned().unwrap(), v))
            .collect();
        assert!(!f_map.contains_key(".hidden"));
        assert!(!f_map.contains_key("link_broken"));
        assert_eq!(f_map["link_file"].map_get(&Value::keyword("type")), Value::keyword("regular"));
        assert_eq!(f_map["link_file"].map_get(&Value::keyword("size")).as_int(), Some(11));
        assert_eq!(f_map["link_dir"].map_get(&Value::keyword("type")), Value::keyword("directory"));

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn fs_ls_stat_parallel_dirfd_path_handles_over_512_entries() {
        let tmp = std::env::temp_dir().join(format!("ec_fstatat_par_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(&tmp).unwrap();
        for i in 0..600usize {
            let nm = format!("f_{:04}.txt", i);
            fs::write(tmp.join(nm), vec![b'x'; i % 17]).unwrap();
        }
        let dir_str = tmp.to_string_lossy().to_string();
        let res = fs_ls_stat(&dir_str, false, false, false, false, false, false);
        let top = as_vec_slice(&res);
        assert_eq!(top[0], Value::keyword("ok"));
        let items = as_vec_slice(&top[1]);
        assert_eq!(items.len(), 600);
        for (i, item) in items.iter().enumerate() {
            assert_eq!(
                item.map_get(&Value::keyword("name")).as_str_owned().as_deref(),
                Some(format!("f_{:04}.txt", i).as_str())
            );
            assert_eq!(item.map_get(&Value::keyword("size")).as_int(), Some((i % 17) as i64));
            assert_eq!(item.map_get(&Value::keyword("type")), Value::keyword("regular"));
        }
        let _ = fs::remove_dir_all(&tmp);
    }
}
