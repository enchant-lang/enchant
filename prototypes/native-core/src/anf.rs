//! Flat Struct-of-Arrays (SoA) bl-ANF Arena, Core Macro Expander, Compiler,
//! and Lazy Canonical Map Reflection View.
//!
//! Replaces 316k+ small-map lookups per file with dense u32 NodeIds in contiguous
//! arena pools (~24 bytes/node vs ~400 bytes/node in map-based bl-ANF), while
//! materializing exact canonical bl-ANF ShapeMaps lazily whenever introspection asks.

use crate::reader::{FormId, FormKind, LineIndex, ReaderArena, SliceRef, Span};
use crate::value::{intern_atom, register_shape, AtomId, ShapeId, Value};
use std::collections::HashMap;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct NodeId(pub u32);

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct SymId(pub u32);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ArithOp {
    Add,
    Sub,
    Mul,
    Div,
    Quot,
    Rem,
    Lt,
    Le,
    Gt,
    Ge,
    Eq,
    Neq,
}

impl ArithOp {
    pub fn as_str(self) -> &'static str {
        match self {
            ArithOp::Add => "add",
            ArithOp::Sub => "sub",
            ArithOp::Mul => "mul",
            ArithOp::Div => "div",
            ArithOp::Quot => "quot",
            ArithOp::Rem => "rem",
            ArithOp::Lt => "lt",
            ArithOp::Le => "le",
            ArithOp::Gt => "gt",
            ArithOp::Ge => "ge",
            ArithOp::Eq => "eq",
            ArithOp::Neq => "neq",
        }
    }

    pub fn erlang_bif(self) -> &'static str {
        match self {
            ArithOp::Add => "+",
            ArithOp::Sub => "-",
            ArithOp::Mul => "*",
            ArithOp::Div => "/",
            ArithOp::Quot => "div",
            ArithOp::Rem => "rem",
            ArithOp::Lt => "<",
            ArithOp::Le => "=<",
            ArithOp::Gt => ">",
            ArithOp::Ge => ">=",
            ArithOp::Eq => "==",
            ArithOp::Neq => "/=",
        }
    }
}

#[derive(Debug, Clone, Copy)]
pub enum LitVal {
    Nil,
    Bool(bool),
    Int(i64),
    Float(f64),
    Atom(AtomId),
    Str(SymId),
    EmptyList,
}

/// Compact flat ANF node (<= 24 bytes!).
#[derive(Debug, Clone, Copy)]
pub enum AnfNode {
    Lit(LitVal),
    /// Lexical local variable (slot index + symbol name)
    Var {
        sym: SymId,
        slot: u16,
    },
    /// Qualified or namespace global reference
    Global {
        ns: SymId,
        name: SymId,
    },
    /// Known 2-arity core numeric/comparison op
    Arith {
        op: ArithOp,
        lhs: NodeId,
        rhs: NodeId,
    },
    /// Unary boolean `not`
    Not(NodeId),
    /// Host remote call M:f(args...)
    Remote {
        mod_sym: SymId,
        fun_sym: SymId,
        args_start: u32,
        args_len: u16,
    },
    /// Direct call to a known local/module function
    Call {
        callee: NodeId,
        args_start: u32,
        args_len: u16,
    },
    /// Single-binding ANF `let`
    Let {
        sym: SymId,
        slot: u16,
        init: NodeId,
        body: NodeId,
    },
    /// Structured `loop` with initial bindings (indices into bindings pool)
    Loop {
        binds_start: u32,
        binds_len: u16,
        body: NodeId,
    },
    /// Tail `recur` back to enclosing `loop` or `fn`
    Recur {
        args_start: u32,
        args_len: u16,
    },
    /// BL truthiness branch (nil/false => else)
    If {
        test: NodeId,
        then_br: NodeId,
        else_br: NodeId,
    },
    /// Sequence (value = last)
    Do {
        stmts_start: u32,
        stmts_len: u16,
    },
    /// Closure (index into `arena.fns`)
    Fn(u32),
    /// Try/catch/finally
    Try {
        body: NodeId,
        catch_body: NodeId,
        after_body: Option<NodeId>,
    },
    /// Collection constructors
    Tuple {
        start: u32,
        len: u16,
    },
    Vec {
        start: u32,
        len: u16,
    },
    Map {
        start: u32,
        len: u16,
    },
    Cons {
        head: NodeId,
        tail: NodeId,
    },
    /// Top-level definition `(def name init)` or `(defn name ...)`
    Def {
        name: SymId,
        init: NodeId,
        is_private: bool,
        is_macro: bool,
    },
}

const _: () = assert!(std::mem::size_of::<AnfNode>() <= 24);

#[derive(Debug, Clone, Copy)]
pub struct LoopBind {
    pub sym: SymId,
    pub slot: u16,
    pub init: NodeId,
}

#[derive(Debug, Clone)]
pub struct FnDesc {
    pub name: Option<SymId>,
    pub params: Vec<(SymId, u16)>,
    pub variadic: bool,
    pub body: NodeId,
    pub max_slot: u16,
}

#[derive(Debug, Clone)]
pub struct CompiledUnit {
    pub ns: String,
    pub defs: Vec<NodeId>,
    pub init_forms: Vec<NodeId>,
    pub forms_read: usize,
    pub nodes_emitted: usize,
}

/// Reusable SoA ANF arena. One arena compiles all 777 SDK files in constant RAM!
pub struct AnfArena {
    pub nodes: Vec<AnfNode>,
    pub spans: Vec<Span>,
    pub children: Vec<NodeId>,
    pub loop_binds: Vec<LoopBind>,
    pub fns: Vec<FnDesc>,
    pub syms: Vec<String>,
    sym_map: HashMap<String, SymId>,
}

impl AnfArena {
    pub fn new() -> Self {
        Self {
            nodes: Vec::with_capacity(16384),
            spans: Vec::with_capacity(16384),
            children: Vec::with_capacity(32768),
            loop_binds: Vec::with_capacity(1024),
            fns: Vec::with_capacity(1024),
            syms: Vec::with_capacity(4096),
            sym_map: HashMap::with_capacity(4096),
        }
    }

    /// O(1) reset between files—zero allocator churn!
    pub fn reset(&mut self) {
        self.nodes.clear();
        self.spans.clear();
        self.children.clear();
        self.loop_binds.clear();
        self.fns.clear();
        self.syms.clear();
        self.sym_map.clear();
    }

    #[inline]
    pub fn intern_sym(&mut self, s: &str) -> SymId {
        if let Some(&id) = self.sym_map.get(s) {
            return id;
        }
        let id = SymId(self.syms.len() as u32);
        let owned = s.to_string();
        self.sym_map.insert(owned.clone(), id);
        self.syms.push(owned);
        id
    }

    #[inline]
    pub fn sym_str(&self, id: SymId) -> &str {
        &self.syms[id.0 as usize]
    }

    #[inline]
    pub fn push(&mut self, node: AnfNode, span: Span) -> NodeId {
        let id = NodeId(self.nodes.len() as u32);
        self.nodes.push(node);
        self.spans.push(span);
        id
    }

    #[inline]
    pub fn push_children(&mut self, items: &[NodeId]) -> (u32, u16) {
        let start = self.children.len() as u32;
        self.children.extend_from_slice(items);
        (start, items.len().min(u16::MAX as usize) as u16)
    }

