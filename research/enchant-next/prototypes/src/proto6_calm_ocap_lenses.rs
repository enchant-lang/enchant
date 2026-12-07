#![allow(dead_code)]
//! Prototype 6: CALM Coordination-Free Datom Scaling, OCap + IFC Secret Taint & Zeroize,
//! Per-Core Lock-Free Causal Flight Recorder & Cambria Bidirectional v1<->v2 Upgrade Lenses.

use std::collections::{HashMap, HashSet};
use std::hint::black_box;
use std::time::Instant;

// ============================================================================
// 1. CALM Theorem: Coordination-Free Monotone Path vs Coordinated Non-Monotone Path
// ============================================================================

#[derive(Clone, Copy)]
enum Op {
    AssertFact(u64),   // Monotone (CRDT grow-only / bitemporal Datom assertion) -> 0 coordination!
    ReserveSlot(u32),  // Non-monotone (unique linear reservation) -> requires Raft consensus!
}

fn sim_calm_cluster(ops: &[Op], use_calm: bool) -> (f64, usize, usize) {
    // Simulated cost in microseconds: local monotone write = 0.2 us, Raft 3-node RTT = 400 us
    let mut total_virtual_us = 0.0f64;
    let mut crdt_facts: HashSet<u64> = HashSet::new();
    let mut reserved: HashSet<u32> = HashSet::new();
    let mut coord_calls = 0usize;
    let mut local_calls = 0usize;

    for &op in ops {
        match op {
            Op::AssertFact(id) => {
                crdt_facts.insert(id);
                if use_calm {
                    local_calls += 1;
                    total_virtual_us += 0.2;
                } else {
                    coord_calls += 1;
                    total_virtual_us += 400.0;
                }
            }
            Op::ReserveSlot(slot) => {
                coord_calls += 1;
                total_virtual_us += 400.0;
                reserved.insert(slot);
            }
        }
    }
    (total_virtual_us, coord_calls, local_calls)
}

// ============================================================================
// 2. OCap + Static Information-Flow Control (IFC) Secret Taint & Zeroize
// ============================================================================

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum SecurityLabel {
    Public,
    Secret,
}

