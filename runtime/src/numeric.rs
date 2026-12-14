//! Exact Arbitrary-Precision Numeric Tower (BigInt + Ratio + Decimal).
//!
//! Strictly zero external crates:
//!   - `BigInt`: arbitrary-precision signed integer (base-2^32 limbs, Knuth Algorithm D `div_rem`,
//!     Euclidean `gcd`, binary `pow`, two's-complement bitwise ops, exact `to_f64`).
//!   - `Ratio`: GCD-normalized exact rational (`num / den`, `den > 0`, auto-reduces to integer
//!     when `den == 1`), plus exact IEEE-754 `from_f64` for exact cross-type comparisons.
//!   - `Decimal`: exact arbitrary-precision decimal (`unscaled * 10^-scale`) with scale-preserving
//!     Clojure `=` semantics, value-comparing `==` / `cmp_value`, and exact terminating division.

use std::cmp::Ordering;
use std::fmt;

/// Arbitrary-precision signed integer stored in little-endian base-2^32 limbs.
#[derive(Clone, Eq, PartialEq, Hash)]
pub struct BigInt {
    /// true if strictly negative (zero always has neg = false, limbs = [])
    pub neg: bool,
    pub limbs: Vec<u32>,
}

impl BigInt {
    pub fn zero() -> Self {
        Self {
            neg: false,
            limbs: Vec::new(),
        }
    }

    pub fn one() -> Self {
        Self {
            neg: false,
            limbs: vec![1],
        }
    }

    pub fn from_i64(n: i64) -> Self {
        if n == 0 {
            return Self::zero();
        }
        let neg = n < 0;
        let mag = n.unsigned_abs();
        let lo = mag as u32;
        let hi = (mag >> 32) as u32;
        let limbs = if hi != 0 { vec![lo, hi] } else { vec![lo] };
        Self { neg, limbs }
    }

    pub fn from_u64(mag: u64) -> Self {
        if mag == 0 {
            return Self::zero();
        }
        let lo = mag as u32;
        let hi = (mag >> 32) as u32;
        let limbs = if hi != 0 { vec![lo, hi] } else { vec![lo] };
        Self { neg: false, limbs }
    }

    pub fn from_i128(n: i128) -> Self {
        if n == 0 {
            return Self::zero();
        }
        let neg = n < 0;
        let mut mag = n.unsigned_abs();
        let mut limbs = Vec::with_capacity(4);
        while mag != 0 {
            limbs.push(mag as u32);
            mag >>= 32;
        }
        Self { neg, limbs }
    }

    pub fn is_zero(&self) -> bool {
        self.limbs.is_empty()
    }

    pub fn is_one(&self) -> bool {
        !self.neg && self.limbs.len() == 1 && self.limbs[0] == 1
    }

    pub fn is_neg(&self) -> bool {
        self.neg && !self.limbs.is_empty()
    }

    pub fn abs(&self) -> Self {
        Self {
            neg: false,
            limbs: self.limbs.clone(),
        }
    }

    pub fn negate(&self) -> Self {
        if self.is_zero() {
            Self::zero()
        } else {
            Self {
                neg: !self.neg,
                limbs: self.limbs.clone(),
            }
        }
    }

    fn normalize(&mut self) {
        while self.limbs.last() == Some(&0) {
            self.limbs.pop();
        }
        if self.limbs.is_empty() {
            self.neg = false;
        }
    }

    pub fn bit_len(&self) -> usize {
        if self.limbs.is_empty() {
            return 0;
        }
        let top = *self.limbs.last().unwrap();
        (self.limbs.len() - 1) * 32 + (32 - top.leading_zeros() as usize)
    }

    pub fn to_i64(&self) -> Option<i64> {
        if self.limbs.is_empty() {
            return Some(0);
        }
        if self.limbs.len() > 2 {
            return None;
        }
        let lo = self.limbs[0] as u64;
        let hi = *self.limbs.get(1).unwrap_or(&0) as u64;
        let mag = lo | (hi << 32);
        if self.neg {
            if mag == (1u64 << 63) {
                Some(i64::MIN)
            } else if mag < (1u64 << 63) {
                Some(-(mag as i64))
            } else {
                None
            }
        } else if mag <= i64::MAX as u64 {
            Some(mag as i64)
        } else {
            None
        }
    }

    pub fn to_f64(&self) -> f64 {
        if self.is_zero() {
            return 0.0;
        }
        let bits = self.bit_len();
        if bits > 1024 {
            return if self.neg {
                f64::NEG_INFINITY
            } else {
                f64::INFINITY
            };
        }
        // Round once. Rounding each limb addition can erase a low bit
        // that distinguishes a halfway case from its successor.
        let shift = bits.saturating_sub(53);
        let mut top = self.abs().shr(shift).to_i64().unwrap() as u64;
        if shift != 0 {
            let word = (shift - 1) / 32;
            let half = 1u32 << ((shift - 1) % 32);
            let limb = self.limbs[word];
            let sticky = limb & (half - 1) != 0 || self.limbs[..word].iter().any(|&x| x != 0);
            if limb & half != 0 && (sticky || top & 1 != 0) {
                top += 1;
            }
        }
        let acc = top as f64 * f64::from_bits(((shift + 1023) as u64) << 52);
        if self.neg { -acc } else { acc }
    }

