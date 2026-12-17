//! Enchant Pre-Linked Binary World Image (`ECIMG002`) with Reachability Tree-Shaking
//! and Tier-0 Register Bytecode (`vm.rs`) Embedding.
//!
//! Pipeline at build time (`ecimg-gen`):
//!   1. Boot `core.bl` + `compat/pure.ec` + application `.bl`/`.ec` modules
//!   2. Run `--prewarm` hook (e.g. `(ui.zellij-bar/prewarm-all-palettes!)`, proving
//!      WCAG >= 4.5:1 and caching all 10 OKLCH themes in `persistent_term`)
//!   3. Compile eligible `UserFn`s to flat Tier-0 register bytecode (`vm::compile_user_fn`)
//!   4. `--shake` (default ON for closed root images):
//!        * Compute exact transitive closure from root symbols over `ns_vars`, `globals`,
//!          `UserFn` ASTs, `BytecodeChunk` constants & `CallUserFn`/`LoadVar` edges,
//!          `protocols`, `multimethods`, `AtomCell`s, `BoxedClosure`s, and `EnvFrame`s
//!        * Drop unreachable `UserFn`s, macros, vars, aliases, refers, and protocols
//!        * Strip `FnClause` ASTs on bytecode-compiled functions (shipping only flat `Vec<Op>`)
//!        * Compact `func_id`s (`0..K`) and `AtomId`s (`0..M`) densely
//!   5. Emit compact LEB128 binary `ECIMG002` for sub-15ms Wasmi cold boot!

use crate::macro_eval::{EnvFrame, EvalRuntime, FnClause, SharedWorld, UserFn};
use crate::numeric::{BigInt, Decimal, Ratio};
use crate::value::{preload_atoms_remapped, register_shape, AtomId, ShapeId, Value};
use crate::ec_vm::{ArityChunk, BytecodeFn, Op};
use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::atomic::AtomicU64;
use std::sync::{Arc, RwLock};

use crate::value::{atom_alloc, atom_deref, atom_name, atom_reset, intern_atom, snapshot_atoms, snapshot_shapes, HeapPayload, LazyState};
use crate::ec_vm::compile_user_fn;

pub(crate) const MAGIC: &[u8; 8] = b"ECIMG003";
pub(crate) const MAGIC_PAGED: &[u8; 8] = b"ECIMG004";
pub(crate) const PAGED_FN_NS: &str = "__ec_paged__";

/// Backing store for demand-paged `ECIMG004` images.
/// Keeps the raw image bytes + decoded remap tables so individual functions
/// (`UserFn` + pre-compiled `BytecodeFn`) materialize lazily on first call.
pub struct PagedImageStore {
    data: Arc<[u8]>,
    atom_remap: Vec<AtomId>,
    shape_remap: Vec<ShapeId>,
    atom_cells: Vec<Value>,
    env_frames: Vec<Option<Arc<EnvFrame>>>,
    boxed_fns: Vec<Option<Arc<UserFn>>>,
    fn_spans: Vec<(usize, usize)>,
}

impl PagedImageStore {
    pub(crate) fn decode_fn(&self, idx: usize) -> Result<(UserFn, Option<BytecodeFn>), String> {
        let &(off, len) = self
            .fn_spans
            .get(idx)
            .ok_or_else(|| format!("ecimg004: fn index {} out of range", idx))?;
        if off + len > self.data.len() {
            return Err(format!("ecimg004: fn {} span out of bounds", idx));
        }
        let mut r = ImgReader {
            data: &self.data,
            pos: off,
            atom_remap: self.atom_remap.clone(),
            shape_remap: self.shape_remap.clone(),
            atom_cells: self.atom_cells.clone(),
            env_frames: self
                .env_frames
                .iter()
                .map(|v| ImageEntry { offset: None, value: v.clone() })
                .collect(),
            boxed_fns: self
                .boxed_fns
                .iter()
                .map(|v| ImageEntry { offset: None, value: v.clone() })
                .collect(),
            indexing: false,
        };
        let uf = r.read_user_fn()?;
        let bc = if r.u8()? != 0 {
            Some(r.read_bytecode()?)
        } else {
            None
        };
        Ok((uf, bc))
    }
}

fn paged_fn_sentinel() -> Arc<UserFn> {
    Arc::new(UserFn {
        name: None,
        def_ns: PAGED_FN_NS.to_string(),
        def_ns_id: intern_atom(PAGED_FN_NS),
        clauses: Vec::new(),
        env: None,
        is_macro: false,
    })
}

const TAG_NIL: u8 = 0;
const TAG_FALSE: u8 = 1;
const TAG_TRUE: u8 = 2;
const TAG_EMPTY_LIST: u8 = 3;
const TAG_INT: u8 = 4;
const TAG_FLOAT: u8 = 5;
const TAG_KEYWORD: u8 = 6;
const TAG_SYMBOL: u8 = 7;
const TAG_STR: u8 = 8;
const TAG_BYTES: u8 = 9;
const TAG_VEC: u8 = 10;
const TAG_LIST: u8 = 11;
const TAG_TUPLE: u8 = 12;
const TAG_SET: u8 = 13;
const TAG_MAP: u8 = 14;
const TAG_SHAPEMAP: u8 = 15;
const TAG_CLOSURE: u8 = 16;
const TAG_ATOM_CELL: u8 = 17;
const TAG_BIGINT: u8 = 18;
const TAG_DECIMAL: u8 = 19;
const TAG_PID: u8 = 20;
const TAG_REF: u8 = 21;
const TAG_BOXED_CLOSURE: u8 = 22;
const TAG_LAZY_THUNK: u8 = 23;
const TAG_LAZY_REALIZED: u8 = 24;
const TAG_REGEX: u8 = 25;
const TAG_RATIO: u8 = 26;
const TAG_WITH_META: u8 = 27;
const TAG_SORTED_MAP: u8 = 28;
const TAG_SORTED_SET: u8 = 29;
const TAG_PRIM: u8 = 30;

#[derive(Clone, Debug)]
pub struct ImageOptions {
    /// Enable structurally sound reachability tree-shaking from `roots`.
    pub shake: bool,
    /// Fully qualified root symbols (`"ns/name"`) to preserve when `shake = true`.
    pub roots: Vec<String>,
    /// Compile eligible surviving `UserFn`s into Tier-0 register bytecode (`vm.rs`).
    pub compile_bytecode: bool,
    /// Strip AST `FnClause`s for functions compiled to Tier-0 register bytecode.
    pub strip_bytecode_ast: bool,
    /// Keep compile-time macros (needed for interactive macro-defining REPLs).
    pub keep_macros: bool,
    /// Run pure-Enchant compile-time AST optimizer (`compat/optimize.ec`) before bytecode gen.
    pub optimize_ast: bool,
    /// Optional `persistent_term` key prefixes (e.g. `":loom.palette/resolved"`) to prune
    /// before shaking when building minimal data-only images.
    pub prune_pt_prefixes: Vec<String>,
}

impl Default for ImageOptions {
    fn default() -> Self {
        Self {
            shake: true,
            roots: Vec::new(),
            compile_bytecode: true,
            strip_bytecode_ast: true,
            keep_macros: false,
            optimize_ast: true,
            prune_pt_prefixes: Vec::new(),
        }
    }
}

#[derive(Clone, Debug, Default)]
pub struct ImageReport {
    pub bytes: usize,
    pub total_fns_before: usize,
    pub kept_fns: usize,
    pub bytecode_fns: usize,
    pub stripped_ast_fns: usize,
    pub total_atoms_before: usize,
    pub kept_atoms: usize,
    pub kept_shapes: usize,
    pub atom_cells: usize,
    pub env_frames: usize,
    pub boxed_fns: usize,
    pub uncompiled_fns: Vec<String>,
}

// ============================================================================
// Reachability Tree-Shaker Bridge (Policy lives in `compiler.image.shake`)
// ============================================================================

struct ShakenKeep {
    kept_fns: Vec<usize>,
    kept_globals: HashSet<AtomId>,
    kept_ns_vars: HashMap<String, HashSet<AtomId>>,
    kept_ns_aliases: HashMap<String, HashSet<String>>,
    kept_ns_refers: HashMap<String, HashSet<AtomId>>,
    kept_protocols: HashSet<AtomId>,
}

#[derive(Default)]
struct EdgeBag {
    fns: Vec<usize>,
    cells: Vec<usize>,
    envs: Vec<usize>,
    boxed: Vec<usize>,
    syms: Vec<AtomId>,
    prims: Vec<AtomId>,
    vars: Vec<(AtomId, AtomId)>,
    const_syms: Vec<AtomId>,
    eduction: bool,
}

impl EdgeBag {
    fn is_empty(&self) -> bool {
        !self.eduction
            && self.fns.is_empty()
            && self.cells.is_empty()
            && self.envs.is_empty()
            && self.boxed.is_empty()
            && self.syms.is_empty()
            && self.prims.is_empty()
            && self.vars.is_empty()
            && self.const_syms.is_empty()
    }

    fn into_value(mut self) -> Value {
        if self.is_empty() {
            return Value::nil();
        }
        let mut m = Value::empty_map();
        if self.eduction {
            m = m.map_assoc(Value::keyword("eduction?"), Value::bool(true));
        }
        if !self.fns.is_empty() {
            self.fns.sort_unstable();
            self.fns.dedup();
            m = m.map_assoc(
                Value::keyword("fns"),
                Value::vec(self.fns.into_iter().map(|i| Value::int(i as i64)).collect()),
            );
        }
        if !self.cells.is_empty() {
            self.cells.sort_unstable();
            self.cells.dedup();
            m = m.map_assoc(
                Value::keyword("cells"),
                Value::vec(self.cells.into_iter().map(|i| Value::int(i as i64)).collect()),
            );
        }
        if !self.envs.is_empty() {
            self.envs.sort_unstable();
            self.envs.dedup();
            m = m.map_assoc(
                Value::keyword("envs"),
                Value::vec(self.envs.into_iter().map(|i| Value::int(i as i64)).collect()),
            );
        }
        if !self.boxed.is_empty() {
            self.boxed.sort_unstable();
            self.boxed.dedup();
            m = m.map_assoc(
                Value::keyword("boxed"),
                Value::vec(self.boxed.into_iter().map(|i| Value::int(i as i64)).collect()),
            );
        }
        if !self.syms.is_empty() {
            self.syms.sort_unstable_by_key(|a| a.0);
            self.syms.dedup();
            m = m.map_assoc(
                Value::keyword("syms"),
                Value::vec(self.syms.into_iter().map(|a| Value::string(&atom_name(a))).collect()),
            );
        }
        if !self.vars.is_empty() {
            self.vars.sort_unstable_by_key(|&(ns, sym)| (ns.0, sym.0));
            self.vars.dedup();
            m = m.map_assoc(
                Value::keyword("vars"),
                Value::vec(
                    self.vars
                        .into_iter()
                        .map(|(ns, sym)| {
                            Value::vec(vec![
                                Value::string(&atom_name(ns)),
                                Value::string(&atom_name(sym)),
                            ])
                        })
                        .collect(),
                ),
            );
        }
        if !self.const_syms.is_empty() {
            self.const_syms.sort_unstable_by_key(|a| a.0);
            self.const_syms.dedup();
            m = m.map_assoc(
                Value::keyword("const-syms"),
                Value::vec(
                    self.const_syms
                        .into_iter()
                        .map(|a| Value::string(&atom_name(a)))
                        .collect(),
                ),
            );
        }
        if !self.prims.is_empty() {
            self.prims.sort_unstable_by_key(|a| a.0);
            self.prims.dedup();
            m = m.map_assoc(
                Value::keyword("prims"),
                Value::vec(
                    self.prims
                        .into_iter()
                        .map(|a| Value::string(&atom_name(a)))
                        .collect(),
                ),
            );
        }
        m
    }
}

struct GraphExtractor {
    eduction_atom: AtomId,
    ephemeral_kw: Value,
    proto_kw: Value,
    cells: Vec<Value>,
    cell_ids: HashMap<u64, usize>,
    ephemeral_cells: HashSet<u64>,
    envs: Vec<Arc<EnvFrame>>,
    env_ids: HashMap<usize, usize>,
    boxed: Vec<Arc<UserFn>>,
    boxed_ids: HashMap<usize, usize>,
}

impl GraphExtractor {
    fn new() -> Self {
        Self {
            eduction_atom: intern_atom("eduction"),
            ephemeral_kw: Value::keyword("ec.image/ephemeral"),
            proto_kw: Value::keyword("__ec_proto"),
            cells: Vec::new(),
            cell_ids: HashMap::new(),
            ephemeral_cells: HashSet::new(),
            envs: Vec::new(),
            env_ids: HashMap::new(),
            boxed: Vec::new(),
            boxed_ids: HashMap::new(),
        }
    }

    fn intern_cell(&mut self, cell: &Value) -> usize {
        let bare = cell.unwrap_meta();
        let key = bare.raw_bits();
        if let Some(&id) = self.cell_ids.get(&key) {
            return id;
        }
        let id = self.cells.len();
        self.cell_ids.insert(key, id);
        self.cells.push(bare.clone());
        id
    }

    fn intern_env(&mut self, env: &Arc<EnvFrame>) -> usize {
        let key = Arc::as_ptr(env) as usize;
        if let Some(&id) = self.env_ids.get(&key) {
            return id;
        }
        let id = self.envs.len();
        self.env_ids.insert(key, id);
        self.envs.push(env.clone());
        id
    }

    fn intern_boxed(&mut self, uf: &Arc<UserFn>) -> usize {
        let key = Arc::as_ptr(uf) as usize;
        if let Some(&id) = self.boxed_ids.get(&key) {
            return id;
        }
        let id = self.boxed.len();
        self.boxed_ids.insert(key, id);
        self.boxed.push(uf.clone());
        id
    }

    fn scan_val(&mut self, v: &Value, trace_syms: bool, bag: &mut EdgeBag) {
        if let Some(h) = v.as_heap() {
            if let HeapPayload::WithMeta(inner, meta) = &h.payload {
                if inner.is_atom_ref() && meta.map_get(&self.ephemeral_kw).is_truthy() {
                    self.ephemeral_cells.insert(inner.unwrap_meta().raw_bits());
                    self.scan_val(meta, false, bag);
                    return;
                }
                if !trace_syms && meta.map_get(&self.proto_kw).is_truthy() {
                    if let Some(sym) = inner.as_symbol() {
                        bag.const_syms.push(sym);
                    }
                    self.scan_val(meta, false, bag);
                    return;
                }
                self.scan_val(inner, trace_syms, bag);
                self.scan_val(meta, false, bag);
                return;
            }
        }
        if v.as_atom() == Some(self.eduction_atom) {
            bag.eduction = true;
            return;
        }
        if let Some((aid, _)) = v.as_prim() {
            bag.prims.push(aid);
            return;
        }
        if let Some(sym) = v.as_symbol() {
            if trace_syms {
                bag.syms.push(sym);
            }
            return;
        }
        if v.is_atom_ref() {
            let cid = self.intern_cell(v);
            bag.cells.push(cid);
            return;
        }
        if let Some(h) = v.as_heap() {
            match &h.payload {
                HeapPayload::Vec(xs) => {
                    for x in xs {
                        self.scan_val(x, trace_syms, bag);
                    }
                }
                HeapPayload::Tuple(xs) => {
                    for x in xs.iter() {
                        self.scan_val(x, trace_syms, bag);
                    }
                }
                HeapPayload::Cons(hd, tl) => {
                    self.scan_val(hd, trace_syms, bag);
                    let mut cur = tl.clone();
                    while let Some(h2) = cur.as_heap() {
                        if let HeapPayload::Cons(h_item, t_next) = &h2.payload {
                            self.scan_val(h_item, trace_syms, bag);
                            cur = t_next.clone();
                        } else {
                            self.scan_val(&cur, trace_syms, bag);
                            break;
                        }
                    }
                }
                HeapPayload::Set(_) => {
                    for k in v.set_elems() {
                        self.scan_val(&k, trace_syms, bag);
                    }
                }
                HeapPayload::ChampMap(_) => {
                    for (k, val) in v.map_entries() {
                        self.scan_val(&k, trace_syms, bag);
                        self.scan_val(&val, trace_syms, bag);
                    }
                }
                HeapPayload::ShapeMap { values, .. } => {
                    for x in values.iter() {
                        self.scan_val(x, trace_syms, bag);
                    }
                }
                HeapPayload::Closure { func_id, captures, .. } => {
                    bag.fns.push(*func_id as usize);
                    for c in captures.iter() {
                        self.scan_val(c, false, bag);
                    }
                }
                HeapPayload::BoxedClosure(arc) => {
                    if let Ok(uf) = arc.clone().downcast::<UserFn>() {
                        let bid = self.intern_boxed(&uf);
                        bag.boxed.push(bid);
                    }
                }
                HeapPayload::LazySeq(cell) => {
                    let inner = match &*cell.lock().unwrap() {
                        LazyState::Thunk(tv) | LazyState::Realized(tv) => tv.clone(),
                        LazyState::Realizing => Value::nil(),
                    };
                    self.scan_val(&inner, false, bag);
                }
                HeapPayload::SortedMap { entries, cmp } => {
                    for (k, val) in entries {
                        self.scan_val(k, false, bag);
                        self.scan_val(val, false, bag);
                    }
                    if let Some(c) = cmp {
                        self.scan_val(c, false, bag);
                    }
                }
                HeapPayload::SortedSet { elems, cmp } => {
                    for e in elems {
                        self.scan_val(e, false, bag);
                    }
                    if let Some(c) = cmp {
                        self.scan_val(c, false, bag);
                    }
                }
                _ => {}
            }
        }
    }

