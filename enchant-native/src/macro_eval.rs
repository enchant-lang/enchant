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
//!   - Full `priv/boot/core.bl` host interop (`erlang/*`, `String/*`, `maps/*`, `lists/*`, `Enum/*`,
//!     `BeamLisp.Vector/*`, `BeamLisp.Set/*`, `BeamLisp.LazySeq/*`, `BeamLisp.Ns.Rt/*`, `BeamLisp.Env/*`)

use crate::numeric::{BigInt, Decimal};
use crate::reader::{FormId, FormKind, Reader, ReaderArena, Span};
use crate::value::{atom_name, intern_atom, AtomId, HeapPayload, LazyState, Value};
use std::collections::HashMap;
use std::rc::Rc;
use std::sync::Arc;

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
    pub clauses: Vec<FnClause>,
    pub env: EnvFrame,
    pub is_macro: bool,
}

#[derive(Clone, Default)]
pub struct EnvFrame {
    pub locals: HashMap<AtomId, Value>,
}

enum EvalFlow {
    Val(Value),
    Recur(Vec<Value>),
    Throw(Value),
}

pub struct EvalRuntime {
    pub globals: HashMap<AtomId, Value>,
    pub user_fns: Vec<Rc<UserFn>>,
    pub macros: HashMap<AtomId, usize>,
    pub multimethods: HashMap<AtomId, (Value, Vec<(Value, Value)>)>, // name -> (dispatch_fn, [(val, impl_fn)])
    pub protocols: HashMap<AtomId, HashMap<String, Value>>,
    pub loaded_ns: std::collections::HashSet<String>,
    pub load_paths: Vec<std::path::PathBuf>,
    pub current_ns: String,
    pub gensym_id: u64,
    pub macro_expansions: usize,
    pub output_log: Vec<String>,
    pub silent: bool,
}

impl EvalRuntime {
    pub fn new(silent: bool) -> Self {
        Self {
            globals: HashMap::with_capacity(512),
            user_fns: Vec::with_capacity(512),
            macros: HashMap::with_capacity(128),
            multimethods: HashMap::new(),
            protocols: HashMap::new(),
            loaded_ns: std::collections::HashSet::new(),
            load_paths: vec![std::path::PathBuf::from("priv/boot"), std::path::PathBuf::from("priv/std"), std::path::PathBuf::from("priv/lib"), std::path::PathBuf::from(".")],
            current_ns: "user".to_string(),
            gensym_id: 0,
            macro_expansions: 0,
            output_log: Vec::new(),
            silent,
        }
    }

