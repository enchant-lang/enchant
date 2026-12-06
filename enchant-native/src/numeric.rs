//! Track 2: Exact Arbitrary-Precision Numeric Tower (BigInt + Decimal + Q3 Key Canonicalization).
//!
//! Zero external crates: guarantees Enchant's exact integer & decimal semantics
//! (no silent float truncation on >48-bit or >64-bit integers, and Q3 canonical
//! map-key equivalence: `1 == 1.0 == 1.00M`, `0.10M == 0.1M`).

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

    pub fn is_zero(&self) -> bool {
        self.limbs.is_empty()
    }

    fn normalize(&mut self) {
        while self.limbs.last() == Some(&0) {
            self.limbs.pop();
        }
        if self.limbs.is_empty() {
            self.neg = false;
        }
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

    pub fn parse_decimal(s: &str) -> Result<Self, String> {
        let s = s.trim().trim_end_matches('N');
        let (neg, digits) = if let Some(rest) = s.strip_prefix('-') {
            (true, rest)
        } else if let Some(rest) = s.strip_prefix('+') {
            (false, rest)
        } else {
            (false, s)
        };
        if digits.is_empty() || !digits.bytes().all(|b| b.is_ascii_digit()) {
            return Err(format!("invalid BigInt literal: {}", s));
        }
        let mut acc = BigInt::zero();
        for b in digits.bytes() {
            acc = acc.mul_u32(10);
            acc = acc.add_u32((b - b'0') as u32);
        }
        if !acc.is_zero() {
            acc.neg = neg;
        }
        Ok(acc)
    }

    fn cmp_mag(&self, other: &Self) -> Ordering {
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

    pub fn pow10(exp: u32) -> Self {
        let mut res = Self::from_i64(1);
        for _ in 0..exp {
            res = res.mul_u32(10);
        }
        res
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
// Exact Decimal (`unscaled * 10^-scale`) with Q3 Canonical Normalization
// ============================================================================

#[derive(Clone, Eq, PartialEq, Hash)]
pub struct Decimal {
    pub unscaled: BigInt,
    pub scale: i32,
}

impl Decimal {
    pub fn new(unscaled: BigInt, scale: i32) -> Self {
        let mut d = Self { unscaled, scale };
        d.normalize_trailing_zeros();
        d
    }

    pub fn parse(s: &str) -> Result<Self, String> {
        let s = s.trim().trim_end_matches('M');
        if let Some(dot) = s.find('.') {
            let int_part = &s[..dot];
            let frac_part = &s[dot + 1..];
            let combined = format!("{}{}", int_part, frac_part);
            let unscaled = BigInt::parse_decimal(&combined)?;
            Ok(Self::new(unscaled, frac_part.len() as i32))
        } else {
            let unscaled = BigInt::parse_decimal(s)?;
            Ok(Self::new(unscaled, 0))
        }
    }

    /// Strip trailing decimal zeros so `0.10M == 0.1M` and `1.00M == 1` (Q3 canonical!).
    pub fn normalize_trailing_zeros(&mut self) {
        if self.unscaled.is_zero() {
            self.scale = 0;
            return;
        }
        while self.scale > 0 {
            let (q, r) = self.unscaled.div_rem_u32(10);
            if r == 0 {
                self.unscaled = q;
                self.scale -= 1;
            } else {
                break;
            }
        }
    }

    /// If this Decimal represents an exact integer, return that BigInt.
    pub fn as_exact_bigint(&self) -> Option<BigInt> {
        if self.scale <= 0 {
            if self.scale == 0 {
                Some(self.unscaled.clone())
            } else {
                Some(self.unscaled.mul(&BigInt::pow10((-self.scale) as u32)))
            }
        } else {
            None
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

    pub fn mul(&self, other: &Self) -> Self {
        Self::new(self.unscaled.mul(&other.unscaled), self.scale + other.scale)
    }
}

impl fmt::Display for Decimal {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        if self.scale <= 0 {
            return write!(f, "{}M", self.as_exact_bigint().unwrap());
        }
        let neg = self.unscaled.neg;
        let abs = BigInt {
            neg: false,
            limbs: self.unscaled.limbs.clone(),
        };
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
