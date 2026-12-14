; datom/attr-basis.bl — the highest transaction that touched each attribute.
;
; ── Why this exists ──────────────────────────────────────────────────
;
; A derived column (the embedding corpus behind `similar-to`, a packed
; index, an HNSW graph) is a snapshot of ONE attribute's datoms. To decide
; whether it is still valid, the question is not "has the database moved?"
; but "has THIS ATTRIBUTE moved?".
;
; Asking the first question costs a full rebuild on every unrelated write:
; an audit datom, a label, a source title — none of them touch an
; embedding, and all of them advance the basis. Measured on knowledger's
; filali instance: assembling the 64 708-row embedding column costs 5.3 s
; (ETF decode) plus 2.1 s (quantise), so a rebuild per unrelated write is
; minutes of CPU during any ingest or agent run. That is why the
; application grew a hand-rolled second cache with a per-attribute
; fingerprint — the tier should have answered the question itself.
;
; ── The mechanism ────────────────────────────────────────────────────
;
; At commit time the connection already knows exactly which attributes the
; transaction wrote (`datom.change.broadcast/changed-attrs`, the same set the
; attribute-filtered subscriptions use). Fold those into a
; `{store → {attr → tx}}` table here, and `basis-t-for` answers the
; per-attribute question in O(1) from any db value.
;
; An attribute never written reads as the store's current basis: unknown
; is conservative (a rebuild), which is the only safe direction for a
; cache discriminator.

(ns datom.schema.basis
  (:require [datom.store] [datom.index.derived] [datom.schema.marks :as marks]))

(def ^:private TABLE :datom_attr_basis)

(defn- t2 [a b] (ec.core.collections.tuple/from-list (to-list [a b])))

(defn- table []
  (when (= :undefined (ets/info TABLE))
    ; Racy first-touch is fine: `ets/new` throws `:badarg` if a concurrent
    ; caller won, which means the table now exists — what we wanted.
    (try
      (ets/new TABLE (to-list [:set :public :named_table
                               (t2 :read_concurrency true)
                               (t2 :write_concurrency true)]))
      (catch _ :ok)))
  TABLE)

(defn- key-of
  "The store a mark is recorded AGAINST.

   A wrapper (`datom.store.overlay`, an instrumented store) keyed by its own
   record value would grow a second set of marks beside the real one — so a
   derived column built through a dry-run would look unknown to the base and
   rebuild, and a measured query would measure a cache build. The identity is
   the store at the bottom of the wrapper chain (`datom.store/identity-of`),
   asked HERE rather than at every call site, so no caller has to remember."
  [store]
  (datom.store/identity-of store))

(defn- publish!
  "Atomically join markers. Retrying re-reads the entire winning map; no stale
   writer can replace newer markers or discard an unrelated attribute."
  [key incoming]
  (loop []
    (let [hit (ets/lookup TABLE key)]
      (if (empty? hit)
        (let [merged (marks/merge-marks {} incoming)]
          (if (ets/insert_new TABLE (t2 key merged)) merged (recur)))
        (let [current (ec.core.collections.tuple/element-at-1 2 (first (to-list hit)))
              merged (marks/merge-marks current incoming)]
          (if (= merged current) current
            ;; Keep the matched key variable in the replacement, as ETS requires.
            (let [spec (list (tuple (tuple :"$1" :"$2")
                               (list (tuple :"=:=" :"$1" (tuple :const key))
                                     (tuple :"=:=" :"$2" (tuple :const current)))
                               (list (tuple (tuple :"$1" (tuple :const merged))))))]
              (if (= 1 (ets/select_replace TABLE spec)) merged (recur)))))))))

;; ── the durable tier ─────────────────────────────────────────────────
;;
;; The marks above live in ETS, which dies with the process. That is survivable
;; for the LIVE question ("has this column changed since I built it?") but fatal
;; for the one a restart asks: a fresh VM has no marks at all, so `basis-t-for`
;; answers unknown, and unknown means rebuild — the 8.8 s corpus rebuild that a
;; durable artifact exists to avoid is forced by a missing number, not by any
;; change to the data.
;;
;; Transaction marks are kept in one small record: `{attr → tx}`. Build hints
;; have a separate record, so readers never overwrite commit authority.
;; The transaction key is rewritten INSIDE the commit it describes (see
;; `record-ops`): a mark written after its data would leave a window where a
;; stale column looks valid, and the whole point of a mark is that it cannot lie.

