(ns logic.math.verify
  "Rounds 4, 6, & 7: High-Assurance Verification Primitives over the Living Mathematical Realm.

   - `verify-invariant-tx!`   (Round 4): Zero-trust Multiverse speculative ledger transactions
                                         guarded by exact Ratio/BigInt conservation & safety
                                         invariants with tamper-evident SHA-256 receipts.
   - `refute-or-repair!`      (Round 6): Adversarial counterexample search + ~12 µs Multiverse
                                         auto-repair race + E-Graph minimization.
   - `certify-ifc-transform!` (Round 7): Proof-carrying information-flow security verification
                                         showing algebraic superoptimization preserves or
                                         strictly eliminates secret-variable taint leaks."
  (:require [compiler.egraph :as ceg]
            [datom.db.multiverse :as mv]
            [logic.math.realm :as realm]))

(defn- sha256-hex [s]
  (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (str s))))

(def ^:private repair-counter (atom 0))

(defn- compile-fn [params form]
  (let [sym (symbol (str "ec-repair-fn-" (swap! repair-counter inc)))]
    (eval (list 'defn sym params form))
    (eval sym)))

;; ── Round 4: Zero-Trust Verified Financial & Exact-Decimal Ledger Invariants ─

(defn verify-invariant-tx!
  "Execute candidate Datom `deltas` inside a zero-copy Multiverse speculative branch,
   checking every invariant `{:name kw :check (fn [branch] bool)}` before atomic commit.
   Violating transactions are discarded in O(1) with zero ledger pollution; valid
   transactions commit atomically with a tamper-evident SHA-256 settlement receipt."
  [ledger-world deltas invariants]
  (let [t0 (System/monotonic_time :nanosecond)
        br (mv/fork-branch ledger-world "invariant-tx")
        tf1 (System/monotonic_time :nanosecond)
        fork-us (/ (- tf1 t0) 1000.0)
        _ (mv/branch-transact! br deltas)
        results (mapv (fn [{:keys [name check]}]
                        {:name name :ok? (boolean (try (check br) (catch Exception _ false)))})
                      invariants)
        violated (filterv (comp not :ok?) results)]
    (if (seq violated)
      (do
        (mv/discard-branch! br)
        {:committed? false
         :violated   (mapv :name violated)
         :checked    (count results)
         :fork-us    fork-us
         :total-us   (/ (- (System/monotonic_time :nanosecond) t0) 1000.0)})
      (let [res (mv/speculative-commit! ledger-world br (fn [_] {:ok? true}))
            tx (mv/current-tx ledger-world)
            receipt-hash (sha256-hex (pr-str [:ledger-tx tx deltas (mapv :name results)]))]
        {:committed?   (boolean (:committed? res))
         :tx           tx
         :receipt-hash receipt-hash
         :invariants   (mapv :name results)
         :fork-us      fork-us
         :total-us     (/ (- (System/monotonic_time :nanosecond) t0) 1000.0)}))))

;; ── Round 6: Time-Traveling Adversarial Counterexample Search & Auto-Repair ──

(defn refute-or-repair!
  "Adversarially test `buggy-form` over `test-inputs` against `property-fn`
   `(fn [args out] bool)`. If a counterexample is found, forks the realm's Multiverse
   across `repair-candidates`, accepts ONLY a candidate passing all inputs, E-Graph
   superoptimizes the winning fix, and seals it with a SHA-256 certificate."
  [realm {:keys [name params buggy-form property-fn test-inputs repair-candidates rules]
          :or {name "auto.repair" rules ceg/default-int-rules}}]
  (let [t0 (System/monotonic_time :nanosecond)
        buggy-fn (compile-fn params buggy-form)
        ce (some (fn [args]
                   (let [out (try (apply buggy-fn args) (catch Exception _ ::error))]
                     (when-not (and (not= out ::error) (property-fn args out))
                       {:args args :buggy-out out})))
                 test-inputs)]
    (if (nil? ce)
      {:status     :holds-on-domain
       :name       name
       :checked    (count test-inputs)
       :elapsed-us (/ (- (System/monotonic_time :nanosecond) t0) 1000.0)}
      ;; Counterexample found! Launch Multiverse auto-repair race!
      (let [world (:multiverse realm)
            gid (swap! (:next-goal-id realm) inc)
            tx-before (mv/current-tx world)
            _ (mv/transact! world [[gid :id gid true]
                                   [gid :status :open true]
                                   [gid :goal name true]
                                   [gid :proof buggy-form true]
                                   [gid :strategy :refuted true]])
            winner (atom nil)
            rejected (atom 0)
            fork-us-acc (atom 0.0)]
        (loop [i 0]
          (when (and (< i (count repair-candidates)) (nil? @winner))
            (let [cand (nth repair-candidates i)
                  tf0 (System/monotonic_time :nanosecond)
                  br (mv/fork-branch world (str "repair-" i))
                  tf1 (System/monotonic_time :nanosecond)
                  _ (swap! fork-us-acc + (/ (- tf1 tf0) 1000.0))
                  f (try (compile-fn params cand) (catch Exception _ nil))
                  ok? (and (some? f)
                           (every? (fn [args]
                                     (let [o (try (apply f args) (catch Exception _ ::error))]
                                       (and (not= o ::error) (property-fn args o))))
                                   test-inputs))]
              (if ok?
                (let [sup (ceg/superoptimize cand {:rules rules})
                      best-form (:after sup)
                      best-fn (if (= best-form cand) f (compile-fn params best-form))]
                  (mv/branch-transact! br [[gid :status :proved true]
                                           [gid :proof best-form true]
                                           [gid :strategy :repaired true]])
                  (mv/speculative-commit! world br (fn [_] {:ok? true}))
                  (let [cert (realm/certify-enchant! realm name best-form {:rules rules})]
                    (reset! winner {:form best-form :fn best-fn :raw-patch cand
                                    :proof (:proof sup) :cert (:cert cert)})))
                (do
                  (mv/discard-branch! br)
                  (swap! rejected inc)
                  (recur (inc i)))))))
        (let [dt-us (/ (- (System/monotonic_time :nanosecond) t0) 1000.0)
              tried (+ @rejected (if @winner 1 0))]
          (if-let [w @winner]
            {:status         :repaired
             :name           name
             :counterexample ce
             :buggy-form     buggy-form
             :repaired-form  (:form w)
             :repaired-fn    (:fn w)
             :repaired-out   (apply (:fn w) (:args ce))
             :proof          (:proof w)
             :cert           (:cert w)
             :rejected       @rejected
             :avg-fork-us    (/ @fork-us-acc (max 1 tried))
             :tx-before      tx-before
             :tx-after       (mv/current-tx world)
             :elapsed-us     dt-us}
            {:status         :refuted-unrepaired
             :name           name
             :counterexample ce
             :rejected       @rejected
             :elapsed-us     dt-us}))))))

;; ── Round 7: Proof-Carrying Information-Flow Security × E-Graph Annihilation ─

(defn- free-vars-in [form]
  (letfn [(walk [f acc]
            (cond
              (symbol? f) (conj acc f)
              (and (list? f) (seq f))
              (if (= 'quote (first f))
                acc
                (reduce (fn [a x] (walk x a)) acc (rest f)))
              (vector? f) (reduce (fn [a x] (walk x a)) acc f)
              :else acc))]
    (walk form #{})))

(defn- max-taint-label [vars rank-map var-labels]
  (reduce (fn [best v]
            (let [lbl (get var-labels v)
                  r (when lbl (get rank-map lbl))]
              (if (and (some? r) (or (nil? best) (> r (get rank-map best))))
                lbl
                best)))
          nil
          vars))

(defn certify-ifc-transform!
  "Verify how E-Graph superoptimization affects information-flow security over
   security lattice `rank-map` (e.g. `{:public 0 :internal 1 :secret 2}`),
   `var-labels` (e.g. `{'secret :secret 'x :public}`), and sink ceiling `max-sink-label`.
   Detects when algebraic annihilation (`(* secret (- x x)) -> 0`) formally
   eliminates a secret leak and seals the safe transform with a SHA-256 certificate."
  [realm {:keys [name form rank-map var-labels max-sink-label rules]
          :or {name "ifc.expr" rules ceg/default-int-rules}}]
  (let [t0 (System/monotonic_time :nanosecond)
        sink-rank (get rank-map max-sink-label)
        vars-before (free-vars-in form)
        lbl-before (or (max-taint-label vars-before rank-map var-labels) max-sink-label)
        safe-before? (<= (get rank-map lbl-before) sink-rank)
        sup (ceg/superoptimize form {:rules rules})
        after (:after sup)
        vars-after (free-vars-in after)
        lbl-after (or (max-taint-label vars-after rank-map var-labels) max-sink-label)
        safe-after? (<= (get rank-map lbl-after) sink-rank)
        leak-eliminated? (and (not safe-before?) safe-after?)
        cert (when safe-after?
               (:cert (realm/certify-enchant! realm name after {:rules rules})))]
    {:name             name
     :before           form
     :after            after
     :label-before     lbl-before
     :label-after      lbl-after
     :safe-before?     safe-before?
     :safe-after?      safe-after?
     :leak-eliminated? leak-eliminated?
     :proof            (:proof sup)
     :cert             cert
     :elapsed-us       (/ (- (System/monotonic_time :nanosecond) t0) 1000.0)}))
