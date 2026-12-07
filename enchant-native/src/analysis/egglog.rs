//! Zero-Dependency `egglog` E-Graph + Datalog Lattice + Leapfrog WCOJ Engine.
//!
//! Combines hash-consed equality saturation with Datalog fact lattices (purity,
//! associativity, zero-alloc fusion) and AGM Worst-Case Optimal Leapfrog Join
//! for cyclic graph/e-matching queries.

use std::collections::{BTreeMap, HashMap};

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum ENode {
    Var(String),
    Const(i64),
    Add(usize, usize),
    Mul(usize, usize),
    Map { fn_id: u32, xs: usize },
    Filter { pred_id: u32, xs: usize },
    Reduce { op_id: u32, init: usize, xs: usize },
    FusedFilterMapReduce { op_id: u32, fn_id: u32, pred_id: u32, init: usize, xs: usize },
    ParallelMonoidReduce { op_id: u32, fn_id: u32, pred_id: u32, init: usize, xs: usize },
}

#[derive(Debug, Clone, Default)]
pub struct EClassFacts {
    pub pure: bool,
    pub associative_op: bool,
    pub zero_alloc: bool,
    pub parallelizable: bool,
}

pub struct EgglogGraph {
    parent: Vec<usize>,
    classes: Vec<Vec<ENode>>,
    facts: Vec<EClassFacts>,
    hashcons: HashMap<ENode, usize>,
    pub merges: usize,
}

impl EgglogGraph {
    pub fn new() -> Self {
        Self {
            parent: Vec::new(),
            classes: Vec::new(),
            facts: Vec::new(),
            hashcons: HashMap::new(),
            merges: 0,
        }
    }

    pub fn find(&mut self, mut id: usize) -> usize {
        while self.parent[id] != id {
            self.parent[id] = self.parent[self.parent[id]];
            id = self.parent[id];
        }
        id
    }

    fn canonicalize(&mut self, node: ENode) -> ENode {
        match node {
            ENode::Add(a, b) => ENode::Add(self.find(a), self.find(b)),
            ENode::Mul(a, b) => ENode::Mul(self.find(a), self.find(b)),
            ENode::Map { fn_id, xs } => ENode::Map { fn_id, xs: self.find(xs) },
            ENode::Filter { pred_id, xs } => ENode::Filter { pred_id, xs: self.find(xs) },
            ENode::Reduce { op_id, init, xs } => ENode::Reduce {
                op_id,
                init: self.find(init),
                xs: self.find(xs),
            },
            ENode::FusedFilterMapReduce { op_id, fn_id, pred_id, init, xs } => {
                ENode::FusedFilterMapReduce {
                    op_id,
                    fn_id,
                    pred_id,
                    init: self.find(init),
                    xs: self.find(xs),
                }
            }
            ENode::ParallelMonoidReduce { op_id, fn_id, pred_id, init, xs } => {
                ENode::ParallelMonoidReduce {
                    op_id,
                    fn_id,
                    pred_id,
                    init: self.find(init),
                    xs: self.find(xs),
                }
            }
            other => other,
        }
    }

    pub fn add(&mut self, node: ENode) -> usize {
        let c = self.canonicalize(node);
        if let Some(&id) = self.hashcons.get(&c) {
            return self.find(id);
        }
        let id = self.parent.len();
        self.parent.push(id);
        let facts = EClassFacts {
            pure: true,
            associative_op: matches!(
                c,
                ENode::Reduce { op_id: 1, .. }
                    | ENode::FusedFilterMapReduce { op_id: 1, .. }
                    | ENode::ParallelMonoidReduce { op_id: 1, .. }
            ),
            zero_alloc: matches!(
                c,
                ENode::FusedFilterMapReduce { .. } | ENode::ParallelMonoidReduce { .. }
            ),
            parallelizable: matches!(c, ENode::ParallelMonoidReduce { .. }),
        };
        self.classes.push(vec![c.clone()]);
        self.facts.push(facts);
        self.hashcons.insert(c, id);
        id
    }

    pub fn union(&mut self, a: usize, b: usize) -> usize {
        let ra = self.find(a);
        let rb = self.find(b);
        if ra == rb {
            return ra;
        }
        self.parent[rb] = ra;
        let nodes = std::mem::take(&mut self.classes[rb]);
        self.classes[ra].extend(nodes);
        let fb = self.facts[rb].clone();
        let fa = &mut self.facts[ra];
        fa.pure |= fb.pure;
        fa.associative_op |= fb.associative_op;
        fa.zero_alloc |= fb.zero_alloc;
        fa.parallelizable |= fb.parallelizable;
        self.merges += 1;
        ra
    }

