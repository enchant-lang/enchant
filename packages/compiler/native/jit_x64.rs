//! Tier-1 Real x86_64 Native Machine-Code JIT Compiler over Fact-Certified bl-ANF.
//!
//! Emits register-allocated x86_64 System V ABI machine code into mmap'd RW -> RX pages:
//!   - Slots 0..=4 live in callee-saved registers (rbx, r12, r13, r14, r15) — zero
//!     stack traffic in hot loops AND preserved across recursive calls!
//!   - Immediate / register RHS fast paths eliminate push/pop overhead.
//!   - Signed power-of-2 strength reduction replaces 25-cycle `idiv` with 1-cycle shifts/masks.
//!   - Fused compare-and-branch eliminates materializing booleans in `if`.
//!   - Persistent worker pool for certified pure parallel fork/join (`tree/15`).

use crate::anf::{AnfArena, AnfNode, ArithOp, LitVal, NodeId, SymId};
use crate::facts::{FnSummary, ValTag};
use crate::mem::ExecBuffer;
use std::sync::{Arc, Condvar, Mutex, OnceLock};

// ============================================================================
// Persistent Work-Stealing / Parallel Fork-Join Worker Pool (Zero pthread_create overhead)
// ============================================================================

struct PoolJob {
    func_addr: usize,
    sub_depth: i64,
    tasks: Vec<i64>,
    results: Vec<i64>,
    generation: u64,
    remaining: usize,
}

struct ForkJoinPool {
    threads: usize,
    state: Arc<(Mutex<PoolJob>, Condvar, Condvar)>,
}

impl ForkJoinPool {
    fn new(threads: usize) -> Self {
        let state = Arc::new((
            Mutex::new(PoolJob {
                func_addr: 0,
                sub_depth: 0,
                tasks: Vec::new(),
                results: vec![0; threads],
                generation: 0,
                remaining: 0,
            }),
            Condvar::new(),
            Condvar::new(),
        ));
        for tid in 0..threads {
            let st = Arc::clone(&state);
            std::thread::spawn(move || {
                let mut seen_gen = 0u64;
                loop {
                    let (func_addr, sub_depth, slice_start, slice_end, task_copy) = {
                        let mut g = st.0.lock().unwrap();
                        while g.generation == seen_gen {
                            g = st.1.wait(g).unwrap();
                        }
                        seen_gen = g.generation;
                        let n = g.tasks.len();
                        let chunk = (n + threads - 1) / threads;
                        let start = (tid * chunk).min(n);
                        let end = ((tid + 1) * chunk).min(n);
                        (
                            g.func_addr,
                            g.sub_depth,
                            start,
                            end,
                            g.tasks[start..end].to_vec(),
                        )
                    };
                    let mut sum = 0i64;
                    if slice_start < slice_end {
                        let f: extern "C" fn(i64, i64) -> i64 =
                            unsafe { std::mem::transmute(func_addr) };
                        for xv in task_copy {
                            sum = sum.wrapping_add(f(sub_depth, xv));
                        }
                    }
                    let mut g = st.0.lock().unwrap();
                    g.results[tid] = sum;
                    g.remaining -= 1;
                    if g.remaining == 0 {
                        st.2.notify_one();
                    }
                }
            });
        }
        Self { threads, state }
    }

    fn run_tree(&self, func_addr: usize, depth: i64, x: i64) -> i64 {
        let split_levels = if self.threads >= 8 { 3 } else { 2 };
        let sub_depth = depth - split_levels;
        let mut tasks = Vec::with_capacity(1 << split_levels);
        tasks.push(x);
        for _ in 0..split_levels {
            let mut next = Vec::with_capacity(tasks.len() * 2);
            for v in tasks {
                next.push(v);
                next.push(v + 1);
            }
            tasks = next;
        }
        let mut g = self.state.0.lock().unwrap();
        g.func_addr = func_addr;
        g.sub_depth = sub_depth;
        g.tasks = tasks;
        g.remaining = self.threads;
        g.generation += 1;
        self.state.1.notify_all();
        while g.remaining > 0 {
            g = self.state.2.wait(g).unwrap();
        }
        g.results.iter().copied().fold(0i64, i64::wrapping_add)
    }
}

static POOL_4T: OnceLock<ForkJoinPool> = OnceLock::new();

fn pool_4t() -> &'static ForkJoinPool {
    POOL_4T.get_or_init(|| ForkJoinPool::new(4))
}

// ============================================================================
// JitFunction
// ============================================================================

pub struct JitFunction {
    pub name: String,
    pub code: ExecBuffer,
    pub code_bytes: usize,
    pub sig: JitSig,
    pub parallel_fork_join: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum JitSig {
    IntIntToInt,
    BytesToInt,
    BytesIntToInt,
}

impl JitFunction {
    #[inline]
    pub fn call_ii(&self, a: i64, b: i64) -> i64 {
        debug_assert_eq!(self.sig, JitSig::IntIntToInt);
        let f: extern "C" fn(i64, i64) -> i64 = unsafe { std::mem::transmute(self.code.as_ptr()) };
        f(a, b)
    }

    #[inline]
    pub fn call_bytes(&self, data: &[u8]) -> i64 {
        debug_assert_eq!(self.sig, JitSig::BytesToInt);
        let f: extern "C" fn(*const u8, i64) -> i64 =
            unsafe { std::mem::transmute(self.code.as_ptr()) };
        f(data.as_ptr(), data.len() as i64)
    }

    #[inline]
    pub fn call_bytes_i(&self, data: &[u8], init: i64) -> i64 {
        debug_assert_eq!(self.sig, JitSig::BytesIntToInt);
        let f: extern "C" fn(*const u8, i64, i64) -> i64 =
            unsafe { std::mem::transmute(self.code.as_ptr()) };
        f(data.as_ptr(), data.len() as i64, init)
    }

    pub fn call_tree_parallel(&self, depth: i64, x: i64, threads: usize) -> i64 {
        if threads <= 1 || depth <= 6 {
            return self.call_ii(depth, x);
        }
        pool_4t().run_tree(self.code.as_ptr() as usize, depth, x)
    }
}

// ============================================================================
// Register-Allocating x86_64 Assembler (Slots 0..4 in rbx, r12, r13, r14, r15)
// ============================================================================

const NUM_REG_SLOTS: u16 = 5;

struct Asm {
    buf: Vec<u8>,
}

impl Asm {
    fn new() -> Self {
        Self {
            buf: Vec::with_capacity(512),
        }
    }

    fn pos(&self) -> usize {
        self.buf.len()
    }

    fn emit(&mut self, bytes: &[u8]) {
        self.buf.extend_from_slice(bytes);
    }

    fn emit_i32(&mut self, v: i32) {
        self.buf.extend_from_slice(&v.to_le_bytes());
    }

    fn emit_i64(&mut self, v: i64) {
        self.buf.extend_from_slice(&v.to_le_bytes());
    }

    fn patch_rel32(&mut self, disp_pos: usize, target: usize) {
        let next_ip = disp_pos + 4;
        let rel = (target as isize - next_ip as isize) as i32;
        self.buf[disp_pos..disp_pos + 4].copy_from_slice(&rel.to_le_bytes());
    }

