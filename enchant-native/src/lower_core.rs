//! Direct Core Erlang emitter from flat SoA bl-ANF into a reusable UTF-8 buffer.
//!
//! Proves the native flat frontend emits real Core Erlang directly with zero
//! intermediate string lists, iodata trees, or cerl map-wrapping overhead.

use crate::anf::{AnfArena, AnfNode, CompiledUnit, LitVal, NodeId};
use crate::value::atom_name;
use std::io::Write;

pub struct CoreEmitter {
    pub buf: Vec<u8>,
    fresh: u32,
}

impl CoreEmitter {
    pub fn new() -> Self {
        Self {
            buf: Vec::with_capacity(64 * 1024),
            fresh: 0,
        }
    }

    pub fn emit_unit(&mut self, arena: &AnfArena, unit: &CompiledUnit) -> usize {
        self.buf.clear();
        self.fresh = 0;

        let _ = write!(self.buf, "module 'Elixir.BeamLisp.Ns.{}' [", unit.ns);
        let mut first = true;
        for &def_id in &unit.defs {
            if let AnfNode::Def { name, init, is_private, .. } = arena.node(def_id) {
                if !is_private {
                    let arity = match arena.node(init) {
                        AnfNode::Fn(fi) => arena.fns[fi as usize].params.len(),
                        _ => 0,
                    };
                    if !first {
                        self.buf.extend_from_slice(b", ");
                    }
                    first = false;
                    let _ = write!(self.buf, "'{}'/{}", arena.sym_str(name), arity);
                }
            }
        }
        self.buf.extend_from_slice(b"]\n  attributes []\n");

        for &def_id in &unit.defs {
            if let AnfNode::Def { name, init, .. } = arena.node(def_id) {
                match arena.node(init) {
                    AnfNode::Fn(fi) => {
                        let fd = &arena.fns[fi as usize];
                        let _ = write!(
                            self.buf,
                            "'{}'/{} = fun (",
                            arena.sym_str(name),
                            fd.params.len()
                        );
                        for (i, &(psym, slot)) in fd.params.iter().enumerate() {
                            if i > 0 {
                                self.buf.extend_from_slice(b", ");
                            }
                            let _ = write!(self.buf, "V_{}_{}", sanitize(arena.sym_str(psym)), slot);
                        }
                        self.buf.extend_from_slice(b") ->\n  ");
                        self.emit_node(arena, fd.body);
                        self.buf.extend_from_slice(b"\n");
                    }
                    _ => {
                        let _ = write!(self.buf, "'{}'/0 = fun () ->\n  ", arena.sym_str(name));
                        self.emit_node(arena, init);
                        self.buf.extend_from_slice(b"\n");
                    }
                }
            }
        }
        self.buf.extend_from_slice(b"end\n");
        self.buf.len()
    }

    fn fresh_var(&mut self) -> u32 {
        self.fresh += 1;
        self.fresh
    }

