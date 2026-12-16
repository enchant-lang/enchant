// Native rationale: dynamic dlopen C-ABI bridge to `libtree-sitter.so` and any
// prebuilt Tree-sitter grammar shared object (`tree_sitter_<lang>`) so Enchant
// can parse, outline, extract call/import graphs, detect syntax errors, and run
// S-expression TSQuery patterns on 100+ languages at C speed with zero
// compile-time grammar bloat or external Cargo crates.

#![allow(non_camel_case_types)]

use crate::host_ec::value_to_string_loose;
use crate::value::Value;
use std::collections::{HashMap, HashSet};
use std::ffi::{CStr, CString};
use std::os::raw::{c_char, c_int, c_void};
use std::sync::{Mutex, OnceLock, RwLock};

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
#[derive(Clone, Copy, Debug)]
struct TSPoint {
    row: u32,
    column: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Debug)]
struct TSNode {
    context: [u32; 4],
    id: *const c_void,
    tree: *const c_void,
}

#[repr(C)]
#[derive(Clone, Copy, Debug)]
struct TSQueryCapture {
    node: TSNode,
    index: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Debug)]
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
    node_child_by_field_name: unsafe extern "C" fn(TSNode, *const c_char, u32) -> TSNode,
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

struct LoadedGrammar {
    _handle: usize,
    lang_ptr: usize,
    so_path: String,
    symbol: String,
}

struct TsRegistry {
    api: Option<TsApi>,
    grammars: HashMap<String, LoadedGrammar>,
}

static TS_REG: OnceLock<RwLock<TsRegistry>> = OnceLock::new();
static TS_PARSE_LOCK: OnceLock<Mutex<()>> = OnceLock::new();

fn registry() -> &'static RwLock<TsRegistry> {
    TS_REG.get_or_init(|| {
        RwLock::new(TsRegistry {
            api: None,
            grammars: HashMap::new(),
        })
    })
}

fn parse_lock() -> &'static Mutex<()> {
    TS_PARSE_LOCK.get_or_init(|| Mutex::new(()))
}

#[cfg(unix)]
unsafe fn load_sym<T>(handle: *mut c_void, name: &str) -> Result<T, String> {
    let cs = CString::new(name).map_err(|_| format!("invalid symbol name: {}", name))?;
    let p = dlsym(handle, cs.as_ptr());
    if p.is_null() {
        return Err(format!("libtree-sitter missing symbol: {}", name));
    }
    Ok(std::mem::transmute_copy(&p))
}

#[cfg(unix)]
fn try_open_ts_api(explicit: Option<&str>) -> Result<TsApi, String> {
    let mut candidates: Vec<String> = Vec::new();
    if let Some(p) = explicit {
        if !p.is_empty() {
            candidates.push(p.to_string());
        }
    }
    if let Ok(env_p) = std::env::var("EC_TREESITTER_LIB") {
        if !env_p.is_empty() {
            candidates.push(env_p);
        }
    }
    candidates.push("libtree-sitter.so.0".to_string());
    candidates.push("libtree-sitter.so".to_string());
    candidates.push("libtree-sitter.dylib".to_string());
    candidates.push("/usr/lib/libtree-sitter.so".to_string());
    candidates.push("/usr/local/lib/libtree-sitter.so".to_string());

    for cand in &candidates {
        let Ok(cs) = CString::new(cand.as_str()) else { continue };
        let h = unsafe { dlopen(cs.as_ptr(), RTLD_LAZY | RTLD_LOCAL) };
        if h.is_null() {
            continue;
        }
        unsafe {
            let api = TsApi {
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
                node_child_by_field_name: load_sym(h, "ts_node_child_by_field_name")?,
                query_new: load_sym(h, "ts_query_new")?,
                query_delete: load_sym(h, "ts_query_delete")?,
                query_capture_name_for_id: load_sym(h, "ts_query_capture_name_for_id")?,
                query_cursor_new: load_sym(h, "ts_query_cursor_new")?,
                query_cursor_delete: load_sym(h, "ts_query_cursor_delete")?,
                query_cursor_exec: load_sym(h, "ts_query_cursor_exec")?,
                query_cursor_next_match: load_sym(h, "ts_query_cursor_next_match")?,
            };
            return Ok(api);
        }
    }
    Err("unable to dlopen libtree-sitter.so (pass path to ec.ts/load-lib! or set EC_TREESITTER_LIB)".into())
}

#[cfg(not(unix))]
fn try_open_ts_api(_explicit: Option<&str>) -> Result<TsApi, String> {
    Err("tree-sitter dlopen bridge requires unix".into())
}

