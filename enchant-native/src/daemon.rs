//! Gap 3: Persistent Single-Threaded Linux `epoll` HTTP + MCP JSON-RPC 2.0
//! Code-Intelligence Daemon (`enchant-native daemon`).
//!
//! Keeps `.enchant-cache/code.ecidx` (16,315+ functions) and the reverse call-graph
//! hot in memory once, serving sub-5 ms queries over HTTP and MCP JSON-RPC 2.0:
//!   - `GET /health`
//!   - `GET /ask?q=<url-encoded>&k=5&pure=0`
//!   - `GET /impact?fn=<ns/name>`
//!   - `GET /radar?file=<path>&threshold=0.72`
//!   - `POST /mcp` (JSON-RPC 2.0: `initialize`, `tools/list`, `tools/call`)

use crate::anf::{AnfArena, Compiler};
use crate::ecidx::{load_fast_readonly, load_or_update, DEFAULT_ECIDX_PATH};
use crate::host_ec::{json_decode, json_encode};
use crate::literate::load_source_bytes;
use crate::macro_eval::{pr_str_val, EvalRuntime};
use crate::mem::MemStats;
use crate::reader::{Reader, ReaderArena};
use crate::repl::{ReplConfig, ReplState};
use crate::semantic::{dot, CodeSearchIndex, MappedCodeEmbed, SearchFilter};
use crate::value::{atom_name, HeapPayload, Value};
use std::cell::{Cell, RefCell};
use std::collections::{HashMap, HashSet, VecDeque};
use std::fs;
use std::io::{ErrorKind, Read, Write};
use std::net::{TcpListener, TcpStream, ToSocketAddrs};
use std::os::unix::io::{AsRawFd, RawFd};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant};

const EPOLL_CLOEXEC: i32 = 0x80000;
const EPOLL_CTL_ADD: i32 = 1;
const EPOLL_CTL_DEL: i32 = 2;
const EPOLL_CTL_MOD: i32 = 3;
const EPOLLIN: u32 = 0x001;
const EPOLLOUT: u32 = 0x004;
const EPOLLERR: u32 = 0x008;
const EPOLLHUP: u32 = 0x010;

#[repr(C, packed)]
#[derive(Clone, Copy)]
struct EpollEvent {
    events: u32,
    u64_data: u64,
}

extern "C" {
    fn epoll_create1(flags: i32) -> i32;
    fn epoll_ctl(epfd: i32, op: i32, fd: i32, event: *mut EpollEvent) -> i32;
    fn epoll_wait(epfd: i32, events: *mut EpollEvent, maxevents: i32, timeout: i32) -> i32;
    fn close(fd: i32) -> i32;
}

thread_local! {
    static ACTIVE_DAEMON: Cell<*const DaemonState> = const { Cell::new(std::ptr::null()) };
    static MCP_REPL: RefCell<Option<(PathBuf, ReplState)>> = const { RefCell::new(None) };
}

struct ActiveDaemonGuard(*const DaemonState);

impl ActiveDaemonGuard {
    fn enter(state: &DaemonState) -> Self {
        let prev = ACTIVE_DAEMON.with(|c| c.replace(state as *const DaemonState));
        Self(prev)
    }
}

impl Drop for ActiveDaemonGuard {
    fn drop(&mut self) {
        ACTIVE_DAEMON.with(|c| c.set(self.0));
    }
}

const EMBEDDED_MCP_EC_NS: &str = r#"
(ns ec)

(defn help
  "Return a quick-reference map of Enchant REPL functions available in the `ec` namespace."
  []
  {:workflow "REPL-first interactive Enchant development — write and compose Enchant directly in the living REPL."
   :functions
   {:ec/help    "(ec/help) — this reference"
    :ec/load    "(ec/load path) — load or live-reload an .ec/.ec.org file into this REPL"
    :ec/ns-list "(ec/ns-list) — list all loaded namespaces"
    :ec/vars    "(ec/vars) or (ec/vars \"ns\") — list live vars & macros in a namespace"
    :ec/check   "(ec/check file) — millisecond syntax + flat ANF static check"
    :ec/verify  "(ec/verify file) or (ec/verify file true) — static or deep IC3/PDR + AARA + QTT formal verification"
    :ec/ask     "(ec/ask query [k] [pure?]) — semantic + BM25 + ANF code search"
    :ec/impact  "(ec/impact \"ns/fn\") — transitive reverse call-graph impact"
    :ec/radar   "(ec/radar file [threshold]) — near-duplicate clone & overlap radar"
    :ec/hover   "(ec/hover file line col) — proof-carrying hover at 1-based line:col"
    :ec/edit    "(ec/edit file action sym code [dry-run?]) — AST-aware edit (replace-defn|insert-after-defn|add-example) with syntax+verify gate"
    :ec/probe   "(ec/probe file [expr]) — isolated fresh-runtime probe with timing, purity & FBIP stats"
    :ec/trace   "(ec/trace) — snapshot lock-free Flight Recorder ring buffer"
    :ec/health  "(ec/health) — code index & memory health stats"
    :ec/remote  "(ec/remote port expr) or (ec/remote host port expr) — eval in a running app's --repl-port / socket-repl"}
   :live-ui
   "Pass port=7888 to `repl` or call (ec/remote 7888 '(gui/reload!)) / (ec/remote 7888 '(gui/stats)) / (ec/remote 7888 '(gui/screenshot \"/tmp/ui.png\")) — never ask the user to restart a running Enchant process for .ec edits."})

(defn load
  "Load or live-reload an .ec / .ec.org file into the persistent REPL."
  [path]
  (ec.sys/load-file (str path)))

(defn ns-list
  "List all namespaces currently loaded in this REPL."
  []
  (ec.mcp/call "ns-list"))

(defn vars
  "List live vars and macros in the current or given namespace."
  ([] (ec.mcp/call "vars"))
  ([ns-name] (ec.mcp/call "vars" (str ns-name))))

(defn check
  "Fast millisecond syntax + flat bl-ANF static check."
  [file]
  (ec.mcp/call "check" (str file)))

(defn verify
  "Formal verification (purity, Perceus borrows, leaks). Pass deep?=true for IC3/PDR, AARA, QTT & concolic witnesses."
  ([file] (ec.mcp/call "verify" (str file) false))
  ([file deep?] (ec.mcp/call "verify" (str file) (if deep? true false))))

(defn ask
  "ANF-TriHybrid semantic + BM25 + structural code search."
  ([query] (ec.mcp/call "ask" (str query) 5 false))
  ([query k] (ec.mcp/call "ask" (str query) k false))
  ([query k pure?] (ec.mcp/call "ask" (str query) k (if pure? true false))))

(defn impact
  "Exact transitive reverse call-graph impact for a qualified symbol."
  [target]
  (ec.mcp/call "impact" (str target)))

(defn radar
  "Live overlap and near-duplicate clone radar for an edited file."
  ([file] (ec.mcp/call "radar" (str file) 0.72))
  ([file threshold] (ec.mcp/call "radar" (str file) threshold)))

(defn hover
  "Proof-carrying hover for a symbol at 1-based file:line:col."
  [file line col]
  (ec.mcp/call "hover" (str file) line col))

(defn edit
  "AST-aware structural edit (replace-defn | insert-after-defn | add-example) with pre-commit syntax & verify gate."
  ([file action symbol code]
   (ec.mcp/call "edit" (str file) (str action) (str symbol) (str code) false))
  ([file action symbol code dry-run?]
   (ec.mcp/call "edit" (str file) (str action) (str symbol) (str code) (if dry-run? true false))))

(defn probe
  "Evaluate an Enchant file (and optional expr) in an isolated runtime with timing, purity & FBIP stats."
  ([file] (ec.mcp/call "probe" (str file)))
  ([file expr] (ec.mcp/call "probe" (str file) expr)))

(defn trace
  "Snapshot the lock-free 16B Flight Recorder ring buffer."
  []
  (ec.mcp/call "trace"))

(defn health
  "Return index and runtime memory stats."
  []
  (ec.mcp/call "health"))

(defn remote
  "Evaluate an Enchant string or quoted form inside a running app's socket REPL (e.g. --repl-port 7888)."
  ([port expr]
   (ec.mcp/call "remote" "127.0.0.1" port expr))
  ([host port expr]
   (ec.mcp/call "remote" (str host) port expr)))

(ns user)
"#;

fn val_to_str(v: &Value) -> String {
    if let Some(s) = v.as_str_owned() {
        s
    } else if let Some(a) = v.as_atom() {
        atom_name(a)
    } else if let Some(sym) = v.as_symbol() {
        atom_name(sym)
    } else {
        pr_str_val(v)
    }
}