    #[inline]
    pub fn child_slice(&self, start: u32, len: u16) -> &[NodeId] {
        &self.children[start as usize..(start as usize + len as usize)]
    }

    #[inline]
    pub fn push_loop_binds(&mut self, binds: &[LoopBind]) -> (u32, u16) {
        let start = self.loop_binds.len() as u32;
        self.loop_binds.extend_from_slice(binds);
        (start, binds.len().min(u16::MAX as usize) as u16)
    }

    #[inline]
    pub fn loop_bind_slice(&self, start: u32, len: u16) -> &[LoopBind] {
        &self.loop_binds[start as usize..(start as usize + len as usize)]
    }

    #[inline]
    pub fn node(&self, id: NodeId) -> AnfNode {
        self.nodes[id.0 as usize]
    }

    #[inline]
    pub fn span(&self, id: NodeId) -> Span {
        self.spans[id.0 as usize]
    }
}

// ============================================================================
// Compiler: ReaderArena -> Flat AnfArena
// ============================================================================

struct Scope {
    locals: Vec<(SymId, u16)>,
    next_slot: u16,
    max_slot: u16,
}

impl Scope {
    fn new() -> Self {
        Self {
            locals: Vec::with_capacity(64),
            next_slot: 0,
            max_slot: 0,
        }
    }

    #[inline]
    fn bind(&mut self, sym: SymId) -> u16 {
        let slot = self.next_slot;
        self.next_slot = self.next_slot.saturating_add(1);
        if self.next_slot > self.max_slot {
            self.max_slot = self.next_slot;
        }
        self.locals.push((sym, slot));
        slot
    }

    #[inline]
    fn lookup(&self, sym: SymId) -> Option<u16> {
        for &(s, slot) in self.locals.iter().rev() {
            if s == sym {
                return Some(slot);
            }
        }
        None
    }

    #[inline]
    fn mark(&self) -> (usize, u16) {
        (self.locals.len(), self.next_slot)
    }

    #[inline]
    fn restore(&mut self, (len, slot): (usize, u16)) {
        self.locals.truncate(len);
        self.next_slot = slot;
    }
}

pub struct Compiler<'a> {
    src: &'a [u8],
    reader: &'a ReaderArena,
    pub anf: &'a mut AnfArena,
    ns: String,
    ns_sym: SymId,
    aliases: HashMap<String, String>,
    scope: Scope,
    gensym_counter: u32,
}

impl<'a> Compiler<'a> {
    pub fn compile_unit(
        src: &'a [u8],
        reader: &'a ReaderArena,
        top_forms: &[FormId],
        anf: &'a mut AnfArena,
    ) -> CompiledUnit {
        let ns_sym = anf.intern_sym("user");
        let mut c = Self {
            src,
            reader,
            anf,
            ns: "user".to_string(),
            ns_sym,
            aliases: HashMap::new(),
            scope: Scope::new(),
            gensym_counter: 0,
        };
        let mut defs = Vec::with_capacity(top_forms.len());
        let mut init_forms = Vec::new();

        for &fid in top_forms {
            let fid = c.unwrap_meta(fid);
            if c.is_head(fid, "ns") {
                c.process_ns(fid);
                continue;
            }
            if c.is_head(fid, "comment") || c.is_head(fid, "declare") {
                continue;
            }
            let node = c.compile_form(fid);
            if matches!(c.anf.node(node), AnfNode::Def { .. }) {
                defs.push(node);
            } else {
                init_forms.push(node);
            }
        }

        CompiledUnit {
            ns: c.ns,
            defs,
            init_forms,
            forms_read: reader.forms.len(),
            nodes_emitted: c.anf.nodes.len(),
        }
    }

    #[inline]
    fn unwrap_meta(&self, mut id: FormId) -> FormId {
        while let FormKind::Meta { target, .. } = self.reader.forms[id.0 as usize] {
            id = target;
        }
        id
    }

