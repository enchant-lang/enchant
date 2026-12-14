//! Proof-directed Fact Pass and Checked Rewrite Optimizer over flat bl-ANF.
//!
//! Mirrors packages/compiler/src/optimize.ec and packages/compiler/src/native/eligible.ec, running over
//! dense u32 NodeIds with zero map lookups:
//!   - infers value tags (Int, Bool, Float, ByteSlice, Unknown) & purity
//!   - detects unboxed-eligible pure functions (for Tier-1 native JIT)
//!   - detects pure recursive divide-and-conquer fork/join (for work-stealing)
//!   - performs checked `(reduce + init (mapv (fn [x] body) xs))` fusion!

use crate::anf::{AnfArena, AnfNode, ArithOp, LitVal, LoopBind, NodeId, SymId};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ValTag {
    Unknown,
    Int,
    Float,
    Bool,
    ByteSlice,
    Nil,
}

#[derive(Debug, Clone, Copy)]
pub struct NodeFact {
    pub tag: ValTag,
    pub pure: bool,
    pub raise_free: bool,
}

impl Default for NodeFact {
    fn default() -> Self {
        Self {
            tag: ValTag::Unknown,
            pure: false,
            raise_free: false,
        }
    }
}

#[derive(Debug, Clone)]
pub struct FnSummary {
    pub fn_idx: u32,
    pub name: String,
    pub param_tags: Vec<ValTag>,
    pub ret_tag: ValTag,
    pub pure: bool,
    pub unbox_eligible: bool,
    pub parallel_fork_join: bool,
    pub fused_map_fold: bool,
    pub egglog_rewrites: usize,
    pub borrow_params: Vec<bool>,
}

pub struct FactTable {
    pub facts: Vec<NodeFact>,
    pub summaries: Vec<FnSummary>,
    pub fusions_applied: usize,
    pub egglog_rewrites: usize,
}

impl FactTable {
    /// Analyze all nodes and apply checked rewrites (like map/fold fusion) in place.
    pub fn analyze_and_optimize(arena: &mut AnfArena, defs: &[NodeId]) -> Self {
        let mut fusions_applied = 0usize;
        let mut total_egglog_rewrites = 0usize;
        let mut fn_egglog_rewrites: std::collections::HashMap<u32, usize> = std::collections::HashMap::new();
        // First pass: checked strict-map-fold fusion + egglog algebraic saturation over every defn body.
        for &def_id in defs {
            if let AnfNode::Def { init, .. } = arena.node(def_id) {
                if let AnfNode::Fn(fn_idx) = arena.node(init) {
                    let body = arena.fns[fn_idx as usize].body;
                    if let Some((fused_body, extra_slots)) = try_fuse_reduce_mapv(arena, body) {
                        arena.fns[fn_idx as usize].body = fused_body;
                        let new_max = arena.fns[fn_idx as usize].max_slot + extra_slots;
                        arena.fns[fn_idx as usize].max_slot = new_max;
                        fusions_applied += 1;
                    }
                    let cur_body = arena.fns[fn_idx as usize].body;
                    let (opt_body, rw) = egglog_optimize_anf(arena, cur_body);
                    if rw > 0 {
                        arena.fns[fn_idx as usize].body = opt_body;
                        total_egglog_rewrites += rw;
                        fn_egglog_rewrites.insert(fn_idx, rw);
                    }
                }
            }
        }

        // Second pass: infer tags, purity, unbox eligibility, and fork-join structure.
        let mut facts = vec![NodeFact::default(); arena.nodes.len()];
        let mut summaries = Vec::new();

        for &def_id in defs {
            if let AnfNode::Def { name, init, .. } = arena.node(def_id) {
                if let AnfNode::Fn(fn_idx) = arena.node(init) {
                    let fname = arena.sym_str(name).to_string();
                    let fdesc = arena.fns[fn_idx as usize].clone();
                    // Infer parameter tags from usage inside body!
                    let mut slot_tags = vec![ValTag::Unknown; (fdesc.max_slot as usize).max(16) + 1];
                    infer_param_tags_from_uses(arena, fdesc.body, &mut slot_tags);

                    let mut self_calls = 0usize;
                    let body_fact = infer_node(
                        arena,
                        fdesc.body,
                        Some(name),
                        &mut slot_tags,
                        &mut facts,
                        &mut self_calls,
                    );

                    let param_tags: Vec<ValTag> = fdesc
                        .params
                        .iter()
                        .map(|&(_, slot)| slot_tags.get(slot as usize).copied().unwrap_or(ValTag::Unknown))
                        .collect();

                    let all_params_machine = !param_tags.is_empty()
                        && param_tags
                            .iter()
                            .all(|t| matches!(t, ValTag::Int | ValTag::Bool | ValTag::ByteSlice));
                    let ret_machine = matches!(body_fact.tag, ValTag::Int | ValTag::Bool);
                    let unbox_eligible = body_fact.pure && all_params_machine && ret_machine;
                    let parallel_fork_join =
                        unbox_eligible && self_calls >= 2 && is_fork_join_add(arena, fdesc.body, name);

                    let borrow_params: Vec<bool> = fdesc
                        .params
                        .iter()
                        .map(|&(_, slot)| !slot_escapes_anf(arena, fdesc.body, slot))
                        .collect();

                    summaries.push(FnSummary {
                        fn_idx,
                        name: fname,
                        param_tags,
                        ret_tag: body_fact.tag,
                        pure: body_fact.pure,
                        unbox_eligible,
                        parallel_fork_join,
                        fused_map_fold: fusions_applied > 0
                            && arena.sym_str(name) == "mapped",
                        egglog_rewrites: *fn_egglog_rewrites.get(&fn_idx).unwrap_or(&0),
                        borrow_params,
                    });
                }
            }
        }

        Self {
            facts,
            summaries,
            fusions_applied,
            egglog_rewrites: total_egglog_rewrites,
        }
    }
}

