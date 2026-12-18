//! 64-bit NaN-boxed Value representation, Atom Interner, Shape-backed Maps,
//! 32-way CHAMP Persistent Maps, and Perceus-style FBIP (Functional But In-Place) RC.

use std::collections::HashMap;
use std::fmt;
use std::hash::{Hash, Hasher};
use std::sync::atomic::{AtomicBool, AtomicPtr, AtomicU32, AtomicU64, AtomicUsize, Ordering};
use crate::numeric::{BigInt, Decimal, Ratio};
#[cfg(target_arch = "wasm32")]
use std::cell::{Cell, UnsafeCell};
use std::sync::{Arc, Mutex, OnceLock, RwLock};

/// Single-threaded lock-free interior mutability wrapper for `wasm32`.
/// WebAssembly (`wasm32-wasip1` without atomics) is strictly single-threaded,
/// so replacing `RwLock` with `UnsafeCell` eliminates lock overhead in `Wasmi`.
#[cfg(target_arch = "wasm32")]
struct FastTable<T>(UnsafeCell<T>);
#[cfg(target_arch = "wasm32")]
unsafe impl<T> Sync for FastTable<T> {}
#[cfg(target_arch = "wasm32")]
impl<T> FastTable<T> {
    fn new(v: T) -> Self { Self(UnsafeCell::new(v)) }
    #[inline(always)]
    fn read_ref(&self) -> &T { unsafe { &*self.0.get() } }
    #[inline(always)]
    fn write_mut(&self) -> &mut T { unsafe { &mut *self.0.get() } }
}

/// Lock-free single-threaded RC counter on `wasm32` (`Cell<u32>`), atomic on native.
#[cfg(target_arch = "wasm32")]
#[repr(transparent)]
pub struct RcCount(Cell<u32>);
#[cfg(target_arch = "wasm32")]
impl RcCount {
    #[inline(always)]
    pub const fn new(v: u32) -> Self { Self(Cell::new(v)) }
    #[inline(always)]
    pub fn load(&self, _ord: Ordering) -> u32 { self.0.get() }
    #[inline(always)]
    pub fn store(&self, v: u32, _ord: Ordering) { self.0.set(v); }
    #[inline(always)]
    pub fn fetch_add(&self, n: u32, _ord: Ordering) -> u32 {
        let cur = self.0.get();
        self.0.set(cur.wrapping_add(n));
        cur
    }
    #[inline(always)]
    pub fn fetch_sub(&self, n: u32, _ord: Ordering) -> u32 {
        let cur = self.0.get();
        self.0.set(cur.wrapping_sub(n));
        cur
    }
}
#[cfg(not(target_arch = "wasm32"))]
pub type RcCount = AtomicU32;

// ============================================================================
// 64-bit NaN-Boxed Value Layout (exact 8 bytes)
// ============================================================================
//
// IEEE-754 double has exponent bits [62:52] = 0x7FF for NaN/Inf.
// We reserve quiet NaN prefix: 0x7FF8_0000_0000_0000 (bits 62..51 all 1, sign bit 63 = 0 or 1).
// Specifically:
//   If (bits & QNAN_MASK) != QNAN_MASK  => unboxed IEEE-754 f64!
//   Otherwise, bits[63] + bits[50:48] give 4 tag bits (16 tags), and bits[47:0] hold 48-bit payload:
//     QNAN_SPECIAL   = 0x7FF8_0000_0000_0000 | (0 << 48)  -> nil=0, false=1, true=2, empty_list=3
//     QNAN_INT       = 0x7FF8_0000_0000_0000 | (1 << 48)  -> 48-bit signed i48 in bits[47:0]
//     QNAN_ATOM      = 0x7FF8_0000_0000_0000 | (2 << 48)  -> 32-bit AtomId in bits[31:0]
//     QNAN_SHORT_STR = 0x7FF8_0000_0000_0000 | (3 << 48)  -> 0..=5 inline UTF-8 bytes!
//                      bits[47:40] = len (0..=5), bits[39:0] = up to 5 UTF-8 bytes
//     QNAN_PTR       = 0xFFF8_0000_0000_0000              -> 48-bit canonical heap pointer (*const HeapObj)

const QNAN_MASK: u64 = 0x7FF8_0000_0000_0000;
const TAG_MASK: u64 = 0xFFFF_0000_0000_0000;
const PAYLOAD_MASK: u64 = 0x0000_FFFF_FFFF_FFFF;

#[cfg(all(target_os = "android", target_arch = "aarch64"))]
static ANDROID_HEAP_TOP_MASK: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

const TAG_SPECIAL: u64 = 0x7FF8_0000_0000_0000;
const TAG_INT: u64 = 0x7FF9_0000_0000_0000;
const TAG_ATOM: u64 = 0x7FFA_0000_0000_0000;
const TAG_SHORT_STR: u64 = 0x7FFB_0000_0000_0000;
const TAG_SYM: u64 = 0x7FFC_0000_0000_0000;
const TAG_ATOM_REF: u64 = 0x7FFD_0000_0000_0000; // 48-bit counted generational handle
const TAG_PRIM: u64 = 0x7FFE_0000_0000_0000;     // First-class kernel primitive: (fast_id:u16 << 32) | atom_id:u32
const TAG_PTR: u64 = 0xFFF8_0000_0000_0000;
const TAG_IMMORTAL: u64 = 0xFFF9_0000_0000_0000; // Read-only immortal heap obj (0 atomic RC in Clone/Drop!)
const TAG_ARENA: u64 = 0xFFFA_0000_0000_0000;    // Ephemeral request-arena heap obj (0 atomic RC, bulk reset!)

const SPECIAL_NIL: u64 = TAG_SPECIAL | 0;
const SPECIAL_FALSE: u64 = TAG_SPECIAL | 1;
const SPECIAL_TRUE: u64 = TAG_SPECIAL | 2;
const SPECIAL_EMPTY_LIST: u64 = TAG_SPECIAL | 3;

const I48_MIN: i64 = -(1i64 << 47);
const I48_MAX: i64 = (1i64 << 47) - 1;

// Perceus FBIP empirical counters
pub static FBIP_REUSE_HITS: AtomicU64 = AtomicU64::new(0);
pub static FBIP_CLONES: AtomicU64 = AtomicU64::new(0);
pub static IMMORTAL_OBJECTS: AtomicU64 = AtomicU64::new(0);

pub fn reset_fbip_counters() {
    FBIP_REUSE_HITS.store(0, Ordering::Relaxed);
    FBIP_CLONES.store(0, Ordering::Relaxed);
}

pub fn fbip_stats() -> (u64, u64) {
    (
        FBIP_REUSE_HITS.load(Ordering::Relaxed),
        FBIP_CLONES.load(Ordering::Relaxed),
    )
}

// Compile-time guarantee: Value is strictly 8 bytes.
const _: () = assert!(std::mem::size_of::<Value>() == 8);

/// 32-bit interned atom/keyword identifier.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct AtomId(pub u32);

/// Shape (hidden class) identifier for fixed-layout immutable ShapeMaps.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct ShapeId(pub u32);

/// Global atom/keyword interner (O(1) integer equality & hashing).
pub struct AtomTable {
    map: HashMap<String, AtomId>,
    names: Vec<String>,
}

impl AtomTable {
    fn new() -> Self {
        Self {
            map: HashMap::with_capacity(512),
            names: Vec::with_capacity(512),
        }
    }

    pub fn intern(&mut self, name: &str) -> AtomId {
        if let Some(&id) = self.map.get(name) {
            return id;
        }
        let id = AtomId(self.names.len() as u32);
        let owned = name.to_string();
        self.map.insert(owned.clone(), id);
        self.names.push(owned);
        id
    }

    pub fn get_name(&self, id: AtomId) -> &str {
        &self.names[id.0 as usize]
    }

    pub fn len(&self) -> usize {
        self.names.len()
    }

    pub fn all_names(&self) -> &[String] {
        &self.names
    }
}

#[cfg(not(target_arch = "wasm32"))]
static GLOBAL_ATOMS: OnceLock<RwLock<AtomTable>> = OnceLock::new();
#[cfg(target_arch = "wasm32")]
static GLOBAL_ATOMS: OnceLock<FastTable<AtomTable>> = OnceLock::new();

#[cfg(not(target_arch = "wasm32"))]
fn atoms() -> &'static RwLock<AtomTable> {
    GLOBAL_ATOMS.get_or_init(|| RwLock::new(AtomTable::new()))
}
#[cfg(target_arch = "wasm32")]
#[inline(always)]
fn atoms() -> &'static FastTable<AtomTable> {
    GLOBAL_ATOMS.get_or_init(|| FastTable::new(AtomTable::new()))
}

pub fn intern_atom(name: &str) -> AtomId {
    #[cfg(target_arch = "wasm32")]
    {
        let w = atoms().write_mut();
        if let Some(&id) = w.map.get(name) {
            return id;
        }
        w.intern(name)
    }
    #[cfg(not(target_arch = "wasm32"))]
    {
        {
            let r = atoms().read().unwrap();
            if let Some(&id) = r.map.get(name) {
                return id;
            }
        }
        let mut w = atoms().write().unwrap();
        w.intern(name)
    }
}

pub fn atom_name(id: AtomId) -> String {
    #[cfg(target_arch = "wasm32")]
    { atoms().read_ref().get_name(id).to_string() }
    #[cfg(not(target_arch = "wasm32"))]
    { atoms().read().unwrap().get_name(id).to_string() }
}

pub fn atom_count() -> usize {
    #[cfg(target_arch = "wasm32")]
    { atoms().read_ref().len() }
    #[cfg(not(target_arch = "wasm32"))]
    { atoms().read().unwrap().len() }
}

pub fn snapshot_atoms() -> Vec<String> {
    #[cfg(target_arch = "wasm32")]
    { atoms().read_ref().all_names().to_vec() }
    #[cfg(not(target_arch = "wasm32"))]
    { atoms().read().unwrap().all_names().to_vec() }
}

pub fn preload_atoms(names: &[String]) {
    #[cfg(target_arch = "wasm32")]
    {
        let w = atoms().write_mut();
        for n in names {
            w.intern(n);
        }
    }
    #[cfg(not(target_arch = "wasm32"))]
    {
        let mut w = atoms().write().unwrap();
        for n in names {
            w.intern(n);
        }
    }
}

pub fn preload_atoms_remapped<S: AsRef<str>>(names: &[S]) -> Vec<AtomId> {
    let mut remap = Vec::with_capacity(names.len());
    #[cfg(target_arch = "wasm32")]
    {
        let w = atoms().write_mut();
        w.names.reserve(names.len());
        w.map.reserve(names.len());
        for n in names {
            remap.push(w.intern(n.as_ref()));
        }
    }
    #[cfg(not(target_arch = "wasm32"))]
    {
        let mut w = atoms().write().unwrap();
        w.names.reserve(names.len());
        w.map.reserve(names.len());
        for n in names {
            remap.push(w.intern(n.as_ref()));
        }
    }
    remap
}

/// Global Shape (hidden-class) registry for fixed-schema maps (ANF nodes, spans, envs).
#[derive(Debug, Clone)]
pub struct ShapeDesc {
    pub keys: Vec<AtomId>,
}

struct ShapeRegistry {
    by_keys: HashMap<Vec<AtomId>, ShapeId>,
    descs: Vec<ShapeDesc>,
    /// V8-style hidden-class transition edges: `(from_shape_or_MAX, added_key) -> next_shape`.
    transitions: HashMap<(u32, AtomId), ShapeId>,
}

#[cfg(not(target_arch = "wasm32"))]
static GLOBAL_SHAPES: OnceLock<RwLock<ShapeRegistry>> = OnceLock::new();
#[cfg(target_arch = "wasm32")]
static GLOBAL_SHAPES: OnceLock<FastTable<ShapeRegistry>> = OnceLock::new();

#[cfg(not(target_arch = "wasm32"))]
fn shapes() -> &'static RwLock<ShapeRegistry> {
    GLOBAL_SHAPES.get_or_init(|| {
        RwLock::new(ShapeRegistry {
            by_keys: HashMap::with_capacity(32),
            descs: Vec::with_capacity(32),
            transitions: HashMap::with_capacity(64),
        })
    })
}
#[cfg(target_arch = "wasm32")]
#[inline(always)]
fn shapes() -> &'static FastTable<ShapeRegistry> {
    GLOBAL_SHAPES.get_or_init(|| {
        FastTable::new(ShapeRegistry {
            by_keys: HashMap::with_capacity(128),
            descs: Vec::with_capacity(128),
            transitions: HashMap::with_capacity(256),
        })
    })
}

pub fn register_shape(keys: &[AtomId]) -> ShapeId {
    #[cfg(target_arch = "wasm32")]
    {
        let w = shapes().write_mut();
        if let Some(&id) = w.by_keys.get(keys) {
            return id;
        }
        let id = ShapeId(w.descs.len() as u32);
        w.by_keys.insert(keys.to_vec(), id);
        w.descs.push(ShapeDesc { keys: keys.to_vec() });
        id
    }
    #[cfg(not(target_arch = "wasm32"))]
    {
        {
            let r = shapes().read().unwrap();
            if let Some(&id) = r.by_keys.get(keys) {
                return id;
            }
        }
        let mut w = shapes().write().unwrap();
        if let Some(&id) = w.by_keys.get(keys) {
            return id;
        }
        let id = ShapeId(w.descs.len() as u32);
        w.by_keys.insert(keys.to_vec(), id);
        w.descs.push(ShapeDesc { keys: keys.to_vec() });
        id
    }
}

pub fn snapshot_shapes() -> Vec<Vec<AtomId>> {
    #[cfg(target_arch = "wasm32")]
    { shapes().read_ref().descs.iter().map(|d| d.keys.clone()).collect() }
    #[cfg(not(target_arch = "wasm32"))]
    { shapes().read().unwrap().descs.iter().map(|d| d.keys.clone()).collect() }
}

/// V8-style hidden-class transition: `(from_shape, new_key) -> next_shape`.
/// Caps ShapeMap transitions at 16 keys; larger dynamic maps promote to CHAMP.
pub const MAX_TRANSITION_SHAPE_KEYS: usize = 16;

pub fn shape_transition(from: Option<ShapeId>, key: AtomId) -> Option<ShapeId> {
    let from_id = from.map(|s| s.0).unwrap_or(u32::MAX);
    #[cfg(target_arch = "wasm32")]
    {
        let w = shapes().write_mut();
        if let Some(&next) = w.transitions.get(&(from_id, key)) {
            return Some(next);
        }
        let mut next_keys = match from {
            Some(sid) => {
                let existing = &w.descs[sid.0 as usize].keys;
                if existing.len() >= MAX_TRANSITION_SHAPE_KEYS {
                    return None;
                }
                let mut v = Vec::with_capacity(existing.len() + 1);
                v.extend_from_slice(existing);
                v
            }
            None => Vec::with_capacity(1),
        };
        next_keys.push(key);
        let next_sid = if let Some(&id) = w.by_keys.get(&next_keys) {
            id
        } else {
            let id = ShapeId(w.descs.len() as u32);
            w.by_keys.insert(next_keys.clone(), id);
            w.descs.push(ShapeDesc { keys: next_keys });
            id
        };
        w.transitions.insert((from_id, key), next_sid);
        Some(next_sid)
    }
    #[cfg(not(target_arch = "wasm32"))]
    {
        {
            let r = shapes().read().unwrap();
            if let Some(&next) = r.transitions.get(&(from_id, key)) {
                return Some(next);
            }
        }
        let mut w = shapes().write().unwrap();
        if let Some(&next) = w.transitions.get(&(from_id, key)) {
            return Some(next);
        }
        let mut next_keys = match from {
            Some(sid) => {
                let existing = &w.descs[sid.0 as usize].keys;
                if existing.len() >= MAX_TRANSITION_SHAPE_KEYS {
                    return None;
                }
                let mut v = Vec::with_capacity(existing.len() + 1);
                v.extend_from_slice(existing);
                v
            }
            None => Vec::with_capacity(1),
        };
        next_keys.push(key);
        let next_sid = if let Some(&id) = w.by_keys.get(&next_keys) {
            id
        } else {
            let id = ShapeId(w.descs.len() as u32);
            w.by_keys.insert(next_keys.clone(), id);
            w.descs.push(ShapeDesc { keys: next_keys });
            id
        };
        w.transitions.insert((from_id, key), next_sid);
        Some(next_sid)
    }
}

#[cfg(not(target_arch = "wasm32"))]
#[derive(Clone, Copy)]
struct ShapeSlotCacheEntry {
    shape: u32,
    key: u32,
    /// `>= 0` = slot index, `-1` = key absent in shape
    slot: i16,
}

#[cfg(not(target_arch = "wasm32"))]
const SHAPE_SLOT_CACHE_LEN: usize = 256;

#[cfg(not(target_arch = "wasm32"))]
thread_local! {
    static SHAPE_SLOT_CACHE: std::cell::UnsafeCell<[ShapeSlotCacheEntry; SHAPE_SLOT_CACHE_LEN]> =
        const {
            std::cell::UnsafeCell::new(
                [ShapeSlotCacheEntry { shape: u32::MAX, key: u32::MAX, slot: -1 }; SHAPE_SLOT_CACHE_LEN]
            )
        };
}

#[inline]
pub fn shape_slot(shape: ShapeId, key: AtomId) -> Option<usize> {
    #[cfg(target_arch = "wasm32")]
    { shapes().read_ref().descs[shape.0 as usize].keys.iter().position(|&k| k == key) }
    #[cfg(not(target_arch = "wasm32"))]
    {
        // Registered ShapeId -> keys mappings are immutable for process lifetime,
        // so a direct-mapped thread-local cache eliminates the global RwLock and
        // linear key scan on hot ShapeMap keyword lookups.
        let idx = ((shape.0.wrapping_mul(2654435761)) ^ key.0.wrapping_mul(40503)) as usize
            & (SHAPE_SLOT_CACHE_LEN - 1);
        let cached = SHAPE_SLOT_CACHE.with(|cell| {
            // SAFETY: thread-local, non-reentrant read/write of Copy struct.
            let entry = unsafe { (&*cell.get())[idx] };
            if entry.shape == shape.0 && entry.key == key.0 {
                Some(entry.slot)
            } else {
                None
            }
        });
        if let Some(s) = cached {
            return if s >= 0 { Some(s as usize) } else { None };
        }
        let found = {
            let r = shapes().read().unwrap();
            r.descs[shape.0 as usize].keys.iter().position(|&k| k == key)
        };
        let encoded: i16 = found.map(|i| i as i16).unwrap_or(-1);
        SHAPE_SLOT_CACHE.with(|cell| {
            // SAFETY: thread-local, non-reentrant write of Copy struct.
            unsafe {
                (&mut *cell.get())[idx] = ShapeSlotCacheEntry {
                    shape: shape.0,
                    key: key.0,
                    slot: encoded,
                };
            }
        });
        found
    }
}

pub fn shape_keys(shape: ShapeId) -> Vec<AtomId> {
    #[cfg(target_arch = "wasm32")]
    { shapes().read_ref().descs[shape.0 as usize].keys.clone() }
    #[cfg(not(target_arch = "wasm32"))]
    { shapes().read().unwrap().descs[shape.0 as usize].keys.clone() }
}

// ============================================================================
// Heap Objects (Single-Header, Perceus Atomic RC)
// ============================================================================

#[repr(C)]
pub struct HeapObj {
    pub rc: RcCount,
    /// Cached non-zero 32-bit structural hash digest (0 = uncomputed).
    /// Occupies the 4 bytes of alignment padding between `rc` and `payload`
    /// (zero extra memory per HeapObj!). Invalidated on unique-RC in-place mutation.
    pub hash_cache: RcCount,
    pub payload: HeapPayload,
}

