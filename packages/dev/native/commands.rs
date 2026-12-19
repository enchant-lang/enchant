//! Practical Living Workspace (`ec gate`, `ec probe`, `ec watch`, `ec test`).
//!
//! Zero external crates. Gives Enchant application developers and AI agents a
//! unified development loop:
//!   - `ec gate [file...] [--git HEAD] [--run] [--json]`
//!       Check architecture, then verify selected files and optional drift.
//!   - `ec probe <file> [--expr '(...)'] [--json]`
//!       Boots `<file>` in ~1.5 ms, runs verification cells or `--expr`, and prints
//!       exact return value, timing (us), VmHWM, FBIP reuse hits, and ANF purity summary.
//!   - `ec watch <paths...> [--run]`
//!       Lightweight (~4 MB RSS) save-loop watcher running `gate` (+ optional `run`) on edit.
//!   - `ec test-phase1`
//!       Verifies all Phase 1 production guarantees live on `enchant-native`:
//!       acyclic TAG_ATOM_REF + add-watch, O(1) demonitor, OTP links & trap_exit,
//!       preemptive :kill of an infinite loop, Ward reap_realm, O(1) tag-indexed receive,
//!       iterative 100K-Cons drop, and epoll HTTP cold-accept latency.

use crate::anf::{AnfArena, Compiler};
use crate::cli::stdout_is_tty;
use crate::ecidx::{cmd_drift, cmd_radar, DEFAULT_ECIDX_PATH};
use crate::facts::FactTable;
use crate::literate::load_source_bytes;
use crate::macro_eval::{EnvFrame, EvalRuntime};
use crate::mem::MemStats;
use crate::reader::{Reader, ReaderArena};
use crate::tools::{cmd_check, cmd_lint, collect_target_files};
use crate::value::{fbip_stats, reset_fbip_counters, Value};
use std::collections::{BTreeMap, HashMap, VecDeque};
use std::fs;
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::time::{Duration, Instant, SystemTime};

use crate::cli::json_escape as json_esc;

fn boot_runtime_for_file(file: &Path, core_path: &Path, silent: bool) -> Result<EvalRuntime, String> {
    boot_runtime_for_file_in(file, core_path, silent, None)
}

fn boot_runtime_for_file_in(file: &Path, core_path: &Path, silent: bool, realm: Option<u64>) -> Result<EvalRuntime, String> {
    let mut rt = EvalRuntime::new(silent);
    if let Some(rid) = realm {
        rt.realm_id = rid;
        rt.world.write().unwrap().realm_id = rid;
    }
    if let Some(priv_dir) = core_path.parent().and_then(|p| p.parent()) {
        rt.add_builtin_paths(priv_dir, true);
        rt.add_load_path(priv_dir.join("bootstrap"));
    }
    let local_priv = Path::new("runtime");
    if local_priv.is_dir() {
        rt.add_builtin_paths(local_priv, true);
        rt.add_load_path(local_priv.join("bootstrap"));
    }
    if let Some(parent) = file.parent() {
        if !parent.as_os_str().is_empty() {
            rt.add_load_path(parent.to_path_buf());
        }
    }
    rt.boot_standard_env(core_path)?;
    Ok(rt)
}

/// Evaluate a file + optional extra expression, returning (last_val, elapsed_us, defs, pure_defs).
pub fn probe_file_eval(
    file: &Path,
    expr: Option<&str>,
    core_path: &Path,
    fuel: Option<u64>,
) -> Result<(Value, f64, usize, usize, u64, u64), String> {
    let src = load_source_bytes(file)?;
    let mut ra = ReaderArena::new();
    let forms = Reader::read_all(&src, &mut ra).map_err(|e| e.msg)?;
    let mut aa = AnfArena::new();
    let unit = Compiler::compile_unit(&src, &ra, &forms, &mut aa);
    let facts = FactTable::analyze_and_optimize(&mut aa, &unit.defs);
    let defs = facts.summaries.len();
    let pure_defs = facts.summaries.iter().filter(|s| s.pure).count();

    reset_fbip_counters();
    let t0 = Instant::now();
    let mut rt = boot_runtime_for_file(file, core_path, expr.is_some())?;
    rt.fuel_limit = fuel;
    let env = EnvFrame::default();
    let mut last = Value::nil();
    for fid in &forms {
        let v = EvalRuntime::form_to_value(&src, &ra, *fid);
        last = rt.eval_val(&v, &env)?;
    }
    if let Some(ex) = expr {
        let mut era = ReaderArena::new();
        let eforms = Reader::read_all(ex.as_bytes(), &mut era).map_err(|e| e.msg)?;
        for fid in &eforms {
            let v = EvalRuntime::form_to_value(ex.as_bytes(), &era, *fid);
            last = rt.eval_val(&v, &env)?;
        }
    }
    let elapsed_us = t0.elapsed().as_secs_f64() * 1e6;
    let (fbip_hits, fbip_clones) = fbip_stats();
    Ok((last, elapsed_us, defs, pure_defs, fbip_hits, fbip_clones))
}

/// `ec probe <file> [--expr '(...)'] [--json]`
pub fn cmd_probe(args: &[String], core_path: &Path) -> Result<(), String> {
    let mut file: Option<PathBuf> = None;
    let mut expr: Option<String> = None;
    let mut json_mode = false;
    let mut fuel: Option<u64> = Some(5_000_000);
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--expr" | "-e" if i + 1 < args.len() => {
                expr = Some(args[i + 1].clone());
                i += 2;
            }
            "--json" => {
                json_mode = true;
                i += 1;
            }
            "--no-fuel" => {
                fuel = None;
                i += 1;
            }
            s if !s.starts_with('-') && file.is_none() => {
                file = Some(PathBuf::from(s));
                i += 1;
            }
            _ => i += 1,
        }
    }
    let f = file.ok_or("usage: ec probe <file.ec|.bl.org> [--expr '(...)'] [--json]")?;
    let (val, elapsed_us, defs, pure_defs, fbip_hits, fbip_clones) =
        probe_file_eval(&f, expr.as_deref(), core_path, fuel)?;
    let mem = MemStats::read_self();
    if json_mode {
        println!(
            "{{\"ok\":true,\"file\":\"{}\",\"value\":\"{}\",\"elapsed_us\":{:.1},\"defs\":{},\"pure_defs\":{},\"fbip_reuse_hits\":{},\"fbip_clones\":{},\"vm_hwm_mb\":{:.2}}}",
            json_esc(&f.display().to_string()),
            json_esc(&format!("{}", val)),
            elapsed_us,
            defs,
            pure_defs,
            fbip_hits,
            fbip_clones,
            mem.hwm_mb()
        );
    } else {
        println!(
            "[ec probe] {} => {} | {:.1} us | defs={} (pure={}) | FBIP hits={} clones={} | VmHWM={:.2} MB",
            f.display(),
            val,
            elapsed_us,
            defs,
            pure_defs,
            fbip_hits,
            fbip_clones,
            mem.hwm_mb()
        );
    }
    Ok(())
}

/// `ec gate [paths...] [--git HEAD] [--run] [--json]`
pub fn cmd_gate(args: &[String], repo_root: &Path, core_path: &Path) -> Result<(), String> {
    let t0 = Instant::now();
    let mut targets: Vec<String> = Vec::new();
    let mut git_ref: Option<String> = None;
    let mut do_run = false;
    let mut json_mode = false;
    let mut skip_radar = false;

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--git" if i + 1 < args.len() => {
                git_ref = Some(args[i + 1].clone());
                i += 2;
            }
            "--run" => {
                do_run = true;
                i += 1;
            }
            "--json" => {
                json_mode = true;
                i += 1;
            }
            "--no-radar" => {
                skip_radar = true;
                i += 1;
            }
            s if !s.starts_with('-') => {
                targets.push(s.to_string());
                i += 1;
            }
            flag => return Err(format!("usage: ec gate [--git REV] [--json] [--run] [--no-radar] [paths...] (invalid {flag})")),
        }
    }
    let mut options = Vec::new();
    if let Some(base) = &git_ref {
        options.extend(["--git".to_owned(), base.clone()]);
    }
    if json_mode {
        options.push("--json".into());
    }
    let report = crate::architecture::run(&options)?;
    if !json_mode || targets.is_empty() || !report.ok {
        println!("{}", report.text);
    }
    if !report.ok {
        return Err("architecture checks failed".into());
    }
    if targets.is_empty() {
        return Ok(());
    }

    // Keep the legacy printers out of structured stdout. Each command emits
    // its existing JSON schema and retains its normal nonzero exit semantics.
    let mut stages = Vec::new();
    let mut capture = |stage: &str, args: &[String]| -> Result<(), String> {
        let output = Command::new(std::env::current_exe().map_err(|e| e.to_string())?)
            .arg(stage)
            .arg("--json")
            .args(args)
            .output()
            .map_err(|e| e.to_string())?;
        let text = String::from_utf8_lossy(&output.stdout);
        if !output.status.success() {
            return Err(format!(
                "ec {stage} failed: {text}{}",
                String::from_utf8_lossy(&output.stderr)
            ));
        }
        stages.push(format!(
            "{{\"stage\":\"{stage}\",\"result\":{}}}",
            text.trim()
        ));
        Ok(())
    };
    if json_mode {
        for stage in ["check", "lint", "verify"] {
            capture(stage, &targets)?;
        }
    } else {
        cmd_check(&targets)?;
        cmd_lint(&targets)?;
        crate::analysis::verify::cmd_verify(&targets)?;
    }
    // 3. radar (if .enchant-cache/code.ecidx exists and single file targets)
    let has_idx = repo_root.join(DEFAULT_ECIDX_PATH).is_file();
    let mut radar_ran = false;
    if has_idx && !skip_radar {
        for tgt in &targets {
            if Path::new(tgt).is_file() {
                let rargs = vec!["--threshold".into(), "0.75".into(), tgt.clone()];
                if json_mode {
                    let _ = capture("radar", &rargs);
                } else {
                    let _ = cmd_radar(&rargs, repo_root);
                }
                radar_ran = true;
            }
        }
    }
    // 4. drift (if --git <ref> requested on file targets)
    let mut drift_ran = false;
    if let Some(ref gref) = git_ref {
        for tgt in &targets {
            if Path::new(tgt).is_file() {
                let dargs = vec!["--git".into(), gref.clone(), tgt.clone()];
                if json_mode {
                    let _ = capture("drift", &dargs);
                } else {
                    let _ = cmd_drift(&dargs, repo_root);
                }
                drift_ran = true;
            }
        }
    }
    // 5. optional live verification execution
    let mut run_count = 0usize;
    if do_run {
        let files = collect_target_files(&targets);
        for f in &files {
            let _ = probe_file_eval(f, None, core_path, Some(5_000_000))?;
            run_count += 1;
        }
    }

    let elapsed_ms = t0.elapsed().as_secs_f64() * 1000.0;
    let mem = MemStats::read_self();
    if json_mode {
        println!(
            "{{\"ok\":true,\"smell\":{},\"stages\":[{}],\"targets\":{},\"radar\":{},\"drift\":{},\"ran\":{},\"elapsed_ms\":{:.2},\"vm_hwm_mb\":{:.2}}}",
            report.text,
            stages.join(","),
            targets.len(),
            radar_ran,
            drift_ran,
            run_count,
            elapsed_ms,
            mem.hwm_mb()
        );
    } else {
        println!(
            "[ec gate] PASS | targets={} | check=OK lint=OK radar={} drift={} run={} | {:.2} ms | VmHWM={:.2} MB",
            targets.len(),
            if radar_ran { "OK" } else { "skip" },
            if drift_ran { "OK" } else { "skip" },
            run_count,
            elapsed_ms,
            mem.hwm_mb()
        );
    }
    Ok(())
}

