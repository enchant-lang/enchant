//! Interactive REPL (`ec repl`), TCP / Unix-socket REPL (`ec socket-repl`), and
//! native Bencode nREPL server over TCP or Unix domain socket (`ec nrepl-server`).
//!
//! Zero external crates. Uses `EvalRuntime` with embedded `core.bl` + `compat.ec`
//! fallback so all three work standalone with no local repository checkout.

use crate::ecimg;
use crate::literate;
use crate::macro_eval::{pr_str_val, EnvFrame, EvalRuntime};
use crate::reader::{Reader, ReaderArena};
use crate::value::{intern_atom, Value};
use std::collections::{BTreeMap, HashMap};
use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::TcpListener;
#[cfg(unix)]
use std::os::unix::fs::PermissionsExt;
#[cfg(unix)]
use std::os::unix::net::UnixListener;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;

// ============================================================================
// Shared REPL Session & Form Balance
// ============================================================================

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FormBalance {
    Empty,
    Incomplete,
    Complete,
    Unbalanced(char),
}

/// Inspect whether `src` contains a complete, incomplete, or unbalanced Lisp form,
/// properly ignoring string literals (with `\"` escapes) and `;` line comments.
pub fn check_form_balance(src: &str) -> FormBalance {
    let bytes = src.as_bytes();
    let mut i = 0usize;
    let mut stack: Vec<u8> = Vec::new();
    let mut saw_token = false;
    let mut in_string = false;

    while i < bytes.len() {
        let b = bytes[i];
        if in_string {
            if b == b'\\' {
                i += 2;
                continue;
            }
            if b == b'"' {
                in_string = false;
            }
            i += 1;
            continue;
        }
        match b {
            b';' => {
                while i < bytes.len() && bytes[i] != b'\n' {
                    i += 1;
                }
            }
            b'"' => {
                saw_token = true;
                in_string = true;
                i += 1;
            }
            b'(' | b'[' | b'{' => {
                saw_token = true;
                stack.push(b);
                i += 1;
            }
            b')' | b']' | b'}' => {
                saw_token = true;
                let expected = match b {
                    b')' => b'(',
                    b']' => b'[',
                    _ => b'{',
                };
                match stack.pop() {
                    Some(open) if open == expected => {}
                    _ => return FormBalance::Unbalanced(b as char),
                }
                i += 1;
            }
            b' ' | b'\t' | b'\r' | b'\n' | b',' => {
                i += 1;
            }
            _ => {
                saw_token = true;
                i += 1;
            }
        }
    }

    if in_string || !stack.is_empty() {
        FormBalance::Incomplete
    } else if !saw_token {
        FormBalance::Empty
    } else {
        FormBalance::Complete
    }
}

pub struct ReplConfig {
    pub extra_paths: Vec<PathBuf>,
    pub core_path: PathBuf,
    pub image_path: Option<PathBuf>,
    pub init_file: Option<PathBuf>,
}

pub struct ReplState {
    pub rt: EvalRuntime,
    star1: Value,
    star2: Value,
    star3: Value,
    star_e: Value,
}

impl ReplState {
    pub fn boot(cfg: &ReplConfig, capture_output: bool) -> Result<Self, String> {
        let mut rt = if let Some(ref img_p) = cfg.image_path {
            let bytes = std::fs::read(img_p)
                .map_err(|e| format!("read image {}: {}", img_p.display(), e))?;
            let mut loaded = ecimg::load_ecimg(&bytes)?;
            loaded.silent = capture_output;
            loaded
        } else {
            let mut rt = EvalRuntime::new(capture_output);
            if let Some(priv_dir) = cfg.core_path.parent().and_then(|p| p.parent()) {
                if priv_dir.is_dir() {
                    rt.add_load_path(priv_dir.join("compat"));
                    rt.add_load_path(priv_dir.join("build"));
                    rt.add_load_path(priv_dir.join("lib"));
                    rt.add_load_path(priv_dir.join("std"));
                    rt.add_load_path(priv_dir.join("boot"));
                }
            }
            rt.boot_standard_env(&cfg.core_path)?;
            rt
        };

        if let Ok(cwd) = std::env::current_dir() {
            if let Some(env_bl) = crate::discover_env_bl(&cwd) {
                crate::apply_env_bl(&mut rt, &env_bl);
            }
        }
        for p in cfg.extra_paths.iter().rev() {
            rt.add_load_path(p.clone());
        }

        rt.set_current_ns("user".to_string());
        if let Some(ref init) = cfg.init_file {
            if let Some(parent) = init.parent() {
                if !parent.as_os_str().is_empty() {
                    rt.add_load_path(parent.to_path_buf());
                }
            }
            let src = literate::load_source_bytes(init)?;
            let _ = rt.eval_source(&src)?;
        }

        let mut st = Self {
            rt,
            star1: Value::nil(),
            star2: Value::nil(),
            star3: Value::nil(),
            star_e: Value::nil(),
        };
        st.sync_repl_vars();
        Ok(st)
    }

    fn sync_repl_vars(&mut self) {
        self.rt.define_var(intern_atom("*1"), self.star1.clone());
        self.rt.define_var(intern_atom("*2"), self.star2.clone());
        self.rt.define_var(intern_atom("*3"), self.star3.clone());
        self.rt.define_var(intern_atom("*e"), self.star_e.clone());
    }

    pub fn eval_code(
        &mut self,
        code: &str,
        ns_override: Option<&str>,
    ) -> (Result<Value, String>, String, String) {
        if let Some(ns) = ns_override {
            if !ns.is_empty() && ns != self.rt.current_ns {
                self.rt.set_current_ns(ns.to_string());
            }
        }

        self.rt.output_log.clear();
        let bytes = code.as_bytes();
        let mut ra = ReaderArena::new();
        let res = match Reader::read_all(bytes, &mut ra) {
            Err(e) => Err(format!("syntax error: {}", e.msg)),
            Ok(forms) => {
                let env = EnvFrame::default();
                let mut last = Value::nil();
                let mut err: Option<String> = None;
                for fid in &forms {
                    let v = EvalRuntime::form_to_value(bytes, &ra, *fid);
                    match self.rt.eval_val(&v, &env) {
                        Ok(val) => last = val,
                        Err(e) => {
                            err = Some(e);
                            break;
                        }
                    }
                }
                match err {
                    Some(e) => Err(e),
                    None => Ok(last),
                }
            }
        };

        let captured = if self.rt.output_log.is_empty() {
            String::new()
        } else {
            let mut s = self.rt.output_log.join("\n");
            s.push('\n');
            self.rt.output_log.clear();
            s
        };

        match &res {
            Ok(val) => {
                self.star3 = self.star2.clone();
                self.star2 = self.star1.clone();
                self.star1 = val.clone();
                self.sync_repl_vars();
            }
            Err(e) => {
                self.star_e = Value::string(e);
                self.sync_repl_vars();
            }
        }

        let active_ns = self.rt.current_ns.clone();
        (res, captured, active_ns)
    }

