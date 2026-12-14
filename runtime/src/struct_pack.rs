//! `ec.data.bytes/pack` and `ec.data.bytes/unpack` — fixed-width little-endian struct
//! packing, so Enchant can build and read C structs (KVM, virtio, ELF, cpio,
//! EROFS) without a byte-at-a-time loop.
//!
//! (ec.data.bytes/pack [:u32 1 :u64 2 :bytes b :zero 16 :pad-to 64])
//! (ec.data.bytes/unpack b 0 [:u32 :u64 4 :u16])  ; an integer skips that many bytes
//!   -> [u32 u64 u16]
//! (ec.data.bytes/u32 b off) and friends read one little-endian field.

use crate::value::{atom_name, HeapPayload, Value};

fn items(v: &Value) -> Vec<Value> {
    let mut out = Vec::new();
    if let Some(h) = v.as_heap() {
        match &h.payload {
            HeapPayload::Vec(xs) => out.extend(xs.iter().cloned()),
            HeapPayload::Cons(hd, tl) => {
                out.push(hd.clone());
                let mut cur = tl.clone();
                while let Some(ch) = cur.as_heap() {
                    if let HeapPayload::Cons(h2, t2) = &ch.payload {
                        out.push(h2.clone());
                        cur = t2.clone();
                    } else {
                        break;
                    }
                }
            }
            _ => {}
        }
    }
    out
}

fn kw(v: &Value) -> Option<String> {
    v.as_atom().map(atom_name)
}

fn width(t: &str) -> Option<usize> {
    Some(match t {
        "u8" | "i8" => 1,
        "u16" | "i16" => 2,
        "u32" | "i32" => 4,
        "u64" | "i64" => 8,
        _ => return None,
    })
}

fn bytes_of(v: &Value) -> Vec<u8> {
    if let Some(b) = v.as_bytes() {
        return b.to_vec();
    }
    if v.is_short_str() {
        let (buf, len) = v.short_str_bytes();
        return buf[..len].to_vec();
    }
    crate::host_ec::value_to_string_loose(v).into_bytes()
}

pub fn dispatch(name: &str, args: &[Value]) -> Result<Option<Value>, String> {
    let v = match name {
        "ec.data.bytes/pack" => {
            let spec = items(args.first().ok_or("ec.data.bytes/pack expects a field vector")?);
            let mut out: Vec<u8> = Vec::with_capacity(spec.len() * 4);
            let mut i = 0;
            while i < spec.len() {
                let t = kw(&spec[i]).ok_or_else(|| format!("ec.data.bytes/pack: field {} is not a keyword", i))?;
                let arg = spec.get(i + 1).ok_or_else(|| format!("ec.data.bytes/pack: :{} has no value", t))?;
                if let Some(n) = width(&t) {
                    let x = arg.as_int().ok_or_else(|| format!("ec.data.bytes/pack: :{} expects an integer", t))?;
                    out.extend_from_slice(&(x as u64).to_le_bytes()[..n]);
                } else {
                    match t.as_str() {
                        "bytes" => out.extend_from_slice(&bytes_of(arg)),
                        "zero" => out.resize(out.len() + arg.as_int().unwrap_or(0).max(0) as usize, 0),
                        "pad-to" => {
                            let n = arg.as_int().unwrap_or(0).max(0) as usize;
                            if out.len() < n {
                                out.resize(n, 0);
                            }
                        }
                        "align" => {
                            let a = arg.as_int().unwrap_or(1).max(1) as usize;
                            let n = out.len().div_ceil(a) * a;
                            out.resize(n, 0);
                        }
                        _ => return Err(format!("ec.data.bytes/pack: unknown field type :{}", t)),
                    }
                }
                i += 2;
            }
            Value::bytes(&out)
        }
        "ec.data.bytes/unpack" => {
            let input = args.first().ok_or("ec.data.bytes/unpack expects bytes")?;
            let owned;
            let raw: &[u8] = match input.as_bytes() {
                Some(b) => b,
                None => {
                    owned = bytes_of(input);
                    &owned
                }
            };
            let mut off = args.get(1).and_then(|v| v.as_int()).unwrap_or(0).max(0) as usize;
            let spec = items(args.get(2).ok_or("ec.data.bytes/unpack expects a field vector")?);
            let mut out = Vec::with_capacity(spec.len());
            for f in spec {
                if let Some(n) = f.as_int() {
                    off += n.max(0) as usize;
                    continue;
                }
                let t = kw(&f).ok_or("ec.data.bytes/unpack: fields are keywords or skip counts")?;
                let n = width(&t).ok_or_else(|| format!("ec.data.bytes/unpack: unknown field type :{}", t))?;
                out.push(read_int(raw, off, n, t.starts_with('i'))?);
                off += n;
            }
            Value::vec(out)
        }
        // Byte length of bytes or a string (count on a string counts characters).
        "ec.data.bytes/size" => Value::int(crate::host_ec::with_value_bytes(args.first().ok_or("ec.data.bytes/size expects bytes")?, |b| b.len()) as i64),
        // UTF-8 decode (invalid sequences become U+FFFD).
        "ec.data.bytes/to-string" => {
            let raw = bytes_of(args.first().ok_or("ec.data.bytes/to-string expects bytes")?);
            Value::string(&String::from_utf8_lossy(&raw))
        }
        "ec.data.bytes/u8" | "ec.data.bytes/u16" | "ec.data.bytes/u32" | "ec.data.bytes/u64" | "ec.data.bytes/i32" | "ec.data.bytes/i64" => {
            // Borrow the backing store: a field read must not copy the buffer.
            let t = &name["ec.data.bytes/".len()..];
            let input = args.first().ok_or_else(|| format!("{} expects bytes", name))?;
            let off = args.get(1).and_then(|v| v.as_int()).unwrap_or(0).max(0) as usize;
            crate::host_ec::with_value_bytes(input, |raw| read_int(raw, off, width(t).unwrap(), t.starts_with('i')))?
        }
        _ => return Ok(None),
    };
    Ok(Some(v))
}

fn read_int(raw: &[u8], off: usize, n: usize, signed: bool) -> Result<Value, String> {
    let s = raw.get(off..off + n).ok_or_else(|| format!("ec.data.bytes: field at {}+{} beyond {} bytes", off, n, raw.len()))?;
    let mut b = [0u8; 8];
    b[..n].copy_from_slice(s);
    let mut x = u64::from_le_bytes(b) as i64;
    if signed && n < 8 {
        let shift = 64 - 8 * n as u32;
        x = (x << shift) >> shift;
    }
    Ok(Value::int(x))
}