pub enum HeapPayload {
    /// Process-local resources are released with their last value.
    Resource(Arc<dyn std::any::Any + Send + Sync>),
    /// Big/out-of-i48 integer fallback.
    Int64(i64),
    /// Zero-copy UTF-8 string slice.
    Str {
        buf: Arc<[u8]>,
        start: u32,
        len: u32,
    },
    /// Contiguous byte buffer (zero-copy sliceable).
    Bytes {
        buf: Arc<[u8]>,
        start: u32,
        len: u32,
    },
    /// Flat tuple: single contiguous array.
    Tuple(Box<[Value]>),
    /// Persistent Vector with Perceus FBIP in-place mutation when rc == 1.
    Vec(Vec<Value>),
    /// Immutable cons cell.
    Cons(Value, Value),
    /// Fixed-layout ShapeMap (hidden class): O(1) indexed field loads!
    ShapeMap {
        shape: ShapeId,
        values: Box<[Value]>,
    },
    /// 32-way Compressed Hash-Array Mapped Prefix-tree (CHAMP) with FBIP!
    ChampMap(ChampNode),
    /// Closure value: compiled function index + captured environment.
    Closure {
        func_id: u32,
        arity: u8,
        captures: Box<[Value]>,
    },
    /// Reference-counted dynamic closure (freed automatically when dropped — zero arena leak!).
    BoxedClosure(Arc<dyn std::any::Any + Send + Sync>),
    /// Exact arbitrary-precision BigInt (promotes transparently from i48).
    BigInt(BigInt),
    /// Exact GCD-normalized Ratio (`num / den`, `den > 1`).
    Ratio(Ratio),
    /// Exact arbitrary-precision Decimal (`unscaled * 10^-scale`).
    Decimal(Decimal),
    /// Memoized lazy sequence cell (`(lazy-seq ...)`, realized at most once!).
    LazySeq(Arc<Mutex<LazyState>>),
    /// Reduced wrapper (`(reduced x)`) for early-terminating reductions.
    Reduced(Value),
    /// Persistent set value.
    Set(Arc<ChampNode>),
    /// Native Enchant actor PID (`ec.system.process/spawn`, `ec.system.process/self`).
    Pid(u64),
    /// Unique opaque reference (`ec.system.process/make-ref`, monitor ref, timer ref).
    Ref(u64),
    /// OS executable port handle (`ec.system.process/port-open`).
    Port(u64),
    /// Native AF_UNIX or TCP socket handle (`ec.io.net/listen`, `ec.io.net/connect`).
    Socket(u64),
    /// Compiled Enchant regex pattern (`#"..."`, `ec.re/compile`).
    Regex(Arc<String>),
    /// Zero-overhead metadata wrapper (0 extra bytes on non-meta objects).
    WithMeta(Value, Value),
    /// Persistent sorted map (`sorted-map` / `sorted-map-by`).
    SortedMap {
        entries: Vec<(Value, Value)>,
        cmp: Option<Value>,
    },
    /// Persistent sorted set (`sorted-set` / `sorted-set-by`).
    SortedSet {
        elems: Vec<Value>,
        cmp: Option<Value>,
    },
}


pub enum LazyState {
    Thunk(Value), // callable closure value, swapped out BEFORE realization to prevent cycles!
    Realizing,
    Realized(Value),
}

// ============================================================================
// Counted generational atom handles. The hub owns payloads and watches.
#[path = "value/ownership.rs"]
pub(crate) mod ownership;

pub fn collect_atom_cycles() -> usize {
    ownership::collect()
}

// Lock-free 2-level slab of cache-line-aligned atom slots.
// Chunks are allocated on demand under AtomHub and never freed for process
// lifetime, so fast-path clone/drop/deref/reset/cas never touch the global
// AtomHub mutex. Thread-striped RwLocks isolate fast-path atom accesses from
// rare cycle-collection pauses with zero cross-core cache-line bouncing.
const ATOM_CHUNK_SHIFT: usize = 10;
const ATOM_CHUNK_SIZE: usize = 1 << ATOM_CHUNK_SHIFT;
const ATOM_CHUNK_MASK: usize = ATOM_CHUNK_SIZE - 1;
const ATOM_MAX_CHUNKS: usize = 1 << 14;

static ATOM_CHUNKS: [AtomicPtr<AtomSlot>; ATOM_MAX_CHUNKS] =
    [const { AtomicPtr::new(std::ptr::null_mut()) }; ATOM_MAX_CHUNKS];

const COLLECT_STRIPE_COUNT: usize = 64;

#[repr(align(64))]
struct CollectStripe(RwLock<()>);

static COLLECT_STRIPES: [CollectStripe; COLLECT_STRIPE_COUNT] =
    [const { CollectStripe(RwLock::new(())) }; COLLECT_STRIPE_COUNT];
static NEXT_COLLECT_STRIPE: AtomicUsize = AtomicUsize::new(0);

thread_local! {
    static MY_COLLECT_STRIPE: usize =
        NEXT_COLLECT_STRIPE.fetch_add(1, Ordering::Relaxed) & (COLLECT_STRIPE_COUNT - 1);
}

#[inline]
fn read_collect_stripe() -> std::sync::RwLockReadGuard<'static, ()> {
    let idx = MY_COLLECT_STRIPE.with(|&i| i);
    COLLECT_STRIPES[idx].0.read().unwrap()
}

struct AtomCell {
    gen: u16,
    alive: bool,
    version: u64,
    realm_id: u64,
    val: Value,
    watches: Vec<(Value, Value)>,
}

#[repr(align(64))]
struct AtomSlot {
    /// Packed `(gen: u16) << 48 | (rc: u48)` for lock-free handle refcounting.
    owner_state: AtomicU64,
    cell: Mutex<AtomCell>,
}

impl AtomSlot {
    fn new() -> Self {
        Self {
            owner_state: AtomicU64::new(0),
            cell: Mutex::new(AtomCell {
                gen: 0,
                alive: false,
                version: 0,
                realm_id: 0,
                val: Value::nil(),
                watches: Vec::new(),
            }),
        }
    }
}

#[inline]
fn get_atom_slot(idx: u32) -> Option<&'static AtomSlot> {
    let chunk_idx = (idx as usize) >> ATOM_CHUNK_SHIFT;
    if chunk_idx >= ATOM_MAX_CHUNKS {
        return None;
    }
    let ptr = ATOM_CHUNKS[chunk_idx].load(Ordering::Acquire);
    if ptr.is_null() {
        return None;
    }
    let offset = (idx as usize) & ATOM_CHUNK_MASK;
    // SAFETY: chunks are leaked Box<[AtomSlot]>, published with Release, and
    // live for the duration of the process.
    Some(unsafe { &*ptr.add(offset) })
}

fn ensure_atom_chunk(chunk_idx: usize) {
    assert!(chunk_idx < ATOM_MAX_CHUNKS, "atom slab capacity exceeded");
    if !ATOM_CHUNKS[chunk_idx].load(Ordering::Acquire).is_null() {
        return;
    }
    let mut v = Vec::with_capacity(ATOM_CHUNK_SIZE);
    for _ in 0..ATOM_CHUNK_SIZE {
        v.push(AtomSlot::new());
    }
    let raw = Box::into_raw(v.into_boxed_slice()) as *mut AtomSlot;
    ATOM_CHUNKS[chunk_idx].store(raw, Ordering::Release);
}

struct AtomHub {
    len: u32,
    capacity_slots: usize,
    free: Vec<u32>,
    live: usize,
    allocations: u64,
    peak: usize,
    reclaimed: u64,
    cycles: u64,
    collections: u64,
    next_trial: usize,
}

impl AtomHub {
    fn retire(&mut self, gen: u16, idx: u32) -> Option<(Value, Vec<(Value, Value)>)> {
        if idx >= self.len {
            return None;
        }
        let slot = get_atom_slot(idx)?;
        let mut cell = slot.cell.lock().unwrap();
        if !cell.alive || cell.gen != gen {
            return None;
        }
        cell.alive = false;
        // Retire exhausted indices permanently. A stale handle can survive
        // explicit disposal and must never alias a later generation.
        let next_owner_gen = if cell.gen < u16::MAX {
            cell.gen += 1;
            self.free.push(idx);
            cell.gen
        } else {
            // Exhausted: live generations start at 1, so 0 never matches any handle.
            0
        };
        slot.owner_state
            .store(ownership::pack_owner(next_owner_gen, 0), Ordering::Release);
        self.live -= 1;
        let old_val = std::mem::replace(&mut cell.val, Value::nil());
        let old_watches = std::mem::take(&mut cell.watches);
        drop(cell);
        Some((old_val, old_watches))
    }

    fn new() -> Self {
        Self {
            len: 0,
            capacity_slots: 0,
            free: Vec::new(),
            live: 0,
            allocations: 0,
            peak: 0,
            reclaimed: 0,
            cycles: 0,
            collections: 0,
            next_trial: 1024,
        }
    }
}

static GLOBAL_ATOM_HUB: OnceLock<Mutex<AtomHub>> = OnceLock::new();

fn atom_hub() -> &'static Mutex<AtomHub> {
    GLOBAL_ATOM_HUB.get_or_init(|| Mutex::new(AtomHub::new()))
}

#[inline]
fn decode_atom_ref(bits: u64) -> Option<(u16, u32)> {
    if (bits & TAG_MASK) != TAG_ATOM_REF {
        return None;
    }
    let p = bits & PAYLOAD_MASK;
    Some((((p >> 32) & 0xFFFF) as u16, (p & 0xFFFF_FFFF) as u32))
}

#[inline]
fn encode_atom_ref(gen: u16, slot: u32) -> Value {
    Value(TAG_ATOM_REF | ((gen as u64) << 32) | (slot as u64))
}

pub fn atom_alloc(init: Value, realm_id: u64) -> Value {
    ownership::drain();
    let mut hub = atom_hub().lock().unwrap();
    if hub.live >= hub.next_trial {
        drop(hub);
        collect_atom_cycles();
        hub = atom_hub().lock().unwrap();
    }
    let (idx, gen) = if let Some(idx) = hub.free.pop() {
        let slot = get_atom_slot(idx).expect("free atom slot must exist");
        let mut cell = slot.cell.lock().unwrap();
        let gen = cell.gen;
        cell.alive = true;
        cell.version = 0;
        cell.realm_id = realm_id;
        cell.val = init;
        cell.watches.clear();
        slot.owner_state
            .store(ownership::pack_owner(gen, 1), Ordering::Release);
        (idx, gen)
    } else {
        let idx = hub.len;
        let chunk_idx = (idx as usize) >> ATOM_CHUNK_SHIFT;
        let offset = (idx as usize) & ATOM_CHUNK_MASK;
        if offset == 0 {
            ensure_atom_chunk(chunk_idx);
            hub.capacity_slots = (chunk_idx + 1) * ATOM_CHUNK_SIZE;
        }
        let slot = get_atom_slot(idx).expect("allocated atom chunk must exist");
        {
            let mut cell = slot.cell.lock().unwrap();
            cell.gen = 1;
            cell.alive = true;
            cell.version = 0;
            cell.realm_id = realm_id;
            cell.val = init;
            cell.watches.clear();
            slot.owner_state
                .store(ownership::pack_owner(1, 1), Ordering::Release);
        }
        hub.len += 1;
        (idx, 1)
    };
    hub.live += 1;
    hub.allocations += 1;
    hub.peak = hub.peak.max(hub.live);
    encode_atom_ref(gen, idx)
}

pub fn atom_deref(v: &Value) -> Result<Value, String> {
    let (gen, idx) = decode_atom_ref(v.unwrap_meta().0).ok_or_else(|| "deref expects atom".to_string())?;
    let _stripe = read_collect_stripe();
    let slot = get_atom_slot(idx).ok_or_else(|| "stale atom handle".to_string())?;
    let cell = slot.cell.lock().unwrap();
    if !cell.alive || cell.gen != gen {
        return Err("stale atom handle".to_string());
    }
    Ok(cell.val.clone())
}

pub fn atom_reset(v: &Value, new_val: Value) -> Result<(Value, Vec<(Value, Value)>), String> {
    let (gen, idx) = decode_atom_ref(v.unwrap_meta().0).ok_or_else(|| "reset! expects atom".to_string())?;
    let res = {
        let _stripe = read_collect_stripe();
        match get_atom_slot(idx) {
            None => Err((new_val, "stale atom handle")),
            Some(slot) => {
                let mut cell = slot.cell.lock().unwrap();
                if !cell.alive || cell.gen != gen {
                    Err((new_val, "stale atom handle"))
                } else {
                    let old = std::mem::replace(&mut cell.val, new_val);
                    cell.version = cell.version.wrapping_add(1);
                    let watches = cell.watches.clone();
                    Ok((old, watches))
                }
            }
        }
    };
    res.map_err(|(_unused, msg)| msg.to_string())
}

pub fn atom_deref_versioned(v: &Value) -> Result<(Value, u64), String> {
    let (gen, idx) = decode_atom_ref(v.unwrap_meta().0).ok_or_else(|| "swap! expects atom".to_string())?;
    let _stripe = read_collect_stripe();
    let slot = get_atom_slot(idx).ok_or_else(|| "stale atom handle".to_string())?;
    let cell = slot.cell.lock().unwrap();
    if !cell.alive || cell.gen != gen {
        return Err("stale atom handle".to_string());
    }
    Ok((cell.val.clone(), cell.version))
}

pub fn atom_cas_versioned(
    v: &Value,
    expected_version: u64,
    new_val: Value,
) -> Result<Option<(Value, Vec<(Value, Value)>)>, String> {
    let (gen, idx) = decode_atom_ref(v.unwrap_meta().0).ok_or_else(|| "swap! expects atom".to_string())?;
    let res = {
        let _stripe = read_collect_stripe();
        match get_atom_slot(idx) {
            None => Err((new_val, "stale atom handle")),
            Some(slot) => {
                let mut cell = slot.cell.lock().unwrap();
                if !cell.alive || cell.gen != gen {
                    Err((new_val, "stale atom handle"))
                } else if cell.version != expected_version {
                    Ok((None, Some(new_val)))
                } else {
                    let old = std::mem::replace(&mut cell.val, new_val);
                    cell.version = cell.version.wrapping_add(1);
                    let watches = cell.watches.clone();
                    Ok((Some((old, watches)), None))
                }
            }
        }
    };
    match res {
        Ok((out, unused)) => {
            drop(unused);
            Ok(out)
        }
        Err((unused, msg)) => {
            drop(unused);
            Err(msg.to_string())
        }
    }
}

pub fn atom_add_watch(v: &Value, key: Value, f: Value) -> Result<(), String> {
    let (gen, idx) = decode_atom_ref(v.unwrap_meta().0).ok_or_else(|| "add-watch expects atom".to_string())?;
    let res = {
        let _stripe = read_collect_stripe();
        match get_atom_slot(idx) {
            None => Err((key, f, "stale atom handle")),
            Some(slot) => {
                let mut cell = slot.cell.lock().unwrap();
                if !cell.alive || cell.gen != gen {
                    Err((key, f, "stale atom handle"))
                } else if let Some(existing) = cell.watches.iter_mut().find(|(k, _)| *k == key) {
                    let old_f = std::mem::replace(&mut existing.1, f);
                    Ok(Some((key, old_f)))
                } else {
                    cell.watches.push((key, f));
                    Ok(None)
                }
            }
        }
    };
    match res {
        Ok(dropped) => {
            drop(dropped);
            Ok(())
        }
        Err((k, f, msg)) => {
            drop((k, f));
            Err(msg.to_string())
        }
    }
}

pub fn atom_remove_watch(v: &Value, key: &Value) {
    let Some((gen, idx)) = decode_atom_ref(v.unwrap_meta().0) else { return; };
    let mut removed = Vec::new();
    {
        let _stripe = read_collect_stripe();
        if let Some(slot) = get_atom_slot(idx) {
            let mut cell = slot.cell.lock().unwrap();
            if cell.alive && cell.gen == gen {
                let mut i = 0;
                while i < cell.watches.len() {
                    if &cell.watches[i].0 == key {
                        removed.push(cell.watches.swap_remove(i));
                    } else {
                        i += 1;
                    }
                }
            }
        }
    }
    drop(removed);
}

pub fn atom_dispose(v: &Value) -> bool {
    let Some((gen, idx)) = decode_atom_ref(v.unwrap_meta().0) else { return false; };
    let retired = { atom_hub().lock().unwrap().retire(gen, idx) };
    let ok = retired.is_some();
    drop(retired);
    ok
}

pub fn dispose_realm_atoms(realm_id: u64) -> usize {
    if realm_id == 0 { return 0; }
    let mut hub = atom_hub().lock().unwrap();
    let len = hub.len;
    let mut targets = Vec::new();
    for i in 0..len {
        if let Some(slot) = get_atom_slot(i) {
            let cell = slot.cell.lock().unwrap();
            if cell.alive && cell.realm_id == realm_id {
                targets.push((cell.gen, i));
            }
        }
    }
    let mut retired = Vec::with_capacity(targets.len());
    for (gen, i) in targets {
        if let Some(payload) = hub.retire(gen, i) {
            retired.push(payload);
        }
    }
    drop(hub);
    let n = retired.len();
    drop(retired);
    n
}