    fn scan_user_fn(&mut self, uf: &UserFn, bag: &mut EdgeBag) {
        if let Some(ref e) = uf.env {
            let eid = self.intern_env(e);
            bag.envs.push(eid);
        }
        for cl in &uf.clauses {
            for p in &cl.params {
                self.scan_val(p, true, bag);
            }
            if let Some(ref v) = cl.variadic {
                self.scan_val(v, true, bag);
            }
            if let Some(ref g) = cl.guard {
                self.scan_val(g, true, bag);
            }
            for b in &cl.body {
                self.scan_val(b, true, bag);
            }
        }
    }

    fn scan_bytecode(&mut self, bc: &BytecodeFn, bag: &mut EdgeBag) {
        for ch in &bc.arities {
            for c in &ch.consts {
                self.scan_val(c, false, bag);
            }
            for op in &ch.code {
                match *op {
                    Op::CallUserFn(fid, _, _, _) | Op::MakeClosure(_, fid, _, _, _) => {
                        bag.fns.push(fid as usize);
                    }
                    Op::LoadVar(_, ns_id, sym_id) => {
                        bag.vars.push((AtomId(ns_id), AtomId(sym_id)));
                    }
                    Op::CallBuiltin(sym_id, _, _, _) => {
                        bag.syms.push(AtomId(sym_id));
                    }
                    Op::CallPrim(fast_id, _, _, _) => {
                        if let Some(aid) = crate::macro_eval::fast_op_atom(fast_id) {
                            bag.prims.push(aid);
                            bag.syms.push(aid);
                        }
                    }
                    _ => {}
                }
            }
        }
    }

    fn extract(mut self, world: &SharedWorld) -> Value {
        let mut fns_vec = Vec::with_capacity(world.user_fns.len());
        for (fid, uf) in world.user_fns.iter().enumerate() {
            let mut bag = EdgeBag::default();
            if let Some(Some(bc)) = world.bc_fns.get(fid) {
                self.scan_bytecode(bc, &mut bag);
            } else {
                self.scan_user_fn(uf, &mut bag);
            }
            let mut m = Value::empty_map()
                .map_assoc(Value::keyword("def-ns"), Value::string(&uf.def_ns))
                .map_assoc(Value::keyword("edges"), bag.into_value());
            if let Some(nm) = uf.name {
                m = m.map_assoc(Value::keyword("name"), Value::string(&atom_name(nm)));
            }
            fns_vec.push(m);
        }

        let kw_rt_root = Value::keyword("ec.image/runtime-root");
        let kw_tx_fn = Value::keyword("datom/tx-fn");
        let mut ns_vars_map = Value::empty_map();
        for (ns, vars) in &world.ns_vars {
            let mut vm = Value::empty_map();
            for (&sym, val) in vars {
                let mut bag = EdgeBag::default();
                self.scan_val(val, false, &mut bag);
                let mut entry = Value::empty_map().map_assoc(Value::keyword("edges"), bag.into_value());
                if let Some(HeapPayload::Closure { func_id, .. }) = val.payload_ref() {
                    entry = entry.map_assoc(Value::keyword("fn-id"), Value::int(*func_id as i64));
                }
                if let Some((aid, _)) = val.as_prim() {
                    entry = entry.map_assoc(Value::keyword("prim"), Value::string(&atom_name(aid)));
                }
                let sym_name = atom_name(sym);
                let qsym = intern_atom(&format!("{ns}/{sym_name}"));
                let vmeta = world
                    .repl_var_meta
                    .get(&(ns.clone(), sym))
                    .or_else(|| world.var_meta.get(&qsym));
                if let Some(m) = vmeta {
                    let is_rt = m.map_get(&kw_rt_root).is_truthy();
                    let is_tx = m.map_get(&kw_tx_fn).is_truthy();
                    if is_rt || is_tx {
                        let mut meta_out = Value::empty_map();
                        if is_rt {
                            meta_out = meta_out.map_assoc(kw_rt_root.clone(), Value::bool(true));
                        }
                        if is_tx {
                            meta_out = meta_out.map_assoc(kw_tx_fn.clone(), Value::bool(true));
                        }
                        entry = entry.map_assoc(Value::keyword("meta"), meta_out);
                    }
                }
                vm = vm.map_assoc(Value::string(&sym_name), entry);
            }
            ns_vars_map = ns_vars_map.map_assoc(Value::string(ns), vm);
        }

        let mut globals_map = Value::empty_map();
        for (&sym, val) in &world.globals {
            let mut bag = EdgeBag::default();
            self.scan_val(val, false, &mut bag);
            globals_map = globals_map.map_assoc(Value::string(&atom_name(sym)), bag.into_value());
        }

        let mut aliases_map = Value::empty_map();
        for (ns, amap) in &world.ns_aliases {
            let mut inner = Value::empty_map();
            for (al, target) in amap {
                inner = inner.map_assoc(Value::string(al), Value::string(target));
            }
            aliases_map = aliases_map.map_assoc(Value::string(ns), inner);
        }

        let mut refers_map = Value::empty_map();
        for (ns, rmap) in &world.ns_refers {
            let mut inner = Value::empty_map();
            for (&sym, target) in rmap {
                inner = inner.map_assoc(Value::string(&atom_name(sym)), Value::string(target));
            }
            refers_map = refers_map.map_assoc(Value::string(ns), inner);
        }

        let mut protos_map = Value::empty_map();
        for (&sym, pmap) in &world.protocols {
            let mut bag = EdgeBag::default();
            for mf in pmap.values() {
                self.scan_val(mf, false, &mut bag);
            }
            protos_map = protos_map.map_assoc(Value::string(&atom_name(sym)), bag.into_value());
        }

        let mut pm_map = Value::empty_map();
        for (pname, syms) in &world.protocol_methods {
            let sv = Value::vec(syms.iter().map(|&a| Value::string(&atom_name(a))).collect());
            pm_map = pm_map.map_assoc(Value::string(pname), sv);
        }

        // Fixpoint over discovered cells, env frames, and boxed closures
        let mut cell_vals: Vec<Value> = Vec::new();
        let mut env_vals: Vec<Value> = Vec::new();
        let mut boxed_vals: Vec<Value> = Vec::new();
        while cell_vals.len() < self.cells.len()
            || env_vals.len() < self.envs.len()
            || boxed_vals.len() < self.boxed.len()
        {
            while cell_vals.len() < self.cells.len() {
                let idx = cell_vals.len();
                let cell = self.cells[idx].clone();
                let mut bag = EdgeBag::default();
                if !self.ephemeral_cells.contains(&cell.raw_bits()) {
                    if let Ok(inner) = atom_deref(&cell) {
                        self.scan_val(&inner, false, &mut bag);
                    }
                }
                cell_vals.push(bag.into_value());
            }
            while env_vals.len() < self.envs.len() {
                let idx = env_vals.len();
                let env = self.envs[idx].clone();
                let mut bag = EdgeBag::default();
                if let Some(ref p) = env.parent {
                    let pid = self.intern_env(p);
                    bag.envs.push(pid);
                }
                for (_, v) in &env.slots {
                    self.scan_val(v, false, &mut bag);
                }
                env_vals.push(bag.into_value());
            }
            while boxed_vals.len() < self.boxed.len() {
                let idx = boxed_vals.len();
                let bf = self.boxed[idx].clone();
                let mut bag = EdgeBag::default();
                self.scan_user_fn(&bf, &mut bag);
                let entry = Value::empty_map()
                    .map_assoc(Value::keyword("def-ns"), Value::string(&bf.def_ns))
                    .map_assoc(Value::keyword("edges"), bag.into_value());
                boxed_vals.push(entry);
            }
        }

        Value::empty_map()
            .map_assoc(Value::keyword("fns"), Value::vec(fns_vec))
            .map_assoc(Value::keyword("ns-vars"), ns_vars_map)
            .map_assoc(Value::keyword("globals"), globals_map)
            .map_assoc(Value::keyword("ns-aliases"), aliases_map)
            .map_assoc(Value::keyword("ns-refers"), refers_map)
            .map_assoc(Value::keyword("protocols"), protos_map)
            .map_assoc(Value::keyword("protocol-methods"), pm_map)
            .map_assoc(Value::keyword("cells"), Value::vec(cell_vals))
            .map_assoc(Value::keyword("envs"), Value::vec(env_vals))
            .map_assoc(Value::keyword("boxed"), Value::vec(boxed_vals))
    }
}

fn value_string_set(v: &Value) -> HashSet<String> {
    v.set_elems()
        .into_iter()
        .filter_map(|x| x.as_str_owned())
        .collect()
}

fn value_atom_set(v: &Value) -> HashSet<AtomId> {
    v.set_elems()
        .into_iter()
        .filter_map(|x| x.as_str_owned().map(|s| intern_atom(&s)))
        .collect()
}

pub(crate) fn extract_world_graph(world: &SharedWorld) -> Value {
    GraphExtractor::new().extract(world)
}

fn shake_world_in_enchant(rt: &mut EvalRuntime, roots: &[String]) -> Result<ShakenKeep, String> {
    const SHAKE_EC: &str = include_str!("../src/image/shake.ec");
    let graph = {
        let w = rt.world.read().unwrap();
        extract_world_graph(&w)
    };

    if rt.resolve_symbol(intern_atom("compiler.image.shake/shake")).is_none() {
        let fns_before = rt.world.read().unwrap().user_fns.len();
        let saved_ns = rt.current_ns.clone();
        let saved_ns_id = rt.current_ns_id;
        rt.eval_source(SHAKE_EC.as_bytes())?;
        rt.current_ns = saved_ns;
        rt.current_ns_id = saved_ns_id;

        let shake_fns: Vec<(usize, Arc<UserFn>)> = {
            let w = rt.world.read().unwrap();
            (fns_before..w.user_fns.len())
                .map(|i| (i, w.user_fns[i].clone()))
                .collect()
        };
        let mut compiled: Vec<(usize, Option<Arc<BytecodeFn>>)> = Vec::with_capacity(shake_fns.len());
        for (fid, uf) in shake_fns {
            compiled.push((fid, compile_user_fn(rt, &uf).map(Arc::new)));
        }
        {
            let mut w = rt.world.write().unwrap();
            let n_fns = w.user_fns.len();
            if w.bc_fns.len() < n_fns {
                w.bc_fns.resize(n_fns, None);
            }
            for (fid, bc) in compiled {
                w.bc_fns[fid] = bc;
            }
        }
        rt.world_ver.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
    }

    let shake_fn = rt
        .resolve_symbol(intern_atom("compiler.image.shake/shake"))
        .ok_or_else(|| "ecimg: missing compiler.image.shake/shake".to_string())?;
    let roots_val = Value::vec(roots.iter().map(|s| Value::string(s)).collect());
    let out = rt.apply_value(&shake_fn, &[graph, roots_val])?;

    let mut kept_fns: Vec<usize> = out
        .map_get(&Value::keyword("fns"))
        .set_elems()
        .into_iter()
        .filter_map(|v| v.as_int().and_then(|n| usize::try_from(n).ok()))
        .collect();
    kept_fns.sort_unstable();

    let mut kept_ns_vars = HashMap::new();
    for (k, v) in out.map_get(&Value::keyword("ns-vars")).map_entries() {
        if let Some(ns) = k.as_str_owned() {
            kept_ns_vars.insert(ns, value_atom_set(&v));
        }
    }
    let mut kept_ns_aliases = HashMap::new();
    for (k, v) in out.map_get(&Value::keyword("ns-aliases")).map_entries() {
        if let Some(ns) = k.as_str_owned() {
            kept_ns_aliases.insert(ns, value_string_set(&v));
        }
    }
    let mut kept_ns_refers = HashMap::new();
    for (k, v) in out.map_get(&Value::keyword("ns-refers")).map_entries() {
        if let Some(ns) = k.as_str_owned() {
            kept_ns_refers.insert(ns, value_atom_set(&v));
        }
    }

    Ok(ShakenKeep {
        kept_fns,
        kept_globals: value_atom_set(&out.map_get(&Value::keyword("globals"))),
        kept_ns_vars,
        kept_ns_aliases,
        kept_ns_refers,
        kept_protocols: value_atom_set(&out.map_get(&Value::keyword("protocols"))),
    })
}

// ============================================================================
// Compact Binary Writer (Dense AtomId + Dense FuncId Remapping!)
// ============================================================================

struct Writer {
    buf: Vec<u8>,
    // Dense atom compaction: old AtomId -> new compact index
    old_to_new_atom: HashMap<u32, u32>,
    new_atoms: Vec<String>,
    // Dense func_id compaction: old func_id -> new compact index
    old_to_new_fn: HashMap<usize, u32>,
    // Deduplicated graph tables
    atom_cells: Vec<Value>,
    atom_cell_ids: HashMap<u64, u32>,
    ephemeral_atom_cells: HashSet<u64>,
    env_frames: Vec<Arc<EnvFrame>>,
    env_frame_ids: HashMap<usize, u32>,
    boxed_fns: Vec<Arc<UserFn>>,
    boxed_fn_ids: HashMap<usize, u32>,
    all_old_atoms: Vec<String>,
    all_old_shapes: Vec<Vec<AtomId>>,
    old_to_new_shape: HashMap<u32, u32>,
    new_shapes: Vec<Vec<u32>>,
}

impl Writer {
    fn new(all_old_atoms: Vec<String>, all_old_shapes: Vec<Vec<AtomId>>) -> Self {
        Self {
            buf: Vec::with_capacity(64 * 1024),
            old_to_new_atom: HashMap::with_capacity(256),
            new_atoms: Vec::with_capacity(256),
            old_to_new_fn: HashMap::with_capacity(64),
            atom_cells: Vec::new(),
            atom_cell_ids: HashMap::new(),
            ephemeral_atom_cells: HashSet::new(),
            env_frames: Vec::new(),
            env_frame_ids: HashMap::new(),
            boxed_fns: Vec::new(),
            boxed_fn_ids: HashMap::new(),
            all_old_atoms,
            all_old_shapes,
            old_to_new_shape: HashMap::with_capacity(32),
            new_shapes: Vec::with_capacity(32),
        }
    }

    fn remap_shape(&mut self, old: ShapeId) -> u32 {
        if let Some(&nsid) = self.old_to_new_shape.get(&old.0) {
            return nsid;
        }
        let old_keys = self
            .all_old_shapes
            .get(old.0 as usize)
            .cloned()
            .unwrap_or_default();
        let remapped_keys: Vec<u32> = old_keys.into_iter().map(|k| self.remap_atom(k)).collect();
        let nsid = self.new_shapes.len() as u32;
        self.old_to_new_shape.insert(old.0, nsid);
        self.new_shapes.push(remapped_keys);
        nsid
    }

    fn remap_atom(&mut self, old: AtomId) -> u32 {
        if let Some(&nid) = self.old_to_new_atom.get(&old.0) {
            return nid;
        }
        let nid = self.new_atoms.len() as u32;
        let name = self
            .all_old_atoms
            .get(old.0 as usize)
            .cloned()
            .unwrap_or_else(|| atom_name(old));
        self.old_to_new_atom.insert(old.0, nid);
        self.new_atoms.push(name);
        nid
    }

    fn remap_fn(&self, old_fid: u32) -> Result<u32, String> {
        self.old_to_new_fn
            .get(&(old_fid as usize))
            .copied()
            .ok_or_else(|| format!("ecimg: reference to pruned func_id {}", old_fid))
    }

    #[inline]
    fn u8(&mut self, v: u8) {
        self.buf.push(v);
    }

    #[inline]
    fn varu32(&mut self, mut v: u32) {
        while v >= 0x80 {
            self.buf.push(((v as u8) & 0x7F) | 0x80);
            v >>= 7;
        }
        self.buf.push(v as u8);
    }

    #[inline]
    fn vari64(&mut self, v: i64) {
        let mut z = ((v << 1) ^ (v >> 63)) as u64;
        while z >= 0x80 {
            self.buf.push(((z as u8) & 0x7F) | 0x80);
            z >>= 7;
        }
        self.buf.push(z as u8);
    }

    #[inline]
    fn varu16(&mut self, v: u16) {
        self.varu32(v as u32);
    }

    #[inline]
    fn vari32(&mut self, v: i32) {
        self.vari64(v as i64);
    }

    #[inline]
    fn u64_le(&mut self, v: u64) {
        self.buf.extend_from_slice(&v.to_le_bytes());
    }

    #[inline]
    fn f64_le(&mut self, v: f64) {
        self.buf.extend_from_slice(&v.to_le_bytes());
    }

    #[inline]
    fn bytes(&mut self, b: &[u8]) {
        self.varu32(b.len() as u32);
        self.buf.extend_from_slice(b);
    }

    #[inline]
    fn str(&mut self, s: &str) {
        self.bytes(s.as_bytes());
    }

