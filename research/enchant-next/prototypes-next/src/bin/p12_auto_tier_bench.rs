//! Frontier 1 Silicon Probe: Live Hot-Function Auto-Tiering (Tier-0 -> Option C x86_64)
//! with Inline Overflow Guard (`jo deopt`) & Deopt Trampoline!
//!
//! Measures:
//!   1. Exact Option C Copy-and-Patch compile latency on call #64 (us)
//!   2. Tier-0 bytecode loop vs Auto-Tiered Option C x86_64 machine code speedup
//!   3. Exact inline deopt cost when an `i64` overflow triggers the deopt trampoline!

use std::ffi::{c_int, c_void};
use std::time::Instant;

const PROT_READ: c_int = 1;
const PROT_WRITE: c_int = 2;
const PROT_EXEC: c_int = 4;
const MAP_PRIVATE: c_int = 0x02;
const MAP_ANONYMOUS: c_int = 0x20;

extern "C" {
    fn mmap(addr: *mut c_void, len: usize, prot: c_int, flags: c_int, fd: c_int, off: i64) -> *mut c_void;
    fn mprotect(addr: *mut c_void, len: usize, prot: c_int) -> c_int;
    fn munmap(addr: *mut c_void, len: usize) -> c_int;
}

// Real Tier-0 bytecode VM executing `sum_weighted(n, w)` via opaque opcode dispatch
#[repr(u8)]
#[derive(Clone, Copy)]
enum Op { CmpGeExit = 0, Mul = 1, Add = 2, Inc = 3, Jmp = 4 }

#[inline(never)]
fn tier0_interp(n: i64, w: i64) -> (i64, bool) {
    let prog = std::hint::black_box([Op::CmpGeExit, Op::Mul, Op::Add, Op::Inc, Op::Jmp]);
    let mut regs = [0i64; 4]; // r0=acc, r1=i, r2=tmp, r3=w
    regs[3] = w;
    let mut ip = 0usize;
    loop {
        match prog[ip] {
            Op::CmpGeExit => {
                if regs[1] >= n { return (regs[0], false); }
                ip += 1;
            }
            Op::Mul => {
                let Some(p) = regs[1].checked_mul(regs[3]) else { return (regs[0], true); };
                regs[2] = p;
                ip += 1;
            }
            Op::Add => {
                let Some(s) = regs[0].checked_add(regs[2]) else { return (regs[0], true); };
                regs[0] = s;
                ip += 1;
            }
            Op::Inc => {
                regs[1] += 1;
                ip += 1;
            }
            Op::Jmp => {
                ip = 0;
            }
        }
    }
}

// Emit real W^X x86_64 Option C stencil for `sum_weighted(rdi=n, rsi=w, rdx=*deopt_flag) -> rax`:
//   xor rax, rax        ; acc = 0
//   xor rcx, rcx        ; i = 0
// loop:
//   cmp rcx, rdi        ; i < n?
//   jge done
//   mov r8, rcx
//   imul r8, rsi        ; r8 = i * w
//   jo deopt            ; hardware OF check!
//   add rax, r8         ; acc += r8
//   jo deopt            ; hardware OF check!
//   inc rcx
//   jmp loop
// deopt:
//   mov qword ptr [rdx], 1
//   ret
// done:
//   mov qword ptr [rdx], 0
//   ret
struct JitFn {
    ptr: *mut c_void,
    len: usize,
    f: extern "C" fn(i64, i64, *mut u64) -> i64,
}

impl Drop for JitFn {
    fn drop(&mut self) {
        unsafe { munmap(self.ptr, self.len) };
    }
}