/// Snapshot after draining pending handle releases. No cycle scan.
pub fn retention_stats() -> [(&'static str, i64); 8] {
    ownership::drain();
    let names = atom_count();
    let hub = atom_hub().lock().unwrap();
    [
        ("interned-names", names as i64),
        ("live-atoms", hub.live as i64),
        ("peak-atoms", hub.peak as i64),
        ("atom-allocations", hub.allocations as i64),
        ("atom-reclaimed", hub.reclaimed as i64),
        ("atom-cycle-reclaimed", hub.cycles as i64),
        ("atom-collections", hub.collections as i64),
        ("atom-capacity", hub.capacity_slots as i64),
    ]
}

pub fn atom_live_count() -> usize {
    ownership::drain();
    atom_hub().lock().unwrap().live
}


// ============================================================================
// 32-Way CHAMP Persistent Map with Perceus FBIP
// ============================================================================

#[derive(Clone)]
pub struct ChampNode {
    pub data_map: u32,
    pub node_map: u32,
    pub entries: Vec<(Value, Value)>,
    pub children: Vec<Arc<ChampNode>>,
    pub count: usize,
}

impl ChampNode {
    #[inline]
    pub fn len(&self) -> usize { self.count }

    pub fn empty() -> Self {
        Self {
            data_map: 0,
            node_map: 0,
            entries: Vec::new(),
            children: Vec::new(),
            count: 0,
        }
    }

    #[inline]
    fn hash_val(v: &Value) -> u64 {
        let mut h = FnvHasher::new();
        v.hash(&mut h);
        h.finish()
    }

    #[inline]
    fn bitpos(hash: u64, shift: u32) -> u32 {
        1u32 << (((hash >> shift) & 0x1F) as u32)
    }

    #[inline]
    fn index(bitmap: u32, bit: u32) -> usize {
        (bitmap & (bit - 1)).count_ones() as usize
    }

    pub fn get(&self, key: &Value) -> Option<&Value> {
        let hash = Self::hash_val(key);
        self.get_at(key, hash, 0)
    }

    fn get_at(&self, key: &Value, hash: u64, shift: u32) -> Option<&Value> {
        if shift >= 65 {
            return self.entries.iter().find(|(k, _)| k == key).map(|(_, v)| v);
        }
        let bit = Self::bitpos(hash, shift);
        if (self.data_map & bit) != 0 {
            let idx = Self::index(self.data_map, bit);
            if &self.entries[idx].0 == key {
                return Some(&self.entries[idx].1);
            }
            return None;
        }
        if (self.node_map & bit) != 0 {
            let idx = Self::index(self.node_map, bit);
            return self.children[idx].get_at(key, hash, shift + 5);
        }
        None
    }

    /// O(log32 N) Perceus FBIP in-place removal (mutates uniquely owned spine nodes in place).
    pub fn remove_mut(&mut self, key: &Value) -> bool {
        let hash = Self::hash_val(key);
        self.remove_mut_at(key, hash, 0)
    }

    fn remove_mut_at(&mut self, key: &Value, hash: u64, shift: u32) -> bool {
        if shift >= 65 {
            if let Some(pos) = self.entries.iter().position(|(k, _)| k == key) {
                self.entries.remove(pos);
                self.count -= 1;
                return true;
            }
            return false;
        }
        let bit = Self::bitpos(hash, shift);
        if (self.data_map & bit) != 0 {
            let idx = Self::index(self.data_map, bit);
            if &self.entries[idx].0 == key {
                self.data_map &= !bit;
                self.entries.remove(idx);
                self.count -= 1;
                return true;
            }
            return false;
        }
        if (self.node_map & bit) != 0 {
            let idx = Self::index(self.node_map, bit);
            if self.children[idx].get_at(key, hash, shift + 5).is_none() {
                return false;
            }
            let child_mut = Arc::make_mut(&mut self.children[idx]);
            let removed = child_mut.remove_mut_at(key, hash, shift + 5);
            if removed {
                if child_mut.count == 0 {
                    self.node_map &= !bit;
                    self.children.remove(idx);
                }
                self.count -= 1;
            }
            return removed;
        }
        false
    }

    /// O(log32 N) persistent structural-sharing removal (path copy only along 1..3 spine nodes).
    pub fn remove_persistent(&self, key: &Value) -> Self {
        let hash = Self::hash_val(key);
        self.remove_persistent_at(key, hash, 0).unwrap_or_else(|| self.clone())
    }

    fn remove_persistent_at(&self, key: &Value, hash: u64, shift: u32) -> Option<Self> {
        if shift >= 65 {
            let pos = self.entries.iter().position(|(k, _)| k == key)?;
            let mut next = self.clone();
            next.entries.remove(pos);
            next.count -= 1;
            return Some(next);
        }
        let bit = Self::bitpos(hash, shift);
        if (self.data_map & bit) != 0 {
            let idx = Self::index(self.data_map, bit);
            if &self.entries[idx].0 == key {
                let mut next = self.clone();
                next.data_map &= !bit;
                next.entries.remove(idx);
                next.count -= 1;
                return Some(next);
            }
            return None;
        }
        if (self.node_map & bit) != 0 {
            let idx = Self::index(self.node_map, bit);
            let child_next = self.children[idx].remove_persistent_at(key, hash, shift + 5)?;
            let mut next = self.clone();
            if child_next.count == 0 {
                next.node_map &= !bit;
                next.children.remove(idx);
            } else {
                next.children[idx] = Arc::new(child_next);
            }
            next.count -= 1;
            return Some(next);
        }
        None
    }

    /// Perceus FBIP in-place insert: mutates directly if uniquely owned (rc == 1)!
    pub fn insert_mut(&mut self, key: Value, val: Value) -> bool {
        let hash = Self::hash_val(&key);
        let added = self.insert_mut_at(key, val, hash, 0);
        if added {
            self.count += 1;
        }
        added
    }

    fn insert_mut_at(&mut self, key: Value, val: Value, hash: u64, shift: u32) -> bool {
        if shift >= 65 {
            for (k, v) in self.entries.iter_mut() {
                if k == &key {
                    *v = val;
                    return false;
                }
            }
            self.entries.push((key, val));
            return true;
        }
        let bit = Self::bitpos(hash, shift);
        if (self.data_map & bit) != 0 {
            let idx = Self::index(self.data_map, bit);
            if self.entries[idx].0 == key {
                self.entries[idx].1 = val;
                return false;
            }
            // Push existing entry + new entry into child node
            let (old_k, old_v) = self.entries.remove(idx);
            self.data_map &= !bit;
            let old_hash = Self::hash_val(&old_k);
            let mut child = ChampNode::empty();
            child.insert_mut_at(old_k, old_v, old_hash, shift + 5);
            child.insert_mut_at(key, val, hash, shift + 5);
            child.count = 2;
            let nidx = Self::index(self.node_map, bit);
            self.node_map |= bit;
            self.children.insert(nidx, Arc::new(child));
            return true;
        }
        if (self.node_map & bit) != 0 {
            let nidx = Self::index(self.node_map, bit);
            let child_arc = &mut self.children[nidx];
            let child = if Arc::strong_count(child_arc) == 1 {
                FBIP_REUSE_HITS.fetch_add(1, Ordering::Relaxed);
                Arc::get_mut(child_arc).unwrap()
            } else {
                FBIP_CLONES.fetch_add(1, Ordering::Relaxed);
                Arc::make_mut(child_arc)
            };
            let added = child.insert_mut_at(key, val, hash, shift + 5);
            if added {
                child.count += 1;
            }
            return added;
        }
        let idx = Self::index(self.data_map, bit);
        self.data_map |= bit;
        self.entries.insert(idx, (key, val));
        true
    }

    /// Persistent (shared) insert: clones path only, shares untouched subtrees.
    pub fn insert_persistent(&self, key: Value, val: Value) -> Self {
        let mut cloned = self.clone();
        cloned.insert_mut(key, val);
        cloned
    }

    pub fn collect_entries(&self, out: &mut Vec<(Value, Value)>) {
        for (k, v) in &self.entries {
            out.push((k.clone(), v.clone()));
        }
        for c in &self.children {
            c.collect_entries(out);
        }
    }
}

struct FnvHasher(u64);
impl FnvHasher {
    #[inline]
    fn new() -> Self {
        Self(0xcbf29ce484222325)
    }
}
impl Hasher for FnvHasher {
    #[inline]
    fn finish(&self) -> u64 {
        self.0
    }
    #[inline]
    fn write(&mut self, bytes: &[u8]) {
        for &b in bytes {
            self.0 ^= b as u64;
            self.0 = self.0.wrapping_mul(0x100000001b3);
        }
    }
}

// ============================================================================
// Value Implementation
// ============================================================================

#[repr(transparent)]
pub struct Value(u64);



unsafe impl Send for Value {}
unsafe impl Sync for Value {}

impl Value {
    #[inline(always)]
    pub fn raw_bits(&self) -> u64 { self.0 }

    #[inline(always)]
    pub unsafe fn from_raw_bits_borrowed(bits: u64) -> std::mem::ManuallyDrop<Self> {
        std::mem::ManuallyDrop::new(Self(bits))
    }
    #[inline]
    pub const fn nil() -> Self {
        Self(SPECIAL_NIL)
    }

    #[inline]
    pub const fn bool(b: bool) -> Self {
        Self(if b { SPECIAL_TRUE } else { SPECIAL_FALSE })
    }

    #[inline]
    pub const fn empty_list() -> Self {
        Self(SPECIAL_EMPTY_LIST)
    }

    #[inline]
    pub fn float(f: f64) -> Self {
        let bits = f.to_bits();
        if (bits & QNAN_MASK) == QNAN_MASK {
            // Canonical quiet NaN outside our tag space isn't possible if we avoid QNAN,
            // so normalize NaN to canonical non-tagged float 0.0 or quiet NaN with bit 50=0?
            // Use negative quiet NaN? No, TAG_PTR uses 0xFFF8. Standard NaN is rare; map to 0x7FF0...
            Self(0x7FF4_0000_0000_0000)
        } else {
            Self(bits)
        }
    }

    #[inline]
    pub fn int(n: i64) -> Self {
        if n >= I48_MIN && n <= I48_MAX {
            Self(TAG_INT | ((n as u64) & PAYLOAD_MASK))
        } else {
            Self::alloc(HeapPayload::Int64(n))
        }
    }

    #[inline]
    pub const fn atom(id: AtomId) -> Self {
        Self(TAG_ATOM | (id.0 as u64))
    }

    pub fn keyword(name: &str) -> Self {
        Self::atom(intern_atom(name))
    }

    #[inline]
    pub const fn sym_id(id: AtomId) -> Self {
        Self(TAG_SYM | (id.0 as u64))
    }

    pub fn symbol(name: &str) -> Self {
        Self::sym_id(intern_atom(name))
    }

    #[inline]
    pub fn as_symbol(&self) -> Option<AtomId> {
        let v = self.unwrap_meta();
        if (v.0 & TAG_MASK) == TAG_SYM {
            Some(AtomId((v.0 & 0xFFFF_FFFF) as u32))
        } else {
            None
        }
    }

    #[inline]
    pub const fn prim(id: AtomId, fast_id: u16) -> Self {
        Self(TAG_PRIM | ((fast_id as u64) << 32) | (id.0 as u64))
    }

    #[inline]
    pub fn as_prim(&self) -> Option<(AtomId, u16)> {
        let v = self.unwrap_meta();
        if (v.0 & TAG_MASK) == TAG_PRIM {
            let aid = AtomId((v.0 & 0xFFFF_FFFF) as u32);
            let fid = ((v.0 >> 32) & 0xFFFF) as u16;
            Some((aid, fid))
        } else {
            None
        }
    }

    #[inline]
    pub fn is_prim(&self) -> bool {
        (self.unwrap_meta().0 & TAG_MASK) == TAG_PRIM
    }

    #[inline]
    pub fn string(s: &str) -> Self {
        let bytes = s.as_bytes();
        if bytes.len() <= 5 {
            let mut payload = (bytes.len() as u64) << 40;
            for (i, &b) in bytes.iter().enumerate() {
                payload |= (b as u64) << (i * 8);
            }
            Self(TAG_SHORT_STR | payload)
        } else {
            let buf: Arc<[u8]> = Arc::from(bytes);
            let len = bytes.len() as u32;
            Self::alloc(HeapPayload::Str { buf, start: 0, len })
        }
    }

    pub fn str_slice(buf: Arc<[u8]>, start: u32, len: u32) -> Self {
        if len <= 5 {
            let s = &buf[start as usize..(start + len) as usize];
            let mut payload = (len as u64) << 40;
            for (i, &b) in s.iter().enumerate() {
                payload |= (b as u64) << (i * 8);
            }
            Self(TAG_SHORT_STR | payload)
        } else {
            Self::alloc(HeapPayload::Str { buf, start, len })
        }
    }

    pub fn bytes(data: &[u8]) -> Self {
        let buf: Arc<[u8]> = Arc::from(data);
        let len = data.len() as u32;
        Self::alloc(HeapPayload::Bytes { buf, start: 0, len })
    }

    pub fn bytes_arc(buf: Arc<[u8]>, start: u32, len: u32) -> Self {
        Self::alloc(HeapPayload::Bytes { buf, start, len })
    }

    pub fn tuple(items: Vec<Value>) -> Self {
        Self::alloc(HeapPayload::Tuple(items.into_boxed_slice()))
    }

    pub fn vec(items: Vec<Value>) -> Self {
        Self::alloc(HeapPayload::Vec(items))
    }

    pub fn cons(head: Value, tail: Value) -> Self {
        Self::alloc(HeapPayload::Cons(head, tail))
    }

    pub fn list_from_slice(items: &[Value]) -> Self {
        let mut cur = Self::empty_list();
        for v in items.iter().rev() {
            cur = Self::cons(v.clone(), cur);
        }
        cur
    }

    pub fn shape_map(shape: ShapeId, values: Vec<Value>) -> Self {
        Self::alloc(HeapPayload::ShapeMap {
            shape,
            values: values.into_boxed_slice(),
        })
    }

    pub fn empty_map() -> Self {
        Self::alloc(HeapPayload::ChampMap(ChampNode::empty()))
    }

    pub fn closure(func_id: u32, arity: u8, captures: Vec<Value>) -> Self {
        Self::alloc(HeapPayload::Closure {
            func_id,
            arity,
            captures: captures.into_boxed_slice(),
        })
    }

    pub fn boxed_closure(obj: Arc<dyn std::any::Any + Send + Sync>) -> Self {
        Self::alloc(HeapPayload::BoxedClosure(obj))
    }

    pub fn bigint(b: BigInt) -> Self {
        if let Some(n) = b.to_i64() {
            return Self::int(n);
        }
        Self::alloc(HeapPayload::BigInt(b))
    }

    pub fn bigint_explicit(b: BigInt) -> Self {
        Self::alloc(HeapPayload::BigInt(b))
    }

    pub fn ratio(r: Ratio) -> Self {
        if r.is_integer() {
            return Self::bigint(r.num);
        }
        Self::alloc(HeapPayload::Ratio(r))
    }

    pub fn decimal(d: Decimal) -> Self {
        Self::alloc(HeapPayload::Decimal(d))
    }

    #[inline]
    pub fn is_nan_float(&self) -> bool {
        self.0 == 0x7FF4_0000_0000_0000
    }

    #[inline]
    pub fn as_ratio(&self) -> Option<&Ratio> {
        if let Some(h) = self.as_heap() {
            if let HeapPayload::Ratio(r) = &h.payload {
                return Some(r);
            }
        }
        None
    }

    #[inline]
    pub fn as_decimal(&self) -> Option<&Decimal> {
        if let Some(h) = self.as_heap() {
            if let HeapPayload::Decimal(d) = &h.payload {
                return Some(d);
            }
        }
        None
    }

    #[inline]
    pub fn is_integer(&self) -> bool {
        (self.0 & TAG_MASK) == TAG_INT || matches!(
            self.as_heap().map(|h| &h.payload),
            Some(HeapPayload::Int64(_) | HeapPayload::BigInt(_))
        )
    }

    #[inline]
    pub fn is_number(&self) -> bool {
        self.as_int().is_some()
            || self.as_float().is_some()
            || matches!(
                self.as_heap().map(|h| &h.payload),
                Some(HeapPayload::BigInt(_) | HeapPayload::Ratio(_) | HeapPayload::Decimal(_))
            )
    }

    pub fn atom_cell(init: Value) -> Self {
        atom_alloc(init, 0)
    }

    pub fn atom_cell_in_realm(init: Value, realm_id: u64) -> Self {
        atom_alloc(init, realm_id)
    }

    #[inline]
    pub fn is_atom_ref(&self) -> bool {
        (self.unwrap_meta().0 & TAG_MASK) == TAG_ATOM_REF
    }

    pub fn lazy_seq(thunk: Value) -> Self {
        Self::alloc(HeapPayload::LazySeq(Arc::new(Mutex::new(LazyState::Thunk(thunk)))))
    }

    pub fn alloc_lazy_realized(val: Value) -> Self {
        Self::alloc(HeapPayload::LazySeq(Arc::new(Mutex::new(LazyState::Realized(val)))))
    }

    pub fn reduced(v: Value) -> Self {
        Self::alloc(HeapPayload::Reduced(v))
    }

    #[inline]
    pub fn unwrap_meta(&self) -> &Value {
        if let Some(h) = self.as_heap() {
            if let HeapPayload::WithMeta(inner, _) = &h.payload {
                return inner;
            }
        }
        self
    }

    #[inline]
    pub fn raw_meta(&self) -> Value {
        if let Some(h) = self.as_heap() {
            if let HeapPayload::WithMeta(_, m) = &h.payload {
                return m.clone();
            }
        }
        Value::nil()
    }

    #[inline]
    pub fn internal_type_tag(&self) -> Option<AtomId> {
        if let Some(h) = self.as_heap() {
            if let HeapPayload::WithMeta(_, m) = &h.payload {
                let t = m.map_get(&Value::keyword("__ec_type"));
                if let Some(kw) = t.as_atom() {
                    return Some(kw);
                }
            }
        }
        None
    }

    /// Canonical human-readable type name for diagnostics.
    pub fn type_name(&self) -> &'static str {
        if self.is_nil() {
            return "nil";
        }
        if self.as_bool().is_some() {
            return "boolean";
        }
        if self.as_int().is_some() {
            return "integer";
        }
        if self.as_float().is_some() {
            return "float";
        }
        if self.as_atom().is_some() {
            return "keyword";
        }
        if self.as_symbol().is_some() {
            return "symbol";
        }
        if self.is_short_str() {
            return "string";
        }
        if self.is_atom_ref() {
            return "atom";
        }
        if self.is_map_like() {
            return "map";
        }
        if self.as_prim().is_some() {
            return "function";
        }
        match self.payload_ref() {
            Some(HeapPayload::Vec(_)) => "vector",
            Some(HeapPayload::Cons(_, _) | HeapPayload::LazySeq(_)) => "list",
            Some(HeapPayload::Str { .. }) => "string",
            Some(HeapPayload::Bytes { .. }) => "bytes",
            Some(HeapPayload::Tuple(_)) => "tuple",
            Some(HeapPayload::Set(_) | HeapPayload::SortedSet { .. }) => "set",
            Some(HeapPayload::Closure { .. } | HeapPayload::BoxedClosure(_)) => "function",
            Some(HeapPayload::Resource(_)) => "resource",
            Some(HeapPayload::Pid(_)) => "pid",
            Some(HeapPayload::Ref(_)) => "ref",
            Some(HeapPayload::Port(_)) => "port",
            Some(HeapPayload::Socket(_)) => "socket",
            Some(HeapPayload::BigInt(_) | HeapPayload::Int64(_)) => "integer",
            Some(HeapPayload::Ratio(_)) => "ratio",
            Some(HeapPayload::Decimal(_)) => "decimal",
            Some(HeapPayload::Regex(_)) => "regex",
            Some(HeapPayload::Reduced(_)) => "reduced",
            _ => "value",
        }
    }

    #[inline]
    pub fn is_special_deref(&self) -> bool {
        if let Some(h) = self.as_heap() {
            if let HeapPayload::WithMeta(_, m) = &h.payload {
                if !m.map_get(&Value::keyword("__ec_delay")).is_nil()
                    || !m.map_get(&Value::keyword("__ec_promise")).is_nil()
                    || !m.map_get(&Value::keyword("__ec_var")).is_nil()
                    || !m.map_get(&Value::keyword("__ec_reify")).is_nil()
                    || !m.map_get(&Value::keyword("__ec_deftype")).is_nil()
                {
                    return true;
                }
            }
        }
        false
    }

    #[inline]
    pub fn meta(&self) -> Value {
        if let Some(h) = self.as_heap() {
            if let HeapPayload::WithMeta(_, m) = &h.payload {
                if m.is_map_like() {
                    let entries = m.map_entries();
                    let has_internal = entries.iter().any(|(k, _)| {
                        k.as_atom()
                            .map(|a| atom_name(a).starts_with("__ec_"))
                            .unwrap_or(false)
                    });
                    if !has_internal {
                        return m.clone();
                    }
                    let mut out = Value::empty_map();
                    let mut count = 0usize;
                    for (k, v) in entries {
                        let is_int = k
                            .as_atom()
                            .map(|a| atom_name(a).starts_with("__ec_"))
                            .unwrap_or(false);
                        if !is_int {
                            out = out.map_assoc(k, v);
                            count += 1;
                        }
                    }
                    return if count == 0 { Value::nil() } else { out };
                }
                return m.clone();
            }
        }
        Value::nil()
    }

    #[inline]
    pub fn with_raw_meta(&self, meta: Value) -> Value {
        let inner = self.unwrap_meta().clone();
        if meta.is_nil() {
            inner
        } else {
            Self::alloc(HeapPayload::WithMeta(inner, meta))
        }
    }

    #[inline]
    pub fn with_meta(&self, meta: Value) -> Value {
        let inner = self.unwrap_meta().clone();
        let cur_raw = self.raw_meta();
        if cur_raw.is_map_like() {
            let entries = cur_raw.map_entries();
            let mut preserved: Vec<(Value, Value)> = Vec::new();
            for (k, v) in entries {
                if k.as_atom()
                    .map(|a| atom_name(a).starts_with("__ec_"))
                    .unwrap_or(false)
                {
                    preserved.push((k, v));
                }
            }
            if !preserved.is_empty() {
                let mut combined = if meta.is_map_like() {
                    meta
                } else {
                    Value::empty_map()
                };
                for (k, v) in preserved {
                    combined = combined.map_assoc(k, v);
                }
                return Self::alloc(HeapPayload::WithMeta(inner, combined));
            }
        }
        if meta.is_nil() {
            inner
        } else {
            Self::alloc(HeapPayload::WithMeta(inner, meta))
        }
    }

    #[inline]
    pub fn payload_ref(&self) -> Option<&HeapPayload> {
        self.unwrap_meta().as_heap().map(|h| &h.payload)
    }

    pub fn is_map_like(&self) -> bool {
        matches!(
            self.payload_ref(),
            Some(
                HeapPayload::ChampMap(_)
                    | HeapPayload::ShapeMap { .. }
                    | HeapPayload::SortedMap { .. }
            )
        )
    }

    pub fn is_set_like(&self) -> bool {
        matches!(
            self.payload_ref(),
            Some(HeapPayload::Set(_) | HeapPayload::SortedSet { .. })
        )
    }

    pub fn is_sorted(&self) -> bool {
        matches!(
            self.payload_ref(),
            Some(HeapPayload::SortedMap { .. } | HeapPayload::SortedSet { .. })
        )
    }

    pub fn can_have_meta(&self) -> bool {
        let v = self.unwrap_meta();
        if v.is_empty_list() || v.as_symbol().is_some() || v.is_atom_ref() || v.is_prim() {
            return true;
        }
        matches!(
            v.as_heap().map(|h| &h.payload),
            Some(
                HeapPayload::Cons(_, _)
                    | HeapPayload::Vec(_)
                    | HeapPayload::Tuple(_)
                    | HeapPayload::ChampMap(_)
                    | HeapPayload::ShapeMap { .. }
                    | HeapPayload::SortedMap { .. }
                    | HeapPayload::Set(_)
                    | HeapPayload::SortedSet { .. }
                    | HeapPayload::LazySeq(_)
                    | HeapPayload::Closure { .. }
                    | HeapPayload::BoxedClosure(_)
                    | HeapPayload::Ref(_)
            )
        )
    }

    pub fn sorted_map(entries: Vec<(Value, Value)>, cmp: Option<Value>) -> Self {
        Self::alloc(HeapPayload::SortedMap { entries, cmp })
    }

    pub fn sorted_set(elems: Vec<Value>, cmp: Option<Value>) -> Self {
        Self::alloc(HeapPayload::SortedSet { elems, cmp })
    }

    pub fn set(items: Vec<Value>) -> Self {
        let mut node = ChampNode::empty();
        for x in items {
            let ck = x.canonical_key();
            node.insert_mut(ck, x);
        }
        Self::alloc(HeapPayload::Set(Arc::new(node)))
    }

    pub fn set_elems(&self) -> Vec<Value> {
        match self.payload_ref() {
            Some(HeapPayload::Set(n)) => {
                let mut pairs = Vec::with_capacity(n.count);
                n.collect_entries(&mut pairs);
                pairs.into_iter().map(|(_, v)| v).collect()
            }
            Some(HeapPayload::SortedSet { elems, .. }) => elems.clone(),
            _ => Vec::new(),
        }
    }

    pub fn set_contains(&self, k: &Value) -> bool {
        match self.payload_ref() {
            Some(HeapPayload::Set(n)) => n.get(&k.canonical_key()).is_some(),
            Some(HeapPayload::SortedSet { elems, cmp }) => {
                if cmp.is_none() {
                    elems.binary_search_by(|e| cmp_clojure(e, k)).is_ok()
                } else {
                    elems.iter().any(|e| e == k)
                }
            }
            _ => false,
        }
    }

    pub fn set_get(&self, k: &Value) -> Option<Value> {
        match self.payload_ref() {
            Some(HeapPayload::Set(n)) => n.get(&k.canonical_key()).cloned(),
            Some(HeapPayload::SortedSet { elems, cmp }) => {
                if cmp.is_none() {
                    elems
                        .binary_search_by(|e| cmp_clojure(e, k))
                        .ok()
                        .map(|idx| elems[idx].clone())
                } else {
                    elems.iter().find(|e| *e == k).cloned()
                }
            }
            _ => None,
        }
    }

    pub fn set_conj(self, item: Value) -> Value {
        if let Some(h) = self.as_heap() {
            if let HeapPayload::WithMeta(inner, m) = &h.payload {
                return inner.clone().set_conj(item).with_meta(m.clone());
            }
        }
        let ck = item.canonical_key();
        if let Some(h) = self.as_heap() {
            match &h.payload {
                HeapPayload::Set(n) => {
                    if n.get(&ck).is_some() {
                        return self;
                    }
                    let next = n.insert_persistent(ck, item);
                    return Self::alloc(HeapPayload::Set(Arc::new(next)));
                }
                HeapPayload::SortedSet { elems, cmp } if cmp.is_none() => {
                    match elems.binary_search_by(|e| cmp_clojure(e, &item)) {
                        Ok(_) => return self,
                        Err(pos) => {
                            let mut next = Vec::with_capacity(elems.len() + 1);
                            next.extend_from_slice(&elems[..pos]);
                            next.push(item);
                            next.extend_from_slice(&elems[pos..]);
                            return Self::sorted_set(next, None);
                        }
                    }
                }
                _ => {}
            }
        }
        Self::set(vec![item])
    }

    /// Persistent O(log32 N) set removal backed by `ChampNode::remove_persistent`
    /// (O(1) zero-alloc when `item` is absent; O(log N) binary search for default
    /// `SortedSet`). Preserves `WithMeta` wrappers.
    pub fn set_disj(self, item: &Value) -> Value {
        if self.is_nil() {
            return Value::nil();
        }
        if let Some(h) = self.as_heap() {
            if let HeapPayload::WithMeta(inner, m) = &h.payload {
                return inner.clone().set_disj(item).with_meta(m.clone());
            }
        }
        let ck = item.canonical_key();
        if let Some(h) = self.as_heap() {
            match &h.payload {
                HeapPayload::Set(n) => {
                    if n.get(&ck).is_none() {
                        return self;
                    }
                    let next = n.remove_persistent(&ck);
                    return Self::alloc(HeapPayload::Set(Arc::new(next)));
                }
                HeapPayload::SortedSet { elems, cmp } if cmp.is_none() => {
                    match elems.binary_search_by(|e| cmp_clojure(e, item)) {
                        Ok(pos) => {
                            let mut next = Vec::with_capacity(elems.len() - 1);
                            next.extend_from_slice(&elems[..pos]);
                            next.extend_from_slice(&elems[pos + 1..]);
                            return Self::sorted_set(next, None);
                        }
                        Err(_) => return self,
                    }
                }
                _ => {}
            }
        }
        self
    }

    pub fn pid(id: u64) -> Self {
        Self::alloc(HeapPayload::Pid(id))
    }

    pub fn as_pid(&self) -> Option<u64> {
        if let Some(h) = self.as_heap() {
            if let HeapPayload::Pid(id) = h.payload {
                return Some(id);
            }
        }
        None
    }

    pub fn reference(id: u64) -> Self {
        Self::alloc(HeapPayload::Ref(id))
    }

    pub fn as_ref_id(&self) -> Option<u64> {
        if let Some(h) = self.as_heap() {
            if let HeapPayload::Ref(id) = h.payload {
                return Some(id);
            }
        }
        None
    }

    pub fn port(id: u64) -> Self {
        Self::alloc(HeapPayload::Port(id))
    }

    pub fn as_port(&self) -> Option<u64> {
        if let Some(h) = self.as_heap() {
            if let HeapPayload::Port(id) = h.payload {
                return Some(id);
            }
        }
        None
    }

    pub fn socket(id: u64) -> Self {
        Self::alloc(HeapPayload::Socket(id))
    }

    pub fn as_socket(&self) -> Option<u64> {
        if let Some(h) = self.as_heap() {
            if let HeapPayload::Socket(id) = h.payload {
                return Some(id);
            }
        }
        None
    }

    pub fn regex(pat: &str) -> Self {
        Self::alloc(HeapPayload::Regex(Arc::new(pat.to_string())))
    }

    pub fn as_regex(&self) -> Option<&str> {
        if let Some(h) = self.as_heap() {
            if let HeapPayload::Regex(pat) = &h.payload {
                return Some(pat.as_str());
            }
        }
        None
    }

    pub fn map_entries(&self) -> Vec<(Value, Value)> {
        match self.payload_ref() {
            Some(HeapPayload::ChampMap(n)) => {
                let mut out = Vec::with_capacity(n.count);
                n.collect_entries(&mut out);
                out
            }
            Some(HeapPayload::ShapeMap { shape, values }) => shape_keys(*shape)
                .into_iter()
                .zip(values.iter().cloned())
                .map(|(k, v)| (Value::atom(k), v))
                .collect(),
            Some(HeapPayload::SortedMap { entries, .. }) => entries.clone(),
            _ => Vec::new(),
        }
    }

    pub fn map_contains_key(&self, k: &Value) -> bool {
        match self.payload_ref() {
            Some(HeapPayload::ChampMap(n)) => n.get(&k.canonical_key()).is_some(),
            Some(HeapPayload::ShapeMap { shape, .. }) => {
                if let Some(a) = k.as_atom() {
                    shape_keys(*shape).contains(&a)
                } else {
                    false
                }
            }
            Some(HeapPayload::SortedMap { entries, cmp }) => {
                if cmp.is_none() {
                    entries
                        .binary_search_by(|(ek, _)| cmp_clojure(ek, k))
                        .is_ok()
                } else {
                    entries.iter().any(|(ek, _)| ek == k)
                }
            }
            _ => false,
        }
    }

    /// Canonical map/set key: normalizes `-0.0` to `+0.0` (Clojure category-strict `=`).
    pub fn canonical_key(&self) -> Value {
        if let Some(f) = self.as_float() {
            if f == 0.0 {
                return Value::float(0.0);
            }
        }
        self.clone()
    }

    pub fn as_bigint(&self) -> Option<BigInt> {
        if let Some(n) = self.as_int() {
            return Some(BigInt::from_i64(n));
        }
        if let Some(h) = self.as_heap() {
            if let HeapPayload::BigInt(b) = &h.payload {
                return Some(b.clone());
            }
        }
        None
    }

    #[cfg(all(target_os = "android", target_arch = "aarch64"))]
    #[inline]
    fn pack_heap_ptr(raw: u64) -> u64 {
        // Android ARM64 Scudo uses TBI pointer tagging (top byte e.g. 0xb4 in bits [63:56]).
        // Preserve the top byte so `ptr()` restores it before `Box::from_raw` / `free()`.
        let top = raw & !PAYLOAD_MASK;
        if top != 0 {
            ANDROID_HEAP_TOP_MASK.store(top, Ordering::Relaxed);
        }
        raw & PAYLOAD_MASK
    }

    #[cfg(not(all(target_os = "android", target_arch = "aarch64")))]
    #[inline]
    fn pack_heap_ptr(raw: u64) -> u64 {
        debug_assert!((raw & !PAYLOAD_MASK) == 0, "48-bit virtual address assumed");
        raw
    }

    #[inline]
    pub(crate) fn alloc(payload: HeapPayload) -> Self {
        let raw = alloc_heap_obj(HeapObj {
            rc: RcCount::new(1),
            hash_cache: RcCount::new(0),
            payload,
        });
        let ptr = Self::pack_heap_ptr(raw as usize as u64);
        Self(TAG_PTR | ptr)
    }

    #[inline]
    pub fn is_ptr(&self) -> bool {
        (self.0 & TAG_MASK) == TAG_PTR
    }

    #[inline]
    /// Avenue 5: Recursively freeze a `Value` tree into `TAG_IMMORTAL` (`0xFFF9`).
    /// Immortal values perform ZERO atomic RC traffic on `Clone` and `Drop`.
    pub fn freeze_immortal(self) -> Value {
        if !self.is_ptr() {
            return self;
        }
        let Some(h) = self.as_heap() else {
            return self;
        };
        match &h.payload {
            HeapPayload::Str { buf, start, len } => {
                Value::alloc_immortal(HeapPayload::Str {
                    buf: Arc::clone(buf),
                    start: *start,
                    len: *len,
                })
            }
            HeapPayload::Bytes { buf, start, len } => {
                Value::alloc_immortal(HeapPayload::Bytes {
                    buf: Arc::clone(buf),
                    start: *start,
                    len: *len,
                })
            }
            HeapPayload::Vec(xs) => {
                let frozen: Vec<Value> = xs.iter().map(|x| x.clone().freeze_immortal()).collect();
                Value::alloc_immortal(HeapPayload::Vec(frozen))
            }
            HeapPayload::Tuple(xs) => {
                let frozen: Vec<Value> = xs.iter().map(|x| x.clone().freeze_immortal()).collect();
                Value::alloc_immortal(HeapPayload::Tuple(frozen.into_boxed_slice()))
            }
            HeapPayload::ShapeMap { shape, values } => {
                let frozen: Vec<Value> = values.iter().map(|x| x.clone().freeze_immortal()).collect();
                Value::alloc_immortal(HeapPayload::ShapeMap {
                    shape: *shape,
                    values: frozen.into_boxed_slice(),
                })
            }
            HeapPayload::Cons(a, b) => {
                let fa = a.clone().freeze_immortal();
                let fb = b.clone().freeze_immortal();
                Value::alloc_immortal(HeapPayload::Cons(fa, fb))
            }
            HeapPayload::ChampMap(node) => {
                let mut next = ChampNode::empty();
                for (k, v) in self.map_entries() {
                    next.insert_mut(k.freeze_immortal(), v.freeze_immortal());
                }
                let _ = node;
                Value::alloc_immortal(HeapPayload::ChampMap(next))
            }
            _ => self,
        }
    }

    pub fn is_immortal(&self) -> bool {
        (self.0 & TAG_MASK) == TAG_IMMORTAL
    }

    #[inline]
    pub fn is_arena(&self) -> bool {
        (self.0 & TAG_MASK) == TAG_ARENA
    }

    #[inline]
    pub fn is_heap_ref(&self) -> bool {
        self.is_ptr() || self.is_immortal() || self.is_arena()
    }

    /// Construct a `TAG_ARENA` Value pointing into a thread-local `RequestArena`.
    /// Safety: caller ensures the pointed `HeapObj` outlives all non-promoted uses.
    #[inline]
    pub unsafe fn from_arena_ptr(ptr: *const HeapObj) -> Self {
        Self(TAG_ARENA | ((ptr as u64) & PAYLOAD_MASK))
    }

    /// Escape promotion: O(1) no-op on non-arena values; recursively promotes
    /// any `TAG_ARENA` value to a standard RC=1 heap `TAG_PTR` when escaping
    /// a request boundary (e.g. into an `atom`, `def`, or Datom transaction).
    #[inline]
    pub fn promote_if_arena(self) -> Value {
        if !self.is_arena() {
            return self;
        }
        self.promote_arena_slow()
    }

    #[cold]
    fn promote_arena_slow(self) -> Value {
        let Some(h) = self.as_heap() else {
            return self;
        };
        match &h.payload {
            HeapPayload::Str { buf, start, len } => {
                Value::alloc(HeapPayload::Str {
                    buf: Arc::clone(buf),
                    start: *start,
                    len: *len,
                })
            }
            HeapPayload::Bytes { buf, start, len } => {
                Value::alloc(HeapPayload::Bytes {
                    buf: Arc::clone(buf),
                    start: *start,
                    len: *len,
                })
            }
            HeapPayload::Vec(xs) => {
                let promoted: Vec<Value> = xs.iter().map(|x| x.clone().promote_if_arena()).collect();
                Value::vec(promoted)
            }
            HeapPayload::Tuple(xs) => {
                let promoted: Vec<Value> = xs.iter().map(|x| x.clone().promote_if_arena()).collect();
                Value::tuple(promoted)
            }
            HeapPayload::ShapeMap { shape, values } => {
                let promoted: Vec<Value> = values.iter().map(|x| x.clone().promote_if_arena()).collect();
                Value::shape_map(*shape, promoted)
            }
            HeapPayload::Cons(a, b) => {
                Value::cons(a.clone().promote_if_arena(), b.clone().promote_if_arena())
            }
            HeapPayload::ChampMap(_) => {
                let mut m = Value::empty_map();
                for (k, v) in self.map_entries() {
                    m = m.map_assoc(k.promote_if_arena(), v.promote_if_arena());
                }
                m
            }
            _ => self,
        }
    }

    #[inline]
    fn ptr(&self) -> *mut HeapObj {
        #[cfg(all(target_os = "android", target_arch = "aarch64"))]
        {
            ((self.0 & PAYLOAD_MASK) | ANDROID_HEAP_TOP_MASK.load(Ordering::Relaxed)) as usize as *mut HeapObj
        }
        #[cfg(not(all(target_os = "android", target_arch = "aarch64")))]
        {
            (self.0 & PAYLOAD_MASK) as usize as *mut HeapObj
        }
    }

    #[inline]
    pub fn as_heap(&self) -> Option<&HeapObj> {
        if self.is_heap_ref() {
            Some(unsafe { &*self.ptr() })
        } else {
            None
        }
    }

    /// Allocate a read-only immortal heap object tagged with `TAG_IMMORTAL`.
    /// `Clone` and `Drop` perform ZERO atomic RC traffic on immortal values!
    fn alloc_immortal(payload: HeapPayload) -> Self {
        let boxed = Box::new(HeapObj {
            rc: RcCount::new(u32::MAX / 2),
            hash_cache: RcCount::new(0),
            payload,
        });
        let ptr = Self::pack_heap_ptr(Box::into_raw(boxed) as usize as u64);
        IMMORTAL_OBJECTS.fetch_add(1, Ordering::Relaxed);
        Self(TAG_IMMORTAL | ptr)
    }

    /// Deep-promote any heap Value into an immortal read-only `TAG_IMMORTAL` object
    /// (`persistent_term`-style constant pool: zero atomic RC traffic across all cores).
    pub fn promote_immortal(&self) -> Self {
        if !self.is_ptr() {
            return self.clone();
        }
        let h = unsafe { &*self.ptr() };
        let frozen_payload = match &h.payload {
            HeapPayload::Int64(n) => HeapPayload::Int64(*n),
            HeapPayload::BigInt(bi) => HeapPayload::BigInt(bi.clone()),
            HeapPayload::Ratio(r) => HeapPayload::Ratio(r.clone()),
            HeapPayload::Decimal(d) => HeapPayload::Decimal(d.clone()),
            HeapPayload::Str { buf, start, len } => HeapPayload::Str {
                buf: Arc::clone(buf),
                start: *start,
                len: *len,
            },
            HeapPayload::Bytes { buf, start, len } => HeapPayload::Bytes {
                buf: Arc::clone(buf),
                start: *start,
                len: *len,
            },
            HeapPayload::Cons(hd, tl) => {
                HeapPayload::Cons(hd.promote_immortal(), tl.promote_immortal())
            }
            HeapPayload::Vec(xs) => {
                HeapPayload::Vec(xs.iter().map(|v| v.promote_immortal()).collect())
            }
            HeapPayload::Tuple(xs) => {
                HeapPayload::Tuple(xs.iter().map(|v| v.promote_immortal()).collect())
            }
            HeapPayload::ShapeMap { shape, values } => HeapPayload::ShapeMap {
                shape: *shape,
                values: values.iter().map(|v| v.promote_immortal()).collect(),
            },
            HeapPayload::ChampMap(node) => {
                fn freeze_champ(n: &ChampNode) -> ChampNode {
                    ChampNode {
                        data_map: n.data_map,
                        node_map: n.node_map,
                        entries: n
                            .entries
                            .iter()
                            .map(|(k, v)| (k.promote_immortal(), v.promote_immortal()))
                            .collect(),
                        children: n
                            .children
                            .iter()
                            .map(|c| Arc::new(freeze_champ(c)))
                            .collect(),
                        count: n.count,
                    }
                }
                HeapPayload::ChampMap(freeze_champ(node))
            }
            HeapPayload::WithMeta(inner, m) => {
                HeapPayload::WithMeta(inner.promote_immortal(), m.promote_immortal())
            }
            HeapPayload::SortedMap { entries, cmp } => HeapPayload::SortedMap {
                entries: entries
                    .iter()
                    .map(|(k, v)| (k.promote_immortal(), v.promote_immortal()))
                    .collect(),
                cmp: cmp.as_ref().map(|c| c.promote_immortal()),
            },
            HeapPayload::SortedSet { elems, cmp } => HeapPayload::SortedSet {
                elems: elems.iter().map(|e| e.promote_immortal()).collect(),
                cmp: cmp.as_ref().map(|c| c.promote_immortal()),
            },
            _ => return self.clone(),
        };
        Self::alloc_immortal(frozen_payload)
    }

    #[inline]
    pub fn is_nil(&self) -> bool {
        self.0 == SPECIAL_NIL
    }

    #[inline]
    pub fn is_truthy(&self) -> bool {
        self.0 != SPECIAL_NIL && self.0 != SPECIAL_FALSE
    }

    #[inline]
    pub fn is_empty_list(&self) -> bool {
        self.0 == SPECIAL_EMPTY_LIST || self.unwrap_meta().0 == SPECIAL_EMPTY_LIST
    }

    #[inline]
    pub fn as_bool(&self) -> Option<bool> {
        match self.0 {
            SPECIAL_TRUE => Some(true),
            SPECIAL_FALSE => Some(false),
            _ => None,
        }
    }

    #[inline]
    pub fn as_int(&self) -> Option<i64> {
        if (self.0 & TAG_MASK) == TAG_INT {
            // Sign-extend 48-bit integer to 64-bit
            let raw = (self.0 & PAYLOAD_MASK) << 16;
            Some((raw as i64) >> 16)
        } else if let Some(h) = self.as_heap() {
            if let HeapPayload::Int64(n) = h.payload {
                Some(n)
            } else {
                None
            }
        } else {
            None
        }
    }

    #[inline]
    pub fn as_float(&self) -> Option<f64> {
        if (self.0 & QNAN_MASK) != QNAN_MASK {
            Some(f64::from_bits(self.0))
        } else {
            None
        }
    }

    #[inline]
    pub fn as_atom(&self) -> Option<AtomId> {
        if (self.0 & TAG_MASK) == TAG_ATOM {
            Some(AtomId((self.0 & 0xFFFF_FFFF) as u32))
        } else {
            None
        }
    }

    #[inline]
    pub fn identical(&self, other: &Self) -> bool {
        self.0 == other.0
    }

    pub fn is_short_str(&self) -> bool {
        (self.0 & TAG_MASK) == TAG_SHORT_STR
    }

    #[inline]
    pub fn short_str_bytes(&self) -> ([u8; 5], usize) {
        let len = ((self.0 >> 40) & 0xFF) as usize;
        let mut out = [0u8; 5];
        for i in 0..len {
            out[i] = ((self.0 >> (i * 8)) & 0xFF) as u8;
        }
        (out, len)
    }

    pub fn as_str_owned(&self) -> Option<String> {
        if self.is_short_str() {
            let (buf, len) = self.short_str_bytes();
            return std::str::from_utf8(&buf[..len]).ok().map(|s| s.to_string());
        }
        if let Some(h) = self.as_heap() {
            if let HeapPayload::Str { buf, start, len } = &h.payload {
                return std::str::from_utf8(&buf[*start as usize..(*start + *len) as usize])
                    .ok()
                    .map(|s| s.to_string());
            }
        }
        None
    }

    #[inline]
    pub fn as_str_bytes<'a>(&'a self, scratch: &'a mut [u8; 5]) -> Option<&'a [u8]> {
        if self.is_short_str() {
            let (buf, len) = self.short_str_bytes();
            *scratch = buf;
            return Some(&scratch[..len]);
        }
        if let Some(h) = self.as_heap() {
            if let HeapPayload::Str { buf, start, len } = &h.payload {
                return Some(&buf[*start as usize..(*start + *len) as usize]);
            }
        }
        None
    }

    #[inline]
    pub fn as_str<'a>(&'a self, scratch: &'a mut [u8; 5]) -> Option<&'a str> {
        self.as_str_bytes(scratch).and_then(|b| std::str::from_utf8(b).ok())
    }

    /// Perceus FBIP `dissoc`: O(1) zero-alloc when key absent; O(log32 N) in-place
    /// CHAMP removal when uniquely owned (`rc == 1`), or O(log32 N) path-copy when shared.
    pub fn map_dissoc(self, key: &Value) -> Value {
        if self.is_nil() {
            return Value::nil();
        }
        if let Some(h) = self.as_heap() {
            if let HeapPayload::WithMeta(inner, m) = &h.payload {
                return inner.clone().map_dissoc(key).with_meta(m.clone());
            }
        }
        let key = key.canonical_key();
        if !self.map_contains_key(&key) {
            return self;
        }
        if self.is_heap_ref() {
            let ptr = self.ptr();
            let is_unique = self.is_ptr() && unsafe { (*ptr).rc.load(Ordering::Acquire) == 1 };
            if is_unique {
                if let HeapPayload::ChampMap(ref mut node) = unsafe { &mut (*ptr).payload } {
                    FBIP_REUSE_HITS.fetch_add(1, Ordering::Relaxed);
                    unsafe { (*ptr).hash_cache.store(0, Ordering::Relaxed); }
                    node.remove_mut(&key);
                    return self;
                }
            }
            if let HeapPayload::ChampMap(ref node) = unsafe { &(*ptr).payload } {
                FBIP_CLONES.fetch_add(1, Ordering::Relaxed);
                let next = node.remove_persistent(&key);
                return Value::alloc(HeapPayload::ChampMap(next));
            }
            if let HeapPayload::SortedMap { ref entries, ref cmp } = unsafe { &(*ptr).payload } {
                if cmp.is_none() {
                    if let Ok(pos) = entries.binary_search_by(|(ek, _)| cmp_clojure(ek, &key)) {
                        let mut next = Vec::with_capacity(entries.len() - 1);
                        next.extend_from_slice(&entries[..pos]);
                        next.extend_from_slice(&entries[pos + 1..]);
                        return Value::sorted_map(next, None);
                    }
                    return self;
                }
                let next: Vec<(Value, Value)> = entries
                    .iter()
                    .filter(|(ek, _)| ek != &key)
                    .cloned()
                    .collect();
                return Value::sorted_map(next, cmp.clone());
            }
            if let HeapPayload::ShapeMap { shape, ref values } = unsafe { &(*ptr).payload } {
                let mut champ = ChampNode::empty();
                for (k, v) in shape_keys(*shape).into_iter().zip(values.iter()) {
                    let kv = Value::atom(k);
                    if kv != key {
                        champ.insert_mut(kv, v.clone());
                    }
                }
                return Value::alloc(HeapPayload::ChampMap(champ));
            }
        }
        let mut out = Value::empty_map();
        for (k, v) in self.map_entries() {
            if k != key {
                out = out.map_assoc(k, v);
            }
        }
        out
    }

    pub fn as_bytes(&self) -> Option<&[u8]> {
        if let Some(h) = self.as_heap() {
            match &h.payload {
                HeapPayload::Bytes { buf, start, len }
                | HeapPayload::Str { buf, start, len } => {
                    return Some(&buf[*start as usize..(*start + *len) as usize]);
                }
                _ => {}
            }
        }
        None
    }

    pub fn rc(&self) -> u32 {
        self.as_heap()
            .map(|h| h.rc.load(Ordering::Acquire))
            .unwrap_or(0)
    }

    /// Perceus FBIP `assoc`: if uniquely owned (rc == 1), updates CHAMP in-place!
    pub fn map_assoc(self, key: Value, val: Value) -> Value {
        if let Some(h) = self.as_heap() {
            if let HeapPayload::WithMeta(inner, m) = &h.payload {
                return inner.clone().map_assoc(key, val).with_meta(m.clone());
            }
            if let HeapPayload::SortedMap { entries, cmp } = &h.payload {
                if cmp.is_none() {
                    let mut next = entries.clone();
                    match next.binary_search_by(|(ek, _)| cmp_clojure(ek, &key)) {
                        Ok(pos) => next[pos].1 = val,
                        Err(pos) => next.insert(pos, (key, val)),
                    }
                    return Value::sorted_map(next, None);
                }
            }
        }
        let key = key.canonical_key();
        if self.is_heap_ref() {
            let ptr = self.ptr();
            let is_unique = self.is_ptr() && unsafe { (*ptr).rc.load(Ordering::Acquire) == 1 };
            if is_unique {
                if let HeapPayload::ChampMap(ref mut node) = unsafe { &mut (*ptr).payload } {
                    // Empty map + keyword -> V8-style ShapeMap root transition!
                    if node.len() == 0 {
                        if let Some(ka) = key.as_atom() {
                            if let Some(sid) = shape_transition(None, ka) {
                                return Value::shape_map(sid, vec![val]);
                            }
                        }
                    }
                    FBIP_REUSE_HITS.fetch_add(1, Ordering::Relaxed);
                    unsafe { (*ptr).hash_cache.store(0, Ordering::Relaxed); }
                    node.insert_mut(key, val);
                    return self;
                }
            }
            // Shared map or ShapeMap promotion
            if let HeapPayload::ChampMap(ref node) = unsafe { &(*ptr).payload } {
                if node.len() == 0 {
                    if let Some(ka) = key.as_atom() {
                        if let Some(sid) = shape_transition(None, ka) {
                            return Value::shape_map(sid, vec![val]);
                        }
                    }
                }
                FBIP_CLONES.fetch_add(1, Ordering::Relaxed);
                let next = node.insert_persistent(key, val);
                return Value::alloc(HeapPayload::ChampMap(next));
            }
            if let HeapPayload::ShapeMap { shape, ref values } = unsafe { &(*ptr).payload } {
                if let Some(ka) = key.as_atom() {
                    if let Some(slot) = shape_slot(*shape, ka) {
                        if is_unique {
                            FBIP_REUSE_HITS.fetch_add(1, Ordering::Relaxed);
                            unsafe { (*ptr).hash_cache.store(0, Ordering::Relaxed); }
                            if let HeapPayload::ShapeMap { ref mut values, .. } =
                                unsafe { &mut (*ptr).payload }
                            {
                                values[slot] = val;
                                return self;
                            }
                        } else {
                            FBIP_CLONES.fetch_add(1, Ordering::Relaxed);
                            let mut next = values.to_vec();
                            next[slot] = val;
                            return Value::shape_map(*shape, next);
                        }
                    } else if values.len() < MAX_TRANSITION_SHAPE_KEYS {
                        if let Some(next_sid) = shape_transition(Some(*shape), ka) {
                            let mut next = Vec::with_capacity(values.len() + 1);
                            next.extend_from_slice(values);
                            next.push(val);
                            return Value::shape_map(next_sid, next);
                        }
                    }
                }
                // Promote ShapeMap to CHAMP when adding a non-keyword key or >16 keys
                let mut champ = ChampNode::empty();
                for (k, v) in shape_keys(*shape).into_iter().zip(values.iter()) {
                    champ.insert_mut(Value::atom(k), v.clone());
                }
                champ.insert_mut(key, val);
                return Value::alloc(HeapPayload::ChampMap(champ));
            }
        }
        if let Some(ka) = key.as_atom() {
            if let Some(sid) = shape_transition(None, ka) {
                return Value::shape_map(sid, vec![val]);
            }
        }
        let mut champ = ChampNode::empty();
        champ.insert_mut(key, val);
        Value::alloc(HeapPayload::ChampMap(champ))
    }

    /// Fast keyword/atom lookup on maps without canonicalizing or allocating a Value.
    #[inline]
    pub fn map_get_atom_opt(&self, ka: AtomId) -> Option<Value> {
        match self.payload_ref() {
            Some(HeapPayload::ShapeMap { shape, values }) => {
                shape_slot(*shape, ka).map(|slot| values[slot].clone())
            }
            Some(HeapPayload::ChampMap(node)) => node.get(&Value::atom(ka)).cloned(),
            Some(HeapPayload::SortedMap { entries, cmp }) => {
                let k = Value::atom(ka);
                if cmp.is_none() {
                    entries
                        .binary_search_by(|(ek, _)| cmp_clojure(ek, &k))
                        .ok()
                        .map(|idx| entries[idx].1.clone())
                } else {
                    entries.iter().find(|(ek, _)| ek == &k).map(|(_, v)| v.clone())
                }
            }
            _ => None,
        }
    }

    #[inline]
    pub fn map_get_atom(&self, ka: AtomId) -> Value {
        self.map_get_atom_opt(ka).unwrap_or_else(Value::nil)
    }

    /// Zero-RC borrowed keyword lookup returning raw 64-bit NaN-boxed Value bits
    /// (for Tier-1 Value-register JIT when `self` is pinned alive by caller).
    #[inline]
    pub fn map_get_atom_borrowed(&self, ka: AtomId) -> u64 {
        match self.payload_ref() {
            Some(HeapPayload::ShapeMap { shape, values }) => {
                if let Some(slot) = shape_slot(*shape, ka) {
                    return values[slot].raw_bits();
                }
                SPECIAL_NIL
            }
            Some(HeapPayload::ChampMap(node)) => {
                let k = Value::atom(ka);
                node.get(&k).map(|v| v.raw_bits()).unwrap_or(SPECIAL_NIL)
            }
            Some(HeapPayload::SortedMap { entries, cmp }) => {
                let k = Value::atom(ka);
                if cmp.is_none() {
                    entries
                        .binary_search_by(|(ek, _)| cmp_clojure(ek, &k))
                        .ok()
                        .map(|idx| entries[idx].1.raw_bits())
                        .unwrap_or(SPECIAL_NIL)
                } else {
                    entries
                        .iter()
                        .find(|(ek, _)| ek == &k)
                        .map(|(_, v)| v.raw_bits())
                        .unwrap_or(SPECIAL_NIL)
                }
            }
            _ => SPECIAL_NIL,
        }
    }

    #[inline]
    pub fn map_get(&self, key: &Value) -> Value {
        if let Some(ka) = key.as_atom() {
            return self.map_get_atom(ka);
        }
        let key = &key.canonical_key();
        match self.payload_ref() {
            Some(HeapPayload::ShapeMap { shape, values }) => {
                if let Some(ka) = key.as_atom() {
                    if let Some(slot) = shape_slot(*shape, ka) {
                        return values[slot].clone();
                    }
                }
                Value::nil()
            }
            Some(HeapPayload::ChampMap(node)) => {
                node.get(key).cloned().unwrap_or_else(Value::nil)
            }
            Some(HeapPayload::SortedMap { entries, cmp }) => {
                if cmp.is_none() {
                    entries
                        .binary_search_by(|(ek, _)| cmp_clojure(ek, key))
                        .ok()
                        .map(|idx| entries[idx].1.clone())
                        .unwrap_or_else(Value::nil)
                } else {
                    entries
                        .iter()
                        .find(|(ek, _)| ek == key)
                        .map(|(_, v)| v.clone())
                        .unwrap_or_else(Value::nil)
                }
            }
            _ => Value::nil(),
        }
    }

    /// Direct O(1) slot read for ShapeMaps (what the compiler uses when shape is known).
    #[inline]
    pub fn shape_get_slot(&self, expected: ShapeId, slot: usize) -> Option<&Value> {
        if let Some(h) = self.as_heap() {
            if let HeapPayload::ShapeMap { shape, values } = &h.payload {
                if *shape == expected {
                    return Some(&values[slot]);
                }
            }
        }
        None
    }

    /// Perceus FBIP `conj` on Vec: pushes in-place when rc == 1!
    pub fn vec_conj(self, item: Value) -> Value {
        if let Some(h) = self.as_heap() {
            if let HeapPayload::WithMeta(inner, m) = &h.payload {
                return inner.clone().vec_conj(item).with_meta(m.clone());
            }
        }
        if self.is_heap_ref() {
            let ptr = self.ptr();
            let is_unique = self.is_ptr() && unsafe { (*ptr).rc.load(Ordering::Acquire) == 1 };
            if is_unique {
                if let HeapPayload::Vec(ref mut v) = unsafe { &mut (*ptr).payload } {
                    FBIP_REUSE_HITS.fetch_add(1, Ordering::Relaxed);
                    unsafe { (*ptr).hash_cache.store(0, Ordering::Relaxed); }
                    v.push(item);
                    return self;
                }
            }
            if let HeapPayload::Vec(ref v) = unsafe { &(*ptr).payload } {
                FBIP_CLONES.fetch_add(1, Ordering::Relaxed);
                let mut next = Vec::with_capacity(v.len() + 1);
                next.extend_from_slice(v);
                next.push(item);
                return Value::vec(next);
            }
        }
        Value::vec(vec![item])
    }

    /// Perceus FBIP `assoc` on Vec: updates `idx` in-place when rc == 1!
    pub fn vec_assoc(self, idx: usize, val: Value) -> Value {
        if let Some(h) = self.as_heap() {
            if let HeapPayload::WithMeta(inner, m) = &h.payload {
                return inner.clone().vec_assoc(idx, val).with_meta(m.clone());
            }
        }
        if self.is_heap_ref() {
            let ptr = self.ptr();
            let is_unique = self.is_ptr() && unsafe { (*ptr).rc.load(Ordering::Acquire) == 1 };
            if is_unique {
                if let HeapPayload::Vec(ref mut v) = unsafe { &mut (*ptr).payload } {
                    if idx < v.len() {
                        FBIP_REUSE_HITS.fetch_add(1, Ordering::Relaxed);
                        unsafe { (*ptr).hash_cache.store(0, Ordering::Relaxed); }
                        v[idx] = val;
                        return self;
                    } else if idx == v.len() {
                        FBIP_REUSE_HITS.fetch_add(1, Ordering::Relaxed);
                        unsafe { (*ptr).hash_cache.store(0, Ordering::Relaxed); }
                        v.push(val);
                        return self;
                    }
                    return self;
                }
            }
            if let HeapPayload::Vec(ref v) = unsafe { &(*ptr).payload } {
                if idx < v.len() {
                    FBIP_CLONES.fetch_add(1, Ordering::Relaxed);
                    let mut next = v.clone();
                    next[idx] = val;
                    return Value::vec(next);
                } else if idx == v.len() {
                    return self.vec_conj(val);
                }
                return self;
            }
        }
        self
    }

    pub fn map_len(&self) -> usize {
        match self.payload_ref() {
            Some(HeapPayload::ShapeMap { values, .. }) => values.len(),
            Some(HeapPayload::ChampMap(node)) => node.count,
            Some(HeapPayload::SortedMap { entries, .. }) => entries.len(),
            _ => 0,
        }
    }

    pub fn vec_len(&self) -> usize {
        if let Some(HeapPayload::Vec(v)) = self.payload_ref() {
            v.len()
        } else {
            0
        }
    }
}

