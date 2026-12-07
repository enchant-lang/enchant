---
name: enchant-tools
description: Practical tools and workflows for deep code understanding, instant live experimentation, structural refactoring, and automatic formal guarantees when building Enchant / Beam-Lisp applications (.ec, .ec.org, .bl, .bl.org). Covers `ec ask`, `ec similar`, `ec probe`, `ec eval`, `ec watch`, `ec test`, `ec verify`, `ec gate`, `ec radar`, `ec drift`, `ec daemon` (HTTP + MCP), transactional `dev.change` edits, `ec.workbench`, `ec.sim` deterministic chaos testing, `ec.verify` domain guarantees, `ec.dbsp`, `ec.choreography`, `ec.image`, and `ec.trace`.
---

# Enchant Practical Development Toolbelt — Deep Understanding, Live Experimentation & Automatic Guarantees

Use `ec` (`./bin/ec` or `enchant-native` on `PATH`) throughout every stage of building Enchant / Beam-Lisp applications (`.ec`, `.ec.org`, `.bl`, `.bl.org`). It goes far beyond speed: it gives you **structural code understanding**, **live millisecond experimentation**, **transactional refactoring**, **deterministic concurrency simulation**, and **automatic static & domain guarantees** in one unified workflow at ~4–17 MB RSS.

## Setup

```sh
EC=./bin/ec  # wraps ./enchant-native/target/release/enchant-native
# Build the persistent incremental index once per repo (~98 ms warm reload for 16,000+ fns):
$EC index priv/boot priv/host priv/std priv/lib
```

---

## 1. Deep Code Understanding (Navigate by Meaning, Structure & Causality)

Never grep blindly through namespaces when you have exact compiler-backed discovery and live runtime tracing:

```sh
# Natural-language discovery (ANF-TriHybrid: semantic + BM25+ + structural sketch):
$EC ask -k 5 "where do we validate a transaction schema"
$EC ask --pure -k 10 "checksum fold"

# Exact transitive call-graph impact & callers BEFORE changing any signature/shape (~4 ms):
$EC ask impact datom.tx/validate priv/lib/datom
$EC ask callers datom.tx/validate priv/lib/datom
$EC ask reachable datom/transact! priv/lib/datom
$EC ask symbols path/to/file.ec
$EC ask dead-code path/to/file.ec

# Find algorithmic twins even when variable & function names differ completely:
$EC similar datom.tx/validate priv/lib/datom
$EC clones priv/std priv/lib
```

**Live Causal Flight Recorder (`ec.trace/*`):** Inspect exact actor spawn, exit, kill, and timer-fire sequences captured in the lock-free 1 MB ring buffer without adding print statements:
```clojure
(ec.trace/reset!)
;; ... run concurrent actors or timers ...
(ec.trace/snapshot 32)  ;; => [{:ts-ns ... :subject pid :kind :spawn :detail ...} ...]
```

---

## 2. Instant Live Experimentation (No Heavy REPL Startup)

### Probe Any File or Function in Milliseconds (`ec probe` & `ec eval`)
```sh
# Execute a file and inspect value, elapsed us, def purity, and FBIP reuse hits:
$EC probe path/to/file.ec

# Load a file and evaluate an arbitrary live expression against its functions:
$EC probe path/to/file.ec --expr '(my.ns/calculate 42)'
$EC probe --json path/to/file.ec --expr '(my.ns/calculate 42)'

# Quick expression eval with booted core macros (~1.5 ms):
$EC eval '(-> 10 (+ 5) (* 2))'
```

### Example-Driven Modules (`ec.workbench`) & Save-Loop Watching (`ec watch`)
Embed deterministic live examples right beside your functions using `priv/std/ec/workbench.ec`:
```clojure
(ns my.app.pricing
  (:require [ec.workbench :as wb]))

(defn total [items rate] (* (reduce + 0 items) rate))
(wb/defexample basic-total (total [10 20 30] 2) 120)
(wb/run-examples!)
```
Keep a ~4 MB save watcher running while iterating—every save automatically checks syntax, N+1 reads, static guarantees, git drift, and runs your live examples:
```sh
$EC watch path/to/pricing.ec --run --git HEAD
```

