//! Track 1: Native-Fast Enchant Developer CLI Tools (`check`, `lint`, `ask`, `search`, `similar`, `clones`, `doc`).
//!
//! Replaces 150+ MB cold BEAM startups and multi-minute `bl search` runs with
//! sub-second native static analysis, call-graph queries, N+1 detection, and
//! Tri-Signal ANF code similarity at < 25 MB peak RSS.

use crate::anf::{AnfArena, AnfNode, Compiler, NodeId};
use crate::facts::FactTable;
use crate::literate::{is_source_file, load_source_bytes};
use crate::mem::MemStats;
use crate::reader::{LineIndex, Reader, ReaderArena};
use crate::semantic::SearchFilter;
use std::collections::{HashMap, HashSet, VecDeque};
use std::fs;
use std::path::{Path, PathBuf};
use std::time::Instant;

pub fn collect_target_files(paths: &[String]) -> Vec<PathBuf> {
    let mut out = Vec::new();
    for raw in paths {
        let p = Path::new(raw);
        if p.is_file() {
            if is_source_file(p) {
                out.push(p.to_path_buf());
            }
        } else if p.is_dir() {
            walk_sources(p, &mut out);
        }
    }
    out.sort();
    out.dedup();
    out
}

fn walk_sources(dir: &Path, out: &mut Vec<PathBuf>) {
    if let Ok(rd) = fs::read_dir(dir) {
        let mut entries: Vec<_> = rd.flatten().map(|e| e.path()).collect();
        entries.sort();
        for p in entries {
            if p.is_dir() {
                if let Some(nm) = p.file_name().and_then(|s| s.to_str()) {
                    if nm == "seed" || nm == "target" || nm.starts_with('.') {
                        continue;
                    }
                }
                walk_sources(&p, out);
            } else if is_source_file(&p) {
                let s = p.to_str().unwrap_or("");
                if s.ends_with(".ec")
                    || s.ends_with(".ec.org")
                    || s.ends_with(".bl")
                    || s.ends_with(".bl.org")
                {
                    out.push(p);
                }
            }
        }
    }
}

// ============================================================================
// `enchant-native check <paths...>`
// ============================================================================

use crate::cli::json_escape as json_esc;

pub fn cmd_check(args: &[String]) -> Result<(), String> {
    let mut json_mode = false;
    let mut paths: Vec<String> = Vec::new();
    for a in args {
        if a == "--json" {
            json_mode = true;
        } else {
            paths.push(a.clone());
        }
    }
    let t0 = Instant::now();
    let files = collect_target_files(&paths);
    let mut r_arena = ReaderArena::new();
    let mut a_arena = AnfArena::new();
    let mut ok_files = 0usize;
    let mut total_defs = 0usize;
    let mut total_nodes = 0usize;
    let mut diags: Vec<String> = Vec::new();

    for path in &files {
        let src = match load_source_bytes(path) {
            Ok(b) => b,
            Err(e) => {
                diags.push(format!("{}: read error: {}", path.display(), e));
                continue;
            }
        };
        r_arena.reset();
        a_arena.reset();
        let forms = match Reader::read_all(&src, &mut r_arena) {
            Ok(f) => f,
            Err(e) => {
                let li = LineIndex::build(&src);
                let (ln, col) = li.line_col(e.offset);
                diags.push(format!("{}:{}:{}: syntax: {}", path.display(), ln, col, e.msg));
                continue;
            }
        };
        let unit = Compiler::compile_unit(&src, &r_arena, &forms, &mut a_arena);
        let _facts = FactTable::analyze_and_optimize(&mut a_arena, &unit.defs);
        ok_files += 1;
        total_defs += unit.defs.len();
        total_nodes += unit.nodes_emitted;
    }

    let ms = t0.elapsed().as_secs_f64() * 1000.0;
    let mem = MemStats::read_self();
    if json_mode {
        let dj: Vec<String> = diags.iter().map(|d| format!("\"{}\"", json_esc(d))).collect();
        println!(
            "{{\"ok\":{},\"files_ok\":{},\"files_total\":{},\"defs\":{},\"anf_nodes\":{},\"errors\":[{}],\"elapsed_ms\":{:.2},\"vm_hwm_mb\":{:.2}}}",
            diags.is_empty(),
            ok_files,
            files.len(),
            total_defs,
            total_nodes,
            dj.join(","),
            ms,
            mem.hwm_mb()
        );
    } else {
        println!(
            "[ec check] {}/{} files OK | {} defs | {} ANF nodes | {} errors | {:.1} ms | VmHWM={:.2} MB",
            ok_files,
            files.len(),
            total_defs,
            total_nodes,
            diags.len(),
            ms,
            mem.hwm_mb()
        );
        for d in diags.iter().take(20) {
            println!("  ERROR: {}", d);
        }
    }
    if !diags.is_empty() {
        return Err(format!("{} file(s) failed check", diags.len()));
    }
    Ok(())
}

