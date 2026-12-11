# Working in this repo

## Naming: Enchant (`.ec` / `.ec.org`)

Starting with `enchant-native/` and future versions of the language, call the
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

1. **Develop inside the live Enchant project realm REPL:** Start by exploring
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

## Live REPL-First Enchant UI Development (Zero Restart)

When working on any Enchant UI application (`ec.ui.*`, GUI / TUI / Web) while a
window is running with `--repl-port <port>` (typically `7888`), **apply `.ec`
edits live through the running REPL rather than asking the user to restart**:

- **Push live changes:** eval `(gui/reload!)` (all core `ec.ui.*` modules) or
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
  `(ec.ui.wayland-client/rebind-globals! (:wlc @(:surface (ec.ui.live/current-session))))`.
- Keep UI app files reload-safe: reuse `(:state (ec.ui.live/current-session))`
  for top-level state atoms, guard CLI auto-start with
  `(when-not (some? (ec.ui.live/current-session)) ...)`, and wrap `:view` /
  `:on-event` in closures `(fn [s] (view s))`.
## Worktrees required for all changes

Every change (feature, bug fix, refactor, docs update, or PR) **must** be
developed in its own dedicated Git worktree on a new branch cut from the latest
`main`. Keep the primary checkout cleanly on `main` as a pull-only integration
base—do not edit, experiment, or commit feature work directly in the primary
checkout or on `main`.

```sh
git fetch origin main
git worktree add .local/worktrees/<topic> -b <type>/<topic> origin/main
cd .local/worktrees/<topic>
direnv allow
```

- **One worktree per task/agent:** parallel agents or tasks must each work in
  their own separate worktree and branch; never share a worktree or fix the
  same bug in parallel.
- **Retire when done:** commit a coherent batch, open a PR, and remove the
  worktree (`git worktree remove .local/worktrees/<topic>`) once merged or
  archived. Keep historical work in Git archive refs and recovery bundles.
- **SDK pins & build hygiene:** keep one integration writer and avoid producing
  duplicate SDKs. For a project change, keep its qualified immutable SDK pin;
  batch language changes before producing one SDK, then reuse that exact
  artifact for focused checks. The private operator Source
  (`~/.config/beam-lisp/env.bl`) selects the build backend; its adjacent checked
  Nix projection and transport belong to the operator, not to project source.
  Use one substantive build/check at a time.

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
devShell, adds `enchant-native/target/release` and `bin` to `PATH`, exports
`ENCHANT_CORE_BL`, and automatically installs the repository's Enchant git
hooks (`git config --local core.hooksPath .githooks`).

- **Pre-push gate:** `.githooks/pre-push` runs `ec test all --json` before
  every push (skipping pure remote-branch deletions). Do not bypass it with
  `--no-verify` during normal development.
- **Manual install:** outside direnv, run `ec hooks` or
  `git config --local core.hooksPath .githooks` (entering `nix develop` also
  installs them via `shellHook`).

## Cold commands start a whole BEAM

A cold `bl run`, `bl test`, `bl eval` or `bl self-build` starts its own VM. That
VM loads the language and its ~50 dependency apps before it touches your file.
Measured on this host (2026-10-02): a cold `bl run` of `(println 1)` peaks at
**150–160 MB RSS**, and `bl test` / `bl self-build` runs sit at 200–400 MB. A
VM that stays up grows from there, because it keeps its eval modules, its var
table and its caches.

So memory is `number of bl processes × ~150 MB`, not the size of any one job.
This host has 15.7 GB of RAM (measured 2026-11-23) and 39 GB of swap, routinely half used. Four agents each
running a test loop is enough to push it there.

### Before you launch bl processes

1. **Look first.** `scripts/bl-mem` lists every beam-lisp VM with RSS, swap,
   peak, age and the command. Swap counts: a VM that has been idle for days
   shows a few MB of RSS and gigabytes of swap, so read the `TOTAL` column.
   Rows marked `!` are over an hour old and own 512 MB or more.
2. **Run one file, not the suite.** `bl test path/to/one_test.bl`. A full
   `bl test` is a long job; give it a ceiling (below).
3. **Do not launch many cold VMs in a loop or in parallel.** Each is ~150 MB
   and also pays the startup cost again. One `bl test a.bl b.bl c.bl` is one VM
   and one startup for three files.
4. **Cap anything big or long.** Run it under a memory limit so a runaway
   cannot take the machine with it:

   ```sh
   systemd-run --user --collect --wait --working-directory=$PWD \
     --property=MemoryMax=8G --property=MemorySwapMax=2G \
     ./bin/bl test test/bl/some_test.bl
   ```

5. **Stop what you start.** A `bl serve`, `bl watch`, `bl mcp` or daemon you
   launched for a check is yours to stop when the check is done. They do not
   exit by themselves, and one forgotten for three days held 7 GB of swap.

### Checkout commands reuse a warm VM

`./bin/bl` uses the native transport and starts one VM for its tree by default.
Requests carry their own cwd, argv and environment. Runtime source changes
replace that VM before the next request. Project edits keep the compiler VM:
pure document analysis reuses its environment and content caches; a realm that
has executed project definitions retires before running changed code. Automatic
VMs skip dashboards and project schedules and remain running until stopped; use
`./bin/bl realm stop` to stop it explicitly.

Use `./bin/bl --cold ...` when a check needs a fresh VM. The first command and
commands after runtime edits pay startup. Project edits pay for changed analysis
or project definitions. Opening a realm leaves its source index cold; index
consumers build it on demand. Keep test daemons in a
private runtime directory, cap the whole test process tree, and stop them in
cleanup. See `test/scripts/checkout_transport.py`.

## Which bl

In a checkout run `./bin/bl`, not the installed drop on `PATH`; see
`docs/dev/which-bl.md`. A change under `priv/boot/` rebuilds the whole toolchain
on the next run. That takes several minutes and a few hundred MB, so batch boot
edits and run the build under a cap.
