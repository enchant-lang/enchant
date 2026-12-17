//! Tier-0 Register Bytecode Compiler & Iterative Frame-Stack VM (`vm.rs` v2)
//! over 64-bit NaN-Boxed `Value`s.
//!
//! General-purpose Enchant register VM designed for zero-overhead execution
//! inside Zellij's single-threaded `Wasmi` interpreter (and native CLI/servers):
//!   * Multi-arity & variadic `BytecodeFn` (`Vec<ArityChunk>`)
//!   * Reusable `vm_regs` register stack + iterative `VmFrame` dispatch
//!     (zero heap allocations on `CallUserFn`, zero Rust stack recursion)
//!   * `Op::MakeShapeMap` (hidden-class O(1) flat map literals, zero hashing)
//!   * `Op::GetKw` / `Op::GetKwDefault` (direct `AtomId` ShapeMap slot lookup)
//!   * Feature-gated compiler (`#[cfg(feature = "compiler")]`) so WASM runtime
//!     binaries ship only the compact VM executor

use crate::host_ec::value_to_string_loose;
use crate::macro_eval::EvalRuntime;
use crate::value::{atom_deref, atom_name, atom_reset, AtomId, HeapPayload, ShapeId, Value};
use std::sync::Arc;

use crate::macro_eval::{EnvFrame, FnClause, UserFn};
use crate::value::{intern_atom, register_shape};
use std::collections::{HashMap, HashSet};

#[derive(Debug, Clone)]
pub enum Op {
    LoadConst(u16, u16),                // dst, const_idx
    Move(u16, u16),                     // dst, src
    MoveConsume(u16, u16),              // dst, src (FBIP last-use move)
    DerefConst(u16, u16),               // dst, const_idx (direct AtomCell deref)
    Deref(u16, u16),                    // dst, src_reg
    LoadVar(u16, u32, u32),             // dst, ns_atom, sym_atom (fallback var resolve)
    Jump(i32),                          // rel_offset
    JumpIfFalse(u16, i32),              // cond_reg, rel_offset
    JumpIfTrue(u16, i32),               // cond_reg, rel_offset
    Not(u16, u16),                      // dst, src
    IsNil(u16, u16),                    // dst, src
    IsSome(u16, u16),                   // dst, src
    IsKeyword(u16, u16),                // dst, src
    ResetAtom(u16, u16, u16),           // dst, atom_reg, val_reg
    IsEmpty(u16, u16),                  // dst, src
    IsPos(u16, u16),                    // dst, src
    ToBool(u16, u16),                   // dst, src
    Seq(u16, u16),                      // dst, src
    NotEmpty(u16, u16),                 // dst, src
    Add(u16, u16, u16),                 // dst, lhs, rhs
    Sub(u16, u16, u16),                 // dst, lhs, rhs
    Mul(u16, u16, u16),                 // dst, lhs, rhs
    BitAnd(u16, u16, u16),              // dst, lhs, rhs
    BitOr(u16, u16, u16),               // dst, lhs, rhs
    BitXor(u16, u16, u16),              // dst, lhs, rhs
    BitShl(u16, u16, u16),              // dst, lhs, rhs
    BitShr(u16, u16, u16),              // dst, lhs, rhs
    Quot(u16, u16, u16),                // dst, lhs, rhs
    Rem(u16, u16, u16),                 // dst, lhs, rhs
    Lt(u16, u16, u16),                  // dst, lhs, rhs
    Le(u16, u16, u16),                  // dst, lhs, rhs
    Gt(u16, u16, u16),                  // dst, lhs, rhs
    Ge(u16, u16, u16),                  // dst, lhs, rhs
    Eq(u16, u16, u16),                  // dst, lhs, rhs
    Neq(u16, u16, u16),                 // dst, lhs, rhs
    Max(u16, u16, u16),                 // dst, lhs, rhs
    Min(u16, u16, u16),                 // dst, lhs, rhs
    MakeVec(u16, u16, u8),              // dst, base, len
    MakeVecWithCap(u16, u16),           // dst, cap_reg (pre-sized empty Vec for fused mapv)
    MakeMap(u16, u16, u8),              // dst, base, pair_count (2*pair_count regs)
    MakeShapeMap(u16, u32, u16, u8),    // dst, shape_id, base, len (values only!)
    MapGet(u16, u16, u16),              // dst, map_reg, key_reg
    MapGetDefault(u16, u16, u16, u16),  // dst, map_reg, key_reg, default_reg
    GetKw(u16, u16, u32),               // dst, map_reg, atom_id (direct O(1) kw lookup)
    GetKwDefault(u16, u16, u32, u16),   // dst, map_reg, atom_id, default_reg
    Assoc(u16, u16, u16, u16),          // dst, map_reg, key_reg, val_reg
    AssocMove(u16, u16, u16, u16),      // dst, map_reg(moved FBIP), key_reg, val_reg
    ConjMove(u16, u16, u16),            // dst, coll_reg(moved FBIP), item_reg
    Contains(u16, u16, u16),            // dst, coll_reg, key_reg
    Reduced(u16, u16),                  // dst, src
    Conj(u16, u16, u16),                // dst, coll_reg, item_reg
    Nth(u16, u16, u16),                 // dst, coll_reg, idx_reg
    Count(u16, u16),                    // dst, coll_reg
    First(u16, u16),                    // dst, coll_reg
    Second(u16, u16),                   // dst, coll_reg
    ToVec(u16, u16),                    // dst, coll_reg
    Str(u16, u16, u8),                  // dst, base, argc
    StrLen(u16, u16),                   // dst, src
    StrDowncase(u16, u16),              // dst, src
    StrUpcase(u16, u16),                // dst, src
    StrStartsWith(u16, u16, u16),       // dst, s_reg, prefix_reg
    StrSplit(u16, u16, u16),            // dst, s_reg, sep_reg
    StrSlice2(u16, u16, u16),           // dst, s_reg, start_reg
    StrSlice3(u16, u16, u16, u16),      // dst, s_reg, start_reg, len_reg
    Name(u16, u16),                     // dst, src (clojure/enchant `name`)
    Keyword(u16, u16),                  // dst, src (1-arg `keyword`)
    IsString(u16, u16),                 // dst, src
    IsSymbol(u16, u16),                 // dst, src
    IsVec(u16, u16),                    // dst, src
    IsMap(u16, u16),                    // dst, src
    IsInt(u16, u16),                    // dst, src
    Identical(u16, u16, u16),           // dst, lhs, rhs (O(1) bit/ptr identity)
    Dissoc(u16, u16, u16),              // dst, map_reg, key_reg
    DissocMove(u16, u16, u16),          // dst, map_reg(moved FBIP), key_reg
    Subvec(u16, u16, u16),              // dst, vec_reg, start_reg
    SubvecEnd(u16, u16, u16, u16),      // dst, vec_reg, start_reg, end_reg
    StrIndexOf(u16, u16, u16),          // dst, s_reg, needle_reg
    MakeClosure(u16, u32, u16, u16, u8), // dst, func_id, syms_const_idx, base, cap_count
    IsReduced(u16, u16),                // dst, src
    UnwrapReduced(u16, u16),            // dst, src
    Inc(u16, u16),                      // dst, src (+ x 1)
    Dec(u16, u16),                      // dst, src (- x 1)
    CallUserFn(u32, u16, u16, u8),      // func_id, dst, base, argc
    CallBuiltin(u32, u16, u16, u8),     // sym_atom, dst, base, argc
    CallPrim(u16, u16, u16, u8),        // fast_op_id, dst, base, argc
    CallDynamic(u16, u16, u16, u8),     // callee_reg, dst, base, argc
    BufNew(u16, u16),                   // dst, cap_reg (ec.buf/new)
    BufPush(u16, u16, u16),             // dst, buf_reg, val_reg (ec.buf/push!)
    BufPushU8(u16, u16, u16),           // dst, buf_reg, byte_reg (ec.buf/push-u8!)
    BufFreeze(u16, u16),                // dst, buf_reg (ec.buf/freeze)
    Throw(u16),                         // src (throw val)
    TryPush(i32, u16),                  // rel_catch_pc, ex_reg
    TryPop,                             // pop active try handler
    Return(u16),                        // src
}

#[derive(Debug)]
pub struct AutoTierSlot {
    pub calls: std::sync::atomic::AtomicU32,
    pub deopts: std::sync::atomic::AtomicU32,
    /// 0 = Tier-0, 1 = Tier-1 compiled, 2 = ineligible/blacklisted
    pub state: std::sync::atomic::AtomicU8,
    #[cfg(not(target_arch = "wasm32"))]
    pub compiled: std::sync::OnceLock<Option<Arc<crate::jit_cnp::AutoTierJitCode>>>,
}

impl AutoTierSlot {
    pub fn new() -> Self {
        Self {
            calls: std::sync::atomic::AtomicU32::new(0),
            deopts: std::sync::atomic::AtomicU32::new(0),
            state: std::sync::atomic::AtomicU8::new(0),
            #[cfg(not(target_arch = "wasm32"))]
            compiled: std::sync::OnceLock::new(),
        }
    }
}

/// Proof-carrying compilation flags verified statically on `ArityChunk` bytecode
/// and consumed by Tier-1 Copy-and-Patch JIT (`jit_cnp.rs`) to elide runtime guards.
pub const PROOF_NO_DIV_ZERO: u32 = 1 << 0;
pub const PROOF_NO_OVERFLOW_I48: u32 = 1 << 1;
pub const PROOF_LINEAR_BUF_VALID: u32 = 1 << 2;

/// Statically certify an `ArityChunk` in O(|code|) to emit proof flags for Tier-1 JIT guard elision.
pub fn compute_arity_proof_flags(consts: &[Value], code: &[Op]) -> u32 {
    let mut flags = 0u32;
    // Pass 1: Collect jump targets (basic-block headers) & bounded loop counters.
    let mut jump_targets = std::collections::HashSet::<usize>::new();
    let mut bounded_loop_counters = std::collections::HashSet::<u16>::new();
    let mut has_loop_backedge = false;

    for (pc, op) in code.iter().enumerate() {
        match *op {
            Op::Jump(off) | Op::JumpIfFalse(_, off) | Op::JumpIfTrue(_, off) => {
                let target = (pc as isize + off as isize).max(0) as usize;
                jump_targets.insert(target);
                if off < 0 {
                    has_loop_backedge = true;
                }
            }
            Op::Ge(_, lhs, rhs) | Op::Lt(_, lhs, rhs) | Op::Le(_, lhs, rhs) | Op::Gt(_, lhs, rhs) => {
                // If rhs was just loaded from a small constant (<= 1_000_000), lhs (and any reg copied into lhs) is a bounded counter.
                if pc > 0 {
                    if let Op::LoadConst(r, ci) = code[pc - 1] {
                        if r == rhs && consts.get(ci as usize).and_then(|v| v.as_int()).map(|n| (-1_000_000..=1_000_000).contains(&n)).unwrap_or(false) {
                            bounded_loop_counters.insert(lhs);
                            if pc >= 2 {
                                if let Op::Move(d, orig) | Op::MoveConsume(d, orig) = code[pc - 2] {
                                    if d == lhs {
                                        bounded_loop_counters.insert(orig);
                                    }
                                }
                            }
                        }
                    }
                }
            }
            _ => {}
        }
    }

    // Also identify loop-carried masked accumulators (e.g. `(recur (inc i) (bit-and ... 65535))`):
    // if a register is initialized from a small value / BitAnd and only ever assigned from small values, keep it in small_i48_regs across jump targets.
    // A register is a certified loop-carried small i48 if it is a bounded loop counter
    // OR every write to it across the entire chunk is a BitAnd(_, _, small_const), small LoadConst,
    // or Move from a register written only by those ops.
    let mut small_const_regs = std::collections::HashSet::<u16>::new();
    let mut bitand_regs = std::collections::HashSet::<u16>::new();
    for (pc, op) in code.iter().enumerate() {
        match *op {
            Op::LoadConst(d, ci) if consts.get(ci as usize).and_then(|v| v.as_int()).map(|n| (-1_000_000..=1_000_000).contains(&n)).unwrap_or(false) => {
                small_const_regs.insert(d);
            }
            Op::BitAnd(d, a, b) => {
                // Check if either operand was loaded as a small constant in the preceding 3 ops.
                let mut masked_small = small_const_regs.contains(&a) || small_const_regs.contains(&b);
                for prev in &code[pc.saturating_sub(3)..pc] {
                    if let Op::LoadConst(r, ci) = *prev {
                        if (r == a || r == b) && consts.get(ci as usize).and_then(|v| v.as_int()).map(|n| (0..=1_000_000).contains(&n)).unwrap_or(false) {
                            masked_small = true;
                        }
                    }
                }
                if masked_small {
                    bitand_regs.insert(d);
                }
            }
            _ => {}
        }
    }
    let mut loop_carried_small = bounded_loop_counters.clone();
    // Any register whose EVERY write is a Move from a bitand_reg/bounded_counter, or BitAnd, or small LoadConst is loop-carried small!
    let mut all_written_regs = std::collections::HashSet::<u16>::new();
    for op in code {
        if let Some(d) = op_written_reg(op) {
            all_written_regs.insert(d);
        }
    }
    for &r in &all_written_regs {
        if loop_carried_small.contains(&r) {
            continue;
        }
        let all_writes_small = code.iter().enumerate().all(|(pc, op)| {
            if op_written_reg(op) != Some(r) {
                return true;
            }
            match *op {
                Op::BitAnd(_, _, _) => bitand_regs.contains(&r),
                Op::LoadConst(_, ci) => consts.get(ci as usize).and_then(|v| v.as_int()).map(|n| (-1_000_000..=1_000_000).contains(&n)).unwrap_or(false),
                Op::Move(_, src) | Op::MoveConsume(_, src) => {
                    bitand_regs.contains(&src)
                        || bounded_loop_counters.contains(&src)
                        || (pc > 0 && matches!(code[pc - 1], Op::BitAnd(d, _, _) if d == src && bitand_regs.contains(&d)))
                }
                _ => false,
            }
        });
        if all_writes_small {
            loop_carried_small.insert(r);
        }
    }

    // Pass 2: Forward basic-block interval / invariant certification.
    let mut nonzero_const_regs = std::collections::HashSet::<u16>::new();
    let mut small_i48_regs = loop_carried_small.clone();
    let mut has_div_op = false;
    let mut all_divs_nonzero = true;
    let mut has_arith_op = false;
    let mut all_arith_small = true;
    let mut has_buf_new = false;
    let mut has_buf_freeze = false;

    for (pc, op) in code.iter().enumerate() {
        if jump_targets.contains(&pc) {
            // At basic-block join points, clear non-invariant facts; keep certified loop-carried small regs.
            nonzero_const_regs.clear();
            small_i48_regs.retain(|r| loop_carried_small.contains(r));
        }
        match *op {
            Op::LoadConst(dst, ci) => {
                nonzero_const_regs.remove(&dst);
                if !loop_carried_small.contains(&dst) {
                    small_i48_regs.remove(&dst);
                }
                if let Some(n) = consts.get(ci as usize).and_then(|v| v.as_int()) {
                    if n != 0 {
                        nonzero_const_regs.insert(dst);
                    }
                    if (-1_000_000..=1_000_000).contains(&n) {
                        small_i48_regs.insert(dst);
                    }
                }
            }
            Op::BitAnd(dst, a, b) => {
                nonzero_const_regs.remove(&dst);
                if small_i48_regs.contains(&a) || small_i48_regs.contains(&b) {
                    small_i48_regs.insert(dst);
                } else {
                    small_i48_regs.remove(&dst);
                }
            }
            Op::BitOr(dst, a, b) | Op::BitXor(dst, a, b) | Op::BitShr(dst, a, b) | Op::BitShl(dst, a, b) => {
                nonzero_const_regs.remove(&dst);
                if small_i48_regs.contains(&a) && small_i48_regs.contains(&b) {
                    small_i48_regs.insert(dst);
                } else {
                    small_i48_regs.remove(&dst);
                }
            }
            Op::Quot(dst, a, c) | Op::Rem(dst, a, c) => {
                has_div_op = true;
                if !nonzero_const_regs.contains(&c) {
                    all_divs_nonzero = false;
                }
                nonzero_const_regs.remove(&dst);
                if small_i48_regs.contains(&a) {
                    small_i48_regs.insert(dst);
                } else {
                    small_i48_regs.remove(&dst);
                }
            }
            Op::Add(dst, a, b) | Op::Sub(dst, a, b) | Op::Mul(dst, a, b) => {
                has_arith_op = true;
                if !(small_i48_regs.contains(&a) && small_i48_regs.contains(&b)) {
                    all_arith_small = false;
                }
                nonzero_const_regs.remove(&dst);
                // Inside a loop, only keep dst small if it is not self-accumulating unboundedly
                // (bounded_loop_counters or straight-line small ops stay certified).
                if small_i48_regs.contains(&a) && small_i48_regs.contains(&b) && (!has_loop_backedge || (dst != a && dst != b)) {
                    small_i48_regs.insert(dst);
                } else if !loop_carried_small.contains(&dst) {
                    small_i48_regs.remove(&dst);
                }
            }
            Op::Inc(dst, a) | Op::Dec(dst, a) => {
                has_arith_op = true;
                if !small_i48_regs.contains(&a) {
                    all_arith_small = false;
                }
                nonzero_const_regs.remove(&dst);
                if small_i48_regs.contains(&a) {
                    small_i48_regs.insert(dst);
                } else if !loop_carried_small.contains(&dst) {
                    small_i48_regs.remove(&dst);
                }
            }
            Op::Move(dst, src) | Op::MoveConsume(dst, src) => {
                if nonzero_const_regs.contains(&src) {
                    nonzero_const_regs.insert(dst);
                } else {
                    nonzero_const_regs.remove(&dst);
                }
                if small_i48_regs.contains(&src) {
                    small_i48_regs.insert(dst);
                } else if !loop_carried_small.contains(&dst) {
                    small_i48_regs.remove(&dst);
                }
            }
            Op::BufNew(dst, _) => {
                has_buf_new = true;
                nonzero_const_regs.remove(&dst);
                small_i48_regs.remove(&dst);
            }
            Op::BufFreeze(dst, _) => {
                has_buf_freeze = true;
                nonzero_const_regs.remove(&dst);
                small_i48_regs.remove(&dst);
            }
            _ => {
                if let Some(dst) = op_written_reg(op) {
                    nonzero_const_regs.remove(&dst);
                    if !loop_carried_small.contains(&dst) {
                        small_i48_regs.remove(&dst);
                    }
                }
            }
        }
    }

    if has_div_op && all_divs_nonzero {
        flags |= PROOF_NO_DIV_ZERO;
    }
    if has_arith_op && all_arith_small {
        flags |= PROOF_NO_OVERFLOW_I48;
    }
    if has_buf_new && !has_buf_freeze {
        flags |= PROOF_LINEAR_BUF_VALID;
    }
    flags
}

#[inline]
fn op_written_reg(op: &Op) -> Option<u16> {
    match *op {
        Op::LoadConst(d, _) | Op::LoadVar(d, _, _) | Op::Move(d, _) | Op::MoveConsume(d, _)
        | Op::Add(d, _, _) | Op::Sub(d, _, _) | Op::Mul(d, _, _)
        | Op::Quot(d, _, _) | Op::Rem(d, _, _) | Op::BitAnd(d, _, _) | Op::BitOr(d, _, _)
        | Op::BitXor(d, _, _) | Op::BitShl(d, _, _) | Op::BitShr(d, _, _)
        | Op::Max(d, _, _) | Op::Min(d, _, _) | Op::Inc(d, _) | Op::Dec(d, _)
        | Op::Lt(d, _, _) | Op::Le(d, _, _) | Op::Gt(d, _, _)
        | Op::Ge(d, _, _) | Op::Eq(d, _, _) | Op::Neq(d, _, _) | Op::Identical(d, _, _)
        | Op::Not(d, _) | Op::ToBool(d, _) | Op::IsNil(d, _) | Op::IsSome(d, _)
        | Op::IsPos(d, _) | Op::IsEmpty(d, _) | Op::IsKeyword(d, _) | Op::IsVec(d, _)
        | Op::IsMap(d, _) | Op::IsInt(d, _) | Op::IsString(d, _) | Op::IsSymbol(d, _)
        | Op::Count(d, _) | Op::First(d, _) | Op::Second(d, _) | Op::Nth(d, _, _)
        | Op::GetKw(d, _, _) | Op::GetKwDefault(d, _, _, _) | Op::MapGet(d, _, _)
        | Op::MapGetDefault(d, _, _, _) | Op::Contains(d, _, _) | Op::Assoc(d, _, _, _)
        | Op::AssocMove(d, _, _, _) | Op::Dissoc(d, _, _) | Op::DissocMove(d, _, _)
        | Op::Conj(d, _, _) | Op::ConjMove(d, _, _) | Op::MakeVec(d, _, _)
        | Op::MakeVecWithCap(d, _) | Op::MakeMap(d, _, _) | Op::MakeShapeMap(d, _, _, _)
        | Op::MakeClosure(d, _, _, _, _) | Op::CallBuiltin(_, d, _, _)
        | Op::CallPrim(_, d, _, _)
        | Op::CallDynamic(_, d, _, _) | Op::CallUserFn(_, d, _, _)
        | Op::Deref(d, _) | Op::DerefConst(d, _) | Op::ResetAtom(d, _, _)
        | Op::Seq(d, _) | Op::NotEmpty(d, _) | Op::ToVec(d, _)
        | Op::Name(d, _) | Op::Keyword(d, _) | Op::Subvec(d, _, _) | Op::SubvecEnd(d, _, _, _)
        | Op::StrIndexOf(d, _, _) | Op::StrSplit(d, _, _) | Op::Reduced(d, _) | Op::UnwrapReduced(d, _)
        | Op::Str(d, _, _) | Op::StrLen(d, _) | Op::StrStartsWith(d, _, _)
        | Op::StrSlice2(d, _, _) | Op::StrSlice3(d, _, _, _)
        | Op::StrDowncase(d, _) | Op::StrUpcase(d, _)
        | Op::BufNew(d, _) | Op::BufPush(d, _, _) | Op::BufPushU8(d, _, _) | Op::BufFreeze(d, _) => Some(d),
        _ => None,
    }
}

#[derive(Debug, Clone)]
pub struct ArityChunk {
    /// Fixed positional parameter count (excluding rest parameter if `is_variadic`).
    pub arity: u8,
    /// When true, register `arity` receives the rest args list (or `nil` if empty).
    pub is_variadic: bool,
    pub num_regs: u16,
    pub consts: Vec<Value>,
    pub code: Vec<Op>,
    pub jit_slot: Arc<AutoTierSlot>,
    /// Statically verified proof certificate bits (`PROOF_*`) for Tier-1 JIT guard elision.
    pub proof_flags: u32,
}

#[derive(Debug, Clone)]
pub struct BytecodeFn {
    pub arities: Vec<ArityChunk>,
}

impl BytecodeFn {
    #[inline]
    pub fn select_index(&self, argc: usize) -> Option<usize> {
        // Exact fixed arity wins over variadic arity (Clojure/Enchant dispatch order).
        for (i, a) in self.arities.iter().enumerate() {
            if !a.is_variadic && a.arity as usize == argc {
                return Some(i);
            }
        }
        for (i, a) in self.arities.iter().enumerate() {
            if a.is_variadic && argc >= a.arity as usize {
                return Some(i);
            }
        }
        None
    }

    #[inline]
    pub fn accepts_arity(&self, argc: usize) -> bool {
        self.select_index(argc).is_some()
    }
}

fn list_to_vec(v: &Value) -> Option<Vec<Value>> {
    if v.is_empty_list() {
        return Some(Vec::new());
    }
    let mut out = Vec::new();
    let mut cur = v.clone();
    while let Some(h) = cur.as_heap() {
        if let HeapPayload::Cons(hd, tl) = &h.payload {
            out.push(hd.clone());
            cur = tl.clone();
        } else {
            return None;
        }
    }
    if cur.is_empty_list() || cur.is_nil() {
        Some(out)
    } else {
        None
    }
}

// ============================================================================
// Compiler: Macroexpanded Enchant `UserFn` -> Multi-Arity Register Bytecode
// ============================================================================

struct BcCompiler<'a> {
    rt: &'a mut EvalRuntime,
    def_ns: String,
    def_ns_id: AtomId,
    captured_env: Option<Arc<crate::macro_eval::EnvFrame>>,
    code: Vec<Op>,
    consts: Vec<Value>,
    next_reg: u16,
    max_reg: u16,
    locals: Vec<HashMap<AtomId, u16>>,
    loop_stack: Vec<(usize, Vec<u16>)>,
    bail_reason: Option<String>,
}

impl<'a> BcCompiler<'a> {
    fn bail(&mut self, msg: impl Into<String>) -> Result<(), ()> {
        if self.bail_reason.is_none() {
            self.bail_reason = Some(msg.into());
        }
        Err(())
    }
    fn expand_inline_body(&mut self, body: &[Value]) -> Result<Vec<Value>, ()> {
        let saved_ns = std::mem::replace(&mut self.rt.current_ns, self.def_ns.clone());
        let saved_ns_id = self.rt.current_ns_id;
        self.rt.current_ns_id = self.def_ns_id;
        let mut out = Vec::with_capacity(body.len());
        let mut ok = true;
        for f in body {
            match self.rt.macroexpand_all(f) {
                Ok(ef) => out.push(ef),
                Err(_) => {
                    ok = false;
                    break;
                }
            }
        }
        self.rt.current_ns = saved_ns;
        self.rt.current_ns_id = saved_ns_id;
        if ok { Ok(out) } else { Err(()) }
    }

    fn alloc_reg(&mut self) -> u16 {
        let r = self.next_reg;
        self.next_reg += 1;
        if self.next_reg > self.max_reg {
            self.max_reg = self.next_reg;
        }
        r
    }

    fn add_const(&mut self, v: Value) -> u16 {
        for (i, c) in self.consts.iter().enumerate() {
            if c.raw_bits() == v.raw_bits() {
                return i as u16;
            }
        }
        let idx = self.consts.len() as u16;
        self.consts.push(v);
        idx
    }

    fn lookup_local(&self, sym: AtomId) -> Option<u16> {
        for scope in self.locals.iter().rev() {
            if let Some(&r) = scope.get(&sym) {
                return Some(r);
            }
        }
        None
    }

    fn lookup_captured(&self, sym: AtomId) -> Option<Value> {
        let mut cur = self.captured_env.as_deref();
        while let Some(frame) = cur {
            for (k, v) in frame.slots.iter().rev() {
                if *k == sym {
                    return Some(v.clone());
                }
            }
            cur = frame.parent.as_deref();
        }
        None
    }

    fn is_dynamic_var(&self, sym: AtomId) -> bool {
        let name = atom_name(sym);
        let short = name.rsplit_once('/').map(|(_, s)| s).unwrap_or(&name);
        if crate::macro_eval::REPL_HISTORY.contains(&short)
            || (short.len() >= 2 && short.starts_with('*') && short.ends_with('*'))
        {
            return true;
        }
        if !self.rt.dynamic_bindings.is_empty() && self.rt.lookup_dynamic(&self.def_ns, sym).is_some() {
            return true;
        }
        let w = self.rt.world.read().unwrap();
        let qsym = if short == name {
            intern_atom(&format!("{}/{}", self.def_ns, name))
        } else {
            sym
        };
        w.var_meta
            .get(&qsym)
            .or_else(|| w.var_meta.get(&sym))
            .map(|m| m.map_get(&Value::keyword("dynamic")).is_truthy())
            .unwrap_or(false)
    }

    fn resolve_var_in_def_ns(&mut self, sym: AtomId) -> Option<Value> {
        if self.is_dynamic_var(sym) {
            return None;
        }
        let saved_ns = self.rt.current_ns.clone();
        let saved_id = self.rt.current_ns_id;
        self.rt.current_ns = self.def_ns.clone();
        self.rt.current_ns_id = self.def_ns_id;
        let res = self.rt.resolve_symbol(sym);
        self.rt.current_ns = saved_ns;
        self.rt.current_ns_id = saved_id;
        res
    }

    fn bind_pattern(&mut self, pat: &Value, src_reg: u16) -> Result<(), ()> {
        if let Some(bsym) = pat.as_symbol() {
            self.locals.last_mut().unwrap().insert(bsym, src_reg);
            return Ok(());
        }
        if let Some(h) = pat.as_heap() {
            match &h.payload {
                HeapPayload::ChampMap(_) | HeapPayload::ShapeMap { .. } => {
                    // Support `{:keys [a b] :as m}` map destructuring cleanly!
                    let entries = pat.map_entries();
                    for (k, v) in entries {
                        let Some(ka) = k.as_atom() else {
                            return Err(());
                        };
                        match atom_name(ka).as_str() {
                            "keys" => {
                                let Some(kh) = v.as_heap() else { return Err(()); };
                                let HeapPayload::Vec(ks) = &kh.payload else { return Err(()); };
                                for ksym_v in ks {
                                    let ksym = ksym_v.as_symbol().ok_or(())?;
                                    let kname = atom_name(ksym);
                                    if kname == "&" || kname.contains('/') {
                                        return Err(());
                                    }
                                    let kw_atom = intern_atom(&kname);
                                    let r_v = self.alloc_reg();
                                    self.code.push(Op::GetKw(r_v, src_reg, kw_atom.0));
                                    self.locals.last_mut().unwrap().insert(ksym, r_v);
                                }
                            }
                            "as" => {
                                let asym = v.as_symbol().ok_or(())?;
                                self.locals.last_mut().unwrap().insert(asym, src_reg);
                            }
                            _ => return Err(()),
                        }
                    }
                    return Ok(());
                }
                HeapPayload::Vec(pats) => {
                    for (idx, item) in pats.iter().enumerate() {
                        let is_amp = item.as_symbol().map(|s| atom_name(s) == "&").unwrap_or(false);
                        let is_as = item.as_atom().map(|a| atom_name(a) == "as").unwrap_or(false);
                        if is_amp {
                            return self.bail("vec-destructure-rest");
                        }
                        if is_as {
                            let Some(asym) = pats.get(idx + 1).and_then(|v| v.as_symbol()) else {
                                return self.bail("vec-destructure-as-invalid");
                            };
                            self.locals.last_mut().unwrap().insert(asym, src_reg);
                            break;
                        }
                        let r_idx = self.alloc_reg();
                        let ici = self.add_const(Value::int(idx as i64));
                        self.code.push(Op::LoadConst(r_idx, ici));
                        let r_el = self.alloc_reg();
                        self.code.push(Op::Nth(r_el, src_reg, r_idx));
                        self.bind_pattern(item, r_el)?;
                    }
                    return Ok(());
                }
                _ => return Err(()),
            }
        }
        Err(())
    }