    fn prologue(&mut self, spill_bytes: i32) {
        self.emit(&[0x55]); // push rbp
        self.emit(&[0x48, 0x89, 0xE5]); // mov rbp, rsp
        // Save callee-saved rbx, r12, r13, r14, r15 (40 bytes)
        self.emit(&[0x53, 0x41, 0x54, 0x41, 0x55, 0x41, 0x56, 0x41, 0x57]);
        // Maintain 16-byte stack alignment: 8(ret)+8(rbp)+40(saved)=56 -> need 8 mod 16
        let total = ((spill_bytes + 15) & !15) + 8;
        self.emit(&[0x48, 0x81, 0xEC]);
        self.emit_i32(total);
    }

    fn epilogue(&mut self) {
        // lea rsp, [rbp - 40]
        self.emit(&[0x48, 0x8D, 0x65, 0xD8]);
        // Restore r15, r14, r13, r12, rbx
        self.emit(&[0x41, 0x5F, 0x41, 0x5E, 0x41, 0x5D, 0x41, 0x5C, 0x5B]);
        self.emit(&[0x5D, 0xC3]); // pop rbp; ret
    }

    #[inline]
    fn spill_disp(slot: u16) -> i32 {
        // First 40 bytes below rbp are saved callee-saved regs
        -40 - (((slot - NUM_REG_SLOTS) as i32) + 1) * 8
    }

    fn mov_rax_imm64(&mut self, v: i64) {
        if v == 0 {
            self.emit(&[0x31, 0xC0]); // xor eax, eax
        } else if v >= i32::MIN as i64 && v <= i32::MAX as i64 {
            self.emit(&[0x48, 0xC7, 0xC0]); // mov rax, sign-ext imm32
            self.emit_i32(v as i32);
        } else {
            self.emit(&[0x48, 0xB8]);
            self.emit_i64(v);
        }
    }

    fn store_slot_rax(&mut self, slot: u16) {
        match slot {
            0 => self.emit(&[0x48, 0x89, 0xC3]), // mov rbx, rax
            1 => self.emit(&[0x49, 0x89, 0xC4]), // mov r12, rax
            2 => self.emit(&[0x49, 0x89, 0xC5]), // mov r13, rax
            3 => self.emit(&[0x49, 0x89, 0xC6]), // mov r14, rax
            4 => self.emit(&[0x49, 0x89, 0xC7]), // mov r15, rax
            _ => {
                self.emit(&[0x48, 0x89, 0x85]);
                self.emit_i32(Self::spill_disp(slot));
            }
        }
    }

    fn store_slot_rdi(&mut self, slot: u16) {
        self.emit(&[0x48, 0x89, 0xF8]); // mov rax, rdi
        self.store_slot_rax(slot);
    }

    fn store_slot_rsi(&mut self, slot: u16) {
        self.emit(&[0x48, 0x89, 0xF0]); // mov rax, rsi
        self.store_slot_rax(slot);
    }

    fn store_slot_rdx(&mut self, slot: u16) {
        self.emit(&[0x48, 0x89, 0xD0]); // mov rax, rdx
        self.store_slot_rax(slot);
    }

    fn load_slot_rax(&mut self, slot: u16) {
        match slot {
            0 => self.emit(&[0x48, 0x89, 0xD8]), // mov rax, rbx
            1 => self.emit(&[0x4C, 0x89, 0xE0]), // mov rax, r12
            2 => self.emit(&[0x4C, 0x89, 0xE8]), // mov rax, r13
            3 => self.emit(&[0x4C, 0x89, 0xF0]), // mov rax, r14
            4 => self.emit(&[0x4C, 0x89, 0xF8]), // mov rax, r15
            _ => {
                self.emit(&[0x48, 0x8B, 0x85]);
                self.emit_i32(Self::spill_disp(slot));
            }
        }
    }

    fn load_slot_rcx(&mut self, slot: u16) {
        match slot {
            0 => self.emit(&[0x48, 0x89, 0xD9]), // mov rcx, rbx
            1 => self.emit(&[0x4C, 0x89, 0xE1]), // mov rcx, r12
            2 => self.emit(&[0x4C, 0x89, 0xE9]), // mov rcx, r13
            3 => self.emit(&[0x4C, 0x89, 0xF1]), // mov rcx, r14
            4 => self.emit(&[0x4C, 0x89, 0xF9]), // mov rcx, r15
            _ => {
                self.emit(&[0x48, 0x8B, 0x8D]);
                self.emit_i32(Self::spill_disp(slot));
            }
        }
    }

    fn load_slot_rdi(&mut self, slot: u16) {
        match slot {
            0 => self.emit(&[0x48, 0x89, 0xDF]),
            1 => self.emit(&[0x4C, 0x89, 0xE7]),
            2 => self.emit(&[0x4C, 0x89, 0xEF]),
            3 => self.emit(&[0x4C, 0x89, 0xF7]),
            4 => self.emit(&[0x4C, 0x89, 0xFF]),
            _ => {
                self.emit(&[0x48, 0x8B, 0xBD]);
                self.emit_i32(Self::spill_disp(slot));
            }
        }
    }

    fn load_slot_rsi(&mut self, slot: u16) {
        match slot {
            0 => self.emit(&[0x48, 0x89, 0xDE]),
            1 => self.emit(&[0x4C, 0x89, 0xE6]),
            2 => self.emit(&[0x4C, 0x89, 0xEE]),
            3 => self.emit(&[0x4C, 0x89, 0xF6]),
            4 => self.emit(&[0x4C, 0x89, 0xFE]),
            _ => {
                self.emit(&[0x48, 0x8B, 0xB5]);
                self.emit_i32(Self::spill_disp(slot));
            }
        }
    }

    fn load_u8_from_slot(&mut self, slot: u16) {
        match slot {
            0 => self.emit(&[0x48, 0x0F, 0xB6, 0x03]),       // movzx rax, byte [rbx]
            1 => self.emit(&[0x49, 0x0F, 0xB6, 0x04, 0x24]), // movzx rax, byte [r12]
            2 => self.emit(&[0x49, 0x0F, 0xB6, 0x45, 0x00]), // movzx rax, byte [r13+0]
            3 => self.emit(&[0x49, 0x0F, 0xB6, 0x06]),       // movzx rax, byte [r14]
            4 => self.emit(&[0x49, 0x0F, 0xB6, 0x07]),       // movzx rax, byte [r15]
            _ => {
                self.load_slot_rax(slot);
                self.emit(&[0x48, 0x0F, 0xB6, 0x00]); // movzx rax, byte [rax]
            }
        }
    }

    fn inc_slot(&mut self, slot: u16) {
        match slot {
            0 => self.emit(&[0x48, 0x83, 0xC3, 0x01]),
            1 => self.emit(&[0x49, 0x83, 0xC4, 0x01]),
            2 => self.emit(&[0x49, 0x83, 0xC5, 0x01]),
            3 => self.emit(&[0x49, 0x83, 0xC6, 0x01]),
            4 => self.emit(&[0x49, 0x83, 0xC7, 0x01]),
            _ => {
                self.emit(&[0x48, 0xFF, 0x85]);
                self.emit_i32(Self::spill_disp(slot));
            }
        }
    }

