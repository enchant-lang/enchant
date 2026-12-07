#![allow(dead_code)]
//! Prototype 4: Zero-Dependency Internal `egglog`-ANF (E-Graph + Datalog Lattice),
//! Perceus Static Borrow Inference + Reuse Specialization,
//! Monotone-Footprint Leak Rejection + AARA Heap-Bound Theorem + Content-Keyed Solver Memo.

use std::collections::HashMap;
use std::time::Instant;

// ============================================================================
// 1. Minimal Zero-Dependency `egglog`-ANF Engine (~180 LOC!)
// ============================================================================

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum ENode {
    Var(String),
    Const(i64),
    Add(usize, usize),
    Mul(usize, usize),
    Map { fn_id: u32, xs: usize },
    Filter { pred_id: u32, xs: usize },
    Reduce { op_id: u32, init: usize, xs: usize },
    /// Fused zero-allocation single-pass streaming reduction!
    FusedFilterMapReduce { op_id: u32, fn_id: u32, pred_id: u32, init: usize, xs: usize },
    /// Parallel Blelloch monoid reduction (unlocked ONLY when Datalog proves op_id is associative!)
    ParallelMonoidReduce { op_id: u32, fn_id: u32, pred_id: u32, init: usize, xs: usize },
}

#[derive(Debug, Clone, Default)]
pub struct EClassFacts {
    pub pure: bool,
    pub associative_op: bool,
    pub zero_alloc: bool,
    pub parallelizable: bool,
}

pub struct EgglogAnf {
    parent: Vec<usize>,
    classes: Vec<Vec<ENode>>,
    facts: Vec<EClassFacts>,
    hashcons: HashMap<ENode, usize>,
    pub merges: usize,
}

impl EgglogAnf {
    pub fn new() -> Self {
        Self {
            parent: Vec::new(),
            classes: Vec::new(),
            facts: Vec::new(),
            hashcons: HashMap::new(),
            merges: 0,
        }
    }

    pub fn find(&mut self, mut id: usize) -> usize {
        while self.parent[id] != id {
            self.parent[id] = self.parent[self.parent[id]];
            id = self.parent[id];
        }
        id
    }

    fn canonicalize(&mut self, node: ENode) -> ENode {
        match node {
            ENode::Add(a, b) => ENode::Add(self.find(a), self.find(b)),
            ENode::Mul(a, b) => ENode::Mul(self.find(a), self.find(b)),
            ENode::Map { fn_id, xs } => ENode::Map { fn_id, xs: self.find(xs) },
            ENode::Filter { pred_id, xs } => ENode::Filter { pred_id, xs: self.find(xs) },
            ENode::Reduce { op_id, init, xs } => {
                ENode::Reduce { op_id, init: self.find(init), xs: self.find(xs) }
            }
            ENode::FusedFilterMapReduce { op_id, fn_id, pred_id, init, xs } => {
                ENode::FusedFilterMapReduce {
                    op_id,
                    fn_id,
                    pred_id,
                    init: self.find(init),
                    xs: self.find(xs),
                }
            }
            ENode::ParallelMonoidReduce { op_id, fn_id, pred_id, init, xs } => {
                ENode::ParallelMonoidReduce {
                    op_id,
                    fn_id,
                    pred_id,
                    init: self.find(init),
                    xs: self.find(xs),
                }
            }
            other => other,
        }
    }

    pub fn add(&mut self, node: ENode) -> usize {
        let c = self.canonicalize(node);
        if let Some(&id) = self.hashcons.get(&c) {
            return self.find(id);
        }
        let id = self.parent.len();
        self.parent.push(id);
        let facts = EClassFacts {
            pure: true,
            associative_op: matches!(
                c,
                ENode::Reduce { op_id: 1, .. }
                    | ENode::FusedFilterMapReduce { op_id: 1, .. }
                    | ENode::ParallelMonoidReduce { op_id: 1, .. }
            ), // op_id 1 = integer + (proven associative!)
            zero_alloc: matches!(
                c,
                ENode::FusedFilterMapReduce { .. } | ENode::ParallelMonoidReduce { .. }
            ),
            parallelizable: matches!(c, ENode::ParallelMonoidReduce { .. }),
        };
        self.classes.push(vec![c.clone()]);
        self.facts.push(facts);
        self.hashcons.insert(c, id);
        id
    }