(def MARK-IDENT
  "The small derived record holding every attribute's last-write transaction."
  [:datom.attr-basis])

(def BUILD-IDENT
  "Build evidence is separate from transactional writes: a reader must never
   overwrite the authoritative marker record while a commit publishes it."
  [:datom.attr-basis/build])

(def RETRACT-IDENT
  "Durable retraction evidence: `{:tracked? true :attrs #{attr ...}}`.
   Records every attribute that has ever received a retraction or excision
   since the store was created, so count-only index scans (`count-range`)
   can prove an attribute is append-only in O(1) and fail closed otherwise."
  [:datom.attr-basis/retractions])

(defn- write-marks [store]
  (or (datom.index.derived/get-record store MARK-IDENT) {}))

(defn- durable-retractions [store]
  (datom.index.derived/get-record store RETRACT-IDENT))

(defn- build-marks [store]
  (or (datom.index.derived/get-record store BUILD-IDENT) {}))

(defn- durable-marks [store]
  (marks/merge-marks (write-marks store) (build-marks store)))

(defn- hydrated?
  "Whether this store's marks have already been read from the store in THIS
   process. An EMPTY mark map counts as hydrated: the question is whether we
   have asked, not whether the answer was non-empty — otherwise every cold read
   would re-read the record forever."
  [store]
  (not (empty? (ets/lookup TABLE (t2 store :__marks_hydrated__)))))

(defn- mark-hydrated! [store]
  (ets/insert TABLE (t2 (t2 store :__marks_hydrated__) true)))

(defn hydrate!
  "Install this store's DURABLE marks into the ETS table, once per process.

   Called lazily from `basis-t-for`: a cold VM asks the store what it knows
   before concluding that it knows nothing. Idempotent and cheap after the first
   call (one ETS lookup). Returns the mark map."
  [store]
  (table)
  (let [store (key-of store) key (datom.store/cache-key store)]
    (if (nil? key)
      (try (durable-marks store) (catch _ {}))
      (if (hydrated? key)
        (let [hit (ets/lookup TABLE key)]
          (if (empty? hit) {} (ec.core.collections.tuple/element-at-1 2 (first (to-list hit)))))
        (let [durable (try (durable-marks store) (catch _ {}))
              merged (publish! key durable)]
          (mark-hydrated! key)
          merged)))))

(defn- retractions-state [store]
  (table)
  (let [store (key-of store)
        ckey (datom.store/cache-key store)]
    (if (nil? ckey)
      (try (durable-retractions store) (catch _ nil))
      (let [ek (t2 ckey :__retractions__)
            hit (ets/lookup TABLE ek)]
        (if-not (empty? hit)
          (ec.core.collections.tuple/element-at-1 2 (first (to-list hit)))
          (let [d (try (durable-retractions store) (catch _ nil))]
            (ets/insert TABLE (t2 ek d))
            d))))))

(defn append-only-attr?
  "True iff `store` has complete retraction tracking from creation AND `attr`
   has never been retracted or excised. Fail-closed (false) for legacy stores
   or unknown state."
  [store attr]
  (let [r (retractions-state store)]
    (and (map? r)
         (= true (:tracked? r))
         (not (contains? (:attrs r) attr)))))

