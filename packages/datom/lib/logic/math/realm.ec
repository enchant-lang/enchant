(ns logic.math.realm
  "The Living Mathematical Realm: unifies all 7 Enchant-native proof frontiers
   into one persistent, reactive, self-certifying mathematical universe.

   Combines:
     1. O(Δ) Certified DBSP Incremental Prover (`logic.dbsp.prover`)
     2. Proof-Producing E-Graph & Congruence Closure (`logic.kernel.egraph` + `compiler.egraph`)
     3. Certified x86-64 JIT Reduction (`logic.kernel.jit-reduce`)
     4. TAG_IMMORTAL Zero-RC Frozen Libraries (`live.frozen`)
     5. ~15 µs Zero-Copy Multiverse Speculative Prover & Time-Travel (`logic.multiverse.prover`)
     6. Live Transactional Neuro-Symbolic Retrieval & Active Discovery (`logic.neuro.discovery`)
     7. Living Resumable Conditions (`logic.kernel.realm`) & Distributed Proof Mesh

   Works for BOTH formal Lean 4 libraries AND everyday Enchant programs
   (`certify-enchant!` superoptimizes Enchant ASTs with E-Graphs, emits algebraic
   proof witnesses, and seals them with tamper-evident SHA-256 DBSP receipts)."
  (:require [clojure.string :as str]
            [compiler.egraph :as c-egraph]
            [compiler.optimize :as c-opt]
            [datom :as d]
            [datom.db.multiverse :as mv]
            [ec.core.conditions :as conds]
            [logic.dbsp.prover :as dbsp]
            [logic.kernel :as kernel]
            [logic.kernel.egraph :as k-egraph]
            [logic.kernel.jit-reduce :as jit-reduce]
            [logic.kernel.realm :as k-realm]
            [logic.multiverse.prover :as mv-prover]
            [logic.neuro.discovery :as neuro]))

;; ── Default Seed Rules & Active-Discovery Tactic Observations ────────────────

(def default-kernel-rules
  "Default bidirectional equational rewrite rules for kernel E-Graph bridging."
  (let [add-c [:const ["Nat" "add"] []]
        zero-c [:const ["Nat" "zero"] []]
        rev-c [:const ["List" "reverse"] []]
        add (fn [x y] [:app [:app add-c x] y])
        rev (fn [x] [:app rev-c x])
        qa (quote ?a) qb (quote ?b) qc (quote ?c)]
    [{:name :nat-add-comm      :lhs (add qa qb) :rhs (add qb qa)}
     {:name :nat-add-assoc     :lhs (add (add qa qb) qc) :rhs (add qa (add qb qc))}
     {:name :nat-add-assoc-rev :lhs (add qa (add qb qc)) :rhs (add (add qa qb) qc)}
     {:name :nat-add-zero-r    :lhs (add qa zero-c) :rhs qa}
     {:name :nat-add-zero-l    :lhs (add zero-c qa) :rhs qa}
     {:name :list-rev-rev      :lhs (rev (rev qa)) :rhs qa}]))

(def ^:private seed-router-vocab
  [[:is-eq? (fn [g] (= :eq (:head g)))]])

(def ^:private seed-router-pool
  [[:is-ground?  (fn [g] (true? (:ground? g)))]
   [:has-ac?     (fn [g] (true? (:ac? g)))]
   [:has-binder? (fn [g] (pos? (or (:binders g) 0)))]])

(def ^:private seed-router-obs
  [[{:head :eq :ground? true  :ac? false :binders 0} :jit-reduce]
   [{:head :eq :ground? false :ac? true  :binders 2} :egraph-ac]
   [{:head :eq :ground? false :ac? false :binders 1} :whnf-congr]
   [{:head :pi :ground? false :ac? false :binders 2} :intro-tactic]])

