# Shipping connected apps

**Working desktop and Station integration** · [Manage keys and Google sign-in](connections.md). The designs below cover the broader permission prototype.

[Architecture](connected-apps.md) · [Interface](connected-apps-spec.md) · [Loom demo](../../examples/api-settings/README.md)

**First release target.** Install an app, connect a supported account using a browser, approve an availability lookup, use it once, inspect its receipt and revoke future access. Repeat in Station with a managed account and an independent approver. A missing operation is an actionable state on both hosts. Neither app receives a provider credential.

## Milestones and exit conditions

### 0 · Evaluate the interaction offline

Use the demo to check if people can identify which account they are using, what leaves the device, who gets the answer, how long access lasts and how to stop it. Test a missing service, a team refusal, and two calendars with different permissions. Verify that a person who declines can still use the rest of the app. Record friction before committing to a native shell layout.

### 1 · Establish the authority boundary

**Runtime and auth.** Give each admitted application an opaque host capability. Specify inheritance and attenuation for child realms and workers. Pin the broker transport outside app control. Restrict policy and package loading to trusted sources. Bind user, tenant and workload independently of request data. Reuse VM authority checks and qualify equivalent native behavior.

**Exit.** Two tenants of the same process, two programs of one user, a restricted realm and an unknown client are distinguished to the degree the host claims. Unsupported distinctions fail closed. No inherited authority after realm teardown or capability revocation. A user-wide profile says so in Settings.

### 2 · Compile the package and decision once

**Connector and Veritas.** Publish the versioned public descriptor and codec registry. Produce an operation map, typed forms, SDK reverse matcher, auth fact builder, fixture corpus and conformance report from reviewed packages. Start with a deterministic availability fixture, a fixed JSON metadata service and an incremental text stream. Compile on both VM and native Enchant. Extract the reusable pieces from Station's catalog compiler.

**Exit.** Equal admitted inputs and projected results on each runtime. A new finite read service needs a declaration, reviewed adapter and examples. Unsupported codecs fail installation. Widening the scope or changing the provider invalidates old consent. Add missing-service deduplication, withdrawal, package activation and an explicit prompt to review.

### 3 · Make admission durable

**Datom and credential owner.** Add an isolated per-space authority writer. Persist request and grant revisions, policy epochs, connection incarnations, attempt reservations, decisions and settlement receipts. Coordinate renewals by generation. Implement current-authority checks on historical queries and retention jobs.

**Exit.** Race two workers for the last use. Only one dispatches. Crash before send, after send and before settlement. Reopening never replays an ambiguous effect. Withdrawal races approval, rotation races refresh and revocation races a response. Journal failures are visible. A result with a stale generation is withheld.

### 4 · Qualify one personal connector

**Personal host and Settings.** Implement secure local account ownership, browser sign-in and provider identity verification. Choose a provider with an available desktop client registration and a low-impact test account. Make account selection, narrowly scoped grants, pause, reconnect, disconnect and receipts usable without a terminal. Add one key-only provider through a separate secure intake surface. Run the same contract against a loopback fixture before any live qualification.

**Exit.** The app has no key or OAuth setup. Review shows provider scope separately from app disclosure. No credentials in app memory, lifecycle events, diagnostics, Datom, browser history, crash reports or UI state. Expiry, cancellation, missing registration, ambiguous identity and offline use have visible recovery paths. Test keyboard, screen reader, zoom and phone layouts.

### 5 · Plug into Ora Hub

**Station and gateway.** Add the managed decision adapter behind existing Station ingress. Project three operations from the same catalog, map account references to Station vault leases and join receipts to the gateway journal. Run a comparison on recorded sanitized fixtures with provider I/O disabled. Keep Station's current execution and accounting paths authoritative.

**Exit.** Review every difference in route selection, policy, DLP, fallback, retry, metering and receipts. No duplicate upstream attempt during comparison. Run the protected profile with a dedicated test identity, explicit ceilings and a fixture provider. Require independent deployment approval before a private canary. Loss of the vault or administrator channel never routes a request to a local account.

### 6 · Broaden coverage by risk

Qualify SDK streaming, pagination, subscription adapters, service identities and paid operations separately. Add reversible writes with deduplication and reconciliation before irreversible actions. Treat browser automation and unrestricted transport as distinct capability classes. Preserve an advanced low-level API for reviewed development tools. A generic SDK route cannot inherit a narrow operation label without enforcing its input and output contract.

## Required regressions before replacing a gateway

| Case | Expected evidence |
| --- | --- |
| Equivalent native and HTTP requests | Identical normalized operation, authority, DLP, selected connection and audit outcome |
| No policy, parse failure, empty path list or unsupported gateway field | Explicit rejection in managed mode |
| Account specified but missing, paused, rotated or unauthorized | No silent fallback and no provider attempt |
| Reused decision under another workspace, resource or app | Deny, including reads of cached observations |
| Sign-in interrupted, callback duplicated or stale | No active connection or unintended grant |
| Expired OAuth under simultaneous callers | One refresh owner and generation-safe writeback |
| Signed revision changed during approval | Fresh review, stale command rejected |
| Response header reflection, binary bytes, split UTF-8 or split secret | No credential disclosure, correct allowed bytes and framing |
| Slow consumer, cancellation, deadline or committed stream failure | Bounded memory and time, explicit partial outcome, no replay |
| Provider limit, exhausted subscription and missing price | Correct scope and budget, no invented zero usage or unauthorized paid fallback |
| Mandatory journal unavailable | No new privileged send, actionable health signal |
| Catalog, authorization and journal schemas change | Versioned migrations, compatibility tests and independent rollback |

Run the existing Ora suites and native socket tests alongside model histories. Compare failure classifications and disclosure as well as success. Publish runtime builds, fixture hashes, generated coverage, unknowns and remaining risks. A green fixture suite establishes only its exercised behavior.

## Migration and rollback

* Keep raw `ec api` routes and grants in an explicitly named legacy profile. Inventory route and method users with metadata-only records. Offer a narrower equivalent and require review. Never translate a generic GET or POST permission into a verified operation automatically.
* Retain existing credential owners. Exchange opaque references, never export secret material into the catalog. Keep existing provider budget and cost rules until parity is qualified. Existing user workflows stay on their current gateway while the new profile is disabled.
* Activate by workspace, provider, operation and runtime revision. Disable new admission first on rollback. Fence outstanding leases, drain safe work, reconcile ambiguous attempts and preserve revocations and accounting. A disabled profile returns an explicit status.
* The open decisions for a live pilot are provider registration ownership, each platform's enforceable app identity, permitted observation retention, and who can approve spending. Until selected, use fixture credentials, deny paid effects and retain only bounded demo metadata.
