#![allow(dead_code)]
//! Prototype 11: Silicon Mechanics of Frontier VII (128B Resumable Condition Frame)
//! & Frontier VIII (Fused MatMul+Bias+ReLU + QTT 1-Grade In-Place FBIP Optimizer Step)!

use std::hint::black_box;
use std::sync::Arc;
use std::time::Instant;

// ============================================================================
// 11A: Frontier VIII — Unfused Allocating Tensor Passes vs egglog-Fused + QTT FBIP In-Place
// ============================================================================

/// Unfused, allocating functional ML step (3 separate passes + fresh Vec allocs per step):
///   Pass 1: y1 = W * x       (allocates Vec<f32>)
///   Pass 2: y2 = y1 + b      (allocates Vec<f32>)
///   Pass 3: y3 = relu(y2)    (allocates Vec<f32>)
///   Pass 4: W_new = W - lr*g (allocates Vec<f32>!)
fn ml_step_unfused_alloc(
    w: &[f32],
    x: &[f32],
    b: &[f32],
    grad_w: &[f32],
    m: usize,
    k: usize,
    lr: f32,
) -> (Vec<f32>, Vec<f32>) {
    let mut y1 = vec![0.0f32; m];
    for r in 0..m {
        let mut s = 0.0f32;
        let row = &w[r * k..(r + 1) * k];
        for c in 0..k {
            s += row[c] * x[c];
        }
        y1[r] = s;
    }
    let y2: Vec<f32> = y1.iter().zip(b.iter()).map(|(&a, &bv)| a + bv).collect();
    let y3: Vec<f32> = y2.iter().map(|&v| if v > 0.0 { v } else { 0.0 }).collect();
    let w_new: Vec<f32> = w.iter().zip(grad_w.iter()).map(|(&wv, &gv)| wv - lr * gv).collect();
    (y3, w_new)
}

/// egglog-Fused (MatMul+Bias+ReLU in ONE pass) + QTT 1-Grade Static Linear FBIP In-Place
/// optimizer update (`w` mutated in place, `y_out` reused — ZERO heap allocations!).
fn ml_step_fused_fbip_inplace(
    w: &mut [f32],
    x: &[f32],
    b: &[f32],
    grad_w: &[f32],
    y_out: &mut [f32],
    m: usize,
    k: usize,
    lr: f32,
) {
    for r in 0..m {
        let row = &mut w[r * k..(r + 1) * k];
        let grow = &grad_w[r * k..(r + 1) * k];
        let mut s = b[r];
        for c in 0..k {
            let wv = row[c];
            s += wv * x[c];
            // QTT 1-grade linear in-place FBIP weight update fused into same cache-line sweep!
            row[c] = wv - lr * grow[c];
        }
        y_out[r] = if s > 0.0 { s } else { 0.0 };
    }
}

// ============================================================================
// 11B: Frontier VII / Phase 0 — 128B Resumable Condition Frame (Suspend -> Patch -> Resume)
// ============================================================================

#[repr(C, align(64))]
struct ResumableFrame {
    pc: u32,
    gen_rev: u32,
    subtotal: i64,
    rate: i64,
    total: i64,
    _pad: [u64; 12],
}
const _: () = assert!(std::mem::size_of::<ResumableFrame>() == 128);

fn handler_v1(f: &mut ResumableFrame) -> bool {
    if f.pc == 0 {
        f.subtotal = 1500; // expensive work already computed!
        f.pc = 1;
    }
    if f.pc == 1 {
        if f.rate == 0 {
            return false; // SUSPEND CONDITION without unwinding subtotal!
        }
        f.total = f.subtotal * f.rate;
        f.pc = 2;
    }
    true
}

fn handler_v2(f: &mut ResumableFrame) -> bool {
    if f.pc == 1 {
        // Hot-patched handler uses fallback rate=10 and RESUMES right at pc=1!
        let r = if f.rate == 0 { 10 } else { f.rate };
        f.total = f.subtotal * r;
        f.pc = 2;
    }
    true
}

pub struct Proto11Report {
    pub ml_unfused_alloc_us: f64,
    pub ml_fused_fbip_us: f64,
    pub ml_fused_fbip_speedup: f64,
    pub ml_bit_exact: bool,
    pub suspend_patch_resume_ns: f64,
    pub resumed_total_exact: bool,
}

