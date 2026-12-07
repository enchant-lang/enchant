//! Reactive Incremental Views & Zero-Pointer Packed Data (`enchant-native/src/reactive/`).
//!
//!   - `dbsp`:        Bilinear Z-Set incremental Join+Sum view maintainer (`O(|delta|)`)
//!   - `packed_tree`: Gibbon/LoCal flat packed byte-buffer tree representation (zero pointers)

pub mod dbsp;
pub mod packed_tree;
