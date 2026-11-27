# Caveats

What breaks, what is not yet true, and what to watch while building the rest.
Each item says **how we know** (measured / read in source / inferred), because a
caveat nobody can check is a rumour.

## 1. Sharing a VM: what is isolated and what is not

**Built.** A shared VM boots with no project. Each request carries its working
directory; the VM finds the project (`bl.env/find`) and opens its realm on the
first request, once, however many requests arrive together (the manager decides
which caller created it). A realm has its own env fork, its own index owner and
its own declared schedules. `bl realm stop` closes one realm and leaves the VM
and every other realm running.

**Isolated (measured).** Two projects answer from their own working directory;
twelve concurrent requests with different environments each saw only their own;
closing one realm left the other's index owner the same process.

**Isolated by default (built).** A namespace a realm declares — loaded from a project
file, a `-p` directory, or the entry file of `bl run`/`bl serve` — compiles into a
module named from its realm (`BeamLisp.Ns.R<key>.<Ns>`,
`BeamLisp.Server.R<key>.<Ns>.<Name>`), so two projects that define the same
namespace, or run the same file, each keep their own code and module-level state,
macros and servers included. Namespaces under a tier directory (std, lib, boot) stay
shared. Realm envs are made only by `vm.core/realm-env`, which records the key first;
see [`namespace-ownership.md`](namespace-ownership.md). `test/bl/realm_namespace_test.bl`
and `test/bl/realm_code_identity_test.bl` pin it.

**A working directory per command (built, `shared-vm/cwd`).** A VM has one OS cwd;
a shared VM serves clients from many directories. Measured with the v2026.13
candidate: electrimaroc's host read `apps/travaux/priv/dossier-design.css` at
request time (HTTP 500), the cocompany app read `report/css/history.css` at load and
knowledger-next read `apps/practice/src/practice/chat.bl` at load, all against the
VM's cwd: `could not read file`. All three work cold. Now:

- A command's working directory is the client's cwd (`BeamLisp/with_cwd`, bound by
  `bl.daemon` from the request frame); a realm's own members (index owner,
  schedules) work in the realm root. It is conveyed with the rest of the execution
  context (`BeamLisp.Env/capture`/`bind`: `spawn`, `future`, tasks, servers,
  Bandit handlers), so a process a command starts resolves where the command does.
- **One resolver.** `BeamLisp/resolve_path` resolves a relative path against it,
  under one rule table, `BeamLisp/path_rule` (priv/host/beam_lisp.bl). The compiler
  applies the table to every static host call (`compiler.bl` `path-remote-call`),
  RT to a host handle invoked by value (`rt.bl`, `BeamLisp/path_apply`), and
  `System/cmd`/`System/shell` default `:cd` to it (`BeamLisp.Env/os_cmd`). Covered:
  `File/*` (read, write, ls, stat, rm, mkdir, cp, rename, touch, open, stream!,
  ln, chmod…; `File/cwd`, `File/cwd!`, `File/ls` with no argument), `Path/expand`,
  `Path/absname`, `Path/relative_to_cwd`, `Path/wildcard`, `:file`, `:filelib`,
  `:filename/absname`, `Plug.Conn/send_file`, and so `slurp`/`spit`/`read-lines` and
  every library helper built on them. `BeamLisp/cwd` answers the same directory.
- **Cold is unchanged.** With no working directory bound the resolver returns the
  path as written and the OS resolves it (`request_cwd_test`).
- **The program's responsibility** (not intercepted, by construction): code bl does
  not compile — Elixir/Erlang dependencies (Plug.Static `:from`, Bandit, a NIF), an
  `erlang/apply` whose module or function is computed, `os/cmd` and `open_port`
  (they take no `:cd`; pass `{:cd dir}` to a port), and `File/cd`, which moves the
  whole VM and every realm in it. Hand those an absolute path:
  `(Path/expand "x")` or `(BeamLisp/resolve_path "x")`. The std/lib tree was audited
  for such calls (`erlang/apply :file …`, `open_port`): each passes an absolute path
  (registry, ports, gateway, inventory, caches under XDG directories).

**A client is never silent (built).** A shared client that has to wait for its VM
says so, and a command that has printed nothing for 10 s is announced on stderr
every 30 s with the VM's phase for it: `opening the realm of ROOT`, `running bl …`,
`waiting for the realm's loader, which is loading NS from PATH` (or `…, which is
waiting for the VM's loader, which is …`). Measured cause of the silence
(2026-11-27, knowledger-next as a shared client): every load in a VM ran in ONE
process, `BeamLisp.Loader.Server`, so a request's `serve` of a large project queued
behind every other realm's load in that VM, and before this nothing — not even the
client — said so. Three services loading at once took 58 s (cocompany), 94 s
(electrimaroc) and failed (knowledger-next, below); alone knowledger-next took about
97 s, printing nothing the whole time.