    pub fn load_file(&mut self, path: &Path) -> (Result<Value, String>, String, String) {
        match literate::load_source_bytes(path) {
            Ok(bytes) => {
                let code = String::from_utf8_lossy(&bytes).into_owned();
                self.eval_code(&code, None)
            }
            Err(e) => (Err(e), String::new(), self.rt.current_ns.clone()),
        }
    }
}

fn parse_host_port(spec: &str, default_host: &str) -> Result<(String, u16), String> {
    if let Some((h, p)) = spec.rsplit_once(':') {
        let port = p
            .parse::<u16>()
            .map_err(|_| format!("invalid port in '{}'", spec))?;
        let host = if h.is_empty() { default_host } else { h };
        Ok((host.to_string(), port))
    } else {
        let port = spec
            .parse::<u16>()
            .map_err(|_| format!("invalid [host:]port '{}'", spec))?;
        Ok((default_host.to_string(), port))
    }
}

#[cfg(unix)]
fn bind_unix_socket(path: &Path, label: &str) -> Result<UnixListener, String> {
    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() {
            let _ = std::fs::create_dir_all(parent);
        }
    }
    let _ = std::fs::remove_file(path);
    let listener = UnixListener::bind(path)
        .map_err(|e| format!("{} bind({}): {}", label, path.display(), e))?;
    let _ = std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600));
    Ok(listener)
}

// ============================================================================
// 1. Interactive Terminal REPL (`ec repl`)
// ============================================================================

fn stdin_is_tty() -> bool {
    #[cfg(unix)]
    {
        extern "C" {
            fn isatty(fd: i32) -> i32;
        }
        unsafe { isatty(0) != 0 }
    }
    #[cfg(not(unix))]
    {
        false
    }
}

fn handle_meta_command(
    trimmed: &str,
    st: &mut ReplState,
    cfg: &ReplConfig,
    capture_output: bool,
    out: &mut dyn Write,
) -> Option<bool> {
    match trimmed {
        ":q" | ":quit" | ":exit" | ":repl/quit" => return Some(true),
        ":help" | ":h" => {
            // Hard cutover: render REPL :help via pure-Enchant Loom `ec.repl/help-view`
            let rendered = st.rt.eval_source(
                br#"(do (require '[ec.repl :as _r]) (require '[ec.surface.targets :as _t]) (_t/render-tui (_r/help-view) {:color? false :palette :workstation}))"#
            );
            if let Ok(v) = rendered {
                let mut scratch = [0u8; 5];
                if let Some(s) = v.as_str(&mut scratch) {
                    let _ = write!(out, "{}", s);
                    return Some(false);
                }
            }
            let _ = writeln!(out, "REPL commands: :help :ns :vars :load <file> :reset :quit");
            return Some(false);
        }
        ":ns" => {
            let _ = writeln!(out, "{}", st.rt.current_ns);
            return Some(false);
        }
        ":vars" => {
            let syms = st.rt.list_visible_symbols();
            let _ = writeln!(out, "{} visible symbols (ns={}):", syms.len(), st.rt.current_ns);
            for (name, kind) in syms.iter().take(60) {
                let _ = writeln!(out, "  {:<28} ({})", name, kind);
            }
            if syms.len() > 60 {
                let _ = writeln!(out, "  ... and {} more", syms.len() - 60);
            }
            return Some(false);
        }
        ":reset" => {
            match ReplState::boot(cfg, capture_output) {
                Ok(fresh) => {
                    *st = fresh;
                    let _ = writeln!(out, "REPL runtime reset.");
                }
                Err(e) => {
                    let _ = writeln!(out, "error resetting REPL: {}", e);
                }
            }
            return Some(false);
        }
        _ if trimmed.starts_with(":load ") => {
            let path_s = trimmed[":load ".len()..].trim().trim_matches('"');
            let (res, cap, _) = st.load_file(Path::new(path_s));
            if !cap.is_empty() {
                let _ = write!(out, "{}", cap);
            }
            match res {
                Ok(val) => {
                    let _ = writeln!(out, "{}", pr_str_val(&val));
                }
                Err(e) => {
                    let _ = writeln!(out, "error: {}", e);
                }
            }
            return Some(false);
        }
        _ => None,
    }
}

