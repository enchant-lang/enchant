---
name: enchant-tools
description: Practical tools and workflows for deep code understanding, proof-gutter LSP/MCP navigation, AST-aware structural editing, live Lisp-Machine experimentation, stackless M:N fiber actors, multi-tenant MPK-isolated realms, fused reactive DBSP views, AVX2/SPIR-V ML, and automatic formal guarantees when building Enchant / Beam-Lisp applications (.ec, .ec.org, .bl, .bl.org). Covers `ec lsp` (with proof-gutter inlayHints), `ec mcp` (9 stdio JSON-RPC tools incl. `enchant_edit`), `ec ask`, `ec similar`, `ec probe`, `ec eval`, `ec watch`, `ec test`, `ec verify --deep --emit-repro`, `ec gate`, `ec radar`, `ec drift`, `ec daemon`, `ec.workbench`, `ec.edit`, `dev.verify.rules`, `smt`, `ec.actor`, `ec.replay`, `ec.dbsp-graph`, `ec.live-reactive`, `ec.realm-policy`, `ec.image-build`, `ec.ml`, `ec.auto-tier`, `ec.tune`, `ec.ws-hub`, `ec.live-dom`, `ec.sync`, `ec.cluster`, `ec.cluster-debug`, `ec.mesh`, `ec.living-workspace`, `ec.spirv`, `ec.gpu/*`, `ec.gpu-image`, `ec.immune`, `ec.agent-loop`, `ec.pgo`, `ec.sim`, `ec.choreography`, `ec.image`, and `ec.trace`.
---
## Architecture review

Preview safe edits with `ec smell --fix`. Add `--apply` to receive an undo receipt.

Run `./bin/ec smell --json` at the repository root. Use `--git REV` for all changes since a commit, or `--all` to inspect existing advisories. Check the reported file, line and suggested fix. Errors block CI. Review similarity, size and unused-code hints with live callers before changing a public API. Run `./bin/ec gate PATH...` for architecture and source verification. See `docs/architecture/conventions.ec.org`.

For declarative blueprint reconciliation (`rig.core/step`), Datom-backed state & history (`rig.store`), managed OS process trees, and fuzz/exhaustive testing (`rig.sim`, `rig.explore`), use `rig` (`ec ask modules rig --tree`, `packages/rig/README.ec.org`, `examples/rig/run.ec`).

For Datom-native SHA-256 version control with JJ workflows, polyglot structural merge, uKanren proofs, SSH/HTTP (`evchub`) replication, and opt-in Git compatibility, use `ec vc` (`ec vc status --json`, `ec ask modules vc --tree`, `packages/vc/README.ec.org`).


# Enchant Practical Development Toolbelt — Deep Understanding, Live Experimentation & Automatic Guarantees

Use `ec` (`./bin/ec` or `ec` on `PATH`) throughout every stage of building Enchant / Beam-Lisp applications (`.ec`, `.ec.org`, `.bl`, `.bl.org`). It unites **proof-gutter LSP navigation**, **AST-aware structural editing**, **live millisecond experimentation**, **resumable debugging & atomic multi-file transactions**, **stackless M:N fiber actors**, **deterministic trace replay**, and **automatic formal guarantees with auto-synthesized regression tests** in one cohesive ~5–39 MB substrate.

## Memory and latency checks

Use `enchant_memory` to compare two snapshots of the same running MCP realm PID.
For a slow Linux process, sample without attaching a debugger. For reproducible
regressions, profile a **trusted** quiet file ending in a zero-argument function.
The probe executes its setup once, then repeats the function.

```sh
ec mem --pid "$PID" --samples 50 --interval-ms 200 --json
ec mem --probe tick.ec --warmup 100 --samples 5 --iterations 100 \
  --max-growth live-atoms=0 --max-growth interned-names=0 --json
```

Use a build that lists `ec help mem`. In an Enchant checkout use `./bin/ec`
with `ENCHANT_CORE_BL="$PWD/runtime/bootstrap/core.ec"`. Run `./bin/ec task memory` for
the shipped retention and rendering probes. Start with `ec lint --json` on
changed files. Compare the same workload with `--collect` to identify cycles.
Separate allocation churn from retained cells, and process swap from host-wide
swap traffic. A gate breach exits nonzero. Check the report's `exceeded` field.

## Setup & REPL-First Interactive Workflow

**Always develop Enchant projects interactively inside the living project realm REPL first** — via `ec mcp` (`enchant_repl_*` tools) or `ec repl` / `ec realm serve` — instead of blind edit → full-suite loops:

```sh
EC=./bin/ec  # or `ec` on PATH (wraps ~/.local/bin/enchant-native)
# Optional: start a shared living project realm socket that both `ec repl` and `ec mcp` attach to:
$EC realm serve --socket .enchant/realm.sock
# Or open the smart Common Lisp / Smalltalk terminal REPL directly:
$EC repl
# Build the persistent incremental index once per repo (~98 ms warm reload for 16,000+ fns):
$EC index runtime/bootstrap priv/host runtime/library runtime/support
```