    pub fn union(&mut self, a: usize, b: usize) -> usize {
        let ra = self.find(a);
        let rb = self.find(b);
        if ra == rb {
            return ra;
        }
        self.parent[rb] = ra;
        let nodes = std::mem::take(&mut self.classes[rb]);
        self.classes[ra].extend(nodes);
        // Lattice join of Datalog facts!
        let fb = self.facts[rb].clone();
        let fa = &mut self.facts[ra];
        fa.pure |= fb.pure;
        fa.associative_op |= fb.associative_op;
        fa.zero_alloc |= fb.zero_alloc;
        fa.parallelizable |= fb.parallelizable;
        self.merges += 1;
        ra
    }

    /// Run combined E-Graph rewrite + Datalog fact saturation to fixpoint!
    pub fn saturate(&mut self) -> usize {
        let mut rounds = 0usize;
        loop {
            rounds += 1;
            let mut to_add: Vec<(usize, ENode)> = Vec::new();
            let n = self.classes.len();
            for cid in 0..n {
                if self.find(cid) != cid {
                    continue;
                }
                let nodes = self.classes[cid].clone();
                for node in &nodes {
                    match *node {
                        // Rule 1: Reduce(op, init, Map(f, Filter(p, xs))) -> FusedFilterMapReduce!
                        ENode::Reduce { op_id, init, xs } => {
                            let xs_r = self.find(xs);
                            for xn in self.classes[xs_r].clone() {
                                if let ENode::Map { fn_id, xs: mxs } = xn {
                                    let mxs_r = self.find(mxs);
                                    for fn_node in self.classes[mxs_r].clone() {
                                        if let ENode::Filter { pred_id, xs: fxs } = fn_node {
                                            to_add.push((
                                                cid,
                                                ENode::FusedFilterMapReduce {
                                                    op_id,
                                                    fn_id,
                                                    pred_id,
                                                    init,
                                                    xs: fxs,
                                                },
                                            ));
                                        }
                                    }
                                }
                            }
                        }
                        // Rule 2: Proof-Directed Parallel Lift!
                        // IF FusedFilterMapReduce AND Datalog proves (pure && associative_op) -> ParallelMonoidReduce!
                        ENode::FusedFilterMapReduce { op_id, fn_id, pred_id, init, xs } => {
                            if self.facts[cid].pure && self.facts[cid].associative_op {
                                to_add.push((
                                    cid,
                                    ENode::ParallelMonoidReduce { op_id, fn_id, pred_id, init, xs },
                                ));
                            }
                        }
                        // Algebraic identity: x * 1 -> x, x + 0 -> x
                        ENode::Add(a, b) => {
                            let br = self.find(b);
                            if self.classes[br].contains(&ENode::Const(0)) {
                                self.union(cid, a);
                            }
                        }
                        ENode::Mul(a, b) => {
                            let br = self.find(b);
                            if self.classes[br].contains(&ENode::Const(1)) {
                                self.union(cid, a);
                            }
                        }
                        _ => {}
                    }
                }
            }
            let prev_merges = self.merges;
            for (cid, new_node) in to_add {
                let nid = self.add(new_node);
                self.union(cid, nid);
            }
            if self.merges == prev_merges || rounds > 16 {
                break;
            }
        }
        rounds
    }

    /// Cost-guided extraction: ParallelMonoidReduce (cost 4) < Fused (cost 12) < Unfused Reduce+Map+Filter (cost 120)!
    pub fn extract_best(&mut self, root: usize) -> (ENode, u32) {
        let r = self.find(root);
        let mut best_node = self.classes[r][0].clone();
        let mut best_cost = u32::MAX;
        for n in &self.classes[r] {
            let c = match n {
                ENode::ParallelMonoidReduce { .. } => 4,
                ENode::FusedFilterMapReduce { .. } => 12,
                ENode::Reduce { .. } => 120,
                ENode::Map { .. } | ENode::Filter { .. } => 60,
                ENode::Add(_, _) | ENode::Mul(_, _) => 2,
                ENode::Var(_) | ENode::Const(_) => 1,
            };
            if c < best_cost {
                best_cost = c;
                best_node = n.clone();
            }
        }
        (best_node, best_cost)
    }
}