pub fn cmd_repl(
    args: &[String],
    extra_paths: &[PathBuf],
    core_path: &Path,
) -> Result<(), String> {
    let mut cfg = ReplConfig {
        extra_paths: extra_paths.to_vec(),
        core_path: core_path.to_path_buf(),
        image_path: None,
        init_file: None,
    };
    let mut socket_spec: Option<String> = None;

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "-p" | "--path" if i + 1 < args.len() => {
                cfg.extra_paths.push(PathBuf::from(&args[i + 1]));
                i += 2;
            }
            "--core" if i + 1 < args.len() => {
                cfg.core_path = PathBuf::from(&args[i + 1]);
                i += 2;
            }
            "--image" if i + 1 < args.len() => {
                cfg.image_path = Some(PathBuf::from(&args[i + 1]));
                i += 2;
            }
            "--init" | "-i" if i + 1 < args.len() => {
                cfg.init_file = Some(PathBuf::from(&args[i + 1]));
                i += 2;
            }
            "--socket" => {
                if i + 1 < args.len() && !args[i + 1].starts_with('-') {
                    socket_spec = Some(args[i + 1].clone());
                    i += 2;
                } else {
                    socket_spec = Some("127.0.0.1:1666".to_string());
                    i += 1;
                }
            }
            _ => i += 1,
        }
    }

    if let Some(spec) = socket_spec {
        let mut sargs = Vec::new();
        if spec.contains('/') || spec.ends_with(".sock") {
            sargs.push("--socket".into());
            sargs.push(spec);
        } else {
            sargs.push(spec);
        }
        if let Some(ref img) = cfg.image_path {
            sargs.push("--image".into());
            sargs.push(img.display().to_string());
        }
        if let Some(ref init) = cfg.init_file {
            sargs.push("--init".into());
            sargs.push(init.display().to_string());
        }
        return cmd_socket_repl(&sargs, &cfg.extra_paths, &cfg.core_path);
    }

    let interactive = stdin_is_tty();
    let mut st = ReplState::boot(&cfg, false)?;
    if interactive {
        let ec_banner_cmd = format!(
            r#"(do (require '[ec.repl :as _r]) (_r/print-banner! "{}" "{}" {{:palette :workstation}}))"#,
            crate::cli::VERSION,
            st.rt.current_ns
        );
        if st.rt.eval_source(ec_banner_cmd.as_bytes()).is_err() {
            println!(
                "Enchant {} native REPL (ns: {}) — :help for commands, :quit or Ctrl-D to exit",
                crate::cli::VERSION,
                st.rt.current_ns
            );
        }
    }

    let stdin = io::stdin();
    let mut reader = BufReader::new(stdin.lock());
    let mut stdout = io::stdout();
    let mut buf = String::new();
    let mut line = String::new();

    loop {
        if interactive {
            if buf.is_empty() {
                let _ = write!(stdout, "{}=> ", st.rt.current_ns);
            } else {
                let pad = " ".repeat(st.rt.current_ns.len().saturating_sub(1));
                let _ = write!(stdout, "{}... ", pad);
            }
            let _ = stdout.flush();
        }

        line.clear();
        let n = reader.read_line(&mut line).map_err(|e| e.to_string())?;
        if n == 0 {
            if interactive {
                println!();
            }
            break;
        }

        if buf.is_empty() {
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            if let Some(should_quit) =
                handle_meta_command(trimmed, &mut st, &cfg, false, &mut stdout)
            {
                let _ = stdout.flush();
                if should_quit {
                    break;
                }
                continue;
            }
        }

        buf.push_str(&line);
        match check_form_balance(&buf) {
            FormBalance::Empty => {
                buf.clear();
            }
            FormBalance::Incomplete => {
                continue;
            }
            FormBalance::Unbalanced(ch) => {
                eprintln!("syntax error: unmatched '{}'", ch);
                buf.clear();
            }
            FormBalance::Complete => {
                let code = std::mem::take(&mut buf);
                let (res, _, _) = st.eval_code(&code, None);
                match res {
                    Ok(val) => {
                        let _ = writeln!(stdout, "{}", pr_str_val(&val));
                    }
                    Err(e) => {
                        eprintln!("error: {}", e);
                    }
                }
                let _ = stdout.flush();
            }
        }
    }
    Ok(())
}

// ============================================================================
// 2. TCP / Unix-Socket REPL (`ec socket-repl`)
// ============================================================================

fn serve_socket_repl_stream<R: Read, W: Write>(
    read_half: R,
    mut writer: W,
    shared: Arc<Mutex<ReplState>>,
    cfg: Arc<ReplConfig>,
) {
    let mut reader = BufReader::new(read_half);
    let mut buf = String::new();
    let mut line = String::new();

    let init_ns = shared.lock().unwrap().rt.current_ns.clone();
    let _ = writeln!(
        writer,
        "Enchant {} socket REPL (ns: {}) — :help for commands, :repl/quit to disconnect",
        crate::cli::VERSION,
        init_ns
    );

    loop {
        let ns = shared.lock().unwrap().rt.current_ns.clone();
        if buf.is_empty() {
            if write!(writer, "{}=> ", ns).is_err() || writer.flush().is_err() {
                break;
            }
        } else if write!(writer, "... ").is_err() || writer.flush().is_err() {
            break;
        }

        line.clear();
        match reader.read_line(&mut line) {
            Ok(0) | Err(_) => break,
            Ok(_) => {}
        }

        if buf.is_empty() {
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            let mut st = shared.lock().unwrap();
            if let Some(should_quit) =
                handle_meta_command(trimmed, &mut st, &cfg, true, &mut writer)
            {
                let _ = writer.flush();
                if should_quit {
                    break;
                }
                continue;
            }
        }

        buf.push_str(&line);
        match check_form_balance(&buf) {
            FormBalance::Empty => {
                buf.clear();
            }
            FormBalance::Incomplete => continue,
            FormBalance::Unbalanced(ch) => {
                let _ = writeln!(writer, "syntax error: unmatched '{}'", ch);
                let _ = writer.flush();
                buf.clear();
            }
            FormBalance::Complete => {
                let code = std::mem::take(&mut buf);
                let (res, cap, _) = {
                    let mut st = shared.lock().unwrap();
                    st.eval_code(&code, None)
                };
                if !cap.is_empty() {
                    let _ = write!(writer, "{}", cap);
                }
                match res {
                    Ok(val) => {
                        let _ = writeln!(writer, "{}", pr_str_val(&val));
                    }
                    Err(e) => {
                        let _ = writeln!(writer, "error: {}", e);
                    }
                }
                if writer.flush().is_err() {
                    break;
                }
            }
        }
    }
}

