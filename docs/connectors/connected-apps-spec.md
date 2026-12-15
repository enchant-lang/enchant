# Connected apps interface · proposed version 1

[Architecture](connected-apps.md) · [Qualification](connected-apps-plan.md) · [Executable subset](../../packages/integrations/src/preview.ec)

This document defines the target contract. Run the [Settings fixture](../../examples/api-settings/README.md) or the [broker and Datom read harness](read-harness.ec.org) to exercise the implemented subset. Names in the following examples describe the proposed public interface.

## 1. Application boundary

```clojure
(def free-hour
  {:operation "calendar.free" :account "home" :resource "primary"
   :args {:day "2027-01-14" :minutes 60}})

(api/need free-hour)
;; => {:status :needs-consent :action :open-settings :ref "r_42"}

(api/invoke! free-hour)
;; => {:status :ok :value {:start "2027-01-14T14:00:00Z"} :receipt "e_72"}
```

`need` inspects current readiness with zero provider traffic, charges or prompts. A host-owned UI action can open a review. `invoke!` repeats every authorization check. A readiness response or receipt grants no authority. A batch preflight resolves a manifest against one catalog and policy basis. Background jobs can return a pending result and signal the local inbox under rate limits.

Use bounded versioned data across VMs. Follow [auth.boundary.protocol](../../packages/auth/src/boundary/protocol.ec) for portable frame restrictions. The external representation uses closed string keys and registered enum values. Decode only known literals to keywords. Reject duplicate keys, unknown fields, excess depth or size and invalid UTF-8. The proposed metadata request limit is 64 KiB. Pass large payloads through a separately authorized bounded stream.

| Field | Rule |
| --- | --- |
| `operation` | Required installed public ID. A package revision is pinned by the host. |
| `account` | Opaque account alias from the user's eligible set. Omission may resolve only a deliberately configured default. An explicit unknown account ends resolution. |
| `resource` | Validated public selector or opaque handle, resolved within that account. Never accept a caller path as a destination. |
| `args` | Closed operation-specific domain. Explicit constraints on byte length, count, nesting and units. |
| `idempotency` | Required for replayable writes. Scoped to principal, operation, account and canonical intent. Same key plus different intent is a conflict. |
| `deadline` | Caller may shorten the host budget. The trusted host sets the absolute deadline. |

The host supplies space, principal, workload, realm, capability, app version, policy, locale and clock. Exclude identity assertions, credentials, callback URLs, hostnames, arbitrary headers, role, execution profile, code and approval flags from requests.

### Public outcomes

| Situation | App result | Trusted UI action |
| --- | --- | --- |
| Provider or operation unavailable | `:missing-operation` | Search reviewed packages or suggest service |
| Provider present with incompatible revision | `:unsupported-version` | Show reviewed update |
| Multiple eligible accounts or unknown alias | `:missing-account` | Choose eligible account |
| Absent or expired connection | `:needs-account` | Sign in or reconnect |
| Approval required | `:needs-consent` | Review exact selection |
| Team review outstanding | `:pending` | Show status or withdraw |
| Denied, revoked or managed restriction | `:blocked` | Explain relevant policy, suppress repeated prompts |
| Ready | `:ready` | Enable feature |
| Successful call | `:ok` | Show projected result and receipt |
| Temporary outage or budget exhausted | `:unavailable` | Show a safe retry time when known |
| Send may have happened | `:uncertain` | Reconcile by receipt |
| Invalid input, unexpected result or stale view | `:invalid-request`, `:invalid-result`, `:stale-view` | Correct input, report provider mismatch or reload |

The UI resolves stable action IDs locally. References are opaque, short-lived and bound to the authenticated subject. Keep provider error bodies, other users' account existence, shell commands and raw paths out of responses. Diagnostic traces have an allowlist and the same disclosure policy.

## 2. Provider packages

A package includes public metadata, declared auth strategies, versioned operations, a trusted adapter and a qualification bundle. An app may express a dependency. Only the installation authority can bind an adapter and its allowed destinations.

