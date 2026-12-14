//! Frontier 3 & 3.5: DBSP-to-JIT Fused Columnar Query Compiler (`ec.col/compile-query`).
//!
//! Compiles declarative columnar queries (`[:where [[col op val] ...]]` + `:sum` / `:count`)
//! at runtime directly into a single fused native machine-code kernel via Copy-and-Patch
//! (`mem::ExecBuffer` strict W^X):
//!   - **x86_64 AVX2 4-Wide Branchless SIMD (Frontier 3.5):** When CPUID reports AVX2 and
//!     `preds.len() <= 4`, emits a 256-bit 4-lane branchless SIMD loop (`vmovdqu`, `vpcmpeqq`,
//!     `vpcmpgtq`, `vpand`, `vpaddq`, `vzeroupper`) + exact scalar tail loop for `len % 4`.
//!   - **x86_64 Scalar LICM Fallback:** Handles arbitrary predicate counts & non-AVX2 CPUs.
//!   - **ARM64 (AArch64) Parity:** Emits real A64 `LDR`/`CMP`/`B.cond`/`ADD`/`RET` words
//!     for Apple Silicon & Android targets (and exposes word inspection for cross-arch tests).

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
    pub avx2_enabled: bool,
    #[cfg(any(target_arch = "x86_64", target_arch = "aarch64"))]
    pub exec: Option<ExecBuffer>,
}

type QueryKernelFn = extern "C" fn(u64, *const u8, *const i64, *const *const u8) -> i64;