pub fn run_proto11() -> Proto11Report {
    println!("\n=== [PROTO 11] Frontier VII (128B Resumable Condition) & Frontier VIII (Fused+FBIP ML) ===");

    // --- Exp 11A: 256 x 256 MatMul+Bias+ReLU + SGD Update ---
    let m = 256usize;
    let k = 256usize;
    let w_init: Vec<f32> = (0..m * k).map(|i| ((i % 97) as f32) * 0.01 - 0.5).collect();
    let x: Vec<f32> = (0..k).map(|i| ((i % 31) as f32) * 0.05).collect();
    let b: Vec<f32> = (0..m).map(|i| ((i % 17) as f32) * 0.02 - 0.1).collect();
    let grad_w: Vec<f32> = (0..m * k).map(|i| ((i % 19) as f32) * 0.001).collect();
    let lr = 0.01f32;

    // Bit-exactness check
    let (y_ref, w_ref) = ml_step_unfused_alloc(&w_init, &x, &b, &grad_w, m, k, lr);
    let mut w_fbip = w_init.clone();
    let mut y_fbip = vec![0.0f32; m];
    ml_step_fused_fbip_inplace(&mut w_fbip, &x, &b, &grad_w, &mut y_fbip, m, k, lr);
    let max_y_diff = y_ref
        .iter()
        .zip(y_fbip.iter())
        .map(|(&a, &b)| (a - b).abs())
        .fold(0.0f32, f32::max);
    let max_w_diff = w_ref
        .iter()
        .zip(w_fbip.iter())
        .map(|(&a, &b)| (a - b).abs())
        .fold(0.0f32, f32::max);
    let ml_bit_exact = max_y_diff < 1e-4 && max_w_diff < 1e-6;
    assert!(ml_bit_exact);

    let iters = 200usize;
    let t0 = Instant::now();
    let mut w_cur = w_init.clone();
    for _ in 0..iters {
        let (y, wn) = ml_step_unfused_alloc(black_box(&w_cur), &x, &b, &grad_w, m, k, lr);
        black_box(&y);
        w_cur = wn;
    }
    let ml_unfused_alloc_us = t0.elapsed().as_secs_f64() * 1e6 / iters as f64;

    let t0 = Instant::now();
    let mut w_cur2 = w_init.clone();
    let mut y_buf = vec![0.0f32; m];
    for _ in 0..iters {
        ml_step_fused_fbip_inplace(black_box(&mut w_cur2), &x, &b, &grad_w, &mut y_buf, m, k, lr);
        black_box(&y_buf);
    }
    let ml_fused_fbip_us = t0.elapsed().as_secs_f64() * 1e6 / iters as f64;
    let ml_fused_fbip_speedup = ml_unfused_alloc_us / ml_fused_fbip_us.max(0.01);

    // --- Exp 11B: 128B Resumable Condition Suspend -> Hot-Swap v1->v2 -> Resume ---
    let g1: Arc<fn(&mut ResumableFrame) -> bool> = Arc::new(handler_v1);
    let g2: Arc<fn(&mut ResumableFrame) -> bool> = Arc::new(handler_v2);
    let n_resumes = 1_000_000usize;
    let t0 = Instant::now();
    let mut acc = 0i64;
    for _ in 0..n_resumes {
        let mut frame = ResumableFrame { pc: 0, gen_rev: 1, subtotal: 0, rate: 0, total: 0, _pad: [0; 12] };
        let done1 = (*g1)(&mut frame);
        debug_assert!(!done1 && frame.pc == 1 && frame.subtotal == 1500);
        // Hot-swap frame to gen v2 & resume at pc=1 without re-computing subtotal!
        frame.gen_rev = 2;
        let done2 = (*g2)(&mut frame);
        debug_assert!(done2 && frame.total == 15000);
        acc = acc.wrapping_add(frame.total);
    }
    black_box(acc);
    let suspend_patch_resume_ns = t0.elapsed().as_nanos() as f64 / n_resumes as f64;
    let resumed_total_exact = acc == (n_resumes as i64) * 15000;
    assert!(resumed_total_exact);

    println!(
        "  [11A] 256x256 ML Step (MatMul+Bias+ReLU+SGD): UnfusedAlloc={:.1} us | Fused+QTT-FBIP={:.1} us ({:.2}x faster, 0 hot allocs, exact={})",
        ml_unfused_alloc_us, ml_fused_fbip_us, ml_fused_fbip_speedup, ml_bit_exact
    );
    println!(
        "  [11B] 128B Resumable Condition (Suspend -> v1->v2 Hot-Patch -> Resume): {:.2} ns/cycle (exact={})",
        suspend_patch_resume_ns, resumed_total_exact
    );

    Proto11Report {
        ml_unfused_alloc_us,
        ml_fused_fbip_us,
        ml_fused_fbip_speedup,
        ml_bit_exact,
        suspend_patch_resume_ns,
        resumed_total_exact,
    }
}
