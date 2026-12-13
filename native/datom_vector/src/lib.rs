//! Native vector kernels over packed float and sign-bit arrays.
//! Enable the hnsw feature for a resident approximate-neighbor index.

/// Number of `u64` words needed to hold `dim` sign bits.
#[inline]
pub fn words_for(dim: usize) -> usize {
    dim.div_ceil(64)
}

/// L2-normalise in place. After this, `dot(a, b)` == cosine similarity.
///
/// A zero vector is left as zeros (its norm is 0); it will simply never be
/// anyone's nearest neighbour, which is the right behaviour for "no signal".
pub fn normalize(v: &mut [f32]) {
    let mut sum = 0.0f32;
    for &x in v.iter() {
        sum += x * x;
    }
    // `sum` is finite and > 0 for any real embedding. A non-finite sum (an Inf
    // or NaN slipped in) or a zero sum would make the scale Inf/NaN and poison
    // every later dot product — and `partial_cmp` treats NaN as equal, so the
    // ranking would go arbitrary rather than loud. Guard it: only scale when
    // the norm is a finite positive number.
    if sum.is_finite() && sum > 0.0 {
        let inv = 1.0 / sum.sqrt();
        for x in v.iter_mut() {
            *x *= inv;
        }
    }
}

/// Pack the SIGNS of `v` into a bit string: bit i set iff `v[i] > 0`.
///
/// This is the binary quantisation. The threshold is 0 because a normalised
/// embedding is centred near the origin; a per-dimension mean would be a touch
/// more accurate but would make the code depend on the corpus, and the rerank
/// step recovers the difference anyway.
pub fn quantize(v: &[f32]) -> Vec<u64> {
    let mut bits = vec![0u64; words_for(v.len())];
    for (i, &x) in v.iter().enumerate() {
        if x > 0.0 {
            bits[i >> 6] |= 1u64 << (i & 63);
        }
    }
    bits
}

/// Hamming distance between two packed bit strings: how many dimensions
/// disagree in sign. Smaller = more similar. This is the whole hot loop of the
/// coarse pass — `xor` then `count_ones`, which lowers to a POPCNT.
#[inline]
pub fn hamming(a: &[u64], b: &[u64]) -> u32 {
    let mut d = 0u32;
    for i in 0..a.len() {
        d += (a[i] ^ b[i]).count_ones();
    }
    d
}

/// Exact cosine similarity for normalised vectors (a plain dot product).
/// Larger = more similar — the opposite polarity to Hamming, on purpose: the
/// coarse pass minimises a distance, the fine pass maximises a similarity.
#[inline]
pub fn dot(a: &[f32], b: &[f32]) -> f32 {
    let mut s = 0.0f32;
    for i in 0..a.len() {
        s += a[i] * b[i];
    }
    s
}

/// A scored hit: the row index into the corpus and its similarity.
#[derive(Clone, Copy, Debug)]
pub struct Hit {
    pub id: u32,
    pub score: f32,
}

/// Exact brute-force search: dot the query against every vector, keep the top
/// `k`. This is the correctness ORACLE the quantised path is measured against,
/// and it is itself a perfectly good method up to ~1M vectors.
///
/// `corpus` is row-major: `n` vectors of `dim` f32s laid end to end.
pub fn search_flat(query: &[f32], corpus: &[f32], dim: usize, n: usize, k: usize) -> Vec<Hit> {
    let mut hits: Vec<Hit> = Vec::with_capacity(n);
    for i in 0..n {
        let row = &corpus[i * dim..(i + 1) * dim];
        hits.push(Hit {
            id: i as u32,
            score: dot(query, row),
        });
    }
    top_k_by_score(&mut hits, k);
    hits
}

/// Binary-quantised search with exact rerank: the recommended path.
///
///   1. Hamming-scan the packed codes (cheap) → keep the `rerank` closest.
///   2. Re-score ONLY those on the exact f32 vectors (accurate) → top `k`.
///
/// `rerank` trades accuracy for cost: larger recovers more of brute force's
/// recall at the price of more f32 dots. `rerank == k` is fastest and loosest;
/// `rerank` ≈ 10·k is the usual sweet spot.
pub fn search_quantized(
    query: &[f32],
    query_bits: &[u64],
    corpus: &[f32],
    codes: &[u64],
    dim: usize,
    words: usize,
    n: usize,
    k: usize,
    rerank: usize,
) -> Vec<Hit> {
    if n == 0 {
        return Vec::new();
    }
    // Coarse pass: Hamming against every code. We keep (id, distance) and take
    // the `rerank` smallest distances.
    let mut coarse: Vec<(u32, u32)> = Vec::with_capacity(n);
    for i in 0..n {
        let code = &codes[i * words..(i + 1) * words];
        coarse.push((i as u32, hamming(query_bits, code)));
    }
    // The coarse set must be at least `k` wide or the fine pass cannot return k
    // hits; widen `rerank` up to k, and never exceed n. `m >= 1` here because
    // n > 0 (guarded above), so the `m - 1` select index cannot underflow.
    let m = rerank.max(k).min(n).max(1);
    // partial selection of the m smallest by distance
    coarse.select_nth_unstable_by(m - 1, |a, b| a.1.cmp(&b.1));
    coarse.truncate(m);

    // Fine pass: exact dot on just those m candidates.
    let mut hits: Vec<Hit> = coarse
        .iter()
        .map(|&(id, _)| {
            let row = &corpus[id as usize * dim..(id as usize + 1) * dim];
            Hit {
                id,
                score: dot(query, row),
            }
        })
        .collect();
    top_k_by_score(&mut hits, k);
    hits
}

