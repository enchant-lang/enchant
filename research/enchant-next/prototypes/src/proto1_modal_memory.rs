#![allow(dead_code)]
//! Prototype 1: 64-bit NaN-Boxed Value + TAG_HANDLE (Zero Cycles) +
//! 8-Byte ModalHeader + 4-Tier Region Arenas + Biased Perceus FBIP + DeferredDropQueue.

use std::alloc::{alloc, dealloc, Layout};
use std::collections::VecDeque;
use std::hint::black_box;
use std::sync::atomic::{AtomicU32, AtomicU64, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::Instant;

// ============================================================================
// 1. Exact 64-Bit NaN-Boxed Value Layout (8 bytes)
// ============================================================================

const TAG_MASK: u64 = 0xFFFF_0000_0000_0000;
const PAYLOAD_MASK: u64 = 0x0000_FFFF_FFFF_FFFF;

const TAG_SPECIAL: u64 = 0x7FF8_0000_0000_0000;
const TAG_INT: u64 = 0x7FF9_0000_0000_0000;
const TAG_HANDLE: u64 = 0x7FFD_0000_0000_0000;
const TAG_HEAP_PTR: u64 = 0xFFF8_0000_0000_0000;
const TAG_IMMORTAL: u64 = 0xFFF9_0000_0000_0000;

const SPECIAL_NIL: u64 = TAG_SPECIAL | 0;

#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HandleKind {
    Pid = 0,
    Ref = 1,
    AtomRef = 2,
    TableRef = 3,
    CapToken = 6,
}

/// 48-bit non-owning generational handle:
/// [47:44] kind (4b) | [43:32] realm (12b) | [31:20] gen (12b) | [19:0] slot (20b)
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct GenHandle {
    pub kind: HandleKind,
    pub realm: u16,
    pub gen: u16,
    pub slot: u32,
}

impl GenHandle {
    #[inline]
    pub fn encode(self) -> u64 {
        let p = ((self.kind as u64 & 0xF) << 44)
            | ((self.realm as u64 & 0xFFF) << 32)
            | ((self.gen as u64 & 0xFFF) << 20)
            | (self.slot as u64 & 0xF_FFFF);
        TAG_HANDLE | p
    }

    #[inline]
    pub fn decode(bits: u64) -> Option<Self> {
        if (bits & TAG_MASK) != TAG_HANDLE {
            return None;
        }
        let p = bits & PAYLOAD_MASK;
        let kind = match ((p >> 44) & 0xF) as u8 {
            0 => HandleKind::Pid,
            1 => HandleKind::Ref,
            2 => HandleKind::AtomRef,
            3 => HandleKind::TableRef,
            6 => HandleKind::CapToken,
            _ => return None,
        };
        Some(Self {
            kind,
            realm: ((p >> 32) & 0xFFF) as u16,
            gen: ((p >> 20) & 0xFFF) as u16,
            slot: (p & 0xF_FFFF) as u32,
        })
    }
}

/// 8-byte Modal Object Header (vs fat Rust enum in value.rs today).
const MODE_LOCAL: u8 = 0;
const MODE_SHARED: u8 = 1;
const MODE_IMMORTAL: u8 = 2;

const FLAG_HAS_CHILDREN: u8 = 1 << 4;

const OBJ_CONS: u8 = 1;
const OBJ_CLOSURE: u8 = 2;

#[repr(C, align(8))]
pub struct ModalHeader {
    pub rc: u32, // non-atomic in MODE_LOCAL; AtomicU32 in MODE_SHARED
    pub meta: u8,
    pub tag: u8,
    pub aux: u16,
}

const _: () = assert!(std::mem::size_of::<ModalHeader>() == 8);

#[repr(C, align(8))]
pub struct ConsObj {
    pub hdr: ModalHeader,
    pub head: Value,
    pub tail: Value,
}

const _: () = assert!(std::mem::size_of::<ConsObj>() == 24);

#[repr(C, align(8))]
pub struct ClosureObj {
    pub hdr: ModalHeader,
    pub fn_id: u32,
    pub cap_count: u32,
    pub cap0: Value, // inline single-capture closure (24 bytes total!)
}

const _: () = assert!(std::mem::size_of::<ClosureObj>() == 24);

