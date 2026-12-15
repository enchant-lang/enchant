# Connected apps in Enchant

[Build and test a cached API read with Datom](read-harness.ec.org)

**Working desktop and Station integration** · [Manage keys and Google sign-in](connections.md). The designs below cover the broader permission prototype.

**Architecture proposal and Loom prototype** · [Settings source](../../examples/api-settings/settings.ec) · [Run the demo](../../examples/api-settings/README.md) · [Interface and invariants](connected-apps-spec.md) · [Workstation pilot](connected-apps-station.md) · [Rollout](connected-apps-plan.md)

Sam installs Daybook. It wants a free hour tomorrow. Settings shows **Daybook → Calendar → My calendar → Check free time**. Sam can sign in, allow one lookup, allow future lookups of the same kind, or decline. Daybook receives availability. It never sees a password, key, event title or attendee list.

At work Sam chooses **Ora Hub → Studio**. An administrator can preauthorize that exact use or review a request. The same app can explain that it is waiting. If the company has no calendar connector, Sam can suggest it. Opening Settings, suggesting a service and granting access each have distinct effects.

## One operation, many views

A reviewed operation describes the smallest result a person would reasonably grant. A provider package binds it to a transport. A connection names the external account. An authorization names who may use that connection for the operation, under which constraints. An execution spends authority and produces evidence.

```text
 App · REPL · SDK adapter · scheduled job                Desktop · Station
                │                                         │
       bounded operation request                 view / decide / revoke
                │                                         │
                └──────────── host authority ──────────────┘
                     verified subject + installed catalog
                     pure validation and access decision
                         │                      │
                  execution lease           Datom facts
                         │                      │
             trusted executor + vault      scoped projections
                         │                      │
               upstream / existing Ora     activity · relations
               gateway / fixture           receipts · pending
```

The user approves an operation with a stated disclosure. For example, an issue count and a list of issue texts are distinct operations even when backed by the same upstream path. Include both **what the provider receives** and **what the app gets back**. When a provider gives Enchant a wider OAuth scope, show that separately. The trusted adapter enforces the narrower application promise.

### What each layer owns

| Layer | Responsibility | Reuse |
| --- | --- | --- |
| Host | Trusted user, workspace, installed app identity, tenant, private capability handles, storage facilities, cancellation | VM authority and session infrastructure, OS peer identity, native host capabilities |
| Catalog | Immutable reviewed operation revisions, supported execution profiles and forms | [Veritas generators](../../packages/logic/lib/veritas.ec), Ora's Station catalog compiler pattern |
| Decision | Resolve the named account, intersect permissions, return a reason and next action | [auth](../../packages/auth/src/auth.ec), signed rights, pure rules |
| Credential owner | Connect, verify account identity, renew once, lease, pause, rotate, disconnect | [credential.session](../../packages/auth/lib/credential/session.ec), [sealed store](../../packages/auth/lib/credential/store.ec), Station vault |
| Executor | Fixed destinations, validation, DLP, cost reservation, delivery, result projection | [ec.io.http](../../packages/ec/src/io/http.ec), Ora gateway recovery and metering |
| Evidence | Scoped decisions, requests, attempts, usage, bounded observations and change feeds | [Datom](../../packages/datom/src/datom.ec), [integrations.sync.observation](../../packages/integrations/src/sync/observation.ec), existing accounting journal |
| Settings | Trusted review, account picker, missing service requests, activity, remediation | The same view data for a desktop shell, terminal and Station component |

Keep provider semantics in Enchant packages. Native hosts supply general authority, byte streams, peer identity, secure storage and time. A private broker capability is installed by the host and scoped to its realm. App code cannot choose the privileged endpoint or mint a caller statement. The VM host may intercept an [effect](../../packages/compiler/lib/effect.ec) for tests. Every production handler rechecks authority independently.

### What gets unified

**Veritas describes values.** Each reviewed field has a domain and a disclosure policy. A finite domain can yield a picker, complete membership check, generated requests and a test matrix. The prototype uses `gen-enumerate` on small domains and rejects unsupported ones. A large or open domain needs a total bounded validator and matching codec. Sampling gives test evidence only. Unknown validators, unconstrained outputs, unsupported auth and ambiguous routes prevent activation.

**Datom describes facts over time.** A connection, account choice, consent, denial, grant generation, attempt and usage record have separate identities. A request for access can be resolved by a decision and traced to the operation revision that justified it. Metadata projections let a user ask what is connected, what can read this calendar, why a request was refused, and what changed last Tuesday. Only the credential owner handles secret material.

**Authority controls effects.** A live call has a budget, an identity and an explicit admission point. A query against a database value stays reproducible. Use an explicit acquisition or synchronization step to populate a relation. A query planner may propose a bounded batch of missing reads for an authorized acquisition session. Re-evaluating a query, refreshing a dashboard, joining a relation or replaying history spends zero external authority. Writes are explicit commands.