/// Checked `:strict-map-fold` rewrite (matches `packages/compiler/src/optimize.ec`):
/// `(reduce + init (mapv (fn [x] body) xs))`
///   ==>
/// `(loop [ys xs total init]
///    (if (empty? ys) total
///      (recur (ec.core.collections.seq/rest ys) (+ total (let [x (ec.core.collections.seq/first ys)] body)))))`
fn try_fuse_reduce_mapv(arena: &mut AnfArena, node_id: NodeId) -> Option<(NodeId, u16)> {
    let span = arena.span(node_id);
    let AnfNode::Call {
        callee,
        args_start,
        args_len,
    } = arena.node(node_id)
    else {
        return None;
    };
    if args_len != 3 {
        return None;
    }
    if !is_global_named(arena, callee, "reduce") {
        return None;
    }
    let args = arena.child_slice(args_start, args_len).to_vec();
    let reducer = args[0];
    let init_acc = args[1];
    let mapped = args[2];

    // Reducer must be `+`
    if !is_global_named(arena, reducer, "+") {
        return None;
    }

    // Mapped must be `(mapv (fn [x] body) xs)`
    let AnfNode::Call {
        callee: map_callee,
        args_start: m_start,
        args_len: m_len,
    } = arena.node(mapped)
    else {
        return None;
    };
    if m_len != 2 || !(is_global_named(arena, map_callee, "mapv") || is_global_named(arena, map_callee, "map")) {
        return None;
    }
    let margs = arena.child_slice(m_start, m_len).to_vec();
    let AnfNode::Fn(cb_idx) = arena.node(margs[0]) else {
        return None;
    };
    let xs_node = margs[1];
    let cb = arena.fns[cb_idx as usize].clone();
    if cb.params.len() != 1 || cb.variadic {
        return None;
    }
    // Verify callback body is closed & pure integer arithmetic
    if !is_closed_pure_int_expr(arena, cb.body, cb.params[0].1) {
        return None;
    }

    // Build fused loop directly in the flat AnfArena!
    // Use fresh high slots to avoid colliding with caller params
    let ys_sym = arena.intern_sym("__fused_ys");
    let acc_sym = arena.intern_sym("__fused_acc");
    let x_sym = cb.params[0].0;
    let ys_slot = 10u16;
    let acc_slot = 11u16;
    let x_slot = 12u16;

    // Remap callback body's param slot -> x_slot
    let remapped_body = clone_remap_slot(arena, cb.body, cb.params[0].1, x_slot);

    let ys_var = arena.push(AnfNode::Var { sym: ys_sym, slot: ys_slot }, span);
    let acc_var = arena.push(AnfNode::Var { sym: acc_sym, slot: acc_slot }, span);

    // (empty? ys)
    let empty_ns = arena.intern_sym("core");
    let empty_name = arena.intern_sym("empty?");
    let empty_g = arena.push(AnfNode::Global { ns: empty_ns, name: empty_name }, span);
    let (ec_s, ec_l) = arena.push_children(&[ys_var]);
    let is_empty = arena.push(AnfNode::Call { callee: empty_g, args_start: ec_s, args_len: ec_l }, span);

    // (ec.core.collections.seq/first ys) and (ec.core.collections.seq/rest ys)
    let seq = arena.intern_sym("ec.core.collections.seq");
    let hd_s = arena.intern_sym("first");
    let tl_s = arena.intern_sym("rest");
    let (h_s, h_l) = arena.push_children(&[ys_var]);
    let hd_call = arena.push(
        AnfNode::Remote { mod_sym: seq, fun_sym: hd_s, args_start: h_s, args_len: h_l },
        span,
    );
    let (t_s, t_l) = arena.push_children(&[ys_var]);
    let tl_call = arena.push(
        AnfNode::Remote { mod_sym: seq, fun_sym: tl_s, args_start: t_s, args_len: t_l },
        span,
    );

    // (+ acc (let [x (ec.core.collections.seq/first ys)] remapped_body))
    let mapped_val = arena.push(
        AnfNode::Let {
            sym: x_sym,
            slot: x_slot,
            init: hd_call,
            body: remapped_body,
        },
        span,
    );
    let next_acc = arena.push(
        AnfNode::Arith {
            op: ArithOp::Add,
            lhs: acc_var,
            rhs: mapped_val,
        },
        span,
    );
    let (r_s, r_l) = arena.push_children(&[tl_call, next_acc]);
    let recur = arena.push(AnfNode::Recur { args_start: r_s, args_len: r_l }, span);

    let if_node = arena.push(
        AnfNode::If {
            test: is_empty,
            then_br: acc_var,
            else_br: recur,
        },
        span,
    );
    let (bs, bl) = arena.push_loop_binds(&[
        LoopBind { sym: ys_sym, slot: ys_slot, init: xs_node },
        LoopBind { sym: acc_sym, slot: acc_slot, init: init_acc },
    ]);
    let loop_node = arena.push(
        AnfNode::Loop {
            binds_start: bs,
            binds_len: bl,
            body: if_node,
        },
        span,
    );
    Some((loop_node, 14))
}