    pub fn saturate(&mut self) -> usize {
        let mut rounds = 0usize;
        loop {
            rounds += 1;
            let mut to_add: Vec<(usize, ENode)> = Vec::new();
            let n = self.classes.len();
            for cid in 0..n {
                if self.find(cid) != cid {
                    continue;
                }
                let nodes = self.classes[cid].clone();
                for node in &nodes {
                    match *node {
                        ENode::Reduce { op_id, init, xs } => {
                            let xs_r = self.find(xs);
                            for xn in self.classes[xs_r].clone() {
                                if let ENode::Map { fn_id, xs: mxs } = xn {
                                    let mxs_r = self.find(mxs);
                                    for fn_node in self.classes[mxs_r].clone() {
                                        if let ENode::Filter { pred_id, xs: fxs } = fn_node {
                                            to_add.push((
                                                cid,
                                                ENode::FusedFilterMapReduce {
                                                    op_id,
                                                    fn_id,
                                                    pred_id,
                                                    init,
                                                    xs: fxs,
                                                },
                                            ));
                                        }
                                    }
                                }
                            }
                        }
                        ENode::Add(a, b) => {
                            let ra = self.find(a);
                            let rb = self.find(b);
                            let ca = self.classes[ra].iter().find_map(|n| if let ENode::Const(k) = n { Some(*k) } else { None });
                            let cb = self.classes[rb].iter().find_map(|n| if let ENode::Const(k) = n { Some(*k) } else { None });
                            if let (Some(ka), Some(kb)) = (ca, cb) {
                                to_add.push((cid, ENode::Const(ka.wrapping_add(kb))));
                            } else if cb == Some(0) {
                                for n in self.classes[ra].clone() {
                                    to_add.push((cid, n));
                                }
                            } else if ca == Some(0) {
                                for n in self.classes[rb].clone() {
                                    to_add.push((cid, n));
                                }
                            }
                        }
                        ENode::Mul(a, b) => {
                            let ra = self.find(a);
                            let rb = self.find(b);
                            let ca = self.classes[ra].iter().find_map(|n| if let ENode::Const(k) = n { Some(*k) } else { None });
                            let cb = self.classes[rb].iter().find_map(|n| if let ENode::Const(k) = n { Some(*k) } else { None });
                            if let (Some(ka), Some(kb)) = (ca, cb) {
                                to_add.push((cid, ENode::Const(ka.wrapping_mul(kb))));
                            } else if ca == Some(0) || cb == Some(0) {
                                to_add.push((cid, ENode::Const(0)));
                            } else if cb == Some(1) {
                                for n in self.classes[ra].clone() {
                                    to_add.push((cid, n));
                                }
                            } else if ca == Some(1) {
                                for n in self.classes[rb].clone() {
                                    to_add.push((cid, n));
                                }
                            }
                        }
                        ENode::FusedFilterMapReduce { op_id, fn_id, pred_id, init, xs } => {
                            if self.facts[cid].pure && self.facts[cid].associative_op {
                                to_add.push((
                                    cid,
                                    ENode::ParallelMonoidReduce {
                                        op_id,
                                        fn_id,
                                        pred_id,
                                        init,
                                        xs,
                                    },
                                ));
                            }
                        }
                        _ => {}
                    }
                }
            }
            let prev = self.merges;
            for (cid, new_node) in to_add {
                let nid = self.add(new_node);
                self.union(cid, nid);
            }
            if self.merges == prev || rounds >= 16 {
                break;
            }
        }
        rounds
    }

    pub fn extract_best(&mut self, root: usize) -> (ENode, u32) {
        let r = self.find(root);
        let mut best_node = self.classes[r][0].clone();
        let mut best_cost = u32::MAX;
        for n in &self.classes[r] {
            let c = match n {
                ENode::ParallelMonoidReduce { .. } => 4,
                ENode::FusedFilterMapReduce { .. } => 12,
                ENode::Reduce { .. } => 120,
                ENode::Map { .. } | ENode::Filter { .. } => 60,
                ENode::Add(_, _) | ENode::Mul(_, _) => 2,
                ENode::Var(_) | ENode::Const(_) => 1,
            };
            if c < best_cost {
                best_cost = c;
                best_node = n.clone();
            }
        }
        (best_node, best_cost)
    }
}

/// Galloping Leapfrog sorted-slice intersection (Worst-Case Optimal Join primitive).
#[inline]
pub fn leapfrog_intersect_count(a: &[u32], b: &[u32]) -> usize {
    let (small, large) = if a.len() <= b.len() { (a, b) } else { (b, a) };
    if small.is_empty() || large.is_empty() {
        return 0;
    }
    let mut count = 0usize;
    let mut lo = 0usize;
    let hi = large.len();
    for &x in small {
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

/// AGM-optimal cyclic triangle count `T(a,b,c) :- E(a,b), E(b,c), E(a,c)`.
pub fn wcoj_count_triangles(edges: &[(u32, u32)]) -> usize {
    let mut trie: BTreeMap<u32, Vec<u32>> = BTreeMap::new();
    for &(u, v) in edges {
        trie.entry(u).or_default().push(v);
    }
    for vs in trie.values_mut() {
        vs.sort_unstable();
        vs.dedup();
    }
    let mut count = 0usize;
    for a_nbrs in trie.values() {
        for &b in a_nbrs {
            if let Some(b_nbrs) = trie.get(&b) {
                count += leapfrog_intersect_count(a_nbrs, b_nbrs);
            }
        }
    }
    count
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn egglog_fuses_and_lifts_associative_monoid() {
        let mut eg = EgglogGraph::new();
        let xs = eg.add(ENode::Var("xs".into()));
        let zero = eg.add(ENode::Const(0));
        let f = eg.add(ENode::Filter { pred_id: 1, xs });
        let m = eg.add(ENode::Map { fn_id: 2, xs: f });
        let root = eg.add(ENode::Reduce { op_id: 1, init: zero, xs: m });
        eg.saturate();
        let (best, cost) = eg.extract_best(root);
        assert!(matches!(best, ENode::ParallelMonoidReduce { .. }));
        assert_eq!(cost, 4);
    }

    #[test]
    fn wcoj_counts_clique_triangles_exactly() {
        let mut edges = Vec::new();
        for i in 0..6u32 {
            for j in (i + 1)..6u32 {
                edges.push((i, j));
            }
        }
        // C(6, 3) = 20 directed triangles
        assert_eq!(wcoj_count_triangles(&edges), 20);
    }
}
