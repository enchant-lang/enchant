// AOT `rustc -O` 1,000,000-row typed Vec<TaskStruct> baseline for Track B comparison.
use std::time::Instant;

struct TaskStruct {
    id: i64,
    status: u32,
    priority: i64,
    score: i64,
    active: bool,
    owner_id: i64,
}

fn main() {
    let n = 1_000_000usize;
    let mut rows = Vec::with_capacity(n);
    for i in 0..n {
        rows.push(TaskStruct {
            id: i as i64,
            status: (i % 3) as u32,
            priority: (i % 5) as i64,
            score: ((i % 7) as i64 + 1) * 10,
            active: (i % 2) == 0,
            owner_id: (i % 20) as i64,
        });
    }
    let mut check = 0i64;
    for r in &rows {
        if r.status == 0 && r.priority >= 3 && r.active {
            check += r.score;
        }
    }
    let iters = 50;
    let t0 = Instant::now();
    let mut guard = 0i64;
    for _ in 0..iters {
        let mut s = 0i64;
        for r in &rows {
            if r.status == 0 && r.priority >= 3 && r.active {
                s += r.score;
            }
        }
        guard ^= s;
    }
    let per_scan = (t0.elapsed().as_secs_f64() * 1000.0) / iters as f64;
    println!(
        "[rustc -O typed Vec<TaskStruct> 1M rows] per-scan = {:.4} ms | sum = {} (guard={})",
        per_scan, check, guard
    );
}
