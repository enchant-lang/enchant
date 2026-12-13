(ns ^:native ec.dev.check.verify.model
  (:require [ec.dev.check.verify.kernel :as kernel]
            [ec.dev.check.verify.smt :as smt]))

;; ============================================================================
;; ec.dev.check.verify.model — Pure-Enchant Native Veritas Engine
;;
;; 100% pure native Enchant (zero BEAM `rand/seed_s` dependency):
;;   1. Deterministic PRNG (31-bit Park-Miller safe within exact i48 integers)
;;   2. Composable Generators with Domain-Aware Shrinking (`in-domain?` + `shrink`)
;;   3. `forall` modal property checker with retained witnesses (`:found`),
;;      `nil`-safe witness handling, and anti-vacuity guards
;;   4. Stateful `check-model`:
;;        - Symbolic invariant induction via `smt` + `kernel/check-induction`
;;          (mechanically deriving primed invariants from `:state-vars`)
;;        - Seeded history execution + domain/precondition-preserving shrinking
;;        - Memoized concurrent Wing-Gong linearizability checker
;;   5. Two-run product non-interference checker (`check-non-interference`)
;; ============================================================================

;; ── 1. Pure-Enchant Deterministic PRNG (i48-safe) ───────────────────────────

(defn make-rng [seed]
  (let [s (rem (abs (if (int? seed) seed 1)) 2147483647)]
    (if (= s 0) 1 s)))

(defn next-u31
  "Return `[value next-rng]` with `value` in `1..(2^31 - 2)`."
  [rng]
  (let [n (rem (* rng 48271) 2147483647)]
    [n n]))

(defn rand-range
  "Return `[int-in-lo..hi next-rng]` (inclusive)."
  [rng lo hi]
  (if (>= lo hi)
    [lo rng]
    (let [[u r2] (next-u31 rng)
          span (+ (- hi lo) 1)]
      (if (> span 0)
        [(+ lo (rem u span)) r2]
        [lo r2]))))

;; ── 2. Composable Generators with Domain-Aware Shrinking ────────────────────

