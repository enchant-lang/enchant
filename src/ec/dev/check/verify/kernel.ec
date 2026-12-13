(ns ^:native ec.dev.check.verify.kernel)

;; ============================================================================
;; ec.dev.check.verify.kernel — Independent Pure-Enchant Trusted Proof Kernel
;;
;; Deliberately small, zero-dependency, and completely isolated from all
;; solvers, heuristic synthesizers, and abstract interpreters.
;;
;; No search engine or external oracle is trusted: a claim is `:proven` ONLY
;; if its explicit certificate passes this kernel.
;;
;; Supported certificate families:
;;   1. UNSAT / Entailment proofs:
;;        - :boolean       (formula evaluates false under partial assignment)
;;        - :split         (case split on an atom with verified :yes & :no)
;;        - :farkas        (positive-weighted linear integer contradiction + GCD tightening)
;;        - :congruence    (EUF + McCarthy map select/store + dissoc equality contradiction)
;;        - :tag-conflict  (pairwise-disjoint closed runtime type tags on same variable)
;;   2. Inductive invariants (with cross-problem structural invariant & priming checks!)
;;   3. Fail-closed effect / capability confinement over closed call graphs
;;   4. AARA linear amortized heap bounds
;; ============================================================================

(def ^:private safe-int-limit 1000000000000) ;; 1e12, far below i48 max (1.4e14)
(def ^:private max-proof-nodes 16384)
(def ^:private max-proof-depth 96)

