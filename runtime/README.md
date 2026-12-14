# `enchant-native` — Enchant Native Architecture Vertical Slice

Worktree: `.claude/worktrees/native-core-vslice` (`proto/native-core-vslice`)  
Journal: [07-enchant-native-architecture.bl.org](../research/checked-tiles/journal/07-enchant-native-architecture.bl.org)

First-party native runtime and compiler core for **Enchant** (supporting `.ec`,
`.ec.org`, and legacy `.bl`, `.bl.org`, `.bl.md` source files):
- 8-byte NaN-boxed `Value` + ShapeMaps + 32-way CHAMP persistent maps + Perceus FBIP (`rc == 1` in-place reuse)
- Zero-copy UTF-8 reader + line-preserving literate `.ec.org`/`.bl.org` extractor
- 24-byte Struct-of-Arrays `bl-ANF` arena + lazy canonical `ShapeMap` reflection view
- Proof-directed fact pass + checked `:strict-map-fold` fusion + direct Core Erlang emitter
- Tier-0 register bytecode VM + Tier-1 x86_64 native JIT (`mmap` RW→RX) with persistent 4-core fork/join pool
- Pre-linked `.ecimg` demand-paged `mmap(MAP_PRIVATE)` snapshot + 56-byte stackless actors with generation-pinned live reload

## Build & Replay

```sh
# Using the host Nix Rust toolchain (see flake.lock):
cargo build --release

# 1. Run plain .ec and literate .ec.org Enchant programs directly
./target/release/enchant-native run examples/hello.ec
./target/release/enchant-native run examples/literate_demo.ec.org

# 2. Build 16 MB .ecimg snapshot & run cold `(println 1)`
./target/release/enchant-native build-image boot.ecimg
./target/release/enchant-native run --image boot.ecimg '(println 1)'

# 3. Matched packages/compiler/src/reader.ec (86.3 KB, 104 defs) benchmark
./target/release/enchant-native bench-reader ../packages/compiler/src/reader.ec

# 4. Full Enchant corpus (priv/{boot,host,std,lib}) front-to-Core
./target/release/enchant-native bench-corpus ../priv

# 5. Unmodified research/checked-tiles/speed/kernels.bl (Tier-0 + Tier-1 x86_64 JIT vs Bend)
./target/release/enchant-native bench-kernels ../research/checked-tiles/speed/kernels.bl ../packages/compiler/src/compiler.ec

# 6. Perceus FBIP, lazy ANF map view, and 100k stackless actors + live reload
./target/release/enchant-native bench-memory ../packages/compiler/src/reader.ec
```

## Retirement Condition

Keep `.claude/worktrees/native-core-vslice` while reviewing and iterating into
Phase 1.5 (Tier-0 real macro execution + Core Erlang ETF parity). Merge or
archive `proto/native-core-vslice` once promoted to `main`.
