(ns logic.kernel
  (:require [logic.lean :as lean] [logic.lean.content :as content]
            [logic.kernel.conversion :as c]
            [logic.kernel.division :as division]
            [logic.kernel.bundle :as bundle]
            [logic.kernel.window :as window]
            [logic.kernel.level :as level]
            [logic.kernel.typing :as typing]
            [logic.kernel.quotient :as quot]
            [logic.kernel.inductive :as inductive]
            [logic.kernel.jit-reduce :as jit-reduce]
            [logic.kernel.egraph :as egraph]))

(defn- leaf-validator [params us]
  (let [levels (if (empty? params) {} (zipmap params us))
        seen (atom {})]
    (fn [node]
      (case (nth node 0)
        :sort (let [u (nth node 1)]
                (if (= :zero u) node
                  (let [m @seen]
                    (or (get m node)
                        (let [v (c/specialize levels node)]
                          (reset! seen (assoc m node v))
                          v)))))
        :const (if (empty? (nth node 2)) node
                 (let [m @seen]
                   (or (get m node)
                       (let [v (c/specialize levels node)]
                         (reset! seen (assoc m node v))
                         v))))
        node))))

(defn- import-term
  ([g params us root] (import-term g params us root nil))
  ([g params us root term-memo]
   (let [mono? (empty? params)]
     (lean/term g root (leaf-validator params us) nil :ordinary (when mono? term-memo)))))

(defn- signature [g d]
  (let [path (fn [id]
               (c/ensure! (and (int? id) (pos? id)) :name-index {:id id})
               (lean/name-at g id))
        params (mapv path (get d "levelParams"))
        us (mapv (fn [p] [:param p]) params)]
    (c/ensure! (and (vector? (get d "levelParams"))
                    (not (get d "isUnsafe")) (= "safe" (get d "safety" "safe"))
                    (= (count params) (count (set params)))) :unsafe-or-duplicate-parameter {})
    {:name (path (get d "name")) :params params :us us}))

(defn- header
  ([g d] (header g d nil))
  ([g d term-memo]
   (let [{:keys [params us] :as decl} (signature g d)]
     (assoc decl :type (import-term g params us (get d "type") term-memo)))))

(defn- shared-term
  ([g decl root leaf nodes] (shared-term g decl root leaf nodes :ordinary nil))
  ([g decl root leaf nodes mode] (shared-term g decl root leaf nodes mode nil))
  ([g decl root leaf nodes mode term-memo]
   ;; Retry only materialization. Discard partial templates before
   ;; changing the cut points. No judgment or fuel allowance is reset.
   (let [prior @nodes
         sm (when (empty? (:params decl)) term-memo)]
     (try (lean/term g root leaf (c/node-builder nodes decl) mode sm)
          (catch Exception e
            (if (and (= mode :ordinary) (= :distinct (:phase (ex-data e))))
              (do (reset! nodes prior)
                  (lean/term g root leaf (c/node-builder nodes decl) :compact))
              (throw e)))))))

;; A theorem's statement can outlive its proof. Keep exactly the templates
;; used by the type, including when a later export reuses this judgment.
(defn- theorem-header
  ([g d] (theorem-header g d nil))
  ([g d term-memo]
   (try (header g d term-memo)
        (catch Exception e
          (let [data (ex-data e)]
            (if (or (= :expansion-budget (:reason data)) (= :depth-budget (:reason data)))
              (let [decl (signature g d)
                    nodes (atom {})
                    mode (if (= :distinct (:phase data)) :compact :ordinary)
                    t (shared-term g decl (get d "type") (leaf-validator (:params decl) (:us decl)) nodes mode term-memo)]
                (assoc decl :type t :type-nodes @nodes))
              (throw e)))))))

(defn- install-type [env decl]
  (if-let [nodes (:type-nodes decl)]
    (assoc env :nodes (merge (get env :nodes {}) nodes))
    env))

(defn- recursor [g r term-memo]
  (let [rec (header g r term-memo) eqs (get r "rules")
        rules (into {} (map (fn [rule] [(lean/name-at g (get rule "ctor"))
                                         (import-term g (:params rec) (:us rec) (get rule "rhs") term-memo)]) eqs))]
    (c/ensure! (= (count eqs) (count rules)) :duplicate-rule {})
    (assoc rec :rules rules)))

