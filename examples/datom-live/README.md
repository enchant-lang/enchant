# See a query change

Run these commands from the checkout root with a matching native release.
The examples use synthetic data and need no accounts or API keys.

```sh
export PATH="$PWD/bin:$PATH"
ec run examples/datom-live/dashboard.ec
```

Open the printed loopback address. North starts with 13 points and South
with 3. Move the eight-point job and the totals become 5 and 11. Complete
it, move it again, then reopen it. Why does one move change neither bar?
The query excludes completed jobs. Under the chart, watch which answer
rows Datom withdraws and adds. Every click checks the result against a
fresh query. Stop with Ctrl+C. All local tabs share the same demo board.

## Follow a write all the way to an answer

Run each file independently. The replication examples use temporary
durable stores. The provider example uses local replies and simulated grants.

```sh
ec run examples/datom-live/atomic-write.ec
ec run examples/datom-live/attributes.ec
ec run examples/datom-live/repair.ec
ec run examples/datom-live/repair-budget.ec
ec run examples/datom-live/parallel-repair.ec
ec run examples/datom-live/shared-prefix.ec
ec run examples/datom-live/restore.ec
ec run examples/datom-live/compact-copy.ec
ec run examples/datom-live/rebuild.ec
ec run examples/datom-live/retention.ec
DATOM_ROTATIONS=1 ec run examples/datom-live/compact-copy.ec
ec run examples/datom-live/resume.ec
ec run examples/datom-live/rolling.ec
ec run examples/datom-live/grouped.ec
ec run examples/datom-live/two-offices.ec
ec run examples/datom-live/lost-reply.ec
ec run examples/datom-live/sealed-wal.ec
ec run examples/datom-live/group-commit.ec
DATOM_BACKLOG=5 ec run examples/datom-live/two-offices.ec
ec run examples/datom-live/sustained.ec
DATOM_TIMINGS=1 ec run examples/datom-live/sustained.ec
DATOM_TIMINGS=1 DATOM_QUEUED_RETRY=1 ec run examples/datom-live/sustained.ec
ec run examples/datom-live/point-reads.ec
ec run examples/datom-live/partitioned-query.ec
ec run examples/datom-live/query-crash.ec
ec run examples/datom-live/query-handoff.ec
ec run examples/datom-live/remember.ec
ec run examples/datom-live/subscription.ec
ec run examples/datom-live/midpage.ec
ec run examples/datom-live/mirror.ec
# Optional 16 paired reads of the same two changes over local sockets
DATOM_MIRROR_BENCH=1 ec run examples/datom-live/mirror.ec
ec run examples/datom-live/takeover.ec
ec run examples/datom-live/window.ec
ec run examples/datom-live/generation.ec
ec run examples/datom-live/separate-hosts.ec
ec run examples/datom-live/publication.ec
DATOM_CRASH=1 DATOM_WINDOWED=1 ec run examples/datom-live/publication.ec
ec run examples/datom-live/publication-cost.ec
DATOM_WINDOWED=1 ec run examples/datom-live/publication-cost.ec
DATOM_DELAY=1 ec run examples/datom-live/publication-cost.ec
ec run examples/datom-live/publication-window.ec
ec run examples/datom-live/switch-cost.ec
DATOM_QUORUM=1 ec run examples/datom-live/switch-cost.ec
ec run examples/datom-live/window-replay.ec
DATOM_ROTATIONS=1 ec run examples/datom-live/window-replay.ec
ec run examples/datom-live/confirmed-device.ec
# Optional, requires Vulkan
DATOM_GROUPED_GPU=1 ec run examples/datom-live/confirmed-device.ec
DATOM_GROUPED_GPU=1 ec run examples/datom-live/publication-window.ec
ec run examples/datom-live/session-chain.ec
ec run examples/datom-live/session-history.ec
ec run examples/datom-live/move-query.ec
# Requires Node and Chromium. Add DATOM_MOVE_GPU=1 for Vulkan on both sides.
ec run examples/datom-live/browser-move.ec
ec run examples/datom-live/dispatch.ec
DATOM_DISPATCH_CRASH=1 ec run examples/datom-live/dispatch.ec
DATOM_DISPATCH_ROLLING=1 ec run examples/datom-live/dispatch.ec
ec run examples/datom-live/gateways.ec
DATOM_GATEWAY_CONTROL=1 ec run examples/datom-live/gateways.ec
DATOM_GATEWAY_FAIL=1 ec run examples/datom-live/gateways.ec
DATOM_BROWSER_TEST=1 DATOM_GATEWAY_FAIL=1 ec run examples/datom-live/gateways.ec
# Withhold the supervisor's exit confirmation. Expect one interim clear.
DATOM_BROWSER_TEST=1 DATOM_GATEWAY_FAIL=1 DATOM_GATEWAY_UNCONFIRMED=1 ec run examples/datom-live/gateways.ec
# Use West's dedicated successor endpoint without a supervisor signal.
DATOM_BROWSER_TEST=1 DATOM_GATEWAY_FAIL=move ec run examples/datom-live/gateways.ec
# Compare a one-second display deadline with the normal view while West waits.
DATOM_GATEWAY_EXPIRY=1 DATOM_BROWSER_TEST=1 DATOM_GATEWAY_FAIL=move ec run examples/datom-live/gateways.ec
# Three KVM guests, pinned TLS and Chromium on the remote builder
nix build -j0 -L --no-link .#datom-peers
DATOM_BROWSER_TEST=1 DATOM_GATEWAY_FAIL=stall ec run examples/datom-live/gateways.ec
ec run examples/datom-live/disk-loss.ec
ec run examples/datom-live/readers.ec
ec run examples/datom-live/authorized-work.ec
DATOM_COUNTS=1 ec run examples/datom-live/authorized-work.ec
DATOM_COUNTS=1 DATOM_BROWSER_TEST=1 ec run examples/datom-live/authorized-work.ec
ec run examples/datom-live/evidence.ec
```