    fn intern_atom_cell(&mut self, cell: &Value) -> u32 {
        let bare = cell.unwrap_meta();
        let key = bare.raw_bits();
        if let Some(&id) = self.atom_cell_ids.get(&key) {
            return id;
        }
        let id = self.atom_cells.len() as u32;
        self.atom_cell_ids.insert(key, id);
        self.atom_cells.push(bare.clone());
        id
    }

    fn intern_env(&mut self, env: &Arc<EnvFrame>) -> u32 {
        let key = Arc::as_ptr(env) as usize;
        if let Some(&id) = self.env_frame_ids.get(&key) {
            return id;
        }
        if let Some(ref p) = env.parent {
            let _ = self.intern_env(p);
        }
        let id = self.env_frames.len() as u32;
        self.env_frame_ids.insert(key, id);
        self.env_frames.push(env.clone());
        id
    }

    fn intern_boxed_fn(&mut self, uf: &Arc<UserFn>) -> u32 {
        let key = Arc::as_ptr(uf) as usize;
        if let Some(&id) = self.boxed_fn_ids.get(&key) {
            return id;
        }
        if let Some(ref e) = uf.env {
            let _ = self.intern_env(e);
        }
        let id = self.boxed_fns.len() as u32;
        self.boxed_fn_ids.insert(key, id);
        self.boxed_fns.push(uf.clone());
        id
    }

    fn collect_val(&mut self, v: &Value) {
        if let Some(h) = v.as_heap() {
            if let HeapPayload::WithMeta(inner, meta) = &h.payload {
                if inner.is_atom_ref()
                    && meta
                        .map_get(&Value::keyword("ec.image/ephemeral"))
                        .is_truthy()
                {
                    self.ephemeral_atom_cells
                        .insert(inner.unwrap_meta().raw_bits());
                }
                self.collect_val(inner);
                self.collect_val(meta);
                return;
            }
        }
        if let Some(a) = v.as_atom() {
            self.remap_atom(a);
            return;
        }
        if let Some(sym) = v.as_symbol() {
            self.remap_atom(sym);
            return;
        }
        if let Some((prim_atom, _)) = v.as_prim() {
            self.remap_atom(prim_atom);
            return;
        }
        if v.is_atom_ref() {
            let key = v.unwrap_meta().raw_bits();
            let before = self.atom_cells.len();
            let _ = self.intern_atom_cell(v);
            if self.atom_cells.len() > before && !self.ephemeral_atom_cells.contains(&key) {
                if let Ok(inner) = atom_deref(v) {
                    self.collect_val(&inner);
                }
            }
            return;
        }
        if let Some(h) = v.as_heap() {
            match &h.payload {
                HeapPayload::Vec(xs) => {
                    for x in xs {
                        self.collect_val(x);
                    }
                }
                HeapPayload::Tuple(xs) => {
                    for x in xs.iter() {
                        self.collect_val(x);
                    }
                }
                HeapPayload::Cons(hd, tl) => {
                    self.collect_val(hd);
                    let mut cur = tl.clone();
                    while let Some(h2) = cur.as_heap() {
                        if let HeapPayload::Cons(h_item, t_next) = &h2.payload {
                            self.collect_val(h_item);
                            cur = t_next.clone();
                        } else {
                            self.collect_val(&cur);
                            break;
                        }
                    }
                }
                HeapPayload::Set(_) => {
                    for k in v.set_elems() {
                        self.collect_val(&k);
                    }
                }
                HeapPayload::ChampMap(_) => {
                    for (k, val) in v.map_entries() {
                        self.collect_val(&k);
                        self.collect_val(&val);
                    }
                }
                HeapPayload::ShapeMap { shape, values } => {
                    self.remap_shape(*shape);
                    for x in values.iter() {
                        self.collect_val(x);
                    }
                }
                HeapPayload::Closure { captures, .. } => {
                    for x in captures.iter() {
                        self.collect_val(x);
                    }
                }
                HeapPayload::BoxedClosure(arc) => {
                    if let Ok(uf) = arc.clone().downcast::<UserFn>() {
                        let before = self.boxed_fns.len();
                        let _ = self.intern_boxed_fn(&uf);
                        if self.boxed_fns.len() > before {
                            self.collect_user_fn(&uf, false);
                        }
                    }
                }

                HeapPayload::LazySeq(cell) => {
                    let tv = match &*cell.lock().unwrap() {
                        LazyState::Thunk(x) | LazyState::Realized(x) => x.clone(),
                        LazyState::Realizing => Value::nil(),
                    };
                    self.collect_val(&tv);
                }
                HeapPayload::WithMeta(inner, meta) => {
                    if inner.is_atom_ref()
                        && meta
                            .map_get(&Value::keyword("ec.image/ephemeral"))
                            .is_truthy()
                    {
                        self.ephemeral_atom_cells.insert(inner.raw_bits());
                    }
                    self.collect_val(inner);
                    self.collect_val(meta);
                }
                HeapPayload::SortedMap { entries, cmp } => {
                    for (k, v) in entries {
                        self.collect_val(k);
                        self.collect_val(v);
                    }
                    if let Some(c) = cmp {
                        self.collect_val(c);
                    }
                }
                HeapPayload::SortedSet { elems, cmp } => {
                    for e in elems {
                        self.collect_val(e);
                    }
                    if let Some(c) = cmp {
                        self.collect_val(c);
                    }
                }
                _ => {}
            }
        }
    }

    fn collect_env(&mut self, env: &Arc<EnvFrame>) {
        let key = Arc::as_ptr(env) as usize;
        let existed = self.env_frame_ids.contains_key(&key);
        let _ = self.intern_env(env);
        if !existed {
            if let Some(ref p) = env.parent {
                self.collect_env(p);
            }
            for (aid, v) in &env.slots {
                self.remap_atom(*aid);
                self.collect_val(v);
            }
        }
    }

    fn collect_user_fn(&mut self, uf: &UserFn, strip_ast: bool) {
        if let Some(a) = uf.name {
            self.remap_atom(a);
        }
        self.remap_atom(uf.def_ns_id);
        if strip_ast {
            return;
        }
        if let Some(ref e) = uf.env {
            self.collect_env(e);
        }
        for cl in &uf.clauses {
            for p in &cl.params {
                self.collect_val(p);
            }
            if let Some(ref var) = cl.variadic {
                self.collect_val(var);
            }
            if let Some(ref g) = cl.guard {
                self.collect_val(g);
            }
            for b in &cl.body {
                self.collect_val(b);
            }
        }
    }

    fn collect_bytecode(&mut self, bc: &BytecodeFn) {
        for ch in &bc.arities {
            for c in &ch.consts {
                self.collect_val(c);
            }
            for op in &ch.code {
                match *op {
                    Op::LoadVar(_, ns_id, sym_id) => {
                        self.remap_atom(AtomId(ns_id));
                        self.remap_atom(AtomId(sym_id));
                    }
                    Op::MakeShapeMap(_, sid, _, _) => {
                        self.remap_shape(ShapeId(sid));
                    }
                    Op::GetKw(_, _, aid) | Op::GetKwDefault(_, _, aid, _)
                    | Op::CallBuiltin(aid, _, _, _) => {
                        self.remap_atom(AtomId(aid));
                    }
                    Op::CallPrim(fast_id, _, _, _) => {
                        if let Some(aid) = crate::macro_eval::fast_op_atom(fast_id) {
                            self.remap_atom(aid);
                        }
                    }
                    _ => {}
                }
            }
        }
    }

    fn write_val(&mut self, v: &Value) -> Result<(), String> {
        if let Some(h) = v.as_heap() {
            if let HeapPayload::WithMeta(inner, meta) = &h.payload {
                self.u8(TAG_WITH_META);
                self.write_val(inner)?;
                self.write_val(meta)?;
                return Ok(());
            }
        }
        if v.is_nil() {
            self.u8(TAG_NIL);
            return Ok(());
        }
        if let Some(b) = v.as_bool() {
            self.u8(if b { TAG_TRUE } else { TAG_FALSE });
            return Ok(());
        }
        if v.is_empty_list() {
            self.u8(TAG_EMPTY_LIST);
            return Ok(());
        }
        if let Some(i) = v.as_int() {
            self.u8(TAG_INT);
            self.vari64(i);
            return Ok(());
        }
        if let Some(f) = v.as_float() {
            self.u8(TAG_FLOAT);
            self.f64_le(f);
            return Ok(());
        }
        if let Some(a) = v.as_atom() {
            let na = self.remap_atom(a);
            self.u8(TAG_KEYWORD);
            self.varu32(na);
            return Ok(());
        }
        if let Some(sym) = v.as_symbol() {
            let ns = self.remap_atom(sym);
            self.u8(TAG_SYMBOL);
            self.varu32(ns);
            return Ok(());
        }
        if let Some((prim_atom, _)) = v.as_prim() {
            let np = self.remap_atom(prim_atom);
            self.u8(TAG_PRIM);
            self.varu32(np);
            return Ok(());
        }
        if let Some(s) = v.as_str_owned() {
            self.u8(TAG_STR);
            self.str(&s);
            return Ok(());
        }
        if v.is_atom_ref() {
            let key = v.raw_bits();
            let id = *self
                .atom_cell_ids
                .get(&key)
                .ok_or("ecimg: uncollected AtomCell")?;
            self.u8(TAG_ATOM_CELL);
            self.varu32(id);
            return Ok(());
        }
        if let Some(h) = v.as_heap() {
            match &h.payload {
                HeapPayload::Bytes { buf, start, len } => {
                    self.u8(TAG_BYTES);
                    self.bytes(&buf[*start as usize..(*start + *len) as usize]);
                }
                HeapPayload::Vec(xs) => {
                    self.u8(TAG_VEC);
                    self.varu32(xs.len() as u32);
                    for x in xs {
                        self.write_val(x)?;
                    }
                }
                HeapPayload::Cons(hd, tl) => {
                    let mut items = vec![hd.clone()];
                    let mut cur = tl.clone();
                    while let Some(h2) = cur.as_heap() {
                        if let HeapPayload::Cons(h_item, t_next) = &h2.payload {
                            items.push(h_item.clone());
                            cur = t_next.clone();
                        } else {
                            break;
                        }
                    }
                    self.u8(TAG_LIST);
                    self.varu32(items.len() as u32);
                    for it in &items {
                        self.write_val(it)?;
                    }
                }
                HeapPayload::Tuple(xs) => {
                    self.u8(TAG_TUPLE);
                    self.varu32(xs.len() as u32);
                    for x in xs.iter() {
                        self.write_val(x)?;
                    }
                }
                HeapPayload::Set(_) => {
                    let elems = v.set_elems();
                    self.u8(TAG_SET);
                    self.varu32(elems.len() as u32);
                    for k in &elems {
                        self.write_val(k)?;
                    }
                }
                HeapPayload::ChampMap(_) => {
                    let entries = v.map_entries();
                    self.u8(TAG_MAP);
                    self.varu32(entries.len() as u32);
                    for (k, val) in &entries {
                        self.write_val(k)?;
                        self.write_val(val)?;
                    }
                }
                HeapPayload::ShapeMap { shape, values } => {
                    let nsid = self.remap_shape(*shape);
                    self.u8(TAG_SHAPEMAP);
                    self.varu32(nsid);
                    self.varu32(values.len() as u32);
                    for x in values.iter() {
                        self.write_val(x)?;
                    }
                }
                HeapPayload::Closure {
                    func_id,
                    arity,
                    captures,
                } => {
                    let new_fid = self.remap_fn(*func_id)?;
                    self.u8(TAG_CLOSURE);
                    self.varu32(new_fid);
                    self.u8(*arity);
                    self.varu32(captures.len() as u32);
                    for x in captures.iter() {
                        self.write_val(x)?;
                    }
                }
                HeapPayload::BoxedClosure(arc) => {
                    let uf = arc
                        .clone()
                        .downcast::<UserFn>()
                        .map_err(|_| "ecimg: unsupported BoxedClosure".to_string())?;
                    let key = Arc::as_ptr(&uf) as usize;
                    let id = *self
                        .boxed_fn_ids
                        .get(&key)
                        .ok_or("ecimg: uncollected BoxedClosure")?;
                    self.u8(TAG_BOXED_CLOSURE);
                    self.varu32(id);
                }

                HeapPayload::BigInt(b) => {
                    self.u8(TAG_BIGINT);
                    self.str(&b.to_string());
                }
                HeapPayload::Ratio(r) => {
                    self.u8(TAG_RATIO);
                    self.str(&r.to_string());
                }
                HeapPayload::Decimal(d) => {
                    self.u8(TAG_DECIMAL);
                    self.str(&d.to_string());
                }
                HeapPayload::Pid(p) => {
                    self.u8(TAG_PID);
                    self.u64_le(*p);
                }
                HeapPayload::Ref(r) => {
                    self.u8(TAG_REF);
                    self.u64_le(*r);
                }
                HeapPayload::LazySeq(cell) => {
                    let (tag, inner) = match &*cell.lock().unwrap() {
                        LazyState::Thunk(x) => (TAG_LAZY_THUNK, x.clone()),
                        LazyState::Realized(x) => (TAG_LAZY_REALIZED, x.clone()),
                        LazyState::Realizing => (TAG_LAZY_REALIZED, Value::nil()),
                    };
                    self.u8(tag);
                    self.write_val(&inner)?;
                }
                HeapPayload::Regex(pat) => {
                    self.u8(TAG_REGEX);
                    self.str(pat);
                }
                HeapPayload::WithMeta(inner, meta) => {
                    self.u8(TAG_WITH_META);
                    self.write_val(inner)?;
                    self.write_val(meta)?;
                }
                HeapPayload::SortedMap { entries, cmp } => {
                    self.u8(TAG_SORTED_MAP);
                    self.varu32(entries.len() as u32);
                    for (k, v) in entries {
                        self.write_val(k)?;
                        self.write_val(v)?;
                    }
                    self.write_val(cmp.as_ref().unwrap_or(&Value::nil()))?;
                }
                HeapPayload::SortedSet { elems, cmp } => {
                    self.u8(TAG_SORTED_SET);
                    self.varu32(elems.len() as u32);
                    for e in elems {
                        self.write_val(e)?;
                    }
                    self.write_val(cmp.as_ref().unwrap_or(&Value::nil()))?;
                }
                HeapPayload::Resource(_) => {
                    return Err("ecimg: unsupported native resource (cannot serialize open OS handle; wrap rehydratable handles in ec.system/ephemeral-atom)".to_string());
                }
                _ => return Err(format!("ecimg: unsupported heap payload {}", v)),
            }
            return Ok(());
        }
        Err(format!("ecimg: unsupported value {}", v))
    }

    fn write_user_fn(&mut self, uf: &UserFn, strip_ast: bool) -> Result<(), String> {
        match uf.name {
            Some(a) => {
                let na = self.remap_atom(a);
                self.varu32(na + 1);
            }
            None => self.varu32(0),
        }
        let dns = self.remap_atom(uf.def_ns_id);
        self.varu32(dns);
        self.str(&uf.def_ns);
        self.u8(if uf.is_macro { 1 } else { 0 });
        if strip_ast {
            self.varu32(0); // env
            self.varu32(0); // 0 clauses (body lives in BytecodeChunk!)
            return Ok(());
        }
        match uf.env {
            Some(ref e) => {
                let id = *self
                    .env_frame_ids
                    .get(&(Arc::as_ptr(e) as usize))
                    .ok_or("ecimg: uncollected EnvFrame")?;
                self.varu32(id + 1);
            }
            None => self.varu32(0),
        }
        self.varu32(uf.clauses.len() as u32);
        for cl in &uf.clauses {
            self.varu32(cl.params.len() as u32);
            for p in &cl.params {
                self.write_val(p)?;
            }
            match cl.variadic {
                Some(ref v) => {
                    self.u8(1);
                    self.write_val(v)?;
                }
                None => self.u8(0),
            }
            match cl.guard {
                Some(ref g) => {
                    self.u8(1);
                    self.write_val(g)?;
                }
                None => self.u8(0),
            }
            self.varu32(cl.body.len() as u32);
            for b in &cl.body {
                self.write_val(b)?;
            }
        }
        Ok(())
    }