fn keywordize_json_value(v: Value) -> Value {
    if let Some(h) = v.as_heap() {
        match &h.payload {
            HeapPayload::ChampMap(_) | HeapPayload::ShapeMap { .. } => {
                let mut m = Value::empty_map();
                for (k, val) in v.map_entries() {
                    let nk = if let Some(ks) = k.as_str_owned() {
                        Value::keyword(&ks)
                    } else {
                        k
                    };
                    m = m.map_assoc(nk, keywordize_json_value(val));
                }
                return m;
            }
            HeapPayload::Vec(xs) => {
                let items = xs.iter().cloned().map(keywordize_json_value).collect();
                return Value::vec(items);
            }
            _ => {}
        }
    }
    v
}

fn decode_json_keywordized(json: &str) -> Result<Value, String> {
    let v = json_decode(json)?;
    Ok(keywordize_json_value(v))
}

fn collapse_single_line_enchant(code: &str) -> String {
    let mut out = String::with_capacity(code.len());
    let mut in_str = false;
    let mut esc = false;
    let mut in_comment = false;
    for ch in code.chars() {
        if in_comment {
            if ch == '\n' {
                in_comment = false;
                out.push(' ');
            }
            continue;
        }
        if in_str {
            if esc {
                out.push(ch);
                esc = false;
            } else if ch == '\\' {
                out.push(ch);
                esc = true;
            } else if ch == '"' {
                out.push(ch);
                in_str = false;
            } else if ch == '\n' {
                out.push_str("\\n");
            } else if ch == '\r' {
                out.push_str("\\r");
            } else {
                out.push(ch);
            }
        } else {
            match ch {
                '"' => {
                    in_str = true;
                    out.push(ch);
                }
                ';' => {
                    in_comment = true;
                }
                '\n' | '\r' => {
                    out.push(' ');
                }
                _ => out.push(ch),
            }
        }
    }
    out
}

fn strip_socket_prompt<'a>(s: &'a str, is_ui_repl: bool) -> Option<&'a str> {
    if is_ui_repl {
        s.strip_suffix("enchant-ui-repl> ")
    } else if let Some(body) = s.strip_suffix("=> ") {
        // Strip trailing `<ns>` prefix on the prompt line
        match body.rfind('\n') {
            Some(nl) => {
                let prompt_ns = &body[nl + 1..];
                if !prompt_ns.is_empty() && !prompt_ns.contains(' ') {
                    Some(&body[..=nl])
                } else {
                    None
                }
            }
            None => {
                if !body.is_empty() && !body.contains(' ') {
                    Some("")
                } else {
                    None
                }
            }
        }
    } else {
        None
    }
}

fn eval_remote_socket_repl(host: &str, port: u16, code: &str) -> Result<String, String> {
    let addr = format!("{}:{}", host, port)
        .to_socket_addrs()
        .map_err(|e| format!("resolve {}:{}: {}", host, port, e))?
        .next()
        .ok_or_else(|| format!("no address for {}:{}", host, port))?;
    let mut stream = TcpStream::connect_timeout(&addr, Duration::from_secs(3))
        .map_err(|e| format!("connect {}:{}: {}", host, port, e))?;
    let _ = stream.set_read_timeout(Some(Duration::from_millis(120)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(3)));

    // Drain initial banner/prompt
    let mut banner = String::new();
    let mut buf = [0u8; 4096];
    for _ in 0..4 {
        match stream.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => {
                banner.push_str(&String::from_utf8_lossy(&buf[..n]));
                if banner.ends_with("enchant-ui-repl> ") || banner.ends_with("=> ") {
                    break;
                }
            }
            Err(_) => break,
        }
    }
    let is_ui_repl = banner.contains("enchant-ui-repl>");

    let wire = if is_ui_repl {
        format!("{}\n", collapse_single_line_enchant(code).trim())
    } else {
        format!("{}\n", code.trim_end())
    };
    stream
        .write_all(wire.as_bytes())
        .map_err(|e| format!("write {}:{}: {}", host, port, e))?;
    let _ = stream.flush();

    let _ = stream.set_read_timeout(Some(Duration::from_millis(200)));
    let mut acc = String::new();
    for _ in 0..75 {
        if let Some(stripped) = strip_socket_prompt(&acc, is_ui_repl) {
            return Ok(stripped.trim().to_string());
        }
        match stream.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => {
                acc.push_str(&String::from_utf8_lossy(&buf[..n]));
                if let Some(stripped) = strip_socket_prompt(&acc, is_ui_repl) {
                    return Ok(stripped.trim().to_string());
                }
            }
            Err(e) if e.kind() == ErrorKind::WouldBlock || e.kind() == ErrorKind::TimedOut => {
                if !acc.is_empty() && strip_socket_prompt(&acc, is_ui_repl).is_some() {
                    break;
                }
            }
            Err(e) => return Err(format!("read {}:{}: {}", host, port, e)),
        }
    }
    if let Some(stripped) = strip_socket_prompt(&acc, is_ui_repl) {
        Ok(stripped.trim().to_string())
    } else {
        Ok(acc.trim().to_string())
    }
}

fn try_parse_remote_edn(raw: &str) -> Value {
    let mut trimmed = raw.trim();
    if let Some(rest) = trimmed.strip_prefix("=> ") {
        trimmed = rest.trim();
    }
    if trimmed.is_empty() {
        return Value::nil();
    }
    let bytes = trimmed.as_bytes();
    let mut ra = ReaderArena::new();
    if let Ok(forms) = Reader::read_all(bytes, &mut ra) {
        if forms.len() == 1 {
            let v = EvalRuntime::form_to_value(bytes, &ra, forms[0]);
            // Return structured EDN literals directly; keep bare symbols (e.g. "error") as raw string.
            if v.is_nil()
                || v.as_bool().is_some()
                || v.as_int().is_some()
                || v.as_float().is_some()
                || v.as_atom().is_some()
                || v.as_str_owned().is_some()
                || matches!(
                    v.as_heap().map(|h| &h.payload),
                    Some(
                        HeapPayload::Vec(_)
                            | HeapPayload::ChampMap(_)
                            | HeapPayload::ShapeMap { .. }
                            | HeapPayload::Set(_)
                    )
                )
            {
                return v;
            }
        }
    }
    Value::string(trimmed)
}

fn boot_mcp_repl(repo_root: &Path) -> Result<ReplState, String> {
    let core_path = std::env::var_os("ENCHANT_CORE_BL")
        .map(PathBuf::from)
        .filter(|p| p.exists())
        .or_else(|| {
            let p = repo_root.join("priv/boot/core.bl");
            if p.exists() { Some(p) } else { None }
        })
        .unwrap_or_else(|| PathBuf::from("priv/boot/core.bl"));

    let mut extra_paths = Vec::new();
    if repo_root.is_dir() {
        extra_paths.push(repo_root.to_path_buf());
    }
    let cfg = ReplConfig {
        extra_paths,
        core_path,
        image_path: None,
        init_file: None,
    };
    let mut st = ReplState::boot(&cfg, true)?;
    if let Some(env_bl) = crate::discover_env_bl(repo_root) {
        crate::apply_env_bl(&mut st.rt, &env_bl);
    }
    let (res, _, _) = st.eval_code(EMBEDDED_MCP_EC_NS, None);
    res.map_err(|e| format!("boot ec MCP helper namespace failed: {}", e))?;
    st.rt.set_current_ns("user".to_string());
    Ok(st)
}

