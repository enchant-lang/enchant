# Native engines and historical extensions

The [native executable](../enchant-native/Cargo.toml) links two local Rust
libraries, `datom_datalog` and `datom_vector`. The [flake](../flake.nix) includes
their sources. [Ports](ports/README.md) are separate programs.

The following source crates use Rustler. None is a dependency of the native
executable or a shared library shipped by the native package. A source wrapper,
an old SDK build recipe, or a successful compatibility call does not establish
that a particular shared library is loaded.

| Crate | Current path or remaining consumer |
| --- | --- |
| `bl_json` | `bl.json` delegates to `ec.data.json` in the native compatibility layer. |
| `lazy_memo` | Native memo cells and the `BeamLisp.LazyMemo` compatibility functions serve native callers. The old SDK and Android tooling still name the shared object. |
| `datom_fjall` | The Fjall compatibility namespace routes operations to `ec.data.store`. Use `datom.store-ec` for new native code. This does not establish disk compatibility with a historical Fjall database. |
| `bl_nix` | `nix.native` expects the optional Nix codec. Using Nix to build Enchant does not install that codec. |
| `code_embed` | `code.embed` and semantic search require a model and an embedding backend. Vector search alone does not create embeddings. |
| `onnx_runtime` | `onnx` can select an injected runner or configured external worker independently of the Rustler backend. |
| `wry_webview` | `wry` and the older `loom.desktop` adapter expect this WebView backend. Ordinary Loom components work independently. |

Run `./bin/ec test test/ec/runtime/optional_backends_test.ec` to check discovery
on the native distribution. To inspect the dependency graph, run
`cargo tree --offline --locked --manifest-path enchant-native/Cargo.toml`.