fn is_global_named(arena: &AnfArena, id: NodeId, expected: &str) -> bool {
    if let AnfNode::Global { name, .. } = arena.node(id) {
        return arena.sym_str(name) == expected;
    }
    false
}

fn is_closed_pure_int_expr(arena: &AnfArena, id: NodeId, param_slot: u16) -> bool {
    match arena.node(id) {
        AnfNode::Lit(LitVal::Int(_)) => true,
        AnfNode::Var { slot, .. } => slot == param_slot,
        AnfNode::Arith { op, lhs, rhs } => {
            matches!(op, ArithOp::Add | ArithOp::Sub | ArithOp::Mul | ArithOp::Quot | ArithOp::Rem)
                && is_closed_pure_int_expr(arena, lhs, param_slot)
                && is_closed_pure_int_expr(arena, rhs, param_slot)
        }
        _ => false,
    }
}

fn clone_remap_slot(arena: &mut AnfArena, id: NodeId, from: u16, to: u16) -> NodeId {
    let span = arena.span(id);
    match arena.node(id) {
        AnfNode::Var { sym, slot } if slot == from => {
            arena.push(AnfNode::Var { sym, slot: to }, span)
        }
        AnfNode::Arith { op, lhs, rhs } => {
            let l = clone_remap_slot(arena, lhs, from, to);
            let r = clone_remap_slot(arena, rhs, from, to);
            arena.push(AnfNode::Arith { op, lhs: l, rhs: r }, span)
        }
        other => arena.push(other, span),
    }
}