    fn emit_expr(&mut self, form: &Value, dst: u16) -> Result<(), ()> {
        // 1. Self-evaluating literals
        if form.is_nil()
            || form.as_bool().is_some()
            || form.as_int().is_some()
            || form.as_float().is_some()
            || form.as_atom().is_some()
            || form.as_str_owned().is_some()
            || form.is_empty_list()
        {
            let ci = self.add_const(form.clone());
            self.code.push(Op::LoadConst(dst, ci));
            return Ok(());
        }

        // 2. Symbols: local register or compile-time resolved var/constant
        if let Some(sym) = form.as_symbol() {
            if let Some(r) = self.lookup_local(sym) {
                if r != dst {
                    self.code.push(Op::Move(dst, r));
                }
                return Ok(());
            }
            if let Some(val) = self.lookup_captured(sym) {
                let ci = self.add_const(val);
                self.code.push(Op::LoadConst(dst, ci));
                return Ok(());
            }
            if let Some(val) = self.resolve_var_in_def_ns(sym) {
                let ci = self.add_const(val);
                self.code.push(Op::LoadConst(dst, ci));
                return Ok(());
            }
            self.code.push(Op::LoadVar(dst, self.def_ns_id.0, sym.0));
            return Ok(());
        }

        // 3. Compound forms
        if let Some(h) = form.as_heap() {
            match &h.payload {
                HeapPayload::WithMeta(inner, _) => {
                    if matches!(
                        inner.payload_ref(),
                        Some(
                            HeapPayload::Vec(_)
                                | HeapPayload::Set(_)
                                | HeapPayload::ChampMap(_)
                                | HeapPayload::ShapeMap { .. }
                                | HeapPayload::SortedMap { .. }
                                | HeapPayload::SortedSet { .. }
                        )
                    ) {
                        return Err(());
                    }
                    return self.emit_expr(inner, dst);
                }
                HeapPayload::Vec(xs) => {
                    if xs.len() > 255 {
                        return Err(());
                    }
                    let saved = self.next_reg;
                    let base = self.next_reg;
                    for _ in 0..xs.len() {
                        self.alloc_reg();
                    }
                    for (i, item) in xs.iter().enumerate() {
                        self.emit_expr(item, base + i as u16)?;
                    }
                    self.code.push(Op::MakeVec(dst, base, xs.len() as u8));
                    self.next_reg = saved;
                    return Ok(());
                }
                HeapPayload::ChampMap(_) | HeapPayload::ShapeMap { .. } => {
                    let entries = form.map_entries();
                    if entries.len() > 120 {
                        return Err(());
                    }
                    // Fast hidden-class ShapeMap when all keys are unique keyword literals!
                    if !entries.is_empty() && entries.len() <= 64 {
                        let mut kw_keys: Vec<AtomId> = Vec::with_capacity(entries.len());
                        let mut seen = HashSet::with_capacity(entries.len());
                        let mut all_kw = true;
                        for (k, _) in &entries {
                            if let Some(ka) = k.as_atom() {
                                if seen.insert(ka) {
                                    kw_keys.push(ka);
                                } else {
                                    all_kw = false;
                                    break;
                                }
                            } else {
                                all_kw = false;
                                break;
                            }
                        }
                        if all_kw {
                            let sid = register_shape(&kw_keys);
                            let saved = self.next_reg;
                            let base = self.next_reg;
                            for _ in 0..entries.len() {
                                self.alloc_reg();
                            }
                            for (i, (_, v)) in entries.iter().enumerate() {
                                self.emit_expr(v, base + i as u16)?;
                            }
                            self.code.push(Op::MakeShapeMap(dst, sid.0, base, entries.len() as u8));
                            self.next_reg = saved;
                            return Ok(());
                        }
                    }

                    let saved = self.next_reg;
                    let base = self.next_reg;
                    for _ in 0..(entries.len() * 2) {
                        self.alloc_reg();
                    }
                    for (i, (k, v)) in entries.iter().enumerate() {
                        self.emit_expr(k, base + (i * 2) as u16)?;
                        self.emit_expr(v, base + (i * 2 + 1) as u16)?;
                    }
                    self.code.push(Op::MakeMap(dst, base, entries.len() as u8));
                    self.next_reg = saved;
                    return Ok(());
                }
                HeapPayload::Cons(_, _) => {
                    let items = list_to_vec(form).ok_or(())?;
                    if items.is_empty() {
                        let ci = self.add_const(Value::empty_list());
                        self.code.push(Op::LoadConst(dst, ci));
                        return Ok(());
                    }
                    return self.emit_call(&items[0], &items[1..], dst);
                }
                HeapPayload::Set(_) | HeapPayload::SortedSet { .. } => {
                    let elems = form.set_elems();
                    let all_lit = elems.iter().all(|e| {
                        e.is_nil()
                            || e.as_bool().is_some()
                            || e.as_int().is_some()
                            || e.as_float().is_some()
                            || e.as_atom().is_some()
                            || e.as_str_owned().is_some()
                    });
                    if !all_lit {
                        return Err(());
                    }
                    let ci = self.add_const(form.clone());
                    self.code.push(Op::LoadConst(dst, ci));
                    return Ok(());
                }
                _ => {
                    let ci = self.add_const(form.clone());
                    self.code.push(Op::LoadConst(dst, ci));
                    return Ok(());
                }
            }
        }
        Err(())
    }

    fn emit_do(&mut self, forms: &[Value], dst: u16) -> Result<(), ()> {
        if forms.is_empty() {
            let ci = self.add_const(Value::nil());
            self.code.push(Op::LoadConst(dst, ci));
            return Ok(());
        }
        for f in &forms[..forms.len() - 1] {
            let saved = self.next_reg;
            let tmp = self.alloc_reg();
            self.emit_expr(f, tmp)?;
            self.next_reg = saved;
        }
        self.emit_expr(&forms[forms.len() - 1], dst)
    }

    fn emit_call(&mut self, head: &Value, args: &[Value], dst: u16) -> Result<(), ()> {
        // Keyword invocation: `(:key m)` or `(:key m default)` -> O(1) Op::GetKw!
        if let Some(ka) = head.as_atom() {
            if args.len() == 1 || args.len() == 2 {
                let saved = self.next_reg;
                let r_map = self.emit_read_reg(&args[0])?;
                if args.len() == 1 {
                    self.code.push(Op::GetKw(dst, r_map, ka.0));
                } else {
                    let r_def = self.emit_read_reg(&args[1])?;
                    self.code.push(Op::GetKwDefault(dst, r_map, ka.0, r_def));
                }
                self.next_reg = saved;
                return Ok(());
            }
        }

        if let Some(sym) = head.as_symbol() {
            let full_name = atom_name(sym);
            let short_name = full_name
                .strip_prefix("clojure.core/")
                .or_else(|| full_name.strip_prefix("core/"))
                .or_else(|| full_name.strip_prefix("ec.core/"))
                .unwrap_or(&full_name);
            // Local callability is a run-time property. Check the actual
            // binding before spelling-based opcode selection and fusion.
            let namespaced = if !EvalRuntime::is_special_form(sym) && !full_name.contains('/') {
                if self.lookup_local(sym).is_some() || self.lookup_captured(sym).is_some() {
                    if self.is_dynamic_var(sym) {
                        return Err(());
                    }
                    let fallback = self.resolve_var_in_def_ns(sym).or_else(|| {
                        self.rt.is_known_builtin(&full_name).then(|| Value::sym_id(sym))
                    });
                    return self.emit_dynamic_call(head, args, dst, fallback);
                }
                let w = self.rt.world.read().unwrap();
                w.ns_vars.get(&self.def_ns).is_some_and(|m| m.contains_key(&sym))
                    || w.ns_refers.get(&self.def_ns).is_some_and(|m| m.contains_key(&sym))
            } else {
                false
            };
            // Check if this symbol resolves directly to a first-class kernel primitive (`Value::Prim`).
            let resolved_prim = if !EvalRuntime::is_special_form(sym)
                && self.lookup_local(sym).is_none()
                && self.lookup_captured(sym).is_none()
            {
                self.resolve_var_in_def_ns(sym).and_then(|v| v.as_prim().map(|(aid, _)| aid))
            } else {
                None
            };
            let prim_name_owned = resolved_prim.map(atom_name);
            let eff_short_name = if let Some(ref pn) = prim_name_owned {
                pn.strip_prefix("clojure.core/")
                    .or_else(|| pn.strip_prefix("core/"))
                    .or_else(|| pn.strip_prefix("ec.core/"))
                    .unwrap_or(pn.as_str())
            } else if namespaced {
                ""
            } else {
                short_name
            };
            // Explicit namespace bindings still use normal direct-call
            // linking in the default arm, bypassing intrinsic selection unless
            // bound directly to a first-class `Value::Prim`.
            match eff_short_name {
                "quote" => {
                    let v = args.first().cloned().unwrap_or_else(Value::nil);
                    let ci = self.add_const(v);
                    self.code.push(Op::LoadConst(dst, ci));
                    return Ok(());
                }
                "do" => return self.emit_do(args, dst),
                "if" => {
                    if args.len() < 2 || args.len() > 3 {
                        return Err(());
                    }
                    let saved = self.next_reg;
                    let r_cond = self.alloc_reg();
                    self.emit_expr(&args[0], r_cond)?;
                    let jf_pc = self.code.len();
                    self.code.push(Op::JumpIfFalse(r_cond, 0));
                    self.next_reg = saved;
                    self.emit_expr(&args[1], dst)?;
                    let jmp_pc = self.code.len();
                    self.code.push(Op::Jump(0));
                    let else_pc = self.code.len();
                    self.code[jf_pc] = Op::JumpIfFalse(r_cond, (else_pc as i32) - (jf_pc as i32));
                    if let Some(else_f) = args.get(2) {
                        self.emit_expr(else_f, dst)?;
                    } else {
                        let ci = self.add_const(Value::nil());
                        self.code.push(Op::LoadConst(dst, ci));
                    }
                    let end_pc = self.code.len();
                    self.code[jmp_pc] = Op::Jump((end_pc as i32) - (jmp_pc as i32));
                    return Ok(());
                }
                "when" => {
                    if args.is_empty() {
                        return Err(());
                    }
                    let saved = self.next_reg;
                    let r_cond = self.alloc_reg();
                    self.emit_expr(&args[0], r_cond)?;
                    let jf_pc = self.code.len();
                    self.code.push(Op::JumpIfFalse(r_cond, 0));
                    self.next_reg = saved;
                    self.emit_do(&args[1..], dst)?;
                    let jmp_pc = self.code.len();
                    self.code.push(Op::Jump(0));
                    let else_pc = self.code.len();
                    self.code[jf_pc] = Op::JumpIfFalse(r_cond, (else_pc as i32) - (jf_pc as i32));
                    let ci = self.add_const(Value::nil());
                    self.code.push(Op::LoadConst(dst, ci));
                    let end_pc = self.code.len();
                    self.code[jmp_pc] = Op::Jump((end_pc as i32) - (jmp_pc as i32));
                    return Ok(());
                }
                "cond" => {
                    if args.len() % 2 != 0 {
                        return Err(());
                    }
                    let mut end_jumps = Vec::new();
                    let mut i = 0;
                    while i < args.len() {
                        let test = &args[i];
                        let body = &args[i + 1];
                        let is_else = test.as_atom().map(|a| atom_name(a) == "else").unwrap_or(false)
                            || test.as_bool() == Some(true);
                        if is_else {
                            self.emit_expr(body, dst)?;
                            let end_pc = self.code.len();
                            for jpc in end_jumps {
                                self.code[jpc] = Op::Jump((end_pc as i32) - (jpc as i32));
                            }
                            return Ok(());
                        }
                        let saved = self.next_reg;
                        let r_t = self.alloc_reg();
                        self.emit_expr(test, r_t)?;
                        let jf_pc = self.code.len();
                        self.code.push(Op::JumpIfFalse(r_t, 0));
                        self.next_reg = saved;
                        self.emit_expr(body, dst)?;
                        end_jumps.push(self.code.len());
                        self.code.push(Op::Jump(0));
                        let next_pc = self.code.len();
                        self.code[jf_pc] = Op::JumpIfFalse(r_t, (next_pc as i32) - (jf_pc as i32));
                        i += 2;
                    }
                    let ci = self.add_const(Value::nil());
                    self.code.push(Op::LoadConst(dst, ci));
                    let end_pc = self.code.len();
                    for jpc in end_jumps {
                        self.code[jpc] = Op::Jump((end_pc as i32) - (jpc as i32));
                    }
                    return Ok(());
                }
                "or" => {
                    if args.is_empty() {
                        let ci = self.add_const(Value::nil());
                        self.code.push(Op::LoadConst(dst, ci));
                        return Ok(());
                    }
                    let mut end_jumps = Vec::new();
                    for a in &args[..args.len() - 1] {
                        self.emit_expr(a, dst)?;
                        end_jumps.push(self.code.len());
                        self.code.push(Op::JumpIfTrue(dst, 0));
                    }
                    self.emit_expr(&args[args.len() - 1], dst)?;
                    let end_pc = self.code.len();
                    for jpc in end_jumps {
                        self.code[jpc] = Op::JumpIfTrue(dst, (end_pc as i32) - (jpc as i32));
                    }
                    return Ok(());
                }
                "and" => {
                    if args.is_empty() {
                        let ci = self.add_const(Value::bool(true));
                        self.code.push(Op::LoadConst(dst, ci));
                        return Ok(());
                    }
                    let mut end_jumps = Vec::new();
                    for a in &args[..args.len() - 1] {
                        self.emit_expr(a, dst)?;
                        end_jumps.push(self.code.len());
                        self.code.push(Op::JumpIfFalse(dst, 0));
                    }
                    self.emit_expr(&args[args.len() - 1], dst)?;
                    let end_pc = self.code.len();
                    for jpc in end_jumps {
                        self.code[jpc] = Op::JumpIfFalse(dst, (end_pc as i32) - (jpc as i32));
                    }
                    return Ok(());
                }
                "let" | "let*" => {
                    if args.is_empty() {
                        return Err(());
                    }
                    let binds = match args[0].as_heap() {
                        Some(h) => match &h.payload {
                            HeapPayload::Vec(v) => v.clone(),
                            _ => return Err(()),
                        },
                        None => return Err(()),
                    };
                    if binds.len() % 2 != 0 {
                        return Err(());
                    }
                    let saved = self.next_reg;
                    self.locals.push(HashMap::new());
                    let mut i = 0;
                    while i < binds.len() {
                        let pat = &binds[i];
                        let init = &binds[i + 1];
                        let r = self.alloc_reg();
                        self.emit_expr(init, r)?;
                        self.bind_pattern(pat, r)?;
                        i += 2;
                    }
                    let res = self.emit_do(&args[1..], dst);
                    self.locals.pop();
                    self.next_reg = saved;
                    return res;
                }
                "loop" | "loop*" => {
                    if args.is_empty() {
                        return Err(());
                    }
                    let binds = match args[0].as_heap() {
                        Some(h) => match &h.payload {
                            HeapPayload::Vec(v) => v.clone(),
                            _ => return Err(()),
                        },
                        None => return Err(()),
                    };
                    if binds.len() % 2 != 0 {
                        return Err(());
                    }
                    let saved = self.next_reg;
                    self.locals.push(HashMap::new());
                    let mut loop_regs = Vec::with_capacity(binds.len() / 2);
                    let mut i = 0;
                    while i < binds.len() {
                        let bsym = binds[i].as_symbol().ok_or(())?;
                        let r = self.alloc_reg();
                        self.emit_expr(&binds[i + 1], r)?;
                        self.locals.last_mut().unwrap().insert(bsym, r);
                        loop_regs.push(r);
                        i += 2;
                    }
                    let loop_pc = self.code.len();
                    self.loop_stack.push((loop_pc, loop_regs));
                    let res = self.emit_do(&args[1..], dst);
                    self.loop_stack.pop();
                    self.locals.pop();
                    self.next_reg = saved;
                    return res;
                }
                "recur" => {
                    let (loop_pc, bind_regs) = self.loop_stack.last().cloned().ok_or(())?;
                    if args.len() != bind_regs.len() {
                        return Err(());
                    }
                    let saved = self.next_reg;
                    let mut tmps = Vec::with_capacity(args.len());
                    for a in args {
                        let t = self.alloc_reg();
                        self.emit_expr(a, t)?;
                        tmps.push(t);
                    }
                    for (t, br) in tmps.into_iter().zip(bind_regs.into_iter()) {
                        self.code.push(Op::MoveConsume(br, t));
                    }
                    self.next_reg = saved;
                    let pc = self.code.len();
                    self.code.push(Op::Jump((loop_pc as i32) - (pc as i32)));
                    return Ok(());
                }
                "deref" => {
                    if args.len() != 1 {
                        return Err(());
                    }
                    if let Some(asym) = args[0].as_symbol() {
                        if self.lookup_local(asym).is_none() {
                            if let Some(val) = self.resolve_var_in_def_ns(asym) {
                                if val.is_atom_ref() && !val.is_special_deref() {
                                    let ci = self.add_const(val);
                                    self.code.push(Op::DerefConst(dst, ci));
                                    return Ok(());
                                }
                            }
                        }
                    }
                    let saved = self.next_reg;
                    let r = self.alloc_reg();
                    self.emit_expr(&args[0], r)?;
                    self.code.push(Op::Deref(dst, r));
                    self.next_reg = saved;
                    return Ok(());
                }
                // Fast-path pure builtins compiled directly to single VM opcodes
                "not" if args.len() == 1 => return self.emit_unary(args, dst, Op::Not),
                "nil?" if args.len() == 1 => return self.emit_unary(args, dst, Op::IsNil),
                "reduced" if args.len() == 1 => return self.emit_unary(args, dst, Op::Reduced),
                "contains?" if args.len() == 2 => return self.emit_binary_ro(args, dst, Op::Contains),
                "some?" if args.len() == 1 => return self.emit_unary(args, dst, Op::IsSome),
                "keyword?" if args.len() == 1 => return self.emit_unary(args, dst, Op::IsKeyword),
                "string?" if args.len() == 1 => return self.emit_unary(args, dst, Op::IsString),
                "symbol?" if args.len() == 1 => return self.emit_unary(args, dst, Op::IsSymbol),
                "vector?" if args.len() == 1 => return self.emit_unary(args, dst, Op::IsVec),
                "map?" if args.len() == 1 => return self.emit_unary(args, dst, Op::IsMap),
                "int?" | "integer?" if args.len() == 1 => return self.emit_unary(args, dst, Op::IsInt),
                "keyword" if args.len() == 1 => return self.emit_unary(args, dst, Op::Keyword),
                "reset!" if args.len() == 2 => return self.emit_binary(args, dst, Op::ResetAtom),
                "empty?" if args.len() == 1 => return self.emit_unary(args, dst, Op::IsEmpty),
                "pos?" if args.len() == 1 => return self.emit_unary(args, dst, Op::IsPos),
                "boolean" if args.len() == 1 => return self.emit_unary(args, dst, Op::ToBool),
                "seq" if args.len() == 1 => return self.emit_unary(args, dst, Op::Seq),
                "not-empty" if args.len() == 1 => return self.emit_unary(args, dst, Op::NotEmpty),
                "count" if args.len() == 1 => return self.emit_unary(args, dst, Op::Count),
                "first" if args.len() == 1 => return self.emit_unary(args, dst, Op::First),
                "second" if args.len() == 1 => return self.emit_unary(args, dst, Op::Second),
                "vec" if args.len() == 1 => return self.emit_unary(args, dst, Op::ToVec),
                "name" if args.len() == 1 => return self.emit_unary(args, dst, Op::Name),
                "String/length" | "ec.str/length" if args.len() == 1 => return self.emit_unary(args, dst, Op::StrLen),
                "String/downcase" | "ec.str/downcase" if args.len() == 1 => return self.emit_unary(args, dst, Op::StrDowncase),
                "String/upcase" | "ec.str/upcase" if args.len() == 1 => return self.emit_unary(args, dst, Op::StrUpcase),

                "inc" if args.len() == 1 => return self.emit_unary(args, dst, Op::Inc),
                "dec" if args.len() == 1 => return self.emit_unary(args, dst, Op::Dec),
                "+" if args.len() == 2 => {
                    if args[1].as_int() == Some(1) {
                        return self.emit_unary(&args[..1], dst, Op::Inc);
                    }
                    if args[0].as_int() == Some(1) {
                        return self.emit_unary(&args[1..2], dst, Op::Inc);
                    }
                    return self.emit_binary_ro(args, dst, Op::Add);
                }
                "-" if args.len() == 2 => {
                    if args[1].as_int() == Some(1) {
                        return self.emit_unary(&args[..1], dst, Op::Dec);
                    }
                    return self.emit_binary_ro(args, dst, Op::Sub);
                }
                // Zero-overhead inline register loop fusion for higher-order combinators!
                comb @ ("mapv" | "filterv" | "keep" | "every?" | "some")
                    if args.len() == 2 && try_parse_inline_lambda(&args[0], 1).is_some() => {
                    if let Some((params, body)) = try_parse_inline_lambda(&args[0], 1) {
                        let saved = self.next_reg;
                        let r_coll = self.alloc_reg();
                        let r_len = self.alloc_reg();
                        let r_i = self.alloc_reg();
                        let r_cond = self.alloc_reg();
                        let r_x = self.alloc_reg();
                        let r_res = self.alloc_reg();
                        let r_acc = self.alloc_reg();

                        self.emit_expr(&args[1], r_coll)?;
                        self.code.push(Op::ToVec(r_coll, r_coll));
                        self.code.push(Op::Count(r_len, r_coll));
                        let c0 = self.add_const(Value::int(0));
                        self.code.push(Op::LoadConst(r_i, c0));
                        match comb {
                            "every?" => {
                                let ct = self.add_const(Value::bool(true));
                                self.code.push(Op::LoadConst(r_acc, ct));
                            }
                            "some" => {
                                let cn = self.add_const(Value::nil());
                                self.code.push(Op::LoadConst(r_acc, cn));
                            }
                            "mapv" => {
                                self.code.push(Op::MakeVecWithCap(r_acc, r_len));
                            }
                            _ => {
                                self.code.push(Op::MakeVec(r_acc, r_acc, 0));
                            }
                        }

                        let loop_pc = self.code.len();
                        self.code.push(Op::Lt(r_cond, r_i, r_len));
                        let exit_jpc = self.code.len();
                        self.code.push(Op::JumpIfFalse(r_cond, 0));

                        let expanded_body = self.expand_inline_body(&body)?;
                        self.code.push(Op::Nth(r_x, r_coll, r_i));
                        self.locals.push(HashMap::new());
                        let bind_ok = self.bind_pattern(&params[0], r_x);
                        let body_ok = if bind_ok.is_ok() { self.emit_do(&expanded_body, r_res) } else { Err(()) };
                        self.locals.pop();
                        bind_ok?;
                        body_ok?;

                        let mut early_exits = Vec::new();
                        match comb {
                            "mapv" => {
                                self.code.push(Op::ConjMove(r_acc, r_acc, r_res));
                            }
                            "filterv" => {
                                let skip_jpc = self.code.len();
                                self.code.push(Op::JumpIfFalse(r_res, 0));
                                self.code.push(Op::ConjMove(r_acc, r_acc, r_x));
                                let after = self.code.len();
                                self.code[skip_jpc] = Op::JumpIfFalse(r_res, (after as i32) - (skip_jpc as i32));
                            }
                            "keep" => {
                                let r_ok = self.alloc_reg();
                                self.code.push(Op::IsSome(r_ok, r_res));
                                let skip_jpc = self.code.len();
                                self.code.push(Op::JumpIfFalse(r_ok, 0));
                                self.code.push(Op::ConjMove(r_acc, r_acc, r_res));
                                let after = self.code.len();
                                self.code[skip_jpc] = Op::JumpIfFalse(r_ok, (after as i32) - (skip_jpc as i32));
                            }
                            "every?" => {
                                let cont_jpc = self.code.len();
                                self.code.push(Op::JumpIfTrue(r_res, 0));
                                let cf = self.add_const(Value::bool(false));
                                self.code.push(Op::LoadConst(r_acc, cf));
                                early_exits.push(self.code.len());
                                self.code.push(Op::Jump(0));
                                let after = self.code.len();
                                self.code[cont_jpc] = Op::JumpIfTrue(r_res, (after as i32) - (cont_jpc as i32));
                            }
                            "some" => {
                                let cont_jpc = self.code.len();
                                self.code.push(Op::JumpIfFalse(r_res, 0));
                                self.code.push(Op::Move(r_acc, r_res));
                                early_exits.push(self.code.len());
                                self.code.push(Op::Jump(0));
                                let after = self.code.len();
                                self.code[cont_jpc] = Op::JumpIfFalse(r_res, (after as i32) - (cont_jpc as i32));
                            }
                            _ => unreachable!(),
                        }

                        self.code.push(Op::Inc(r_i, r_i));
                        let back_pc = self.code.len();
                        self.code.push(Op::Jump((loop_pc as i32) - (back_pc as i32)));

                        let end_pc = self.code.len();
                        self.code[exit_jpc] = Op::JumpIfFalse(r_cond, (end_pc as i32) - (exit_jpc as i32));
                        for ej in early_exits {
                            self.code[ej] = Op::Jump((end_pc as i32) - (ej as i32));
                        }
                        self.code.push(Op::Move(dst, r_acc));
                        self.next_reg = saved;
                        return Ok(());
                    }
                }
                "reduce" if args.len() == 3 && try_parse_inline_lambda(&args[0], 2).is_some() => {
                    if let Some((params, body)) = try_parse_inline_lambda(&args[0], 2) {
                        let saved = self.next_reg;
                        let r_acc = self.alloc_reg();
                        let r_coll = self.alloc_reg();
                        let r_len = self.alloc_reg();
                        let r_i = self.alloc_reg();
                        let r_cond = self.alloc_reg();
                        let r_x = self.alloc_reg();
                        let r_next = self.alloc_reg();
                        let r_red = self.alloc_reg();

                        self.emit_expr(&args[1], r_acc)?;
                        self.emit_expr(&args[2], r_coll)?;
                        self.code.push(Op::ToVec(r_coll, r_coll));
                        self.code.push(Op::Count(r_len, r_coll));
                        let c0 = self.add_const(Value::int(0));
                        self.code.push(Op::LoadConst(r_i, c0));

                        let loop_pc = self.code.len();
                        self.code.push(Op::Lt(r_cond, r_i, r_len));
                        let exit_jpc = self.code.len();
                        self.code.push(Op::JumpIfFalse(r_cond, 0));

                        let expanded_body = self.expand_inline_body(&body)?;
                        self.code.push(Op::Nth(r_x, r_coll, r_i));
                        self.locals.push(HashMap::new());
                        let b1 = self.bind_pattern(&params[0], r_acc);
                        let b2 = if b1.is_ok() { self.bind_pattern(&params[1], r_x) } else { Err(()) };
                        let bok = if b2.is_ok() { self.emit_do(&expanded_body, r_next) } else { Err(()) };
                        self.locals.pop();
                        b1?;
                        b2?;
                        bok?;

                        self.code.push(Op::IsReduced(r_red, r_next));
                        let not_red_jpc = self.code.len();
                        self.code.push(Op::JumpIfFalse(r_red, 0));
                        self.code.push(Op::UnwrapReduced(r_acc, r_next));
                        let red_exit_jpc = self.code.len();
                        self.code.push(Op::Jump(0));

                        let cont_pc = self.code.len();
                        self.code[not_red_jpc] = Op::JumpIfFalse(r_red, (cont_pc as i32) - (not_red_jpc as i32));
                        self.code.push(Op::Move(r_acc, r_next));
                        self.code.push(Op::Inc(r_i, r_i));
                        let back_pc = self.code.len();
                        self.code.push(Op::Jump((loop_pc as i32) - (back_pc as i32)));

                        let end_pc = self.code.len();
                        self.code[exit_jpc] = Op::JumpIfFalse(r_cond, (end_pc as i32) - (exit_jpc as i32));
                        self.code[red_exit_jpc] = Op::Jump((end_pc as i32) - (red_exit_jpc as i32));
                        self.code.push(Op::Move(dst, r_acc));
                        self.next_reg = saved;
                        return Ok(());
                    }
                }
                "*" if args.len() == 2 => return self.emit_binary_ro(args, dst, Op::Mul),
                "bit-and" if args.len() == 2 => return self.emit_binary_ro(args, dst, Op::BitAnd),
                "bit-or" if args.len() == 2 => return self.emit_binary_ro(args, dst, Op::BitOr),
                "bit-xor" if args.len() == 2 => return self.emit_binary_ro(args, dst, Op::BitXor),
                "bit-shift-left" if args.len() == 2 => return self.emit_binary_ro(args, dst, Op::BitShl),
                "bit-shift-right" if args.len() == 2 => return self.emit_binary_ro(args, dst, Op::BitShr),
                "quot" if args.len() == 2 => return self.emit_binary_ro(args, dst, Op::Quot),
                "rem" if args.len() == 2 => return self.emit_binary_ro(args, dst, Op::Rem),
                "<" if args.len() == 2 => return self.emit_binary_ro(args, dst, Op::Lt),
                "<=" if args.len() == 2 => return self.emit_binary_ro(args, dst, Op::Le),
                ">" if args.len() == 2 => return self.emit_binary_ro(args, dst, Op::Gt),
                ">=" if args.len() == 2 => return self.emit_binary_ro(args, dst, Op::Ge),
                "=" if args.len() == 2 => return self.emit_binary_ro(args, dst, Op::Eq),
                "not=" if args.len() == 2 => return self.emit_binary_ro(args, dst, Op::Neq),
                "identical?" if args.len() == 2 => return self.emit_binary_ro(args, dst, Op::Identical),
                "index-of" | "String/index_of" | "clojure.string/index-of" | "ec.str/index-of" if args.len() == 2 => {
                    return self.emit_binary_ro(args, dst, Op::StrIndexOf)
                }
                "subvec" if args.len() == 2 => return self.emit_binary_ro(args, dst, Op::Subvec),
                "subvec" if args.len() == 3 => {
                    let saved = self.next_reg;
                    let r0 = self.alloc_reg();
                    let r1 = self.alloc_reg();
                    let r2 = self.alloc_reg();
                    self.emit_expr(&args[0], r0)?;
                    self.emit_expr(&args[1], r1)?;
                    self.emit_expr(&args[2], r2)?;
                    self.code.push(Op::SubvecEnd(dst, r0, r1, r2));
                    self.next_reg = saved;
                    return Ok(());
                }
                "dissoc" if args.len() >= 2 => {
                    let saved = self.next_reg;
                    let cur = self.alloc_reg();
                    let rk = self.alloc_reg();
                    self.emit_expr(&args[0], cur)?;
                    let kcount = args.len() - 1;
                    for ki in 0..kcount {
                        self.emit_expr(&args[1 + ki], rk)?;
                        let target = if ki + 1 == kcount { dst } else { cur };
                        self.code.push(Op::Dissoc(target, cur, rk));
                    }
                    self.next_reg = saved;
                    return Ok(());
                }
                "max" if args.len() == 2 => return self.emit_binary_ro(args, dst, Op::Max),
                "min" if args.len() == 2 => return self.emit_binary_ro(args, dst, Op::Min),
                "conj" if args.len() == 2 => return self.emit_binary(args, dst, Op::ConjMove),
                // Explicit nth must signal bounds errors. Reserve unchecked Op::Nth
                // for destructuring (nil padding) and bounded compiler loops.
                "starts-with?" | "String/starts_with?" | "ec.str/starts-with?" if args.len() == 2 => {
                    return self.emit_binary_ro(args, dst, Op::StrStartsWith)
                }
                // StrSplit treats its separator as text. A regex separator must
                // reach the generic builtin, or tier-up changes the result.
                "String/split" if args.len() == 2 && args[1].as_str_owned().is_some() => {
                    return self.emit_binary_ro(args, dst, Op::StrSplit)
                }
                "ec.str/split" if args.len() == 2 && args[1].as_str_owned().is_some() => {
                    return self.emit_binary_ro(args, dst, Op::StrSplit)
                }
                "String/slice" | "ec.str/slice" if args.len() == 2 => {
                    return self.emit_binary_ro(args, dst, Op::StrSlice2)
                }
                "String/slice" | "ec.str/slice" if args.len() == 3 => {
                    let saved = self.next_reg;
                    let r0 = self.alloc_reg();
                    let r1 = self.alloc_reg();
                    let r2 = self.alloc_reg();
                    self.emit_expr(&args[0], r0)?;
                    self.emit_expr(&args[1], r1)?;
                    self.emit_expr(&args[2], r2)?;
                    self.code.push(Op::StrSlice3(dst, r0, r1, r2));
                    self.next_reg = saved;
                    return Ok(());
                }
                "max" if args.len() > 2 => {
                    let saved = self.next_reg;
                    let r_acc = self.alloc_reg();
                    let r_tmp = self.alloc_reg();
                    self.emit_expr(&args[0], r_acc)?;
                    for a in &args[1..] {
                        self.emit_expr(a, r_tmp)?;
                        self.code.push(Op::Max(r_acc, r_acc, r_tmp));
                    }
                    if r_acc != dst {
                        self.code.push(Op::Move(dst, r_acc));
                    }
                    self.next_reg = saved;
                    return Ok(());
                }
                "get" if args.len() == 2 => {
                    if let Some(ka) = args[1].as_atom() {
                        let saved = self.next_reg;
                        let r_map = self.emit_read_reg(&args[0])?;
                        self.code.push(Op::GetKw(dst, r_map, ka.0));
                        self.next_reg = saved;
                        return Ok(());
                    }
                    return self.emit_binary_ro(args, dst, Op::MapGet);
                }
                "get" if args.len() == 3 => {
                    if let Some(ka) = args[1].as_atom() {
                        let saved = self.next_reg;
                        let r_map = self.emit_read_reg(&args[0])?;
                        let r_def = self.emit_read_reg(&args[2])?;
                        self.code.push(Op::GetKwDefault(dst, r_map, ka.0, r_def));
                        self.next_reg = saved;
                        return Ok(());
                    }
                    let saved = self.next_reg;
                    let r0 = self.emit_read_reg(&args[0])?;
                    let r1 = self.emit_read_reg(&args[1])?;
                    let r2 = self.emit_read_reg(&args[2])?;
                    self.code.push(Op::MapGetDefault(dst, r0, r1, r2));
                    self.next_reg = saved;
                    return Ok(());
                }
                "assoc" if args.len() >= 3 && args.len() % 2 == 1 => {
                    let saved = self.next_reg;
                    let cur = self.alloc_reg();
                    let rk = self.alloc_reg();
                    let rv = self.alloc_reg();
                    self.emit_expr(&args[0], cur)?;
                    let pairs = (args.len() - 1) / 2;
                    for pi in 0..pairs {
                        self.emit_expr(&args[1 + pi * 2], rk)?;
                        self.emit_expr(&args[2 + pi * 2], rv)?;
                        let target = if pi + 1 == pairs { dst } else { cur };
                        self.code.push(Op::Assoc(target, cur, rk, rv));
                    }
                    self.next_reg = saved;
                    return Ok(());
                }
                "get-in" if args.len() == 2 => {
                    if let Some(HeapPayload::Vec(path_items)) = args[1].as_heap().map(|h| &h.payload) {
                        let all_lit = !path_items.is_empty()
                            && path_items.len() <= 8
                            && path_items.iter().all(|p| {
                                p.as_atom().is_some()
                                    || p.as_int().is_some()
                                    || p.as_str(&mut [0u8; 5]).is_some()
                            });
                        if all_lit {
                            let saved = self.next_reg;
                            let cur = self.alloc_reg();
                            let rk = self.alloc_reg();
                            self.emit_expr(&args[0], cur)?;
                            for (pi, item) in path_items.iter().enumerate() {
                                let target = if pi + 1 == path_items.len() { dst } else { cur };
                                if let Some(aid) = item.as_atom() {
                                    self.code.push(Op::GetKw(target, cur, aid.0));
                                } else {
                                    let ci = self.add_const(item.clone());
                                    self.code.push(Op::LoadConst(rk, ci));
                                    self.code.push(Op::MapGet(target, cur, rk));
                                }
                            }
                            self.next_reg = saved;
                            return Ok(());
                        }
                    }
                }
                "str" => {
                    if args.len() > 255 {
                        return Err(());
                    }
                    let saved = self.next_reg;
                    let base = self.next_reg;
                    for _ in 0..args.len() {
                        self.alloc_reg();
                    }
                    for (i, a) in args.iter().enumerate() {
                        self.emit_expr(a, base + i as u16)?;
                    }
                    self.code.push(Op::Str(dst, base, args.len() as u8));
                    self.next_reg = saved;
                    return Ok(());
                }
                "case" if args.len() >= 2 => {
                    // (case expr k1 v1 k2 v2 ... [default])
                    let saved = self.next_reg;
                    let r_val = self.alloc_reg();
                    let r_k = self.alloc_reg();
                    let r_eq = self.alloc_reg();
                    self.emit_expr(&args[0], r_val)?;
                    let has_default = args.len() % 2 == 0;
                    let pair_count = (args.len() - 1 - if has_default { 1 } else { 0 }) / 2;
                    let mut end_jumps = Vec::with_capacity(pair_count);
                    for pi in 0..pair_count {
                        let test_datum = &args[1 + pi * 2];
                        let body_expr = &args[2 + pi * 2];
                        // Test datum may be a single constant or a list of constants `(a b c)`
                        let mut match_jumps = Vec::new();
                        if matches!(test_datum.as_heap().map(|h| &h.payload), Some(HeapPayload::Cons(_, _))) {
                            let mut cur = test_datum.clone();
                            while let Some(HeapPayload::Cons(hd, tl)) = cur.as_heap().map(|h| &h.payload) {
                                let ci = self.add_const(hd.clone());
                                self.code.push(Op::LoadConst(r_k, ci));
                                self.code.push(Op::Eq(r_eq, r_val, r_k));
                                match_jumps.push(self.code.len());
                                self.code.push(Op::JumpIfTrue(r_eq, 0));
                                cur = tl.clone();
                            }
                            let skip_jpc = self.code.len();
                            self.code.push(Op::Jump(0));
                            let body_pc = self.code.len();
                            for mj in match_jumps {
                                self.code[mj] = Op::JumpIfTrue(r_eq, (body_pc as i32) - (mj as i32));
                            }
                            self.emit_expr(body_expr, dst)?;
                            end_jumps.push(self.code.len());
                            self.code.push(Op::Jump(0));
                            let next_pc = self.code.len();
                            self.code[skip_jpc] = Op::Jump((next_pc as i32) - (skip_jpc as i32));
                        } else {
                            let ci = self.add_const(test_datum.clone());
                            self.code.push(Op::LoadConst(r_k, ci));
                            self.code.push(Op::Eq(r_eq, r_val, r_k));
                            let skip_jpc = self.code.len();
                            self.code.push(Op::JumpIfFalse(r_eq, 0));
                            self.emit_expr(body_expr, dst)?;
                            end_jumps.push(self.code.len());
                            self.code.push(Op::Jump(0));
                            let next_pc = self.code.len();
                            self.code[skip_jpc] = Op::JumpIfFalse(r_eq, (next_pc as i32) - (skip_jpc as i32));
                        }
                    }
                    if has_default {
                        self.emit_expr(&args[args.len() - 1], dst)?;
                    } else {
                        let msg_ci = self.add_const(Value::string("No matching clause"));
                        self.code.push(Op::LoadConst(r_k, msg_ci));
                        self.code.push(Op::Throw(r_k));
                    }
                    let end_pc = self.code.len();
                    for ej in end_jumps {
                        self.code[ej] = Op::Jump((end_pc as i32) - (ej as i32));
                    }
                    self.next_reg = saved;
                    return Ok(());
                }
                "throw" => {
                    if args.len() != 1 {
                        return self.bail("throw-arity");
                    }
                    let saved = self.next_reg;
                    let r_ex = self.alloc_reg();
                    self.emit_expr(&args[0], r_ex)?;
                    self.code.push(Op::Throw(r_ex));
                    self.next_reg = saved;
                    return Ok(());
                }
                "try" => {
                    // Compile `(try body... (catch [Type] e handler...)? (finally cleanup...)?)`.
                    let mut body_forms = Vec::new();
                    let mut catch_clause: Option<(AtomId, Vec<Value>)> = None;
                    let mut finally_forms: Option<Vec<Value>> = None;
                    for a in args {
                        if let Some(items) = list_to_vec(a) {
                            if let Some(head_s) = items.first().and_then(|v| v.as_symbol()) {
                                let hn = atom_name(head_s);
                                if hn == "finally" {
                                    if finally_forms.is_some() {
                                        return self.bail("try-multi-finally");
                                    }
                                    finally_forms = Some(items[1..].to_vec());
                                    continue;
                                }
                                if hn == "catch" {
                                    if catch_clause.is_some() {
                                        return self.bail("try-multi-catch");
                                    }
                                    if items.len() >= 4
                                        && items[1]
                                            .as_symbol()
                                            .map(|s| atom_name(s).chars().next().map(|c| c.is_uppercase()).unwrap_or(false))
                                            .unwrap_or(false)
                                        && items[2].as_symbol().is_some()
                                    {
                                        catch_clause = Some((items[2].as_symbol().unwrap(), items[3..].to_vec()));
                                    } else if items.len() >= 3 {
                                        if let Some(vs) = items[1].as_symbol() {
                                            catch_clause = Some((vs, items[2..].to_vec()));
                                        } else if items.len() >= 4 {
                                            if let Some(vs) = items[2].as_symbol() {
                                                catch_clause = Some((vs, items[3..].to_vec()));
                                            }
                                        }
                                    }
                                    if catch_clause.is_none() {
                                        return self.bail("try-malformed-catch");
                                    }
                                    continue;
                                }
                            }
                        }
                        body_forms.push(a.clone());
                    }
                    let saved = self.next_reg;
                    let emit_try_catch = |this: &mut Self, dst_r: u16| -> Result<(), ()> {
                        let Some((ex_sym, ref catch_body)) = catch_clause else {
                            return this.emit_do(&body_forms, dst_r);
                        };
                        let s0 = this.next_reg;
                        let r_ex = this.alloc_reg();
                        let push_pc = this.code.len();
                        this.code.push(Op::TryPush(0, r_ex));
                        let saved_loops = std::mem::take(&mut this.loop_stack);
                        let body_res = this.emit_do(&body_forms, dst_r);
                        this.loop_stack = saved_loops;
                        body_res?;
                        this.code.push(Op::TryPop);
                        let skip_catch_pc = this.code.len();
                        this.code.push(Op::Jump(0));
                        let catch_pc = this.code.len();
                        this.code[push_pc] = Op::TryPush((catch_pc as i32) - (push_pc as i32), r_ex);
                        this.locals.push(HashMap::new());
                        if atom_name(ex_sym) != "_" {
                            this.locals.last_mut().unwrap().insert(ex_sym, r_ex);
                        }
                        let catch_res = this.emit_do(catch_body, dst_r);
                        this.locals.pop();
                        catch_res?;
                        let end_pc = this.code.len();
                        this.code[skip_catch_pc] = Op::Jump((end_pc as i32) - (skip_catch_pc as i32));
                        this.next_reg = s0;
                        Ok(())
                    };
                    if let Some(fin_body) = finally_forms {
                        let r_fin_ex = self.alloc_reg();
                        let r_fin_discard = self.alloc_reg();
                        let fin_push_pc = self.code.len();
                        self.code.push(Op::TryPush(0, r_fin_ex));
                        let saved_loops = std::mem::take(&mut self.loop_stack);
                        let inner_res = emit_try_catch(self, dst);
                        self.loop_stack = saved_loops;
                        inner_res?;
                        self.code.push(Op::TryPop);
                        if !fin_body.is_empty() {
                            self.emit_do(&fin_body, r_fin_discard)?;
                        }
                        let skip_fin_err_pc = self.code.len();
                        self.code.push(Op::Jump(0));
                        let fin_err_pc = self.code.len();
                        self.code[fin_push_pc] = Op::TryPush((fin_err_pc as i32) - (fin_push_pc as i32), r_fin_ex);
                        if !fin_body.is_empty() {
                            self.emit_do(&fin_body, r_fin_discard)?;
                        }
                        self.code.push(Op::Throw(r_fin_ex));
                        let end_pc = self.code.len();
                        self.code[skip_fin_err_pc] = Op::Jump((end_pc as i32) - (skip_fin_err_pc as i32));
                    } else {
                        emit_try_catch(self, dst)?;
                    }
                    self.next_reg = saved;
                    return Ok(());
                }
                "fn" | "fn*" | "__anon_fn__" => {
                    let shorthand = short_name == "__anon_fn__";
                    let expanded;
                    let args = if shorthand {
                        expanded = crate::macro_eval::reader_fn_forms(args, u8::MAX as usize).ok_or(())?;
                        &expanded[..]
                    } else {
                        args
                    };
                    // Compile inner (fn ...) into a registered UserFn:
                    //   - Zero-capture lambdas become a zero-alloc constant `Value::closure(fid, ...)`
                    //     which auto-promotes to Tier-0 bytecode & Tier-1 x86_64 JIT!
                    //   - Capturing lambdas emit `Op::MakeClosure` so the enclosing `defn` stays on Tier-0!
                    let mut ref_syms = HashSet::new();
                    for a in args {
                        collect_referenced_syms(a, &mut ref_syms);
                    }
                    let mut captures: Vec<(AtomId, u16)> = Vec::new();
                    let mut seen_caps: HashSet<AtomId> = HashSet::new();
                    for frame in self.locals.iter().rev() {
                        for (&sym, &reg) in frame.iter() {
                            if ref_syms.contains(&sym) && seen_caps.insert(sym) {
                                captures.push((sym, reg));
                            }
                        }
                    }
                    let empty_env = EnvFrame::default();
                    let base_env = self.captured_env.as_deref().unwrap_or(&empty_env);
                    let mut uf = self.rt.make_user_fn(None, args, base_env, false).map_err(|_| ())?;
                    uf.def_ns = self.def_ns.clone();
                    uf.def_ns_id = self.def_ns_id;
                    let arity = uf.clauses.first().map(|c| c.params.len() as u8).unwrap_or(0);
                    let fid = self.rt.push_user_fn(uf) as u32;
                    // The reader creates a fresh boxed function even without captures.
                    if !shorthand && captures.is_empty() && self.captured_env.is_none() {
                        let ci = self.add_const(Value::closure(fid, arity, Vec::new()));
                        self.code.push(Op::LoadConst(dst, ci));
                    } else if captures.len() <= 255 {
                        let saved = self.next_reg;
                        let base = self.next_reg;
                        let mut sym_vals = Vec::with_capacity(captures.len());
                        for (sym, src_reg) in &captures {
                            let r = self.alloc_reg();
                            self.code.push(Op::Move(r, *src_reg));
                            sym_vals.push(Value::symbol(&atom_name(*sym)));
                        }
                        let syms_ci = self.add_const(Value::vec(sym_vals));
                        self.code.push(Op::MakeClosure(dst, fid, syms_ci, base, captures.len() as u8));
                        self.next_reg = saved;
                    } else {
                        return Err(());
                    }
                    return Ok(());
                }
                // Unsupported special forms -> cleanly bail out to tree-walker fallback
                "def" | "defn" | "defn-" | "defmacro" | "defonce"
                | "catch" | "finally" | "ns" | "require"
                | "receive" | "case" | "defprotocol" | "defrecord" | "defmulti" | "defmethod" => {
                    return self.bail(format!("special-form:{}", eff_short_name));
                }
                _ => {
                    // Direct call to a known UserFn or first-class Value::Prim?
                    // Never bypass dynamic lookup (`binding`) for `^:dynamic` / `*earmuff*` vars.
                    if self.lookup_local(sym).is_none() && !self.is_dynamic_var(sym) {
                        if let Some(val) = self.resolve_var_in_def_ns(sym) {
                            if let Some((prim_atom, fast_id)) = val.as_prim() {
                                if args.len() > 255 {
                                    return Err(());
                                }
                                let saved = self.next_reg;
                                let base = self.next_reg;
                                for _ in 0..args.len() {
                                    self.alloc_reg();
                                }
                                for (i, a) in args.iter().enumerate() {
                                    self.emit_expr(a, base + i as u16)?;
                                }
                                if fast_id != 0 {
                                    self.code.push(Op::CallPrim(fast_id, dst, base, args.len() as u8));
                                } else {
                                    self.code.push(Op::CallBuiltin(prim_atom.0, dst, base, args.len() as u8));
                                }
                                self.next_reg = saved;
                                return Ok(());
                            }
                            if let Some(h) = val.as_heap() {
                                if let HeapPayload::Closure { func_id, .. } = &h.payload {
                                    if args.len() > 255 {
                                        return Err(());
                                    }
                                    let saved = self.next_reg;
                                    let base = self.next_reg;
                                    for _ in 0..args.len() {
                                        self.alloc_reg();
                                    }
                                    for (i, a) in args.iter().enumerate() {
                                        self.emit_expr(a, base + i as u16)?;
                                    }
                                    self.code.push(Op::CallUserFn(*func_id, dst, base, args.len() as u8));
                                    self.next_reg = saved;
                                    return Ok(());
                                }
                            }
                        }
                    }
                    // Inline lock-free linear ByteBuf opcodes (`ec.buf/*`)
                if full_name == "ec.buf/new" && args.len() == 1 {
                    let r_cap = self.alloc_reg();
                    self.emit_expr(&args[0], r_cap)?;
                    self.code.push(Op::BufNew(dst, r_cap));
                    return Ok(());
                }
                if full_name == "ec.buf/push!" && args.len() == 2 {
                    let r_b = self.alloc_reg();
                    let r_v = self.alloc_reg();
                    self.emit_expr(&args[0], r_b)?;
                    self.emit_expr(&args[1], r_v)?;
                    self.code.push(Op::BufPush(dst, r_b, r_v));
                    return Ok(());
                }
                if full_name == "ec.buf/push-u8!" && args.len() == 2 {
                    let r_b = self.alloc_reg();
                    let r_u = self.alloc_reg();
                    self.emit_expr(&args[0], r_b)?;
                    self.emit_expr(&args[1], r_u)?;
                    self.code.push(Op::BufPushU8(dst, r_b, r_u));
                    return Ok(());
                }
                if full_name == "ec.buf/freeze" && args.len() == 1 {
                    let r_b = self.alloc_reg();
                    self.emit_expr(&args[0], r_b)?;
                    self.code.push(Op::BufFreeze(dst, r_b));
                    return Ok(());
                }
                // Direct call to an eager native builtin or `ec.*` host primitive?
                    if self.lookup_local(sym).is_none()
                        && self.resolve_var_in_def_ns(sym).is_none()
                        && is_eager_vm_builtin(&full_name, short_name)
                    {
                        if args.len() > 255 {
                            return Err(());
                        }
                        let saved = self.next_reg;
                        let base = self.next_reg;
                        for _ in 0..args.len() {
                            self.alloc_reg();
                        }
                        for (i, a) in args.iter().enumerate() {
                            self.emit_expr(a, base + i as u16)?;
                        }
                        let fast_id = crate::macro_eval::fast_op_id(sym);
                        if fast_id != 0 {
                            self.code.push(Op::CallPrim(fast_id, dst, base, args.len() as u8));
                        } else {
                            self.code.push(Op::CallBuiltin(sym.0, dst, base, args.len() as u8));
                        }
                        self.next_reg = saved;
                        return Ok(());
                    }
                }
            }
        }

        // If head is a symbol that is neither a local nor a resolved var/closure,
        // it is a host/special builtin not directly in vm.rs — bail out cleanly to tree-walker!
        if let Some(sym) = head.as_symbol() {
            if self.lookup_local(sym).is_none() && self.resolve_var_in_def_ns(sym).is_none() {
                return self.bail(format!("unknown-call:{}", atom_name(sym)));
            }
        }
        self.emit_dynamic_call(head, args, dst, None)
    }