    fn write_bytecode(&mut self, bc: &BytecodeFn) -> Result<(), String> {
        self.u8(bc.arities.len() as u8);
        for ch in &bc.arities {
            self.u8(ch.arity);
            self.u8(if ch.is_variadic { 1 } else { 0 });
            self.varu16(ch.num_regs);
            self.varu32(ch.consts.len() as u32);
            for c in &ch.consts {
                self.write_val(c)?;
            }
            self.varu32(ch.code.len() as u32);
            for op in &ch.code {
            match *op {
                Op::LoadConst(a, b) => { self.u8(0); self.varu16(a); self.varu16(b); }
                Op::Move(a, b) => { self.u8(1); self.varu16(a); self.varu16(b); }
                Op::DerefConst(a, b) => { self.u8(2); self.varu16(a); self.varu16(b); }
                Op::Deref(a, b) => { self.u8(3); self.varu16(a); self.varu16(b); }
                Op::LoadVar(a, ns, sym) => {
                    let nns = self.remap_atom(AtomId(ns));
                    let nsym = self.remap_atom(AtomId(sym));
                    self.u8(4); self.varu16(a); self.varu32(nns); self.varu32(nsym);
                }
                Op::Jump(off) => { self.u8(5); self.vari32(off); }
                Op::JumpIfFalse(r, off) => { self.u8(6); self.varu16(r); self.vari32(off); }
                Op::JumpIfTrue(r, off) => { self.u8(7); self.varu16(r); self.vari32(off); }
                Op::Not(a, b) => { self.u8(8); self.varu16(a); self.varu16(b); }
                Op::IsNil(a, b) => { self.u8(9); self.varu16(a); self.varu16(b); }
                Op::IsSome(a, b) => { self.u8(10); self.varu16(a); self.varu16(b); }
                Op::IsEmpty(a, b) => { self.u8(11); self.varu16(a); self.varu16(b); }
                Op::IsPos(a, b) => { self.u8(12); self.varu16(a); self.varu16(b); }
                Op::ToBool(a, b) => { self.u8(13); self.varu16(a); self.varu16(b); }
                Op::Seq(a, b) => { self.u8(14); self.varu16(a); self.varu16(b); }
                Op::NotEmpty(a, b) => { self.u8(15); self.varu16(a); self.varu16(b); }
                Op::Add(a, b, c) => { self.u8(16); self.varu16(a); self.varu16(b); self.varu16(c); }
                Op::Sub(a, b, c) => { self.u8(17); self.varu16(a); self.varu16(b); self.varu16(c); }
                Op::Mul(a, b, c) => { self.u8(18); self.varu16(a); self.varu16(b); self.varu16(c); }
                Op::Lt(a, b, c) => { self.u8(19); self.varu16(a); self.varu16(b); self.varu16(c); }
                Op::Le(a, b, c) => { self.u8(20); self.varu16(a); self.varu16(b); self.varu16(c); }
                Op::Gt(a, b, c) => { self.u8(21); self.varu16(a); self.varu16(b); self.varu16(c); }
                Op::Ge(a, b, c) => { self.u8(22); self.varu16(a); self.varu16(b); self.varu16(c); }
                Op::Eq(a, b, c) => { self.u8(23); self.varu16(a); self.varu16(b); self.varu16(c); }
                Op::Neq(a, b, c) => { self.u8(24); self.varu16(a); self.varu16(b); self.varu16(c); }
                Op::Max(a, b, c) => { self.u8(25); self.varu16(a); self.varu16(b); self.varu16(c); }
                Op::Min(a, b, c) => { self.u8(26); self.varu16(a); self.varu16(b); self.varu16(c); }
                Op::MakeVec(a, b, n) => { self.u8(27); self.varu16(a); self.varu16(b); self.u8(n); }
                Op::MakeMap(a, b, n) => { self.u8(28); self.varu16(a); self.varu16(b); self.u8(n); }
                Op::MapGet(a, b, c) => { self.u8(29); self.varu16(a); self.varu16(b); self.varu16(c); }
                Op::MapGetDefault(a, b, c, d) => { self.u8(30); self.varu16(a); self.varu16(b); self.varu16(c); self.varu16(d); }
                Op::Assoc(a, b, c, d) => { self.u8(31); self.varu16(a); self.varu16(b); self.varu16(c); self.varu16(d); }
                Op::Conj(a, b, c) => { self.u8(32); self.varu16(a); self.varu16(b); self.varu16(c); }
                Op::Nth(a, b, c) => { self.u8(33); self.varu16(a); self.varu16(b); self.varu16(c); }
                Op::Count(a, b) => { self.u8(34); self.varu16(a); self.varu16(b); }
                Op::First(a, b) => { self.u8(35); self.varu16(a); self.varu16(b); }
                Op::Second(a, b) => { self.u8(36); self.varu16(a); self.varu16(b); }
                Op::ToVec(a, b) => { self.u8(37); self.varu16(a); self.varu16(b); }
                Op::Str(a, b, n) => { self.u8(38); self.varu16(a); self.varu16(b); self.u8(n); }
                Op::StrLen(a, b) => { self.u8(39); self.varu16(a); self.varu16(b); }
                Op::StrDowncase(a, b) => { self.u8(40); self.varu16(a); self.varu16(b); }
                Op::StrUpcase(a, b) => { self.u8(41); self.varu16(a); self.varu16(b); }
                Op::StrStartsWith(a, b, c) => { self.u8(42); self.varu16(a); self.varu16(b); self.varu16(c); }
                Op::StrSplit(a, b, c) => { self.u8(43); self.varu16(a); self.varu16(b); self.varu16(c); }
                Op::StrSlice2(a, b, c) => { self.u8(44); self.varu16(a); self.varu16(b); self.varu16(c); }
                Op::StrSlice3(a, b, c, d) => { self.u8(45); self.varu16(a); self.varu16(b); self.varu16(c); self.varu16(d); }
                Op::Name(a, b) => { self.u8(46); self.varu16(a); self.varu16(b); }
                Op::CallUserFn(fid, dst, base, argc) => {
                    let nfid = self.remap_fn(fid)?;
                    self.u8(47); self.varu32(nfid); self.varu16(dst); self.varu16(base); self.u8(argc);
                }
                Op::CallDynamic(f, dst, base, argc) => {
                    self.u8(48); self.varu16(f); self.varu16(dst); self.varu16(base); self.u8(argc);
                }
                Op::Return(r) => { self.u8(49); self.varu16(r); }
                Op::IsKeyword(a, b) => { self.u8(50); self.varu16(a); self.varu16(b); }
                Op::ResetAtom(a, b, c) => { self.u8(51); self.varu16(a); self.varu16(b); self.varu16(c); }
                Op::MakeShapeMap(dst, sid, base, len) => {
                    let nsid = self.remap_shape(ShapeId(sid));
                    self.u8(52); self.varu16(dst); self.varu32(nsid); self.varu16(base); self.u8(len);
                }
                Op::GetKw(dst, mr, aid) => {
                    let na = self.remap_atom(AtomId(aid));
                    self.u8(53); self.varu16(dst); self.varu16(mr); self.varu32(na);
                }
                Op::GetKwDefault(dst, mr, aid, dr) => {
                    let na = self.remap_atom(AtomId(aid));
                    self.u8(54); self.varu16(dst); self.varu16(mr); self.varu32(na); self.varu16(dr);
                }
                Op::Keyword(a, b) => { self.u8(55); self.varu16(a); self.varu16(b); }
                Op::IsString(a, b) => { self.u8(56); self.varu16(a); self.varu16(b); }
                Op::IsSymbol(a, b) => { self.u8(57); self.varu16(a); self.varu16(b); }
                Op::IsVec(a, b) => { self.u8(58); self.varu16(a); self.varu16(b); }
                Op::IsMap(a, b) => { self.u8(59); self.varu16(a); self.varu16(b); }
                Op::IsInt(a, b) => { self.u8(60); self.varu16(a); self.varu16(b); }
                Op::AssocMove(a, b, c, d) => { self.u8(61); self.varu16(a); self.varu16(b); self.varu16(c); self.varu16(d); }
                Op::ConjMove(a, b, c) => { self.u8(62); self.varu16(a); self.varu16(b); self.varu16(c); }
                Op::Contains(a, b, c) => { self.u8(63); self.varu16(a); self.varu16(b); self.varu16(c); }
                Op::Reduced(a, b) => { self.u8(64); self.varu16(a); self.varu16(b); }
                Op::MoveConsume(a, b) => { self.u8(65); self.varu16(a); self.varu16(b); }
                Op::Identical(a, b, c) => { self.u8(66); self.varu16(a); self.varu16(b); self.varu16(c); }
                Op::Dissoc(a, b, c) => { self.u8(67); self.varu16(a); self.varu16(b); self.varu16(c); }
                Op::DissocMove(a, b, c) => { self.u8(68); self.varu16(a); self.varu16(b); self.varu16(c); }
                Op::Subvec(a, b, c) => { self.u8(69); self.varu16(a); self.varu16(b); self.varu16(c); }
                Op::SubvecEnd(a, b, c, d) => { self.u8(70); self.varu16(a); self.varu16(b); self.varu16(c); self.varu16(d); }
                Op::StrIndexOf(a, b, c) => { self.u8(71); self.varu16(a); self.varu16(b); self.varu16(c); }
                Op::MakeClosure(dst, fid, syms_ci, base, n) => {
                    let nfid = self.remap_fn(fid)?;
                    self.u8(72); self.varu16(dst); self.varu32(nfid); self.varu16(syms_ci); self.varu16(base); self.u8(n);
                }
                Op::IsReduced(a, b) => { self.u8(73); self.varu16(a); self.varu16(b); }
                Op::UnwrapReduced(a, b) => { self.u8(74); self.varu16(a); self.varu16(b); }
                Op::Inc(a, b) => { self.u8(75); self.varu16(a); self.varu16(b); }
                Op::Dec(a, b) => { self.u8(76); self.varu16(a); self.varu16(b); }
                Op::CallBuiltin(sym_id, dst, base, argc) => {
                    let ns = self.remap_atom(AtomId(sym_id));
                    self.u8(77); self.varu32(ns); self.varu16(dst); self.varu16(base); self.u8(argc);
                }
                Op::MakeVecWithCap(a, b) => { self.u8(78); self.varu16(a); self.varu16(b); }
                Op::BitAnd(a, b, c) => { self.u8(79); self.varu16(a); self.varu16(b); self.varu16(c); }
                Op::BitOr(a, b, c) => { self.u8(80); self.varu16(a); self.varu16(b); self.varu16(c); }
                Op::BitXor(a, b, c) => { self.u8(81); self.varu16(a); self.varu16(b); self.varu16(c); }
                Op::BitShl(a, b, c) => { self.u8(82); self.varu16(a); self.varu16(b); self.varu16(c); }
                Op::BitShr(a, b, c) => { self.u8(83); self.varu16(a); self.varu16(b); self.varu16(c); }
                Op::Quot(a, b, c) => { self.u8(84); self.varu16(a); self.varu16(b); self.varu16(c); }
                Op::Rem(a, b, c) => { self.u8(85); self.varu16(a); self.varu16(b); self.varu16(c); }
                Op::BufNew(a, b) => { self.u8(86); self.varu16(a); self.varu16(b); }
                Op::BufPush(a, b, c) => { self.u8(87); self.varu16(a); self.varu16(b); self.varu16(c); }
                Op::BufPushU8(a, b, c) => { self.u8(88); self.varu16(a); self.varu16(b); self.varu16(c); }
                Op::BufFreeze(a, b) => { self.u8(89); self.varu16(a); self.varu16(b); }
                Op::CallPrim(fast_id, dst, base, argc) => {
                    let aid = crate::macro_eval::fast_op_atom(fast_id)
                        .ok_or_else(|| format!("ecimg: unknown fast_op_id {}", fast_id))?;
                    let ns = self.remap_atom(aid);
                    self.u8(90); self.varu32(ns); self.varu16(dst); self.varu16(base); self.u8(argc);
                }
                Op::Throw(src) => { self.u8(91); self.varu16(src); }
                Op::TryPush(off, ex_reg) => { self.u8(92); self.vari32(off); self.varu16(ex_reg); }
                Op::TryPop => { self.u8(93); }
            }
            }
        }
        Ok(())
    }
}

/// Pre-expand all non-macro `UserFn` clause bodies in their defining namespace.
/// This guarantees two critical invariants for `--shake`:
///   1. Tree-walked fallback functions never reference compile-time macros after macros are stripped.
///   2. The reachability shaker sees the exact post-expansion call graph (no hidden macro-emitted calls).
pub fn macroexpand_world_user_fns(rt: &mut EvalRuntime) {
    let fns_snapshot: Vec<Arc<UserFn>> = rt.world.read().unwrap().user_fns.clone();
    let saved_ns = rt.current_ns.clone();
    let saved_ns_id = rt.current_ns_id;
    let mut updated: Vec<Arc<UserFn>> = Vec::with_capacity(fns_snapshot.len());
    for uf in &fns_snapshot {
        if uf.is_macro || uf.clauses.is_empty() {
            updated.push(uf.clone());
            continue;
        }
        rt.current_ns = uf.def_ns.clone();
        rt.current_ns_id = uf.def_ns_id;
        let mut new_clauses = Vec::with_capacity(uf.clauses.len());
        let mut all_ok = true;
        for cl in &uf.clauses {
            let mut new_body = Vec::with_capacity(cl.body.len());
            for form in &cl.body {
                match rt.macroexpand_all(form) {
                    Ok(ef) => new_body.push(ef),
                    Err(_) => {
                        all_ok = false;
                        break;
                    }
                }
            }
            if !all_ok {
                break;
            }
            let new_guard = match cl.guard {
                Some(ref g) => match rt.macroexpand_all(g) {
                    Ok(eg) => Some(eg),
                    Err(_) => {
                        all_ok = false;
                        break;
                    }
                },
                None => None,
            };
            new_clauses.push(FnClause {
                params: cl.params.clone(),
                variadic: cl.variadic.clone(),
                guard: new_guard,
                body: new_body,
            });
        }
        if all_ok {
            updated.push(Arc::new(UserFn {
                name: uf.name,
                def_ns: uf.def_ns.clone(),
                def_ns_id: uf.def_ns_id,
                clauses: new_clauses,
                env: uf.env.clone(),
                is_macro: uf.is_macro,
            }));
        } else {
            updated.push(uf.clone());
        }
    }
    rt.current_ns = saved_ns;
    rt.current_ns_id = saved_ns_id;
    {
        let mut w = rt.world.write().unwrap();
        for (i, uf) in updated.into_iter().enumerate() {
            w.user_fns[i] = uf;
        }
        w.bc_fns.clear();
    }
    rt.world_ver.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
}

/// Compile eligible `UserFn`s to Tier-0 register bytecode (`vm.rs`) in-place on `rt`.
pub fn compile_world_bytecode(rt: &mut EvalRuntime) -> usize {
    let fns_snapshot: Vec<Arc<UserFn>> = rt.world.read().unwrap().user_fns.clone();
    let mut compiled = 0usize;
    let mut bc_vec: Vec<Option<Arc<BytecodeFn>>> = vec![None; fns_snapshot.len()];
    for (fid, uf) in fns_snapshot.iter().enumerate() {
        if let Some(chunk) = compile_user_fn(rt, uf) {
            bc_vec[fid] = Some(Arc::new(chunk));
            compiled += 1;
        }
    }
    let mut w = rt.world.write().unwrap();
    w.bc_fns = bc_vec;
    drop(w);
    rt.world_ver.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
    compiled
}

/// Run pure-Enchant compile-time AST optimizer (`compat/optimize.ec`) over all
/// post-macroexpanded `UserFn` bodies (constant folding, dead-branch elimination,
/// `do` flattening). The optimizer namespace itself is cleanly shaken out afterward!
pub fn optimize_world_user_fns(rt: &mut EvalRuntime) {
    const OPTIMIZE_EC: &str = include_str!("../src/optimize.ec");
    let saved_ns = rt.current_ns.clone();
    let saved_ns_id = rt.current_ns_id;
    let _ = rt.eval_source(OPTIMIZE_EC.as_bytes());
    rt.current_ns = saved_ns;
    rt.current_ns_id = saved_ns_id;

    let Some(opt_fn) = rt.resolve_symbol(intern_atom("compiler.optimize/optimize-form-in")) else {
        return;
    };
    let fns_snapshot: Vec<Arc<UserFn>> = rt.world.read().unwrap().user_fns.clone();
    let mut updated: Vec<Arc<UserFn>> = Vec::with_capacity(fns_snapshot.len());
    let mut scopes = HashMap::<String, Value>::new();
    for uf in &fns_snapshot {
        if uf.is_macro || uf.clauses.is_empty() || uf.def_ns == "compiler.optimize" {
            updated.push(uf.clone());
            continue;
        }
        // Cache the namespace boundary. The Enchant pass adds parameters,
        // captures and sequential let/loop bindings before folding a call.
        let scope = scopes.entry(uf.def_ns.clone()).or_insert_with(|| {
            let w = rt.world.read().unwrap();
            let vars = w.ns_vars.get(&uf.def_ns).into_iter().flat_map(|m| m.keys());
            let refers = w.ns_refers.get(&uf.def_ns).into_iter().flat_map(|m| m.keys());
            vars.chain(refers).fold(Value::empty_map(), |m, &id| {
                m.map_assoc(Value::sym_id(id), Value::bool(true))
            })
        });
        let mut captures = Vec::new();
        let mut env = uf.env.as_deref();
        while let Some(frame) = env {
            captures.extend(frame.slots.iter().map(|(id, _)| Value::sym_id(*id)));
            env = frame.parent.as_deref();
        }
        let mut new_clauses = Vec::with_capacity(uf.clauses.len());
        let mut all_ok = true;
        for cl in &uf.clauses {
            let mut new_body = Vec::with_capacity(cl.body.len());
            let patterns = Value::vec(cl.params.iter().chain(cl.variadic.iter())
                .chain(captures.iter()).cloned().collect());
            for form in &cl.body {
                match rt.apply_value(&opt_fn, &[form.clone(), scope.clone(), patterns.clone()]) {
                    Ok(of) => new_body.push(of),
                    Err(_) => {
                        all_ok = false;
                        break;
                    }
                }
            }
            if !all_ok {
                break;
            }
            new_clauses.push(FnClause {
                params: cl.params.clone(),
                variadic: cl.variadic.clone(),
                guard: cl.guard.clone(),
                body: new_body,
            });
        }
        if all_ok {
            updated.push(Arc::new(UserFn {
                name: uf.name,
                def_ns: uf.def_ns.clone(),
                def_ns_id: uf.def_ns_id,
                clauses: new_clauses,
                env: uf.env.clone(),
                is_macro: uf.is_macro,
            }));
        } else {
            updated.push(uf.clone());
        }
    }
    {
        let mut w = rt.world.write().unwrap();
        for (i, uf) in updated.into_iter().enumerate() {
            w.user_fns[i] = uf;
        }
        w.bc_fns.clear();
    }
    rt.world_ver.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
}