fn ensure_api(explicit: Option<&str>) -> Result<String, String> {
    {
        let r = registry().read().unwrap();
        if let Some(ref api) = r.api {
            if explicit.is_none() {
                return Ok(api.lib_path.clone());
            }
        }
    }
    let api = try_open_ts_api(explicit)?;
    let p = api.lib_path.clone();
    let mut w = registry().write().unwrap();
    if w.api.is_none() || explicit.is_some() {
        w.api = Some(api);
    }
    Ok(p)
}

#[cfg(unix)]
fn load_grammar_impl(lang: &str, so_path: &str, sym_override: Option<&str>) -> Result<String, String> {
    let cs = CString::new(so_path).map_err(|_| "invalid grammar path")?;
    let h = unsafe { dlopen(cs.as_ptr(), RTLD_LAZY | RTLD_LOCAL) };
    if h.is_null() {
        return Err(format!("dlopen failed for grammar '{}': {}", lang, so_path));
    }
    let norm = lang.replace('-', "_");
    let mut sym_cands: Vec<String> = Vec::new();
    if let Some(s) = sym_override {
        if !s.is_empty() {
            sym_cands.push(s.to_string());
        }
    }
    sym_cands.push(format!("tree_sitter_{}", norm));
    // Common alias conventions
    if norm == "ts" {
        sym_cands.push("tree_sitter_typescript".to_string());
    } else if norm == "js" {
        sym_cands.push("tree_sitter_javascript".to_string());
    } else if norm == "py" {
        sym_cands.push("tree_sitter_python".to_string());
    } else if norm == "rs" {
        sym_cands.push("tree_sitter_rust".to_string());
    }
    for sym in &sym_cands {
        let Ok(scs) = CString::new(sym.as_str()) else { continue };
        let fptr = unsafe { dlsym(h, scs.as_ptr()) };
        if !fptr.is_null() {
            let lang_fn: unsafe extern "C" fn() -> *const c_void = unsafe { std::mem::transmute(fptr) };
            let lptr = unsafe { lang_fn() };
            if !lptr.is_null() {
                let mut w = registry().write().unwrap();
                w.grammars.insert(
                    lang.to_string(),
                    LoadedGrammar {
                        _handle: h as usize,
                        lang_ptr: lptr as usize,
                        so_path: so_path.to_string(),
                        symbol: sym.clone(),
                    },
                );
                return Ok(sym.clone());
            }
        }
    }
    Err(format!(
        "grammar '{}' at {} did not export any of {:?}",
        lang, so_path, sym_cands
    ))
}

#[cfg(not(unix))]
fn load_grammar_impl(_lang: &str, _so_path: &str, _sym_override: Option<&str>) -> Result<String, String> {
    Err("tree-sitter dlopen bridge requires unix".into())
}

/// Convert UTF-8 byte offsets from Tree-sitter into Enchant codepoint offsets.
struct ByteToChar {
    ascii: bool,
    map: Vec<u32>,
}

impl ByteToChar {
    fn new(src: &str) -> Self {
        if src.is_ascii() {
            Self { ascii: true, map: Vec::new() }
        } else {
            let mut map = vec![0u32; src.len() + 1];
            let mut ci = 0u32;
            for (bi, ch) in src.char_indices() {
                let clen = ch.len_utf8();
                for k in 0..clen {
                    map[bi + k] = ci;
                }
                ci += 1;
            }
            map[src.len()] = ci;
            Self { ascii: false, map }
        }
    }

    #[inline]
    fn to_char(&self, byte_off: u32) -> i64 {
        let b = byte_off as usize;
        if self.ascii {
            b as i64
        } else if b < self.map.len() {
            self.map[b] as i64
        } else {
            *self.map.last().unwrap_or(&0) as i64
        }
    }
}

#[inline]
unsafe fn node_type_str<'a>(api: &TsApi, node: TSNode) -> &'a str {
    let p = (api.node_type)(node);
    if p.is_null() {
        ""
    } else {
        CStr::from_ptr(p).to_str().unwrap_or("")
    }
}

#[inline]
unsafe fn node_field_str<'a>(api: &TsApi, parent: TSNode, idx: u32) -> Option<&'a str> {
    let p = (api.node_field_name_for_child)(parent, idx);
    if p.is_null() {
        None
    } else {
        CStr::from_ptr(p).to_str().ok()
    }
}

#[inline]
unsafe fn child_by_field(api: &TsApi, node: TSNode, field: &str) -> Option<TSNode> {
    let c = (api.node_child_by_field_name)(node, field.as_ptr() as *const c_char, field.len() as u32);
    if c.id.is_null() { None } else { Some(c) }
}