    fn emit_dynamic_call(
        &mut self,
        head: &Value,
        args: &[Value],
        dst: u16,
        fallback: Option<Value>,
    ) -> Result<(), ()> {
        if args.len() > 255 {
            return Err(());
        }
        let saved = self.next_reg;
        let r_fn = self.alloc_reg();
        self.emit_expr(head, r_fn)?;
        let base = self.next_reg;
        for _ in 0..args.len() {
            self.alloc_reg();
        }
        for (i, a) in args.iter().enumerate() {
            self.emit_expr(a, base + i as u16)?;
        }
        if let Some(other) = fallback {
            // CallBuiltin consumes its operands. Use a separate scratch
            // window so neither argument registers nor bindings are lost.
            // Put the fallback in the constant pool for the image shaker.
            let local = self.alloc_reg();
            let linked = self.alloc_reg();
            let arity = self.alloc_reg();
            let alt = self.add_const(other);
            let n = self.add_const(Value::int(args.len() as i64));
            self.code.push(Op::Move(local, r_fn));
            self.code.push(Op::LoadConst(linked, alt));
            self.code.push(Op::LoadConst(arity, n));
            self.code.push(Op::CallBuiltin(intern_atom("ec.vm/select-callee").0, r_fn, local, 3));
        }
        self.code.push(Op::CallDynamic(r_fn, dst, base, args.len() as u8));
        self.next_reg = saved;
        Ok(())
    }

    /// If `expr` is a local symbol, return its existing register directly (zero `Op::Move`,
    /// zero temp-register zombie refs that can defeat FBIP!); otherwise evaluate into a fresh temp.
    /// Safe for all read-only opcodes (which never consume or clear their source register).
    fn emit_read_reg(&mut self, expr: &Value) -> Result<u16, ()> {
        if let Some(sym) = expr.as_symbol() {
            if let Some(r) = self.lookup_local(sym) {
                return Ok(r);
            }
        }
        let r = self.alloc_reg();
        self.emit_expr(expr, r)?;
        Ok(r)
    }

    fn emit_unary<F: FnOnce(u16, u16) -> Op>(&mut self, args: &[Value], dst: u16, ctor: F) -> Result<(), ()> {
        let saved = self.next_reg;
        let r0 = self.emit_read_reg(&args[0])?;
        self.code.push(ctor(dst, r0));
        self.next_reg = saved;
        Ok(())
    }

    fn emit_binary_ro<F: FnOnce(u16, u16, u16) -> Op>(&mut self, args: &[Value], dst: u16, ctor: F) -> Result<(), ()> {
        let saved = self.next_reg;
        let r0 = self.emit_read_reg(&args[0])?;
        let r1 = self.emit_read_reg(&args[1])?;
        self.code.push(ctor(dst, r0, r1));
        self.next_reg = saved;
        Ok(())
    }

    fn emit_binary<F: FnOnce(u16, u16, u16) -> Op>(&mut self, args: &[Value], dst: u16, ctor: F) -> Result<(), ()> {
        let saved = self.next_reg;
        let r0 = self.alloc_reg();
        let r1 = self.alloc_reg();
        self.emit_expr(&args[0], r0)?;
        self.emit_expr(&args[1], r1)?;
        self.code.push(ctor(dst, r0, r1));
        self.next_reg = saved;
        Ok(())
    }
}

fn op_reads_reg(op: &Op, reg: u16) -> bool {
    match *op {
        Op::Move(_, s) | Op::MoveConsume(_, s) | Op::IsNil(_, s) | Op::IsSome(_, s)
        | Op::IsKeyword(_, s) | Op::IsEmpty(_, s) | Op::IsPos(_, s) | Op::ToBool(_, s)
        | Op::Seq(_, s) | Op::NotEmpty(_, s) | Op::Not(_, s)
        | Op::Count(_, s) | Op::First(_, s) | Op::Second(_, s)
        | Op::ToVec(_, s) | Op::Deref(_, s) | Op::Return(s)
        | Op::JumpIfFalse(s, _) | Op::JumpIfTrue(s, _)
        | Op::StrLen(_, s) | Op::StrDowncase(_, s) | Op::StrUpcase(_, s)
        | Op::Name(_, s) | Op::Keyword(_, s) | Op::IsString(_, s)
        | Op::IsSymbol(_, s) | Op::IsVec(_, s) | Op::IsMap(_, s) | Op::IsInt(_, s)
        | Op::GetKw(_, s, _) | Op::Reduced(_, s)
        | Op::IsReduced(_, s) | Op::UnwrapReduced(_, s)
        | Op::Inc(_, s) | Op::Dec(_, s) | Op::MakeVecWithCap(_, s) => s == reg,
        Op::Add(_, a, b) | Op::Sub(_, a, b) | Op::Mul(_, a, b)
        | Op::BitAnd(_, a, b) | Op::BitOr(_, a, b) | Op::BitXor(_, a, b)
        | Op::BitShl(_, a, b) | Op::BitShr(_, a, b) | Op::Quot(_, a, b) | Op::Rem(_, a, b)
        | Op::Max(_, a, b) | Op::Min(_, a, b)
        | Op::Lt(_, a, b) | Op::Le(_, a, b) | Op::Gt(_, a, b) | Op::Ge(_, a, b)
        | Op::Eq(_, a, b) | Op::Neq(_, a, b) | Op::Identical(_, a, b) | Op::MapGet(_, a, b)
        | Op::Conj(_, a, b) | Op::ConjMove(_, a, b) | Op::Nth(_, a, b)
        | Op::Dissoc(_, a, b) | Op::DissocMove(_, a, b)
        | Op::Subvec(_, a, b) | Op::StrIndexOf(_, a, b)
        | Op::StrStartsWith(_, a, b) | Op::StrSplit(_, a, b) | Op::StrSlice2(_, a, b)
        | Op::GetKwDefault(_, a, _, b) | Op::Contains(_, a, b)
        | Op::ResetAtom(_, a, b) => a == reg || b == reg,
        Op::Assoc(_, m, k, v) | Op::AssocMove(_, m, k, v)
        | Op::MapGetDefault(_, m, k, v) | Op::StrSlice3(_, m, k, v)
        | Op::SubvecEnd(_, m, k, v) => {
            m == reg || k == reg || v == reg
        }
        Op::MakeVec(_, base, n) | Op::MakeShapeMap(_, _, base, n)
        | Op::MakeClosure(_, _, _, base, n)
        | Op::Str(_, base, n) | Op::CallUserFn(_, _, base, n)
        | Op::CallBuiltin(_, _, base, n) | Op::CallPrim(_, _, base, n) => {
            reg >= base && reg < base + n as u16
        }
        Op::CallDynamic(f, _, base, n) => f == reg || (reg >= base && reg < base + n as u16),
        Op::MakeMap(_, base, pairs) => reg >= base && reg < base + (pairs as u16) * 2,
        Op::BufNew(_, s) | Op::BufFreeze(_, s) | Op::Throw(s) => s == reg,
        Op::BufPush(_, a, b) | Op::BufPushU8(_, a, b) => a == reg || b == reg,
        Op::LoadConst(..) | Op::LoadVar(..) | Op::DerefConst(..) | Op::Jump(..)
        | Op::TryPush(..) | Op::TryPop => false,
    }
}

/// Recognize a single-clause, non-variadic, non-guarded, non-recur `(fn [p...] body...)`
/// for zero-overhead inline register loop fusion in `mapv`/`filterv`/`keep`/`every?`/`some`/`reduce`.
fn try_parse_inline_lambda(expr: &Value, expected_arity: usize) -> Option<(Vec<Value>, Vec<Value>)> {
    let items = list_to_vec(expr)?;
    if items.len() < 3 {
        return None;
    }
    let head = items[0].as_symbol()?;
    let hname = atom_name(head);
    if hname != "fn" && hname != "fn*" {
        return None;
    }
    // Single-clause anonymous fn: second item must be the param vector `[p...]`
    let params = match items[1].as_heap().map(|h| &h.payload) {
        Some(HeapPayload::Vec(v)) => v.clone(),
        _ => return None,
    };
    if params.len() != expected_arity {
        return None;
    }
    // Reject variadic `&` or `:when` guard
    let amp = intern_atom("&");
    let when_kw = intern_atom("when");
    for p in &params {
        if p.as_symbol() == Some(amp) {
            return None;
        }
    }
    if items.get(2).and_then(|v| v.as_atom()) == Some(when_kw) {
        return None;
    }
    let body = items[2..].to_vec();
    // Reject if body contains `recur` (would target outer loop)
    let mut syms = HashSet::new();
    for b in &body {
        collect_referenced_syms(b, &mut syms);
    }
    if syms.contains(&intern_atom("recur")) {
        return None;
    }
    Some((params, body))
}

fn collect_referenced_syms(v: &Value, out: &mut HashSet<AtomId>) {
    if let Some(s) = v.as_symbol() {
        out.insert(s);
        return;
    }
    if let Some(h) = v.as_heap() {
        match &h.payload {
            HeapPayload::Vec(xs) => {
                for x in xs.iter() {
                    collect_referenced_syms(x, out);
                }
            }
            HeapPayload::Tuple(xs) => {
                for x in xs.iter() {
                    collect_referenced_syms(x, out);
                }
            }
            HeapPayload::Cons(hd, tl) => {
                collect_referenced_syms(hd, out);
                collect_referenced_syms(tl, out);
            }
            HeapPayload::ChampMap(_) | HeapPayload::ShapeMap { .. } => {
                for (k, val) in v.map_entries() {
                    collect_referenced_syms(&k, out);
                    collect_referenced_syms(&val, out);
                }
            }
            HeapPayload::Set(node) => {
                let mut ps = Vec::new();
                node.collect_entries(&mut ps);
                for (k, _) in &ps {
                    collect_referenced_syms(k, out);
                }
            }
            _ => {}
        }
    }
}

fn optimize_fbip_moves(code: &mut [Op]) {
    let len = code.len();
    // Map each PC to its immediately enclosing TryPush catch_pc (if any), so
    // CFG liveness follows exception edges accurately instead of blindly
    // disabling FBIP inside `try`/`finally` blocks (e.g. streaming loops whose
    // `finally` only closes an fd and never reads the loop accumulator!).
    let mut try_stack: Vec<usize> = Vec::new();
    let mut enclosing_catch: Vec<Option<usize>> = vec![None; len];
    for pc in 0..len {
        enclosing_catch[pc] = try_stack.last().copied();
        match code[pc] {
            Op::TryPush(off, _) => {
                let cpc = (pc as isize + off as isize) as usize;
                try_stack.push(cpc);
            }
            Op::TryPop => {
                try_stack.pop();
            }
            _ => {}
        }
    }
    let is_reg_dead_after = |code: &[Op], i: usize, reg: u16| -> bool {
        let mut visited = vec![false; code.len()];
        let mut stack: Vec<usize> = Vec::with_capacity(16);
        if i + 1 < code.len() {
            stack.push(i + 1);
        }
        if let Some(cpc) = enclosing_catch[i] {
            stack.push(cpc);
        }
        while let Some(pc) = stack.pop() {
            if pc >= code.len() || visited[pc] {
                continue;
            }
            visited[pc] = true;
            let op = &code[pc];
            if op_reads_reg(op, reg) {
                return false;
            }
            if matches!(op, Op::Return(_)) {
                continue;
            }
            if let Some(cpc) = enclosing_catch[pc] {
                stack.push(cpc);
            }
            if matches!(op, Op::Throw(_)) {
                continue;
            }
            if op_written_reg(op) == Some(reg) {
                // Unconditionally overwritten without being read on this path!
                continue;
            }
            match *op {
                Op::Jump(off) => {
                    let tgt = (pc as isize + off as isize) as usize;
                    stack.push(tgt);
                }
                Op::JumpIfFalse(_, off) | Op::JumpIfTrue(_, off) => {
                    stack.push(pc + 1);
                    let tgt = (pc as isize + off as isize) as usize;
                    stack.push(tgt);
                }
                _ => {
                    stack.push(pc + 1);
                }
            }
        }
        true
    };
    for i in 0..len {
        match code[i] {
            Op::Assoc(dst, mr, kr, vr) if mr != kr && mr != vr => {
                if is_reg_dead_after(code, i, mr) {
                    code[i] = Op::AssocMove(dst, mr, kr, vr);
                }
            }
            Op::Conj(dst, cr, ir) if cr != ir => {
                if is_reg_dead_after(code, i, cr) {
                    code[i] = Op::ConjMove(dst, cr, ir);
                }
            }
            Op::Dissoc(dst, mr, kr) if mr != kr => {
                if is_reg_dead_after(code, i, mr) {
                    code[i] = Op::DissocMove(dst, mr, kr);
                }
            }
            Op::Move(dst, src) if dst != src => {
                if is_reg_dead_after(code, i, src) {
                    code[i] = Op::MoveConsume(dst, src);
                }
            }
            _ => {}
        }
    }
}