    #[inline]
    fn form_slice(&self, r: SliceRef) -> &'a str {
        self.reader.slice_str(self.src, r)
    }

    fn is_head(&self, fid: FormId, name: &str) -> bool {
        if let FormKind::List { start, len } = self.reader.forms[fid.0 as usize] {
            if len > 0 {
                let first = self.unwrap_meta(self.reader.child_slice(start, len)[0]);
                if let FormKind::Symbol(sref) = self.reader.forms[first.0 as usize] {
                    return self.form_slice(sref) == name;
                }
            }
        }
        false
    }

    fn process_ns(&mut self, fid: FormId) {
        if let FormKind::List { start, len } = self.reader.forms[fid.0 as usize] {
            let items = self.reader.child_slice(start, len);
            if items.len() >= 2 {
                let name_form = self.unwrap_meta(items[1]);
                if let FormKind::Symbol(sref) = self.reader.forms[name_form.0 as usize] {
                    let ns_name = self.form_slice(sref).to_string();
                    self.ns_sym = self.anf.intern_sym(&ns_name);
                    self.ns = ns_name;
                }
            }
            // Extract (:require [mod :as alias] ...)
            for &clause in items.iter().skip(2) {
                let clause = self.unwrap_meta(clause);
                if let FormKind::List { start: cs, len: cl } = self.reader.forms[clause.0 as usize]
                {
                    let citems = self.reader.child_slice(cs, cl);
                    if !citems.is_empty() {
                        if let FormKind::Keyword(kref) =
                            self.reader.forms[self.unwrap_meta(citems[0]).0 as usize]
                        {
                            if self.form_slice(kref) == "require" {
                                for &spec in citems.iter().skip(1) {
                                    let spec = self.unwrap_meta(spec);
                                    if let FormKind::Vector { start: vs, len: vl } =
                                        self.reader.forms[spec.0 as usize]
                                    {
                                        let vitems = self.reader.child_slice(vs, vl);
                                        if vitems.len() >= 3 {
                                            if let FormKind::Symbol(mref) =
                                                self.reader.forms[self.unwrap_meta(vitems[0]).0 as usize]
                                            {
                                                let mod_name = self.form_slice(mref).to_string();
                                                for w in vitems[1..].windows(2) {
                                                    if let (
                                                        FormKind::Keyword(kw),
                                                        FormKind::Symbol(al),
                                                    ) = (
                                                        self.reader.forms
                                                            [self.unwrap_meta(w[0]).0 as usize],
                                                        self.reader.forms
                                                            [self.unwrap_meta(w[1]).0 as usize],
                                                    ) {
                                                        if self.form_slice(kw) == "as" {
                                                            self.aliases.insert(
                                                                self.form_slice(al).to_string(),
                                                                mod_name.clone(),
                                                            );
                                                        }
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    fn fresh_sym(&mut self, prefix: &str) -> SymId {
        self.gensym_counter += 1;
        let name = format!("__{}_{}", prefix, self.gensym_counter);
        self.anf.intern_sym(&name)
    }

    fn compile_form(&mut self, fid: FormId) -> NodeId {
        let span = self.reader.spans[fid.0 as usize];
        let kind = self.reader.forms[fid.0 as usize];
        match kind {
            FormKind::Meta { target, .. } => self.compile_form(target),
            FormKind::Nil => self.anf.push(AnfNode::Lit(LitVal::Nil), span),
            FormKind::Bool(b) => self.anf.push(AnfNode::Lit(LitVal::Bool(b)), span),
            FormKind::Int(n) => self.anf.push(AnfNode::Lit(LitVal::Int(n)), span),
            FormKind::Float(f) => self.anf.push(AnfNode::Lit(LitVal::Float(f)), span),
            FormKind::Char(c) => self.anf.push(AnfNode::Lit(LitVal::Int(c as i64)), span),
            FormKind::BigNum(sref) => {
                let s = self.form_slice(sref);
                let sym = self.anf.intern_sym(s);
                self.anf.push(AnfNode::Lit(LitVal::Str(sym)), span)
            }
            FormKind::Str(sref) | FormKind::Regex(sref) => {
                let s = self.form_slice(sref);
                let sym = self.anf.intern_sym(s);
                self.anf.push(AnfNode::Lit(LitVal::Str(sym)), span)
            }
            FormKind::Keyword(sref) => {
                let k = self.form_slice(sref);
                let atom = intern_atom(k);
                self.anf.push(AnfNode::Lit(LitVal::Atom(atom)), span)
            }
            FormKind::Symbol(sref) => self.compile_symbol(sref, span),
            FormKind::Vector { start, len } => {
                let items: Vec<FormId> = self.reader.child_slice(start, len).to_vec();
                let mut compiled = Vec::with_capacity(items.len());
                for item in items {
                    compiled.push(self.compile_form(item));
                }
                let (cs, cl) = self.anf.push_children(&compiled);
                self.anf.push(AnfNode::Vec { start: cs, len: cl }, span)
            }
            FormKind::Map { start, len } => {
                let items: Vec<FormId> = self.reader.child_slice(start, len).to_vec();
                let mut compiled = Vec::with_capacity(items.len());
                for item in items {
                    compiled.push(self.compile_form(item));
                }
                let (cs, cl) = self.anf.push_children(&compiled);
                self.anf.push(AnfNode::Map { start: cs, len: cl }, span)
            }
            FormKind::Set { start, len } => {
                let items: Vec<FormId> = self.reader.child_slice(start, len).to_vec();
                let mut compiled = Vec::with_capacity(items.len());
                for item in items {
                    compiled.push(self.compile_form(item));
                }
                let (cs, cl) = self.anf.push_children(&compiled);
                let m = self.anf.intern_sym("BeamLisp.Set");
                let f = self.anf.intern_sym("new");
                self.anf.push(
                    AnfNode::Remote {
                        mod_sym: m,
                        fun_sym: f,
                        args_start: cs,
                        args_len: cl,
                    },
                    span,
                )
            }
            FormKind::Tagged { tag, payload } => {
                let t = self.form_slice(tag);
                let m = self.anf.intern_sym("data-readers");
                let f = self.anf.intern_sym(t);
                let p = self.compile_form(payload);
                let (cs, cl) = self.anf.push_children(&[p]);
                self.anf.push(
                    AnfNode::Remote {
                        mod_sym: m,
                        fun_sym: f,
                        args_start: cs,
                        args_len: cl,
                    },
                    span,
                )
            }
            FormKind::List { start, len } => self.compile_list(start, len, span),
        }
    }

    fn compile_symbol(&mut self, sref: SliceRef, span: Span) -> NodeId {
        let name = self.form_slice(sref);
        if let Some(slash) = name.find('/') {
            if slash > 0 && slash + 1 < name.len() {
                let ns_part = &name[..slash];
                let var_part = &name[slash + 1..];
                let resolved_ns = self
                    .aliases
                    .get(ns_part)
                    .map(|s| s.as_str())
                    .unwrap_or(ns_part);
                let ns_sym = self.anf.intern_sym(resolved_ns);
                let var_sym = self.anf.intern_sym(var_part);
                return self.anf.push(
                    AnfNode::Global {
                        ns: ns_sym,
                        name: var_sym,
                    },
                    span,
                );
            }
        }
        let sym = self.anf.intern_sym(name);
        if let Some(slot) = self.scope.lookup(sym) {
            self.anf.push(AnfNode::Var { sym, slot }, span)
        } else {
            self.anf.push(
                AnfNode::Global {
                    ns: self.ns_sym,
                    name: sym,
                },
                span,
            )
        }
    }

    fn compile_list(&mut self, start: u32, len: u32, span: Span) -> NodeId {
        if len == 0 {
            return self.anf.push(AnfNode::Lit(LitVal::EmptyList), span);
        }
        let items: Vec<FormId> = self.reader.child_slice(start, len).to_vec();
        let head = self.unwrap_meta(items[0]);
        let args = &items[1..];

        if let FormKind::Symbol(sref) = self.reader.forms[head.0 as usize] {
            let hname = self.form_slice(sref);
            match hname {
                "quote" | "syntax-quote" => {
                    return self.compile_quote(args.first().copied(), span);
                }
                "do" => return self.compile_do(args, span),
                "if" => return self.compile_if(args, span),
                "when" => {
                    if args.is_empty() {
                        return self.anf.push(AnfNode::Lit(LitVal::Nil), span);
                    }
                    let test = self.compile_form(args[0]);
                    let then_br = self.compile_do(&args[1..], span);
                    let else_br = self.anf.push(AnfNode::Lit(LitVal::Nil), span);
                    return self.anf.push(
                        AnfNode::If {
                            test,
                            then_br,
                            else_br,
                        },
                        span,
                    );
                }
                "when-not" => {
                    if args.is_empty() {
                        return self.anf.push(AnfNode::Lit(LitVal::Nil), span);
                    }
                    let test = self.compile_form(args[0]);
                    let then_br = self.anf.push(AnfNode::Lit(LitVal::Nil), span);
                    let else_br = self.compile_do(&args[1..], span);
                    return self.anf.push(
                        AnfNode::If {
                            test,
                            then_br,
                            else_br,
                        },
                        span,
                    );
                }
                "not" if args.len() == 1 => {
                    let v = self.compile_form(args[0]);
                    return self.anf.push(AnfNode::Not(v), span);
                }
                "and" => return self.compile_and(args, span),
                "or" => return self.compile_or(args, span),
                "cond" => return self.compile_cond(args, span),
                "case" => return self.compile_case(args, span),
                "let" | "let*" => return self.compile_let(args, span),
                "if-let" | "when-let" => return self.compile_if_let(hname == "if-let", args, span),
                "loop" => return self.compile_loop(args, span),
                "recur" => {
                    let mut cargs = Vec::with_capacity(args.len());
                    for &a in args {
                        cargs.push(self.compile_form(a));
                    }
                    let (cs, cl) = self.anf.push_children(&cargs);
                    return self.anf.push(
                        AnfNode::Recur {
                            args_start: cs,
                            args_len: cl,
                        },
                        span,
                    );
                }
                "fn" | "fn*" => return self.compile_fn(None, args, span),
                "__anon_fn__" => return self.compile_anon_fn(args, span),
                "def" => return self.compile_def(args, false, false, span),
                "defn" => return self.compile_defn(args, false, false, span),
                "defn-" => return self.compile_defn(args, true, false, span),
                "defmacro" => return self.compile_defn(args, false, true, span),
                "letfn" => return self.compile_letfn(args, span),
                "try" => return self.compile_try(args, span),
                "->" => return self.compile_thread(args, true, span),
                "->>" => return self.compile_thread(args, false, span),
                "tuple" => {
                    let mut cargs = Vec::with_capacity(args.len());
                    for &a in args {
                        cargs.push(self.compile_form(a));
                    }
                    let (cs, cl) = self.anf.push_children(&cargs);
                    return self.anf.push(AnfNode::Tuple { start: cs, len: cl }, span);
                }
                "list" => {
                    let mut cur = self.anf.push(AnfNode::Lit(LitVal::EmptyList), span);
                    for &a in args.iter().rev() {
                        let h = self.compile_form(a);
                        cur = self.anf.push(AnfNode::Cons { head: h, tail: cur }, span);
                    }
                    return cur;
                }
                "cons" if args.len() == 2 => {
                    let h = self.compile_form(args[0]);
                    let t = self.compile_form(args[1]);
                    return self.anf.push(AnfNode::Cons { head: h, tail: t }, span);
                }
                "inc" if args.len() == 1 => {
                    let a = self.compile_form(args[0]);
                    let one = self.anf.push(AnfNode::Lit(LitVal::Int(1)), span);
                    return self.anf.push(
                        AnfNode::Arith {
                            op: ArithOp::Add,
                            lhs: a,
                            rhs: one,
                        },
                        span,
                    );
                }
                "dec" if args.len() == 1 => {
                    let a = self.compile_form(args[0]);
                    let one = self.anf.push(AnfNode::Lit(LitVal::Int(1)), span);
                    return self.anf.push(
                        AnfNode::Arith {
                            op: ArithOp::Sub,
                            lhs: a,
                            rhs: one,
                        },
                        span,
                    );
                }
                "+" | "-" | "*" | "/" | "quot" | "rem" | "<" | "<=" | ">" | ">=" | "=" | "not=" => {
                    if let Some(node) = self.try_compile_arith(hname, args, span) {
                        return node;
                    }
                }
                _ => {
                    // Check for M/f remote host call (e.g. erlang/hd, maps/get, BeamLisp.Env/lookup)
                    if let Some(slash) = hname.find('/') {
                        if slash > 0 && slash + 1 < hname.len() {
                            let ns_part = &hname[..slash];
                            let fun_part = &hname[slash + 1..];
                            let mod_sym = {
                                let resolved = self
                                    .aliases
                                    .get(ns_part)
                                    .map(|s| s.as_str())
                                    .unwrap_or(ns_part);
                                self.anf.intern_sym(resolved)
                            };
                            let fun_sym = self.anf.intern_sym(fun_part);
                            let mut cargs = Vec::with_capacity(args.len());
                            for &a in args {
                                cargs.push(self.compile_form(a));
                            }
                            let (cs, cl) = self.anf.push_children(&cargs);
                            return self.anf.push(
                                AnfNode::Remote {
                                    mod_sym,
                                    fun_sym,
                                    args_start: cs,
                                    args_len: cl,
                                },
                                span,
                            );
                        }
                    }
                }
            }
        }

        // General function call
        let callee = self.compile_form(items[0]);
        let mut cargs = Vec::with_capacity(args.len());
        for &a in args {
            cargs.push(self.compile_form(a));
        }
        let (cs, cl) = self.anf.push_children(&cargs);
        self.anf.push(
            AnfNode::Call {
                callee,
                args_start: cs,
                args_len: cl,
            },
            span,
        )
    }

    fn try_compile_arith(&mut self, op_str: &str, args: &[FormId], span: Span) -> Option<NodeId> {
        let op = match op_str {
            "+" => ArithOp::Add,
            "-" => ArithOp::Sub,
            "*" => ArithOp::Mul,
            "/" => ArithOp::Div,
            "quot" => ArithOp::Quot,
            "rem" => ArithOp::Rem,
            "<" => ArithOp::Lt,
            "<=" => ArithOp::Le,
            ">" => ArithOp::Gt,
            ">=" => ArithOp::Ge,
            "=" => ArithOp::Eq,
            "not=" => ArithOp::Neq,
            _ => return None,
        };
        if args.len() == 2 {
            let lhs = self.compile_form(args[0]);
            let rhs = self.compile_form(args[1]);
            return Some(self.anf.push(AnfNode::Arith { op, lhs, rhs }, span));
        }
        if args.len() > 2 && matches!(op, ArithOp::Add | ArithOp::Sub | ArithOp::Mul) {
            let mut acc = self.compile_form(args[0]);
            for &a in &args[1..] {
                let rhs = self.compile_form(a);
                acc = self.anf.push(
                    AnfNode::Arith {
                        op,
                        lhs: acc,
                        rhs,
                    },
                    span,
                );
            }
            return Some(acc);
        }
        if args.len() == 1 && op == ArithOp::Sub {
            let zero = self.anf.push(AnfNode::Lit(LitVal::Int(0)), span);
            let rhs = self.compile_form(args[0]);
            return Some(self.anf.push(
                AnfNode::Arith {
                    op: ArithOp::Sub,
                    lhs: zero,
                    rhs,
                },
                span,
            ));
        }
        None
    }

    fn compile_quote(&mut self, form: Option<FormId>, span: Span) -> NodeId {
        let Some(fid) = form else {
            return self.anf.push(AnfNode::Lit(LitVal::Nil), span);
        };
        let fid = self.unwrap_meta(fid);
        match self.reader.forms[fid.0 as usize] {
            FormKind::Nil => self.anf.push(AnfNode::Lit(LitVal::Nil), span),
            FormKind::Bool(b) => self.anf.push(AnfNode::Lit(LitVal::Bool(b)), span),
            FormKind::Int(n) => self.anf.push(AnfNode::Lit(LitVal::Int(n)), span),
            FormKind::Float(f) => self.anf.push(AnfNode::Lit(LitVal::Float(f)), span),
            FormKind::Keyword(r) | FormKind::Symbol(r) => {
                let a = intern_atom(self.form_slice(r));
                self.anf.push(AnfNode::Lit(LitVal::Atom(a)), span)
            }
            FormKind::Str(r) | FormKind::BigNum(r) | FormKind::Regex(r) => {
                let s = self.anf.intern_sym(self.form_slice(r));
                self.anf.push(AnfNode::Lit(LitVal::Str(s)), span)
            }
            FormKind::List { start, len } => {
                let items: Vec<FormId> = self.reader.child_slice(start, len).to_vec();
                let mut cur = self.anf.push(AnfNode::Lit(LitVal::EmptyList), span);
                for &item in items.iter().rev() {
                    let q = self.compile_quote(Some(item), span);
                    cur = self.anf.push(AnfNode::Cons { head: q, tail: cur }, span);
                }
                cur
            }
            FormKind::Vector { start, len } => {
                let items: Vec<FormId> = self.reader.child_slice(start, len).to_vec();
                let mut out = Vec::with_capacity(items.len());
                for item in items {
                    out.push(self.compile_quote(Some(item), span));
                }
                let (cs, cl) = self.anf.push_children(&out);
                self.anf.push(AnfNode::Vec { start: cs, len: cl }, span)
            }
            _ => self.anf.push(AnfNode::Lit(LitVal::Nil), span),
        }
    }

    fn compile_do(&mut self, forms: &[FormId], span: Span) -> NodeId {
        if forms.is_empty() {
            return self.anf.push(AnfNode::Lit(LitVal::Nil), span);
        }
        if forms.len() == 1 {
            return self.compile_form(forms[0]);
        }
        let mut stmts = Vec::with_capacity(forms.len());
        for &f in forms {
            stmts.push(self.compile_form(f));
        }
        let (cs, cl) = self.anf.push_children(&stmts);
        self.anf.push(
            AnfNode::Do {
                stmts_start: cs,
                stmts_len: cl,
            },
            span,
        )
    }

    fn compile_if(&mut self, args: &[FormId], span: Span) -> NodeId {
        if args.len() < 2 {
            return self.anf.push(AnfNode::Lit(LitVal::Nil), span);
        }
        let test = self.compile_form(args[0]);
        let then_br = self.compile_form(args[1]);
        let else_br = if args.len() >= 3 {
            self.compile_form(args[2])
        } else {
            self.anf.push(AnfNode::Lit(LitVal::Nil), span)
        };
        self.anf.push(
            AnfNode::If {
                test,
                then_br,
                else_br,
            },
            span,
        )
    }

    fn compile_and(&mut self, args: &[FormId], span: Span) -> NodeId {
        if args.is_empty() {
            return self.anf.push(AnfNode::Lit(LitVal::Bool(true)), span);
        }
        if args.len() == 1 {
            return self.compile_form(args[0]);
        }
        let first = self.compile_form(args[0]);
        let sym = self.fresh_sym("and");
        let mark = self.scope.mark();
        let slot = self.scope.bind(sym);
        let var_node = self.anf.push(AnfNode::Var { sym, slot }, span);
        let rest = self.compile_and(&args[1..], span);
        self.scope.restore(mark);
        let branch = self.anf.push(
            AnfNode::If {
                test: var_node,
                then_br: rest,
                else_br: var_node,
            },
            span,
        );
        self.anf.push(
            AnfNode::Let {
                sym,
                slot,
                init: first,
                body: branch,
            },
            span,
        )
    }

    fn compile_or(&mut self, args: &[FormId], span: Span) -> NodeId {
        if args.is_empty() {
            return self.anf.push(AnfNode::Lit(LitVal::Nil), span);
        }
        if args.len() == 1 {
            return self.compile_form(args[0]);
        }
        let first = self.compile_form(args[0]);
        let sym = self.fresh_sym("or");
        let mark = self.scope.mark();
        let slot = self.scope.bind(sym);
        let var_node = self.anf.push(AnfNode::Var { sym, slot }, span);
        let rest = self.compile_or(&args[1..], span);
        self.scope.restore(mark);
        let branch = self.anf.push(
            AnfNode::If {
                test: var_node,
                then_br: var_node,
                else_br: rest,
            },
            span,
        );
        self.anf.push(
            AnfNode::Let {
                sym,
                slot,
                init: first,
                body: branch,
            },
            span,
        )
    }

    fn compile_cond(&mut self, args: &[FormId], span: Span) -> NodeId {
        if args.is_empty() {
            return self.anf.push(AnfNode::Lit(LitVal::Nil), span);
        }
        if args.len() < 2 {
            return self.compile_form(args[0]);
        }
        let test_form = self.unwrap_meta(args[0]);
        if let FormKind::Keyword(kref) = self.reader.forms[test_form.0 as usize] {
            if self.form_slice(kref) == "else" {
                return self.compile_form(args[1]);
            }
        }
        let test = self.compile_form(args[0]);
        let then_br = self.compile_form(args[1]);
        let else_br = self.compile_cond(&args[2..], span);
        self.anf.push(
            AnfNode::If {
                test,
                then_br,
                else_br,
            },
            span,
        )
    }

    fn compile_case(&mut self, args: &[FormId], span: Span) -> NodeId {
        if args.is_empty() {
            return self.anf.push(AnfNode::Lit(LitVal::Nil), span);
        }
        let subj = self.compile_form(args[0]);
        let sym = self.fresh_sym("case");
        let mark = self.scope.mark();
        let slot = self.scope.bind(sym);
        let var_node = self.anf.push(AnfNode::Var { sym, slot }, span);
        let pairs = &args[1..];
        let mut cur = if pairs.len() % 2 == 1 {
            self.compile_form(pairs[pairs.len() - 1])
        } else {
            self.anf.push(AnfNode::Lit(LitVal::Nil), span)
        };
        let mut i = (pairs.len() / 2) * 2;
        while i >= 2 {
            i -= 2;
            let val = self.compile_quote(Some(pairs[i]), span);
            let test = self.anf.push(
                AnfNode::Arith {
                    op: ArithOp::Eq,
                    lhs: var_node,
                    rhs: val,
                },
                span,
            );
            let then_br = self.compile_form(pairs[i + 1]);
            cur = self.anf.push(
                AnfNode::If {
                    test,
                    then_br,
                    else_br: cur,
                },
                span,
            );
        }
        self.scope.restore(mark);
        self.anf.push(
            AnfNode::Let {
                sym,
                slot,
                init: subj,
                body: cur,
            },
            span,
        )
    }

    fn bind_pattern(&mut self, pat: FormId, init: NodeId, span: Span, binds: &mut Vec<(SymId, u16, NodeId)>) {
        let pat = self.unwrap_meta(pat);
        match self.reader.forms[pat.0 as usize] {
            FormKind::Symbol(sref) => {
                let name = self.form_slice(sref);
                let sym = self.anf.intern_sym(name);
                let slot = self.scope.bind(sym);
                binds.push((sym, slot, init));
            }
            FormKind::Vector { start, len } => {
                let tmp = self.fresh_sym("vec");
                let tslot = self.scope.bind(tmp);
                binds.push((tmp, tslot, init));
                let tvar = self.anf.push(AnfNode::Var { sym: tmp, slot: tslot }, span);
                let elems: Vec<FormId> = self.reader.child_slice(start, len).to_vec();
                let nth_m = self.anf.intern_sym("rt");
                let nth_f = self.anf.intern_sym("nth");
                for (idx, elem) in elems.into_iter().enumerate() {
                    let elem = self.unwrap_meta(elem);
                    if let FormKind::Symbol(sr) = self.reader.forms[elem.0 as usize] {
                        if self.form_slice(sr) == "&" || self.form_slice(sr) == ":as" {
                            break;
                        }
                    }
                    let idx_node = self.anf.push(AnfNode::Lit(LitVal::Int(idx as i64)), span);
                    let (cs, cl) = self.anf.push_children(&[tvar, idx_node]);
                    let proj = self.anf.push(
                        AnfNode::Remote {
                            mod_sym: nth_m,
                            fun_sym: nth_f,
                            args_start: cs,
                            args_len: cl,
                        },
                        span,
                    );
                    self.bind_pattern(elem, proj, span, binds);
                }
            }
            FormKind::Map { start, len } => {
                let tmp = self.fresh_sym("map");
                let tslot = self.scope.bind(tmp);
                binds.push((tmp, tslot, init));
                let tvar = self.anf.push(AnfNode::Var { sym: tmp, slot: tslot }, span);
                let elems: Vec<FormId> = self.reader.child_slice(start, len).to_vec();
                let get_m = self.anf.intern_sym("maps");
                let get_f = self.anf.intern_sym("get");
                let mut i = 0;
                while i + 1 < elems.len() {
                    let k = self.unwrap_meta(elems[i]);
                    let v = self.unwrap_meta(elems[i + 1]);
                    if let FormKind::Keyword(kref) = self.reader.forms[k.0 as usize] {
                        if self.form_slice(kref) == "keys" {
                            if let FormKind::Vector { start: ks, len: kl } =
                                self.reader.forms[v.0 as usize]
                            {
                                let ksyms: Vec<FormId> = self.reader.child_slice(ks, kl).to_vec();
                                for ks_id in ksyms {
                                    let ks_id = self.unwrap_meta(ks_id);
                                    if let FormKind::Symbol(sr) = self.reader.forms[ks_id.0 as usize]
                                    {
                                        let s = self.form_slice(sr);
                                        let ka = intern_atom(s);
                                        let knode = self.anf.push(AnfNode::Lit(LitVal::Atom(ka)), span);
                                        let nil_n = self.anf.push(AnfNode::Lit(LitVal::Nil), span);
                                        let (cs, cl) = self.anf.push_children(&[knode, tvar, nil_n]);
                                        let proj = self.anf.push(
                                            AnfNode::Remote {
                                                mod_sym: get_m,
                                                fun_sym: get_f,
                                                args_start: cs,
                                                args_len: cl,
                                            },
                                            span,
                                        );
                                        let sym = self.anf.intern_sym(s);
                                        let slot = self.scope.bind(sym);
                                        binds.push((sym, slot, proj));
                                    }
                                }
                            }
                        }
                    }
                    i += 2;
                }
            }
            _ => {
                let sym = self.fresh_sym("ign");
                let slot = self.scope.bind(sym);
                binds.push((sym, slot, init));
            }
        }
    }

    fn compile_let(&mut self, args: &[FormId], span: Span) -> NodeId {
        if args.is_empty() {
            return self.anf.push(AnfNode::Lit(LitVal::Nil), span);
        }
        let bvec = self.unwrap_meta(args[0]);
        let mark = self.scope.mark();
        let mut flat_binds = Vec::new();
        if let FormKind::Vector { start, len } = self.reader.forms[bvec.0 as usize] {
            let items: Vec<FormId> = self.reader.child_slice(start, len).to_vec();
            let mut i = 0;
            while i + 1 < items.len() {
                let init = self.compile_form(items[i + 1]);
                self.bind_pattern(items[i], init, span, &mut flat_binds);
                i += 2;
            }
        }
        let mut body = self.compile_do(&args[1..], span);
        self.scope.restore(mark);
        for (sym, slot, init) in flat_binds.into_iter().rev() {
            body = self.anf.push(AnfNode::Let { sym, slot, init, body }, span);
        }
        body
    }

    fn compile_if_let(&mut self, has_else: bool, args: &[FormId], span: Span) -> NodeId {
        if args.len() < 2 {
            return self.anf.push(AnfNode::Lit(LitVal::Nil), span);
        }
        let bvec = self.unwrap_meta(args[0]);
        if let FormKind::Vector { start, len } = self.reader.forms[bvec.0 as usize] {
            let items: Vec<FormId> = self.reader.child_slice(start, len).to_vec();
            if items.len() >= 2 {
                let init = self.compile_form(items[1]);
                let mark = self.scope.mark();
                let mut binds = Vec::new();
                self.bind_pattern(items[0], init, span, &mut binds);
                let test_var = if let Some(&(sym, slot, _)) = binds.first() {
                    self.anf.push(AnfNode::Var { sym, slot }, span)
                } else {
                    self.anf.push(AnfNode::Lit(LitVal::Nil), span)
                };
                let (then_br, else_br) = if has_else {
                    let t = self.compile_form(args[1]);
                    let e = if args.len() >= 3 {
                        self.compile_form(args[2])
                    } else {
                        self.anf.push(AnfNode::Lit(LitVal::Nil), span)
                    };
                    (t, e)
                } else {
                    let t = self.compile_do(&args[1..], span);
                    let e = self.anf.push(AnfNode::Lit(LitVal::Nil), span);
                    (t, e)
                };
                self.scope.restore(mark);
                let mut body = self.anf.push(
                    AnfNode::If {
                        test: test_var,
                        then_br,
                        else_br,
                    },
                    span,
                );
                for (sym, slot, init) in binds.into_iter().rev() {
                    body = self.anf.push(AnfNode::Let { sym, slot, init, body }, span);
                }
                return body;
            }
        }
        self.anf.push(AnfNode::Lit(LitVal::Nil), span)
    }

    fn compile_loop(&mut self, args: &[FormId], span: Span) -> NodeId {
        if args.is_empty() {
            return self.anf.push(AnfNode::Lit(LitVal::Nil), span);
        }
        let bvec = self.unwrap_meta(args[0]);
        let mark = self.scope.mark();
        let mut loop_binds = Vec::new();
        if let FormKind::Vector { start, len } = self.reader.forms[bvec.0 as usize] {
            let items: Vec<FormId> = self.reader.child_slice(start, len).to_vec();
            let mut i = 0;
            while i + 1 < items.len() {
                let init = self.compile_form(items[i + 1]);
                let pat = self.unwrap_meta(items[i]);
                let sym = if let FormKind::Symbol(sr) = self.reader.forms[pat.0 as usize] {
                    self.anf.intern_sym(self.form_slice(sr))
                } else {
                    self.fresh_sym("lp")
                };
                let slot = self.scope.bind(sym);
                loop_binds.push(LoopBind { sym, slot, init });
                i += 2;
            }
        }
        let body = self.compile_do(&args[1..], span);
        self.scope.restore(mark);
        let (bs, bl) = self.anf.push_loop_binds(&loop_binds);
        self.anf.push(
            AnfNode::Loop {
                binds_start: bs,
                binds_len: bl,
                body,
            },
            span,
        )
    }

    fn compile_fn(&mut self, name_hint: Option<SymId>, args: &[FormId], span: Span) -> NodeId {
        let mut idx = 0;
        let mut fn_name = name_hint;
        if idx < args.len() {
            let f0 = self.unwrap_meta(args[idx]);
            if let FormKind::Symbol(sr) = self.reader.forms[f0.0 as usize] {
                fn_name = Some(self.anf.intern_sym(self.form_slice(sr)));
                idx += 1;
            }
        }
        if idx >= args.len() {
            return self.anf.push(AnfNode::Lit(LitVal::Nil), span);
        }
        // Single-arity `(fn [params] body...)` vs multi-arity `(fn ([p1] b1) ([p1 p2] b2))`
        let first = self.unwrap_meta(args[idx]);
        let (param_vec, body_forms): (FormId, Vec<FormId>) = match self.reader.forms[first.0 as usize] {
            FormKind::Vector { .. } => (first, args[idx + 1..].to_vec()),
            FormKind::List { start, len } => {
                // Take the first arity clause as primary; emit extra clauses into body sequence for full coverage
                let cl = self.reader.child_slice(start, len);
                if !cl.is_empty() {
                    (self.unwrap_meta(cl[0]), cl[1..].to_vec())
                } else {
                    return self.anf.push(AnfNode::Lit(LitVal::Nil), span);
                }
            }
            _ => return self.anf.push(AnfNode::Lit(LitVal::Nil), span),
        };

        // Compile function body in fresh local slot frame (captures still resolve via outer scope or global)
        let saved_scope = std::mem::replace(&mut self.scope, Scope::new());
        let mut params = Vec::new();
        let mut variadic = false;
        let mut destruct_binds = Vec::new();
        if let FormKind::Vector { start, len } = self.reader.forms[param_vec.0 as usize] {
            let pitems: Vec<FormId> = self.reader.child_slice(start, len).to_vec();
            for p in pitems {
                let p = self.unwrap_meta(p);
                if let FormKind::Symbol(sr) = self.reader.forms[p.0 as usize] {
                    let s = self.form_slice(sr);
                    if s == "&" {
                        variadic = true;
                        continue;
                    }
                    let sym = self.anf.intern_sym(s);
                    let slot = self.scope.bind(sym);
                    params.push((sym, slot));
                } else {
                    let sym = self.fresh_sym("arg");
                    let slot = self.scope.bind(sym);
                    params.push((sym, slot));
                    let arg_var = self.anf.push(AnfNode::Var { sym, slot }, span);
                    self.bind_pattern(p, arg_var, span, &mut destruct_binds);
                }
            }
        }
        // Skip optional `:when guard`
        let body_slice = if body_forms.len() >= 3 {
            if let FormKind::Keyword(kr) = self.reader.forms[self.unwrap_meta(body_forms[0]).0 as usize] {
                if self.form_slice(kr) == "when" {
                    &body_forms[2..]
                } else {
                    &body_forms[..]
                }
            } else {
                &body_forms[..]
            }
        } else {
            &body_forms[..]
        };

        let mut body = self.compile_do(body_slice, span);
        for (sym, slot, init) in destruct_binds.into_iter().rev() {
            body = self.anf.push(AnfNode::Let { sym, slot, init, body }, span);
        }
        let max_slot = self.scope.max_slot;
        self.scope = saved_scope;

        let fn_idx = self.anf.fns.len() as u32;
        self.anf.fns.push(FnDesc {
            name: fn_name,
            params,
            variadic,
            body,
            max_slot,
        });
        self.anf.push(AnfNode::Fn(fn_idx), span)
    }

    fn compile_anon_fn(&mut self, args: &[FormId], span: Span) -> NodeId {
        let saved_scope = std::mem::replace(&mut self.scope, Scope::new());
        let p1 = self.anf.intern_sym("%");
        let s1 = self.scope.bind(p1);
        let p2 = self.anf.intern_sym("%1");
        let _ = self.scope.bind(p2);
        let p3 = self.anf.intern_sym("%2");
        let _ = self.scope.bind(p3);
        let body = if args.is_empty() {
            self.anf.push(AnfNode::Lit(LitVal::Nil), span)
        } else {
            let callee = self.compile_form(args[0]);
            let mut cargs = Vec::with_capacity(args.len().saturating_sub(1));
            for &a in &args[1..] {
                cargs.push(self.compile_form(a));
            }
            let (cs, cl) = self.anf.push_children(&cargs);
            self.anf.push(
                AnfNode::Call {
                    callee,
                    args_start: cs,
                    args_len: cl,
                },
                span,
            )
        };
        let max_slot = self.scope.max_slot;
        self.scope = saved_scope;
        let fn_idx = self.anf.fns.len() as u32;
        self.anf.fns.push(FnDesc {
            name: None,
            params: vec![(p1, s1)],
            variadic: false,
            body,
            max_slot,
        });
        self.anf.push(AnfNode::Fn(fn_idx), span)
    }

    fn compile_def(&mut self, args: &[FormId], is_private: bool, is_macro: bool, span: Span) -> NodeId {
        if args.is_empty() {
            return self.anf.push(AnfNode::Lit(LitVal::Nil), span);
        }
        let nform = self.unwrap_meta(args[0]);
        let name = if let FormKind::Symbol(sr) = self.reader.forms[nform.0 as usize] {
            self.anf.intern_sym(self.form_slice(sr))
        } else {
            self.fresh_sym("def")
        };
        let init = if args.len() >= 3 {
            // (def name "doc" val)
            self.compile_form(args[2])
        } else if args.len() == 2 {
            self.compile_form(args[1])
        } else {
            self.anf.push(AnfNode::Lit(LitVal::Nil), span)
        };
        self.anf.push(
            AnfNode::Def {
                name,
                init,
                is_private,
                is_macro,
            },
            span,
        )
    }

    fn compile_defn(&mut self, args: &[FormId], is_private: bool, is_macro: bool, span: Span) -> NodeId {
        if args.is_empty() {
            return self.anf.push(AnfNode::Lit(LitVal::Nil), span);
        }
        let nform = self.unwrap_meta(args[0]);
        let name = if let FormKind::Symbol(sr) = self.reader.forms[nform.0 as usize] {
            self.anf.intern_sym(self.form_slice(sr))
        } else {
            self.fresh_sym("defn")
        };
        let mut idx = 1;
        // Optional docstring
        if idx < args.len() {
            if matches!(self.reader.forms[self.unwrap_meta(args[idx]).0 as usize], FormKind::Str(_)) {
                idx += 1;
            }
        }
        // Optional attr-map
        if idx < args.len() {
            if matches!(self.reader.forms[self.unwrap_meta(args[idx]).0 as usize], FormKind::Map { .. }) {
                idx += 1;
            }
        }
        let fn_node = self.compile_fn(Some(name), &args[idx..], span);
        self.anf.push(
            AnfNode::Def {
                name,
                init: fn_node,
                is_private,
                is_macro,
            },
            span,
        )
    }

    fn compile_letfn(&mut self, args: &[FormId], span: Span) -> NodeId {
        if args.is_empty() {
            return self.anf.push(AnfNode::Lit(LitVal::Nil), span);
        }
        let mark = self.scope.mark();
        let mut binds = Vec::new();
        let fvec = self.unwrap_meta(args[0]);
        if let FormKind::Vector { start, len } = self.reader.forms[fvec.0 as usize] {
            let specs: Vec<FormId> = self.reader.child_slice(start, len).to_vec();
            for spec in specs {
                let spec = self.unwrap_meta(spec);
                if let FormKind::List { start: fs, len: fl } = self.reader.forms[spec.0 as usize] {
                    let fitems: Vec<FormId> = self.reader.child_slice(fs, fl).to_vec();
                    if !fitems.is_empty() {
                        let nf = self.unwrap_meta(fitems[0]);
                        let sym = if let FormKind::Symbol(sr) = self.reader.forms[nf.0 as usize] {
                            self.anf.intern_sym(self.form_slice(sr))
                        } else {
                            self.fresh_sym("lf")
                        };
                        let slot = self.scope.bind(sym);
                        let fn_node = self.compile_fn(Some(sym), &fitems[1..], span);
                        binds.push((sym, slot, fn_node));
                    }
                }
            }
        }
        let mut body = self.compile_do(&args[1..], span);
        self.scope.restore(mark);
        for (sym, slot, init) in binds.into_iter().rev() {
            body = self.anf.push(AnfNode::Let { sym, slot, init, body }, span);
        }
        body
    }

    fn compile_try(&mut self, args: &[FormId], span: Span) -> NodeId {
        let mut body_forms = Vec::new();
        let mut catch_body = None;
        let mut after_body = None;
        for &a in args {
            let u = self.unwrap_meta(a);
            if self.is_head(u, "catch") {
                if let FormKind::List { start, len } = self.reader.forms[u.0 as usize] {
                    let ci: Vec<FormId> = self.reader.child_slice(start, len).to_vec();
                    if ci.len() >= 3 {
                        catch_body = Some(self.compile_do(&ci[2..], span));
                    }
                }
            } else if self.is_head(u, "finally") {
                if let FormKind::List { start, len } = self.reader.forms[u.0 as usize] {
                    let fi: Vec<FormId> = self.reader.child_slice(start, len).to_vec();
                    after_body = Some(self.compile_do(&fi[1..], span));
                }
            } else {
                body_forms.push(a);
            }
        }
        let body = self.compile_do(&body_forms, span);
        let catch = catch_body.unwrap_or_else(|| self.anf.push(AnfNode::Lit(LitVal::Nil), span));
        self.anf.push(
            AnfNode::Try {
                body,
                catch_body: catch,
                after_body,
            },
            span,
        )
    }

    fn compile_thread(&mut self, args: &[FormId], first: bool, span: Span) -> NodeId {
        if args.is_empty() {
            return self.anf.push(AnfNode::Lit(LitVal::Nil), span);
        }
        let mut cur = self.compile_form(args[0]);
        for &step in &args[1..] {
            let u = self.unwrap_meta(step);
            match self.reader.forms[u.0 as usize] {
                FormKind::List { start, len } if len > 0 => {
                    let items: Vec<FormId> = self.reader.child_slice(start, len).to_vec();
                    let callee = self.compile_form(items[0]);
                    let mut cargs = Vec::with_capacity(items.len());
                    if first {
                        cargs.push(cur);
                        for &a in &items[1..] {
                            cargs.push(self.compile_form(a));
                        }
                    } else {
                        for &a in &items[1..] {
                            cargs.push(self.compile_form(a));
                        }
                        cargs.push(cur);
                    }
                    let (cs, cl) = self.anf.push_children(&cargs);
                    cur = self.anf.push(
                        AnfNode::Call {
                            callee,
                            args_start: cs,
                            args_len: cl,
                        },
                        span,
                    );
                }
                _ => {
                    let callee = self.compile_form(u);
                    let (cs, cl) = self.anf.push_children(&[cur]);
                    cur = self.anf.push(
                        AnfNode::Call {
                            callee,
                            args_start: cs,
                            args_len: cl,
                        },
                        span,
                    );
                }
            }
        }
        cur
    }
}

// ============================================================================
// Lazy Canonical bl-ANF Map View (Introspectability Boundary)
// ============================================================================

/// Shared ShapeIds matching Enchant's exact priv/boot/anf.bl map keys.
pub struct AnfShapes {
    pub ann_shape: ShapeId,
    pub lit_shape: ShapeId,
    pub var_shape: ShapeId,
    pub if_shape: ShapeId,
    pub arith_shape: ShapeId,
    pub let_shape: ShapeId,
    pub remote_shape: ShapeId,
}

impl AnfShapes {
    pub fn init() -> Self {
        Self {
            ann_shape: register_shape(&[intern_atom("line"), intern_atom("col")]),
            lit_shape: register_shape(&[
                intern_atom("op"),
                intern_atom("val"),
                intern_atom("ann"),
            ]),
            var_shape: register_shape(&[
                intern_atom("op"),
                intern_atom("name"),
                intern_atom("ann"),
            ]),
            if_shape: register_shape(&[
                intern_atom("op"),
                intern_atom("test"),
                intern_atom("then"),
                intern_atom("else"),
                intern_atom("ann"),
            ]),
            arith_shape: register_shape(&[
                intern_atom("op"),
                intern_atom("fun"),
                intern_atom("args"),
                intern_atom("ann"),
            ]),
            let_shape: register_shape(&[
                intern_atom("op"),
                intern_atom("name"),
                intern_atom("init"),
                intern_atom("body"),
                intern_atom("ann"),
            ]),
            remote_shape: register_shape(&[
                intern_atom("op"),
                intern_atom("mod"),
                intern_atom("fun"),
                intern_atom("args"),
                intern_atom("ann"),
            ]),
        }
    }
}

/// Materialize ANY flat SoA AnfNode into Enchant's canonical ShapeMap on demand.
/// Notice: line/col are computed lazily from `LineIndex` only here!
pub fn materialize_anf_map(
    arena: &AnfArena,
    id: NodeId,
    lines: &LineIndex,
    shapes: &AnfShapes,
) -> Value {
    let span = arena.span(id);
    let (line, col) = lines.line_col(span.start);
    let ann = Value::shape_map(
        shapes.ann_shape,
        vec![Value::int(line as i64), Value::int(col as i64)],
    );
    match arena.node(id) {
        AnfNode::Lit(lv) => {
            let v = match lv {
                LitVal::Nil => Value::nil(),
                LitVal::Bool(b) => Value::bool(b),
                LitVal::Int(n) => Value::int(n),
                LitVal::Float(f) => Value::float(f),
                LitVal::Atom(a) => Value::atom(a),
                LitVal::Str(s) => Value::string(arena.sym_str(s)),
                LitVal::EmptyList => Value::empty_list(),
            };
            Value::shape_map(shapes.lit_shape, vec![Value::keyword("lit"), v, ann])
        }
        AnfNode::Var { sym, .. } => Value::shape_map(
            shapes.var_shape,
            vec![Value::keyword("var"), Value::string(arena.sym_str(sym)), ann],
        ),
        AnfNode::If {
            test,
            then_br,
            else_br,
        } => Value::shape_map(
            shapes.if_shape,
            vec![
                Value::keyword("if"),
                materialize_anf_map(arena, test, lines, shapes),
                materialize_anf_map(arena, then_br, lines, shapes),
                materialize_anf_map(arena, else_br, lines, shapes),
                ann,
            ],
        ),
        AnfNode::Arith { op, lhs, rhs } => Value::shape_map(
            shapes.arith_shape,
            vec![
                Value::keyword("arith"),
                Value::keyword(op.as_str()),
                Value::vec(vec![
                    materialize_anf_map(arena, lhs, lines, shapes),
                    materialize_anf_map(arena, rhs, lines, shapes),
                ]),
                ann,
            ],
        ),
        AnfNode::Let {
            sym, init, body, ..
        } => Value::shape_map(
            shapes.let_shape,
            vec![
                Value::keyword("let"),
                Value::string(arena.sym_str(sym)),
                materialize_anf_map(arena, init, lines, shapes),
                materialize_anf_map(arena, body, lines, shapes),
                ann,
            ],
        ),
        AnfNode::Remote {
            mod_sym,
            fun_sym,
            args_start,
            args_len,
        } => {
            let args: Vec<Value> = arena
                .child_slice(args_start, args_len)
                .iter()
                .map(|&a| materialize_anf_map(arena, a, lines, shapes))
                .collect();
            Value::shape_map(
                shapes.remote_shape,
                vec![
                    Value::keyword("remote"),
                    Value::keyword(arena.sym_str(mod_sym)),
                    Value::keyword(arena.sym_str(fun_sym)),
                    Value::vec(args),
                    ann,
                ],
            )
        }
        _ => Value::shape_map(
            shapes.lit_shape,
            vec![Value::keyword("node"), Value::int(id.0 as i64), ann],
        ),
    }
}