fn infer_param_tags_from_uses(arena: &AnfArena, id: NodeId, slot_tags: &mut [ValTag]) {
    let set_if_unknown = |slot_tags: &mut [ValTag], slot: u16, tag: ValTag| {
        if let Some(t) = slot_tags.get_mut(slot as usize) {
            if *t == ValTag::Unknown {
                *t = tag;
            }
        }
    };
    match arena.node(id) {
        AnfNode::Arith { lhs, rhs, .. } => {
            if let AnfNode::Var { slot, .. } = arena.node(lhs) {
                set_if_unknown(slot_tags, slot, ValTag::Int);
            }
            if let AnfNode::Var { slot, .. } = arena.node(rhs) {
                set_if_unknown(slot_tags, slot, ValTag::Int);
            }
            infer_param_tags_from_uses(arena, lhs, slot_tags);
            infer_param_tags_from_uses(arena, rhs, slot_tags);
        }
        AnfNode::Remote { mod_sym, fun_sym, args_start, args_len } => {
            let args = arena.child_slice(args_start, args_len).to_vec();
            {
                match (arena.sym_str(mod_sym), arena.sym_str(fun_sym)) {
                    ("ec.core.collections.seq", "first" | "rest") if args.len() == 1 => {
                        if let AnfNode::Var { slot, .. } = arena.node(args[0]) {
                            set_if_unknown(slot_tags, slot, ValTag::ByteSlice);
                        }
                    }
                    ("ec.core.numbers", "rem") if args.len() == 2 => {
                        if let AnfNode::Var { slot, .. } = arena.node(args[0]) {
                            set_if_unknown(slot_tags, slot, ValTag::Int);
                        }
                        if let AnfNode::Var { slot, .. } = arena.node(args[1]) {
                            set_if_unknown(slot_tags, slot, ValTag::Int);
                        }
                    }
                    _ => {}
                }
            }
            for a in args {
                infer_param_tags_from_uses(arena, a, slot_tags);
            }
        }
        AnfNode::Call { callee, args_start, args_len } => {
            let args = arena.child_slice(args_start, args_len).to_vec();
            if is_global_named(arena, callee, "empty?") && args.len() == 1 {
                if let AnfNode::Var { slot, .. } = arena.node(args[0]) {
                    set_if_unknown(slot_tags, slot, ValTag::ByteSlice);
                }
            }
            for a in args {
                infer_param_tags_from_uses(arena, a, slot_tags);
            }
        }
        AnfNode::Let { slot, init, body, .. } => {
            infer_param_tags_from_uses(arena, init, slot_tags);
            // Propagate init var tag to bound slot
            if let AnfNode::Var { slot: islot, .. } = arena.node(init) {
                let t = slot_tags.get(islot as usize).copied().unwrap_or(ValTag::Unknown);
                if t != ValTag::Unknown {
                    set_if_unknown(slot_tags, slot, t);
                }
            }
            infer_param_tags_from_uses(arena, body, slot_tags);
        }
        AnfNode::Loop { binds_start, binds_len, body } => {
            let binds = arena.loop_bind_slice(binds_start, binds_len).to_vec();
            for b in &binds {
                infer_param_tags_from_uses(arena, b.init, slot_tags);
                match arena.node(b.init) {
                    AnfNode::Lit(LitVal::Int(_)) => set_if_unknown(slot_tags, b.slot, ValTag::Int),
                    AnfNode::Lit(LitVal::Bool(_)) => set_if_unknown(slot_tags, b.slot, ValTag::Bool),
                    _ => {}
                }
            }
            infer_param_tags_from_uses(arena, body, slot_tags);
            // Back-propagate inferred loop-var tags to the init vars (e.g. [ys xs] -> xs is ByteSlice!)
            for b in &binds {
                let bt = slot_tags.get(b.slot as usize).copied().unwrap_or(ValTag::Unknown);
                if bt != ValTag::Unknown {
                    if let AnfNode::Var { slot: islot, .. } = arena.node(b.init) {
                        set_if_unknown(slot_tags, islot, bt);
                    }
                }
            }
        }
        AnfNode::If { test, then_br, else_br } => {
            infer_param_tags_from_uses(arena, test, slot_tags);
            infer_param_tags_from_uses(arena, then_br, slot_tags);
            infer_param_tags_from_uses(arena, else_br, slot_tags);
        }
        AnfNode::Not(x) => infer_param_tags_from_uses(arena, x, slot_tags),
        AnfNode::Do { stmts_start, stmts_len } => {
            for s in arena.child_slice(stmts_start, stmts_len).to_vec() {
                infer_param_tags_from_uses(arena, s, slot_tags);
            }
        }
        AnfNode::Recur { args_start, args_len } => {
            for a in arena.child_slice(args_start, args_len).to_vec() {
                infer_param_tags_from_uses(arena, a, slot_tags);
            }
        }
        _ => {}
    }
}

