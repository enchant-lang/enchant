# Read an API through Datom

Start with a trusted host and one provider operation. Run the harness from the Enchant checkout with its release binary. It creates private test credentials and a loopback provider. No provider account is needed.

```sh
./bin/ec run test/ec/api/broker_test.ec
./bin/ec test test/ec/api/*.ec
```

The [executable example](../../test/ec/api/broker_test.ec) includes Calendar, a paginated Drive feed and an app that can ask for one contact name. Search for `contact.name` to copy the complete consent flow.

## Who owns what?

| Task | Entry point |
|---|---|
| Link a device account, configure routes, grant or revoke a program | [Connections settings](connections.md) and [enchant.broker](../../src/enchant/broker.ec) |
| Call a provider under the broker's program identity | [ec.io.api](../../src/ec/io/api.ec) |
| Ask for a named operation under app consent | [ec.io.api.access](../../src/ec/io/api/access.ec) |
| Project, cache, invalidate or replay a read | [connector.connected](../../priv/lib/connector/connected.ec) |
| Inspect the saved observations in a private database | [connector.observation](../../priv/lib/connector/observation.bl) |
| Follow a paginated Drive change stream | `connector.connected/drive-keep` and [connector.keep](../../priv/lib/connector/keep.bl) |

## Try a trusted read

Use a private Datom connection per trust boundary. Keep its session on the host and share that session between reads and invalidations. The host chooses the route, location, grant generation and maximum age in milliseconds. The broker supplies the credential and checks the current caller.

```clojure
(require '[connector.connected :as c] '[datom :as d])
(def s (c/session conn :google "workspace-a" 1 60000))
(def window {:calendar "primary"
             :start "2026-01-01T00:00:00Z" :end "2026-01-02T00:00:00Z"})
(def result (c/read! s c/calendar-busy window))
(c/read! s c/calendar-busy window :cache-only)
(c/invalidate! s c/calendar-busy window)
(c/read! s c/calendar-busy window :refresh)
(c/query-at (d/as-of (d/db conn) (:basis result)) (:receipt result) (:at result))
```

The default `:prefer-cache` returns a fresh projection or calls the provider. `:cache-only` checks permission and returns `:source :miss` when the projection is unavailable. `:refresh` calls the provider even on a hit. A successful read includes `:value`, `:source` (`:cache` or `:provider`), the observation ID, expiry, basis, evaluation time and a private receipt. Treat a miss as unknown. An empty vector can be a valid complete answer.

Provider failures and refused reads throw. An authorized refresh records a barrier before network I/O. If the refresh fails, the prior observation remains in history and current reads miss until a successful fetch. Use invalidation when a trusted notification makes that evidence obsolete. Historical queries are pure. Anyone with direct database access can see persisted data. Check current permission separately before releasing history.

## Add a provider

Define an operation in trusted code. Keep request construction deterministic. Validate identity, coverage and field types in the projection. Return only the allowed value. Throw or return nil for an incomplete response.

```clojure
(def contact-name
  {:id :contact/name :revision 1
   :request (fn [id]
              (when-not (re-matches #"[A-Za-z0-9_-]+" id)
                (throw (ex-info "Invalid contact" {})))
              {:method :get :path (str "/contacts/" id)})
   :project (fn [id body]
              (let [row (get body "contact") n (get row "name")]
                (when (and (= id (get row "id")) (= "l1" (get row "locationId"))
                           (string? n)) n)))})
```

Use `:query` for GET parameters. Cached POST is restricted to Calendar free/busy. The observation key includes the operation ID and revision plus a digest of its partition, arguments and request. Bump the revision when projection meaning changes. Keep credentials, arbitrary headers and caller-supplied URLs out of adapters. Writes use the broker's separate raw call interface.

## Connect app consent

The host supplies the app identity, ledger, catalog and account directory. Keep those values private. The app request has exactly three string fields.

```clojure
{:operation "contact.name" :account "team" :resource "c1"}
```