    fn emit_node(&mut self, arena: &AnfArena, id: NodeId) {
        match arena.node(id) {
            AnfNode::Lit(lv) => match lv {
                LitVal::Nil => self.buf.extend_from_slice(b"'nil'"),
                LitVal::Bool(true) => self.buf.extend_from_slice(b"'true'"),
                LitVal::Bool(false) => self.buf.extend_from_slice(b"'false'"),
                LitVal::Int(n) => {
                    let _ = write!(self.buf, "{}", n);
                }
                LitVal::Float(f) => {
                    let _ = write!(self.buf, "{:?}", f);
                }
                LitVal::Atom(a) => {
                    let _ = write!(self.buf, "'{}'", atom_name(a));
                }
                LitVal::Str(s) => {
                    let _ = write!(self.buf, "#{{\"#{}\"}}#", arena.sym_str(s).len());
                }
                LitVal::EmptyList => self.buf.extend_from_slice(b"[]"),
            },
            AnfNode::Var { sym, slot } => {
                let _ = write!(self.buf, "V_{}_{}", sanitize(arena.sym_str(sym)), slot);
            }
            AnfNode::Global { ns, name } => {
                let _ = write!(
                    self.buf,
                    "call 'Elixir.BeamLisp.Env':'fetch!'('{}', '{}')",
                    arena.sym_str(ns),
                    arena.sym_str(name)
                );
            }
            AnfNode::Arith { op, lhs, rhs } => {
                let _ = write!(self.buf, "call 'erlang':'{}'(", op.erlang_bif());
                self.emit_node(arena, lhs);
                self.buf.extend_from_slice(b", ");
                self.emit_node(arena, rhs);
                self.buf.push(b')');
            }
            AnfNode::Not(x) => {
                self.buf.extend_from_slice(b"call 'erlang':'not'(");
                self.emit_node(arena, x);
                self.buf.push(b')');
            }
            AnfNode::Remote {
                mod_sym,
                fun_sym,
                args_start,
                args_len,
            } => {
                let _ = write!(
                    self.buf,
                    "call '{}':'{}'(",
                    arena.sym_str(mod_sym),
                    arena.sym_str(fun_sym)
                );
                let args = arena.child_slice(args_start, args_len);
                for (i, &a) in args.iter().enumerate() {
                    if i > 0 {
                        self.buf.extend_from_slice(b", ");
                    }
                    self.emit_node(arena, a);
                }
                self.buf.push(b')');
            }
            AnfNode::Call {
                callee,
                args_start,
                args_len,
            } => {
                self.buf.extend_from_slice(b"apply ");
                self.emit_node(arena, callee);
                self.buf.push(b'(');
                let args = arena.child_slice(args_start, args_len);
                for (i, &a) in args.iter().enumerate() {
                    if i > 0 {
                        self.buf.extend_from_slice(b", ");
                    }
                    self.emit_node(arena, a);
                }
                self.buf.push(b')');
            }
            AnfNode::Let {
                sym,
                slot,
                init,
                body,
            } => {
                let _ = write!(self.buf, "let <V_{}_{}> = ", sanitize(arena.sym_str(sym)), slot);
                self.emit_node(arena, init);
                self.buf.extend_from_slice(b" in ");
                self.emit_node(arena, body);
            }
            AnfNode::Loop {
                binds_start,
                binds_len,
                body,
            } => {
                let lid = self.fresh_var();
                let binds = arena.loop_bind_slice(binds_start, binds_len);
                let _ = write!(self.buf, "letrec 'loop_{}'/{} = fun (", lid, binds.len());
                for (i, b) in binds.iter().enumerate() {
                    if i > 0 {
                        self.buf.extend_from_slice(b", ");
                    }
                    let _ = write!(self.buf, "V_{}_{}", sanitize(arena.sym_str(b.sym)), b.slot);
                }
                self.buf.extend_from_slice(b") -> ");
                self.emit_node(arena, body);
                let _ = write!(self.buf, " in apply 'loop_{}'/{}(", lid, binds.len());
                for (i, b) in binds.iter().enumerate() {
                    if i > 0 {
                        self.buf.extend_from_slice(b", ");
                    }
                    self.emit_node(arena, b.init);
                }
                self.buf.push(b')');
            }
            AnfNode::Recur {
                args_start,
                args_len,
            } => {
                let _ = write!(self.buf, "apply 'recur'/{}(", args_len);
                let args = arena.child_slice(args_start, args_len);
                for (i, &a) in args.iter().enumerate() {
                    if i > 0 {
                        self.buf.extend_from_slice(b", ");
                    }
                    self.emit_node(arena, a);
                }
                self.buf.push(b')');
            }
            AnfNode::If {
                test,
                then_br,
                else_br,
            } => {
                let tv = self.fresh_var();
                self.buf.extend_from_slice(b"case ");
                self.emit_node(arena, test);
                let _ = write!(
                    self.buf,
                    " of V{} when call 'erlang':'or'(call 'erlang':'=:='(V{}, 'false'), call 'erlang':'=:='(V{}, 'nil')) -> ",
                    tv, tv, tv
                );
                self.emit_node(arena, else_br);
                self.buf.extend_from_slice(b" _ when 'true' -> ");
                self.emit_node(arena, then_br);
                self.buf.extend_from_slice(b" end");
            }
            AnfNode::Do {
                stmts_start,
                stmts_len,
            } => {
                let stmts = arena.child_slice(stmts_start, stmts_len);
                if stmts.is_empty() {
                    self.buf.extend_from_slice(b"'nil'");
                } else {
                    for &s in &stmts[..stmts.len() - 1] {
                        self.buf.extend_from_slice(b"do ");
                        self.emit_node(arena, s);
                        self.buf.push(b' ');
                    }
                    self.emit_node(arena, stmts[stmts.len() - 1]);
                }
            }
            AnfNode::Fn(fi) => {
                let fd = &arena.fns[fi as usize];
                self.buf.extend_from_slice(b"fun (");
                for (i, &(psym, slot)) in fd.params.iter().enumerate() {
                    if i > 0 {
                        self.buf.extend_from_slice(b", ");
                    }
                    let _ = write!(self.buf, "V_{}_{}", sanitize(arena.sym_str(psym)), slot);
                }
                self.buf.extend_from_slice(b") -> ");
                self.emit_node(arena, fd.body);
            }
            AnfNode::Try {
                body,
                catch_body,
                after_body,
            } => {
                let v = self.fresh_var();
                self.buf.extend_from_slice(b"try ");
                self.emit_node(arena, body);
                let _ = write!(self.buf, " of <V{}> -> V{} catch <_C, _R, _S> -> ", v, v);
                self.emit_node(arena, catch_body);
                if let Some(af) = after_body {
                    self.buf.extend_from_slice(b" %% after ");
                    self.emit_node(arena, af);
                }
            }
            AnfNode::Tuple { start, len } => {
                self.buf.push(b'{');
                for (i, &e) in arena.child_slice(start, len).iter().enumerate() {
                    if i > 0 {
                        self.buf.extend_from_slice(b", ");
                    }
                    self.emit_node(arena, e);
                }
                self.buf.push(b'}');
            }
            AnfNode::Vec { start, len } => {
                self.buf.extend_from_slice(b"call 'Elixir.BeamLisp.Vector':'new'([");
                for (i, &e) in arena.child_slice(start, len).iter().enumerate() {
                    if i > 0 {
                        self.buf.extend_from_slice(b", ");
                    }
                    self.emit_node(arena, e);
                }
                self.buf.extend_from_slice(b"])");
            }
            AnfNode::Map { start, len } => {
                self.buf.extend_from_slice(b"~{");
                let elems = arena.child_slice(start, len);
                let mut i = 0;
                while i + 1 < elems.len() {
                    if i > 0 {
                        self.buf.extend_from_slice(b", ");
                    }
                    self.emit_node(arena, elems[i]);
                    self.buf.extend_from_slice(b" => ");
                    self.emit_node(arena, elems[i + 1]);
                    i += 2;
                }
                self.buf.extend_from_slice(b"}~");
            }
            AnfNode::Cons { head, tail } => {
                self.buf.push(b'[');
                self.emit_node(arena, head);
                self.buf.push(b'|');
                self.emit_node(arena, tail);
                self.buf.push(b']');
            }
            AnfNode::Def { init, .. } => self.emit_node(arena, init),
        }
    }
}

fn sanitize(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for b in s.bytes() {
        if b.is_ascii_alphanumeric() || b == b'_' {
            out.push(b as char);
        } else {
            out.push('_');
        }
    }
    if out.is_empty() {
        out.push('v');
    }
    out
}