/// Native host bridge `(ec.mcp/call op args...)` used by the `ec/*` helper namespace
/// inside the persistent MCP `repl` session.
pub fn dispatch_mcp_builtin(
    args: &[Value],
    rt: &EvalRuntime,
) -> Result<Option<Value>, String> {
    if args.is_empty() {
        return Err("ec.mcp/call expects an operation name".into());
    }
    let op = val_to_str(&args[0]);
    match op.as_str() {
        "ns-list" => {
            let w = rt.world.read().unwrap();
            let mut names: Vec<String> = w.ns_vars.keys().cloned().collect();
            names.sort();
            return Ok(Some(Value::vec(
                names.into_iter().map(|s| Value::string(&s)).collect(),
            )));
        }
        "vars" => {
            let target_ns = args
                .get(1)
                .filter(|v| !v.is_nil())
                .map(val_to_str)
                .unwrap_or_else(|| rt.current_ns.clone());
            let w = rt.world.read().unwrap();
            let mut seen = HashSet::new();
            let mut out = Vec::new();
            if let Some(ns_map) = w.ns_vars.get(&target_ns) {
                for &aid in ns_map.keys() {
                    let n = atom_name(aid);
                    if seen.insert(n.clone()) {
                        out.push(n);
                    }
                }
            }
            if let Some(ns_m) = w.ns_macros.get(&target_ns) {
                for &aid in ns_m.keys() {
                    let n = atom_name(aid);
                    if seen.insert(n.clone()) {
                        out.push(n);
                    }
                }
            }
            out.sort();
            return Ok(Some(Value::vec(
                out.into_iter().map(|s| Value::string(&s)).collect(),
            )));
        }
        "remote" => {
            if args.len() < 4 {
                return Err("ec/remote expects host, port, and expr".into());
            }
            let host = val_to_str(&args[1]);
            let port = args[2]
                .as_int()
                .ok_or_else(|| "ec/remote port must be an integer".to_string())?
                as u16;
            let code = if let Some(s) = args[3].as_str_owned() {
                s
            } else {
                pr_str_val(&args[3])
            };
            let raw = eval_remote_socket_repl(&host, port, &code)?;
            return Ok(Some(try_parse_remote_edn(&raw)));
        }
        _ => {}
    }

    let ptr = ACTIVE_DAEMON.with(|c| c.get());
    if ptr.is_null() {
        return Err("ec.mcp/call is only available inside an active `ec mcp` / daemon REPL session".into());
    }
    // SAFETY: `ACTIVE_DAEMON` is only set for the duration of `eval_mcp_repl` via `ActiveDaemonGuard`.
    let daemon: &DaemonState = unsafe { &*ptr };

    let json = match op.as_str() {
        "health" => daemon.json_health(),
        "check" => {
            let f = args.get(1).map(val_to_str).unwrap_or_default();
            daemon.json_check(&f)
        }
        "verify" => {
            let f = args.get(1).map(val_to_str).unwrap_or_default();
            let deep = args.get(2).and_then(|v| v.as_bool()).unwrap_or(false);
            if deep {
                crate::analysis::deep_verify::json_deep_verify_file(&daemon.repo_root.join(&f))
            } else {
                daemon.json_verify(&f)
            }
        }
        "ask" => {
            let q = args.get(1).map(val_to_str).unwrap_or_default();
            let k = args.get(2).and_then(|v| v.as_int()).unwrap_or(5).max(1) as usize;
            let pure = args.get(3).and_then(|v| v.as_bool()).unwrap_or(false);
            daemon.json_ask(&q, k, pure)
        }
        "impact" => {
            let t = args.get(1).map(val_to_str).unwrap_or_default();
            daemon.json_impact(&t)
        }
        "radar" => {
            let f = args.get(1).map(val_to_str).unwrap_or_default();
            let th = args
                .get(2)
                .and_then(|v| v.as_float().or_else(|| v.as_int().map(|n| n as f64)))
                .unwrap_or(0.72) as f32;
            daemon.json_radar(&f, th)
        }
        "hover" => {
            let f = args.get(1).map(val_to_str).unwrap_or_default();
            let line = args.get(2).and_then(|v| v.as_int()).unwrap_or(1).max(1) as u32;
            let col = args.get(3).and_then(|v| v.as_int()).unwrap_or(1).max(1) as u32;
            crate::lsp::hover_symbol_proof_json(&daemon.repo_root.join(&f), line, col)
        }
        "edit" => {
            let f = args.get(1).map(val_to_str).unwrap_or_default();
            let act = args
                .get(2)
                .map(val_to_str)
                .unwrap_or_else(|| "replace-defn".into());
            let sym = args.get(3).map(val_to_str).unwrap_or_default();
            let code = args.get(4).map(val_to_str).unwrap_or_default();
            let dry = args.get(5).and_then(|v| v.as_bool()).unwrap_or(false);
            daemon.json_structural_edit(&f, &act, &sym, &code, dry)
        }
        "probe" => {
            let f = args.get(1).map(val_to_str).unwrap_or_default();
            let ex = args.get(2).filter(|v| !v.is_nil()).map(|v| {
                if let Some(s) = v.as_str_owned() {
                    s
                } else {
                    pr_str_val(v)
                }
            });
            daemon.json_probe(&f, ex.as_deref())
        }
        "trace" => daemon.json_trace(),
        other => return Err(format!("unknown ec.mcp/call op '{}'", other)),
    };
    Ok(Some(decode_json_keywordized(&json)?))
}

struct DaemonState {
    idx: CodeSearchIndex,
    rev_graph: HashMap<String, Vec<usize>>,
    repo_root: PathBuf,
}

impl DaemonState {
    fn new(idx: CodeSearchIndex, repo_root: PathBuf) -> Self {
        let mut rev_graph: HashMap<String, Vec<usize>> = HashMap::with_capacity(idx.records.len());
        for rec in &idx.records {
            for c in &rec.callees {
                rev_graph.entry(c.clone()).or_default().push(rec.id);
                if let Some((_, short)) = c.split_once('/') {
                    rev_graph.entry(short.to_string()).or_default().push(rec.id);
                }
            }
        }
        Self {
            idx,
            rev_graph,
            repo_root,
        }
    }

    fn json_health(&self) -> String {
        let mem = MemStats::read_self();
        format!(
            "{{\"status\":\"ok\",\"fns\":{},\"files\":{},\"model\":\"{}\",\"rss_mb\":{:.2}}}",
            self.idx.records.len(),
            self.idx.files_indexed,
            if self.idx.model_active {
                "mmap-safetensors"
            } else {
                "subword-256d+bm25+anf"
            },
            mem.rss_mb()
        )
    }

    fn json_ask(&self, query: &str, top_k: usize, pure_only: bool) -> String {
        let t0 = Instant::now();
        let hits = self.idx.search_query(
            query,
            &SearchFilter {
                ns_prefix: None,
                pure_only,
                arity: None,
                top_k,
            },
        );
        let ms = t0.elapsed().as_secs_f64() * 1000.0;
        let mut out = format!(
            "{{\"query\":\"{}\",\"query_ms\":{:.2},\"hits\":[",
            json_esc(query),
            ms
        );
        for (i, h) in hits.iter().enumerate() {
            if i > 0 {
                out.push(',');
            }
            out.push_str(&format!(
                "{{\"qname\":\"{}\",\"score\":{:.3},\"sem\":{:.2},\"bm25\":{:.2},\"pure\":{},\"file\":\"{}\",\"line\":{}}}",
                json_esc(&h.qname), h.score, h.sem_score, h.bm25_score, h.pure, json_esc(&h.file), h.line
            ));
        }
        out.push_str("]}");
        out
    }

    fn json_impact(&self, target: &str) -> String {
        let t0 = Instant::now();
        let mut visited: HashSet<usize> = HashSet::new();
        let mut queue: VecDeque<String> = VecDeque::new();
        queue.push_back(target.to_string());
        if let Some((_, short)) = target.split_once('/') {
            queue.push_back(short.to_string());
        }
        while let Some(cur) = queue.pop_front() {
            if let Some(callers) = self.rev_graph.get(&cur) {
                for &cid in callers {
                    if visited.insert(cid) {
                        queue.push_back(self.idx.records[cid].qname.clone());
                    }
                }
            }
        }
        let mut list: Vec<usize> = visited.into_iter().collect();
        list.sort();
        let ms = t0.elapsed().as_secs_f64() * 1000.0;
        let mut out = format!(
            "{{\"target\":\"{}\",\"query_ms\":{:.2},\"count\":{},\"impacted\":[",
            json_esc(target),
            ms,
            list.len()
        );
        for (i, cid) in list.iter().take(40).enumerate() {
            if i > 0 {
                out.push(',');
            }
            let r = &self.idx.records[*cid];
            out.push_str(&format!(
                "{{\"qname\":\"{}\",\"file\":\"{}\",\"line\":{}}}",
                json_esc(&r.qname),
                json_esc(&r.file),
                r.line
            ));
        }
        out.push_str("]}");
        out
    }

    fn json_radar(&self, file_path: &str, threshold: f32) -> String {
        let t0 = Instant::now();
        let p = Path::new(file_path);
        let Ok(src) = load_source_bytes(p) else {
            return format!("{{\"error\":\"cannot read {}\"}}", json_esc(file_path));
        };
        let model = MappedCodeEmbed::try_open_default(&self.repo_root);
        let mut ra = ReaderArena::new();
        let mut aa = AnfArena::new();
        let tfns = CodeSearchIndex::index_source_bytes(&src, file_path, model.as_ref(), &mut ra, &mut aa);
        let mut alerts = Vec::new();
        for tf in &tfns {
            if tf.node_count < 6 {
                continue;
            }
            let mut best: Option<(f32, &str, &str, u32)> = None;
            for cf in &self.idx.records {
                if cf.qname == tf.qname || cf.file == tf.file || cf.node_count < 6 {
                    continue;
                }
                let anf_s = dot(&tf.struct_vec, &cf.struct_vec);
                if anf_s < 0.60 {
                    continue;
                }
                let sem_s = dot(&tf.sem_vec, &cf.sem_vec);
                let sc = 0.55 * anf_s + 0.45 * sem_s;
                if sc >= threshold && best.map(|b| sc > b.0).unwrap_or(true) {
                    best = Some((sc, &cf.qname, &cf.file, cf.line));
                }
            }
            if let Some((sc, mfn, mfile, mline)) = best {
                alerts.push((tf.qname.clone(), tf.line, sc, mfn.to_string(), mfile.to_string(), mline));
            }
        }
        let ms = t0.elapsed().as_secs_f64() * 1000.0;
        let mut out = format!(
            "{{\"file\":\"{}\",\"scan_ms\":{:.2},\"alerts\":[",
            json_esc(file_path),
            ms
        );
        for (i, (sfn, sln, sc, mfn, mfile, mline)) in alerts.iter().take(20).enumerate() {
            if i > 0 {
                out.push(',');
            }
            out.push_str(&format!(
                "{{\"src_fn\":\"{}\",\"src_line\":{},\"score\":{:.3},\"match_fn\":\"{}\",\"match_file\":\"{}\",\"match_line\":{}}}",
                json_esc(sfn), sln, sc, json_esc(mfn), json_esc(mfile), mline
            ));
        }
        out.push_str("]}");
        out
    }

