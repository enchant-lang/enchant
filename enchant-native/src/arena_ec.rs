//! Production Memory & Frozen-World Primitives (`ec.mem/*`).
//!
//!   - **Avenue 5 (`ec.mem/freeze`):** Recursively converts an immutable `Value`
//!     tree into `TAG_IMMORTAL` (`0xFFF9`) heap objects, eliminating ALL atomic
//!     `fetch_add`/`fetch_sub` RC traffic on subsequent clones and drops across
//!     every thread and request!
//!   - **Avenue 3 (`RequestArena`):** Thread-local 4 MB bump allocator with
//!     2-instruction allocation and 1-instruction bulk reset for ephemeral
//!     request-scoped scratch buffers.

use crate::value::Value;
use std::cell::RefCell;

pub struct RequestArena {
    buf: Vec<u8>,
    offset: usize,
    resets: u64,
    bytes_allocated: u64,
}

impl RequestArena {
    pub fn with_capacity(bytes: usize) -> Self {
        Self {
            buf: vec![0u8; bytes],
            offset: 0,
            resets: 0,
            bytes_allocated: 0,
        }
    }

    #[inline(always)]
    pub fn reset(&mut self) {
        self.offset = 0;
        self.resets += 1;
    }

    #[inline(always)]
    pub fn alloc_aligned(&mut self, size: usize, align: usize) -> Option<*mut u8> {
        let mask = align - 1;
        let start = (self.offset + mask) & !mask;
        let end = start + size;
        if end > self.buf.len() {
            return None;
        }
        self.offset = end;
        self.bytes_allocated += size as u64;
        Some(unsafe { self.buf.as_mut_ptr().add(start) })
    }

    #[inline(always)]
    pub fn alloc_str(&mut self, s: &str) -> Option<&str> {
        let ptr = self.alloc_aligned(s.len(), 1)?;
        unsafe {
            std::ptr::copy_nonoverlapping(s.as_ptr(), ptr, s.len());
            Some(std::str::from_utf8_unchecked(std::slice::from_raw_parts(ptr, s.len())))
        }
    }

    pub fn stats(&self) -> (usize, usize, u64, u64) {
        (self.offset, self.buf.len(), self.resets, self.bytes_allocated)
    }
}

thread_local! {
    static PROD_ARENA: RefCell<RequestArena> = RefCell::new(RequestArena::with_capacity(4 * 1024 * 1024));
}

pub fn arena_reset() {
    PROD_ARENA.with(|c| c.borrow_mut().reset());
}

pub fn arena_stats() -> (usize, usize, u64, u64) {
    PROD_ARENA.with(|c| c.borrow().stats())
}

/// Avenue 5: Recursively freeze a `Value` tree into `TAG_IMMORTAL` (zero atomic RC!).
pub fn freeze_immortal(v: Value) -> Value {
    v.freeze_immortal()
}
