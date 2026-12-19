// Native rationale: minimal zero-crate `dlopen` C-ABI shim for `libtree-sitter.so`
// and prebuilt language grammar `.so`s (`tree_sitter_<lang>`). Exposes ONLY raw
// `load-lib!`, `load-grammar!`, `parse`, `query`, and multi-core `query-batch`
// (using stdlib `std::thread::scope` because Tree-sitter parsers are thread-local
// C structs that execute in parallel without touching Enchant's single-threaded
// `Value` heap); all language rules, outlines, call/import graphs, and edits live
// in pure Enchant (`packages/dev/src/source/treesitter.ec`).

#![allow(non_camel_case_types)]

use crate::host_ec::value_to_string_loose;
use crate::value::{HeapPayload, Value};
use std::collections::HashMap;
use std::ffi::{CStr, CString};
use std::os::raw::{c_char, c_int, c_void};
use std::sync::{OnceLock, RwLock};

#[cfg(unix)]
const RTLD_LAZY: c_int = 1;
#[cfg(unix)]
const RTLD_LOCAL: c_int = 0;

#[cfg(unix)]
extern "C" {
    fn dlopen(filename: *const c_char, flags: c_int) -> *mut c_void;
    fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;
}

#[repr(C)]
#[derive(Clone, Copy)]
struct TSPoint { row: u32, column: u32 }

#[repr(C)]
#[derive(Clone, Copy)]
struct TSNode { context: [u32; 4], id: *const c_void, tree: *const c_void }

#[repr(C)]
#[derive(Clone, Copy)]
struct TSQueryCapture { node: TSNode, index: u32 }

#[repr(C)]
#[derive(Clone, Copy)]
struct TSQueryMatch {
    id: u32,
    pattern_index: u16,
    capture_count: u16,
    captures: *const TSQueryCapture,
}

struct TsApi {
    lib_path: String,
    _handle: usize,
    parser_new: unsafe extern "C" fn() -> *mut c_void,
    parser_delete: unsafe extern "C" fn(*mut c_void),
    parser_set_language: unsafe extern "C" fn(*mut c_void, *const c_void) -> bool,
    parser_parse_string: unsafe extern "C" fn(*mut c_void, *const c_void, *const c_char, u32) -> *mut c_void,
    tree_delete: unsafe extern "C" fn(*mut c_void),
    tree_root_node: unsafe extern "C" fn(*const c_void) -> TSNode,
    node_type: unsafe extern "C" fn(TSNode) -> *const c_char,
    node_is_named: unsafe extern "C" fn(TSNode) -> bool,
    node_is_error: unsafe extern "C" fn(TSNode) -> bool,
    node_is_missing: unsafe extern "C" fn(TSNode) -> bool,
    node_has_error: unsafe extern "C" fn(TSNode) -> bool,
    node_start_byte: unsafe extern "C" fn(TSNode) -> u32,
    node_end_byte: unsafe extern "C" fn(TSNode) -> u32,
    node_start_point: unsafe extern "C" fn(TSNode) -> TSPoint,
    node_end_point: unsafe extern "C" fn(TSNode) -> TSPoint,
    node_child_count: unsafe extern "C" fn(TSNode) -> u32,
    node_child: unsafe extern "C" fn(TSNode, u32) -> TSNode,
    node_field_name_for_child: unsafe extern "C" fn(TSNode, u32) -> *const c_char,
    query_new: unsafe extern "C" fn(*const c_void, *const c_char, u32, *mut u32, *mut u32) -> *mut c_void,
    query_delete: unsafe extern "C" fn(*mut c_void),
    query_capture_name_for_id: unsafe extern "C" fn(*const c_void, u32, *mut u32) -> *const c_char,
    query_cursor_new: unsafe extern "C" fn() -> *mut c_void,
    query_cursor_delete: unsafe extern "C" fn(*mut c_void),
    query_cursor_exec: unsafe extern "C" fn(*mut c_void, *const c_void, TSNode),
    query_cursor_next_match: unsafe extern "C" fn(*mut c_void, *mut TSQueryMatch) -> bool,
}

unsafe impl Send for TsApi {}
unsafe impl Sync for TsApi {}

struct LoadedGrammar { _handle: usize, lang_ptr: usize }
struct TsRegistry { api: Option<TsApi>, grammars: HashMap<String, LoadedGrammar> }

static TS_REG: OnceLock<RwLock<TsRegistry>> = OnceLock::new();