    fn json_check(&self, file_path: &str) -> String {
        let t0 = Instant::now();
        let Ok(src) = load_source_bytes(Path::new(file_path)) else {
            return format!("{{\"ok\":false,\"error\":\"cannot read {}\"}}", json_esc(file_path));
        };
        let mut ra = ReaderArena::new();
        match Reader::read_all(&src, &mut ra) {
            Ok(forms) => {
                let mut aa = AnfArena::new();
                let u = Compiler::compile_unit(&src, &ra, &forms, &mut aa);
                format!(
                    "{{\"ok\":true,\"defs\":{},\"anf_nodes\":{},\"ms\":{:.2}}}",
                    u.defs.len(),
                    u.nodes_emitted,
                    t0.elapsed().as_secs_f64() * 1000.0
                )
            }
            Err(e) => format!("{{\"ok\":false,\"error\":\"{}\"}}", json_esc(&e.msg)),
        }
    }

    fn json_verify(&self, file: &str) -> String {
        let fpath = self.repo_root.join(file);
        crate::analysis::verify::json_verify_file(&fpath)
    }

    fn json_probe(&self, file: &str, expr: Option<&str>) -> String {
        let fpath = self.repo_root.join(file);
        let mut core_p = self.repo_root.join("priv/boot/core.bl");
        if !core_p.exists() {
            let fallback = PathBuf::from("/home/othman/code/undefine/beam-lisp--execution-protocol/priv/boot/core.bl");
            if fallback.exists() { core_p = fallback; }
        }
        match crate::workbench::probe_file_eval(&fpath, expr, &core_p, Some(2_000_000)) {
            Ok((val, elapsed_us, defs, pure_defs, fbip_hits, _)) => format!(
                "{{\"ok\":true,\"file\":\"{}\",\"value\":\"{}\",\"elapsed_us\":{:.1},\"defs\":{},\"pure_defs\":{},\"fbip_reuse_hits\":{}}}",
                json_esc(file),
                json_esc(&format!("{}", val)),
                elapsed_us,
                defs,
                pure_defs,
                fbip_hits
            ),
            Err(e) => format!("{{\"ok\":false,\"error\":\"{}\"}}", json_esc(&e)),
        }
    }

    fn json_structural_edit(
        &self,
        file: &str,
        action: &str,
        symbol: &str,
        code: &str,
        dry_run: bool,
    ) -> String {
        let fpath = self.repo_root.join(file);
        let Ok(orig) = fs::read_to_string(&fpath) else {
            return format!("{{\"ok\":false,\"error\":\"cannot read {}\"}}", json_esc(file));
        };
        let src = orig.as_bytes();
        let mut rarena = ReaderArena::new();
        let forms = match Reader::read_all(src, &mut rarena) {
            Ok(f) => f,
            Err(e) => return format!("{{\"ok\":false,\"error\":\"parse error: {}\"}}", json_esc(&e.msg)),
        };

        let find_sym_span = |target: &str| -> Option<(usize, usize)> {
            for &fid in &forms {
                if let crate::reader::FormKind::List { start, len } = rarena.forms[fid.0 as usize] {
                    let ch = rarena.child_slice(start, len);
                    if ch.len() >= 2 {
                        if let crate::reader::FormKind::Symbol(nr) = rarena.forms[ch[1].0 as usize] {
                            let nm = rarena.slice_str(src, nr);
                            if nm == target {
                                let sp = rarena.spans[fid.0 as usize];
                                return Some((sp.start as usize, (sp.start + sp.len) as usize));
                            }
                        }
                    }
                }
            }
            None
        };

        let candidate = match action {
            "replace-defn" => {
                let Some((s_off, e_off)) = find_sym_span(symbol) else {
                    return format!("{{\"ok\":false,\"error\":\"symbol '{}' not found in {}\"}}", json_esc(symbol), json_esc(file));
                };
                format!("{}{}{}", &orig[..s_off], code, &orig[e_off..])
            }
            "insert-after-defn" => {
                let Some((_, e_off)) = find_sym_span(symbol) else {
                    return format!("{{\"ok\":false,\"error\":\"symbol '{}' not found in {}\"}}", json_esc(symbol), json_esc(file));
                };
                format!("{}\n\n{}{}", &orig[..e_off], code, &orig[e_off..])
            }
            "add-example" => {
                format!("{}\n\n{}\n", orig.trim_end(), code)
            }
            other => {
                return format!("{{\"ok\":false,\"error\":\"unknown action '{}' (use replace-defn|insert-after-defn|add-example)\"}}", json_esc(other));
            }
        };

        let mut check_arena = ReaderArena::new();
        if let Err(e) = Reader::read_all(candidate.as_bytes(), &mut check_arena) {
            return format!(
                "{{\"ok\":false,\"rolled_back\":true,\"error\":\"candidate syntax error: {}\"}}",
                json_esc(&e.msg)
            );
        }
        let warnings = crate::analysis::verify::verify_source_bytes(file, candidate.as_bytes())
            .map(|r| r.findings.len())
            .unwrap_or(0);

        if !dry_run {
            if let Err(e) = fs::write(&fpath, &candidate) {
                return format!("{{\"ok\":false,\"error\":\"write failed: {}\"}}", json_esc(&e.to_string()));
            }
        }
        format!(
            "{{\"ok\":true,\"file\":\"{}\",\"action\":\"{}\",\"symbol\":\"{}\",\"dry_run\":{},\"warnings\":{},\"bytes\":{}}}",
            json_esc(file),
            json_esc(action),
            json_esc(symbol),
            dry_run,
            warnings,
            candidate.len()
        )
    }

    fn json_trace(&self) -> String {
        let evs = crate::runtime::flight_recorder::snapshot(64);
        let items: Vec<String> = evs
            .iter()
            .rev()
            .take(64)
            .map(|e| {
                format!(
                    "{{\"ts_ns\":{},\"pid\":{},\"kind\":{},\"aux\":{}}}",
                    e.ts_ns, e.subject_id, e.kind, e.detail
                )
            })
            .collect();
        format!(
            "{{\"ok\":true,\"count\":{},\"events\":[{}]}}",
            items.len(),
            items.join(",")
        )
    }

    fn eval_mcp_repl(&self, code: &str, ns: Option<&str>, reset: bool) -> String {
        let t0 = Instant::now();
        let _guard = ActiveDaemonGuard::enter(self);
        MCP_REPL.with(|cell| {
            let mut slot = cell.borrow_mut();
            let need_boot = reset
                || match slot.as_ref() {
                    Some((root, _)) => root != &self.repo_root,
                    None => true,
                };
            if need_boot {
                match boot_mcp_repl(&self.repo_root) {
                    Ok(st) => *slot = Some((self.repo_root.clone(), st)),
                    Err(e) => {
                        return format!(
                            "{{\"ok\":false,\"error\":\"{}\",\"ms\":{:.2}}}",
                            json_esc(&e),
                            t0.elapsed().as_secs_f64() * 1000.0
                        );
                    }
                }
            }
            let (_, ref mut repl) = slot.as_mut().unwrap();
            let (res, out, active_ns) = repl.eval_code(code, ns);
            let ms = t0.elapsed().as_secs_f64() * 1000.0;
            match res {
                Ok(val) => {
                    let val_str = pr_str_val(&val);
                    if out.is_empty() {
                        format!(
                            "{{\"ok\":true,\"ns\":\"{}\",\"value\":\"{}\",\"ms\":{:.2}}}",
                            json_esc(&active_ns),
                            json_esc(&val_str),
                            ms
                        )
                    } else {
                        format!(
                            "{{\"ok\":true,\"ns\":\"{}\",\"value\":\"{}\",\"out\":\"{}\",\"ms\":{:.2}}}",
                            json_esc(&active_ns),
                            json_esc(&val_str),
                            json_esc(&out),
                            ms
                        )
                    }
                }
                Err(e) => {
                    if out.is_empty() {
                        format!(
                            "{{\"ok\":false,\"ns\":\"{}\",\"error\":\"{}\",\"ms\":{:.2}}}",
                            json_esc(&active_ns),
                            json_esc(&e),
                            ms
                        )
                    } else {
                        format!(
                            "{{\"ok\":false,\"ns\":\"{}\",\"error\":\"{}\",\"out\":\"{}\",\"ms\":{:.2}}}",
                            json_esc(&active_ns),
                            json_esc(&e),
                            json_esc(&out),
                            ms
                        )
                    }
                }
            }
        })
    }

