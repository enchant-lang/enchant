# Enchant · Living Loom Mutator (100% Static Browser WASM + Local WebGPU LLM)

A **100% static, zero-server** proof-of-concept written in **pure Enchant** that embeds a small language model inside the browser (WebGPU + persistent OPFS weight cache) to mutate a webpage's design on every load — compiling and mathematically proving every Loom OKLCH palette right inside `enchant-browser.wasm`.

## Architecture (Zero Backend · Fully Static `dist/`)

| Layer | Implementation |
| --- | --- |
| **Static Compiler** | [`build_static.ec`](./build_static.ec) precompiles all 4 Loom design systems (`loom`, `ledger`, `reactor`, `pebble`) into a static `dist/loom_base.css`, pre-renders 0 ms SSR `dist/index.html`, and bundles the pure-Enchant browser app into `dist/app.ec` alongside `enchant-browser.wasm` + `wasm_abi.js`. |
| **Single-Pass Loom OKLCH Engine** | [`mutator.ec`](./mutator.ec) + `ui.style.color/compile-mode` settles all 18 `(tone × weight)` paints across `rest`/`hover`/`pressed` states in **one transducer pass** inside `enchant-browser.wasm`, guaranteeing WCAG AA ≥ 4.5:1 contrast and emitting compact **~4.4 KB** CSS variable overrides. |
| **Standalone Browser WASM App** | [`client.ec`](./client.ec) runs `ec.ui.browser/boot!` in `:mode :local` (`data-ec-ws="none"`): Rolling 10-Design Deck, memoized transducer History filmstrip, 60 fps `ec.data.history/as-of` bitemporal time-travel, live Inspector, and automatic persistence across reloads in the browser's local `ec.data.history` WAL. |
| **Local WebGPU LLM + OPFS Cache** | `dist/llm_worker.js` runs Transformers.js v4 (`Qwen3-0.6B-ONNX` default, `gemma-3-270m-it-ONNX`, `Qwen2.5-0.5B-Instruct`, `Qwen3-1.7B-ONNX`) in a Web Worker with an OPFS `createSyncAccessHandle()` cache so weights download once and stay cached offline across reloads. |

## Build Static Bundle

```sh
ENCHANT_CORE_BL="$PWD/runtime/bootstrap/core.ec" \
  ec -p runtime/support -p runtime/library -p . run examples/browser-design-mutator/build_static.ec
```

This emits `examples/browser-design-mutator/dist/` containing:

- `living-loom.html` — **100% self-contained single HTML file** (gzip+base64 `enchant-browser.wasm` + `app.ec` unpacked via native `DecompressionStream('gzip')`, inlined precompiled Loom CSS, inlined `wasm_abi.js` + Blob module WebGPU worker!)
- Plus multi-file static equivalents: `index.html`, `loom_base.css`, `enchant-browser.wasm`, `wasm_abi.js`, `app.ec`, `llm_worker.js`, `webgpu_region.js`

You can host `dist/` on GitHub Pages, Cloudflare Pages, S3, or any static file server:

```sh
python3 -m http.server -d examples/browser-design-mutator/dist 8766
```

Or build + serve statically with Enchant directly:

```sh
PORT=8766 ENCHANT_CORE_BL="$PWD/runtime/bootstrap/core.ec" \
  ec -p runtime/support -p runtime/library -p . run examples/browser-design-mutator/app.ec
```

## Run Tests

```sh
ENCHANT_CORE_BL="$PWD/runtime/bootstrap/core.ec" \
  ec -p runtime/support -p runtime/library -p . run examples/browser-design-mutator/mutator_test.ec
```