#[cfg(target_arch = "x86_64")]
fn emit_x86_64_fused_kernel(
    is_sum: bool,
    preds: &[CompiledPred],
) -> Result<(ExecBuffer, bool), String> {
    let use_avx2 = std::is_x86_feature_detected!("avx2") && preds.len() <= 4;
    let mut c: Vec<u8> = Vec::with_capacity(512);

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

    // ------------------------------------------------------------------------
    // Frontier 3.5: AVX2 4-Wide Branchless SIMD Main Loop (4 rows/iteration)
    // ------------------------------------------------------------------------
    if use_avx2 {
        // r13 = rdi & !3 (vectorized loop limit)
        c.extend_from_slice(&[0x49, 0x89, 0xFD]); // mov r13, rdi
        c.extend_from_slice(&[0x49, 0x83, 0xE5, 0xFC]); // and r13, -4

        // test r13, r13; jz .scalar_entry
        c.extend_from_slice(&[0x4D, 0x85, 0xED]);
        c.extend_from_slice(&[0x0F, 0x84, 0, 0, 0, 0]);
        let jz_scalar_patch = c.len() - 4;

        // ymm0 = 0 (4-lane i64 accumulator)
        c.extend_from_slice(&[0xC5, 0xFD, 0xEF, 0xC0]); // vpxor ymm0, ymm0, ymm0
        // ymm4 = all-ones (0xFFFF_FFFF_FFFF_FFFF in all 4 lanes)
        c.extend_from_slice(&[0xC4, 0xE2, 0x5D, 0x29, 0xE4]); // vpcmpeqq ymm4, ymm4, ymm4
        // ymm5 = 0 (constant zero for alive > 0 compare)
        c.extend_from_slice(&[0xC5, 0xD5, 0xEF, 0xED]); // vpxor ymm5, ymm5, ymm5

        // LICM: hoist all predicate broadcast constants into ymm6..ymm9 BEFORE the loop!
        for (k, pred) in preds.iter().enumerate() {
            let reg = 6u8 + k as u8; // ymm6, ymm7, ymm8, ymm9
            let lo = reg & 7;
            let hi = reg >> 3;
            let vex_r = 1u8 - hi;
            let vex_b = 1u8 - hi;
            c.extend_from_slice(&[0x49, 0xB9]); // mov r9, imm64
            c.extend_from_slice(&pred.want.to_le_bytes());
            // vmovq xmm(reg), r9 (r9 has B=0)
            let b1_movq = (vex_r << 7) | 0x40 | 0x01;
            c.extend_from_slice(&[0xC4, b1_movq, 0xF9, 0x6E, 0xC0 | (lo << 3) | 1]);
            // vpbroadcastq ymm(reg), xmm(reg)
            let b1_bcast = (vex_r << 7) | 0x40 | (vex_b << 5) | 0x02;
            c.extend_from_slice(&[0xC4, b1_bcast, 0x7D, 0x59, 0xC0 | (lo << 3) | lo]);
        }

        // .avx2_loop:
        let avx2_loop = c.len();

        // Load 4 alive bytes [rsi + r8] -> ymm1 (4 x i64 mask: -1 if alive != 0 else 0)
        c.extend_from_slice(&[0xC4, 0xA2, 0x79, 0x31, 0x0C, 0x06]); // vpmovzxbd xmm1, [rsi + r8]
        c.extend_from_slice(&[0xC4, 0xE2, 0x7D, 0x35, 0xC9]); // vpmovzxdq ymm1, xmm1
        c.extend_from_slice(&[0xC4, 0xE2, 0x75, 0x37, 0xCD]); // vpcmpgtq ymm1, ymm1, ymm5

        for (k, pred) in preds.iter().enumerate() {
            let (base_lo, base_hi) = match k {
                0 => (2u8, 1u8), // r10
                1 => (3u8, 1u8), // r11
                2 => (4u8, 1u8), // r12
                3 => (3u8, 0u8), // rbx
                _ => unreachable!(),
            };
            let vex_b = 1u8 - base_hi; // VEX.B is inverted!

            // Load 4 column values into ymm2 (4 x i64)
            match pred.kind {
                ColKind::Int64 => {
                    // vmovdqu ymm2, ymmword ptr [base + r8*8]
                    let b1 = 0x80 | (vex_b << 5) | 0x01; // R=1, X=0(r8), B=vex_b, m=0F
                    let sib = (3 << 6) | base_lo;
                    c.extend_from_slice(&[0xC4, b1, 0x7E, 0x6F, 0x14, sib]);
                }
                ColKind::Atom32 => {
                    // vpmovzxdq ymm2, xmmword ptr [base + r8*4]
                    let b1 = 0x80 | (vex_b << 5) | 0x02; // R=1, X=0(r8), B=vex_b, m=0F38
                    let sib = (2 << 6) | base_lo;
                    c.extend_from_slice(&[0xC4, b1, 0x7D, 0x35, 0x14, sib]);
                }
                ColKind::Bool8 => {
                    // vpmovzxbd xmm2, dword ptr [base + r8*1]; vpmovzxdq ymm2, xmm2
                    let b1 = 0x80 | (vex_b << 5) | 0x02;
                    let sib = (0 << 6) | base_lo;
                    c.extend_from_slice(&[0xC4, b1, 0x79, 0x31, 0x14, sib]);
                    c.extend_from_slice(&[0xC4, 0xE2, 0x7D, 0x35, 0xD2]);
                }
            }

            // Compare ymm2 vs pre-hoisted constant ymm(6+k) -> ymm2 mask (ZERO in-loop broadcast!)
            let creg = 6u8 + k as u8;
            let clo = creg & 7;
            let chi = creg >> 3;
            let cb = 1u8 - chi;
            let b1_rm = 0xC0 | (cb << 5) | 0x02; // R=1, X=1, B=cb, m=0F38
            let vvvv_c = (!creg) & 0x0F;
            let b2_c = (vvvv_c << 3) | 0x05; // W=0, vvvv=~creg, L=1, pp=01
            match pred.op {
                PredOp::Eq => {
                    c.extend_from_slice(&[0xC4, b1_rm, 0x6D, 0x29, 0xD0 | clo]); // vpcmpeqq ymm2, ymm2, ymm(creg)
                }
                PredOp::Ne => {
                    c.extend_from_slice(&[0xC4, b1_rm, 0x6D, 0x29, 0xD0 | clo]);
                    c.extend_from_slice(&[0xC5, 0xED, 0xEF, 0xD4]); // vpxor ymm2, ymm2, ymm4
                }
                PredOp::Gt => {
                    c.extend_from_slice(&[0xC4, b1_rm, 0x6D, 0x37, 0xD0 | clo]); // vpcmpgtq ymm2, ymm2, ymm(creg)
                }
                PredOp::Le => {
                    c.extend_from_slice(&[0xC4, b1_rm, 0x6D, 0x37, 0xD0 | clo]);
                    c.extend_from_slice(&[0xC5, 0xED, 0xEF, 0xD4]);
                }
                PredOp::Lt => {
                    c.extend_from_slice(&[0xC4, 0xE2, b2_c, 0x37, 0xD2]); // vpcmpgtq ymm2, ymm(creg), ymm2
                }
                PredOp::Ge => {
                    c.extend_from_slice(&[0xC4, 0xE2, b2_c, 0x37, 0xD2]);
                    c.extend_from_slice(&[0xC5, 0xED, 0xEF, 0xD4]);
                }
            }

            // ymm1 &= ymm2
            c.extend_from_slice(&[0xC5, 0xF5, 0xDB, 0xCA]); // vpand ymm1, ymm1, ymm2
        }

        // Branchless 4-lane accumulate into ymm0
        if is_sum {
            // vmovdqu ymm2, ymmword ptr [rdx + r8*8]
            c.extend_from_slice(&[0xC4, 0xA1, 0x7E, 0x6F, 0x14, 0xC2]);
            // vpand ymm2, ymm2, ymm1
            c.extend_from_slice(&[0xC5, 0xED, 0xDB, 0xD1]);
            // vpaddq ymm0, ymm0, ymm2
            c.extend_from_slice(&[0xC5, 0xFD, 0xD4, 0xC2]);
        } else {
            // vpsubq ymm0, ymm0, ymm1 (subtract -1 -> add +1 per matching lane)
            c.extend_from_slice(&[0xC5, 0xFD, 0xFB, 0xC1]);
        }

        // add r8, 4; cmp r8, r13; jb .avx2_loop
        c.extend_from_slice(&[0x49, 0x83, 0xC0, 0x04]);
        c.extend_from_slice(&[0x4D, 0x39, 0xE8]); // cmp r8, r13
        let jb_avx_rel = (avx2_loop as isize - (c.len() as isize + 6)) as i32;
        c.extend_from_slice(&[0x0F, 0x82]);
        c.extend_from_slice(&jb_avx_rel.to_le_bytes());

        // Horizontal sum of ymm0 (4 x i64) -> rax
        c.extend_from_slice(&[0xC4, 0xE3, 0x7D, 0x39, 0xC2, 0x01]); // vextracti128 xmm2, ymm0, 1
        c.extend_from_slice(&[0xC5, 0xF9, 0xD4, 0xC2]); // vpaddq xmm0, xmm0, xmm2
        c.extend_from_slice(&[0xC5, 0xE9, 0x73, 0xD8, 0x08]); // vpsrldq xmm2, xmm0, 8
        c.extend_from_slice(&[0xC5, 0xF9, 0xD4, 0xC2]); // vpaddq xmm0, xmm0, xmm2
        c.extend_from_slice(&[0xC4, 0xE1, 0xF9, 0x7E, 0xC0]); // vmovq rax, xmm0
        c.extend_from_slice(&[0xC5, 0xF8, 0x77]); // vzeroupper

        // .scalar_entry:
        let scalar_entry = c.len();
        let sc_rel = (scalar_entry as isize - (jz_scalar_patch as isize + 4)) as i32;
        c[jz_scalar_patch..jz_scalar_patch + 4].copy_from_slice(&sc_rel.to_le_bytes());
    }

    // Check if r8 >= rdi (skip scalar tail when len % 4 == 0)
    c.extend_from_slice(&[0x49, 0x39, 0xF8]); // cmp r8, rdi
    c.extend_from_slice(&[0x0F, 0x83, 0, 0, 0, 0]); // jae .done
    let jae_done_patch = c.len() - 4;

    // ------------------------------------------------------------------------
    // Scalar LICM Loop (tail for len % 4, or full loop if !use_avx2)
    // ------------------------------------------------------------------------
    let loop_start = c.len();
    let mut skip_patches: Vec<usize> = Vec::with_capacity(preds.len() + 1);

    // cmp byte ptr [rsi + r8], 0; je .skip
    c.extend_from_slice(&[0x42, 0x80, 0x3C, 0x06, 0x00]);
    c.extend_from_slice(&[0x0F, 0x84, 0, 0, 0, 0]);
    skip_patches.push(c.len() - 4);

    for (k, pred) in preds.iter().enumerate() {
        let (base_lo, base_hi, need_disp0) = match k {
            0 => (2u8, 1u8, false),
            1 => (3u8, 1u8, false),
            2 => (4u8, 1u8, false),
            3 => (3u8, 0u8, false),
            _ => {
                let off = (k * 8) as i32;
                c.extend_from_slice(&[0x4C, 0x8B, 0xA9]);
                c.extend_from_slice(&off.to_le_bytes());
                (5u8, 1u8, true)
            }
        };

        let mod_bits = if need_disp0 { 0x40u8 } else { 0x00u8 };
        let modrm = mod_bits | (1 << 3) | 4;

        match pred.kind {
            ColKind::Bool8 => {
                let rex = 0x40 | 0x04 | 0x02 | base_hi;
                let sib = (0 << 6) | (0 << 3) | base_lo;
                c.extend_from_slice(&[rex, 0x0F, 0xB6, modrm, sib]);
                if need_disp0 {
                    c.push(0);
                }
            }
            ColKind::Atom32 => {
                let rex = 0x40 | 0x04 | 0x02 | base_hi;
                let sib = (2 << 6) | (0 << 3) | base_lo;
                c.extend_from_slice(&[rex, 0x8B, modrm, sib]);
                if need_disp0 {
                    c.push(0);
                }
            }
            ColKind::Int64 => {
                let rex = 0x48 | 0x04 | 0x02 | base_hi;
                let sib = (3 << 6) | (0 << 3) | base_lo;
                c.extend_from_slice(&[rex, 0x8B, modrm, sib]);
                if need_disp0 {
                    c.push(0);
                }
            }
        }

        if pred.want >= i32::MIN as i64 && pred.want <= i32::MAX as i64 {
            c.extend_from_slice(&[0x49, 0x81, 0xF9]);
            c.extend_from_slice(&(pred.want as i32).to_le_bytes());
        } else {
            c.extend_from_slice(&[0x49, 0xBD]);
            c.extend_from_slice(&pred.want.to_le_bytes());
            c.extend_from_slice(&[0x4D, 0x39, 0xE9]);
        }

        let jcc = match pred.op {
            PredOp::Eq => 0x85u8,
            PredOp::Ne => 0x84u8,
            PredOp::Gt => 0x8Eu8,
            PredOp::Ge => 0x8Cu8,
            PredOp::Lt => 0x8Du8,
            PredOp::Le => 0x8Fu8,
        };
        c.extend_from_slice(&[0x0F, jcc, 0, 0, 0, 0]);
        skip_patches.push(c.len() - 4);
    }

    if is_sum {
        c.extend_from_slice(&[0x4A, 0x03, 0x04, 0xC2]); // add rax, [rdx + r8*8]
    } else {
        c.extend_from_slice(&[0x48, 0xFF, 0xC0]); // inc rax
    }

    let skip_pos = c.len();
    for patch in skip_patches {
        let rel = (skip_pos as isize - (patch as isize + 4)) as i32;
        c[patch..patch + 4].copy_from_slice(&rel.to_le_bytes());
    }

    c.extend_from_slice(&[0x49, 0xFF, 0xC0]); // inc r8
    c.extend_from_slice(&[0x49, 0x39, 0xF8]); // cmp r8, rdi
    let jb_rel = (loop_start as isize - (c.len() as isize + 6)) as i32;
    c.extend_from_slice(&[0x0F, 0x82]);
    c.extend_from_slice(&jb_rel.to_le_bytes());

    let done_pos = c.len();
    for patch in [jz_done_patch, jae_done_patch] {
        let rel = (done_pos as isize - (patch as isize + 4)) as i32;
        c[patch..patch + 4].copy_from_slice(&rel.to_le_bytes());
    }

    c.extend_from_slice(&[0x41, 0x5D]); // pop r13
    c.extend_from_slice(&[0x41, 0x5C]); // pop r12
    c.push(0x5B); // pop rbx
    c.push(0xC3); // ret

    Ok((ExecBuffer::from_code(&c)?, use_avx2))
}