fn prune_persistent_term_prefixes(rt: &mut EvalRuntime, prefixes: &[String]) {
    if prefixes.is_empty() {
        return;
    }
    let pt_atom = rt.resolve_symbol(intern_atom("persistent_term/*store*"));
    let Some(val) = pt_atom else { return; };
    let Ok(cur) = atom_deref(&val) else { return; };
    let entries = cur.map_entries();
    let mut next = Value::empty_map();
    for (k, v) in entries {
        let ks = format!("{}", k);
        let pruned = prefixes.iter().any(|p| ks.starts_with(p) || ks.contains(p));
        if !pruned {
            next = next.map_assoc(k, v);
        }
    }
    let _ = atom_reset(&val, next);
}

pub fn save_ecimg(rt: &mut EvalRuntime) -> Result<Vec<u8>, String> {
    let opts = ImageOptions {
        shake: false,
        roots: Vec::new(),
        compile_bytecode: true,
        strip_bytecode_ast: false,
        keep_macros: true,
        optimize_ast: false,
        prune_pt_prefixes: Vec::new(),
    };
    let (bytes, _) = save_ecimg_with_options(rt, &opts)?;
    Ok(bytes)
}

pub fn save_ecimg_with_options(
    rt: &mut EvalRuntime,
    opts: &ImageOptions,
) -> Result<(Vec<u8>, ImageReport), String> {
    save_ecimg_inner(rt, opts, false)
}

/// Save a demand-paged `ECIMG004` world image. Functions and pre-compiled
/// bytecode chunks are indexed by a compact byte-length table so `load_ecimg`
/// skips decoding uncalled functions at startup and materializes each function
/// lazily on first call without perturbing `REDEF_EPOCH`.
pub fn save_ecimg_paged(
    rt: &mut EvalRuntime,
    opts: &ImageOptions,
) -> Result<(Vec<u8>, ImageReport), String> {
    save_ecimg_inner(rt, opts, true)
}

fn save_ecimg_inner(
    rt: &mut EvalRuntime,
    opts: &ImageOptions,
    paged: bool,
) -> Result<(Vec<u8>, ImageReport), String> {
    rt.materialize_all_paged_fns();
    if !opts.prune_pt_prefixes.is_empty() {
        prune_persistent_term_prefixes(rt, &opts.prune_pt_prefixes);
    }
    if opts.shake || opts.compile_bytecode {
        macroexpand_world_user_fns(rt);
    }
    if opts.optimize_ast && (opts.shake || opts.compile_bytecode) {
        optimize_world_user_fns(rt);
    }
    if opts.compile_bytecode {
        compile_world_bytecode(rt);
    }

    let total_fns_before = rt.world.read().unwrap().user_fns.len();
    let shaken_opt = if opts.shake && !opts.roots.is_empty() {
        Some(shake_world_in_enchant(rt, &opts.roots)?)
    } else {
        None
    };

    let w_guard = rt.world.read().unwrap();
    let all_old_atoms = snapshot_atoms();
    let total_atoms_before = all_old_atoms.len();

    // Step 1: Determine kept items (full world vs Enchant-shaken transitive closure)
    let (
        kept_fn_ids,
        kept_globals,
        kept_ns_vars,
        kept_ns_aliases,
        kept_ns_refers,
        kept_protocols,
        keep_macros,
    ) = if let Some(sh) = shaken_opt {
        (
            sh.kept_fns,
            sh.kept_globals,
            sh.kept_ns_vars,
            sh.kept_ns_aliases,
            sh.kept_ns_refers,
            sh.kept_protocols,
            opts.keep_macros,
        )
    } else {
        let fids: Vec<usize> = (0..w_guard.user_fns.len()).collect();
        let globals: HashSet<AtomId> = w_guard.globals.keys().copied().collect();
        let ns_vars: HashMap<String, HashSet<AtomId>> = w_guard
            .ns_vars
            .iter()
            .map(|(ns, m)| (ns.clone(), m.keys().copied().collect()))
            .collect();
        let ns_aliases: HashMap<String, HashSet<String>> = w_guard
            .ns_aliases
            .iter()
            .map(|(ns, m)| (ns.clone(), m.keys().cloned().collect()))
            .collect();
        let ns_refers: HashMap<String, HashSet<AtomId>> = w_guard
            .ns_refers
            .iter()
            .map(|(ns, m)| (ns.clone(), m.keys().copied().collect()))
            .collect();
        let protos: HashSet<AtomId> = w_guard.protocols.keys().copied().collect();
        (fids, globals, ns_vars, ns_aliases, ns_refers, protos, true)
    };

    // Build dense func_id remap
    let all_old_shapes = snapshot_shapes();
    let mut out = Writer::new(all_old_atoms, all_old_shapes);
    for (new_idx, &old_fid) in kept_fn_ids.iter().enumerate() {
        out.old_to_new_fn.insert(old_fid, new_idx as u32);
    }

    // Pass 1: collect all atoms, AtomCells, EnvFrames, BoxedClosures from surviving graph
    let mut bytecode_fns_count = 0usize;
    let mut stripped_ast_count = 0usize;
    let mut uncompiled_fns: Vec<String> = Vec::new();

    for &old_fid in &kept_fn_ids {
        let uf = &w_guard.user_fns[old_fid];
        let bc = w_guard.bc_fns.get(old_fid).and_then(|o| o.as_ref());
        let strip_ast = opts.strip_bytecode_ast && bc.is_some();
        if let Some(chunk) = bc {
            bytecode_fns_count += 1;
            out.collect_bytecode(chunk);
        } else {
            let nm = uf
                .name
                .map(atom_name)
                .unwrap_or_else(|| format!("anon#{}", old_fid));
            uncompiled_fns.push(format!("{}/{}", uf.def_ns, nm));
        }
        if strip_ast {
            stripped_ast_count += 1;
        }
        out.collect_user_fn(uf, strip_ast);
    }

    for &aid in &kept_globals {
        if let Some(v) = w_guard.globals.get(&aid) {
            out.remap_atom(aid);
            out.collect_val(v);
        }
    }
    for (ns, syms) in &kept_ns_vars {
        if let Some(vars) = w_guard.ns_vars.get(ns) {
            for &aid in syms {
                if let Some(v) = vars.get(&aid) {
                    out.remap_atom(aid);
                    out.collect_val(v);
                }
            }
        }
    }
    for (ns, syms) in &kept_ns_refers {
        if let Some(refers) = w_guard.ns_refers.get(ns) {
            for &aid in syms {
                if refers.contains_key(&aid) {
                    out.remap_atom(aid);
                }
            }
        }
    }
    if keep_macros {
        for &aid in w_guard.macros.keys() {
            out.remap_atom(aid);
        }
        for ms in w_guard.ns_macros.values() {
            for &aid in ms.keys() {
                out.remap_atom(aid);
            }
        }
    }
    for &aid in &kept_protocols {
        if let Some(pmap) = w_guard.protocols.get(&aid) {
            out.remap_atom(aid);
            for mf in pmap.values() {
                out.collect_val(mf);
            }
        }
    }

    // Fixpoint pass over newly discovered envs / cells / boxed_fns
    let mut scanned_envs = 0usize;
    let mut scanned_cells = 0usize;
    let mut scanned_boxed = 0usize;
    while scanned_envs < out.env_frames.len()
        || scanned_cells < out.atom_cells.len()
        || scanned_boxed < out.boxed_fns.len()
    {
        while scanned_envs < out.env_frames.len() {
            let e = out.env_frames[scanned_envs].clone();
            scanned_envs += 1;
            for (aid, v) in &e.slots {
                out.remap_atom(*aid);
                out.collect_val(v);
            }
        }
        while scanned_cells < out.atom_cells.len() {
            let c = out.atom_cells[scanned_cells].clone();
            scanned_cells += 1;
            if out.ephemeral_atom_cells.contains(&c.raw_bits()) {
                continue;
            }
            if let Ok(inner) = atom_deref(&c) {
                out.collect_val(&inner);
            }
        }
        while scanned_boxed < out.boxed_fns.len() {
            let bf = out.boxed_fns[scanned_boxed].clone();
            scanned_boxed += 1;
            out.collect_user_fn(&bf, false);
        }
    }

    // Snapshot protocol_methods filtered to kept protocols
    let mut kept_pm: Vec<(String, Vec<AtomId>)> = Vec::new();
    for (mname, syms) in &w_guard.protocol_methods {
        let filtered: Vec<AtomId> = syms
            .iter()
            .copied()
            .filter(|a| kept_protocols.contains(a))
            .collect();
        if !filtered.is_empty() {
            for a in &filtered {
                out.remap_atom(*a);
            }
            kept_pm.push((mname.clone(), filtered));
        }
    }

    // Step 2: Emit binary ECIMG003 (eager) or ECIMG004 (demand-paged)
    out.buf.extend_from_slice(if paged { MAGIC_PAGED } else { MAGIC });

    // 2a. Packed single-blob UTF-8 Atom table (zero String heap allocs on load!)
    let atoms_final = out.new_atoms.clone();
    out.varu32(atoms_final.len() as u32);
    let mut total_atom_bytes = 0usize;
    for a in &atoms_final {
        out.varu32(a.len() as u32);
        total_atom_bytes += a.len();
    }
    out.varu32(total_atom_bytes as u32);
    for a in &atoms_final {
        out.buf.extend_from_slice(a.as_bytes());
    }

    // 2b. Dense surviving Shape table (only shapes actually referenced!)
    let shapes_final = out.new_shapes.clone();
    out.varu32(shapes_final.len() as u32);
    for keys in &shapes_final {
        out.varu32(keys.len() as u32);
        for &nk in keys {
            out.varu32(nk);
        }
    }

    // 2c. Table sizes
    out.varu32(out.atom_cells.len() as u32);
    out.varu32(out.env_frames.len() as u32);
    out.varu32(out.boxed_fns.len() as u32);
    out.varu32(kept_fn_ids.len() as u32);

    // 2d. EnvFrames (topologically ordered)
    let env_list = out.env_frames.clone();
    for env in &env_list {
        match env.parent {
            Some(ref p) => {
                let pid = *out
                    .env_frame_ids
                    .get(&(Arc::as_ptr(p) as usize))
                    .ok_or("ecimg: missing parent env")?;
                out.varu32(pid + 1);
            }
            None => out.varu32(0),
        }
        out.varu32(env.slots.len() as u32);
        for (aid, val) in &env.slots {
            let na = out.remap_atom(*aid);
            out.varu32(na);
            out.write_val(val)?;
        }
    }

    // 2e. Boxed UserFns
    let boxed_list = out.boxed_fns.clone();
    for bf in &boxed_list {
        out.write_user_fn(bf, false)?;
    }

    // 2f. Surviving UserFns + Optional BytecodeChunks
    if paged {
        let mut fn_blobs: Vec<u8> = Vec::new();
        let mut fn_lens: Vec<u32> = Vec::with_capacity(kept_fn_ids.len());
        for &old_fid in &kept_fn_ids {
            let saved_buf = std::mem::take(&mut out.buf);
            let uf = &w_guard.user_fns[old_fid];
            let bc = w_guard.bc_fns.get(old_fid).and_then(|o| o.as_ref());
            let strip_ast = opts.strip_bytecode_ast && bc.is_some();
            out.write_user_fn(uf, strip_ast)?;
            match bc {
                Some(chunk) => {
                    out.u8(1);
                    out.write_bytecode(chunk)?;
                }
                None => out.u8(0),
            }
            let chunk_bytes = std::mem::replace(&mut out.buf, saved_buf);
            fn_lens.push(chunk_bytes.len() as u32);
            fn_blobs.extend_from_slice(&chunk_bytes);
        }
        for len in fn_lens {
            out.varu32(len);
        }
        out.buf.extend_from_slice(&fn_blobs);
    } else {
        for &old_fid in &kept_fn_ids {
            let uf = &w_guard.user_fns[old_fid];
            let bc = w_guard.bc_fns.get(old_fid).and_then(|o| o.as_ref());
            let strip_ast = opts.strip_bytecode_ast && bc.is_some();
            out.write_user_fn(uf, strip_ast)?;
            match bc {
                Some(chunk) => {
                    out.u8(1);
                    out.write_bytecode(chunk)?;
                }
                None => out.u8(0),
            }
        }
    }

    // 2g. AtomCell values (ephemeral cells serialize as nil while preserving cell identity)
    let cell_list = out.atom_cells.clone();
    for cell in &cell_list {
        let val = if out.ephemeral_atom_cells.contains(&cell.raw_bits()) {
            Value::nil()
        } else {
            atom_deref(cell).unwrap_or_else(|_| Value::nil())
        };
        out.write_val(&val)?;
    }

    // 2h. SharedWorld tables (shaken & remapped!)
    let mut g_items: Vec<(AtomId, Value)> = kept_globals
        .iter()
        .filter_map(|&aid| w_guard.globals.get(&aid).map(|v| (aid, v.clone())))
        .collect();
    g_items.sort_by_key(|(a, _)| a.0);
    out.varu32(g_items.len() as u32);
    for (aid, val) in &g_items {
        let na = out.remap_atom(*aid);
        out.varu32(na);
        out.write_val(val)?;
    }

    let mut ns_list: Vec<(&String, &HashSet<AtomId>)> = kept_ns_vars.iter().collect();
    ns_list.sort_by_key(|(ns, _)| *ns);
    out.varu32(ns_list.len() as u32);
    for (ns, syms) in ns_list {
        out.str(ns);
        let vars = w_guard.ns_vars.get(ns).unwrap();
        let mut items: Vec<(AtomId, Value)> = syms
            .iter()
            .filter_map(|&aid| vars.get(&aid).map(|v| (aid, v.clone())))
            .collect();
        items.sort_by_key(|(a, _)| a.0);
        out.varu32(items.len() as u32);
        for (aid, val) in &items {
            let na = out.remap_atom(*aid);
            out.varu32(na);
            out.write_val(val)?;
        }
    }

    out.varu32(kept_ns_aliases.len() as u32);
    for (ns, als) in &kept_ns_aliases {
        out.str(ns);
        let amap = w_guard.ns_aliases.get(ns).unwrap();
        let items: Vec<(&String, &String)> = als
            .iter()
            .filter_map(|al| amap.get(al).map(|t| (al, t)))
            .collect();
        out.varu32(items.len() as u32);
        for (al, target) in items {
            out.str(al);
            out.str(target);
        }
    }

    out.varu32(kept_ns_refers.len() as u32);
    for (ns, syms) in &kept_ns_refers {
        out.str(ns);
        let rmap = w_guard.ns_refers.get(ns).unwrap();
        let items: Vec<(AtomId, &String)> = syms
            .iter()
            .filter_map(|&aid| rmap.get(&aid).map(|t| (aid, t)))
            .collect();
        out.varu32(items.len() as u32);
        for (aid, target) in items {
            let na = out.remap_atom(aid);
            out.varu32(na);
            out.str(target);
        }
    }

    if keep_macros {
        let ms: Vec<(AtomId, u32)> = w_guard
            .macros
            .iter()
            .filter_map(|(&aid, &fid)| out.old_to_new_fn.get(&fid).map(|&nf| (aid, nf)))
            .collect();
        out.varu32(ms.len() as u32);
        for (aid, nf) in ms {
            let na = out.remap_atom(aid);
            out.varu32(na);
            out.varu32(nf);
        }
        out.varu32(w_guard.ns_macros.len() as u32);
        for (ns, nmap) in &w_guard.ns_macros {
            out.str(ns);
            let items: Vec<(AtomId, u32)> = nmap
                .iter()
                .filter_map(|(&aid, &fid)| out.old_to_new_fn.get(&fid).map(|&nf| (aid, nf)))
                .collect();
            out.varu32(items.len() as u32);
            for (aid, nf) in items {
                let na = out.remap_atom(aid);
                out.varu32(na);
                out.varu32(nf);
            }
        }
    } else {
        out.varu32(0);
        out.varu32(0);
    }

    // Multimethods are pure-Enchant closures+atoms in `ns_vars`; keep zero-length slot for ECIMG003 wire compat.
    out.varu32(0);

    out.varu32(kept_protocols.len() as u32);
    for &aid in &kept_protocols {
        let pmap = w_guard.protocols.get(&aid).unwrap();
        let na = out.remap_atom(aid);
        out.varu32(na);
        out.varu32(pmap.len() as u32);
        for (ttag, mf) in pmap {
            out.str(ttag);
            out.write_val(mf)?;
        }
    }

    out.varu32(kept_pm.len() as u32);
    for (mname, syms) in &kept_pm {
        out.str(mname);
        out.varu32(syms.len() as u32);
        for &aid in syms {
            let na = out.remap_atom(aid);
            out.varu32(na);
        }
    }

    let loaded: Vec<&String> = w_guard.loaded_ns.iter().collect();
    out.varu32(loaded.len() as u32);
    for ns in loaded {
        out.str(ns);
    }

    let report = ImageReport {
        bytes: out.buf.len(),
        total_fns_before,
        kept_fns: kept_fn_ids.len(),
        bytecode_fns: bytecode_fns_count,
        stripped_ast_fns: stripped_ast_count,
        total_atoms_before,
        kept_atoms: atoms_final.len(),
        kept_shapes: shapes_final.len(),
        atom_cells: out.atom_cells.len(),
        env_frames: out.env_frames.len(),
        boxed_fns: out.boxed_fns.len(),
        uncompiled_fns,
    };

    Ok((out.buf, report))
}