pub fn cmd_socket_repl(
    args: &[String],
    extra_paths: &[PathBuf],
    core_path: &Path,
) -> Result<(), String> {
    let mut host = "127.0.0.1".to_string();
    let mut port: u16 = 1666;
    let mut unix_socket: Option<PathBuf> = None;
    let mut cfg = ReplConfig {
        extra_paths: extra_paths.to_vec(),
        core_path: core_path.to_path_buf(),
        image_path: None,
        init_file: None,
    };

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--host" if i + 1 < args.len() => {
                host = args[i + 1].clone();
                i += 2;
            }
            "--port" if i + 1 < args.len() => {
                port = args[i + 1]
                    .parse::<u16>()
                    .map_err(|_| format!("invalid --port '{}'", args[i + 1]))?;
                i += 2;
            }
            "--socket" if i + 1 < args.len() => {
                unix_socket = Some(PathBuf::from(&args[i + 1]));
                i += 2;
            }
            "-p" | "--path" if i + 1 < args.len() => {
                cfg.extra_paths.push(PathBuf::from(&args[i + 1]));
                i += 2;
            }
            "--core" if i + 1 < args.len() => {
                cfg.core_path = PathBuf::from(&args[i + 1]);
                i += 2;
            }
            "--image" if i + 1 < args.len() => {
                cfg.image_path = Some(PathBuf::from(&args[i + 1]));
                i += 2;
            }
            "--init" | "-i" if i + 1 < args.len() => {
                cfg.init_file = Some(PathBuf::from(&args[i + 1]));
                i += 2;
            }
            s if !s.starts_with('-') => {
                if s.contains('/') || s.ends_with(".sock") {
                    unix_socket = Some(PathBuf::from(s));
                } else {
                    let (h, p) = parse_host_port(s, &host)?;
                    host = h;
                    port = p;
                }
                i += 1;
            }
            _ => i += 1,
        }
    }

    let state = Arc::new(Mutex::new(ReplState::boot(&cfg, true)?));
    let cfg = Arc::new(cfg);

    #[cfg(unix)]
    if let Some(ref sock_path) = unix_socket {
        let listener = bind_unix_socket(sock_path, "socket-repl")?;
        println!("Enchant socket REPL listening on unix://{}", sock_path.display());
        let _ = io::stdout().flush();
        for incoming in listener.incoming() {
            match incoming {
                Ok(stream) => {
                    if let Ok(writer) = stream.try_clone() {
                        let st = Arc::clone(&state);
                        let c = Arc::clone(&cfg);
                        thread::spawn(move || serve_socket_repl_stream(stream, writer, st, c));
                    }
                }
                Err(e) => eprintln!("[ec socket-repl] accept error: {}", e),
            }
        }
        return Ok(());
    }
    #[cfg(not(unix))]
    if unix_socket.is_some() {
        return Err("Unix domain sockets are only supported on Unix platforms".into());
    }

    let bind_addr = format!("{}:{}", host, port);
    let listener = TcpListener::bind(&bind_addr)
        .map_err(|e| format!("socket-repl bind({}): {}", bind_addr, e))?;
    let actual = listener.local_addr().map_err(|e| e.to_string())?;
    println!("Enchant socket REPL listening on {}", actual);
    let _ = io::stdout().flush();

    for incoming in listener.incoming() {
        match incoming {
            Ok(stream) => {
                if let Ok(writer) = stream.try_clone() {
                    let st = Arc::clone(&state);
                    let c = Arc::clone(&cfg);
                    thread::spawn(move || serve_socket_repl_stream(stream, writer, st, c));
                }
            }
            Err(e) => {
                eprintln!("[ec socket-repl] accept error: {}", e);
            }
        }
    }
    Ok(())
}

// ============================================================================
// 3. Bencode Codec & Native nREPL Server (`ec nrepl-server`)
// ============================================================================

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BVal {
    Int(i64),
    Bytes(Vec<u8>),
    List(Vec<BVal>),
    Dict(BTreeMap<Vec<u8>, BVal>),
}

impl BVal {
    pub fn str_val(s: &str) -> Self {
        BVal::Bytes(s.as_bytes().to_vec())
    }

    pub fn as_str(&self) -> Option<&str> {
        match self {
            BVal::Bytes(b) => std::str::from_utf8(b).ok(),
            _ => None,
        }
    }

    pub fn dict_get_str(&self, key: &str) -> Option<&str> {
        match self {
            BVal::Dict(m) => m.get(key.as_bytes()).and_then(|v| v.as_str()),
            _ => None,
        }
    }

    pub fn encode(&self, out: &mut Vec<u8>) {
        match self {
            BVal::Int(n) => {
                out.push(b'i');
                out.extend_from_slice(n.to_string().as_bytes());
                out.push(b'e');
            }
            BVal::Bytes(b) => {
                out.extend_from_slice(b.len().to_string().as_bytes());
                out.push(b':');
                out.extend_from_slice(b);
            }
            BVal::List(xs) => {
                out.push(b'l');
                for x in xs {
                    x.encode(out);
                }
                out.push(b'e');
            }
            BVal::Dict(m) => {
                out.push(b'd');
                for (k, v) in m {
                    out.extend_from_slice(k.len().to_string().as_bytes());
                    out.push(b':');
                    out.extend_from_slice(k);
                    v.encode(out);
                }
                out.push(b'e');
            }
        }
    }

    pub fn to_bytes(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(128);
        self.encode(&mut out);
        out
    }
}

fn read_byte<R: Read>(r: &mut R) -> io::Result<Option<u8>> {
    let mut b = [0u8; 1];
    match r.read(&mut b)? {
        0 => Ok(None),
        _ => Ok(Some(b[0])),
    }
}

const MAX_BENCODE_DEPTH: usize = 64;
const MAX_BENCODE_STR_LEN: usize = 32 * 1024 * 1024;
const MAX_BENCODE_INT_LEN: usize = 32;

pub fn decode_bencode<R: Read>(r: &mut R) -> io::Result<Option<BVal>> {
    let Some(first) = read_byte(r)? else {
        return Ok(None);
    };
    decode_bencode_with_first(r, first, 0).map(Some)
}

fn decode_bencode_with_first<R: Read>(r: &mut R, first: u8, depth: usize) -> io::Result<BVal> {
    if depth > MAX_BENCODE_DEPTH {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "bencode nesting depth exceeded",
        ));
    }
    match first {
        b'i' => {
            let mut num = Vec::new();
            loop {
                let b = read_byte(r)?.ok_or_else(|| {
                    io::Error::new(io::ErrorKind::UnexpectedEof, "truncated bencode int")
                })?;
                if b == b'e' {
                    break;
                }
                if num.len() >= MAX_BENCODE_INT_LEN {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        "bencode int exceeds maximum length",
                    ));
                }
                num.push(b);
            }
            let s = std::str::from_utf8(&num)
                .map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "invalid utf8 int"))?;
            let n = s
                .parse::<i64>()
                .map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "invalid bencode int"))?;
            Ok(BVal::Int(n))
        }
        b'l' => {
            let mut items = Vec::new();
            loop {
                let b = read_byte(r)?.ok_or_else(|| {
                    io::Error::new(io::ErrorKind::UnexpectedEof, "truncated bencode list")
                })?;
                if b == b'e' {
                    break;
                }
                items.push(decode_bencode_with_first(r, b, depth + 1)?);
            }
            Ok(BVal::List(items))
        }
        b'd' => {
            let mut map = BTreeMap::new();
            loop {
                let b = read_byte(r)?.ok_or_else(|| {
                    io::Error::new(io::ErrorKind::UnexpectedEof, "truncated bencode dict")
                })?;
                if b == b'e' {
                    break;
                }
                let k = match decode_bencode_with_first(r, b, depth + 1)? {
                    BVal::Bytes(kb) => kb,
                    _ => {
                        return Err(io::Error::new(
                            io::ErrorKind::InvalidData,
                            "bencode dict key must be byte string",
                        ));
                    }
                };
                let vf = read_byte(r)?.ok_or_else(|| {
                    io::Error::new(io::ErrorKind::UnexpectedEof, "missing bencode dict value")
                })?;
                let v = decode_bencode_with_first(r, vf, depth + 1)?;
                map.insert(k, v);
            }
            Ok(BVal::Dict(map))
        }
        b'0'..=b'9' => {
            let mut len_buf = vec![first];
            loop {
                let b = read_byte(r)?.ok_or_else(|| {
                    io::Error::new(io::ErrorKind::UnexpectedEof, "truncated bencode len")
                })?;
                if b == b':' {
                    break;
                }
                if len_buf.len() >= MAX_BENCODE_INT_LEN {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        "bencode length prefix too long",
                    ));
                }
                len_buf.push(b);
            }
            let len_s = std::str::from_utf8(&len_buf)
                .map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "invalid bencode len"))?;
            let len = len_s
                .parse::<usize>()
                .map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "bad bencode len"))?;
            if len > MAX_BENCODE_STR_LEN {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    format!("bencode byte string length {} exceeds limit {}", len, MAX_BENCODE_STR_LEN),
                ));
            }
            let mut buf = vec![0u8; len];
            r.read_exact(&mut buf)?;
            Ok(BVal::Bytes(buf))
        }
        other => Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("unexpected bencode byte 0x{:02x}", other),
        )),
    }
}