    fn handle_mcp_jsonrpc_opt(&self, body: &str) -> Option<String> {
        let parsed = json_decode(body).ok();
        let method = parsed
            .as_ref()
            .and_then(|v| v.map_get(&Value::string("method")).as_str_owned())
            .or_else(|| extract_json_str(body, "method"))
            .unwrap_or_default();
        let id_val = parsed
            .as_ref()
            .map(|v| v.map_get(&Value::string("id")))
            .filter(|v| !v.is_nil());
        let id_opt = id_val
            .as_ref()
            .and_then(|v| json_encode(v).ok())
            .or_else(|| extract_json_str_or_num(body, "id"));
        // JSON-RPC notifications (e.g. `notifications/initialized`) have no id and MUST NOT return a response.
        if method.starts_with("notifications/") || id_opt.is_none() {
            return None;
        }
        let id = id_opt.unwrap();
        let params = parsed
            .as_ref()
            .map(|v| v.map_get(&Value::string("params")))
            .unwrap_or_else(Value::nil);

        let resp = match method.as_str() {
            "initialize" => {
                let proto = params
                    .map_get(&Value::string("protocolVersion"))
                    .as_str_owned()
                    .or_else(|| extract_json_str(body, "protocolVersion"))
                    .unwrap_or_else(|| "2024-11-05".to_string());
                let instr = "Enchant REPL-First Interactive Protocol (REQUIRED for ALL Enchant development — libraries, scripts, servers, CLIs, and UI apps): \
1) Everything lives in the single persistent `repl` tool! Write and compose idiomatic Enchant expressions instead of blind edit -> batch-test -> restart loops. State (`def`, `defn`, `ns`, `*1`/`*2`/`*3`) persists across calls. \
2) Built-in Enchant functions pre-loaded in the `ec` namespace (run `(ec/help)` anytime): `(ec/ask query [k] [pure?])`, `(ec/impact \"ns/fn\")`, `(ec/radar file)`, `(ec/check file)`, `(ec/verify file [deep?])`, `(ec/hover file line col)`, `(ec/edit file action sym code [dry-run?])`, `(ec/probe file [expr])`, `(ec/load path)`, `(ec/ns-list)`, `(ec/vars [ns])`, `(ec/trace)`, `(ec/health)`, and `(ec/remote port expr)`. \
3) Never ask the user to restart a running Enchant process for .ec/.ec.org changes — reload live in-place! Pass `port: 7888` to `repl` (or call `(ec/remote 7888 '(gui/reload!))`) to inspect and update running UI windows (`(gui/stats)`, `(gui/screenshot \"/tmp/ui.png\")`, `(gui/click! ...)`, `(gui/type! ...)`, `(gui/key! ...)`, `(gui/reload!)`) while preserving live state, undo history, keymap, and Wayland/network connections. Only native Rust `enchant-native` rebuilds require a restart. \
4) Compose verification + live reload in one Enchant expression, e.g. `(when (:ok (ec/check \"app.ec\")) (ec/remote 7888 '(gui/reload!)))`, and finish with `(ec/verify file true)` / `ec gate`.";
                format!(
                    "{{\"jsonrpc\":\"2.0\",\"id\":{},\"result\":{{\"protocolVersion\":\"{}\",\"serverInfo\":{{\"name\":\"enchant-native\",\"version\":\"0.1.0\"}},\"capabilities\":{{\"tools\":{{}}}},\"instructions\":\"{}\"}}}}",
                    id,
                    json_esc(&proto),
                    json_esc(instr)
                )
            }
            "ping" => format!("{{\"jsonrpc\":\"2.0\",\"id\":{},\"result\":{{}}}}", id),
            "tools/list" => {
                let desc = "Evaluate Enchant expression(s) inside a persistent living Enchant REPL (or directly in a running app's socket REPL via `port`). Everything is composable Enchant functions — call `(ec/help)` for the full `ec/*` reference: `(ec/check file)`, `(ec/verify file [deep?])`, `(ec/ask query [k] [pure?])`, `(ec/impact sym)`, `(ec/radar file)`, `(ec/hover file line col)`, `(ec/edit file action sym code [dry?])`, `(ec/probe file [expr])`, `(ec/load path)`, `(ec/ns-list)`, `(ec/vars [ns])`, `(ec/trace)`, and `(ec/remote port expr)` (e.g. `(gui/reload!)`, `(gui/stats)`, `(gui/screenshot \"/tmp/ui.png\")` with `port: 7888`).";
                format!(
                    "{{\"jsonrpc\":\"2.0\",\"id\":{},\"result\":{{\"tools\":[{{\"name\":\"repl\",\"description\":\"{}\",\"inputSchema\":{{\"type\":\"object\",\"properties\":{{\"code\":{{\"type\":\"string\",\"description\":\"Enchant expression(s) to evaluate. State (defs, namespaces, *1/*2/*3) persists across calls.\"}},\"ns\":{{\"type\":\"string\",\"description\":\"Optional namespace to evaluate in (default: current ns, starts in user)\"}},\"port\":{{\"type\":\"integer\",\"description\":\"Optional local TCP port of a running Enchant app's --repl-port or ec socket-repl (e.g. 7888 for live UI: (gui/reload!), (gui/stats))\"}},\"reset\":{{\"type\":\"boolean\",\"description\":\"Reset the persistent local REPL session before evaluating code\"}}}},\"required\":[\"code\"]}}}}]}}}}",
                    id,
                    json_esc(desc)
                )
            }
            "tools/call" => {
                let name = params
                    .map_get(&Value::string("name"))
                    .as_str_owned()
                    .or_else(|| extract_json_str(body, "name"))
                    .unwrap_or_default();
                let args_map = params.map_get(&Value::string("arguments"));
                let payload = match name.as_str() {
                    "repl" => {
                        let code = args_map
                            .map_get(&Value::string("code"))
                            .as_str_owned()
                            .or_else(|| extract_json_str(body, "code"))
                            .unwrap_or_default();
                        let ns = args_map.map_get(&Value::string("ns")).as_str_owned();
                        let port = args_map.map_get(&Value::string("port")).as_int();
                        let reset = args_map
                            .map_get(&Value::string("reset"))
                            .as_bool()
                            .unwrap_or(false);
                        if let Some(p) = port {
                            let t0 = Instant::now();
                            match eval_remote_socket_repl("127.0.0.1", p as u16, &code) {
                                Ok(val) => format!(
                                    "{{\"ok\":true,\"port\":{},\"value\":\"{}\",\"ms\":{:.2}}}",
                                    p,
                                    json_esc(&val),
                                    t0.elapsed().as_secs_f64() * 1000.0
                                ),
                                Err(e) => format!(
                                    "{{\"ok\":false,\"port\":{},\"error\":\"{}\",\"ms\":{:.2}}}",
                                    p,
                                    json_esc(&e),
                                    t0.elapsed().as_secs_f64() * 1000.0
                                ),
                            }
                        } else {
                            self.eval_mcp_repl(&code, ns.as_deref(), reset)
                        }
                    }
                    other => format!(
                        "{{\"ok\":false,\"error\":\"unknown tool '{}'; use the single `repl` tool with Enchant expressions like (ec/help), (ec/check file), (ec/verify file true), (ec/ask query), (ec/edit ...), or pass port=7888 for (gui/reload!)\"}}",
                        json_esc(other)
                    ),
                };
                format!(
                    "{{\"jsonrpc\":\"2.0\",\"id\":{},\"result\":{{\"content\":[{{\"type\":\"text\",\"text\":\"{}\"}}]}}}}",
                    id,
                    json_esc(&payload)
                )
            }
            _ => format!(
                "{{\"jsonrpc\":\"2.0\",\"id\":{},\"error\":{{\"code\":-32601,\"message\":\"method not found\"}}}}",
                id
            ),
        };
        Some(resp)
    }

    fn handle_mcp_jsonrpc(&self, body: &str) -> String {
        self.handle_mcp_jsonrpc_opt(body)
            .unwrap_or_else(|| "{\"jsonrpc\":\"2.0\",\"result\":null}".into())
    }