fn registry() -> &'static RwLock<TsRegistry> {
    TS_REG.get_or_init(|| RwLock::new(TsRegistry { api: None, grammars: HashMap::new() }))
}

#[cfg(unix)]
unsafe fn load_sym<T>(h: *mut c_void, name: &str) -> Result<T, String> {
    let cs = CString::new(name).map_err(|_| format!("invalid sym: {}", name))?;
    let p = dlsym(h, cs.as_ptr());
    if p.is_null() { return Err(format!("libtree-sitter missing: {}", name)); }
    Ok(std::mem::transmute_copy(&p))
}

#[cfg(unix)]
fn open_ts_api(explicit: Option<&str>) -> Result<TsApi, String> {
    let mut cands: Vec<String> = Vec::new();
    if let Some(p) = explicit { if !p.is_empty() { cands.push(p.to_string()); } }
    if let Ok(p) = std::env::var("EC_TREESITTER_LIB") { if !p.is_empty() { cands.push(p); } }
    for d in ["libtree-sitter.so.0", "libtree-sitter.so", "libtree-sitter.dylib",
              "/usr/lib/libtree-sitter.so", "/usr/local/lib/libtree-sitter.so"] {
        cands.push(d.to_string());
    }
    for cand in &cands {
        let Ok(cs) = CString::new(cand.as_str()) else { continue };
        let h = unsafe { dlopen(cs.as_ptr(), RTLD_LAZY | RTLD_LOCAL) };
        if h.is_null() { continue; }
        unsafe {
            return Ok(TsApi {
                lib_path: cand.clone(),
                _handle: h as usize,
                parser_new: load_sym(h, "ts_parser_new")?,
                parser_delete: load_sym(h, "ts_parser_delete")?,
                parser_set_language: load_sym(h, "ts_parser_set_language")?,
                parser_parse_string: load_sym(h, "ts_parser_parse_string")?,
                tree_delete: load_sym(h, "ts_tree_delete")?,
                tree_root_node: load_sym(h, "ts_tree_root_node")?,
                node_type: load_sym(h, "ts_node_type")?,
                node_is_named: load_sym(h, "ts_node_is_named")?,
                node_is_error: load_sym(h, "ts_node_is_error")?,
                node_is_missing: load_sym(h, "ts_node_is_missing")?,
                node_has_error: load_sym(h, "ts_node_has_error")?,
                node_start_byte: load_sym(h, "ts_node_start_byte")?,
                node_end_byte: load_sym(h, "ts_node_end_byte")?,
                node_start_point: load_sym(h, "ts_node_start_point")?,
                node_end_point: load_sym(h, "ts_node_end_point")?,
                node_child_count: load_sym(h, "ts_node_child_count")?,
                node_child: load_sym(h, "ts_node_child")?,
                node_field_name_for_child: load_sym(h, "ts_node_field_name_for_child")?,
                query_new: load_sym(h, "ts_query_new")?,
                query_delete: load_sym(h, "ts_query_delete")?,
                query_capture_name_for_id: load_sym(h, "ts_query_capture_name_for_id")?,
                query_cursor_new: load_sym(h, "ts_query_cursor_new")?,
                query_cursor_delete: load_sym(h, "ts_query_cursor_delete")?,
                query_cursor_exec: load_sym(h, "ts_query_cursor_exec")?,
                query_cursor_next_match: load_sym(h, "ts_query_cursor_next_match")?,
            });
        }
    }
    Err("unable to dlopen libtree-sitter.so".into())
}

#[cfg(not(unix))]
fn open_ts_api(_explicit: Option<&str>) -> Result<TsApi, String> { Err("unix required".into()) }

fn ensure_api(explicit: Option<&str>) -> Result<String, String> {
    if explicit.is_none() {
        if let Some(ref api) = registry().read().unwrap().api {
            return Ok(api.lib_path.clone());
        }
    }
    let api = open_ts_api(explicit)?;
    let p = api.lib_path.clone();
    registry().write().unwrap().api = Some(api);
    Ok(p)
}