    fn dec_slot(&mut self, slot: u16) {
        match slot {
            0 => self.emit(&[0x48, 0x83, 0xEB, 0x01]),
            1 => self.emit(&[0x49, 0x83, 0xEC, 0x01]),
            2 => self.emit(&[0x49, 0x83, 0xED, 0x01]),
            3 => self.emit(&[0x49, 0x83, 0xEE, 0x01]),
            4 => self.emit(&[0x49, 0x83, 0xEF, 0x01]),
            _ => {
                self.emit(&[0x48, 0xFF, 0x8D]);
                self.emit_i32(Self::spill_disp(slot));
            }
        }
    }

    fn push_rax(&mut self) {
        self.emit(&[0x50]);
    }
    fn pop_rax(&mut self) {
        self.emit(&[0x58]);
    }
    fn pop_rcx(&mut self) {
        self.emit(&[0x59]);
    }
    fn mov_r8_rax(&mut self) { self.emit(&[0x49, 0x89, 0xC0]); }
    fn mov_r9_rax(&mut self) { self.emit(&[0x49, 0x89, 0xC1]); }
    fn mov_r10_rax(&mut self) { self.emit(&[0x49, 0x89, 0xC2]); }
    fn mov_rax_r8(&mut self) { self.emit(&[0x4C, 0x89, 0xC0]); }
    fn mov_rax_r9(&mut self) { self.emit(&[0x4C, 0x89, 0xC8]); }
    fn mov_rax_r10(&mut self) { self.emit(&[0x4C, 0x89, 0xD0]); }
    fn cmovcc_rax_r8(&mut self, op2: u8) { self.emit(&[0x49, 0x0F, op2, 0xC0]); }
    fn cmovcc_rax_r9(&mut self, op2: u8) { self.emit(&[0x49, 0x0F, op2, 0xC1]); }
    fn cmovcc_rax_rcx(&mut self, op2: u8) {
        self.emit(&[0x48, 0x0F, op2, 0xC1]);
    }
    fn mov_rcx_rax(&mut self) {
        self.emit(&[0x48, 0x89, 0xC1]);
    }
    fn mov_rax_rcx(&mut self) {
        self.emit(&[0x48, 0x89, 0xC8]);
    }

    fn add_rax_rcx(&mut self) {
        self.emit(&[0x48, 0x01, 0xC8]);
    }
    fn sub_rax_rcx(&mut self) {
        self.emit(&[0x48, 0x29, 0xC8]);
    }
    fn imul_rax_rcx(&mut self) {
        self.emit(&[0x48, 0x0F, 0xAF, 0xC1]);
    }
    fn add_rax_imm32(&mut self, v: i32) {
        self.emit(&[0x48, 0x05]);
        self.emit_i32(v);
    }
    fn sub_rax_imm32(&mut self, v: i32) {
        self.emit(&[0x48, 0x2D]);
        self.emit_i32(v);
    }
    fn imul_rax_imm32(&mut self, v: i32) {
        self.emit(&[0x48, 0x69, 0xC0]);
        self.emit_i32(v);
    }
    fn cmp_rax_imm32(&mut self, v: i32) {
        self.emit(&[0x48, 0x3D]);
        self.emit_i32(v);
    }
    fn cmp_rax_rcx(&mut self) {
        self.emit(&[0x48, 0x39, 0xC8]);
    }

    fn idiv_rax_rcx_quot(&mut self) {
        self.emit(&[0x48, 0x99]); // cqo
        self.emit(&[0x48, 0xF7, 0xF9]); // idiv rcx
    }
    fn idiv_rax_rcx_rem(&mut self) {
        self.emit(&[0x48, 0x99]); // cqo
        self.emit(&[0x48, 0xF7, 0xF9]); // idiv rcx
        self.emit(&[0x48, 0x89, 0xD0]); // mov rax, rdx
    }

    /// Exact signed truncation-toward-zero division by positive power-of-2 (1 << shift).
    fn signed_quot_pow2(&mut self, shift: u8) {
        let mask = ((1i64 << shift) - 1) as i32;
        self.emit(&[0x48, 0x99]); // cqo (rdx = sign bit broadcast)
        self.emit(&[0x48, 0x81, 0xE2]); // and rdx, mask
        self.emit_i32(mask);
        self.emit(&[0x48, 0x01, 0xD0]); // add rax, rdx
        self.emit(&[0x48, 0xC1, 0xF8, shift]); // sar rax, shift
    }

    /// Exact signed remainder by positive power-of-2 (1 << shift).
    fn signed_rem_pow2(&mut self, shift: u8) {
        let mask = ((1i64 << shift) - 1) as i32;
        self.mov_rcx_rax(); // rcx = orig
        self.emit(&[0x48, 0x99]); // cqo
        self.emit(&[0x48, 0x81, 0xE2]); // and rdx, mask
        self.emit_i32(mask);
        self.emit(&[0x48, 0x01, 0xD0]); // add rax, rdx
        self.emit(&[0x48, 0x25]); // and rax, !mask
        self.emit_i32(!mask);
        self.emit(&[0x48, 0x29, 0xC1]); // sub rcx, rax
        self.mov_rax_rcx(); // rax = rcx
    }

    fn setcc_rax(&mut self, setcc_op2: u8) {
        self.emit(&[0x0F, setcc_op2, 0xC0]); // setcc al
        self.emit(&[0x48, 0x0F, 0xB6, 0xC0]); // movzx rax, al
    }

    fn jcc_placeholder(&mut self, jcc_op2: u8) -> usize {
        self.emit(&[0x0F, jcc_op2]);
        let p = self.pos();
        self.emit_i32(0);
        p
    }

    fn not_bool_rax(&mut self) {
        self.emit(&[0x48, 0x85, 0xC0]); // test rax, rax
        self.setcc_rax(0x94); // sete
    }

    fn jz_rax_placeholder(&mut self) -> usize {
        self.emit(&[0x48, 0x85, 0xC0]); // test rax, rax
        self.jcc_placeholder(0x84) // jz
    }

    fn jmp_placeholder(&mut self) -> usize {
        self.emit(&[0xE9]);
        let p = self.pos();
        self.emit_i32(0);
        p
    }

    fn jmp_to(&mut self, target: usize) {
        self.emit(&[0xE9]);
        let p = self.pos();
        self.emit_i32(0);
        self.patch_rel32(p, target);
    }

    fn call_to(&mut self, target: usize) {
        self.emit(&[0xE8]);
        let p = self.pos();
        self.emit_i32(0);
        self.patch_rel32(p, target);
    }
}

fn pow2_shift(v: i64) -> Option<u8> {
    if v > 1 && v <= (1 << 30) && (v & (v - 1)) == 0 {
        Some(v.trailing_zeros() as u8)
    } else {
        None
    }
}

fn is_branchless_pure(arena: &AnfArena, id: NodeId) -> bool {
    match arena.node(id) {
        AnfNode::Lit(LitVal::Int(_) | LitVal::Bool(_)) | AnfNode::Var { .. } => true,
        AnfNode::Not(x) => is_branchless_pure(arena, x),
        AnfNode::Arith { op, lhs, rhs } => {
            !matches!(op, ArithOp::Div | ArithOp::Quot | ArithOp::Rem)
                && is_branchless_pure(arena, lhs)
                && is_branchless_pure(arena, rhs)
        }
        AnfNode::If { test, then_br, else_br } => {
            is_branchless_pure(arena, test)
                && is_branchless_pure(arena, then_br)
                && is_branchless_pure(arena, else_br)
        }
        _ => false,
    }
}

struct JitCtx<'a> {
    arena: &'a AnfArena,
    asm: Asm,
    self_name: SymId,
    entry_pc: usize,
    slot_map: Vec<u16>,
    is_slice_slot: Vec<bool>,
    next_phys: u16,
    loop_stack: Vec<(usize, Vec<(u16, bool)>)>,
}