1. Bind the trusted catalog entry's `:read` to the adapter. Give the entry a matching string revision, `:effect :read`, provider, and finite Veritas resource and result domains. The bounded picker supports up to 64 values per domain.
2. Call `(access/bind-account! session spec resource)` on the host. Put the returned binding under `[:accounts account]`. The broker checks the route and method. Consent includes the service, location, generation and broker scope. Rebuild the binding and obtain fresh approval on account or grant changes.
3. Use `access/prepare`, `access/view` and `access/apply!` from `ec.io.api.access` for review. Derive roles on the host. Pass the expected view revision into `access/run-connected!`. The host spends a one-use approval before dispatch, including failed attempts. The app receives the allowed value and revision or a bounded error.
4. Use separate cases for missing consent, denial, replacement grants, interrupted reads, duplicate requests, stale views and partial results. Verify upstream call counts as well as returned values.

Use `(access/open-ledger store)` to open a durable Datom store with both schemas for persistent approvals. Close it with `d/close!`. The zero-argument form creates an in-memory fixture. Live cached reads require a broker that can establish a stable account partition. The Station vault path currently refuses that operation. Sessions serialize work locally. The final permission check cannot recall data already released. See [the broker guide](one-broker-for-every-api.md) for transport and [the interface proposal](connected-apps-spec.md) for the wider design.

## Join two providers

Use `ec.io.api.availability` to define Calendar windows on the trusted host. The contact operation in this example returns a preferred slot label. Its entire Veritas result domain must fit the Calendar resource domain. Keep both sessions on the same ledger.

```clojure
(require '[ec.io.api.availability :as availability]
         '[ec.io.api.relationship :as relationship])

(def calendar
  (availability/operation
    {"am" {:calendar "primary" :start "2026-01-01T09:00:00Z"
           :end "2026-01-01T10:00:00Z"}}))
```

Install this entry as `"calendar.availability"` in the host catalog. Bind its Google account as `"work"`. Bind the contact account as `"team"`. Review the exact window and each contact with the owner. Both ends require reusable approval. The resolved request digest participates in consent, so a changed window or an older approval without that digest needs review.

```clojure
(def contacts {:operation "contact.slot" :account "team"})
(def slots {:operation "calendar.availability" :account "work"})
(def q (relationship/plan host contacts ["c1" "c2"] slots))
(:explain q)
(def first-read (relationship/tick! ledger host q nil #{}))
(def refreshed (relationship/tick! ledger host q first-read #{(assoc slots :resource "am")}))
```

Keep the plan, refresh selection, tick, proof and deltas inside the trusted host. On success, disclose only the approved fields of `:rows`. On error, suppress the whole answer. A failed refresh supersedes the prior observation. Supply `nil` as the previous tick after restart.

For historical analysis on the host, use `relationship/replay` or Datalog with the tick's basis and time. Historical queries have no HTTP effects and confer no permission to disclose results.

```clojure
(d/q '[:find ?slot ?answer :in $ ?proof ?at ?contact
       :where [(:~connector/dependent-read ?proof ?at) [?contact ?slot ?answer]]]
     (d/as-of (d/db ledger) (:basis first-read))
     (:proof first-read) (:at first-read) "c1")
```

Run `./bin/ec run test/ec/api/broker_test.ec` for a complete loopback example. The [journal](../../research/connected-datom-consistency/journal/02-dependent-reads.ec.org) includes a runnable fan-out experiment.

## Connect Google Workspace

Register the desktop client in Settings. Authorize each service separately with
`./bin/ec api login google`, `./bin/ec api login gmail` or
`./bin/ec api login google-drive`. Each grant has its own lifetime. Choose
[Workspace projections](../../src/ec/io/api/workspace.ec) for a bounded app catalog.

```clojure
(require '[ec.io.api.workspace :as workspace])
(def mail (workspace/message-label ["msg1" "msg2"] {"Label_1" "am"}))
```

Bind mail as the left operation and the approved Calendar windows as the right.
Exactly one configured label must match each message. Two messages selecting
the same window cause a single Calendar lookup. Keep previous ticks private.
Pass a successful tick to the next call to reuse verified receipts.
`:continued` counts those reads. Treat `:valid-until` as an upper bound.
Recheck authorization on every release, including a warm one. A disconnect
or denial can invalidate the result sooner.

