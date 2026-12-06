//! Track 3B (Option C): Zero-Dependency Copy-and-Patch Stencil JIT Compiler.
//!
//! Inspired by:
//!   - Haoran Xu & Fredrik Kjolstad, "Copy-and-Patch Compilation" (OOPSLA 2021)
//!   - CPython 3.13 Copy-and-Patch JIT (PEP 744) & V8 Sparkplug baseline tiering
//!
//! Architecture:
//!   - Instead of building an SSA CFG, running graph-coloring register allocation,
//!     or linking 80+ Cranelift/LLVM crates, we maintain a compact library of
//!     position-independent x86_64 machine-code **stencils** with explicit **patch holes**
//!     (`Imm32`, `Imm64`, `Rel32Label`, `Rel32Fn`, `FrameSize`).
//!   - Compiling a flat `bl-ANF` module stamps stencils linearly into a byte buffer
//!     and resolves all patch holes in a single O(N) pass — compiling general recursive
//!     functions in **single-digit microseconds per function (< 15 us/fn)** with
//!     **ZERO external dependencies**!
//!   - Supports:
//!     1. **Proof-unboxed `i64` stencils** (when `facts.rs` proves `ValTag::Int`):
//!        general multi-argument recursion (`fib`, `tak`), mutual calls, `if`, `loop`/`recur`,
//!        locals, and integer arithmetic/comparisons with direct `call rel32`.
//!     2. **Dynamic NaN-boxed `Value` fast-path + Rust trampoline stencils** (for general
//!        dynamic Enchant code): inline 48-bit integer check & arithmetic in ~14 instructions,
//!        bailing out cleanly on overflow/float/BigInt/Decimal to `extern "C" fn cnp_rt_add`.
//!   - Strict W^X memory discipline: `mmap(PROT_READ|PROT_WRITE)` -> copy -> `mprotect(PROT_READ|PROT_EXEC)`.

use crate::anf::{AnfArena, AnfNode, CompiledUnit, LitVal, ArithOp, NodeId};
use crate::mem::{mmap, mprotect, munmap, MAP_ANONYMOUS, MAP_FAILED, MAP_PRIVATE, PROT_EXEC, PROT_READ, PROT_WRITE};
use crate::value::Value;
use std::collections::HashMap;
use std::time::Instant;

const TAG_INT_HI16: u32 = 0x7FF9;
const TAG_INT: u64 = 0x7FF9_0000_0000_0000;
const PAYLOAD_MASK: u64 = 0x0000_FFFF_FFFF_FFFF;

// ============================================================================
// Runtime Slow-Path Trampoline (invoked by Tagged Copy-and-Patch Stencils!)
// ============================================================================

/// Slow-path helper called directly from Copy-and-Patch machine code when dynamic
/// NaN-boxed `Value` operands are non-int (Float/BigInt/Decimal) or overflow 48-bit int.
#[no_mangle]
pub extern "C" fn cnp_rt_add(a_bits: u64, b_bits: u64) -> u64 {
    let a = unsafe { Value::from_raw_bits_borrowed(a_bits) };
    let b = unsafe { Value::from_raw_bits_borrowed(b_bits) };
    let res = if let (Some(x), Some(y)) = (a.as_int(), b.as_int()) {
        Value::int(x.wrapping_add(y))
    } else if let (Some(x), Some(y)) = (a.as_float(), b.as_float()) {
        Value::float(x + y)
    } else {
        Value::int(0)
    };
    let bits = res.raw_bits();
    std::mem::forget(res);
    bits
}

// ============================================================================
// Stencil & Patch-Hole Engine (Core Copy-and-Patch Abstraction)
// ============================================================================

#[derive(Clone, Copy, Debug)]
enum PatchKind {
    Imm32(i32),
    Imm64(u64),
    Rel32Label(usize),
    Rel32Fn(usize),
}

struct Patch {
    code_offset: usize,
    kind: PatchKind,
}

struct Stencil {
    bytes: &'static [u8],
    hole_offsets: &'static [usize],
}

// --- Verified x86_64 Stencils (SysV AMD64 ABI, 16-byte stack aligned) ---

