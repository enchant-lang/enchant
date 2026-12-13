//! Tier-0 Register Bytecode Compiler & VM over 64-bit NaN-boxed Values.
//!
//! Replaces throwaway BEAM eval modules (which leak code space and compile each
//! defn 3 times) with sub-millisecond bytecode compilation and droppable chunks.

use crate::anf::{AnfArena, AnfNode, ArithOp, CompiledUnit, LitVal, NodeId};
use crate::value::{HeapPayload, Value};
use std::collections::HashMap;
use std::sync::Arc;

#[derive(Debug, Clone)]
pub enum Op {
    LoadConst(u16, u16),       // dst, const_idx
    Move(u16, u16),            // dst, src
    Arith(ArithOp, u16, u16, u16), // op, dst, lhs, rhs
    Not(u16, u16),             // dst, src
    JumpIfFalse(u16, i32),     // cond_reg, rel_offset
    Jump(i32),                 // rel_offset
    CallBuiltin(u8, u16, u16, u8), // builtin_id, dst, arg_base, argc
    CallFn(u16, u16, u16, u8), // func_id, dst, arg_base, argc
    Return(u16),               // src
}

pub const BUILTIN_PRINTLN: u8 = 1;
pub const BUILTIN_EMPTY: u8 = 2;
pub const BUILTIN_HD: u8 = 3;
pub const BUILTIN_TL: u8 = 4;
pub const BUILTIN_REM: u8 = 5;
pub const BUILTIN_STR: u8 = 6;

#[derive(Debug, Clone)]
pub struct BytecodeFn {
    pub name: String,
    pub arity: u8,
    pub num_regs: u16,
    pub code: Vec<Op>,
    pub consts: Vec<ConstVal>,
}

#[derive(Debug, Clone)]
pub enum ConstVal {
    Nil,
    Bool(bool),
    Int(i64),
    Float(f64),
    Atom(String),
    Str(String),
    EmptyList,
}

impl ConstVal {
    pub fn to_value(&self) -> Value {
        match self {
            ConstVal::Nil => Value::nil(),
            ConstVal::Bool(b) => Value::bool(*b),
            ConstVal::Int(n) => Value::int(*n),
            ConstVal::Float(f) => Value::float(*f),
            ConstVal::Atom(s) => Value::keyword(s),
            ConstVal::Str(s) => Value::string(s),
            ConstVal::EmptyList => Value::empty_list(),
        }
    }
}

#[derive(Debug, Clone)]
pub struct BytecodeModule {
    pub ns: String,
    pub funcs: Vec<BytecodeFn>,
    pub by_name: HashMap<String, u16>,
    pub init_fn: Option<u16>,
}

struct FnCompiler<'a> {
    arena: &'a AnfArena,
    fn_map: &'a HashMap<String, u16>,
    code: Vec<Op>,
    consts: Vec<ConstVal>,
    next_reg: u16,
    max_reg: u16,
    loop_stack: Vec<(usize, Vec<u16>)>, // (loop_pc, bind_regs)
}

impl<'a> FnCompiler<'a> {
    fn new(arena: &'a AnfArena, fn_map: &'a HashMap<String, u16>, base_regs: u16) -> Self {
        Self {
            arena,
            fn_map,
            code: Vec::with_capacity(64),
            consts: Vec::with_capacity(16),
            next_reg: base_regs,
            max_reg: base_regs,
            loop_stack: Vec::new(),
        }
    }

    fn alloc_reg(&mut self) -> u16 {
        let r = self.next_reg;
        self.next_reg += 1;
        if self.next_reg > self.max_reg {
            self.max_reg = self.next_reg;
        }
        r
    }

    fn add_const(&mut self, c: ConstVal) -> u16 {
        let idx = self.consts.len() as u16;
        self.consts.push(c);
        idx
    }