    pub fn parse_decimal(s: &str) -> Result<Self, String> {
        Self::parse_radix(s.trim().trim_end_matches('N'), 10)
    }

    pub fn parse_radix(s: &str, radix: u32) -> Result<Self, String> {
        if !(2..=36).contains(&radix) {
            return Err(format!("invalid radix: {}", radix));
        }
        let s = s.trim().trim_end_matches('N');
        let (neg, digits) = if let Some(rest) = s.strip_prefix('-') {
            (true, rest)
        } else if let Some(rest) = s.strip_prefix('+') {
            (false, rest)
        } else {
            (false, s)
        };
        if digits.is_empty() {
            return Err(format!("invalid BigInt literal: {}", s));
        }
        let mut acc = BigInt::zero();
        for ch in digits.chars() {
            let Some(d) = ch.to_digit(radix) else {
                return Err(format!("invalid BigInt literal: {}", s));
            };
            acc = acc.mul_u32(radix);
            acc = acc.add_u32(d);
        }
        if !acc.is_zero() {
            acc.neg = neg;
        }
        Ok(acc)
    }

    pub fn cmp_mag(&self, other: &Self) -> Ordering {
        if self.limbs.len() != other.limbs.len() {
            return self.limbs.len().cmp(&other.limbs.len());
        }
        for i in (0..self.limbs.len()).rev() {
            if self.limbs[i] != other.limbs[i] {
                return self.limbs[i].cmp(&other.limbs[i]);
            }
        }
        Ordering::Equal
    }

    fn add_mag(a: &[u32], b: &[u32]) -> Vec<u32> {
        let n = a.len().max(b.len());
        let mut out = Vec::with_capacity(n + 1);
        let mut carry = 0u64;
        for i in 0..n {
            let av = *a.get(i).unwrap_or(&0) as u64;
            let bv = *b.get(i).unwrap_or(&0) as u64;
            let sum = av + bv + carry;
            out.push(sum as u32);
            carry = sum >> 32;
        }
        if carry != 0 {
            out.push(carry as u32);
        }
        out
    }

    /// Assumes |a| >= |b|
    fn sub_mag(a: &[u32], b: &[u32]) -> Vec<u32> {
        let mut out = Vec::with_capacity(a.len());
        let mut borrow = 0i64;
        for i in 0..a.len() {
            let av = a[i] as i64;
            let bv = *b.get(i).unwrap_or(&0) as i64;
            let mut diff = av - bv - borrow;
            if diff < 0 {
                diff += 1i64 << 32;
                borrow = 1;
            } else {
                borrow = 0;
            }
            out.push(diff as u32);
        }
        out
    }

    pub fn add(&self, other: &Self) -> Self {
        let mut res = if self.neg == other.neg {
            Self {
                neg: self.neg,
                limbs: Self::add_mag(&self.limbs, &other.limbs),
            }
        } else {
            match self.cmp_mag(other) {
                Ordering::Equal => Self::zero(),
                Ordering::Greater => Self {
                    neg: self.neg,
                    limbs: Self::sub_mag(&self.limbs, &other.limbs),
                },
                Ordering::Less => Self {
                    neg: other.neg,
                    limbs: Self::sub_mag(&other.limbs, &self.limbs),
                },
            }
        };
        res.normalize();
        res
    }

    pub fn sub(&self, other: &Self) -> Self {
        let mut neg_other = other.clone();
        if !neg_other.is_zero() {
            neg_other.neg = !neg_other.neg;
        }
        self.add(&neg_other)
    }

    pub fn mul(&self, other: &Self) -> Self {
        if self.is_zero() || other.is_zero() {
            return Self::zero();
        }
        let mut out = vec![0u32; self.limbs.len() + other.limbs.len()];
        for (i, &a) in self.limbs.iter().enumerate() {
            let mut carry = 0u64;
            for (j, &b) in other.limbs.iter().enumerate() {
                let prod = (a as u64) * (b as u64) + (out[i + j] as u64) + carry;
                out[i + j] = prod as u32;
                carry = prod >> 32;
            }
            out[i + other.limbs.len()] = carry as u32;
        }
        let mut res = Self {
            neg: self.neg != other.neg,
            limbs: out,
        };
        res.normalize();
        res
    }

    pub fn mul_u32(&self, m: u32) -> Self {
        if self.is_zero() || m == 0 {
            return Self::zero();
        }
        let mut out = Vec::with_capacity(self.limbs.len() + 1);
        let mut carry = 0u64;
        for &a in &self.limbs {
            let prod = (a as u64) * (m as u64) + carry;
            out.push(prod as u32);
            carry = prod >> 32;
        }
        if carry != 0 {
            out.push(carry as u32);
        }
        Self {
            neg: self.neg,
            limbs: out,
        }
    }

    pub fn add_u32(&self, v: u32) -> Self {
        if v == 0 {
            return self.clone();
        }
        self.add(&Self {
            neg: false,
            limbs: vec![v],
        })
    }

    pub fn div_rem_u32(&self, d: u32) -> (Self, u32) {
        let mut q = vec![0u32; self.limbs.len()];
        let mut rem = 0u64;
        for i in (0..self.limbs.len()).rev() {
            let cur = (rem << 32) | (self.limbs[i] as u64);
            q[i] = (cur / d as u64) as u32;
            rem = cur % d as u64;
        }
        let mut res = Self {
            neg: self.neg,
            limbs: q,
        };
        res.normalize();
        (res, rem as u32)
    }

