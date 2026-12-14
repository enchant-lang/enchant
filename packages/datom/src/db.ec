; datom/db.bl — the database as a VALUE.
;
; ── The idea Datomic is built on ──────────────────────────────────────
;
; A database is not a place you query. It is a VALUE you hold: an
; immutable snapshot, cheap to pass around, that never changes underneath
; you. Two queries against the same db value see exactly the same facts,
; forever, regardless of what anyone else transacts meanwhile.
;
; That is the difference from every place-oriented database, and almost
; everything pleasant about Datomic follows from it:
;
;   - a query needs no transaction or isolation level; the snapshot IS
;     the isolation
;   - `as-of` is not a special mode, just a different value
;   - a function taking a db is referentially transparent, so it can be
;     tested with a literal db rather than a live connection
;
; ── How a snapshot can be cheap ───────────────────────────────────────
;
; The db does NOT copy any data. It holds the store plus a BASIS: the
; transaction id it was taken at. Since datoms are never mutated or
; deleted — a "change" appends a retraction and an assertion at a NEW tx
; — every datom carries the tx that recorded it, and a snapshot is simply
; "ignore everything after basis-t".
;
; So `(db conn)` is O(1), and the db value from an hour ago still answers
; queries about the world as it was an hour ago. Wave 5's `as-of` is the
; same mechanism with a different number.
;
; ── Current vs historical ─────────────────────────────────────────────
;
; `:current` filtering — the default — answers "what is true NOW (at
; basis-t)": a datom counts only if it was asserted at or before the
; basis and not retracted since.
;
; `:history` keeps every datom, assertions and retractions alike. That is
; what makes "when did this value change, and to what?" answerable, and
; it is the mode wave 5's `history` selects.

(ns datom.db
  (:require [datom.index] [datom.schema] [datom.store] [datom.schema.marks :as marks]
            [datom.change.current-read :as cr] [data.bounded-cache :as cache]))

; `blobs` is the bytes port (datom.blob) a `:db.type/file` datom resolves
; through. It rides on the VALUE so `file-bytes` needs no registry lookup and
; an `as-of` db resolves a retracted file's bytes exactly as the live db does.
(defrecord Db [store schema basis-t filter-mode since-t blobs])

(defn db-value
  "A database value over `store` as of `basis-t`. `blobs` is the blob store
   file values resolve through (nil for a database that holds no files)."
  ([store schema basis-t] (db-value store schema basis-t nil))
  ([store schema basis-t blobs]
   (datom.index/check-key-format! store)
   (->Db store schema basis-t :current nil blobs)))

(defn blobs-of [db] (:blobs db))

(defn basis-t
  "The transaction id this value was taken at. Every datom recorded after
   it is invisible here."
  [db]
  (:basis-t db))

(defn schema-of [db] (:schema db))
(defn store-of [db] (:store db))

(defn view-key
  "Identity of the complete immutable read view. Behavioral wrappers remain
   distinct; transparent decorators share their substrate. Cache owners must
   normalize resource identities rather than retain this key indefinitely."
  [db]
  (let [s (store-of db) target (datom.store/capability-target s)
        identity (datom.store/identity-of s)]
    [identity (when (not= target identity) target)
     (basis-t db) (schema-of db) (:filter-mode db) (:since-t db)
     (:valid-at db) (:valid-between db)]))

;; ── visibility ──────────────────────────────────────────────────────

(defn- keep-where
  "The elements of `coll` satisfying `pred`, as a vector. A kernel fold, not
   `filterv`: core `reduce`/`filterv` consult the live `core/reduced?` PER
   ELEMENT (~190 reductions each, measured), which on a scan of tens of
   thousands of datoms is the whole read tax. `k-reduce` never does."
  [pred coll]
  (BeamLisp.Ns.Rt/k-reduce (fn [acc d] (if (pred d) (conj acc d) acc)) [] coll))

;; COST NOTE for everything per-row below. On this runtime a call to a
;; top-level function (`datom.index/-tx`, a `defn-` in this ns, core `not`,
;; `some?`, `=`) costs ~170-220 reductions: an env var fetch per call. A host
;; BIF (`erlang/=:=`, `erlang/is_integer`), a `get`, and a CLOSURE call are 5-30.
;; So per-row logic is inlined or lives in closures built once per read.

