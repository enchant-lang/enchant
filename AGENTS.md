# Working in this repo

## Naming: Enchant (`.ec` / `.ec.org`)

Starting with `runtime/` and future versions of the language, call the
language **Enchant** in new code, crates, documentation, and tooling rather than
`beam-lisp`.

- **Preferred source extensions for new code:** `.ec` (plain source) and
  `.ec.org` (literate Org documents with `#+begin_src enchant` cells).
- **Compatibility:** Existing `.bl`, `.bl.org`, `.bl.md` files, `#+begin_src
  beam-lisp` blocks, and pinned `Elixir.BeamLisp.*` host module ABIs remain
  fully supported during the transition; do not churn legacy paths or break
  pinned BEAM host ABIs solely for renaming.

## Interactive Development: Living Project Realm REPL (REPL-First)

When working on **any** Enchant project (`.ec` / `.ec.org`)—libraries, scripts,
servers, CLI tools, or UI apps—**always develop interactively inside the living
realm REPL** via `ec mcp` (the project realm tools) or `ec repl` / `ec realm
serve` rather than running blind edit-file → batch-test → restart loops:

1. **Discover Enchant APIs first with `enchant_ask` / `ec ask`:** Before grepping
   files or guessing namespaces, query `enchant_ask` (modes: `search`, `modules`,
   `doc`, `guide`, `callers`, `impact`, `similar`) or `./bin/ec ask "<question>"`
   (supports `--ns <prefix>`, `--pure`, `--all`, `--json`). Run
   `./bin/ec index --fetch-model` to enable local Model2Vec (`potion-code-16M-v2`)
   semantic search and `./bin/ec index --stdlib` for zero-codebase-access fallback.
2. **Develop inside the live Enchant project realm REPL:** Start by exploring
   and testing via `enchant_repl_eval` and `enchant_repl_discover` (or `ec repl`
   / `ec realm serve`). `ec mcp` automatically attaches to `.enchant/realm.sock`
   or boots a persistent project realm configured from `env.ec` (`:paths`,
   `:aliases`, `:repl`).
2. **Discover live before editing (Smalltalk style):** Use
   `enchant_repl_discover` (`browse`, `spotter`, `doc`, `source`, `senders`,
   `implementors`, `what-can`, `find-fn`, `proof`) and `enchant_repl_inspect` to
   inspect live namespaces, values, protocols, and call graphs. Use `trace` /
   `trace-log` instead of scattering `println` statements.
3. **Fix & implement in place when suspended (Common Lisp / Smalltalk restarts):**
   When `enchant_repl_eval` returns `status: "suspended"` with a `debug_id`,
   `frames`, and `restarts`, do not start over. Inspect live locals with
   `enchant_repl_debug` (`eval-in-frame`, `inspect`), implement missing
   functions (`implement-and-retry`), extend missing protocols
   (`extend-protocol-and-retry`), or fix buggy functions
   (`redefine-and-retry-frame`), and resume execution in place.
4. **Promote verified REPL definitions to source & capture regression examples:**
   Check `dirty` via `enchant_repl_discover`, freeze fixed bugs with
   `capture-example`, and sync live definitions into `.ec`/`.ec.org` files via
   `enchant_repl_commit_def` (AST-span structural splice + atomic rollback +
   deep verification).
5. **Speculative forks & final gate:** Test risky changes in an isolated child
   realm via `enchant_repl_fork`, then finish with `ec verify --deep` / `ec test`
   / `ec gate`.

Check a function law with `./bin/ec prove ns/fn --json` (supports `--assume`, `--machine`, `--policy`, `--pass optimize`, and `--cases`). Review the scope, assumptions, affected callers, and cached dependents. See [proof checks](docs/architecture/prove.ec.org) for K08/K09/K10 boundaries and cache replay.

## Live REPL-First Enchant UI Development (Zero Restart)

When working on any Enchant UI application (`ui.render.*`, GUI / TUI / Web) while a
window is running with `--repl-port <port>` (typically `7888`), **apply `.ec`
edits live through the running REPL rather than asking the user to restart**:

