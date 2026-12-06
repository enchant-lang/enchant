//! Horizon 2 & 3: Direct In-Process SHA-256 Custody, Datom EAVT/AEVT Fact Store
//! + Datalog Join Evaluator (operating directly on 8-byte NaN-boxed Values with
//! zero NIF marshaling), and Content-Addressed Incremental Compilation Cache.

use crate::anf::{AnfArena, Compiler};
use crate::facts::FactTable;
use crate::lower_core::CoreEmitter;
use crate::reader::{Reader, ReaderArena};
use crate::value::{intern_atom, AtomId, Value};
use std::collections::HashMap;
use std::time::Instant;

// ============================================================================
// Pure-Rust FIPS-180-4 SHA-256 (for content-addressed custody & fixpoint proofs)
// ============================================================================

const K: [u32; 64] = [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];

pub fn sha256(data: &[u8]) -> [u8; 32] {
    let mut h: [u32; 8] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab,
        0x5be0cd19,
    ];
    let bit_len = (data.len() as u64) * 8;
    let mut msg = Vec::with_capacity(((data.len() + 9 + 63) / 64) * 64);
    msg.extend_from_slice(data);
    msg.push(0x80);
    while msg.len() % 64 != 56 {
        msg.push(0);
    }
    msg.extend_from_slice(&bit_len.to_be_bytes());

    for chunk in msg.chunks_exact(64) {
        let mut w = [0u32; 64];
        for i in 0..16 {
            w[i] = u32::from_be_bytes(chunk[i * 4..i * 4 + 4].try_into().unwrap());
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16]
                .wrapping_add(s0)
                .wrapping_add(w[i - 7])
                .wrapping_add(s1);
        }
        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh] = h;
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let t1 = hh
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(K[i])
                .wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let t2 = s0.wrapping_add(maj);
            hh = g;
            g = f;
            f = e;
            e = d.wrapping_add(t1);
            d = c;
            c = b;
            b = a;
            a = t1.wrapping_add(t2);
        }
        h[0] = h[0].wrapping_add(a);
        h[1] = h[1].wrapping_add(b);
        h[2] = h[2].wrapping_add(c);
        h[3] = h[3].wrapping_add(d);
        h[4] = h[4].wrapping_add(e);
        h[5] = h[5].wrapping_add(f);
        h[6] = h[6].wrapping_add(g);
        h[7] = h[7].wrapping_add(hh);
    }

    let mut out = [0u8; 32];
    for (i, word) in h.iter().enumerate() {
        out[i * 4..i * 4 + 4].copy_from_slice(&word.to_be_bytes());
    }
    out
}

pub fn sha256_hex(data: &[u8]) -> String {
    let d = sha256(data);
    let mut s = String::with_capacity(64);
    for b in d {
        use std::fmt::Write;
        let _ = write!(s, "{:02x}", b);
    }
    s
}

// ============================================================================
// Direct In-Process Datom EAVT/AEVT Store + Datalog Join Engine (Zero NIF!)
// ============================================================================

#[derive(Clone)]
pub struct Datom {
    pub e: u64,
    pub a: AtomId,
    pub v: Value,
    pub tx: u64,
}

pub struct DatomStore {
    pub datoms: Vec<Datom>,
    /// AEVT index: attribute -> list of (entity, value) directly holding 8-byte Values!
    pub aevt: HashMap<AtomId, Vec<(u64, Value)>>,
    /// EAVT index: entity -> list of (attribute, value)
    pub eavt: HashMap<u64, Vec<(AtomId, Value)>>,
    pub next_tx: u64,
}

impl DatomStore {
    pub fn new() -> Self {
        Self {
            datoms: Vec::with_capacity(65536),
            aevt: HashMap::with_capacity(64),
            eavt: HashMap::with_capacity(16384),
            next_tx: 1,
        }
    }

    pub fn transact(&mut self, facts: &[(u64, AtomId, Value)]) -> u64 {
        let tx = self.next_tx;
        self.next_tx += 1;
        for (e, a, v) in facts {
            self.datoms.push(Datom {
                e: *e,
                a: *a,
                v: v.clone(),
                tx,
            });
            self.aevt.entry(*a).or_default().push((*e, v.clone()));
            self.eavt.entry(*e).or_default().push((*a, v.clone()));
        }
        tx
    }

