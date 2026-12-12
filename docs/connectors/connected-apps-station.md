# Connected apps on Workstation · pilot contract

**Working desktop and Station integration** · [Manage keys and Google sign-in](connections.md). The designs below cover the broader permission prototype.

**Proposed integration.** The hosted Loom demo uses fictional data. This contract defines the first managed vertical slice for Ora Hub. The user-facing operation is “Count open issues in this repository”. Pull requests are excluded. Return an integer, observation time and receipt. If the provider cannot establish an exact count, report incomplete coverage. Never return issue content or silently substitute a different credential.

## Authority and ownership

| Decision | Source of truth | Failure behavior |
| --- | --- | --- |
| Signed-in human and workspace | Station's verified ingress | Reject an unknown principal |
| Calling app and tenant | Host-installed workload capability | Reject an unknown workload or unsupported identity strength |
| Available operations | Pinned, reviewed Enchant package projection installed by the operator | Reject unknown digests, codecs or origins |
| Consent | Connected Apps authority writer for this installation | Keep a fresh revision per exact selection |
| Organization ceiling, eligible accounts, pause and rotation | Station policy and vault | Deny on stale or unavailable policy |
| HTTP execution, recovery, quota and usage | Station gateway | Preserve one request budget and one accounting journal |
| Personal credentials | Local OS-backed owner on the device | Never consulted during a managed call |

A human opening the controls through Station and an app asking to use them are distinct principals. A tailnet login authenticates the visitor to a demo. It supplies no application credential or provider rights. The workstation UID remains useful for eligible account resolution. It alone cannot attest which app inside a shared runtime issued a request.

## Only three interfaces cross boundaries

**1. Settings control.** The desktop shell or authenticated Station component loads a public view. The server supplies available actions, opaque choices, reason codes and a revision. Submit a choice by ID. Bind the authenticated human to the request on the server. Verify Origin, session, application binding and anti-replay state. Role selection is absent from the client protocol.

```clojure
;; Settings → authority
{:v 1 :op :decide :request "req_7" :expected 3
 :action :once :mutation "decision_1"}
;; Public receipt
{:status :recorded :request "req_7" :revision 4}
```

A selector lists eligible opaque references with public labels and scopes. It needs a read-only metadata projection. Calling the vault's credential resolution endpoint to populate a picker would issue a lease, expose material and potentially create a pending request. The resolver is exclusively for execution.

**2. App invocation.** An installed capability calls the same operation on either host. Bind the space when issuing the capability. The app never supplies a UID, principal, server, provider URL, path, role, account owner or header. The selector is an opaque reference previously offered to the user.

```clojure
{:v 1 :op :invoke :operation "github.count"
 :account "acct_4" :resource "repo_8" :request "call_29"}
;; Projected result
{:status :ok :value 7 :observed-at 1797000000 :receipt "exec_19"}
```

**3. Execution.** The authority sends a trusted gateway adapter a single-use permit bound to the execution ID, principal, workload, operation digest, account incarnation, canonical resource and argument digest, policy epoch, expiry and result contract. Use a private authenticated channel. The adapter verifies and consumes it before dispatch. Keep the vault's existing private request/reply protocol between gateway and vault. Raw responses stay in the trusted executor. Station receives one accounting settlement per execution and one correlated entry per attempt. The public receipt contains only approved fields.

## Existing seams in Ora Hub

Paths are relative to `~/code/products/ora-hub/workstation`.

* `vault/src/station_secrets/server.bl` gates resolve, active and result by peer UID. Keep that list narrow. The Settings process must stay off it.
* `vault/src/station_secrets/vault.bl` resolves personal before shared when a slug matches both. A reviewed account must pin credential ID, owner scope and incarnation. Add an exact resolver or verify an exact match inside the adapter before any provider send. A moved default or reused slug cannot redirect a grant.
* `gateway/src/gateway/broker.bl` returns secret-bearing material from resolve. Keep this map out of app RPC, Datom, UI state, logs and error reports. A metadata interface needs its own positive field list.
* `gateway/src/gateway/server.bl` owns relay and active checks. The existing vault route forwards general HTTP. The pilot additionally needs a trusted operation executor, fixed request builder and projection before any raw response is forwarded. Never send a count-only app the general proxy response.
* `gateway/src/gateway/accounting.bl` owns usage. Import a reference into the decision receipt. Reconciliation joins by execution ID and retains missing or partial evidence.
* `live/secrets.js` and `live/gateway.js` supply navigation and existing account administration. Mount the Loom control view behind the same Station ingress. Avoid implementing a second policy engine in the Station client.

## VM acceptance before enabling a real account

Use a disposable Workstation profile on Build. Verify KVM access inside the chosen build sandbox before placement. Supply fixture credentials only. Run as separate app, human-control, authority, gateway and vault identities. Use a controlled upstream and no public provider traffic.

| Scenario | Required observation |
| --- | --- |
| Inspect availability and open Settings | Zero leases, sends, pending mutations or costs |
| Two simultaneous attempts spend one use | One admission and one logical execution |
| Personal and shared accounts reuse a slug | Only the selected account is used, or zero sends |
| Withdraw during review or rotate before dispatch | Stale command refused, zero sends |
| Revoke after dispatch | Result withheld, attempt settled, no replay |
| Provider returns extra fields or incomplete pagination | Exact projected count or explicit incompleteness, no raw payload |
| Gateway unavailable or policy digest changed | No local fallback, no use of a wider route |
| Gateway exits during settlement | One durable receipt, reconciled attempts, no double charge |
| Inspect browser state, app replies, logs and Datom | No secret, raw lease, auth headers, issue text or unapproved request bodies |

Check direct, SDK and scheduled callers against the same decisions. A raw SDK route that cannot meet the projection contract remains a separate permission. Keep the managed pilot disabled until these tests pass and the operator admits the package.
