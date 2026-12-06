//! Real Binary Erlang External Term Format (ETF) `cerl` Emitter from flat bl-ANF.
//!
//! Produces genuine OTP 29 `cerl` abstract syntax terms (`c_module`, `c_fun`,
//! `c_let`, `c_letrec`, `c_case`, `c_clause`, `c_call`, `c_apply`, `c_var`,
//! `c_literal`, `c_seq`, `c_cons`, `c_tuple`) directly into binary ETF (version 131),
//! ready for `erlang:binary_to_term/1` -> `compile:forms(Core, [from_core, binary])`
//! with ZERO intermediate Core Erlang text parsing!

use crate::anf::{AnfArena, AnfNode, ArithOp, CompiledUnit, LitVal, NodeId};
use crate::value::atom_name;
use std::collections::HashMap;

// Erlang External Term Format tags
const ETF_VERSION: u8 = 131;
const NEW_FLOAT_EXT: u8 = 70;
const SMALL_INTEGER_EXT: u8 = 97;
const INTEGER_EXT: u8 = 98;
const SMALL_TUPLE_EXT: u8 = 104;
const LARGE_TUPLE_EXT: u8 = 105;
const NIL_EXT: u8 = 106;
const LIST_EXT: u8 = 108;
const BINARY_EXT: u8 = 109;
const SMALL_BIG_EXT: u8 = 110;
const ATOM_UTF8_EXT: u8 = 118;
const SMALL_ATOM_UTF8_EXT: u8 = 119;

#[derive(Debug, Clone)]
enum EtfTerm {
    Atom(String),
    Int(i64),
    Float(f64),
    Binary(Vec<u8>),
    Tuple(Vec<EtfTerm>),
    List(Vec<EtfTerm>),
    Nil,
}

impl EtfTerm {
    fn encode(&self, out: &mut Vec<u8>) {
        match self {
            EtfTerm::Atom(s) => {
                let b = s.as_bytes();
                if b.len() <= 255 {
                    out.push(SMALL_ATOM_UTF8_EXT);
                    out.push(b.len() as u8);
                } else {
                    out.push(ATOM_UTF8_EXT);
                    out.extend_from_slice(&(b.len() as u16).to_be_bytes());
                }
                out.extend_from_slice(b);
            }
            EtfTerm::Int(n) => {
                if *n >= 0 && *n <= 255 {
                    out.push(SMALL_INTEGER_EXT);
                    out.push(*n as u8);
                } else if *n >= i32::MIN as i64 && *n <= i32::MAX as i64 {
                    out.push(INTEGER_EXT);
                    out.extend_from_slice(&(*n as i32).to_be_bytes());
                } else {
                    out.push(SMALL_BIG_EXT);
                    let sign = if *n < 0 { 1u8 } else { 0u8 };
                    let mag = n.unsigned_abs();
                    let le = mag.to_le_bytes();
                    let mut len = 8;
                    while len > 1 && le[len - 1] == 0 {
                        len -= 1;
                    }
                    out.push(len as u8);
                    out.push(sign);
                    out.extend_from_slice(&le[..len]);
                }
            }
            EtfTerm::Float(f) => {
                out.push(NEW_FLOAT_EXT);
                out.extend_from_slice(&f.to_bits().to_be_bytes());
            }
            EtfTerm::Binary(b) => {
                out.push(BINARY_EXT);
                out.extend_from_slice(&(b.len() as u32).to_be_bytes());
                out.extend_from_slice(b);
            }
            EtfTerm::Tuple(elems) => {
                if elems.len() <= 255 {
                    out.push(SMALL_TUPLE_EXT);
                    out.push(elems.len() as u8);
                } else {
                    out.push(LARGE_TUPLE_EXT);
                    out.extend_from_slice(&(elems.len() as u32).to_be_bytes());
                }
                for e in elems {
                    e.encode(out);
                }
            }
            EtfTerm::List(elems) => {
                if elems.is_empty() {
                    out.push(NIL_EXT);
                } else {
                    out.push(LIST_EXT);
                    out.extend_from_slice(&(elems.len() as u32).to_be_bytes());
                    for e in elems {
                        e.encode(out);
                    }
                    out.push(NIL_EXT);
                }
            }
            EtfTerm::Nil => out.push(NIL_EXT),
        }
    }
}

// cerl record builders (exact OTP 29 layout)
fn c_lit(v: EtfTerm) -> EtfTerm {
    EtfTerm::Tuple(vec![EtfTerm::Atom("c_literal".into()), EtfTerm::Nil, v])
}

fn c_var(name: &str) -> EtfTerm {
    EtfTerm::Tuple(vec![
        EtfTerm::Atom("c_var".into()),
        EtfTerm::Nil,
        EtfTerm::Atom(name.into()),
    ])
}

