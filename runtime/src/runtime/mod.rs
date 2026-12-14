//! Core Native Runtime Substrate (`runtime/src/runtime/`).
//!
//! Domain-organized low-level silicon & OS primitives:
//!   - `timing_wheel`: Single-thread hashed timer service powering `ec.system.process/send-after` (0 OS threads per timer!)
//!   - `modal_arena`:  8-byte `ModalHeader`, per-actor bump/slab `RegionArena` (O(1) kill) & `DeferredDropQueue`
//!   - `mpk`:          Linux Hardware Memory Protection Keys (`pkey_alloc` / `pkey_mprotect` / `wrpkru`) probe & realm region
//!   - `flight_recorder`: 16-byte cache-aligned lock-free 1 MB causal ring buffer (`ec.trace/*`)
//!   - `io_probe`:     Linux `io_uring_setup` capability probe + unified `CoreReactor` trait
//!   - `worker_pool`:  Bounded M:N worker pool for HTTP/I/O dispatch (eliminating per-request OS threads)

pub mod flight_recorder;
pub mod io_probe;
pub mod modal_arena;
pub mod mpk;
pub mod poller;
pub mod timing_wheel;
pub mod worker_pool;
pub mod fiber_sched;
pub mod io_uring_reactor;
#[path = "../../../packages/compute/native/tensor_simd.rs"]
pub mod tensor_simd;
#[path = "../../../packages/compute/native/vulkan_compute.rs"]
pub mod vulkan_compute;
pub mod typed_buf;
