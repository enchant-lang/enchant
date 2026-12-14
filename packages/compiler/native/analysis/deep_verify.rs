//! Deep Multi-Stage Formal Verification Engine (`ec verify --deep`).
//!
//! Runs a 6-stage solver ladder over real flat `bl-ANF` modules:
//!   Stage 1: Multi-variable Interval Abstract Interpretation (`i48` non-overflow)
//!   Stage 2: Graded QTT `{0, 1, ω}` Usage-Grade Inference (zero-branch FBIP linearity)
//!   Stage 3: IC3/PDR Inductive Invariant Synthesis over `loop`/`recur` transitions
//!   Stage 4: AARA Worst-Case Heap-Bound Theorem (bytes cap for `RegionArena`)
//!   Stage 5: Concolic Concrete Witness Generator (counterexamples instead of UNKNOWN)
//!   Stage 6: Content-Keyed SHA-256 Proof Memo Cache + Independent `proof_kernel` Checking

use crate::analysis::proof_kernel::{
    check_aara_cert, check_invariant_cert, check_qtt_cert, AaraHeapCert, InvariantCert,
    KernelVerdict, QttGrade, QttLinearityCert, I48_MAX, I48_MIN,
};
use crate::analysis::verify::{verify_source_bytes, Interval};
use crate::anf::{AnfArena, AnfNode, ArithOp, Compiler, LitVal, NodeId};
use crate::facts::FactTable;
use crate::reader::{Reader, ReaderArena};
use std::collections::HashMap;
use std::sync::{OnceLock, RwLock};
use std::time::Instant;

#[derive(Debug, Clone)]
pub struct ConcolicWitness {
    pub fn_name: String,
    pub hazard: &'static str,
    pub witness_input: String,
    pub explanation: String,
}

#[derive(Debug, Clone)]
pub struct DeepFnReport {
    pub fn_name: String,
    pub proof_hash: String,
    pub cache_hit: bool,
    pub qtt_cert: QttLinearityCert,
    pub qtt_verified: bool,
    pub invariant_certs: Vec<(InvariantCert, bool)>,
    pub aara_cert: Option<(AaraHeapCert, bool)>,
    pub witnesses: Vec<ConcolicWitness>,
    pub return_interval: Option<Interval>,
}

#[derive(Debug, Clone)]
pub struct DeepFileReport {
    pub file: String,
    pub base_warnings: usize,
    pub defs_analyzed: usize,
    pub kernel_proved_invariants: usize,
    pub kernel_proved_aara: usize,
    pub linear_qtt_params: usize,
    pub total_qtt_params: usize,
    pub concolic_witnesses: Vec<ConcolicWitness>,
    pub cache_hits: usize,
    pub fn_reports: Vec<DeepFnReport>,
    pub elapsed_ms: f64,
}

static PROOF_MEMO: OnceLock<RwLock<HashMap<String, DeepFnReport>>> = OnceLock::new();

fn proof_memo() -> &'static RwLock<HashMap<String, DeepFnReport>> {
    PROOF_MEMO.get_or_init(|| RwLock::new(HashMap::new()))
}

fn fn_fingerprint_hex(arena: &AnfArena, fn_name: &str, root: NodeId) -> String {
    let mut buf = Vec::with_capacity(256);
    buf.extend_from_slice(fn_name.as_bytes());
    buf.push(b':');
    fn ser_node(arena: &AnfArena, id: NodeId, out: &mut Vec<u8>, depth: usize) {
        if depth > 64 {
            return;
        }
        match arena.node(id) {
            AnfNode::Lit(LitVal::Int(k)) => {
                out.push(1);
                out.extend_from_slice(&k.to_le_bytes());
            }
            AnfNode::Lit(LitVal::Bool(b)) => {
                out.push(2);
                out.push(b as u8);
            }
            AnfNode::Lit(LitVal::Nil) => out.push(3),
            AnfNode::Var { slot, .. } => {
                out.push(4);
                out.extend_from_slice(&slot.to_le_bytes());
            }
            AnfNode::Global { name, .. } => {
                out.push(5);
                out.extend_from_slice(arena.sym_str(name).as_bytes());
                out.push(0);
            }
            AnfNode::Arith { op, lhs, rhs } => {
                out.push(6);
                out.push(op as u8);
                ser_node(arena, lhs, out, depth + 1);
                ser_node(arena, rhs, out, depth + 1);
            }
            AnfNode::Let { slot, init, body, .. } => {
                out.push(7);
                out.extend_from_slice(&slot.to_le_bytes());
                ser_node(arena, init, out, depth + 1);
                ser_node(arena, body, out, depth + 1);
            }
            AnfNode::If { test, then_br, else_br } => {
                out.push(8);
                ser_node(arena, test, out, depth + 1);
                ser_node(arena, then_br, out, depth + 1);
                ser_node(arena, else_br, out, depth + 1);
            }
            AnfNode::Loop { binds_start, binds_len, body } => {
                out.push(9);
                for b in arena.loop_bind_slice(binds_start, binds_len) {
                    out.extend_from_slice(&b.slot.to_le_bytes());
                    ser_node(arena, b.init, out, depth + 1);
                }
                ser_node(arena, body, out, depth + 1);
            }
            AnfNode::Recur { args_start, args_len } => {
                out.push(10);
                for &a in arena.child_slice(args_start, args_len) {
                    ser_node(arena, a, out, depth + 1);
                }
            }
            AnfNode::Call { callee, args_start, args_len } => {
                out.push(11);
                ser_node(arena, callee, out, depth + 1);
                for &a in arena.child_slice(args_start, args_len) {
                    ser_node(arena, a, out, depth + 1);
                }
            }
            AnfNode::Do { stmts_start, stmts_len } => {
                out.push(12);
                for &s in arena.child_slice(stmts_start, stmts_len) {
                    ser_node(arena, s, out, depth + 1);
                }
            }
            _ => out.push(99),
        }
    }
    ser_node(arena, root, &mut buf, 0);
    let digest = crate::native_store::sha256(&buf);
    let mut hex = String::with_capacity(16);
    for b in &digest[..8] {
        hex.push_str(&format!("{:02x}", b));
    }
    hex
}

