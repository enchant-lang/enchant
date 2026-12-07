//! DBSP Bilinear Z-Set Incremental Join + Aggregation Engine (`O(|delta|)`).
//!
//! Represents collections as abelian groups of integer-weighted tuples (+1 insert,
//! -1 retract, 0 absent) so live mutations update joined aggregations in O(|delta|)
//! time without full-table recomputation.

use std::collections::HashMap;

pub struct DbspJoinSum {
    rows_by_key: HashMap<u32, HashMap<(u32, i64), i64>>,
    key_group: HashMap<u32, u16>,
    group_totals: HashMap<u16, i64>,
}

impl DbspJoinSum {
    pub fn new() -> Self {
        Self {
            rows_by_key: HashMap::new(),
            key_group: HashMap::new(),
            group_totals: HashMap::new(),
        }
    }

    pub fn set_group(&mut self, join_key: u32, new_group: u16) {
        let old = self.key_group.insert(join_key, new_group);
        if let Some(rows) = self.rows_by_key.get(&join_key) {
            let sum: i64 = rows.iter().map(|(&(_, val), &w)| val * w).sum();
            if let Some(og) = old {
                *self.group_totals.entry(og).or_insert(0) -= sum;
            }
            *self.group_totals.entry(new_group).or_insert(0) += sum;
        }
    }

    #[inline]
    pub fn apply_delta(&mut self, row_id: u32, join_key: u32, val: i64, weight: i64) {
        if weight == 0 {
            return;
        }
        let m = self.rows_by_key.entry(join_key).or_default();
        let e = m.entry((row_id, val)).or_insert(0);
        *e += weight;
        if *e == 0 {
            m.remove(&(row_id, val));
        }
        if let Some(&grp) = self.key_group.get(&join_key) {
            *self.group_totals.entry(grp).or_insert(0) += val * weight;
        }
    }

    pub fn group_total(&self, group: u16) -> i64 {
        self.group_totals.get(&group).copied().unwrap_or(0)
    }

    pub fn all_totals(&self) -> Vec<(u16, i64)> {
        let mut out: Vec<(u16, i64)> = self.group_totals.iter().map(|(&g, &t)| (g, t)).collect();
        out.sort_by_key(|&(g, _)| g);
        out
    }

    /// Apply a Z-set delta and return the affected `(group, delta_amount, new_total)` if joined.
    pub fn apply_delta_patch(&mut self, row_id: u32, join_key: u32, val: i64, weight: i64) -> Option<(u16, i64, i64)> {
        self.apply_delta(row_id, join_key, val, weight);
        let grp = self.key_group.get(&join_key).copied()?;
        let new_total = self.group_total(grp);
        Some((grp, val * weight, new_total))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dbsp_join_sum_matches_exact_recompute_across_inserts_retracts_and_moves() {
        let mut v = DbspJoinSum::new();
        v.set_group(1, 10);
        v.set_group(2, 20);
        v.apply_delta(100, 1, 500, 1);
        v.apply_delta(101, 1, 250, 1);
        v.apply_delta(102, 2, 300, 1);
        assert_eq!(v.group_total(10), 750);
        assert_eq!(v.group_total(20), 300);
        // Retract row 101 (-1)
        v.apply_delta(101, 1, 250, -1);
        assert_eq!(v.group_total(10), 500);
        // Move join_key 1 from group 10 -> group 20
        v.set_group(1, 20);
        assert_eq!(v.group_total(10), 0);
        assert_eq!(v.group_total(20), 800);
    }
}