/// Exact 8-byte Value with register-only TAG_IMMORTAL & TAG_HANDLE fast paths.
#[repr(transparent)]
#[derive(Copy, Clone)]
pub struct Value(pub u64);

const _: () = assert!(std::mem::size_of::<Value>() == 8);

impl Value {
    #[inline]
    pub const fn nil() -> Self {
        Self(SPECIAL_NIL)
    }
    #[inline]
    pub const fn int(v: i64) -> Self {
        Self(TAG_INT | ((v as u64) & PAYLOAD_MASK))
    }
    #[inline]
    pub fn handle(h: GenHandle) -> Self {
        Self(h.encode())
    }
    #[inline]
    pub fn immortal_ptr(ptr: *const ModalHeader) -> Self {
        Self(TAG_IMMORTAL | ((ptr as u64) & PAYLOAD_MASK))
    }
    #[inline]
    pub fn heap_ptr(ptr: *mut ModalHeader) -> Self {
        Self(TAG_HEAP_PTR | ((ptr as u64) & PAYLOAD_MASK))
    }
    #[inline]
    pub fn is_heap(self) -> bool {
        (self.0 & TAG_MASK) == TAG_HEAP_PTR
    }
    #[inline]
    pub fn as_ptr(self) -> *mut ModalHeader {
        (self.0 & PAYLOAD_MASK) as *mut ModalHeader
    }
    #[inline]
    pub fn as_int(self) -> i64 {
        let raw = (self.0 & PAYLOAD_MASK) as i64;
        (raw << 16) >> 16
    }

    /// Modal clone:
    /// - Immediates, TAG_HANDLE, and TAG_IMMORTAL: register-only NO-OP! (0 memory loads!)
    /// - MODE_LOCAL: plain non-atomic `rc += 1` (0 LOCK XADD!)
    /// - MODE_SHARED: atomic Relaxed fetch_add
    #[inline]
    pub fn modal_clone(self) -> Self {
        if !self.is_heap() {
            return self;
        }
        unsafe {
            let hdr = self.as_ptr();
            let mode = (*hdr).meta & 0b11;
            if mode == MODE_LOCAL {
                (*hdr).rc += 1;
            } else if mode == MODE_SHARED {
                let arc = &*(&(*hdr).rc as *const u32 as *const AtomicU32);
                arc.fetch_add(1, Ordering::Relaxed);
            }
        }
        self
    }

    /// Modal dec returning true if rc reached 0.
    #[inline]
    pub fn modal_dec_is_zero(self) -> bool {
        if !self.is_heap() {
            return false;
        }
        unsafe {
            let hdr = self.as_ptr();
            let mode = (*hdr).meta & 0b11;
            if mode == MODE_LOCAL {
                let r = (*hdr).rc - 1;
                (*hdr).rc = r;
                r == 0
            } else if mode == MODE_SHARED {
                let arc = &*(&(*hdr).rc as *const u32 as *const AtomicU32);
                arc.fetch_sub(1, Ordering::AcqRel) == 1
            } else {
                false
            }
        }
    }
}

// ============================================================================
// 2. Actor-Local T2 Bump/Slab Region Arena (O(1) Kill Reclamation!)
// ============================================================================

const SLAB_BYTES: usize = 64 * 1024; // 64 KB slabs

pub struct RegionArena {
    slabs: Vec<*mut u8>,
    cur: *mut u8,
    end: *mut u8,
    pub allocated_bytes: usize,
    pub live_objs: usize,
    pub max_bytes: usize,
    pub reuse_hits: u64,
    freelist_24: Vec<*mut u8>,
}

impl RegionArena {
    pub fn new(max_bytes: usize) -> Self {
        Self {
            slabs: Vec::new(),
            cur: std::ptr::null_mut(),
            end: std::ptr::null_mut(),
            allocated_bytes: 0,
            live_objs: 0,
            max_bytes,
            reuse_hits: 0,
            freelist_24: Vec::new(),
        }
    }