    /// Shift unsigned limb slice left by `shift` bits (0 <= shift < 32).
    fn shl_small(limbs: &[u32], shift: u32) -> Vec<u32> {
        if shift == 0 {
            return limbs.to_vec();
        }
        let mut out = Vec::with_capacity(limbs.len() + 1);
        let mut carry = 0u32;
        for &w in limbs {
            out.push((w << shift) | carry);
            carry = w >> (32 - shift);
        }
        if carry != 0 {
            out.push(carry);
        }
        out
    }

    /// Shift unsigned limb slice right by `shift` bits (0 <= shift < 32).
    fn shr_small(limbs: &[u32], shift: u32) -> Vec<u32> {
        if shift == 0 {
            return limbs.to_vec();
        }
        let mut out = vec![0u32; limbs.len()];
        let mut carry = 0u32;
        for i in (0..limbs.len()).rev() {
            out[i] = (limbs[i] >> shift) | carry;
            carry = limbs[i] << (32 - shift);
        }
        while out.last() == Some(&0) {
            out.pop();
        }
        out
    }

    /// Knuth Algorithm D: unsigned multi-limb division `(q, r)` with `a = q*b + r, 0 <= r < b`.
    fn div_rem_mag(u_in: &[u32], v_in: &[u32]) -> (Vec<u32>, Vec<u32>) {
        let n = v_in.len();
        debug_assert!(n >= 1);
        if n == 1 {
            let d = v_in[0] as u64;
            let mut q = vec![0u32; u_in.len()];
            let mut rem = 0u64;
            for i in (0..u_in.len()).rev() {
                let cur = (rem << 32) | (u_in[i] as u64);
                q[i] = (cur / d) as u32;
                rem = cur % d;
            }
            while q.last() == Some(&0) {
                q.pop();
            }
            let r = if rem == 0 { Vec::new() } else { vec![rem as u32] };
            return (q, r);
        }

        // Normalize so top bit of v[n-1] is set.
        let shift = v_in[n - 1].leading_zeros();
        let v = Self::shl_small(v_in, shift);
        let mut u = Self::shl_small(u_in, shift);
        let m = u_in.len() - n;
        while u.len() <= m + n {
            u.push(0);
        }

        const BASE: u128 = 1u128 << 32;
        let vn1 = v[n - 1] as u128;
        let vn2 = v[n - 2] as u128;
        let mut q = vec![0u32; m + 1];

        for j in (0..=m).rev() {
            let num = ((u[j + n] as u128) << 32) | (u[j + n - 1] as u128);
            let mut qhat = num / vn1;
            let mut rhat = num % vn1;
            while qhat >= BASE || qhat * vn2 > (rhat << 32) + (u[j + n - 2] as u128) {
                qhat -= 1;
                rhat += vn1;
                if rhat >= BASE {
                    break;
                }
            }

            // Multiply and subtract: u[j..=j+n] -= qhat * v[0..n]
            let mut borrow = 0i128;
            let mut carry = 0u128;
            for i in 0..n {
                let prod = qhat * (v[i] as u128) + carry;
                carry = prod >> 32;
                let p_lo = (prod & 0xFFFF_FFFF) as i128;
                let diff = (u[j + i] as i128) - p_lo - borrow;
                if diff < 0 {
                    u[j + i] = (diff + (BASE as i128)) as u32;
                    borrow = 1;
                } else {
                    u[j + i] = diff as u32;
                    borrow = 0;
                }
            }
            let diff_top = (u[j + n] as i128) - (carry as i128) - borrow;
            if diff_top < 0 {
                // qhat was 1 too large: add back v
                qhat -= 1;
                let mut c = 0u64;
                for i in 0..n {
                    let s = (u[j + i] as u64) + (v[i] as u64) + c;
                    u[j + i] = s as u32;
                    c = s >> 32;
                }
                u[j + n] = ((diff_top + (BASE as i128)) as u64 + c) as u32;
            } else {
                u[j + n] = diff_top as u32;
            }
            q[j] = qhat as u32;
        }

        while q.last() == Some(&0) {
            q.pop();
        }
        let r = Self::shr_small(&u[..n], shift);
        (q, r)
    }

    /// Truncating division `(quot, rem)` matching Clojure `quot`/`rem`:
    /// `self == quot * other + rem`, `quot` toward zero, `rem` has sign of `self`.
    pub fn div_rem(&self, other: &Self) -> Result<(Self, Self), String> {
        if other.is_zero() {
            return Err("ArithmeticException: Divide by zero".into());
        }
        if self.is_zero() {
            return Ok((Self::zero(), Self::zero()));
        }
        match self.cmp_mag(other) {
            Ordering::Less => Ok((Self::zero(), self.clone())),
            Ordering::Equal => {
                let q = Self {
                    neg: self.neg != other.neg,
                    limbs: vec![1],
                };
                Ok((q, Self::zero()))
            }
            Ordering::Greater => {
                let (ql, rl) = Self::div_rem_mag(&self.limbs, &other.limbs);
                let mut q = Self {
                    neg: self.neg != other.neg,
                    limbs: ql,
                };
                let mut r = Self {
                    neg: self.neg,
                    limbs: rl,
                };
                q.normalize();
                r.normalize();
                Ok((q, r))
            }
        }
    }