#[inline]
unsafe fn node_text<'a>(api: &TsApi, node: TSNode, src: &'a str) -> &'a str {
    let s = (api.node_start_byte)(node) as usize;
    let e = (api.node_end_byte)(node) as usize;
    if s <= e && e <= src.len() && src.is_char_boundary(s) && src.is_char_boundary(e) {
        &src[s..e]
    } else {
        ""
    }
}

fn with_parsed_tree<F, R>(lang: &str, src: &str, f: F) -> Result<R, String>
where
    F: FnOnce(&TsApi, *const c_void, TSNode) -> Result<R, String>,
{
    let _g = parse_lock().lock().unwrap();
    let reg = registry().read().unwrap();
    let api = reg
        .api
        .as_ref()
        .ok_or_else(|| "libtree-sitter not loaded (call ec.ts/load-lib! first)".to_string())?;
    let gram = reg
        .grammars
        .get(lang)
        .ok_or_else(|| format!("tree-sitter grammar not loaded for '{}'", lang))?;
    let lptr = gram.lang_ptr as *const c_void;
    unsafe {
        let parser = (api.parser_new)();
        if parser.is_null() {
            return Err("ts_parser_new returned null".into());
        }
        if !(api.parser_set_language)(parser, lptr) {
            (api.parser_delete)(parser);
            return Err(format!("ts_parser_set_language failed for '{}' (ABI mismatch)", lang));
        }
        let tree = (api.parser_parse_string)(
            parser,
            std::ptr::null(),
            src.as_ptr() as *const c_char,
            src.len() as u32,
        );
        if tree.is_null() {
            (api.parser_delete)(parser);
            return Err("ts_parser_parse_string returned null".into());
        }
        let root = (api.tree_root_node)(tree);
        let res = f(api, lptr, root);
        (api.tree_delete)(tree);
        (api.parser_delete)(parser);
        res
    }
}

fn extract_ident_name(api: &TsApi, node: TSNode, src: &str) -> Option<String> {
    unsafe {
        if let Some(nm) = child_by_field(api, node, "name") {
            let t = node_text(api, nm, src).trim();
            if !t.is_empty() {
                return Some(t.to_string());
            }
        }
        if let Some(decl) = child_by_field(api, node, "declarator") {
            let t = node_type_str(api, decl);
            if t.contains("identifier") {
                return Some(node_text(api, decl, src).trim().to_string());
            }
            if let Some(inner) = extract_ident_name(api, decl, src) {
                return Some(inner);
            }
        }
        let n = (api.node_child_count)(node);
        for i in 0..n {
            let c = (api.node_child)(node, i);
            let ct = node_type_str(api, c);
            if matches!(
                ct,
                "identifier"
                    | "type_identifier"
                    | "property_identifier"
                    | "field_identifier"
                    | "shorthand_property_identifier"
            ) {
                let t = node_text(api, c, src).trim();
                if !t.is_empty() {
                    return Some(t.to_string());
                }
            }
        }
        None
    }
}

fn simplify_type_name(s: &str) -> String {
    let trimmed = s.trim();
    let no_gen = trimmed.split('<').next().unwrap_or(trimmed).trim();
    no_gen.rsplit("::").next().unwrap_or(no_gen).trim().to_string()
}