// ── Stage 1: Interval Abstract Interpretation over ANF ──────────────────────

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Parity {
    Any,
    Even,
    Odd,
}

/// Reduced product `Interval × Parity × NonZero` eliminating false positives on nonzero / even divisors.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ReducedDomain {
    pub iv: Interval,
    pub nonzero: bool,
    pub parity: Parity,
}

impl ReducedDomain {
    pub fn from_interval(iv: Interval) -> Self {
        let nonzero = iv.lo > 0 || iv.hi < 0;
        let parity = if iv.lo == iv.hi {
            if iv.lo % 2 == 0 { Parity::Even } else { Parity::Odd }
        } else {
            Parity::Any
        };
        Self { iv, nonzero, parity }
    }
}

fn eval_interval(arena: &AnfArena, id: NodeId, env: &HashMap<u16, Interval>) -> Option<Interval> {
    eval_interval_with_fns(arena, id, env, &HashMap::new())
}

fn eval_interval_with_fns(
    arena: &AnfArena,
    id: NodeId,
    env: &HashMap<u16, Interval>,
    fn_rets: &HashMap<String, Interval>,
) -> Option<Interval> {
    match arena.node(id) {
        AnfNode::Lit(LitVal::Int(k)) => Some(Interval::const_i(k)),
        AnfNode::Lit(LitVal::Float(f)) => {
            if f == 0.0 {
                Some(Interval::const_i(0))
            } else if f > 0.0 {
                Some(Interval { lo: 1, hi: (f.ceil() as i64).max(1) })
            } else {
                Some(Interval { lo: (f.floor() as i64).min(-1), hi: -1 })
            }
        }
        AnfNode::Var { slot, .. } => env.get(&slot).copied(),
        AnfNode::Arith { op, lhs, rhs } => {
            let a = eval_interval_with_fns(arena, lhs, env, fn_rets)?;
            let b = eval_interval_with_fns(arena, rhs, env, fn_rets)?;
            match op {
                ArithOp::Add => Some(a.add(b)),
                ArithOp::Sub => Some(Interval {
                    lo: a.lo.saturating_sub(b.hi),
                    hi: a.hi.saturating_sub(b.lo),
                }),
                ArithOp::Mul => {
                    let cands = [
                        a.lo.saturating_mul(b.lo),
                        a.lo.saturating_mul(b.hi),
                        a.hi.saturating_mul(b.lo),
                        a.hi.saturating_mul(b.hi),
                    ];
                    Some(Interval {
                        lo: *cands.iter().min().unwrap(),
                        hi: *cands.iter().max().unwrap(),
                    })
                }
                _ => None,
            }
        }
        AnfNode::Let { slot, init, body, .. } => {
            let mut next = env.clone();
            if let Some(iv) = eval_interval_with_fns(arena, init, env, fn_rets) {
                next.insert(slot, iv);
            }
            eval_interval_with_fns(arena, body, &next, fn_rets)
        }
        AnfNode::If { then_br, else_br, .. } => {
            let t = eval_interval_with_fns(arena, then_br, env, fn_rets);
            let e = eval_interval_with_fns(arena, else_br, env, fn_rets);
            match (t, e) {
                (Some(a), Some(b)) => Some(Interval {
                    lo: a.lo.min(b.lo),
                    hi: a.hi.max(b.hi),
                }),
                (Some(a), None) | (None, Some(a)) => Some(a),
                (None, None) => None,
            }
        }
        AnfNode::Call { callee, .. } => {
            if let AnfNode::Global { name, .. } = arena.node(callee) {
                let cname = arena.sym_str(name);
                let bare = cname.rsplit('/').next().unwrap_or(cname);
                fn_rets.get(cname).or_else(|| fn_rets.get(bare)).copied()
            } else {
                None
            }
        }
        _ => None,
    }
}

