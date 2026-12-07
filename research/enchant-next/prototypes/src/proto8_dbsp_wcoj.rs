#![allow(dead_code)]
//! Prototype 8: DBSP Incremental Z-Set View Maintenance (O(|delta|))
//! + Worst-Case Optimal Join (Leapfrog Triejoin / Generic Join) vs Pairwise Hash Join!

use std::collections::{BTreeMap, HashMap, HashSet};
use std::hint::black_box;
use std::time::Instant;

// ============================================================================
// 8A: DBSP Z-Sets (Abelian Group of Weighted Tuples) & Bilinear Incremental Join+Sum
// ============================================================================

/// Z-Set: maps tuple -> integer weight (+1 insert, -1 retract, 0 absent).
type ZSet<K> = HashMap<K, i64>;

#[inline]
fn zset_add<K: Eq + std::hash::Hash + Copy>(z: &mut ZSet<K>, k: K, w: i64) {
    if w == 0 {
        return;
    }
    let e = z.entry(k).or_insert(0);
    *e += w;
    if *e == 0 {
        z.remove(&k);
    }
}

/// Full O(N) recomputation baseline: Join Orders(cust_id, amount) with Customers(cust_id, region)
/// and sum `amount` per `region`.
fn recompute_region_totals(
    orders: &ZSet<(u32, u32, i64)>, // (order_id, cust_id, amount)
    cust_region: &HashMap<u32, u16>,
) -> HashMap<u16, i64> {
    let mut totals: HashMap<u16, i64> = HashMap::new();
    for (&(_, cid, amt), &w) in orders {
        if let Some(&reg) = cust_region.get(&cid) {
            *totals.entry(reg).or_insert(0) += amt * w;
        }
    }
    totals
}

/// DBSP Bilinear Incremental View Maintainer:
///   Δ(Orders ⋈ Customers) = (ΔOrders ⋈ Customers) + (Orders ⋈ ΔCustomers) + (ΔOrders ⋈ ΔCustomers)
/// Processes each Z-Set delta in strictly O(|Δ|) time!
struct DbspJoinSumView {
    orders_by_cust: HashMap<u32, HashMap<(u32, i64), i64>>,
    cust_region: HashMap<u32, u16>,
    region_totals: HashMap<u16, i64>,
}

impl DbspJoinSumView {
    fn new(
        init_orders: &ZSet<(u32, u32, i64)>,
        init_custs: &HashMap<u32, u16>,
    ) -> Self {
        let mut orders_by_cust: HashMap<u32, HashMap<(u32, i64), i64>> = HashMap::new();
        let mut region_totals: HashMap<u16, i64> = HashMap::new();
        for (&(oid, cid, amt), &w) in init_orders {
            *orders_by_cust.entry(cid).or_default().entry((oid, amt)).or_insert(0) += w;
            if let Some(&reg) = init_custs.get(&cid) {
                *region_totals.entry(reg).or_insert(0) += amt * w;
            }
        }
        Self {
            orders_by_cust,
            cust_region: init_custs.clone(),
            region_totals,
        }
    }

    /// Apply a single Order Z-Set delta `(order_id, cust_id, amount, weight)` in O(1)!
    #[inline]
    fn apply_order_delta(&mut self, oid: u32, cid: u32, amt: i64, w: i64) {
        let map = self.orders_by_cust.entry(cid).or_default();
        let e = map.entry((oid, amt)).or_insert(0);
        *e += w;
        if *e == 0 {
            map.remove(&(oid, amt));
        }
        if let Some(&reg) = self.cust_region.get(&cid) {
            *self.region_totals.entry(reg).or_insert(0) += amt * w;
        }
    }

    /// Apply a Customer region change (retract old region, insert new region) in O(orders_of_cust)!
    fn apply_customer_move(&mut self, cid: u32, new_reg: u16) {
        let old_reg = self.cust_region.insert(cid, new_reg);
        if let Some(ords) = self.orders_by_cust.get(&cid) {
            let cust_sum: i64 = ords.iter().map(|(&(_, amt), &w)| amt * w).sum();
            if let Some(old) = old_reg {
                *self.region_totals.entry(old).or_insert(0) -= cust_sum;
            }
            *self.region_totals.entry(new_reg).or_insert(0) += cust_sum;
        }
    }
}

// ============================================================================
// 8B: Worst-Case Optimal Join (Leapfrog Triejoin) vs Pairwise Hash Join
//     Query: Triangles T(a, b, c) :- E(a, b), E(b, c), E(a, c)
//     Adversarial Graph: Large star/hub (causes O(N^2) intermediate blowup in
//     pairwise join!) + small cliques (true triangles << pairwise intermediates!)
// ============================================================================

