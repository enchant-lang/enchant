---
name: enchant-tools
description: Practical, millisecond native tools for building, navigating, probing, testing, and verifying Enchant / Beam-Lisp applications (.ec, .ec.org, .bl, .bl.org). Use `ec ask`, `ec probe`, `ec gate`, `ec watch`, `ec similar`, `ec radar`, `ec drift`, `ec daemon`, and `ec.workbench` examples to get instant live feedback (~5–15 ms, ~4–10 MB RSS) instead of slow cold BEAM CLI runs.
---

# Enchant Practical Development Toolbelt (`ec`)

Use `ec` (`./bin/ec` or `enchant-native` on `PATH`) for your entire Enchant application development loop—discovery, interactive probing, live save-loop testing, duplicate detection, and semantic contract checks—in milliseconds at single-digit megabytes of RAM.

## Locating the binary

```sh
EC=./bin/ec  # wraps ./enchant-native/target/release/enchant-native
# Or on PATH once installed:
command -v enchant-native
```

If not yet built in a fresh checkout:
```sh
cargo build --release --manifest-path enchant-native/Cargo.toml
```

---

## Step 0 — Build the persistent code index once per repo

```sh
$EC index priv/boot priv/host priv/std priv/lib
```

Creates `.enchant-cache/code.ecidx`. Warm reloads across 16,000+ functions take ~98 ms (`0.7 ms` when unchanged), and `ask`, `similar`, `radar`, and `gate` pick it up automatically with zero path arguments.

---

## The Daily Enchant Development Loop (5 Practical Tools)

### 1. Discover & Check Blast Radius Before Editing (`ec ask` & `ec similar`)
Search by intent or check exact transitive callers before changing any function signature or data shape:
```sh
# Natural-language search across the repo:
$EC ask -k 5 "where do we validate a transaction schema"
$EC ask --pure -k 10 "checksum fold"

# Exact call-graph impact & callers (~4 ms, beats grep):
$EC ask impact datom.tx/validate priv/lib/datom
$EC ask callers datom.tx/validate priv/lib/datom
$EC ask dead-code path/to/file.ec

# Find existing algorithmic twins before writing a new helper:
$EC similar datom.tx/validate priv/lib/datom
```

### 2. Probe Any File or Function Instantly (`ec probe`)
Evaluate a file, run its embedded examples, or test an expression against any namespace in ~2–10 ms without starting a heavy REPL:
```sh
# Execute a file and see value, timing (us), def purity, and FBIP reuse stats:
$EC probe path/to/file.ec

# Load a file and evaluate a live expression against its functions:
$EC probe path/to/file.ec --expr '(my.ns/calculate 42)'

# Machine-readable JSON output (ideal for scripts & agents):
$EC probe --json path/to/file.ec --expr '(my.ns/calculate 42)'

# Quick one-liner eval with booted core macros:
$EC eval '(-> 10 (+ 5) (* 2))'
```

### 3. Write Live Examples Right Inside Your Module (`ec.workbench`)
Pair functions with fast, deterministic examples using `priv/std/ec/workbench.ec`:
```clojure
(ns my.app.pricing
  (:require [ec.workbench :as wb]))

(defn total [items rate] (* (reduce + 0 items) rate))

(wb/defexample basic-total (total [10 20 30] 2) 120)
(wb/run-examples!)
```
Then run `$EC probe path/to/pricing.ec` or `$EC gate --run path/to/pricing.ec` for instant verification in milliseconds. Use `(wb/bench-iters "total" #(total [10 20 30] 2) 10000)` for micro-benchmarks and `(wb/assert-eq! :case actual expected)` for crisp failure messages.

### 4. Stay in a Live Save Loop (`ec watch`)
Keep a single ~4 MB watcher running in a side terminal while editing—every save automatically runs syntax/lint/drift checks and your live examples:
```sh
$EC watch path/to/file.ec --run
$EC watch src/ --git HEAD --run
```

### 5. Run the One-Command Pre-Commit Quality Gate (`ec gate`)
Replaces running `check`, `lint`, `radar`, `drift`, and `run` separately—runs all of them in one command and exits non-zero on failure:
```sh
# Full pre-commit gate (syntax + N+1 lint + duplicate radar + git contract drift + live run):
$EC gate --git HEAD --run path/to/edited_file.ec

# Fast local check without corpus radar scan (~10–20 ms):
$EC gate --no-radar --run path/to/edited_file.ec

# JSON output for CI or tool wrappers:
$EC gate --json --git HEAD path/to/edited_file.ec
```