// ============================================================================
// ARM64 (AArch64) Parity Emitter — Real A64 Machine-Code Words
// ============================================================================
// AAPCS64 ABI:
//   x0 = len, x1 = alive_ptr, x2 = sum_ptr, x3 = col_ptrs
//   x9 = acc (moved to x0 before RET), x10 = i (0..len), x11 = scratch loaded val,
//   x12 = scratch imm64, x13..x16 = hoisted predicate base pointers (LICM).

#[inline]
fn a64_movz(rd: u32, imm16: u16, hw: u32) -> u32 {
    0xD280_0000 | (hw << 21) | ((imm16 as u32) << 5) | (rd & 31)
}

#[inline]
fn a64_movk(rd: u32, imm16: u16, hw: u32) -> u32 {
    0xF280_0000 | (hw << 21) | ((imm16 as u32) << 5) | (rd & 31)
}

fn emit_a64_imm64(w: &mut Vec<u32>, rd: u32, val: u64) {
    w.push(a64_movz(rd, (val & 0xFFFF) as u16, 0));
    if (val >> 16) != 0 {
        w.push(a64_movk(rd, ((val >> 16) & 0xFFFF) as u16, 1));
    }
    if (val >> 32) != 0 {
        w.push(a64_movk(rd, ((val >> 32) & 0xFFFF) as u16, 2));
    }
    if (val >> 48) != 0 {
        w.push(a64_movk(rd, ((val >> 48) & 0xFFFF) as u16, 3));
    }
}