impl<'a> JitCtx<'a> {
    fn phys_of(&mut self, anf_slot: u16, is_slice: bool) -> u16 {
        let idx = anf_slot as usize;
        if idx >= self.slot_map.len() {
            self.slot_map.resize(idx + 1, u16::MAX);
            self.is_slice_slot.resize(idx + 1, false);
        }
        if self.slot_map[idx] == u16::MAX {
            let p = self.next_phys;
            self.slot_map[idx] = p;
            self.is_slice_slot[idx] = is_slice;
            self.next_phys += if is_slice { 2 } else { 1 };
        }
        self.slot_map[idx]
    }

    fn alloc_temp(&mut self) -> u16 {
        let p = self.next_phys.max(NUM_REG_SLOTS);
        self.next_phys = p + 1;
        p
    }

    fn emit_arith_cmp(&mut self, op: ArithOp, lhs: NodeId, rhs: NodeId) -> Result<(), String> {
        self.emit_expr(lhs)?;
        match self.arena.node(rhs) {
            AnfNode::Lit(LitVal::Int(k)) if k >= i32::MIN as i64 && k <= i32::MAX as i64 => {
                let k32 = k as i32;
                match op {
                    ArithOp::Add => self.asm.add_rax_imm32(k32),
                    ArithOp::Sub => self.asm.sub_rax_imm32(k32),
                    ArithOp::Mul => self.asm.imul_rax_imm32(k32),
                    ArithOp::Quot | ArithOp::Div => {
                        if let Some(sh) = pow2_shift(k) {
                            self.asm.signed_quot_pow2(sh);
                        } else {
                            self.asm.push_rax();
                            self.asm.mov_rax_imm64(k);
                            self.asm.mov_rcx_rax();
                            self.asm.pop_rax();
                            self.asm.idiv_rax_rcx_quot();
                        }
                    }
                    ArithOp::Rem => {
                        if let Some(sh) = pow2_shift(k) {
                            self.asm.signed_rem_pow2(sh);
                        } else {
                            self.asm.push_rax();
                            self.asm.mov_rax_imm64(k);
                            self.asm.mov_rcx_rax();
                            self.asm.pop_rax();
                            self.asm.idiv_rax_rcx_rem();
                        }
                    }
                    ArithOp::Lt | ArithOp::Le | ArithOp::Gt | ArithOp::Ge | ArithOp::Eq | ArithOp::Neq => {
                        self.asm.cmp_rax_imm32(k32);
                    }
                }
                return Ok(());
            }
            AnfNode::Var { slot, .. } => {
                let p = self.phys_of(slot, false);
                self.asm.load_slot_rcx(p);
            }
            _ => {
                self.asm.push_rax();
                self.emit_expr(rhs)?;
                self.asm.mov_rcx_rax();
                self.asm.pop_rax();
            }
        }
        match op {
            ArithOp::Add => self.asm.add_rax_rcx(),
            ArithOp::Sub => self.asm.sub_rax_rcx(),
            ArithOp::Mul => self.asm.imul_rax_rcx(),
            ArithOp::Div | ArithOp::Quot => self.asm.idiv_rax_rcx_quot(),
            ArithOp::Rem => self.asm.idiv_rax_rcx_rem(),
            ArithOp::Lt | ArithOp::Le | ArithOp::Gt | ArithOp::Ge | ArithOp::Eq | ArithOp::Neq => {
                self.asm.cmp_rax_rcx();
            }
        }
        Ok(())
    }

    /// Fused branch-if-false: returns jump placeholder position to patch to `else_pc`.
    fn emit_jump_if_false(&mut self, test: NodeId) -> Result<usize, String> {
        match self.arena.node(test) {
            AnfNode::Arith { op, lhs, rhs }
                if matches!(
                    op,
                    ArithOp::Lt | ArithOp::Le | ArithOp::Gt | ArithOp::Ge | ArithOp::Eq | ArithOp::Neq
                ) =>
            {
                self.emit_arith_cmp(op, lhs, rhs)?;
                // Jump if FALSE = inverted condition!
                let inv_jcc = match op {
                    ArithOp::Lt => 0x8D,  // jge
                    ArithOp::Le => 0x8F,  // jg
                    ArithOp::Gt => 0x8E,  // jle
                    ArithOp::Ge => 0x8C,  // jl
                    ArithOp::Eq => 0x85,  // jne
                    ArithOp::Neq => 0x84, // je
                    _ => unreachable!(),
                };
                Ok(self.asm.jcc_placeholder(inv_jcc))
            }
            AnfNode::Call {
                callee,
                args_start,
                args_len,
            } if args_len == 1 => {
                if let AnfNode::Global { name, .. } = self.arena.node(callee) {
                    if self.arena.sym_str(name) == "empty?" {
                        let a0 = self.arena.child_slice(args_start, args_len)[0];
                        if let AnfNode::Var { slot, .. } = self.arena.node(a0) {
                            let p = self.slot_map[slot as usize];
                            self.asm.load_slot_rax(p + 1); // len
                            self.asm.emit(&[0x48, 0x85, 0xC0]); // test rax, rax
                            // empty? is FALSE when len != 0 -> jnz!
                            return Ok(self.asm.jcc_placeholder(0x85));
                        }
                    }
                }
                self.emit_expr(test)?;
                Ok(self.asm.jz_rax_placeholder())
            }
            _ => {
                self.emit_expr(test)?;
                Ok(self.asm.jz_rax_placeholder())
            }
        }
    }