// ============================================================================
// Fast Linear-Pass Binary Deserializer (`ECIMG002`)
// ============================================================================

// Environments can hold boxed closures whose own environments occur later
// in the image. Record table offsets before resolving either side.
struct ImageEntry<T> {
    offset: Option<usize>,
    value: Option<Arc<T>>,
}

struct ImgReader<'a> {
    data: &'a [u8],
    pos: usize,
    atom_remap: Vec<AtomId>,
    shape_remap: Vec<ShapeId>,
    atom_cells: Vec<Value>,
    env_frames: Vec<ImageEntry<EnvFrame>>,
    boxed_fns: Vec<ImageEntry<UserFn>>,
    indexing: bool,
}

impl<'a> ImgReader<'a> {
    #[inline(always)]
    fn u8(&mut self) -> Result<u8, String> {
        if self.pos >= self.data.len() {
            return Err("ecimg: unexpected EOF".to_string());
        }
        let b = self.data[self.pos];
        self.pos += 1;
        Ok(b)
    }

    #[inline(always)]
    fn varu32(&mut self) -> Result<u32, String> {
        let mut res = 0u32;
        let mut shift = 0u32;
        loop {
            let b = self.u8()?;
            res |= ((b & 0x7F) as u32) << shift;
            if (b & 0x80) == 0 {
                return Ok(res);
            }
            shift += 7;
        }
    }

    #[inline(always)]
    fn varu16(&mut self) -> Result<u16, String> {
        Ok(self.varu32()? as u16)
    }

    #[inline(always)]
    fn vari64(&mut self) -> Result<i64, String> {
        let mut res = 0u64;
        let mut shift = 0u32;
        loop {
            let b = self.u8()?;
            res |= ((b & 0x7F) as u64) << shift;
            if (b & 0x80) == 0 {
                return Ok(((res >> 1) as i64) ^ (-((res & 1) as i64)));
            }
            shift += 7;
        }
    }

    #[inline(always)]
    fn vari32(&mut self) -> Result<i32, String> {
        Ok(self.vari64()? as i32)
    }

    #[inline(always)]
    fn u64_le(&mut self) -> Result<u64, String> {
        if self.pos + 8 > self.data.len() {
            return Err("ecimg: EOF reading u64".to_string());
        }
        let arr: [u8; 8] = self.data[self.pos..self.pos + 8].try_into().unwrap();
        self.pos += 8;
        Ok(u64::from_le_bytes(arr))
    }

    #[inline(always)]
    fn f64_le(&mut self) -> Result<f64, String> {
        Ok(f64::from_bits(self.u64_le()?))
    }

    #[inline(always)]
    fn bytes(&mut self) -> Result<&'a [u8], String> {
        let n = self.varu32()? as usize;
        if self.pos + n > self.data.len() {
            return Err("ecimg: EOF reading bytes".to_string());
        }
        let s = &self.data[self.pos..self.pos + n];
        self.pos += n;
        Ok(s)
    }

    #[inline(always)]
    fn str_slice(&mut self) -> Result<&'a str, String> {
        let b = self.bytes()?;
        std::str::from_utf8(b).map_err(|e| format!("ecimg: utf8: {}", e))
    }

    #[inline(always)]
    fn atom_id(&mut self) -> Result<AtomId, String> {
        let raw = self.varu32()? as usize;
        self.atom_remap
            .get(raw)
            .copied()
            .ok_or_else(|| format!("ecimg: bad atom id {}", raw))
    }

    fn read_val(&mut self) -> Result<Value, String> {
        let tag = self.u8()?;
        Ok(match tag {
            TAG_NIL => Value::nil(),
            TAG_FALSE => Value::bool(false),
            TAG_TRUE => Value::bool(true),
            TAG_EMPTY_LIST => Value::empty_list(),
            TAG_INT => Value::int(self.vari64()?),
            TAG_FLOAT => Value::float(self.f64_le()?),
            TAG_KEYWORD => Value::atom(self.atom_id()?),
            TAG_SYMBOL => Value::sym_id(self.atom_id()?),
            TAG_STR => Value::string(self.str_slice()?),
            TAG_BYTES => Value::bytes(self.bytes()?),
            TAG_VEC => {
                let n = self.varu32()? as usize;
                let mut v = Vec::with_capacity(n);
                for _ in 0..n {
                    v.push(self.read_val()?);
                }
                Value::vec(v)
            }
            TAG_LIST => {
                let n = self.varu32()? as usize;
                let mut items = Vec::with_capacity(n);
                for _ in 0..n {
                    items.push(self.read_val()?);
                }
                Value::list_from_slice(&items)
            }
            TAG_TUPLE => {
                let n = self.varu32()? as usize;
                let mut v = Vec::with_capacity(n);
                for _ in 0..n {
                    v.push(self.read_val()?);
                }
                Value::tuple(v)
            }
            TAG_SET => {
                let n = self.varu32()? as usize;
                let mut v = Vec::with_capacity(n);
                for _ in 0..n {
                    v.push(self.read_val()?);
                }
                Value::set(v)
            }
            TAG_MAP => {
                let n = self.varu32()? as usize;
                let mut m = Value::empty_map();
                for _ in 0..n {
                    let k = self.read_val()?;
                    let v = self.read_val()?;
                    m = m.map_assoc(k, v);
                }
                m
            }
            TAG_SHAPEMAP => {
                let sid_raw = self.varu32()? as usize;
                let sid = *self
                    .shape_remap
                    .get(sid_raw)
                    .ok_or_else(|| format!("ecimg: bad shape id {}", sid_raw))?;
                let n = self.varu32()? as usize;
                let mut vals = Vec::with_capacity(n);
                for _ in 0..n {
                    vals.push(self.read_val()?);
                }
                Value::shape_map(sid, vals)
            }
            TAG_CLOSURE => {
                let func_id = self.varu32()?;
                let arity = self.u8()?;
                let n = self.varu32()? as usize;
                let mut caps = Vec::with_capacity(n);
                for _ in 0..n {
                    caps.push(self.read_val()?);
                }
                Value::closure(func_id, arity, caps)
            }
            TAG_BOXED_CLOSURE => {
                let id = self.varu32()? as usize;
                if self.indexing { Value::nil() } else { Value::boxed_closure(self.boxed_fn(id)?) }
            }
            TAG_ATOM_CELL => {
                let id = self.varu32()? as usize;
                self.atom_cells
                    .get(id)
                    .ok_or_else(|| format!("ecimg: bad atom cell id {}", id))?
                    .clone()
            }
            TAG_BIGINT => {
                let s = self.str_slice()?;
                Value::bigint(BigInt::parse_decimal(s)?)
            }
            TAG_RATIO => {
                let s = self.str_slice()?;
                Value::ratio(Ratio::parse(s)?)
            }
            TAG_DECIMAL => {
                let s = self.str_slice()?;
                Value::decimal(Decimal::parse(s)?)
            }
            TAG_PID => Value::pid(self.u64_le()?),
            TAG_REF => Value::reference(self.u64_le()?),
            TAG_LAZY_THUNK => Value::lazy_seq(self.read_val()?),
            TAG_LAZY_REALIZED => Value::alloc_lazy_realized(self.read_val()?),
            TAG_REGEX => Value::regex(self.str_slice()?),
            TAG_WITH_META => {
                let inner = self.read_val()?;
                let meta = self.read_val()?;
                inner.with_raw_meta(meta)
            }
            TAG_SORTED_MAP => {
                let n = self.varu32()? as usize;
                let mut entries = Vec::with_capacity(n);
                for _ in 0..n {
                    let k = self.read_val()?;
                    let v = self.read_val()?;
                    entries.push((k, v));
                }
                let cmp_v = self.read_val()?;
                let cmp = if cmp_v.is_nil() { None } else { Some(cmp_v) };
                Value::sorted_map(entries, cmp)
            }
            TAG_SORTED_SET => {
                let n = self.varu32()? as usize;
                let mut elems = Vec::with_capacity(n);
                for _ in 0..n {
                    elems.push(self.read_val()?);
                }
                let cmp_v = self.read_val()?;
                let cmp = if cmp_v.is_nil() { None } else { Some(cmp_v) };
                Value::sorted_set(elems, cmp)
            }
            TAG_PRIM => {
                let aid = self.atom_id()?;
                Value::prim(aid, crate::macro_eval::fast_op_id(aid))
            }
            _ => return Err(format!("ecimg: unknown value tag {}", tag)),
        })
    }

    fn read_env(&mut self) -> Result<EnvFrame, String> {
        let parent_id = self.varu32()?;
        let parent = self.env_ref(parent_id)?;
        let n = self.varu32()? as usize;
        let mut slots = Vec::with_capacity(n);
        for _ in 0..n {
            slots.push((self.atom_id()?, self.read_val()?));
        }
        Ok(EnvFrame { slots, parent })
    }

    fn env_ref(&mut self, plus_one: u32) -> Result<Option<Arc<EnvFrame>>, String> {
        if plus_one == 0 || self.indexing { return Ok(None); }
        let id = (plus_one - 1) as usize;
        let entry = self.env_frames.get_mut(id).ok_or("ecimg: bad env ref")?;
        if let Some(value) = &entry.value { return Ok(Some(value.clone())); }
        let offset = entry.offset.take().ok_or("ecimg: cyclic env ref")?;
        let resume = std::mem::replace(&mut self.pos, offset);
        let env = Arc::new(self.read_env()?);
        self.pos = resume;
        self.env_frames[id].value = Some(env.clone());
        Ok(Some(env))
    }

    fn boxed_fn(&mut self, id: usize) -> Result<Arc<UserFn>, String> {
        let entry = self.boxed_fns.get_mut(id).ok_or("ecimg: bad boxed fn ref")?;
        if let Some(value) = &entry.value { return Ok(value.clone()); }
        let offset = entry.offset.take().ok_or("ecimg: cyclic boxed fn ref")?;
        let resume = std::mem::replace(&mut self.pos, offset);
        let value = Arc::new(self.read_user_fn()?);
        self.pos = resume;
        self.boxed_fns[id].value = Some(value.clone());
        Ok(value)
    }

    fn read_user_fn(&mut self) -> Result<UserFn, String> {
        let name_plus = self.varu32()?;
        let name = if name_plus == 0 {
            None
        } else {
            let raw = (name_plus - 1) as usize;
            Some(
                *self
                    .atom_remap
                    .get(raw)
                    .ok_or_else(|| format!("ecimg: bad fn name atom {}", raw))?,
            )
        };
        let def_ns_id = self.atom_id()?;
        let def_ns = self.str_slice()?.to_string();
        let is_macro = self.u8()? != 0;
        let env_plus = self.varu32()?;
        let env = self.env_ref(env_plus)?;
        let n_clauses = self.varu32()? as usize;
        let mut clauses = Vec::with_capacity(n_clauses);
        for _ in 0..n_clauses {
            let n_params = self.varu32()? as usize;
            let mut params = Vec::with_capacity(n_params);
            for _ in 0..n_params {
                params.push(self.read_val()?);
            }
            let variadic = if self.u8()? != 0 {
                Some(self.read_val()?)
            } else {
                None
            };
            let guard = if self.u8()? != 0 {
                Some(self.read_val()?)
            } else {
                None
            };
            let n_body = self.varu32()? as usize;
            let mut body = Vec::with_capacity(n_body);
            for _ in 0..n_body {
                body.push(self.read_val()?);
            }
            clauses.push(FnClause {
                params,
                variadic,
                guard,
                body,
            });
        }
        Ok(UserFn {
            name,
            def_ns,
            def_ns_id,
            clauses,
            env,
            is_macro,
        })
    }

    fn read_bytecode(&mut self) -> Result<BytecodeFn, String> {
        let n_arities = self.u8()? as usize;
        let mut arities = Vec::with_capacity(n_arities);
        for _ in 0..n_arities {
            let arity = self.u8()?;
            let is_variadic = self.u8()? != 0;
            let num_regs = self.varu16()?;
            let n_consts = self.varu32()? as usize;
            let mut consts = Vec::with_capacity(n_consts);
            for _ in 0..n_consts {
                consts.push(self.read_val()?);
            }
            let n_ops = self.varu32()? as usize;
            let mut code = Vec::with_capacity(n_ops);
            for _ in 0..n_ops {
            let tag = self.u8()?;
            let op = match tag {
                0 => Op::LoadConst(self.varu16()?, self.varu16()?),
                1 => Op::Move(self.varu16()?, self.varu16()?),
                2 => Op::DerefConst(self.varu16()?, self.varu16()?),
                3 => Op::Deref(self.varu16()?, self.varu16()?),
                4 => Op::LoadVar(self.varu16()?, self.atom_id()?.0, self.atom_id()?.0),
                5 => Op::Jump(self.vari32()?),
                6 => Op::JumpIfFalse(self.varu16()?, self.vari32()?),
                7 => Op::JumpIfTrue(self.varu16()?, self.vari32()?),
                8 => Op::Not(self.varu16()?, self.varu16()?),
                9 => Op::IsNil(self.varu16()?, self.varu16()?),
                10 => Op::IsSome(self.varu16()?, self.varu16()?),
                11 => Op::IsEmpty(self.varu16()?, self.varu16()?),
                12 => Op::IsPos(self.varu16()?, self.varu16()?),
                13 => Op::ToBool(self.varu16()?, self.varu16()?),
                14 => Op::Seq(self.varu16()?, self.varu16()?),
                15 => Op::NotEmpty(self.varu16()?, self.varu16()?),
                16 => Op::Add(self.varu16()?, self.varu16()?, self.varu16()?),
                17 => Op::Sub(self.varu16()?, self.varu16()?, self.varu16()?),
                18 => Op::Mul(self.varu16()?, self.varu16()?, self.varu16()?),
                19 => Op::Lt(self.varu16()?, self.varu16()?, self.varu16()?),
                20 => Op::Le(self.varu16()?, self.varu16()?, self.varu16()?),
                21 => Op::Gt(self.varu16()?, self.varu16()?, self.varu16()?),
                22 => Op::Ge(self.varu16()?, self.varu16()?, self.varu16()?),
                23 => Op::Eq(self.varu16()?, self.varu16()?, self.varu16()?),
                24 => Op::Neq(self.varu16()?, self.varu16()?, self.varu16()?),
                25 => Op::Max(self.varu16()?, self.varu16()?, self.varu16()?),
                26 => Op::Min(self.varu16()?, self.varu16()?, self.varu16()?),
                27 => Op::MakeVec(self.varu16()?, self.varu16()?, self.u8()?),
                28 => Op::MakeMap(self.varu16()?, self.varu16()?, self.u8()?),
                29 => Op::MapGet(self.varu16()?, self.varu16()?, self.varu16()?),
                30 => Op::MapGetDefault(self.varu16()?, self.varu16()?, self.varu16()?, self.varu16()?),
                31 => Op::Assoc(self.varu16()?, self.varu16()?, self.varu16()?, self.varu16()?),
                32 => Op::Conj(self.varu16()?, self.varu16()?, self.varu16()?),
                33 => Op::Nth(self.varu16()?, self.varu16()?, self.varu16()?),
                34 => Op::Count(self.varu16()?, self.varu16()?),
                35 => Op::First(self.varu16()?, self.varu16()?),
                36 => Op::Second(self.varu16()?, self.varu16()?),
                37 => Op::ToVec(self.varu16()?, self.varu16()?),
                38 => Op::Str(self.varu16()?, self.varu16()?, self.u8()?),
                39 => Op::StrLen(self.varu16()?, self.varu16()?),
                40 => Op::StrDowncase(self.varu16()?, self.varu16()?),
                41 => Op::StrUpcase(self.varu16()?, self.varu16()?),
                42 => Op::StrStartsWith(self.varu16()?, self.varu16()?, self.varu16()?),
                43 => Op::StrSplit(self.varu16()?, self.varu16()?, self.varu16()?),
                44 => Op::StrSlice2(self.varu16()?, self.varu16()?, self.varu16()?),
                45 => Op::StrSlice3(self.varu16()?, self.varu16()?, self.varu16()?, self.varu16()?),
                46 => Op::Name(self.varu16()?, self.varu16()?),
                47 => Op::CallUserFn(self.varu32()?, self.varu16()?, self.varu16()?, self.u8()?),
                48 => Op::CallDynamic(self.varu16()?, self.varu16()?, self.varu16()?, self.u8()?),
                49 => Op::Return(self.varu16()?),
                50 => Op::IsKeyword(self.varu16()?, self.varu16()?),
                51 => Op::ResetAtom(self.varu16()?, self.varu16()?, self.varu16()?),
                52 => {
                    let dst = self.varu16()?;
                    let raw_sid = self.varu32()? as usize;
                    let sid = *self
                        .shape_remap
                        .get(raw_sid)
                        .ok_or_else(|| format!("ecimg: bad shape id {}", raw_sid))?;
                    let base = self.varu16()?;
                    let len = self.u8()?;
                    Op::MakeShapeMap(dst, sid.0, base, len)
                }
                53 => Op::GetKw(self.varu16()?, self.varu16()?, self.atom_id()?.0),
                54 => Op::GetKwDefault(self.varu16()?, self.varu16()?, self.atom_id()?.0, self.varu16()?),
                55 => Op::Keyword(self.varu16()?, self.varu16()?),
                56 => Op::IsString(self.varu16()?, self.varu16()?),
                57 => Op::IsSymbol(self.varu16()?, self.varu16()?),
                58 => Op::IsVec(self.varu16()?, self.varu16()?),
                59 => Op::IsMap(self.varu16()?, self.varu16()?),
                60 => Op::IsInt(self.varu16()?, self.varu16()?),
                61 => Op::AssocMove(self.varu16()?, self.varu16()?, self.varu16()?, self.varu16()?),
                62 => Op::ConjMove(self.varu16()?, self.varu16()?, self.varu16()?),
                63 => Op::Contains(self.varu16()?, self.varu16()?, self.varu16()?),
                64 => Op::Reduced(self.varu16()?, self.varu16()?),
                65 => Op::MoveConsume(self.varu16()?, self.varu16()?),
                66 => Op::Identical(self.varu16()?, self.varu16()?, self.varu16()?),
                67 => Op::Dissoc(self.varu16()?, self.varu16()?, self.varu16()?),
                68 => Op::DissocMove(self.varu16()?, self.varu16()?, self.varu16()?),
                69 => Op::Subvec(self.varu16()?, self.varu16()?, self.varu16()?),
                70 => Op::SubvecEnd(self.varu16()?, self.varu16()?, self.varu16()?, self.varu16()?),
                71 => Op::StrIndexOf(self.varu16()?, self.varu16()?, self.varu16()?),
                72 => Op::MakeClosure(self.varu16()?, self.varu32()?, self.varu16()?, self.varu16()?, self.u8()?),
                73 => Op::IsReduced(self.varu16()?, self.varu16()?),
                74 => Op::UnwrapReduced(self.varu16()?, self.varu16()?),
                75 => Op::Inc(self.varu16()?, self.varu16()?),
                76 => Op::Dec(self.varu16()?, self.varu16()?),
                77 => Op::CallBuiltin(self.atom_id()?.0, self.varu16()?, self.varu16()?, self.u8()?),
                78 => Op::MakeVecWithCap(self.varu16()?, self.varu16()?),
                79 => Op::BitAnd(self.varu16()?, self.varu16()?, self.varu16()?),
                80 => Op::BitOr(self.varu16()?, self.varu16()?, self.varu16()?),
                81 => Op::BitXor(self.varu16()?, self.varu16()?, self.varu16()?),
                82 => Op::BitShl(self.varu16()?, self.varu16()?, self.varu16()?),
                83 => Op::BitShr(self.varu16()?, self.varu16()?, self.varu16()?),
                84 => Op::Quot(self.varu16()?, self.varu16()?, self.varu16()?),
                85 => Op::Rem(self.varu16()?, self.varu16()?, self.varu16()?),
                86 => Op::BufNew(self.varu16()?, self.varu16()?),
                87 => Op::BufPush(self.varu16()?, self.varu16()?, self.varu16()?),
                88 => Op::BufPushU8(self.varu16()?, self.varu16()?, self.varu16()?),
                89 => Op::BufFreeze(self.varu16()?, self.varu16()?),
                90 => {
                    let aid = self.atom_id()?;
                    let dst = self.varu16()?;
                    let base = self.varu16()?;
                    let argc = self.u8()?;
                    let fast_id = crate::macro_eval::fast_op_id(aid);
                    if fast_id != 0 {
                        Op::CallPrim(fast_id, dst, base, argc)
                    } else {
                        Op::CallBuiltin(aid.0, dst, base, argc)
                    }
                }
                91 => Op::Throw(self.varu16()?),
                92 => Op::TryPush(self.vari32()?, self.varu16()?),
                93 => Op::TryPop,
                _ => return Err(format!("ecimg: unknown bytecode op {}", tag)),
            };
            code.push(op);
            }
            let proof_flags = crate::ec_vm::compute_arity_proof_flags(&consts, &code);
            arities.push(ArityChunk {
                arity,
                is_variadic,
                num_regs,
                consts,
                code,
                jit_slot: Arc::new(crate::ec_vm::AutoTierSlot::new()),
                proof_flags,
            });
        }
        Ok(BytecodeFn { arities })
    }
}