struct NreplServerState {
    repl: ReplState,
    sessions: HashMap<String, String>, // session_id -> current ns
}

static NEXT_SESSION_ID: AtomicU64 = AtomicU64::new(1);

fn new_session_id() -> String {
    let n = NEXT_SESSION_ID.fetch_add(1, Ordering::Relaxed);
    format!("enchant-session-{:08x}", n)
}

fn bdict(entries: &[(&str, BVal)]) -> BVal {
    let mut m = BTreeMap::new();
    for (k, v) in entries {
        m.insert(k.as_bytes().to_vec(), v.clone());
    }
    BVal::Dict(m)
}

fn blist_str(items: &[&str]) -> BVal {
    BVal::List(items.iter().map(|s| BVal::str_val(s)).collect())
}

fn send_nrepl_msg<W: Write>(
    w: &mut W,
    id: Option<&str>,
    session: Option<&str>,
    mut fields: BTreeMap<Vec<u8>, BVal>,
) -> io::Result<()> {
    if let Some(id_s) = id {
        fields.insert(b"id".to_vec(), BVal::str_val(id_s));
    }
    if let Some(sess_s) = session {
        fields.insert(b"session".to_vec(), BVal::str_val(sess_s));
    }
    let bytes = BVal::Dict(fields).to_bytes();
    w.write_all(&bytes)?;
    w.flush()
}

fn nrepl_describe_payload() -> BTreeMap<Vec<u8>, BVal> {
    let mut ops = BTreeMap::new();
    for op in [
        "clone",
        "close",
        "complete",
        "completions",
        "describe",
        "eval",
        "info",
        "interrupt",
        "load-file",
        "lookup",
        "ls-sessions",
        "stdin",
    ] {
        ops.insert(op.as_bytes().to_vec(), BVal::Dict(BTreeMap::new()));
    }

    let ver_enchant = bdict(&[
        ("version-string", BVal::str_val(crate::cli::VERSION)),
        ("major", BVal::Int(0)),
        ("minor", BVal::Int(1)),
        ("incremental", BVal::Int(0)),
    ]);
    let ver_clojure = bdict(&[
        ("version-string", BVal::str_val("1.11.1")),
        ("major", BVal::Int(1)),
        ("minor", BVal::Int(11)),
        ("incremental", BVal::Int(1)),
    ]);
    let ver_nrepl = bdict(&[
        ("version-string", BVal::str_val("1.0.0")),
        ("major", BVal::Int(1)),
        ("minor", BVal::Int(0)),
        ("incremental", BVal::Int(0)),
    ]);

    let versions = bdict(&[
        ("enchant", ver_enchant),
        ("clojure", ver_clojure),
        ("nrepl", ver_nrepl),
    ]);

    let mut m = BTreeMap::new();
    m.insert(b"ops".to_vec(), BVal::Dict(ops));
    m.insert(b"versions".to_vec(), versions);
    m.insert(b"status".to_vec(), blist_str(&["done"]));
    m
}