(defn- family [g ctors d r term-memo]
  (let [owned (filter #(= (get d "name") (get % "induct")) ctors)]
    (c/ensure! (= (get d "ctors") (mapv #(get % "name") owned)) :constructor-order {})
    (assoc (header g d term-memo) :constructors (mapv #(header g % term-memo) owned) :rec r)))

(defn- admit-family [env g group]
  (let [types (get group "types") recs (get group "recs") ctors (get group "ctors")
        n (get (first types) "numParams")
        tm (:term-memo env)]
    (c/ensure! (and (seq types) (<= (count types) (count recs))
                    (every? #(= n (get % "numParams")) types)
                    (= (count ctors) (count (mapcat #(get % "ctors") types))))
               :unsupported-family {})
    ;; Auxiliary recursors can precede the primary families in the file.
    ;; Resolve them by motive position before reconstructing every rule.
    (let [decoded (mapv #(recursor g % tm) recs)
          ordered (if (= (count types) (count recs)) decoded
                    (inductive/order-recursors n decoded))]
      (inductive/admit env (mapv #(family g ctors %1 %2 tm) types (take (count types) ordered)) n
                       (drop (count types) ordered)))))

;; Namespace nodes by declaration. A single wire expression may be
;; shared by declarations with different universe parameter orderings.
(defn- import-body
  ([g decl kind root nodes] (import-body g decl kind root nodes nil))
  ([g decl kind root nodes term-memo]
   (let [mono? (empty? (:params decl))
         leaf (leaf-validator (:params decl) (:us decl))]
     ;; Conversion can duplicate a proof argument even when the input
     ;; itself fits the tree limit. Share theorem applications up front.
     ;; Preserve ordinary definition syntax for equation recognition.
     (if (= kind :thm)
       (shared-term g decl root leaf nodes :ordinary term-memo)
       (try (lean/term g root leaf nil :ordinary (when mono? term-memo))
            (catch Exception e
              (let [data (ex-data e)]
                (if (or (= :expansion-budget (:reason data)) (= :depth-budget (:reason data)))
                  (shared-term g decl root leaf nodes (if (= :distinct (:phase data)) :compact :ordinary) term-memo)
                  (throw e)))))))))

(defn- judgment [env nodes]
  (let [inferred (atom {})]
    (assoc env
           :nodes nodes
           :instances (or (:instances env) (atom {}))
           ;; Pack the 7 per-judgment caches into one vector and keep env <= 14 keys
           ;; so env stays a monomorphic O(1) ShapeMap throughout checking.
           :caches [inferred (atom {}) (atom {}) (atom {}) (atom {}) (atom {}) (atom 0)]
           :ctx []
           :scope [[] inferred false 0 0]
           :infer nil)))

(def ^:private arithmetic-names
  #{["Nat" "ble"] ["Nat" "beq"] ["Nat" "sub"] ["Nat" "add"] ["Nat" "mul"] ["Nat" "pow"]})

(defn- admit [env g policy kind d]
  (let [tm (:term-memo env)
        decl (if (= kind :thm) (theorem-header g d tm) (header g d tm))
        env (install-type env decl)
        name (:name decl) t (:type decl)
        ;; An ordinary statement can still expand when a dependent domain
        ;; is opened. Keep its handles local and share the declaration fuel
        ;; and comparison counters with the independent body judgment.
        u (typing/universe (judgment env (:nodes env)) [] t)
        _ (when (= kind :thm) (c/ensure! (level/equivalent? u :zero) :theorem-not-prop {}))
        nodes (atom (get env :nodes {}))
        body (when (case kind :thm true :def true :opaque true false)
               (import-body g decl kind (get d "value") nodes tm))]
    (cond
      (= kind :quot) (c/ensure! (= t (quot/signature name (:us decl))) :quotient {:name name})
      body (let [local (judgment env @nodes)
                 inferred (typing/infer local [] body)]
        (when-not (c/equal? (c/in-scope (assoc local :infer typing/infer) []) t inferred)
          (c/ensure! false :conclusion {:expected t :got inferred})))
      :else (c/ensure! (and (= kind :axiom) (= [(:params decl) t] (get policy name))) :axiom {:name name}))
    ;; Only transparent definitions can be unfolded in later judgments.
    (let [base (if (= :def kind) (assoc env :nodes @nodes) env)
          out (assoc-in base [:defs name] (assoc decl :kind kind :body (when (= :def kind) body)))]
      (cond
        (contains? division/helpers name) (division/enable out name)
        (contains? arithmetic-names name) (c/enable-arithmetic out name)
        :else (if-let [table (when (= :def kind) (c/compile-cases env body))]
                (assoc-in out [:defs name :dispatch] table) out)))))

(def propext
  {["propext"] [[] (lean/lower {'prop [:sort :zero] 'iff [:const ["Iff"] []]
                               'eq [:const ["Eq"] [[:succ :zero]]]}
                              '(forall [a prop b prop h (iff a b)] (eq prop a b)))]})

(def classical (merge propext quot/axioms))

(defn policy-names
  "Return the ordered axiom names for a replay or receipt profile."
  [profile]
  (case profile
    "none" []
    "propext" [["propext"]]
    "quot" [["propext"] ["Quot" "sound"]]
    "classical" [["propext"] ["Quot" "sound"] ["Classical" "choice"]]
    (throw (ex-info "Expected none, propext, quot or classical" {:reason :axiom-policy}))))

(defn policy
  "Select exact axiom signatures. Unknown profiles fail closed."
  [profile]
  (select-keys classical (policy-names profile)))

(def ^:private kinds
  {"def" :def "thm" :thm "axiom" :axiom "opaque" :opaque "inductive" :family "quot" :quot})

;; Cached comparisons and syntactic hits can require no head steps.
;; Share a second counter across type, body and every family member.
(defn- bounded [env]
  (assoc env :comparisons (atom 0) :comparison-limit (max 65536 (* 128 @(:fuel env)))))

(defn- admit-row [fresh g policy kind d]
  (let [env (bounded fresh)]
    (if (= :family kind) (admit-family env g d)
      (admit env g policy kind d))))

(defn- run-replay [source policy limit]
  (let [generation (ec.env/binding-generation) current (atom nil) accepted (atom 0)
        peak (atom {:steps 0})
        step (fn [env g row]
               (let [[k d] (first row)
                     kind (get kinds k)]
                 (if-not kind env
                   (let [entry (if (= :family kind) (first (get d "types")) d)
                         fresh (assoc env :fuel (atom limit))]
                     (reset! current (lean/name-at g (get entry "name")))
                     (let [out (admit-row fresh g policy kind d)
                           steps (- limit @(:fuel fresh))]
                       (when (> steps (:steps @peak))
                         (reset! peak {:steps steps :declaration @current}))
                       (reset! accepted (count (:defs out)))
                       (reset! current nil)
                       out)))))]
    (try
      (c/ensure! (and (int? limit) (<= 1 limit 1000000)) :invalid-reduction-limit {})
      (let [[g env] (source step {:defs {} :arithmetic #{} :term-memo (atom {}) :instances (atom {})})]
        (c/ensure! (seq (:declarations g)) :empty-environment {})
        (c/ensure! (= (count (:defs env)) (count (:declarations g))) :inventory {})
        (c/ensure! (= generation (ec.env/binding-generation)) :bindings-changed {})
        {:status :checked :scope :declarations :peak-reduction @peak :reduction-limit limit :arithmetic (:arithmetic env)
         :checked (count (:defs env)) :compiler-proof-authority false
         :axioms (vec (keep (fn [[n d]] (when (= :axiom (:kind d)) n)) (:defs env)))})
      (catch Exception e
        (merge {:status :unverified :peak-reduction @peak :reduction-limit limit :declaration @current :checked @accepted
                :reason :invalid :message (str e)} (ex-data e))))))

(defn replay
  "Rebuild indices from records, then check every declaration in order.
   Axiom policy binds full names to exact parameter lists and types."
  ([graph] (replay graph {}))
  ([graph policy] (replay graph policy 30000))
  ([graph policy limit]
   (run-replay (fn [step initial]
                 (let [g (lean/decode (lean/encode graph))]
                   [g (reduce #(step %1 g %2) initial (:records g))])) policy limit)))

(defn replay-file
  "Check a Lean export incrementally. An optional third argument sets
   the per-declaration reduction limit (1 to 1,000,000, default 30,000)."
  ([path] (replay-file path {}))
  ([path policy] (replay-file path policy 30000))
  ([path policy limit] (run-replay #(lean/fold-file path %1 %2) policy limit)))

(defn- row-names [g kind d]
  (let [entries (if (= kind :family)
                  (mapcat #(get d %) ["types" "ctors" "recs"]) [d])]
    (mapv #(lean/name-at g (get % "name")) entries)))

(def ^:private sequential-names
  (into (into division/helpers arithmetic-names)
        [["Nat"] ["Nat" "zero"] ["Nat" "succ"] ["Nat" "pred"]
         ["Bool"] ["Bool" "false"] ["Bool" "true"]
         ["Char"] ["Char" "ofNat"] ["String"] ["String" "ofList"]
         ["List"] ["List" "nil"] ["List" "cons"]
         ["Quot"] ["Quot" "mk"] ["Quot" "lift"] ["Quot" "ind"]]))

(defn- isolated? [name]
  ;; Keep exact literal, arithmetic, division and quotient registration
  ;; names on the ordered path, even for unusual export names.
  (not (contains? sequential-names name)))

(defn- prepare-speculative
  ([state g tag d] (prepare-speculative state g tag d nil))
  ([state g tag d coord-memo]
   ;; Decode only the declaration signature (and definition body/dispatch)
   ;; into work-state so subsequent declarations can be checked concurrently.
   ;; Any malformed wire term or duplicate name returns nil and falls back to
   ;; the ordered sequential path.
   (try
     (let [env (:env state)
           kind (get kinds tag)
           decl (if (= :thm kind) (theorem-header g d coord-memo) (header g d coord-memo))
           name (:name decl)]
       (when-not (contains? (:defs env) name)
         (let [env1 (install-type env decl)]
           (if (= :thm kind)
             (assoc state :env (assoc-in env1 [:defs name] (assoc decl :kind :thm :body nil)))
             (let [nodes (atom (get env1 :nodes {}))
                   body (import-body g decl :def (get d "value") nodes coord-memo)
                   table (c/compile-cases env1 body)
                   entry (cond-> (assoc decl :kind :def :body body)
                           table (assoc :dispatch table))]
               (assoc state :env (assoc-in (assoc env1 :nodes @nodes) [:defs name] entry)))))))
     (catch Exception _ nil))))

(defn- added-nodes [before after]
  (when (and after (not (identical? before after)))
    (if (empty? before)
      after
      (into {} (remove (fn [[k _]] (contains? before k)) after)))))

(defn- worker-caches []
  {:term-memo (atom {}) :instances (atom {})})

(defn- bundle-worker [policy limit local state [g row name]]
  ;; Workers have no access to the bundle index. Return the local
  ;; judgment to the caller, including failures, for ordered publication.
  (let [[tag data] (first row)
        kind (get kinds tag)
        fuel (atom limit)
        old-nodes (get-in state [:env :nodes] {})
        wenv (assoc (:env state) :fuel fuel
                    :term-memo (:term-memo local)
                    :instances (:instances local))]
    [g row (try
             (let [env (admit-row wenv g policy kind data)]
               {:entry (get (:defs env) name)
                :nodes (when (= :def kind) (added-nodes old-nodes (:nodes env)))
                :steps (- limit @fuel)})
             (catch Exception e {:error (select-keys (or (ex-data e) {}) [:reason :name :phase :index])}))]))

;; Each export starts in the empty environment. The only reusable entries
;; are previously admitted theorems. Their bodies are opaque. An equal
;; statement with a different proof requires an independent judgment.
(defn- bundle-row [session policy limit report! state g row job]
  (let [[tag d] (first row) kind (get kinds tag)
        prior (:prior state)
        {:keys [names reuse] :as identity} (bundle/identify session prior g row)
        name (first names)
        catalog (when (:catalog state) (content/index-group (:catalog state) g row))
        env (:env state)
        fresh (assoc env :fuel (atom limit))
        out (cond
              job (do
                    (when-let [err (:error job)] (throw (ex-info "Rejected theorem" err)))
                    (let [entry (:entry job)
                          base (if-let [nodes (:nodes job)]
                                 (assoc fresh :nodes (merge (get fresh :nodes {}) nodes))
                                 fresh)]
                      (c/ensure! (and (not reuse) (= name (:name entry)) (= kind (:kind entry))
                                      (or (= :thm kind) (= :def kind)))
                                 :inventory {:name name})
                      (assoc-in (install-type base entry) [:defs name] entry)))
              reuse
              ;; identify already matched the entire statement and proof
              ;; by structural identity. Wire indices can differ per file.
              (let [same (if (:type-nodes reuse)
                           (= (signature g d) (select-keys reuse [:name :params :us]))
                           (= (header g d) (dissoc reuse :kind :body)))]
                (c/ensure! (and (= :thm kind (:kind reuse)) same)
                           :invalid-reuse {:name name})
                (assoc-in (install-type fresh reuse) [:defs name] reuse))
              :else (admit-row fresh g policy kind d))]
    (c/ensure! (and (= (+ (count (:defs env)) (count names)) (count (:defs out)))
                    (every? #(contains? (:defs out) %) names)) :inventory {:name name})
    (when report!
      (doseq [member names]
        (let [event {:name member :kind (:kind (get (:declarations g) member))
                     :status (cond (:restored identity) :restored reuse :reused :else :checked)
                     :group-steps (if job (:steps job) (- limit @(:fuel fresh)))}]
          (report! (if catalog (assoc event :content (get catalog member)) event)))))
    {:prior (bundle/record! session prior identity (get (:defs out) name))
     :env out :catalog catalog :reused (+ (:reused state) (if reuse 1 0))}))

(defn- run-bundle [session paths policy limit report!]
   (let [workers (get session :workers 1) current (atom nil) accepted (atom 0) reused (atom 0)
         generation (or (:generation session) (ec.env/binding-generation))
         axioms (atom #{})]
     (try
       (c/ensure! (and (int? workers) (<= 1 workers 8)) :worker-count {})
       (c/ensure! (and (seq paths) (every? string? paths)) :empty-bundle {})
       (c/ensure! (and (int? limit) (<= 1 limit 1000000)) :invalid-reduction-limit {})
       (doseq [path paths]
         (reset! current {:path path})
         (let [emit (when report! (fn [event] (report! (assoc event :path path))))
               publish (fn [state [g row job]]
                      (let [[tag data] (first row)]
                        (reset! current {:path path :declaration (first (row-names g (get kinds tag) data))}))
                      (bundle-row session policy limit emit state g row job))
               step (fn [state g row] (publish state [g row nil]))
               ;; A previously seen name might be reusable or conflicting.
               ;; Only the coordinator can establish that identity.
               ;; A name in the previous snapshot is a scheduling hint
               ;; only. A changed proof still goes through admission.
               eligible? #(and (isolated? %) (not (contains? @(:signatures session) %))
                               (not (get-in session [:previous :signatures %])))
               coord-memo (when (> workers 1) (atom {}))
               initial {:prior {} :catalog (when (and report! (:incremental session)) {})
                        :env {:defs {} :arithmetic #{}
                              :term-memo (when (= 1 workers) (atom {}))
                              :instances (when (= 1 workers) (atom {}))} :reused 0}
               [graph state] (if (= 1 workers)
                               (lean/fold-file path step initial)
                               (window/fold path workers initial step #(bundle-worker policy limit %1 %2 %3)
                                            publish eligible?
                                            {:def-eligible? isolated?
                                             :worker-init worker-caches
                                             :prepare #(prepare-speculative %1 %2 %3 %4 coord-memo)}))
               defs (:defs (:env state))
               n (count (:declarations graph))]
           (c/ensure! (and (pos? n) (= n (count defs) (count (:prior state)))) :inventory {})
           (swap! axioms into (keep (fn [[name d]] (when (= :axiom (:kind d)) name)) defs))
           (swap! accepted + n)
           (swap! reused + (:reused state))))
       (c/ensure! (= generation (ec.env/binding-generation)) :bindings-changed {})
       {:status :checked :scope :bundle :files (count paths) :total @accepted
        :checked (- @accepted @reused) :reused @reused
        :distinct-names (count @(:signatures session)) :proof-variants @(:variants session)
        :reduction-limit limit :axioms (vec @axioms) :compiler-proof-authority false}
       (catch Exception e
         (merge {:status :unverified :scope :bundle :compiler-proof-authority false
                 :reason (or (:reason (ex-data e)) :invalid)}
                @current (select-keys (ex-data e) [:name :phase :index]))))))

(defn replay-bundle
  "Check multiple complete exports in order under one axiom policy.
   Reuse exact theorem proofs only within this call. A conflict, incomplete
   export or failed judgment aborts the bundle. No disk cache is trusted.
   Optional workers check independent new theorems in each file."
  ([paths policy limit] (replay-bundle paths policy limit nil))
  ([paths policy limit report!]
   (replay-bundle paths policy limit report! 1))
  ([paths policy limit report! workers]
   (run-bundle (assoc (bundle/session) :workers workers) paths policy limit report!)))

(defn incremental
  "Create a checker with a fixed policy and reduction limit. The returned
   function takes an ordered collection of paths and an optional event
   sink. Recheck definitions and changed proofs. Retain opaque proofs only
   from the last complete invocation under unchanged live bindings.
   A binding change during checking invalidates the entire result.
   Optional workers check independent theorems with new names."
  ([policy limit] (incremental policy limit 1))
  ([policy limit workers]
   (let [prior (atom nil)]
     (fn check
       ([paths] (check paths nil))
       ([paths report!]
        (let [generation (ec.env/binding-generation)
              [previous snapshot] @prior
              session (assoc (bundle/session (when (= previous generation) snapshot))
                             :incremental true :generation generation :workers workers)
              result (assoc (run-bundle session paths policy limit report!) :scope :incremental)]
          (if (= :checked (:status result))
            (let [restored @(:restored session)]
              (reset! prior [generation (bundle/snapshot session)])
              (assoc result :restored restored :reused (- (:reused result) restored)))
            result)))))))

(defn- audit-step [policy limit report! state g row]
  (let [[tag d] (first row)
        kind (get kinds tag)
        names (row-names g kind d)
        env (:env state)
        fuel (atom limit)
        result (try
                 (let [out (admit-row (assoc env :fuel fuel) g policy kind d)]
                   ;; A family is atomic. Even a partially built family with a
                   ;; wrong inventory cannot become a dependency of later rows.
                   (c/ensure! (and (= (+ (count (:defs env)) (count names)) (count (:defs out)))
                                   (every? #(contains? (:defs out) %) names)) :inventory {})
                   {:env out :status :checked})
                 (catch Exception e
                   (let [data (ex-data e) missing (:name data)]
                     (if (and (= :unknown-constant (:reason data))
                              (contains? (:rejected state) missing))
                       {:status :dependent :dependency missing}
                       ;; Keep a bounded diagnostic for unexpected evaluator
                       ;; errors. Never serialize a full failing proof term.
                       (merge {:status :failed :reason (or (:reason data) :invalid)}
                              (select-keys data [:phase :cache-entries])
                              (when-not (:reason data)
                                {:message (apply str (take 320 (str (ex-message e))))}))))))
        ok (= :checked (:status result))
        next-env (if ok (:env result) env)
        event (assoc (dissoc result :env) :group-steps (- limit @fuel))]
    ;; A sink error aborts the audit. It is never a kernel rejection.
    (doseq [name names]
      (report! (assoc event :name name :kind (:kind (get (:declarations g) name)))))
    (cond-> (assoc state :env next-env)
      (not ok) (update :rejected into names)
      (not ok) (update (:status result) + (count names)))))

(defn- check-member [policy limit local state [graph row name]]
  (let [event (atom nil)
        old-nodes (get-in state [:env :nodes] {})
        wstate (assoc state :env (assoc (:env state)
                                        :term-memo (:term-memo local)
                                        :instances (:instances local)))
        out (audit-step policy limit #(reset! event %) wstate graph row)
        result @event
        kind (:kind result)]
    (c/ensure! (and (= name (:name result)) (or (= :thm kind) (= :def kind))) :inventory {})
    [result (get-in out [:env :defs name])
     (when (= :def kind) (added-nodes old-nodes (get-in out [:env :nodes])))]))

(defn- publish-member [report! state [event decl nodes]]
  (let [{:keys [status name kind]} event]
    (report! event)
    (if (= status :checked)
      (do (c/ensure! (and (= name (:name decl)) (= kind (:kind decl))
                          (or (= :thm kind) (= :def kind))) :inventory {})
          (update state :env
                  (fn [e]
                    (let [base (if nodes (assoc e :nodes (merge (get e :nodes {}) nodes)) e)]
                      (assoc-in (install-type base decl) [:defs name] decl)))))
      (-> state (update :rejected conj name) (update status inc)))))

(defn audit-file
  "Report one verdict per declaration, continuing past rejected groups.
   Only admitted declarations are available to subsequent proofs. A broken
   stream or reporting failure aborts the audit. The optional
   worker count parallelizes independent theorems in bounded groups."
  ([path policy limit report!] (audit-file path policy limit report! 1))
  ([path policy limit report! workers]
   (c/ensure! (and (int? workers) (<= 1 workers 8)) :worker-count {})
   (c/ensure! (and (int? limit) (<= 1 limit 1000000)) :invalid-reduction-limit {})
   (let [generation (ec.env/binding-generation)
         coord-memo (when (> workers 1) (atom {}))
         initial {:env {:defs {} :arithmetic #{}
                        :term-memo (when (= 1 workers) (atom {}))
                        :instances (when (= 1 workers) (atom {}))} :rejected #{} :failed 0 :dependent 0}
         step #(audit-step policy limit report! %1 %2 %3)
         [g state] (if (= workers 1)
                     (lean/fold-file path step initial)
                     (window/fold path workers initial step #(check-member policy limit %1 %2 %3)
                                  #(publish-member report! %1 %2) isolated?
                                  {:def-eligible? isolated?
                                   :worker-init worker-caches
                                   :prepare #(prepare-speculative %1 %2 %3 %4 coord-memo)
                                   :failed? #(not= :checked (:status (nth % 0)))}))
         defs (:defs (:env state))
         n (count (:declarations g)) rejected (:rejected state)]
     (c/ensure! (and (pos? n) (= n (+ (count defs) (count rejected)))
                     (= (count rejected) (+ (:failed state) (:dependent state)))
                     (every? #(or (contains? defs %) (contains? rejected %)) (keys (:declarations g))))
                :inventory {})
     (c/ensure! (= generation (ec.env/binding-generation)) :bindings-changed {})
     {:status (if (empty? rejected) :checked :unverified) :scope :declarations
      :total n :checked (count defs) :failed (:failed state) :dependent (:dependent state)
      :reduction-limit limit :compiler-proof-authority false
      :axioms (vec (keep (fn [[n d]] (when (= :axiom (:kind d)) n)) defs))})))

(defn check
  "Check a closed term against a type with no imported constants or axioms."
  [goal evidence]
  (try
    (let [generation (ec.env/binding-generation)
          env (bounded {:defs {} :ctx [] :infer typing/infer :fuel (atom 100000)})]
      (typing/universe env [] goal)
      (let [inferred (typing/infer env [] evidence)]
        (c/ensure! (c/equal? env goal inferred) :conclusion {}))
      (c/ensure! (= generation (ec.env/binding-generation)) :bindings-changed {})
      {:status :checked :scope :dependent-products :axioms []})
    (catch Exception e {:status :unverified :reason (or (:reason (ex-data e)) :invalid)})))

;; ── Enchant-Native Accelerated Kernel APIs (Frontiers #2, #3, #4) ────────────

(defn freeze-env
  "Promote an admitted kernel environment into TAG_IMMORTAL zero-RC memory so
   concurrent workers read declarations with zero atomic refcount traffic."
  [env]
  (jit-reduce/freeze-env env))

(defn compile-jit-env
  "Compile eligible already-kernel-checked transparent definitions in `env`
   into native x86-64 JIT reducers (with clean neutral fallback to `c/whnf`)
   and promote the declaration map to TAG_IMMORTAL."
  [env]
  (-> env jit-reduce/compile-env jit-reduce/freeze-env))

(defn jit-whnf
  "Evaluate `term` to weak-head normal form using certified JIT reducers when
   available on ground applications, falling back seamlessly to `c/whnf`."
  [env term]
  (jit-reduce/jit-whnf env term))

(defn equal-via-egraph?
  "Decide equational equivalence between kernel terms `lhs` and `rhs` using
   bidirectional E-Graph equality saturation under `rules`. Returns
   `{:equiv? bool :proof [...] :minimal term :stats {...}}`."
  ([lhs rhs rules] (equal-via-egraph? lhs rhs rules 8 1024))
  ([lhs rhs rules max-iters max-nodes]
   (let [g (egraph/make-egraph)
         id-l (egraph/add-term! g lhs)
         id-r (egraph/add-term! g rhs)
         sat (egraph/saturate! g rules max-iters max-nodes #(egraph/equiv? g id-l id-r))
         ok? (egraph/equiv? g id-l id-r)]
     {:equiv?  ok?
      :proof   (if ok? (egraph/explain g id-l id-r) [])
      :minimal (egraph/extract-term g id-l)
      :stats   sat})))