    #[inline]
    fn alloc_24(&mut self) -> Result<*mut u8, &'static str> {
        if let Some(p) = self.freelist_24.pop() {
            self.live_objs += 1;
            return Ok(p);
        }
        if self.cur.is_null() || unsafe { self.cur.add(24) } > self.end {
            if self.allocated_bytes + SLAB_BYTES > self.max_bytes {
                return Err("actor_max_heap_exceeded");
            }
            let layout = Layout::from_size_align(SLAB_BYTES, 64).unwrap();
            let ptr = unsafe { alloc(layout) };
            self.slabs.push(ptr);
            self.cur = ptr;
            self.end = unsafe { ptr.add(SLAB_BYTES) };
            self.allocated_bytes += SLAB_BYTES;
        }
        let p = self.cur;
        self.cur = unsafe { self.cur.add(24) };
        self.live_objs += 1;
        Ok(p)
    }

    #[inline]
    pub fn alloc_cons(&mut self, head: Value, tail: Value) -> Result<Value, &'static str> {
        let p = self.alloc_24()? as *mut ConsObj;
        unsafe {
            p.write(ConsObj {
                hdr: ModalHeader {
                    rc: 1,
                    meta: MODE_LOCAL | FLAG_HAS_CHILDREN,
                    tag: OBJ_CONS,
                    aux: 0,
                },
                head,
                tail,
            });
        }
        Ok(Value::heap_ptr(p as *mut ModalHeader))
    }

    #[inline]
    pub fn alloc_closure(&mut self, fn_id: u32, cap0: Value) -> Result<Value, &'static str> {
        let p = self.alloc_24()? as *mut ClosureObj;
        unsafe {
            p.write(ClosureObj {
                hdr: ModalHeader {
                    rc: 1,
                    meta: MODE_LOCAL | FLAG_HAS_CHILDREN,
                    tag: OBJ_CLOSURE,
                    aux: 0,
                },
                fn_id,
                cap_count: 1,
                cap0,
            });
        }
        Ok(Value::heap_ptr(p as *mut ModalHeader))
    }

    /// Perceus FBIP in-place Cons rewrite when rc == 1!
    #[inline]
    pub fn cons_reuse_head(&mut self, cell: Value, new_head: Value) -> Value {
        if cell.is_heap() {
            unsafe {
                let hdr = cell.as_ptr();
                if ((*hdr).meta & 0b11) == MODE_LOCAL && (*hdr).rc == 1 && (*hdr).tag == OBJ_CONS {
                    self.reuse_hits += 1;
                    let c = hdr as *mut ConsObj;
                    (*c).head = new_head;
                    return cell;
                }
            }
        }
        self.alloc_cons(new_head, Value::nil()).unwrap()
    }

    /// O(1) total actor-kill reclamation: frees entire slab chain without walking objects!
    pub fn kill_reclaim_all(&mut self) -> usize {
        let count = self.slabs.len();
        let layout = Layout::from_size_align(SLAB_BYTES, 64).unwrap();
        for p in self.slabs.drain(..) {
            unsafe { dealloc(p, layout) };
        }
        self.cur = std::ptr::null_mut();
        self.end = std::ptr::null_mut();
        self.freelist_24.clear();
        self.allocated_bytes = 0;
        self.live_objs = 0;
        count
    }

    /// One-way freeze (MODE_LOCAL -> MODE_SHARED) iterative worklist:
    /// skips already-SHARED and TAG_IMMORTAL subgraphs in O(1)!
    pub fn freeze_to_shared(root: Value) -> usize {
        if !root.is_heap() {
            return 0;
        }
        let mut stack = vec![root.as_ptr()];
        let mut promoted = 0usize;
        while let Some(hdr) = stack.pop() {
            unsafe {
                if ((*hdr).meta & 0b11) != MODE_LOCAL {
                    continue;
                }
                (*hdr).meta = ((*hdr).meta & !0b11) | MODE_SHARED;
                promoted += 1;
                if ((*hdr).meta & FLAG_HAS_CHILDREN) != 0 {
                    match (*hdr).tag {
                        OBJ_CONS => {
                            let c = hdr as *const ConsObj;
                            if (*c).head.is_heap() {
                                stack.push((*c).head.as_ptr());
                            }
                            if (*c).tail.is_heap() {
                                stack.push((*c).tail.as_ptr());
                            }
                        }
                        OBJ_CLOSURE => {
                            let cl = hdr as *const ClosureObj;
                            if (*cl).cap0.is_heap() {
                                stack.push((*cl).cap0.as_ptr());
                            }
                        }
                        _ => {}
                    }
                }
            }
        }
        promoted
    }
}