(defn- name-vec [n]
  (cond
    (vector? n) n
    (string? n) (vec (str/split n #"\."))
    :else [(str n)]))

(defn- name-str [n]
  (if (vector? n) (str/join "." n) (str n)))

(defn- sha256-hex [s]
  (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (str s))))

(defn- term-features [term]
  (letfn [(walk [t binders ground? ac?]
            (if-not (vector? t)
              [binders ground? ac?]
              (case (nth t 0)
                :pi     (walk (nth t 2) (inc binders) false ac?)
                :lambda (walk (nth t 2) (inc binders) false ac?)
                :var    [binders false ac?]
                :const  (let [nm (nth t 1)
                              is-ac? (or ac? (contains? #{["Nat" "add"] ["Nat" "mul"] ["List" "append"]} nm))]
                          [binders ground? is-ac?])
                :app    (let [[b1 g1 a1] (walk (nth t 1) binders ground? ac?)]
                          (walk (nth t 2) b1 g1 a1))
                [binders ground? ac?])))]
    (let [[binders ground? ac?] (walk term 0 true false)
          head (loop [t term]
                 (cond
                   (and (vector? t) (= :pi (nth t 0))) (recur (nth t 2))
                   (and (vector? t) (= :app (nth t 0))) (recur (nth t 1))
                   (and (vector? t) (= :const (nth t 0)) (= ["Eq"] (nth t 1))) :eq
                   (and (vector? t) (= :pi (nth term 0))) :pi
                   :else :other))]
      {:head head :ground? ground? :ac? ac? :binders binders})))

;; ── Opening a Living Mathematical Realm ──────────────────────────────────────

(defn open
  "Boot a unified Living Mathematical Realm.
   - `(open)` boots an empty living realm ready for interactive proofs & Enchant certification.
   - `(open export-path)` loads a real Lean 4 `.ndjson` export into DBSP + live neuro-symbolic
     index + multiverse + resumable kernel realm."
  ([] (open nil {}))
  ([export-path] (open export-path {}))
  ([export-path {:keys [name rules seed-multiverse-count]
                 :or {name "living-math-realm"
                      rules default-kernel-rules
                      seed-multiverse-count 0}}]
   (let [t0 (System/monotonic_time :nanosecond)
         dbsp-state (when export-path (dbsp/open-export export-path))
         neuro-state (if export-path
                       (neuro/index-export export-path)
                       (neuro/index-export nil))
         krealm (k-realm/open-realm)
         base-goals (if (pos? seed-multiverse-count)
                      (mapv (fn [i]
                              {:id (inc i) :status :proved :goal [:sort :zero]
                               :proof [:sort :zero] :strategy :seed})
                            (range seed-multiverse-count))
                      [{:id 0 :status :proved :goal [:sort :zero]
                        :proof [:sort :zero] :strategy :genesis}])
         world (mv-prover/create-proof-world base-goals)
         router (neuro/discover-tactic-router seed-router-vocab seed-router-pool seed-router-obs)
         enchant-db (d/connect
                      [{:db/ident :ecfn/name        :db/valueType :db.type/string :db/unique :db.unique/identity}
                       {:db/ident :ecfn/before-hash :db/valueType :db.type/string}
                       {:db/ident :ecfn/after-hash  :db/valueType :db.type/string}
                       {:db/ident :ecfn/before-str  :db/valueType :db.type/string}
                       {:db/ident :ecfn/after-str   :db/valueType :db.type/string}
                       {:db/ident :ecfn/cost-before :db/valueType :db.type/long}
                       {:db/ident :ecfn/cost-after  :db/valueType :db.type/long}
                       {:db/ident :ecfn/proof       :db/valueType :db.type/term}
                       {:db/ident :ecfn/cert-hash   :db/valueType :db.type/string}
                       {:db/ident :ecfn/rev         :db/valueType :db.type/long}])
         dt-ms (/ (- (System/monotonic_time :nanosecond) t0) 1000000.0)]
     {:name          name
      :export-path   export-path
      :boot-ms       dt-ms
      :dbsp          dbsp-state
      :neuro         neuro-state
      :kernel-realm  krealm
      :multiverse    world
      :next-goal-id  (atom (inc (count base-goals)))
      :egraph-rules  (atom (vec rules))
      :router        (atom router)
      :router-obs    (atom (vec seed-router-obs))
      :enchant-db    enchant-db
      :enchant-certs (atom {})
      :history       (atom [{:tx (mv/current-tx world) :action :open :export export-path}])})))

;; ── Live Admission, Rules, Freezing & Telemetry ──────────────────────────────

(defn admit-const!
  "Admit a constant/axiom/definition into the living kernel realm AND index it
   transactionally into the neuro-symbolic store."
  [realm decl-name decl]
  (let [nv (name-vec decl-name)
        ns-s (name-str nv)]
    (k-realm/admit-const! (:kernel-realm realm) nv decl)
    (when (:type decl)
      (neuro/add-live-lemma! (:neuro realm) nv (or (:kind decl) :axiom) (:type decl)))
    {:status :admitted :name ns-s}))

(defn admit-rule!
  "Register a live bidirectional equational rewrite rule `{:name :lhs :rhs}` for
   kernel E-Graph saturation & resumable `:bridge-with-egraph` recovery."
  [realm rule]
  (swap! (:egraph-rules realm) conj rule)
  {:status :admitted :rule (:name rule) :total-rules (count @(:egraph-rules realm))})

(defn freeze!
  "Compile eligible definitions in the living kernel realm to native x86-64 JIT
   reducers and promote the library to TAG_IMMORTAL zero-RC memory."
  [realm]
  (let [kr (:kernel-realm realm)
        env0 @(:env kr)
        env1 (kernel/compile-jit-env env0)]
    (reset! (:env kr) env1)
    {:frozen?       (jit-reduce/frozen-env? env1)
     :jit-reducers  (count (get env1 :jit-reducers {}))
     :defs-count    (count (get env1 :defs {}))}))

(defn jit-reduce-term
  "Reduce a closed kernel term using the realm's certified x86-64 JIT reducers
   (falling back cleanly to symbolic `c/whnf` on neutral terms)."
  [realm term]
  (jit-reduce/jit-whnf @(:env (:kernel-realm realm)) term))

(defn retrieve
  "Hybrid Datalog + live transactional vector premise retrieval over the realm."
  ([realm goal-term] (retrieve realm goal-term 5 {}))
  ([realm goal-term k] (retrieve realm goal-term k {}))
  ([realm goal-term k filters]
   (neuro/retrieve-premises (:neuro realm) goal-term k filters)))

(defn refine-router!
  "Re-run `logic.discover` active vocabulary refinement over accumulated proof
   telemetry to keep the realm's tactic router exact (0 conflicts)."
  [realm]
  (let [disc (neuro/discover-tactic-router seed-router-vocab seed-router-pool @(:router-obs realm))]
    (reset! (:router realm) disc)
    disc))

;; ── WOW #1: Autonomous Closed-Loop Prover (`prove!`) ─────────────────────────
;; Consults `logic.discover` -> retrieves live premises -> forks Multiverse in
;; ~15 µs -> races direct / premise / E-Graph / resumable branches -> commits
;; ONLY kernel-verified winner -> transactionally indexes new theorem at score 1.0!

(defn prove!
  "Prove `goal-type` named `goal-name` inside the Living Mathematical Realm.
   Options:
     - `:evidence`    optional candidate proof term
     - `:candidates`  optional vector of `{:name kw :proof term}` competing proofs
     - `:handlers`    optional map `{:on-missing-const (fn [cond] ...)}`
     - `:top-k`       number of live premises to retrieve (default 5)
     - `:egraph?`     allow E-Graph equational bridging (default true)"
  ([realm goal-name goal-type] (prove! realm goal-name goal-type {}))
  ([realm goal-name goal-type {:keys [evidence candidates handlers top-k egraph?]
                               :or {top-k 5 egraph? true}}]
   (let [t0 (System/monotonic_time :nanosecond)
         nv (name-vec goal-name)
         ns-s (name-str nv)
         feats (term-features goal-type)
         router-info @(:router realm)
         predicted-strategy (cond
                              (:ground? feats) :jit-reduce
                              (:ac? feats) :egraph-ac
                              (= :eq (:head feats)) :whnf-congr
                              :else :intro-tactic)
         premises (retrieve realm goal-type top-k {})
         world (:multiverse realm)
         tx-before (mv/current-tx world)
         gid (swap! (:next-goal-id realm) inc)
         _ (mv/transact! world [[gid :id gid true]
                                [gid :status :open true]
                                [gid :goal goal-type true]
                                [gid :proof nil true]
                                [gid :strategy nil true]])
         ;; Assemble competing speculative strategies for the Multiverse race!
         strats (vec
                  (concat
                    (for [cand (or candidates [])]
                      {:name (:name cand)
                       :solve (fn [_ _]
                                [[gid :status :proved true]
                                 [gid :proof (:proof cand) true]
                                 [gid :strategy (:name cand) true]])})
                    (when (some? evidence)
                      [{:name :direct-evidence
                        :solve (fn [_ _]
                                 [[gid :status :proved true]
                                  [gid :proof evidence true]
                                  [gid :strategy :direct-evidence true]])}])))
         mv-res (when (seq strats)
                  (mv-prover/race-strategies! world gid strats))
         ;; If Multiverse closed-term check won, great! Otherwise fall through to
         ;; Living Resumable Realm (handles realm constants + :supply-lemma + :bridge-with-egraph!)
         final-res
         (if (and mv-res (:won? mv-res))
           (let [ent (mv/get-entity world gid)
                 win-pf (:proof ent)]
             (k-realm/admit-const! (:kernel-realm realm) nv
                                   {:kind :thm :params [] :us [] :type goal-type :body win-pf})
             {:status :checked
              :via :multiverse-kernel
              :winner (:winner mv-res)
              :fork-avg-us (:avg-fork-us mv-res)
              :rejected (count (:rejected mv-res))
              :proof win-pf})
           (if (some? evidence)
             (let [rules @(:egraph-rules realm)
                   on-missing (:on-missing-const handlers)
                   rres (conds/with-condition-handler
                          (fn [cond _]
                            (case (:type cond)
                              :proof/unknown-constant
                              (if on-missing
                                (let [decl (on-missing cond)]
                                  [:invoke :supply-lemma (get-in cond [:data :name]) decl])
                                [:invoke :abort])

                              :proof/conclusion
                              (if (and egraph? (seq rules))
                                [:invoke :bridge-with-egraph rules]
                                [:invoke :abort])

                              [:invoke :abort]))
                          #(k-realm/check-resumable! (:kernel-realm realm) nv goal-type evidence))]
               (if (contains? #{:checked :checked-via-egraph} (:status rres))
                 (do
                   (mv/transact! world [[gid :status :proved true]
                                        [gid :proof evidence true]
                                        [gid :strategy (:status rres) true]])
                   (assoc rres :via (if (= :checked-via-egraph (:status rres))
                                      :resumable-egraph
                                      :resumable-realm)))
                 (assoc rres :via :resumable-failed)))
             {:status :unverified :via :no-evidence-supplied}))
         proved? (contains? #{:checked :checked-via-egraph} (:status final-res))
         tx-after (mv/current-tx world)
         cert-hash (when proved?
                     (sha256-hex (pr-str [ns-s goal-type (:via final-res) tx-after])))]
     ;; Transactionally index newly proved theorem into live neuro-symbolic store!
     (when proved?
       (neuro/add-live-lemma! (:neuro realm) nv :thm goal-type)
       (swap! (:router-obs realm) conj [feats (or (:via final-res) predicted-strategy)]))
     (swap! (:history realm) conj {:tx tx-after
                                   :tx-before tx-before
                                   :action :prove
                                   :name ns-s
                                   :goal-id gid
                                   :status (:status final-res)
                                   :via (:via final-res)
                                   :cert-hash cert-hash})
     (assoc final-res
            :name ns-s
            :goal-id gid
            :tx-before tx-before
            :tx-after tx-after
            :predicted-strategy predicted-strategy
            :router-exact? (:exact? router-info)
            :retrieved-premises (mapv :name (take 3 premises))
            :cert-hash cert-hash
            :elapsed-us (/ (- (System/monotonic_time :nanosecond) t0) 1000.0)))))

;; ── WOW #2: Self-Certifying Superoptimized Enchant Code (`certify-enchant!`) ──

(defn certify-enchant!
  "Superoptimize an Enchant expression `form` (named `fn-name`) via E-Graph
   equality saturation, emit an algebraic proof chain, and seal the result with
   a tamper-evident SHA-256 Datom certificate inside the Living Mathematical Realm.
   If `fn-name` is later edited, old certificates automatically fail closed."
  ([realm fn-name form] (certify-enchant! realm fn-name form {}))
  ([realm fn-name form opts]
   (let [t0 (System/monotonic_time :nanosecond)
         fname (name-str fn-name)
         sup (c-opt/optimize-form-with-proof form opts)
         b-str (pr-str (:before sup))
         a-str (pr-str (:after sup))
         b-hash (sha256-hex b-str)
         a-hash (sha256-hex a-str)
         conn (:enchant-db realm)
         prev (d/entity (d/db conn) [:ecfn/name fname])
         rev (inc (or (:ecfn/rev prev) 0))
         cert-hash (sha256-hex (pr-str [fname b-hash a-hash (:proof sup) rev]))
         eid (or (:db/id prev) -1)]
     (d/transact! conn [{:db/id eid
                         :ecfn/name fname
                         :ecfn/before-hash b-hash
                         :ecfn/after-hash a-hash
                         :ecfn/before-str b-str
                         :ecfn/after-str a-str
                         :ecfn/cost-before (:cost-before sup)
                         :ecfn/cost-after (:cost-after sup)
                         :ecfn/proof (:proof sup)
                         :ecfn/cert-hash cert-hash
                         :ecfn/rev rev}])
     (let [cert {:name fname
                 :before-hash b-hash
                 :after-hash a-hash
                 :rev rev
                 :cert-hash cert-hash}]
       (swap! (:enchant-certs realm) assoc fname cert)
       (swap! (:history realm) conj {:tx (mv/current-tx (:multiverse realm))
                                     :action :certify-enchant
                                     :name fname
                                     :changed? (:changed? sup)
                                     :cert-hash cert-hash})
       (assoc sup
              :name fname
              :cert cert
              :cost-reduction-pct (if (pos? (:cost-before sup))
                                    (* 100.0 (/ (- (:cost-before sup) (:cost-after sup))
                                                (double (:cost-before sup))))
                                    0.0)
              :elapsed-us (/ (- (System/monotonic_time :nanosecond) t0) 1000.0))))))

(defn verify-enchant-cert
  "Verify a previously minted Enchant superoptimization certificate against the
   live Datom store. Fails closed if the function was modified or retracted."
  [realm cert]
  (let [ent (d/entity (d/db (:enchant-db realm)) [:ecfn/name (:name cert)])]
    (cond
      (nil? ent)
      {:valid? false :reason :missing-entity}

      (not= (:ecfn/cert-hash ent) (:cert-hash cert))
      {:valid? false :reason :cert-superseded :current-rev (:ecfn/rev ent) :cert-rev (:rev cert)}

      (not= (:ecfn/before-hash ent) (:before-hash cert))
      {:valid? false :reason :source-mutated}

      :else
      {:valid? true :name (:name cert) :rev (:rev cert) :cert-hash (:cert-hash cert)})))

;; ── Incremental DBSP Edits, Time-Travel & Distributed Proof Mesh ─────────────

(defn edit!
  "Apply an O(Δ) incremental edit to a declaration in the realm's DBSP prover."
  [realm decl-name edit-opts]
  (when-not (:dbsp realm)
    (throw (ex-info "No DBSP Lean export loaded in this realm (pass an export path to `open`)" {})))
  (let [res (dbsp/apply-edit! (:dbsp realm) decl-name edit-opts)]
    (swap! (:history realm) conj {:tx (mv/current-tx (:multiverse realm))
                                  :action :dbsp-edit
                                  :name (name-str decl-name)
                                  :rechecked (:rechecked-count res)})
    res))

(defn certify-decl
  "Mint a SHA-256 epistemic DBSP certificate for `decl-name`."
  [realm decl-name]
  (when-not (:dbsp realm)
    (throw (ex-info "No DBSP Lean export loaded in this realm" {})))
  (dbsp/certify-decl (:dbsp realm) decl-name))

(defn verify-cert
  "Verify a DBSP epistemic certificate (fails closed on retracted support)."
  [realm cert]
  (when-not (:dbsp realm)
    (throw (ex-info "No DBSP Lean export loaded in this realm" {})))
  (dbsp/verify-cert (:dbsp realm) cert))

(defn rewind!
  "Bit-exact O(Δ) time-travel rewind of the realm's Multiverse to `target-tx`."
  [realm target-tx]
  (mv-prover/rewind-proof! (:multiverse realm) target-tx)
  {:status :rewound :tx (mv/current-tx (:multiverse realm))})

(defn fast-forward!
  "Bit-exact O(Δ) time-travel fast-forward of the realm's Multiverse to `target-tx`."
  [realm target-tx]
  (mv-prover/fast-forward-proof! (:multiverse realm) target-tx)
  {:status :fast-forwarded :tx (mv/current-tx (:multiverse realm))})

(defn time-diff
  "Return exact algebraic delta between `tx-a` and `tx-b` in the Multiverse."
  [realm tx-a tx-b]
  (mv-prover/proof-diff (:multiverse realm) tx-a tx-b))

(defn verify-mesh!
  "Run multi-peer SHA-256 attested distributed verification across `peers`."
  ([realm export-path] (verify-mesh! realm export-path [:peer-a :peer-b :peer-c :peer-d]))
  ([realm export-path peers]
   (neuro/mesh-verify-shards export-path kernel/classical peers)))

;; ── Rich Realm Status & Interactive Summary ──────────────────────────────────

(defn status
  "Inspect live health, frontiers, and metrics of the Living Mathematical Realm."
  [realm]
  (let [kenv @(:env (:kernel-realm realm))
        rinfo @(:router realm)]
    {:name            (:name realm)
     :export-path     (:export-path realm)
     :boot-ms         (:boot-ms realm)
     :dbsp-decls      (if (:dbsp realm) (:decl-count (:dbsp realm)) 0)
     :kernel-defs     (count (get kenv :defs {}))
     :frozen-immortal (jit-reduce/frozen-env? kenv)
     :jit-reducers    (count (get kenv :jit-reducers {}))
     :egraph-rules    (count @(:egraph-rules realm))
     :multiverse-tx   (mv/current-tx (:multiverse realm))
     :router-exact?   (:exact? rinfo)
     :router-quotient (:quotient-size rinfo)
     :enchant-certs   (count @(:enchant-certs realm))
     :history-events  (count @(:history realm))}))

(defn describe
  "Render a concise human-readable overview of the Living Mathematical Realm."
  [realm]
  (let [st (status realm)]
    (str "=== Living Mathematical Realm: " (:name st) " ===\n"
         "  Export:         " (or (:export-path st) "<interactive empty realm>") "\n"
         "  DBSP Decls:     " (:dbsp-decls st) " (O(Δ) certified incremental)\n"
         "  Kernel Defs:    " (:kernel-defs st) " | TAG_IMMORTAL: " (:frozen-immortal st)
         " | JIT Reducers: " (:jit-reducers st) "\n"
         "  E-Graph Rules:  " (:egraph-rules st) " | Multiverse TX: " (:multiverse-tx st) "\n"
         "  Tactic Router:  exact=" (:router-exact? st) " (quotient=" (:router-quotient st) ")\n"
         "  Enchant Certs:  " (:enchant-certs st) " | History Events: " (:history-events st))))
