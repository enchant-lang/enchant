# Smell and the first command after an Enchant upgrade

[Post-merge roster](ROSTER.md)

**Implementation update.** The command is now `ec migrate`. It selects the installed build. A clean project preview supplies `ec migrate --commit PLAN`. Named targets and the longer acceptance syntax below are historical design examples.

December 2026 · Research proposal · Baseline `fbdc2576b` on `feat/native-smell-cutover`

## Abstract

A user updates Enchant and asks an agent to run a program. The program imports a namespace that has moved. The new runtime knows the replacement, yet the user sees a loader error. This is the best time to offer a repair. It is also a poor time to infer permission to change a checkout. The command might have come from an editor, a build hook, another agent, or a read-only job.

Ship **automatic discovery and an explicit, single-use action**. On the first affected command, show the agent what needs changing and how to review it. With authority to change the project, the agent can accept that exact plan, produce one local Git commit, and run the original command again. The next invocation should be uneventful. The same contract can survive many generations of migration rules.

The first release needs one trusted ruleset, one conservative Git path and a useful refusal. A general language for package migrations can wait. All launch behavior, plan identifiers and Git options below are proposals.

## 1. What happens today

Run [the baseline experiment](probe.py) with an absolute path to an installed cutover binary. It creates a disposable Git repository and an isolated home, commits a fixture, and checks the source bytes and Git revision at each end of a round trip.

```sh
python3 research/2612-smell-migrations/probe.py /path/to/bin/ec
```

The manifest declares `{:paths ["src"]}`. The only program is

```clojure
(ns example (:require [ec.fs :as fs]))
(assert (fs/exists? "env.ec"))
```

With the installed native `ec 0.60.41`, the first run failed to resolve `ec.fs`. The following commands are available today.

| Operation | Observation |
| --- | --- |
| `ec migrate --to native-v1 --check --json` | Exit 1, one changed file, no write |
| `ec migrate --to native-v1` | Preview available for review |
| `ec migrate --to native-v1 --apply --json` | One file rewritten, receipt returned |
| Repeat the check, then run the program | Zero changes, successful execution |
| `git status --short` | Modified `src/example.ec` and untracked `.enchant/`, same HEAD |
| `ec migrate --undo <receipt>` | Original bytes restored, one change again available |

The [source editor](../../enchant-native/src/source_tools.rs) calls its write operation `commit`. It checks the input bytes again, saves originals and hashes under `.enchant/edit-history`, and attempts rollback on ordinary write errors. Undo checks for subsequent edits. Git history is untouched. A process interruption can still leave a partial multi-file edit. An unignored history directory can expose old source to an indiscriminate Git add.

The CLI already has most of the editing machinery. Two details matter for automation. Exit 1 alone cannot distinguish pending work from a failed check. The existing JSON preview contains file contents. A launch notice should use a typed result from the planner and disclose only a small summary. Never forward the full preview to an editor log or MCP stream.

## 2. What a migration means

The [Smell rules](../../enchant-native/src/smell.rs) encode the meaning of a reference in its original namespace. Consider these examples from the cutover.

| Input | Intended result | Reason |
| --- | --- | --- |
| `loom.motif.entry.read` | `ui.patterns.input.read` | A project may skip intermediate releases |
| `ui.kit/button` | `ui.controls/styled-button` | The former kit supplied a styled control |
| `ui.controls/button` | Unchanged | A distinct control already has that name |
| `ec.datom` | `datom.wal` | Preserve the WAL API inside the independent Datom package |

A string substitution that first merges the namespaces loses the distinction between the two buttons. Resolve the original binding, including aliases and referred names, before choosing a destination. If a reference could denote either control, give its location and the competing interpretations. Keep the entire plan out of automatic commit mode until it is resolved. Preserve prose and examples outside eligible literate source blocks. A namespace migration never authorizes opening, rewriting or compacting a database.

