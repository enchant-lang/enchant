//! Horizon 1 (Phase 1.5) & Horizon 3: Live Macro Evaluator + Self-Hosted Enchant Runtime.
//!
//! Operates directly over 8-byte NaN-boxed `Value`s (including unboxed symbols,
//! keywords, i48 ints, 32-way CHAMP maps with Perceus FBIP, and vectors):
//!   - Compiles & executes arbitrary user `(defmacro name [params] body)` forms at
//!     compile time with hygienic auto-gensym (`foo#`) and syntax-quote (` ~ ~@).
//!   - Converts between flat `ReaderArena` forms and `Value`s on demand so user
//!     macros expand directly into flat `bl-ANF` for ALL 5 execution targets!
//!   - Powers the Horizon 3 self-hosted `.ec` compiler fixpoint (Stage 1 -> Stage 2 -> Stage 3).

use crate::reader::{FormId, FormKind, Reader, ReaderArena, Span};
use crate::value::{atom_name, intern_atom, AtomId, HeapPayload, Value};
use std::collections::HashMap;
use std::rc::Rc;

#[derive(Clone)]
pub struct UserFn {
    pub params: Vec<AtomId>,
    pub variadic: Option<AtomId>,
    pub body: Vec<Value>,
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
}

pub struct EvalRuntime {
    pub globals: HashMap<AtomId, Value>,
    pub user_fns: Vec<Rc<UserFn>>,
    pub macros: HashMap<AtomId, usize>,
    pub gensym_id: u64,
    pub macro_expansions: usize,
    pub output_log: Vec<String>,
    pub silent: bool,
}

impl EvalRuntime {
    pub fn new(silent: bool) -> Self {
        Self {
            globals: HashMap::with_capacity(256),
            user_fns: Vec::with_capacity(128),
            macros: HashMap::with_capacity(64),
            gensym_id: 0,
            macro_expansions: 0,
            output_log: Vec::new(),
            silent,
        }
    }

    pub fn gensym(&mut self, prefix: &str) -> Value {
        self.gensym_id += 1;
        Value::symbol(&format!("{}__{}__auto", prefix, self.gensym_id))
    }