fn c_fname(name: &str, arity: usize) -> EtfTerm {
    EtfTerm::Tuple(vec![
        EtfTerm::Atom("c_var".into()),
        EtfTerm::Nil,
        EtfTerm::Tuple(vec![EtfTerm::Atom(name.into()), EtfTerm::Int(arity as i64)]),
    ])
}

fn c_fun(params: Vec<EtfTerm>, body: EtfTerm) -> EtfTerm {
    EtfTerm::Tuple(vec![
        EtfTerm::Atom("c_fun".into()),
        EtfTerm::Nil,
        EtfTerm::List(params),
        body,
    ])
}

fn c_call(m: &str, f: &str, args: Vec<EtfTerm>) -> EtfTerm {
    EtfTerm::Tuple(vec![
        EtfTerm::Atom("c_call".into()),
        EtfTerm::Nil,
        c_lit(EtfTerm::Atom(m.into())),
        c_lit(EtfTerm::Atom(f.into())),
        EtfTerm::List(args),
    ])
}

fn c_apply(op: EtfTerm, args: Vec<EtfTerm>) -> EtfTerm {
    EtfTerm::Tuple(vec![
        EtfTerm::Atom("c_apply".into()),
        EtfTerm::Nil,
        op,
        EtfTerm::List(args),
    ])
}

fn c_let(var: EtfTerm, arg: EtfTerm, body: EtfTerm) -> EtfTerm {
    EtfTerm::Tuple(vec![
        EtfTerm::Atom("c_let".into()),
        EtfTerm::Nil,
        EtfTerm::List(vec![var]),
        arg,
        body,
    ])
}

fn c_letrec(defs: Vec<(EtfTerm, EtfTerm)>, body: EtfTerm) -> EtfTerm {
    let pairs = defs
        .into_iter()
        .map(|(k, v)| EtfTerm::Tuple(vec![k, v]))
        .collect();
    EtfTerm::Tuple(vec![
        EtfTerm::Atom("c_letrec".into()),
        EtfTerm::Nil,
        EtfTerm::List(pairs),
        body,
    ])
}

fn c_case(arg: EtfTerm, clauses: Vec<EtfTerm>) -> EtfTerm {
    EtfTerm::Tuple(vec![
        EtfTerm::Atom("c_case".into()),
        EtfTerm::Nil,
        arg,
        EtfTerm::List(clauses),
    ])
}

fn c_clause(pats: Vec<EtfTerm>, guard: EtfTerm, body: EtfTerm) -> EtfTerm {
    EtfTerm::Tuple(vec![
        EtfTerm::Atom("c_clause".into()),
        EtfTerm::Nil,
        EtfTerm::List(pats),
        guard,
        body,
    ])
}

fn c_seq(a: EtfTerm, b: EtfTerm) -> EtfTerm {
    EtfTerm::Tuple(vec![EtfTerm::Atom("c_seq".into()), EtfTerm::Nil, a, b])
}

fn c_cons(h: EtfTerm, t: EtfTerm) -> EtfTerm {
    EtfTerm::Tuple(vec![EtfTerm::Atom("c_cons".into()), EtfTerm::Nil, h, t])
}

fn c_tuple(elems: Vec<EtfTerm>) -> EtfTerm {
    EtfTerm::Tuple(vec![
        EtfTerm::Atom("c_tuple".into()),
        EtfTerm::Nil,
        EtfTerm::List(elems),
    ])
}

pub struct EtfCoreEmitter {
    fresh: u32,
    local_fns: HashMap<String, usize>,
    loop_stack: Vec<(String, usize)>,
}

impl EtfCoreEmitter {
    pub fn emit_unit_etf(arena: &AnfArena, unit: &CompiledUnit, mod_atom: &str) -> Vec<u8> {
        let mut local_fns = HashMap::new();
        for &def_id in &unit.defs {
            if let AnfNode::Def { name, init, .. } = arena.node(def_id) {
                let arity = match arena.node(init) {
                    AnfNode::Fn(fi) => arena.fns[fi as usize].params.len(),
                    _ => 0,
                };
                local_fns.insert(arena.sym_str(name).to_string(), arity);
            }
        }

        let mut em = Self {
            fresh: 0,
            local_fns,
            loop_stack: Vec::new(),
        };

        let mut exports = Vec::new();
        let mut defs = Vec::new();
        for &def_id in &unit.defs {
            if let AnfNode::Def {
                name,
                init,
                is_private,
                ..
            } = arena.node(def_id)
            {
                let fname = arena.sym_str(name).to_string();
                match arena.node(init) {
                    AnfNode::Fn(fi) => {
                        let fd = &arena.fns[fi as usize];
                        let arity = fd.params.len();
                        let fn_ref = c_fname(&fname, arity);
                        if !is_private {
                            exports.push(fn_ref.clone());
                        }
                        let params: Vec<EtfTerm> = fd
                            .params
                            .iter()
                            .map(|&(ps, slot)| c_var(&var_name(arena.sym_str(ps), slot)))
                            .collect();
                        let body = em.emit_node(arena, fd.body);
                        defs.push(EtfTerm::Tuple(vec![fn_ref, c_fun(params, body)]));
                    }
                    _ => {
                        let fn_ref = c_fname(&fname, 0);
                        if !is_private {
                            exports.push(fn_ref.clone());
                        }
                        let body = em.emit_node(arena, init);
                        defs.push(EtfTerm::Tuple(vec![fn_ref, c_fun(vec![], body)]));
                    }
                }
            }
        }

        let module = EtfTerm::Tuple(vec![
            EtfTerm::Atom("c_module".into()),
            EtfTerm::Nil,
            c_lit(EtfTerm::Atom(mod_atom.into())),
            EtfTerm::List(exports),
            EtfTerm::Nil,
            EtfTerm::List(defs),
        ]);

        let mut out = Vec::with_capacity(4096);
        out.push(ETF_VERSION);
        module.encode(&mut out);
        out
    }

