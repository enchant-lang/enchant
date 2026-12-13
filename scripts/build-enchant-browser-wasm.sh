#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cargo build --release --target wasm32-unknown-unknown \
  --manifest-path "$ROOT/runtime/wasm-browser/Cargo.toml"
mkdir -p "$ROOT/runtime/assets"
cp "$ROOT/runtime/wasm-browser/target/wasm32-unknown-unknown/release/enchant_browser.wasm" \
   "$ROOT/runtime/assets/enchant-browser.wasm"
ls -lh "$ROOT/runtime/assets/enchant-browser.wasm"
