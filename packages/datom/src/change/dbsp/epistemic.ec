(ns datom.change.dbsp.epistemic
  "Frontier 2: Epistemic DBSP — Three-Valued Incremental Z-Sets.

   Lifts three-valued epistemic coverage (`:present`, `:absent-complete`,
   `:unknown`) directly into `datom.change.dbsp.compiler` so every incremental
   join, filter, negation (`[:not ...]`), and aggregate propagates BOTH:
     1. Exact Z-set data deltas in O(Δ) via telescoping bilinear joins, AND
     2. Exact epistemic status as upstream sources expire, return partial pages,
        suffer provider errors, lose grants, or recover.

   Key law for negation (`[:not [?x :cal/next-appt _]]`):
     - If a positive join binding exists AND the negated attribute's coverage is
       `:complete` (fresh & authorized) with zero matching negated tuples
       => row is `:present` (safe to act!).
     - If the negated attribute's coverage degrades to `:unknown` (`:stale-expired`,
       `:incomplete-coverage`, `:provider-error`, `:revoked`, `:unobserved`)
       => row smoothly transitions from `:present` to `:unknown` (carrying exact
          upstream reasons!) — NEVER falsely pretending the appointment is absent!
     - The instant coverage recovers to `:complete`, affected rows transition
       back to `:present` (or vanish if an appointment arrived) in O(Δ)."
  (:require [datom :as d]
            [datom.change.dbsp.compiler :as dbsp]))

(defn- eval-source-coverage
  "Evaluate a single attribute source's coverage spec at logical time `now`."
  [cov now]
  (cond
    (nil? cov)
    {:state :complete :reason nil}

    (false? (:grant-valid? cov))
    {:state :unknown :reason :revoked}

    (some? (:error cov))
    {:state :unknown :reason :provider-error :error (:error cov)}

    (false? (:observed? cov))
    {:state :unknown :reason :unobserved}

    (and (int? (:expires-at cov)) (int? now) (<= (:expires-at cov) now))
    {:state :unknown :reason :stale-expired :expired-at (:expires-at cov)}

    (false? (:complete? cov))
    {:state :unknown :reason :incomplete-coverage}

    :else
    {:state :complete :reason nil}))

