; datom/index.bl — datoms and the covering indexes over them.
;
; ── A datom ───────────────────────────────────────────────────────────
;
; `[e a v tx op]` — entity, attribute, value, transaction, and whether the
; fact was asserted or retracted. Five values in a vector, no wrapper type:
; a datom IS data, and the language already has the right shape for it.
; That is the whole reason this layer reads as plain code.
;
; Datoms are never updated and never deleted. "Changing" an attribute
; appends a retraction of the old value and an assertion of the new one.
; The database is the accumulated log; the indexes are just orderings of
; it. Time travel then costs nothing extra — it is a bound on `tx`, which
; is why `as-of` in wave 5 is a filter rather than a copy.
;
; ── The four indexes ──────────────────────────────────────────────────
;
; The same datoms, ordered four ways. Which one serves a query is decided
; by WHICH POSITIONS ARE BOUND — that is the planner's whole job (wave 3).
;
;   EAVT  e a v tx op   "everything about entity 42"     → pull, entity
;   AEVT  a e v tx op   "every :person/name in the db"   → attribute scan
;   AVET  a v e tx op   "who is named Ada?"              → lookup, ranges
;   VAET  v a e tx op   "what points AT entity 42?"      → reverse refs
;
; `op` terminates every key, and it is there for IDENTITY rather than for
; ordering. A datom is identified by all five of its fields: within one
; transaction a fact can be retracted and re-asserted, and those are two
; different datoms agreeing on e, a, v and tx. Keys that stopped at `tx`
; were byte-equal for that pair, so the store — keyed — kept whichever
; was written second and silently dropped the other. Anyone implementing
; a replacement backend must preserve this: the key is the datom.
;
; AVET and VAET are not free — each is another write per datom — so
; Datomic only maintains them for attributes that ask (`:db/index`,
; `:db.type/ref`), and `indexes-for` applies that selectivity here.
;
; ── Keys are BINARIES, not tuples ─────────────────────────────────────
;
; See datom/codec.bl. Erlang orders tuples by ARITY before content, so a
; tuple key cannot support prefix range bounds (BUG-005). Binary keys
; compare byte-wise, so a proper prefix sorts immediately before its
; extensions — which is exactly what an index scan needs.
;
; A key is: <index tag> <component> <component> …
;
; Because components are self-delimiting, a PARTIAL key is a valid prefix
; bound: `(key-prefix :eavt 42)` brackets every datom about entity 42,
; regardless of attribute or value.

(ns datom.index
  (:require [datom.codec] [datom.schema] [datom.store] [datom.codec.key :as format]))

(defn check-key-format! [store] (format/check! store))
(defn open-key-format! [store] (format/open! store))
(def KEY-FORMAT-KEY format/KEY)
(def KEY-FORMAT format/CURRENT)

(defn value-key
 "Datom-local equality key for temporary fact maps/sets. Primitive native
  lanes stay allocation-free. Composite bytes are tagged so they cannot alias
  a user's binary or tuple value. Stored payloads are never replaced by keys."
 [value]
 (let [value (BeamLisp.Ns.Rt/unwrap-meta value)]
  (cond
   (or (ec.core.types/integer? value) (ec.core.types/binary? value) (ec.core.types/atom? value)) value
   (number? value)
    (let [key (BeamLisp.Ns.Rt/semantic-key value)]
     (if (= 1 (elem key 2)) (elem key 1) (tuple :datom.index/number-key key)))
   :else (tuple :datom.index/composite-key (datom.codec/encode-value value)))))



;; ── datom construction and access ───────────────────────────────────
;;
;; Positional accessors rather than a record: a datom is a vector, and
;; naming the positions is clearer at every call site than `(get d 2)`.

(defn datom
  "A datom: entity, attribute, value, transaction, assert/retract.

   `op` is true for an assertion, false for a retraction — the same
   convention Datomic's `:db/add` / `:db/retract` lower to."
  [e a v tx op]
  [e a v tx op])

(defn -e "The entity id." [d] (get d 0))
(defn -a "The attribute (a keyword)." [d] (get d 1))
(defn -v "The value." [d] (get d 2))
(defn -tx "The transaction id that recorded this datom." [d] (get d 3))
(defn -op "True when asserted, false when retracted." [d] (get d 4))

(defn assertion?
  "Whether this datom asserts (rather than retracts) its fact."
  [d]
  (= true (-op d)))