**REPL-First Loop (for Agents & Humans):**
1. **Explore live (Smalltalk style):** Use `enchant_repl_discover` (`browse`, `spotter`, `doc`, `source`, `senders`, `implementors`, `what-can`, `find-fn`, `proof`) and `enchant_repl_inspect` before editing files. Use `trace` / `trace-log` instead of `println`.
2. **Prototype & debug in place (Common Lisp / Smalltalk restarts):** Run expressions with `enchant_repl_eval`. When an error returns `status: "suspended"` (`debug_id`, `frames`, `restarts`), inspect live locals via `enchant_repl_debug` (`eval-in-frame`, `inspect`), implement missing fns (`implement-and-retry`), extend missing protocols (`extend-protocol-and-retry`), or fix buggy fns (`redefine-and-retry-frame`), and resume execution without unwinding.
3. **Promote & capture:** Freeze fixed calls with `capture-example`, promote verified REPL defs into `.ec` files via `enchant_repl_commit_def` (`ec.edit` + `ec.workbench` tx + `ec.anf/inspect`), and test risky changes safely in `enchant_repl_fork` (`ec.realm/run-isolated {:reap? true}`).
4. **Gate before commit:** Run `$EC verify --deep`, `$EC test`, and `$EC gate`.

---

## 1. Deep Code Understanding & Proof-Gutter Navigation

### Native Proof-Gutter Language Server (`ec lsp`)
Connect any LSP editor (see drop-in kits in `tools/editors/nvim-enchant/enchant.lua` and `tools/editors/vscode-enchant/README.md`) to `$EC lsp`:
- **Live diagnostics (`< 2 ms` per edit):** Syntax errors, `DYNAMIC_ATOM_INTERN`, `MONOTONE_STATE_GROWTH`, `LOCK_REENTRY_RISK`, and concolic `DIV_BY_ZERO` witnesses.
- **Inline Proof Gutter (`textDocument/inlayHint`):** Displays live verified badges right beside functions (`✓ 2×i48 · ≤64B heap · 2/2 linear` or `⚠ witness: b = 0`).
- **Proof-Carrying Hover (`textDocument/hover`):** Shows exact purity, Tier-1 unbox eligibility, return tag, Perceus borrow-parameter ratio, egglog rewrites, IC3/PDR invariants, and AARA heap bounds.
- **Navigation & Lenses:** `documentSymbol`, `definition`, `references`, and clickable `▶ Run example` / `⚡ Probe` CodeLenses over every `defexample` and `defn`.
- Verify anytime with `$EC lsp --self-test`.

### Semantic, Structural & Call-Graph Discovery (`ec ask`, `ec similar`, `ec clones`)
```sh
$EC ask -k 5 "where do we validate a transaction schema"
$EC ask --pure -k 10 "checksum fold"
$EC ask impact datom.tx/validate packages/datom/src     # exact reverse call-graph (~4 ms)
$EC ask callers datom.tx/validate packages/datom/src
$EC ask reachable datom/transact! packages/datom/src
$EC ask symbols path/to/file.ec
$EC ask dead-code path/to/file.ec
$EC similar datom.tx/validate packages/datom/src        # algorithmic twins across renames
$EC clones runtime/library runtime/support
```

### Live Causal Flight Recorder & Deterministic Replay (`ec.trace/*` + `ec.replay`)
Capture live actor spawns/exits/kills from the lock-free 1 MB ring buffer, replay deterministically, and shrink failing schedules to minimal repros:
```clojure
(require [ec.replay :as replay])
(ec.trace/reset!)
;; ... run concurrent actors ...
(let [sched (replay/capture-schedule 64)]
  (replay/shrink-schedule sched my-failure-pred))
```

---

## 2. Live Lisp-Machine Experimentation & Structural Editing

### Probe Any File or Function in Milliseconds (`ec probe` & `ec eval`)
```sh
$EC probe path/to/file.ec                               # timing, purity & FBIP reuse hits
$EC probe path/to/file.ec --expr '(my.ns/calculate 42)' # load & evaluate live expression
$EC probe --json path/to/file.ec --expr '(my.ns/calculate 42)'
$EC eval '(-> 10 (+ 5) (* 2))'                          # quick eval (~1.5 ms)
```

