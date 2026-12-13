# Historical worktree integration

The native branch started at `5a16ae5df` and includes upstream `fef9213f2`.
The active editor, API broker, runtime and Datom fixes are part of its ancestry.
ECVM lease management arrived in `a300a6dd9` and was migrated in `6e128516e`.

The older worktrees use a different history. For example, comparing `1ebc80407`
with `96690cb44` shows 22,428 removed research files and no changes outside
`research/`. Importing the old graph would bring these objects back into the
branch's history. The integrations below preserve current paths and take only
the applicable changes. A historical tip can therefore appear unmerged in Git
even after its implementation has been incorporated.

| Historical tip | Evidence and decision |
| --- | --- |
| `proto/ecinit` · `1ebc80407` | The tree outside research matches `96690cb44` exactly. Keep the newer ECInit and ECVM code. |
| Detached Dev Pin SDK · `b14a3c929` | The four paths changed by the tip match `2f2728aee` byte for byte. Keep the later pin batching from `a7f929e74`. |
| `fix/realm-lazy-request` · `68028363d` | This commit changes only the retired `priv/host/loader.bl` and a VM manager test. Its platform module loading mechanism no longer exists. No loader code was imported. |
| `worktree-loom-style-dossier` · `656be74ed` | Main already integrated the component library in `453a4d2e1` and portable UI in `da78f7fce`. Commit `bc8c6a7cc` adds Live fault recovery and event handling while retaining tracked Datom subscriptions. The old deprecation of `loom.parts` would conflict with Studio, Connections and current UI hosts. |
| `prototype/editable-projections` · `0b56e936b` | The [editor provenance](../../priv/lib/live/edit/PROVENANCE.md) records the earlier import. The newer editor owns the maintained implementation. Commit `fe7bf57db` carries the missing headless browser backend. The prototype's deployment scripts, test captures, alternative editor assets and separate Org codec remain historical. |
| `next/v2026.13` · `108dc73c8` | Commits `37ee122dc`, `558fa3fd3`, `93cde1745` and `25e50e96c` carry schema identity, offline duplicate handling, payload validation, analysis and library fixes. Shared VM transport, loader, release tooling and diagnostics tied to the old compiler were excluded. |

This is a selective port. Historical research, deployment evidence, VM-specific
tests and experimental branches are still available in their original Git
histories. No historical worktree was deleted. Local edits in other checkouts
are outside the commit comparisons.

## Reproduce the comparisons

Run from the native worktree. The first two checks should produce no diff.
The final two commands show the scope of the two UI imports.

```sh
git diff --exit-code 1ebc80407 96690cb44 -- . ':!research'
git diff --exit-code b14a3c929 2f2728aee -- priv/lib/live/dev_pin.bl priv/lib/live/dev_pin.css priv/lib/live/dev_pin.js priv/std/bl/env.bl.md
git diff --stat 656be74ed 453a4d2e1 -- priv/lib/loom
git diff --stat 0b56e936b 8464104e2 -- priv/lib/live/edit
```

See [Loom](../../packages/loom/README.md) for UI ownership and
[native engines](../../native/README.md) for optional extension consumers.