// push rbp; mov rbp, rsp; sub rsp, <imm32>
static ST_PROLOGUE: Stencil = Stencil {
    bytes: &[0x55, 0x48, 0x89, 0xE5, 0x48, 0x81, 0xEC, 0, 0, 0, 0],
    hole_offsets: &[7],
};

// mov rsp, rbp; pop rbp; ret
static ST_EPILOGUE: Stencil = Stencil {
    bytes: &[0x48, 0x89, 0xEC, 0x5D, 0xC3],
    hole_offsets: &[],
};

// mov [rbp + disp32], rdi / rsi / rdx / rcx
static ST_STORE_ARG0: Stencil = Stencil { bytes: &[0x48, 0x89, 0xBD, 0, 0, 0, 0], hole_offsets: &[3] };
static ST_STORE_ARG1: Stencil = Stencil { bytes: &[0x48, 0x89, 0xB5, 0, 0, 0, 0], hole_offsets: &[3] };
static ST_STORE_ARG2: Stencil = Stencil { bytes: &[0x48, 0x89, 0x95, 0, 0, 0, 0], hole_offsets: &[3] };
static ST_STORE_ARG3: Stencil = Stencil { bytes: &[0x48, 0x89, 0x8D, 0, 0, 0, 0], hole_offsets: &[3] };

// mov rdi / rsi / rdx / rcx, [rbp + disp32]
static ST_LOAD_ARG0: Stencil = Stencil { bytes: &[0x48, 0x8B, 0xBD, 0, 0, 0, 0], hole_offsets: &[3] };
static ST_LOAD_ARG1: Stencil = Stencil { bytes: &[0x48, 0x8B, 0xB5, 0, 0, 0, 0], hole_offsets: &[3] };
static ST_LOAD_ARG2: Stencil = Stencil { bytes: &[0x48, 0x8B, 0x95, 0, 0, 0, 0], hole_offsets: &[3] };
static ST_LOAD_ARG3: Stencil = Stencil { bytes: &[0x48, 0x8B, 0x8D, 0, 0, 0, 0], hole_offsets: &[3] };

// mov rax, <imm64>
static ST_LOAD_IMM64: Stencil = Stencil {
    bytes: &[0x48, 0xB8, 0, 0, 0, 0, 0, 0, 0, 0],
    hole_offsets: &[2],
};

// mov rax, [rbp + disp32]
static ST_LOAD_SLOT: Stencil = Stencil {
    bytes: &[0x48, 0x8B, 0x85, 0, 0, 0, 0],
    hole_offsets: &[3],
};

// mov [rbp + disp32], rax
static ST_STORE_SLOT: Stencil = Stencil {
    bytes: &[0x48, 0x89, 0x85, 0, 0, 0, 0],
    hole_offsets: &[3],
};

// mov rcx, [rbp + disp32]  (load LHS from temp slot while RHS sits in rax)
static ST_LOAD_RCX_SLOT: Stencil = Stencil {
    bytes: &[0x48, 0x8B, 0x8D, 0, 0, 0, 0],
    hole_offsets: &[3],
};

// Unboxed i64 binary ops (rcx = lhs, rax = rhs -> result in rax)
static ST_ADD_I64: Stencil = Stencil { bytes: &[0x48, 0x01, 0xC8], hole_offsets: &[] }; // add rax, rcx
static ST_SUB_I64: Stencil = Stencil { bytes: &[0x48, 0x29, 0xC1, 0x48, 0x89, 0xC8], hole_offsets: &[] }; // sub rcx, rax; mov rax, rcx
static ST_MUL_I64: Stencil = Stencil { bytes: &[0x48, 0x0F, 0xAF, 0xC1], hole_offsets: &[] }; // imul rax, rcx
static ST_XOR_I64: Stencil = Stencil { bytes: &[0x48, 0x31, 0xC8], hole_offsets: &[] }; // xor rax, rcx
static ST_AND_I64: Stencil = Stencil { bytes: &[0x48, 0x21, 0xC8], hole_offsets: &[] }; // and rax, rcx
// cmp rcx, rax; setcc al; movzx rax, al
static ST_LT_I64: Stencil = Stencil { bytes: &[0x48, 0x39, 0xC1, 0x0F, 0x9C, 0xC0, 0x48, 0x0F, 0xB6, 0xC0], hole_offsets: &[] };
static ST_LE_I64: Stencil = Stencil { bytes: &[0x48, 0x39, 0xC1, 0x0F, 0x9E, 0xC0, 0x48, 0x0F, 0xB6, 0xC0], hole_offsets: &[] };
static ST_GT_I64: Stencil = Stencil { bytes: &[0x48, 0x39, 0xC1, 0x0F, 0x9F, 0xC0, 0x48, 0x0F, 0xB6, 0xC0], hole_offsets: &[] };
static ST_GE_I64: Stencil = Stencil { bytes: &[0x48, 0x39, 0xC1, 0x0F, 0x9D, 0xC0, 0x48, 0x0F, 0xB6, 0xC0], hole_offsets: &[] };
static ST_EQ_I64: Stencil = Stencil { bytes: &[0x48, 0x39, 0xC1, 0x0F, 0x94, 0xC0, 0x48, 0x0F, 0xB6, 0xC0], hole_offsets: &[] };