The practical test is whether a second pass proposes zero edits and the application still exhibits the relevant behavior. Idempotence alone would also pass for a rule that silently chose the wrong button. Use behavioral fixtures for collisions, and reopen old WAL data, read historical values and continue transacting for Datom. A successful static plan cannot certify dynamically constructed symbols or arbitrary application behavior.

## 3. The interaction to ship

Install one check at the command dispatcher after parsing arguments and identifying the project, before loading project definitions, attaching an incompatible realm or executing application code. Resolve nested working directories to the same project root as the command. Respect explicit file targets. Use a bounded, data-only reader for discovery. Never evaluate a manifest to obtain permission or run a repository-supplied repair command.

An example future exchange follows. The identifier is abbreviated here.

```text
$ ec run src/example.ec
EC_MIGRATION_AVAILABLE  native-v1  1 file  0 unresolved
Review with ec migrate --to native-v1
Accept with ec migrate --to native-v1 --apply --commit --expect 7be3…
The program has not run.
```

The review command should show a diff, affected paths, rule explanations, blockers and the same full plan identifier. Acceptance is a single proposed CLI extension. The agent needs authority to commit and must review the plan before using it. Return the commit ID, changed paths, validation result and recovery instructions. The caller decides when to repeat the original command. Replaying a deploy or a transaction without the caller's knowledge is unsafe.

| Invocation | Proposed behavior |
| --- | --- |
| Affected project run, test, build or realm startup | Stop before execution with a distinct migration-required result and recovery action |
| Independent help, version, diagnostics, discovery and migration commands | Keep available even in a broken project. Offer advice only when project context is already known |
| JSON, editor and MCP clients | Preserve stdout framing. Supply a typed diagnostic through the supported channel, with a bounded stderr fallback for CLI clients |
| CI, Git hooks and noninteractive callers | No prompt or mutation. Report the same actionable failure for affected execution. Keep explicit `--check` usable |
| No project or no relevant edits | Continue normally, without a banner |
| Incomplete scan, ambiguous reference or unsupported layout | Explain the limitation and offer manual preview. Never describe an incomplete scan as clean |

A machine notice should carry a stable code, ruleset digest, counts, plan ID, whether execution started, and trusted argument arrays for review and acceptance. Omit acceptance when blocked. Never interpolate repository text into shell commands. A read-only client can ignore an advisory. An agent should never have to scrape a human error or sit at a hidden confirmation prompt.

## 4. How to recognize an upgrade

Several iterations used both the label `native-v1` and the binary version `0.60.41`. Recording either as “done” would strand projects after a rule correction. A developer can also switch to an old branch without changing the binary.

Give each shipped rule bundle an immutable content digest including parser and planner semantics. Use the friendly name for discovery. Bind a review to a canonical encoding of the following inputs.

- Worktree and project identity, base branch and HEAD, selected target and ruleset digest.
- Relevant manifest, lockfile and source selection, including the set of inspected paths.
- Each input hash, proposed output hash, file mode, rule decision and unresolved diagnostic.

Hash the encoding in stable path order. Recompute at acceptance. A plan ID detects drift. It grants no permissions. An edit, branch switch, different worktree or new rule bundle requires a fresh review.

Cache a successful scan outside the source tree per worktree, root, source scope, ruleset and clean Git tree. Reuse it only after checking for relevant index, worktree, configuration and newly introduced file changes. Invalidate on changed dependency resolution too. Dirty projects can reuse parsed content by hash, but still require coverage checks. If freshness cannot be proved, scan again. A marker in the repository or an mtime alone is insufficient.

Measure cold scanning and warm launch separately on a small script, this repository and a many-package checkout. Report p50 and p95 latency, files read and bytes parsed. Require zero source reparses on an unchanged warm hit. Keep global help independent of repository size. Never suppress a pending repair merely because another agent saw it.

## 5. One clean commit

