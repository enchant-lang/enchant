//! Bit-exact Erlang/OTP `erlang:phash2/1,2` (`make_hash2` from `erts/emulator/beam/utils.c`)
//! with BeamLisp runtime container parity (`BeamLisp.Vector` 32-way trie & `BeamLisp.Set`/`MapSet`).
//! Zero external crates.

use crate::value::{atom_name, HeapPayload, Value};

const HCONST: u32 = 0x9e37_79b9;
const HASH_RANGE_DEFAULT: u64 = 1u64 << 27; // 134_217_728

#[inline]
const fn hc(k: u32) -> u32 {
    HCONST.wrapping_mul(k)
}

#[inline]
fn mix(mut a: u32, mut b: u32, mut c: u32) -> (u32, u32, u32) {
    a = a.wrapping_sub(b).wrapping_sub(c);
    a ^= c >> 13;
    b = b.wrapping_sub(c).wrapping_sub(a);
    b ^= a << 8;
    c = c.wrapping_sub(a).wrapping_sub(b);
    c ^= b >> 13;
    a = a.wrapping_sub(b).wrapping_sub(c);
    a ^= c >> 12;
    b = b.wrapping_sub(c).wrapping_sub(a);
    b ^= a << 16;
    c = c.wrapping_sub(a).wrapping_sub(b);
    c ^= b >> 5;
    a = a.wrapping_sub(b).wrapping_sub(c);
    a ^= c >> 3;
    b = b.wrapping_sub(c).wrapping_sub(a);
    b ^= a << 10;
    c = c.wrapping_sub(a).wrapping_sub(b);
    c ^= b >> 15;
    (a, b, c)
}

#[inline]
fn u1(x: u32, a_const: u32, h: u32) -> u32 {
    mix(a_const.wrapping_add(x), a_const, h).2
}

#[inline]
fn u2(x: u32, y: u32, a_const: u32, h: u32) -> u32 {
    mix(a_const.wrapping_add(x), a_const.wrapping_add(y), h).2
}

#[inline]
fn pjw_atom(name: &str) -> u32 {
    let mut h: u32 = 0;
    for &b in name.as_bytes() {
        h = (h << 4).wrapping_add(b as u32);
        let g = h & 0xf000_0000;
        if g != 0 {
            h ^= g >> 24;
            h ^= g;
        }
    }
    h
}

fn block_hash(bs: &[u8], initval: u32) -> u32 {
    let mut a = HCONST;
    let mut b = HCONST;
    let mut c = initval;
    let len = bs.len();
    let mut i = 0usize;
    while len - i >= 12 {
        a = a.wrapping_add(
            (bs[i] as u32)
                | ((bs[i + 1] as u32) << 8)
                | ((bs[i + 2] as u32) << 16)
                | ((bs[i + 3] as u32) << 24),
        );
        b = b.wrapping_add(
            (bs[i + 4] as u32)
                | ((bs[i + 5] as u32) << 8)
                | ((bs[i + 6] as u32) << 16)
                | ((bs[i + 7] as u32) << 24),
        );
        c = c.wrapping_add(
            (bs[i + 8] as u32)
                | ((bs[i + 9] as u32) << 8)
                | ((bs[i + 10] as u32) << 16)
                | ((bs[i + 11] as u32) << 24),
        );
        let (na, nb, nc) = mix(a, b, c);
        a = na;
        b = nb;
        c = nc;
        i += 12;
    }
    c = c.wrapping_add(len as u32);
    let rem = len - i;
    if rem >= 11 { c = c.wrapping_add((bs[i + 10] as u32) << 24); }
    if rem >= 10 { c = c.wrapping_add((bs[i + 9] as u32) << 16); }
    if rem >= 9  { c = c.wrapping_add((bs[i + 8] as u32) << 8); }
    if rem >= 8  { b = b.wrapping_add((bs[i + 7] as u32) << 24); }
    if rem >= 7  { b = b.wrapping_add((bs[i + 6] as u32) << 16); }
    if rem >= 6  { b = b.wrapping_add((bs[i + 5] as u32) << 8); }
    if rem >= 5  { b = b.wrapping_add(bs[i + 4] as u32); }
    if rem >= 4  { a = a.wrapping_add((bs[i + 3] as u32) << 24); }
    if rem >= 3  { a = a.wrapping_add((bs[i + 2] as u32) << 16); }
    if rem >= 2  { a = a.wrapping_add((bs[i + 1] as u32) << 8); }
    if rem >= 1  { a = a.wrapping_add(bs[i] as u32); }
    mix(a, b, c).2
}