impl Clone for Value {
    #[inline]
    fn clone(&self) -> Self {
        if (self.0 & TAG_MASK) == TAG_ATOM_REF { ownership::change(self.0, true); }
        if self.is_ptr() {
            unsafe {
                (*self.ptr()).rc.fetch_add(1, Ordering::Relaxed);
            }
        }
        Self(self.0)
    }
}

/// Phase 1: Fully iterative O(1)-call-stack worklist drop across ALL recursive
/// HeapPayload variants (Cons, Tuple, Vec, ShapeMap, ChampMap, Closure, Reduced)
const HEAP_POOL_CAP: usize = 512;
const VEC_POOL_CAP: usize = 256;

struct HeapPool {
    free: Vec<*mut HeapObj>,
    /// Per-thread recycled Vec<Value> backing buffers bucketed by capacity:
    /// bucket 0: cap 2..=3, bucket 1: cap 4..=5, bucket 2: cap 6..=8.
    /// Eliminates glibc malloc/free arena futexes on short tuple-like vectors.
    vecs: [Vec<Vec<Value>>; 3],
}

impl Drop for HeapPool {
    fn drop(&mut self) {
        let layout = std::alloc::Layout::new::<HeapObj>();
        for ptr in self.free.drain(..) {
            // SAFETY: every pointer in `free` was allocated with `Layout::new::<HeapObj>()`
            // and its `HeapObj` contents were already dropped via `ptr::drop_in_place`.
            unsafe {
                std::alloc::dealloc(ptr as *mut u8, layout);
            }
        }
    }
}