fn handle_nrepl_stream<R: Read, W: Write>(
    read_half: R,
    mut writer: W,
    state: Arc<Mutex<NreplServerState>>,
) {
    let mut reader = BufReader::new(read_half);

    while let Ok(Some(msg)) = decode_bencode(&mut reader) {
        let op = msg.dict_get_str("op").unwrap_or("").to_string();
        let id = msg.dict_get_str("id").map(|s| s.to_string());
        let session = msg.dict_get_str("session").map(|s| s.to_string());

        let write_res = match op.as_str() {
            "clone" => {
                let sid = new_session_id();
                {
                    let mut st = state.lock().unwrap_or_else(|e| e.into_inner());
                    let base_ns = session
                        .as_deref()
                        .and_then(|s| st.sessions.get(s).cloned())
                        .unwrap_or_else(|| "user".to_string());
                    st.sessions.insert(sid.clone(), base_ns);
                }
                let mut f = BTreeMap::new();
                f.insert(b"new-session".to_vec(), BVal::str_val(&sid));
                f.insert(b"status".to_vec(), blist_str(&["done"]));
                send_nrepl_msg(&mut writer, id.as_deref(), Some(&sid), f)
            }
            "close" => {
                if let Some(ref sid) = session {
                    state.lock().unwrap_or_else(|e| e.into_inner()).sessions.remove(sid);
                }
                let mut f = BTreeMap::new();
                f.insert(b"status".to_vec(), blist_str(&["done", "session-closed"]));
                send_nrepl_msg(&mut writer, id.as_deref(), session.as_deref(), f)
            }
            "ls-sessions" => {
                let list: Vec<BVal> = state
                    .lock()
                    .unwrap()
                    .sessions
                    .keys()
                    .map(|s| BVal::str_val(s))
                    .collect();
                let mut f = BTreeMap::new();
                f.insert(b"sessions".to_vec(), BVal::List(list));
                f.insert(b"status".to_vec(), blist_str(&["done"]));
                send_nrepl_msg(&mut writer, id.as_deref(), session.as_deref(), f)
            }
            "describe" => send_nrepl_msg(
                &mut writer,
                id.as_deref(),
                session.as_deref(),
                nrepl_describe_payload(),
            ),
            "eval" | "load-file" => {
                let code = if op == "load-file" {
                    msg.dict_get_str("file").unwrap_or("").to_string()
                } else {
                    msg.dict_get_str("code").unwrap_or("").to_string()
                };
                let req_ns = msg.dict_get_str("ns").map(|s| s.to_string());

                let (res, out_str, active_ns) = {
                    let mut st = state.lock().unwrap_or_else(|e| e.into_inner());
                    let target_ns = req_ns.or_else(|| {
                        session
                            .as_deref()
                            .and_then(|s| st.sessions.get(s).cloned())
                    });
                    let (r, cap, ans) = st.repl.eval_code(&code, target_ns.as_deref());
                    if let Some(ref sid) = session {
                        st.sessions.insert(sid.clone(), ans.clone());
                    }
                    (r, cap, ans)
                };

                if !out_str.is_empty() {
                    let mut f = BTreeMap::new();
                    f.insert(b"out".to_vec(), BVal::str_val(&out_str));
                    if send_nrepl_msg(&mut writer, id.as_deref(), session.as_deref(), f).is_err() {
                        break;
                    }
                }

                match res {
                    Ok(val) => {
                        let mut f = BTreeMap::new();
                        f.insert(b"value".to_vec(), BVal::str_val(&pr_str_val(&val)));
                        f.insert(b"ns".to_vec(), BVal::str_val(&active_ns));
                        if send_nrepl_msg(&mut writer, id.as_deref(), session.as_deref(), f)
                            .is_err()
                        {
                            break;
                        }
                        let mut done = BTreeMap::new();
                        done.insert(b"status".to_vec(), blist_str(&["done"]));
                        send_nrepl_msg(&mut writer, id.as_deref(), session.as_deref(), done)
                    }
                    Err(e) => {
                        let mut ef = BTreeMap::new();
                        ef.insert(b"err".to_vec(), BVal::str_val(&format!("{}\n", e)));
                        if send_nrepl_msg(&mut writer, id.as_deref(), session.as_deref(), ef)
                            .is_err()
                        {
                            break;
                        }
                        let mut done = BTreeMap::new();
                        done.insert(b"ex".to_vec(), BVal::str_val(&e));
                        done.insert(b"root-ex".to_vec(), BVal::str_val(&e));
                        done.insert(b"status".to_vec(), blist_str(&["eval-error", "done"]));
                        send_nrepl_msg(&mut writer, id.as_deref(), session.as_deref(), done)
                    }
                }
            }
            "completions" | "complete" => {
                let prefix = msg
                    .dict_get_str("prefix")
                    .or_else(|| msg.dict_get_str("symbol"))
                    .unwrap_or("")
                    .to_string();
                let (ns_name, matches) = {
                    let st = state.lock().unwrap_or_else(|e| e.into_inner());
                    let ns = st.repl.rt.current_ns.clone();
                    let syms = st.repl.rt.list_visible_symbols();
                    let m: Vec<(String, &'static str)> = syms
                        .into_iter()
                        .filter(|(name, _)| name.starts_with(&prefix))
                        .take(50)
                        .collect();
                    (ns, m)
                };
                let items: Vec<BVal> = matches
                    .into_iter()
                    .map(|(cand, kind)| {
                        bdict(&[
                            ("candidate", BVal::str_val(&cand)),
                            ("type", BVal::str_val(kind)),
                            ("ns", BVal::str_val(&ns_name)),
                        ])
                    })
                    .collect();
                let mut f = BTreeMap::new();
                f.insert(b"completions".to_vec(), BVal::List(items));
                f.insert(b"status".to_vec(), blist_str(&["done"]));
                send_nrepl_msg(&mut writer, id.as_deref(), session.as_deref(), f)
            }
            "info" | "lookup" => {
                let sym = msg
                    .dict_get_str("symbol")
                    .or_else(|| msg.dict_get_str("sym"))
                    .unwrap_or("")
                    .to_string();
                let found = {
                    let st = state.lock().unwrap_or_else(|e| e.into_inner());
                    let val_opt = st.repl.rt.resolve_symbol(intern_atom(&sym));
                    val_opt.map(|v| (st.repl.rt.current_ns.clone(), EvalRuntime::value_type_tag(&v)))
                };
                let mut f = BTreeMap::new();
                if let Some((ns, tag)) = found {
                    f.insert(b"ns".to_vec(), BVal::str_val(&ns));
                    f.insert(b"name".to_vec(), BVal::str_val(&sym));
                    f.insert(
                        b"doc".to_vec(),
                        BVal::str_val(&format!("Enchant {} ({})", tag, sym)),
                    );
                    f.insert(b"status".to_vec(), blist_str(&["done"]));
                } else {
                    f.insert(b"status".to_vec(), blist_str(&["done", "no-info"]));
                }
                send_nrepl_msg(&mut writer, id.as_deref(), session.as_deref(), f)
            }
            "interrupt" | "stdin" => {
                let mut f = BTreeMap::new();
                f.insert(b"status".to_vec(), blist_str(&["done"]));
                send_nrepl_msg(&mut writer, id.as_deref(), session.as_deref(), f)
            }
            _ => {
                let mut f = BTreeMap::new();
                f.insert(
                    b"status".to_vec(),
                    blist_str(&["error", "unknown-op", "done"]),
                );
                send_nrepl_msg(&mut writer, id.as_deref(), session.as_deref(), f)
            }
        };

        if write_res.is_err() {
            break;
        }
    }
}

pub fn cmd_nrepl_server(
    args: &[String],
    extra_paths: &[PathBuf],
    core_path: &Path,
) -> Result<(), String> {
    let mut host = "127.0.0.1".to_string();
    let mut port: u16 = 1667;
    let mut unix_socket: Option<PathBuf> = None;
    let mut port_file: Option<PathBuf> = Some(PathBuf::from(".nrepl-port"));
    let mut cfg = ReplConfig {
        extra_paths: extra_paths.to_vec(),
        core_path: core_path.to_path_buf(),
        image_path: None,
        init_file: None,
    };

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--host" if i + 1 < args.len() => {
                host = args[i + 1].clone();
                i += 2;
            }
            "--port" if i + 1 < args.len() => {
                port = args[i + 1]
                    .parse::<u16>()
                    .map_err(|_| format!("invalid --port '{}'", args[i + 1]))?;
                i += 2;
            }
            "--socket" if i + 1 < args.len() => {
                unix_socket = Some(PathBuf::from(&args[i + 1]));
                i += 2;
            }
            "--port-file" if i + 1 < args.len() => {
                port_file = Some(PathBuf::from(&args[i + 1]));
                i += 2;
            }
            "--no-port-file" => {
                port_file = None;
                i += 1;
            }
            "-p" | "--path" if i + 1 < args.len() => {
                cfg.extra_paths.push(PathBuf::from(&args[i + 1]));
                i += 2;
            }
            "--core" if i + 1 < args.len() => {
                cfg.core_path = PathBuf::from(&args[i + 1]);
                i += 2;
            }
            "--image" if i + 1 < args.len() => {
                cfg.image_path = Some(PathBuf::from(&args[i + 1]));
                i += 2;
            }
            "--init" | "-i" if i + 1 < args.len() => {
                cfg.init_file = Some(PathBuf::from(&args[i + 1]));
                i += 2;
            }
            s if !s.starts_with('-') => {
                if s.contains('/') || s.ends_with(".sock") {
                    unix_socket = Some(PathBuf::from(s));
                } else {
                    let (h, p) = parse_host_port(s, &host)?;
                    host = h;
                    port = p;
                }
                i += 1;
            }
            _ => i += 1,
        }
    }

    let repl = ReplState::boot(&cfg, true)?;
    let state = Arc::new(Mutex::new(NreplServerState {
        repl,
        sessions: HashMap::new(),
    }));

    #[cfg(unix)]
    if let Some(ref sock_path) = unix_socket {
        let listener = bind_unix_socket(sock_path, "nrepl-server")?;
        println!(
            "nREPL server started on unix socket {} - nrepl+unix://{}",
            sock_path.display(),
            sock_path.display()
        );
        let _ = io::stdout().flush();
        for incoming in listener.incoming() {
            match incoming {
                Ok(stream) => {
                    if let Ok(writer) = stream.try_clone() {
                        let st = Arc::clone(&state);
                        thread::spawn(move || handle_nrepl_stream(stream, writer, st));
                    }
                }
                Err(e) => eprintln!("[ec nrepl-server] accept error: {}", e),
            }
        }
        return Ok(());
    }
    #[cfg(not(unix))]
    if unix_socket.is_some() {
        return Err("Unix domain sockets are only supported on Unix platforms".into());
    }

    let bind_addr = format!("{}:{}", host, port);
    let listener = TcpListener::bind(&bind_addr)
        .map_err(|e| format!("nrepl-server bind({}): {}", bind_addr, e))?;
    let actual = listener.local_addr().map_err(|e| e.to_string())?;
    let bound_port = actual.port();

    if let Some(ref pf) = port_file {
        let _ = std::fs::write(pf, format!("{}\n", bound_port));
    }

    println!(
        "nREPL server started on port {} on host {} - nrepl://{}:{}",
        bound_port, host, host, bound_port
    );
    let _ = io::stdout().flush();

    for incoming in listener.incoming() {
        match incoming {
            Ok(stream) => {
                if let Ok(writer) = stream.try_clone() {
                    let st = Arc::clone(&state);
                    thread::spawn(move || handle_nrepl_stream(stream, writer, st));
                }
            }
            Err(e) => {
                eprintln!("[ec nrepl-server] accept error: {}", e);
            }
        }
    }
    Ok(())
}