fn classify_decl(api: &TsApi, node: TSNode, src: &str, depth: usize) -> Option<(String, String, bool, Option<TSNode>)> {
    unsafe {
        let kind = node_type_str(api, node);
        let body = child_by_field(api, node, "body");
        match kind {
            // Functions & methods across TS/JS/Python/Rust/Go/C/Java/Ruby/etc.
            "function_declaration" | "generator_function_declaration" | "function_definition"
            | "function_item" | "function_signature_item" | "function_signature" => {
                let nm = extract_ident_name(api, node, src)?;
                Some(("function".into(), nm, false, body))
            }
            "method_definition" | "method_declaration" | "abstract_method_signature"
            | "method_signature" | "method" => {
                let nm = extract_ident_name(api, node, src)?;
                Some(("method".into(), nm, false, body))
            }
            // Classes, interfaces, structs, enums, traits, modules
            "class_declaration" | "abstract_class_declaration" | "class_definition"
            | "class_specifier" | "class" => {
                let nm = extract_ident_name(api, node, src)?;
                Some(("class".into(), nm, true, body))
            }
            "interface_declaration" | "interface_type" => {
                let nm = extract_ident_name(api, node, src)?;
                Some(("interface".into(), nm, true, body))
            }
            "struct_item" | "struct_specifier" => {
                let nm = extract_ident_name(api, node, src)?;
                Some(("struct".into(), nm, true, body))
            }
            "enum_declaration" | "enum_item" | "enum_specifier" => {
                let nm = extract_ident_name(api, node, src)?;
                Some(("enum".into(), nm, true, body))
            }
            "trait_item" => {
                let nm = extract_ident_name(api, node, src)?;
                Some(("trait".into(), nm, true, body))
            }
            "mod_item" | "module" | "namespace_definition" | "internal_module" => {
                let nm = extract_ident_name(api, node, src)?;
                Some(("mod".into(), nm, true, body))
            }
            "impl_item" => {
                let ty = child_by_field(api, node, "type")
                    .map(|n| simplify_type_name(node_text(api, n, src)))
                    .unwrap_or_else(|| "impl".into());
                let tr = child_by_field(api, node, "trait")
                    .map(|n| simplify_type_name(node_text(api, n, src)));
                let label = match tr {
                    Some(t) if !t.is_empty() => format!("{}:{}", ty, t),
                    _ => ty,
                };
                Some(("impl".into(), label, true, body))
            }
            "type_alias_declaration" | "type_item" | "type_spec" => {
                let nm = extract_ident_name(api, node, src)?;
                Some(("type".into(), nm, false, body))
            }
            "const_item" | "static_item" => {
                let nm = extract_ident_name(api, node, src)?;
                Some(("const".into(), nm, false, body))
            }
            "macro_definition" => {
                let nm = extract_ident_name(api, node, src)?;
                Some(("macro".into(), nm, false, body))
            }
            // Top-level JS/TS `const foo = ...` / `let foo = ...` (depth <= 2 for module/export)
            "lexical_declaration" | "variable_declaration" if depth <= 2 => {
                let n = (api.node_child_count)(node);
                for i in 0..n {
                    let c = (api.node_child)(node, i);
                    if node_type_str(api, c) == "variable_declarator" {
                        if let Some(nm) = extract_ident_name(api, c, src) {
                            let val_body = child_by_field(api, c, "value")
                                .and_then(|v| child_by_field(api, v, "body").or(Some(v)));
                            return Some(("const".into(), nm, false, val_body));
                        }
                    }
                }
                None
            }
            // JSON top-level object entries
            "pair" if depth <= 2 => {
                let key = child_by_field(api, node, "key")?;
                let raw = node_text(api, key, src).trim();
                let clean = raw.trim_matches('"').trim_matches('\'');
                if clean.is_empty() {
                    return None;
                }
                let val_n = child_by_field(api, node, "value");
                Some(("json-entry".into(), clean.to_string(), false, val_n))
            }
            _ => None,
        }
    }
}

struct OutlineAcc {
    decls: Vec<Value>,
    imports: Vec<Value>,
    calls: Vec<Value>,
    seen_calls: HashSet<(String, String)>,
    errors: Vec<Value>,
    next_id: i64,
}

fn extract_callee_name(api: &TsApi, node: TSNode, src: &str) -> Option<String> {
    unsafe {
        let target = child_by_field(api, node, "function")
            .or_else(|| child_by_field(api, node, "macro"))
            .or_else(|| child_by_field(api, node, "constructor"))
            .or_else(|| {
                if (api.node_child_count)(node) > 0 {
                    Some((api.node_child)(node, 0))
                } else {
                    None
                }
            })?;
        let raw = node_text(api, target, src).trim();
        if raw.is_empty() || raw.len() > 120 || raw.contains('\n') {
            return None;
        }
        // Keep concise symbol/member form (e.g. `foo`, `self.format`, `Box::new`)
        let clean = raw.split('(').next().unwrap_or(raw).trim();
        if clean.is_empty() { None } else { Some(clean.to_string()) }
    }
}