/// Emit real AArch64 (ARM64) fused columnar query machine-code words.
/// Executable directly on Apple Silicon / Android ARM64 via `ExecBuffer`.
pub fn emit_arm64_fused_kernel_words(is_sum: bool, preds: &[CompiledPred]) -> Vec<u32> {
    let mut w: Vec<u32> = Vec::with_capacity(64);

    // mov x9, #0 (acc = 0); mov x10, #0 (i = 0)
    w.push(a64_movz(9, 0, 0));
    w.push(a64_movz(10, 0, 0));

    // cbz x0, .done (placeholder)
    let cbz_done_idx = w.len();
    w.push(0xB400_0000); // CBZ X0, #0

    // Hoist up to 4 predicate column base pointers into x13..x16
    for k in 0..preds.len().min(4) {
        let dst = 13 + k as u32;
        // LDR Xdst, [X3, #(k*8)] -> imm12 = k (scaled by 8)
        w.push(0xF940_0000 | ((k as u32) << 10) | (3 << 5) | dst);
    }

    let loop_idx = w.len();
    let mut skip_patches: Vec<(usize, u32)> = Vec::new(); // (idx, cond_code)

    // LDRB W11, [X1, X10]  (alive[i]) -> 0x386A_682B
    w.push(0x3860_6800 | (10 << 16) | (1 << 5) | 11);
    // CBZ X11, .skip
    skip_patches.push((w.len(), 0xFFFF)); // sentinel for CBZ X11
    w.push(0xB400_000B);

    for (k, pred) in preds.iter().enumerate() {
        let base_reg = if k < 4 {
            13 + k as u32
        } else {
            // LDR X17, [X3, #(k*8)]
            w.push(0xF940_0000 | ((k as u32) << 10) | (3 << 5) | 17);
            17
        };

        match pred.kind {
            ColKind::Bool8 => {
                // LDRB W11, [Xbase, X10]
                w.push(0x3860_6800 | (10 << 16) | (base_reg << 5) | 11);
            }
            ColKind::Atom32 => {
                // LDR W11, [Xbase, X10, LSL #2]
                w.push(0xB860_7800 | (10 << 16) | (base_reg << 5) | 11);
            }
            ColKind::Int64 => {
                // LDR X11, [Xbase, X10, LSL #3]
                w.push(0xF860_7800 | (10 << 16) | (base_reg << 5) | 11);
            }
        }

        // Load baked constant into X12 and CMP X11, X12
        emit_a64_imm64(&mut w, 12, pred.want as u64);
        // SUBS XZR, X11, X12
        w.push(0xEB0C_017F);

        // Inverted condition code for B.cond .skip
        let cond = match pred.op {
            PredOp::Eq => 0x1u32, // NE
            PredOp::Ne => 0x0u32, // EQ
            PredOp::Gt => 0xDu32, // LE
            PredOp::Ge => 0xBu32, // LT
            PredOp::Lt => 0xAu32, // GE
            PredOp::Le => 0xCu32, // GT
        };
        skip_patches.push((w.len(), cond));
        w.push(0x5400_0000 | cond);
    }

    // Accumulate
    if is_sum {
        // LDR X11, [X2, X10, LSL #3]
        w.push(0xF860_7800 | (10 << 16) | (2 << 5) | 11);
        // ADD X9, X9, X11
        w.push(0x8B0B_0129);
    } else {
        // ADD X9, X9, #1
        w.push(0x9100_0529);
    }

    // .skip:
    let skip_idx = w.len();
    for (idx, cond) in skip_patches {
        let imm19 = ((skip_idx as i32 - idx as i32) as u32) & 0x7FFFF;
        if cond == 0xFFFF {
            w[idx] = 0xB400_000B | (imm19 << 5); // CBZ X11, .skip
        } else {
            w[idx] = 0x5400_0000 | (imm19 << 5) | cond; // B.cond .skip
        }
    }

    // ADD X10, X10, #1; CMP X10, X0 (SUBS XZR, X10, X0); B.LO .loop
    w.push(0x9100_054A);
    w.push(0xEB00_015F);
    let back_imm19 = ((loop_idx as i32 - w.len() as i32) as u32) & 0x7FFFF;
    w.push(0x5400_0003 | (back_imm19 << 5)); // B.LO (cond=3)

    // .done:
    let done_idx = w.len();
    let done_imm19 = ((done_idx as i32 - cbz_done_idx as i32) as u32) & 0x7FFFF;
    w[cbz_done_idx] = 0xB400_0000 | (done_imm19 << 5);

    // MOV X0, X9 (ORR X0, XZR, X9); RET
    w.push(0xAA09_03E0);
    w.push(0xD65F_03C0);
    w
}