```clojure
;; Illustrative declaration for a service that returns a count directly.
{:provider "tracker" :revision "3"
 :origins {"primary" "https://tracker.example"}
 :auth {:profile :oauth-browser :registration "tracker-desktop"}
 :operations
 {"tracker.count"
  {:effect :read :title "Count open issues"
   :fields [{:id :project :label "Project" :domain (v/one-of "atlas" "harbor")
             :disclosure :resource}]
   :resources [:project]
   :request {:origin "primary" :method :get
             :segments ["projects" :project "open-count"] :redirects :deny}
   :result {:codec :json :select ["count"] :domain (v/int-of 0 10000)}
   :limits {:response-bytes 16384 :attempts 1 :timeout-ms 5000}
   :retention :receipt-only}}}
```

### Compile and install

1. Load code only from the trusted package build. Imports from API descriptions produce inert draft data. Resolve external references under a controlled build policy. A schema can describe a payload and still omit authorization, cost, privacy and replay semantics.
2. Validate unique IDs, input coverage, exact origin and method, segment encoding, allowed query/header keys, result projection, effect, provider scopes, auth profile and every budget. Require locale-independent canonical codecs. Reject ambiguous, unbounded or unsupported declarations.
3. Derive public operation descriptors, forms, adapter bindings, policy facts, route matching, fixtures and tests from the same declaration. Bind hashes of the normalized descriptor, source, executable adapter, validator and projection to a signed installation revision. Verify projection parity on both runtimes. Never send executable generators or adapter functions to a browser.
4. Pin revisions on activation. Changed destination, permissions, input meaning, effect, projection or identity require fresh review. Keep older revisions available for explaining receipts. A rollback fences existing leases and never restores revoked rights.

| Integration | Minimum reviewed work |
| --- | --- |
| Simple JSON, form or fixed binary endpoint | Declarative method, destination, fields, auth, result codec and limits |
| Existing SDK | Reverse match route, method, canonical target and decoded body to exactly one operation. Reject ambiguous matches. |
| Streaming or paged API | Framing, completion markers, cancellation, page bounds, redaction, usage and commitment strategy |
| Subscription or provider-specific API | Auth, refresh, request decoration, classification and pricing evidence in provider methods |
| Custom protocol, CLI or browser | Separately admitted bounded executor with a declared result profile and a proven host boundary |
| Unknown API | Record a suggestion or a local draft. No execution until a reviewed package is activated. |

A user-supplied key can connect a supported key-only service through secure intake. A custom destination needs a new reviewed provider binding. An “any API” feature means an extensible package system. It does not imply sending an existing credential to an arbitrary URL.

## 3. Settings and identity

Settings uses a separate control capability. Its scoped views are `apps`, `connections`, `requests`, `permissions`, `activity` and `catalog`. A view contains a basis, stable resource references, host-authored copy, typed public form descriptors, permitted actions and explanation codes. Views omit encrypted blobs, lease IDs, token fragments, auth codes and callback state.

```clojure
{:request "r_42" :revision 8 :space "personal"
 :app {:id "daybook" :title "Daybook" :publisher "Example Studio"}
 :operation "calendar.free" :connection "c_3" :resource "primary"
 :shares ["Availability only"] :sends ["Selected calendar" "Day"]
 :actions [:once :allow :deny]}
```

Mutations take action, target ID, expected revision, decision-specific constrained fields and a deduplication ID. The server resolves the actor, reconstructs the subject and canonical operation, rechecks policy and requires an exact revision. A repeated identical mutation returns the original receipt. A conflicting or stale mutation returns a fresh-view action. Never trust a submitted rendering or action list.

| Actor | Can do |
| --- | --- |
| Application | Inspect its own needs and invoke admitted operations |
| Owner | Choose an eligible account, begin sign-in, suggest, request, withdraw, narrow, deny, revoke |
| Installation administrator | Manage reviewed provider packages, ceilings and submitted requests in the assigned space |
| Credential authority | Confirm provider identity, issue and invalidate leases, attest refresh generations |
| Executor | Redeem its own single-use lease, report attempts, deliver authorized projected outputs |

Managed approval requires both the owner's request and current policy. Host-issued account proof is required for linking. Policy may additionally require owner confirmation after team approval. A stale request cannot resurrect authority after withdrawal. Reopening review has no effect on consent until a new decision.

### Authentication strategy

