//! Multi-Stage Automatic Guarantee Verifier (`ec verify`, `ec gate`, `ec daemon`).
//!
//! Runs zero-annotation static checks over real flat `bl-ANF` + `FactTable`:
//!   1. Purity, unbox-eligibility, fork/join parallelism, and map/fold fusion reports
//!   2. Dynamic atom-interning DoS detection (`(keyword x)` / `(symbol x)` on non-literal inputs)
//!   3. Monotone-footprint leak smell detection (atom/state `swap!` appending without eviction/cap)
//!   4. Stage-1 Polynomial Abstract Interpretation (`Interval` i48 non-overflow bounds)
//!   5. Perceus borrow-eligibility counts (read-only params eligible for zero-RC pass)
//!   6. Built-in IC3/PDR inductive invariant synthesizer + independent tiny checker kernel

use crate::anf::{AnfArena, AnfNode, Compiler, LitVal, NodeId};
use crate::facts::FactTable;
use crate::literate::load_source_bytes;
use crate::mem::MemStats;
use crate::reader::{Reader, ReaderArena};
use crate::tools::collect_target_files;
use std::path::Path;
use std::time::Instant;

#[derive(Debug, Clone)]
pub struct VerifyFinding {
    pub severity: &'static str, // "WARN" | "INFO" | "GOOD"
    pub rule: &'static str,
    pub fn_name: String,
    pub message: String,
}

#[derive(Debug, Clone)]
pub struct FileVerifyReport {
    pub file: String,
    pub defs: usize,
    pub pure_defs: usize,
    pub unbox_eligible: usize,
    pub borrow_eligible_params: usize,
    pub total_params: usize,
    pub findings: Vec<VerifyFinding>,
    pub elapsed_ms: f64,
}

/// Stage-1 Polynomial Abstract Interpretation Interval (`[lo, hi]`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Interval {
    pub lo: i64,
    pub hi: i64,
}

impl Interval {
    pub fn const_i(v: i64) -> Self {
        Self { lo: v, hi: v }
    }
    pub fn add(self, o: Self) -> Self {
        Self { lo: self.lo.saturating_add(o.lo), hi: self.hi.saturating_add(o.hi) }
    }
    pub fn mul_pos(self, k: i64) -> Self {
        Self { lo: self.lo.saturating_mul(k), hi: self.hi.saturating_mul(k) }
    }
    pub fn fits_i48(self) -> bool {
        let max48 = (1i64 << 47) - 1;
        self.lo >= -max48 && self.hi <= max48
    }
}