#[cfg(target_arch = "aarch64")]
fn emit_arm64_fused_kernel(is_sum: bool, preds: &[CompiledPred]) -> Result<ExecBuffer, String> {
    let words = emit_arm64_fused_kernel_words(is_sum, preds);
    let mut bytes = Vec::with_capacity(words.len() * 4);
    for word in words {
        bytes.extend_from_slice(&word.to_le_bytes());
    }
    ExecBuffer::from_code(&bytes)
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
    let (exec, code_bytes, avx2_enabled) = {
        let (buf, avx2) = emit_x86_64_fused_kernel(sum_col.is_some(), &preds)?;
        let sz = buf.len();
        (Some(buf), sz, avx2)
    };
    #[cfg(target_arch = "aarch64")]
    let (exec, code_bytes, avx2_enabled) = {
        let buf = emit_arm64_fused_kernel(sum_col.is_some(), &preds)?;
        let sz = buf.len();
        (Some(buf), sz, false)
    };
    #[cfg(not(any(target_arch = "x86_64", target_arch = "aarch64")))]
    let (code_bytes, avx2_enabled) = (0usize, false);

    Ok(CompiledColQuery {
        store_id,
        sum_col,
        preds,
        code_bytes,
        avx2_enabled,
        #[cfg(any(target_arch = "x86_64", target_arch = "aarch64"))]
        exec,
    })
}

