# Datom

See [the live query tour](../../examples/datom-live/README.ec.org) for maintained queries, browser projections and CPU or GPU execution.

For a busy join key, try `ec run examples/datom-live/count-product.ec`.
The [live planner](src/query/live.ec) recognizes the following shape
when both attributes are indexed longs and the store supports ordered pages.

```clojure
[:find (count ?job) :with ?slot
 :where [?job :job/desk 7] [?slot :slot/desk 7]]
```

`:with` keeps each combination distinct. The `:count-product` plan
stores two counts and reads at most 128 physical facts per page.
Pass each trusted transaction report to `advance` for an incremental
update. After a gap, `catch-up` checks committed attribute markers
and pages changed or uncertain sides. This path requires retained
history and computes counts only. Returning individual pairs needs a
different plan. Use `verify!` only on small reference fixtures.

If jobs and slots are split across independently writable stores, try
`ec run examples/datom-live/shard-count.ec`. Each store retains its own
facts. [datom.change.dbsp.product](src/change/dbsp/product.ec) combines
two cardinalities per source, then multiplies the sums so a job in
one office can match a slot in another. Reserve one stable origin for
each disjoint shard. Never register a mirror as an additional shard.
See [offline updates and recovery](../../docs/connectors/projection-relay.ec.org#sharded-products)
for membership, freshness and publication requirements.

When the same job can be edited in both offices, run
`ec run examples/datom-live/shared-desk.ec`. Use the same stable subject
IDs and causal register policy on both replicas. The
[`grouped/product-plan`](src/change/dbsp/grouped.ec) query consumes
repaired register changes. Each visible job contributes once, and a
conflicted assignment contributes nowhere until resolved. Each office
can keep writing while disconnected. See
[shared desks and publication](../../docs/connectors/projection-relay.ec.org#shared-desks)
for the read and handoff rules.

For private replicated data, start with [the runnable examples](../../examples/datom-live/README.ec.org#follow-a-write-all-the-way-to-an-answer).
Use `datom.replica.attributes` for opt-in merge rules, `datom.replica.repair`
for bounded catch-up and `datom.replica.routing` for a durable session
outbox. Use `datom.change.dbsp.movable` for sealed integer joins and grouped
multiplicity. Use `advance-counts` when only the number of matches matters
and declare every touched key in the initial totals. Use `advance-view` to
receive each signed pair change. Both consume the same ordered batches and
retain both input bags across checkpoints. Switching to pairs gives changes
from the next batch onward. Use `rows` for a complete current result.
The host owns membership, authentication and delivery.
Keep grants and provider credentials out of these stores.

For a restartable private count, use [datom.change.dbsp.counts](src/change/dbsp/counts.ec)
with a durable connection and `datom.replica.apply/schema`. Enroll one local
writer per copy with `handoff!`. Give `resume!` the token, ordered groups,
worker count and the last acknowledged pin. Use nil only for bootstrap.
Call `(:commit! replica)` with an ordered batch and target. Save the returned
pin outside this replica to detect rollback. Repeating the latest batch
after an uncertain reply is safe. Read `(:view replica)` for the local
private state or `(:pin replica)` for its current prefix.

For [private replication over pinned TLS](../../docs/connectors/projection-relay.ec.org#replicate-a-private-movable-join),
bind the endpoint to an approved head with `transfer/count-page-stream`.
Use `transfer/serve-count-page!` and `transfer/pull-count-page!` to
install up to eight batches per transaction. Each copy can choose
its own worker count. Separate writable input replicas must resolve their
edits into a common batch order before using this projection. A local
writer token conveys no cross-host publishing rights. Run the
[lost acknowledgement example](../../examples/datom-live/recover-counts.ec)
with `ec run examples/datom-live/recover-counts.ec`.

To bound count history per store, open a fresh directory with `counts/schema`
and enroll its local token. Call `counts/seed!` with nil expected descriptor
and payload to start at zero, or use an independently approved checkpoint.
The limit counts batches after the base. Start preparing the replacement
before the active window fills. A full window refuses the entire next page.
Existing stores using only `log/schema` retain their original behavior.

Run [count-window.ec](../../examples/datom-live/count-window.ec) with
`ec run examples/datom-live/count-window.ec` to follow three switches.
`counts/plan` works with the existing `datom.change.dbsp.generation`
directory. Drain old readers and retain any required recovery copies
before reclaiming the retired directory. See [checkpoint transfer](../../docs/connectors/projection-relay.ec.org#replace-a-count-window).

For independent publishers of small ordered batches, run
[`ec run examples/datom-live/quorum-counts.ec`](../../examples/datom-live/quorum-counts.ec).
The replacement rebuilds both input bags from two voters after losing
the first worker. Use `ballot/count-group` to cap replay, then
`publication/seed-counts!` on a fresh local cache and
`publication/count-worker` to catch up and propose edits.
All voters retain private data. See [quorum recovery and storage limits](../../docs/connectors/projection-relay.ec.org#vote-on-private-count-inputs).

Use `counts/layout` and `counts/partition-plan` to give each range of
join keys its own stream and recovery boundary. A trusted coordinator
can read selected keys together with `publication/read-partitions!`.
Use `publication/worker-router` to place ranges across eligible sites
and `publication/replace-partitions!` to reconcile complete inputs.
The combined result is checked against every chosen head. Individual
range writes can become visible separately.
For atomic visibility across ranges, give a fixed selection of up to
512 keys a separate `ballot/cut-group`. Publish it with
`publication/publish-cut!` and serve private readers through
[`publication/published-cut!`](../../docs/connectors/projection-relay.ec.org#publish-private-cut).
The previous complete result stays readable during range recovery
whenever an output majority is available. Recheck grants and freshness
before releasing any result.
Run [partitioned dispatch](../../examples/datom-live/partitioned-desk.ec)
with `ec run examples/datom-live/partitioned-desk.ec` to see the
[range and disclosure contracts](../../docs/connectors/projection-relay.ec.org#partition-private-counts)
on mock People and Calendar data.

For automatic catch-up run [supervised repair](../../examples/datom-live/supervised.ec)
with `ec run examples/datom-live/supervised.ec`. A lost worker starts again
from the committed cursor while the other office keeps serving. See
[running and draining workers](../../docs/connectors/read-harness.ec.org#supervised-recovery)
to run repair alongside grant recovery.

Choose one API per database directory.

| Import | Entry point | Use |
| --- | --- | --- |
| `[datom :as d]` | `d/connect` | Schema, transactions, queries and the configured Datom storage engine |
| `[datom.wal :as d]` | `d/open` | Existing standalone bitemporal logs backed by `ec.data.store` |

For indexed Datom stores, [check a copy before rollout](../../docs/datom-index-key-format.md#check-a-native-store-before-rollout).
See [native checkpoint layouts and recovery](../../docs/datom-range-layouts.ec.org) for incremental checkpoints.

The [atomic write example](../../examples/datom-live/atomic-write.ec) demonstrates
the lower-level index writer. Side operations require binary keys outside
the four index ranges and the format and allocator keys. Raw Store mutation
remains privileged. For application data use `datom/transact!`.

Adapters implementing this branch's optional `IndexedCounterBatch`
must implement `(-commit-indexed store build counter)`. After checking
the expected counter, call `(build encode-slot)` once, then commit the
returned operations with the increment under the exact stored-byte guard.
Upgrade the protocol, index writer and adapter together inside one process.
Independent processes can still read the same persisted format across
a rolling handoff.

## Carry a session across replicas

Run [the session example](../../examples/datom-live/session-chain.ec)
with `ec run examples/datom-live/session-chain.ec`. It uses a private
history created by `datom.replica.attributes/causal-plan`. Give each
independent writer its own stable session name and durable outbox. Keep
the policy, name, and copy count stable when reopening that session.

- Call `datom.replica.routing/stage-next!` with a client, an immutable
  source snapshot, a request nonce and the edits. Reuse the same nonce
  and payload on retry. Each session has its own nonce namespace.
- Call `deliver!` until the queue drains. When the predecessor is
  missing, repair the replacement replica before retrying. A confirmation
  means the configured number of distinct failure domains acknowledged
  that edit under one membership epoch.
- Use `read!` or `read-view!` to require the latest confirmation.
  Pass additional observed edit IDs explicitly. A predecessor orders
  delivery. The supplied snapshot determines which register or set
  contributions the new edit can supersede. Refresh it when one update
  should replace an earlier value.

An authenticated directory can withdraw every route with a higher
epoch and `:nodes []`. Reads return `:unavailable` and queued writes
remain pending. Reopen routing with a strictly newer epoch. Keep
directory lookup failures separate from explicit withdrawal. Upgrade
all routers before relying on this behavior. Older clients can honor
an existing empty pin but cannot record one themselves. See the
[rolling example](../../examples/datom-live/rolling.ec).

For automatic monotonic reads call `(track-reads! client)` before the
first read. This persists the setting in the outbox. Reopening the
same session resumes it. Attach `:repair-source [name epoch]` to each
directory node for moves across independent histories. This pair must
identify its authenticated repair source. Bump the directory epoch when
adding or changing the pair. Without a pair, require a common prefix.
A changed observation commits and syncs before the read returns.
A concurrent advance can cause `:unavailable`. Retry the read. A lost
reply can leave the session ahead of the caller. Keep any writer that
cannot enforce this guarantee off a tracked session. See the
[restart example](../../examples/datom-live/remember.ec).

For manual tracking, keep the last successful answer's `:through` for
this policy scope. Pass it to `(read! client extra prior via)` or
`(read-view! client extra project prior via)`. Use nil for `via` when
histories have a common prefix. For independent orders, supply the old
repair source `[name epoch]`. Its epoch can differ from the directory
epoch. A worker must cover the entire prior input even when the user
has made no writes. If no replica qualifies, keep the previous cut
and retry after repair. Serialize reads within this session, including
saving the cut across restarts. Counts can still decrease on new
retractions. See [query handoff](../../examples/datom-live/query-handoff.ec).

The confirmed dependency takes one edit ID. The pending queue remains
limited to 4,096 entries. The request ledger and source history are
retained for deterministic replay and grow with accepted work. Use
`ec run examples/datom-live/session-history.ec` to inspect the current
session record. Its byte count excludes the ledger, indexes and WAL.

Ordinary `plan` and `stage!` remain available for independent edits.
Externally prepared edits require globally unique nonces. The causal
format has a distinct policy digest. Use a fresh history and outbox,
or rehearse an additive copy privately with `audit/replay-copy!`
(up to 4,096 source edits). Changing the policy digest changes edit IDs.
Never substitute a migrated history's positions or edit hashes for
outstanding receipts from the old history.

For a small same-policy restore, run `ec run examples/datom-live/restore.ec`.
Keep a trusted source cut separately and check it before copying.
Use a dedicated store for one scope and a new replica identity.
`audit/compare-cut` checks the ordered history, per-edit signed changes,
hidden cell state and visible results. Same-policy replay preserves edit
IDs. It does not copy routing state, peer receipts or application outboxes.
Compacting physical storage preserves the logical history needed for repair.
See [the session journal](../../research/connected-datom-consistency/journal/17-session-chains.ec.org)
for the protocol, tests, rollout and limits.

When only the current cells and the entire replicated feed are required,
`audit/compact-copy!` builds a private replacement in a single transaction.
It accepts at most 4096 rows including the head, slots and cells, and
1 MiB summed over encoded input rows. The audit and indexes need
additional memory. Run `ec run examples/datom-live/compact-copy.ec`.

Keep the old generation for readers of local transaction history.
Retain it for rollback until the replacement has caught up through
repair, passed verification and been enrolled under a fresh identity.
An identical copy retry verifies the destination without writing.
Local transaction numbers, peer repair cursors and routing state stay
on the old store. The edit log still grows with every accepted edit.

A reader may have seen another peer's edits in a different order. While
the repaired source is still available, carry that reader's evidence to
the replacement. Use `repair/schema` on the destination and the same
trusted source snapshot and cut as the copy.

```clojure
(repair/carry-coverage! source policy cut
  (:observation (route/status reader)) replacement)
```

This verifies and syncs one proof per distinct remote cut. It leaves
the repair cursor alone. A view on the new replica must still reach
the certified input position. Keep the old reader path until the new
one passes the coverage check. See [the offline handoff](../../examples/datom-live/remember.ec).

### Continue a private count subscription after handoff

Run `ec run examples/datom-live/subscription.ec`. Two workers can have
the same page number while having seen different assignments. Keep the
consumer's cursor on a durable output stream that survives both workers.

1. Build a `datom.change.dbsp.grouped` query and a
   `datom.change.dbsp.subscription/plan` for that query, a dedicated output
   stream and the group names to track. The selection admits up to 256
   unique strings with a combined encoded size of at most 64 KiB.
2. Open the output store with `subscription/schema`. Use
   `datom.replica.apply/handoff!` to enroll a publisher or transfer
   ownership at an expected output position. Keep this log across moves.
3. Call `(subscription/advance! out token plan source view floor via)`.
   Supply the required edit IDs in `floor`. For common input order,
   pass nil for `via`. For an independent order, repair from the old
   source and pass its `[name epoch]`. The receiver must have recorded
   the exact previous input cut and its grouped view must include it.
   Repair records intermediate receipts for duplicate edits in the
   same transaction as the final cursor. See the [mid-page handoff](../../examples/datom-live/midpage.ec).
   Older receivers may have skipped intermediate receipts. When
   repairing with one, end the page at the intended cut.
   Call `subscription/ready!` with the active token and the
   proposed worker before moving ownership. It takes the same arguments
   as `advance!` and returns the expected output position for `handoff!`.
   If another publication wins, repeat the check. Without the required
   evidence, keep the old publisher available or rebuild a shadow copy.
4. Read `(subscription/next-change! out plan cursor)` starting at nil.
   Apply signed counts to the selected groups starting at zero and
   save the returned cursor in the same consumer transaction. An empty
   change still advances the cursor. A nil result means no page is ready.

The feed records the net change between sampled answers. It can
combine several worker updates into one output. It is private state.
Authorize disclosure separately and keep the output store durable.
Replacing its only disk would also lose its cursor history.

### Resume on a second disk

Run `ec run examples/datom-live/mirror.ec`. The demo uses separate local
stores. Put the mirror in an independent failure domain to cover host loss.

1. Enroll a dedicated mirror with the same plan and its own local
   `handoff!` token. Connect `datom.change.dbsp.transfer/serve-subscription!`
   and `pull-subscription!` over a private socket or authenticated relay
   bound to the plan ID. Count vectors and history digests are private.
2. Pull up to 64 outputs at a time. The mirror checks the entire page,
   rebuilds the changes and syncs each output before returning its cursor.
   A retry can resume from the last synced position.
3. Open a separate return channel with the relay roles reversed.
   Pin both certificates and use `(transfer/ack-stream plan owner epoch)`
   for its `--stream`. Use the importer name and epoch from trusted
   enrollment. Give the mirror its own private socket and call
   `(transfer/serve-ack! mirror token plan listener)` once per request.
4. On the publisher, call
   `(transfer/confirmed-change! out plan cursor owner epoch socket)`.
   It polls the mirror, verifies its cursor against the publisher's log
   and returns the next confirmed change. Nil means the two positions
   coincide. Treat transport errors, lag behind the consumer and
   mismatched history as failed reads. Retry without advancing the cursor.
   The lower-level `subscription/confirmed-change!` accepts a trusted
   receipt directly. Never let consumers supply receipts or endpoints.

For catch-up use
`(transfer/confirmed-changes! out plan cursor owner epoch socket limit)`.
One poll and one synced publisher snapshot return a vector of up to
`limit` consecutive changes (1–64). At the confirmed tip the vector is
empty. Save each cursor alongside its effect or apply the whole batch
and its final cursor in one transaction. Recheck disclosure before release.

Run `ec run examples/datom-live/takeover.ec` for a controlled transfer.
The host requires **every** confirmation in the old term to use the
designated mirror. Check the new worker with `subscription/ready!` on
that mirror. Rotate its importer with `log/handoff!` using the position
just checked. If the mirror advanced, check readiness again. An old
in-flight reply can only confirm a prefix retained by the new publisher.
Start a fresh mirror for the new term. Repair independent input edits
from the old writer, which may have computed a conflicting private tail.

This relies on one trusted membership decision and a retained mirror.
Fence the old publisher externally if any delivery can bypass that
mirror. Never pick a different confirmation peer during a partition
on the strength of a timeout alone. A lost reply is safe to retry,
and an unconfirmed output can be lost.

### Bound a subscription's history

Run `ec run examples/datom-live/window.ec`. For five paired recovery
trials run `ec run examples/datom-live/window-replay.ec`.

A state consumer can replace its entire answer at a verified cursor.
An event consumer needs every intervening change. Keep the older store
available for those readers or archive their history before retirement.

1. Open a dedicated **fresh** durable store with `subscription/schema`
   and enroll its local token with `log/handoff!`. Call
   `(subscription/seed! out token plan nil nil limit)` before serving.
   This persists a limit of 1 to 100,000,000 appended outputs. A store
   opened without seeding keeps the existing unbounded behavior.
2. Stage another store before the limit. Choose a base cursor backed
   by an independent mirror. Enroll the replacement under a distinct
   identity. At that cursor obtain
   `(subscription/snapshot! out plan (:position base))`. Install with
   `(subscription/seed! fresh new-token plan base snapshot limit)`.
   For remote bootstrap pin a separate relay to
   `(transfer/snapshot-stream plan)`, run `transfer/serve-snapshot!`
   and call `(transfer/pull-snapshot! fresh new-token plan base socket limit)`.
   The receiving host must know the expected cursor independently.
3. Copy the tail with ordinary subscription pages. Check agreement
   through the last published cursor, worker coverage and authority
   before switching routes. Keep the prior generation until the new
   route is durably established and old readers have drained. Use
   window-aware writers only. Old software cannot enforce the bound.
4. A read or pull before the retained base raises `:resnapshot-required`.
   A state consumer can explicitly request
   `(transfer/confirmed-replacement! out plan cursor owner epoch socket)`
   through the acknowledgement channel. Reauthorize disclosure, then
   replace all selected counts and the cursor atomically. Below the
   base, continuity depends on the trusted host's choice of generation.
   Never add the replacement as a delta or replay effects from it.

At `:window-full` the publisher must rotate. A page that would cross
the limit is refused before importing any row. Request a smaller page
or switch stores. Input edits can continue independently. Exact seed
retries return the original base even after the store has advanced.
Use `mirror-cursor!` for the current tip. The bound applies per store to
output positions. Budget disk space separately for overlapping stores,
indexes, backups, WAL and source history. The host decides which stores
are eligible and when it can delete a retired store.

### Recover an interrupted publisher switch

Run `ec run examples/datom-live/generation.ec` to lose the retirement
reply, reopen the stores and finish with a different voting pair.
Time six switches with `ec run examples/datom-live/switch-cost.ec` and
repeat with `DATOM_QUORUM=1 ec run examples/datom-live/switch-cost.ec`.
Both timing modes use local disks.

Use `datom.change.dbsp.generation` as `route`. Choose the directory at
provisioning. For one host use a dedicated durable connection with
`route/schema`. For a replicated directory use `datom.replica.ballot`
as `b` and provision three durable connections with `b/schema`.
For example, given open connections named west, central and east,

```clojure
(def voters (b/group "schedule" ["west" "central" "east"]))
(b/enroll! west voters "west")
(b/enroll! central voters "central")
(b/enroll! east voters "east")
(def directory
  (b/directory voters [(b/local west "west") (b/local central "central")
                       (b/local east "east")]))
```

Each voter keeps its own identity, promises and accepted decisions.
Keep all three names fixed even when supplying just two endpoints.
A single reachable voter returns `:no-quorum`. Retry after restoring
connectivity or backing off competing proposers. A timeout leaves the
outcome unknown. Even a read may finish a partial decision.

For remote voters, see [the three-guest test](../../nix/datom-peers.nix).
Pair `b/remote` and `b/serve!` through private sockets and the relay's
`--ballots` mode with pinned mutual TLS and `b/endpoint` as the stream.
Authorize only trusted coordinators. Never cache replies, clone or
roll back a voter, reuse a lost identity, or switch directory modes
on a running stream. Membership changes require a separate migration.

For a switch on one host, supply a map from trusted names to open output connections. Keep the directory and
the named stores at their original paths. Distinct paths do not establish
independent failure domains.

1. Before first use call `(route/start! directory plan name out token)`.
   Save the returned decision in trusted storage outside the directory's
   rollback domain when you need rollback detection.
2. For startup and after interruption call
   `(route/recover! directory plan stores saved-decision)`. Omit the
   final argument if no previous decision is available. A missing or
   mismatched saved revision yields `:directory-regressed`. A pending
   `prepare!` requires access to both stores. A completed switch needs
   only the active store.
3. To switch, copy the confirmed history to an enrolled candidate and
   keep spare output capacity. Call
   `(route/prepare! directory plan decision stores name shadow-token source view floor via)`
   with the destination worker's inputs, as for `subscription/ready!`.
   The result is a durable intent. Call `recover!` with that intent.
   Always use the returned `:active` member's `:name` and `:token`.
   If a store advanced before fencing, the old route can win.
   Discard that attempt's candidate and stage a fresh one.
4. Pin a private read with
   `(route/read! directory plan stores decision project)`. The callback
   receives one output connection. Keep it free of side effects and
   use confirmed reads where promised. Retry `:route-changed` with
   a fresh decision. Recheck disclosure before releasing the result.

Only this protocol should change the two fences during a switch.
Inspect `route/status!` for pending work. A lost reply or sync error
requires recovery. Never assume the previous owner is safe on timeout.
The directory records one initial entry and two entries per resolved
proposal. Protect it from rollback and gate its use with the host's
membership authority. Voting protects the routing decision.
Replicate output separately. Directory history currently grows with
the number of switches.

### Move an output between hosts

Run `ec run examples/datom-live/separate-hosts.ec`. Each stage opens
one host's output, worker state and voter. A third voter participates
in both majorities. Give the two outputs distinct, stable absolute
paths even on separate machines. Authenticate both hosts and bind each
name to exactly one durable store. Upgrade both coordinators before
using these stages. Keep the source prefix available until resolution.

1. On the source call `(route/offer! directory plan decision out destination)`.
   It records the precise cursor. Replicate the page through that cursor
   to a fresh candidate over an authenticated private channel. Pause
   publication for a predictable cut or allow late writes to win.
2. At the destination fetch the offer with `route/status!`. Call
   `(route/reserve! directory plan offer name out importer source view floor via)`.
   Persist the importer token before this step. Retry with that token if
   the local fence changed and the directory still shows the open offer.
   Only a matching prefix and a ready worker can complete the reservation.
3. On the source fetch the reservation and call
   `(route/retire! directory plan reservation out)`. If a later write
   won, the source stays active. Otherwise the old fence changes before
   the directory names the new publisher. Retry a lost reply by reading
   the directory and repeating retirement only for the same reservation.
4. The selected host calls `route/recover!` with its local store. Only
   publish with the returned active token. Discard a losing candidate.

`recover!` returns a `:handoff-pending` error during these stages. Use
`status!` to resume the relevant step. Before reservation the source can
call `(route/withdraw! directory plan offer)` and discard the candidate.
After reservation, losing the source before a final decision blocks new
publication. Never promote on timeout. The destination can still call
`(route/reserved-changes! directory plan reservation out after limit)`
to read the private prefix witnessed by both hosts. Recheck disclosure
before releasing any data. A reservation token never authorizes writes.

### Publish from any caught-up worker

Run `ec run examples/datom-live/publication.ec` to stop the first
worker after a successful vote and delete its temporary stores.
Run `ec run examples/datom-live/publication-cost.ec` to compare
a local append with majority publication on the same six input cuts.

Use `datom.change.dbsp.publication` as `pub` when losing the previous worker
must not block a new publisher. Provision the fixed three-voter
directory described above. Dedicate a new stream to the subscription
from its first output. Never mix generation decisions or direct
subscription appends into this stream. Each worker needs its own
fenced output cache, source replica and grouped view. The voter stores
now contain private count data. Authorize them accordingly.

1. Call `(pub/follow! directory plan out token 16)` on startup and
   after uncertain outcomes. Repeat while `:pending` is positive.
   A page covers at most 64 decisions. An empty worker can replay
   the whole history without the original publisher.
2. Call `(pub/publish! directory plan out token source view floor via)`
   to propose one output. Use the same edit floor and repair receipt
   as `subscription/advance!`. Two voters must accept the row before
   any worker appends it. The returned cursor identifies the chosen
   prefix. An unchanged sample returns its existing cursor.
3. On `:route-changed` or `:not-caught-up`, follow and recompute.
   On `:behind`, first advance the source replica and grouped view.
   A minority cannot publish. A timeout can leave a chosen row.
4. Use `(pub/changes! directory plan out token after limit)` for a
   private read through the locally applied, quorum-verified prefix.
   It may lag. Commit the consumer cursor with its own results and
   recheck disclosure before returning anything externally.

This path trades extra votes for independence from the old worker.
The encoded decision limit is 8192 bytes. By default voters retain
each decision indefinitely. Source replication remains necessary
for producing future results.

### Bound the voter history for a state consumer

Run `ec run examples/datom-live/publication-window.ec`. For the
six-output comparison, repeat the cost example with `DATOM_WINDOWED=1`.

When a dashboard can replace all its totals atomically, provision a
fresh `(b/window-group "desk" ["a" "b" "c"] 64)` instead of a full
group. The final argument is the number of recent outputs to retain.
Every member pins that choice at enrollment. Use full history for
generation directories and consumers that must process every event.
Never change the window in place.

If `pub/follow!` returns `:resnapshot-required`, enroll a fresh local
cache with its own token. Call `(pub/seed! directory plan fresh token 128)`.
Install the returned `:counts` and `:cursor` together. Resume reads at
that cursor. The final argument limits new appends to this cache.
Replace the cache again when it fills. Keep the original cache until
the new one has been verified. An empty voter stream has no snapshot.

Each stream uses at most the window size plus two live metadata keys
per voter. Protect the whole store including internal metadata. An EAV
export omits voting state. Never restore or clone a voter identity.
The WAL and old pages still need [checkpointing and compaction](../../docs/datom-range-layouts.ec.org#operate-the-store).
Reserve disk space for two generations and any readers pinning older
ones. This limit covers voter state per stream. Budget the source
history, views, output caches and stream count separately.

### Verify a dashboard update on CPU or Vulkan

Use `(pub/materialize! directory plan out token prior 16 :auto)`
after following the feed. Pass `nil` at position zero or supply the
previous result or `seed!` replacement. Keep the local snapshot at
that cursor available. The call validates the starting totals,
applies at most 16 signed changes together and verifies the result
against the chosen final row. An empty batch returns the prior
cursor and counts or `nil` at zero. A nonempty batch includes
`:target`. Save counts and cursor together only on success.

Choose `:cpu`, `:auto` or `:gpu` on a trusted host. Explicit GPU
execution requires Vulkan and safe signed 32-bit arithmetic. Automatic
placement keeps small and wide sums on the CPU. A device mismatch
raises `:incorrect-result`. Recheck authorization before disclosure.
To use the physical device path in the example run
`DATOM_GROUPED_GPU=1 ec run examples/datom-live/publication-window.ec`.

### What a confirmation covers

Run `ec run examples/datom-live/rolling.ec` to exercise a lost reply,
a transient directory rollback and a replacement catching up.

The host authenticates the directory and assigns each node a stable ID
and failure domain. Advance the epoch whenever replacing an identity,
even when reusing an address. A node must acknowledge the exact edit
only after durable acceptance. Put stores sharing a disk or host in the
same domain when protecting against loss of that disk or host.
`routing/local` rejects duplicate underlying store paths in one
membership. Separate paths alone cannot establish independence.

A newer valid directory sample fences earlier replies even if it
appears only once between dispatches. A rollback or a different
directory at the same epoch raises `:membership-regression`. Keep the
outbox intact and retry with the current directory. When membership
advances during delivery, `:pending` carries no obsolete confirmations.
Requests already sent may still land. Exact retries are safe.
These checks apply per session, and require a trustworthy directory
and a shared durable outbox for all handles of that session.

## Repair several peers concurrently

Run `ec run examples/datom-live/parallel-repair.ec` for a comparison
using four independent writers, local stores and simulated network waits.

```clojure
;; r is datom.replica.repair and a is datom.replica.attributes
(def tick (r/parallel-service target policy discover resolve-peer 16 65536 2))
(def sample (r/progress nil (tick (ec.core.time/monotonic-time :millisecond))))
(def changes (a/changes! target policy nil 16 65536))
```

Here each worker fetches up to 16 edits and 65,536 encoded bytes per
page. Choose 1 to 8 workers. The directory returns at most 64 distinct
`[name epoch]` vectors. The resolver must be safe for concurrent calls,
return the same handler while authorized and enforce transport deadlines.
Do not share a mutable request socket across workers.

A tick waits for all workers. Healthy peers can commit during another
peer's wait. Overlapping ticks on one service raise `:repair-in-progress`.
A lost worker leaves unresolved peers in retry with unknown lag.
Progress follows directory order. Parallel results omit `:changes`
because commits can interleave. Consume the destination log with
`changes!` and save its `:through` cursor together with the view.
The serial `service` retains per-peer deltas.

## Reconnect a replacement with a verified copy

Run `ec run examples/datom-live/shared-prefix.ec` to compare replay
and prefix verification. A new source epoch starts with its own cursor.

- Use `repair/round!` for independently ordered logs. Consecutive edits
  already present in the receiver's synced snapshot can advance the
  source cursor together. Each exact duplicate still returns an empty
  delta. A fresh edit commits separately with its own cursor.
- Use `(repair/align! target policy resolve-peer name epoch n budget)`
  when the first `n` edits are expected to match in the same order.
  Choose a positive local position beyond the saved source cursor.
  Budget for one encoded boundary edit. The authenticated source checks
  the preceding prefix. The receiver checks the returned edit, the
  resulting prefix and any prior cursor before advancing. No local
  change is emitted. Continue with `round!` while `:pending` is positive.

Alignment assumes intact append-only histories and a trusted handler.
It cannot verify a damaged copy or authenticate an endpoint. If the
proposed prefix differs, ordinary repair can still transfer edits from
the last pinned position. If that position itself diverges, investigate
the source before changing its epoch.

## Interrupted attribute repair

Run `ec run examples/datom-live/resume.ec` to see a partial page survive
restart. Each accepted edit advances the authenticated source cursor in
the same transaction. A duplicate from a second source advances that
source's cursor without duplicating the local change log. Resume with
the same identity and epoch. An honest source serving different history
at an accepted position returns `:diverged`. Investigate before authorizing
a new epoch. The prefix check cannot prove a remote party is truthful.

A round can fail after committing some edits. Consume
`datom.replica.attributes/changes!` from a saved local cursor for a
durable view. A successful round's `:changes` only covers that call.
When upgrading a receiver interrupted under the earlier protocol, let it
finish repair against the original trusted source before replacing that
source. Older commits cannot retroactively bind their missing cursors.

## Writable peers

Run `ec run examples/datom-live/handoff.ec` from the checkout root.
[datom.replica.concurrent](src/replica/concurrent.ec) supports
independent edits to the same private string fact on separate durable
Datom stores. Install its `schema` on each store. Keep the
`:concurrent` attributes reserved for the protocol.

1. Call `snapshot!` with the key and the session's last `:heads` vector.
   A lagging peer returns an exception with `:kind :behind`. Route the
   read to a caught-up peer or wait for replication.
2. Prepare an `edit` from that snapshot, a stable request name and a
   string value. Use nil for deletion. Retain that exact envelope for
   retries. Rebuilding from a new snapshot changes which edits it replaces.
3. Call `accept!` on a peer that has the parents. Success confirms local
   sync. To promise two copies, require confirmation on two independent
   stores before acknowledging the request. A missing reply is ambiguous.
4. Run `pull!` periodically in both directions and after reconnect.
   In one trusted host pass `(peer/fetcher! source key)` to the receiving
   peer. Across hosts use [datom.replica.exchange](src/replica/exchange.ec)
   with a scoped authenticated bridge.
5. Query `:concurrent/key` and `:concurrent/value` for uncontested values.
   A missing value can mean deletion, conflict or absence. Use `snapshot!`
   to distinguish them. Resolve a conflict by editing the complete snapshot.

Use the [handoff journal](../../research/connected-datom-consistency/journal/11-multi-writer.ec.org)
for limits, failure semantics and test evidence. Direct Datom transactions
remain local. Keep grant changes and irreversible provider commands on
their coordinated paths.

## Upgrade an existing ec.datom application

Run `ec migrate --to native-v1` to preview the import change, then add
`--apply` to write it. Keep your directory, transaction IDs and valid-time
bounds. Reopening the log needs no data conversion. The old connection and
database value tags remain intact for callers that inspect them.

```clojure
(ns inventory (:require [datom.wal :as d]))

(let [conn (d/open "inventory-log")]
  (try
    (d/transact! conn [[:db/add :item :price 10]])
    (d/entity (d/db conn) :item)
    (finally (d/close conn))))
```

The two APIs have different database formats. Keep existing Datom and Fjall
directories with their original backends. To rehearse the standalone upgrade,
run `bash tests/scripts/datom_wal_upgrade.sh OLD_PREFIX NEW_PREFIX` from the
checkout. It writes a fresh database with the old package, checks historical
reads with both packages, and appends a transaction with the new one.

## Durable ingestion

Use `d/transact!` for ordinary writes and provider updates. For a
prevalidated import with known-new integer IDs, `d/load-facts!` skips
schema validation and existing-value lookups. Reusing an ID can leave
multiple current values on a cardinality-one attribute. Keep retries of
uncertain writes out of this path until you have reconciled the outcome.

On the direct native durable store, an unguarded fresh load commits the
transaction counter, facts, indexes and projection marks in one synced
WAL frame. A competing reservation rejects the proposed transaction with
`:counter-changed`. After a sync error, reopen the store and check what
survived. Wrapped stores and guarded transactions can reserve IDs separately.
Use `store/sync!` at a durability boundary for portable code.

A local sync says nothing about another machine. Each replica owns its
own directory. For a two-copy acknowledgement, wait for both durable
receipts before reporting success. See the
[measurement journal](../../research/connected-datom-consistency/journal/15-performance.ec.org)
for the tested failure cases and benchmark scope.

## Local IDs at scale

Prefer tempids and unique application attributes for new records. Entity
IDs are local to each replica. Use the edit hash when carrying a session
between replicas. Use `:db/current-tx` to annotate a transaction.

An automatic entity reservation reaching 1,000,000 now moves the entire
batch to the range starting at 2⁵². This keeps the transaction interval
separate. Explicit IDs can still collide with later allocations. The
writer checks for prior owners and rejects same-batch conflicts.

**Before upgrading an existing large store**, check its allocation history
on a copy. An entity counter in the transaction interval stops writes with
`:overlapping-id-space`. An earlier writer may already have combined two
entities. Preserve the original and investigate before resuming writes.
Upgrade every writer before crossing the boundary. See the
[ID allocation journal](../../research/connected-datom-consistency/journal/16-id-space.ec.org)
for the reproduction and rollout limits.