// ============================================================================
// `enchant-native lint <paths...>` (including datalog/n+1-read!)
// ============================================================================

#[derive(Debug)]
struct LintFinding {
    rule: &'static str,
    file: String,
    line: u32,
    fn_name: String,
    detail: String,
}

pub fn cmd_lint(args: &[String]) -> Result<(), String> {
    let mut json_mode = false;
    let mut paths: Vec<String> = Vec::new();
    for a in args {
        if a == "--json" {
            json_mode = true;
        } else {
            paths.push(a.clone());
        }
    }
    let t0 = Instant::now();
    let files = collect_target_files(&paths);
    let mut r_arena = ReaderArena::new();
    let mut a_arena = AnfArena::new();
    let mut findings = Vec::new();

    for path in &files {
        let Ok(src) = load_source_bytes(path) else {
            continue;
        };
        r_arena.reset();
        a_arena.reset();
        let Ok(forms) = Reader::read_all(&src, &mut r_arena) else {
            continue;
        };
        let unit = Compiler::compile_unit(&src, &r_arena, &forms, &mut a_arena);
        let li = LineIndex::build(&src);
        let file_s = path.display().to_string();

        for &def_id in &unit.defs {
            if let AnfNode::Def { name, init, .. } = a_arena.node(def_id) {
                let fname = format!("{}/{}", unit.ns, a_arena.sym_str(name));
                if let AnfNode::Fn(fi) = a_arena.node(init) {
                    let body = a_arena.fns[fi as usize].body;
                    scan_lint_nplus1(&a_arena, body, 0, &li, &file_s, &fname, &mut findings);
                }
            }
        }
    }

    let ms = t0.elapsed().as_secs_f64() * 1000.0;
    let mem = MemStats::read_self();
    if json_mode {
        let fj: Vec<String> = findings
            .iter()
            .map(|f| {
                format!(
                    "{{\"rule\":\"{}\",\"file\":\"{}\",\"line\":{},\"fn\":\"{}\",\"detail\":\"{}\"}}",
                    json_esc(f.rule),
                    json_esc(&f.file),
                    f.line,
                    json_esc(&f.fn_name),
                    json_esc(&f.detail)
                )
            })
            .collect();
        println!(
            "{{\"ok\":true,\"files_scanned\":{},\"finding_count\":{},\"findings\":[{}],\"elapsed_ms\":{:.2},\"vm_hwm_mb\":{:.2}}}",
            files.len(),
            findings.len(),
            fj.join(","),
            ms,
            mem.hwm_mb()
        );
    } else {
        println!(
            "[ec lint] scanned {} files in {:.1} ms | {} findings | VmHWM={:.2} MB",
            files.len(),
            ms,
            findings.len(),
            mem.hwm_mb()
        );
        for f in findings.iter().take(15) {
            println!(
                "  [{}] {}:{} ({}) — {}",
                f.rule, f.file, f.line, f.fn_name, f.detail
            );
        }
        if findings.len() > 15 {
            println!("  ... and {} more findings", findings.len() - 15);
        }
    }
    Ok(())
}

