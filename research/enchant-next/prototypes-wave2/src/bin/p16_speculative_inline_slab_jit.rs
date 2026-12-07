//! Frontier 9 Silicon Probe: Tier-1.5 Epoch-Guarded Speculative Inlining + Allocation Sinking
//!
//! Benchmarks an idiomatic Enchant map/struct pipeline (`make_order(i, w)` -> `score_order(m)`)
//! across 3 tiers:
//!   1. Baseline heap allocation (`Box::new` + indirect call + `Drop` per iter)
//!   2. Thread-local bump slab (`LocalSlabPool` O(1) reset + indirect call)
//!   3. Tier-1.5 Option C x86_64 JIT: hoisted 1-instruction hot-reload epoch guard
//!      (`cmp [epoch_ptr], expected_epoch; jne deopt`) + speculatively inlined callee +
//!      allocation sunk completely into registers!
//! Also triggers a live `v1 -> v2` epoch bump and measures exact deopt latency.

use std::ffi::{c_int, c_void};
use std::hint::black_box;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Instant;

const PROT_READ: c_int = 1;
const PROT_WRITE: c_int = 2;
const PROT_EXEC: c_int = 4;
const MAP_PRIVATE: c_int = 0x02;
const MAP_ANONYMOUS: c_int = 0x20;

extern "C" {
    fn mmap(addr: *mut c_void, len: usize, prot: c_int, flags: c_int, fd: c_int, off: isize) -> *mut c_void;
    fn mprotect(addr: *mut c_void, len: usize, prot: c_int) -> c_int;
    fn munmap(addr: *mut c_void, len: usize) -> c_int;
}

#[repr(C)]
struct Order {
    qty: i64,
    price: i64,
}

#[inline(never)]
fn make_order_heap(i: i64, w: i64) -> Box<Order> {
    Box::new(Order { qty: i + 1, price: w })
}

#[inline(never)]
fn score_order_ref(o: &Order) -> i64 {
    o.qty * o.price + (o.qty >> 1)
}

#[inline(never)]
fn make_order_slab(slab: &mut Vec<Order>, i: i64, w: i64) -> usize {
    let idx = slab.len();
    slab.push(Order { qty: i + 1, price: w });
    idx
}

/// Emit Tier-1.5 x86_64 kernel:
/// extern "C" fn(epoch_ptr: *const u64, n: i64, w: i64, deopt_out: *mut u64) -> i64
///   rdi = epoch_ptr, rsi = n, rdx = w, rcx = deopt_out
/// Hoists a SINGLE epoch guard (`cmp qword [rdi], 1; jne deopt`), then runs the
/// speculatively inlined + allocation-sunk loop completely in x86_64 registers!
fn emit_tier15_inlined_sunk_x64(expected_epoch: u64) -> (*mut u8, usize, f64) {
    let t0 = Instant::now();
    let mut c: Vec<u8> = Vec::with_capacity(128);

    // mov rax, expected_epoch; cmp [rdi], rax; jne deopt
    c.extend_from_slice(&[0x48, 0xB8]); // movabs rax, imm64
    c.extend_from_slice(&expected_epoch.to_le_bytes());
    c.extend_from_slice(&[0x48, 0x39, 0x07]); // cmp [rdi], rax
    c.extend_from_slice(&[0x0F, 0x85]);       // jne rel32 -> deopt
    let deopt_patch = c.len();
    c.extend_from_slice(&0i32.to_le_bytes());

    // xor rax, rax (acc = 0); xor r8, r8 (i = 0)
    c.extend_from_slice(&[0x48, 0x31, 0xC0]); // xor rax, rax
    c.extend_from_slice(&[0x4D, 0x31, 0xC0]); // xor r8, r8

    // loop_head:
    let loop_head = c.len();
    // cmp r8, rsi; jge done
    c.extend_from_slice(&[0x49, 0x39, 0xF0]); // cmp r8, rsi
    c.extend_from_slice(&[0x0F, 0x8D]);       // jge rel32 -> done
    let done_patch = c.len();
    c.extend_from_slice(&0i32.to_le_bytes());

    // Speculatively inlined + allocation-sunk Order{qty = i+1, price = w}:
    // r9 = qty = r8 + 1
    c.extend_from_slice(&[0x4D, 0x8D, 0x48, 0x01]); // lea r9, [r8 + 1]
    // r10 = r9 * rdx (qty * price)
    c.extend_from_slice(&[0x4D, 0x89, 0xCA]);       // mov r10, r9
    c.extend_from_slice(&[0x4C, 0x0F, 0xAF, 0xD2]); // imul r10, rdx
    // r9 >>= 1 (sar r9, 1)
    c.extend_from_slice(&[0x49, 0xD1, 0xF9]);       // sar r9, 1
    // acc += r10 + r9
    c.extend_from_slice(&[0x4C, 0x01, 0xD0]);       // add rax, r10
    c.extend_from_slice(&[0x4C, 0x01, 0xC8]);       // add rax, r9
    // i += 1
    c.extend_from_slice(&[0x49, 0xFF, 0xC0]);       // inc r8
    // jmp loop_head
    c.push(0xE9);
    let back_rel = (loop_head as isize - (c.len() as isize + 4)) as i32;
    c.extend_from_slice(&back_rel.to_le_bytes());

    // done: mov qword [rcx], 0; ret
    let done_pos = c.len();
    c.extend_from_slice(&[0x48, 0xC7, 0x01, 0x00, 0x00, 0x00, 0x00]); // mov qword [rcx], 0
    c.push(0xC3); // ret

    // deopt: mov qword [rcx], 1; xor rax, rax; ret
    let deopt_pos = c.len();
    c.extend_from_slice(&[0x48, 0xC7, 0x01, 0x01, 0x00, 0x00, 0x00]); // mov qword [rcx], 1
    c.extend_from_slice(&[0x48, 0x31, 0xC0]); // xor rax, rax
    c.push(0xC3); // ret

    // Patch rel32s
    let rel_done = (done_pos as isize - (done_patch as isize + 4)) as i32;
    c[done_patch..done_patch + 4].copy_from_slice(&rel_done.to_le_bytes());
    let rel_deopt = (deopt_pos as isize - (deopt_patch as isize + 4)) as i32;
    c[deopt_patch..deopt_patch + 4].copy_from_slice(&rel_deopt.to_le_bytes());

    let page = unsafe { mmap(std::ptr::null_mut(), 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0) };
    assert!(!page.is_null());
    unsafe {
        std::ptr::copy_nonoverlapping(c.as_ptr(), page as *mut u8, c.len());
        assert_eq!(mprotect(page, 4096, PROT_READ | PROT_EXEC), 0);
    }
    let us = t0.elapsed().as_secs_f64() * 1e6;
    (page as *mut u8, c.len(), us)
}