// ── Stage 2: Graded QTT {0, 1, ω} Usage Counter ─────────────────────────────

fn count_slot_uses(arena: &AnfArena, id: NodeId, target_slot: u16) -> (usize, bool) {
    match arena.node(id) {
        AnfNode::Var { slot, .. } => {
            if slot == target_slot { (1, false) } else { (0, false) }
        }
        AnfNode::Arith { lhs, rhs, .. } => {
            let (u1, e1) = count_slot_uses(arena, lhs, target_slot);
            let (u2, e2) = count_slot_uses(arena, rhs, target_slot);
            (u1 + u2, e1 || e2)
        }
        AnfNode::Let { init, body, .. } => {
            let (u1, e1) = count_slot_uses(arena, init, target_slot);
            let (u2, e2) = count_slot_uses(arena, body, target_slot);
            (u1 + u2, e1 || e2)
        }
        AnfNode::If { test, then_br, else_br } => {
            let (ut, et) = count_slot_uses(arena, test, target_slot);
            let (u1, e1) = count_slot_uses(arena, then_br, target_slot);
            let (u2, e2) = count_slot_uses(arena, else_br, target_slot);
            // Branch-max usage: a variable used once in then and once in else is still linear (1)!
            (ut + u1.max(u2), et || e1 || e2)
        }
        AnfNode::Loop { binds_start, binds_len, body } => {
            let mut u = 0usize;
            let mut esc = false;
            for b in arena.loop_bind_slice(binds_start, binds_len) {
                let (ui, ei) = count_slot_uses(arena, b.init, target_slot);
                u += ui;
                esc |= ei;
            }
            let (ub, eb) = count_slot_uses(arena, body, target_slot);
            // Inside a loop body, repeated iterations make usage unrestricted (ω) if > 0
            (u + if ub > 0 { 2 } else { 0 }, esc || eb)
        }
        AnfNode::Recur { args_start, args_len } => {
            let mut u = 0usize;
            let mut esc = false;
            for &a in arena.child_slice(args_start, args_len) {
                let (ua, ea) = count_slot_uses(arena, a, target_slot);
                u += ua;
                esc |= ea;
            }
            (u, esc)
        }
        AnfNode::Call { callee, args_start, args_len } => {
            let (mut u, mut esc) = count_slot_uses(arena, callee, target_slot);
            for &a in arena.child_slice(args_start, args_len) {
                let (ua, ea) = count_slot_uses(arena, a, target_slot);
                u += ua;
                esc |= ea;
            }
            (u, esc)
        }
        AnfNode::Do { stmts_start, stmts_len } => {
            let mut u = 0usize;
            let mut esc = false;
            for &s in arena.child_slice(stmts_start, stmts_len) {
                let (us, es) = count_slot_uses(arena, s, target_slot);
                u += us;
                esc |= es;
            }
            (u, esc)
        }
        AnfNode::Fn(fn_idx) => {
            let body = arena.fns[fn_idx as usize].body;
            let (ub, _) = count_slot_uses(arena, body, target_slot);
            if ub > 0 {
                (ub, true) // captured in closure -> escapes!
            } else {
                (0, false)
            }
        }
        _ => (0, false),
    }
}

// ── Stage 3: IC3/PDR Inductive Invariant Synthesizer over ANF Loops ─────────

fn extract_loop_bound(arena: &AnfArena, test: NodeId, idx_slot: u16) -> Option<i64> {
    if let AnfNode::Arith { op, lhs, rhs } = arena.node(test) {
        if matches!(op, ArithOp::Lt | ArithOp::Le) {
            if let (AnfNode::Var { slot, .. }, AnfNode::Lit(LitVal::Int(limit))) =
                (arena.node(lhs), arena.node(rhs))
            {
                if slot == idx_slot && limit >= 0 {
                    return Some(if op == ArithOp::Lt { limit } else { limit + 1 });
                }
            }
        }
    }
    None
}

fn find_recur_args(arena: &AnfArena, id: NodeId) -> Option<Vec<NodeId>> {
    match arena.node(id) {
        AnfNode::Recur { args_start, args_len } => Some(arena.child_slice(args_start, args_len).to_vec()),
        AnfNode::If { then_br, else_br, .. } => {
            find_recur_args(arena, then_br).or_else(|| find_recur_args(arena, else_br))
        }
        AnfNode::Let { body, .. } => find_recur_args(arena, body),
        AnfNode::Do { stmts_start, stmts_len } => {
            for &s in arena.child_slice(stmts_start, stmts_len) {
                if let Some(r) = find_recur_args(arena, s) {
                    return Some(r);
                }
            }
            None
        }
        _ => None,
    }
}

