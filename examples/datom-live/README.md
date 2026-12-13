# See a query change

Run these commands from the checkout root with a matching native release.
The examples use synthetic data and need no accounts or API keys.

```sh
scripts/datom-examples dashboard
```

Open the printed loopback address. North starts with 13 points and South
with 3. Move the eight-point job and the totals become 5 and 11. Complete
it, move it again, then reopen it. Why does one move change neither bar?
The query excludes completed jobs. Under the chart, watch which answer
rows Datom withdraws and adds. Every click checks the result against a
fresh query. Stop with Ctrl+C. All local tabs share the same demo board.

## Run the tour

```sh
scripts/datom-examples
```

Pick any example individually with `scripts/datom-examples NAME` or
`./bin/ec run examples/datom-live/NAME.ec`.

| Name | What to look for |
|---|---|
| [query](query.ec) | A sampled plan, three joined patterns, a negative condition and grouped sums. The subscriber receives a basis hint and reads from the database. |
| [cache](cache.ec) | A build, a reused answer and a withdrawal. A reader refuses a minimum basis it cannot satisfy. |
| [connections](connections.ec) | Two tasks share an owner and a calendar. A one-call limit pauses the graph. Resume, reuse four receipts, invalidate one result, trace the old answer and revoke access. Watch eight hours of schedulable work appear and disappear from a local query. |
| [restart](restart.ec) | Close the durable store after an edit. Reopen the saved query and recover the missing retraction. |
| [paths](paths.ec) | Remove one of two paths, introduce a cycle and break it. Compare each edit with recursive Datalog. |
| [workers](workers.ec) | Lose a partition, retry it and duplicate a reply. Compare three CPU workers with Vulkan when available. Reuse a lookup table across two batches. |
| [browser](browser.ec) | Restart a Web Worker offline. Observe conflict resolution, gap rejection and revocation in Chromium. Requires Node and Chromium. |
| [dashboard](dashboard.ec) | Try moving and completing a job in a local Enchant browser app. |

If the checkout has no built binary, use the remote builder and point
the wrapper at the resulting executable.

```sh
runtime=$(nix build -j0 --no-link --print-out-paths .#enchant)
export ENCHANT_NATIVE_BIN="$runtime/bin/enchant-native"
scripts/datom-examples
```

## Use the APIs

- [datom.live](../../packages/datom/src/datom/live.ec) maintains a relation
  from literal stored attributes, comparisons, joins, bound negative
  patterns, set projection and scalar aggregates. Use `:with` to distinguish
  equal values from different entities. Pass original transaction reports
  to `advance` for the cheapest update. `catch-up` can scan retained history
  of referenced attributes. `visited` counts resulting bindings examined,
  not physical index reads. An unsupported query fails explicitly.
- A view keeps the supporting bindings, including fields omitted from the
  output. Save small views in a private database with `live/schema`. Use a
  dedicated consumer process for subscriptions. Unlisten in `finally`.
  Rebuild views after excision, schema changes or history loss.
- [Connections](../../docs/connectors/read-harness.md) owns authority.
  Keep plans, observations, ticks and diagnostics in the trusted host.
  A deferred or failed tick releases no rows. Never let an app simulate
  the review actions or override the broker as the mock does.
- [Worker totals](../../packages/datom/src/datom/dbsp/totals.ec) use trusted
  partitions. The coordinator requires a complete set of matching replies.
  The token identifies work. Protect remote transport separately. GPU
  dispatch uses signed 32-bit amounts and a conservative overflow check.
  Rebuild the dimension when its mapping changes.
- The [browser worker](../../packages/datom/src/browser/projection-worker.js)
  stores a host-approved projection of up to 4,096 integer IDs with string
  values. Send one final value per changed ID, or null for removal. Use a
  new stream ID per authorization lifetime. Only the host can authorize
  edits. Same-origin code can read IndexedDB. Expiry suppresses reads.
  Revocation takes effect on delivery and leaves a tombstone. Restrict
  offline use to data whose policy permits this delay.

For release checks run `scripts/qualify-datom --live` with a remote KVM
builder, a local GPU, Chromium and Node. This mode skips the terabyte
fixtures. See the [experiment journal](../../research/connected-datom-consistency/journal/10-live-queries.ec.org).
