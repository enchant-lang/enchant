//! Production Memory, Ephemeral Request Arena (`TAG_ARENA`), & Frozen-World Primitives (`ec.mem/*`).
//!
//!   - **Avenue 3 (`TAG_ARENA` + Escape Promotion):** Allocates ephemeral request
//!     `HeapObj` values directly inside a thread-local 4 MB bump arena with
//!     `TAG_ARENA` (`0xFFFA`) — zero `Box::new`, zero atomic `RC` on `Clone`/`Drop`,
//!     and bulk O(1) offset reset at request end. Any value escaping into an `atom`
//!     or `def` is automatically promoted to standard RC=1 heap via `promote_if_arena()`.
//!   - **Avenue 5 (`ec.mem/freeze`):** Recursively converts an immutable `Value`
//!     tree into `TAG_IMMORTAL` (`0xFFF9`) heap objects (zero atomic RC forever).

use crate::value::{HeapObj, HeapPayload, Value};
use std::cell::RefCell;
use std::sync::atomic::AtomicU32;
use std::sync::Arc;

pub struct RequestArena {
    buf: Vec<u8>,
    offset: usize,
    /// Non-POD `HeapObj` pointers allocated inside `buf` whose inner `Vec`/`Arc`
    /// fields must be dropped cleanly on `reset()` (zero memory leaks!).
    drop_list: Vec<*mut HeapObj>,
    resets: u64,
    bytes_allocated: u64,
    arena_objs: u64,
}

impl RequestArena {
    pub fn with_capacity(bytes: usize) -> Self {
        Self {
            buf: vec![0u8; bytes],
            offset: 0,
            drop_list: Vec::with_capacity(256),
            resets: 0,
            bytes_allocated: 0,
            arena_objs: 0,
        }
    }

    #[inline]
    pub fn reset(&mut self) {
        for ptr in self.drop_list.drain(..) {
            unsafe {
                std::ptr::drop_in_place(ptr);
            }
        }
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

    /// Allocate a `HeapObj` directly in the bump arena and return a `TAG_ARENA` `Value`
    /// (zero `Box::new`, zero atomic RC on Clone/Drop!). Falls back to standard heap
    /// allocation if the 4 MB arena is full.
    pub fn alloc_heap_value(&mut self, payload: HeapPayload) -> Value {
        let size = std::mem::size_of::<HeapObj>();
        let align = std::mem::align_of::<HeapObj>();
        if let Some(raw) = self.alloc_aligned(size, align) {
            let ptr = raw as *mut HeapObj;
            unsafe {
                ptr.write(HeapObj {
                    rc: AtomicU32::new(u32::MAX / 2),
                    hash_cache: AtomicU32::new(0),
                    payload,
                });
                self.drop_list.push(ptr);
                self.arena_objs += 1;
                Value::from_arena_ptr(ptr)
            }
        } else {
            // Safe fallback when arena capacity is exceeded
            match payload {
                HeapPayload::Vec(xs) => Value::vec(xs),
                HeapPayload::Str { buf, start, len } => {
                    let s = std::str::from_utf8(&buf[start as usize..(start + len) as usize])
                        .unwrap_or("");
                    Value::string(s)
                }
                _ => Value::nil(),
            }
        }
    }

    pub fn stats(&self) -> (usize, usize, u64, u64, u64) {
        (
            self.offset,
            self.buf.len(),
            self.resets,
            self.bytes_allocated,
            self.arena_objs,
        )
    }
}

impl Drop for RequestArena {
    fn drop(&mut self) {
        self.reset();
    }
}

thread_local! {
    static PROD_ARENA: RefCell<RequestArena> = RefCell::new(RequestArena::with_capacity(4 * 1024 * 1024));
}

pub fn arena_reset() {
    PROD_ARENA.with(|c| c.borrow_mut().reset());
}

pub fn arena_alloc_vec(xs: Vec<Value>) -> Value {
    PROD_ARENA.with(|c| c.borrow_mut().alloc_heap_value(HeapPayload::Vec(xs)))
}

pub fn arena_alloc_str(s: &str) -> Value {
    if s.len() <= 5 {
        return Value::string(s);
    }
    let bytes: Arc<[u8]> = Arc::from(s.as_bytes());
    let len = bytes.len() as u32;
    PROD_ARENA.with(|c| {
        c.borrow_mut().alloc_heap_value(HeapPayload::Str {
            buf: bytes,
            start: 0,
            len,
        })
    })
}

pub fn arena_stats() -> (usize, usize, u64, u64, u64) {
    PROD_ARENA.with(|c| c.borrow().stats())
}

/// Avenue 5: Recursively freeze a `Value` tree into `TAG_IMMORTAL` (zero atomic RC!).
pub fn freeze_immortal(v: Value) -> Value {
    v.freeze_immortal()
}

/// Avenue 3: Escape-promote any `TAG_ARENA` value to standard RC=1 heap `TAG_PTR`.
pub fn promote_if_arena(v: Value) -> Value {
    v.promote_if_arena()
}
