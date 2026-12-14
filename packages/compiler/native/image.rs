//! Pre-linked `.blimg` binary snapshot mapped via `mmap(MAP_PRIVATE)`.
//!
//! Replaces ERTS + Elixir + ~40 OTP apps + ~60 pinned host BEAM loads + init replay
//! (~1.05 s, 150-160 MB RSS) with a single memory-mapped read-only image:
//!   - Linux demand-pages ONLY pages actually touched by the command
//!   - Multiple concurrent `bl` processes share the same physical RssFile pages!

use crate::mem::{mmap, munmap, MAP_FAILED, MAP_PRIVATE, PROT_READ};
use crate::value::{preload_atoms, snapshot_atoms};
use crate::vm::{BytecodeFn, BytecodeModule, ConstVal, Op};
use crate::anf::ArithOp;
use std::collections::HashMap;
use std::fs::{File, OpenOptions};
use std::io::Write;
use std::os::unix::io::AsRawFd;
use std::path::Path;

const MAGIC: &[u8; 8] = b"BLIMG001";

/// Format of `.blimg`:
///   [0..8]   MAGIC "BLIMG001"
///   [8..12]  u32 atom_count
///   [12..16] u32 module_count
///   [16..20] u32 atoms_offset
///   [20..24] u32 modules_offset
///   [24..28] u32 padding_bytes (optional simulated cold stdlib payload, untouched unless paged!)
///   [28..32] u32 reserved
///   @atoms_offset:   [u16 len, utf8 bytes...] * atom_count
///   @modules_offset: serialized BytecodeModules
///   @page-aligned cold stdlib section (demonstrates demand-paging: mapped into VA space,
///    zero RSS cost unless actually read!)
pub struct MappedImage {
    ptr: *const u8,
    len: usize,
}

impl MappedImage {
    pub fn open(path: &Path) -> Result<Self, String> {
        let file = File::open(path).map_err(|e| format!("open image: {}", e))?;
        let meta = file.metadata().map_err(|e| format!("stat image: {}", e))?;
        let len = meta.len() as usize;
        if len < 32 {
            return Err("image too small".to_string());
        }
        let ptr = unsafe {
            mmap(
                std::ptr::null_mut(),
                len,
                PROT_READ,
                MAP_PRIVATE,
                file.as_raw_fd(),
                0,
            )
        };
        if ptr == MAP_FAILED {
            return Err("mmap failed on .blimg".to_string());
        }
        let slice = unsafe { std::slice::from_raw_parts(ptr as *const u8, len) };
        if &slice[0..8] != MAGIC {
            unsafe { munmap(ptr, len) };
            return Err("invalid .blimg magic".to_string());
        }
        Ok(Self {
            ptr: ptr as *const u8,
            len,
        })
    }

    pub fn size_bytes(&self) -> usize {
        self.len
    }

    fn bytes(&self) -> &[u8] {
        unsafe { std::slice::from_raw_parts(self.ptr, self.len) }
    }

    /// Load ONLY the header + active atom table + requested boot module (cold stdlib pages stay unmapped!).
    pub fn load_boot(&self) -> Result<(usize, Vec<BytecodeModule>), String> {
        let b = self.bytes();
        let atom_count = u32::from_le_bytes(b[8..12].try_into().unwrap()) as usize;
        let mod_count = u32::from_le_bytes(b[12..16].try_into().unwrap()) as usize;
        let atoms_off = u32::from_le_bytes(b[16..20].try_into().unwrap()) as usize;
        let mods_off = u32::from_le_bytes(b[20..24].try_into().unwrap()) as usize;

        let mut pos = atoms_off;
        let mut atoms = Vec::with_capacity(atom_count);
        for _ in 0..atom_count {
            let l = u16::from_le_bytes(b[pos..pos + 2].try_into().unwrap()) as usize;
            pos += 2;
            let s = std::str::from_utf8(&b[pos..pos + l]).unwrap_or("").to_string();
            pos += l;
            atoms.push(s);
        }
        preload_atoms(&atoms);

        let mut pos = mods_off;
        let mut modules = Vec::with_capacity(mod_count);
        for _ in 0..mod_count {
            let (m, next_pos) = decode_module(b, pos)?;
            pos = next_pos;
            modules.push(m);
        }
        Ok((atom_count, modules))
    }
}