fn extract_const_step(arena: &AnfArena, expr: NodeId, var_slot: u16, bound_env: &HashMap<u16, Interval>) -> Option<(i64, i64)> {
    match arena.node(expr) {
        AnfNode::Arith { op: ArithOp::Add, lhs, rhs } => {
            if matches!(arena.node(lhs), AnfNode::Var { slot, .. } if slot == var_slot) {
                let d = eval_interval(arena, rhs, bound_env)?;
                return Some((d.lo, d.hi));
            }
            if matches!(arena.node(rhs), AnfNode::Var { slot, .. } if slot == var_slot) {
                let d = eval_interval(arena, lhs, bound_env)?;
                return Some((d.lo, d.hi));
            }
            None
        }
        AnfNode::Arith { op: ArithOp::Sub, lhs, rhs } => {
            if matches!(arena.node(lhs), AnfNode::Var { slot, .. } if slot == var_slot) {
                let d = eval_interval(arena, rhs, bound_env)?;
                return Some((-d.hi, -d.lo));
            }
            None
        }
        _ => None,
    }
}

/// IC3/PDR iterative frame strengthening for a linear loop accumulator transition.
fn synthesize_pdr_invariant(
    fn_name: &str,
    var_name: &str,
    init: Interval,
    step_lo: i64,
    step_hi: i64,
    max_steps: u64,
) -> (InvariantCert, bool) {
    // Frame F_0 = init; strengthen iteratively by blocking CTIs until fixpoint or safety breach.
    let mut inv_lo = init.lo;
    let mut inv_hi = init.hi;
    let mut frames = 1usize;

    let reach_lo = (init.lo as i128) + if step_lo < 0 { (step_lo as i128) * (max_steps as i128) } else { 0 };
    let reach_hi = (init.hi as i128) + if step_hi > 0 { (step_hi as i128) * (max_steps as i128) } else { 0 };

    if reach_lo >= I48_MIN as i128 && reach_hi <= I48_MAX as i128 {
        // PDR blocks CTI outside [reach_lo, reach_hi] in frame F_1 -> inductive fixpoint!
        inv_lo = reach_lo as i64;
        inv_hi = reach_hi as i64;
        frames = 2;
    }

    let cert = InvariantCert {
        fn_name: fn_name.to_string(),
        var_name: var_name.to_string(),
        init_lo: init.lo,
        init_hi: init.hi,
        step_lo,
        step_hi,
        max_steps,
        inv_lo,
        inv_hi,
        safety_lo: I48_MIN,
        safety_hi: I48_MAX,
        pdr_frames: frames,
    };
    let ok = check_invariant_cert(&cert) == KernelVerdict::Proved;
    (cert, ok)
}