| Example | Try changing one assumption |
|---|---|
| [Atomic writes](atomic-write.ec) | Reject an invalid side operation, commit one valid batch and verify the counter and both indexes after reopen. |
| [Mixed durable traffic](mixed.ec) | Sync two changes per transaction, time both reads, check a pinned view and verify every score after reopening. |
| [Maintenance under updates](maintenance.ec) | Keep an old view through six checkpoints and two compactions. Check current and reopened scores and measure each foreground pause. Use `DATOM_ROUNDS=32` for 512 commits. |
| [Writes during compaction](online-maintenance.ec) | Launch a synced transaction as the copy starts. Time both tasks, check a pinned view and recover the final score. |
| [Log budget](budget.ec) | Force a synced write to drain a nearly full log. Compare bytes rewritten for one changed key with the original checkpoint. |
| [Attributes](attributes.ec) | Deliver an edit twice. Its contribution should still count once. Use a different globally unique nonce for independent contributions. |
| [Repair](repair.ec) | Leave one endpoint disconnected. Its own writes stay visible locally. The other peers can converge with each other. |
| [Repair budget](repair-budget.ec) | Measure exact byte limits across uneven edits. Refuse an oversized note and resume from the same cursor. |
| [Parallel repair](parallel-repair.ec) | Compare one and two workers on four timesheets. Watch how the commit order changes while the total stays at 15 hours. |
| [Shared prefix](shared-prefix.ec) | Rotate the source epoch. Compare a full replay with checking one boundary, then apply only the new edit. |
| [Restore a replica](restore.ec) | Restore an older logical copy under a new name. Edit both sides, interrupt repair and reopen after compaction. |
| [Compact a replica](compact-copy.ec) | Copy the latest cell states and every ordered edit into a fresh store. Reopen and deliver a delayed contribution twice. |
| [Rebuild in pages](rebuild.ec) | Restart after each page, keep the original writable and resume a saved change cursor on the replacement. Set `DATOM_LARGE_PAGES=1` to shrink oversized batches and replace five 112 KiB notes in one edit. |
| [Retire old changes](retention.ec) | Compare plain and packed checkpoints, resume two saved queries and recover a new reader by replaying offline edits. |
| [Resume](resume.ec) | Interrupt a page after one edit. A different history claiming the same identity must be refused after restart. |
| [Rolling](rolling.ec) | Try two copies in one domain, a directory rollback, a lost reply and withdrawal of every route. Recover the same request on two domains and hand reads to the replacement. |
| [Partitioned query](partitioned-query.ec) | Two offices edit assignments and a calendar offline. Restart a query, repair in different orders and move a live dashboard through conflict and resolution. |
| [Kill and restart a query](query-crash.ec) | Python 3 supervises two Enchant processes on Unix. Kill West before commit and after sync. East keeps writing. Replay both output logs and compare the edit sets after reopening. |
| [Grouped join](grouped.ec) | Stop the query worker, change one calendar and replay the two signed counts after reopening. Add more tasks for the same person and compare the number of join keys visited. |
| [Two offices](two-offices.ec) | Change task owners in East and calendars in West. Watch private counts diverge, repair while compacting and resume after restart. Set `DATOM_ROUNDS=8` for eight exchanges. |
| [Lost and stale replies](lost-reply.ec) | Deliver two edits over loopback TLS. Drop a reply, restart the sender, stall a writer, substitute an old receipt and kill the receiver. Requires Python 3, OpenSSL and Unix sockets. |
| [Sealed WAL](sealed-wal.ec) | Confirm three hours, lose a later unpublished group, reopen and retry. Set `DATOM_TIMINGS=1` to compare syncing each write with syncing every eight writes. |
| [Concurrent edit receipts](group-commit.ec) | Eight callers record assignments and calendars. Reopen in commit order and calculate availability with an incremental join. Compare the number of seals for ordinary, one-edit and eight-edit publication. |
| [Resume a lagging query](two-offices.ec) | Set `DATOM_BACKLOG=5` to stop both workers partway through different pages. After reopening, each finishes the requested version before applying newer edits. Use `32` for 64 total edits. |
| [Edit during repair](sustained.ec) | Both offices write and retry with adaptive pulls of three to eight records. Check local counts, reopen halfway behind, drain and compare durable IDs. Compare with `DATOM_REPAIR=fixed` (three) or `DATOM_REPAIR=wide` (eight). Use `DATOM_ROUNDS=64` on the builder for 256 edits. |
| [Measure writer waits](writer-time.ec) | Run `sustained.ec` with `DATOM_TIMINGS=1`. See first attempts and retries separately. Dispatch includes waiting and scheduling. Nested measurements overlap the phase totals. |
| [Read a batch of fields](point-reads.ec) | Compare page reads for the same calendar update and retry. A reader holding the older snapshot still sees the original availability. |
| [Remember a read](remember.ec) | Reopen a reader on a different replica. Reject a stale answer and carry proof of the prior read to a compact copy. Reopen with both old replicas offline. |
| [Query handoff](query-handoff.ec) | Confirm the same edit under two local IDs while only one query worker catches up. Carry a calendar update from another writer across the next move without showing the previous count. |
| [Subscription](subscription.ec) | Switch a private calendar count between workers with different histories. Retry the handoff and see two tasks move together when the calendar changes. |
| [Mid-page handoff](midpage.ec) | Move a query that stopped after two edits to a peer with three edits in reverse order. One repair commit proves all three positions. |
| [Mirror](mirror.ec) | Poll a second disk for its synced cursor. Watch the publisher withhold two changes, then resume from the mirror after shutdown. |
| [Takeover](takeover.ec) | Keep both publishers running. Reject the old publisher’s conflicting sample and recover its late appointment edit. |
| [Bounded history](window.ec) | Fill the output log while source edits continue. Replace a disconnected reader’s totals and continue from its new cursor. |
| [Recover a switch](generation.ec) | Lose the retirement reply, then recover with a different pair of directory voters. One voter alone refuses the read. |
| [Move to another host](separate-hosts.ec) | Close the source, reserve a matching copy, read its confirmed prefix, retire the source and publish the next change on the destination alone. |
| [Recover without a handoff](publication.ec) | Stop after a majority accepts the first output. With `DATOM_CRASH=1`, Python 3 kills both the publisher and witness, restarts the witness and launches a replacement with empty storage. Add `DATOM_WINDOWED=1` for bounded history. |
| [Publication cost](publication-cost.ec) | Compare local append and majority publication, then rebuild six identical outputs in one transaction from a different voter pair. Add `DATOM_DELAY=1` to compare batched reads with a simulated older voter at 10 ms per call. |
| [Bound voter storage](publication-window.ec) | Watch a two-row window wrap, compact the voter, replace stale dashboard totals and check CPU or Vulkan replay against the next chosen output. |
| [Switch cost](switch-cost.ec) | Measure preparation, completion and retry across six switches. Set `DATOM_QUORUM=1` to compare two votes on three local stores with a single directory. |
| [Recovery cost](window-replay.ec) | Compare 16 synced outputs with a snapshot and two remaining changes, including encoded bytes, WAL and checkpoint size. |
| [Confirmed device replay](confirmed-device.ec) | Keep the first result on CPU. Replay the rest of the confirmed batch on Vulkan and check the totals against the live query. |
| [Session chain](session-chain.ec) | Send the calendar change before the assignment. Watch the replacement reject it, repair one edit at a time, and wait for its query worker. |
| [Session history](session-history.ec) | Confirm seven increments, reopen both stores, confirm the eighth, and retry the first. Compare the serialized session record before and after. |
| [Browser round trip](browser-move.ec) | Send synthetic numeric join inputs to Chromium WASM, check the returned checkpoint, then resume on CPU or Vulkan. The browser sees unmatched rows too. Use only data approved for that browser. |
| [Move query](move-query.ec) | Repartition a live join, reject an old result with identical counts and apply the next edit. Set `DATOM_MOVE_GPU=1` to require Vulkan on the replacement. |
| [Offline dispatch](dispatch.ec) | Two writable offices reconcile assignments. Join the local workload to mock People and Calendar, refresh one slot and withdraw stale or unauthorized totals. |
| [Dispatch recovery](dispatch.ec) | Set `DATOM_DISPATCH_CRASH=1` on Unix with Python 3. Stop East after a fact commit and again after revocation. West accepts assignments during both outages. Renew the approval and check the new calendar result. |
| [Continuous dispatch reads](dispatch.ec) | Set `DATOM_DISPATCH_ROLLING=1` on Unix with Python 3. Keep one public sequence while replacing a query worker. The gateway handles new assignments and a calendar change until the replacement catches up. |
| [Replace a gateway](gateways.ec) | Two offices use repair receipts to cover the full assignment history. A witness coordinates disclosure. Each voter reuses two decision slots and retains the latest accepted head. A separate reader polls both offices and follows the new owner automatically. Set `DATOM_GATEWAY_FAIL=1` to kill East during a pending read. Set `DATOM_GATEWAY_FAIL=stall` to leave East alive with a stalled repair route. West detects missed rounds and requests a majority decision without a controller signal. Reopen East after withdrawal and check its stale approval. Requires Python 3 on Unix. Add `DATOM_BROWSER_TEST=1` for live IndexedDB checks with Node 22 and Chromium. |
| [Four dashboard views](readers.ec) | Share one computation within a grant and recheck every delivery. Delay one reader through a handoff and withdrawal. Use `DATOM_READERS_BENCH=1` to time separate and shared computations. |
| [Lose a store](disk-loss.ec) | Withhold new counts until another store has the inputs. Delete the temporary source, reopen the survivor and copy its merged history to a spare before promotion. |
| [Authorized work](authorized-work.ec) | Revoke one calendar grant during projection. Two tasks disappear together. Set `DATOM_COUNTS=1` to hand off a queued aggregate, fence the previous worker and revoke access before delivery. Set `DATOM_BROWSER_TEST=1` as well for Chromium. |
| [Evidence](evidence.ec) | Remove a policy binding. Even a valid integer proof cannot fill that gap. |