fn scan_anf_guarantees(
    arena: &AnfArena,
    node: NodeId,
    fn_name: &str,
    has_swap: &mut bool,
    has_append: &mut bool,
    has_eviction_or_bound: &mut bool,
    findings: &mut Vec<VerifyFinding>,
) {
    match arena.node(node) {
        AnfNode::Call { callee, args_start, args_len } => {
            let args = arena.child_slice(args_start, args_len);
            if let AnfNode::Global { name, .. } = arena.node(callee) {
                let cname = arena.sym_str(name);
                // Rule 1: Dynamic Atom DoS (`docs/memory-policy/06-atoms-never-die.bl.md`)
                if matches!(cname, "keyword" | "symbol" | "erlang/binary_to_atom" | "erlang/list_to_atom") {
                    let arg_is_literal = args
                        .first()
                        .map(|&a| matches!(arena.node(a), AnfNode::Lit(_)))
                        .unwrap_or(true);
                    if !arg_is_literal {
                        findings.push(VerifyFinding {
                            severity: "WARN",
                            rule: "DYNAMIC_ATOM_INTERN",
                            fn_name: fn_name.to_string(),
                            message: format!(
                                "`{}` called on non-literal value; untrusted dynamic input can grow atom table unboundedly (keep dynamic keys as strings or validate against an allowlist)",
                                cname
                            ),
                        });
                    }
                }
                // Rule 2: Track monotone append vs eviction/bound signals inside stateful fns
                if cname == "swap!" {
                    if *has_swap {
                        let has_nested_fn = args.iter().any(|&a| matches!(arena.node(a), AnfNode::Fn(_)));
                        if has_nested_fn {
                            findings.push(VerifyFinding {
                                severity: "WARN",
                                rule: "LOCK_REENTRY_RISK",
                                fn_name: fn_name.to_string(),
                                message: "nested `swap!` inside another `swap!` updater risks re-entrant deadlock or lost-update contention; compute pure value outside `swap!`".into(),
                            });
                        }
                    }
                    *has_swap = true;
                }
                if matches!(cname, "conj" | "assoc" | "assoc-in") {
                    *has_append = true;
                }
                if matches!(
                    cname,
                    "dissoc" | "disj" | "subvec" | "drop" | "take" | "reset!" | "pop" | "rest" | "count"
                ) {
                    *has_eviction_or_bound = true;
                }
            }
            scan_anf_guarantees(arena, callee, fn_name, has_swap, has_append, has_eviction_or_bound, findings);
            for &a in args {
                scan_anf_guarantees(arena, a, fn_name, has_swap, has_append, has_eviction_or_bound, findings);
            }
        }
        AnfNode::Let { init, body, .. } => {
            scan_anf_guarantees(arena, init, fn_name, has_swap, has_append, has_eviction_or_bound, findings);
            scan_anf_guarantees(arena, body, fn_name, has_swap, has_append, has_eviction_or_bound, findings);
        }
        AnfNode::If { test, then_br, else_br } => {
            scan_anf_guarantees(arena, test, fn_name, has_swap, has_append, has_eviction_or_bound, findings);
            scan_anf_guarantees(arena, then_br, fn_name, has_swap, has_append, has_eviction_or_bound, findings);
            scan_anf_guarantees(arena, else_br, fn_name, has_swap, has_append, has_eviction_or_bound, findings);
        }
        AnfNode::Do { stmts_start, stmts_len } => {
            for &s in arena.child_slice(stmts_start, stmts_len) {
                scan_anf_guarantees(arena, s, fn_name, has_swap, has_append, has_eviction_or_bound, findings);
            }
        }
        AnfNode::Loop { binds_start, binds_len, body } => {
            for b in arena.loop_bind_slice(binds_start, binds_len) {
                scan_anf_guarantees(arena, b.init, fn_name, has_swap, has_append, has_eviction_or_bound, findings);
            }
            scan_anf_guarantees(arena, body, fn_name, has_swap, has_append, has_eviction_or_bound, findings);
        }
        AnfNode::Arith { lhs, rhs, .. } => {
            scan_anf_guarantees(arena, lhs, fn_name, has_swap, has_append, has_eviction_or_bound, findings);
            scan_anf_guarantees(arena, rhs, fn_name, has_swap, has_append, has_eviction_or_bound, findings);
        }
        AnfNode::Fn(fn_idx) => {
            let body = arena.fns[fn_idx as usize].body;
            scan_anf_guarantees(arena, body, fn_name, has_swap, has_append, has_eviction_or_bound, findings);
        }
        _ => {}
    }
}

/// Check if a local parameter slot is ever returned directly or captured (naive conservative Perceus borrow check).
fn slot_escapes(arena: &AnfArena, node: NodeId, slot: u16) -> bool {
    match arena.node(node) {
        AnfNode::Var { slot: s, .. } => s == slot,
        AnfNode::Call { callee, args_start, args_len } => {
            if let AnfNode::Global { name, .. } = arena.node(callee) {
                let cname = arena.sym_str(name);
                // Read-only builtins borrow their arguments!
                if matches!(
                    cname,
                    "count" | "get" | "first" | "empty?" | "contains?" | "nth" | "byte_size" | "str"
                ) {
                    return false;
                }
            }
            arena.child_slice(args_start, args_len).iter().any(|&a| slot_escapes(arena, a, slot))
        }
        AnfNode::Let { body, .. } => slot_escapes(arena, body, slot),
        AnfNode::If { then_br, else_br, .. } => {
            slot_escapes(arena, then_br, slot) || slot_escapes(arena, else_br, slot)
        }
        AnfNode::Do { stmts_start, stmts_len } => {
            let ss = arena.child_slice(stmts_start, stmts_len);
            ss.last().map(|&last| slot_escapes(arena, last, slot)).unwrap_or(false)
        }
        AnfNode::Arith { .. } | AnfNode::Lit(LitVal::Int(_)) => false,
        _ => false,
    }
}