impl Drop for MappedImage {
    fn drop(&mut self) {
        unsafe {
            munmap(self.ptr as *mut std::ffi::c_void, self.len);
        }
    }
}

pub fn write_image(
    path: &Path,
    modules: &[BytecodeModule],
    cold_stdlib_blob: &[u8],
) -> Result<usize, String> {
    let atoms = snapshot_atoms();
    let mut out = Vec::with_capacity(64 * 1024 + cold_stdlib_blob.len());
    out.extend_from_slice(MAGIC);
    out.extend_from_slice(&(atoms.len() as u32).to_le_bytes());
    out.extend_from_slice(&(modules.len() as u32).to_le_bytes());
    let header_patch = out.len();
    out.extend_from_slice(&0u32.to_le_bytes()); // atoms_off
    out.extend_from_slice(&0u32.to_le_bytes()); // mods_off
    out.extend_from_slice(&(cold_stdlib_blob.len() as u32).to_le_bytes());
    out.extend_from_slice(&0u32.to_le_bytes());

    let atoms_off = out.len() as u32;
    for a in &atoms {
        let ab = a.as_bytes();
        out.extend_from_slice(&(ab.len() as u16).to_le_bytes());
        out.extend_from_slice(ab);
    }

    let mods_off = out.len() as u32;
    for m in modules {
        encode_module(m, &mut out);
    }

    // Page-align cold stdlib payload (e.g. compiled core/std/lib chunks) so OS demand-paging
    // skips every untouched 4 KB page on cold `bl run '(println 1)'`!
    while out.len() % 4096 != 0 {
        out.push(0);
    }
    out.extend_from_slice(cold_stdlib_blob);

    out[header_patch..header_patch + 4].copy_from_slice(&atoms_off.to_le_bytes());
    out[header_patch + 4..header_patch + 8].copy_from_slice(&mods_off.to_le_bytes());

    let mut f = OpenOptions::new()
        .create(true)
        .write(true)
        .truncate(true)
        .open(path)
        .map_err(|e| format!("create image: {}", e))?;
    f.write_all(&out).map_err(|e| format!("write image: {}", e))?;
    Ok(out.len())
}

fn encode_str(s: &str, out: &mut Vec<u8>) {
    let b = s.as_bytes();
    out.extend_from_slice(&(b.len() as u32).to_le_bytes());
    out.extend_from_slice(b);
}

fn decode_str(b: &[u8], pos: usize) -> (String, usize) {
    let l = u32::from_le_bytes(b[pos..pos + 4].try_into().unwrap()) as usize;
    let s = std::str::from_utf8(&b[pos + 4..pos + 4 + l])
        .unwrap_or("")
        .to_string();
    (s, pos + 4 + l)
}