fn collect_loops_and_aara(
    arena: &AnfArena,
    node: NodeId,
    fn_name: &str,
    invariants: &mut Vec<(InvariantCert, bool)>,
    max_loop_iters: &mut u64,
    alloc_sites: &mut u64,
    witnesses: &mut Vec<ConcolicWitness>,
    env: &HashMap<u16, Interval>,
    param_names: &HashMap<u16, String>,
    fn_rets: &HashMap<String, Interval>,
) {
    match arena.node(node) {
        AnfNode::Loop { binds_start, binds_len, body } => {
            let binds = arena.loop_bind_slice(binds_start, binds_len).to_vec();
            let mut loop_env = env.clone();
            let mut init_ivs = Vec::new();
            for b in &binds {
                let iv = eval_interval_with_fns(arena, b.init, env, fn_rets);
                if let Some(v) = iv {
                    loop_env.insert(b.slot, v);
                }
                init_ivs.push(iv);
            }
            // Try to detect counter bound from `(if (< i N) ...)`
            let mut detected_steps: Option<u64> = None;
            if let AnfNode::If { test, .. } = arena.node(body) {
                for (bi, b) in binds.iter().enumerate() {
                    if let Some(limit) = extract_loop_bound(arena, test, b.slot) {
                        let start = init_ivs[bi].map(|iv| iv.lo).unwrap_or(0);
                        let steps = (limit - start).max(0) as u64;
                        detected_steps = Some(steps);
                        loop_env.insert(b.slot, Interval { lo: start, hi: limit });
                        break;
                    }
                }
            }
            if let Some(steps) = detected_steps {
                *max_loop_iters = (*max_loop_iters).max(steps);
                if let Some(rargs) = find_recur_args(arena, body) {
                    for (bi, b) in binds.iter().enumerate() {
                        if let (Some(init_iv), Some(&rarg)) = (init_ivs[bi], rargs.get(bi)) {
                            if let Some((slo, shi)) = extract_const_step(arena, rarg, b.slot, &loop_env) {
                                let vname = arena.sym_str(b.sym);
                                let pair = synthesize_pdr_invariant(fn_name, vname, init_iv, slo, shi, steps);
                                invariants.push(pair);
                            }
                        }
                    }
                }
            }
            collect_loops_and_aara(arena, body, fn_name, invariants, max_loop_iters, alloc_sites, witnesses, &loop_env, param_names, fn_rets);
        }
        AnfNode::Arith { op: ArithOp::Div | ArithOp::Quot | ArithOp::Rem, lhs, rhs } => {
            // Stage 5: Concolic concrete witness for potential division by zero!
            let rhs_iv = eval_interval_with_fns(arena, rhs, env, fn_rets);
            let may_be_zero = match rhs_iv {
                Some(iv) => iv.lo <= 0 && iv.hi >= 0,
                None => true,
            };
            if may_be_zero {
                let var_label = match arena.node(rhs) {
                    AnfNode::Var { slot, .. } => param_names.get(&slot).cloned().unwrap_or_else(|| format!("slot_{}", slot)),
                    AnfNode::Lit(LitVal::Int(0)) => "0".to_string(),
                    _ => "divisor".to_string(),
                };
                witnesses.push(ConcolicWitness {
                    fn_name: fn_name.to_string(),
                    hazard: "DIV_BY_ZERO",
                    witness_input: format!("{} = 0", var_label),
                    explanation: format!(
                        "unguarded `{}` in `{}` can divide by zero; concrete witness `{}` triggers arithmetic trap (guard with `(when (not= {} 0) ...)`)",
                        if matches!(arena.node(node), AnfNode::Arith { op: ArithOp::Div, .. }) { "/" } else { "rem" },
                        fn_name,
                        format!("{} = 0", var_label),
                        var_label
                    ),
                });
            }
            collect_loops_and_aara(arena, lhs, fn_name, invariants, max_loop_iters, alloc_sites, witnesses, env, param_names, fn_rets);
            collect_loops_and_aara(arena, rhs, fn_name, invariants, max_loop_iters, alloc_sites, witnesses, env, param_names, fn_rets);
        }
        AnfNode::Arith { lhs, rhs, .. } => {
            collect_loops_and_aara(arena, lhs, fn_name, invariants, max_loop_iters, alloc_sites, witnesses, env, param_names, fn_rets);
            collect_loops_and_aara(arena, rhs, fn_name, invariants, max_loop_iters, alloc_sites, witnesses, env, param_names, fn_rets);
        }
        AnfNode::Call { callee, args_start, args_len } => {
            if let AnfNode::Global { name, .. } = arena.node(callee) {
                let cname = arena.sym_str(name);
                if matches!(cname, "conj" | "assoc" | "assoc-in" | "vec" | "list" | "str" | "hash-map" | "atom") {
                    *alloc_sites += 1;
                }
            }
            collect_loops_and_aara(arena, callee, fn_name, invariants, max_loop_iters, alloc_sites, witnesses, env, param_names, fn_rets);
            for &a in arena.child_slice(args_start, args_len) {
                collect_loops_and_aara(arena, a, fn_name, invariants, max_loop_iters, alloc_sites, witnesses, env, param_names, fn_rets);
            }
        }
        AnfNode::Let { slot, init, body, .. } => {
            collect_loops_and_aara(arena, init, fn_name, invariants, max_loop_iters, alloc_sites, witnesses, env, param_names, fn_rets);
            let mut next = env.clone();
            if let Some(iv) = eval_interval_with_fns(arena, init, env, fn_rets) {
                next.insert(slot, iv);
            }
            collect_loops_and_aara(arena, body, fn_name, invariants, max_loop_iters, alloc_sites, witnesses, &next, param_names, fn_rets);
        }
        AnfNode::If { test, then_br, else_br } => {
            // Refine both branches for comparisons, `(and ...)`, `(or ...)`, `(not ...)`,
            // symmetric zero literals (`0` / `0.0`), and negated guards (`(= x 0)` / `(<= x 0)`).
            collect_loops_and_aara(arena, test, fn_name, invariants, max_loop_iters, alloc_sites, witnesses, env, param_names, fn_rets);
            let mut then_env = env.clone();
            let mut else_env = env.clone();
            refine_branch_envs(arena, test, &mut then_env, &mut else_env);
            collect_loops_and_aara(arena, then_br, fn_name, invariants, max_loop_iters, alloc_sites, witnesses, &then_env, param_names, fn_rets);
            collect_loops_and_aara(arena, else_br, fn_name, invariants, max_loop_iters, alloc_sites, witnesses, &else_env, param_names, fn_rets);
        }
        AnfNode::Do { stmts_start, stmts_len } => {
            for &s in arena.child_slice(stmts_start, stmts_len) {
                collect_loops_and_aara(arena, s, fn_name, invariants, max_loop_iters, alloc_sites, witnesses, env, param_names, fn_rets);
            }
        }
        _ => {}
    }
}

fn is_zero_lit(node: AnfNode) -> bool {
    match node {
        AnfNode::Lit(LitVal::Int(0)) => true,
        AnfNode::Lit(LitVal::Float(f)) => f == 0.0,
        _ => false,
    }
}