The buffered broker defaults to an 8 MiB body limit. Supply an integer
`:max-bytes` on an API call to select a different limit up to 16 MiB.
The budget counts HTTP body bytes after removing transfer framing.
It does not estimate decoded JSON memory. Connected observations and
Drive feed pages require a complete 200 response without Content-Range.
A projection still has to validate provider-specific coverage.

A 429 response pauses connected reads and Drive feed requests for that connection, grant and location
in this process. Other fresh entries remain usable. Integer Retry-After values
of one to eight digits are clamped to one second through one day. The fallback
is one minute. The table holds up to 1,024 deadlines. Coordinate quotas at the
gateway for multi-process deployments.

## Issue a reviewed command

Use [effect/dispatch!](../../src/ec/io/api/effect.ec) with a durable ledger
and a one-use approval. Generate a unique intent for each business action
and keep it stable through retries and reconnects. Bind the operation to a
trusted POST builder and a provider-specific confirmation predicate. See
`command-test!` in the [socket fixture](../../test/ec/api/broker_test.ec).

Keep the key from `access/intent-key` on the host. Read `effect/status`
after a timeout or restart. An uncertain intent may have succeeded upstream.
Verify its outcome independently before calling `effect/reconcile!`.
Keep it uncertain if the provider cannot establish the outcome. Never mint
a new intent just to recover a missing reply.

## Recover a private projection

For a running source and follower, see [Pull a private Datom projection](projection-relay.md).

Use separate durable Datom connections for the source log and the
internal follower. Install `datom.replica.apply/schema` on both. Run
`log/install!` on an existing connection before enrollment and upgrade
every writer. Assign a fresh stream to each authority partition. Keep
publisher metadata on the trusted host.

```clojure
(require '[datom.replica.apply :as log] '[datom.dbsp.replica :as replica])
(def stream "appointments.1")
(def owner (log/handoff! source stream 0 nil "host-a"))
(replica/publish! source stream 1 owner first-read)
(replica/publish! source stream 2 owner refreshed)
(def successor (log/handoff! source stream 2 owner "host-b"))
```

Only the host may issue a handoff. Authenticate the caller and derive the
owner there. The token records the expected stream, owner, starting position
and epoch. Anyone who can read the source can see these fields. A handoff
compares the previous token and the current position in the same writer
turn. If publication wins a race, catch up before transferring ownership.
Retry a lost reply with the original arguments. A delayed writer receives
`:writer-fenced`, even if it supplies the correct next position.

Supply a successful private `relationship/tick!` result to `publish!`.
The source computes changes against the stored predecessor. A changed
partition or a decrease in ledger basis stops the append. Start a new
stream when replacing the ledger or changing the authority partition.
Use `accept-page!` on the follower. Calling `commit!` for individual
patches skips the page's history check.

```clojure
(def after (log/position (log/committed-db! follower stream 0) stream))
(def page (replica/committed-page! source stream after 16))
(def acknowledged (replica/accept-page! follower stream page))
(def view (replica/recover follower stream (:high page)))
```

This example fits in one page. For longer histories advance from the
follower's durable position until it reaches the required floor. Each
page returns at most 64 patches from one synced basis. A repeated position
with the same contents is safe. On conflicting contents, stop and reconcile
the source history. Authenticate both endpoints and authorize the receiver
for the stream before sending any patch. This fence serializes writers at
one store. Two independent copies require an external quorum or a single
fenced storage owner before either can accept writes.

Each page carries digests for the history before and after its patches.
A follower checks the starting digest against its own receipt and
recomputes the ending digest before writing. Each patch commits
separately. If a follower crashes partway through, resend the page or
resume from its synced position. A `:prefix-conflict` means the same
position has different histories. Stop delivery and reconcile with the
trusted source even if both views show the same current rows.

A stream created without prefix receipts remains locally readable.
Start a new stream with a fresh reviewed tick to enable verified delivery.
Use strings for values named `nil`, `true` or `false`. The native term
codec assigns these atom names to literal values.