fn encode_module(m: &BytecodeModule, out: &mut Vec<u8>) {
    encode_str(&m.ns, out);
    out.extend_from_slice(&(m.funcs.len() as u32).to_le_bytes());
    let init_tag: i32 = m.init_fn.map(|i| i as i32).unwrap_or(-1);
    out.extend_from_slice(&init_tag.to_le_bytes());
    for f in &m.funcs {
        encode_str(&f.name, out);
        out.push(f.arity);
        out.extend_from_slice(&f.num_regs.to_le_bytes());
        out.extend_from_slice(&(f.consts.len() as u32).to_le_bytes());
        for c in &f.consts {
            match c {
                ConstVal::Nil => out.push(0),
                ConstVal::Bool(false) => out.push(1),
                ConstVal::Bool(true) => out.push(2),
                ConstVal::Int(n) => {
                    out.push(3);
                    out.extend_from_slice(&n.to_le_bytes());
                }
                ConstVal::Float(v) => {
                    out.push(4);
                    out.extend_from_slice(&v.to_le_bytes());
                }
                ConstVal::Atom(s) => {
                    out.push(5);
                    encode_str(s, out);
                }
                ConstVal::Str(s) => {
                    out.push(6);
                    encode_str(s, out);
                }
                ConstVal::EmptyList => out.push(7),
            }
        }
        out.extend_from_slice(&(f.code.len() as u32).to_le_bytes());
        for op in &f.code {
            match op {
                Op::LoadConst(d, c) => {
                    out.push(0);
                    out.extend_from_slice(&d.to_le_bytes());
                    out.extend_from_slice(&c.to_le_bytes());
                }
                Op::Move(d, s) => {
                    out.push(1);
                    out.extend_from_slice(&d.to_le_bytes());
                    out.extend_from_slice(&s.to_le_bytes());
                }
                Op::Arith(a, d, l, r) => {
                    out.push(2);
                    out.push(*a as u8);
                    out.extend_from_slice(&d.to_le_bytes());
                    out.extend_from_slice(&l.to_le_bytes());
                    out.extend_from_slice(&r.to_le_bytes());
                }
                Op::Not(d, s) => {
                    out.push(3);
                    out.extend_from_slice(&d.to_le_bytes());
                    out.extend_from_slice(&s.to_le_bytes());
                }
                Op::JumpIfFalse(c, o) => {
                    out.push(4);
                    out.extend_from_slice(&c.to_le_bytes());
                    out.extend_from_slice(&o.to_le_bytes());
                }
                Op::Jump(o) => {
                    out.push(5);
                    out.extend_from_slice(&o.to_le_bytes());
                }
                Op::CallBuiltin(b, d, base, argc) => {
                    out.push(6);
                    out.push(*b);
                    out.extend_from_slice(&d.to_le_bytes());
                    out.extend_from_slice(&base.to_le_bytes());
                    out.push(*argc);
                }
                Op::CallFn(fid, d, base, argc) => {
                    out.push(7);
                    out.extend_from_slice(&fid.to_le_bytes());
                    out.extend_from_slice(&d.to_le_bytes());
                    out.extend_from_slice(&base.to_le_bytes());
                    out.push(*argc);
                }
                Op::Return(s) => {
                    out.push(8);
                    out.extend_from_slice(&s.to_le_bytes());
                }
            }
        }
    }
}