(defn retraction?
  "Whether this datom retracts (rather than asserts) its fact.

   The complement of `assertion?`, and its own function for a measured
   reason: `(filterv assertion? xs)` passes the function ITSELF, where
   `(filterv (fn [d] (not (assertion? d))) xs)` allocates a closure call
   per row. Splitting a scan into its assertions and its retractions is
   the first thing every reader does with it."
  [d]
  (= false (-op d)))

;; ── index tags ──────────────────────────────────────────────────────
;;
;; One leading byte partitions the keyspace, so every index lives in one
;; store yet each scans independently. Distinct from the codec's VALUE
;; tags: these name an index, not a type.

(def IDX-EAVT 1)
(def IDX-AEVT 2)
(def IDX-AVET 3)
(def IDX-VAET 4)

(defn- idx-byte [t] (ec.data.bytes/from-iolist (to-list [t])))

(defn index-components
  "The datom components, in the order the named index sorts them.

   This function IS the difference between the four indexes; everything
   else about them is shared.

   `op` is the LAST component of every index, and it is there for
   identity rather than for ordering. A datom is identified by all five
   of its fields: within one transaction a fact can be retracted and
   re-asserted, and those are two different datoms that happen to agree
   on `e`, `a`, `v` and `tx`. Omitting `op` made their keys byte-equal,
   so the store — an ordered_set, keyed — kept only whichever was
   written second and silently dropped the other. That is unrecoverable
   loss in a database whose whole premise is that nothing is ever lost.

   Trailing position matters: `op` must not disturb the sort within a
   transaction, only separate two otherwise-identical keys."
  [index d]
  (let [[e a v tx op] d]
    (case index
      :eavt [e a v tx op]
      :aevt [a e v tx op]
      :avet [a v e tx op]
      :vaet [v a e tx op]
      (throw (ex-info (str "unknown index: " index) {:index index})))))

(defn- index-tag
  [index]
  (cond
    (= index :eavt) IDX-EAVT
    (= index :aevt) IDX-AEVT
    (= index :avet) IDX-AVET
    (= index :vaet) IDX-VAET
    :else (throw (ex-info (str "unknown index: " index) {:index index}))))

(def ^:private index-prefixes
  {:eavt (idx-byte IDX-EAVT) :aevt (idx-byte IDX-AEVT)
   :avet (idx-byte IDX-AVET) :vaet (idx-byte IDX-VAET)})

(defn- encoded-key [index fields]
  (ec.data.bytes/from-iolist [(get index-prefixes index) (index-components index fields)]))

(defn key-for
  "The full store key for `d` in `index`."
  [index d]
  (encoded-key index (mapv datom.codec/encode-value d)))