pub fn load_ecimg(bytes: &[u8]) -> Result<EvalRuntime, String> {
    if bytes.len() < 8 {
        return Err("ecimg: truncated magic header".to_string());
    }
    let is_paged = match &bytes[0..8] {
        b if b == MAGIC => false,
        b if b == MAGIC_PAGED => true,
        _ => return Err("ecimg: invalid magic header (expected ECIMG003 or ECIMG004)".to_string()),
    };
    let mut r = ImgReader {
        data: bytes,
        pos: 8,
        atom_remap: Vec::new(),
        shape_remap: Vec::new(),
        atom_cells: Vec::new(),
        env_frames: Vec::new(),
        boxed_fns: Vec::new(),
        indexing: true,
    };

    // 1. Packed contiguous UTF-8 Atom table (zero String allocations!)
    let n_atoms = r.varu32()? as usize;
    let mut atom_lens = Vec::with_capacity(n_atoms);
    for _ in 0..n_atoms {
        atom_lens.push(r.varu32()? as usize);
    }
    let total_atom_bytes = r.varu32()? as usize;
    if r.pos + total_atom_bytes > r.data.len() {
        return Err("ecimg: truncated packed atom table".to_string());
    }
    let blob = std::str::from_utf8(&r.data[r.pos..r.pos + total_atom_bytes])
        .map_err(|e| format!("ecimg: invalid utf8 in packed atom table: {}", e))?;
    r.pos += total_atom_bytes;
    let mut atom_slices: Vec<&str> = Vec::with_capacity(n_atoms);
    let mut off = 0usize;
    for len in atom_lens {
        if off + len > blob.len() {
            return Err("ecimg: atom length out of bounds".to_string());
        }
        atom_slices.push(&blob[off..off + len]);
        off += len;
    }
    r.atom_remap = preload_atoms_remapped(&atom_slices);

    // 2. Shapes
    let n_shapes = r.varu32()? as usize;
    r.shape_remap.reserve(n_shapes);
    for _ in 0..n_shapes {
        let klen = r.varu32()? as usize;
        let mut keys = Vec::with_capacity(klen);
        for _ in 0..klen {
            keys.push(r.atom_id()?);
        }
        r.shape_remap.push(register_shape(&keys));
    }

    // 3. Pre-allocate AtomCells
    let n_cells = r.varu32()? as usize;
    let n_envs = r.varu32()? as usize;
    let n_boxed = r.varu32()? as usize;
    let n_user_fns = r.varu32()? as usize;

    r.atom_cells.reserve(n_cells);
    for _ in 0..n_cells {
        r.atom_cells.push(atom_alloc(Value::nil(), 0));
    }

    // When there are no boxed closures, env parents are already topologically
    // ordered and the original single-pass path is sufficient.
    r.indexing = n_boxed != 0;
    r.env_frames.reserve(n_envs);
    for _ in 0..n_envs {
        let pos = r.pos;
        let env = r.read_env()?;
        r.env_frames.push(ImageEntry { offset: Some(pos), value: if r.indexing { None } else { Some(Arc::new(env)) } });
    }
    r.boxed_fns.reserve(n_boxed);
    for _ in 0..n_boxed {
        let pos = r.pos;
        r.read_user_fn()?;
        r.boxed_fns.push(ImageEntry { offset: Some(pos), value: None });
    }
    r.indexing = false;

    // 6. Named UserFns + BytecodeChunks (eager for ECIMG003; O(N) span-indexed for ECIMG004)
    let mut user_fns = Vec::with_capacity(n_user_fns);
    let mut bc_fns = Vec::with_capacity(n_user_fns);
    let mut paged_fn_spans: Option<Vec<(usize, usize)>> = None;
    if is_paged {
        let mut lens = Vec::with_capacity(n_user_fns);
        for _ in 0..n_user_fns {
            lens.push(r.varu32()? as usize);
        }
        let mut spans = Vec::with_capacity(n_user_fns);
        let sentinel = paged_fn_sentinel();
        for len in lens {
            let off = r.pos;
            if off + len > r.data.len() {
                return Err("ecimg004: truncated paged function section".to_string());
            }
            spans.push((off, len));
            r.pos += len;
            user_fns.push(Arc::clone(&sentinel));
            bc_fns.push(None);
        }
        paged_fn_spans = Some(spans);
    } else {
        for _ in 0..n_user_fns {
            user_fns.push(Arc::new(r.read_user_fn()?));
            if r.u8()? != 0 {
                bc_fns.push(Some(Arc::new(r.read_bytecode()?)));
            } else {
                bc_fns.push(None);
            }
        }
    }

    // 7. Fill AtomCell values
    for i in 0..n_cells {
        let val = r.read_val()?;
        let _ = atom_reset(&r.atom_cells[i], val);
    }

    // 8. SharedWorld tables
    let n_globals = r.varu32()? as usize;
    let mut globals = HashMap::with_capacity(n_globals);
    for _ in 0..n_globals {
        let aid = r.atom_id()?;
        let val = r.read_val()?;
        globals.insert(aid, val);
    }

    let n_ns_vars = r.varu32()? as usize;
    let mut ns_vars = HashMap::with_capacity(n_ns_vars);
    for _ in 0..n_ns_vars {
        let ns = r.str_slice()?.to_string();
        let m = r.varu32()? as usize;
        let mut map = HashMap::with_capacity(m);
        for _ in 0..m {
            let aid = r.atom_id()?;
            let val = r.read_val()?;
            map.insert(aid, val);
        }
        ns_vars.insert(ns, map);
    }

    let n_aliases = r.varu32()? as usize;
    let mut ns_aliases = HashMap::with_capacity(n_aliases);
    for _ in 0..n_aliases {
        let ns = r.str_slice()?.to_string();
        let m = r.varu32()? as usize;
        let mut map = HashMap::with_capacity(m);
        for _ in 0..m {
            let al = r.str_slice()?.to_string();
            let target = r.str_slice()?.to_string();
            map.insert(al, target);
        }
        ns_aliases.insert(ns, map);
    }

    let n_refers = r.varu32()? as usize;
    let mut ns_refers = HashMap::with_capacity(n_refers);
    for _ in 0..n_refers {
        let ns = r.str_slice()?.to_string();
        let m = r.varu32()? as usize;
        let mut map = HashMap::with_capacity(m);
        for _ in 0..m {
            let aid = r.atom_id()?;
            let target = r.str_slice()?.to_string();
            map.insert(aid, target);
        }
        ns_refers.insert(ns, map);
    }

    let n_macros = r.varu32()? as usize;
    let mut macros = HashMap::with_capacity(n_macros);
    for _ in 0..n_macros {
        let aid = r.atom_id()?;
        let fid = r.varu32()? as usize;
        macros.insert(aid, fid);
    }

    let n_ns_macros = r.varu32()? as usize;
    let mut ns_macros = HashMap::with_capacity(n_ns_macros);
    for _ in 0..n_ns_macros {
        let ns = r.str_slice()?.to_string();
        let m = r.varu32()? as usize;
        let mut map = HashMap::with_capacity(m);
        for _ in 0..m {
            let aid = r.atom_id()?;
            let fid = r.varu32()? as usize;
            map.insert(aid, fid);
        }
        ns_macros.insert(ns, map);
    }

    let n_multi = r.varu32()? as usize;
    for _ in 0..n_multi {
        let _aid = r.atom_id()?;
        let _disp = r.read_val()?;
        let m = r.varu32()? as usize;
        for _ in 0..m {
            let _dv = r.read_val()?;
            let _mf = r.read_val()?;
        }
    }

    let n_protos = r.varu32()? as usize;
    let mut protocols = HashMap::with_capacity(n_protos);
    for _ in 0..n_protos {
        let aid = r.atom_id()?;
        let m = r.varu32()? as usize;
        let mut pmap = HashMap::with_capacity(m);
        for _ in 0..m {
            let ttag = r.str_slice()?.to_string();
            let mf = r.read_val()?;
            pmap.insert(ttag, mf);
        }
        protocols.insert(aid, pmap);
    }

    let n_pm = r.varu32()? as usize;
    let mut protocol_methods = HashMap::with_capacity(n_pm);
    for _ in 0..n_pm {
        let mname = r.str_slice()?.to_string();
        let m = r.varu32()? as usize;
        let mut syms = Vec::with_capacity(m);
        for _ in 0..m {
            syms.push(r.atom_id()?);
        }
        protocol_methods.insert(mname, syms);
    }

    let n_loaded = r.varu32()? as usize;
    let mut loaded_ns = HashSet::with_capacity(n_loaded);
    for _ in 0..n_loaded {
        loaded_ns.insert(r.str_slice()?.to_string());
    }

    let paged_image = if let Some(fn_spans) = paged_fn_spans {
        let mut resolved_envs = Vec::with_capacity(r.env_frames.len());
        for i in 0..r.env_frames.len() {
            resolved_envs.push(r.env_ref((i + 1) as u32)?);
        }
        let mut resolved_boxed = Vec::with_capacity(r.boxed_fns.len());
        for i in 0..r.boxed_fns.len() {
            resolved_boxed.push(Some(r.boxed_fn(i)?));
        }
        Some(Arc::new(PagedImageStore {
            data: Arc::from(bytes),
            atom_remap: r.atom_remap,
            shape_remap: r.shape_remap,
            atom_cells: r.atom_cells,
            env_frames: resolved_envs,
            boxed_fns: resolved_boxed,
            fn_spans,
        }))
    } else {
        None
    };

    let world = SharedWorld {
        globals,
        var_meta: HashMap::new(),
        ns_vars,
        ns_gens: HashMap::new(),
        ns_aliases,
        ns_refers,
        user_fns,
        bc_fns,
        macros,
        ns_macros,
        protocols,
        protocol_methods,
        loaded_ns,
        lazy_load_lock: Arc::new(std::sync::Mutex::new(())),
        paged_image,
        load_paths: vec![PathBuf::from(".")],
        ns_paths: HashMap::new(),
        loaded_sources: HashMap::new(),
        repl_var_meta: HashMap::new(),
        realm_id: 0,
        env_overlay: HashMap::new(),
        cwd: None,
        caps: None,
    };

    crate::host_ec::init_process_clock();
    let mut rt = EvalRuntime::from_shared(
        Arc::new(RwLock::new(world)),
        Arc::new(AtomicU64::new(1)),
        "user".to_string(),
        1,
        false,
    );
    if let Some(boot_fn) = rt.resolve_symbol(intern_atom("ec.system/boot!")) {
        rt.apply_value(&boot_fn, &[])?;
    }
    Ok(rt)
}

/// Promote all pure read-only constant values (maps, vectors, long strings, tuples)
/// in a `SharedWorld` into `TAG_IMMORTAL` so multi-core workers pay ZERO atomic RC
/// traffic when reading shared `.ecimg` constants.
pub fn promote_world_constants_immortal(world: &mut crate::macro_eval::SharedWorld) -> usize {
    let mut promoted = 0usize;
    let should_freeze = |v: &Value| -> bool {
        if !v.is_ptr() {
            return false;
        }
        matches!(
            v.as_heap().map(|h| &h.payload),
            Some(
                crate::value::HeapPayload::Str { .. }
                    | crate::value::HeapPayload::Bytes { .. }
                    | crate::value::HeapPayload::Vec(_)
                    | crate::value::HeapPayload::Tuple(_)
                    | crate::value::HeapPayload::ShapeMap { .. }
                    | crate::value::HeapPayload::ChampMap(_)
                    | crate::value::HeapPayload::Int64(_)
            )
        )
    };
    for v in world.globals.values_mut() {
        if should_freeze(v) {
            *v = v.promote_immortal();
            promoted += 1;
        }
    }
    for ns_map in world.ns_vars.values_mut() {
        for v in ns_map.values_mut() {
            if should_freeze(v) {
                *v = v.promote_immortal();
                promoted += 1;
            }
        }
    }
    promoted
}

#[cfg(test)]
mod shake_make_closure_tests {
    use super::*;