thread_local! {
    static HEAP_POOL: std::cell::UnsafeCell<HeapPool> =
        const {
            std::cell::UnsafeCell::new(HeapPool {
                free: Vec::new(),
                vecs: [Vec::new(), Vec::new(), Vec::new()],
            })
        };
}

#[inline]
#[allow(dead_code)]
pub(crate) fn take_pooled_vec(len: usize) -> Vec<Value> {
    if len == 0 {
        return Vec::new();
    }
    let bucket = if len <= 3 {
        0
    } else if len <= 5 {
        1
    } else if len <= 8 {
        2
    } else {
        return Vec::with_capacity(len);
    };
    let reused = HEAP_POOL
        .try_with(|cell| {
            // SAFETY: thread-local non-reentrant pop of an empty Vec<Value>.
            unsafe { (*cell.get()).vecs[bucket].pop() }
        })
        .ok()
        .flatten();
    match reused {
        Some(mut v) => {
            if v.capacity() < len {
                v.reserve(len);
            }
            v
        }
        None => Vec::with_capacity(match bucket {
            0 => 3,
            1 => 5,
            _ => 8,
        }),
    }
}

#[inline]
fn recycle_pooled_vec(v: Vec<Value>) {
    debug_assert!(v.is_empty());
    let cap = v.capacity();
    let bucket = if (2..=3).contains(&cap) {
        0
    } else if (4..=5).contains(&cap) {
        1
    } else if (6..=8).contains(&cap) {
        2
    } else {
        return;
    };
    let _ = HEAP_POOL.try_with(|cell| {
        // SAFETY: thread-local non-reentrant push of an empty Vec<Value>.
        let slot = unsafe { &mut (*cell.get()).vecs[bucket] };
        if slot.len() < VEC_POOL_CAP {
            slot.push(v);
        }
    });
}

