;; rig.graph — Pure-Data System Blueprints, References, Expansion & DAG Engine
;;
;; Zero side effects, zero host dependencies beyond `ec` — runs identically on
;; native servers, desktop/mobile UI, and WASM browsers.
;;
;; Combines:
;;   - Integrant 1.0: `defmodule` / `expand` macro-like config convergence,
;;     composite keys `[:db/conn :primary]`, `derive`/`isa?` + `refset`.
;;   - Donut System: encapsulated `group` bundles with `local-ref`.
;;   - Aero / Mount: `env`, `profile`, sub-path `ref`, `override`, `only`, `except`.
;;   - ZLayer: topological `topo-levels` for parallel fiber startup + O(Delta) diffing.

(ns ^:native rig.graph
  "Pure DAG resolution, config expansion, reference algebra, validation, and diffing."
  (:require [clojure.string :as str]))

;; ── Tagged Data Constructors ─────────────────────────────────────────────────

(defn ref
  "Reference another component `k`, optionally extracting a nested `path`
   (e.g. `(ref :app/env :http :port)`)."
  [k & path]
  {:rig/tag :ref :key k :path (vec path)})

(defn local-ref
  "Reference sibling component `k` inside the enclosing `group`, optionally
   extracting a nested `path`."
  [k & path]
  {:rig/tag :local-ref :key k :path (vec path)})

(defn refset
  "Collect a vector of all component instances whose keys derive from `k`
   (via `derive`/`isa?` or composite keys)."
  [k]
  {:rig/tag :refset :key k})