/// Pairwise join baseline: first compute P(a, b, c) = E(a, b) ⋈ E(b, c), then filter by E(a, c).
/// On a hub node with degree D, `E(a, b) ⋈ E(b, c)` explodes to D^2 intermediate tuples!
fn triangles_pairwise(edges: &[(u32, u32)]) -> (usize, usize /* intermediate_tuples */) {
    let mut adj: HashMap<u32, Vec<u32>> = HashMap::new();
    let mut edge_set: HashSet<(u32, u32)> = HashSet::with_capacity(edges.len() * 2);
    for &(u, v) in edges {
        adj.entry(u).or_default().push(v);
        edge_set.insert((u, v));
    }
    let mut intermediates = 0usize;
    let mut count = 0usize;
    for &(a, b) in edges {
        if let Some(cs) = adj.get(&b) {
            for &c in cs {
                intermediates += 1;
                if edge_set.contains(&(a, c)) {
                    count += 1;
                }
            }
        }
    }
    (count, intermediates)
}

/// Sorted-slice leapfrog intersection (O(min(|A|, |B|) * log(max/min)) — AGM Worst-Case Optimal!).
#[inline]
fn leapfrog_intersect_count(a: &[u32], b: &[u32]) -> usize {
    let (small, large) = if a.len() <= b.len() { (a, b) } else { (b, a) };
    if small.is_empty() || large.is_empty() {
        return 0;
    }
    let mut count = 0usize;
    let mut lo = 0usize;
    let hi = large.len();
    for &x in small {
        // Galloping / binary search from `lo` in `large[lo..hi]`
        if lo >= hi {
            break;
        }
        if large[lo] == x {
            count += 1;
            lo += 1;
            continue;
        }
        if large[lo] > x {
            continue;
        }
        // Exponential gallop
        let mut step = 1usize;
        let mut bound = lo + 1;
        while bound < hi && large[bound] < x {
            lo = bound;
            step <<= 1;
            bound = (lo + step).min(hi);
        }
        match large[lo..(bound + 1).min(hi)].binary_search(&x) {
            Ok(pos) => {
                count += 1;
                lo = lo + pos + 1;
            }
            Err(pos) => {
                lo = lo + pos;
            }
        }
    }
    count
}

/// Worst-Case Optimal Generic/Leapfrog Join for Triangles:
/// Variable order (a -> b -> c) intersects sorted adjacency tries `adj[a] ∩ adj[b]` directly,
/// NEVER materializing non-triangle (a, b, c) pairs!
fn triangles_wcoj(edges: &[(u32, u32)]) -> usize {
    let mut trie: BTreeMap<u32, Vec<u32>> = BTreeMap::new();
    for &(u, v) in edges {
        trie.entry(u).or_default().push(v);
    }
    for vs in trie.values_mut() {
        vs.sort_unstable();
        vs.dedup();
    }
    let mut count = 0usize;
    for (&a, a_nbrs) in &trie {
        for &b in a_nbrs {
            if let Some(b_nbrs) = trie.get(&b) {
                count += leapfrog_intersect_count(a_nbrs, b_nbrs);
            }
        }
        black_box(a);
    }
    count
}

// ============================================================================
// Prototype 8 Report & Runner
// ============================================================================

pub struct Proto8Report {
    pub dbsp_full_recompute_ms: f64,
    pub dbsp_incremental_ms: f64,
    pub dbsp_speedup: f64,
    pub dbsp_exact: bool,
    pub wcoj_pairwise_ms: f64,
    pub wcoj_leapfrog_ms: f64,
    pub wcoj_speedup: f64,
    pub wcoj_pairwise_intermediates: usize,
    pub wcoj_triangles_exact: usize,
}

