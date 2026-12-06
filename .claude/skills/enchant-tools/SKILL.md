---
name: enchant-tools
description: Use Enchant's native-fast compiler and ANF-TriHybrid code-intelligence tools (check, lint, ask, search, similar, clones, index, radar, drift, boot-core) when reading, navigating, refactoring, reviewing, or authoring Enchant / Beam-Lisp (.ec, .ec.org, .bl, .bl.org) codebases. Replaces slow/heavy cold BEAM CLI invocations with millisecond, low-RSS static analysis, call-graph impact queries, structural+semantic similarity, overlap radar, and semantic contract-drift checks.
---

# Enchant Native Coding Tools & ANF-TriHybrid Workflows

Use `enchant-native` whenever you work in an Enchant / Beam-Lisp repository (`.ec`, `.ec.org`, `.bl`, `.bl.org`). It compiles source directly into a flat 24-byte `bl-ANF` arena + proof-directed `FactTable` + `ANF-TriHybrid` code similarity index in milliseconds at ~4–22 MB RSS (eliminating the ~400 MB / multi-second cold BEAM CLI tax).

## Locating the binary

```sh
# In an Enchant repo checkout or native worktree:
EC=./enchant-native/target/release/enchant-native
# Or on PATH once installed on the workstation:
command -v enchant-native
```

If `enchant-native` is not yet built in a checkout, build it once (zero external crates, ~20s release build):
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
- Once `.enchant-cache/code.ecidx` exists, `search`, `similar`, `clones`, `ask`, and `radar` automatically load and incrementally refresh it even with **zero path arguments** (or pass `--index <path.ecidx>` explicitly).

---

## Core High-Leverage Coding Workflows

### 1. Before editing a function signature or invariant → `ask impact`
Never rely on raw `grep` for a function name (which conflates namespaces and misses transitive callers). Trace the exact reverse-dependency closure first:
```sh
$EC ask impact datom.tx/validate priv/lib/datom
$EC ask callers datom.tx/validate priv/lib/datom
$EC ask reachable datom/transact! priv/lib/datom
```
- Runs in **~4 ms** query time after index load.
- Use `ask symbols <file>` (3.6 ms on `priv/boot/core.bl`) to inspect every definition, arity, purity flag, and ANF node count before reading a huge file line-by-line.
- Use `ask dead-code <paths...>` to find unreferenced private helpers before refactoring.

### 2. Before writing a new utility helper → `search` & `similar`
Query by intent or by an existing neighboring function so you don't silently re-implement something that already exists under a different name:
```sh
$EC search -k 5 "validate transaction schema"
$EC similar datom.tx/validate priv/lib/datom
```
- `ANF-TriHybrid` fuses **3 orthogonal signals**:
  1. **Dense semantic (`CodeEmbed` / Model2Vec `potion-code-16M-v2`):** zero-copy `mmap` loader activates automatically when `model.safetensors` + `tokenizer.json` exist in `$BEAM_LISP_MODEL_DIR`, `priv/embed/potion-code-16M-v2`, or `~/.cache/beam_lisp/models/potion-code-16M-v2` (otherwise uses a deterministic 256-d subword + char-trigram fallback).
  2. **Lexical BM25+:** split `kebab-case` / `camelCase` / `snake_case` / `ns/name` tokens + weighted docstrings.
  3. **64-d `bl-ANF` Weisfeiler-Lehman structural sketch:** alpha-renamed 1-hop/2-hop opcode neighborhoods + loop depth + arity — **invariant to local variable renaming**.

### 3. Immediately after writing or editing a file → `radar` (Live Overlap Radar)
Run `radar` on your newly written/edited file against the cached `.ecidx` corpus to catch accidental duplicates and algorithmic siblings before committing:
```sh
$EC radar --threshold 0.72 path/to/edited_file.ec
# Machine-readable JSON for hooks/LSP/agents:
$EC radar --threshold 0.72 --json path/to/edited_file.ec
```
- Flags `[REUSE]` (`>= 0.85`), `[UNIFY]` (`0.77..0.85`), and `[CHECK]` (`threshold..0.77`) with exact `(anf, sem, lex)` breakdown and target `file:line`.
- Surfaces structural twins even when function names differ completely (e.g. `vm.http/ticker-line` ↔ `vm.inspect/render-ticker` at `anf=0.96`).

### 4. Before committing or reviewing a PR → `drift` (Semantic Contract-Drift Oracle)
Run `drift` against git `HEAD` (or any revision / baseline file) to catch semantic regressions that plain text diffs hide:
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

### 5. Hunting optimization, caching, or SIMD/GPU offload targets → `search --pure`
Because `facts.rs` runs on the same flat ANF arena, every indexed function carries a compiler-verified `pure` fact:
```sh
$EC search --pure -k 10 "checksum fold matrix"
```
Returns only functions proven side-effect-free (safe for memoization, parallel fork/join, or AVX2/GPU offload).

### 6. Continuous save-time guardrails → `check`, `lint`, `clones`, `boot-core`
- **Fast syntax + ANF check (~9 MB HWM for 722 files):**
  ```sh
  $EC check path/to/dir_or_file.ec
  ```
- **Static N+1 Datalog read lint (65 ms / 6.2 MB HWM for 295 files):**
  ```sh
  $EC lint priv/lib/datom priv/std
  ```
- **Cross-namespace clone sweep (1.5 ms scan on 5,532 fns):**
  ```sh
  $EC clones priv/boot priv/std
  ```
- **Live `core.bl` semantic parity gate (206/206 forms in 1.3 ms, 4.75 MB HWM):**
  ```sh
  $EC boot-core priv/boot/core.bl
  ```

---

## Agent Hygiene Rules

1. **Prefer `enchant-native` over cold BEAM `bl check` / `bl search` / `bl lint` for static analysis and discovery.** Reserve cold BEAM VMs for runtime OTP/Elixir integration tests, and batch them through `work run -- ...` on shared workstations.
2. **Pipe freely:** `enchant-native` resets `SIGPIPE` to `SIG_DFL`, so piping into `head`, `grep`, or `jq` exits cleanly without broken-pipe panics.
3. **Never commit `.enchant-cache/`** — keep `.enchant-cache/` in `.gitignore`.
4. **Combine `radar` + `drift` + `check` + `lint` as your pre-commit gate** on every `.ec` / `.ec.org` / `.bl` / `.bl.org` change:
   ```sh
   $EC check "$FILE" && $EC lint "$FILE" && $EC radar "$FILE" && $EC drift --git HEAD "$FILE"
   ```
5. **Naming convention for new Enchant code:** Use `.ec` for source files, `.ec.org` (with `#+begin_src enchant`) for literate notebooks/journals, while preserving full compatibility with legacy `.bl` / `.bl.org`.