#[inline]
fn alloc_heap_obj(obj: HeapObj) -> *mut HeapObj {
    let recycled = HEAP_POOL
        .try_with(|cell| {
            // SAFETY: thread-local non-reentrant pop of a raw pointer.
            unsafe { (*cell.get()).free.pop() }
        })
        .ok()
        .flatten();
    if let Some(ptr) = recycled {
        unsafe {
            std::ptr::write(ptr, obj);
        }
        ptr
    } else {
        Box::into_raw(Box::new(obj))
    }
}

#[inline]
unsafe fn recycle_heap_obj(ptr: *mut HeapObj) {
    std::ptr::drop_in_place(ptr);
    let pushed = HEAP_POOL
        .try_with(|cell| {
            // SAFETY: thread-local non-reentrant push after drop_in_place has completed.
            let pool = &mut *cell.get();
            if pool.free.len() < HEAP_POOL_CAP {
                pool.free.push(ptr);
                true
            } else {
                false
            }
        })
        .unwrap_or(false);
    if !pushed {
        std::alloc::dealloc(ptr as *mut u8, std::alloc::Layout::new::<HeapObj>());
    }
}

/// — eliminating stack overflow on any deeply nested structure!
#[cold]
unsafe fn drop_heap_obj_iterative(root: *mut HeapObj) {
    let mut worklist: Vec<*mut HeapObj> = Vec::new();
    let mut cur = Some(root);

    let push_val = |v: Value, next_cur: &mut Option<*mut HeapObj>, wl: &mut Vec<*mut HeapObj>| {
        if v.is_ptr() {
            let nptr = v.ptr();
            std::mem::forget(v);
            if (*nptr).rc.fetch_sub(1, Ordering::Release) == 1 {
                std::sync::atomic::fence(Ordering::Acquire);
                if next_cur.is_none() {
                    *next_cur = Some(nptr);
                } else {
                    wl.push(nptr);
                }
            }
        }
    };

    while let Some(ptr) = cur.take().or_else(|| worklist.pop()) {
        match &mut (*ptr).payload {
            HeapPayload::Cons(ref mut hd, ref mut tl) => {
                let h = std::mem::replace(hd, Value::nil());
                let t = std::mem::replace(tl, Value::nil());
                recycle_heap_obj(ptr);
                push_val(t, &mut cur, &mut worklist);
                push_val(h, &mut cur, &mut worklist);
            }
            HeapPayload::Reduced(ref mut inner) => {
                let v = std::mem::replace(inner, Value::nil());
                recycle_heap_obj(ptr);
                push_val(v, &mut cur, &mut worklist);
            }
            HeapPayload::WithMeta(ref mut inner, ref mut meta) => {
                let a = std::mem::replace(inner, Value::nil());
                let b = std::mem::replace(meta, Value::nil());
                recycle_heap_obj(ptr);
                push_val(a, &mut cur, &mut worklist);
                push_val(b, &mut cur, &mut worklist);
            }
            HeapPayload::LazySeq(ref mut cell_arc) => {
                let mut taken = Value::nil();
                if Arc::strong_count(cell_arc) == 1 {
                    if let Ok(mut g) = cell_arc.lock() {
                        match std::mem::replace(&mut *g, LazyState::Realizing) {
                            LazyState::Thunk(v) | LazyState::Realized(v) => {
                                taken = v;
                            }
                            LazyState::Realizing => {}
                        }
                    }
                }
                recycle_heap_obj(ptr);
                push_val(taken, &mut cur, &mut worklist);
            }
            HeapPayload::Vec(ref mut xs) => {
                let mut taken = std::mem::take(xs);
                recycle_heap_obj(ptr);
                for v in taken.drain(..) {
                    push_val(v, &mut cur, &mut worklist);
                }
                recycle_pooled_vec(taken);
            }
            HeapPayload::Tuple(ref mut xs) => {
                for slot in xs.iter_mut() {
                    let v = std::mem::replace(slot, Value::nil());
                    push_val(v, &mut cur, &mut worklist);
                }
                recycle_heap_obj(ptr);
            }
            HeapPayload::ShapeMap { ref mut values, .. } => {
                for slot in values.iter_mut() {
                    let v = std::mem::replace(slot, Value::nil());
                    push_val(v, &mut cur, &mut worklist);
                }
                recycle_heap_obj(ptr);
            }
            HeapPayload::Closure { ref mut captures, .. } => {
                for slot in captures.iter_mut() {
                    let v = std::mem::replace(slot, Value::nil());
                    push_val(v, &mut cur, &mut worklist);
                }
                recycle_heap_obj(ptr);
            }
            HeapPayload::ChampMap(ref mut node) => {
                let entries = std::mem::take(&mut node.entries);
                let children = std::mem::take(&mut node.children);
                recycle_heap_obj(ptr);
                for (k, v) in entries {
                    push_val(k, &mut cur, &mut worklist);
                    push_val(v, &mut cur, &mut worklist);
                }
                let mut cstack = children;
                while let Some(arc_c) = cstack.pop() {
                    if let Ok(mut owned) = Arc::try_unwrap(arc_c) {
                        for (k, v) in std::mem::take(&mut owned.entries) {
                            push_val(k, &mut cur, &mut worklist);
                            push_val(v, &mut cur, &mut worklist);
                        }
                        cstack.extend(std::mem::take(&mut owned.children));
                    }
                }
            }
            _ => {
                recycle_heap_obj(ptr);
            }
        }
    }
}

impl Drop for Value {
    #[inline]
    fn drop(&mut self) {
        if (self.0 & TAG_MASK) == TAG_ATOM_REF { ownership::change(self.0, false); }
        if self.is_ptr() {
            let ptr = self.ptr();
            unsafe {
                if (*ptr).rc.fetch_sub(1, Ordering::Release) == 1 {
                    std::sync::atomic::fence(Ordering::Acquire);
                    drop_heap_obj_iterative(ptr);
                }
            }
        }
    }
}

impl PartialEq for Value {
    #[inline]
    fn eq(&self, other: &Self) -> bool {
        if self.0 == other.0 {
            return !self.is_nan_float();
        }
        let a_heap = self.is_heap_ref();
        let b_heap = other.is_heap_ref();
        if !a_heap && !b_heap {
            if let (Some(a), Some(b)) = (self.as_float(), other.as_float()) {
                return a == b;
            }
            return false;
        }
        let self_u = self.unwrap_meta();
        let other_u = other.unwrap_meta();
        if !std::ptr::eq(self_u, self) || !std::ptr::eq(other_u, other) {
            let t_self = self.internal_type_tag();
            let t_other = other.internal_type_tag();
            if t_self.is_some() || t_other.is_some() {
                if t_self != t_other {
                    return false;
                }
            }
            return self_u == other_u;
        }
        // Zero-copy string comparison (covers short-str vs heap-str and heap-str vs heap-str)
        let mut sa = [0u8; 5];
        let mut sb = [0u8; 5];
        if let (Some(a), Some(b)) = (self.as_str_bytes(&mut sa), other.as_str_bytes(&mut sb)) {
            return a == b;
        }
        // Category-strict Clojure numeric equality:
        // Integer category (`i48`, `Int64`, `BigInt`) equates by value (`1 = 1N`);
        // Float category equates by IEEE-754 (`-0.0 = 0.0`, `NaN != NaN`);
        // Ratio and Decimal compare only within their own category (Decimal checks scale too).
        if let (Some(a), Some(b)) = (self.as_int(), other.as_int()) {
            return a == b;
        }
        if let (Some(a), Some(b)) = (self.as_bigint(), other.as_bigint()) {
            return a == b;
        }
        if let (Some(a), Some(b)) = (self.as_float(), other.as_float()) {
            return a == b;
        }
        if self.is_empty_list() {
            if let Some(hb) = other.as_heap() {
                if let HeapPayload::Vec(b) = &hb.payload {
                    return b.is_empty();
                }
            }
            return false;
        }
        if other.is_empty_list() {
            if let Some(ha) = self.as_heap() {
                if let HeapPayload::Vec(a) = &ha.payload {
                    return a.is_empty();
                }
            }
            return false;
        }
        match (self.as_heap(), other.as_heap()) {
            (Some(ha), Some(hb)) => match (&ha.payload, &hb.payload) {
                (HeapPayload::Tuple(a), HeapPayload::Tuple(b)) => {
                    if a.len() != b.len() { return false; }
                    let ha_h = ha.hash_cache.load(Ordering::Relaxed);
                    let hb_h = hb.hash_cache.load(Ordering::Relaxed);
                    if ha_h != 0 && hb_h != 0 && ha_h != hb_h { return false; }
                    a == b
                }
                (HeapPayload::Vec(a), HeapPayload::Vec(b)) => {
                    if a.len() != b.len() { return false; }
                    let ha_h = ha.hash_cache.load(Ordering::Relaxed);
                    let hb_h = hb.hash_cache.load(Ordering::Relaxed);
                    if ha_h != 0 && hb_h != 0 && ha_h != hb_h { return false; }
                    a == b
                }
                (HeapPayload::Cons(ah, at), HeapPayload::Cons(bh, bt)) => {
                    let ha_h = ha.hash_cache.load(Ordering::Relaxed);
                    let hb_h = hb.hash_cache.load(Ordering::Relaxed);
                    if ha_h != 0 && hb_h != 0 && ha_h != hb_h { return false; }
                    ah == bh && at == bt
                }
                (HeapPayload::Vec(a), HeapPayload::Cons(_, _)) => {
                    let ha_h = ha.hash_cache.load(Ordering::Relaxed);
                    let hb_h = hb.hash_cache.load(Ordering::Relaxed);
                    if ha_h != 0 && hb_h != 0 && ha_h != hb_h { return false; }
                    let mut cur = other.clone();
                    for item in a.iter() {
                        match cur.as_heap().map(|h| &h.payload) {
                            Some(HeapPayload::Cons(hd, tl)) => {
                                if item != hd { return false; }
                                cur = tl.clone();
                            }
                            _ => return false,
                        }
                    }
                    cur.is_empty_list() || cur.is_nil()
                }
                (HeapPayload::Cons(_, _), HeapPayload::Vec(b)) => {
                    let ha_h = ha.hash_cache.load(Ordering::Relaxed);
                    let hb_h = hb.hash_cache.load(Ordering::Relaxed);
                    if ha_h != 0 && hb_h != 0 && ha_h != hb_h { return false; }
                    let mut cur = self.clone();
                    for item in b.iter() {
                        match cur.as_heap().map(|h| &h.payload) {
                            Some(HeapPayload::Cons(hd, tl)) => {
                                if hd != item { return false; }
                                cur = tl.clone();
                            }
                            _ => return false,
                        }
                    }
                    cur.is_empty_list() || cur.is_nil()
                }
                (HeapPayload::Ratio(a), HeapPayload::Ratio(b)) => a == b,
                (HeapPayload::Decimal(a), HeapPayload::Decimal(b)) => a == b,
                (HeapPayload::Bytes { buf: ba, start: sa, len: la }, HeapPayload::Bytes { buf: bb, start: sb, len: lb }) => {
                    ba[*sa as usize..(*sa + *la) as usize] == bb[*sb as usize..(*sb + *lb) as usize]
                }
                (HeapPayload::Set(a), HeapPayload::Set(b)) => {
                    if a.count != b.count {
                        false
                    } else {
                        let mut ps = Vec::with_capacity(a.count);
                        a.collect_entries(&mut ps);
                        ps.iter().all(|(k, _)| b.get(k).is_some())
                    }
                }
                (HeapPayload::SortedSet { .. }, HeapPayload::Set(_))
                | (HeapPayload::Set(_), HeapPayload::SortedSet { .. })
                | (HeapPayload::SortedSet { .. }, HeapPayload::SortedSet { .. }) => {
                    let ea = self.set_elems();
                    let eb = other.set_elems();
                    ea.len() == eb.len() && ea.iter().all(|x| other.set_contains(x))
                }
                (HeapPayload::Pid(a), HeapPayload::Pid(b)) => a == b,
                (HeapPayload::Resource(a), HeapPayload::Resource(b)) | (HeapPayload::BoxedClosure(a), HeapPayload::BoxedClosure(b)) => Arc::ptr_eq(a, b),
                (HeapPayload::Ref(a), HeapPayload::Ref(b)) => a == b,
                (HeapPayload::Port(a), HeapPayload::Port(b)) => a == b,
                (HeapPayload::Socket(a), HeapPayload::Socket(b)) => a == b,
                (HeapPayload::Regex(a), HeapPayload::Regex(b)) => a == b,
                (
                    HeapPayload::ShapeMap {
                        shape: sa,
                        values: va,
                    },
                    HeapPayload::ShapeMap {
                        shape: sb,
                        values: vb,
                    },
                ) if sa == sb => va == vb,
                (
                    HeapPayload::ChampMap(_)
                    | HeapPayload::ShapeMap { .. }
                    | HeapPayload::SortedMap { .. },
                    HeapPayload::ChampMap(_)
                    | HeapPayload::ShapeMap { .. }
                    | HeapPayload::SortedMap { .. },
                ) => {
                    if self.map_len() != other.map_len() {
                        return false;
                    }
                    let entries = self.map_entries();
                    entries.iter().all(|(k, v)| {
                        other.map_contains_key(k) && &other.map_get(k) == v
                    })
                }
                _ => false,
            },
            _ => false,
        }
    }
}

impl Eq for Value {}

#[inline(always)]
fn fold_fnv_u32(raw: u64) -> u32 {
    let f = (raw ^ (raw >> 32)) as u32;
    if f == 0 { 1 } else { f }
}

impl Hash for Value {
    fn hash<H: Hasher>(&self, state: &mut H) {
        if self.is_empty_list() {
            let mut fh = FnvHasher::new();
            5u8.hash(&mut fh);
            0usize.hash(&mut fh);
            5u8.hash(state);
            fold_fnv_u32(fh.finish()).hash(state);
            return;
        }
        if !self.is_heap_ref() {
            if let Some(f) = self.as_float() {
                if f == 0.0 {
                    0.0f64.to_bits().hash(state);
                    return;
                }
            }
            self.0.hash(state);
            return;
        }
        if let Some(h) = self.as_heap() {
            match &h.payload {
                HeapPayload::Int64(n) => {
                    1u8.hash(state);
                    n.hash(state);
                }
                HeapPayload::Str { buf, start, len } => {
                    if *len > 5 {
                        let cached = h.hash_cache.load(Ordering::Relaxed);
                        let h32 = if cached != 0 {
                            cached
                        } else {
                            let mut fh = FnvHasher::new();
                            2u8.hash(&mut fh);
                            buf[*start as usize..(*start + *len) as usize].hash(&mut fh);
                            let nz = fold_fnv_u32(fh.finish());
                            h.hash_cache.store(nz, Ordering::Relaxed);
                            nz
                        };
                        2u8.hash(state);
                        h32.hash(state);
                        len.hash(state);
                    } else {
                        2u8.hash(state);
                        buf[*start as usize..(*start + *len) as usize].hash(state);
                    }
                }
                HeapPayload::Bytes { buf, start, len } => {
                    let cached = h.hash_cache.load(Ordering::Relaxed);
                    let h32 = if cached != 0 {
                        cached
                    } else {
                        let mut fh = FnvHasher::new();
                        3u8.hash(&mut fh);
                        buf[*start as usize..(*start + *len) as usize].hash(&mut fh);
                        let nz = fold_fnv_u32(fh.finish());
                        h.hash_cache.store(nz, Ordering::Relaxed);
                        nz
                    };
                    3u8.hash(state);
                    h32.hash(state);
                    len.hash(state);
                }
                HeapPayload::Tuple(xs) => {
                    let cached = h.hash_cache.load(Ordering::Relaxed);
                    let h32 = if cached != 0 {
                        cached
                    } else {
                        let mut fh = FnvHasher::new();
                        4u8.hash(&mut fh);
                        for x in xs.iter() {
                            x.hash(&mut fh);
                        }
                        xs.len().hash(&mut fh);
                        let nz = fold_fnv_u32(fh.finish());
                        h.hash_cache.store(nz, Ordering::Relaxed);
                        nz
                    };
                    4u8.hash(state);
                    h32.hash(state);
                }
                HeapPayload::Vec(xs) => {
                    let cached = h.hash_cache.load(Ordering::Relaxed);
                    let h32 = if cached != 0 {
                        cached
                    } else {
                        let mut fh = FnvHasher::new();
                        5u8.hash(&mut fh);
                        for x in xs.iter() {
                            x.hash(&mut fh);
                        }
                        xs.len().hash(&mut fh);
                        let nz = fold_fnv_u32(fh.finish());
                        h.hash_cache.store(nz, Ordering::Relaxed);
                        nz
                    };
                    5u8.hash(state);
                    h32.hash(state);
                }
                HeapPayload::Cons(hd, tl) => {
                    let cached = h.hash_cache.load(Ordering::Relaxed);
                    let h32 = if cached != 0 {
                        cached
                    } else {
                        let mut fh = FnvHasher::new();
                        5u8.hash(&mut fh);
                        hd.hash(&mut fh);
                        let mut len = 1usize;
                        let mut cur = tl.clone();
                        while let Some(ch) = cur.as_heap() {
                            if let HeapPayload::Cons(h2, t2) = &ch.payload {
                                h2.hash(&mut fh);
                                len += 1;
                                cur = t2.clone();
                            } else {
                                cur.hash(&mut fh);
                                break;
                            }
                        }
                        len.hash(&mut fh);
                        let nz = fold_fnv_u32(fh.finish());
                        h.hash_cache.store(nz, Ordering::Relaxed);
                        nz
                    };
                    5u8.hash(state);
                    h32.hash(state);
                }
                HeapPayload::ShapeMap { .. }
                | HeapPayload::ChampMap(_)
                | HeapPayload::SortedMap { .. } => {
                    8u8.hash(state);
                    let entries = self.map_entries();
                    entries.len().hash(state);
                    let mut acc: u64 = 0;
                    for (k, v) in &entries {
                        let mut h = FnvHasher::new();
                        k.hash(&mut h);
                        v.hash(&mut h);
                        acc = acc.wrapping_add(h.finish());
                    }
                    acc.hash(state);
                }
                HeapPayload::Closure { func_id, .. } => {
                    9u8.hash(state);
                    func_id.hash(state);
                }
                HeapPayload::Resource(arc) | HeapPayload::BoxedClosure(arc) => {
                    41u8.hash(state);
                    (Arc::as_ptr(arc) as *const () as usize).hash(state);
                }
                HeapPayload::BigInt(b) => {
                    if let Some(i) = b.to_i64() {
                        Value::int(i).hash(state);
                    } else {
                        10u8.hash(state);
                        b.hash(state);
                    }
                }
                HeapPayload::Ratio(r) => {
                    12u8.hash(state);
                    r.hash(state);
                }
                HeapPayload::Decimal(d) => {
                    11u8.hash(state);
                    d.hash(state);
                }
                HeapPayload::LazySeq(l) => {
                    13u8.hash(state);
                    (Arc::as_ptr(l) as usize).hash(state);
                }
                HeapPayload::Reduced(v) => {
                    14u8.hash(state);
                    v.hash(state);
                }
                HeapPayload::Set(_) | HeapPayload::SortedSet { .. } => {
                    15u8.hash(state);
                    let elems = self.set_elems();
                    elems.len().hash(state);
                    let mut acc: u64 = 0;
                    for e in &elems {
                        let mut h = FnvHasher::new();
                        e.hash(&mut h);
                        acc = acc.wrapping_add(h.finish());
                    }
                    acc.hash(state);
                }
                HeapPayload::Pid(id) => {
                    16u8.hash(state);
                    id.hash(state);
                }
                HeapPayload::Ref(id) => {
                    17u8.hash(state);
                    id.hash(state);
                }
                HeapPayload::Port(id) => {
                    18u8.hash(state);
                    id.hash(state);
                }
                HeapPayload::Socket(id) => {
                    19u8.hash(state);
                    id.hash(state);
                }
                HeapPayload::Regex(pat) => {
                    20u8.hash(state);
                    pat.hash(state);
                }
                HeapPayload::WithMeta(inner, _) => {
                    inner.hash(state);
                }
            }
        }
    }
}

