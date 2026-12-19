# Enchant

Enchant runs on a native Rust runtime. Use `.ec` for source or `.ec.org`
for an Org document with Enchant cells. The reader also accepts legacy
`.bl` source. The native CLI has no VM fallback.

## Install

Install the latest release with `install.sh` (verifies `SHA256SUMS` and installs `ec`, its runtime libraries, and `ec(1)` into `~/.local` or `$XDG_BIN_HOME` / `$XDG_DATA_HOME`):

```sh
curl -fsSL https://raw.githubusercontent.com/enchant-lang/enchant/main/install.sh | sh
```

Pass flags to choose a prefix, release tag, or rolling `nightly` build:

```sh
curl -fsSL https://raw.githubusercontent.com/enchant-lang/enchant/main/install.sh | sh -s -- --prefix "$HOME/.local"
curl -fsSL https://raw.githubusercontent.com/enchant-lang/enchant/main/install.sh | sh -s -- --channel nightly
```

Check for new releases or self-update an existing installation in place:

```sh
ec update --check
ec update
```

Enchant checks periodically in the background (once every 24 hours, without delaying startup) and automatically notifies both terminal users and AI agents (via `ec mcp` `initialize.instructions`, `enchant_repl_status`, `ec --version --json`, `ec help --json`, and CLI stderr notices) when a newer release is available. Set `ENCHANT_NO_UPDATE_CHECK=1` to disable automatic checks and notices.

## Install with Nix

<!-- nix-install:start -->
The source package is available now. Tagged releases with qualified binaries enable `#enchant-bin`.
<!-- nix-install:end -->

```sh
nix profile install github:enchant-lang/enchant
nix run github:enchant-lang/enchant -- --help
```

Add Enchant as a flake input (NixOS, Home Manager, or project `devShell`):

```nix
{
  inputs.enchant.url = "github:enchant-lang/enchant";
  # Optional overlay: nixpkgs.overlays = [ inputs.enchant.overlays.default ];
  # Package: inputs.enchant.packages.${system}.enchant
}
```

Without flakes (from a local checkout):

```sh
nix-env -if default.nix -A enchant
```

## Start here

Run these commands from the repository root for an explicit local build.
The launcher can also reuse an installed `ec` or bootstrap one with Cargo or Nix.
Set `ENCHANT_NATIVE_BIN` to pin a particular executable.

```sh
cargo build --release --locked --manifest-path runtime/Cargo.toml --bin enchant-native
./bin/ec --help
./bin/ec eval '(+ 40 2)'
./bin/ec repl
```

Type `:help` in the REPL. Run `./bin/ec task list` for project tasks.
The project manifest is `env.ec`. The standard library lives in `packages/ec`. Read the [package guide](docs/architecture/packages.ec.org) for namespace lookup, dependencies and migration.

## Install locally

Run `./bin/ec install --self` in the checkout. By default, the executable goes
in `~/.local/bin`, the runtime in `~/.local/share/enchant-native`, and the
manual in `~/.local/share/man/man1`. Override those roots with `XDG_BIN_HOME`
and `XDG_DATA_HOME`, or use `--prefix DIR` for a self-contained installation.

In the checkout REPL, inspect the destination directories before installing.

```clojure
(require '[dev.install :as install])
(install/plan {:prefix "/tmp/enchant-demo"})
(install/install! {:ec "./bin/ec" :target :self :prefix "/tmp/enchant-demo"})
```

## Executable scripts

With `ec` on your `PATH`, save this as `hello.ec`.

```clojure
#!/usr/bin/env ec
(println "Hello" (first (ec.sys/argv)))
```

Run `chmod +x hello.ec` once, then `./hello.ec Ada`. You can also use
`#!/absolute/path/to/ec` or run `ec hello.ec Ada` directly. For a script
without an extension, use an explicit path like `./hello`. All arguments
after the script name, including `--help`, go to the script.

## Compile to Nix

`ec nix compile` translates a single declarative Enchant value into a Nix
expression. It accepts nested maps, vectors and scalar data. Strings stay
literal, including shell variables. Use `dev.build.nix/emit` from Enchant code.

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

The default development shell and Enchant package support x86-64 Linux,
ARM64 Linux and Apple Silicon. Both Linux hosts also expose the connections
shell, command executor and artifact platform. Native artifact recipes still
target x86-64 Linux. Check the output matrix from any host with
`nix eval --impure --file tests/nix/flake-outputs.nix`.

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
use `(dev.build/package! :enchant)` for the compiler and
`(dev.build/package! :ecvm)` for both guest assets. Pass
`{:offline true}` as a second argument to use cached inputs.
Nix handles evaluation, building and storage. Building works independently of
the optional `nix.native` codec for editing Nix source.

## Find an API

| Goal | Namespace family |
| --- | --- |
| Open the [Enchant Edit app](apps/editor/README.ec.org) | `ec run apps/editor/src/editor/main.ec` |
| Manage connected services | `ec api settings`, `dev.connections/open!` |
| Inspect notebook cells and preview source changes | `dev.notebook`, `dev.workspace.document` |
| [Review a structural edit](docs/review.ec.org) | `ec review`, `dev.review`, `gen.harness.review` |
| Edit and synchronize structured documents | `ui.edit.document`, `ui.edit.protocol` |
| Connect services and query projections | `integrations`, `integrations.sync.connected` |
| Search relations and check proofs | `logic`, `logic.proof` |
| Work with time or handle conditions | `ec.core` |
| Read files, use sockets or cryptography | `ec.io` |
| Work with bytes, stores or incremental views | `ec.data` |
| Coordinate actors and clusters | `ec.system.concurrent`, `ec.system.cluster` |
| Reconcile blueprints, Datom worlds and process trees | [`rig`](packages/rig/README.ec.org), `rig.core`, `rig.store`, `rig.sim` |
| Build a portable application | [`ui`](packages/ui/README.md) |
| Combine components into interactions such as command palettes | `ui.patterns` |
| Compose buttons, forms and shared components | `ui.components.controls`, `ui.components`, `ui.patterns.forms` |
| Run desktop, terminal or web interfaces | `ui.render` |
| Analyze, edit and migrate source | `dev.source` |
| Test and verify changes | `dev.test`, `dev.verify` |
| Inspect a live project and debug | `dev.realm`, `dev.repl` |
| Build packages and run tasks | `dev.build` |
| Integrate CLI, MCP or agent tools | `dev.cli`, `dev.mcp`, `dev.repair` |
| Manage processes, memory or compilation | `ec.system`, `compiler` |
| Use accelerators, SIMD or [ONNX inference](docs/architecture/native-workers.md) | `compute`, `compute.model.onnx` |