### Resumable Conditions, Live Examples & Atomic Multi-File Transactions (`ec.workbench` & `ec.edit`)
- **Inline live examples (`wb/defexample`) + save watcher:** Keep `$EC watch path/to/app.ec --run --git HEAD` running (~4 MB RSS) for instant check + lint + verify + drift + run on every save.
- **Resumable Conditions & Restarts (`wb/with-condition-handler`, `wb/with-restarts`, `wb/signal-condition`):** Offer named recovery restarts (`:clamp`, `:skip`, `:use-value`, `:retry`) at the failure site so an outer policy resumes in place without unwinding the stack or aborting a batch.
- **AST-Aware Structural Edits (`ec.edit` & MCP `enchant_edit`):** Replace or insert definitions by symbol name using exact zero-copy AST spans, validated by `Reader` + `ec verify` before writing, with one-call atomic rollback (`wb/rollback-tx!`):
  ```clojure
  (require [ec.edit :as edit] [ec.workbench :as wb])
  (let [ed (edit/apply-structural-edit! "app.ec" "divide" "(defn divide [a b] (if (> b 0) (/ a b) 0))")]
    ;; if anything fails downstream: (wb/rollback-tx! (:tx ed))
    ed)
  ```

### Modular Test Suites (`ec test`) & Deterministic Chaos Simulation (`ec.sim`)
```sh
$EC test tests/ec                   # discovers & runs all modular *_test.ec suites
$EC test --json tests/ec/runtime    # machine-readable JSON for CI & agents
```
Use `ec.sim` to fuzz actor protocols across hundreds of adversarial interleavings, drops, and live `v1 -> v2` reloads (`sim/fuzz-seeds`)—failures shrink to one deterministic integer seed.

---

## 3. Automatic Formal Guarantees, Auto-Repro Witnesses & Custom Rules

### Function laws

Use `ec prove ns/fn --json` for a list identity, integer/piecewise predicate (with K08 kernel branch replay), or 2D grid symmetry across same- or cross-namespace helpers. Repeat `--assume NAME` for affine premises (add `--machine` for signed 64-bit/BigInt semantics), use `--policy none|propext|quot|classical` for explicit axiom control, `--pass optimize` for live translation validation of `compiler.optimize/optimize-form-in`, and `--cases JSON` for explicit finite execution. Check scope, assumptions, affected callers, and cached dependents before reporting results.

### Fast Static Check (`ec verify`), Deep Proofs (`ec verify --deep`), & Auto-Repro (`--emit-repro`)
```sh
# Fast (<1 ms) static check: purity, borrows, dynamic-atom DoS, monotone-leak, lock-reentry:
$EC verify path/to/file.ec
$EC verify --strict --json path/to/file.ec

# Deep 6-stage verification (~0.3–3 ms, SHA-256 cached & independently kernel-checked!):
#   • Reduced-product & interprocedural interval analysis
#   • IC3/PDR inductive invariants proving bounded loops never overflow i48
#   • AARA worst-case heap-bound byte caps
#   • QTT {0, 1, ω} parameter linearity (zero-branch Perceus FBIP eligibility)
#   • Concolic concrete witnesses (e.g. `input=[iters = 0]` for unguarded `/`)
$EC verify --deep path/to/file.ec
$EC verify --deep --emit-repro path/to/file.ec     # synthesizes ready-to-run (wb/defexample ...) tests!

# ONE-COMMAND pre-commit gate (check + lint + verify + radar + drift + live run):
$EC gate --git HEAD --run path/to/file.ec
```

### Custom Domain Rules & Optional SMT (`dev.verify.rules`, `smt`, `ec.verify`)
- **`dev.verify.rules` (`packages/dev/src/verify/rules.ec`):** Write custom static rules in plain `.ec` over `(ec.anf/inspect src)` and certify heap/invariant bounds directly against the trusted kernel (`ec.kernel/check-invariant`, `ec.kernel/check-aara`).
- **`smt` (`packages/logic/lib/smt.ec`):** Homoiconic SMT-LIB2 emitter + SHA-256 proof cache + optional `z3` bridge (works offline via built-in kernel fallback).
- **`ec.verify` / `ec.choreography`:** Server memory theorems (`v/check-server-memory`), app security lattices (`v/check-ifc`), Cambria `v1 <-> v2` lens checks (`v/verify-lens`), and deadlock-free multiparty choreography projection (`chor/project-all`).

---

## 4. Scalable App Building Blocks (Stackless Fibers, MPK Realms, Reactive DBSP, AVX2/SPIR-V ML)

- **Stackless M:N Fiber Actors & OTP (`ec.proc/spawn-actor`, `ec.actor`):**
  Spawn thousands of concurrent GenServer actors (`actor/start-server`, `actor/call`, `actor/cast`) and `:one-for-one` supervisors (`actor/start-supervisor`) on a fixed M:N worker pool (~160 B idle, 0 OS threads per actor, full OTP `:DOWN`/`:EXIT`/`:kill` parity).