The last argument to `recover` is the minimum committed position required.
Recovery and page export both require a successful storage sync. After a
sync error, stop delivery and retry the original operation. The local
position alone can include a write whose sync failed.
Install its state as a replacement. For subsequent ordered patches use
`datom.dbsp.join/advance`. A gap or conflicting position requires recovery.
Treat every patch as private data. The follower stores historical projections
and cannot decide which results an app may see. Only the authorized host can
release a fresh result. Suppress output on any failed tick.

Run [scripts/qualify-datom](../../scripts/qualify-datom) from the checkout
root with a remote KVM builder. It requires remote builds for headless,
storage, process and guest checks. Only the small Chromium and physical
GPU probes run locally with the binary recorded by the headless job.
The probes require Node, Chromium and access to the GPU. Cached Nix
results can satisfy unchanged inputs.

The [local qualification script](../../test/scripts/durable/qualify.sh) checks
the native build, Chromium WASM, device execution and process recovery.
Run it from the checkout root with Node, Chromium, Python 3 and strace.

The [two-guest check](../../nix/datom-peers.nix) uses synthetic data and
short-lived TLS identities. Run `nix build -j0 -L .#datom-peers` with
a remote KVM builder. Keep authentication, stream authorization and
frame size limits at the transport boundary, before decoding. The
history digests alone cannot authenticate a sender.

## Plan a graph of reviewed operations

Run `ec run examples/datom-live/connections.ec` from the checkout root. The
[complete example](../../examples/datom-live/connections.ec) includes the
catalog, host bindings, mock broker, review actions and assertions.
Use `ec.io.api.operation/read-spec` for finite operations and
`ec.io.api.operation/describe` to inspect account labels and domains.

Call `relationship/graph` with up to 64 root strings and 16 stages.
A stage uses the root as its resource unless `:from` names an earlier
stage by zero-based index. Multiple stages can share one parent. Every
possible parent result must be accepted by its consumer. The planner
checks domains before fetching anything. Repeated requests share evidence.

Pass `run-graph!` a distinct-read limit and optional per-provider dispatch
limits. These apply to one tick. The host schedules a later tick when
`:deferred` is present. Pass the previous result back to resume. A
prior receipt remains subject to the current binding and approval.
`inspect-graph` reports local candidates and provider calls. It grants
no access. Use `trace-at` with the recorded basis to investigate a result.

For event-driven updates subscribe with `relationship/listen!` from
a dedicated process. Have trusted feed handlers call
`access/invalidate-read!` for affected resources. `next-graph!` waits
for ledger changes or the polling deadline. Stop with `d/unlisten!`.
Broker-side revocations can occur independently of the ledger. Recheck
before release and withdraw old results on failure.

## Release only the selected roots

Run `ec run examples/datom-live/authorized-work.ec` to follow a revocation
between the first read and the final disclosure. The host already knows
which task IDs the client can name. It wants to share their availability
without sending contact names, calendar slots or broker receipts.

```clojure
(def tick
  (ec.io.api.disclosure/subscribe ledger host query current-grant
    (fn [path] (= :free (last path))) 10000))
(tick 4 {"calendar" 1})
```

Use one owner process and one authenticated channel per subscription.
The host supplies `current-grant`. Return a stable nonempty string bound to
the principal, account set, authorization revision and coverage revision.
Read it from the current authority each time. Return nil when coverage
is partial, a page is missing, an upstream lease has expired or the
policy replica cannot prove it is current. Never reuse a revision after
revocation. A different revision needs a new subscription. Once the host
observes a different non-nil token, the existing subscription stays empty
even if a stale resolver later returns the original token. A nil result
clears the current answer and permits a retry under the same grant.
This protection lives in the host handle. Always acquire fresh authority
before creating a new handle after restart.

Return only the resulting frame. Its rows are a replacement set, with
additions and removals for incremental consumers. Send the empty frame
on deferral or failure too. Route the frame to the same authorized client
immediately. Recheck if delivery is queued. The final receipt check uses
zero provider dispatches. No later transport step can make an old decision
current again.

For a cooperating offline UI, call `ec.io.api.disclosure/display` with the
previous display state, last received frame and a trustworthy clock in
the same millisecond domain. Reevaluate at expiry, including while offline.
Keep the position after clearing the display. Clear the entire state when
the authenticated channel changes and discard late frames from the old
channel. An untrusted client may retain any data it has already received.
Keep writes on `ec.io.api.effect` and reconcile uncertain outcomes before
any new intent.

