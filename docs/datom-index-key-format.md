# Datom index keys

Index format 2 gives equal sequential and numeric values equal keys. Lists,
vectors, nested collections and metadata-bearing values follow the language's
equality and ordering. Stored payloads retain their original representation.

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

The strict offline slot reader and the typed writer share one payload table,
`datom.value-codec/LANES` and `PAYLOAD-RECORDS` (files, embeddings and time
intervals). A lane or record missing from the table refuses offline.

Index format, application `dataVersion`, payload encoding and durable
`datom.identity/value-v1` identities are separate contracts. Index upgrades keep
existing credential associated data and migration seals stable. The disposable
Codebase facts cache uses generation `facts-8` and rebuilds automatically.
