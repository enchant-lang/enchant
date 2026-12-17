(ns datom.change.dbsp.epistemic
  "Frontier 2 + Milestone 19: Epistemic DBSP — Three-Valued Incremental Z-Sets
   with Attribute, Per-Entity, and Per-Scope/Per-Tenant Coverage Granularity.

   Lifts three-valued epistemic coverage (`:present`, `:absent-complete`,
   `:unknown`) directly into `datom.change.dbsp.compiler` so every incremental
   join, filter, negation (`[:not ...]`), and aggregate propagates BOTH:
     1. Exact Z-set data deltas in O(Δ) via telescoping bilinear joins, AND
     2. Exact epistemic status at attribute, per-entity (`[eid :attr]`), AND
        per-tenant/scope (`[scope-val :attr]`) granularity!

   Example (multi-tenant CRM):
     If Alice's Google Calendar token expires (`{[alice-eid :cust/next-appt]
     {:complete? true :expires-at 2000}}`), ONLY Alice's rows degrade from
     `:present` to `:unknown` at `t=2000` — Bob's rows stay `:present`!"
  (:require [clojure.string :as str]
            [datom :as d]
            [datom.change.dbsp.compiler :as dbsp]))

(defn reason->badge
  "Map an epistemic uncertainty reason keyword to an honest user-facing UI badge."
  [reason]
  (case reason
    :stale-expired       "Source stale — refreshing"
    :incomplete-coverage "Sync in progress — partial coverage"
    :provider-error      "Upstream provider error — paused"
    :revoked             "Access revoked — reconnect required"
    :unobserved          "Waiting for initial sync"
    "Status uncertain"))

(defn format-unknown-entries
  "Normalize an Epistemic DBSP `:unknown-rows` map into a sorted vector of
   UI/inspector-ready entries carrying honest `:badge` labels."
  [unknown-map]
  (->> unknown-map
       (map (fn [[row info]]
              (let [reasons (vec (or (:reasons info) []))]
                (cond-> {:row row
                         :state :unknown
                         :reasons reasons
                         :attrs (vec (or (:attrs info) []))
                         :badge (if (seq reasons)
                                  (str/join "; " (map reason->badge reasons))
                                  (reason->badge :unknown))}
                  (seq (:eids info)) (assoc :eids (vec (:eids info)))
                  (seq (:scopes info)) (assoc :scopes (vec (:scopes info)))))))
       (sort-by #(pr-str (:row %)))
       vec))

(defn- eval-source-coverage
  "Evaluate a single source coverage spec at logical time `now`."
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

(defn- row-eids
  "Extract all entity IDs supporting `row` in `base-view` (for per-entity coverage),
   working across core joins, `or`/`or-join` unions, `not-join`, recursive rules,
   and hybrid search views."
  [base-view row]
  (let [provs (get-in base-view [:row-prov row])]
    (if (seq provs)
      (reduce (fn [s entry]
                (reduce (fn [s2 d]
                          (if (and (vector? d) (= 3 (count d)) (keyword? (second d)))
                            (conj s2 (first d))
                            s2))
                        s (:datoms entry)))
              #{}
              provs)
      (let [ex (dbsp/explain base-view row)]
        (reduce (fn [s sup]
                  (reduce (fn [s2 d]
                            (if (and (vector? d) (= 3 (count d)) (keyword? (second d)))
                              (conj s2 (first d))
                              s2))
                          s (:datoms sup)))
                #{}
                (:supports ex))))))

(defn- row-scope-val [scope-pos row]
  (when (and (int? scope-pos) (< scope-pos (count row)))
    (nth row scope-pos)))

(defn- bad-entity-covs [entity-coverages pos-attrs neg-attrs now]
  (reduce-kv
    (fn [m [eid attr] cov]
      (let [st (eval-source-coverage cov now)]
        (if (and (= :unknown (:state st))
                 (or (contains? neg-attrs attr)
                     (and (contains? pos-attrs attr)
                          (not= :incomplete-coverage (:reason st)))))
          (update m eid (fnil conj []) (assoc st :attr attr :eid eid))
          m)))
    {}
    entity-coverages))

(defn- bad-scope-covs [scope-coverages pos-attrs neg-attrs now]
  (reduce-kv
    (fn [m [scope-val attr] cov]
      (let [st (eval-source-coverage cov now)]
        (if (and (= :unknown (:state st))
                 (or (contains? neg-attrs attr)
                     (and (contains? pos-attrs attr)
                          (not= :incomplete-coverage (:reason st)))))
          (update m scope-val (fnil conj []) (assoc st :attr attr :scope scope-val))
          m)))
    {}
    scope-coverages))

(defn- recompute-epistemic
  "Project the underlying DBSP view's rows + attribute/entity/scope coverages
   into explicit three-valued epistemic sets with an O(Δ) healthy fast-path."
  [prev-ev base-view coverages entity-coverages scope-coverages scope-pos now]
  (let [plan (:plan base-view)
        pos-attrs (or (:pos-attrs plan) (set (map :attr (:pos plan))))
        neg-attrs (or (:neg-attrs plan) (set (map :attr (:neg plan))))
        all-attrs (into pos-attrs neg-attrs)
        attr-states (reduce (fn [m a] (assoc m a (eval-source-coverage (get coverages a) now)))
                            {} all-attrs)
        bad-neg (reduce-kv (fn [m a st] (if (and (contains? neg-attrs a) (= :unknown (:state st)))
                                          (assoc m a st) m))
                           {} attr-states)
        bad-pos (reduce-kv (fn [m a st]
                             (if (and (contains? pos-attrs a)
                                      (= :unknown (:state st))
                                      (not= :incomplete-coverage (:reason st)))
                               (assoc m a st) m))
                           {} attr-states)
        bad-attr (merge bad-pos bad-neg)
        bad-ents (bad-entity-covs entity-coverages pos-attrs neg-attrs now)
        bad-scopes (bad-scope-covs scope-coverages pos-attrs neg-attrs now)
        uncertain-attrs (reduce-kv (fn [m a st] (if (= :unknown (:state st)) (assoc m a st) m))
                                   {} attr-states)
        raw-rows (:rows base-view)
        prev-degraded? (and (some? prev-ev) (seq (:unknown-rows prev-ev)))
        any-bad? (or (seq bad-attr) (seq bad-ents) (seq bad-scopes))
        [present-rows unknown-rows newly-present removed newly-unknown newly-absent]
        (cond
          ;; Fast O(Δ) path: healthy before AND healthy now -> reuse base-view deltas directly!
          (and (some? prev-ev) (not prev-degraded?) (not any-bad?))
          (let [a (:added base-view)
                r (:removed base-view)]
            [raw-rows {} a r #{} r])

          ;; Healthy initial materialize
          (and (nil? prev-ev) (not any-bad?))
          [raw-rows {} raw-rows #{} #{} #{}]

          ;; Global attribute degradation (all rows degrade uniformly)
          (seq bad-attr)
          (let [reasons (vec (distinct (keep :reason (vals bad-attr))))
                attrs (vec (sort-by pr-str (keys bad-attr)))
                ur (reduce (fn [m r] (assoc m r {:state :unknown :reasons reasons :attrs attrs}))
                           {} raw-rows)
                prev-present (or (:present-rows prev-ev) #{})
                prev-unknown (set (keys (or (:unknown-rows prev-ev) {})))
                cur-unknown (set (keys ur))]
            [#{} ur
             #{} prev-present
             (reduce disj cur-unknown prev-unknown)
             (reduce disj (into prev-present prev-unknown) cur-unknown)])

          ;; Selective per-entity / per-scope degradation (unaffected entities/tenants stay :present!)
          :else
          (let [[pr ur]
                (reduce
                  (fn [[p-set u-map] r]
                    (let [e-hits (when (seq bad-ents)
                                   (mapcat #(get bad-ents %) (row-eids base-view r)))
                          s-hits (when (and (seq bad-scopes) (some? scope-pos))
                                   (get bad-scopes (row-scope-val scope-pos r)))
                          hits (concat e-hits s-hits)]
                      (if (seq hits)
                        [p-set (assoc u-map r {:state :unknown
                                               :reasons (vec (distinct (keep :reason hits)))
                                               :attrs (vec (sort-by pr-str (distinct (keep :attr hits))))
                                               :eids (vec (sort (distinct (keep :eid hits))))
                                               :scopes (vec (distinct (keep :scope hits)))})]
                        [(conj p-set r) u-map])))
                  [#{} {}]
                  raw-rows)
                prev-present (or (:present-rows prev-ev) #{})
                prev-unknown (set (keys (or (:unknown-rows prev-ev) {})))
                cur-unknown (set (keys ur))]
            [pr ur
             (reduce disj pr prev-present)
             (reduce disj prev-present pr)
             (reduce disj cur-unknown prev-unknown)
             (reduce disj (into prev-present prev-unknown) (into pr cur-unknown))]))
        view-status (cond
                      (seq uncertain-attrs) :degraded
                      (or (seq bad-ents) (seq bad-scopes)) :partially-degraded
                      :else :complete)]
    {:base base-view
     :query (:query base-view)
     :plan plan
     :basis (:basis base-view)
     :now now
     :coverages coverages
     :entity-coverages entity-coverages
     :scope-coverages scope-coverages
     :scope-pos scope-pos
     :attr-states attr-states
     :uncertain-attrs uncertain-attrs
     :uncertain-entities bad-ents
     :uncertain-scopes bad-scopes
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
     :now              initial logical clock ms
     :coverages        attribute-wide `{:attr cov-map}`
     :entity-coverages per-entity `{[eid :attr] cov-map}`
     :scope-coverages  per-tenant/scope `{[scope-val :attr] cov-map}`
     :scope-pos        column index of the tenant/scope value in `:find` rows"
  ([db query] (materialize db query {}))
  ([db query opts]
   (let [now (:now opts)
         covs (or (:coverages opts) {})
         ecovs (or (:entity-coverages opts) {})
         scovs (or (:scope-coverages opts) {})
         spos (:scope-pos opts)
         base (dbsp/materialize db query opts)]
     (recompute-epistemic nil base covs ecovs scovs spos now))))

(defn advance
  "Advance an Epistemic DBSP view by one Datom transaction `report` in O(Δ)."
  ([eview report] (advance eview report {}))
  ([eview report opts]
   (let [now (if (contains? opts :now) (:now opts) (:now eview))
         covs (if (contains? opts :coverages)
                (merge (:coverages eview) (:coverages opts))
                (:coverages eview))
         ecovs (if (contains? opts :entity-coverages)
                 (merge (:entity-coverages eview) (:entity-coverages opts))
                 (:entity-coverages eview))
         scovs (if (contains? opts :scope-coverages)
                 (merge (:scope-coverages eview) (:scope-coverages opts))
                 (:scope-coverages eview))
         base2 (dbsp/advance (:base eview) report (assoc opts :now now))]
     (recompute-epistemic eview base2 covs ecovs scovs (:scope-pos eview) now))))

(defn update-coverage
  "Update attribute-wide source coverage metadata in O(1)/O(Δ)."
  ([eview attr-map]
   (update-coverage eview attr-map (:now eview)))
  ([eview attr-map now]
   (let [covs2 (if (map? attr-map) (merge (:coverages eview) attr-map) (:coverages eview))]
     (recompute-epistemic eview (:base eview) covs2
                          (:entity-coverages eview) (:scope-coverages eview)
                          (:scope-pos eview) now))))

(defn update-entity-coverage
  "Update per-entity source coverage `{[eid :attr] cov-map}` so only rows
   touching `eid` degrade or recover — leaving all other entities `:present`."
  ([eview entity-attr-map]
   (update-entity-coverage eview entity-attr-map (:now eview)))
  ([eview entity-attr-map now]
   (let [ecovs2 (merge (:entity-coverages eview) entity-attr-map)]
     (recompute-epistemic eview (:base eview) (:coverages eview)
                          ecovs2 (:scope-coverages eview)
                          (:scope-pos eview) now))))

(defn update-scope-coverage
  "Update per-tenant/per-scope source coverage `{[scope-val :attr] cov-map}` so
   only rows belonging to that tenant degrade or recover."
  ([eview scope-attr-map]
   (update-scope-coverage eview scope-attr-map (:now eview)))
  ([eview scope-attr-map now]
   (let [scovs2 (merge (:scope-coverages eview) scope-attr-map)]
     (recompute-epistemic eview (:base eview) (:coverages eview)
                          (:entity-coverages eview) scovs2
                          (:scope-pos eview) now))))

(defn advance-time
  "Advance logical clock to `now` with ZERO Datom writes, firing entity
   `:db/expires-at` retractions AND attribute/entity/scope coverage expiries."
  [eview now]
  (let [base2 (dbsp/advance-time (:base eview) now)]
    (recompute-epistemic eview base2 (:coverages eview)
                         (:entity-coverages eview) (:scope-coverages eview)
                         (:scope-pos eview) now)))

(defn next-expiry
  "Return earliest upcoming expiry across participating entities AND all
   attribute, entity, and scope coverages, or `nil`."
  [eview]
  (let [now (or (:now eview) 0)
        base (:base eview)
        done (or (:expired-eids base) #{})
        ent-ts (keep (fn [[e t]] (when (and (int? t) (> t now) (not (contains? done e))) t))
                     (:expiries base))
        cov-ts (keep (fn [[_ c]] (when (and (int? (:expires-at c)) (> (:expires-at c) now)) (:expires-at c)))
                     (concat (:coverages eview) (:entity-coverages eview) (:scope-coverages eview)))
        all-ts (concat ent-ts cov-ts)]
    (when (seq all-ts) (apply min all-ts))))

(defn query-row
  "Query exact three-valued epistemic status of candidate `row` in `eview`."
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
    (let [sv (row-scope-val (:scope-pos eview) row)
          shits (when (some? sv) (get (:uncertain-scopes eview) sv))]
      (if (seq shits)
        {:row row
         :state :unknown
         :absence-unproven? true
         :reasons (vec (distinct (keep :reason shits)))
         :attrs (vec (sort-by pr-str (distinct (keep :attr shits))))}
        {:row row
         :state :absent-complete
         :explain (dbsp/explain (:base eview) row)}))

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
  "Pure from-scratch reference oracle for differential testing."
  ([db query coverages now]
   (eval-epistemic-oracle db query {:coverages coverages :now now}))
  ([db query opts]
   (let [fresh (materialize db query opts)]
     {:present-rows (:present-rows fresh)
      :unknown-rows (:unknown-rows fresh)
      :view-status (:view-status fresh)})))
