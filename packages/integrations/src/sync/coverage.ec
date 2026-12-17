(ns integrations.sync.coverage
  "Three-valued observation coverage and fail-closed action authorization.

   Distinguishes three epistemic states across connected external relations:
     :present          — fact observed within fresh, complete, authorized scope
     :absent-complete  — fact provably absent across a complete, fresh, authorized
                         observation (safe to trigger absence-based rules)
     :unknown          — source stale/expired, paginated incompletely, errored,
                         unobserved, or grant revoked (MUST NEVER masquerade as
                         empty/absent!)

   Implements exact three-valued Kleene combinators (`negate`, `join-all`,
   `union-all`) and fail-closed action gating (`authorize-action`).")

(defn observe
  "Classify a single provider/Datom observation at evaluation time `now` into a
   three-valued coverage value `{:state :present|:absent-complete|:unknown :reason ...}`.

   `obs` keys:
     :observed-at  epoch ms when observed (nil => :unobserved)
     :expires-at   exclusive freshness ceiling ms (nil => no expiry)
     :complete?    true iff full page/interval coverage was established
     :grant-valid? true iff current authorization/grant is still active (default true)
     :error        optional upstream error value
     :matches?     boolean indicating whether the queried fact/row was found"
  [obs now]
  (cond
    (nil? obs)
    {:state :unknown :reason :unobserved}

    (false? (:grant-valid? obs))
    {:state :unknown :reason :revoked}

    (some? (:error obs))
    {:state :unknown :reason :provider-error :error (:error obs)}

    (nil? (:observed-at obs))
    {:state :unknown :reason :unobserved}

    (< now (:observed-at obs))
    {:state :unknown :reason :future-observation}

    (and (int? (:expires-at obs)) (<= (:expires-at obs) now))
    {:state :unknown :reason :stale-expired :expired-at (:expires-at obs)}

    (not (:complete? obs))
    (if (:matches? obs)
      ;; Positive match in a partial scan establishes presence; absence cannot be inferred
      {:state :present :partial? true :value (:value obs)}
      {:state :unknown :reason :incomplete-coverage})

    (:matches? obs)
    {:state :present :partial? false :value (:value obs)}

    :else
    {:state :absent-complete}))

(defn negate
  "Three-valued Kleene negation for absence queries such as 'has NO upcoming
   appointment':
     not(:present)         => :absent-complete
     not(:absent-complete) => :present
     not(:unknown)         => :unknown (preserves exact uncertainty reason!)"
  [cov]
  (case (:state cov)
    :present         {:state :absent-complete}
    :absent-complete {:state :present}
    :unknown         cov
    {:state :unknown :reason :invalid-coverage}))

(defn join-all
  "Three-valued conjunctive join across coverage values `covs`.
   - Any `:absent-complete` proves the join is empty (`:absent-complete`).
   - Otherwise, any `:unknown` yields `:unknown` carrying all unknown reasons.
   - Only when every input is `:present` does the join yield `:present`."
  [covs]
  (if (empty? covs)
    {:state :present}
    (if (some #(= :absent-complete (:state %)) covs)
      {:state :absent-complete}
      (let [unknowns (filterv #(= :unknown (:state %)) covs)]
        (if (seq unknowns)
          {:state :unknown
           :reasons (vec (distinct (keep :reason unknowns)))
           :causes unknowns}
          {:state :present
           :values (mapv :value covs)})))))

(defn union-all
  "Three-valued disjunctive union across coverage values `covs`.
   - Any `:present` establishes presence.
   - Otherwise, any `:unknown` keeps the union `:unknown`.
   - Only when every input is `:absent-complete` is the union `:absent-complete`."
  [covs]
  (if (empty? covs)
    {:state :absent-complete}
    (let [presents (filterv #(= :present (:state %)) covs)]
      (if (seq presents)
        {:state :present :values (mapv :value presents)}
        (let [unknowns (filterv #(= :unknown (:state %)) covs)]
          (if (seq unknowns)
            {:state :unknown
             :reasons (vec (distinct (keep :reason unknowns)))
             :causes unknowns}
            {:state :absent-complete}))))))

(defn authorize-action
  "Fail-closed external action gate over combined three-valued precondition
   coverage `precondition-cov` and live grant check `grant-valid?`.

   Returns:
     {:decision :allow}         — grant active AND precondition proven `:present`
     {:decision :skip-absent}   — precondition proven `:absent-complete` (no-op)
     {:decision :defer-unknown} — uncertainty preserved; DO NOT fire side effect
     {:decision :deny-revoked}  — authorization revoked; MUST NOT act"
  [precondition-cov grant-valid?]
  (cond
    (not grant-valid?)
    {:decision :deny-revoked :reason :grant-revoked}

    (= :present (:state precondition-cov))
    {:decision :allow :coverage precondition-cov}

    (= :absent-complete (:state precondition-cov))
    {:decision :skip-absent :coverage precondition-cov}

    :else
    {:decision :defer-unknown
     :reasons (or (:reasons precondition-cov)
                  (when (:reason precondition-cov) [(:reason precondition-cov)])
                  [:unknown])
     :coverage precondition-cov}))