This is the practical boundary between [An API is a relation](an-api-is-a-relation.md), [account-scoped reads](accounts-and-credentials.md) and costly external actions. A real, authorized observation can feed a universal connector fact, domain attributes and service-specific extensions using [the three tiers](three-tiers.md). The same operation can power a one-shot result for a person who never wants a mirror.

### What stays separate

* A provider permission, a user's consent, an app's right and a workstation ceiling can all differ. Effective authority is their intersection. A broad UID grant cannot silently override a narrower managed app policy.
* Account identity is stable across token refresh. Consent names the verified account. A capacity pool may switch only between explicitly equivalent credentials for that identity, cost policy and purpose. Never substitute a personal account for a work account.
* Stored observations have a separate retention and read policy. A historical answer is evidence of a past event. Authorization to read it is evaluated today.
* A service suggestion, a connection and a grant have separate lifecycles. Installing a catalog entry creates zero rights. Reconnecting a different identity requires a fresh choice.
* An SDK route has the permissions its adapter can actually enforce. A generic raw response cannot carry the label “count only”. High-risk unrestricted routes require a separately identified advanced profile and explicit policy.

## Two installations

### This device

Run the account owner behind a private local host interface. Use the OS credential service or an isolated sealed store with user-presence unlock. Keep private browser flows and key entry in the trusted shell. The Settings UI shows account name, provider, last use, scopes, current apps, pause, reconnect and remove. Copyable values are public references only.

A user-mode broker is useful for ordinary apps and accidental exposure. A hostile native process with the same OS privileges can compromise that boundary. Require a sandboxed application identity and separate protected credential owner for strong per-app isolation. Show the actual boundary in Settings. Where only a UID is available, offer an honest user-wide capability or refuse a policy requiring app identity.

### Ora Hub

Authenticate the Station principal and workload through existing trusted ingress. Bind the installation to a specific workspace and vault. Use the same review view and actions with an administrator queue. The client cannot select its own role. A viewer sees only eligible connections. A user may narrow or revoke consent even when a broader organization grant remains.

Use the following seams in `~/code/products/ora-hub/workstation`.

| Existing seam | Integration |
| --- | --- |
| `credential-broker/src/station/connections/definitions.bl` | Reuse operation metadata, domain-backed forms, fixed execution profiles and projection equality checks. The laboratory is reference code. |
| `vault/src/station_secrets/vault.bl` | Resolve named personal/shared credentials and explicit defaults. Map missing references to pending work. Preserve generation, epoch and active lease checks. |
| `gateway/src/gateway/broker.bl` | Adapt resolve, active and result within the trusted executor. Keep secret-bearing replies inside that process. |
| `gateway/src/gateway/{retry,credentials,server}.bl` | Preserve provider classification, refresh coordination, recovery budgets, cancellation and commitment rules. |
| `gateway/src/gateway/{accounting,usage,cost}.bl` | Keep the journal authoritative. Link attempts to a decision ID. Preserve unknown usage and subscription versus metered costs. |
| `protected-access/README.org`, `nix/gateway.nix` | Pin closed projections and origin restrictions, separate control and runtime users, qualify network isolation. |
| `live/secrets.js`, `live/gateway.js` | Render the scoped public view inside Station. Send decisions through the existing authenticated control path. |

The shared gateway and protected pilot have different trust profiles. Publish only the operations each deployment can enforce. A managed outage yields an unavailable result. A personal broker never takes over a managed request.

## The everyday experience

1. **Install.** A signed app manifest declares optional and required operations. Show supported, missing, restricted and already available features together. Avoid interrupting sign-in until a feature is used.
2. **Choose.** List verified accounts using recognizable names and workspace badges. Display the account before consent. Ask when ambiguous. A deliberate change starts a separate review.
3. **Connect.** Open the provider's sign-in page in the system browser. Offer a device flow where supported. For key-only services use a dedicated write-only secure field. Clear it immediately. The app never asks for a key or a file.
4. **Review.** Name the app, publisher, service, selected resources, data sent, result shared, duration, spending ceiling and reversibility. Default to the smallest useful grant. Show a specific confirmation for destructive or paid actions.
5. **Resume.** Return a structured status. A suspended Enchant read can offer an explicit retry after consent. A queued write needs its original intent, an unexpired confirmation and a deduplication policy. An ambiguous send goes to reconciliation.
6. **Control.** A list of all active permissions stays visible across picker changes. Allow withdrawal, pause, revoke and disconnect. Explain which apps will stop and whether previously returned data remains.
7. **Missing service.** Show “Trail Guide needs a weather service.” Offer a reviewed catalog search or a request containing just the app and service names. Preview before sending. Provide cancel, deduplication and status. Never send the original payload or auto-install suggested code.

Aim for keyboard operation, readable focus, text status alongside color, screen-reader announcements, localizable actions and phone-width Station panels. Untrusted app copy cannot replace host-authored permission text, icons or destination labels.
