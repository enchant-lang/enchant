# Commands

Two nouns on the command line, one rule:

> **`bl realm` is about the project in front of you. `bl vm` is about the machine.**

Every flag below belongs to the shared argv table (`bl.cli/parse-argv`). A verb
that parses its own flags is one the dispatcher rejects as unknown before it
runs.

## `bl vm` — the machine

```
bl vm [ls] [--all] [--json]       the tree: VMs → realms → routes
bl vm show ID [--json]            one VM in full
bl vm ui [--open]                 the machine console
bl vm logs ID [--lines N] [--follow]   what a VM printed: its boot and its errors
bl vm start gateway [--foreground]   the gateway (systemd unit when installed)
bl vm stop ID… | gateway | --all [--force]   ask, then TERM; --force adds KILL
bl vm prune [--dry-run]           remove what dead VMs left behind
```

### `bl vm`

```
VM               ROLE     BUILD     UP      MEM    STATE
a238fa91-4821    warm     a238fa91  4h      212M   up
  blueprint  ui      http://blueprint.test/
  knowledger ui      http://knowledger.test/
gateway-3302     gateway  a238fa91  4h      18M    up
c7704-12         warm     277640b0  2d15h   7.0G   up (old)

! 2 name(s) are claimed, and nothing answers them
    → bl vm start gateway
```

| column | meaning |
|---|---|
| `VM` | `<build>-<pid>`: unique for the life of the VM |
| `ROLE` | `warm`, `gateway`, `job` |
| `STATE` | `up`, `up (old)` (started before the registry), `gone` (with `--all`) |
| `MEM` | resident **plus swapped**, read live |

`--all` adds records whose VM is gone, so you can see what `prune` would remove.
`--json` prints `{vms, attention}`; every row carries `realms` and `routes`.

### `bl vm show ID`

One VM in full: build, pid, uptime, memory, log path, and each realm with its
routes.

### `bl vm stop`

`ID` is any of: an id, a pid, a unique id prefix, a label, or a build that
exactly one VM runs. **Nothing guesses.** An ambiguous `ID` lists the candidates
and stops none.

| exit | meaning |
|---|---|
| 0 | stopped, or already gone |
| 1 | no match, ambiguous, refused, or still running (try `--force`) |

The ladder (ask → TERM → KILL) is described in
[`architecture.md`](architecture.md). `bl vm stop --all` never includes the VM
the command itself runs in.

### `bl vm prune`

Removes stale registry records and the endpoint files of VMs that accept
nobody. `--dry-run` lists and removes nothing.

## `bl realm` — the project

```
bl realm [show] [--json]            this project's VM, routes, address, status
bl realm open [NAME] [--open]       the address of a route (default: ui)
bl realm start [--foreground] [--idle SECONDS]   start this project's warm VM
bl realm stop                       stop it
bl realm members [--json]           what the realm owns: pid, role, how long
bl realm restart                    close the realm and open it again
```

The realm is found the way the warm VM finds it: the nearest `env.bl` (or tree
root) above the current directory, or the directory `--root DIR` names.

A project with its **own** VM has one realm, so `stop` stops that VM. A project
served by a **shared** VM (`:vm "shared"`, see [`README.md`](README.md)) has a
realm among others: `stop` closes only that realm, `restart` closes and reopens it,
and the VM and every other project in it keep running. `bl vm stop` ends the
process itself.

`members` shows the realm's furniture as well as its work. The code index owner
is listed under `index`; it does not keep an idle VM alive, a `serve` or a declared
schedule does.

## Global flags

These work on every command, before a literal `--`:

| flag | meaning |
|---|---|
| `--cold` | run in a fresh VM; never use a warm one |
| `--attach` | use the warm VM if one runs; never start one |
| `--warm` | use the warm VM, and start one (detached) if none runs |
| `--attach-timeout SECONDS` | a shared-VM client: wait this long for the shared VM (default 10), then exit 75 |
| `--root DIR` | the project (realm) the command belongs to; it never moves the cwd |
| `--idle SECONDS` | `realm start`: stop the VM after this long unused (default 28800; 0 never); any other command: the idle limit of a VM started for it (default 900) |
| `--log PATH` | `realm start`: where the VM writes what it prints |
| `--lines N`, `--follow` | `vm logs`: how much to show, and whether to keep going |

