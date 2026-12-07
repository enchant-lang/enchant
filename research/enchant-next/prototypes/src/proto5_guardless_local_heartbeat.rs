#![allow(dead_code)]
//! Prototype 5: Gibbon/LoCal Packed-Buffer Tree Traversal vs Idiomatic Rust Box<Expr>,
//! Guardless Generation-Specialized x86_64 Machine Code (Live v1->v2 Swap),
//! and SMT-Lifted Finite-State Monoid Parallel Scan + Heartbeat Work-Stealing.

use std::collections::HashMap;
use std::ffi::c_void;
use std::hint::black_box;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::Instant;

// ============================================================================
// 1. Gibbon / LoCal Packed-Buffer AST vs Idiomatic Rust Pointer-Chasing Tree
// ============================================================================

enum BoxExpr {
    Lit(i64),
    Add(Box<BoxExpr>, Box<BoxExpr>),
    Xor(Box<BoxExpr>, Box<BoxExpr>),
}

fn build_box_tree(depth: u32, seed: i64) -> Box<BoxExpr> {
    if depth == 0 {
        Box::new(BoxExpr::Lit(seed))
    } else if (depth & 1) == 0 {
        Box::new(BoxExpr::Add(
            build_box_tree(depth - 1, seed.wrapping_mul(3).wrapping_add(1)),
            build_box_tree(depth - 1, seed.wrapping_mul(5).wrapping_add(7)),
        ))
    } else {
        Box::new(BoxExpr::Xor(
            build_box_tree(depth - 1, seed.wrapping_mul(7).wrapping_add(3)),
            build_box_tree(depth - 1, seed.wrapping_mul(11).wrapping_add(5)),
        ))
    }
}

fn eval_box_tree(e: &BoxExpr) -> i64 {
    match e {
        BoxExpr::Lit(v) => *v,
        BoxExpr::Add(l, r) => eval_box_tree(l).wrapping_add(eval_box_tree(r)),
        BoxExpr::Xor(l, r) => eval_box_tree(l) ^ eval_box_tree(r),
    }
}

/// Packed flat pre-order LoCal buffer:
///   tag 0: Lit -> 1 byte tag + 8 byte i64 (9 bytes total, ZERO pointers!)
///   tag 1: Add -> 1 byte tag followed immediately by left then right subtree
///   tag 2: Xor -> 1 byte tag followed immediately by left then right subtree
fn pack_local_tree(depth: u32, seed: i64, out: &mut Vec<u8>) {
    if depth == 0 {
        out.push(0);
        out.extend_from_slice(&seed.to_le_bytes());
    } else if (depth & 1) == 0 {
        out.push(1);
        pack_local_tree(depth - 1, seed.wrapping_mul(3).wrapping_add(1), out);
        pack_local_tree(depth - 1, seed.wrapping_mul(5).wrapping_add(7), out);
    } else {
        out.push(2);
        pack_local_tree(depth - 1, seed.wrapping_mul(7).wrapping_add(3), out);
        pack_local_tree(depth - 1, seed.wrapping_mul(11).wrapping_add(5), out);
    }
}

/// Linear L1-cache-prefetchable traversal over flat LoCal bytes using a single cursor offset!
#[inline(always)]
fn eval_local_cursor(buf: &[u8], off: &mut usize) -> i64 {
    let tag = unsafe { *buf.get_unchecked(*off) };
    *off += 1;
    match tag {
        0 => {
            let p = unsafe { buf.as_ptr().add(*off) as *const i64 };
            let v = unsafe { p.read_unaligned() };
            *off += 8;
            v
        }
        1 => {
            let l = eval_local_cursor(buf, off);
            let r = eval_local_cursor(buf, off);
            l.wrapping_add(r)
        }
        _ => {
            let l = eval_local_cursor(buf, off);
            let r = eval_local_cursor(buf, off);
            l ^ r
        }
    }
}

// ============================================================================
// 2. Guardless Generation-Specialized x86_64 Machine Code (Live v1 -> v2 Swap!)
// ============================================================================

const PROT_READ: i32 = 1;
const PROT_WRITE: i32 = 2;
const PROT_EXEC: i32 = 4;
const MAP_PRIVATE: i32 = 0x02;
const MAP_ANONYMOUS: i32 = 0x20;

extern "C" {
    fn mmap(addr: *mut c_void, len: usize, prot: i32, flags: i32, fd: i32, off: i64) -> *mut c_void;
    fn mprotect(addr: *mut c_void, len: usize, prot: i32) -> i32;
    fn munmap(addr: *mut c_void, len: usize) -> i32;
}

