(ns datom.change.dbsp.certified
  "Frontier 3A: Proof-Carrying Reactive Computation.

   Wraps any Epistemic DBSP answer in a self-contained, tamper-evident reactive
   certificate binding:
     - The derived `:answer` and `:epistemic` state (`:present` / `:absent-complete` / `:unknown`)
     - Exact `:basis-t`, `:evaluated-at`, and `:query-digest`
     - Causal `:supports` (every supporting base datom `[e a v]` + `:support-eids`)
     - Exact `:valid-until` = minimum `:db/expires-at` across all supporting entities
       AND all participating source coverages
     - Optional `:lease-fence` (`{:resource :owner :epoch}`)
     - Canonical SHA-256 `:cert-digest`

   `verify-certificate` independently checks digest integrity, freshness
   (`now < valid-until`), live assertion of every supporting datom in `db`,
   epistemic soundness, and optional lease fencing — failing closed on any
   tampering, expiry, counterexample retraction, or handoff."
  (:require [compiler.datalog.parse :as parse]
            [datom :as d]
            [datom.change.dbsp.compiler :as dbsp]
            [datom.change.dbsp.epistemic :as epistemic]
            [datom.index :as idx]
            [datom.lease :as lease]))

(defn- sha256-edn [v]
  (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (pr-str v)) :lower))

(defn- canonical-cert-vec [c]
  [(:format c)
   (:answer c)
   (:epistemic c)
   (:reasons c)
   (:basis-t c)
   (:evaluated-at c)
   (:query-digest c)
   (:support-datoms c)
   (:support-eids c)
   (:absent-guards c)
   (:valid-until c)
   (when-let [lf (:lease-fence c)]
     [(:resource lf) (:owner lf) (:epoch lf) (:acquired-at lf) (:expires-at lf)])])

(defn- min-valid-until [eview support-eids row]
  (let [base (:base eview)
        ent-exps (keep #(get (:expiries base) %) support-eids)
        cov-exps (keep (fn [[_ cov]] (:expires-at cov)) (:coverages eview))
        eid-set (set support-eids)
        ecov-exps (keep (fn [[[e _] cov]] (when (contains? eid-set e) (:expires-at cov)))
                        (:entity-coverages eview))
        spos (:scope-pos eview)
        sval (when (and (int? spos) (< spos (count row))) (nth row spos))
        scov-exps (keep (fn [[[sv _] cov]] (when (and (some? sval) (= sv sval)) (:expires-at cov)))
                        (:scope-coverages eview))
        all-exps (filter int? (concat ent-exps cov-exps ecov-exps scov-exps))]
    (when (seq all-exps)
      (apply min all-exps))))

(defn- datom-asserted? [db [e a v]]
  (boolean
    (some (fn [dt]
            (and (= (idx/-e dt) e)
                 (= (idx/-a dt) a)
                 (or (= v :datom.cert/any) (= (idx/-v dt) v))
                 (boolean (idx/-op dt))))
          (d/datoms db :eavt e a))))

(defn- instantiate-neg-guards [plan supports]
  (let [neg-specs (:neg plan)]
    (if (empty? neg-specs)
      []
      (vec (distinct
             (for [{:keys [binding]} supports
                   :when (map? binding)
                   sp neg-specs
                   :let [et (:e-term sp)
                         vt (:v-term sp)
                         ev (cond (parse/variable? et) (get binding et)
                                  (parse/blank? et) nil
                                  :else et)
                         vv (cond (parse/variable? vt) (get binding vt)
                                  (parse/blank? vt) :datom.cert/any
                                  :else vt)]
                   :when (some? ev)]
               [ev (:attr sp) vv]))))))

(defn certify
  "Mint a proof-carrying reactive certificate for `row` from Epistemic DBSP view
   `eview` at logical time `now`. Optional `opts`:
     :lease   optional `datom.lease` token to bind into `:lease-fence`"
  ([eview row now] (certify eview row now {}))
  ([eview row now opts]
   (let [qrow (epistemic/query-row eview row)
         ex (:explain qrow)
         supports (vec (or (:supports ex) []))
         support-datoms (vec (distinct (mapcat :datoms supports)))
         support-eids (vec (sort (distinct (map first support-datoms))))
         absent-guards (instantiate-neg-guards (:plan eview) supports)
         valid-until (min-valid-until eview support-eids row)
         lease-tok (:lease opts)
         lease-fence (when (lease/valid-token? lease-tok)
                       {:resource (:resource lease-tok)
                        :owner (:owner lease-tok)
                        :epoch (:epoch lease-tok)
                        :acquired-at (:acquired-at lease-tok)
                        :expires-at (:expires-at lease-tok)})
         eff-valid-until (let [ts (filter int? [valid-until (:expires-at lease-fence)])]
                           (when (seq ts) (apply min ts)))
         body {:format :datom.reactive.cert/v1
               :answer row
               :epistemic (:state qrow)
               :reasons (vec (or (:reasons qrow) []))
               :basis-t (:basis eview)
               :evaluated-at now
               :query-digest (sha256-edn (:query eview))
               :supports supports
               :support-datoms support-datoms
               :support-eids support-eids
               :absent-guards absent-guards
               :valid-until eff-valid-until
               :lease-fence lease-fence}]
     (assoc body :cert-digest (sha256-edn (canonical-cert-vec body))))))

(defn certify-all
  "Mint reactive certificates for every `:present` row currently in `eview`."
  ([eview now] (certify-all eview now {}))
  ([eview now opts]
   (mapv #(certify eview % now opts) (sort-by pr-str (:present-rows eview)))))

(defn verify-certificate
  "Independently verify a reactive certificate `cert` against immutable `db` at
   logical time `now`. Returns:
     {:valid? true :cert-digest ...}
   or
     {:valid? false :reasons [...] :missing-datoms [...] :violated-negations [...]}"
  ([cert db now] (verify-certificate cert db now {}))
  ([cert db now opts]
   (let [expected-dig (sha256-edn (canonical-cert-vec cert))
         digest-ok? (= expected-dig (:cert-digest cert))
         epistemic-ok? (if (:allow-absent? opts)
                         (contains? #{:present :absent-complete} (:epistemic cert))
                         (= :present (:epistemic cert)))
         fresh-ok? (or (nil? (:valid-until cert)) (< now (:valid-until cert)))
         missing-datoms (if (= :present (:epistemic cert))
                          (filterv #(not (datom-asserted? db %)) (:support-datoms cert))
                          [])
         violated-negs (if (= :present (:epistemic cert))
                         (filterv #(datom-asserted? db %) (or (:absent-guards cert) []))
                         [])
         supports-ok? (empty? missing-datoms)
         negs-ok? (empty? violated-negs)
         lease-ok? (if-let [lf (:lease-fence cert)]
                     (lease/active? db lf now)
                     true)
         reasons (cond-> []
                   (not digest-ok?) (conj :tampered-digest)
                   (not epistemic-ok?) (conj (if (= :unknown (:epistemic cert))
                                               :epistemic-unknown
                                               :not-present))
                   (not fresh-ok?) (conj :certificate-expired)
                   (not supports-ok?) (conj :support-retracted)
                   (not negs-ok?) (conj :negation-violated)
                   (not lease-ok?) (conj :lease-fenced))]
     (if (empty? reasons)
       {:valid? true
        :cert-digest (:cert-digest cert)
        :basis-t (d/basis-t db)
        :verified-at now}
       {:valid? false
        :reasons reasons
        :missing-datoms missing-datoms
        :violated-negations violated-negs
        :verified-at now}))))
