//! Pure-Rust, zero-dependency RFC 8032 Ed25519, FIPS 180-4 SHA-512, and RFC 2104 HMAC-SHA256.
//! Keeps `enchant-native` at strictly 0 external crates.

use crate::host_ec::Sha256;

// ── Constant-time equality ───────────────────────────────────────────────────

pub fn ct_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (&x, &y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

// ── RFC 2104 HMAC-SHA256 ─────────────────────────────────────────────────────

pub fn hmac_sha256(key: &[u8], data: &[u8]) -> [u8; 32] {
    let mut k_block = [0u8; 64];
    if key.len() > 64 {
        let mut h = Sha256::new();
        h.update(key);
        let d = h.finalize();
        k_block[..32].copy_from_slice(&d);
    } else {
        k_block[..key.len()].copy_from_slice(key);
    }
    let mut i_pad = [0x36u8; 64];
    let mut o_pad = [0x5cu8; 64];
    for i in 0..64 {
        i_pad[i] ^= k_block[i];
        o_pad[i] ^= k_block[i];
    }
    let mut inner = Sha256::new();
    inner.update(&i_pad);
    inner.update(data);
    let inner_hash = inner.finalize();

    let mut outer = Sha256::new();
    outer.update(&o_pad);
    outer.update(&inner_hash);
    outer.finalize()
}

// ── FIPS 180-4 SHA-512 ───────────────────────────────────────────────────────

const SHA512_K: [u64; 80] = [
    0x428a2f98d728ae22, 0x7137449123ef65cd, 0xb5c0fbcfec4d3b2f, 0xe9b5dba58189dbbc,
    0x3956c25bf348b538, 0x59f111f1b605d019, 0x923f82a4af194f9b, 0xab1c5ed5da6d8118,
    0xd807aa98a3030242, 0x12835b0145706fbe, 0x243185be4ee4b28c, 0x550c7dc3d5ffb4e2,
    0x72be5d74f27b896f, 0x80deb1fe3b1696b1, 0x9bdc06a725c71235, 0xc19bf174cf692694,
    0xe49b69c19ef14ad2, 0xefbe4786384f25e3, 0x0fc19dc68b8cd5b5, 0x240ca1cc77ac9c65,
    0x2de92c6f592b0275, 0x4a7484aa6ea6e483, 0x5cb0a9dcbd41fbd4, 0x76f988da831153b5,
    0x983e5152ee66dfab, 0xa831c66d2db43210, 0xb00327c898fb213f, 0xbf597fc7beef0ee4,
    0xc6e00bf33da88fc2, 0xd5a79147930aa725, 0x06ca6351e003826f, 0x142929670a0e6e70,
    0x27b70a8546d22ffc, 0x2e1b21385c26c926, 0x4d2c6dfc5ac42aed, 0x53380d139d95b3df,
    0x650a73548baf63de, 0x766a0abb3c77b2a8, 0x81c2c92e47edaee6, 0x92722c851482353b,
    0xa2bfe8a14cf10364, 0xa81a664bbc423001, 0xc24b8b70d0f89791, 0xc76c51a30654be30,
    0xd192e819d6ef5218, 0xd69906245565a910, 0xf40e35855771202a, 0x106aa07032bbd1b8,
    0x19a4c116b8d2d0c8, 0x1e376c085141ab53, 0x2748774cdf8eeb99, 0x34b0bcb5e19b48a8,
    0x391c0cb3c5c95a63, 0x4ed8aa4ae3418acb, 0x5b9cca4f7763e373, 0x682e6ff3d6b2b8a3,
    0x748f82ee5defb2fc, 0x78a5636f43172f60, 0x84c87814a1f0ab72, 0x8cc702081a6439ec,
    0x90befffa23631e28, 0xa4506cebde82bde9, 0xbef9a3f7b2c67915, 0xc67178f2e372532b,
    0xca273eceea26619c, 0xd186b8c721c0c207, 0xeada7dd6cde0eb1e, 0xf57d4f7fee6ed178,
    0x06f067aa72176fba, 0x0a637dc5a2c898a6, 0x113f9804bef90dae, 0x1b710b35131c471b,
    0x28db77f523047d84, 0x32caab7b40c72493, 0x3c9ebe0a15c9bebc, 0x431d67c49c100d4c,
    0x4cc5d4becb3e42b6, 0x597f299cfc657e2a, 0x5fcb6fab3ad6faec, 0x6c44198c4a475817,
];

pub struct Sha512 {
    state: [u64; 8],
    buf: [u8; 128],
    buf_len: usize,
    total_bytes: u128,
}

impl Sha512 {
    pub fn new() -> Self {
        Self {
            state: [
                0x6a09e667f3bcc908, 0xbb67ae8584caa73b, 0x3c6ef372fe94f82b, 0xa54ff53a5f1d36f1,
                0x510e527fade682d1, 0x9b05688c2b3e6c1f, 0x1f83d9abfb41bd6b, 0x5be0cd19137e2179,
            ],
            buf: [0u8; 128],
            buf_len: 0,
            total_bytes: 0,
        }
    }

    fn compress(&mut self, block: &[u8; 128]) {
        let mut w = [0u64; 80];
        for i in 0..16 {
            w[i] = u64::from_be_bytes(block[i * 8..i * 8 + 8].try_into().unwrap());
        }
        for i in 16..80 {
            let s0 = w[i - 15].rotate_right(1) ^ w[i - 15].rotate_right(8) ^ (w[i - 15] >> 7);
            let s1 = w[i - 2].rotate_right(19) ^ w[i - 2].rotate_right(61) ^ (w[i - 2] >> 6);
            w[i] = w[i - 16].wrapping_add(s0).wrapping_add(w[i - 7]).wrapping_add(s1);
        }
        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut h] = self.state;
        for i in 0..80 {
            let s1 = e.rotate_right(14) ^ e.rotate_right(18) ^ e.rotate_right(41);
            let ch = (e & f) ^ ((!e) & g);
            let t1 = h.wrapping_add(s1).wrapping_add(ch).wrapping_add(SHA512_K[i]).wrapping_add(w[i]);
            let s0 = a.rotate_right(28) ^ a.rotate_right(34) ^ a.rotate_right(39);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let t2 = s0.wrapping_add(maj);
            h = g;
            g = f;
            f = e;
            e = d.wrapping_add(t1);
            d = c;
            c = b;
            b = a;
            a = t1.wrapping_add(t2);
        }
        self.state[0] = self.state[0].wrapping_add(a);
        self.state[1] = self.state[1].wrapping_add(b);
        self.state[2] = self.state[2].wrapping_add(c);
        self.state[3] = self.state[3].wrapping_add(d);
        self.state[4] = self.state[4].wrapping_add(e);
        self.state[5] = self.state[5].wrapping_add(f);
        self.state[6] = self.state[6].wrapping_add(g);
        self.state[7] = self.state[7].wrapping_add(h);
    }

    pub fn update(&mut self, data: &[u8]) {
        self.total_bytes += data.len() as u128;
        let mut idx = 0;
        if self.buf_len > 0 {
            let take = (128 - self.buf_len).min(data.len());
            self.buf[self.buf_len..self.buf_len + take].copy_from_slice(&data[..take]);
            self.buf_len += take;
            idx += take;
            if self.buf_len == 128 {
                let blk = self.buf;
                self.compress(&blk);
                self.buf_len = 0;
            }
        }
        while idx + 128 <= data.len() {
            let blk: [u8; 128] = data[idx..idx + 128].try_into().unwrap();
            self.compress(&blk);
            idx += 128;
        }
        if idx < data.len() {
            let rem = data.len() - idx;
            self.buf[..rem].copy_from_slice(&data[idx..]);
            self.buf_len = rem;
        }
    }

    pub fn finalize(mut self) -> [u8; 64] {
        let bits = self.total_bytes * 8;
        self.buf[self.buf_len] = 0x80;
        self.buf_len += 1;
        if self.buf_len > 112 {
            self.buf[self.buf_len..128].fill(0);
            let blk = self.buf;
            self.compress(&blk);
            self.buf_len = 0;
        }
        self.buf[self.buf_len..112].fill(0);
        self.buf[112..128].copy_from_slice(&bits.to_be_bytes());
        let blk = self.buf;
        self.compress(&blk);
        let mut out = [0u8; 64];
        for i in 0..8 {
            out[i * 8..i * 8 + 8].copy_from_slice(&self.state[i].to_be_bytes());
        }
        out
    }
}