For the dedicated IndexedDB worker, convert each frame with
`ec.io.api.disclosure/browser-frame` and a fixed map such as
`{"one" 101 "two" 102}`. This emits a complete list of slot replacements
and deletions. Pass the returned `op: "selection"` and `kind: "snapshot"`
unchanged, adding the authenticated stream ID and request ID. Every
selection replaces all slots. It can skip positions, including when a
withdrawal arrives before an earlier frame. The worker refuses local edits
and older positions. An empty answer alone permits later updates. Send
`op: "revoke"` on permanent retirement and use a fresh stream ID after a
grant change.

Upgrade the worker before switching the host. Start a fresh stream for
the new operation. Existing editable `frame` streams still require
consecutive updates. Run `ec run examples/datom-live/browser.ec` to check
a missed frame followed by withdrawal and a Chromium worker restart.

## Send approved counts to a browser

Run `DATOM_COUNTS=1 ec run examples/datom-live/authorized-work.ec`.
Add `DATOM_BROWSER_TEST=1` for the IndexedDB restart test in Chromium.
The demo uses mock observations and passes only synthetic frames to Node.
Use a private authenticated transport for real data.

```clojure
(def counts
  (ec.io.api.disclosure/count-channel ledger host query current-grant
    (fn [path] (name (last path))) materialize {"free" 1 "busy" 2} 10000))
(counts 4 {"calendar" 1} nil)
```

Use the same authorization contract and single owner as for selected
roots. The grant must explicitly cover the aggregate, labels, task
population and the fact that changes over time are visible. Allocate
a different worker stream for each authorization lifetime. Never accept
the classifier, aliases or materializer from a client.

The host's `materialize` receives the complete private root-to-path map.
Use it to update the matching subscription and return the result of
`datom.dbsp.publication/materialize!`. The host recomputes one label per
authorized root and requires matching totals. It checks the dependency
graph, grants and expiry again after computation. A failed check produces
a clear frame. Send it even when the browser missed earlier frames.

The final argument to `counts` is the last applied public position.
Pass nil on startup or after a gap. Use only this channel's position.
Each snapshot replaces all slots. A delta requires a consecutive
position and a live base. The read-only worker stores the position
and numeric slots together. On an unavailable response clear the UI
and request a snapshot. Reevaluate at the returned deadline, including
offline. Clearing cannot retract information already disclosed.

### Clear rendered counts during a quiet connection

Serve [projection-view.mjs](../../packages/datom/src/browser/projection-view.mjs)
alongside the worker. Bind a dedicated text element to one stream.
Feed the worker's serialized replies, including errors, to the view
with the position from the corresponding input frame.

```js
import { projectionView } from './projection-view.mjs';

const counts = projectionView(document.querySelector('output'),
  rows => rows.map(([slot, count]) => slot + ' = ' + count).join(', '));
// For each authenticated frame, after the worker replies
counts.apply(frame.position, reply);
// On disposal, grant change or loss of the worker
counts.close();
```

The view accepts a fresh position once and clears on an unavailable
reply. Use a new binding for a new stream. Each display expires at the
earlier of its absolute deadline and its original remaining time on
the page's monotonic clock. A hidden or suspended tab may delay timers.
The view checks again on visibility changes and closes on page exit.
Use a trusted clock and allow for skew. This controls visible text,
not storage access or distribution of previously disclosed information.

Run `DATOM_GATEWAY_EXPIRY=1 DATOM_BROWSER_TEST=1 DATOM_GATEWAY_FAIL=move ec run examples/datom-live/gateways.ec`
to compare the normal stream with a second stream whose first frame
has a shorter local lifetime. The same provider grant covers both.

## Share a computation across views of one grant

Run `ec run examples/datom-live/readers.ec` for a dispatcher with four
views. One view falls behind during promotion, then again at withdrawal.