/// `ec watch <paths...> [--run] [--git HEAD]`
pub fn cmd_watch(args: &[String], repo_root: &Path, core_path: &Path) -> Result<(), String> {
    let mut targets: Vec<String> = Vec::new();
    let mut pass_flags: Vec<String> = Vec::new();
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--run" | "--no-radar" => {
                pass_flags.push(args[i].clone());
                i += 1;
            }
            "--git" if i + 1 < args.len() => {
                pass_flags.push("--git".into());
                pass_flags.push(args[i + 1].clone());
                i += 2;
            }
            s if !s.starts_with('-') => {
                targets.push(s.to_string());
                i += 1;
            }
            _ => i += 1,
        }
    }
    if targets.is_empty() {
        return Err("usage: ec watch <paths...> [--run] [--git HEAD]".into());
    }

    let mut mtimes: HashMap<PathBuf, SystemTime> = HashMap::new();
    let mut first = true;
    println!("[ec watch] watching {:?} (Ctrl-C to stop)...", targets);
    loop {
        let files = collect_target_files(&targets);
        let mut changed: Vec<String> = Vec::new();
        for f in &files {
            if let Ok(md) = fs::metadata(f) {
                if let Ok(mt) = md.modified() {
                    let prev = mtimes.get(f).copied();
                    if prev != Some(mt) {
                        mtimes.insert(f.clone(), mt);
                        changed.push(f.display().to_string());
                    }
                }
            }
        }
        if first || !changed.is_empty() {
            let run_targets = if first { targets.clone() } else { changed };
            first = false;
            let mut gargs = pass_flags.clone();
            gargs.extend(run_targets);
            if let Err(e) = cmd_gate(&gargs, repo_root, core_path) {
                eprintln!("[ec watch] FAIL: {}", e);
            }
        }
        std::thread::sleep(Duration::from_millis(120));
    }
}

fn collect_test_files(paths: &[String]) -> Vec<PathBuf> {
    let all = collect_target_files(paths);
    let mut out: Vec<PathBuf> = Vec::new();
    let explicit_files: Vec<PathBuf> = paths
        .iter()
        .map(PathBuf::from)
        .filter(|p| p.is_file())
        .collect();
    for p in all {
        let name = p.file_name().and_then(|s| s.to_str()).unwrap_or("");
        let is_test_name = name.ends_with("_test.ec")
            || name.ends_with("_test.bl")
            || name.ends_with("_test.ec.org")
            || name.ends_with("_test.bl.org");
        if is_test_name || explicit_files.contains(&p) {
            out.push(p);
        }
    }
    out.sort();
    out.dedup();
    out
}

struct NamedSuite {
    name: &'static str,
    aliases: &'static [&'static str],
    paths: &'static [&'static str],
    doc: &'static str,
}

const NAMED_SUITES: &[NamedSuite] = &[
    NamedSuite {
        name: "all",
        aliases: &[],
        paths: &["tests/ec"],
        doc: "All Enchant-native test suites under tests/ec",
    },
    NamedSuite {
        name: "compat",
        aliases: &[],
        paths: &["tests/ec/compat"],
        doc: "All 5 upstream Clojure compat suites (Clojure, CLJS, SCI, jank, Jolt) + harness",
    },
    NamedSuite {
        name: "clojure",
        aliases: &["clj"],
        paths: &["tests/ec/compat/clojure_upstream_test.ec"],
        doc: "JVM Clojure (clojure/clojure test_clojure/) compatibility suite",
    },
    NamedSuite {
        name: "clojurescript",
        aliases: &["cljs"],
        paths: &["tests/ec/compat/clojurescript_upstream_test.ec"],
        doc: "ClojureScript (clojure/clojurescript) compatibility suite",
    },
    NamedSuite {
        name: "sci",
        aliases: &[],
        paths: &["tests/ec/compat/sci_upstream_test.ec"],
        doc: "SCI (babashka/sci) compatibility suite",
    },
    NamedSuite {
        name: "jank",
        aliases: &["cts"],
        paths: &["tests/ec/compat/jank_cts_upstream_test.ec"],
        doc: "jank (jank-lang/clojure-test-suite) compatibility suite",
    },
    NamedSuite {
        name: "jolt",
        aliases: &[],
        paths: &["tests/ec/compat/jolt_corpus_test.ec"],
        doc: "Jolt (jolt-lang/jolt) JVM-certified :common corpus",
    },
    NamedSuite {
        name: "harness",
        aliases: &[],
        paths: &["tests/ec/compat/harness_test.ec"],
        doc: "Enchant-native Clojure compat harness self-tests",
    },
    NamedSuite {
        name: "core",
        aliases: &[],
        paths: &[
            "tests/ec/cli_loom_test.ec",
            "tests/ec/tasks_ec_test.ec",
            "tests/ec/workspace",
        ],
        doc: "Core Enchant CLI, tasks, and workspace suites",
    },
    NamedSuite {
        name: "compiler",
        aliases: &[],
        paths: &["tests/ec/compiler"],
        doc: "Compiler, verifier, and JIT suites",
    },
    NamedSuite {
        name: "runtime",
        aliases: &[],
        paths: &["tests/ec/runtime"],
        doc: "Runtime, actors, memory, and networking suites",
    },
    NamedSuite {
        name: "reactive",
        aliases: &[],
        paths: &["tests/ec/reactive"],
        doc: "DBSP, live DOM, lenses, and sync suites",
    },
    NamedSuite {
        name: "ml",
        aliases: &[],
        paths: &["tests/ec/ml"],
        doc: "Tensor, autodiff, and SPIR-V/GPU suites",
    },
    NamedSuite {
        name: "workspace",
        aliases: &[],
        paths: &["tests/ec/workspace"],
        doc: "Living workspace, transactions, and editing",
    },
    NamedSuite {
        name: "vc",
        aliases: &[],
        paths: &["tests/ec/vc"],
        doc: "Datom-native version control, structural merge, and replication",
    },
];

fn lookup_named_suite(token: &str) -> Option<&'static NamedSuite> {
    NAMED_SUITES
        .iter()
        .find(|s| s.name == token || s.aliases.contains(&token))
}

#[derive(Clone)]
struct TestMeta {
    suite: String,
    group: String,
    json_name: String,
    label: String,
    source: Option<String>,
    sort_rank: usize,
    parallel: bool,
}

fn native_group_info(group: &str) -> (usize, String, &'static str) {
    match group {
        "compiler" => (0, "Compiler".to_string(), "JIT, verifier, IR"),
        "core" => (1, "Core".to_string(), "CLI, Loom, tasks"),
        "workspace" => (2, "Workspace".to_string(), "Workspace & tx"),
        "reactive" => (3, "Reactive".to_string(), "DBSP, lenses, DOM"),
        "runtime" => (4, "Runtime".to_string(), "Actors, MPK, io_uring"),
        "ml" => (5, "ML & GPU".to_string(), "Tensors, SPIR-V, AVX2"),
        "vc" => (6, "VC".to_string(), "Datom VCS, merge, replication"),
        other => {
            let mut chars = other.chars();
            let title = match chars.next() {
                Some(first) => format!("{}{}", first.to_uppercase(), chars.as_str()),
                None => "Other".to_string(),
            };
            (50, title, "")
        }
    }
}

fn test_meta_for_path(p: &Path) -> TestMeta {
    let s = p.display().to_string();
    let trimmed = s.strip_prefix("./").unwrap_or(&s);
    let parallel = !file_needs_serial(p);
    match trimmed {
        "tests/ec/compat/clojure_upstream_test.ec" => TestMeta {
            suite: "compat/clojure".to_string(),
            group: "compat".to_string(),
            json_name: "JVM Clojure (clojure/clojure)".to_string(),
            label: "JVM Clojure".to_string(),
            source: Some("clojure/clojure".to_string()),
            sort_rank: 0,
            parallel,
        },
        "tests/ec/compat/clojurescript_upstream_test.ec" => TestMeta {
            suite: "compat/cljs".to_string(),
            group: "compat".to_string(),
            json_name: "ClojureScript (clojure/clojurescript)".to_string(),
            label: "ClojureScript".to_string(),
            source: Some("clojure/clojurescript".to_string()),
            sort_rank: 1,
            parallel,
        },
        "tests/ec/compat/sci_upstream_test.ec" => TestMeta {
            suite: "compat/sci".to_string(),
            group: "compat".to_string(),
            json_name: "SCI (babashka/sci)".to_string(),
            label: "SCI".to_string(),
            source: Some("babashka/sci".to_string()),
            sort_rank: 2,
            parallel,
        },
        "tests/ec/compat/jank_cts_upstream_test.ec" => TestMeta {
            suite: "compat/jank".to_string(),
            group: "compat".to_string(),
            json_name: "jank (clojure-test-suite)".to_string(),
            label: "jank".to_string(),
            source: Some("clojure-test-suite".to_string()),
            sort_rank: 3,
            parallel,
        },
        "tests/ec/compat/jolt_corpus_test.ec" => TestMeta {
            suite: "compat/jolt".to_string(),
            group: "compat".to_string(),
            json_name: "Jolt (JVM-certified :common)".to_string(),
            label: "Jolt".to_string(),
            source: Some("JVM-certified :common".to_string()),
            sort_rank: 4,
            parallel,
        },
        "tests/ec/compat/harness_test.ec" => TestMeta {
            suite: "compat/harness".to_string(),
            group: "compat".to_string(),
            json_name: "Compat Harness (reader/clojure.test)".to_string(),
            label: "Compat Harness".to_string(),
            source: Some("reader & clojure.test".to_string()),
            sort_rank: 5,
            parallel,
        },
        _ => {
            let group = if let Some(rest) = trimmed.strip_prefix("tests/ec/") {
                if let Some((dir, _)) = rest.split_once('/') {
                    dir.to_string()
                } else {
                    "core".to_string()
                }
            } else if let Some(parent) = p.parent().and_then(|d| d.file_name()).and_then(|n| n.to_str()) {
                parent.to_string()
            } else {
                "root".to_string()
            };
            let stem = p
                .file_name()
                .and_then(|n| n.to_str())
                .unwrap_or(trimmed)
                .trim_end_matches(".ec.org")
                .trim_end_matches(".bl.org")
                .trim_end_matches(".ec")
                .trim_end_matches(".bl")
                .to_string();
            let label = stem
                .strip_suffix("_test")
                .unwrap_or(&stem)
                .to_string();
            TestMeta {
                suite: group.clone(),
                group,
                json_name: stem,
                label,
                source: None,
                sort_rank: 100,
                parallel,
            }
        }
    }
}