    fn emit_expr(&mut self, id: NodeId, dst: u16) {
        match self.arena.node(id) {
            AnfNode::Lit(lv) => {
                let c = match lv {
                    LitVal::Nil => ConstVal::Nil,
                    LitVal::Bool(b) => ConstVal::Bool(b),
                    LitVal::Int(n) => ConstVal::Int(n),
                    LitVal::Float(f) => ConstVal::Float(f),
                    LitVal::Atom(a) => ConstVal::Atom(crate::value::atom_name(a)),
                    LitVal::Str(s) => ConstVal::Str(self.arena.sym_str(s).to_string()),
                    LitVal::EmptyList => ConstVal::EmptyList,
                };
                let ci = self.add_const(c);
                self.code.push(Op::LoadConst(dst, ci));
            }
            AnfNode::Var { slot, .. } => {
                if slot != dst {
                    self.code.push(Op::Move(dst, slot));
                }
            }
            AnfNode::Not(x) => {
                let r = self.alloc_reg();
                self.emit_expr(x, r);
                self.code.push(Op::Not(dst, r));
            }
            AnfNode::Arith { op, lhs, rhs } => {
                let saved = self.next_reg;
                let r1 = self.alloc_reg();
                let r2 = self.alloc_reg();
                self.emit_expr(lhs, r1);
                self.emit_expr(rhs, r2);
                self.code.push(Op::Arith(op, dst, r1, r2));
                self.next_reg = saved;
            }
            AnfNode::Let { slot, init, body, .. } => {
                if slot >= self.next_reg {
                    self.next_reg = slot + 1;
                    if self.next_reg > self.max_reg {
                        self.max_reg = self.next_reg;
                    }
                }
                self.emit_expr(init, slot);
                self.emit_expr(body, dst);
            }
            AnfNode::If { test, then_br, else_br } => {
                let saved = self.next_reg;
                let rt = self.alloc_reg();
                self.emit_expr(test, rt);
                let jf_pc = self.code.len();
                self.code.push(Op::JumpIfFalse(rt, 0));
                self.next_reg = saved;
                self.emit_expr(then_br, dst);
                let jmp_pc = self.code.len();
                self.code.push(Op::Jump(0));
                let else_pc = self.code.len();
                self.code[jf_pc] = Op::JumpIfFalse(rt, (else_pc as i32) - (jf_pc as i32));
                self.emit_expr(else_br, dst);
                let end_pc = self.code.len();
                self.code[jmp_pc] = Op::Jump((end_pc as i32) - (jmp_pc as i32));
            }
            AnfNode::Do { stmts_start, stmts_len } => {
                let stmts = self.arena.child_slice(stmts_start, stmts_len).to_vec();
                if stmts.is_empty() {
                    let ci = self.add_const(ConstVal::Nil);
                    self.code.push(Op::LoadConst(dst, ci));
                } else {
                    for &s in &stmts[..stmts.len() - 1] {
                        let tmp = self.alloc_reg();
                        self.emit_expr(s, tmp);
                    }
                    self.emit_expr(stmts[stmts.len() - 1], dst);
                }
            }
            AnfNode::Loop { binds_start, binds_len, body } => {
                let binds = self.arena.loop_bind_slice(binds_start, binds_len).to_vec();
                let mut regs = Vec::with_capacity(binds.len());
                for b in &binds {
                    if b.slot >= self.next_reg {
                        self.next_reg = b.slot + 1;
                        if self.next_reg > self.max_reg {
                            self.max_reg = self.next_reg;
                        }
                    }
                    self.emit_expr(b.init, b.slot);
                    regs.push(b.slot);
                }
                let loop_pc = self.code.len();
                self.loop_stack.push((loop_pc, regs));
                self.emit_expr(body, dst);
                self.loop_stack.pop();
            }
            AnfNode::Recur { args_start, args_len } => {
                let args = self.arena.child_slice(args_start, args_len).to_vec();
                if let Some((loop_pc, bind_regs)) = self.loop_stack.last().cloned() {
                    let saved = self.next_reg;
                    let mut tmps = Vec::with_capacity(args.len());
                    for a in args {
                        let t = self.alloc_reg();
                        self.emit_expr(a, t);
                        tmps.push(t);
                    }
                    for (t, br) in tmps.into_iter().zip(bind_regs.into_iter()) {
                        self.code.push(Op::Move(br, t));
                    }
                    self.next_reg = saved;
                    let pc = self.code.len();
                    self.code.push(Op::Jump((loop_pc as i32) - (pc as i32)));
                }
            }
            AnfNode::Remote { mod_sym, fun_sym, args_start, args_len } => {
                let args = self.arena.child_slice(args_start, args_len).to_vec();
                let m = self.arena.sym_str(mod_sym);
                let f = self.arena.sym_str(fun_sym);
                let saved = self.next_reg;
                let base = self.next_reg;
                for _ in 0..args.len() {
                    self.alloc_reg();
                }
                for (i, a) in args.iter().enumerate() {
                    self.emit_expr(*a, base + i as u16);
                }
                let bid = match (m, f) {
                    ("ec.lang.collections.seq", "first") => Some(BUILTIN_HD),
                    ("ec.lang.collections.seq", "rest") => Some(BUILTIN_TL),
                    ("ec.lang.numbers", "rem") => Some(BUILTIN_REM),
                    _ => None,
                };
                if let Some(b) = bid {
                    self.code.push(Op::CallBuiltin(b, dst, base, args.len() as u8));
                } else {
                    let ci = self.add_const(ConstVal::Nil);
                    self.code.push(Op::LoadConst(dst, ci));
                }
                self.next_reg = saved;
            }
            AnfNode::Call { callee, args_start, args_len } => {
                let args = self.arena.child_slice(args_start, args_len).to_vec();
                let saved = self.next_reg;
                let base = self.next_reg;
                for _ in 0..args.len() {
                    self.alloc_reg();
                }
                for (i, a) in args.iter().enumerate() {
                    self.emit_expr(*a, base + i as u16);
                }
                if let AnfNode::Global { name, .. } = self.arena.node(callee) {
                    let fname = self.arena.sym_str(name);
                    match fname {
                        "println" => self.code.push(Op::CallBuiltin(BUILTIN_PRINTLN, dst, base, args.len() as u8)),
                        "empty?" => self.code.push(Op::CallBuiltin(BUILTIN_EMPTY, dst, base, args.len() as u8)),
                        "str" => self.code.push(Op::CallBuiltin(BUILTIN_STR, dst, base, args.len() as u8)),
                        _ => {
                            if let Some(&fid) = self.fn_map.get(fname) {
                                self.code.push(Op::CallFn(fid, dst, base, args.len() as u8));
                            } else {
                                let ci = self.add_const(ConstVal::Nil);
                                self.code.push(Op::LoadConst(dst, ci));
                            }
                        }
                    }
                }
                self.next_reg = saved;
            }
            _ => {
                let ci = self.add_const(ConstVal::Nil);
                self.code.push(Op::LoadConst(dst, ci));
            }
        }
    }
}