#[inline]
fn hash_atom(name: &str, h: u32) -> u32 {
    let p = pjw_atom(name);
    if h == 0 {
        p
    } else {
        u1(p, hc(3), h)
    }
}

#[inline]
fn hash_nil_list(h: u32) -> u32 {
    u1(2, hc(2), h)
}

#[inline]
fn hash_u32_small(n: u32, h: u32) -> u32 {
    u1(n, hc(1), h)
}

fn hash_int(n: i64, h: u32) -> u32 {
    if n >= 0 && n <= (u32::MAX as i64) {
        u1(n as u32, hc(1), h)
    } else {
        let neg = n < 0;
        let mag = n.unsigned_abs();
        let lo = mag as u32;
        let hi = (mag >> 32) as u32;
        let tag = if neg { hc(11) } else { hc(10) };
        if hi == 0 {
            u1(lo, tag, h)
        } else {
            u2(lo, hi, tag, h)
        }
    }
}

fn hash_bytes(bs: &[u8], h: u32) -> u32 {
    block_hash(bs, h.wrapping_add(hc(13)))
}

fn hash_beam_vec_items(xs: &[Value], h: u32) -> u32 {
    let n = xs.len();
    if n <= 32 {
        let mut cur = u1(n as u32, hc(9), h);
        for item in xs {
            cur = hash_value(item, cur);
        }
        cur
    } else {
        let tail_off = ((n - 1) >> 5) << 5;
        let mut shift: i64 = 5;
        let mut leaf_count = tail_off / 32;
        while leaf_count > 32 {
            shift += 5;
            leaf_count = (leaf_count + 31) / 32;
        }
        // {:bl_vec, len, shift, root, tail}
        let mut cur = u1(5, hc(9), h);
        cur = hash_atom("bl_vec", cur);
        cur = hash_int(n as i64, cur);
        cur = hash_int(shift, cur);
        cur = hash_trie_node(&xs[..tail_off], shift as u32, cur);
        let tail = &xs[tail_off..];
        cur = u1(tail.len() as u32, hc(9), cur);
        for item in tail {
            cur = hash_value(item, cur);
        }
        cur
    }
}

fn hash_trie_node(slice: &[Value], shift: u32, h: u32) -> u32 {
    let mut cur = u1(32, hc(9), h);
    if shift == 5 {
        let mut off = 0usize;
        for _ in 0..32 {
            if off < slice.len() {
                let end = (off + 32).min(slice.len());
                let chunk = &slice[off..end];
                cur = u1(chunk.len() as u32, hc(9), cur);
                for item in chunk {
                    cur = hash_value(item, cur);
                }
                off = end;
            } else {
                cur = hash_atom("nil", cur);
            }
        }
    } else {
        let child_span = 1usize << shift;
        let mut off = 0usize;
        for _ in 0..32 {
            if off < slice.len() {
                let end = (off + child_span).min(slice.len());
                cur = hash_trie_node(&slice[off..end], shift - 5, cur);
                off = end;
            } else {
                cur = hash_atom("nil", cur);
            }
        }
    }
    cur
}

fn hash_beam_vector(xs: &[Value], h: u32) -> u32 {
    // %{:__struct__ => :'Elixir.BeamLisp.Vector', :items => ..., :meta => nil}
    let base = u1(3, hc(16), h);
    let e1 = hash_atom("Elixir.BeamLisp.Vector", hash_atom("__struct__", 0));
    let e2 = hash_beam_vec_items(xs, hash_atom("items", 0));
    let e3 = hash_atom("nil", hash_atom("meta", 0));
    u1(e1 ^ e2 ^ e3, hc(19), base)
}