fn terminal_size() -> (usize, usize) {
    #[cfg(unix)]
    {
        #[repr(C)]
        struct Winsize {
            ws_row: u16,
            ws_col: u16,
            ws_xpixel: u16,
            ws_ypixel: u16,
        }
        #[cfg(target_os = "macos")]
        const TIOCGWINSZ: std::os::raw::c_ulong = 0x40087468;
        #[cfg(not(target_os = "macos"))]
        const TIOCGWINSZ: std::os::raw::c_ulong = 0x5413;
        extern "C" {
            fn ioctl(fd: i32, request: std::os::raw::c_ulong, ...) -> i32;
        }
        let mut ws = Winsize {
            ws_row: 0,
            ws_col: 0,
            ws_xpixel: 0,
            ws_ypixel: 0,
        };
        unsafe {
            if ioctl(1, TIOCGWINSZ, &mut ws) == 0 && ws.ws_col > 0 && ws.ws_row > 0 {
                return (ws.ws_col as usize, ws.ws_row as usize);
            }
        }
    }
    let cols = std::env::var("COLUMNS")
        .ok()
        .and_then(|s| s.parse::<usize>().ok())
        .unwrap_or(100);
    let rows = std::env::var("LINES")
        .ok()
        .and_then(|s| s.parse::<usize>().ok())
        .unwrap_or(40);
    (cols, rows)
}

fn truncate_chars(s: &str, max_chars: usize) -> String {
    if max_chars == 0 {
        return String::new();
    }
    let count = s.chars().count();
    if count <= max_chars {
        s.to_string()
    } else if max_chars == 1 {
        "…".to_string()
    } else {
        let prefix: String = s.chars().take(max_chars - 1).collect();
        format!("{}…", prefix)
    }
}

fn add_thousands_commas(digits: &str) -> String {
    if digits.len() < 4 {
        return digits.to_string();
    }
    let mut out = String::with_capacity(digits.len() + digits.len() / 3);
    let rem = digits.len() % 3;
    for (i, ch) in digits.chars().enumerate() {
        if i > 0 && (i == rem || (i > rem && (i - rem) % 3 == 0)) {
            out.push(',');
        }
        out.push(ch);
    }
    out
}

fn format_pretty_details(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len() + 8);
    let mut digits = String::new();
    for ch in raw.chars() {
        if ch.is_ascii_digit() {
            digits.push(ch);
        } else {
            if !digits.is_empty() {
                out.push_str(&add_thousands_commas(&digits));
                digits.clear();
            }
            out.push(ch);
        }
    }
    if !digits.is_empty() {
        out.push_str(&add_thousands_commas(&digits));
    }
    out.replace(", ", " · ")
}

const DETAIL_PREFIX: &str = "__EC_TEST_DETAIL__\t";

fn extract_detail_and_clean_output(raw: Vec<String>) -> (Option<String>, Vec<String>) {
    let mut detail: Option<String> = None;
    let mut clean = Vec::with_capacity(raw.len());
    for line in raw {
        if let Some(rest) = line.strip_prefix(DETAIL_PREFIX) {
            detail = Some(rest.to_string());
        } else {
            clean.push(line);
        }
    }
    (detail, clean)
}

fn format_duration_ms(ms: f64) -> String {
    if ms >= 1000.0 {
        format!("{:.2} s", ms / 1000.0)
    } else {
        format!("{:.1} ms", ms)
    }
}

fn format_mem_mb(mb: f64) -> String {
    if mb >= 1024.0 {
        format!("{:.2} GB", mb / 1024.0)
    } else {
        format!("{:.1} MB", mb)
    }
}

fn run_test_file_isolated(
    file: &Path,
    core_path: &Path,
    fuel: Option<u64>,
    silent: bool,
) -> (Result<(), String>, f64, Vec<String>) {
    let t0 = Instant::now();
    let src = match load_source_bytes(file) {
        Ok(b) => b,
        Err(e) => return (Err(e), t0.elapsed().as_secs_f64() * 1000.0, Vec::new()),
    };
    let mut ra = ReaderArena::new();
    let forms = match Reader::read_all(&src, &mut ra) {
        Ok(f) => f,
        Err(e) => return (Err(e.msg), t0.elapsed().as_secs_f64() * 1000.0, Vec::new()),
    };
    // Files run side by side in one process: each gets its own realm (its
    // registered names, tables and actors are its own) and the runtime states
    // which file that realm is running, as `ec run` does for a script.
    let rid = crate::host_ec::procs().alloc_realm_id();
    // Dispose the file's actors, tables and atoms even on boot or eval errors.
    struct TestRealm(u64);
    impl Drop for TestRealm {
        fn drop(&mut self) {
            crate::host_ec::procs().reap_realm(self.0);
        }
    }
    let _realm = TestRealm(rid);
    crate::host_ec::set_realm_program(rid, "test", file);
    let mut rt = match boot_runtime_for_file_in(file, core_path, silent, Some(rid)) {
        Ok(r) => r,
        Err(e) => return (Err(e), t0.elapsed().as_secs_f64() * 1000.0, Vec::new()),
    };
    rt.fuel_limit = fuel;
    let env = EnvFrame::default();
    for fid in &forms {
        let v = match rt.form_to_value_rt(&src, &ra, *fid) {
            Ok(v) => v,
            Err(e) => {
                let ms = t0.elapsed().as_secs_f64() * 1000.0;
                return (Err(e), ms, rt.output_log);
            }
        };
        if let Err(e) = rt.eval_val(&v, &env) {
            let ms = t0.elapsed().as_secs_f64() * 1000.0;
            return (Err(e), ms, rt.output_log);
        }
    }
    let ms = t0.elapsed().as_secs_f64() * 1000.0;
    (Ok(()), ms, rt.output_log)
}

fn cmd_test_list(json_mode: bool, use_color: bool) -> Result<(), String> {
    if json_mode {
        let mut items = Vec::new();
        for s in NAMED_SUITES {
            let paths: Vec<String> = s.paths.iter().map(|p| p.to_string()).collect();
            let count = collect_test_files(&paths).len();
            let aliases_json: Vec<String> = s.aliases.iter().map(|a| format!("\"{}\"", a)).collect();
            items.push(format!(
                "{{\"name\":\"{}\",\"aliases\":[{}],\"files\":{},\"doc\":\"{}\"}}",
                s.name,
                aliases_json.join(","),
                count,
                json_esc(s.doc)
            ));
        }
        println!("{{\"ok\":true,\"suites\":[{}]}}", items.join(","));
        return Ok(());
    }

    let (bold, dim, cyan, magenta, reset) = if use_color {
        ("\x1b[1m", "\x1b[2m", "\x1b[36m", "\x1b[1;35m", "\x1b[0m")
    } else {
        ("", "", "", "", "")
    };
    let (term_cols, _) = terminal_size();
    let box_w = term_cols.saturating_sub(4).clamp(64, 88);

    println!();
    println!(
        "  {}✦{} {}Enchant Test Suites{}  {}ec test <subcommand>{}",
        magenta, reset, bold, reset, dim, reset
    );
    println!();

    let print_group = |title: &str, accent: &str, filter: fn(&str) -> bool| {
        println!("  {}{}{}", accent, title, reset);
        println!("  {}{}{}", dim, "─".repeat(box_w), reset);
        for s in NAMED_SUITES {
            if !filter(s.name) {
                continue;
            }
            let paths: Vec<String> = s.paths.iter().map(|p| p.to_string()).collect();
            let count = collect_test_files(&paths).len();
            let count_label = if count == 1 {
                "1 file".to_string()
            } else {
                format!("{} files", count)
            };
            println!(
                "    {}{:<14}{}  {}{:>8}{}  {}",
                cyan, s.name, reset, dim, count_label, reset, s.doc
            );
        }
        println!();
    };

    print_group("Clojure Compatibility", magenta, |n| {
        matches!(
            n,
            "compat" | "clojure" | "clojurescript" | "sci" | "jank" | "jolt" | "harness"
        )
    });
    print_group("Enchant Native", if use_color { "\x1b[1;36m" } else { "" }, |n| {
        matches!(
            n,
            "all" | "compiler" | "core" | "workspace" | "reactive" | "runtime" | "ml"
        )
    });

    println!(
        "  {}Flags:{} --files  --json  -j N|--jobs N  --serial  -v|--verbose  -x|--fail-fast  --no-color",
        dim, reset
    );
    println!();
    Ok(())
}

struct TestRow {
    file: String,
    suite: String,
    group: String,
    name: String,
    details: Option<String>,
    parallel: bool,
    ok: bool,
    ms: f64,
    hwm_mb: f64,
    error: Option<String>,
    output: Vec<String>,
}

fn file_needs_serial(path: &Path) -> bool {
    let s = path.display().to_string();
    let norm = s.strip_prefix("./").unwrap_or(&s);
    if norm.starts_with("tests/ec/ml/") {
        return true;
    }
    let fname = path.file_name().and_then(|n| n.to_str()).unwrap_or("");
    if fname.contains("gpu")
        || fname.contains("vulkan")
        || fname.contains("spirv")
        || fname.contains("flagship_control_plane")
        || fname.contains("self_healing_immune")
        || fname.contains("live_app_wasm_cutover")
        || fname.contains("unified_live_cutover")
        || fname.contains("local_first_sync")
        || fname.contains("distributed_time_travel")
        || fname.contains("mpk_zero_copy_mesh")
        || fname == "targets_test.ec"
        || fname.contains("interactive_repl")
    {
        return true;
    }
    if let Ok(head) = fs::read_to_string(path) {
        if head.contains(";; @serial") || head.contains("compute.gpu/") || head.contains("ec.vulkan/") {
            return true;
        }
    }
    false
}