### Modular Test Suites (`ec test`)
Organize domain tests as `*_test.ec` / `*_test.bl` under `test/ec/<domain>/` and run them in isolated runtimes:
```sh
$EC test test/ec                   # discovers & runs all modular *_test.ec suites
$EC test --json test/ec/runtime    # machine-readable JSON for CI & agents
```

### Deterministic Concurrency Experimentation (`ec.sim`) & Speculative Time-Travel (`ec.image`)
- **Test actor & multi-node protocols across hundreds of adversarial interleavings (`ec.sim`):** Simulate jitter, packet drops, and live `v1 -> v2` reloads deterministically (`sim/fuzz-seeds`)—any bug shrinks to a single reproducible integer seed that replays 100% bit-exact.
- **Branch speculative "what-if" states without mutating live data (`ec.image`):** Build bitemporal transaction logs (`img/transact`), time-travel to any past transaction (`img/as-of`), fork isolated experiments (`img/branch-from`), and attach reversible UI putback lenses (`img/project-editable` / `img/putback`).

---

## 3. Structural Editing, Smell Detection & Safe Refactoring

- **Transactional definition edits (`dev.change`, `docs/dev/executable-changes.bl.org`):** Prefer `plan → preview → verify → authorize → apply → receipt → undo` for surgical, comment-preserving edits with SHA-256 receipts and clean inverse proposals.
- **Catch accidental duplication immediately (`ec radar`):**
  ```sh
  $EC radar --threshold 0.72 path/to/edited_file.ec
  ```
  Flags `[REUSE] >= 0.85` and `[UNIFY] 0.77..0.85` with exact target `file:line`.
- **Catch semantic contract regressions before commit (`ec drift`):**
  ```sh
  $EC drift --git HEAD path/to/file.ec
  ```
  Catches `[HIGH] PURITY_REGRESSION`, `[HIGH] N_PLUS_ONE_INTRODUCED`, `[BREAKING] API_REMOVED` / `ARITY_CHANGED`, and `[WARN] LOOP_DEPTH_INCREASED` in `< 1 ms`.
- **Check smells & lint (`ec lint` + `defsmell` / `deodorant`):** `$EC lint <paths...>` statically flags N+1 Datalog reads inside loops/maps/reduces; combine with `ec verify` to catch memory/atom smells automatically.

---

## 4. Automatic Formal & Structural Guarantees (`ec verify`, `ec gate` & Stdlib Contracts)

### Zero-Annotation Static Guarantees (`ec verify` & `ec gate`)
Run automatic formal & structural checks on any file in `< 1 ms`:
```sh
# Report purity, unbox eligibility, Perceus borrow-params, dynamic-atom DoS & monotone-leak smells:
$EC verify path/to/file.ec
$EC verify --strict --json path/to/file.ec

# ONE-COMMAND pre-commit quality gate (check + lint + verify + radar + drift + live run):
$EC gate --git HEAD --run path/to/file.ec
$EC gate --no-radar --run path/to/file.ec    # ultra-fast ~15 ms local gate
```
Automatically catches:
- **`DYNAMIC_ATOM_INTERN`**: `(keyword x)` / `(symbol x)` called on non-literal dynamic input (unbounded atom-table leak risk—keep dynamic external keys as strings or validate against a finite allowlist).
- **`MONOTONE_STATE_GROWTH`**: stateful `swap!` appending via `conj`/`assoc` without a visible eviction, `reset!`, or `count` bound.
- **Purity & Perceus Borrow Summary**: shows which functions are proven `pure=true` and how many parameters are borrow-eligible (zero refcount overhead).