These examples use opt-in APIs. A successful local write, a replicated
receipt, a maintained result and permission to show it are four different
events. See the [implementation journal](../../research/connected-datom-consistency/journal/14-implementation.ec.org)
for tested bounds and host responsibilities.

## Run the tour

```sh
ec run examples/datom-live/tour.ec
```

Each example is a standalone Enchant program. Try these directly.

```sh
ec run examples/datom-live/handoff.ec
ec run examples/datom-live/connections.ec
ec run examples/datom-live/browser.ec
```

The checkout wrapper selects the matching native runtime. You can also
use `./bin/ec run` without changing your shell path.

| Name | What to look for |
|---|---|
| [query](query.ec) | A sampled plan, three joined patterns, a negative condition and grouped sums. The subscriber receives a basis hint and reads from the database. |
| [cache](cache.ec) | A build, a reused answer and a withdrawal. A reader refuses a minimum basis it cannot satisfy. |
| [connections](connections.ec) | Two tasks share an owner and a calendar. A one-call limit pauses the graph. Resume, reuse four receipts, invalidate one result, trace the old answer and revoke access. Watch eight hours of schedulable work appear and disappear from a local query. |
| [restart](restart.ec) | Close the durable store after an edit. Reopen the saved query and recover the missing retraction. |
| [handoff](handoff.ec) | Two writable stores disagree about a task. The replacement refuses an early read, keeps both edits, then publishes an explicit resolution. |
| [Hot key](hot-key.ec) | Change one task 192 times. Compare verified reads with full entity reads across deletion and recreation. Run `ec run examples/datom-live/hot-key.ec`. |
| [paths](paths.ec) | Remove one of two paths, introduce a cycle and break it. Compare each edit with recursive Datalog. |
| [workers](workers.ec) | Lose a partition, retry it and duplicate a reply. Compare three CPU workers with Vulkan when available. Reuse a lookup table across two batches. |
| [browser](browser.ec) | Restart a Web Worker offline. Observe conflict resolution, gap rejection and revocation in Chromium. Requires Node and Chromium. |
| [dashboard](dashboard.ec) | Try moving and completing a job in a local Enchant browser app. |