fn compile_clause_diagnosed(
    rt: &mut EvalRuntime,
    def_ns: &str,
    def_ns_id: AtomId,
    captured_env: Option<Arc<crate::macro_eval::EnvFrame>>,
    cl: &FnClause,
) -> Result<ArityChunk, String> {
    if cl.guard.is_some() {
        return Err("clause-guard".into());
    }
    if cl.params.len() > 16 {
        return Err("too-many-params".into());
    }
    let is_variadic = cl.variadic.is_some();
    let total_param_slots = cl.params.len() + if is_variadic { 1 } else { 0 };

    // Macroexpand body in def_ns so `cond->`, `when`, `or`, `and`, etc. expand cleanly.
    let saved_ns = rt.current_ns.clone();
    let saved_ns_id = rt.current_ns_id;
    rt.current_ns = def_ns.to_string();
    rt.current_ns_id = def_ns_id;
    let mut expanded_body = Vec::with_capacity(cl.body.len());
    for f in &cl.body {
        match rt.macroexpand_all(f) {
            Ok(ef) => expanded_body.push(ef),
            Err(e) => {
                rt.current_ns = saved_ns;
                rt.current_ns_id = saved_ns_id;
                return Err(format!("macroexpand:{}", e));
            }
        }
    }
    rt.current_ns = saved_ns;
    rt.current_ns_id = saved_ns_id;

    let mut compiler = BcCompiler {
        rt,
        def_ns: def_ns.to_string(),
        def_ns_id,
        captured_env,
        code: Vec::with_capacity(64),
        consts: Vec::with_capacity(16),
        next_reg: total_param_slots as u16,
        max_reg: total_param_slots as u16,
        locals: vec![HashMap::with_capacity(total_param_slots)],
        loop_stack: Vec::new(),
        bail_reason: None,
    };

    // Bind positional & variadic parameters (supporting destructuring too!)
    let mut param_regs = Vec::with_capacity(total_param_slots);
    for (i, p) in cl.params.iter().enumerate() {
        if compiler.bind_pattern(p, i as u16).is_err() {
            return Err(compiler.bail_reason.unwrap_or_else(|| "param-destructure".into()));
        }
        param_regs.push(i as u16);
    }
    if let Some(ref vpat) = cl.variadic {
        let vr = cl.params.len() as u16;
        if compiler.bind_pattern(vpat, vr).is_err() {
            return Err(compiler.bail_reason.unwrap_or_else(|| "variadic-destructure".into()));
        }
        param_regs.push(vr);
    }

    // Allow top-level `recur` back to function entry (after parameter destructuring)!
    let entry_pc = compiler.code.len();
    compiler.loop_stack.push((entry_pc, param_regs));

    let ret = compiler.alloc_reg();
    if compiler.emit_do(&expanded_body, ret).is_err() {
        return Err(compiler.bail_reason.unwrap_or_else(|| "unsupported-expr".into()));
    }
    compiler.code.push(Op::Return(ret));
    optimize_fbip_moves(&mut compiler.code);

    let proof_flags = compute_arity_proof_flags(&compiler.consts, &compiler.code);
    Ok(ArityChunk {
        arity: cl.params.len() as u8,
        is_variadic,
        num_regs: compiler.max_reg + 1,
        consts: compiler.consts,
        code: compiler.code,
        jit_slot: Arc::new(AutoTierSlot::new()),
        proof_flags,
    })
}

/// Diagnose why a `UserFn` compiles or bails out of Tier-0 register bytecode.
pub fn compile_user_fn_diagnosed(rt: &mut EvalRuntime, uf: &UserFn) -> Result<BytecodeFn, String> {
    if uf.is_macro {
        return Err("macro".into());
    }
    if uf.clauses.is_empty() {
        return Err("stripped-or-empty".into());
    }
    let mut arities = Vec::with_capacity(uf.clauses.len());
    for cl in &uf.clauses {
        arities.push(compile_clause_diagnosed(rt, &uf.def_ns, uf.def_ns_id, uf.env.clone(), cl)?);
    }
    Ok(BytecodeFn { arities })
}

/// Attempt to compile ALL clauses of a `UserFn` into flat multi-arity register bytecode.
/// Returns `None` for macros, lexical-capture closures, guarded clauses, or unsupported
/// special forms so they cleanly remain on the tree-walker with 100% behavioral fidelity.
pub fn compile_user_fn(rt: &mut EvalRuntime, uf: &UserFn) -> Option<BytecodeFn> {
    compile_user_fn_diagnosed(rt, uf).ok()
}

// ============================================================================
// Tier-0 Iterative Frame-Stack VM Execution Loop (Zero AST Walking!)
// ============================================================================

#[inline]
fn num_as_f64(v: &Value) -> f64 {
    crate::value::numeric_as_f64(v).unwrap_or(0.0)
}

#[inline]
pub(crate) fn value_count(v: &Value) -> usize {
    if v.is_nil() || v.is_empty_list() {
        return 0;
    }
    if let Some(s) = v.as_str_owned() {
        return s.chars().count();
    }
    if let Some(p) = v.payload_ref() {
        return match p {
            HeapPayload::Vec(xs) => xs.len(),
            HeapPayload::Tuple(xs) => xs.len(),
            HeapPayload::ChampMap(_)
            | HeapPayload::ShapeMap { .. }
            | HeapPayload::SortedMap { .. } => v.map_len(),
            HeapPayload::Set(n) => n.count,
            HeapPayload::SortedSet { elems, .. } => elems.len(),
            HeapPayload::Bytes { len, .. } => *len as usize,
            HeapPayload::Cons(_, _) => {
                let mut n = 0;
                let mut cur = v.clone();
                while let Some(HeapPayload::Cons(_, tl)) = cur.payload_ref() {
                    n += 1;
                    cur = tl.clone();
                }
                // Cons cells may end in another collection, e.g. (conj "café" 2).
                // The loop above has consumed all consecutive cells.
                n + value_count(&cur)
            }
            _ => 0,
        };
    }
    0
}

#[inline]
pub(crate) fn empty_without_runtime(v: &Value) -> Option<bool> {
    // Lazy sequences need forcing. Atom references may be transients,
    // whose editability and contents must be checked by the evaluator.
    if v.is_atom_ref() || matches!(v.payload_ref(), Some(HeapPayload::LazySeq(_))) {
        return None;
    }
    Some(EvalRuntime::is_forced_empty(v))
}

struct VmFrame {
    bc: Arc<BytecodeFn>,
    arity_idx: usize,
    pc: usize,
    bp: usize,
    ret_dst: u16,
}

#[inline]
fn ensure_reg_window(regs: &mut Vec<Value>, bp: usize, num_regs: usize) {
    let needed = bp + num_regs;
    if regs.len() < needed {
        regs.resize(needed, Value::nil());
    }
}

#[cfg(all(not(target_arch = "wasm32"), target_arch = "x86_64"))]
fn shift_op_regs(op: &Op, ro: u16, co: u16) -> Option<Op> {
    Some(match *op {
        Op::LoadConst(d, ci) => Op::LoadConst(d + ro, ci + co),
        Op::Move(d, s) => Op::Move(d + ro, s + ro),
        Op::MoveConsume(d, s) => Op::MoveConsume(d + ro, s + ro),
        Op::Inc(d, s) => Op::Inc(d + ro, s + ro),
        Op::Dec(d, s) => Op::Dec(d + ro, s + ro),
        Op::Identical(d, a, b) => Op::Identical(d + ro, a + ro, b + ro),
        Op::IsPos(d, s) => Op::IsPos(d + ro, s + ro),
        Op::GetKw(d, m, aid) => Op::GetKw(d + ro, m + ro, aid),
        Op::GetKwDefault(d, m, aid, def) => Op::GetKwDefault(d + ro, m + ro, aid, def + ro),
        Op::MapGet(d, m, k) => Op::MapGet(d + ro, m + ro, k + ro),
        Op::MapGetDefault(d, m, k, def) => Op::MapGetDefault(d + ro, m + ro, k + ro, def + ro),
        Op::Contains(d, m, k) => Op::Contains(d + ro, m + ro, k + ro),
        Op::Count(d, c) => Op::Count(d + ro, c + ro),
        Op::Nth(d, c, i) => Op::Nth(d + ro, c + ro, i + ro),
        Op::First(d, c) => Op::First(d + ro, c + ro),
        Op::Second(d, c) => Op::Second(d + ro, c + ro),
        Op::IsNil(d, s) => Op::IsNil(d + ro, s + ro),
        Op::IsSome(d, s) => Op::IsSome(d + ro, s + ro),
        Op::IsKeyword(d, s) => Op::IsKeyword(d + ro, s + ro),
        Op::IsVec(d, s) => Op::IsVec(d + ro, s + ro),
        Op::IsMap(d, s) => Op::IsMap(d + ro, s + ro),
        Op::IsInt(d, s) => Op::IsInt(d + ro, s + ro),
        Op::IsString(d, s) => Op::IsString(d + ro, s + ro),
        Op::IsSymbol(d, s) => Op::IsSymbol(d + ro, s + ro),
        Op::IsEmpty(d, s) => Op::IsEmpty(d + ro, s + ro),
        Op::ToBool(d, s) => Op::ToBool(d + ro, s + ro),
        Op::StrLen(d, s) => Op::StrLen(d + ro, s + ro),
        Op::StrStartsWith(d, s, p) => Op::StrStartsWith(d + ro, s + ro, p + ro),
        Op::MakeVec(d, base, n) => Op::MakeVec(d + ro, base + ro, n),
        Op::MakeMap(d, base, pairs) => Op::MakeMap(d + ro, base + ro, pairs),
        Op::MakeShapeMap(d, sid, base, n) => Op::MakeShapeMap(d + ro, sid, base + ro, n),
        Op::Str(d, base, n) => Op::Str(d + ro, base + ro, n),
        Op::Assoc(d, m, k, v) => Op::Assoc(d + ro, m + ro, k + ro, v + ro),
        Op::CallBuiltin(sym, d, base, argc) => Op::CallBuiltin(sym, d + ro, base + ro, argc),
        Op::CallPrim(pid, d, base, argc) => Op::CallPrim(pid, d + ro, base + ro, argc),
        Op::Throw(r) => Op::Throw(r + ro),
        Op::Add(d, a, b) => Op::Add(d + ro, a + ro, b + ro),
        Op::Sub(d, a, b) => Op::Sub(d + ro, a + ro, b + ro),
        Op::Mul(d, a, b) => Op::Mul(d + ro, a + ro, b + ro),
        Op::BitAnd(d, a, b) => Op::BitAnd(d + ro, a + ro, b + ro),
        Op::BitOr(d, a, b) => Op::BitOr(d + ro, a + ro, b + ro),
        Op::BitXor(d, a, b) => Op::BitXor(d + ro, a + ro, b + ro),
        Op::BitShl(d, a, b) => Op::BitShl(d + ro, a + ro, b + ro),
        Op::BitShr(d, a, b) => Op::BitShr(d + ro, a + ro, b + ro),
        Op::Quot(d, a, b) => Op::Quot(d + ro, a + ro, b + ro),
        Op::Rem(d, a, b) => Op::Rem(d + ro, a + ro, b + ro),
        Op::Max(d, a, b) => Op::Max(d + ro, a + ro, b + ro),
        Op::Min(d, a, b) => Op::Min(d + ro, a + ro, b + ro),
        Op::Lt(d, a, b) => Op::Lt(d + ro, a + ro, b + ro),
        Op::Le(d, a, b) => Op::Le(d + ro, a + ro, b + ro),
        Op::Gt(d, a, b) => Op::Gt(d + ro, a + ro, b + ro),
        Op::Ge(d, a, b) => Op::Ge(d + ro, a + ro, b + ro),
        Op::Eq(d, a, b) => Op::Eq(d + ro, a + ro, b + ro),
        Op::Neq(d, a, b) => Op::Neq(d + ro, a + ro, b + ro),
        Op::Not(d, s) => Op::Not(d + ro, s + ro),
        Op::Jump(off) => Op::Jump(off),
        Op::JumpIfFalse(r, off) => Op::JumpIfFalse(r + ro, off),
        Op::JumpIfTrue(r, off) => Op::JumpIfTrue(r + ro, off),
        Op::Return(r) => Op::Return(r + ro),
        _ => return None,
    })
}

/// Tier-1.5 Speculative Leaf Inliner: expands pure `Op::CallUserFn` calls inside
/// a hot `ArityChunk` directly into caller registers so Option C x86_64 JIT can
/// compile the entire caller+callee loop with a single hoisted `world_ver` epoch guard!
#[cfg(all(not(target_arch = "wasm32"), target_arch = "x86_64"))]
fn try_inline_leaf_calls(rt: &mut EvalRuntime, ch: &ArityChunk) -> Option<(ArityChunk, bool)> {
    try_inline_leaf_calls_depth(rt, ch, 2)
}

#[cfg(all(not(target_arch = "wasm32"), target_arch = "x86_64"))]
fn try_inline_leaf_calls_depth(rt: &mut EvalRuntime, ch: &ArityChunk, depth: u8) -> Option<(ArityChunk, bool)> {
    let has_call = ch.code.iter().any(|op| matches!(op, Op::CallUserFn(..)));
    if !has_call || depth == 0 {
        return None;
    }
    let mut new_consts = ch.consts.clone();
    let mut next_reg = ch.num_regs;
    let mut expanded_ops: Vec<Op> = Vec::with_capacity(ch.code.len() * 2);
    let mut old_to_new_pc: Vec<usize> = Vec::with_capacity(ch.code.len() + 1);
    let mut orig_jumps: Vec<(usize, usize)> = Vec::new(); // (new_pc_idx, old_target_pc)

    for (old_pc, op) in ch.code.iter().enumerate() {
        old_to_new_pc.push(expanded_ops.len());
        match *op {
            Op::CallUserFn(fid, dst, base, argc) => {
                let callee_bc = rt.get_bc_fn_cached(fid as usize).or_else(|| {
                    let uf = rt.get_user_fn_cached(fid as usize);
                    crate::ec_vm::compile_user_fn(rt, &uf).map(Arc::new)
                })?;
                let cai = callee_bc.select_index(argc as usize)?;
                let raw_cch = &callee_bc.arities[cai];
                if raw_cch.is_variadic || raw_cch.code.len() > 64 || raw_cch.code.is_empty() {
                    return None;
                }
                let nested_inlined = if depth > 1 && raw_cch.code.iter().any(|o| matches!(o, Op::CallUserFn(..))) {
                    Some(try_inline_leaf_calls_depth(rt, raw_cch, depth - 1)?.0)
                } else {
                    None
                };
                let cch = nested_inlined.as_ref().unwrap_or(raw_cch);
                if cch.code.len() > 160 {
                    return None;
                }
                let ro = next_reg;
                let co = new_consts.len() as u16;
                if (ro as usize + cch.num_regs as usize) > 64 {
                    return None;
                }
                next_reg += cch.num_regs;
                new_consts.extend_from_slice(&cch.consts);
                // Copy call arguments into callee param regs [ro..ro+argc]
                for i in 0..(argc as u16) {
                    expanded_ops.push(Op::Move(ro + i, base + i));
                }
                let c_start = expanded_ops.len();
                let mut ret_jumps: Vec<usize> = Vec::new();
                // Pre-check all callee ops are pure leaf ops and emit them
                let mut c_pc_map: Vec<usize> = Vec::with_capacity(cch.code.len());
                let mut c_jumps: Vec<(usize, usize)> = Vec::new();
                for (cpc, cop) in cch.code.iter().enumerate() {
                    c_pc_map.push(expanded_ops.len());
                    match *cop {
                        Op::Return(r) => {
                            expanded_ops.push(Op::Move(dst, ro + r));
                            ret_jumps.push(expanded_ops.len());
                            expanded_ops.push(Op::Jump(0));
                        }
                        Op::Jump(off) => {
                            let tgt = (cpc as isize + off as isize) as usize;
                            if tgt >= cch.code.len() { return None; }
                            c_jumps.push((expanded_ops.len(), tgt));
                            expanded_ops.push(Op::Jump(0));
                        }
                        Op::JumpIfFalse(r, off) => {
                            let tgt = (cpc as isize + off as isize) as usize;
                            if tgt >= cch.code.len() { return None; }
                            c_jumps.push((expanded_ops.len(), tgt));
                            expanded_ops.push(Op::JumpIfFalse(ro + r, 0));
                        }
                        Op::JumpIfTrue(r, off) => {
                            let tgt = (cpc as isize + off as isize) as usize;
                            if tgt >= cch.code.len() { return None; }
                            c_jumps.push((expanded_ops.len(), tgt));
                            expanded_ops.push(Op::JumpIfTrue(ro + r, 0));
                        }
                        _ => {
                            expanded_ops.push(shift_op_regs(cop, ro, co)?);
                        }
                    }
                }
                let after_inline = expanded_ops.len();
                let _ = c_start;
                for (jpos, tgt_cpc) in c_jumps {
                    let delta = (c_pc_map[tgt_cpc] as i32) - (jpos as i32);
                    match &mut expanded_ops[jpos] {
                        Op::Jump(o) | Op::JumpIfFalse(_, o) | Op::JumpIfTrue(_, o) => *o = delta,
                        _ => {}
                    }
                }
                for rpos in ret_jumps {
                    let delta = (after_inline as i32) - (rpos as i32);
                    expanded_ops[rpos] = Op::Jump(delta);
                }
            }
            Op::Jump(off) => {
                let tgt = (old_pc as isize + off as isize) as usize;
                if tgt >= ch.code.len() { return None; }
                orig_jumps.push((expanded_ops.len(), tgt));
                expanded_ops.push(Op::Jump(0));
            }
            Op::JumpIfFalse(r, off) => {
                let tgt = (old_pc as isize + off as isize) as usize;
                if tgt >= ch.code.len() { return None; }
                orig_jumps.push((expanded_ops.len(), tgt));
                expanded_ops.push(Op::JumpIfFalse(r, 0));
            }
            Op::JumpIfTrue(r, off) => {
                let tgt = (old_pc as isize + off as isize) as usize;
                if tgt >= ch.code.len() { return None; }
                orig_jumps.push((expanded_ops.len(), tgt));
                expanded_ops.push(Op::JumpIfTrue(r, 0));
            }
            ref other => expanded_ops.push(other.clone()),
        }
    }
    old_to_new_pc.push(expanded_ops.len());
    for (jpos, old_tgt) in orig_jumps {
        let new_tgt = old_to_new_pc[old_tgt];
        let delta = (new_tgt as i32) - (jpos as i32);
        match &mut expanded_ops[jpos] {
            Op::Jump(o) | Op::JumpIfFalse(_, o) | Op::JumpIfTrue(_, o) => *o = delta,
            _ => {}
        }
    }
    Some((
        {
            let proof_flags = compute_arity_proof_flags(&new_consts, &expanded_ops);
            ArityChunk {
                arity: ch.arity,
                is_variadic: false,
                num_regs: next_reg,
                consts: new_consts,
                code: expanded_ops,
                jit_slot: Arc::new(AutoTierSlot::new()),
                proof_flags,
            }
        },
        true,
    ))
}

#[inline]
#[cfg(all(not(target_arch = "wasm32"), target_arch = "x86_64"))]
fn dump_hot_enabled() -> bool {
    static ENABLED: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ENABLED.get_or_init(|| std::env::var_os("ENCHANT_DUMP_HOT").is_some())
}

#[cfg(all(not(target_arch = "wasm32"), target_arch = "x86_64"))]
pub fn dump_hot_jit_report(rt: &EvalRuntime) {
    use std::sync::atomic::Ordering;
    let w = rt.world.read().unwrap();
    let mut rows: Vec<(u64, u8, usize, String, String)> = Vec::new();
    for (fid, bc_opt) in w.bc_fns.iter().enumerate() {
        let Some(ref bc) = bc_opt else { continue; };
        let name = w
            .user_fns
            .get(fid)
            .map(|uf| {
                let n = uf.name.map(|a| atom_name(a)).unwrap_or_else(|| format!("<anon#{}>", fid));
                format!("{}/{}", uf.def_ns, n)
            })
            .unwrap_or_else(|| format!("fid#{}", fid));
        for ch in &bc.arities {
            let calls = ch.jit_slot.calls.load(Ordering::Relaxed);
            let st = ch.jit_slot.state.load(Ordering::Relaxed);
            let deopts = ch.jit_slot.deopts.load(Ordering::Relaxed);
            if calls == 0 && st != 1 {
                continue;
            }
            let detail = if st == 1 {
                if let Some(Some(ref j)) = ch.jit_slot.compiled.get() {
                    format!("JIT({}B,scratch={},se={},d={})", j.code_bytes, j.uses_scratch, j.has_side_effect, deopts)
                } else {
                    "JIT".into()
                }
            } else {
                // Report first interesting op in bytecode for quick triage
                let mut ops = Vec::new();
                for op in &ch.code {
                    let tag = match op {
                        Op::CallBuiltin(aid, _, _, argc) => Some(format!("CallBuiltin({}/{})", atom_name(AtomId(*aid)), argc)),
                        Op::CallPrim(pid, _, _, argc) => Some(format!("CallPrim({}/{})", pid, argc)),
                        Op::CallDynamic(_, _, _, argc) => Some(format!("CallDyn/{}", argc)),
                        Op::CallUserFn(cfid, _, _, argc) => {
                            let cname = w.user_fns.get(*cfid as usize)
                                .and_then(|u| u.name.map(|a| atom_name(a)))
                                .unwrap_or_else(|| format!("#{}", cfid));
                            Some(format!("Call({}/{})", cname, argc))
                        }
                        Op::ResetAtom(..) => Some("ResetAtom".into()),
                        Op::MakeClosure(..) => Some("MakeClosure".into()),
                        Op::LoadVar(..) => Some("LoadVar".into()),
                        Op::TryPush(..) => Some("TryPush".into()),
                        Op::MakeShapeMap(..) | Op::MakeMap(..) => Some("MakeMap".into()),
                        Op::Dissoc(..) | Op::DissocMove(..) => Some("Dissoc".into()),
                        Op::Subvec(..) | Op::SubvecEnd(..) => Some("Subvec".into()),
                        _ => None,
                    };
                    if let Some(t) = tag {
                        if !ops.contains(&t) && ops.len() < 4 {
                            ops.push(t);
                        }
                    }
                }
                if deopts > 0 {
                    format!("BLACKLISTED(d={},regs={},ops={}): {}", deopts, ch.num_regs, ch.code.len(), ops.join(", "))
                } else {
                    format!("VM(regs={},ops={}): {}", ch.num_regs, ch.code.len(), ops.join(", "))
                }
            };
            rows.push((calls as u64, st, ch.arity as usize, name.clone(), detail));
        }
    }
    rows.sort_by(|a, b| b.0.cmp(&a.0));
    eprintln!("=== ENCHANT_DUMP_HOT (top 35) ===");
    for (calls, st, arity, name, detail) in rows.into_iter().take(35) {
        eprintln!("{:>8} calls | st={} | {}/{} | {}", calls, st, name, arity, detail);
    }
}

#[cfg(not(all(not(target_arch = "wasm32"), target_arch = "x86_64")))]
pub fn dump_hot_jit_report(_rt: &EvalRuntime) {}

#[cfg(all(not(target_arch = "wasm32"), target_arch = "x86_64"))]
fn compile_chunk_with_peers(
    rt: &mut EvalRuntime,
    ch: &ArityChunk,
    depth: u8,
) -> Option<Arc<crate::jit_cnp::AutoTierJitCode>> {
    compile_chunk_with_peers_inner(rt, ch, depth).0
}

#[cfg(all(not(target_arch = "wasm32"), target_arch = "x86_64"))]
fn compile_chunk_with_peers_inner(
    rt: &mut EvalRuntime,
    ch: &ArityChunk,
    depth: u8,
) -> (Option<Arc<crate::jit_cnp::AutoTierJitCode>>, bool) {
    use std::sync::atomic::Ordering;
    const MAX_PEER_DEPTH: u8 = 6;
    if ch.is_variadic || ch.arity > 8 {
        return (None, false);
    }
    let self_fid = ch.code.iter().find_map(|op| {
        if let Op::CallUserFn(fid, _, _, c_argc) = *op {
            if c_argc == ch.arity {
                if let Some(bc) = rt.get_bc_fn_cached(fid as usize) {
                    if bc.arities.iter().any(|a| Arc::ptr_eq(&a.jit_slot, &ch.jit_slot)) {
                        return Some(fid);
                    }
                }
            }
        }
        None
    });
    // Collect (and bottom-up eagerly compile up to MAX_PEER_DEPTH) Value-mode peer callees
    // so inter-procedural calls stay in native x86-64 without ordering races!
    let mut peers: Vec<(u32, u8, Arc<crate::jit_cnp::AutoTierJitCode>)> = Vec::new();
    let mut incomplete_peer = false;
    for op in &ch.code {
        if let Op::CallUserFn(fid, _, _, c_argc) = *op {
            if self_fid == Some(fid) && c_argc == ch.arity {
                continue;
            }
            if peers.iter().any(|(pf, pa, _)| *pf == fid && *pa == c_argc) {
                continue;
            }
            if let Some(bc) = rt.get_bc_fn_cached(fid as usize) {
                if let Some(ai) = bc.select_index(c_argc as usize) {
                    let peer_ch = &bc.arities[ai];
                    let peer_jit = if let Some(Some(ref pj)) = peer_ch.jit_slot.compiled.get() {
                        Some(Arc::clone(pj))
                    } else if peer_ch.jit_slot.state.load(Ordering::Acquire) == 3 {
                        // Mutual recursion ancestor currently compiling on our call stack.
                        incomplete_peer = true;
                        None
                    } else if depth < MAX_PEER_DEPTH
                        && !peer_ch.is_variadic
                        && peer_ch.arity <= 8
                        && peer_ch
                            .jit_slot
                            .state
                            .compare_exchange(0, 3, Ordering::AcqRel, Ordering::Relaxed)
                            .is_ok()
                    {
                        let (p_opt, p_incomplete) = compile_chunk_with_peers_inner(rt, peer_ch, depth + 1);
                        if let Some(pj) = p_opt {
                            let _ = peer_ch.jit_slot.compiled.set(Some(Arc::clone(&pj)));
                            peer_ch.jit_slot.state.store(1, Ordering::Release);
                            Some(pj)
                        } else if p_incomplete {
                            // Do not permanently blacklist a peer that only lacked a cycle/depth peer;
                            // release state back to 0 so it compiles cleanly on its own!
                            peer_ch.jit_slot.state.store(0, Ordering::Release);
                            incomplete_peer = true;
                            None
                        } else {
                            let _ = peer_ch.jit_slot.compiled.set(None);
                            peer_ch.jit_slot.state.store(2, Ordering::Release);
                            None
                        }
                    } else if depth >= MAX_PEER_DEPTH
                        && peer_ch.jit_slot.state.load(Ordering::Relaxed) == 0
                    {
                        incomplete_peer = true;
                        None
                    } else {
                        None
                    };
                    if let Some(pj) = peer_jit {
                        if pj.is_value_mode {
                            peers.push((fid, c_argc, pj));
                        }
                    }
                }
            } else {
                // Callee bytecode not yet compiled (lazy); do not permanently poison this chunk if it fails.
                incomplete_peer = true;
            }
        }
    }
    let peer_epoch = if peers.is_empty() {
        0
    } else {
        crate::macro_eval::REDEF_EPOCH.load(Ordering::Acquire).max(1)
    };
    let res = if let Some((inlined, true)) = try_inline_leaf_calls(rt, ch) {
        let epoch = crate::macro_eval::REDEF_EPOCH.load(Ordering::Acquire).max(1);
        crate::jit_cnp::compile_bc_arity_x64(&inlined, epoch)
            .or_else(|| crate::jit_cnp::compile_bc_value_x64_with_peers(&inlined, epoch, self_fid, &peers))
            .or_else(|| crate::jit_cnp::compile_bc_value_x64_with_peers(ch, peer_epoch, self_fid, &peers))
    } else {
        crate::jit_cnp::compile_bc_arity_x64(ch, 0)
            .or_else(|| crate::jit_cnp::compile_bc_value_x64_with_peers(ch, peer_epoch, self_fid, &peers))
    };
    (res, incomplete_peer)
}

#[inline]
#[cfg(all(not(target_arch = "wasm32"), target_arch = "x86_64"))]
fn try_hot_jit_call_borrowed(
    rt: &mut EvalRuntime,
    fid: usize,
    arg_start: usize,
    argc: usize,
) -> Option<Value> {
    use std::sync::atomic::Ordering;
    if argc > 8 {
        return None;
    }
    let (callee_bc, vm_regs) = rt.peek_bc_and_regs(fid)?;
    let callee_ai = callee_bc.select_index(argc)?;
    let ch = &callee_bc.arities[callee_ai];
    if ch.is_variadic {
        return None;
    }
    let slot = &ch.jit_slot;
    if slot.state.load(Ordering::Acquire) != 1 {
        return None;
    }
    let Some(Some(ref jit)) = slot.compiled.get() else {
        return None;
    };
    if dump_hot_enabled() {
        slot.calls.fetch_add(1, Ordering::Relaxed);
    }
    let mut raw_args = [0i64; 8];
    let args = &vm_regs[arg_start..arg_start + argc];
    if jit.is_value_mode {
        for (i, v) in args.iter().enumerate() {
            raw_args[i] = v.raw_bits() as i64;
        }
    } else {
        for (i, v) in args.iter().enumerate() {
            if let Some(n) = v.as_int() {
                raw_args[i] = n;
            } else {
                return None;
            }
        }
    }
    let mut deopt_buf = [0u64, 256u64];
    let epoch_ptr = crate::macro_eval::REDEF_EPOCH.as_ptr() as *const u64;
    let scratch_mark = if jit.uses_scratch {
        crate::jit_cnp::jit_scratch_mark()
    } else {
        0
    };
    let out = (jit.fn_ptr)(raw_args.as_ptr(), deopt_buf.as_mut_ptr(), epoch_ptr);
    if deopt_buf[0] == 0 {
        crate::jit_cnp::AUTO_TIER_CALLS.fetch_add(1, Ordering::Relaxed);
        let result = if jit.is_value_mode {
            let borrowed = unsafe { Value::from_raw_bits_borrowed(out as u64) };
            (*borrowed).clone()
        } else if jit.returns_bool {
            Value::bool(out != 0)
        } else {
            Value::int(out)
        };
        if jit.uses_scratch {
            crate::jit_cnp::jit_scratch_truncate(scratch_mark);
        }
        return Some(result);
    }
    if jit.uses_scratch {
        crate::jit_cnp::jit_scratch_truncate(scratch_mark);
    }
    // `deopt_buf[0] == 2` is an intentional fast-path side-exit (e.g., cache miss
    // calling a non-JIT slow path): fall back to Tier-0 cleanly without blacklisting!
    if deopt_buf[0] != 2 {
        crate::jit_cnp::AUTO_TIER_DEOPTS.fetch_add(1, Ordering::Relaxed);
        if slot.deopts.fetch_add(1, Ordering::Relaxed) + 1 >= 3 {
            slot.state.store(2, Ordering::Release);
        }
    }
    None
}