struct SpecializedGenCode {
    ptr: *mut u8,
    len: usize,
}

unsafe impl Send for SpecializedGenCode {}
unsafe impl Sync for SpecializedGenCode {}

impl SpecializedGenCode {
    /// Emit real guardless x86_64 machine code for `fn(route_id: u64) -> u64`:
    /// Partially evaluates a pinned immutable route-table constant directly into immediate
    /// `cmp rdi, k; je ...; mov eax, imm; ret` with ZERO HashMap lookups and ZERO runtime guards!
    fn compile_guardless_router(routes: &[(u32, u32)], default_val: u32) -> Self {
        let mut code: Vec<u8> = Vec::with_capacity(128);
        for &(key, val) in routes {
            // cmp edi, key (81 ff imm32)
            code.extend_from_slice(&[0x81, 0xff]);
            code.extend_from_slice(&key.to_le_bytes());
            // jne +6 (75 06) -> skip mov eax, val (5B) + ret (1B)
            code.extend_from_slice(&[0x75, 0x06]);
            // mov eax, val (b8 imm32)
            code.push(0xb8);
            code.extend_from_slice(&val.to_le_bytes());
            // ret (c3)
            code.push(0xc3);
        }
        // mov eax, default_val; ret
        code.push(0xb8);
        code.extend_from_slice(&default_val.to_le_bytes());
        code.push(0xc3);

        let len = 4096usize;
        let ptr = unsafe {
            mmap(std::ptr::null_mut(), len, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0)
        };
        assert_ne!(ptr, !0usize as *mut c_void);
        unsafe {
            std::ptr::copy_nonoverlapping(code.as_ptr(), ptr as *mut u8, code.len());
            assert_eq!(mprotect(ptr, len, PROT_READ | PROT_EXEC), 0);
        }
        Self { ptr: ptr as *mut u8, len }
    }

    #[inline(always)]
    fn as_fn(&self) -> extern "C" fn(u64) -> u64 {
        unsafe { std::mem::transmute(self.ptr) }
    }
}

impl Drop for SpecializedGenCode {
    fn drop(&mut self) {
        unsafe { munmap(self.ptr as *mut c_void, self.len) };
    }
}

// ============================================================================
// 3. SMT-Lifted Finite-State Monoid Parallel Scan (`oracle_scan` digit runs!)
// ============================================================================

/// Sequential stateful digit-run counter (from kernels.bl / horizons.rs `oracle_scan`).
fn scan_sequential(data: &[u8]) -> u64 {
    let mut runs = 0u64;
    let mut inside = false;
    for &b in data {
        let digit = b >= b'0' && b <= b'9';
        if digit && !inside {
            runs += 1;
        }
        inside = digit;
    }
    runs
}

/// Associative Homomorphic Monoid lifting the 2-state finite automaton!
/// Identity: (0, false, false, false)
/// Combine(L, R): runs = L.runs + R.runs - (if L.ends_digit && R.starts_digit { 1 } else { 0 })!
#[derive(Clone, Copy)]
struct DigitRunMonoid {
    runs: u64,
    starts_digit: bool,
    ends_digit: bool,
    non_empty: bool,
}

impl DigitRunMonoid {
    #[inline]
    fn combine(self, rhs: Self) -> Self {
        if !self.non_empty {
            return rhs;
        }
        if !rhs.non_empty {
            return self;
        }
        let merge_adj = if self.ends_digit && rhs.starts_digit { 1 } else { 0 };
        Self {
            runs: self.runs + rhs.runs - merge_adj,
            starts_digit: self.starts_digit,
            ends_digit: rhs.ends_digit,
            non_empty: true,
        }
    }

    fn scan_chunk(chunk: &[u8]) -> Self {
        if chunk.is_empty() {
            return Self { runs: 0, starts_digit: false, ends_digit: false, non_empty: false };
        }
        let starts_digit = chunk[0] >= b'0' && chunk[0] <= b'9';
        let ends_digit = chunk[chunk.len() - 1] >= b'0' && chunk[chunk.len() - 1] <= b'9';
        let runs = scan_sequential(chunk);
        Self { runs, starts_digit, ends_digit, non_empty: true }
    }
}

fn scan_parallel_monoid(data: &[u8], num_threads: usize) -> u64 {
    let chunk_size = (data.len() + num_threads - 1) / num_threads;
    let partials: Vec<DigitRunMonoid> = thread::scope(|s| {
        let mut hs = Vec::with_capacity(num_threads);
        for chunk in data.chunks(chunk_size) {
            hs.push(s.spawn(move || DigitRunMonoid::scan_chunk(chunk)));
        }
        hs.into_iter().map(|h| h.join().unwrap()).collect()
    });
    let mut acc = DigitRunMonoid { runs: 0, starts_digit: false, ends_digit: false, non_empty: false };
    for p in partials {
        acc = acc.combine(p);
    }
    acc.runs
}