// ============================================================================
// Unit & In-Process End-to-End Tests (TCP + Unix Domain Sockets)
// ============================================================================

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;
    use std::net::TcpStream;
    #[cfg(unix)]
    use std::os::unix::net::UnixStream;

    #[test]
    fn form_balance_handles_multiline_strings_and_comments() {
        assert_eq!(check_form_balance("   \n  ; comment only"), FormBalance::Empty);
        assert_eq!(check_form_balance("(+ 1 2)"), FormBalance::Complete);
        assert_eq!(
            check_form_balance("(defn f [x]\n  (+ x 1)"),
            FormBalance::Incomplete
        );
        assert_eq!(
            check_form_balance("(str \"hello (world\")"),
            FormBalance::Complete
        );
        assert_eq!(
            check_form_balance("(str \"unterminated"),
            FormBalance::Incomplete
        );
        assert_eq!(
            check_form_balance("(+ 1 2 ; ) in comment\n)"),
            FormBalance::Complete
        );
        assert_eq!(check_form_balance("(+ 1 2))"), FormBalance::Unbalanced(')'));
    }

    #[test]
    fn bencode_roundtrips_all_types() {
        let msg = bdict(&[
            ("op", BVal::str_val("eval")),
            ("code", BVal::str_val("(println \"hi\") (+ 20 22)")),
            ("n", BVal::Int(-42)),
            ("status", blist_str(&["done"])),
        ]);
        let encoded = msg.to_bytes();
        let mut cur = Cursor::new(encoded);
        let decoded = decode_bencode(&mut cur).unwrap().unwrap();
        assert_eq!(decoded, msg);
    }

    #[test]
    fn nrepl_end_to_end_over_tcp() {
        let cfg = ReplConfig {
            extra_paths: vec![],
            core_path: PathBuf::from("nonexistent-uses-embedded-core.bl"),
            image_path: None,
            init_file: None,
        };
        let repl = ReplState::boot(&cfg, true).expect("boot repl");
        let state = Arc::new(Mutex::new(NreplServerState {
            repl,
            sessions: HashMap::new(),
        }));

        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let st_srv = Arc::clone(&state);
        let handle = thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            let writer = stream.try_clone().unwrap();
            handle_nrepl_stream(stream, writer, st_srv);
        });

        let mut client = TcpStream::connect(addr).unwrap();
        let mut reader = BufReader::new(client.try_clone().unwrap());

        // 1. clone
        client
            .write_all(&bdict(&[("op", BVal::str_val("clone")), ("id", BVal::str_val("1"))]).to_bytes())
            .unwrap();
        let r1 = decode_bencode(&mut reader).unwrap().unwrap();
        let sid = r1.dict_get_str("new-session").unwrap().to_string();
        assert!(sid.starts_with("enchant-session-"));

        // 2. describe
        client
            .write_all(
                &bdict(&[
                    ("op", BVal::str_val("describe")),
                    ("id", BVal::str_val("2")),
                    ("session", BVal::str_val(&sid)),
                ])
                .to_bytes(),
            )
            .unwrap();
        let r2 = decode_bencode(&mut reader).unwrap().unwrap();
        assert!(matches!(r2, BVal::Dict(ref m) if m.contains_key(b"ops".as_slice())));

        // 3. eval with println + return value
        client
            .write_all(
                &bdict(&[
                    ("op", BVal::str_val("eval")),
                    ("id", BVal::str_val("3")),
                    ("session", BVal::str_val(&sid)),
                    (
                        "code",
                        BVal::str_val("(println \"hello nrepl\") (map inc [1 2 3])"),
                    ),
                ])
                .to_bytes(),
            )
            .unwrap();
        let r3_out = decode_bencode(&mut reader).unwrap().unwrap();
        assert_eq!(r3_out.dict_get_str("out"), Some("hello nrepl\n"));
        let r3_val = decode_bencode(&mut reader).unwrap().unwrap();
        assert_eq!(r3_val.dict_get_str("value"), Some("(2 3 4)"));
        let r3_done = decode_bencode(&mut reader).unwrap().unwrap();
        assert!(matches!(r3_done, BVal::Dict(ref m) if m.contains_key(b"status".as_slice())));

        // 4. completions
        client
            .write_all(
                &bdict(&[
                    ("op", BVal::str_val("completions")),
                    ("id", BVal::str_val("4")),
                    ("session", BVal::str_val(&sid)),
                    ("prefix", BVal::str_val("ma")),
                ])
                .to_bytes(),
            )
            .unwrap();
        let r4 = decode_bencode(&mut reader).unwrap().unwrap();
        assert!(matches!(r4, BVal::Dict(ref m) if m.contains_key(b"completions".as_slice())));

        // 5. close
        client
            .write_all(
                &bdict(&[
                    ("op", BVal::str_val("close")),
                    ("id", BVal::str_val("5")),
                    ("session", BVal::str_val(&sid)),
                ])
                .to_bytes(),
            )
            .unwrap();
        let _r5 = decode_bencode(&mut reader).unwrap().unwrap();
        drop(client);
        drop(reader);
        handle.join().unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn nrepl_end_to_end_over_unix_socket() {
        let cfg = ReplConfig {
            extra_paths: vec![],
            core_path: PathBuf::from("nonexistent-uses-embedded-core.bl"),
            image_path: None,
            init_file: None,
        };
        let repl = ReplState::boot(&cfg, true).expect("boot repl");
        let state = Arc::new(Mutex::new(NreplServerState {
            repl,
            sessions: HashMap::new(),
        }));

        let sock = std::env::temp_dir().join(format!(
            "enchant-test-nrepl-{}.sock",
            std::process::id()
        ));
        let listener = bind_unix_socket(&sock, "test-nrepl").unwrap();
        let st_srv = Arc::clone(&state);
        let handle = thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            let writer = stream.try_clone().unwrap();
            handle_nrepl_stream(stream, writer, st_srv);
        });

        let mut client = UnixStream::connect(&sock).unwrap();
        let mut reader = BufReader::new(client.try_clone().unwrap());

        client
            .write_all(
                &bdict(&[
                    ("op", BVal::str_val("eval")),
                    ("id", BVal::str_val("1")),
                    ("code", BVal::str_val("(+ 20 22)")),
                ])
                .to_bytes(),
            )
            .unwrap();
        let rv = decode_bencode(&mut reader).unwrap().unwrap();
        assert_eq!(rv.dict_get_str("value"), Some("42"));
        let _done = decode_bencode(&mut reader).unwrap().unwrap();

        drop(client);
        drop(reader);
        handle.join().unwrap();
        let _ = std::fs::remove_file(&sock);
    }

    #[test]
    fn socket_repl_end_to_end_over_tcp() {
        let cfg = Arc::new(ReplConfig {
            extra_paths: vec![],
            core_path: PathBuf::from("nonexistent-uses-embedded-core.bl"),
            image_path: None,
            init_file: None,
        });
        let state = Arc::new(Mutex::new(ReplState::boot(&cfg, true).expect("boot repl")));

        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let st_srv = Arc::clone(&state);
        let cfg_srv = Arc::clone(&cfg);
        let handle = thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            let writer = stream.try_clone().unwrap();
            serve_socket_repl_stream(stream, writer, st_srv, cfg_srv);
        });

        let mut client = TcpStream::connect(addr).unwrap();
        let mut reader = BufReader::new(client.try_clone().unwrap());

        let mut line = String::new();
        reader.read_line(&mut line).unwrap();
        assert!(line.contains("socket REPL"));

        client
            .write_all(b"(defn dbl [x]\n  (* x 2))\n(dbl 21)\n:repl/quit\n")
            .unwrap();
        client.flush().unwrap();

        let mut rest = String::new();
        reader.read_to_string(&mut rest).unwrap();
        assert!(
            rest.contains("42"),
            "expected 42 in socket-repl output, got: {}",
            rest
        );
        handle.join().unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn socket_repl_end_to_end_over_unix_socket() {
        let cfg = Arc::new(ReplConfig {
            extra_paths: vec![],
            core_path: PathBuf::from("nonexistent-uses-embedded-core.bl"),
            image_path: None,
            init_file: None,
        });
        let state = Arc::new(Mutex::new(ReplState::boot(&cfg, true).expect("boot repl")));

        let sock = std::env::temp_dir().join(format!(
            "enchant-test-sockrepl-{}.sock",
            std::process::id()
        ));
        let listener = bind_unix_socket(&sock, "test-sockrepl").unwrap();
        let st_srv = Arc::clone(&state);
        let cfg_srv = Arc::clone(&cfg);
        let handle = thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            let writer = stream.try_clone().unwrap();
            serve_socket_repl_stream(stream, writer, st_srv, cfg_srv);
        });

        let mut client = UnixStream::connect(&sock).unwrap();
        let mut reader = BufReader::new(client.try_clone().unwrap());

        let mut line = String::new();
        reader.read_line(&mut line).unwrap();
        assert!(line.contains("socket REPL"));

        client.write_all(b"(* 6 7)\n:repl/quit\n").unwrap();
        client.flush().unwrap();

        let mut rest = String::new();
        reader.read_to_string(&mut rest).unwrap();
        assert!(rest.contains("42"), "expected 42, got: {}", rest);

        handle.join().unwrap();
        let _ = std::fs::remove_file(&sock);
    }

    #[test]
    fn bencode_rejects_oversized_string_and_excessive_nesting() {
        let mut huge = io::Cursor::new(b"999999999:abc".to_vec());
        let err = decode_bencode(&mut huge).unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::InvalidData);

        let deep_bytes = format!("{}{}", "l".repeat(80), "e".repeat(80)).into_bytes();
        let mut deep = io::Cursor::new(deep_bytes);
        let err2 = decode_bencode(&mut deep).unwrap_err();
        assert_eq!(err2.kind(), io::ErrorKind::InvalidData);
    }
}