- **Push live changes:** eval `(gui/reload!)` (all core `ui.render.*` modules) or
  `(gui/reload! "path/to/file.ec")` via `ec mcp --legacy`'s `repl` tool (`port: 7888` or
  `(ec/remote 7888 '(gui/reload!))`) — preserves live state, selection, undo
  history, keymap, and Wayland connection, then repaints all attached surfaces
  (GUI / TUI / Web) immediately.
- **Inspect & verify live:** use `(gui/stats)`, `(gui/surfaces)`,
  `(gui/web-start! 4040)`, `(gui/screenshot "/tmp/x.png")`, `(gui/nodes)`,
  `(gui/click! :key)`, `(gui/type! "...")`, `(gui/key! ...)`, `(gui/theme! ...)`,
  `(gui/style! :modern|:retro)`, `(gui/scale! N)`, and
  `(gui/bind-key! ctx chord action)`.
- **Only Rust (`enchant-native`) rebuilds require a process restart.** For new
  Wayland protocol globals added mid-session, call
  `(ui.render.desktop.wayland/rebind-globals! (:wlc @(:surface (ui.render.session/current-session))))`.
- Keep UI app files reload-safe: reuse `(:state (ui.render.session/current-session))`
  for top-level state atoms, guard CLI auto-start with
  `(when-not (some? (ui.render.session/current-session)) ...)`, and wrap `:view` /
  `:on-event` in closures `(fn [s] (view s))`.

## Builders and releases

Builder features describe verified capabilities. Advertising `kvm` does not
provide `/dev/kvm`; verify access inside a Nix sandbox before placing VM work
there. A QEMU fallback to TCG calls for corrected placement, with the existing
compiler deadlines and validation checks preserved.

Automatic rolling releases require repository variable `AUTO_RELEASE_ENABLED`
to be `true`. Enable it only after the required activation rehearsal is
qualified. Tag and manual release requests retain the exact-runtime gates.

## Direnv & Enchant git hooks

The repository ships a tracked `.envrc` using `use flake`. Entering the primary
checkout or any worktree with `direnv` (`direnv allow`) loads the pinned Nix
devShell, adds `runtime/target/release` and `bin` to `PATH`, exports
`ENCHANT_CORE`, and automatically installs the repository's Enchant git
hooks (`git config --local core.hooksPath .githooks`).

- **Pre-push gate:** `.githooks/pre-push` runs `ec test all --json` before
  every push (skipping pure remote-branch deletions). Do not bypass it with
  `--no-verify` during normal development.
- **Manual install:** outside direnv, run `ec hooks` or
  `git config --local core.hooksPath .githooks` (entering `nix develop` also
  installs them via `shellHook`).

## Package layout

Use the checkout's `./bin/ec`. Read `docs/architecture/packages.ec.org` for
the Clojure namespace convention. Build with
`cargo build --release --locked --manifest-path runtime/Cargo.toml --bin enchant-native`.
Run `./bin/ec migrate --check` and `./bin/ec test all --json` before delivery.
Use `.ec.org` for every research document. Keep the self-hosting roster in
`packages/compiler/ROADMAP.ec.org`. Preserve unique evidence and fixtures.

## Architecture and discovery

Read [the conventions](docs/architecture/conventions.ec.org) and
[the PR review standards](docs/architecture/review.ec.org) before adding a
package or public API. Find the owner with `./bin/ec ask modules --all --json`
and inspect callers in the live realm. Extend an existing capability first.

- Keep the execution kernel small. Write Enchant by default. Put native code
  beside its owner and explain its constraint in a `Native rationale:` comment.
- Put reusable code in packages, independent products in apps and demonstrations
  in examples. Keep package dependencies explicit and acyclic. Use public
  operations across boundaries. Reserve `internal` for the owning package.
- Supply the full namespace in source. For example, `dev.workspace` belongs in
  `packages/dev/src/workspace.ec`. Keep public entry points small and documented.
- Ship breaking changes with a working Smell migration, a downstream example
  and rollback coverage. Keep research and new guides in `.ec.org`. Update the
  owning roadmap and remove superseded guidance while preserving evidence.

