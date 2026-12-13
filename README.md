# Enchant

Enchant runs on a native Rust runtime. Use `.ec` for source or `.ec.org`
for an Org document with Enchant cells. The reader also accepts legacy
`.bl` source. The native CLI has no VM fallback.

## Start here

Build the CLI once from this checkout. Run these commands from the repository root.

```sh
cargo build --release --locked --manifest-path enchant-native/Cargo.toml --bin enchant-native
./bin/ec --help
./bin/ec eval '(+ 40 2)'
./bin/ec repl
```

Type `:help` in the REPL. Run `./bin/ec task list` for project tasks.
The project manifest is `env.ec`. The default source roots include the
platform in `src/ec` and Datom, Auth, UI and ECVM in `packages/<name>/src`.

## Compile to Nix

`ec nix compile` translates a single declarative Enchant value into a Nix
expression. It accepts nested maps, vectors and scalar data. Strings stay
literal, including shell variables. Use `ec.dev.nix/emit` from Enchant code.

```sh
./bin/ec nix compile examples/ecvm/project/ecvm.ec > /tmp/orbit.nix
nix-instantiate --eval --strict --json /tmp/orbit.nix
```

`ec nix host FILE.ec.org` checks dependencies, cycles, ports and declared
resource policies before emitting an ecinit NixOS module. This is the
existing ecctl demo host format. Review its machine settings before use,
including the demo root password and disabled firewall. Neither compiler
requires a running Nix daemon or the optional native codec.

## Run an ECVM workspace

[Launch the browser walkthrough](examples/ecvm/) or use the
[ECVM package](packages/ecvm/) directly. The example stages projects over
SSH and builds the guest on Build. It runs independently of Workstation.

## Build with Nix

After bootstrapping the CLI, run these from the repository root.

```sh
./bin/ec nix build .#enchant
# On Build, for the guest assets
./bin/ec run scripts/build-package.ec -- ecvm-kernel ecvm-busybox
./bin/ec run scripts/build-package.ec -- .#artifact-platform .#command-executor
```

The script accepts flake installables and maps the two ECVM guest names to
attributes in `packages/ecvm/guest`. ECVM host code runs on Enchant.
Each build prints store paths without creating a result symlink. From Enchant,
call `(ec.dev.nix/build! ".#enchant" {:offline true})` to use cached inputs.
Nix handles evaluation, building and storage. Building works independently of
the optional `nix.native` codec for editing Nix source.

## Find an API

| Goal | Namespace family |
| --- | --- |
| Work with time or handle conditions | `ec.core` |
| Read files, use sockets or cryptography | `ec.io` |
| Work with bytes, stores or incremental views | `ec.data` |
| Coordinate actors and clusters | `ec.concurrent` |
| Combine components into interactions such as command palettes | `ui.patterns` |
| Compose buttons, forms and shared components | `ui.controls`, `ui.components`, `ui.form` |
| Run desktop, terminal or web interfaces | `ec.display` |
| Analyze, edit and migrate source | `ec.code` |
| Test, benchmark or debug | `ec.dev` |
| Manage processes, memory or compilation | `ec.runtime` |
| Use accelerators, SIMD or [ONNX inference](native/ports/README.md) | `ec.compute` |

Browse namespaces with `ec ask modules ec.io`. Read a function with
`ec ask doc ec.code.smell/fix-source`. Supply paths to limit the search.
Discovery reads source without evaluating project code. Host primitives
may only have namespace declarations. The compatibility layer and the
standalone `ec.datom` API remain separate.

## Upgrade imports with Smell

Run in the downstream project root using the newly built CLI on PATH.
Replace `src` with your source directories or omit it to use manifest paths.

```sh
ec migrate --to native-v1 src
ec migrate --to native-v1 --apply src
ec migrate --to native-v1 --check --json src
ec gate --json src
```

The first command previews changes. For example, `[ec.fs :as fs]` becomes
`[ec.io.fs :as fs]` and `[deodorant :as s]` becomes `[ec.code.smell :as s]`.
Smell preserves local aliases when migrating component and display imports.

| Previous import | Current import |
| --- | --- |
| `loom.part`, `ui.part` | `ui.core` |
| `loom.parts`, `ui.parts` | `ui.components` |
| `loom.ui`, `loom.kit`, `ui.kit` | `ui.controls` |
| `loom.motif.*`, `ui.motif.*` | `ui.patterns.*` |
| `ec.ui`, `ec.ui.live`, `ec.ui.gui` | `ec.display`, `ec.display.session`, `ec.display.desktop` |
| `onnx` | `ec.compute.onnx` |

If you maintain a custom browser region driver, update its literal region
names to `ui/editable` and `ui/quick-add`. Replace explicit package paths in
your manifest with `packages/ui/src`.

Smell also rewrites qualified runtime calls. For example, `erlang/self`
becomes `ec.runtime.process/self`, and `erlang/element` becomes
`ec.core.tuple/element-at-1` to preserve its index convention. Smell leaves
ordinary quoted data, strings and comments intact. Calls without a known
equivalent stay visible for manual porting. Check for those separately.

```sh
rustc --edition 2021 scripts/check-native-calls.rs -o target-check-native-calls
./target-check-native-calls src
```

Inspect generated code and imports built dynamically by your application
separately. Use `ec migrate --undo RECEIPT` with the ID printed by the
write command. Keep the project's `.enchant/edit-history` directory until
you are done. Undo refuses to overwrite later edits.

Use `ec fix src` to preview conditional simplifications. Writing requires
`--apply`. For agents, `ec help --json` lists commands and
`ec help migrate --json` describes the migration interface.

## Verify a checkout

Run `./bin/ec test all --json` for the native suite and `./bin/ec dev boot-core`
for compiler and runtime checks. Build a distribution with
`scripts/package-enchant enchant-native/target/release/enchant-native PREFIX`
using an empty destination, then run `scripts/qualify-enchant PREFIX`.

The [historical introduction](docs/history/beam-lisp.md) describes the former
runtime. VM-specific extensions and tests still in the tree require separate
porting and are outside the native test results.