fn walk_outline(
    api: &TsApi,
    node: TSNode,
    src: &str,
    b2c: &ByteToChar,
    depth: usize,
    containers: &mut Vec<String>,
    current_caller: &str,
    acc: &mut OutlineAcc,
    outer_span: Option<(u32, u32)>,
) {
    unsafe {
        let kind = node_type_str(api, node);
        let is_err = (api.node_is_error)(node);
        let is_miss = (api.node_is_missing)(node);
        if is_err || is_miss {
            let sb = (api.node_start_byte)(node);
            let eb = (api.node_end_byte)(node);
            let sp = (api.node_start_point)(node);
            let snippet = node_text(api, node, src);
            let short = if snippet.len() > 80 { &snippet[..snippet.floor_char_boundary(80)] } else { snippet };
            let mut em = Value::empty_map();
            em = em.map_assoc(Value::keyword("line"), Value::int(sp.row as i64 + 1));
            em = em.map_assoc(Value::keyword("col"), Value::int(sp.column as i64 + 1));
            em = em.map_assoc(Value::keyword("start"), Value::int(b2c.to_char(sb)));
            em = em.map_assoc(Value::keyword("end"), Value::int(b2c.to_char(eb)));
            em = em.map_assoc(Value::keyword("missing?"), Value::bool(is_miss));
            em = em.map_assoc(Value::keyword("text"), Value::string(short));
            acc.errors.push(em);
            return;
        }

        // Unwrap wrappers that own the outer span (Python decorators, TS/JS `export ...`)
        if matches!(kind, "decorated_definition" | "export_statement") {
            let span = outer_span.unwrap_or(((api.node_start_byte)(node), (api.node_end_byte)(node)));
            let n = (api.node_child_count)(node);
            let mut found_inner = false;
            for i in 0..n {
                let c = (api.node_child)(node, i);
                if (api.node_is_named)(c) {
                    let ct = node_type_str(api, c);
                    if ct != "decorator" && ct != "comment" {
                        found_inner = true;
                        walk_outline(api, c, src, b2c, depth + 1, containers, current_caller, acc, Some(span));
                    }
                }
            }
            if found_inner {
                return;
            }
        }

        // Imports / uses
        if matches!(
            kind,
            "import_statement" | "import_from_statement" | "import_declaration" | "use_declaration"
        ) {
            let sp = (api.node_start_point)(node);
            let txt = node_text(api, node, src).trim();
            let short = if txt.len() > 160 { &txt[..txt.floor_char_boundary(160)] } else { txt };
            let mod_name = child_by_field(api, node, "source")
                .or_else(|| child_by_field(api, node, "module_name"))
                .or_else(|| child_by_field(api, node, "path"))
                .or_else(|| child_by_field(api, node, "argument"))
                .map(|m| node_text(api, m, src).trim().trim_matches('"').trim_matches('\'').to_string())
                .unwrap_or_else(|| short.to_string());
            let mut im = Value::empty_map();
            im = im.map_assoc(Value::keyword("module"), Value::string(&mod_name));
            im = im.map_assoc(Value::keyword("text"), Value::string(short));
            im = im.map_assoc(Value::keyword("line"), Value::int(sp.row as i64 + 1));
            acc.imports.push(im);
            return;
        }

        // Calls
        if matches!(kind, "call_expression" | "call" | "macro_invocation" | "method_invocation" | "new_expression") {
            if let Some(callee) = extract_callee_name(api, node, src) {
                let caller_key = if current_caller.is_empty() { "<module>" } else { current_caller };
                let pair = (caller_key.to_string(), callee.clone());
                if acc.seen_calls.insert(pair) {
                    let sp = (api.node_start_point)(node);
                    let mut cm = Value::empty_map();
                    cm = cm.map_assoc(Value::keyword("caller"), Value::string(caller_key));
                    cm = cm.map_assoc(Value::keyword("callee"), Value::string(&callee));
                    cm = cm.map_assoc(Value::keyword("line"), Value::int(sp.row as i64 + 1));
                    acc.calls.push(cm);
                }
            }
        }

        // Declarations
        let mut next_caller = current_caller.to_string();
        let mut pushed_container = false;
        if let Some((dkind, dname, is_container, body_opt)) = classify_decl(api, node, src, depth) {
            let (sb, eb) = outer_span.unwrap_or(((api.node_start_byte)(node), (api.node_end_byte)(node)));
            let sp = (api.node_start_point)(node);
            let ep = (api.node_end_point)(node);
            let qname = if containers.is_empty() {
                dname.clone()
            } else {
                format!("{}.{}", containers.join("."), dname)
            };
            let id = acc.next_id;
            acc.next_id += 1;

            let mut dm = Value::empty_map();
            dm = dm.map_assoc(Value::keyword("id"), Value::int(id));
            dm = dm.map_assoc(Value::keyword("kind"), Value::keyword(&dkind));
            dm = dm.map_assoc(Value::keyword("ts-type"), Value::string(kind));
            dm = dm.map_assoc(Value::keyword("name"), Value::string(&dname));
            dm = dm.map_assoc(Value::keyword("qname"), Value::string(&qname));
            dm = dm.map_assoc(Value::keyword("line"), Value::int(sp.row as i64 + 1));
            dm = dm.map_assoc(Value::keyword("end-line"), Value::int(ep.row as i64 + 1));
            dm = dm.map_assoc(Value::keyword("start"), Value::int(b2c.to_char(sb)));
            dm = dm.map_assoc(Value::keyword("end"), Value::int(b2c.to_char(eb)));
            if let Some(bn) = body_opt {
                dm = dm.map_assoc(Value::keyword("body-start"), Value::int(b2c.to_char((api.node_start_byte)(bn))));
                dm = dm.map_assoc(Value::keyword("body-end"), Value::int(b2c.to_char((api.node_end_byte)(bn))));
            }
            acc.decls.push(dm);
            next_caller = qname;
            if is_container {
                containers.push(dname);
                pushed_container = true;
            }
        }

        let n = (api.node_child_count)(node);
        for i in 0..n {
            let c = (api.node_child)(node, i);
            if (api.node_is_named)(c) || (api.node_is_error)(c) || (api.node_is_missing)(c) {
                walk_outline(api, c, src, b2c, depth + 1, containers, &next_caller, acc, None);
            }
        }
        if pushed_container {
            containers.pop();
        }
    }
}

