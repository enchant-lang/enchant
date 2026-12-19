// Native rationale: Android requires a shared library exporting the JNI entry points.
#![allow(dead_code)]
//! `libenchant_android.so` — Enchant-Native shared library for Android (JNI) & embedders.
//!
//! Built with 16 KB ELF LOAD segment alignment (`-Wl,-z,max-page-size=16384`) for
//! Android 15/16+ ARM64 & x86_64 devices.

#[path = "../../packages/compiler/native/analysis/mod.rs"]
pub mod analysis;
#[path = "../../packages/ui/native/android_jni.rs"]
pub mod android_jni;
#[path = "../../packages/ui/native/ios_ffi.rs"]
pub mod ios_ffi;
#[path = "../../packages/compiler/native/anf.rs"]
pub mod anf;
#[path = "../../packages/compiler/native/arena_ec.rs"]
pub mod arena_ec;
#[path = "../../packages/datom/native/columnar_ec.rs"]
pub mod columnar_ec;
#[path = "../../packages/datom/native/query_jit_ec.rs"]
pub mod query_jit_ec;
#[path = "../../packages/datom/native/slab_ec.rs"]
pub mod slab_ec;
#[path = "../../runtime/src/ec_vm.rs"]
pub mod ec_vm;
#[path = "../../packages/compiler/native/ecimg.rs"]
pub mod ecimg;
#[path = "../../runtime/src/ed25519_ec.rs"]
pub mod ed25519_ec;
#[path = "../../packages/compiler/native/facts.rs"]
pub mod facts;
#[path = "../../packages/dev/native/frontiers.rs"]
pub mod frontiers;
#[path = "../../packages/dev/native/treesitter_ec.rs"]
pub mod treesitter_ec;
#[path = "../../runtime/src/host_ec.rs"]
pub mod host_ec;
#[path = "../../packages/compute/native/npu_xdna.rs"]
pub mod npu_xdna;
#[cfg(unix)]
#[path = "../../packages/compute/native/npu_gemm.rs"]
pub mod npu_gemm;
#[cfg(unix)]
#[path = "../../packages/compute/native/llm_gguf.rs"]
pub mod llm_gguf;
#[path = "../../runtime/src/os_ec.rs"]
pub mod os_ec;
#[path = "../../packages/ecvm/native/kvm_ec.rs"]
pub mod kvm_ec;
#[path = "../../runtime/src/struct_pack.rs"]
pub mod struct_pack;
#[path = "../../packages/ui/native/ft_font.rs"]
pub mod ft_font;
#[path = "../../packages/ui/native/ttf_font.rs"]
pub mod ttf_font;
#[path = "../../packages/ui/native/wl_ec.rs"]
pub mod wl_ec;
#[path = "../../packages/ui/native/rm_ec.rs"]
pub mod rm_ec;
#[path = "../../packages/ui/native/wl_font8x8.rs"]
pub mod wl_font8x8;
#[path = "../../packages/ui/native/gl_ec.rs"]
pub mod gl_ec;
#[path = "../../packages/ui/native/html_ec.rs"]
pub mod html_ec;
#[path = "../../packages/compiler/native/jit_cnp.rs"]
pub mod jit_cnp;
#[path = "../../packages/dev/native/ecidx.rs"]
pub mod ecidx;
#[path = "../../packages/compiler/native/literate.rs"]
pub mod literate;
#[path = "../../packages/compiler/native/lower_js.rs"]
pub mod lower_js;
#[path = "../../packages/dev/native/semantic.rs"]
pub mod semantic;
#[path = "../../runtime/src/macro_eval.rs"]
pub mod macro_eval;
#[path = "../../runtime/src/closure_edges.rs"]
mod closure_edges;
#[path = "../../runtime/src/arithmetic.rs"]
mod arithmetic;
#[path = "../../runtime/src/mem.rs"]
pub mod mem;
#[path = "../../packages/datom/native/native_store.rs"]
pub mod native_store;
#[path = "../../runtime/src/digest.rs"]
mod digest;
#[path = "../../packages/dev/native/smell.rs"]
mod smell;
#[path = "../../runtime/src/byte_buf.rs"]
mod byte_buf;
#[path = "../../runtime/src/civil_time.rs"]
mod civil_time;
#[path = "../../runtime/src/numeric.rs"]
pub mod numeric;
#[path = "../../runtime/src/phash2_ec.rs"]
pub mod phash2_ec;
#[path = "../../packages/ui/native/pty_vt.rs"]
pub mod pty_vt;
#[path = "../../packages/datom/native/reactive/mod.rs"]
pub mod reactive;
#[path = "../../packages/compiler/native/reader.rs"]
pub mod reader;
#[path = "../../runtime/src/runtime/mod.rs"]
pub mod runtime;
#[path = "../../runtime/src/fd_ec.rs"]
pub mod fd_ec;
#[path = "../../runtime/src/tls_ec.rs"]
pub mod tls_ec;
#[path = "../../packages/dev/native/tools.rs"]
pub mod tools;
#[path = "../../runtime/src/value.rs"]
pub mod value;
#[path = "../../packages/ui/native/web_ec.rs"]
pub mod web_ec;
#[path = "../../runtime/src/zlib_ec.rs"]
pub mod zlib_ec;

pub mod cli {
    pub fn json_escape(s: &str) -> String {
        let mut out = String::with_capacity(s.len() + 2);
        out.push('"');
        for ch in s.chars() {
            match ch {
                '"' => out.push_str("\\\""),
                '\\' => out.push_str("\\\\"),
                '\n' => out.push_str("\\n"),
                '\r' => out.push_str("\\r"),
                '\t' => out.push_str("\\t"),
                c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
                c => out.push(c),
            }
        }
        out.push('"');
        out
    }
}
