# Enchant Native Core — Vertical Slice (`bl-native`)

Worktree: `.claude/worktrees/native-core-vslice` (`proto/native-core-vslice`)  
Purpose: End-to-end empirical validation of the proposed native Enchant architecture
(64-bit NaN-boxed `Value` + CHAMP + Perceus FBIP, zero-copy UTF-8 Reader, flat SoA
`bl-ANF` arena + lazy canonical map view, Core Erlang lowering, proof-directed
fact pass + checked fusion, Tier-0 register VM, Tier-1 x86_64 native JIT with
work-stealing fork/join, demand-paged `.blimg` `mmap` image, and 56-byte stackless
actors with generation-pinned live reload).

## Build & Replay

```sh
# Using the host Nix Rust toolchain (see flake.lock):
cargo build --release

# 1. Build 16 MB .blimg snapshot & run cold `(println 1)`
./target/release/bl-native build-image boot.blimg
./target/release/bl-native run --image boot.blimg '(println 1)'

# 2. Matched priv/boot/reader.bl (86.3 KB, 104 defs) benchmark
./target/release/bl-native bench-reader ../../priv/boot/reader.bl

# 3. Full 721-file Enchant corpus (priv/{boot,host,std,lib}) front-to-Core
./target/release/bl-native bench-corpus ../../priv

# 4. Unmodified research/checked-tiles/speed/kernels.bl (Tier-0 + Tier-1 x86_64 JIT vs Bend)
./target/release/bl-native bench-kernels ../../research/checked-tiles/speed/kernels.bl ../../priv/boot/compiler.bl

# 5. Perceus FBIP, lazy ANF map view, and 100k stackless actors + live reload
./target/release/bl-native bench-memory ../../priv/boot/reader.bl
```

## Retirement Condition

Keep this worktree while reviewing/iterating on the native-core architecture. Once
promoted to a production crate or superseded by Phase 1 integration, merge or archive
`proto/native-core-vslice` and remove `.claude/worktrees/native-core-vslice`.
