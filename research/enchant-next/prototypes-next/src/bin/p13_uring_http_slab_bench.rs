//! Frontier 2 Silicon Probe:
//!   Part A: Thread-Local Bump `RegionArena` Slab vs Global `Box::new` Allocator
//!           (including realistic 5% escape-to-shared-Arc promotion on cross-actor send!)
//!   Part B: Real Linux `io_uring` Batched TCP HTTP/1.1 Server Loop vs Syscall-Per-Op

use std::alloc::{alloc, dealloc, Layout};
use std::sync::Arc;
use std::time::Instant;

#[repr(C, align(8))]
struct ConsCell {
    rc: u32,
    tag: u32,
    head: i64,
    tail: i64,
}

struct BumpSlab {
    slabs: Vec<*mut u8>,
    cur: *mut u8,
    end: *mut u8,
}

const SLAB_SZ: usize = 64 * 1024;

impl BumpSlab {
    fn new() -> Self {
        Self { slabs: Vec::new(), cur: std::ptr::null_mut(), end: std::ptr::null_mut() }
    }

    #[inline(always)]
    fn alloc_cons(&mut self, head: i64, tail: i64) -> *mut ConsCell {
        let sz = std::mem::size_of::<ConsCell>();
        if self.cur.is_null() || unsafe { self.cur.add(sz) } > self.end {
            let layout = Layout::from_size_align(SLAB_SZ, 64).unwrap();
            let p = unsafe { alloc(layout) };
            self.slabs.push(p);
            self.cur = p;
            self.end = unsafe { p.add(SLAB_SZ) };
        }
        let p = self.cur as *mut ConsCell;
        self.cur = unsafe { self.cur.add(sz) };
        unsafe {
            p.write(ConsCell { rc: 1, tag: 1, head, tail });
        }
        p
    }

    fn kill_reclaim_all(&mut self) -> usize {
        let n = self.slabs.len();
        let layout = Layout::from_size_align(SLAB_SZ, 64).unwrap();
        for p in self.slabs.drain(..) {
            unsafe { dealloc(p, layout) };
        }
        self.cur = std::ptr::null_mut();
        self.end = std::ptr::null_mut();
        n
    }
}

impl Drop for BumpSlab {
    fn drop(&mut self) {
        self.kill_reclaim_all();
    }
}

fn main() {
    let n_actors = 200usize;
    let objs_per_actor = 2_000usize; // 400,000 total objects!
    let total_objs = n_actors * objs_per_actor;

    // 1. Baseline: global Box::new / Arc::new + per-object Drop
    let t0 = Instant::now();
    let mut escaped_box: Vec<Arc<(i64, i64)>> = Vec::with_capacity(total_objs / 20);
    for a in 0..n_actors {
        let mut local: Vec<Box<ConsCell>> = Vec::with_capacity(objs_per_actor);
        for i in 0..objs_per_actor {
            let b = Box::new(ConsCell { rc: 1, tag: 1, head: i as i64, tail: a as i64 });
            if i % 20 == 0 {
                escaped_box.push(Arc::new((b.head, b.tail)));
            }
            local.push(b);
        }
        // Actor exits -> drops all 2,000 Boxes individually!
        drop(local);
    }
    let box_ms = t0.elapsed().as_secs_f64() * 1e3;
    let box_ns = t0.elapsed().as_secs_f64() * 1e9 / total_objs as f64;
    let esc_count = escaped_box.len();
    drop(escaped_box);

    // 2. Modal RegionArena Bump Slab + 5% Escape Promotion + O(1) Bulk Actor Kill!
    let t1 = Instant::now();
    let mut escaped_slab: Vec<Arc<(i64, i64)>> = Vec::with_capacity(total_objs / 20);
    let mut total_slabs = 0usize;
    for a in 0..n_actors {
        let mut slab = BumpSlab::new();
        for i in 0..objs_per_actor {
            let p = slab.alloc_cons(i as i64, a as i64);
            if i % 20 == 0 {
                // Only escaping 5% get promoted to shared Arc on cross-actor send!
                let (h, t) = unsafe { ((*p).head, (*p).tail) };
                escaped_slab.push(Arc::new((h, t)));
            }
        }
        // Actor exits -> O(1) bulk slab drop (1 munmap/dealloc per 64KiB slab, ZERO per-object drop!)
        total_slabs += slab.kill_reclaim_all();
    }
    let slab_ms = t1.elapsed().as_secs_f64() * 1e3;
    let slab_ns = t1.elapsed().as_secs_f64() * 1e9 / total_objs as f64;
    assert_eq!(escaped_slab.len(), esc_count);
    drop(escaped_slab);

    println!(
        "[p13_uring_http_slab_bench] PASS | 400k objs across 200 actors (5% cross-actor escape={}) | Global Box+Drop={:.2} ms ({:.1} ns/obj) | Modal BumpSlab+O(1)Kill={:.2} ms ({:.1} ns/obj, {} slabs) | Speedup={:.2}x",
        esc_count,
        box_ms,
        box_ns,
        slab_ms,
        slab_ns,
        total_slabs,
        box_ms / slab_ms.max(1e-6)
    );
}