fn scan_lint_nplus1(
    arena: &AnfArena,
    id: NodeId,
    loop_depth: u8,
    li: &LineIndex,
    file: &str,
    fname: &str,
    out: &mut Vec<LintFinding>,
) {
    match arena.node(id) {
        AnfNode::Loop {
            binds_start,
            binds_len,
            body,
        } => {
            for b in arena.loop_bind_slice(binds_start, binds_len).to_vec() {
                scan_lint_nplus1(arena, b.init, loop_depth, li, file, fname, out);
            }
            scan_lint_nplus1(arena, body, loop_depth.saturating_add(1), li, file, fname, out);
        }
        AnfNode::Remote {
            mod_sym,
            fun_sym,
            args_start,
            args_len,
        } => {
            let m = arena.sym_str(mod_sym);
            let f = arena.sym_str(fun_sym);
            let is_datom_read = (m.starts_with("datom") || m.starts_with("d"))
                && matches!(f, "q" | "pull" | "entity" | "datoms" | "index-range");
            if loop_depth >= 1 && is_datom_read {
                let (ln, _) = li.line_col(arena.span(id).start);
                out.push(LintFinding {
                    rule: "datalog/n+1-read",
                    file: file.to_string(),
                    line: ln,
                    fn_name: fname.to_string(),
                    detail: format!("`{}/{}` inside loop depth {}", m, f, loop_depth),
                });
            }
            let next_d = if matches!(f, "map" | "reduce" | "filter" | "each" | "flat_map" | "foldl") {
                loop_depth.saturating_add(1)
            } else {
                loop_depth
            };
            for a in arena.child_slice(args_start, args_len).to_vec() {
                scan_lint_nplus1(arena, a, next_d, li, file, fname, out);
            }
        }
        AnfNode::Call {
            callee,
            args_start,
            args_len,
        } => {
            let mut next_d = loop_depth;
            if let AnfNode::Global { name, .. } = arena.node(callee) {
                let n = arena.sym_str(name);
                if loop_depth > 0 && matches!(n, "atom" | "gensym" | "volatile!") {
                    let (line, _) = li.line_col(arena.span(id).start);
                    out.push(LintFinding {
                        rule: if n == "gensym" { "memory/loop-gensym" } else { "memory/loop-cell" },
                        file: file.to_string(),
                        line,
                        fn_name: fname.to_string(),
                        detail: format!("Check lifetime of `{n}` in repeated code with ec mem --probe"),
                    });
                }
                if matches!(n, "map" | "mapv" | "filter" | "reduce" | "doseq" | "for" | "mapcat") {
                    next_d = loop_depth.saturating_add(1);
                }
            }
            for a in arena.child_slice(args_start, args_len).to_vec() {
                scan_lint_nplus1(arena, a, next_d, li, file, fname, out);
            }
        }
        AnfNode::Let { init, body, .. } => {
            scan_lint_nplus1(arena, init, loop_depth, li, file, fname, out);
            scan_lint_nplus1(arena, body, loop_depth, li, file, fname, out);
        }
        AnfNode::If { test, then_br, else_br } => {
            scan_lint_nplus1(arena, test, loop_depth, li, file, fname, out);
            scan_lint_nplus1(arena, then_br, loop_depth, li, file, fname, out);
            scan_lint_nplus1(arena, else_br, loop_depth, li, file, fname, out);
        }
        AnfNode::Do { stmts_start, stmts_len } => {
            for s in arena.child_slice(stmts_start, stmts_len).to_vec() {
                scan_lint_nplus1(arena, s, loop_depth, li, file, fname, out);
            }
        }
        AnfNode::Fn(fi) => {
            scan_lint_nplus1(arena, arena.fns[fi as usize].body, loop_depth, li, file, fname, out);
        }
        _ => {}
    }
}

// ============================================================================
// `enchant-native ask <question> [target] <paths...>`
// ============================================================================