**One loader per realm (built, `shared-vm/realm-load`).** A keyed realm's own
namespaces (`:realm`, `:shadow`) load in that realm's loader process, its *lane*
(`Loader.Server/lane`, started on first use, stopped by `vm.core/drain`); tier,
`:shared` and source-less namespaces, and every other `Loader.Server/run` caller
(VM-wide tables, AOT replay, per-env initializers), stay on the VM's one loader. The
edge is one-way — a lane waits for the VM's loader, the VM's loader runs realm work
inline and never waits for a lane — and a lane's job served by the VM's loader runs
*as* that lane (its file locks re-entrant, its in-progress set a cycle), so the
deadlock and cycle safety of the one server holds. Realm file locks are per (realm
env, file). Inside a lane loads stay serial, so members of a realm asking for one
namespace join one load (one compile). Measured: two realms each loading a namespace
that takes 2000 ms: 2150–2201 ms wall (serial: over 4000; `realm_concurrent_load_test`).
Three services started together in one private shared VM (`+S 2:2`, warm caches,
nothing else running), first answer after: before (97fea1a27) cocompany 122 s,
electrimaroc 134 s, knowledger-next refused; after, cocompany 78 s, knowledger-next
85 s, electrimaroc 121 s. On two schedulers the loads are CPU-bound, so lanes
interleave the work rather than remove it: beside a concurrent test job (cold
caches) the same run took 189 / 195 / 230 s against 82 / 135 s / refused before.