pub fn sha512(parts: &[&[u8]]) -> [u8; 64] {
    let mut h = Sha512::new();
    for p in parts {
        h.update(p);
    }
    h.finalize()
}

// ── GF(2^255 - 19) using 16 signed 16-bit limbs (TweetNaCl style) ───────────

type Fe = [i64; 16];

const GF0: Fe = [0; 16];
const GF1: Fe = [1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
const D: Fe = [
    0x78a3, 0x1359, 0x4dca, 0x75eb, 0xd8ab, 0x4141, 0x0a4d, 0x0070,
    0xe898, 0x7779, 0x4079, 0x8cc7, 0xfe73, 0x2b6f, 0x6cee, 0x5203,
];
const D2: Fe = [
    0xf159, 0x26b2, 0x9b94, 0xebd6, 0xb156, 0x8283, 0x149a, 0x00e0,
    0xd130, 0xeef3, 0x80f2, 0x198e, 0xfce7, 0x56df, 0xd9dc, 0x2406,
];
const X_BASE: Fe = [
    0xd51a, 0x8f25, 0x2d60, 0xc956, 0xa7b2, 0x9525, 0xc760, 0x692c,
    0xdc5c, 0xfdd6, 0xe231, 0xc0a4, 0x53fe, 0xcd6e, 0x36d3, 0x2169,
];
const Y_BASE: Fe = [
    0x6658, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666,
    0x6666, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666,
];
const I_SQRT: Fe = [
    0xa0b0, 0x4a0e, 0x1b27, 0xc4ee, 0xe478, 0xad2f, 0x1806, 0x2f43,
    0xd7a7, 0x3dfb, 0x0099, 0x2b4d, 0xdf0b, 0x4fc1, 0x2480, 0x2b83,
];

fn car25519(o: &mut Fe) {
    for i in 0..16 {
        o[i] += 1i64 << 16;
        let c = o[i] >> 16;
        o[(i + 1) * (if i < 15 { 1 } else { 0 })] += c - 1 + 37 * (c - 1) * (if i == 15 { 1 } else { 0 });
        o[i] -= c << 16;
    }
}

fn sel25519(p: &mut Fe, q: &mut Fe, b: i64) {
    let c = !(b - 1);
    for i in 0..16 {
        let t = c & (p[i] ^ q[i]);
        p[i] ^= t;
        q[i] ^= t;
    }
}

fn pack25519(n: &Fe) -> [u8; 32] {
    let mut t = *n;
    car25519(&mut t);
    car25519(&mut t);
    car25519(&mut t);
    let mut m = [0i64; 16];
    for _ in 0..2 {
        m[0] = t[0] - 0xffed;
        for i in 1..15 {
            m[i] = t[i] - 0xffff - ((m[i - 1] >> 16) & 1);
            m[i - 1] &= 0xffff;
        }
        m[15] = t[15] - 0x7fff - ((m[14] >> 16) & 1);
        let b = (m[15] >> 16) & 1;
        m[14] &= 0xffff;
        sel25519(&mut t, &mut m, 1 - b);
    }
    let mut o = [0u8; 32];
    for i in 0..16 {
        o[2 * i] = (t[i] & 0xff) as u8;
        o[2 * i + 1] = ((t[i] >> 8) & 0xff) as u8;
    }
    o
}

fn unpack25519(n: &[u8; 32]) -> Fe {
    let mut o = [0i64; 16];
    for i in 0..16 {
        o[i] = (n[2 * i] as i64) + ((n[2 * i + 1] as i64) << 8);
    }
    o[15] &= 0x7fff;
    o
}

fn fe_add(a: &Fe, b: &Fe) -> Fe {
    let mut o = [0i64; 16];
    for i in 0..16 { o[i] = a[i] + b[i]; }
    o
}

fn fe_sub(a: &Fe, b: &Fe) -> Fe {
    let mut o = [0i64; 16];
    for i in 0..16 { o[i] = a[i] - b[i]; }
    o
}

fn fe_mul(a: &Fe, b: &Fe) -> Fe {
    let mut t = [0i64; 31];
    for i in 0..16 {
        for j in 0..16 {
            t[i + j] += a[i] * b[j];
        }
    }
    for i in 0..15 {
        t[i] += 38 * t[i + 16];
    }
    let mut o = [0i64; 16];
    o.copy_from_slice(&t[..16]);
    car25519(&mut o);
    car25519(&mut o);
    o
}

fn fe_sq(a: &Fe) -> Fe { fe_mul(a, a) }

fn fe_inv(i: &Fe) -> Fe {
    let mut c = *i;
    for a in (0..=253).rev() {
        c = fe_sq(&c);
        if a != 2 && a != 4 {
            c = fe_mul(&c, i);
        }
    }
    c
}

fn fe_pow2523(i: &Fe) -> Fe {
    let mut c = *i;
    for a in (0..=250).rev() {
        c = fe_sq(&c);
        if a != 1 {
            c = fe_mul(&c, i);
        }
    }
    c
}

fn par25519(a: &Fe) -> u8 {
    pack25519(a)[0] & 1
}

fn neq25519(a: &Fe, b: &Fe) -> bool {
    !ct_eq(&pack25519(a), &pack25519(b))
}

// ── Extended Twisted Edwards Curve Points [X, Y, Z, T] ───────────────────────

type Point = [Fe; 4];

fn pt_add(p: &mut Point, q: &Point) {
    let a = fe_sub(&p[1], &p[0]);
    let t = fe_sub(&q[1], &q[0]);
    let a = fe_mul(&a, &t);
    let b = fe_add(&p[0], &p[1]);
    let t = fe_add(&q[0], &q[1]);
    let b = fe_mul(&b, &t);
    let c = fe_mul(&p[3], &q[3]);
    let c = fe_mul(&c, &D2);
    let d = fe_mul(&p[2], &q[2]);
    let d = fe_add(&d, &d);
    let e = fe_sub(&b, &a);
    let f = fe_sub(&d, &c);
    let g = fe_add(&d, &c);
    let h = fe_add(&b, &a);
    p[0] = fe_mul(&e, &f);
    p[1] = fe_mul(&h, &g);
    p[2] = fe_mul(&g, &f);
    p[3] = fe_mul(&e, &h);
}

fn pt_cswap(p: &mut Point, q: &mut Point, b: i64) {
    for i in 0..4 {
        sel25519(&mut p[i], &mut q[i], b);
    }
}

fn pt_pack(p: &Point) -> [u8; 32] {
    let zi = fe_inv(&p[2]);
    let tx = fe_mul(&p[0], &zi);
    let ty = fe_mul(&p[1], &zi);
    let mut r = pack25519(&ty);
    r[31] ^= par25519(&tx) << 7;
    r
}

fn scalarmult(q: &Point, s: &[u8; 32]) -> Point {
    let mut p = [GF0, GF1, GF1, GF0];
    let mut q = *q;
    for i in (0..256).rev() {
        let b = ((s[i >> 3] >> (i & 7)) & 1) as i64;
        pt_cswap(&mut p, &mut q, b);
        pt_add(&mut q, &p);
        let p_copy = p;
        pt_add(&mut p, &p_copy);
        pt_cswap(&mut p, &mut q, b);
    }
    p
}

fn scalarbase(s: &[u8; 32]) -> Point {
    let q = [X_BASE, Y_BASE, GF1, fe_mul(&X_BASE, &Y_BASE)];
    scalarmult(&q, s)
}

fn unpackneg(p: &[u8; 32]) -> Option<Point> {
    let py = unpack25519(p);
    let pz = GF1;
    let num = fe_sub(&fe_sq(&py), &GF1);
    let den = fe_add(&fe_mul(&fe_sq(&py), &D), &GF1);
    let den2 = fe_sq(&den);
    let den4 = fe_sq(&den2);
    let den6 = fe_mul(&den4, &den2);
    let t = fe_mul(&den6, &num);
    let t = fe_mul(&t, &den);
    let t = fe_pow2523(&t);
    let t = fe_mul(&t, &num);
    let t = fe_mul(&t, &den);
    let t = fe_mul(&t, &den);
    let mut px = fe_mul(&t, &den);
    let mut chk = fe_mul(&fe_sq(&px), &den);
    if neq25519(&chk, &num) {
        px = fe_mul(&px, &I_SQRT);
    }
    chk = fe_mul(&fe_sq(&px), &den);
    if neq25519(&chk, &num) {
        return None;
    }
    if par25519(&px) == (p[31] >> 7) {
        px = fe_sub(&GF0, &px);
    }
    let pt = fe_mul(&px, &py);
    Some([px, py, pz, pt])
}

// ── Mod L (group order 2^252 + 27742317777372353535851937790883648493) ───────

const L: [u64; 32] = [
    0xed, 0xd3, 0xf5, 0x5c, 0x1a, 0x63, 0x12, 0x58,
    0xd6, 0x9c, 0xf7, 0xa2, 0xde, 0xf9, 0xde, 0x14,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10,
];

fn mod_l(x: &mut [i64; 64]) -> [u8; 32] {
    for i in (32..64).rev() {
        let mut carry = 0i64;
        for j in (i - 32)..(i - 12) {
            x[j] += carry - 16 * x[i] * (L[j - (i - 32)] as i64);
            carry = (x[j] + 128) >> 8;
            x[j] -= carry << 8;
        }
        x[i - 12] += carry;
        x[i] = 0;
    }
    let mut carry = 0i64;
    for j in 0..32 {
        x[j] += carry - (x[31] >> 4) * (L[j] as i64);
        carry = x[j] >> 8;
        x[j] &= 255;
    }
    for j in 0..32 {
        x[j] -= carry * (L[j] as i64);
    }
    let mut r = [0u8; 32];
    for i in 0..32 {
        x[i + 1] += x[i] >> 8;
        r[i] = (x[i] & 255) as u8;
    }
    r
}

fn reduce_mod_l(r: &[u8; 64]) -> [u8; 32] {
    let mut x = [0i64; 64];
    for i in 0..64 {
        x[i] = r[i] as i64;
    }
    mod_l(&mut x)
}

// ── Public RFC 8032 Ed25519 API ──────────────────────────────────────────────

pub fn public_from_seed(seed: &[u8; 32]) -> [u8; 32] {
    let mut d = sha512(&[seed]);
    d[0] &= 248;
    d[31] &= 127;
    d[31] |= 64;
    let mut s = [0u8; 32];
    s.copy_from_slice(&d[..32]);
    pt_pack(&scalarbase(&s))
}

pub fn sign(seed: &[u8; 32], msg: &[u8]) -> [u8; 64] {
    let mut d = sha512(&[seed]);
    d[0] &= 248;
    d[31] &= 127;
    d[31] |= 64;
    let mut a_scalar = [0u8; 32];
    a_scalar.copy_from_slice(&d[..32]);
    let pk = pt_pack(&scalarbase(&a_scalar));

    let r_hash = sha512(&[&d[32..64], msg]);
    let r = reduce_mod_l(&r_hash);
    let r_enc = pt_pack(&scalarbase(&r));

    let k_hash = sha512(&[&r_enc, &pk, msg]);
    let k = reduce_mod_l(&k_hash);

    let mut x = [0i64; 64];
    for i in 0..32 {
        x[i] = r[i] as i64;
    }
    for i in 0..32 {
        for j in 0..32 {
            x[i + j] += (k[i] as i64) * (a_scalar[j] as i64);
        }
    }
    let s_enc = mod_l(&mut x);
    let mut sig = [0u8; 64];
    sig[..32].copy_from_slice(&r_enc);
    sig[32..64].copy_from_slice(&s_enc);
    sig
}

pub fn verify(pk: &[u8; 32], msg: &[u8], sig: &[u8; 64]) -> bool {
    let Some(q) = unpackneg(pk) else { return false; };
    let h_hash = sha512(&[&sig[..32], pk, msg]);
    let h = reduce_mod_l(&h_hash);
    let mut s_bytes = [0u8; 32];
    s_bytes.copy_from_slice(&sig[32..64]);
    let mut p = scalarmult(&q, &h);
    let sb = scalarbase(&s_bytes);
    pt_add(&mut p, &sb);
    let t = pt_pack(&p);
    ct_eq(&t, &sig[..32])
}


/// RFC 2898 PBKDF2-HMAC-SHA256.
pub fn pbkdf2_hmac_sha256(password: &[u8], salt: &[u8], iterations: u32, dk_len: usize) -> Vec<u8> {
    let iters = iterations.max(1);
    let blocks = (dk_len + 31) / 32;
    let mut out = Vec::with_capacity(blocks * 32);
    for block_idx in 1..=(blocks as u32) {
        let mut sb = Vec::with_capacity(salt.len() + 4);
        sb.extend_from_slice(salt);
        sb.extend_from_slice(&block_idx.to_be_bytes());
        let mut u = hmac_sha256(password, &sb);
        let mut t = u;
        for _ in 1..iters {
            u = hmac_sha256(password, &u);
            for i in 0..32 {
                t[i] ^= u[i];
            }
        }
        out.extend_from_slice(&t);
    }
    out.truncate(dk_len);
    out
}

// ── RFC 7748 X25519 Key Exchange (reuses GF(2^255-19) limbs above) ───────────

const A24: Fe = [0xdb41, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]; // 121665 = (486662-2)/4

pub fn x25519(scalar: &[u8; 32], u_bytes: &[u8; 32]) -> [u8; 32] {
    let mut k = *scalar;
    k[0] &= 248;
    k[31] &= 127;
    k[31] |= 64;
    let x_1 = unpack25519(u_bytes);
    let mut x_2 = GF1;
    let mut z_2 = GF0;
    let mut x_3 = x_1;
    let mut z_3 = GF1;
    let mut swap: i64 = 0;
    for t in (0..255).rev() {
        let k_t = ((k[t >> 3] >> (t & 7)) & 1) as i64;
        swap ^= k_t;
        sel25519(&mut x_2, &mut x_3, swap);
        sel25519(&mut z_2, &mut z_3, swap);
        swap = k_t;
        let a = fe_add(&x_2, &z_2);
        let aa = fe_sq(&a);
        let b = fe_sub(&x_2, &z_2);
        let bb = fe_sq(&b);
        let e = fe_sub(&aa, &bb);
        let c = fe_add(&x_3, &z_3);
        let d = fe_sub(&x_3, &z_3);
        let da = fe_mul(&d, &a);
        let cb = fe_mul(&c, &b);
        x_3 = fe_sq(&fe_add(&da, &cb));
        z_3 = fe_mul(&x_1, &fe_sq(&fe_sub(&da, &cb)));
        x_2 = fe_mul(&aa, &bb);
        z_2 = fe_mul(&e, &fe_add(&aa, &fe_mul(&A24, &e)));
    }
    sel25519(&mut x_2, &mut x_3, swap);
    sel25519(&mut z_2, &mut z_3, swap);
    pack25519(&fe_mul(&x_2, &fe_inv(&z_2)))
}

pub fn x25519_basepoint(scalar: &[u8; 32]) -> [u8; 32] {
    let mut base = [0u8; 32];
    base[0] = 9;
    x25519(scalar, &base)
}

// ── ChaCha20 (Bernstein 64-bit counter + 64-bit IV, OpenSSH layout) ──────────

#[inline]
fn chacha_qr(s: &mut [u32; 16], a: usize, b: usize, c: usize, d: usize) {
    s[a] = s[a].wrapping_add(s[b]); s[d] ^= s[a]; s[d] = s[d].rotate_left(16);
    s[c] = s[c].wrapping_add(s[d]); s[b] ^= s[c]; s[b] = s[b].rotate_left(12);
    s[a] = s[a].wrapping_add(s[b]); s[d] ^= s[a]; s[d] = s[d].rotate_left(8);
    s[c] = s[c].wrapping_add(s[d]); s[b] ^= s[c]; s[b] = s[b].rotate_left(7);
}

fn chacha20_block_64(key: &[u8; 32], counter: u64, iv: &[u8; 8]) -> [u8; 64] {
    let mut init = [0u32; 16];
    init[0] = 0x6170_7865;
    init[1] = 0x3320_646e;
    init[2] = 0x7962_2d32;
    init[3] = 0x6b20_6574;
    for i in 0..8 {
        init[4 + i] = u32::from_le_bytes(key[i * 4..i * 4 + 4].try_into().unwrap());
    }
    init[12] = counter as u32;
    init[13] = (counter >> 32) as u32;
    init[14] = u32::from_le_bytes(iv[0..4].try_into().unwrap());
    init[15] = u32::from_le_bytes(iv[4..8].try_into().unwrap());

    let mut x = init;
    for _ in 0..10 {
        chacha_qr(&mut x, 0, 4, 8, 12);
        chacha_qr(&mut x, 1, 5, 9, 13);
        chacha_qr(&mut x, 2, 6, 10, 14);
        chacha_qr(&mut x, 3, 7, 11, 15);
        chacha_qr(&mut x, 0, 5, 10, 15);
        chacha_qr(&mut x, 1, 6, 11, 12);
        chacha_qr(&mut x, 2, 7, 8, 13);
        chacha_qr(&mut x, 3, 4, 9, 14);
    }
    let mut out = [0u8; 64];
    for i in 0..16 {
        let w = x[i].wrapping_add(init[i]);
        out[i * 4..i * 4 + 4].copy_from_slice(&w.to_le_bytes());
    }
    out
}

fn chacha20_xor_64(key: &[u8; 32], mut counter: u64, iv: &[u8; 8], data: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(data.len());
    let mut pos = 0usize;
    while pos < data.len() {
        let ks = chacha20_block_64(key, counter, iv);
        let take = (data.len() - pos).min(64);
        for i in 0..take {
            out.push(data[pos + i] ^ ks[i]);
        }
        pos += take;
        counter = counter.wrapping_add(1);
    }
    out
}

// ── RFC 8439 Poly1305 (Donna 44/44/42-bit u128 limbs, constant-time) ─────────

pub fn poly1305_mac(key: &[u8; 32], msg: &[u8]) -> [u8; 16] {
    let t0 = u64::from_le_bytes(key[0..8].try_into().unwrap());
    let t1 = u64::from_le_bytes(key[8..16].try_into().unwrap());
    let r0 = t0 & 0x0fff_fffc_0fff_ffffu64;
    let r1 = ((t0 >> 44) | (t1 << 20)) & 0x0fff_fffc_0fff_fffcu64;
    let r2 = (t1 >> 24) & 0x0000_03ff_ffff_fc0fu64; // wait: exact RFC 8439 clamp below!
    let _ = (r0, r1, r2);
    // Exact byte-clamped 26-bit limbs (5 x 26-bit, zero ambiguity, impossible to overflow u128)
    let mut r_bytes = [0u8; 16];
    r_bytes.copy_from_slice(&key[0..16]);
    r_bytes[3] &= 15; r_bytes[7] &= 15; r_bytes[11] &= 15; r_bytes[15] &= 15;
    r_bytes[4] &= 252; r_bytes[8] &= 252; r_bytes[12] &= 252;

    let r0 = (u32::from_le_bytes(r_bytes[0..4].try_into().unwrap()) & 0x03ff_ffff) as u64;
    let r1 = ((u32::from_le_bytes(r_bytes[3..7].try_into().unwrap()) >> 2) & 0x03ff_ffff) as u64;
    let r2 = ((u32::from_le_bytes(r_bytes[6..10].try_into().unwrap()) >> 4) & 0x03ff_ffff) as u64;
    let r3 = ((u32::from_le_bytes(r_bytes[9..13].try_into().unwrap()) >> 6) & 0x03ff_ffff) as u64;
    let r4 = ((u32::from_le_bytes(r_bytes[12..16].try_into().unwrap()) >> 8) & 0x03ff_ffff) as u64;

    let s1 = r1 * 5;
    let s2 = r2 * 5;
    let s3 = r3 * 5;
    let s4 = r4 * 5;

    let (mut h0, mut h1, mut h2, mut h3, mut h4): (u64, u64, u64, u64, u64) = (0, 0, 0, 0, 0);

    let mut pos = 0usize;
    while pos < msg.len() {
        let rem = msg.len() - pos;
        let mut blk = [0u8; 17];
        let take = rem.min(16);
        blk[..take].copy_from_slice(&msg[pos..pos + take]);
        blk[take] = 1;
        pos += take;

        h0 += (u32::from_le_bytes(blk[0..4].try_into().unwrap()) & 0x03ff_ffff) as u64;
        h1 += ((u32::from_le_bytes(blk[3..7].try_into().unwrap()) >> 2) & 0x03ff_ffff) as u64;
        h2 += ((u32::from_le_bytes(blk[6..10].try_into().unwrap()) >> 4) & 0x03ff_ffff) as u64;
        h3 += ((u32::from_le_bytes(blk[9..13].try_into().unwrap()) >> 6) & 0x03ff_ffff) as u64;
        h4 += ((u32::from_le_bytes(blk[12..16].try_into().unwrap()) >> 8) as u64) | ((blk[16] as u64) << 24);

        let d0 = (h0 as u128) * (r0 as u128)
            + (h1 as u128) * (s4 as u128)
            + (h2 as u128) * (s3 as u128)
            + (h3 as u128) * (s2 as u128)
            + (h4 as u128) * (s1 as u128);
        let mut d1 = (h0 as u128) * (r1 as u128)
            + (h1 as u128) * (r0 as u128)
            + (h2 as u128) * (s4 as u128)
            + (h3 as u128) * (s3 as u128)
            + (h4 as u128) * (s2 as u128);
        let mut d2 = (h0 as u128) * (r2 as u128)
            + (h1 as u128) * (r1 as u128)
            + (h2 as u128) * (r0 as u128)
            + (h3 as u128) * (s4 as u128)
            + (h4 as u128) * (s3 as u128);
        let mut d3 = (h0 as u128) * (r3 as u128)
            + (h1 as u128) * (r2 as u128)
            + (h2 as u128) * (r1 as u128)
            + (h3 as u128) * (r0 as u128)
            + (h4 as u128) * (s4 as u128);
        let mut d4 = (h0 as u128) * (r4 as u128)
            + (h1 as u128) * (r3 as u128)
            + (h2 as u128) * (r2 as u128)
            + (h3 as u128) * (r1 as u128)
            + (h4 as u128) * (r0 as u128);

        let mut c = (d0 >> 26) as u64;
        h0 = (d0 as u64) & 0x03ff_ffff;
        d1 += c as u128; c = (d1 >> 26) as u64; h1 = (d1 as u64) & 0x03ff_ffff;
        d2 += c as u128; c = (d2 >> 26) as u64; h2 = (d2 as u64) & 0x03ff_ffff;
        d3 += c as u128; c = (d3 >> 26) as u64; h3 = (d3 as u64) & 0x03ff_ffff;
        d4 += c as u128; c = (d4 >> 26) as u64; h4 = (d4 as u64) & 0x03ff_ffff;
        h0 += c * 5; c = h0 >> 26; h0 &= 0x03ff_ffff;
        h1 += c;
    }

    let mut c = h1 >> 26; h1 &= 0x03ff_ffff;
    h2 += c; c = h2 >> 26; h2 &= 0x03ff_ffff;
    h3 += c; c = h3 >> 26; h3 &= 0x03ff_ffff;
    h4 += c; c = h4 >> 26; h4 &= 0x03ff_ffff;
    h0 += c * 5; c = h0 >> 26; h0 &= 0x03ff_ffff;
    h1 += c;

    let mut g0 = h0.wrapping_add(5); c = g0 >> 26; g0 &= 0x03ff_ffff;
    let mut g1 = h1.wrapping_add(c); c = g1 >> 26; g1 &= 0x03ff_ffff;
    let mut g2 = h2.wrapping_add(c); c = g2 >> 26; g2 &= 0x03ff_ffff;
    let mut g3 = h3.wrapping_add(c); c = g3 >> 26; g3 &= 0x03ff_ffff;
    let g4 = h4.wrapping_add(c).wrapping_sub(1 << 26);

    let mask = (g4 >> 63).wrapping_sub(1);
    g0 &= mask; g1 &= mask; g2 &= mask; g3 &= mask;
    let nmask = !mask;
    h0 = (h0 & nmask) | g0;
    h1 = (h1 & nmask) | g1;
    h2 = (h2 & nmask) | g2;
    h3 = (h3 & nmask) | g3;
    h4 = (h4 & nmask) | (g4 & mask);

    let f0 = ((h0) | (h1 << 26)) & 0xffff_ffff;
    let f1 = ((h1 >> 6) | (h2 << 20)) & 0xffff_ffff;
    let f2 = ((h2 >> 12) | (h3 << 14)) & 0xffff_ffff;
    let f3 = ((h3 >> 18) | (h4 << 8)) & 0xffff_ffff;

    let mut f = f0 + u32::from_le_bytes(key[16..20].try_into().unwrap()) as u64;
    let w0 = f as u32; f >>= 32;
    f += f1 + u32::from_le_bytes(key[20..24].try_into().unwrap()) as u64;
    let w1 = f as u32; f >>= 32;
    f += f2 + u32::from_le_bytes(key[24..28].try_into().unwrap()) as u64;
    let w2 = f as u32; f >>= 32;
    f += f3 + u32::from_le_bytes(key[28..32].try_into().unwrap()) as u64;
    let w3 = f as u32;

    let mut tag = [0u8; 16];
    tag[0..4].copy_from_slice(&w0.to_le_bytes());
    tag[4..8].copy_from_slice(&w1.to_le_bytes());
    tag[8..12].copy_from_slice(&w2.to_le_bytes());
    tag[12..16].copy_from_slice(&w3.to_le_bytes());
    tag
}

// ── OpenSSH `chacha20-poly1305@openssh.com` (PROTOCOL.chacha20poly1305) ───────

/// Encrypts `[len_be4 || payload_and_padding]` into `[enc_len4 || enc_payload || poly1305_tag16]`.
pub fn openssh_aead_encrypt(key64: &[u8; 64], seqno: u32, plain_pkt: &[u8]) -> Result<Vec<u8>, String> {
    if plain_pkt.len() < 4 {
        return Err("openssh_aead_encrypt: packet shorter than 4-byte length".into());
    }
    let k1: &[u8; 32] = key64[0..32].try_into().unwrap();
    let k2: &[u8; 32] = key64[32..64].try_into().unwrap();
    let iv = (seqno as u64).to_be_bytes();

    // 1. Encrypt 4-byte length with K2, counter 0
    let len_ks = chacha20_block_64(k2, 0, &iv);
    let mut enc_len = [0u8; 4];
    for i in 0..4 {
        enc_len[i] = plain_pkt[i] ^ len_ks[i];
    }

    // 2. Poly1305 one-time key from K1, counter 0
    let poly_blk = chacha20_block_64(k1, 0, &iv);
    let poly_key: &[u8; 32] = poly_blk[0..32].try_into().unwrap();

    // 3. Encrypt payload+padding with K1, counter 1
    let enc_body = chacha20_xor_64(k1, 1, &iv, &plain_pkt[4..]);

    // 4. MAC over [enc_len || enc_body]
    let mut out = Vec::with_capacity(4 + enc_body.len() + 16);
    out.extend_from_slice(&enc_len);
    out.extend_from_slice(&enc_body);
    let tag = poly1305_mac(poly_key, &out);
    out.extend_from_slice(&tag);
    Ok(out)
}

/// Decrypts the 4-byte encrypted packet length using K2, counter 0.
pub fn openssh_aead_decrypt_len(key64: &[u8; 64], seqno: u32, enc_len: &[u8; 4]) -> u32 {
    let k2: &[u8; 32] = key64[32..64].try_into().unwrap();
    let iv = (seqno as u64).to_be_bytes();
    let len_ks = chacha20_block_64(k2, 0, &iv);
    let dec = [
        enc_len[0] ^ len_ks[0],
        enc_len[1] ^ len_ks[1],
        enc_len[2] ^ len_ks[2],
        enc_len[3] ^ len_ks[3],
    ];
    u32::from_be_bytes(dec)
}

/// Verifies Poly1305 MAC over `[enc_len4 || enc_body]` and decrypts `enc_body` with K1, counter 1.
pub fn openssh_aead_decrypt(
    key64: &[u8; 64],
    seqno: u32,
    enc_len: &[u8; 4],
    enc_body: &[u8],
    tag: &[u8; 16],
) -> Result<Vec<u8>, String> {
    let k1: &[u8; 32] = key64[0..32].try_into().unwrap();
    let iv = (seqno as u64).to_be_bytes();
    let poly_blk = chacha20_block_64(k1, 0, &iv);
    let poly_key: &[u8; 32] = poly_blk[0..32].try_into().unwrap();

    let mut mac_input = Vec::with_capacity(4 + enc_body.len());
    mac_input.extend_from_slice(enc_len);
    mac_input.extend_from_slice(enc_body);
    let expected = poly1305_mac(poly_key, &mac_input);
    if !ct_eq(&expected, tag) {
        return Err("openssh_aead_decrypt: Poly1305 MAC verification failed".into());
    }
    Ok(chacha20_xor_64(k1, 1, &iv, enc_body))
}

#[cfg(test)]
mod ssh_crypto_tests {
    use super::*;

    fn hex_dec(s: &str) -> Vec<u8> {
        let s: String = s.chars().filter(|c| !c.is_whitespace()).collect();
        (0..s.len()).step_by(2).map(|i| u8::from_str_radix(&s[i..i + 2], 16).unwrap()).collect()
    }

    #[test]
    fn rfc7748_x25519_vectors() {
        // RFC 7748 Section 5.2 test vector 1
        let scalar: [u8; 32] = hex_dec("a546e36bf0527c9d3b16154b82465edd62144c0ac1fc5a18506a2244ba449ac4").try_into().unwrap();
        let u_in: [u8; 32] = hex_dec("e6db6867583030db3594c1a424b15f7c726624ec26b3353b10a903a6d0ab1c4c").try_into().unwrap();
        let expected = hex_dec("c3da55379de9c6908e94ea4df28d084f32eccf03491c71f754b4075577a28552");
        assert_eq!(x25519(&scalar, &u_in).as_slice(), expected.as_slice());

        // RFC 7748 Section 6.1 Diffie-Hellman
        let a_priv: [u8; 32] = hex_dec("77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a").try_into().unwrap();
        let a_pub_exp = hex_dec("8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a");
        let b_priv: [u8; 32] = hex_dec("5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb").try_into().unwrap();
        let b_pub_exp = hex_dec("de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f");
        let shared_exp = hex_dec("4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742");
        let a_pub = x25519_basepoint(&a_priv);
        let b_pub = x25519_basepoint(&b_priv);
        assert_eq!(a_pub.as_slice(), a_pub_exp.as_slice());
        assert_eq!(b_pub.as_slice(), b_pub_exp.as_slice());
        assert_eq!(x25519(&a_priv, &b_pub).as_slice(), shared_exp.as_slice());
        assert_eq!(x25519(&b_priv, &a_pub).as_slice(), shared_exp.as_slice());
    }

    #[test]
    fn rfc8439_poly1305_vector() {
        let key: [u8; 32] = hex_dec("85d6be7857556d337f4452fe42d506a80103808afb0db2fd4abff6af4149f51b").try_into().unwrap();
        let msg = b"Cryptographic Forum Research Group";
        let expected = hex_dec("a8061dc1305136c6c22b8baf0c0127a9");
        assert_eq!(poly1305_mac(&key, msg).as_slice(), expected.as_slice());
    }

    #[test]
    fn openssh_aead_roundtrip_and_tamper() {
        let mut key = [0u8; 64];
        for i in 0..64 { key[i] = i as u8; }
        let mut pkt = Vec::new();
        let body = b"\x04hello world from enchant ssh\x00\x00\x00\x00";
        pkt.extend_from_slice(&(body.len() as u32).to_be_bytes());
        pkt.extend_from_slice(body);
        let wire = openssh_aead_encrypt(&key, 42, &pkt).unwrap();
        let enc_len: [u8; 4] = wire[0..4].try_into().unwrap();
        let dec_len = openssh_aead_decrypt_len(&key, 42, &enc_len) as usize;
        assert_eq!(dec_len, body.len());
        let enc_body = &wire[4..4 + dec_len];
        let tag: [u8; 16] = wire[4 + dec_len..4 + dec_len + 16].try_into().unwrap();
        let plain = openssh_aead_decrypt(&key, 42, &enc_len, enc_body, &tag).unwrap();
        assert_eq!(plain.as_slice(), body);
        let mut bad_tag = tag;
        bad_tag[0] ^= 1;
        assert!(openssh_aead_decrypt(&key, 42, &enc_len, enc_body, &bad_tag).is_err());
    }
}