- **Fused Incremental Reactive Views & Live Putback (`ec.dbsp/*`, `ec.dbsp-graph`, `ec.live-reactive`):**
  Compose `filter`, `map`, `distinct`, `group-sum`, and `top-k` pipelines with automatic algebraic fusion (`dg/compile-view`), then mount live onto a stackless actor (`lr/mount-dbsp!`) streaming $O(|\Delta|)$ patches over PubSub/WebSockets with validated bidirectional `ec.image/putback` edits and `as-of` time-travel.
- **Multi-Tenant Hardware-MPK Isolated Realms & Immortal Constants (`ec.realm/run-isolated`, `ec.realm-policy`, `ec.mem/freeze-immortal`, `ec.image-build`):**
  Run untrusted tenant jobs inside isolated realms with scoped `ec.table/*`, `ec.pubsub/*`, `ec.proc/register`, `ec.dbsp/*`, virtual `:cwd` & `:env`, fail-closed `:caps` (`:fs-roots`, `:net`, `:cmd`, `:max-actors`), AARA-derived `:max-heap-bytes`, and opt-in `:mpk? true` hardware isolation (`rpol/run-certified-tenant`). Freeze shared static config/routes into zero-RC `TAG_IMMORTAL` with `ec.mem/freeze-immortal` or `ec.mem/freeze-world-constants!`.
- **Live 3-Tier Adaptive JIT (`ec.auto-tier`, `ec.jit/tier-stats`):**
  Ordinary unannotated pure Enchant `defn`s automatically tier up from AST -> Tier-0 register bytecode (`@4` calls) -> Tier-1 Option C x86_64 native machine code (`@64` calls) with inline hardware-`OF` (`jo deopt`) fallback to exact BigInt and zero-frame-push leaf calls. Audit eligibility statically with `(ec.auto-tier/audit-source src)` and inspect live counters with `(ec.auto-tier/live-stats)`.
- **Kernel `io_uring` HTTP & Stackless WebSocket Room Hubs (`ec.http/serve!`, `ec.ws-hub`):**
  `ec.http/serve!` automatically accepts TCP connections on Linux `io_uring` (`:reactor :io-uring`, graceful `:epoll` fallback; inspect `:io-uring-accepts` via `ec.http/pool-stats`). Multiplex thousands of concurrent room sessions on 160 B stackless M:N fibers with capacity backpressure via `ec.ws-hub` (`start-hub!`, `join!`, `leave!`, `broadcast-room!`, `hub-stats`, `stop-hub!`) backed by atomic CAS `swap!`.
- **Live End-to-End DBSP DOM & Bidirectional Browser Putback (`ec.live-dom`):**
  Mount a full reactive web app with zero JS bundler (`live-dom/mount-app!`): serves SSR HTML with provenance-tagged editable lenses (`data-ec-lens`), streams O(|delta|) HTML row patches (`POST /delta`), enforces lens invariants (`400`/`422`/`200` on `POST /putback`), and supports bitemporal time-travel (`GET /as-of/:tx`).
- **Multi-Node Distributed Cluster & Partition Chaos Verification (`ec.cluster`):**
  Run real multi-node TCP clusters with binary-framed `term-encode` RPC (`cluster/start-node!`, `cluster/rpc!`), deadlock-free choreography-projected 2PC with validator-veto `:abort` rollback (`cluster/two-pc-projection`, `cluster/transact-2pc!`), replicated bitemporal `ec.image` snapshots (`cluster/snapshot!`), and deterministic adversarial partition fuzzing (`cluster/simulate-partition`).
- **Native AVX2 FMA Tensors, Lazy Vulkan 1.4 SPIR-V & Autonomous Repair Loops (`ec.ml`, `ec.spirv`, `ec.gpu/compile-spirv`, `ec.agent-loop`, `ec.pgo`):**
  Run shape-checked 256-bit AVX2 FMA forward & reverse-mode AD (`ml/dense-forward-avx2`, `ml/dense-backward-avx2`, `ec.ml/dot`, `ec.ml/matmul`), emit SPIR-V 1.3 binaries (`spirv/emit-compute-kernel`) and compile them lazily on real Vulkan GPUs (`ec.gpu/compile-spirv` via `dlopen`, 0 MB startup RSS tax), run verifier-gated autonomous code repair (`agent-loop/diagnose-source`, `agent-loop/gate-proposal!`, `agent-loop/run-repair-loop!`), and specialize hot stable constants (`pgo/record-observation`, `pgo/call-specialized`).
- **Tier-1.5 Epoch-Guarded Speculative Inlining & Proof-Bounded Tuning (`ec.tune`, `:inlined-fns`):**
  Hot loops calling pure leaf helpers automatically inline into native x86_64 machine code guarded by a hoisted `world_ver` epoch check (preserving 100% live hot-reload semantics on redefinition). Use `ec.tune` (`create-tunable!`, `tune-toward!`, `read-pinned`) to optimize live parameters via AVX2 reverse-mode AD, certify bounds via `ec.kernel/check-invariant`, and hot-pin native x86_64 immediates.