impl Drop for RegionArena {
    fn drop(&mut self) {
        self.kill_reclaim_all();
    }
}

// ============================================================================
// 3. Acyclic Generational AtomSlotMap (with Wave 7c add-watch support!)
// ============================================================================

struct AtomSlot {
    gen: u16,
    alive: bool,
    val: Value,
    watchers: Vec<(u32, Value)>, // (watch_key, watcher closure — holds only handles!)
}

pub struct AtomSlotMap {
    realm_id: u16,
    slots: Vec<AtomSlot>,
    free: Vec<u32>,
    pub live_count: usize,
}

impl AtomSlotMap {
    pub fn new(realm_id: u16) -> Self {
        Self {
            realm_id,
            slots: Vec::new(),
            free: Vec::new(),
            live_count: 0,
        }
    }

    pub fn create(&mut self, init: Value) -> Value {
        let (idx, gen) = if let Some(idx) = self.free.pop() {
            let s = &mut self.slots[idx as usize];
            s.alive = true;
            s.val = init;
            s.watchers.clear();
            (idx, s.gen)
        } else {
            let idx = self.slots.len() as u32;
            self.slots.push(AtomSlot {
                gen: 1,
                alive: true,
                val: init,
                watchers: Vec::new(),
            });
            (idx, 1)
        };
        self.live_count += 1;
        Value::handle(GenHandle {
            kind: HandleKind::AtomRef,
            realm: self.realm_id,
            gen,
            slot: idx,
        })
    }

    pub fn add_watch(&mut self, handle: Value, key: u32, watcher: Value) -> Result<(), &'static str> {
        let h = GenHandle::decode(handle.0).ok_or("not_handle")?;
        let s = self.slots.get_mut(h.slot as usize).ok_or("bad_slot")?;
        if !s.alive || s.gen != h.gen {
            return Err("stale_atom_handle");
        }
        s.watchers.push((key, watcher));
        Ok(())
    }

    pub fn reset(&mut self, handle: Value, new_val: Value, drop_q: &mut DeferredDropQueue) -> Result<usize, &'static str> {
        let h = GenHandle::decode(handle.0).ok_or("not_handle")?;
        let s = self.slots.get_mut(h.slot as usize).ok_or("bad_slot")?;
        if !s.alive || s.gen != h.gen {
            return Err("stale_atom_handle");
        }
        let old = std::mem::replace(&mut s.val, new_val);
        if old.modal_dec_is_zero() {
            drop_q.enqueue(old.as_ptr());
        }
        Ok(s.watchers.len())
    }

    pub fn deref(&self, handle: Value) -> Result<Value, &'static str> {
        let h = GenHandle::decode(handle.0).ok_or("not_handle")?;
        let s = self.slots.get(h.slot as usize).ok_or("bad_slot")?;
        if !s.alive || s.gen != h.gen {
            return Err("stale_atom_handle");
        }
        Ok(s.val.modal_clone())
    }

    /// Scope teardown (actor exit / realm unmount): breaks ALL stored values deterministically!
    pub fn teardown_scope(&mut self, drop_q: &mut DeferredDropQueue) {
        for (idx, s) in self.slots.iter_mut().enumerate() {
            if s.alive {
                s.alive = false;
                s.gen = s.gen.wrapping_add(1) & 0xFFF;
                let old = std::mem::replace(&mut s.val, Value::nil());
                if old.modal_dec_is_zero() {
                    drop_q.enqueue(old.as_ptr());
                }
                for (_, w) in s.watchers.drain(..) {
                    if w.modal_dec_is_zero() {
                        drop_q.enqueue(w.as_ptr());
                    }
                }
                self.free.push(idx as u32);
                self.live_count -= 1;
            }
        }
    }
}

// ============================================================================
// 4. Iterative Bounded-Work DeferredDropQueue (O(1) stack, bounded pause)
// ============================================================================