fn ts_outline(lang: &str, src: &str) -> Result<Value, String> {
    with_parsed_tree(lang, src, |api, _lptr, root| {
        let b2c = ByteToChar::new(src);
        let mut containers = Vec::new();
        let mut acc = OutlineAcc {
            decls: Vec::new(),
            imports: Vec::new(),
            calls: Vec::new(),
            seen_calls: HashSet::new(),
            errors: Vec::new(),
            next_id: 1,
        };
        walk_outline(api, root, src, &b2c, 0, &mut containers, "", &mut acc, None);
        let has_error = unsafe { (api.node_has_error)(root) };
        let mut out = Value::empty_map();
        out = out.map_assoc(Value::keyword("ok"), Value::bool(true));
        out = out.map_assoc(Value::keyword("lang"), Value::string(lang));
        out = out.map_assoc(Value::keyword("engine"), Value::keyword("tree-sitter"));
        out = out.map_assoc(Value::keyword("has-error?"), Value::bool(has_error));
        out = out.map_assoc(Value::keyword("decls"), Value::vec(acc.decls));
        out = out.map_assoc(Value::keyword("imports"), Value::vec(acc.imports));
        out = out.map_assoc(Value::keyword("calls"), Value::vec(acc.calls));
        out = out.map_assoc(Value::keyword("errors"), Value::vec(acc.errors));
        Ok(out)
    })
}

fn ts_parse_ast(lang: &str, src: &str, max_depth: usize, max_nodes: usize) -> Result<Value, String> {
    with_parsed_tree(lang, src, |api, _lptr, root| {
        let b2c = ByteToChar::new(src);
        let mut nodes_out: Vec<Value> = Vec::new();
        let mut errors_out: Vec<Value> = Vec::new();

        fn visit(
            api: &TsApi,
            node: TSNode,
            parent_id: i64,
            field: Option<&str>,
            depth: usize,
            max_depth: usize,
            max_nodes: usize,
            b2c: &ByteToChar,
            src: &str,
            nodes_out: &mut Vec<Value>,
            errors_out: &mut Vec<Value>,
        ) -> Option<i64> {
            if nodes_out.len() >= max_nodes || depth > max_depth {
                return None;
            }
            unsafe {
                let id = nodes_out.len() as i64;
                let sb = (api.node_start_byte)(node);
                let eb = (api.node_end_byte)(node);
                let sp = (api.node_start_point)(node);
                let ep = (api.node_end_point)(node);
                let kind = node_type_str(api, node);
                let is_err = (api.node_is_error)(node);
                let is_miss = (api.node_is_missing)(node);
                // Reserve slot so parent appears before children
                nodes_out.push(Value::nil());
                let mut child_ids: Vec<Value> = Vec::new();
                if depth < max_depth {
                    let n = (api.node_child_count)(node);
                    for i in 0..n {
                        let c = (api.node_child)(node, i);
                        if (api.node_is_named)(c) || (api.node_is_error)(c) || (api.node_is_missing)(c) {
                            let cf = node_field_str(api, node, i);
                            if let Some(cid) = visit(api, c, id, cf, depth + 1, max_depth, max_nodes, b2c, src, nodes_out, errors_out) {
                                child_ids.push(Value::int(cid));
                            }
                        }
                    }
                }
                let mut m = Value::empty_map();
                m = m.map_assoc(Value::keyword("id"), Value::int(id));
                m = m.map_assoc(Value::keyword("type"), Value::string(kind));
                m = m.map_assoc(Value::keyword("start"), Value::int(b2c.to_char(sb)));
                m = m.map_assoc(Value::keyword("end"), Value::int(b2c.to_char(eb)));
                m = m.map_assoc(Value::keyword("line"), Value::int(sp.row as i64 + 1));
                m = m.map_assoc(Value::keyword("col"), Value::int(sp.column as i64 + 1));
                m = m.map_assoc(Value::keyword("end-line"), Value::int(ep.row as i64 + 1));
                m = m.map_assoc(Value::keyword("parent"), if parent_id < 0 { Value::nil() } else { Value::int(parent_id) });
                if let Some(f) = field {
                    m = m.map_assoc(Value::keyword("field"), Value::string(f));
                }
                m = m.map_assoc(Value::keyword("children"), Value::vec(child_ids));
                if is_err {
                    m = m.map_assoc(Value::keyword("error?"), Value::bool(true));
                }
                if is_miss {
                    m = m.map_assoc(Value::keyword("missing?"), Value::bool(true));
                }
                nodes_out[id as usize] = m;
                if is_err || is_miss {
                    let txt = node_text(api, node, src);
                    let short = if txt.len() > 80 { &txt[..txt.floor_char_boundary(80)] } else { txt };
                    let mut em = Value::empty_map();
                    em = em.map_assoc(Value::keyword("id"), Value::int(id));
                    em = em.map_assoc(Value::keyword("line"), Value::int(sp.row as i64 + 1));
                    em = em.map_assoc(Value::keyword("col"), Value::int(sp.column as i64 + 1));
                    em = em.map_assoc(Value::keyword("start"), Value::int(b2c.to_char(sb)));
                    em = em.map_assoc(Value::keyword("end"), Value::int(b2c.to_char(eb)));
                    em = em.map_assoc(Value::keyword("missing?"), Value::bool(is_miss));
                    em = em.map_assoc(Value::keyword("text"), Value::string(short));
                    errors_out.push(em);
                }
                Some(id)
            }
        }

        visit(api, root, -1, None, 0, max_depth, max_nodes, &b2c, src, &mut nodes_out, &mut errors_out);
        let has_error = unsafe { (api.node_has_error)(root) };
        let mut res = Value::empty_map();
        res = res.map_assoc(Value::keyword("ok"), Value::bool(true));
        res = res.map_assoc(Value::keyword("lang"), Value::string(lang));
        res = res.map_assoc(Value::keyword("has-error?"), Value::bool(has_error));
        res = res.map_assoc(Value::keyword("count"), Value::int(nodes_out.len() as i64));
        res = res.map_assoc(Value::keyword("nodes"), Value::vec(nodes_out));
        res = res.map_assoc(Value::keyword("errors"), Value::vec(errors_out));
        Ok(res)
    })
}