(def FILTER-STATS
  "Which path `filter-datoms` took, counted: `{:fast n :indexed n}`. A
   diagnostic for cost_test, not a metric anyone should read in production —
   it exists so the fast path is PROVEN taken rather than assumed."
  (atom {}))

(def ^:private VALID-FOREVER 253402300799999)  ; #inst "9999-12-31T23:59:59.999" ms

(defn- tx-valid-window
  "The `[from to)` valid-time window of transaction `tx`, read from its
   `:db.valid/from` / `:db.valid/to` datoms. A tx with no `:db.valid/from` is
   always-valid: `[MIN, MAX)`. Reads the tx entity's own datoms directly from
   the store (a tx entity is small), UNFILTERED — the window is metadata about
   when facts are true, not itself a time-travelled fact."
  [db tx]
  (let [ds (datom.index/scan (store-of db) :eavt tx)
        from (reduce (fn [acc d] (if (= :db.valid/from (get d 1)) (get d 2) acc)) nil ds)
        to (reduce (fn [acc d] (if (= :db.valid/to (get d 1)) (get d 2) acc)) nil ds)]
    [(or from 0) (or to VALID-FOREVER)]))

(defn- retraction-index
  "Pure idiomatic Enchant retraction index (compiles to Tier-0 bytecode + FBIP).
   Pairs retractions at or before `basis-t` against assertions in O(1) map probes."
  [db retracts]
  (let [bt (basis-t db)
        idx (reduce
              (fn [acc d]
                (let [tx (get d 3)]
                  (if (<= tx bt)
                    (let [e (get d 0) a (get d 1) v (get d 2)
                          ea [:ea e a]
                          prev-ea (get acc ea)
                          acc (if (and (some? prev-ea) (>= prev-ea tx)) acc (assoc acc ea tx))
                          k [e a (datom.index/value-key v)]
                          known (get acc k)]
                      (if (and (some? known) (>= known tx)) acc (assoc acc k tx)))
                    acc)))
              {}
              retracts)]
    (fn [d tx]
      (let [e (get d 0) a (get d 1)
            max-r (get idx [:ea e a])]
        (if (or (nil? max-r) (< max-r tx))
          true
          (let [r (get idx [e a (datom.index/value-key (get d 2))])]
            (or (nil? r) (< r tx))))))))

(defn- no-retraction?
  "Whether `ds` holds nothing but assertions — pure Enchant Tier-0 fold."
  [ds]
  (reduce (fn [ok d] (if (and ok (= true (get d 4))) true (reduced false))) true ds))