If the checkout has no built binary, use the remote builder and point
the wrapper at the resulting executable.

```sh
runtime=$(nix build -j0 --no-link --print-out-paths .#enchant)
export ENCHANT_NATIVE_BIN="$runtime/bin/enchant-native"
ec run examples/datom-live/tour.ec
```

## How handoff works

Each side can edit while disconnected. A read returns the IDs of all
current versions of one key. Keep those IDs with the session. A new
process must know those edits or refuse the read. An update describes
which versions it replaces. Concurrent versions remain in the private
store until a decision covers them. The query sees no disputed value.

The example simulates exchange between two stores in one process.
The [three-VM test](../../nix/datom-peers.nix) exercises actual process
replacement and the authenticated network protocol. Its
[two-office worker](office-peer.ec) shares the query and repair checks
with the local example. The VM controller keeps each requested prefix,
cuts power to West with two query edits processed and three remote edits
received, then verifies both offices after recovery. Run the smaller
version with `DATOM_BACKLOG=5 ec run examples/datom-live/two-offices.ec`.
See the [power-loss journal](../../research/connected-datom-consistency/journal/82-office-recovery.ec.org)
and the
[handoff journal](../../research/connected-datom-consistency/journal/11-multi-writer.ec.org)
for deployment limits.

The same VM suite runs [lost-reply.ec](lost-reply.ec) with a separate
outbox on each guest. East and West each write while disconnected.
West accepts East's edit and the test holds back the receipt. Both
guests lose power. West must already have ten hours when it reopens,
before East can retry. Both outboxes must drain after reconnection.
Run the suite on a KVM builder with
`nix build -j0 -L --no-link --print-out-paths .#datom-peers`.

