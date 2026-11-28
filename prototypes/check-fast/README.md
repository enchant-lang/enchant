# Check performance prototype

This branch combines `next/v2026.13` and `next/check-no-load`. Its reference
includes undefined-var, shadowed-call and unavailable-namespace diagnostics.
The check inspects required namespaces before analysis and refuses implicit
provider initialization during macro probing. The prototype runs in a private process
using the prepared SDK's providers and rules. Project-specific search paths,
runtime providers and mutable house rules belong to the normal project CLI.

Select the immutable release SDK when the checkout's current selection is
from an earlier branch. The reference uses that SDK as built. The overlay
installs this branch's changed compiler-library units once in the private
worker. It never rebuilds or changes the selected SDK.

```sh
sdk=$(readlink -f .claude/worktrees/check-no-load/.bl/sdks/current-sdk)
prototypes/check-fast/bl-check-deep --sdk "$sdk" --json priv/boot/anf.bl
prototypes/check-fast/bl-check-deep --sdk "$sdk" --overlay --json priv/boot/anf.bl
prototypes/check-fast/bl-check-deep --sdk "$sdk" --overlay --cached --json priv/boot/anf.bl
printf '%s\n' '["priv/boot/anf.bl"]' '["priv/lib/lsp.bl"]' |
  prototypes/check-fast/bl-check-deep --sdk "$sdk" --overlay --stream
```

The separately prepared candidate for this checkout is rooted at
`.bl/check-deep-optimized-sdk` and is the default when present. Run without
`--overlay` to measure normal startup. The benchmark checks every field, apart from temporary search-root
names in missing-provider messages.

```sh
python3 prototypes/check-fast/bench-deep.py --reference "$sdk" \
  --candidate .bl/check-deep-optimized-sdk
```

With no paths, a command scans the repository. The SQLite cache defaults to
`.bl/check-deep-prototype.sqlite3` in the caller's directory. Use `--cache` to
isolate a benchmark. Use `--verify-bytes` to rehash every source. `--cached`
returns available reports and lists files that still need analysis or
baseline comparison.

| Cost | What the prototype does |
|---|---|
| Repeated work during a proof fixpoint | Collect structural call and termination facts once per function. Keep complete summaries in the existing worklist and wake dependents only when return or footprint facts change. |
| Allocation during IR traversal | Use eager stacks for call and type-diagnostic walks, an integer counter for return-type fuel, a single clause fold, and one unpack of each invocation's argument chain per visit. |
| Repeated provider and declaration work | Give one check a declaration snapshot. Read contributor declaration tables once for the source resolver. Collect references and definitions together and skip reference and shadowed-call reporting in provider scans that need only exported definitions. |
| Setup and report preparation per file | Cross the lint loader only when an engine needs initialization. Compute named proof lists and source identities once where the same consumer previously rebuilt them. |
| Startup and batch overhead | Reuse one worker for successive requests, use the SDK's two bounded analysis slots, and send files in batches with one database commit per batch. Reuse the decoded baseline until its bytes change. |
| Reading and querying unchanged files | Match settled filesystem stamps before opening source files. Read and hash other files in parallel, fetch matching reports with batched queries, and write compact JSON. |
| Baseline updates | Retain diagnostic facts independently of verdicts. Apply the SDK's existing regression rule to retained facts when the baseline changes. |
| Failed analysis | Retain positioned reader errors and unavailable namespaces with the same source and immutable SDK provider context. Retry other analyzer failures. |

The next larger engine change is to share contextual compiler output between
the proof and undefined-var passes. They currently lower related source in
different environments. A shared lowering pass needs evidence that it
preserves declaration and macro scope, source locations, diagnostics, and
proof issuance. Exact-SDK builds can compile the prototype changes in advance
and avoid the development overlay's installation cost.

## Measurements on the release branch

The matching 16-file reports took 14.216 s in the release SDK and 5.134 s in
the prepared candidate after both workers had started. The sample includes
ANF, LSP, literate code, test sources, undefined and shadowed calls, an
unavailable namespace, and a reader error. Both SDKs replayed all 16 reports
from the already running workers in under 10 ms.

| Prepared candidate on this checkout | Wall time | Coverage |
|---|---:|---|
| Empty report cache | 716.596 s | All 2,944 sources reported |
| Normal repeat | 4.043 s | All 2,944 reported, 2,938 reused, six rechecked |
| Cache only, settled stamps | 0.670 s | 2,938 reports, six pending |
| Cache only, forced byte verification | 11.190 s | Identical 2,938 reports, six pending |

The first run includes SDK worker launch, filesystem scans and report output.
The full first and repeat runs returned 2,027 regressions against the same
baseline. The six reports skipped by cache-only replay contain compiler
failures. In a separate three-file fixture, a baseline change reused all
diagnostic facts and recomputed only their verdicts in 17 ms on a ready worker.

The full run's local database is available for repeat checks.

```sh
prototypes/check-fast/bl-check-deep --cache .bl/check-deep-optimized-full.sqlite3
```

The prepared SDK passed six focused test suites. The worklist suite has the
same long-source-chain footprint assertion failure on the release SDK and
the candidate.