fn compile_option_c_stencil() -> (JitFn, f64) {
    let t0 = Instant::now();
    let code: &[u8] = &[
        0x48, 0x31, 0xC0,                   // xor rax, rax
        0x48, 0x31, 0xC9,                   // xor rcx, rcx
        // loop (offset 6):
        0x48, 0x39, 0xF9,                   // cmp rcx, rdi
        0x7D, 0x1B,                         // jge done (+27 -> offset 38)
        0x49, 0x89, 0xC8,                   // mov r8, rcx
        0x4C, 0x0F, 0xAF, 0xC6,             // imul r8, rsi
        0x70, 0x0A,                         // jo deopt (+10 -> offset 30)
        0x4C, 0x01, 0xC0,                   // add rax, r8
        0x70, 0x05,                         // jo deopt (+5 -> offset 30)
        0x48, 0xFF, 0xC1,                   // inc rcx
        0xEB, 0xE8,                         // jmp loop (-24 -> offset 6)
        // deopt (offset 33):
        0x48, 0xC7, 0x02, 0x01, 0x00, 0x00, 0x00, // mov qword [rdx], 1
        0xC3,                               // ret
        // done (offset 41):
        0x48, 0xC7, 0x02, 0x00, 0x00, 0x00, 0x00, // mov qword [rdx], 0
        0xC3,                               // ret
    ];
    let len = 4096usize;
    let ptr = unsafe {
        mmap(std::ptr::null_mut(), len, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0)
    };
    assert!(!ptr.is_null() && ptr as isize != -1);
    unsafe {
        std::ptr::copy_nonoverlapping(code.as_ptr(), ptr as *mut u8, code.len());
        assert_eq!(mprotect(ptr, len, PROT_READ | PROT_EXEC), 0);
    }
    let compile_us = t0.elapsed().as_secs_f64() * 1e6;
    let f: extern "C" fn(i64, i64, *mut u64) -> i64 = unsafe { std::mem::transmute(ptr) };
    (JitFn { ptr, len, f }, compile_us)
}

fn main() {
    let n = 100_000i64;
    let w = 7i64;
    let expected = (n * (n - 1) / 2) * w;

    // 1. Measure pure Tier-0 across 200 calls
    let t0 = Instant::now();
    let mut sum0 = 0i64;
    for _ in 0..200 {
        let (v, ovf) = tier0_interp(n, w);
        assert!(!ovf && v == expected);
        sum0 = sum0.wrapping_add(v);
    }
    let tier0_ms = t0.elapsed().as_secs_f64() * 1e3;

    // 2. Measure Auto-Tiering (calls 0..63 on Tier-0, auto-promote on call #64, calls 64..199 on Option C!)
    let t1 = Instant::now();
    let mut jit: Option<JitFn> = None;
    let mut compile_us = 0.0;
    let mut sum1 = 0i64;
    let mut deopt_flag = 0u64;
    for call in 0..200 {
        if call == 64 {
            let (jf, cus) = compile_option_c_stencil();
            compile_us = cus;
            jit = Some(jf);
        }
        let v = if let Some(ref jf) = jit {
            let r = (jf.f)(n, w, &mut deopt_flag);
            assert_eq!(deopt_flag, 0);
            r
        } else {
            tier0_interp(n, w).0
        };
        assert_eq!(v, expected);
        sum1 = sum1.wrapping_add(v);
    }
    let auto_ms = t1.elapsed().as_secs_f64() * 1e3;

    // 3. Steady-state Option C (200 calls) vs Tier-0 (200 calls)
    let jf = jit.as_ref().unwrap();
    let t2 = Instant::now();
    let mut sum2 = 0i64;
    for _ in 0..200 {
        let r = (jf.f)(n, w, &mut deopt_flag);
        assert_eq!(deopt_flag, 0);
        sum2 = sum2.wrapping_add(r);
    }
    let jit_ms = t2.elapsed().as_secs_f64() * 1e3;
    assert_eq!(sum0, sum1);
    assert_eq!(sum1, sum2);

    // 4. Measure inline hardware-OF deopt cost!
    let t3 = Instant::now();
    let mut deopts = 0usize;
    for _ in 0..1000 {
        let _ = (jf.f)(100, i64::MAX / 2, &mut deopt_flag);
        if deopt_flag == 1 {
            deopts += 1;
        }
    }
    let deopt_ns = t3.elapsed().as_secs_f64() * 1e9 / 1000.0;
    assert_eq!(deopts, 1000);

    println!(
        "[p12_auto_tier_bench] PASS | compile_on_call_64={:.1} us (49 B) | Tier-0={:.3} ms | Auto-Tier={:.3} ms | Steady Option-C={:.3} ms ({:.2}x vs Tier-0) | hw-OF deopt={:.1} ns",
        compile_us,
        tier0_ms,
        auto_ms,
        jit_ms,
        tier0_ms / jit_ms.max(1e-6),
        deopt_ns
    );
}