#[cfg(unix)]
fn load_grammar(lang: &str, so_path: &str, sym_opt: Option<&str>) -> Result<String, String> {
    let cs = CString::new(so_path).map_err(|_| "invalid grammar path")?;
    let h = unsafe { dlopen(cs.as_ptr(), RTLD_LAZY | RTLD_LOCAL) };
    if h.is_null() { return Err(format!("dlopen failed for '{}': {}", lang, so_path)); }
    let norm = lang.replace('-', "_");
    let mut syms = Vec::new();
    if let Some(s) = sym_opt { if !s.is_empty() { syms.push(s.to_string()); } }
    syms.push(format!("tree_sitter_{}", norm));
    for sym in &syms {
        let Ok(scs) = CString::new(sym.as_str()) else { continue };
        let fp = unsafe { dlsym(h, scs.as_ptr()) };
        if !fp.is_null() {
            let f: unsafe extern "C" fn() -> *const c_void = unsafe { std::mem::transmute(fp) };
            let lp = unsafe { f() };
            if !lp.is_null() {
                registry().write().unwrap().grammars.insert(
                    lang.to_string(),
                    LoadedGrammar { _handle: h as usize, lang_ptr: lp as usize },
                );
                return Ok(sym.clone());
            }
        }
    }
    Err(format!("grammar '{}' missing symbol {:?}", lang, syms))
}

#[cfg(not(unix))]
fn load_grammar(_lang: &str, _so: &str, _sym: Option<&str>) -> Result<String, String> { Err("unix required".into()) }

struct ByteToChar { ascii: bool, map: Vec<u32> }
impl ByteToChar {
    fn new(src: &str) -> Self {
        if src.is_ascii() { return Self { ascii: true, map: Vec::new() }; }
        let mut map = vec![0u32; src.len() + 1];
        let mut ci = 0u32;
        for (bi, ch) in src.char_indices() {
            for k in 0..ch.len_utf8() { map[bi + k] = ci; }
            ci += 1;
        }
        map[src.len()] = ci;
        Self { ascii: false, map }
    }
    fn to_char(&self, b: u32) -> i64 {
        let i = b as usize;
        if self.ascii { i as i64 }
        else if i < self.map.len() { self.map[i] as i64 }
        else { *self.map.last().unwrap_or(&0) as i64 }
    }
}

unsafe fn cstr<'a>(p: *const c_char) -> &'a str {
    if p.is_null() { "" } else { CStr::from_ptr(p).to_str().unwrap_or("") }
}

unsafe fn slice_text<'a>(api: &TsApi, n: TSNode, src: &'a str) -> &'a str {
    let s = (api.node_start_byte)(n) as usize;
    let e = (api.node_end_byte)(n) as usize;
    if s <= e && e <= src.len() && src.is_char_boundary(s) && src.is_char_boundary(e) { &src[s..e] } else { "" }
}

fn with_tree<F, R>(lang: &str, src: &str, f: F) -> Result<R, String>
where F: FnOnce(&TsApi, *const c_void, TSNode) -> Result<R, String> {
    let reg = registry().read().unwrap();
    let api = reg.api.as_ref().ok_or("libtree-sitter not loaded")?;
    let lptr = reg.grammars.get(lang).ok_or_else(|| format!("grammar not loaded: {}", lang))?.lang_ptr as *const c_void;
    unsafe {
        let p = (api.parser_new)();
        if p.is_null() || !(api.parser_set_language)(p, lptr) {
            if !p.is_null() { (api.parser_delete)(p); }
            return Err(format!("ts_parser_set_language failed for '{}'", lang));
        }
        let t = (api.parser_parse_string)(p, std::ptr::null(), src.as_ptr() as *const c_char, src.len() as u32);
        if t.is_null() { (api.parser_delete)(p); return Err("ts_parser_parse_string failed".into()); }
        let res = f(api, lptr, (api.tree_root_node)(t));
        (api.tree_delete)(t);
        (api.parser_delete)(p);
        res
    }
}

