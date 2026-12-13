//! Minimal Browser WASM Host ABI & Native Primitive Dispatch for `enchant-browser.wasm`.
//!
//! Only 6 host imports (`ec_dom_op`, `ec_ws_send_bin`, `ec_storage_put`,
//! `ec_storage_get`, `ec_now_ms`, `ec_log`) bridge WASM to the browser.
//! All Live UI logic (bitemporal `ec.image`, `ec.dbsp`, `ec.data.lens`, `ui.render.engine.diff`,
//! `ui.render.web.dom`, `ui.render.web.reactive`) runs in 100% pure Enchant inside WASM!

use crate::macro_eval::EvalRuntime;
use crate::value::{atom_name, HeapPayload, Value};
use std::cell::RefCell;
use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock};

// ── 1. The 6 Fixed Browser Host Syscalls (WASM Imports) ─────────────────────

#[cfg(target_arch = "wasm32")]
#[link(wasm_import_module = "env")]
extern "C" {
    fn ec_dom_op(
        op: u32,
        idx: i32,
        path_ptr: u32,
        path_len: u32,
        a_ptr: u32,
        a_len: u32,
        b_ptr: u32,
        b_len: u32,
    );
    fn ec_ws_send_bin(ptr: u32, len: u32);
    fn ec_storage_put(k_ptr: u32, k_len: u32, v_ptr: u32, v_len: u32);
    fn ec_storage_get(k_ptr: u32, k_len: u32, out_ptr: u32, out_cap: u32) -> i32;
    fn ec_now_ms() -> f64;
    fn ec_log(ptr: u32, len: u32);
}

#[cfg(not(target_arch = "wasm32"))]
unsafe fn ec_dom_op(
    _op: u32,
    _idx: i32,
    _path_ptr: u32,
    _path_len: u32,
    _a_ptr: u32,
    _a_len: u32,
    _b_ptr: u32,
    _b_len: u32,
) {
}
#[cfg(not(target_arch = "wasm32"))]
unsafe fn ec_ws_send_bin(_ptr: u32, _len: u32) {}
#[cfg(not(target_arch = "wasm32"))]
unsafe fn ec_storage_put(_k_ptr: u32, _k_len: u32, _v_ptr: u32, _v_len: u32) {}
#[cfg(not(target_arch = "wasm32"))]
unsafe fn ec_storage_get(_k_ptr: u32, _k_len: u32, _out_ptr: u32, _out_cap: u32) -> i32 {
    -1
}
#[cfg(not(target_arch = "wasm32"))]
unsafe fn ec_now_ms() -> f64 {
    0.0
}
#[cfg(not(target_arch = "wasm32"))]
unsafe fn ec_log(_ptr: u32, _len: u32) {}

fn host_dom_op(op: u32, idx: i32, path: &str, a: &str, b: &str) {
    unsafe {
        ec_dom_op(
            op,
            idx,
            path.as_ptr() as u32,
            path.len() as u32,
            a.as_ptr() as u32,
            a.len() as u32,
            b.as_ptr() as u32,
            b.len() as u32,
        );
    }
}

fn host_log(msg: &str) {
    unsafe {
        ec_log(msg.as_ptr() as u32, msg.len() as u32);
    }
}

// ── 2. Minimal Single-Threaded Mailbox & ProcHub for EvalRuntime ────────────

pub struct IndexedMailboxQueue {
    items: VecDeque<(u64, Value)>,
    next: u64,
}

impl IndexedMailboxQueue {
    fn new() -> Self {
        Self { items: VecDeque::new(), next: 1 }
    }
    pub fn len(&self) -> usize {
        self.items.len()
    }
    pub fn next_seq(&self) -> u64 {
        self.next
    }
    pub fn get_at(&self, idx: usize) -> Option<(u64, Value)> {
        self.items.get(idx).cloned()
    }
    pub fn candidates_for_tags(
        &mut self,
        _tags: &[u32],
        min_seq: u64,
        limit: usize,
    ) -> (Vec<(u64, Value)>, bool, u64) {
        let mut out = Vec::new();
        for (s, v) in &self.items {
            if *s >= min_seq {
                out.push((*s, v.clone()));
                if out.len() >= limit {
                    return (out, true, s + 1);
                }
            }
        }
        (out, false, self.next)
    }
    pub fn remove_by_seq(&mut self, seq: u64) -> Option<Value> {
        let pos = self.items.iter().position(|(s, _)| *s == seq)?;
        self.items.remove(pos).map(|(_, v)| v)
    }
}

pub struct Mailbox {
    pub queue: Mutex<IndexedMailboxQueue>,
    pub cv: Condvar,
    pub kill_flag: AtomicBool,
}

