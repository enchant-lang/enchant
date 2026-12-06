---
name: enchant-tools
description: Use Enchant's native-fast compiler, ANF-TriHybrid code-intelligence tools (ask, check, lint, similar, clones, index, radar, drift, boot-core, track3a, track3b) when reading, navigating, refactoring, reviewing, or authoring Enchant / Beam-Lisp (.ec, .ec.org, .bl, .bl.org) codebases. Replaces slow/heavy cold BEAM CLI invocations with millisecond, low-RSS static analysis, unified natural-language + call-graph `ask` queries, structural+semantic similarity, overlap radar, semantic contract-drift checks, and Option C Copy-and-Patch native execution.
---

# Enchant Native Coding Tools & ANF-TriHybrid Workflows

Use `enchant-native` whenever you work in an Enchant / Beam-Lisp repository (`.ec`, `.ec.org`, `.bl`, `.bl.org`). It compiles source directly into a flat 24-byte `bl-ANF` arena + proof-directed `FactTable` + `ANF-TriHybrid` code similarity index in milliseconds at ~4–22 MB RSS (eliminating the ~400 MB / multi-second cold BEAM CLI tax), and links directly to `native/datom_datalog` and `native/datom_vector` as zero-NIF Rust `rlib`s.

## Locating the binary

```sh
# In an Enchant repo checkout or native worktree:
EC=./bin/ec  # wraps ./enchant-native/target/release/enchant-native (sub-2ms eval + full toolbelt)
# Or on PATH once installed on the workstation:
command -v enchant-native
```

If `enchant-native` is not yet built in a checkout, build it once (0 external crates, ~19s release build):
```sh
cargo build --release --manifest-path enchant-native/Cargo.toml
```

---

## Step 0 — Build the persistent incremental `.ecidx` index once per repo

```sh
$EC index priv/boot priv/host priv/std priv/lib
```

- Stores a content-addressed binary cache at `.enchant-cache/code.ecidx` (per-file `mtime`, `len`, `sha256`, `bl-ANF` WL structural sketches, semantic vectors, and callee graphs).
- **Warm incremental reload** across 721 files / 16,315 functions takes **~98 ms** (`reindex=0.7 ms` when unchanged) instead of 3+ seconds cold.
- Once `.enchant-cache/code.ecidx` exists, `ask`, `similar`, `clones`, and `radar` automatically load it even with **zero path arguments** (zero `stat()` calls on cold filesystems when paths are omitted; pass paths or re-run `index` to refresh changed files, or `--index <path.ecidx>` explicitly).

---

## Core High-Leverage Coding Workflows

### 1. Unified `ask` — Natural-Language Search AND Call-Graph Queries in ONE Command
`ask` handles BOTH natural-language questions (`ANF-TriHybrid`: semantic + BM25+ + `bl-ANF` structural sketch) AND exact compiler call-graph verbs:

```sh
# Natural-language discovery (auto-uses .enchant-cache/code.ecidx when present!):
$EC ask -k 5 "where do we check that a transaction schema is valid"
$EC ask --pure -k 10 "checksum fold matrix"

# Exact ANF call-graph & symbol queries:
$EC ask impact datom.tx/validate priv/lib/datom
$EC ask callers datom.tx/validate priv/lib/datom
$EC ask reachable datom/transact! priv/lib/datom
$EC ask symbols priv/boot/core.bl
$EC ask dead-code priv/boot/core.bl
```

- **Always run `ask impact <ns/fn>` before changing a signature or invariant** (~4 ms query time) instead of raw `grep` (which conflates namespaces and misses transitive callers).
- **Use `ask --pure "..."`** to find compiler-proven side-effect-free functions eligible for memoization, fork/join parallelism, Copy-and-Patch unboxed/AVX2 compilation, or GPU PTX offload.
- **Model2Vec / CodeEmbed zero-copy `mmap`:** Dropping `potion-code-16M-v2` (`model.safetensors` + `tokenizer.json`) into `$BEAM_LISP_MODEL_DIR`, `priv/embed/potion-code-16M-v2`, or `~/.cache/beam_lisp/models/potion-code-16M-v2` automatically upgrades `ask`/`similar`/`radar` from the offline 256-d subword fallback to demand-paged `safetensors` embeddings.

### 2. Before writing a new utility helper → `ask` & `similar`
Query by intent or by a neighboring function so you never silently re-implement an existing helper under a different name:
```sh
$EC ask -k 5 "exponential backoff jitter"
$EC similar datom.tx/validate priv/lib/datom
```
Because `ANF-TriHybrid` includes a **64-d alpha-renamed `bl-ANF` Weisfeiler-Lehman structural sketch**, it surfaces algorithmic twins even when variable and function names differ completely.

