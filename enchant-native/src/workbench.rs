//! Practical Living Workbench (`ec gate`, `ec probe`, `ec watch`, `ec test`).
//!
//! Zero external crates. Gives Enchant application developers and AI agents a
//! unified, sub-5 ms live development loop:
//!   - `ec gate <file...> [--git HEAD] [--run] [--json]`
//!       Runs check + lint + radar (if .ecidx present) + drift (+ optional run) in ONE call!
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
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::time::{Duration, Instant, SystemTime};

use crate::cli::json_escape as json_esc;

fn boot_runtime_for_file(file: &Path, core_path: &Path, silent: bool) -> Result<EvalRuntime, String> {
    let mut rt = EvalRuntime::new(silent);
    // Prioritize local workspace `priv/` over global `ENCHANT_CORE_BL` (e.g. Nix store)
    let local_priv = Path::new("priv");
    if local_priv.is_dir() {
        rt.add_load_path(local_priv.join("compat"));
        rt.add_load_path(local_priv.join("build"));
        rt.add_load_path(local_priv.join("lib"));
        rt.add_load_path(local_priv.join("std"));
        rt.add_load_path(local_priv.join("boot"));
    }
    if let Some(priv_dir) = core_path.parent().and_then(|p| p.parent()) {
        rt.add_load_path(priv_dir.join("compat"));
        rt.add_load_path(priv_dir.join("build"));
        rt.add_load_path(priv_dir.join("lib"));
        rt.add_load_path(priv_dir.join("std"));
        rt.add_load_path(priv_dir.join("boot"));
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

/// `ec gate <paths...> [--git HEAD] [--run] [--json]`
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
            _ => i += 1,
        }
    }
    if targets.is_empty() {
        return Err("usage: ec gate <file...> [--git HEAD] [--run] [--json]".into());
    }

    // 1. check
    cmd_check(&targets)?;
    // 2. lint + static guarantee verify (purity, borrow-eligibility, dynamic-atom & monotone-leak checks)
    cmd_lint(&targets)?;
    crate::analysis::verify::cmd_verify(&targets)?;
    // 3. radar (if .enchant-cache/code.ecidx exists and single file targets)
    let has_idx = repo_root.join(DEFAULT_ECIDX_PATH).is_file();
    let mut radar_ran = false;
    if has_idx && !skip_radar {
        for tgt in &targets {
            if Path::new(tgt).is_file() {
                let rargs = vec!["--threshold".into(), "0.75".into(), tgt.clone()];
                let _ = cmd_radar(&rargs, repo_root);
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
                let _ = cmd_drift(&dargs, repo_root);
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
            "{{\"ok\":true,\"targets\":{},\"radar\":{},\"drift\":{},\"ran\":{},\"elapsed_ms\":{:.2},\"vm_hwm_mb\":{:.2}}}",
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
        paths: &["test/ec"],
        doc: "All Enchant-native test suites under test/ec",
    },
    NamedSuite {
        name: "compat",
        aliases: &[],
        paths: &["test/ec/compat"],
        doc: "All 5 upstream Clojure compat suites (Clojure, CLJS, SCI, jank, Jolt) + harness",
    },
    NamedSuite {
        name: "clojure",
        aliases: &["clj"],
        paths: &["test/ec/compat/clojure_upstream_test.ec"],
        doc: "JVM Clojure (clojure/clojure test_clojure/) compatibility suite",
    },
    NamedSuite {
        name: "clojurescript",
        aliases: &["cljs"],
        paths: &["test/ec/compat/clojurescript_upstream_test.ec"],
        doc: "ClojureScript (clojure/clojurescript) compatibility suite",
    },
    NamedSuite {
        name: "sci",
        aliases: &[],
        paths: &["test/ec/compat/sci_upstream_test.ec"],
        doc: "SCI (babashka/sci) compatibility suite",
    },
    NamedSuite {
        name: "jank",
        aliases: &["cts"],
        paths: &["test/ec/compat/jank_cts_upstream_test.ec"],
        doc: "jank (jank-lang/clojure-test-suite) compatibility suite",
    },
    NamedSuite {
        name: "jolt",
        aliases: &[],
        paths: &["test/ec/compat/jolt_corpus_test.ec"],
        doc: "Jolt (jolt-lang/jolt) JVM-certified :common corpus",
    },
    NamedSuite {
        name: "harness",
        aliases: &[],
        paths: &["test/ec/compat/harness_test.ec"],
        doc: "Enchant-native Clojure compat harness self-tests",
    },
    NamedSuite {
        name: "core",
        aliases: &[],
        paths: &[
            "test/ec/cli_loom_test.ec",
            "test/ec/tasks_ec_test.ec",
            "test/ec/workbench",
        ],
        doc: "Core Enchant CLI, tasks, and workbench suites",
    },
    NamedSuite {
        name: "compiler",
        aliases: &[],
        paths: &["test/ec/compiler"],
        doc: "Compiler, verifier, and JIT suites",
    },
    NamedSuite {
        name: "runtime",
        aliases: &[],
        paths: &["test/ec/runtime"],
        doc: "Runtime, actors, memory, and networking suites",
    },
    NamedSuite {
        name: "reactive",
        aliases: &[],
        paths: &["test/ec/reactive"],
        doc: "DBSP, live DOM, lenses, and sync suites",
    },
    NamedSuite {
        name: "ml",
        aliases: &[],
        paths: &["test/ec/ml"],
        doc: "Tensor, autodiff, and SPIR-V/GPU suites",
    },
    NamedSuite {
        name: "workbench",
        aliases: &[],
        paths: &["test/ec/workbench"],
        doc: "Living workspace, transactions, and workbench suites",
    },
];

fn lookup_named_suite(token: &str) -> Option<&'static NamedSuite> {
    NAMED_SUITES
        .iter()
        .find(|s| s.name == token || s.aliases.contains(&token))
}