#[inline]
#[cfg(not(all(not(target_arch = "wasm32"), target_arch = "x86_64")))]
fn try_hot_jit_call_borrowed(
    _rt: &mut EvalRuntime,
    _fid: usize,
    _arg_start: usize,
    _argc: usize,
) -> Option<Value> {
    None
}

#[inline]
#[cfg(all(not(target_arch = "wasm32"), target_arch = "x86_64"))]
fn try_auto_tier_call_inner(
    rt: &mut EvalRuntime,
    ch: &ArityChunk,
    args_opt: Option<&[Value]>,
    reg_range: (usize, usize),
) -> Option<Value> {
    use std::sync::atomic::Ordering;
    let argc = args_opt.map(|a| a.len()).unwrap_or(reg_range.1);
    let slot = &ch.jit_slot;
    let st = slot.state.load(Ordering::Relaxed);
    if st == 2 {
        if dump_hot_enabled() {
            slot.calls.fetch_add(1, Ordering::Relaxed);
        }
        return None;
    }
    if ch.is_variadic || argc > 8 {
        if dump_hot_enabled() {
            slot.calls.fetch_add(1, Ordering::Relaxed);
        }
        return None;
    }
    let calls = slot.calls.fetch_add(1, Ordering::Relaxed) + 1;
    if st == 0
        && calls >= 24
        && slot
            .state
            .compare_exchange(0, 3, Ordering::AcqRel, Ordering::Relaxed)
            .is_ok()
    {
        let compiled_opt = slot.compiled.get_or_init(|| compile_chunk_with_peers(rt, ch, 0));
        if compiled_opt.is_some() {
            slot.state.store(1, Ordering::Release);
        } else {
            slot.state.store(2, Ordering::Release);
            return None;
        }
    }
    if slot.state.load(Ordering::Acquire) == 1 {
        if let Some(Some(ref jit)) = slot.compiled.get() {
            let mut raw_args = [0i64; 8];
            let args = args_opt.unwrap_or_else(|| &rt.vm_regs[reg_range.0..reg_range.0 + reg_range.1]);
            if jit.is_value_mode {
                for (i, v) in args.iter().enumerate() {
                    raw_args[i] = v.raw_bits() as i64;
                }
            } else {
                for (i, v) in args.iter().enumerate() {
                    if let Some(n) = v.as_int() {
                        raw_args[i] = n;
                    } else {
                        return None;
                    }
                }
            }
            let mut deopt_buf = [0u64, 256u64];
            let epoch_ptr = crate::macro_eval::REDEF_EPOCH.as_ptr() as *const u64;
            let scratch_mark = if jit.uses_scratch {
                crate::jit_cnp::jit_scratch_mark()
            } else {
                0
            };
            let out = (jit.fn_ptr)(raw_args.as_ptr(), deopt_buf.as_mut_ptr(), epoch_ptr);
            if deopt_buf[0] == 0 {
                crate::jit_cnp::AUTO_TIER_CALLS.fetch_add(1, Ordering::Relaxed);
                let result = if jit.is_value_mode {
                    let borrowed = unsafe { Value::from_raw_bits_borrowed(out as u64) };
                    (*borrowed).clone()
                } else if jit.returns_bool {
                    Value::bool(out != 0)
                } else {
                    Value::int(out)
                };
                if jit.uses_scratch {
                    crate::jit_cnp::jit_scratch_truncate(scratch_mark);
                }
                return Some(result);
            } else {
                if jit.uses_scratch {
                    crate::jit_cnp::jit_scratch_truncate(scratch_mark);
                }
                if deopt_buf[0] != 2 {
                    crate::jit_cnp::AUTO_TIER_DEOPTS.fetch_add(1, Ordering::Relaxed);
                    if slot.deopts.fetch_add(1, Ordering::Relaxed) + 1 >= 3 {
                        slot.state.store(2, Ordering::Release);
                    }
                }
            }
        }
    }
    None
}

/// Eagerly Tier-1 JIT-compile eligible shaken arities immediately after `.ecimg` load
/// so standalone binaries execute at native x86-64 speed on call #1 (zero 60-call warmup).
#[derive(Debug, Clone, Copy, Default)]
pub struct PreJitStats {
    pub compiled_arities: usize,
    pub total_code_bytes: usize,
    pub compile_us: u64,
}

static LAST_PREJIT_ARITIES: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
static LAST_PREJIT_BYTES: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
static LAST_PREJIT_US: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

pub fn last_pre_jit_stats() -> PreJitStats {
    use std::sync::atomic::Ordering;
    PreJitStats {
        compiled_arities: LAST_PREJIT_ARITIES.load(Ordering::Relaxed),
        total_code_bytes: LAST_PREJIT_BYTES.load(Ordering::Relaxed),
        compile_us: LAST_PREJIT_US.load(Ordering::Relaxed),
    }
}

pub fn pre_jit_loaded_world(rt: &mut EvalRuntime) -> PreJitStats {
    #[cfg(target_arch = "x86_64")]
    {
        use std::sync::atomic::Ordering;
        let t0 = std::time::Instant::now();
        let bcs: Vec<Arc<BytecodeFn>> = {
            let w = rt.world.read().unwrap();
            w.bc_fns.iter().filter_map(|o| o.clone()).collect()
        };
        let mut stats = PreJitStats::default();
        let epoch = crate::macro_eval::REDEF_EPOCH.load(Ordering::Acquire).max(1);
        for bc in bcs {
            for ch in &bc.arities {
                if ch.is_variadic || ch.arity > 8 || ch.jit_slot.state.load(Ordering::Relaxed) != 0 {
                    continue;
                }
                let is_hot_candidate = ch.code.iter().any(|op| matches!(
                    *op,
                    Op::Jump(off) | Op::JumpIfFalse(_, off) | Op::JumpIfTrue(_, off) if off < 0
                ) || matches!(
                    *op,
                    Op::BufNew(..) | Op::BufPush(..) | Op::BufPushU8(..)
                ));
                if !is_hot_candidate {
                    continue;
                }
                let compiled_opt = ch.jit_slot.compiled.get_or_init(|| {
                    if let Some((inlined, true)) = try_inline_leaf_calls(rt, ch) {
                        crate::jit_cnp::compile_bc_arity_x64(&inlined, epoch)
                            .or_else(|| crate::jit_cnp::compile_bc_value_x64(&inlined, epoch))
                    } else {
                        crate::jit_cnp::compile_bc_arity_x64(ch, 0)
                            .or_else(|| crate::jit_cnp::compile_bc_value_x64(ch, 0))
                    }
                });
                if let Some(ref jit) = compiled_opt {
                    ch.jit_slot.state.store(1, Ordering::Release);
                    stats.compiled_arities += 1;
                    stats.total_code_bytes += jit.code_bytes;
                } else if !ch.code.iter().any(|op| matches!(op, Op::CallUserFn(..))) {
                    ch.jit_slot.state.store(2, Ordering::Release);
                }
            }
        }
        stats.compile_us = t0.elapsed().as_micros() as u64;
        LAST_PREJIT_ARITIES.store(stats.compiled_arities, Ordering::Relaxed);
        LAST_PREJIT_BYTES.store(stats.total_code_bytes, Ordering::Relaxed);
        LAST_PREJIT_US.store(stats.compile_us, Ordering::Relaxed);
        stats
    }
    #[cfg(not(target_arch = "x86_64"))]
    {
        let _ = rt;
        PreJitStats::default()
    }
}

#[cfg(all(not(target_arch = "wasm32"), target_arch = "x86_64"))]
fn try_auto_tier_call(rt: &mut EvalRuntime, ch: &ArityChunk, args: &[Value]) -> Option<Value> {
    try_auto_tier_call_inner(rt, ch, Some(args), (0, 0))
}

#[inline]
#[cfg(all(not(target_arch = "wasm32"), target_arch = "x86_64"))]
fn try_auto_tier_call_regs(
    rt: &mut EvalRuntime,
    ch: &ArityChunk,
    arg_start: usize,
    argc: usize,
) -> Option<Value> {
    try_auto_tier_call_inner(rt, ch, None, (arg_start, argc))
}

#[inline]
#[cfg(not(all(not(target_arch = "wasm32"), target_arch = "x86_64")))]
fn try_auto_tier_call(_rt: &mut EvalRuntime, _ch: &ArityChunk, _args: &[Value]) -> Option<Value> {
    None
}

#[inline]
#[cfg(not(all(not(target_arch = "wasm32"), target_arch = "x86_64")))]
fn try_auto_tier_call_regs(
    _rt: &mut EvalRuntime,
    _ch: &ArityChunk,
    _arg_start: usize,
    _argc: usize,
) -> Option<Value> {
    None
}

/// Execute a compiled `BytecodeFn` iteratively on `rt.vm_regs` (zero per-call heap
/// allocations for nested bytecode calls, zero Rust stack recursion).
pub fn exec_bc_fn(
    rt: &mut EvalRuntime,
    entry_bc: &Arc<BytecodeFn>,
    args: &[Value],
) -> Result<Value, String> {
    exec_bc_fn_owned(rt, entry_bc, args.to_vec())
}

pub fn exec_bc_fn_1_owned(
    rt: &mut EvalRuntime,
    entry_bc: &Arc<BytecodeFn>,
    a0: Value,
) -> Result<Value, String> {
    let cur_arity_idx = entry_bc
        .select_index(1)
        .ok_or_else(|| "vm: wrong arity 1".to_string())?;
    let entry_sp = rt.vm_regs.len();
    let bp = entry_sp;
    {
        let ch = &entry_bc.arities[cur_arity_idx];
        ensure_reg_window(&mut rt.vm_regs, bp, ch.num_regs as usize);
        if ch.arity == 1 && !ch.is_variadic {
            rt.vm_regs[bp] = a0;
        } else {
            return exec_bc_fn_owned(rt, entry_bc, vec![a0]);
        }
    }
    exec_bc_loop(rt, Arc::clone(entry_bc), cur_arity_idx, entry_sp)
}

pub fn exec_bc_fn_2_owned(
    rt: &mut EvalRuntime,
    entry_bc: &Arc<BytecodeFn>,
    a0: Value,
    a1: Value,
) -> Result<Value, String> {
    let cur_arity_idx = entry_bc
        .select_index(2)
        .ok_or_else(|| "vm: wrong arity 2".to_string())?;
    let entry_sp = rt.vm_regs.len();
    let bp = entry_sp;
    {
        let ch = &entry_bc.arities[cur_arity_idx];
        ensure_reg_window(&mut rt.vm_regs, bp, ch.num_regs as usize);
        if ch.arity == 2 && !ch.is_variadic {
            rt.vm_regs[bp] = a0;
            rt.vm_regs[bp + 1] = a1;
        } else {
            return exec_bc_fn_owned(rt, entry_bc, vec![a0, a1]);
        }
    }
    exec_bc_loop(rt, Arc::clone(entry_bc), cur_arity_idx, entry_sp)
}

pub fn exec_bc_fn_owned(
    rt: &mut EvalRuntime,
    entry_bc: &Arc<BytecodeFn>,
    mut args: Vec<Value>,
) -> Result<Value, String> {
    let cur_arity_idx = entry_bc
        .select_index(args.len())
        .ok_or_else(|| format!("vm: wrong arity {}", args.len()))?;

    if let Some(val) = try_auto_tier_call(rt, &entry_bc.arities[cur_arity_idx], &args) {
        return Ok(val);
    }

    let cur_bc = Arc::clone(entry_bc);

    // Re-entrant base pointer on `rt.vm_regs` so CallDynamic -> bytecode works safely!
    let entry_sp = rt.vm_regs.len();
    let bp = entry_sp;
    {
        let ch = &cur_bc.arities[cur_arity_idx];
        ensure_reg_window(&mut rt.vm_regs, bp, ch.num_regs as usize);
        let fixed = ch.arity as usize;
        let argc = args.len();
        let mut drained = args.drain(..);
        for i in 0..fixed {
            rt.vm_regs[bp + i] = drained.next().unwrap_or_else(Value::nil);
        }
        if ch.is_variadic {
            let rest: Vec<Value> = drained.collect();
            rt.vm_regs[bp + fixed] = if argc > fixed {
                Value::list_from_slice(&rest)
            } else {
                Value::nil()
            };
        }
    }

    exec_bc_loop(rt, cur_bc, cur_arity_idx, entry_sp)
}

struct TryHandler {
    frame_depth: usize,
    catch_pc: usize,
    ex_reg: u16,
    bp: usize,
    bc: Arc<BytecodeFn>,
    arity_idx: usize,
}