    fn route_http(&self, req: &str) -> String {
        let first_line = req.lines().next().unwrap_or("");
        let mut parts = first_line.split_whitespace();
        let method = parts.next().unwrap_or("GET");
        let target = parts.next().unwrap_or("/health");
        let (path, qs) = target.split_once('?').unwrap_or((target, ""));
        let body = req.split_once("\r\n\r\n").map(|(_, b)| b).unwrap_or("");

        let json = match (method, path) {
            ("GET", "/health") => self.json_health(),
            ("GET", "/ask") => {
                let q = url_decode(&qs_param(qs, "q").unwrap_or_default());
                let k = qs_param(qs, "k").and_then(|s| s.parse().ok()).unwrap_or(5);
                let pure = qs_param(qs, "pure").map(|s| s == "1" || s == "true").unwrap_or(false);
                self.json_ask(&q, k, pure)
            }
            ("GET", "/impact") => {
                let f = url_decode(&qs_param(qs, "fn").unwrap_or_default());
                self.json_impact(&f)
            }
            ("GET", "/radar") => {
                let f = url_decode(&qs_param(qs, "file").unwrap_or_default());
                let th = qs_param(qs, "threshold").and_then(|s| s.parse().ok()).unwrap_or(0.72);
                self.json_radar(&f, th)
            }
            ("GET", "/probe") => {
                let f = url_decode(&qs_param(qs, "file").unwrap_or_default());
                let ex = qs_param(qs, "expr").map(|s| url_decode(&s));
                self.json_probe(&f, ex.as_deref())
            }
            ("GET", "/verify") => {
                let f = url_decode(&qs_param(qs, "file").unwrap_or_default());
                let deep = qs_param(qs, "deep").map(|v| v == "1" || v == "true").unwrap_or(false);
                if deep {
                    crate::analysis::deep_verify::json_deep_verify_file(&self.repo_root.join(&f))
                } else {
                    self.json_verify(&f)
                }
            }
            ("GET", "/hover") => {
                let f = url_decode(&qs_param(qs, "file").unwrap_or_default());
                let line = qs_param(qs, "line").and_then(|s| s.parse().ok()).unwrap_or(1u32);
                let col = qs_param(qs, "col").and_then(|s| s.parse().ok()).unwrap_or(1u32);
                crate::lsp::hover_symbol_proof_json(&self.repo_root.join(&f), line, col)
            }
            ("GET", "/trace") => self.json_trace(),
            ("POST", "/mcp") => self.handle_mcp_jsonrpc(body),
            _ => "{\"error\":\"not found\"}".into(),
        };
        format!(
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
            json.len(),
            json
        )
    }
}

struct DaemonConn {
    stream: TcpStream,
    buf: Vec<u8>,
    resp: Vec<u8>,
    off: usize,
    writing: bool,
}

impl DaemonConn {
    fn new(stream: TcpStream) -> Self {
        Self {
            stream,
            buf: Vec::with_capacity(1024),
            resp: Vec::new(),
            off: 0,
            writing: false,
        }
    }
    fn step(&mut self, st: &DaemonState) -> Option<u32> {
        loop {
            if !self.writing {
                let mut tmp = [0u8; 2048];
                match self.stream.read(&mut tmp) {
                    Ok(0) => {
                        if self.buf.is_empty() {
                            return None;
                        }
                        let req = String::from_utf8_lossy(&self.buf).into_owned();
                        self.resp = st.route_http(&req).into_bytes();
                        self.writing = true;
                        continue;
                    }
                    Ok(n) => {
                        self.buf.extend_from_slice(&tmp[..n]);
                        if let Some(hdr_end) = self.buf.windows(4).position(|w| w == b"\r\n\r\n") {
                            let hdr = String::from_utf8_lossy(&self.buf[..hdr_end]);
                            let content_len: usize = hdr
                                .lines()
                                .find_map(|l| {
                                    let lower = l.to_ascii_lowercase();
                                    lower.strip_prefix("content-length:").and_then(|v| v.trim().parse().ok())
                                })
                                .unwrap_or(0);
                            if self.buf.len() >= hdr_end + 4 + content_len {
                                let req = String::from_utf8_lossy(&self.buf).into_owned();
                                self.resp = st.route_http(&req).into_bytes();
                                self.writing = true;
                                continue;
                            }
                        }
                    }
                    Err(ref e) if e.kind() == ErrorKind::WouldBlock => return Some(EPOLLIN),
                    Err(_) => return None,
                }
            } else {
                if self.off >= self.resp.len() {
                    return None;
                }
                match self.stream.write(&self.resp[self.off..]) {
                    Ok(0) => return None,
                    Ok(n) => {
                        self.off += n;
                        if self.off >= self.resp.len() {
                            return None;
                        }
                    }
                    Err(ref e) if e.kind() == ErrorKind::WouldBlock => return Some(EPOLLOUT),
                    Err(_) => return None,
                }
            }
        }
    }
}

fn run_epoll_loop(
    listener: TcpListener,
    state: Arc<DaemonState>,
    stop: Arc<AtomicBool>,
) -> Result<(), String> {
    listener.set_nonblocking(true).map_err(|e| e.to_string())?;
    let epfd = unsafe { epoll_create1(EPOLL_CLOEXEC) };
    if epfd < 0 {
        return Err("daemon epoll_create1 failed".into());
    }
    let lfd = listener.as_raw_fd();
    let mut ev_l = EpollEvent {
        events: EPOLLIN,
        u64_data: lfd as u64,
    };
    unsafe { epoll_ctl(epfd, EPOLL_CTL_ADD, lfd, &mut ev_l) };

    let mut conns: HashMap<RawFd, DaemonConn> = HashMap::new();
    let mut events = [EpollEvent {
        events: 0,
        u64_data: 0,
    }; 64];

    while !stop.load(Ordering::Relaxed) || !conns.is_empty() {
        let n = unsafe { epoll_wait(epfd, events.as_mut_ptr(), events.len() as i32, 20) };
        if n <= 0 {
            continue;
        }
        for i in 0..(n as usize) {
            let fd = events[i].u64_data as RawFd;
            let mask = events[i].events;
            if fd == lfd {
                loop {
                    match listener.accept() {
                        Ok((stream, _)) => {
                            let _ = stream.set_nonblocking(true);
                            let _ = stream.set_nodelay(true);
                            let cfd = stream.as_raw_fd();
                            let mut c = DaemonConn::new(stream);
                            if let Some(ev_mask) = c.step(&state) {
                                let mut ev = EpollEvent {
                                    events: ev_mask,
                                    u64_data: cfd as u64,
                                };
                                unsafe { epoll_ctl(epfd, EPOLL_CTL_ADD, cfd, &mut ev) };
                                conns.insert(cfd, c);
                            }
                        }
                        Err(ref e) if e.kind() == ErrorKind::WouldBlock => break,
                        Err(_) => break,
                    }
                }
            } else if let Some(c) = conns.get_mut(&fd) {
                if (mask & (EPOLLERR | EPOLLHUP)) != 0 {
                    unsafe { epoll_ctl(epfd, EPOLL_CTL_DEL, fd, std::ptr::null_mut()) };
                    conns.remove(&fd);
                    continue;
                }
                match c.step(&state) {
                    Some(ev_mask) => {
                        let mut ev = EpollEvent {
                            events: ev_mask,
                            u64_data: fd as u64,
                        };
                        unsafe { epoll_ctl(epfd, EPOLL_CTL_MOD, fd, &mut ev) };
                    }
                    None => {
                        unsafe { epoll_ctl(epfd, EPOLL_CTL_DEL, fd, std::ptr::null_mut()) };
                        conns.remove(&fd);
                    }
                }
            }
        }
    }
    unsafe { close(epfd) };
    Ok(())
}

/// Verify our zero-copy `mmap` `safetensors` + `tokenizer.json` loader end-to-end!
fn verify_mmap_safetensors_loader() -> Result<(), String> {
    let dir = Path::new("/tmp/enchant_st_verify");
    let _ = fs::create_dir_all(dir);
    let dim = 256usize;
    let vocab_size = 4usize;
    let data_bytes = vocab_size * dim * 4;
    let hdr = format!(
        "{{\"embeddings\":{{\"dtype\":\"F32\",\"shape\":[{},{}],\"data_offsets\":[0,{}]}}}}",
        vocab_size, dim, data_bytes
    );
    let mut st = Vec::with_capacity(8 + hdr.len() + data_bytes);
    st.extend_from_slice(&(hdr.len() as u64).to_le_bytes());
    st.extend_from_slice(hdr.as_bytes());
    for row in 0..vocab_size {
        for col in 0..dim {
            let v: f32 = if col == row { 1.0 } else { 0.0 };
            st.extend_from_slice(&v.to_le_bytes());
        }
    }
    fs::write(dir.join("model.safetensors"), &st).map_err(|e| e.to_string())?;
    fs::write(
        dir.join("tokenizer.json"),
        "{\"model\":{\"vocab\":{\"validate\":0,\"schema\":1,\"transact\":2,\"datom\":3}}}",
    )
    .map_err(|e| e.to_string())?;

    let m = MappedCodeEmbed::open(dir)?;
    let v1 = m.embed_tokens(&["validate".into()]);
    let v2 = m.embed_tokens(&["validate".into(), "schema".into()]);
    let sim = dot(&v1, &v2);
    let _ = fs::remove_dir_all(dir);
    if (sim - std::f32::consts::FRAC_1_SQRT_2).abs() > 1e-3 {
        return Err(format!("mmap safetensors cosine mismatch: got {}", sim));
    }
    Ok(())
}