(defn key-prefix
  "A partial key: the index tag followed by `components`.

   This is what makes a range scan an index lookup. `(key-prefix :eavt 42)`
   is a proper byte-prefix of every EAVT key for entity 42, so it is a
   valid LOWER bound; `prefix-end` gives the matching upper bound."
  [index & components]
  (datom.codec/concat-bins
    (cons (idx-byte (index-tag index))
          (mapv datom.codec/encode-value (or components '())))))

(defn prefix-end
  "The exclusive-ish upper bound for a prefix scan.

   Appending a 0xFF byte yields a key that sorts after every key sharing
   the prefix but before the next prefix — because every real component
   that follows begins with a type tag well below 0xFF. This is the
   standard trick for prefix scans over an ordered byte keyspace, and it
   is why the codec reserves the top of the tag space."
  [prefix]
  (datom.codec/concat-bins [prefix (ec.data.bytes/from-iolist (to-list [255]))]))

;; ── writing ─────────────────────────────────────────────────────────

(def BASE-INDEXES
  ; Every datom lands in these two: EAVT serves `what about this entity?`
  ; and AEVT serves `every value of this attribute`. No query can work
  ; without them.
  [:eavt :aevt])

(defn sole-owner
  "Refuse ambiguous legacy identities. Keep the value out of diagnostics."
  [a owners]
  (reduce (fn [prior e]
            (when (and (some? prior) (not= prior e))
              (throw (ex-info "Multiple owners of a unique value"
                              {:kind :ambiguous-identity :attr a})))
            e)
          nil owners))

(defn indexes-for
  "Which indexes maintain `attr`.

   AVET and VAET are SELECTIVE, exactly as in Datomic: each is another
   write per datom, so they are maintained only where they earn it —
   AVET for attributes that get looked up or ranged BY VALUE (`:db/index`,
   `:db/unique`), VAET for references, which is what makes reverse
   navigation possible.

   Uniqueness in particular is not optional: enforcing `:db.unique/identity`
   means asking whether the value already exists, which IS an AVET lookup.
   Wave 2 learned this the hard way — upsert scanned AVET while nothing
   wrote it, so it silently never matched and every upsert created a
   duplicate entity instead."
  [schema attr]
  (let [avet (if (datom.schema/indexed? schema attr) [:avet] [])
        vaet (if (datom.schema/ref? schema attr) [:vaet] [])]
    (into (into BASE-INDEXES avet) vaet)))

(defn put-ops
  "Store operations that write `d` into every index maintaining its
   attribute.

   Returns ops rather than performing them, so a whole transaction's
   datoms commit as ONE atomic batch. A datom present in EAVT but missing
   from AEVT is a corrupt database, not a slow one."
  [schema d]
  (let [fields (mapv datom.codec/encode-value d)]
    (mapv (fn [index] [:put (encoded-key index fields) d]) (indexes-for schema (-a d)))))

(defn delete-ops
  "Store operations that PHYSICALLY REMOVE `d` from every index maintaining its
   attribute — the inverse of `put-ops`. This is excision: unlike a retraction
   (which APPENDS a tombstone and leaves the datom readable through history),
   deleting the keys makes the datom unrecoverable, from EAVT/AEVT and from AVET/
   VAET alike. Used only by `datom.conn/excise!`; ordinary writes never delete."
  [schema d]
  (let [fields (mapv datom.codec/encode-value d)]
    (mapv (fn [index] [:delete (encoded-key index fields)]) (indexes-for schema (-a d)))))

(defn index-ops
  "Build all covering keys in order. Encode each value once for all its indexes."
  [schema datoms encode]
  ;; EAVT and AEVT are always first. Emit both directly and only walk
  ;; the remaining indexes for indexed attributes and references.
  ;; Prepend to a list so a shared accumulator never copies every prior
  ;; operation. Reverse once to preserve the published index order.
  ;; The attribute bytes repeat across entities. A batch normally has one
  ;; transaction and adjacent facts often share an entity. Keep only those
  ;; two previous encodings so memory does not grow with distinct IDs.
  (let [yes (datom.codec/encode-value true) no (datom.codec/encode-value false)
        eavt (get index-prefixes :eavt) aevt (get index-prefixes :aevt)
        [backwards]
        (reduce (fn [[out by-attr last-e eb last-t tb] d]
                  (let [[e a value t op] d cached (get by-attr a)
                        spec (or cached [(indexes-for schema a) (datom.codec/encode-value a)])
                        e-bytes (if (and eb (identical? e last-e)) eb (datom.codec/encode-value e))
                        t-bytes (if (and tb (identical? t last-t)) tb (datom.codec/encode-value t))
                        ab (second spec) vb (datom.codec/encode-value value)
                        ob (cond (= true op) yes (= false op) no :else (datom.codec/encode-value op))
                        slot (encode d)
                        out (conj out [:put (ec.data.bytes/from-iolist [eavt e-bytes ab vb t-bytes ob]) slot]
                                      [:put (ec.data.bytes/from-iolist [aevt ab e-bytes vb t-bytes ob]) slot])]
                    [(if (= 2 (count (first spec))) out
                       (reduce (fn [ops index]
                                 (conj ops [:put (encoded-key index [e-bytes ab vb t-bytes ob]) slot]))
                               out (drop 2 (first spec))))
                     (if cached by-attr (assoc by-attr a spec)) e e-bytes t t-bytes]))
                ['() {} nil nil nil nil] datoms)]
    (vec (reverse backwards))))

(defn write-datoms
  "Commit `datoms` to `store`, writing every index they belong in,
   atomically.

   `extra-ops` are appended to the SAME commit — the seam a transaction uses to
   write something that must not be able to disagree with its data, such as the
   per-attribute marks a derived-column cache decides on
   (`datom.schema.basis/record-ops`). Appending them here rather than committing
   separately is what makes the pair atomic: a mark written in a second commit
   leaves a window in which the data is durable and the mark is not, and the
   mark is the thing a cache trusts."
  ([store schema datoms] (write-datoms store schema datoms []))
  ([store schema datoms extra-ops] (write-datoms store schema datoms extra-ops nil))
  ([store schema datoms extra-ops counter]
   (let [admission (format/check! store)
         datoms (vec datoms)
         _ (when counter (format/check-side-key! (first counter) true))
         ;; Only the adapter chooses the value representation. The
         ;; transaction owns key admission, format metadata and ordering.
         build (fn [encode]
                 (let [extra (format/checked-extra-ops extra-ops encode)
                       slot (or encode identity)
                       indexes (index-ops schema datoms slot)]
                   (into (if (= :empty admission)
                           (conj indexes [:put format/KEY (slot format/CURRENT)])
                           indexes)
                         extra)))
         indexed? (if counter (satisfies? datom.store/IndexedCounterBatch store)
                             (satisfies? datom.store/IndexedBatch store))
         ops (when-not indexed? (build nil))
         measured? (and (identical? store (Process/get :datom_rank_maintenance_store))
                        (seq (Process/get :datom_rank_maintenance)))
         started (when measured? (ec.core.time/monotonic-time :microsecond))
         result (cond
                  (and indexed? counter) (datom.store/commit-indexed! store build counter)
                  indexed? (datom.store/commit-indexes! store build)
                  counter (datom.store/commit-with-counter! store ops counter)
                  :else (datom.store/-commit store ops))]
     ;; Include all work performed inside the selected store commit.
     (when measured?
       (Process/put :datom_rank_commit_us
         (+ (Process/get :datom_rank_commit_us 0)
            (- (ec.core.time/monotonic-time :microsecond) started))))
     result)))

;; ── reading ──────────────────────────────────────────────────────────

(defn scan
  "Every datom in `index` whose leading components equal `components`.

   The bounded scan the whole system rests on:

     (scan store :eavt 42)              every fact about entity 42
     (scan store :eavt 42 :person/name) that entity's name datoms
     (scan store :aevt :person/name)    every name in the database

   Cost is proportional to the RESULT, not the database — the scan starts
   at the prefix rather than filtering from the beginning."
  [store index & components]
  (let [prefix (apply key-prefix index (or components '()))]
    ; `scan-datoms` returns datoms directly, using the substrate's fast
    ; path (a native backend decodes the whole range in Rust; in-memory stores return
    ; their live datoms). The index layer no longer decodes a value blob
    ; per row — that was the durable-path read tax Fix A removes.
    (datom.store/scan-datoms store prefix (prefix-end prefix))))

(defn scan-many
  "Every datom in `index` whose leading components equal ANY of
   `component-vectors`, in ONE store request.

     (scan-many store :eavt [[1] [7] [42]])              three entities' facts
     (scan-many store :eavt [[1 :p/n] [7 :p/n]])         two entities' names

   The read behind a SEMI-JOIN: the engine hands the distinct values of an
   already-bound join variable and gets back exactly those rows, so a join's
   cost follows the answer rather than the column. Prefixes are sorted first
   — a substrate reading them as one ordered pass wants ascending keys, and
   the datom order out is then key order, the same as `scan`."
  [store index component-vectors]
  (let [prefixes (sort (mapv (fn [cs] (apply key-prefix index cs)) component-vectors))
        bounds (mapv (fn [p] [p (prefix-end p)]) prefixes)]
    (datom.store/scan-prefixes store bounds)))

(defn scan-range
  "Datoms in `index` between two INCLUSIVE value bounds on the component
   following `components`.

   This is a range predicate — `[?e :person/age ?a]` with `20 <= ?a <= 30`
   becomes `(scan-range store :avet [:person/age] 20 30)`. It needs an
   index whose next component is the value being bounded, which is what
   AVET exists for.

   The query engine lowers a comparison predicate into these bounds when
   the attribute is AVET-indexed: `[?e :person/age ?a] [(> ?a 95)]` reads
   only the ages above 95 rather than the whole column. Measured over 100
   entities, that is 5 datoms instead of 100.

   The predicate STILL RUNS afterwards. The bound narrows what is read;
   it does not replace the test. So an off-by-one here can only make a
   query slower, never wrong \u2014 which is the property that makes the
   optimisation safe to have at all.

   `nil` on either bound means unbounded on that side."
  [store index components low high]
  (let [base (apply key-prefix index components)
        lo (if (nil? low)
             base
             (datom.codec/concat-bins [base (datom.codec/encode-value low)]))
        hi (if (nil? high)
             (prefix-end base)
             (prefix-end (datom.codec/concat-bins
                           [base (datom.codec/encode-value high)])))]
    (datom.store/scan-datoms store lo hi)))