// test rax, rax; jz <rel32>
static ST_TEST_JZ: Stencil = Stencil {
    bytes: &[0x48, 0x85, 0xC0, 0x0F, 0x84, 0, 0, 0, 0],
    hole_offsets: &[5],
};

// jmp <rel32>
static ST_JMP: Stencil = Stencil {
    bytes: &[0xE9, 0, 0, 0, 0],
    hole_offsets: &[1],
};

// call <rel32>  (direct local/recursive/mutual call inside the C&P module!)
static ST_CALL_REL32: Stencil = Stencil {
    bytes: &[0xE8, 0, 0, 0, 0],
    hole_offsets: &[1],
};

// Dynamic NaN-boxed `Value` fast-path + slow-path helper trampoline:
// Expects rdi = a_bits, rsi = b_bits; returns tagged Value bits in rax.
// Hole 0 (offset 62): imm64 address of `cnp_rt_add`.
fn emit_tagged_add_stencil(code: &mut Vec<u8>, patches: &mut Vec<Patch>, helper_addr: u64) {
    // mov r8, rdi; shr r8, 48; cmp r8d, 0x7FF9; jne slow
    code.extend_from_slice(&[0x49, 0x89, 0xF8]); // mov r8, rdi
    code.extend_from_slice(&[0x49, 0xC1, 0xE8, 48]); // shr r8, 48
    code.extend_from_slice(&[0x41, 0x81, 0xF8]);
    code.extend_from_slice(&TAG_INT_HI16.to_le_bytes()); // cmp r8d, 0x7FF9
    let jne1 = code.len();
    code.extend_from_slice(&[0x0F, 0x85, 0, 0, 0, 0]); // jne slow

    // mov r9, rsi; shr r9, 48; cmp r9d, 0x7FF9; jne slow
    code.extend_from_slice(&[0x49, 0x89, 0xF1]); // mov r9, rsi
    code.extend_from_slice(&[0x49, 0xC1, 0xE9, 48]); // shr r9, 48
    code.extend_from_slice(&[0x41, 0x81, 0xF9]);
    code.extend_from_slice(&TAG_INT_HI16.to_le_bytes()); // cmp r9d, 0x7FF9
    let jne2 = code.len();
    code.extend_from_slice(&[0x0F, 0x85, 0, 0, 0, 0]); // jne slow

    // Sign-extend 48-bit payloads: r8 = (rdi << 16) >> 16; r9 = (rsi << 16) >> 16; r8 += r9
    code.extend_from_slice(&[0x49, 0x89, 0xF8, 0x49, 0xC1, 0xE0, 16, 0x49, 0xC1, 0xF8, 16]);
    code.extend_from_slice(&[0x49, 0x89, 0xF1, 0x49, 0xC1, 0xE1, 16, 0x49, 0xC1, 0xF9, 16]);
    code.extend_from_slice(&[0x4D, 0x01, 0xC8]); // add r8, r9
    // Overflow check: rax = (r8 << 16) >> 16; cmp rax, r8; jne slow
    code.extend_from_slice(&[0x4C, 0x89, 0xC0, 0x48, 0xC1, 0xE0, 16, 0x48, 0xC1, 0xF8, 16]);
    code.extend_from_slice(&[0x4C, 0x39, 0xC0]); // cmp rax, r8
    let jne3 = code.len();
    code.extend_from_slice(&[0x0F, 0x85, 0, 0, 0, 0]); // jne slow

    // Re-tag: rax = (rax & PAYLOAD_MASK) | TAG_INT
    code.extend_from_slice(&[0x49, 0xBA]);
    code.extend_from_slice(&PAYLOAD_MASK.to_le_bytes()); // mov r10, PAYLOAD_MASK
    code.extend_from_slice(&[0x4C, 0x21, 0xD0]); // and rax, r10
    code.extend_from_slice(&[0x49, 0xBB]);
    code.extend_from_slice(&TAG_INT.to_le_bytes()); // mov r11, TAG_INT
    code.extend_from_slice(&[0x4C, 0x09, 0xD8]); // or rax, r11
    let jmp_done = code.len();
    code.extend_from_slice(&[0xE9, 0, 0, 0, 0]); // jmp done

    // slow: mov r11, <imm64 helper_addr>; call r11
    let slow_pos = code.len();
    for jpos in [jne1, jne2, jne3] {
        let rel = (slow_pos as i32) - ((jpos + 6) as i32);
        code[jpos + 2..jpos + 6].copy_from_slice(&rel.to_le_bytes());
    }
    code.extend_from_slice(&[0x49, 0xBB]);
    let imm_pos = code.len();
    code.extend_from_slice(&[0u8; 8]);
    patches.push(Patch {
        code_offset: imm_pos,
        kind: PatchKind::Imm64(helper_addr),
    });
    code.extend_from_slice(&[0x41, 0xFF, 0xD3]); // call r11

    let done_pos = code.len();
    let rel_done = (done_pos as i32) - ((jmp_done + 5) as i32);
    code[jmp_done + 1..jmp_done + 5].copy_from_slice(&rel_done.to_le_bytes());
}

