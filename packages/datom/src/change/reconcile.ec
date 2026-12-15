; datom/change/reconcile.bl — the projection EXECUTOR: owed and stale in, targets and
; records out, bounded concurrency, honest about what failed and why.
;
; Design: docs/connectors/entities-and-projections.md §3.5 (laws L4–L6).
;
; ── The algorithm, and the process that triggers it ─────────────────────────
;
; The WORK — read owed, apply with bounded concurrency, record target-first —
; does not need a process; what needs one is WHEN it runs (a tick, a watch, a
; button). So `drain!` is the bulk executor over a conn (one pass, bounded
; concurrency, testable without a VM process) and `packages/dev/lib/proc/reconcile.ec`
; is the durable trigger: a `proc.queue` job per owed/stale row, retried with
; backoff, re-judged against the current db before it acts.
;
; The two are ONE implementation of publication, not two. A row's execution is
; the primitives below — `owed-row` / `stale-row` to describe the work,
; `apply-row!` / `retire-row!` to publish it — and both the drain and the clause
; call them. There is no second answer to "what does applying a row mean?".
;
; ── The contract with the consumer ──────────────────────────────────────────
;
;   :apply   (fn [row prev-target] → {:target t} | {:skip reason} ; or THROW)
;            row = {:scope :src :rev :src-key :scope-key}. A THROW (or an
;            {:error …} return) is TRANSIENT: nothing is recorded, the row stays
;            owed and is retried on the next drain — an outage cannot suppress
;            a revision. {:skip reason} is TERMINAL: recorded, answers this
;            revision until it changes, keeps the previous target.
;   :retire  (fn [row target] → any ; or THROW = retried next drain)
;
; L4: an INTENT record (:pending) is written before apply; the consumer's apply
; writes the TARGET; this writes the ANSWER after it returns. A crash between
; the two leaves the row owed (pending answers nothing) AND visible to stale if
; the source leaves meanwhile; apply must therefore be idempotent on (src, rev)
; — re-applying the same bytes is a no-op upsert — and retire must tolerate a
; target it may never have written.
;
; ── Performance ─────────────────────────────────────────────────────────────
;
; Owed and stale are ONE query each per scope per drain. Applies run with
; `:concurrency` (default 4) in bounded waves. Network-bound work
; (downloads) overlaps; records are written by the caller's process in input order.

(ns datom.change.reconcile
  (:require [datom] [datom.change.projection :as pj] [datom.db :as db] [datom.schema :as schema]))

(defn source-key
  "The identity a record is keyed by. Projections may select a native unique
   identity attribute with :source-key; the connector default is :conn/key.
   Return nil when the source carries no identity, and refuse a configured
   non-identity attribute rather than silently coalescing unrelated sources.

   Public because a queued job re-reads its row against the CURRENT db and must
   name the same source the owed/stale queries produced; a second spelling of
   this lookup would be a second answer to one question."
  ([database e] (source-key database {} e))
  ([database p e]
   (let [attr (:source-key p :conn/key)
         _ (when (and (contains? p :source-key) (not (schema/identity-attr? (db/schema-of database) attr)))
             (throw (ex-info "Projection source-key is not a native identity attribute"
                      {:kind :invalid-projection-source-key :projection (:ident p) :attribute attr})))
         ds (into [] (datom/datoms database :eavt e attr))]
    (if (empty? ds) nil (nth (first ds) 2)))))

(defn owed-row
  "The row for ONE owed `[scope src rev]` triple against `db`: the identity a
   consumer's `:apply` acts on (`:scope :src :rev :src-key :scope-key`) plus
   `:prev`, the last good target this row's record holds (nil when there is
   none). nil when the source carries no configured identity — it vanished between the
   query and the row."
  [db p sk scope src rev]
  (let [k (source-key db p src)]
    (if (nil? k)
      nil
      {:scope scope :src src :rev rev :src-key k :scope-key sk
       :prev (:proj/target (pj/record p db sk k))})))

(defn stale-row
  "The row for ONE stale `[record src]` pair: the same keys, plus `:rec` (the
   entity `retire-tx` writes) and `:prev` (the record's last target, which
   `:retire` receives). `:rev` rides along for the caller's bookkeeping; the
   consumer's `:retire` is handed every key but `:prev`/`:rec`."
  [db p sk scope rec src]
  (let [r (datom/pull db [:proj/rev :proj/target :proj/key] rec)
        ;; Retire the identity whose target was published even when its current
        ;; identity attribute was withdrawn. The durable record retains it.
        key (if (:proj/key r) (get (:proj/key r) 2) (source-key db p src))]
    {:scope scope :src src :src-key key :scope-key sk
     :rev (:proj/rev r) :prev (:proj/target r) :rec rec}))