    /// Non-negative GCD via Euclidean algorithm.
    pub fn gcd(&self, other: &Self) -> Self {
        let mut a = self.abs();
        let mut b = other.abs();
        while !b.is_zero() {
            let (_, r) = a.div_rem(&b).unwrap();
            a = b;
            b = r;
        }
        a
    }

    pub fn pow(&self, mut exp: u32) -> Self {
        if exp == 0 {
            return Self::one();
        }
        let mut base = self.clone();
        let mut acc = Self::one();
        while exp > 0 {
            if exp & 1 == 1 {
                acc = acc.mul(&base);
            }
            exp >>= 1;
            if exp > 0 {
                base = base.mul(&base);
            }
        }
        acc
    }

    pub fn pow10(exp: u32) -> Self {
        Self::from_i64(10).pow(exp)
    }

    pub fn shl(&self, bits: usize) -> Self {
        if self.is_zero() || bits == 0 {
            return self.clone();
        }
        let word_shift = bits / 32;
        let bit_shift = (bits % 32) as u32;
        let shifted = Self::shl_small(&self.limbs, bit_shift);
        let mut out = vec![0u32; word_shift];
        out.extend_from_slice(&shifted);
        let mut res = Self {
            neg: self.neg,
            limbs: out,
        };
        res.normalize();
        res
    }

    /// Arithmetic right shift (floor toward -infinity, matching Clojure `bit-shift-right`).
    pub fn shr(&self, bits: usize) -> Self {
        if self.is_zero() || bits == 0 {
            return self.clone();
        }
        let word_shift = bits / 32;
        let bit_shift = (bits % 32) as u32;
        if word_shift >= self.limbs.len() {
            return if self.neg {
                Self::from_i64(-1)
            } else {
                Self::zero()
            };
        }
        let mut truncated = false;
        if self.neg {
            for i in 0..word_shift {
                if self.limbs[i] != 0 {
                    truncated = true;
                    break;
                }
            }
            if !truncated && bit_shift > 0 && (self.limbs[word_shift] & ((1u32 << bit_shift) - 1)) != 0 {
                truncated = true;
            }
        }
        let mut res = Self {
            neg: self.neg,
            limbs: Self::shr_small(&self.limbs[word_shift..], bit_shift),
        };
        res.normalize();
        if self.neg && truncated {
            res = res.sub(&Self::one());
        }
        res
    }

    /// Two's complement bitwise NOT: `~x == -(x + 1)`.
    pub fn bit_not(&self) -> Self {
        self.add(&Self::one()).negate()
    }

    /// Two's complement representation in `len` limbs (sign-extended).
    fn to_twos_complement(&self, len: usize) -> Vec<u32> {
        let mut out = vec![0u32; len];
        if !self.neg {
            for (i, &w) in self.limbs.iter().enumerate().take(len) {
                out[i] = w;
            }
        } else {
            // -mag = !mag + 1
            let mut carry = 1u64;
            for i in 0..len {
                let w = *self.limbs.get(i).unwrap_or(&0);
                let s = (!w as u64) + carry;
                out[i] = s as u32;
                carry = s >> 32;
            }
        }
        out
    }

    fn from_twos_complement(words: &[u32], neg: bool) -> Self {
        if !neg {
            let mut res = Self {
                neg: false,
                limbs: words.to_vec(),
            };
            res.normalize();
            res
        } else {
            let mut mag = vec![0u32; words.len()];
            let mut carry = 1u64;
            for i in 0..words.len() {
                let s = (!words[i] as u64) + carry;
                mag[i] = s as u32;
                carry = s >> 32;
            }
            if carry != 0 {
                mag.push(carry as u32);
            }
            let mut res = Self {
                neg: true,
                limbs: mag,
            };
            res.normalize();
            res
        }
    }

    pub fn bit_and(&self, other: &Self) -> Self {
        let len = self.limbs.len().max(other.limbs.len()) + 1;
        let a = self.to_twos_complement(len);
        let b = other.to_twos_complement(len);
        let c: Vec<u32> = a.iter().zip(&b).map(|(x, y)| x & y).collect();
        Self::from_twos_complement(&c, self.neg && other.neg)
    }

    pub fn bit_or(&self, other: &Self) -> Self {
        let len = self.limbs.len().max(other.limbs.len()) + 1;
        let a = self.to_twos_complement(len);
        let b = other.to_twos_complement(len);
        let c: Vec<u32> = a.iter().zip(&b).map(|(x, y)| x | y).collect();
        Self::from_twos_complement(&c, self.neg || other.neg)
    }

    pub fn bit_xor(&self, other: &Self) -> Self {
        let len = self.limbs.len().max(other.limbs.len()) + 1;
        let a = self.to_twos_complement(len);
        let b = other.to_twos_complement(len);
        let c: Vec<u32> = a.iter().zip(&b).map(|(x, y)| x ^ y).collect();
        Self::from_twos_complement(&c, self.neg ^ other.neg)
    }
}

impl Ord for BigInt {
    fn cmp(&self, other: &Self) -> Ordering {
        match (self.neg, other.neg) {
            (true, false) => Ordering::Less,
            (false, true) => Ordering::Greater,
            (false, false) => self.cmp_mag(other),
            (true, true) => other.cmp_mag(self),
        }
    }
}