    fn fresh_name(&mut self, prefix: &str) -> String {
        self.fresh += 1;
        format!("_ec_{}_{}", prefix, self.fresh)
    }

    fn emit_node(&mut self, arena: &AnfArena, id: NodeId) -> EtfTerm {
        match arena.node(id) {
            AnfNode::Lit(lv) => match lv {
                LitVal::Nil => c_lit(EtfTerm::Atom("nil".into())),
                LitVal::Bool(b) => c_lit(EtfTerm::Atom(if b { "true" } else { "false" }.into())),
                LitVal::Int(n) => c_lit(EtfTerm::Int(n)),
                LitVal::Float(f) => c_lit(EtfTerm::Float(f)),
                LitVal::Atom(a) => c_lit(EtfTerm::Atom(atom_name(a))),
                LitVal::Str(s) => c_lit(EtfTerm::Binary(arena.sym_str(s).as_bytes().to_vec())),
                LitVal::EmptyList => c_lit(EtfTerm::Nil),
            },
            AnfNode::Var { sym, slot } => c_var(&var_name(arena.sym_str(sym), slot)),
            AnfNode::Global { ns, name } => {
                let n = arena.sym_str(name);
                if let Some(&arity) = self.local_fns.get(n) {
                    c_fname(n, arity)
                } else {
                    c_call(
                        "Elixir.BeamLisp.Env",
                        "fetch!",
                        vec![
                            c_lit(EtfTerm::Binary(arena.sym_str(ns).as_bytes().to_vec())),
                            c_lit(EtfTerm::Binary(n.as_bytes().to_vec())),
                        ],
                    )
                }
            }
            AnfNode::Arith { op, lhs, rhs } => {
                let l = self.emit_node(arena, lhs);
                let r = self.emit_node(arena, rhs);
                let bif = match op {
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
                };
                c_call("erlang", bif, vec![l, r])
            }
            AnfNode::Not(x) => {
                // Enchant truthiness `not`: nil or false -> true, else false
                let v = self.fresh_name("not");
                let xv = self.emit_node(arena, x);
                let guard = c_call(
                    "erlang",
                    "or",
                    vec![
                        c_call("erlang", "=:=", vec![c_var(&v), c_lit(EtfTerm::Atom("false".into()))]),
                        c_call("erlang", "=:=", vec![c_var(&v), c_lit(EtfTerm::Atom("nil".into()))]),
                    ],
                );
                let any = self.fresh_name("any");
                c_case(
                    xv,
                    vec![
                        c_clause(vec![c_var(&v)], guard, c_lit(EtfTerm::Atom("true".into()))),
                        c_clause(
                            vec![c_var(&any)],
                            c_lit(EtfTerm::Atom("true".into())),
                            c_lit(EtfTerm::Atom("false".into())),
                        ),
                    ],
                )
            }
            AnfNode::Remote {
                mod_sym,
                fun_sym,
                args_start,
                args_len,
            } => {
                let m = arena.sym_str(mod_sym).to_string();
                let f = arena.sym_str(fun_sym).to_string();
                let args: Vec<EtfTerm> = arena
                    .child_slice(args_start, args_len)
                    .to_vec()
                    .into_iter()
                    .map(|a| self.emit_node(arena, a))
                    .collect();
                c_call(&m, &f, args)
            }
            AnfNode::Call {
                callee,
                args_start,
                args_len,
            } => {
                let raw_args = arena.child_slice(args_start, args_len).to_vec();
                let args: Vec<EtfTerm> = raw_args
                    .iter()
                    .map(|&a| self.emit_node(arena, a))
                    .collect();
                if let AnfNode::Global { name, .. } = arena.node(callee) {
                    let fname = arena.sym_str(name);
                    if fname == "empty?" && args.len() == 1 {
                        return c_call("erlang", "=:=", vec![args[0].clone(), c_lit(EtfTerm::Nil)]);
                    }
                    if let Some(&arity) = self.local_fns.get(fname) {
                        if arity == args.len() {
                            return c_apply(c_fname(fname, arity), args);
                        }
                    }
                }
                let fexpr = self.emit_node(arena, callee);
                c_apply(fexpr, args)
            }
            AnfNode::Let {
                sym,
                slot,
                init,
                body,
            } => {
                let v = c_var(&var_name(arena.sym_str(sym), slot));
                let init_e = self.emit_node(arena, init);
                let body_e = self.emit_node(arena, body);
                c_let(v, init_e, body_e)
            }
            AnfNode::Loop {
                binds_start,
                binds_len,
                body,
            } => {
                let binds = arena.loop_bind_slice(binds_start, binds_len).to_vec();
                let lname = self.fresh_name("loop");
                let arity = binds.len();
                let params: Vec<EtfTerm> = binds
                    .iter()
                    .map(|b| c_var(&var_name(arena.sym_str(b.sym), b.slot)))
                    .collect();
                let inits: Vec<EtfTerm> = binds
                    .iter()
                    .map(|b| self.emit_node(arena, b.init))
                    .collect();
                self.loop_stack.push((lname.clone(), arity));
                let lbody = self.emit_node(arena, body);
                self.loop_stack.pop();
                let lref = c_fname(&lname, arity);
                c_letrec(vec![(lref.clone(), c_fun(params, lbody))], c_apply(lref, inits))
            }
            AnfNode::Recur {
                args_start,
                args_len,
            } => {
                let args: Vec<EtfTerm> = arena
                    .child_slice(args_start, args_len)
                    .to_vec()
                    .into_iter()
                    .map(|a| self.emit_node(arena, a))
                    .collect();
                if let Some((lname, arity)) = self.loop_stack.last().cloned() {
                    c_apply(c_fname(&lname, arity), args)
                } else {
                    c_lit(EtfTerm::Atom("nil".into()))
                }
            }
            AnfNode::If {
                test,
                then_br,
                else_br,
            } => {
                let tv = self.fresh_name("if");
                let any = self.fresh_name("any");
                let t_e = self.emit_node(arena, test);
                let th_e = self.emit_node(arena, then_br);
                let el_e = self.emit_node(arena, else_br);
                let guard = c_call(
                    "erlang",
                    "or",
                    vec![
                        c_call("erlang", "=:=", vec![c_var(&tv), c_lit(EtfTerm::Atom("false".into()))]),
                        c_call("erlang", "=:=", vec![c_var(&tv), c_lit(EtfTerm::Atom("nil".into()))]),
                    ],
                );
                c_case(
                    t_e,
                    vec![
                        c_clause(vec![c_var(&tv)], guard, el_e),
                        c_clause(vec![c_var(&any)], c_lit(EtfTerm::Atom("true".into())), th_e),
                    ],
                )
            }
            AnfNode::Do {
                stmts_start,
                stmts_len,
            } => {
                let stmts = arena.child_slice(stmts_start, stmts_len).to_vec();
                if stmts.is_empty() {
                    c_lit(EtfTerm::Atom("nil".into()))
                } else {
                    let mut cur = self.emit_node(arena, stmts[stmts.len() - 1]);
                    for &s in stmts[..stmts.len() - 1].iter().rev() {
                        let se = self.emit_node(arena, s);
                        cur = c_seq(se, cur);
                    }
                    cur
                }
            }
            AnfNode::Fn(fi) => {
                let fd = &arena.fns[fi as usize];
                let params: Vec<EtfTerm> = fd
                    .params
                    .iter()
                    .map(|&(ps, slot)| c_var(&var_name(arena.sym_str(ps), slot)))
                    .collect();
                let body = self.emit_node(arena, fd.body);
                c_fun(params, body)
            }
            AnfNode::Cons { head, tail } => {
                let h = self.emit_node(arena, head);
                let t = self.emit_node(arena, tail);
                c_cons(h, t)
            }
            AnfNode::Tuple { start, len } => {
                let es = arena
                    .child_slice(start, len)
                    .to_vec()
                    .into_iter()
                    .map(|e| self.emit_node(arena, e))
                    .collect();
                c_tuple(es)
            }
            _ => c_lit(EtfTerm::Atom("nil".into())),
        }
    }
}

fn var_name(s: &str, slot: u16) -> String {
    let mut out = String::from("V_");
    for b in s.bytes() {
        if b.is_ascii_alphanumeric() || b == b'_' {
            out.push(b as char);
        } else {
            out.push('_');
        }
    }
    out.push('_');
    out.push_str(&slot.to_string());
    out
}