- **Bitemporal DBSP ↔ Vulkan GPU Computing (`ec.gpu/*`, `ec.spirv/emit-ssbo-kernel`, `ec.gpu-image`):**
  Compile executable SPIR-V 1.3 SSBO compute shaders in pure Enchant (`spirv/emit-ssbo-kernel :affine|:quad`) and run them lazily on Vulkan GPUs via `ec.gpu/{info,alloc-ssbo,patch-ssbo!,dispatch!,read-ssbo,free-ssbo!}` (0 MB startup RSS tax). Orchestrate immutable VRAM snapshots, $O(|\Delta|)$ sparse DMA patching (`patch-delta!`), 2-axis shader time-travel (`register-shader!`), sound memoization (`run-pass!`), speculative GPU branch sweeps (`speculative-eval!`), validated `ec.image/putback` parameter steering (`steer-params!`), true O(|Delta|) scattered GPU DBSP (`patch-dirty-indirect!` via `ec.gpu/dispatch-indirect!` + `spirv/emit-dirty-ssbo-kernel`), and arbitrary nested pure-Enchant formula compilation to Vulkan shaders (`spirv/compile-expr-kernel`) through `ec.gpu-image` & `ec.spirv`.
- **Living Human + Agent Workspaces (`ec.living-workspace`):**
  Combine shared bitemporal code+state (`transact!`, `as-of`), parallel hardware-MPK sandboxed speculative agent branches (`evaluate-speculative-branches!`), and live HTTP resumable human-in-the-loop restarts (`run-with-human-restarts!`).
- **Proof-Carrying Zero-Copy MPK Mesh (`ec.mesh`, `ec.mpk/zero-copy-transfer`, `:qtt-fns`):**
  Route cross-realm transfers using per-function QTT linearity (`mesh/plan-route`, `mesh/send-mesh!`) — dispatching same-host QTT-linear payloads over dual-key hardware MPK zero-copy handoff (`:mpk-zero-copy`), aliased payloads over safe copy (`:mpk-copy-on-transfer`), remote nodes over `ec.cluster` TCP, 15-key hardware MPK LRU multiplexing (`mesh/touch-realm-lru!`, `mesh/lru-stats`), and CPU-PKRU-sealed zero-copy GPU DMA (`mesh/send-mpk-gpu!` via `VK_EXT_external_memory_host`).
- **Distributed Causal Time-Travel & Local-First Sync (`ec.cluster-debug`, `ec.sync`):**
  Trace multi-node `ec.cluster` causality with compact HLCs (`new-recorder`, `record-event!`, `stitch-causal-dag`, `trace-ancestry`, `shrink-distributed-anomaly!`) and build offline-capable local-first apps with identical `ec.image` + `ec.dbsp-graph` + `ec.image/putback` on Edge & Server syncing minimal binary `term-encode` deltas (`sync/make-replica`, `sync/apply-local!`, `sync/mount-sync-server!`, `sync/sync-now!`).
- **Self-Healing Autonomous Clusters (`ec.immune`):**
  Wire closed-loop autonomous repair across live clusters (`immune/diagnose-and-shrink`, `immune/verify-candidates-mpk!`, `immune/select-policy-on-gpu!`, `immune/propose-human-gated-patch!`) uniting HLC causal shrinking, hardware-MPK repair verification, live GPU policy sweeps, and human-approved atomic 2PC hot-patches.
- **Auto-Adjoint Differentiable SPIR-V & Structured CFG GPU Shaders (`ec.gpu-diff`, `ec.spirv`):**
  Symbolically differentiate and algebraically simplify pure numeric Enchant ASTs (`gdiff/diff-ast`, `gdiff/compile-differentiable-kernel`), compile forward + exact analytical adjoints (`:fwd`, `:dx`, `:dscale`, `:dbias`) to SPIR-V 1.3, and train parameters directly on Vulkan GPUs (`gdiff/train-gpu!`). Emit structured-CFG SPIR-V 1.3 kernels (`spirv/emit-if-relu-kernel`, `spirv/emit-loop-recur-kernel`) and signed `i32` atomic DBSP reductions (`spirv/emit-atomic-group-sum-kernel` + `ec.gpu/{alloc-i32-ssbo,patch-i32-ssbo!,read-i32-ssbo}`).
