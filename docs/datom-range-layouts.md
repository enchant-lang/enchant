# Choosing a native Datom checkpoint layout

Use `datom.store-durable` with `d/connect-with` for a single local writer.
Keep the default for a new store unless you need incremental checkpoints.
Choose `:ranges` (ECR1) for a flat directory with 48 bytes per data page.
Choose `:paged-ranges` (ECR2) to checkpoint small changes in a large store.
Each point read traverses a tree. Each checkpoint reuses unchanged branches.

## If WAL sync fails

Treat the commit as uncertain. Route reads and writes to another enrolled
replica that covers the caller's confirmed edits. The failed handle rejects
further syncs, reads, writes and checkpoints with `:reopen-required`.
Close it to release the writer lock. Investigate the storage failure and
verify recovery before returning the replica to service. Reconcile against
healthy peers and retry replicated edits with their original IDs. A new
ID could count the same contribution twice. Never infer a successful
external API action from local recovery.

## Try ECR2 on a copy

1. Stop writers and close all handles. Copy the database directory and
   its sibling `.blobs` directory together. Keep a separate trusted file
   inventory with hashes. Verify the copy before opening it. Opening a
   short WAL can discard an incomplete final frame.
2. [Check the index keys and source data](datom-index-key-format.md#check-a-native-store-before-rollout).
   Ensure every reader supports ECR2. Keep an untouched backup for rollback.
3. Checkpoint the copy. The operation can also happen automatically at
   the WAL budget. ECR1 conversion reuses payload pages. Conversion from
   the default snapshot writes a fresh pack.

```clojure
(ns trial (:require [datom.store-durable :as disk]
                    [ec.data.durable :as kv]
                    [datom.offline.native :as audit]))

(let [store (disk/open "trial/db" {:layout :paged-ranges})]
  (try
    (disk/checkpoint! store)
    (kv/verify-ranges! (:handle store))
    (audit/check-durable! store)
    (disk/stats store)
    (finally (disk/close! store))))
```

4. Reopen the copy with `(disk/open "trial/db")`. Confirm that
   `:layout` is `:paged-ranges`. Check the transaction basis, application
   queries and file bodies against independent expectations. The page
   check covers the checkpoint. The index audit includes replayed writes.

## Operate the store

Watch `:reclaimable-bytes` and free space. Run `disk/compact-ranges!`
to stream live data into a new pack. Reserve space for both generations
and account for readers that hold the previous generation open. Schedule
a full page check separately. A checkpoint can reuse an unread branch
with latent corruption. CRC checks detect accidental damage and provide
no authentication.

For recovery, fence writers and restore into a new directory. Preserve
the WAL, marker, root, packs and blobs together. Reconcile later writes,
revocations, spent grants and uncertain commands with an independent
authority before resuming external effects. A restored local backup
cannot establish current permission.