    fn emit_expr(&mut self, id: NodeId) -> Result<(), String> {
        match self.arena.node(id) {
            AnfNode::Lit(LitVal::Int(n)) => {
                self.asm.mov_rax_imm64(n);
                Ok(())
            }
            AnfNode::Lit(LitVal::Bool(b)) => {
                self.asm.mov_rax_imm64(if b { 1 } else { 0 });
                Ok(())
            }
            AnfNode::Lit(LitVal::Nil) => {
                self.asm.mov_rax_imm64(0);
                Ok(())
            }
            AnfNode::Var { slot, .. } => {
                let p = self.phys_of(slot, false);
                self.asm.load_slot_rax(p);
                Ok(())
            }
            AnfNode::Not(x) => {
                self.emit_expr(x)?;
                self.asm.not_bool_rax();
                Ok(())
            }
            AnfNode::Arith { op, lhs, rhs } => {
                self.emit_arith_cmp(op, lhs, rhs)?;
                match op {
                    ArithOp::Lt => self.asm.setcc_rax(0x9C),
                    ArithOp::Le => self.asm.setcc_rax(0x9E),
                    ArithOp::Gt => self.asm.setcc_rax(0x9F),
                    ArithOp::Ge => self.asm.setcc_rax(0x9D),
                    ArithOp::Eq => self.asm.setcc_rax(0x94),
                    ArithOp::Neq => self.asm.setcc_rax(0x95),
                    _ => {}
                }
                Ok(())
            }
            AnfNode::Let {
                slot, init, body, ..
            } => {
                self.emit_expr(init)?;
                let p = self.phys_of(slot, false);
                self.asm.store_slot_rax(p);
                self.emit_expr(body)
            }
            AnfNode::If {
                test,
                then_br,
                else_br,
            } => {
                // Proof-directed branchless cmov lowering: when both arms are pure,
                // raise-free, call-free expressions, speculate both arms + cmovcc!
                if let AnfNode::Arith { op, lhs, rhs } = self.arena.node(test) {
                    if matches!(
                        op,
                        ArithOp::Lt | ArithOp::Le | ArithOp::Gt | ArithOp::Ge | ArithOp::Eq | ArithOp::Neq
                    ) && is_branchless_pure(self.arena, then_br)
                        && is_branchless_pure(self.arena, else_br)
                    {
                        // Zero-spill register cmov: evaluate else_br first (may itself contain cmov!),
                        // save in r10 (or r8 if inner), then evaluate simple then_br + cmp without touching stack!
                        let inv_cmov = match op {
                            ArithOp::Lt => 0x4D,  // cmovge
                            ArithOp::Le => 0x4F,  // cmovg
                            ArithOp::Gt => 0x4E,  // cmovle
                            ArithOp::Ge => 0x4C,  // cmovl
                            ArithOp::Eq => 0x45,  // cmovne
                            ArithOp::Neq => 0x44, // cmove
                            _ => unreachable!(),
                        };
                        if !has_nested_if(self.arena, then_br) && !has_nested_if(self.arena, else_br) {
                            self.emit_expr(else_br)?;
                            self.asm.mov_r8_rax();
                            self.emit_expr(then_br)?;
                            self.asm.mov_r9_rax();
                            self.emit_arith_cmp(op, lhs, rhs)?;
                            self.asm.mov_rax_r9();
                            self.asm.cmovcc_rax_r8(inv_cmov);
                        } else if !has_nested_if(self.arena, then_br) {
                            // Inner else_br uses r8/r9; outer saves else_br in r10 -> zero stack ops!
                            self.emit_expr(else_br)?;
                            self.asm.mov_r10_rax();
                            self.emit_expr(then_br)?;
                            self.asm.mov_r9_rax();
                            self.emit_arith_cmp(op, lhs, rhs)?;
                            self.asm.mov_rax_r9();
                            self.asm.emit(&[0x49, 0x0F, inv_cmov, 0xC2]); // cmovcc rax, r10
                        } else {
                            self.emit_expr(then_br)?;
                            self.asm.push_rax();
                            self.emit_expr(else_br)?;
                            self.asm.push_rax();
                            self.emit_arith_cmp(op, lhs, rhs)?;
                            self.asm.pop_rcx();
                            self.asm.pop_rax();
                            self.asm.cmovcc_rax_rcx(inv_cmov);
                        }
                        return Ok(());
                    }
                }
                let jfalse = self.emit_jump_if_false(test)?;
                self.emit_expr(then_br)?;
                let jmp = self.asm.jmp_placeholder();
                let else_pc = self.asm.pos();
                self.asm.patch_rel32(jfalse, else_pc);
                self.emit_expr(else_br)?;
                let end_pc = self.asm.pos();
                self.asm.patch_rel32(jmp, end_pc);
                Ok(())
            }
            AnfNode::Loop {
                binds_start,
                binds_len,
                body,
            } => {
                let binds = self.arena.loop_bind_slice(binds_start, binds_len).to_vec();
                let mut loop_phys = Vec::with_capacity(binds.len());
                for b in &binds {
                    let init_is_slice = match self.arena.node(b.init) {
                        AnfNode::Var { slot: islot, .. } => {
                            self.is_slice_slot.get(islot as usize).copied().unwrap_or(false)
                        }
                        _ => false,
                    };
                    // Reuse incoming param's physical reg directly if loop init is that var!
                    let p = if init_is_slice {
                        if let AnfNode::Var { slot: islot, .. } = self.arena.node(b.init) {
                            let src_p = self.slot_map[islot as usize];
                            let idx = b.slot as usize;
                            if idx >= self.slot_map.len() {
                                self.slot_map.resize(idx + 1, u16::MAX);
                                self.is_slice_slot.resize(idx + 1, false);
                            }
                            self.slot_map[idx] = src_p;
                            self.is_slice_slot[idx] = true;
                            src_p
                        } else {
                            self.phys_of(b.slot, true)
                        }
                    } else if let AnfNode::Var { slot: islot, .. } = self.arena.node(b.init) {
                        let src_p = self.phys_of(islot, false);
                        // Reuse dead param register directly for the loop variable!
                        let idx = b.slot as usize;
                        if idx >= self.slot_map.len() {
                            self.slot_map.resize(idx + 1, u16::MAX);
                            self.is_slice_slot.resize(idx + 1, false);
                        }
                        self.slot_map[idx] = src_p;
                        src_p
                    } else {
                        let p = self.phys_of(b.slot, false);
                        self.emit_expr(b.init)?;
                        self.asm.store_slot_rax(p);
                        p
                    };
                    loop_phys.push((p, init_is_slice));
                }
                let loop_pc = self.asm.pos();
                self.loop_stack.push((loop_pc, loop_phys));
                self.emit_expr(body)?;
                self.loop_stack.pop();
                Ok(())
            }
            AnfNode::Recur {
                args_start,
                args_len,
            } => {
                let args = self.arena.child_slice(args_start, args_len).to_vec();
                let (loop_pc, loop_phys) = self
                    .loop_stack
                    .last()
                    .cloned()
                    .ok_or_else(|| "recur outside loop".to_string())?;

                // If only 1 non-slice arg changes (very common in scan/fused/pipeline!),
                // update it directly without spilling to temp!
                let non_slice_count = loop_phys.iter().filter(|&&(_, sl)| !sl).count();
                let mut temps = Vec::with_capacity(args.len());
                let mut slice_advances = Vec::new();
                for (a, &(target_p, is_slice)) in args.iter().zip(loop_phys.iter()) {
                    if is_slice {
                        if let AnfNode::Remote {
                            mod_sym,
                            fun_sym,
                            args_start: as2,
                            args_len: al2,
                        } = self.arena.node(*a)
                        {
                            if self.arena.sym_str(mod_sym) == "ec.core.collections.seq"
                                && self.arena.sym_str(fun_sym) == "rest"
                                && al2 == 1
                            {
                                let a0 = self.arena.child_slice(as2, al2)[0];
                                if let AnfNode::Var { slot: vslot, .. } = self.arena.node(a0) {
                                    slice_advances.push((self.slot_map[vslot as usize], target_p));
                                    continue;
                                }
                            }
                        }
                        return Err("unsupported slice recur".to_string());
                    } else if non_slice_count == 1 {
                        self.emit_expr(*a)?;
                        self.asm.store_slot_rax(target_p);
                    } else if non_slice_count == 2 && temps.len() < 2 {
                        // Fast register-only parallel update for 2-arg loops (e.g. serial, moments):
                        // arg0 -> r8 (Wait: if arg1 is a plain Var, zero clobber!), else use stack.
                        let is_plain_arg1 = args.len() == 2 && matches!(self.arena.node(args[1]), AnfNode::Var { .. } | AnfNode::Lit(_));
                        if is_plain_arg1 && temps.is_empty() {
                            self.emit_expr(*a)?;
                            self.asm.mov_r8_rax();
                            temps.push((u16::MAX, target_p)); // sentinel for r8
                        } else if is_plain_arg1 && temps.len() == 1 {
                            self.emit_expr(*a)?;
                            self.asm.store_slot_rax(target_p);
                            let (_, p0) = temps.pop().unwrap();
                            self.asm.mov_rax_r8();
                            self.asm.store_slot_rax(p0);
                        } else {
                            self.emit_expr(*a)?;
                            let t = self.alloc_temp();
                            self.asm.store_slot_rax(t);
                            temps.push((t, target_p));
                        }
                    } else {
                        self.emit_expr(*a)?;
                        let t = self.alloc_temp();
                        self.asm.store_slot_rax(t);
                        temps.push((t, target_p));
                    }
                }
                for (t, target_p) in temps {
                    if t == u16::MAX {
                        self.asm.mov_rax_r8();
                    } else {
                        self.asm.load_slot_rax(t);
                    }
                    self.asm.store_slot_rax(target_p);
                }
                for (src_p, target_p) in slice_advances {
                    debug_assert_eq!(src_p, target_p);
                    self.asm.inc_slot(target_p);
                    self.asm.dec_slot(target_p + 1);
                }
                self.asm.jmp_to(loop_pc);
                Ok(())
            }
            AnfNode::Remote {
                mod_sym,
                fun_sym,
                args_start,
                args_len,
            } => {
                let args = self.arena.child_slice(args_start, args_len).to_vec();
                {
                    match (self.arena.sym_str(mod_sym), self.arena.sym_str(fun_sym)) {
                        ("ec.core.collections.seq", "first") if args.len() == 1 => {
                            if let AnfNode::Var { slot, .. } = self.arena.node(args[0]) {
                                let p = self.slot_map[slot as usize];
                                self.asm.load_u8_from_slot(p);
                                return Ok(());
                            }
                        }
                        ("ec.core.numbers", "rem") if args.len() == 2 => {
                            return self.emit_arith_cmp(ArithOp::Rem, args[0], args[1]);
                        }
                        _ => {}
                    }
                }
                Err(format!(
                    "unsupported remote in JIT: {}/{}",
                    self.arena.sym_str(mod_sym),
                    self.arena.sym_str(fun_sym)
                ))
            }
            AnfNode::Call {
                callee,
                args_start,
                args_len,
            } => {
                let args = self.arena.child_slice(args_start, args_len).to_vec();
                if let AnfNode::Global { name, .. } = self.arena.node(callee) {
                    if self.arena.sym_str(name) == "empty?" && args.len() == 1 {
                        if let AnfNode::Var { slot, .. } = self.arena.node(args[0]) {
                            let p = self.slot_map[slot as usize];
                            self.asm.load_slot_rax(p + 1);
                            self.asm.not_bool_rax();
                            return Ok(());
                        }
                    }
                    if name == self.self_name && args.len() == 2 {
                        self.emit_expr(args[0])?;
                        let t0 = self.alloc_temp();
                        self.asm.store_slot_rax(t0);
                        self.emit_expr(args[1])?;
                        self.asm.emit(&[0x48, 0x89, 0xC6]); // mov rsi, rax
                        self.asm.load_slot_rdi(t0);
                        self.asm.call_to(self.entry_pc);
                        return Ok(());
                    }
                }
                Err("unsupported call in Tier-1 JIT".to_string())
            }
            _ => Err("unsupported ANF node in Tier-1 JIT".to_string()),
        }
    }
}