impl PartialOrd for BigInt {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

impl fmt::Display for BigInt {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        if self.is_zero() {
            return write!(f, "0");
        }
        if self.neg {
            write!(f, "-")?;
        }
        let mut cur = Self {
            neg: false,
            limbs: self.limbs.clone(),
        };
        let mut chunks = Vec::new();
        while !cur.is_zero() {
            let (q, r) = cur.div_rem_u32(1_000_000_000);
            chunks.push(r);
            cur = q;
        }
        let last = chunks.pop().unwrap();
        write!(f, "{}", last)?;
        for c in chunks.into_iter().rev() {
            write!(f, "{:09}", c)?;
        }
        Ok(())
    }
}

impl fmt::Debug for BigInt {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}N", self)
    }
}

// ============================================================================
// Exact Ratio (`num / den`, GCD-normalized, `den > 0`)
// ============================================================================

#[derive(Clone, Eq, PartialEq, Hash)]
pub struct Ratio {
    pub num: BigInt,
    pub den: BigInt,
}

impl Ratio {
    pub fn new(mut num: BigInt, mut den: BigInt) -> Result<Self, String> {
        if den.is_zero() {
            return Err("ArithmeticException: Divide by zero".into());
        }
        if num.is_zero() {
            return Ok(Self {
                num: BigInt::zero(),
                den: BigInt::one(),
            });
        }
        if den.is_neg() {
            num = num.negate();
            den = den.negate();
        }
        let g = num.gcd(&den);
        if !g.is_one() {
            let (qn, _) = num.div_rem(&g)?;
            let (qd, _) = den.div_rem(&g)?;
            num = qn;
            den = qd;
        }
        Ok(Self { num, den })
    }

    pub fn from_bigint(n: BigInt) -> Self {
        Self {
            num: n,
            den: BigInt::one(),
        }
    }

    pub fn is_integer(&self) -> bool {
        self.den.is_one()
    }

    pub fn parse(s: &str) -> Result<Self, String> {
        let Some((a, b)) = s.split_once('/') else {
            return Err(format!("invalid ratio literal: {}", s));
        };
        let num = BigInt::parse_decimal(a)?;
        let den = BigInt::parse_decimal(b)?;
        Self::new(num, den)
    }

    /// Exact conversion of a finite IEEE-754 `f64` into an exact rational `m * 2^e`.
    pub fn from_f64_exact(f: f64) -> Option<Self> {
        if !f.is_finite() {
            return None;
        }
        if f == 0.0 {
            return Some(Self::from_bigint(BigInt::zero()));
        }
        let bits = f.to_bits();
        let neg = (bits >> 63) != 0;
        let exp_bits = ((bits >> 52) & 0x7FF) as i32;
        let frac = bits & ((1u64 << 52) - 1);
        let (mut mant, mut exp) = if exp_bits == 0 {
            // Subnormal: frac * 2^-1074
            (frac, -1074i32)
        } else {
            // Normal: (2^52 + frac) * 2^(exp_bits - 1023 - 52)
            ((1u64 << 52) | frac, exp_bits - 1075)
        };
        let tz = mant.trailing_zeros() as i32;
        mant >>= tz;
        exp += tz;
        let mut num = BigInt::from_u64(mant);
        if neg {
            num = num.negate();
        }
        if exp >= 0 {
            Some(Self::from_bigint(num.shl(exp as usize)))
        } else {
            let den = BigInt::one().shl((-exp) as usize);
            Some(Self { num, den })
        }
    }

    pub fn add(&self, other: &Self) -> Self {
        let n = self.num.mul(&other.den).add(&other.num.mul(&self.den));
        let d = self.den.mul(&other.den);
        Self::new(n, d).unwrap()
    }

    pub fn sub(&self, other: &Self) -> Self {
        let n = self.num.mul(&other.den).sub(&other.num.mul(&self.den));
        let d = self.den.mul(&other.den);
        Self::new(n, d).unwrap()
    }

    pub fn mul(&self, other: &Self) -> Self {
        let n = self.num.mul(&other.num);
        let d = self.den.mul(&other.den);
        Self::new(n, d).unwrap()
    }

    pub fn div(&self, other: &Self) -> Result<Self, String> {
        if other.num.is_zero() {
            return Err("ArithmeticException: Divide by zero".into());
        }
        let n = self.num.mul(&other.den);
        let d = self.den.mul(&other.num);
        Self::new(n, d)
    }

    pub fn negate(&self) -> Self {
        Self {
            num: self.num.negate(),
            den: self.den.clone(),
        }
    }

    pub fn to_f64(&self) -> f64 {
        if self.num.is_zero() {
            return 0.0;
        }
        let nb = self.num.bit_len();
        let db = self.den.bit_len();
        if nb <= 1020 && db <= 1020 {
            return self.num.to_f64() / self.den.to_f64();
        }
        // Shift both down by common shift so neither overflows f64!
        let common = nb.min(db).saturating_sub(64);
        let ns = self.num.abs().shr(common).to_f64();
        let ds = self.den.shr(common).to_f64();
        let val = ns / ds;
        if self.num.is_neg() { -val } else { val }
    }
}

impl Ord for Ratio {
    fn cmp(&self, other: &Self) -> Ordering {
        self.num.mul(&other.den).cmp(&other.num.mul(&self.den))
    }
}

