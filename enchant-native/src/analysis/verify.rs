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


fn count_buf_slot_ops(
    arena: &AnfArena,
    node: NodeId,
    slot: u16,
    freezes: &mut usize,
    use_after_freeze: &mut usize,
) {
    match arena.node(node) {
        AnfNode::Remote { mod_sym, fun_sym, args_start, args_len } => {
            let mname = arena.sym_str(mod_sym);
            let fname = arena.sym_str(fun_sym);
            let args = arena.child_slice(args_start, args_len);
            let is_this_buf = args
                .first()
                .map(|&a| matches!(arena.node(a), AnfNode::Var { slot: s, .. } if s == slot))
                .unwrap_or(false);
            if mname == "ec.buf" && is_this_buf {
                if matches!(fname, "freeze" | "freeze-bytes") {
                    if *freezes > 0 {
                        *use_after_freeze += 1;
                    }
                    *freezes += 1;
                } else if matches!(fname, "push!" | "push-u8!" | "len") && *freezes > 0 {
                    *use_after_freeze += 1;
                }
            }
            for &a in args {
                count_buf_slot_ops(arena, a, slot, freezes, use_after_freeze);
            }
        }
        AnfNode::Let { init, body, .. } => {
            count_buf_slot_ops(arena, init, slot, freezes, use_after_freeze);
            count_buf_slot_ops(arena, body, slot, freezes, use_after_freeze);
        }
        AnfNode::Do { stmts_start, stmts_len } => {
            for &st in arena.child_slice(stmts_start, stmts_len) {
                count_buf_slot_ops(arena, st, slot, freezes, use_after_freeze);
            }
        }
        AnfNode::If { test, then_br, else_br } => {
            count_buf_slot_ops(arena, test, slot, freezes, use_after_freeze);
            let mut f_then = *freezes;
            let mut u_then = *use_after_freeze;
            count_buf_slot_ops(arena, then_br, slot, &mut f_then, &mut u_then);
            let mut f_else = *freezes;
            let mut u_else = *use_after_freeze;
            count_buf_slot_ops(arena, else_br, slot, &mut f_else, &mut u_else);
            *freezes = f_then.max(f_else);
            *use_after_freeze = u_then.max(u_else);
        }
        AnfNode::Call { callee, args_start, args_len } => {
            count_buf_slot_ops(arena, callee, slot, freezes, use_after_freeze);
            for &a in arena.child_slice(args_start, args_len) {
                count_buf_slot_ops(arena, a, slot, freezes, use_after_freeze);
            }
        }
        AnfNode::Loop { binds_start, binds_len, body } => {
            for b in arena.loop_bind_slice(binds_start, binds_len) {
                count_buf_slot_ops(arena, b.init, slot, freezes, use_after_freeze);
            }
            count_buf_slot_ops(arena, body, slot, freezes, use_after_freeze);
        }
        AnfNode::Fn(fn_idx) => {
            count_buf_slot_ops(arena, arena.fns[fn_idx as usize].body, slot, freezes, use_after_freeze);
        }
        _ => {}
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
                if matches!(cname, "keyword" | "symbol" | "ec.data.convert/string-to-atom" | "ec.data.convert/string-to-existing-atom") {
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
                // Rule 1a2: Static Totality — IEEE-754 NaN equality/comparison (always false under Clojure/IEEE-754)
                if matches!(cname, "=" | "==" | "<" | "<=" | ">" | ">=") && args.len() >= 2 {
                    let has_nan = args.iter().any(|&a| matches!(arena.node(a), AnfNode::Lit(LitVal::Float(f)) if f.is_nan()));
                    if has_nan {
                        findings.push(VerifyFinding {
                            severity: "WARN",
                            rule: "TOTALITY_NAN_EQUALITY",
                            fn_name: fn_name.to_string(),
                            message: format!(
                                "`{}` with literal `##NaN` is always false under IEEE-754 semantics; use `(NaN? x)` instead",
                                cname
                            ),
                        });
                    }
                }
                // Rule 1b: Static Totality — Division/Modulo by literal zero
                if matches!(cname, "quot" | "rem" | "mod" | "/") && args.len() >= 2 {
                    let has_zero_div = args[1..].iter().any(|&a| match arena.node(a) {
                        AnfNode::Lit(LitVal::Int(0)) => true,
                        AnfNode::Lit(LitVal::Float(f)) if f == 0.0 => true,
                        _ => false,
                    });
                    if has_zero_div {
                        findings.push(VerifyFinding {
                            severity: "WARN",
                            rule: "TOTALITY_DIV_BY_ZERO",
                            fn_name: fn_name.to_string(),
                            message: format!(
                                "`{}` called with literal zero divisor; guaranteed runtime exception (add a non-zero guard)",
                                cname
                            ),
                        });
                    }
                }
                // Rule 1c: Static Totality — Required host/core arity contracts
                let min_arity: Option<usize> = match cname {
                    "ec.sys/shell" | "ec.sys/write-out" | "ec.sys/write-err" | "ec.sys/write-iolist"
                    | "ec.buf/len" | "ec.buf/freeze" | "ec.buf/freeze-bytes" => Some(1),
                    "ec.buf/push!" | "ec.buf/push-u8!" | "nth" | "reset!" | "swap!" | "req!" => Some(2),
                    "assoc" | "assoc-some" => Some(3),
                    _ => None,
                };
                if let Some(min_a) = min_arity {
                    if args.len() < min_a {
                        findings.push(VerifyFinding {
                            severity: "WARN",
                            rule: "TOTALITY_ARITY_MISMATCH",
                            fn_name: fn_name.to_string(),
                            message: format!(
                                "`{}` requires at least {} argument(s), got {}; would fail at runtime",
                                cname, min_a, args.len()
                            ),
                        });
                    }
                }
                if cname == "assoc" && args.len() >= 3 && args.len() % 2 == 0 {
                    findings.push(VerifyFinding {
                        severity: "WARN",
                        rule: "TOTALITY_ARITY_MISMATCH",
                        fn_name: fn_name.to_string(),
                        message: format!(
                            "`assoc` expects an odd number of args (coll + k/v pairs), got {}",
                            args.len()
                        ),
                    });
                }
                // Rule 1d: Static Totality — Negative literal index in `nth` / `subvec`
                if matches!(cname, "nth" | "subvec") && args.len() >= 2 {
                    if let AnfNode::Lit(LitVal::Int(idx)) = arena.node(args[1]) {
                        if idx < 0 {
                            findings.push(VerifyFinding {
                                severity: "WARN",
                                rule: "TOTALITY_NEGATIVE_INDEX",
                                fn_name: fn_name.to_string(),
                                message: format!(
                                    "`{}` called with negative literal index {}; guaranteed out-of-bounds",
                                    cname, idx
                                ),
                            });
                        }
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
        AnfNode::Let { slot, init, body, .. } => {
            // Static QTT linearity check for `ec.buf/new` linear ByteBuf handles
            if let AnfNode::Remote { mod_sym, fun_sym, .. } = arena.node(init) {
                if arena.sym_str(mod_sym) == "ec.buf" && arena.sym_str(fun_sym) == "new" {
                    let mut freezes = 0usize;
                    let mut uaf = 0usize;
                    count_buf_slot_ops(arena, body, slot, &mut freezes, &mut uaf);
                    if uaf > 0 || freezes > 1 {
                        findings.push(VerifyFinding {
                            severity: "WARN",
                            rule: "TOTALITY_LINEAR_BUF_USE_AFTER_FREEZE",
                            fn_name: fn_name.to_string(),
                            message: "linear `ec.buf` handle frozen more than once or mutated after `ec.buf/freeze`".into(),
                        });
                    } else if freezes == 0 && !slot_escapes(arena, body, slot) {
                        findings.push(VerifyFinding {
                            severity: "WARN",
                            rule: "TOTALITY_LINEAR_BUF_LEAK",
                            fn_name: fn_name.to_string(),
                            message: "linear `ec.buf/new` handle is never frozen and does not escape (leaks thread-local slot)".into(),
                        });
                    }
                }
            }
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
        AnfNode::Remote { mod_sym, fun_sym, args_start, args_len } => {
            let mname = arena.sym_str(mod_sym);
            let fname = arena.sym_str(fun_sym);
            let args = arena.child_slice(args_start, args_len);
            let min_a: Option<usize> = match (mname, fname) {
                ("ec.sys", "shell" | "write-out" | "write-err" | "write-iolist")
                | ("ec.buf", "len" | "freeze" | "freeze-bytes") => Some(1),
                ("ec.buf", "push!" | "push-u8!") => Some(2),
                _ => None,
            };
            if let Some(ma) = min_a {
                if args.len() < ma {
                    findings.push(VerifyFinding {
                        severity: "WARN",
                        rule: "TOTALITY_ARITY_MISMATCH",
                        fn_name: fn_name.to_string(),
                        message: format!(
                            "`{}/{}` requires at least {} argument(s), got {}; would fail at runtime",
                            mname, fname, ma, args.len()
                        ),
                    });
                }
            }
            for &a in args {
                scan_anf_guarantees(arena, a, fn_name, has_swap, has_append, has_eviction_or_bound, findings);
            }
        }
        AnfNode::Arith { op, lhs, rhs } => {
            if matches!(op, crate::anf::ArithOp::Eq | crate::anf::ArithOp::Lt | crate::anf::ArithOp::Le | crate::anf::ArithOp::Gt | crate::anf::ArithOp::Ge) {
                let lhs_nan = matches!(arena.node(lhs), AnfNode::Lit(LitVal::Float(f)) if f.is_nan());
                let rhs_nan = matches!(arena.node(rhs), AnfNode::Lit(LitVal::Float(f)) if f.is_nan());
                if lhs_nan || rhs_nan {
                    findings.push(VerifyFinding {
                        severity: "WARN",
                        rule: "TOTALITY_NAN_EQUALITY",
                        fn_name: fn_name.to_string(),
                        message: "comparison with literal `##NaN` is always false under IEEE-754 semantics; use `(NaN? x)` instead".into(),
                    });
                }
            }
            if matches!(op, crate::anf::ArithOp::Div | crate::anf::ArithOp::Quot | crate::anf::ArithOp::Rem) {
                let is_zero = match arena.node(rhs) {
                    AnfNode::Lit(LitVal::Int(0)) => true,
                    AnfNode::Lit(LitVal::Float(f)) if f == 0.0 => true,
                    _ => false,
                };
                if is_zero {
                    findings.push(VerifyFinding {
                        severity: "WARN",
                        rule: "TOTALITY_DIV_BY_ZERO",
                        fn_name: fn_name.to_string(),
                        message: format!(
                            "`{}` called with literal zero divisor; guaranteed runtime exception (add a non-zero guard)",
                            format!("{:?}", op)
                        ),
                    });
                }
            }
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

    // Extract metadata-driven formal contracts (^:pure, ^:total) from top-level defn forms.
    let form_txt = |fid: crate::reader::FormId| -> &str {
        let sp = ra.spans[fid.0 as usize];
        let s = (sp.start as usize).min(src.len());
        let e = ((sp.start + sp.len) as usize).min(src.len());
        std::str::from_utf8(&src[s..e]).unwrap_or("")
    };
    let mut declared_contracts: std::collections::HashMap<String, (bool, bool)> = std::collections::HashMap::new();
    for &fid in &forms {
        if let crate::reader::FormKind::List { start, len } = ra.forms[fid.0 as usize] {
            if len >= 3 {
                let items = &ra.children[start as usize..(start + len) as usize];
                let head_txt = form_txt(items[0]);
                if matches!(head_txt, "defn" | "defn-") {
                    let mut is_pure_decl = false;
                    let mut is_total_decl = false;
                    let mut cur = items[1];
                    while let crate::reader::FormKind::Meta { meta, target } = ra.forms[cur.0 as usize] {
                        let mtxt = form_txt(meta);
                        if mtxt.contains(":pure") {
                            is_pure_decl = true;
                        }
                        if mtxt.contains(":total") {
                            is_total_decl = true;
                        }
                        cur = target;
                    }
                    if is_pure_decl || is_total_decl {
                        let fn_nm = form_txt(cur).to_string();
                        if !fn_nm.is_empty() {
                            declared_contracts.insert(fn_nm, (is_pure_decl, is_total_decl));
                        }
                    }
                }
            }
        }
    }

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
        if let Some(&(decl_pure, decl_total)) = declared_contracts.get(&summary.name) {
            if decl_pure && !summary.pure {
                findings.push(VerifyFinding {
                    severity: "ERROR",
                    rule: "TOTALITY_CONTRACT_VIOLATION",
                    fn_name: summary.name.clone(),
                    message: "declared `^:pure` contract violated: function performs impure side-effects".into(),
                });
            }
            if decl_total {
                let has_totality_err = findings.iter().any(|f| f.fn_name == summary.name && f.rule.starts_with("TOTALITY_") && f.rule != "TOTALITY_CONTRACT_VIOLATION");
                if has_totality_err {
                    findings.push(VerifyFinding {
                        severity: "ERROR",
                        rule: "TOTALITY_CONTRACT_VIOLATION",
                        fn_name: summary.name.clone(),
                        message: "declared `^:total` contract violated: static totality warning present in body".into(),
                    });
                }
            }
        }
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

use crate::cli::json_escape as json_esc;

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

#[cfg(test)]
mod totality_verify_tests {
    use super::*;

    fn verify_src(src: &str) -> FileVerifyReport {
        verify_source_bytes("totality_demo.ec", src.as_bytes()).expect("verify_source_bytes")
    }

    #[test]
    fn static_totality_guards_catch_div_zero_arity_and_neg_index() {
        let rep = verify_src(
            r#"(ns totality.demo)
            (defn bad-div [x] (quot x 0))
            (defn bad-arity [] (ec.sys/shell))
            (defn bad-assoc [m] (assoc m :a))
            (defn bad-idx [xs] (nth xs -1))
            (defn safe-fn [x xs] (if (= x 0) 0 (quot 10 x)))"#,
        );
        let rules: Vec<&str> = rep.findings.iter().map(|f| f.rule).collect();
        assert!(rules.contains(&"TOTALITY_DIV_BY_ZERO"), "missing div-by-zero: {:?}", rules);
        assert!(rules.iter().filter(|&&r| r == "TOTALITY_ARITY_MISMATCH").count() >= 2, "missing arity: {:?}", rules);
        assert!(rules.contains(&"TOTALITY_NEGATIVE_INDEX"), "missing neg-index: {:?}", rules);
    }

    #[test]
    fn metadata_proof_contracts_verify_pure_and_total() {
        let src = r#"
            (ns verify.contracts)
            (defn ^:pure bad-pure [a] (swap! a inc))
            (defn ^:total bad-total [x] (quot x 0))
            (defn ^:pure ^:total good-fn [x] (+ (bit-and x 255) 1))
        "#;
        let rep = verify_src(src);
        let rules: Vec<(&str, &str)> = rep.findings.iter().map(|f| (f.rule, f.fn_name.as_str())).collect();
        assert!(rules.contains(&("TOTALITY_CONTRACT_VIOLATION", "bad-pure")), "got {:?}", rules);
        assert!(rules.contains(&("TOTALITY_CONTRACT_VIOLATION", "bad-total")), "got {:?}", rules);
        assert!(!rules.iter().any(|(_, nm)| *nm == "good-fn"), "good-fn must have 0 violations, got {:?}", rules);
    }

    #[test]
    fn static_totality_catches_nan_equality_and_comparison() {
        let src = r#"
            (ns verify.nan.test)
            (defn bad-nan-eq [x] (= x ##NaN))
            (defn bad-nan-lt [x] (< x ##NaN))
            (defn good-nan-check [x] (NaN? x))
        "#;
        let rep = verify_src(src);
        let rules: Vec<(&str, &str)> = rep.findings.iter().map(|f| (f.rule, f.fn_name.as_str())).collect();
        assert!(rules.contains(&("TOTALITY_NAN_EQUALITY", "bad-nan-eq")), "expected TOTALITY_NAN_EQUALITY on bad-nan-eq, got {:?}", rules);
        assert!(rules.contains(&("TOTALITY_NAN_EQUALITY", "bad-nan-lt")), "expected TOTALITY_NAN_EQUALITY on bad-nan-lt, got {:?}", rules);
        assert!(!rules.iter().any(|(_, fn_nm)| *fn_nm == "good-nan-check"), "good-nan-check should have 0 warnings, got {:?}", rules);
    }

    #[test]
    fn static_qtt_linear_buf_catches_double_freeze_and_leak() {
        let rep = verify_src(
            r#"(ns qtt.buf.demo)
            (defn double-freeze []
              (let [b (ec.buf/new 16)]
                (ec.buf/push! b "hi")
                (ec.buf/freeze b)
                (ec.buf/freeze b)))
            (defn leak-buf []
              (let [b (ec.buf/new 16)]
                (ec.buf/push! b "hi")
                42))
            (defn clean-buf []
              (let [b (ec.buf/new 16)]
                (ec.buf/push! b "ok")
                (ec.buf/freeze b)))"#,
        );
        let rules: Vec<(&str, &str)> = rep.findings.iter().map(|f| (f.fn_name.as_str(), f.rule)).collect();
        assert!(rules.iter().any(|(_, r)| *r == "TOTALITY_LINEAR_BUF_USE_AFTER_FREEZE"), "missing uaf: {:?}", rules);
        assert!(rules.iter().any(|(_, r)| *r == "TOTALITY_LINEAR_BUF_LEAK"), "missing leak: {:?}", rules);
        assert!(!rules.iter().any(|(fn_n, _)| fn_n.ends_with("clean-buf")), "clean-buf should have 0 warnings: {:?}", rules);
    }
}