- **Pin-Once MPK Zero-Copy GPU Rings, Zero-Cold-Start GPU Sidecar & Sharded GPU Clusters (`ec.gpu/*-mpk-ring*`, `ec.gpu-daemon`):**
  Allocate persistent hardware-MPK-sealed zero-copy GPU rings (`ec.gpu/{alloc-mpk-ring,write-mpk-ring!,free-mpk-ring!}` — ~37 us/req sealed DMA), serve warm zero-cold-start GPU requests over `io_uring` HTTP (`gd/start-gpu-sidecar!`, `gd/sidecar-dirty!`, `gd/stop-gpu-sidecar!`), and coordinate horizontally sharded multi-node TCP x VRAM partitions with 2PC + HLC causal DAGs (`gd/start-sharded-gpu-cluster!`, `gd/transact-sharded-gpu!`, `gd/stop-sharded-gpu-cluster!`).
- **GPU-Resident Zero-Readback Autodiff & Proof-Gated `defn` -> SPIR-V Compiler (`ec.gpu-diff/train-gpu-resident!`, `ec.spirv/compile-defn->spirv`):**
  Run multi-step GPU training epochs 100% resident in Vulkan VRAM (`gdiff/train-gpu-resident!` — fused forward+adjoint+Q16.16 `OpAtomicIAdd` + in-VRAM SGD step, 0 per-step PCIe readbacks, ~12–20x speedup). Compile ordinary unannotated pure Enchant `(defn ...)` strings (with `let`, nested `if/else`, and `loop/recur`) directly to SPIR-V 1.3 gated by `ec.anf/inspect` purity & 0-witness checks via `spirv/compile-defn->spirv`.
- **GPU-Resident Incremental DBSP Live-DOM & Multi-Tenant MPK GPU Sidecar (`ec.gpu-live-dom`, `ec.gpu-daemon/start-mpk-gpu-daemon!`):**
  Stream ~41–80 us `OpAtomicIAdd` indirect GPU `GROUP BY SUM` deltas directly into minimal `ec.live-dom` HTML patches over `io_uring` HTTP with validated `/putback` (`422`/`200`) and `/as-of/:tx` time-travel (`gld/mount-gpu-live-dom!`, `gld/push-gpu-delta!`, `gld/putback-lens!`, `gld/as-of-tx`). Serve isolated tenants inside one persistent GPU sidecar over Pin-Once, CPU-PKRU-sealed hardware-MPK zero-copy GPU DMA rings (`gd/start-mpk-gpu-daemon!`, `gd/tenant-dma!`, `gd/stop-mpk-gpu-daemon!`).
- **Clean Hierarchical Domain Packages & Wave-6 Silicon Engines (`ec.gpu.*`, `ec.dist.*`, `ui.render.*`, `ec.jit`):**
  - `ec.gpu.diff`: Single-command-buffer fused Vulkan epoch graphs (`gdiff/train-gpu-graph!` via `ec.gpu/dispatch-graph!` + `vkCmdPipelineBarrier`, ~299 us for 50 steps = ~300x speedup!) and on-chip `Workgroup` SRAM + `OpControlBarrier` 4-param multivariate training (`gdiff/train-linear4-gpu!`, 64x fewer global atomics, ~637 us for 120 epochs x 1,024 3D samples!).
  - `ec.gpu.place`: Proof-directed automatic CPU Option C JIT <-> Vulkan GPU placement with pre-warmed reusable SSBO pool (`place/create-placed!`, `place/map-placed!`, `place/destroy-placed!` — auto-routes small batches to CPU JIT and large batches to warm Vulkan GPU for ~41x end-to-end speedup with 100% bit-exact parity).
  - `ec.gpu.mirror` / `ec.gpu.sidecar` / `ec.dist` / `ec.dist.gpu-cluster` / `ui.render.web.reactive` / `ui.render.web.gpu.dom` / `ec.jit`: Canonical domain namespaces (legacy flat names kept as thin facades), including privacy-preserving non-IID sharded GPU federated learning (`dist/train-federated!` — 0 raw data leaves shard VRAM, 8-byte FedAvg synced via live TCP 2PC + HLC causal DAG).
- **Unboxed Typed Buffers, 256-Bit AVX2 Float Kernel JIT & Zero-Boxing GPU Transfer (`ec.simd`, `ec.buf/*`, `ec.gpu.place/map-placed-buf!`):**
  Allocate unboxed contiguous `f32` buffers (`simd/f32-zeros`, `simd/f32-ramp`, `simd/f32-from-vec`, `simd/free!`), compile ordinary unannotated pure Enchant `(defn name [x scale bias] ...)` functions (with `let` + nested branchless `if/else`) gated by `ec.anf/inspect` directly to 256-bit x86_64 AVX2 machine code (`simd/compile-defn->avx2`, `simd/run!`, `simd/run-par!` — ~1,800–3,000x faster than interpreted `mapv`, 1M floats in ~3.1 ms across cores!), and dispatch directly to Vulkan SSBOs with zero per-element `Value` boxing (`ec.gpu/{alloc-ssbo-buf,patch-ssbo-buf!,read-ssbo-buf!}`, `place/map-placed-buf!`).