fn exec_bc_loop(
    rt: &mut EvalRuntime,
    mut cur_bc: Arc<BytecodeFn>,
    mut cur_arity_idx: usize,
    entry_sp: usize,
) -> Result<Value, String> {
    let mut bp = entry_sp;
    let mut frames: Vec<VmFrame> = Vec::new();
    let mut handlers: Vec<TryHandler> = Vec::new();
    let mut pc: usize = 0;

    let result: Result<Value, String> = 'outer: loop {
        let step_res: Result<Value, String> = loop {
        let ch = &cur_bc.arities[cur_arity_idx];
        let op = ch.code[pc].clone();
        match op {
            Op::LoadConst(dst, ci) => {
                rt.vm_regs[bp + dst as usize] = ch.consts[ci as usize].clone();
                pc += 1;
            }
            Op::Move(dst, src) => {
                rt.vm_regs[bp + dst as usize] = rt.vm_regs[bp + src as usize].clone();
                pc += 1;
            }
            Op::MoveConsume(dst, src) => {
                rt.vm_regs[bp + dst as usize] =
                    std::mem::replace(&mut rt.vm_regs[bp + src as usize], Value::nil());
                pc += 1;
            }
            Op::DerefConst(dst, ci) => {
                let v = &ch.consts[ci as usize];
                let out = atom_deref(v).unwrap_or_else(|_| Value::nil());
                rt.vm_regs[bp + dst as usize] = out;
                pc += 1;
            }
            Op::Deref(dst, src) => {
                let sv = &rt.vm_regs[bp + src as usize];
                let val = if let Some(HeapPayload::Reduced(inner)) = sv.payload_ref() {
                    inner.clone()
                } else if sv.is_special_deref() || !sv.is_atom_ref() {
                    let owned = sv.clone();
                    match rt.deref_value(&owned, None) {
                        Ok(v) => v,
                        Err(e) => break Err(e),
                    }
                } else {
                    atom_deref(sv).unwrap_or_else(|_| Value::nil())
                };
                rt.vm_regs[bp + dst as usize] = val;
                pc += 1;
            }
            Op::LoadVar(dst, ns_id, sym_id) => {
                let sym = AtomId(sym_id);
                let val = rt
                    .resolve_symbol_in_ns_cached(AtomId(ns_id), sym)
                    .unwrap_or_else(|| Value::sym_id(sym));
                rt.vm_regs[bp + dst as usize] = val;
                pc += 1;
            }
            Op::Jump(off) => {
                if off < 0 {
                    rt.eval_ticks = rt.eval_ticks.wrapping_add(1);
                    if (rt.eval_ticks & 0xFF) == 0
                        && rt.self_pid > 1
                        && crate::host_ec::procs().is_killed(rt.self_pid)
                    {
                        return Err("killed".into());
                    }
                }
                pc = (pc as isize + off as isize) as usize;
            }
            Op::JumpIfFalse(r, off) => {
                if !rt.vm_regs[bp + r as usize].is_truthy() {
                    pc = (pc as isize + off as isize) as usize;
                } else {
                    pc += 1;
                }
            }
            Op::JumpIfTrue(r, off) => {
                if rt.vm_regs[bp + r as usize].is_truthy() {
                    pc = (pc as isize + off as isize) as usize;
                } else {
                    pc += 1;
                }
            }
            Op::Not(dst, src) => {
                let b = !rt.vm_regs[bp + src as usize].is_truthy();
                rt.vm_regs[bp + dst as usize] = Value::bool(b);
                pc += 1;
            }
            Op::IsNil(dst, src) => {
                let b = rt.vm_regs[bp + src as usize].is_nil();
                rt.vm_regs[bp + dst as usize] = Value::bool(b);
                pc += 1;
            }
            Op::IsSome(dst, src) => {
                let b = !rt.vm_regs[bp + src as usize].is_nil();
                rt.vm_regs[bp + dst as usize] = Value::bool(b);
                pc += 1;
            }
            Op::IsKeyword(dst, src) => {
                let b = rt.vm_regs[bp + src as usize].as_atom().is_some();
                rt.vm_regs[bp + dst as usize] = Value::bool(b);
                pc += 1;
            }
            Op::IsString(dst, src) => {
                let b = rt.vm_regs[bp + src as usize].as_str_owned().is_some();
                rt.vm_regs[bp + dst as usize] = Value::bool(b);
                pc += 1;
            }
            Op::IsSymbol(dst, src) => {
                let b = rt.vm_regs[bp + src as usize].as_symbol().is_some();
                rt.vm_regs[bp + dst as usize] = Value::bool(b);
                pc += 1;
            }
            Op::IsVec(dst, src) => {
                let v = &rt.vm_regs[bp + src as usize];
                let b = matches!(v.payload_ref(), Some(HeapPayload::Vec(_)))
                    && !v.raw_meta().map_get(&Value::keyword("__ec_queue")).is_truthy();
                rt.vm_regs[bp + dst as usize] = Value::bool(b);
                pc += 1;
            }
            Op::IsMap(dst, src) => {
                let b = rt.vm_regs[bp + src as usize].is_map_like();
                rt.vm_regs[bp + dst as usize] = Value::bool(b);
                pc += 1;
            }
            Op::IsInt(dst, src) => {
                let b = rt.vm_regs[bp + src as usize].is_integer();
                rt.vm_regs[bp + dst as usize] = Value::bool(b);
                pc += 1;
            }
            Op::Keyword(dst, src) => {
                let v = &rt.vm_regs[bp + src as usize];
                let out = if v.as_atom().is_some() {
                    v.clone()
                } else if let Some(s) = v.as_str_owned() {
                    Value::keyword(&s)
                } else if let Some(sym) = v.as_symbol() {
                    Value::atom(sym)
                } else {
                    Value::nil()
                };
                rt.vm_regs[bp + dst as usize] = out;
                pc += 1;
            }
            Op::ResetAtom(dst, ar, vr) => {
                let new_val = rt.vm_regs[bp + vr as usize].clone();
                let _ = atom_reset(&rt.vm_regs[bp + ar as usize], new_val.clone());
                rt.vm_regs[bp + dst as usize] = new_val;
                pc += 1;
            }
            Op::IsEmpty(dst, src) => {
                let sv = &rt.vm_regs[bp + src as usize];
                let b = match empty_without_runtime(sv) {
                    Some(b) => b,
                    None => {
                        let v = sv.clone();
                        rt.call_builtin("empty?", &[v])?.is_truthy()
                    }
                };
                rt.vm_regs[bp + dst as usize] = Value::bool(b);
                pc += 1;
            }
            Op::IsPos(dst, src) => {
                let v = &rt.vm_regs[bp + src as usize];
                let b = if let Some(i) = v.as_int() {
                    i > 0
                } else if let Some(f) = v.as_float() {
                    f > 0.0
                } else if v.is_number() {
                    crate::value::numeric_partial_cmp(v, &Value::int(0)) == Some(std::cmp::Ordering::Greater)
                } else {
                    break Err(format!("pos? requires a number: {}", v));
                };
                rt.vm_regs[bp + dst as usize] = Value::bool(b);
                pc += 1;
            }
            Op::ToBool(dst, src) => {
                let b = rt.vm_regs[bp + src as usize].is_truthy();
                rt.vm_regs[bp + dst as usize] = Value::bool(b);
                pc += 1;
            }
            Op::Seq(dst, src) => {
                let v = rt.vm_regs[bp + src as usize].clone();
                rt.vm_regs[bp + dst as usize] = rt.call_builtin("seq", &[v])?;
                pc += 1;
            }
            Op::NotEmpty(dst, src) => {
                let v = &rt.vm_regs[bp + src as usize];
                rt.vm_regs[bp + dst as usize] = if matches!(v.payload_ref(), Some(HeapPayload::LazySeq(_))) {
                    let original = v.clone();
                    if rt.call_builtin("seq", std::slice::from_ref(&original))?.is_truthy() {
                        original
                    } else {
                        Value::nil()
                    }
                } else if value_count(v) == 0 {
                    Value::nil()
                } else {
                    v.clone()
                };
                pc += 1;
            }
            Op::Add(dst, a, b) => {
                let va = &rt.vm_regs[bp + a as usize];
                let vb = &rt.vm_regs[bp + b as usize];
                rt.vm_regs[bp + dst as usize] = match (va.as_int(), vb.as_int()) {
                    (Some(x), Some(y)) => match x.checked_add(y) {
                        Some(z) => Value::int(z),
                        None => Value::bigint(crate::numeric::BigInt::from_i128(x as i128 + y as i128)),
                    },
                    _ => match crate::value::numeric_add(va, vb) {
                        Ok(v) => v,
                        Err(e) => break Err(e),
                    },
                };
                pc += 1;
            }
            Op::Sub(dst, a, b) => {
                let va = &rt.vm_regs[bp + a as usize];
                let vb = &rt.vm_regs[bp + b as usize];
                rt.vm_regs[bp + dst as usize] = match (va.as_int(), vb.as_int()) {
                    (Some(x), Some(y)) => match x.checked_sub(y) {
                        Some(z) => Value::int(z),
                        None => Value::bigint(crate::numeric::BigInt::from_i128(x as i128 - y as i128)),
                    },
                    _ => match crate::value::numeric_sub(va, vb) {
                        Ok(v) => v,
                        Err(e) => break Err(e),
                    },
                };
                pc += 1;
            }
            Op::Mul(dst, a, b) => {
                let va = &rt.vm_regs[bp + a as usize];
                let vb = &rt.vm_regs[bp + b as usize];
                rt.vm_regs[bp + dst as usize] = match (va.as_int(), vb.as_int()) {
                    (Some(x), Some(y)) => match x.checked_mul(y) {
                        Some(z) => Value::int(z),
                        None => Value::bigint(crate::numeric::BigInt::from_i128(x as i128 * y as i128)),
                    },
                    _ => match crate::value::numeric_mul(va, vb) {
                        Ok(v) => v,
                        Err(e) => break Err(e),
                    },
                };
                pc += 1;
            }
            Op::BitAnd(dst, a, b) => {
                let x = rt.vm_regs[bp + a as usize].as_int().unwrap_or(0);
                let y = rt.vm_regs[bp + b as usize].as_int().unwrap_or(0);
                rt.vm_regs[bp + dst as usize] = Value::int(x & y);
                pc += 1;
            }
            Op::BitOr(dst, a, b) => {
                let x = rt.vm_regs[bp + a as usize].as_int().unwrap_or(0);
                let y = rt.vm_regs[bp + b as usize].as_int().unwrap_or(0);
                rt.vm_regs[bp + dst as usize] = Value::int(x | y);
                pc += 1;
            }
            Op::BitXor(dst, a, b) => {
                let x = rt.vm_regs[bp + a as usize].as_int().unwrap_or(0);
                let y = rt.vm_regs[bp + b as usize].as_int().unwrap_or(0);
                rt.vm_regs[bp + dst as usize] = Value::int(x ^ y);
                pc += 1;
            }
            Op::BitShl(dst, a, b) => {
                let x = rt.vm_regs[bp + a as usize].as_int().unwrap_or(0);
                let y = rt.vm_regs[bp + b as usize].as_int().unwrap_or(0);
                rt.vm_regs[bp + dst as usize] = Value::int(x.wrapping_shl(y as u32));
                pc += 1;
            }
            Op::BitShr(dst, a, b) => {
                let x = rt.vm_regs[bp + a as usize].as_int().unwrap_or(0);
                let y = rt.vm_regs[bp + b as usize].as_int().unwrap_or(0);
                rt.vm_regs[bp + dst as usize] = Value::int(x.wrapping_shr(y as u32));
                pc += 1;
            }
            Op::Quot(dst, a, b) => {
                let va = &rt.vm_regs[bp + a as usize];
                let vb = &rt.vm_regs[bp + b as usize];
                match (va.as_int(), vb.as_int()) {
                    (Some(x), Some(y)) => {
                        if y == 0 {
                            break Err("division by zero".into());
                        }
                        rt.vm_regs[bp + dst as usize] = match x.checked_div(y) {
                            Some(q) => Value::int(q),
                            None => Value::bigint(
                                crate::numeric::BigInt::parse_decimal(&(-(x as i128)).to_string()).unwrap(),
                            ),
                        };
                    }
                    _ if va.is_integer() && vb.is_integer() => {
                        let args = [va.clone(), vb.clone()];
                        rt.vm_regs[bp + dst as usize] = match rt.call_builtin("quot", &args) {
                            Ok(v) => v,
                            Err(e) => break Err(e),
                        };
                    }
                    _ => {
                        let y = num_as_f64(vb);
                        if y == 0.0 {
                            break Err("division by zero".into());
                        }
                        rt.vm_regs[bp + dst as usize] = Value::int((num_as_f64(va) / y).trunc() as i64);
                    }
                }
                pc += 1;
            }
            Op::Rem(dst, a, b) => {
                let va = &rt.vm_regs[bp + a as usize];
                let vb = &rt.vm_regs[bp + b as usize];
                match (va.as_int(), vb.as_int()) {
                    (Some(x), Some(y)) => {
                        if y == 0 {
                            break Err("division by zero".into());
                        }
                        rt.vm_regs[bp + dst as usize] = Value::int(x.wrapping_rem(y));
                    }
                    _ if va.is_integer() && vb.is_integer() => {
                        let args = [va.clone(), vb.clone()];
                        rt.vm_regs[bp + dst as usize] = match rt.call_builtin("rem", &args) {
                            Ok(v) => v,
                            Err(e) => break Err(e),
                        };
                    }
                    _ => {
                        let y = num_as_f64(vb);
                        if y == 0.0 {
                            break Err("division by zero".into());
                        }
                        rt.vm_regs[bp + dst as usize] = Value::float(num_as_f64(va) % y);
                    }
                }
                pc += 1;
            }
            Op::Lt(dst, a, b) => {
                let va = &rt.vm_regs[bp + a as usize];
                let vb = &rt.vm_regs[bp + b as usize];
                let r = match (va.as_int(), vb.as_int()) {
                    (Some(x), Some(y)) => x < y,
                    _ if va.is_number() && vb.is_number() => {
                        crate::value::numeric_partial_cmp(va, vb) == Some(std::cmp::Ordering::Less)
                    }
                    _ => crate::value::compare_terms(va, vb) == std::cmp::Ordering::Less,
                };
                rt.vm_regs[bp + dst as usize] = Value::bool(r);
                pc += 1;
            }
            Op::Le(dst, a, b) => {
                let va = &rt.vm_regs[bp + a as usize];
                let vb = &rt.vm_regs[bp + b as usize];
                let r = match (va.as_int(), vb.as_int()) {
                    (Some(x), Some(y)) => x <= y,
                    _ if va.is_number() && vb.is_number() => {
                        matches!(
                            crate::value::numeric_partial_cmp(va, vb),
                            Some(std::cmp::Ordering::Less | std::cmp::Ordering::Equal)
                        )
                    }
                    _ => crate::value::compare_terms(va, vb) != std::cmp::Ordering::Greater,
                };
                rt.vm_regs[bp + dst as usize] = Value::bool(r);
                pc += 1;
            }
            Op::Gt(dst, a, b) => {
                let va = &rt.vm_regs[bp + a as usize];
                let vb = &rt.vm_regs[bp + b as usize];
                let r = match (va.as_int(), vb.as_int()) {
                    (Some(x), Some(y)) => x > y,
                    _ if va.is_number() && vb.is_number() => {
                        crate::value::numeric_partial_cmp(va, vb) == Some(std::cmp::Ordering::Greater)
                    }
                    _ => crate::value::compare_terms(va, vb) == std::cmp::Ordering::Greater,
                };
                rt.vm_regs[bp + dst as usize] = Value::bool(r);
                pc += 1;
            }
            Op::Ge(dst, a, b) => {
                let va = &rt.vm_regs[bp + a as usize];
                let vb = &rt.vm_regs[bp + b as usize];
                let r = match (va.as_int(), vb.as_int()) {
                    (Some(x), Some(y)) => x >= y,
                    _ if va.is_number() && vb.is_number() => {
                        matches!(
                            crate::value::numeric_partial_cmp(va, vb),
                            Some(std::cmp::Ordering::Greater | std::cmp::Ordering::Equal)
                        )
                    }
                    _ => crate::value::compare_terms(va, vb) != std::cmp::Ordering::Less,
                };
                rt.vm_regs[bp + dst as usize] = Value::bool(r);
                pc += 1;
            }
            Op::Eq(dst, a, b) => {
                let va = &rt.vm_regs[bp + a as usize];
                let vb = &rt.vm_regs[bp + b as usize];
                let r = if EvalRuntime::needs_lazy_eq(va, vb) {
                    let a_cl = va.clone();
                    let b_cl = vb.clone();
                    rt.values_eq(&a_cl, &b_cl)?
                } else {
                    va == vb
                };
                rt.vm_regs[bp + dst as usize] = Value::bool(r);
                pc += 1;
            }
            Op::Neq(dst, a, b) => {
                let va = &rt.vm_regs[bp + a as usize];
                let vb = &rt.vm_regs[bp + b as usize];
                let r = if EvalRuntime::needs_lazy_eq(va, vb) {
                    let a_cl = va.clone();
                    let b_cl = vb.clone();
                    !rt.values_eq(&a_cl, &b_cl)?
                } else {
                    va != vb
                };
                rt.vm_regs[bp + dst as usize] = Value::bool(r);
                pc += 1;
            }
            Op::Max(dst, a, b) => {
                let va = &rt.vm_regs[bp + a as usize];
                let vb = &rt.vm_regs[bp + b as usize];
                rt.vm_regs[bp + dst as usize] = match (va.as_int(), vb.as_int()) {
                    (Some(x), Some(y)) => Value::int(x.max(y)),
                    _ if va.is_number() && vb.is_number() => {
                        if va.is_nan_float() || vb.is_nan_float() {
                            Value::float(f64::NAN)
                        } else if crate::value::numeric_partial_cmp(va, vb) == Some(std::cmp::Ordering::Greater) {
                            va.clone()
                        } else {
                            vb.clone()
                        }
                    }
                    _ => break Err(format!("max requires numbers: {} and {}", va, vb)),
                };
                pc += 1;
            }
            Op::Min(dst, a, b) => {
                let va = &rt.vm_regs[bp + a as usize];
                let vb = &rt.vm_regs[bp + b as usize];
                rt.vm_regs[bp + dst as usize] = match (va.as_int(), vb.as_int()) {
                    (Some(x), Some(y)) => Value::int(x.min(y)),
                    _ if va.is_number() && vb.is_number() => {
                        if va.is_nan_float() || vb.is_nan_float() {
                            Value::float(f64::NAN)
                        } else if crate::value::numeric_partial_cmp(va, vb) == Some(std::cmp::Ordering::Less) {
                            va.clone()
                        } else {
                            vb.clone()
                        }
                    }
                    _ => break Err(format!("min requires numbers: {} and {}", va, vb)),
                };
                pc += 1;
            }
            Op::MakeVec(dst, base, len) => {
                let start = bp + base as usize;
                let n = len as usize;
                let mut items = crate::value::take_pooled_vec(n);
                for i in 0..n {
                    items.push(std::mem::replace(&mut rt.vm_regs[start + i], Value::nil()));
                }
                rt.vm_regs[bp + dst as usize] = Value::vec(items);
                pc += 1;
            }
            Op::MakeVecWithCap(dst, cap_r) => {
                let cap = rt.vm_regs[bp + cap_r as usize]
                    .as_int()
                    .unwrap_or(0)
                    .clamp(0, 1 << 20) as usize;
                rt.vm_regs[bp + dst as usize] = Value::vec(Vec::with_capacity(cap));
                pc += 1;
            }
            Op::MakeShapeMap(dst, sid, base, len) => {
                let start = bp + base as usize;
                let n = len as usize;
                let mut values = Vec::with_capacity(n);
                for i in 0..n {
                    values.push(std::mem::replace(&mut rt.vm_regs[start + i], Value::nil()));
                }
                rt.vm_regs[bp + dst as usize] = Value::shape_map(ShapeId(sid), values);
                pc += 1;
            }
            Op::MakeMap(dst, base, pairs) => {
                let mut m = Value::empty_map();
                let start = bp + base as usize;
                for i in 0..pairs as usize {
                    let k = std::mem::replace(&mut rt.vm_regs[start + i * 2], Value::nil());
                    let v = std::mem::replace(&mut rt.vm_regs[start + i * 2 + 1], Value::nil());
                    m = m.map_assoc(k, v);
                }
                rt.vm_regs[bp + dst as usize] = m;
                pc += 1;
            }
            Op::GetKw(dst, mr, aid) => {
                let out = rt.vm_regs[bp + mr as usize].map_get_atom(AtomId(aid));
                rt.vm_regs[bp + dst as usize] = out;
                pc += 1;
            }
            Op::GetKwDefault(dst, mr, aid, dr) => {
                let out = match rt.vm_regs[bp + mr as usize].map_get_atom_opt(AtomId(aid)) {
                    Some(v) => v,
                    None => rt.vm_regs[bp + dr as usize].clone(),
                };
                rt.vm_regs[bp + dst as usize] = out;
                pc += 1;
            }
            Op::MapGet(dst, mr, kr) => {
                let m = rt.vm_regs[bp + mr as usize].clone();
                let k = rt.vm_regs[bp + kr as usize].clone();
                let out = match m.payload_ref() {
                    Some(HeapPayload::Vec(xs)) => {
                        k.as_int().and_then(|i| if i >= 0 { xs.get(i as usize).cloned() } else { None }).unwrap_or_else(Value::nil)
                    }
                    Some(HeapPayload::Tuple(xs)) => {
                        k.as_int().and_then(|i| if i >= 0 { xs.get(i as usize).cloned() } else { None }).unwrap_or_else(Value::nil)
                    }
                    Some(HeapPayload::Set(_)) | Some(HeapPayload::SortedSet { .. }) => {
                        rt.call_builtin("get", &[m, k])?
                    }
                    Some(HeapPayload::SortedMap { cmp, .. }) if cmp.is_some() => {
                        rt.call_builtin("get", &[m, k])?
                    }
                    _ => m.map_get(&k),
                };
                rt.vm_regs[bp + dst as usize] = out;
                pc += 1;
            }
            Op::MapGetDefault(dst, mr, kr, dr) => {
                let m = rt.vm_regs[bp + mr as usize].clone();
                let k = rt.vm_regs[bp + kr as usize].clone();
                let d = rt.vm_regs[bp + dr as usize].clone();
                let out = match m.payload_ref() {
                    Some(HeapPayload::Vec(xs)) => {
                        k.as_int().and_then(|i| if i >= 0 { xs.get(i as usize).cloned() } else { None }).unwrap_or(d)
                    }
                    Some(HeapPayload::Tuple(xs)) => {
                        k.as_int().and_then(|i| if i >= 0 { xs.get(i as usize).cloned() } else { None }).unwrap_or(d)
                    }
                    Some(HeapPayload::Set(_)) | Some(HeapPayload::SortedSet { .. }) => {
                        rt.call_builtin("get", &[m, k, d])?
                    }
                    Some(HeapPayload::SortedMap { cmp, .. }) if cmp.is_some() => {
                        rt.call_builtin("get", &[m, k, d])?
                    }
                    _ => {
                        if m.map_contains_key(&k) {
                            m.map_get(&k)
                        } else {
                            d
                        }
                    }
                };
                rt.vm_regs[bp + dst as usize] = out;
                pc += 1;
            }
            Op::AssocMove(dst, mr, kr, vr) => {
                // Move key and value out of their fresh temp registers so no zombie
                // reference lingers in `vm_regs` across loop iterations (defeating FBIP!).
                let k = if kr != mr && kr != vr {
                    std::mem::replace(&mut rt.vm_regs[bp + kr as usize], Value::nil())
                } else {
                    rt.vm_regs[bp + kr as usize].clone()
                };
                let v = if vr != mr {
                    std::mem::replace(&mut rt.vm_regs[bp + vr as usize], Value::nil())
                } else {
                    rt.vm_regs[bp + vr as usize].clone()
                };
                let m = std::mem::replace(&mut rt.vm_regs[bp + mr as usize], Value::nil());
                rt.vm_regs[bp + dst as usize] = if matches!(m.payload_ref(), Some(HeapPayload::Vec(_))) {
                    if let Some(i) = k.as_int() {
                        if i >= 0 {
                            m.vec_assoc(i as usize, v)
                        } else {
                            m
                        }
                    } else {
                        m
                    }
                } else if matches!(m.payload_ref(), Some(HeapPayload::SortedMap { .. })) {
                    rt.call_builtin("assoc", &[m, k, v])?
                } else {
                    m.map_assoc(k, v)
                };
                pc += 1;
            }
            Op::ConjMove(dst, cr, ir) => {
                let item = if ir != cr {
                    std::mem::replace(&mut rt.vm_regs[bp + ir as usize], Value::nil())
                } else {
                    rt.vm_regs[bp + ir as usize].clone()
                };
                let coll = std::mem::replace(&mut rt.vm_regs[bp + cr as usize], Value::nil());
                rt.vm_regs[bp + dst as usize] = if coll.is_nil() {
                    Value::list_from_slice(&[item])
                } else if coll.is_empty_list() {
                    let meta = coll.meta();
                    let out = Value::cons(item, Value::empty_list());
                    if meta.is_nil() { out } else { out.with_meta(meta) }
                } else if matches!(coll.payload_ref(), Some(HeapPayload::Vec(_))) {
                    coll.vec_conj(item)
                } else if matches!(coll.payload_ref(), Some(HeapPayload::SortedSet { .. })) {
                    rt.call_builtin("conj", &[coll, item])?
                } else if coll.is_set_like() {
                    coll.set_conj(item)
                } else if coll.is_map_like() {
                    rt.call_builtin("conj", &[coll, item])?
                } else if matches!(coll.payload_ref(), Some(HeapPayload::Cons(_, _))) {
                    let meta = coll.meta();
                    let out = Value::cons(item, coll.unwrap_meta().clone());
                    if meta.is_nil() { out } else { out.with_meta(meta) }
                } else {
                    rt.call_builtin("conj", &[coll, item])?
                };
                pc += 1;
            }
            Op::Contains(dst, cr, kr) => {
                let coll = rt.vm_regs[bp + cr as usize].clone();
                let key = rt.vm_regs[bp + kr as usize].clone();
                let hit = match coll.payload_ref() {
                    Some(HeapPayload::SortedMap { cmp, .. }) if cmp.is_some() => {
                        rt.call_builtin("contains?", &[coll, key])?.is_truthy()
                    }
                    Some(HeapPayload::SortedSet { cmp, .. }) if cmp.is_some() => {
                        rt.call_builtin("contains?", &[coll, key])?.is_truthy()
                    }
                    Some(HeapPayload::ChampMap(_))
                    | Some(HeapPayload::ShapeMap { .. })
                    | Some(HeapPayload::SortedMap { .. }) => coll.map_contains_key(&key),
                    Some(HeapPayload::Set(_)) | Some(HeapPayload::SortedSet { .. }) => {
                        coll.set_contains(&key)
                    }
                    Some(HeapPayload::Vec(xs)) => {
                        key.as_int().map_or(false, |i| i >= 0 && (i as usize) < xs.len())
                    }
                    Some(HeapPayload::Tuple(xs)) => {
                        key.as_int().map_or(false, |i| i >= 0 && (i as usize) < xs.len())
                    }
                    _ => coll.as_str(&mut [0; 5]).is_some_and(|s| {
                        key.as_int().is_some_and(|i| i >= 0 && (i as usize) < s.chars().count())
                    }),
                };
                rt.vm_regs[bp + dst as usize] = Value::bool(hit);
                pc += 1;
            }
            Op::Reduced(dst, sr) => {
                let v = rt.vm_regs[bp + sr as usize].clone();
                rt.vm_regs[bp + dst as usize] = Value::reduced(v);
                pc += 1;
            }
            Op::IsReduced(dst, sr) => {
                let is_r = matches!(
                    rt.vm_regs[bp + sr as usize].as_heap().map(|h| &h.payload),
                    Some(HeapPayload::Reduced(_))
                );
                rt.vm_regs[bp + dst as usize] = Value::bool(is_r);
                pc += 1;
            }
            Op::UnwrapReduced(dst, sr) => {
                let out = match rt.vm_regs[bp + sr as usize].as_heap().map(|h| &h.payload) {
                    Some(HeapPayload::Reduced(inner)) => inner.clone(),
                    _ => rt.vm_regs[bp + sr as usize].clone(),
                };
                rt.vm_regs[bp + dst as usize] = out;
                pc += 1;
            }
            Op::Inc(dst, sr) => {
                let v = &rt.vm_regs[bp + sr as usize];
                rt.vm_regs[bp + dst as usize] = if let Some(i) = v.as_int() {
                    match i.checked_add(1) {
                        Some(n) => Value::int(n),
                        None => Value::bigint(crate::numeric::BigInt::from_i128(i as i128 + 1)),
                    }
                } else {
                    match crate::value::numeric_add(v, &Value::int(1)) {
                        Ok(res) => res,
                        Err(e) => break Err(e),
                    }
                };
                pc += 1;
            }
            Op::Dec(dst, sr) => {
                let v = &rt.vm_regs[bp + sr as usize];
                rt.vm_regs[bp + dst as usize] = if let Some(i) = v.as_int() {
                    match i.checked_sub(1) {
                        Some(n) => Value::int(n),
                        None => Value::bigint(crate::numeric::BigInt::from_i128(i as i128 - 1)),
                    }
                } else {
                    match crate::value::numeric_sub(v, &Value::int(1)) {
                        Ok(res) => res,
                        Err(e) => break Err(e),
                    }
                };
                pc += 1;
            }
            Op::Identical(dst, a, b) => {
                let same = rt.vm_regs[bp + a as usize].identical(&rt.vm_regs[bp + b as usize]);
                rt.vm_regs[bp + dst as usize] = Value::bool(same);
                pc += 1;
            }
            Op::Dissoc(dst, mr, kr) => {
                let k = rt.vm_regs[bp + kr as usize].clone();
                let m = if dst == mr {
                    std::mem::replace(&mut rt.vm_regs[bp + mr as usize], Value::nil())
                } else {
                    rt.vm_regs[bp + mr as usize].clone()
                };
                rt.vm_regs[bp + dst as usize] = m.map_dissoc(&k);
                pc += 1;
            }
            Op::DissocMove(dst, mr, kr) => {
                let k = rt.vm_regs[bp + kr as usize].clone();
                let m = std::mem::replace(&mut rt.vm_regs[bp + mr as usize], Value::nil());
                rt.vm_regs[bp + dst as usize] = m.map_dissoc(&k);
                pc += 1;
            }
            Op::Subvec(dst, vr, sr) => {
                let start = rt.vm_regs[bp + sr as usize].as_int().unwrap_or(0).max(0) as usize;
                let out = if let Some(HeapPayload::Vec(xs)) = rt.vm_regs[bp + vr as usize].payload_ref() {
                    if start >= xs.len() {
                        Value::vec(Vec::new())
                    } else {
                        Value::vec(xs[start..].to_vec())
                    }
                } else {
                    Value::vec(Vec::new())
                };
                rt.vm_regs[bp + dst as usize] = out;
                pc += 1;
            }
            Op::SubvecEnd(dst, vr, sr, er) => {
                let start = rt.vm_regs[bp + sr as usize].as_int().unwrap_or(0).max(0) as usize;
                let end = rt.vm_regs[bp + er as usize].as_int().unwrap_or(0).max(0) as usize;
                let out = if let Some(HeapPayload::Vec(xs)) = rt.vm_regs[bp + vr as usize].payload_ref() {
                    let e = end.min(xs.len());
                    if start >= e {
                        Value::vec(Vec::new())
                    } else {
                        Value::vec(xs[start..e].to_vec())
                    }
                } else {
                    Value::vec(Vec::new())
                };
                rt.vm_regs[bp + dst as usize] = out;
                pc += 1;
            }
            Op::MakeClosure(dst, fid, syms_ci, base, cap_count) => {
                let tmpl = rt.get_user_fn_cached(fid as usize);
                let mut env = tmpl.env.as_deref().cloned().unwrap_or_default();
                if let Some(HeapPayload::Vec(syms)) = ch.consts[syms_ci as usize].as_heap().map(|h| &h.payload) {
                    for i in 0..(cap_count as usize) {
                        if let Some(sym) = syms[i].as_symbol() {
                            env.insert(sym, rt.vm_regs[bp + base as usize + i].clone());
                        }
                    }
                }
                let mut uf = (*tmpl).clone();
                uf.env = Some(Arc::new(env));
                rt.vm_regs[bp + dst as usize] = Value::boxed_closure(Arc::new(uf));
                pc += 1;
            }
            Op::StrIndexOf(dst, sr, nr) => {
                let mut sb1 = [0u8; 5];
                let mut sb2 = [0u8; 5];
                let res = match (
                    rt.vm_regs[bp + sr as usize].as_str(&mut sb1),
                    rt.vm_regs[bp + nr as usize].as_str(&mut sb2),
                ) {
                    (Some(hay), Some(needle)) => match hay.find(needle) {
                        Some(byte_idx) => {
                            let ci = if hay.is_ascii() {
                                byte_idx
                            } else {
                                hay[..byte_idx].chars().count()
                            };
                            Value::int(ci as i64)
                        }
                        None => Value::nil(),
                    },
                    _ => Value::nil(),
                };
                rt.vm_regs[bp + dst as usize] = res;
                pc += 1;
            }
            Op::Assoc(dst, mr, kr, vr) => {
                let k = if kr != mr && kr != vr {
                    std::mem::replace(&mut rt.vm_regs[bp + kr as usize], Value::nil())
                } else {
                    rt.vm_regs[bp + kr as usize].clone()
                };
                let v = if vr != mr {
                    std::mem::replace(&mut rt.vm_regs[bp + vr as usize], Value::nil())
                } else {
                    rt.vm_regs[bp + vr as usize].clone()
                };
                let tail_dead = matches!(ch.code.get(pc + 1), Some(Op::Return(r)) if *r == dst);
                let m = if dst == mr || (tail_dead && mr != kr && mr != vr) {
                    std::mem::replace(&mut rt.vm_regs[bp + mr as usize], Value::nil())
                } else {
                    rt.vm_regs[bp + mr as usize].clone()
                };
                rt.vm_regs[bp + dst as usize] = if let Some(HeapPayload::Vec(xs)) = m.payload_ref() {
                    let meta = m.meta();
                    if let Some(i) = k.as_int() {
                        let idx = i as usize;
                        if i >= 0 && idx < xs.len() {
                            let mut nv = xs.clone();
                            nv[idx] = v;
                            let out = Value::vec(nv);
                            if meta.is_nil() { out } else { out.with_meta(meta) }
                        } else if i >= 0 && idx == xs.len() {
                            let mut nv = xs.clone();
                            nv.push(v);
                            let out = Value::vec(nv);
                            if meta.is_nil() { out } else { out.with_meta(meta) }
                        } else {
                            m
                        }
                    } else {
                        m
                    }
                } else if matches!(m.payload_ref(), Some(HeapPayload::SortedMap { .. })) {
                    rt.call_builtin("assoc", &[m, k, v])?
                } else {
                    m.map_assoc(k, v)
                };
                pc += 1;
            }
            Op::Conj(dst, cr, ir) => {
                let item = if ir != cr {
                    std::mem::replace(&mut rt.vm_regs[bp + ir as usize], Value::nil())
                } else {
                    rt.vm_regs[bp + ir as usize].clone()
                };
                let tail_dead = matches!(ch.code.get(pc + 1), Some(Op::Return(r)) if *r == dst);
                let coll = if dst == cr || (tail_dead && cr != ir) {
                    std::mem::replace(&mut rt.vm_regs[bp + cr as usize], Value::nil())
                } else {
                    rt.vm_regs[bp + cr as usize].clone()
                };
                rt.vm_regs[bp + dst as usize] = if coll.is_nil() {
                    Value::list_from_slice(&[item])
                } else if coll.is_empty_list() {
                    let meta = coll.meta();
                    let out = Value::cons(item, Value::empty_list());
                    if meta.is_nil() { out } else { out.with_meta(meta) }
                } else if matches!(coll.payload_ref(), Some(HeapPayload::Vec(_))) {
                    coll.vec_conj(item)
                } else if matches!(coll.payload_ref(), Some(HeapPayload::SortedSet { .. })) {
                    rt.call_builtin("conj", &[coll, item])?
                } else if coll.is_set_like() {
                    coll.set_conj(item)
                } else if coll.is_map_like() {
                    rt.call_builtin("conj", &[coll, item])?
                } else if matches!(coll.payload_ref(), Some(HeapPayload::Cons(_, _))) {
                    let meta = coll.meta();
                    let out = Value::cons(item, coll.unwrap_meta().clone());
                    if meta.is_nil() { out } else { out.with_meta(meta) }
                } else {
                    rt.call_builtin("conj", &[coll, item])?
                };
                pc += 1;
            }
            Op::Nth(dst, cr, ir) => {
                let idx = rt.vm_regs[bp + ir as usize].as_int().unwrap_or(0).max(0) as usize;
                let cv = &rt.vm_regs[bp + cr as usize];
                let mut res = Value::nil();
                if let Some(p) = cv.payload_ref() {
                    match p {
                        HeapPayload::Vec(xs) => {
                            if let Some(v) = xs.get(idx) {
                                res = v.clone();
                            }
                        }
                        HeapPayload::Tuple(xs) => {
                            if let Some(v) = xs.get(idx) {
                                res = v.clone();
                            }
                        }
                        HeapPayload::Cons(_, _) => {
                            let mut cur = cv.clone();
                            let mut i = 0;
                            while let Some(HeapPayload::Cons(hd, tl)) = cur.payload_ref() {
                                if i == idx {
                                    res = hd.clone();
                                    break;
                                }
                                cur = tl.clone();
                                i += 1;
                            }
                        }
                        _ => {}
                    }
                }
                rt.vm_regs[bp + dst as usize] = res;
                pc += 1;
            }
            Op::Count(dst, cr) => {
                let sv = &rt.vm_regs[bp + cr as usize];
                let n = if matches!(sv.payload_ref(), Some(HeapPayload::LazySeq(_))) {
                    let v = sv.clone();
                    rt.call_builtin("count", &[v])?.as_int().unwrap_or(0)
                } else {
                    value_count(sv) as i64
                };
                rt.vm_regs[bp + dst as usize] = Value::int(n);
                pc += 1;
            }
            Op::First(dst, cr) => {
                let cv = &rt.vm_regs[bp + cr as usize];
                let res = match cv.payload_ref() {
                    Some(HeapPayload::Vec(xs)) => xs.first().cloned().unwrap_or_else(Value::nil),
                    Some(HeapPayload::Tuple(xs)) => xs.first().cloned().unwrap_or_else(Value::nil),
                    Some(HeapPayload::Cons(hd, _)) => hd.clone(),
                    _ => {
                        let owned = cv.clone();
                        rt.seq_first(&owned)?
                    }
                };
                rt.vm_regs[bp + dst as usize] = res;
                pc += 1;
            }
            Op::Second(dst, cr) => {
                let cv = &rt.vm_regs[bp + cr as usize];
                let res = match cv.payload_ref() {
                    Some(HeapPayload::Vec(xs)) => xs.get(1).cloned().unwrap_or_else(Value::nil),
                    Some(HeapPayload::Tuple(xs)) => xs.get(1).cloned().unwrap_or_else(Value::nil),
                    Some(HeapPayload::Cons(_, tl)) => {
                        if let Some(HeapPayload::Cons(hd2, _)) = tl.payload_ref() {
                            hd2.clone()
                        } else {
                            let t = tl.clone();
                            rt.seq_first(&t)?
                        }
                    }
                    _ => {
                        let owned = cv.clone();
                        let r = rt.seq_rest(&owned)?;
                        rt.seq_first(&r)?
                    }
                };
                rt.vm_regs[bp + dst as usize] = res;
                pc += 1;
            }
            Op::ToVec(dst, cr) => {
                let cv = rt.vm_regs[bp + cr as usize].clone();
                rt.vm_regs[bp + dst as usize] = match cv.payload_ref() {
                    Some(HeapPayload::Vec(_)) => cv.unwrap_meta().clone(),
                    Some(HeapPayload::ChampMap(_))
                    | Some(HeapPayload::ShapeMap { .. })
                    | Some(HeapPayload::SortedMap { .. }) => {
                        if EvalRuntime::is_eduction_val(&cv) {
                            Value::vec(rt.seq_to_vec_forced(&cv)?)
                        } else {
                            let entries = cv.map_entries();
                            Value::vec(entries.into_iter().map(|(k, v)| Value::vec(vec![k, v])).collect())
                        }
                    }
                    Some(HeapPayload::Set(_)) | Some(HeapPayload::SortedSet { .. }) => {
                        Value::vec(cv.set_elems())
                    }
                    Some(HeapPayload::Tuple(xs)) => Value::vec(xs.to_vec()),
                    None | Some(HeapPayload::Str { .. } | HeapPayload::Cons(_, _) | HeapPayload::LazySeq(_)) => {
                        Value::vec(rt.seq_to_vec_forced(&cv)?)
                    }
                    Some(_) => {
                        let mut out = Vec::new();
                        let mut cur = cv;
                        while !EvalRuntime::is_forced_empty(&cur) {
                            let h = rt.seq_first(&cur)?;
                            out.push(h);
                            cur = rt.seq_rest(&cur)?;
                        }
                        Value::vec(out)
                    }
                };
                pc += 1;
            }
            Op::Str(dst, base, argc) => {
                let start = bp + base as usize;
                let argc_u = argc as usize;
                let result = str_values(&rt.vm_regs[start..start + argc_u]);
                rt.vm_regs[bp + dst as usize] = result;
                pc += 1;
            }
            Op::StrLen(dst, src) => {
                let v = &rt.vm_regs[bp + src as usize];
                let cnt = if v.is_short_str() {
                    let (buf, len) = v.short_str_bytes();
                    let bs = &buf[..len];
                    if bs.is_ascii() {
                        len
                    } else {
                        std::str::from_utf8(bs).map(|s| s.chars().count()).unwrap_or(len)
                    }
                } else if let Some(HeapPayload::Str { buf, start, len }) = v.as_heap().map(|h| &h.payload) {
                    let bs = &buf[*start as usize..(*start + *len) as usize];
                    if bs.is_ascii() {
                        *len as usize
                    } else {
                        std::str::from_utf8(bs).map(|s| s.chars().count()).unwrap_or(*len as usize)
                    }
                } else {
                    value_to_string_loose(v).chars().count()
                };
                rt.vm_regs[bp + dst as usize] = Value::int(cnt as i64);
                pc += 1;
            }
            Op::StrDowncase(dst, src) => {
                let v = &rt.vm_regs[bp + src as usize];
                let out = if v.is_short_str() {
                    let (buf, len) = v.short_str_bytes();
                    let bs = &buf[..len];
                    if bs.is_ascii() && !bs.iter().any(|b| b.is_ascii_uppercase()) {
                        v.clone()
                    } else {
                        let s = std::str::from_utf8(bs).unwrap_or("").to_lowercase();
                        Value::string(&s)
                    }
                } else if let Some(HeapPayload::Str { buf, start, len }) = v.as_heap().map(|h| &h.payload) {
                    let bs = &buf[*start as usize..(*start + *len) as usize];
                    if bs.is_ascii() && !bs.iter().any(|b| b.is_ascii_uppercase()) {
                        v.clone()
                    } else {
                        let s = std::str::from_utf8(bs).unwrap_or("").to_lowercase();
                        Value::string(&s)
                    }
                } else {
                    Value::string(&value_to_string_loose(v).to_lowercase())
                };
                rt.vm_regs[bp + dst as usize] = out;
                pc += 1;
            }
            Op::StrUpcase(dst, src) => {
                let v = &rt.vm_regs[bp + src as usize];
                let out = if v.is_short_str() {
                    let (buf, len) = v.short_str_bytes();
                    let bs = &buf[..len];
                    if bs.is_ascii() && !bs.iter().any(|b| b.is_ascii_lowercase()) {
                        v.clone()
                    } else {
                        let s = std::str::from_utf8(bs).unwrap_or("").to_uppercase();
                        Value::string(&s)
                    }
                } else if let Some(HeapPayload::Str { buf, start, len }) = v.as_heap().map(|h| &h.payload) {
                    let bs = &buf[*start as usize..(*start + *len) as usize];
                    if bs.is_ascii() && !bs.iter().any(|b| b.is_ascii_lowercase()) {
                        v.clone()
                    } else {
                        let s = std::str::from_utf8(bs).unwrap_or("").to_uppercase();
                        Value::string(&s)
                    }
                } else {
                    Value::string(&value_to_string_loose(v).to_uppercase())
                };
                rt.vm_regs[bp + dst as usize] = out;
                pc += 1;
            }
            Op::StrStartsWith(dst, sr, pr) => {
                let sv = &rt.vm_regs[bp + sr as usize];
                let pv = &rt.vm_regs[bp + pr as usize];
                let s_short;
                let p_short;
                let s_owned;
                let p_owned;
                let sb: &[u8] = if sv.is_short_str() {
                    let (buf, len) = sv.short_str_bytes();
                    s_short = buf;
                    &s_short[..len]
                } else if let Some(HeapPayload::Str { buf, start, len }) = sv.as_heap().map(|h| &h.payload) {
                    &buf[*start as usize..(*start + *len) as usize]
                } else {
                    s_owned = value_to_string_loose(sv);
                    s_owned.as_bytes()
                };
                let pb: &[u8] = if pv.is_short_str() {
                    let (buf, len) = pv.short_str_bytes();
                    p_short = buf;
                    &p_short[..len]
                } else if let Some(HeapPayload::Str { buf, start, len }) = pv.as_heap().map(|h| &h.payload) {
                    &buf[*start as usize..(*start + *len) as usize]
                } else {
                    p_owned = value_to_string_loose(pv);
                    p_owned.as_bytes()
                };
                rt.vm_regs[bp + dst as usize] = Value::bool(sb.starts_with(pb));
                pc += 1;
            }
            Op::StrSplit(dst, sr, sepr) => {
                let mut sb1 = [0u8; 5];
                let mut sb2 = [0u8; 5];
                let s_owned;
                let sep_owned;
                let s: &str = match rt.vm_regs[bp + sr as usize].as_str(&mut sb1) {
                    Some(st) => st,
                    None => {
                        s_owned = value_to_string_loose(&rt.vm_regs[bp + sr as usize]);
                        &s_owned
                    }
                };
                let sep: &str = match rt.vm_regs[bp + sepr as usize].as_str(&mut sb2) {
                    Some(st) => st,
                    None => {
                        sep_owned = value_to_string_loose(&rt.vm_regs[bp + sepr as usize]);
                        &sep_owned
                    }
                };
                let parts: Vec<Value> = if sep.is_empty() {
                    s.chars()
                        .map(|c| {
                            let mut cb = [0u8; 4];
                            Value::string(c.encode_utf8(&mut cb))
                        })
                        .collect()
                } else {
                    s.split(sep).map(Value::string).collect()
                };
                rt.vm_regs[bp + dst as usize] = Value::vec(parts);
                pc += 1;
            }
            Op::StrSlice2(dst, sr, st) => {
                let sv = &rt.vm_regs[bp + sr as usize];
                let raw_start = rt.vm_regs[bp + st as usize].as_int().unwrap_or(0);
                let out = if let Some(HeapPayload::Str { buf, start, len }) = sv.as_heap().map(|h| &h.payload) {
                    let bs = &buf[*start as usize..(*start + *len) as usize];
                    if bs.is_ascii() {
                        let n = *len as usize;
                        let s_i = if raw_start < 0 { (n as i64 + raw_start).max(0) as usize } else { (raw_start as usize).min(n) };
                        Value::str_slice(Arc::clone(buf), *start + s_i as u32, (n - s_i) as u32)
                    } else {
                        let s = std::str::from_utf8(bs).unwrap_or("");
                        let chars: Vec<char> = s.chars().collect();
                        let s_i = if raw_start < 0 { (chars.len() as i64 + raw_start).max(0) as usize } else { (raw_start as usize).min(chars.len()) };
                        let sliced: String = chars[s_i..].iter().collect();
                        Value::string(&sliced)
                    }
                } else if sv.is_short_str() {
                    let (buf, len) = sv.short_str_bytes();
                    let bs = &buf[..len];
                    if bs.is_ascii() {
                        let s_i = if raw_start < 0 { (len as i64 + raw_start).max(0) as usize } else { (raw_start as usize).min(len) };
                        Value::string(std::str::from_utf8(&bs[s_i..]).unwrap_or(""))
                    } else {
                        let s = std::str::from_utf8(bs).unwrap_or("");
                        let chars: Vec<char> = s.chars().collect();
                        let s_i = if raw_start < 0 { (chars.len() as i64 + raw_start).max(0) as usize } else { (raw_start as usize).min(chars.len()) };
                        let sliced: String = chars[s_i..].iter().collect();
                        Value::string(&sliced)
                    }
                } else {
                    let s = value_to_string_loose(sv);
                    let chars: Vec<char> = s.chars().collect();
                    let s_i = if raw_start < 0 { (chars.len() as i64 + raw_start).max(0) as usize } else { (raw_start as usize).min(chars.len()) };
                    let sliced: String = chars[s_i..].iter().collect();
                    Value::string(&sliced)
                };
                rt.vm_regs[bp + dst as usize] = out;
                pc += 1;
            }
            Op::StrSlice3(dst, sr, st, ln) => {
                let sv = &rt.vm_regs[bp + sr as usize];
                let raw_start = rt.vm_regs[bp + st as usize].as_int().unwrap_or(0);
                let take = rt.vm_regs[bp + ln as usize].as_int().unwrap_or(0).max(0) as usize;
                let out = if let Some(HeapPayload::Str { buf, start, len }) = sv.as_heap().map(|h| &h.payload) {
                    let bs = &buf[*start as usize..(*start + *len) as usize];
                    if bs.is_ascii() {
                        let n = *len as usize;
                        let s_i = if raw_start < 0 { (n as i64 + raw_start).max(0) as usize } else { (raw_start as usize).min(n) };
                        let e_i = (s_i + take).min(n);
                        Value::str_slice(Arc::clone(buf), *start + s_i as u32, (e_i - s_i) as u32)
                    } else {
                        let s = std::str::from_utf8(bs).unwrap_or("");
                        let chars: Vec<char> = s.chars().collect();
                        let s_i = if raw_start < 0 { (chars.len() as i64 + raw_start).max(0) as usize } else { (raw_start as usize).min(chars.len()) };
                        let e_i = (s_i + take).min(chars.len());
                        let sliced: String = chars[s_i..e_i].iter().collect();
                        Value::string(&sliced)
                    }
                } else if sv.is_short_str() {
                    let (buf, len) = sv.short_str_bytes();
                    let bs = &buf[..len];
                    if bs.is_ascii() {
                        let s_i = if raw_start < 0 { (len as i64 + raw_start).max(0) as usize } else { (raw_start as usize).min(len) };
                        let e_i = (s_i + take).min(len);
                        Value::string(std::str::from_utf8(&bs[s_i..e_i]).unwrap_or(""))
                    } else {
                        let s = std::str::from_utf8(bs).unwrap_or("");
                        let chars: Vec<char> = s.chars().collect();
                        let s_i = if raw_start < 0 { (chars.len() as i64 + raw_start).max(0) as usize } else { (raw_start as usize).min(chars.len()) };
                        let e_i = (s_i + take).min(chars.len());
                        let sliced: String = chars[s_i..e_i].iter().collect();
                        Value::string(&sliced)
                    }
                } else {
                    let s = value_to_string_loose(sv);
                    let chars: Vec<char> = s.chars().collect();
                    let s_i = if raw_start < 0 { (chars.len() as i64 + raw_start).max(0) as usize } else { (raw_start as usize).min(chars.len()) };
                    let e_i = (s_i + take).min(chars.len());
                    let sliced: String = chars[s_i..e_i].iter().collect();
                    Value::string(&sliced)
                };
                rt.vm_regs[bp + dst as usize] = out;
                pc += 1;
            }
            Op::Name(dst, src) => {
                let v = &rt.vm_regs[bp + src as usize];
                let out = if let Some(s) = v.as_str_owned() {
                    Value::string(&s)
                } else {
                    let s = if let Some(a) = v.as_atom() {
                        atom_name(a)
                    } else if let Some(sym) = v.as_symbol() {
                        atom_name(sym)
                    } else {
                        value_to_string_loose(v)
                    };
                    let short = s.split_once('/').map(|(_, r)| r).unwrap_or(&s);
                    Value::string(short)
                };
                rt.vm_regs[bp + dst as usize] = out;
                pc += 1;
            }
            Op::CallUserFn(fid, dst, base, argc) => {
                let arg_start = bp + base as usize;
                let argc_u = argc as usize;
                // Zero-Arc-clone, zero-Vec-alloc fast path for already-tiered x86-64 JIT callees!
                if let Some(val) = try_hot_jit_call_borrowed(rt, fid as usize, arg_start, argc_u) {
                    for i in 0..argc_u {
                        rt.vm_regs[arg_start + i] = Value::nil();
                    }
                    rt.vm_regs[bp + dst as usize] = val;
                    pc += 1;
                    continue;
                }
                let callee_bc_opt = rt
                    .get_bc_fn_cached(fid as usize)
                    .or_else(|| rt.maybe_promote_bc_fn(fid as usize));
                if let Some(callee_bc) = callee_bc_opt {
                    if let Some(callee_ai) = callee_bc.select_index(argc_u) {
                        let callee_ch = &callee_bc.arities[callee_ai];
                        // Hot leaf Option C x86_64 fast-path: zero VmFrame push and zero Vec alloc!
                        if let Some(val) = try_auto_tier_call_regs(rt, callee_ch, arg_start, argc_u) {
                            for i in 0..argc_u {
                                rt.vm_regs[arg_start + i] = Value::nil();
                            }
                            rt.vm_regs[bp + dst as usize] = val;
                            pc += 1;
                            continue;
                        }
                        // Zero-allocation iterative frame push directly on `rt.vm_regs`!
                        // Temp arg window [arg_start..arg_start+argc_u] is dead after the call:
                        // move values out so uniquely-owned collections stay rc == 1 (FBIP!).
                        let new_bp = bp + ch.num_regs as usize;
                        ensure_reg_window(&mut rt.vm_regs, new_bp, callee_ch.num_regs as usize);
                        let fixed = callee_ch.arity as usize;
                        for i in 0..fixed {
                            rt.vm_regs[new_bp + i] =
                                std::mem::replace(&mut rt.vm_regs[arg_start + i], Value::nil());
                        }
                        if callee_ch.is_variadic {
                            rt.vm_regs[new_bp + fixed] = if argc_u > fixed {
                                let mut rest = Value::empty_list();
                                for i in (fixed..argc_u).rev() {
                                    let v = std::mem::replace(&mut rt.vm_regs[arg_start + i], Value::nil());
                                    rest = Value::cons(v, rest);
                                }
                                rest
                            } else {
                                Value::nil()
                            };
                        }
                        frames.push(VmFrame {
                            bc: cur_bc,
                            arity_idx: cur_arity_idx,
                            pc: pc + 1,
                            bp,
                            ret_dst: dst,
                        });
                        cur_bc = callee_bc;
                        cur_arity_idx = callee_ai;
                        bp = new_bp;
                        pc = 0;
                        continue;
                    }
                }
                // Fallback to tree-walker for uncompiled / closure-capturing UserFn
                let mut call_args: Vec<Value> = Vec::with_capacity(argc_u);
                for i in 0..argc_u {
                    call_args.push(std::mem::replace(&mut rt.vm_regs[arg_start + i], Value::nil()));
                }
                let uf = rt.get_user_fn_cached(fid as usize);
                let res = match rt.call_user_fn(&uf, &call_args) {
                    Ok(v) => v,
                    Err(e) => break Err(e),
                };
                rt.vm_regs[bp + dst as usize] = res;
                pc += 1;
            }
            Op::CallBuiltin(sym_id, dst, base, argc) => {
                let arg_start = bp + base as usize;
                let n = argc as usize;
                // Temp arg window [base..base+n] is dead after Op::CallBuiltin: move values out
                // without bumping Arc refcounts.
                let res = if n <= 8 {
                    let mut stack_args: [Value; 8] = std::array::from_fn(|_| Value::nil());
                    for i in 0..n {
                        stack_args[i] = std::mem::replace(&mut rt.vm_regs[arg_start + i], Value::nil());
                    }
                    rt.call_symbol_builtin(AtomId(sym_id), &stack_args[..n])
                } else {
                    let mut heap_args: Vec<Value> = Vec::with_capacity(n);
                    for i in 0..n {
                        heap_args.push(std::mem::replace(&mut rt.vm_regs[arg_start + i], Value::nil()));
                    }
                    rt.call_symbol_builtin(AtomId(sym_id), &heap_args)
                };
                let val = match res {
                    Ok(v) => v,
                    Err(e) => break Err(e),
                };
                rt.vm_regs[bp + dst as usize] = val;
                pc += 1;
            }
            Op::CallPrim(fast_id, dst, base, argc) => {
                let arg_start = bp + base as usize;
                let n = argc as usize;
                let res = if n <= 8 {
                    let mut stack_args: [Value; 8] = std::array::from_fn(|_| Value::nil());
                    for i in 0..n {
                        stack_args[i] = std::mem::replace(&mut rt.vm_regs[arg_start + i], Value::nil());
                    }
                    rt.call_fast_op_id(fast_id, &stack_args[..n])
                } else {
                    let mut heap_args: Vec<Value> = Vec::with_capacity(n);
                    for i in 0..n {
                        heap_args.push(std::mem::replace(&mut rt.vm_regs[arg_start + i], Value::nil()));
                    }
                    rt.call_fast_op_id(fast_id, &heap_args)
                };
                let val = match res {
                    Ok(v) => v,
                    Err(e) => break Err(e),
                };
                rt.vm_regs[bp + dst as usize] = val;
                pc += 1;
            }
            Op::CallDynamic(fn_r, dst, base, argc) => {
                let callee = std::mem::replace(&mut rt.vm_regs[bp + fn_r as usize], Value::nil());
                let arg_start = bp + base as usize;
                let n = argc as usize;
                // Direct bytecode frame push for non-capturing UserFn closures:
                // avoids apply_value Vec clone so uniquely-owned args stay rc == 1 (FBIP!).
                if let Some(HeapPayload::Closure { func_id, captures, .. }) = callee.payload_ref() {
                    if captures.is_empty() {
                    let fid = *func_id as usize;
                    if let Some(val) = try_hot_jit_call_borrowed(rt, fid, arg_start, n) {
                        for i in 0..n {
                            rt.vm_regs[arg_start + i] = Value::nil();
                        }
                        rt.vm_regs[bp + dst as usize] = val;
                        pc += 1;
                        continue;
                    }
                    let callee_bc_opt = rt
                        .get_bc_fn_cached(fid)
                        .or_else(|| rt.maybe_promote_bc_fn(fid));
                    if let Some(callee_bc) = callee_bc_opt {
                        if let Some(callee_ai) = callee_bc.select_index(n) {
                            let callee_ch = &callee_bc.arities[callee_ai];
                            if let Some(val) = try_auto_tier_call_regs(rt, callee_ch, arg_start, n) {
                                for i in 0..n {
                                    rt.vm_regs[arg_start + i] = Value::nil();
                                }
                                rt.vm_regs[bp + dst as usize] = val;
                                pc += 1;
                                continue;
                            }
                            let new_bp = bp + ch.num_regs as usize;
                            ensure_reg_window(&mut rt.vm_regs, new_bp, callee_ch.num_regs as usize);
                            let fixed = callee_ch.arity as usize;
                            for i in 0..fixed {
                                rt.vm_regs[new_bp + i] =
                                    std::mem::replace(&mut rt.vm_regs[arg_start + i], Value::nil());
                            }
                            if callee_ch.is_variadic {
                                rt.vm_regs[new_bp + fixed] = if n > fixed {
                                    let mut rest = Value::empty_list();
                                    for i in (fixed..n).rev() {
                                        let v = std::mem::replace(&mut rt.vm_regs[arg_start + i], Value::nil());
                                        rest = Value::cons(v, rest);
                                    }
                                    rest
                                } else {
                                    Value::nil()
                                };
                            }
                            frames.push(VmFrame {
                                bc: cur_bc,
                                arity_idx: cur_arity_idx,
                                pc: pc + 1,
                                bp,
                                ret_dst: dst,
                            });
                            cur_bc = callee_bc;
                            cur_arity_idx = callee_ai;
                            bp = new_bp;
                            pc = 0;
                            continue;
                        }
                    }
                    }
                }
                let res = if let Some((prim_aid, fast_id)) = callee.as_prim() {
                    if n <= 8 {
                        let mut stack_args: [Value; 8] = std::array::from_fn(|_| Value::nil());
                        for i in 0..n {
                            stack_args[i] = std::mem::replace(&mut rt.vm_regs[arg_start + i], Value::nil());
                        }
                        if fast_id != 0 {
                            rt.call_fast_op_id(fast_id, &stack_args[..n])
                        } else {
                            rt.call_symbol_builtin(prim_aid, &stack_args[..n])
                        }
                    } else {
                        let mut heap_args: Vec<Value> = Vec::with_capacity(n);
                        for i in 0..n {
                            heap_args.push(std::mem::replace(&mut rt.vm_regs[arg_start + i], Value::nil()));
                        }
                        if fast_id != 0 {
                            rt.call_fast_op_id(fast_id, &heap_args)
                        } else {
                            rt.call_symbol_builtin(prim_aid, &heap_args)
                        }
                    }
                } else if n <= 8 {
                    let mut stack_args: [Value; 8] = std::array::from_fn(|_| Value::nil());
                    for i in 0..n {
                        stack_args[i] = std::mem::replace(&mut rt.vm_regs[arg_start + i], Value::nil());
                    }
                    rt.apply_value(&callee, &stack_args[..n])
                } else {
                    let mut heap_args: Vec<Value> = Vec::with_capacity(n);
                    for i in 0..n {
                        heap_args.push(std::mem::replace(&mut rt.vm_regs[arg_start + i], Value::nil()));
                    }
                    rt.apply_value(&callee, &heap_args)
                };
                let res = match res {
                    Ok(v) => v,
                    Err(e) => break Err(e),
                };
                rt.vm_regs[bp + dst as usize] = res;
                pc += 1;
            }
            Op::BufNew(dst, cap_r) => {
                let cap = rt.vm_regs[bp + cap_r as usize]
                    .as_int()
                    .unwrap_or(64)
                    .clamp(0, 64 * 1024 * 1024) as usize;
                rt.vm_regs[bp + dst as usize] = Value::int(crate::byte_buf::tl_buf_new(cap));
                pc += 1;
            }
            Op::BufPush(dst, buf_r, val_r) => {
                let id = rt.vm_regs[bp + buf_r as usize]
                    .as_int()
                    .ok_or_else(|| "ec.buf/push!: invalid buf id".to_string());
                let id = match id {
                    Ok(i) => i,
                    Err(e) => break Err(e),
                };
                if let Err(e) = crate::byte_buf::tl_buf_push(id, &rt.vm_regs[bp + val_r as usize]) {
                    break Err(e);
                }
                rt.vm_regs[bp + dst as usize] = Value::int(id);
                pc += 1;
            }
            Op::BufPushU8(dst, buf_r, byte_r) => {
                let id = match rt.vm_regs[bp + buf_r as usize].as_int() {
                    Some(i) => i,
                    None => break Err("ec.buf/push-u8!: invalid buf id".to_string()),
                };
                let b = match rt.vm_regs[bp + byte_r as usize].as_int() {
                    Some(n) => (n & 0xff) as u8,
                    None => break Err("ec.buf/push-u8!: invalid byte".to_string()),
                };
                if let Err(e) = crate::byte_buf::tl_buf_push_u8(id, b) {
                    break Err(e);
                }
                rt.vm_regs[bp + dst as usize] = Value::int(id);
                pc += 1;
            }
            Op::BufFreeze(dst, buf_r) => {
                let id = match rt.vm_regs[bp + buf_r as usize].as_int() {
                    Some(i) => i,
                    None => break Err("ec.buf/freeze: invalid buf id".to_string()),
                };
                let raw = match crate::byte_buf::tl_buf_take(id) {
                    Ok(r) => r,
                    Err(e) => break Err(e),
                };
                let st = match String::from_utf8(raw) {
                    Ok(s) => s,
                    Err(e) => break Err(format!("ec.buf/freeze: invalid utf8: {}", e)),
                };
                rt.vm_regs[bp + dst as usize] = Value::string(&st);
                pc += 1;
            }
            Op::Throw(src) => {
                let v = rt.vm_regs[bp + src as usize].clone();
                break Err(crate::macro_eval::throw_to_err(v));
            }
            Op::TryPush(rel_off, ex_reg) => {
                let catch_pc = (pc as isize + rel_off as isize) as usize;
                handlers.push(TryHandler {
                    frame_depth: frames.len(),
                    catch_pc,
                    ex_reg,
                    bp,
                    bc: Arc::clone(&cur_bc),
                    arity_idx: cur_arity_idx,
                });
                rt.try_depth += 1;
                pc += 1;
            }
            Op::TryPop => {
                if handlers.pop().is_some() {
                    rt.try_depth = rt.try_depth.saturating_sub(1);
                }
                pc += 1;
            }
            Op::Return(src) => {
                let ret_val = std::mem::replace(&mut rt.vm_regs[bp + src as usize], Value::nil());
                let clear_end = (bp + ch.num_regs as usize).min(rt.vm_regs.len());
                for slot in &mut rt.vm_regs[bp..clear_end] {
                    if !slot.is_nil() {
                        *slot = Value::nil();
                    }
                }
                if let Some(prev) = frames.pop() {
                    cur_bc = prev.bc;
                    cur_arity_idx = prev.arity_idx;
                    pc = prev.pc;
                    bp = prev.bp;
                    rt.vm_regs[bp + prev.ret_dst as usize] = ret_val;
                } else {
                    break Ok(ret_val);
                }
            }
        }
        };
        match step_res {
            Ok(v) => break 'outer Ok(v),
            Err(e) => {
                if e != "killed" {
                    if let Some(h) = handlers.pop() {
                        rt.try_depth = rt.try_depth.saturating_sub(1);
                        frames.truncate(h.frame_depth);
                        cur_bc = h.bc;
                        cur_arity_idx = h.arity_idx;
                        bp = h.bp;
                        pc = h.catch_pc;
                        let thrown = crate::macro_eval::recover_thrown(&e)
                            .unwrap_or_else(|| Value::string(&e));
                        rt.vm_regs[bp + h.ex_reg as usize] = thrown;
                        continue 'outer;
                    }
                }
                break 'outer Err(e);
            }
        }
    };

    if !handlers.is_empty() {
        rt.try_depth = rt.try_depth.saturating_sub(handlers.len());
    }
    // Restore stack watermark (keep allocated capacity for zero-alloc subsequent frames!)
    rt.vm_regs.truncate(entry_sp);
    result
}