    #[test]
    fn optimize_keeps_eduction_map_syntax() {
        std::thread::Builder::new()
            .stack_size(32 * 1024 * 1024)
            .spawn(|| {
                let mut rt = EvalRuntime::new(false);
                rt.boot_standard_env(std::path::Path::new("")).unwrap();
                rt.eval_source(br#"
                  (ns tagged.demo)
                  (defn data []
                    (let [obj {:__type :eduction :xforms [] :coll [[1 2] [3 4]]}]
                      [(:__type obj) (:coll obj) (get obj 1)
                       (first obj) (second obj) (last obj)]))
                "#).unwrap();
                let expected = "[:eduction [[1 2] [3 4]] nil [:__type :eduction] [:xforms []] [:coll [[1 2] [3 4]]]]";
                assert_eq!(rt.eval_source(b"(tagged.demo/data)").unwrap().to_string(), expected);
                let opts = ImageOptions {
                    shake: true,
                    roots: vec!["tagged.demo/data".to_string()],
                    compile_bytecode: true,
                    strip_bytecode_ast: true,
                    keep_macros: false,
                    optimize_ast: true,
                    prune_pt_prefixes: Vec::new(),
                };
                let (bytes, _) = save_ecimg_with_options(&mut rt, &opts).unwrap();
                let mut restored = load_ecimg(&bytes).unwrap();
                assert_eq!(restored.eval_source(b"(tagged.demo/data)").unwrap().to_string(), expected);
            })
            .unwrap()
            .join()
            .unwrap();
    }

    #[test]
    fn native_calls_keep_their_binding_when_packaged() {
        std::thread::Builder::new()
            .stack_size(32 * 1024 * 1024)
            .spawn(|| {
                for (bytecode, optimize) in [(false, true), (true, false), (true, true)] {
                    let mut rt = EvalRuntime::new(false);
                    rt.boot_standard_env(std::path::Path::new("")).unwrap();
                    rt.eval_source(br#"
                        (ns calls)
                        (defn choose [x] [:global x])
                        (defn dispatch [choose] (choose 0))
                        (defn label [str] (str "abc"))
                        (defn calc [flag]
                          (let [inc (if flag (fn [n] (* 3 n)) 42)]
                            [(inc 4) (inc 8)]))
                        (defn check []
                          [(dispatch (fn [x] [:local x]))
                           (dispatch 7)
                           (dispatch (fn [x y] x))
                           (dispatch [19 20])
                           (dispatch {0 21})
                           (label (fn [s] (count s)))
                           (calc true) (calc false)
                           (let [str (fn [x] (count x))] (str "ab"))
                           (let [[str] [(fn [x] (count x))]] (str "xyz"))
                           (let [{:keys [str]} {:str (fn [x] (count x))}] (str "abcd"))
                           (let [str (fn [x] (count x))]
                             (mapv (fn [n] (str "z")) [1 2]))])
                        (ns override)
                        (defn str [x] [:custom x])
                        (defn run [] [(str "ok") (calls/check)])
                    "#).unwrap();
                    let expected = "[[:custom ok] [[:local 0] [:global 0] [:global 0] 19 21 3 [12 24] [5 9] 2 3 4 [1 1]]]";
                    let run = b"(override/run)";
                    assert_eq!(rt.eval_source(run).unwrap().to_string(), expected);
                    let opts = ImageOptions {
                        shake: true,
                        roots: vec!["override/run".into()],
                        compile_bytecode: bytecode,
                        strip_bytecode_ast: bytecode,
                        keep_macros: false,
                        optimize_ast: optimize,
                        prune_pt_prefixes: Vec::new(),
                    };
                    let (bytes, _) = save_ecimg_with_options(&mut rt, &opts).unwrap();
                    let mut loaded = load_ecimg(&bytes).unwrap();
                    assert_eq!(loaded.eval_source(run).unwrap().to_string(), expected,
                        "bytecode={bytecode}, optimizer={optimize}");
                }
            }).unwrap().join().unwrap();
    }

    #[test]
    fn shake_traces_and_remaps_make_closure() {
        let mut rt = EvalRuntime::new(false);
        let src = br#"
          (ns shake.demo)
          ;; Dead functions defined before our root so func_ids shift under --shake
          (defn dead-1 [a] (+ a 1))
          (defn dead-2 [a] (+ a 2))
          (defn dead-3 [a] (+ a 3))
          (defn apply-fn [f v] (f v))
          ;; Enclosing defn compiles to Tier-0 bytecode and emits Op::MakeClosure
          (defn add-offset [base x]
            (let [adder (fn [n] (+ base n))]
              (apply-fn adder x)))
        "#;
        rt.eval_source(src).expect("eval source");

        let opts = ImageOptions {
            shake: true,
            roots: vec!["shake.demo/add-offset".to_string()],
            compile_bytecode: true,
            strip_bytecode_ast: true,
            keep_macros: false,
            optimize_ast: false,
            prune_pt_prefixes: Vec::new(),
        };
        let (bytes, rep) = save_ecimg_with_options(&mut rt, &opts).expect("save shaken ecimg");
        assert!(
            rep.kept_fns < rep.total_fns_before,
            "expected shaking to prune dead fns ({} -> {})",
            rep.total_fns_before,
            rep.kept_fns
        );

        let mut rt2 = load_ecimg(&bytes).expect("load shaken ecimg");
        let res = rt2
            .eval_source(b"(shake.demo/add-offset 32 10)")
            .expect("eval shaken closure");
        assert_eq!(res.as_int(), Some(42));
    }

    #[test]
    fn image_restores_a_local_function_captured_by_another_function() {
        let mut rt = EvalRuntime::new(false);
        rt.eval_source(b"(ns capture.demo) (def run (let [n 40 f (fn [x] (+ n x))] (fn [x] (f x))))")
            .expect("create a boxed closure inside a captured environment");
        let opts = ImageOptions { compile_bytecode: false, strip_bytecode_ast: false,
            shake: false, optimize_ast: false, ..ImageOptions::default() };
        let (image, _) = save_ecimg_with_options(&mut rt, &opts).expect("save captured functions");
        let mut restored = load_ecimg(&image).expect("resolve forward function references");
        assert_eq!(restored.eval_source(b"(capture.demo/run 2)").unwrap().as_int(), Some(42));
    }

    #[test]
    fn optimize_ast_preserves_dynamic_let_and_str_after_macroexpand() {
        std::thread::Builder::new()
            .stack_size(32 * 1024 * 1024)
            .spawn(|| {
                let mut rt = EvalRuntime::new(false);
                rt.boot_standard_env(std::path::Path::new("")).expect("boot");
                rt.eval_source(br#"
                  (ns opt.demo)
                  (defn greet [x]
                    (let [who (or x "world")]
                      (str "hello, " who "!")))
                "#)
                .expect("eval");
                let opts = ImageOptions {
                    shake: true,
                    roots: vec!["opt.demo/greet".to_string()],
                    compile_bytecode: true,
                    strip_bytecode_ast: true,
                    keep_macros: false,
                    optimize_ast: true,
                    prune_pt_prefixes: Vec::new(),
                };
                let (bytes, _) = save_ecimg_with_options(&mut rt, &opts).expect("save");
                let mut rt2 = load_ecimg(&bytes).expect("load");
                let r1 = rt2.eval_source(b"(opt.demo/greet \"Enchant\")").expect("call1");
                let r2 = rt2.eval_source(b"(opt.demo/greet nil)").expect("call2");
                assert_eq!(format!("{}", r1), "hello, Enchant!");
                assert_eq!(format!("{}", r2), "hello, world!");
            })
            .expect("spawn")
            .join()
            .expect("join");
    }

    #[test]
    fn shaken_image_roundtrips_relocks_protocol_consts_and_runtime_tables() {
        std::thread::Builder::new()
            .stack_size(32 * 1024 * 1024)
            .spawn(|| {
                let mut rt = EvalRuntime::new(false);
                rt.boot_standard_env(std::path::Path::new("")).expect("boot");
                rt.eval_source(br#"
                  (ns ecimg.res-demo)
                  (ec.table/new :ecimg_custom_tbl)
                  (def top-lock (ec.system.process/lock))
                  (defprotocol PStore (-bump [s n]))
                  (extend-type :map PStore
                    (-bump [s n] (+ (:base s) n)))
                  (defn lock-cell-a [] (:cell top-lock))
                  (defn lock-cell-b [] (:cell top-lock))
                  (defn use-all [x]
                    (ec.system.process/with-lock top-lock
                      (fn []
                        (ec.table/put :ecimg_custom_tbl :k x)
                        (+ (-bump {:base 10} (ec.table/get :ecimg_custom_tbl :k 0))
                           (if (= :__ec_agents__ (ec.table/whereis :__ec_agents__)) 1 0)))))
                  ;; Exercise top-lock BEFORE image snapshot so its ephemeral atom already
                  ;; holds a live native ReLock during save_ecimg.
                  (use-all 1)
                "#)
                .expect("eval");
                let opts = ImageOptions {
                    shake: true,
                    roots: vec![
                        "ecimg.res-demo/use-all".to_string(),
                        "ecimg.res-demo/lock-cell-a".to_string(),
                        "ecimg.res-demo/lock-cell-b".to_string(),
                    ],
                    compile_bytecode: true,
                    strip_bytecode_ast: true,
                    keep_macros: false,
                    optimize_ast: true,
                    prune_pt_prefixes: Vec::new(),
                };
                let (bytes, _) = save_ecimg_with_options(&mut rt, &opts).expect("save shaken ecimg");

                // Simulate a brand-new OS process where runtime tables don't exist yet.
                let tbls = crate::host_ec::tables();
                tbls.drop_table(0, intern_atom("__ec_agents__"));
                tbls.drop_table(0, intern_atom("ecimg_custom_tbl"));

                let mut rt2 = load_ecimg(&bytes).expect("load shaken ecimg");
                let res = rt2
                    .eval_source(b"(ecimg.res-demo/use-all 31)")
                    .expect("run restored relock + protocol + tables");
                assert_eq!(res.as_int(), Some(42));

                // Two distinct compiled functions referencing `top-lock` must share the
                // EXACT SAME underlying ReLock after `.ecimg` reload (true mutual exclusion).
                let shared = rt2
                    .eval_source(b"(identical? @(ecimg.res-demo/lock-cell-a) @(ecimg.res-demo/lock-cell-b))")
                    .expect("check shared relock identity");
                assert_eq!(shared.as_bool(), Some(true));
            })
            .expect("spawn")
            .join()
            .expect("join");
    }

    #[test]
    fn shaken_image_preserves_extend_via_metadata_and_prunes_quoted_symbol_collisions() {
        std::thread::Builder::new()
            .stack_size(32 * 1024 * 1024)
            .spawn(|| {
                let mut rt = EvalRuntime::new(false);
                rt.boot_standard_env(std::path::Path::new("")).expect("boot");
                rt.eval_source(br#"
                  (ns ecimg.meta-proto-demo)
                  (defprotocol PMeta :extend-via-metadata true
                    (render-meta [this]))
                  (defprotocol PUnused
                    (collide-sym [this]))
                  (extend-type :map PUnused
                    (collide-sym [_] :should-be-pruned))
                  (defn run [v]
                    (let [obj (with-meta {:v v} {'ecimg.meta-proto-demo/render-meta (fn [m] (+ (:v m) 1))})]
                      [(render-meta obj) (fn? render-meta) 'collide-sym]))
                "#)
                .expect("eval");
                let opts = ImageOptions {
                    shake: true,
                    roots: vec!["ecimg.meta-proto-demo/run".to_string()],
                    compile_bytecode: true,
                    strip_bytecode_ast: true,
                    keep_macros: false,
                    optimize_ast: true,
                    prune_pt_prefixes: Vec::new(),
                };
                let (bytes, _) = save_ecimg_with_options(&mut rt, &opts).expect("save shaken ecimg");
                let mut rt2 = load_ecimg(&bytes).expect("load shaken ecimg");
                let res = rt2
                    .eval_source(b"(ecimg.meta-proto-demo/run 41)")
                    .expect("run extend-via-metadata after ecimg load");
                assert_eq!(res.to_string(), "[42 true collide-sym]");
                // Quoted symbol `'collide-sym` must NOT retain unused protocol `PUnused/collide-sym`.
                assert!(
                    !rt2.world.read().unwrap().protocols.contains_key(&intern_atom("collide-sym")),
                    "quoted data symbol should not pull in unused protocol"
                );
            })
            .expect("spawn")
            .join()
            .expect("join");
    }

    #[test]
    fn ecimg004_demand_paged_and_call_prim_roundtrip_and_bench() {
        std::thread::Builder::new()
            .stack_size(16 * 1024 * 1024)
            .spawn(|| {
                let mut rt = EvalRuntime::new(true);
                rt.boot_standard_env(std::path::Path::new("nonexistent-core.bl"))
                    .expect("boot");
                rt.eval_source(br#"
                  (ns ecimg.paged-demo)
                  (def esc (ec.kernel/prim :ec.html/escape))
                  (defn escape-wrap [s] (esc s))
                  (defn compute-sum [n]
                    (loop [i 0 acc 0]
                      (if (< i n) (recur (+ i 1) (+ acc i)) acc)))
                "#)
                .expect("eval demo");

                // 1. Verify Op::CallPrim is emitted for Value::Prim call
                let esc_fid = {
                    let w = rt.world.read().unwrap();
                    let v = w.ns_vars.get("ecimg.paged-demo").unwrap().get(&intern_atom("escape-wrap")).unwrap();
                    match v.payload_ref() {
                        Some(HeapPayload::Closure { func_id, .. }) => *func_id as usize,
                        _ => panic!("expected closure"),
                    }
                };
                let uf = rt.get_user_fn_cached(esc_fid);
                let bc = compile_user_fn(&mut rt, &uf).expect("compile escape-wrap");
                assert!(
                    bc.arities[0].code.iter().any(|op| matches!(op, Op::CallPrim(..))),
                    "expected Op::CallPrim in compiled bytecode: {:?}",
                    bc.arities[0].code
                );

                // 2. Save full world as eager ECIMG003 vs demand-paged ECIMG004
                let opts = ImageOptions {
                    shake: false,
                    roots: Vec::new(),
                    compile_bytecode: true,
                    strip_bytecode_ast: false,
                    keep_macros: false,
                    optimize_ast: false,
                    prune_pt_prefixes: Vec::new(),
                };
                let (eager_bytes, _) = save_ecimg_with_options(&mut rt, &opts).expect("save ECIMG003");
                let (paged_bytes, _) = save_ecimg_paged(&mut rt, &opts).expect("save ECIMG004");
                assert_eq!(&paged_bytes[0..8], b"ECIMG004");

                // 3. Compare cold load times and verify lazy materialization
                let t0 = std::time::Instant::now();
                let mut rt_eager = load_ecimg(&eager_bytes).expect("load ECIMG003");
                let eager_us = t0.elapsed().as_micros();

                let t1 = std::time::Instant::now();
                let mut rt_paged = load_ecimg(&paged_bytes).expect("load ECIMG004");
                let paged_us = t1.elapsed().as_micros();

                let stats_before = rt_paged.eval_source(b"(ec.image/paged-stats)").expect("stats");
                let total_fns = stats_before.map_get(&Value::keyword("total-fns")).as_int().unwrap();
                let mat_before = stats_before.map_get(&Value::keyword("materialized-fns")).as_int().unwrap();
                assert!(total_fns > 500, "expected full world >500 fns, got {}", total_fns);
                assert!(
                    mat_before < 25,
                    "expected <25 boot-only fns materialized on ECIMG004 load, got {} / {}",
                    mat_before,
                    total_fns
                );

                // 4. Verify demand-paged execution matches eager ECIMG003 without
                // mutating per-world `ns_gens` (and bumps `world_ver` for cache sync).
                let ver_before = rt_paged.world_ver.load(std::sync::atomic::Ordering::Acquire);
                let ns_gens_before = rt_paged.world.read().unwrap().ns_gens.clone();
                let res_esc = rt_paged.eval_source(b"(ecimg.paged-demo/escape-wrap \"<b>hi & bye</b>\")").unwrap();
                let res_sum = rt_paged.eval_source(b"(ecimg.paged-demo/compute-sum 100)").unwrap();
                let res_eager = rt_eager.eval_source(b"(ecimg.paged-demo/escape-wrap \"<b>hi & bye</b>\")").unwrap();
                let ver_after = rt_paged.world_ver.load(std::sync::atomic::Ordering::Acquire);
                let ns_gens_after = rt_paged.world.read().unwrap().ns_gens.clone();

                assert_eq!(res_esc, res_eager);
                assert_eq!(res_esc.as_str_owned().as_deref(), Some("&lt;b&gt;hi &amp; bye&lt;/b&gt;"));
                assert_eq!(res_sum.as_int(), Some(4950));
                assert!(ver_after > ver_before, "paging in functions must bump world_ver");
                assert_eq!(ns_gens_before, ns_gens_after, "ECIMG004 demand-paging must not mutate ns_gens");

                let stats_after = rt_paged.eval_source(b"(ec.image/paged-stats)").expect("stats after");
                let mat_after = stats_after.map_get(&Value::keyword("materialized-fns")).as_int().unwrap();
                assert!(mat_after > mat_before && mat_after < 40, "only called fns should materialize: {} -> {} / {}", mat_before, mat_after, total_fns);
                eprintln!(
                    "[ECIMG004 BENCH] eager_load={}us paged_load={}us speedup={:.2}x total_fns={} mat_boot={} mat_after_calls={} eager_kb={} paged_kb={}",
                    eager_us,
                    paged_us,
                    (eager_us as f64) / (paged_us.max(1) as f64),
                    total_fns,
                    mat_before,
                    mat_after,
                    eager_bytes.len() / 1024,
                    paged_bytes.len() / 1024
                );
            })
            .expect("spawn")
            .join()
            .expect("join");
    }
}