/// Sort `hits` descending by score and truncate to `k`. A partial select would
/// be marginally faster, but `k` is tiny (≤ a few hundred) so a full sort of
/// the already-small candidate set is not worth the subtlety.
fn top_k_by_score(hits: &mut Vec<Hit>, k: usize) {
    hits.sort_unstable_by(|a, b| b.score.partial_cmp(&a.score).unwrap_or(std::cmp::Ordering::Equal));
    hits.truncate(k);
}

// ─────────────────────────────────────────────────────────────────────────
// NIF surface
//
// These are the BEAM entry points. They are deliberately PURE with respect to
// the database: none of them opens a store or knows a key encoding. The datalog
// layer scans the current embedding datoms (its own basis-aware job) and hands
// the corpus down as packed bytes; the NIF does only vector math and returns
// the k nearest. This is PLAN-039's step-1 rule — the numeric NIF stays
// trivially testable and the DB semantics stay in one place, in beam-lisp.
//
// On-disk vector format (LANE-VECTOR body): each vector is `dim` little-endian
// f32s, and stored NORMALISED so a dot product is a cosine similarity. f32 (not
// f64) because an embedding's precision is far below 23 mantissa bits and half
// the bytes means half the scan — the same reasoning that makes the packed
// value slot fixed-width.

/// Read `dim` little-endian f32s out of a byte slice into an f64 vector (the
/// BEAM's only float type). Returns None if the length is wrong.
pub fn unpack_f32(bytes: &[u8], dim: usize) -> Option<Vec<f32>> {
    if bytes.len() != dim * 4 {
        return None;
    }
    let mut v = vec![0.0f32; dim];
    for i in 0..dim {
        let mut a = [0u8; 4];
        a.copy_from_slice(&bytes[i * 4..i * 4 + 4]);
        v[i] = f32::from_le_bytes(a);
    }
    Some(v)
}

pub fn pack_f32(v: &[f32]) -> Vec<u8> {
    let mut out = Vec::with_capacity(v.len() * 4);
    for &x in v {
        out.extend_from_slice(&x.to_le_bytes());
    }
    out
}

#[cfg(feature = "hnsw")]
pub mod hnsw;

#[cfg(test)]
mod bench {
    use super::*;
    use std::time::Instant;

    struct Rng(u64);
    impl Rng {
        fn next_u64(&mut self) -> u64 {
            let mut x = self.0;
            x ^= x >> 12;
            x ^= x << 25;
            x ^= x >> 27;
            self.0 = x;
            x.wrapping_mul(0x2545F4914F6CDD1D)
        }
        fn unit(&mut self) -> f32 {
            (self.next_u64() as f64 / u64::MAX as f64) as f32
        }
        fn gaussian(&mut self) -> f32 {
            let mut s = 0.0f32;
            for _ in 0..4 {
                s += self.unit();
            }
            s - 2.0
        }
    }

    /// A clustered corpus with MANY small clusters and a continuous spread, so
    /// neighbourhoods have a real distance gradient rather than hundreds of
    /// identical twins. `c` large + moderate noise models a text-embedding
    /// manifold; the earlier 200-balanced-cluster generator produced huge
    /// Hamming tie-bands (every cluster member equidistant) that made recall a
    /// measurement of the GENERATOR, not the method.
    fn build_clustered(n: usize, dim: usize, c: usize, noise: f32, seed: u64) -> (Vec<f32>, Vec<u64>) {
        let words = words_for(dim);
        let mut rng = Rng(seed);
        let mut centroids = vec![0.0f32; c * dim];
        for j in 0..c {
            let row = &mut centroids[j * dim..(j + 1) * dim];
            for x in row.iter_mut() {
                *x = rng.gaussian();
            }
            normalize(row);
        }
        let mut corpus = vec![0.0f32; n * dim];
        let mut codes = vec![0u64; n * words];
        for i in 0..n {
            // pseudo-random cluster assignment + per-vector noise scale, so
            // members spread out at varying radii (a gradient, not a shell).
            let cl = (rng.next_u64() as usize) % c;
            let cen = &centroids[cl * dim..(cl + 1) * dim];
            let scale = noise * (0.3 + rng.unit());
            let row = &mut corpus[i * dim..(i + 1) * dim];
            for (d, x) in row.iter_mut().enumerate() {
                *x = cen[d] + scale * rng.gaussian();
            }
            normalize(row);
            let bits = quantize(row);
            codes[i * words..(i + 1) * words].copy_from_slice(&bits);
        }
        (corpus, codes)
    }