## Use the APIs

The [gateway handoff](gateways.ec) prepares West's private availability
join before the vote. East can still serve during preparation. Compare
the same rehearsal with `DATOM_GATEWAY_CONTROL=1` to warm only the
provider cache and stage East's pending request separately.
See [the handoff measurements](../../research/connected-datom-consistency/journal/94-prepared-handoff.ec.org).

For a fresh durable database, pass `{:layout :paged-ranges :wal-mode :sealed}`
to `datom.store-durable/open` to publish an explicit recovery boundary.
Call `datom.store/sync!` before reporting durability. A successful close
also publishes pending writes. Recovery drops everything beyond that
boundary, even a complete unpublished record. Both offices and their
outboxes in `lost-reply.ec` use this mode. It adds a second sync per
published group. See [the format and upgrade notes](../../research/connected-datom-consistency/journal/92-sealed-wal.ec.org)
before enabling it on an existing store.

For a private replica using this format, try `:replica-group-size 1`
when opening the store to publish local ID reservations with the edit.
This was fastest in the guest test. Use `:replica-group-size 8` to let
concurrent `datom.replica.attributes/accept!` calls share publication.
Each caller still gets an independent receipt.
The number is an upper bound on successful new edits before a forced
sync. A single caller never waits for a group to fill. Only use local
IDs and change feeds externally after confirmation. See the
[concurrency measurements and failure cases](../../research/connected-datom-consistency/journal/93-group-commit.ec.org).