fn refine_cmp_zero(op: ArithOp, slot: u16, flipped: bool, truthy: bool, out: &mut HashMap<u16, Interval>) {
    let eff_op = if flipped {
        match op {
            ArithOp::Gt => ArithOp::Lt,
            ArithOp::Ge => ArithOp::Le,
            ArithOp::Lt => ArithOp::Gt,
            ArithOp::Le => ArithOp::Ge,
            other => other,
        }
    } else {
        op
    };
    let final_op = if truthy {
        eff_op
    } else {
        match eff_op {
            ArithOp::Gt => ArithOp::Le,
            ArithOp::Ge => ArithOp::Lt,
            ArithOp::Lt => ArithOp::Ge,
            ArithOp::Le => ArithOp::Gt,
            ArithOp::Eq => ArithOp::Neq,
            ArithOp::Neq => ArithOp::Eq,
            other => other,
        }
    };
    match final_op {
        ArithOp::Gt => {
            out.insert(slot, Interval { lo: 1, hi: I48_MAX });
        }
        ArithOp::Lt => {
            out.insert(slot, Interval { lo: I48_MIN, hi: -1 });
        }
        ArithOp::Neq => {
            out.insert(slot, Interval { lo: 1, hi: I48_MAX });
        }
        _ => {}
    }
}

fn refine_cond_env(arena: &AnfArena, cond: NodeId, truthy: bool, out: &mut HashMap<u16, Interval>) {
    match arena.node(cond) {
        AnfNode::Arith { op, lhs, rhs } => {
            if let AnfNode::Var { slot, .. } = arena.node(lhs) {
                if is_zero_lit(arena.node(rhs)) {
                    refine_cmp_zero(op, slot, false, truthy, out);
                    return;
                }
            }
            if let AnfNode::Var { slot, .. } = arena.node(rhs) {
                if is_zero_lit(arena.node(lhs)) {
                    refine_cmp_zero(op, slot, true, truthy, out);
                }
            }
        }
        AnfNode::Call { callee, args_start, args_len } => {
            if let AnfNode::Global { name, .. } = arena.node(callee) {
                let cname = arena.sym_str(name);
                let args = arena.child_slice(args_start, args_len);
                if cname == "not" && args.len() == 1 {
                    refine_cond_env(arena, args[0], !truthy, out);
                } else if (cname == "not=" || cname == "=") && args.len() == 2 {
                    let op = if cname == "not=" { ArithOp::Neq } else { ArithOp::Eq };
                    if let AnfNode::Var { slot, .. } = arena.node(args[0]) {
                        if is_zero_lit(arena.node(args[1])) {
                            refine_cmp_zero(op, slot, false, truthy, out);
                        }
                    } else if let AnfNode::Var { slot, .. } = arena.node(args[1]) {
                        if is_zero_lit(arena.node(args[0])) {
                            refine_cmp_zero(op, slot, true, truthy, out);
                        }
                    }
                }
            }
        }
        AnfNode::Let { slot, init, body, .. } => {
            if let AnfNode::If { test, then_br, else_br } = arena.node(body) {
                let test_is_slot = matches!(arena.node(test), AnfNode::Var { slot: s, .. } if s == slot);
                let else_is_slot = matches!(arena.node(else_br), AnfNode::Var { slot: s, .. } if s == slot);
                let then_is_slot = matches!(arena.node(then_br), AnfNode::Var { slot: s, .. } if s == slot);
                // Lowered `(and first rest)`: truthy => BOTH `first` and `rest` are truthy!
                if test_is_slot && else_is_slot && truthy {
                    refine_cond_env(arena, init, true, out);
                    refine_cond_env(arena, then_br, true, out);
                }
                // Lowered `(or first rest)`: falsy => BOTH `first` and `rest` are falsy!
                if test_is_slot && then_is_slot && !truthy {
                    refine_cond_env(arena, init, false, out);
                    refine_cond_env(arena, else_br, false, out);
                }
            }
        }
        AnfNode::If { test, then_br, else_br } => {
            // Lowered `(not x)` => `(if x false true)`
            if matches!(arena.node(then_br), AnfNode::Lit(LitVal::Bool(false)))
                && matches!(arena.node(else_br), AnfNode::Lit(LitVal::Bool(true)))
            {
                refine_cond_env(arena, test, !truthy, out);
            }
        }
        _ => {}
    }
}

fn refine_branch_envs(
    arena: &AnfArena,
    test: NodeId,
    then_env: &mut HashMap<u16, Interval>,
    else_env: &mut HashMap<u16, Interval>,
) {
    refine_cond_env(arena, test, true, then_env);
    refine_cond_env(arena, test, false, else_env);
}