fn decode_module(b: &[u8], mut pos: usize) -> Result<(BytecodeModule, usize), String> {
    let (ns, np) = decode_str(b, pos);
    pos = np;
    let fn_count = u32::from_le_bytes(b[pos..pos + 4].try_into().unwrap()) as usize;
    pos += 4;
    let init_tag = i32::from_le_bytes(b[pos..pos + 4].try_into().unwrap());
    pos += 4;
    let init_fn = if init_tag >= 0 {
        Some(init_tag as u16)
    } else {
        None
    };

    let mut funcs = Vec::with_capacity(fn_count);
    let mut by_name = HashMap::with_capacity(fn_count);
    for i in 0..fn_count {
        let (name, np) = decode_str(b, pos);
        pos = np;
        let arity = b[pos];
        pos += 1;
        let num_regs = u16::from_le_bytes(b[pos..pos + 2].try_into().unwrap());
        pos += 2;
        let ccount = u32::from_le_bytes(b[pos..pos + 4].try_into().unwrap()) as usize;
        pos += 4;
        let mut consts = Vec::with_capacity(ccount);
        for _ in 0..ccount {
            let tag = b[pos];
            pos += 1;
            let cv = match tag {
                0 => ConstVal::Nil,
                1 => ConstVal::Bool(false),
                2 => ConstVal::Bool(true),
                3 => {
                    let n = i64::from_le_bytes(b[pos..pos + 8].try_into().unwrap());
                    pos += 8;
                    ConstVal::Int(n)
                }
                4 => {
                    let v = f64::from_le_bytes(b[pos..pos + 8].try_into().unwrap());
                    pos += 8;
                    ConstVal::Float(v)
                }
                5 => {
                    let (s, np) = decode_str(b, pos);
                    pos = np;
                    ConstVal::Atom(s)
                }
                6 => {
                    let (s, np) = decode_str(b, pos);
                    pos = np;
                    ConstVal::Str(s)
                }
                _ => ConstVal::EmptyList,
            };
            consts.push(cv);
        }
        let opcount = u32::from_le_bytes(b[pos..pos + 4].try_into().unwrap()) as usize;
        pos += 4;
        let mut code = Vec::with_capacity(opcount);
        for _ in 0..opcount {
            let tag = b[pos];
            pos += 1;
            let op = match tag {
                0 => {
                    let d = u16::from_le_bytes(b[pos..pos + 2].try_into().unwrap());
                    let c = u16::from_le_bytes(b[pos + 2..pos + 4].try_into().unwrap());
                    pos += 4;
                    Op::LoadConst(d, c)
                }
                1 => {
                    let d = u16::from_le_bytes(b[pos..pos + 2].try_into().unwrap());
                    let s = u16::from_le_bytes(b[pos + 2..pos + 4].try_into().unwrap());
                    pos += 4;
                    Op::Move(d, s)
                }
                2 => {
                    let a = match b[pos] {
                        0 => ArithOp::Add,
                        1 => ArithOp::Sub,
                        2 => ArithOp::Mul,
                        3 => ArithOp::Div,
                        4 => ArithOp::Quot,
                        5 => ArithOp::Rem,
                        6 => ArithOp::Lt,
                        7 => ArithOp::Le,
                        8 => ArithOp::Gt,
                        9 => ArithOp::Ge,
                        10 => ArithOp::Eq,
                        _ => ArithOp::Neq,
                    };
                    let d = u16::from_le_bytes(b[pos + 1..pos + 3].try_into().unwrap());
                    let l = u16::from_le_bytes(b[pos + 3..pos + 5].try_into().unwrap());
                    let r = u16::from_le_bytes(b[pos + 5..pos + 7].try_into().unwrap());
                    pos += 7;
                    Op::Arith(a, d, l, r)
                }
                3 => {
                    let d = u16::from_le_bytes(b[pos..pos + 2].try_into().unwrap());
                    let s = u16::from_le_bytes(b[pos + 2..pos + 4].try_into().unwrap());
                    pos += 4;
                    Op::Not(d, s)
                }
                4 => {
                    let c = u16::from_le_bytes(b[pos..pos + 2].try_into().unwrap());
                    let o = i32::from_le_bytes(b[pos + 2..pos + 6].try_into().unwrap());
                    pos += 6;
                    Op::JumpIfFalse(c, o)
                }
                5 => {
                    let o = i32::from_le_bytes(b[pos..pos + 4].try_into().unwrap());
                    pos += 4;
                    Op::Jump(o)
                }
                6 => {
                    let bid = b[pos];
                    let d = u16::from_le_bytes(b[pos + 1..pos + 3].try_into().unwrap());
                    let base = u16::from_le_bytes(b[pos + 3..pos + 5].try_into().unwrap());
                    let argc = b[pos + 5];
                    pos += 6;
                    Op::CallBuiltin(bid, d, base, argc)
                }
                7 => {
                    let fid = u16::from_le_bytes(b[pos..pos + 2].try_into().unwrap());
                    let d = u16::from_le_bytes(b[pos + 2..pos + 4].try_into().unwrap());
                    let base = u16::from_le_bytes(b[pos + 4..pos + 6].try_into().unwrap());
                    let argc = b[pos + 6];
                    pos += 7;
                    Op::CallFn(fid, d, base, argc)
                }
                _ => {
                    let s = u16::from_le_bytes(b[pos..pos + 2].try_into().unwrap());
                    pos += 2;
                    Op::Return(s)
                }
            };
            code.push(op);
        }
        by_name.insert(name.clone(), i as u16);
        funcs.push(BytecodeFn {
            name,
            arity,
            num_regs,
            code,
            consts,
        });
    }
    Ok((
        BytecodeModule {
            ns,
            funcs,
            by_name,
            init_fn,
        },
        pos,
    ))
}
