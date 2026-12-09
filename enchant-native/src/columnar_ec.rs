//! Production Schema-Driven Columnar SoA Engine (`ec.col/*`).
//!
//! General-purpose, domain-agnostic columnar analytics & incremental delta engine:
//!   - **Avenue 1 (Shape-Direct Transposition):** Detects monomorphic `ShapeMap`
//!     entities and resolves `shape_slot(shape, col)` once per column, reading
//!     `values[slot]` directly with zero per-row key hashing or atom lookup.
//!   - **Avenue 6 (`O(Δ)` Incremental Maintenance):** Tracks `eid -> row_idx` so
//!     Datom transaction deltas `[eid attr val added?]` mutate/insert/retract
//!     only the `Δ` affected rows in `O(Δ)` instead of rebuilding `N` rows.
//!   - **Branchless SIMD-Friendly Scans:** Evaluates multi-predicate masks over
//!     contiguous `Int64` / `Atom32` / `Bool8` slices with auto-vectorizable loops.

use crate::value::{shape_slot, AtomId, HeapPayload, ShapeId, Value};
use std::collections::HashMap;
use std::sync::{Arc, Mutex, OnceLock};

pub enum ColVec {
    Int64(Vec<i64>),
    Atom32(Vec<u32>),
    Bool8(Vec<u8>),
}

impl ColVec {
    #[inline]
    fn push_value(&mut self, v: &Value) {
        match self {
            ColVec::Int64(xs) => xs.push(v.as_int().unwrap_or(0)),
            ColVec::Atom32(xs) => xs.push(v.as_atom().map(|a| a.0).unwrap_or(u32::MAX)),
            ColVec::Bool8(xs) => xs.push(if v.is_truthy() { 1u8 } else { 0u8 }),
        }
    }

    #[inline]
    fn set_value(&mut self, idx: usize, v: &Value) {
        match self {
            ColVec::Int64(xs) => {
                if idx < xs.len() {
                    xs[idx] = v.as_int().unwrap_or(0);
                }
            }
            ColVec::Atom32(xs) => {
                if idx < xs.len() {
                    xs[idx] = v.as_atom().map(|a| a.0).unwrap_or(u32::MAX);
                }
            }
            ColVec::Bool8(xs) => {
                if idx < xs.len() {
                    xs[idx] = if v.is_truthy() { 1u8 } else { 0u8 };
                }
            }
        }
    }
}

pub struct ColumnarStore {
    pub len: usize,
    pub alive: Vec<u8>,
    pub eids: Vec<i64>,
    pub eid_to_row: HashMap<i64, usize>,
    pub cols: HashMap<AtomId, ColVec>,
    pub shape_fast_hits: usize,
}