A project or `~/.config/bl/config.bl` can declare `:warm "off" \| "attach" \| "start" \| "require"`.
The order is flag, then the environment (`BL_WARM`, `BL_DAEMON`), then `env.bl`,
then config, then the built-in default. Warm is the preferred path; `--cold` is
the exception.

### The client owns its context

A command is the client's, whichever VM answers it. The request carries the
client's cwd, and every path the CLI interprets itself — the entry file of `run`,
`serve` and `watch`, `-p`/`--path`, `--code-path`, `--log`, `--out`, `--root` —
is made absolute against that cwd in one step (`bl.cli/in-context`) before any
verb runs, identically cold, in an own VM and in a shared one. `--root DIR` picks
the realm (the env.bl that binds, the VM that answers) and nothing else:

```
cd KIT && bl --share-vm --root DOC serve -p KIT serve.bl -- DOC
          → runs KIT/serve.bl, with DOC's project bound, in the shared VM
```

`test/bl/vm/client_context_test.bl` runs one argv in all three modes and asserts
the same resolution.

### Who owns a VM

A VM's lifetime is never a client's. Who starts one, by mode:

| the project | nothing declared | `:warm "attach"` | `:warm "start"` / `--warm` | `:warm "off"` / `--cold` |
|---|---|---|---|---|
| own VM, installed drop | start one for the command | use one if it runs, else cold | start one | cold |
| own VM, checkout | start one for the command | use one if it runs, else cold | start one | cold |
| shared VM | **attach, or wait and exit 75** | attach, or wait and exit 75 | start one, detached, then attach | cold |

- **A shared VM has an owner**: `bl --share-vm realm start --foreground --idle 0`
  run by a service manager (a `work serve` unit, a systemd service), or
  `bl --share-vm realm start` from a terminal. A client that finds none waits
  `--attach-timeout` seconds (`BL_ATTACH_TIMEOUT`; default 10) and then exits
  **75** with a message naming the owner command. It never runs the command in a
  VM of its own.
- **A VM the launcher starts is detached**: its own session (a terminal's Ctrl+C
  or hang-up does not reach it), re-parented away from the client, and, when the
  user's service manager is reachable, its own scope (`bl-shared-<build>.scope`
  for the shared VM; `bl-checkout-…`/`bl-vm-…` for own VMs), so stopping the
  client's unit does not stop it. Inside a service with no user service manager
  the launcher refuses to start one (it would die with that unit) and says so.
- **An implicit VM idles out after 15 minutes** (`IMPLICIT-IDLE-SECONDS`, 900),
  unless `--idle N` on the command, `:warm-idle N` in env.bl or the config, or
  `BL_DAEMON_IDLE_SECONDS` says otherwise. A VM someone started with `bl realm
  start` keeps the 8 h default (`--idle` overrides it; a service owner passes 0).

### Environment knobs

One table in the launcher (`ENV_KNOBS`, tooling/drop/src/transport.rs) turns each
knob into its flag before anything reads argv, so a knob and its flag cannot
differ; a flag on the command line wins. A retired or misspelt knob prints a
warning; none is silently ignored.

| variable | becomes |
|---|---|
| `BL_WARM=off\|attach\|start\|require` | `--cold` / `--attach` / `--warm` / `--warm-required` |
| `BL_DAEMON=off\|auto\|on` | `--cold` / `--warm` / `--warm` (the pre-v2026.9 spelling; `queue` is retired) |
| `BL_ATTACH_TIMEOUT=SECONDS` | `--attach-timeout SECONDS` |
| `BL_DAEMON_IDLE_SECONDS=SECONDS` | `--idle SECONDS` |
| `BL_DAEMON_ROOT`, `BL_DAEMON_READ_TIMEOUT` | nothing: a warning names what replaced them |

| exit | meaning |
|---|---|
| 75 | the command needed a shared VM and none answered within `--attach-timeout`; nothing ran |

Why `--cold` is still needed, and what would remove each reason:

| reason | structural fix |
|---|---|
| testing a packaged image itself, not a warm VM | none: this is the flag's purpose |

A client that disconnects (killed under `timeout`, stopped by systemd with
SIGTERM) cancels its command in the warm VM: the request's process is ended, and
what it started that it owns — a `serve`'s listener — stops with it and frees its
port. `test/scripts/thin_client.py` checks it for own and shared VMs.

## Planned, not built

| command | does |
|---|---|
| `bl vm restart ID` | stop, then start the same role on the same build |
| `bl vm top` | live terminal view of the same rows |

