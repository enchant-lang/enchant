//! Handle accounting and conservative trial deletion. Lock order is hub, then
//! owners. Value::drop only queues work and never takes the hub lock.
use super::*;
use crate::macro_eval::{EnvFrame, UserFn};

#[derive(Default)]
struct Owners {
    counts: Vec<(u16, usize)>,
    pending: Vec<(u16, u32)>,
}
static OWNERS: OnceLock<Mutex<Owners>> = OnceLock::new();
fn owners() -> &'static Mutex<Owners> {
    OWNERS.get_or_init(Default::default)
}

pub(super) fn register(gen: u16, idx: u32) {
    let mut table = owners().lock().unwrap();
    if table.counts.len() == idx as usize {
        table.counts.push((gen, 1));
    } else {
        table.counts[idx as usize] = (gen, 1);
    }
}

pub(super) fn change(bits: u64, retain: bool) {
    let Some((gen, idx)) = decode_atom_ref(bits) else {
        return;
    };
    let mut table = owners().lock().unwrap();
    let Some((current, n)) = table.counts.get_mut(idx as usize) else {
        return;
    };
    if *current != gen {
        return;
    }
    if retain {
        *n += 1;
    } else {
        *n -= 1;
        if *n == 0 {
            table.pending.push((gen, idx));
        }
    }
}

// Never run payload destructors while holding either lock. Dropping a chain
// can enqueue more cells, so drain iteratively.
pub(super) fn drain() {
    loop {
        let pending = {
            let mut table = owners().lock().unwrap();
            if table.pending.is_empty() {
                return;
            }
            std::mem::take(&mut table.pending)
        };
        let mut hub = atom_hub().lock().unwrap();
        let mut retired = Vec::new();
        for (gen, idx) in pending {
            if let Some(payload) = hub.retire(gen, idx) {
                retired.push(payload);
                hub.reclaimed += 1;
            }
        }
        drop(hub);
        drop(retired);
    }
}

// Each physical owner contributes exactly one edge. Expand a shared container
// only after all its strong references are accounted for inside the graph.
// Any unvisited edge (opaque host object, weak alias, or depth limit) thus
// counts as an external root, never as evidence for collection.
#[derive(Default)]
struct Node {
    incoming: usize,
    edges: Vec<usize>,
}

struct Trial<'a> {
    hub: &'a AtomHub,
    nodes: Vec<Node>,
    ids: HashMap<usize, usize>,
    fuel: usize,
}

