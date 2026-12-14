// Native rationale: the bootstrap interpreter dispatches bytecode before Enchant code can run.
//! Register VM for trusted, compiler-produced bytecode.
use crate::arithmetic::ArithOp;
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