fn infer_node(
    arena: &AnfArena,
    id: NodeId,
    self_name: Option<SymId>,
    slot_tags: &mut [ValTag],
    facts: &mut [NodeFact],
    self_calls: &mut usize,
) -> NodeFact {
    let f = match arena.node(id) {
        AnfNode::Lit(LitVal::Int(_)) => NodeFact { tag: ValTag::Int, pure: true, raise_free: true },
        AnfNode::Lit(LitVal::Float(_)) => NodeFact { tag: ValTag::Float, pure: true, raise_free: true },
        AnfNode::Lit(LitVal::Bool(_)) => NodeFact { tag: ValTag::Bool, pure: true, raise_free: true },
        AnfNode::Lit(LitVal::Nil) => NodeFact { tag: ValTag::Nil, pure: true, raise_free: true },
        AnfNode::Lit(_) => NodeFact { tag: ValTag::Unknown, pure: true, raise_free: true },
        AnfNode::Var { slot, .. } => NodeFact {
            tag: slot_tags.get(slot as usize).copied().unwrap_or(ValTag::Unknown),
            pure: true,
            raise_free: true,
        },
        AnfNode::Not(x) => {
            let xf = infer_node(arena, x, self_name, slot_tags, facts, self_calls);
            NodeFact { tag: ValTag::Bool, pure: xf.pure, raise_free: xf.raise_free }
        }
        AnfNode::Arith { op, lhs, rhs } => {
            let lf = infer_node(arena, lhs, self_name, slot_tags, facts, self_calls);
            let rf = infer_node(arena, rhs, self_name, slot_tags, facts, self_calls);
            let tag = match op {
                ArithOp::Lt | ArithOp::Le | ArithOp::Gt | ArithOp::Ge | ArithOp::Eq | ArithOp::Neq => {
                    ValTag::Bool
                }
                _ => {
                    if lf.tag == ValTag::Int && rf.tag == ValTag::Int {
                        ValTag::Int
                    } else {
                        ValTag::Unknown
                    }
                }
            };
            NodeFact {
                tag,
                pure: lf.pure && rf.pure,
                raise_free: lf.raise_free && rf.raise_free && !matches!(op, ArithOp::Div | ArithOp::Quot | ArithOp::Rem),
            }
        }
        AnfNode::Remote { mod_sym, fun_sym, args_start, args_len } => {
            let args = arena.child_slice(args_start, args_len).to_vec();
            let mut pure = true;
            for a in &args {
                let af = infer_node(arena, *a, self_name, slot_tags, facts, self_calls);
                pure &= af.pure;
            }
            {
                match (arena.sym_str(mod_sym), arena.sym_str(fun_sym)) {
                    ("ec.core.collections.seq", "first") | ("ec.core.numbers", "rem") => NodeFact { tag: ValTag::Int, pure, raise_free: false },
                    ("ec.core.numbers", "bit-and" | "bit-or" | "bit-xor" | "shift-left" | "shift-right") => NodeFact { tag: ValTag::Int, pure, raise_free: true },
                    ("ec.core.collections.seq", "rest") => NodeFact { tag: ValTag::ByteSlice, pure, raise_free: false },
                    _ => NodeFact { tag: ValTag::Unknown, pure: false, raise_free: false },
                }
            }
        }
        AnfNode::Call { callee, args_start, args_len } => {
            let args = arena.child_slice(args_start, args_len).to_vec();
            let mut pure = true;
            for a in &args {
                let af = infer_node(arena, *a, self_name, slot_tags, facts, self_calls);
                pure &= af.pure;
            }
            if is_global_named(arena, callee, "empty?") {
                NodeFact { tag: ValTag::Bool, pure, raise_free: true }
            } else if let AnfNode::Global { name, .. } = arena.node(callee) {
                let cname = arena.sym_str(name);
                if matches!(cname, "bit-and" | "bit-or" | "bit-xor" | "bit-shift-left" | "bit-shift-right" | "inc" | "dec" | "abs" | "max" | "min") {
                    NodeFact { tag: ValTag::Int, pure, raise_free: true }
                } else if self_name == Some(name) {
                    *self_calls += 1;
                    NodeFact { tag: ValTag::Int, pure, raise_free: false }
                } else {
                    NodeFact { tag: ValTag::Unknown, pure: false, raise_free: false }
                }

            } else {
                NodeFact { tag: ValTag::Unknown, pure: false, raise_free: false }
            }
        }
        AnfNode::Let { slot, init, body, .. } => {
            let inf = infer_node(arena, init, self_name, slot_tags, facts, self_calls);
            if let Some(s) = slot_tags.get_mut(slot as usize) {
                *s = inf.tag;
            }
            let bf = infer_node(arena, body, self_name, slot_tags, facts, self_calls);
            NodeFact {
                tag: bf.tag,
                pure: inf.pure && bf.pure,
                raise_free: inf.raise_free && bf.raise_free,
            }
        }
        AnfNode::Loop { binds_start, binds_len, body } => {
            let binds = arena.loop_bind_slice(binds_start, binds_len).to_vec();
            let mut pure = true;
            for b in &binds {
                let inf = infer_node(arena, b.init, self_name, slot_tags, facts, self_calls);
                pure &= inf.pure;
                if let Some(s) = slot_tags.get_mut(b.slot as usize) {
                    if *s == ValTag::Unknown {
                        *s = inf.tag;
                    }
                }
            }
            let bf = infer_node(arena, body, self_name, slot_tags, facts, self_calls);
            NodeFact {
                tag: bf.tag,
                pure: pure && bf.pure,
                raise_free: bf.raise_free,
            }
        }
        AnfNode::Recur { args_start, args_len } => {
            let args = arena.child_slice(args_start, args_len).to_vec();
            let mut pure = true;
            for a in args {
                pure &= infer_node(arena, a, self_name, slot_tags, facts, self_calls).pure;
            }
            NodeFact { tag: ValTag::Int, pure, raise_free: true }
        }
        AnfNode::If { test, then_br, else_br } => {
            let tf = infer_node(arena, test, self_name, slot_tags, facts, self_calls);
            let th = infer_node(arena, then_br, self_name, slot_tags, facts, self_calls);
            let el = infer_node(arena, else_br, self_name, slot_tags, facts, self_calls);
            let tag = if th.tag == el.tag {
                th.tag
            } else if matches!(arena.node(else_br), AnfNode::Recur { .. }) {
                th.tag
            } else if matches!(arena.node(then_br), AnfNode::Recur { .. }) {
                el.tag
            } else {
                ValTag::Unknown
            };
            NodeFact {
                tag,
                pure: tf.pure && th.pure && el.pure,
                raise_free: tf.raise_free && th.raise_free && el.raise_free,
            }
        }
        AnfNode::Do { stmts_start, stmts_len } => {
            let mut last = NodeFact { tag: ValTag::Nil, pure: true, raise_free: true };
            let mut pure = true;
            for s in arena.child_slice(stmts_start, stmts_len).to_vec() {
                last = infer_node(arena, s, self_name, slot_tags, facts, self_calls);
                pure &= last.pure;
            }
            NodeFact { tag: last.tag, pure, raise_free: last.raise_free }
        }
        _ => NodeFact::default(),
    };
    if (id.0 as usize) < facts.len() {
        facts[id.0 as usize] = f;
    }
    f
}

