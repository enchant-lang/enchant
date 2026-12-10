#![allow(dead_code)]
//! `libenchant_android.so` — Enchant-Native shared library for Android (JNI) & embedders.
//!
//! Built with 16 KB ELF LOAD segment alignment (`-Wl,-z,max-page-size=16384`) for
//! Android 15/16+ ARM64 & x86_64 devices, with zero external Cargo crates.

pub mod analysis;
pub mod android_jni;
pub mod ios_ffi;
pub mod anf;
pub mod arena_ec;
pub mod columnar_ec;
pub mod query_jit_ec;
pub mod slab_ec;
pub mod ec_vm;
pub mod ecimg;
pub mod ed25519_ec;
pub mod facts;
pub mod frontiers;
pub mod host_ec;
pub mod os_ec;
pub mod ft_font;
pub mod wl_ec;
pub mod html_ec;
pub mod jit_cnp;
pub mod ecidx;
pub mod literate;
pub mod lower_core;
pub mod semantic;
pub mod macro_eval;
pub mod mem;
pub mod native_store;
pub mod numeric;
pub mod phash2_ec;
pub mod pty_vt;
pub mod reactive;
pub mod reader;
pub mod runtime;
pub mod store_ec;
pub mod tls_ec;
pub mod tools;
pub mod value;
pub mod web_ec;
pub mod zlib_ec;