pub fn run_compiled_query(q: &CompiledColQuery) -> Result<i64, String> {
    let store_arc = get_store(q.store_id).ok_or("ec.col/run-compiled-query: unknown store id")?;
    let store = store_arc.lock().unwrap();

    #[cfg(any(target_arch = "x86_64", target_arch = "aarch64"))]
    if let Some(exec) = &q.exec {
        let sum_ptr = match q.sum_col {
            Some(sc) => match store.cols.get(&sc) {
                Some(ColVec::Int64(xs)) => xs.as_ptr(),
                _ => return Ok(0),
            },
            None => std::ptr::null(),
        };
        let mut col_ptrs: Vec<(usize, usize)> = Vec::with_capacity(q.preds.len()); // (base_addr, elem_stride)
        for p in &q.preds {
            let (addr, stride) = match store.cols.get(&p.col) {
                Some(ColVec::Int64(xs)) => (xs.as_ptr() as usize, 8usize),
                Some(ColVec::Atom32(xs)) => (xs.as_ptr() as usize, 4usize),
                Some(ColVec::Bool8(xs)) => (xs.as_ptr() as usize, 1usize),
                None => return Ok(0),
            };
            col_ptrs.push((addr, stride));
        }
        let func_addr = exec.as_ptr() as usize;
        let total_len = store.len;
        let alive_addr = store.alive.as_ptr() as usize;
        let sum_addr = sum_ptr as usize;

        // Multi-threaded AVX2 parallel partition for large tables (>= 131,072 rows)
        let n_threads = if total_len >= 131_072 {
            std::thread::available_parallelism()
                .map(|n| n.get().min(8))
                .unwrap_or(1)
        } else {
            1
        };

        if n_threads <= 1 {
            let raw_ptrs: Vec<*const u8> = col_ptrs.iter().map(|(a, _)| *a as *const u8).collect();
            let func: QueryKernelFn = unsafe { std::mem::transmute(func_addr) };
            return Ok(func(
                total_len as u64,
                alive_addr as *const u8,
                sum_addr as *const i64,
                raw_ptrs.as_ptr(),
            ));
        }

        // Align chunk sizes to 4-row AVX2 boundaries
        let chunk = (((total_len + n_threads - 1) / n_threads) + 3) & !3;
        let col_ptrs_ref = &col_ptrs;
        let total: i64 = std::thread::scope(|s| {
            let mut handles = Vec::with_capacity(n_threads);
            let mut start = 0usize;
            while start < total_len {
                let end = (start + chunk).min(total_len);
                let clen = (end - start) as u64;
                let st = start;
                handles.push(s.spawn(move || {
                    let mut local_ptrs: Vec<*const u8> = Vec::with_capacity(col_ptrs_ref.len());
                    for &(base, stride) in col_ptrs_ref {
                        local_ptrs.push((base + st * stride) as *const u8);
                    }
                    let c_alive = (alive_addr + st) as *const u8;
                    let c_sum = if sum_addr == 0 {
                        std::ptr::null()
                    } else {
                        (sum_addr + st * 8) as *const i64
                    };
                    let func: QueryKernelFn = unsafe { std::mem::transmute(func_addr) };
                    func(clen, c_alive, c_sum, local_ptrs.as_ptr())
                }));
                start = end;
            }
            let mut acc = 0i64;
            for h in handles {
                acc = acc.wrapping_add(h.join().unwrap_or(0));
            }
            acc
        });
        return Ok(total);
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