fn esc_field(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 8);
    for c in s.chars() {
        match c {
            '\\' => out.push_str("\\\\"),
            '\t' => out.push_str("\\t"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            other => out.push(other),
        }
    }
    out
}

fn unesc_field(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut chars = s.chars();
    while let Some(c) = chars.next() {
        if c == '\\' {
            match chars.next() {
                Some('t') => out.push('\t'),
                Some('n') => out.push('\n'),
                Some('r') => out.push('\r'),
                Some('\\') => out.push('\\'),
                Some(other) => {
                    out.push('\\');
                    out.push(other);
                }
                None => out.push('\\'),
            }
        } else {
            out.push(c);
        }
    }
    out
}

const WORKER_PREFIX: &str = "__EC_TEST_WORKER__\t";

fn run_test_worker_mode(file: &Path, core_path: &Path) -> Result<(), String> {
    let (res, ms, raw_output) = run_test_file_isolated(file, core_path, None, true);
    let (detail_opt, output) = extract_detail_and_clean_output(raw_output);
    let hwm = MemStats::read_self().hwm_mb();
    let detail_esc = detail_opt.as_deref().map(esc_field).unwrap_or_default();
    let tail: Vec<String> = output
        .iter()
        .rev()
        .take(10)
        .rev()
        .map(|l| esc_field(l))
        .collect();
    let joined_tail = tail.join("\x1f");
    match res {
        Ok(()) => {
            println!(
                "{}OK\t{:.3}\t{:.2}\t{}\t{}",
                WORKER_PREFIX, ms, hwm, detail_esc, joined_tail
            );
        }
        Err(e) => {
            println!(
                "{}ERR\t{:.3}\t{:.2}\t{}\t{}\t{}",
                WORKER_PREFIX,
                ms,
                hwm,
                detail_esc,
                esc_field(&e),
                joined_tail
            );
        }
    }
    let _ = io::stdout().flush();
    Ok(())
}

#[cfg(unix)]
unsafe extern "C" {
    fn setpgid(pid: i32, pgid: i32) -> i32;
    fn kill(pid: i32, sig: i32) -> i32;
}

fn worker_timeout_secs() -> u64 {
    std::env::var("EC_TEST_FILE_TIMEOUT_SECS")
        .ok()
        .and_then(|v| v.trim().parse::<u64>().ok())
        .filter(|&n| n > 0)
        .unwrap_or(120)
}

fn extract_worker_crash_msg(stderr_s: &str, status: std::process::ExitStatus) -> (String, Vec<String>) {
    let lines: Vec<&str> = stderr_s
        .lines()
        .map(|l| l.trim_end())
        .filter(|l| !l.trim().is_empty())
        .collect();
    let mut tail: Vec<String> = lines
        .iter()
        .rev()
        .take(20)
        .map(|l| (*l).to_string())
        .collect();
    tail.reverse();
    if let Some((idx, panic_line)) = lines.iter().enumerate().find(|(_, l)| l.contains("panicked at")) {
        let mut msg = (*panic_line).to_string();
        if let Some(next) = lines.get(idx + 1) {
            if !next.starts_with("note:") && !next.starts_with("stack backtrace:") {
                msg.push_str(": ");
                msg.push_str(next.trim());
            }
        }
        return (msg, tail);
    }
    if let Some(meaningful) = lines
        .iter()
        .rev()
        .find(|l| !l.starts_with("note: run with `RUST_BACKTRACE"))
    {
        return ((*meaningful).to_string(), tail);
    }
    (format!("test worker exited abnormally ({})", status), tail)
}

fn spawn_test_worker(
    exe: &Path,
    file: &Path,
    core_path: &Path,
) -> (Result<(), String>, f64, f64, Option<String>, Vec<String>) {
    let t0 = Instant::now();
    let timeout_secs = worker_timeout_secs();
    let deadline = Duration::from_secs(timeout_secs);
    let mut cmd = Command::new(exe);
    cmd.arg("test")
        .arg("--worker")
        .arg(file)
        .env("ENCHANT_CORE", core_path)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        unsafe {
            cmd.pre_exec(|| {
                let _ = setpgid(0, 0);
                Ok(())
            });
        }
    }
    let mut child = match cmd.spawn() {
        Ok(c) => c,
        Err(e) => {
            return (
                Err(format!("failed to spawn test worker: {}", e)),
                t0.elapsed().as_secs_f64() * 1000.0,
                0.0,
                None,
                Vec::new(),
            );
        }
    };
    let pid = child.id();
    let out_reader = child.stdout.take().map(|mut s| {
        std::thread::spawn(move || {
            let mut buf = Vec::new();
            let _ = s.read_to_end(&mut buf);
            buf
        })
    });
    let err_reader = child.stderr.take().map(|mut s| {
        std::thread::spawn(move || {
            let mut buf = Vec::new();
            let _ = s.read_to_end(&mut buf);
            buf
        })
    });

    let mut timed_out = false;
    let exit_status = loop {
        match child.try_wait() {
            Ok(Some(st)) => break Some(st),
            Ok(None) => {
                if t0.elapsed() >= deadline {
                    timed_out = true;
                    #[cfg(unix)]
                    unsafe {
                        let _ = kill(-(pid as i32), 9);
                    }
                    let _ = child.kill();
                    break child.wait().ok();
                }
                std::thread::sleep(Duration::from_millis(25));
            }
            Err(_) => break child.wait().ok(),
        }
    };

    let stdout_bytes = out_reader.and_then(|h| h.join().ok()).unwrap_or_default();
    let stderr_bytes = err_reader.and_then(|h| h.join().ok()).unwrap_or_default();
    let wall_ms = t0.elapsed().as_secs_f64() * 1000.0;

    if timed_out {
        let stderr_s = String::from_utf8_lossy(&stderr_bytes);
        let mut logs: Vec<String> = stderr_s
            .lines()
            .rev()
            .take(15)
            .map(|l| l.to_string())
            .collect();
        logs.reverse();
        return (
            Err(format!("test worker timed out after {}s", timeout_secs)),
            wall_ms,
            0.0,
            None,
            logs,
        );
    }

    let stdout_s = String::from_utf8_lossy(&stdout_bytes);
    for line in stdout_s.lines().rev() {
        if let Some(rest) = line.strip_prefix(WORKER_PREFIX) {
            let parts: Vec<&str> = rest.split('\t').collect();
            let status = parts.first().copied().unwrap_or("");
            let ms = parts.get(1).and_then(|s| s.parse::<f64>().ok()).unwrap_or(wall_ms);
            let hwm = parts.get(2).and_then(|s| s.parse::<f64>().ok()).unwrap_or(0.0);
            let detail = parts
                .get(3)
                .filter(|s| !s.is_empty())
                .map(|s| unesc_field(s));
            if status == "OK" {
                let logs = parts
                    .get(4)
                    .filter(|s| !s.is_empty())
                    .map(|s| s.split('\x1f').map(unesc_field).collect())
                    .unwrap_or_default();
                return (Ok(()), ms, hwm, detail, logs);
            } else if status == "ERR" {
                let err = parts
                    .get(4)
                    .map(|s| unesc_field(s))
                    .unwrap_or_else(|| "test failed".into());
                let logs = parts
                    .get(5)
                    .filter(|s| !s.is_empty())
                    .map(|s| s.split('\x1f').map(unesc_field).collect())
                    .unwrap_or_default();
                return (Err(err), ms, hwm, detail, logs);
            }
        }
    }
    let stderr_s = String::from_utf8_lossy(&stderr_bytes);
    let (msg, logs) = match exit_status {
        Some(st) => extract_worker_crash_msg(&stderr_s, st),
        None => ("test worker exited abnormally".to_string(), Vec::new()),
    };
    (Err(msg), wall_ms, 0.0, None, logs)
}

enum WorkerEvent {
    Started {
        idx: usize,
        started_at: Instant,
    },
    Finished {
        idx: usize,
        ok: bool,
        ms: f64,
        hwm_mb: f64,
        details: Option<String>,
        error: Option<String>,
        output: Vec<String>,
    },
}

#[derive(Clone)]
enum RowState {
    Pending,
    Running(Instant),
    Passed {
        ms: f64,
        details: Option<String>,
    },
    Failed {
        ms: f64,
        details: Option<String>,
        error: String,
    },
}

struct UiColors {
    bold: &'static str,
    dim: &'static str,
    green: &'static str,
    bold_green: &'static str,
    red: &'static str,
    bold_red: &'static str,
    yellow: &'static str,
    cyan: &'static str,
    bold_cyan: &'static str,
    bold_magenta: &'static str,
    pass_pill: &'static str,
    fail_pill: &'static str,
    reset: &'static str,
}

impl UiColors {
    fn new(use_color: bool) -> Self {
        if use_color {
            Self {
                bold: "\x1b[1m",
                dim: "\x1b[2m",
                green: "\x1b[32m",
                bold_green: "\x1b[1;32m",
                red: "\x1b[31m",
                bold_red: "\x1b[1;31m",
                yellow: "\x1b[1;33m",
                cyan: "\x1b[36m",
                bold_cyan: "\x1b[1;36m",
                bold_magenta: "\x1b[1;35m",
                pass_pill: "\x1b[1;30;42m PASS \x1b[0m",
                fail_pill: "\x1b[1;97;41m FAIL \x1b[0m",
                reset: "\x1b[0m",
            }
        } else {
            Self {
                bold: "",
                dim: "",
                green: "",
                bold_green: "",
                red: "",
                bold_red: "",
                yellow: "",
                cyan: "",
                bold_cyan: "",
                bold_magenta: "",
                pass_pill: "[PASS]",
                fail_pill: "[FAIL]",
                reset: "",
            }
        }
    }
}

struct CursorGuard {
    active: bool,
}

impl CursorGuard {
    fn hide(animate: bool) -> Self {
        if animate {
            let mut out = io::stdout();
            let _ = write!(out, "\x1b[?25l");
            let _ = out.flush();
        }
        Self { active: animate }
    }

    fn show(&mut self) {
        if self.active {
            let mut out = io::stdout();
            let _ = write!(out, "\x1b[?25h");
            let _ = out.flush();
            self.active = false;
        }
    }
}

impl Drop for CursorGuard {
    fn drop(&mut self) {
        self.show();
    }
}

struct NativeGroupBucket {
    title: String,
    subtitle: &'static str,
    indices: Vec<usize>,
}