fn main() {
    let n: i64 = 500_000;
    let w: i64 = 7;

    // 1. Baseline Heap Allocation + Indirect Call
    let f_make: fn(i64, i64) -> Box<Order> = black_box(make_order_heap);
    let f_score: fn(&Order) -> i64 = black_box(score_order_ref);
    let t0 = Instant::now();
    let mut sum_heap = 0i64;
    for i in 0..n {
        let o = f_make(i, w);
        sum_heap += f_score(&o);
    }
    let heap_us = t0.elapsed().as_secs_f64() * 1e6;

    // 2. Bump Slab (`LocalSlabPool`) + Indirect Call + O(1) Bulk Reset
    let mut slab: Vec<Order> = Vec::with_capacity(n as usize);
    let f_make_s: fn(&mut Vec<Order>, i64, i64) -> usize = black_box(make_order_slab);
    let t1 = Instant::now();
    let mut sum_slab = 0i64;
    for i in 0..n {
        let idx = f_make_s(&mut slab, i, w);
        sum_slab += f_score(&slab[idx]);
    }
    slab.clear(); // O(1) reset!
    let slab_us = t1.elapsed().as_secs_f64() * 1e6;

    // 3. Tier-1.5 Epoch-Guarded Speculatively Inlined + Allocation-Sunk Option C x86_64 JIT
    let epoch = AtomicU64::new(1);
    let (code_ptr, code_len, compile_us) = emit_tier15_inlined_sunk_x64(1);
    let jit_fn: extern "C" fn(*const u64, i64, i64, *mut u64) -> i64 = unsafe { std::mem::transmute(code_ptr) };

    let mut deopt_flag = 0u64;
    let t2 = Instant::now();
    let sum_jit = jit_fn(epoch.as_ptr(), black_box(n), black_box(w), &mut deopt_flag);
    let jit_us = t2.elapsed().as_secs_f64() * 1e6;

    assert_eq!(deopt_flag, 0);
    assert_eq!(sum_heap, sum_slab);
    assert_eq!(sum_heap, sum_jit);

    // 4. Trigger live hot-reload v1 -> v2 epoch bump and measure exact epoch-guard deopt!
    epoch.store(2, Ordering::Release);
    let t3 = Instant::now();
    let mut deopt_hits = 0u64;
    for _ in 0..100_000 {
        let mut df = 0u64;
        let _ = jit_fn(epoch.as_ptr(), n, w, &mut df);
        deopt_hits += df;
    }
    let deopt_ns = t3.elapsed().as_secs_f64() * 1e9 / 100_000.0;
    assert_eq!(deopt_hits, 100_000);

    unsafe { munmap(code_ptr as *mut c_void, 4096) };

    println!(
        "[p16_speculative_inline_slab_jit] PASS | N={} bit-exact={} | compile={:.1} us ({} B)",
        n, sum_jit, compile_us, code_len
    );
    println!("  1) Heap Box + indirect call:           {:8.1} us (1.0x)", heap_us);
    println!(
        "  2) LocalSlabPool + indirect call:      {:8.1} us ({:.2}x faster)",
        slab_us,
        heap_us / slab_us
    );
    println!(
        "  3) Tier-1.5 Inlined + Sunk + EpochJIT: {:8.1} us ({:.1}x faster than heap, {:.1}x vs slab!)",
        jit_us,
        heap_us / jit_us,
        slab_us / jit_us
    );
    println!("  4) Live hot-reload v1->v2 epoch deopt: {:.2} ns/guard", deopt_ns);
}