* Browser OAuth uses a provider-specific registered public client, system browser, short-lived single-use state bound to the initiating session, PKCE, constrained callback, issuer and account verification. Request the least provider scopes and show any excess. Device authorization is an explicit provider strategy.
* Confidential client credentials live at an authorized service. Desktop distribution contains public client metadata only. Enterprise registration is an admin task. Unsupported registrations surface their own setup action.
* Key intake is write-only, outside UI state snapshots, logs, history, Datom and clipboard helpers. Verify the account with a low-impact provider check. Record issuer, tenant and immutable subject or reviewed key identity separately from the display label.
* Fence by connection incarnation, credential version, grant generation and policy epoch. Coordinate concurrent refreshes per credential. A stale response cannot overwrite a newer refresh. Reauthentication that changes the account requires a new binding. Pause immediately invalidates leases. Local removal and remote provider revocation have separate outcomes.

## 4. Admission and execution

```text
decode → identify → resolve installed operation and account → validate
       → authorize and reserve → issue bounded lease → execute → settle
```

One pipeline serves native operations, SDK routes and scheduled acquisitions. Make protocol-specific parsing and result serialization the only variations. Keep pure planning independent of credentials.

1. Derive identity from the host. Require a host-bound capability for restricted realms. A process name, command line, file path or client-provided realm label is diagnostic metadata. Policy load failure rejects managed traffic.
2. Normalize before matching. Validate a single interpretation of method, target, framing, body and headers. Empty allowlists deny. Reject unrecognized encodings and conflicting selectors. Drop caller authentication and routing overrides. Enforce egress policy on final canonical data for every transport before attaching trusted credentials.
3. Effective permission is the intersection of verified subject rights, active connection and resource grants, operation contract, tenant ceiling, user consent, remaining budget and time. Derive auth facts from one correlated tuple. Prevent combining an account right from one grant with a resource from another.
4. Atomically check generations, spend one-use authority, reserve cost and record the decision before I/O. Use a serialized owner or transactional compare-and-set. A second contender has to observe the first spend. A stopped writer or unavailable mandatory journal blocks new effects.
5. Issue a short-lived request-bound lease to a trusted executor. Bind destination, canonical intent digest, verified subject, operation revision, allowed result, budgets and epochs. Recheck before dispatch and release. Secrets only enter the trusted transport. Validate destination, TLS and explicit local profiles. Honor cancellation and backpressure.
6. The provider classifies outcomes. One request-wide budget bounds all attempts, refreshes and fallback. Reuse only equivalent credentials. Retry only a known-safe precommit failure. Never replay an ambiguous effect or a committed stream. Preserve partial results, status, commitment, upstream usage and uncertainty separately.
7. Validate and project the response, including headers. Restrict unexpected encodings, enforce output limits and handle split bytes safely. Streaming profiles require a chunk-safe projection and lease checks before releasing bytes. Stop delivery on revocation. Already delivered bytes and dispatched writes are irreversible.
8. Settle reservations by execution ID, publish sanitized facts and reconcile interrupted attempts on recovery. Missing evidence is recorded explicitly. Notifications can lag behind the mandatory journal.

## 5. Datom and Veritas

| Logical record | Identity and content |
| --- | --- |
| Operation | Provider ID, operation ID, digest, public descriptor, effect and disclosure |
| Connection | Space, opaque ID, verified identity reference, display label, incarnation, state, version |
| Access request | Correlated subject, operation revision, selected resource, connection, purpose, status, expiry and revision |
| Grant | Exact request scope, duration, bounds, generation, revocation and decision provenance |
| Execution | Request identity, basis, policy epoch, grant generation, attempt IDs, reason, timing, status, cost evidence |
| Observation | Connection, scope, grant generation, canonical query, freshness, coverage, completion and allowed projection |

Use tenant-separated stores or mandatory scoped reads and writes with trusted query construction. A client cannot issue arbitrary Datalog over control data. Apply current read authority before serving historical projections. Minimize resource identifiers and use opaque references where identifiers themselves disclose information. Persist receipt metadata by default. Payload retention requires a declared purpose, duration, deletion process and approved projection. Never journal raw credentials, unfiltered errors, headers, arguments or prompt bodies.

A Datom watch can invalidate Settings views. Notifications carry references and basis only. Reads reload an authorized projection. Live admission consults current authority even if the UI is stale. Versioned policy and decision provenance explain a past decision without replaying the external effect.

Use Veritas domains in both directions. Generate valid examples and boundary failures, validate real projected results, synthesize contract mocks when supported, replay lifecycle histories against independent reference models, and use socket fixtures for byte framing and cancellation. A generated fake verifies contract consistency. It cannot establish provider behavior. Preserve modality, runtime, revision, coverage and counterexample in qualification evidence.
