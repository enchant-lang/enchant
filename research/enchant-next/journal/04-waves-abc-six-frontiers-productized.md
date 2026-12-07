# Engineering Journal 04 — Waves A, B & C Productized (Frontiers 6–11)

**Date:** 2026-12-07
**Commits:** `835cb1459` (F11) · `1a56a22b9` (F6) · `351bc88e3` (F8) · `75b3187c8` (F9) · `7702e677f` (F7) · `9f0ca1c28` (F10)
**Host Silicon:** Linux 6.18.55 x86_64 (16 cores, AVX2+FMA, Dual-Key Hardware MPK `pkey=1,2`, `io_uring`, NVIDIA GeForce GTX 1660 Ti + Intel UHD Graphics 630, Nix `wasm-ld`)
**Cargo Dependencies Added:** **0** (zero external crates across all 11 frontiers!)

---

## 1. Waves A → B → C Production Summary (Minimal Rust, Maximal Pure Enchant)

| Wave | Frontier | Rust Added | Enchant Stdlib Shipped | `ec verify --deep --strict` |
|---|---|---|---|---|
| **A** | **11. Bitemporal DBSP ↔ Vulkan GPU Computing** | Persistent lazy `VkEngine` (`alloc_ssbo`, `patch_ssbo`, `dispatch_compute`, `read_ssbo`, `free_ssbo`) in `runtime/vulkan_compute.rs` + `ec.gpu/*` | `ec.spirv/emit-ssbo-kernel` (`:affine`, `:quad`) + `priv/std/ec/gpu_image.ec` | 0 warnings, 0 witnesses, 2 kernel AARA bounds |
| **A** | **6. Living Human + Agent Workspace** | **0 lines** | `priv/std/ec/living_workspace.ec` (MPK speculative branches + live HTTP human-in-the-loop restarts + bitemporal code/state) | 0 warnings, 0 witnesses (`0.40 ms`) |
| **B** | **8. Distributed Causal Time-Travel Debugger** | **0 lines** | `priv/std/ec/cluster_debug.ec` (HLC + single-atom causal ring + DAG stitch + ancestry + shrink) | 0 warnings, 0 witnesses, 2 kernel AARA bounds (`0.49 ms`) |
| **B** | **9. Tier-1.5 Epoch-Guarded Inlining + Differentiable PGO** | `try_inline_leaf_calls` + hoisted x86_64 `cmp [rdx], epoch; jne deopt` + hot-reload `bc_fns` invalidation | `priv/std/ec/tune.ec` (AVX2 AD → proof kernel `[lo, hi]` → `GenPinnedConstant` x86_64 hot-pin) | 0 warnings, 0 witnesses, 1 kernel AARA bound (`0.94 ms`) |
| **C** | **7. Proof-Carrying Zero-Copy MPK Mesh** | Per-fn `:qtt-fns` export in `ec.anf/inspect` + dual-key `zero_copy_cross_realm_transfer` (`ec.mpk/zero-copy-transfer`) | `priv/std/ec/mesh.ec` (QTT-linearity-gated `:mpk-zero-copy` / `:mpk-copy-on-transfer` / `:cluster-tcp`) | 0 warnings, 0 witnesses (`1.83 ms`) |
| **C** | **10. Local-First Isomorphic Edge ↔ Native Sync** | **0 lines** (+ verified `805 B` `no_std` `wasm32` kernel via Nix `wasm-ld`) | `priv/std/ec/sync.ec` (offline 0 ms putback+DBSP + binary `term-encode` `/sync` delta convergence) | 0 warnings, 0 witnesses, 2 kernel AARA bounds (`0.55 ms`) |

---

## 2. Measured Silicon Numbers & Key Real-World Discoveries

1. **Pure-Enchant Executable SPIR-V 1.3 Live on NVIDIA GTX 1660 Ti (Frontier 11):**
   - `ec.spirv/emit-ssbo-kernel` compiles executable GLCompute SSBO shaders (`764 B` `:affine`, `784 B` `:quad`) with zero `glslc`/`shaderc` and zero Vulkan Cargo crates.
   - Across `1,048,576` floats (`4.0 MB` `DEVICE_LOCAL` VRAM):
     - Full 4 MB PCIe upload + compute + readback: **`2,785.0 µs`**
     - $O(|\Delta|)$ `256 B` partial `vkCmdCopyBuffer` VRAM patch + compute + window readback: **`129.3 µs`** (**`21.54×` faster!**)
     - 16 speculative "what-if" worlds (`16.7M` GPU threads): **`1,553.6 µs`** (**`97.1 µs/world`**)
     - Sound GPU memoization hit: **`150 ns`** (`0` GPU dispatch)
   - Full `ec.gpu-image` production test passes live on NVIDIA GeForce GTX 1660 Ti while non-GPU CLI invocations stay at **~5 MB RSS** thanks to lazy `dlopen("libvulkan.so.1")`.

2. **Hardware MPK Zero-Copy Mesh vs. Loopback TCP (Frontier 7):**
   - Dual-key hardware MPK (`pkey_a=1`, `pkey_b=2`) enforces real kernel `SIGSEGV` (`SEGV_PKUERR`, signal 11) on cross-realm reads and transfers linear ownership in **`23.4 ns`** (`~7.8 ns/wrpkru`) — **`245.9×`** faster than 4 KB TCP loopback, **`944.0×`** faster than 64 KB, and **`12,803.8×`** faster than 1 MB!
   - Exporting per-function `:qtt-fns` directly from `ec.anf/inspect` let `ec.mesh/plan-route` prove zero aliasing statically before choosing `:mpk-zero-copy`.

3. **Live Hot-Reload Semantics Under Tier-0 & Tier-1.5 Inlining (Frontier 9):**
   - Prototyping immediately caught that redefining `(defn helper ...)` after a caller compiled to Tier-0 `Op::CallUserFn(old_fid, ...)` kept calling `old_fid` unless `define_var` invalidated `bc_fns` on existing-var redefinition!
   - Combining **Tier-1.5 leaf callee inlining** (`try_inline_leaf_calls`) + **hoisted 1-instruction x86_64 `world_ver` epoch guard (`1.92 ns` deopt)** + **hot-reload `bc_fns` invalidation** gave Enchant BOTH native inlined speed (`16.0×` vs heap+call) AND 100% live Lisp-Machine redefinition fidelity (`batch-score` immediately reflects redefined `score-step`).

4. **Verifier-Driven Concurrency Tightening (`ec verify --deep --strict`):**
   - Running strict verification on our own new modules caught `LOCK_REENTRY_RISK` in `ec.cluster-debug/record-event!` (driving a cleaner single-atom linearizable CAS state map!) and `MONOTONE_STATE_GROWTH` in `ec.sync/sync-now!` (driving explicit ring-cap eviction!).

5. **Two-Tier WASM Path (Frontier 10):**
   - Compiling `wasm_dbsp_kernel.rs` via Nix `wasm-ld` produced an **`805-byte`** real `wasm32-unknown-unknown` bitemporal + DBSP kernel, while `cargo check --lib --target wasm32-unknown-unknown` pinpointed just 32 `#[cfg(not(target_arch = "wasm32"))]` lines separating the full `ec_vm` runtime from browser WASM.