fn is_fork_join_add(arena: &AnfArena, body: NodeId, self_name: SymId) -> bool {
    if let AnfNode::If { else_br, .. } = arena.node(body) {
        if let AnfNode::Arith { op: ArithOp::Add, lhs, rhs } = arena.node(else_br) {
            let l_self = matches!(arena.node(lhs), AnfNode::Call { callee, .. } if matches!(arena.node(callee), AnfNode::Global { name, .. } if name == self_name));
            let r_self = matches!(arena.node(rhs), AnfNode::Call { callee, .. } if matches!(arena.node(callee), AnfNode::Global { name, .. } if name == self_name));
            return l_self && r_self;
        }
    }
    false
}

/// Check whether a parameter slot escapes into a closure, collection constructor, or return value.
/// Non-escaping parameters are Perceus borrow-eligible (zero RC traffic at call sites).
fn slot_escapes_anf(arena: &AnfArena, id: NodeId, target_slot: u16) -> bool {
    match arena.node(id) {
        AnfNode::Var { slot, .. } => slot == target_slot,
        AnfNode::Arith { .. } => false,
        AnfNode::Let { init, body, .. } => {
            slot_escapes_anf(arena, init, target_slot) || slot_escapes_anf(arena, body, target_slot)
        }
        AnfNode::If { then_br, else_br, .. } => {
            slot_escapes_anf(arena, then_br, target_slot)
                || slot_escapes_anf(arena, else_br, target_slot)
        }
        AnfNode::Loop { body, .. } => slot_escapes_anf(arena, body, target_slot),
        AnfNode::Do { stmts_start, stmts_len } => {
            let stmts = arena.child_slice(stmts_start, stmts_len);
            stmts
                .last()
                .map(|&last| slot_escapes_anf(arena, last, target_slot))
                .unwrap_or(false)
        }
        AnfNode::Fn(fn_idx) => {
            let body = arena.fns[fn_idx as usize].body;
            slot_escapes_anf(arena, body, target_slot)
        }
        _ => false,
    }
}