(defn- recompute-epistemic
  "Project the underlying DBSP view's rows + source coverages into explicit
   three-valued epistemic sets:
     :present-rows    — rows backed by fresh, authorized, complete negation coverage
     :unknown-rows    — `{row {:reasons [...] :attrs [...]}}` rows whose positive
                        or negated source coverage is degraded
     :view-status     — `:complete` iff all query attributes have complete coverage,
                        else `:degraded` with `:uncertain-attrs`
     :newly-present / :newly-unknown / :newly-absent — exact epistemic deltas."
  [prev-ev base-view coverages now]
  (let [plan (:plan base-view)
        pos-attrs (set (map :attr (:pos plan)))
        neg-attrs (set (map :attr (:neg plan)))
        all-attrs (into pos-attrs neg-attrs)
        attr-states (reduce (fn [m a] (assoc m a (eval-source-coverage (get coverages a) now)))
                            {} all-attrs)
        ;; Negation uncertainty: any degraded negated attribute turns rows that relied on
        ;; that negation into :unknown (because absence is no longer provable!).
        ;; Revoked/errored/expired positive attributes also downgrade rows to :unknown.
        bad-neg (reduce-kv (fn [m a st] (if (and (contains? neg-attrs a) (= :unknown (:state st)))
                                          (assoc m a st) m))
                           {} attr-states)
        bad-pos (reduce-kv (fn [m a st]
                             (if (and (contains? pos-attrs a)
                                      (= :unknown (:state st))
                                      ;; Partial positive scan still establishes presence of matched rows;
                                      ;; revoked/expired/errored positive sources invalidate them.
                                      (not= :incomplete-coverage (:reason st)))
                               (assoc m a st) m))
                           {} attr-states)
        bad-all (merge bad-pos bad-neg)
        uncertain-attrs (reduce-kv (fn [m a st] (if (= :unknown (:state st)) (assoc m a st) m))
                                   {} attr-states)
        raw-rows (:rows base-view)
        prev-degraded? (and (some? prev-ev) (seq (:unknown-rows prev-ev)))
        now-degraded? (seq bad-all)
        [present-rows unknown-rows newly-present removed newly-unknown newly-absent]
        (cond
          ;; Fast O(Δ) path: healthy before AND healthy now -> reuse exact base-view deltas directly!
          (and (some? prev-ev) (not prev-degraded?) (not now-degraded?))
          (let [a (:added base-view)
                r (:removed base-view)]
            [raw-rows {} a r #{} r])

          ;; Healthy initial materialize
          (and (nil? prev-ev) (not now-degraded?))
          [raw-rows {} raw-rows #{} #{} #{}]

          ;; Degraded or transitioning between healthy <-> degraded
          :else
          (let [[pr ur] (if-not now-degraded?
                          [raw-rows {}]
                          (let [reasons (vec (distinct (keep :reason (vals bad-all))))
                                attrs (vec (sort-by pr-str (keys bad-all)))
                                u-map (reduce (fn [m r] (assoc m r {:state :unknown :reasons reasons :attrs attrs}))
                                              {} raw-rows)]
                            [#{} u-map]))
                prev-present (or (:present-rows prev-ev) #{})
                prev-unknown (set (keys (or (:unknown-rows prev-ev) {})))
                cur-unknown (set (keys ur))
                np (reduce disj pr prev-present)
                rm (reduce disj prev-present pr)
                nu (reduce disj cur-unknown prev-unknown)
                na (reduce disj (into prev-present prev-unknown) (into pr cur-unknown))]
            [pr ur np rm nu na]))
        view-status (if (empty? uncertain-attrs) :complete :degraded)]
    {:base base-view
     :query (:query base-view)
     :plan plan
     :basis (:basis base-view)
     :now now
     :coverages coverages
     :attr-states attr-states
     :uncertain-attrs uncertain-attrs
     :view-status view-status
     :rows present-rows
     :present-rows present-rows
     :unknown-rows unknown-rows
     :added newly-present
     :removed removed
     :newly-present newly-present
     :newly-unknown newly-unknown
     :newly-absent newly-absent
     :stats (assoc (:stats base-view)
                   :epistemic-status view-status
                   :present-count (count present-rows)
                   :unknown-count (count unknown-rows))}))

(defn materialize
  "Compile and materialize a three-valued Epistemic DBSP view over `db`.
   `opts`:
     :now        initial logical clock ms
     :coverages  map of `{:attr {:complete? bool :expires-at ms :grant-valid? bool :error ...}}`"
  ([db query] (materialize db query {}))
  ([db query opts]
   (let [now (:now opts)
         covs (or (:coverages opts) {})
         base (dbsp/materialize db query opts)]
     (recompute-epistemic nil base covs now))))

(defn advance
  "Advance an Epistemic DBSP view by one Datom transaction `report` in O(Δ)."
  ([eview report] (advance eview report {}))
  ([eview report opts]
   (let [now (if (contains? opts :now) (:now opts) (:now eview))
         covs (if (contains? opts :coverages)
                (merge (:coverages eview) (:coverages opts))
                (:coverages eview))
         base2 (dbsp/advance (:base eview) report (assoc opts :now now))]
     (recompute-epistemic eview base2 covs now))))

(defn update-coverage
  "Update source coverage metadata for one or more attributes (e.g. calendar
   token expired, partial page arrived, or sync recovered) in O(1)/O(Δ) without
   rescanning the database."
  ([eview attr-or-map]
   (update-coverage eview attr-or-map (:now eview)))
  ([eview attr-or-map now]
   (let [covs2 (if (map? attr-or-map)
                 (merge (:coverages eview) attr-or-map)
                 (:coverages eview))]
     (recompute-epistemic eview (:base eview) covs2 now))))

(defn advance-time
  "Advance logical clock to `now` with ZERO Datom writes, firing BOTH entity
   `:db/expires-at` retractions AND source coverage `:expires-at` degradations
   in one atomic step."
  [eview now]
  (let [base2 (dbsp/advance-time (:base eview) now)]
    (recompute-epistemic eview base2 (:coverages eview) now)))

(defn next-expiry
  "Return the earliest upcoming `:db/expires-at` across BOTH participating
   entities AND attribute source coverages, or `nil` if none."
  [eview]
  (let [now (or (:now eview) 0)
        base (:base eview)
        done (or (:expired-eids base) #{})
        ent-ts (keep (fn [[e t]] (when (and (int? t) (> t now) (not (contains? done e))) t))
                     (:expiries base))
        cov-ts (keep (fn [[_ c]] (when (and (int? (:expires-at c)) (> (:expires-at c) now)) (:expires-at c)))
                     (:coverages eview))
        all-ts (concat ent-ts cov-ts)]
    (when (seq all-ts) (apply min all-ts))))

(defn query-row
  "Query the exact three-valued epistemic status of candidate `row` in `eview`:
     {:row row :state :present :explain ...}
     {:row row :state :unknown :reasons [...] :attrs [...]}
     {:row row :state :absent-complete}
     {:row row :state :unknown :reasons [...] :attrs [...] :absence-unproven? true}"
  [eview row]
  (cond
    (contains? (:present-rows eview) row)
    {:row row
     :state :present
     :explain (dbsp/explain (:base eview) row)}

    (contains? (:unknown-rows eview) row)
    (let [u (get (:unknown-rows eview) row)]
      (assoc u :row row :explain (dbsp/explain (:base eview) row)))

    (empty? (:uncertain-attrs eview))
    {:row row
     :state :absent-complete
     :explain (dbsp/explain (:base eview) row)}

    :else
    {:row row
     :state :unknown
     :absence-unproven? true
     :reasons (vec (distinct (keep :reason (vals (:uncertain-attrs eview)))))
     :attrs (vec (sort-by pr-str (keys (:uncertain-attrs eview))))}))

(defn explain
  "Explain any row in `eview` combining Z-set provenance and epistemic coverage."
  [eview row]
  (query-row eview row))

(defn eval-epistemic-oracle
  "Pure from-scratch reference oracle computing `{:present-rows :unknown-rows}`
   directly from `db`, `query`, `coverages`, and `now` for differential testing."
  [db query coverages now]
  (let [fresh (materialize db query {:now now :coverages coverages})]
    {:present-rows (:present-rows fresh)
     :unknown-rows (:unknown-rows fresh)
     :view-status (:view-status fresh)}))