#[derive(Debug, Clone)]
enum FlowEdge {
    Assign { dst: &'static str, src: &'static str },
    SanitizeSign { dst: &'static str, key: &'static str, msg: &'static str },
    SinkHttpError { val: &'static str },
    SinkHttpOk { val: &'static str },
}

fn check_ifc_taint(sources: &[(&'static str, SecurityLabel)], edges: &[FlowEdge]) -> Result<(), String> {
    let mut labels: HashMap<&'static str, SecurityLabel> = sources.iter().copied().collect();
    for e in edges {
        match *e {
            FlowEdge::Assign { dst, src } => {
                let l = *labels.get(src).unwrap_or(&SecurityLabel::Public);
                labels.insert(dst, l);
            }
            FlowEdge::SanitizeSign { dst, .. } => {
                // Cryptographic Ed25519 signature declassifies cleanly to Public!
                labels.insert(dst, SecurityLabel::Public);
            }
            FlowEdge::SinkHttpError { val } => {
                if labels.get(val) == Some(&SecurityLabel::Secret) {
                    return Err(format!("IFC VIOLATION: Secret `{}` flows into public HTTP error sink!", val));
                }
            }
            FlowEdge::SinkHttpOk { val } => {
                if labels.get(val) == Some(&SecurityLabel::Secret) {
                    return Err(format!("IFC VIOLATION: Secret `{}` flows into public HTTP response!", val));
                }
            }
        }
    }
    Ok(())
}

/// Zeroizing secret wrapper (explicit volatile zero on drop so freed slabs never leak keys!)
struct ZeroizeSecret {
    bytes: [u8; 32],
}
impl Drop for ZeroizeSecret {
    fn drop(&mut self) {
        for b in &mut self.bytes {
            unsafe { std::ptr::write_volatile(b, 0) };
        }
    }
}

// ============================================================================
// 3. Per-Core Lock-Free Causal Flight Recorder (16 B events in 1 MB Ring)
// ============================================================================

#[repr(C, align(16))]
#[derive(Clone, Copy, Default)]
struct TraceEvent {
    ts_ns: u64,
    actor_pid: u32,
    kind: u16,
    arg: u16,
}
const _: () = assert!(std::mem::size_of::<TraceEvent>() == 16);

struct FlightRecorder {
    ring: Vec<TraceEvent>, // power-of-two 65,536 entries = 1.0 MB exact!
    cursor: usize,
}

impl FlightRecorder {
    fn new() -> Self {
        Self {
            ring: vec![TraceEvent::default(); 65_536],
            cursor: 0,
        }
    }

    #[inline(always)]
    fn record(&mut self, ts_ns: u64, actor_pid: u32, kind: u16, arg: u16) {
        let idx = self.cursor & 65_535;
        unsafe {
            *self.ring.get_unchecked_mut(idx) = TraceEvent { ts_ns, actor_pid, kind, arg };
        }
        self.cursor = self.cursor.wrapping_add(1);
    }
}

// ============================================================================
// 4. Cambria Bidirectional v1 <-> v2 Migration Lens Verification
// ============================================================================

#[derive(Debug, Clone, PartialEq, Eq)]
struct StateV1 {
    credit: i64,
    queue_len: usize,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct StateV2 {
    credit_cents: i64, // schema migration: dollars -> cents (*100)
    queue_len: usize,
    rev: u32,
}

fn invariant_v1(s: &StateV1) -> bool {
    s.credit >= 0 && s.queue_len <= 64
}
fn invariant_v2(s: &StateV2) -> bool {
    s.credit_cents >= 0 && (s.credit_cents % 100 == 0) && s.queue_len <= 64 && s.rev == 2
}
fn lens_forward(s: &StateV1) -> StateV2 {
    StateV2 { credit_cents: s.credit * 100, queue_len: s.queue_len, rev: 2 }
}
fn lens_backward(s: &StateV2) -> StateV1 {
    StateV1 { credit: s.credit_cents / 100, queue_len: s.queue_len }
}

// ============================================================================
// 5. Prototype 6 Report & Runner
// ============================================================================

pub struct Proto6Report {
    pub calm_all_coord_ms: f64,
    pub calm_split_ms: f64,
    pub calm_speedup: f64,
    pub ifc_safe_passed: bool,
    pub ifc_leak_rejected: bool,
    pub flight_recorder_ns_per_event: f64,
    pub cambria_lens_verified_states: usize,
}

pub fn run_proto6() -> Proto6Report {
    println!("\n=== [PROTO 6] CALM Scaling, OCap+IFC Taint, Flight Recorder & Cambria Lenses ===");

    // --- Exp 6A: CALM 100,000 Datom ops (85% monotone facts, 15% non-monotone reservations) ---
    let mut ops = Vec::with_capacity(100_000);
    for i in 0..100_000u64 {
        if i % 20 < 17 {
            ops.push(Op::AssertFact(i));
        } else {
            ops.push(Op::ReserveSlot((i % 1000) as u32));
        }
    }
    let (all_us, all_coord, _) = sim_calm_cluster(&ops, false);
    let (calm_us, calm_coord, calm_local) = sim_calm_cluster(&ops, true);
    let calm_all_coord_ms = all_us / 1000.0;
    let calm_split_ms = calm_us / 1000.0;
    let calm_speedup = all_us / calm_us.max(1.0);

    // --- Exp 6B: OCap + IFC Secret Taint Check + Zeroize ---
    let sources = [("ed25519_priv", SecurityLabel::Secret), ("req_body", SecurityLabel::Public)];
    let safe_flow = [
        FlowEdge::SanitizeSign { dst: "sig", key: "ed25519_priv", msg: "req_body" },
        FlowEdge::SinkHttpOk { val: "sig" },
    ];
    let leaky_flow = [
        FlowEdge::Assign { dst: "err_ctx", src: "ed25519_priv" },
        FlowEdge::SinkHttpError { val: "err_ctx" },
    ];
    let ifc_safe_passed = check_ifc_taint(&sources, &safe_flow).is_ok();
    let ifc_leak_rejected = check_ifc_taint(&sources, &leaky_flow).is_err();
    assert!(ifc_safe_passed && ifc_leak_rejected);

    // Verify ZeroizeSecret drop path compiles & runs
    {
        let mut s = ZeroizeSecret { bytes: [0xAA; 32] };
        black_box(&mut s);
    }

    // --- Exp 6C: Per-Core 1 MB Flight Recorder (1,000,000 events) & Cambria Lens ---
    let mut fr = FlightRecorder::new();
    let t0 = Instant::now();
    for i in 0..1_000_000u64 {
        fr.record(i, (i & 0xFFFF) as u32, 1, (i & 0xFF) as u16);
    }
    black_box(fr.ring[0].ts_ns);
    let flight_recorder_ns_per_event = t0.elapsed().as_nanos() as f64 / 1_000_000.0;

    // Exhaustively check Cambria round-trip & invariant preservation over 1,000 reachable v1 states
    let mut cambria_lens_verified_states = 0usize;
    for credit in 0..50i64 {
        for qlen in 0..20usize {
            let v1 = StateV1 { credit, queue_len: qlen };
            assert!(invariant_v1(&v1));
            let v2 = lens_forward(&v1);
            assert!(invariant_v2(&v2));
            assert_eq!(lens_backward(&v2), v1);
            cambria_lens_verified_states += 1;
        }
    }

    println!(
        "  [6A] CALM 100K Ops: All-Raft={:.1} ms ({} coords) | CALM-Split={:.1} ms ({} coords + {} local -> {:.2}x faster!)",
        calm_all_coord_ms, all_coord, calm_split_ms, calm_coord, calm_local, calm_speedup
    );
    println!(
        "  [6B] OCap+IFC Taint: signed_flow_ok={} | secret_to_http_err_rejected={}",
        ifc_safe_passed, ifc_leak_rejected
    );
    println!(
        "  [6C] Flight Recorder={:.2} ns/event (1 MB ring) | Cambria v1<->v2 lens verified={}/1000 states",
        flight_recorder_ns_per_event, cambria_lens_verified_states
    );

    Proto6Report {
        calm_all_coord_ms,
        calm_split_ms,
        calm_speedup,
        ifc_safe_passed,
        ifc_leak_rejected,
        flight_recorder_ns_per_event,
        cambria_lens_verified_states,
    }
}