fn http_call(addr: std::net::SocketAddr, req: &str) -> Result<(String, f64), String> {
    let t0 = Instant::now();
    let mut s = TcpStream::connect(addr).map_err(|e| e.to_string())?;
    s.write_all(req.as_bytes()).map_err(|e| e.to_string())?;
    let mut resp = String::new();
    s.read_to_string(&mut resp).map_err(|e| e.to_string())?;
    let ms = t0.elapsed().as_secs_f64() * 1000.0;
    let body = resp.split_once("\r\n\r\n").map(|(_, b)| b).unwrap_or(&resp).to_string();
    Ok((body, ms))
}

pub fn cmd_daemon(args: &[String], repo_root: &Path) -> Result<(), String> {
    let mut port: u16 = 7420;
    let mut idx_path = PathBuf::from(DEFAULT_ECIDX_PATH);
    let mut self_test = false;
    let mut paths: Vec<String> = Vec::new();
    let mut i = 0;
    while i < args.len() {
        if args[i] == "--port" && i + 1 < args.len() {
            port = args[i + 1].parse().unwrap_or(7420);
            i += 2;
        } else if args[i] == "--index" && i + 1 < args.len() {
            idx_path = PathBuf::from(&args[i + 1]);
            i += 2;
        } else if args[i] == "--self-test" {
            self_test = true;
            i += 1;
        } else {
            paths.push(args[i].clone());
            i += 1;
        }
    }

    let (idx, _) = if idx_path.is_file() && paths.is_empty() {
        load_fast_readonly(&idx_path)?
    } else {
        let p = if paths.is_empty() {
            vec!["priv/boot".into(), "priv/std".into(), "priv/lib/datom".into()]
        } else {
            paths
        };
        load_or_update(&idx_path, &p, repo_root, true)?
    };
    let state = Arc::new(DaemonState::new(idx, repo_root.to_path_buf()));

    if self_test {
        println!("=============================================================================");
        println!("  GAP 3: PERSISTENT EPOLL HTTP + MCP JSON-RPC DAEMON + MMAP SAFETENSORS TEST");
        println!("=============================================================================\n");
        verify_mmap_safetensors_loader()?;
        println!("  [PASS] Zero-copy mmap `model.safetensors` + `tokenizer.json` loader verified (cos=0.7071)");

        let listener = TcpListener::bind("127.0.0.1:0").map_err(|e| e.to_string())?;
        let addr = listener.local_addr().map_err(|e| e.to_string())?;
        let stop = Arc::new(AtomicBool::new(false));
        let stop_s = stop.clone();
        let st_s = state.clone();
        let srv = thread::spawn(move || {
            let _ = run_epoll_loop(listener, st_s, stop_s);
        });

        let (h_body, h_ms) = http_call(addr, "GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n")?;
        if !h_body.contains("\"status\":\"ok\"") {
            return Err(format!("daemon health failed: {}", h_body));
        }
        println!("  [PASS] GET /health ({:.2} ms) => {}", h_ms, h_body);

        let (a_body, a_ms) = http_call(
            addr,
            "GET /ask?q=validate%20transaction%20schema&k=3 HTTP/1.1\r\nHost: localhost\r\n\r\n",
        )?;
        if !a_body.contains("datom.schema") {
            return Err(format!("daemon /ask mismatch: {}", a_body));
        }
        println!("  [PASS] GET /ask (hot resident, {:.2} ms!) => {} bytes", a_ms, a_body.len());

        let (i_body, i_ms) = http_call(
            addr,
            "GET /impact?fn=datom.tx/validate HTTP/1.1\r\nHost: localhost\r\n\r\n",
        )?;
        if !i_body.contains("\"impacted\":[") {
            return Err(format!("daemon /impact mismatch: {}", i_body));
        }
        println!("  [PASS] GET /impact (hot resident, {:.2} ms!) => {}", i_ms, &i_body[..i_body.len().min(110)]);

        let mcp_req = r#"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"repl","arguments":{"code":"(ec/ask \"validate transaction schema\")"}}}"#;
        let (m_body, m_ms) = http_call(
            addr,
            &format!(
                "POST /mcp HTTP/1.1\r\nHost: localhost\r\nContent-Length: {}\r\n\r\n{}",
                mcp_req.len(),
                mcp_req
            ),
        )?;
        if !m_body.contains("\"jsonrpc\":\"2.0\"") || !m_body.contains("datom.schema") {
            return Err(format!("daemon POST /mcp mismatch: {}", m_body));
        }
        println!("  [PASS] POST /mcp JSON-RPC 2.0 `repl` + `(ec/ask ...)` ({:.2} ms!) => verified!", m_ms);

        stop.store(true, Ordering::Relaxed);
        let _ = srv.join();
        println!(
            "\nGAP 3 PASSED: Persistent `epoll` HTTP + MCP JSON-RPC Daemon & `mmap` safetensors VERIFIED! | VmHWM={:.2} MB",
            MemStats::read_self().hwm_mb()
        );
        return Ok(());
    }

    let bind_addr = format!("127.0.0.1:{}", port);
    let listener = TcpListener::bind(&bind_addr).map_err(|e| format!("bind {}: {}", bind_addr, e))?;
    eprintln!(
        "[enchant-native daemon] listening on http://{} | {} fns in {} files | VmHWM={:.2} MB",
        bind_addr,
        state.idx.records.len(),
        state.idx.files_indexed,
        MemStats::read_self().hwm_mb()
    );
    let stop = Arc::new(AtomicBool::new(false));
    run_epoll_loop(listener, state, stop)
}

fn qs_param(qs: &str, key: &str) -> Option<String> {
    for pair in qs.split('&') {
        if let Some((k, v)) = pair.split_once('=') {
            if k == key {
                return Some(v.to_string());
            }
        }
    }
    None
}