## Keep CLI help, man pages and agent instructions in sync

Change the schema in `packages/dev/src/cli.ec`, rebuild the CLI and run
`./bin/ec man -o docs/man/man1/ec.1`. Check text help and `ec help --json`.
Update the relevant guide, MCP instructions, this file and the Enchant skill
together when a command, flag or workflow changes.

Preview edits with `./bin/ec smell --fix`. Use `--apply` to record an undoable batch.
Run `./bin/ec smell --git HEAD` at the repository root. Compare the whole
branch with its merge base before submitting. Fix errors and read the reasons
behind warnings and review items. Use `./bin/ec gate PATH...` to include
source checks. Use `--json` for a structured report.

## Review structural edits

Use `ec review commands FILE CELL` to inspect an addressed notebook cell.
A model can choose from this menu with `gen.harness.review/propose!`.
Keep decisions and writes in `dev.review`. Inspect `ec review show ID --json` and
preview the answer at its exact token. Only record approval when authorized.
A separate `ec review run ID` applies the approved edit.

## Moldable inspection and mesh operations (`ec mesh`)

Use `clojure.datafy` (`datafy`/`nav`), `datom.inspect`, and `rig.mesh.inspect`
for 4-axis causal/epistemic/bitemporal/structural inspection across REPL
(`enchant_repl_inspect`), LiveView (`live.epistemic`, opt-out devtools & dev-pin
in dev), and CLI:

- `ec mesh status|outbox|inspect|views|act|backup|restore|scrub [--dir DIR] [--json]`
- Use `--path EDN`, `--view VIEW`, and `--as-of TX` on `ec mesh inspect` to walk
  4-axis `nav` paths and Datom-stored living `:mesh.view/*` queries.
- Execute closed-vocabulary remediation actions via `ec mesh act`.

## Polyglot Workbench MCP (`ec mcp --workbench`)

For non-Enchant or multi-language repositories (Python, `.pyj`/`.recipe`/`.pyx`,
TypeScript/JS, Rust, Go, C/C++, SQL, JSON, plus Enchant/Org), use
`ec mcp --workbench` (see `docs/guides/ec-workbench.ec.org`):

- **Shared warm daemon:** run `ec mcp --workbench --daemon [--socket PATH]` so
  multiple agents share one warm ECR2 Datom DB and Tree-sitter/LSP pool over
  `.enchant/workbench.sock` (clients auto-attach transparently; `--no-daemon`
  bypasses, `--stop-daemon` checkpoints and stops cleanly).
- **Token-lean inspection:** use `depth: "classes"|"top"|"all"`,
  `signatures_only: true`, `filter`, batch `nodes: [...]`, and cross-file
  `slices: [{file, node, root?}]`. `scope: "repo"` indexes in parallel,
  auto-checkpoints WAL, and omits unchanged cached files unless `verbose: true`.
- **Reverse-indexed graph & multi-root parity:** pass `--roots NAME=DIR` (or
  `roots` on `inspect`) to mount multiple codebases in one Datom DB for single
  Datalog parity joins, O(matching files) `callers`/`importers`, and hybrid
  index-backed `search`.
- **Targeted verification:** pass `verify: "affected"` on `change` to walk the
  reverse Datom graph and run only impacted tests inside a zero-pollution WAL
  transaction with unified multi-hunk diffs and auto-rollback.

## Datom-native version control (`ec vc`)

Enchant ships a pure-Enchant, Datom-native SHA-256 version control system in
`packages/vc/` exposed via `ec vc` (see `packages/vc/README.ec.org`):

- `ec vc init [--bare] [--git] | takeover | status | log | diff | commit | new | rebase | merge | undo | logic | push | pull | fetch | hub serve | export-git | sync-git [--json]`
- Pure Datom `.evc/` storage by default (zero `.git/` I/O on the hot path);
  use `ec vc takeover`, `ec vc export-git`, and `ec vc sync-git` for opt-in Git
  boundary compatibility.