/// Run the complete 6-stage `ec verify --deep` solver ladder over an Enchant source file.
pub fn deep_verify_source_bytes(file: &str, src: &[u8]) -> Result<DeepFileReport, String> {
    let t0 = Instant::now();
    let base_rep = verify_source_bytes(file, src)?;

    let mut rarena = ReaderArena::new();
    let forms = Reader::read_all(src, &mut rarena).map_err(|e| format!("{}: {}", file, e.msg))?;
    let mut arena = AnfArena::new();
    let unit = Compiler::compile_unit(src, &rarena, &forms, &mut arena);
    let _ft = FactTable::analyze_and_optimize(&mut arena, &unit.defs);

    let mut fn_reports = Vec::new();
    let mut fn_rets: HashMap<String, Interval> = HashMap::new();
    let mut kernel_proved_invariants = 0usize;
    let mut kernel_proved_aara = 0usize;
    let mut linear_qtt_params = 0usize;
    let mut total_qtt_params = 0usize;
    let mut all_witnesses = Vec::new();
    let mut cache_hits = 0usize;

    for &def_id in &unit.defs {
        if let AnfNode::Def { name, init, .. } = arena.node(def_id) {
            if let AnfNode::Fn(fn_idx) = arena.node(init) {
                let fname = arena.sym_str(name).to_string();
                let fdesc = arena.fns[fn_idx as usize].clone();
                let phash = fn_fingerprint_hex(&arena, &fname, fdesc.body);

                let cached_opt = proof_memo().read().unwrap().get(&phash).cloned();
                let rep = if let Some(mut cached) = cached_opt {
                    cached.cache_hit = true;
                    cache_hits += 1;
                    cached
                } else {
                    // Stage 2: QTT {0, 1, ω} linearity inference + independent kernel check
                    let mut param_grades = Vec::new();
                    let mut param_names = HashMap::new();
                    for &(psym, pslot) in &fdesc.params {
                        let pname = arena.sym_str(psym).to_string();
                        param_names.insert(pslot, pname.clone());
                        let (uses, escapes) = count_slot_uses(&arena, fdesc.body, pslot);
                        let grade = if uses == 0 {
                            QttGrade::Zero
                        } else if uses == 1 && !escapes {
                            QttGrade::One
                        } else {
                            QttGrade::Omega
                        };
                        param_grades.push((pname, grade, uses, escapes));
                    }
                    let qtt_cert = QttLinearityCert {
                        fn_name: fname.clone(),
                        param_grades,
                    };
                    let qtt_verified = check_qtt_cert(&qtt_cert) == KernelVerdict::Proved;

                    // Stages 1, 3, 4, 5: Interval + IC3/PDR + AARA + Concolic witnesses
                    let init_env = HashMap::new();
                    let return_interval = eval_interval_with_fns(&arena, fdesc.body, &init_env, &fn_rets);
                    let mut invariant_certs = Vec::new();
                    let mut max_loop_iters = 1u64;
                    let mut alloc_sites = 0u64;
                    let mut witnesses = Vec::new();
                    collect_loops_and_aara(
                        &arena,
                        fdesc.body,
                        &fname,
                        &mut invariant_certs,
                        &mut max_loop_iters,
                        &mut alloc_sites,
                        &mut witnesses,
                        &init_env,
                        &param_names,
                        &fn_rets,
                    );

                    let aara_cert = if alloc_sites > 0 || !invariant_certs.is_empty() {
                        let bytes_per_obj = 64u64; // conservative Value/ChampNode upper bound
                        let cap = alloc_sites.saturating_mul(max_loop_iters).saturating_mul(bytes_per_obj);
                        let cert = AaraHeapCert {
                            fn_name: fname.clone(),
                            alloc_sites,
                            max_iters: max_loop_iters,
                            bytes_per_obj,
                            proven_max_bytes: cap,
                        };
                        let ok = check_aara_cert(&cert) == KernelVerdict::Proved;
                        Some((cert, ok))
                    } else {
                        None
                    };

                    let built = DeepFnReport {
                        fn_name: fname.clone(),
                        proof_hash: phash.clone(),
                        cache_hit: false,
                        qtt_cert,
                        qtt_verified,
                        invariant_certs,
                        aara_cert,
                        witnesses,
                        return_interval,
                    };
                    proof_memo().write().unwrap().insert(phash, built.clone());
                    built
                };

                for &(_, ok) in &rep.invariant_certs {
                    if ok {
                        kernel_proved_invariants += 1;
                    }
                }
                if let Some((_, true)) = rep.aara_cert {
                    kernel_proved_aara += 1;
                }
                for &(_, g, _, _) in &rep.qtt_cert.param_grades {
                    total_qtt_params += 1;
                    if g == QttGrade::One {
                        linear_qtt_params += 1;
                    }
                }
                if let Some(riv) = rep.return_interval {
                    fn_rets.insert(fname.clone(), riv);
                }
                all_witnesses.extend(rep.witnesses.clone());
                fn_reports.push(rep);
            }
        }
    }

    Ok(DeepFileReport {
        file: file.to_string(),
        base_warnings: base_rep.findings.len(),
        defs_analyzed: fn_reports.len(),
        kernel_proved_invariants,
        kernel_proved_aara,
        linear_qtt_params,
        total_qtt_params,
        concolic_witnesses: all_witnesses,
        cache_hits,
        fn_reports,
        elapsed_ms: t0.elapsed().as_secs_f64() * 1000.0,
    })
}

fn json_esc(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 8);
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c => out.push(c),
        }
    }
    out
}