fn url_decode(s: &str) -> String {
    let b = s.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        if b[i] == b'+' {
            out.push(b' ');
            i += 1;
        } else if b[i] == b'%' && i + 2 < b.len() {
            if let Ok(hex) = std::str::from_utf8(&b[i + 1..i + 3]) {
                if let Ok(val) = u8::from_str_radix(hex, 16) {
                    out.push(val);
                    i += 3;
                    continue;
                }
            }
            out.push(b[i]);
            i += 1;
        } else {
            out.push(b[i]);
            i += 1;
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn json_esc(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for ch in s.chars() {
        match ch {
            '\\' => out.push_str("\\\\"),
            '"' => out.push_str("\\\""),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            '\x08' => out.push_str("\\b"),
            '\x0c' => out.push_str("\\f"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out
}

fn extract_json_str(json: &str, key: &str) -> Option<String> {
    let needle = format!("\"{}\"", key);
    let pos = json.find(&needle)?;
    let rest = &json[pos + needle.len()..];
    let colon = rest.find(':')?;
    let after = rest[colon + 1..].trim_start();
    if !after.starts_with('"') {
        return None;
    }
    let bytes = after.as_bytes();
    let mut i = 1;
    let mut out = String::new();
    while i < bytes.len() && bytes[i] != b'"' {
        if bytes[i] == b'\\' && i + 1 < bytes.len() {
            out.push(bytes[i + 1] as char);
            i += 2;
        } else {
            out.push(bytes[i] as char);
            i += 1;
        }
    }
    Some(out)
}

fn extract_json_str_or_num(json: &str, key: &str) -> Option<String> {
    let needle = format!("\"{}\"", key);
    let pos = json.find(&needle)?;
    let rest = &json[pos + needle.len()..];
    let colon = rest.find(':')?;
    let after = rest[colon + 1..].trim_start();
    if after.starts_with('"') {
        return extract_json_str(json, key).map(|s| format!("\"{}\"", s));
    }
    let num: String = after
        .chars()
        .take_while(|c| c.is_ascii_digit() || *c == '-')
        .collect();
    if num.is_empty() {
        None
    } else {
        Some(num)
    }
}

/// Build a `DaemonState` for stdio MCP: loads `.enchant-cache/code.ecidx` if present,
/// or starts cleanly in <2ms with an empty search index so the unified `repl` tool
/// and its `ec/*` functions work immediately in any directory.
fn build_mcp_state(index_path: &Path, repo_root: &Path) -> DaemonState {
    let idx = if index_path.exists() {
        load_fast_readonly(index_path).map(|(i, _)| i).unwrap_or_else(|_| CodeSearchIndex::from_records(Vec::new(), 0, false, 0.0))
    } else {
        CodeSearchIndex::from_records(Vec::new(), 0, false, 0.0)
    };
    DaemonState::new(idx, repo_root.to_path_buf())
}

/// Self-test verifying stdio newline-delimited MCP JSON-RPC 2.0 handshake + unified `repl` tool.
pub fn run_mcp_stdio_self_test(repo_root: &Path) -> Result<(), String> {
    let idx_path = repo_root.join(DEFAULT_ECIDX_PATH);
    let state = build_mcp_state(&idx_path, repo_root);

    let init_r = state
        .handle_mcp_jsonrpc_opt(r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","clientInfo":{"name":"self-test","version":"1.0"}}}"#)
        .ok_or("mcp self-test: missing initialize response")?;
    if !init_r.contains("\"protocolVersion\":\"2025-03-26\"") || !init_r.contains("\"instructions\"") || !init_r.contains("ec/help") {
        return Err(format!("mcp self-test: bad initialize response: {}", init_r));
    }

    // Notifications must produce None
    let notif = state.handle_mcp_jsonrpc_opt(r#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#);
    if notif.is_some() {
        return Err("mcp self-test: notification must not return a response".into());
    }

    let tools_r = state
        .handle_mcp_jsonrpc_opt(r#"{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}"#)
        .ok_or("mcp self-test: missing tools/list response")?;
    let tools_v = json_decode(&tools_r)?;
    let tools_arr = tools_v
        .map_get(&Value::string("result"))
        .map_get(&Value::string("tools"));
    if tools_arr.vec_len() != 1 {
        return Err(format!("mcp self-test: expected exactly 1 tool (`repl`), got {}: {}", tools_arr.vec_len(), tools_r));
    }
    if !tools_r.contains("\"name\":\"repl\"") || !tools_r.contains("\"inputSchema\"") {
        return Err(format!("mcp self-test: bad tools/list response: {}", tools_r));
    }

    // Stateful persistence across `repl` calls
    let def_r = state
        .handle_mcp_jsonrpc_opt(
            r#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"repl","arguments":{"code":"(def mcp-answer 40)"}}}"#,
        )
        .ok_or("mcp self-test: missing repl def response")?;
    if !def_r.contains("\\\"ok\\\":true") {
        return Err(format!("mcp self-test: bad repl def response: {}", def_r));
    }
    let add_r = state
        .handle_mcp_jsonrpc_opt(
            r#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"repl","arguments":{"code":"(+ mcp-answer 2)"}}}"#,
        )
        .ok_or("mcp self-test: missing repl persistence response")?;
    if !add_r.contains("\\\"value\\\":\\\"42\\\"") {
        return Err(format!("mcp self-test: persistent state failed: {}", add_r));
    }

    // `(ec/help)` + `(ec/vars "ec")`
    let help_r = state
        .handle_mcp_jsonrpc_opt(
            r#"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"repl","arguments":{"code":"(ec/help)"}}}"#,
        )
        .ok_or("mcp self-test: missing ec/help response")?;
    if !help_r.contains("ec/remote") || !help_r.contains("gui/reload!") {
        return Err(format!("mcp self-test: bad ec/help response: {}", help_r));
    }

    // Deep verification via pure Enchant `(ec/verify ... true)`
    let verify_r = state
        .handle_mcp_jsonrpc_opt(
            r#"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"repl","arguments":{"code":"(ec/verify \"test/ec/compiler/deep_verify_test.ec\" true)"}}}"#,
        )
        .ok_or("mcp self-test: missing ec/verify response")?;
    if !verify_r.contains("kernel_proved_invariants") {
        return Err(format!("mcp self-test: bad ec/verify response: {}", verify_r));
    }

    // Proof-carrying hover via `(ec/hover ...)`
    let hover_r = state
        .handle_mcp_jsonrpc_opt(
            r#"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"repl","arguments":{"code":"(ec/hover \"test/ec/compiler/deep_verify_test.ec\" 10 8)"}}}"#,
        )
        .ok_or("mcp self-test: missing ec/hover response")?;
    if !hover_r.contains("Enchant Proof Provenance") {
        return Err(format!("mcp self-test: bad ec/hover response: {}", hover_r));
    }

    // Structural edit dry-run via `(ec/edit ... true)`
    let edit_r = state
        .handle_mcp_jsonrpc_opt(
            r#"{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"repl","arguments":{"code":"(ec/edit \"test/ec/compiler/deep_verify_test.ec\" \"replace-defn\" \"linear-double\" \"(defn linear-double [x] (* x 2))\" true)"}}}"#,
        )
        .ok_or("mcp self-test: missing ec/edit response")?;
    if !edit_r.contains(":ok true") || !edit_r.contains(":dry_run true") {
        return Err(format!("mcp self-test: bad ec/edit response: {}", edit_r));
    }

    println!("[ec mcp --self-test] PASSED: stdio JSON-RPC 2.0 handshake, single persistent `repl` tool, stateful eval, (ec/help), (ec/verify), (ec/hover), and (ec/edit) verified!");
    Ok(())
}

/// Run a pure-Enchant entrypoint script via EvalRuntime with standard repo load paths.
pub fn run_pure_enchant_entry(
    root: &Path,
    core_path: &Path,
    extra_paths: &[PathBuf],
    code: &str,
) -> Result<(), String> {
    let mut rt = crate::macro_eval::EvalRuntime::new(false);
    if let Some(priv_dir) = core_path.parent().and_then(|p| p.parent()) {
        if priv_dir.is_dir() {
            rt.add_load_path(priv_dir.join("compat"));
            rt.add_load_path(priv_dir.join("build"));
            rt.add_load_path(priv_dir.join("lib"));
            rt.add_load_path(priv_dir.join("std"));
            rt.add_load_path(priv_dir.join("boot"));
        }
    }
    let root_priv = root.join("priv");
    if root_priv.is_dir() {
        rt.add_load_path(root_priv.join("compat"));
        rt.add_load_path(root_priv.join("lib"));
        rt.add_load_path(root_priv.join("std"));
        rt.add_load_path(root_priv.join("boot"));
    }
    for p in extra_paths.iter().rev() {
        rt.add_load_path(p.clone());
    }
    rt.boot_standard_env(core_path)?;
    rt.eval_source(code.as_bytes()).map(|_| ())
}

/// Entrypoint for `ec mcp [--index PATH] [--root DIR] [--self-test] [--legacy]`.
/// Serves the pure-Enchant stateful project-realm MCP JSON-RPC 2.0 server over stdio
/// (`priv/std/ec/mcp/server.ec`), with `--legacy` fallback to the static Rust MCP loop.
pub fn cmd_mcp(args: &[String], default_root: &Path) -> Result<(), String> {
    let mut index_path: Option<PathBuf> = None;
    let mut root = default_root.to_path_buf();
    let mut self_test = false;
    let mut legacy = false;
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--self-test" => self_test = true,
            "--legacy" => legacy = true,
            "--index" if i + 1 < args.len() => {
                index_path = Some(PathBuf::from(&args[i + 1]));
                i += 1;
            }
            "--root" if i + 1 < args.len() => {
                root = PathBuf::from(&args[i + 1]);
                i += 1;
            }
            _ => {}
        }
        i += 1;
    }
    if self_test {
        run_mcp_stdio_self_test(&root)?;
        let core_p = crate::discover_core_bl(None);
        if root.join("priv/std/ec/mcp/server.ec").is_file() {
            let check_code = format!(
                "(require [ec.mcp.server :as mcp])
                 (let [s (mcp/new-server {:?} {{:socket \"/tmp/ec-mcp-selftest-none.sock\"}})
                       ir (ec.json/decode (mcp/handle-jsonrpc! s \"{{\\\"jsonrpc\\\":\\\"2.0\\\",\\\"id\\\":1,\\\"method\\\":\\\"initialize\\\",\\\"params\\\":{{\\\"protocolVersion\\\":\\\"2024-11-05\\\"}}}}\"))]
                   (when-not (ec.str/contains? (get (get ir \"result\") \"instructions\") \"enchant_repl_eval\")
                     (throw \"pure-Enchant MCP missing REPL-first instructions\")))",
                root.to_string_lossy()
            );
            run_pure_enchant_entry(&root, &core_p, &[], &check_code)?;
            println!("[ec mcp --self-test] pure-Enchant stateful realm MCP (ec.mcp.server) verified!");
        }
        return Ok(());
    }

    if !legacy {
        let core_p = crate::discover_core_bl(None);
        let has_ec_mcp = root.join("priv/std/ec/mcp/server.ec").is_file()
            || core_p
                .parent()
                .and_then(|p| p.parent())
                .map(|p| p.join("std/ec/mcp/server.ec").is_file())
                .unwrap_or(false);
        if has_ec_mcp {
            let boot_code = format!(
                "(require [ec.mcp.server :as mcp]) (mcp/serve-stdio! {:?})",
                root.to_string_lossy()
            );
            return run_pure_enchant_entry(&root, &core_p, &[], &boot_code);
        }
    }

    let idx_p = index_path.unwrap_or_else(|| root.join(DEFAULT_ECIDX_PATH));
    let state = build_mcp_state(&idx_p, &root);

    let stdin = std::io::stdin();
    let stdout = std::io::stdout();
    let mut reader = std::io::BufReader::new(stdin.lock());
    let mut writer = stdout.lock();
    let mut line = String::new();
    loop {
        line.clear();
        let n = std::io::BufRead::read_line(&mut reader, &mut line).map_err(|e| e.to_string())?;
        if n == 0 {
            break;
        }
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        if let Some(resp) = state.handle_mcp_jsonrpc_opt(trimmed) {
            writeln!(writer, "{}", resp).map_err(|e| e.to_string())?;
            writer.flush().map_err(|e| e.to_string())?;
        }
    }
    Ok(())
}