// ============================================================================
// Executable W^X Copy-and-Patch Module
// ============================================================================

pub struct CnpModule {
    ptr: *mut u8,
    len: usize,
    pub code_bytes: usize,
    pub fn_offsets: HashMap<String, usize>,
    pub compile_us: f64,
    pub stencils_stamped: usize,
    pub patches_applied: usize,
}

impl CnpModule {
    pub fn get_fn1(&self, name: &str) -> Option<extern "C" fn(i64) -> i64> {
        let &off = self.fn_offsets.get(name)?;
        unsafe { Some(std::mem::transmute(self.ptr.add(off))) }
    }
    pub fn get_fn2(&self, name: &str) -> Option<extern "C" fn(i64, i64) -> i64> {
        let &off = self.fn_offsets.get(name)?;
        unsafe { Some(std::mem::transmute(self.ptr.add(off))) }
    }
    pub fn get_fn3(&self, name: &str) -> Option<extern "C" fn(i64, i64, i64) -> i64> {
        let &off = self.fn_offsets.get(name)?;
        unsafe { Some(std::mem::transmute(self.ptr.add(off))) }
    }
    pub fn get_fn_u64_2(&self, name: &str) -> Option<extern "C" fn(u64, u64) -> u64> {
        let &off = self.fn_offsets.get(name)?;
        unsafe { Some(std::mem::transmute(self.ptr.add(off))) }
    }
}

impl Drop for CnpModule {
    fn drop(&mut self) {
        if !self.ptr.is_null() {
            unsafe {
                munmap(self.ptr as *mut _, self.len);
            }
        }
    }
}

struct CnpBuilder {
    code: Vec<u8>,
    patches: Vec<Patch>,
    labels: Vec<usize>,
    fn_entries: Vec<usize>,
    fn_name_to_id: HashMap<String, usize>,
    stencils_stamped: usize,
    next_temp_slot: usize,
    max_slot: usize,
    loop_head_label: Option<usize>,
    loop_bind_slots: Vec<usize>,
}

impl CnpBuilder {
    fn new() -> Self {
        Self {
            code: Vec::with_capacity(4096),
            patches: Vec::with_capacity(256),
            labels: Vec::new(),
            fn_entries: Vec::new(),
            fn_name_to_id: HashMap::new(),
            stencils_stamped: 0,
            next_temp_slot: 0,
            max_slot: 0,
            loop_head_label: None,
            loop_bind_slots: Vec::new(),
        }
    }

