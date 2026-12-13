# Datom

See [the live query tour](../../examples/datom-live/README.md) for maintained queries, browser projections and CPU or GPU execution.

Choose one API per database directory.

| Import | Entry point | Use |
| --- | --- | --- |
| `[datom :as d]` | `d/connect` | Schema, transactions, queries and the configured Datom storage engine |
| `[datom.wal :as d]` | `d/open` | Existing standalone bitemporal logs backed by `ec.data.store` |

For indexed Datom stores, [check a copy before rollout](../../docs/datom-index-key-format.md#check-a-native-store-before-rollout).
See [native checkpoint layouts and recovery](../../docs/datom-range-layouts.md) for incremental checkpoints.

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