Limit the first implementation to an ordinary clean Git worktree on a named branch with an existing commit. Keep the current explicit file workflow for other cases. Automatic acceptance must decline staged or unstaged changes, untracked files, ignored migration inputs, missing identity, unresolved Git operations, detached or unborn HEAD, nested repositories, submodules in scope, symlink escapes, unsupported filters and unexpected mode changes. Report the reason without stashing or cleaning anything.

The current walker accepts explicit paths or uses manifest paths with a working-directory fallback. It skips several generated and hidden directories. That convenience is too broad a basis for unattended writes. Require a proven project boundary and a complete set of eligible tracked regular files. Refuse overlapping ownership. Keep hooks, generated files, package caches and unrelated projects outside the plan.

1. **Reserve and recheck.** Acquire a per-worktree migration lock. Check for interrupted work first. Recompute eligibility, plan and base revision under the lock. A second agent must receive a stale-plan or already-completed result.
2. **Prepare recovery.** Store private backups and a durable journal outside the checkout, for example in a per-worktree Git administrative directory. Restrict directory and file permissions to the owner. Record the base, exact paths, modes, hashes and phase. Do not edit ignore rules to hide receipts.
3. **Validate candidate bytes.** Parse changed cells and rerun the planner against the candidate tree. Require zero residual edits and no ambiguity. Do not execute arbitrary project tests as an implicit side effect of discovering a migration.
4. **Apply and stage narrowly.** Recheck each preimage before replacing it. Prepare an isolated index based on the verified HEAD, stage only literal approved paths and compare the complete staged tree with the expected tree. Never use `git add .`. Recheck the real index and branch before committing.
5. **Commit through Git.** Honor identity, signing and normal hooks. Include the target, digest and plan ID in the message. Prevent recursive launch advice inside migration validation without granting write authority. Abort on hook failure or unexpected changes. Never push.
6. **Verify and report.** Check parent, committed tree and current branch. Reconcile the real index only if it still matches its captured baseline, then verify clean status and a zero-edit check. Return success only after all checks agree. A no-op creates no commit.

The migration lock coordinates Smell processes. Editors and Git hooks can still change files or refs. An isolated index alone cannot make Git and the filesystem atomic. Prototype the index handoff and inject races before advertising this feature. If commit safety cannot be established, ship an offer to preview and apply manually and keep automatic commit disabled.

### Recovery changes at the commit boundary

Before publication, restore only files still matching the recorded outputs. Preserve diverging edits, identify them by path and keep the recovery journal. After interruption, inspect HEAD and the journal before attempting another write. If a hook already created a commit or changed a ref, report what happened and stop. Never reset, stash, force checkout or issue a second commit to conceal an error.

After a verified commit, use `git revert <sha>` for an intentional rollback. A receipt-based undo of committed source would create a second uncommitted change. Retain only necessary recovery data and expire successful backups under an explicit retention policy. [AutoVCS](../autovcs/README.md) explores richer provenance and undo. The first release can operate with ordinary Git.

## 6. Release decision

At the investigation snapshot, published `origin/main` was `fef9213f2`, already an ancestor of the cutover. Local `main` was `eede1be06`. The feature branch had 54 unique commits and local main had two. A merge simulation found one conflict in `enchant-native/src/value.rs`. Recheck the refs immediately before integration.

**Bring both local changes onto the feature branch first.** Preserve the cutover's structural map and set ordering in `compare_terms`. Port the table-key regression from `eede1be06` through Smell, replacing `erlang/list_to_tuple` with `ec.lang.collections.tuple/from-list`. The migrated expression returned `[5 1 0 0]` on the candidate. Preserve the test even though the behavior is already present.

Bring in `8d0470b1d` too. The bytecode shortcut for `String/split` must require a string separator. Running main's regex regression on the installed candidate gave correct splits three times and unsplit strings on calls four through six. This affects running programs independently of migration. Rebuild and run the integration target explicitly.

```sh
cargo test --locked --manifest-path enchant-native/Cargo.toml --test language_regressions
```

