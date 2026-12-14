# Connected Datom demonstration

An opportunity points to a contact. Either can change independently. The application can cache the two observations, rejoin them at an explicit database basis and time, and tell which observation entities support the answer. A change to one side makes only that side stale. A pure relation cannot contact the provider.

The same idea applies to a file tree. The Drive adapter keeps the provider cursor with the mirrored tree. A fresh process can follow the change feed without listing everything again. A Calendar availability query caches a complete response for one calendar and time window. No owner grants are inferred from cached data.

## Run

Use the checkout's release binary built from this branch. Run from the repository root in the Nix dev shell.

```sh
cargo build --release --bin enchant-native --manifest-path runtime/Cargo.toml
./bin/ec test tests/ec/data/durable*.ec tests/ec/datom/*.ec tests/ec/api/*.ec
./bin/ec run tests/ec/api/broker_test.ec
python3 tests/scripts/durable/crash.py
./bin/ec run tests/scripts/durable/bench.ec
node examples/connected-datom/verify.mjs
```

The broker test starts temporary loopback listeners, a Unix socket, synthetic providers and a disposable credential store. It exercises a real grant check and real HTTP. It does not access a live account. The crash matrix requires Linux and strace. The browser check requires Node 22 and Chromium with WebGPU. It launches a separate temporary Chromium profile. Check the printed vendor and fallback flag. On a host with Intel Mesa, select the Intel Vulkan ICD through VK_DRIVER_FILES if the default is software rendering.

## Use from Enchant

```clojure
(require '[datom :as d] '[datom.store.durable :as disk]
         '[integrations.sync.observation :as obs] '[integrations.sync.connected :as connected]
         '[integrations.sync.relationships :as crm])

(def store (disk/open "/private/path/to/account.ecdb"))
(def conn (d/connect-with store obs/schema))
(def session (connected/session conn :crm "location-1" 1 60000))
(try
  (crm/opportunity-contact! session "opportunity-1")
  (finally (d/close! conn)))
```

Use a separate private store per trust boundary. The host supplies the trusted location, grant generation and freshness interval in milliseconds. Share one session for fetches and invalidations. Use `crm/invalidate!` after authenticating a change. Call `connected/calendar-busy!` with a Google session, calendar ID and two RFC 3339 strings. For Drive, pass `(connected/drive-keep google-session ["root-id"])` to `integrations.sync.keep/step!` on a connection with `integrations.sync.keep/full-schema`. The credential must cover the operation. The existing Calendar-only grant cannot read Drive.

The example CRM route expects a HighLevel-style JSON schema with opportunity and contact resources. It requires a configured broker route and GET grants. The test pins the projected fields. Production onboarding, OAuth registration, webhook authentication, provider-specific headers and rate policy remain deployment work.

## One authority and one set of facts

* `integrations.gateway.client` and `gateway` own credentials, identity and policy. A local HMAC identifies the caller, grant, route, credential and connection lifetime. Scope checks on hits require a currently permitted operation. A miss also binds the outbound request to that partition. A Station placeholder lacks a unique lifetime across reconnects. Cached reads therefore fail closed for this backend. Existing direct Station calls are unchanged.
* `integrations.sync.connected` stores projections through `integrations.sync.observation`. HTTP failures and partial Calendar responses never become successful observations. Freshness is checked at query time. Cache scope is separate from authorization. The broker cannot retract plaintext already shared with an application. A trusted host must control direct database and export access.
* `integrations.sync.relationships` registers `:~connector/opportunity-contact`. The join reads only observations from its supplied database, context and time. The returned dependency IDs support inspection. The original consent fixture in `integrations.preview` remains a fixture and does not mint grants.
* `integrations.sync.projection/contact-groups` takes up to 4,096 distinct, previously authorized opportunity IDs at one basis. It refuses missing edges. The host keeps IDs and the contact dictionary. A worker receives ECG1, two little-endian u32 counts for rows and groups, and one u32 group per row. Node, browser JS and a WGSL shader count the same groups. Group equality and cardinality are still information. Send only approved selections. Bind the digest to the job, basis and audience on an authenticated channel. The digest protects bytes only. Codes are local to a page.

## Limits before production

The Enchant store is opt-in. The legacy Rust store remains the default and compatibility oracle. Its existing WAL, snapshot and index formats are retained. The new engine adds a rebuildable index checksum, streams WAL frames, pins immutable descriptors through reader lifetimes and syncs the directory before truncating the log. It uses bounded positional reads. Snapshot and index replacement currently require a single writer and a local filesystem with atomic rename and working sync semantics.

The default WAL target and maximum payload are 64 MiB. A single frame can exceed the target by framing overhead. The target bounds encoded bytes, not heap overhead, live readers or an imported legacy log. The snapshot count field limits a snapshot to 4,294,967,295 entries. Open checks the whole snapshot CRC. Checkpoint rewrites the whole snapshot and needs enough disk for both generations. The sparse offset test crosses 1 TiB but does not establish production throughput or recovery time. Process-death injection does not model torn sectors, lost write caches or actual power cuts.

Before a large deployment, qualify segmented compaction, checksummed random reads, memory and disk admission under skew, observation retention and deletion, hardware power-loss recovery, and populated multi-terabyte benchmarks. Distributed writes, replication, cross-host authorization and worker scheduling have no implementation here. The browser runs a bounded calculation, not the entire store.