impl PartialOrd for Ratio {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

impl fmt::Display for Ratio {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        if self.den.is_one() {
            write!(f, "{}", self.num)
        } else {
            write!(f, "{}/{}", self.num, self.den)
        }
    }
}

impl fmt::Debug for Ratio {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}", self)
    }
}

// ============================================================================
// Exact Decimal (`unscaled * 10^-scale`) with Clojure Scale Semantics
// ============================================================================

#[derive(Clone, Eq, PartialEq, Hash)]
pub struct Decimal {
    pub unscaled: BigInt,
    pub scale: i32,
}

impl Decimal {
    pub fn new(unscaled: BigInt, scale: i32) -> Self {
        Self { unscaled, scale }
    }

    pub fn from_bigint(n: BigInt) -> Self {
        Self {
            unscaled: n,
            scale: 0,
        }
    }

    pub fn parse(s: &str) -> Result<Self, String> {
        let s = s.trim().trim_end_matches('M');
        let (mantissa, exp_part) = if let Some(pos) = s.find(['e', 'E']) {
            let e: i32 = s[pos + 1..]
                .parse()
                .map_err(|_| format!("invalid Decimal exponent: {}", s))?;
            (&s[..pos], e)
        } else {
            (s, 0)
        };
        if let Some(dot) = mantissa.find('.') {
            let int_part = &mantissa[..dot];
            let frac_part = &mantissa[dot + 1..];
            let combined = format!("{}{}", int_part, frac_part);
            let unscaled = BigInt::parse_decimal(&combined)?;
            Ok(Self::new(unscaled, frac_part.len() as i32 - exp_part))
        } else {
            let unscaled = BigInt::parse_decimal(mantissa)?;
            Ok(Self::new(unscaled, -exp_part))
        }
    }

    pub fn to_ratio(&self) -> Ratio {
        if self.scale >= 0 {
            Ratio::new(self.unscaled.clone(), BigInt::pow10(self.scale as u32)).unwrap()
        } else {
            Ratio::from_bigint(self.unscaled.mul(&BigInt::pow10((-self.scale) as u32)))
        }
    }

    pub fn to_f64(&self) -> f64 {
        self.to_ratio().to_f64()
    }

    pub fn negate(&self) -> Self {
        Self {
            unscaled: self.unscaled.negate(),
            scale: self.scale,
        }
    }

    /// Numeric value comparison (ignores trailing-zero scale differences: `1.0M == 1.00M`).
    pub fn cmp_value(&self, other: &Self) -> Ordering {
        if self.scale == other.scale {
            self.unscaled.cmp(&other.unscaled)
        } else if self.scale < other.scale {
            let diff = (other.scale - self.scale) as u32;
            self.unscaled.mul(&BigInt::pow10(diff)).cmp(&other.unscaled)
        } else {
            let diff = (self.scale - other.scale) as u32;
            self.unscaled.cmp(&other.unscaled.mul(&BigInt::pow10(diff)))
        }
    }

    pub fn add(&self, other: &Self) -> Self {
        if self.scale == other.scale {
            Self::new(self.unscaled.add(&other.unscaled), self.scale)
        } else if self.scale < other.scale {
            let diff = (other.scale - self.scale) as u32;
            let a = self.unscaled.mul(&BigInt::pow10(diff));
            Self::new(a.add(&other.unscaled), other.scale)
        } else {
            let diff = (self.scale - other.scale) as u32;
            let b = other.unscaled.mul(&BigInt::pow10(diff));
            Self::new(self.unscaled.add(&b), self.scale)
        }
    }

    pub fn sub(&self, other: &Self) -> Self {
        self.add(&other.negate())
    }

    pub fn mul(&self, other: &Self) -> Self {
        Self::new(self.unscaled.mul(&other.unscaled), self.scale + other.scale)
    }

    /// Exact terminating decimal division (matches Clojure `BigDecimal.divide` without MathContext).
    pub fn div_exact(&self, other: &Self) -> Result<Self, String> {
        if other.unscaled.is_zero() {
            return Err("ArithmeticException: Divide by zero".into());
        }
        if self.unscaled.is_zero() {
            return Ok(Self::new(BigInt::zero(), (self.scale - other.scale).max(0)));
        }
        // Reduce numerator/denominator first so we check if reduced denominator is of form 2^a * 5^b.
        let r = self.to_ratio().div(&other.to_ratio())?;
        let mut d = r.den.clone();
        let mut twos = 0u32;
        let mut fives = 0u32;
        while !d.is_zero() {
            let (q, rem) = d.div_rem_u32(2);
            if rem == 0 {
                d = q;
                twos += 1;
            } else {
                break;
            }
        }
        while !d.is_zero() {
            let (q, rem) = d.div_rem_u32(5);
            if rem == 0 {
                d = q;
                fives += 1;
            } else {
                break;
            }
        }
        if !d.is_one() {
            return Err("ArithmeticException: Non-terminating decimal expansion; no exact representable decimal result.".into());
        }
        let scale = twos.max(fives);
        let scaled_num = if twos > fives {
            r.num.mul(&BigInt::from_i64(5).pow(twos - fives))
        } else if fives > twos {
            r.num.shl((fives - twos) as usize)
        } else {
            r.num
        };
        Ok(Self::new(scaled_num, scale as i32))
    }

