# Cold realm performance prototype

The prototype runs `--cold run`, `--cold eval`, and `--cold test` inside the same project realm used by a warm request. Each cold invocation starts its own VM. Enable the route with `BL_COLD_REALM_PROTOTYPE=1`. The benchmark supplies a private publication queue and starts its worker before timing the request.

| Stage | Prototype behavior |
| --- | --- |
| Resolve a deferred call | A claimed, lexically admitted project namespace can use a readiness-guarded call to its realm shim. Shared and shadowed providers continue to use ordinary resolution. |
| Evaluate a source unit | Capture the lowered value initializer while it compiles for the original evaluation. Publish only the supported subset of namespace declarations, plain function definitions, and distinct value definitions. Other forms use source evaluation. |
| Publish an artifact | Transfer a bounded plan to a separate worker via an atomic rename. The worker compiles plans with two concurrent jobs and writes directly into the cache's atomic staging directory. It does not boot the project or evaluate its plans. |
| Restore an artifact | Check the cache manifest, BEAM digest and provenance against the bytes in memory. Use those same bytes for the replay witness and code publication. Replay once inside the consuming realm. |

A reader that shares the benchmark queue can wait for an individual key already being published. The cold command can exit before the queue drains. A queue receipt and cache completion are separate milestones. The repository's regular warm launcher does not provision the cross-process worker for this prototype. The benchmark explicitly provisions it.

## Benchmark

Build one immutable SDK from the prototype branch with `scripts/prepare-checkout-sdk`. Then run the focused fixture and optionally an application command.

```sh
python3 prototypes/cold-realm/bench.py --sdk .bl/sdks/current-sdk --baseline-sdk /nix/store/BASELINE
python3 prototypes/cold-realm/bench.py --sdk .bl/sdks/current-sdk --baseline-sdk /nix/store/BASELINE \
  --project /path/to/backdesk-snapshot --timeout 600 -- -p src -p tests test tests/desk/staff_test.bl
```

The script uses a private runtime directory and AOT cache per variant. It records a fresh cold run, a first warm request issued immediately after cold exits, and a cold run with the cache populated. It measures publisher startup and completion separately from the command. A release baseline can publish during the warm request, so the baseline's repeat cold command sees the cache left by that request.

The fixture checks deferred loading, answers, initializer execution count, and one cache restore in each fresh consuming VM for every source unit.