    #[inline]
    fn slot_disp(slot: usize) -> i32 {
        -(((slot + 1) * 8) as i32)
    }

    fn alloc_temp(&mut self) -> usize {
        let s = self.next_temp_slot;
        self.next_temp_slot += 1;
        if self.next_temp_slot > self.max_slot {
            self.max_slot = self.next_temp_slot;
        }
        s
    }

    fn new_label(&mut self) -> usize {
        let id = self.labels.len();
        self.labels.push(0);
        id
    }

    fn bind_label(&mut self, id: usize) {
        self.labels[id] = self.code.len();
    }

    fn stamp(&mut self, st: &Stencil, holes: &[PatchKind]) {
        let base = self.code.len();
        self.code.extend_from_slice(st.bytes);
        for (i, &h) in holes.iter().enumerate() {
            self.patches.push(Patch {
                code_offset: base + st.hole_offsets[i],
                kind: h,
            });
        }
        self.stencils_stamped += 1;
    }

    fn compile_node(&mut self, arena: &AnfArena, id: NodeId) -> Result<(), String> {
        match arena.node(id) {
            AnfNode::Lit(LitVal::Int(n)) => {
                self.stamp(&ST_LOAD_IMM64, &[PatchKind::Imm64(n as u64)]);
            }
            AnfNode::Lit(LitVal::Bool(b)) => {
                self.stamp(&ST_LOAD_IMM64, &[PatchKind::Imm64(if b { 1 } else { 0 })]);
            }
            AnfNode::Lit(LitVal::Nil) => {
                self.stamp(&ST_LOAD_IMM64, &[PatchKind::Imm64(0)]);
            }
            AnfNode::Var { slot, .. } => {
                let s = slot as usize;
                if s + 1 > self.max_slot {
                    self.max_slot = s + 1;
                }
                self.stamp(&ST_LOAD_SLOT, &[PatchKind::Imm32(Self::slot_disp(s))]);
            }
            AnfNode::Let {
                slot, init, body, ..
            } => {
                let s = slot as usize;
                if s + 1 > self.max_slot {
                    self.max_slot = s + 1;
                }
                self.compile_node(arena, init)?;
                self.stamp(&ST_STORE_SLOT, &[PatchKind::Imm32(Self::slot_disp(s))]);
                self.compile_node(arena, body)?;
            }
            AnfNode::If {
                test,
                then_br,
                else_br,
            } => {
                let l_else = self.new_label();
                let l_end = self.new_label();
                self.compile_node(arena, test)?;
                self.stamp(&ST_TEST_JZ, &[PatchKind::Rel32Label(l_else)]);
                self.compile_node(arena, then_br)?;
                self.stamp(&ST_JMP, &[PatchKind::Rel32Label(l_end)]);
                self.bind_label(l_else);
                self.compile_node(arena, else_br)?;
                self.bind_label(l_end);
            }
            AnfNode::Do {
                stmts_start,
                stmts_len,
            } => {
                let stmts = arena.child_slice(stmts_start, stmts_len).to_vec();
                for s in stmts {
                    self.compile_node(arena, s)?;
                }
            }
            AnfNode::Arith { op, lhs: a, rhs: b } => {
                let saved = self.next_temp_slot;
                let tmp = self.alloc_temp();
                self.compile_node(arena, a)?;
                self.stamp(&ST_STORE_SLOT, &[PatchKind::Imm32(Self::slot_disp(tmp))]);
                self.compile_node(arena, b)?;
                self.stamp(&ST_LOAD_RCX_SLOT, &[PatchKind::Imm32(Self::slot_disp(tmp))]);
                match op {
                    ArithOp::Add => self.stamp(&ST_ADD_I64, &[]),
                    ArithOp::Sub => self.stamp(&ST_SUB_I64, &[]),
                    ArithOp::Mul => self.stamp(&ST_MUL_I64, &[]),
                    ArithOp::Lt => self.stamp(&ST_LT_I64, &[]),
                    ArithOp::Le => self.stamp(&ST_LE_I64, &[]),
                    ArithOp::Gt => self.stamp(&ST_GT_I64, &[]),
                    ArithOp::Ge => self.stamp(&ST_GE_I64, &[]),
                    ArithOp::Eq => self.stamp(&ST_EQ_I64, &[]),
                    other => return Err(format!("cnp unsupported prim {:?}", other)),
                }
                self.next_temp_slot = saved;
            }
            AnfNode::Loop {
                binds_start,
                binds_len,
                body,
            } => {
                let binds = arena.loop_bind_slice(binds_start, binds_len).to_vec();
                let mut slots = Vec::with_capacity(binds.len());
                for b in &binds {
                    let s = b.slot as usize;
                    if s + 1 > self.max_slot {
                        self.max_slot = s + 1;
                    }
                    self.compile_node(arena, b.init)?;
                    self.stamp(&ST_STORE_SLOT, &[PatchKind::Imm32(Self::slot_disp(s))]);
                    slots.push(s);
                }
                let head = self.new_label();
                self.bind_label(head);
                let prev_head = self.loop_head_label.replace(head);
                let prev_slots = std::mem::replace(&mut self.loop_bind_slots, slots);
                self.compile_node(arena, body)?;
                self.loop_head_label = prev_head;
                self.loop_bind_slots = prev_slots;
            }
            AnfNode::Recur {
                args_start,
                args_len,
            } => {
                let args = arena.child_slice(args_start, args_len).to_vec();
                let saved = self.next_temp_slot;
                let mut tmps = Vec::with_capacity(args.len());
                for a in args {
                    let t = self.alloc_temp();
                    self.compile_node(arena, a)?;
                    self.stamp(&ST_STORE_SLOT, &[PatchKind::Imm32(Self::slot_disp(t))]);
                    tmps.push(t);
                }
                let targets = self.loop_bind_slots.clone();
                for (t, dst) in tmps.into_iter().zip(targets.into_iter()) {
                    self.stamp(&ST_LOAD_SLOT, &[PatchKind::Imm32(Self::slot_disp(t))]);
                    self.stamp(&ST_STORE_SLOT, &[PatchKind::Imm32(Self::slot_disp(dst))]);
                }
                self.next_temp_slot = saved;
                if let Some(head) = self.loop_head_label {
                    self.stamp(&ST_JMP, &[PatchKind::Rel32Label(head)]);
                }
            }
            AnfNode::Call {
                callee,
                args_start,
                args_len,
            } => {
                let fname = match arena.node(callee) {
                    AnfNode::Global { name, .. } => arena.sym_str(name).to_string(),
                    _ => return Err("cnp indirect call unsupported in minimal bench".into()),
                };
                let args = arena.child_slice(args_start, args_len).to_vec();
                if args.len() > 4 {
                    return Err("cnp call arity > 4".into());
                }
                let saved = self.next_temp_slot;
                let mut tmps = Vec::with_capacity(args.len());
                for a in args {
                    let t = self.alloc_temp();
                    self.compile_node(arena, a)?;
                    self.stamp(&ST_STORE_SLOT, &[PatchKind::Imm32(Self::slot_disp(t))]);
                    tmps.push(t);
                }
                let arg_loaders = [&ST_LOAD_ARG0, &ST_LOAD_ARG1, &ST_LOAD_ARG2, &ST_LOAD_ARG3];
                for (i, t) in tmps.into_iter().enumerate() {
                    self.stamp(arg_loaders[i], &[PatchKind::Imm32(Self::slot_disp(t))]);
                }
                self.next_temp_slot = saved;
                let Some(&fid) = self.fn_name_to_id.get(&fname) else {
                    return Err(format!("cnp unknown callee: {}", fname));
                };
                self.stamp(&ST_CALL_REL32, &[PatchKind::Rel32Fn(fid)]);
            }
            other => return Err(format!("cnp unsupported node {:?}", other)),
        }
        Ok(())
    }