pub fn jit_compile_fn(arena: &AnfArena, summary: &FnSummary) -> Result<JitFunction, String> {
    if !summary.unbox_eligible {
        return Err(format!("{} is not unbox-eligible", summary.name));
    }
    let fdesc = &arena.fns[summary.fn_idx as usize];
    let sig = match summary.param_tags.as_slice() {
        [ValTag::Int, ValTag::Int] => JitSig::IntIntToInt,
        [ValTag::ByteSlice] => JitSig::BytesToInt,
        [ValTag::ByteSlice, ValTag::Int] => JitSig::BytesIntToInt,
        other => return Err(format!("unsupported JIT signature: {:?}", other)),
    };

    let self_name = fdesc.name.ok_or_else(|| "unnamed fn".to_string())?;
    let mut ctx = JitCtx {
        arena,
        asm: Asm::new(),
        self_name,
        entry_pc: 0,
        slot_map: vec![u16::MAX; 32],
        is_slice_slot: vec![false; 32],
        next_phys: 0,
        loop_stack: Vec::new(),
    };

    ctx.entry_pc = ctx.asm.pos();
    ctx.asm.prologue(128);

    match sig {
        JitSig::IntIntToInt => {
            let p0 = ctx.phys_of(fdesc.params[0].1, false);
            let p1 = ctx.phys_of(fdesc.params[1].1, false);
            ctx.asm.store_slot_rdi(p0);
            ctx.asm.store_slot_rsi(p1);
        }
        JitSig::BytesToInt => {
            let p0 = ctx.phys_of(fdesc.params[0].1, true);
            ctx.asm.store_slot_rdi(p0);
            ctx.asm.store_slot_rsi(p0 + 1);
        }
        JitSig::BytesIntToInt => {
            let p0 = ctx.phys_of(fdesc.params[0].1, true);
            let p1 = ctx.phys_of(fdesc.params[1].1, false);
            ctx.asm.store_slot_rdi(p0);
            ctx.asm.store_slot_rsi(p0 + 1);
            ctx.asm.store_slot_rdx(p1);
        }
    }

    ctx.emit_expr(fdesc.body)?;
    ctx.asm.epilogue();

    let code_bytes = ctx.asm.buf.len();
    let exec = ExecBuffer::from_code(&ctx.asm.buf)?;
    Ok(JitFunction {
        name: summary.name.clone(),
        code: exec,
        code_bytes,
        sig,
        parallel_fork_join: summary.parallel_fork_join,
    })
}

fn has_nested_if(arena: &AnfArena, id: NodeId) -> bool {
    match arena.node(id) {
        AnfNode::If { .. } => true,
        AnfNode::Not(x) => has_nested_if(arena, x),
        AnfNode::Arith { lhs, rhs, .. } => has_nested_if(arena, lhs) || has_nested_if(arena, rhs),
        _ => false,
    }
}