/// Fast stack decimal formatter for signed `i64` (handles `i64::MIN` safely without `std::fmt`).
#[inline]
pub(crate) fn fmt_i64_stack(n: i64, buf: &mut [u8; 24]) -> &[u8] {
    let mut u = n.unsigned_abs();
    let mut i = 24usize;
    if u == 0 {
        i -= 1;
        buf[i] = b'0';
    } else {
        while u >= 100 {
            let rem = (u % 100) as usize;
            u /= 100;
            i -= 2;
            buf[i] = b'0' + (rem / 10) as u8;
            buf[i + 1] = b'0' + (rem % 10) as u8;
        }
        if u >= 10 {
            i -= 2;
            buf[i] = b'0' + (u / 10) as u8;
            buf[i + 1] = b'0' + (u % 10) as u8;
        } else {
            i -= 1;
            buf[i] = b'0' + u as u8;
        }
    }
    if n < 0 {
        i -= 1;
        buf[i] = b'-';
    }
    &buf[i..24]
}

#[inline]
pub(crate) fn push_value_str_bytes(v: &Value, out: &mut Vec<u8>) {
    use std::io::Write as _;
    if v.is_nil() {
        return;
    }
    if v.is_short_str() {
        let (buf, len) = v.short_str_bytes();
        out.extend_from_slice(&buf[..len]);
        return;
    }
    if let Some(n) = v.as_int() {
        let mut ibuf = [0u8; 24];
        out.extend_from_slice(fmt_i64_stack(n, &mut ibuf));
        return;
    }
    if let Some(b) = v.as_bool() {
        out.extend_from_slice(if b { b"true" } else { b"false" });
        return;
    }
    if let Some(a) = v.as_atom() {
        out.push(b':');
        out.extend_from_slice(atom_name(a).as_bytes());
        return;
    }
    if let Some(sym) = v.as_symbol() {
        out.extend_from_slice(atom_name(sym).as_bytes());
        return;
    }
    if let Some(h) = v.as_heap() {
        match &h.payload {
            HeapPayload::Str { buf, start, len } | HeapPayload::Bytes { buf, start, len } => {
                out.extend_from_slice(&buf[*start as usize..(*start + *len) as usize]);
                return;
            }
            _ => {}
        }
    }
    let _ = write!(out, "{}", v);
}

/// Enchant concatenates binary components before testing UTF-8 validity. Two
/// individually invalid slices can therefore form one valid string.
pub(crate) fn str_values(values: &[Value]) -> Value {
    let raw = |v: &Value| matches!(v.as_heap().map(|h| &h.payload), Some(HeapPayload::Bytes { .. }));
    match values {
        [] => return Value::string(""),
        [only] if !raw(only) => return value_to_str_single(only),
        _ if !values.iter().any(raw) => return concat_values_to_str(values),
        _ => {}
    }

    let mut bytes = Vec::new();
    for value in values {
        if let Some(HeapPayload::Bytes { buf, start, len }) = value.as_heap().map(|h| &h.payload) {
            bytes.extend_from_slice(&buf[*start as usize..(*start + *len) as usize]);
        } else {
            push_value_str_bytes(value, &mut bytes);
        }
    }
    match std::str::from_utf8(&bytes) {
        Ok(text) => Value::string(text),
        Err(_) => Value::bytes(&bytes),
    }
}

#[inline]
fn value_to_str_single(v: &Value) -> Value {
    if v.is_nil() {
        return Value::string("");
    }
    if v.is_short_str()
        || matches!(v.as_heap().map(|h| &h.payload), Some(HeapPayload::Str { .. }))
    {
        return v.clone();
    }
    if let Some(n) = v.as_int() {
        let mut ibuf = [0u8; 24];
        let s = fmt_i64_stack(n, &mut ibuf);
        // SAFETY: fmt_i64_stack only writes ASCII '-' and '0'..='9'.
        return Value::string(unsafe { std::str::from_utf8_unchecked(s) });
    }
    if let Some(b) = v.as_bool() {
        return Value::string(if b { "true" } else { "false" });
    }
    if let Some(a) = v.as_atom() {
        let nm = atom_name(a);
        let nb = nm.as_bytes();
        if nb.len() < 64 {
            let mut stack = [0u8; 64];
            stack[0] = b':';
            stack[1..1 + nb.len()].copy_from_slice(nb);
            return Value::string(unsafe { std::str::from_utf8_unchecked(&stack[..1 + nb.len()]) });
        }
        let mut out = String::with_capacity(1 + nb.len());
        out.push(':');
        out.push_str(&nm);
        return Value::string(&out);
    }
    if let Some(sym) = v.as_symbol() {
        return Value::string(&atom_name(sym));
    }
    if let Some(h) = v.as_heap() {
        if let HeapPayload::Bytes { buf, start, len } = &h.payload {
            let slice = &buf[*start as usize..(*start + *len) as usize];
            return Value::string(&String::from_utf8_lossy(slice));
        }
    }
    let mut out = String::with_capacity(24);
    let _ = std::fmt::Write::write_fmt(&mut out, format_args!("{}", v));
    Value::string(&out)
}

thread_local! {
    static VM_STR_SCRATCH: std::cell::RefCell<Vec<u8>> =
        std::cell::RefCell::new(Vec::with_capacity(128));
}

#[inline]
pub(crate) fn concat_values_to_str(vals: &[Value]) -> Value {
    VM_STR_SCRATCH.with(|cell| {
        if let Ok(mut buf) = cell.try_borrow_mut() {
            buf.clear();
            for v in vals {
                push_value_str_bytes(v, &mut buf);
            }
            debug_assert!(std::str::from_utf8(&buf).is_ok());
            // SAFETY: every branch of push_value_str_bytes appends valid UTF-8 bytes.
            let res = Value::string(unsafe { std::str::from_utf8_unchecked(&buf) });
            if buf.capacity() > 4096 {
                buf.clear();
                buf.shrink_to(256);
            }
            res
        } else {
            let mut buf = Vec::with_capacity(64);
            for v in vals {
                push_value_str_bytes(v, &mut buf);
            }
            debug_assert!(std::str::from_utf8(&buf).is_ok());
            Value::string(unsafe { std::str::from_utf8_unchecked(&buf) })
        }
    })
}

#[allow(dead_code)]
fn push_value_str_loose(v: &Value, out: &mut String) {
    use std::fmt::Write as _;
    if v.is_nil() {
        return;
    }
    if v.is_short_str() {
        let (buf, len) = v.short_str_bytes();
        if let Ok(s) = std::str::from_utf8(&buf[..len]) {
            out.push_str(s);
            return;
        }
    }
    if let Some(i) = v.as_int() {
        let _ = write!(out, "{}", i);
        return;
    }
    if let Some(b) = v.as_bool() {
        out.push_str(if b { "true" } else { "false" });
        return;
    }
    if let Some(HeapPayload::Str { buf, start, len }) = v.as_heap().map(|h| &h.payload) {
        if let Ok(s) = std::str::from_utf8(&buf[*start as usize..(*start + *len) as usize]) {
            out.push_str(s);
            return;
        }
    }
    out.push_str(&value_to_string_loose(v));
}

#[cfg(test)]
mod fbip_liveness_tests {
    use super::*;

    #[test]
    fn op_reads_reg_allows_fbip_move_across_is_pos_and_is_empty() {
        // Previously, Op::IsPos / Op::IsEmpty / Op::Seq / Op::IsKeyword / Op::NotEmpty /
        // Op::ToBool / Op::ResetAtom fell into `_ => true` in op_reads_reg, preventing
        // optimize_fbip_moves from promoting Move(tmp, acc) -> MoveConsume(tmp, acc).
        let mut code = vec![
            Op::Move(2, 1),          // copy acc (reg 1) into arg reg 2
            Op::IsPos(3, 0),         // reads reg 0 only (NOT reg 1!)
            Op::ConjMove(4, 2, 3),   // conj into moved reg 2
            Op::MoveConsume(1, 4),   // overwrites acc (reg 1)
            Op::Jump(-4),            // loop back-edge
        ];
        optimize_fbip_moves(&mut code);
        assert!(
            matches!(code[0], Op::MoveConsume(2, 1)),
            "expected Move(2, 1) to promote to MoveConsume(2, 1), got {:?}",
            code[0]
        );
    }

    #[test]
    fn fbip_preserves_shared_vector_immutability() {
        // When reg 1 is read again by Op::IsEmpty(_, 1) after Move(2, 1), it must NOT promote.
        let mut code = vec![
            Op::Move(2, 1),
            Op::IsEmpty(3, 1),       // reads reg 1!
            Op::ConjMove(4, 2, 3),
            Op::Return(4),
        ];
        optimize_fbip_moves(&mut code);
        assert!(
            matches!(code[0], Op::Move(2, 1)),
            "expected Move(2, 1) to stay Move when reg 1 is read later, got {:?}",
            code[0]
        );
    }

    #[test]
    fn cfg_fbip_promotes_assoc_in_then_branch_when_else_reads_map() {
        // Previously, linear scan saw `Op::Dissoc(_, 1, _)` in the mutually-exclusive
        // `else` branch and refused to promote `Op::Assoc(_, 1, _, _)` in the `then` branch!
        let mut code = vec![
            Op::JumpIfFalse(0, 3),   // 0: if !cond jump to else (pc 3)
            Op::Assoc(4, 1, 2, 3),   // 1: then branch: assoc reg 1 -> reg 4
            Op::Jump(2),             // 2: jump to end (pc 4)
            Op::Dissoc(4, 1, 2),     // 3: else branch: reads reg 1
            Op::Return(4),           // 4: return reg 4
        ];
        optimize_fbip_moves(&mut code);
        assert!(
            matches!(code[1], Op::AssocMove(4, 1, 2, 3)),
            "expected then-branch Assoc to promote to AssocMove, got {:?}",
            code[1]
        );
        assert!(
            matches!(code[3], Op::DissocMove(4, 1, 2)),
            "expected else-branch Dissoc to promote to DissocMove, got {:?}",
            code[3]
        );
    }

    #[test]
    fn cfg_fbip_allows_move_inside_try_when_catch_does_not_read_reg() {
        // Inside `try`/`finally` where the handler only closes a resource (reg 5)
        // and never touches the accumulator (reg 1), `Conj` must promote to `ConjMove`,
        // while a handler that DOES read reg 1 must block promotion.
        let mut code_ok = vec![
            Op::TryPush(4, 6),       // 0: catch at pc 4
            Op::Conj(4, 1, 2),       // 1: conj reg 1
            Op::TryPop,              // 2: pop try
            Op::Return(4),           // 3: normal return
            Op::IsNil(7, 5),         // 4: catch/finally touches reg 5 only
            Op::Throw(6),            // 5: rethrow
        ];
        optimize_fbip_moves(&mut code_ok);
        assert!(
            matches!(code_ok[1], Op::ConjMove(4, 1, 2)),
            "expected Conj inside try to promote when handler does not read reg 1, got {:?}",
            code_ok[1]
        );

        let mut code_live = vec![
            Op::TryPush(4, 6),       // 0: catch at pc 4
            Op::Conj(4, 1, 2),       // 1: conj reg 1
            Op::TryPop,              // 2: pop try
            Op::Return(4),           // 3: normal return
            Op::Count(7, 1),         // 4: handler READS reg 1!
            Op::Return(7),           // 5
        ];
        optimize_fbip_moves(&mut code_live);
        assert!(
            matches!(code_live[1], Op::Conj(4, 1, 2)),
            "expected Conj inside try to stay Conj when handler reads reg 1, got {:?}",
            code_live[1]
        );
    }

    #[test]
    fn end_to_end_try_finally_and_call1_loop_fbip() {
        let mut rt = EvalRuntime::new(true);
        // Verify:
        // 1. `(try ... (finally ...))` compiles to bytecode (runs finally on normal & throw paths).
        // 2. A loop-containing `fn` promotes to Tier-0 on call #1 and runs `try/finally` faithfully.
        let src = r#"
            (def log (atom []))
            (def try-ok
              (fn []
                (try
                  (loop [i 0 acc []]
                    (if (= i 128) acc (recur (+ i 1) (conj acc i))))
                  (finally (reset! log (conj @log :ok))))))
            (def try-err
              (fn []
                (try
                  (throw :boom)
                  (finally (reset! log (conj @log :err))))))
            (let [v (try-ok)
                  caught (try (try-err) (catch Exception e e))]
              [(count v) caught @log])
        "#;
        let res = rt.eval_source(src.as_bytes()).expect("eval try/finally");
        assert_eq!(format!("{}", res), "[128 :boom [:ok :err]]");
    }

    #[cfg(all(not(target_arch = "wasm32"), target_arch = "x86_64"))]
    #[test]
    fn scratch_jit_deref_makevec_assoc_and_cold_throw_work_without_leaks() {
        let mut rt = EvalRuntime::new(true);
        let src = r#"
            (def build-pair
              (fn [a x]
                (if (< x 0)
                  (throw :neg)
                  (let [m @a
                        v (get m x 0)]
                    [v (+ v 1)]))))
            (let [a (atom {1 10 2 20})
                  out (loop [i 0 acc nil]
                        (if (= i 40) acc (recur (+ i 1) (build-pair a 2))))
                  err (try (build-pair a -1) (catch Exception e e))]
              [out err])
        "#;
        let mark_before = crate::jit_cnp::jit_scratch_mark();
        let res = rt.eval_source(src.as_bytes()).expect("eval scratch jit");
        let mark_after = crate::jit_cnp::jit_scratch_mark();
        assert_eq!(mark_before, mark_after, "JIT scratch arena must be empty after calls & throws");
        assert_eq!(format!("{}", res), "[[20 21] :neg]");
    }
}