What `ec gate` (and standalone `check`, `lint`, `radar`, `drift`) catches automatically:
- **Syntax, arity & ANF errors** (`check`)
- **N+1 Datalog reads inside loops/maps/reduces** (`lint`)
- **Accidental duplicate helpers** (`radar`: flags `[REUSE] >= 0.85`, `[UNIFY] 0.77..0.85`)
- **Semantic contract regressions vs. `git HEAD`** (`drift`):
  - `[HIGH] PURITY_REGRESSION` — pure function gained side effects
  - `[HIGH] N_PLUS_ONE_INTRODUCED` — new N+1 read inside a loop
  - `[BREAKING] API_REMOVED` / `ARITY_CHANGED`
  - `[WARN] LOOP_DEPTH_INCREASED`

---

## Persistent Local HTTP + MCP Daemon (`ec daemon`)

For editors and AI coding agents that make many queries per minute, keep the code index hot in memory once:
```sh
$EC daemon --port 7420 --index .enchant-cache/code.ecidx
```
Available endpoints & MCP JSON-RPC 2.0 tools (`POST /mcp`):
- `GET /health` — index status & RSS
- `GET /ask?q=...&k=5&pure=0` · MCP `enchant_ask` — sub-5 ms natural-language code search
- `GET /impact?fn=ns/name` · MCP `enchant_impact` — exact reverse call-graph blast radius
- `GET /radar?file=path&threshold=0.72` · MCP `enchant_radar` — live duplicate scan
- `GET /probe?file=path&expr=...` · MCP `enchant_probe` — evaluate file or expression in < 10 ms with timing & purity stats
- MCP `enchant_check` — fast syntax + ANF check

Verify daemon health anytime with `$EC daemon --self-test`.

---

## Practical Authoring Best Practices for Enchant Apps

1. **Keep pure logic separate from I/O:** Isolate data transformations, formatting, validation, and queries from `ec.fs/*`, `ec.http/*`, `ec.net/*`, and `ec.store/*`. Pure functions stay trivial to probe with `ec probe`, automatically qualify for fast native execution, and are protected against accidental regressions by `ec gate --git HEAD`.
2. **Use tagged tuples/vectors in `receive`:** Write `(receive [:reply ref val] ... [:DOWN r :process pid reason] ...)` instead of untagged wildcard matching. Tagged head keywords use the mailbox's O(1) tag index and stay fast even under thousands of queued messages.
3. **Link & supervise concurrent actors properly:** Use `ec.proc/spawn-link` (or `erlang/spawn_link`), `ec.proc/link`, and `ec.proc/trap-exit` for OTP supervision semantics, `ec.proc/exit pid :kill` to preempt runaway loops cleanly, and `ec.proc/demonitor` to clean up temporary monitors in O(1).
4. **Keep long-lived state bounded & keys safe:**
   - Give every long-lived server queue/cache a clear size cap, eviction, or TTL so memory stays flat over weeks of uptime.
   - Keep dynamic external keys (HTTP params, user IDs, JSON keys) as strings rather than converting untrusted input into dynamic atoms/keywords.
   - Dispose temporary atoms cleanly when done (`ec.atom/dispose!`) if creating many short-lived atoms outside a realm boundary, and prefer `(swap! a (fn [cur] ...))` over closing over `a` inside its own value.
5. **Use transactional edits (`dev.change`) for automated refactors:** When applying programmatic definition edits, prefer `dev.change` (`plan → preview → verify → authorize → apply → receipt`) paired with `ec gate --git HEAD --run`.

---

## Hygiene Rules

1. **Prefer `ec` (`enchant-native`) over cold BEAM `bl check` / `bl search` / `bl lint`** for daily navigation, probing, and pre-commit checks. Reserve BEAM VMs for OTP/Elixir-specific integration suites.
2. **Pipe freely:** `ec` resets `SIGPIPE` to `SIG_DFL`, so piping into `head`, `grep`, or `jq` exits cleanly.
3. **Never commit `.enchant-cache/`** — keep it in `.gitignore`.
4. **File conventions:** Use `.ec` for source files and `.ec.org` / `.bl.org` with `#+begin_src enchant` for literate notebooks/journals (full compatibility with `.bl` preserved).
