//! Lock-free handle accounting and conservative trial deletion.
//!
//! Each `AtomSlot` stores `(gen << 48) | rc` in its own cache-line-aligned
//! `owner_state: AtomicU64`, so `Value::clone` and `Value::drop` never contend
//! on a global mutex. Only when a slot's refcount reaches 0 is `(gen, idx)`
//! pushed onto `PENDING_RELEASES` for deferred retirement.
//!
//! Lock order (strict DAG):
//!   AtomHub -> COLLECT_STRIPES[0..64] -> slot.cell (one at a time)
//!   PENDING_RELEASES is a leaf lock (never nests with other locks).
use super::*;

pub(super) const RC_MASK: u64 = (1u64 << 48) - 1;

#[inline]
pub(super) const fn pack_owner(gen: u16, rc: u64) -> u64 {
    ((gen as u64) << 48) | (rc & RC_MASK)
}

static PENDING_RELEASES: Mutex<Vec<(u16, u32)>> = Mutex::new(Vec::new());
static PENDING_NONEMPTY: AtomicBool = AtomicBool::new(false);

#[inline]
pub(super) fn change(bits: u64, retain: bool) {
    let Some((gen, idx)) = decode_atom_ref(bits) else {
        return;
    };
    let Some(slot) = get_atom_slot(idx) else {
        return;
    };
    let mut cur = slot.owner_state.load(Ordering::Relaxed);
    loop {
        let cur_gen = (cur >> 48) as u16;
        if cur_gen != gen {
            return;
        }
        let cur_rc = cur & RC_MASK;
        if cur_rc == 0 {
            return;
        }
        if retain {
            let next = pack_owner(cur_gen, cur_rc + 1);
            match slot.owner_state.compare_exchange_weak(
                cur,
                next,
                Ordering::Relaxed,
                Ordering::Relaxed,
            ) {
                Ok(_) => return,
                Err(actual) => cur = actual,
            }
        } else {
            let next_rc = cur_rc - 1;
            let next = pack_owner(cur_gen, next_rc);
            match slot.owner_state.compare_exchange_weak(
                cur,
                next,
                Ordering::AcqRel,
                Ordering::Relaxed,
            ) {
                Ok(_) => {
                    if next_rc == 0 {
                        let mut pending = PENDING_RELEASES.lock().unwrap();
                        pending.push((gen, idx));
                        PENDING_NONEMPTY.store(true, Ordering::Release);
                    }
                    return;
                }
                Err(actual) => cur = actual,
            }
        }
    }
}

// Never run payload destructors while holding any lock. Dropping a chain
// can enqueue more cells, so drain iteratively.
pub(super) fn drain() {
    loop {
        if !PENDING_NONEMPTY.load(Ordering::Acquire) {
            return;
        }
        let pending = {
            let mut guard = PENDING_RELEASES.lock().unwrap();
            if guard.is_empty() {
                PENDING_NONEMPTY.store(false, Ordering::Release);
                return;
            }
            let out = std::mem::take(&mut *guard);
            PENDING_NONEMPTY.store(false, Ordering::Release);
            out
        };
        let mut hub = atom_hub().lock().unwrap();
        let mut retired = Vec::with_capacity(pending.len());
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

pub(crate) struct Trial {
    alive_gen: Vec<(bool, u16)>,
    nodes: Vec<Node>,
    ids: HashMap<usize, usize>,
    pub(crate) fuel: usize,
}

impl Trial {
    fn enter(&mut self, parent: usize, addr: usize, refs: usize) -> Option<usize> {
        let n = self.ids.entry(addr).or_insert_with(|| {
            self.nodes.push(Node::default());
            self.nodes.len() - 1
        });
        self.nodes[parent].edges.push(*n);
        self.nodes[*n].incoming += 1;
        (self.nodes[*n].incoming == refs).then_some(*n)
    }
    pub(crate) fn arc<T: ?Sized>(&mut self, p: usize, a: &Arc<T>) -> Option<usize> {
        if Arc::weak_count(a) != 0 {
            return None;
        }
        self.enter(
            p,
            Arc::as_ptr(a) as *const () as usize,
            Arc::strong_count(a),
        )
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
    pub(crate) fn value(&mut self, p: usize, v: &Value, d: usize) {
        if d == 0 || self.fuel == 0 {
            return;
        }
        self.fuel -= 1;
        if let Some((gen, idx)) = decode_atom_ref(v.0) {
            let n = idx as usize;
            if self
                .alive_gen
                .get(n)
                .is_some_and(|&(alive, g)| alive && g == gen)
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
            BoxedClosure(a) => crate::closure_edges::trace(self, n, a, d),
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
    // Freeze all fast-path atom deref/reset/cas/watch operations across all
    // stripes in ascending order so the trial graph is a consistent snapshot.
    let mut stripe_guards = Vec::with_capacity(COLLECT_STRIPE_COUNT);
    for s in COLLECT_STRIPES.iter() {
        stripe_guards.push(s.0.write().unwrap());
    }
    let len = hub.len as usize;
    let mut alive_gen = vec![(false, 0u16); len];
    for i in 0..len {
        if let Some(slot) = get_atom_slot(i as u32) {
            let cell = slot.cell.lock().unwrap();
            if cell.alive {
                alive_gen[i] = (true, cell.gen);
            }
        }
    }
    let mut trial = Trial {
        alive_gen,
        nodes: (0..len).map(|_| Node::default()).collect(),
        ids: HashMap::new(),
        fuel: 250_000,
    };
    for i in 0..len {
        if trial.alive_gen[i].0 {
            if let Some(slot) = get_atom_slot(i as u32) {
                let cell = slot.cell.lock().unwrap();
                trial.value(i, &cell.val, 96);
                for (key, watch) in &cell.watches {
                    trial.value(i, key, 96);
                    trial.value(i, watch, 96);
                }
            }
        }
    }
    let mut reachable = vec![false; trial.nodes.len()];
    let mut stack = Vec::new();
    for i in 0..len {
        let (alive, gen) = trial.alive_gen[i];
        if alive {
            if let Some(slot) = get_atom_slot(i as u32) {
                let state = slot.owner_state.load(Ordering::Acquire);
                let cur_gen = (state >> 48) as u16;
                let cur_rc = (state & RC_MASK) as usize;
                if (cur_gen, cur_rc) != (gen, trial.nodes[i].incoming) {
                    stack.push(i);
                }
            }
        }
    }
    while let Some(i) = stack.pop() {
        if !reachable[i] {
            reachable[i] = true;
            stack.extend_from_slice(&trial.nodes[i].edges);
        }
    }
    let mut retired = Vec::new();
    let mut cycle_count = 0usize;
    let mut direct_count = 0u64;
    for i in 0..len {
        let (alive, gen) = trial.alive_gen[i];
        if alive && !reachable[i] {
            let is_cycle = trial.nodes[i].incoming > 0;
            if let Some(payload) = hub.retire(gen, i as u32) {
                retired.push(payload);
                if is_cycle {
                    cycle_count += 1;
                } else {
                    direct_count += 1;
                }
            }
        }
    }
    drop(trial);
    hub.cycles += cycle_count as u64;
    hub.reclaimed += direct_count;
    hub.collections += 1;
    hub.next_trial = hub.live.saturating_add(1024);
    drop(stripe_guards);
    drop(hub);
    drop(retired);
    drain();
    cycle_count
}