pub fn compile_bytecode(arena: &AnfArena, unit: &CompiledUnit) -> BytecodeModule {
    let mut by_name = HashMap::new();
    let mut fn_entries = Vec::new();
    for &def_id in &unit.defs {
        if let AnfNode::Def { name, init, .. } = arena.node(def_id) {
            if let AnfNode::Fn(fi) = arena.node(init) {
                let fname = arena.sym_str(name).to_string();
                let idx = fn_entries.len() as u16;
                by_name.insert(fname.clone(), idx);
                fn_entries.push((fname, fi));
            }
        }
    }

    let mut funcs = Vec::with_capacity(fn_entries.len() + 1);
    for (fname, fi) in fn_entries {
        let fd = &arena.fns[fi as usize];
        let base_regs = fd.max_slot.max(fd.params.len() as u16) + 2;
        let mut fc = FnCompiler::new(arena, &by_name, base_regs);
        let ret = fc.alloc_reg();
        fc.emit_expr(fd.body, ret);
        fc.code.push(Op::Return(ret));
        funcs.push(BytecodeFn {
            name: fname,
            arity: fd.params.len() as u8,
            num_regs: fc.max_reg + 1,
            code: fc.code,
            consts: fc.consts,
        });
    }

    let init_fn = if !unit.init_forms.is_empty() {
        let mut fc = FnCompiler::new(arena, &by_name, 8);
        let ret = fc.alloc_reg();
        for &n in &unit.init_forms {
            fc.emit_expr(n, ret);
        }
        fc.code.push(Op::Return(ret));
        let idx = funcs.len() as u16;
        funcs.push(BytecodeFn {
            name: "__init__".to_string(),
            arity: 0,
            num_regs: fc.max_reg + 1,
            code: fc.code,
            consts: fc.consts,
        });
        Some(idx)
    } else {
        None
    };

    BytecodeModule {
        ns: unit.ns.clone(),
        funcs,
        by_name,
        init_fn,
    }
}

pub struct Vm {
    pub silent_stdout: bool,
    pub last_output: String,
}

impl Vm {
    pub fn new(silent_stdout: bool) -> Self {
        Self {
            silent_stdout,
            last_output: String::new(),
        }
    }

