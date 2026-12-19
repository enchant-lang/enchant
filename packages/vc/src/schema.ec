(ns vc.schema
  "Datom schema for evc: Datom-native SHA-256 commits & persistent trees, JJ-style
   stable changes & algebraic conflicts, bookmarks/refs, multi-agent workspaces,
   sharded per-directory stat cache, Unison-lite structural definition index,
   verification proofs, edge-only Git bijection cache, and `:db/current-tx` op log.")

(def schema
  [;; ── Immutable Native SHA-256 Commit entities (optional cached Git OID) ──
   {:db/ident :commit/oid           :db/valueType :db.type/string  :db/unique :db.unique/identity}
   {:db/ident :commit/git-oid       :db/valueType :db.type/string  :db/index true}
   {:db/ident :commit/tree          :db/valueType :db.type/string  :db/index true}
   {:db/ident :commit/parents       :db/valueType :db.type/ref     :db/cardinality :db.cardinality/many}
   {:db/ident :commit/parent-oids   :db/valueType :db.type/term}
   {:db/ident :commit/author        :db/valueType :db.type/string  :db/index true}
   {:db/ident :commit/committer     :db/valueType :db.type/string}
   {:db/ident :commit/time          :db/valueType :db.type/long    :db/index true}
   {:db/ident :commit/message       :db/valueType :db.type/string}
   {:db/ident :commit/gen           :db/valueType :db.type/long    :db/index true}
   {:db/ident :commit/changed-paths :db/valueType :db.type/string  :db/cardinality :db.cardinality/many :db/index true}

   ;; ── JJ-style Mutable Changes (stable ID across amends & rebases) ────────
   {:db/ident :change/id            :db/valueType :db.type/string  :db/unique :db.unique/identity}
   {:db/ident :change/commit        :db/valueType :db.type/ref     :db/index true}
   {:db/ident :change/abandoned?    :db/valueType :db.type/boolean :db/index true}
   {:db/ident :change/conflict?     :db/valueType :db.type/boolean :db/index true}
   {:db/ident :change/conflicts     :db/valueType :db.type/term}

   ;; ── Bookmarks, Tags & Remote Tracking Refs ──────────────────────────────
   {:db/ident :ref/name             :db/valueType :db.type/string  :db/unique :db.unique/identity}
   {:db/ident :ref/target           :db/valueType :db.type/ref     :db/index true}
   {:db/ident :ref/kind             :db/valueType :db.type/keyword :db/index true}
   {:db/ident :ref/remote           :db/valueType :db.type/string}

   ;; ── Configured Remotes (native evc SSH/local/HTTP or opt-in Git) ────────
   {:db/ident :remote/name          :db/valueType :db.type/string  :db/unique :db.unique/identity}
   {:db/ident :remote/url           :db/valueType :db.type/string}
   {:db/ident :remote/kind          :db/valueType :db.type/keyword}

   ;; ── Multi-Workspace / Multi-Agent Working Copies ────────────────────────
   {:db/ident :wc/id                :db/valueType :db.type/string  :db/unique :db.unique/identity}
   {:db/ident :wc/root              :db/valueType :db.type/string}
   {:db/ident :wc/change            :db/valueType :db.type/ref}

   ;; ── Sharded Per-Directory Stat Cache (O(1) 1-file commits at 100k+ files!)
   {:db/ident :shard/key            :db/valueType :db.type/string  :db/unique :db.unique/identity}
   {:db/ident :shard/wc             :db/valueType :db.type/string  :db/index true}
   {:db/ident :shard/bucket         :db/valueType :db.type/string}
   {:db/ident :shard/entries        :db/valueType :db.type/term}

   ;; ── Edge-Only Git Bijection Cache (Git SHA-1 <-> Native SHA-256) ────────
   {:db/ident :gitmap/git-oid       :db/valueType :db.type/string  :db/unique :db.unique/identity}
   {:db/ident :gitmap/evc-oid       :db/valueType :db.type/string  :db/index true}
   {:db/ident :gitmap/kind          :db/valueType :db.type/keyword}

   ;; ── Unison-lite Structural Definition Index (.ec / .ec.org) ─────────────
   {:db/ident :def/key              :db/valueType :db.type/string  :db/unique :db.unique/identity}
   {:db/ident :def/commit           :db/valueType :db.type/ref     :db/index true}
   {:db/ident :def/path             :db/valueType :db.type/string  :db/index true}
   {:db/ident :def/ns               :db/valueType :db.type/string  :db/index true}
   {:db/ident :def/name             :db/valueType :db.type/string  :db/index true}
   {:db/ident :def/kind             :db/valueType :db.type/keyword}
   {:db/ident :def/hash             :db/valueType :db.type/string  :db/index true}

   ;; ── Verification Proofs & Agent Provenance Attestations ─────────────────
   {:db/ident :proof/key            :db/valueType :db.type/string  :db/unique :db.unique/identity}
   {:db/ident :proof/commit         :db/valueType :db.type/ref     :db/index true}
   {:db/ident :proof/kind           :db/valueType :db.type/keyword :db/index true}
   {:db/ident :proof/status         :db/valueType :db.type/keyword :db/index true}
   {:db/ident :proof/detail         :db/valueType :db.type/string}

   ;; ── Operation Log Metadata (attached directly to :db/current-tx) ────────
   {:db/ident :op/kind              :db/valueType :db.type/keyword :db/index true}
   {:db/ident :op/summary           :db/valueType :db.type/string}
   {:db/ident :op/actor             :db/valueType :db.type/string}
   {:db/ident :op/args              :db/valueType :db.type/term}])

(def ^:private CHANGE-ALPHA "klmnopqrstuvwxyz")

(defn new-change-id
  "Generate a 12-character JJ-style reverse-hex change ID (letters k..z) so change
   IDs are visually unmistakable from hex commit OIDs."
  []
  (let [raw (ec.io.crypto/sha256 (str (ec.core.time/system-time :nanosecond) "-"
                                      (ec.sys/pid) "-" (ec.sys/unique-id)))]
    (apply str
      (for [i (range 12)]
        (let [b (ec.data.bytes/at raw i)
              idx (bit-and b 15)]
          (subs CHANGE-ALPHA idx (inc idx)))))))

(defn change-id-for-oid
  "Deterministic 12-char change ID derived from an imported commit OID."
  [oid]
  (let [raw (ec.io.crypto/sha256 (str "evc-change:" oid))]
    (apply str
      (for [i (range 12)]
        (let [b (ec.data.bytes/at raw i)
              idx (bit-and b 15)]
          (subs CHANGE-ALPHA idx (inc idx)))))))