Keep the native runtime, namespace hierarchy, public discovery, independent Datom package, WAL compatibility and explicit Smell commands together. Add the launch offer and guarded acceptance as a small follow-up on the branch before making the hard cutover the default. If integration and distribution can be separated, land the tested base earlier with automatic rollout held. If merging main immediately updates users, gate that merge on the launch path.

### Evidence required before default rollout

| Rehearsal on the installed build | Passing result |
| --- | --- |
| Both local-main regressions and normal release gates | Correct repeated regex splits and distinct table keys, including after compilation |
| Fresh old project from a nested directory, then repeat from root | Notice before execution, reviewed acceptance, exactly one commit, clean status, successful rerun and no second offer |
| Literate source, aliases, both buttons, ambiguous imports | Only intended cells and bindings change. Unresolved cases block acceptance |
| Old Datom WAL and continued writes | Historical reads survive and the next transaction succeeds without a storage conversion |
| Staged, dirty, ignored, nested, symlinked and non-Git cases | Useful refusal, original files and index preserved |
| Concurrent agents, edits after preview, branch switch and ruleset correction | Stale plans rejected, no duplicate commit or stale clean cache |
| Hook refusal, signing failure and interruption at every journal phase | Recoverable state, no lost edits, no false success |
| JSON, MCP, CI, editor, help and repeated warm commands | Protocols remain valid, no hidden prompt, no log of source contents, no unnecessary reparse |

Extend the existing [migration](../../test/scripts/smell_migration.sh), [WAL](../../test/scripts/datom_wal_upgrade.sh) and [namespace](../../test/scripts/public_namespaces.sh) rehearsals and run [release qualification](../../scripts/qualify-enchant). Keep the baseline probe pinned to the old behavior. Add a separate acceptance test for the new contract. The proposed launch and failure cases are outstanding.

## 7. What should wait

The long-term design must let a package describe how its public API evolves without letting installation execute arbitrary migration code. Start with immutable, reviewed data rules for namespace moves, member moves, argument changes with explicit preconditions, and diagnostics for manual choices. Identify the owning package, source compatibility range, destination, evidence fixtures and rule digest. Keep execution in a trusted planner.

For skipped releases, compose rules against original bindings and check that direct and intermediate upgrades agree. Reject cycles, divergent destinations and collisions. Test preserved comments, source spans and idempotence. Where a transformation loses information, recover from the recorded source or Git history. Do not assume an inverse rule exists. Defer persistent unattended consent until this model has a trusted authority outside the repository, revocation and a clear audit trail.

| Workstream | Boundary for this release | Later work |
| --- | --- | --- |
| Smell | Built-in native rules and one reviewed Git action | Package-owned rules, multi-version composition, standing consent, other VCS backends |
| Builds | Keep `ec.dev.build/package!` for `:enchant` and `:ecvm` and the Nix wrapper | Enchant-owned dependency graph, locks, package builds and release orchestration through Nix. Bidirectional Nix editing can evolve independently |
| Native extensions | Keep live native paths and optional ONNX support. Preserve `datom_fjall` for historical restore | Prove restore coverage before retiring Fjall per the [roster](../native-seed/ROSTER.md). Audit historical JSON, memoization, embedding, Nix and webview bridges individually |
| Compute | Preserve working embedding and similarity paths | Shared backend selection, model lifecycle and longer-lived workers |
| UI | Public `ui` entry point, catalog and distinct controls | Consolidate specialized controls after behavioral equivalence is demonstrated |
| Discovery | Grouped roots and explicit detailed listings | Shared public visibility metadata independent of directory layout |
| Tooling | Consistent upgrade diagnostics | Full REPL, CLI and MCP parity across discovery and editing |
| Datom | Independent package with distinct WAL semantics | Share storage infrastructure only after proving replay, checkpoint and historical-read compatibility |

The release criterion is observable from a user's checkout. A trusted agent can discover an upgrade before the old program fails, inspect its exact scope, commit only those changes and run the program again. A user who declines retains their original checkout. Both can understand what happened without learning how Enchant organizes its internals.