    pub fn call(&mut self, module: &BytecodeModule, fn_idx: u16, args: &[Value]) -> Value {
        let f = &module.funcs[fn_idx as usize];
        let mut regs = vec![Value::nil(); f.num_regs as usize];
        for (i, a) in args.iter().enumerate() {
            if i < regs.len() {
                regs[i] = a.clone();
            }
        }
        let code = &f.code;
        let consts = &f.consts;
        let mut pc: usize = 0;

        loop {
            match &code[pc] {
                Op::LoadConst(dst, ci) => {
                    regs[*dst as usize] = consts[*ci as usize].to_value();
                    pc += 1;
                }
                Op::Move(dst, src) => {
                    regs[*dst as usize] = regs[*src as usize].clone();
                    pc += 1;
                }
                Op::Not(dst, src) => {
                    regs[*dst as usize] = Value::bool(!regs[*src as usize].is_truthy());
                    pc += 1;
                }
                Op::Arith(op, dst, l, r) => {
                    let a = regs[*l as usize].as_int().unwrap_or(0);
                    let b = regs[*r as usize].as_int().unwrap_or(0);
                    regs[*dst as usize] = match op {
                        ArithOp::Add => Value::int(a.wrapping_add(b)),
                        ArithOp::Sub => Value::int(a.wrapping_sub(b)),
                        ArithOp::Mul => Value::int(a.wrapping_mul(b)),
                        ArithOp::Div | ArithOp::Quot => Value::int(if b != 0 { a / b } else { 0 }),
                        ArithOp::Rem => Value::int(if b != 0 { a % b } else { 0 }),
                        ArithOp::Lt => Value::bool(a < b),
                        ArithOp::Le => Value::bool(a <= b),
                        ArithOp::Gt => Value::bool(a > b),
                        ArithOp::Ge => Value::bool(a >= b),
                        ArithOp::Eq => Value::bool(regs[*l as usize] == regs[*r as usize]),
                        ArithOp::Neq => Value::bool(regs[*l as usize] != regs[*r as usize]),
                    };
                    pc += 1;
                }
                Op::JumpIfFalse(cond, off) => {
                    if !regs[*cond as usize].is_truthy() {
                        pc = (pc as i32 + *off) as usize;
                    } else {
                        pc += 1;
                    }
                }
                Op::Jump(off) => {
                    pc = (pc as i32 + *off) as usize;
                }
                Op::CallBuiltin(bid, dst, base, argc) => {
                    let b = *base as usize;
                    let n = *argc as usize;
                    let res = match *bid {
                        BUILTIN_PRINTLN => {
                            let mut s = String::new();
                            for i in 0..n {
                                if i > 0 {
                                    s.push(' ');
                                }
                                s.push_str(&format!("{}", regs[b + i]));
                            }
                            if self.silent_stdout {
                                self.last_output = s;
                            } else {
                                println!("{}", s);
                            }
                            Value::nil()
                        }
                        BUILTIN_STR => {
                            let mut s = String::new();
                            for i in 0..n {
                                s.push_str(&format!("{}", regs[b + i]));
                            }
                            Value::string(&s)
                        }
                        BUILTIN_EMPTY => {
                            let v = &regs[b];
                            let is_empty = if v.is_empty_list() || v.is_nil() {
                                true
                            } else if let Some(h) = v.as_heap() {
                                match &h.payload {
                                    HeapPayload::Bytes { len, .. } | HeapPayload::Str { len, .. } => {
                                        *len == 0
                                    }
                                    HeapPayload::Vec(xs) => xs.is_empty(),
                                    _ => false,
                                }
                            } else {
                                false
                            };
                            Value::bool(is_empty)
                        }
                        BUILTIN_HD => {
                            let v = &regs[b];
                            if let Some(h) = v.as_heap() {
                                match &h.payload {
                                    HeapPayload::Bytes { buf, start, len } if *len > 0 => {
                                        Value::int(buf[*start as usize] as i64)
                                    }
                                    HeapPayload::Cons(hd, _) => hd.clone(),
                                    _ => Value::nil(),
                                }
                            } else {
                                Value::nil()
                            }
                        }
                        BUILTIN_TL => {
                            let v = &regs[b];
                            if let Some(h) = v.as_heap() {
                                match &h.payload {
                                    HeapPayload::Bytes { buf, start, len } if *len > 0 => {
                                        Value::bytes_arc(Arc::clone(buf), *start + 1, *len - 1)
                                    }
                                    HeapPayload::Cons(_, tl) => tl.clone(),
                                    _ => Value::empty_list(),
                                }
                            } else {
                                Value::empty_list()
                            }
                        }
                        BUILTIN_REM => {
                            let x = regs[b].as_int().unwrap_or(0);
                            let y = regs[b + 1].as_int().unwrap_or(1);
                            Value::int(x % y)
                        }
                        _ => Value::nil(),
                    };
                    regs[*dst as usize] = res;
                    pc += 1;
                }
                Op::CallFn(fid, dst, base, argc) => {
                    let b = *base as usize;
                    let n = *argc as usize;
                    let call_args: Vec<Value> = regs[b..b + n].to_vec();
                    regs[*dst as usize] = self.call(module, *fid, &call_args);
                    pc += 1;
                }
                Op::Return(src) => return regs[*src as usize].clone(),
            }
        }
    }
}