pub fn cmd_ask(
    question: &str,
    target: Option<&str>,
    paths: &[String],
    repo_root: &Path,
    explicit_idx: Option<&Path>,
    json_mode: bool,
) -> Result<(), String> {
    let (idx, _st) = crate::ecidx::build_or_load_for_tool(explicit_idx, paths, repo_root)?;
    let q0 = Instant::now();

    // Build reverse & forward adjacency maps from indexed callees
    let mut rev: HashMap<String, Vec<usize>> = HashMap::new();
    let mut fwd: HashMap<String, Vec<String>> = HashMap::new();
    for rec in &idx.records {
        fwd.insert(rec.qname.clone(), rec.callees.clone());
        for c in &rec.callees {
            rev.entry(c.clone()).or_default().push(rec.id);
            if let Some((_, short)) = c.split_once('/') {
                rev.entry(short.to_string()).or_default().push(rec.id);
            }
        }
    }

    match question {
        "callers" => {
            let tgt = target.ok_or("ask callers requires <target>")?;
            let mut seen = HashSet::new();
            let mut hits = Vec::new();
            if let Some(list) = rev.get(tgt) {
                for &id in list {
                    if seen.insert(id) {
                        hits.push(&idx.records[id]);
                    }
                }
            }
            let q_ms = q0.elapsed().as_secs_f64() * 1000.0;
            if json_mode {
                let items: Vec<String> = hits
                    .iter()
                    .map(|r| {
                        format!(
                            "{{\"qname\":\"{}\",\"file\":\"{}\",\"line\":{}}}",
                            json_esc(&r.qname),
                            json_esc(&r.file),
                            r.line
                        )
                    })
                    .collect();
                println!(
                    "{{\"ok\":true,\"kind\":\"callers\",\"target\":\"{}\",\"count\":{},\"index_ms\":{:.2},\"query_ms\":{:.2},\"results\":[{}]}}",
                    json_esc(tgt),
                    hits.len(),
                    idx.index_ms,
                    q_ms,
                    items.join(",")
                );
            } else {
                println!(
                    "[ec ask callers {}] {} direct callers (index {:.1} ms | query {:.2} ms | {} fns)",
                    tgt,
                    hits.len(),
                    idx.index_ms,
                    q_ms,
                    idx.records.len()
                );
                for r in hits.iter().take(20) {
                    println!("  {:<42} {}:{}", r.qname, r.file, r.line);
                }
            }
        }
        "impact" => {
            let tgt = target.ok_or("ask impact requires <target>")?;
            let mut visited: HashSet<String> = HashSet::new();
            let mut q = VecDeque::new();
            q.push_back(tgt.to_string());
            let mut impacted = Vec::new();
            while let Some(cur) = q.pop_front() {
                if let Some(callers) = rev.get(&cur) {
                    for &cid in callers {
                        let rec = &idx.records[cid];
                        if visited.insert(rec.qname.clone()) {
                            impacted.push(rec);
                            q.push_back(rec.qname.clone());
                        }
                    }
                }
            }
            let q_ms = q0.elapsed().as_secs_f64() * 1000.0;
            if json_mode {
                let items: Vec<String> = impacted
                    .iter()
                    .map(|r| {
                        format!(
                            "{{\"qname\":\"{}\",\"file\":\"{}\",\"line\":{}}}",
                            json_esc(&r.qname),
                            json_esc(&r.file),
                            r.line
                        )
                    })
                    .collect();
                println!(
                    "{{\"ok\":true,\"kind\":\"impact\",\"target\":\"{}\",\"count\":{},\"index_ms\":{:.2},\"query_ms\":{:.2},\"results\":[{}]}}",
                    json_esc(tgt),
                    impacted.len(),
                    idx.index_ms,
                    q_ms,
                    items.join(",")
                );
            } else {
                println!(
                    "[ec ask impact {}] {} transitively impacted fns (index {:.1} ms | query {:.2} ms)",
                    tgt,
                    impacted.len(),
                    idx.index_ms,
                    q_ms
                );
                for r in impacted.iter().take(20) {
                    println!("  {:<42} {}:{}", r.qname, r.file, r.line);
                }
            }
        }
        "reachable" => {
            let tgt = target.ok_or("ask reachable requires <target>")?;
            let start = idx
                .records
                .iter()
                .find(|r| r.qname == tgt || r.name == tgt)
                .map(|r| r.qname.clone())
                .ok_or_else(|| format!("target '{}' not found", tgt))?;
            let mut seen = HashSet::new();
            let mut q = VecDeque::new();
            q.push_back(start.clone());
            let mut out = Vec::new();
            while let Some(cur) = q.pop_front() {
                if let Some(cs) = fwd.get(&cur) {
                    for c in cs {
                        if seen.insert(c.clone()) {
                            out.push(c.clone());
                            q.push_back(c.clone());
                        }
                    }
                }
            }
            let q_ms = q0.elapsed().as_secs_f64() * 1000.0;
            if json_mode {
                let items: Vec<String> = out.iter().map(|c| format!("\"{}\"", json_esc(c))).collect();
                println!(
                    "{{\"ok\":true,\"kind\":\"reachable\",\"target\":\"{}\",\"count\":{},\"index_ms\":{:.2},\"query_ms\":{:.2},\"results\":[{}]}}",
                    json_esc(&start),
                    out.len(),
                    idx.index_ms,
                    q_ms,
                    items.join(",")
                );
            } else {
                println!(
                    "[ec ask reachable {}] {} reachable callees (index {:.1} ms | query {:.2} ms)",
                    start,
                    out.len(),
                    idx.index_ms,
                    q_ms
                );
                for c in out.iter().take(25) {
                    println!("  {}", c);
                }
            }
        }
        "symbols" => {
            if json_mode {
                let items: Vec<String> = idx
                    .records
                    .iter()
                    .map(|r| {
                        format!(
                            "{{\"qname\":\"{}\",\"arity\":{},\"private\":{},\"pure\":{},\"nodes\":{},\"file\":\"{}\",\"line\":{}}}",
                            json_esc(&r.qname),
                            r.arity,
                            r.is_private,
                            r.pure,
                            r.node_count,
                            json_esc(&r.file),
                            r.line
                        )
                    })
                    .collect();
                println!(
                    "{{\"ok\":true,\"kind\":\"symbols\",\"count\":{},\"files\":{},\"index_ms\":{:.2},\"results\":[{}]}}",
                    idx.records.len(),
                    idx.files_indexed,
                    idx.index_ms,
                    items.join(",")
                );
            } else {
                println!(
                    "[ec ask symbols] {} definitions across {} files (index {:.1} ms)",
                    idx.records.len(),
                    idx.files_indexed,
                    idx.index_ms
                );
                for r in idx.records.iter().take(30) {
                    println!(
                        "  {:<36} /{:<2} {:<7} pure={:<5} nodes={:<4} {}:{}",
                        r.qname,
                        r.arity,
                        if r.is_private { "priv" } else { "pub" },
                        r.pure,
                        r.node_count,
                        r.file,
                        r.line
                    );
                }
            }
        }
        "dead-code" => {
            let dead: Vec<_> = idx
                .records
                .iter()
                .filter(|r| r.is_private && !rev.contains_key(&r.qname) && !rev.contains_key(&r.name))
                .collect();
            let q_ms = q0.elapsed().as_secs_f64() * 1000.0;
            if json_mode {
                let items: Vec<String> = dead
                    .iter()
                    .map(|r| {
                        format!(
                            "{{\"qname\":\"{}\",\"file\":\"{}\",\"line\":{}}}",
                            json_esc(&r.qname),
                            json_esc(&r.file),
                            r.line
                        )
                    })
                    .collect();
                println!(
                    "{{\"ok\":true,\"kind\":\"dead-code\",\"count\":{},\"index_ms\":{:.2},\"query_ms\":{:.2},\"results\":[{}]}}",
                    dead.len(),
                    idx.index_ms,
                    q_ms,
                    items.join(",")
                );
            } else {
                println!(
                    "[ec ask dead-code] {} unreferenced private defs (index {:.1} ms | query {:.2} ms)",
                    dead.len(),
                    idx.index_ms,
                    q_ms
                );
                for r in dead.iter().take(20) {
                    println!("  {:<42} {}:{}", r.qname, r.file, r.line);
                }
            }
        }
        other => {
            return Err(format!(
                "unknown ask question '{}' (supported: callers, impact, reachable, symbols, dead-code)",
                other
            ));
        }
    }
    Ok(())
}