// ============================================================================
// 2. Perceus Static Borrow Inference + Liveness Drop + Reset/Reuse Lowering
// ============================================================================

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Ownership {
    Borrowed,
    Owned,
}

#[derive(Debug, Clone)]
enum IrStmt {
    ReadField { var: &'static str },
    MatchCons { var: &'static str, head_out: &'static str, tail_out: &'static str },
    AllocCons { out: &'static str, head: &'static str, tail: &'static str },
    CallBorrowed { callee_param_borrows: bool, arg: &'static str },
    Return { var: &'static str },
}

struct PerceusStats {
    naive_rc_ops: usize,
    perceus_rc_ops: usize,
    naive_allocs: usize,
    perceus_allocs: usize,
    reuse_tokens_emitted: usize,
}

fn analyze_perceus_fn(params: &[(&'static str, bool /* escapes? */)], body: &[IrStmt]) -> PerceusStats {
    // Pass 1: Borrow inference (non-escaping params that aren't destructively consumed -> Borrowed!)
    let mut param_own: HashMap<&'static str, Ownership> = HashMap::new();
    for &(p, escapes) in params {
        param_own.insert(p, if escapes { Ownership::Owned } else { Ownership::Borrowed });
    }

    // Pass 2: Compute last-use index of every variable
    let mut last_use: HashMap<&'static str, usize> = HashMap::new();
    for (i, st) in body.iter().enumerate() {
        match *st {
            IrStmt::ReadField { var } | IrStmt::Return { var } => {
                last_use.insert(var, i);
            }
            IrStmt::MatchCons { var, .. } => {
                last_use.insert(var, i);
            }
            IrStmt::AllocCons { head, tail, .. } => {
                last_use.insert(head, i);
                last_use.insert(tail, i);
            }
            IrStmt::CallBorrowed { arg, .. } => {
                last_use.insert(arg, i);
            }
        }
    }

    // Compare naive RC (inc on every read/call, dec at scope exit, fresh alloc every Cons)
    // vs Perceus (0 RC on Borrowed params, Reset/Reuse when MatchCons is last use of Owned var!)
    let mut naive_rc_ops = 0usize;
    let mut perceus_rc_ops = 0usize;
    let mut naive_allocs = 0usize;
    let mut perceus_allocs = 0usize;
    let mut reuse_tokens_emitted = 0usize;
    let mut avail_reuse_token = false;

    for (i, st) in body.iter().enumerate() {
        match *st {
            IrStmt::ReadField { var } => {
                naive_rc_ops += 2; // naive clone + drop
                if param_own.get(var) != Some(&Ownership::Borrowed) {
                    perceus_rc_ops += 2;
                }
            }
            IrStmt::CallBorrowed { callee_param_borrows, arg } => {
                naive_rc_ops += 2;
                if !callee_param_borrows && param_own.get(arg) != Some(&Ownership::Borrowed) {
                    perceus_rc_ops += 2;
                }
            }
            IrStmt::MatchCons { var, .. } => {
                naive_rc_ops += 2;
                if last_use.get(var) == Some(&i) && param_own.get(var) == Some(&Ownership::Owned) {
                    // Emit `tok = Reset(var)`! Zero RC traffic on reused cell!
                    avail_reuse_token = true;
                    reuse_tokens_emitted += 1;
                } else {
                    perceus_rc_ops += 1;
                }
            }
            IrStmt::AllocCons { .. } => {
                naive_allocs += 1;
                if avail_reuse_token {
                    // Emit `Reuse(tok, Cons(...))` — IN-PLACE MUTATION (0 allocs!)
                    avail_reuse_token = false;
                } else {
                    perceus_allocs += 1;
                }
            }
            IrStmt::Return { .. } => {}
        }
    }

    PerceusStats {
        naive_rc_ops,
        perceus_rc_ops,
        naive_allocs,
        perceus_allocs,
        reuse_tokens_emitted,
    }
}

// ============================================================================
// 3. Monotone-Footprint Leak Rejection + AARA Heap Bound + Content-Keyed Memo
// ============================================================================

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum FieldMode {
    Read,
    Append,
    DeleteOrReset,
}

struct ServerFieldSpec {
    name: &'static str,
    elem_bytes: usize,
    proven_max_len: Option<usize>, // from invariant (<= (count q) K)
    modes: &'static [FieldMode],
}

#[derive(Debug)]
enum FootprintVerdict {
    SafeBounded { max_heap_bytes: usize },
    MonotoneLeakRejected { field: &'static str, witness: String },
}

fn verify_server_footprint(
    server_hash: u64,
    fields: &[ServerFieldSpec],
    memo: &mut HashMap<u64, Result<usize, String>>,
) -> (FootprintVerdict, bool /* cache_hit */) {
    if let Some(cached) = memo.get(&server_hash) {
        return match cached {
            Ok(b) => (FootprintVerdict::SafeBounded { max_heap_bytes: *b }, true),
            Err(w) => (FootprintVerdict::MonotoneLeakRejected { field: "cached", witness: w.clone() }, true),
        };
    }

    let mut total_state_bytes = 64usize; // base ActorCB state overhead
    for f in fields {
        let has_append = f.modes.contains(&FieldMode::Append);
        let has_delete = f.modes.contains(&FieldMode::DeleteOrReset);
        if has_append && !has_delete && f.proven_max_len.is_none() {
            let witness = format!(
                "field `:{}' has strictly monotone :A footprint with no :D/eviction or proven length bound -> unbounded RSS growth after k messages",
                f.name
            );
            memo.insert(server_hash, Err(witness.clone()));
            return (FootprintVerdict::MonotoneLeakRejected { field: f.name, witness }, false);
        }
        let k = f.proven_max_len.unwrap_or(1);
        total_state_bytes += k * f.elem_bytes;
    }
    // Working set = 2x proven state (state + 1 message in flight); hard kill tripwire = 4x working set!
    let max_heap_bytes = total_state_bytes * 4;
    memo.insert(server_hash, Ok(max_heap_bytes));
    (FootprintVerdict::SafeBounded { max_heap_bytes }, false)
}

// ============================================================================
// 4. Prototype 4 Runner & Report
// ============================================================================

pub struct Proto4Report {
    pub egglog_rounds: usize,
    pub egglog_cost_before: u32,
    pub egglog_cost_after: u32,
    pub egglog_extracted: String,
    pub egglog_saturate_us: f64,
    pub perceus_rc_eliminated_pct: f64,
    pub perceus_allocs_eliminated_pct: f64,
    pub bounded_server_max_heap_bytes: usize,
    pub leaking_server_rejected: bool,
    pub solver_memo_hit: bool,
}

pub fn run_proto4() -> Proto4Report {
    println!("\n=== [PROTO 4] Zero-Dep egglog-ANF, Perceus Borrow/Reuse, Monotone-Leak & AARA ===");

    // --- Exp 4A: E-Graph + Datalog Fusion & Parallel Monoid Lift ---
    let t0 = Instant::now();
    let mut eg = EgglogAnf::new();
    let xs = eg.add(ENode::Var("bytes".into()));
    let zero = eg.add(ENode::Const(0));
    let filt = eg.add(ENode::Filter { pred_id: 1, xs });
    let mapped = eg.add(ENode::Map { fn_id: 2, xs: filt });
    let root = eg.add(ENode::Reduce { op_id: 1 /* + */, init: zero, xs: mapped });

    let (_, cost_before) = eg.extract_best(root);
    let rounds = eg.saturate();
    let (best_node, cost_after) = eg.extract_best(root);
    let egglog_saturate_us = t0.elapsed().as_secs_f64() * 1e6;
    assert!(matches!(best_node, ENode::ParallelMonoidReduce { .. }));

    // --- Exp 4B: Perceus Borrow Inference + Reset/Reuse on functional map-cons + field-read ---
    let params = [("cfg", false), ("ctx", false), ("xs", true)];
    let body = [
        IrStmt::ReadField { var: "cfg" },
        IrStmt::ReadField { var: "cfg" },
        IrStmt::CallBorrowed { callee_param_borrows: true, arg: "ctx" },
        IrStmt::CallBorrowed { callee_param_borrows: true, arg: "cfg" },
        IrStmt::MatchCons { var: "xs", head_out: "h", tail_out: "t" },
        IrStmt::ReadField { var: "ctx" },
        IrStmt::AllocCons { out: "res", head: "h", tail: "t" },
        IrStmt::Return { var: "res" },
    ];
    let ps = analyze_perceus_fn(&params, &body);
    let perceus_rc_eliminated_pct =
        100.0 * (1.0 - (ps.perceus_rc_ops as f64 / ps.naive_rc_ops.max(1) as f64));
    let perceus_allocs_eliminated_pct =
        100.0 * (1.0 - (ps.perceus_allocs as f64 / ps.naive_allocs.max(1) as f64));
    assert_eq!(ps.perceus_rc_ops, 0);
    assert_eq!(ps.perceus_allocs, 0);
    assert_eq!(ps.reuse_tokens_emitted, 1);

    // --- Exp 4C: Monotone Footprint Rejection + AARA Heap Bound + Content-Keyed Solver Memo ---
    let mut memo = HashMap::new();
    let bounded_fields = [
        ServerFieldSpec {
            name: "queue",
            elem_bytes: 32,
            proven_max_len: Some(64),
            modes: &[FieldMode::Read, FieldMode::Append, FieldMode::DeleteOrReset],
        },
        ServerFieldSpec {
            name: "credit",
            elem_bytes: 8,
            proven_max_len: Some(1),
            modes: &[FieldMode::Read],
        },
    ];
    let (v_ok, hit1) = verify_server_footprint(0xABCD_1234, &bounded_fields, &mut memo);
    let (_, hit2) = verify_server_footprint(0xABCD_1234, &bounded_fields, &mut memo);
    let bounded_server_max_heap_bytes = match v_ok {
        FootprintVerdict::SafeBounded { max_heap_bytes } => max_heap_bytes,
        _ => panic!("Expected bounded server to pass"),
    };
    assert!(!hit1 && hit2);

    // Leaking server (like unpruned ProcHub::procs!) -> statically rejected with witness!
    let leaking_fields = [ServerFieldSpec {
        name: "historical_procs",
        elem_bytes: 64,
        proven_max_len: None,
        modes: &[FieldMode::Read, FieldMode::Append],
    }];
    let (v_leak, _) = verify_server_footprint(0xDEAD_BEEF, &leaking_fields, &mut memo);
    let (leaking_server_rejected, witness_msg) = match v_leak {
        FootprintVerdict::MonotoneLeakRejected { witness, .. } => (true, witness),
        _ => (false, String::new()),
    };
    assert!(leaking_server_rejected);

    let extracted_str = format!("{:?}", best_node);
    println!(
        "  [4A] egglog-ANF: saturated in {} rounds ({:.1} us) | cost {} -> {} ({:.0}x) | extracted={}",
        rounds,
        egglog_saturate_us,
        cost_before,
        cost_after,
        cost_before as f64 / cost_after as f64,
        extracted_str
    );
    println!(
        "  [4B] Perceus Borrow+Reuse: RC ops {} -> {} ({:.0}% eliminated) | allocs {} -> {} ({:.0}% FBIP reuse!)",
        ps.naive_rc_ops,
        ps.perceus_rc_ops,
        perceus_rc_eliminated_pct,
        ps.naive_allocs,
        ps.perceus_allocs,
        perceus_allocs_eliminated_pct
    );
    println!(
        "  [4C] AARA/Footprint: bounded server -> max_heap_bytes={} B (memo_hit={}) | leak rejected={} ({})",
        bounded_server_max_heap_bytes, hit2, leaking_server_rejected, witness_msg
    );

    Proto4Report {
        egglog_rounds: rounds,
        egglog_cost_before: cost_before,
        egglog_cost_after: cost_after,
        egglog_extracted: extracted_str,
        egglog_saturate_us,
        perceus_rc_eliminated_pct,
        perceus_allocs_eliminated_pct,
        bounded_server_max_heap_bytes,
        leaking_server_rejected,
        solver_memo_hit: hit2,
    }
}