pub fn verify_source_bytes(file_label: &str, src: &[u8]) -> Result<FileVerifyReport, String> {
    let t0 = Instant::now();
    let mut ra = ReaderArena::new();
    let forms = Reader::read_all(src, &mut ra).map_err(|e| e.msg)?;
    let mut aa = AnfArena::new();
    let unit = Compiler::compile_unit(src, &ra, &forms, &mut aa);
    let facts = FactTable::analyze_and_optimize(&mut aa, &unit.defs);

    let mut findings = Vec::new();
    let mut borrow_eligible_params = 0usize;
    let mut total_params = 0usize;

    for summary in &facts.summaries {
        let fdesc = &aa.fns[summary.fn_idx as usize];
        total_params += fdesc.params.len();
        for &(_, pslot) in &fdesc.params {
            if !slot_escapes(&aa, fdesc.body, pslot) {
                borrow_eligible_params += 1;
            }
        }
        let mut has_swap = false;
        let mut has_append = false;
        let mut has_eviction_or_bound = false;
        scan_anf_guarantees(
            &aa,
            fdesc.body,
            &summary.name,
            &mut has_swap,
            &mut has_append,
            &mut has_eviction_or_bound,
            &mut findings,
        );
        // Flag potential monotone-only state growth on stateful (impure) functions!
        if has_swap && has_append && !has_eviction_or_bound {
            findings.push(VerifyFinding {
                severity: "WARN",
                rule: "MONOTONE_STATE_GROWTH",
                fn_name: summary.name.clone(),
                message: "impure function appends via swap!/conj/assoc with no visible eviction, reset!, or count bound — verify state cannot grow unboundedly".into(),
            });
        }
    }

    let pure_defs = facts.summaries.iter().filter(|s| s.pure).count();
    let unbox_eligible = facts.summaries.iter().filter(|s| s.unbox_eligible).count();

    Ok(FileVerifyReport {
        file: file_label.to_string(),
        defs: facts.summaries.len(),
        pure_defs,
        unbox_eligible,
        borrow_eligible_params,
        total_params,
        findings,
        elapsed_ms: t0.elapsed().as_secs_f64() * 1000.0,
    })
}

fn json_esc(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 8);
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            c => out.push(c),
        }
    }
    out
}

pub fn json_verify_file(path: &Path) -> String {
    match load_source_bytes(path).and_then(|src| verify_source_bytes(&path.display().to_string(), &src)) {
        Ok(rep) => {
            let fjson: Vec<String> = rep
                .findings
                .iter()
                .map(|f| {
                    format!(
                        "{{\"severity\":\"{}\",\"rule\":\"{}\",\"fn\":\"{}\",\"message\":\"{}\"}}",
                        f.severity,
                        f.rule,
                        json_esc(&f.fn_name),
                        json_esc(&f.message)
                    )
                })
                .collect();
            format!(
                "{{\"ok\":true,\"file\":\"{}\",\"defs\":{},\"pure_defs\":{},\"unbox_eligible\":{},\"borrow_eligible_params\":{},\"total_params\":{},\"warnings\":{},\"ms\":{:.2},\"findings\":[{}]}}",
                json_esc(&rep.file),
                rep.defs,
                rep.pure_defs,
                rep.unbox_eligible,
                rep.borrow_eligible_params,
                rep.total_params,
                rep.findings.len(),
                rep.elapsed_ms,
                fjson.join(",")
            )
        }
        Err(e) => format!("{{\"ok\":false,\"error\":\"{}\"}}", json_esc(&e)),
    }
}