impl ColumnarStore {
    /// Build a columnar SoA table from entity maps + schema keywords.
    /// Uses Avenue 1 **Shape-Direct Zero-Copy Transposition** whenever entities
    /// share a `ShapeMap` hidden class!
    pub fn build(entities: &[Value], schema: &[AtomId], id_atom: Option<AtomId>) -> Self {
        let n = entities.len();
        let mut alive = vec![1u8; n];
        let mut eids = Vec::with_capacity(n);
        let mut eid_to_row = HashMap::with_capacity(n);

        // Probe dominant ShapeId from entities[0]
        let dominant_shape: Option<ShapeId> = entities
            .first()
            .and_then(|e| e.as_heap())
            .and_then(|h| match &h.payload {
                HeapPayload::ShapeMap { shape, .. } => Some(*shape),
                _ => None,
            });

        // Populate eids (shape-direct when possible)
        let id_slot = id_atom.and_then(|ia| dominant_shape.and_then(|s| shape_slot(s, ia)));
        for (idx, e) in entities.iter().enumerate() {
            let eid = if let (Some(dom_s), Some(slot)) = (dominant_shape, id_slot) {
                match e.as_heap().map(|h| &h.payload) {
                    Some(HeapPayload::ShapeMap { shape, values }) if *shape == dom_s => {
                        values[slot].as_int().unwrap_or(idx as i64)
                    }
                    _ => id_atom
                        .map(|ia| e.map_get_atom(ia).as_int().unwrap_or(idx as i64))
                        .unwrap_or(idx as i64),
                }
            } else if let Some(ia) = id_atom {
                e.map_get_atom(ia).as_int().unwrap_or(idx as i64)
            } else {
                idx as i64
            };
            eids.push(eid);
            eid_to_row.insert(eid, idx);
        }

        let mut cols = HashMap::with_capacity(schema.len());
        let mut shape_fast_hits = 0usize;

        for &col_atom in schema {
            // Infer column type from first non-nil value
            let mut kind = 0u8; // 0 = Int64, 1 = Atom32, 2 = Bool8
            for e in entities {
                let v = e.map_get_atom(col_atom);
                if !v.is_nil() {
                    if v.as_atom().is_some() {
                        kind = 1;
                    } else if v.as_bool().is_some() {
                        kind = 2;
                    } else {
                        kind = 0;
                    }
                    break;
                }
            }

            let dom_slot = dominant_shape.and_then(|s| shape_slot(s, col_atom));
            let cv = match (kind, dominant_shape, dom_slot) {
                // Avenue 1 Fast Path: Shape-Direct slot transposition!
                (1, Some(dom_s), Some(slot)) => {
                    let mut buf = Vec::with_capacity(n);
                    for e in entities {
                        if let Some(HeapPayload::ShapeMap { shape, values }) =
                            e.as_heap().map(|h| &h.payload)
                        {
                            if *shape == dom_s {
                                shape_fast_hits += 1;
                                buf.push(values[slot].as_atom().map(|a| a.0).unwrap_or(u32::MAX));
                                continue;
                            }
                        }
                        buf.push(e.map_get_atom(col_atom).as_atom().map(|a| a.0).unwrap_or(u32::MAX));
                    }
                    ColVec::Atom32(buf)
                }
                (2, Some(dom_s), Some(slot)) => {
                    let mut buf = Vec::with_capacity(n);
                    for e in entities {
                        if let Some(HeapPayload::ShapeMap { shape, values }) =
                            e.as_heap().map(|h| &h.payload)
                        {
                            if *shape == dom_s {
                                shape_fast_hits += 1;
                                buf.push(if values[slot].is_truthy() { 1u8 } else { 0u8 });
                                continue;
                            }
                        }
                        buf.push(if e.map_get_atom(col_atom).is_truthy() { 1u8 } else { 0u8 });
                    }
                    ColVec::Bool8(buf)
                }
                (0, Some(dom_s), Some(slot)) => {
                    let mut buf = Vec::with_capacity(n);
                    for e in entities {
                        if let Some(HeapPayload::ShapeMap { shape, values }) =
                            e.as_heap().map(|h| &h.payload)
                        {
                            if *shape == dom_s {
                                shape_fast_hits += 1;
                                buf.push(values[slot].as_int().unwrap_or(0));
                                continue;
                            }
                        }
                        buf.push(e.map_get_atom(col_atom).as_int().unwrap_or(0));
                    }
                    ColVec::Int64(buf)
                }
                // Generic fallback
                (1, _, _) => {
                    let mut buf = Vec::with_capacity(n);
                    for e in entities {
                        buf.push(e.map_get_atom(col_atom).as_atom().map(|a| a.0).unwrap_or(u32::MAX));
                    }
                    ColVec::Atom32(buf)
                }
                (2, _, _) => {
                    let mut buf = Vec::with_capacity(n);
                    for e in entities {
                        buf.push(if e.map_get_atom(col_atom).is_truthy() { 1u8 } else { 0u8 });
                    }
                    ColVec::Bool8(buf)
                }
                _ => {
                    let mut buf = Vec::with_capacity(n);
                    for e in entities {
                        buf.push(e.map_get_atom(col_atom).as_int().unwrap_or(0));
                    }
                    ColVec::Int64(buf)
                }
            };
            cols.insert(col_atom, cv);
        }

        if alive.len() != n {
            alive.resize(n, 1);
        }
        Self {
            len: n,
            alive,
            eids,
            eid_to_row,
            cols,
            shape_fast_hits,
        }
    }

