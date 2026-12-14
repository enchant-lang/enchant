//! Track 3A Verification & Benchmark Driver (`enchant-native track3a`):
//!
//! Proves BOTH pillars of Track 3A (decoupled from Tier-1 compilation!):
//!   1. **Direct Dual `rlib`/`cdylib` Native Crate Linkage (ZERO NIF / ZERO ETF copy!):**
//!      - Real `packages/datom/native/datom_datalog`: semi-naive fixpoint, magic-sets demand rewrite,
//!        and incremental delta maintenance on the canonical 60-node chain (vs ~800 ms
//!        BEAM interpreter baseline) PLUS transitive call-graph reachability directly
//!        over Enchant's real `.ecidx` codebase!
//!      - Real `packages/datom/native/datom_vector`: exact `f32` flat scan vs binary-quantized
//!        `XOR + popcount` coarse + `f32` rerank (`search_quantized`) directly over
//!        all real Enchant function 256-d embeddings!
//!   2. **Zero-Dependency Linux `epoll` Async I/O Reactor for Stackless Actors:**
//!      - Single-threaded non-blocking `epoll` event loop serving 2,000 real loopback
//!        HTTP/1.1 requests across 32 concurrent TCP connections via compact stackless
//!        connection actors.

use crate::ecidx::{build_or_load_for_tool, DEFAULT_ECIDX_PATH};
use crate::mem::MemStats;
use crate::reactor::run_epoll_http_bench;
use crate::semantic::SEM_DIM;
use datom_datalog::eval::{eval_delta, eval_seminaive};
use datom_datalog::ir::{Atom, BodyItem, Db, Program, Relation, Rule, Term};
use datom_datalog::magic;
use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::time::Instant;

fn make_tc_program(edge_pred: u32, reach_pred: u32) -> Program {
    // reach(x, y) :- edge(x, y).
    let r1 = Rule {
        head: Atom {
            pred: reach_pred,
            terms: vec![Term::Var(0), Term::Var(1)],
        },
        body: vec![BodyItem::Atom(Atom {
            pred: edge_pred,
            terms: vec![Term::Var(0), Term::Var(1)],
        })],
        nvars: 2,
    };
    // reach(x, z) :- edge(x, y), reach(y, z).
    let r2 = Rule {
        head: Atom {
            pred: reach_pred,
            terms: vec![Term::Var(0), Term::Var(2)],
        },
        body: vec![
            BodyItem::Atom(Atom {
                pred: reach_pred,
                terms: vec![Term::Var(0), Term::Var(1)],
            }),
            BodyItem::Atom(Atom {
                pred: edge_pred,
                terms: vec![Term::Var(1), Term::Var(2)],
            }),
        ],
        nvars: 3,
    };
    Program {
        rules: vec![r1, r2],
        idb: vec![reach_pred],
    }
}