pub fn run_proto8() -> Proto8Report {
    println!("\n=== [PROTO 8] DBSP Incremental Z-Sets & Worst-Case Optimal Join (Leapfrog Triejoin) ===");

    // --- Exp 8A: 50,000 Orders ⋈ 5,000 Customers -> Sum per Region, 200 live deltas ---
    let n_orders = 50_000u32;
    let n_custs = 5_000u32;
    let mut orders: ZSet<(u32, u32, i64)> = HashMap::with_capacity(n_orders as usize);
    let mut custs: HashMap<u32, u16> = HashMap::with_capacity(n_custs as usize);
    for c in 0..n_custs {
        custs.insert(c, (c % 16) as u16);
    }
    for o in 0..n_orders {
        zset_add(&mut orders, (o, o % n_custs, ((o * 17) % 1000) as i64 + 1), 1);
    }

    let mut dbsp = DbspJoinSumView::new(&orders, &custs);
    let mut orders_full = orders.clone();
    let mut custs_full = custs.clone();

    let n_deltas = 200u32;
    // Measure full O(N) recompute after each of 200 deltas
    let t0 = Instant::now();
    let mut last_full = HashMap::new();
    for d in 0..n_deltas {
        let oid = n_orders + d;
        let cid = d % n_custs;
        let amt = (d as i64 + 1) * 10;
        zset_add(&mut orders_full, (oid, cid, amt), 1);
        if d % 20 == 0 {
            custs_full.insert(cid, ((cid + 3) % 16) as u16);
        }
        last_full = recompute_region_totals(&orders_full, &custs_full);
    }
    let dbsp_full_recompute_ms = t0.elapsed().as_secs_f64() * 1000.0;

    // Measure O(|delta|) DBSP incremental view maintenance over exact same 200 deltas!
    let t0 = Instant::now();
    for d in 0..n_deltas {
        let oid = n_orders + d;
        let cid = d % n_custs;
        let amt = (d as i64 + 1) * 10;
        dbsp.apply_order_delta(oid, cid, amt, 1);
        if d % 20 == 0 {
            dbsp.apply_customer_move(cid, ((cid + 3) % 16) as u16);
        }
    }
    let dbsp_incremental_ms = t0.elapsed().as_secs_f64() * 1000.0;
    let dbsp_exact = dbsp.region_totals == last_full;
    assert!(dbsp_exact, "DBSP view mismatch vs full recompute!");
    let dbsp_speedup = dbsp_full_recompute_ms / dbsp_incremental_ms.max(1e-6);

    // --- Exp 8B: Adversarial Hub/Star + Clique Graph (Pairwise Blowup vs AGM WCOJ) ---
    // 200 hubs each point to hub 0, and hub 0 points to 2,500 leaves (500,000 pairwise paths!)
    // plus 40 small cliques of size 6 (real triangles).
    let mut edges: Vec<(u32, u32)> = Vec::new();
    for a in 1..=200u32 {
        edges.push((a, 0)); // a -> 0
    }
    for c in 1000..3500u32 {
        edges.push((0, c)); // 0 -> c (creates 200 * 2500 = 500,000 dead-end intermediates for pairwise!)
    }
    // Add 40 cliques of size 6 (each directed a<b<c has C(6,3)=20 triangles -> 800 triangles)
    for k in 0..40u32 {
        let base = 10_000 + k * 10;
        for i in 0..6u32 {
            for j in (i + 1)..6u32 {
                edges.push((base + i, base + j));
            }
        }
    }

    let t0 = Instant::now();
    let (tri_pw, intermediates) = triangles_pairwise(black_box(&edges));
    let wcoj_pairwise_ms = t0.elapsed().as_secs_f64() * 1000.0;

    let t0 = Instant::now();
    let tri_wcoj = triangles_wcoj(black_box(&edges));
    let wcoj_leapfrog_ms = t0.elapsed().as_secs_f64() * 1000.0;
    assert_eq!(tri_pw, tri_wcoj, "WCOJ triangle count mismatch!");
    let wcoj_speedup = wcoj_pairwise_ms / wcoj_leapfrog_ms.max(1e-6);

    println!(
        "  [8A] DBSP 50K-Row Join+Sum (200 deltas): FullRecompute={:.2} ms | DBSP-ZSet={:.4} ms ({:.0}x FASTER, bit-exact={})",
        dbsp_full_recompute_ms, dbsp_incremental_ms, dbsp_speedup, dbsp_exact
    );
    println!(
        "  [8B] Cyclic Triangle Join: PairwiseHash={:.2} ms ({} intermediates!) | Leapfrog-WCOJ={:.3} ms ({:.1}x faster, triangles={})",
        wcoj_pairwise_ms, intermediates, wcoj_leapfrog_ms, wcoj_speedup, tri_wcoj
    );

    Proto8Report {
        dbsp_full_recompute_ms,
        dbsp_incremental_ms,
        dbsp_speedup,
        dbsp_exact,
        wcoj_pairwise_ms,
        wcoj_leapfrog_ms,
        wcoj_speedup,
        wcoj_pairwise_intermediates: intermediates,
        wcoj_triangles_exact: tri_wcoj,
    }
}
