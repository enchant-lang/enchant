# After the native cutover

[Design and experiments](README.md) · [Historical native extensions](../native-seed/ROSTER.md)

The first milestone is a second real upgrade. A project should be able to skip a release, ask §ec migrate§ what changed, and accept exactly one review. Keep that workflow stable while the underlying rules evolve.

## Pick up next

| ID | Work | Done when |
| --- | --- | --- |
| M01 | Collect upgrade fixtures | A pinned old installation creates a small app, a literate app and a WAL. The latest installed CLI upgrades each and reruns its behavior checks in CI. Logs contain counts and build IDs without source. |
| M02 | Measure launch cost | Publish cold and warm p50 and p95 for a script, an application and this checkout. Track reads, parses and cache invalidation on branch changes. Set a regression budget from those measurements. |
| M03 | Improve recovery | Add a read-only inspection command for interrupted journals. Exercise process termination during every write and Git hook phase, preserve intervening edits, and show exactly which files can be restored. |
| M04 | Reach editors and agents | Give MCP and REPL clients the same typed review and acceptance actions as the CLI. Verify clean protocol framing, explicit permission and no implicit replay of the original command. |

## Build on the evidence

| ID | Depends on | Work and acceptance test |
| --- | --- | --- |
| M05 | M01 | **Package migration rules.** Trial signed or bundled declarative moves from two owning packages. Resolve original aliases, report ambiguous references with spans and reject cycles. Direct and sequential upgrades must agree. |
| M06 | M03, M05 | **Optional unattended upgrades.** Define revocable user-level consent scoped to repositories and trusted publishers. Prove an untrusted checkout cannot grant itself permission, choose a different branch or add an unrelated change. |
| M07 | M02, M04 | **Public discovery.** Derive CLI, REPL and MCP listings from shared visibility metadata. Keep expert internals discoverable with explicit expansion and snapshot the default listings. |
| M08 | M01, M05 | **UI controls.** Compare behavior, styling, accessibility and event contracts before combining overlapping components. Keep styled and plain buttons distinct until equivalent and test both old call sites. |
| M09 | M01 | **Datom.** Prove checkpoint replay, valid-time reads, historical queries and continued writes before sharing storage infrastructure. Keep Datom independently installable. Retire §datom_fjall§ only after the native roster's historical restore gate passes. |
| M10 | Independent | **Compute.** Compare embedding and similarity rankings with the built-in fallback and ONNX worker. Define model selection, reload, memory bounds and worker lifetime before unifying the API. |
| M11 | Independent | **Enchant builds.** Extend §ec.dev.build§ from Enchant and ECVM to a third package. Resolve a locked dependency graph in Enchant, submit builds to Nix and compare clean rebuilds. Keep bidirectional Nix editing separate. |
| M12 | M09–M11 as applicable | **Extension retirement.** Audit JSON, memoization, embedding, Nix and webview bridges individually. Record last caller, replacement and restore or removal test in the native roster before deleting each bridge. |
| M13 | M03 | **Other version control systems.** Try the same review and recovery contract with [AutoVCS](../autovcs/README.md). Preserve explicit file-only migration for projects without Git. |

## Working agreement

Pick one ID and record the owner, evidence and resulting commit in its row. Keep the table open until the acceptance test runs on an installed build. Move finished entries below with the date and a link to the test. Revisit priorities after M01 through M04 and before introducing persistent consent.
