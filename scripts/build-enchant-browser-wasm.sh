#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cargo build --release --target wasm32-unknown-unknown \
  --manifest-path "$ROOT/enchant-native/wasm-browser/Cargo.toml"
mkdir -p "$ROOT/priv/assets"
cp "$ROOT/enchant-native/wasm-browser/target/wasm32-unknown-unknown/release/enchant_browser.wasm" \
   "$ROOT/priv/assets/enchant-browser.wasm"
ls -lh "$ROOT/priv/assets/enchant-browser.wasm"