impl fmt::Display for Value {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        if self.is_nil() {
            return write!(f, "nil");
        }
        if let Some(b) = self.as_bool() {
            return write!(f, "{}", b);
        }
        if self.is_empty_list() {
            return write!(f, "()");
        }
        if let Some(n) = self.as_int() {
            return write!(f, "{}", n);
        }
        if let Some(fl) = self.as_float() {
            if fl.is_nan() {
                return write!(f, "NaN");
            }
            if fl == f64::INFINITY {
                return write!(f, "Infinity");
            }
            if fl == f64::NEG_INFINITY {
                return write!(f, "-Infinity");
            }
            let s = format!("{}", fl);
            if !s.contains('.') && !s.contains('e') && !s.contains('E') {
                return write!(f, "{}.0", s);
            }
            return write!(f, "{}", s);
        }
        if let Some(a) = self.as_atom() {
            return write!(f, ":{}", atom_name(a));
        }
        if let Some(sym) = self.as_symbol() {
            return write!(f, "{}", atom_name(sym));
        }
        if let Some((aid, _)) = self.as_prim() {
            return write!(f, "#<prim {}>", atom_name(aid));
        }
        if let Some(s) = self.as_str_owned() {
            return write!(f, "{}", s);
        }
        if self.is_atom_ref() {
            return match atom_deref(self) {
                Ok(v) => write!(f, "#atom<{}>", v),
                Err(_) => write!(f, "#atom<disposed>"),
            };
        }
        if let Some(h) = self.as_heap() {
            match &h.payload {
                HeapPayload::Tuple(xs) => {
                    write!(f, "{{")?;
                    for (i, x) in xs.iter().enumerate() {
                        if i > 0 {
                            write!(f, ", ")?;
                        }
                        write!(f, "{}", x)?;
                    }
                    write!(f, "}}")
                }
                HeapPayload::Vec(xs) => {
                    write!(f, "[")?;
                    for (i, x) in xs.iter().enumerate() {
                        if i > 0 {
                            write!(f, " ")?;
                        }
                        write!(f, "{}", x)?;
                    }
                    write!(f, "]")
                }
                HeapPayload::Cons(hd, tl) => {
                    write!(f, "({}", hd)?;
                    let mut cur = tl.clone();
                    loop {
                        if cur.is_empty_list() {
                            break;
                        }
                        if let Some(ch) = cur.as_heap() {
                            if let HeapPayload::Cons(h2, t2) = &ch.payload {
                                write!(f, " {}", h2)?;
                                cur = t2.clone();
                                continue;
                            }
                        }
                        write!(f, " . {}", cur)?;
                        break;
                    }
                    write!(f, ")")
                }
                HeapPayload::ShapeMap { shape, values } => {
                    write!(f, "{{")?;
                    for (i, (k, v)) in shape_keys(*shape).into_iter().zip(values.iter()).enumerate()
                    {
                        if i > 0 {
                            write!(f, ", ")?;
                        }
                        write!(f, ":{} {}", atom_name(k), v)?;
                    }
                    write!(f, "}}")
                }
                HeapPayload::ChampMap(n) => {
                    let mut all = Vec::with_capacity(n.count);
                    n.collect_entries(&mut all);
                    write!(f, "{{")?;
                    for (i, (k, v)) in all.iter().enumerate() {
                        if i > 0 {
                            write!(f, ", ")?;
                        }
                        write!(f, "{} {}", k, v)?;
                    }
                    write!(f, "}}")
                }
                HeapPayload::Bytes { len, .. } => write!(f, "#bytes<{}>", len),
                HeapPayload::Closure { func_id, arity, .. } => {
                    write!(f, "#fn<{}/{}>", func_id, arity)
                }
                HeapPayload::Resource(_) => write!(f, "#resource"),
                HeapPayload::BoxedClosure(_) => write!(f, "#fn"),
                HeapPayload::Int64(n) => write!(f, "{}", n),
                HeapPayload::BigInt(b) => write!(f, "{}", b),
                HeapPayload::Ratio(r) => write!(f, "{}", r),
                HeapPayload::Decimal(d) => write!(f, "{}", d),
                HeapPayload::LazySeq(_) => write!(f, "#lazy-seq"),
                HeapPayload::Reduced(v) => write!(f, "#reduced<{}>", v),
                HeapPayload::Set(n) => {
                    write!(f, "#{{")?;
                    let mut ps = Vec::with_capacity(n.count);
                    n.collect_entries(&mut ps);
                    for (i, (_, x)) in ps.iter().enumerate() {
                        if i > 0 { write!(f, " ")?; }
                        write!(f, "{}", x)?;
                    }
                    write!(f, "}}")
                }
                HeapPayload::Pid(id) => write!(f, "#pid<{}>", id),
                HeapPayload::Ref(id) => write!(f, "#ref<{}>", id),
                HeapPayload::Port(id) => write!(f, "#port<{}>", id),
                HeapPayload::Socket(id) => write!(f, "#socket<{}>", id),
                HeapPayload::Regex(pat) => write!(f, "#\"{}\"", pat),
                HeapPayload::WithMeta(inner, _) => write!(f, "{}", inner),
                HeapPayload::SortedMap { entries, .. } => {
                    write!(f, "{{")?;
                    for (i, (k, v)) in entries.iter().enumerate() {
                        if i > 0 {
                            write!(f, ", ")?;
                        }
                        write!(f, "{} {}", k, v)?;
                    }
                    write!(f, "}}")
                }
                HeapPayload::SortedSet { elems, .. } => {
                    write!(f, "#{{")?;
                    for (i, x) in elems.iter().enumerate() {
                        if i > 0 {
                            write!(f, " ")?;
                        }
                        write!(f, "{}", x)?;
                    }
                    write!(f, "}}")
                }
                HeapPayload::Str { .. } => unreachable!(),
            }
        } else {
            write!(f, "#<unknown>")
        }
    }
}

impl fmt::Debug for Value {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}", self)
    }
}

// ============================================================================
// Total Erlang-Term Ordering (`OrdValue`) for Ordered Tables & Comparisons
// ============================================================================

fn term_rank(v: &Value) -> u8 {
    let v = v.unwrap_meta();
    if v.as_int().is_some() || v.as_float().is_some() || v.as_bigint().is_some() {
        return 0; // Number
    }
    if v.is_nil() || v.as_bool().is_some() || v.as_atom().is_some() || v.as_symbol().is_some() {
        return 1; // Atom / Keyword / Bool / Nil
    }
    if v.is_prim() {
        return 9;
    }
    if v.is_short_str() {
        return 8; // Inline ShortStr (<= 5 UTF-8 bytes) shares rank with heap Str/Bytes
    }
    if let Some(h) = v.as_heap() {
        match &h.payload {
            HeapPayload::Decimal(_) | HeapPayload::Int64(_) | HeapPayload::BigInt(_) | HeapPayload::Ratio(_) => 0,
            HeapPayload::Ref(_) => 2,
            HeapPayload::Port(_) => 3,
            HeapPayload::Pid(_) => 4,
            HeapPayload::Tuple(_) => 5,
            HeapPayload::ChampMap(_)
            | HeapPayload::ShapeMap { .. }
            | HeapPayload::SortedMap { .. }
            | HeapPayload::Set(_)
            | HeapPayload::SortedSet { .. } => 6,
            HeapPayload::Cons(_, _) | HeapPayload::Vec(_) | HeapPayload::LazySeq(_) => 7,
            HeapPayload::Str { .. } | HeapPayload::Bytes { .. } | HeapPayload::Regex(_) => 8,
            _ => 9,
        }
    } else if v.is_empty_list() {
        7
    } else {
        9
    }
}

fn as_num_f64(v: &Value) -> Option<f64> {
    numeric_as_f64(v)
}

pub fn numeric_as_f64(v: &Value) -> Option<f64> {
    if let Some(i) = v.as_int() {
        return Some(i as f64);
    }
    if let Some(f) = v.as_float() {
        return Some(f);
    }
    if let Some(h) = v.as_heap() {
        match &h.payload {
            HeapPayload::BigInt(b) => return Some(b.to_f64()),
            HeapPayload::Ratio(r) => return Some(r.to_f64()),
            HeapPayload::Decimal(d) => return Some(d.to_f64()),
            _ => {}
        }
    }
    None
}

fn value_as_exact_ratio(v: &Value) -> Option<Ratio> {
    if let Some(i) = v.as_int() {
        return Some(Ratio::from_bigint(BigInt::from_i64(i)));
    }
    if let Some(f) = v.as_float() {
        return Ratio::from_f64_exact(f);
    }
    if let Some(h) = v.as_heap() {
        match &h.payload {
            HeapPayload::BigInt(b) => return Some(Ratio::from_bigint(b.clone())),
            HeapPayload::Ratio(r) => return Some(r.clone()),
            HeapPayload::Decimal(d) => return Some(d.to_ratio()),
            _ => {}
        }
    }
    None
}

fn value_as_decimal(v: &Value) -> Option<Decimal> {
    if let Some(d) = v.as_decimal() {
        return Some(d.clone());
    }
    if let Some(b) = v.as_bigint() {
        return Some(Decimal::from_bigint(b));
    }
    if let Some(f) = v.as_float() {
        if f.is_finite() {
            return Decimal::parse(&format!("{}", f)).ok();
        }
    }
    None
}

/// Exact Clojure numeric partial comparison across Int, BigInt, Ratio, Decimal, and Float.
/// Returns `None` if either operand is `NaN` or non-numeric.
pub fn numeric_partial_cmp(a: &Value, b: &Value) -> Option<std::cmp::Ordering> {
    use std::cmp::Ordering;
    if let (Some(x), Some(y)) = (a.as_int(), b.as_int()) {
        return Some(x.cmp(&y));
    }
    if let (Some(x), Some(y)) = (a.as_float(), b.as_float()) {
        return x.partial_cmp(&y);
    }
    if let (Some(x), Some(y)) = (a.as_bigint(), b.as_bigint()) {
        return Some(x.cmp(&y));
    }
    if let (Some(x), Some(y)) = (a.as_decimal(), b.as_decimal()) {
        return Some(x.cmp_value(y));
    }
    if !a.is_number() || !b.is_number() {
        return None;
    }
    // Handle NaN / +/-Infinity cleanly
    if let Some(fa) = a.as_float() {
        if fa.is_nan() {
            return None;
        }
        if fa.is_infinite() {
            if let Some(fb) = b.as_float() {
                if fb.is_nan() {
                    return None;
                }
            }
            return Some(if fa.is_sign_positive() {
                Ordering::Greater
            } else {
                Ordering::Less
            });
        }
    }
    if let Some(fb) = b.as_float() {
        if fb.is_nan() {
            return None;
        }
        if fb.is_infinite() {
            return Some(if fb.is_sign_positive() {
                Ordering::Less
            } else {
                Ordering::Greater
            });
        }
    }
    let ra = value_as_exact_ratio(a)?;
    let rb = value_as_exact_ratio(b)?;
    Some(ra.cmp(&rb))
}

/// Clojure cross-category numeric equality (`==`): returns `false` for `NaN`.
#[inline]
pub fn numeric_eq(a: &Value, b: &Value) -> bool {
    numeric_partial_cmp(a, b) == Some(std::cmp::Ordering::Equal)
}

pub fn numeric_neg(a: &Value) -> Result<Value, String> {
    if let Some(i) = a.as_int() {
        return Ok(match i.checked_neg() {
            Some(n) => Value::int(n),
            None => Value::bigint(BigInt::from_i128(-(i as i128))),
        });
    }
    if let Some(f) = a.as_float() {
        return Ok(Value::float(-f));
    }
    if let Some(h) = a.as_heap() {
        match &h.payload {
            HeapPayload::BigInt(b) => return Ok(Value::bigint(b.negate())),
            HeapPayload::Ratio(r) => return Ok(Value::ratio(r.negate())),
            HeapPayload::Decimal(d) => return Ok(Value::decimal(d.negate())),
            _ => {}
        }
    }
    Err(format!("cannot negate non-number: {}", a))
}

pub fn numeric_add(a: &Value, b: &Value) -> Result<Value, String> {
    if let (Some(x), Some(y)) = (a.as_int(), b.as_int()) {
        return Ok(match x.checked_add(y) {
            Some(z) => Value::int(z),
            None => Value::bigint(BigInt::from_i128(x as i128 + y as i128)),
        });
    }
    if a.as_float().is_some() || b.as_float().is_some() {
        let fa = numeric_as_f64(a).ok_or_else(|| format!("non-number in +: {}", a))?;
        let fb = numeric_as_f64(b).ok_or_else(|| format!("non-number in +: {}", b))?;
        return Ok(Value::float(fa + fb));
    }
    if a.as_ratio().is_some() || b.as_ratio().is_some() {
        if a.as_decimal().is_some() || b.as_decimal().is_some() {
            let da = value_as_decimal(a).ok_or_else(|| "cannot combine Ratio and Decimal without precision".to_string())?;
            let db = value_as_decimal(b).ok_or_else(|| "cannot combine Ratio and Decimal without precision".to_string())?;
            return Ok(Value::decimal(da.add(&db)));
        }
        let ra = value_as_exact_ratio(a).ok_or_else(|| format!("non-number in +: {}", a))?;
        let rb = value_as_exact_ratio(b).ok_or_else(|| format!("non-number in +: {}", b))?;
        return Ok(Value::ratio(ra.add(&rb)));
    }
    if a.as_decimal().is_some() || b.as_decimal().is_some() {
        let da = value_as_decimal(a).ok_or_else(|| format!("non-number in +: {}", a))?;
        let db = value_as_decimal(b).ok_or_else(|| format!("non-number in +: {}", b))?;
        return Ok(Value::decimal(da.add(&db)));
    }
    if let (Some(ba), Some(bb)) = (a.as_bigint(), b.as_bigint()) {
        return Ok(Value::bigint(ba.add(&bb)));
    }
    Err(format!("non-number in +: {} and {}", a, b))
}

pub fn numeric_sub(a: &Value, b: &Value) -> Result<Value, String> {
    if let (Some(x), Some(y)) = (a.as_int(), b.as_int()) {
        return Ok(match x.checked_sub(y) {
            Some(z) => Value::int(z),
            None => Value::bigint(BigInt::from_i128(x as i128 - y as i128)),
        });
    }
    if a.as_float().is_some() || b.as_float().is_some() {
        let fa = numeric_as_f64(a).ok_or_else(|| format!("non-number in -: {}", a))?;
        let fb = numeric_as_f64(b).ok_or_else(|| format!("non-number in -: {}", b))?;
        return Ok(Value::float(fa - fb));
    }
    if a.as_ratio().is_some() || b.as_ratio().is_some() {
        let ra = value_as_exact_ratio(a).ok_or_else(|| format!("non-number in -: {}", a))?;
        let rb = value_as_exact_ratio(b).ok_or_else(|| format!("non-number in -: {}", b))?;
        return Ok(Value::ratio(ra.sub(&rb)));
    }
    if a.as_decimal().is_some() || b.as_decimal().is_some() {
        let da = value_as_decimal(a).ok_or_else(|| format!("non-number in -: {}", a))?;
        let db = value_as_decimal(b).ok_or_else(|| format!("non-number in -: {}", b))?;
        return Ok(Value::decimal(da.sub(&db)));
    }
    if let (Some(ba), Some(bb)) = (a.as_bigint(), b.as_bigint()) {
        return Ok(Value::bigint(ba.sub(&bb)));
    }
    Err(format!("non-number in -: {} and {}", a, b))
}

pub fn numeric_mul(a: &Value, b: &Value) -> Result<Value, String> {
    if let (Some(x), Some(y)) = (a.as_int(), b.as_int()) {
        return Ok(match x.checked_mul(y) {
            Some(z) => Value::int(z),
            None => Value::bigint(BigInt::from_i128(x as i128 * y as i128)),
        });
    }
    if a.as_float().is_some() || b.as_float().is_some() {
        let fa = numeric_as_f64(a).ok_or_else(|| format!("non-number in *: {}", a))?;
        let fb = numeric_as_f64(b).ok_or_else(|| format!("non-number in *: {}", b))?;
        return Ok(Value::float(fa * fb));
    }
    if a.as_ratio().is_some() || b.as_ratio().is_some() {
        let ra = value_as_exact_ratio(a).ok_or_else(|| format!("non-number in *: {}", a))?;
        let rb = value_as_exact_ratio(b).ok_or_else(|| format!("non-number in *: {}", b))?;
        return Ok(Value::ratio(ra.mul(&rb)));
    }
    if a.as_decimal().is_some() || b.as_decimal().is_some() {
        let da = value_as_decimal(a).ok_or_else(|| format!("non-number in *: {}", a))?;
        let db = value_as_decimal(b).ok_or_else(|| format!("non-number in *: {}", b))?;
        return Ok(Value::decimal(da.mul(&db)));
    }
    if let (Some(ba), Some(bb)) = (a.as_bigint(), b.as_bigint()) {
        return Ok(Value::bigint(ba.mul(&bb)));
    }
    Err(format!("non-number in *: {} and {}", a, b))
}

pub fn numeric_div(a: &Value, b: &Value) -> Result<Value, String> {
    if a.as_float().is_some() || b.as_float().is_some() {
        let fa = numeric_as_f64(a).ok_or_else(|| format!("non-number in /: {}", a))?;
        let fb = numeric_as_f64(b).ok_or_else(|| format!("non-number in /: {}", b))?;
        return Ok(Value::float(fa / fb));
    }
    if a.as_decimal().is_some() || b.as_decimal().is_some() {
        let da = value_as_decimal(a).ok_or_else(|| format!("non-number in /: {}", a))?;
        let db = value_as_decimal(b).ok_or_else(|| format!("non-number in /: {}", b))?;
        return Ok(Value::decimal(da.div_exact(&db)?));
    }
    let ra = value_as_exact_ratio(a).ok_or_else(|| format!("non-number in /: {}", a))?;
    let rb = value_as_exact_ratio(b).ok_or_else(|| format!("non-number in /: {}", b))?;
    Ok(Value::ratio(ra.div(&rb)?))
}

fn atom_str_for_ord(v: &Value) -> String {
    if v.is_nil() { return "nil".to_string(); }
    if let Some(b) = v.as_bool() { return if b { "true".to_string() } else { "false".to_string() }; }
    if let Some(a) = v.as_atom() { return atom_name(a); }
    if let Some(s) = v.as_symbol() { return atom_name(s); }
    String::new()
}