    /// Avenue 6: Apply `[eid attr val added?]` deltas in O(Δ) time!
    /// Updates existing rows in-place, appends new entities, or tombstones retractions.
    pub fn apply_deltas(&mut self, deltas: &[(i64, AtomId, Value, bool)]) -> usize {
        let mut applied = 0usize;
        for (eid, attr, val, added) in deltas {
            if let Some(&row_idx) = self.eid_to_row.get(eid) {
                if !*added {
                    // Retract entire entity if val is nil, else clear attribute to default
                    if val.is_nil() {
                        self.alive[row_idx] = 0;
                    } else if let Some(col) = self.cols.get_mut(attr) {
                        col.set_value(row_idx, &Value::nil());
                    }
                } else {
                    self.alive[row_idx] = 1;
                    if let Some(col) = self.cols.get_mut(attr) {
                        col.set_value(row_idx, val);
                    }
                }
                applied += 1;
            } else if *added {
                // Append new row for unseen eid
                let row_idx = self.len;
                self.len += 1;
                self.alive.push(1);
                self.eids.push(*eid);
                self.eid_to_row.insert(*eid, row_idx);
                for (k, col) in self.cols.iter_mut() {
                    if k == attr {
                        col.push_value(val);
                    } else {
                        col.push_value(&Value::nil());
                    }
                }
                applied += 1;
            }
        }
        applied
    }

    #[inline]
    fn eval_mask(&self, preds: &[(AtomId, Value)]) -> Vec<u8> {
        let mut mask = self.alive.clone();
        for (col_atom, target) in preds {
            let Some(col) = self.cols.get(col_atom) else {
                mask.fill(0);
                return mask;
            };
            match col {
                ColVec::Atom32(xs) => {
                    let want = target.as_atom().map(|a| a.0).unwrap_or(u32::MAX);
                    for i in 0..self.len {
                        mask[i] &= (xs[i] == want) as u8;
                    }
                }
                ColVec::Bool8(xs) => {
                    let want = if target.is_truthy() { 1u8 } else { 0u8 };
                    for i in 0..self.len {
                        mask[i] &= (xs[i] == want) as u8;
                    }
                }
                ColVec::Int64(xs) => {
                    let want = target.as_int().unwrap_or(i64::MIN);
                    for i in 0..self.len {
                        mask[i] &= (xs[i] == want) as u8;
                    }
                }
            }
        }
        mask
    }

    pub fn sum_where(&self, sum_col: AtomId, preds: &[(AtomId, Value)]) -> i64 {
        let Some(ColVec::Int64(vals)) = self.cols.get(&sum_col) else {
            return 0;
        };
        let mask = self.eval_mask(preds);
        let mut acc = 0i64;
        for i in 0..self.len {
            acc = acc.wrapping_add((-(mask[i] as i64)) & vals[i]);
        }
        acc
    }

    pub fn count_where(&self, preds: &[(AtomId, Value)]) -> usize {
        let mask = self.eval_mask(preds);
        let mut cnt = 0usize;
        for i in 0..self.len {
            cnt += mask[i] as usize;
        }
        cnt
    }
}

static COL_STORES: OnceLock<Mutex<Vec<Arc<Mutex<ColumnarStore>>>>> = OnceLock::new();

pub fn register_store(store: ColumnarStore) -> u64 {
    let reg = COL_STORES.get_or_init(|| Mutex::new(Vec::new()));
    let mut g = reg.lock().unwrap();
    let id = g.len() as u64;
    g.push(Arc::new(Mutex::new(store)));
    id
}

pub fn get_store(id: u64) -> Option<Arc<Mutex<ColumnarStore>>> {
    let reg = COL_STORES.get_or_init(|| Mutex::new(Vec::new()));
    reg.lock().unwrap().get(id as usize).cloned()
}