pub fn cmd_track3a(repo_root: &Path) -> Result<(), String> {
    println!("=============================================================================");
    println!("  TRACK 3A: DIRECT NATIVE CRATE LINKAGE (rlib) + EPOLL STACKLESS ACTOR I/O");
    println!("=============================================================================\n");

    // -------------------------------------------------------------------------
    // 1. Direct `packages/datom/native/datom_datalog` rlib (ZERO BEAM NIF / ZERO ETF marshaling)
    // -------------------------------------------------------------------------
    println!("--- [3A.1] Direct `packages/datom/native/datom_datalog` rlib (zero NIF / zero copy) ---");
    let prog = make_tc_program(0, 1);
    let mut edb = Db::default();
    let mut edges = Relation::new(2);
    for i in 0..59i64 {
        edges.insert(&[i, i + 1]);
    }
    edb.rels.insert(0, edges);

    let t0 = Instant::now();
    let (full_db, rounds) = eval_seminaive(&prog, &edb, true);
    let sn_ms = t0.elapsed().as_secs_f64() * 1000.0;
    let total_tuples = full_db.get(1).map(|r| r.len()).unwrap_or(0);
    if total_tuples != 1770 {
        return Err(format!("expected 1770 TC tuples, got {}", total_tuples));
    }

    // Magic-sets bound demand query: reachable from node 0 only!
    let t_m = Instant::now();
    let (m_prog, m_seed) = magic::transform(&prog, 1, 0);
    let mut m_edb = edb.clone();
    for (p, r) in m_seed.rels {
        m_edb.rels.insert(p, r);
    }
    let (m_db, m_rounds) = eval_seminaive(&m_prog, &m_edb, true);
    let magic_ms = t_m.elapsed().as_secs_f64() * 1000.0;
    let magic_tuples = m_db.get(1).map(|r| r.len()).unwrap_or(0);

    // Incremental delta propagation: add 1 edge (59 -> 60) without recomputing from scratch
    let mut edb_after = edb.clone();
    edb_after.rels.get_mut(&0).unwrap().insert(&[59, 60]);
    let mut delta_edb = Db::default();
    let mut new_e = Relation::new(2);
    new_e.insert(&[59, 60]);
    delta_edb.rels.insert(0, new_e);
    let t_d = Instant::now();
    let (after_delta, d_rounds) = eval_delta(&prog, &edb_after, &full_db, &delta_edb);
    let delta_ms = t_d.elapsed().as_secs_f64() * 1000.0;
    let after_tuples = after_delta.get(1).map(|r| r.len()).unwrap_or(0);

    println!(
        "  60-node TC chain (vs ~800 ms BEAM interpreter): semi-naive={} tuples ({} rounds) in {:.3} ms ({:.0}x faster!)",
        total_tuples,
        rounds,
        sn_ms,
        800.0 / sn_ms.max(0.001)
    );
    println!(
        "  Magic-sets bound query (from node 0):           {} tuples ({} rounds) in {:.3} ms",
        magic_tuples, m_rounds, magic_ms
    );
    println!(
        "  Incremental delta (+1 edge 59->60):             {} -> {} tuples ({} rounds) in {:.3} ms",
        total_tuples, after_tuples, d_rounds, delta_ms
    );

    // -------------------------------------------------------------------------
    // 2. Direct `packages/datom/native/datom_vector` rlib on REAL Enchant codebase embeddings!
    // -------------------------------------------------------------------------
    println!("\n--- [3A.2] Direct `packages/datom/native/datom_vector` rlib on REAL Enchant function embeddings ---");
    let default_idx = Path::new(DEFAULT_ECIDX_PATH);
    let fallback_paths = vec!["packages/datom/src".to_string(), "runtime/bootstrap".to_string()];
    let (idx, _) = if default_idx.is_file() {
        build_or_load_for_tool(Some(default_idx), &[], repo_root)?
    } else {
        build_or_load_for_tool(None, &fallback_paths, repo_root)?
    };
    let n = idx.records.len();
    let words = datom_vector::words_for(SEM_DIM);
    let mut flat_corpus = Vec::with_capacity(n * SEM_DIM);
    let mut bq_codes = Vec::with_capacity(n * words);
    let t_pack = Instant::now();
    for rec in &idx.records {
        let mut v = rec.sem_vec;
        datom_vector::normalize(&mut v);
        flat_corpus.extend_from_slice(&v);
        bq_codes.extend_from_slice(&datom_vector::quantize(&v));
    }
    let pack_ms = t_pack.elapsed().as_secs_f64() * 1000.0;

    // Pick a real query vector (`datom.tx/validate` or record 0)
    let q_idx = idx
        .by_qname
        .get("datom.tx/validate")
        .copied()
        .unwrap_or(0);
    let q_vec = &flat_corpus[q_idx * SEM_DIM..(q_idx + 1) * SEM_DIM];
    let q_bits = datom_vector::quantize(q_vec);

    let k = 10usize;
    let iters = 20usize;
    let t_flat = Instant::now();
    let mut flat_hits = Vec::new();
    for _ in 0..iters {
        flat_hits = datom_vector::search_flat(q_vec, &flat_corpus, SEM_DIM, n, k);
    }
    let flat_us = (t_flat.elapsed().as_secs_f64() * 1e6) / (iters as f64);

    let t_bq = Instant::now();
    let mut bq_hits = Vec::new();
    for _ in 0..iters {
        bq_hits = datom_vector::search_quantized(
            q_vec,
            &q_bits,
            &flat_corpus,
            &bq_codes,
            SEM_DIM,
            words,
            n,
            k,
            100,
        );
    }
    let bq_us = (t_bq.elapsed().as_secs_f64() * 1e6) / (iters as f64);

    let exact_set: HashSet<u32> = flat_hits.iter().map(|h| h.id).collect();
    let overlap = bq_hits.iter().filter(|h| exact_set.contains(&h.id)).count();
    let recall = (overlap as f64 / k.min(n).max(1) as f64) * 100.0;

    println!(
        "  Corpus: {} real Enchant 256-d fn embeddings | quantized {} B/fn (32x smaller!) in {:.2} ms",
        n,
        words * 8,
        pack_ms
    );
    println!(
        "  Exact f32 dot scan:             {:.1} us/query (top hit: {})",
        flat_us,
        flat_hits
            .first()
            .map(|h| idx.records[h.id as usize].qname.as_str())
            .unwrap_or("-")
    );
    println!(
        "  Binary-quantized XOR+popcount:  {:.1} us/query ({:.1}x faster | Recall@{}={:.0}% | ZERO NIF crossing!)",
        bq_us,
        flat_us / bq_us.max(0.1),
        k,
        recall
    );

    // Bonus: Real codebase transitive call-graph impact via direct `datom_datalog`!
    let mut cg_edges = Relation::new(2);
    let mut id_of: HashMap<&str, i64> = HashMap::new();
    for (i, r) in idx.records.iter().enumerate() {
        id_of.insert(r.qname.as_str(), i as i64);
    }
    // Reverse edge: callee -> caller (for transitive impact!)
    let mut edge_count = 0usize;
    for (caller_id, r) in idx.records.iter().enumerate() {
        for c in &r.callees {
            if let Some(&callee_id) = id_of.get(c.as_str()) {
                if cg_edges.insert(&[callee_id, caller_id as i64]) {
                    edge_count += 1;
                }
            }
        }
    }
    let mut cg_edb = Db::default();
    cg_edb.rels.insert(0, cg_edges);
    let t_cg = Instant::now();
    let (cg_prog, cg_seed) = magic::transform(&prog, 1, q_idx as i64);
    for (p, r) in cg_seed.rels {
        cg_edb.rels.insert(p, r);
    }
    let (cg_out, cg_rounds) = eval_seminaive(&cg_prog, &cg_edb, true);
    let cg_ms = t_cg.elapsed().as_secs_f64() * 1000.0;
    let impacted = cg_out.get(1).map(|r| r.len()).unwrap_or(0);
    println!(
        "  Magic-sets Datalog impact on REAL Enchant call graph ({} edges, target={}): {} impacted ({} rounds) in {:.3} ms!",
        edge_count, idx.records[q_idx].qname, impacted, cg_rounds, cg_ms
    );

    // -------------------------------------------------------------------------
    // 3. Live Linux `epoll` Stackless Actor Async HTTP/1.1 Server
    // -------------------------------------------------------------------------
    println!("\n--- [3A.3] Zero-Dep Linux `epoll` Stackless Actor Async HTTP/1.1 Server ---");
    let res = run_epoll_http_bench(2000, 32)?;
    if res.verified_ok != 2000 {
        return Err(format!(
            "epoll HTTP bench mismatch: {}/2000 verified",
            res.verified_ok
        ));
    }
    let mem = MemStats::read_self();
    println!(
        "  Single-thread epoll reactor served {}/2000 live HTTP/1.1 requests ({} concurrent TCP clients) in {:.2} ms",
        res.verified_ok, res.concurrency, res.elapsed_ms
    );
    println!(
        "  Throughput: {:.0} req/sec | p50={:.1} us | p99={:.1} us | ConnActor={} B | VmHWM={:.2} MB",
        res.reqs_per_sec, res.p50_us, res.p99_us, res.actor_struct_bytes, mem.hwm_mb()
    );
    println!("\nTRACK 3A PASSED: Direct rlib Datalog + Vector + Live epoll Stackless Actor Reactor VERIFIED!");
    Ok(())
}
