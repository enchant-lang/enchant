# Datom

See [the live query tour](../../examples/datom-live/README.md) for maintained queries, browser projections and CPU or GPU execution.

For private replicated data, start with [the runnable examples](../../examples/datom-live/README.md#follow-a-write-all-the-way-to-an-answer).
Use `datom.replica.attributes` for opt-in merge rules, `datom.replica.repair`
for bounded catch-up and `datom.replica.routing` for a durable session
outbox. Use `datom.dbsp.movable` for sealed integer joins and grouped
multiplicity. The host owns membership, authentication and delivery.
Keep grants and provider credentials out of these stores.

Choose one API per database directory.

| Import | Entry point | Use |
| --- | --- | --- |
| `[datom :as d]` | `d/connect` | Schema, transactions, queries and the configured Datom storage engine |
| `[datom.wal :as d]` | `d/open` | Existing standalone bitemporal logs backed by `ec.data.store` |

For indexed Datom stores, [check a copy before rollout](../../docs/datom-index-key-format.md#check-a-native-store-before-rollout).
See [native checkpoint layouts and recovery](../../docs/datom-range-layouts.md) for incremental checkpoints.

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
[datom.replica.concurrent](src/datom/replica/concurrent.ec) supports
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
   peer. Across hosts use [datom.replica.exchange](src/datom/replica/exchange.ec)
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
run `bash test/scripts/datom_wal_upgrade.sh OLD_PREFIX NEW_PREFIX` from the
checkout. It writes a fresh database with the old package, checks historical
reads with both packages, and appends a transaction with the new one.
