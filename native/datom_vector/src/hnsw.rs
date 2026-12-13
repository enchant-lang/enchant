//! Resident nearest-neighbor index with tombstone filtering.
use std::sync::Arc;
type IndexResult<T> = Result<T, String>;

use hnsw_rs::prelude::*;
use std::collections::{HashMap, HashSet};
use std::sync::Mutex;

use crate::{normalize, pack_f32, unpack_f32};

/// The resident index. `inner` is internally concurrent (insert and search
/// take `&self`); the Mutex guards only the entity↔point bookkeeping, so a
/// search holds the lock for its filter-set lookup, never for graph mutation.
pub struct HnswIndex {
    dim: usize,
    ef_search: usize,
    inner: Hnsw<'static, f32, DistCosine>,
    book: Mutex<Book>,
}

pub struct Book {
    /// entity id → point id (live entries only)
    by_eid: HashMap<i64, usize>,
    /// point id → entity id (append-only; tombstoned entries stay)
    eids: Vec<i64>,
    /// point ids removed from the live set — filtered out of every search
    tombstoned: HashSet<usize>,
}

fn err_str(msg: impl std::fmt::Display) -> String {
    msg.to_string()
}

/// `hnsw_new(dim, m, ef_construction, ef_search, max_elements)` → index resource.
///
/// `m` is clamped to hnsw_rs's hard ceiling (256) because the library EXITS
/// THE PROCESS over it rather than erroring — an exit inside a NIF takes the
/// whole VM down, so we refuse first.
pub fn hnsw_new(
    dim: usize,
    m: usize,
    ef_construction: usize,
    ef_search: usize,
    max_elements: usize,
) -> IndexResult<Arc<HnswIndex>> {
    if dim == 0 {
        return Err(err_str("dim must be positive"));
    }
    if m > 256 {
        return Err(err_str(
            "m must be <= 256 (hnsw_rs process-exits above that)",
        ));
    }
    let inner = Hnsw::new(
        m,
        max_elements.max(16),
        16,
        ef_construction.max(m),
        DistCosine,
    );
    Ok(Arc::new(HnswIndex {
        dim,
        ef_search,
        inner,
        book: Mutex::new(Book {
            by_eid: HashMap::new(),
            eids: Vec::new(),
            tombstoned: HashSet::new(),
        }),
    }))
}

fn insert_f32(index: &HnswIndex, eid: i64, mut v: Vec<f32>) -> IndexResult<bool> {
    if v.len() != index.dim {
        return Err(err_str("vector dimension disagrees with index"));
    }
    normalize(&mut v);
    let pid = {
        let mut book = index
            .book
            .lock()
            .map_err(|_| err_str("index lock poisoned"))?;
        if let Some(&old) = book.by_eid.get(&eid) {
            book.tombstoned.insert(old);
        }
        let pid = book.eids.len();
        book.eids.push(eid);
        book.by_eid.insert(eid, pid);
        pid
    };
    index.inner.insert((&v, pid));
    Ok(true)
}

/// `hnsw_insert(index, eid, floats)` → :ok. Re-inserting a live eid
/// tombstones its old point first (a re-embed is retract+assert; the old
/// vector must stop surfacing).
pub fn hnsw_insert(index: Arc<HnswIndex>, eid: i64, floats: Vec<f64>) -> IndexResult<bool> {
    let v: Vec<f32> = floats.iter().map(|&x| x as f32).collect();
    insert_f32(&index, eid, v)
}

/// `hnsw_insert_packed(index, eid, body)` → :ok, inserting a DVec body
/// (packed LE f32, already normalised at pack time) WITHOUT the f64-list
/// round trip — the hot path, one N crossing per insert.
pub fn hnsw_insert_packed(index: Arc<HnswIndex>, eid: i64, body: &[u8]) -> IndexResult<bool> {
    let v = unpack_f32(body, index.dim).ok_or_else(|| err_str("vector body length mismatch"))?;
    insert_f32(&index, eid, v)
}

/// `hnsw_tombstone(index, eid)` → whether the eid was live. The point stays
/// in the graph (hnsw_rs has no unlink) but is filtered from every search
/// until the next rebuild.
pub fn hnsw_tombstone(index: Arc<HnswIndex>, eid: i64) -> IndexResult<bool> {
    let mut book = index
        .book
        .lock()
        .map_err(|_| err_str("index lock poisoned"))?;
    if let Some(pid) = book.by_eid.remove(&eid) {
        book.tombstoned.insert(pid);
        Ok(true)
    } else {
        Ok(false)
    }
}

fn search_f32(index: &HnswIndex, mut q: Vec<f32>, k: usize) -> IndexResult<Vec<(i64, f64)>> {
    if q.len() != index.dim {
        return Err(err_str("query dimension disagrees with index"));
    }
    normalize(&mut q);
    let book = index
        .book
        .lock()
        .map_err(|_| err_str("index lock poisoned"))?;
    let total = book.eids.len();
    if total == 0 || k == 0 {
        return Ok(Vec::new());
    }
    let want = k
        .saturating_add(book.tombstoned.len())
        .saturating_add(1)
        .min(total);
    let ef = index.ef_search.max(want);
    let neighbours = index.inner.search(&q, want, ef);
    let mut out = Vec::with_capacity(want);
    for n in neighbours.iter() {
        let pid = n.d_id;
        if book.tombstoned.contains(&pid) {
            continue;
        }
        out.push((book.eids[pid], (1.0 - n.distance) as f64));
        if out.len() == k {
            break;
        }
    }
    Ok(out)
}