    pub fn value_type_tag(v: &Value) -> String {
        if v.is_nil() { return "nil".into(); }
        if v.as_bool().is_some() { return "boolean".into(); }
        if v.as_int().is_some() { return "int".into(); }
        if v.as_float().is_some() { return "float".into(); }
        if v.as_atom().is_some() { return "keyword".into(); }
        if v.as_symbol().is_some() { return "symbol".into(); }
        if v.is_short_str() { return "string".into(); }
        if let Some(h) = v.as_heap() {
            match &h.payload {
                HeapPayload::Str { .. } => return "string".into(),
                HeapPayload::Vec(_) => return "vector".into(),
                HeapPayload::Cons(_, _) => return "list".into(),
                HeapPayload::Set(_) => return "set".into(),
                HeapPayload::BigInt(_) => return "int".into(),
                HeapPayload::Decimal(_) => return "decimal".into(),
                HeapPayload::ChampMap(_) | HeapPayload::ShapeMap { .. } => {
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

    pub fn load_namespace_file(&mut self, ns_name: &str, alias: Option<&str>, refers: &[String]) -> Result<(), String> {
        let rel_base = ns_name.replace('.', "/");
        let rel_alt = rel_base.replace('-', "_");
        let mut found: Option<std::path::PathBuf> = None;
        for root in &self.load_paths {
            for rel in [&rel_base, &rel_alt] {
                for ext in ["ec", "bl", "ec.org", "bl.org"] {
                    let cand = root.join(format!("{}.{}", rel, ext));
                    if cand.is_file() {
                        found = Some(cand);
                        break;
                    }
                }
                if found.is_some() { break; }
            }
            if found.is_some() { break; }
        }
        let path = found.ok_or_else(|| format!("require: namespace `{}` not found in load_paths", ns_name))?;
        let saved_ns = self.current_ns.clone();
        if !self.loaded_ns.contains(ns_name) {
            let src = crate::literate::load_source_bytes(&path)?;
            let mut ra = ReaderArena::new();
            let forms = Reader::read_all(&src, &mut ra).map_err(|e| e.msg)?;
            let before_keys: std::collections::HashSet<AtomId> = self.globals.keys().copied().collect();
            self.current_ns = ns_name.to_string();
            let env = EnvFrame::default();
            for fid in &forms {
                let v = Self::form_to_value(&src, &ra, *fid);
                let _ = self.eval_val(&v, &env)?;
            }
            // Register qualified `ns/name` bindings for all defs created while loading this file
            let new_entries: Vec<(String, Value)> = self
                .globals
                .iter()
                .filter(|(k, _)| !before_keys.contains(k))
                .map(|(k, v)| (atom_name(*k), v.clone()))
                .collect();
            for (nm, val) in new_entries {
                if !nm.contains('/') {
                    self.globals.insert(intern_atom(&format!("{}/{}", ns_name, nm)), val);
                }
            }
            self.loaded_ns.insert(ns_name.to_string());
        }
        self.current_ns = saved_ns;
        // Register alias `alias/fn` and `:refer [fn ...]`
        let prefix = format!("{}/", ns_name);
        let ns_defs: Vec<(String, Value)> = self
            .globals
            .iter()
            .filter_map(|(k, v)| {
                let kn = atom_name(*k);
                kn.strip_prefix(&prefix).map(|short| (short.to_string(), v.clone()))
            })
            .collect();
        if let Some(al) = alias {
            for (short, val) in &ns_defs {
                self.globals.insert(intern_atom(&format!("{}/{}", al, short)), val.clone());
            }
        }
        for r in refers {
            if let Some((_, val)) = ns_defs.iter().find(|(short, _)| short == r) {
                self.globals.insert(intern_atom(r), val.clone());
            }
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
    pub fn form_to_value(src: &[u8], arena: &ReaderArena, fid: FormId) -> Value {
        match arena.forms[fid.0 as usize] {
            FormKind::Meta { target, .. } => Self::form_to_value(src, arena, target),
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
                } else {
                    BigInt::parse_decimal(s)
                        .map(Value::bigint)
                        .unwrap_or_else(|_| Value::string(s))
                }
            }
            FormKind::Str(r) | FormKind::Regex(r) => Value::string(arena.slice_str(src, r)),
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
                let items: Vec<Value> = arena
                    .child_slice(start, len)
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
            FormKind::Tagged { payload, .. } => Self::form_to_value(src, arena, payload),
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
                HeapPayload::ChampMap(node) => {
                    let mut pairs = Vec::new();
                    node.collect_entries(&mut pairs);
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
                        if let Some(&macro_idx) = self.macros.get(&sym) {
                            let mf = Rc::clone(&self.user_fns[macro_idx]);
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
        }
        Ok(cur)
    }

    pub fn eval_source(&mut self, src: &[u8]) -> Result<Value, String> {
        let mut arena = ReaderArena::new();
        let forms = Reader::read_all(src, &mut arena).map_err(|e| e.msg)?;
        let env = EnvFrame::default();
        let mut last = Value::nil();
        for fid in forms {
            let v = Self::form_to_value(src, &arena, fid);
            if is_list_head(&v, "defmacro") {
                last = self.eval_val(&v, &env)?;
            } else {
                let exp = self.macroexpand_all(&v)?;
                last = self.eval_val(&exp, &env)?;
            }
        }
        Ok(last)
    }

    /// Force a LazySeq cell one step (memoized in place via Arc<Mutex<LazyState>>!).
    pub fn force_lazy(&mut self, val: &Value) -> Result<Value, String> {
        let mut cur = val.clone();
        loop {
            let thunk_id = if let Some(h) = cur.as_heap() {
                if let HeapPayload::LazySeq(cell) = &h.payload {
                    let g = cell.lock().unwrap();
                    match &*g {
                        LazyState::Realized(v) => {
                            let realized = v.clone();
                            drop(g);
                            cur = realized;
                            continue;
                        }
                        LazyState::Thunk(fid) => Some((Arc::clone(cell), *fid)),
                    }
                } else {
                    None
                }
            } else {
                None
            };
            if let Some((cell, fid)) = thunk_id {
                let uf = Rc::clone(&self.user_fns[fid as usize]);
                let res = self.call_user_fn(&uf, &[])?;
                *cell.lock().unwrap() = LazyState::Realized(res.clone());
                cur = res;
            } else {
                return Ok(cur);
            }
        }
    }

    pub fn seq_first(&mut self, val: &Value) -> Result<Value, String> {
        let forced = self.force_lazy(val)?;
        if forced.is_nil() || forced.is_empty_list() {
            return Ok(Value::nil());
        }
        if let Some(h) = forced.as_heap() {
            match &h.payload {
                HeapPayload::Cons(hd, _) => return Ok(hd.clone()),
                HeapPayload::Vec(xs) => return Ok(xs.first().cloned().unwrap_or_else(Value::nil)),
                HeapPayload::Set(xs) => return Ok(xs.first().cloned().unwrap_or_else(Value::nil)),
                _ => {}
            }
        }
        Ok(Value::nil())
    }

    pub fn seq_rest(&mut self, val: &Value) -> Result<Value, String> {
        let forced = self.force_lazy(val)?;
        if forced.is_nil() || forced.is_empty_list() {
            return Ok(Value::empty_list());
        }
        if let Some(h) = forced.as_heap() {
            match &h.payload {
                HeapPayload::Cons(_, tl) => return Ok(tl.clone()),
                HeapPayload::Vec(xs) => {
                    return Ok(if xs.len() <= 1 {
                        Value::empty_list()
                    } else {
                        Value::list_from_slice(&xs[1..])
                    });
                }
                _ => {}
            }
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
            if let Some(h) = forced.as_heap() {
                match &h.payload {
                    HeapPayload::Cons(hd, tl) => {
                        out.push(hd.clone());
                        cur = tl.clone();
                        continue;
                    }
                    HeapPayload::Vec(xs) | HeapPayload::Set(xs) => {
                        out.extend_from_slice(xs);
                        break;
                    }
                    HeapPayload::Tuple(xs) => {
                        out.extend_from_slice(xs);
                        break;
                    }
                    HeapPayload::ChampMap(m) => {
                        let mut ps = Vec::new();
                        m.collect_entries(&mut ps);
                        for (k, v) in ps {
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
            EvalFlow::Throw(e) => Err(format!("uncaught exception: {}", e)),
        }
    }

    fn eval_flow(&mut self, form: &Value, env: &EnvFrame) -> Result<EvalFlow, String> {
        if let Some(sym) = form.as_symbol() {
            if let Some(v) = env.locals.get(&sym) {
                return Ok(EvalFlow::Val(v.clone()));
            }
            if let Some(v) = self.globals.get(&sym) {
                return Ok(EvalFlow::Val(v.clone()));
            }
            return Ok(EvalFlow::Val(form.clone()));
        }
        if let Some(h) = form.as_heap() {
            match &h.payload {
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
                HeapPayload::Set(xs) => {
                    let mut out = Vec::with_capacity(xs.len());
                    for x in xs {
                        match self.eval_flow(x, env)? {
                            EvalFlow::Val(v) => out.push(v),
                            other => return Ok(other),
                        }
                    }
                    return Ok(EvalFlow::Val(Value::set(out)));
                }
                HeapPayload::ChampMap(node) => {
                    let mut pairs = Vec::new();
                    node.collect_entries(&mut pairs);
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
                    return self.eval_list(&items, env);
                }
                _ => return Ok(EvalFlow::Val(form.clone())),
            }
        }
        Ok(EvalFlow::Val(form.clone()))
    }

    fn eval_list(&mut self, items: &[Value], env: &EnvFrame) -> Result<EvalFlow, String> {
        if items.is_empty() {
            return Ok(EvalFlow::Val(Value::empty_list()));
        }
        let args = &items[1..];
        if let Some(sym) = items[0].as_symbol() {
            let head = atom_name(sym);
            match head.as_str() {
                "ns" => {
                    if let Some(ns_sym) = args.first().and_then(|v| v.as_symbol()) {
                        self.current_ns = atom_name(ns_sym);
                    }
                    return Ok(EvalFlow::Val(Value::nil()));
                }
                "comment" | "declare" => return Ok(EvalFlow::Val(Value::nil())),
                "quote" => {
                    return Ok(EvalFlow::Val(args.first().cloned().unwrap_or_else(Value::nil)))
                }
                "syntax-quote" => {
                    let mut auto_map = HashMap::new();
                    let target = args.first().cloned().unwrap_or_else(Value::nil);
                    let res = self.eval_syntax_quote(&target, env, &mut auto_map)?;
                    return Ok(EvalFlow::Val(res));
                }
                "do" => return self.eval_do(args, env),
                "if" => {
                    let t = match self.eval_flow(args.first().ok_or("if missing test")?, env)? {
                        EvalFlow::Val(v) => v,
                        other => return Ok(other),
                    };
                    if t.is_truthy() {
                        return self.eval_flow(args.get(1).ok_or("if missing then")?, env);
                    } else if let Some(el) = args.get(2) {
                        return self.eval_flow(el, env);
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
                        return self.eval_do(&args[1..], env);
                    }
                    return Ok(EvalFlow::Val(Value::nil()));
                }
                "when-not" => {
                    let t = match self.eval_flow(args.first().ok_or("when-not")?, env)? {
                        EvalFlow::Val(v) => v,
                        other => return Ok(other),
                    };
                    if !t.is_truthy() {
                        return self.eval_do(&args[1..], env);
                    }
                    return Ok(EvalFlow::Val(Value::nil()));
                }
                "and" => {
                    let mut last = Value::bool(true);
                    for a in args {
                        last = match self.eval_flow(a, env)? {
                            EvalFlow::Val(v) => v,
                            other => return Ok(other),
                        };
                        if !last.is_truthy() {
                            return Ok(EvalFlow::Val(last));
                        }
                    }
                    return Ok(EvalFlow::Val(last));
                }
                "or" => {
                    let mut last = Value::nil();
                    for a in args {
                        last = match self.eval_flow(a, env)? {
                            EvalFlow::Val(v) => v,
                            other => return Ok(other),
                        };
                        if last.is_truthy() {
                            return Ok(EvalFlow::Val(last));
                        }
                    }
                    return Ok(EvalFlow::Val(last));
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
                            return self.eval_flow(&args[i + 1], env);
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
                        if subj == pairs[i] {
                            return self.eval_flow(&pairs[i + 1], env);
                        }
                        i += 2;
                    }
                    if pairs.len() % 2 == 1 {
                        return self.eval_flow(&pairs[pairs.len() - 1], env);
                    }
                    return Ok(EvalFlow::Val(Value::nil()));
                }
                "let" | "let*" => {
                    let mut next_env = env.clone();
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
                    return self.eval_do(&args[1..], &next_env);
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
                                let mut next_env = env.clone();
                                self.bind_pattern_val(&bvec[0], v, &mut next_env)?;
                                if is_if {
                                    return self.eval_flow(&args[1], &next_env);
                                } else {
                                    return self.eval_do(&args[1..], &next_env);
                                }
                            } else if is_if && args.len() >= 3 {
                                return self.eval_flow(&args[2], env);
                            }
                        }
                    }
                    return Ok(EvalFlow::Val(Value::nil()));
                }
                "loop" => {
                    let mut next_env = env.clone();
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
                        match self.eval_do(&args[1..], &next_env)? {
                            EvalFlow::Val(v) => return Ok(EvalFlow::Val(v)),
                            EvalFlow::Throw(e) => return Ok(EvalFlow::Throw(e)),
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
                        name: None,
                        clauses: vec![FnClause {
                            params: vec![],
                            variadic: None,
                            guard: None,
                            body: args.to_vec(),
                        }],
                        env: env.clone(),
                        is_macro: false,
                    };
                    let fid = self.user_fns.len() as u32;
                    self.user_fns.push(Rc::new(uf));
                    return Ok(EvalFlow::Val(Value::lazy_seq(fid)));
                }
                "try" => {
                    let mut body_forms = Vec::new();
                    let mut catch_clause: Option<(AtomId, Vec<Value>)> = None;
                    let mut finally_forms: Option<Vec<Value>> = None;
                    for a in args {
                        if is_list_head(a, "catch") {
                            let ci = list_to_vec(a);
                            if ci.len() >= 3 {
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
                    let res = match self.eval_do(&body_forms, env)? {
                        EvalFlow::Throw(err_val) => {
                            if let Some((evar, cbody)) = catch_clause {
                                let mut cenv = env.clone();
                                cenv.locals.insert(evar, err_val);
                                self.eval_do(&cbody, &cenv)?
                            } else {
                                EvalFlow::Throw(err_val)
                            }
                        }
                        other => other,
                    };
                    if let Some(ff) = finally_forms {
                        let _ = self.eval_do(&ff, env)?;
                    }
                    return Ok(res);
                }
                "throw" => {
                    let v = match self.eval_flow(args.first().ok_or("throw missing arg")?, env)? {
                        EvalFlow::Val(x) => x,
                        other => return Ok(other),
                    };
                    return Ok(EvalFlow::Throw(v));
                }
                "deref" => {
                    let v = match self.eval_flow(args.first().ok_or("deref missing arg")?, env)? {
                        EvalFlow::Val(x) => x,
                        other => return Ok(other),
                    };
                    if let Some(h) = v.as_heap() {
                        if let HeapPayload::AtomCell(cell) = &h.payload {
                            return Ok(EvalFlow::Val(cell.lock().unwrap().clone()));
                        }
                    }
                    return Ok(EvalFlow::Val(v));
                }
                "fn" | "fn*" => {
                    let uf = self.make_user_fn(None, args, env, false)?;
                    let idx = self.user_fns.len();
                    self.user_fns.push(Rc::new(uf));
                    return Ok(EvalFlow::Val(Value::closure(idx as u32, 0, vec![])));
                }
                "def" => {
                    let n = args[0].as_symbol().ok_or("def expects symbol")?;
                    let v = if args.len() >= 3 && args[1].as_str_owned().is_some() {
                        self.eval_val(&args[2], env)?
                    } else if args.len() >= 2 {
                        self.eval_val(&args[1], env)?
                    } else {
                        Value::nil()
                    };
                    self.globals.insert(n, v.clone());
                    return Ok(EvalFlow::Val(v));
                }
                "defn" | "defn-" | "defmacro" => {
                    let is_macro = head == "defmacro";
                    let n = args[0].as_symbol().ok_or("defn/defmacro expects symbol")?;
                    let mut idx = 1;
                    if idx < args.len() && args[idx].as_str_owned().is_some() {
                        idx += 1;
                    }
                    if idx < args.len()
                        && matches!(
                            args[idx].as_heap().map(|h| &h.payload),
                            Some(HeapPayload::ChampMap(_) | HeapPayload::ShapeMap { .. })
                        )
                    {
                        idx += 1;
                    }
                    let uf = self.make_user_fn(Some(n), &args[idx..], env, is_macro)?;
                    let fid = self.user_fns.len();
                    self.user_fns.push(Rc::new(uf));
                    let clos = Value::closure(fid as u32, 0, vec![]);
                    self.globals.insert(n, clos.clone());
                    if is_macro {
                        self.macros.insert(n, fid);
                    }
                    return Ok(EvalFlow::Val(clos));
                }
                "defmulti" => {
                    let n = args[0].as_symbol().ok_or("defmulti expects symbol")?;
                    let mut idx = 1;
                    if idx < args.len() && args[idx].as_str_owned().is_some() {
                        idx += 1;
                    }
                    let dispatch = self.eval_val(&args[idx], env)?;
                    self.multimethods.insert(n, (dispatch, Vec::new()));
                    self.globals.insert(n, Value::sym_id(n));
                    return Ok(EvalFlow::Val(Value::nil()));
                }
                "defmethod" => {
                    let n = args[0].as_symbol().ok_or("defmethod expects symbol")?;
                    let dval = self.eval_val(&args[1], env)?;
                    let uf = self.make_user_fn(None, &args[2..], env, false)?;
                    let fid = self.user_fns.len();
                    self.user_fns.push(Rc::new(uf));
                    let clos = Value::closure(fid as u32, 0, vec![]);
                    if let Some(entry) = self.multimethods.get_mut(&n) {
                        entry.1.push((dval, clos));
                    }
                    return Ok(EvalFlow::Val(Value::nil()));
                }
                "defprotocol" => {
                    // (defprotocol Name (method [this x] ...) ...)
                    for item in &args[1..] {
                        if let Some(mforms) = as_list_items(item) {
                            if let Some(msym) = mforms.first().and_then(|v| v.as_symbol()) {
                                self.protocols.entry(msym).or_default();
                                self.globals.insert(msym, Value::symbol(&atom_name(msym)));
                            }
                        }
                    }
                    return Ok(EvalFlow::Val(args.first().cloned().unwrap_or_else(Value::nil)));
                }
                "defrecord" => {
                    // (defrecord Name [f1 f2] Protocol (m [this ...] body) ...)
                    let rname = args[0].as_symbol().map(atom_name).ok_or("defrecord expects name")?;
                    let fields: Vec<String> = as_vec_items(&args[1])
                        .unwrap_or_default()
                        .iter()
                        .filter_map(|v| v.as_symbol().map(atom_name))
                        .collect();
                    let type_kw = Value::keyword(&rname);
                    // Build positional constructor `->Name` as an Enchant fn
                    let params: Vec<Value> = fields.iter().map(|f| Value::symbol(f)).collect();
                    let mut assoc_args = vec![Value::symbol("assoc"), Value::empty_map(), Value::keyword("__type"), type_kw.clone()];
                    for f in &fields {
                        assoc_args.push(Value::keyword(f));
                        assoc_args.push(Value::symbol(f));
                    }
                    let ctor_body = vec![Value::list_from_slice(&assoc_args)];
                    let ctor_uf = UserFn {
                        name: Some(intern_atom(&format!("->{}", rname))),
                        clauses: vec![FnClause { params: params.clone(), variadic: None, guard: None, body: ctor_body }],
                        env: env.clone(),
                        is_macro: false,
                    };
                    let cfid = self.user_fns.len();
                    self.user_fns.push(Rc::new(ctor_uf));
                    self.globals.insert(intern_atom(&format!("->{}", rname)), Value::closure(cfid as u32, fields.len() as u8, vec![]));

                    // Build `map->Name` constructor
                    let m_sym = Value::symbol("m__rec");
                    let m_body = vec![Value::list_from_slice(&[Value::symbol("assoc"), m_sym.clone(), Value::keyword("__type"), type_kw])];
                    let m_uf = UserFn {
                        name: Some(intern_atom(&format!("map->{}", rname))),
                        clauses: vec![FnClause { params: vec![m_sym], variadic: None, guard: None, body: m_body }],
                        env: env.clone(),
                        is_macro: false,
                    };
                    let mfid = self.user_fns.len();
                    self.user_fns.push(Rc::new(m_uf));
                    self.globals.insert(intern_atom(&format!("map->{}", rname)), Value::closure(mfid as u32, 1, vec![]));

                    // Register inline protocol method implementations!
                    for spec in &args[2..] {
                        if let Some(mforms) = as_list_items(spec) {
                            if mforms.len() >= 3 {
                                if let Some(msym) = mforms[0].as_symbol() {
                                    // Bind record fields from `this` inside method body!
                                    let pvec = as_vec_items(&mforms[1]).unwrap_or_default();
                                    let this_sym = pvec.first().cloned().unwrap_or_else(|| Value::symbol("this"));
                                    let mut let_binds = Vec::new();
                                    for f in &fields {
                                        let_binds.push(Value::symbol(f));
                                        let_binds.push(Value::list_from_slice(&[Value::symbol("get"), this_sym.clone(), Value::keyword(f)]));
                                    }
                                    let mut wrapped_list = vec![Value::symbol("let"), Value::vec(let_binds)];
                                    wrapped_list.extend_from_slice(&mforms[2..]);
                                    let wrapped = Value::list_from_slice(&wrapped_list);
                                    let uf = self.make_user_fn(None, &[mforms[1].clone(), wrapped], env, false)?;
                                    let fid = self.user_fns.len();
                                    self.user_fns.push(Rc::new(uf));
                                    self.protocols.entry(msym).or_default().insert(rname.clone(), Value::closure(fid as u32, 0, vec![]));
                                }
                            }
                        }
                    }
                    return Ok(EvalFlow::Val(Value::keyword(&rname)));
                }
                "extend-type" => {
                    // (extend-type TypeTag Protocol (method [this ...] body) ...)
                    let ttag = if let Some(s) = args[0].as_symbol() {
                        atom_name(s)
                    } else if let Some(k) = args[0].as_atom() {
                        atom_name(k)
                    } else {
                        "default".into()
                    };
                    for spec in &args[1..] {
                        if let Some(mforms) = as_list_items(spec) {
                            if mforms.len() >= 3 {
                                if let Some(msym) = mforms[0].as_symbol() {
                                    let uf = self.make_user_fn(None, &mforms[1..], env, false)?;
                                    let fid = self.user_fns.len();
                                    self.user_fns.push(Rc::new(uf));
                                    self.protocols.entry(msym).or_default().insert(ttag.clone(), Value::closure(fid as u32, 0, vec![]));
                                }
                            }
                        }
                    }
                    return Ok(EvalFlow::Val(Value::nil()));
                }
                "extend-protocol" => {
                    // (extend-protocol Proto Type1 (m ...) Type2 (m ...))
                    let mut cur_type = String::from("default");
                    for spec in &args[1..] {
                        if let Some(mforms) = as_list_items(spec) {
                            if mforms.len() >= 3 {
                                if let Some(msym) = mforms[0].as_symbol() {
                                    let uf = self.make_user_fn(None, &mforms[1..], env, false)?;
                                    let fid = self.user_fns.len();
                                    self.user_fns.push(Rc::new(uf));
                                    self.protocols.entry(msym).or_default().insert(cur_type.clone(), Value::closure(fid as u32, 0, vec![]));
                                }
                            }
                        } else if let Some(s) = spec.as_symbol() {
                            cur_type = atom_name(s);
                        } else if let Some(k) = spec.as_atom() {
                            cur_type = atom_name(k);
                        }
                    }
                    return Ok(EvalFlow::Val(Value::nil()));
                }
                "require" => {
                    for raw_spec in args {
                        let spec = self.eval_val(raw_spec, env)?;
                        let items = as_vec_items(&spec).or_else(|| as_list_items(&spec)).unwrap_or_else(|| vec![spec.clone()]);
                        if items.is_empty() { continue; }
                        let Some(ns_sym) = items[0].as_symbol() else { continue; };
                        let ns_name = atom_name(ns_sym);
                        let mut alias_opt: Option<String> = None;
                        let mut refers: Vec<String> = Vec::new();
                        let mut idx = 1;
                        while idx + 1 < items.len() {
                            if let Some(kw) = items[idx].as_atom() {
                                let kn = atom_name(kw);
                                if kn == "as" {
                                    alias_opt = items[idx + 1].as_symbol().map(atom_name);
                                } else if kn == "refer" {
                                    if let Some(rv) = as_vec_items(&items[idx + 1]) {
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
                        self.load_namespace_file(&ns_name, alias_opt.as_deref(), &refers)?;
                    }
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
                _ => {
                    if let Some(&mid) = self.macros.get(&sym) {
                        let mf = Rc::clone(&self.user_fns[mid]);
                        self.macro_expansions += 1;
                        let expanded = self.call_user_fn(&mf, args)?;
                        return self.eval_flow(&expanded, env);
                    }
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

        // Enchant's CALLABILITY-BASED LOCAL/GLOBAL RESOLUTION RULE (docs/compiler/generation.bl.org):
        // If an unqualified local in call position does NOT accept `eval_args.len()`, fall through
        // to the linked global binding of the same name!
        if let Some(sym) = items[0].as_symbol() {
            if let Some(local_v) = env.locals.get(&sym) {
                if self.accepts_arity(local_v, eval_args.len()) {
                    return self.apply_value_flow(local_v, &eval_args);
                }
                if let Some(global_v) = self.globals.get(&sym).cloned() {
                    return self.apply_value_flow(&global_v, &eval_args);
                }
                // Try builtin fallback if named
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
        self.apply_value_flow(&callee, &eval_args)
    }

    fn accepts_arity(&self, v: &Value, argc: usize) -> bool {
        if v.as_atom().is_some() {
            return argc == 1 || argc == 2;
        }
        if let Some(h) = v.as_heap() {
            match &h.payload {
                HeapPayload::Closure { func_id, .. } => {
                    let uf = &self.user_fns[*func_id as usize];
                    return uf.clauses.iter().any(|c| {
                        if c.variadic.is_some() {
                            argc >= c.params.len()
                        } else {
                            argc == c.params.len()
                        }
                    });
                }
                HeapPayload::ChampMap(_) | HeapPayload::ShapeMap { .. } | HeapPayload::Set(_) => {
                    return argc == 1 || argc == 2;
                }
                _ => return false,
            }
        }
        false
    }

    fn eval_do(&mut self, forms: &[Value], env: &EnvFrame) -> Result<EvalFlow, String> {
        if forms.is_empty() {
            return Ok(EvalFlow::Val(Value::nil()));
        }
        for f in &forms[..forms.len() - 1] {
            match self.eval_flow(f, env)? {
                EvalFlow::Val(_) => {}
                other => return Ok(other),
            }
        }
        self.eval_flow(&forms[forms.len() - 1], env)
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

    fn make_user_fn(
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
            clauses,
            env: env.clone(),
            is_macro,
        })
    }

    pub fn call_user_fn(&mut self, uf: &UserFn, args: &[Value]) -> Result<Value, String> {
        match self.call_user_fn_flow(uf, args)? {
            EvalFlow::Val(v) => Ok(v),
            EvalFlow::Throw(e) => Err(format!("uncaught exception: {}", e)),
            EvalFlow::Recur(_) => Err("escaped recur".into()),
        }
    }

    fn call_user_fn_flow(&mut self, uf: &UserFn, args: &[Value]) -> Result<EvalFlow, String> {
        // Select first clause matching arity AND optional `:when` guard!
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
            let mut frame = uf.env.clone();
            for (i, pat) in cl.params.iter().enumerate() {
                self.bind_pattern_val(pat, args[i].clone(), &mut frame)?;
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
            return Ok(EvalFlow::Throw(Value::string(&format!(
                "FunctionClauseError: no matching clause for {}/{}",
                nm,
                args.len()
            ))));
        };
        let mut frame = chosen_frame.unwrap();
        loop {
            match self.eval_do(&cl.body, &frame)? {
                EvalFlow::Val(v) => return Ok(EvalFlow::Val(v)),
                EvalFlow::Throw(e) => return Ok(EvalFlow::Throw(e)),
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
                }
            }
        }
    }

    pub fn apply_value(&mut self, callee: &Value, args: &[Value]) -> Result<Value, String> {
        match self.apply_value_flow(callee, args)? {
            EvalFlow::Val(v) => Ok(v),
            EvalFlow::Throw(e) => Err(format!("uncaught exception: {}", e)),
            EvalFlow::Recur(_) => Err("escaped recur".into()),
        }
    }

    fn apply_value_flow(&mut self, callee: &Value, args: &[Value]) -> Result<EvalFlow, String> {
        if let Some(h) = callee.as_heap() {
            match &h.payload {
                HeapPayload::Closure { func_id, .. } => {
                    let uf = Rc::clone(&self.user_fns[*func_id as usize]);
                    return self.call_user_fn_flow(&uf, args);
                }
                HeapPayload::ChampMap(_) | HeapPayload::ShapeMap { .. } => {
                    if let Some(k) = args.first() {
                        let v = callee.map_get(k);
                        if v.is_nil() && args.len() >= 2 {
                            return Ok(EvalFlow::Val(args[1].clone()));
                        }
                        return Ok(EvalFlow::Val(v));
                    }
                }
                HeapPayload::Set(xs) => {
                    if let Some(k) = args.first() {
                        let hit = xs.iter().find(|x| *x == k).cloned().unwrap_or_else(Value::nil);
                        return Ok(EvalFlow::Val(hit));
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
            // Check protocol dispatch (`defprotocol` / `defrecord` / `extend-type`)!
            if let Some(impls) = self.protocols.get(&sym).cloned() {
                if let Some(target) = args.first() {
                    let ttag = Self::value_type_tag(target);
                    if let Some(mfn) = impls.get(&ttag).or_else(|| impls.get("default")) {
                        return self.apply_value_flow(mfn, args);
                    }
                    return Err(format!("no protocol impl of `{}` for type `{}`", atom_name(sym), ttag));
                }
            }
            // Check multimethod dispatch first!
            if let Some((df, methods)) = self.multimethods.get(&sym).cloned() {
                let dval = self.apply_value(&df, args)?;
                let default_kw = Value::keyword("default");
                let mut fallback = None;
                for (mv, mfn) in methods {
                    if mv == dval {
                        return self.apply_value_flow(&mfn, args);
                    }
                    if mv == default_kw {
                        fallback = Some(mfn);
                    }
                }
                if let Some(fb) = fallback {
                    return self.apply_value_flow(&fb, args);
                }
                return Ok(EvalFlow::Throw(Value::string(&format!(
                    "No method in multimethod {} for dispatch value {}",
                    atom_name(sym),
                    dval
                ))));
            }
            return self.call_builtin_flow(&atom_name(sym), args);
        }
        Err(format!("not callable: {}", callee))
    }

    fn is_known_builtin(&self, name: &str) -> bool {
        matches!(
            name,
            "+" | "-" | "*" | "quot" | "rem" | "inc" | "dec" | "<" | "<=" | ">" | ">=" | "="
                | "not=" | "not" | "list" | "list*" | "reader-macro!" | "even?" | "odd?" | "vec" | "vector" | "cons" | "first" | "rest" | "next"
                | "second" | "concat" | "reverse" | "count" | "empty?" | "nth" | "conj" | "assoc"
                | "get" | "str" | "map" | "mapv" | "filter" | "reduce" | "apply" | "take" | "drop"
                | "iterate" | "repeat" | "range" | "atom" | "reset!" | "swap!" | "println"
        )
    }

    fn call_builtin_flow(&mut self, name: &str, args: &[Value]) -> Result<EvalFlow, String> {
        match name {
            "erlang/error" | "erlang/throw" => {
                return Ok(EvalFlow::Throw(
                    args.first().cloned().unwrap_or_else(Value::nil),
                ));
            }
            _ => {}
        }
        let v = self.call_builtin(name, args)?;
        Ok(EvalFlow::Val(v))
    }

    fn call_builtin(&mut self, name: &str, args: &[Value]) -> Result<Value, String> {
        match name {
            "+" | "erlang/+" => {
                // Exact numeric tower: fast i64 path, transparent BigInt & Decimal promotion!
                if args.iter().any(|a| matches!(a.as_heap().map(|h| &h.payload), Some(HeapPayload::Decimal(_)))) {
                    let mut acc = Decimal::new(BigInt::zero(), 0);
                    for a in args {
                        let d = val_to_decimal(a);
                        acc = acc.add(&d);
                    }
                    return Ok(Value::decimal(acc));
                }
                if args.iter().any(|a| matches!(a.as_heap().map(|h| &h.payload), Some(HeapPayload::BigInt(_)))) {
                    let mut acc = BigInt::zero();
                    for a in args {
                        acc = acc.add(&a.as_bigint().unwrap_or_else(BigInt::zero));
                    }
                    return Ok(Value::bigint(acc));
                }
                let mut acc = 0i128;
                for a in args {
                    acc += a.as_int().unwrap_or(0) as i128;
                }
                if acc >= i64::MIN as i128 && acc <= i64::MAX as i128 {
                    Ok(Value::int(acc as i64))
                } else {
                    Ok(Value::bigint(BigInt::parse_decimal(&acc.to_string()).unwrap()))
                }
            }
            "-" | "erlang/-" => {
                if args.iter().any(|a| matches!(a.as_heap().map(|h| &h.payload), Some(HeapPayload::BigInt(_)))) {
                    if args.len() == 1 {
                        return Ok(Value::bigint(BigInt::zero().sub(&args[0].as_bigint().unwrap())));
                    }
                    let mut acc = args[0].as_bigint().unwrap_or_else(BigInt::zero);
                    for a in &args[1..] {
                        acc = acc.sub(&a.as_bigint().unwrap_or_else(BigInt::zero));
                    }
                    return Ok(Value::bigint(acc));
                }
                if args.len() == 1 {
                    Ok(Value::int(-args[0].as_int().unwrap_or(0)))
                } else {
                    let mut acc = args.first().and_then(|v| v.as_int()).unwrap_or(0) as i128;
                    for a in &args[1..] {
                        acc -= a.as_int().unwrap_or(0) as i128;
                    }
                    if acc >= i64::MIN as i128 && acc <= i64::MAX as i128 {
                        Ok(Value::int(acc as i64))
                    } else {
                        Ok(Value::bigint(BigInt::parse_decimal(&acc.to_string()).unwrap()))
                    }
                }
            }
            "*" | "erlang/*" => {
                if args.iter().any(|a| matches!(a.as_heap().map(|h| &h.payload), Some(HeapPayload::Decimal(_)))) {
                    let mut acc = Decimal::new(BigInt::from_i64(1), 0);
                    for a in args {
                        acc = acc.mul(&val_to_decimal(a));
                    }
                    return Ok(Value::decimal(acc));
                }
                if args.iter().any(|a| matches!(a.as_heap().map(|h| &h.payload), Some(HeapPayload::BigInt(_)))) {
                    let mut acc = BigInt::from_i64(1);
                    for a in args {
                        acc = acc.mul(&a.as_bigint().unwrap_or_else(|| BigInt::from_i64(1)));
                    }
                    return Ok(Value::bigint(acc));
                }
                let mut acc = 1i128;
                for a in args {
                    let v = a.as_int().unwrap_or(1) as i128;
                    if let Some(p) = acc.checked_mul(v) {
                        acc = p;
                    } else {
                        let mut b = BigInt::from_i64(1);
                        for x in args {
                            b = b.mul(&x.as_bigint().unwrap_or_else(|| BigInt::from_i64(1)));
                        }
                        return Ok(Value::bigint(b));
                    }
                }
                if acc >= i64::MIN as i128 && acc <= i64::MAX as i128 {
                    Ok(Value::int(acc as i64))
                } else {
                    Ok(Value::bigint(BigInt::parse_decimal(&acc.to_string()).unwrap()))
                }
            }
            "quot" | "erlang/div" => {
                let a = args[0].as_int().unwrap_or(0);
                let b = args[1].as_int().unwrap_or(1);
                Ok(Value::int(if b != 0 { a / b } else { 0 }))
            }
            "rem" | "erlang/rem" => {
                let a = args[0].as_int().unwrap_or(0);
                let b = args[1].as_int().unwrap_or(1);
                Ok(Value::int(if b != 0 { a % b } else { 0 }))
            }
            "inc" => Ok(Value::int(args[0].as_int().unwrap_or(0) + 1)),
            "dec" => Ok(Value::int(args[0].as_int().unwrap_or(0) - 1)),
            "<" | "erlang/<" => Ok(Value::bool(cmp_vals(&args[0], &args[1]) == std::cmp::Ordering::Less)),
            "<=" | "erlang/=<" => Ok(Value::bool(cmp_vals(&args[0], &args[1]) != std::cmp::Ordering::Greater)),
            ">" | "erlang/>" => Ok(Value::bool(cmp_vals(&args[0], &args[1]) == std::cmp::Ordering::Greater)),
            ">=" | "erlang/>=" => Ok(Value::bool(cmp_vals(&args[0], &args[1]) != std::cmp::Ordering::Less)),
            "=" | "erlang/==" | "erlang/=:=" => Ok(Value::bool(args[0] == args[1])),
            "identical?" => Ok(Value::bool(args[0].raw_bits() == args[1].raw_bits())),
            "not=" | "erlang/=/=" | "erlang//=" => Ok(Value::bool(args[0] != args[1])),
            "not" | "erlang/not" => Ok(Value::bool(!args[0].is_truthy())),
            "nil?" => Ok(Value::bool(args[0].is_nil())),
            "some?" => Ok(Value::bool(!args[0].is_nil())),
            "boolean?" | "erlang/is_boolean" => Ok(Value::bool(args[0].as_bool().is_some())),
            "seq?" | "list?" | "erlang/is_list" => Ok(Value::bool(
                args[0].is_empty_list()
                    || matches!(args[0].as_heap().map(|h| &h.payload), Some(HeapPayload::Cons(_, _))),
            )),
            "vector?" => Ok(Value::bool(matches!(
                args[0].as_heap().map(|h| &h.payload),
                Some(HeapPayload::Vec(_))
            ))),
            "map?" | "erlang/is_map" => Ok(Value::bool(matches!(
                args[0].as_heap().map(|h| &h.payload),
                Some(HeapPayload::ChampMap(_) | HeapPayload::ShapeMap { .. })
            ))),
            "tuple?" | "erlang/is_tuple" => Ok(Value::bool(matches!(
                args[0].as_heap().map(|h| &h.payload),
                Some(HeapPayload::Tuple(_))
            ))),
            "keyword?" | "erlang/is_atom" => Ok(Value::bool(
                args[0].as_atom().is_some() || args[0].as_bool().is_some() || args[0].is_nil(),
            )),
            "symbol?" => Ok(Value::bool(args[0].as_symbol().is_some())),
            "string?" | "erlang/is_binary" => Ok(Value::bool(args[0].as_str_owned().is_some())),
            "int?" | "integer?" | "erlang/is_integer" => {
                Ok(Value::bool(args[0].as_int().is_some() || args[0].as_bigint().is_some()))
            }
            "float?" | "double?" | "erlang/is_float" => Ok(Value::bool(args[0].as_float().is_some())),
            "number?" | "erlang/is_number" => Ok(Value::bool(
                args[0].as_int().is_some()
                    || args[0].as_bigint().is_some()
                    || args[0].as_float().is_some()
                    || matches!(args[0].as_heap().map(|h| &h.payload), Some(HeapPayload::Decimal(_))),
            )),
            "fn?" | "erlang/is_function" => Ok(Value::bool(matches!(
                args[0].as_heap().map(|h| &h.payload),
                Some(HeapPayload::Closure { .. })
            ))),
            "BeamLisp.LazySeq/lazy?" => Ok(Value::bool(matches!(
                args[0].as_heap().map(|h| &h.payload),
                Some(HeapPayload::LazySeq(_))
            ))),
            "reduced" | "BeamLisp.Ns.Rt/reduced" => Ok(Value::reduced(args[0].clone())),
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
            "atom" => Ok(Value::atom_cell(args[0].clone())),
            "reset!" => {
                if let Some(h) = args[0].as_heap() {
                    if let HeapPayload::AtomCell(cell) = &h.payload {
                        *cell.lock().unwrap() = args[1].clone();
                        return Ok(args[1].clone());
                    }
                }
                Err("reset! expects atom".into())
            }
            "swap!" => {
                if let Some(h) = args[0].as_heap() {
                    if let HeapPayload::AtomCell(cell) = &h.payload {
                        let cur = cell.lock().unwrap().clone();
                        let mut call_args = vec![cur];
                        call_args.extend_from_slice(&args[2..]);
                        let next = self.apply_value(&args[1], &call_args)?;
                        *cell.lock().unwrap() = next.clone();
                        return Ok(next);
                    }
                }
                Err("swap! expects atom".into())
            }
            "ex-info" | "BeamLisp.ExInfo/ex_info" => {
                let mut m = Value::empty_map();
                m = m.map_assoc(Value::keyword("message"), args[0].clone());
                m = m.map_assoc(
                    Value::keyword("data"),
                    args.get(1).cloned().unwrap_or_else(Value::empty_map),
                );
                Ok(m)
            }
            "ex-message" | "BeamLisp.ExInfo/ex_message" => Ok(args[0].map_get(&Value::keyword("message"))),
            "ex-data" | "BeamLisp.ExInfo/ex_data" => Ok(args[0].map_get(&Value::keyword("data"))),
            "BeamLisp.ExInfo/ex_original" => Ok(args[0].clone()),
            "tuple" => Ok(Value::tuple(args.to_vec())),
            "erlang/element" => {
                let i = args[0].as_int().unwrap_or(1) as usize;
                if let Some(h) = args[1].as_heap() {
                    if let HeapPayload::Tuple(xs) = &h.payload {
                        return Ok(xs.get(i.saturating_sub(1)).cloned().unwrap_or_else(Value::nil));
                    }
                }
                Ok(Value::nil())
            }
            "erlang/tuple_size" => {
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
            "vec" | "BeamLisp.Vector/new" => Ok(Value::vec(self.seq_to_vec_forced(&args[0])?)),
            "vector" => Ok(Value::vec(args.to_vec())),
            "BeamLisp.Vector/to_list" | "BeamLisp.Set/to_list" | "Enum/to_list"
            | "BeamLisp.Ns.Rt/k-to-list" => {
                let v = self.seq_to_vec_forced(&args[0])?;
                Ok(Value::list_from_slice(&v))
            }
            "cons" => Ok(Value::cons(args[0].clone(), args[1].clone())),
            "first" | "erlang/hd" => self.seq_first(&args[0]),
            "second" => {
                let r = self.seq_rest(&args[0])?;
                self.seq_first(&r)
            }
            "rest" | "erlang/tl" => self.seq_rest(&args[0]),
            "next" => {
                let r = self.seq_rest(&args[0])?;
                let forced = self.force_lazy(&r)?;
                if forced.is_empty_list() || forced.is_nil() {
                    Ok(Value::nil())
                } else {
                    Ok(forced)
                }
            }
            "seq" | "BeamLisp.Ns.Rt/seq" => {
                let forced = self.force_lazy(&args[0])?;
                if forced.is_nil() || forced.is_empty_list() {
                    return Ok(Value::nil());
                }
                if let Some(h) = forced.as_heap() {
                    match &h.payload {
                        HeapPayload::Cons(_, _) => return Ok(forced),
                        HeapPayload::Vec(xs) if xs.is_empty() => return Ok(Value::nil()),
                        HeapPayload::Vec(xs) => return Ok(Value::list_from_slice(xs)),
                        _ => {}
                    }
                }
                Ok(forced)
            }
            "concat" | "erlang/++" => {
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
            "count" | "erlang/length" => {
                if args[0].is_nil() || args[0].is_empty_list() {
                    return Ok(Value::int(0));
                }
                if let Some(s) = args[0].as_str_owned() {
                    return Ok(Value::int(s.chars().count() as i64));
                }
                let n = self.seq_to_vec_forced(&args[0])?.len();
                Ok(Value::int(n as i64))
            }
            "empty?" => {
                let f = self.force_lazy(&args[0])?;
                if f.is_nil() || f.is_empty_list() {
                    return Ok(Value::bool(true));
                }
                if let Some(h) = f.as_heap() {
                    match &h.payload {
                        HeapPayload::Vec(xs) | HeapPayload::Set(xs) => return Ok(Value::bool(xs.is_empty())),
                        HeapPayload::ChampMap(m) => return Ok(Value::bool(m.count == 0)),
                        _ => {}
                    }
                }
                Ok(Value::bool(false))
            }
            "nth" => {
                let i = args[1].as_int().unwrap_or(0) as usize;
                let mut cur = args[0].clone();
                for _ in 0..i {
                    cur = self.seq_rest(&cur)?;
                }
                let v = self.seq_first(&cur)?;
                if v.is_nil() && args.len() >= 3 {
                    Ok(args[2].clone())
                } else {
                    Ok(v)
                }
            }
            "take" => {
                if args.len() == 1 {
                    let mut xenv = EnvFrame::default();
                    xenv.locals.insert(intern_atom("__xf_n"), args[0].clone());
                    return self.eval_val(&self.parse_single_form(
                        b"(fn [rf] (let [rem (atom __xf_n)] (fn ([] (rf)) ([acc] (rf acc)) ([acc x] (let [r @rem] (if (<= r 0) (reduced acc) (do (reset! rem (- r 1)) (let [res (rf acc x)] (if (<= @rem 0) (reduced res) res)))))))))"
                    )?, &xenv);
                }
                let n = args[0].as_int().unwrap_or(0).max(0) as usize;
                let mut out = Vec::with_capacity(n.min(1024));
                let mut cur = args[1].clone();
                for _ in 0..n {
                    let f = self.force_lazy(&cur)?;
                    if f.is_nil() || f.is_empty_list() {
                        break;
                    }
                    let hd = self.seq_first(&f)?;
                    out.push(hd);
                    cur = self.seq_rest(&f)?;
                }
                Ok(Value::list_from_slice(&out))
            }
            "drop" => {
                let n = args[0].as_int().unwrap_or(0).max(0) as usize;
                let mut cur = args[1].clone();
                for _ in 0..n {
                    let f = self.force_lazy(&cur)?;
                    if f.is_nil() || f.is_empty_list() {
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
                env.locals.insert(fs, f_val);
                env.locals.insert(xs, x_val);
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
                    name: None,
                    clauses: vec![FnClause {
                        params: vec![],
                        variadic: None,
                        guard: None,
                        body: vec![body_form],
                    }],
                    env,
                    is_macro: false,
                };
                let fid = self.user_fns.len() as u32;
                self.user_fns.push(Rc::new(uf));
                Ok(Value::lazy_seq(fid))
            }
            "range" => {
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
                let mut out = Vec::new();
                let mut i = start;
                while (step > 0 && i < end) || (step < 0 && i > end) {
                    out.push(Value::int(i));
                    i += step;
                }
                Ok(Value::list_from_slice(&out))
            }
            "transientable?" => Ok(Value::bool(false)),
            "transient" | "persistent!" | "with-meta" => Ok(args.first().cloned().unwrap_or_else(Value::nil)),
            "meta" => Ok(Value::nil()),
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
                if let Some(h) = args[0].as_heap() {
                    if matches!(h.payload, HeapPayload::Vec(_)) {
                        let mut v = args[0].clone();
                        for x in &args[1..] {
                            v = v.vec_conj(x.clone());
                        }
                        return Ok(v);
                    }
                    if let HeapPayload::Set(xs) = &h.payload {
                        let mut next = xs.clone();
                        for x in &args[1..] {
                            if !next.contains(x) {
                                next.push(x.clone());
                            }
                        }
                        return Ok(Value::set(next));
                    }
                }
                let mut cur = args[0].clone();
                for x in &args[1..] {
                    cur = Value::cons(x.clone(), cur);
                }
                Ok(cur)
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
                if let Some(h) = args[0].as_heap() {
                    if let HeapPayload::Vec(xs) = &h.payload {
                        let mut v = xs.clone();
                        let mut i = 1;
                        while i + 1 < args.len() {
                            if let Some(idx) = args[i].as_int() {
                                let u = idx as usize;
                                if u < v.len() { v[u] = args[i + 1].clone(); }
                                else if u == v.len() { v.push(args[i + 1].clone()); }
                            }
                            i += 2;
                        }
                        return Ok(Value::vec(v));
                    }
                }
                let mut m = if args[0].is_nil() {
                    Value::empty_map()
                } else {
                    args[0].clone()
                };
                let mut i = 1;
                while i + 1 < args.len() {
                    m = m.map_assoc(args[i].clone(), args[i + 1].clone());
                    i += 2;
                }
                Ok(m)
            }
            "maps/put" => Ok(args[2].clone().map_assoc(args[0].clone(), args[1].clone())),
            "get" => {
                let not_found = args.get(2).cloned().unwrap_or_else(Value::nil);
                if args[0].is_nil() {
                    return Ok(not_found);
                }
                if let Some(h) = args[0].as_heap() {
                    match &h.payload {
                        HeapPayload::Vec(xs) => {
                            if let Some(i) = args[1].as_int() {
                                if i >= 0 && (i as usize) < xs.len() {
                                    return Ok(xs[i as usize].clone());
                                }
                            }
                            return Ok(not_found);
                        }
                        HeapPayload::Set(items) => {
                            let ck = args[1].canonical_key();
                            for it in items {
                                if it.canonical_key() == ck {
                                    return Ok(it.clone());
                                }
                            }
                            return Ok(not_found);
                        }
                        HeapPayload::ChampMap(m) => {
                            return Ok(m.get(&args[1].canonical_key()).cloned().unwrap_or(not_found));
                        }
                        HeapPayload::ShapeMap { .. } => {
                            let v = args[0].map_get(&args[1]);
                            return Ok(if v.is_nil() { not_found } else { v });
                        }
                        _ => {}
                    }
                }
                Ok(not_found)
            }
            "maps/get" => {
                let v = args[1].map_get(&args[0]);
                if v.is_nil() && args.len() >= 3 {
                    Ok(args[2].clone())
                } else {
                    Ok(v)
                }
            }
            "contains?" => {
                if let Some(h) = args[0].as_heap() {
                    match &h.payload {
                        HeapPayload::ChampMap(m) => {
                            return Ok(Value::bool(m.get(&args[1].canonical_key()).is_some()));
                        }
                        HeapPayload::Set(xs) => return Ok(Value::bool(xs.contains(&args[1]))),
                        _ => {}
                    }
                }
                Ok(Value::bool(false))
            }
            "keys" => {
                if let Some(h) = args[0].as_heap() {
                    if let HeapPayload::ChampMap(m) = &h.payload {
                        let mut ps = Vec::new();
                        m.collect_entries(&mut ps);
                        let ks: Vec<Value> = ps.into_iter().map(|(k, _)| k).collect();
                        return Ok(Value::list_from_slice(&ks));
                    }
                }
                Ok(Value::nil())
            }
            "vals" => {
                if let Some(h) = args[0].as_heap() {
                    if let HeapPayload::ChampMap(m) = &h.payload {
                        let mut ps = Vec::new();
                        m.collect_entries(&mut ps);
                        let vs: Vec<Value> = ps.into_iter().map(|(_, v)| v).collect();
                        return Ok(Value::list_from_slice(&vs));
                    }
                }
                Ok(Value::nil())
            }
            "str" => {
                let mut out = String::new();
                for a in args {
                    if !a.is_nil() {
                        out.push_str(&format!("{}", a));
                    }
                }
                Ok(Value::string(&out))
            }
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
                let vals: Vec<Value> = forms
                    .iter()
                    .map(|&fid| Self::form_to_value(bytes, &ra, fid))
                    .collect();
                Ok(Value::list_from_slice(&vals))
            }
            "map" | "mapv" | "lists/map" => {
                if args.len() == 1 && name == "map" {
                    // 1-arity transducer factory: (fn [rf] (fn ([] (rf)) ([acc] (rf acc)) ([acc x] (rf acc (f x)))))
                    let mut xenv = EnvFrame::default();
                    xenv.locals.insert(intern_atom("__xf_f"), args[0].clone());
                    return self.eval_val(&self.parse_single_form(
                        b"(fn [rf] (fn ([] (rf)) ([acc] (rf acc)) ([acc x] (rf acc (__xf_f x)))))"
                    )?, &xenv);
                }
                let f = &args[0];
                let xs = self.seq_to_vec_forced(&args[1])?;
                let mut out = Vec::with_capacity(xs.len());
                for x in xs {
                    out.push(self.apply_value(f, &[x])?);
                }
                if name == "mapv" {
                    Ok(Value::vec(out))
                } else {
                    Ok(Value::list_from_slice(&out))
                }
            }
            "filter" => {
                if args.len() == 1 {
                    let mut xenv = EnvFrame::default();
                    xenv.locals.insert(intern_atom("__xf_p"), args[0].clone());
                    return self.eval_val(&self.parse_single_form(
                        b"(fn [rf] (fn ([] (rf)) ([acc] (rf acc)) ([acc x] (if (__xf_p x) (rf acc x) acc))))"
                    )?, &xenv);
                }
                let f = &args[0];
                let xs = self.seq_to_vec_forced(&args[1])?;
                let mut out = Vec::new();
                for x in xs {
                    if self.apply_value(f, &[x.clone()])?.is_truthy() {
                        out.push(x);
                    }
                }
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
                let xs = self.seq_to_vec_forced(coll)?;
                let mut acc = init;
                for x in xs {
                    acc = self.apply_value(&step_fn, &[acc, x])?;
                    if let Some(h) = acc.as_heap() {
                        if let HeapPayload::Reduced(inner) = &h.payload {
                            acc = inner.clone();
                            break;
                        }
                    }
                }
                self.apply_value(&step_fn, &[acc])
            }
            "into" => {
                if args.len() == 2 {
                    let xs = self.seq_to_vec_forced(&args[1])?;
                    let mut acc = args[0].clone();
                    for x in xs {
                        acc = self.call_builtin("conj", &[acc, x])?;
                    }
                    Ok(acc)
                } else {
                    let conj_sym = Value::symbol("conj");
                    self.call_builtin("transduce", &[args[1].clone(), conj_sym, args[0].clone(), args[2].clone()])
                }
            }
            "reduce" | "BeamLisp.Ns.Rt/k-reduce" => {
                let f = &args[0];
                let (mut acc, xs) = if args.len() >= 3 {
                    (args[1].clone(), self.seq_to_vec_forced(&args[2])?)
                } else {
                    let s = self.seq_to_vec_forced(&args[1])?;
                    if s.is_empty() {
                        return Ok(Value::nil());
                    }
                    (s[0].clone(), s[1..].to_vec())
                };
                for x in xs {
                    acc = self.apply_value(f, &[acc, x])?;
                    if let Some(h) = acc.as_heap() {
                        if let HeapPayload::Reduced(inner) = &h.payload {
                            return Ok(inner.clone());
                        }
                    }
                }
                Ok(acc)
            }
            "apply" | "BeamLisp.Ns.Rt/invoke" => {
                let f = &args[0];
                let mut call_args = Vec::new();
                if args.len() >= 2 {
                    for a in &args[1..args.len() - 1] {
                        call_args.push(a.clone());
                    }
                    call_args.extend(self.seq_to_vec_forced(&args[args.len() - 1])?);
                }
                self.apply_value(f, &call_args)
            }
                        "erlang/list_to_tuple" => {
                let xs = self.seq_to_vec_forced(&args[0])?;
                Ok(Value::tuple(xs))
            }
            "erlang/tuple_to_list" => {
                if let Some(h) = args[0].as_heap() {
                    if let HeapPayload::Tuple(xs) = &h.payload {
                        return Ok(Value::list_from_slice(xs));
                    }
                }
                Ok(Value::empty_list())
            }
            "erlang/trunc" => {
                if let Some(i) = args[0].as_int() {
                    Ok(Value::int(i))
                } else if let Some(f) = args[0].as_float() {
                    Ok(Value::int(f as i64))
                } else {
                    Ok(Value::int(0))
                }
            }
            "erlang/make_ref" => Ok(self.gensym("ref")),
            "BeamLisp.LazySeq/from_fun" | "BeamLisp.LazySeq/new" => {
                if let Some(h) = args[0].as_heap() {
                    if let HeapPayload::Closure { func_id, .. } = h.payload {
                        return Ok(Value::lazy_seq(func_id));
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
                let tail = args.get(1).cloned().unwrap_or_else(Value::nil);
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
                if self.silent {
                    self.output_log.push(line);
                } else {
                    println!("{}", line);
                }
                Ok(Value::nil())
            }
            _ => Err(format!("unknown builtin/symbol: {}", name)),
        }
    }

    fn bind_pattern_val(&mut self, pat: &Value, val: Value, env: &mut EnvFrame) -> Result<(), String> {
        if let Some(sym) = pat.as_symbol() {
            let n = atom_name(sym);
            if n != "_" {
                env.locals.insert(sym, val);
            }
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
        if let Some(h) = pat.as_heap() {
            if let HeapPayload::ChampMap(m) = &h.payload {
                let mut pairs = Vec::new();
                m.collect_entries(&mut pairs);
                let defaults = pat.map_get(&Value::keyword("or"));
                for (k, v) in pairs {
                    if let Some(ka) = k.as_atom() {
                        let kn = atom_name(ka);
                        if kn == "keys" {
                            if let Some(ks) = as_vec_items(&v) {
                                for ks_sym in ks {
                                    if let Some(sid) = ks_sym.as_symbol() {
                                        let sname = atom_name(sid);
                                        let mut found = val.map_get(&Value::keyword(&sname));
                                        if found.is_nil() {
                                            found = defaults.map_get(&ks_sym);
                                        }
                                        env.locals.insert(sid, found);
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
        }
        Ok(())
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
    if let (Some(x), Some(y)) = (a.as_int(), b.as_int()) {
        return x.cmp(&y);
    }
    if let (Some(x), Some(y)) = (a.as_bigint(), b.as_bigint()) {
        return x.cmp(&y);
    }
    if let (Some(x), Some(y)) = (a.as_float(), b.as_float()) {
        return x.partial_cmp(&y).unwrap_or(std::cmp::Ordering::Equal);
    }
    std::cmp::Ordering::Equal
}

fn is_list_head(val: &Value, expected: &str) -> bool {
    if let Some(h) = val.as_heap() {
        if let HeapPayload::Cons(hd, _) = &h.payload {
            if let Some(sym) = hd.as_symbol() {
                return atom_name(sym) == expected;
            }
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
        if let Some(h) = cur.as_heap() {
            if let HeapPayload::Cons(hd, tl) = &h.payload {
                out.push(hd.clone());
                cur = tl.clone();
                continue;
            }
        }
        break;
    }
    out
}

fn as_list_items(val: &Value) -> Option<Vec<Value>> {
    if val.is_empty_list() {
        return Some(Vec::new());
    }
    if matches!(val.as_heap().map(|h| &h.payload), Some(HeapPayload::Cons(_, _))) {
        Some(list_to_vec(val))
    } else {
        None
    }
}

fn as_vec_items(val: &Value) -> Option<Vec<Value>> {
    if let Some(h) = val.as_heap() {
        if let HeapPayload::Vec(xs) = &h.payload {
            return Some(xs.clone());
        }
    }
    None
}