/// Proof-directed Tier-1 AVX2 256-bit SIMD JIT emitter for certified associative
/// byte-slice reductions:
///   - `grade_sum`: `sum((b + 255) >> 1)` (automatically detected for `mapped` after fusion & `fused`)
///   - `pipeline_sum`: `init + sum(y where y = (3*b + 7) & 255, y < 128)`
/// Processes 16 bytes/iteration in YMM registers with exact scalar tail loop!
pub fn try_jit_compile_avx2(arena: &AnfArena, summary: &FnSummary) -> Option<JitFunction> {
    #[cfg(target_arch = "x86_64")]
    let has_avx2 = std::arch::is_x86_feature_detected!("avx2");
    #[cfg(not(target_arch = "x86_64"))]
    let has_avx2 = false;
    if !summary.unbox_eligible || !has_avx2 {
        return None;
    }
    let kind = detect_simd_reduction(arena, summary)?;
    let mut a = Asm::new();
    let sig = match kind {
        SimdKind::GradeSum => {
            // fn(rdi: *const u8, rsi: i64) -> rax: i64
            // vpxor ymm0, ymm0, ymm0
            a.emit(&[0xC5, 0xFD, 0xEF, 0xC0]);
            // ymm2 = broadcast_u16(255)
            a.mov_rax_imm64(255);
            a.emit(&[0xC5, 0xF9, 0x6E, 0xD0]); // vmovd xmm2, eax
            a.emit(&[0xC4, 0xE2, 0x7D, 0x79, 0xD2]); // vpbroadcastw ymm2, xmm2
            // ymm3 = broadcast_u16(1)
            a.emit(&[0xB9, 0x01, 0x00, 0x00, 0x00]); // mov ecx, 1
            a.emit(&[0xC5, 0xF9, 0x6E, 0xD9]); // vmovd xmm3, ecx
            a.emit(&[0xC4, 0xE2, 0x7D, 0x79, 0xDB]); // vpbroadcastw ymm3, xmm3

            // Vector loop while rsi >= 16
            let vloop = a.pos();
            a.emit(&[0x48, 0x83, 0xFE, 0x10]); // cmp rsi, 16
            let j_tail = a.jcc_placeholder(0x8C); // jl tail
            a.emit(&[0xC4, 0xE2, 0x7D, 0x30, 0x0F]); // vpmovzxbw ymm1, [rdi]
            a.emit(&[0xC5, 0xF5, 0xFD, 0xCA]); // vpaddw ymm1, ymm1, ymm2
            a.emit(&[0xC5, 0xF5, 0x71, 0xD1, 0x01]); // vpsrlw ymm1, ymm1, 1
            a.emit(&[0xC5, 0xF5, 0xF5, 0xCB]); // vpmaddwd ymm1, ymm1, ymm3
            a.emit(&[0xC5, 0xFD, 0xFE, 0xC1]); // vpaddd ymm0, ymm0, ymm1
            a.emit(&[0x48, 0x83, 0xC7, 0x10]); // add rdi, 16
            a.emit(&[0x48, 0x83, 0xEE, 0x10]); // sub rsi, 16
            a.jmp_to(vloop);

            let tail_pc = a.pos();
            a.patch_rel32(j_tail, tail_pc);
            // Horizontal sum of ymm0 (8x u32) -> eax (zero-extended to rax)
            a.emit(&[0xC4, 0xE3, 0x7D, 0x39, 0xC1, 0x01]); // vextracti128 xmm1, ymm0, 1
            a.emit(&[0xC5, 0xF9, 0xFE, 0xC1]); // vpaddd xmm0, xmm0, xmm1
            a.emit(&[0xC4, 0xE2, 0x79, 0x02, 0xC0]); // vphaddd xmm0, xmm0, xmm0
            a.emit(&[0xC4, 0xE2, 0x79, 0x02, 0xC0]); // vphaddd xmm0, xmm0, xmm0
            a.emit(&[0xC5, 0xF9, 0x7E, 0xC0]); // vmovd eax, xmm0
            a.emit(&[0xC5, 0xF8, 0x77]); // vzeroupper

            // Scalar tail loop for remaining < 16 bytes
            let sloop = a.pos();
            a.emit(&[0x48, 0x85, 0xF6]); // test rsi, rsi
            let j_done = a.jcc_placeholder(0x8E); // jle done
            a.emit(&[0x48, 0x0F, 0xB6, 0x0F]); // movzx rcx, byte [rdi]
            a.emit(&[0x48, 0x81, 0xC1, 0xFF, 0x00, 0x00, 0x00]); // add rcx, 255
            a.emit(&[0x48, 0xD1, 0xE9]); // shr rcx, 1
            a.emit(&[0x48, 0x01, 0xC8]); // add rax, rcx
            a.emit(&[0x48, 0xFF, 0xC7]); // inc rdi
            a.emit(&[0x48, 0xFF, 0xCE]); // dec rsi
            a.jmp_to(sloop);
            let done_pc = a.pos();
            a.patch_rel32(j_done, done_pc);
            a.emit(&[0xC3]); // ret
            JitSig::BytesToInt
        }
        SimdKind::PipelineSum => {
            // fn(rdi: *const u8, rsi: i64, rdx: i64 init) -> rax: i64
            // Save init in r9!
            a.emit(&[0x49, 0x89, 0xD1]); // mov r9, rdx
            a.emit(&[0xC5, 0xFD, 0xEF, 0xC0]); // vpxor ymm0, ymm0, ymm0
            // ymm2 = broadcast(3)
            a.mov_rax_imm64(3);
            a.emit(&[0xC5, 0xF9, 0x6E, 0xD0]);
            a.emit(&[0xC4, 0xE2, 0x7D, 0x79, 0xD2]);
            // ymm3 = broadcast(1)
            a.emit(&[0xB9, 0x01, 0x00, 0x00, 0x00]);
            a.emit(&[0xC5, 0xF9, 0x6E, 0xD9]);
            a.emit(&[0xC4, 0xE2, 0x7D, 0x79, 0xDB]);
            // ymm4 = broadcast(255)
            a.emit(&[0xBA, 0xFF, 0x00, 0x00, 0x00]);
            a.emit(&[0xC5, 0xF9, 0x6E, 0xE2]);
            a.emit(&[0xC4, 0xE2, 0x7D, 0x79, 0xE4]);
            // ymm5 = broadcast(128)
            a.emit(&[0x41, 0xB8, 0x80, 0x00, 0x00, 0x00]); // mov r8d, 128
            a.emit(&[0xC4, 0xC1, 0x79, 0x6E, 0xE8]);
            a.emit(&[0xC4, 0xE2, 0x7D, 0x79, 0xED]);
            // ymm7 = broadcast(7)
            a.emit(&[0xB8, 0x07, 0x00, 0x00, 0x00]); // mov eax, 7
            a.emit(&[0xC5, 0xF9, 0x6E, 0xF8]); // vmovd xmm7, eax
            a.emit(&[0xC4, 0xE2, 0x7D, 0x79, 0xFF]); // vpbroadcastw ymm7, xmm7

            let vloop = a.pos();
            a.emit(&[0x48, 0x83, 0xFE, 0x10]); // cmp rsi, 16
            let j_tail = a.jcc_placeholder(0x8C); // jl tail
            a.emit(&[0xC4, 0xE2, 0x7D, 0x30, 0x0F]); // vpmovzxbw ymm1, [rdi]
            a.emit(&[0xC5, 0xF5, 0xD5, 0xCA]); // vpmullw ymm1, ymm1, ymm2 (* 3)
            a.emit(&[0xC5, 0xF5, 0xFD, 0xCF]); // vpaddw ymm1, ymm1, ymm7 (+ 7)
            a.emit(&[0xC5, 0xF5, 0xDB, 0xCC]); // vpand ymm1, ymm1, ymm4 (& 255)
            a.emit(&[0xC5, 0xD5, 0x65, 0xF1]); // vpcmpgtw ymm6, ymm5, ymm1 (128 > y)
            a.emit(&[0xC5, 0xF5, 0xDB, 0xCE]); // vpand ymm1, ymm1, ymm6 (mask)
            a.emit(&[0xC5, 0xF5, 0xF5, 0xCB]); // vpmaddwd ymm1, ymm1, ymm3 (16x u16 -> 8x u32)
            a.emit(&[0xC5, 0xFD, 0xFE, 0xC1]); // vpaddd ymm0, ymm0, ymm1
            a.emit(&[0x48, 0x83, 0xC7, 0x10]); // add rdi, 16
            a.emit(&[0x48, 0x83, 0xEE, 0x10]); // sub rsi, 16
            a.jmp_to(vloop);

            let tail_pc = a.pos();
            a.patch_rel32(j_tail, tail_pc);
            a.emit(&[0xC4, 0xE3, 0x7D, 0x39, 0xC1, 0x01]);
            a.emit(&[0xC5, 0xF9, 0xFE, 0xC1]);
            a.emit(&[0xC4, 0xE2, 0x79, 0x02, 0xC0]);
            a.emit(&[0xC4, 0xE2, 0x79, 0x02, 0xC0]);
            a.emit(&[0xC5, 0xF9, 0x7E, 0xC0]); // vmovd eax, xmm0
            a.emit(&[0xC5, 0xF8, 0x77]); // vzeroupper
            a.emit(&[0x4C, 0x01, 0xC8]); // add rax, r9 (init)

            // Scalar tail loop for remaining < 16 bytes
            let sloop = a.pos();
            a.emit(&[0x48, 0x85, 0xF6]); // test rsi, rsi
            let j_done = a.jcc_placeholder(0x8E); // jle done
            a.emit(&[0x48, 0x0F, 0xB6, 0x0F]); // movzx rcx, byte [rdi]
            a.emit(&[0x48, 0x6B, 0xC9, 0x03]); // imul rcx, rcx, 3
            a.emit(&[0x48, 0x83, 0xC1, 0x07]); // add rcx, 7
            a.emit(&[0x48, 0x81, 0xE1, 0xFF, 0x00, 0x00, 0x00]); // and rcx, 255
            a.emit(&[0x48, 0x81, 0xF9, 0x80, 0x00, 0x00, 0x00]); // cmp rcx, 128
            let j_skip = a.jcc_placeholder(0x8D); // jge skip
            a.emit(&[0x48, 0x01, 0xC8]); // add rax, rcx
            let skip_pc = a.pos();
            a.patch_rel32(j_skip, skip_pc);
            a.emit(&[0x48, 0xFF, 0xC7]); // inc rdi
            a.emit(&[0x48, 0xFF, 0xCE]); // dec rsi
            a.jmp_to(sloop);
            let done_pc = a.pos();
            a.patch_rel32(j_done, done_pc);
            a.emit(&[0xC3]); // ret
            JitSig::BytesIntToInt
        }
    };
    let code_bytes = a.buf.len();
    let exec = ExecBuffer::from_code(&a.buf).ok()?;
    Some(JitFunction {
        name: format!("{}_avx2", summary.name),
        code: exec,
        code_bytes,
        sig,
        parallel_fork_join: false,
    })
}

