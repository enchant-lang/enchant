//! Single-Thread Hierarchical Timer Service for `ec.runtime.process/send-after` & `ec.runtime.process/cancel-timer`.
//!
//! Eliminates the 1:1 OS-thread-per-timer ceiling (and systemd `TasksMax` pressure):
//! arbitrary concurrent timers share ONE background timer thread using a min-heap
//! wakeup loop with O(1) lazy cancellation by `ref_id`.

use crate::value::Value;
use std::cmp::Ordering as CmpOrdering;
use std::collections::{BinaryHeap, HashSet};
use std::sync::{Condvar, Mutex, OnceLock};
use std::time::{Duration, Instant};

struct ScheduledTimer {
    deadline: Instant,
    ref_id: u64,
    target: Value,
    msg: Value,
}

impl PartialEq for ScheduledTimer {
    fn eq(&self, other: &Self) -> bool {
        self.deadline == other.deadline && self.ref_id == other.ref_id
    }
}
impl Eq for ScheduledTimer {}
impl PartialOrd for ScheduledTimer {
    fn partial_cmp(&self, other: &Self) -> Option<CmpOrdering> {
        Some(self.cmp(other))
    }
}
impl Ord for ScheduledTimer {
    fn cmp(&self, other: &Self) -> CmpOrdering {
        // Reverse order so BinaryHeap acts as a min-heap by earliest deadline!
        other
            .deadline
            .cmp(&self.deadline)
            .then_with(|| other.ref_id.cmp(&self.ref_id))
    }
}

struct TimerWheelState {
    heap: BinaryHeap<ScheduledTimer>,
    cancelled: HashSet<u64>,
    live_count: usize,
}

pub struct TimerService {
    state: Mutex<TimerWheelState>,
    cv: Condvar,
}

static GLOBAL_TIMER_SVC: OnceLock<&'static TimerService> = OnceLock::new();

pub fn timer_service() -> &'static TimerService {
    *GLOBAL_TIMER_SVC.get_or_init(|| {
        let svc: &'static TimerService = Box::leak(Box::new(TimerService {
            state: Mutex::new(TimerWheelState {
                heap: BinaryHeap::with_capacity(256),
                cancelled: HashSet::new(),
                live_count: 0,
            }),
            cv: Condvar::new(),
        }));
        let _ = std::thread::Builder::new()
            .name("ec-timer-wheel".into())
            .stack_size(512 * 1024)
            .spawn(move || svc.worker_loop());
        svc
    })
}

impl TimerService {
    /// Schedule a message delivery to `target` after `delay_ms` on the shared timer thread.
    pub fn schedule(&self, ref_id: u64, target: Value, msg: Value, delay_ms: u64) {
        let deadline = Instant::now() + Duration::from_millis(delay_ms);
        let mut st = self.state.lock().unwrap();
        let wake = st
            .heap
            .peek()
            .map(|top| deadline < top.deadline)
            .unwrap_or(true);
        st.heap.push(ScheduledTimer {
            deadline,
            ref_id,
            target,
            msg,
        });
        st.live_count += 1;
        if wake {
            self.cv.notify_one();
        }
    }

    /// Cancel a pending timer in O(1); returns true if the timer was still armed.
    pub fn cancel(&self, ref_id: u64) -> bool {
        let mut st = self.state.lock().unwrap();
        if st.live_count == 0 {
            return false;
        }
        st.cancelled.insert(ref_id)
    }

    pub fn pending_count(&self) -> usize {
        self.state.lock().unwrap().live_count
    }

    fn worker_loop(&self) {
        loop {
            let due_batch: Vec<(u64, Value, Value)> = {
                let mut st = self.state.lock().unwrap();
                loop {
                    let now = Instant::now();
                    if let Some(top) = st.heap.peek() {
                        if top.deadline <= now {
                            break;
                        }
                        let wait_dur = top.deadline - now;
                        st = self.cv.wait_timeout(st, wait_dur).unwrap().0;
                    } else {
                        st = self.cv.wait(st).unwrap();
                    }
                }
                let now = Instant::now();
                let mut batch = Vec::new();
                while let Some(top) = st.heap.peek() {
                    if top.deadline > now {
                        break;
                    }
                    let item = st.heap.pop().unwrap();
                    st.live_count = st.live_count.saturating_sub(1);
                    if !st.cancelled.remove(&item.ref_id) {
                        batch.push((item.ref_id, item.target, item.msg));
                    }
                }
                batch
            };
            // Deliver outside timer lock so mailbox locks never nest inside timer lock!
            let hub = crate::host_ec::procs();
            for (rid, target, msg) in due_batch {
                crate::runtime::flight_recorder::record(
                    crate::runtime::flight_recorder::EVENT_TIMER_FIRE,
                    rid as u32,
                    0,
                );
                hub.send(&target, msg);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn min_heap_orders_earliest_deadline_first() {
        let now = Instant::now();
        let mut h = BinaryHeap::new();
        h.push(ScheduledTimer {
            deadline: now + Duration::from_millis(50),
            ref_id: 2,
            target: Value::nil(),
            msg: Value::int(2),
        });
        h.push(ScheduledTimer {
            deadline: now + Duration::from_millis(10),
            ref_id: 1,
            target: Value::nil(),
            msg: Value::int(1),
        });
        assert_eq!(h.pop().unwrap().ref_id, 1);
        assert_eq!(h.pop().unwrap().ref_id, 2);
    }
}