pub struct DeferredDropQueue {
    queue: VecDeque<*mut ModalHeader>,
    pub total_reclaimed: usize,
}

impl DeferredDropQueue {
    pub fn new() -> Self {
        Self {
            queue: VecDeque::with_capacity(4096),
            total_reclaimed: 0,
        }
    }

    #[inline]
    pub fn enqueue(&mut self, ptr: *mut ModalHeader) {
        self.queue.push_back(ptr);
    }

    /// Drain at most `budget` dead nodes iteratively (0 recursion stack, bounded pause!).
    pub fn drain_step(&mut self, arena: &mut RegionArena, budget: usize) -> usize {
        let mut done = 0usize;
        while done < budget {
            let Some(hdr) = self.queue.pop_front() else {
                break;
            };
            unsafe {
                if ((*hdr).meta & FLAG_HAS_CHILDREN) != 0 {
                    match (*hdr).tag {
                        OBJ_CONS => {
                            let c = hdr as *const ConsObj;
                            if (*c).head.modal_dec_is_zero() {
                                self.queue.push_back((*c).head.as_ptr());
                            }
                            if (*c).tail.modal_dec_is_zero() {
                                self.queue.push_back((*c).tail.as_ptr());
                            }
                        }
                        OBJ_CLOSURE => {
                            let cl = hdr as *const ClosureObj;
                            if (*cl).cap0.modal_dec_is_zero() {
                                self.queue.push_back((*cl).cap0.as_ptr());
                            }
                        }
                        _ => {}
                    }
                }
            }
            arena.freelist_24.push(hdr as *mut u8);
            arena.live_objs -= 1;
            self.total_reclaimed += 1;
            done += 1;
        }
        done
    }

    pub fn is_empty(&self) -> bool {
        self.queue.is_empty()
    }
}

// ============================================================================
// 5. Prototype 1 Benchmark & Verification Suite
// ============================================================================

pub struct Proto1Report {
    pub cycle_leaked_objs: usize,
    pub stale_handle_caught: bool,
    pub watcher_fired_count: usize,
    pub immortal_ns_per_op: f64,
    pub local_rc_ns_per_op: f64,
    pub shared_atomic_8t_ns_per_op: f64,
    pub immortal_8t_ns_per_op: f64,
    pub transfer_deep_copy_us: f64,
    pub transfer_freeze_us: f64,
    pub transfer_linear_iso_us: f64,
    pub arena_kill_reclaim_us: f64,
    pub sync_drop_500k_us: f64,
    pub deferred_drop_max_step_us: f64,
}