(defn cap
  "Capability-attenuated reference to component `k` under `cap-spec`
   (invokes the target's `:view` hook or Biscuit attenuation on injection)."
  [k cap-spec & path]
  {:rig/tag :cap :key k :cap cap-spec :path (vec path)})

(defn group
  "Encapsulate a reusable sub-graph whose internal components wire via `local-ref`."
  [members]
  {:rig/tag :group :members (or members {})})

(defn env
  "Read environment variable `var-name` during config expansion, with optional
   `default` and coercion (`:string`, `:int`, `:bool`, `:keyword`)."
  ([var-name] (env var-name nil :string))
  ([var-name default] (env var-name default :string))
  ([var-name default coerce]
   {:rig/tag :env :var (str var-name) :default default :coerce (or coerce :string)}))

(defn profile
  "Select a value from `profiles-map` based on the active `:profile` option
   (falls back to `:default`)."
  [profiles-map]
  {:rig/tag :profile :profiles (or profiles-map {})})

(defn disabled
  "Sentinel marking a component disabled (omitted during expansion or override)."
  []
  {:rig/tag :disabled})

(defn replace-val
  "Wrap `value` so `override` replaces rather than deep-merging."
  [value]
  {:rig/tag :replace :value value})

(defn ref? [x] (and (map? x) (= :ref (:rig/tag x))))
(defn local-ref? [x] (and (map? x) (= :local-ref (:rig/tag x))))
(defn refset? [x] (and (map? x) (= :refset (:rig/tag x))))
(defn cap? [x] (and (map? x) (= :cap (:rig/tag x))))
(defn group? [x] (and (map? x) (= :group (:rig/tag x))))
(defn disabled? [x] (and (map? x) (= :disabled (:rig/tag x))))

;; ── Module Expansion Registry (Integrant 1.0 `expand`) ───────────────────────

(defonce ^:private *modules* (atom {}))

(defn defmodule
  "Register a config-expansion module for key `k`.
   `expand-fn` receives `(cfg opts)` and returns a component config map to be
   deep-merged with the user's explicit config (user keys win)."
  [k expand-fn]
  (swap! *modules* assoc k expand-fn)
  k)

(defn undefmodule!
  "Remove module `k` from the global module registry."
  [k]
  (swap! *modules* dissoc k)
  :ok)

;; ── Recursive Data Walk & Deep Merge ─────────────────────────────────────────

(defn- tagged? [x]
  (and (map? x) (contains? x :rig/tag)))

(defn walk-data
  "Post-walk arbitrary EDN data, applying `f` to every node (including tagged
   rig maps, plain maps, vectors, and sets)."
  [f x]
  (cond
    (tagged? x)
    (let [x2 (if (= :group (:rig/tag x))
               (assoc x :members (walk-data f (:members x)))
               x)]
      (f x2))

    (map? x)
    (f (reduce (fn [acc k]
                 (assoc acc k (walk-data f (get x k))))
               {}
               (keys x)))

    (vector? x)
    (f (mapv #(walk-data f %) x))

    (set? x)
    (f (set (map #(walk-data f %) x)))

    :else
    (f x)))

(defn deep-merge
  "Deep-merge maps left-to-right; `(replace-val v)` and `(disabled)` replace
   without merging."
  [& ms]
  (reduce (fn [acc m]
            (cond
              (nil? m) acc
              (and (map? m) (= :replace (:rig/tag m))) (:value m)
              (disabled? m) m
              (and (map? acc) (map? m) (not (tagged? acc)) (not (tagged? m)))
              (reduce (fn [a k]
                        (let [v (get m k)]
                          (cond
                            (and (map? v) (= :replace (:rig/tag v))) (assoc a k (:value v))
                            (disabled? v) (assoc a k v)
                            (contains? a k) (assoc a k (deep-merge (get a k) v))
                            :else (assoc a k v))))
                      acc
                      (keys m))
              :else m))
          {}
          ms))

;; ── Environment & Profile Resolution ─────────────────────────────────────────

(defn- coerce-env [raw coerce default]
  (if (or (nil? raw) (= raw ""))
    default
    (let [s (str/trim (str raw))]
      (case coerce
        :int (let [p (try (Integer/parse s 10) (catch _ nil))]
               (cond
                 (int? p) p
                 (and (tuple? p) (int? (elem p 0))) (elem p 0)
                 :else default))
        :bool (contains? #{"1" "true" "yes" "on"} (str/lower-case s))
        :keyword (keyword (if (str/starts-with? s ":") (subs s 1) s))
        s))))

(defn- resolve-env-and-profiles [x opts]
  (let [prof (or (:profile opts) :dev)
        env-map (:env opts)]
    (walk-data
     (fn [node]
       (cond
         (and (map? node) (= :env (:rig/tag node)))
         (let [vname (:var node)
               raw (if (and (map? env-map) (contains? env-map vname))
                     (get env-map vname)
                     (try (ec.sys/env vname) (catch _ nil)))]
           (coerce-env raw (:coerce node) (:default node)))

         (and (map? node) (= :profile (:rig/tag node)))
         (let [pm (:profiles node)]
           (cond
             (contains? pm prof) (get pm prof)
             (contains? pm :default) (get pm :default)
             :else nil))

         :else node))
     x)))

;; ── Group Flattening & `local-ref` Rewriting ─────────────────────────────────

(defn- prefix-key [prefix k]
  (cond
    (empty? prefix) k
    (vector? k) (into (vec prefix) k)
    :else (conj (vec prefix) k)))

(defn- rewrite-local-refs [prefix val]
  (walk-data
   (fn [node]
     (if (local-ref? node)
       {:rig/tag :ref
        :key (prefix-key prefix (:key node))
        :path (:path node)}
       node))
   val))

(defn- flatten-groups
  "Flatten any `(group {...})` entries into composite keys while rewriting
   `local-ref` targets to their scoped composite keys."
  [config]
  (letfn [(step [prefix m]
            (reduce (fn [acc k]
                      (let [v (get m k)]
                        (cond
                          (= k :rig/plugins) (assoc acc k v)
                          (disabled? v) acc
                          (group? v)
                          (let [sub-prefix (if (vector? k) (into (vec prefix) k) (conj (vec prefix) k))]
                            (merge acc (step sub-prefix (:members v))))
                          :else
                          (let [fk (prefix-key prefix k)]
                            (assoc acc fk (rewrite-local-refs prefix v))))))
                    {}
                    (keys m)))]
    (step [] config)))

;; ── Polymorphic Key Matching (`derive`/`isa?` + Composite Keys) ──────────────

(defn- hierarchy-ancestors [h k]
  (loop [queue [k] seen #{}]
    (if (empty? queue)
      seen
      (let [cur (first queue)
            rest-q (subvec queue 1)
            ps (get h cur #{})]
        (if (contains? seen cur)
          (recur rest-q seen)
          (recur (into rest-q ps) (conj seen cur)))))))

(defn key-isa?
  "True if component key `k` equals `parent`, derives from `parent` via `derive`/`isa?`
   (or optional pure `:hierarchy`), or is a composite vector key containing a
   segment deriving from `parent`."
  ([k parent] (key-isa? k parent nil))
  ([k parent hierarchy]
   (cond
     (= k parent) true
     (and (keyword? k) (keyword? parent))
     (or (try (boolean (isa? k parent)) (catch _ false))
         (and (map? hierarchy)
              (contains? (hierarchy-ancestors hierarchy k) parent)))
     (vector? k)
     (boolean (some #(key-isa? % parent hierarchy) k))
     :else false)))

(defn component-keys
  "Return the vector of component keys in expanded `config` (excluding `:rig/plugins`)."
  [config]
  (vec (remove #(= % :rig/plugins) (keys (or config {})))))

(defn matching-keys
  "Return all component keys in `config` matching `target` via `key-isa?`."
  ([config target] (matching-keys config target nil))
  ([config target hierarchy]
   (vec (filter #(key-isa? % target hierarchy) (component-keys config)))))

;; ── Module Convergence (`expand`) ────────────────────────────────────────────

(defn- lookup-module [modules k]
  (or (get modules k)
      (when (vector? k)
        (some #(get modules %) k))))

(defn expand
  "Expand `config` into a normalized flat component map:
     1. Resolves `(env ...)` and `(profile ...)` expressions.
     2. Expands registered modules (`defmodule` or `:modules` in `opts`), converging
        generated subgraphs with explicit user keys taking precedence.
     3. Flattens `(group ...)` bundles and rewrites `(local-ref ...)`.
     4. Strips `(disabled)` components."
  ([config] (expand config {}))
  ([config opts]
   (let [modules (merge @*modules* (or (:modules opts) {}))
         resolved (resolve-env-and-profiles (or config {}) opts)
         expanded
         (loop [cur resolved depth 0]
           (if (>= depth 16)
             cur
             (let [mod-keys (filter #(and (not= % :rig/plugins)
                                          (not (disabled? (get cur %)))
                                          (some? (lookup-module modules %)))
                                    (keys cur))]
               (if (empty? mod-keys)
                 cur
                 (let [base (apply dissoc cur mod-keys)
                       generated (reduce (fn [acc mk]
                                           (let [mfn (lookup-module modules mk)
                                                 out (mfn (get cur mk) opts)]
                                             (deep-merge acc (resolve-env-and-profiles (or out {}) opts))))
                                         {}
                                         mod-keys)]
                   ;; Explicit user keys win over module-generated defaults
                   (recur (deep-merge generated base) (inc depth)))))))]
     (let [flat (flatten-groups expanded)]
       (reduce (fn [acc k]
                 (let [v (get flat k)]
                   (if (disabled? v) acc (assoc acc k v))))
               {}
               (keys flat))))))

;; ── Dependency Extraction & Topological Ordering ─────────────────────────────

(defn collect-refs
  "Collect all raw reference descriptors (`ref`, `cap`, `refset`) inside `val`."
  [val]
  (let [found (atom [])]
    (walk-data (fn [node]
                 (when (or (ref? node) (cap? node) (refset? node))
                   (swap! found conj node))
                 node)
               val)
    @found))

(defn deps-of
  "Return the set of component keys that component `k` depends on in expanded `config`."
  ([config k] (deps-of config k {}))
  ([config k opts]
   (let [h (:hierarchy opts)
         refs (collect-refs (get config k))]
     (reduce (fn [acc r]
               (cond
                 (or (ref? r) (cap? r))
                 (let [tk (:key r)]
                   (if (contains? config tk)
                     (conj acc tk)
                     (into acc (matching-keys config tk h))))

                 (refset? r)
                 (into acc (remove #(= % k) (matching-keys config (:key r) h)))

                 :else acc))
             #{}
             refs))))

(defn missing-refs
  "Return vector of `{:from k :ref r :target tk}` for any `ref` or `cap` whose
   target does not exist in expanded `config`."
  ([config] (missing-refs config {}))
  ([config opts]
   (let [h (:hierarchy opts)]
     (vec
      (mapcat (fn [k]
                (keep (fn [r]
                        (when (or (ref? r) (cap? r))
                          (let [tk (:key r)]
                            (when (and (not (contains? config tk))
                                       (empty? (matching-keys config tk h)))
                              {:from k :ref r :target tk}))))
                      (collect-refs (get config k))))
              (component-keys config))))))

(defn- sort-key [k]
  (pr-str k))

(defn topo-levels
  "Compute parallel topological levels `[[k1 k2] [k3] ...]` for expanded `config`.
   Components in the same level have zero mutual dependencies and can boot concurrently.
   Returns `{:ok true :levels [...] :order [...]}` or `{:ok false :error :cycle :nodes [...]}`."
  ([config] (topo-levels config {}))
  ([config opts]
   (let [ks (vec (sort-by sort-key (component-keys config)))
         deps-map (reduce (fn [acc k]
                            (assoc acc k (set (filter #(contains? config %) (deps-of config k opts)))))
                          {}
                          ks)
         rdeps-map (reduce (fn [acc k]
                             (reduce (fn [a d]
                                       (assoc a d (conj (or (get a d) #{}) k)))
                                     acc
                                     (get deps-map k)))
                           {}
                           ks)
         indeg0 (reduce (fn [acc k] (assoc acc k (count (get deps-map k)))) {} ks)]
     (loop [indeg indeg0
            remaining (set ks)
            levels []]
       (if (empty? remaining)
         {:ok true :levels levels :order (vec (apply concat levels))}
         (let [ready (vec (sort-by sort-key (filter #(= 0 (get indeg %)) remaining)))]
           (if (empty? ready)
             {:ok false
              :error :cycle
              :nodes (vec (sort-by sort-key remaining))}
             (let [next-rem (reduce disj remaining ready)
                   next-indeg (reduce (fn [acc k]
                                        (reduce (fn [a dep-of-k]
                                                  (if (contains? next-rem dep-of-k)
                                                    (assoc a dep-of-k (dec (get a dep-of-k)))
                                                    a))
                                                acc
                                                (get rdeps-map k #{})))
                                      indeg
                                      ready)]
               (recur next-indeg next-rem (conj levels ready))))))))))

(defn topo-order
  "Return the flat topological startup vector for expanded `config`, throwing on cycle."
  ([config] (topo-order config {}))
  ([config opts]
   (let [res (topo-levels config opts)]
     (if (:ok res)
       (:order res)
       (throw (ex-info (str "rig dependency cycle detected: " (pr-str (:nodes res)))
                       res))))))

(defn downstream-of
  "Return all components in `config` that transitively depend on `root-key`,
   ordered topologically (excluding `root-key` itself)."
  ([config root-key] (downstream-of config root-key {}))
  ([config root-key opts]
   (let [ks (component-keys config)
         rdeps (reduce (fn [acc k]
                         (reduce (fn [a d]
                                   (assoc a d (conj (or (get a d) #{}) k)))
                                 acc
                                 (deps-of config k opts)))
                       {}
                       ks)
         affected (loop [q [root-key] seen #{}]
                    (if (empty? q)
                      (disj seen root-key)
                      (let [cur (first q)
                            rq (subvec q 1)]
                        (if (contains? seen cur)
                          (recur rq seen)
                          (recur (into rq (get rdeps cur #{})) (conj seen cur))))))
         t (topo-levels config opts)]
     (if (:ok t)
       (vec (filter #(contains? affected %) (:order t)))
       (vec (sort-by sort-key affected))))))

;; ── Config Slicing (`override`, `only`, `except`) ────────────────────────────

(defn override
  "Deep-merge `overrides` onto `config`. Keys mapped to `(disabled)` are excluded
   during expansion; `(replace-val v)` replaces instead of merging."
  [config overrides]
  (deep-merge (or config {}) (or overrides {})))

(defn only
  "Slice `config` down to `target-keys` plus their transitive dependencies."
  ([config target-keys] (only config target-keys {}))
  ([config target-keys opts]
   (let [exp (expand config opts)
         keep-set (loop [q (vec target-keys) seen #{}]
                    (if (empty? q)
                      seen
                      (let [cur (first q)
                            rq (subvec q 1)]
                        (if (or (contains? seen cur) (not (contains? exp cur)))
                          (recur rq seen)
                          (recur (into rq (deps-of exp cur opts)) (conj seen cur))))))]
     (reduce (fn [acc k]
               (if (or (= k :rig/plugins) (contains? keep-set k))
                 (assoc acc k (get exp k))
                 acc))
             {}
             (keys exp)))))

(defn except
  "Remove `drop-keys` and any component that transitively depends on them."
  ([config drop-keys] (except config drop-keys {}))
  ([config drop-keys opts]
   (let [exp (expand config opts)
         drop-set (reduce (fn [acc dk]
                            (into (conj acc dk) (downstream-of exp dk opts)))
                          #{}
                          drop-keys)]
     (reduce (fn [acc k]
               (if (contains? drop-set k)
                 acc
                 (assoc acc k (get exp k))))
             {}
             (keys exp)))))

;; ── Lightweight Schema Validation & Pre-Flight `check` ───────────────────────

(defn- type-ok? [spec v]
  (cond
    (or (ref? v) (cap? v) (refset? v)) true ;; validated at runtime post-injection
    (= spec :any) true
    (= spec :string) (string? v)
    (= spec :int) (int? v)
    (= spec :number) (number? v)
    (= spec :bool) (boolean? v)
    (= spec :keyword) (keyword? v)
    (= spec :map) (map? v)
    (= spec :vector) (vector? v)
    (= spec :coll) (or (vector? v) (list? v) (set? v) (map? v))
    (= spec :fn) (fn? v)
    (fn? spec) (boolean (try (spec v) (catch _ false)))
    :else true))

(defn validate-schema
  "Validate `value` against a lightweight `schema` map `{:field :type}`
   (use `{[:optional :field] :type}` for optional keys). Returns vector of error maps."
  [schema value]
  (cond
    (nil? schema) []
    (fn? schema) (if (try (schema value) (catch _ false))
                   []
                   [{:reason :schema-predicate-failed :value value}])
    (and (map? schema) (not (map? value)))
    [{:reason :expected-map :got value}]
    (map? schema)
    (vec
     (keep (fn [sk]
             (let [opt? (and (vector? sk) (= :optional (first sk)))
                   fk (if opt? (second sk) sk)
                   tspec (get schema sk)
                   present? (contains? value fk)
                   fv (get value fk)]
               (cond
                 (and (not opt?) (not present?))
                 {:reason :missing-key :field fk :expected tspec}
                 (and present? (not (type-ok? tspec fv)))
                 {:reason :type-mismatch :field fk :expected tspec :got fv}
                 :else nil)))
           (keys schema)))
    :else []))

(defn port-collisions
  "Detect static TCP port collisions across components declaring `:rig/listen-ports`
   or `[:rig/proc :listen-ports]` (non-zero ports only). Returns error maps."
  [expanded]
  (let [by-port (reduce (fn [acc k]
                          (let [cfg (get expanded k)
                                ps (when (map? cfg)
                                     (concat (or (:rig/listen-ports cfg) [])
                                             (or (when (map? (:rig/proc cfg))
                                                   (:listen-ports (:rig/proc cfg)))
                                                 [])))]
                            (reduce (fn [a p]
                                      (if (and (int? p) (> p 0))
                                        (assoc a p (conj (or (get a p) []) k))
                                        a))
                                    acc
                                    ps)))
                        {}
                        (component-keys expanded))]
    (vec (keep (fn [[p ks]]
                 (when (> (count ks) 1)
                   {:error :port-collision :port p :keys (vec (sort-by sort-key ks))}))
               (sort-by first (seq by-port))))))

(defn check
  "Statically validate `config` without starting any component:
   expands config, checks for missing refs, dependency cycles, port collisions,
   and component schemas.
   Returns `{:ok bool :errors [...] :order [...] :levels [...] :expanded {...}}`."
  ([config] (check config {}))
  ([config opts]
   (let [exp (expand config opts)
         miss (mapv (fn [m] (assoc m :error :missing-ref)) (missing-refs exp opts))
         topo (topo-levels exp opts)
         cyc (if (:ok topo) [] [{:error :cycle :nodes (:nodes topo)}])
         pcols (port-collisions exp)
         schemas (or (:schemas opts) {})
         schema-errs
         (vec
          (mapcat (fn [k]
                    (let [cfg (get exp k)
                          sch (or (when (map? cfg) (:rig/schema cfg))
                                  (get schemas k)
                                  (when (map? cfg) (get schemas (:rig/type cfg)))
                                  (when (vector? k) (some #(get schemas %) k)))
                          target-cfg (if (and (map? cfg) (contains? cfg :rig/config))
                                       (:rig/config cfg)
                                       cfg)]
                      (mapv #(assoc % :error :schema-violation :key k)
                            (validate-schema sch target-cfg))))
                  (component-keys exp)))
         errors (vec (concat miss cyc pcols schema-errs))]
     {:ok (empty? errors)
      :errors errors
      :order (if (:ok topo) (:order topo) [])
      :levels (if (:ok topo) (:levels topo) [])
      :expanded exp})))

;; ── Content Hashing & O(Delta) Diffing ───────────────────────────────────────

(defn- canonical-repr [v]
  (cond
    (map? v)
    (let [ks (sort-by sort-key
                      (remove (fn [k]
                                (let [val (get v k)]
                                  (or (fn? val)
                                      (and (contains? #{:rig/rpc :rig/signals} k) (map? val)))))
                              (keys v)))]
      (str "{" (str/join " " (map (fn [k] (str (canonical-repr k) " " (canonical-repr (get v k)))) ks)) "}"))
    (vector? v)
    (str "[" (str/join " " (map canonical-repr v)) "]")
    (set? v)
    (str "#{" (str/join " " (sort (map canonical-repr v))) "}")
    (fn? v)
    "#fn"
    :else
    (pr-str v)))

(defn config-hash
  "Compute a deterministic SHA-256 hex hash of component config `v`."
  [v]
  (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (canonical-repr v))))

(defn diff-configs
  "Compute the minimal O(Delta) transition between `old-exp` and `new-exp`
   expanded configs:
     :start      — newly added keys (topological order)
     :stop       — removed keys (reverse topological order)
     :changed    — keys whose own config hash changed
     :affected   — changed keys + their downstream dependents in `new-exp`
     :unchanged  — keys whose config AND upstream dependencies are completely unchanged"
  ([old-exp new-exp] (diff-configs old-exp new-exp {}))
  ([old-exp new-exp opts]
   (let [old-ks (set (component-keys old-exp))
         new-ks (set (component-keys new-exp))
         added (set (remove old-ks new-ks))
         removed (set (remove new-ks old-ks))
         kept (set (filter new-ks old-ks))
         directly-changed (set (filter (fn [k]
                                         (not= (config-hash (get old-exp k))
                                               (config-hash (get new-exp k))))
                                       kept))
         downstream (reduce (fn [acc k]
                              (into acc (downstream-of new-exp k opts)))
                            #{}
                            (into directly-changed added))
         affected-set (set (filter kept (into directly-changed downstream)))
         unchanged-set (set (remove affected-set kept))
         old-order (let [t (topo-levels old-exp opts)] (if (:ok t) (:order t) (vec old-ks)))
         new-order (let [t (topo-levels new-exp opts)] (if (:ok t) (:order t) (vec new-ks)))]
     {:start (vec (filter added new-order))
      :stop (vec (reverse (filter removed old-order)))
      :changed (vec (filter directly-changed new-order))
      :affected (vec (filter affected-set new-order))
      :unchanged (vec (filter unchanged-set new-order))})))