fn ts_query(lang: &str, src: &str, scm: &str, max_matches: usize) -> Result<Value, String> {
    with_parsed_tree(lang, src, |api, lptr, root| {
        let b2c = ByteToChar::new(src);
        unsafe {
            let mut err_off: u32 = 0;
            let mut err_type: u32 = 0;
            let q = (api.query_new)(
                lptr,
                scm.as_ptr() as *const c_char,
                scm.len() as u32,
                &mut err_off,
                &mut err_type,
            );
            if q.is_null() {
                return Err(format!(
                    "TSQuery syntax error (code {}) at byte offset {}",
                    err_type, err_off
                ));
            }
            let cursor = (api.query_cursor_new)();
            (api.query_cursor_exec)(cursor, q, root);
            let mut matches_out: Vec<Value> = Vec::new();
            let mut m = TSQueryMatch {
                id: 0,
                pattern_index: 0,
                capture_count: 0,
                captures: std::ptr::null(),
            };
            while matches_out.len() < max_matches && (api.query_cursor_next_match)(cursor, &mut m) {
                let mut caps_out: Vec<Value> = Vec::new();
                if !m.captures.is_null() && m.capture_count > 0 {
                    let slice = std::slice::from_raw_parts(m.captures, m.capture_count as usize);
                    for cap in slice {
                        let mut cname_len: u32 = 0;
                        let cname_ptr = (api.query_capture_name_for_id)(q, cap.index, &mut cname_len);
                        let cname = if cname_ptr.is_null() {
                            ""
                        } else {
                            let bytes = std::slice::from_raw_parts(cname_ptr as *const u8, cname_len as usize);
                            std::str::from_utf8(bytes).unwrap_or("")
                        };
                        let sb = (api.node_start_byte)(cap.node);
                        let eb = (api.node_end_byte)(cap.node);
                        let sp = (api.node_start_point)(cap.node);
                        let txt = node_text(api, cap.node, src);
                        let short = if txt.len() > 240 { &txt[..txt.floor_char_boundary(240)] } else { txt };
                        let mut cm = Value::empty_map();
                        cm = cm.map_assoc(Value::keyword("name"), Value::string(cname));
                        cm = cm.map_assoc(Value::keyword("type"), Value::string(node_type_str(api, cap.node)));
                        cm = cm.map_assoc(Value::keyword("start"), Value::int(b2c.to_char(sb)));
                        cm = cm.map_assoc(Value::keyword("end"), Value::int(b2c.to_char(eb)));
                        cm = cm.map_assoc(Value::keyword("line"), Value::int(sp.row as i64 + 1));
                        cm = cm.map_assoc(Value::keyword("col"), Value::int(sp.column as i64 + 1));
                        cm = cm.map_assoc(Value::keyword("text"), Value::string(short));
                        caps_out.push(cm);
                    }
                }
                let mut mm = Value::empty_map();
                mm = mm.map_assoc(Value::keyword("pattern"), Value::int(m.pattern_index as i64));
                mm = mm.map_assoc(Value::keyword("captures"), Value::vec(caps_out));
                matches_out.push(mm);
            }
            (api.query_cursor_delete)(cursor);
            (api.query_delete)(q);
            let mut out = Value::empty_map();
            out = out.map_assoc(Value::keyword("ok"), Value::bool(true));
            out = out.map_assoc(Value::keyword("lang"), Value::string(lang));
            out = out.map_assoc(Value::keyword("count"), Value::int(matches_out.len() as i64));
            out = out.map_assoc(Value::keyword("matches"), Value::vec(matches_out));
            Ok(out)
        }
    })
}