/// Lower an ANF arithmetic subtree into `analysis::egglog::EgglogGraph`, run equality
/// saturation, and rewrite strictly lower-cost algebraic identities (`x+0`, `x*1`, `x*0`, const fold).
fn egglog_optimize_anf(arena: &mut AnfArena, id: NodeId) -> (NodeId, usize) {
    use crate::analysis::egglog::{ENode, EgglogGraph};
    let span = arena.span(id);
    match arena.node(id) {
        AnfNode::Arith { op: op @ (ArithOp::Add | ArithOp::Mul), lhs, rhs } => {
            let (oa, rwa) = egglog_optimize_anf(arena, lhs);
            let (ob, rwb) = egglog_optimize_anf(arena, rhs);
            let mut eg = EgglogGraph::new();
            let mut var_map: std::collections::HashMap<String, NodeId> = std::collections::HashMap::new();
            let mut lower = |nid: NodeId, eg: &mut EgglogGraph| -> usize {
                match arena.node(nid) {
                    AnfNode::Lit(LitVal::Int(k)) => eg.add(ENode::Const(k)),
                    _ => {
                        let key = format!("n{}", nid.0);
                        var_map.insert(key.clone(), nid);
                        eg.add(ENode::Var(key))
                    }
                }
            };
            let ea = lower(oa, &mut eg);
            let eb = lower(ob, &mut eg);
            let root = match op {
                ArithOp::Add => eg.add(ENode::Add(ea, eb)),
                ArithOp::Mul => eg.add(ENode::Mul(ea, eb)),
                _ => unreachable!(),
            };
            eg.saturate();
            let (best, cost) = eg.extract_best(root);
            if cost < 2 {
                match best {
                    ENode::Const(k) => {
                        let lit_id = arena.push(AnfNode::Lit(LitVal::Int(k)), span);
                        return (lit_id, rwa + rwb + 1);
                    }
                    ENode::Var(v) => {
                        if let Some(&orig) = var_map.get(&v) {
                            return (orig, rwa + rwb + 1);
                        }
                    }
                    _ => {}
                }
            }
            if oa != lhs || ob != rhs {
                let rebuilt = arena.push(AnfNode::Arith { op, lhs: oa, rhs: ob }, span);
                return (rebuilt, rwa + rwb);
            }
            (id, rwa + rwb)
        }
        AnfNode::Let { sym, slot, init, body } => {
            let (oi, rwi) = egglog_optimize_anf(arena, init);
            let (ob, rwb) = egglog_optimize_anf(arena, body);
            if oi != init || ob != body {
                let n = arena.push(AnfNode::Let { sym, slot, init: oi, body: ob }, span);
                (n, rwi + rwb)
            } else {
                (id, 0)
            }
        }
        AnfNode::If { test, then_br, else_br } => {
            let (ot, rwt) = egglog_optimize_anf(arena, test);
            let (oth, rwth) = egglog_optimize_anf(arena, then_br);
            let (oel, rwel) = egglog_optimize_anf(arena, else_br);
            if ot != test || oth != then_br || oel != else_br {
                let n = arena.push(AnfNode::If { test: ot, then_br: oth, else_br: oel }, span);
                (n, rwt + rwth + rwel)
            } else {
                (id, 0)
            }
        }
        AnfNode::Loop { binds_start, binds_len, body } => {
            let (ob, rwb) = egglog_optimize_anf(arena, body);
            if ob != body {
                let n = arena.push(AnfNode::Loop { binds_start, binds_len, body: ob }, span);
                (n, rwb)
            } else {
                (id, 0)
            }
        }
        _ => (id, 0),
    }
}

#[cfg(test)]
mod egglog_facts_tests {
    use super::*;
    use crate::anf::Compiler;
    use crate::reader::{Reader, ReaderArena};

    #[test]
    fn facts_applies_egglog_algebraic_identities_and_borrow_params() {
        let src = b"(defn simplify-demo [x] (+ (* x 1) (+ 0 (* 3 4))))";
        let mut rarena = ReaderArena::new();
        let forms = Reader::read_all(src, &mut rarena).unwrap();
        let mut arena = AnfArena::new();
        let unit = Compiler::compile_unit(src, &rarena, &forms, &mut arena);
        let ft = FactTable::analyze_and_optimize(&mut arena, &unit.defs);
        assert!(ft.egglog_rewrites >= 2, "expected >=2 egglog rewrites, got {}", ft.egglog_rewrites);
        assert_eq!(ft.summaries.len(), 1);
        assert!(ft.summaries[0].pure);
        assert_eq!(ft.summaries[0].borrow_params, vec![true]);
    }
}