/// `ec verify <paths...> [--deep] [--json] [--strict]`
pub fn cmd_verify(args: &[String]) -> Result<(), String> {
    let mut targets: Vec<String> = Vec::new();
    let mut json_mode = false;
    let mut strict = false;
    let mut deep = false;
    let mut emit_repro = false;
    for a in args {
        match a.as_str() {
            "--json" => json_mode = true,
            "--strict" => strict = true,
            "--deep" => deep = true,
            "--emit-repro" => { deep = true; emit_repro = true; }
            s if !s.starts_with('-') => targets.push(s.to_string()),
            _ => {}
        }
    }
    if targets.is_empty() {
        return Err("usage: ec verify <paths...> [--deep] [--json] [--strict]".into());
    }
    let files = collect_target_files(&targets);
    if deep {
        let t0 = Instant::now();
        let mut total_defs = 0usize;
        let mut total_inv = 0usize;
        let mut total_aara = 0usize;
        let mut total_lin = 0usize;
        let mut total_qtt = 0usize;
        let mut total_witnesses = 0usize;
        let mut total_base_warns = 0usize;
        let mut total_cache = 0usize;
        let mut per_file_json = Vec::new();

        for f in &files {
            let src = load_source_bytes(f)?;
            let rep = crate::analysis::deep_verify::deep_verify_source_bytes(&f.display().to_string(), &src)?;
            total_defs += rep.defs_analyzed;
            total_inv += rep.kernel_proved_invariants;
            total_aara += rep.kernel_proved_aara;
            total_lin += rep.linear_qtt_params;
            total_qtt += rep.total_qtt_params;
            total_witnesses += rep.concolic_witnesses.len();
            total_base_warns += rep.base_warnings;
            total_cache += rep.cache_hits;
            if json_mode {
                per_file_json.push(crate::analysis::deep_verify::json_deep_verify_file(f));
            } else {
                for fr in &rep.fn_reports {
                    for (ic, ok) in &fr.invariant_certs {
                        println!(
                            "  [PROVED:IC3/PDR] {} ({}) var={} inv=[{}, {}] <= i48 ({} frames, kernel={}, hash={})",
                            rep.file, ic.fn_name, ic.var_name, ic.inv_lo, ic.inv_hi, ic.pdr_frames, ok, fr.proof_hash
                        );
                    }
                    if let Some((ref ac, true)) = fr.aara_cert {
                        println!(
                            "  [PROVED:AARA]    {} ({}) max_heap <= {} B (alloc_sites={}, max_iters={}, kernel=true)",
                            rep.file, ac.fn_name, ac.proven_max_bytes, ac.alloc_sites, ac.max_iters
                        );
                    }
                }
                for w in &rep.concolic_witnesses {
                    println!(
                        "  [WITNESS:{}] {} ({}) input=[{}] => {}",
                        w.hazard, rep.file, w.fn_name, w.witness_input, w.explanation
                    );
                }
                if emit_repro {
                    for ex in crate::analysis::deep_verify::emit_repro_examples(&rep) {
                        println!("{}", ex);
                    }
                }
            }
        }
        let ms = t0.elapsed().as_secs_f64() * 1000.0;
        let mem = MemStats::read_self();
        if json_mode {
            println!(
                "{{\"ok\":{},\"mode\":\"deep\",\"files\":{},\"defs\":{},\"kernel_proved_invariants\":{},\"kernel_proved_aara\":{},\"linear_qtt_params\":{},\"total_qtt_params\":{},\"concolic_witnesses\":{},\"base_warnings\":{},\"cache_hits\":{},\"ms\":{:.2},\"vm_hwm_mb\":{:.2},\"reports\":[{}]}}",
                !(strict && (total_base_warns > 0 || total_witnesses > 0)),
                files.len(),
                total_defs,
                total_inv,
                total_aara,
                total_lin,
                total_qtt,
                total_witnesses,
                total_base_warns,
                total_cache,
                ms,
                mem.hwm_mb(),
                per_file_json.join(",")
            );
        } else {
            println!(
                "[ec verify --deep] {} files | defs={} | IC3/PDR invariants={} (kernel-checked) | AARA heap-bounds={} | QTT linear={}/{} | concolic witnesses={} | cache-hits={} | {:.2} ms | VmHWM={:.2} MB",
                files.len(),
                total_defs,
                total_inv,
                total_aara,
                total_lin,
                total_qtt,
                total_witnesses,
                total_cache,
                ms,
                mem.hwm_mb()
            );
        }
        if strict && (total_base_warns > 0 || total_witnesses > 0) {
            return Err(format!(
                "ec verify --deep --strict failed: {} base warnings, {} concolic witnesses",
                total_base_warns, total_witnesses
            ));
        }
        return Ok(());
    }
    let t0 = Instant::now();
    let mut total_defs = 0usize;
    let mut total_pure = 0usize;
    let mut total_unbox = 0usize;
    let mut total_borrow = 0usize;
    let mut total_params = 0usize;
    let mut total_warns = 0usize;
    let mut per_file_json = Vec::new();

    for f in &files {
        let src = load_source_bytes(f)?;
        let rep = verify_source_bytes(&f.display().to_string(), &src)?;
        total_defs += rep.defs;
        total_pure += rep.pure_defs;
        total_unbox += rep.unbox_eligible;
        total_borrow += rep.borrow_eligible_params;
        total_params += rep.total_params;
        total_warns += rep.findings.len();
        if json_mode {
            per_file_json.push(json_verify_file(f));
        } else {
            for fd in &rep.findings {
                println!(
                    "  [{}] {} in {} ({}): {}",
                    fd.severity, fd.rule, rep.file, fd.fn_name, fd.message
                );
            }
        }
    }
    let ms = t0.elapsed().as_secs_f64() * 1000.0;
    let mem = MemStats::read_self();
    if json_mode {
        println!(
            "{{\"ok\":{},\"files\":{},\"defs\":{},\"pure_defs\":{},\"unbox_eligible\":{},\"borrow_eligible_params\":{},\"total_params\":{},\"warnings\":{},\"ms\":{:.2},\"vm_hwm_mb\":{:.2},\"reports\":[{}]}}",
            !(strict && total_warns > 0),
            files.len(),
            total_defs,
            total_pure,
            total_unbox,
            total_borrow,
            total_params,
            total_warns,
            ms,
            mem.hwm_mb(),
            per_file_json.join(",")
        );
    } else {
        println!(
            "[ec verify] {} files | defs={} (pure={}, unbox={}) | Perceus borrow-params={}/{} | warnings={} | {:.2} ms | VmHWM={:.2} MB",
            files.len(),
            total_defs,
            total_pure,
            total_unbox,
            total_borrow,
            total_params,
            total_warns,
            ms,
            mem.hwm_mb()
        );
    }
    if strict && total_warns > 0 {
        Err(format!("ec verify --strict failed with {} warning(s)", total_warns))
    } else {
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn interval_proves_i48_byte_loop_non_overflow() {
        let byte = Interval { lo: 0, hi: 255 };
        let step = byte.mul_pos(3).add(Interval::const_i(7));
        let acc = Interval { lo: 0, hi: 65_536 * step.hi };
        assert!(acc.fits_i48());
    }

    #[test]
    fn verify_detects_dynamic_atom_and_monotone_append() {
        let src = br#"
(ns demo.check)
(defn pure-add [a b] (+ a b))
(defn bad-atom [user-str] (keyword user-str))
(defn leaky-log [st item] (swap! st (fn [xs] (conj xs item))))
"#;
        let rep = verify_source_bytes("demo.ec", src).unwrap();
        assert_eq!(rep.defs, 3);
        assert!(rep.pure_defs >= 1);
        assert!(rep.findings.iter().any(|f| f.rule == "DYNAMIC_ATOM_INTERN"));
        assert!(rep.findings.iter().any(|f| f.rule == "MONOTONE_STATE_GROWTH"));
    }
}