**Two members of one realm, at once (fixed, measured).** Two `serve` commands
loading entry files into the SAME realm at the same time (electrimaroc's
`travaux/host.bl` and knowledger-next's `practice/review-host.bl`, both `--root
knowledger`): the second failed with `{:code_leased
BeamLisp.Ns.R<key>.Practice.Review-host}` after its server started (reproduced on
97fea1a27: cocompany 302 after 82 s, electrimaroc 200 after 135 s, knowledger-next
refused; and again with warm caches). Cause: a namespace's later defs wait behind its shim's forwarding handler
until `Link/settle` rebuilds the shim; `web/serve` leases the shim; the settle at the
end of the entry — or any later library load in the realm, whose settle walks the env
every member shares — then republished a leased module and was refused. Alone, a
library load between the entry's last def and `web/serve` happened to settle first;
with the other member having loaded those libraries already, nothing did. Now settle
leaves a shim whose old version is leased forwarding (every def stays callable; a
later settle exports them), so no load fails on it. With the fix all three answer
together (cocompany 302, knowledger-next 200, electrimaroc 200; timings above). A lease on a realm-keyed
module held from ANOTHER realm cannot happen; `publish_binaries!` names it
`{:code_leased_across_realms …}` if it ever does. The two services' `-p` kits are two
spellings of one directory (`~/.claude/skills/bl-org-dossier` links to the checkout):
one entry on the realm's path; two different files for one namespace are refused
(`namespace-ownership.md`).

**A `-p` directory means the same code in a realm (built, `shared-vm/parity`).**
Measured with the v2026.13 candidate: loom-kit (`bl --share-vm --root CWD serve -p
CWD/research/loom-style examples/loom/kit.bl`) failed in a realm with `paint.bl:52:
SDK declaration metadata is unavailable for loom.tone/ladder`; cold it ran. The `-p`
directory holds newer copies of loom.* namespaces the lib tier also ships. Cold, the
directory wins (first on the path); in the realm the platform kept `loom.tone` (already
loaded for the VM), the project's `loom.paint` compiled against it, and the SDK's
declaration check refused the mix with that obscure message. Now a `-p`/`:paths`
directory's copy of a library namespace is the realm's shadow, recorded when the
directory joins the path; a realm that already runs the platform's copy refuses the
directory naming both files; a directory's copy of a runtime (std, boot, build)
namespace is a named refusal when required ([`namespace-ownership.md`](namespace-ownership.md),
`test/bl/realm_path_shadow_test.bl`).

**Not isolated (measured).** *Environment.* A project's `:env` is written into the
node's OS environment by `bl.cli/with-project`, so a process that never bound a
project reads the last one's values. *Registered names.* A named process, an ETS
table or a `persistent_term` key in project code is one per VM. These are why
sharing is a project's declaration, not the build's default (FUP-151,
`!tasks/plans/PLAN-164-*`).

**Not built.** One console with a page per realm. A shared VM starts no dashboard,
because the dashboard's pages read one root.

**Measured singletons in common libraries (2026-11-27).** The bl-org-dossier kit kept
`persistent_term` keys `:dossier.live/state` and `:dossier/writer`: a second realm
adopted the first realm's store and writer closures. With three realms in one VM
running the kit's `serve.bl` and Omega on, realms 2 and 3 failed (`undefined var:
buffer.model/request!`) calling realm 1's closures from their own envs.

**Library state is keyed by its context (2026-11-27, `shared-vm/lib-state` and the
kit's `dossier-host`).** The rule: state a library keeps for a document or a program
is keyed by the context that owns it — a value the caller holds, the request's
document context, `proc.instance/name`/`identity` (application instance, else the
realm env), or a `^:per-env` def — never a bare VM-global key. Registered names a
*program* chooses (`{:name …}`, `Process/register`, `proc.table/hold NAME`, a named
ETS table) stay the program's responsibility: the loader does not rename them, and
two realms that pick the same name collide by design.

| Singleton | Now keyed by |
|---|---|
| kit `:dossier.live/state` | the store value `dossier.live/open` returns, held in the document's `dossier.host` context (`live/adapter`); the older `open!`/`route`/`page`/`source` calls use a `^:per-env` cell |
| kit `:dossier/writer` | the request's document context (`dossier.storage/with-writer`, bound by `dossier.host/router` from its `:live :write`), else a `^:per-env` installed writer |
| kit `:dossier.catalogue/prose`, `[:dossier.catalogue/cache path]` | a memo in the namespace's own atom: pure functions of the kit's code and a file's text |
| kit application env `:dossier-languages` | a `^:per-env` registry (`dossier.design/register!`) |
| `live.diff` keyless-warning switch | `proc.instance/identity` of the caller |
| `harness` keeper `:harness-keeper` | `proc.instance/name` (one keeper per realm; it writes one project's documents) |
| `harness.mcp` `served` | `proc.instance/identity` |
| `live.app` `:live-sessions` | already `proc.instance/name`: one registry per realm env. The bare atom at `:global` is the one global env's own name, not shared with any realm (`realm_library_state_test`) |

The kit's `PORT` default (4071) is the program's choice: each realm sets `PORT`, a
second realm without one fails to bind rather than sharing.

**Audited and left VM-wide on purpose** (they hold VM resources or content-addressed
caches, never one document's or realm's state): `data.cache-pool` ledger (the VM's
cache budget), `document.xberg` in-flight counter and `datom.query.rank-query` workers
(VM concurrency budgets), `datom.query.rank-build` VM stamp, `oracle` memo (keyed by the
SMT text), `datom.attr-basis` and `datom.query.corpus` tables (keyed by store
identity), `z3pool`'s keeper, `diagnostics.otp`'s logger handler and the Explorer
backend default (one OTP logger and one Explorer app per node). `diagnostics` config
is already per env; `bl.dev-overlay` is per checkout root. **Still shared:**
`credential.pending`'s default attempt store (`mem-pending` with no name) is one ETS
table per VM; attempts are keyed by unguessable state tokens, so realms cannot
consume each other's by accident, but a realm that needs separation names its own
store. `vm.*` services (`vm.exec`, `vm.repl`, `vm.gateway`) are the VM's own.

**Watch for.** Anything stored in `persistent_term`, an ETS table or a named
process in a `vm.*` namespace is a singleton. Grep for it before declaring a
namespace realm-safe. `vm.exec`, `vm.repl` and `vm.gateway` still are.

## 2. Blast radius

**Known.** One VM hosting many realms means a native fault, an out-of-memory
kill, or a runaway allocation takes every realm in that VM with it.

**What bounds it, measured.**

- `:max-heap-words` is a **per-process** limit (OTP `max_heap_size`), not a
  per-realm quota. Twelve members of about 5 MB each lived under an 8 MB cap. The
  total a realm holds is unbounded.
- A member that outgrows the cap is killed at once; its siblings and the owner
  registry are untouched.
- Eight busy-loop processes on four schedulers did not delay a sleeping process
  (21 ms): the scheduler preempts by reductions.
- `vm.scope` denies `System/halt`.

**Not bounded.** Aggregate memory, ETS tables, binaries, NIF memory, the atom
table, file descriptors and process count. The default `:caps :all` also grants
the node's halt.

**If it bites.** Leave `:vm` unset: the project keeps its own VM.

## 3. The VM is not an isolation boundary for code

**Measured.** A BEAM node loads each module once. An env fork isolates *names and
capabilities*, not *code*: two projects cannot run different versions of a
namespace in one node. That is why **build is part of a VM's identity**, and why a
project that needs different code needs its own VM.

## 4. Existing warm VMs are invisible without adoption

**Measured.** On this machine two warm VMs from before the registry were running
(one for 2½ days). Listing only records would have shown an empty machine.
`vm.inventory` therefore adopts live `.meta` files, port-claim owners and the
gateway endpoint as `:legacy` rows.

**Cost.** Adoption has no start ticks, so it cannot prove a pid was not reused.
Stopping an adopted row requires its command line to say `beam.smp`. Delete the
adoption path once no legacy VM remains.

## 5. Memory figures lie unless swap is counted

**Measured.** `VmRSS` was 36 MB for a VM whose `VmSwap` was **7.0 GB**; another
read 8 MB with 237 MB swapped. The listing sums both. **Caveat:** that includes
memory the kernel may have compressed to zram, so the figure is *what the VM
holds*, not *what it costs in RAM right now*.

## 6. Test harness

**Measured.**

- A namespace that uses a `defserver` clause (`(registry …)`) must require the
  namespace that registers it **bare** as well as aliased: an aliased require is
  demand-driven, so the clause is not registered when the `defserver` compiles
  (`unknown clause registry`). `vm.owner` and `live.app` do.
- The dashboard's first render takes about 5 s (it builds the model). A test that
  waits less reads the timeout as a failure; the console tests wait 30 s.
- A qualified call `alias/name` means that namespace's `name`, also when the
  namespace is not loaded yet (a demand-driven require) and `name` is a core name
  (`count`, `get`, `first`). `qualified_call_test` pins it with fixtures no other
  test loads; `qualified_core_name_test` fails on a new function that shares a core
  name.

## 7. Fresh worktrees do not boot in source mode

**Measured.** A new worktree of `main` fails to boot: `bl native build` itself
needs the `lazy_memo` NIF it is meant to produce. Copying the `.so` files from a
checkout with identical `native/` sources into `priv/native/` (gitignored) fixes
it. This is a bootstrap problem independent of this design, and it costs the
first hour of anyone's first worktree.

## 8. Things that are inherently racy

- **Two starts for one endpoint — measured: the second one wins, silently.**
  `vm.net/listen` runs `(File/rm sock-path)` *before* it binds. Calling it twice
  for the same root in one VM returned `{:ok …}` **both times**, left both accept
  loops alive, and the path now reaches the *second*. The first keeps running and
  is unreachable by name. The only guard is `client/start-foreground`'s probe,
  which is a check followed by a bind, not atomic.
  - Three simultaneous `bl realm start` for one root produced one warm VM (the
    probe happened to serialise them; the other two died loading modules while the
    first was compiling). Not proof the probe is sound — only that it held there.
  - **Fix before auto-start ships:** bind first and treat `eaddrinuse` as "someone
    else won"; or take `<base>.start` (already named in `vm.paths/endpoints`) with
    `O_EXCL`. Auto-start turns this from rare to routine.
  - **Shared VMs are not auto-started by default** (`commands.md`, "Who owns a
    VM"): a client attaches or exits 75. Only `:warm "start"` / `--warm` starts
    one, behind the `.starting` claim, in a scope named `bl-shared-<build>`: a
    second starter that slipped past the claim collides on the unit name and
    attaches to the first instead of binding over it.
- **`prune` against a VM that is starting.** Handled: a group is swept only when
  its socket accepts nobody **and** its meta names no live pid. *Tested.*
- **A pid reused between `rows` and `stop!`.** Handled by start ticks. *Tested.*
- **A VM that stops itself while `stop` is waiting.** The poll treats
  "no longer live" as success. *Tested.*

## 9. The console

- It is mounted on a **session** VM's HTTP server, so it lives and dies with that
  VM. If that VM is the one you stop, the page goes away. The target hosts it in
  the gateway.
- It polls nothing yet: it is a snapshot with a reload on action. Live updates
  need server-sent events or polling and a no-layout-shift diff.
- The page cannot tell you *why* a VM is using 7 GB. It shows the number.

## 10. Impeccable

**Measured.** `impeccable detect` on the new page: **0 findings**. On the old
dashboard it found 8 (7 warnings, 1 advisory). **Caveat:** the detector covers
61 rules and says itself that a clean scan is not a design review. Contrast was
computed separately (WCAG AA, both themes: lowest body-text ratio 6.48:1,
muted text on a tinted row). `detect` needs Node and a browser, so it can be an
optional check, never a hard gate in `bl test`.