/// `hnsw_search(index, floats, k)` → `[{eid, score}]` descending, tombstoned
/// points excluded. Over-fetches by the tombstone count so filtering does not
/// starve the result; score = 1 - cosine-distance, i.e. cosine similarity.
pub fn hnsw_search(
    index: Arc<HnswIndex>,
    floats: Vec<f64>,
    k: usize,
) -> IndexResult<Vec<(i64, f64)>> {
    let q: Vec<f32> = floats.iter().map(|&x| x as f32).collect();
    search_f32(&index, q, k)
}

/// `hnsw_search_packed(index, body, k)` → same, from a packed DVec body.
pub fn hnsw_search_packed(
    index: Arc<HnswIndex>,
    body: &[u8],
    k: usize,
) -> IndexResult<Vec<(i64, f64)>> {
    let q = unpack_f32(body, index.dim).ok_or_else(|| err_str("query body length mismatch"))?;
    search_f32(&index, q, k)
}

/// `hnsw_stats(index)` → {live, tombstoned, total} for the bl-side policy
/// counters (the ratio trigger reads tombstoned/live from here).
pub fn hnsw_stats(index: Arc<HnswIndex>) -> IndexResult<(usize, usize, usize)> {
    let book = index
        .book
        .lock()
        .map_err(|_| err_str("index lock poisoned"))?;
    Ok((book.by_eid.len(), book.tombstoned.len(), book.eids.len()))
}

/// `vec_knn_all(ids, corpus, dim, k, threshold)` → `[{a, b, score}]`, the
/// EXACT all-pairs k-NN edge list: every row's top-k by cosine, self
/// excluded, below-threshold dropped.
///
/// This is the honest O(N²) — but it runs as ONE NIF call over one packed
/// binary, so the constant is the autovectorised `dot`, not N² per-call
/// marshalling. It powers the exact escape hatch (`:strategy :exact`) and the
/// as-of bypass, where correctness must be bit-identical to the oracle, not
/// recall-bounded.
pub fn vec_knn_all(
    ids: Vec<i64>,
    corpus: &[u8],
    dim: usize,
    k: usize,
    threshold: f64,
) -> IndexResult<Vec<(i64, i64, f64)>> {
    let bytes = corpus;
    if dim == 0 || bytes.len() % (dim * 4) != 0 {
        return Err(err_str("corpus length is not a whole number of vectors"));
    }
    let n = bytes.len() / (dim * 4);
    if n != ids.len() {
        return Err(err_str("ids and corpus row count disagree"));
    }
    let mut flat = vec![0.0f32; n * dim];
    for i in 0..n {
        let row = unpack_f32(&bytes[i * dim * 4..(i + 1) * dim * 4], dim)
            .ok_or_else(|| err_str("corpus row length mismatch"))?;
        flat[i * dim..(i + 1) * dim].copy_from_slice(&row);
    }
    let mut edges = Vec::new();
    for i in 0..n {
        let q = &flat[i * dim..(i + 1) * dim];
        let mut taken = 0usize;
        // k+1 so the self-hit can be dropped without starving the row
        for hit in crate::search_flat(q, &flat, dim, n, k + 1) {
            if taken >= k {
                break;
            }
            let j = hit.id as usize;
            if j == i || (hit.score as f64) < threshold {
                continue;
            }
            edges.push((ids[i], ids[j], hit.score as f64));
            taken += 1;
        }
    }
    Ok(edges)
}

/// Pack a corpus of float-lists into one row-major binary (the argument
/// shape `vec_knn_all` wants, built without N crossings per row).
pub fn vec_pack_rows(rows: Vec<Vec<f64>>) -> Vec<u8> {
    let mut bytes = Vec::new();
    for row in rows.iter() {
        let mut v: Vec<f32> = row.iter().map(|&x| x as f32).collect();
        normalize(&mut v);
        bytes.extend_from_slice(&pack_f32(&v));
    }
    bytes
}

#[test]
fn native_index_roundtrip() {
    let index = hnsw_new(2, 8, 32, 32, 16).unwrap();
    let bytes = crate::pack_f32(&[1., 0.]);
    hnsw_insert_packed(index.clone(), 42, &bytes).unwrap();
    assert_eq!(
        hnsw_search(index.clone(), vec![1., 0.], 1).unwrap()[0].0,
        42
    );
    assert!(hnsw_search(index.clone(), vec![1.], 1).is_err());
    assert!(hnsw_tombstone(index.clone(), 42).unwrap());
    assert!(hnsw_search_packed(index.clone(), &bytes, 1)
        .unwrap()
        .is_empty());
    assert_eq!(hnsw_stats(index).unwrap(), (0, 1, 1));
}