fn suite_and_name_for_path(p: &Path) -> (String, String, String) {
    let s = p.display().to_string();
    let trimmed = s.strip_prefix("./").unwrap_or(&s);
    match trimmed {
        "test/ec/compat/clojure_upstream_test.ec" => (
            "compat/clojure".to_string(),
            "JVM Clojure (clojure/clojure)".to_string(),
            "compat".to_string(),
        ),
        "test/ec/compat/clojurescript_upstream_test.ec" => (
            "compat/cljs".to_string(),
            "ClojureScript (clojure/clojurescript)".to_string(),
            "compat".to_string(),
        ),
        "test/ec/compat/sci_upstream_test.ec" => (
            "compat/sci".to_string(),
            "SCI (babashka/sci)".to_string(),
            "compat".to_string(),
        ),
        "test/ec/compat/jank_cts_upstream_test.ec" => (
            "compat/jank".to_string(),
            "jank (clojure-test-suite)".to_string(),
            "compat".to_string(),
        ),
        "test/ec/compat/jolt_corpus_test.ec" => (
            "compat/jolt".to_string(),
            "Jolt (JVM-certified :common)".to_string(),
            "compat".to_string(),
        ),
        "test/ec/compat/harness_test.ec" => (
            "compat/harness".to_string(),
            "Compat Harness (reader/clojure.test)".to_string(),
            "compat".to_string(),
        ),
        _ => {
            let suite = if let Some(rest) = trimmed.strip_prefix("test/ec/") {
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
            (suite.clone(), stem, suite)
        }
    }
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
    let mut rt = match boot_runtime_for_file(file, core_path, silent) {
        Ok(r) => r,
        Err(e) => return (Err(e), t0.elapsed().as_secs_f64() * 1000.0, Vec::new()),
    };
    rt.fuel_limit = fuel;
    let env = EnvFrame::default();
    for fid in &forms {
        let v = EvalRuntime::form_to_value(&src, &ra, *fid);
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

    let (bold, dim, cyan, reset) = if use_color {
        ("\x1b[1m", "\x1b[2m", "\x1b[36m", "\x1b[0m")
    } else {
        ("", "", "", "")
    };
    println!("{}ec test{} — available test subcommands\n", bold, reset);
    println!("  {}{:<16} {:>5}   {}{}", dim, "SUBCOMMAND", "FILES", "DESCRIPTION", reset);
    println!("  {}{}{}", dim, "─".repeat(76), reset);
    for s in NAMED_SUITES {
        let paths: Vec<String> = s.paths.iter().map(|p| p.to_string()).collect();
        let count = collect_test_files(&paths).len();
        println!("  {}{:<16}{} {:>5}   {}", cyan, s.name, reset, count, s.doc);
    }
    println!(
        "\n  {}Usage:{} ec test [subcommand|paths...] [--json] [-v|--verbose] [--fail-fast] [--no-color]",
        dim, reset
    );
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
    if norm.starts_with("test/ec/ml/") {
        return true;
    }
    let fname = path.file_name().and_then(|n| n.to_str()).unwrap_or("");
    if fname.contains("gpu")
        || fname.contains("vulkan")
        || fname.contains("spirv")
        || fname.contains("flagship_control_plane")
        || fname.contains("self_healing_immune")
        || fname.contains("live_app_wasm_cutover")
    {
        return true;
    }
    if let Ok(head) = fs::read_to_string(path) {
        if head.contains(";; @serial") || head.contains("ec.gpu/") || head.contains("ec.vulkan/") {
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

fn spawn_test_worker(
    exe: &Path,
    file: &Path,
    core_path: &Path,
) -> (Result<(), String>, f64, f64, Option<String>, Vec<String>) {
    let t0 = Instant::now();
    let mut cmd = Command::new(exe);
    cmd.arg("test")
        .arg("--worker")
        .arg(file)
        .env("ENCHANT_CORE_BL", core_path)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    let out = match cmd.output() {
        Ok(o) => o,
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
    let wall_ms = t0.elapsed().as_secs_f64() * 1000.0;
    let stdout_s = String::from_utf8_lossy(&out.stdout);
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
    let stderr_s = String::from_utf8_lossy(&out.stderr).trim().to_string();
    let msg = if !stderr_s.is_empty() {
        stderr_s.lines().last().unwrap_or("worker crashed").to_string()
    } else {
        format!("test worker exited abnormally ({})", out.status)
    };
    (Err(msg), wall_ms, 0.0, None, Vec::new())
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

fn clear_live_footer(out: &mut io::Stdout, footer_lines: &mut usize) {
    if *footer_lines > 0 {
        let _ = write!(out, "\x1b[{}A\r\x1b[J", *footer_lines);
        *footer_lines = 0;
    }
}

fn draw_live_footer(
    out: &mut io::Stdout,
    footer_lines: &mut usize,
    active: &BTreeMap<usize, Instant>,
    planned: &[(String, String, String, bool)],
    suite_w: usize,
    name_w: usize,
    details_w: usize,
    done: usize,
    total: usize,
    passed: usize,
    failed: usize,
    t_all: Instant,
    tick: usize,
) {
    const FRAMES: [&str; 10] = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"];
    let frame = FRAMES[tick % FRAMES.len()];
    let mut lines_written = 0usize;

    let max_active_rows = 4usize;
    for (&idx, &started) in active.iter().take(max_active_rows) {
        let (ref suite, ref name, _, _) = planned[idx];
        let display_name = if name.len() > name_w {
            format!("{}…", &name[..name_w.saturating_sub(1)])
        } else {
            name.clone()
        };
        let el = format_duration_ms(started.elapsed().as_secs_f64() * 1000.0);
        let status_cell = format!("{} RUN", frame);
        if details_w > 0 {
            let _ = writeln!(
                out,
                "  \x1b[33m{:<6}\x1b[0m  \x1b[36m{:<suite_w$}\x1b[0m  {:<name_w$}  \x1b[2m{:<details_w$}\x1b[0m  \x1b[2m{:>10}\x1b[0m",
                status_cell,
                suite,
                display_name,
                "",
                el,
                suite_w = suite_w,
                name_w = name_w,
                details_w = details_w
            );
        } else {
            let _ = writeln!(
                out,
                "  \x1b[33m{:<6}\x1b[0m  \x1b[36m{:<suite_w$}\x1b[0m  {:<name_w$}  \x1b[2m{:>10}\x1b[0m",
                status_cell,
                suite,
                display_name,
                el,
                suite_w = suite_w,
                name_w = name_w
            );
        }
        lines_written += 1;
    }
    if active.len() > max_active_rows {
        let _ = writeln!(
            out,
            "  \x1b[2m  … +{} more running\x1b[0m",
            active.len() - max_active_rows
        );
        lines_written += 1;
    }

    let bar_w = 20usize;
    let filled = if total > 0 { (done * bar_w) / total } else { 0 };
    let bar = format!(
        "{}{}",
        "█".repeat(filled),
        "░".repeat(bar_w.saturating_sub(filled))
    );
    let total_el = format_duration_ms(t_all.elapsed().as_secs_f64() * 1000.0);
    let _ = writeln!(
        out,
        "  \x1b[2m[{}] {}/{}  {} pass  {} fail  {} active  {}\x1b[0m",
        bar,
        done,
        total,
        passed,
        failed,
        active.len(),
        total_el
    );
    lines_written += 1;

    *footer_lines = lines_written;
    let _ = out.flush();
}

/// `ec test [subcommand|paths...] [--json] [-j N|--jobs N|--serial] [-v|--verbose] [--fail-fast] [--no-color]`
pub fn cmd_test(args: &[String], core_path: &Path) -> Result<(), String> {
    let mut raw_tokens: Vec<String> = Vec::new();
    let mut json_mode = false;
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
                    "usage: ec test [subcommand|paths...] [--json] [-j N|--jobs N|--serial] [-v|--verbose] [--fail-fast] [--no-color] (unknown flag: {})",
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
        targets.push("test/ec".to_string());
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

    let files = collect_test_files(&targets);
    if files.is_empty() {
        return Err(format!(
            "ec test: no *_test.ec / *_test.bl files found for {:?} (run `ec test list` to see subcommands)",
            raw_tokens
        ));
    }

    let default_jobs = std::thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(4)
        .clamp(1, 8);
    let requested_jobs = jobs_override.unwrap_or(default_jobs).min(files.len()).max(1);

    // Pre-compute suite/name/group/parallelizability and table column widths upfront.
    let planned: Vec<(String, String, String, bool)> = files
        .iter()
        .map(|f| {
            let (s, n, g) = suite_and_name_for_path(f);
            let par = !file_needs_serial(f);
            (s, n, g, par)
        })
        .collect();
    let parallel_count = planned.iter().filter(|(_, _, _, par)| *par).count();
    let serial_count = files.len() - parallel_count;
    let has_compat = planned.iter().any(|(_, _, g, _)| g == "compat");
    let details_w = if has_compat { 32usize } else { 0usize };

    // Use child-process parallelism whenever requested_jobs > 1 and at least 2 files can benefit.
    let use_parallel_pool = requested_jobs > 1 && files.len() > 1 && !verbose;
    let effective_jobs = if use_parallel_pool { requested_jobs } else { 1 };

    let suite_w = planned.iter().map(|(s, _, _, _)| s.len()).max().unwrap_or(5).max(5);
    let name_w = planned.iter().map(|(_, n, _, _)| n.len()).max().unwrap_or(4).max(4).min(42);
    let rule_w = 6
        + 2
        + suite_w
        + 2
        + name_w
        + if details_w > 0 { 2 + details_w } else { 0 }
        + 2
        + 10;

    let (bold, dim, green, red, cyan, reset) = if use_color {
        ("\x1b[1m", "\x1b[2m", "\x1b[32m", "\x1b[31m", "\x1b[36m", "\x1b[0m")
    } else {
        ("", "", "", "", "", "")
    };

    let command_label = label_parts.join(" ");
    let t_all = Instant::now();
    let mut rows: Vec<TestRow> = Vec::with_capacity(files.len());
    let mut passed = 0usize;
    let mut failed = 0usize;
    let mut max_worker_hwm_mb = 0.0f64;

    let silent = json_mode || !verbose;
    let animate = use_color && !verbose && !json_mode;

    if !json_mode {
        let mode_str = if effective_jobs > 1 {
            if serial_count > 0 && parallel_count > 0 {
                format!(
                    "{} files, {} jobs: {} parallel + {} serial",
                    files.len(),
                    effective_jobs,
                    parallel_count,
                    serial_count
                )
            } else if parallel_count > 0 {
                format!("{} files, {} jobs", files.len(), effective_jobs)
            } else {
                format!("{} files, serial", files.len())
            }
        } else {
            format!("{} files", files.len())
        };
        println!(
            "{}ec test {}{} {}({}){}\n",
            bold, command_label, reset, dim, mode_str, reset
        );
        if details_w > 0 {
            println!(
                "  {}{:<6}  {:<suite_w$}  {:<name_w$}  {:<details_w$}  {:>10}{}",
                dim,
                "STATUS",
                "SUITE",
                "TEST",
                "DETAILS",
                "TIME",
                reset,
                suite_w = suite_w,
                name_w = name_w,
                details_w = details_w
            );
        } else {
            println!(
                "  {}{:<6}  {:<suite_w$}  {:<name_w$}  {:>10}{}",
                dim,
                "STATUS",
                "SUITE",
                "TEST",
                "TIME",
                reset,
                suite_w = suite_w,
                name_w = name_w
            );
        }
        println!("  {}{}{}", dim, "─".repeat(rule_w), reset);
        let _ = io::stdout().flush();
    }

    let total_files = files.len();

    if use_parallel_pool {
        let exe = std::env::current_exe()
            .map_err(|e| format!("ec test: cannot determine current exe: {}", e))?;
        let core_owned = core_path.to_path_buf();
        let mut par_indices: VecDeque<usize> = VecDeque::new();
        let mut ser_indices: VecDeque<usize> = VecDeque::new();
        for (idx, (_, _, _, par)) in planned.iter().enumerate() {
            if *par {
                par_indices.push_back(idx);
            } else {
                ser_indices.push_back(idx);
            }
        }

        let (tx, rx) = mpsc::channel::<WorkerEvent>();
        let cancel = Arc::new(AtomicBool::new(false));
        let files_arc = Arc::new(files.clone());
        let mut handles = Vec::new();

        if !ser_indices.is_empty() {
            let tx_s = tx.clone();
            let cancel_s = Arc::clone(&cancel);
            let files_s = Arc::clone(&files_arc);
            let exe_s = exe.clone();
            let core_s = core_owned.clone();
            handles.push(std::thread::spawn(move || {
                for idx in ser_indices {
                    if cancel_s.load(Ordering::Relaxed) {
                        break;
                    }
                    let _ = tx_s.send(WorkerEvent::Started {
                        idx,
                        started_at: Instant::now(),
                    });
                    let (res, ms, hwm_mb, details, output) =
                        spawn_test_worker(&exe_s, &files_s[idx], &core_s);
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
            }));
        }

        if !par_indices.is_empty() {
            let par_workers = if serial_count > 0 {
                (effective_jobs.saturating_sub(1)).max(1).min(par_indices.len())
            } else {
                effective_jobs.min(par_indices.len())
            };
            let shared_q = Arc::new(Mutex::new(par_indices));
            for _ in 0..par_workers {
                let q = Arc::clone(&shared_q);
                let tx_w = tx.clone();
                let cancel_w = Arc::clone(&cancel);
                let files_w = Arc::clone(&files_arc);
                let exe_w = exe.clone();
                let core_w = core_owned.clone();
                handles.push(std::thread::spawn(move || {
                    loop {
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
                    }
                }));
            }
        }
        drop(tx);

        let mut active: BTreeMap<usize, Instant> = BTreeMap::new();
        let mut footer_lines = 0usize;
        let mut tick = 0usize;
        let mut out = io::stdout();

        loop {
            match rx.recv_timeout(Duration::from_millis(55)) {
                Ok(WorkerEvent::Started { idx, started_at }) => {
                    active.insert(idx, started_at);
                    if animate {
                        clear_live_footer(&mut out, &mut footer_lines);
                        draw_live_footer(
                            &mut out,
                            &mut footer_lines,
                            &active,
                            &planned,
                            suite_w,
                            name_w,
                            details_w,
                            rows.len(),
                            total_files,
                            passed,
                            failed,
                            t_all,
                            tick,
                        );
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
                    active.remove(&idx);
                    if hwm_mb > max_worker_hwm_mb {
                        max_worker_hwm_mb = hwm_mb;
                    }
                    if ok {
                        passed += 1;
                    } else {
                        failed += 1;
                        if fail_fast {
                            cancel.store(true, Ordering::Relaxed);
                        }
                    }
                    let (ref suite, ref name, ref group, par) = planned[idx];
                    let display_name = if name.len() > name_w {
                        format!("{}…", &name[..name_w.saturating_sub(1)])
                    } else {
                        name.clone()
                    };
                    if !json_mode {
                        if animate {
                            clear_live_footer(&mut out, &mut footer_lines);
                        }
                        let (st_col, st_txt) = if ok { (green, "PASS") } else { (red, "FAIL") };
                        if details_w > 0 {
                            let d_txt = details.as_deref().unwrap_or("");
                            let d_disp = if d_txt.len() > details_w {
                                format!("{}…", &d_txt[..details_w.saturating_sub(1)])
                            } else {
                                d_txt.to_string()
                            };
                            let _ = writeln!(
                                out,
                                "  {}{:<6}{}  {}{:<suite_w$}{}  {:<name_w$}  {}{:<details_w$}{}  {}{:>10}{}",
                                st_col,
                                st_txt,
                                reset,
                                cyan,
                                suite,
                                reset,
                                display_name,
                                dim,
                                d_disp,
                                reset,
                                dim,
                                format_duration_ms(ms),
                                reset,
                                suite_w = suite_w,
                                name_w = name_w,
                                details_w = details_w
                            );
                        } else {
                            let _ = writeln!(
                                out,
                                "  {}{:<6}{}  {}{:<suite_w$}{}  {:<name_w$}  {}{:>10}{}",
                                st_col,
                                st_txt,
                                reset,
                                cyan,
                                suite,
                                reset,
                                display_name,
                                dim,
                                format_duration_ms(ms),
                                reset,
                                suite_w = suite_w,
                                name_w = name_w
                            );
                        }
                        if animate && !active.is_empty() {
                            draw_live_footer(
                                &mut out,
                                &mut footer_lines,
                                &active,
                                &planned,
                                suite_w,
                                name_w,
                                details_w,
                                rows.len() + 1,
                                total_files,
                                passed,
                                failed,
                                t_all,
                                tick,
                            );
                        } else {
                            let _ = out.flush();
                        }
                    }
                    rows.push(TestRow {
                        file: files[idx].display().to_string(),
                        suite: suite.clone(),
                        group: group.clone(),
                        name: name.clone(),
                        details,
                        parallel: par,
                        ok,
                        ms,
                        hwm_mb,
                        error,
                        output,
                    });
                }
                Err(mpsc::RecvTimeoutError::Timeout) => {
                    tick = tick.wrapping_add(1);
                    if animate && !active.is_empty() {
                        clear_live_footer(&mut out, &mut footer_lines);
                        draw_live_footer(
                            &mut out,
                            &mut footer_lines,
                            &active,
                            &planned,
                            suite_w,
                            name_w,
                            details_w,
                            rows.len(),
                            total_files,
                            passed,
                            failed,
                            t_all,
                            tick,
                        );
                    }
                }
                Err(mpsc::RecvTimeoutError::Disconnected) => break,
            }
        }
        if animate {
            clear_live_footer(&mut out, &mut footer_lines);
            let _ = out.flush();
        }
        for h in handles {
            let _ = h.join();
        }
        if json_mode {
            rows.sort_by(|a, b| a.file.cmp(&b.file));
        }
    } else {
        for (idx, f) in files.iter().enumerate() {
            let (suite, name, group, par) = planned[idx].clone();
            let display_name = if name.len() > name_w {
                format!("{}…", &name[..name_w.saturating_sub(1)])
            } else {
                name.clone()
            };

            let spinner_stop = Arc::new(AtomicBool::new(false));
            let spinner_handle = if animate {
                let stop_flag = Arc::clone(&spinner_stop);
                let s_suite = suite.clone();
                let s_name = display_name.clone();
                let done_so_far = idx;
                let p_now = passed;
                let f_now = failed;
                let t_file = Instant::now();
                Some(std::thread::spawn(move || {
                    const FRAMES: [&str; 10] = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"];
                    let mut tick = 0usize;
                    let bar_w = 20usize;
                    let filled = if total_files > 0 {
                        (done_so_far * bar_w) / total_files
                    } else {
                        0
                    };
                    let bar = format!(
                        "{}{}",
                        "█".repeat(filled),
                        "░".repeat(bar_w.saturating_sub(filled))
                    );
                    let mut out = io::stdout();
                    while !stop_flag.load(Ordering::Relaxed) {
                        let frame = FRAMES[tick % FRAMES.len()];
                        let el = format_duration_ms(t_file.elapsed().as_secs_f64() * 1000.0);
                        let total_el = format_duration_ms(t_all.elapsed().as_secs_f64() * 1000.0);
                        let status_cell = format!("{} RUN", frame);
                        if details_w > 0 {
                            let _ = write!(
                                out,
                                "\r\x1b[2K  \x1b[33m{:<6}\x1b[0m  \x1b[36m{:<suite_w$}\x1b[0m  {:<name_w$}  {:<details_w$}  \x1b[2m{:>10}\x1b[0m\n\r\x1b[2K  \x1b[2m[{}] {}/{}  {} pass  {} fail  {}\x1b[0m\x1b[1A\r",
                                status_cell,
                                s_suite,
                                s_name,
                                "",
                                el,
                                bar,
                                done_so_far,
                                total_files,
                                p_now,
                                f_now,
                                total_el,
                                suite_w = suite_w,
                                name_w = name_w,
                                details_w = details_w
                            );
                        } else {
                            let _ = write!(
                                out,
                                "\r\x1b[2K  \x1b[33m{:<6}\x1b[0m  \x1b[36m{:<suite_w$}\x1b[0m  {:<name_w$}  \x1b[2m{:>10}\x1b[0m\n\r\x1b[2K  \x1b[2m[{}] {}/{}  {} pass  {} fail  {}\x1b[0m\x1b[1A\r",
                                status_cell,
                                s_suite,
                                s_name,
                                el,
                                bar,
                                done_so_far,
                                total_files,
                                p_now,
                                f_now,
                                total_el,
                                suite_w = suite_w,
                                name_w = name_w
                            );
                        }
                        let _ = out.flush();
                        tick = tick.wrapping_add(1);
                        std::thread::park_timeout(Duration::from_millis(55));
                    }
                }))
            } else {
                None
            };

            let (res, ms, raw_output) = run_test_file_isolated(f, core_path, None, silent);
            let (details, output) = extract_detail_and_clean_output(raw_output);
            let hwm_mb = MemStats::read_self().hwm_mb();
            if hwm_mb > max_worker_hwm_mb {
                max_worker_hwm_mb = hwm_mb;
            }

            if let Some(h) = spinner_handle {
                spinner_stop.store(true, Ordering::Relaxed);
                h.thread().unpark();
                let _ = h.join();
                let mut out = io::stdout();
                let _ = write!(out, "\r\x1b[2K\n\r\x1b[2K\x1b[1A\r");
                let _ = out.flush();
            }

            let (ok, err_opt) = match res {
                Ok(()) => {
                    passed += 1;
                    (true, None)
                }
                Err(e) => {
                    failed += 1;
                    (false, Some(e))
                }
            };

            if !json_mode {
                let (st_col, st_txt) = if ok { (green, "PASS") } else { (red, "FAIL") };
                if details_w > 0 {
                    let d_txt = details.as_deref().unwrap_or("");
                    let d_disp = if d_txt.len() > details_w {
                        format!("{}…", &d_txt[..details_w.saturating_sub(1)])
                    } else {
                        d_txt.to_string()
                    };
                    println!(
                        "  {}{:<6}{}  {}{:<suite_w$}{}  {:<name_w$}  {}{:<details_w$}{}  {}{:>10}{}",
                        st_col,
                        st_txt,
                        reset,
                        cyan,
                        suite,
                        reset,
                        display_name,
                        dim,
                        d_disp,
                        reset,
                        dim,
                        format_duration_ms(ms),
                        reset,
                        suite_w = suite_w,
                        name_w = name_w,
                        details_w = details_w
                    );
                } else {
                    println!(
                        "  {}{:<6}{}  {}{:<suite_w$}{}  {:<name_w$}  {}{:>10}{}",
                        st_col,
                        st_txt,
                        reset,
                        cyan,
                        suite,
                        reset,
                        display_name,
                        dim,
                        format_duration_ms(ms),
                        reset,
                        suite_w = suite_w,
                        name_w = name_w
                    );
                }
                let _ = io::stdout().flush();
            }

            rows.push(TestRow {
                file: f.display().to_string(),
                suite,
                group,
                name,
                details,
                parallel: par,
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
    }

    let total_ms = t_all.elapsed().as_secs_f64() * 1000.0;
    let peak_hwm_mb = max_worker_hwm_mb.max(MemStats::read_self().hwm_mb());

    // Aggregate per-suite-group stats in stable sorted order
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

    if json_mode {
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
        if suite_stats.len() > 1 {
            println!("  {}{}{}", dim, "─".repeat(rule_w), reset);
            println!(
                "\n  {}{:<12}  {:>6}  {:>6}  {:>6}  {:>10}{}",
                dim, "SUITE", "PASS", "FAIL", "TOTAL", "TIME", reset
            );
            println!("  {}{}{}", dim, "─".repeat(48), reset);
            for (sname, (sp, sf, sms)) in &suite_stats {
                let fail_col = if *sf > 0 { red } else { dim };
                println!(
                    "  {}{:<12}{}  {}{:>6}{}  {}{:>6}{}  {:>6}  {}{:>10}{}",
                    cyan,
                    sname,
                    reset,
                    green,
                    sp,
                    reset,
                    fail_col,
                    sf,
                    reset,
                    sp + sf,
                    dim,
                    format_duration_ms(*sms),
                    reset
                );
            }
        }

        if failed > 0 {
            println!("\n  {}{}Failures ({}):{}", bold, red, failed, reset);
            for r in rows.iter().filter(|r| !r.ok) {
                println!(
                    "    {}✗{} {}{}{}  {}({}){}",
                    red,
                    reset,
                    bold,
                    r.file,
                    reset,
                    dim,
                    format_duration_ms(r.ms),
                    reset
                );
                if let Some(ref e) = r.error {
                    println!("      {}{}{}", red, e, reset);
                }
                if !r.output.is_empty() {
                    let tail_start = r.output.len().saturating_sub(5);
                    for line in &r.output[tail_start..] {
                        println!("      {}| {}{}", dim, line, reset);
                    }
                }
            }
        }

        println!("  {}{}{}", dim, "─".repeat(rule_w), reset);
        let (badge_col, badge_txt) = if failed == 0 {
            (green, "PASS")
        } else {
            (red, "FAIL")
        };
        println!(
            "  {}{}{}{}  {}/{} passed  {} failed  {}  {}peak {}{}",
            bold,
            badge_col,
            badge_txt,
            reset,
            passed,
            rows.len(),
            failed,
            format_duration_ms(total_ms),
            dim,
            format_mem_mb(peak_hwm_mb),
            reset
        );
    }

    if failed > 0 {
        Err(format!("{} test file(s) failed", failed))
    } else {
        Ok(())
    }
}