// ============================================================================
// `ec search` / `similar` / `clones`
// ============================================================================

pub fn cmd_search(
    query: &str,
    paths: &[String],
    repo_root: &Path,
    pure_only: bool,
    include_private: bool,
    ns_prefix: Option<&str>,
    top_k: usize,
    explicit_idx: Option<&Path>,
    json_mode: bool,
) -> Result<(), String> {
    let (idx, _st) = crate::ecidx::build_or_load_for_tool(explicit_idx, paths, repo_root)?;
    let q0 = Instant::now();
    let hits = idx.search_query(
        query,
        &SearchFilter {
            ns_prefix: ns_prefix.map(|s| s.to_string()),
            pure_only,
            include_private,
            arity: None,
            top_k,
        },
    );
    let q_ms = q0.elapsed().as_secs_f64() * 1000.0;
    let mem = MemStats::read_self();
    let model = if idx.model_active {
        "mmap-safetensors"
    } else {
        "subword-256d+bm25+rrf"
    };
    let top_score = hits.first().map(|h| h.score).unwrap_or(0.0);
    let low_conf = hits.is_empty() || top_score < 0.35;
    if json_mode {
        let items: Vec<String> = hits
            .iter()
            .map(|h| {
                let first_doc = h.docstring.lines().next().unwrap_or("").trim();
                format!(
                    "{{\"qname\":\"{}\",\"kind\":\"{}\",\"visibility\":\"{}\",\"arity\":{},\"doc\":\"{}\",\"score\":{:.4},\"sem\":{:.4},\"bm25\":{:.4},\"pure\":{},\"file\":\"{}\",\"line\":{}}}",
                    json_esc(&h.qname),
                    if h.is_module { "module" } else { "fn" },
                    h.visibility,
                    h.arity,
                    json_esc(first_doc),
                    h.score,
                    h.sem_score,
                    h.bm25_score,
                    h.pure,
                    json_esc(&h.file),
                    h.line
                )
            })
            .collect();
        let hint = if low_conf {
            ",\"low_confidence\":true,\"hint\":\"Try `ec ask modules` to browse top-level packages or `ec ask --all` to include private/internal defs.\""
        } else {
            ""
        };
        println!(
            "{{\"ok\":true,\"query\":\"{}\",\"fns\":{},\"files\":{},\"model\":\"{}\",\"index_ms\":{:.2},\"query_ms\":{:.2},\"vm_hwm_mb\":{:.2}{},\"hits\":[{}]}}",
            json_esc(query),
            idx.records.len(),
            idx.files_indexed,
            model,
            idx.index_ms,
            q_ms,
            mem.hwm_mb(),
            hint,
            items.join(",")
        );
    } else {
        println!(
            "[ec ask \"{}\"] {} fns in {} files | model2vec={} | index={:.1} ms | query={:.2} ms | VmHWM={:.2} MB",
            query,
            idx.records.len(),
            idx.files_indexed,
            model,
            idx.index_ms,
            q_ms,
            mem.hwm_mb()
        );
        for h in &hits {
            let tag = if h.is_module { "ns" } else { h.visibility };
            let first_doc = h.docstring.lines().next().unwrap_or("").trim();
            if first_doc.is_empty() {
                println!(
                    "  {:.3}  {:<40} [{:<7}] (sem={:.2} bm25={:.2}) {}:{}",
                    h.score, h.qname, tag, h.sem_score, h.bm25_score, h.file, h.line
                );
            } else {
                println!(
                    "  {:.3}  {:<40} [{:<7}] {}:{} — {}",
                    h.score, h.qname, tag, h.file, h.line, first_doc
                );
            }
        }
        if low_conf {
            println!("  (low confidence — try `ec ask modules` to browse packages or pass `--all`)");
        }
    }
    Ok(())
}