;; Closed set of pairwise-disjoint Enchant runtime tags.
;; Supertype tags like :number or :coll are NEVER allowed here.
(def disjoint-runtime-tags
  #{:nil :bool :int :map :vec :kw :str})

(defn- safe-int? [x]
  (and (int? x) (<= (- 0 safe-int-limit) x safe-int-limit)))

(defn- safe-add [a b]
  (when (and (safe-int? a) (safe-int? b))
    (let [s (+ a b)]
      (when (safe-int? s) s))))

(defn- safe-mul [a b]
  (when (and (safe-int? a) (safe-int? b))
    (let [aa (abs a)
          ab (abs b)]
      (cond
        (or (= aa 0) (= ab 0)) 0
        (> aa (quot safe-int-limit ab)) nil
        :else (let [p (* a b)]
                (when (safe-int? p) p))))))

(defn- gcd [a b]
  (loop [x (abs a) y (abs b)]
    (if (= y 0)
      x
      (recur y (rem x y)))))

(defn- floor-div [a b]
  (if (> b 0)
    (let [q (quot a b)
          r (rem a b)]
      (if (and (not= r 0) (< a 0))
        (- q 1)
        q))
    0))

(defn- valid-var-name? [k]
  (or (symbol? k) (string? k) (keyword? k)))

(defn- valid-coeff-map? [m]
  (and (map? m)
       (every? (fn [[k v]]
                 (and (valid-var-name? k)
                      (safe-int? v)))
               m)))

(defn- valid-term? [t depth]
  (and (<= depth 32)
       (vector? t)
       (>= (count t) 2)
       (let [op (first t)]
         (case op
           :lit (and (= (count t) 2)
                     (let [v (second t)]
                       (or (nil? v) (boolean? v) (int? v) (keyword? v) (string? v))))
           :var (and (= (count t) 2)
                     (valid-var-name? (second t)))
           :get (and (= (count t) 3)
                     (valid-term? (second t) (+ depth 1))
                     (valid-term? (nth t 2) (+ depth 1)))
           :assoc (and (= (count t) 4)
                       (valid-term? (second t) (+ depth 1))
                       (valid-term? (nth t 2) (+ depth 1))
                       (valid-term? (nth t 3) (+ depth 1)))
           :dissoc (and (= (count t) 3)
                        (valid-term? (second t) (+ depth 1))
                        (valid-term? (nth t 2) (+ depth 1)))
           :app (and (= (count t) 3)
                     (valid-var-name? (second t))
                     (vector? (nth t 2))
                     (every? #(valid-term? % (+ depth 1)) (nth t 2)))
           false))))

(defn- valid-atom? [a]
  (and (map? a)
       (case (:kind a)
         :bool (valid-var-name? (:var a))
         :le   (and (valid-coeff-map? (:coeff a)) (safe-int? (:bound a)))
         :eq   (and (valid-term? (:lhs a) 0) (valid-term? (:rhs a) 0))
         :tag  (and (valid-var-name? (:var a))
                    (contains? disjoint-runtime-tags (:tag a)))
         false)))

(defn- valid-formula? [f n-atoms depth]
  (and (<= depth 64)
       (vector? f)
       (>= (count f) 2)
       (case (first f)
         :const (and (= (count f) 2) (boolean? (second f)))
         :atom  (and (= (count f) 2) (int? (second f)) (<= 0 (second f)) (< (second f) n-atoms))
         :not   (and (= (count f) 2) (valid-formula? (second f) n-atoms (+ depth 1)))
         :and   (and (= (count f) 2) (vector? (second f))
                     (every? #(valid-formula? % n-atoms (+ depth 1)) (second f)))
         :or    (and (= (count f) 2) (vector? (second f))
                     (every? #(valid-formula? % n-atoms (+ depth 1)) (second f)))
         false)))

(defn eval-formula
  "Three-valued Kleene evaluation of formula `f` under partial assignment `env`."
  [f env]
  (case (first f)
    :const (second f)
    :atom  (get env (second f))
    :not   (let [v (eval-formula (second f) env)]
             (if (nil? v) nil (not v)))
    :and   (loop [rem (second f) unknown? false]
             (if (empty? rem)
               (if unknown? nil true)
               (let [v (eval-formula (first rem) env)]
                 (cond
                   (= v false) false
                   (nil? v)    (recur (rest rem) true)
                   :else       (recur (rest rem) unknown?)))))
    :or    (loop [rem (second f) unknown? false]
             (if (empty? rem)
               (if unknown? nil false)
               (let [v (eval-formula (first rem) env)]
                 (cond
                   (= v true) true
                   (nil? v)   (recur (rest rem) true)
                   :else      (recur (rest rem) unknown?)))))
    nil))

;; ── Linear Integer (Farkas) Certificate Checker ─────────────────────────────

(defn- tighten-row [coeff bound]
  (let [g (reduce (fn [acc [_ c]] (gcd acc c)) 0 coeff)]
    (if (<= g 1)
      {:coeff coeff :bound bound}
      {:coeff (reduce-kv (fn [m k c] (assoc m k (quot c g))) {} coeff)
       :bound (floor-div bound g)})))

(defn- active-le-row [atom-def polarity]
  (when (= :le (:kind atom-def))
    (if polarity
      (tighten-row (:coeff atom-def) (:bound atom-def))
      ;; Negation of (sum a_i x_i <= b) over integers is sum (-a_i) x_i <= -(b + 1)
      (let [neg-c (reduce-kv (fn [m k c] (assoc m k (- 0 c))) {} (:coeff atom-def))
            neg-b (safe-add (- 0 (:bound atom-def)) -1)]
        (when neg-b
          (tighten-row neg-c neg-b))))))

(defn- check-farkas [atoms env weights]
  (cond
    (not (and (vector? weights) (pos? (count weights))))
    {:ok false :reason :farkas-empty-weights}

    :else
    (loop [rem weights
           acc-coeff {}
           acc-bound 0]
      (if (empty? rem)
        (let [nonzero (reduce-kv (fn [m k v] (if (= v 0) m (assoc m k v))) {} acc-coeff)]
          (cond
            (not (empty? nonzero))
            {:ok false :reason :farkas-variables-not-eliminated :residual nonzero}

            (< acc-bound 0)
            {:ok true}

            :else
            {:ok false :reason :farkas-no-contradiction :bound acc-bound}))
        (let [entry (first rem)]
          (if-not (and (vector? entry) (= 2 (count entry)))
            {:ok false :reason :farkas-malformed-weight}
            (let [id (first entry)
                  w  (second entry)]
              (cond
                (not (and (int? id) (<= 0 id) (< id (count atoms))))
                {:ok false :reason :farkas-invalid-atom}

                (not (and (safe-int? w) (> w 0)))
                {:ok false :reason :farkas-non-positive-weight}

                (not (contains? env id))
                {:ok false :reason :farkas-unassigned-atom :atom id}

                :else
                (let [row (active-le-row (nth atoms id) (get env id))]
                  (if (nil? row)
                    {:ok false :reason :farkas-non-linear-atom :atom id}
                    (let [wb (safe-mul w (:bound row))
                          next-b (when wb (safe-add acc-bound wb))
                          next-c (reduce-kv
                                   (fn [m k c]
                                     (when m
                                       (let [wc (safe-mul w c)
                                             nv (when wc (safe-add (get m k 0) wc))]
                                         (when nv
                                           (if (= nv 0) (dissoc m k) (assoc m k nv))))))
                                   acc-coeff
                                   (:coeff row))]
                      (if (and next-b next-c)
                        (recur (rest rem) next-c next-b)
                        {:ok false :reason :farkas-arithmetic-overflow}))))))))))))

;; ── Congruence Closure + McCarthy Map & Dissoc Axiom Checker ────────────────

(defn- distinct-lits? [t1 t2]
  (and (vector? t1) (vector? t2)
       (= :lit (first t1)) (= :lit (first t2))
       (let [v1 (second t1)
             v2 (second t2)]
         (or (not= v1 v2)
             (not= (boolean? v1) (boolean? v2))
             (not= (int? v1) (int? v2))
             (not= (nil? v1) (nil? v2))
             (not= (keyword? v1) (keyword? v2))
             (not= (string? v1) (string? v2))))))

(defn- active-diseq? [atoms env t1 t2]
  (some (fn [[id val]]
          (and (= val false)
               (let [a (nth atoms id)]
                 (and (= :eq (:kind a))
                      (or (and (= (:lhs a) t1) (= (:rhs a) t2))
                          (and (= (:lhs a) t2) (= (:rhs a) t1)))))))
        env))

(defn- eval-cong-step [atoms env derived step]
  (when (and (vector? step) (>= (count step) 2))
    (let [pair
          (case (first step)
            :premise
            (let [id (second step)]
              (when (and (= 2 (count step)) (int? id) (<= 0 id) (< id (count atoms))
                         (= true (get env id)))
                (let [a (nth atoms id)]
                  (when (= :eq (:kind a))
                    [(:lhs a) (:rhs a)]))))

            :refl
            (let [t (second step)]
              (when (and (= 2 (count step)) (valid-term? t 0))
                [t t]))

            :sym
            (let [idx (second step)]
              (when (and (= 2 (count step)) (int? idx) (<= 0 idx) (< idx (count derived)))
                (let [[a b] (nth derived idx)]
                  [b a])))

            :trans
            (let [i (second step) j (nth step 2 nil)]
              (when (and (= 3 (count step)) (int? i) (int? j)
                         (<= 0 i) (< i (count derived))
                         (<= 0 j) (< j (count derived)))
                (let [[a b1] (nth derived i)
                      [b2 c] (nth derived j)]
                  (when (= b1 b2)
                    [a c]))))

            :cong
            (when (= 3 (count step))
              (let [op (second step)
                    idxs (nth step 2)]
                (when (and (vector? idxs)
                           (every? #(and (int? %) (<= 0 %) (< % (count derived))) idxs))
                  (let [pairs (mapv #(nth derived %) idxs)
                        ls (mapv first pairs)
                        rs (mapv second pairs)]
                    (case op
                      :get    (when (= 2 (count pairs)) [[:get (first ls) (second ls)] [:get (first rs) (second rs)]])
                      :assoc  (when (= 3 (count pairs)) [[:assoc (first ls) (second ls) (nth ls 2)]
                                                         [:assoc (first rs) (second rs) (nth rs 2)]])
                      :dissoc (when (= 2 (count pairs)) [[:dissoc (first ls) (second ls)] [:dissoc (first rs) (second rs)]])
                      (when (and (vector? op) (= :app (first op)) (= 2 (count op))
                                 (valid-var-name? (second op)))
                        [[:app (second op) ls] [:app (second op) rs]]))))))

            :select-same
            ;; (get (assoc m k v) k) = v
            (when (= 4 (count step))
              (let [m (second step) k (nth step 2) v (nth step 3)]
                (when (and (valid-term? m 0) (valid-term? k 0) (valid-term? v 0))
                  [[:get [:assoc m k v] k] v])))

            :select-diff
            ;; k1 != k2 => (get (assoc m k1 v) k2) = (get m k2)
            (when (= 5 (count step))
              (let [m (second step) k1 (nth step 2) v (nth step 3) k2 (nth step 4)]
                (when (and (valid-term? m 0) (valid-term? k1 0) (valid-term? v 0) (valid-term? k2 0)
                           (or (distinct-lits? k1 k2)
                               (active-diseq? atoms env k1 k2)))
                  [[:get [:assoc m k1 v] k2] [:get m k2]])))

            :dissoc-same
            ;; 2-arg (get (dissoc m k) k) = nil (NOTE: does NOT equate (dissoc m k) with (assoc m k nil)!)
            (when (= 3 (count step))
              (let [m (second step) k (nth step 2)]
                (when (and (valid-term? m 0) (valid-term? k 0))
                  [[:get [:dissoc m k] k] [:lit nil]])))

            :dissoc-diff
            ;; k1 != k2 => (get (dissoc m k1) k2) = (get m k2)
            (when (= 4 (count step))
              (let [m (second step) k1 (nth step 2) k2 (nth step 3)]
                (when (and (valid-term? m 0) (valid-term? k1 0) (valid-term? k2 0)
                           (or (distinct-lits? k1 k2)
                               (active-diseq? atoms env k1 k2)))
                  [[:get [:dissoc m k1] k2] [:get m k2]])))

            nil)]
      ;; Enforce bounded term depth on every derived pair (prevents exponential DAG DoS)
      (when (and pair (valid-term? (first pair) 0) (valid-term? (second pair) 0))
        pair))))

(defn- check-congruence [atoms env steps]
  (if-not (and (vector? steps) (pos? (count steps)) (<= (count steps) 256))
    {:ok false :reason :congruence-invalid-steps}
    (loop [rem steps derived []]
      (if (empty? rem)
        (let [[t1 t2] (last derived)]
          (if (or (distinct-lits? t1 t2)
                  (active-diseq? atoms env t1 t2))
            {:ok true}
            {:ok false :reason :congruence-no-contradiction :derived [t1 t2]}))
        (let [res (eval-cong-step atoms env derived (first rem))]
          (if (nil? res)
            {:ok false :reason :congruence-invalid-step :step (first rem)}
            (recur (rest rem) (conj derived res))))))))

;; ── Tag-Conflict Checker (Closed Disjoint Tag Set) ──────────────────────────

(defn- check-tag-conflict [atoms env id1 id2]
  (if-not (and (int? id1) (int? id2)
               (<= 0 id1) (< id1 (count atoms))
               (<= 0 id2) (< id2 (count atoms))
               (= true (get env id1))
               (= true (get env id2)))
    {:ok false :reason :tag-conflict-unassigned}
    (let [a1 (nth atoms id1)
          a2 (nth atoms id2)]
      (if (and (= :tag (:kind a1))
               (= :tag (:kind a2))
               (contains? disjoint-runtime-tags (:tag a1))
               (contains? disjoint-runtime-tags (:tag a2))
               (= (:var a1) (:var a2))
               (not= (:tag a1) (:tag a2)))
        {:ok true}
        {:ok false :reason :tag-conflict-invalid}))))

;; ── Recursive Proof-Tree Verification ───────────────────────────────────────

(defn- check-node [atoms formulas env proof depth nodes-atom]
  (let [n (swap! nodes-atom inc)]
    (cond
      (> n max-proof-nodes) {:ok false :reason :proof-node-limit-exceeded}
      (> depth max-proof-depth) {:ok false :reason :proof-depth-exceeded}
      (not (map? proof)) {:ok false :reason :malformed-proof-node}
      :else
      (case (:rule proof)
        :boolean
        (if (some #(= false (eval-formula % env)) formulas)
          {:ok true}
          {:ok false :reason :boolean-no-falsified-formula})

        :farkas
        (check-farkas atoms env (:weights proof))

        :congruence
        (check-congruence atoms env (:steps proof))

        :tag-conflict
        (check-tag-conflict atoms env (:atom1 proof) (:atom2 proof))

        :split
        (let [id (:atom proof)]
          (cond
            (not (and (int? id) (<= 0 id) (< id (count atoms))))
            {:ok false :reason :split-invalid-atom}

            (contains? env id)
            {:ok false :reason :split-already-assigned :atom id}

            :else
            (let [r-yes (check-node atoms formulas (assoc env id true) (:yes proof) (+ depth 1) nodes-atom)]
              (if-not (:ok r-yes)
                r-yes
                (check-node atoms formulas (assoc env id false) (:no proof) (+ depth 1) nodes-atom)))))

        {:ok false :reason :unknown-proof-rule :rule (:rule proof)}))))

;; ── Canonical Invariant Structure Helpers for Cross-Problem Induction Check ─

(defn- prime-term [t pmap]
  (case (first t)
    :var    [:var (get pmap (second t) (second t))]
    :get    [:get (prime-term (second t) pmap) (prime-term (nth t 2) pmap)]
    :assoc  [:assoc (prime-term (second t) pmap) (prime-term (nth t 2) pmap) (prime-term (nth t 3) pmap)]
    :dissoc [:dissoc (prime-term (second t) pmap) (prime-term (nth t 2) pmap)]
    :app    [:app (second t) (mapv #(prime-term % pmap) (nth t 2))]
    t))

(defn- prime-atom [a pmap]
  (case (:kind a)
    :bool (assoc a :var (get pmap (:var a) (:var a)))
    :tag  (assoc a :var (get pmap (:var a) (:var a)))
    :le   (assoc a :coeff (reduce-kv (fn [m k v]
                                       (let [k2 (get pmap k k)
                                             nv (+ (get m k2 0) v)]
                                         (if (= nv 0) (dissoc m k2) (assoc m k2 nv))))
                                     {}
                                     (:coeff a)))
    :eq   (assoc a :lhs (prime-term (:lhs a) pmap) :rhs (prime-term (:rhs a) pmap))
    a))

(defn- inline-formula
  "Inline atom definitions directly into formula tree (strips problem-local atom IDs)
   so formulas from different problems can be compared structurally!"
  [atoms f]
  (case (first f)
    :const f
    :atom  [:atom-def (nth atoms (second f))]
    :not   [:not (inline-formula atoms (second f))]
    :and   [:and (mapv #(inline-formula atoms %) (second f))]
    :or    [:or (mapv #(inline-formula atoms %) (second f))]
    f))

(defn- prime-inlined [f pmap]
  (case (first f)
    :const    f
    :atom-def [:atom-def (prime-atom (second f) pmap)]
    :not      [:not (prime-inlined (second f) pmap)]
    :and      [:and (mapv #(prime-inlined % pmap) (second f))]
    :or       [:or (mapv #(prime-inlined % pmap) (second f))]
    f))

;; ── Public Trusted Kernel API ───────────────────────────────────────────────

(defn check-unsat
  "Independently verify that `problem` `{:atoms [...] :formulas [...]}` is
   unsatisfiable, witnessed by `certificate` `{:proof ...}`."
  [problem certificate]
  (let [atoms (:atoms problem)
        formulas (:formulas problem)
        proof (if (and (map? certificate) (contains? certificate :proof))
                (:proof certificate)
                certificate)]
    (cond
      (not (and (map? problem) (vector? atoms) (vector? formulas)))
      {:proved false :reason :malformed-problem}

      (not (every? valid-atom? atoms))
      {:proved false :reason :invalid-atom}

      (not (every? #(valid-formula? % (count atoms) 0) formulas))
      {:proved false :reason :invalid-formula}

      :else
      (let [nodes (atom 0)
            res (check-node atoms formulas {} proof 0 nodes)]
        (if (:ok res)
          {:proved true :nodes @nodes}
          {:proved false :reason (:reason res) :detail (dissoc res :ok :reason)})))))

(defn check-entailment
  "Independently verify that `assumptions` entail `claim` by checking UNSAT of
   `(conj assumptions [:not claim])`."
  [atoms assumptions claim certificate]
  (check-unsat {:atoms atoms :formulas (conj (vec assumptions) [:not claim])}
               certificate))

(defn check-induction
  "Independently verify a 3-part inductive invariant certificate WITH strict
   cross-problem binding:
     - `state-vars`: non-empty map `{var -> primed-var}`
     - `init-problem` MUST have negated claim `[:not inv]` as its last formula
     - `step-problem` MUST include `inv` in its premises AND `[:not (prime inv state-vars)]`
       as its last formula!
     - `safety-problem` MUST include `inv` in its premises!
     - All 3 problems must pass `check-unsat`."
  [{:keys [state-vars init-problem step-problem safety-problem]}
   {:keys [init-cert step-cert safety-cert]}]
  (cond
    (not (and (map? state-vars) (pos? (count state-vars))
              (= (count state-vars) (count (set (vals state-vars))))
              (not-any? #(contains? state-vars %) (vals state-vars))
              (every? (fn [[k v]] (and (valid-var-name? k) (valid-var-name? v) (not= k v))) state-vars)))
    {:proved false :stage :binding :reason :invalid-state-vars}

    (not (and (map? init-problem) (map? step-problem) (map? safety-problem)
              (pos? (count (:formulas init-problem)))
              (>= (count (:formulas step-problem)) 2)
              (>= (count (:formulas safety-problem)) 2)))
    {:proved false :stage :binding :reason :malformed-induction-problems}

    :else
    (let [r1 (check-unsat init-problem init-cert)]
      (if-not (:proved r1)
        {:proved false :stage :initiation :reason (:reason r1)}
        (let [r2 (check-unsat step-problem step-cert)]
          (if-not (:proved r2)
            {:proved false :stage :consecution :reason (:reason r2)}
            (let [r3 (check-unsat safety-problem safety-cert)]
              (if-not (:proved r3)
                {:proved false :stage :safety :reason (:reason r3)}
                ;; Cross-problem invariant binding check!
                (let [init-last (inline-formula (:atoms init-problem) (last (:formulas init-problem)))
                      inv-inlined (when (= :not (first init-last)) (second init-last))
                      expected-inv-prime (when inv-inlined (prime-inlined inv-inlined state-vars))
                      step-fs (mapv #(inline-formula (:atoms step-problem) %) (:formulas step-problem))
                      step-premises (subvec step-fs 0 (- (count step-fs) 1))
                      step-last (last step-fs)
                      safe-fs (mapv #(inline-formula (:atoms safety-problem) %) (:formulas safety-problem))
                      safe-premises (subvec safe-fs 0 (- (count safe-fs) 1))]
                  (cond
                    (nil? inv-inlined)
                    {:proved false :stage :binding :reason :init-missing-negated-inv}

                    (not (some #(= % inv-inlined) step-premises))
                    {:proved false :stage :binding :reason :step-missing-inv-premise}

                    (not= step-last [:not expected-inv-prime])
                    {:proved false :stage :binding :reason :step-inv-prime-mismatch}

                    (not (some #(= % inv-inlined) safe-premises))
                    {:proved false :stage :binding :reason :safety-missing-inv-premise}

                    :else
                    {:proved true
                     :nodes (+ (:nodes r1) (:nodes r2) (:nodes r3))}))))))))))

(defn check-effect-confinement
  "Fail-closed verification that starting from `root`, every transitively
   reachable function in `graph` is statically closed (no dynamic/opaque calls,
   explicit `:calls` vector, explicit `:effects` set, empty `:open-sites`)
   and only uses effects within `allowed`."
  [{:keys [root allowed graph]}]
  (cond
    (not (and (set? allowed) (map? graph) (contains? graph root)))
    {:proved false :reason :malformed-effect-problem}

    :else
    (loop [queue [root]
           visited #{}
           observed #{}]
      (if (empty? queue)
        {:proved true :visited (count visited) :effects observed}
        (let [cur (first queue)
              rest-q (subvec queue 1)]
          (if (contains? visited cur)
            (recur rest-q visited observed)
            (let [node (get graph cur)]
              (cond
                (nil? node)
                {:proved false :reason :unresolved-callee :fn cur}

                (not (and (map? node)
                          (contains? node :closed?)
                          (contains? node :calls)
                          (contains? node :effects)
                          (vector? (:calls node))
                          (set? (:effects node))))
                {:proved false :reason :malformed-graph-node :fn cur}

                (or (not= true (:closed? node))
                    (and (contains? node :open-sites) (pos? (count (:open-sites node)))))
                {:proved false :reason :open-dynamic-dispatch :fn cur :sites (:open-sites node)}

                :else
                (let [effs (:effects node)
                      bad (filterv #(not (contains? allowed %)) effs)]
                  (if (pos? (count bad))
                    {:proved false :reason :disallowed-effect :fn cur :effects bad}
                    (recur (into rest-q (:calls node))
                           (conj visited cur)
                           (into observed effs))))))))))))

(defn check-aara-linear
  "Independently verify a linear amortized heap bound:
     base + per-elem * max-n <= budget
   using overflow-checked integer arithmetic."
  [{:keys [fn base per-elem max-n budget]}]
  (cond
    (not (and (safe-int? base) (>= base 0)
              (safe-int? per-elem) (>= per-elem 0)
              (safe-int? max-n) (>= max-n 0)
              (safe-int? budget) (>= budget 0)))
    {:proved false :reason :malformed-aara-bound :fn fn}

    :else
    (let [var-part (safe-mul per-elem max-n)
          total    (when var-part (safe-add base var-part))]
      (cond
        (nil? total)
        {:proved false :reason :aara-arithmetic-overflow :fn fn}

        (<= total budget)
        {:proved true :fn fn :proven-bytes total :budget budget}

        :else
        {:proved false :reason :aara-budget-exceeded :fn fn :required total :budget budget}))))