    /// Round a BigDecimal to `precision` significant digits using Java/Clojure RoundingMode.
    pub fn round_to(&self, precision: usize, mode: &str) -> Result<Self, String> {
        if precision == 0 || self.unscaled.is_zero() {
            return Ok(self.clone());
        }
        let neg = self.unscaled.neg;
        let abs = self.unscaled.abs();
        let digits = format!("{}", abs);
        if digits.len() <= precision {
            return Ok(self.clone());
        }
        let drop = (digits.len() - precision) as u32;
        let divisor = BigInt::pow10(drop);
        let (q, rem) = abs.div_rem(&divisor)?;
        let round_up = Self::should_round_up(neg, &q, &rem, &divisor, mode)?;
        let mut final_abs = if round_up { q.add(&BigInt::one()) } else { q };
        let mut new_scale = self.scale - (drop as i32);
        // Handle carry overflow (e.g. 9.999 -> 10.00): trim one digit if precision exceeded
        let final_digits = format!("{}", final_abs);
        if final_digits.len() > precision {
            let (q2, _) = final_abs.div_rem_u32(10);
            final_abs = q2;
            new_scale -= 1;
        }
        let signed = if neg && !final_abs.is_zero() {
            final_abs.negate()
        } else {
            final_abs
        };
        Ok(Self::new(signed, new_scale))
    }

    /// Decimal division with MathContext precision and rounding mode.
    pub fn div_with_context(
        &self,
        other: &Self,
        precision: usize,
        mode: &str,
    ) -> Result<Self, String> {
        if other.unscaled.is_zero() {
            return Err("ArithmeticException: Divide by zero".into());
        }
        if precision == 0 {
            return self.div_exact(other);
        }
        if self.unscaled.is_zero() {
            return Ok(Self::new(BigInt::zero(), (self.scale - other.scale).max(0)));
        }
        let neg = self.unscaled.neg != other.unscaled.neg;
        let a_abs = self.unscaled.abs();
        let b_abs = other.unscaled.abs();
        let a_len = format!("{}", a_abs).len() as i32;
        let b_len = format!("{}", b_abs).len() as i32;
        // Choose shift so quotient has at least `precision` digits (and at most `precision + 1`)
        let shift = (precision as i32) - (a_len - b_len) + 1;
        let (num, den, mut scale) = if shift >= 0 {
            (
                a_abs.mul(&BigInt::pow10(shift as u32)),
                b_abs,
                self.scale - other.scale + shift,
            )
        } else {
            (
                a_abs,
                b_abs.mul(&BigInt::pow10((-shift) as u32)),
                self.scale - other.scale + shift,
            )
        };
        let (mut q, rem) = num.div_rem(&den)?;
        let q_len = format!("{}", q).len();
        if q_len > precision {
            let extra = (q_len - precision) as u32;
            let p10 = BigInt::pow10(extra);
            let (q2, rem2) = q.div_rem(&p10)?;
            let combined_rem = rem2.mul(&den).add(&rem);
            let combined_den = p10.mul(&den);
            let round_up = Self::should_round_up(neg, &q2, &combined_rem, &combined_den, mode)?;
            q = if round_up { q2.add(&BigInt::one()) } else { q2 };
            scale -= extra as i32;
            if format!("{}", q).len() > precision {
                let (q3, _) = q.div_rem_u32(10);
                q = q3;
                scale -= 1;
            }
        } else {
            let round_up = Self::should_round_up(neg, &q, &rem, &den, mode)?;
            if round_up {
                q = q.add(&BigInt::one());
                if format!("{}", q).len() > precision {
                    let (q3, _) = q.div_rem_u32(10);
                    q = q3;
                    scale -= 1;
                }
            }
        }
        let signed = if neg && !q.is_zero() { q.negate() } else { q };
        Ok(Self::new(signed, scale))
    }

    fn should_round_up(
        neg: bool,
        q: &BigInt,
        rem: &BigInt,
        divisor: &BigInt,
        mode: &str,
    ) -> Result<bool, String> {
        if rem.is_zero() {
            return Ok(false);
        }
        match mode {
            "UNNECESSARY" => Err("ArithmeticException: Rounding necessary".into()),
            "UP" => Ok(true),
            "DOWN" => Ok(false),
            "CEILING" => Ok(!neg),
            "FLOOR" => Ok(neg),
            "HALF_UP" => {
                let twice = rem.add(rem);
                Ok(twice.cmp(divisor) != Ordering::Less)
            }
            "HALF_DOWN" => {
                let twice = rem.add(rem);
                Ok(twice.cmp(divisor) == Ordering::Greater)
            }
            "HALF_EVEN" => {
                let twice = rem.add(rem);
                match twice.cmp(divisor) {
                    Ordering::Greater => Ok(true),
                    Ordering::Less => Ok(false),
                    Ordering::Equal => {
                        let (_, bit) = q.div_rem_u32(2);
                        Ok(bit != 0)
                    }
                }
            }
            _ => {
                let twice = rem.add(rem);
                Ok(twice.cmp(divisor) != Ordering::Less)
            }
        }
    }
}