/// Returns true for known eager native builtins and `ec.*` host primitives
/// that can be safely dispatched via `Op::CallBuiltin` (never special forms,
/// macros, or control-flow throwers like `ec.core.conditions/throw` / `ec.core.conditions/error`).
fn is_eager_vm_builtin(full_name: &str, short_name: &str) -> bool {
    if crate::macro_eval::is_lazy_embedded_symbol(full_name) {
        return false;
    }
    if crate::macro_eval::is_host_namespace(full_name) {
        return !matches!(full_name, "ec.core.conditions/error" | "ec.core.conditions/throw" | "ec.core.conditions/raise");
    }
    if full_name.starts_with("lists/")
        || full_name.starts_with("File/")
        || full_name.starts_with("Path/")
        || full_name.starts_with("String/")
        || full_name.starts_with("System/")
        || full_name.starts_with("Map/")
        || full_name.starts_with("Enum/")
    {
        return true;
    }
    matches!(
        short_name,
        "+" | "-" | "*" | "/" | "quot" | "rem" | "mod" | "abs" | "inc" | "dec"
            | "max" | "min" | "even?" | "odd?" | "pos?" | "neg?" | "zero?"
            | "bit-and" | "bit-or" | "bit-xor" | "bit-not"
            | "bit-shift-left" | "bit-shift-right" | "unsigned-bit-shift-right"
            | "<" | "<=" | ">" | ">=" | "=" | "not=" | "compare" | "identical?"
            | "not" | "boolean" | "nil?" | "some?" | "true?" | "false?"
            | "number?" | "int?" | "integer?" | "float?" | "string?" | "keyword?"
            | "symbol?" | "vector?" | "map?" | "set?" | "list?" | "seq?" | "coll?"
            | "fn?" | "atom?" | "int" | "float" | "str" | "subs" | "name"
            | "keyword" | "symbol" | "pr-str" | "print" | "println" | "prn"
            | "format" | "read-string" | "vec" | "vector" | "set" | "hash-map"
            | "hash-set" | "list" | "list*" | "cons" | "conj" | "into" | "concat"
            | "first" | "second" | "rest" | "next" | "last" | "butlast" | "nth"
            | "get" | "get-in" | "assoc" | "assoc-in" | "dissoc" | "disj" | "update"
            | "merge" | "keys" | "vals" | "contains?" | "count" | "empty?"
            | "not-empty" | "seq" | "reverse" | "sort" | "sort-by" | "range"
            | "repeat" | "take" | "drop" | "subvec" | "map" | "mapv" | "filter"
            | "filterv" | "remove" | "keep" | "reduce" | "apply" | "some" | "every?" | "group-by"
            | "atom" | "reset!" | "swap!" | "type" | "meta" | "with-meta" | "ex-info"
    )
}

#[cfg(test)]
mod call_builtin_tests {
    use super::*;

    #[test]
    fn reader_functions_keep_the_parent_in_bytecode() {
        let mut rt = EvalRuntime::new(false);
        rt.eval_source(br#"
            (ns vm.reader)
            (defn shifted [k]
              (let [f #(+ k %1 %2) g #(* % 2)]
                (g (f 1 3))))
            (defn rest-count [x]
              (let [f #(+ % (count %&))] (f x 2 3)))
            (defn nested [x]
              (let [f #(let [g #(+ 2 %)] (+ (g 3) %))] (f x)))
            (defn factory [] #(inc %))
        "#).unwrap();
        for n in 0..12 {
            let src = format!(
                "(and (= (shifted {n}) {}) (= (rest-count {n}) {}) (= (nested {n}) {})                  (not (identical? (factory) (factory))))",
                2 * (n + 4), n + 2, n + 5
            );
            assert_eq!(rt.eval_source(src.as_bytes()).unwrap().as_bool(), Some(true), "call {n}");
        }
        for name in ["shifted", "rest-count", "nested", "factory"] {
            let fid = {
                let world = rt.world.read().unwrap();
                let value = &world.ns_vars["vm.reader"][&intern_atom(name)];
                match &value.as_heap().unwrap().payload {
                    HeapPayload::Closure { func_id, .. } => *func_id as usize,
                    _ => panic!("expected function {name}"),
                }
            };
            assert!(rt.get_bc_fn_cached(fid).is_some(), "{name} failed to promote");
        }
    }

    #[test]
    fn promoted_quot_and_rem_preserve_bigints() {
        let mut rt = EvalRuntime::new(true);
        rt.eval_source(b"(defn qr [x y] [(quot x y) (rem x y)])").unwrap();
        let inputs = [
            ("1000000000000000000000000N", "3", "[333333333333333333333333 1]"),
            ("-1000000000000000000000000N", "3", "[-333333333333333333333333 -1]"),
            ("-3", "1000000000000000000000000N", "[0 -3]"),
            ("1000000000000000000000000N", "-3", "[-333333333333333333333333 1]"),
            ("1000000000000000000000000N", "1000000000000000000000001N", "[0 1000000000000000000000000]"),
        ];
        for _ in 0..90 {
            for (a, b, expected) in inputs {
                let source = format!("(qr {a} {b})");
                let got = rt.eval_source(source.as_bytes()).unwrap();
                assert_eq!(got.to_string(), expected, "{source}");
            }
        }
        assert!(rt.eval_source(b"(qr 1000000000000000000000000N 0)").is_err());
    }
    use crate::ecimg::{load_ecimg, save_ecimg_with_options, ImageOptions};

    #[test]
    fn sequence_operations_survive_image_shaking_and_promotion() {
        std::thread::Builder::new()
            .stack_size(32 * 1024 * 1024)
            .spawn(|| {
                let mut rt = EvalRuntime::new(false);
                rt.boot_standard_env(std::path::Path::new("")).unwrap();
                rt.eval_source(r#"
                  (ns sequence.demo)
                  (defn a [s] (first s))
                  (defn b [s] (second s))
                  (defn c [s] (contains? s 1))
                  (defn v [s] (vec s))
                  (defn item [s i] (nth s i))
                  (defn n [s] (count s))
                  (defn sample [s]
                    [(a s) (b s) (c s) (v s) (item s 1) (n s)])
                  (defn probe []
                    [(sample "aλ") (sample "xλ🙂")
                     (vec (not-empty (lazy-seq (list 1))))
                     (not-empty (lazy-seq nil))
                     (vec (eduction (map inc) [1 4 2]))
                     (reduce + 0 (eduction (map inc) [1 4 2]))
                     (try (item [1] 1) (catch Exception e :bounds))
                     (try (item [1] -1) (catch Exception e :negative))
                     (let [[x y] [1]] [x y])
                     (n (conj "café" 2)) (n (cons 0 [1 2]))])
                "#.as_bytes()).unwrap();
                let expect = "[[a λ true [a λ] λ 2] [x λ true [x λ 🙂] λ 3] [1] nil [2 5 3] 10 :bounds :negative [1 nil] 5 3]";
                let opts = ImageOptions {
                    shake: true,
                    roots: vec!["sequence.demo/probe".into()],
                    compile_bytecode: true,
                    strip_bytecode_ast: true,
                    optimize_ast: true,
                    ..Default::default()
                };
                let (bytes, _) = save_ecimg_with_options(&mut rt, &opts).unwrap();
                let mut loaded = load_ecimg(&bytes).unwrap();
                for i in 0..80 {
                    let v = loaded.eval_source(b"(sequence.demo/probe)").unwrap();
                    assert_eq!(v.to_string(), expect, "invocation {}", i + 1);
                }
                assert_eq!(rt.eval_source(b"(sequence.demo/probe)").unwrap().to_string(), expect);
            })
            .unwrap()
            .join()
            .unwrap();
    }

    #[test]
    fn vec_realizes_lazy_heads_and_cons_tails_after_promotion() {
        let mut rt = EvalRuntime::new(false);
        rt.eval_source(b"(defn realize-vector [xs] (vec xs))").unwrap();
        let inputs = br#"[(realize-vector (BeamLisp.LazySeq/from_fun (fn [] nil)))
                          (realize-vector (cons nil (BeamLisp.LazySeq/from_fun (fn [] (list 9)))))
                          (realize-vector (BeamLisp.LazySeq/from_fun (fn [] (list nil))))]"#;
        for _ in 0..8 {
            assert_eq!(rt.eval_source(inputs).unwrap().to_string(), "[[] [nil 9] [nil]]");
        }
    }

    #[test]
    fn compiles_and_executes_ec_and_core_builtins_in_bytecode() {
        let mut rt = EvalRuntime::new(false);
        let src = br#"
          (ns vm.builtin.demo)
          (defn mask-and-len [mode s]
            (let [perms (bit-and mode 511)
                  q (quot perms 64)
                  r (rem perms 64)
                  n (ec.str/length (ec.str/trim s))]
              (+ (+ (* q 100) r) n)))
        "#;
        rt.eval_source(src).expect("eval source");

        // Verify the function compiles to Tier-0 bytecode containing Op::CallBuiltin
        let fid = {
            let w = rt.world.read().unwrap();
            let v = w.ns_vars.get("vm.builtin.demo").unwrap().get(&intern_atom("mask-and-len")).unwrap();
            match &v.as_heap().unwrap().payload {
                HeapPayload::Closure { func_id, .. } => *func_id as usize,
                _ => panic!("expected closure, got {}", v),
            }
        };
        let uf = rt.get_user_fn_cached(fid);
        let bc = compile_user_fn(&mut rt, &uf).expect("mask-and-len should compile to Tier-0 bytecode");
        assert!(
            bc.arities[0].code.iter().any(|op| matches!(op, Op::CallBuiltin(..))),
            "expected Op::CallBuiltin in compiled bytecode: {:?}",
            bc.arities[0].code
        );

        // Also verify ECIMG003 round-trip with --shake and AST stripping!
        let opts = ImageOptions {
            shake: true,
            roots: vec!["vm.builtin.demo/mask-and-len".to_string()],
            compile_bytecode: true,
            strip_bytecode_ast: true,
            keep_macros: false,
            optimize_ast: false,
            prune_pt_prefixes: Vec::new(),
        };
        let (bytes, rep) = save_ecimg_with_options(&mut rt, &opts).expect("save shaken ecimg");
        assert!(rep.bytecode_fns >= 1 && rep.stripped_ast_fns >= 1);

        let mut rt2 = load_ecimg(&bytes).expect("load shaken ecimg");
        let res = rt2
            .eval_source(b"(vm.builtin.demo/mask-and-len 16877 \"hello\")")
            .expect("eval from shaken bytecode");
        // 16877 & 511 = 493 = 7*64 + 45 => 7*100 + 45 + 5 = 750
        assert_eq!(res.as_int(), Some(750));
    }

    #[test]
    fn hot_caller_recompiles_after_each_redefinition() {
        let mut rt = EvalRuntime::new(true);
        rt.eval_source(b"(ns vm.reload) (def OFFSET 0) (defn add-offset [x] (+ x OFFSET))").unwrap();
        let fid = {
            let w = rt.world.read().unwrap();
            let caller = &w.ns_vars["vm.reload"][&intern_atom("add-offset")];
            match &caller.as_heap().unwrap().payload {
                HeapPayload::Closure { func_id, .. } => *func_id as usize,
                _ => panic!("expected a closure"),
            }
        };
        for offset in 0..3 {
            if offset != 0 {
                rt.eval_source(format!("(def OFFSET {offset})").as_bytes()).unwrap();
                assert!(rt.get_bc_fn_cached(fid).is_none());
            }
            for _ in 0..8 {
                let value = rt.eval_source(b"(add-offset 40)").unwrap();
                assert_eq!(value.as_int(), Some(40 + offset));
            }
            assert!(rt.get_bc_fn_cached(fid).is_some(), "lost bytecode at offset {offset}");
        }
    }

    #[test]
    fn load_var_resolves_across_namespaces_and_invalidates_on_redef() {
        let mut rt = EvalRuntime::new(true);
        let src = br#"
            (ns vm.loadvar.a)
            (def TABLE [10 20 30])
            (defn fetch-idx [i] (nth TABLE i))

            (ns vm.loadvar.b)
            (def TABLE [99 88 77])
            (defn sum-a [n]
              (loop [i 0 acc 0]
                (if (>= i n)
                  acc
                  (recur (inc i) (+ acc (vm.loadvar.a/fetch-idx (rem i 3)))))))
        "#;
        rt.eval_source(src).expect("eval source");
        // Calling from ns `vm.loadvar.b` must read `vm.loadvar.a/TABLE`, not `b/TABLE`
        assert_eq!(rt.eval_source(b"(vm.loadvar.b/sum-a 6)").unwrap().as_int(), Some(120));
        // Redefining `vm.loadvar.a/TABLE` must invalidate var_cache
        rt.eval_source(b"(ns vm.loadvar.a) (def TABLE [1 2 3])").unwrap();
        assert_eq!(rt.eval_source(b"(vm.loadvar.b/sum-a 6)").unwrap().as_int(), Some(12));
    }

    #[test]
    fn zero_copy_vm_string_ops_and_call_user_fn_hot_loop() {
        let mut rt = EvalRuntime::new(true);
        let src = r#"
            (ns vm.str.demo)
            (defn leaf-add [a b] (+ a b))
            (defn exercise [n]
              (loop [i 0 acc 0]
                (if (>= i n)
                  [acc
                   (str "hi" " " 42 nil " world" " " true)
                   (str "abc")
                   (ec.str/length "hi")
                   (ec.str/length "hello world")
                   (ec.str/length "café")
                   (ec.str/downcase "already")
                   (ec.str/downcase "MiXeD")
                   (ec.str/upcase "UPPER")
                   (ec.str/upcase "abc")
                   (ec.str/starts-with? ".hidden" ".")
                   (ec.str/starts-with? "visible" ".")]
                  (recur (inc i) (leaf-add acc i)))))
        "#;
        rt.eval_source(src.as_bytes()).expect("eval source");
        // Run 100 iterations to cross the 60-call auto-tier JIT threshold on leaf-add
        let res = rt
            .eval_source(b"(vm.str.demo/exercise 100)")
            .expect("eval exercise");
        assert_eq!(
            res,
            rt.eval_source(
                b"[4950 \"hi 42 world true\" \"abc\" 2 11 4 \"already\" \"mixed\" \"UPPER\" \"ABC\" true false]"
            )
            .unwrap()
        );
    }

    #[test]
    fn presized_fused_mapv_and_moved_temp_literals_roundtrip_ecimg() {
        let mut rt = EvalRuntime::new(true);
        let src = br#"
            (ns vm.presize.demo)
            (defn build-items [xs]
              (mapv (fn [x] {:id x :pair [x (+ x 1)]}) xs))
        "#;
        rt.eval_source(src).expect("eval source");
        let fid = {
            let w = rt.world.read().unwrap();
            let v = w.ns_vars.get("vm.presize.demo").unwrap().get(&intern_atom("build-items")).unwrap();
            match &v.as_heap().unwrap().payload {
                HeapPayload::Closure { func_id, .. } => *func_id as usize,
                _ => panic!("expected closure"),
            }
        };
        let uf = rt.get_user_fn_cached(fid);
        let bc = compile_user_fn(&mut rt, &uf).expect("compile build-items");
        assert!(
            bc.arities[0].code.iter().any(|op| matches!(op, Op::MakeVecWithCap(..))),
            "expected Op::MakeVecWithCap in fused mapv: {:?}",
            bc.arities[0].code
        );

        let opts = ImageOptions {
            shake: true,
            roots: vec!["vm.presize.demo/build-items".to_string()],
            compile_bytecode: true,
            strip_bytecode_ast: true,
            keep_macros: false,
            optimize_ast: false,
            prune_pt_prefixes: Vec::new(),
        };
        let (bytes, _) = save_ecimg_with_options(&mut rt, &opts).expect("save ecimg");
        let mut rt2 = load_ecimg(&bytes).expect("load ecimg");
        let res = rt2
            .eval_source(b"(vm.presize.demo/build-items [1 2 3])")
            .expect("eval build-items");
        assert_eq!(
            res,
            rt2.eval_source(b"[{:id 1 :pair [1 2]} {:id 2 :pair [2 3]} {:id 3 :pair [3 4]}]").unwrap()
        );
    }

    #[test]
    fn inline_bitwise_quot_rem_and_ec_str_ops_compile_and_roundtrip() {
        let mut rt = EvalRuntime::new(true);
        let src = br#"
            (ns vm.bitops.demo)
            (defn calc [m s]
              [(bit-and m 511)
               (bit-or (bit-shift-left 3 4) 5)
               (bit-xor 15 6)
               (bit-shift-right m 12)
               (quot -17 5)
               (rem -17 5)
               (ec.str/downcase s)
               (ec.str/upcase s)
               (ec.str/starts-with? s "El")])
            (defn divz [x] (quot x 0))
        "#;
        rt.eval_source(src).expect("eval source");
        let fid = {
            let w = rt.world.read().unwrap();
            let v = w.ns_vars.get("vm.bitops.demo").unwrap().get(&intern_atom("calc")).unwrap();
            match &v.as_heap().unwrap().payload {
                HeapPayload::Closure { func_id, .. } => *func_id as usize,
                _ => panic!("expected closure"),
            }
        };
        let uf = rt.get_user_fn_cached(fid);
        let bc = compile_user_fn(&mut rt, &uf).expect("compile calc");
        assert!(bc.arities[0].code.iter().any(|op| matches!(op, Op::BitAnd(..))));
        assert!(bc.arities[0].code.iter().any(|op| matches!(op, Op::Quot(..))));
        assert!(bc.arities[0].code.iter().any(|op| matches!(op, Op::Rem(..))));
        assert!(bc.arities[0].code.iter().any(|op| matches!(op, Op::StrStartsWith(..))));

        let opts = ImageOptions {
            shake: true,
            roots: vec!["vm.bitops.demo/calc".to_string(), "vm.bitops.demo/divz".to_string()],
            compile_bytecode: true,
            strip_bytecode_ast: true,
            keep_macros: false,
            optimize_ast: false,
            prune_pt_prefixes: Vec::new(),
        };
        let (bytes, _) = save_ecimg_with_options(&mut rt, &opts).expect("save ecimg");
        let mut rt2 = load_ecimg(&bytes).expect("load ecimg");
        let res = rt2
            .eval_source(b"(vm.bitops.demo/calc 16877 \"Els\")")
            .expect("eval calc");
        assert_eq!(
            res,
            rt2.eval_source(b"[493 53 9 4 -3 -2 \"els\" \"ELS\" true]").unwrap()
        );
        assert!(rt2.eval_source(b"(vm.bitops.demo/divz 10)").is_err());
    }

    #[test]
    fn ec_str_ops_emit_inline_opcodes_and_zero_copy_ascii_slices() {
        let mut rt = EvalRuntime::new(true);
        let src = r#"
            (ns vm.ecstr.demo)
            (defn run [s u]
              [(ec.str/length s)
               (ec.str/length u)
               (ec.str/index-of s "world")
               (ec.str/index-of u "é")
               (ec.str/split "a:b:c" ":")
               (ec.str/slice s 6)
               (ec.str/slice s -5)
               (ec.str/slice s 0 5)
               (ec.str/slice "abc" 1 1)
               (ec.str/slice u 1 2)])
        "#;
        rt.eval_source(src.as_bytes()).expect("eval source");
        let fid = {
            let w = rt.world.read().unwrap();
            let v = w.ns_vars.get("vm.ecstr.demo").unwrap().get(&intern_atom("run")).unwrap();
            match &v.as_heap().unwrap().payload {
                HeapPayload::Closure { func_id, .. } => *func_id as usize,
                _ => panic!("expected closure"),
            }
        };
        let uf = rt.get_user_fn_cached(fid);
        let bc = compile_user_fn(&mut rt, &uf).expect("compile run");
        assert!(bc.arities[0].code.iter().any(|op| matches!(op, Op::StrLen(..))));
        assert!(bc.arities[0].code.iter().any(|op| matches!(op, Op::StrIndexOf(..))));
        assert!(bc.arities[0].code.iter().any(|op| matches!(op, Op::StrSplit(..))));
        assert!(bc.arities[0].code.iter().any(|op| matches!(op, Op::StrSlice2(..))));
        assert!(bc.arities[0].code.iter().any(|op| matches!(op, Op::StrSlice3(..))));

        // Promote & execute in Tier-0 bytecode
        for _ in 0..5 {
            rt.eval_source("(vm.ecstr.demo/run \"hello world\" \"café\")".as_bytes()).unwrap();
        }
        let res = rt
            .eval_source("(vm.ecstr.demo/run \"hello world\" \"café\")".as_bytes())
            .expect("eval run");
        assert_eq!(
            res,
            rt.eval_source("[11 4 6 3 [\"a\" \"b\" \"c\"] \"world\" \"world\" \"hello\" \"b\" \"af\"]".as_bytes())
                .unwrap()
        );
    }

    #[test]
    fn differential_ast_vs_tier0_vs_tier1_semantic_oracle() {
        // Calls every function 1x (AST), 5x (Tier-0 bytecode), and 80x (Tier-1 JIT)
        // and asserts bit-for-bit Value equality across all three execution tiers!
        let mut rt = EvalRuntime::new(true);
        rt.boot_standard_env(std::path::Path::new("")).expect("boot");
        let src = br#"
            (ns diff.oracle)
            (defn f-str-kw [k n] (str k ":" n ":" (nil? k)))
            (defn f-arith [a b] (+ (* a 3) (- (quot b 2) (rem b 3)) (bit-and a 15)))
            (defn f-loop-sum [n]
              (loop [i 0 acc 0]
                (if (>= i n) acc (recur (inc i) (+ acc i)))))
            (defn f-map-shape [x y]
              (let [m {:a x :b y :sum (+ x y)}]
                [(:a m) (:b m) (:sum m) (contains? m :a) (contains? m :z)]))
            (defn f-vec-conj [n]
              (loop [i 0 v []]
                (if (>= i n) v (recur (inc i) (conj v (* i 2))))))
            (defn f-str-ops [s]
              [(ec.str/length s) (ec.str/downcase s) (ec.str/upcase s) (ec.str/starts-with? s "En")])
            (defn f-numeric-tower [x y]
              [(+ 1/2 1/3) (- 1/2 1/3) (* 2/3 3/2) (/ x y)
               (= 1 1.0) (== 1 1.0) (== 1/2 0.5)
               (= ##NaN ##NaN) (< ##NaN 0) (> ##NaN 0) (<= ##NaN 0) (>= ##NaN 0)
               (= 1.0M 1.00M) (== 1.0M 1.00M)])
            (defn f-buf-build [n]
              (let [b (ec.buf/new 32)]
                (loop [i 0]
                  (if (>= i n)
                    (ec.buf/freeze b)
                    (do (ec.buf/push! b "x") (ec.buf/push-u8! b 45) (recur (inc i)))))))
            (defn f-meta-sorted [k v]
              (let [vm (with-meta [1 2] {:tag :v})
                    mm (with-meta {:a 1} {:tag :m})
                    sm (assoc (sorted-map :c 3 :a 1) k v)
                    ss (conj (sorted-set 3 1) 2)]
                [(meta (conj vm 3))
                 (meta (assoc mm :b 2))
                 (meta (dissoc mm :a))
                 (vec (keys sm))
                 (get sm k)
                 (contains? sm k)
                 (vec ss)
                 (count ss)
                 (vec (seq ss))
                 (vec (subseq ss >= 2))
                 (sorted? sm)
                 (sorted? ss)
                 (= sm {:a 1 :c 3 k v})
                 (= ss #{1 2 3})]))
            (defn f-lazy-transducers [n]
              (let [v (volatile! 0)]
                (vswap! v + n)
                [@v
                 (volatile? v)
                 (atom? v)
                 (into [] (comp (filter odd?) (map #(* % 2)) (take 3)) (range))
                 (into [] (dedupe) [1 1 2 2 2 3 1 1])
                 (into [] (distinct) [1 2 1 3 2 4])
                 (transduce cat conj [] [[1 2] [] [3 4]])
                 (into [] (eduction (partition-all 2) (range 5)))
                 (= (take 4 (range)) [0 1 2 3])]))
            (def ^:dynamic *dyn-x* 10)
            (defn read-dyn [] *dyn-x*)
            (defprotocol PScale (scale [this k]))
            (defrecord Pt [x y] PScale (scale [_ k] [(* x k) (* y k)]))
            (defmulti mm-op first)
            (defmethod mm-op :add [[_ a b]] (+ a b))
            (defmethod mm-op :default [_] :none)
            (defn f-protocols-multi-binding [n]
              (let [d (delay (* n 2))
                    p (->Pt n (inc n))
                    r (reify PScale (scale [_ k] (+ n k)))]
                [(realized? d)
                 @d
                 (realized? d)
                 (binding [*dyn-x* (+ n 100)] (read-dyn))
                 *dyn-x*
                 (scale p 3)
                 (scale r 5)
                 (record? p)
                 (satisfies? PScale p)
                 (satisfies? PScale r)
                 (mm-op [:add n 4])
                 (mm-op [:other])]))
            (defn f-destructure-113 [n]
              (let [add-kw (fn [& {:keys [a b]}] (+ a b))
                    {:keys! [a & :b] :keys [z] :or {z 10} :select sel :excess exc :all all-m} {:a n :b 2 :extra 99}]
                [(add-kw :a n :b 5)
                 (add-kw {:a n :b 5})
                 a z sel exc all-m
                 (req! {:k n} :k)
                 (merge-deep {:x {:a 1}} {:x {:b n}})]))
            (defprotocol PWave2 :extend-via-metadata true
              (pw2-val [x]))
            (defn f-compat-wave2 [n]
              (let [a (atom n)
                    sv (swap-vals! a + 3)
                    rv (reset-vals! a (* n 2))
                    q (pop (into clojure.lang.PersistentQueue/EMPTY [n (+ n 1) (+ n 2)]))
                    t (persistent! (conj! (transient [1 2]) n))
                    p (with-precision 5 :rounding HALF_UP (+ 3.555555M n))
                    ps (binding [*print-length* 2] (print-str (range 5)))
                    c (case n (1 7 9) :group 2 :two :other)
                    cp (condp = n 7 :seven :nope)
                    ep ((every-pred number? pos?) n 10)
                    sf ((some-fn even? pos?) n)
                    mv (pw2-val (with-meta {} {(quote diff.oracle/pw2-val) (fn [_] (+ n 100))}))]
                [sv rv (vec q) t p ps c cp ep sf mv]))
        "#;
        rt.eval_source(src).expect("define oracle fns");
        let cases = [
            "(diff.oracle/f-str-kw :alpha 42)",
            "(diff.oracle/f-arith 27 19)",
            "(diff.oracle/f-loop-sum 25)",
            "(diff.oracle/f-map-shape 10 32)",
            "(diff.oracle/f-vec-conj 6)",
            r#"(diff.oracle/f-str-ops "Enchant")"#,
            "(diff.oracle/f-numeric-tower 3 4)",
            "(diff.oracle/f-buf-build 5)",
            "(diff.oracle/f-meta-sorted :b 2)",
            "(diff.oracle/f-lazy-transducers 7)",
            "(diff.oracle/f-protocols-multi-binding 6)",
            "(diff.oracle/f-destructure-113 7)",
            "(diff.oracle/f-compat-wave2 7)",
        ];
        for expr in cases {
            let v_ast = rt.eval_source(expr.as_bytes()).expect("tier-ast");
            let mut v_t0 = Value::nil();
            for _ in 0..8 {
                v_t0 = rt.eval_source(expr.as_bytes()).expect("tier-0");
            }
            assert_eq!(v_ast, v_t0, "AST vs Tier-0 mismatch for {}", expr);
            let mut v_t1 = Value::nil();
            for _ in 0..80 {
                v_t1 = rt.eval_source(expr.as_bytes()).expect("tier-1");
            }
            assert_eq!(v_ast, v_t1, "AST vs Tier-1 JIT mismatch for {}", expr);
        }
    }

    #[test]
    fn str_preserves_byte_slice_contents_after_vm_promotion() {
        let mut rt = EvalRuntime::new(true);
        rt.boot_standard_env(std::path::Path::new("nonexistent-core.bl")).unwrap();
        rt.eval_source(br#"
            (ns vm.strbytes)
            (defn unpack [x]
              [(str (ec.data.bytes/part x 1 2))
               (str "[" (ec.data.bytes/part x 1 1) nil (ec.data.bytes/part x 2 1) "]")
               (str (ec.data.bytes/part x 2 1))
               (str 7 (ec.data.bytes/part x 2 1))])
        "#).unwrap();
        let expected = Value::vec(vec![
            Value::string("é"), Value::string("[é]"),
            Value::bytes(&[0xa9]), Value::bytes(&[b'7', 0xa9]),
        ]);
        for _ in 0..8 {
            let got = rt.eval_source(br#"(vm.strbytes/unpack (ec.data.bytes/hex-decode "00c3a9"))"#).unwrap();
            assert_eq!(got, expected);
        }
    }

    #[test]
    fn fast_str_formatting_and_stack_call_dynamic_handle_edge_cases() {
        // Direct stack int formatter edge cases (0, small, large, i64::MIN, i64::MAX)
        for &n in &[0i64, 1, -1, 9, -9, 10, -10, 99, 100, 99999, -9999, 1234567890123, i64::MIN, i64::MAX] {
            let mut b = [0u8; 24];
            let s = std::str::from_utf8(fmt_i64_stack(n, &mut b)).unwrap();
            assert_eq!(s, n.to_string());
        }

        let mut rt = EvalRuntime::new(true);
        rt.boot_standard_env(std::path::Path::new("nonexistent-core.bl"))
            .expect("boot_standard_env");
        let src = r#"
            (ns vm.faststr.demo)
            (defn fmt-all [n s]
              [(str)
               (str nil)
               (str 0)
               (str -42)
               (str 123456789012)
               (str true)
               (str false)
               (str :ok)
               (str "hi")
               (str s)
               (str s "/" n ":" :tag "-" true nil " café")])
            (defn call-dyn [f a b c]
              (f a b c))
            (defn call-dyn-9 [f a b c d e g h i j]
              (f a b c d e g h i j))
            (defn big-str [n]
              (loop [i 0 s ""]
                (if (>= i n) s (recur (inc i) (str s "abcdefghij")))))
        "#;
        rt.eval_source(src.as_bytes()).expect("eval source");

        // Promote to Tier-0 bytecode and verify results match AST semantics
        for _ in 0..6 {
            let res = rt
                .eval_source("(vm.faststr.demo/fmt-all 42 \"/usr/bin\")".as_bytes())
                .expect("fmt-all");
            assert_eq!(
                res,
                rt.eval_source(
                    "[\"\" \"\" \"0\" \"-42\" \"123456789012\" \"true\" \"false\" \":ok\" \"hi\" \"/usr/bin\" \"/usr/bin/42::tag-true café\"]"
                        .as_bytes()
                )
                .unwrap()
            );
        }

        // Exercise >4096-byte TLS scratch buffer shrink & reuse
        for _ in 0..6 {
            let big = rt.eval_source(b"(vm.faststr.demo/big-str 500)").unwrap();
            assert_eq!(big.as_str_owned().unwrap().len(), 5000);
        }
        // Subsequent short str after shrink must still work cleanly
        assert_eq!(
            rt.eval_source(b"(vm.faststr.demo/fmt-all 7 \"a\")").unwrap(),
            rt.eval_source(
                "[\"\" \"\" \"0\" \"-42\" \"123456789012\" \"true\" \"false\" \":ok\" \"hi\" \"a\" \"a/7::tag-true café\"]"
                    .as_bytes()
            )
            .unwrap()
        );

        // Exercise Op::CallDynamic stack path (<=8 args) and heap path (9 args)
        for _ in 0..6 {
            let r3 = rt
                .eval_source(b"(vm.faststr.demo/call-dyn (fn [x y z] (+ x (* y z))) 2 3 4)")
                .unwrap();
            assert_eq!(r3.as_int(), Some(14));
            let r9 = rt
                .eval_source(b"(vm.faststr.demo/call-dyn-9 (fn [a b c d e g h i j] (+ a b c d e g h i j)) 1 2 3 4 5 6 7 8 9)")
                .unwrap();
            assert_eq!(r9.as_int(), Some(45));
        }

        // Exercise macro_eval core `str` builtin via apply (both text and raw bytes)
        let applied = rt
            .eval_source(b"(apply str [\"p=\" 123 \" \" :kw \" \" false nil \"!\"])")
            .unwrap();
        assert_eq!(applied.as_str_owned().as_deref(), Some("p=123 :kw false!"));
    }
}