fn hash_beam_set(xs: &[Value], h: u32) -> u32 {
    // %{:__struct__ => :'Elixir.BeamLisp.Set', :members => %{:__struct__ => :'Elixir.MapSet', :map => %{x => []}}}
    let inner_map_h = |seed: u32| -> u32 {
        let base = u1(xs.len() as u32, hc(16), seed);
        if xs.is_empty() {
            return base;
        }
        let mut comb: u32 = 0;
        for x in xs {
            comb ^= hash_nil_list(hash_value(x, 0));
        }
        u1(comb, hc(19), base)
    };
    let mapset_h = |seed: u32| -> u32 {
        let base = u1(2, hc(16), seed);
        let m1 = hash_atom("Elixir.MapSet", hash_atom("__struct__", 0));
        let m2 = inner_map_h(hash_atom("map", 0));
        u1(m1 ^ m2, hc(19), base)
    };
    let base = u1(2, hc(16), h);
    let s1 = hash_atom("Elixir.BeamLisp.Set", hash_atom("__struct__", 0));
    let s2 = mapset_h(hash_atom("members", 0));
    u1(s1 ^ s2, hc(19), base)
}

pub fn hash_value(v: &Value, h: u32) -> u32 {
    if v.is_nil() {
        return hash_atom("nil", h);
    }
    if let Some(b) = v.as_bool() {
        return hash_atom(if b { "true" } else { "false" }, h);
    }
    if v.is_empty_list() {
        return hash_nil_list(h);
    }
    if let Some(n) = v.as_int() {
        return hash_int(n, h);
    }
    if let Some(f) = v.as_float() {
        let f_norm = if f == 0.0 { 0.0f64 } else { f };
        let bits = f_norm.to_bits();
        let lo = bits as u32;
        let hi = (bits >> 32) as u32;
        return u2(hi, lo, hc(12), h);
    }
    if let Some(a) = v.as_atom() {
        return hash_atom(&atom_name(a), h);
    }
    if !v.is_heap_ref() {
        if let Some(s) = v.as_str_owned() {
            return hash_bytes(s.as_bytes(), h);
        }
    }
    if let Some(heap) = v.as_heap() {
        match &heap.payload {
            HeapPayload::Str { buf, start, len } | HeapPayload::Bytes { buf, start, len } => {
                return hash_bytes(&buf[*start as usize..(*start + *len) as usize], h);
            }
            HeapPayload::Int64(n) => return hash_int(*n, h),
            HeapPayload::Tuple(xs) => {
                let mut cur = u1(xs.len() as u32, hc(9), h);
                for el in xs.iter() {
                    cur = hash_value(el, cur);
                }
                return cur;
            }
            HeapPayload::Vec(xs) => return hash_beam_vector(xs, h),
            HeapPayload::Set(_) => return hash_beam_set(&v.set_elems(), h),
            HeapPayload::Cons(hd, tl) => {
                let mut cur = hash_value(hd, h);
                let mut rest = tl.clone();
                while let Some(rh) = rest.as_heap() {
                    if let HeapPayload::Cons(h2, t2) = &rh.payload {
                        cur = hash_value(h2, cur);
                        rest = t2.clone();
                    } else {
                        return hash_value(&rest, cur);
                    }
                }
                return hash_value(&rest, cur);
            }
            HeapPayload::ChampMap(_) | HeapPayload::ShapeMap { .. } => {
                let entries = v.map_entries();
                let base = u1(entries.len() as u32, hc(16), h);
                if entries.is_empty() {
                    return base;
                }
                let mut comb: u32 = 0;
                for (k, val) in &entries {
                    comb ^= hash_value(val, hash_value(k, 0));
                }
                return u1(comb, hc(19), base);
            }
            HeapPayload::Pid(p) => return hash_u32_small(*p as u32, h),
            HeapPayload::Ref(r) => return hash_u32_small(*r as u32, h),
            _ => {}
        }
    }
    hash_u32_small(0, h)
}

pub fn phash2(v: &Value, range: Option<i64>) -> i64 {
    let raw = hash_value(v, 0) as u64;
    let r = range
        .map(|n| if n <= 0 { HASH_RANGE_DEFAULT } else { n as u64 })
        .unwrap_or(HASH_RANGE_DEFAULT);
    if r == HASH_RANGE_DEFAULT {
        (raw & (HASH_RANGE_DEFAULT - 1)) as i64
    } else if r.is_power_of_two() && r <= (1u64 << 32) {
        (raw & (r - 1)) as i64
    } else {
        (raw % r) as i64
    }
}