- **Pure-Enchant Nonlinear Deep Learning, Warp-Shuffle SPIR-V, Live Training Dashboard & Native `io_uring` Binary RPC (`F34–F39`):**
  - `ec.gpu.diff`: Train a real 2-layer ReLU MLP (`train-mlp-xor-gpu!`, 17 weights, 400 epochs in 1 `VkCommandBuffer` = ~2.9 ms, `MSE ~ 3.3e-10`) and Vulkan 1.1+ hardware warp-shuffle `OpGroupNonUniformFAdd` layers (`train-linear4-subgroup-gpu!`, 0 SRAM, 0 barriers, ~753 us).
  - `workbench.dashboard.training`: Live `io_uring` GPU training dashboard (`mount-train-board!`, `step-epochs!`, `steer-lr!` with `422`/`200` `/putback` guards, `checkpoint-as-of` bitemporal scrubbing).
  - `ec.dist/train-mpk-federated!`: Hardware-MPK-sealed (`pkeys [1 2 3]`) non-IID federated GPU learning over live TCP 2PC + HLC causal DAG.
  - `ec.rpc/*` & `ec.gpu.sidecar/start-uring-binary-sidecar!`: Native `io_uring` `TCP_NODELAY` keep-alive binary-framed RPC (`ec.rpc/{serve-bin!,connect-bin,call-bin!,close-bin!,stop-bin!}`) + `ec.simd` counted `loop/recur` AVX2 unrolling & L1-tiled `simd/run-sum!`.

---

- **Zero-JS Isomorphic Browser WASM Live, Durable Bitemporal Data & Live-Var Dual-Silicon (`ui.render.*`, `ec.image`, `ec.dbsp`, `ec.lens`, `ec.spirv.nn`):**
  - `packages/ui/assets/enchant-browser.wasm` (253 KB gzipped, 0 Cargo crates, rebuild via `scripts/build-enchant-browser-wasm.sh`): runs the real `ec_vm` + `ec.image` + `ec.dbsp` + `ec.lens` + `ui.render.{diff,dom,browser}` directly in browsers via only 6 raw host syscalls (`packages/ui/src/render/wasm_abi.js`) — **zero `client.js`, zero JSON on the WS wire!**
  - `ui.render`: canonical Zero-JS Live server with **single-source auto-serialization** (pass live `:view`, `:routes`, `:lenses`, `:dbsp-plan`, `:on-event`, `:client-vars`, `:client-files` — zero `:client-src` duplication!), multi-route SPA `ui.render.routing`, strict `:tenant` isolation, closed `:intents` + exact client optimistic rollback & offline-reload rebase, general `[e a v]` entity DBSP (`:dbsp-entity-prefix`), incremental O(|Δ|) WASM WAL, built-in `GET /__ec/oracle`, and 0-RTT binary ETF WebSockets over stackless `epoll` fibers (`:os-threads-per-socket 0`).
  - Full ecosystem Live cutover: `ec.live-dom`, `ec.gpu-live-dom` (`ui.render.web.gpu.dom`), and `workbench.dashboard.training` run directly on `ui.render`; classic `live.app/serve` & UI shells run on `ui.internal.compat` (zero `client.js`, keyed `ui.render.engine.diff` binary ETF patches); runtime/extensions/Android/CLI peers connect via `ui.internal.client`.
  - Live-var `ec.anf/inspect` & `ec.fn/source`: pass live pure Enchant `defn` functions directly to `ec.simd/compile-defn->avx2`, `ec.spirv/compile-defn->spirv`, and `(ec.gpu.place/create-placed! my-fn opts)` — zero duplicated source strings!
  - `ec.spirv.nn/train-mlp-gpu!`: generalized arbitrary-width `[D_in H 1]` ReLU MLP pure-Enchant SPIR-V 1.3 compiler in 1 `VkCommandBuffer`, paired with `workbench.dashboard.training/mount-wasm-board!` and `ec.living-workspace/run-with-ui-restarts!` (streaming live MPK AI Agent Restart Cards straight into browser WASM!).
  - End-to-end Showcases: `tests/ec/showcases/showcase_01_zero_js_ledger.ec` through `showcase_04_living_control_plane.ec`.

## 5. Native Stateful Realm MCP Server (`ec mcp` stdio & `ec daemon` HTTP + MCP JSON-RPC 2.0)