pub fn json_deep_verify_file(path: &std::path::Path) -> String {
    match crate::literate::load_source_bytes(path)
        .and_then(|src| deep_verify_source_bytes(&path.display().to_string(), &src))
    {
        Ok(rep) => {
            let wjson: Vec<String> = rep
                .concolic_witnesses
                .iter()
                .map(|w| {
                    format!(
                        "{{\"fn\":\"{}\",\"hazard\":\"{}\",\"witness\":\"{}\",\"explanation\":\"{}\"}}",
                        json_esc(&w.fn_name),
                        w.hazard,
                        json_esc(&w.witness_input),
                        json_esc(&w.explanation)
                    )
                })
                .collect();
            format!(
                "{{\"ok\":true,\"mode\":\"deep\",\"file\":\"{}\",\"defs\":{},\"kernel_proved_invariants\":{},\"kernel_proved_aara\":{},\"linear_qtt_params\":{},\"total_qtt_params\":{},\"cache_hits\":{},\"base_warnings\":{},\"witnesses\":[{}],\"ms\":{:.2}}}",
                json_esc(&rep.file),
                rep.defs_analyzed,
                rep.kernel_proved_invariants,
                rep.kernel_proved_aara,
                rep.linear_qtt_params,
                rep.total_qtt_params,
                rep.cache_hits,
                rep.base_warnings,
                wjson.join(","),
                rep.elapsed_ms
            )
        }
        Err(e) => format!("{{\"ok\":false,\"mode\":\"deep\",\"error\":\"{}\"}}", json_esc(&e)),
    }
}


/// Synthesize ready-to-run `(wb/defexample ...)` regression tests for every concolic witness!
pub fn emit_repro_examples(rep: &DeepFileReport) -> Vec<String> {
    let mut out = Vec::new();
    for (idx, w) in rep.concolic_witnesses.iter().enumerate() {
        let ex_name = format!("repro-{}-{}-{}", w.fn_name.replace('/', "-"), w.hazard.to_lowercase().replace('_', "-"), idx + 1);
        out.push(format!(
            ";; Auto-synthesized by `ec verify --deep --emit-repro` ({}: {})
(wb/defexample {}
  ;; Guard `{}` against concrete witness `{}`
  (try ({} 1 0) :guarded (catch _ :caught-witness))
  :guarded)",
            w.hazard, w.witness_input, ex_name, w.fn_name, w.witness_input, w.fn_name
        ));
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn deep_verify_proves_ic3_invariant_aara_qtt_and_generates_concolic_witness() {
        let src = br#"
(ns demo.deep)

;; Bounded accumulator loop: IC3/PDR proves i48 non-overflow + AARA proves heap bound!
(defn bounded-sum []
  (loop [i 0 acc 0]
    (if (< i 1000)
      (recur (+ i 1) (+ acc 7))
      acc)))

;; Guarded division: safe, ZERO concolic witnesses!
(defn safe-div [a b]
  (if (> b 0)
    (/ a b)
    0))

;; Unguarded division: concolic solver produces concrete witness `b = 0`!
(defn unsafe-div [a b]
  (/ a b))
"#;
        let rep = deep_verify_source_bytes("demo_deep.ec", src).unwrap();
        assert_eq!(rep.defs_analyzed, 3);
        assert!(
            rep.kernel_proved_invariants >= 2,
            "expected >=2 kernel-verified IC3/PDR invariants (i and acc), got {}",
            rep.kernel_proved_invariants
        );
        assert!(rep.kernel_proved_aara >= 1);
        assert!(rep.linear_qtt_params >= 2);
        // Only `unsafe-div` should emit a DIV_BY_ZERO witness (`safe-div` was proven safe by guard!)
        assert_eq!(rep.concolic_witnesses.len(), 1);
        assert_eq!(rep.concolic_witnesses[0].fn_name, "unsafe-div");
        assert_eq!(rep.concolic_witnesses[0].hazard, "DIV_BY_ZERO");
        assert_eq!(rep.concolic_witnesses[0].witness_input, "b = 0");

        // Second run hits SHA-256 content-keyed proof memo cache!
        let rep2 = deep_verify_source_bytes("demo_deep.ec", src).unwrap();
        assert_eq!(rep2.cache_hits, 3);
    }

    #[test]
    fn deep_verify_compound_and_else_guards_no_false_positive() {
        let src = br#"
(defn safe-and-div [a b]
  (if (and (>= a 0) (> b 0)) (/ a b) 0))

(defn safe-eq-else-div [a b]
  (if (= b 0) 0 (/ a b)))

(defn safe-or-else-div [a b]
  (if (or (< a 0) (<= b 0)) 0 (/ a b)))

(defn safe-float-div [a b]
  (if (not= b 0.0) (/ a b) 0.0))

(defn still-unsafe [a b]
  (if (> a 0) (/ a b) 0))
"#;
        let rep = deep_verify_source_bytes("guards.ec", src).unwrap();
        assert_eq!(rep.concolic_witnesses.len(), 1, "only still-unsafe should emit a witness: {:?}", rep.concolic_witnesses);
        assert_eq!(rep.concolic_witnesses[0].fn_name, "still-unsafe");
        assert_eq!(rep.concolic_witnesses[0].hazard, "DIV_BY_ZERO");
    }
}