(defn filter-datoms
  "Apply this value's filter to a scan result, in ONE pass over the candidates
   (and a second only when a retraction actually has to be paired).

   `:history` keeps every visible datom — including retractions, which
   are the record of what STOPPED being true and when. `:current` keeps
   only what holds at the basis. A `:valid-at`/`:valid-between` bound then
   filters by VALID time — when each fact's transaction says it is true in the
   world — the second bitemporal axis, applied here so every reader honours it.

   The basis, the since bound, the filter mode and the valid-time window are
   read from `db` ONCE and closed over, never re-read inside the loop. That is
   not tidiness: reading a field out of a large structure costs reductions in
   proportion to the structure's size (S1 measured `(:basis-t db)` at ~700
   reductions a row over 64 708 rows, and a padded db at 14x that), so the
   per-row shape here is two field reads and two comparisons.

   The retraction pairing is skipped entirely when the scan holds no
   retraction — decided by one short-circuiting pass that does not
   materialise anything, not by a pass per row that then has to."
  [db candidates]
  (let [bt (basis-t db)
        st (:since-t db)
        va (:valid-at db)
        vb (:valid-between db)]
    (if (and (nil? va) (nil? vb))
      ; no valid-time bound: transaction-time filtering only, as before.
      (if (= (:filter-mode db) :history)
        (do (swap! FILTER-STATS (fn [m] (assoc m :history (inc (get m :history 0)))))
            (keep-where (fn [d] (let [tx (get d 3)]
                               (and (<= tx bt) (or (nil? st) (> tx st)))))
                     candidates))
        ; THE common case: a scan that holds no retraction at all. Then every
        ; visible datom is an assertion that nothing has un-asserted, and the
        ; `[e a v] → tx` pairing map is never built — one pass to know, one pass
        ; for basis visibility. The pairing pass runs only when owed, and then
        ; only over the retractions (a 64 708-row column with one retraction in
        ; it pays for that one).
        (if (no-retraction? candidates)
          (do (swap! FILTER-STATS (fn [m] (assoc m :fast (inc (get m :fast 0)))))
              (keep-where (fn [d] (let [tx (get d 3)]
                                 (and (<= tx bt) (or (nil? st) (> tx st)))))
                       candidates))
          (do (swap! FILTER-STATS (fn [m] (assoc m :indexed (inc (get m :indexed 0)))))
              (let [later? (retraction-index
                                  db (keep-where (fn [d] (not= true (get d 4))) candidates))]
                (keep-where (fn [d] (let [tx (get d 3)]
                                   (and (<= tx bt)
                                        (or (nil? st) (> tx st))
                                        (= true (get d 4))
                                        (later? d tx))))
                         candidates)))))
      ; A valid-time bound changes the ORDER: valid-time is filtered FIRST, then
      ; transaction-time supersession is computed AMONG the surviving datoms.
      ; This is the essence of bitemporality — a fact superseded by a later
      ; transaction whose VALID window does not cover `t` is still current AT `t`.
      ; (A newer price valid from Jan 15 does not un-current the Jan 1 price when
      ; asking "what was true on Jan 10?".) Retraction/basis still apply within
      ; the valid-time slice.
      (let [cache (atom {})
            window-of (fn [tx]
                        (let [hit (get (deref cache) tx)]
                          (if (some? hit) hit
                            (let [w (tx-valid-window db tx)]
                              (swap! cache assoc tx w) w))))
            keep-window (fn [d]
                          (let [w (window-of (get d 3))]
                            (if (some? va)
                              (and (<= (get w 0) va) (< va (get w 1)))
                              (let [a (get vb 0) b (get vb 1)]
                                (and (< (get w 0) b) (> (get w 1) a))))))
            visible-tx (fn [tx] (and (<= tx bt) (or (nil? st) (> tx st))))
            in-valid (keep-where keep-window candidates)]
        (cond
          ; a RANGE (valid-between) is history-like: a fact valid anywhere in the
          ; range belongs in the answer, so cardinality-one supersession must NOT
          ; collapse two values that were each true at different points. Keep every
          ; visible assertion in the range (basis/since still apply).
          (some? vb)
            (keep-where (fn [d] (and (visible-tx (get d 3))
                                  (= true (get d 4))))
                     in-valid)
          (= (:filter-mode db) :history)
            (keep-where (fn [d] (visible-tx (get d 3))) in-valid)
          ; a POINT (valid-at) is a single world-state: supersede within the slice.
          :else
            (if (no-retraction? in-valid)
              (keep-where (fn [d] (visible-tx (get d 3))) in-valid)
              (let [later? (retraction-index
                                  db (keep-where (fn [d] (not= true (get d 4))) in-valid))]
                (keep-where (fn [d] (let [tx (get d 3)]
                                   (and (visible-tx tx)
                                        (= true (get d 4))
                                        (later? d tx))))
                         in-valid))))))))

;; ── reading ─────────────────────────────────────────────────────────

(defn- track-components!
  "Record the attribute read by a scan over `index` with `components`,
   failing closed (`record-all!`) whenever the attribute is not fixed."
  [db index components]
  (when (and (marks/tracking?) (not (marks/raw-suppressed?)))
    (let [sid (datom.store/identity-of (store-of db))]
      (cond
        (or (= index :aevt) (= index :avet))
          (if (and (seq components) (keyword? (first components)))
            (marks/record-attr! sid (first components))
            (marks/record-all! sid))
        (or (= index :eavt) (= index :vaet))
          (if (and (seq components) (seq (rest components)) (keyword? (second components)))
            (marks/record-attr! sid (second components))
            (marks/record-all! sid))
        :else
          (marks/record-all! sid)))))