    /// 2-way relational join: `[:find ?e ?v2 :where [?e a1 v1] [?e a2 ?v2]]`
    /// Zero ETF serialization, zero NIF boundary copy—operates directly on 8-byte NaN-boxed Values!
    pub fn query_join_eq(&self, a1: AtomId, v1: &Value, a2: AtomId) -> Vec<(u64, Value)> {
        let Some(rows1) = self.aevt.get(&a1) else {
            return Vec::new();
        };
        let mut results = Vec::new();
        for (e, val) in rows1 {
            if val == v1 {
                if let Some(erows) = self.eavt.get(e) {
                    for (attr, v2) in erows {
                        if *attr == a2 {
                            results.push((*e, v2.clone()));
                        }
                    }
                }
            }
        }
        results
    }
}

pub struct DatomBenchResult {
    pub fact_count: usize,
    pub transact_ms: f64,
    pub join_hits: usize,
    pub join_us: f64,
}

pub fn run_datom_inprocess_bench() -> DatomBenchResult {
    let mut store = DatomStore::new();
    let a_kind = intern_atom("node/kind");
    let a_pure = intern_atom("fn/pure");
    let a_cost = intern_atom("fn/nodes");
    let k_fn = Value::keyword("defn");
    let v_true = Value::bool(true);

    // Transact 60,000 datoms (20,000 code-index entities: kind, pure?, node-count)
    let mut batch = Vec::with_capacity(60_000);
    for e in 0..20_000u64 {
        batch.push((e, a_kind, k_fn.clone()));
        batch.push((e, a_pure, Value::bool(e % 5 == 0)));
        batch.push((e, a_cost, Value::int((e % 256) as i64)));
    }
    let t0 = Instant::now();
    store.transact(&batch);
    let transact_ms = t0.elapsed().as_secs_f64() * 1000.0;

    // Warmup & time Datalog join: find all pure functions and their node counts (4,000 matches)
    let mut hits = 0usize;
    let mut times = Vec::with_capacity(21);
    for _ in 0..21 {
        let q0 = Instant::now();
        let res = store.query_join_eq(a_pure, &v_true, a_cost);
        times.push(q0.elapsed().as_secs_f64() * 1e6);
        hits = res.len();
    }
    times.sort_by(|a, b| a.partial_cmp(b).unwrap());
    DatomBenchResult {
        fact_count: store.datoms.len(),
        transact_ms,
        join_hits: hits,
        join_us: times[times.len() / 2],
    }
}

// ============================================================================
// Horizon 3: Content-Addressed Incremental Compiler Cache
// ============================================================================

pub struct IncrementalResult {
    pub total_units: usize,
    pub cold_compiled: usize,
    pub cold_ms: f64,
    pub warm_compiled: usize,
    pub warm_ms: f64,
    pub body_edit_compiled: usize,
    pub body_edit_ms: f64,
}

pub fn run_incremental_cache_bench(sources: &[(String, Vec<u8>)]) -> IncrementalResult {
    let mut cache: HashMap<[u8; 32], Vec<u8>> = HashMap::with_capacity(sources.len());
    let mut r_arena = ReaderArena::new();
    let mut a_arena = AnfArena::new();
    let mut core = CoreEmitter::new();

    let mut run_pass = |srcs: &[(String, Vec<u8>)], cache: &mut HashMap<[u8; 32], Vec<u8>>| -> (usize, f64) {
        let t0 = Instant::now();
        let mut compiled = 0usize;
        for (_, bytes) in srcs {
            let key = sha256(bytes);
            if cache.contains_key(&key) {
                continue;
            }
            r_arena.reset();
            a_arena.reset();
            if let Ok(forms) = Reader::read_all(bytes, &mut r_arena) {
                let unit = Compiler::compile_unit(bytes, &r_arena, &forms, &mut a_arena);
                let _ = FactTable::analyze_and_optimize(&mut a_arena, &unit.defs);
                let _ = core.emit_unit(&a_arena, &unit);
                cache.insert(key, core.buf.clone());
                compiled += 1;
            }
        }
        (compiled, t0.elapsed().as_secs_f64() * 1000.0)
    };

    // Pass 1: Cold build (all units compiled & cached by SHA-256)
    let (cold_compiled, cold_ms) = run_pass(sources, &mut cache);
    // Pass 2: Unchanged check (0 units compiled!)
    let (warm_compiled, warm_ms) = run_pass(sources, &mut cache);
    // Pass 3: Single body edit to 1 unit (only that 1 unit compiles!)
    let mut edited = sources.to_vec();
    if let Some((_, ref mut b)) = edited.first_mut() {
        b.extend_from_slice(b"\n(defn __inc_probe__ [x] (+ x 1))\n");
    }
    let (body_edit_compiled, body_edit_ms) = run_pass(&edited, &mut cache);

    IncrementalResult {
        total_units: sources.len(),
        cold_compiled,
        cold_ms,
        warm_compiled,
        warm_ms,
        body_edit_compiled,
        body_edit_ms,
    }
}
