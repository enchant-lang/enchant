//! Track 2 + Horizon 1 & 3: Full Enchant Runtime & Live Macro Evaluator.
//!
//! Operates directly over 8-byte NaN-boxed `Value`s with:
//!   - Multi-arity `fn`/`defn`/`defmacro` + `:when` guard clauses
//!   - Full vector & map destructuring (`{:keys [...] :or {...} :as m}`, nested `[a [b c] & rest]`)
//!   - Callability-based local/global dispatch (Enchant's exact lexical/global rule)
//!   - Exact arbitrary-precision `BigInt` + `Decimal` arithmetic (Q3 canonical keys)
//!   - Memoized `LazySeq` (infinite streams, `take`, `drop`, `iterate`, `BeamLisp.LazySeq/*`)
//!   - `try`/`catch`/`finally`, `throw`, `ex-info`/`ex-message`/`ex-data`
//!   - Mutable `atom`/`deref`/`reset!`/`swap!` and `defmulti`/`defmethod`
//!   - Full `runtime/bootstrap/core.ec` host interop (`ec.core.*`, `String/*`, `maps/*`, `lists/*`, `Enum/*`,
//!     `BeamLisp.Vector/*`, `BeamLisp.Set/*`, `BeamLisp.LazySeq/*`, `BeamLisp.Ns.Rt/*`, `BeamLisp.Env/*`)

use crate::numeric::{BigInt, Decimal, Ratio};
use crate::reader::{FormId, FormKind, Reader, ReaderArena, Span};
use crate::value::{
    atom_name, intern_atom, numeric_add, numeric_as_f64, numeric_div, numeric_eq, numeric_mul,
    numeric_neg, numeric_partial_cmp, numeric_sub, AtomId, HeapPayload, LazyState, Value,
};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, OnceLock, RwLock};

use std::time::{Duration, Instant};


/// In packages/<name>/src the package supplies the first namespace segment.
/// Other roots (including package lib/ and application src/) stay literal.
fn package_prefix(root: &Path) -> Option<&str> {
    if root.file_name()? != "src" { return None; }
    let package = root.parent()?;
    if package.parent()?.file_name()? != "packages" { return None; }
    let name = package.file_name()?.to_str()?;
    // Existing downstream projects with src/<name>/ keep literal lookup.
    (!root.join(name).is_dir()).then_some(name)
}

/// Source roots relative to the runtime in a checkout or distribution.
pub const PACKAGE_ROOTS: &[&str] = &[
    "packages/ec/src",
    "packages/ec/lib",
    "packages/compute/src",
    "packages/compute/lib",
    "packages/compiler/src",
    "packages/compiler/lib",
    "packages/logic/src",
    "packages/logic/lib",
    "packages/datom/src",
    "packages/datom/lib",
    "packages/auth/src",
    "packages/auth/lib",
    "packages/integrations/src",
    "packages/ui/src",
    "packages/ui/lib",
    "packages/ecvm/src",
    "packages/ecvm/lib",
    "packages/dev/src",
    "packages/dev/lib",
    "packages/gen/src",
    "packages/gen/lib",
    "packages/browser/src",
    "packages/scenario/src",
    "packages/gateway/src",
    "packages/rig/src",
    "packages/vc/src",
    "packages/gaming/src",
    "apps/editor/src",
    "apps/design/src",
    "apps/noctiluca/src",
    "apps/calibre/src",
    "apps/remarkable/src",
];

pub fn builtin_paths(runtime: &Path, include_build: bool) -> impl DoubleEndedIterator<Item = PathBuf> + '_ {
    let root = runtime.parent().unwrap_or(runtime);
    std::iter::once(runtime.join("bootstrap"))
        .chain(include_build.then(|| root.join("packages/dev/bootstrap")))
        .chain(PACKAGE_ROOTS.iter().map(|path| root.join(path)))
}

fn compute_line_starts(src: &[u8]) -> Vec<usize> {
    let mut starts = vec![0usize];
    for (i, &b) in src.iter().enumerate() {
        if b == b'\n' {
            starts.push(i + 1);
        }
    }
    starts
}

fn offset_to_line(starts: &[usize], offset: usize) -> usize {
    starts.partition_point(|&s| s <= offset)
}

thread_local! {
    /// The value behind the most recent throw that crossed a `Result` API as
    /// a string, so `catch` can hand the original condition (with its
    /// `ex-data`) back to Enchant code instead of a flattened message.
    static THROWN: std::cell::RefCell<Option<(String, Value)>> = const { std::cell::RefCell::new(None) };
}

/// Flatten a thrown value into an `Err` message, remembering the value.
pub fn throw_to_err(e: Value) -> String {
    let msg = format!("uncaught exception: {}", e);
    THROWN.with(|t| *t.borrow_mut() = Some((msg.clone(), e)));
    msg
}

/// The thrown value an `Err` message was flattened from, when it is the
/// one most recently remembered on this thread.
pub fn recover_thrown(msg: &str) -> Option<Value> {
    THROWN.with(|t| {
        let mut slot = t.borrow_mut();
        match slot.as_ref() {
            Some((m, _)) if m == msg => slot.take().map(|(_, v)| v),
            _ => None,
        }
    })
}

pub const EMBEDDED_CORE_BL: &[u8] = include_bytes!("../../runtime/bootstrap/core.ec");
pub const EMBEDDED_COMPAT_MODULES: &[(&str, &str)] = &[
    ("compat/host/core_ext.ec", include_str!("../../runtime/bootstrap/compat/host/core_ext.ec")),
    ("compat/host/proc.ec", include_str!("../../runtime/bootstrap/compat/host/proc.ec")),
    ("compat/host/beam_core.ec", include_str!("../../runtime/bootstrap/compat/host/beam_core.ec")),
    ("compat/host/clojure_compat.ec", include_str!("../../runtime/bootstrap/compat/host/clojure_compat.ec")),
];
pub const EMBEDDED_BEAM_LAZY_EC: &str =
    include_str!("../../runtime/bootstrap/compat/host/beam_lazy.ec");
pub const EMBEDDED_PURE_COMPAT_EC: &str = include_str!("../../runtime/bootstrap/compat/pure.ec");

const LAZY_BEAM_COMPAT_NS: &[&str] = &[
    "Atom", "Bandit", "BeamLisp.BuildPlan", "BeamLisp.Compiler", "BeamLisp.CompilerData",
    "BeamLisp.ReloadWatcher", "BeamLisp.Server", "BeamLisp.SourceGraph", "BeamLisp.Supervisor",
    "BeamLisp.Tiers", "Code", "Date", "DynamicSupervisor", "GenServer", "Plug.Conn", "Plug.Head",
    "Port", "Req", "Supervisor", "ThousandIsland", "URI", "atomics", "base64", "bl.check",
    "bl.dev-source", "bl.serve", "codebase", "counters", "data.projection", "fjall", "gen_tcp",
    "global", "httpc", "inet", "json", "live.app", "logger", "lsp", "public_key", "rand",
    "reload.state", "ssl", "unicode", "vm.manager", "vm.service", "web", "zlib",
];

const LAZY_STORE_MODULES: &[(&str, &[u8])] = &[
    ("ec.data.store.format", include_bytes!("../../packages/ec/src/data/store/format.ec").as_slice()),
    ("ec.data.store.read", include_bytes!("../../packages/ec/src/data/store/read.ec").as_slice()),
    ("ec.data.store", include_bytes!("../../packages/ec/src/data/store.ec").as_slice()),
    ("datom.wal", include_bytes!("../../packages/datom/src/wal.ec").as_slice()),
];

const LAZY_STANDALONE_MODULES: &[(&str, &[u8])] = &[
    ("ec.io.slurp", include_bytes!("../../packages/ec/src/io/slurp.ec").as_slice()),
];

#[derive(Clone)]
pub struct FnClause {
    pub params: Vec<Value>, // supports symbol, vector, or map destructuring patterns!
    pub variadic: Option<Value>,
    pub guard: Option<Value>,
    pub body: Vec<Value>,
}

#[derive(Clone)]
pub struct UserFn {
    pub name: Option<AtomId>,
    pub def_ns: String,
    pub def_ns_id: AtomId,
    pub clauses: Vec<FnClause>,
    pub env: Option<Arc<EnvFrame>>,
    pub is_macro: bool,
}

/// Zero-Hash flat-slot parent-chained lexical environment frame.
/// Typical frames hold 1-8 `(AtomId, Value)` slots scanned in L1 cache;
/// nested scopes link to their parent via O(1) `Arc` instead of cloning a HashMap.
#[derive(Clone, Default)]
pub struct EnvFrame {
    pub slots: Vec<(AtomId, Value)>,
    pub parent: Option<Arc<EnvFrame>>,
}

impl EnvFrame {
    #[inline]
    pub fn with_cap(cap: usize) -> Self {
        Self {
            slots: Vec::with_capacity(cap),
            parent: None,
        }
    }

    #[inline]
    pub fn is_empty(&self) -> bool {
        self.slots.is_empty() && self.parent.is_none()
    }

    #[inline]
    pub fn from_parent_arc(parent: Option<Arc<EnvFrame>>, cap: usize) -> Self {
        Self {
            slots: Vec::with_capacity(cap),
            parent,
        }
    }

    #[inline]
    pub fn freeze(&self) -> Option<Arc<EnvFrame>> {
        if self.is_empty() {
            None
        } else {
            Some(Arc::new(self.clone()))
        }
    }

    #[inline]
    pub fn child(parent: &EnvFrame, cap: usize) -> Self {
        if parent.is_empty() {
            Self::with_cap(cap)
        } else if parent.parent.is_none() && parent.slots.len() <= 6 {
            let mut slots = Vec::with_capacity(parent.slots.len() + cap);
            slots.extend(parent.slots.iter().cloned());
            Self { slots, parent: None }
        } else {
            Self {
                slots: Vec::with_capacity(cap),
                parent: Some(Arc::new(parent.clone())),
            }
        }
    }

    #[inline]
    pub fn get(&self, k: AtomId) -> Option<&Value> {
        for &(id, ref v) in self.slots.iter().rev() {
            if id == k {
                return Some(v);
            }
        }
        let mut cur = self.parent.as_deref();
        while let Some(p) = cur {
            for &(id, ref v) in p.slots.iter().rev() {
                if id == k {
                    return Some(v);
                }
            }
            cur = p.parent.as_deref();
        }
        None
    }

    #[inline]
    pub fn contains_key(&self, k: AtomId) -> bool {
        self.get(k).is_some()
    }

    #[inline]
    pub fn insert(&mut self, k: AtomId, v: Value) {
        for &mut (id, ref mut slot_v) in self.slots.iter_mut().rev() {
            if id == k {
                *slot_v = v;
                return;
            }
        }
        self.slots.push((k, v));
    }

    #[inline]
    pub fn insert_if_absent(&mut self, k: AtomId, v: Value) {
        if !self.contains_key(k) {
            self.slots.push((k, v));
        }
    }
}


#[derive(Clone, Copy, PartialEq, Eq)]
#[repr(u16)]
pub(crate) enum FastOp {
    NilP = 1, SomeP, Not, Eq, NotEq,
    Add, Sub, Mul, Quot, Rem, Lt, Gt, Le, Ge, Inc, Dec,
    BitAnd, BitOr, BitXor, BitShiftLeft, BitShiftRight, Compare,
    Get, Assoc, Conj, Count, First, Second, Rest, Nth,
    Str, StringP, VectorP, MapP, KeywordP, EmptyP,
    StrLen, StrStartsWith, StrEndsWith,
    TimeFromUnix, TimeToUnix,
    HtmlRender, HtmlEscape, HtmlRealize,
}

impl FastOp {
    #[inline]
    pub(crate) fn from_u16(id: u16) -> Option<Self> {
        match id {
            1 => Some(Self::NilP), 2 => Some(Self::SomeP), 3 => Some(Self::Not),
            4 => Some(Self::Eq), 5 => Some(Self::NotEq),
            6 => Some(Self::Add), 7 => Some(Self::Sub), 8 => Some(Self::Mul),
            9 => Some(Self::Quot), 10 => Some(Self::Rem),
            11 => Some(Self::Lt), 12 => Some(Self::Gt), 13 => Some(Self::Le), 14 => Some(Self::Ge),
            15 => Some(Self::Inc), 16 => Some(Self::Dec),
            17 => Some(Self::BitAnd), 18 => Some(Self::BitOr), 19 => Some(Self::BitXor),
            20 => Some(Self::BitShiftLeft), 21 => Some(Self::BitShiftRight), 22 => Some(Self::Compare),
            23 => Some(Self::Get), 24 => Some(Self::Assoc), 25 => Some(Self::Conj),
            26 => Some(Self::Count), 27 => Some(Self::First), 28 => Some(Self::Second),
            29 => Some(Self::Rest), 30 => Some(Self::Nth),
            31 => Some(Self::Str), 32 => Some(Self::StringP), 33 => Some(Self::VectorP),
            34 => Some(Self::MapP), 35 => Some(Self::KeywordP), 36 => Some(Self::EmptyP),
            37 => Some(Self::StrLen), 38 => Some(Self::StrStartsWith), 39 => Some(Self::StrEndsWith),
            40 => Some(Self::TimeFromUnix), 41 => Some(Self::TimeToUnix),
            42 => Some(Self::HtmlRender), 43 => Some(Self::HtmlEscape), 44 => Some(Self::HtmlRealize),
            _ => None,
        }
    }
    #[inline]
    pub(crate) fn canonical_name(self) -> &'static str {
        match self {
            Self::NilP => "nil?", Self::SomeP => "some?", Self::Not => "not",
            Self::Eq => "=", Self::NotEq => "not=",
            Self::Add => "+", Self::Sub => "-", Self::Mul => "*",
            Self::Quot => "quot", Self::Rem => "rem",
            Self::Lt => "<", Self::Gt => ">", Self::Le => "<=", Self::Ge => ">=",
            Self::Inc => "inc", Self::Dec => "dec",
            Self::BitAnd => "bit-and", Self::BitOr => "bit-or", Self::BitXor => "bit-xor",
            Self::BitShiftLeft => "bit-shift-left", Self::BitShiftRight => "bit-shift-right",
            Self::Compare => "compare",
            Self::Get => "get", Self::Assoc => "assoc", Self::Conj => "conj",
            Self::Count => "count", Self::First => "first", Self::Second => "second",
            Self::Rest => "rest", Self::Nth => "nth",
            Self::Str => "str", Self::StringP => "string?", Self::VectorP => "vector?",
            Self::MapP => "map?", Self::KeywordP => "keyword?", Self::EmptyP => "empty?",
            Self::StrLen => "ec.str/length", Self::StrStartsWith => "ec.str/starts-with?",
            Self::StrEndsWith => "ec.str/ends-with?",
            Self::TimeFromUnix => "ec.time/from-unix", Self::TimeToUnix => "ec.time/to-unix",
            Self::HtmlRender => "ec.html/render", Self::HtmlEscape => "ec.html/escape",
            Self::HtmlRealize => "ec.html/realize",
        }
    }

    #[inline]
    pub(crate) fn canonical_atom(self) -> AtomId {
        intern_atom(self.canonical_name())
    }
}

#[inline]
pub(crate) fn fast_op_atom(fast_id: u16) -> Option<AtomId> {
    FastOp::from_u16(fast_id).map(|op| op.canonical_atom())
}

#[inline]
pub fn fast_op_id(id: AtomId) -> u16 {
    fast_op_table().get(&id).map_or(0, |&op| op as u16)
}

/// Resolve a canonical kernel primitive name to a first-class unboxed `Value::Prim`.
/// Returns `None` when the primitive is not linked on the current target.
pub fn lookup_prim(name: &str) -> Option<Value> {
    let aid = intern_atom(name);
    let fid = fast_op_id(aid);
    if fid != 0 {
        return Some(Value::prim(aid, fid));
    }
    let known = matches!(
        name,
        "+" | "-" | "*" | "/" | "quot" | "rem" | "mod" | "inc" | "dec" | "abs" | "min" | "max"
            | "=" | "not=" | "==" | "<" | "<=" | ">" | ">=" | "compare" | "identical?"
            | "not" | "nil?" | "some?" | "true?" | "false?" | "boolean"
            | "int?" | "integer?" | "float?" | "number?" | "string?" | "keyword?" | "symbol?"
            | "vector?" | "map?" | "set?" | "list?" | "seq?" | "fn?" | "atom?" | "even?" | "odd?"
            | "str" | "pr-str" | "prn-str" | "println" | "print" | "pr" | "prn" | "name" | "namespace"
            | "keyword" | "symbol" | "gensym" | "hash"
            | "list" | "list*" | "vec" | "vector" | "cons" | "conj" | "first" | "second" | "rest" | "next"
            | "nth" | "count" | "empty?" | "seq" | "into" | "concat" | "reverse" | "sort" | "sort-by"
            | "map" | "mapv" | "filter" | "filterv" | "keep" | "some" | "every?" | "group-by"
            | "reduce" | "apply" | "take" | "drop" | "iterate" | "repeat" | "range"
            | "get" | "assoc" | "dissoc" | "contains?" | "keys" | "vals" | "merge" | "select-keys"
            | "set" | "hash-map" | "sorted-map" | "sorted-set" | "subvec"
            | "meta" | "with-meta" | "reduced" | "reduced?" | "unreduced"
            | "atom" | "reset!" | "swap!" | "reset-vals!" | "swap-vals!" | "add-watch" | "remove-watch"
            | "ex-info" | "ex-message" | "ex-data" | "ex-cause"
            | "bit-and" | "bit-or" | "bit-xor" | "bit-not" | "bit-shift-left" | "bit-shift-right"
            | "reader-macro!" | "tuple" | "tuple?" | "elem"
            | "datom.codec.native/encode-int" | "datom.codec.native/decode-int"
            | "datom.codec.native/encode-float" | "datom.codec.native/escape-nul"
            | "ec.html/render" | "ec.html/escape" | "ec.html/normalize" | "ec.html/realize"
    ) || name.starts_with("ec.");
    if known {
        #[cfg(target_arch = "wasm32")]
        if name.starts_with("ec.io.fd/") || name.starts_with("ec.io.net/") {
            return None;
        }
        Some(Value::prim(aid, 0))
    } else {
        None
    }
}

fn fast_op_table() -> &'static HashMap<AtomId, FastOp> {
    static TBL: OnceLock<HashMap<AtomId, FastOp>> = OnceLock::new();
    TBL.get_or_init(|| {
        let pairs: &[(&str, FastOp)] = &[
            ("nil?", FastOp::NilP), ("some?", FastOp::SomeP), ("not", FastOp::Not),
            ("=", FastOp::Eq), ("not=", FastOp::NotEq),
            ("+", FastOp::Add), ("-", FastOp::Sub), ("*", FastOp::Mul),
            ("quot", FastOp::Quot), ("rem", FastOp::Rem),
            ("<", FastOp::Lt), (">", FastOp::Gt), ("<=", FastOp::Le), (">=", FastOp::Ge),
            ("inc", FastOp::Inc), ("dec", FastOp::Dec),
            ("bit-and", FastOp::BitAnd), ("bit-or", FastOp::BitOr), ("bit-xor", FastOp::BitXor),
            ("bit-shift-left", FastOp::BitShiftLeft), ("bit-shift-right", FastOp::BitShiftRight),
            ("compare", FastOp::Compare),
            ("get", FastOp::Get), ("assoc", FastOp::Assoc), ("conj", FastOp::Conj),
            ("count", FastOp::Count), ("first", FastOp::First), ("second", FastOp::Second),
            ("rest", FastOp::Rest), ("nth", FastOp::Nth),
            ("str", FastOp::Str), ("string?", FastOp::StringP), ("vector?", FastOp::VectorP),
            ("map?", FastOp::MapP), ("keyword?", FastOp::KeywordP), ("empty?", FastOp::EmptyP),
            ("ec.str/length", FastOp::StrLen),
            ("ec.str/starts-with?", FastOp::StrStartsWith),
            ("ec.str/ends-with?", FastOp::StrEndsWith),
            ("ec.core.time/from-unix", FastOp::TimeFromUnix),
            ("ec.core.time/to-unix", FastOp::TimeToUnix),
            ("ec.html/render", FastOp::HtmlRender),
            ("ec.html/escape", FastOp::HtmlEscape),
            ("ec.html/realize", FastOp::HtmlRealize),
        ];
        let mut m = HashMap::with_capacity(pairs.len() * 2);
        for &(nm, op) in pairs {
            m.insert(intern_atom(nm), op);
        }
        m
    })
}

struct SpecialAtoms {
    ids: Vec<AtomId>,
}

impl SpecialAtoms {
    fn get() -> &'static Self {
        static SPEC: OnceLock<SpecialAtoms> = OnceLock::new();
        SPEC.get_or_init(|| {
            let names = [
                "ns", "__anon_fn__", "receive", "comment", "declare", "quote",
                "syntax-quote", "do", "if", "when", "when-not", "and", "or",
                "cond", "case", "let", "let*", "if-let", "when-let", "loop",
                "recur", "lazy-seq", "try", "throw", "deref", "fn", "fn*",
                "def", "defn", "defn-", "defmacro",
                "defprotocol", "defrecord", "deftype", "reify", "extend-type", "extend-protocol",
                "require", "use", "import", "set!", "var", "->", "->>",
            ];
            let mut ids: Vec<AtomId> = names.iter().map(|s| intern_atom(s)).collect();
            ids.sort_unstable();
            SpecialAtoms { ids }
        })
    }

    #[inline]
    fn is_special(&self, sym: AtomId) -> bool {
        self.ids.binary_search(&sym).is_ok()
    }
}

#[derive(Clone)]
pub struct DebugFrame {
    pub id: u32,
    pub fn_name: String,
    pub ns: String,
    pub file: Option<String>,
    pub line: Option<u32>,
    pub args: Vec<Value>,
    pub env: EnvFrame,
}

enum HookAction {
    Decline,
    UseValue(Value),
    Retry,
    RetryWithArgs(Vec<Value>),
    RestartFrame { frame_id: u32, new_args: Option<Vec<Value>> },
    Abort,
}

enum EvalFlow {
    Val(Value),
    Recur(Vec<Value>),
    Throw(Value),
    TailCall(Value, Vec<Value>),
    RestartFrame { frame_id: u32, new_args: Option<Vec<Value>> },
    Abort,
}

#[derive(Clone, Debug)]
pub struct TenantCaps {
    /// `None` = unrestricted; `Some(roots)` = only paths lexically inside one of `roots` are allowed.
    pub allowed_fs_roots: Option<Vec<PathBuf>>,
    pub allow_net: bool,
    pub allow_cmd: bool,
    pub allow_env_write: bool,
    pub max_actors: Option<usize>,
}

impl TenantCaps {
    pub fn normalize_lexical(path: &std::path::Path) -> PathBuf {
        let mut out = PathBuf::new();
        for comp in path.components() {
            match comp {
                std::path::Component::ParentDir => {
                    out.pop();
                }
                std::path::Component::CurDir => {}
                other => out.push(other.as_os_str()),
            }
        }
        out
    }

    pub fn from_value(v: &Value) -> Self {
        let fs_v = v.map_get(&Value::keyword("fs-roots"));
        let allowed_fs_roots = if fs_v.is_nil() {
            None
        } else if let Some(items) = crate::macro_eval::as_vec_items(&fs_v) {
            let cwd = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("/"));
            let roots = items
                .iter()
                .map(|x| {
                    let raw = crate::host_ec::value_to_string_loose(x);
                    let pb = PathBuf::from(&raw);
                    let abs = if pb.is_absolute() { pb } else { cwd.join(pb) };
                    Self::normalize_lexical(&abs)
                })
                .collect();
            Some(roots)
        } else {
            Some(Vec::new())
        };
        let bool_opt = |k: &str, default: bool| -> bool {
            let x = v.map_get(&Value::keyword(k));
            if x.is_nil() { default } else { x.is_truthy() }
        };
        let max_actors = v.map_get(&Value::keyword("max-actors")).as_int().and_then(|n| if n >= 0 { Some(n as usize) } else { None });
        Self {
            allowed_fs_roots,
            allow_net: bool_opt("net", false),
            allow_cmd: bool_opt("cmd", false),
            allow_env_write: bool_opt("env-write", true),
            max_actors,
        }
    }

    pub fn check_cmd(&self, op: &str) -> Result<(), String> {
        if self.allow_cmd {
            Ok(())
        } else {
            Err(format!(":capability-denied {}", op))
        }
    }

    pub fn check_net(&self, op: &str) -> Result<(), String> {
        if self.allow_net {
            Ok(())
        } else {
            Err(format!(":capability-denied {}", op))
        }
    }

    pub fn check_fs_path(&self, resolved: &std::path::Path, op: &str) -> Result<(), String> {
        let Some(ref roots) = self.allowed_fs_roots else {
            return Ok(());
        };
        let abs = if resolved.is_absolute() {
            Self::normalize_lexical(resolved)
        } else {
            let base = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("/"));
            Self::normalize_lexical(&base.join(resolved))
        };
        // Also verify canonical path when parent exists to prevent symlink escapes.
        let canonical_target = std::fs::canonicalize(&abs).unwrap_or_else(|_| abs.clone());
        for root in roots {
            let canonical_root = std::fs::canonicalize(root).unwrap_or_else(|_| root.clone());
            if abs.starts_with(root) && canonical_target.starts_with(&canonical_root) {
                return Ok(());
            }
        }
        Err(format!(":capability-denied {} path={}", op, resolved.display()))
    }
}

pub struct SharedWorld {
    pub globals: HashMap<AtomId, Value>,
    pub var_meta: HashMap<AtomId, Value>,
    pub ns_vars: HashMap<String, HashMap<AtomId, Value>>,
    /// Definition generation per namespace: bumped by every def and undef in
    /// it, so a consumer can tell whether code it depends on has changed.
    pub ns_gens: HashMap<String, u64>,
    pub ns_aliases: HashMap<String, HashMap<String, String>>,
    pub ns_refers: HashMap<String, HashMap<AtomId, String>>,
    pub user_fns: Vec<Arc<UserFn>>,
    pub bc_fns: Vec<Option<Arc<crate::ec_vm::BytecodeFn>>>,
    pub macros: HashMap<AtomId, usize>,
    pub ns_macros: HashMap<String, HashMap<AtomId, usize>>,
    pub protocols: HashMap<AtomId, HashMap<String, Value>>,
    pub protocol_methods: HashMap<String, Vec<AtomId>>,
    pub loaded_ns: HashSet<String>,
    pub lazy_load_lock: Arc<std::sync::Mutex<()>>,
    pub paged_image: Option<Arc<crate::ecimg::PagedImageStore>>,
    pub load_paths: Vec<PathBuf>,
    pub ns_paths: HashMap<String, PathBuf>,
    pub loaded_sources: HashMap<PathBuf, Arc<str>>,
    pub repl_var_meta: HashMap<(String, AtomId), Value>,
    pub realm_id: u64,
    pub env_overlay: HashMap<String, String>,
    pub cwd: Option<PathBuf>,
    pub caps: Option<TenantCaps>,
}

/// Monotonic epoch bumped ONLY when a global var/defn is defined or redefined
/// (NOT on Tier-0 bytecode promotions), used by Tier-1.5 speculative leaf-inlining guards.
pub static REDEF_EPOCH: AtomicU64 = AtomicU64::new(1);

// These bindings change after each REPL interaction. The VM resolves
// them at load time instead of baking their current values into code.
pub(crate) const REPL_HISTORY: [&str; 4] = ["*1", "*2", "*3", "*e"];

pub struct EvalRuntime {
    pub world: Arc<RwLock<SharedWorld>>,
    pub world_ver: Arc<AtomicU64>,
    pub current_ns: String,
    pub current_ns_id: AtomId,
    pub self_pid: u64,
    pub realm_id: u64,
    pub eval_ticks: u64,
    pub fuel_limit: Option<u64>,
    pub interrupt_flag: Option<Arc<std::sync::atomic::AtomicBool>>,
    pub gensym_id: u64,
    pub macro_expansions: usize,
    pub call_depth: usize,
    pub output_log: Vec<String>,
    pub silent: bool,
    cache_ver: u64,
    var_cache: HashMap<u64, Option<Value>>,
    macro_cache: HashMap<u64, Option<Arc<UserFn>>>,
    proto_syms: HashSet<AtomId>,
    fn_cache: Vec<Arc<UserFn>>,
    bc_cache: Vec<Option<Arc<crate::ec_vm::BytecodeFn>>>,
    fn_hot_calls: Vec<u32>,
    pub vm_regs: Vec<Value>,
    pub dynamic_bindings: Vec<HashMap<AtomId, Value>>,
    pub current_source_file: Option<String>,
    pub current_source_line: Option<u32>,
    pub current_form_source: Option<String>,
    pub condition_hook: Option<Value>,
    pub debug_frames: Vec<DebugFrame>,
    pub next_frame_id: u32,
    pub try_depth: usize,
    loading_embedded_lazy: bool,
}

impl EvalRuntime {
    pub fn new(silent: bool) -> Self {
        crate::host_ec::init_process_clock();
        let world = SharedWorld {
            globals: HashMap::with_capacity(512),
            var_meta: HashMap::with_capacity(64),
            ns_vars: HashMap::with_capacity(64),
            ns_gens: HashMap::with_capacity(64),
            ns_aliases: HashMap::with_capacity(64),
            ns_refers: HashMap::with_capacity(64),
            user_fns: Vec::with_capacity(512),
            bc_fns: Vec::with_capacity(512),
            macros: HashMap::with_capacity(128),
            ns_macros: HashMap::with_capacity(64),
            protocols: HashMap::new(),
            protocol_methods: HashMap::new(),
            loaded_ns: HashSet::from([
                "core".to_string(),
                "ec.core".to_string(),
                "clojure.core".to_string(),
                "cljs.core".to_string(),
            ]),
            lazy_load_lock: Arc::new(std::sync::Mutex::new(())),
            paged_image: None,
            load_paths: builtin_paths(Path::new("runtime"), false)
                .chain([PathBuf::from("src"), PathBuf::from(".")]).collect(),
            ns_paths: HashMap::new(),
            loaded_sources: HashMap::new(),
            repl_var_meta: HashMap::new(),
            realm_id: 0,
            env_overlay: HashMap::new(),
            cwd: None,
            caps: None,
        };
        Self {
            world: Arc::new(RwLock::new(world)),
            world_ver: Arc::new(AtomicU64::new(1)),
            current_ns: "user".to_string(),
            current_ns_id: intern_atom("user"),
            self_pid: 1,
            realm_id: 0,
            eval_ticks: 0,
            fuel_limit: None,
            interrupt_flag: None,
            gensym_id: 0,
            macro_expansions: 0,
            call_depth: 0,
            output_log: Vec::new(),
            silent,
            cache_ver: 0,
            var_cache: HashMap::with_capacity(32),
            macro_cache: HashMap::new(),
            proto_syms: HashSet::new(),
            fn_cache: Vec::new(),
            bc_cache: Vec::new(),
            fn_hot_calls: Vec::new(),
            vm_regs: Vec::with_capacity(64),
            dynamic_bindings: Vec::new(),
            current_source_file: None,
            current_source_line: None,
            current_form_source: None,
            condition_hook: None,
            debug_frames: Vec::new(),
            next_frame_id: 1,
            try_depth: 0,
            loading_embedded_lazy: false,
        }
    }

    pub fn from_shared(
        world: Arc<RwLock<SharedWorld>>,
        world_ver: Arc<AtomicU64>,
        current_ns: String,
        pid: u64,
        silent: bool,
    ) -> Self {
        let ns_id = intern_atom(&current_ns);
        let realm_id = world.read().unwrap().realm_id;
        Self {
            world,
            world_ver,
            current_ns,
            current_ns_id: ns_id,
            self_pid: pid,
            realm_id,
            eval_ticks: 0,
            fuel_limit: None,
            interrupt_flag: None,
            gensym_id: pid.wrapping_mul(10000),
            macro_expansions: 0,
            call_depth: 0,
            output_log: Vec::new(),
            silent,
            cache_ver: 0,
            var_cache: HashMap::with_capacity(32),
            macro_cache: HashMap::new(),
            proto_syms: HashSet::new(),
            fn_cache: Vec::new(),
            bc_cache: Vec::new(),
            fn_hot_calls: Vec::new(),
            vm_regs: Vec::with_capacity(64),
            dynamic_bindings: Vec::new(),
            current_source_file: None,
            current_source_line: None,
            current_form_source: None,
            condition_hook: None,
            debug_frames: Vec::new(),
            next_frame_id: 1,
            try_depth: 0,
            loading_embedded_lazy: false,
        }
    }

    pub fn spawn_child(&self, pid: u64) -> Self {
        let mut child = Self::from_shared(
            Arc::clone(&self.world),
            Arc::clone(&self.world_ver),
            self.current_ns.clone(),
            pid,
            self.silent,
        );
        child.dynamic_bindings = self.dynamic_bindings.clone();
        child
    }

    #[inline]
    fn bump_world_ver(&self) {
        self.world_ver.fetch_add(1, Ordering::Release);
        REDEF_EPOCH.fetch_add(1, Ordering::Release);
    }

    /// Bump `world_ver` for cross-thread cache invalidation, and bump
    /// `REDEF_EPOCH` unless we are lazily materializing a brand-new binding
    /// from an immutable embedded bootstrap module (making lazy boot
    /// observationally equivalent to eager boot for proof-kernel
    /// `ec.env/binding-generation` checks and JIT leaf-inlining guards).
    #[inline]
    fn bump_world_ver_lazy_aware(&self, was_redef: bool) {
        self.world_ver.fetch_add(1, Ordering::Release);
        if !self.loading_embedded_lazy || was_redef {
            REDEF_EPOCH.fetch_add(1, Ordering::Release);
        }
    }

    #[inline]
    pub fn set_current_ns(&mut self, ns: String) {
        self.current_ns_id = intern_atom(&ns);
        self.current_ns = ns;
    }

    #[inline]
    fn sync_cache(&mut self) {
        let ver = self.world_ver.load(Ordering::Acquire);
        if self.cache_ver != ver {
            self.var_cache.clear();
            self.macro_cache.clear();
            self.fn_cache.clear();
            let w = self.world.read().unwrap();
            self.proto_syms.clear();
            for &k in w.protocols.keys() {
                self.proto_syms.insert(k);
            }
            // Redefinition discards bytecode across the shared world. A
            // successful promotion also marked this evaluator's counter as
            // exhausted. Re-arm only invalidated functions, leaving failed
            // compilation attempts alone and avoiding a permanent fallback
            // to interpreting (and re-expanding) macros on every call.
            for ((calls, old), new) in self.fn_hot_calls.iter_mut()
                .zip(&self.bc_cache)
                .zip(&w.bc_fns)
            {
                if old.is_some() && new.is_none() {
                    *calls = 0;
                }
            }
            self.bc_cache = w.bc_fns.clone();
            self.cache_ver = ver;
        }
    }

    fn canonical_var_sym(&self, sym: AtomId) -> AtomId {
        let name = atom_name(sym);
        let w = self.world.read().unwrap();
        if let Some((raw_prefix, short)) = name.split_once('/') {
            let prefix = raw_prefix.strip_prefix("Elixir.").unwrap_or(raw_prefix);
            if matches!(prefix, "core" | "ec.core" | "bl.core" | "clojure.core" | "cljs.core") {
                return intern_atom(short);
            }
            let target_ns = w
                .ns_aliases
                .get(&self.current_ns)
                .and_then(|al| al.get(prefix))
                .map(|s| s.as_str())
                .unwrap_or(prefix);
            return intern_atom(&format!("{}/{}", target_ns, short));
        }
        if w.ns_vars.get(&self.current_ns).and_then(|m| m.get(&sym)).is_some() {
            return if Self::is_root_ns(&self.current_ns) {
                sym
            } else {
                intern_atom(&format!("{}/{}", self.current_ns, name))
            };
        }
        if let Some(target_ns) = w.ns_refers.get(&self.current_ns).and_then(|r| r.get(&sym)) {
            return if Self::is_root_ns(target_ns) {
                sym
            } else {
                intern_atom(&format!("{}/{}", target_ns, name))
            };
        }
        if w.globals.contains_key(&sym) || self.is_known_builtin(&name) {
            return sym;
        }
        if Self::is_root_ns(&self.current_ns) {
            sym
        } else {
            intern_atom(&format!("{}/{}", self.current_ns, name))
        }
    }

    pub(crate) fn lookup_dynamic(&self, ns_name: &str, sym: AtomId) -> Option<Value> {
        let name = atom_name(sym);
        let alt_q = if name.contains('/') {
            let (raw_prefix, short) = name.split_once('/').unwrap();
            if matches!(raw_prefix, "core" | "ec.core" | "bl.core" | "clojure.core" | "cljs.core") {
                Some(intern_atom(short))
            } else {
                let w = self.world.read().unwrap();
                let target_ns = w
                    .ns_aliases
                    .get(ns_name)
                    .and_then(|al| al.get(raw_prefix))
                    .map(|s| s.as_str())
                    .unwrap_or(raw_prefix);
                Some(intern_atom(&format!("{}/{}", target_ns, short)))
            }
        } else {
            Some(intern_atom(&format!("{}/{}", ns_name, name)))
        };
        for frame in self.dynamic_bindings.iter().rev() {
            if let Some(v) = frame.get(&sym) {
                return Some(v.clone());
            }
            if let Some(q) = alt_q {
                if let Some(v) = frame.get(&q) {
                    return Some(v.clone());
                }
            }
        }
        None
    }

    fn active_math_context(&self) -> Option<(usize, String)> {
        let mc = self
            .lookup_dynamic(&self.current_ns, intern_atom("*math-context*"))
            .or_else(|| self.lookup_dynamic("ec.core", intern_atom("*math-context*")))?;
        if !mc.is_map_like() {
            return None;
        }
        let prec = mc.map_get(&Value::keyword("precision")).as_int()?;
        if prec <= 0 {
            return None;
        }
        let mode = mc
            .map_get(&Value::keyword("rounding"))
            .as_str_owned()
            .unwrap_or_else(|| "HALF_UP".to_string());
        Some((prec as usize, mode))
    }

    fn apply_math_context(&self, v: Value) -> Result<Value, String> {
        if let Some(HeapPayload::Decimal(d)) = v.payload_ref() {
            if let Some((prec, mode)) = self.active_math_context() {
                return Ok(Value::decimal(d.round_to(prec, &mode)?));
            }
        }
        Ok(v)
    }

    fn unwrap_transient_val(v: &Value) -> Result<Option<Value>, String> {
        if v.is_atom_ref()
            && v.raw_meta()
                .map_get(&Value::keyword("__ec_transient"))
                .is_truthy()
        {
            let (st, _) = crate::value::atom_deref_versioned(v)?;
            if !st.map_get(&Value::keyword("editable?")).is_truthy() {
                return Err("IllegalAccessError: Transient used after persistent! call".into());
            }
            return Ok(Some(st.map_get(&Value::keyword("val"))));
        }
        Ok(None)
    }

    fn emit_out(&mut self, s: &str, newline: bool) {
        let out_v = self
            .lookup_dynamic(&self.current_ns, intern_atom("*out*"))
            .or_else(|| self.lookup_dynamic("ec.core", intern_atom("*out*")));
        if let Some(atom_v) = out_v {
            if atom_v.is_atom_ref() {
                loop {
                    let Ok((cur, ver)) = crate::value::atom_deref_versioned(&atom_v) else {
                        break;
                    };
                    let mut buf = cur.as_str_owned().unwrap_or_default();
                    buf.push_str(s);
                    if newline {
                        buf.push('\n');
                    }
                    if let Ok(Some(_)) =
                        crate::value::atom_cas_versioned(&atom_v, ver, Value::string(&buf))
                    {
                        return;
                    }
                }
            }
        }
        if self.silent {
            if newline {
                self.output_log.push(s.to_string());
            } else {
                self.output_log.push(s.to_string());
            }
        } else if newline {
            println!("{}", s);
        } else {
            print!("{}", s);
        }
    }

    /// Force a delay cell without `ec.core/force` (cold runs that do not load it).
    fn force_delay_native(&mut self, v: &Value) -> Result<EvalFlow, String> {
        let st = crate::value::atom_deref(v)?;
        let status = st.map_get(&Value::keyword("status"));
        if status == Value::keyword("ok") {
            return Ok(EvalFlow::Val(st.map_get(&Value::keyword("val"))));
        }
        if status == Value::keyword("error") {
            return Ok(EvalFlow::Throw(st.map_get(&Value::keyword("err"))));
        }
        let thunk = st.map_get(&Value::keyword("thunk"));
        match self.apply_value_flow(&thunk, &[])? {
            EvalFlow::Val(x) => {
                let done = Value::empty_map()
                    .map_assoc(Value::keyword("status"), Value::keyword("ok"))
                    .map_assoc(Value::keyword("val"), x.clone());
                crate::value::atom_reset(v, done)?;
                Ok(EvalFlow::Val(x))
            }
            EvalFlow::TailCall(c, a) => {
                let x = self.apply_value(&c, &a)?;
                let done = Value::empty_map()
                    .map_assoc(Value::keyword("status"), Value::keyword("ok"))
                    .map_assoc(Value::keyword("val"), x.clone());
                crate::value::atom_reset(v, done)?;
                Ok(EvalFlow::Val(x))
            }
            other => Ok(other),
        }
    }

    fn deref_value_flow(&mut self, v: &Value, timeout: Option<(i64, Value)>) -> Result<EvalFlow, String> {
        let rm = v.raw_meta();
        if rm.is_map_like() {
            if rm.map_get(&Value::keyword("__ec_delay")).is_truthy() {
                if let Some(f) = self.resolve_symbol(intern_atom("ec.core/force")) {
                    return self.apply_value_flow(&f, &[v.clone()]);
                }
                return self.force_delay_native(v);
            }
            if rm.map_get(&Value::keyword("__ec_promise")).is_truthy() {
                if let Some(f) = self.resolve_symbol(intern_atom("ec.core/deref-promise")) {
                    return match timeout {
                        Some((ms, tv)) => self.apply_value_flow(&f, &[v.clone(), Value::int(ms), tv]),
                        None => self.apply_value_flow(&f, &[v.clone()]),
                    };
                }
            }
            if rm.map_get(&Value::keyword("__ec_var")).is_truthy() {
                if let Some(sym) = v.as_symbol() {
                    return Ok(EvalFlow::Val(self.resolve_symbol(sym).unwrap_or_else(Value::nil)));
                }
            }
            if rm.map_get(&Value::keyword("__ec_reify")).is_truthy()
                || rm.map_get(&Value::keyword("__ec_deftype")).is_truthy()
            {
                let impls = rm.map_get(&Value::keyword("__ec_impls"));
                if impls.is_map_like() {
                    let df = impls.map_get(&Value::keyword("deref"));
                    if !df.is_nil() {
                        return self.apply_value_flow(&df, &[v.clone()]);
                    }
                }
                let dsym = intern_atom("deref");
                let proto_map = self.world.read().unwrap().protocols.get(&dsym).cloned();
                if let Some(proto_map) = proto_map {
                    let ttag = Self::value_type_tag(v);
                    if let Some(mfn) = proto_map.get(&ttag) {
                        return self.apply_value_flow(mfn, &[v.clone()]);
                    }
                }
            }
        }
        if v.is_atom_ref() {
            return Ok(EvalFlow::Val(crate::value::atom_deref(v)?));
        }
        if let Some(p) = v.payload_ref() {
            match p {
                HeapPayload::Reduced(inner) => return Ok(EvalFlow::Val(inner.clone())),
                HeapPayload::ChampMap(_) | HeapPayload::ShapeMap { .. } => {
                    let df = v.map_get(&Value::keyword("__ec_derived_fn__"));
                    if !df.is_nil() {
                        return self.apply_value_flow(&df, &[]);
                    }
                }
                _ => {}
            }
        }
        Ok(EvalFlow::Val(v.clone()))
    }

    pub fn deref_value(&mut self, v: &Value, timeout: Option<(i64, Value)>) -> Result<Value, String> {
        match self.deref_value_flow(v, timeout)? {
            EvalFlow::Val(x) => Ok(x),
            EvalFlow::Throw(e) => Err(throw_to_err(e)),
            EvalFlow::TailCall(c, a) => self.apply_value(&c, &a),
            EvalFlow::Recur(_) => Err("recur outside loop/fn".into()),
            EvalFlow::RestartFrame { .. } => Err("restart-frame outside debug frame".into()),
            EvalFlow::Abort => Err("aborted".into()),
        }
    }

    #[inline]
    pub fn resolve_symbol_cached(&mut self, sym: AtomId) -> Option<Value> {
        if !self.dynamic_bindings.is_empty() {
            if let Some(v) = self.lookup_dynamic(&self.current_ns, sym) {
                return Some(v);
            }
        }
        self.sync_cache();
        let key = ((self.current_ns_id.0 as u64) << 32) | (sym.0 as u64);
        if let Some(cached) = self.var_cache.get(&key) {
            return cached.clone();
        }
        let val = self.resolve_symbol(sym);
        self.var_cache.insert(key, val.clone());
        val
    }

    /// Zero-allocation cached lookup for `Op::LoadVar(dst, ns_id, sym_id)`:
    /// hits `var_cache` directly by `(ns_id, sym)` without cloning `current_ns`
    /// or locking `ATOM_TABLE` via `atom_name(ns_id)`. Only swaps `current_ns`
    /// on a cold cache miss.
    #[inline]
    pub fn resolve_symbol_in_ns_cached(&mut self, ns_id: AtomId, sym: AtomId) -> Option<Value> {
        if !self.dynamic_bindings.is_empty() {
            let ns_name = if ns_id == self.current_ns_id {
                self.current_ns.clone()
            } else {
                atom_name(ns_id)
            };
            if let Some(v) = self.lookup_dynamic(&ns_name, sym) {
                return Some(v);
            }
        }
        self.sync_cache();
        let key = ((ns_id.0 as u64) << 32) | (sym.0 as u64);
        if let Some(cached) = self.var_cache.get(&key) {
            return cached.clone();
        }
        let val = if ns_id == self.current_ns_id {
            self.resolve_symbol(sym)
        } else {
            let saved_ns = std::mem::replace(&mut self.current_ns, atom_name(ns_id));
            let saved_id = std::mem::replace(&mut self.current_ns_id, ns_id);
            let v = self.resolve_symbol(sym);
            self.current_ns = saved_ns;
            self.current_ns_id = saved_id;
            v
        };
        self.var_cache.insert(key, val.clone());
        val
    }

    #[inline]
    pub fn resolve_macro_cached(&mut self, sym: AtomId) -> Option<Arc<UserFn>> {
        self.sync_cache();
        let key = ((self.current_ns_id.0 as u64) << 32) | (sym.0 as u64);
        if let Some(cached) = self.macro_cache.get(&key) {
            return cached.clone();
        }
        let mut val = self.resolve_macro(sym);
        if val.is_none() && self.maybe_load_lazy_for_symbol(sym).unwrap_or(false) {
            val = self.resolve_macro(sym);
        }
        self.macro_cache.insert(key, val.clone());
        val
    }

    /// Materialize a single demand-paged `ECIMG004` function (and its pre-compiled
    /// bytecode) on first call, serialized via `lazy_load_lock` without perturbing
    /// `REDEF_EPOCH`.
    pub(crate) fn materialize_paged_fn(&self, idx: usize) -> Arc<UserFn> {
        let (lock, store_opt) = {
            let w = self.world.read().unwrap();
            let cur = &w.user_fns[idx];
            if cur.def_ns != crate::ecimg::PAGED_FN_NS {
                return Arc::clone(cur);
            }
            (Arc::clone(&w.lazy_load_lock), w.paged_image.clone())
        };
        let _guard = lock.lock().unwrap();
        {
            let w = self.world.read().unwrap();
            if w.user_fns[idx].def_ns != crate::ecimg::PAGED_FN_NS {
                return Arc::clone(&w.user_fns[idx]);
            }
        }
        let Some(store) = store_opt else {
            return Arc::clone(&self.world.read().unwrap().user_fns[idx]);
        };
        match store.decode_fn(idx) {
            Ok((uf, bc_opt)) => {
                let arc_uf = Arc::new(uf);
                let arc_bc = bc_opt.map(Arc::new);
                {
                    let mut w = self.world.write().unwrap();
                    w.user_fns[idx] = Arc::clone(&arc_uf);
                    if idx < w.bc_fns.len() {
                        w.bc_fns[idx] = arc_bc;
                    }
                }
                // Refresh other threads' caches without perturbing REDEF_EPOCH.
                self.world_ver.fetch_add(1, Ordering::Release);
                arc_uf
            }
            Err(e) => panic!("ecimg004: failed to materialize paged fn {}: {}", idx, e),
        }
    }

    pub(crate) fn materialize_all_paged_fns(&self) {
        let pending: Vec<usize> = {
            let w = self.world.read().unwrap();
            if w.paged_image.is_none() {
                return;
            }
            w.user_fns
                .iter()
                .enumerate()
                .filter_map(|(i, uf)| (uf.def_ns == crate::ecimg::PAGED_FN_NS).then_some(i))
                .collect()
        };
        for fid in pending {
            let _ = self.materialize_paged_fn(fid);
        }
    }

    #[inline]
    pub fn get_user_fn_cached(&mut self, idx: usize) -> Arc<UserFn> {
        if let Some(f) = self.fn_cache.get(idx) {
            if f.def_ns != crate::ecimg::PAGED_FN_NS {
                return Arc::clone(f);
            }
        }
        let need_materialize = {
            let w = self.world.read().unwrap();
            w.user_fns
                .get(idx)
                .is_some_and(|uf| uf.def_ns == crate::ecimg::PAGED_FN_NS)
        };
        if need_materialize {
            let uf = self.materialize_paged_fn(idx);
            self.sync_cache();
            if idx < self.fn_cache.len() {
                self.fn_cache[idx] = Arc::clone(&uf);
            }
            return uf;
        }
        let w = self.world.read().unwrap();
        if self.fn_cache.len() < w.user_fns.len() {
            self.fn_cache.extend(w.user_fns[self.fn_cache.len()..].iter().cloned());
        }
        Arc::clone(&w.user_fns[idx])
    }

    #[inline]
    pub fn get_bc_fn_cached(&mut self, idx: usize) -> Option<Arc<crate::ec_vm::BytecodeFn>> {
        if cfg!(target_os = "android") || self.fuel_limit.is_some() || self.condition_hook.is_some() { return None; }
        self.sync_cache();
        if let Some(Some(bc)) = self.bc_cache.get(idx) {
            return Some(Arc::clone(bc));
        }
        let need_materialize = {
            let w = self.world.read().unwrap();
            w.user_fns
                .get(idx)
                .is_some_and(|uf| uf.def_ns == crate::ecimg::PAGED_FN_NS)
        };
        if need_materialize {
            let _ = self.materialize_paged_fn(idx);
            self.sync_cache();
            return self.bc_cache.get(idx).and_then(|o| o.clone());
        }
        None
    }

    /// Borrow a cached `BytecodeFn` reference alongside `vm_regs` without bumping
    /// `Arc` refcounts (used by the hot x86-64 JIT fast path in `Op::CallUserFn`).
    #[inline]
    pub fn peek_bc_and_regs(
        &mut self,
        idx: usize,
    ) -> Option<(&crate::ec_vm::BytecodeFn, &[Value])> {
        if cfg!(target_os = "android") || self.fuel_limit.is_some() || self.condition_hook.is_some() {
            return None;
        }
        self.sync_cache();
        let bc = self.bc_cache.get(idx)?.as_deref()?;
        Some((bc, &self.vm_regs))
    }

    /// Lazy Tier-0 promotion: compile loop-containing fns immediately on call #1
    /// (avoiding O(N^2) AST tree-walker loops on one-shot streaming fns like
    /// `fold-records`/`fold-file`), and non-loop fns on call #4.
    pub fn maybe_promote_bc_fn(&mut self, fid: usize) -> Option<Arc<crate::ec_vm::BytecodeFn>> {
        if cfg!(target_os = "android") || self.fuel_limit.is_some() || self.condition_hook.is_some() { return None; }
        if fid >= self.fn_hot_calls.len() {
            self.fn_hot_calls.resize(fid + 1, 0);
        }
        let c = self.fn_hot_calls[fid];
        if c == u32::MAX {
            return None;
        }
        let next = c + 1;
        self.fn_hot_calls[fid] = next;
        let uf_tmp = if next == 1 {
            let uf = self.get_user_fn_cached(fid);
            fn form_has_loop(v: &Value, depth: usize) -> bool {
                if depth == 0 {
                    return false;
                }
                if let Some(h) = v.as_heap() {
                    match &h.payload {
                        HeapPayload::Cons(hd, tl) => {
                            if let Some(sym) = hd.as_symbol() {
                                let s = atom_name(sym);
                                if matches!(s.as_str(), "loop" | "loop*" | "recur" | "doseq" | "dotimes") {
                                    return true;
                                }
                            }
                            form_has_loop(hd, depth - 1) || form_has_loop(tl, depth - 1)
                        }
                        HeapPayload::Vec(xs) => xs.iter().any(|x| form_has_loop(x, depth - 1)),
                        _ => false,
                    }
                } else {
                    false
                }
            }
            let has_loop = uf
                .clauses
                .iter()
                .any(|cl| cl.body.iter().any(|b| form_has_loop(b, 14)));
            if !has_loop {
                return None;
            }
            uf
        } else if next < 4 {
            return None;
        } else {
            self.get_user_fn_cached(fid)
        };
        self.fn_hot_calls[fid] = u32::MAX;
        let compiled_bc = crate::ec_vm::compile_user_fn(self, &uf_tmp)?;
        let arc_bc = Arc::new(compiled_bc);
        {
            let mut w = self.world.write().unwrap();
            if fid < w.bc_fns.len() {
                w.bc_fns[fid] = Some(Arc::clone(&arc_bc));
            }
        }
        if fid < self.bc_cache.len() {
            self.bc_cache[fid] = Some(Arc::clone(&arc_bc));
        }
        // Only bump world_ver so other threads see bc_fns; do NOT bump REDEF_EPOCH
        // (promoting a fn to bytecode does not redefine any var or invalidate Tier-1.5 inlining!).
        self.world_ver.fetch_add(1, Ordering::Release);
        Some(arc_bc)
    }

    #[inline]
    fn is_protocol_sym_cached(&mut self, sym: AtomId) -> bool {
        self.sync_cache();
        self.proto_syms.contains(&sym)
    }

    pub fn global_get(&self, name: &str) -> Option<Value> {
        let w = self.world.read().unwrap();
        w.globals.get(&intern_atom(name)).cloned()
    }

    pub fn globals_len(&self) -> usize {
        self.world.read().unwrap().globals.len()
    }

    pub fn macros_len(&self) -> usize {
        self.world.read().unwrap().macros.len()
    }

    /// List visible symbols in the current namespace + global core + macros for REPL/nREPL completion.
    pub fn list_visible_symbols(&self) -> Vec<(String, &'static str)> {
        let w = self.world.read().unwrap();
        let mut seen = HashSet::new();
        let mut out = Vec::new();
        if let Some(ns_map) = w.ns_vars.get(&self.current_ns) {
            for &aid in ns_map.keys() {
                let name = atom_name(aid);
                if seen.insert(name.clone()) {
                    out.push((name, "var"));
                }
            }
        }
        if let Some(ns_m) = w.ns_macros.get(&self.current_ns) {
            for &aid in ns_m.keys() {
                let name = atom_name(aid);
                if seen.insert(name.clone()) {
                    out.push((name, "macro"));
                }
            }
        }
        for &aid in w.globals.keys() {
            let name = atom_name(aid);
            if seen.insert(name.clone()) {
                out.push((name, "var"));
            }
        }
        for &aid in w.macros.keys() {
            let name = atom_name(aid);
            if seen.insert(name.clone()) {
                out.push((name, "macro"));
            }
        }
        if let Some(aliases) = w.ns_aliases.get(&self.current_ns) {
            for (alias, target_ns) in aliases {
                if let Some(tmap) = w.ns_vars.get(target_ns) {
                    for &aid in tmap.keys() {
                        let q = format!("{}/{}", alias, atom_name(aid));
                        if seen.insert(q.clone()) {
                            out.push((q, "var"));
                        }
                    }
                }
            }
        }
        out.sort_by(|a, b| a.0.cmp(&b.0));
        out
    }

    pub fn add_builtin_paths(&self, priv_dir: &Path, include_build: bool) {
        for path in builtin_paths(priv_dir, include_build).rev() {
            self.add_load_path(path);
        }
    }

    pub fn add_load_path(&self, p: PathBuf) {
        let mut w = self.world.write().unwrap();
        if !w.load_paths.contains(&p) {
            w.load_paths.insert(0, p);
        }
    }

    pub fn is_root_ns(ns: &str) -> bool {
        matches!(ns, "user" | "core" | "ec.core" | "bl.core")
    }

    pub(crate) fn sync_repl_history(&self, values: [Value; 4]) {
        // define_var would retire *all* bytecode on every reply, including
        // the only executable bodies in a stripped image. Publish the four
        // late-bound values together and refresh the lookup caches once.
        let mut w = self.world.write().unwrap();
        let ns = &self.current_ns;
        for (name, val) in REPL_HISTORY.into_iter().zip(values) {
            let sym = intern_atom(name);
            w.ns_vars.entry(ns.clone()).or_default().insert(sym, val.clone());
            w.globals.insert(intern_atom(&format!("{ns}/{name}")), val.clone());
            if Self::is_root_ns(ns) {
                w.globals.insert(sym, val);
            }
        }
        drop(w);
        self.bump_world_ver();
    }

    pub fn define_var(&self, sym: AtomId, val: Value) {
        let mut w = self.world.write().unwrap();
        let nm = atom_name(sym);
        let was_redef = w
            .ns_vars
            .entry(self.current_ns.clone())
            .or_default()
            .insert(sym, val.clone())
            .is_some();
        *w.ns_gens.entry(self.current_ns.clone()).or_insert(0) += 1;
        if was_redef {
            // Hot-reload invalidation: clear cached Tier-0/Tier-1.5 bytecode so
            // callers immediately pick up the newly redefined function!
            for slot in &mut w.bc_fns {
                *slot = None;
            }
        }
        if !nm.contains('/') {
            let q = intern_atom(&format!("{}/{}", self.current_ns, nm));
            w.globals.insert(q, val.clone());
            if Self::is_root_ns(&self.current_ns) {
                w.globals.insert(sym, val);
            }
        } else {
            w.globals.insert(sym, val);
        }
        drop(w);
        self.bump_world_ver_lazy_aware(was_redef);
    }

    pub fn push_user_fn(&self, uf: UserFn) -> usize {
        let mut w = self.world.write().unwrap();
        let idx = w.user_fns.len();
        w.user_fns.push(Arc::new(uf));
        w.bc_fns.push(None);
        idx
    }

    pub fn get_user_fn(&self, idx: usize) -> Arc<UserFn> {
        {
            let w = self.world.read().unwrap();
            if w.user_fns[idx].def_ns != crate::ecimg::PAGED_FN_NS {
                return Arc::clone(&w.user_fns[idx]);
            }
        }
        self.materialize_paged_fn(idx)
    }

    pub fn define_macro(&self, sym: AtomId, fid: usize) {
        let mut w = self.world.write().unwrap();
        let nm = atom_name(sym);
        let was_redef = w
            .ns_macros
            .entry(self.current_ns.clone())
            .or_default()
            .insert(sym, fid)
            .is_some();
        if !nm.contains('/') {
            let q = intern_atom(&format!("{}/{}", self.current_ns, nm));
            w.macros.insert(q, fid);
            if Self::is_root_ns(&self.current_ns) {
                w.macros.insert(sym, fid);
            }
        } else {
            w.macros.insert(sym, fid);
        }
        drop(w);
        self.bump_world_ver_lazy_aware(was_redef);
    }

    pub fn resolve_symbol(&self, sym: AtomId) -> Option<Value> {
        if !self.dynamic_bindings.is_empty() {
            if let Some(v) = self.lookup_dynamic(&self.current_ns, sym) {
                return Some(v);
            }
        }
        let w = self.world.read().unwrap();
        let name = atom_name(sym);
        if let Some((raw_prefix, short)) = name.split_once('/') {
            let prefix = raw_prefix.strip_prefix("Elixir.").unwrap_or(raw_prefix);
            if matches!(prefix, "core" | "bl.core" | "clojure.core" | "cljs.core") {
                return w.globals.get(&intern_atom(short)).cloned();
            }
            let target_ns = w
                .ns_aliases
                .get(&self.current_ns)
                .and_then(|al| al.get(prefix))
                .map(|s| s.as_str())
                .unwrap_or(prefix);
            let short_id = intern_atom(short);
            if let Some(v) = w.ns_vars.get(target_ns).and_then(|m| m.get(&short_id)) {
                return Some(v.clone());
            }
            // Follow :refer re-exports (e.g., facade namespaces using `:refer :all`)
            let mut cur_ns = target_ns;
            for _ in 0..4 {
                if let Some(next_ns) = w.ns_refers.get(cur_ns).and_then(|r| r.get(&short_id)) {
                    if let Some(v) = w.ns_vars.get(next_ns).and_then(|m| m.get(&short_id)) {
                        return Some(v.clone());
                    }
                    cur_ns = next_ns.as_str();
                } else {
                    break;
                }
            }
            let q = intern_atom(&format!("{}/{}", target_ns, short));
            if let Some(v) = w.globals.get(&q) {
                return Some(v.clone());
            }
            // Native primitives are callable symbols, with the same alias
            // resolution as a definition loaded from a source module.
            if prefix != target_ns && is_host_namespace(&target_ns) {
                return Some(Value::symbol(&format!("{target_ns}/{short}")));
            }
            return w.globals.get(&sym).cloned();
        }
        if let Some(v) = w.ns_vars.get(&self.current_ns).and_then(|m| m.get(&sym)) {
            return Some(v.clone());
        }
        if let Some(target_ns) = w.ns_refers.get(&self.current_ns).and_then(|r| r.get(&sym)) {
            if let Some(v) = w.ns_vars.get(target_ns).and_then(|m| m.get(&sym)) {
                return Some(v.clone());
            }
            if is_host_namespace(&target_ns) {
                return Some(Value::symbol(&format!("{target_ns}/{name}")));
            }
        }
        w.globals.get(&sym).cloned()
    }

    pub fn resolve_macro(&self, sym: AtomId) -> Option<Arc<UserFn>> {
        let w = self.world.read().unwrap();
        let name = atom_name(sym);
        if let Some((raw_prefix, short)) = name.split_once('/') {
            let prefix = raw_prefix.strip_prefix("Elixir.").unwrap_or(raw_prefix);
            if matches!(prefix, "core" | "bl.core" | "clojure.core" | "cljs.core") {
                return w.macros.get(&intern_atom(short)).map(|&fid| Arc::clone(&w.user_fns[fid]));
            }
            let target_ns = w
                .ns_aliases
                .get(&self.current_ns)
                .and_then(|al| al.get(prefix))
                .map(|s| s.as_str())
                .unwrap_or(prefix);
            let short_id = intern_atom(short);
            if let Some(&fid) = w.ns_macros.get(target_ns).and_then(|m| m.get(&short_id)) {
                return Some(Arc::clone(&w.user_fns[fid]));
            }
            // Follow :refer re-exports (e.g. cljs.test -> clojure.test)
            let mut cur_ns = target_ns;
            for _ in 0..4 {
                if let Some(next_ns) = w.ns_refers.get(cur_ns).and_then(|r| r.get(&short_id)) {
                    if let Some(&fid) = w.ns_macros.get(next_ns).and_then(|m| m.get(&short_id)) {
                        return Some(Arc::clone(&w.user_fns[fid]));
                    }
                    cur_ns = next_ns.as_str();
                } else {
                    break;
                }
            }
            let q = intern_atom(&format!("{}/{}", target_ns, short));
            if let Some(&fid) = w.macros.get(&q) {
                return Some(Arc::clone(&w.user_fns[fid]));
            }
            return w.macros.get(&sym).map(|&fid| Arc::clone(&w.user_fns[fid]));
        }
        if let Some(&fid) = w.ns_macros.get(&self.current_ns).and_then(|m| m.get(&sym)) {
            return Some(Arc::clone(&w.user_fns[fid]));
        }
        if w.ns_vars.get(&self.current_ns).map(|m| m.contains_key(&sym)).unwrap_or(false) {
            return None;
        }
        let mut cur_ns = self.current_ns.as_str();
        for _ in 0..4 {
            if let Some(target_ns) = w.ns_refers.get(cur_ns).and_then(|r| r.get(&sym)) {
                if let Some(&fid) = w.ns_macros.get(target_ns).and_then(|m| m.get(&sym)) {
                    return Some(Arc::clone(&w.user_fns[fid]));
                }
                cur_ns = target_ns.as_str();
            } else {
                break;
            }
        }
        w.macros.get(&sym).map(|&fid| Arc::clone(&w.user_fns[fid]))
    }

    pub fn bind_auth_import(&mut self, local_ns: &str, target_ns: &str, only: Option<&[String]>) -> Result<(), String> {
        self.load_namespace_file(target_ns, None, &[], false)?;
        let mut w = self.world.write().unwrap();
        let src_vars = w.ns_vars.get(target_ns).cloned().unwrap_or_default();
        let src_macros = w.ns_macros.get(target_ns).cloned().unwrap_or_default();
        {
            let dst_vars = w.ns_vars.entry(local_ns.to_string()).or_default();
            for (sym, val) in src_vars {
                let nm = atom_name(sym);
                if only.map(|xs| xs.iter().any(|x| x == &nm)).unwrap_or(true) {
                    dst_vars.insert(sym, val);
                }
            }
        }
        {
            let dst_macros = w.ns_macros.entry(local_ns.to_string()).or_default();
            for (sym, fid) in src_macros {
                let nm = atom_name(sym);
                if only.map(|xs| xs.iter().any(|x| x == &nm)).unwrap_or(true) {
                    dst_macros.insert(sym, fid);
                }
            }
        }
        w.loaded_ns.insert(local_ns.to_string());
        drop(w);
        self.bump_world_ver();
        Ok(())
    }

    pub fn add_ns_path(&self, ns_name: String, path: PathBuf) {
        let mut w = self.world.write().unwrap();
        w.ns_paths.insert(ns_name, path);
    }

    pub fn find_ns_source_path(&self, ns_name: &str) -> Option<PathBuf> {
        let w = self.world.read().unwrap();
        if let Some(p) = w.ns_paths.get(ns_name) {
            return Some(p.clone());
        }
        let rel_base = ns_name.replace('.', "/");
        let rel_alt = rel_base.replace('-', "_");
        // One spelling when the name has no '-', and one directory check per
        // root before probing extensions: a require used to stat every root
        // x 2 spellings x 8 extensions (~2000 statx for a 10-module program).
        let rels: Vec<&String> = if rel_alt == rel_base { vec![&rel_base] } else { vec![&rel_base, &rel_alt] };
        for root in &w.load_paths {
            let prefix = package_prefix(root);
            for rel in rels.iter().copied() {
                let rel = match prefix {
                    Some(name) if rel != name => match rel.split_once('/') {
                        Some((head, rest)) if head == name && rest != name => rest,
                        _ => continue,
                    },
                    _ => rel.as_str(),
                };
                if let Some(parent) = root.join(rel).parent() {
                    if parent != root.as_path() && !parent.is_dir() {
                        continue;
                    }
                }
                for ext in ["ec", "bl", "ec.org", "bl.org", "bl.md", "clj", "cljc", "cljs"] {
                    let cand = root.join(format!("{}.{}", rel, ext));
                    if cand.is_file() {
                        if ns_name == "env" && ext == "bl" {
                            if let Ok(head) = std::fs::read_to_string(&cand) {
                                if !head.contains("(ns env") {
                                    continue;
                                }
                            }
                        }
                        return Some(cand);
                    }
                }
            }
        }
        None
    }

    fn eval_embedded_chunk(&mut self, name: &str, bytes: &[u8]) -> Result<(), String> {
        let saved_ns = self.current_ns.clone();
        let mut ra = ReaderArena::new();
        let forms = Reader::read_all(bytes, &mut ra).map_err(|e| format!("{name}: {}", e.msg))?;
        let env = EnvFrame::default();
        for fid in forms {
            let v = Self::form_to_value(bytes, &ra, fid);
            self.eval_val(&v, &env)?;
        }
        self.set_current_ns(saved_ns);
        Ok(())
    }

    /// Load an embedded lazy compatibility or storage module on first reference.
    /// Serialized per-world via `lazy_load_lock` so sibling threads wait until
    /// all symbols are published, and preserves `REDEF_EPOCH` for fresh defs so
    /// lazy boot is observationally equivalent to eager boot.
    pub(crate) fn maybe_load_lazy_embedded(&mut self, ns_name: &str) -> Result<bool, String> {
        if self.loading_embedded_lazy {
            return Ok(false);
        }
        let bare = ns_name.strip_prefix("Elixir.").unwrap_or(ns_name);
        let is_beam_lazy = LAZY_BEAM_COMPAT_NS.binary_search(&bare).is_ok();
        let standalone = if is_beam_lazy {
            None
        } else {
            LAZY_STANDALONE_MODULES.iter().find(|&&(n, _)| n == bare)
        };
        let store_pos = if is_beam_lazy || standalone.is_some() {
            None
        } else {
            LAZY_STORE_MODULES.iter().position(|&(n, _)| n == bare)
        };
        if !is_beam_lazy && standalone.is_none() && store_pos.is_none() {
            return Ok(false);
        }
        let lock = {
            let w = self.world.read().unwrap();
            if w.loaded_ns.contains(bare)
                || (is_beam_lazy && w.loaded_ns.contains("__ec_beam_lazy__"))
            {
                return Ok(false);
            }
            Arc::clone(&w.lazy_load_lock)
        };
        let _guard = lock.lock().unwrap();
        {
            let w = self.world.read().unwrap();
            if w.loaded_ns.contains(bare)
                || (is_beam_lazy && w.loaded_ns.contains("__ec_beam_lazy__"))
            {
                drop(w);
                self.sync_cache();
                return Ok(false);
            }
        }
        self.loading_embedded_lazy = true;
        let res = if is_beam_lazy {
            let r = self.eval_embedded_chunk(
                "compat/host/beam_lazy.ec",
                EMBEDDED_BEAM_LAZY_EC.as_bytes(),
            );
            if r.is_ok() {
                self.world
                    .write()
                    .unwrap()
                    .loaded_ns
                    .insert("__ec_beam_lazy__".to_string());
                self.bump_world_ver_lazy_aware(false);
            }
            r
        } else if let Some(&(dep_ns, bytes)) = standalone {
            let r = self.eval_embedded_chunk(dep_ns, bytes);
            if r.is_ok() {
                self.world
                    .write()
                    .unwrap()
                    .loaded_ns
                    .insert(dep_ns.to_string());
                self.bump_world_ver_lazy_aware(false);
            }
            r
        } else {
            let pos = store_pos.unwrap();
            let mut r = Ok(());
            for &(dep_ns, bytes) in &LAZY_STORE_MODULES[..=pos] {
                if !self.world.read().unwrap().loaded_ns.contains(dep_ns) {
                    if let Err(e) = self.eval_embedded_chunk(dep_ns, bytes) {
                        r = Err(e);
                        break;
                    }
                    self.world
                        .write()
                        .unwrap()
                        .loaded_ns
                        .insert(dep_ns.to_string());
                }
            }
            if r.is_ok() {
                self.bump_world_ver_lazy_aware(false);
            }
            r
        };
        self.loading_embedded_lazy = false;
        res?;
        Ok(true)
    }

    /// Trigger lazy embedded loading when a qualified symbol's namespace is lazy.
    pub(crate) fn maybe_load_lazy_for_symbol(&mut self, sym: AtomId) -> Result<bool, String> {
        let name = atom_name(sym);
        let Some((raw_prefix, _)) = name.split_once('/') else {
            return Ok(false);
        };
        let prefix = raw_prefix.strip_prefix("Elixir.").unwrap_or(raw_prefix);
        let target_ns = {
            let w = self.world.read().unwrap();
            w.ns_aliases
                .get(&self.current_ns)
                .and_then(|al| al.get(prefix))
                .cloned()
                .unwrap_or_else(|| prefix.to_string())
        };
        self.maybe_load_lazy_embedded(&target_ns)
    }

    /// Boot `runtime/bootstrap/core.ec` (falling back to the embedded copy when no repo
    /// checkout is present) + modular `runtime/bootstrap/compat/host/*.ec` into this runtime.
    pub fn boot_standard_env(&mut self, core_bl_path: &std::path::Path) -> Result<(), String> {
        let saved_ns = self.current_ns.clone();
        self.set_current_ns("core".to_string());
        let core_owned = if core_bl_path.is_file() {
            Some(crate::literate::load_source_bytes(core_bl_path)?)
        } else {
            None
        };
        let core_bytes: &[u8] = core_owned.as_deref().unwrap_or(EMBEDDED_CORE_BL);
        {
            let mut ra = ReaderArena::new();
            let forms = Reader::read_all(core_bytes, &mut ra).map_err(|e| e.msg)?;
            let env = EnvFrame::default();
            for fid in &forms {
                let v = Self::form_to_value(core_bytes, &ra, *fid);
                let _ = self.eval_val(&v, &env);
            }
        }
        let compat_owned = std::env::var("ENCHANT_COMPAT_EC")
            .ok()
            .and_then(|p| std::fs::read(&p).ok());
        if let Some(bytes) = compat_owned.as_deref() {
            self.eval_embedded_chunk("ENCHANT_COMPAT_EC", bytes)?;
        } else {
            for &(name, src) in EMBEDDED_COMPAT_MODULES {
                self.eval_embedded_chunk(name, src.as_bytes())?;
            }
        }
        for (name, bytes) in [
            ("ec.core.time", include_bytes!("../../packages/ec/src/core/time.ec").as_slice()),
            ("ec.core.collections.map", include_bytes!("../../packages/ec/src/core/collections/map.ec").as_slice()),
            ("ec.core.numbers", include_bytes!("../../packages/ec/src/core/numbers.ec").as_slice()),
            ("ec.data.bytes", include_bytes!("../../packages/ec/src/data/bytes.ec").as_slice()),
            ("ec.data.codec", include_bytes!("../../packages/ec/src/data/codec.ec").as_slice()),
            ("ec.core.functions", include_bytes!("../../packages/ec/src/core/functions.ec").as_slice()),
            ("ec.system", include_bytes!("../../packages/ec/src/system.ec").as_slice()),
            ("ec.system.process", include_bytes!("../../packages/ec/src/system/process.ec").as_slice()),
            ("ec.system.timer", include_bytes!("../../packages/ec/src/system/timer.ec").as_slice()),
            ("ec.data.sorted", include_bytes!("../../packages/ec/src/data/sorted.ec").as_slice()),
        ] {
            self.eval_embedded_chunk(name, bytes)?;
        }
        self.bump_world_ver();
        self.set_current_ns(saved_ns);
        Ok(())
    }

    pub fn normalize_proto_type_tag(raw: &str) -> String {
        let s = raw.trim_start_matches(':');
        let short = s.rsplit('.').next().unwrap_or(s);
        match short {
            "String" | "string" | "CharSequence" => "string".into(),
            "Long" | "Integer" | "Short" | "Byte" | "BigInt" | "BigInteger" | "int" => "int".into(),
            "Double" | "Float" | "float" => "float".into(),
            "Number" | "number" => "Number".into(),
            "Ratio" | "ratio" => "ratio".into(),
            "BigDecimal" | "decimal" => "decimal".into(),
            "Boolean" | "boolean" => "boolean".into(),
            "Keyword" | "keyword" => "keyword".into(),
            "Symbol" | "symbol" => "symbol".into(),
            "PersistentVector" | "APersistentVector" | "vector" => "vector".into(),
            "PersistentList" | "Cons" | "ISeq" | "ASeq" | "list" => "list".into(),
            "PersistentHashMap" | "PersistentArrayMap" | "APersistentMap" | "IPersistentMap" | "map" => "map".into(),
            "PersistentHashSet" | "APersistentSet" | "IPersistentSet" | "set" => "set".into(),
            "Object" | "default" => "default".into(),
            "nil" => "nil".into(),
            other => other.to_string(),
        }
    }

    pub fn value_type_tag(v: &Value) -> String {
        if let Some(kw) = v.internal_type_tag() {
            return atom_name(kw);
        }
        if v.is_nil() { return "nil".into(); }
        if v.as_bool().is_some() { return "boolean".into(); }
        if v.as_int().is_some() { return "int".into(); }
        if v.as_float().is_some() { return "float".into(); }
        if v.as_atom().is_some() { return "keyword".into(); }
        if v.as_symbol().is_some() { return "symbol".into(); }
        if v.is_short_str() { return "string".into(); }
        if let Some(p) = v.payload_ref() {
            match p {
                HeapPayload::Str { .. } => return "string".into(),
                HeapPayload::Vec(_) => return "vector".into(),
                HeapPayload::Cons(_, _) => return "list".into(),
                HeapPayload::Set(_) | HeapPayload::SortedSet { .. } => return "set".into(),
                HeapPayload::BigInt(_) => return "int".into(),
                HeapPayload::Ratio(_) => return "ratio".into(),
                HeapPayload::Decimal(_) => return "decimal".into(),
                HeapPayload::ChampMap(_)
                | HeapPayload::ShapeMap { .. }
                | HeapPayload::SortedMap { .. } => {
                    let t = v.map_get(&Value::keyword("__type"));
                    if let Some(kw) = t.as_atom() {
                        return atom_name(kw);
                    }
                    return "map".into();
                }
                _ => {}
            }
        }
        "default".into()
    }

    pub fn load_namespace_file(
        &mut self,
        ns_name: &str,
        alias: Option<&str>,
        refers: &[String],
        refer_all: bool,
    ) -> Result<(), String> {
        let already = self.world.read().unwrap().loaded_ns.contains(ns_name);
        let saved_ns = self.current_ns.clone();
        if !already {
            // Embedded compat adapters (e.g. `live.app`, `web`, `Plug.Conn`) resolve before disk.
            if LAZY_BEAM_COMPAT_NS.binary_search(&ns_name.strip_prefix("Elixir.").unwrap_or(ns_name)).is_ok() {
                let _ = self.maybe_load_lazy_embedded(ns_name)?;
            }
            let path_opt = loop {
                if self.world.read().unwrap().loaded_ns.contains(ns_name) {
                    break None;
                }
                if let Some(p) = self.find_ns_source_path(ns_name) {
                    break Some(p);
                }
                if self.maybe_load_lazy_embedded(ns_name)? {
                    break None;
                }
                if self.condition_hook.is_some() && self.try_depth == 0 {
                    let msg = format!("require: namespace `{}` not found in load_paths", ns_name);
                    let cond = Value::empty_map()
                        .map_assoc(Value::keyword("type"), Value::keyword("ec/missing-ns"))
                        .map_assoc(Value::keyword("ns"), Value::string(ns_name))
                        .map_assoc(Value::keyword("message"), Value::string(&msg));
                    match self.signal_eval_condition(cond)? {
                        HookAction::Retry => continue,
                        HookAction::UseValue(_) => break None,
                        HookAction::Abort => return Err("aborted".into()),
                        HookAction::Decline | HookAction::RetryWithArgs(_) | HookAction::RestartFrame { .. } => {
                            return Err(msg);
                        }
                    }
                }
                return Err(format!("require: namespace `{}` not found in load_paths", ns_name));
            };
            if let Some(path) = path_opt {
                let src = crate::literate::load_source_bytes(&path)?;
                let mut ra = ReaderArena::new();
                let forms = Reader::read_all(&src, &mut ra).map_err(|e| format!("{}: {}", path.display(), e.msg))?;
                {
                    let mut w = self.world.write().unwrap();
                    w.loaded_ns.insert(ns_name.to_string());
                    w.ns_paths.insert(ns_name.to_string(), path.clone());
                }
                let line_starts = compute_line_starts(&src);
                let rel_src = std::env::current_dir()
                    .ok()
                    .and_then(|cwd| path.strip_prefix(&cwd).ok().map(|p| p.to_string_lossy().to_string()))
                    .unwrap_or_else(|| path.to_string_lossy().to_string());
                let saved_file = self.current_source_file.replace(rel_src.clone());
                let saved_line = self.current_source_line;
                let saved_form_src = self.current_form_source.take();
                self.set_current_ns(ns_name.to_string());
                let env = EnvFrame::default();
                for fid in &forms {
                    let sp = ra.spans[fid.0 as usize];
                    let start = sp.start as usize;
                    let end = (sp.start + sp.len) as usize;
                    self.current_source_line = Some(offset_to_line(&line_starts, start) as u32);
                    self.current_form_source = src
                        .get(start..end)
                        .and_then(|b| std::str::from_utf8(b).ok())
                        .map(|s| s.to_string());
                    if let Err(e) = self.form_to_value_rt(&src, &ra, *fid)
                        .and_then(|v| self.eval_val(&v, &env)) {
                        self.current_source_file = saved_file;
                        self.current_source_line = saved_line;
                        self.current_form_source = saved_form_src;
                        self.set_current_ns(saved_ns);
                        let mut world = self.world.write().unwrap();
                        world.loaded_ns.remove(ns_name);
                        world.ns_paths.remove(ns_name);
                        return Err(e);
                    }
                }
                if let Ok(key) = path.canonicalize() {
                    self.world.write().unwrap().loaded_sources.insert(key, String::from_utf8_lossy(&src).into());
                }
                self.current_source_file = saved_file;
                self.current_source_line = saved_line;
                self.current_form_source = saved_form_src;
            }
        }
        self.set_current_ns(saved_ns.clone());
        let mut w = self.world.write().unwrap();
        if let Some(al) = alias {
            w.ns_aliases
                .entry(saved_ns.clone())
                .or_default()
                .insert(al.to_string(), ns_name.to_string());
        }
        if refer_all {
            let mut keys: Vec<AtomId> = w
                .ns_vars
                .get(ns_name)
                .map(|m| m.keys().copied().collect())
                .unwrap_or_default();
            if let Some(ms) = w.ns_macros.get(ns_name) {
                for &k in ms.keys() {
                    keys.push(k);
                }
            }
            if let Some(sub_refers) = w.ns_refers.get(ns_name) {
                for &k in sub_refers.keys() {
                    keys.push(k);
                }
            }
            let rm = w.ns_refers.entry(saved_ns.clone()).or_default();
            for k in keys {
                rm.insert(k, ns_name.to_string());
            }
        } else {
            let rm = w.ns_refers.entry(saved_ns).or_default();
            for r in refers {
                rm.insert(intern_atom(r), ns_name.to_string());
            }
        }
        drop(w);
        self.bump_world_ver_lazy_aware(false);
        Ok(())
    }

    fn apply_require_specs(
        &mut self,
        specs: &[Value],
        eval_each: bool,
        default_refer_all: bool,
        env: &EnvFrame,
    ) -> Result<(), String> {
        for raw_spec in specs {
            let spec = if eval_each {
                self.eval_val(raw_spec, env)?
            } else {
                raw_spec.clone()
            };
            let items = as_vec_items(&spec)
                .or_else(|| as_list_items(&spec))
                .unwrap_or_else(|| vec![spec.clone()]);
            if items.is_empty() {
                continue;
            }
            let Some(ns_sym) = items[0].as_symbol() else {
                continue;
            };
            let base_name = atom_name(ns_sym);
            // Prefix list form: (clojure [string :as s] [set :as set]) or [clojure string set]
            let is_prefix_list = items.len() > 1
                && items[1..].iter().all(|it| {
                    it.as_symbol().is_some()
                        || as_vec_items(it).is_some()
                        || as_list_items(it).is_some()
                });
            if is_prefix_list {
                for sub in &items[1..] {
                    let sub_items = as_vec_items(sub)
                        .or_else(|| as_list_items(sub))
                        .unwrap_or_else(|| vec![sub.clone()]);
                    if let Some(sub_sym) = sub_items.first().and_then(|v| v.as_symbol()) {
                        let full_ns = format!("{}.{}", base_name, atom_name(sub_sym));
                        let mut expanded = Vec::with_capacity(sub_items.len());
                        expanded.push(Value::symbol(&full_ns));
                        expanded.extend_from_slice(&sub_items[1..]);
                        self.apply_require_specs(
                            &[Value::vec(expanded)],
                            false,
                            default_refer_all,
                            env,
                        )?;
                    }
                }
                continue;
            }
            let mut alias_opt: Option<String> = None;
            let mut refers: Vec<String> = Vec::new();
            let mut refer_all = default_refer_all;
            let mut explicit_refers = false;
            let mut idx = 1;
            while idx + 1 < items.len() {
                if let Some(kw) = items[idx].as_atom() {
                    let kn = atom_name(kw);
                    if kn == "as" || kn == "as-alias" {
                        alias_opt = items[idx + 1].as_symbol().map(atom_name);
                    } else if matches!(kn.as_str(), "refer" | "refer-macros" | "only") {
                        explicit_refers = true;
                        if items[idx + 1].as_atom().map(atom_name).as_deref() == Some("all") {
                            refer_all = true;
                        } else if let Some(rv) = as_vec_items(&items[idx + 1])
                            .or_else(|| as_list_items(&items[idx + 1]))
                        {
                            for r in rv {
                                if let Some(rs) = r.as_symbol() {
                                    refers.push(atom_name(rs));
                                }
                            }
                        }
                    }
                }
                idx += 2;
            }
            if default_refer_all && explicit_refers && !refers.is_empty() {
                refer_all = false;
            }
            self.load_namespace_file(&base_name, alias_opt.as_deref(), &refers, refer_all)?;
        }
        Ok(())
    }

    fn parse_single_form(&self, src: &[u8]) -> Result<Value, String> {
        let mut ra = ReaderArena::new();
        let forms = Reader::read_all(src, &mut ra).map_err(|e| e.msg)?;
        Ok(Self::form_to_value(src, &ra, forms[0]))
    }

    pub fn gensym(&mut self, prefix: &str) -> Value {
        self.gensym_id += 1;
        Value::symbol(&format!("{}__{}__auto", prefix, self.gensym_id))
    }

    /// Convert a flat ReaderArena form into an 8-byte NaN-boxed Value (incl. BigInt & Decimal!).
    fn normalize_reader_meta(meta_val: Value) -> Value {
        if meta_val.is_map_like() {
            meta_val
        } else if meta_val.as_atom().is_some() {
            Value::empty_map().map_assoc(meta_val, Value::bool(true))
        } else if meta_val.as_symbol().is_some() || meta_val.as_str_owned().is_some() {
            Value::empty_map().map_assoc(Value::keyword("tag"), meta_val)
        } else {
            meta_val
        }
    }

    fn attach_reader_meta(target_val: Value, raw_meta: Value) -> Value {
        let outer = Self::normalize_reader_meta(raw_meta);
        let existing = target_val.meta();
        let merged = if existing.is_map_like() && outer.is_map_like() {
            let mut m = existing;
            for (k, v) in outer.map_entries() {
                m = m.map_assoc(k, v);
            }
            m
        } else {
            outer
        };
        if target_val.can_have_meta() && (merged.is_nil() || merged.is_map_like()) {
            target_val.with_meta(merged)
        } else {
            target_val
        }
    }

    fn apply_namespaced_map(tag_ns: &str, m: Value) -> Value {
        if !m.is_map_like() {
            return m;
        }
        let mut out = Value::empty_map();
        for (k, v) in m.map_entries() {
            let nk = if let Some(a) = k.as_atom() {
                let s = atom_name(a);
                if let Some(rest) = s.strip_prefix("_/") {
                    Value::keyword(rest)
                } else if !s.contains('/') {
                    Value::keyword(&format!("{}/{}", tag_ns, s))
                } else {
                    k
                }
            } else if let Some(sym) = k.as_symbol() {
                let s = atom_name(sym);
                if let Some(rest) = s.strip_prefix("_/") {
                    Value::symbol(rest)
                } else if !s.contains('/') {
                    Value::symbol(&format!("{}/{}", tag_ns, s))
                } else {
                    k
                }
            } else {
                k
            };
            out = out.map_assoc(nk, v);
        }
        let meta = m.meta();
        if meta.is_nil() { out } else { out.with_meta(meta) }
    }

    pub fn form_to_value(src: &[u8], arena: &ReaderArena, fid: FormId) -> Value {
        match arena.forms[fid.0 as usize] {
            FormKind::Meta { meta, target } => {
                let target_val = Self::form_to_value(src, arena, target);
                let meta_val = Self::form_to_value(src, arena, meta);
                Self::attach_reader_meta(target_val, meta_val)
            }
            FormKind::Nil => Value::nil(),
            FormKind::Bool(b) => Value::bool(b),
            FormKind::Int(n) => Value::int(n),
            FormKind::Float(f) => Value::float(f),
            FormKind::Char(c) => Value::int(c as i64),
            FormKind::BigNum(r) => {
                let s = arena.slice_str(src, r);
                if s.ends_with('M') {
                    Decimal::parse(s)
                        .map(Value::decimal)
                        .unwrap_or_else(|_| Value::string(s))
                } else if s.ends_with('N') {
                    BigInt::parse_decimal(s)
                        .map(Value::bigint_explicit)
                        .unwrap_or_else(|_| Value::string(s))
                } else if s.contains('/') {
                    Ratio::parse(s)
                        .map(Value::ratio)
                        .unwrap_or_else(|_| Value::string(s))
                } else if let Some(hex) = s
                    .strip_prefix("0x")
                    .or_else(|| s.strip_prefix("0X"))
                    .or_else(|| s.strip_prefix("+0x"))
                    .or_else(|| s.strip_prefix("+0X"))
                {
                    BigInt::parse_radix(hex, 16)
                        .map(Value::bigint)
                        .unwrap_or_else(|_| Value::string(s))
                } else if let Some(hex) = s.strip_prefix("-0x").or_else(|| s.strip_prefix("-0X")) {
                    BigInt::parse_radix(hex, 16)
                        .map(|b| Value::bigint(b.negate()))
                        .unwrap_or_else(|_| Value::string(s))
                } else {
                    BigInt::parse_decimal(s)
                        .map(Value::bigint)
                        .unwrap_or_else(|_| Value::string(s))
                }
            }
            FormKind::Str(r) => Value::string(arena.slice_str(src, r)),
            FormKind::Regex(r) => Value::regex(arena.slice_str(src, r)),
            FormKind::Keyword(r) => Value::keyword(arena.slice_str(src, r)),
            FormKind::Symbol(r) => Value::symbol(arena.slice_str(src, r)),
            FormKind::List { start, len } => {
                let items: Vec<Value> = arena
                    .child_slice(start, len)
                    .iter()
                    .map(|&c| Self::form_to_value(src, arena, c))
                    .collect();
                Value::list_from_slice(&items)
            }
            FormKind::Vector { start, len } => {
                let children = arena.child_slice(start, len);
                let items: Vec<Value> = children
                    .iter()
                    .map(|&c| Self::form_to_value(src, arena, c))
                    .collect();
                Value::vec(items)
            }
            FormKind::Map { start, len } => {
                let items = arena.child_slice(start, len);
                let mut m = Value::empty_map();
                let mut i = 0;
                while i + 1 < items.len() {
                    let k = Self::form_to_value(src, arena, items[i]);
                    let v = Self::form_to_value(src, arena, items[i + 1]);
                    m = m.map_assoc(k, v);
                    i += 2;
                }
                m
            }
            FormKind::Set { start, len } => {
                let items: Vec<Value> = arena
                    .child_slice(start, len)
                    .iter()
                    .map(|&c| Self::form_to_value(src, arena, c))
                    .collect();
                Value::set(items)
            }
            FormKind::Tagged { tag, payload } => {
                let payload_val = Self::form_to_value(src, arena, payload);
                let span_start = arena.spans[fid.0 as usize].start as usize;
                let tag_str = arena.slice_str(src, tag);
                if src.get(span_start + 1) == Some(&b':') {
                    Self::apply_namespaced_map(tag_str, payload_val)
                } else if tag_str == "uuid" {
                    if let Some(s) = payload_val.as_str_owned() {
                        let mut m = Value::empty_map();
                        m = m.map_assoc(Value::keyword("__type"), Value::keyword("uuid"));
                        m = m.map_assoc(Value::keyword("value"), Value::string(&s));
                        m
                    } else {
                        payload_val
                    }
                } else {
                    payload_val
                }
            }
        }
    }

    fn dispatch_tagged_literal(&mut self, tag_str: &str, payload_val: Value) -> Result<Value, String> {
        let tag_sym = Value::symbol(tag_str);
        // 1. Check *data-readers*
        let dr_sym = intern_atom("*data-readers*");
        if let Some(readers) = self.resolve_symbol(dr_sym) {
            if readers.is_map_like() && readers.map_contains_key(&tag_sym) {
                let rfn = readers.map_get(&tag_sym);
                return self.apply_value(&rfn, &[payload_val]);
            }
        }
        // 2. Check default-data-readers
        let ddr_sym = intern_atom("default-data-readers");
        if let Some(readers) = self.resolve_symbol(ddr_sym) {
            if readers.is_map_like() && readers.map_contains_key(&tag_sym) {
                let rfn = readers.map_get(&tag_sym);
                return self.apply_value(&rfn, &[payload_val]);
            }
        }
        // 3. Check *default-data-reader-fn*
        let ddrf_sym = intern_atom("*default-data-reader-fn*");
        if let Some(default_fn) = self.resolve_symbol(ddrf_sym) {
            if !default_fn.is_nil() {
                return self.apply_value(&default_fn, &[tag_sym, payload_val]);
            }
        }
        // 4. Bootstrap fallback for #uuid before compat.ec finishes loading
        if tag_str == "uuid" {
            if let Some(s) = payload_val.as_str_owned() {
                let mut m = Value::empty_map();
                m = m.map_assoc(Value::keyword("__type"), Value::keyword("uuid"));
                m = m.map_assoc(Value::keyword("value"), Value::string(&s));
                return Ok(m);
            }
        }
        Err(format!("No reader function for tag {}", tag_str))
    }

    pub fn form_to_value_rt(
        &mut self,
        src: &[u8],
        arena: &ReaderArena,
        fid: FormId,
    ) -> Result<Value, String> {
        match arena.forms[fid.0 as usize] {
            FormKind::Meta { meta, target } => {
                let target_val = self.form_to_value_rt(src, arena, target)?;
                let meta_val = self.form_to_value_rt(src, arena, meta)?;
                Ok(Self::attach_reader_meta(target_val, meta_val))
            }
            FormKind::List { start, len } => {
                let children: Vec<FormId> = arena.child_slice(start, len).to_vec();
                let mut items = Vec::with_capacity(children.len());
                for c in children {
                    items.push(self.form_to_value_rt(src, arena, c)?);
                }
                Ok(Value::list_from_slice(&items))
            }
            FormKind::Vector { start, len } => {
                let children: Vec<FormId> = arena.child_slice(start, len).to_vec();
                let mut items = Vec::with_capacity(children.len());
                for &c in &children {
                    items.push(self.form_to_value_rt(src, arena, c)?);
                }
                Ok(Value::vec(items))
            }
            FormKind::Map { start, len } => {
                let items: Vec<FormId> = arena.child_slice(start, len).to_vec();
                let mut m = Value::empty_map();
                let mut i = 0;
                while i + 1 < items.len() {
                    let k = self.form_to_value_rt(src, arena, items[i])?;
                    let v = self.form_to_value_rt(src, arena, items[i + 1])?;
                    m = m.map_assoc(k, v);
                    i += 2;
                }
                Ok(m)
            }
            FormKind::Set { start, len } => {
                let children: Vec<FormId> = arena.child_slice(start, len).to_vec();
                let mut items = Vec::with_capacity(children.len());
                for c in children {
                    items.push(self.form_to_value_rt(src, arena, c)?);
                }
                Ok(Value::set(items))
            }
            FormKind::Keyword(r) => {
                let span_start = arena.spans[fid.0 as usize].start as usize;
                let s = arena.slice_str(src, r);
                if src.get(span_start) == Some(&b':') && src.get(span_start + 1) == Some(&b':') {
                    if let Some((alias, short)) = s.split_once('/') {
                        let resolved_ns = self
                            .world
                            .read()
                            .unwrap()
                            .ns_aliases
                            .get(&self.current_ns)
                            .and_then(|m| m.get(alias))
                            .cloned();
                        match resolved_ns {
                            Some(ns) => Ok(Value::keyword(&format!("{}/{}", ns, short))),
                            None => Err(format!("Invalid token: ::{}/{}", alias, short)),
                        }
                    } else {
                        Ok(Value::keyword(&format!("{}/{}", self.current_ns, s)))
                    }
                } else {
                    Ok(Value::keyword(s))
                }
            }
            FormKind::Tagged { tag, payload } => {
                let payload_val = self.form_to_value_rt(src, arena, payload)?;
                let span_start = arena.spans[fid.0 as usize].start as usize;
                let tag_str = arena.slice_str(src, tag);
                if src.get(span_start + 1) == Some(&b':') {
                    let ns_resolved = if tag_str == ":" {
                        self.current_ns.clone()
                    } else if let Some(alias) = tag_str.strip_prefix(':') {
                        let resolved = self
                            .world
                            .read()
                            .unwrap()
                            .ns_aliases
                            .get(&self.current_ns)
                            .and_then(|m| m.get(alias))
                            .cloned();
                        match resolved {
                            Some(ns) => ns,
                            None => return Err(format!("Unknown namespace alias in map literal: {}", alias)),
                        }
                    } else {
                        tag_str.to_string()
                    };
                    Ok(Self::apply_namespaced_map(&ns_resolved, payload_val))
                } else {
                    self.dispatch_tagged_literal(tag_str, payload_val)
                }
            }
            _ => Ok(Self::form_to_value(src, arena, fid)),
        }
    }

    pub fn value_to_form(val: &Value, arena: &mut ReaderArena, span: Span) -> FormId {
        if val.is_nil() {
            return arena.push_form(FormKind::Nil, span);
        }
        if let Some(b) = val.as_bool() {
            return arena.push_form(FormKind::Bool(b), span);
        }
        if let Some(n) = val.as_int() {
            return arena.push_form(FormKind::Int(n), span);
        }
        if let Some(f) = val.as_float() {
            return arena.push_form(FormKind::Float(f), span);
        }
        if val.is_empty_list() {
            return arena.push_form(FormKind::List { start: 0, len: 0 }, span);
        }
        if let Some(a) = val.as_atom() {
            let name = atom_name(a);
            let r = arena.push_extra_str(name.as_bytes());
            return arena.push_form(FormKind::Keyword(r), span);
        }
        if let Some(s) = val.as_symbol() {
            let name = atom_name(s);
            let r = arena.push_extra_str(name.as_bytes());
            return arena.push_form(FormKind::Symbol(r), span);
        }
        if let Some(s) = val.as_str_owned() {
            let r = arena.push_extra_str(s.as_bytes());
            return arena.push_form(FormKind::Str(r), span);
        }
        if let Some(h) = val.as_heap() {
            match &h.payload {
                HeapPayload::Cons(_, _) => {
                    let elems = list_to_vec(val);
                    let fids: Vec<FormId> = elems
                        .iter()
                        .map(|e| Self::value_to_form(e, arena, span))
                        .collect();
                    let (cs, cl) = arena.push_children(&fids);
                    return arena.push_form(FormKind::List { start: cs, len: cl }, span);
                }
                HeapPayload::Vec(xs) => {
                    let fids: Vec<FormId> = xs
                        .iter()
                        .map(|e| Self::value_to_form(e, arena, span))
                        .collect();
                    let (cs, cl) = arena.push_children(&fids);
                    return arena.push_form(FormKind::Vector { start: cs, len: cl }, span);
                }
                HeapPayload::ChampMap(_) | HeapPayload::ShapeMap { .. } => {
                    let pairs = val.map_entries();
                    let mut fids = Vec::with_capacity(pairs.len() * 2);
                    for (k, v) in pairs {
                        fids.push(Self::value_to_form(&k, arena, span));
                        fids.push(Self::value_to_form(&v, arena, span));
                    }
                    let (cs, cl) = arena.push_children(&fids);
                    return arena.push_form(FormKind::Map { start: cs, len: cl }, span);
                }
                _ => {}
            }
        }
        arena.push_form(FormKind::Nil, span)
    }

    pub fn expand_unit_macros(
        &mut self,
        src: &[u8],
        arena: &mut ReaderArena,
        top_forms: &[FormId],
    ) -> Result<Vec<FormId>, String> {
        let mut out = Vec::with_capacity(top_forms.len());
        let env = EnvFrame::default();
        for &fid in top_forms {
            let val = Self::form_to_value(src, arena, fid);
            let span = arena.spans[fid.0 as usize];
            if is_list_head(&val, "defmacro") {
                self.eval_val(&val, &env)?;
                continue;
            }
            if is_list_head(&val, "defn") || is_list_head(&val, "defn-") || is_list_head(&val, "def")
            {
                let expanded = self.macroexpand_all(&val)?;
                let _ = self.eval_val(&expanded, &env);
                out.push(Self::value_to_form(&expanded, arena, span));
            } else {
                let expanded = self.macroexpand_all(&val)?;
                out.push(Self::value_to_form(&expanded, arena, span));
            }
        }
        Ok(out)
    }

    pub fn macroexpand_all(&mut self, val: &Value) -> Result<Value, String> {
        if is_list_head(val, "quote") || is_list_head(val, "syntax-quote") {
            return Ok(val.clone());
        }
        let mut cur = val.clone();
        let mut depth = 0usize;
        while depth < 64 {
            depth += 1;
            if let Some(items) = as_list_items(&cur) {
                if !items.is_empty() {
                    if let Some(sym) = items[0].as_symbol() {
                        if let Some(mf) = self.resolve_macro(sym) {
                            self.macro_expansions += 1;
                            cur = self.call_user_fn(&mf, &items[1..])?;
                            continue;
                        }
                    }
                }
            }
            break;
        }
        if let Some(items) = as_list_items(&cur) {
            if !items.is_empty() && !is_list_head(&cur, "quote") && !is_list_head(&cur, "syntax-quote") {
                let mut new_items = Vec::with_capacity(items.len());
                for item in &items {
                    new_items.push(self.macroexpand_all(item)?);
                }
                return Ok(Value::list_from_slice(&new_items));
            }
        } else if let Some(h) = cur.as_heap() {
            if let HeapPayload::Vec(xs) = &h.payload {
                let mut out = Vec::with_capacity(xs.len());
                for x in xs {
                    out.push(self.macroexpand_all(x)?);
                }
                return Ok(Value::vec(out));
            }
            // Map and set literals hold code too: `{:v (->> xs (sort-by :id))}`.
            // Leaving them unexpanded made compiled code call macros as functions.
            // Rebuild only when an element actually expanded: maps also carry
            // runtime structure (fixed-layout shapes, function clause tables)
            // that a rebuild would change.
            if matches!(h.payload, HeapPayload::Set(_)) {
                let elems = cur.set_elems();
                let mut out = Vec::with_capacity(elems.len());
                let mut changed = false;
                for x in &elems {
                    let e = self.macroexpand_all(x)?;
                    changed |= !e.identical(x);
                    out.push(e);
                }
                return Ok(if changed { Value::set(out) } else { cur.clone() });
            }
            if cur.is_map_like() && !cur.is_sorted() {
                let entries = cur.map_entries();
                let mut expanded = Vec::with_capacity(entries.len());
                let mut changed = false;
                for (k, v) in &entries {
                    let (ek, ev) = (self.macroexpand_all(k)?, self.macroexpand_all(v)?);
                    changed |= !ek.identical(k) || !ev.identical(v);
                    expanded.push((ek, ev));
                }
                if !changed {
                    return Ok(cur.clone());
                }
                let mut m = Value::empty_map();
                for (k, v) in expanded {
                    m = m.map_assoc(k, v);
                }
                return Ok(m);
            }
        }
        Ok(cur)
    }

    fn extract_arglists_value(uf: &UserFn) -> Value {
        let mut lists = Vec::with_capacity(uf.clauses.len());
        for cl in &uf.clauses {
            let mut ps = cl.params.clone();
            if let Some(ref v) = cl.variadic {
                ps.push(Value::symbol("&"));
                ps.push(v.clone());
            }
            lists.push(Value::vec(ps));
        }
        Value::vec(lists)
    }

    fn record_var_meta(
        &mut self,
        sym: AtomId,
        doc: Option<String>,
        arglists: Option<Value>,
        extra_meta: Option<Value>,
        is_macro: bool,
        is_private: bool,
    ) {
        let mut m = Value::empty_map();
        if let Some(em) = extra_meta {
            if matches!(
                em.as_heap().map(|h| &h.payload),
                Some(HeapPayload::ChampMap(_) | HeapPayload::ShapeMap { .. })
            ) {
                for (k, v) in em.map_entries() {
                    m = m.map_assoc(k, v);
                }
            }
        }
        m = m.map_assoc(Value::keyword("name"), Value::sym_id(sym));
        m = m.map_assoc(Value::keyword("ns"), Value::string(&self.current_ns));
        if let Some(d) = doc {
            m = m.map_assoc(Value::keyword("doc"), Value::string(&d));
        }
        if let Some(al) = arglists {
            m = m.map_assoc(Value::keyword("arglists"), al);
        }
        if is_macro {
            m = m.map_assoc(Value::keyword("macro"), Value::bool(true));
        }
        if is_private {
            m = m.map_assoc(Value::keyword("private"), Value::bool(true));
        }
        if let Some(ref f) = self.current_source_file {
            m = m.map_assoc(Value::keyword("file"), Value::string(f));
            m = m.map_assoc(Value::keyword("repl?"), Value::bool(false));
        } else {
            m = m.map_assoc(Value::keyword("repl?"), Value::bool(true));
        }
        if let Some(line) = self.current_source_line {
            m = m.map_assoc(Value::keyword("line"), Value::int(line as i64));
        }
        if let Some(ref src) = self.current_form_source {
            m = m.map_assoc(Value::keyword("source"), Value::string(src));
        }
        self.world
            .write()
            .unwrap()
            .repl_var_meta
            .insert((self.current_ns.clone(), sym), m);
    }

    pub fn eval_source(&mut self, src: &[u8]) -> Result<Value, String> {
        let mut arena = ReaderArena::new();
        let forms = Reader::read_all(src, &mut arena).map_err(|e| e.msg)?;
        let line_starts = compute_line_starts(src);
        let saved_line = self.current_source_line;
        let saved_form_src = self.current_form_source.take();
        let env = EnvFrame::default();
        let mut last = Value::nil();
        for fid in forms {
            let sp = arena.spans[fid.0 as usize];
            let start = sp.start as usize;
            let end = (sp.start + sp.len) as usize;
            self.current_source_line = Some(offset_to_line(&line_starts, start) as u32);
            self.current_form_source = src
                .get(start..end)
                .and_then(|b| std::str::from_utf8(b).ok())
                .map(|s| s.to_string());
            let v = match self.form_to_value_rt(src, &arena, fid) {
                Ok(val) => val,
                Err(e) => {
                    self.current_source_line = saved_line;
                    self.current_form_source = saved_form_src;
                    return Err(e);
                }
            };
            let res = if is_list_head(&v, "defmacro") {
                self.eval_val(&v, &env)
            } else {
                match self.macroexpand_all(&v) {
                    Ok(exp) => self.eval_val(&exp, &env),
                    Err(e) => Err(e),
                }
            };
            match res {
                Ok(val) => last = val,
                Err(e) => {
                    self.current_source_line = saved_line;
                    self.current_form_source = saved_form_src;
                    return Err(e);
                }
            }
        }
        self.current_source_line = saved_line;
        self.current_form_source = saved_form_src;
        Ok(last)
    }

    /// Force a LazySeq cell one step (memoized in place via Arc<Mutex<LazyState>>!).
    pub fn force_lazy(&mut self, val: &Value) -> Result<Value, String> {
        let mut cur = val.clone();
        loop {
            let thunk_val = if let Some(h) = cur.as_heap() {
                if let HeapPayload::LazySeq(cell) = &h.payload {
                    let mut g = cell.lock().unwrap();
                    match &*g {
                        LazyState::Realized(v) => {
                            let realized = v.clone();
                            drop(g);
                            cur = realized;
                            continue;
                        }
                        LazyState::Realizing => {
                            drop(g);
                            return Err("lazy-seq: re-entrant realization cycle detected".into());
                        }
                        LazyState::Thunk(_) => {
                            let prev = std::mem::replace(&mut *g, LazyState::Realizing);
                            if let LazyState::Thunk(tv) = prev {
                                Some((Arc::clone(cell), tv))
                            } else {
                                None
                            }
                        }
                    }
                } else {
                    None
                }
            } else {
                None
            };
            if let Some((cell, tv)) = thunk_val {
                let res = self.apply_value(&tv, &[])?;
                *cell.lock().unwrap() = LazyState::Realized(res.clone());
                cur = res;
            } else {
                return Ok(cur);
            }
        }
    }

    pub fn is_forced_empty(val: &Value) -> bool {
        if val.is_nil() || val.is_empty_list() {
            return true;
        }
        if let Some(s) = val.as_str_owned() {
            return s.is_empty();
        }
        if let Some(p) = val.payload_ref() {
            match p {
                HeapPayload::Vec(xs) => return xs.is_empty(),
                HeapPayload::Tuple(xs) => return xs.is_empty(),
                HeapPayload::Set(n) => return n.count == 0,
                HeapPayload::SortedSet { elems, .. } => return elems.is_empty(),
                HeapPayload::ChampMap(m) => return m.count == 0,
                HeapPayload::ShapeMap { values, .. } => return values.is_empty(),
                HeapPayload::SortedMap { entries, .. } => return entries.is_empty(),
                HeapPayload::Bytes { len, .. } | HeapPayload::Str { len, .. } => return *len == 0,
                _ => {}
            }
        }
        false
    }

    pub fn seq_first(&mut self, val: &Value) -> Result<Value, String> {
        let forced = self.force_lazy(val)?;
        if forced.is_nil() || forced.is_empty_list() {
            return Ok(Value::nil());
        }
        if let Some(p) = forced.payload_ref() {
            match p {
                HeapPayload::Cons(hd, _) => return Ok(hd.clone()),
                HeapPayload::Vec(xs) => return Ok(xs.first().cloned().unwrap_or_else(Value::nil)),
                HeapPayload::Set(_) | HeapPayload::SortedSet { .. } => {
                    return Ok(forced.set_elems().into_iter().next().unwrap_or_else(Value::nil));
                }
                HeapPayload::Tuple(xs) => return Ok(xs.first().cloned().unwrap_or_else(Value::nil)),
                HeapPayload::ChampMap(_)
                | HeapPayload::ShapeMap { .. }
                | HeapPayload::SortedMap { .. } => {
                    let entries = forced.map_entries();
                    return Ok(entries
                        .into_iter()
                        .next()
                        .map(|(k, v)| Value::vec(vec![k, v]))
                        .unwrap_or_else(Value::nil));
                }
                _ => {}
            }
        }
        if let Some(st) = forced.as_str_owned() {
            return Ok(st
                .chars()
                .next()
                .map(|c| Value::string(&c.to_string()))
                .unwrap_or_else(Value::nil));
        }
        Ok(Value::nil())
    }

    pub fn seq_rest(&mut self, val: &Value) -> Result<Value, String> {
        let forced = self.force_lazy(val)?;
        if forced.is_nil() || forced.is_empty_list() {
            return Ok(Value::empty_list());
        }
        if let Some(p) = forced.payload_ref() {
            match p {
                HeapPayload::Cons(_, tl) => return Ok(tl.clone()),
                HeapPayload::Vec(xs) => {
                    return Ok(if xs.len() <= 1 { Value::empty_list() } else { Value::list_from_slice(&xs[1..]) });
                }
                HeapPayload::Set(_) | HeapPayload::SortedSet { .. } => {
                    let xs = forced.set_elems();
                    return Ok(if xs.len() <= 1 { Value::empty_list() } else { Value::list_from_slice(&xs[1..]) });
                }
                HeapPayload::Tuple(xs) => {
                    return Ok(if xs.len() <= 1 { Value::empty_list() } else { Value::list_from_slice(&xs[1..]) });
                }
                HeapPayload::ChampMap(_)
                | HeapPayload::ShapeMap { .. }
                | HeapPayload::SortedMap { .. } => {
                    let entries = forced.map_entries();
                    if entries.len() <= 1 {
                        return Ok(Value::empty_list());
                    }
                    let rest_vecs: Vec<Value> = entries
                        .into_iter()
                        .skip(1)
                        .map(|(k, v)| Value::vec(vec![k, v]))
                        .collect();
                    return Ok(Value::list_from_slice(&rest_vecs));
                }
                _ => {}
            }
        }
        if let Some(st) = forced.as_str_owned() {
            let mut ch = st.chars();
            let _ = ch.next();
            let items: Vec<Value> = ch.map(|c| Value::string(&c.to_string())).collect();
            return Ok(Value::list_from_slice(&items));
        }
        Ok(Value::empty_list())
    }

    pub fn seq_to_vec_forced(&mut self, val: &Value) -> Result<Vec<Value>, String> {
        let mut out = Vec::new();
        let mut cur = val.clone();
        loop {
            let forced = self.force_lazy(&cur)?;
            if forced.is_nil() || forced.is_empty_list() {
                break;
            }
            if let Some(s) = forced.as_str(&mut [0; 5]) {
                out.extend(s.chars().map(|ch| Value::string(ch.encode_utf8(&mut [0; 4]))));
                break;
            }
            if let Some(p) = forced.payload_ref() {
                match p {
                    HeapPayload::Cons(hd, tl) => {
                        out.push(hd.clone());
                        cur = tl.clone();
                        continue;
                    }
                    HeapPayload::Vec(xs) => {
                        out.extend_from_slice(xs);
                        break;
                    }
                    HeapPayload::Set(_) | HeapPayload::SortedSet { .. } => {
                        out.extend(forced.set_elems());
                        break;
                    }
                    HeapPayload::Tuple(xs) => {
                        out.extend_from_slice(xs);
                        break;
                    }
                    HeapPayload::ChampMap(_)
                    | HeapPayload::ShapeMap { .. }
                    | HeapPayload::SortedMap { .. } => {
                        if forced.map_get(&Value::keyword("__type")) == Value::keyword("eduction") {
                            if let Some(f) = self.resolve_symbol(intern_atom("ec.core.lazy/eduction-seq")) {
                                let eseq = self.apply_value(&f, &[forced])?;
                                out.extend(self.seq_to_vec_forced(&eseq)?);
                                break;
                            }
                        }
                        for (k, v) in forced.map_entries() {
                            out.push(Value::vec(vec![k, v]));
                        }
                        break;
                    }
                    _ => break,
                }
            } else {
                break;
            }
        }
        Ok(out)
    }

    pub fn eval_val(&mut self, form: &Value, env: &EnvFrame) -> Result<Value, String> {
        match self.eval_flow(form, env)? {
            EvalFlow::Val(v) => Ok(v),
            EvalFlow::Recur(_) => Err("recur outside loop/fn".into()),
            EvalFlow::Throw(e) => Err(throw_to_err(e)),
            EvalFlow::TailCall(callee, args) => self.apply_value(&callee, &args),
            EvalFlow::RestartFrame { .. } => Err("unhandled restart-frame".into()),
            EvalFlow::Abort => Err("aborted".into()),
        }
    }

    #[inline]
    fn eval_flow(&mut self, form: &Value, env: &EnvFrame) -> Result<EvalFlow, String> {
        self.eval_flow_tail(form, env, false)
    }

    fn eval_flow_tail(&mut self, form: &Value, env: &EnvFrame, tail: bool) -> Result<EvalFlow, String> {
        self.eval_ticks = self.eval_ticks.wrapping_add(1);
        if (self.eval_ticks & 0xFF) == 0 {
            if let Some(ref flag) = self.interrupt_flag {
                if flag.load(std::sync::atomic::Ordering::Relaxed) {
                    return Err("evaluation_interrupted".into());
                }
            }
            if let Some(lim) = self.fuel_limit {
                if self.eval_ticks > lim {
                    return Err("fuel_budget_exceeded".into());
                }
            }
            if self.self_pid > 1 && crate::host_ec::procs().is_killed(self.self_pid) {
                return Err("killed".into());
            }
        }
        if let Some(sym) = form.as_symbol() {
            if let Some(v) = env.get(sym) {
                return Ok(EvalFlow::Val(v.clone()));
            }
            if let Some(v) = self.resolve_symbol_cached(sym) {
                return Ok(EvalFlow::Val(v));
            }
            if self.maybe_load_lazy_for_symbol(sym)? {
                if let Some(v) = self.resolve_symbol_cached(sym) {
                    return Ok(EvalFlow::Val(v));
                }
            }
            return Ok(EvalFlow::Val(form.clone()));
        }
        if let Some(h) = form.as_heap() {
            match &h.payload {
                HeapPayload::WithMeta(inner, meta_ast) => {
                    let is_coll_or_fn = matches!(
                        inner.payload_ref(),
                        Some(
                            HeapPayload::Vec(_)
                                | HeapPayload::Set(_)
                                | HeapPayload::ChampMap(_)
                                | HeapPayload::ShapeMap { .. }
                                | HeapPayload::SortedMap { .. }
                                | HeapPayload::SortedSet { .. }
                        )
                    ) || is_list_head(inner, "fn") || is_list_head(inner, "fn*");
                    if is_coll_or_fn {
                        let eval_inner = match self.eval_flow(inner, env)? {
                            EvalFlow::Val(v) => v,
                            other => return Ok(other),
                        };
                        let eval_meta = match self.eval_flow(meta_ast, env)? {
                            EvalFlow::Val(v) => v,
                            other => return Ok(other),
                        };
                        if eval_inner.can_have_meta() && (eval_meta.is_nil() || eval_meta.is_map_like()) {
                            return Ok(EvalFlow::Val(eval_inner.with_meta(eval_meta)));
                        }
                        return Ok(EvalFlow::Val(eval_inner));
                    }
                    return self.eval_flow_tail(inner, env, tail);
                }
                HeapPayload::Vec(xs) => {
                    let mut out = Vec::with_capacity(xs.len());
                    for x in xs {
                        match self.eval_flow(x, env)? {
                            EvalFlow::Val(v) => out.push(v),
                            other => return Ok(other),
                        }
                    }
                    return Ok(EvalFlow::Val(Value::vec(out)));
                }
                HeapPayload::Set(_) => {
                    let xs = form.set_elems();
                    let mut out = Vec::with_capacity(xs.len());
                    for x in &xs {
                        match self.eval_flow(x, env)? {
                            EvalFlow::Val(v) => out.push(v),
                            other => return Ok(other),
                        }
                    }
                    return Ok(EvalFlow::Val(Value::set(out)));
                }
                HeapPayload::ChampMap(_) | HeapPayload::ShapeMap { .. } => {
                    let pairs = form.map_entries();
                    let mut m = Value::empty_map();
                    for (k, v) in pairs {
                        let ek = match self.eval_flow(&k, env)? {
                            EvalFlow::Val(x) => x,
                            other => return Ok(other),
                        };
                        let ev = match self.eval_flow(&v, env)? {
                            EvalFlow::Val(x) => x,
                            other => return Ok(other),
                        };
                        m = m.map_assoc(ek, ev);
                    }
                    return Ok(EvalFlow::Val(m));
                }
                HeapPayload::Cons(_, _) => {
                    let items = list_to_vec(form);
                    return self.eval_list_tail(&items, env, tail);
                }
                _ => return Ok(EvalFlow::Val(form.clone())),
            }
        }
        Ok(EvalFlow::Val(form.clone()))
    }

    #[inline]
    fn eval_list(&mut self, items: &[Value], env: &EnvFrame) -> Result<EvalFlow, String> {
        self.eval_list_tail(items, env, false)
    }

    fn eval_list_tail(&mut self, items: &[Value], env: &EnvFrame, tail: bool) -> Result<EvalFlow, String> {
        if items.is_empty() {
            return Ok(EvalFlow::Val(Value::empty_list()));
        }
        let args = &items[1..];
        if let Some(sym) = items[0].as_symbol() {
            if !SpecialAtoms::get().is_special(sym) {
                if !env.contains_key(sym) {
                    if let Some(mf) = self.resolve_macro_cached(sym) {
                        self.macro_expansions += 1;
                        let expanded = self.call_user_fn(&mf, args)?;
                        return self.eval_flow_tail(&expanded, env, tail);
                    }
                }
            } else {
            let head = atom_name(sym);
            match head.as_str() {
                "ns" => {
                    if let Some(ns_sym) = args.first().and_then(|v| v.as_symbol()) {
                        let nm = atom_name(ns_sym);
                        self.set_current_ns(nm.clone());
                        self.world.write().unwrap().loaded_ns.insert(nm);
                    }
                    for clause in &args[1..] {
                        if let Some(citems) = as_list_items(clause) {
                            if let Some(kw) = citems.first().and_then(|v| v.as_atom()) {
                                let kn = atom_name(kw);
                                if kn == "require" || kn == "require-macros" {
                                    self.apply_require_specs(&citems[1..], false, false, env)?;
                                } else if kn == "use" {
                                    self.apply_require_specs(&citems[1..], false, true, env)?;
                                }
                            }
                        }
                    }
                    return Ok(EvalFlow::Val(Value::nil()));
                }
                "__anon_fn__" => {
                    let expanded = reader_fn_forms(args, usize::MAX).expect("unrestricted arity");
                    let uf = self.make_user_fn(None, &expanded, env, false)?;
                    return Ok(EvalFlow::Val(Value::boxed_closure(Arc::new(uf))));
                }
                "receive" => {
                    return self.eval_receive_tail(args, env, tail);
                }
                "comment" | "declare" | "import" => return Ok(EvalFlow::Val(Value::nil())),
                "set!" => {
                    if let Some(val_form) = args.last() {
                        let v = match self.eval_flow(val_form, env)? {
                            EvalFlow::Val(v) => v,
                            other => return Ok(other),
                        };
                        if args.len() == 2 {
                            if let Some(sym) = args[0].as_symbol() {
                                let name = atom_name(sym);
                                // Check active dynamic binding frames first!
                                if !self.dynamic_bindings.is_empty() {
                                    let qsym = self.canonical_var_sym(sym);
                                    for frame in self.dynamic_bindings.iter_mut().rev() {
                                        if frame.contains_key(&sym) {
                                            frame.insert(sym, v.clone());
                                            return Ok(EvalFlow::Val(v));
                                        }
                                        if frame.contains_key(&qsym) {
                                            frame.insert(qsym, v.clone());
                                            return Ok(EvalFlow::Val(v));
                                        }
                                    }
                                }
                                let mut w = self.world.write().unwrap();
                                if let Some((ns_part, short)) = name.split_once('/') {
                                    w.globals.insert(sym, v.clone());
                                    if matches!(ns_part, "core" | "ec.core" | "clojure.core" | "bl.core") {
                                        w.globals.insert(intern_atom(short), v.clone());
                                    } else {
                                        w.ns_vars
                                            .entry(ns_part.to_string())
                                            .or_default()
                                            .insert(intern_atom(short), v.clone());
                                    }
                                } else {
                                    let qsym = intern_atom(&format!("{}/{}", self.current_ns, name));
                                    if w.globals.contains_key(&qsym) {
                                        w.globals.insert(qsym, v.clone());
                                        w.ns_vars
                                            .entry(self.current_ns.clone())
                                            .or_default()
                                            .insert(sym, v.clone());
                                    } else {
                                        w.globals.insert(sym, v.clone());
                                    }
                                }
                                drop(w);
                                self.bump_world_ver();
                            }
                        }
                        return Ok(EvalFlow::Val(v));
                    }
                    return Ok(EvalFlow::Val(Value::nil()));
                }
                "quote" => {
                    return Ok(EvalFlow::Val(args.first().cloned().unwrap_or_else(Value::nil)))
                }
                "var" => {
                    if let Some(target) = args.first() {
                        if let Some(sym) = target.as_symbol() {
                            let qsym = self.canonical_var_sym(sym);
                            let mut vm = Value::empty_map();
                            vm = vm.map_assoc(Value::keyword("__ec_var"), Value::bool(true));
                            return Ok(EvalFlow::Val(Value::sym_id(qsym).with_raw_meta(vm)));
                        }
                        return Ok(EvalFlow::Val(target.clone()));
                    }
                    return Ok(EvalFlow::Val(Value::nil()));
                }
                "syntax-quote" => {
                    let mut auto_map = HashMap::new();
                    let target = args.first().cloned().unwrap_or_else(Value::nil);
                    let res = self.eval_syntax_quote(&target, env, &mut auto_map)?;
                    return Ok(EvalFlow::Val(res));
                }
                "do" => return self.eval_do_tail(args, env, tail),
                "if" => {
                    let t = match self.eval_flow(args.first().ok_or("if missing test")?, env)? {
                        EvalFlow::Val(v) => v,
                        other => return Ok(other),
                    };
                    if t.is_truthy() {
                        return self.eval_flow_tail(args.get(1).ok_or("if missing then")?, env, tail);
                    } else if let Some(el) = args.get(2) {
                        return self.eval_flow_tail(el, env, tail);
                    } else {
                        return Ok(EvalFlow::Val(Value::nil()));
                    }
                }
                "when" => {
                    let t = match self.eval_flow(args.first().ok_or("when missing test")?, env)? {
                        EvalFlow::Val(v) => v,
                        other => return Ok(other),
                    };
                    if t.is_truthy() {
                        return self.eval_do_tail(&args[1..], env, tail);
                    }
                    return Ok(EvalFlow::Val(Value::nil()));
                }
                "when-not" => {
                    let t = match self.eval_flow(args.first().ok_or("when-not")?, env)? {
                        EvalFlow::Val(v) => v,
                        other => return Ok(other),
                    };
                    if !t.is_truthy() {
                        return self.eval_do_tail(&args[1..], env, tail);
                    }
                    return Ok(EvalFlow::Val(Value::nil()));
                }
                "and" => {
                    if args.is_empty() {
                        return Ok(EvalFlow::Val(Value::bool(true)));
                    }
                    for a in &args[..args.len() - 1] {
                        let v = match self.eval_flow(a, env)? {
                            EvalFlow::Val(v) => v,
                            other => return Ok(other),
                        };
                        if !v.is_truthy() {
                            return Ok(EvalFlow::Val(v));
                        }
                    }
                    return self.eval_flow_tail(&args[args.len() - 1], env, tail);
                }
                "or" => {
                    if args.is_empty() {
                        return Ok(EvalFlow::Val(Value::nil()));
                    }
                    for a in &args[..args.len() - 1] {
                        let v = match self.eval_flow(a, env)? {
                            EvalFlow::Val(v) => v,
                            other => return Ok(other),
                        };
                        if v.is_truthy() {
                            return Ok(EvalFlow::Val(v));
                        }
                    }
                    return self.eval_flow_tail(&args[args.len() - 1], env, tail);
                }
                "cond" => {
                    let mut i = 0;
                    while i + 1 < args.len() {
                        let is_else = args[i]
                            .as_atom()
                            .map(|a| atom_name(a) == "else")
                            .unwrap_or(false);
                        let cond_ok = if is_else {
                            true
                        } else {
                            match self.eval_flow(&args[i], env)? {
                                EvalFlow::Val(v) => v.is_truthy(),
                                other => return Ok(other),
                            }
                        };
                        if cond_ok {
                            return self.eval_flow_tail(&args[i + 1], env, tail);
                        }
                        i += 2;
                    }
                    return Ok(EvalFlow::Val(Value::nil()));
                }
                "case" => {
                    if args.is_empty() {
                        return Ok(EvalFlow::Val(Value::nil()));
                    }
                    let subj = match self.eval_flow(&args[0], env)? {
                        EvalFlow::Val(v) => v,
                        other => return Ok(other),
                    };
                    let pairs = &args[1..];
                    let mut i = 0;
                    while i + 1 < pairs.len() {
                        let pat = &pairs[i];
                        let matched = if matches!(pat.payload_ref(), Some(HeapPayload::Cons(_, _))) {
                            let items = self.seq_to_vec_forced(pat)?;
                            let mut hit = false;
                            for item in &items {
                                if self.values_eq(&subj, item)? {
                                    hit = true;
                                    break;
                                }
                            }
                            hit
                        } else {
                            self.values_eq(&subj, pat)?
                        };
                        if matched {
                            return self.eval_flow_tail(&pairs[i + 1], env, tail);
                        }
                        i += 2;
                    }
                    if pairs.len() % 2 == 1 {
                        return self.eval_flow_tail(&pairs[pairs.len() - 1], env, tail);
                    }
                    return Err(format!("IllegalArgumentException: No matching clause: {}", subj));
                }
                "let" | "let*" => {
                    let mut next_env = EnvFrame::child(env, 4);
                    if let Some(bvec) = as_vec_items(&args[0]) {
                        let mut i = 0;
                        while i + 1 < bvec.len() {
                            let v = match self.eval_flow(&bvec[i + 1], &next_env)? {
                                EvalFlow::Val(x) => x,
                                other => return Ok(other),
                            };
                            self.bind_pattern_val(&bvec[i], v, &mut next_env)?;
                            i += 2;
                        }
                    }
                    // If Clojure 1.13 destructuring recorded right-of-& unbound symbols,
                    // verify the body does not reference an unbound right-of-& symbol.
                    if let Some(unbound_set) = next_env.get(intern_atom("__ec_unbound_syms__")).cloned() {
                        if unbound_set.is_set_like() {
                            for body_form in &args[1..] {
                                if let Some(bsym) = body_form.as_symbol() {
                                    if unbound_set.set_contains(body_form)
                                        && next_env.get(bsym).is_none()
                                        && self.resolve_symbol(bsym).is_none()
                                    {
                                        return Err(format!("Unable to resolve symbol: {} in this context", atom_name(bsym)));
                                    }
                                }
                            }
                        }
                    }
                    if self.condition_hook.is_some() && !self.debug_frames.is_empty() {
                        let prev_env = std::mem::replace(
                            &mut self.debug_frames.last_mut().unwrap().env,
                            next_env.clone(),
                        );
                        let r = self.eval_do_tail(&args[1..], &next_env, tail);
                        if let Some(top) = self.debug_frames.last_mut() {
                            top.env = prev_env;
                        }
                        return r;
                    }
                    return self.eval_do_tail(&args[1..], &next_env, tail);
                }
                "if-let" | "when-let" => {
                    let is_if = head == "if-let";
                    if let Some(bvec) = as_vec_items(&args[0]) {
                        if bvec.len() >= 2 {
                            let v = match self.eval_flow(&bvec[1], env)? {
                                EvalFlow::Val(x) => x,
                                other => return Ok(other),
                            };
                            if v.is_truthy() {
                                let mut next_env = EnvFrame::child(env, 2);
                                self.bind_pattern_val(&bvec[0], v, &mut next_env)?;
                                if is_if {
                                    return self.eval_flow_tail(&args[1], &next_env, tail);
                                } else {
                                    return self.eval_do_tail(&args[1..], &next_env, tail);
                                }
                            } else if is_if && args.len() >= 3 {
                                return self.eval_flow_tail(&args[2], env, tail);
                            }
                        }
                    }
                    return Ok(EvalFlow::Val(Value::nil()));
                }
                "loop" => {
                    let mut next_env = EnvFrame::child(env, 4);
                    let mut bind_pats = Vec::new();
                    if let Some(bvec) = as_vec_items(&args[0]) {
                        let mut i = 0;
                        while i + 1 < bvec.len() {
                            let v = match self.eval_flow(&bvec[i + 1], &next_env)? {
                                EvalFlow::Val(x) => x,
                                other => return Ok(other),
                            };
                            self.bind_pattern_val(&bvec[i], v, &mut next_env)?;
                            bind_pats.push(bvec[i].clone());
                            i += 2;
                        }
                    }
                    loop {
                        match self.eval_do_tail(&args[1..], &next_env, tail)? {
                            EvalFlow::Val(v) => return Ok(EvalFlow::Val(v)),
                            EvalFlow::Throw(e) => return Ok(EvalFlow::Throw(e)),
                            EvalFlow::TailCall(c, a) => return Ok(EvalFlow::TailCall(c, a)),
                            EvalFlow::RestartFrame { frame_id, new_args } => {
                                return Ok(EvalFlow::RestartFrame { frame_id, new_args });
                            }
                            EvalFlow::Abort => return Ok(EvalFlow::Abort),
                            EvalFlow::Recur(new_vals) => {
                                for (pat, nv) in bind_pats.iter().zip(new_vals.into_iter()) {
                                    self.bind_pattern_val(pat, nv, &mut next_env)?;
                                }
                            }
                        }
                    }
                }
                "recur" => {
                    let mut rvals = Vec::with_capacity(args.len());
                    for a in args {
                        match self.eval_flow(a, env)? {
                            EvalFlow::Val(v) => rvals.push(v),
                            other => return Ok(other),
                        }
                    }
                    return Ok(EvalFlow::Recur(rvals));
                }
                "lazy-seq" => {
                    // Build a 0-arity thunk capturing current env
                    let uf = UserFn {
                        def_ns: self.current_ns.clone(),
                        def_ns_id: self.current_ns_id,
                        name: None,
                        clauses: vec![FnClause {
                            params: vec![],
                            variadic: None,
                            guard: None,
                            body: args.to_vec(),
                        }],
                        env: env.freeze(),
                        is_macro: false,
                    };
                    return Ok(EvalFlow::Val(Value::lazy_seq(Value::boxed_closure(Arc::new(uf)))));
                }
                "try" => {
                    let mut body_forms = Vec::new();
                    let mut catch_clause: Option<(AtomId, Vec<Value>)> = None;
                    let mut finally_forms: Option<Vec<Value>> = None;
                    for a in args {
                        if is_list_head(a, "catch") {
                            let ci = list_to_vec(a);
                            if ci.len() >= 4
                                && ci[1].as_symbol().map(|s| atom_name(s).chars().next().map(|c| c.is_uppercase()).unwrap_or(false)).unwrap_or(false)
                                && ci[2].as_symbol().is_some()
                            {
                                catch_clause = Some((ci[2].as_symbol().unwrap(), ci[3..].to_vec()));
                            } else if ci.len() >= 3 {
                                if let Some(var_sym) = ci[1].as_symbol() {
                                    catch_clause = Some((var_sym, ci[2..].to_vec()));
                                } else if ci.len() >= 4 {
                                    if let Some(var_sym) = ci[2].as_symbol() {
                                        catch_clause = Some((var_sym, ci[3..].to_vec()));
                                    }
                                }
                            }
                        } else if is_list_head(a, "finally") {
                            let fi = list_to_vec(a);
                            finally_forms = Some(fi[1..].to_vec());
                        } else {
                            body_forms.push(a.clone());
                        }
                    }
                    let catch_tail = tail && finally_forms.is_none();
                    let has_catch = catch_clause.is_some();
                    if has_catch {
                        self.try_depth += 1;
                    }
                    let body_res = self.eval_do(&body_forms, env);
                    if has_catch {
                        self.try_depth = self.try_depth.saturating_sub(1);
                    }
                    let res = match body_res {
                        Ok(EvalFlow::Throw(err_val)) => {
                            if let Some((evar, cbody)) = catch_clause {
                                let mut cenv = EnvFrame::child(env, 2);
                                if atom_name(evar) != "_" {
                                    cenv.insert(evar, err_val);
                                }
                                self.eval_do_tail(&cbody, &cenv, catch_tail)
                            } else {
                                Ok(EvalFlow::Throw(err_val))
                            }
                        }
                        Err(err_msg) => {
                            if let Some((evar, cbody)) = catch_clause {
                                let m = recover_thrown(&err_msg).unwrap_or_else(|| {
                                    Value::empty_map()
                                        .map_assoc(Value::keyword("message"), Value::string(&err_msg))
                                        .map_assoc(Value::keyword("data"), Value::empty_map())
                                });
                                let mut cenv = EnvFrame::child(env, 2);
                                if atom_name(evar) != "_" {
                                    cenv.insert(evar, m);
                                }
                                self.eval_do_tail(&cbody, &cenv, catch_tail)
                            } else {
                                Err(err_msg)
                            }
                        }
                        other => other,
                    };
                    if let Some(ff) = finally_forms {
                        let _ = self.eval_do(&ff, env);
                    }
                    return res;
                }
                "throw" => {
                    let v = match self.eval_flow(args.first().ok_or("throw missing arg")?, env)? {
                        EvalFlow::Val(x) => x,
                        other => return Ok(other),
                    };
                    if self.condition_hook.is_some() && self.try_depth == 0 {
                        let cond = Value::empty_map()
                            .map_assoc(Value::keyword("type"), Value::keyword("ec/throw"))
                            .map_assoc(Value::keyword("value"), v.clone())
                            .map_assoc(Value::keyword("ns"), Value::string(&self.current_ns))
                            .map_assoc(Value::keyword("message"), Value::string(&pr_str_val(&v)));
                        match self.signal_eval_condition(cond)? {
                            HookAction::UseValue(rep) => return Ok(EvalFlow::Val(rep)),
                            HookAction::RestartFrame { frame_id, new_args } => {
                                return Ok(EvalFlow::RestartFrame { frame_id, new_args });
                            }
                            HookAction::Abort => return Ok(EvalFlow::Abort),
                            HookAction::Decline | HookAction::Retry | HookAction::RetryWithArgs(_) => {}
                        }
                    }
                    return Ok(EvalFlow::Throw(v));
                }
                "deref" => {
                    let v = match self.eval_flow(args.first().ok_or("deref missing arg")?, env)? {
                        EvalFlow::Val(x) => x,
                        other => return Ok(other),
                    };
                    let timeout = if args.len() >= 3 {
                        let ms = match self.eval_flow(&args[1], env)? {
                            EvalFlow::Val(x) => x.as_int().unwrap_or(0),
                            other => return Ok(other),
                        };
                        let tv = match self.eval_flow(&args[2], env)? {
                            EvalFlow::Val(x) => x,
                            other => return Ok(other),
                        };
                        Some((ms, tv))
                    } else {
                        None
                    };
                    return self.deref_value_flow(&v, timeout);
                }
                "fn" | "fn*" => {
                    let uf = self.make_user_fn(None, args, env, false)?;
                    return Ok(EvalFlow::Val(Value::boxed_closure(Arc::new(uf))));
                }
                "def" => {
                    let n = args[0].as_symbol().ok_or("def expects symbol")?;
                    let meta_ast = args[0].raw_meta();
                    let eval_meta = if !meta_ast.is_nil() {
                        self.eval_val(&meta_ast, env)?
                    } else {
                        Value::nil()
                    };
                    let has_doc = args.len() >= 3 && args[1].as_str_owned().is_some();
                    let doc = if has_doc { args[1].as_str_owned() } else { None };
                    let final_meta = if has_doc {
                        let doc_v = args[1].clone();
                        let base = if eval_meta.is_map_like() { eval_meta.clone() } else { Value::empty_map() };
                        base.map_assoc(Value::keyword("doc"), doc_v)
                    } else {
                        eval_meta.clone()
                    };
                    let v = if has_doc {
                        self.eval_val(&args[2], env)?
                    } else if args.len() >= 2 {
                        self.eval_val(&args[1], env)?
                    } else {
                        Value::nil()
                    };
                    self.define_var(n, v.clone());
                    let qsym = self.canonical_var_sym(n);
                    {
                        let mut w = self.world.write().unwrap();
                        if final_meta.is_map_like() {
                            w.var_meta.insert(qsym, final_meta.clone());
                            if Self::is_root_ns(&self.current_ns) {
                                w.var_meta.insert(n, final_meta.clone());
                            }
                        } else if args.len() >= 2 {
                            w.var_meta.remove(&qsym);
                            if Self::is_root_ns(&self.current_ns) {
                                w.var_meta.remove(&n);
                            }
                        }
                    }
                    let attr_meta = if eval_meta.is_map_like() { Some(eval_meta) } else { None };
                    self.record_var_meta(n, doc, None, attr_meta, false, false);
                    return Ok(EvalFlow::Val(v));
                }
                "defn" | "defn-" | "defmacro" => {
                    let is_macro = head == "defmacro";
                    let is_private = head == "defn-";
                    let n = args[0].as_symbol().ok_or_else(|| format!("defn/defmacro expects symbol, got: {}", args[0]))?;
                    let mut idx = 1;
                    let mut doc: Option<String> = None;
                    if idx < args.len() && args[idx].as_str_owned().is_some() {
                        doc = args[idx].as_str_owned();
                        idx += 1;
                    }
                    let mut attr_meta = None;
                    if idx < args.len()
                        && matches!(
                            args[idx].as_heap().map(|h| &h.payload),
                            Some(HeapPayload::ChampMap(_) | HeapPayload::ShapeMap { .. })
                        )
                    {
                        if let Ok(am) = self.eval_val(&args[idx], env) {
                            attr_meta = Some(am);
                        }
                        idx += 1;
                    }
                    let uf = self.make_user_fn(Some(n), &args[idx..], env, is_macro)?;
                    let arglists = Self::extract_arglists_value(&uf);
                    let fid = self.push_user_fn(uf);
                    let clos = Value::closure(fid as u32, 0, vec![]);
                    self.define_var(n, clos.clone());
                    if is_macro {
                        self.define_macro(n, fid);
                    }
                    let qsym = self.canonical_var_sym(n);
                    let mut extra_meta = if let Some(am) = &attr_meta {
                        if am.is_map_like() { am.clone() } else { Value::empty_map() }
                    } else {
                        Value::empty_map()
                    };
                    let name_meta = args[0].raw_meta();
                    if name_meta.is_map_like() {
                        if let Ok(em) = self.eval_val(&name_meta, env) {
                            if em.is_map_like() {
                                for (k, v) in em.map_entries() {
                                    extra_meta = extra_meta.map_assoc(k, v);
                                }
                            }
                        }
                    }
                    let mut vm = extra_meta.clone();
                    vm = vm.map_assoc(Value::keyword("name"), Value::sym_id(n));
                    vm = vm.map_assoc(Value::keyword("arglists"), arglists.clone());
                    if is_macro {
                        vm = vm.map_assoc(Value::keyword("macro"), Value::bool(true));
                    }
                    if is_private {
                        vm = vm.map_assoc(Value::keyword("private"), Value::bool(true));
                    }
                    if let Some(d) = &doc {
                        vm = vm.map_assoc(Value::keyword("doc"), Value::string(d));
                        if self.current_ns.starts_with("clojure.")
                            && vm.map_get(&Value::keyword("added")).is_nil()
                        {
                            vm = vm.map_assoc(Value::keyword("added"), Value::string("1.0"));
                        }
                    }
                    {
                        let mut w = self.world.write().unwrap();
                        w.var_meta.insert(qsym, vm.clone());
                        if Self::is_root_ns(&self.current_ns) {
                            w.var_meta.insert(n, vm);
                        }
                    }
                    let merged_extra = if extra_meta.map_len() > 0 { Some(extra_meta) } else { None };
                    self.record_var_meta(n, doc, Some(arglists), merged_extra, is_macro, is_private);
                    return Ok(EvalFlow::Val(clos));
                }
                "defprotocol" => {
                    let psym_opt = args.first().and_then(|v| v.as_symbol());
                    let short_pname = psym_opt.map(atom_name).unwrap_or_default();
                    let qname = if psym_opt.is_some() {
                        format!("{}/{}", self.current_ns, short_pname)
                    } else {
                        String::new()
                    };
                    let mut extend_via_meta = false;
                    let mut i = 1;
                    while i < args.len() {
                        if args[i] == Value::keyword("extend-via-metadata") {
                            if let Some(val) = args.get(i + 1) {
                                extend_via_meta = val.is_truthy();
                            }
                            i += 2;
                            continue;
                        }
                        i += 1;
                    }
                    let mut mlist = Vec::new();
                    for item in &args[1..] {
                        if let Some(mforms) = as_list_items(item) {
                            if let Some(msym) = mforms.first().and_then(|v| v.as_symbol()) {
                                {
                                    let mut w = self.world.write().unwrap();
                                    // Method tables are keyed by the bare method name, so two
                                    // protocols that share one (`credential.store/Store` and
                                    // `datom.store/Store` both have `-put`) share a table.
                                    // Redefining THIS protocol starts its methods afresh;
                                    // defining another must never wipe this one's impls.
                                    let redefining = w
                                        .protocol_methods
                                        .get(&qname)
                                        .map_or(false, |ms| ms.contains(&msym));
                                    if redefining || qname.is_empty() {
                                        w.protocols.insert(msym, HashMap::new());
                                    } else {
                                        w.protocols.entry(msym).or_default();
                                    }
                                }
                                self.bump_world_ver();
                                let mut pmeta = Value::empty_map()
                                    .map_assoc(Value::keyword("__ec_proto"), Value::bool(true));
                                if extend_via_meta {
                                    let qmsym = intern_atom(&format!("{}/{}", self.current_ns, atom_name(msym)));
                                    pmeta = pmeta
                                        .map_assoc(Value::keyword("__ec_proto_meta_ext"), Value::bool(true))
                                        .map_assoc(Value::keyword("__ec_proto_qmsym"), Value::sym_id(qmsym))
                                        .map_assoc(Value::keyword("__ec_proto_qname"), Value::string(&qname));
                                }
                                let mval = Value::symbol(&atom_name(msym)).with_raw_meta(pmeta);
                                self.define_var(msym, mval);
                                mlist.push(msym);
                            }
                        }
                    }
                    if let Some(psym) = psym_opt {
                        {
                            let mut w = self.world.write().unwrap();
                            w.protocol_methods.insert(short_pname.clone(), mlist.clone());
                            w.protocol_methods.insert(qname.clone(), mlist);
                        }
                        let pval = Value::keyword(&qname);
                        self.define_var(psym, pval.clone());
                        return Ok(EvalFlow::Val(pval));
                    }
                    return Ok(EvalFlow::Val(args.first().cloned().unwrap_or_else(Value::nil)));
                }
                "defrecord" => {
                    let rname = args[0].as_symbol().map(atom_name).ok_or("defrecord expects name")?;
                    let fields: Vec<String> = as_vec_items(&args[1])
                        .unwrap_or_default()
                        .iter()
                        .filter_map(|v| v.as_symbol().map(atom_name))
                        .collect();
                    let type_kw = Value::keyword(&rname);
                    let mut raw_meta = Value::empty_map();
                    raw_meta = raw_meta.map_assoc(Value::keyword("__ec_type"), type_kw.clone());
                    raw_meta = raw_meta.map_assoc(Value::keyword("__ec_record"), Value::bool(true));

                    let params: Vec<Value> = fields.iter().map(|f| Value::symbol(f)).collect();
                    let mut assoc_args = vec![Value::symbol("assoc"), Value::empty_map()];
                    for f in &fields {
                        assoc_args.push(Value::keyword(f));
                        assoc_args.push(Value::symbol(f));
                    }
                    let base_map_expr = if fields.is_empty() {
                        Value::empty_map()
                    } else {
                        Value::list_from_slice(&assoc_args)
                    };
                    let ctor_body = vec![Value::list_from_slice(&[
                        Value::symbol("ec.val/with-raw-meta"),
                        base_map_expr,
                        raw_meta.clone(),
                    ])];
                    let ctor_uf = UserFn {
                        name: Some(intern_atom(&format!("->{}", rname))),
                        def_ns: self.current_ns.clone(),
                        def_ns_id: self.current_ns_id,
                        clauses: vec![FnClause { params: params.clone(), variadic: None, guard: None, body: ctor_body }],
                        env: env.freeze(),
                        is_macro: false,
                    };
                    let cfid = self.push_user_fn(ctor_uf);
                    let ctor_clos = Value::closure(cfid as u32, fields.len() as u8, vec![]);
                    self.define_var(intern_atom(&format!("->{}", rname)), ctor_clos.clone());
                    self.define_var(intern_atom(&format!("{}.", rname)), ctor_clos);
                    self.define_var(intern_atom(&rname), type_kw.clone());

                    let m_sym = Value::symbol("m__rec");
                    let mut m_defaults = vec![Value::symbol("merge"), Value::empty_map()];
                    let mut def_map = Value::empty_map();
                    for f in &fields {
                        def_map = def_map.map_assoc(Value::keyword(f), Value::nil());
                    }
                    m_defaults[1] = def_map;
                    m_defaults.push(m_sym.clone());
                    let m_body = vec![Value::list_from_slice(&[
                        Value::symbol("ec.val/with-raw-meta"),
                        Value::list_from_slice(&m_defaults),
                        raw_meta,
                    ])];
                    let m_uf = UserFn {
                        name: Some(intern_atom(&format!("map->{}", rname))),
                        def_ns: self.current_ns.clone(),
                        def_ns_id: self.current_ns_id,
                        clauses: vec![FnClause { params: vec![m_sym], variadic: None, guard: None, body: m_body }],
                        env: env.freeze(),
                        is_macro: false,
                    };
                    let mfid = self.push_user_fn(m_uf);
                    self.define_var(intern_atom(&format!("map->{}", rname)), Value::closure(mfid as u32, 1, vec![]));

                    let mut grouped_methods: HashMap<AtomId, Vec<FnClause>> = HashMap::new();
                    for spec in &args[2..] {
                        if let Some(mforms) = as_list_items(spec) {
                            if mforms.len() >= 3 {
                                if let Some(msym) = mforms[0].as_symbol() {
                                    let pvec = as_vec_items(&mforms[1]).unwrap_or_default();
                                    let real_this = Value::symbol("__ec_rec_this__");
                                    let mut outer_params = vec![real_this.clone()];
                                    let mut extra_syms = Vec::new();
                                    for i in 1..pvec.len() {
                                        let s = Value::symbol(&format!("__ec_rec_arg_{}__", i));
                                        outer_params.push(s.clone());
                                        extra_syms.push(s);
                                    }
                                    let mut let_binds = Vec::new();
                                    for f in &fields {
                                        let_binds.push(Value::symbol(f));
                                        let_binds.push(Value::list_from_slice(&[Value::symbol("get"), real_this.clone(), Value::keyword(f)]));
                                    }
                                    if let Some(p0) = pvec.first() {
                                        let_binds.push(p0.clone());
                                        let_binds.push(real_this.clone());
                                    }
                                    for (pat, arg_s) in pvec.iter().skip(1).zip(extra_syms.into_iter()) {
                                        let_binds.push(pat.clone());
                                        let_binds.push(arg_s);
                                    }
                                    let mut wrapped_list = vec![Value::symbol("let"), Value::vec(let_binds)];
                                    wrapped_list.extend_from_slice(&mforms[2..]);
                                    let wrapped = Value::list_from_slice(&wrapped_list);
                                    let uf = self.make_user_fn(None, &[Value::vec(outer_params), wrapped], env, false)?;
                                    grouped_methods.entry(msym).or_default().extend(uf.clauses);
                                }
                            }
                        }
                    }
                    for (msym, clauses) in grouped_methods {
                        let uf = UserFn {
                            name: Some(msym),
                            def_ns: self.current_ns.clone(),
                            def_ns_id: self.current_ns_id,
                            clauses,
                            env: env.freeze(),
                            is_macro: false,
                        };
                        let fid = self.push_user_fn(uf);
                        self.bump_world_ver();
                        self.world.write().unwrap().protocols.entry(msym).or_default().insert(rname.clone(), Value::closure(fid as u32, 0, vec![]));
                    }
                    return Ok(EvalFlow::Val(type_kw));
                }
                "deftype" => {
                    let tname = args[0].as_symbol().map(atom_name).ok_or("deftype expects name")?;
                    let fields: Vec<String> = as_vec_items(&args[1])
                        .unwrap_or_default()
                        .iter()
                        .filter_map(|v| v.as_symbol().map(atom_name))
                        .collect();
                    let type_kw = Value::keyword(&tname);
                    let mut raw_meta = Value::empty_map();
                    raw_meta = raw_meta.map_assoc(Value::keyword("__ec_type"), type_kw.clone());
                    raw_meta = raw_meta.map_assoc(Value::keyword("__ec_deftype"), Value::bool(true));

                    let params: Vec<Value> = fields.iter().map(|f| Value::symbol(f)).collect();
                    let mut assoc_args = vec![Value::symbol("assoc"), Value::empty_map()];
                    for f in &fields {
                        assoc_args.push(Value::keyword(f));
                        assoc_args.push(Value::symbol(f));
                    }
                    let fmap_expr = if fields.is_empty() {
                        Value::empty_map()
                    } else {
                        Value::list_from_slice(&assoc_args)
                    };
                    let ctor_body = vec![Value::list_from_slice(&[
                        Value::symbol("ec.val/with-raw-meta"),
                        Value::list_from_slice(&[Value::symbol("tuple"), fmap_expr]),
                        raw_meta,
                    ])];
                    let ctor_uf = UserFn {
                        name: Some(intern_atom(&format!("->{}", tname))),
                        def_ns: self.current_ns.clone(),
                        def_ns_id: self.current_ns_id,
                        clauses: vec![FnClause { params, variadic: None, guard: None, body: ctor_body }],
                        env: env.freeze(),
                        is_macro: false,
                    };
                    let cfid = self.push_user_fn(ctor_uf);
                    let ctor_clos = Value::closure(cfid as u32, fields.len() as u8, vec![]);
                    self.define_var(intern_atom(&format!("->{}", tname)), ctor_clos.clone());
                    self.define_var(intern_atom(&format!("{}.", tname)), ctor_clos);
                    self.define_var(intern_atom(&tname), type_kw.clone());

                    for spec in &args[2..] {
                        if let Some(mforms) = as_list_items(spec) {
                            if mforms.len() >= 3 {
                                if let Some(msym) = mforms[0].as_symbol() {
                                    let pvec = as_vec_items(&mforms[1]).unwrap_or_default();
                                    let real_this = Value::symbol("__ec_dt_this__");
                                    let mut outer_params = vec![real_this.clone()];
                                    let mut extra_syms = Vec::new();
                                    for i in 1..pvec.len() {
                                        let s = Value::symbol(&format!("__ec_dt_arg_{}__", i));
                                        outer_params.push(s.clone());
                                        extra_syms.push(s);
                                    }
                                    let mut let_binds = Vec::new();
                                    let fmap_sym = Value::symbol("__ec_dt_fmap__");
                                    let_binds.push(fmap_sym.clone());
                                    let_binds.push(Value::list_from_slice(&[Value::symbol("nth"), real_this.clone(), Value::int(0)]));
                                    for f in &fields {
                                        let_binds.push(Value::symbol(f));
                                        let_binds.push(Value::list_from_slice(&[Value::symbol("get"), fmap_sym.clone(), Value::keyword(f)]));
                                    }
                                    if let Some(p0) = pvec.first() {
                                        let_binds.push(p0.clone());
                                        let_binds.push(real_this.clone());
                                    }
                                    for (pat, arg_s) in pvec.iter().skip(1).zip(extra_syms.into_iter()) {
                                        let_binds.push(pat.clone());
                                        let_binds.push(arg_s);
                                    }
                                    let mut wrapped_list = vec![Value::symbol("let"), Value::vec(let_binds)];
                                    wrapped_list.extend_from_slice(&mforms[2..]);
                                    let wrapped = Value::list_from_slice(&wrapped_list);
                                    let uf = self.make_user_fn(None, &[Value::vec(outer_params), wrapped], env, false)?;
                                    let fid = self.push_user_fn(uf);
                                    self.bump_world_ver();
                                    self.world.write().unwrap().protocols.entry(msym).or_default().insert(tname.clone(), Value::closure(fid as u32, 0, vec![]));
                                }
                            }
                        }
                    }
                    return Ok(EvalFlow::Val(type_kw));
                }
                "reify" => {
                    self.gensym_id = self.gensym_id.wrapping_add(1);
                    let rtag = format!("__reify_{}", self.gensym_id);
                    let mut impl_map = Value::empty_map();
                    let mut proto_set = Value::set(vec![]);
                    for spec in args {
                        if let Some(mforms) = as_list_items(spec) {
                            if mforms.len() >= 3 {
                                if let Some(msym) = mforms[0].as_symbol() {
                                    let uf = self.make_user_fn(None, &mforms[1..], env, false)?;
                                    let fid = self.push_user_fn(uf);
                                    let clos = Value::closure(fid as u32, 0, vec![]);
                                    impl_map = impl_map.map_assoc(Value::keyword(&atom_name(msym)), clos);
                                }
                            }
                        } else if let Some(psym) = spec.as_symbol() {
                            let pname = atom_name(psym);
                            proto_set = proto_set.set_conj(Value::keyword(&pname));
                            if let Some(pval) = self.resolve_symbol(psym) {
                                proto_set = proto_set.set_conj(pval);
                            }
                        }
                    }
                    let mut raw_meta = Value::empty_map();
                    raw_meta = raw_meta.map_assoc(Value::keyword("__ec_type"), Value::keyword(&rtag));
                    raw_meta = raw_meta.map_assoc(Value::keyword("__ec_reify"), Value::bool(true));
                    raw_meta = raw_meta.map_assoc(Value::keyword("__ec_impls"), impl_map.clone());
                    raw_meta = raw_meta.map_assoc(Value::keyword("__ec_protocols"), proto_set);
                    let inst = Value::tuple(vec![impl_map]).with_raw_meta(raw_meta);
                    return Ok(EvalFlow::Val(inst));
                }
                "extend-type" => {
                    let raw_tag = if let Some(s) = args[0].as_symbol() {
                        atom_name(s)
                    } else if let Some(k) = args[0].as_atom() {
                        atom_name(k)
                    } else if args[0].is_nil() {
                        "nil".into()
                    } else {
                        "default".into()
                    };
                    let ttag = Self::normalize_proto_type_tag(&raw_tag);
                    for spec in &args[1..] {
                        if let Some(mforms) = as_list_items(spec) {
                            if mforms.len() >= 3 {
                                if let Some(msym) = mforms[0].as_symbol() {
                                    let uf = self.make_user_fn(None, &mforms[1..], env, false)?;
                                    let fid = self.push_user_fn(uf);
                                    self.bump_world_ver();
                                    self.world.write().unwrap().protocols.entry(msym).or_default().insert(ttag.clone(), Value::closure(fid as u32, 0, vec![]));
                                }
                            }
                        }
                    }
                    return Ok(EvalFlow::Val(Value::nil()));
                }
                "extend-protocol" => {
                    let mut cur_type = String::from("default");
                    for spec in &args[1..] {
                        if let Some(mforms) = as_list_items(spec) {
                            if mforms.len() >= 3 {
                                if let Some(msym) = mforms[0].as_symbol() {
                                    let uf = self.make_user_fn(None, &mforms[1..], env, false)?;
                                    let fid = self.push_user_fn(uf);
                                    self.bump_world_ver();
                                    self.world.write().unwrap().protocols.entry(msym).or_default().insert(cur_type.clone(), Value::closure(fid as u32, 0, vec![]));
                                }
                            }
                        } else if spec.is_nil() {
                            cur_type = "nil".into();
                        } else if let Some(s) = spec.as_symbol() {
                            cur_type = Self::normalize_proto_type_tag(&atom_name(s));
                        } else if let Some(k) = spec.as_atom() {
                            cur_type = Self::normalize_proto_type_tag(&atom_name(k));
                        }
                    }
                    return Ok(EvalFlow::Val(Value::nil()));
                }
                "require" => {
                    self.apply_require_specs(args, true, false, env)?;
                    return Ok(EvalFlow::Val(Value::nil()));
                }
                "use" => {
                    self.apply_require_specs(args, true, true, env)?;
                    return Ok(EvalFlow::Val(Value::nil()));
                }
                "->" | "->>" => {
                    let first_pos = head == "->";
                    if args.is_empty() {
                        return Ok(EvalFlow::Val(Value::nil()));
                    }
                    let mut cur = match self.eval_flow(&args[0], env)? {
                        EvalFlow::Val(v) => v,
                        other => return Ok(other),
                    };
                    for step in &args[1..] {
                        if let Some(sitems) = as_list_items(step) {
                            let mut call_forms = Vec::with_capacity(sitems.len() + 1);
                            call_forms.push(sitems[0].clone());
                            let qcur = Value::list_from_slice(&[Value::symbol("quote"), cur]);
                            if first_pos {
                                call_forms.push(qcur);
                                call_forms.extend_from_slice(&sitems[1..]);
                            } else {
                                call_forms.extend_from_slice(&sitems[1..]);
                                call_forms.push(qcur);
                            }
                            cur = match self.eval_list(&call_forms, env)? {
                                EvalFlow::Val(v) => v,
                                other => return Ok(other),
                            };
                        } else {
                            let callee = self.eval_val(step, env)?;
                            cur = self.apply_value(&callee, &[cur])?;
                        }
                    }
                    return Ok(EvalFlow::Val(cur));
                }
                _ => {}
            }
            }
        }

        // Evaluate arguments first
        let mut eval_args = Vec::with_capacity(args.len());
        for a in args {
            match self.eval_flow(a, env)? {
                EvalFlow::Val(v) => eval_args.push(v),
                other => return Ok(other),
            }
        }

        let do_tco = tail && self.condition_hook.is_none();
        // Enchant's CALLABILITY-BASED LOCAL/GLOBAL RESOLUTION RULE (docs/compiler/generation.bl.org):
        if let Some(sym) = items[0].as_symbol() {
            if let Some(local_v) = env.get(sym) {
                if self.accepts_arity(local_v, eval_args.len()) {
                    if do_tco && Self::is_user_fn_value(local_v) {
                        return Ok(EvalFlow::TailCall(local_v.clone(), eval_args));
                    }
                    return self.apply_value_flow(local_v, &eval_args);
                }
                if let Some(global_v) = self.resolve_symbol_cached(sym) {
                    if do_tco && Self::is_user_fn_value(&global_v) {
                        return Ok(EvalFlow::TailCall(global_v, eval_args));
                    }
                    return self.apply_value_flow(&global_v, &eval_args);
                }
                let name = atom_name(sym);
                if self.is_known_builtin(&name) {
                    return self.call_builtin_flow(&name, &eval_args);
                }
            }
        }

        let callee = match self.eval_flow(&items[0], env)? {
            EvalFlow::Val(v) => v,
            other => return Ok(other),
        };
        if do_tco && Self::is_user_fn_value(&callee) {
            return Ok(EvalFlow::TailCall(callee, eval_args));
        }
        self.apply_value_flow(&callee, &eval_args)
    }

    #[inline]
    fn is_user_fn_value(v: &Value) -> bool {
        if let Some(p) = v.payload_ref() {
            match p {
                HeapPayload::Closure { .. } => true,
                HeapPayload::BoxedClosure(arc) => arc.is::<UserFn>(),
                _ => false,
            }
        } else {
            false
        }
    }

    fn accepts_arity(&self, v: &Value, argc: usize) -> bool {
        if v.as_atom().is_some() {
            return argc == 1 || argc == 2;
        }
        if let Some(s) = v.as_symbol() {
            let nm = atom_name(s);
            return self.is_known_builtin(&nm);
        }
        if let Some(p) = v.payload_ref() {
            match p {
                HeapPayload::Closure { func_id, .. } => {
                    {
                        let w = self.world.read().unwrap();
                        if let Some(Some(bc)) = w.bc_fns.get(*func_id as usize) {
                            if bc.accepts_arity(argc) {
                                return true;
                            }
                        }
                    }
                    let uf = self.get_user_fn(*func_id as usize);
                    return uf.clauses.iter().any(|c| {
                        if c.variadic.is_some() {
                            argc >= c.params.len()
                        } else {
                            argc == c.params.len()
                        }
                    });
                }
                HeapPayload::BoxedClosure(arc) => {
                    if let Some(uf) = arc.downcast_ref::<UserFn>() {
                        return uf.clauses.iter().any(|c| {
                            if c.variadic.is_some() {
                                argc >= c.params.len()
                            } else {
                                argc == c.params.len()
                            }
                        });
                    }
                    return false;
                }
                HeapPayload::ChampMap(_)
                | HeapPayload::ShapeMap { .. }
                | HeapPayload::SortedMap { .. }
                | HeapPayload::Set(_)
                | HeapPayload::SortedSet { .. } => {
                    return argc == 1 || argc == 2;
                }
                HeapPayload::Vec(_) => {
                    return argc == 1;
                }
                _ => return false,
            }
        }
        false
    }

    #[inline]
    fn eval_do(&mut self, forms: &[Value], env: &EnvFrame) -> Result<EvalFlow, String> {
        self.eval_do_tail(forms, env, false)
    }

    fn eval_do_tail(&mut self, forms: &[Value], env: &EnvFrame, tail: bool) -> Result<EvalFlow, String> {
        if forms.is_empty() {
            return Ok(EvalFlow::Val(Value::nil()));
        }
        for f in &forms[..forms.len() - 1] {
            match self.eval_flow(f, env)? {
                EvalFlow::Val(_) => {}
                other => return Ok(other),
            }
        }
        self.eval_flow_tail(&forms[forms.len() - 1], env, tail)
    }

    fn eval_syntax_quote(
        &mut self,
        form: &Value,
        env: &EnvFrame,
        auto_map: &mut HashMap<String, Value>,
    ) -> Result<Value, String> {
        if let Some(sym) = form.as_symbol() {
            let name = atom_name(sym);
            if let Some(base) = name.strip_suffix('#') {
                if let Some(existing) = auto_map.get(&name) {
                    return Ok(existing.clone());
                }
                let g = self.gensym(base);
                auto_map.insert(name, g.clone());
                return Ok(g);
            }
            if !name.contains('/') && !Self::is_root_ns(&self.current_ns) {
                let is_special = matches!(
                    name.as_str(),
                    "def" | "defn" | "defn-" | "defmacro" | "let" | "fn" | "fn*" | "if" | "do"
                        | "cond" | "when" | "when-not" | "loop" | "recur" | "quote" | "try"
                        | "catch" | "finally" | "throw" | "and" | "or" | "case" | "ns" | "require"
                        | "deref" | "set!" | "new" | "." | "&" | "_"
                );
                if !is_special {
                    let w = self.world.read().unwrap();
                    if w.ns_vars.get(&self.current_ns).map(|m| m.contains_key(&sym)).unwrap_or(false)
                        || w.ns_macros.get(&self.current_ns).map(|m| m.contains_key(&sym)).unwrap_or(false)
                    {
                        return Ok(Value::symbol(&format!("{}/{}", self.current_ns, name)));
                    }
                    if let Some(target_ns) = w.ns_refers.get(&self.current_ns).and_then(|r| r.get(&sym)) {
                        return Ok(Value::symbol(&format!("{}/{}", target_ns, name)));
                    }
                }
            } else if let Some((al, short)) = name.split_once('/') {
                let w = self.world.read().unwrap();
                if let Some(target_ns) = w.ns_aliases.get(&self.current_ns).and_then(|m| m.get(al)) {
                    return Ok(Value::symbol(&format!("{}/{}", target_ns, short)));
                }
            }
            return Ok(form.clone());
        }
        if let Some(items) = as_list_items(form) {
            if items.len() == 2 && is_list_head(form, "unquote") {
                return self.eval_val(&items[1], env);
            }
            let mut out = Vec::new();
            for item in &items {
                if let Some(sub) = as_list_items(item) {
                    if sub.len() == 2 && is_list_head(item, "unquote-splicing") {
                        let spliced = self.eval_val(&sub[1], env)?;
                        out.extend(self.seq_to_vec_forced(&spliced)?);
                        continue;
                    }
                }
                out.push(self.eval_syntax_quote(item, env, auto_map)?);
            }
            return Ok(Value::list_from_slice(&out));
        }
        if let Some(xs) = as_vec_items(form) {
            let mut out = Vec::new();
            for item in &xs {
                if let Some(sub) = as_list_items(item) {
                    if sub.len() == 2 && is_list_head(item, "unquote-splicing") {
                        let spliced = self.eval_val(&sub[1], env)?;
                        out.extend(self.seq_to_vec_forced(&spliced)?);
                        continue;
                    }
                }
                out.push(self.eval_syntax_quote(item, env, auto_map)?);
            }
            return Ok(Value::vec(out));
        }
        if let Some(p) = form.payload_ref() {
            match p {
                HeapPayload::ChampMap(_)
                | HeapPayload::ShapeMap { .. }
                | HeapPayload::SortedMap { .. } => {
                    let mut m = Value::empty_map();
                    for (k, v) in form.map_entries() {
                        let ek = self.eval_syntax_quote(&k, env, auto_map)?;
                        let ev = self.eval_syntax_quote(&v, env, auto_map)?;
                        m = m.map_assoc(ek, ev);
                    }
                    let meta = form.meta();
                    return Ok(if meta.is_nil() { m } else { m.with_meta(meta) });
                }
                HeapPayload::Set(_) | HeapPayload::SortedSet { .. } => {
                    let xs = form.set_elems();
                    let mut out = Vec::with_capacity(xs.len());
                    for item in &xs {
                        if let Some(sub) = as_list_items(item) {
                            if sub.len() == 2 && is_list_head(item, "unquote-splicing") {
                                let spliced = self.eval_val(&sub[1], env)?;
                                out.extend(self.seq_to_vec_forced(&spliced)?);
                                continue;
                            }
                        }
                        out.push(self.eval_syntax_quote(item, env, auto_map)?);
                    }
                    let s = Value::set(out);
                    let meta = form.meta();
                    return Ok(if meta.is_nil() { s } else { s.with_meta(meta) });
                }
                _ => {}
            }
        }
        Ok(form.clone())
    }

    fn parse_clause(pvec_val: &Value, body_slice: &[Value]) -> Result<FnClause, String> {
        let pvec = as_vec_items(pvec_val).ok_or("fn params must be a vector")?;
        let mut params = Vec::new();
        let mut variadic = None;
        let mut i = 0;
        while i < pvec.len() {
            if let Some(s) = pvec[i].as_symbol() {
                if atom_name(s) == "&" && i + 1 < pvec.len() {
                    variadic = Some(pvec[i + 1].clone());
                    break;
                }
            }
            params.push(pvec[i].clone());
            i += 1;
        }
        // Check optional `:when guard-expr`
        let (guard, body) = if body_slice.len() >= 3
            && body_slice[0]
                .as_atom()
                .map(|a| atom_name(a) == "when")
                .unwrap_or(false)
        {
            (Some(body_slice[1].clone()), body_slice[2..].to_vec())
        } else {
            (None, body_slice.to_vec())
        };
        Ok(FnClause {
            params,
            variadic,
            guard,
            body,
        })
    }

    pub(crate) fn make_user_fn(
        &self,
        name_hint: Option<AtomId>,
        args: &[Value],
        env: &EnvFrame,
        is_macro: bool,
    ) -> Result<UserFn, String> {
        let mut idx = 0;
        let mut fn_name = name_hint;
        if idx < args.len() && args[idx].as_symbol().is_some() {
            fn_name = args[idx].as_symbol();
            idx += 1;
        }
        let first = args.get(idx).ok_or("fn missing clause")?;
        let clauses = if as_vec_items(first).is_some() {
            vec![Self::parse_clause(first, &args[idx + 1..])?]
        } else {
            // Multi-arity / multi-clause: `(([x] ...) ([x y] ...))`
            let mut cls = Vec::new();
            for cl in &args[idx..] {
                let items = as_list_items(cl).ok_or("multi-arity clause must be list")?;
                if items.is_empty() {
                    continue;
                }
                cls.push(Self::parse_clause(&items[0], &items[1..])?);
            }
            cls
        };
        Ok(UserFn {
            name: fn_name,
            def_ns: self.current_ns.clone(),
            def_ns_id: self.current_ns_id,
            clauses,
            env: env.freeze(),
            is_macro,
        })
    }

    fn frames_to_value(&self) -> Value {
        let mut out = Vec::with_capacity(self.debug_frames.len());
        for f in self.debug_frames.iter().rev() {
            let mut locals = Value::empty_map();
            let mut chain: Vec<&EnvFrame> = Vec::new();
            let mut cur: Option<&EnvFrame> = Some(&f.env);
            while let Some(ef) = cur {
                chain.push(ef);
                cur = ef.parent.as_deref();
                if chain.len() >= 16 {
                    break;
                }
            }
            for ef in chain.into_iter().rev() {
                for (k, v) in &ef.slots {
                    locals = locals.map_assoc(Value::string(&atom_name(*k)), v.clone());
                }
            }
            let mut fm = Value::empty_map()
                .map_assoc(Value::keyword("id"), Value::int(f.id as i64))
                .map_assoc(Value::keyword("fn"), Value::string(&f.fn_name))
                .map_assoc(Value::keyword("ns"), Value::string(&f.ns))
                .map_assoc(Value::keyword("args"), Value::vec(f.args.clone()))
                .map_assoc(Value::keyword("locals"), locals);
            if let Some(ref file) = f.file {
                fm = fm.map_assoc(Value::keyword("file"), Value::string(file));
            }
            if let Some(line) = f.line {
                fm = fm.map_assoc(Value::keyword("line"), Value::int(line as i64));
            }
            out.push(fm);
        }
        Value::vec(out)
    }

    fn parse_hook_action(v: &Value) -> HookAction {
        if v.is_nil() {
            return HookAction::Decline;
        }
        if let Some(xs) = as_vec_items(v) {
            if let Some(tag) = xs.first().and_then(|t| t.as_atom()).map(atom_name) {
                match tag.as_str() {
                    "use-value" => {
                        return HookAction::UseValue(xs.get(1).cloned().unwrap_or_else(Value::nil));
                    }
                    "retry" => return HookAction::Retry,
                    "retry-with-args" => {
                        let na = xs.get(1).and_then(as_vec_items).unwrap_or_default();
                        return HookAction::RetryWithArgs(na);
                    }
                    "restart-frame" => {
                        let fid = xs.get(1).and_then(|x| x.as_int()).unwrap_or(0) as u32;
                        let na = xs.get(2).and_then(|x| if x.is_nil() { None } else { as_vec_items(x) });
                        return HookAction::RestartFrame { frame_id: fid, new_args: na };
                    }
                    "abort" => return HookAction::Abort,
                    _ => {}
                }
            }
        }
        HookAction::Decline
    }

    fn signal_eval_condition(&mut self, condition: Value) -> Result<HookAction, String> {
        let Some(hook) = self.condition_hook.clone() else {
            return Ok(HookAction::Decline);
        };
        let frames = self.frames_to_value();
        let saved_hook = self.condition_hook.take();
        let res = self.apply_value(&hook, &[condition, frames]);
        self.condition_hook = saved_hook;
        let decision = res?;
        Ok(Self::parse_hook_action(&decision))
    }

    pub fn call_user_fn(&mut self, uf: &UserFn, args: &[Value]) -> Result<Value, String> {
        match self.call_user_fn_flow(uf, args, None)? {
            EvalFlow::Val(v) => Ok(v),
            EvalFlow::Throw(e) => Err(throw_to_err(e)),
            EvalFlow::Recur(_) => Err("escaped recur".into()),
            EvalFlow::TailCall(c, a) => self.apply_value(&c, &a),
            EvalFlow::RestartFrame { .. } => Err("unhandled restart-frame".into()),
            EvalFlow::Abort => Err("aborted".into()),
        }
    }

    fn call_user_fn_flow(&mut self, uf: &UserFn, args: &[Value], self_val: Option<Value>) -> Result<EvalFlow, String> {
        if self.call_depth >= 384 {
            let nm = uf.name.map(atom_name).unwrap_or_else(|| "<anon>".into());
            return Err(format!("max call depth (384) exceeded in {}/{}", uf.def_ns, nm));
        }
        self.call_depth += 1;
        let mut saved_ns: Option<(String, AtomId)> = None;
        if self.current_ns_id != uf.def_ns_id {
            let prev_ns = std::mem::replace(&mut self.current_ns, uf.def_ns.clone());
            let prev_ns_id = std::mem::replace(&mut self.current_ns_id, uf.def_ns_id);
            saved_ns = Some((prev_ns, prev_ns_id));
        }

        if self.condition_hook.is_some() {
            let frame_id = self.next_frame_id;
            self.next_frame_id = self.next_frame_id.wrapping_add(1).max(1);
            let mut cur_uf = Arc::new(uf.clone());
            let mut cur_args = args.to_vec();
            let mut cur_self = self_val;
            let res = loop {
                let fn_nm = cur_uf.name.map(atom_name).unwrap_or_else(|| "<anon>".into());
                let (file_opt, line_opt) = if let Some(nm) = cur_uf.name {
                    let w = self.world.read().unwrap();
                    w.repl_var_meta
                        .get(&(cur_uf.def_ns.clone(), nm))
                        .map(|m| {
                            let f = m.map_get(&Value::keyword("file")).as_str_owned();
                            let l = m.map_get(&Value::keyword("line")).as_int().map(|x| x as u32);
                            (f, l)
                        })
                        .unwrap_or((None, None))
                } else {
                    (None, None)
                };
                self.debug_frames.push(DebugFrame {
                    id: frame_id,
                    fn_name: fn_nm,
                    ns: cur_uf.def_ns.clone(),
                    file: file_opt,
                    line: line_opt,
                    args: cur_args.clone(),
                    env: EnvFrame::default(),
                });
                let step_res = self.call_user_fn_inner(&cur_uf, &cur_args, cur_self.clone());
                self.debug_frames.pop();
                match step_res {
                    Ok(EvalFlow::RestartFrame {
                        frame_id: target_id,
                        new_args,
                    }) if target_id == frame_id => {
                        if let Some(nm) = cur_uf.name {
                            if let Some(new_val) =
                                self.resolve_symbol_in_ns_cached(cur_uf.def_ns_id, nm)
                            {
                                if let Some(h) = new_val.as_heap() {
                                    match &h.payload {
                                        HeapPayload::Closure { func_id, .. } => {
                                            cur_uf = self.get_user_fn_cached(*func_id as usize);
                                            cur_self = Some(new_val);
                                        }
                                        HeapPayload::BoxedClosure(arc) => {
                                            if let Some(u) = arc.downcast_ref::<UserFn>() {
                                                cur_uf = Arc::new(u.clone());
                                                cur_self = Some(new_val);
                                            }
                                        }
                                        _ => {}
                                    }
                                }
                            }
                        }
                        if let Some(na) = new_args {
                            cur_args = na;
                        }
                        continue;
                    }
                    other => break other,
                }
            };
            if let Some((prev_ns, prev_ns_id)) = saved_ns {
                self.current_ns = prev_ns;
                self.current_ns_id = prev_ns_id;
            }
            self.call_depth -= 1;
            return res;
        }

        // First call uses borrowed uf/args (zero extra allocation on non-tail calls).
        // Subsequent tail-call hops trampoline in O(1) stack & drop prior frames immediately!
        let mut res = self.call_user_fn_inner(uf, args, self_val);
        while let Ok(EvalFlow::TailCall(next_callee, next_args)) = res {
            if let Some(h) = next_callee.as_heap() {
                if let HeapPayload::Closure { func_id, .. } = &h.payload {
                    let fid = *func_id as usize;
                    if let Some(bc) = self.get_bc_fn_cached(fid).or_else(|| self.maybe_promote_bc_fn(fid)) {
                        if bc.accepts_arity(next_args.len()) {
                            res = crate::ec_vm::exec_bc_fn(self, &bc, &next_args).map(EvalFlow::Val);
                            continue;
                        }
                    }
                }
            }
            let next_uf: Option<Arc<UserFn>> = if let Some(h) = next_callee.as_heap() {
                match &h.payload {
                    HeapPayload::Closure { func_id, .. } => {
                        Some(self.get_user_fn_cached(*func_id as usize))
                    }
                    HeapPayload::BoxedClosure(arc) => {
                        Arc::clone(arc).downcast::<UserFn>().ok()
                    }
                    _ => None,
                }
            } else {
                None
            };
            let Some(next_uf) = next_uf else {
                res = self.apply_value_flow(&next_callee, &next_args);
                break;
            };
            if self.current_ns_id != next_uf.def_ns_id {
                if saved_ns.is_none() {
                    let prev_ns = std::mem::replace(&mut self.current_ns, next_uf.def_ns.clone());
                    let prev_ns_id = std::mem::replace(&mut self.current_ns_id, next_uf.def_ns_id);
                    saved_ns = Some((prev_ns, prev_ns_id));
                } else {
                    self.current_ns = next_uf.def_ns.clone();
                    self.current_ns_id = next_uf.def_ns_id;
                }
            }
            res = self.call_user_fn_inner(&next_uf, &next_args, Some(next_callee));
        }

        if let Some((prev_ns, prev_ns_id)) = saved_ns {
            self.current_ns = prev_ns;
            self.current_ns_id = prev_ns_id;
        }
        self.call_depth -= 1;
        res
    }

    fn call_user_fn_inner(&mut self, uf: &UserFn, args: &[Value], self_val: Option<Value>) -> Result<EvalFlow, String> {
        let multi = uf.clauses.len() > 1;
        let mut chosen_clause = None;
        let mut chosen_frame = None;
        for cl in &uf.clauses {
            let arity_ok = if cl.variadic.is_some() {
                args.len() >= cl.params.len()
            } else {
                args.len() == cl.params.len()
            };
            if !arity_ok {
                continue;
            }
            let mut frame = EnvFrame::from_parent_arc(uf.env.clone(), cl.params.len() + 1);
            if let (Some(nm), Some(ref sv)) = (uf.name, &self_val) {
                frame.insert_if_absent(nm, sv.clone());
            }
            let mut matched = true;
            for (i, pat) in cl.params.iter().enumerate() {
                if multi || is_literal_pattern(pat) {
                    if !self.try_match_pattern(pat, &args[i], &mut frame)? {
                        matched = false;
                        break;
                    }
                } else {
                    self.bind_pattern_val(pat, args[i].clone(), &mut frame)?;
                }
            }
            if !matched {
                continue;
            }
            if let Some(ref vpat) = cl.variadic {
                let rest = if args.len() > cl.params.len() {
                    Value::list_from_slice(&args[cl.params.len()..])
                } else {
                    Value::nil()
                };
                self.bind_pattern_val(vpat, rest, &mut frame)?;
            }
            if let Some(ref g) = cl.guard {
                let gval = match self.eval_flow(g, &frame)? {
                    EvalFlow::Val(v) => v,
                    other => return Ok(other),
                };
                if !gval.is_truthy() {
                    continue;
                }
            }
            chosen_clause = Some(cl);
            chosen_frame = Some(frame);
            break;
        }
        let Some(cl) = chosen_clause else {
            let nm = uf.name.map(atom_name).unwrap_or_else(|| "fn".into());
            let msg = format!(
                "FunctionClauseError: no matching clause for {}/{} (ns={})",
                nm,
                args.len(),
                &uf.def_ns
            );
            if self.condition_hook.is_some() && self.try_depth == 0 {
                let cond = Value::empty_map()
                    .map_assoc(Value::keyword("type"), Value::keyword("ec/wrong-arity"))
                    .map_assoc(Value::keyword("fn"), Value::string(&nm))
                    .map_assoc(Value::keyword("ns"), Value::string(&uf.def_ns))
                    .map_assoc(Value::keyword("argc"), Value::int(args.len() as i64))
                    .map_assoc(Value::keyword("args"), Value::vec(args.to_vec()))
                    .map_assoc(Value::keyword("arglists"), Self::extract_arglists_value(uf))
                    .map_assoc(Value::keyword("message"), Value::string(&msg));
                let cur_fid = self.debug_frames.last().map(|f| f.id).unwrap_or(0);
                match self.signal_eval_condition(cond)? {
                    HookAction::UseValue(v) => return Ok(EvalFlow::Val(v)),
                    HookAction::Retry => {
                        return Ok(EvalFlow::RestartFrame {
                            frame_id: cur_fid,
                            new_args: None,
                        });
                    }
                    HookAction::RetryWithArgs(na) => {
                        return Ok(EvalFlow::RestartFrame {
                            frame_id: cur_fid,
                            new_args: Some(na),
                        });
                    }
                    HookAction::RestartFrame { frame_id, new_args } => {
                        return Ok(EvalFlow::RestartFrame { frame_id, new_args });
                    }
                    HookAction::Abort => return Ok(EvalFlow::Abort),
                    HookAction::Decline => {}
                }
            }
            return Ok(EvalFlow::Throw(Value::string(&msg)));
        };
        let mut frame = chosen_frame.unwrap();
        if self.condition_hook.is_some() {
            if let Some(top) = self.debug_frames.last_mut() {
                top.env = frame.clone();
            }
        }
        loop {
            match self.eval_do_tail(&cl.body, &frame, true)? {
                EvalFlow::Val(v) => return Ok(EvalFlow::Val(v)),
                EvalFlow::Throw(e) => return Ok(EvalFlow::Throw(e)),
                EvalFlow::TailCall(c, a) => return Ok(EvalFlow::TailCall(c, a)),
                EvalFlow::RestartFrame { frame_id, new_args } => {
                    return Ok(EvalFlow::RestartFrame { frame_id, new_args });
                }
                EvalFlow::Abort => return Ok(EvalFlow::Abort),
                EvalFlow::Recur(new_vals) => {
                    for (i, pat) in cl.params.iter().enumerate() {
                        self.bind_pattern_val(
                            pat,
                            new_vals.get(i).cloned().unwrap_or_else(Value::nil),
                            &mut frame,
                        )?;
                    }
                    if let Some(ref vpat) = cl.variadic {
                        let rest = new_vals.get(cl.params.len()).cloned().unwrap_or_else(Value::nil);
                        self.bind_pattern_val(vpat, rest, &mut frame)?;
                    }
                    if self.condition_hook.is_some() {
                        if let Some(top) = self.debug_frames.last_mut() {
                            top.env = frame.clone();
                        }
                    }
                }
            }
        }
    }

    pub fn apply_value(&mut self, callee: &Value, args: &[Value]) -> Result<Value, String> {
        match self.apply_value_flow(callee, args)? {
            EvalFlow::Val(v) => Ok(v),
            EvalFlow::Throw(e) => Err(throw_to_err(e)),
            EvalFlow::Recur(_) => Err("escaped recur".into()),
            EvalFlow::TailCall(c, a) => self.apply_value(&c, &a),
            EvalFlow::RestartFrame { .. } => Err("unhandled restart-frame".into()),
            EvalFlow::Abort => Err("aborted".into()),
        }
    }

    fn cmp_with_opt(&mut self, cmp_opt: Option<&Value>, a: &Value, b: &Value) -> Result<std::cmp::Ordering, String> {
        use std::cmp::Ordering;
        let Some(cmp_fn) = cmp_opt else {
            return crate::value::cmp_clojure_checked(a, b);
        };
        let r = self.apply_value(cmp_fn, &[a.clone(), b.clone()])?;
        if let Some(bv) = r.as_bool() {
            if bv {
                return Ok(Ordering::Less);
            }
            let r2 = self.apply_value(cmp_fn, &[b.clone(), a.clone()])?;
            return Ok(if r2.as_bool() == Some(true) {
                Ordering::Greater
            } else {
                Ordering::Equal
            });
        }
        if let Some(n) = r.as_int() {
            return Ok(n.cmp(&0));
        }
        if let Some(f) = r.as_float() {
            return Ok(if f < 0.0 {
                Ordering::Less
            } else if f > 0.0 {
                Ordering::Greater
            } else {
                Ordering::Equal
            });
        }
        if let Some(ord) = crate::value::numeric_partial_cmp(&r, &Value::int(0)) {
            return Ok(ord);
        }
        Ok(Ordering::Equal)
    }

    fn map_get_opt_rt(&mut self, m: &Value, k: &Value) -> Result<Option<Value>, String> {
        match m.payload_ref() {
            Some(HeapPayload::SortedMap { entries, cmp }) if cmp.is_some() => {
                let entries = entries.clone();
                let cmp = cmp.clone();
                let mut lo = 0usize;
                let mut hi = entries.len();
                while lo < hi {
                    let mid = lo + (hi - lo) / 2;
                    match self.cmp_with_opt(cmp.as_ref(), &entries[mid].0, k)? {
                        std::cmp::Ordering::Less => lo = mid + 1,
                        std::cmp::Ordering::Greater => hi = mid,
                        std::cmp::Ordering::Equal => return Ok(Some(entries[mid].1.clone())),
                    }
                }
                Ok(None)
            }
            _ => {
                if m.map_contains_key(k) {
                    Ok(Some(m.map_get(k)))
                } else {
                    Ok(None)
                }
            }
        }
    }

    fn set_get_opt_rt(&mut self, s: &Value, k: &Value) -> Result<Option<Value>, String> {
        match s.payload_ref() {
            Some(HeapPayload::SortedSet { elems, cmp }) if cmp.is_some() => {
                let elems = elems.clone();
                let cmp = cmp.clone();
                let mut lo = 0usize;
                let mut hi = elems.len();
                while lo < hi {
                    let mid = lo + (hi - lo) / 2;
                    match self.cmp_with_opt(cmp.as_ref(), &elems[mid], k)? {
                        std::cmp::Ordering::Less => lo = mid + 1,
                        std::cmp::Ordering::Greater => hi = mid,
                        std::cmp::Ordering::Equal => return Ok(Some(elems[mid].clone())),
                    }
                }
                Ok(None)
            }
            _ => Ok(s.set_get(k)),
        }
    }

    fn map_assoc_rt(&mut self, m: Value, k: Value, v: Value) -> Result<Value, String> {
        if let Some(HeapPayload::SortedMap { entries, cmp }) = m.payload_ref() {
            let meta = m.meta();
            let cmp_cloned = cmp.clone();
            let mut next = entries.clone();
            if next.is_empty() {
                // Default sorted-map validates Comparable even for a single key.
                if cmp_cloned.is_none() && !crate::value::is_clojure_comparable(&k) {
                    return Err(format!("ClassCastException: {} cannot be cast to Comparable", k));
                }
                next.push((k, v));
                let out = Value::sorted_map(next, cmp_cloned);
                return Ok(if meta.is_nil() { out } else { out.with_meta(meta) });
            }
            let mut lo = 0usize;
            let mut hi = next.len();
            while lo < hi {
                let mid = lo + (hi - lo) / 2;
                match self.cmp_with_opt(cmp_cloned.as_ref(), &next[mid].0, &k)? {
                    std::cmp::Ordering::Less => lo = mid + 1,
                    std::cmp::Ordering::Greater => hi = mid,
                    std::cmp::Ordering::Equal => {
                        next[mid].1 = v;
                        let out = Value::sorted_map(next, cmp_cloned);
                        return Ok(if meta.is_nil() { out } else { out.with_meta(meta) });
                    }
                }
            }
            next.insert(lo, (k, v));
            let out = Value::sorted_map(next, cmp_cloned);
            return Ok(if meta.is_nil() { out } else { out.with_meta(meta) });
        }
        Ok(m.map_assoc(k, v))
    }

    fn map_dissoc_rt(&mut self, m: Value, k: &Value) -> Result<Value, String> {
        if let Some(HeapPayload::SortedMap { entries, cmp }) = m.payload_ref() {
            if let Some(cmp_fn) = cmp.clone() {
                let meta = m.meta();
                let mut lo = 0usize;
                let mut hi = entries.len();
                while lo < hi {
                    let mid = lo + (hi - lo) / 2;
                    match self.cmp_with_opt(Some(&cmp_fn), &entries[mid].0, k)? {
                        std::cmp::Ordering::Less => lo = mid + 1,
                        std::cmp::Ordering::Greater => hi = mid,
                        std::cmp::Ordering::Equal => {
                            let mut next = Vec::with_capacity(entries.len() - 1);
                            next.extend_from_slice(&entries[..mid]);
                            next.extend_from_slice(&entries[mid + 1..]);
                            let out = Value::sorted_map(next, Some(cmp_fn));
                            return Ok(if meta.is_nil() { out } else { out.with_meta(meta) });
                        }
                    }
                }
                return Ok(m);
            }
        }
        Ok(m.map_dissoc(k))
    }

    fn set_conj_rt(&mut self, s: Value, elem: Value) -> Result<Value, String> {
        if let Some(HeapPayload::SortedSet { elems, cmp }) = s.payload_ref() {
            let meta = s.meta();
            let cmp_cloned = cmp.clone();
            if elems.is_empty() {
                // Default sorted-set validates Comparable even for a single element.
                if cmp_cloned.is_none() && !crate::value::is_clojure_comparable(&elem) {
                    return Err(format!("ClassCastException: {} cannot be cast to Comparable", elem));
                }
                let out = Value::sorted_set(vec![elem], cmp_cloned);
                return Ok(if meta.is_nil() { out } else { out.with_meta(meta) });
            }
            let mut lo = 0usize;
            let mut hi = elems.len();
            while lo < hi {
                let mid = lo + (hi - lo) / 2;
                match self.cmp_with_opt(cmp_cloned.as_ref(), &elems[mid], &elem)? {
                    std::cmp::Ordering::Less => lo = mid + 1,
                    std::cmp::Ordering::Greater => hi = mid,
                    std::cmp::Ordering::Equal => return Ok(s),
                }
            }
            let mut next = Vec::with_capacity(elems.len() + 1);
            next.extend_from_slice(&elems[..lo]);
            next.push(elem);
            next.extend_from_slice(&elems[lo..]);
            let out = Value::sorted_set(next, cmp_cloned);
            return Ok(if meta.is_nil() { out } else { out.with_meta(meta) });
        }
        Ok(s.set_conj(elem))
    }

    fn apply_value_flow(&mut self, callee: &Value, args: &[Value]) -> Result<EvalFlow, String> {
        if let Some((prim_atom, fast_id)) = callee.as_prim() {
            if fast_id != 0 {
                if let Some(fop) = FastOp::from_u16(fast_id) {
                    if let Some(v) = self.try_fast_op(fop, args)? {
                        return Ok(EvalFlow::Val(v));
                    }
                }
            }
            return self.call_builtin_flow(&atom_name(prim_atom), args);
        }
        if let Some(p) = callee.payload_ref() {
            match p {
                HeapPayload::Closure { func_id, .. } => {
                    let fid = *func_id as usize;
                    if let Some(bc) = self.get_bc_fn_cached(fid) {
                        if bc.accepts_arity(args.len()) {
                            let res = crate::ec_vm::exec_bc_fn(self, &bc, args)?;
                            return Ok(EvalFlow::Val(res));
                        }
                    }
                    if let Some(arc_bc) = self.maybe_promote_bc_fn(fid) {
                        if arc_bc.accepts_arity(args.len()) {
                            let res = crate::ec_vm::exec_bc_fn(self, &arc_bc, args)?;
                            return Ok(EvalFlow::Val(res));
                        }
                    }
                    let uf = self.get_user_fn_cached(fid);
                    return self.call_user_fn_flow(&uf, args, Some(callee.clone()));
                }
                HeapPayload::BoxedClosure(arc) => {
                    let arc_cl = Arc::clone(arc);
                    if let Some(uf) = arc_cl.downcast_ref::<UserFn>() {
                        return self.call_user_fn_flow(uf, args, Some(callee.clone()));
                    }
                    return Err("invalid boxed closure".into());
                }
                HeapPayload::ChampMap(_)
                | HeapPayload::ShapeMap { .. }
                | HeapPayload::SortedMap { .. } => {
                    if let Some(k) = args.first() {
                        if let Some(v) = self.map_get_opt_rt(callee, k)? {
                            return Ok(EvalFlow::Val(v));
                        }
                        if args.len() >= 2 {
                            return Ok(EvalFlow::Val(args[1].clone()));
                        }
                        return Ok(EvalFlow::Val(Value::nil()));
                    }
                }
                HeapPayload::Set(_) | HeapPayload::SortedSet { .. } => {
                    if let Some(k) = args.first() {
                        let hit = self.set_get_opt_rt(callee, k)?.unwrap_or_else(Value::nil);
                        return Ok(EvalFlow::Val(hit));
                    }
                }
                HeapPayload::Vec(xs) => {
                    if args.len() == 1 {
                        if let Some(idx) = args[0].as_int() {
                            if idx >= 0 && (idx as usize) < xs.len() {
                                return Ok(EvalFlow::Val(xs[idx as usize].clone()));
                            }
                            return Err(format!("IndexOutOfBoundsException: {} (len {})", idx, xs.len()));
                        }
                        return Err(format!("Vector index must be integer, got {}", args[0]));
                    }
                }
                _ => {}
            }
        }
        if callee.as_atom().is_some() {
            if let Some(m) = args.first() {
                let v = m.map_get(callee);
                if v.is_nil() && args.len() >= 2 {
                    return Ok(EvalFlow::Val(args[1].clone()));
                }
                return Ok(EvalFlow::Val(v));
            }
        }
        if let Some(sym) = callee.as_symbol() {
            // If callee is a Var (`#'foo`), deref dynamically and apply the target!
            if callee.raw_meta().map_get(&Value::keyword("__ec_var")).is_truthy() {
                if let Some(resolved) = self.resolve_symbol(sym) {
                    if resolved.as_symbol() != Some(sym) {
                        return self.apply_value_flow(&resolved, args);
                    }
                }
            }
            let mut cur_args: Vec<Value> = args.to_vec();
            loop {
                // Check protocol dispatch (`defprotocol` / `defrecord` / `deftype` / `reify` / `extend-type`) via lock-free cache!
                let impls_opt = if self.is_protocol_sym_cached(sym) {
                    self.world.read().unwrap().protocols.get(&sym).cloned()
                } else {
                    None
                };
                if let Some(impls) = impls_opt {
                    if let Some(target) = cur_args.first() {
                        // 1. Reify inline method map
                        let rm = target.raw_meta();
                        if rm.is_map_like() {
                            let rimpls = rm.map_get(&Value::keyword("__ec_impls"));
                            if rimpls.is_map_like() {
                                let mfn = rimpls.map_get(&Value::keyword(&atom_name(sym)));
                                if !mfn.is_nil() {
                                    return self.apply_value_flow(&mfn, &cur_args);
                                }
                            }
                        }
                        // 2. Direct type impl (record/deftype/exact type)
                        let ttag = Self::value_type_tag(target);
                        if let Some(mfn) = impls.get(&ttag) {
                            return self.apply_value_flow(mfn, &cur_args);
                        }
                        // 3. `:extend-via-metadata true` lookup carried directly on protocol method value
                        let crm = callee.raw_meta();
                        let meta_ext = if crm.is_map_like()
                            && crm.map_get(&Value::keyword("__ec_proto_meta_ext")).is_truthy()
                        {
                            let qmsym = crm
                                .map_get(&Value::keyword("__ec_proto_qmsym"))
                                .as_symbol()
                                .unwrap_or(sym);
                            let pqname = crm
                                .map_get(&Value::keyword("__ec_proto_qname"))
                                .as_str_owned()
                                .unwrap_or_default();
                            Some((qmsym, pqname))
                        } else {
                            None
                        };
                        if let Some((qmsym, ref _pqname)) = meta_ext {
                            let um = target.meta();
                            if um.is_map_like() {
                                let mf = um.map_get(&Value::sym_id(qmsym));
                                let mf = if mf.is_nil() {
                                    um.map_get(&Value::sym_id(sym))
                                } else {
                                    mf
                                };
                                if !mf.is_nil() {
                                    return self.apply_value_flow(&mf, &cur_args);
                                }
                            }
                        }
                        // 4. Number & Object/default hierarchy fallback
                        let mfn = if matches!(ttag.as_str(), "int" | "float" | "ratio" | "decimal") {
                            impls.get("Number").or_else(|| impls.get("default"))
                        } else {
                            impls.get("default")
                        };
                        if let Some(mfn) = mfn {
                            return self.apply_value_flow(mfn, &cur_args);
                        }
                        let msg = if let Some((_, pqname)) = meta_ext {
                            format!(
                                "IllegalArgumentException: No implementation of method: :{} of protocol: #'{} found for class: {}",
                                atom_name(sym),
                                pqname,
                                ttag
                            )
                        } else {
                            format!("no protocol impl of `{}` for type `{}`", atom_name(sym), ttag)
                        };
                        if self.condition_hook.is_some() && self.try_depth == 0 {
                            let cond = Value::empty_map()
                                .map_assoc(Value::keyword("type"), Value::keyword("ec/no-protocol-impl"))
                                .map_assoc(Value::keyword("method"), Value::string(&atom_name(sym)))
                                .map_assoc(Value::keyword("type-tag"), Value::string(&ttag))
                                .map_assoc(Value::keyword("args"), Value::vec(cur_args.clone()))
                                .map_assoc(Value::keyword("ns"), Value::string(&self.current_ns))
                                .map_assoc(Value::keyword("message"), Value::string(&msg));
                            match self.signal_eval_condition(cond)? {
                                HookAction::Retry => continue,
                                HookAction::RetryWithArgs(na) => {
                                    cur_args = na;
                                    continue;
                                }
                                HookAction::UseValue(v) => return Ok(EvalFlow::Val(v)),
                                HookAction::RestartFrame { frame_id, new_args } => {
                                    return Ok(EvalFlow::RestartFrame { frame_id, new_args });
                                }
                                HookAction::Abort => return Ok(EvalFlow::Abort),
                                HookAction::Decline => {}
                            }
                        }
                        return Err(msg);
                    }
                }
                if let Some(&op) = fast_op_table().get(&sym) {
                    match self.try_fast_op(op, &cur_args) {
                        Ok(Some(v)) => return Ok(EvalFlow::Val(v)),
                        Ok(None) => {}
                        Err(msg) => {
                            if self.condition_hook.is_some() && self.try_depth == 0 {
                                let ml = msg.to_ascii_lowercase();
                                let ctype = if ml.contains("division by zero") || ml.contains("divide by zero") {
                                    "ec/div-by-zero"
                                } else if ml.contains("out of bounds") {
                                    "ec/index-oob"
                                } else {
                                    "ec/runtime-error"
                                };
                                let cond = Value::empty_map()
                                    .map_assoc(Value::keyword("type"), Value::keyword(ctype))
                                    .map_assoc(Value::keyword("op"), Value::string(&atom_name(sym)))
                                    .map_assoc(Value::keyword("args"), Value::vec(cur_args.clone()))
                                    .map_assoc(Value::keyword("ns"), Value::string(&self.current_ns))
                                    .map_assoc(Value::keyword("message"), Value::string(&msg));
                                match self.signal_eval_condition(cond)? {
                                    HookAction::UseValue(v) => return Ok(EvalFlow::Val(v)),
                                    HookAction::Retry => continue,
                                    HookAction::RetryWithArgs(na) => {
                                        cur_args = na;
                                        continue;
                                    }
                                    HookAction::RestartFrame { frame_id, new_args } => {
                                        return Ok(EvalFlow::RestartFrame { frame_id, new_args });
                                    }
                                    HookAction::Abort => return Ok(EvalFlow::Abort),
                                    HookAction::Decline => {}
                                }
                            }
                            return Err(msg);
                        }
                    }
                }
                if self.maybe_load_lazy_for_symbol(sym)? {
                    if let Some(resolved) = self.resolve_symbol_cached(sym) {
                        return self.apply_value_flow(&resolved, &cur_args);
                    }
                }
                let sym_name = atom_name(sym);
                match self.call_builtin_flow(&sym_name, &cur_args) {
                    Ok(flow) => return Ok(flow),
                    Err(msg) => {
                        if (cur_args.len() == 1 || cur_args.len() == 2)
                            && (cur_args[0].is_map_like() || cur_args[0].is_nil())
                            && msg.starts_with("unknown builtin/symbol:")
                        {
                            if let Some(hit) = self.map_get_opt_rt(&cur_args[0], callee)? {
                                return Ok(EvalFlow::Val(hit));
                            }
                            if cur_args.len() == 2 {
                                return Ok(EvalFlow::Val(cur_args[1].clone()));
                            }
                            return Ok(EvalFlow::Val(Value::nil()));
                        }
                        if self.condition_hook.is_some()
                            && self.try_depth == 0
                            && msg != "killed"
                            && msg != "aborted"
                            && msg != "fuel_budget_exceeded"
                        {
                            let is_unbound = msg.starts_with("unknown builtin/symbol: ");
                            let ml = msg.to_ascii_lowercase();
                            let ctype = if is_unbound {
                                "ec/unbound-symbol"
                            } else if ml.contains("division by zero") || ml.contains("divide by zero") {
                                "ec/div-by-zero"
                            } else if ml.contains("out of bounds") {
                                "ec/index-oob"
                            } else {
                                "ec/runtime-error"
                            };
                            let mut cond = Value::empty_map()
                                .map_assoc(Value::keyword("type"), Value::keyword(ctype))
                                .map_assoc(Value::keyword("op"), Value::string(&sym_name))
                                .map_assoc(Value::keyword("args"), Value::vec(cur_args.clone()))
                                .map_assoc(Value::keyword("ns"), Value::string(&self.current_ns))
                                .map_assoc(Value::keyword("message"), Value::string(&msg));
                            if is_unbound {
                                cond = cond.map_assoc(Value::keyword("sym"), Value::string(&sym_name));
                            }
                            match self.signal_eval_condition(cond)? {
                                HookAction::UseValue(v) => return Ok(EvalFlow::Val(v)),
                                HookAction::Retry => {
                                    if let Some(resolved) = self.resolve_symbol_cached(sym) {
                                        return self.apply_value_flow(&resolved, &cur_args);
                                    }
                                    continue;
                                }
                                HookAction::RetryWithArgs(na) => {
                                    cur_args = na;
                                    if let Some(resolved) = self.resolve_symbol_cached(sym) {
                                        return self.apply_value_flow(&resolved, &cur_args);
                                    }
                                    continue;
                                }
                                HookAction::RestartFrame { frame_id, new_args } => {
                                    return Ok(EvalFlow::RestartFrame { frame_id, new_args });
                                }
                                HookAction::Abort => return Ok(EvalFlow::Abort),
                                HookAction::Decline => {}
                            }
                        }
                        return Err(msg);
                    }
                }
            }
        }
        Err(format!("not callable: {}", callee))
    }

    pub(crate) fn is_special_form(sym: AtomId) -> bool {
        SpecialAtoms::get().is_special(sym)
    }

    pub(crate) fn is_known_builtin(&self, name: &str) -> bool {
        matches!(
            name,
            "+" | "-" | "*" | "quot" | "rem" | "inc" | "dec" | "<" | "<=" | ">" | ">=" | "="
                | "not=" | "not" | "list" | "list*" | "reader-macro!" | "even?" | "odd?" | "vec" | "vector" | "cons" | "first" | "rest" | "next"
                | "second" | "concat" | "reverse" | "count" | "empty?" | "nth" | "conj" | "assoc" | "dissoc" | "into" | "merge" | "select-keys"
                | "get" | "contains?" | "keys" | "vals" | "seq" | "set" | "hash-map" | "sorted-map" | "sorted-set" | "meta" | "with-meta"
                | "str" | "map" | "mapv" | "filter" | "reduce" | "apply" | "take" | "drop"
                | "iterate" | "repeat" | "range" | "atom" | "atom?" | "reset!" | "swap!" | "reset-vals!" | "swap-vals!" | "add-watch" | "remove-watch" | "println"
        )
    }


    #[inline]
    pub(crate) fn is_eduction_val(v: &Value) -> bool {
        v.is_map_like()
            && v.map_len() == 3
            && v.map_get(&Value::keyword("__type")) == Value::keyword("eduction")
    }

    #[inline]
    fn is_seq_like_for_eq(v: &Value) -> bool {
        v.is_empty_list()
            || matches!(
                v.payload_ref(),
                Some(HeapPayload::Cons(_, _) | HeapPayload::Vec(_) | HeapPayload::LazySeq(_))
            )
            || Self::is_eduction_val(v)
    }

    #[inline]
    pub(crate) fn needs_lazy_eq(a: &Value, b: &Value) -> bool {
        matches!(
            a.payload_ref(),
            Some(HeapPayload::LazySeq(_) | HeapPayload::Cons(_, _))
        ) || matches!(
            b.payload_ref(),
            Some(HeapPayload::LazySeq(_) | HeapPayload::Cons(_, _))
        ) || Self::is_eduction_val(a)
            || Self::is_eduction_val(b)
    }

    /// Clojure structural equality with streaming `LazySeq` support (short-circuits
    /// on first mismatch, never treats empty `LazySeq` as equal to `nil`).
    pub(crate) fn values_eq(&mut self, a: &Value, b: &Value) -> Result<bool, String> {
        if a.raw_bits() == b.raw_bits() {
            return Ok(!a.is_nan_float());
        }
        if !a.is_heap_ref() && !b.is_heap_ref() {
            return Ok(a == b);
        }
        if a.is_nil() || b.is_nil() {
            return Ok(a.is_nil() && b.is_nil());
        }
        let a_seq = Self::is_seq_like_for_eq(a);
        let b_seq = Self::is_seq_like_for_eq(b);
        if a_seq || b_seq {
            if !(a_seq && b_seq) {
                return Ok(false);
            }
            if !Self::needs_lazy_eq(a, b) {
                if let (Some(HeapPayload::Vec(xa)), Some(HeapPayload::Vec(xb))) =
                    (a.payload_ref(), b.payload_ref())
                {
                    if xa.len() != xb.len() {
                        return Ok(false);
                    }
                    let xa = xa.clone();
                    let xb = xb.clone();
                    for (ea, eb) in xa.iter().zip(xb.iter()) {
                        if !self.values_eq(ea, eb)? {
                            return Ok(false);
                        }
                    }
                    return Ok(true);
                }
                return Ok(a == b);
            }
            let mut ca = if Self::is_eduction_val(a) {
                if let Some(f) = self.resolve_symbol(intern_atom("ec.core.lazy/eduction-seq")) {
                    self.apply_value(&f, &[a.clone()])?
                } else {
                    a.clone()
                }
            } else {
                a.clone()
            };
            let mut cb = if Self::is_eduction_val(b) {
                if let Some(f) = self.resolve_symbol(intern_atom("ec.core.lazy/eduction-seq")) {
                    self.apply_value(&f, &[b.clone()])?
                } else {
                    b.clone()
                }
            } else {
                b.clone()
            };
            let mut ia: usize = 0;
            let mut ib: usize = 0;
            loop {
                let fa = self.force_lazy(&ca)?;
                let fb = self.force_lazy(&cb)?;
                let (ea, next_a) = match fa.payload_ref() {
                    Some(HeapPayload::Vec(xs)) => {
                        if ia < xs.len() {
                            let elem = xs[ia].clone();
                            ia += 1;
                            (Some(elem), None)
                        } else {
                            (None, None)
                        }
                    }
                    Some(HeapPayload::Cons(hd, tl)) => (Some(hd.clone()), Some(tl.clone())),
                    _ => (None, None),
                };
                let (eb, next_b) = match fb.payload_ref() {
                    Some(HeapPayload::Vec(xs)) => {
                        if ib < xs.len() {
                            let elem = xs[ib].clone();
                            ib += 1;
                            (Some(elem), None)
                        } else {
                            (None, None)
                        }
                    }
                    Some(HeapPayload::Cons(hd, tl)) => (Some(hd.clone()), Some(tl.clone())),
                    _ => (None, None),
                };
                match (ea, eb) {
                    (None, None) => return Ok(true),
                    (Some(ha), Some(hb)) => {
                        if !self.values_eq(&ha, &hb)? {
                            return Ok(false);
                        }
                        if let Some(na) = next_a {
                            ca = na;
                        }
                        if let Some(nb) = next_b {
                            cb = nb;
                        }
                    }
                    _ => return Ok(false),
                }
            }
        }
        Ok(a == b)
    }

    /// O(1) direct integer-indexed fast-op dispatch for `ec_vm::Op::CallPrim`
    /// and `Op::CallDynamic` on `Value::Prim`. Zero `atom_name` string lookup or `RwLock`.
    #[inline]
    pub(crate) fn call_fast_op_id(&mut self, fast_id: u16, args: &[Value]) -> Result<Value, String> {
        if let Some(op) = FastOp::from_u16(fast_id) {
            if let Some(v) = self.try_fast_op(op, args)? {
                return Ok(v);
            }
            return self.call_symbol_builtin(op.canonical_atom(), args);
        }
        Err(format!("unknown fast_op id: {}", fast_id))
    }

    fn try_fast_op(&mut self, op: FastOp, args: &[Value]) -> Result<Option<Value>, String> {
        match op {
            FastOp::NilP => Ok(Some(Value::bool(args.first().map(|v| v.is_nil()).unwrap_or(true)))),
            FastOp::SomeP => Ok(Some(Value::bool(args.first().map(|v| !v.is_nil()).unwrap_or(false)))),
            FastOp::Not => Ok(Some(Value::bool(args.first().map(|v| !v.is_truthy()).unwrap_or(true)))),
            FastOp::Eq if args.len() == 2 => {
                if Self::needs_lazy_eq(&args[0], &args[1]) {
                    Ok(Some(Value::bool(self.values_eq(&args[0], &args[1])?)))
                } else {
                    Ok(Some(Value::bool(args[0] == args[1])))
                }
            }
            FastOp::NotEq if args.len() == 2 => {
                if Self::needs_lazy_eq(&args[0], &args[1]) {
                    Ok(Some(Value::bool(!self.values_eq(&args[0], &args[1])?)))
                } else {
                    Ok(Some(Value::bool(args[0] != args[1])))
                }
            }
            FastOp::Add if args.len() == 2 => {
                if let (Some(a), Some(b)) = (args[0].as_int(), args[1].as_int()) {
                    if let Some(s) = a.checked_add(b) {
                        return Ok(Some(Value::int(s)));
                    }
                }
                Ok(None)
            }
            FastOp::Sub if args.len() == 2 => {
                if let (Some(a), Some(b)) = (args[0].as_int(), args[1].as_int()) {
                    if let Some(s) = a.checked_sub(b) {
                        return Ok(Some(Value::int(s)));
                    }
                }
                Ok(None)
            }
            FastOp::Mul if args.len() == 2 => {
                if let (Some(a), Some(b)) = (args[0].as_int(), args[1].as_int()) {
                    if let Some(s) = a.checked_mul(b) {
                        return Ok(Some(Value::int(s)));
                    }
                }
                Ok(None)
            }
            FastOp::Lt if args.len() == 2 => {
                if let (Some(a), Some(b)) = (args[0].as_int(), args[1].as_int()) {
                    return Ok(Some(Value::bool(a < b)));
                }
                Ok(None)
            }
            FastOp::Gt if args.len() == 2 => {
                if let (Some(a), Some(b)) = (args[0].as_int(), args[1].as_int()) {
                    return Ok(Some(Value::bool(a > b)));
                }
                Ok(None)
            }
            FastOp::Le if args.len() == 2 => {
                if let (Some(a), Some(b)) = (args[0].as_int(), args[1].as_int()) {
                    return Ok(Some(Value::bool(a <= b)));
                }
                Ok(None)
            }
            FastOp::Ge if args.len() == 2 => {
                if let (Some(a), Some(b)) = (args[0].as_int(), args[1].as_int()) {
                    return Ok(Some(Value::bool(a >= b)));
                }
                Ok(None)
            }
            FastOp::Inc if args.len() == 1 => {
                if let Some(a) = args[0].as_int() {
                    if let Some(s) = a.checked_add(1) {
                        return Ok(Some(Value::int(s)));
                    }
                }
                Ok(None)
            }
            FastOp::Dec if args.len() == 1 => {
                if let Some(a) = args[0].as_int() {
                    if let Some(s) = a.checked_sub(1) {
                        return Ok(Some(Value::int(s)));
                    }
                }
                Ok(None)
            }
            FastOp::StringP if args.len() == 1 => Ok(Some(Value::bool(
                args[0].is_short_str()
                    || matches!(
                        args[0].as_heap().map(|h| &h.payload),
                        Some(HeapPayload::Str { .. } | HeapPayload::Bytes { .. })
                    ),
            ))),
            FastOp::KeywordP if args.len() == 1 => Ok(Some(Value::bool(args[0].as_atom().is_some()))),
            FastOp::VectorP if args.len() == 1 => Ok(Some(Value::bool(
                matches!(args[0].payload_ref(), Some(HeapPayload::Vec(_)))
                    && !args[0]
                        .raw_meta()
                        .map_get(&Value::keyword("__ec_queue"))
                        .is_truthy(),
            ))),
            FastOp::MapP if args.len() == 1 => Ok(Some(Value::bool(args[0].is_map_like()))),
            FastOp::Get if args.len() == 2 || args.len() == 3 => {
                let m = &args[0];
                if m.is_nil() {
                    return Ok(Some(args.get(2).cloned().unwrap_or_else(Value::nil)));
                }
                if let Some(p) = m.payload_ref() {
                    match p {
                        HeapPayload::ChampMap(_) | HeapPayload::ShapeMap { .. } => {
                            let v = m.map_get(&args[1]);
                            if v.is_nil() && args.len() == 3 && !m.map_contains_key(&args[1]) {
                                return Ok(Some(args[2].clone()));
                            }
                            return Ok(Some(v));
                        }
                        HeapPayload::SortedMap { .. } => {
                            if let Some(v) = self.map_get_opt_rt(m, &args[1])? {
                                return Ok(Some(v));
                            }
                            return Ok(Some(args.get(2).cloned().unwrap_or_else(Value::nil)));
                        }
                        HeapPayload::Vec(xs) => {
                            if let Some(i) = args[1].as_int() {
                                if i >= 0 && (i as usize) < xs.len() {
                                    return Ok(Some(xs[i as usize].clone()));
                                }
                            }
                            return Ok(Some(args.get(2).cloned().unwrap_or_else(Value::nil)));
                        }
                        _ => {}
                    }
                }
                Ok(None)
            }
            FastOp::Assoc if args.len() >= 3 && (args.len() - 1) % 2 == 0 => {
                let m = &args[0];
                if m.is_nil()
                    || matches!(
                        m.payload_ref(),
                        Some(HeapPayload::ChampMap(_) | HeapPayload::ShapeMap { .. })
                    )
                {
                    let mut out = if m.is_nil() { Value::empty_map() } else { m.clone() };
                    let mut i = 1;
                    while i + 1 < args.len() {
                        out = out.map_assoc(args[i].clone(), args[i + 1].clone());
                        i += 2;
                    }
                    return Ok(Some(out));
                }
                Ok(None)
            }
            FastOp::Conj if args.len() == 2 => {
                if matches!(args[0].payload_ref(), Some(HeapPayload::Vec(_))) {
                    return Ok(Some(args[0].clone().vec_conj(args[1].clone())));
                }
                Ok(None)
            }
            FastOp::Count if args.len() == 1 => {
                if args[0].is_nil() || args[0].is_empty_list() {
                    return Ok(Some(Value::int(0)));
                }
                if let Some(p) = args[0].payload_ref() {
                    match p {
                        HeapPayload::Vec(xs) => return Ok(Some(Value::int(xs.len() as i64))),
                        HeapPayload::Tuple(xs) => return Ok(Some(Value::int(xs.len() as i64))),
                        HeapPayload::Str { buf, start, len } => {
                            let s = std::str::from_utf8(&buf[*start as usize..(*start + *len) as usize]).unwrap_or("");
                            return Ok(Some(Value::int(s.chars().count() as i64)));
                        }
                        HeapPayload::Set(n) => return Ok(Some(Value::int(n.count as i64))),
                        HeapPayload::SortedSet { elems, .. } => return Ok(Some(Value::int(elems.len() as i64))),
                        HeapPayload::ChampMap(n) => return Ok(Some(Value::int(n.count as i64))),
                        HeapPayload::ShapeMap { values, .. } => return Ok(Some(Value::int(values.len() as i64))),
                        HeapPayload::SortedMap { entries, .. } => return Ok(Some(Value::int(entries.len() as i64))),
                        _ => {}
                    }
                }
                Ok(None)
            }
            FastOp::First if args.len() == 1 => {
                if args[0].is_nil() || args[0].is_empty_list() {
                    return Ok(Some(Value::nil()));
                }
                if let Some(p) = args[0].payload_ref() {
                    match p {
                        HeapPayload::Vec(xs) => return Ok(Some(xs.first().cloned().unwrap_or_else(Value::nil))),
                        HeapPayload::Tuple(xs) => return Ok(Some(xs.first().cloned().unwrap_or_else(Value::nil))),
                        HeapPayload::Cons(hd, _) => return Ok(Some(hd.clone())),
                        _ => {}
                    }
                }
                Ok(None)
            }
            FastOp::Second if args.len() == 1 => {
                if let Some(p) = args[0].payload_ref() {
                    match p {
                        HeapPayload::Vec(xs) => return Ok(Some(xs.get(1).cloned().unwrap_or_else(Value::nil))),
                        HeapPayload::Tuple(xs) => return Ok(Some(xs.get(1).cloned().unwrap_or_else(Value::nil))),
                        _ => {}
                    }
                }
                Ok(None)
            }
            FastOp::Rest if args.len() == 1 => {
                if args[0].is_nil() || args[0].is_empty_list() {
                    return Ok(Some(Value::empty_list()));
                }
                if let Some(p) = args[0].payload_ref() {
                    match p {
                        HeapPayload::Cons(_, tl) => return Ok(Some(tl.clone())),
                        HeapPayload::Vec(xs) => {
                            return Ok(Some(if xs.len() <= 1 { Value::empty_list() } else { Value::list_from_slice(&xs[1..]) }));
                        }
                        HeapPayload::Tuple(xs) => {
                            return Ok(Some(if xs.len() <= 1 { Value::empty_list() } else { Value::list_from_slice(&xs[1..]) }));
                        }
                        _ => {}
                    }
                }
                Ok(None)
            }
            FastOp::Nth if args.len() == 2 || args.len() == 3 => {
                if let (Some(p), Some(idx)) = (args[0].payload_ref(), args[1].as_int()) {
                    let slice_opt: Option<&[Value]> = match p {
                        HeapPayload::Vec(xs) => Some(xs.as_slice()),
                        HeapPayload::Tuple(xs) => Some(xs.as_ref()),
                        _ => None,
                    };
                    if let Some(xs) = slice_opt {
                        if idx >= 0 && (idx as usize) < xs.len() {
                            return Ok(Some(xs[idx as usize].clone()));
                        } else if args.len() == 3 {
                            return Ok(Some(args[2].clone()));
                        }
                    }
                }
                Ok(None)
            }
            FastOp::EmptyP if args.len() == 1 => {
                if args[0].is_nil() || args[0].is_empty_list() {
                    return Ok(Some(Value::bool(true)));
                }
                if let Some(p) = args[0].payload_ref() {
                    match p {
                        HeapPayload::Vec(xs) => return Ok(Some(Value::bool(xs.is_empty()))),
                        HeapPayload::Tuple(xs) => return Ok(Some(Value::bool(xs.is_empty()))),
                        HeapPayload::Cons(_, _) => return Ok(Some(Value::bool(false))),
                        HeapPayload::Str { len, .. } => return Ok(Some(Value::bool(*len == 0))),
                        HeapPayload::Set(n) => return Ok(Some(Value::bool(n.count == 0))),
                        HeapPayload::SortedSet { elems, .. } => return Ok(Some(Value::bool(elems.is_empty()))),
                        HeapPayload::ChampMap(m) => return Ok(Some(Value::bool(m.count == 0))),
                        HeapPayload::ShapeMap { values, .. } => return Ok(Some(Value::bool(values.is_empty()))),
                        HeapPayload::SortedMap { entries, .. } => return Ok(Some(Value::bool(entries.is_empty()))),
                        _ => {}
                    }
                }
                Ok(None)
            }
            FastOp::Str => {
                let has_bytes = args.iter().any(|a| {
                    matches!(a.as_heap().map(|h| &h.payload), Some(HeapPayload::Bytes { .. }))
                });
                if !has_bytes {
                    let mut out = String::new();
                    for a in args {
                        if !a.is_nil() {
                            if let Some(s) = a.as_str_owned() {
                                out.push_str(&s);
                            } else {
                                use std::fmt::Write;
                                let _ = write!(out, "{}", a);
                            }
                        }
                    }
                    Ok(Some(Value::string(&out)))
                } else {
                    let mut out = Vec::new();
                    for a in args {
                        if !a.is_nil() {
                            if let Some(s) = a.as_str_owned() {
                                out.extend_from_slice(s.as_bytes());
                            } else if let Some(h) = a.as_heap() {
                                match &h.payload {
                                    HeapPayload::Bytes { buf, start, len }
                                    | HeapPayload::Str { buf, start, len } => {
                                        out.extend_from_slice(&buf[*start as usize..(*start + *len) as usize]);
                                    }
                                    _ => out.extend_from_slice(format!("{}", a).as_bytes()),
                                }
                            } else {
                                out.extend_from_slice(format!("{}", a).as_bytes());
                            }
                        }
                    }
                    match std::str::from_utf8(&out) {
                        Ok(s) => Ok(Some(Value::string(s))),
                        Err(_) => Ok(Some(Value::bytes(&out))),
                    }
                }
            }
            FastOp::Quot if args.len() == 2 => {
                if let (Some(a), Some(b)) = (args[0].as_int(), args[1].as_int()) {
                    if b == 0 {
                        return Err("division by zero".into());
                    }
                    return Ok(a.checked_div(b).map(Value::int));
                }
                Ok(None)
            }
            FastOp::Rem if args.len() == 2 => {
                if let (Some(a), Some(b)) = (args[0].as_int(), args[1].as_int()) {
                    if b == 0 {
                        return Err("division by zero".into());
                    }
                    return Ok(Some(Value::int(a.wrapping_rem(b))));
                }
                Ok(None)
            }
            FastOp::BitAnd if args.len() == 2 => {
                if let (Some(a), Some(b)) = (args[0].as_int(), args[1].as_int()) {
                    return Ok(Some(Value::int(a & b)));
                }
                Ok(None)
            }
            FastOp::BitOr if args.len() == 2 => {
                if let (Some(a), Some(b)) = (args[0].as_int(), args[1].as_int()) {
                    return Ok(Some(Value::int(a | b)));
                }
                Ok(None)
            }
            FastOp::BitXor if args.len() == 2 => {
                if let (Some(a), Some(b)) = (args[0].as_int(), args[1].as_int()) {
                    return Ok(Some(Value::int(a ^ b)));
                }
                Ok(None)
            }
            FastOp::BitShiftLeft if args.len() == 2 => {
                if let (Some(a), Some(b)) = (args[0].as_int(), args[1].as_int()) {
                    return Ok(Some(Value::int(a.wrapping_shl(b as u32))));
                }
                Ok(None)
            }
            FastOp::BitShiftRight if args.len() == 2 => {
                if let (Some(a), Some(b)) = (args[0].as_int(), args[1].as_int()) {
                    return Ok(Some(Value::int(a.wrapping_shr(b as u32))));
                }
                Ok(None)
            }
            FastOp::Compare if args.len() == 2 => {
                let c = match cmp_vals(&args[0], &args[1]) {
                    std::cmp::Ordering::Less => -1,
                    std::cmp::Ordering::Equal => 0,
                    std::cmp::Ordering::Greater => 1,
                };
                Ok(Some(Value::int(c)))
            }
            FastOp::StrLen if args.len() == 1 => {
                let v = &args[0];
                if v.is_short_str() {
                    let (buf, len) = v.short_str_bytes();
                    let bytes = &buf[..len];
                    let cnt = if bytes.is_ascii() {
                        len
                    } else {
                        std::str::from_utf8(bytes).map(|s| s.chars().count()).unwrap_or(len)
                    };
                    return Ok(Some(Value::int(cnt as i64)));
                }
                if let Some(h) = v.as_heap() {
                    if let HeapPayload::Str { buf, start, len } = &h.payload {
                        let bytes = &buf[*start as usize..(*start + *len) as usize];
                        let cnt = if bytes.is_ascii() {
                            *len as usize
                        } else {
                            std::str::from_utf8(bytes).map(|s| s.chars().count()).unwrap_or(*len as usize)
                        };
                        return Ok(Some(Value::int(cnt as i64)));
                    }
                }
                Ok(None)
            }
            FastOp::StrStartsWith if args.len() == 2 => {
                let sb0;
                let b0: Option<&[u8]> = if args[0].is_short_str() {
                    let (buf, len) = args[0].short_str_bytes();
                    sb0 = buf;
                    Some(&sb0[..len])
                } else if let Some(h) = args[0].as_heap() {
                    match &h.payload {
                        HeapPayload::Str { buf, start, len } => Some(&buf[*start as usize..(*start + *len) as usize]),
                        _ => None,
                    }
                } else {
                    None
                };
                let sb1;
                let b1: Option<&[u8]> = if args[1].is_short_str() {
                    let (buf, len) = args[1].short_str_bytes();
                    sb1 = buf;
                    Some(&sb1[..len])
                } else if let Some(h) = args[1].as_heap() {
                    match &h.payload {
                        HeapPayload::Str { buf, start, len } => Some(&buf[*start as usize..(*start + *len) as usize]),
                        _ => None,
                    }
                } else {
                    None
                };
                if let (Some(s), Some(p)) = (b0, b1) {
                    return Ok(Some(Value::bool(s.starts_with(p))));
                }
                Ok(None)
            }
            FastOp::StrEndsWith if args.len() == 2 => {
                let sb0;
                let b0: Option<&[u8]> = if args[0].is_short_str() {
                    let (buf, len) = args[0].short_str_bytes();
                    sb0 = buf;
                    Some(&sb0[..len])
                } else if let Some(h) = args[0].as_heap() {
                    match &h.payload {
                        HeapPayload::Str { buf, start, len } => Some(&buf[*start as usize..(*start + *len) as usize]),
                        _ => None,
                    }
                } else {
                    None
                };
                let sb1;
                let b1: Option<&[u8]> = if args[1].is_short_str() {
                    let (buf, len) = args[1].short_str_bytes();
                    sb1 = buf;
                    Some(&sb1[..len])
                } else if let Some(h) = args[1].as_heap() {
                    match &h.payload {
                        HeapPayload::Str { buf, start, len } => Some(&buf[*start as usize..(*start + *len) as usize]),
                        _ => None,
                    }
                } else {
                    None
                };
                if let (Some(s), Some(p)) = (b0, b1) {
                    return Ok(Some(Value::bool(s.ends_with(p))));
                }
                Ok(None)
            }
            FastOp::HtmlRender if args.len() == 1 => {
                let html = crate::html_ec::render_hiccup(self, &args[0])?;
                Ok(Some(Value::string(&html)))
            }
            FastOp::HtmlEscape if args.len() == 1 => {
                let s = if let Some(st) = args[0].as_str_owned() {
                    st
                } else if args[0].is_nil() {
                    String::new()
                } else {
                    format!("{}", args[0])
                };
                Ok(Some(Value::string(&crate::html_ec::escape_html(&s))))
            }
            FastOp::HtmlRealize if args.len() == 1 => {
                Ok(Some(crate::html_ec::realize_tree(self, &args[0])?))
            }
            FastOp::TimeFromUnix if args.len() == 1 || args.len() == 2 => {
                let n = args[0].as_int().unwrap_or(0);
                let unit_owned = args.get(1).and_then(|v| v.as_atom()).map(atom_name);
                let unit = unit_owned.as_deref().unwrap_or("second");
                static KW_OK: OnceLock<Value> = OnceLock::new();
                let ok = KW_OK.get_or_init(|| Value::keyword("ok"));
                Ok(Some(Value::vec(vec![
                    ok.clone(),
                    crate::civil_time::datetime_map_from_unix(n, unit),
                ])))
            }
            FastOp::TimeToUnix if args.len() == 1 || args.len() == 2 => {
                let unit_owned = args.get(1).and_then(|v| v.as_atom()).map(atom_name);
                let unit = unit_owned.as_deref().unwrap_or("second");
                Ok(Some(Value::int(crate::civil_time::datetime_to_unix(&args[0], unit))))
            }
            _ => Ok(None),
        }
    }

    fn call_builtin_flow(&mut self, name: &str, args: &[Value]) -> Result<EvalFlow, String> {
        match name {
            "ec.core.conditions/raise" => {
                return Ok(EvalFlow::Throw(args.get(1).cloned().unwrap_or_else(Value::nil)));
            }
            "ec.core.conditions/error" | "ec.core.conditions/throw" => {
                return Ok(EvalFlow::Throw(
                    args.first().cloned().unwrap_or_else(Value::nil),
                ));
            }
            _ => {}
        }
        let v = self.call_builtin(name, args)?;
        Ok(EvalFlow::Val(v))
    }

    pub(crate) fn namespace_names(&self) -> Value {
        let w = self.world.read().unwrap();
        let mut set: std::collections::BTreeSet<String> = w.loaded_ns.iter().cloned().collect();
        for k in w.ns_vars.keys() {
            set.insert(k.clone());
        }
        for k in w.ns_macros.keys() {
            set.insert(k.clone());
        }
        set.insert(self.current_ns.clone());
        Value::vec(set.into_iter().map(|s| Value::string(&s)).collect())
    }

    pub(crate) fn namespace_vars(&self, ns: &str) -> Value {
        let w = self.world.read().unwrap();
        let mut set: std::collections::BTreeSet<String> = std::collections::BTreeSet::new();
        if let Some(m) = w.ns_vars.get(ns) {
            for &k in m.keys() {
                set.insert(atom_name(k));
            }
        }
        if let Some(m) = w.ns_macros.get(ns) {
            for &k in m.keys() {
                set.insert(atom_name(k));
            }
        }
        Value::vec(set.into_iter().map(|s| Value::string(&s)).collect())
    }

    /// Fast-path builtin dispatch for `ec_vm::Op::CallBuiltin`.
    pub fn call_symbol_builtin(&mut self, sym: AtomId, args: &[Value]) -> Result<Value, String> {
        if let Some(&op) = fast_op_table().get(&sym) {
            if let Some(v) = self.try_fast_op(op, args)? {
                return Ok(v);
            }
        }
        let name = atom_name(sym);
        // Private lowering for a lexical call with a linked alternative.
        // Share the interpreter's arity test (including callable data).
        if name == "ec.vm/select-callee" {
            if let [local, fallback, arity] = args {
                let n = arity.as_int().ok_or("invalid call arity")?;
                return Ok(if self.accepts_arity(local, n as usize) {
                    local.clone()
                } else {
                    fallback.clone()
                });
            }
            return Err("expected local, fallback and arity".into());
        }
        self.call_builtin(&name, args)
    }

    pub(crate) fn call_builtin(&mut self, raw_name: &str, args: &[Value]) -> Result<Value, String> {
        let name = raw_name
            .strip_prefix("core/")
            .or_else(|| raw_name.strip_prefix("ec.core/"))
            .or_else(|| raw_name.strip_prefix("bl.core/"))
            .or_else(|| raw_name.strip_prefix("clojure.core/"))
            .or_else(|| raw_name.strip_prefix("cljs.core/"))
            .unwrap_or(raw_name);
        match name {
            "+" | "ec.core.numbers/+" => {
                if args.is_empty() {
                    return Ok(Value::int(0));
                }
                if args.len() == 1 {
                    return Ok(args[0].clone());
                }
                let mut acc = args[0].clone();
                for a in &args[1..] {
                    acc = self.apply_math_context(numeric_add(&acc, a)?)?;
                }
                Ok(acc)
            }
            "-" | "ec.core.numbers/-" => {
                if args.is_empty() {
                    return Err("- requires at least 1 arg".into());
                }
                if args.len() == 1 {
                    return numeric_neg(&args[0]);
                }
                let mut acc = args[0].clone();
                for a in &args[1..] {
                    acc = self.apply_math_context(numeric_sub(&acc, a)?)?;
                }
                Ok(acc)
            }
            "*" | "ec.core.numbers/*" => {
                if args.is_empty() {
                    return Ok(Value::int(1));
                }
                if args.len() == 1 {
                    return Ok(args[0].clone());
                }
                let mut acc = args[0].clone();
                for a in &args[1..] {
                    acc = self.apply_math_context(numeric_mul(&acc, a)?)?;
                }
                Ok(acc)
            }
            "/" | "ec.core.numbers//" => {
                if args.is_empty() {
                    return Err("/ requires at least 1 arg".into());
                }
                let div_pair = |a: &Value, b: &Value| -> Result<Value, String> {
                    if matches!(a.payload_ref(), Some(HeapPayload::Decimal(_)))
                        || matches!(b.payload_ref(), Some(HeapPayload::Decimal(_)))
                    {
                        if let Some((prec, mode)) = self.active_math_context() {
                            let to_dec = |v: &Value| -> Result<crate::numeric::Decimal, String> {
                                if let Some(d) = v.as_decimal() {
                                    Ok(d.clone())
                                } else if let Some(bi) = v.as_bigint() {
                                    Ok(crate::numeric::Decimal::from_bigint(bi))
                                } else if let Some(i) = v.as_int() {
                                    Ok(crate::numeric::Decimal::from_bigint(crate::numeric::BigInt::from_i64(i)))
                                } else if let Some(f) = v.as_float() {
                                    crate::numeric::Decimal::parse(&format!("{}", f))
                                } else {
                                    Err(format!("BigDecimal coercion failed: {}", v))
                                }
                            };
                            let da = to_dec(a)?;
                            let db = to_dec(b)?;
                            return Ok(Value::decimal(da.div_with_context(&db, prec, &mode)?));
                        }
                    }
                    numeric_div(a, b)
                };
                if args.len() == 1 {
                    return div_pair(&Value::int(1), &args[0]);
                }
                let mut acc = args[0].clone();
                for a in &args[1..] {
                    acc = div_pair(&acc, a)?;
                }
                Ok(acc)
            }
            "quot" | "ec.core.numbers/quot" => {
                if args.len() < 2 { return Err("quot requires 2 args".into()); }
                if let (Some(a), Some(b)) = (args[0].as_bigint(), args[1].as_bigint()) {
                    let (q, _) = a.div_rem(&b)?;
                    return Ok(Value::bigint(q));
                }
                if let (Some(a), Some(b)) = (numeric_as_f64(&args[0]), numeric_as_f64(&args[1])) {
                    if b == 0.0 {
                        return Err("ArithmeticException: Divide by zero".into());
                    }
                    return Ok(Value::float((a / b).trunc()));
                }
                Err(format!("quot: non-number args {} and {}", args[0], args[1]))
            }
            "rem" | "ec.core.numbers/rem" => {
                if args.len() < 2 { return Err("rem requires 2 args".into()); }
                if let (Some(a), Some(b)) = (args[0].as_bigint(), args[1].as_bigint()) {
                    let (_, r) = a.div_rem(&b)?;
                    return Ok(Value::bigint(r));
                }
                if let (Some(a), Some(b)) = (numeric_as_f64(&args[0]), numeric_as_f64(&args[1])) {
                    if b == 0.0 {
                        return Err("ArithmeticException: Divide by zero".into());
                    }
                    return Ok(Value::float(a % b));
                }
                Err(format!("rem: non-number args {} and {}", args[0], args[1]))
            }
            "ec.core.numbers/bit-xor" | "bit-xor" => {
                // Variadic like Clojure: fold every argument, not just two.
                if args.len() < 2 { return Err("bit-xor requires at least 2 args".into()); }
                let mut acc = args[0].clone();
                for x in &args[1..] {
                    acc = if let (Some(a), Some(b)) = (acc.as_int(), x.as_int()) {
                        Value::int(a ^ b)
                    } else if let (Some(a), Some(b)) = (acc.as_bigint(), x.as_bigint()) {
                        Value::bigint(a.bit_xor(&b))
                    } else {
                        i128_to_val(val_to_i128(&acc) ^ val_to_i128(x))
                    };
                }
                Ok(acc)
            }
            "ec.core.numbers/bit-not" | "bit-not" => {
                if args.is_empty() { return Err("bit-not requires 1 arg".into()); }
                if let Some(a) = args[0].as_int() {
                    return Ok(Value::int(!a));
                }
                if let Some(a) = args[0].as_bigint() {
                    return Ok(Value::bigint(a.bit_not()));
                }
                Ok(i128_to_val(!val_to_i128(&args[0])))
            }
            "bit-and" => {
                // Variadic like Clojure: fold every argument, not just two.
                if args.len() < 2 { return Err("bit-and requires at least 2 args".into()); }
                let mut acc = args[0].clone();
                for x in &args[1..] {
                    acc = if let (Some(a), Some(b)) = (acc.as_int(), x.as_int()) {
                        Value::int(a & b)
                    } else if let (Some(a), Some(b)) = (acc.as_bigint(), x.as_bigint()) {
                        Value::bigint(a.bit_and(&b))
                    } else {
                        i128_to_val(val_to_i128(&acc) & val_to_i128(x))
                    };
                }
                Ok(acc)
            }
            "bit-or" => {
                // Variadic like Clojure: fold every argument, not just two.
                if args.len() < 2 { return Err("bit-or requires at least 2 args".into()); }
                let mut acc = args[0].clone();
                for x in &args[1..] {
                    acc = if let (Some(a), Some(b)) = (acc.as_int(), x.as_int()) {
                        Value::int(a | b)
                    } else if let (Some(a), Some(b)) = (acc.as_bigint(), x.as_bigint()) {
                        Value::bigint(a.bit_or(&b))
                    } else {
                        i128_to_val(val_to_i128(&acc) | val_to_i128(x))
                    };
                }
                Ok(acc)
            }
            "bit-shift-left" => {
                if args.len() < 2 { return Err("bit-shift-left requires 2 args".into()); }
                if let (Some(a), Some(sh)) = (args[0].as_int(), args[1].as_int()) {
                    return Ok(Value::int(a.wrapping_shl(sh as u32)));
                }
                if let (Some(a), Some(sh)) = (args[0].as_bigint(), args[1].as_int()) {
                    return Ok(Value::bigint(if sh >= 0 { a.shl(sh as usize) } else { a.shr((-sh) as usize) }));
                }
                let a = val_to_i128(&args[0]);
                let sh = val_to_i128(&args[1]);
                Ok(i128_to_val(if sh >= 0 { a.wrapping_shl(sh as u32) } else { a >> ((-sh) as u32) }))
            }
            "bit-shift-right" => {
                if args.len() < 2 { return Err("bit-shift-right requires 2 args".into()); }
                if let (Some(a), Some(sh)) = (args[0].as_int(), args[1].as_int()) {
                    return Ok(Value::int(a.wrapping_shr(sh as u32)));
                }
                if let (Some(a), Some(sh)) = (args[0].as_bigint(), args[1].as_int()) {
                    return Ok(Value::bigint(if sh >= 0 { a.shr(sh as usize) } else { a.shl((-sh) as usize) }));
                }
                let a = val_to_i128(&args[0]);
                let sh = val_to_i128(&args[1]);
                Ok(i128_to_val(if sh >= 0 { a >> (sh as u32) } else { a.wrapping_shl((-sh) as u32) }))
            }
            "unsigned-bit-shift-right" => {
                if args.len() < 2 { return Err("unsigned-bit-shift-right requires 2 args".into()); }
                if let (Some(a), Some(sh)) = (args[0].as_int(), args[1].as_int()) {
                    return Ok(Value::int(((a as u64).wrapping_shr(sh as u32)) as i64));
                }
                let a = val_to_i128(&args[0]) as u64;
                let sh = val_to_i128(&args[1]) as u32;
                Ok(Value::int((a.wrapping_shr(sh)) as i64))
            }
            "inc" => {
                if args.is_empty() { return Err("inc requires 1 arg".into()); }
                numeric_add(&args[0], &Value::int(1))
            }
            "dec" => {
                if args.is_empty() { return Err("dec requires 1 arg".into()); }
                numeric_sub(&args[0], &Value::int(1))
            }
            "<" => {
                if args.is_empty() { return Err("< requires at least 1 arg".into()); }
                if args.len() == 1 { return Ok(Value::bool(true)); }
                for w in args.windows(2) {
                    if !w[0].is_number() || !w[1].is_number() {
                        return Err(format!("ClassCastException: < requires numbers, got {} and {}", w[0], w[1]));
                    }
                    if numeric_partial_cmp(&w[0], &w[1]) != Some(std::cmp::Ordering::Less) {
                        return Ok(Value::bool(false));
                    }
                }
                Ok(Value::bool(true))
            }
            "ec.core.compare/<" => {
                if args.is_empty() { return Err("ec.core.compare/< requires at least 1 arg".into()); }
                if args.len() == 1 { return Ok(Value::bool(true)); }
                Ok(Value::bool(args.windows(2).all(|w| {
                    if w[0].is_number() && w[1].is_number() {
                        numeric_partial_cmp(&w[0], &w[1]) == Some(std::cmp::Ordering::Less)
                    } else {
                        cmp_vals(&w[0], &w[1]) == std::cmp::Ordering::Less
                    }
                })))
            }
            "<=" => {
                if args.is_empty() { return Err("<= requires at least 1 arg".into()); }
                if args.len() == 1 { return Ok(Value::bool(true)); }
                for w in args.windows(2) {
                    if !w[0].is_number() || !w[1].is_number() {
                        return Err(format!("ClassCastException: <= requires numbers, got {} and {}", w[0], w[1]));
                    }
                    if !matches!(
                        numeric_partial_cmp(&w[0], &w[1]),
                        Some(std::cmp::Ordering::Less | std::cmp::Ordering::Equal)
                    ) {
                        return Ok(Value::bool(false));
                    }
                }
                Ok(Value::bool(true))
            }
            "ec.core.compare/<=" => {
                if args.is_empty() { return Err("ec.core.compare/<= requires at least 1 arg".into()); }
                if args.len() == 1 { return Ok(Value::bool(true)); }
                Ok(Value::bool(args.windows(2).all(|w| {
                    if w[0].is_number() && w[1].is_number() {
                        matches!(
                            numeric_partial_cmp(&w[0], &w[1]),
                            Some(std::cmp::Ordering::Less | std::cmp::Ordering::Equal)
                        )
                    } else {
                        cmp_vals(&w[0], &w[1]) != std::cmp::Ordering::Greater
                    }
                })))
            }
            ">" => {
                if args.is_empty() { return Err("> requires at least 1 arg".into()); }
                if args.len() == 1 { return Ok(Value::bool(true)); }
                for w in args.windows(2) {
                    if !w[0].is_number() || !w[1].is_number() {
                        return Err(format!("ClassCastException: > requires numbers, got {} and {}", w[0], w[1]));
                    }
                    if numeric_partial_cmp(&w[0], &w[1]) != Some(std::cmp::Ordering::Greater) {
                        return Ok(Value::bool(false));
                    }
                }
                Ok(Value::bool(true))
            }
            "ec.core.compare/>" => {
                if args.is_empty() { return Err("ec.core.compare/> requires at least 1 arg".into()); }
                if args.len() == 1 { return Ok(Value::bool(true)); }
                Ok(Value::bool(args.windows(2).all(|w| {
                    if w[0].is_number() && w[1].is_number() {
                        numeric_partial_cmp(&w[0], &w[1]) == Some(std::cmp::Ordering::Greater)
                    } else {
                        cmp_vals(&w[0], &w[1]) == std::cmp::Ordering::Greater
                    }
                })))
            }
            ">=" => {
                if args.is_empty() { return Err(">= requires at least 1 arg".into()); }
                if args.len() == 1 { return Ok(Value::bool(true)); }
                for w in args.windows(2) {
                    if !w[0].is_number() || !w[1].is_number() {
                        return Err(format!("ClassCastException: >= requires numbers, got {} and {}", w[0], w[1]));
                    }
                    if !matches!(
                        numeric_partial_cmp(&w[0], &w[1]),
                        Some(std::cmp::Ordering::Greater | std::cmp::Ordering::Equal)
                    ) {
                        return Ok(Value::bool(false));
                    }
                }
                Ok(Value::bool(true))
            }
            "ec.core.compare/>=" => {
                if args.is_empty() { return Err("ec.core.compare/>= requires at least 1 arg".into()); }
                if args.len() == 1 { return Ok(Value::bool(true)); }
                Ok(Value::bool(args.windows(2).all(|w| {
                    if w[0].is_number() && w[1].is_number() {
                        matches!(
                            numeric_partial_cmp(&w[0], &w[1]),
                            Some(std::cmp::Ordering::Greater | std::cmp::Ordering::Equal)
                        )
                    } else {
                        cmp_vals(&w[0], &w[1]) != std::cmp::Ordering::Less
                    }
                })))
            }
            "ec.core.compare/equivalent?" | "ec.core.compare/not-equivalent?" => {
                let [a,b] = args else { return Err("comparison requires two arguments".into()) };
                let eq = if a.is_number() && b.is_number() { numeric_eq(a,b) } else { self.values_eq(a,b)? };
                Ok(Value::bool(eq == (name == "ec.core.compare/equivalent?")))
            }
            "=" | "ec.core.compare/=" => {
                if args.is_empty() { return Err("= requires at least 1 arg".into()); }
                if args.len() == 1 { return Ok(Value::bool(true)); }
                for w in args.windows(2) {
                    let eq = if Self::needs_lazy_eq(&w[0], &w[1]) {
                        self.values_eq(&w[0], &w[1])?
                    } else {
                        w[0] == w[1]
                    };
                    if !eq {
                        return Ok(Value::bool(false));
                    }
                }
                Ok(Value::bool(true))
            }
            "==" => {
                if args.is_empty() { return Err("== requires at least 1 arg".into()); }
                if args.len() == 1 { return Ok(Value::bool(true)); }
                Ok(Value::bool(args.windows(2).all(|w| numeric_eq(&w[0], &w[1]))))
            }
            "identical?" => {
                if args.len() < 2 { return Err("identical? requires 2 args".into()); }
                Ok(Value::bool(args[0].raw_bits() == args[1].raw_bits()))
            }
            "not=" | "ec.core.compare/not=" => {
                if args.len() < 2 { return Err("not= requires at least 2 args".into()); }
                for w in args.windows(2) {
                    let eq = if Self::needs_lazy_eq(&w[0], &w[1]) {
                        self.values_eq(&w[0], &w[1])?
                    } else {
                        w[0] == w[1]
                    };
                    if !eq {
                        return Ok(Value::bool(true));
                    }
                }
                Ok(Value::bool(false))
            }
            "not" | "ec.core.compare/not" => {
                if args.is_empty() { return Err("not requires 1 arg".into()); }
                Ok(Value::bool(!args[0].is_truthy()))
            }
            "satisfies?" => {
                if args.len() < 2 { return Err("satisfies? requires 2 args".into()); }
                let pname = crate::host_ec::value_to_string_loose(&args[0]);
                let clean = pname.trim_start_matches(':');
                let target = &args[1];
                let rm = target.raw_meta();
                if rm.is_map_like() && rm.map_get(&Value::keyword("__ec_reify")).is_truthy() {
                    let protos = rm.map_get(&Value::keyword("__ec_protocols"));
                    if protos.is_set_like() {
                        let short = clean.rsplit('/').next().unwrap_or(clean);
                        if protos.set_contains(&args[0])
                            || protos.set_contains(&Value::keyword(clean))
                            || protos.set_contains(&Value::keyword(short))
                        {
                            return Ok(Value::bool(true));
                        }
                    }
                }
                let ttag = Self::value_type_tag(target);
                let is_num = matches!(ttag.as_str(), "int" | "float" | "ratio" | "decimal");
                let w = self.world.read().unwrap();
                let methods = w.protocol_methods.get(clean)
                    .or_else(|| clean.split_once('/').and_then(|(_, s)| w.protocol_methods.get(s)));
                let ok = if let Some(ms) = methods {
                    !ms.is_empty() && ms.iter().all(|m| {
                        w.protocols.get(m).map(|imp| {
                            imp.contains_key(&ttag)
                                || (is_num && imp.contains_key("Number"))
                                || imp.contains_key("default")
                        }).unwrap_or(false)
                    })
                } else {
                    false
                };
                Ok(Value::bool(ok))
            }
            "extends?" => {
                if args.len() < 2 { return Err("extends? requires 2 args".into()); }
                let pname = crate::host_ec::value_to_string_loose(&args[0]);
                let clean = pname.trim_start_matches(':');
                let raw_t = if args[1].is_nil() {
                    "nil".to_string()
                } else {
                    crate::host_ec::value_to_string_loose(&args[1])
                };
                let ttag = Self::normalize_proto_type_tag(&raw_t);
                let is_num = matches!(ttag.as_str(), "int" | "float" | "ratio" | "decimal");
                let w = self.world.read().unwrap();
                let methods = w.protocol_methods.get(clean)
                    .or_else(|| clean.split_once('/').and_then(|(_, s)| w.protocol_methods.get(s)));
                let ok = if let Some(ms) = methods {
                    !ms.is_empty() && ms.iter().any(|m| {
                        w.protocols.get(m).map(|imp| {
                            imp.contains_key(&ttag)
                                || (is_num && imp.contains_key("Number"))
                        }).unwrap_or(false)
                    })
                } else {
                    false
                };
                Ok(Value::bool(ok))
            }
            "record?" => {
                let ok = args
                    .first()
                    .map(|v| v.raw_meta().map_get(&Value::keyword("__ec_record")).is_truthy())
                    .unwrap_or(false);
                Ok(Value::bool(ok))
            }
            "deref" => {
                if args.is_empty() {
                    return Err("deref requires at least 1 arg".into());
                }
                let timeout = if args.len() >= 3 {
                    Some((args[1].as_int().unwrap_or(0), args[2].clone()))
                } else {
                    None
                };
                self.deref_value(&args[0], timeout)
            }
            "nil?" => Ok(Value::bool(args.first().map(|v| v.is_nil()).unwrap_or(true))),
            "some?" => Ok(Value::bool(args.first().map(|v| !v.is_nil()).unwrap_or(false))),
            "boolean?" | "ec.core.types/boolean?" => Ok(Value::bool(args.first().and_then(|v| v.as_bool()).is_some())),
            "seq?" => Ok(Value::bool(args.first().map(|v|
                v.is_empty_list()
                    || matches!(v.payload_ref(), Some(HeapPayload::Cons(_, _) | HeapPayload::LazySeq(_)))
            ).unwrap_or(false))),
            "list?" | "ec.core.types/list?" => Ok(Value::bool(args.first().map(|v|
                v.is_empty_list()
                    || matches!(v.payload_ref(), Some(HeapPayload::Cons(_, _)))
            ).unwrap_or(false))),
            "vector?" => Ok(Value::bool(args.first().map(|v| {
                matches!(v.payload_ref(), Some(HeapPayload::Vec(_)))
                    && !v.raw_meta().map_get(&Value::keyword("__ec_queue")).is_truthy()
            }).unwrap_or(false))),
            "map?" | "ec.core.types/map?" => Ok(Value::bool(args.first().map(|v| v.is_map_like()).unwrap_or(false))),
            "tuple?" | "ec.core.types/tuple?" => Ok(Value::bool(args.first().map(|v| matches!(
                v.payload_ref(),
                Some(HeapPayload::Tuple(_))
            )).unwrap_or(false))),
            "keyword?" | "ec.core.types/atom?" => Ok(Value::bool(args.first().map(|v|
                v.as_atom().is_some() || v.as_bool().is_some() || v.is_nil()
            ).unwrap_or(false))),
            "symbol?" => Ok(Value::bool(args.first().and_then(|v| v.as_symbol()).is_some())),
            "string?" | "ec.core.types/binary?" => Ok(Value::bool(args.first().map(|v|
                v.is_short_str()
                    || matches!(
                        v.as_heap().map(|h| &h.payload),
                        Some(HeapPayload::Str { .. } | HeapPayload::Bytes { .. })
                    )
            ).unwrap_or(false))),
            "ec.core.types/port?" => Ok(Value::bool(args.first().and_then(|v| v.as_port()).is_some())),
            "ec.core.numbers/float" => {
                if args.is_empty() { return Err("ec.core.numbers/float requires 1 arg".into()); }
                let f = numeric_as_f64(&args[0]).ok_or("float requires a number")?;
                Ok(Value::float(f))
            }
            "int?" | "integer?" | "ec.core.types/integer?" => {
                Ok(Value::bool(args[0].is_integer()))
            }
            "float?" | "double?" | "ec.core.types/float?" => Ok(Value::bool(args[0].as_float().is_some())),
            "number?" | "ec.core.types/number?" => Ok(Value::bool(args[0].is_number())),
            "ratio?" => Ok(Value::bool(args[0].as_ratio().is_some())),
            "decimal?" => Ok(Value::bool(args[0].as_decimal().is_some())),
            "numerator" => {
                if let Some(r) = args.first().and_then(|v| v.as_ratio()) {
                    Ok(Value::bigint(r.num.clone()))
                } else {
                    Err("numerator requires a Ratio".into())
                }
            }
            "denominator" => {
                if let Some(r) = args.first().and_then(|v| v.as_ratio()) {
                    Ok(Value::bigint(r.den.clone()))
                } else {
                    Err("denominator requires a Ratio".into())
                }
            }
            "fn?" | "ec.core.types/fn?" => Ok(Value::bool(
                args[0].is_prim()
                    || args[0]
                        .raw_meta()
                        .map_get(&Value::keyword("__ec_proto"))
                        .is_truthy()
                    || matches!(
                        args[0].payload_ref(),
                        Some(HeapPayload::Closure { .. } | HeapPayload::BoxedClosure(_))
                    ),
            )),
            "ec.kernel/prim" => {
                let raw = args
                    .first()
                    .ok_or("ec.kernel/prim expects a primitive name (keyword, symbol, or string)")?;
                let s = if let Some(a) = raw.as_atom() {
                    atom_name(a)
                } else if let Some(sym) = raw.as_symbol() {
                    atom_name(sym)
                } else if let Some(st) = raw.as_str_owned() {
                    st
                } else {
                    return Err("ec.kernel/prim expects a keyword, symbol, or string".into());
                };
                Ok(lookup_prim(&s).unwrap_or_else(Value::nil))
            }
            "ec.kernel/prim?" => Ok(Value::bool(args.first().is_some_and(Value::is_prim))),
            "ec.kernel/prim-name" => Ok(args
                .first()
                .and_then(Value::as_prim)
                .map(|(aid, _)| Value::string(&atom_name(aid)))
                .unwrap_or_else(Value::nil)),
            "ec.kernel/prims" => {
                let mut names: Vec<String> = fast_op_table()
                    .keys()
                    .map(|&a| atom_name(a))
                    .collect();
                names.sort();
                names.dedup();
                Ok(Value::vec(names.into_iter().map(|s| Value::string(&s)).collect()))
            }
            "ec.compiler.world/graph" => {
                self.materialize_all_paged_fns();
                let w = self.world.read().unwrap();
                Ok(crate::ecimg::extract_world_graph(&w))
            }
            "ec.compiler.world/vm-audit" => {
                self.materialize_all_paged_fns();
                let prefix = args
                    .first()
                    .filter(|v| !v.is_nil())
                    .map(crate::host_ec::value_to_string_loose)
                    .unwrap_or_default();
                let snapshot: Vec<(usize, Arc<UserFn>, bool)> = {
                    let w = self.world.read().unwrap();
                    w.user_fns
                        .iter()
                        .enumerate()
                        .filter(|(_, uf)| !uf.is_macro && (prefix.is_empty() || uf.def_ns.starts_with(&prefix)))
                        .map(|(i, uf)| {
                            let already_bc = w.bc_fns.get(i).and_then(|o| o.as_ref()).is_some();
                            (i, Arc::clone(uf), already_bc)
                        })
                        .collect()
                };
                let mut total = 0i64;
                let mut compiled = 0i64;
                let mut already_promoted = 0i64;
                let mut reasons: HashMap<String, i64> = HashMap::new();
                let mut bailed_fns: Vec<Value> = Vec::new();
                for (fid, uf, was_bc) in snapshot {
                    total += 1;
                    if was_bc {
                        already_promoted += 1;
                    }
                    match crate::ec_vm::compile_user_fn_diagnosed(self, &uf) {
                        Ok(_) => compiled += 1,
                        Err(reason) => {
                            *reasons.entry(reason.clone()).or_insert(0) += 1;
                            if bailed_fns.len() < 128 {
                                let nm = uf
                                    .name
                                    .map(atom_name)
                                    .unwrap_or_else(|| format!("<anon#{}>", fid));
                                bailed_fns.push(
                                    Value::empty_map()
                                        .map_assoc(Value::keyword("fid"), Value::int(fid as i64))
                                        .map_assoc(Value::keyword("ns"), Value::string(&uf.def_ns))
                                        .map_assoc(Value::keyword("name"), Value::string(&nm))
                                        .map_assoc(Value::keyword("reason"), Value::string(&reason)),
                                );
                            }
                        }
                    }
                }
                let mut rmap = Value::empty_map();
                for (k, v) in reasons {
                    rmap = rmap.map_assoc(Value::string(&k), Value::int(v));
                }
                Ok(Value::empty_map()
                    .map_assoc(Value::keyword("prefix"), Value::string(&prefix))
                    .map_assoc(Value::keyword("total"), Value::int(total))
                    .map_assoc(Value::keyword("compiled"), Value::int(compiled))
                    .map_assoc(Value::keyword("already-promoted"), Value::int(already_promoted))
                    .map_assoc(Value::keyword("bailed"), Value::int(total - compiled))
                    .map_assoc(Value::keyword("reasons"), rmap)
                    .map_assoc(Value::keyword("bailed-fns"), Value::vec(bailed_fns)))
            }
            "ec.image/paged-stats" => {
                let w = self.world.read().unwrap();
                let total = w.user_fns.len();
                let unmaterialized = w
                    .user_fns
                    .iter()
                    .filter(|uf| uf.def_ns == crate::ecimg::PAGED_FN_NS)
                    .count();
                Ok(Value::empty_map()
                    .map_assoc(Value::keyword("paged?"), Value::bool(w.paged_image.is_some()))
                    .map_assoc(Value::keyword("total-fns"), Value::int(total as i64))
                    .map_assoc(Value::keyword("materialized-fns"), Value::int((total - unmaterialized) as i64))
                    .map_assoc(Value::keyword("unmaterialized-fns"), Value::int(unmaterialized as i64)))
            }
            "ec.system/lazy-modules" => {
                let w = self.world.read().unwrap();
                let mut out = Value::empty_map();
                for &ns in LAZY_BEAM_COMPAT_NS {
                    out = out.map_assoc(Value::string(ns), Value::bool(w.loaded_ns.contains(ns)));
                }
                for &(ns, _) in LAZY_STORE_MODULES {
                    out = out.map_assoc(Value::string(ns), Value::bool(w.loaded_ns.contains(ns)));
                }
                Ok(out)
            }
            "BeamLisp.LazySeq/lazy?" => Ok(Value::bool(matches!(
                args[0].as_heap().map(|h| &h.payload),
                Some(HeapPayload::LazySeq(_))
            ))),
            "reduced" => Ok(Value::reduced(args[0].clone())),
            "reduced?" => Ok(Value::bool(matches!(
                args[0].as_heap().map(|h| &h.payload),
                Some(HeapPayload::Reduced(_))
            ))),
            "unreduced" => {
                if let Some(h) = args[0].as_heap() {
                    if let HeapPayload::Reduced(inner) = &h.payload {
                        return Ok(inner.clone());
                    }
                }
                Ok(args[0].clone())
            }
            "atom" => {
                if args.is_empty() {
                    return Err("atom expects at least 1 argument".into());
                }
                Ok(Value::atom_cell_in_realm(args[0].clone(), self.realm_id))
            }
            "atom?" => Ok(Value::bool(
                args.first()
                    .map(|v| {
                        if !v.is_atom_ref() {
                            return false;
                        }
                        let rm = v.raw_meta();
                        if rm.is_map_like() {
                            if rm.map_get(&Value::keyword("__ec_volatile")).is_truthy()
                                || rm.map_get(&Value::keyword("__ec_delay")).is_truthy()
                                || rm.map_get(&Value::keyword("__ec_promise")).is_truthy()
                                || rm.map_get(&Value::keyword("__ec_local_var")).is_truthy()
                                || rm.map_get(&Value::keyword("__ec_re_matcher")).is_truthy()
                                || rm.map_get(&Value::keyword("__ec_transient")).is_truthy()
                            {
                                return false;
                            }
                        }
                        true
                    })
                    .unwrap_or(false),
            )),
            "reset!" => {
                if args.len() != 2 {
                    return Err("reset! expects 2 arguments".into());
                }
                let promoted = args[1].clone().promote_if_arena();
                let (old_val, watches) = crate::value::atom_reset(&args[0], promoted.clone())?;
                for (wk, wf) in watches {
                    let _ = self.apply_value(&wf, &[wk, args[0].clone(), old_val.clone(), promoted.clone()]);
                }
                Ok(promoted)
            }
            "reset-vals!" => {
                if args.len() != 2 {
                    return Err("reset-vals! expects 2 arguments".into());
                }
                let promoted = args[1].clone().promote_if_arena();
                let (old_val, watches) = crate::value::atom_reset(&args[0], promoted.clone())?;
                for (wk, wf) in watches {
                    let _ = self.apply_value(&wf, &[wk, args[0].clone(), old_val.clone(), promoted.clone()]);
                }
                Ok(Value::vec(vec![old_val, promoted]))
            }
            "swap!" => {
                if args.len() < 2 {
                    return Err("swap! expects at least 2 arguments".into());
                }
                loop {
                    let (cur, ver) = crate::value::atom_deref_versioned(&args[0])?;
                    let mut call_args = vec![cur];
                    call_args.extend_from_slice(&args[2..]);
                    let next = self.apply_value(&args[1], &call_args)?.promote_if_arena();
                    if let Some((old_val, watches)) =
                        crate::value::atom_cas_versioned(&args[0], ver, next.clone())?
                    {
                        for (wk, wf) in watches {
                            let _ = self.apply_value(&wf, &[wk, args[0].clone(), old_val.clone(), next.clone()]);
                        }
                        break Ok(next);
                    }
                }
            }
            #[cfg(not(target_arch = "wasm32"))]
            "ec.system.process/with-lock" | "ec.system.process/with-raw-lock" => {
                if args.len() != 2 {
                    return Err("ec.system.process/with-lock expects a lock and a function".into());
                }
                let f = args[1].clone();
                crate::fd_ec::with_lock(&args[0], || self.apply_value(&f, &[]))
            }
            "swap-vals!" => {
                if args.len() < 2 {
                    return Err("swap-vals! expects at least 2 arguments".into());
                }
                loop {
                    let (cur, ver) = crate::value::atom_deref_versioned(&args[0])?;
                    let mut call_args = vec![cur];
                    call_args.extend_from_slice(&args[2..]);
                    let next = self.apply_value(&args[1], &call_args)?.promote_if_arena();
                    if let Some((old_val, watches)) =
                        crate::value::atom_cas_versioned(&args[0], ver, next.clone())?
                    {
                        for (wk, wf) in watches {
                            let _ = self.apply_value(&wf, &[wk, args[0].clone(), old_val.clone(), next.clone()]);
                        }
                        break Ok(Value::vec(vec![old_val, next]));
                    }
                }
            }
            "add-watch" => {
                let _ = crate::value::atom_add_watch(&args[0], args[1].clone(), args[2].clone());
                Ok(args[0].clone())
            }
            "remove-watch" => {
                crate::value::atom_remove_watch(&args[0], &args[1]);
                Ok(args[0].clone())
            }
            "ex-info" => {
                let mut m = Value::empty_map();
                m = m.map_assoc(Value::keyword("message"), args[0].clone());
                let data = match args.get(1) {
                    Some(v) if !v.is_nil() => v.clone(),
                    _ => Value::empty_map(),
                };
                m = m.map_assoc(Value::keyword("data"), data);
                if let Some(cause) = args.get(2) {
                    m = m.map_assoc(Value::keyword("cause"), cause.clone());
                } else {
                    m = m.map_assoc(Value::keyword("cause"), Value::nil());
                }
                m = m.map_assoc(Value::keyword("__ec_ex_info"), Value::bool(true));
                m = m.map_assoc(
                    Value::keyword("__ec_ex_type"),
                    Value::symbol("clojure.lang.ExceptionInfo"),
                );
                Ok(m)
            }
            "ex-message" => Ok(args[0].map_get(&Value::keyword("message"))),
            "ex-cause" => Ok(args[0].map_get(&Value::keyword("cause"))),
            "Exception/message" | "Elixir.Exception/message" => {
                if args[0].is_short_str()
                    || matches!(args[0].as_heap().map(|h| &h.payload), Some(HeapPayload::Str { .. }))
                {
                    Ok(args[0].clone())
                } else {
                    let msg = args[0].map_get(&Value::keyword("message"));
                    if !msg.is_nil() {
                        Ok(if msg.as_str_owned().is_some() { msg } else { Value::string(&format!("{}", msg)) })
                    } else {
                        Ok(Value::string(&format!("{}", args[0])))
                    }
                }
            }
            "ex-data" => {
                if args[0].is_map_like() {
                    if args[0].map_get(&Value::keyword("__ec_plain_ex")).is_truthy() {
                        Ok(Value::nil())
                    } else {
                        Ok(args[0].map_get(&Value::keyword("data")))
                    }
                } else {
                    Ok(Value::nil())
                }
            }
            "BeamLisp.ExInfo/ex_original" => Ok(args[0].clone()),
            "tuple" => Ok(Value::tuple(args.to_vec())),
            "ec.core.compare/and" => match args {
                [a, b] if a.as_bool().is_some() && b.as_bool().is_some() =>
                    Ok(Value::bool(a.as_bool().unwrap() && b.as_bool().unwrap())),
                _ => Err("expected two booleans".into()),
            },
            "ec.core.collections.tuple/filled" => {
                let [n, value] = args else { return Err("expected size and value".into()) };
                let size = n.as_int().filter(|n| (0..=16_777_215).contains(n)).ok_or("invalid tuple size")?;
                Ok(Value::tuple(vec![value.clone(); size as usize]))
            }
            "ec.core.collections.tuple/replace-at-1" => {
                let [i, tuple, value] = args else { return Err("expected index, tuple and value".into()) };
                let Some(HeapPayload::Tuple(items)) = tuple.as_heap().map(|h| &h.payload) else {
                    return Err("expected tuple".into());
                };
                let idx = i.as_int().filter(|i| *i > 0 && *i <= items.len() as i64).ok_or("tuple index out of bounds")?;
                let mut out = items.to_vec();
                out[idx as usize - 1] = value.clone();
                Ok(Value::tuple(out))
            }
            "ec.core.collections.tuple/element-at-1" => {
                let i = args[0].as_int().unwrap_or(1) as usize;
                if let Some(h) = args[1].as_heap() {
                    if let HeapPayload::Tuple(xs) = &h.payload {
                        return Ok(xs.get(i.saturating_sub(1)).cloned().unwrap_or_else(Value::nil));
                    }
                }
                Ok(Value::nil())
            }
            "ec.core.collections.tuple/size" => {
                if let Some(h) = args[0].as_heap() {
                    if let HeapPayload::Tuple(xs) = &h.payload {
                        return Ok(Value::int(xs.len() as i64));
                    }
                }
                Ok(Value::int(0))
            }
            "list" => Ok(Value::list_from_slice(args)),
            "list*" => {
                if args.is_empty() {
                    return Ok(Value::empty_list());
                }
                let mut out: Vec<Value> = args[..args.len() - 1].to_vec();
                let tail = self.seq_to_vec_forced(&args[args.len() - 1])?;
                out.extend(tail);
                Ok(Value::list_from_slice(&out))
            }
            "reader-macro!" => Ok(Value::nil()),
            "vec" => {
                if args.is_empty() {
                    Ok(Value::vec(Vec::new()))
                } else if matches!(args[0].as_heap().map(|h| &h.payload), Some(HeapPayload::Vec(_))) {
                    Ok(args[0].clone())
                } else {
                    Ok(Value::vec(self.seq_to_vec_forced(&args[0])?))
                }
            }
            "vector" => Ok(Value::vec(args.to_vec())),
            "BeamLisp.Vector/to_list" | "BeamLisp.Set/to_list" | "Enum/to_list"
            | "BeamLisp.Ns.Rt/k-to-list" => {
                let v = self.seq_to_vec_forced(&args[0])?;
                Ok(Value::list_from_slice(&v))
            }
            "cons" => {
                if args.len() != 2 {
                    return Err(format!("cons expects 2 arguments, got {}", args.len()));
                }
                let tail = if args[1].is_nil() || args[1].is_empty_list() {
                    Value::empty_list()
                } else if matches!(args[1].as_heap().map(|h| &h.payload), Some(HeapPayload::Cons(_, _) | HeapPayload::LazySeq(_))) {
                    args[1].clone()
                } else {
                    let xs = self.seq_to_vec_forced(&args[1])?;
                    Value::list_from_slice(&xs)
                };
                Ok(Value::cons(args[0].clone(), tail))
            }
            "first" | "ec.core.collections.seq/first" => self.seq_first(&args[0]),
            "second" => {
                let r = self.seq_rest(&args[0])?;
                self.seq_first(&r)
            }
            "rest" | "ec.core.collections.seq/rest" => self.seq_rest(&args[0]),
            "next" => {
                let r = self.seq_rest(&args[0])?;
                let forced = self.force_lazy(&r)?;
                if forced.is_empty_list() || forced.is_nil() {
                    Ok(Value::nil())
                } else {
                    Ok(forced)
                }
            }
            "seq" => {
                let forced = self.force_lazy(&args[0])?;
                if forced.is_nil() || forced.is_empty_list() {
                    return Ok(Value::nil());
                }
                if let Some(st) = forced.as_str_owned() {
                    if st.is_empty() {
                        return Ok(Value::nil());
                    }
                    let cs: Vec<Value> = st.chars().map(|c| Value::string(&c.to_string())).collect();
                    return Ok(Value::list_from_slice(&cs));
                }
                if let Some(p) = forced.payload_ref() {
                    match p {
                        HeapPayload::Cons(_, _) => return Ok(forced),
                        HeapPayload::Vec(xs) => {
                            if xs.is_empty() { return Ok(Value::nil()); }
                            return Ok(Value::list_from_slice(xs));
                        }
                        HeapPayload::Set(n) => {
                            if n.count == 0 { return Ok(Value::nil()); }
                            return Ok(Value::list_from_slice(&forced.set_elems()));
                        }
                        HeapPayload::SortedSet { elems, .. } => {
                            if elems.is_empty() { return Ok(Value::nil()); }
                            return Ok(Value::list_from_slice(elems));
                        }
                        HeapPayload::Tuple(xs) => {
                            if xs.is_empty() { return Ok(Value::nil()); }
                            return Ok(Value::list_from_slice(xs));
                        }
                        HeapPayload::ChampMap(_)
                        | HeapPayload::ShapeMap { .. }
                        | HeapPayload::SortedMap { .. } => {
                            if forced.map_get(&Value::keyword("__type")) == Value::keyword("eduction") {
                                if let Some(f) = self.resolve_symbol(intern_atom("ec.core.lazy/eduction-seq")) {
                                    return self.apply_value(&f, &[forced]);
                                }
                            }
                            let entries = forced.map_entries();
                            if entries.is_empty() { return Ok(Value::nil()); }
                            let pairs: Vec<Value> = entries
                                .into_iter()
                                .map(|(k, v)| Value::vec(vec![k, v]))
                                .collect();
                            return Ok(Value::list_from_slice(&pairs));
                        }
                        _ => {}
                    }
                }
                Ok(forced)
            }
            "ec.core.collections.seq/append" => {
                let a = self.seq_to_vec_forced(&args[0])?;
                let mut acc = args.get(1).cloned().unwrap_or_else(Value::empty_list);
                for item in a.into_iter().rev() {
                    acc = Value::cons(item, acc);
                }
                Ok(acc)
            }
            "concat" => {
                if args.iter().any(|a| matches!(a.payload_ref(), Some(HeapPayload::LazySeq(_)))) {
                    if let Some(f) = self.resolve_symbol(intern_atom("ec.core.lazy/concat")) {
                        return self.apply_value(&f, args);
                    }
                }
                let mut out = Vec::new();
                for a in args {
                    out.extend(self.seq_to_vec_forced(a)?);
                }
                Ok(Value::list_from_slice(&out))
            }
            "reverse" | "lists/reverse" => {
                let mut s = self.seq_to_vec_forced(&args[0])?;
                s.reverse();
                Ok(Value::list_from_slice(&s))
            }
            "count" | "ec.core.collections.seq/count" => {
                let target = if let Some(tv) = Self::unwrap_transient_val(&args[0])? {
                    tv
                } else {
                    args[0].clone()
                };
                if target.is_nil() || target.is_empty_list() {
                    return Ok(Value::int(0));
                }
                if let Some(HeapPayload::Bytes { len, .. }) = target.payload_ref() {
                    return Ok(Value::int(*len as i64));
                }
                if let Some(s) = target.as_str_owned() {
                    return Ok(Value::int(s.chars().count() as i64));
                }
                let n = self.seq_to_vec_forced(&target)?.len();
                Ok(Value::int(n as i64))
            }
            "empty?" => {
                let target = if let Some(tv) = Self::unwrap_transient_val(&args[0])? {
                    tv
                } else {
                    args[0].clone()
                };
                let f = self.force_lazy(&target)?;
                Ok(Value::bool(Self::is_forced_empty(&f)))
            }
            "ec.vec/subvec" | "subvec" => {
                if let Some(HeapPayload::Vec(xs)) = args[0].payload_ref() {
                    let len = xs.len();
                    let s = args.get(1).and_then(|v| v.as_int()).unwrap_or(0).clamp(0, len as i64) as usize;
                    let e = args.get(2).and_then(|v| v.as_int()).map(|n| n.clamp(s as i64, len as i64) as usize).unwrap_or(len);
                    return Ok(Value::vec(xs[s..e].to_vec()));
                }
                let xs = self.seq_to_vec_forced(&args[0])?;
                let len = xs.len();
                let s = args.get(1).and_then(|v| v.as_int()).unwrap_or(0).clamp(0, len as i64) as usize;
                let e = args.get(2).and_then(|v| v.as_int()).map(|n| n.clamp(s as i64, len as i64) as usize).unwrap_or(len);
                Ok(Value::vec(xs[s..e].to_vec()))
            }
            "nth" => {
                if args.len() < 2 {
                    return Err("nth expects 2 or 3 arguments".into());
                }
                let Some(idx) = args[1].as_int() else {
                    return Err(format!("nth index must be an integer, got {}", args[1]));
                };
                if args[0].is_atom_ref()
                    && args[0]
                        .raw_meta()
                        .map_get(&Value::keyword("__ec_re_matcher"))
                        .is_truthy()
                {
                    let (st, _) = crate::value::atom_deref_versioned(&args[0])?;
                    let last = st.map_get(&Value::keyword("last"));
                    if last.is_nil() {
                        return if args.len() >= 3 {
                            Ok(args[2].clone())
                        } else {
                            Err("IllegalStateException: No match found".into())
                        };
                    }
                    let items = as_vec_items(&last).unwrap_or_default();
                    if idx >= 0 && (idx as usize) < items.len() {
                        return Ok(items[idx as usize].clone());
                    }
                    return if args.len() >= 3 {
                        Ok(args[2].clone())
                    } else {
                        Err(format!("IndexOutOfBoundsException: nth matcher index out of bounds: {}", idx))
                    };
                }
                if idx < 0 {
                    return if args.len() >= 3 {
                        Ok(args[2].clone())
                    } else {
                        Err(format!("nth index out of bounds: {}", idx))
                    };
                }
                let i = idx as usize;
                if let Some(HeapPayload::Vec(xs)) = args[0].payload_ref() {
                    return xs.get(i).cloned().or_else(|| args.get(2).cloned())
                        .ok_or_else(|| format!("nth index out of bounds: {}", idx));
                }
                let mut cur = args[0].clone();
                for _ in 0..i {
                    let f = self.force_lazy(&cur)?;
                    if Self::is_forced_empty(&f) {
                        return if args.len() >= 3 {
                            Ok(args[2].clone())
                        } else {
                            Err(format!("nth index out of bounds: {}", idx))
                        };
                    }
                    cur = self.seq_rest(&f)?;
                }
                let f = self.force_lazy(&cur)?;
                if Self::is_forced_empty(&f) {
                    return if args.len() >= 3 {
                        Ok(args[2].clone())
                    } else {
                        Err(format!("nth index out of bounds: {}", idx))
                    };
                }
                self.seq_first(&f)
            }
            "take" => {
                if args.is_empty() {
                    return Err("take expects 1 or 2 arguments".into());
                }
                if args.len() == 1 {
                    let mut xenv = EnvFrame::default();
                    xenv.insert(intern_atom("__xf_n"), args[0].clone());
                    return self.eval_val(&self.parse_single_form(
                        b"(fn [rf] (let [rem (atom __xf_n)] (fn ([] (rf)) ([acc] (rf acc)) ([acc x] (let [r @rem] (if (<= r 0) (ensure-reduced acc) (do (reset! rem (- r 1)) (let [res (rf acc x)] (if (<= @rem 0) (ensure-reduced res) res)))))))))"
                    )?, &xenv);
                }
                if !args[0].is_number() {
                    return Err("take requires a numeric count".into());
                }
                if args[0].as_int().is_none() || matches!(args[1].payload_ref(), Some(HeapPayload::LazySeq(_))) {
                    if let Some(f) = self.resolve_symbol(intern_atom("ec.core.lazy/take")) {
                        return self.apply_value(&f, args);
                    }
                }
                let n = args[0].as_int().unwrap_or(0).max(0) as usize;
                let mut out = Vec::with_capacity(n.min(1024));
                let mut cur = args[1].clone();
                for _ in 0..n {
                    let f = self.force_lazy(&cur)?;
                    if Self::is_forced_empty(&f) {
                        break;
                    }
                    let hd = self.seq_first(&f)?;
                    out.push(hd);
                    cur = self.seq_rest(&f)?;
                }
                Ok(Value::list_from_slice(&out))
            }
            "drop" => {
                if args.is_empty() {
                    return Err("drop expects 1 or 2 arguments".into());
                }
                if args.len() == 1 {
                    let mut xenv = EnvFrame::default();
                    xenv.insert(intern_atom("__xf_n"), args[0].clone());
                    return self.eval_val(&self.parse_single_form(
                        b"(fn [rf] (let [rem (atom __xf_n)] (fn ([] (rf)) ([acc] (rf acc)) ([acc x] (let [r @rem] (if (> r 0) (do (reset! rem (- r 1)) acc) (rf acc x)))))))"
                    )?, &xenv);
                }
                if !args[0].is_number() {
                    return Err("drop requires a numeric count".into());
                }
                if args[0].as_int().is_none() || matches!(args[1].payload_ref(), Some(HeapPayload::LazySeq(_))) {
                    if let Some(f) = self.resolve_symbol(intern_atom("ec.core.lazy/drop")) {
                        return self.apply_value(&f, args);
                    }
                }
                let n = args[0].as_int().unwrap_or(0).max(0) as usize;
                let mut cur = args[1].clone();
                for _ in 0..n {
                    let f = self.force_lazy(&cur)?;
                    if Self::is_forced_empty(&f) {
                        return Ok(Value::empty_list());
                    }
                    cur = self.seq_rest(&f)?;
                }
                Ok(cur)
            }
            "iterate" => {
                // True infinite LazySeq: `(iterate f x)` -> `(lazy-seq (cons x (iterate f (f x))))`!
                let f_val = args[0].clone();
                let x_val = args[1].clone();
                let mut env = EnvFrame::default();
                let fs = intern_atom("__it_f");
                let xs = intern_atom("__it_x");
                env.insert(fs, f_val);
                env.insert(xs, x_val);
                let body_form = Value::list_from_slice(&[
                    Value::symbol("cons"),
                    Value::sym_id(xs),
                    Value::list_from_slice(&[
                        Value::symbol("iterate"),
                        Value::sym_id(fs),
                        Value::list_from_slice(&[Value::sym_id(fs), Value::sym_id(xs)]),
                    ]),
                ]);
                let uf = UserFn {
                    def_ns: self.current_ns.clone(),
                    def_ns_id: self.current_ns_id,
                    name: None,
                    clauses: vec![FnClause {
                        params: vec![],
                        variadic: None,
                        guard: None,
                        body: vec![body_form],
                    }],
                    env: env.freeze(),
                    is_macro: false,
                };
                Ok(Value::lazy_seq(Value::boxed_closure(Arc::new(uf))))
            }
            "range" => {
                if args.is_empty() {
                    let ns = intern_atom("__r_n");
                    let inc_fn = UserFn {
                        def_ns: self.current_ns.clone(),
                        def_ns_id: self.current_ns_id,
                        name: None,
                        clauses: vec![FnClause {
                            params: vec![Value::sym_id(ns)],
                            variadic: None,
                            guard: None,
                            body: vec![Value::list_from_slice(&[
                                Value::symbol("+"),
                                Value::sym_id(ns),
                                Value::int(1),
                            ])],
                        }],
                        env: None,
                        is_macro: false,
                    };
                    return self.call_builtin(
                        "iterate",
                        &[Value::boxed_closure(Arc::new(inc_fn)), Value::int(0)],
                    );
                }
                if args.iter().any(|a| !a.is_number()) {
                    return Err("range requires numeric arguments".into());
                }
                let all_i64 = args.iter().all(|a| a.as_int().is_some());
                if !all_i64 {
                    if let Some(f) = self.resolve_symbol(intern_atom("ec.core.lazy/range")) {
                        return self.apply_value(&f, args);
                    }
                }
                let (start, end, step) = match args.len() {
                    1 => (0i64, args[0].as_int().unwrap_or(0), 1i64),
                    2 => (
                        args[0].as_int().unwrap_or(0),
                        args[1].as_int().unwrap_or(0),
                        1i64,
                    ),
                    _ => (
                        args[0].as_int().unwrap_or(0),
                        args[1].as_int().unwrap_or(0),
                        args[2].as_int().unwrap_or(1),
                    ),
                };
                let est_len: i128 = if step == 0 {
                    if start == end { 0 } else { i128::MAX }
                } else if (step > 0 && start >= end) || (step < 0 && start <= end) {
                    0
                } else {
                    let span = (end as i128 - start as i128).abs();
                    let st = (step as i128).abs();
                    (span + st - 1) / st
                };
                if est_len > 256 {
                    if let Some(f) = self.resolve_symbol(intern_atom("ec.core.lazy/range")) {
                        return self.apply_value(&f, args);
                    }
                }
                let mut out = Vec::with_capacity(est_len as usize);
                let mut i = start;
                while (step > 0 && i < end) || (step < 0 && i > end) {
                    out.push(Value::int(i));
                    i += step;
                }
                Ok(Value::list_from_slice(&out))
            }
            "transientable?" => Ok(Value::bool(false)),
            "transient" | "persistent!" => Ok(args.first().cloned().unwrap_or_else(Value::nil)),
            "meta" => {
                let v = args.first().cloned().unwrap_or_else(Value::nil);
                if v.raw_meta().map_get(&Value::keyword("__ec_var")).is_truthy() {
                    if let Some(sym) = v.as_symbol() {
                        let w = self.world.read().unwrap();
                        return Ok(w.var_meta.get(&sym).cloned().unwrap_or_else(Value::nil));
                    }
                }
                Ok(v.meta())
            }
            "with-meta" => {
                if args.len() != 2 {
                    return Err("with-meta expects 2 arguments".into());
                }
                if !args[0].can_have_meta() {
                    return Err(format!("with-meta not supported on {}", args[0]));
                }
                if !args[1].is_nil() && !args[1].is_map_like() {
                    return Err(format!("with-meta metadata must be nil or a map, got {}", args[1]));
                }
                Ok(args[0].with_meta(args[1].clone()))
            }
            "sorted?" => Ok(Value::bool(args.first().map(|v| v.is_sorted()).unwrap_or(false))),
            "ec.coll/sorted-map?" => Ok(Value::bool(matches!(
                args.first().and_then(|v| v.payload_ref()),
                Some(HeapPayload::SortedMap { .. })
            ))),
            "ec.coll/sorted-set?" => Ok(Value::bool(matches!(
                args.first().and_then(|v| v.payload_ref()),
                Some(HeapPayload::SortedSet { .. })
            ))),
            "ec.coll/sorted-cmp" => match args.first().and_then(|v| v.payload_ref()) {
                Some(HeapPayload::SortedMap { cmp, .. }) | Some(HeapPayload::SortedSet { cmp, .. }) => {
                    Ok(cmp.clone().unwrap_or_else(Value::nil))
                }
                _ => Ok(Value::nil()),
            },
            "ec.coll/sorted-map-raw" => {
                let raw = self.seq_to_vec_forced(&args[0])?;
                let mut entries = Vec::with_capacity(raw.len());
                for item in raw {
                    if let Some(HeapPayload::Vec(kv)) = item.payload_ref() {
                        if kv.len() >= 2 {
                            entries.push((kv[0].clone(), kv[1].clone()));
                        }
                    }
                }
                let cmp = args.get(1).filter(|v| !v.is_nil()).cloned();
                Ok(Value::sorted_map(entries, cmp))
            }
            "ec.coll/sorted-set-raw" => {
                let elems = self.seq_to_vec_forced(&args[0])?;
                let cmp = args.get(1).filter(|v| !v.is_nil()).cloned();
                Ok(Value::sorted_set(elems, cmp))
            }
            "ec.coll/set-disj" => {
                if args.len() < 2 {
                    return Ok(args.first().cloned().unwrap_or_else(Value::nil));
                }
                let mut out = args[0].clone();
                for k in &args[1..] {
                    out = out.set_disj(k);
                }
                Ok(out)
            }
            "ensure-reduced" => {
                let x = args.first().cloned().unwrap_or_else(Value::nil);
                if matches!(x.as_heap().map(|h| &h.payload), Some(HeapPayload::Reduced(_))) {
                    Ok(x)
                } else {
                    Ok(Value::reduced(x))
                }
            }
            "conj" | "conj!" => {
                if args.is_empty() {
                    return Ok(Value::vec(Vec::new()));
                }
                if args.len() == 1 {
                    return Ok(args[0].clone());
                }
                if args[0].is_nil() {
                    return Ok(Value::list_from_slice(&args[1..]));
                }
                if let Some(p) = args[0].payload_ref() {
                    if matches!(p, HeapPayload::Vec(_)) {
                        let mut v = args[0].clone();
                        for x in &args[1..] {
                            v = v.vec_conj(x.clone());
                        }
                        return Ok(v);
                    }
                    if matches!(p, HeapPayload::Set(_) | HeapPayload::SortedSet { .. }) {
                        let mut out = args[0].clone();
                        for x in &args[1..] {
                            out = self.set_conj_rt(out, x.clone())?;
                        }
                        return Ok(out);
                    }
                    if matches!(
                        p,
                        HeapPayload::ChampMap(_)
                            | HeapPayload::ShapeMap { .. }
                            | HeapPayload::SortedMap { .. }
                    ) {
                        let mut m = args[0].clone();
                        for x in &args[1..] {
                            if x.is_nil() { continue; }
                            if let Some(xp) = x.payload_ref() {
                                match xp {
                                    HeapPayload::Vec(kv) if kv.len() >= 2 => {
                                        m = self.map_assoc_rt(m, kv[0].clone(), kv[1].clone())?;
                                    }
                                    HeapPayload::Tuple(kv) if kv.len() >= 2 => {
                                        m = self.map_assoc_rt(m, kv[0].clone(), kv[1].clone())?;
                                    }
                                    HeapPayload::ChampMap(_)
                                    | HeapPayload::ShapeMap { .. }
                                    | HeapPayload::SortedMap { .. } => {
                                        for (k, v) in x.map_entries() {
                                            m = self.map_assoc_rt(m, k, v)?;
                                        }
                                    }
                                    _ => {}
                                }
                            }
                        }
                        return Ok(m);
                    }
                }
                let meta = args[0].meta();
                let mut cur = args[0].unwrap_meta().clone();
                for x in &args[1..] {
                    cur = Value::cons(x.clone(), cur);
                }
                Ok(if meta.is_nil() { cur } else { cur.with_meta(meta) })
            }
            "even?" => {
                let n = args[0].as_int().unwrap_or(0);
                Ok(Value::bool(n % 2 == 0))
            }
            "odd?" => {
                let n = args[0].as_int().unwrap_or(0);
                Ok(Value::bool(n % 2 != 0))
            }
            "assoc" => {
                if args.is_empty() {
                    return Err("assoc expects at least 1 argument".into());
                }
                if (args.len() - 1) % 2 != 0 {
                    return Err("assoc expects even number of key/value arguments".into());
                }
                if let Some(HeapPayload::Vec(xs)) = args[0].payload_ref() {
                    let meta = args[0].meta();
                    let mut v = xs.clone();
                    let mut i = 1;
                    while i + 1 < args.len() {
                        let Some(idx) = args[i].as_int() else {
                            return Err(format!("assoc on vector requires integer index, got {}", args[i]));
                        };
                        if idx < 0 || (idx as usize) > v.len() {
                            return Err(format!("assoc vector index out of bounds: {} (len {})", idx, v.len()));
                        }
                        let u = idx as usize;
                        if u < v.len() {
                            v[u] = args[i + 1].clone();
                        } else {
                            v.push(args[i + 1].clone());
                        }
                        i += 2;
                    }
                    let out = Value::vec(v);
                    return Ok(if meta.is_nil() { out } else { out.with_meta(meta) });
                }
                let mut m = if args[0].is_nil() {
                    Value::empty_map()
                } else if args[0].is_map_like() {
                    args[0].clone()
                } else {
                    return Err(format!("assoc expects a map, vector, or nil, got {}", args[0]));
                };
                let mut i = 1;
                while i + 1 < args.len() {
                    m = self.map_assoc_rt(m, args[i].clone(), args[i + 1].clone())?;
                    i += 2;
                }
                Ok(m)
            }
            "maps/put" => self.map_assoc_rt(args[2].clone(), args[0].clone(), args[1].clone()),
            "get" => {
                let not_found = args.get(2).cloned().unwrap_or_else(Value::nil);
                let target = if let Some(tv) = Self::unwrap_transient_val(&args[0])? {
                    tv
                } else {
                    args[0].clone()
                };
                if target.is_nil() {
                    return Ok(not_found);
                }
                if let Some(p) = target.payload_ref() {
                    match p {
                        HeapPayload::Vec(xs) => {
                            if let Some(i) = args[1].as_int() {
                                if i >= 0 && (i as usize) < xs.len() {
                                    return Ok(xs[i as usize].clone());
                                }
                            }
                            return Ok(not_found);
                        }
                        HeapPayload::Set(_) | HeapPayload::SortedSet { .. } => {
                            return Ok(self.set_get_opt_rt(&target, &args[1])?.unwrap_or(not_found));
                        }
                        HeapPayload::ChampMap(_)
                        | HeapPayload::ShapeMap { .. }
                        | HeapPayload::SortedMap { .. } => {
                            return Ok(self.map_get_opt_rt(&target, &args[1])?.unwrap_or(not_found));
                        }
                        _ => {}
                    }
                }
                Ok(not_found)
            }
            "maps/get" => {
                if let Some(v) = self.map_get_opt_rt(&args[1], &args[0])? {
                    Ok(v)
                } else if args.len() >= 3 {
                    Ok(args[2].clone())
                } else {
                    Ok(Value::nil())
                }
            }
            "contains?" => {
                let target = if let Some(tv) = Self::unwrap_transient_val(&args[0])? {
                    tv
                } else {
                    args[0].clone()
                };
                if let Some(p) = target.payload_ref() {
                    match p {
                        HeapPayload::ChampMap(_)
                        | HeapPayload::ShapeMap { .. }
                        | HeapPayload::SortedMap { .. } => {
                            return Ok(Value::bool(self.map_get_opt_rt(&target, &args[1])?.is_some()));
                        }
                        HeapPayload::Set(_) | HeapPayload::SortedSet { .. } => {
                            return Ok(Value::bool(self.set_get_opt_rt(&target, &args[1])?.is_some()));
                        }
                        HeapPayload::Vec(xs) => {
                            if let Some(i) = args[1].as_int() {
                                return Ok(Value::bool(i >= 0 && (i as usize) < xs.len()));
                            }
                            return Ok(Value::bool(false));
                        }
                        HeapPayload::Str { buf, start, len } => {
                            if let Some(i) = args[1].as_int() {
                                let s = std::str::from_utf8(&buf[*start as usize..(*start + *len) as usize]).unwrap_or("");
                                return Ok(Value::bool(i >= 0 && (i as usize) < s.chars().count()));
                            }
                            return Ok(Value::bool(false));
                        }
                        _ => {}
                    }
                } else if target.is_short_str() {
                    if let Some(i) = args[1].as_int() {
                        let c = target.as_str_owned().map(|s| s.chars().count()).unwrap_or(0);
                        return Ok(Value::bool(i >= 0 && (i as usize) < c));
                    }
                }
                Ok(Value::bool(false))
            }
            "keys" => {
                if args[0].is_map_like() {
                    let ks: Vec<Value> = args[0].map_entries().into_iter().map(|(k, _)| k).collect();
                    if ks.is_empty() {
                        return Ok(Value::nil());
                    }
                    return Ok(Value::list_from_slice(&ks));
                }
                Ok(Value::nil())
            }
            "vals" => {
                if args[0].is_map_like() {
                    let vs: Vec<Value> = args[0].map_entries().into_iter().map(|(_, v)| v).collect();
                    if vs.is_empty() {
                        return Ok(Value::nil());
                    }
                    return Ok(Value::list_from_slice(&vs));
                }
                Ok(Value::nil())
            }
            "ec.html/render" => {
                crate::html_ec::render_hiccup_value(self, &args[0])
            }
            "ec.html/normalize" => {
                crate::html_ec::normalize_hiccup(self, &args[0])
            }
            "ec.html/realize" => {
                crate::html_ec::realize_tree(self, &args[0])
            }
            "ec.html/escape" => {
                let s = if let Some(st) = args[0].as_str_owned() {
                    st
                } else if args[0].is_nil() {
                    String::new()
                } else {
                    format!("{}", args[0])
                };
                Ok(Value::string(&crate::html_ec::escape_html(&s)))
            }
            "ec.html/compile-template" => {
                crate::html_ec::compile_template_value(self, &args[0])
            }
            "ec.html/render-template" => {
                let id = args[0].as_int().ok_or("ec.html/render-template: expected template id")?;
                crate::html_ec::render_template_value(id, &args[1])
            }
            "ec.html/render-template-list" => {
                let id = args[0].as_int().ok_or("ec.html/render-template-list: expected template id")?;
                crate::html_ec::render_template_list_value(id, &args[1])
            }
            "str" => Ok(crate::ec_vm::str_values(args)),
            "string/join" | "Enum/join" => {
                let (sep, xs) = if name == "Enum/join" {
                    (
                        args.get(1).and_then(|v| v.as_str_owned()).unwrap_or_default(),
                        self.seq_to_vec_forced(&args[0])?,
                    )
                } else if args.len() == 2 {
                    (
                        args[0].as_str_owned().unwrap_or_default(),
                        self.seq_to_vec_forced(&args[1])?,
                    )
                } else {
                    (String::new(), self.seq_to_vec_forced(&args[0])?)
                };
                let parts: Vec<String> = xs.iter().map(|v| format!("{}", v)).collect();
                Ok(Value::string(&parts.join(&sep)))
            }
            "string/replace" | "String/replace" => {
                let s = args[0].as_str_owned().unwrap_or_default();
                let from = args[1].as_str_owned().unwrap_or_default();
                let to = args[2].as_str_owned().unwrap_or_default();
                Ok(Value::string(&s.replace(&from, &to)))
            }
            "String/downcase" => Ok(Value::string(&args[0].as_str_owned().unwrap_or_default().to_lowercase())),
            "String/upcase" => Ok(Value::string(&args[0].as_str_owned().unwrap_or_default().to_uppercase())),
            "String/trim" => Ok(Value::string(args[0].as_str_owned().unwrap_or_default().trim())),
            "String/starts_with?" => Ok(Value::bool(
                args[0].as_str_owned().unwrap_or_default().starts_with(&args[1].as_str_owned().unwrap_or_default()),
            )),
            "String/ends_with?" => Ok(Value::bool(
                args[0].as_str_owned().unwrap_or_default().ends_with(&args[1].as_str_owned().unwrap_or_default()),
            )),
            "String/contains?" => Ok(Value::bool(
                args[0].as_str_owned().unwrap_or_default().contains(&args[1].as_str_owned().unwrap_or_default()),
            )),
            "String/split" => {
                let s = args[0].as_str_owned().unwrap_or_default();
                let sep = args.get(1).and_then(|v| v.as_str_owned()).unwrap_or_else(|| " ".into());
                let parts: Vec<Value> = s.split(&sep).map(Value::string).collect();
                Ok(Value::list_from_slice(&parts))
            }
            "name" => {
                if let Some(a) = args[0].as_atom() {
                    Ok(Value::string(&atom_name(a)))
                } else if let Some(s) = args[0].as_symbol() {
                    Ok(Value::string(&atom_name(s)))
                } else if let Some(s) = args[0].as_str_owned() {
                    Ok(Value::string(&s))
                } else {
                    Ok(Value::string(""))
                }
            }
            "symbol" => Ok(Value::symbol(&args[0].as_str_owned().unwrap_or_default())),
            "keyword" => Ok(Value::keyword(&args[0].as_str_owned().unwrap_or_default())),
            "gensym" => {
                let p = args
                    .first()
                    .and_then(|v| v.as_str_owned())
                    .unwrap_or_else(|| "G".into());
                Ok(self.gensym(&p))
            }
            "read-all" => {
                let text = args[0].as_str_owned().unwrap_or_default();
                let bytes = text.as_bytes();
                let mut ra = ReaderArena::new();
                let forms = Reader::read_all(bytes, &mut ra).map_err(|e| e.msg)?;
                let mut vals = Vec::with_capacity(forms.len());
                for &fid in &forms {
                    vals.push(self.form_to_value_rt(bytes, &ra, fid)?);
                }
                Ok(Value::list_from_slice(&vals))
            }
            "map" | "mapv" | "lists/map" if !(name == "mapv" && args.len() == 2) => {
                if args.len() == 1 && name == "map" {
                    let mut xenv = EnvFrame::default();
                    xenv.insert(intern_atom("__xf_f"), args[0].clone());
                    return self.eval_val(&self.parse_single_form(
                        b"(fn [rf] (fn ([] (rf)) ([acc] (rf acc)) ([acc x] (rf acc (__xf_f x))) ([acc x y] (rf acc (__xf_f x y))) ([acc x y z & more] (rf acc (apply __xf_f x y z more)))))"
                    )?, &xenv);
                }
                if name == "map" && args.len() >= 2 && args[1..].iter().any(|a| matches!(a.payload_ref(), Some(HeapPayload::LazySeq(_)))) {
                    if let Some(lf) = self.resolve_symbol(intern_atom("ec.core.lazy/map")) {
                        return self.apply_value(&lf, args);
                    }
                }
                if args.len() < 2 {
                    return Err(format!("{} expects at least 2 arguments, got {}", name, args.len()));
                }
                let f = &args[0];
                let out = if args.len() == 2 {
                    let xs = self.seq_to_vec_forced(&args[1])?;
                    let mut out = Vec::with_capacity(xs.len());
                    for x in xs {
                        out.push(self.apply_value(f, &[x])?);
                    }
                    out
                } else {
                    let mut cursors: Vec<Value> = args[1..].to_vec();
                    let mut out = Vec::new();
                    loop {
                        let mut call_args = Vec::with_capacity(cursors.len());
                        let mut done = false;
                        for cur in cursors.iter_mut() {
                            let forced = self.force_lazy(cur)?;
                            if Self::is_forced_empty(&forced) {
                                done = true;
                                break;
                            }
                            let hd = self.seq_first(&forced)?;
                            let tl = self.seq_rest(&forced)?;
                            call_args.push(hd);
                            *cur = tl;
                        }
                        if done {
                            break;
                        }
                        out.push(self.apply_value(f, &call_args)?);
                    }
                    out
                };
                if name == "mapv" {
                    Ok(Value::vec(out))
                } else {
                    Ok(Value::list_from_slice(&out))
                }
            }
            "every?" | "ec.core/every?" if args.len() != 2 => {
                let pred = &args[0];
                let coll = &args[1];
                if coll.is_nil() || coll.is_empty_list() {
                    return Ok(Value::bool(true));
                }
                if let Some(h) = coll.as_heap() {
                    match &h.payload {
                        HeapPayload::Vec(xs) => {
                            for x in xs.iter() {
                                if !self.apply_value(pred, &[x.clone()])?.is_truthy() {
                                    return Ok(Value::bool(false));
                                }
                            }
                            return Ok(Value::bool(true));
                        }
                        HeapPayload::Tuple(xs) => {
                            for x in xs.iter() {
                                if !self.apply_value(pred, &[x.clone()])?.is_truthy() {
                                    return Ok(Value::bool(false));
                                }
                            }
                            return Ok(Value::bool(true));
                        }
                        HeapPayload::Set(_) => {
                            for x in coll.set_elems() {
                                if !self.apply_value(pred, &[x])?.is_truthy() {
                                    return Ok(Value::bool(false));
                                }
                            }
                            return Ok(Value::bool(true));
                        }
                        HeapPayload::ChampMap(_) | HeapPayload::ShapeMap { .. } => {
                            for (k, v) in coll.map_entries() {
                                let pair = Value::vec(vec![k, v]);
                                if !self.apply_value(pred, &[pair])?.is_truthy() {
                                    return Ok(Value::bool(false));
                                }
                            }
                            return Ok(Value::bool(true));
                        }
                        HeapPayload::Str { .. } => {
                            if let Some(st) = coll.as_str_owned() {
                                for ch in st.chars() {
                                    let mut buf = [0u8; 4];
                                    let cs = ch.encode_utf8(&mut buf);
                                    if !self.apply_value(pred, &[Value::string(cs)])?.is_truthy() {
                                        return Ok(Value::bool(false));
                                    }
                                }
                            }
                            return Ok(Value::bool(true));
                        }
                        _ => {}
                    }
                }
                let mut cur = coll.clone();
                loop {
                    let forced = self.force_lazy(&cur)?;
                    if Self::is_forced_empty(&forced) {
                        return Ok(Value::bool(true));
                    }
                    let (hd, tl) = if let Some(h) = forced.as_heap() {
                        match &h.payload {
                            HeapPayload::Cons(hd, tl) => (hd.clone(), tl.clone()),
                            _ => (self.seq_first(&forced)?, self.seq_rest(&forced)?),
                        }
                    } else {
                        (self.seq_first(&forced)?, self.seq_rest(&forced)?)
                    };
                    if !self.apply_value(pred, &[hd])?.is_truthy() {
                        return Ok(Value::bool(false));
                    }
                    cur = tl;
                }
            }
            "filter" | "filterv" => {
                if name == "filter" && args.len() == 1 {
                    let mut xenv = EnvFrame::default();
                    xenv.insert(intern_atom("__xf_p"), args[0].clone());
                    return self.eval_val(&self.parse_single_form(
                        b"(fn [rf] (fn ([] (rf)) ([acc] (rf acc)) ([acc x] (if (__xf_p x) (rf acc x) acc))))"
                    )?, &xenv);
                }
                if name == "filter" && args.len() >= 2 && matches!(args[1].payload_ref(), Some(HeapPayload::LazySeq(_))) {
                    if let Some(lf) = self.resolve_symbol(intern_atom("ec.core.lazy/filter")) {
                        return self.apply_value(&lf, args);
                    }
                }
                if args.len() < 2 {
                    return Err(format!("{} expects 2 arguments, got {}", name, args.len()));
                }
                let f = &args[0];
                let xs = self.seq_to_vec_forced(&args[1])?;
                let mut out = Vec::with_capacity(xs.len() / 2);
                if f.as_atom().is_some() {
                    for x in xs {
                        if x.map_get(f).is_truthy() {
                            out.push(x);
                        }
                    }
                } else {
                    let mut cached_bc = match f.as_heap().map(|h| &h.payload) {
                        Some(HeapPayload::Closure { func_id, .. }) => {
                            let fid = *func_id as usize;
                            self.get_bc_fn_cached(fid)
                                .or_else(|| self.maybe_promote_bc_fn(fid))
                                .filter(|bc| bc.accepts_arity(1))
                        }
                        _ => None,
                    };
                    for x in xs {
                        let keep = if let Some(ref bc) = cached_bc {
                            crate::ec_vm::exec_bc_fn_1_owned(self, bc, x.clone())?.is_truthy()
                        } else {
                            let r = self.apply_value(f, &[x.clone()])?.is_truthy();
                            if let Some(HeapPayload::Closure { func_id, .. }) = f.as_heap().map(|h| &h.payload) {
                                let fid = *func_id as usize;
                                cached_bc = self.get_bc_fn_cached(fid)
                                    .or_else(|| self.maybe_promote_bc_fn(fid))
                                    .filter(|bc| bc.accepts_arity(1));
                            }
                            r
                        };
                        if keep {
                            out.push(x);
                        }
                    }
                }
                Ok(if name == "filterv" { Value::vec(out) } else { Value::list_from_slice(&out) })
            }
            "mapv" if args.len() == 2 => {
                if args.len() < 2 {
                    return Err(format!("{} expects 2 arguments, got {}", name, args.len()));
                }
                let f = &args[0];
                let xs = self.seq_to_vec_forced(&args[1])?;
                let mut out = Vec::with_capacity(xs.len());
                if f.as_atom().is_some() {
                    for x in xs {
                        out.push(x.map_get(f));
                    }
                } else {
                    let mut cached_bc = match f.as_heap().map(|h| &h.payload) {
                        Some(HeapPayload::Closure { func_id, .. }) => {
                            let fid = *func_id as usize;
                            self.get_bc_fn_cached(fid)
                                .or_else(|| self.maybe_promote_bc_fn(fid))
                                .filter(|bc| bc.accepts_arity(1))
                        }
                        _ => None,
                    };
                    for x in xs {
                        let v = if let Some(ref bc) = cached_bc {
                            crate::ec_vm::exec_bc_fn_1_owned(self, bc, x)?
                        } else {
                            let r = self.apply_value(f, &[x])?;
                            if let Some(HeapPayload::Closure { func_id, .. }) = f.as_heap().map(|h| &h.payload) {
                                let fid = *func_id as usize;
                                cached_bc = self.get_bc_fn_cached(fid)
                                    .or_else(|| self.maybe_promote_bc_fn(fid))
                                    .filter(|bc| bc.accepts_arity(1));
                            }
                            r
                        };
                        out.push(v);
                    }
                }
                Ok(Value::vec(out))
            }
            "keep" if args.len() == 1 => {
                let mut xenv = EnvFrame::default();
                xenv.insert(intern_atom("__xf_f"), args[0].clone());
                self.eval_val(&self.parse_single_form(
                    b"(fn [rf] (fn ([] (rf)) ([acc] (rf acc)) ([acc x] (let [v (__xf_f x)] (if (nil? v) acc (rf acc v))))))"
                )?, &xenv)
            }
            "keep" if args.len() == 2 => {
                if matches!(args[1].payload_ref(), Some(HeapPayload::LazySeq(_))) {
                    if let Some(lf) = self.resolve_symbol(intern_atom("ec.core.lazy/keep")) {
                        return self.apply_value(&lf, args);
                    }
                }
                if args.len() < 2 {
                    return Err(format!("{} expects 2 arguments, got {}", name, args.len()));
                }
                let f = &args[0];
                let xs = self.seq_to_vec_forced(&args[1])?;
                let mut out = Vec::with_capacity(xs.len() / 2);
                if f.as_atom().is_some() {
                    for x in xs {
                        let v = x.map_get(f);
                        if !v.is_nil() {
                            out.push(v);
                        }
                    }
                } else {
                    let mut cached_bc = match f.as_heap().map(|h| &h.payload) {
                        Some(HeapPayload::Closure { func_id, .. }) => {
                            let fid = *func_id as usize;
                            self.get_bc_fn_cached(fid)
                                .or_else(|| self.maybe_promote_bc_fn(fid))
                                .filter(|bc| bc.accepts_arity(1))
                        }
                        _ => None,
                    };
                    for x in xs {
                        let v = if let Some(ref bc) = cached_bc {
                            crate::ec_vm::exec_bc_fn_1_owned(self, bc, x)?
                        } else {
                            let r = self.apply_value(f, &[x])?;
                            if let Some(HeapPayload::Closure { func_id, .. }) = f.as_heap().map(|h| &h.payload) {
                                let fid = *func_id as usize;
                                cached_bc = self.get_bc_fn_cached(fid)
                                    .or_else(|| self.maybe_promote_bc_fn(fid))
                                    .filter(|bc| bc.accepts_arity(1));
                            }
                            r
                        };
                        if !v.is_nil() {
                            out.push(v);
                        }
                    }
                }
                Ok(Value::list_from_slice(&out))
            }
            "some" if args.len() == 2 => {
                let f = &args[0];
                if matches!(args[1].payload_ref(), Some(HeapPayload::LazySeq(_))) {
                    let mut cur = args[1].clone();
                    loop {
                        let forced = self.force_lazy(&cur)?;
                        if Self::is_forced_empty(&forced) {
                            return Ok(Value::nil());
                        }
                        let hd = self.seq_first(&forced)?;
                        let v = self.apply_value(f, &[hd])?;
                        if v.is_truthy() {
                            return Ok(v);
                        }
                        cur = self.seq_rest(&forced)?;
                    }
                }
                let xs = self.seq_to_vec_forced(&args[1])?;
                if f.as_atom().is_some() {
                    for x in xs {
                        let v = x.map_get(f);
                        if v.is_truthy() {
                            return Ok(v);
                        }
                    }
                    return Ok(Value::nil());
                }
                let mut cached_bc = match f.as_heap().map(|h| &h.payload) {
                    Some(HeapPayload::Closure { func_id, .. }) => {
                        let fid = *func_id as usize;
                        self.get_bc_fn_cached(fid)
                            .or_else(|| self.maybe_promote_bc_fn(fid))
                            .filter(|bc| bc.accepts_arity(1))
                    }
                    _ => None,
                };
                for x in xs {
                    let v = if let Some(ref bc) = cached_bc {
                        crate::ec_vm::exec_bc_fn_1_owned(self, bc, x)?
                    } else {
                        let r = self.apply_value(f, &[x])?;
                        if let Some(HeapPayload::Closure { func_id, .. }) = f.as_heap().map(|h| &h.payload) {
                            let fid = *func_id as usize;
                            cached_bc = self.get_bc_fn_cached(fid)
                                .or_else(|| self.maybe_promote_bc_fn(fid))
                                .filter(|bc| bc.accepts_arity(1));
                        }
                        r
                    };
                    if v.is_truthy() {
                        return Ok(v);
                    }
                }
                Ok(Value::nil())
            }
            "every?" | "ec.core/every?" if args.len() == 2 => {
                let f = &args[0];
                if matches!(args[1].payload_ref(), Some(HeapPayload::LazySeq(_))) {
                    let mut cur = args[1].clone();
                    loop {
                        let forced = self.force_lazy(&cur)?;
                        if Self::is_forced_empty(&forced) {
                            return Ok(Value::bool(true));
                        }
                        let hd = self.seq_first(&forced)?;
                        if !self.apply_value(f, &[hd])?.is_truthy() {
                            return Ok(Value::bool(false));
                        }
                        cur = self.seq_rest(&forced)?;
                    }
                }
                let xs = self.seq_to_vec_forced(&args[1])?;
                if f.as_atom().is_some() {
                    for x in xs {
                        if !x.map_get(f).is_truthy() {
                            return Ok(Value::bool(false));
                        }
                    }
                    return Ok(Value::bool(true));
                }
                let mut cached_bc = match f.as_heap().map(|h| &h.payload) {
                    Some(HeapPayload::Closure { func_id, .. }) => {
                        let fid = *func_id as usize;
                        self.get_bc_fn_cached(fid)
                            .or_else(|| self.maybe_promote_bc_fn(fid))
                            .filter(|bc| bc.accepts_arity(1))
                    }
                    _ => None,
                };
                for x in xs {
                    let v = if let Some(ref bc) = cached_bc {
                        crate::ec_vm::exec_bc_fn_1_owned(self, bc, x)?
                    } else {
                        let r = self.apply_value(f, &[x])?;
                        if let Some(HeapPayload::Closure { func_id, .. }) = f.as_heap().map(|h| &h.payload) {
                            let fid = *func_id as usize;
                            cached_bc = self.get_bc_fn_cached(fid)
                                .or_else(|| self.maybe_promote_bc_fn(fid))
                                .filter(|bc| bc.accepts_arity(1));
                        }
                        r
                    };
                    if !v.is_truthy() {
                        return Ok(Value::bool(false));
                    }
                }
                Ok(Value::bool(true))
            }
            "group-by" if args.len() == 2 => {
                if args.len() < 2 {
                    return Err(format!("{} expects 2 arguments, got {}", name, args.len()));
                }
                let f = &args[0];
                let xs = self.seq_to_vec_forced(&args[1])?;
                let mut groups: std::collections::HashMap<Value, Vec<Value>> = std::collections::HashMap::new();
                if f.as_atom().is_some() {
                    for x in xs {
                        let k = x.map_get(f);
                        groups.entry(k).or_default().push(x);
                    }
                } else {
                    let mut cached_bc = match f.as_heap().map(|h| &h.payload) {
                        Some(HeapPayload::Closure { func_id, .. }) => {
                            let fid = *func_id as usize;
                            self.get_bc_fn_cached(fid)
                                .or_else(|| self.maybe_promote_bc_fn(fid))
                                .filter(|bc| bc.accepts_arity(1))
                        }
                        _ => None,
                    };
                    for x in xs {
                        let k = if let Some(ref bc) = cached_bc {
                            crate::ec_vm::exec_bc_fn_1_owned(self, bc, x.clone())?
                        } else {
                            let r = self.apply_value(f, &[x.clone()])?;
                            if let Some(HeapPayload::Closure { func_id, .. }) = f.as_heap().map(|h| &h.payload) {
                                let fid = *func_id as usize;
                                cached_bc = self.get_bc_fn_cached(fid)
                                    .or_else(|| self.maybe_promote_bc_fn(fid))
                                    .filter(|bc| bc.accepts_arity(1));
                            }
                            r
                        };
                        groups.entry(k).or_default().push(x);
                    }
                }
                let mut m = Value::empty_map();
                for (k, vs) in groups {
                    m = m.map_assoc(k, Value::vec(vs));
                }
                Ok(m)
            }
            "compare" | "native-compare" if args.len() == 2 => {
                let ord = match crate::value::cmp_clojure_checked(&args[0], &args[1])? {
                    std::cmp::Ordering::Less => -1,
                    std::cmp::Ordering::Equal => 0,
                    std::cmp::Ordering::Greater => 1,
                };
                Ok(Value::int(ord))
            }
            "sort" | "native-sort" if args.len() == 1 || args.len() == 2 => {
                let (comp_opt, coll) = if args.len() == 1 {
                    (None, &args[0])
                } else {
                    (Some(&args[0]), &args[1])
                };
                let mut xs = self.seq_to_vec_forced(coll)?;
                if xs.len() > 1 {
                    match comp_opt {
                        None => xs.sort_by(cmp_clojure_vals),
                        Some(cmp_fn) if self.is_default_asc_cmp(cmp_fn) => {
                            xs.sort_by(cmp_clojure_vals);
                        }
                        Some(cmp_fn) if self.is_default_desc_cmp(cmp_fn) => {
                            xs.sort_by(|a, b| cmp_clojure_vals(b, a));
                        }
                        Some(cmp_fn) => {
                            self.stable_merge_sort_by_cmp(&mut xs, cmp_fn, |v| v)?;
                        }
                    }
                }
                Ok(Value::list_from_slice(&xs))
            }
            "sort-by" | "native-sort-by" if args.len() == 2 || args.len() == 3 => {
                let (keyfn, comp_opt, coll) = if args.len() == 2 {
                    (&args[0], None, &args[1])
                } else {
                    (&args[0], Some(&args[1]), &args[2])
                };
                let xs = self.seq_to_vec_forced(coll)?;
                if xs.is_empty() {
                    return Ok(Value::empty_list());
                }
                // Schwartzian transform: evaluate `keyfn` once per element (O(N)),
                // with zero-VM-call fast paths for keyword lookup and identity.
                let mut pairs: Vec<(Value, Value)> = Vec::with_capacity(xs.len());
                if keyfn.as_atom().is_some() {
                    for x in xs {
                        let k = x.map_get(keyfn);
                        pairs.push((k, x));
                    }
                } else if self.is_identity_fn(keyfn) {
                    for x in xs {
                        let k = x.clone();
                        pairs.push((k, x));
                    }
                } else {
                    let mut cached_bc = self.cached_bc_fn_for_arity(keyfn, 1);
                    for x in xs {
                        let k = if let Some(ref bc) = cached_bc {
                            crate::ec_vm::exec_bc_fn_1_owned(self, bc, x.clone())?
                        } else {
                            let r = self.apply_value(keyfn, &[x.clone()])?;
                            if cached_bc.is_none() {
                                cached_bc = self.cached_bc_fn_for_arity(keyfn, 1);
                            }
                            r
                        };
                        pairs.push((k, x));
                    }
                }
                if pairs.len() > 1 {
                    match comp_opt {
                        None => pairs.sort_by(|a, b| cmp_clojure_vals(&a.0, &b.0)),
                        Some(cmp_fn) if self.is_default_asc_cmp(cmp_fn) => {
                            pairs.sort_by(|a, b| cmp_clojure_vals(&a.0, &b.0));
                        }
                        Some(cmp_fn) if self.is_default_desc_cmp(cmp_fn) => {
                            pairs.sort_by(|a, b| cmp_clojure_vals(&b.0, &a.0));
                        }
                        Some(cmp_fn) => {
                            self.stable_merge_sort_by_cmp(&mut pairs, cmp_fn, |p| &p.0)?;
                        }
                    }
                }
                let out: Vec<Value> = pairs.into_iter().map(|(_, v)| v).collect();
                Ok(Value::list_from_slice(&out))
            }
            "transduce" => {
                let (xform, rf, init, coll) = if args.len() == 4 {
                    (&args[0], &args[1], args[2].clone(), &args[3])
                } else {
                    let init_v = self.apply_value(&args[1], &[])?;
                    (&args[0], &args[1], init_v, &args[2])
                };
                let step_fn = self.apply_value(xform, &[rf.clone()])?;
                let acc = self.call_builtin("reduce", &[step_fn.clone(), init, coll.clone()])?;
                self.apply_value(&step_fn, &[acc])
            }
            "into" => {
                if args.is_empty() {
                    Ok(Value::vec(Vec::new()))
                } else if args.len() == 1 {
                    Ok(args[0].clone())
                } else if args.len() == 2 {
                    let xs = self.seq_to_vec_forced(&args[1])?;
                    let mut acc = args[0].clone();
                    match acc.payload_ref() {
                        Some(HeapPayload::Vec(v)) => {
                            let rmeta = acc.raw_meta();
                            let mut out = Vec::with_capacity(v.len() + xs.len());
                            out.extend_from_slice(v);
                            out.extend(xs);
                            let res = Value::vec(out);
                            Ok(if rmeta.is_nil() { res } else { res.with_raw_meta(rmeta) })
                        }
                        Some(HeapPayload::Set(_)) | Some(HeapPayload::SortedSet { .. }) => {
                            for x in xs { acc = self.set_conj_rt(acc, x)?; }
                            Ok(acc)
                        }
                        Some(HeapPayload::ChampMap(_))
                        | Some(HeapPayload::ShapeMap { .. })
                        | Some(HeapPayload::SortedMap { .. }) => {
                            for x in xs {
                                if let Some(HeapPayload::Vec(kv)) = x.payload_ref() {
                                    if kv.len() >= 2 {
                                        acc = self.map_assoc_rt(acc, kv[0].clone(), kv[1].clone())?;
                                        continue;
                                    }
                                }
                                acc = self.call_builtin("conj", &[acc, x])?;
                            }
                            Ok(acc)
                        }
                        _ => {
                            for x in xs {
                                acc = self.call_builtin("conj", &[acc, x])?;
                            }
                            Ok(acc)
                        }
                    }
                } else {
                    let conj_sym = Value::symbol("conj");
                    self.call_builtin("transduce", &[args[1].clone(), conj_sym, args[0].clone(), args[2].clone()])
                }
            }
            "reduce" | "BeamLisp.Ns.Rt/k-reduce" => {
                let f = &args[0];
                let coll_arg = if args.len() >= 3 { &args[2] } else { &args[1] };
                if coll_arg.is_map_like() && coll_arg.map_get(&Value::keyword("__type")) == Value::keyword("eduction") {
                    if let Some(er) = self.resolve_symbol(intern_atom("ec.core.lazy/eduction-reduce")) {
                        return self.apply_value(&er, args);
                    }
                }
                let (mut acc, coll) = if args.len() >= 3 {
                    (args[1].clone(), args[2].clone())
                } else {
                    let first = self.seq_first(&args[1])?;
                    if first.is_nil() {
                        let forced = self.force_lazy(&args[1])?;
                        if Self::is_forced_empty(&forced) {
                            return self.apply_value(f, &[]);
                        }
                    }
                    (first, self.seq_rest(&args[1])?)
                };
                if let Some(h) = acc.as_heap() {
                    if let HeapPayload::Reduced(inner) = &h.payload {
                        return Ok(inner.clone());
                    }
                }
                // Fast zero-copy path for Vec / Tuple / Set / Map
                if let Some(p) = coll.payload_ref() {
                    match p {
                        HeapPayload::Vec(xs) => {
                            let xs = xs.clone();
                            let mut cached_bc = match f.payload_ref() {
                                Some(HeapPayload::Closure { func_id, .. }) => {
                                    let fid = *func_id as usize;
                                    self.get_bc_fn_cached(fid)
                                        .or_else(|| self.maybe_promote_bc_fn(fid))
                                        .filter(|bc| bc.accepts_arity(2))
                                }
                                _ => None,
                            };
                            for x in xs.iter() {
                                if let Some(ref bc) = cached_bc {
                                    acc = crate::ec_vm::exec_bc_fn_2_owned(self, bc, acc, x.clone())?;
                                } else {
                                    acc = self.apply_value(f, &[acc, x.clone()])?;
                                    if let Some(HeapPayload::Closure { func_id, .. }) = f.payload_ref() {
                                        let fid = *func_id as usize;
                                        cached_bc = self.get_bc_fn_cached(fid)
                                            .or_else(|| self.maybe_promote_bc_fn(fid))
                                            .filter(|bc| bc.accepts_arity(2));
                                    }
                                }
                                if let Some(ah) = acc.as_heap() {
                                    if let HeapPayload::Reduced(inner) = &ah.payload {
                                        return Ok(inner.clone());
                                    }
                                }
                            }
                            return Ok(acc);
                        }
                        HeapPayload::Set(_) | HeapPayload::SortedSet { .. } => {
                            for x in coll.set_elems() {
                                acc = self.apply_value(f, &[acc, x])?;
                                if let Some(ah) = acc.as_heap() {
                                    if let HeapPayload::Reduced(inner) = &ah.payload {
                                        return Ok(inner.clone());
                                    }
                                }
                            }
                            return Ok(acc);
                        }
                        HeapPayload::Tuple(xs) => {
                            for x in xs.iter() {
                                acc = self.apply_value(f, &[acc, x.clone()])?;
                                if let Some(ah) = acc.as_heap() {
                                    if let HeapPayload::Reduced(inner) = &ah.payload {
                                        return Ok(inner.clone());
                                    }
                                }
                            }
                            return Ok(acc);
                        }
                        HeapPayload::ChampMap(_)
                        | HeapPayload::ShapeMap { .. }
                        | HeapPayload::SortedMap { .. } => {
                            for (k, v) in coll.map_entries() {
                                acc = self.apply_value(f, &[acc, Value::vec(vec![k, v])])?;
                                if let Some(ah) = acc.as_heap() {
                                    if let HeapPayload::Reduced(inner) = &ah.payload {
                                        return Ok(inner.clone());
                                    }
                                }
                            }
                            return Ok(acc);
                        }
                        _ => {}
                    }
                }
                // Streaming path for Cons / LazySeq / strings (supports infinite LazySeq with reduced!)
                let mut cur = coll;
                loop {
                    let forced = self.force_lazy(&cur)?;
                    if Self::is_forced_empty(&forced) {
                        break;
                    }
                    let (hd, tl) = if let Some(h) = forced.as_heap() {
                        match &h.payload {
                            HeapPayload::Cons(hd, tl) => (hd.clone(), tl.clone()),
                            _ => (self.seq_first(&forced)?, self.seq_rest(&forced)?),
                        }
                    } else {
                        (self.seq_first(&forced)?, self.seq_rest(&forced)?)
                    };
                    acc = self.apply_value(f, &[acc, hd])?;
                    if let Some(ah) = acc.as_heap() {
                        if let HeapPayload::Reduced(inner) = &ah.payload {
                            return Ok(inner.clone());
                        }
                    }
                    cur = tl;
                }
                Ok(acc)
            }
            "apply" | "BeamLisp.Ns.Rt/invoke" => {
                let f = &args[0];
                if args.len() >= 2
                    && matches!(args[args.len() - 1].payload_ref(), Some(HeapPayload::LazySeq(_)))
                {
                    let resolved_f = if f.raw_meta().map_get(&Value::keyword("__ec_var")).is_truthy() {
                        f.as_symbol()
                            .and_then(|s| self.resolve_symbol(s))
                            .unwrap_or_else(|| f.clone())
                    } else {
                        f.clone()
                    };
                    let uf_opt: Option<Arc<UserFn>> = match resolved_f.payload_ref() {
                        Some(HeapPayload::Closure { func_id, .. }) => {
                            Some(self.get_user_fn_cached(*func_id as usize))
                        }
                        Some(HeapPayload::BoxedClosure(arc)) => {
                            arc.clone().downcast::<UserFn>().ok()
                        }
                        _ => None,
                    };
                    if let Some(uf) = uf_opt {
                        let prefix = &args[1..args.len() - 1];
                        if let Some(vclause) = uf.clauses.iter().find(|c| c.variadic.is_some()) {
                            let mut fixed: Vec<Value> = prefix.to_vec();
                            let mut tail = args[args.len() - 1].clone();
                            while fixed.len() < vclause.params.len() {
                                let forced = self.force_lazy(&tail)?;
                                if Self::is_forced_empty(&forced) {
                                    break;
                                }
                                fixed.push(self.seq_first(&forced)?);
                                tail = self.seq_rest(&forced)?;
                            }
                            if fixed.len() == vclause.params.len() {
                                let mut env = EnvFrame::from_parent_arc(uf.env.clone(), fixed.len() + 2);
                                if let Some(nm) = uf.name {
                                    env.insert(nm, resolved_f.clone());
                                }
                                for (pat, val) in vclause.params.iter().zip(fixed.into_iter()) {
                                    self.bind_pattern_val(pat, val, &mut env)?;
                                }
                                if let Some(ref vpat) = vclause.variadic {
                                    self.bind_pattern_val(vpat, tail, &mut env)?;
                                }
                                let saved_ns = std::mem::replace(&mut self.current_ns, uf.def_ns.clone());
                                let saved_id = std::mem::replace(&mut self.current_ns_id, uf.def_ns_id);
                                let res = self.eval_do_tail(&vclause.body, &env, false);
                                self.current_ns = saved_ns;
                                self.current_ns_id = saved_id;
                                return match res? {
                                    EvalFlow::Val(v) => Ok(v),
                                    EvalFlow::Throw(e) => Err(throw_to_err(e)),
                                    EvalFlow::TailCall(c, a) => self.apply_value(&c, &a),
                                    EvalFlow::Recur(_) => Err("recur outside loop/fn".into()),
                                    EvalFlow::RestartFrame { .. } => Err("restart-frame outside debug frame".into()),
                                    EvalFlow::Abort => Err("aborted".into()),
                                };
                            }
                        }
                    }
                }
                let mut call_args = Vec::new();
                if args.len() >= 2 {
                    for a in &args[1..args.len() - 1] {
                        call_args.push(a.clone());
                    }
                    call_args.extend(self.seq_to_vec_forced(&args[args.len() - 1])?);
                }
                self.apply_value(f, &call_args)
            }
                        "ec.core.collections.tuple/from-list" => {
                let xs = self.seq_to_vec_forced(&args[0])?;
                Ok(Value::tuple(xs))
            }
            "ec.core.collections.tuple/to-list" => {
                if let Some(h) = args[0].as_heap() {
                    if let HeapPayload::Tuple(xs) = &h.payload {
                        return Ok(Value::list_from_slice(xs));
                    }
                }
                Ok(Value::empty_list())
            }
            "ec.core.numbers/truncate" => {
                if let Some(i) = args[0].as_int() {
                    Ok(Value::int(i))
                } else if let Some(f) = args[0].as_float() {
                    if !f.is_finite() {
                        return Err("cannot truncate non-finite number".into());
                    }
                    if !(-9223372036854775808.0..9223372036854775808.0).contains(&f) {
                        // Binary64 has no fractional part at this magnitude.
                        let exact = Ratio::from_f64_exact(f).ok_or("invalid integer")?;
                        return Ok(Value::bigint(exact.num));
                    }
                    Ok(Value::int(f as i64))
                } else if let Some(r) = args[0].as_ratio() {
                    let (q, _) = r.num.div_rem(&r.den)?;
                    Ok(Value::bigint(q))
                } else if let Some(b) = args[0].as_bigint() {
                    Ok(Value::bigint(b))
                } else if let Some(d) = args[0].as_decimal() {
                    let r = d.to_ratio();
                    let (q, _) = r.num.div_rem(&r.den)?;
                    Ok(Value::bigint(q))
                } else {
                    Ok(Value::int(0))
                }
            }
            "BeamLisp.LazySeq/from_fun" | "BeamLisp.LazySeq/new" => {
                if let Some(h) = args[0].as_heap() {
                    if matches!(h.payload, HeapPayload::Closure { .. } | HeapPayload::BoxedClosure(_)) {
                        return Ok(Value::lazy_seq(args[0].clone()));
                    }
                }
                Ok(Value::nil())
            }
            "BeamLisp.LazySeq/chunk_size" => Ok(Value::int(32)),
            "BeamLisp.LazySeq/input" => {
                let forced = self.force_lazy(&args[0])?;
                Ok(forced)
            }
            "BeamLisp.LazySeq/cell" => {
                let forced = self.force_lazy(&args[0])?;
                if forced.is_nil() || forced.is_empty_list() {
                    Ok(Value::nil())
                } else if let Some(h) = forced.as_heap() {
                    match &h.payload {
                        HeapPayload::Cons(_, _) => Ok(forced),
                        HeapPayload::Vec(xs) if xs.is_empty() => Ok(Value::nil()),
                        HeapPayload::Vec(xs) => Ok(Value::list_from_slice(xs)),
                        _ => Ok(Value::nil()),
                    }
                } else {
                    Ok(Value::nil())
                }
            }
            "BeamLisp.LazySeq/chain" => {
                let elems = self.seq_to_vec_forced(&args[0])?;
                let raw_tail = args.get(1).cloned().unwrap_or_else(Value::nil);
                let tail = if let Some(h) = raw_tail.as_heap() {
                    if matches!(h.payload, HeapPayload::Closure { .. } | HeapPayload::BoxedClosure(_)) {
                        Value::lazy_seq(raw_tail.clone())
                    } else {
                        raw_tail
                    }
                } else {
                    raw_tail
                };
                let mut cur = tail;
                for item in elems.into_iter().rev() {
                    cur = Value::cons(item, cur);
                }
                Ok(cur)
            }
            "BeamLisp.Env/match" | "BeamLisp.Env/namespaces" | "BeamLisp.Env/public_names" => {
                Ok(Value::empty_list())
            }
            "BeamLisp.Env/put_meta" | "BeamLisp.Env/add_alias" | "BeamLisp.Env/add_refer"
            | "BeamLisp.Env/add_refer_all" => Ok(Value::nil()),
            "BeamLisp.Env/meta" | "BeamLisp.FormMeta/meta" => Ok(Value::empty_map()),
            "BeamLisp.FormMeta/with_meta" => Ok(args[0].clone()),
            "String/to_atom" => Ok(Value::keyword(&args[0].as_str_owned().unwrap_or_default())),
            "BeamLisp.Ns.Rt/hash_key" => Ok(args[0].canonical_key()),
            "BeamLisp.Env/current_ns" => Ok(Value::string(&self.current_ns)),
            "println" => {
                let line = args
                    .iter()
                    .map(|v| format!("{}", v))
                    .collect::<Vec<_>>()
                    .join(" ");
                self.emit_out(&line, true);
                Ok(Value::nil())
            }
            "ec.io/write-out" => {
                let s = args
                    .first()
                    .and_then(|v| v.as_str_owned())
                    .unwrap_or_else(|| args.first().map(|v| format!("{}", v)).unwrap_or_default());
                self.emit_out(&s, false);
                Ok(Value::nil())
            }
            "ec.io/pr-val-raw" => {
                let v = args.first().cloned().unwrap_or_else(Value::nil);
                Ok(Value::string(&pr_str_val(&v)))
            }
            "hash" => {
                use std::hash::{Hash, Hasher};
                let v = args.first().cloned().unwrap_or_else(Value::nil);
                let mut h = std::collections::hash_map::DefaultHasher::new();
                v.hash(&mut h);
                Ok(Value::int((h.finish() & 0x7FFF_FFFF) as i64))
            }
            "ec.realm/current-id" => Ok(Value::int(self.realm_id as i64)),
            #[cfg(not(unix))]
            "ec.broker/rpc" => Ok(Value::empty_map().map_assoc(Value::keyword("error"), Value::keyword("broker-unavailable"))),
            #[cfg(unix)]
            "ec.broker/rpc" => {
                // [socket-path request-map timeout-ms] → reply value.
                // The runtime, not the caller, states which program is asking:
                // any caller-supplied :realm is replaced before the line is sent.
                let sock = crate::host_ec::value_to_string_loose(args.first().ok_or("ec.broker/rpc expects socket path")?);
                let req = args.get(1).cloned().unwrap_or_else(Value::empty_map);
                if !req.is_map_like() {
                    return Err("ec.broker/rpc expects a request map".into());
                }
                let timeout_ms = args.get(2).and_then(|v| v.as_int()).unwrap_or(35_000).clamp(100, 600_000) as u64;
                let mut realm = Value::empty_map().map_assoc(Value::keyword("id"), Value::int(self.realm_id as i64));
                if let Some((tenant, entry)) = crate::host_ec::realm_program(self.realm_id) {
                    realm = realm
                        .map_assoc(Value::keyword("tenant"), Value::string(&tenant))
                        .map_assoc(Value::keyword("entry"), Value::string(&entry));
                }
                let line = format!("{}\n", pr_str_val(&req.map_assoc(Value::keyword("realm"), realm)));
                Ok(match api_rpc_roundtrip(&sock, line.as_bytes(), timeout_ms) {
                    Ok(text) => {
                        let mut ra = ReaderArena::new();
                        match Reader::read_all(text.as_bytes(), &mut ra) {
                            Ok(forms) if !forms.is_empty() => self.form_to_value_rt(text.as_bytes(), &ra, forms[0])?,
                            _ => Value::empty_map().map_assoc(Value::keyword("error"), Value::keyword("malformed")),
                        }
                    }
                    Err(kind) => Value::empty_map().map_assoc(Value::keyword("error"), Value::keyword(kind)),
                })
            }
            "ec.realm/run-isolated" => {
                let opts = args.first().cloned().unwrap_or_else(Value::empty_map);
                let thunk = args.get(1).ok_or("ec.realm/run-isolated expects (opts thunk)")?.clone();
                let explicit_rid = opts
                    .map_get(&Value::keyword("realm-id"))
                    .as_int()
                    .and_then(|n| if n > 0 { Some(n as u64) } else { None });
                let is_fresh_realm = explicit_rid.is_none();
                let rid = explicit_rid
                    .unwrap_or_else(|| crate::host_ec::procs().alloc_realm_id());
                let mut env_overlay = HashMap::new();
                let env_v = opts.map_get(&Value::keyword("env"));
                for (k, v) in env_v.map_entries() {
                    env_overlay.insert(
                            crate::host_ec::value_to_string_loose(&k),
                            crate::host_ec::value_to_string_loose(&v),
                        );
                    }
                let cwd_v = opts.map_get(&Value::keyword("cwd"));
                let cwd = if cwd_v.is_nil() {
                    None
                } else {
                    Some(PathBuf::from(crate::host_ec::value_to_string_loose(&cwd_v)))
                };
                let caps_v = opts.map_get(&Value::keyword("caps"));
                let caps = if caps_v.is_nil() {
                    None
                } else {
                    Some(TenantCaps::from_value(&caps_v))
                };
                let reap_after = opts.map_get(&Value::keyword("reap?")).is_truthy();
                let return_meta = opts.map_get(&Value::keyword("return-meta?")).is_truthy();

                let child_world = {
                    let parent = self.world.read().unwrap();
                    SharedWorld {
                        globals: parent.globals.clone(),
                        var_meta: parent.var_meta.clone(),
                        ns_vars: parent.ns_vars.clone(),
                        ns_gens: parent.ns_gens.clone(),
                        ns_aliases: parent.ns_aliases.clone(),
                        ns_refers: parent.ns_refers.clone(),
                        user_fns: parent.user_fns.clone(),
                        bc_fns: parent.bc_fns.clone(),
                        macros: parent.macros.clone(),
                        ns_macros: parent.ns_macros.clone(),
                        protocols: parent.protocols.clone(),
                        protocol_methods: parent.protocol_methods.clone(),
                        loaded_ns: parent.loaded_ns.clone(),
                        lazy_load_lock: Arc::new(std::sync::Mutex::new(())),
                        paged_image: parent.paged_image.clone(),
                        load_paths: parent.load_paths.clone(),
                        ns_paths: parent.ns_paths.clone(),
                        loaded_sources: parent.loaded_sources.clone(),
                        repl_var_meta: parent.repl_var_meta.clone(),
                        realm_id: rid,
                        env_overlay,
                        cwd,
                        caps,
                    }
                };
                let (child_pid, _) = crate::host_ec::procs().alloc_pid_in_realm(rid);
                let mut child_rt = EvalRuntime::from_shared(
                    Arc::new(RwLock::new(child_world)),
                    Arc::new(AtomicU64::new(1)),
                    self.current_ns.clone(),
                    child_pid,
                    self.silent,
                );
                if is_fresh_realm {
                    if let Some(boot_fn) = child_rt.resolve_symbol(intern_atom("ec.system/boot!")) {
                        child_rt.apply_value(&boot_fn, &[])?;
                    }
                }
                let fuel_opt = opts
                    .map_get(&Value::keyword("fuel-limit"))
                    .as_int()
                    .or_else(|| opts.map_get(&Value::keyword("max-steps")).as_int())
                    .and_then(|n| if n > 0 { Some(n as u64) } else { None });
                child_rt.fuel_limit = fuel_opt.or(self.fuel_limit);
                let want_mpk = opts.map_get(&Value::keyword("mpk?")).is_truthy();
                let max_heap_bytes = opts
                    .map_get(&Value::keyword("max-heap-bytes"))
                    .as_int()
                    .and_then(|n| if n > 0 { Some(n as usize) } else { None })
                    .unwrap_or(64 * 1024);
                let mut mpk_active = false;
                let mut mpk_pkey: i64 = -1;

                let eval_res = if want_mpk {
                    let mut region = crate::runtime::mpk::MpkRealmRegion::allocate(max_heap_bytes)?;
                    mpk_active = region.is_hardware_isolated();
                    mpk_pkey = region.pkey_id().map(|k| k as i64).unwrap_or(-1);
                    region.with_access(|slab| {
                        // Stamp realm header into MPK-isolated page while unsealed via wrpkru
                        if slab.len() >= 8 {
                            slab[0..8].copy_from_slice(&rid.to_le_bytes());
                        }
                        child_rt.apply_value(&thunk, &[])
                    })
                } else {
                    child_rt.apply_value(&thunk, &[])
                };
                crate::host_ec::procs().finish_pid(child_pid, Value::keyword("normal"));
                if reap_after {
                    let _ = crate::host_ec::procs().reap_realm(rid);
                }
                let val = eval_res?;
                if return_meta {
                    let mut m = Value::empty_map();
                    m = m.map_assoc(Value::keyword("realm-id"), Value::int(rid as i64));
                    m = m.map_assoc(Value::keyword("result"), val);
                    m = m.map_assoc(Value::keyword("mpk-active"), Value::bool(mpk_active));
                    m = m.map_assoc(Value::keyword("mpk-pkey"), Value::int(mpk_pkey));
                    Ok(m)
                } else {
                    Ok(val)
                }
            }
            "ec.system.process/spawn-fiber" => {
                if let Some(max_actors) = self.world.read().unwrap().caps.as_ref().and_then(|c| c.max_actors) {
                    let live = crate::host_ec::procs().live_count_in_realm(self.realm_id);
                    if live >= max_actors {
                        return Err(format!(":capability-denied ec.system.process/spawn-fiber max-actors={}", max_actors));
                    }
                }
                let f = args[0].clone();
                let (child_pid, _) = crate::host_ec::procs().alloc_pid_in_realm(self.realm_id);
                let mut child_rt = self.spawn_child(child_pid);
                crate::runtime::fiber_sched::fiber_scheduler().spawn_oneshot(move || {
                    let res = child_rt.apply_value(&f, &[]);
                    let reason = match res {
                        Ok(_) => Value::keyword("normal"),
                        Err(e) if e == "killed" => Value::keyword("killed"),
                        Err(e) => Value::string(&e),
                    };
                    crate::host_ec::procs().finish_pid(child_pid, reason);
                });
                Ok(Value::pid(child_pid))
            }
            "ec.system.process/spawn-actor" | "ec.system.process/spawn-actor-link" => {
                if let Some(max_actors) = self.world.read().unwrap().caps.as_ref().and_then(|c| c.max_actors) {
                    let live = crate::host_ec::procs().live_count_in_realm(self.realm_id);
                    if live >= max_actors {
                        return Err(format!(":capability-denied {} max-actors={}", name, max_actors));
                    }
                }
                let is_link = name == "ec.system.process/spawn-actor-link";
                let init_state = args.first().cloned().unwrap_or_else(Value::nil);
                let handler = args.get(1).ok_or("ec.system.process/spawn-actor expects (init-state handler-fn)")?.clone();
                let (child_pid, _) = crate::host_ec::procs().alloc_pid_in_realm(self.realm_id);
                if is_link {
                    crate::host_ec::procs().link(self.self_pid, child_pid);
                }
                crate::runtime::fiber_sched::fiber_scheduler().register_actor(
                    child_pid,
                    self.realm_id,
                    init_state,
                    handler,
                    Arc::clone(&self.world),
                    Arc::clone(&self.world_ver),
                    self.current_ns.clone(),
                    self.silent,
                );
                Ok(Value::pid(child_pid))
            }
            "ec.system.process/spawn" | "spawn" | "ec.system.process/spawn-link" => {
                if let Some(max_actors) = self.world.read().unwrap().caps.as_ref().and_then(|c| c.max_actors) {
                    let live = crate::host_ec::procs().live_count_in_realm(self.realm_id);
                    if live >= max_actors {
                        return Err(format!(":capability-denied ec.system.process/spawn max-actors={}", max_actors));
                    }
                }
                let is_link = name == "ec.system.process/spawn-link";
                let f = args[0].clone();
                let (child_pid, _) = crate::host_ec::procs().alloc_pid_in_realm(self.realm_id);
                if is_link {
                    crate::host_ec::procs().link(self.self_pid, child_pid);
                }
                let mut child_rt = self.spawn_child(child_pid);
                #[cfg(not(target_arch = "wasm32"))]
                {
                    #[cfg(target_os = "android")]
                    let stack_sz = 2 * 1024 * 1024;
                    #[cfg(not(target_os = "android"))]
                    let stack_sz = 8 * 1024 * 1024;
                    let _ = std::thread::Builder::new().stack_size(stack_sz).spawn(move || {
                        let res = child_rt.apply_value(&f, &[]);
                        let reason = match res {
                            Ok(_) => Value::keyword("normal"),
                            Err(e) if e == "killed" => Value::keyword("killed"),
                            Err(e) => Value::string(&e),
                        };
                        crate::host_ec::procs().finish_pid(child_pid, reason);
                    });
                }
                #[cfg(target_arch = "wasm32")]
                {
                    let res = child_rt.apply_value(&f, &[]);
                    let reason = match res {
                        Ok(_) => Value::keyword("normal"),
                        Err(e) if e == "killed" => Value::keyword("killed"),
                        Err(e) => Value::string(&e),
                    };
                    crate::host_ec::procs().finish_pid(child_pid, reason);
                }
                Ok(Value::pid(child_pid))
            }
            "datom.codec.native/encode-int" => {
                let n = val_to_i128(&args[0]);
                if n > i64::MAX as i128 || n < i64::MIN as i128 {
                    return Err(format!("integer out of the encodable 64-bit range: {}", n));
                }
                let u = (n as i64 as u64) ^ 0x8000_0000_0000_0000u64;
                Ok(Value::bytes(&u.to_be_bytes()))
            }
            "datom.codec.native/decode-int" => {
                let b = crate::host_ec::value_bytes(&args[0]);
                if b.len() != 8 {
                    return Err(format!("datom.codec.native/decode-int: expected 8 bytes, got {}", b.len()));
                }
                let u = u64::from_be_bytes(b.try_into().unwrap());
                let n = (u ^ 0x8000_0000_0000_0000u64) as i64;
                Ok(Value::int(n))
            }
            "datom.codec.native/encode-float" => {
                let f = args[0].as_float().or_else(|| args[0].as_int().map(|i| i as f64)).unwrap_or(0.0);
                let bits = f.to_bits();
                let ordered = if f >= 0.0 {
                    bits | 0x8000_0000_0000_0000u64
                } else {
                    !bits
                };
                Ok(Value::bytes(&ordered.to_be_bytes()))
            }
            "datom.codec.native/escape-nul" => {
                let b = crate::host_ec::value_bytes(&args[0]);
                if !b.contains(&0u8) {
                    return Ok(Value::bytes(&b));
                }
                let mut out = Vec::with_capacity(b.len() + 4);
                for &byte in &b {
                    out.push(byte);
                    if byte == 0 {
                        out.push(255);
                    }
                }
                Ok(Value::bytes(&out))
            }
            "ec.edn/read-string-all" | "read-string-all" => {
                let text = crate::host_ec::value_to_string_loose(&args[0]);
                let mut ra = ReaderArena::new();
                let forms = Reader::read_all(text.as_bytes(), &mut ra).map_err(|e| e.msg)?;
                let mut vals = Vec::with_capacity(forms.len());
                for &fid in &forms {
                    vals.push(self.form_to_value_rt(text.as_bytes(), &ra, fid)?);
                }
                Ok(Value::vec(vals))
            }
            "ec.edn/form-status" => {
                let src = args.first().and_then(Value::as_str_owned)
                    .ok_or("ec.edn/form-status expects source text")?;
                use crate::reader::FormBalance;
                Ok(Value::keyword(match crate::reader::check_form_balance(&src) {
                    FormBalance::Empty => "empty",
                    FormBalance::Incomplete => "incomplete",
                    FormBalance::Complete => "complete",
                    FormBalance::Invalid(_) => "invalid",
                }))
            }
            "ec.edn/read-string" | "read-string" => {
                let text = crate::host_ec::value_to_string_loose(&args[0]);
                let mut ra = ReaderArena::new();
                let forms = Reader::read_all(text.as_bytes(), &mut ra).map_err(|e| e.msg)?;
                if let Some(&fid) = forms.first() {
                    self.form_to_value_rt(text.as_bytes(), &ra, fid)
                } else {
                    Ok(Value::nil())
                }
            }
            "ec.sys/load-paths" => {
                let w = self.world.read().unwrap();
                Ok(Value::vec(
                    w.load_paths
                        .iter()
                        .map(|p| Value::string(&p.to_string_lossy()))
                        .collect(),
                ))
            }
            "ec.sys/source-path" => {
                let ns = crate::host_ec::value_to_string_loose(&args[0]);
                Ok(self
                    .find_ns_source_path(&ns)
                    .map(|p| Value::string(&p.to_string_lossy()))
                    .unwrap_or_else(Value::nil))
            }
            "ec.sys/loaded-ns?" => {
                let ns = crate::host_ec::value_to_string_loose(&args[0]);
                Ok(Value::bool(self.world.read().unwrap().loaded_ns.contains(&ns)))
            }
            "ec.core.functions/loaded?" => {
                let ns = crate::host_ec::value_to_string_loose(&args[0]);
                let ns = ns.strip_prefix("Elixir.").unwrap_or(&ns);
                let w = self.world.read().unwrap();
                Ok(Value::bool(w.loaded_ns.contains(ns) || w.ns_vars.contains_key(ns) || w.ns_macros.contains_key(ns)))
            }
            "ec.core.functions/function-info" => {
                let f = match args.first().and_then(Value::as_heap).map(|h| &h.payload) {
                    Some(HeapPayload::Closure {func_id, ..}) => Some(self.get_user_fn(*func_id as usize)),
                    Some(HeapPayload::BoxedClosure(arc)) => Arc::clone(arc).downcast::<UserFn>().ok(),
                    _ => None,
                };
                let Some(f) = f else { return Ok(Value::keyword("undefined")) };
                let pair = |key: &str| Value::tuple(vec![Value::keyword(key), match key {
                    "module" => Value::keyword(&f.def_ns),
                    "type" => Value::keyword("local"),
                    "arity" if f.clauses.len() == 1 => Value::int(f.clauses[0].params.len() as i64),
                    "name" if f.name.is_some() => Value::keyword(&atom_name(f.name.unwrap())),
                    _ => Value::keyword("undefined"),
                }]);
                if let Some(k) = args.get(1) {
                    Ok(pair(&crate::host_ec::value_to_string_loose(k)))
                } else {
                    Ok(Value::list_from_slice(&[pair("module"), pair("name"), pair("type"), pair("arity")]))
                }
            }
            "ec.ns/has-var?" => {
                let ns = crate::host_ec::value_to_string_loose(&args[0]);
                let vn = crate::host_ec::value_to_string_loose(&args[1]);
                let w = self.world.read().unwrap();
                let has = w
                    .ns_vars
                    .get(&ns)
                    .map(|m| m.contains_key(&intern_atom(&vn)))
                    .unwrap_or(false);
                Ok(Value::bool(has))
            }
            "ec.ns/fetch" => {
                let ns = crate::host_ec::value_to_string_loose(&args[0]);
                let vn = crate::host_ec::value_to_string_loose(&args[1]);
                let found = {
                    let w = self.world.read().unwrap();
                    w.ns_vars
                        .get(&ns)
                        .and_then(|m| m.get(&intern_atom(&vn)))
                        .cloned()
                        .or_else(|| w.globals.get(&intern_atom(&format!("{}/{}", ns, vn))).cloned())
                };
                if let Some(v) = found {
                    Ok(v)
                } else if self.maybe_load_lazy_embedded(&ns)? {
                    let w = self.world.read().unwrap();
                    Ok(w.ns_vars
                        .get(&ns)
                        .and_then(|m| m.get(&intern_atom(&vn)))
                        .cloned()
                        .or_else(|| w.globals.get(&intern_atom(&format!("{}/{}", ns, vn))).cloned())
                        .unwrap_or_else(Value::nil))
                } else {
                    Ok(Value::nil())
                }
            }
            "ec.ns/peek" => {
                let ns = crate::host_ec::value_to_string_loose(&args[0]);
                let vn = crate::host_ec::value_to_string_loose(&args[1]);
                let w = self.world.read().unwrap();
                if let Some(v) = w.ns_vars.get(&ns).and_then(|m| m.get(&intern_atom(&vn))) {
                    Ok(Value::tuple(vec![Value::keyword("ok"), v.clone()]))
                } else {
                    Ok(Value::keyword("error"))
                }
            }
            "ec.ns/alias-target" => {
                let ns = crate::host_ec::value_to_string_loose(&args[0]);
                let al = crate::host_ec::value_to_string_loose(&args[1]);
                let w = self.world.read().unwrap();
                Ok(w.ns_aliases
                    .get(&ns)
                    .and_then(|m| m.get(&al))
                    .map(|s| Value::string(s))
                    .unwrap_or_else(Value::nil))
            }
            "ec.sys/ensure-loaded" => {
                let ns = crate::host_ec::value_to_string_loose(&args[0]);
                self.load_namespace_file(&ns, None, &[], false)?;
                Ok(Value::keyword("ok"))
            }
            "ec.sys/add-load-path" => {
                let dir = crate::host_ec::value_to_string_loose(&args[0]);
                self.add_load_path(std::path::PathBuf::from(dir));
                Ok(Value::keyword("ok"))
            }
            "ec.env/current-ns" => Ok(Value::string(&self.current_ns)),
            "ec.env/set-ns!" => {
                let next_ns = crate::host_ec::value_to_string_loose(&args[0]);
                let prev = self.current_ns.clone();
                self.set_current_ns(next_ns);
                Ok(Value::string(&prev))
            }
            "ec.env/namespaces" => Ok(self.namespace_names()),
            "ec.env/ns-generations" => {
                // {ns generation} for the named namespaces; 0 for one never
                // defined into (its first definition then changes the answer).
                let names = self.seq_to_vec_forced(args.first().unwrap_or(&Value::nil()))?;
                let w = self.world.read().unwrap();
                let mut m = Value::empty_map();
                for ns in names {
                    let name = crate::host_ec::value_to_string_loose(&ns);
                    let g = w.ns_gens.get(&name).copied().unwrap_or(0);
                    m = m.map_assoc(Value::string(&name), Value::int(g as i64));
                }
                Ok(m)
            }
            // Return the evaluator's forms, never a rendering of them. Expose
            // the presence of captures without publishing their values.
            "ec.fn/definition" => {
                let Some(payload) = args.first().and_then(Value::payload_ref) else {
                    return Ok(Value::nil());
                };
                let (function, captured) = match payload {
                    HeapPayload::Closure { func_id, captures, .. } => {
                        (self.get_user_fn(*func_id as usize), !captures.is_empty())
                    }
                    HeapPayload::BoxedClosure(value) => {
                        let Ok(f) = Arc::clone(value).downcast::<UserFn>() else {
                            return Ok(Value::nil());
                        };
                        (f, false)
                    }
                    _ => return Ok(Value::nil()),
                };
                let clauses = function.clauses.iter().map(|c| {
                    Value::empty_map()
                        .map_assoc(Value::keyword("params"), Value::vec(c.params.clone()))
                        .map_assoc(Value::keyword("body"), Value::vec(c.body.clone()))
                        .map_assoc(Value::keyword("guarded?"), Value::bool(c.guard.is_some()))
                        .map_assoc(Value::keyword("variadic?"), Value::bool(c.variadic.is_some()))
                }).collect();
                // Conservative lookup for unqualified operators. A local,
                // referred, dynamic or global binding rules out assuming
                // primitive dispatch even if its current value is nil.
                let ns = &function.def_ns;
                let mut bound = Vec::new();
                if let Some(names) = args.get(1) {
                    for name in as_vec_items(names).ok_or("expected a vector of symbols")? {
                        let sym = name.as_symbol().ok_or("expected a symbol")?;
                        if atom_name(sym).contains('/') {
                            return Err("expected an unqualified symbol".into());
                        }
                        let dynamic = self.lookup_dynamic(ns, sym).is_some();
                        let w = self.world.read().unwrap();
                        let shadowed_global = w.globals.get(&sym).is_some_and(|v| {
                            v.as_prim().map_or(true, |(aid, _)| aid != sym)
                        });
                        if dynamic || shadowed_global || w.macros.contains_key(&sym)
                            || w.ns_vars.get(ns).is_some_and(|m| m.contains_key(&sym))
                            || w.ns_refers.get(ns).is_some_and(|m| m.contains_key(&sym))
                            || w.ns_macros.get(ns).is_some_and(|m| m.contains_key(&sym))
                        {
                            bound.push(name.clone());
                        }
                    }
                }
                Ok(Value::empty_map()
                    .map_assoc(Value::keyword("ns"), Value::string(ns))
                    .map_assoc(Value::keyword("name"), function.name.map(|id| Value::string(&atom_name(id))).unwrap_or_else(Value::nil))
                    .map_assoc(Value::keyword("macro?"), Value::bool(function.is_macro))
                    .map_assoc(Value::keyword("captured?"), Value::bool(captured || function.env.is_some()))
                    .map_assoc(Value::keyword("bound"), Value::vec(bound))
                    .map_assoc(Value::keyword("clauses"), Value::vec(clauses)))
            }
            "ec.env/generation" => Ok(Value::int(self.world_ver.load(Ordering::Acquire) as i64)),
            // Bytecode promotion also advances world_ver. Only binding changes
            // invalidate observations of resolved executable forms.
            "ec.env/binding-generation" => Ok(Value::int(REDEF_EPOCH.load(Ordering::Acquire) as i64)),
            "ec.env/ns-vars" => {
                let ns = args.first().map(crate::host_ec::value_to_string_loose);
                Ok(self.namespace_vars(ns.as_deref().unwrap_or(&self.current_ns)))
            }
            "ec.env/ns-aliases" => {
                let ns = args
                    .first()
                    .map(crate::host_ec::value_to_string_loose)
                    .unwrap_or_else(|| self.current_ns.clone());
                let w = self.world.read().unwrap();
                let mut out = Value::empty_map();
                if let Some(m) = w.ns_aliases.get(&ns) {
                    for (al, target) in m {
                        out = out.map_assoc(Value::string(al), Value::string(target));
                    }
                }
                Ok(out)
            }
            "ec.env/ns-refers" => {
                let ns = args
                    .first()
                    .map(crate::host_ec::value_to_string_loose)
                    .unwrap_or_else(|| self.current_ns.clone());
                let w = self.world.read().unwrap();
                let mut out = Value::empty_map();
                if let Some(m) = w.ns_refers.get(&ns) {
                    for (&sym, target) in m {
                        out = out.map_assoc(Value::string(&atom_name(sym)), Value::string(target));
                    }
                }
                Ok(out)
            }
            "ec.sys/source-text" | "ec.env/loaded-source" => {
                let path = args.first().and_then(Value::as_str_owned).ok_or("expected source path")?;
                let key = std::path::Path::new(&path).canonicalize().map_err(|e| e.to_string())?;
                if let Some(caps) = &self.world.read().unwrap().caps {
                    caps.check_fs_path(&key, name)?;
                }
                if name == "ec.sys/source-text" {
                    let bytes = crate::literate::load_source_bytes(&key)?;
                    return String::from_utf8(bytes).map(|s| Value::string(&s)).map_err(|e| e.to_string());
                }
                Ok(self.world.read().unwrap().loaded_sources.get(&key)
                    .map(|s| Value::string(s)).unwrap_or_else(Value::nil))
            }
            "ec.env/publish-definitions!" => {
                // Enchant prepares closures and declaration metadata. The evaluator owns
                // the single critical section that changes var roots and invalidates callers.
                let entries = args.first().and_then(as_vec_items).ok_or("expected definition vector")?;
                let files = args.get(1).and_then(as_vec_items).ok_or("expected source vector")?;
                let mut staged_files = Vec::new();
                for f in files {
                    let path = f.map_get(&Value::keyword("path")).as_str_owned().ok_or("expected path")?;
                    let key = std::path::Path::new(&path).canonicalize().map_err(|e| e.to_string())?;
                    let old = f.map_get(&Value::keyword("basis")).as_str_owned().ok_or("missing loaded basis")?;
                    let new = f.map_get(&Value::keyword("source")).as_str_owned().ok_or("missing source")?;
                    staged_files.push((key, old, new));
                }
                let mut bindings = Vec::new();
                for e in entries {
                    let ns = e.map_get(&Value::keyword("ns")).as_str_owned().ok_or("expected namespace")?;
                    let name = e.map_get(&Value::keyword("name")).as_str_owned().ok_or("expected var name")?;
                    let sym = intern_atom(&name);
                    let qualified = intern_atom(&format!("{ns}/{name}"));
                    bindings.push((ns, sym, qualified, e));
                }
                let mut w = self.world.write().unwrap();
                for (key, old, _) in &staged_files {
                    if w.loaded_sources.get(key).map(AsRef::as_ref) != Some(old.as_str()) {
                        return Err("stale loaded source".into());
                    }
                }
                for (ns, sym, _, e) in &bindings {
                    let old = w.repl_var_meta.get(&(ns.clone(), *sym)).cloned().unwrap_or_else(Value::nil);
                    let root = w.ns_vars.get(ns).and_then(|vars| vars.get(sym)).cloned().unwrap_or_else(Value::nil);
                    if old != e.map_get(&Value::keyword("basis")) || !root.identical(&e.map_get(&Value::keyword("root"))) {
                        return Err("stale live definition".into());
                    }
                }
                let entries_empty = bindings.is_empty();
                for (ns, sym, qualified, e) in bindings {
                    let value = e.map_get(&Value::keyword("value"));
                    let meta = e.map_get(&Value::keyword("meta"));
                    w.globals.insert(qualified, value.clone());
                    w.var_meta.insert(qualified, meta.clone());
                    if Self::is_root_ns(&ns) {
                        w.globals.insert(sym, value.clone());
                        w.var_meta.insert(sym, meta.clone());
                    }
                    w.ns_vars.entry(ns.clone()).or_default().insert(sym, value);
                    w.repl_var_meta.insert((ns, sym), meta);
                }
                for (key, _, new) in staged_files { w.loaded_sources.insert(key, new.into()); }
                if !entries_empty {
                    w.bc_fns.fill(None);
                    self.bump_world_ver();
                }
                Ok(Value::keyword("published"))
            }
            "ec.env/var-meta" => {
                let (ns, sym_s) = if args.len() >= 2 {
                    (
                        crate::host_ec::value_to_string_loose(&args[0]),
                        crate::host_ec::value_to_string_loose(&args[1]),
                    )
                } else if let Some(raw) = args.first().map(crate::host_ec::value_to_string_loose) {
                    if let Some((a, b)) = raw.split_once('/') {
                        let resolved_ns = self
                            .world
                            .read()
                            .unwrap()
                            .ns_aliases
                            .get(&self.current_ns)
                            .and_then(|m| m.get(a).cloned())
                            .unwrap_or_else(|| a.to_string());
                        (resolved_ns, b.to_string())
                    } else {
                        let w = self.world.read().unwrap();
                        let sym_id = intern_atom(&raw);
                        if w.repl_var_meta.contains_key(&(self.current_ns.clone(), sym_id)) {
                            (self.current_ns.clone(), raw)
                        } else if let Some(ref_ns) = w.ns_refers.get(&self.current_ns).and_then(|r| r.get(&sym_id)).cloned() {
                            (ref_ns, raw)
                        } else if w.repl_var_meta.contains_key(&("core".to_string(), sym_id)) {
                            ("core".to_string(), raw)
                        } else {
                            (self.current_ns.clone(), raw)
                        }
                    }
                } else {
                    return Ok(Value::nil());
                };
                let w = self.world.read().unwrap();
                let key = (ns, intern_atom(&sym_s));
                Ok(w.repl_var_meta.get(&key).cloned().unwrap_or_else(Value::nil))
            }
            "ec.env/set-var-meta!" => {
                let ns = crate::host_ec::value_to_string_loose(&args[0]);
                let sym = intern_atom(&crate::host_ec::value_to_string_loose(&args[1]));
                let m = args.get(2).cloned().unwrap_or_else(Value::empty_map);
                self.world.write().unwrap().repl_var_meta.insert((ns, sym), m.clone());
                Ok(m)
            }
            "ec.env/undef!" => {
                let ns = crate::host_ec::value_to_string_loose(&args[0]);
                let sym = intern_atom(&crate::host_ec::value_to_string_loose(&args[1]));
                {
                    let mut w = self.world.write().unwrap();
                    if let Some(m) = w.ns_vars.get_mut(&ns) {
                        m.remove(&sym);
                    }
                    if let Some(m) = w.ns_macros.get_mut(&ns) {
                        m.remove(&sym);
                    }
                    w.repl_var_meta.remove(&(ns.clone(), sym));
                    *w.ns_gens.entry(ns.clone()).or_insert(0) += 1;
                    w.globals.remove(&intern_atom(&format!("{}/{}", ns, atom_name(sym))));
                    if Self::is_root_ns(&ns) {
                        w.globals.remove(&sym);
                        w.macros.remove(&sym);
                    }
                }
                self.bump_world_ver();
                Ok(Value::bool(true))
            }
            "ec.env/protocols" => {
                let w = self.world.read().unwrap();
                let mut out = Value::empty_map();
                for (pname, methods) in &w.protocol_methods {
                    let mv: Vec<Value> = methods.iter().map(|&m| Value::string(&atom_name(m))).collect();
                    out = out.map_assoc(Value::string(pname), Value::vec(mv));
                }
                Ok(out)
            }
            "ec.env/protocol-impls" => {
                let w = self.world.read().unwrap();
                let mut out = Value::empty_map();
                for (&msym, impls) in &w.protocols {
                    let mut tags: Vec<String> = impls.keys().cloned().collect();
                    tags.sort();
                    let tv: Vec<Value> = tags.into_iter().map(|t| Value::string(&t)).collect();
                    out = out.map_assoc(Value::string(&atom_name(msym)), Value::vec(tv));
                }
                Ok(out)
            }
            "ec.env/multimethods" => {
                let w = self.world.read().unwrap();
                let mut out = Value::empty_map();
                // Discover pure-Enchant multimethods (closures tagged with :__ec_multi atom).
                let multi_kw = Value::keyword("__ec_multi");
                let methods_kw = Value::keyword("methods");
                for vars in w.ns_vars.values() {
                    for (&vsym, val) in vars {
                        let rm = val.raw_meta();
                        if !rm.is_map_like() {
                            continue;
                        }
                        let st_atom = rm.map_get(&multi_kw);
                        if let Ok(st) = crate::value::atom_deref(&st_atom) {
                            let mmap = st.map_get(&methods_kw);
                            let dvals: Vec<Value> = if mmap.is_map_like() {
                                mmap.map_entries().into_iter().map(|(k, _)| k).collect()
                            } else {
                                Vec::new()
                            };
                            out = out.map_assoc(Value::string(&atom_name(vsym)), Value::vec(dvals));
                        }
                    }
                }
                Ok(out)
            }
            "ec.env/type-tag" => {
                let v = args.first().cloned().unwrap_or_else(Value::nil);
                Ok(Value::string(&Self::value_type_tag(&v)))
            }
            "ec.env/builtins" => {
                let mut names: std::collections::BTreeSet<String> = std::collections::BTreeSet::new();
                for &k in fast_op_table().keys() {
                    names.insert(atom_name(k));
                }
                for s in [
                    "+", "-", "*", "/", "quot", "rem", "mod", "inc", "dec", "abs", "min", "max",
                    "=", "not=", "<", "<=", ">", ">=", "compare", "not", "nil?", "some?", "true?",
                    "false?", "boolean", "int?", "integer?", "float?", "number?", "string?",
                    "keyword?", "symbol?", "vector?", "map?", "set?", "list?", "seq?", "fn?",
                    "coll?", "associative?", "sequential?", "counted?", "reversible?",
                    "str", "pr-str", "prn-str", "println", "print", "pr", "prn",
                    "list", "list*", "vec", "vector", "cons", "conj", "first", "second", "rest",
                    "next", "last", "butlast", "nth", "count", "empty?", "seq", "into", "concat",
                    "reverse", "sort", "sort-by", "map", "mapv", "mapcat", "filter", "filterv",
                    "remove", "reduce", "reduce-kv", "apply", "partial", "comp", "identity",
                    "constantly", "take", "drop", "take-while", "drop-while", "partition",
                    "group-by", "frequencies", "zipmap", "interleave", "interpose", "range",
                    "repeat", "repeatedly", "iterate", "some", "every?", "not-any?", "not-every?",
                    "get", "get-in", "assoc", "assoc-in", "dissoc", "update", "update-in", "merge",
                    "merge-with", "select-keys", "keys", "vals", "find", "contains?", "disj",
                    "hash-map", "hash-set",
                    "atom", "atom?", "deref", "reset!", "swap!", "add-watch", "remove-watch",
                    "meta", "with-meta", "eval", "resolve", "in-ns", "gensym",
                    "symbol", "keyword", "name", "namespace", "ex-info", "ex-data", "ex-message",
                    "ec.sys/eval-string", "ec.sys/load-file", "ec.sys/source-path",
                    "ec.sys/loaded-ns?", "ec.sys/ensure-loaded", "ec.sys/load-paths",
                    "ec.sys/add-load-path", "ec.sys/cwd", "ec.sys/env", "ec.sys/envs",
                    "ec.sys/cmd", "ec.sys/pid", "ec.sys/argv", "ec.sys/runtime-id",
                    "ec.env/current-ns", "ec.env/set-ns!", "ec.env/namespaces", "ec.env/ns-vars",
                    "ec.env/ns-aliases", "ec.env/ns-refers", "ec.env/var-meta",
                    "ec.env/set-var-meta!", "ec.sys/source-text", "ec.env/loaded-source", "ec.env/publish-definitions!", "ec.env/undef!", "ec.env/protocols",
                    "ec.env/protocol-impls", "ec.env/multimethods", "ec.env/type-tag",
                    "ec.env/builtins", "ec.env/macroexpand-1", "ec.env/macroexpand-all",
                    "ec.eval/with-condition-hook", "ec.eval/frames", "ec.eval/in-frame",
                    "ec.eval/eval-captured",
                    "ec.idx/ask", "ec.idx/callers", "ec.idx/impact", "ec.idx/symbols", "ec.idx/reload!",
                    "ec.anf/inspect", "ec.anf/source-view", "ec.fn/source", "ec.fn/definition", "ec.edn/read-string", "ec.edn/read-string-all", "ec.edn/form-status",
                    "ec.data.json/encode", "ec.data.json/decode", "ec.io/read-line",
                    "ec.io.files/read", "ec.io.files/write", "ec.io.files/exists?", "ec.io.files/ls", "ec.io.files/glob",
                    "ec.io.net/listen-unix", "ec.io.net/connect-unix", "ec.io.net/listen-tcp",
                    "ec.io.net/connect-tcp", "ec.io.net/accept", "ec.io.net/recv", "ec.io.net/send", "ec.io.net/close",
                    "ec.system.process/spawn", "ec.system.process/spawn-actor", "ec.system.process/self", "ec.system.process/send",
                    "ec.system.process/exit", "ec.system.process/alive?", "ec.system.process/monitor", "ec.system.process/link",
                    "ec.system.process/pdict-get", "ec.system.process/pdict-put", "ec.system.process/reap-realm",
                    "ec.realm/current-id", "ec.broker/rpc", "ec.realm/run-isolated", "ec.realm/create",
                    "ec.realm/list", "ec.realm/get", "ec.realm/put-service!", "ec.realm/get-service",
                    "ec.table/new", "ec.table/get", "ec.table/put", "ec.table/whereis",
                    "ec.data.views/new", "ec.data.views/delta!", "ec.data.views/totals",
                    "compiler.jit/tier-stats", "ec.mem/stats", "ec.mem/collect!", "ec.trace/reset!",
                    "ec.kernel/prim", "ec.kernel/prim?", "ec.kernel/prim-name", "ec.kernel/prims",
                    "ec.compiler.world/graph", "ec.compiler.world/vm-audit",
                    "ec.system/lazy-modules", "ec.image/paged-stats",
                ] {
                    names.insert(s.to_string());
                }
                Ok(Value::vec(names.into_iter().map(|s| Value::string(&s)).collect()))
            }
            "ec.env/macroexpand-1" => {
                let form = args.first().cloned().unwrap_or_else(Value::nil);
                if let Some(items) = as_list_items(&form) {
                    if let Some(sym) = items.first().and_then(|v| v.as_symbol()) {
                        if let Some(mf) = self.resolve_macro(sym) {
                            self.macro_expansions += 1;
                            return self.call_user_fn(&mf, &items[1..]);
                        }
                    }
                }
                Ok(form)
            }
            "ec.env/macroexpand-all" => {
                let form = args.first().cloned().unwrap_or_else(Value::nil);
                self.macroexpand_all(&form)
            }
            "ec.eval/with-condition-hook" => {
                if args.len() < 2 {
                    return Err("ec.eval/with-condition-hook expects (handler-fn thunk)".into());
                }
                let handler = args[0].clone();
                let thunk = args[1].clone();
                let prev_hook = self.condition_hook.replace(handler);
                let prev_try_depth = self.try_depth;
                let prev_frames_len = self.debug_frames.len();
                self.try_depth = 0;
                let res = self.apply_value(&thunk, &[]);
                self.try_depth = prev_try_depth;
                self.condition_hook = prev_hook;
                self.debug_frames.truncate(prev_frames_len);
                res
            }
            "ec.eval/frames" => Ok(self.frames_to_value()),
            "ec.eval/in-frame" => {
                if args.len() < 2 {
                    return Err("ec.eval/in-frame expects (frame-id code-str-or-form)".into());
                }
                let fid = args[0].as_int().ok_or("ec.eval/in-frame: frame-id must be int")? as u32;
                let frame = self
                    .debug_frames
                    .iter()
                    .rev()
                    .find(|f| f.id == fid)
                    .cloned()
                    .ok_or_else(|| format!("ec.eval/in-frame: frame {} not found", fid))?;
                let saved_ns = self.current_ns.clone();
                self.set_current_ns(frame.ns.clone());
                let res = if let Some(code_s) = args[1].as_str_owned() {
                    let bytes = code_s.as_bytes();
                    let mut ra = ReaderArena::new();
                    match Reader::read_all(bytes, &mut ra) {
                        Err(e) => Err(format!("syntax error: {}", e.msg)),
                        Ok(forms) => {
                            let mut last = Value::nil();
                            let mut err = None;
                            for form_id in forms {
                                let v = Self::form_to_value(bytes, &ra, form_id);
                                match self.macroexpand_all(&v).and_then(|exp| self.eval_val(&exp, &frame.env)) {
                                    Ok(val) => last = val,
                                    Err(e) => {
                                        err = Some(e);
                                        break;
                                    }
                                }
                            }
                            match err {
                                Some(e) => Err(e),
                                None => Ok(last),
                            }
                        }
                    }
                } else {
                    self.macroexpand_all(&args[1])
                        .and_then(|exp| self.eval_val(&exp, &frame.env))
                };
                self.set_current_ns(saved_ns);
                res
            }
            "ec.eval/eval-captured" => {
                let (ns_opt, code_s) = if args.len() >= 2 {
                    let ns_s = if args[0].is_nil() {
                        None
                    } else {
                        Some(crate::host_ec::value_to_string_loose(&args[0]))
                    };
                    (ns_s, crate::host_ec::value_to_string_loose(&args[1]))
                } else if args.len() == 1 {
                    (None, crate::host_ec::value_to_string_loose(&args[0]))
                } else {
                    return Err("ec.eval/eval-captured expects ([ns] code)".into());
                };
                let prev_ns = self.current_ns.clone();
                let switched = if let Some(ref target_ns) = ns_opt {
                    if !target_ns.is_empty() && target_ns != &self.current_ns {
                        self.set_current_ns(target_ns.clone());
                        true
                    } else {
                        false
                    }
                } else {
                    false
                };
                let prev_silent = self.silent;
                let prev_log = std::mem::take(&mut self.output_log);
                self.silent = true;
                let res = self.eval_source(code_s.as_bytes());
                let captured = if self.output_log.is_empty() {
                    String::new()
                } else {
                    let mut s = self.output_log.join("\n");
                    s.push('\n');
                    s
                };
                self.output_log = prev_log;
                self.silent = prev_silent;
                let active_ns = self.current_ns.clone();
                if switched && active_ns == ns_opt.as_deref().unwrap_or("") {
                    self.set_current_ns(prev_ns);
                }
                let mut out = Value::empty_map()
                    .map_assoc(Value::keyword("out"), Value::string(&captured))
                    .map_assoc(Value::keyword("ns"), Value::string(&active_ns));
                match res {
                    Ok(v) => {
                        out = out
                            .map_assoc(Value::keyword("ok"), Value::bool(true))
                            .map_assoc(Value::keyword("value"), v);
                    }
                    Err(e) => {
                        out = out
                            .map_assoc(Value::keyword("ok"), Value::bool(false))
                            .map_assoc(Value::keyword("error"), Value::string(&e));
                    }
                }
                Ok(out)
            }
            "in-ns" => {
                let ns_s = args
                    .first()
                    .map(crate::host_ec::value_to_string_loose)
                    .unwrap_or_else(|| "user".to_string());
                self.set_current_ns(ns_s.clone());
                self.world.write().unwrap().loaded_ns.insert(ns_s.clone());
                Ok(Value::symbol(&ns_s))
            }
            "ec.sys/eval-string" => {
                let code = crate::host_ec::value_to_string_loose(&args[0]);
                self.eval_source(code.as_bytes())
            }
            "ec.sys/load-file" => {
                let path_s = crate::host_ec::value_to_string_loose(&args[0]);
                let path = std::path::PathBuf::from(&path_s);
                let src = crate::literate::load_source_bytes(&path)?;
                let mut ra = ReaderArena::new();
                let forms = Reader::read_all(&src, &mut ra)
                    .map_err(|e| format!("{}: {}", path.display(), e.msg))?;
                let saved_ns = self.current_ns.clone();
                let saved_file = self.current_source_file.replace(path_s.clone());
                let saved_line = self.current_source_line;
                let saved_form_src = self.current_form_source.take();
                let line_starts = compute_line_starts(&src);
                let env = EnvFrame::default();
                let mut last = Value::nil();
                for fid in &forms {
                    let sp = ra.spans[fid.0 as usize];
                    let start = sp.start as usize;
                    let end = (sp.start + sp.len) as usize;
                    self.current_source_line = Some(offset_to_line(&line_starts, start) as u32);
                    self.current_form_source = src
                        .get(start..end)
                        .and_then(|b| std::str::from_utf8(b).ok())
                        .map(|s| s.to_string());
                    let v = match self.form_to_value_rt(&src, &ra, *fid) {
                        Ok(v) => v,
                        Err(e) => {
                            self.current_source_file = saved_file;
                            self.current_source_line = saved_line;
                            self.current_form_source = saved_form_src;
                            self.set_current_ns(saved_ns);
                            return Err(e);
                        }
                    };
                    match self.eval_val(&v, &env) {
                        Ok(val) => last = val,
                        Err(e) => {
                            self.current_source_file = saved_file;
                            self.current_source_line = saved_line;
                            self.current_form_source = saved_form_src;
                            self.set_current_ns(saved_ns);
                            return Err(e);
                        }
                    }
                }
                if let Ok(key) = path.canonicalize() {
                    self.world.write().unwrap().loaded_sources.insert(key, String::from_utf8_lossy(&src).into());
                }
                self.current_source_file = saved_file;
                self.current_source_line = saved_line;
                self.current_form_source = saved_form_src;
                self.set_current_ns(saved_ns);
                Ok(last)
            }
            "eval" => {
                let form = args.first().cloned().unwrap_or_else(Value::nil);
                let env = EnvFrame::default();
                self.eval_val(&form, &env)
            }
            "resolve" => {
                let Some(sym) = args.first().and_then(|v| v.as_symbol()) else {
                    return Ok(Value::nil());
                };
                let name = atom_name(sym);
                let short = name.strip_prefix("clojure.core/").unwrap_or(&name);
                let is_special = matches!(
                    short,
                    "if" | "do" | "let" | "let*" | "fn" | "fn*" | "def" | "defn" | "defn-"
                        | "defmacro" | "defmulti" | "defmethod" | "defprotocol" | "defrecord"
                        | "deftype" | "reify" | "extend-type" | "loop" | "recur" | "try"
                        | "throw" | "quote" | "var" | "and" | "or" | "when" | "when-not"
                        | "cond" | "case" | "->" | "->>" | "comment" | "declare" | "ns"
                        | "require" | "use" | "eval" | "resolve"
                );
                if is_special
                    || self.resolve_symbol(sym).is_some()
                    || self.resolve_macro(sym).is_some()
                    || self.is_known_builtin(short)
                {
                    Ok(args[0].clone())
                } else {
                    Ok(Value::nil())
                }
            }
            "ec.val/raw-meta" => Ok(args.first().map(|v| v.raw_meta()).unwrap_or_else(Value::nil)),
            "ec.val/with-raw-meta" => {
                if args.len() != 2 {
                    return Err("ec.val/with-raw-meta expects 2 args".into());
                }
                Ok(args[0].with_raw_meta(args[1].clone()))
            }
            "ec.val/realized?" => {
                let realized = if let Some(v) = args.first() {
                    let rm = v.raw_meta();
                    if rm.is_map_like() && rm.map_get(&Value::keyword("__ec_delay")).is_truthy() {
                        let st = crate::value::atom_deref(v).unwrap_or_else(|_| Value::nil());
                        st.map_get(&Value::keyword("status")) != Value::keyword("pending")
                    } else if rm.is_map_like() && rm.map_get(&Value::keyword("__ec_promise")).is_truthy() {
                        let st = crate::value::atom_deref(v).unwrap_or_else(|_| Value::nil());
                        st.map_get(&Value::keyword("delivered?")).is_truthy()
                    } else if let Some(HeapPayload::LazySeq(cell)) = v.payload_ref() {
                        matches!(&*cell.lock().unwrap(), LazyState::Realized(_))
                    } else {
                        true
                    }
                } else {
                    true
                };
                Ok(Value::bool(realized))
            }
            "ec.proto/extend-type-map" => {
                if args.len() < 3 {
                    return Err("ec.proto/extend-type-map expects 3 args".into());
                }
                let raw_t = if args[0].is_nil() {
                    "nil".to_string()
                } else {
                    crate::host_ec::value_to_string_loose(&args[0])
                };
                let ttag = Self::normalize_proto_type_tag(&raw_t);
                let mmap = &args[2];
                if mmap.is_map_like() {
                    let mut w = self.world.write().unwrap();
                    for (k, f) in mmap.map_entries() {
                        let mname = crate::host_ec::value_to_string_loose(&k);
                        let clean = mname.trim_start_matches(':');
                        let msym = intern_atom(clean);
                        w.protocols.entry(msym).or_default().insert(ttag.clone(), f);
                    }
                    drop(w);
                    self.bump_world_ver();
                }
                Ok(Value::nil())
            }
            "ec.var/push-bindings" => {
                let mut frame = HashMap::new();
                if let Some(m) = args.first() {
                    if m.is_map_like() {
                        for (k, v) in m.map_entries() {
                            if let Some(sym) = k.as_symbol() {
                                let qsym = self.canonical_var_sym(sym);
                                frame.insert(qsym, v.clone());
                                frame.insert(sym, v);
                            }
                        }
                    }
                }
                self.dynamic_bindings.push(frame);
                Ok(Value::nil())
            }
            "ec.var/pop-bindings" => {
                self.dynamic_bindings.pop();
                Ok(Value::nil())
            }
            "ec.var/get-root" => {
                if args.is_empty() {
                    return Err("ec.var/get-root requires a var".into());
                }
                let sym = args[0].as_symbol().ok_or("ec.var/get-root requires a var")?;
                let qsym = self.canonical_var_sym(sym);
                let w = self.world.read().unwrap();
                let name = atom_name(qsym);
                let val = if let Some((ns_p, sh)) = name.split_once('/') {
                    w.ns_vars
                        .get(ns_p)
                        .and_then(|m| m.get(&intern_atom(sh)))
                        .or_else(|| w.globals.get(&qsym))
                        .cloned()
                        .unwrap_or_else(Value::nil)
                } else {
                    w.globals
                        .get(&qsym)
                        .or_else(|| w.ns_vars.get("ec.core").and_then(|m| m.get(&qsym)))
                        .or_else(|| w.ns_vars.get("core").and_then(|m| m.get(&qsym)))
                        .cloned()
                        .unwrap_or_else(Value::nil)
                };
                Ok(val)
            }
            "ec.var/alter-root" => {
                if args.len() < 2 {
                    return Err("ec.var/alter-root requires var and fn".into());
                }
                let sym = args[0].as_symbol().ok_or("ec.var/alter-root requires a var")?;
                let qsym = self.canonical_var_sym(sym);
                let cur = {
                    let w = self.world.read().unwrap();
                    let name = atom_name(qsym);
                    if let Some((ns_p, sh)) = name.split_once('/') {
                        w.ns_vars
                            .get(ns_p)
                            .and_then(|m| m.get(&intern_atom(sh)))
                            .or_else(|| w.globals.get(&qsym))
                            .cloned()
                            .unwrap_or_else(Value::nil)
                    } else {
                        w.globals
                            .get(&qsym)
                            .or_else(|| w.ns_vars.get("ec.core").and_then(|m| m.get(&qsym)))
                            .or_else(|| w.ns_vars.get("core").and_then(|m| m.get(&qsym)))
                            .cloned()
                            .unwrap_or_else(Value::nil)
                    }
                };
                let mut call_args = vec![cur];
                call_args.extend_from_slice(&args[2..]);
                let new_val = self.apply_value(&args[1], &call_args)?;
                {
                    let mut w = self.world.write().unwrap();
                    let name = atom_name(qsym);
                    if let Some((ns_p, sh)) = name.split_once('/') {
                        let sh_id = intern_atom(sh);
                        w.ns_vars
                            .entry(ns_p.to_string())
                            .or_default()
                            .insert(sh_id, new_val.clone());
                        w.globals.insert(qsym, new_val.clone());
                        if Self::is_root_ns(ns_p) {
                            w.globals.insert(sh_id, new_val.clone());
                        }
                    } else {
                        w.globals.insert(qsym, new_val.clone());
                        for root_ns in ["ec.core", "core", "user"] {
                            if let Some(m) = w.ns_vars.get_mut(root_ns) {
                                if m.contains_key(&qsym) {
                                    m.insert(qsym, new_val.clone());
                                }
                            }
                            let rq = intern_atom(&format!("{}/{}", root_ns, name));
                            if w.globals.contains_key(&rq) {
                                w.globals.insert(rq, new_val.clone());
                            }
                        }
                    }
                    for slot in &mut w.bc_fns {
                        *slot = None;
                    }
                }
                self.bump_world_ver();
                Ok(new_val)
            }
            "ec.var/ns-publics" => {
                let ns_str = args
                    .first()
                    .map(|v| crate::host_ec::value_to_string_loose(v))
                    .unwrap_or_else(|| self.current_ns.clone());
                let w = self.world.read().unwrap();
                let mut out = Value::empty_map();
                if let Some(vars) = w.ns_vars.get(&ns_str) {
                    for (&sym_id, _) in vars {
                        let short = atom_name(sym_id);
                        let qsym = intern_atom(&format!("{}/{}", ns_str, short));
                        let mut vm = Value::empty_map();
                        vm = vm.map_assoc(Value::keyword("__ec_var"), Value::bool(true));
                        let var_val = Value::sym_id(qsym).with_raw_meta(vm);
                        out = out.map_assoc(Value::sym_id(sym_id), var_val);
                    }
                }
                Ok(out)
            }
            "ec.val/lazy-seq?" => {
                let mut is_lazy = false;
                if let Some(mut cur) = args.first() {
                    for _ in 0..8 {
                        match cur.payload_ref() {
                            Some(HeapPayload::LazySeq(_)) => {
                                is_lazy = true;
                                break;
                            }
                            Some(HeapPayload::Cons(_, tl)) => cur = tl,
                            _ => break,
                        }
                    }
                }
                Ok(Value::bool(is_lazy))
            }
            "ec.val/big-int?" => {
                let is_big = args
                    .first()
                    .and_then(|v| v.as_heap())
                    .map(|h| matches!(h.payload, HeapPayload::BigInt(_)))
                    .unwrap_or(false);
                Ok(Value::bool(is_big))
            }
            "ec.float/to-bits" => {
                let f = args.first().and_then(numeric_as_f64).ok_or("ec.float/to-bits requires a number")?;
                // Preserve canonical NaN bits as standard IEEE quiet NaN 0x7ff8_0000_0000_0000
                let bits = if f.is_nan() { 0x7ff8_0000_0000_0000u64 } else { f.to_bits() };
                Ok(Value::int(bits as i64))
            }
            "ec.float/from-bits" => {
                let b = args.first().and_then(|v| v.as_int()).ok_or("ec.float/from-bits requires an int")?;
                Ok(Value::float(f64::from_bits(b as u64)))
            }
            "ec.float/from-f64-exact-ratio" => {
                let f = args.first().and_then(numeric_as_f64).ok_or("requires a number")?;
                match Ratio::from_f64_exact(f) {
                    Some(r) => Ok(Value::ratio(r)),
                    None => Err("cannot rationalize non-finite float".into()),
                }
            }
            "ec.str/parse-double-raw" => {
                let Some(s) = args.first().and_then(|v| v.as_str_owned()) else {
                    return Err("parse-double requires a string".into());
                };
                match s.parse::<f64>() {
                    Ok(f) => Ok(Value::float(f)),
                    Err(_) => Ok(Value::nil()),
                }
            }
            "ec.math/sin" => Ok(Value::float(numeric_as_f64(&args[0]).unwrap_or(f64::NAN).sin())),
            "ec.math/cos" => Ok(Value::float(numeric_as_f64(&args[0]).unwrap_or(f64::NAN).cos())),
            "ec.math/tan" => Ok(Value::float(numeric_as_f64(&args[0]).unwrap_or(f64::NAN).tan())),
            "ec.math/asin" => Ok(Value::float(numeric_as_f64(&args[0]).unwrap_or(f64::NAN).asin())),
            "ec.math/acos" => Ok(Value::float(numeric_as_f64(&args[0]).unwrap_or(f64::NAN).acos())),
            "ec.math/atan" => Ok(Value::float(numeric_as_f64(&args[0]).unwrap_or(f64::NAN).atan())),
            "ec.math/atan2" => Ok(Value::float(
                numeric_as_f64(&args[0]).unwrap_or(f64::NAN)
                    .atan2(numeric_as_f64(&args[1]).unwrap_or(f64::NAN)),
            )),
            "ec.math/sinh" => Ok(Value::float(numeric_as_f64(&args[0]).unwrap_or(f64::NAN).sinh())),
            "ec.math/cosh" => Ok(Value::float(numeric_as_f64(&args[0]).unwrap_or(f64::NAN).cosh())),
            "ec.math/tanh" => Ok(Value::float(numeric_as_f64(&args[0]).unwrap_or(f64::NAN).tanh())),
            "ec.math/exp" => Ok(Value::float(numeric_as_f64(&args[0]).unwrap_or(f64::NAN).exp())),
            "ec.math/expm1" => Ok(Value::float(numeric_as_f64(&args[0]).unwrap_or(f64::NAN).exp_m1())),
            "ec.math/log" => Ok(Value::float(numeric_as_f64(&args[0]).unwrap_or(f64::NAN).ln())),
            "ec.math/log2" => Ok(Value::float(numeric_as_f64(&args[0]).unwrap_or(f64::NAN).log2())),
            "ec.math/log10" => Ok(Value::float(numeric_as_f64(&args[0]).unwrap_or(f64::NAN).log10())),
            "ec.math/clamp" => {
                if args.len() < 3 { return Err("ec.math/clamp requires 3 args (x lo hi)".into()); }
                let x = numeric_as_f64(&args[0]).unwrap_or(f64::NAN);
                let lo = numeric_as_f64(&args[1]).unwrap_or(f64::NAN);
                let hi = numeric_as_f64(&args[2]).unwrap_or(f64::NAN);
                Ok(Value::float(x.max(lo).min(hi)))
            }
            "ec.math/lerp" => {
                if args.len() < 3 { return Err("ec.math/lerp requires 3 args (a b t)".into()); }
                let a = numeric_as_f64(&args[0]).unwrap_or(f64::NAN);
                let b = numeric_as_f64(&args[1]).unwrap_or(f64::NAN);
                let t = numeric_as_f64(&args[2]).unwrap_or(f64::NAN);
                Ok(Value::float(a + (b - a) * t))
            }
            "ec.math/smoothstep" => {
                if args.len() < 3 { return Err("ec.math/smoothstep requires 3 args (edge0 edge1 x)".into()); }
                let e0 = numeric_as_f64(&args[0]).unwrap_or(f64::NAN);
                let e1 = numeric_as_f64(&args[1]).unwrap_or(f64::NAN);
                let x = numeric_as_f64(&args[2]).unwrap_or(f64::NAN);
                let denom = e1 - e0;
                let t = if denom == 0.0 { 0.0 } else { ((x - e0) / denom).max(0.0).min(1.0) };
                Ok(Value::float(t * t * (3.0 - 2.0 * t)))
            }
            "ec.math/log1p" => Ok(Value::float(numeric_as_f64(&args[0]).unwrap_or(f64::NAN).ln_1p())),
            "ec.math/pow" => Ok(Value::float(
                numeric_as_f64(&args[0]).unwrap_or(f64::NAN)
                    .powf(numeric_as_f64(&args[1]).unwrap_or(f64::NAN)),
            )),
            "ec.math/sqrt" => Ok(Value::float(numeric_as_f64(&args[0]).unwrap_or(f64::NAN).sqrt())),
            "ec.math/cbrt" => Ok(Value::float(numeric_as_f64(&args[0]).unwrap_or(f64::NAN).cbrt())),
            "ec.math/hypot" => Ok(Value::float(
                numeric_as_f64(&args[0]).unwrap_or(f64::NAN)
                    .hypot(numeric_as_f64(&args[1]).unwrap_or(f64::NAN)),
            )),
            "ec.math/ceil" => Ok(Value::float(numeric_as_f64(&args[0]).unwrap_or(f64::NAN).ceil())),
            "ec.math/floor" => Ok(Value::float(numeric_as_f64(&args[0]).unwrap_or(f64::NAN).floor())),
            "ec.math/rint" => Ok(Value::float(numeric_as_f64(&args[0]).unwrap_or(f64::NAN).round_ties_even())),
            "ec.math/ieee-remainder" => {
                let x = numeric_as_f64(&args[0]).unwrap_or(f64::NAN);
                let y = numeric_as_f64(&args[1]).unwrap_or(f64::NAN);
                Ok(Value::float(crate::numeric::ieee_remainder(x, y)))
            }
            "bigdec" => {
                let Some(v) = args.first() else {
                    return Err("bigdec expects 1 argument".into());
                };
                if let Some(s) = v.as_str_owned() {
                    Decimal::parse(&s)
                        .map(Value::decimal)
                        .map_err(|_| format!("bigdec: invalid decimal string {:?}", s))
                } else if v.as_int().is_some()
                    || v.as_float().is_some()
                    || matches!(
                        v.as_heap().map(|h| &h.payload),
                        Some(HeapPayload::BigInt(_) | HeapPayload::Decimal(_))
                    )
                {
                    Ok(Value::decimal(val_to_decimal(v)))
                } else {
                    Err(format!("bigdec: cannot coerce {}", v))
                }
            }
            "bigint" => {
                let Some(v) = args.first() else {
                    return Err("bigint expects 1 argument".into());
                };
                if let Some(n) = v.as_int() {
                    Ok(Value::bigint(BigInt::from_i64(n)))
                } else if let Some(b) = v.as_bigint() {
                    Ok(Value::bigint(b))
                } else if let Some(s) = v.as_str_owned() {
                    BigInt::parse_decimal(&s)
                        .map(Value::bigint)
                        .map_err(|_| format!("bigint: invalid integer string {:?}", s))
                } else if let Some(f) = v.as_float() {
                    Ok(Value::bigint(BigInt::from_i64(f as i64)))
                } else {
                    Err(format!("bigint: cannot coerce {}", v))
                }
            }
            "dev.source/analyze-source" => {
                let filename = args.get(0).map(crate::host_ec::value_to_string_loose).unwrap_or_else(|| "source.bl".to_string());
                let src_str = args.get(1).map(crate::host_ec::value_to_string_loose).unwrap_or_default();
                let mut ra = crate::reader::ReaderArena::new();
                match crate::reader::Reader::read_all(src_str.as_bytes(), &mut ra) {
                    Ok(forms) => {
                        let mut ns_name = String::from("user");
                        let mut defs: Vec<Value> = Vec::new();
                        let mut calls: Vec<Value> = Vec::new();
                        let mut outline: Vec<Value> = Vec::new();
                        fn list_items(v: &Value) -> Option<Vec<Value>> {
                            let mut cur = v.clone();
                            let mut out = Vec::new();
                            while let Some(h) = cur.as_heap() {
                                if let crate::value::HeapPayload::Cons(hd, tl) = &h.payload {
                                    out.push(hd.clone());
                                    cur = tl.clone();
                                } else {
                                    return None;
                                }
                            }
                            if out.is_empty() { None } else { Some(out) }
                        }
                        fn walk_calls(v: &Value, out: &mut Vec<Value>) {
                            if let Some(xs) = list_items(v) {
                                if let Some(head) = xs.first() {
                                    if let Some(sym) = head.as_symbol() {
                                        let name = crate::value::atom_name(sym);
                                        if !matches!(name.as_str(), "ns" | "defn" | "defn-" | "def" | "defmacro" | "let" | "fn" | "if" | "do" | "cond" | "when") {
                                            out.push(Value::string(&name));
                                        }
                                    }
                                }
                                for x in &xs { walk_calls(x, out); }
                            } else if let Some(h) = v.as_heap() {
                                if let crate::value::HeapPayload::Vec(xs) = &h.payload {
                                    for x in xs { walk_calls(x, out); }
                                }
                            }
                        }
                        for fid in &forms {
                            let val = EvalRuntime::form_to_value(src_str.as_bytes(), &ra, *fid);
                            if let Some(xs) = list_items(&val) {
                                if let Some(head) = xs.first().and_then(|v| v.as_symbol()).map(crate::value::atom_name) {
                                    if head == "ns" && xs.len() >= 2 {
                                        ns_name = crate::host_ec::value_to_string_loose(&xs[1]);
                                    } else if matches!(head.as_str(), "defn" | "defn-" | "def" | "defmacro") && xs.len() >= 2 {
                                        let def_name = crate::host_ec::value_to_string_loose(&xs[1]);
                                        let mut item = Value::empty_map();
                                        item = item.map_assoc(Value::keyword("kind"), Value::keyword(&head));
                                        item = item.map_assoc(Value::keyword("name"), Value::string(&def_name));
                                        item = item.map_assoc(Value::keyword("ns"), Value::string(&ns_name));
                                        defs.push(item.clone());
                                        outline.push(item);
                                    }
                                }
                            }
                            walk_calls(&val, &mut calls);
                        }
                        let mut res = Value::empty_map();
                        res = res.map_assoc(Value::keyword("ok"), Value::bool(true));
                        res = res.map_assoc(Value::keyword("file"), Value::string(&filename));
                        res = res.map_assoc(Value::keyword("ns"), Value::string(&ns_name));
                        res = res.map_assoc(Value::keyword("forms"), Value::int(forms.len() as i64));
                        res = res.map_assoc(Value::keyword("defs"), Value::vec(defs));
                        res = res.map_assoc(Value::keyword("outline"), Value::vec(outline));
                        res = res.map_assoc(Value::keyword("calls"), Value::vec(calls));
                        res = res.map_assoc(Value::keyword("diagnostics"), Value::vec(vec![]));
                        Ok(res)
                    }
                    Err(e) => {
                        let mut diag = Value::empty_map();
                        diag = diag.map_assoc(Value::keyword("severity"), Value::keyword("error"));
                        diag = diag.map_assoc(Value::keyword("message"), Value::string(&e.msg));
                        let mut res = Value::empty_map();
                        res = res.map_assoc(Value::keyword("ok"), Value::bool(false));
                        res = res.map_assoc(Value::keyword("file"), Value::string(&filename));
                        res = res.map_assoc(Value::keyword("defs"), Value::vec(vec![]));
                        res = res.map_assoc(Value::keyword("outline"), Value::vec(vec![]));
                        res = res.map_assoc(Value::keyword("calls"), Value::vec(vec![]));
                        res = res.map_assoc(Value::keyword("diagnostics"), Value::vec(vec![diag]));
                        Ok(res)
                    }
                }
            }
            "BeamLisp.Ns.Rt/lazy-cat" => {
                let mut out = Vec::new();
                if args.len() == 1 {
                    if !args[0].is_nil() {
                        for inner in self.seq_to_vec_forced(&args[0])? {
                            if !inner.is_nil() {
                                out.extend(self.seq_to_vec_forced(&inner)?);
                            }
                        }
                    }
                } else {
                    for a in args {
                        if !a.is_nil() {
                            out.extend(self.seq_to_vec_forced(a)?);
                        }
                    }
                }
                Ok(Value::list_from_slice(&out))
            }
            "ec.str/int-to-str" => {
                let n = args[0].as_int().unwrap_or(0);
                let base = args.get(1).and_then(|v| v.as_int()).unwrap_or(10) as u32;
                let neg = n < 0;
                let mut u = n.unsigned_abs();
                let mut buf = Vec::new();
                if u == 0 {
                    buf.push(b'0');
                } else {
                    const DIGS: &[u8] = b"0123456789ABCDEF";
                    let b = base.clamp(2, 16) as u64;
                    while u > 0 {
                        buf.push(DIGS[(u % b) as usize]);
                        u /= b;
                    }
                    if neg { buf.push(b'-'); }
                    buf.reverse();
                }
                Ok(Value::string(&String::from_utf8_lossy(&buf)))
            }
            "math/pi" => Ok(Value::float(std::f64::consts::PI)),
            "math/cos" => {
                let x = args[0].as_float().or_else(|| args[0].as_int().map(|i| i as f64)).unwrap_or(0.0);
                Ok(Value::float(x.cos()))
            }
            "math/sin" => {
                let x = args[0].as_float().or_else(|| args[0].as_int().map(|i| i as f64)).unwrap_or(0.0);
                Ok(Value::float(x.sin()))
            }
            "math/sqrt" => {
                let x = args[0].as_float().or_else(|| args[0].as_int().map(|i| i as f64)).unwrap_or(0.0);
                Ok(Value::float(x.sqrt()))
            }
            "math/log" => {
                let x = args[0].as_float().or_else(|| args[0].as_int().map(|i| i as f64)).unwrap_or(1.0);
                Ok(Value::float(x.ln()))
            }
            "math/log10" => {
                let x = args[0].as_float().or_else(|| args[0].as_int().map(|i| i as f64)).unwrap_or(1.0);
                Ok(Value::float(x.log10()))
            }
            "math/exp" => {
                let x = args[0].as_float().or_else(|| args[0].as_int().map(|i| i as f64)).unwrap_or(0.0);
                Ok(Value::float(x.exp()))
            }
            "math/atan2" => {
                let y = args[0].as_float().or_else(|| args[0].as_int().map(|i| i as f64)).unwrap_or(0.0);
                let x = args[1].as_float().or_else(|| args[1].as_int().map(|i| i as f64)).unwrap_or(1.0);
                Ok(Value::float(y.atan2(x)))
            }
            "ec.str/to-symbol" => {
                let s = crate::host_ec::value_to_string_loose(&args[0]);
                Ok(Value::symbol(&s))
            }
            "ec.str/to-keyword" => {
                let s = crate::host_ec::value_to_string_loose(&args[0]);
                let clean = s.strip_prefix(':').unwrap_or(&s);
                Ok(Value::keyword(clean))
            }
            "cpp/jank.runtime.keyword" => {
                if args.len() >= 2 && !args[0].is_nil() {
                    let ns = crate::host_ec::value_to_string_loose(&args[0]);
                    let nm = crate::host_ec::value_to_string_loose(&args[1]);
                    Ok(Value::keyword(&format!("{}/{}", ns, nm)))
                } else {
                    let v = args.last().cloned().unwrap_or_else(Value::nil);
                    if v.as_atom().is_some() {
                        Ok(v)
                    } else {
                        let nm = crate::host_ec::value_to_string_loose(&v);
                        Ok(Value::keyword(nm.strip_prefix(':').unwrap_or(&nm)))
                    }
                }
            }
            "BeamLisp.Multi/type_of" => {
                Ok(Value::keyword(&Self::value_type_tag(&args[0])))
            }
            "BeamLisp.Deferred/delay" => {
                // A delay is a memo cell, not its thunk: `@d` must run the body
                // once and return its value. Same shape as `ec.core/make-delay`.
                let thunk = args.first().cloned().ok_or("delay expects a thunk")?;
                let state = Value::empty_map()
                    .map_assoc(Value::keyword("status"), Value::keyword("pending"))
                    .map_assoc(Value::keyword("thunk"), thunk);
                let meta = Value::empty_map().map_assoc(Value::keyword("__ec_delay"), Value::bool(true));
                Ok(Value::atom_cell_in_realm(state, self.realm_id).with_raw_meta(meta))
            }
            "pr-str" => {
                let parts: Vec<String> = args.iter().map(pr_str_val).collect();
                Ok(Value::string(&parts.join(" ")))
            }
            "print" => {
                let s: String = args.iter().map(|v| format!("{}", v)).collect::<Vec<_>>().join(" ");
                self.emit_out(&s, false);
                Ok(Value::nil())
            }
            "elem" => {
                let idx = args[1].as_int().unwrap_or(0) as usize;
                if let Some(h) = args[0].as_heap() {
                    match &h.payload {
                        HeapPayload::Tuple(xs) => return Ok(xs.get(idx).cloned().unwrap_or_else(Value::nil)),
                        HeapPayload::Vec(xs) => return Ok(xs.get(idx).cloned().unwrap_or_else(Value::nil)),
                        _ => {}
                    }
                }
                Ok(Value::nil())
            }
            "dissoc" | "ec.map/dissoc" | "BeamLisp.Ns.Rt/key_del" => {
                if args.is_empty() || args[0].is_nil() {
                    return Ok(Value::nil());
                }
                let mut out = args[0].clone();
                for dk in &args[1..] {
                    out = self.map_dissoc_rt(out, dk)?;
                }
                Ok(out)
            }
            "set?" => Ok(Value::bool(args[0].is_set_like())),
            "pid?" => Ok(Value::bool(args[0].as_pid().is_some())),
            "math/pow" => {
                let a = args[0].as_float().or_else(|| args[0].as_int().map(|i| i as f64)).unwrap_or(0.0);
                let b = args[1].as_float().or_else(|| args[1].as_int().map(|i| i as f64)).unwrap_or(0.0);
                Ok(Value::float(a.powf(b)))
            }
            "floor" | "math/floor" => {
                let a = args[0].as_float().or_else(|| args[0].as_int().map(|i| i as f64)).unwrap_or(0.0);
                Ok(Value::float(a.floor()))
            }
            "ceil" | "math/ceil" => {
                let a = args[0].as_float().or_else(|| args[0].as_int().map(|i| i as f64)).unwrap_or(0.0);
                Ok(Value::float(a.ceil()))
            }
            "format" => {
                let fmt = crate::host_ec::value_to_string_loose(&args[0]);
                Ok(Value::string(&simple_format(&fmt, &args[1..])))
            }
            "ec.core.numbers/bit-and" => Ok(i128_to_val(val_to_i128(&args[0]) & val_to_i128(&args[1]))),
            "ec.core.numbers/bit-or" => Ok(i128_to_val(val_to_i128(&args[0]) | val_to_i128(&args[1]))),
            "ec.core.numbers/shift-left" => {
                let a = val_to_i128(&args[0]);
                let sh = val_to_i128(&args[1]);
                Ok(i128_to_val(if sh >= 0 { a.wrapping_shl(sh as u32) } else { a >> ((-sh) as u32) }))
            }
            "ec.core.numbers/shift-right" => {
                if let (Some(sh), None) = (args[1].as_int(), args[0].as_int()) {
                    if sh >= 0 {
                        if let Some(n) = args[0].as_bigint() {
                            return Ok(Value::bigint(n.shr(sh as usize)));
                        }
                    }
                }
                let a = val_to_i128(&args[0]);
                let sh = val_to_i128(&args[1]);
                Ok(i128_to_val(if sh >= 0 { a >> (sh as u32) } else { a.wrapping_shl((-sh) as u32) }))
            }
            "ec.core.functions/apply" => {
                if args.len() == 2 {
                    let call_args = self.seq_to_vec_forced(&args[1])?;
                    self.apply_value(&args[0], &call_args)
                } else if args.len() == 3 {
                    let m = crate::host_ec::value_to_string_loose(&args[0]);
                    let f = crate::host_ec::value_to_string_loose(&args[1]);
                    let call_args = self.seq_to_vec_forced(&args[2])?;
                    let qname = format!("{}/{}", m, f);
                    if let Some(resolved) = self.resolve_symbol(intern_atom(&qname)) {
                        self.apply_value(&resolved, &call_args)
                    } else if let Some(stripped) = m.strip_prefix("Elixir.") {
                        let sq = format!("{}/{}", stripped, f);
                        if let Some(resolved) = self.resolve_symbol(intern_atom(&sq)) {
                            self.apply_value(&resolved, &call_args)
                        } else {
                            self.apply_value(&Value::symbol(&sq), &call_args)
                        }
                    } else {
                        self.apply_value(&Value::symbol(&qname), &call_args)
                    }
                } else {
                    Err("ec.core.functions/apply expects 2 or 3 args".into())
                }
            }
            _ => {
                if let Some(val) = crate::host_ec::dispatch_ec_native(name, args, self)? {
                    return Ok(val);
                }
                #[cfg(not(target_arch = "wasm32"))]
                if let Some(val) = crate::fd_ec::dispatch(self, name, args)? {
                    return Ok(val);
                }
                #[cfg(not(target_arch = "wasm32"))]
                if let Some(val) = crate::treesitter_ec::dispatch(name, args)? {
                    return Ok(val);
                }
                if let Some(val) = crate::web_ec::dispatch_ec_web(self, name, args)? {
                    return Ok(val);
                }
                Err(format!("unknown builtin/symbol: {}", name))
            }
        }
    }

    fn needs_rich_map_destructure(pat: &Value, val: &Value) -> bool {
        if !val.is_nil() && !val.is_map_like() {
            return true;
        }
        for (k, v) in pat.map_entries() {
            if let Some(ka) = k.as_atom() {
                let kn = atom_name(ka);
                if kn.ends_with('!')
                    || kn.contains('/')
                    || matches!(kn.as_str(), "missing" | "select" | "excess" | "all" | "or")
                {
                    return true;
                }
                if matches!(kn.as_str(), "keys" | "strs" | "syms") {
                    if let Some(ks) = as_vec_items(&v) {
                        for item in ks {
                            if let Some(sid) = item.as_symbol() {
                                let sn = atom_name(sid);
                                if sn == "&" || sn.contains('/') {
                                    return true;
                                }
                            } else {
                                return true;
                            }
                        }
                    }
                }
            } else {
                // Nested map/vector pattern or quoted key like `{a 'a}`
                if k.is_map_like() || as_vec_items(&k).is_some() || as_list_items(&v).is_some() {
                    return true;
                }
            }
        }
        false
    }

    fn eval_pattern_or_defaults(&mut self, pat: &Value, env: &EnvFrame) -> Result<Value, String> {
        if !pat.is_map_like() {
            return Ok(pat.clone());
        }
        let mut out = Value::empty_map();
        for (k, v) in pat.map_entries() {
            if let Some(ka) = k.as_atom() {
                let kn = atom_name(ka);
                if kn == "or" && v.is_map_like() {
                    let mut eval_or = Value::empty_map();
                    for (ok, ov) in v.map_entries() {
                        // Unwrap `(quote sym)` keys in `:or {'d 42}`
                        let clean_k = if let Some(items) = as_list_items(&ok) {
                            if items.len() == 2 && items[0].as_symbol().map(|s| atom_name(s) == "quote").unwrap_or(false) {
                                items[1].clone()
                            } else {
                                ok
                            }
                        } else {
                            ok
                        };
                        let ev = self.eval_val(&ov, env)?;
                        eval_or = eval_or.map_assoc(clean_k, ev);
                    }
                    out = out.map_assoc(k, eval_or);
                    continue;
                }
                if kn == "req!" && v.is_map_like() {
                    let mut eval_req = Value::empty_map();
                    for (rk, rv) in v.map_entries() {
                        let new_rk = self.eval_pattern_or_defaults(&rk, env)?;
                        eval_req = eval_req.map_assoc(new_rk, rv);
                    }
                    out = out.map_assoc(k, eval_req);
                    continue;
                }
            } else if k.is_map_like() {
                let new_k = self.eval_pattern_or_defaults(&k, env)?;
                out = out.map_assoc(new_k, v);
                continue;
            }
            out = out.map_assoc(k, v);
        }
        Ok(out)
    }

    fn bind_pattern_val(&mut self, pat: &Value, val: Value, env: &mut EnvFrame) -> Result<(), String> {
        // `_` is an ordinary symbol in let/loop/fn bindings (as in Clojure):
        // `(loop [_ 0] (when (< _ n) (recur (inc _))))` must see the bound value.
        // Wildcard semantics belong only to `match` (see `try_match_pattern`).
        if let Some(sym) = pat.as_symbol() {
            env.insert(sym, val);
            return Ok(());
        }
        if let Some(pvec) = as_vec_items(pat) {
            let items = self.seq_to_vec_forced(&val)?;
            let mut i = 0;
            while i < pvec.len() {
                if let Some(s) = pvec[i].as_symbol() {
                    let sn = atom_name(s);
                    if sn == "&" && i + 1 < pvec.len() {
                        let rest = if i < items.len() {
                            Value::list_from_slice(&items[i..])
                        } else {
                            Value::nil()
                        };
                        self.bind_pattern_val(&pvec[i + 1], rest, env)?;
                        i += 2;
                        continue;
                    }
                }
                if pvec[i].as_atom().map(|a| atom_name(a) == "as").unwrap_or(false) && i + 1 < pvec.len() {
                    self.bind_pattern_val(&pvec[i + 1], val.clone(), env)?;
                    break;
                }
                let elem = items.get(i).cloned().unwrap_or_else(Value::nil);
                self.bind_pattern_val(&pvec[i], elem, env)?;
                i += 1;
            }
            return Ok(());
        }
        if pat.is_map_like() {
            if Self::needs_rich_map_destructure(pat, &val) {
                if let Some(bind_fn) = self.resolve_symbol(intern_atom("ec.core.destructure/bind-map")) {
                    let pat_eval = self.eval_pattern_or_defaults(pat, env)?;
                    let res = self.apply_value(&bind_fn, &[pat_eval, val.clone()])?;
                    if res.is_map_like() {
                        let bindings = res.map_get(&Value::keyword("bindings"));
                        if let Some(pairs) = as_vec_items(&bindings) {
                            for pair in pairs {
                                if let Some(kv) = as_vec_items(&pair) {
                                    if kv.len() == 2 {
                                        self.bind_pattern_val(&kv[0], kv[1].clone(), env)?;
                                    }
                                }
                            }
                        }
                        let unbound = res.map_get(&Value::keyword("unbound"));
                        if unbound.is_set_like() {
                            let uelems = unbound.set_elems();
                            if !uelems.is_empty() {
                                let existing = env
                                    .get(intern_atom("__ec_unbound_syms__"))
                                    .cloned()
                                    .unwrap_or_else(|| Value::set(vec![]));
                                let mut merged = existing;
                                for u in uelems {
                                    merged = merged.set_conj(u);
                                }
                                env.insert(intern_atom("__ec_unbound_syms__"), merged);
                            }
                        }
                        return Ok(());
                    }
                }
            }
            let pairs = pat.map_entries();
            let defaults = pat.map_get(&Value::keyword("or"));
                for (k, v) in pairs {
                    if let Some(ka) = k.as_atom() {
                        let kn = atom_name(ka);
                        if kn == "keys" || kn == "strs" || kn == "syms" {
                            if let Some(ks) = as_vec_items(&v) {
                                for ks_sym in ks {
                                    if let Some(sid) = ks_sym.as_symbol() {
                                        let sname = atom_name(sid);
                                        let lookup_key = if kn == "keys" {
                                            Value::keyword(&sname)
                                        } else if kn == "strs" {
                                            Value::string(&sname)
                                        } else {
                                            Value::sym_id(sid)
                                        };
                                        let mut found = val.map_get(&lookup_key);
                                        if found.is_nil() {
                                            found = defaults.map_get(&ks_sym);
                                        }
                                        env.insert(sid, found);
                                    }
                                }
                            }
                            continue;
                        }
                        if kn == "as" {
                            self.bind_pattern_val(&v, val.clone(), env)?;
                            continue;
                        }
                        if kn == "or" {
                            continue;
                        }
                    }
                    // Direct `{local-sym :key}` binding
                    let mut found = val.map_get(&v);
                    if found.is_nil() {
                        found = defaults.map_get(&k);
                    }
                    self.bind_pattern_val(&k, found, env)?;
                }
        }
        Ok(())
    }

    fn cached_bc_fn_for_arity(&mut self, f: &Value, arity: usize) -> Option<Arc<crate::ec_vm::BytecodeFn>> {
        match f.as_heap().map(|h| &h.payload) {
            Some(HeapPayload::Closure { func_id, .. }) => {
                let fid = *func_id as usize;
                self.get_bc_fn_cached(fid)
                    .or_else(|| self.maybe_promote_bc_fn(fid))
                    .filter(|bc| bc.accepts_arity(arity))
            }
            _ => None,
        }
    }

    fn is_default_asc_cmp(&mut self, f: &Value) -> bool {
        if let Some(sym) = f.as_symbol() {
            let name = atom_name(sym);
            let short = name
                .strip_prefix("core/")
                .or_else(|| name.strip_prefix("ec.core/"))
                .or_else(|| name.strip_prefix("bl.core/"))
                .or_else(|| name.strip_prefix("clojure.core/"))
                .unwrap_or(&name);
            return matches!(short, "compare" | "native-compare" | "<");
        }
        if let Some(HeapPayload::Closure { func_id, .. }) = f.as_heap().map(|h| &h.payload) {
            let uf = self.get_user_fn_cached(*func_id as usize);
            if matches!(uf.def_ns.as_str(), "ec.core" | "core" | "bl.core" | "clojure.core") {
                if let Some(nm) = uf.name {
                    return matches!(atom_name(nm).as_str(), "compare" | "<");
                }
            }
        }
        false
    }

    fn is_default_desc_cmp(&mut self, f: &Value) -> bool {
        if let Some(sym) = f.as_symbol() {
            let name = atom_name(sym);
            let short = name
                .strip_prefix("core/")
                .or_else(|| name.strip_prefix("ec.core/"))
                .or_else(|| name.strip_prefix("bl.core/"))
                .or_else(|| name.strip_prefix("clojure.core/"))
                .unwrap_or(&name);
            return short == ">";
        }
        if let Some(HeapPayload::Closure { func_id, .. }) = f.as_heap().map(|h| &h.payload) {
            let uf = self.get_user_fn_cached(*func_id as usize);
            if matches!(uf.def_ns.as_str(), "ec.core" | "core" | "bl.core" | "clojure.core") {
                if let Some(nm) = uf.name {
                    return atom_name(nm) == ">";
                }
            }
        }
        false
    }

    fn is_identity_fn(&mut self, f: &Value) -> bool {
        if let Some(sym) = f.as_symbol() {
            let name = atom_name(sym);
            let short = name
                .strip_prefix("core/")
                .or_else(|| name.strip_prefix("ec.core/"))
                .or_else(|| name.strip_prefix("bl.core/"))
                .or_else(|| name.strip_prefix("clojure.core/"))
                .unwrap_or(&name);
            return short == "identity";
        }
        if let Some(HeapPayload::Closure { func_id, .. }) = f.as_heap().map(|h| &h.payload) {
            let uf = self.get_user_fn_cached(*func_id as usize);
            if matches!(uf.def_ns.as_str(), "ec.core" | "core" | "bl.core") {
                if let Some(nm) = uf.name {
                    return atom_name(nm) == "identity";
                }
            }
        }
        false
    }

    fn call_cmp_lt(
        &mut self,
        comp_fn: &Value,
        cached_bc: &mut Option<Arc<crate::ec_vm::BytecodeFn>>,
        a: &Value,
        b: &Value,
    ) -> Result<bool, String> {
        let r = if let Some(ref bc) = cached_bc {
            crate::ec_vm::exec_bc_fn_2_owned(self, bc, a.clone(), b.clone())?
        } else {
            let v = self.apply_value(comp_fn, &[a.clone(), b.clone()])?;
            if cached_bc.is_none() {
                *cached_bc = self.cached_bc_fn_for_arity(comp_fn, 2);
            }
            v
        };
        Ok(cmp_result_is_lt(&r))
    }

    /// Stable bottom-up merge sort using a Clojure/Enchant comparator (`comp_fn`).
    /// Takes the right element only when `comp_fn(right, left)` indicates `<`,
    /// preserving input order for equal elements and never panicking on
    /// non-transitive user comparators.
    fn stable_merge_sort_by_cmp<T: Clone, F: Fn(&T) -> &Value>(
        &mut self,
        items: &mut [T],
        comp_fn: &Value,
        key_of: F,
    ) -> Result<(), String> {
        let n = items.len();
        if n <= 1 {
            return Ok(());
        }
        let mut cached_bc = self.cached_bc_fn_for_arity(comp_fn, 2);
        let mut scratch: Vec<T> = Vec::with_capacity(n);
        let mut width = 1usize;
        while width < n {
            scratch.clear();
            let mut lo = 0usize;
            while lo < n {
                let mid = (lo + width).min(n);
                let hi = (lo + 2 * width).min(n);
                let mut i = lo;
                let mut j = mid;
                while i < mid && j < hi {
                    if self.call_cmp_lt(comp_fn, &mut cached_bc, key_of(&items[j]), key_of(&items[i]))? {
                        scratch.push(items[j].clone());
                        j += 1;
                    } else {
                        scratch.push(items[i].clone());
                        i += 1;
                    }
                }
                while i < mid {
                    scratch.push(items[i].clone());
                    i += 1;
                }
                while j < hi {
                    scratch.push(items[j].clone());
                    j += 1;
                }
                lo = hi;
            }
            items.clone_from_slice(&scratch);
            width *= 2;
        }
        Ok(())
    }
}

#[inline]
fn cmp_clojure_vals(a: &Value, b: &Value) -> std::cmp::Ordering {
    crate::value::cmp_clojure(a, b)
}

#[inline]
fn cmp_result_is_lt(v: &Value) -> bool {
    if let Some(b) = v.as_bool() {
        b
    } else if let Some(n) = v.as_int() {
        n < 0
    } else if let Some(f) = v.as_float() {
        f < 0.0
    } else if matches!(
        v.as_heap().map(|h| &h.payload),
        Some(HeapPayload::BigInt(_) | HeapPayload::Decimal(_))
    ) {
        cmp_vals(v, &Value::int(0)) == std::cmp::Ordering::Less
    } else {
        v.is_truthy()
    }
}

fn val_to_decimal(v: &Value) -> Decimal {
    if let Some(h) = v.as_heap() {
        if let HeapPayload::Decimal(d) = &h.payload {
            return d.clone();
        }
    }
    if let Some(b) = v.as_bigint() {
        return Decimal::new(b, 0);
    }
    Decimal::new(BigInt::zero(), 0)
}

fn cmp_vals(a: &Value, b: &Value) -> std::cmp::Ordering {
    crate::value::compare_terms(a, b)
}

fn is_list_head(val: &Value, expected: &str) -> bool {
    if let Some(HeapPayload::Cons(hd, _)) = val.payload_ref() {
        if let Some(sym) = hd.as_symbol() {
            return atom_name(sym) == expected;
        }
    }
    false
}

fn list_to_vec(val: &Value) -> Vec<Value> {
    let mut out = Vec::new();
    let mut cur = val.clone();
    loop {
        if cur.is_empty_list() || cur.is_nil() {
            break;
        }
        if let Some(HeapPayload::Cons(hd, tl)) = cur.payload_ref() {
            out.push(hd.clone());
            cur = tl.clone();
            continue;
        }
        break;
    }
    out
}

fn as_list_items(val: &Value) -> Option<Vec<Value>> {
    if val.is_empty_list() {
        return Some(Vec::new());
    }
    if matches!(val.payload_ref(), Some(HeapPayload::Cons(_, _))) {
        Some(list_to_vec(val))
    } else {
        None
    }
}

pub fn as_vec_items(val: &Value) -> Option<Vec<Value>> {
    if let Some(HeapPayload::Vec(xs)) = val.payload_ref() {
        return Some(xs.clone());
    }
    None
}

// ============================================================================
// Selective Receive, Pattern Matching, Anon-Fn Desugaring & Formatting
// ============================================================================

fn is_literal_pattern(pat: &Value) -> bool {
    if pat.as_symbol().is_some() {
        return false;
    }
    if let Some(xs) = as_vec_items(pat) {
        return xs.iter().any(is_literal_pattern);
    }
    if matches!(
        pat.as_heap().map(|h| &h.payload),
        Some(HeapPayload::ChampMap(_) | HeapPayload::ShapeMap { .. })
    ) {
        return false;
    }
    true
}

impl EvalRuntime {
    fn try_match_pattern(&mut self, pat: &Value, val: &Value, env: &mut EnvFrame) -> Result<bool, String> {
        if let Some(sym) = pat.as_symbol() {
            let n = atom_name(sym);
            if n != "_" {
                env.insert(sym, val.clone());
            }
            return Ok(true);
        }
        if let Some(pvec) = as_vec_items(pat) {
            let items = match val.as_heap().map(|h| &h.payload) {
                Some(HeapPayload::Vec(xs)) => xs.clone(),
                Some(HeapPayload::Tuple(xs)) => xs.to_vec(),
                Some(HeapPayload::Cons(_, _)) => self.seq_to_vec_forced(val)?,
                _ if val.is_empty_list() => Vec::new(),
                _ => return Ok(false),
            };
            let has_amp = pvec
                .iter()
                .position(|v| v.as_symbol().map(atom_name).as_deref() == Some("&"));
            if let Some(amp_idx) = has_amp {
                if items.len() < amp_idx {
                    return Ok(false);
                }
                for i in 0..amp_idx {
                    if !self.try_match_pattern(&pvec[i], &items[i], env)? {
                        return Ok(false);
                    }
                }
                if amp_idx + 1 < pvec.len() {
                    let rest = if amp_idx < items.len() {
                        Value::list_from_slice(&items[amp_idx..])
                    } else {
                        Value::nil()
                    };
                    return self.try_match_pattern(&pvec[amp_idx + 1], &rest, env);
                }
                return Ok(true);
            } else {
                if items.len() != pvec.len() {
                    return Ok(false);
                }
                for (p, v) in pvec.iter().zip(items.iter()) {
                    if !self.try_match_pattern(p, v, env)? {
                        return Ok(false);
                    }
                }
                return Ok(true);
            }
        }
        if pat.is_map_like() {
            if !val.is_map_like() && !val.is_nil() {
                return Ok(false);
            }
            self.bind_pattern_val(pat, val.clone(), env)?;
            return Ok(true);
        }
        Ok(pat == val)
    }

    fn eval_receive_tail(&mut self, args: &[Value], env: &EnvFrame, tail: bool) -> Result<EvalFlow, String> {
        struct RecvClause {
            pat: Value,
            guard: Option<Value>,
            body: Value,
        }
        let mut clauses: Vec<RecvClause> = Vec::new();
        let mut after_clause: Option<(Value, Vec<Value>)> = None;

        let mut i = 0;
        while i < args.len() {
            if is_list_head(&args[i], "after") {
                let items = list_to_vec(&args[i]);
                if items.len() >= 3 {
                    after_clause = Some((items[1].clone(), items[2..].to_vec()));
                }
                i += 1;
                continue;
            }
            let pat = args[i].clone();
            i += 1;
            let guard = if i + 1 < args.len()
                && args[i].as_atom().map(atom_name).as_deref() == Some("when")
            {
                let g = args[i + 1].clone();
                i += 2;
                Some(g)
            } else {
                None
            };
            if i >= args.len() {
                return Err("receive clause missing body".into());
            }
            let body = args[i].clone();
            i += 1;
            clauses.push(RecvClause { pat, guard, body });
        }

        let deadline = if let Some((ref t_expr, _)) = after_clause {
            let tv = self.eval_val(t_expr, env)?;
            if tv.as_atom().map(atom_name).as_deref() == Some("infinity") {
                None
            } else {
                let ms = tv.as_int().unwrap_or(0).max(0) as u64;
                Some(Instant::now() + Duration::from_millis(ms))
            }
        } else {
            None
        };

        let mb = crate::host_ec::procs()
            .mailbox(self.self_pid)
            .ok_or("receive: no mailbox for current process")?;

        // Phase 1: Check if ALL receive clauses match constant head AtomId tags (e.g. `[:reply ...]`, `(tuple :DOWN ...)`).
        // If so, probe IndexedMailboxQueue in O(1) instead of scanning or cloning unrelated messages!
        let mut fast_tags: Option<Vec<u32>> = if clauses.is_empty() { None } else { Some(Vec::with_capacity(clauses.len())) };
        for cl in &clauses {
            let tag_opt = if let Some(h) = cl.pat.as_heap() {
                match &h.payload {
                    HeapPayload::Vec(xs) => xs.first().and_then(|v| v.as_atom()).map(|a| a.0),
                    HeapPayload::Tuple(xs) => xs.first().and_then(|v| v.as_atom()).map(|a| a.0),
                    HeapPayload::Cons(hd, tl) => {
                        if hd.as_symbol().map(atom_name).as_deref() == Some("tuple") {
                            if let Some(th) = tl.as_heap() {
                                if let HeapPayload::Cons(first_arg, _) = &th.payload {
                                    first_arg.as_atom().map(|a| a.0)
                                } else { None }
                            } else { None }
                        } else { None }
                    }
                    _ => None,
                }
            } else {
                None
            };
            if let (Some(ref mut tags), Some(tid)) = (&mut fast_tags, tag_opt) {
                tags.push(tid);
            } else {
                fast_tags = None;
                break;
            }
        }

        let mut min_seq_checked: u64 = 1;
        let mut checked_idx: usize = 0;
        loop {
            if mb.kill_flag.load(Ordering::Acquire) {
                return Err("killed".into());
            }
            if let Some(ref tags) = fast_tags {
                let (cands, has_more, next_watermark) = {
                    let mut q = mb.queue.lock().unwrap();
                    q.candidates_for_tags(tags, min_seq_checked, 16)
                };
                for (seq, msg) in &cands {
                    for cl in &clauses {
                        let mut cenv = EnvFrame::child(env, 2);
                        if self.try_match_pattern(&cl.pat, msg, &mut cenv)? {
                            let guard_ok = if let Some(ref g) = cl.guard {
                                self.eval_val(g, &cenv)?.is_truthy()
                            } else {
                                true
                            };
                            if guard_ok {
                                let _ = mb.queue.lock().unwrap().remove_by_seq(*seq);
                                return self.eval_flow_tail(&cl.body, &cenv, tail);
                            }
                        }
                    }
                }
                min_seq_checked = next_watermark;
                if has_more {
                    continue;
                }
                if let Some(dl) = deadline {
                    let now = Instant::now();
                    if now >= dl {
                        let (_, ref abody) = after_clause.unwrap();
                        return self.eval_do_tail(abody, env, tail);
                    }
                    let rem = dl - now;
                    let q = mb.queue.lock().unwrap();
                    if q.next_seq() > min_seq_checked || mb.kill_flag.load(Ordering::Acquire) {
                        continue;
                    }
                    let (_g, _) = mb.cv.wait_timeout(q, rem).unwrap();
                } else {
                    let mut q = mb.queue.lock().unwrap();
                    while q.next_seq() <= min_seq_checked && !mb.kill_flag.load(Ordering::Acquire) {
                        q = mb.cv.wait(q).unwrap();
                    }
                }
            } else {
                // Zero-Vec-clone in-place index scan for wildcard/general patterns!
                let cur_len = mb.queue.lock().unwrap().len();
                let mut idx = checked_idx;
                while idx < cur_len {
                    let item = mb.queue.lock().unwrap().get_at(idx);
                    let Some((seq, msg)) = item else { break; };
                    for cl in &clauses {
                        let mut cenv = EnvFrame::child(env, 2);
                        if self.try_match_pattern(&cl.pat, &msg, &mut cenv)? {
                            let guard_ok = if let Some(ref g) = cl.guard {
                                self.eval_val(g, &cenv)?.is_truthy()
                            } else {
                                true
                            };
                            if guard_ok {
                                let _ = mb.queue.lock().unwrap().remove_by_seq(seq);
                                return self.eval_flow_tail(&cl.body, &cenv, tail);
                            }
                        }
                    }
                    idx += 1;
                }
                checked_idx = cur_len;

                if let Some(dl) = deadline {
                    let now = Instant::now();
                    if now >= dl {
                        let (_, ref abody) = after_clause.unwrap();
                        return self.eval_do_tail(abody, env, tail);
                    }
                    let rem = dl - now;
                    let q = mb.queue.lock().unwrap();
                    if q.len() > checked_idx || mb.kill_flag.load(Ordering::Acquire) {
                        continue;
                    }
                    let (_g, _) = mb.cv.wait_timeout(q, rem).unwrap();
                } else {
                    let mut q = mb.queue.lock().unwrap();
                    while q.len() <= checked_idx && !mb.kill_flag.load(Ordering::Acquire) {
                        q = mb.cv.wait(q).unwrap();
                    }
                }
            }
        }
    }
}

/// Expand reader parameters once for both interpreted and bytecode closures.
pub(crate) fn reader_fn_forms(args: &[Value], limit: usize) -> Option<[Value; 2]> {
    let body_list = Value::list_from_slice(args);
    let mut max_arg = 0usize;
    let mut has_rest = false;
    collect_anon_params(&body_list, &mut max_arg, &mut has_rest);
    if max_arg > limit {
        return None;
    }
    let mut params = Vec::new();
    for i in 1..=max_arg {
        params.push(Value::symbol(&format!("__p{}", i)));
    }
    if has_rest {
        params.push(Value::symbol("&"));
        params.push(Value::symbol("__prest"));
    }
    let rewritten = rewrite_anon_body(&body_list);
    Some([Value::vec(params), rewritten])
}

fn collect_anon_params(v: &Value, max_arg: &mut usize, has_rest: &mut bool) {
    if let Some(sym) = v.as_symbol() {
        let nm = atom_name(sym);
        if nm == "%" || nm == "%1" {
            *max_arg = (*max_arg).max(1);
        } else if nm == "%&" {
            *has_rest = true;
        } else if let Some(rest) = nm.strip_prefix('%') {
            if let Ok(n) = rest.parse::<usize>() {
                *max_arg = (*max_arg).max(n);
            }
        }
        return;
    }
    if let Some(items) = as_list_items(v) {
        if items.first().and_then(|x| x.as_symbol()).map(atom_name).as_deref() == Some("__anon_fn__") {
            return;
        }
        for it in &items {
            collect_anon_params(it, max_arg, has_rest);
        }
    } else if let Some(xs) = as_vec_items(v) {
        for x in &xs {
            collect_anon_params(x, max_arg, has_rest);
        }
    } else if matches!(v.as_heap().map(|h| &h.payload), Some(HeapPayload::ChampMap(_) | HeapPayload::ShapeMap { .. })) {
        for (k, val) in v.map_entries() {
            collect_anon_params(&k, max_arg, has_rest);
            collect_anon_params(&val, max_arg, has_rest);
        }
    } else if let Some(h) = v.as_heap() {
        if matches!(h.payload, HeapPayload::Set(_)) {
            for x in &v.set_elems() {
                collect_anon_params(x, max_arg, has_rest);
            }
        }
    }
}

fn rewrite_anon_body(v: &Value) -> Value {
    if let Some(sym) = v.as_symbol() {
        let nm = atom_name(sym);
        if nm == "%" || nm == "%1" {
            return Value::symbol("__p1");
        } else if nm == "%&" {
            return Value::symbol("__prest");
        } else if let Some(rest) = nm.strip_prefix('%') {
            if let Ok(n) = rest.parse::<usize>() {
                return Value::symbol(&format!("__p{}", n));
            }
        }
        return v.clone();
    }
    if let Some(items) = as_list_items(v) {
        if items.first().and_then(|x| x.as_symbol()).map(atom_name).as_deref() == Some("__anon_fn__") {
            return v.clone();
        }
        let mapped: Vec<Value> = items.iter().map(rewrite_anon_body).collect();
        return Value::list_from_slice(&mapped);
    }
    if let Some(xs) = as_vec_items(v) {
        return Value::vec(xs.iter().map(rewrite_anon_body).collect());
    }
    if matches!(v.as_heap().map(|h| &h.payload), Some(HeapPayload::ChampMap(_) | HeapPayload::ShapeMap { .. })) {
        let mut m = Value::empty_map();
        for (k, val) in v.map_entries() {
            m = m.map_assoc(rewrite_anon_body(&k), rewrite_anon_body(&val));
        }
        return m;
    }
    if let Some(h) = v.as_heap() {
        if matches!(h.payload, HeapPayload::Set(_)) {
            return Value::set(v.set_elems().iter().map(rewrite_anon_body).collect());
        }
    }
    v.clone()
}

/// One request line out, one reply line back, over the API broker socket.
/// Errors are kinds, never text from the peer.
#[cfg(unix)]
fn api_rpc_roundtrip(sock: &str, line: &[u8], timeout_ms: u64) -> Result<String, &'static str> {
    use std::io::{Read, Write};
    let mut s = std::os::unix::net::UnixStream::connect(sock).map_err(|_| "broker-unavailable")?;
    let t = Some(std::time::Duration::from_millis(timeout_ms));
    let _ = s.set_read_timeout(t);
    let _ = s.set_write_timeout(t);
    s.write_all(line).map_err(|_| "broker-closed")?;
    let mut out: Vec<u8> = Vec::new();
    let mut buf = [0u8; 65536];
    let deadline = std::time::Instant::now() + std::time::Duration::from_millis(timeout_ms);
    loop {
        if let Some(i) = out.iter().position(|&b| b == b'\n') {
            out.truncate(i);
            break;
        }
        if out.len() > 64 * 1024 * 1024 {
            return Err("too-large");
        }
        if std::time::Instant::now() > deadline {
            return Err("timeout");
        }
        match s.read(&mut buf) {
            Ok(0) => {
                if out.is_empty() {
                    return Err("broker-closed");
                }
                break;
            }
            Ok(n) => out.extend_from_slice(&buf[..n]),
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(_) => return Err("timeout"),
        }
    }
    String::from_utf8(out).map_err(|_| "malformed")
}

pub fn pr_str_val(v: &Value) -> String {
    let v = v.unwrap_meta();
    if v.is_nan_float() {
        return "##NaN".to_string();
    }
    if let Some(fl) = v.as_float() {
        if fl.is_nan() {
            return "##NaN".to_string();
        }
        if fl == f64::INFINITY {
            return "##Inf".to_string();
        }
        if fl == f64::NEG_INFINITY {
            return "##-Inf".to_string();
        }
    }
    if let Some(s) = v.as_str_owned() {
        // Rust Debug can emit \u{301} or \0. The Enchant reader accepts
        // four-digit Unicode escapes and the standard JSON escapes.
        let mut out = String::with_capacity(s.len() + 2);
        crate::host_ec::escape_json_str(&s, &mut out);
        return out;
    }
    if let Some(p) = v.payload_ref() {
        match p {
            HeapPayload::BigInt(b) => {
                return format!("{}N", b);
            }
            HeapPayload::Cons(head, tail) => {
                let mut out = format!("({}", pr_str_val(head));
                let mut rest = tail.unwrap_meta();
                while let Some(HeapPayload::Cons(item, next)) = rest.payload_ref() {
                    out.push(' ');
                    out.push_str(&pr_str_val(item));
                    rest = next.unwrap_meta();
                }
                if !rest.is_empty_list() {
                    out.push_str(" . ");
                    out.push_str(&pr_str_val(rest));
                }
                out.push(')');
                return out;
            }
            HeapPayload::Vec(xs) => {
                let inner: Vec<String> = xs.iter().map(pr_str_val).collect();
                return format!("[{}]", inner.join(" "));
            }
            HeapPayload::Set(_) | HeapPayload::SortedSet { .. } => {
                let inner: Vec<String> = v.set_elems().iter().map(pr_str_val).collect();
                return format!("#{{{}}}", inner.join(" "));
            }
            HeapPayload::ChampMap(_)
            | HeapPayload::ShapeMap { .. }
            | HeapPayload::SortedMap { .. } => {
                let inner: Vec<String> = v
                    .map_entries()
                    .iter()
                    .map(|(k, val)| format!("{} {}", pr_str_val(k), pr_str_val(val)))
                    .collect();
                return format!("{{{}}}", inner.join(", "));
            }
            _ => {}
        }
    }
    format!("{}", v)
}

#[cfg(test)]
mod readable_list_tests {
    use super::*;

    #[test]
    fn pr_str_roundtrips_decomposed_text_and_control_characters() {
        let mut runtime = EvalRuntime::new(true);
        runtime.boot_standard_env(std::path::Path::new("nonexistent-core.bl")).unwrap();
        let controls: String = (0u8..=31).map(char::from).collect();
        for text in ["a\u{301}", "e\u{301}te\u{301}", "🧑\u{200d}💻", "\\u{301}\"\\", &controls] {
            let source = pr_str_val(&Value::string(text));
            let value = runtime.eval_source(source.as_bytes()).unwrap();
            assert_eq!(value.as_str_owned().as_deref(), Some(text), "{source:?}");
        }
    }

    #[test]
    fn pr_str_preserves_string_literals_in_executable_lists() {
        let mut runtime = EvalRuntime::new(true);
        runtime.boot_standard_env(std::path::Path::new("nonexistent-core.bl")).unwrap();
        let roundtrip = runtime.eval_source(br#"
            (let [form '(if (= ca "a") ["a b" {"quoted" "a\"b"}] (str "a\nb" "x\\y"))]
              (= form (ec.edn/read-string (pr-str form))))
        "#).unwrap();
        assert_eq!(roundtrip.as_bool(), Some(true));
        let dotted = Value::cons(Value::string("head"), Value::string("tail"));
        assert_eq!(pr_str_val(&dotted), r#"("head" . "tail")"#);
    }
}

fn simple_format(fmt: &str, args: &[Value]) -> String {
    // printf-style: %[flags][width][.precision]conv with flags "-0+ #",
    // conversions s d i x X o b c f e g, and %% for a literal percent.
    let mut out = String::new();
    let chars: Vec<char> = fmt.chars().collect();
    let mut i = 0;
    let mut aidx = 0;
    while i < chars.len() {
        if chars[i] != '%' || i + 1 >= chars.len() {
            out.push(chars[i]);
            i += 1;
            continue;
        }
        if chars[i + 1] == '%' {
            out.push('%');
            i += 2;
            continue;
        }
        let mut j = i + 1;
        let (mut left, mut zero, mut plus, mut space, mut alt) = (false, false, false, false, false);
        while j < chars.len() {
            match chars[j] {
                '-' => left = true,
                '0' => zero = true,
                '+' => plus = true,
                ' ' => space = true,
                '#' => alt = true,
                _ => break,
            }
            j += 1;
        }
        let mut width = 0usize;
        while j < chars.len() && chars[j].is_ascii_digit() {
            width = width * 10 + chars[j].to_digit(10).unwrap() as usize;
            j += 1;
        }
        let mut prec: Option<usize> = None;
        if j < chars.len() && chars[j] == '.' {
            j += 1;
            let mut p = 0usize;
            while j < chars.len() && chars[j].is_ascii_digit() {
                p = p * 10 + chars[j].to_digit(10).unwrap() as usize;
                j += 1;
            }
            prec = Some(p);
        }
        if j >= chars.len() {
            out.extend(&chars[i..]);
            break;
        }
        let conv = chars[j];
        let val = args.get(aidx).cloned().unwrap_or_else(Value::nil);
        aidx += 1;
        let int_of = |v: &Value| v.as_int().or_else(|| v.as_float().map(|f| f as i64)).unwrap_or(0);
        let float_of = |v: &Value| v.as_float().or_else(|| v.as_int().map(|n| n as f64)).unwrap_or(0.0);
        let sign = |neg: bool| if neg { "-" } else if plus { "+" } else if space { " " } else { "" };
        // (sign/prefix, digits) so zero padding goes between them.
        let (prefix, body, numeric): (String, String, bool) = match conv {
            's' => {
                let mut t = format!("{}", val);
                if let Some(p) = prec {
                    t = t.chars().take(p).collect();
                }
                (String::new(), t, false)
            }
            'c' => (String::new(), char::from_u32(int_of(&val) as u32).map(|c| c.to_string()).unwrap_or_default(), false),
            'd' | 'i' => {
                let n = int_of(&val);
                (sign(n < 0).to_string(), n.unsigned_abs().to_string(), true)
            }
            'x' | 'X' | 'o' | 'b' => {
                // Negative values print as their 64-bit two's complement.
                let n = int_of(&val) as u64;
                let (digits, pre) = match conv {
                    'x' => (format!("{:x}", n), "0x"),
                    'X' => (format!("{:X}", n), "0X"),
                    'o' => (format!("{:o}", n), "0"),
                    _ => (format!("{:b}", n), "0b"),
                };
                (if alt { pre.to_string() } else { String::new() }, digits, true)
            }
            'f' | 'e' | 'g' => {
                let f = float_of(&val);
                let p = prec.unwrap_or(6);
                let digits = match conv {
                    'f' => format!("{:.*}", p, f.abs()),
                    'e' => format!("{:.*e}", p, f.abs()),
                    _ => format!("{}", f.abs()),
                };
                (sign(f.is_sign_negative() && f != 0.0).to_string(), digits, true)
            }
            _ => (String::new(), format!("{}", val), false),
        };
        let len = prefix.chars().count() + body.chars().count();
        if len >= width {
            out.push_str(&prefix);
            out.push_str(&body);
        } else if left {
            out.push_str(&prefix);
            out.push_str(&body);
            out.extend(std::iter::repeat(' ').take(width - len));
        } else if zero && numeric {
            out.push_str(&prefix);
            out.extend(std::iter::repeat('0').take(width - len));
            out.push_str(&body);
        } else {
            out.extend(std::iter::repeat(' ').take(width - len));
            out.push_str(&prefix);
            out.push_str(&body);
        }
        i = j + 1;
    }
    out
}


#[inline]
fn val_to_i128(v: &Value) -> i128 {
    if let Some(n) = v.as_int() {
        return n as i128;
    }
    if let Some(h) = v.as_heap() {
        if let HeapPayload::BigInt(bi) = &h.payload {
            return bi.to_string().parse::<i128>().unwrap_or(0);
        }
    }
    0
}

#[inline]
fn i128_to_val(n: i128) -> Value {
    if n >= i64::MIN as i128 && n <= i64::MAX as i128 {
        Value::int(n as i64)
    } else {
        Value::bigint(BigInt::parse_decimal(&n.to_string()).unwrap())
    }
}

#[cfg(test)]
mod fast_op_ext_tests {
    use super::*;

    #[test]
    fn fast_ops_arithmetic_bitwise_and_string_predicates() {
        let mut rt = EvalRuntime::new(false);
        assert_eq!(rt.eval_source(b"(quot 17 5)").unwrap().as_int(), Some(3));
        assert_eq!(rt.eval_source(b"(rem 17 5)").unwrap().as_int(), Some(2));
        assert_eq!(rt.eval_source(b"(bit-and 16877 511)").unwrap().as_int(), Some(493));
        assert_eq!(rt.eval_source(b"(bit-or 6 3)").unwrap().as_int(), Some(7));
        assert_eq!(rt.eval_source(b"(bit-xor 6 3)").unwrap().as_int(), Some(5));
        assert_eq!(rt.eval_source(b"(bit-shift-left 1 8)").unwrap().as_int(), Some(256));
        assert_eq!(rt.eval_source(b"(bit-shift-right 256 4)").unwrap().as_int(), Some(16));
        assert_eq!(rt.eval_source(b"(unsigned-bit-shift-right -1 60)").unwrap().as_int(), Some(15));
        assert_eq!(rt.eval_source(b"(unsigned-bit-shift-right 256 4)").unwrap().as_int(), Some(16));
        assert_eq!(rt.eval_source(b"(compare 10 2)").unwrap().as_int(), Some(1));
        assert_eq!(rt.eval_source(b"(ec.str/length \"hi\")").unwrap().as_int(), Some(2));
        assert_eq!(rt.eval_source(b"(ec.str/length \"hello world\")").unwrap().as_int(), Some(11));
        assert_eq!(rt.eval_source("(ec.str/length \"café\")".as_bytes()).unwrap().as_int(), Some(4));
        assert_eq!(rt.eval_source(b"(ec.str/starts-with? \".hidden\" \".\")").unwrap().as_bool(), Some(true));
        assert_eq!(rt.eval_source(b"(ec.str/starts-with? \"abc\" \".\")").unwrap().as_bool(), Some(false));
        assert_eq!(rt.eval_source(b"(ec.str/ends-with? \"els.ec\" \".ec\")").unwrap().as_bool(), Some(true));
        assert_eq!(rt.eval_source(b"(ec.str/ends-with? \"els.ec\" \".rs\")").unwrap().as_bool(), Some(false));
        assert!(rt.eval_source(b"(quot 1 0)").is_err());
    }

    #[test]
    fn unshadowed_native_core_collections_work_after_boot() {
        let mut rt = EvalRuntime::new(true);
        rt.boot_standard_env(std::path::Path::new("nonexistent-core.bl"))
            .expect("boot_standard_env");
        // Verify core.ec binds native Rust fast paths as first-class Value::Prim handles
        assert_eq!(rt.eval_source(b"(pr-str mapv)").unwrap().as_str_owned().as_deref(), Some("#<prim mapv>"));
        assert_eq!(rt.eval_source(b"(pr-str filterv)").unwrap().as_str_owned().as_deref(), Some("#<prim filterv>"));
        assert_eq!(rt.eval_source(b"(pr-str reduce)").unwrap().as_str_owned().as_deref(), Some("#<prim reduce>"));
        assert_eq!(rt.eval_source(b"(pr-str reverse)").unwrap().as_str_owned().as_deref(), Some("#<prim reverse>"));
        assert_eq!(rt.eval_source(b"(pr-str into)").unwrap().as_str_owned().as_deref(), Some("#<prim into>"));
        assert_eq!(rt.eval_source(b"(pr-str group-by)").unwrap().as_str_owned().as_deref(), Some("#<prim group-by>"));

        // Verify keyword fast paths and full collection semantics
        assert_eq!(
            rt.eval_source(b"(mapv :k [{:k 1} {:k 2} {:k 3}])").unwrap(),
            rt.eval_source(b"[1 2 3]").unwrap()
        );
        assert_eq!(
            rt.eval_source(b"(filterv :ok [{:ok true :v 1} {:ok false :v 2} {:ok true :v 3}])").unwrap(),
            rt.eval_source(b"[{:ok true :v 1} {:ok true :v 3}]").unwrap()
        );
        assert_eq!(
            rt.eval_source(b"(vec (keep :v [{:v 1} {} {:v 3}]))").unwrap(),
            rt.eval_source(b"[1 3]").unwrap()
        );
        assert_eq!(
            rt.eval_source(b"(some :v [{} {:v 42} {:v 99}])").unwrap().as_int(),
            Some(42)
        );
        assert_eq!(
            rt.eval_source(b"(every? :ok [{:ok 1} {:ok true}])").unwrap().as_bool(),
            Some(true)
        );
        assert_eq!(
            rt.eval_source(b"(group-by :t [{:t :a :v 1} {:t :b :v 2} {:t :a :v 3}])").unwrap(),
            rt.eval_source(b"{:a [{:t :a :v 1} {:t :a :v 3}] :b [{:t :b :v 2}]}").unwrap()
        );
        assert_eq!(
            rt.eval_source(b"(into [1 2] [3 4])").unwrap(),
            rt.eval_source(b"[1 2 3 4]").unwrap()
        );
        assert_eq!(
            rt.eval_source(b"(vec (reverse [1 2 3]))").unwrap(),
            rt.eval_source(b"[3 2 1]").unwrap()
        );
        assert_eq!(
            rt.eval_source(b"(reduce + 0 [1 2 3 4])").unwrap().as_int(),
            Some(10)
        );
        assert_eq!(
            rt.eval_source(b"(second [10 20 30])").unwrap().as_int(),
            Some(20)
        );
    }
}

#[cfg(test)]
mod native_sort_tests {
    use super::*;

    fn eval_booted(code: &str) -> Value {
        let mut rt = EvalRuntime::new(true);
        rt.boot_standard_env(std::path::Path::new("nonexistent-core.bl"))
            .expect("boot_standard_env");
        let mut ra = ReaderArena::new();
        let forms = Reader::read_all(code.as_bytes(), &mut ra).expect("read_all");
        let env = EnvFrame::default();
        let mut last = Value::nil();
        for fid in forms {
            let v = EvalRuntime::form_to_value(code.as_bytes(), &ra, fid);
            last = rt.eval_val(&v, &env).expect("eval_val");
        }
        last
    }

    #[test]
    fn sort_and_sort_by_semantics_and_stability() {
        // Default ascending + nil-first Clojure ordering + list return type
        assert_eq!(
            eval_booted("(let [s (sort [3 nil 1 2])] [(list? s) (vec s)])"),
            eval_booted("[true [nil 1 2 3]]")
        );
        // Empty collection
        assert_eq!(
            eval_booted("[(= '() (sort [])) (= '() (sort-by :k []))]"),
            eval_booted("[true true]")
        );
        // Builtin comparator fast paths (<, >, compare) preserve stability
        assert_eq!(
            eval_booted(
                "(vec (sort-by :k > [{:k 1 :id :a} {:k 2 :id :b} {:k 2 :id :c} {:k 3 :id :d}]))"
            ),
            eval_booted("[{:k 3 :id :d} {:k 2 :id :b} {:k 2 :id :c} {:k 1 :id :a}]")
        );
        assert_eq!(
            eval_booted(
                "(vec (sort-by :k compare [{:k 2 :id :a} {:k 1 :id :b} {:k 2 :id :c}]))"
            ),
            eval_booted("[{:k 1 :id :b} {:k 2 :id :a} {:k 2 :id :c}]")
        );
        // Custom 3-way comparator + stability + O(N) keyfn evaluation (Schwartzian transform)
        assert_eq!(
            eval_booted(
                "(let [calls (atom 0)
                       xs [{:k 3 :id :a} {:k 1 :id :b} {:k 2 :id :c} {:k 2 :id :d}]
                       res (sort-by (fn [m] (swap! calls inc) (:k m))
                                    (fn [a b] (compare b a))
                                    xs)]
                   [(list? res) @calls (mapv :id res)])"
            ),
            eval_booted("[true 4 [:a :c :d :b]]")
        );
        // Custom boolean comparator in 2-arg sort
        assert_eq!(
            eval_booted(
                "(vec (sort (fn [a b] (> (:k a) (:k b))) [{:k 1 :id :a} {:k 2 :id :b} {:k 2 :id :c} {:k 3 :id :d}]))"
            ),
            eval_booted("[{:k 3 :id :d} {:k 2 :id :b} {:k 2 :id :c} {:k 1 :id :a}]")
        );
    }

    #[test]
    fn slice1_var_metadata_and_smalltalk_reflection() {
        let mut rt = EvalRuntime::new(true);
        rt.boot_standard_env(std::path::Path::new("nonexistent-uses-embedded.bl"))
            .expect("boot");
        let res = rt
            .eval_source(
                br#"
                (ns demo.reflect)
                (defn greet
                  "Say hello to someone."
                  ([who] (str "hi " who))
                  ([prefix who] (str prefix " " who)))
                (defprotocol Describable
                  (describe [this]))
                (extend-type string Describable
                  (describe [s] (str "str:" s)))
                (defmulti area :shape)
                (defmethod area :square [m] (* (:s m) (:s m)))
                (let [m (ec.env/var-meta "demo.reflect" "greet")
                      protos (ec.env/protocols)
                      pimpls (ec.env/protocol-impls)
                      mms (ec.env/multimethods)
                      tt (ec.env/type-tag "abc")
                      bcount (count (ec.env/builtins))]
                  {:doc (:doc m)
                   :arglists-count (count (:arglists m))
                   :has-source (boolean (:source m))
                   :repl? (:repl? m)
                   :proto-methods (get protos "Describable")
                   :describe-impls (get pimpls "describe")
                   :area-methods (get mms "area")
                   :type-tag tt
                   :has-builtins (> bcount 80)
                   :has-ns (boolean (some #(= % "demo.reflect") (ec.env/namespaces)))
                   :has-var (boolean (some #(= % "greet") (ec.env/ns-vars "demo.reflect")))})
                "#,
            )
            .expect("eval reflect");
        assert_eq!(
            res.map_get(&Value::keyword("doc")).as_str_owned().as_deref(),
            Some("Say hello to someone.")
        );
        assert_eq!(res.map_get(&Value::keyword("arglists-count")).as_int(), Some(2));
        assert_eq!(res.map_get(&Value::keyword("has-source")).as_bool(), Some(true));
        assert_eq!(res.map_get(&Value::keyword("repl?")).as_bool(), Some(true));
        assert_eq!(
            res.map_get(&Value::keyword("type-tag")).as_str_owned().as_deref(),
            Some("string")
        );
        assert_eq!(res.map_get(&Value::keyword("has-builtins")).as_bool(), Some(true));
        assert_eq!(res.map_get(&Value::keyword("has-ns")).as_bool(), Some(true));
        assert_eq!(res.map_get(&Value::keyword("has-var")).as_bool(), Some(true));
        assert_eq!(
            pr_str_val(&res.map_get(&Value::keyword("proto-methods"))),
            "[\"describe\"]"
        );
        assert_eq!(
            pr_str_val(&res.map_get(&Value::keyword("describe-impls"))),
            "[\"string\"]"
        );
        assert_eq!(
            pr_str_val(&res.map_get(&Value::keyword("area-methods"))),
            "[:square]"
        );
    }

    #[test]
    fn slice1_smalltalk_implement_missing_fn_and_retry_in_place() {
        let mut rt = EvalRuntime::new(true);
        rt.boot_standard_env(std::path::Path::new("nonexistent-uses-embedded.bl"))
            .expect("boot");
        let res = rt
            .eval_source(
                br#"
                (defn outer [x]
                  (+ 10 (missing-helper x)))
                (let [seen (atom nil)]
                  (let [val (ec.eval/with-condition-hook
                              (fn [cond frames]
                                (reset! seen {:type (:type cond)
                                              :sym (:sym cond)
                                              :top-fn (:fn (first frames))})
                                (when (= (:type cond) :ec/unbound-symbol)
                                  (ec.sys/eval-string "(defn missing-helper [n] (* n 3))")
                                  [:retry]))
                              (fn [] (outer 5)))]
                    {:val val :seen @seen}))
                "#,
            )
            .expect("implement and retry");
        assert_eq!(res.map_get(&Value::keyword("val")).as_int(), Some(25));
        let seen = res.map_get(&Value::keyword("seen"));
        assert_eq!(seen.map_get(&Value::keyword("type")), Value::keyword("ec/unbound-symbol"));
        assert_eq!(
            seen.map_get(&Value::keyword("sym")).as_str_owned().as_deref(),
            Some("missing-helper")
        );
        assert_eq!(
            seen.map_get(&Value::keyword("top-fn")).as_str_owned().as_deref(),
            Some("outer")
        );
    }

    #[test]
    fn slice1_extend_missing_protocol_and_retry_in_place() {
        let mut rt = EvalRuntime::new(true);
        rt.boot_standard_env(std::path::Path::new("nonexistent-uses-embedded.bl"))
            .expect("boot");
        let res = rt
            .eval_source(
                br#"
                (defprotocol Greet (greet [this]))
                (ec.eval/with-condition-hook
                  (fn [cond _frames]
                    (when (= (:type cond) :ec/no-protocol-impl)
                      (ec.sys/eval-string "(extend-type int Greet (greet [n] (str \"hi-\" n)))")
                      [:retry]))
                  (fn [] (greet 42)))
                "#,
            )
            .expect("extend protocol and retry");
        assert_eq!(res.as_str_owned().as_deref(), Some("hi-42"));
    }

    #[test]
    fn slice1_eval_in_frame_and_restart_frame_after_live_fix() {
        let mut rt = EvalRuntime::new(true);
        rt.boot_standard_env(std::path::Path::new("nonexistent-uses-embedded.bl"))
            .expect("boot");
        let res = rt
            .eval_source(
                br#"
                (defn safe-pick [a b]
                  (let [bonus 100]
                    (+ bonus (nth [10 20] b))))
                (let [probed (atom nil)]
                  (let [val (ec.eval/with-condition-hook
                              (fn [cond frames]
                                (when (= (:type cond) :ec/index-oob)
                                  (let [sp-frame (first (filter #(= (:fn %) "safe-pick") frames))
                                        fid (:id sp-frame)]
                                    (reset! probed (ec.eval/in-frame fid "(+ a bonus)"))
                                    (ec.sys/eval-string
                                      "(defn safe-pick [a b] (let [bonus 100] (+ bonus (if (< b 2) (nth [10 20] b) 0))))")
                                    [:restart-frame fid])))
                              (fn [] (safe-pick 20 9)))]
                    {:val val :probed @probed}))
                "#,
            )
            .expect("eval-in-frame and restart-frame");
        assert_eq!(res.map_get(&Value::keyword("val")).as_int(), Some(100));
        assert_eq!(res.map_get(&Value::keyword("probed")).as_int(), Some(120));
    }

    #[test]
    fn slice1_try_catch_does_not_trigger_unhandled_condition_hook_and_eval_captured() {
        let mut rt = EvalRuntime::new(true);
        rt.boot_standard_env(std::path::Path::new("nonexistent-uses-embedded.bl"))
            .expect("boot");
        let res = rt
            .eval_source(
                br#"
                (let [hook-called (atom false)]
                  (let [caught (ec.eval/with-condition-hook
                                 (fn [_cond _frames]
                                   (reset! hook-called true)
                                   [:use-value :from-hook])
                                 (fn []
                                   (try
                                     (nth [1 2] 99)
                                     (catch _ :caught-locally))))
                        cap (ec.eval/eval-captured "user" "(println \"hello\") (+ 20 22)")]
                    {:caught caught
                     :hook-called @hook-called
                     :cap-ok (:ok cap)
                     :cap-val (:value cap)
                     :cap-out (:out cap)}))
                "#,
            )
            .expect("try transparency and eval-captured");
        assert_eq!(res.map_get(&Value::keyword("caught")), Value::keyword("caught-locally"));
        assert_eq!(res.map_get(&Value::keyword("hook-called")).as_bool(), Some(false));
        assert_eq!(res.map_get(&Value::keyword("cap-ok")).as_bool(), Some(true));
        assert_eq!(res.map_get(&Value::keyword("cap-val")).as_int(), Some(42));
        assert_eq!(
            res.map_get(&Value::keyword("cap-out")).as_str_owned().as_deref(),
            Some("hello\n")
        );
    }

    #[test]
    fn arity_mismatch_map_filter_cons_returns_catchable_error() {
        let mut rt = EvalRuntime::new(true);
        rt.boot_standard_env(std::path::Path::new("nonexistent-uses-embedded.bl"))
            .expect("boot");
        let res = rt
            .eval_source(
                br#"
                {:mapv    (try (mapv inc) (catch _ :caught))
                 :map0    (try (map) (catch _ :caught))
                 :filterv (try (filterv odd?) (catch _ :caught))
                 :filter0 (try (filter) (catch _ :caught))
                 :cons1   (try (cons 1) (catch _ :caught))}
                "#,
            )
            .expect("arity errors should be catchable");
        for k in ["mapv", "map0", "filterv", "filter0", "cons1"] {
            assert_eq!(res.map_get(&Value::keyword(k)), Value::keyword("caught"));
        }
    }
}

pub fn is_host_namespace(name: &str) -> bool {
    matches!(name.split(['.', '/']).next(), Some("ec" | "dev" | "compiler" | "compute"))
}

pub(crate) fn is_lazy_embedded_symbol(full_name: &str) -> bool {
    if let Some((ns, _)) = full_name.split_once('/') {
        let bare = ns.strip_prefix("Elixir.").unwrap_or(ns);
        LAZY_STORE_MODULES.iter().any(|&(n, _)| n == bare)
            || LAZY_STANDALONE_MODULES.iter().any(|&(n, _)| n == bare)
            || LAZY_BEAM_COMPAT_NS.binary_search(&bare).is_ok()
    } else {
        false
    }
}
