//! Gibbon / LoCal Flat Packed Byte-Buffer Tree Representation.
//!
//! Encodes recursive expression/AST trees in pre-order inside one contiguous
//! byte buffer with ZERO heap pointers, enabling linear L1-cache-prefetchable
//! traversals and zero-copy wire/mmap serialization.

pub const TAG_LIT: u8 = 0;
pub const TAG_ADD: u8 = 1;
pub const TAG_XOR: u8 = 2;
pub const TAG_SUB: u8 = 3;
pub const TAG_MUL: u8 = 4;

pub struct PackedTree {
    pub bytes: Vec<u8>,
}

impl PackedTree {
    pub fn new() -> Self {
        Self { bytes: Vec::new() }
    }

    pub fn push_lit(&mut self, v: i64) {
        self.bytes.push(TAG_LIT);
        self.bytes.extend_from_slice(&v.to_le_bytes());
    }

    pub fn push_op(&mut self, tag: u8) {
        self.bytes.push(tag);
    }

    /// Evaluate the packed tree linearly from byte offset `off` with zero pointer chasing.
    pub fn eval_at(&self, off: &mut usize) -> Result<i64, &'static str> {
        let &tag = self.bytes.get(*off).ok_or("packed_tree: unexpected EOF")?;
        *off += 1;
        match tag {
            TAG_LIT => {
                if *off + 8 > self.bytes.len() {
                    return Err("packed_tree: truncated i64");
                }
                let mut arr = [0u8; 8];
                arr.copy_from_slice(&self.bytes[*off..*off + 8]);
                *off += 8;
                Ok(i64::from_le_bytes(arr))
            }
            TAG_ADD => {
                let l = self.eval_at(off)?;
                let r = self.eval_at(off)?;
                Ok(l.wrapping_add(r))
            }
            TAG_XOR => {
                let l = self.eval_at(off)?;
                let r = self.eval_at(off)?;
                Ok(l ^ r)
            }
            TAG_SUB => {
                let l = self.eval_at(off)?;
                let r = self.eval_at(off)?;
                Ok(l.wrapping_sub(r))
            }
            TAG_MUL => {
                let l = self.eval_at(off)?;
                let r = self.eval_at(off)?;
                Ok(l.wrapping_mul(r))
            }
            _ => Err("packed_tree: invalid tag"),
        }
    }
}

pub fn eval_bytes(bytes: &[u8]) -> Result<i64, &'static str> {
    let pt = PackedTree { bytes: bytes.to_vec() };
    let mut off = 0usize;
    pt.eval_at(&mut off)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn packed_tree_encodes_and_evaluates_exact() {
        // (Add (Xor 10 3) 42) = (10 ^ 3) + 42 = 9 + 42 = 51
        let mut pt = PackedTree::new();
        pt.push_op(TAG_ADD);
        pt.push_op(TAG_XOR);
        pt.push_lit(10);
        pt.push_lit(3);
        pt.push_lit(42);
        let mut off = 0;
        assert_eq!(pt.eval_at(&mut off).unwrap(), 51);
        assert_eq!(off, pt.bytes.len());
    }
}