    fn recall(exact: &[Hit], approx: &[Hit]) -> f32 {
        let truth: std::collections::HashSet<u32> = exact.iter().map(|h| h.id).collect();
        let found = approx.iter().filter(|h| truth.contains(&h.id)).count();
        found as f32 / exact.len() as f32
    }

    #[test]
    fn bench_similarity_kernel() {
        let dim = 768usize;
        let words = words_for(dim);
        let k = 10usize;

        println!("\n=== similarity kernel benchmark (dim={dim}, k={k}) ===");
        println!("clustered corpus: c=N/50 centroids, graded noise (continuous manifold)");
        println!("query = held-out corpus vectors (leave-one-out); rerank scales ~N/250\n");
        println!(
            "{:>9} | {:>10} | {:>11} | {:>13} | {:>6}",
            "N", "flat f32", "coarse-only", "quant+rerank", "recall"
        );

        for &n in &[10_000usize, 100_000, 1_000_000] {
            let c = (n / 50).max(1);
            let (corpus, codes) = build_clustered(n, dim, c, 0.6, 0x9E3779B97F4A7C15);

            // TIMING is measured on one representative query, repeated. RECALL is
            // AVERAGED over many distinct leave-one-out queries: at k=10 a single
            // query only resolves recall to 10% steps with large variance, which
            // measures luck, not the method. The mean over 200 queries is the
            // honest accuracy figure.
            let qid = 12345usize % n;
            let query = corpus[qid * dim..(qid + 1) * dim].to_vec();
            let query_bits = quantize(&query);
            // rerank scales with the corpus (~0.4% of N, floor 200): the coarse
            // pass is so cheap that widening the candidate set to HOLD recall as
            // N grows costs almost nothing, which is the whole point of the knob.
            let rerank = (n / 250).max(200);

            let reps = if n >= 1_000_000 { 3 } else { 20 };

            let t0 = Instant::now();
            let mut _exact = Vec::new();
            for _ in 0..reps {
                _exact = search_flat(&query, &corpus, dim, n, k + 1);
            }
            let flat_ms = t0.elapsed().as_secs_f64() * 1000.0 / reps as f64;

            let t1 = Instant::now();
            let mut sink = 0u32;
            for _ in 0..reps {
                for i in 0..n {
                    sink = sink.wrapping_add(hamming(&query_bits, &codes[i * words..(i + 1) * words]));
                }
            }
            let coarse_ms = t1.elapsed().as_secs_f64() * 1000.0 / reps as f64;
            assert!(sink != 0 || n == 0);

            let t2 = Instant::now();
            for _ in 0..reps {
                let _ = search_quantized(&query, &query_bits, &corpus, &codes, dim, words, n, k + 1, rerank);
            }
            let quant_ms = t2.elapsed().as_secs_f64() * 1000.0 / reps as f64;

            // averaged recall over many leave-one-out queries (bounded sample so
            // the 1M oracle sweep stays under a minute)
            let nq = if n >= 1_000_000 { 40 } else { 200 };
            let mut racc = 0.0f32;
            for t in 0..nq {
                let id = (t * 4099 + 17) % n; // stride the corpus deterministically
                let q = corpus[id * dim..(id + 1) * dim].to_vec();
                let qb = quantize(&q);
                let mut ex = search_flat(&q, &corpus, dim, n, k + 1);
                ex.retain(|h| h.id as usize != id);
                ex.truncate(k);
                let mut ap = search_quantized(&q, &qb, &corpus, &codes, dim, words, n, k + 1, rerank);
                ap.retain(|h| h.id as usize != id);
                ap.truncate(k);
                racc += recall(&ex, &ap);
            }
            let r = racc / nq as f32;
            println!(
                "{:>9} | {:>8.3}ms | {:>9.3}ms | {:>11.3}ms | {:>5.0}%",
                n, flat_ms, coarse_ms, quant_ms, r * 100.0
            );
        }

        println!("\nrerank sweep (N=100000): recall vs cost");
        println!("{:>8} | {:>12} | {:>6}", "rerank", "quant+rerank", "recall");
        {
            let n = 100_000usize;
            let c = n / 50;
            let (corpus, codes) = build_clustered(n, dim, c, 0.6, 0x9E3779B97F4A7C15);
            let qid = 12345usize % n;
            let query = corpus[qid * dim..(qid + 1) * dim].to_vec();
            let query_bits = quantize(&query);
            let mut exact = search_flat(&query, &corpus, dim, n, k + 1);
            exact.retain(|h| h.id as usize != qid);
            exact.truncate(k);
            for &rerank in &[50usize, 100, 200, 500, 1000] {
                let t = Instant::now();
                let mut approx = Vec::new();
                for _ in 0..20 {
                    approx = search_quantized(&query, &query_bits, &corpus, &codes, dim, words, n, k + 1, rerank);
                }
                let ms = t.elapsed().as_secs_f64() * 1000.0 / 20.0;
                approx.retain(|h| h.id as usize != qid);
                approx.truncate(k);
                let r = recall(&exact, &approx);
                println!("{:>8} | {:>10.3}ms | {:>5.0}%", rerank, ms, r * 100.0);
            }
        }
        println!("=== end benchmark ===\n");
    }
}
