// AOT `rustc -O` baseline over raw typed `Vec<TaskStruct>` for Frontier 3 comparison.
use std::time::Instant;

struct TaskStruct {
    id: i64,
    status: u32,    // 0 = open, 1 = review, 2 = done
    priority: i64,
    score: i64,
    active: bool,
    owner_id: i64,
}

fn main() {
    let n = 100_000usize;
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

    // Warmup
    let mut sum_check = 0i64;
    for r in &rows {
        if r.status == 0 && r.priority >= 3 && r.active {
            sum_check += r.score;
        }
    }

    let iters = 200;
    let t0 = Instant::now();
    let mut acc = 0i64;
    for _ in 0..iters {
        let mut s = 0i64;
        for r in &rows {
            if r.status == 0 && r.priority >= 3 && r.active {
                s += r.score;
            }
        }
        acc ^= s;
    }
    let total_ms = t0.elapsed().as_secs_f64() * 1000.0;
    let per_scan_ms = total_ms / iters as f64;
    println!(
        "[rustc -O typed Vec<TaskStruct>] 100,000 rows x {} scans | per-scan = {:.4} ms | sum = {} (guard={})",
        iters, per_scan_ms, sum_check, acc
    );
}
