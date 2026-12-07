//! Lock-Free 16-Byte Causal Flight Recorder Ring Buffer (`ec.trace/*`).
//!
//! Records low-overhead runtime events (actor spawn, exit, kill, link, send, timer fire)
//! into a fixed 65,536-slot (1.0 MB) power-of-two ring buffer with zero per-event heap
//! allocation, inspectable live via `ec.trace/snapshot` & `ec.trace/reset!`.

use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::sync::OnceLock;
use std::time::Instant;

pub const EVENT_SPAWN: u16 = 1;
pub const EVENT_EXIT: u16 = 2;
pub const EVENT_KILL: u16 = 3;
pub const EVENT_LINK: u16 = 4;
pub const EVENT_SEND: u16 = 5;
pub const EVENT_TIMER_FIRE: u16 = 6;
pub const EVENT_REAP_REALM: u16 = 7;

const RING_SIZE: usize = 65_536;
const RING_MASK: usize = RING_SIZE - 1;

#[repr(C, align(16))]
#[derive(Clone, Copy, Debug)]
pub struct TraceEvent {
    pub ts_ns: u64,
    pub subject_id: u32,
    pub kind: u16,
    pub detail: u16,
}

const _: () = assert!(std::mem::size_of::<TraceEvent>() == 16);

struct RingSlot {
    ts_ns: AtomicU64,
    packed: AtomicU64, // [63:32] subject_id | [31:16] kind | [15:0] detail
}

struct FlightRecorder {
    epoch: Instant,
    cursor: AtomicUsize,
    slots: Vec<RingSlot>,
}

static GLOBAL_RECORDER: OnceLock<FlightRecorder> = OnceLock::new();

fn recorder() -> &'static FlightRecorder {
    GLOBAL_RECORDER.get_or_init(|| {
        let mut slots = Vec::with_capacity(RING_SIZE);
        for _ in 0..RING_SIZE {
            slots.push(RingSlot {
                ts_ns: AtomicU64::new(0),
                packed: AtomicU64::new(0),
            });
        }
        FlightRecorder {
            epoch: Instant::now(),
            cursor: AtomicUsize::new(0),
            slots,
        }
    })
}

/// Record one 16-byte causal trace event into the lock-free ring (zero allocation!).
#[inline]
pub fn record(kind: u16, subject_id: u32, detail: u16) {
    let rec = recorder();
    let idx = rec.cursor.fetch_add(1, Ordering::Relaxed) & RING_MASK;
    let ts = rec.epoch.elapsed().as_nanos() as u64;
    let packed = ((subject_id as u64) << 32) | ((kind as u64) << 16) | (detail as u64);
    let slot = &rec.slots[idx];
    slot.ts_ns.store(ts, Ordering::Relaxed);
    slot.packed.store(packed, Ordering::Release);
}

pub fn event_kind_name(kind: u16) -> &'static str {
    match kind {
        EVENT_SPAWN => "spawn",
        EVENT_EXIT => "exit",
        EVENT_KILL => "kill",
        EVENT_LINK => "link",
        EVENT_SEND => "send",
        EVENT_TIMER_FIRE => "timer-fire",
        EVENT_REAP_REALM => "reap-realm",
        _ => "unknown",
    }
}

/// Snapshot the most recent `limit` recorded events in chronological order.
pub fn snapshot(limit: usize) -> Vec<TraceEvent> {
    let rec = recorder();
    let total = rec.cursor.load(Ordering::Acquire);
    let count = total.min(RING_SIZE).min(limit);
    let start = total.saturating_sub(count);
    let mut out = Vec::with_capacity(count);
    for seq in start..total {
        let slot = &rec.slots[seq & RING_MASK];
        let packed = slot.packed.load(Ordering::Acquire);
        let ts_ns = slot.ts_ns.load(Ordering::Relaxed);
        let kind = ((packed >> 16) & 0xFFFF) as u16;
        if kind == 0 {
            continue;
        }
        out.push(TraceEvent {
            ts_ns,
            subject_id: (packed >> 32) as u32,
            kind,
            detail: (packed & 0xFFFF) as u16,
        });
    }
    out
}

pub fn reset() {
    let rec = recorder();
    rec.cursor.store(0, Ordering::SeqCst);
    for s in &rec.slots {
        s.packed.store(0, Ordering::Relaxed);
        s.ts_ns.store(0, Ordering::Relaxed);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn flight_recorder_records_and_snapshots() {
        reset();
        record(EVENT_SPAWN, 42, 1);
        record(EVENT_SEND, 42, 7);
        record(EVENT_EXIT, 42, 0);
        let snap = snapshot(16);
        assert!(snap.len() >= 3);
        let last = snap.last().unwrap();
        assert_eq!(last.kind, EVENT_EXIT);
        assert_eq!(last.subject_id, 42);
    }
}
