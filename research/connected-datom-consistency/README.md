# When may Enchant publish an answer?

## Concurrency, incremental computation and consistency for connected Datom

Research monograph · 13 December 2026 · Enchant at `f393de101` · Design proposal and reproducible experiments

Start with the [six milestones](journal/13-six-milestones.ec.org), the
[implementation and measured limits](journal/14-implementation.ec.org),
the [native, Fjall and device measurements](journal/15-performance.ec.org)
and the [runnable examples](../../examples/datom-live/README.md).
The [PR 73 journal](../formal-logic/pr73-admission.ec.org) records how
the verifier decides which claims it can check.

Follow the later work on [membership](journal/18-membership-fences.ec.org),
[parallel repair](journal/19-parallel-repair.ec.org), [shared histories](journal/20-shared-prefix.ec.org),
[worker handoff](journal/21-query-subscriptions.ec.org),
[output mirrors](journal/22-output-mirrors.ec.org),
[confirmed delivery](journal/23-mirror-confirmation.ec.org),
[bounded history](journal/24-bounded-history.ec.org),
[durable publisher switches](journal/25-generation-switch.ec.org),
[recovering decisions by majority](journal/26-directory-votes.ec.org),
[separate publication hosts](journal/27-separate-hosts.ec.org),
[majority publication](journal/28-majority-publication.ec.org),
[bounded voter storage](journal/29-voter-windows.ec.org),
[verified device replay](journal/30-verified-replay.ec.org),
[authorized browser counts](journal/31-browser-counts.ec.org),
[batched voter reads](journal/32-batched-history.ec.org),
[atomic follower replay](journal/33-atomic-replay.ec.org),
[WAL replay](journal/34-wal-replay.ec.org),
[indexed writes and the larger Fjall comparison](journal/35-indexed-writes.ec.org),
[dense batches and durable comparisons](journal/36-dense-batches.ec.org),
[monotonic reads across a move](journal/37-monotonic-reads.ec.org),
[durable observations and transducers](journal/38-tracked-reads-and-transducers.ec.org),
[guarding physical index keys](journal/39-physical-keys.ec.org),
[ordered scalar keys and a fresh Fjall comparison](journal/40-scalar-keys.ec.org),
[restoring an independent replica](journal/41-restore.ec.org),
[compacting replica state](journal/42-compact-copy.ec.org),
[withdrawing every route](journal/43-empty-directory.ec.org),
[retiring disclosure channels](journal/44-disclosure.ec.org),
[recovering queued TLS writes](journal/45-causal-recovery.ec.org),
[carrying read evidence across compaction](journal/46-carry-coverage.ec.org),
[continuous reads during replacement](journal/47-continuous-reader.ec.org),
[reading a frequently changed key](journal/48-hot-key.ec.org),
[a restartable replica rebuild](journal/49-paged-rebuild.ec.org),
[retiring acknowledged changes](journal/50-retire-changes.ec.org),
[stopping repair reads at the byte budget](journal/51-repair-budget.ec.org),
[mixed durable traffic and entity caching](journal/52-mixed.ec.org),
[checking queued results at delivery](journal/53-queued-disclosure.ec.org),
[shrinking rebuild pages automatically](journal/54-adaptive-rebuild.ec.org),
[replaying wide register edits](journal/55-register-replay.ec.org),
[seeking over entity history](journal/56-entity-seeks.ec.org),
[comparing synced updates with Fjall](journal/57-durable-mixed.ec.org),
[following a query through a partition](journal/58-partitioned-query.ec.org),
[recovering a query across two process deaths](journal/59-query-crash.ec.org),
[rejecting stale device results with equal counts](journal/60-movable-cut.ec.org),
[resuming a browser checkpoint on Vulkan](journal/61-browser-round-trip.ec.org),
[packing retained edit envelopes](journal/62-packed-edits.ec.org),
[joining offline assignments to provider availability](journal/63-offline-dispatch.ec.org),
[recovering dispatch across revocation](journal/64-dispatch-recovery.ec.org),
[serving dispatch reads during worker replacement](journal/65-rolling-dispatch.ec.org),
[coordinating gateway ownership](journal/66-gateway-ownership.ec.org),
[power loss between gateways](journal/67-gateway-guests.ec.org),
[protecting a full assignment history](journal/68-gateway-coverage.ec.org),
[confirming independent assignment copies](journal/69-confirmed-copies.ec.org),
[bounding gateway voter state](journal/70-gateway-window.ec.org),
[following a gateway change from a live reader](journal/71-count-reader.ec.org),
[promoting after missed repair rounds](journal/72-standby.ec.org),
[applying live handoffs in Chromium](journal/73-browser-handoff.ec.org),
[measuring gateway recovery phases](journal/74-recovery-time.ec.org),
[draining a live owner](journal/75-live-drain.ec.org),
[sharing a projection across readers](journal/76-shared-readers.ec.org),
[measuring lookup work against Fjall](journal/77-leaf-counts.ec.org),
[measuring repeated maintenance](journal/78-maintenance.ec.org),
[allowing writes during compaction](journal/79-online-maintenance.ec.org),
[limiting repeat writes after a checkpoint](journal/80-checkpoint-tail.ec.org),
[resuming a query at an exact version](journal/81-pinned-catchup.ec.org),
[recovering a query across a VM power cut](journal/82-office-recovery.ec.org),
[measuring CPU and Vulkan placement](journal/83-placement.ec.org),
[editing during repair](journal/84-sustained.ec.org),
[sizing pulls from a durable peer cursor](journal/85-repair-budget.ec.org),
[copying unchanged rows together at checkpoint](journal/86-page-spans.ec.org),
[sharing page reads within a transaction](journal/87-point-reads.ec.org),
[measuring writer waits and encoding index values once](journal/88-writer-time.ec.org),
[confirming durable retries while a writer is busy](journal/89-retry-receipts.ec.org),
[delivering a durable outbox over TLS](journal/90-lost-reply.ec.org),
[losing both guests before confirmation](journal/91-two-outboxes.ec.org),
[recovering a published WAL prefix](journal/92-sealed-wal.ec.org) and
[sharing durable publication across callers](journal/93-group-commit.ec.org),
[preparing a standby's private join before ownership changes](journal/94-prepared-handoff.ec.org),
[sharing a probe deadline across peer addresses](journal/95-peer-deadline.ec.org),
[following a confirmed gateway exit in Chromium](journal/96-confirmed-exit.ec.org),
[following the next quorum decision without a supervisor signal](journal/97-successor.ec.org),
[following a guest power cut over TLS in Chromium](journal/98-network-reader.ec.org) and
[expiring displayed counts during a silent handoff](journal/99-quiet-expiry.ec.org).

**[Datom and Enchant Connections journal](journal/01-datom-and-connections.ec.org)** covers both tracks, the shared acceptance tests and a runnable observation history probe.

[Cross-provider reads and DBSP](journal/02-dependent-reads.ec.org) follows a contact preference into Calendar, tests revocation and measures join fan-out.

[Production qualification](journal/03-production-qualification.ec.org) records failure injection, credential renewal, device tests and the range layout.

[Storage integrity and import profiling](journal/04-storage-integrity.ec.org) covers signed values, ownership, independent byte tests and checking a copy before upgrade.

[Paged checkpoints and recovery](journal/05-paged-directory.ec.org) measures scattered changes, restore and directory scale.

[Publisher recovery](journal/06-publisher-recovery.ec.org) follows a reviewed tick through ownership transfer, cluster replay, VM shutdown and a full guest disk.

[Comparing follower histories](journal/07-follower-histories.ec.org) tests equal positions with divergent histories and authenticated delivery across two guests.

[Live transfer](journal/08-live-transfer.ec.org) connects a running writer to a follower through pinned TLS and rehearses key rotation and crash recovery.

[Provider response boundaries](journal/09-provider-boundaries.ec.org) traces incomplete replies from the socket to the observation cache and gives the split qualification command.

[Live query milestones](journal/10-live-queries.ec.org) follows both tracks from bulk import to incremental, distributed and browser execution.

[Writable peers and process handoff](journal/11-multi-writer.ec.org) explains how concurrent edits, read floors and durable retries fit together.

[Verifier admission experiments](journal/12-formal-admission.ec.org) records the PR 73 probes, including two model binding failures and a successful finite Datom check.

[Six proposed milestones](journal/13-six-milestones.ec.org) lists the research, implementation sequence, examples and acceptance criteria for review.

**Follow-up** — [A Datom process can outlive its PID](processes.md) explores a hypothetical CRM workload and distributed execution. The internal CRM lives in a separate mock pressure test. Its opportunity and contact records exercise the same dependency pattern as messages and Calendar slots.

A salesperson changes the contact on an opportunity. A browser still displays the old name. A webhook arrives twice. A GPU finishes counting opportunities by contact. Meanwhile the administrator disconnects the account. Which answers may we show, which should we keep for replay, and which must we refuse?

The useful commonality across these events is that **computation can finish before its answer is safe to use**. A memory barrier, a committed transaction, a completed stream prefix, a valid permission and a fresh provider response each establish different facts. The architecture should preserve these distinctions all the way to the caller.

My recommendation is a small trusted owner for each independently writable set of facts, immutable inputs for movable computation, and explicit checks when publishing a result. Begin with one owner on one disk. Keep the owner protocol narrow enough to replace the local commit log with a replicated one where availability warrants the cost. Most machines should never vote on a write.

This extends the earlier [Enchant work on DBSP, choreographies and CALM](../enchant-next/frontiers/05-dbsp-choreographies-calm-and-lenses.bl.org). Sections 1–3 describe the contract and evidence. Sections 4–7 derive a design. Section 8 gives experiments that could disprove it. The literature review is selective, through December 2026. Conference papers, proposals, preprints and specifications carry different kinds of evidence.

## 1. Start with a read

Suppose the question is “who is the contact for opportunity O?” A provider answers O → A. A separate call answers A → Ada. We know the provider made two assertions. The provider might have changed O between calls. Even perfect local serializability cannot turn the two calls into a simultaneous remote snapshot.

There are three useful products here.

| Product | What a caller can conclude | What it costs |
|---|---|---|
| Historical explanation | At local basis B, these observations supported this conclusion under rule V at evaluation time T | Retained inputs or provenance, reproducible rules, authorization to disclose history |
| Current cached answer | These observations still meet the caller’s freshness and coverage requirements and access is currently permitted | Local read, authorization check, possibly revalidation |
| Authoritative action | The owner accepted a transition under specified preconditions | Coordination with the owner, and sometimes the provider |

For instance, a cached Calendar result can help suggest a time. Confirming a reservation requires enforcement of the booking invariant where competing writers meet. If an external calendar permits overlapping events, a successful insert alone cannot guarantee exclusivity.

### The minimum information to carry

Use existing values where available. The following is a logical schema, deliberately independent of wire encoding. Keep heavy evidence behind protected references.

```text
observation   scope, resource/query, source revision if meaningful, observation ID,
              received time, valid interval if known, coverage, invalidation generation,
              projection version, payload reference
commit        owner lineage, sequence, operation ID, canonical payload digest,
              dependencies, accepted observations and source progress
view          rule version, input cut, evaluation time, dependency references,
              coverage, expiry, data or reason unavailable
work          job ID, input manifest, plan and numeric semantics, scope,
              assignment epoch, permitted output, resource budget
```

A **cut** identifies how far each input has been consumed. Within one owner it can be a scalar transaction number plus lineage. With multiple owners it can be a map of immutable log prefixes. A dependency on another owner’s write must be included before publishing a causally consistent cut. Only carry dependencies relevant to the requested guarantee. A restored database that reuses transaction numbers needs a fresh lineage.

Separate the times. Provider event time describes the claimed world. Receipt time describes our evidence. Commit order describes what was knowable in Datom. Evaluation time controls expiry. A source cursor is an opaque continuation unless its issuer specifies ordering. A hybrid logical clock helps order traces. It cannot tell us that an unseen packet will never arrive.

### A proposed read contract

1. Identify the caller and scope. Check permission for the requested output and every required route. Treat unknown authorization as unavailable for protected reads.
2. Select a retained basis meeting the caller’s minimum progress. If the client just wrote at 42, a replica at 40 must catch up, route to the owner or report lag. A client may explicitly request an older historical basis.
3. Evaluate the rule with pinned inputs. Distinguish a positive result, a negative result supported by complete coverage, and unknown. Keep errors, redaction and stale data distinct internally. Avoid leaking hidden object existence in public error messages.
4. At release, validate the request’s policy, deadline and dependencies again. For strict revocation, order release with revocation at the same trusted authority. A remote check followed by an unconstrained send leaves a race. State the guarantee at the release decision, since bytes already sent cannot be recalled.

The product opportunity is an **explainable live relationship**. A permitted client can ask why a name appeared, what changed it, which source is behind, or why it disappeared without a Datom write. This is useful even on a laptop.

## 2. What the checkout actually establishes

The following are observations about specific paths at the revision above. They do not describe every implementation in Enchant.

| Path | Useful existing primitive | Boundary to address |
|---|---|---|
| [Actor server](../../src/ec/runtime/concurrent/actor.ec) and [memory scope](../../src/ec/runtime/memory/scope.ec) | Serialized actor transitions, reply references, supervised work, scoped disposal | A lost reply leaves the business outcome unknown. A borrowed cell cannot safely escape into asynchronous work. |
| [Durable store](../../src/ec/data/durable.ec) | CRC-framed WAL, sparse index, positional reads, pinned generations | Full snapshot verification at open and rewrite at checkpoint. The compatibility format has a 32-bit snapshot entry count. |
| [Connection listener](../../packages/datom/src/datom/conn.bl) and [DBSP adapter](../../packages/datom/src/datom/dbsp.bl) | Listener supplies basis and transaction datoms. Adapter normalizes plus/minus facts. | Subscription happens inside a spawned process. The adapter drops the source basis and vector transaction field. No resumable handoff is evident in this path. |
| [Native join and sum](../../enchant-native/src/reactive/dbsp.rs) | Integer weights, indexed rows, group reassignment | One group per key. Moving a key sums its rows. The cost depends on fanout. |
| [Distribution façade](../../src/ec/runtime/concurrent/distribution.ec), [sync](../../src/ec/runtime/cluster/sync.ec), [trace](../../src/ec/runtime/cluster/trace.ec) | Version 2 proposals check parent, operation reuse, stale bases and overlapping writes. Traces carry clocks and parents. | Overlapping writes cover only some invariants. Trace order and in-memory acknowledgements do not provide durable failover. |
| [Placement](../../src/ec/compute/gpu/place.ec) and [mirror](../../src/ec/compute/gpu/mirror.ec) | CPU, parallel CPU and Vulkan options. Memoization includes transaction, shader, parameters and read range. | Placement thresholds depend on hardware. Mutable shared buffers need exclusive ownership through completion. Extend identity across stores and scopes before sharing results. |
| [Connections UI](../../src/enchant/connections.ec), [API](../../src/ec/io/api.ec), [broker](../../src/enchant/broker.ec), [connector](../../priv/lib/connector/connected.ec) | Broker checks policy and credentials even for scoped reads. Provider projections can be persisted separately. | A session lock spans fetches. Grant generation comes from the host. Scope availability depends on credential backend. |
| [Observations](../../priv/lib/connector/observation.bl) and [relationship](../../priv/lib/connector/relationships.ec) | Pure opportunity → contact resolution at a basis with two supporting IDs | Latest scans and sorts matching history by observation time and entity ID. The rule returns no row for several kinds of uncertainty. It is evaluated on demand. |

The connection paths above are the merged layout. There is no separate `priv/lib/ec/api` tree at this revision. Keep one policy and credential authority in the broker. The connector owns provider semantics. Datom owns admitted observations. A UI, worker or alternate client should use those same decisions.

A subtle temporal detail matters for debugging. If basis 20 contains observations from 10:00 and 10:05, asking the current resolver to evaluate at 10:03 selects the later observation first and then rejects it as future. It does not search backwards. To replay what was known at 10:03, retain the corresponding basis. To ask a valid-time question across later corrections, build a separate interval query. Ordering by arrival clock also needs a rule for late responses and clock rollback.

## 3. A replay counterexample

In the checkout realm, two identical calls to `ec.data.views/delta!` on a fresh view with key 101 mapped to group 1 gave totals **500 and 1000**. Normalizing two identical transaction datoms from transactions 41 and 42 produced identical four-element vectors.

```clojure
(require '[ec.data.views :as v])
(let [x (v/new)]
  (v/set-group! x 101 1)
  (println (v/delta! x 1 101 500 1) (v/delta! x 1 101 500 1))
  (v/drop! x))
(require '[datom.dbsp :as d])
(println (d/tx-datoms->deltas [[7 :x 1 41 true] [7 :x 1 42 true]]))
```

Both behaviors are reasonable in isolation. Two legitimate equal contributions must count twice. A redelivery of one contribution must count once. Deduplicating by value loses real changes. Passing every delivery through doubles retries. The distinction exists only in the envelope around the algebra.

### What DBSP buys us

[DBSP](https://docs.feldera.com/vldb23.pdf) gives a way to derive change processing from a query on complete collections. For a sequence of changes, integrate to obtain states, evaluate the ordinary query, then difference successive answers. The practical achievement is rewriting this definition to reuse state. It gives us a specification against which optimized engines can be tested.

For bags represented by integer multiplicities, let L contain opportunities and R contain contacts. A replacement retracts the old tuple and inserts the new one. Expanding a join of updated inputs gives

```text
Δ(L ⋈ R) = ΔL ⋈ R_old + L_old ⋈ ΔR + ΔL ⋈ ΔR
          = ΔL ⋈ R_old + L_new ⋈ ΔR
```

Choose one expansion. Adding the cross term to the second form double counts. At step one O and P point to A, whose name is Ada. At step two O moves to B, A becomes Ana, and B appears as Ben. The correct result is O → Ben and P → Ana. With only the first two terms of the first form, O → Ben is missing and spurious signed rows remain. Both indexes must advance under one publication rule.

The generic package helper `create-join` indexes a single right value per key and `apply-join-left-deltas` processes left changes. The native engine specializes further. Neither interface alone implements this general two-sided maintenance contract. For a sum, caching a subtotal per join key could make reassignment cheap. Enumerating a million changed output rows still requires a million outputs. For distinct, maintain support counts and publish on zero crossings. For minimum with deletions, keep candidates or rescan a bounded partition.

The [2026 Enzyme demonstration](https://www.vldb.org/pvldb/vol19/p4818-chen.pdf) makes a valuable engineering choice explicit. It considers recomputation cost and changes to the computation itself. Enchant should fingerprint projection, schema, rule and numeric semantics. Compare incremental repair, rebuilding a partition and full recomputation. A high-fanout correction or a rule upgrade may favor a rebuild. Keep the full query as the oracle for all three.

## 4. Progress, restart and bounded memory

### First implement a replayable local subscription

Use one owner for an account or an invariant such as a reservation calendar. Its log gives a cheap total order within that domain. Put an operation ID and canonical request digest in the same durable transaction as the accepted change and its result. A retry with the same content receives the recorded outcome. A changed payload under the same ID is a conflict. Use separate identities for provider events, local commands and delivery attempts. If a provider supplies no stable event identity, fetch canonical state and reconcile it. Two equal JSON bodies alone cannot establish duplication.

A proposed subscription sequence follows.

1. Under the owner, pin snapshot B and a retention claim for its suffix. Build a private view from B. Subscribe to wakeups and immediately drain the retained log strictly after B. Poll progress as a backstop. A lost wakeup should only add latency.
2. Process complete envelopes in order. Detect gaps and changed lineages. Attribute filtering must still advance through commits containing no relevant facts. Persist the input cut with the indexes, output changes and any outgoing work, or atomically point to a recoverable manifest of them.
3. Publish the generation after the durable boundary. Acknowledge the source after recovery is possible. If the source ACK is lost, recognize the replay. If the process dies before publication, recover the old generation and redo the suffix. Never expose half a transaction.
4. Bound retention. When a subscriber falls too far behind, expire its claim explicitly and require a fresh snapshot. Retain enough identity information to reject obsolete attempts after deduplication records expire. For a sequential source, a durable low watermark plus a bounded gap set can do this. Arbitrary UUIDs need a retry horizon and a policy for older requests.

Do not assume the current KV WAL can serve as this history. Checkpoint truncation can remove the needed suffix. Retain a logical change stream or prove equivalent replay from existing Datom history before adding another log. A view can lag its source if it advertises its true basis. The [Feldera fault tolerance reference](https://docs.feldera.com/pipelines/fault-tolerance/) is instructive about connector capabilities needed for recovery.

### Then generalize progress only where useful

A frontier describes which logical times could still receive work. Under a partial order, track the minimal outstanding times, an antichain. Time t is complete if no frontier element is less than or equal to t. For example, with componentwise order and frontier {(2,5), (4,3)}, (3,4) is complete and (4,4) is still open. This assumes all possible producers and messages in flight are accounted for. A maximum timestamp seen is insufficient. See [Verified Progress Tracking for Timely Dataflow](https://drops.dagstuhl.de/storage/00lipics/lipics-vol193-itp2021/LIPIcs.ITP.2021.10/LIPIcs.ITP.2021.10.pdf).

A map of consumed offsets and an antichain answer different questions. The first records chosen input prefixes. The second describes possible future work in a dataflow. A simple acyclic view under one owner needs only a processed offset. Iterative computations may need a product of transaction and iteration. A slow independent calendar should never delay an unrelated contact view.

Consider owner A accepting a contact at A7, then owner B using it at B9. The pair (A6, B9) has a valid prefix on each owner but misses a dependency. Wait for A7 or choose an earlier B prefix. If an atomic transaction spans both, enforce all-or-none visibility as an additional constraint. [Rosé, CIDR 2026](https://www.vldb.org/cidrdb/papers/2026/p8-zarkadas.pdf) illustrates why per-partition prefix guarantees alone do not provide a global one. A cut across unrelated providers means “the evidence we admitted through these positions.” Hidden provider activity remains outside the guarantee.

### Time itself can change a view

When the opportunity expires at 12:05 and the contact at 12:08, the edge expires at 12:05. Schedule a retraction keyed by observation ID and expiry. If refreshed at 12:04, the old timer must compare the current dependency before firing. Rebuild timers after restart and process overdue expirations before serving. Check at read time too. A suspended browser can miss a timer. Model time advances as recorded inputs for deterministic replay. Use monotonic elapsed time within a process and a conservative wall-clock policy across restart. If clock uncertainty prevents a freshness decision, refresh or return unknown.

### The cost of keeping evidence

A 100 GB snapshot verified in two seconds requires at least 50 GB/s before decoding and indexing. A 1 TB rewrite at an assumed sustained 1 GB/s takes at least 1,000 seconds just to write. These are decimal lower bounds, independent of language. Pinned readers can retain several old generations.

Investigate immutable sorted runs, per-block checksums, a small versioned manifest and a bounded redo suffix. Sync new files, publish and sync the manifest and directory, then retire old log segments only when durable recovery and consumer retention allow. Verify touched blocks before returning bytes and scrub cold blocks in the background. This changes the corruption detection contract. Provide a full verification mode, fail closed on a bad block and repair only from an authenticated known-good copy. Test manifest rollback, index corruption, disk full and actual power-loss semantics separately.

Track three limits independently. Readers pin bytes, replay consumers pin history, and view operators retain state for future joins. A closed input time does not imply an old contact can be forgotten while future opportunities may reference it. Charge resident bytes, pinned disk generations, in-flight encoded and decoded bytes, device allocations and queued results. Use per-tenant byte credits with a separate allowance for cancellation and progress. Spill or stop admission before memory exhaustion. Measure hot-key skew, compaction debt and oldest reader age alongside throughput.

## 5. Which boundaries require coordination?

[Keeping CALM](https://arxiv.org/abs/1901.01930) connects monotone inference to coordination-free computation. Adding evidence that somebody once reported a contact is monotone. Claiming that the latest contact is still A can be overturned. [Invariant confluence](https://www.vldb.org/pvldb/vol8/p185-bailis.pdf) asks a complementary question. If two valid states derived independently from a common ancestor merge, is the invariant preserved?

Suppose two staff members are on call. Each reads both entries and turns off their own shift while seeing the other on duty. The writes touch different cells, so an overlap check can allow both. The merged state violates minimum staffing. Use a common owner that checks the predicate at commit, a serializable transaction with appropriate predicate protection, or an allocation of rights that makes violating the invariant impossible. A conflict-free replicated set can converge perfectly on the wrong staffing level.

| Operation | Proposed coordination | During partition |
|---|---|---|
| Append authenticated observations with stable IDs | Merge by identity, flag conflicting content | Buffer within a quota and mark coverage incomplete |
| Edit private draft labels | Explicit add-wins or remove-wins rule with causal metadata | Allow local edits and expose pending state |
| Show a user their own committed edits | Carry minimum owner positions across requests | Wait, route or show an explicitly provisional overlay |
| Reserve a unique slot | One fenced owner or serializable replicated authority | Refuse confirmation without authority |
| Allocate limited quota at edges | Preallocate disjoint rights, durably record consumption and transfer | Spend only local rights, prevent double spending after restore |
| Read sensitive data after possible revocation | Authorize release at the policy authority | Fail closed unless a documented offline grant allows exposure |

### From actor to VM to several VPS hosts

An actor is a good way to serialize local decisions. Keep the mailbox bounded, perform slow I/O elsewhere, and return observations as messages carrying the generation they began under. A supervisor can restart the actor. Business state must survive by replay. A request reference correlates a reply while the caller is alive. A durable operation ID survives a caller restart.

An [ECVM lease](../../enchant-native/init/ecvm/LEASES.md) manages guest execution. A paused guest can resume after a replacement starts. Give each assignment a monotonically increasing epoch issued by the authoritative owner. Check it at every protected write or result acceptance, including after retries. A timer inside the old guest cannot fence it. A restored guest must reacquire identity before writing. If an external API cannot enforce that epoch, route effects through a trusted dispatcher and handle uncertain outcomes explicitly.

Two VMs sharing a host also share power, storage and scheduling failures. Start with disposable remote compute and one durable home. If failover is required, use a proven replicated log such as [Raft](https://www.usenix.org/conference/atc14/technical-sessions/presentation/ongaro) for the ownership group. Three voters across independent failure domains can lose one voter while the remaining majority communicates. Losing a majority stops authoritative writes. Test membership changes, disk durability and stale leader rejection. A crash-fault quorum assumes honest participants. Keep untrusted VPS workers out of it.

The [LAW theorem, VLDB 2025](https://www.vldb.org/pvldb/vol18/p2831-giortamis.pdf) rules out entirely local reads in its asynchronous linearizable register model with progress despite a crash. This is a precise limit under specific assumptions. A cached immutable basis is a different contract. Offer local reads at an explicit position, session reads with a minimum position, and authoritative reads via a protocol that establishes current leadership and applied progress. Display their differences.

### Why the existing cluster test is insufficient

In [the TCP coordinator](../../src/ec/runtime/cluster.ec), participants hold prepared state in memory. After unanimous yes votes the coordinator collects commit RPC results and returns `:committed`. Consider A applying commit, B missing the message and the coordinator dying. A caller sees either a positive status with a failed RPC or a timeout. Who can now prove the decision to B?

Separate durable decision, participant application and caller knowledge. Persist prepares and a recoverable decision before advertising the corresponding guarantees. Retry the same decision idempotently. An unreachable participant can remain in doubt. Never infer abort from a lost commit reply. [Gray and Lamport](https://www.microsoft.com/en-us/research/publication/consensus-on-transaction-commit/) explain the distinction between atomic commit and fault-tolerant agreement. Choreography can organize the messages. Durable recovery needs its own evidence.

I would keep this coordinator as a protocol testbed. Co-locate writes that share an invariant first. Replicate the owner when needed. Add cross-owner atomic commit only for an identified invariant that cannot be localized.

## 6. Moving computation across hardware

### A reproduced abort violation

[The sharded GPU path](../../src/ec/runtime/cluster/gpu.ec) calls `transact-2pc!`, then evaluates the mirror patch loop regardless of the returned status. I added a vetoing participant to a disposable one-shard cluster and read the same mirror before and after. The [live probe](veto.ec) returned the following observation, with dispatch timing omitted.

```text
device true    before [0.0]    status :aborted
applied shard :a, index 0, value 77.0    after [77.0]
abort-preserved? false
```

This is a correctness defect in that experimental path at the reviewed revision. The test exercises a live loopback participant and the device path. The mirrors are constructed by the calling process. It establishes neither remote GPU execution nor a defect in the separate local durable KV store.

The immediate correction is to skip all mirror mutation on veto and test both the reported patches and subsequent reads. The more durable design is to feed the mirror only from accepted, ordered commits. Track its applied basis independently. If device work fails after a commit, invalidate that generation and rebuild it. If speculative work helps, write a private buffer and release it only after the matching decision. An abort discards it. A success flag alone cannot resolve ambiguous failure or partial application.

### What completion means on each medium

| Boundary | Evidence needed before consuming output | Recovery |
|---|---|---|
| CPU core ↔ shared RAM | Protected publication of initialized state and a valid lifetime | Drop and reconstruct volatile state |
| NUMA sockets | Same correctness protocol, explicit page placement and ownership to reduce remote traffic | Repartition by measured access pattern |
| Host ↔ GPU memory | Appropriate execution and memory dependencies, completed copies, valid mapping and matching generation | Recompute from pinned inputs after device loss |
| Browser worker ↔ UI | Completed message or synchronized shared buffer, current request and permission | Drop obsolete frames, reacquire authorized snapshot after suspension |
| VM ↔ host | Authenticated framed request, immutable manifest, budget, attempt and epoch | Retry pure work, reject stale attempts |
| Host ↔ edge replica | Verified lineage, contiguous applied progress and required dependencies | Resume retained suffix or install fresh snapshot |
| Provider ↔ connector | Valid response identity, coverage, admissible revision and policy | Reconcile through supported provider operations |

For CPU readers, initialize immutable pages privately and publish the root under a lock or a safe release/acquire mechanism. Acquire must observe the corresponding publication. A raw pointer still needs protected acquisition and reclamation. Prefer an existing safe snapshot handle over hand-built lock-free reclamation. The [Rust atomic ordering reference](https://doc.rust-lang.org/std/sync/atomic/enum.Ordering.html) specifies visibility. Disk synchronization is a separate operation. NUMA changes placement cost even when the hardware provides coherent memory. Benchmark thread-local aggregation and a final reduction against contention on shared counters.

For Vulkan, use barriers appropriate to producer and consumer access, queue synchronization when crossing queues, and flush or invalidate noncoherent host mappings where required. Keep the allocation alive until the last device reference retires. See [Vulkan synchronization and cache control](https://docs.vulkan.org/spec/latest/chapters/synchronization.html). In [WebGPU](https://www.w3.org/TR/webgpu/), handle asynchronous mapping, queue completion and device loss. An integrated GPU may share physical RAM with the CPU. Logical ownership and API synchronization still apply. Cancelling a UI request can suppress publication immediately while buffer reuse must wait.

### A placement decision that includes data movement

```text
end-to-end time = queue + encode + transfer in + execution
                + transfer out + validate + merge + publish
```

For pipelined batches, measure overlap and critical path separately. Compare a hot CPU index with a resident GPU arrangement and with a cold upload. A small edit to a resident column can favor the GPU. A large one-off filter with a large returned payload may favor CPU. [ZipFlow, VLDB volume 19](https://www.vldb.org/pvldb/vol19/p3888-yeo.pdf) studies compressed movement under transfer bottlenecks. Test dictionary encoding, compressed transfer and device decompression on actual targets. Do not transfer a benchmark crossover from another machine.

The [connected example](../../examples/connected-datom/README.md) already projects dense group codes. Suppose page one maps 0 to Ada and page two maps 0 to Ben. Summing bin zero across pages silently combines people. Return page identity and dictionary version, then remap within the trusted owner before reduction. Alternatively partition by stable scoped group. Counts require checked arithmetic across page boundaries. For floating point choose a reproducible reduction order or an explicit error bound before comparing targets.

Dispatch only approved projections. Bind the expected plan, input digest, basis, dictionary, audience and attempt to the request. Verify output shape and range. A digest authenticates bytes only relative to a trusted expected digest. A malicious worker can return a well-formed false histogram with the correct sum. For consequential results, recompute in a trusted domain or require independently verified computation. Sampling can detect errors probabilistically. Equality patterns and cardinality can themselves disclose information.

## 7. One connection system, several kinds of cache

A transport pool reuses sockets. A credential manager refreshes secrets. An observation cache reuses claims. A view cache reuses computation. Coupling their lifetimes produces surprising invalidations or unauthorized reuse.

| Layer | Key or boundary | Invalidation |
|---|---|---|
| Transport | Origin, proxy, TLS and client identity constraints | Broken connection, lifecycle or transport policy |
| Broker | Principal, service, account, route, grant and credential generation | Revocation, rotation, account switch |
| Observation | Broker scope, location, canonical operation and arguments, projection version | Change evidence, expiry, insufficient coverage |
| Derived relation | Input references, rule, evaluation conditions and permitted scope | Dependency change, policy change or earliest expiry |
| Device cache | Immutable inputs, plan, dictionary, numeric mode and device lifetime | Eviction, mismatch or device loss |

The broker currently derives a keyed partition from identity, service, route, authorization and credential material including headers and query. This is conservative. A token refresh can cause unnecessary misses. Optimize only when the broker can establish stable account identity and equivalent effective permissions. Keep secrets out of jobs and telemetry. Preserve fail-closed behavior where identity cannot be established. [OAuth security best current practice](https://datatracker.ietf.org/doc/html/rfc9700) supports restricting token use to intended recipients.

### Make refresh concurrent safely

Replace the session-wide network critical section in stages. Under the owner, coalesce identical authorized misses with the same generation. Release the lock for I/O. Bound parallel requests per service, tenant and host. On return, validate payload and compare the captured generation with the current one atomically at admission. A webhook invalidating A increments A’s generation even if there is no cached value. A fetch begun before invalidation loses that race. Reauthorize every waiting caller before serving. Keep unrelated queries independent. Share a single retry budget so a provider outage cannot produce a retry storm.

Protect against responses that are syntactically valid but semantically wrong. Bound bytes, nesting, page count and elapsed time. Validate resource IDs, location, schema, requested interval and pagination progress. A signed event establishes origin under the signing assumptions. Neither signature nor cache freshness establishes that the upstream source is complete or truthful. Track provider claims separately from local decisions.

* **Internal CRM relationships.** As an example of delivery behavior, the [webhook guide](https://marketplace.gohighlevel.com/docs/webhook/WebhookIntegrationGuide/) describes retries. Authenticate before admitting invalidation, deduplicate within the provider’s identity scope and re-fetch canonical state when ordering is ambiguous. A contact rename should update dependent names without refreshing unrelated opportunities. A changed opportunity pointer must remove its old dependency.
* **Calendar.** The [freeBusy response](https://developers.google.com/workspace/calendar/api/v3/reference/freebusy/query?hl=en) can contain errors per calendar or group. A successful HTTP response with one failed calendar cannot establish availability across the requested set. Include normalized interval, calendars and relevant options in the query key. Only complete coverage can justify a negative busy result.
* **Drive.** Follow [Drive change pagination](https://developers.google.com/workspace/drive/api/guides/manage-changes). The [existing keeper](../../priv/lib/connector/keep.bl) takes a token before seeding and commits the final page with its cursor. Earlier pages can be visible and newly arrived subtrees are seeded after the page transaction. A crash after the final cursor but before subtree completion is a specific recovery test. Persist pending subtree work atomically with that cursor or delay publishing coverage until it finishes. Treat loss of visibility separately from deletion.

### Trust and external effects

A trusted but crash-prone worker and a hostile worker need different validation. The [GUARDTs preprint from November 2026](https://arxiv.org/abs/2611.08083) explores replicated permissions under Byzantine behavior. It is a research direction for collaborative offline data. For current broker-protected records, keep authorization centralized. An offline grant explicitly trades revocation latency for availability. A disconnected reader who already has plaintext can retain it.

For external writes, commit the intent and an outbox entry together. Dispatch under a stable operation ID, rechecking authority before sending. Record provider evidence separately. If a timeout occurs after the provider may have acted, query by supported idempotency key or reconcile by resource identity. If neither is available, retain an unknown outcome for review. A compensating email cannot unsend the original.

[Stonebraker and colleagues, CIDR 2026](https://vldb.org/cidrdb/papers/2026/p9-stonebraker.pdf) examine the trade-offs of transactional workflows and sagas. [Distributed speculative execution, OSDI 2026](https://www.usenix.org/conference/osdi26/presentation/li-tianyu) explores avoiding persistence costs through repair. For Enchant, begin speculation with disposable computation whose outputs are still private. Require durable intent before irreversible external effects.

## 8. Reproduction and decision gates

Run from the worktree root using its built checkout binary. The two Enchant cluster exercises use disposable loopback nodes. No provider credentials are needed.

```sh
python3 research/connected-datom-consistency/replay.py
./bin/ec run research/connected-datom-consistency/veto.ec
./bin/ec test test/ec/reactive/native_dbsp_test.ec test/ec/reactive/dbsp_and_choreography_test.ec test/ec/reactive/local_first_sync_test.ec test/ec/runtime/distributed_cluster_test.ec
./bin/ec repl -p src -p packages/datom/src -p priv/lib -p priv/std
```

Paste the section 3 forms into the REPL. At the reviewed revision, all four focused tests passed. The separate veto probe printed `:abort-preserved? false`. Its exit status indicates that the investigation ran. Inspect the printed invariant to judge the result.

The [Python reference model](replay.py) receives two numbered snapshots on each side of the join, with two extra deliveries. Six messages with two repeated pairs give 180 distinct orders. At each of seven boundaries it serializes all state and resumes once, for **1,260 cases**. Every published step matched an independent full join. Omitting the cross term failed the negative control as expected. The model rejects conflicting identity reuse and checks expiry, incomplete coverage, denied access and mismatched jobs.

This is a finite model with a shared batch numbering convention, unit-weight inputs, full retained inbox and atomic JSON round trips. Its little barrier is appropriate for the example. Independent providers need explicit cuts. The model does not simulate torn writes, actual RPC failure, malicious data, concurrent authorization or unbounded execution.

### Performance baseline

Earlier local measurements at the merged revision used [the durable benchmark](../../test/scripts/durable/bench.ec) with 10,000 rows, 100 synced batches and 1,000 probes. These are historical single-run observations, not a controlled comparison across machines.

| Engine | Write time | Checkpoint | Reopen | Warm get p50 / p99 |
|---|---:|---:|---:|---:|
| Rust compatibility path | 576.933 ms | 20.598 ms | 0.451 ms | 43 / 58 µs |
| Enchant opt-in path | 892.263 ms | 333.013 ms | 2.066 ms | 250 / 495 µs |

Keep Rust as the default while profiling the Enchant path. Separate decoding, allocations, index probing, checksums and sync latency. Do repeated runs with distributions, hardware, commit, cache temperature and durability settings recorded. The small benchmark cannot forecast sustained throughput at scale. The earlier sparse offset test beyond 1 TiB tested addressing. The three-row browser and WebGPU comparison tested a particular histogram. Neither qualifies the full system.

### What I would demonstrate next

1. **Fix the veto case first.** Convert the probe into a failing regression before changing production code. Require no visible patch on abort, a recoverable lagging mirror on device loss, and deterministic reconciliation after an ambiguous decision.
2. **Show one relationship surviving failure.** Move O from A to B while renaming A and introducing B. Duplicate a delivery, delay a page, restart after persistence before acknowledgment, revoke a grant during a fetch, expire a dependency without a write and deliver the old GPU result last. Compare every published basis and explanation against full recomputation. A missing page must yield unknown. A vetoed or unauthorized generation must never be released.
3. **Prove bounded work.** Hold an old reader, stall a subscriber, exhaust a small device budget and force a hot-key move. Record peak heap, resident and pinned bytes, spill, queue depth, oldest unacknowledged position, and recovery time. Require an explicit resnapshot or admission error at the configured limit. Add disk-full and interrupted manifest tests before trusting fast open.
4. **Scale and distribute independently.** First populate the proposed million-contact workload with skew and corrections. Compare one owner with CPU, browser and GPU workers. Then test a paused VM, a replaced worker, a host loss, a partitioned edge, a stale leader and restore from backup. Validate recorded histories against each advertised consistency level. Failover claims require independent hosts. Terabyte claims require populated data, sustained compaction, recovery and a verified restore at that scale.

The design should get simpler if evidence permits. If one ordered owner meets the workload, keep it. If incremental maintenance costs more than a bounded rebuild, rebuild. If a GPU cannot repay data movement, use the CPU. If an external provider cannot establish coverage, narrow the answer. The long-term feature is the freedom to move a computation while preserving exactly what a user may infer from its result.