Use `:stage-readers!` on a `queued-counts` or `queued-workload` handle.
Batch only requests for exactly the same authenticated principal, grant,
scope, query, label mapping and task population. If the authority is
specific to one session or device, keep other sessions or devices on
separate handles. The host decides membership. A client cannot present a
ticket or select its grant.

```clojure
(def tickets ((:stage-readers! box) 4 {} 4))
;; In one ready connection's host-side callback
((:deliver! box) (first tickets) nil)
```

The first two arguments are the usual provider budget and limits. The
third is the number of readers, from 1 to 64. Assign one local ticket
to each view. Retain it until that connection is ready and deliver
immediately before sending. Never queue a released frame for a slow
reader. A new stage supersedes all outstanding tickets. Reused or
superseded tickets return nil. Clear the view and request a fresh
snapshot in that case.

Keep a separate `count-reader` per view and pass its own callback to
deliver the assigned ticket. This gives each browser its own sequence
without exposing delivery order on the host. Batch tickets always yield
complete replacements or clears on first use while current. The shared
handle serializes delivery checks. It releases the lock before the
caller sends any data. A slow authority lookup can still delay other
checks.

## Keep a counts reader across gateway changes

```clojure
(def poll! (ec.io.api.disclosure/count-reader #{1 2} [read-east! read-west!]))
(poll!)
```

Each callback requests a full replacement (pass nil for the applied
position). Bind every endpoint to the same reviewed client, grant
lifetime, slot meanings and quorum-controlled stream. Use a fresh,
authenticated request with a bounded timeout and no cached replies.
Return `:offline` only for a confirmed transport outage. A clear, missing
response, exception, expired snapshot, delta or malformed set of counts
clears that poll. Never translate an authorization failure to `:offline`.

Keep polling on the same reader through a handoff. It prefers the last
successful endpoint and numbers all output, including clears, in one
sequence. Apply each result to the same browser stream. Honor expiry
even while waiting for a response. Start a new reader and browser stream
on a grant change or reader restart. This is a snapshot reader for
current totals. It does not replay every edit.

For a live Chromium check use
`DATOM_BROWSER_TEST=1 DATOM_GATEWAY_FAIL=1 ec run examples/datom-live/gateways.ec`.
The reader sends each public result to the worker and waits for its
IndexedDB transaction. The fixture replays a delayed East snapshot after
West serves and checks that withdrawal survives a worker restart.

In the Unix example, East dies while a response is pending. On a
closed socket the reader waits up to 100 ms for its own supervisor
to confirm that exact process exited. The marker lives in a fresh
private directory for one run. Confirmation lets the reader try
West in the same poll. West must independently win ownership and
authorize a full replacement. Chromium checks the old position,
counts and original deadline before applying that replacement.
Set `DATOM_GATEWAY_UNCONFIRMED=1` alongside `DATOM_GATEWAY_FAIL=1`
to withhold confirmation. The reader clears before polling again.
Never infer process exit from a network timeout alone.

### Follow a specific handoff without process information

Run `DATOM_BROWSER_TEST=1 DATOM_GATEWAY_FAIL=move ec run examples/datom-live/gateways.ec`.
In this mode the supervisor sends no exit signal to the reader.
The trusted standby observes East's assignment before the move.

```clojure
(def before (gate/current! dir "dispatch" policy scope))
(def authorize-west
  (gate/successor-resolver dir "dispatch" policy scope "west" tasks nil before))
```

Bind this resolver to West's disclosure channel. Use a dedicated
authenticated endpoint for that transition and grant lifetime. The
reader knows this binding in advance. A closed East socket can then
trigger one fresh read from West within the poll. West must win the
very next assignment after `before`. Every release checks the current
owner and tenure, history coverage and normal provider authority.
West can advance its protected inputs within that tenure. A competing
advance by East before transfer requires a new observation and binding.
Never accept the preceding decision from an untrusted reader.

