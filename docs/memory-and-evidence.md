# Bound a turn and explain a decision

Build the native binary and select the matching core in a source checkout.

```sh
cargo build --release --manifest-path enchant-native/Cargo.toml --bin enchant-native
export ENCHANT_CORE_BL="$PWD/priv/boot/core.bl"
./bin/ec help mem
```

## Observe a Linux process

```sh
./bin/ec mem --pid "$PID" --samples 50 --interval-ms 200 --json
```

Read `end` alongside `baseline` and `peak`. Each `growth` is the largest
sample minus the baseline. A spike can subside before the final sample.
`hwm-kib` is the kernel's process high water mark. A previous higher peak
can hide a short spike. `data-kib` includes virtual memory. `anon-kib`
counts resident anonymous pages. `swap-kib` tracks private anonymous swap.
Major faults can include file reads.

The optional `host-` counters describe the whole machine. Swap traffic uses
pages. Memory PSI measures microseconds of stalls affecting some or all
non-idle tasks. Compare their growth with `elapsed_us`. Use PID and
`start_ticks` together to correlate reports within a boot. Process exit, PID
reuse or disappearing counters fail the sample. Sampling keeps constant space.

## Gate a trusted workload

Write a quiet file ending in a zero-argument function. Setup runs once.
Warmup and measured calls share the same runtime. Keep external writes safe
to repeat. The probe executes with the caller's permissions.

```clojure
(ns example.tick (:require [ec.mem.scope :as scope]))
(fn []
  (scope/with-cell 0 (fn [counter] (swap! counter inc))))
```

```sh
./bin/ec lint tick.ec --json
./bin/ec mem --probe tick.ec --warmup 50 --samples 10 --iterations 100 \
  --max-growth live-atoms=0 --max-growth interned-names=0 --json
```

The `ec.mem.v1` report goes to stdout. A breach records the failed limits in
`exceeded` and exits nonzero. Reject missing reports and nonzero exit codes in CI.
Choose warmup from the workload's initialization behavior. Check cold startup
separately with `--warmup 0`. Each window samples after all its calls.

* `ec.mem/stats` and the probe share process-wide counters. `atom-allocations`
  measures churn. `live-atoms` counts held cells. `peak-atoms` and
  `atom-capacity` track lifetime peak and reserved slots. `interned-names`
  includes generated symbols. A stable count still permits payload growth.
* `ec.mem.scope/with-cell` disposes a borrowed atom on return or exception.
  Return ordinary values. A captured handle goes stale on scope exit.
  `turn-loop` expands a zero-binding daemon loop once. Use it for stable
  macros whose expansion can safely precede the first turn.
* `memory/loop-cell` and `memory/loop-gensym` flag direct calls in repeated
  code. Inspect their lifetime and validate with a probe. Indirect calls and
  dynamic macro expansion can evade static lint.

## Separate evidence, policy and execution

| Namespace | Responsibility |
| --- | --- |
| `ec.dbsp` | Maintain signed weights and remove zero counts. |
| `ec.logic.evidence` | Index source IDs and label counts, replace or withdraw observations, explain abstention. |
| `ec.logic.version-space` | Recompute compatible rule masks, possible and certain bits, and abstention for an inconsistent or ambiguous model. |
| `ec.mem` and `ec.mem.scope` | Measure retention and bound temporary mutable state independently of the decision policy. |

Give each independent observation a stable ID. Retry with the same ID.
Withdraw superseded observations or discard a completed bank. Its space
scales with active sources and feature memberships. Keep raw payloads out of
IDs. `consult` tries keys in order and records skipped keys. A contradiction
vetoes one key. For a task-wide veto use `classify` with every head present.

Use one bit per sample in a positive machine integer. All masks must fit the
domain. Each certificate includes the first surviving candidate index, survivor
count, union and intersection. Zero survivors invalidate the whole decision.
A candidate index alone cannot certify agreement.

For example, two independent build jobs can report the same result for a
package. Use each job ID as a source and the package name as a key. Require
two votes with `explain`. A retry with the same ID replaces its earlier result.
If one job changes its result, the votes conflict and the decision abstains.
Withdrawing that job leaves one vote, below the threshold.

## Distinguish garbage from live ownership

Run `./bin/ec task memory` to exercise a recursive pair and a TUI frame.
Compare a probe with and without `--collect` using identical inputs. This
option runs cycle collection before the baseline and after each window. The
elapsed time includes the measured collections. Use the ordinary run to
measure latency. Use `--max-growth atom-allocations=N` to bound churn even
when all the cells are reclaimed.

Native handles are counted. The last drop queues an index and generation.
Allocation and runtime snapshots drain this queue iteratively, releasing
payloads outside the hub lock. A growing live set triggers trial deletion
after 1,024 additional live cells. Call `(ec.mem/collect!)` at a quiet phase
boundary for a smaller cycle. It returns the number of cells retired by the
cycle pass. Counters include `atom-reclaimed`, `atom-cycle-reclaimed` and
`atom-collections`. Explicit disposal and realm teardown remain available.

The collector pauses atom hub operations while tracing. It follows native
containers, closure captures, user function environments, watches and available
lazy cells. Only fully accounted internal owners can be collected. A weak
alias, an opaque host object, an unavailable lazy lock, a path deeper than
96 levels or exhausted traversal budget (250,000 value visits) can retain
a cycle. Keep large foreign resources under explicit ownership. Run probes
in a dedicated process to exclude concurrent work from the counters.

The MCP tool `enchant_memory` returns `ec.mem.runtime.v1` with process PID,
scope and counters. It uses the realm's `memory` operation. Compare snapshots
from the same process and use `ec mem --pid` on that host for OS counters.