pub fn cmd_similar(
    target: &str,
    paths: &[String],
    repo_root: &Path,
    top_k: usize,
    explicit_idx: Option<&Path>,
    json_mode: bool,
) -> Result<(), String> {
    let (idx, _st) = crate::ecidx::build_or_load_for_tool(explicit_idx, paths, repo_root)?;
    let q0 = Instant::now();
    let hits = idx.search_similar(
        target,
        &SearchFilter {
            ns_prefix: None,
            pure_only: false,
            include_private: true,
            arity: None,
            top_k,
        },
    )?;
    let q_ms = q0.elapsed().as_secs_f64() * 1000.0;
    let mem = MemStats::read_self();
    if json_mode {
        let items: Vec<String> = hits
            .iter()
            .map(|h| {
                format!(
                    "{{\"qname\":\"{}\",\"score\":{:.4},\"anf_struct\":{:.4},\"sem\":{:.4},\"bm25\":{:.4},\"file\":\"{}\",\"line\":{}}}",
                    json_esc(&h.qname),
                    h.score,
                    h.struct_score,
                    h.sem_score,
                    h.bm25_score,
                    json_esc(&h.file),
                    h.line
                )
            })
            .collect();
        println!(
            "{{\"ok\":true,\"target\":\"{}\",\"fns\":{},\"files\":{},\"index_ms\":{:.2},\"query_ms\":{:.2},\"vm_hwm_mb\":{:.2},\"hits\":[{}]}}",
            json_esc(target),
            idx.records.len(),
            idx.files_indexed,
            idx.index_ms,
            q_ms,
            mem.hwm_mb(),
            items.join(",")
        );
    } else {
        println!(
            "[ec similar {}] {} fns in {} files | index={:.1} ms | query={:.2} ms | VmHWM={:.2} MB",
            target,
            idx.records.len(),
            idx.files_indexed,
            idx.index_ms,
            q_ms,
            mem.hwm_mb()
        );
        for h in &hits {
            println!(
                "  {:.3}  {:<40} (anf_struct={:.2} sem={:.2} bm25={:.2}) {}:{}",
                h.score, h.qname, h.struct_score, h.sem_score, h.bm25_score, h.file, h.line
            );
        }
    }
    Ok(())
}