pub struct ProcHub {
    next_pid: AtomicU64,
    next_ref: AtomicU64,
    next_realm: AtomicU64,
    root_mb: Arc<Mailbox>,
}

impl ProcHub {
    fn new() -> Self {
        Self {
            next_pid: AtomicU64::new(2),
            next_ref: AtomicU64::new(1),
            next_realm: AtomicU64::new(1),
            root_mb: Arc::new(Mailbox {
                queue: Mutex::new(IndexedMailboxQueue::new()),
                cv: Condvar::new(),
                kill_flag: AtomicBool::new(false),
            }),
        }
    }
    pub fn is_killed(&self, _pid: u64) -> bool {
        false
    }
    pub fn make_ref(&self) -> u64 {
        self.next_ref.fetch_add(1, Ordering::Relaxed)
    }
    pub fn alloc_realm_id(&self) -> u64 {
        self.next_realm.fetch_add(1, Ordering::Relaxed)
    }
    pub fn alloc_pid_in_realm(&self, _realm: u64) -> (u64, Arc<Mailbox>) {
        let pid = self.next_pid.fetch_add(1, Ordering::Relaxed);
        (pid, Arc::clone(&self.root_mb))
    }
    pub fn finish_pid(&self, _pid: u64, _reason: Value) {}
    pub fn reap_realm(&self, _realm: u64) -> usize {
        0
    }
    pub fn live_count_in_realm(&self, _realm: u64) -> usize {
        1
    }
    pub fn link(&self, _a: u64, _b: u64) {}
    pub fn mailbox(&self, _pid: u64) -> Option<Arc<Mailbox>> {
        Some(Arc::clone(&self.root_mb))
    }
}

static PROCS: OnceLock<ProcHub> = OnceLock::new();
pub fn procs() -> &'static ProcHub {
    PROCS.get_or_init(ProcHub::new)
}

pub fn init_process_clock() {}

pub fn value_bytes(v: &Value) -> Vec<u8> {
    if let Some(h) = v.as_heap() {
        match &h.payload {
            HeapPayload::Bytes { buf, start, len } | HeapPayload::Str { buf, start, len } => {
                return buf[*start as usize..(*start + *len) as usize].to_vec();
            }
            _ => {}
        }
    }
    value_to_string_loose(v).into_bytes()
}

pub fn value_to_string_loose(v: &Value) -> String {
    if let Some(s) = v.as_str_owned() {
        return s;
    }
    if let Some(h) = v.as_heap() {
        if let HeapPayload::Bytes { buf, start, len } = &h.payload {
            return String::from_utf8_lossy(&buf[*start as usize..(*start + *len) as usize])
                .into_owned();
        }
    }
    if v.is_nil() {
        return String::new();
    }
    if let Some(a) = v.as_atom() {
        return atom_name(a);
    }
    if let Some(s) = v.as_symbol() {
        return atom_name(s);
    }
    format!("{}", v)
}

// ── 3. Bit-Exact ETF (`ec.data.bytes/term-encode` & `term-decode`) ───────────────