Keep the transition internal to one read callback. Return a clear for
an invalid response or failed replacement. Honor explicit clears from
East immediately. Keep enforcing expiry while waiting for West.
The local example uses private Unix sockets. The three-guest
`nix build -j0 -L .#datom-peers` rehearsal puts the reader and
Chromium on the witness guest. The reader connects to the two
gateway guests via [pinned TLS](projection-relay.md#read-a-public-count-snapshot).
The test powers off East with the second request pending and checks
that West can replace the original snapshot and withdraw the view.

Omit `DATOM_GATEWAY_FAIL` for a planned drain. Set it to `stall` to hold
the repair connection open without replying while both offices can
still contact the witness. West can queue a connection while warming
up. Only the majority owner may release a newly authorized response.
Queued requests must still respect the caller's own timeout, and the
UI must enforce the previous snapshot's deadline while waiting.

## Serve local assignments across a gateway change

When many tasks share a provider path, use one reviewed root per person.
The private sample must read the complete authorized task set from one
immutable basis and return `{:cut version :links {task person}}`. Refuse
unresolved assignments, unavailable inputs or more than 64 links.
A task with no owner is omitted only if the reviewed query permits it.

```clojure
(def channel
  (ec.io.api.disclosure/queued-workload ledger host query current-grant
    last materialize {"free" 1 "busy" 2} 10000 sample))
(def ticket ((:stage! channel) 4 {"calendar" 1}))
((:deliver! channel) ticket nil)
```

Here the last path value is the approved label. The materializer gets
both paths and the local sample. The host independently counts tasks
and checks that the result agrees. Deliver once, immediately before
sending. A superseded ticket returns nil. An expired or changed sample
clears the view. Keep tickets and samples inside the host.

Run `ec run examples/datom-live/gateways.ec` to see the additional
[majority check](../../src/ec/io/api/gateway.ec) around two durable
provider ledgers. Each office has a voter. A third process witnesses
the decisions. Use a dedicated directory stream per reviewed scope
and a trusted coordinator for changes. Use the same local task source
for the resolver and the sample. Include the gateway token in the
trusted grant revision. Require both that token and the existing
principal and policy checks. Missing evidence or quorum must deny
disclosure. A local provider approval alone cannot authorize a move.

If West already has permission to read and process the private inputs,
it can finish the join while East continues serving. Keep the activator
on that trusted host. Bind `west-authority` to West's own resolver for
the reviewed scope, including principal and policy checks.

```clojure
(def activate!
  (ec.io.api.disclosure/warm-workload! ledger host query west-authority
    last materialize {"free" 1 "busy" 2} 10000 sample 4 {"calendar" 2}))
;; After West wins the majority decision
(def channel (activate!))
((:deliver! channel) (:ticket channel) nil)
```

Preparation can call providers under the local broker grants. It produces
no client frame. Activation consumes the handle even if ownership is
missing. Delivery uses the original expiry, checks the provider evidence
without new provider calls, samples the tasks again and checks current
ownership. If the candidate is stale the first frame clears the display.
Use `:stage!` on that channel for subsequent requests. Discard an unused
activator when the principal or policy changes. A long standby needs a
fresh preparation before handoff.

The example uses `assign-through!` to protect an entire assignment
history. For a new stream, provision all three voters with
`(datom.replica.ballot/gateway-group "desk" ["east" "west" "witness"])`.
Each voter keeps a head and two reusable slots per stream. Follow
`current!` after a missed response. Keep audit history separately.
Existing `group` directories keep their original identity and history.
Never change a live stream's group or re-enroll missing voter storage.
The counts subscription window has a separate identity.

Supply the repair
source's actual name and epoch. The receiving replica must have the
same ordered prefix or a durable receipt for the exact previous cut.
An equal record count or a receipt for another epoch is insufficient.

```clojure
(def prior (ec.io.api.gateway/current! directory stream policy scope))
(ec.io.api.gateway/assign-through! directory stream policy scope prior
                                    "west" west-tasks 2)
(def authority
  (ec.io.api.gateway/resolver directory stream policy scope "west" west-tasks))
```

An authority check protects newly observed input by majority before
returning its token. Progress within an ownership period preserves the
token. Use `current!` immediately before a move or withdrawal. A racing
advance can win the same revision. On `:route-changed`, recheck the
current owner and repair requirements before retrying a decision.
Protecting a prefix records its identity. Replicate the edits themselves
before promising that a write can survive losing its original store.
If no replica has the protected history, the handoff must wait.

Existing `assign!` streams use up to 32 explicit edit IDs. Upgrade all
gateway processes first. Pass the existing decision to `assign-through!`
to check those IDs and switch to full-history coverage. Returning to
`assign!` on that stream is refused because it would drop the prefix.

For direct subscriptions, start a fresh authenticated browser stream
with a full snapshot after the move. Discard frames on the retired
stream. A `count-reader` keeps its own sequence across the change.
For global withdrawal, commit `withdraw!` first, recover any uncertain decision with `current!`,
then retire provider grants and browser streams. A closed directory
stream cannot reopen. The demo uses synthetic grants, a fixed task
population and trusted processes.

## Promote a standby after lost contact

On the replacement host, bind one supervised loop to the current
ownership period. Use the existing authenticated repair route as a
probe. Run a bounded repair round per tick. Return `:alive` on success
and `:unreachable` for a transport failure. Propagate local store and
invalid-page errors. Choose a cadence and miss threshold that allow
for network delay and normal repair latency.

```clojure
(def observed (ec.io.api.gateway/current! directory stream policy scope))
(def step! (ec.io.api.gateway/standby directory stream policy scope
             observed "west" west-tasks 2 routing-client probe! 2))
(step!)
```

Call serially. A nil result means keep monitoring. Stop on a decision
or exception. After an uncertain vote recover `current!` and verify
ownership before starting a new authorized channel. Pass nil for
`routing-client` only on a stream without a copy requirement.

The relay uses a 10,000 ms I/O budget by default. On the VM fixture's
dedicated standby route, `datom-relay pull --attributes --exchange-ms 1000`
shortens this budget. The corresponding `(exchange/page-client socket 1500)`
limits how long the reader waits on a silent local relay. The default
receive timeout is 15,000 ms. These settings apply to all requests on
that route, including initial catch-up. Select them from measurements
of healthy page transfers. A socket receive timeout is an idle limit.
Name resolution, queued requests, scheduling and quorum calls can all
add time to observed recovery.

A partition can produce false suspicion. The standby needs a majority
and coverage of the latest protected input. A changed tenure, even
with the same owner name and source epoch, invalidates the monitor.
A live former owner still has to check authority on every delivery.

## Require a second durable copy before releasing progress

Run `ec run examples/datom-live/disk-loss.ec`. It removes only its
temporary source stores. Each directory simulates one failure domain.
In deployment the trusted host must place replicas on independently
recoverable storage and verify that placement. Different names, paths
or certificates alone cannot establish it.

For a replicated stream, pass a routing client as the last argument of
both `assign-through!` and `resolver`. Use a dedicated durable routing
outbox. Set the copy count to at least two. For example, with a local
West gateway and a remote spare, prepare the membership like this.

```clojure
(def home (assoc (route/local west policy "west" "zone-a")
                 :repair-source ["west" 2]))
(def peer (route/remote-copy "spare" "zone-b" 1
                             (exchange/page-client private-socket)))
(def copies (route/client outbox policy "dispatch" directory 2))
```

Here `directory` is a trusted function returning a current epoch and
the vector `[home peer]` under `:nodes`. Use a higher epoch after any
membership, endpoint identity or domain change. Do not silently
replace a rolled-back receiver under the old repair epoch.

On the spare, bind `repair/serve-coverage` for `["west" 2]` and
`["spare" 1]` to a dedicated `exchange/serve-page!` listener.
Pin both ends of the private attributes relay to the digest returned
by `repair/coverage-endpoint` for those same arguments. The spare
must first pull the edits through ordinary repair. Confirmation
does not copy data. Use a fresh authenticated exchange for each
request. The answer is specific to the source and receiver epochs,
policy, position and prefix.

Assignment and each new protected head require the requested number
of domains. A pending copy or membership change prevents promotion
or progress. After repair, reread the majority decision before retrying.
An unchanged head relies on its previous confirmation, so it can
remain readable during a peer outage. A withdrawal still needs the
voters and does not wait for copies. The stricter mode cannot silently
drop its copy requirement. Monitor replica health separately and
replace lost copies promptly. The gate protects the assignment inputs.
It does not back up the provider ledger or grant authority.