- [Replicated attributes](../../packages/datom/src/datom/replica/attributes.ec)
  accept a new edit with `accept!`. If a response is lost, keep the
  original envelope and pass it to `retry!`. Preparing a replacement
  can change the parents it observes. A confirmed duplicate produces
  an empty delta. When evidence is missing, the writer can accept the
  edit for the first time. The local routing adapter handles this for
  pending outbox entries. A receipt covers one store. The client still
  needs independent confirmations for its requested copy count.
  Compare the two timing commands above and look for `:retry` and
  `:queued`. The queued control always asks the writer.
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
  Rebuild the dimension when its mapping changes. With `:auto`, the
  reducer samples up to 256 edits to estimate how many distinct groups
  are touched. Wide, distributed updates can use Vulkan. A failed
  automatic dispatch retries on CPU. Use `:gpu` with `totals/execute`
  to require Vulkan. The movable join verifies device work by full CPU
  replay, so its automatic path runs the CPU reference once.
- The [browser worker](../../packages/datom/src/browser/projection-worker.js)
  stores a host-approved projection of up to 4,096 integer IDs with string
  values. Send one final value per changed ID, or null for removal. Use a
  new stream ID per authorization lifetime. Only the host can authorize
  edits. Same-origin code can read IndexedDB. Expiry suppresses reads.
  Revocation takes effect on delivery and leaves a tombstone. Restrict
  offline use to data whose policy permits this delay. The separate
  [count channel](../../docs/connectors/read-harness.md#send-approved-counts-to-a-browser)
  applies signed changes to up to 64 numeric slots. It rejects edits.
  Use [projectionView](../../packages/datom/src/browser/projection-view.mjs)
  to clear displayed counts or selections when their deadline passes
  while the next response is still pending.

For release checks run `scripts/qualify-datom --live` with a remote KVM
builder, a local GPU, Chromium and Node. This mode skips the terabyte
fixtures. See the [experiment journal](../../research/connected-datom-consistency/journal/10-live-queries.ec.org).

## Measure your own machine

```sh
# Compare individual and batched index edits in memory and verify all keys.
ec run examples/datom-live/tree-cost.ec
# Compare flat and partitioned safety checks, then isolate transducer cost.
ec run examples/datom-live/transducers.ec
ec run examples/datom-live/throughput.ec
ec run examples/datom-live/mixed.ec
ec run examples/datom-live/maintenance.ec
ec run examples/datom-live/online-maintenance.ec
ec run examples/datom-live/budget.ec
DATOM_COMMITS=128 DATOM_TRIALS=3 ec run examples/datom-live/mixed.ec
# Warm up with eight rows and print medians in microseconds. Use 9 for a longer run.
DATOM_TRIALS=3 ec run examples/datom-live/throughput.ec
# Run the larger matched workload. DATOM_ROWS also accepts 1536.
DATOM_ROWS=384 DATOM_TRIALS=3 ec run examples/datom-live/throughput.ec
# Use only for benchmarking prevalidated new facts.
DATOM_FRESH_ONLY=1 DATOM_ROWS=1536 DATOM_TRIALS=3 ec run examples/datom-live/throughput.ec
ec run examples/datom-live/placement.ec
# Compare many groups with the same number of updates to a few hot groups.
DATOM_PLACEMENT=wide ec run examples/datom-live/placement.ec
# Require Vulkan to apply the second grouped count change.
DATOM_GROUPED_GPU=1 ec run examples/datom-live/grouped.ec
```

Grouped starts the count on the CPU. Its second step uses the signed
changes from the reopened query. The Vulkan option requires a device
and compares the result against the durable query. The device receives
numeric slots and weights. This tiny move tests correctness across
targets. Automatic placement keeps it on the CPU.

Throughput writes 96 entities by default in one or six durable commits,
reopens the store and checks every field in a query outside the timers. The fresh path assumes validated
new facts. Use the checked path for ordinary edits. Placement times the
same signed changes on CPU and, where available, Vulkan. It prints
microseconds and checks every answer against a separate calculation.
See [the latest mixed workload against Fjall](../../research/connected-datom-consistency/journal/77-leaf-counts.ec.org),
[mixed synced updates and reads](../../research/connected-datom-consistency/journal/57-durable-mixed.ec.org),
[dense batch measurements](../../research/connected-datom-consistency/journal/36-dense-batches.ec.org),
[indexed writes at two sizes](../../research/connected-datom-consistency/journal/35-indexed-writes.ec.org),
the [384-row comparison](../../research/connected-datom-consistency/journal/34-wal-replay.ec.org)
and the [measurement journal](../../research/connected-datom-consistency/journal/15-performance.ec.org)
for the workload, resource limits and comparison with the legacy SDK.
