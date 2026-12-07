---
name: enchant-tools
description: Practical tools and workflows for deep code understanding, live Lisp-Machine experimentation, proof-carrying LSP/MCP navigation, structural & transactional editing, multi-tenant realm isolation, reactive DBSP views, and automatic formal guarantees when building Enchant / Beam-Lisp applications (.ec, .ec.org, .bl, .bl.org). Covers `ec lsp`, `ec mcp`, `ec ask`, `ec similar`, `ec probe`, `ec eval`, `ec watch`, `ec test`, `ec verify --deep`, `ec gate`, `ec radar`, `ec drift`, `ec daemon` (HTTP + MCP), `ec.workbench` (resumable conditions, atomic multi-file transactions, `defexample`), `ec.dbsp/*`, `ec.realm/run-isolated`, `ec.mem/freeze-immortal`, `ec.sim`, `ec.verify`, `ec.choreography`, `ec.image`, and `ec.trace`.
---

# Enchant Practical Development Toolbelt — Deep Understanding, Live Experimentation & Automatic Guarantees

Use `ec` (`./bin/ec` or `enchant-native` on `PATH`) throughout every stage of building Enchant / Beam-Lisp applications (`.ec`, `.ec.org`, `.bl`, `.bl.org`). It unites **proof-carrying LSP navigation**, **structural code understanding**, **live millisecond experimentation**, **resumable debugging & transactional multi-file edits**, **deterministic concurrency simulation**, and **automatic formal guarantees with concrete counterexample witnesses** in one cohesive workflow (~4–20 MB RSS).

## Setup

```sh
EC=./bin/ec  # wraps ./enchant-native/target/release/enchant-native
# Build the persistent incremental index once per repo (~98 ms warm reload for 16,000+ fns):
$EC index priv/boot priv/host priv/std priv/lib
```

---

## 1. Deep Code Understanding (Proof-Carrying Navigation, Meaning & Causality)

### Native Proof-Carrying Language Server (`ec lsp`)
Connect any LSP-capable editor (Neovim, VS Code, Emacs, Helix, Zed) directly to `$EC lsp` (standard stdio JSON-RPC 2.0):
- **Live diagnostics (`< 2 ms` per keystroke):** Syntax errors + static safety warnings (`DYNAMIC_ATOM_INTERN`, `MONOTONE_STATE_GROWTH`).
- **Proof-carrying hover:** Hovering any `defn` displays live proven facts directly from the analyzer — purity (`pure=true/false`), Tier-1 unbox eligibility, return tag, Perceus borrow-parameter ratio, and applied algebraic simplifications.
- **Navigation & Lenses:** `documentSymbol` outline, `definition` jump, `references` search, and runnable `▶ Run example` / `⚡ Probe` CodeLenses over every `defexample` and `defn`.
- Verify LSP health anytime with `$EC lsp --self-test`.