Use `ec ask modules` to see package roots. Browse one level with
`ec ask modules dev`, expand public descendants with
`ec ask modules ui --tree`, or inspect every declaration with
`ec ask modules --all --json`. A group is a navigation aid. Only entries
with a source file declare a namespace. Read definitions without loading them
with `ec ask doc dev.migrate/fix-source`.

## Structure an app with Rig

Use [`rig`](packages/rig/README.ec.org) for pure-Enchant declarative blueprint
reconciliation (`rig.core/step`), Datom-backed state & history (`rig.store`),
whole-tree OS process supervision, ecinit translation (`rig.ecinit`), and
deterministic fuzzing/exploration (`rig.sim`, `rig.explore`).

```sh
./bin/ec ask modules rig --tree
./bin/ec run examples/rig/run.ec
```

## Choose a Datom API

Both APIs live in the independent [Datom package](packages/datom/README.md).
For schema, queries and a connection, use `datom`. For an existing
`ec.datom` write-ahead log, import `datom.wal` and keep the same directory.
Smell changes the import. It never converts a database.

## Upgrade imports with Smell

Run `ec migrate` in a project to review imports for the installed Enchant
version. Local Cargo builds show the Git revision alongside the version.
You can start in a subdirectory. Smell uses the nearest manifest's `:paths`.

When an execution command detects pending changes it stops before running
the program (exit 3). With `--json`, read the diagnostic on stderr and use
its `review` argument list. Help and explicit migration remain available.

On a clean named Git branch with a tracked manifest at the repository root,
the preview offers `ec migrate --commit PLAN`. Copy the full command after
review, or use the `accept` array from `ec migrate --json`. It makes one local
commit, runs ordinary Git hooks and never pushes. Run the original command
again yourself. Undo a committed migration with `git revert COMMIT`.

If the project changes, review again. If Git reports an interrupted migration,
inspect `git status`, `git log` and the reported `smell-pending` journal. Its first
field is the original HEAD. Compare the listed paths against that revision
and preserve later edits before clearing the journal.

For file-only work or a dirty checkout, select the source paths explicitly.
The following commands preview, edit without committing, then check the result.

```sh
ec migrate src
ec migrate --apply src
ec migrate --check --json src
ec gate --json src
```

The first command previews changes. For example, `[ec.fs :as fs]` becomes
`[ec.io.files :as fs]` and `[deodorant :as s]` becomes `[dev.migrate :as s]`.
Smell preserves local aliases when migrating component and display imports.

| Previous import | Current import |
| --- | --- |
| `ec.dev.live.repl`, `ec.dev.check.verify` | `dev.repl`, `dev.verify` |
| `ec.compute.gpu`, `ec.runtime.compiler.lower` | `compute.gpu`, `compiler.lower` |
| `ec.datom` | `datom.wal` |
| `ec.dev.nix`, `ec.code.smell` | `dev.build.nix`, `dev.migrate` |
| `ec.display`, `ec.display.layout` | `ui.render`, `ui.render.engine.layout` |
| `loom.part`, `ui.part`, `ui.core` | `ui.catalog` |
| `loom.parts`, `ui.parts` | `ui.components` |
| `loom.ui`, `loom.kit`, `ui.kit` | `ui.components.controls` |
| `loom.motif.browse`, `ui.motif.entry` | `ui.patterns.navigation.browse`, `ui.patterns.input` |
| `ec.ui`, `ec.ui.live`, `ec.ui.gui` | `ui.render`, `ui.render.session`, `ui.render.desktop` |
| `connector`, `connector.http` | `integrations`, `integrations.providers.http` |
| `apis`, `apis.wire`, `apis.broker` | `integrations`, `gateway.protocol`, `gateway` |
| `split/defapp`, other `split/…` | `ui/defapp`, `ui.split` |
| `proof.certificate`, `formal.temporal` | `logic.proof.certificate`, `logic.proof.temporal` |
| `model.onnx`, `ec.compute.ml.onnx`, `onnx` | `compute.model.onnx` |

If you maintain a custom browser region driver, update its literal region
names to `ui/editable` and `ui/quick-add`. Replace explicit package paths in
your manifest with `packages/ui/src`.

Smell also rewrites qualified runtime calls. For example, `erlang/self`
becomes `ec.system.process/self`, and `erlang/element` becomes
`ec.core.collections.tuple/element-at-1` to preserve its index convention. Smell leaves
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
`scripts/package-enchant runtime/target/release/enchant-native PREFIX`
using an empty destination, then run `scripts/qualify-enchant PREFIX`.

## Contributing & Governance

- [Contributing guidelines](CONTRIBUTING.ec.org)
- [Governance and Core Team](GOVERNANCE.ec.org)
- [Contributor Agreement](CONTRIBUTOR-AGREEMENT.ec.org)