### 3. Immediately after writing or editing a file → `radar` (Live Overlap Radar)
Scan your newly edited file against the `.ecidx` corpus to catch accidental duplicates and algorithmic siblings before committing:
```sh
$EC radar --threshold 0.72 path/to/edited_file.ec
$EC radar --threshold 0.72 --json path/to/edited_file.ec
```
- Flags `[REUSE]` (`>= 0.85`), `[UNIFY]` (`0.77..0.85`), and `[CHECK]` (`threshold..0.77`) with exact `(anf, sem, lex)` scores and target `file:line`.

### 4. Before committing or reviewing a PR → `drift` (Semantic Contract-Drift Oracle)
Compare against git `HEAD` (or any revision / baseline file) to catch semantic regressions that plain text diffs hide:
```sh
$EC drift --git HEAD path/to/file.ec
$EC drift old_file.ec new_file.ec
$EC drift --json --git HEAD path/to/file.ec
```
Catches in **< 1 ms** at **~3.6 MB RSS**:
- `[HIGH] PURITY_REGRESSION` — a previously `pure=true` function gained effects/impure calls.
- `[HIGH] N_PLUS_ONE_INTRODUCED` — a new `datalog/n+1-read` call inside a loop/map/reduce.
- `[BREAKING] API_REMOVED` / `ARITY_CHANGED` — public function removed or arity changed.
- `[WARN] LOOP_DEPTH_INCREASED` — algorithmic nesting depth increased.
- `[INFO] STRUCTURAL_REWRITE` — ANF structural cosine dropped below `0.72`.
- `[GOOD] PURITY_IMPROVED` — function became compiler-proven `pure=true`.

### 5. Continuous save-time guardrails & native runtime gates
- **Fast syntax + ANF check (~9.4 MB HWM for 722 files):** `$EC check <paths...>`
- **Static N+1 Datalog read lint (65 ms / 6.2 MB HWM for 295 files):** `$EC lint priv/lib/datom priv/std`
- **Cross-namespace clone sweep (1.5 ms scan on 5,532 fns):** `$EC clones priv/boot priv/std`
- **Boot real `priv/boot/core.bl` + 20 parity gates (206/206 forms, 1.37 ms, 5.4 MB HWM — incl. `defprotocol`/`defrecord`, transducers, cross-file `require`, x86_64 dynamic C&P stencils & `aarch64` C&P backend):** `$EC boot-core priv/boot/core.bl`
- **Persistent `epoll` HTTP + MCP JSON-RPC 2.0 Code-Intelligence Daemon (`http://127.0.0.1:7420`):**
  ```sh
  $EC daemon --port 7420 --index .enchant-cache/code.ecidx
  # Endpoints: GET /health, GET /ask?q=...&k=8&pure=1, GET /impact?fn=..., POST /mcp (JSON-RPC 2.0)
  $EC daemon --self-test   # verifies mmap safetensors + live HTTP + MCP in <5s
  ```
- **Track 3A verification (direct `datom_datalog` + `datom_vector` `rlib` + live `epoll` stackless actor HTTP/1.1):** `$EC track3a`
- **Instant native CLI eval (boots 206/206 real `core.bl` forms in ~1.5 ms, ~4.8 MB HWM):** `$EC eval '(-> 10 (+ 5) (* 2))'`
- **Track 3B verification (Option C Copy-and-Patch JIT — 6/6 sweep over `gcc -O3` in 45 us & 1,556 B):** `$EC track3b`
- **Track 4 verification (`.ecimg` + 64 living `epoll` web realms w/ live `v1->v2` hot-reload + self-hosted fixpoint):** `$EC track4`
- **Track 6 verification (5-tier adaptive proof-directed dispatcher + 4.36 MB pre-GPU RSS isolation + lazy GTX 1660 Ti PTX):** `$EC track6 [--no-gpu]`

---

## Agent Hygiene Rules

1. **Prefer `enchant-native` over cold BEAM `bl check` / `bl search` / `bl lint` for static analysis and discovery.** Reserve cold BEAM VMs for runtime OTP/Elixir integration tests, and batch them through `work run -- ...` on shared workstations.
2. **Pipe freely:** `enchant-native` resets `SIGPIPE` to `SIG_DFL`, so piping into `head`, `grep`, or `jq` exits cleanly without broken-pipe panics.
3. **Never commit `.enchant-cache/`** — keep `.enchant-cache/` in `.gitignore`.
4. **Use the 4-command pre-commit gate** on every `.ec` / `.ec.org` / `.bl` / `.bl.org` change:
   ```sh
   $EC check "$FILE" && $EC lint "$FILE" && $EC radar "$FILE" && $EC drift --git HEAD "$FILE"
   ```
5. **Naming convention for new Enchant code:** Use `.ec` for source files, `.ec.org` (or `.bl.org` when requested) with `#+begin_src enchant` for literate notebooks/journals, preserving full compatibility with `.bl` / `.bl.org`.