struct DashboardPlan {
    compat_indices: Vec<usize>,
    native_groups: Vec<NativeGroupBucket>,
}

impl DashboardPlan {
    fn build(planned: &[TestMeta]) -> Self {
        let mut compat_indices = Vec::new();
        let mut group_map: BTreeMap<(usize, String), (String, &'static str, Vec<usize>)> =
            BTreeMap::new();
        for (idx, m) in planned.iter().enumerate() {
            if m.group == "compat" {
                compat_indices.push(idx);
            } else {
                let (rank, title, subtitle) = native_group_info(&m.group);
                group_map
                    .entry((rank, m.group.clone()))
                    .or_insert_with(|| (title, subtitle, Vec::new()))
                    .2
                    .push(idx);
            }
        }
        let native_groups = group_map
            .into_values()
            .map(|(title, subtitle, indices)| NativeGroupBucket {
                title,
                subtitle,
                indices,
            })
            .collect();
        Self {
            compat_indices,
            native_groups,
        }
    }
}

fn render_progress_bar(
    passed: usize,
    failed: usize,
    total: usize,
    width: usize,
    c: &UiColors,
) -> String {
    if total == 0 || width == 0 {
        return "░".repeat(width);
    }
    let done = passed + failed;
    let filled = ((done * width) + (total / 2)).min(done * width) / total;
    let filled = if done > 0 && filled == 0 {
        1
    } else if done == total {
        width
    } else {
        filled.min(width)
    };
    let fail_cells = if failed > 0 {
        ((failed * width).div_ceil(total)).max(1).min(filled)
    } else {
        0
    };
    let pass_cells = filled.saturating_sub(fail_cells);
    let empty_cells = width.saturating_sub(filled);
    format!(
        "{}{}{}{}{}{}{}{}",
        c.green,
        "█".repeat(pass_cells),
        c.red,
        "█".repeat(fail_cells),
        c.dim,
        "░".repeat(empty_cells),
        c.reset,
        ""
    )
}

fn section_header_line(
    title: &str,
    accent: &str,
    right_plain: &str,
    right_color: &str,
    box_w: usize,
    c: &UiColors,
) -> String {
    let left_len = title.chars().count();
    let right_len = right_plain.chars().count();
    let gap = box_w.saturating_sub(left_len + right_len).max(2);
    format!(
        "  {}{}{}{}{}{}{}{}",
        accent,
        title,
        c.reset,
        " ".repeat(gap),
        right_color,
        right_plain,
        c.reset,
        ""
    )
}

fn format_group_status_summary(
    passed: usize,
    failed: usize,
    running: usize,
    total: usize,
    c: &UiColors,
) -> (String, &'static str) {
    let done = passed + failed;
    if done == total {
        if failed == 0 {
            (format!("{}/{} passed", passed, total), c.green)
        } else {
            (
                format!("{}/{} passed · {} failed", passed, total, failed),
                c.red,
            )
        }
    } else if running > 0 {
        if failed > 0 {
            (
                format!("{}/{} · {} failed · running", done, total, failed),
                c.red,
            )
        } else {
            (format!("{}/{} running…", done, total), c.yellow)
        }
    } else {
        (format!("{}/{}", done, total), c.dim)
    }
}

#[allow(clippy::too_many_arguments)]
fn build_dashboard_lines(
    command_label: &str,
    mode_str: &str,
    planned: &[TestMeta],
    states: &[RowState],
    plan: &DashboardPlan,
    expand_native: bool,
    box_w: usize,
    tick: usize,
    t_all: Instant,
    finished: bool,
    peak_hwm_mb: f64,
    show_expand_tip: bool,
    c: &UiColors,
) -> Vec<String> {
    const FRAMES: [&str; 10] = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"];
    let frame = FRAMES[tick % FRAMES.len()];
    let mut lines: Vec<String> = Vec::with_capacity(32);

    // Header
    lines.push(String::new());
    let title_meta = truncate_chars(
        &format!("{} · {}", command_label, mode_str),
        box_w.saturating_sub(18),
    );
    lines.push(format!(
        "  {}✦{} {}Enchant Tests{}   {}{}{}",
        c.bold_magenta, c.reset, c.bold, c.reset, c.dim, title_meta, c.reset
    ));

    // Section 1: Clojure Compatibility
    if !plan.compat_indices.is_empty() {
        lines.push(String::new());
        let mut cp = 0usize;
        let mut cf = 0usize;
        let mut cr = 0usize;
        for &idx in &plan.compat_indices {
            match states[idx] {
                RowState::Passed { .. } => cp += 1,
                RowState::Failed { .. } => cf += 1,
                RowState::Running(_) => cr += 1,
                RowState::Pending => {}
            }
        }
        let (st_txt, st_col) =
            format_group_status_summary(cp, cf, cr, plan.compat_indices.len(), c);
        lines.push(section_header_line(
            "Clojure Compatibility",
            c.bold_magenta,
            &st_txt,
            st_col,
            box_w,
            c,
        ));
        lines.push(format!("  {}{}{}", c.dim, "─".repeat(box_w), c.reset));

        // Layout inside `box_w`: "  " outer + "  " inner + icon(1) + "  " + name + "  " + [source + "  "] + detail + "  " + time(9)
        let name_w = 14usize;
        let time_w = 9usize;
        let source_w = if box_w >= 86 {
            21usize
        } else if box_w >= 76 {
            16usize
        } else {
            0usize
        };
        let used = 2 + 1 + 2 + name_w + 2 + if source_w > 0 { source_w + 2 } else { 0 } + 2 + time_w;
        let detail_w = box_w.saturating_sub(used);

        for &idx in &plan.compat_indices {
            let m = &planned[idx];
            let name_disp = truncate_chars(&m.label, name_w);
            let src_raw = m.source.as_deref().unwrap_or("");
            let src_disp = truncate_chars(src_raw, source_w);

            let (icon_col, icon, name_col, detail_col, detail_txt, time_txt) = match &states[idx] {
                RowState::Pending => (
                    c.dim,
                    "○",
                    c.dim,
                    c.dim,
                    "queued".to_string(),
                    String::new(),
                ),
                RowState::Running(started) => (
                    c.yellow,
                    frame,
                    c.bold,
                    c.dim,
                    "running…".to_string(),
                    format_duration_ms(started.elapsed().as_secs_f64() * 1000.0),
                ),
                RowState::Passed { ms, details } => {
                    let pretty = details
                        .as_deref()
                        .map(format_pretty_details)
                        .unwrap_or_default();
                    (
                        c.bold_green,
                        "✓",
                        c.bold,
                        c.cyan,
                        pretty,
                        format_duration_ms(*ms),
                    )
                }
                RowState::Failed { ms, error, .. } => {
                    let first_line = error.lines().next().unwrap_or("failed");
                    (
                        c.bold_red,
                        "✗",
                        c.bold_red,
                        c.red,
                        format!("FAIL · {}", first_line),
                        format_duration_ms(*ms),
                    )
                }
            };

            let detail_disp = truncate_chars(&detail_txt, detail_w);
            if source_w > 0 {
                lines.push(format!(
                    "    {}{}{}  {}{:<name_w$}{}  {}{:<source_w$}{}  {}{:<detail_w$}{}  {}{:>time_w$}{}",
                    icon_col,
                    icon,
                    c.reset,
                    name_col,
                    name_disp,
                    c.reset,
                    c.dim,
                    src_disp,
                    c.reset,
                    detail_col,
                    detail_disp,
                    c.reset,
                    c.dim,
                    time_txt,
                    c.reset,
                    name_w = name_w,
                    source_w = source_w,
                    detail_w = detail_w,
                    time_w = time_w
                ));
            } else {
                lines.push(format!(
                    "    {}{}{}  {}{:<name_w$}{}  {}{:<detail_w$}{}  {}{:>time_w$}{}",
                    icon_col,
                    icon,
                    c.reset,
                    name_col,
                    name_disp,
                    c.reset,
                    detail_col,
                    detail_disp,
                    c.reset,
                    c.dim,
                    time_txt,
                    c.reset,
                    name_w = name_w,
                    detail_w = detail_w,
                    time_w = time_w
                ));
            }
        }
    }

    // Section 2: Enchant Native
    if !plan.native_groups.is_empty() {
        if !expand_native {
            lines.push(String::new());
            let mut np = 0usize;
            let mut nf = 0usize;
            let mut nr = 0usize;
            let mut ntotal = 0usize;
            for g in &plan.native_groups {
                ntotal += g.indices.len();
                for &idx in &g.indices {
                    match states[idx] {
                        RowState::Passed { .. } => np += 1,
                        RowState::Failed { .. } => nf += 1,
                        RowState::Running(_) => nr += 1,
                        RowState::Pending => {}
                    }
                }
            }
            let (st_txt, st_col) = format_group_status_summary(np, nf, nr, ntotal, c);
            lines.push(section_header_line(
                "Enchant Native",
                c.bold_cyan,
                &st_txt,
                st_col,
                box_w,
                c,
            ));
            lines.push(format!("  {}{}{}", c.dim, "─".repeat(box_w), c.reset));

            let suite_w = 11usize;
            let bar_w = 12usize;
            let count_w = 7usize;
            let time_w = 9usize;
            // "  " inner + icon(1) + "  " + suite_w + "  " + bar_w + "  " + count_w + "  " + mid + "  " + time_w
            let used = 2 + 1 + 2 + suite_w + 2 + bar_w + 2 + count_w + 2 + 2 + time_w;
            let mid_w = box_w.saturating_sub(used);

            for g in &plan.native_groups {
                let total_g = g.indices.len();
                let mut gp = 0usize;
                let mut gf = 0usize;
                let mut g_ms = 0.0f64;
                let mut active_names: Vec<(&str, Instant)> = Vec::new();
                let mut failed_indices: Vec<usize> = Vec::new();

                for &idx in &g.indices {
                    match &states[idx] {
                        RowState::Pending => {}
                        RowState::Running(started) => {
                            active_names.push((&planned[idx].label, *started));
                        }
                        RowState::Passed { ms, .. } => {
                            gp += 1;
                            g_ms += *ms;
                        }
                        RowState::Failed { ms, .. } => {
                            gf += 1;
                            g_ms += *ms;
                            failed_indices.push(idx);
                        }
                    }
                }

                let done_g = gp + gf;
                let (icon_col, icon, title_col) = if done_g == total_g {
                    if gf == 0 {
                        (c.bold_green, "✓", c.bold)
                    } else {
                        (c.bold_red, "✗", c.bold_red)
                    }
                } else if !active_names.is_empty() {
                    (c.yellow, frame, c.bold)
                } else if done_g > 0 {
                    (c.yellow, frame, c.bold)
                } else {
                    (c.dim, "○", c.dim)
                };

                let bar = render_progress_bar(gp, gf, total_g, bar_w, c);
                let count_txt = format!("{}/{}", done_g, total_g);
                let count_col = if gf > 0 {
                    c.red
                } else if done_g == total_g {
                    c.green
                } else {
                    c.dim
                };

                let (mid_col, mid_txt) = if !active_names.is_empty() {
                    let first_active = active_names[0].0;
                    let extra = if active_names.len() > 1 {
                        format!(" (+{})", active_names.len() - 1)
                    } else {
                        String::new()
                    };
                    (c.dim, format!("{}{}", first_active, extra))
                } else if gf > 0 {
                    (
                        c.red,
                        if gf == 1 {
                            "1 failed".to_string()
                        } else {
                            format!("{} failed", gf)
                        },
                    )
                } else if done_g == total_g {
                    (c.dim, g.subtitle.to_string())
                } else {
                    (c.dim, "queued".to_string())
                };

                let time_txt = if done_g == total_g {
                    format_duration_ms(g_ms)
                } else if !active_names.is_empty() {
                    let longest_ms = active_names
                        .iter()
                        .map(|(_, st)| st.elapsed().as_secs_f64() * 1000.0)
                        .fold(0.0f64, f64::max);
                    format_duration_ms(g_ms + longest_ms)
                } else if g_ms > 0.0 {
                    format_duration_ms(g_ms)
                } else {
                    String::new()
                };

                lines.push(format!(
                    "    {}{}{}  {}{:<suite_w$}{}  {}  {}{:<count_w$}{}  {}{:<mid_w$}{}  {}{:>time_w$}{}",
                    icon_col,
                    icon,
                    c.reset,
                    title_col,
                    truncate_chars(&g.title, suite_w),
                    c.reset,
                    bar,
                    count_col,
                    count_txt,
                    c.reset,
                    mid_col,
                    truncate_chars(&mid_txt, mid_w),
                    c.reset,
                    c.dim,
                    time_txt,
                    c.reset,
                    suite_w = suite_w,
                    count_w = count_w,
                    mid_w = mid_w,
                    time_w = time_w
                ));

                // Inline highlight for any failing tests inside this group
                for fidx in failed_indices.iter().take(3) {
                    let fname = truncate_chars(&planned[*fidx].label, box_w.saturating_sub(14));
                    lines.push(format!("        {}✗ {}{}", c.red, fname, c.reset));
                }
                if failed_indices.len() > 3 {
                    lines.push(format!(
                        "        {}… +{} more failed{}",
                        c.red,
                        failed_indices.len() - 3,
                        c.reset
                    ));
                }
            }
        } else {
            // Expanded per-file view grouped by suite
            let time_w = 9usize;
            let name_w = box_w.saturating_sub(2 + 1 + 2 + 2 + time_w);
            for g in &plan.native_groups {
                lines.push(String::new());
                let mut gp = 0usize;
                let mut gf = 0usize;
                let mut gr = 0usize;
                for &idx in &g.indices {
                    match states[idx] {
                        RowState::Passed { .. } => gp += 1,
                        RowState::Failed { .. } => gf += 1,
                        RowState::Running(_) => gr += 1,
                        RowState::Pending => {}
                    }
                }
                let header_title = if g.subtitle.is_empty() {
                    g.title.clone()
                } else {
                    format!("{}  {}", g.title, g.subtitle)
                };
                let (st_txt, st_col) = format_group_status_summary(gp, gf, gr, g.indices.len(), c);
                let title_disp = truncate_chars(
                    &header_title,
                    box_w.saturating_sub(st_txt.chars().count() + 2),
                );
                lines.push(section_header_line(
                    &title_disp,
                    c.bold_cyan,
                    &st_txt,
                    st_col,
                    box_w,
                    c,
                ));
                lines.push(format!("  {}{}{}", c.dim, "─".repeat(box_w), c.reset));

                for &idx in &g.indices {
                    let m = &planned[idx];
                    let (icon_col, icon, name_col, time_txt) = match &states[idx] {
                        RowState::Pending => (c.dim, "○", c.dim, "queued".to_string()),
                        RowState::Running(started) => (
                            c.yellow,
                            frame,
                            c.bold,
                            format_duration_ms(started.elapsed().as_secs_f64() * 1000.0),
                        ),
                        RowState::Passed { ms, .. } => {
                            (c.bold_green, "✓", "", format_duration_ms(*ms))
                        }
                        RowState::Failed { ms, .. } => {
                            (c.bold_red, "✗", c.bold_red, format_duration_ms(*ms))
                        }
                    };
                    let name_disp = truncate_chars(&m.label, name_w);
                    lines.push(format!(
                        "    {}{}{}  {}{:<name_w$}{}  {}{:>time_w$}{}",
                        icon_col,
                        icon,
                        c.reset,
                        name_col,
                        name_disp,
                        c.reset,
                        c.dim,
                        time_txt,
                        c.reset,
                        name_w = name_w,
                        time_w = time_w
                    ));
                }
            }
        }
    }

    // Bottom rule + live progress or final summary
    let mut total_passed = 0usize;
    let mut total_failed = 0usize;
    let mut total_running = 0usize;
    for st in states {
        match st {
            RowState::Passed { .. } => total_passed += 1,
            RowState::Failed { .. } => total_failed += 1,
            RowState::Running(_) => total_running += 1,
            RowState::Pending => {}
        }
    }
    let total = states.len();
    let done = total_passed + total_failed;
    let elapsed_txt = format_duration_ms(t_all.elapsed().as_secs_f64() * 1000.0);

    lines.push(String::new());
    lines.push(format!("  {}{}{}", c.dim, "─".repeat(box_w), c.reset));

    if !finished {
        let bar = render_progress_bar(total_passed, total_failed, total, 20, c);
        let status_line = if total_failed > 0 {
            format!(
                "  {}{} Running{}  {}  {}/{}  {}{}{} failed  {}· {} active · {}{}",
                c.yellow,
                frame,
                c.reset,
                bar,
                done,
                total,
                c.red,
                total_failed,
                c.reset,
                c.dim,
                total_running,
                elapsed_txt,
                c.reset
            )
        } else {
            format!(
                "  {}{} Running{}  {}  {}/{}  {}· {} active · {}{}",
                c.yellow,
                frame,
                c.reset,
                bar,
                done,
                total,
                c.dim,
                total_running,
                elapsed_txt,
                c.reset
            )
        };
        lines.push(status_line);
    } else {
        let badge = if total_failed == 0 {
            c.pass_pill
        } else {
            c.fail_pill
        };
        let summary_core = if total_failed == 0 {
            format!(
                "{}{}/{} passed{}",
                c.bold, total_passed, total, c.reset
            )
        } else {
            format!(
                "{}{}/{} passed{} · {}{} failed{}",
                c.bold, total_passed, total, c.reset, c.bold_red, total_failed, c.reset
            )
        };
        lines.push(format!(
            "  {}  {}  {}· {} · peak {}{}",
            badge,
            summary_core,
            c.dim,
            elapsed_txt,
            format_mem_mb(peak_hwm_mb),
            c.reset
        ));
        if show_expand_tip && total_failed == 0 {
            let tip = truncate_chars(
                "Tip: run `ec test <suite>` (e.g. `ec test compat`, `ec test runtime`) or `--files`",
                box_w,
            );
            lines.push(format!("  {}{}{}", c.dim, tip, c.reset));
        }
    }

    lines
}

fn draw_dashboard_inplace(out: &mut io::Stdout, prev_lines: &mut usize, lines: &[String]) {
    if *prev_lines > 0 {
        let _ = write!(out, "\x1b[{}A\r", *prev_lines);
    }
    for line in lines {
        let _ = write!(out, "\x1b[2K{}\n", line);
    }
    if *prev_lines > lines.len() {
        let extra = *prev_lines - lines.len();
        for _ in 0..extra {
            let _ = write!(out, "\x1b[2K\n");
        }
        let _ = write!(out, "\x1b[{}A\r", extra);
    }
    *prev_lines = lines.len();
    let _ = out.flush();
}

fn clear_dashboard_inplace(out: &mut io::Stdout, prev_lines: &mut usize) {
    if *prev_lines > 0 {
        let _ = write!(out, "\x1b[{}A\r\x1b[J", *prev_lines);
        *prev_lines = 0;
        let _ = out.flush();
    }
}

/// `ec test [subcommand|paths...] [--files] [--json] [-j N|--jobs N|--serial] [-v|--verbose] [-x|--fail-fast] [--no-color]`
pub fn cmd_test(args: &[String], core_path: &Path) -> Result<(), String> {
    let mut raw_tokens: Vec<String> = Vec::new();
    let mut json_mode = false;
    let mut expand_files = false;
    let mut verbose = false;
    let mut fail_fast = false;
    let mut no_color = std::env::var_os("NO_COLOR").is_some();
    let mut jobs_override: Option<usize> = None;
    let mut worker_file: Option<PathBuf> = None;

    let mut i = 0usize;
    while i < args.len() {
        match args[i].as_str() {
            "--worker" => {
                if i + 1 >= args.len() {
                    return Err("ec test --worker requires a file path".into());
                }
                worker_file = Some(PathBuf::from(&args[i + 1]));
                i += 2;
            }
            "--json" => {
                json_mode = true;
                i += 1;
            }
            "--files" | "--all-files" => {
                expand_files = true;
                i += 1;
            }
            "-v" | "--verbose" => {
                verbose = true;
                i += 1;
            }
            "-x" | "--fail-fast" => {
                fail_fast = true;
                i += 1;
            }
            "--no-color" => {
                no_color = true;
                i += 1;
            }
            "--serial" => {
                jobs_override = Some(1);
                i += 1;
            }
            "-j" | "--jobs" => {
                if i + 1 >= args.len() {
                    return Err("usage: ec test -j|--jobs requires a positive integer".into());
                }
                let n = args[i + 1]
                    .parse::<usize>()
                    .map_err(|_| format!("usage: invalid --jobs value '{}'", args[i + 1]))?;
                jobs_override = Some(n.max(1));
                i += 2;
            }
            s if s.starts_with("--jobs=") => {
                let val = &s["--jobs=".len()..];
                let n = val
                    .parse::<usize>()
                    .map_err(|_| format!("usage: invalid --jobs value '{}'", val))?;
                jobs_override = Some(n.max(1));
                i += 1;
            }
            s if s.starts_with("-j") && s.len() > 2 => {
                let val = &s[2..];
                let n = val
                    .parse::<usize>()
                    .map_err(|_| format!("usage: invalid -j value '{}'", val))?;
                jobs_override = Some(n.max(1));
                i += 1;
            }
            s if s.starts_with('-') => {
                return Err(format!(
                    "usage: ec test [subcommand|paths...] [--files] [--json] [-j N|--jobs N|--serial] [-v|--verbose] [-x|--fail-fast] [--no-color] (unknown flag: {})",
                    s
                ));
            }
            s => {
                raw_tokens.push(s.to_string());
                i += 1;
            }
        }
    }

    if let Some(wf) = worker_file {
        return run_test_worker_mode(&wf, core_path);
    }

    let use_color = !json_mode && !no_color && stdout_is_tty();

    if raw_tokens.len() == 1 && raw_tokens[0] == "list" {
        return cmd_test_list(json_mode, use_color);
    }

    let mut targets: Vec<String> = Vec::new();
    let mut label_parts: Vec<String> = Vec::new();

    if raw_tokens.is_empty() {
        targets.push("tests/ec".to_string());
        label_parts.push("all".to_string());
    } else {
        for tok in &raw_tokens {
            if !Path::new(tok).exists() {
                if let Some(suite) = lookup_named_suite(tok) {
                    label_parts.push(suite.name.to_string());
                    for p in suite.paths {
                        targets.push((*p).to_string());
                    }
                    continue;
                }
            }
            label_parts.push(tok.clone());
            targets.push(tok.clone());
        }
    }

    let raw_files = collect_test_files(&targets);
    if raw_files.is_empty() {
        return Err(format!(
            "ec test: no *_test.ec / *_test.bl files found for {:?} (run `ec test list` to see subcommands)",
            raw_tokens
        ));
    }

    // Build metadata and sort in canonical friendly order:
    // Clojure Compatibility (canonical 0..6), then Enchant Native groups in canonical order.
    let mut pairs: Vec<(PathBuf, TestMeta)> = raw_files
        .into_iter()
        .map(|f| {
            let meta = test_meta_for_path(&f);
            (f, meta)
        })
        .collect();
    pairs.sort_by(|(fa, ma), (fb, mb)| {
        let ga = if ma.group == "compat" {
            (0usize, String::new())
        } else {
            (1 + native_group_info(&ma.group).0, ma.group.clone())
        };
        let gb = if mb.group == "compat" {
            (0usize, String::new())
        } else {
            (1 + native_group_info(&mb.group).0, mb.group.clone())
        };
        ga.cmp(&gb)
            .then_with(|| ma.sort_rank.cmp(&mb.sort_rank))
            .then_with(|| fa.cmp(fb))
    });

    let files: Vec<PathBuf> = pairs.iter().map(|(f, _)| f.clone()).collect();
    let planned: Vec<TestMeta> = pairs.into_iter().map(|(_, m)| m).collect();

    let default_jobs = std::thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(4)
        .clamp(1, 8);
    let requested_jobs = jobs_override.unwrap_or(default_jobs).min(files.len()).max(1);

    let parallel_count = planned.iter().filter(|m| m.parallel).count();
    let serial_count = files.len() - parallel_count;
    let use_parallel_pool = requested_jobs > 1 && files.len() > 1 && !verbose;
    let effective_jobs = if use_parallel_pool { requested_jobs } else { 1 };

    let command_label = label_parts.join(" ");
    let mode_str = if effective_jobs > 1 {
        format!("{} files · {} workers", files.len(), effective_jobs)
    } else if files.len() == 1 {
        "1 file".to_string()
    } else {
        format!("{} files · serial", files.len())
    };

    let c = UiColors::new(use_color);
    let (term_cols, term_rows) = terminal_size();
    let box_w = term_cols.saturating_sub(4).clamp(64, 96);
    let plan = DashboardPlan::build(&planned);

    let want_expand_native = expand_files || plan.native_groups.len() <= 1;
    let show_expand_tip = !want_expand_native && !plan.native_groups.is_empty();

    // Estimate dashboard height so live in-place redraw never overflows the terminal viewport.
    let compat_lines = if plan.compat_indices.is_empty() {
        0
    } else {
        3 + plan.compat_indices.len()
    };
    let expanded_native_lines: usize = plan
        .native_groups
        .iter()
        .map(|g| 3 + g.indices.len())
        .sum();
    let compact_native_lines = if plan.native_groups.is_empty() {
        0
    } else {
        3 + plan.native_groups.len()
    };
    let live_expand_native = want_expand_native
        && (2 + compat_lines + expanded_native_lines + 6 <= term_rows);

    let animate = use_color && !verbose && !json_mode && (2 + compat_lines + compact_native_lines + 5 <= term_rows);

    let t_all = Instant::now();
    let mut rows: Vec<TestRow> = Vec::with_capacity(files.len());
    let mut states: Vec<RowState> = vec![RowState::Pending; files.len()];
    let mut passed = 0usize;
    let mut failed = 0usize;
    let mut max_worker_hwm_mb = 0.0f64;

    if verbose && !json_mode {
        println!();
        println!(
            "  {}✦{} {}Enchant Tests{}   {}{} · {}{}",
            c.bold_magenta, c.reset, c.bold, c.reset, c.dim, command_label, mode_str, c.reset
        );
        println!("  {}{}{}", c.dim, "─".repeat(box_w), c.reset);
        for (idx, f) in files.iter().enumerate() {
            let m = &planned[idx];
            println!(
                "\n  {}▸{} {}{}{}  {}({}){}",
                c.cyan,
                c.reset,
                c.bold,
                m.label,
                c.reset,
                c.dim,
                f.display(),
                c.reset
            );
            let _ = io::stdout().flush();
            let (res, ms, raw_output) = run_test_file_isolated(f, core_path, None, false);
            let (details, output) = extract_detail_and_clean_output(raw_output);
            let hwm_mb = MemStats::read_self().hwm_mb();
            if hwm_mb > max_worker_hwm_mb {
                max_worker_hwm_mb = hwm_mb;
            }
            let (ok, err_opt) = match res {
                Ok(()) => {
                    passed += 1;
                    states[idx] = RowState::Passed {
                        ms,
                        details: details.clone(),
                    };
                    println!(
                        "  {}✓{} {}  {}{}{}",
                        c.bold_green,
                        c.reset,
                        m.label,
                        c.dim,
                        format_duration_ms(ms),
                        c.reset
                    );
                    (true, None)
                }
                Err(e) => {
                    failed += 1;
                    states[idx] = RowState::Failed {
                        ms,
                        details: details.clone(),
                        error: e.clone(),
                    };
                    println!(
                        "  {}✗{} {}{}{}  {}{}{}",
                        c.bold_red,
                        c.reset,
                        c.red,
                        e,
                        c.reset,
                        c.dim,
                        format_duration_ms(ms),
                        c.reset
                    );
                    (false, Some(e))
                }
            };
            rows.push(TestRow {
                file: f.display().to_string(),
                suite: m.suite.clone(),
                group: m.group.clone(),
                name: m.json_name.clone(),
                details,
                parallel: m.parallel,
                ok,
                ms,
                hwm_mb,
                error: err_opt,
                output,
            });
            if !ok && fail_fast {
                break;
            }
        }
    } else {
        let (tx, rx) = mpsc::channel::<WorkerEvent>();
        let cancel = Arc::new(AtomicBool::new(false));
        let files_arc = Arc::new(files.clone());
        let core_owned = core_path.to_path_buf();
        let mut handles = Vec::new();

        if use_parallel_pool {
            let exe = std::env::current_exe()
                .map_err(|e| format!("ec test: cannot determine current exe: {}", e))?;
            let mut par_indices: VecDeque<usize> = VecDeque::new();
            let mut ser_indices: VecDeque<usize> = VecDeque::new();
            for (idx, m) in planned.iter().enumerate() {
                if m.parallel {
                    par_indices.push_back(idx);
                } else {
                    ser_indices.push_back(idx);
                }
            }

            // Run parallel workers first, then join them before running serial tests
            // exclusively so serial files never contend with parallel CPU/IO load.
            let tx_coord = tx.clone();
            let cancel_coord = Arc::clone(&cancel);
            let files_coord = Arc::clone(&files_arc);
            let exe_coord = exe.clone();
            let core_coord = core_owned.clone();
            handles.push(std::thread::spawn(move || {
                if !par_indices.is_empty() {
                    let par_workers = effective_jobs.min(par_indices.len()).max(1);
                    let shared_q = Arc::new(Mutex::new(par_indices));
                    let mut par_handles = Vec::with_capacity(par_workers);
                    for _ in 0..par_workers {
                        let q = Arc::clone(&shared_q);
                        let tx_w = tx_coord.clone();
                        let cancel_w = Arc::clone(&cancel_coord);
                        let files_w = Arc::clone(&files_coord);
                        let exe_w = exe_coord.clone();
                        let core_w = core_coord.clone();
                        par_handles.push(std::thread::spawn(move || loop {
                            if cancel_w.load(Ordering::Relaxed) {
                                break;
                            }
                            let next_idx = {
                                let mut guard = q.lock().unwrap();
                                guard.pop_front()
                            };
                            let Some(idx) = next_idx else { break };
                            let _ = tx_w.send(WorkerEvent::Started {
                                idx,
                                started_at: Instant::now(),
                            });
                            let (res, ms, hwm_mb, details, output) =
                                spawn_test_worker(&exe_w, &files_w[idx], &core_w);
                            let (ok, error) = match res {
                                Ok(()) => (true, None),
                                Err(e) => (false, Some(e)),
                            };
                            let _ = tx_w.send(WorkerEvent::Finished {
                                idx,
                                ok,
                                ms,
                                hwm_mb,
                                details,
                                error,
                                output,
                            });
                        }));
                    }
                    for h in par_handles {
                        let _ = h.join();
                    }
                }
                for idx in ser_indices {
                    if cancel_coord.load(Ordering::Relaxed) {
                        break;
                    }
                    let _ = tx_coord.send(WorkerEvent::Started {
                        idx,
                        started_at: Instant::now(),
                    });
                    let (res, ms, hwm_mb, details, output) =
                        spawn_test_worker(&exe_coord, &files_coord[idx], &core_coord);
                    let (ok, error) = match res {
                        Ok(()) => (true, None),
                        Err(e) => (false, Some(e)),
                    };
                    let _ = tx_coord.send(WorkerEvent::Finished {
                        idx,
                        ok,
                        ms,
                        hwm_mb,
                        details,
                        error,
                        output,
                    });
                }
            }));
        } else {
            // Single-file or --serial execution on a worker thread with generous stack so
            // the live animated dashboard updates smoothly on the main thread.
            let tx_s = tx.clone();
            let cancel_s = Arc::clone(&cancel);
            let files_s = Arc::clone(&files_arc);
            let core_s = core_owned.clone();
            let h = std::thread::Builder::new()
                .stack_size(16 * 1024 * 1024)
                .spawn(move || {
                    for (idx, f) in files_s.iter().enumerate() {
                        if cancel_s.load(Ordering::Relaxed) {
                            break;
                        }
                        let _ = tx_s.send(WorkerEvent::Started {
                            idx,
                            started_at: Instant::now(),
                        });
                        let (res, ms, raw_output) =
                            run_test_file_isolated(f, &core_s, None, true);
                        let (details, output) = extract_detail_and_clean_output(raw_output);
                        let hwm_mb = MemStats::read_self().hwm_mb();
                        let (ok, error) = match res {
                            Ok(()) => (true, None),
                            Err(e) => (false, Some(e)),
                        };
                        let _ = tx_s.send(WorkerEvent::Finished {
                            idx,
                            ok,
                            ms,
                            hwm_mb,
                            details,
                            error,
                            output,
                        });
                    }
                })
                .map_err(|e| format!("ec test: failed to spawn runner thread: {}", e))?;
            handles.push(h);
        }
        drop(tx);

        let mut cursor = CursorGuard::hide(animate);
        let mut prev_lines = 0usize;
        let mut tick = 0usize;
        let mut out = io::stdout();

        if animate {
            let lines = build_dashboard_lines(
                &command_label,
                &mode_str,
                &planned,
                &states,
                &plan,
                live_expand_native,
                box_w,
                tick,
                t_all,
                false,
                0.0,
                false,
                &c,
            );
            draw_dashboard_inplace(&mut out, &mut prev_lines, &lines);
        }

        loop {
            match rx.recv_timeout(Duration::from_millis(55)) {
                Ok(WorkerEvent::Started { idx, started_at }) => {
                    states[idx] = RowState::Running(started_at);
                    if animate {
                        let lines = build_dashboard_lines(
                            &command_label,
                            &mode_str,
                            &planned,
                            &states,
                            &plan,
                            live_expand_native,
                            box_w,
                            tick,
                            t_all,
                            false,
                            max_worker_hwm_mb,
                            false,
                            &c,
                        );
                        draw_dashboard_inplace(&mut out, &mut prev_lines, &lines);
                    }
                }
                Ok(WorkerEvent::Finished {
                    idx,
                    ok,
                    ms,
                    hwm_mb,
                    details,
                    error,
                    output,
                }) => {
                    if hwm_mb > max_worker_hwm_mb {
                        max_worker_hwm_mb = hwm_mb;
                    }
                    if ok {
                        passed += 1;
                        states[idx] = RowState::Passed {
                            ms,
                            details: details.clone(),
                        };
                    } else {
                        failed += 1;
                        states[idx] = RowState::Failed {
                            ms,
                            details: details.clone(),
                            error: error.clone().unwrap_or_else(|| "test failed".into()),
                        };
                        if fail_fast {
                            cancel.store(true, Ordering::Relaxed);
                        }
                    }
                    let m = &planned[idx];
                    rows.push(TestRow {
                        file: files[idx].display().to_string(),
                        suite: m.suite.clone(),
                        group: m.group.clone(),
                        name: m.json_name.clone(),
                        details,
                        parallel: m.parallel,
                        ok,
                        ms,
                        hwm_mb,
                        error,
                        output,
                    });
                    if animate {
                        let lines = build_dashboard_lines(
                            &command_label,
                            &mode_str,
                            &planned,
                            &states,
                            &plan,
                            live_expand_native,
                            box_w,
                            tick,
                            t_all,
                            false,
                            max_worker_hwm_mb,
                            false,
                            &c,
                        );
                        draw_dashboard_inplace(&mut out, &mut prev_lines, &lines);
                    }
                }
                Err(mpsc::RecvTimeoutError::Timeout) => {
                    tick = tick.wrapping_add(1);
                    if animate {
                        let lines = build_dashboard_lines(
                            &command_label,
                            &mode_str,
                            &planned,
                            &states,
                            &plan,
                            live_expand_native,
                            box_w,
                            tick,
                            t_all,
                            false,
                            max_worker_hwm_mb,
                            false,
                            &c,
                        );
                        draw_dashboard_inplace(&mut out, &mut prev_lines, &lines);
                    }
                }
                Err(mpsc::RecvTimeoutError::Disconnected) => break,
            }
        }

        for h in handles {
            let _ = h.join();
        }

        let peak_hwm_now = max_worker_hwm_mb.max(MemStats::read_self().hwm_mb());
        if animate {
            if want_expand_native && !live_expand_native {
                clear_dashboard_inplace(&mut out, &mut prev_lines);
                cursor.show();
                let final_lines = build_dashboard_lines(
                    &command_label,
                    &mode_str,
                    &planned,
                    &states,
                    &plan,
                    true,
                    box_w,
                    tick,
                    t_all,
                    true,
                    peak_hwm_now,
                    false,
                    &c,
                );
                for line in final_lines {
                    println!("{}", line);
                }
            } else {
                let final_lines = build_dashboard_lines(
                    &command_label,
                    &mode_str,
                    &planned,
                    &states,
                    &plan,
                    live_expand_native,
                    box_w,
                    tick,
                    t_all,
                    true,
                    peak_hwm_now,
                    show_expand_tip,
                    &c,
                );
                draw_dashboard_inplace(&mut out, &mut prev_lines, &final_lines);
                cursor.show();
            }
        } else if !json_mode {
            let final_lines = build_dashboard_lines(
                &command_label,
                &mode_str,
                &planned,
                &states,
                &plan,
                want_expand_native,
                box_w,
                tick,
                t_all,
                true,
                peak_hwm_now,
                show_expand_tip,
                &c,
            );
            for line in final_lines {
                println!("{}", line);
            }
        }
    }

    let total_ms = t_all.elapsed().as_secs_f64() * 1000.0;
    let peak_hwm_mb = max_worker_hwm_mb.max(MemStats::read_self().hwm_mb());

    if json_mode {
        rows.sort_by(|a, b| a.file.cmp(&b.file));
        let mut suite_stats: BTreeMap<String, (usize, usize, f64)> = BTreeMap::new();
        for r in &rows {
            let entry = suite_stats.entry(r.group.clone()).or_insert((0, 0, 0.0));
            if r.ok {
                entry.0 += 1;
            } else {
                entry.1 += 1;
            }
            entry.2 += r.ms;
        }
        let suites_json: Vec<String> = suite_stats
            .iter()
            .map(|(sname, (sp, sf, sms))| {
                format!(
                    "{{\"suite\":\"{}\",\"passed\":{},\"failed\":{},\"total\":{},\"elapsed_ms\":{:.2}}}",
                    json_esc(sname),
                    sp,
                    sf,
                    sp + sf,
                    sms
                )
            })
            .collect();
        let results_json: Vec<String> = rows
            .iter()
            .map(|r| {
                let mut fields = vec![
                    format!("\"file\":\"{}\"", json_esc(&r.file)),
                    format!("\"suite\":\"{}\"", json_esc(&r.suite)),
                    format!("\"group\":\"{}\"", json_esc(&r.group)),
                    format!("\"name\":\"{}\"", json_esc(&r.name)),
                    format!("\"parallel\":{}", r.parallel),
                    format!("\"ok\":{}", r.ok),
                    format!("\"ms\":{:.2}", r.ms),
                ];
                if let Some(ref d) = r.details {
                    fields.push(format!("\"details\":\"{}\"", json_esc(d)));
                }
                if let Some(ref e) = r.error {
                    fields.push(format!("\"error\":\"{}\"", json_esc(e)));
                }
                if !r.ok && !r.output.is_empty() {
                    let tail: Vec<String> = r
                        .output
                        .iter()
                        .rev()
                        .take(10)
                        .rev()
                        .map(|l| format!("\"{}\"", json_esc(l)))
                        .collect();
                    fields.push(format!("\"output\":[{}]", tail.join(",")));
                }
                format!("{{{}}}", fields.join(","))
            })
            .collect();
        println!(
            "{{\"ok\":{},\"command\":\"{}\",\"jobs\":{},\"parallel_files\":{},\"serial_files\":{},\"passed\":{},\"failed\":{},\"total\":{},\"elapsed_ms\":{:.2},\"vm_hwm_mb\":{:.2},\"suites\":[{}],\"results\":[{}]}}",
            failed == 0,
            json_esc(&command_label),
            effective_jobs,
            parallel_count,
            serial_count,
            passed,
            failed,
            rows.len(),
            total_ms,
            peak_hwm_mb,
            suites_json.join(","),
            results_json.join(",")
        );
    } else {
        if verbose {
            println!();
            println!("  {}{}{}", c.dim, "─".repeat(box_w), c.reset);
            let badge = if failed == 0 {
                c.pass_pill
            } else {
                c.fail_pill
            };
            println!(
                "  {}  {}{}/{} passed{}  {}· {} · peak {}{}",
                badge,
                c.bold,
                passed,
                rows.len(),
                c.reset,
                c.dim,
                format_duration_ms(total_ms),
                format_mem_mb(peak_hwm_mb),
                c.reset
            );
        }

        if failed > 0 {
            let mut failed_rows: Vec<&TestRow> = rows.iter().filter(|r| !r.ok).collect();
            failed_rows.sort_by(|a, b| a.file.cmp(&b.file));
            println!();
            println!("  {}Failures ({}){}", c.bold_red, failed_rows.len(), c.reset);
            println!("  {}{}{}", c.dim, "─".repeat(box_w), c.reset);
            for r in &failed_rows {
                println!(
                    "    {}✗{} {}{}{}  {}({}){}",
                    c.bold_red,
                    c.reset,
                    c.bold,
                    r.file,
                    c.reset,
                    c.dim,
                    format_duration_ms(r.ms),
                    c.reset
                );
                if let Some(ref e) = r.error {
                    println!("      {}{}{}", c.red, e, c.reset);
                }
                if !r.output.is_empty() {
                    let tail_start = r.output.len().saturating_sub(5);
                    for line in &r.output[tail_start..] {
                        println!("      {}│ {}{}", c.dim, line, c.reset);
                    }
                }
            }
            let rerun_paths: Vec<&str> = failed_rows.iter().take(3).map(|r| r.file.as_str()).collect();
            println!(
                "\n  {}Re-run:{} ec test {}",
                c.dim,
                c.reset,
                rerun_paths.join(" ")
            );
        }
        println!();
    }

    if failed > 0 {
        Err(format!("{} test file(s) failed", failed))
    } else {
        Ok(())
    }
}