impl fmt::Display for Decimal {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        if self.scale == 0 {
            return write!(f, "{}M", self.unscaled);
        }
        if self.scale < 0 {
            let scaled = self.unscaled.mul(&BigInt::pow10((-self.scale) as u32));
            return write!(f, "{}M", scaled);
        }
        let neg = self.unscaled.neg;
        let abs = self.unscaled.abs();
        let digits = format!("{}", abs);
        let sc = self.scale as usize;
        if neg {
            write!(f, "-")?;
        }
        if digits.len() <= sc {
            write!(f, "0.{}{}M", "0".repeat(sc - digits.len()), digits)
        } else {
            let split = digits.len() - sc;
            write!(f, "{}.{}M", &digits[..split], &digits[split..])
        }
    }
}

impl fmt::Debug for Decimal {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}", self)
    }
}

#[cfg(test)]
mod numeric_tower_tests {
    use super::*;

    #[test]
    fn bigint_float_prefix_rounds_once_even_at_limb_boundaries() {
        for exponent in [53, 63, 64, 95, 96, 127, 128, 191, 255, 511, 1023] {
            let base = BigInt::one().shl(exponent);
            let half = BigInt::one().shl(exponent - 53);
            for n in [base.sub(&BigInt::one()), base.clone(), base.add(&half),
                      base.add(&half).add_u32(1), base.add(&half).sub(&BigInt::one()),
                      base.add(&half).add(&half).add(&half)] {
                let expected = n.to_string().parse::<f64>().unwrap();
                assert_eq!(n.to_f64(), expected);
                assert_eq!(n.negate().to_f64(), -expected);
            }
        }
    }

    #[test]
    fn bigint_div_rem_matches_i128_and_huge_values() {
        let cases = [
            (0i128, 7i128),
            (42, 6),
            (43, 6),
            (-43, 6),
            (43, -6),
            (-43, -6),
            (1_000_000_000_000_000_000_000_000, 123_456_789_012_345),
            (-1_000_000_000_000_000_000_000_000, 123_456_789_012_345),
            (i128::MAX, (1i128 << 64) + 17),
            (i128::MIN + 1, -((1i128 << 65) + 99)),
        ];
        for (a, b) in cases {
            let ba = BigInt::from_i128(a);
            let bb = BigInt::from_i128(b);
            let (q, r) = ba.div_rem(&bb).unwrap();
            assert_eq!(q, BigInt::from_i128(a / b), "quot for {} / {}", a, b);
            assert_eq!(r, BigInt::from_i128(a % b), "rem for {} % {}", a, b);
            assert_eq!(q.mul(&bb).add(&r), ba);
        }

        // 256-bit division check: (a * b + c) / b == (a, c)
        let a = BigInt::parse_decimal("9876543210987654321098765432109876543210").unwrap();
        let b = BigInt::parse_decimal("12345678901234567890123456789").unwrap();
        let c = BigInt::parse_decimal("9999999999999999999999").unwrap();
        let dividend = a.mul(&b).add(&c);
        let (q, r) = dividend.div_rem(&b).unwrap();
        assert_eq!(q, a);
        assert_eq!(r, c);
    }

    #[test]
    fn ratio_arithmetic_and_exact_f64() {
        let half = Ratio::parse("2/4").unwrap();
        assert_eq!(half.to_string(), "1/2");
        let third = Ratio::parse("1/3").unwrap();
        assert_eq!(half.add(&third).to_string(), "5/6");
        assert_eq!(half.sub(&third).to_string(), "1/6");
        assert_eq!(half.mul(&Ratio::parse("2/1").unwrap()).to_string(), "1");
        assert!(half.mul(&Ratio::parse("2/1").unwrap()).is_integer());
        assert_eq!(Ratio::from_f64_exact(0.5).unwrap(), half);
        assert_eq!(Ratio::from_f64_exact(-0.25).unwrap(), Ratio::parse("-1/4").unwrap());
    }

    #[test]
    fn decimal_scale_and_exact_division() {
        let a = Decimal::parse("1.0M").unwrap();
        let b = Decimal::parse("1.00M").unwrap();
        assert_ne!(a, b); // Clojure `=` distinguishes scale
        assert_eq!(a.cmp_value(&b), Ordering::Equal); // Clojure `==` equates value
        let q = Decimal::parse("1M").unwrap().div_exact(&Decimal::parse("4M").unwrap()).unwrap();
        assert_eq!(q.to_string(), "0.25M");
        assert!(Decimal::parse("1M").unwrap().div_exact(&Decimal::parse("3M").unwrap()).is_err());
    }

    #[test]
    fn bigint_bitwise_twos_complement() {
        let a = BigInt::from_i64(-1);
        let b = BigInt::from_i64(0xFF);
        assert_eq!(a.bit_and(&b), BigInt::from_i64(0xFF));
        assert_eq!(BigInt::from_i64(0).bit_not(), BigInt::from_i64(-1));
        assert_eq!(BigInt::from_i64(-5).shr(1), BigInt::from_i64(-3));
        assert_eq!(BigInt::from_i64(1).shl(100).shr(100), BigInt::from_i64(1));
    }
}

/// IEEE remainder, with ties going to the even quotient. Reducing by two
/// periods preserves quotient parity even when x / y would overflow.
pub fn ieee_remainder(x: f64, y: f64) -> f64 {
    let period = y.abs();
    let r = x.abs() % (period + period);
    let residual = if r >= period {
        let t = r - period;
        if t >= period - t { t - period } else { t }
    } else if r > period - r {
        r - period
    } else {
        r
    };
    if x.is_sign_negative() { -residual } else { residual }
}
