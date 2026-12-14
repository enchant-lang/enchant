#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cargo build --release --target wasm32-unknown-unknown \
  --manifest-path "$ROOT/packages/compiler/wasm-browser/Cargo.toml"
mkdir -p "$ROOT/packages/ui/assets"
cp "$ROOT/packages/compiler/wasm-browser/target/wasm32-unknown-unknown/release/enchant_browser.wasm" \
   "$ROOT/packages/ui/assets/enchant-browser.wasm"
ls -lh "$ROOT/packages/ui/assets/enchant-browser.wasm"