### Expressing Rich Domain Guarantees Directly in Code
- **`ec.verify` (`priv/std/ec/verify.ec`):**
  - `(v/check-server-memory fields)` — derives theorem-backed `:max-heap-bytes` or rejects monotone `:A`-only state fields with a concrete witness.
  - `(v/check-ifc rank-map labels edges)` — checks custom app-defined security lattices (e.g. `{:public 0 :pii 1 :secret 2 :signing-key 3}`) so PII/secrets never flow to public logs or error responses.
  - `(v/check-qtt bindings max-eps-milli)` — verifies `{0, 1, :omega}` linearity and cumulative differential privacy $\epsilon$-budgets.
  - `(v/verify-lens lens states)` — verifies Cambria bidirectional `v1 <-> v2` live-upgrade lenses (forward/backward round-trip + both invariants).
- **`ec.choreography` (`priv/std/ec/choreography.ec`):** Write a multi-actor protocol once and call `(chor/project-all proto roles)` to generate deadlock-free, tag-consistent per-actor state machines by construction.
- **`ec.dbsp` (`priv/std/ec/dbsp.ec`):** Maintain $O(|\Delta|)$ Z-Set incremental views that emit minimal UI patches directly on single-row inserts/retractions.
- **`ec.ml` (`priv/std/ec/ml.ec`):** Statically check matrix shapes & peak VRAM bounds (`ml/check-matmul-vram`), differentiate with continuation-passing reverse-mode AD (`ml/linear-backward`), and gate model proposals behind a verifier (`ml/verify-proposal`).

---

## 5. Persistent Editor & AI Agent Server (`ec daemon` — HTTP + MCP JSON-RPC 2.0)

Keep the full codebase index hot in memory once for sub-5 ms editor/LSP/MCP workflows:
```sh
$EC daemon --port 7420 --index .enchant-cache/code.ecidx
```
Available HTTP endpoints & MCP JSON-RPC 2.0 tools (`POST /mcp`):
- `GET /health` — index size & RSS
- `GET /ask?q=...&k=5&pure=0` · MCP `enchant_ask` — natural-language + structural code search
- `GET /impact?fn=ns/name` · MCP `enchant_impact` — exact reverse call-graph impact
- `GET /radar?file=path&threshold=0.72` · MCP `enchant_radar` — live duplicate scan
- `GET /verify?file=path` · MCP `enchant_verify` — automatic static guarantees (purity, borrows, dynamic-atom & monotone-leak checks)
- `GET /probe?file=path&expr=...` · MCP `enchant_probe` — evaluate file or expression in `< 10 ms` with timing, purity & FBIP stats
- MCP `enchant_check` — fast syntax + ANF check

Verify daemon health anytime with `$EC daemon --self-test`.

---

## Practical App Authoring Hygiene

1. **Separate pure logic from host I/O:** Keep transforms, queries, policies, and renderers pure so they remain trivially probable via `ec probe`, verifiable via `ec verify`, and regression-checked via `ec drift --git HEAD`.
2. **Use tagged vectors/tuples in `receive`:** `(receive [:reply ref val] ... [:EXIT pid reason] ...)` uses the mailbox's O(1) tag index instead of scanning noise messages.
3. **Supervise actors cleanly:** Use `ec.proc/spawn-link` (`erlang/spawn_link`), `ec.proc/link`, `ec.proc/trap-exit`, O(1) `ec.proc/demonitor`, `ec.proc/exit pid :kill` (preemptive), and `ec.proc/send-after` + `ec.proc/cancel-timer` (shared single-thread timer wheel—0 OS threads per timer).
4. **Keep atoms acyclic & long-lived state bounded:** Prefer `(swap! a (fn [cur] ...))` over closing over `a`, dispose temporary atoms with `ec.atom/dispose!` when needed, and bound all long-lived caches/queues.
5. **Repo hygiene:** Never commit `.enchant-cache/`; pipe `ec` output freely (`SIGPIPE` is reset to `SIG_DFL`); prefer `.ec` / `.ec.org` (or `.bl.org` when requested) with `#+begin_src enchant`.
