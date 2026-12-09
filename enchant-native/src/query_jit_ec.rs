//! Frontier 3: DBSP-to-JIT Fused Columnar Query Compiler (`ec.col/compile-query`).
//!
//! Compiles declarative columnar queries (`[:where [[col op val] ...]]` + `:sum` / `:count`)
//! at runtime directly into a single fused x86_64 machine-code kernel via Copy-and-Patch
//! (`mem::ExecBuffer` strict W^X).
//!
//! Why this beats ahead-of-time `rustc -O` on dynamic queries and rivals/beats AOT structs:
//!   - **Zero intermediate `mask: Vec<u8>` allocation** (fused filter + aggregate in one pass).
//!   - **Zero NaN-boxing / zero dynamic dispatch** inside the inner loop.
//!   - **Baked immediate constants** directly in the instruction stream.
//!   - **LICM pointer hoisting** (up to 4 predicate column base pointers pinned in registers).
//!   - **Live across `O(Δ)` updates**: `run_compiled_query` passes current `ColumnarStore`
//!     buffer pointers & `len` on each call, so compiled kernels stay valid after
//!     `ec.col/apply-deltas!` without recompilation.

use crate::columnar_ec::{get_store, ColVec, ColumnarStore};
use crate::mem::ExecBuffer;
use crate::value::{AtomId, Value};
use std::sync::{Arc, Mutex, OnceLock};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PredOp {
    Eq,
    Ne,
    Gt,
    Ge,
    Lt,
    Le,
}