fn ts_parse(lang: &str, src: &str, max_depth: usize, max_nodes: usize) -> Result<Value, String> {
    with_tree(lang, src, |api, _, root| {
        let b2c = ByteToChar::new(src);
        let (mut nodes, mut errs) = (Vec::new(), Vec::new());
        fn walk(api: &TsApi, n: TSNode, pid: i64, field: Option<&str>, depth: usize, md: usize, mn: usize,
                b2c: &ByteToChar, src: &str, nodes: &mut Vec<Value>, errs: &mut Vec<Value>) -> Option<i64> {
            if nodes.len() >= mn || depth > md { return None; }
            unsafe {
                let id = nodes.len() as i64;
                let (sb, eb) = ((api.node_start_byte)(n), (api.node_end_byte)(n));
                let (sp, ep) = ((api.node_start_point)(n), (api.node_end_point)(n));
                let (is_e, is_m) = ((api.node_is_error)(n), (api.node_is_missing)(n));
                nodes.push(Value::nil());
                let mut kids = Vec::new();
                if depth < md {
                    for i in 0..(api.node_child_count)(n) {
                        let c = (api.node_child)(n, i);
                        if (api.node_is_named)(c) || (api.node_is_error)(c) || (api.node_is_missing)(c) {
                            let fp = (api.node_field_name_for_child)(n, i);
                            let fl = if fp.is_null() { None } else { Some(cstr(fp)) };
                            if let Some(cid) = walk(api, c, id, fl, depth + 1, md, mn, b2c, src, nodes, errs) {
                                kids.push(Value::int(cid));
                            }
                        }
                    }
                }
                let mut m = Value::empty_map()
                    .map_assoc(Value::keyword("id"), Value::int(id))
                    .map_assoc(Value::keyword("type"), Value::string(cstr((api.node_type)(n))))
                    .map_assoc(Value::keyword("start"), Value::int(b2c.to_char(sb)))
                    .map_assoc(Value::keyword("end"), Value::int(b2c.to_char(eb)))
                    .map_assoc(Value::keyword("line"), Value::int(sp.row as i64 + 1))
                    .map_assoc(Value::keyword("col"), Value::int(sp.column as i64 + 1))
                    .map_assoc(Value::keyword("end-line"), Value::int(ep.row as i64 + 1))
                    .map_assoc(Value::keyword("parent"), if pid < 0 { Value::nil() } else { Value::int(pid) })
                    .map_assoc(Value::keyword("children"), Value::vec(kids));
                if let Some(f) = field { m = m.map_assoc(Value::keyword("field"), Value::string(f)); }
                if is_e { m = m.map_assoc(Value::keyword("error?"), Value::bool(true)); }
                if is_m { m = m.map_assoc(Value::keyword("missing?"), Value::bool(true)); }
                nodes[id as usize] = m;
                if is_e || is_m {
                    let t = slice_text(api, n, src);
                    let short = if t.len() > 80 { &t[..t.floor_char_boundary(80)] } else { t };
                    errs.push(Value::empty_map()
                        .map_assoc(Value::keyword("line"), Value::int(sp.row as i64 + 1))
                        .map_assoc(Value::keyword("col"), Value::int(sp.column as i64 + 1))
                        .map_assoc(Value::keyword("start"), Value::int(b2c.to_char(sb)))
                        .map_assoc(Value::keyword("end"), Value::int(b2c.to_char(eb)))
                        .map_assoc(Value::keyword("missing?"), Value::bool(is_m))
                        .map_assoc(Value::keyword("text"), Value::string(short)));
                }
                Some(id)
            }
        }
        walk(api, root, -1, None, 0, max_depth, max_nodes, &b2c, src, &mut nodes, &mut errs);
        Ok(Value::empty_map()
            .map_assoc(Value::keyword("ok"), Value::bool(true))
            .map_assoc(Value::keyword("lang"), Value::string(lang))
            .map_assoc(Value::keyword("has-error?"), Value::bool(unsafe { (api.node_has_error)(root) }))
            .map_assoc(Value::keyword("count"), Value::int(nodes.len() as i64))
            .map_assoc(Value::keyword("nodes"), Value::vec(nodes))
            .map_assoc(Value::keyword("errors"), Value::vec(errs)))
    })
}

struct RawCapture {
    name: String,
    node_type: String,
    start: i64,
    end: i64,
    line: i64,
    col: i64,
    end_line: i64,
    text: String,
}

struct RawMatch {
    pattern: i64,
    captures: Vec<RawCapture>,
}

struct RawQueryResult {
    lang: String,
    has_error: bool,
    matches: Vec<RawMatch>,
}