    /// Convert a flat ReaderArena form into an 8-byte NaN-boxed Value for macro execution.
    pub fn form_to_value(src: &[u8], arena: &ReaderArena, fid: FormId) -> Value {
        match arena.forms[fid.0 as usize] {
            FormKind::Meta { target, .. } => Self::form_to_value(src, arena, target),
            FormKind::Nil => Value::nil(),
            FormKind::Bool(b) => Value::bool(b),
            FormKind::Int(n) => Value::int(n),
            FormKind::Float(f) => Value::float(f),
            FormKind::Char(c) => Value::int(c as i64),
            FormKind::Str(r) | FormKind::Regex(r) | FormKind::BigNum(r) => {
                Value::string(arena.slice_str(src, r))
            }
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
                Value::vec(items)
            }
            FormKind::Tagged { payload, .. } => Self::form_to_value(src, arena, payload),
        }
    }

    /// Convert an expanded Value back into a flat ReaderArena form (preserving source span).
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

    /// Expand all user `(defmacro ...)` definitions and macro call sites in `top_forms`,
    /// returning expanded `FormId`s inside `arena` ready for flat `bl-ANF` compilation!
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
                // Register user macro in live Tier-0 evaluator!
                self.eval_val(&val, &env)?;
                continue;
            }
            // Also register helper `defn`s if they might be called by subsequent macros
            if is_list_head(&val, "defn") || is_list_head(&val, "defn-") || is_list_head(&val, "def")
            {
                let expanded = self.macroexpand_all(&val)?;
                // Register compile-time availability if self-contained (best-effort)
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
        // Don't expand inside quote
        if is_list_head(val, "quote") {
            return Ok(val.clone());
        }
        let mut cur = val.clone();
        loop {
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
        // Recursively expand subforms
        if let Some(items) = as_list_items(&cur) {
            if !items.is_empty() && !is_list_head(&cur, "quote") {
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

    /// Evaluate a full Enchant source string (plain `.ec` or extracted `.ec.org`).
    pub fn eval_source(&mut self, src: &[u8]) -> Result<Value, String> {
        let mut arena = ReaderArena::new();
        let forms = Reader::read_all(src, &mut arena).map_err(|e| e.msg)?;
        let env = EnvFrame::default();
        let mut last = Value::nil();
        for fid in forms {
            let v = Self::form_to_value(src, &arena, fid);
            let exp = self.macroexpand_all(&v)?;
            last = self.eval_val(&exp, &env)?;
        }
        Ok(last)
    }

    pub fn eval_val(&mut self, form: &Value, env: &EnvFrame) -> Result<Value, String> {
        match self.eval_flow(form, env)? {
            EvalFlow::Val(v) => Ok(v),
            EvalFlow::Recur(_) => Err("recur outside loop/fn".into()),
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
            // Builtin symbols evaluate to themselves so they can be passed as higher-order args (e.g. `(map inc xs)` / `(reduce + 0 xs)`)
            return Ok(EvalFlow::Val(form.clone()));
        }
        if let Some(h) = form.as_heap() {
            match &h.payload {
                HeapPayload::Vec(xs) => {
                    let mut out = Vec::with_capacity(xs.len());
                    for x in xs {
                        out.push(self.eval_val(x, env)?);
                    }
                    return Ok(EvalFlow::Val(Value::vec(out)));
                }
                HeapPayload::ChampMap(node) => {
                    let mut pairs = Vec::new();
                    node.collect_entries(&mut pairs);
                    let mut m = Value::empty_map();
                    for (k, v) in pairs {
                        let ek = self.eval_val(&k, env)?;
                        let ev = self.eval_val(&v, env)?;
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
                "ns" | "comment" | "declare" => return Ok(EvalFlow::Val(Value::nil())),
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
                    let t = self.eval_val(args.first().ok_or("if missing test")?, env)?;
                    if t.is_truthy() {
                        return self.eval_flow(args.get(1).ok_or("if missing then")?, env);
                    } else if let Some(el) = args.get(2) {
                        return self.eval_flow(el, env);
                    } else {
                        return Ok(EvalFlow::Val(Value::nil()));
                    }
                }
                "when" => {
                    let t = self.eval_val(args.first().ok_or("when missing test")?, env)?;
                    if t.is_truthy() {
                        return self.eval_do(&args[1..], env);
                    }
                    return Ok(EvalFlow::Val(Value::nil()));
                }
                "when-not" => {
                    let t = self.eval_val(args.first().ok_or("when-not missing test")?, env)?;
                    if !t.is_truthy() {
                        return self.eval_do(&args[1..], env);
                    }
                    return Ok(EvalFlow::Val(Value::nil()));
                }
                "and" => {
                    let mut last = Value::bool(true);
                    for a in args {
                        last = self.eval_val(a, env)?;
                        if !last.is_truthy() {
                            return Ok(EvalFlow::Val(last));
                        }
                    }
                    return Ok(EvalFlow::Val(last));
                }
                "or" => {
                    let mut last = Value::nil();
                    for a in args {
                        last = self.eval_val(a, env)?;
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
                        if is_else || self.eval_val(&args[i], env)?.is_truthy() {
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
                    let subj = self.eval_val(&args[0], env)?;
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
                            let v = self.eval_val(&bvec[i + 1], &next_env)?;
                            bind_pattern_val(&bvec[i], v, &mut next_env);
                            i += 2;
                        }
                    }
                    return self.eval_do(&args[1..], &next_env);
                }
                "if-let" | "when-let" => {
                    let is_if = head == "if-let";
                    if let Some(bvec) = as_vec_items(&args[0]) {
                        if bvec.len() >= 2 {
                            let v = self.eval_val(&bvec[1], env)?;
                            if v.is_truthy() {
                                let mut next_env = env.clone();
                                bind_pattern_val(&bvec[0], v, &mut next_env);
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
                            let v = self.eval_val(&bvec[i + 1], &next_env)?;
                            bind_pattern_val(&bvec[i], v, &mut next_env);
                            bind_pats.push(bvec[i].clone());
                            i += 2;
                        }
                    }
                    loop {
                        match self.eval_do(&args[1..], &next_env)? {
                            EvalFlow::Val(v) => return Ok(EvalFlow::Val(v)),
                            EvalFlow::Recur(new_vals) => {
                                for (pat, nv) in bind_pats.iter().zip(new_vals.into_iter()) {
                                    bind_pattern_val(pat, nv, &mut next_env);
                                }
                            }
                        }
                    }
                }
                "recur" => {
                    let mut rvals = Vec::with_capacity(args.len());
                    for a in args {
                        rvals.push(self.eval_val(a, env)?);
                    }
                    return Ok(EvalFlow::Recur(rvals));
                }
                "fn" | "fn*" => {
                    let uf = self.make_user_fn(args, env, false)?;
                    let idx = self.user_fns.len();
                    self.user_fns.push(Rc::new(uf));
                    return Ok(EvalFlow::Val(Value::closure(idx as u32, 0, vec![])));
                }
                "def" => {
                    let n = args[0].as_symbol().ok_or("def expects symbol")?;
                    let v = if args.len() >= 3 {
                        self.eval_val(&args[2], env)?
                    } else if args.len() == 2 {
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
                    let uf = self.make_user_fn(&args[idx..], env, is_macro)?;
                    let fid = self.user_fns.len();
                    self.user_fns.push(Rc::new(uf));
                    let clos = Value::closure(fid as u32, 0, vec![]);
                    self.globals.insert(n, clos.clone());
                    if is_macro {
                        self.macros.insert(n, fid);
                    }
                    return Ok(EvalFlow::Val(clos));
                }
                _ => {
                    // Check if user macro called directly during eval
                    if let Some(&mid) = self.macros.get(&sym) {
                        let mf = Rc::clone(&self.user_fns[mid]);
                        self.macro_expansions += 1;
                        let expanded = self.call_user_fn(&mf, args)?;
                        return self.eval_flow(&expanded, env);
                    }
                }
            }
        }

        // Regular call: evaluate callee & args
        let callee = self.eval_val(&items[0], env)?;
        let mut eval_args = Vec::with_capacity(args.len());
        for a in args {
            eval_args.push(self.eval_val(a, env)?);
        }
        let v = self.apply_value(&callee, &eval_args)?;
        Ok(EvalFlow::Val(v))
    }

    fn eval_do(&mut self, forms: &[Value], env: &EnvFrame) -> Result<EvalFlow, String> {
        if forms.is_empty() {
            return Ok(EvalFlow::Val(Value::nil()));
        }
        for f in &forms[..forms.len() - 1] {
            let _ = self.eval_val(f, env)?;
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
                        out.extend(seq_to_vec(&spliced));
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
                        out.extend(seq_to_vec(&spliced));
                        continue;
                    }
                }
                out.push(self.eval_syntax_quote(item, env, auto_map)?);
            }
            return Ok(Value::vec(out));
        }
        Ok(form.clone())
    }

    fn make_user_fn(&self, args: &[Value], env: &EnvFrame, is_macro: bool) -> Result<UserFn, String> {
        let mut idx = 0;
        if idx < args.len() && args[idx].as_symbol().is_some() {
            idx += 1;
        }
        let pvec = as_vec_items(args.get(idx).ok_or("fn missing params")?)
            .ok_or("fn params must be a vector")?;
        let mut params = Vec::new();
        let mut variadic = None;
        let mut i = 0;
        while i < pvec.len() {
            if let Some(s) = pvec[i].as_symbol() {
                if atom_name(s) == "&" && i + 1 < pvec.len() {
                    variadic = pvec[i + 1].as_symbol();
                    break;
                }
                params.push(s);
            }
            i += 1;
        }
        Ok(UserFn {
            params,
            variadic,
            body: args[idx + 1..].to_vec(),
            env: env.clone(),
            is_macro,
        })
    }

    pub fn call_user_fn(&mut self, uf: &UserFn, args: &[Value]) -> Result<Value, String> {
        let mut frame = uf.env.clone();
        for (i, &p) in uf.params.iter().enumerate() {
            frame
                .locals
                .insert(p, args.get(i).cloned().unwrap_or_else(Value::nil));
        }
        if let Some(vp) = uf.variadic {
            let rest = if args.len() > uf.params.len() {
                Value::list_from_slice(&args[uf.params.len()..])
            } else {
                Value::empty_list()
            };
            frame.locals.insert(vp, rest);
        }
        loop {
            match self.eval_do(&uf.body, &frame)? {
                EvalFlow::Val(v) => return Ok(v),
                EvalFlow::Recur(new_vals) => {
                    for (i, &p) in uf.params.iter().enumerate() {
                        frame
                            .locals
                            .insert(p, new_vals.get(i).cloned().unwrap_or_else(Value::nil));
                    }
                }
            }
        }
    }

    pub fn apply_value(&mut self, callee: &Value, args: &[Value]) -> Result<Value, String> {
        if let Some(h) = callee.as_heap() {
            if let HeapPayload::Closure { func_id, .. } = h.payload {
                let uf = Rc::clone(&self.user_fns[func_id as usize]);
                return self.call_user_fn(&uf, args);
            }
            if matches!(h.payload, HeapPayload::ChampMap(_) | HeapPayload::ShapeMap { .. }) {
                if let Some(k) = args.first() {
                    let v = callee.map_get(k);
                    if v.is_nil() && args.len() >= 2 {
                        return Ok(args[1].clone());
                    }
                    return Ok(v);
                }
            }
        }
        if callee.as_atom().is_some() {
            // Keyword invocation `(:k map [default])`
            if let Some(m) = args.first() {
                let v = m.map_get(callee);
                if v.is_nil() && args.len() >= 2 {
                    return Ok(args[1].clone());
                }
                return Ok(v);
            }
        }
        if let Some(sym) = callee.as_symbol() {
            return self.call_builtin(&atom_name(sym), args);
        }
        Err(format!("not callable: {}", callee))
    }

    fn call_builtin(&mut self, name: &str, args: &[Value]) -> Result<Value, String> {
        match name {
            "+" => Ok(Value::int(args.iter().map(|a| a.as_int().unwrap_or(0)).sum())),
            "-" => {
                if args.len() == 1 {
                    Ok(Value::int(-args[0].as_int().unwrap_or(0)))
                } else {
                    let mut acc = args.first().and_then(|v| v.as_int()).unwrap_or(0);
                    for a in &args[1..] {
                        acc -= a.as_int().unwrap_or(0);
                    }
                    Ok(Value::int(acc))
                }
            }
            "*" => Ok(Value::int(
                args.iter().map(|a| a.as_int().unwrap_or(1)).product(),
            )),
            "quot" => {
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
            "<" => Ok(Value::bool(args[0].as_int().unwrap_or(0) < args[1].as_int().unwrap_or(0))),
            "<=" => Ok(Value::bool(args[0].as_int().unwrap_or(0) <= args[1].as_int().unwrap_or(0))),
            ">" => Ok(Value::bool(args[0].as_int().unwrap_or(0) > args[1].as_int().unwrap_or(0))),
            ">=" => Ok(Value::bool(args[0].as_int().unwrap_or(0) >= args[1].as_int().unwrap_or(0))),
            "=" => Ok(Value::bool(args[0] == args[1])),
            "not=" => Ok(Value::bool(args[0] != args[1])),
            "not" => Ok(Value::bool(!args[0].is_truthy())),
            "nil?" => Ok(Value::bool(args[0].is_nil())),
            "some?" => Ok(Value::bool(!args[0].is_nil())),
            "list?" => Ok(Value::bool(
                args[0].is_empty_list()
                    || matches!(args[0].as_heap().map(|h| &h.payload), Some(HeapPayload::Cons(_, _))),
            )),
            "vector?" => Ok(Value::bool(matches!(
                args[0].as_heap().map(|h| &h.payload),
                Some(HeapPayload::Vec(_))
            ))),
            "map?" => Ok(Value::bool(matches!(
                args[0].as_heap().map(|h| &h.payload),
                Some(HeapPayload::ChampMap(_) | HeapPayload::ShapeMap { .. })
            ))),
            "keyword?" => Ok(Value::bool(args[0].as_atom().is_some())),
            "symbol?" => Ok(Value::bool(args[0].as_symbol().is_some())),
            "string?" => Ok(Value::bool(args[0].as_str_owned().is_some())),
            "int?" | "integer?" | "number?" => {
                Ok(Value::bool(args[0].as_int().is_some() || args[0].as_float().is_some()))
            }
            "list" => Ok(Value::list_from_slice(args)),
            "vec" => Ok(Value::vec(seq_to_vec(&args[0]))),
            "vector" => Ok(Value::vec(args.to_vec())),
            "cons" => Ok(Value::cons(args[0].clone(), args[1].clone())),
            "first" | "erlang/hd" => {
                let s = seq_to_vec(&args[0]);
                Ok(s.first().cloned().unwrap_or_else(Value::nil))
            }
            "second" => {
                let s = seq_to_vec(&args[0]);
                Ok(s.get(1).cloned().unwrap_or_else(Value::nil))
            }
            "rest" | "erlang/tl" => {
                let s = seq_to_vec(&args[0]);
                if s.len() <= 1 {
                    Ok(Value::empty_list())
                } else {
                    Ok(Value::list_from_slice(&s[1..]))
                }
            }
            "next" => {
                let s = seq_to_vec(&args[0]);
                if s.len() <= 1 {
                    Ok(Value::nil())
                } else {
                    Ok(Value::list_from_slice(&s[1..]))
                }
            }
            "concat" => {
                let mut out = Vec::new();
                for a in args {
                    out.extend(seq_to_vec(a));
                }
                Ok(Value::list_from_slice(&out))
            }
            "reverse" => {
                let mut s = seq_to_vec(&args[0]);
                s.reverse();
                Ok(Value::list_from_slice(&s))
            }
            "count" => {
                let n = if args[0].is_nil() || args[0].is_empty_list() {
                    0
                } else if let Some(s) = args[0].as_str_owned() {
                    s.chars().count()
                } else if let Some(h) = args[0].as_heap() {
                    match &h.payload {
                        HeapPayload::Vec(xs) => xs.len(),
                        HeapPayload::ChampMap(m) => m.count,
                        HeapPayload::ShapeMap { values, .. } => values.len(),
                        HeapPayload::Cons(_, _) => list_to_vec(&args[0]).len(),
                        _ => 0,
                    }
                } else {
                    0
                };
                Ok(Value::int(n as i64))
            }
            "empty?" => Ok(Value::bool(seq_to_vec(&args[0]).is_empty())),
            "nth" => {
                let s = seq_to_vec(&args[0]);
                let i = args[1].as_int().unwrap_or(0) as usize;
                Ok(s.get(i).cloned().unwrap_or_else(Value::nil))
            }
            "conj" => {
                if let Some(h) = args[0].as_heap() {
                    if matches!(h.payload, HeapPayload::Vec(_)) {
                        let mut v = args[0].clone();
                        for x in &args[1..] {
                            v = v.vec_conj(x.clone());
                        }
                        return Ok(v);
                    }
                }
                let mut cur = args[0].clone();
                for x in &args[1..] {
                    cur = Value::cons(x.clone(), cur);
                }
                Ok(cur)
            }
            "assoc" => {
                let mut m = args[0].clone();
                let mut i = 1;
                while i + 1 < args.len() {
                    m = m.map_assoc(args[i].clone(), args[i + 1].clone());
                    i += 2;
                }
                Ok(m)
            }
            "get" => {
                let v = args[0].map_get(&args[1]);
                if v.is_nil() && args.len() >= 3 {
                    Ok(args[2].clone())
                } else {
                    Ok(v)
                }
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
            "string/join" => {
                let (sep, xs) = if args.len() == 2 {
                    (args[0].as_str_owned().unwrap_or_default(), seq_to_vec(&args[1]))
                } else {
                    (String::new(), seq_to_vec(&args[0]))
                };
                let parts: Vec<String> = xs.iter().map(|v| format!("{}", v)).collect();
                Ok(Value::string(&parts.join(&sep)))
            }
            "string/replace" => {
                let s = args[0].as_str_owned().unwrap_or_default();
                let from = args[1].as_str_owned().unwrap_or_default();
                let to = args[2].as_str_owned().unwrap_or_default();
                Ok(Value::string(&s.replace(&from, &to)))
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
            "map" | "mapv" => {
                let f = &args[0];
                let xs = seq_to_vec(&args[1]);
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
                let f = &args[0];
                let xs = seq_to_vec(&args[1]);
                let mut out = Vec::new();
                for x in xs {
                    if self.apply_value(f, &[x.clone()])?.is_truthy() {
                        out.push(x);
                    }
                }
                Ok(Value::list_from_slice(&out))
            }
            "reduce" => {
                let f = &args[0];
                let (mut acc, xs) = if args.len() == 3 {
                    (args[1].clone(), seq_to_vec(&args[2]))
                } else {
                    let s = seq_to_vec(&args[1]);
                    if s.is_empty() {
                        return Ok(Value::nil());
                    }
                    (s[0].clone(), s[1..].to_vec())
                };
                for x in xs {
                    acc = self.apply_value(f, &[acc, x])?;
                }
                Ok(acc)
            }
            "apply" => {
                let f = &args[0];
                let mut call_args = Vec::new();
                if args.len() >= 2 {
                    for a in &args[1..args.len() - 1] {
                        call_args.push(a.clone());
                    }
                    call_args.extend(seq_to_vec(&args[args.len() - 1]));
                }
                self.apply_value(f, &call_args)
            }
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
            _ => Err(format!("unknown builtin/symbol in macro evaluator: {}", name)),
        }
    }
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

fn seq_to_vec(val: &Value) -> Vec<Value> {
    if val.is_nil() || val.is_empty_list() {
        return Vec::new();
    }
    if let Some(h) = val.as_heap() {
        match &h.payload {
            HeapPayload::Cons(_, _) => return list_to_vec(val),
            HeapPayload::Vec(xs) => return xs.clone(),
            _ => {}
        }
    }
    Vec::new()
}

fn bind_pattern_val(pat: &Value, val: Value, env: &mut EnvFrame) {
    if let Some(sym) = pat.as_symbol() {
        env.locals.insert(sym, val);
    } else if let Some(pvec) = as_vec_items(pat) {
        let items = seq_to_vec(&val);
        for (i, p) in pvec.iter().enumerate() {
            if let Some(s) = p.as_symbol() {
                if atom_name(s) == "&" && i + 1 < pvec.len() {
                    let rest = if i < items.len() {
                        Value::list_from_slice(&items[i..])
                    } else {
                        Value::empty_list()
                    };
                    bind_pattern_val(&pvec[i + 1], rest, env);
                    break;
                }
            }
            let elem = items.get(i).cloned().unwrap_or_else(Value::nil);
            bind_pattern_val(p, elem, env);
        }
    }
}

pub fn intern_sym_val(name: &str) -> AtomId {
    intern_atom(name)
}