(defn gen-int
  "Inclusive integer generator `[lo, hi]` with domain-preserving shrinking toward 0 (or lo)."
  [lo hi]
  (when (> lo hi)
    (throw (ex-info "gen-int: lo must be <= hi" {:lo lo :hi hi})))
  {:kind :int
   :lo lo :hi hi
   :sample (fn [rng] (rand-range rng lo hi))
   :in-domain? (fn [v] (and (int? v) (<= lo v hi)))
   :enumerate (when (<= (- hi lo) 64) (vec (range lo (+ hi 1))))
   :shrink (fn [v]
             (let [target (cond
                            (<= lo 0 hi) 0
                            (> lo 0)     lo
                            :else        hi)]
               (if (= v target)
                 []
                 (let [diff (- v target)
                       half (+ target (quot diff 2))
                       step (if (> v target) (- v 1) (+ v 1))
                       cands (distinct [target half step])]
                   (filterv #(and (not= % v) (<= lo % hi)) cands)))))})

(defn gen-bool []
  {:kind :bool
   :sample (fn [rng] (let [[b r2] (rand-range rng 0 1)] [(= b 1) r2]))
   :in-domain? boolean?
   :enumerate [false true]
   :shrink (fn [v] (if v [false] []))})

(defn gen-elements [xs]
  (let [vxs (vec xs)
        sxs (set vxs)]
    (when (empty? vxs)
      (throw (ex-info "gen-elements: requires at least one element" {})))
    {:kind :elements
     :values vxs
     :sample (fn [rng]
               (let [[i r2] (rand-range rng 0 (- (count vxs) 1))]
                 [(nth vxs i) r2]))
     :in-domain? (fn [v] (contains? sxs v))
     :enumerate (when (<= (count vxs) 64) vxs)
     :shrink (fn [v]
               (let [idx (loop [i 0]
                           (cond
                             (>= i (count vxs)) -1
                             (= (nth vxs i) v)  i
                             :else              (recur (+ i 1))))]
                 (if (> idx 0)
                   (subvec vxs 0 idx)
                   [])))}))

(defn gen-const [v]
  {:kind :const
   :sample (fn [rng] [v rng])
   :in-domain? (fn [x] (= x v))
   :enumerate [v]
   :shrink (fn [_] [])})

(defn- bounded-enum-size
  "Multiply enumeration sizes with early cutoff at `limit` (no i48 overflow!)."
  [gens limit]
  (loop [rem gens prod 1]
    (if (empty? rem)
      prod
      (let [en (:enumerate (first rem))]
        (if-not en
          nil
          (let [c (count en)]
            (cond
              (= c 0) 0
              (> c (quot limit prod)) nil
              :else (recur (rest rem) (* prod c)))))))))

(defn gen-tuple [gens]
  (let [gs (vec gens)
        esize (bounded-enum-size gs 256)]
    {:kind :tuple
     :gens gs
     :sample (fn [rng]
               (loop [rem gs r rng acc []]
                 (if (empty? rem)
                   [acc r]
                   (let [[v r2] ((:sample (first rem)) r)]
                     (recur (rest rem) r2 (conj acc v))))))
     :in-domain? (fn [vs]
                   (and (vector? vs)
                        (= (count vs) (count gs))
                        (every? (fn [i] ((:in-domain? (nth gs i)) (nth vs i)))
                                (range (count gs)))))
     :enumerate (when (some? esize)
                  (if (= esize 0)
                    []
                    (reduce (fn [acc g]
                              (vec (for [prefix acc x (:enumerate g)]
                                     (conj prefix x))))
                            [[]]
                            gs)))
     :shrink (fn [vs]
               (vec
                 (for [i (range (count gs))
                       cand ((:shrink (nth gs i)) (nth vs i))]
                   (assoc vs i cand))))}))

(defn gen-vec
  "Vector generator of length `[min-len, max-len]` with element generator `elem-gen`."
  [elem-gen min-len max-len]
  {:kind :vec
   :sample (fn [rng]
             (let [[n r1] (rand-range rng min-len max-len)]
               (loop [i 0 r r1 acc []]
                 (if (>= i n)
                   [acc r]
                   (let [[v r2] ((:sample elem-gen) r)]
                     (recur (+ i 1) r2 (conj acc v)))))))
   :in-domain? (fn [vs]
                 (and (vector? vs)
                      (<= min-len (count vs) max-len)
                      (every? (:in-domain? elem-gen) vs)))
   :shrink (fn [vs]
             (let [n (count vs)
                   drops (if (> n min-len)
                           (mapv (fn [i]
                                   (into (subvec vs 0 i) (subvec vs (+ i 1))))
                                 (range n))
                           [])
                   elem-shrinks (vec (for [i (range n)
                                           c ((:shrink elem-gen) (nth vs i))]
                                       (assoc vs i c)))]
               (into drops elem-shrinks)))})

(defn gen-map
  "Record/map generator from `{key -> elem-gen}` (deterministic sorted key order)."
  [spec-map]
  (let [ks (vec (sort (keys spec-map)))
        gs (mapv #(get spec-map %) ks)
        tgen (gen-tuple gs)]
    {:kind :map
     :spec spec-map
     :sample (fn [rng]
               (let [[vs r2] ((:sample tgen) rng)]
                 [(zipmap ks vs) r2]))
     :in-domain? (fn [m]
                   (and (map? m)
                        (every? (fn [k]
                                  (and (contains? m k)
                                       ((:in-domain? (get spec-map k)) (get m k))))
                                ks)))
     :enumerate (when (:enumerate tgen)
                  (mapv #(zipmap ks %) (:enumerate tgen)))
     :shrink (fn [m]
               (vec
                 (for [k ks
                       c ((:shrink (get spec-map k)) (get m k))]
                   (assoc m k c))))}))

(defn gen-such-that
  "Filter a generator with predicate `pred`. Shrinking preserves `pred` too!"
  [base-gen pred]
  {:kind :such-that
   :sample (fn [rng]
             (loop [r rng tries 0]
               (if (>= tries 128)
                 (throw (ex-info "gen-such-that: could not sample valid value in 128 tries"
                                 {:kind :generator-exhausted}))
                 (let [[v r2] ((:sample base-gen) r)]
                   (if (pred v)
                     [v r2]
                     (recur r2 (+ tries 1)))))))
   :in-domain? (fn [v] (and ((:in-domain? base-gen) v) (pred v)))
   :enumerate (when (:enumerate base-gen)
                (filterv pred (:enumerate base-gen)))
   :shrink (fn [v]
             (filterv #(and ((:in-domain? base-gen) %) (pred %))
                      ((:shrink base-gen) v)))})

;; ── 3. Domain-Aware Bounded Shrinker & `forall` Property Checker ────────────
;; Note: Uses `[found? val]` pairs rather than `some?` so `nil` is handled
;; accurately as a first-class witness!

(defn- find-first-failing [cands fail?]
  (loop [rem cands]
    (if (empty? rem)
      [false nil]
      (let [c (first rem)]
        (if (fail? c)
          [true c]
          (recur (rest rem)))))))

(defn shrink-in-domain
  "Greedy bounded walk that strictly preserves `(:in-domain? gen)` AND `(fail? cand)`.
   Handles `nil` witnesses accurately."
  ([gen fail? witness] (shrink-in-domain gen fail? witness 64))
  ([gen fail? witness max-steps]
   (let [in-dom? (:in-domain? gen)
         shrink-fn (:shrink gen)]
     (loop [cur witness steps 0]
       (if (>= steps max-steps)
         cur
         (let [cands (filterv #(and (not= % cur) (in-dom? %)) (shrink-fn cur))
               [hit? next-fail] (find-first-failing cands fail?)]
           (if hit?
             (recur next-fail (+ steps 1))
             cur)))))))

(defn forall
  "Modal universal property checker:
     1) Replays retained witnesses (`:found`) first (`nil`-safe).
     2) Rejects vacuous empty domains (`:unknown :empty-domain`, never `:proven-bounded`).
     3) If `gen` is finitely enumerable (1..`:max-enum`, default 256), exhaustively
        proves -> `{:modality :proven-bounded :engine :enumerate ...}`.
     4) Otherwise samples `:trials` deterministically with `:seed`."
  [gen prop-fn opts]
  (let [seed     (or (:seed opts) 42)
        trials   (or (:trials opts) 200)
        max-enum (or (:max-enum opts) 256)
        found    (or (:found opts) [])
        fail?    (fn [v]
                   (try
                     (not (prop-fn v))
                     (catch _ true)))
        ;; 1. Replay retained witnesses first (nil-safe!)
        [hit? replay-val] (find-first-failing found fail?)]
    (if hit?
      {:modality :refuted
       :engine   :retained-witness
       :seed     seed
       :tried    1
       :witness  replay-val
       :shrunk   (shrink-in-domain gen fail? replay-val)
       :why      "replayed retained witness from :found"}
      (let [enum-vals (:enumerate gen)]
        (cond
          (and (some? enum-vals) (empty? enum-vals))
          {:modality :unknown
           :engine   :enumerate
           :reason   :empty-domain
           :tried    0
           :seed     seed
           :why      "generator domain is empty (vacuous; refused :proven-bounded)"}

          (and enum-vals (<= (count enum-vals) max-enum) (not (:force-sample opts)))
          ;; 2. Exhaustive finite enumeration -> :proven-bounded
          (loop [rem enum-vals tried 0]
            (if (empty? rem)
              {:modality :proven-bounded
               :engine   :enumerate
               :bound    {:domain-size tried}
               :tried    tried
               :seed     seed
               :why      (str "exhaustively verified all " tried " values in finite generator")}
              (let [v (first rem)]
                (if (fail? v)
                  {:modality :refuted
                   :engine   :enumerate
                   :seed     seed
                   :tried    (+ tried 1)
                   :witness  v
                   :shrunk   (shrink-in-domain gen fail? v)}
                  (recur (rest rem) (+ tried 1))))))

          (not (and (int? trials) (pos? trials)))
          {:modality :unknown :reason :empty-sample :tried 0}

          :else
          ;; 3. Seeded deterministic sampling -> :witnessed / :refuted / :unknown
          (try
            (loop [i 0 rng (make-rng seed)]
              (if (>= i trials)
                {:modality :witnessed
                 :engine   :sample
                 :tried    trials
                 :seed     seed
                 :why      (str "sampled " trials " inputs with seed " seed " (not a formal proof)")}
                (let [[v r2] ((:sample gen) rng)]
                  (if (fail? v)
                    {:modality :refuted
                     :engine   :sample
                     :seed     seed
                     :tried    (+ i 1)
                     :witness  v
                     :shrunk   (shrink-in-domain gen fail? v)}
                    (recur (+ i 1) r2)))))
            (catch e
              {:modality :unknown
               :engine   :sample
               :reason   :generator-exhausted
               :seed     seed
               :why      (str "generator failed to sample: " (ex-message e))})))))))

;; ── 4. Stateful Model Verification (`check-model`, Symbolic Induction & Linearizability)

(defn- subst-sym-expr [expr smap]
  (cond
    (symbol? expr) (get smap expr expr)
    (list? expr)   (apply list (map #(subst-sym-expr % smap) expr))
    (vector? expr) (mapv #(subst-sym-expr % smap) expr)
    (map? expr)    (reduce-kv (fn [m k v] (assoc m (subst-sym-expr k smap) (subst-sym-expr v smap))) {} expr)
    :else          expr))

(defn- symbols-in [form]
  (cond
    (symbol? form) #{form}
    (or (list? form) (vector? form)) (set (mapcat symbols-in (if (list? form) (rest form) form)))
    (map? form) (set (mapcat symbols-in (concat (keys form) (vals form))))
    :else #{}))

(defn- valid-step? [step primed allowed]
  (let [eqs (if (and (seq? step) (= 'and (first step))) (rest step) [step])]
    (and (= (count eqs) (count primed))
         (every? (fn [e] (and (seq? e) (= 3 (count e)) (= '= (first e))
                               (contains? primed (second e))
                               (every? allowed (symbols-in (nth e 2))))) eqs)
         (= primed (set (map second eqs))))))

(defn- bound-model? [spec priming]
  (let [state (set (keys priming)) primed (set (vals priming))
        params (get spec :parameters []) inputs (get spec :inputs [])
        all-names (concat state primed params inputs)
        stable (into state params) allowed (into stable inputs)]
    (and (vector? params) (vector? inputs)
         (= (count (:state-vars spec)) (count state))
         (every? symbol? all-names)
         (= (count all-names) (count (set all-names)))
         (some? (:init-formula spec)) (some? (:inv-formula spec))
         (every? stable (mapcat symbols-in [(:init-formula spec) (:inv-formula spec)
                                            (:safety-formula spec)]))
         (every? (fn [tr] (and (map? tr) (some? (:guard tr))
                                (every? allowed (symbols-in (:guard tr)))
                                (valid-step? (:step tr) primed allowed)))
                 (:transitions spec)))))

(defn prove-model-invariants
  "Attempt symbolic 1-induction via `smt` + `kernel/check-induction` on a model
   spec containing symbolic formulas:
     {:state-vars     {sym -> primed-sym}   ;; REQUIRED (or derived from :state-vars [sym ...])
      :parameters     [sym ...] ;; immutable, distinct from state
      :inputs         [sym ...] ;; only in guards and updates
      :init-formula   expr
      :inv-formula    expr
      :inv-prime      expr                  ;; optional; if provided MUST match derived substitution!
      :safety-formula expr                  ;; optional, defaults to :inv-formula
      :transitions    [{:name :kw :guard expr :step expr}]}
   Mechanically derives `inv-prime` from `inv-formula` + `:state-vars` so an
   unrelated `:inv-prime` (e.g. `true` or an unprimed typo) can NEVER forge a proof."
  [sym-spec]
  (let [init-f  (:init-formula sym-spec)
        inv-f   (:inv-formula sym-spec)
        safe-f  (get sym-spec :safety-formula inv-f)
        trans   (:transitions sym-spec)
        raw-sv  (:state-vars sym-spec)
        prime-map (cond
                    (map? raw-sv)    raw-sv
                    (and (vector? raw-sv) (every? symbol? raw-sv)) (into {} (map (fn [v] [v (symbol (str (name v) "_next"))]) raw-sv))
                    :else            nil)]
    (cond
      (or (nil? prime-map) (empty? prime-map))
      {:modality :error
       :engine   :pure-smt-induction
       :reason   :missing-state-vars
       :why      "prove-model-invariants requires non-empty :state-vars (vector of syms or {v v_next} map) to mechanically derive inv-prime"}

      (not (and (vector? trans) (pos? (count trans))))
      {:modality :error
       :engine   :pure-smt-induction
       :reason   :empty-transitions
       :why      "prove-model-invariants requires at least one transition"}

      (not (bound-model? sym-spec prime-map))
      {:modality :error :reason :unbound-model}

      (not= :sat (:status (smt/check-sat [init-f])))
      {:modality :unknown :reason :no-confirmed-initial-state}

      :else
      (let [derived-inv-p (subst-sym-expr inv-f prime-map)]
        (if (and (contains? sym-spec :inv-prime)
                 (not= (:inv-prime sym-spec) derived-inv-p))
          {:modality :error
           :engine   :pure-smt-induction
           :reason   :inv-prime-mismatch
           :expected derived-inv-p
           :got      (:inv-prime sym-spec)
           :why      "supplied :inv-prime does not match :inv-formula with :state-vars primed"}
          (let [inv-p   derived-inv-p
                r-init  (smt/prove [init-f] inv-f)
                r-safe  (smt/prove [inv-f] safe-f)
                r-steps (mapv (fn [tr]
                                (let [assumps (vec (remove nil? [inv-f (:guard tr) (:step tr)]))
                                      r (smt/prove assumps inv-p)]
                                  (assoc r :transition (:name tr))))
                              trans)]
            (cond
              (= :refuted (:modality r-init))
              {:modality :refuted :engine :pure-smt :stage :initiation :witness (:witness r-init)}

              (= :refuted (:modality r-safe))
              {:modality :refuted :engine :pure-smt :stage :safety :witness (:witness r-safe)}

              (some #(= :refuted (:modality %)) r-steps)
              (let [bad (first (filter #(= :refuted (:modality %)) r-steps))]
                {:modality   :refuted
                 :engine     :pure-smt
                 :stage      :consecution
                 :transition (:transition bad)
                 :witness    (:witness bad)})

              (and (= :proven (:modality r-init))
                   (= :proven (:modality r-safe))
                   (every? #(= :proven (:modality %)) r-steps))
              (let [k-checks (mapv (fn [rs]
                                     (kernel/check-induction
                                       {:state-vars     prime-map
                                        :init-problem   (:problem (:certificate r-init))
                                        :step-problem   (:problem (:certificate rs))
                                        :safety-problem (:problem (:certificate r-safe))}
                                       {:init-cert      (:proof (:certificate r-init))
                                        :step-cert      (:proof (:certificate rs))
                                        :safety-cert    (:proof (:certificate r-safe))}))
                                   r-steps)]
                (if (every? :proved k-checks)
                  {:modality     :proven
                   :engine       :pure-smt-induction
                   :transitions  (count trans)
                   :kernel-nodes (reduce + 0 (map :nodes k-checks))}
                  {:modality :error :reason :kernel-rejected-induction :checks k-checks}))

              :else
              {:modality :unknown
               :engine   :pure-smt-induction
               :why      "one or more induction obligations outside QF_UFLIA fragment"})))))))

(defn replay-history
  "Execute an explicit `history` `[[cmd-name arg] ...]` against `model`:
     {:state init-model-state
      :init  (fn [] real-sys)
      :commands {:cmd {:pre  (fn [s arg] bool)
                       :next (fn [s arg] s')
                       :run  (fn [sys arg] res)
                       :post (fn [s-before s-after arg ret] bool)}}
      :invariants {:inv-name (fn [s sys] bool)}
      :eventually {:ev-name (fn [s sys] bool)}}
   Returns `{:ok true :state s :steps N}` or `{:ok false :broke :inv :step i :cmd ...}`."
  [model history]
  (let [cmds (:commands model)
        invs (or (:invariants model) {})
        evs  (or (:eventually model) {})
        sys  (if (:init model) ((:init model)) nil)
        check-invs (fn [s sy]
                     (first
                       (keep (fn [[iname ipred]]
                               (let [ok (try (boolean (ipred s sy)) (catch _ false))]
                                 (when-not ok iname)))
                             invs)))]
    (if-let [bad0 (check-invs (:state model) sys)]
      {:ok false :stage :init :broke bad0 :step 0}
      (loop [rem history s (:state model) idx 0]
        (if (empty? rem)
          (if-let [bad-ev (first
                            (keep (fn [[ename epred]]
                                    (let [ok (try (boolean (epred s sys)) (catch _ false))]
                                      (when-not ok ename)))
                                  evs))]
            {:ok false :stage :eventually :broke bad-ev :step idx :state s}
            {:ok true :state s :steps idx})
          (let [[cname arg] (first rem)
                cdef (get cmds cname)]
            (if (nil? cdef)
              {:ok false :stage :pre :broke :unknown-command :cmd cname :step idx}
              (let [pre-res (try
                              {:ok (if (:pre cdef) (boolean ((:pre cdef) s arg)) true)}
                              (catch e {:err (str e)}))]
                (cond
                  (:err pre-res)
                  {:ok false :stage :pre :broke :pre-exception :error (:err pre-res) :cmd cname :arg arg :step idx}

                  (not (:ok pre-res))
                  {:ok false :stage :pre :broke :precondition-failed :cmd cname :arg arg :step idx}

                  :else
                  (let [next-res (try
                                   {:val (if (:next cdef) ((:next cdef) s arg) s)}
                                   (catch e {:err (str e)}))]
                    (if (:err next-res)
                      {:ok false :stage :next :broke :next-exception :error (:err next-res) :cmd cname :arg arg :step idx}
                      (let [s2 (:val next-res)
                            run-res (try
                                      {:val (when (:run cdef) ((:run cdef) sys arg))}
                                      (catch e {:err (str e)}))]
                        (cond
                          (:err run-res)
                          {:ok false :stage :run :broke :exception :error (:err run-res) :cmd cname :arg arg :step idx}

                          (and (:post cdef)
                               (not (try (boolean ((:post cdef) s s2 arg (:val run-res)))
                                      (catch _ false))))
                          {:ok false :stage :post :broke :postcondition-failed :cmd cname :arg arg :ret (:val run-res) :step (+ idx 1)}

                          :else
                          (if-let [bad (check-invs s2 sys)]
                            {:ok false :stage :invariant :broke bad :cmd cname :arg arg :step (+ idx 1) :state s2}
                            (recur (rest rem) s2 (+ idx 1))))))))))))))))

(defn- valid-history? [model history]
  (let [cmds (:commands model)]
    (loop [rem history s (:state model)]
      (if (empty? rem)
        true
        (let [[cname arg] (first rem)
              cdef (get cmds cname)]
          (if (or (nil? cdef)
                  (and (:pre cdef)
                       (not (try (boolean ((:pre cdef) s arg)) (catch _ false)))))
            false
            (recur (rest rem) (if (:next cdef) ((:next cdef) s arg) s))))))))

(defn- shrink-history [model history]
  (let [fails? (fn [h] (and (valid-history? model h)
                            (not (:ok (replay-history model h)))))
        cmds (:commands model)]
    ;; Phase 1: delete commands down to 0 steps if empty history already fails!
    (let [short-h
          (loop [cur history steps 0]
            (if (or (empty? cur) (>= steps 64))
              cur
              (let [cands (mapv (fn [i] (into (subvec cur 0 i) (subvec cur (+ i 1))))
                                (range (count cur)))
                    hit (first (filter fails? cands))]
                (if hit
                  (recur hit (+ steps 1))
                  cur))))]
      ;; Phase 2: shrink arguments of remaining commands strictly inside arg-gen domain
      (loop [cur short-h steps 0]
        (if (>= steps 48)
          cur
          (let [cands (vec
                        (for [i (range (count cur))
                              :let [[cname arg] (nth cur i)
                                    arg-gen (:args (get cmds cname))]
                              :when (and arg-gen (:shrink arg-gen))
                              c ((:shrink arg-gen) arg)
                              :when (or (nil? (:in-domain? arg-gen))
                                        ((:in-domain? arg-gen) c))]
                          (assoc cur i [cname c])))
                hit (first (filter fails? cands))]
            (if hit
              (recur hit (+ steps 1))
              cur)))))))

(defn- gen-history [model rng max-len]
  (let [cmds (:commands model)
        cnames (vec (sort (keys cmds)))
        [target-len r0] (rand-range rng 1 max-len)]
    (loop [step 0 r r0 s (:state model) acc []]
      (if (>= step target-len)
        [acc r]
        (let [picked
              (loop [attempt 0 r-cur r]
                (if (>= attempt 24)
                  [nil r-cur]
                  (let [[ci r1] (rand-range r-cur 0 (- (count cnames) 1))
                        cname (nth cnames ci)
                        cdef (get cmds cname)
                        [arg r2] (if (:args cdef)
                                   ((:sample (:args cdef)) r1)
                                   [nil r1])]
                    (if (or (nil? (:pre cdef)) ((:pre cdef) s arg))
                      [[cname arg] r2]
                      (recur (+ attempt 1) r2)))))]
          (if-let [[cname arg] (first picked)]
            (let [cdef (get cmds cname)
                  s2 (if (:next cdef) ((:next cdef) s arg) s)]
              (recur (+ step 1) (second picked) s2 (conj acc [cname arg])))
            [acc (second picked)]))))))

(defn check-model
  "Stateful model checker with deterministic seeded history generation,
   command coverage reporting, anti-vacuity checks, and domain-preserving shrinking."
  ([model] (check-model model {}))
  ([model opts]
   (let [seed      (or (:seed opts) 7)
         histories (or (:histories opts) 100)
         max-len   (or (:max-len opts) 20)
         found     (or (:found opts) [])
         retained-hit (first (keep (fn [h]
                                     (let [r (replay-history model h)]
                                       (when-not (:ok r) {:history h :res r})))
                                   found))]
     (if retained-hit
       {:modality :refuted
        :engine   :retained-history
        :seed     seed
        :tried    1
        :broke    (:broke (:res retained-hit))
        :witness  (:history retained-hit)
        :shrunk   (shrink-history model (:history retained-hit))}
       (loop [i 0 rng (make-rng seed) cov {} total-cmds 0]
         (if (>= i histories)
           (if (= total-cmds 0)
             {:modality :unknown
              :engine   :model
              :reason   :vacuous-no-commands-executed
              :tried    histories
              :seed     seed
              :coverage {:commands cov}
              :why      "0 commands ever satisfied :pre across all generated histories"}
             {:modality :witnessed
              :engine   :model
              :tried    histories
              :seed     seed
              :coverage {:commands cov :total-steps total-cmds}
              :why      (str "sampled " histories " histories (" total-cmds " commands, max-len=" max-len ") with 0 violations")})
           (let [[h r2] (gen-history model rng max-len)
                 cov2 (reduce (fn [c [cname _]] (update c cname (fnil inc 0))) cov h)
                 res (replay-history model h)]
             (if-not (:ok res)
               {:modality :refuted
                :engine   :model
                :seed     seed
                :tried    (+ i 1)
                :broke    (:broke res)
                :stage    (:stage res)
                :witness  h
                :shrunk   (shrink-history model h)}
               (recur (+ i 1) r2 cov2 (+ total-cmds (count h)))))))))))

;; ── 5. Concurrent Linearizability Checker (Memoized Wing-Gong Search) ───────

(defn check-linearizable
  "Check whether a recorded concurrent execution history `ops` is linearizable
   with respect to a pure sequential specification `(step-fn state op) -> [next-state expected-ret]`.
   Each element of `ops` is `{:id k :op ... :ret ... :start t0 :end t1}`.
   Uses internal unique slot indices (duplicate/nil `:id` can NEVER drop ops!),
   strict half-open happens-before (`end_a <= start_b` forces `a` before `b`),
   and dead-state memoization."
  [init-state step-fn ops]
  (let [vops (vec ops)]
    (if-not (every? (fn [o] (and (map? o) (int? (:start o)) (int? (:end o)) (<= (:start o) (:end o)))) vops)
      {:modality :error :engine :linearizability :reason :malformed-op-timestamps}
      (let [indexed (vec (map-indexed (fn [idx o] (assoc o :_idx idx)) vops))
            n (count indexed)
            nodes (atom 0)
            dead  (atom #{})
            limit 16384]
        (letfn [(precedes? [a b]
                  ;; Half-open happens-before: `a` finished at or before `b` started.
                  ;; Two zero-width ops at the exact same instant are concurrent (either order).
                  (if (and (= (:start a) (:end a)) (= (:start b) (:end b)) (= (:start a) (:start b)))
                    false
                    (<= (:end a) (:start b))))
                (search [state remaining chosen]
                  (let [rem-key [state (set (map :_idx remaining))]]
                    (cond
                      (> (swap! nodes inc) limit) :budget-exceeded
                      (empty? remaining) chosen
                      (contains? @dead rem-key) nil
                      :else
                      ;; Eligible next ops: no other remaining op strictly precedes it
                      (let [eligible (filterv
                                       (fn [o]
                                         (not (some #(and (not= (:_idx %) (:_idx o))
                                                          (precedes? % o))
                                                    remaining)))
                                       remaining)]
                        (loop [cands eligible]
                          (if (empty? cands)
                            (do (swap! dead conj rem-key) nil)
                            (let [o (first cands)
                                  [next-s exp-ret] (step-fn state (:op o))]
                              (if (= exp-ret (:ret o))
                                (let [rem2 (filterv #(not= (:_idx %) (:_idx o)) remaining)
                                      sub  (search next-s rem2 (conj chosen (if (contains? o :id) (:id o) (:_idx o))))]
                                  (cond
                                    (= sub :budget-exceeded) :budget-exceeded
                                    (some? sub) sub
                                    :else (recur (rest cands))))
                                (recur (rest cands))))))))))]
          (let [res (search init-state indexed [])]
            (cond
              (= res :budget-exceeded)
              {:modality :unknown :engine :linearizability :reason :search-budget-exceeded :nodes @nodes}

              (some? res)
              {:modality :proven-bounded
               :engine   :linearizability
               :order    res
               :ops      n
               :nodes    @nodes}

              :else
              {:modality :refuted
               :engine   :linearizability
               :reason   :not-linearizable
               :ops      ops
               :nodes    @nodes})))))))

;; ── 6. Two-Run Product Non-Interference Checker ─────────────────────────────

(defn- safe-observe [system-fn observe-fn pub sec]
  (try
    {:ok true :val (observe-fn (system-fn pub sec))}
    (catch e
      {:ok false :err (str e)})))

(defn check-non-interference
  "Verify tenant/secret isolation by running `(system-fn public-in secret-in)`
   twice with identical public input and two distinct secrets, comparing
   observations (including exception behavior!).
   Refuses vacuous pass when 0 distinct secret pairs were ever tested."
  [{:keys [public-gen secret-gen system-fn observe-fn]} opts]
  (let [pair-gen (gen-tuple [public-gen secret-gen secret-gen])
        distinct-tested (atom 0)
        prop (fn [[pub s1 s2]]
               (if (= s1 s2)
                 true
                 (do
                   (swap! distinct-tested inc)
                   (= (safe-observe system-fn observe-fn pub s1)
                      (safe-observe system-fn observe-fn pub s2)))))
        res (forall pair-gen prop opts)]
    (cond
      (= :refuted (:modality res))
      (let [[pub s1 s2] (:shrunk res)
            o1 (safe-observe system-fn observe-fn pub s1)
            o2 (safe-observe system-fn observe-fn pub s2)]
        (assoc res
               :engine :non-interference
               :distinct-pairs @distinct-tested
               :leak {:public pub :secret-1 s1 :secret-2 s2
                      :obs-1 (if (:ok o1) (:val o1) o1)
                      :obs-2 (if (:ok o2) (:val o2) o2)}))

      (= @distinct-tested 0)
      {:modality :unknown
       :engine   :non-interference
       :reason   :vacuous-no-distinct-secrets
       :distinct-pairs 0
       :why      "no two distinct secrets were generated (refused vacuous pass)"}

      :else
      (assoc res :engine :non-interference :distinct-pairs @distinct-tested))))
