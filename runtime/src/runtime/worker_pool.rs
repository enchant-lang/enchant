//! Bounded M:N Worker Pool for HTTP/I/O Request Dispatch.
//!
//! Replaces unbounded per-connection `std::thread::spawn` with a fixed pool of
//! reusable worker threads backed by a bounded queue, eliminating thread-creation
//! latency spikes and systemd `TasksMax` exhaustion under concurrent load.

use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::thread::JoinHandle;

type Job = Box<dyn FnOnce() + Send + 'static>;

struct PoolInner {
    queue: Mutex<VecDeque<Job>>,
    cv: Condvar,
    shutdown: AtomicBool,
    max_queue: usize,
    dispatched: AtomicUsize,
    completed: AtomicUsize,
    active: AtomicUsize,
    rejected: AtomicUsize,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct WorkerPoolStats {
    pub workers: usize,
    pub max_queue: usize,
    pub queued: usize,
    pub active: usize,
    pub dispatched: usize,
    pub completed: usize,
    pub rejected: usize,
}

pub struct WorkerPool {
    inner: Arc<PoolInner>,
    workers: Vec<JoinHandle<()>>,
    num_workers: usize,
}

impl WorkerPool {
    pub fn new(name_prefix: &str, num_workers: usize, max_queue: usize, stack_size: usize) -> Self {
        let num_workers = num_workers.max(1);
        let max_queue = max_queue.max(num_workers * 2);
        let inner = Arc::new(PoolInner {
            queue: Mutex::new(VecDeque::with_capacity(max_queue.min(256))),
            cv: Condvar::new(),
            shutdown: AtomicBool::new(false),
            max_queue,
            dispatched: AtomicUsize::new(0),
            completed: AtomicUsize::new(0),
            active: AtomicUsize::new(0),
            rejected: AtomicUsize::new(0),
        });

        let mut workers = Vec::with_capacity(num_workers);
        for idx in 0..num_workers {
            let shared = Arc::clone(&inner);
            let tname = format!("{}-{}", name_prefix, idx);
            let handle = std::thread::Builder::new()
                .name(tname)
                .stack_size(stack_size)
                .spawn(move || {
                    loop {
                        let job = {
                            let mut q = shared.queue.lock().unwrap();
                            while q.is_empty() && !shared.shutdown.load(Ordering::Acquire) {
                                q = shared.cv.wait(q).unwrap();
                            }
                            if let Some(j) = q.pop_front() {
                                Some(j)
                            } else if shared.shutdown.load(Ordering::Acquire) {
                                None
                            } else {
                                continue;
                            }
                        };
                        match job {
                            Some(task) => {
                                shared.active.fetch_add(1, Ordering::AcqRel);
                                let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(task));
                                shared.active.fetch_sub(1, Ordering::AcqRel);
                                shared.completed.fetch_add(1, Ordering::Relaxed);
                            }
                            None => break,
                        }
                    }
                })
                .expect("spawn worker pool thread");
            workers.push(handle);
        }

        Self {
            inner,
            workers,
            num_workers,
        }
    }

    /// Enqueue a task for execution. Returns `false` if the pool is shutting down or queue is full.
    pub fn try_execute<F>(&self, f: F) -> bool
    where
        F: FnOnce() + Send + 'static,
    {
        if self.inner.shutdown.load(Ordering::Acquire) {
            self.inner.rejected.fetch_add(1, Ordering::Relaxed);
            return false;
        }
        let mut q = self.inner.queue.lock().unwrap();
        if q.len() >= self.inner.max_queue {
            self.inner.rejected.fetch_add(1, Ordering::Relaxed);
            return false;
        }
        q.push_back(Box::new(f));
        self.inner.dispatched.fetch_add(1, Ordering::Relaxed);
        self.inner.cv.notify_one();
        true
    }

    pub fn stats(&self) -> WorkerPoolStats {
        let queued = self.inner.queue.lock().unwrap().len();
        WorkerPoolStats {
            workers: self.num_workers,
            max_queue: self.inner.max_queue,
            queued,
            active: self.inner.active.load(Ordering::Relaxed),
            dispatched: self.inner.dispatched.load(Ordering::Relaxed),
            completed: self.inner.completed.load(Ordering::Relaxed),
            rejected: self.inner.rejected.load(Ordering::Relaxed),
        }
    }
}

impl Drop for WorkerPool {
    fn drop(&mut self) {
        self.inner.shutdown.store(true, Ordering::Release);
        self.inner.cv.notify_all();
        for h in self.workers.drain(..) {
            let _ = h.join();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::AtomicU64;
    use std::time::Duration;

    #[test]
    fn worker_pool_executes_bounded_without_thread_explosion() {
        let pool = WorkerPool::new("test-pool", 4, 256, 2 * 1024 * 1024);
        let sum = Arc::new(AtomicU64::new(0));
        for i in 1..=200u64 {
            let s = Arc::clone(&sum);
            assert!(pool.try_execute(move || {
                s.fetch_add(i, Ordering::Relaxed);
            }));
        }
        for _ in 0..200 {
            if pool.stats().completed == 200 {
                break;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        let st = pool.stats();
        assert_eq!(st.workers, 4);
        assert_eq!(st.completed, 200);
        assert_eq!(st.rejected, 0);
        assert_eq!(sum.load(Ordering::Relaxed), 200 * 201 / 2);
    }
}