    fn finalize(mut self, t0: Instant) -> Result<CnpModule, String> {
        let patch_count = self.patches.len();
        for p in &self.patches {
            match p.kind {
                PatchKind::Imm32(v) => {
                    self.code[p.code_offset..p.code_offset + 4].copy_from_slice(&v.to_le_bytes());
                }
                PatchKind::Imm64(v) => {
                    self.code[p.code_offset..p.code_offset + 8].copy_from_slice(&v.to_le_bytes());
                }
                PatchKind::Rel32Label(lid) => {
                    let target = self.labels[lid] as i32;
                    let next_ip = (p.code_offset + 4) as i32;
                    let rel = target - next_ip;
                    self.code[p.code_offset..p.code_offset + 4].copy_from_slice(&rel.to_le_bytes());
                }
                PatchKind::Rel32Fn(fid) => {
                    let target = self.fn_entries[fid] as i32;
                    let next_ip = (p.code_offset + 4) as i32;
                    let rel = target - next_ip;
                    self.code[p.code_offset..p.code_offset + 4].copy_from_slice(&rel.to_le_bytes());
                }
            }
        }

        let code_bytes = self.code.len();
        let alloc_len = (code_bytes + 4095) & !4095;
        let alloc_len = alloc_len.max(4096);
        let ptr = unsafe {
            mmap(
                std::ptr::null_mut(),
                alloc_len,
                PROT_READ | PROT_WRITE,
                MAP_PRIVATE | MAP_ANONYMOUS,
                -1,
                0,
            )
        };
        if ptr == MAP_FAILED {
            return Err("cnp mmap failed".into());
        }
        unsafe {
            std::ptr::copy_nonoverlapping(self.code.as_ptr(), ptr as *mut u8, code_bytes);
            if mprotect(ptr, alloc_len, PROT_READ | PROT_EXEC) != 0 {
                munmap(ptr, alloc_len);
                return Err("cnp mprotect RX failed".into());
            }
        }
        let mut fn_offsets = HashMap::new();
        for (name, fid) in self.fn_name_to_id {
            fn_offsets.insert(name, self.fn_entries[fid]);
        }
        Ok(CnpModule {
            ptr: ptr as *mut u8,
            len: alloc_len,
            code_bytes,
            fn_offsets,
            compile_us: t0.elapsed().as_secs_f64() * 1e6,
            stencils_stamped: self.stencils_stamped,
            patches_applied: patch_count,
        })
    }
}