impl Trial<'_> {
    fn enter(&mut self, parent: usize, addr: usize, refs: usize) -> Option<usize> {
        let n = self.ids.entry(addr).or_insert_with(|| {
            self.nodes.push(Node::default());
            self.nodes.len() - 1
        });
        self.nodes[parent].edges.push(*n);
        self.nodes[*n].incoming += 1;
        (self.nodes[*n].incoming == refs).then_some(*n)
    }
    fn arc<T: ?Sized>(&mut self, p: usize, a: &Arc<T>) -> Option<usize> {
        if Arc::weak_count(a) != 0 {
            return None;
        }
        self.enter(
            p,
            Arc::as_ptr(a) as *const () as usize,
            Arc::strong_count(a),
        )
    }
    fn frame(&mut self, p: usize, frame: &Arc<EnvFrame>, d: usize) {
        if d == 0 || self.fuel == 0 {
            return;
        }
        let Some(n) = self.arc(p, frame) else { return };
        for (_, v) in &frame.slots {
            self.value(n, v, d - 1);
        }
        if let Some(up) = &frame.parent {
            self.frame(n, up, d - 1);
        }
    }
    fn champ(&mut self, p: usize, map: &ChampNode, d: usize) {
        if d == 0 || self.fuel == 0 {
            return;
        }
        for (k, v) in &map.entries {
            self.value(p, k, d - 1);
            self.value(p, v, d - 1);
        }
        for child in &map.children {
            if let Some(n) = self.arc(p, child) {
                self.champ(n, child, d - 1);
            }
        }
    }
    fn value(&mut self, p: usize, v: &Value, d: usize) {
        if d == 0 || self.fuel == 0 {
            return;
        }
        self.fuel -= 1;
        if let Some((gen, idx)) = decode_atom_ref(v.0) {
            let n = idx as usize;
            if self
                .hub
                .slots
                .get(n)
                .is_some_and(|s| s.alive && s.gen == gen)
            {
                self.nodes[p].edges.push(n);
                self.nodes[n].incoming += 1;
            }
            return;
        }
        if !v.is_ptr() {
            return;
        }
        let Some(h) = v.as_heap() else { return };
        use HeapPayload::*;
        match &h.payload {
            Cons(..)
            | WithMeta(..)
            | Reduced(..)
            | Vec(..)
            | Tuple(..)
            | ShapeMap { .. }
            | ChampMap(..)
            | Set(..)
            | Closure { .. }
            | BoxedClosure(..)
            | SortedMap { .. }
            | SortedSet { .. }
            | LazySeq(..) => (),
            _ => return,
        }
        let Some(n) = self.enter(
            p,
            h as *const _ as usize,
            h.rc.load(Ordering::Acquire) as usize,
        ) else {
            return;
        };
        let d = d - 1;
        match &h.payload {
            Cons(a, b) | WithMeta(a, b) => {
                self.value(n, a, d);
                self.value(n, b, d);
            }
            Reduced(a) => self.value(n, a, d),
            Vec(xs) => {
                for x in xs {
                    self.value(n, x, d);
                }
            }
            Tuple(xs) | ShapeMap { values: xs, .. } | Closure { captures: xs, .. } => {
                for x in xs.iter() {
                    self.value(n, x, d);
                }
            }
            ChampMap(map) => self.champ(n, map, d),
            Set(map) => {
                if let Some(id) = self.arc(n, map) {
                    self.champ(id, map, d)
                }
            }
            SortedMap { entries, cmp } => {
                for (k, v) in entries {
                    self.value(n, k, d);
                    self.value(n, v, d);
                }
                if let Some(c) = cmp {
                    self.value(n, c, d);
                }
            }
            SortedSet { elems, cmp } => {
                for x in elems {
                    self.value(n, x, d);
                }
                if let Some(c) = cmp {
                    self.value(n, c, d);
                }
            }
            BoxedClosure(a) => {
                if let Some(f) = a.downcast_ref::<UserFn>() {
                    if let Some(id) = self.arc(n, a) {
                        if let Some(env) = &f.env {
                            self.frame(id, env, d);
                        }
                        for clause in &f.clauses {
                            for x in clause
                                .params
                                .iter()
                                .chain(&clause.body)
                                .chain(&clause.guard)
                                .chain(&clause.variadic)
                            {
                                self.value(id, x, d);
                            }
                        }
                    }
                }
            }
            LazySeq(a) => {
                if let Some(id) = self.arc(n, a) {
                    if let Ok(state) = a.try_lock() {
                        match &*state {
                            LazyState::Realized(x) | LazyState::Thunk(x) => self.value(id, x, d),
                            LazyState::Realizing => (),
                        }
                    }
                }
            }
            _ => (),
        }
    }
}

pub(super) fn collect() -> usize {
    drain();
    let mut hub = atom_hub().lock().unwrap();
    let mut trial = Trial {
        hub: &hub,
        nodes: (0..hub.slots.len()).map(|_| Node::default()).collect(),
        ids: HashMap::new(),
        fuel: 250_000,
    };
    for (i, s) in hub.slots.iter().enumerate() {
        if s.alive {
            trial.value(i, &s.val, 96);
            for (key, watch) in &s.watches {
                trial.value(i, key, 96);
                trial.value(i, watch, 96);
            }
        }
    }
    let mut reachable = vec![false; trial.nodes.len()];
    let mut stack = Vec::new();
    {
        let refs = owners().lock().unwrap();
        for (i, s) in hub.slots.iter().enumerate() {
            if s.alive && refs.counts[i] != (s.gen, trial.nodes[i].incoming) {
                stack.push(i);
            }
        }
    }
    while let Some(i) = stack.pop() {
        if !reachable[i] {
            reachable[i] = true;
            stack.extend_from_slice(&trial.nodes[i].edges);
        }
    }
    drop(trial);
    let mut retired = Vec::new();
    for i in 0..hub.slots.len() {
        let gen = hub.slots[i].gen;
        if !reachable[i] {
            if let Some(payload) = hub.retire(gen, i as u32) {
                retired.push(payload);
            }
        }
    }
    let n = retired.len();
    hub.cycles += n as u64;
    hub.collections += 1;
    hub.next_trial = hub.live.saturating_add(1024);
    drop(hub);
    drop(retired);
    drain();
    n
}