(defn- invoke-apply [row apply-fn]
  (try (apply-fn (dissoc row :prev) (:prev row))
       (catch e {:error (str e)})))

(defn- record-answer! [conn p row r]
  (cond
    (and (map? r) (contains? r :target))
      (do (datom/transact! conn (pj/record-tx p row {:state :applied
                                                     :target (:target r)}))
          {:state :applied})
    (and (map? r) (contains? r :skip))
      (do (datom/transact! conn (pj/record-tx p row {:state :skipped
                                                     :reason (str (:skip r))}))
          {:state :skipped :reason (:skip r)})
    (and (map? r) (contains? r :defer))
      ;; The pending intent stays owed. Deferral is neither publication nor
      ;; failure, and must never manufacture an applied/skipped answer.
      {:state :deferred :reason (:defer r)}
    (and (map? r) (contains? r :error))
      {:state :error :error (:error r)}
    :else
      {:state :error :error (str r)}))

(defn apply-row!
  "Publish ONE owed row through `apply-fn`, with the executor's exact
   publication semantics: the INTENT record (`:pending`) is written BEFORE apply
   (L4), apply runs, and the ANSWER (`:applied` / `:skipped`) is written after
   it returns. A throw — or an `{:error …}` return — writes NO answer, so the
   row stays owed and the next attempt may publish it; an outage cannot
   suppress a revision.

   → {:state :applied}
   | {:state :skipped :reason r}
   | {:state :deferred :reason r}
   | {:state :error :error e}

   The bulk `drain!` and the queued clause both call this, so a job and a drain
   cannot diverge on what publication means."
  [conn p row apply-fn]
  (datom/transact! conn (pj/record-tx p row {:state :pending}))
  (record-answer! conn p row (invoke-apply row apply-fn)))

(defn retire-row!
  "Retire ONE stale row through `retire-fn` and record the retirement. A throw
   means the retire did NOT happen and NOTHING is recorded, so the row stays
   stale and is retried next pass.

   → :retired | {:error e}"
  [conn p row retire-fn]
  (try
    (retire-fn (dissoc row :prev :rec) (:prev row))
    (datom/transact! conn (pj/retire-tx (:rec row)))
    :retired
    (catch e {:error (str e)})))

(defn- now-ms [] (ec.core.time/monotonic-time :millisecond))

(defn- launch! [reply slot row apply-fn]
  (ec.system.process/spawn
    (fn []
      (let [result (invoke-apply row apply-fn)]
        (ec.system.process/send reply [reply slot (now-ms) result])))))

(defn- receive-row [reply slot deadline]
  (let [remaining (max 0 (- deadline (now-ms)))]
    (receive
      [ticket i finished result] :when (and (= ticket reply) (= i slot))
        (when (<= finished deadline) {:result result})
      (after remaining nil))))

(defn- drain-wave! [conn p rows apply-fn timeout-ms]
  ;; Only the owner can record answers. A callback can complete externally
  ;; after a timeout. Its stale reply must never overwrite a later revision.
  (doseq [row rows]
    (datom/transact! conn (pj/record-tx p row {:state :pending})))
  (let [reply (ec.system.process/create-alias)
        workers (atom {})
        deadline (+ (now-ms) timeout-ms)]
    (try
      (doseq [i (range (count rows))]
        (swap! workers assoc i (launch! reply i (nth rows i) apply-fn)))
      (mapv (fn [i]
              (if-let [answer (receive-row reply i deadline)]
                (do (swap! workers dissoc i)
                    (record-answer! conn p (nth rows i) (:result answer)))
                {:state :error :error :timeout}))
            (range (count rows)))
      (finally
        (ec.system.process/unalias reply)
        (doseq [[i pid] @workers]
          (ec.system.process/exit pid :kill)
          (receive [ticket slot _ _] :when (and (= ticket reply) (= slot i)) nil
                   (after 0 nil)))))))

