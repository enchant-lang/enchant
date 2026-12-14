# Datom index keys

Index format 2 gives equal sequential and numeric values equal keys. Lists,
vectors, nested collections and metadata-bearing values follow the language's
equality and ordering. Stored payloads retain their original representation.

## Check a native store before rollout

Keep a verified backup and stop all writers. Check a separate copy on an
isolated host. Opening the copy can replay its write-ahead log. Use the
adapter that owns the data. This check covers indexed Datom stores with a
format descriptor and a transaction counter.

```clojure
(require '[datom.offline.native :as audit]
         '[datom.store.durable :as disk]
         '[datom.store.ec :as legacy])

(defn check-copy [path adapter]
  (let [[open check close] (case adapter
                              :durable [disk/open audit/check-durable! disk/close!]
                              :store-ec [legacy/open audit/check-store-ec! legacy/close!])
        store (open path)]
    (try (check store) (finally (close store)))))
```

The result gives a basis, format version and counts by index. The checker
streams the stored rows, strictly decodes each value and reconstructs its
key. Stop the rollout on a decoding error or a key mismatch.

**Verify the original inputs too.** For a native store without evidence
of exact signed and wide integer encoding, compare negative amounts, zeros,
large numbers and their types against trusted source records. For overlapping
writers, verify transaction IDs, identity owners, schema and acknowledged
writes. A matching key cannot prove a missing row existed or tell whether
a zero is genuine. Rebuild suspect stores from a trusted source into a
fresh generation. Reconcile external effects before enabling jobs.

See the [integrity journal](../research/connected-datom-consistency/journal/04-storage-integrity.ec.org)
for affected paths and the limits of cross-runtime conversion.

## Format admission

The SDK owns the reserved descriptor `{:version 2}`. Admission reads it before
schema or counter mutation. A fresh empty store publishes it before connection
initialization; the first direct index commit includes it atomically with data.
Empty-store admission requires the store's bounded `Count` capability.

A nonempty unversioned store requires explicit offline conversion into a separate
generation. Use the deployment's reviewed storage inventory and migration plan;
Foundry retains the original, selects the prepared code/data pair, and grants
writes only after read-only readiness. Recovery preserves admitted data.

Runtimes through db92b849 wrote every installed definition on a new attribute
entity at each boot, so a legacy store can carry one `:db/ident` on many
entities. Conversion keeps one canonical entity per ident: the earliest
assertion, then the lowest id. It drops the redundant copies' schema rows and
lists them in READY under `schemaCanonicalization`. Every other payload keeps its
bytes. It refuses with `:offline-ambiguous-schema` and the `:idents` when copies
ever differed, retracted a field, carry non-schema facts, or are referenced by a
ref value. Current runtimes evolve the entity that holds an ident and refuse a
second holder, so they cannot write such duplicates.

The offline slot reader and typed writer share a table of payload encodings
and built-in record fields for files, embeddings, and time intervals. Offline
conversion also accepts ordinary application records as passive term values.
It preserves their payload bytes and computes keys from their fields without
loading the class. Application records in map keys or set members are refused
because their order in a legacy index can depend on the class being loaded.
Unknown payload encodings are refused.

Index format, application `dataVersion`, payload encoding and durable
`datom.schema.identity/value-v1` identities are separate contracts. Index upgrades keep
existing credential associated data and migration seals stable. The disposable
Codebase facts cache uses generation `facts-8` and rebuilds automatically.