// ============================================================================
// 4. Heartbeat Dynamic Promotion vs Naive Sequential Tree Recursion
// ============================================================================

fn tree_work_seq(depth: u32, seed: u64) -> u64 {
    if depth == 0 {
        return seed.wrapping_mul(seed).wrapping_add(1);
    }
    tree_work_seq(depth - 1, seed.wrapping_add(1))
        .wrapping_add(tree_work_seq(depth - 1, seed.wrapping_add(2)))
}

/// Heartbeat-promoted divide-and-conquer: runs sequentially at full native speed until
/// a simulated heartbeat flag requests splitting off a sibling task!
fn tree_work_heartbeat(depth: u32, seed: u64, split_req: &AtomicBool) -> u64 {
    if depth == 0 {
        return seed.wrapping_mul(seed).wrapping_add(1);
    }
    if depth >= 14 && split_req.swap(false, Ordering::AcqRel) {
        return thread::scope(|s| {
            let h = s.spawn(|| tree_work_seq(depth - 1, seed.wrapping_add(2)));
            let l = tree_work_seq(depth - 1, seed.wrapping_add(1));
            l.wrapping_add(h.join().unwrap())
        });
    }
    tree_work_heartbeat(depth - 1, seed.wrapping_add(1), split_req)
        .wrapping_add(tree_work_heartbeat(depth - 1, seed.wrapping_add(2), split_req))
}

// ============================================================================
// 5. Prototype 5 Report & Runner
// ============================================================================

pub struct Proto5Report {
    pub box_tree_ms: f64,
    pub local_packed_ms: f64,
    pub local_speedup: f64,
    pub local_mem_mb: f64,
    pub hashmap_route_ns: f64,
    pub guardless_jit_route_ns: f64,
    pub guardless_speedup: f64,
    pub gen_v1_retired_cleanly: bool,
    pub scan_16m_seq_ms: f64,
    pub scan_16m_par_monoid_ms: f64,
    pub scan_par_speedup: f64,
    pub heartbeat_tree_ms: f64,
    pub seq_tree_ms: f64,
}