pub fn etf_encode_term(v: &Value, out: &mut Vec<u8>) {
    if v.is_nil() {
        out.push(119);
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
            out.push(97);
            out.push(n as u8);
        } else if n >= i32::MIN as i64 && n <= i32::MAX as i64 {
            out.push(98);
            out.extend_from_slice(&(n as i32).to_be_bytes());
        } else {
            out.push(110);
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
    if let Some(f) = v.as_float() {
        out.push(70);
        out.extend_from_slice(&f.to_be_bytes());
        return;
    }
    if let Some(a) = v.as_atom() {
        let name = atom_name(a);
        let b = name.as_bytes();
        if b.len() <= 255 {
            out.push(119);
            out.push(b.len() as u8);
        } else {
            out.push(118);
            out.extend_from_slice(&(b.len() as u16).to_be_bytes());
        }
        out.extend_from_slice(b);
        return;
    }
    if let Some(s) = v.as_symbol() {
        let name = atom_name(s);
        out.push(116);
        out.extend_from_slice(&2u32.to_be_bytes());
        etf_encode_term(&Value::keyword("__struct__"), out);
        etf_encode_term(&Value::keyword("Elixir.BeamLisp.Symbol"), out);
        etf_encode_term(&Value::keyword("name"), out);
        etf_encode_term(&Value::string(&name), out);
        return;
    }
    if v.is_empty_list() {
        out.push(106);
        return;
    }
    if let Some(s) = v.as_str_owned() {
        let b = s.as_bytes();
        out.push(109);
        out.extend_from_slice(&(b.len() as u32).to_be_bytes());
        out.extend_from_slice(b);
        return;
    }
    if let Some(h) = v.as_heap() {
        match &h.payload {
            HeapPayload::Bytes { buf, start, len } => {
                let slice = &buf[*start as usize..(*start + *len) as usize];
                out.push(109);
                out.extend_from_slice(&(slice.len() as u32).to_be_bytes());
                out.extend_from_slice(slice);
                return;
            }
            HeapPayload::Tuple(xs) => {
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
            HeapPayload::Vec(xs) => {
                out.push(116);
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
            HeapPayload::Set(m) => {
                let mut ps = Vec::new();
                m.collect_entries(&mut ps);
                out.push(116);
                out.extend_from_slice(&2u32.to_be_bytes());
                etf_encode_term(&Value::keyword("__struct__"), out);
                etf_encode_term(&Value::keyword("Elixir.MapSet"), out);
                etf_encode_term(&Value::keyword("map"), out);
                out.push(116);
                out.extend_from_slice(&(ps.len() as u32).to_be_bytes());
                for (_, x) in &ps {
                    etf_encode_term(x, out);
                    out.push(106);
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
                out.push(108);
                out.extend_from_slice(&(items.len() as u32).to_be_bytes());
                for it in &items {
                    etf_encode_term(it, out);
                }
                etf_encode_term(&cur, out);
                return;
            }
            HeapPayload::ChampMap(_) | HeapPayload::ShapeMap { .. } => {
                let entries = v.map_entries();
                out.push(116);
                out.extend_from_slice(&(entries.len() as u32).to_be_bytes());
                for (k, val) in &entries {
                    etf_encode_term(k, out);
                    etf_encode_term(val, out);
                }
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

pub fn etf_decode_term(data: &[u8], pos: &mut usize) -> Result<Value, String> {
    if *pos >= data.len() {
        return Err("etf: unexpected EOF".into());
    }
    let tag = data[*pos];
    *pos += 1;
    match tag {
        97 => {
            if *pos >= data.len() { return Err("etf: truncated u8".into()); }
            let b = data[*pos];
            *pos += 1;
            Ok(Value::int(b as i64))
        }
        98 => {
            if *pos + 4 > data.len() { return Err("etf: truncated i32".into()); }
            let n = i32::from_be_bytes(data[*pos..*pos + 4].try_into().unwrap());
            *pos += 4;
            Ok(Value::int(n as i64))
        }
        70 => {
            if *pos + 8 > data.len() { return Err("etf: truncated f64".into()); }
            let f = f64::from_be_bytes(data[*pos..*pos + 8].try_into().unwrap());
            *pos += 8;
            Ok(Value::float(f))
        }
        110 | 111 => {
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
            if *pos + 1 + nbytes > data.len() { return Err("etf: truncated big body".into()); }
            let sign = data[*pos];
            *pos += 1;
            let mut mag: u128 = 0;
            for i in 0..nbytes.min(16) {
                mag |= (data[*pos + i] as u128) << (8 * i);
            }
            *pos += nbytes;
            let val = if sign == 0 {
                mag.min(i64::MAX as u128) as i64
            } else if mag >= (i64::MAX as u128) + 1 {
                i64::MIN
            } else {
                -(mag as i64)
            };
            Ok(Value::int(val))
        }
        100 | 115 | 118 | 119 => {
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
        106 => Ok(Value::empty_list()),
        107 => {
            if *pos + 2 > data.len() { return Err("etf: truncated string_ext".into()); }
            let len = u16::from_be_bytes(data[*pos..*pos + 2].try_into().unwrap()) as usize;
            *pos += 2;
            if *pos + len > data.len() { return Err("etf: truncated string_ext body".into()); }
            let items: Vec<Value> = data[*pos..*pos + len]
                .iter()
                .map(|&b| Value::int(b as i64))
                .collect();
            *pos += len;
            Ok(Value::list_from_slice(&items))
        }
        108 => {
            if *pos + 4 > data.len() { return Err("etf: truncated list len".into()); }
            let len = u32::from_be_bytes(data[*pos..*pos + 4].try_into().unwrap()) as usize;
            *pos += 4;
            let mut items = Vec::with_capacity(len);
            for _ in 0..len {
                items.push(etf_decode_term(data, pos)?);
            }
            let tail = etf_decode_term(data, pos)?;
            let mut acc = tail;
            for item in items.into_iter().rev() {
                acc = Value::cons(item, acc);
            }
            Ok(acc)
        }
        104 | 105 => {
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
            let mut items = Vec::with_capacity(arity);
            for _ in 0..arity {
                items.push(etf_decode_term(data, pos)?);
            }
            Ok(Value::tuple(items))
        }
        116 => {
            if *pos + 4 > data.len() { return Err("etf: truncated map arity".into()); }
            let arity = u32::from_be_bytes(data[*pos..*pos + 4].try_into().unwrap()) as usize;
            *pos += 4;
            let mut m = Value::empty_map();
            for _ in 0..arity {
                let k = etf_decode_term(data, pos)?;
                let v = etf_decode_term(data, pos)?;
                m = m.map_assoc(k, v);
            }
            let st = m.map_get(&Value::keyword("__struct__"));
            if let Some(a) = st.as_atom() {
                match atom_name(a).as_str() {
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
                        let ks: Vec<Value> =
                            inner.map_entries().into_iter().map(|(k, _)| k).collect();
                        return Ok(Value::set(ks));
                    }
                    "Elixir.BeamLisp.Symbol" => {
                        let nm = value_to_string_loose(&m.map_get(&Value::keyword("name")));
                        return Ok(Value::symbol(&nm));
                    }
                    _ => {}
                }
            }
            Ok(m)
        }
        other => Err(format!("etf: unsupported tag {}", other)),
    }
}

// ── 4. Zero-Dep Base64 Codec ────────────────────────────────────────────────

const B64_ALPHA: &[u8; 64] =
    b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

fn b64_encode(input: &[u8]) -> String {
    let mut out = String::with_capacity((input.len() + 2) / 3 * 4);
    for chunk in input.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = if chunk.len() > 1 { chunk[1] as u32 } else { 0 };
        let b2 = if chunk.len() > 2 { chunk[2] as u32 } else { 0 };
        let triple = (b0 << 16) | (b1 << 8) | b2;
        out.push(B64_ALPHA[((triple >> 18) & 0x3F) as usize] as char);
        out.push(B64_ALPHA[((triple >> 12) & 0x3F) as usize] as char);
        out.push(if chunk.len() > 1 { B64_ALPHA[((triple >> 6) & 0x3F) as usize] as char } else { '=' });
        out.push(if chunk.len() > 2 { B64_ALPHA[(triple & 0x3F) as usize] as char } else { '=' });
    }
    out
}

fn b64_val(b: u8) -> Option<u32> {
    match b {
        b'A'..=b'Z' => Some((b - b'A') as u32),
        b'a'..=b'z' => Some((b - b'a' + 26) as u32),
        b'0'..=b'9' => Some((b - b'0' + 52) as u32),
        b'+' | b'-' => Some(62),
        b'/' | b'_' => Some(63),
        _ => None,
    }
}

fn b64_decode(s: &str) -> Result<Vec<u8>, String> {
    let bytes: Vec<u8> = s.bytes().filter(|b| !b.is_ascii_whitespace()).collect();
    let mut out = Vec::with_capacity(bytes.len() * 3 / 4);
    let mut i = 0;
    while i < bytes.len() {
        let a = b64_val(bytes[i]).ok_or("b64: invalid char")?;
        let b = if i + 1 < bytes.len() { b64_val(bytes[i + 1]).ok_or("b64: invalid char")? } else { 0 };
        let c_pad = i + 2 >= bytes.len() || bytes[i + 2] == b'=';
        let d_pad = i + 3 >= bytes.len() || bytes[i + 3] == b'=';
        let c = if c_pad { 0 } else { b64_val(bytes[i + 2]).ok_or("b64: invalid char")? };
        let d = if d_pad { 0 } else { b64_val(bytes[i + 3]).ok_or("b64: invalid char")? };
        let triple = (a << 18) | (b << 12) | (c << 6) | d;
        out.push(((triple >> 16) & 0xFF) as u8);
        if !c_pad { out.push(((triple >> 8) & 0xFF) as u8); }
        if !d_pad { out.push((triple & 0xFF) as u8); }
        i += 4;
    }
    Ok(out)
}

// ── 4b. Minimal JSON Encoder (used by html_ec & ec.data.codec.json/encode) ─────────────

pub fn json_encode(v: &Value) -> Result<String, String> {
    let mut out = String::new();
    json_encode_into(v, &mut out);
    Ok(out)
}

pub(crate) fn escape_json_str(s: &str, out: &mut String) {
    out.push('"');
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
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

fn json_encode_into(v: &Value, out: &mut String) {
    if v.is_nil() {
        out.push_str("null");
    } else if let Some(b) = v.as_bool() {
        out.push_str(if b { "true" } else { "false" });
    } else if let Some(n) = v.as_int() {
        out.push_str(&n.to_string());
    } else if let Some(f) = v.as_float() {
        if f.is_finite() { out.push_str(&f.to_string()); } else { out.push_str("null"); }
    } else if let Some(a) = v.as_atom() {
        escape_json_str(&atom_name(a), out);
    } else if let Some(s) = v.as_str_owned() {
        escape_json_str(&s, out);
    } else if v.is_empty_list() {
        out.push_str("[]");
    } else if let Some(h) = v.as_heap() {
        match &h.payload {
            HeapPayload::Vec(xs) => {
                out.push('[');
                for (i, x) in xs.iter().enumerate() {
                    if i > 0 { out.push(','); }
                    json_encode_into(x, out);
                }
                out.push(']');
            }
            HeapPayload::Tuple(xs) => {
                out.push('[');
                for (i, x) in xs.iter().enumerate() {
                    if i > 0 { out.push(','); }
                    json_encode_into(x, out);
                }
                out.push(']');
            }
            HeapPayload::Cons(_, _) => {
                out.push('[');
                let mut cur = v.clone();
                let mut first = true;
                while let Some(ch) = cur.as_heap() {
                    if let HeapPayload::Cons(hd, tl) = &ch.payload {
                        if !first { out.push(','); }
                        first = false;
                        json_encode_into(hd, out);
                        cur = tl.clone();
                        continue;
                    }
                    break;
                }
                out.push(']');
            }
            HeapPayload::ChampMap(_) | HeapPayload::ShapeMap { .. } => {
                out.push('{');
                for (i, (k, val)) in v.map_entries().iter().enumerate() {
                    if i > 0 { out.push(','); }
                    escape_json_str(&value_to_string_loose(k), out);
                    out.push(':');
                    json_encode_into(val, out);
                }
                out.push('}');
            }
            _ => escape_json_str(&value_to_string_loose(v), out),
        }
    } else {
        escape_json_str(&value_to_string_loose(v), out);
    }
}

// ── 5. Native Primitive Dispatch (`ec.str/*`, `ec.data.bytes/*`, `ec.dom/*`, etc.) ─

pub fn dispatch_ec_native(
    name: &str,
    args: &[Value],
    rt: &mut EvalRuntime,
) -> Result<Option<Value>, String> {
    if name.starts_with("ec.buf/") {
        if let Some(value) = crate::byte_buf::dispatch(name, args)? {
            return Ok(Some(value));
        }
    }
    let v = match name {
        // ── Browser Syscall Primitives (`ec.dom/*`, `ec.storage/*`, `ec.ws/send-bin!`) ─
        "ec.dom/op!" => {
            let op = args.get(0).and_then(|v| v.as_int()).unwrap_or(0) as u32;
            let idx = args.get(1).and_then(|v| v.as_int()).unwrap_or(0) as i32;
            let path = args.get(2).map(value_to_string_loose).unwrap_or_default();
            let a = args.get(3).map(value_to_string_loose).unwrap_or_default();
            let b = args.get(4).map(value_to_string_loose).unwrap_or_default();
            host_dom_op(op, idx, &path, &a, &b);
            Value::keyword("ok")
        }
        "ec.dom/mount!" => {
            let html = args.get(0).map(value_to_string_loose).unwrap_or_default();
            host_dom_op(8, 0, "", &html, "");
            Value::keyword("ok")
        }
        "ec.dom/set-style!" => {
            let css = args.get(0).map(value_to_string_loose).unwrap_or_default();
            host_dom_op(9, 0, "", &css, "");
            Value::keyword("ok")
        }
        "ec.dom/log!" => {
            let msg = args.get(0).map(value_to_string_loose).unwrap_or_default();
            host_log(&msg);
            Value::nil()
        }
        "ec.storage/put!" => {
            let k = value_to_string_loose(&args[0]);
            let val = value_bytes(&args[1]);
            unsafe {
                ec_storage_put(
                    k.as_ptr() as u32,
                    k.len() as u32,
                    val.as_ptr() as u32,
                    val.len() as u32,
                );
            }
            Value::keyword("ok")
        }
        "ec.storage/get" => {
            let k = value_to_string_loose(&args[0]);
            let mut cap = 65536usize;
            loop {
                let mut buf = vec![0u8; cap];
                let n = unsafe {
                    ec_storage_get(
                        k.as_ptr() as u32,
                        k.len() as u32,
                        buf.as_mut_ptr() as u32,
                        cap as u32,
                    )
                };
                if n < 0 {
                    break Value::nil();
                }
                let nu = n as usize;
                if nu <= cap {
                    buf.truncate(nu);
                    break Value::bytes(&buf);
                }
                cap = nu;
            }
        }
        // ── HTML / Hiccup ───────────────────────────────────────────────────
        "ec.html/render-hiccup" => {
            let s = crate::html_ec::render_hiccup(rt, &args[0])?;
            Value::string(&s)
        }
        "ec.html/realize-tree" => crate::html_ec::realize_tree(rt, &args[0])?,
        "ec.html/escape" => Value::string(&crate::html_ec::escape_html(&value_to_string_loose(&args[0]))),
        "ec.data.codec.json/encode" => Value::string(&json_encode(&args[0])?),
        // ── Binary ETF & Bytes ──────────────────────────────────────────────
        "ec.data.bytes/term-encode" => {
            let mut out = vec![131u8];
            etf_encode_term(&args[0], &mut out);
            Value::bytes(&out)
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
        "ec.data.bytes/valid-utf8?" => Value::bool(std::str::from_utf8(&value_bytes(&args[0])).is_ok()),
        "ec.data.bytes/len" => Value::int(value_bytes(&args[0]).len() as i64),
        "ec.io.crypto/sha256" => Value::bytes(&crate::digest::Sha256::digest(&value_bytes(&args[0]))),
        "ec.io.crypto/hex-encode" => Value::string(&crate::digest::hex_encode(&value_bytes(&args[0]), true)),
        "ec.io.crypto/b64-encode" => Value::string(&b64_encode(&value_bytes(&args[0]))),
        "ec.io.crypto/b64-decode" => Value::bytes(&b64_decode(&value_to_string_loose(&args[0]))?),
        // ── String Primitives (`ec.str/*`) ──────────────────────────────────
        "ec.str/split" => {
            let s = value_to_string_loose(&args[0]);
            let sep = value_to_string_loose(&args[1]);
            let parts: Vec<Value> = if sep.is_empty() {
                s.chars().map(|c| Value::string(&c.to_string())).collect()
            } else {
                s.split(&sep).map(Value::string).collect()
            };
            Value::vec(parts)
        }
        "ec.str/join" => {
            let (sep, coll) = if args.len() >= 2 {
                (value_to_string_loose(&args[0]), &args[1])
            } else {
                (String::new(), &args[0])
            };
            let mut parts = Vec::new();
            let mut cur = coll.clone();
            if let Some(h) = cur.as_heap() {
                if let HeapPayload::Vec(xs) = &h.payload {
                    for x in xs {
                        parts.push(value_to_string_loose(x));
                    }
                    cur = Value::nil();
                }
            }
            while let Some(h) = cur.as_heap() {
                if let HeapPayload::Cons(hd, tl) = &h.payload {
                    parts.push(value_to_string_loose(hd));
                    cur = tl.clone();
                    continue;
                }
                break;
            }
            Value::string(&parts.join(&sep))
        }
        "ec.str/trim" => Value::string(value_to_string_loose(&args[0]).trim()),
        "ec.str/lower" => Value::string(&value_to_string_loose(&args[0]).to_lowercase()),
        "ec.str/upper" => Value::string(&value_to_string_loose(&args[0]).to_uppercase()),
        "ec.str/replace" => {
            let s = value_to_string_loose(&args[0]);
            let from = value_to_string_loose(&args[1]);
            let to = value_to_string_loose(&args[2]);
            Value::string(&s.replace(&from, &to))
        }
        "ec.str/starts-with?" => Value::bool(
            value_to_string_loose(&args[0]).starts_with(&value_to_string_loose(&args[1])),
        ),
        "ec.str/ends-with?" => Value::bool(
            value_to_string_loose(&args[0]).ends_with(&value_to_string_loose(&args[1])),
        ),
        "ec.str/contains?" => Value::bool(
            value_to_string_loose(&args[0]).contains(&value_to_string_loose(&args[1])),
        ),
        "ec.str/subs" => {
            let s = value_to_string_loose(&args[0]);
            let chars: Vec<char> = s.chars().collect();
            let start = args.get(1).and_then(|v| v.as_int()).unwrap_or(0).max(0) as usize;
            let end = args
                .get(2)
                .and_then(|v| v.as_int())
                .map(|n| n.max(0) as usize)
                .unwrap_or(chars.len())
                .min(chars.len());
            if start >= end {
                Value::string("")
            } else {
                let sub: String = chars[start..end].iter().collect();
                Value::string(&sub)
            }
        }
        "ec.str/byte-size" => Value::int(value_to_string_loose(&args[0]).len() as i64),
        "ec.str/blank?" => Value::bool(value_to_string_loose(&args[0]).trim().is_empty()),
        "ec.str/parse-int" => {
            let s = value_to_string_loose(&args[0]);
            let trimmed = s.trim();
            match trimmed.parse::<i64>() {
                Ok(n) => Value::vec(vec![Value::int(n), Value::string("")]),
                Err(_) => Value::nil(),
            }
        }
        "ec.str/parse-float" => {
            let s = value_to_string_loose(&args[0]);
            let trimmed = s.trim();
            match trimmed.parse::<f64>() {
                Ok(f) => Value::vec(vec![Value::float(f), Value::string("")]),
                Err(_) => Value::nil(),
            }
        }
        // ── Time ────────────────────────────────────────────────────────────
        "ec.lang.time/monotonic" => {
            let ms = unsafe { ec_now_ms() };
            let unit = args.get(0).and_then(|v| v.as_atom()).map(atom_name);
            let out = match unit.as_deref() {
                Some("nanosecond") => (ms * 1_000_000.0) as i64,
                Some("microsecond") => (ms * 1_000.0) as i64,
                _ => ms as i64,
            };
            Value::int(out)
        }
        "ec.lang.time/now-ms" => Value::int(unsafe { ec_now_ms() } as i64),
        "ec.sys/platform" => Value::keyword("wasm32-browser"),
        "ec.runtime.process/self" => Value::pid(1),
        "ec.runtime.process/make-ref" => Value::reference(procs().make_ref()),
        "ec.runtime.process/ref?" => Value::bool(args.first().and_then(Value::as_ref_id).is_some()),
        "ec.runtime.process/pid?" => Value::bool(args.first().and_then(Value::as_pid).is_some()),
        _ => return Ok(None),
    };
    Ok(Some(v))
}

pub fn dispatch_browser_web(
    _rt: &mut EvalRuntime,
    name: &str,
    args: &[Value],
) -> Result<Option<Value>, String> {
    match name {
        "ec.ws/send-bin!" => {
            let bytes = value_bytes(&args[0]);
            unsafe {
                ec_ws_send_bin(bytes.as_ptr() as u32, bytes.len() as u32);
            }
            Ok(Some(Value::keyword("ok")))
        }
        _ => Ok(None),
    }
}

// ── 6. WASM C-ABI Entrypoints (Single-Threaded Browser VM Instance) ─────────

thread_local! {
    static RT: RefCell<Option<EvalRuntime>> = const { RefCell::new(None) };
    static LAST_RES: RefCell<Vec<u8>> = const { RefCell::new(Vec::new()) };
}

fn set_last_res(bytes: &[u8]) {
    LAST_RES.with(|r| {
        let mut b = r.borrow_mut();
        b.clear();
        b.extend_from_slice(bytes);
    });
}

static EMBEDDED_CORE_BL: &[u8] = include_bytes!("../../../priv/boot/core.bl");

fn boot_embedded_core(rt: &mut EvalRuntime) {
    let _ = rt.eval_source(b"(ns core)");
    let mut ra = crate::reader::ReaderArena::new();
    if let Ok(forms) = crate::reader::Reader::read_all(EMBEDDED_CORE_BL, &mut ra) {
        let env = crate::macro_eval::EnvFrame::default();
        for fid in &forms {
            let v = EvalRuntime::form_to_value(EMBEDDED_CORE_BL, &ra, *fid);
            let _ = rt.eval_val(&v, &env);
        }
    }
    let _ = rt.eval_source(b"(ns user)");
}

fn with_rt<R, F: FnOnce(&mut EvalRuntime) -> R>(f: F) -> R {
    RT.with(|cell| {
        let mut opt = cell.borrow_mut();
        if opt.is_none() {
            let mut rt = EvalRuntime::new(true);
            boot_embedded_core(&mut rt);
            *opt = Some(rt);
        }
        f(opt.as_mut().unwrap())
    })
}

#[no_mangle]
pub extern "C" fn ec_alloc(len: usize) -> *mut u8 {
    let mut v = Vec::<u8>::with_capacity(len);
    let ptr = v.as_mut_ptr();
    std::mem::forget(v);
    ptr
}

#[no_mangle]
pub extern "C" fn ec_free(ptr: *mut u8, len: usize) {
    if !ptr.is_null() && len > 0 {
        unsafe {
            let _ = Vec::from_raw_parts(ptr, 0, len);
        }
    }
}

#[no_mangle]
pub extern "C" fn ec_res_ptr() -> *const u8 {
    LAST_RES.with(|r| r.borrow().as_ptr())
}

#[no_mangle]
pub extern "C" fn ec_res_len() -> usize {
    LAST_RES.with(|r| r.borrow().len())
}

/// Load and evaluate Enchant source text (`.ec` / `.bl`) into the browser VM.
/// Returns `0` on success, `-1` on error (error text stored in `ec_res_ptr/len`).
#[no_mangle]
pub extern "C" fn ec_boot_source(ptr: *const u8, len: usize) -> i32 {
    let bytes = unsafe { std::slice::from_raw_parts(ptr, len) };
    with_rt(|rt| match rt.eval_source(bytes) {
        Ok(v) => {
            let s = format!("{}", v);
            set_last_res(s.as_bytes());
            0
        }
        Err(e) => {
            host_log(&format!("[enchant-wasm] boot_source error: {}", e));
            set_last_res(e.as_bytes());
            -1
        }
    })
}

/// Boot a precompiled `ECIMG002` binary snapshot directly into the browser VM!
#[no_mangle]
pub extern "C" fn ec_boot_ecimg(ptr: *const u8, len: usize) -> i32 {
    let bytes = unsafe { std::slice::from_raw_parts(ptr, len) };
    match crate::ecimg::load_ecimg(bytes) {
        Ok(loaded_rt) => {
            RT.with(|cell| {
                *cell.borrow_mut() = Some(loaded_rt);
            });
            set_last_res(b"ok");
            0
        }
        Err(e) => {
            host_log(&format!("[enchant-wasm] boot_ecimg error: {}", e));
            set_last_res(e.as_bytes());
            -1
        }
    }
}

/// Evaluate an Enchant expression and return UTF-8 printed value in `ec_res_ptr/len`.
#[no_mangle]
pub extern "C" fn ec_eval(ptr: *const u8, len: usize) -> i32 {
    ec_boot_source(ptr, len)
}

/// Dispatch a browser DOM event into `(ui.render.web.browser/on-dom-event! kind term value)`.
#[no_mangle]
pub extern "C" fn ec_on_dom_event(
    kind_ptr: *const u8,
    kind_len: usize,
    term_ptr: *const u8,
    term_len: usize,
    val_ptr: *const u8,
    val_len: usize,
) -> i32 {
    let kind = String::from_utf8_lossy(unsafe { std::slice::from_raw_parts(kind_ptr, kind_len) }).into_owned();
    let term = String::from_utf8_lossy(unsafe { std::slice::from_raw_parts(term_ptr, term_len) }).into_owned();
    let val = String::from_utf8_lossy(unsafe { std::slice::from_raw_parts(val_ptr, val_len) }).into_owned();
    with_rt(|rt| {
        let Some(handler) = rt.global_get("ui.render.web.browser/on-dom-event!") else {
            set_last_res(b"no ui.render.web.browser/on-dom-event!");
            return -1;
        };
        match rt.apply_value(
            &handler,
            &[Value::keyword(&kind), Value::string(&term), Value::string(&val)],
        ) {
            Ok(v) => {
                set_last_res(format!("{}", v).as_bytes());
                0
            }
            Err(e) => {
                host_log(&format!("[enchant-wasm] on-dom-event! error: {}", e));
                set_last_res(e.as_bytes());
                -1
            }
        }
    })
}

/// Dispatch a raw binary WebSocket frame (ETF datom delta) into `(ui.render.web.browser/on-ws-bin! bytes)`.
#[no_mangle]
pub extern "C" fn ec_on_ws_bin(ptr: *const u8, len: usize) -> i32 {
    let raw = unsafe { std::slice::from_raw_parts(ptr, len) };
    let val = Value::bytes(raw);
    with_rt(|rt| {
        let Some(handler) = rt.global_get("ui.render.web.browser/on-ws-bin!") else {
            set_last_res(b"no ui.render.web.browser/on-ws-bin!");
            return -1;
        };
        match rt.apply_value(&handler, &[val]) {
            Ok(v) => {
                set_last_res(format!("{}", v).as_bytes());
                0
            }
            Err(e) => {
                host_log(&format!("[enchant-wasm] on-ws-bin! error: {}", e));
                set_last_res(e.as_bytes());
                -1
            }
        }
    })
}

/// Dispatch WebSocket connection status into `(ui.render.web.browser/on-ws-state! connected?)`.
#[no_mangle]
pub extern "C" fn ec_on_ws_state(connected: u32) -> i32 {
    with_rt(|rt| {
        let Some(handler) = rt.global_get("ui.render.web.browser/on-ws-state!") else {
            return 0;
        };
        match rt.apply_value(&handler, &[Value::bool(connected != 0)]) {
            Ok(_) => 0,
            Err(e) => {
                host_log(&format!("[enchant-wasm] on-ws-state! error: {}", e));
                set_last_res(e.as_bytes());
                -1
            }
        }
    })
}