(defn datoms
  "Datoms from `index` matching `components`, filtered by this value.

   The single read path: every higher-level read (`entity`, `pull`, and
   wave 3's query engine) goes through here, so the time-travel filter
   cannot be bypassed by accident."
  [db index & components]
  (track-components! db index components)
  (filter-datoms db (apply datom.index/scan (store-of db) index (or components '()))))

(defn datoms-many
  "Datoms from `index` matching ANY of `component-vectors`, filtered by
   this value, in one store request. The read a semi-join makes: the join's
   distinct bound values in, only their datoms out."
  [db index component-vectors]
  (when (and (marks/tracking?) (not (marks/raw-suppressed?)))
    (doseq [cv component-vectors]
      (track-components! db index cv)))
  (filter-datoms db (datom.index/scan-many (store-of db) index component-vectors)))

(defn range-datoms
  "Datoms in `index` whose next component falls between `low` and `high`,
   filtered by this value's basis.

   The bounded counterpart of `datoms`: where that scans a whole prefix,
   this scans a WINDOW inside it. `[?e :person/age ?a]` with
   `20 <= ?a <= 30` reads only the ages in range rather than the whole
   column, so the cost follows the RESULT instead of the attribute.

   Bounds are `[value inclusive?]` or nil for unbounded on that side."
  [db index components low high]
  (track-components! db index components)
  (filter-datoms db (datom.index/scan-range (store-of db) index components low high)))

(defn resolve-eid
  "An entity id from either an id or a lookup ref `[:attr value]`.

   `entity`, `entity-datoms` and any other entity-taking read here accept
   both spellings through this one rule, matching `pull` (pull.bl resolve-entity)
   and `q` (which resolve lookup refs in the `:avet` index). A lookup ref needs
   a `:db/unique` attribute and resolves to at most one id, or nil when nothing
   has that value."
  [db e]
  (if (vector? e)
    (let [attr (get e 0) v (get e 1)]
      (if-not (datom.schema/unique? (schema-of db) attr)
        (throw (ex-info "a lookup ref needs a :db/unique attribute"
                        {:attr attr :ref e}))
        (let [hits (datoms db :avet attr v)]
          (if (empty? hits) nil (datom.index/-e (first hits))))))
    e))

(defn entity-datoms
  "Every current datom about `e` (an id or a lookup ref)."
  [db e]
  (let [eid (resolve-eid db e)]
    (if (nil? eid) [] (datoms db :eavt eid))))

(defn attr-datoms
  "Every current datom for attribute `a` across all entities."
  [db a]
  (datoms db :aevt a))

;; ── attribute paging: the read a backfill can afford ────────────────
;;
;; Materializing a whole attribute column to walk it is what makes a backfill
;; O(corpus) in the middle of an otherwise incremental pipeline. `attribute-page`
;; is the bounded replacement: the next `limit` ENTITY groups of one attribute
;; after a cursor, each group read WHOLE.
;;
;; Why whole groups: AEVT orders a datom by (attribute, entity, …), so every
;; datom of one `[e a]` is contiguous — which means a native page boundary can
;; fall INSIDE an entity's datoms. Filtering a half group would build the
;; supersession map from half the retractions and could publish a stale value.
;; A group is therefore only filtered once the scan has shown the NEXT entity,
;; and it is filtered by the db value's OWN filter — so a snapshot, `as-of`,
;; `since` or `history` view all compose without a second visibility rule here.
;;
;; The cursor is the ENTITY, not a row: a group that is entirely retracted
;; still advances `:after-eid`, and a caller loops until `:more?` is false
;; rather than until the visible rows run out. `:datoms` holds only what the db
;; value says is visible.

(def ^:private PAGE-MIN-CHUNK
  "Smallest rows-per-native-crossing when paging. A page rescales its read to
   twice the entities asked for, so a column of one-datom entities reads about
   twice what it returns; the floor keeps a tiny page from crossing once per
   datom."
  16)

(def ^:private PAGE-MAX-CHUNK
  "Largest rows-per-native-crossing when paging. A ceiling keeps the native and
   BEAM transient bounded no matter how large the requested page is."
  1024)

(defn- page-chunk
  "Rows to ask the store for per crossing when paging `limit` entities."
  [limit]
  (min PAGE-MAX-CHUNK (max PAGE-MIN-CHUNK (* 2 limit))))

(defn- split-entity-groups
  "Split `datoms` (ascending by entity, as AEVT orders them) into CLOSED groups
   — entities a later datom has proven complete — and the trailing OPEN group of
   the last entity, which the next page completes. Only closed groups may be
   filtered: an open group's retractions may still lie ahead."
  [datoms]
  (if (empty? datoms)
    {:closed [] :open []}
    (loop [ds datoms cur-e (datom.index/-e (first datoms)) cur [] closed []]
      (if (empty? ds)
        {:closed closed :open cur}
        (let [d (first ds) e (datom.index/-e d)]
          (if (= e cur-e)
            (recur (rest ds) cur-e (conj cur d) closed)
            (recur (rest ds) e [d] (conj closed cur))))))))

(defn attribute-page
  "The next bounded page of attribute `attr`'s entity groups, after `after-eid`.

  Returns `{:datoms [...] :after-eid eid :more? bool}`:

    :datoms     the VISIBLE datoms of up to `limit` entity groups, in AEVT
                order. Visibility is this db value's own filter, so a
                snapshot, `as-of`, `since` or `history` value all behave.
    :after-eid  the last entity group consumed — pass it back as the cursor.
                A fully retracted group still advances it, so the walk never
                stalls on a page with no visible datoms.
    :more?      true when another entity group follows. Stop on `false`; never
                on a row count, since a page can legitimately hold zero
                visible datoms and still have advanced.

  `after-eid` nil starts at the beginning of the attribute. `attr` must be in
  the schema and `limit` a positive integer. A durable store reads this in
  bounded native pages — never the whole column."
  [db attr after-eid limit]
  (when-not (datom.schema/known? (schema-of db) attr)
    (throw (ex-info "attribute-page: unknown attribute" {:attr attr})))
  (when-not (and (ec.core.types/integer? limit) (> limit 0))
    (throw (ex-info "attribute-page: limit must be a positive integer"
                    {:limit limit})))
  ; A cursor is an ENTITY id (an integer); anything else would build a bogus
  ; lower bound and silently page the wrong slice, so it fails loud here.
  (when-not (or (nil? after-eid) (ec.core.types/integer? after-eid))
    (throw (ex-info "attribute-page: after-eid must be nil or an entity id"
                    {:after-eid after-eid})))
  (when (marks/tracking?)
    (marks/record-attr! (datom.store/identity-of (store-of db)) attr))
  (let [base (datom.index/key-prefix :aevt attr)
        ; Resume AFTER the cursor entity: `prefix-end` of that entity's prefix
        ; sorts above every datom about it and below the next entity.
        lo (if (nil? after-eid)
             base
             (datom.index/prefix-end (datom.index/key-prefix :aevt attr after-eid)))
        hi (datom.index/prefix-end base)
        chunk (page-chunk limit)
        emit (fn [groups more?]
               (if (empty? groups)
                 {:datoms [] :after-eid after-eid :more? more?}
                 (let [datoms (reduce (fn [acc g] (into acc g)) [] groups)
                       last-eid (datom.index/-e (peek (peek groups)))]
                   {:datoms (filter-datoms db datoms)
                    :after-eid last-eid
                    :more? more?})))]
    (loop [start lo after nil open [] closed []]
      (let [res (datom.store/page-datoms (store-of db) start after hi chunk)
            ds (:datoms res)
            end? (or (:end? res) (empty? ds))
            split (split-entity-groups (into open ds))
            closed2 (into closed (get split :closed))
            open2 (get split :open)]
        (if end?
          ; The range is exhausted: the trailing group is complete too.
          (let [all (if (empty? open2) closed2 (conj closed2 open2))]
            (emit (vec (take limit all)) (> (count all) limit)))
          (if (>= (count closed2) limit)
            ; `open2` is non-empty whenever the page was not empty, so those
            ; `limit` closed groups are followed by at least one more entity.
            (emit (vec (take limit closed2)) true)
            (recur nil (:last res) open2 closed2)))))))

(def ^:private entity-cache (atom {:key nil :entities {} :weight 0}))
(def ^:private schema-many-cache (atom {:schema nil :many #{}}))
(def ^:private entity-miss :datom.db/miss)

(defn- db-cache-key [db]
  (when (and (map? db) (some? (:basis-t db)))
    (view-key db)))

;; A reader pinned to a single basis can visit millions of distinct IDs.
;; Rotate the whole small map rather than retaining the entire traversal.
(defn- remember-entity! [sk e eid stored]
  (let [weight (cache/footprint [e eid stored])]
    (when (and weight (<= weight 1048576))
      (swap! entity-cache
             (fn [cur]
               (let [reuse? (and (= sk (:key cur))
                                 (<= (+ (:weight cur) weight) 1048576)
                                 (<= (count (:entities cur)) 254))
                     entries (if reuse? (:entities cur) {})]
                 {:key sk :weight (+ weight (if reuse? (:weight cur) 0))
                  :entities (if (and (some? eid) (not= e eid))
                              (assoc entries e stored eid stored)
                              (assoc entries e stored))}))))))

(defn- many-attrs-for [sch]
  (let [c @schema-many-cache]
    (if (identical? (:schema c) sch)
      (:many c)
      (let [ms (set (keep (fn [[a _]] (when (datom.schema/many? sch a) a)) sch))]
        (reset! schema-many-cache {:schema sch :many ms})
        ms))))

(defn entity
  "Entity `e` as a map of attribute to value.

   A cardinality-many attribute collects into a VECTOR; a cardinality-one
   attribute holds its single value. `:db/id` is included so the result
   round-trips as transaction data.

   Cached for one complete immutable view, including schema and valid
   time. Hits record the same dependencies as the underlying lookup.

   REFUSES on a history view. A history db holds every value an attribute
   ever had, so folding it into a map would report an entity with three
   simultaneous ages — a value that never existed at any point in time.
   That is a category error rather than a rare edge, so it fails loudly:
   ask `datom.time/changes` for the history of a field."
  [db e]
  (if (= (:filter-mode db) :history)
    (throw (ex-info "entity is not meaningful on a history view (use datom.time/changes)"
                    {:entity e}))
    (let [sk (db-cache-key db)
          hit (when sk
                (let [c @entity-cache]
                  (when (= (:key c) sk)
                    (get (:entities c) e))))]
      (if (some? hit)
        (let [missing? (identical? hit entity-miss)]
          (if (and missing? (vector? e))
            (track-components! db :avet e)
            (track-components! db :eavt [e]))
          (when-not missing? hit))
        (let [eid (resolve-eid db e)
              projected (when (some? eid) (cr/projected-entity db eid))
              ds (when (and (some? eid) (nil? projected)) (datoms db :eavt eid))
              res (cond
                    projected (do (track-components! db :eavt [eid]) (:entity projected))
                    (empty? ds) nil
                    :else (let [many-set (many-attrs-for (schema-of db))]
                      (reduce (fn [acc d]
                                (let [a (get d 1)
                                      v (get d 2)]
                                  (if (contains? many-set a)
                                    (assoc acc a (conj (or (get acc a) []) v))
                                    (assoc acc a v))))
                              {:db/id eid}
                              ds)))]
          (when sk
            (remember-entity! sk e eid (if (nil? res) entity-miss res)))
          res)))))

(defn entities
  "Batch-hydrate a collection of entity ids in ONE store crossing in pure Enchant.
   Uses FBIP in-place map/vec updates inside `reduce`."
  [db eids]
  (if (= (:filter-mode db) :history)
    (throw (ex-info "entities is not meaningful on a history view" {:count (count eids)}))
    (let [ids (vec (keep #(resolve-eid db %) eids))]
      (if (empty? ids)
        []
        (let [ds (datoms-many db :eavt (mapv vector ids))
              many-set (many-attrs-for (schema-of db))
              grouped (reduce (fn [acc d]
                                (let [e (get d 0)
                                      a (get d 1)
                                      v (get d 2)
                                      m (or (get acc e) {:db/id e})
                                      m2 (if (contains? many-set a)
                                           (assoc m a (conj (or (get m a) []) v))
                                           (assoc m a v))]
                                  (assoc acc e m2)))
                              {}
                              ds)]
          (vec (keep #(get grouped %) ids)))))))

(defn attr-value
  "The value of `[e a]`, or nil.

   For a cardinality-many attribute this is the FIRST value, which is
   rarely what a caller wants — use `entity` or `datoms` there."
  [db e a]
  (let [ds (datoms db :eavt e a)]
    (if (empty? ds) nil (datom.index/-v (first ds)))))