(defn record-ops
  "Record the attributes `tx` wrote (and optionally which attributes had
   retractions/excisions), returning the store ops that make the records
   DURABLE — to be committed WITH the transaction's own ops.

   Both halves in one call on purpose. The ETS map is what the live process
   reads; the ops are what a later process reads. A caller that did only the
   first would work perfectly until a restart, and a caller that did only the
   second would rebuild on every write — so they are not two options, they are
   one write expressed twice. The five-argument form passes the ops to
   the supplied commit function before publishing and returns its result.
   A failed conditional commit must throw to suppress cache publication."
  ([store attrs tx] (record-ops store attrs tx attrs))
  ([store attrs tx retracted-attrs]
   (record-ops store attrs tx retracted-attrs identity))
  ([store attrs tx retracted-attrs commit]
   (table)
   (let [key (key-of store)
         prior-marks (write-marks key)
         incoming (reduce (fn [m a] (assoc m a tx)) {} attrs)
         prior-ret (durable-retractions key)
         ret-set (if (set? retracted-attrs) retracted-attrs (set retracted-attrs))
         next-ret (cond
                    (and (map? prior-ret) (= true (:tracked? prior-ret)))
                      {:tracked? true :attrs (into (or (:attrs prior-ret) #{}) ret-set)}
                    ;; Brand-new store (no prior marks and no prior retraction record):
                    ;; start tracking from creation. Legacy stores with existing marks
                    ;; stay untracked (fail closed).
                    (and (nil? prior-ret) (empty? prior-marks))
                      {:tracked? true :attrs ret-set}
                    :else nil)
         ;; Reader build notes use BUILD-IDENT and cannot race this map.
         mark-ops (datom.index.derived/put-ops MARK-IDENT (marks/merge-marks prior-marks incoming))
         ops (if (and (some? next-ret) (not= next-ret prior-ret))
               (into mark-ops (datom.index.derived/put-ops RETRACT-IDENT next-ret))
               mark-ops)
         ;; A rejected counter comparison must leave no speculative marks.
         result (commit ops)]
     (when-let [cache-key (datom.store/cache-key key)]
       (publish! cache-key incoming)
       (when (some? next-ret)
         (ets/insert TABLE (t2 (t2 cache-key :__retractions__) next-ret))))
     result)))

(defn note!
  "Raise the mark for `attr` to at least `tx`. Called when a cache BUILDS from
   the attribute at `tx`: whatever the column held then is what the derived
   artifact holds, so every later reader can ask a window that starts no
   earlier than this. Monotone (never lowers), so a real write recorded in
   between is not masked.

   DURABLE, and it has to be. A build is the only event that tells the store
   what a derived artifact holds — a store that has never been written through
   this code has no marks at all, so without this the artifact saved beside it
   would be rejected on every restart for ever, and the durable tier would only
   ever work for stores that also took writes. One small put per BUILD (not per
   read, not per query) is the price."
  [store attr tx]
  (table)
  (let [store (key-of store)
        durable (build-marks store)
        raised (if-let [key (datom.store/cache-key store)]
                 (publish! key {attr tx})
                 (marks/merge-marks (durable-marks store) {attr tx}))
        next (marks/merge-marks durable {attr tx})]
    (when (not= durable next)
      (datom.index.derived/put-record! store BUILD-IDENT next))
    ;; A concurrent build may lose another build hint on disk, causing only
    ;; an extra rebuild. It can never lower transactional write evidence.
    (get raised attr)))

(defn basis-t-for
  "The highest transaction that touched `attr` in `store`, or `fallback`
   when nothing has been recorded (unknown ⇒ treat as changed)."
  [store attr fallback]
  (when (marks/tracking?)
    (marks/record-attr! (key-of store) attr))
  ;; hydrate! already returns the selected marker map; do not copy it a
  ;; second time from ETS. Its durable reads retain the real store handle only
  ;; for this call, while global cache keys carry no native resource.
  (get (hydrate! store) attr fallback))

(defn committed-marks
  "One committed write snapshot, excluding reader hints and in-flight ETS marks."
  [store]
  (write-marks (key-of store)))

(defn write-basis-t-for
  "Highest COMMITTED write to attr, excluding reader build hints and in-flight
   ETS publication. Derived indexes use this as their completeness evidence."
  [store attr fallback]
  (when (marks/tracking?)
    (marks/record-attr! (key-of store) attr))
  (get (write-marks (key-of store)) attr fallback))

(defn release-store!
  "Retire memory-only markers for one underlying store; durable evidence stays.
   Late readers may rehydrate resource-neutral entries without pinning handles."
  [store]
  (when (not= :undefined (ets/info TABLE))
    (when-let [key (datom.store/cache-key store)]
      (ets/delete TABLE key)
      (ets/delete TABLE (t2 key :__marks_hydrated__))
      (ets/delete TABLE (t2 key :__retractions__)))
    ;; Also retire pre-upgrade keys during an owned lifetime release.
    (let [legacy (key-of store)]
      (ets/delete TABLE legacy)
      (ets/delete TABLE (t2 legacy :__marks_hydrated__))))
  :ok)

(defn forget!
  "Drop every ETS mark — including the hydrated flags, so the next read asks the
   store again. For tests and for a store replaced under a reused handle. The
   DURABLE record is untouched: this drops the cache, not the truth."
  []
  (if (not= :undefined (ets/info TABLE)) (ets/delete_all_objects TABLE) nil)
  :ok)

(defn durable-marks-of
  "The marks the STORE holds for `store`, read directly — the durable half, for
   tests and for a caller that wants to see what a fresh process would see."
  [store]
  (durable-marks (key-of store)))