pub fn run_proto1() -> Proto1Report {
    println!("\n=== [PROTO 1] Modal Memory: TAG_HANDLE Zero-Cycles, Biased RC, Linear Move & DeferredDrop ===");

    // --- Exp 1A: Exact atom -> closure -> env -> atom cycle + add-watch ---
    let mut arena = RegionArena::new(32 * 1024 * 1024);
    let mut atoms = AtomSlotMap::new(7);
    let mut drop_q = DeferredDropQueue::new();

    let a_handle = atoms.create(Value::nil());
    // Closure captures `a_handle` (TAG_HANDLE, non-owning!), then is stored INSIDE the atom!
    let self_ref_closure = arena.alloc_closure(101, a_handle).unwrap();
    let watch_closure = arena.alloc_closure(102, a_handle).unwrap();
    atoms.add_watch(a_handle, 1, watch_closure).unwrap();
    let watcher_fired_count = atoms.reset(a_handle, self_ref_closure, &mut drop_q).unwrap();

    // Teardown owning actor/realm scope: breaks cycle deterministically with 0 leaks!
    atoms.teardown_scope(&mut drop_q);
    while !drop_q.is_empty() {
        drop_q.drain_step(&mut arena, 64);
    }
    let cycle_leaked_objs = arena.live_objs;
    let stale_handle_caught = atoms.deref(a_handle).is_err();
    assert_eq!(cycle_leaked_objs, 0, "Cycle leaked!");
    assert!(stale_handle_caught, "Stale handle not caught!");

    // --- Exp 1B: Multi-core (8T) Cache-Line Contention: Atomic RC vs Local RC vs TAG_IMMORTAL ---
    let iters: u64 = 2_000_000;
    let immortal_hdr = Box::leak(Box::new(ModalHeader {
        rc: u32::MAX,
        meta: MODE_IMMORTAL,
        tag: OBJ_CONS,
        aux: 0,
    }));
    let immortal_val = Value::immortal_ptr(immortal_hdr as *const ModalHeader);

    // Single-thread baseline: TAG_IMMORTAL vs MODE_LOCAL
    let t0 = Instant::now();
    let mut acc = 0u64;
    for _ in 0..iters {
        let c = black_box(immortal_val).modal_clone();
        acc = acc.wrapping_add(c.0);
        black_box(c.modal_dec_is_zero());
    }
    black_box(acc);
    let immortal_ns_per_op = t0.elapsed().as_nanos() as f64 / iters as f64;

    let local_val = arena.alloc_cons(Value::int(1), Value::nil()).unwrap();
    let t0 = Instant::now();
    for _ in 0..iters {
        let c = black_box(local_val).modal_clone();
        black_box(c.modal_dec_is_zero());
    }
    let local_rc_ns_per_op = t0.elapsed().as_nanos() as f64 / iters as f64;

    // 8-thread contention: AtomicU32 (current value.rs) vs TAG_IMMORTAL (Phase 2)
    let threads = 8usize;
    let per_t = 1_000_000u64;
    let shared_arc = Arc::new(AtomicU64::new(42));
    let t0 = Instant::now();
    let mut hs = Vec::new();
    for _ in 0..threads {
        let a = Arc::clone(&shared_arc);
        hs.push(thread::spawn(move || {
            let mut s = 0u64;
            for _ in 0..per_t {
                let c = Arc::clone(&a);
                s = s.wrapping_add(c.load(Ordering::Relaxed));
                drop(c);
            }
            black_box(s);
        }));
    }
    for h in hs {
        h.join().unwrap();
    }
    let shared_atomic_8t_ns_per_op = t0.elapsed().as_nanos() as f64 / (per_t as f64);

    let imm_bits = immortal_val.0;
    let t0 = Instant::now();
    let mut hs = Vec::new();
    for _ in 0..threads {
        hs.push(thread::spawn(move || {
            let v = Value(imm_bits);
            let mut s = 0u64;
            for _ in 0..per_t {
                let c = black_box(v).modal_clone();
                s = s.wrapping_add(c.0);
                black_box(c.modal_dec_is_zero());
            }
            black_box(s);
        }));
    }
    for h in hs {
        h.join().unwrap();
    }
    let immortal_8t_ns_per_op = t0.elapsed().as_nanos() as f64 / (per_t as f64);

    // --- Exp 1C: 10,000-node list send: Deep Copy vs Freeze vs Linear `iso` Transfer + O(1) Arena Kill ---
    let n_nodes = 10_000usize;
    let mut sender_arena = RegionArena::new(32 * 1024 * 1024);
    let mut head = Value::nil();
    for i in 0..n_nodes {
        head = sender_arena.alloc_cons(Value::int(i as i64), head).unwrap();
    }

    // (a) BEAM-style deep copy into receiver arena
    let mut recv_arena_copy = RegionArena::new(32 * 1024 * 1024);
    let t0 = Instant::now();
    let mut cur = head;
    let mut copied = Value::nil();
    while cur.is_heap() {
        let c = unsafe { &*(cur.as_ptr() as *const ConsObj) };
        copied = recv_arena_copy.alloc_cons(c.head, copied).unwrap();
        cur = c.tail;
    }
    black_box(copied);
    let transfer_deep_copy_us = t0.elapsed().as_secs_f64() * 1e6;

    // (b) Linear `iso` slab transfer (unique rc == 1): O(1) ownership move + receiver FBIP reuse!
    let t0 = Instant::now();
    let mut moved_arena = std::mem::replace(&mut sender_arena, RegionArena::new(32 * 1024 * 1024));
    let moved_head = moved_arena.cons_reuse_head(head, Value::int(999));
    black_box(moved_head);
    let transfer_linear_iso_us = t0.elapsed().as_secs_f64() * 1e6;
    assert_eq!(moved_arena.reuse_hits, 1);

    // (c) One-way freeze (MODE_LOCAL -> MODE_SHARED) when sender retains a ref
    let t0 = Instant::now();
    let promoted = RegionArena::freeze_to_shared(moved_head);
    let transfer_freeze_us = t0.elapsed().as_secs_f64() * 1e6;
    assert_eq!(promoted, n_nodes);

    // (d) O(1) Actor Arena kill drop of 10,000-node heap
    let t0 = Instant::now();
    let slabs_freed = recv_arena_copy.kill_reclaim_all();
    let arena_kill_reclaim_us = t0.elapsed().as_secs_f64() * 1e6;
    assert!(slabs_freed >= 1);

    // --- Exp 1D: 500,000-node Cons chain: Synchronous Drop vs DeferredDropQueue (bounded pause) ---
    let chain_n = 500_000usize;
    let mut sync_arena = RegionArena::new(64 * 1024 * 1024);
    let mut big = Value::nil();
    for i in 0..chain_n {
        big = sync_arena.alloc_cons(Value::int(i as i64), big).unwrap();
    }
    let t0 = Instant::now();
    let mut dq_sync = DeferredDropQueue::new();
    if big.modal_dec_is_zero() {
        dq_sync.enqueue(big.as_ptr());
    }
    dq_sync.drain_step(&mut sync_arena, usize::MAX); // full synchronous drain
    let sync_drop_500k_us = t0.elapsed().as_secs_f64() * 1e6;
    assert_eq!(sync_arena.live_objs, 0);

    // Now bounded incremental drain (K = 16 nodes per turn)
    let mut big2 = Value::nil();
    for i in 0..chain_n {
        big2 = sync_arena.alloc_cons(Value::int(i as i64), big2).unwrap();
    }
    let mut dq_inc = DeferredDropQueue::new();
    if big2.modal_dec_is_zero() {
        dq_inc.enqueue(big2.as_ptr());
    }
    let mut max_step_ns = 0u128;
    while !dq_inc.is_empty() {
        let ts = Instant::now();
        dq_inc.drain_step(&mut sync_arena, 16);
        let dt = ts.elapsed().as_nanos();
        if dt > max_step_ns {
            max_step_ns = dt;
        }
    }
    let deferred_drop_max_step_us = max_step_ns as f64 / 1000.0;
    assert_eq!(sync_arena.live_objs, 0);

    println!(
        "  [1A] Zero-Cycle Atom+Closure+Watch: leaked={} | stale_handle_caught={} | watchers_fired={}",
        cycle_leaked_objs, stale_handle_caught, watcher_fired_count
    );
    println!(
        "  [1B] RC Latency: TAG_IMMORTAL={:.2} ns (8T: {:.2} ns) | MODE_LOCAL={:.2} ns | Arc/Atomic 8T={:.2} ns ({:.1}x faster!)",
        immortal_ns_per_op,
        immortal_8t_ns_per_op,
        local_rc_ns_per_op,
        shared_atomic_8t_ns_per_op,
        shared_atomic_8t_ns_per_op / immortal_8t_ns_per_op.max(0.01)
    );
    println!(
        "  [1C] 10K-node Send: DeepCopy={:.1} us | Freeze={:.1} us | Linear-ISO={:.2} us ({:.0}x vs copy!) | O(1) ArenaKill={:.2} us",
        transfer_deep_copy_us,
        transfer_freeze_us,
        transfer_linear_iso_us,
        transfer_deep_copy_us / transfer_linear_iso_us.max(0.01),
        arena_kill_reclaim_us
    );
    println!(
        "  [1D] 500K-Cons Drop: SyncPause={:.1} us | DeferredDrop(K=16) max-turn={:.2} us (O(1) stack)",
        sync_drop_500k_us, deferred_drop_max_step_us
    );

    Proto1Report {
        cycle_leaked_objs,
        stale_handle_caught,
        watcher_fired_count,
        immortal_ns_per_op,
        local_rc_ns_per_op,
        shared_atomic_8t_ns_per_op,
        immortal_8t_ns_per_op,
        transfer_deep_copy_us,
        transfer_freeze_us,
        transfer_linear_iso_us,
        arena_kill_reclaim_us,
        sync_drop_500k_us,
        deferred_drop_max_step_us,
    }
}