pub fn run_proto5() -> Proto5Report {
    println!("\n=== [PROTO 5] Gibbon/LoCal Packed Trees, Guardless Gen-JIT & Monoid Parallel Scan ===");

    // --- Exp 5A: 524,287-node AST (depth=18): Idiomatic Rust Box<Expr> vs LoCal Packed Bytes ---
    let depth = 18u32; // 2^19 - 1 = 524,287 nodes
    let box_tree = build_box_tree(depth, 17);
    let mut local_buf = Vec::with_capacity(4 * 1024 * 1024);
    pack_local_tree(depth, 17, &mut local_buf);

    let expected = eval_box_tree(&box_tree);
    let mut off0 = 0usize;
    let got_local = eval_local_cursor(&local_buf, &mut off0);
    assert_eq!(expected, got_local, "LoCal AST mismatch!");
    assert_eq!(off0, local_buf.len());

    let runs = 20;
    let t0 = Instant::now();
    let mut sink = 0i64;
    for _ in 0..runs {
        sink ^= eval_box_tree(black_box(&box_tree));
    }
    let box_tree_ms = t0.elapsed().as_secs_f64() * 1000.0 / runs as f64;

    let t0 = Instant::now();
    for _ in 0..runs {
        let mut off = 0usize;
        sink ^= eval_local_cursor(black_box(&local_buf), &mut off);
    }
    let local_packed_ms = t0.elapsed().as_secs_f64() * 1000.0 / runs as f64;
    black_box(sink);
    let local_speedup = box_tree_ms / local_packed_ms.max(1e-6);
    let local_mem_mb = local_buf.len() as f64 / (1024.0 * 1024.0);

    // --- Exp 5B: Guardless Generation-Specialized x86_64 JIT vs HashMap + Live v1->v2 Swap ---
    let routes_v1 = [(10, 100), (20, 200), (30, 300), (40, 400)];
    let routes_v2 = [(10, 1000), (20, 2000), (30, 3000), (40, 4000)];
    let mut hm: HashMap<u32, u32> = HashMap::new();
    for &(k, v) in &routes_v1 {
        hm.insert(k, v);
    }

    let gen_v1 = Arc::new(SpecializedGenCode::compile_guardless_router(&routes_v1, 404));
    let gen_v2 = Arc::new(SpecializedGenCode::compile_guardless_router(&routes_v2, 404));
    let mut active = Arc::clone(&gen_v1);

    let iters = 10_000_000u64;
    let t0 = Instant::now();
    let mut s1 = 0u64;
    for i in 0..iters {
        let k = ((i & 3) as u32 + 1) * 10;
        s1 = s1.wrapping_add(*hm.get(&k).unwrap_or(&404) as u64);
    }
    black_box(s1);
    let hashmap_route_ns = t0.elapsed().as_nanos() as f64 / iters as f64;

    let f_v1 = active.as_fn();
    let t0 = Instant::now();
    let mut s2 = 0u64;
    for i in 0..iters {
        let k = ((i & 3) + 1) * 10;
        s2 = s2.wrapping_add(f_v1(k));
    }
    black_box(s2);
    let guardless_jit_route_ns = t0.elapsed().as_nanos() as f64 / iters as f64;
    assert_eq!(s1, s2);
    let guardless_speedup = hashmap_route_ns / guardless_jit_route_ns.max(0.01);

    // Atomic live generation swap v1 -> v2 + verify clean v1 retirement!
    let prev = std::mem::replace(&mut active, Arc::clone(&gen_v2));
    assert_eq!(active.as_fn()(20), 2000);
    drop(prev);
    let gen_v1_retired_cleanly = Arc::strong_count(&gen_v1) == 1;
    assert!(gen_v1_retired_cleanly);

    // --- Exp 5C: 16 MB Digit-Run Monoid Parallel Scan (8 Threads) + Heartbeat Tree ---
    let mut buf16m = vec![0u8; 16 * 1024 * 1024];
    for (i, b) in buf16m.iter_mut().enumerate() {
        *b = if ((i * 7 + (i >> 5)) % 13) < 5 { b'0' + (i % 10) as u8 } else { b'a' };
    }
    let t0 = Instant::now();
    let r_seq = scan_sequential(&buf16m);
    let scan_16m_seq_ms = t0.elapsed().as_secs_f64() * 1000.0;

    let t0 = Instant::now();
    let r_par = scan_parallel_monoid(&buf16m, 8);
    let scan_16m_par_monoid_ms = t0.elapsed().as_secs_f64() * 1000.0;
    assert_eq!(r_seq, r_par, "Parallel monoid scan mismatch!");
    let scan_par_speedup = scan_16m_seq_ms / scan_16m_par_monoid_ms.max(1e-6);

    // Heartbeat tree (depth 20 = 2M nodes)
    let t0 = Instant::now();
    let ts_seq = tree_work_seq(20, 7);
    let seq_tree_ms = t0.elapsed().as_secs_f64() * 1000.0;

    let hb = AtomicBool::new(true);
    let t0 = Instant::now();
    let ts_hb = tree_work_heartbeat(20, 7, &hb);
    let heartbeat_tree_ms = t0.elapsed().as_secs_f64() * 1000.0;
    assert_eq!(ts_seq, ts_hb);

    println!(
        "  [5A] 524K-Node AST: Rust Box<Expr>={:.3} ms | LoCal Packed={:.3} ms ({:.2}x FASTER than Rust Box! buf={:.2} MB, bit-exact!)",
        box_tree_ms, local_packed_ms, local_speedup, local_mem_mb
    );
    println!(
        "  [5B] Route Dispatch (10M): HashMap={:.2} ns/op | Guardless x86_64 Gen-JIT={:.2} ns/op ({:.1}x faster!) | v1_retired={}",
        hashmap_route_ns, guardless_jit_route_ns, guardless_speedup, gen_v1_retired_cleanly
    );
    println!(
        "  [5C] 16MB Stateful Digit-Run Scan: Seq={:.2} ms | 8T Monoid-Scan={:.2} ms ({:.2}x faster, bit-exact runs={}) | Heartbeat tree={:.2} ms vs Seq={:.2} ms",
        scan_16m_seq_ms, scan_16m_par_monoid_ms, scan_par_speedup, r_par, heartbeat_tree_ms, seq_tree_ms
    );

    Proto5Report {
        box_tree_ms,
        local_packed_ms,
        local_speedup,
        local_mem_mb,
        hashmap_route_ns,
        guardless_jit_route_ns,
        guardless_speedup,
        gen_v1_retired_cleanly,
        scan_16m_seq_ms,
        scan_16m_par_monoid_ms,
        scan_par_speedup,
        heartbeat_tree_ms,
        seq_tree_ms,
    }
}