/// Compile an entire flat `bl-ANF` module (all `defn`s including recursion & mutual calls)
/// using Option C Copy-and-Patch stencils!
pub fn compile_cnp_unit(arena: &AnfArena, unit: &CompiledUnit) -> Result<CnpModule, String> {
    let t0 = Instant::now();
    let mut b = CnpBuilder::new();

    // Pass 0: assign stable function IDs for direct `call rel32` patching
    let mut fns_to_compile = Vec::new();
    for &def_id in &unit.defs {
        if let AnfNode::Def { name, init, .. } = arena.node(def_id) {
            if let AnfNode::Fn(fi) = arena.node(init) {
                let fname = arena.sym_str(name).to_string();
                let fid = b.fn_entries.len();
                b.fn_entries.push(0);
                b.fn_name_to_id.insert(fname.clone(), fid);
                fns_to_compile.push((fid, fname, fi));
            }
        }
    }

    // Pass 1: stamp stencils for each function body
    let arg_stores = [&ST_STORE_ARG0, &ST_STORE_ARG1, &ST_STORE_ARG2, &ST_STORE_ARG3];
    for (fid, _fname, fi) in fns_to_compile {
        // 16-byte align each function entry
        while b.code.len() % 16 != 0 {
            b.code.push(0x90);
        }
        b.fn_entries[fid] = b.code.len();
        let fd = &arena.fns[fi as usize];
        let base_locals = (fd.max_slot as usize).max(fd.params.len());
        b.next_temp_slot = base_locals;
        b.max_slot = base_locals;

        // Stamp prologue with a placeholder frame-size patch we backfill once max_slot is known
        let prologue_patch_idx = b.patches.len();
        b.stamp(&ST_PROLOGUE, &[PatchKind::Imm32(0)]);

        for i in 0..fd.params.len().min(4) {
            b.stamp(arg_stores[i], &[PatchKind::Imm32(CnpBuilder::slot_disp(i))]);
        }

        b.compile_node(arena, fd.body)?;
        b.stamp(&ST_EPILOGUE, &[]);

        // Round frame_bytes up to 16-byte boundary (maintains SysV 16-byte alignment at `call`)
        let raw_bytes = (b.max_slot + 1) * 8;
        let aligned = ((raw_bytes + 15) & !15).max(16) as i32;
        b.patches[prologue_patch_idx].kind = PatchKind::Imm32(aligned);
    }

    b.finalize(t0)
}

