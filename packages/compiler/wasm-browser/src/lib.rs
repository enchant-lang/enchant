#![allow(dead_code, unused_imports, unused_variables)]
//! `enchant-browser.wasm` — Zero-Crate Browser WASM Enchant Runtime.
//!
//! Runs the EXACT SAME `Value`, `Reader`, `EvalRuntime`, `ec_vm` register VM,
//! `ECIMG002` binary snapshot loader, `ec.html/render-hiccup`, and bit-exact ETF
//! `ec.data.bytes/term-encode`/`term-decode` inside the browser!
//!
//! Zero JS application logic: the browser supplies only 6 tiny host syscalls
//! (`ec_dom_op`, `ec_ws_send_bin`, `ec_storage_put`, `ec_storage_get`,
//! `ec_now_ms`, `ec_log`) while 100% of bitemporal `ec.image`, `ec.dbsp`,
//! `ec.data.lens`, `ui.render.engine.diff`, `ui.render.web.dom`, and `ui.render.web.reactive` run in pure Enchant.

#[path = "../../../../runtime/src/digest.rs"]
mod digest;
#[path = "../../../../runtime/src/byte_buf.rs"]
mod byte_buf;
#[path = "../../../../runtime/src/civil_time.rs"]
mod civil_time;
#[path = "../../../../runtime/src/numeric.rs"]
pub mod numeric;
#[path = "../../../../runtime/src/phash2_ec.rs"]
pub mod phash2_ec;
#[path = "../../../../runtime/src/value.rs"]
pub mod value;
#[path = "../../native/reader.rs"]
pub mod reader;
#[path = "../../native/literate.rs"]
pub mod literate;
#[path = "../../../../runtime/src/ec_vm.rs"]
pub mod ec_vm;
#[path = "../../native/ecimg.rs"]
pub mod ecimg;
#[path = "../../../ui/native/html_ec.rs"]
pub mod html_ec;
#[path = "../../../../runtime/src/macro_eval.rs"]
pub mod macro_eval;
#[path = "../../../../runtime/src/closure_edges.rs"]
mod closure_edges;

pub mod wasm_host;
pub use wasm_host as host_ec;

pub mod jit_cnp {
    pub struct AutoTierJitCode;
}

pub mod runtime {
    pub mod mpk {
        pub struct MpkRealmRegion;
        impl MpkRealmRegion {
            pub fn allocate(_bytes: usize) -> Result<Self, String> {
                Ok(Self)
            }
            pub fn is_hardware_isolated(&self) -> bool {
                false
            }
            pub fn pkey_id(&self) -> Option<u32> {
                None
            }
            pub fn with_access<R, F: FnOnce(&mut [u8]) -> R>(&mut self, f: F) -> R {
                let mut dummy = [0u8; 8];
                f(&mut dummy)
            }
        }
    }

    pub mod fiber_sched {
        use crate::macro_eval::SharedWorld;
        use crate::value::Value;
        use std::sync::atomic::AtomicU64;
        use std::sync::{Arc, RwLock};

        pub struct BrowserFiberSched;
        static SCHED: BrowserFiberSched = BrowserFiberSched;
        pub fn fiber_scheduler() -> &'static BrowserFiberSched {
            &SCHED
        }
        impl BrowserFiberSched {
            pub fn spawn_oneshot<F: FnOnce() + Send + 'static>(&self, f: F) {
                f();
            }
            #[allow(clippy::too_many_arguments)]
            pub fn register_actor(
                &self,
                _pid: u64,
                _realm_id: u64,
                _init_state: Value,
                _handler: Value,
                _world: Arc<RwLock<SharedWorld>>,
                _world_ver: Arc<AtomicU64>,
                _ns: String,
                _silent: bool,
            ) {
            }
        }
    }
}

pub mod store_ec {
    use crate::value::Value;
    pub fn dispatch_ec_store(_name: &str, _args: &[Value]) -> Result<Option<Value>, String> {
        Ok(None)
    }
}

pub mod web_ec {
    use crate::macro_eval::EvalRuntime;
    use crate::value::Value;
    pub fn dispatch_ec_web(
        rt: &mut EvalRuntime,
        name: &str,
        args: &[Value],
    ) -> Result<Option<Value>, String> {
        crate::wasm_host::dispatch_browser_web(rt, name, args)
    }
}