### Semantic, Structural & Call-Graph Queries (`ec ask`, `ec similar`, `ec clones`)
Never grep blindly through namespaces when you have exact compiler-backed discovery:
```sh
# Natural-language + structural discovery:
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

### Live Causal Flight Recorder (`ec.trace/*`)
Inspect exact actor spawn, exit, kill, and timer-fire sequences captured in the lock-free 1 MB ring buffer without scattering print statements:
```clojure
(ec.trace/reset!)
;; ... run concurrent actors or timers ...
(ec.trace/snapshot 32)  ;; => [{:ts-ns ... :subject pid :kind :spawn :detail ...} ...]
```

---

## 2. Live Lisp-Machine Experimentation & Resumable Workbench

### Probe Any File or Function in Milliseconds (`ec probe` & `ec eval`)
```sh
$EC probe path/to/file.ec                               # timing, purity & FBIP reuse hits
$EC probe path/to/file.ec --expr '(my.ns/calculate 42)' # load & evaluate live expression
$EC probe --json path/to/file.ec --expr '(my.ns/calculate 42)'
$EC eval '(-> 10 (+ 5) (* 2))'                          # quick expression eval (~1.5 ms)
```

### Example-Driven Modules, Resumable Conditions & Atomic Multi-File Edits (`ec.workbench`)
Require `priv/std/ec/workbench.ec` in any app, script, or `.ec.org` notebook:

1. **Inline Live Examples (`wb/defexample`):**
```clojure
(ns my.app.pricing
  (:require [ec.workbench :as wb]))

(defn total [items rate] (* (reduce + 0 items) rate))
(wb/defexample basic-total (total [10 20 30] 2) 120)
(wb/run-examples!)
```
Keep `$EC watch path/to/pricing.ec --run --git HEAD` running (~4 MB RSS) to check syntax, lint, static guarantees, git drift, and run examples automatically on every save.

2. **Resumable Conditions & Restarts (Recover Without Unwinding the Stack):**
Instead of aborting a batch on the first bad input via `try`/`catch`, offer named restarts at the failure site and let an outer policy or debugger resume in place:
```clojure
(wb/with-condition-handler
  (fn [cond _restarts]
    (when (= (:type cond) :out-of-range) [:invoke :clamp 0 100]))
  (fn []
    (wb/with-restarts {:clamp (fn [lo hi] (max lo (min hi val)))
                       :skip  (fn [] nil)}
      (fn [] (wb/signal-condition {:type :out-of-range :value val})))))
```

3. **Atomic Multi-File Change Transactions (`wb/begin-tx` → `wb/commit-tx!` / `wb/rollback-tx!`):**
Stage multi-file edits in memory, validate every file before touching disk, commit, and roll back to exact pre-commit disk state in one call if any check fails:
```clojure
(let [tx (-> (wb/begin-tx "rename-api")
             (wb/stage-write "a.ec" new-a)
             (wb/stage-write "b.ec" new-b))]
  (when (:ok (wb/verify-tx tx my-validator))
    (let [committed (wb/commit-tx! tx)]
      ;; if downstream tests fail: (wb/rollback-tx! committed)
      committed)))
```

### Modular Test Suites (`ec test`)
Organize domain tests as `*_test.ec` / `*_test.bl` under `test/ec/<domain>/`:
```sh
$EC test test/ec                   # discovers & runs all modular *_test.ec suites
$EC test --json test/ec/runtime    # machine-readable JSON for CI & agents
```

### Deterministic Chaos Testing (`ec.sim`) & Speculative Time-Travel (`ec.image`)
- **`ec.sim`:** Fuzz actor protocols across hundreds of adversarial interleavings, drops, and live `v1 -> v2` reloads (`sim/fuzz-seeds`); failures shrink to a single reproducible integer seed.
- **`ec.image`:** Record bitemporal transaction logs (`img/transact`), time-travel (`img/as-of`), fork speculative branches (`img/branch-from`), and attach bidirectional UI putback lenses (`img/project-editable` / `img/putback`).

---

## 3. Structural Editing, Drift Detection & Smell Checks

- **Transactional definition edits (`dev.change`, `docs/dev/executable-changes.bl.org`):** Prefer `plan → preview → apply → verify` for semantic multi-definition refactors.
- **Prevent duplicate code before committing (`ec radar`):** `$EC radar path/to/edited.ec` flags near-duplicates across the repo (`< 4 ms`).
- **Catch silent semantic regressions (`ec drift`):** `$EC drift --git HEAD path/to/file.ec` reports `[BREAK] PURITY_LOST` / `ARITY_CHANGED` and `[WARN] LOOP_DEPTH_INCREASED` (`< 1 ms`).
- **Lint N+1 queries & smells (`ec lint` + `defsmell` / `deodorant`):** `$EC lint <paths...>` catches N+1 Datalog reads inside loops/maps/reduces.

---

## 4. Automatic Formal & Deep Guarantees (`ec verify`, `ec verify --deep`, `ec gate`)

### Fast Static Guarantees (`ec verify`) & Deep Formal Proofs (`ec verify --deep`)
```sh
# Fast (<1 ms) static check: purity, unbox eligibility, Perceus borrow-params, dynamic-atom & monotone-leak smells:
$EC verify path/to/file.ec
$EC verify --strict --json path/to/file.ec

# Deep multi-stage formal verification (~0.3–3 ms, SHA-256 proof-cached & independently kernel-checked!):
#   • IC3/PDR inductive invariants proving bounded loops never overflow i48
#   • AARA worst-case heap-bound byte caps per function/loop
#   • QTT {0, 1, ω} parameter linearity (zero-branch Perceus FBIP eligibility)
#   • Concolic concrete counterexample witnesses (e.g. `input=[iters = 0]` for unguarded `/`)
$EC verify --deep path/to/file.ec
$EC verify --deep --strict --json path/to/file.ec

# ONE-COMMAND pre-commit quality gate (check + lint + verify + radar + drift + live run):
$EC gate --git HEAD --run path/to/file.ec
$EC gate --no-radar --run path/to/file.ec
```

### Expressing Rich Domain Contracts Directly in Code
- **`ec.verify` (`priv/std/ec/verify.ec`):** Server memory-bound theorems (`v/check-server-memory`), custom app security lattices (`v/check-ifc`), `{0, 1, :omega}` linearity + DP $\epsilon$-budgets (`v/check-qtt`), and bidirectional Cambria `v1 <-> v2` upgrade lenses (`v/verify-lens`).
- **`ec.choreography` (`priv/std/ec/choreography.ec`):** Write a multi-actor protocol once and project deadlock-free per-actor state machines (`chor/project-all`).
- **`ec.ml` (`priv/std/ec/ml.ec`):** Static matrix-shape & VRAM checks (`ml/check-matmul-vram`), reverse-mode AD (`ml/linear-backward`), and verifier-gated proposals (`ml/verify-proposal`).

---

## 5. High-Performance App Building Blocks (Reactive Views, Immortal Config, Isolated Realms)

- **Native $O(|\Delta|)$ Incremental Reactive Views (`ec.dbsp/*` + `wb/dbsp-patch`):**
  Push minimal DOM patches over `ec.ws/send!` without full-table recomputation:
  ```clojure
  (let [v     (ec.dbsp/new)
        _     (ec.dbsp/set-group! v customer-id region-id)
        delta (ec.dbsp/delta! v order-id customer-id amount 1) ;; => {:group 1 :delta 250 :total 750}
        frame (wb/dbsp-patch :revenue delta {:source :orders})]
    frame)
  ```
- **Zero-RC Immortal Read-Only Config (`ec.mem/freeze-immortal`):**
  Freeze shared route tables, schemas, or static config once so all worker actors read them with zero atomic refcount contention (and `assoc`/`conj` safely copy-on-write without mutating the immortal copy):
  ```clojure
  (def config (ec.mem/freeze-immortal {:env "prod" :routes [...]}))
  (ec.mem/immortal? config) ;; => true
  (ec.mem/stats)            ;; => {:fbip-reuse-hits ... :immortal-objects ... :live-atoms ...}
  ```
- **Multi-Tenant Isolated Realms with Fail-Closed Capabilities (`ec.realm/run-isolated`):**
  Run untrusted plugins, tenant handlers, or isolated tests with scoped `ec.table/*`, `ec.pubsub/*`, `ec.proc/register`, `ec.dbsp/*`, per-realm `:env` overlay & virtual `:cwd`, and fail-closed `:caps` (`:fs-roots`, `:net`, `:cmd`, `:max-actors`), with one-call Ward reaping (`:reap? true` or `ec.proc/reap-realm`):
  ```clojure
  (ec.realm/run-isolated
    {:cwd   tenant-dir
     :env   {"TENANT_ID" "acme"}
     :caps  {:fs-roots [tenant-dir] :net false :cmd false :max-actors 16}
     :reap? true}
    (fn [] (run-tenant-job)))
  ```

---

## 6. Native MCP Server (`ec mcp` stdio & `ec daemon` HTTP + MCP JSON-RPC 2.0)

Connect any MCP-capable harness (Claude Code, Codex, Gemini/Antigravity) directly via stdio (`ec mcp`) with zero background daemon required, or keep the full codebase index hot over HTTP (`ec daemon`):
```sh
$EC mcp                                                    # stdio JSON-RPC 2.0 MCP server (auto-loads .enchant-cache/code.ecidx if present)
$EC mcp --self-test                                        # verify stdio handshake & all 8 MCP tools
$EC daemon --port 7420 --index .enchant-cache/code.ecidx   # persistent HTTP + POST /mcp daemon
```
Available HTTP endpoints & MCP JSON-RPC 2.0 tools (`POST /mcp`):
- `GET /health` — index size & RSS
- `GET /ask?q=...&k=5&pure=0` · MCP `enchant_ask` — natural-language + structural code search
- `GET /impact?fn=ns/name` · MCP `enchant_impact` — exact reverse call-graph impact
- `GET /radar?file=path&threshold=0.72` · MCP `enchant_radar` — live duplicate scan
- `GET /hover?file=path&line=L&col=C` · MCP `enchant_hover` — live proof-carrying hover (purity, borrow-params, egglog rewrites)
- `GET /verify?file=path[&deep=1]` · MCP `enchant_verify` (optional `"deep": true`) — fast static OR deep IC3/PDR + AARA + concolic witness verification
- `GET /probe?file=path&expr=...` · MCP `enchant_probe` — live eval in `< 10 ms` with timing, purity & FBIP stats
- `GET /trace` · MCP `enchant_trace` — snapshot the lock-free 16B Flight Recorder ring buffer
- MCP `enchant_check` — fast syntax + ANF check

Verify daemon health anytime with `$EC daemon --self-test`.

---

## Practical App Authoring Hygiene

1. **Separate pure logic from host I/O:** Pure functions get automatic `ec probe` benchmarking, proof-carrying LSP hover, `ec verify --deep` invariants, and `ec drift --git HEAD` regression checks.
2. **Guard divisors and bound long-lived state:** Run `$EC verify --deep --strict` to catch unguarded division-by-zero (`DIV_BY_ZERO` witnesses), unbounded `swap!` state growth (`MONOTONE_STATE_GROWTH`), and dynamic atom interning (`DYNAMIC_ATOM_INTERN`) before code ever ships.
3. **Use tagged vectors/tuples in `receive`:** `(receive [:reply ref val] ... [:EXIT pid reason] ...)` hits the mailbox's O(1) tag index.
4. **Supervise actors cleanly:** Use `ec.proc/spawn-link`, `ec.proc/link`, `ec.proc/trap-exit`, O(1) `ec.proc/demonitor`, preemptive `ec.proc/exit pid :kill`, and `ec.proc/send-after` + `ec.proc/cancel-timer` (shared single-thread timer wheel).
5. **Repo hygiene:** Never commit `.enchant-cache/`; pipe `ec` output freely (`SIGPIPE` is reset to `SIG_DFL`); prefer `.ec` / `.ec.org` (or `.bl.org` when requested) with `#+begin_src enchant`.