pub fn dispatch(name: &str, args: &[Value]) -> Result<Option<Value>, String> {
    if !name.starts_with("ec.ts/") {
        return Ok(None);
    }
    let val = match name {
        "ec.ts/load-lib!" => {
            let p = args.first().map(value_to_string_loose);
            match ensure_api(p.as_deref()) {
                Ok(lib) => {
                    let mut m = Value::empty_map();
                    m = m.map_assoc(Value::keyword("ok"), Value::bool(true));
                    m = m.map_assoc(Value::keyword("lib"), Value::string(&lib));
                    m
                }
                Err(e) => {
                    let mut m = Value::empty_map();
                    m = m.map_assoc(Value::keyword("ok"), Value::bool(false));
                    m = m.map_assoc(Value::keyword("error"), Value::string(&e));
                    m
                }
            }
        }
        "ec.ts/available?" => {
            let p = args.first().map(value_to_string_loose);
            Value::bool(ensure_api(p.as_deref()).is_ok())
        }
        "ec.ts/load-grammar!" => {
            if args.len() < 2 {
                return Err("ec.ts/load-grammar! expects (lang so-path [symbol])".into());
            }
            let lang = value_to_string_loose(&args[0]);
            let so_path = value_to_string_loose(&args[1]);
            let sym = args.get(2).map(value_to_string_loose);
            let _ = ensure_api(None);
            match load_grammar_impl(&lang, &so_path, sym.as_deref()) {
                Ok(resolved_sym) => {
                    let mut m = Value::empty_map();
                    m = m.map_assoc(Value::keyword("ok"), Value::bool(true));
                    m = m.map_assoc(Value::keyword("lang"), Value::string(&lang));
                    m = m.map_assoc(Value::keyword("symbol"), Value::string(&resolved_sym));
                    m = m.map_assoc(Value::keyword("path"), Value::string(&so_path));
                    m
                }
                Err(e) => {
                    let mut m = Value::empty_map();
                    m = m.map_assoc(Value::keyword("ok"), Value::bool(false));
                    m = m.map_assoc(Value::keyword("error"), Value::string(&e));
                    m
                }
            }
        }
        "ec.ts/grammars" => {
            let reg = registry().read().unwrap();
            let mut ks: Vec<String> = reg.grammars.keys().cloned().collect();
            ks.sort();
            Value::vec(ks.into_iter().map(|s| Value::string(&s)).collect())
        }
        "ec.ts/outline" => {
            if args.len() < 2 {
                return Err("ec.ts/outline expects (lang src)".into());
            }
            let lang = value_to_string_loose(&args[0]);
            let src = value_to_string_loose(&args[1]);
            ts_outline(&lang, &src)?
        }
        "ec.ts/parse" => {
            if args.len() < 2 {
                return Err("ec.ts/parse expects (lang src [max-depth] [max-nodes])".into());
            }
            let lang = value_to_string_loose(&args[0]);
            let src = value_to_string_loose(&args[1]);
            let max_depth = args.get(2).and_then(|v| v.as_int()).unwrap_or(64).max(1) as usize;
            let max_nodes = args.get(3).and_then(|v| v.as_int()).unwrap_or(20_000).max(1) as usize;
            ts_parse_ast(&lang, &src, max_depth, max_nodes)?
        }
        "ec.ts/query" => {
            if args.len() < 3 {
                return Err("ec.ts/query expects (lang src scm-query [max-matches])".into());
            }
            let lang = value_to_string_loose(&args[0]);
            let src = value_to_string_loose(&args[1]);
            let scm = value_to_string_loose(&args[2]);
            let max_m = args.get(3).and_then(|v| v.as_int()).unwrap_or(500).max(1) as usize;
            ts_query(&lang, &src, &scm, max_m)?
        }
        _ => return Ok(None),
    };
    Ok(Some(val))
}
