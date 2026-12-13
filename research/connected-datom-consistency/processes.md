# A Datom process can outlive its PID

Companion to [When may Enchant publish an answer?](README.md) · 13 December 2026 · Proposed architecture

**Scope update.** The CRM below is a synthetic pressure test only. The current
work targets Datom storage and transaction costs. Use the [current namespace
map](../../docs/the-process-pattern-language.md#current-namespaces) for actual
process APIs. The form names below describe patterns, not an implementation
plan or required declarations.

## 1. A hypothetical workload

Consider a mock internal CRM. The organization defines its contacts, companies, opportunities, staff responsibilities, assignments, conversations, campaigns, consent, calendars and procedures in Enchant. A sales assignment is a decision of the business. A mail account, calendar, phone service or accounting system can provide evidence and perform actions within its own authority. The earlier external opportunity example remains a connector fixture. It should have no privileged role in the product.

Take a customer who is also a supplier and a former colleague. Preserve one internal party identity, time-bounded roles, source-specific identifiers and evidence for each proposed identity link. An email match can propose a merge. An authorized decision accepts it. Keep the old identifiers and a correction history so a mistaken merge can be undone without rewriting conversation history. Re-evaluate consent per purpose and channel. Never infer permission from a merge.

Make the organization programmable at three levels.

* The **business** has explicit facts and constraints. A lead belongs to at most one active rep on a team. A task has an accountable owner. An opted-out recipient is ineligible for a new campaign dispatch.
* A **procedure** is a versioned process. Qualification can assign, wait two business days, invite a meeting, escalate to someone else or suspend for human judgment. Calendar rules, random choices and decisions enter as recorded inputs.
* An **experiment** branches at an immutable basis. Compare two routing policies on last quarter’s arrivals, run them against the same capacity and time inputs, and examine who would be overloaded. Block real effects during simulation. Predicting altered customer behavior would require a separate causal model. Replaying a workflow alone cannot do that.

These capabilities would let a manager inspect an individual decision, test a proposed change across the organization, then deploy the same rule to real work. That is the product advantage worth building toward.

## 2. Extend the existing process language

The [process pattern language](../../docs/the-process-pattern-language.md) already starts with a guarded transition and an invariant. Treat these seven categories as conceptual examples. Give a selected transition durable meaning when its consequence must survive a process loss. A mouse move, kernel invocation or ordinary local message can stay transient.

```text
decide(version, prior facts, command, recorded inputs)
   → transaction, result, downstream obligations

apply(committed position, transition)
   → domain facts + receipt + position + obligations in one write
```

Here obligations mean immutable intent records included in the transaction. A separate queue can discover them afterwards. Enqueuing elsewhere and committing locally in two calls would leave a crash gap. A refusal can be a legitimate business result that consumes a committed position. Malformed, unordered or unauthorized transport input must be stopped at the relevant boundary.

| Existing form | Datom extension | Failure question |
|---|---|---|
| Server | An address names a logical owner with a current incarnation. A call carries a stable command ID. | After losing a reply, can I recover the same decision? |
| Machine | Store state, procedure version, guarded transitions, deadlines and wait conditions. | Which event can lawfully advance it after restart? |
| Bus | Wake interested readers of a retained history. Track progress per durable subscription. | Can a lost notification be repaired by replay? |
| Registry | Resolve an owner to a current process, host and authority epoch. | Will the protected target reject a displaced writer? |
| Flow | Partition inputs, issue bounded demand, consolidate indexed deltas and report progress. | How much work and memory can a stalled consumer retain? |
| Supervisor | Recover accepted state, reclaim or replace attempts and govern retries. | Which outputs are still owed or in doubt? |
| System | Declare roles, invariants, placement constraints, failure domains and allowed effects. | Can a proposed deployment enforce the declared guarantees? |

Several patterns already have most of the required vocabulary. A correlated reply needs a durable receipt when the caller can restart. A parked waiter can persist the expected correlation, timeout and continuation version. Competing timeout and reply messages race through one guarded transition. A monitor produces evidence of a suspected failure. Only the authority can replace a writer. An heir can inherit a snapshot and replay position. A governor should retain a bounded failure history across incarnation changes to avoid resetting its restart budget forever.

[Private work](../../priv/std/proc/work.bl), [admission](../../priv/std/proc/admission.bl), [attempts](../../priv/std/proc/attempt.bl), [work budgets](../../priv/std/proc/work-budget.bl), [queue](../../priv/std/proc/queue.bl) and [reconciliation](../../priv/std/proc/reconcile.bl) provide distinct starting points. Preserve their boundaries. A cancelled private attempt can lose permission to publish. An accepted external action can still happen. Reconciliation compares desired consequences with recorded completion. These source contracts have different runtime coverage and need qualification on the chosen target.

The [transition module](../../priv/std/proc/transition.bl) explicitly scopes itself to same-runtime plans. The [system step relation](../../priv/lib/system/step.bl) makes modeled transitions queryable. Extend that model with loss, duplicates, pauses, cancellation and reassignment. Check a finite model for a path to two accepted winners, a stranded obligation or an effect after a veto. Preserve a counterexample as an executable schedule. A bounded model cannot prove an arbitrary handler safe.

## 3. Distribution algorithms in the language of facts

Keep three identities separate. A command names the business request across retries. A log entry names the decision’s place in an authority’s history. An attempt names one execution of work. A user retry needs a stable command key. A replacement worker needs a fresh attempt. A replica needs the exact same committed entry.

### Ordered decisions

Use [datom.replica.apply](../../packages/datom/src/datom/replica/apply.bl) as the starting point. It requires the next position, records the entry and receipt with the transaction, syncs before returning and recognizes an exact replay. It expects an authoritative log upstream. An exact replay includes the original position. A front end must resolve a retried command to its existing position **before** assigning it another. Two leaders cannot independently choose position 18.

Start with a single fenced writer. For automatic host failover, put agreement on an ordered log behind the same interface, using an established implementation of [Raft](https://www.usenix.org/conference/atc14/technical-sessions/presentation/ongaro). Only apply committed commands. Include the reducer version and a canonical encoding of all decision inputs. Compare business state using stable identifiers across replicas. Local entity allocations and transaction times can differ. Stop on incompatible reducer versions. An upgrade is an ordered migration with a retained replay path.

The subtle danger is a decision reading two independently ordered streams. Suppose two pipelines each see one opening in the same rep’s workload. Each assigns a different lead. Every per-lead history is valid. The rep is overloaded. Put capacity and assignment under one team owner, or require a consumable capacity right with each assignment. A dependency vector alone cannot prevent the race.

### Merge and allocation

For independent edits, define the merge per operation. An observed-remove tag set gives every addition a unique origin and counter. A remove names the additions it observed. Union the additions and the observed removals. A concurrent unseen addition survives. Retain removal evidence until every admitted replica has progressed past it or must resnapshot. Do not reuse a replica’s counter after restore. This is appropriate for collaborative tags. Apply stricter rules to consent and deletion.

For bounded work, partition rights. With ten admissions left, give east six and west four. Each edge spends a right once under a durable local owner. To rebalance, debit the sender before exposing a unique transfer that the receiver credits at most once. During a partition a transfer may be stuck in flight. Never recreate its value from a timeout. Prevent independent spending from a cloned or rolled-back owner. Check the conservation equation at every cut that includes transfer dependencies.

```text
unspent + in transit + consumed = issued
```

This follows the [bounded counter approach](https://arxiv.org/abs/1503.09052). A quota right cannot override an opt-out. Check both invariants. Use escrow only where the scarce resource is genuinely divisible.

### Distributed computation

Example question for the business — which eligible rep should receive each new lead, given geography, expertise, workload, promised response time and fairness?

1. Freeze a decision round at a named basis. Persist eligible partitions, policy version, required coverage, deadline and deterministic tie break. Time and randomness enter explicitly.
2. Partition pure scoring by lead and candidate block. A task names its semantic inputs. Retries and speculative copies share the task ID. Lease attempts separately. Permit work stealing for transferable inputs under tenant and byte budgets.
3. Keep at most one accepted contribution per task. Compare redundant answers when useful. A disagreement triggers investigation or a trusted recomputation. A first response from an untrusted host cannot certify correctness.
4. Reduce scores by a declared algebra. Integer sums need overflow rules. A deterministic top-k merge works for independent rankings with a total tie break. With shared capacity, local winners may conflict and local top-k pruning can eliminate the only feasible match. Use a global constrained solver over sufficient candidate edges or explicitly qualify an approximation.
5. A completed round is a proposal. The owner rechecks lead status, policy, capacity and the relevant versions when accepting the allocation. Reserve and assign atomically. Replan stale conflicts. Never hold that writer during remote scoring.
6. Commit follow-up intents with assignments. Reconcile them into the existing queue. Before contacting a customer, verify current consent and the assignment version. Handle uncertain provider outcomes as durable workflow states.

A failed partition may delay the result or trigger a declared partial policy. A timeout cannot silently reduce the set of required partitions. Duplicate suppression needs the task identity because addition is associative and commutative but not idempotent.

For recursive dependency propagation, let a worker consume an indexed frontier of changes, emit the next frontier and acknowledge processing only once its outputs are recoverable. Use a per-round barrier first. For asynchronous iteration account for outstanding messages and work before declaring termination. A missing worker is never evidence of convergence. Cyclic rules need a defined fixed point, deletion semantics and resource limits.

### Checkpoints and migration

For a replayable stream graph, save source positions and deterministic operator state at an aligned barrier. When an input reaches the barrier, hold subsequent records from it until other inputs arrive. Bound buffering with upstream credit. On cycles or an unaligned snapshot, account explicitly for channel contents. [Chandy and Lamport](https://lamport.azurewebsites.net/pubs/chandy.pdf) give the foundational model for consistent distributed snapshots under channel assumptions. An arbitrary collection of per-worker dumps can lose a message.

To move an owner, snapshot at B, install on the target, replay the suffix, then establish a final cut and a new fenced epoch through the authority. Require final catch-up before serving writes. Reject the old epoch at the protected sink. With no enforceable fence, stop and verify the old writer before promotion or refuse failover. Pure tasks can instead be retried elsewhere from their immutable inputs.

## 4. GPU execution as part of the process system

The right unit of placement is often a batch of possible transitions sharing the same inputs. An example is evaluating 64 assignment policies over one team snapshot. Pack sparse external identifiers into scoped dense ordinals. Tile candidate features for reuse, keep immutable feature columns resident, and stream only changing eligibility masks, policy parameters and touched rows. Reuse a prepared dispatch graph when shape and semantics permit. Fuse local filtering, scoring and reduction when this avoids transferring intermediates without losing required candidates.

Treat a buffer as a resource that can be read by several attempts but has one exclusive writer during mutation. Track allocation, submission, completion, readback and retirement separately. A cancelled attempt may have outstanding device references. Reclaim only after completion or safe device teardown. Integrated accelerators share memory bandwidth with the CPU. Charge joint bandwidth and power budgets. Discrete accelerators additionally need explicit transfer accounting.

There is a deeper issue when compressing a computation. Two histories can yield the same visible answer but respond differently to the next input. For example, both show one eligible rep. In one history two independent qualifications support eligibility. In the other only one does. Removing the common qualification must produce different results. A GPU bitmap with one bit per rep is sufficient for today’s scoring pass and insufficient as tomorrow’s maintenance state. Keep support counts or recoverable witnesses. Test accelerated state by feeding future insertions, retractions and policy changes after apparently equal output.

Compare kernels against a simple reference using exact assignments, boundary cases, overflow and tie tests. Separate compilation, warm execution, transfer, contention and energy per accepted decision. Validate on the target device. Successful shader compilation establishes no semantic equivalence. Keep the browser CPU path available. Start with fixed-width integer scoring and explicit rounding. No device benchmark is claimed here.

The [sharded mirror veto](veto.ec) is the first required regression. A speculative buffer stays private until the accepted basis is known. A device failure invalidates an arrangement. It cannot change the recorded business decision.

## 5. A runnable distinction between agreement and application

Run the [assignment experiment](assignment.ec) at the worktree root.

```sh
./bin/ec run research/connected-datom-consistency/assignment.ec
```

Two independent durable stores receive Sam then Ali. Both assign Sam. A third receives Ali then Sam and assigns Ali. Each refuses a gap, closes and reopens after the first decision, refuses a read ahead of progress, records the losing command, recovers the winning receipt without rerunning its plan and refuses conflicting reuse. The probe accommodates the native CLI wrapping exception details as text. Production code should use typed errors.

This exercises actual Datom application and local store reopen with synthetic ordered entries. It does not elect a leader, replicate over a network, race real clients or simulate power loss. Its point is the distinction between replicas executing a decision consistently and the system deciding which command got there first.

## 6. The next system demonstration

Build a team inbox with two reps, two simultaneous claimants, a capacity constraint, a delayed follow-up and a consent change. Execute the same transition system in three settings.

* Run the reference schedule locally and inspect the winning assignment, the rejected command and the outstanding work.
* Distribute pure scoring to two workers. Kill one, duplicate another result, change capacity before acceptance, veto a speculative device patch and replay the same commands. Compare decisions and durable obligations under the same recorded schedule.
* Pause the authority, bring up a fenced successor, resume the old writer and attempt to deliver the delayed action after opt-out. Require rejection at the protected boundaries. Preserve an actionable unknown outcome if delivery may already have happened.

Show a manager the actual process graph, who is waiting for whom, what is safe to retry and how a proposed rule would have changed these outcomes. This would be an optional stress scenario.
