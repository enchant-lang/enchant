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

## Results

Backdesk snapshot `4e9a019a`, `tests/desk/staff_test.bl`, shared prebuilt browser assets and independent AOT caches.

| Run | Release SDK | Prototype SDK |
| --- | ---: | ---: |
| Cold VM, empty AOT cache | 268.349 s | 228.179 s |
| Fresh warm VM immediately after cold | 237.426 s | 127.302 s |
| Cold VM, populated AOT cache | 105.150 s | 120.603 s |

All six runs passed 175 assertions. The candidate publisher stored 222 units, dropped zero, and reported completion 0.041 s after the cold process exited. The fixture separately suspended the publisher until after cold exit, then restored both queued units in the next VM. A deferred-link probe confirmed the compiler emitted a readiness guard followed by a direct call to the realm shim while the provider was still unloaded.

The fresh warm VM restored 222 units and evaluated four after the cache lookup. The release fresh warm VM evaluated 226. The populated-cache cold regression coincides with 13.5 s of aggregate dependency-key traversal and 31.2 s of aggregate replay initialization in the candidate. Phase counters can nest, so their totals are not a wall-time breakdown.

The focused fixture went from two expansions of its nested project macro to one on the first invocation and zero on restore. Its initializer ran once in each consuming realm. The small fixture still pays additional startup in the cold realm, and the Backdesk populated-cache result favors the release path. These results favor keeping the prototype opt-in.