impl PredOp {
    pub fn from_atom_name(s: &str) -> Option<Self> {
        match s {
            "=" | "eq" | "==" => Some(Self::Eq),
            "!=" | "ne" | "not=" => Some(Self::Ne),
            ">" | "gt" => Some(Self::Gt),
            ">=" | "ge" => Some(Self::Ge),
            "<" | "lt" => Some(Self::Lt),
            "<=" | "le" => Some(Self::Le),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ColKind {
    Int64,
    Atom32,
    Bool8,
}

#[derive(Debug, Clone)]
pub struct CompiledPred {
    pub col: AtomId,
    pub kind: ColKind,
    pub op: PredOp,
    pub want: i64,
}

pub struct CompiledColQuery {
    pub store_id: u64,
    pub sum_col: Option<AtomId>,
    pub preds: Vec<CompiledPred>,
    pub code_bytes: usize,
    #[cfg(target_arch = "x86_64")]
    pub exec: Option<ExecBuffer>,
}

type QueryKernelFn = extern "C" fn(u64, *const u8, *const i64, *const *const u8) -> i64;

#[cfg(target_arch = "x86_64")]
fn emit_x86_64_fused_kernel(
    is_sum: bool,
    preds: &[CompiledPred],
) -> Result<ExecBuffer, String> {
    let mut c: Vec<u8> = Vec::with_capacity(256);

    // Prologue: save rbx, r12, r13
    c.push(0x53); // push rbx
    c.extend_from_slice(&[0x41, 0x54]); // push r12
    c.extend_from_slice(&[0x41, 0x55]); // push r13

    // xor eax, eax (acc = 0)
    c.extend_from_slice(&[0x31, 0xC0]);

    // test rdi, rdi; jz .done
    c.extend_from_slice(&[0x48, 0x85, 0xFF]);
    c.extend_from_slice(&[0x0F, 0x84, 0, 0, 0, 0]);
    let jz_done_patch = c.len() - 4;

    // LICM: hoist up to 4 predicate column pointers into r10, r11, r12, rbx
    // rcx = *const *const u8 (col_ptrs)
    let hoisted = preds.len().min(4);
    for k in 0..hoisted {
        let disp = (k * 8) as u8;
        match k {
            0 => c.extend_from_slice(&[0x4C, 0x8B, 0x11]), // mov r10, [rcx]
            1 => c.extend_from_slice(&[0x4C, 0x8B, 0x59, disp]), // mov r11, [rcx + 8]
            2 => c.extend_from_slice(&[0x4C, 0x8B, 0x61, disp]), // mov r12, [rcx + 16]
            3 => c.extend_from_slice(&[0x48, 0x8B, 0x59, disp]), // mov rbx, [rcx + 24]
            _ => unreachable!(),
        }
    }

    // xor r8d, r8d (i = 0)
    c.extend_from_slice(&[0x45, 0x31, 0xC0]);

    // .loop:
    let loop_start = c.len();
    let mut skip_patches: Vec<usize> = Vec::with_capacity(preds.len() + 1);

    // cmp byte ptr [rsi + r8], 0; je .skip
    c.extend_from_slice(&[0x42, 0x80, 0x3C, 0x06, 0x00]);
    c.extend_from_slice(&[0x0F, 0x84, 0, 0, 0, 0]);
    skip_patches.push(c.len() - 4);

    // Emit each predicate fused in-loop
    for (k, pred) in preds.iter().enumerate() {
        // Base register selection:
        // k=0 -> r10 (base=2, hi=1)
        // k=1 -> r11 (base=3, hi=1)
        // k=2 -> r12 (base=4, hi=1)
        // k=3 -> rbx (base=3, hi=0)
        // k>=4 -> load [rcx + k*8] into r13 (base=5, hi=1, mod=01 disp8=0)
        let (base_lo, base_hi, need_disp0) = match k {
            0 => (2u8, 1u8, false),
            1 => (3u8, 1u8, false),
            2 => (4u8, 1u8, false),
            3 => (3u8, 0u8, false),
            _ => {
                // mov r13, [rcx + k*8]
                let off = (k * 8) as i32;
                c.extend_from_slice(&[0x4C, 0x8B, 0xA9]);
                c.extend_from_slice(&off.to_le_bytes());
                (5u8, 1u8, true)
            }
        };

        let mod_bits = if need_disp0 { 0x40u8 } else { 0x00u8 };
        let modrm = mod_bits | (1 << 3) | 4; // reg=1 (r9), rm=4 (SIB)

        match pred.kind {
            ColKind::Bool8 => {
                // movzx r9d, byte ptr [base + r8*1]
                let rex = 0x40 | 0x04 | 0x02 | base_hi; // R=1, X=1, B=base_hi
                let sib = (0 << 6) | (0 << 3) | base_lo;
                c.extend_from_slice(&[rex, 0x0F, 0xB6, modrm, sib]);
                if need_disp0 {
                    c.push(0);
                }
            }
            ColKind::Atom32 => {
                // mov r9d, dword ptr [base + r8*4]
                let rex = 0x40 | 0x04 | 0x02 | base_hi;
                let sib = (2 << 6) | (0 << 3) | base_lo;
                c.extend_from_slice(&[rex, 0x8B, modrm, sib]);
                if need_disp0 {
                    c.push(0);
                }
            }
            ColKind::Int64 => {
                // mov r9, qword ptr [base + r8*8]
                let rex = 0x48 | 0x04 | 0x02 | base_hi; // W=1, R=1, X=1, B=base_hi
                let sib = (3 << 6) | (0 << 3) | base_lo;
                c.extend_from_slice(&[rex, 0x8B, modrm, sib]);
                if need_disp0 {
                    c.push(0);
                }
            }
        }

        // Compare r9 against baked immediate `pred.want`
        if pred.want >= i32::MIN as i64 && pred.want <= i32::MAX as i64 {
            // cmp r9, imm32 (sign-extended)
            c.extend_from_slice(&[0x49, 0x81, 0xF9]);
            c.extend_from_slice(&(pred.want as i32).to_le_bytes());
        } else {
            // mov r13, imm64; cmp r9, r13
            c.extend_from_slice(&[0x49, 0xBD]);
            c.extend_from_slice(&pred.want.to_le_bytes());
            c.extend_from_slice(&[0x4D, 0x39, 0xE9]);
        }

        // Branch to .skip if predicate FAILS (inverted jump)
        let jcc = match pred.op {
            PredOp::Eq => 0x85u8, // jne
            PredOp::Ne => 0x84u8, // je
            PredOp::Gt => 0x8Eu8, // jle
            PredOp::Ge => 0x8Cu8, // jl
            PredOp::Lt => 0x8Du8, // jge
            PredOp::Le => 0x8Fu8, // jg
        };
        c.extend_from_slice(&[0x0F, jcc, 0, 0, 0, 0]);
        skip_patches.push(c.len() - 4);
    }

    // All predicates matched: accumulate!
    if is_sum {
        // add rax, qword ptr [rdx + r8*8]
        c.extend_from_slice(&[0x4A, 0x03, 0x04, 0xC2]);
    } else {
        // inc rax
        c.extend_from_slice(&[0x48, 0xFF, 0xC0]);
    }

    // .skip:
    let skip_pos = c.len();
    for patch in skip_patches {
        let rel = (skip_pos as isize - (patch as isize + 4)) as i32;
        c[patch..patch + 4].copy_from_slice(&rel.to_le_bytes());
    }

    // inc r8; cmp r8, rdi; jb .loop
    c.extend_from_slice(&[0x49, 0xFF, 0xC0]);
    c.extend_from_slice(&[0x49, 0x39, 0xF8]);
    let jb_rel = (loop_start as isize - (c.len() as isize + 6)) as i32;
    c.extend_from_slice(&[0x0F, 0x82]);
    c.extend_from_slice(&jb_rel.to_le_bytes());

    // .done:
    let done_pos = c.len();
    let done_rel = (done_pos as isize - (jz_done_patch as isize + 4)) as i32;
    c[jz_done_patch..jz_done_patch + 4].copy_from_slice(&done_rel.to_le_bytes());

    // Epilogue: restore r13, r12, rbx; ret
    c.extend_from_slice(&[0x41, 0x5D]); // pop r13
    c.extend_from_slice(&[0x41, 0x5C]); // pop r12
    c.push(0x5B); // pop rbx
    c.push(0xC3); // ret

    ExecBuffer::from_code(&c)
}

fn eval_fallback(store: &ColumnarStore, sum_col: Option<AtomId>, preds: &[CompiledPred]) -> i64 {
    let sum_slice = sum_col.and_then(|sc| match store.cols.get(&sc) {
        Some(ColVec::Int64(xs)) => Some(xs.as_slice()),
        _ => None,
    });
    if sum_col.is_some() && sum_slice.is_none() {
        return 0;
    }
    let mut acc = 0i64;
    'row: for i in 0..store.len {
        if store.alive[i] == 0 {
            continue;
        }
        for p in preds {
            let val = match store.cols.get(&p.col) {
                Some(ColVec::Int64(xs)) => xs[i],
                Some(ColVec::Atom32(xs)) => xs[i] as i64,
                Some(ColVec::Bool8(xs)) => xs[i] as i64,
                None => continue 'row,
            };
            let ok = match p.op {
                PredOp::Eq => val == p.want,
                PredOp::Ne => val != p.want,
                PredOp::Gt => val > p.want,
                PredOp::Ge => val >= p.want,
                PredOp::Lt => val < p.want,
                PredOp::Le => val <= p.want,
            };
            if !ok {
                continue 'row;
            }
        }
        if let Some(xs) = sum_slice {
            acc = acc.wrapping_add(xs[i]);
        } else {
            acc += 1;
        }
    }
    acc
}

pub fn compile_query(
    store_id: u64,
    sum_col: Option<AtomId>,
    raw_preds: &[(AtomId, PredOp, Value)],
) -> Result<CompiledColQuery, String> {
    let store_arc = get_store(store_id).ok_or("ec.col/compile-query: unknown store id")?;
    let store = store_arc.lock().unwrap();
    if let Some(sc) = sum_col {
        match store.cols.get(&sc) {
            Some(ColVec::Int64(_)) => {}
            _ => return Err("ec.col/compile-query: sum column must exist and be Int64".into()),
        }
    }
    let mut preds = Vec::with_capacity(raw_preds.len());
    for (col, op, val) in raw_preds {
        let (kind, want) = match store.cols.get(col) {
            Some(ColVec::Int64(_)) => (ColKind::Int64, val.as_int().unwrap_or(0)),
            Some(ColVec::Atom32(_)) => (
                ColKind::Atom32,
                val.as_atom().map(|a| a.0 as i64).unwrap_or(u32::MAX as i64),
            ),
            Some(ColVec::Bool8(_)) => (ColKind::Bool8, if val.is_truthy() { 1 } else { 0 }),
            None => return Err("ec.col/compile-query: unknown predicate column".into()),
        };
        preds.push(CompiledPred {
            col: *col,
            kind,
            op: *op,
            want,
        });
    }

    #[cfg(target_arch = "x86_64")]
    let (exec, code_bytes) = {
        let buf = emit_x86_64_fused_kernel(sum_col.is_some(), &preds)?;
        let sz = buf.len();
        (Some(buf), sz)
    };
    #[cfg(not(target_arch = "x86_64"))]
    let code_bytes = 0usize;

    Ok(CompiledColQuery {
        store_id,
        sum_col,
        preds,
        code_bytes,
        #[cfg(target_arch = "x86_64")]
        exec,
    })
}

pub fn run_compiled_query(q: &CompiledColQuery) -> Result<i64, String> {
    let store_arc = get_store(q.store_id).ok_or("ec.col/run-compiled-query: unknown store id")?;
    let store = store_arc.lock().unwrap();

    #[cfg(target_arch = "x86_64")]
    if let Some(exec) = &q.exec {
        let sum_ptr = match q.sum_col {
            Some(sc) => match store.cols.get(&sc) {
                Some(ColVec::Int64(xs)) => xs.as_ptr(),
                _ => return Ok(0),
            },
            None => std::ptr::null(),
        };
        let mut col_ptrs: Vec<*const u8> = Vec::with_capacity(q.preds.len());
        for p in &q.preds {
            let ptr = match store.cols.get(&p.col) {
                Some(ColVec::Int64(xs)) => xs.as_ptr() as *const u8,
                Some(ColVec::Atom32(xs)) => xs.as_ptr() as *const u8,
                Some(ColVec::Bool8(xs)) => xs.as_ptr(),
                None => return Ok(0),
            };
            col_ptrs.push(ptr);
        }
        let func: QueryKernelFn = unsafe { std::mem::transmute(exec.as_ptr()) };
        return Ok(func(
            store.len as u64,
            store.alive.as_ptr(),
            sum_ptr,
            col_ptrs.as_ptr(),
        ));
    }

    Ok(eval_fallback(&store, q.sum_col, &q.preds))
}

static COMPILED_QUERIES: OnceLock<Mutex<Vec<Arc<CompiledColQuery>>>> = OnceLock::new();

pub fn register_query(q: CompiledColQuery) -> u64 {
    let reg = COMPILED_QUERIES.get_or_init(|| Mutex::new(Vec::new()));
    let mut g = reg.lock().unwrap();
    let id = g.len() as u64;
    g.push(Arc::new(q));
    id
}

pub fn get_query(id: u64) -> Option<Arc<CompiledColQuery>> {
    let reg = COMPILED_QUERIES.get_or_init(|| Mutex::new(Vec::new()));
    reg.lock().unwrap().get(id as usize).cloned()
}