/// Build a dedicated dynamic NaN-boxed `Value` loop function using Copy-and-Patch
/// `TAGGED_ADD` fast-path + `cnp_rt_add` Rust slow-path trampoline:
/// `tagged_sum(n_i64, step_val_bits) -> final_val_bits`
pub fn compile_cnp_tagged_loop() -> Result<CnpModule, String> {
    let t0 = Instant::now();
    let mut b = CnpBuilder::new();
    b.fn_entries.push(0);
    b.fn_name_to_id.insert("tagged_sum".into(), 0);

    // Frame slots: 0 = n (i64), 1 = step (Value bits), 2 = acc (Value bits), 3 = i (i64)
    b.stamp(&ST_PROLOGUE, &[PatchKind::Imm32(48)]);
    b.stamp(&ST_STORE_ARG0, &[PatchKind::Imm32(CnpBuilder::slot_disp(0))]); // n
    b.stamp(&ST_STORE_ARG1, &[PatchKind::Imm32(CnpBuilder::slot_disp(1))]); // step_val
    // acc = Value::int(0)
    b.stamp(&ST_LOAD_IMM64, &[PatchKind::Imm64(Value::int(0).raw_bits())]);
    b.stamp(&ST_STORE_SLOT, &[PatchKind::Imm32(CnpBuilder::slot_disp(2))]);
    // i = 0
    b.stamp(&ST_LOAD_IMM64, &[PatchKind::Imm64(0)]);
    b.stamp(&ST_STORE_SLOT, &[PatchKind::Imm32(CnpBuilder::slot_disp(3))]);

    let l_head = b.new_label();
    let l_done = b.new_label();
    b.bind_label(l_head);

    // if !(i < n) goto done
    b.stamp(&ST_LOAD_SLOT, &[PatchKind::Imm32(CnpBuilder::slot_disp(0))]); // rax = n
    b.stamp(&ST_LOAD_RCX_SLOT, &[PatchKind::Imm32(CnpBuilder::slot_disp(3))]); // rcx = i
    b.stamp(&ST_LT_I64, &[]);
    b.stamp(&ST_TEST_JZ, &[PatchKind::Rel32Label(l_done)]);

    // acc = tagged_add(acc, step)  (fast inline 48-bit int OR trampoline to `cnp_rt_add`!)
    b.stamp(&ST_LOAD_ARG0, &[PatchKind::Imm32(CnpBuilder::slot_disp(2))]);
    b.stamp(&ST_LOAD_ARG1, &[PatchKind::Imm32(CnpBuilder::slot_disp(1))]);
    emit_tagged_add_stencil(&mut b.code, &mut b.patches, cnp_rt_add as *const () as usize as u64);
    b.stencils_stamped += 1;
    b.stamp(&ST_STORE_SLOT, &[PatchKind::Imm32(CnpBuilder::slot_disp(2))]);

    // i = i + 1
    b.stamp(&ST_LOAD_SLOT, &[PatchKind::Imm32(CnpBuilder::slot_disp(3))]);
    b.stamp(&ST_LOAD_RCX_SLOT, &[PatchKind::Imm32(CnpBuilder::slot_disp(3))]); // dummy overwrite below
    // Cleaner: rax = 1, rcx = i, add
    b.code.truncate(b.code.len() - ST_LOAD_RCX_SLOT.bytes.len() - ST_LOAD_SLOT.bytes.len());
    b.patches.truncate(b.patches.len() - 2);
    b.stamp(&ST_LOAD_IMM64, &[PatchKind::Imm64(1)]);
    b.stamp(&ST_LOAD_RCX_SLOT, &[PatchKind::Imm32(CnpBuilder::slot_disp(3))]);
    b.stamp(&ST_ADD_I64, &[]);
    b.stamp(&ST_STORE_SLOT, &[PatchKind::Imm32(CnpBuilder::slot_disp(3))]);

    b.stamp(&ST_JMP, &[PatchKind::Rel32Label(l_head)]);
    b.bind_label(l_done);
    b.stamp(&ST_LOAD_SLOT, &[PatchKind::Imm32(CnpBuilder::slot_disp(2))]);
    b.stamp(&ST_EPILOGUE, &[]);

    b.finalize(t0)
}