fn bytes_for_ord(v: &Value) -> Option<&[u8]> {
    if let Some(h) = v.as_heap() {
        match &h.payload {
            HeapPayload::Str { buf, start, len } => Some(&buf[*start as usize..(*start + *len) as usize]),
            HeapPayload::Bytes { buf, start, len } => Some(&buf[*start as usize..(*start + *len) as usize]),
            HeapPayload::Regex(s) => Some(s.as_bytes()),
            _ => None,
        }
    } else {
        None
    }
}

fn clojure_comparable_category(v: &Value) -> Option<u8> {
    let v = v.unwrap_meta();
    if v.is_nil() {
        return Some(0);
    }
    if v.as_bool().is_some() {
        return Some(1);
    }
    if v.is_number() {
        return Some(2);
    }
    if v.as_atom().is_some() {
        return Some(3);
    }
    if v.as_symbol().is_some() {
        return Some(4);
    }
    if v.is_short_str() || matches!(v.payload_ref(), Some(HeapPayload::Str { .. })) {
        return Some(5);
    }
    if matches!(v.payload_ref(), Some(HeapPayload::Vec(_))) {
        return Some(6);
    }
    None
}

pub fn is_clojure_comparable(v: &Value) -> bool {
    clojure_comparable_category(v).is_some()
}

fn is_empty_singleton(v: &Value) -> bool {
    let v = v.unwrap_meta();
    if v.is_empty_list() {
        return true;
    }
    match v.payload_ref() {
        Some(HeapPayload::ChampMap(m)) => m.count == 0,
        Some(HeapPayload::ShapeMap { values, .. }) => values.is_empty(),
        Some(HeapPayload::SortedMap { entries, .. }) => entries.is_empty(),
        Some(HeapPayload::Set(s)) => s.count == 0,
        Some(HeapPayload::SortedSet { elems, .. }) => elems.is_empty(),
        _ => false,
    }
}

/// Checked Clojure `compare`: validates that both operands are `Comparable`
/// and have compatible categories, returning `Err("ClassCastException: ...")`
/// for non-comparable collections (lists, maps, sets) or incompatible types.
pub fn cmp_clojure_checked(a: &Value, b: &Value) -> Result<std::cmp::Ordering, String> {
    use std::cmp::Ordering;
    let a = a.unwrap_meta();
    let b = b.unwrap_meta();
    if a.raw_bits() == b.raw_bits() || (is_empty_singleton(a) && is_empty_singleton(b) && a == b) {
        return Ok(Ordering::Equal);
    }
    if a.is_nil() && b.is_nil() {
        return Ok(Ordering::Equal);
    }
    if a.is_nil() {
        if clojure_comparable_category(b).is_none() {
            return Err(format!("ClassCastException: {} cannot be cast to Comparable", b));
        }
        return Ok(Ordering::Less);
    }
    if b.is_nil() {
        if clojure_comparable_category(a).is_none() {
            return Err(format!("ClassCastException: {} cannot be cast to Comparable", a));
        }
        return Ok(Ordering::Greater);
    }
    let Some(ca) = clojure_comparable_category(a) else {
        return Err(format!("ClassCastException: {} cannot be cast to Comparable", a));
    };
    let Some(cb) = clojure_comparable_category(b) else {
        return Err(format!("ClassCastException: {} cannot be cast to Comparable", b));
    };
    if ca != cb {
        return Err(format!("ClassCastException: cannot compare {} and {}", a, b));
    }
    if ca == 6 {
        if let (Some(HeapPayload::Vec(xa)), Some(HeapPayload::Vec(xb))) =
            (a.payload_ref(), b.payload_ref())
        {
            if xa.len() != xb.len() {
                return Ok(xa.len().cmp(&xb.len()));
            }
            for (x, y) in xa.iter().zip(xb.iter()) {
                let c = cmp_clojure_checked(x, y)?;
                if c != Ordering::Equal {
                    return Ok(c);
                }
            }
            return Ok(Ordering::Equal);
        }
    }
    Ok(cmp_clojure(a, b))
}

/// Clojure `compare` semantics:
/// - `nil` is less than everything else
/// - Booleans: `false < true`
/// - Numbers: exact numeric comparison across Int/BigInt/Ratio/Decimal/Float
/// - Keywords & Symbols: `(namespace, name)` with `None < Some`
/// - Vectors: compared by count first, then element-by-element
/// - Strings: UTF-8 lexicographic order
/// - Falls back to `compare_terms`.
pub fn cmp_clojure(a: &Value, b: &Value) -> std::cmp::Ordering {
    use std::cmp::Ordering;
    let a = a.unwrap_meta();
    let b = b.unwrap_meta();
    if a.is_nil() && b.is_nil() {
        return Ordering::Equal;
    }
    if a.is_nil() {
        return Ordering::Less;
    }
    if b.is_nil() {
        return Ordering::Greater;
    }
    if let (Some(x), Some(y)) = (a.as_bool(), b.as_bool()) {
        return x.cmp(&y);
    }
    if a.is_number() && b.is_number() {
        if let Some(ord) = numeric_partial_cmp(a, b) {
            return ord;
        }
        if let (Some(x), Some(y)) = (as_num_f64(a), as_num_f64(b)) {
            return x.total_cmp(&y);
        }
    }
    fn split_ns_name(s: &str) -> (Option<&str>, &str) {
        if s == "/" {
            (None, "/")
        } else if let Some(idx) = s.find('/') {
            (Some(&s[..idx]), &s[idx + 1..])
        } else {
            (None, s)
        }
    }
    if let (Some(ka), Some(kb)) = (a.as_atom(), b.as_atom()) {
        let sa = atom_name(ka);
        let sb = atom_name(kb);
        return split_ns_name(&sa).cmp(&split_ns_name(&sb));
    }
    if let (Some(sa), Some(sb)) = (a.as_symbol(), b.as_symbol()) {
        let na = atom_name(sa);
        let nb = atom_name(sb);
        return split_ns_name(&na).cmp(&split_ns_name(&nb));
    }
    if let (Some(HeapPayload::Vec(xa)), Some(HeapPayload::Vec(xb))) =
        (a.payload_ref(), b.payload_ref())
    {
        if xa.len() != xb.len() {
            return xa.len().cmp(&xb.len());
        }
        for (x, y) in xa.iter().zip(xb.iter()) {
            let c = cmp_clojure(x, y);
            if c != Ordering::Equal {
                return c;
            }
        }
        return Ordering::Equal;
    }
    compare_terms(a, b)
}

/// The total order behind ordered tables, sorted collections and sort.
///
/// Two values compare Equal exactly when they are `=`: tables key by this
/// order, so an Equal between unequal values makes them one key. Each rank
/// compares contents first and then, where contents tie, the kind of value
/// that `=` distinguishes (1 and 1.0, :a and 'a, "a" and #"a"). Metadata is
/// ignored at every depth, as `=` ignores it.
pub fn compare_terms(a: &Value, b: &Value) -> std::cmp::Ordering {
    let (a, b) = (a.unwrap_meta(), b.unwrap_meta());
    if a == b {
        return std::cmp::Ordering::Equal;
    }
    let rank = term_rank(a);
    if rank != term_rank(b) {
        return rank.cmp(&term_rank(b));
    }
    compare_within_rank(rank, a, b).then_with(|| kind_within_rank(a).cmp(&kind_within_rank(b)))
}

/// Within one rank, the kinds of value `=` keeps apart. Values of one
/// kind with equal contents are `=`, so they keep comparing Equal.
fn kind_within_rank(v: &Value) -> u8 {
    if v.as_int().is_some() || v.is_nil() || v.is_short_str() {
        return 0;
    }
    if v.as_float().is_some() {
        return 3;
    }
    if v.as_bool().is_some() {
        return 1;
    }
    if v.as_atom().is_some() {
        return 2;
    }
    if v.as_symbol().is_some() {
        return 3;
    }
    match v.as_heap().map(|h| &h.payload) {
        Some(HeapPayload::Ratio(_)) => 1,
        Some(HeapPayload::Decimal(_)) => 2,
        Some(HeapPayload::Bytes { .. }) => 1,
        Some(HeapPayload::Regex(_)) => 2,
        _ => 0,
    }
}

fn compare_within_rank(rank: u8, a: &Value, b: &Value) -> std::cmp::Ordering {
    use std::cmp::Ordering;
    match rank {
        0 => {
            if let Some(ord) = numeric_partial_cmp(a, b) {
                return ord;
            }
            if let (Some(x), Some(y)) = (as_num_f64(a), as_num_f64(b)) {
                return x.total_cmp(&y);
            }
            Ordering::Equal
        }
        1 => atom_str_for_ord(a).cmp(&atom_str_for_ord(b)),
        2 => a.as_ref_id().cmp(&b.as_ref_id()),
        3 => a.as_port().cmp(&b.as_port()),
        4 => a.as_pid().cmp(&b.as_pid()),
        5 => {
            let sa: &[Value] = match a.as_heap().map(|h| &h.payload) {
                Some(HeapPayload::Tuple(xs)) => xs,
                _ => &[],
            };
            let sb: &[Value] = match b.as_heap().map(|h| &h.payload) {
                Some(HeapPayload::Tuple(xs)) => xs,
                _ => &[],
            };
            if sa.len() != sb.len() {
                return sa.len().cmp(&sb.len());
            }
            for (x, y) in sa.iter().zip(sb.iter()) {
                let c = compare_terms(x, y);
                if c != Ordering::Equal {
                    return c;
                }
            }
            Ordering::Equal
        }
        6 => {
            // Erlang map order: size, then the keys in term order, then the
            // values in that key order. Size alone made every two same-sized
            // maps "equal", so ordered tables keyed by maps collided.
            let (a, b) = (a.unwrap_meta(), b.unwrap_meta());
            let is_set = |v: &Value| {
                matches!(v.as_heap().map(|h| &h.payload),
                         Some(HeapPayload::Set(_)) | Some(HeapPayload::SortedSet { .. }))
            };
            if is_set(a) || is_set(b) {
                if is_set(a) != is_set(b) {
                    return is_set(a).cmp(&is_set(b));
                }
                let mut xa = a.set_elems();
                let mut xb = b.set_elems();
                if xa.len() != xb.len() {
                    return xa.len().cmp(&xb.len());
                }
                xa.sort_by(compare_terms);
                xb.sort_by(compare_terms);
                for (x, y) in xa.iter().zip(xb.iter()) {
                    let c = compare_terms(x, y);
                    if c != Ordering::Equal {
                        return c;
                    }
                }
                return Ordering::Equal;
            }
            let la = a.map_len();
            let lb = b.map_len();
            if la != lb {
                return la.cmp(&lb);
            }
            let sorted = |v: &Value| -> Vec<(Value, Value)> {
                let mut es = v.map_entries();
                es.sort_by(|x, y| compare_terms(&x.0, &y.0));
                es
            };
            let ea = sorted(a);
            let eb = sorted(b);
            for ((ka, _), (kb, _)) in ea.iter().zip(eb.iter()) {
                let c = compare_terms(ka, kb);
                if c != Ordering::Equal {
                    return c;
                }
            }
            for ((_, va), (_, vb)) in ea.iter().zip(eb.iter()) {
                let c = compare_terms(va, vb);
                if c != Ordering::Equal {
                    return c;
                }
            }
            Ordering::Equal
        }
        7 => {
            let collect_seq = |v: &Value| -> Vec<Value> {
                let mut out = Vec::new();
                if let Some(h) = v.as_heap() {
                    if let HeapPayload::Vec(xs) = &h.payload {
                        return xs.clone();
                    }
                }
                let mut cur = v.clone();
                while let Some(h) = cur.as_heap() {
                    if let HeapPayload::Cons(hd, tl) = &h.payload {
                        out.push(hd.clone());
                        cur = tl.clone();
                    } else {
                        break;
                    }
                }
                out
            };
            let xa = collect_seq(a);
            let xb = collect_seq(b);
            for (x, y) in xa.iter().zip(xb.iter()) {
                let c = compare_terms(x, y);
                if c != Ordering::Equal {
                    return c;
                }
            }
            xa.len().cmp(&xb.len())
        }
        8 => {
            let sb_a;
            let ba: &[u8] = if a.is_short_str() {
                let (buf, len) = a.short_str_bytes();
                sb_a = buf;
                &sb_a[..len]
            } else {
                bytes_for_ord(a).unwrap_or(&[])
            };
            let sb_b;
            let bb: &[u8] = if b.is_short_str() {
                let (buf, len) = b.short_str_bytes();
                sb_b = buf;
                &sb_b[..len]
            } else {
                bytes_for_ord(b).unwrap_or(&[])
            };
            ba.cmp(bb)
        }
        _ => a.raw_bits().cmp(&b.raw_bits()),
    }
}

#[derive(Clone, Debug)]
pub struct OrdValue(pub Value);

impl PartialEq for OrdValue {
    fn eq(&self, other: &Self) -> bool {
        compare_terms(&self.0, &other.0) == std::cmp::Ordering::Equal
    }
}
impl Eq for OrdValue {}
impl PartialOrd for OrdValue {
    fn partial_cmp(&self, other: &Self) -> Option<std::cmp::Ordering> {
        Some(self.cmp(other))
    }
}
impl Ord for OrdValue {
    fn cmp(&self, other: &Self) -> std::cmp::Ordering {
        compare_terms(&self.0, &other.0)
    }
}

#[cfg(test)]
mod short_str_ord_tests {
    use super::*;
    use std::cmp::Ordering;

    #[test]
    fn same_sized_maps_order_by_keys_then_values() {
        let m = |k: &str, v: i64| Value::empty_map().map_assoc(Value::keyword(k), Value::int(v));
        assert_eq!(compare_terms(&m("a", 1), &m("a", 1)), Ordering::Equal);
        assert_eq!(compare_terms(&m("a", 1), &m("a", 2)), Ordering::Less);
        assert_eq!(compare_terms(&m("a", 9), &m("b", 1)), Ordering::Less);
        assert_ne!(OrdValue(m("a", 1)), OrdValue(m("b", 1)));
    }

    #[test]
    fn values_that_are_not_equal_never_order_as_equal() {
        // Table keys use this order, so each pair below was one key.
        let key = |v: Value| OrdValue(v);
        assert_ne!(key(Value::keyword("a")), key(Value::symbol("a")));
        assert_ne!(key(Value::int(1)), key(Value::float(1.0)));
        assert_ne!(key(Value::nil()), key(Value::keyword("nil")));
        assert_ne!(key(Value::bool(true)), key(Value::keyword("true")));
        let tagged = |n: i64| Value::vec(vec![Value::int(n)]).with_meta(Value::keyword("m"));
        assert_ne!(key(tagged(1)), key(tagged(2)));
        let nested = |n: i64| Value::empty_map().map_assoc(Value::keyword("k"), tagged(n));
        assert_ne!(key(nested(1)), key(nested(2)));
    }

    #[test]
    fn values_that_are_equal_still_order_as_equal() {
        let key = |v: Value| OrdValue(v);
        assert_eq!(key(Value::float(0.0)), key(Value::float(-0.0)));
        assert_eq!(key(Value::vec(vec![Value::int(1)])), key(Value::vec(vec![Value::int(1)]).with_meta(Value::keyword("m"))));
        assert_eq!(compare_terms(&Value::int(1), &Value::float(1.0)), Ordering::Less);
        assert_eq!(compare_terms(&Value::int(1), &Value::float(2.0)), Ordering::Less);
    }

    #[test]
    fn short_str_lexicographic_order() {
        // Inline ShortStr (<= 5 bytes) vs inline ShortStr
        assert_eq!(compare_terms(&Value::string("ab"), &Value::string("b")), Ordering::Less);
        assert_eq!(compare_terms(&Value::string("b"), &Value::string("ab")), Ordering::Greater);
        assert_eq!(compare_terms(&Value::string(""), &Value::string("a")), Ordering::Less);
        assert_eq!(compare_terms(&Value::string("."), &Value::string("..")), Ordering::Less);
        assert_eq!(compare_terms(&Value::string("abcde"), &Value::string("abcde")), Ordering::Equal);
    }

    #[test]
    fn short_str_vs_heap_str_order() {
        // Inline ShortStr (<= 5 bytes) vs HeapPayload::Str (>= 6 bytes)
        assert_eq!(compare_terms(&Value::string("els"), &Value::string("els.ec")), Ordering::Less);
        assert_eq!(compare_terms(&Value::string("els.ec"), &Value::string("els")), Ordering::Greater);
        assert_eq!(compare_terms(&Value::string("z"), &Value::string("abcdef")), Ordering::Greater);
        assert_eq!(compare_terms(&Value::string("abcdef"), &Value::string("z")), Ordering::Less);

        // Sorting a mixed vector of short and heap strings matches Rust &str ordering
        let mut names = vec!["README.md", "els.ec", ".", "..", "els", "a", "ab", "b", "build.sh"];
        let mut expected = names.clone();
        expected.sort();

        let mut vals: Vec<OrdValue> = names.drain(..).map(|s| OrdValue(Value::string(s))).collect();
        vals.sort();
        let actual: Vec<String> = vals.into_iter().map(|v| v.0.as_str_owned().unwrap()).collect();
        assert_eq!(actual, expected);
    }

    #[test]
    fn shape_slot_cache_handles_hits_misses_and_multiple_shapes() {
        let k_a = intern_atom("__ssc_a");
        let k_b = intern_atom("__ssc_b");
        let k_c = intern_atom("__ssc_c");
        let k_missing = intern_atom("__ssc_missing");

        let s1 = register_shape(&[k_a, k_b]);
        let s2 = register_shape(&[k_b, k_c, k_a]);

        // Repeat lookups to exercise both cache miss (populate) and cache hit paths
        for _ in 0..4 {
            assert_eq!(shape_slot(s1, k_a), Some(0));
            assert_eq!(shape_slot(s1, k_b), Some(1));
            assert_eq!(shape_slot(s1, k_c), None);
            assert_eq!(shape_slot(s1, k_missing), None);

            assert_eq!(shape_slot(s2, k_b), Some(0));
            assert_eq!(shape_slot(s2, k_c), Some(1));
            assert_eq!(shape_slot(s2, k_a), Some(2));
            assert_eq!(shape_slot(s2, k_missing), None);
        }

        let m = Value::shape_map(s2, vec![Value::int(10), Value::int(20), Value::int(30)]);
        assert_eq!(m.map_get(&Value::atom(k_a)).as_int(), Some(30));
        assert_eq!(m.map_get(&Value::atom(k_b)).as_int(), Some(10));
        assert_eq!(m.map_get(&Value::atom(k_c)).as_int(), Some(20));
        assert!(m.map_get(&Value::atom(k_missing)).is_nil());
    }

    #[test]
    fn concurrent_local_atoms_and_cycle_collection_remain_sound() {
        let handles: Vec<_> = (0..8)
            .map(|tid| {
                std::thread::spawn(move || {
                    let a = Value::atom_cell(Value::int(0));
                    for i in 1..=2000i64 {
                        let cur = atom_deref(&a).unwrap().as_int().unwrap();
                        assert_eq!(cur, i - 1);
                        let a_clone = a.clone();
                        atom_reset(&a_clone, Value::int(i)).unwrap();
                        drop(a_clone);
                    }
                    assert_eq!(atom_deref(&a).unwrap().as_int(), Some(2000));
                    // Create a 2-atom cycle and drop both external handles.
                    let c1 = Value::atom_cell(Value::nil());
                    let c2 = Value::atom_cell(c1.clone());
                    atom_reset(&c1, c2.clone()).unwrap();
                    drop(c1);
                    drop(c2);
                    if tid % 2 == 0 {
                        let _ = collect_atom_cycles();
                    }
                })
            })
            .collect();
        for h in handles {
            h.join().unwrap();
        }
        // Final collection reclaims any remaining dropped cycles cleanly.
        let _ = collect_atom_cycles();
    }
}