fn ts_query_raw(lang: &str, src: &str, scm: &str, max_matches: usize) -> Result<RawQueryResult, String> {
    with_tree(lang, src, |api, lptr, root| {
        let b2c = ByteToChar::new(src);
        unsafe {
            let (mut eo, mut et) = (0u32, 0u32);
            let q = (api.query_new)(lptr, scm.as_ptr() as *const c_char, scm.len() as u32, &mut eo, &mut et);
            if q.is_null() { return Err(format!("TSQuery error (code {}) at byte {}", et, eo)); }
            let cur = (api.query_cursor_new)();
            (api.query_cursor_exec)(cur, q, root);
            let mut out = Vec::new();
            let mut m = TSQueryMatch { id: 0, pattern_index: 0, capture_count: 0, captures: std::ptr::null() };
            while out.len() < max_matches && (api.query_cursor_next_match)(cur, &mut m) {
                let mut caps = Vec::new();
                if !m.captures.is_null() && m.capture_count > 0 {
                    for cap in std::slice::from_raw_parts(m.captures, m.capture_count as usize) {
                        let mut clen = 0u32;
                        let cp = (api.query_capture_name_for_id)(q, cap.index, &mut clen);
                        let cname = if cp.is_null() { "" } else {
                            std::str::from_utf8(std::slice::from_raw_parts(cp as *const u8, clen as usize)).unwrap_or("")
                        };
                        let (sb, eb) = ((api.node_start_byte)(cap.node), (api.node_end_byte)(cap.node));
                        let (sp, ep) = ((api.node_start_point)(cap.node), (api.node_end_point)(cap.node));
                        let t = slice_text(api, cap.node, src);
                        let short = if t.len() > 240 { &t[..t.floor_char_boundary(240)] } else { t };
                        caps.push(RawCapture {
                            name: cname.to_string(),
                            node_type: cstr((api.node_type)(cap.node)).to_string(),
                            start: b2c.to_char(sb),
                            end: b2c.to_char(eb),
                            line: sp.row as i64 + 1,
                            col: sp.column as i64 + 1,
                            end_line: ep.row as i64 + 1,
                            text: short.to_string(),
                        });
                    }
                }
                out.push(RawMatch { pattern: m.pattern_index as i64, captures: caps });
            }
            let has_err = (api.node_has_error)(root);
            (api.query_cursor_delete)(cur);
            (api.query_delete)(q);
            Ok(RawQueryResult { lang: lang.to_string(), has_error: has_err, matches: out })
        }
    })
}

fn raw_query_to_value(res: Result<RawQueryResult, String>) -> Value {
    match res {
        Ok(r) => {
            let mut out = Vec::with_capacity(r.matches.len());
            for m in r.matches {
                let mut caps = Vec::with_capacity(m.captures.len());
                for c in m.captures {
                    caps.push(Value::empty_map()
                        .map_assoc(Value::keyword("name"), Value::string(&c.name))
                        .map_assoc(Value::keyword("type"), Value::string(&c.node_type))
                        .map_assoc(Value::keyword("start"), Value::int(c.start))
                        .map_assoc(Value::keyword("end"), Value::int(c.end))
                        .map_assoc(Value::keyword("line"), Value::int(c.line))
                        .map_assoc(Value::keyword("col"), Value::int(c.col))
                        .map_assoc(Value::keyword("end-line"), Value::int(c.end_line))
                        .map_assoc(Value::keyword("text"), Value::string(&c.text)));
                }
                out.push(Value::empty_map()
                    .map_assoc(Value::keyword("pattern"), Value::int(m.pattern))
                    .map_assoc(Value::keyword("captures"), Value::vec(caps)));
            }
            Value::empty_map()
                .map_assoc(Value::keyword("ok"), Value::bool(true))
                .map_assoc(Value::keyword("lang"), Value::string(&r.lang))
                .map_assoc(Value::keyword("has-error?"), Value::bool(r.has_error))
                .map_assoc(Value::keyword("count"), Value::int(out.len() as i64))
                .map_assoc(Value::keyword("matches"), Value::vec(out))
        }
        Err(e) => Value::empty_map()
            .map_assoc(Value::keyword("ok"), Value::bool(false))
            .map_assoc(Value::keyword("error"), Value::string(&e)),
    }
}

fn ts_query(lang: &str, src: &str, scm: &str, max_matches: usize) -> Result<Value, String> {
    ts_query_raw(lang, src, scm, max_matches).map(|r| raw_query_to_value(Ok(r)))
}

fn ts_query_batch(items: Vec<(String, String, String, usize)>) -> Value {
    let n = items.len();
    if n == 0 {
        return Value::vec(Vec::new());
    }
    let threads = std::thread::available_parallelism()
        .map(|p| p.get())
        .unwrap_or(4)
        .min(8)
        .min(n);
    if threads <= 1 || n < 4 {
        let vals: Vec<Value> = items
            .into_iter()
            .map(|(l, s, q, m)| raw_query_to_value(ts_query_raw(&l, &s, &q, m)))
            .collect();
        return Value::vec(vals);
    }
    let chunk_size = (n + threads - 1) / threads;
    let raw_results: Vec<Result<RawQueryResult, String>> = std::thread::scope(|scope| {
        let mut handles = Vec::with_capacity(threads);
        for chunk in items.chunks(chunk_size) {
            handles.push(scope.spawn(move || {
                chunk
                    .iter()
                    .map(|(l, s, q, m)| ts_query_raw(l, s, q, *m))
                    .collect::<Vec<_>>()
            }));
        }
        let mut flat = Vec::with_capacity(n);
        for h in handles {
            match h.join() {
                Ok(part) => flat.extend(part),
                Err(_) => flat.push(Err("tree-sitter worker thread panicked".into())),
            }
        }
        flat
    });
    Value::vec(raw_results.into_iter().map(raw_query_to_value).collect())
}