`ec mcp` runs the pure-Enchant stateful project-realm MCP server (`packages/dev/src/mcp/server.ec`) over stdio — automatically attaching to `.enchant/realm.sock` or booting the project's `env.ec` realm — and injects the REPL-first protocol directly in `initialize.instructions`:
- **Live Project Realm REPL & CL/Smalltalk Debugger:**
  - `enchant_repl_eval` — stateful eval in project realm (returns value/out/ns OR suspended debug frame + smart restarts)
  - `enchant_repl_debug` — `eval-in-frame`, `inspect`, `redefine`, `capture-example`, `restart` (`implement-and-retry`, `extend-protocol-and-retry`, `redefine-and-retry-frame`, `use-symbol`, `require-ns`, `stub-and-retry`, `use-value`, `abort`)
  - `enchant_repl_inspect` — bounded moldable Smalltalk inspector (`path`, `view`: `summary`|`keys`|`indexed`|`atom`|`actor`|`source`|`proof`|`protocol-methods`|`raw`)
  - `enchant_repl_discover` — Smalltalk discoverability (`browse`, `spotter`, `doc`, `source`, `dir`, `apropos`, `find-doc`, `senders`, `impact`, `implementors`, `what-can`, `find-fn`, `proof`, `trace`, `untrace`, `trace-log`, `dirty`, `macroexpand`)
  - `enchant_repl_reload` — load/reload files & namespaces into the live realm
  - `enchant_repl_commit_def` — promote live REPL def into `.ec`/`.ec.org` via `ec.edit` + atomic rollback + proof check
  - `enchant_repl_fork` — speculative isolated child realm (`ec.realm/run-isolated {:reap? true}`)
  - `enchant_repl_status` — active namespace, loaded paths, suspended debug sessions, dirty unsaved REPL vars
- **Static Code Intelligence, Formal Proofs & Structural Edits:**
  - `enchant_ask` — ANF-TriHybrid semantic + BM25 + structural search
  - `enchant_impact` — exact reverse call-graph impact
  - `enchant_verify` — static & deep verification (`ec.anf/inspect`)
  - `enchant_edit` — AST-aware structural edit (`replace-defn` | `add-example`) with syntax & verify gate

Verify anytime with `$EC mcp --self-test`, `$EC mcp --workbench --self-test`, and `$EC daemon --self-test`.

### Polyglot Living Workbench (`ec mcp --workbench`, Zero `env.ec` Required)
For non-Enchant or multi-language repositories (Python, `.pyj`/`.recipe`/`.pyx`, TypeScript/JS, Rust, Go, C/C++, SQL, JSON, Enchant, Org) see `docs/guides/ec-workbench.ec.org`:
- **Shared warm daemon:** `$EC mcp --workbench --daemon [--socket PATH]` keeps one warm ECR2 Datom DB + Tree-sitter/LSP pool on `.enchant/workbench.sock` so concurrent clients auto-attach (~235 ms) with zero WAL lock contention (`--stop-daemon` checkpoints and stops cleanly; `--no-daemon` runs in-process).
- **Multi-root cross-repo joins:** pass `--roots upstream=DIR --roots target=DIR` (or `"roots"` on `inspect`) to index multiple repos into one Datom DB for single Datalog parity queries and cross-root `slices`.
- **Token-lean `inspect`:** use `depth: "classes"|"top"|"all"`, `signatures_only: true`, `filter`, batch `nodes: [...]`, and cross-file `slices: [{file, node, root?}]`. `scope: "repo"` parses in parallel, auto-checkpoints WAL, and omits unchanged cached files unless `verbose: true`.
- **Reverse-indexed graph & targeted `change`:** O(matching files) `query: "callers"|"importers"`, O(files) `recall(kind="stats")`, hybrid index-backed `search`, true multi-hunk unified diffs, and `change(verify="affected")` to run only impacted tests inside a zero-pollution WAL transaction with auto-rollback.

---

## Practical App Authoring Hygiene

1. **Separate pure logic from host I/O:** Pure functions unlock proof-gutter inlayHints, interprocedural `ec verify --deep`, Option C specialization, and `ec drift --git HEAD` checks.
2. **Gate commits with `ec verify --deep --strict`:** Catches unguarded divisions (`DIV_BY_ZERO`), dynamic atom interning (`DYNAMIC_ATOM_INTERN`), unbounded `swap!` growth (`MONOTONE_STATE_GROWTH`), and nested `swap!` lock re-entry (`LOCK_REENTRY_RISK`).
3. **Prefer stackless fibers (`ec.actor/start-server` / `ec.proc/spawn-actor`) for message-driven concurrency** and tagged vectors/tuples in `receive` for O(1) mailbox dispatch.
4. **Repo hygiene:** Never commit `.enchant-cache/`; pipe `ec` output freely (`SIGPIPE` is reset to `SIG_DFL`); prefer `.ec` / `.ec.org` with `#+begin_src enchant`.

## Review structural edits

Use `ec review commands FILE CELL` to inspect an addressed notebook cell. A model can choose from this menu with `gen.harness.review/propose!`. Keep decisions and writes in `dev.review`. Inspect `ec review show ID --json` and preview the answer at its exact token. Only record approval when authorized. A separate `ec review run ID` applies the approved edit.
Use `ec review --help` for all choices and `docs/review.ec.org` for the end-to-end example.