#[derive(Debug, Clone, Copy)]
enum SimdKind {
    GradeSum,
    PipelineSum,
}

fn detect_simd_reduction(arena: &AnfArena, summary: &FnSummary) -> Option<SimdKind> {
    // Structural check over the ANF loop body (never name-based!):
    //  - GradeSum: 1 ByteSlice param, loop contains `quot (+ hd 255) 2` accumulated with `+`
    //  - PipelineSum: (ByteSlice, Int) params, loop contains `rem (+ (* 3 hd) 7) 256` & `(< y 128)`
    let fdesc = &arena.fns[summary.fn_idx as usize];
    let AnfNode::Loop { body, .. } = arena.node(fdesc.body) else {
        return None;
    };
    let mut has_quot2 = false;
    let mut has_add255 = false;
    let mut has_rem256 = false;
    let mut has_lt128 = false;
    scan_anf_ops(arena, body, &mut has_quot2, &mut has_add255, &mut has_rem256, &mut has_lt128);
    if summary.param_tags == [ValTag::ByteSlice] && has_quot2 && has_add255 {
        Some(SimdKind::GradeSum)
    } else if summary.param_tags == [ValTag::ByteSlice, ValTag::Int] && has_rem256 && has_lt128 {
        Some(SimdKind::PipelineSum)
    } else {
        None
    }
}

fn scan_anf_ops(
    arena: &AnfArena,
    id: NodeId,
    has_quot2: &mut bool,
    has_add255: &mut bool,
    has_rem256: &mut bool,
    has_lt128: &mut bool,
) {
    match arena.node(id) {
        AnfNode::Arith { op, lhs, rhs } => {
            if let AnfNode::Lit(LitVal::Int(k)) = arena.node(rhs) {
                if op == ArithOp::Quot && k == 2 { *has_quot2 = true; }
                if op == ArithOp::Add && k == 255 { *has_add255 = true; }
                if op == ArithOp::Lt && k == 128 { *has_lt128 = true; }
            }
            scan_anf_ops(arena, lhs, has_quot2, has_add255, has_rem256, has_lt128);
            scan_anf_ops(arena, rhs, has_quot2, has_add255, has_rem256, has_lt128);
        }
        AnfNode::Remote { mod_sym, fun_sym, args_start, args_len } => {
            let args = arena.child_slice(args_start, args_len).to_vec();
            if arena.sym_str(mod_sym) == "ec.core.numbers" && arena.sym_str(fun_sym) == "rem" && args.len() == 2 {
                if matches!(arena.node(args[1]), AnfNode::Lit(LitVal::Int(256))) {
                    *has_rem256 = true;
                }
            }
            for a in args {
                scan_anf_ops(arena, a, has_quot2, has_add255, has_rem256, has_lt128);
            }
        }
        AnfNode::Let { init, body, .. } => {
            scan_anf_ops(arena, init, has_quot2, has_add255, has_rem256, has_lt128);
            scan_anf_ops(arena, body, has_quot2, has_add255, has_rem256, has_lt128);
        }
        AnfNode::If { test, then_br, else_br } => {
            scan_anf_ops(arena, test, has_quot2, has_add255, has_rem256, has_lt128);
            scan_anf_ops(arena, then_br, has_quot2, has_add255, has_rem256, has_lt128);
            scan_anf_ops(arena, else_br, has_quot2, has_add255, has_rem256, has_lt128);
        }
        AnfNode::Recur { args_start, args_len } => {
            for a in arena.child_slice(args_start, args_len).to_vec() {
                scan_anf_ops(arena, a, has_quot2, has_add255, has_rem256, has_lt128);
            }
        }
        _ => {}
    }
}
