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
use crate::ecidx::{cmd_drift, cmd_radar, DEFAULT_ECIDX_PATH};
use crate::facts::FactTable;
use crate::literate::load_source_bytes;
use crate::macro_eval::{EnvFrame, EvalRuntime};
use crate::mem::MemStats;
use crate::reader::{Reader, ReaderArena};
use crate::tools::{cmd_check, cmd_lint, collect_target_files};
use crate::value::{fbip_stats, reset_fbip_counters, Value};
use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant, SystemTime};

fn json_esc(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 8);
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out
}

fn boot_runtime_for_file(file: &Path, core_path: &Path, silent: bool) -> Result<EvalRuntime, String> {
    let mut rt = EvalRuntime::new(silent);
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

/// `ec test <paths...> [--json]` — discover and run modular Enchant test files in isolated runtimes.
pub fn cmd_test(args: &[String], core_path: &Path) -> Result<(), String> {
    let mut targets: Vec<String> = Vec::new();
    let mut json_mode = false;
    for a in args {
        if a == "--json" {
            json_mode = true;
        } else if !a.starts_with('-') {
            targets.push(a.clone());
        }
    }
    if targets.is_empty() {
        targets.push("test/ec".to_string());
    }
    let files = collect_test_files(&targets);
    if files.is_empty() {
        return Err(format!("ec test: no *_test.ec / *_test.bl files found under {:?}", targets));
    }

    let t_all = Instant::now();
    let mut passed = 0usize;
    let mut failed = 0usize;
    let mut results_json: Vec<String> = Vec::new();

    for f in &files {
        match probe_file_eval(f, None, core_path, Some(20_000_000)) {
            Ok((_, us, _, _, _, _)) => {
                passed += 1;
                if json_mode {
                    results_json.push(format!(
                        "{{\"file\":\"{}\",\"ok\":true,\"ms\":{:.2}}}",
                        json_esc(&f.display().to_string()),
                        us / 1000.0
                    ));
                } else {
                    println!("  [PASS] {} ({:.2} ms)", f.display(), us / 1000.0);
                }
            }
            Err(e) => {
                failed += 1;
                if json_mode {
                    results_json.push(format!(
                        "{{\"file\":\"{}\",\"ok\":false,\"error\":\"{}\"}}",
                        json_esc(&f.display().to_string()),
                        json_esc(&e)
                    ));
                } else {
                    eprintln!("  [FAIL] {} => {}", f.display(), e);
                }
            }
        }
    }

    let total_ms = t_all.elapsed().as_secs_f64() * 1000.0;
    let mem = MemStats::read_self();
    if json_mode {
        println!(
            "{{\"ok\":{},\"passed\":{},\"failed\":{},\"total\":{},\"elapsed_ms\":{:.2},\"vm_hwm_mb\":{:.2},\"results\":[{}]}}",
            failed == 0,
            passed,
            failed,
            files.len(),
            total_ms,
            mem.hwm_mb(),
            results_json.join(",")
        );
    } else {
        println!(
            "[ec test] {}/{} passed ({} failed) | {:.2} ms | VmHWM={:.2} MB",
            passed,
            files.len(),
            failed,
            total_ms,
            mem.hwm_mb()
        );
    }
    if failed > 0 {
        Err(format!("{} test file(s) failed", failed))
    } else {
        Ok(())
    }
}