pub fn dispatch(name: &str, args: &[Value]) -> Result<Option<Value>, String> {
    if !name.starts_with("ec.ts/") { return Ok(None); }
    let val = match name {
        "ec.ts/load-lib!" => match ensure_api(args.first().map(value_to_string_loose).as_deref()) {
            Ok(lib) => Value::empty_map().map_assoc(Value::keyword("ok"), Value::bool(true)).map_assoc(Value::keyword("lib"), Value::string(&lib)),
            Err(e) => Value::empty_map().map_assoc(Value::keyword("ok"), Value::bool(false)).map_assoc(Value::keyword("error"), Value::string(&e)),
        },
        "ec.ts/available?" => Value::bool(ensure_api(args.first().map(value_to_string_loose).as_deref()).is_ok()),
        "ec.ts/load-grammar!" => {
            if args.len() < 2 { return Err("ec.ts/load-grammar! expects (lang so-path [symbol])".into()); }
            let (lang, so, sym) = (value_to_string_loose(&args[0]), value_to_string_loose(&args[1]), args.get(2).map(value_to_string_loose));
            let _ = ensure_api(None);
            match load_grammar(&lang, &so, sym.as_deref()) {
                Ok(s) => Value::empty_map().map_assoc(Value::keyword("ok"), Value::bool(true)).map_assoc(Value::keyword("lang"), Value::string(&lang)).map_assoc(Value::keyword("symbol"), Value::string(&s)).map_assoc(Value::keyword("path"), Value::string(&so)),
                Err(e) => Value::empty_map().map_assoc(Value::keyword("ok"), Value::bool(false)).map_assoc(Value::keyword("error"), Value::string(&e)),
            }
        }
        "ec.ts/grammars" => {
            let mut ks: Vec<String> = registry().read().unwrap().grammars.keys().cloned().collect();
            ks.sort();
            Value::vec(ks.into_iter().map(|s| Value::string(&s)).collect())
        }
        "ec.ts/parse" => {
            if args.len() < 2 { return Err("ec.ts/parse expects (lang src [max-depth] [max-nodes])".into()); }
            ts_parse(&value_to_string_loose(&args[0]), &value_to_string_loose(&args[1]),
                     args.get(2).and_then(|v| v.as_int()).unwrap_or(64).max(1) as usize,
                     args.get(3).and_then(|v| v.as_int()).unwrap_or(20_000).max(1) as usize)?
        }
        "ec.ts/query" => {
            if args.len() < 3 { return Err("ec.ts/query expects (lang src scm-query [max-matches])".into()); }
            ts_query(&value_to_string_loose(&args[0]), &value_to_string_loose(&args[1]), &value_to_string_loose(&args[2]),
                     args.get(3).and_then(|v| v.as_int()).unwrap_or(2000).max(1) as usize)?
        }
        "ec.ts/query-batch" => {
            if args.is_empty() { return Err("ec.ts/query-batch expects ([[lang src scm max-matches] ...])".into()); }
            let Some(HeapPayload::Vec(vec_items)) = args[0].payload_ref() else {
                return Err("ec.ts/query-batch expects a vector of [lang src scm max-matches]".into());
            };
            let mut items = Vec::with_capacity(vec_items.len());
            for row in vec_items.iter() {
                let Some(HeapPayload::Vec(parts)) = row.payload_ref() else {
                    return Err("ec.ts/query-batch entry must be a vector".into());
                };
                if parts.len() < 3 {
                    return Err("ec.ts/query-batch entry requires [lang src scm [max-matches]]".into());
                }
                items.push((
                    value_to_string_loose(&parts[0]),
                    value_to_string_loose(&parts[1]),
                    value_to_string_loose(&parts[2]),
                    parts.get(3).and_then(|v| v.as_int()).unwrap_or(8000).max(1) as usize,
                ));
            }
            ts_query_batch(items)
        }
        _ => return Ok(None),
    };
    Ok(Some(val))
}