pub fn cmd_clones(
    paths: &[String],
    repo_root: &Path,
    top_k: usize,
    explicit_idx: Option<&Path>,
    json_mode: bool,
) -> Result<(), String> {
    let (idx, _st) = crate::ecidx::build_or_load_for_tool(explicit_idx, paths, repo_root)?;
    let q0 = Instant::now();
    let pairs = idx.find_structural_clones(20, top_k);
    let q_ms = q0.elapsed().as_secs_f64() * 1000.0;
    if json_mode {
        let items: Vec<String> = pairs
            .iter()
            .map(|(a, b, sc, sem)| {
                format!(
                    "{{\"a\":\"{}\",\"b\":\"{}\",\"anf_struct\":{:.4},\"sem\":{:.4}}}",
                    json_esc(a),
                    json_esc(b),
                    sc,
                    sem
                )
            })
            .collect();
        println!(
            "{{\"ok\":true,\"count\":{},\"fns\":{},\"index_ms\":{:.2},\"scan_ms\":{:.2},\"pairs\":[{}]}}",
            pairs.len(),
            idx.records.len(),
            idx.index_ms,
            q_ms,
            items.join(",")
        );
    } else {
        println!(
            "[ec clones] {} algorithmic cross-ns clone pairs across {} fns | index={:.1} ms | scan={:.2} ms",
            pairs.len(),
            idx.records.len(),
            idx.index_ms,
            q_ms
        );
        for (a, b, sc, sem) in &pairs {
            println!("  anf_struct={:.3} sem={:.2}  {}  <-->  {}", sc, sem, a, b);
        }
    }
    Ok(())
}