(defn- drain-rows! [conn p rows apply-fn width timeout-ms]
  (loop [start 0 results (list)]
    (if (>= start (count rows)) (reverse results)
      (let [end (min (count rows) (+ start width))
            wave (drain-wave! conn p (subvec rows start end) apply-fn timeout-ms)
            next-results (reduce conj results wave)]
        ;; Native host calls can outlive process cancellation. Stop issuing
        ;; work after an uncertain timeout and leave later rows owed.
        (if (some #(= :timeout (:error %)) wave)
          (concat (reverse next-results) (repeat (- (count rows) end) {:state :deferred :reason :timeout}))
          (recur end next-results))))))

(defn drain!
  "One drain of projection `p` for `scope` over `conn`:
     1. stale → :retire, then retire-tx (unless `:paused?` — a paused scope
        retires NOTHING; its stale rows wait);
     2. owed  → :apply with bounded concurrency, then record-tx per answer.

   Each wave shares a positive timeout in milliseconds. When a result times
   out, later waves are deferred. External effects may still complete. Use
   only idempotent callbacks and a single drain owner per projection scope.
   opts {:rules :scope-key :apply :retire :concurrency 4 :timeout-ms 300000
         :paused? false :limit nil}. `:limit` bounds the owed rows applied in
   one drain (the rest stay owed) so a first sync of 10 000 files progresses
   in visible steps. → {:applied n :skipped n :failed n :retired n
   :deferred n :owed-left n :errors [{:src-key :error} …] :ms n}

   A row's description and its publication both come from the primitives above,
   so `proc.reconcile`'s queued job performs a row EXACTLY as this bulk pass
   does — one implementation of publication, two triggers."
  [conn p scope opts]
  (let [t0 (ec.core.time/monotonic-time :millisecond)
        width (get opts :concurrency 4)
        timeout-ms (get opts :timeout-ms 300000)
        _ (when-not (and (int? width) (pos? width) (int? timeout-ms) (pos? timeout-ms))
            (throw (ex-info "Invalid projection worker limits" {:kind :invalid-projection-limits})))
        rules (get opts :rules [])
        sk (:scope-key opts)
        apply-fn (:apply opts)
        retire-fn (:retire opts)
        db (datom/db conn)
        stale (if (:paused? opts) [] (into [] (pj/stale p db rules scope)))
        retired (reduce (fn [n pair]
                          (let [row (stale-row db p sk scope (nth pair 0) (nth pair 1))]
                            (if (= :retired (retire-row! conn p row retire-fn))
                              (+ n 1) n)))
                        0 stale)
        db (datom/db conn)
        owed-all (into [] (sort-by (fn [r] (str (nth r 1))) (pj/owed p db rules scope)))
        owed (if (some? (:limit opts)) (into [] (take (:limit opts) owed-all)) owed-all)
        rows (into [] (keep (fn [t] (owed-row db p sk (nth t 0) (nth t 1) (nth t 2))) owed))
        results (drain-rows! conn p rows apply-fn width timeout-ms)
        pairs (into [] (map (fn [a b] [a b]) rows results))
        answered? (fn [r] (or (= :applied (get r :state)) (= :skipped (get r :state))))
        answers (filter (fn [pair] (answered? (nth pair 1))) pairs)
        deferred (filter (fn [pair] (= :deferred (:state (nth pair 1)))) pairs)
        errors (filter (fn [pair] (and (not (answered? (nth pair 1)))
                                     (not= :deferred (:state (nth pair 1))))) pairs)]
    {:applied (count (filter (fn [pair] (= :applied (get (nth pair 1) :state))) answers))
     :skipped (count (filter (fn [pair] (= :skipped (get (nth pair 1) :state))) answers))
     :deferred (count deferred)
     :failed (count errors)
     :retired retired
     :owed-left (- (count owed-all) (count answers))
     :errors (mapv (fn [pair] {:src-key (:src-key (nth pair 0))
                               :error (get (nth pair 1) :error (str (nth pair 1)))})
                   errors)
     :ms (- (ec.core.time/monotonic-time :millisecond) t0)}))

(defn status
  "What a console shows for (projection, scope): owed and stale counts, records
   by state, skip reasons with counts. Queries only."
  [db p scope rules]
  (let [skipped (into [] (datom/q '[:find ?r ?e :in $ ?of ?scope
                                    :where [?e :proj/of ?of] [?e :proj/scope ?scope]
                                           [?e :proj/state :skipped] [?e :proj/reason ?r]]
                                  db (:ident p) scope))]
    {:owed (count (pj/owed p db rules scope))
     :stale (count (pj/stale p db rules scope))
     :records (pj/counts p db scope)
     :skipped-by-reason (frequencies (map first skipped))}))
