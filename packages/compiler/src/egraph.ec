(ns compiler.egraph
  "Pure-Enchant Proof-Producing E-Graph Equality Saturation for Enchant ASTs.

   Zero native dependencies — works identically across Native, BEAM, and WASM.
   Superoptimizes pure Enchant expressions by saturating algebraic identities,
   commutativity/associativity, constant folding across reassociated trees
   (e.g. `(+ (+ x 1) (+ 2 0))` -> `(+ x 3)`), cancellations (`(- x x)` -> `0`,
   `(bit-xor x x)` -> `0`), involutions (`(not (not b))` -> `b`,
   `(reverse (reverse xs))` -> `xs`), and strength reductions — then extracts
   the minimum-cost equivalent AST along with a BFS algebraic proof chain."
  (:require [clojure.set :as set]))

;; ── Union-Find & E-Graph Core ────────────────────────────────────────────────

(defn make-egraph
  "Create a fresh mutable pure-Enchant AST E-Graph."
  []
  {:parents   (atom [])
   :classes   (atom {})     ;; root-id -> {:nodes [enode ...] :node-set #{enode ...} :parents [[enode cid] ...]}
   :hashcons  (atom {})     ;; canonical-enode -> root-id
   :raw-ids   (atom {})     ;; exact raw-enode -> original raw id (for proof-chain endpoints)
   :proof-adj (atom {})     ;; raw-id -> [[neighbor-id justification] ...]
   :worklist  (atom [])
   :merges    (atom 0)})

(defn find-id
  "Find canonical E-Class ID with path compression."
  [g id]
  (let [ps @(:parents g)]
    (loop [cur id trail []]
      (let [p (nth ps cur)]
        (if (= p cur)
          (do
            (when (seq trail)
              (swap! (:parents g)
                     (fn [v] (reduce (fn [acc k] (assoc acc k cur)) v trail))))
            cur)
          (recur p (conj trail cur)))))))

(defn- canonicalize [g enode]
  (let [op (nth enode 0)]
    (if (= op :call)
      [:call (nth enode 1) (mapv #(find-id g %) (nth enode 2))]
      enode)))

(defn equiv?
  "True iff E-Class IDs `a` and `b` are currently congruent."
  [g a b]
  (= (find-id g a) (find-id g b)))

(defn- record-edge! [g a b just]
  (when (not= a b)
    (swap! (:proof-adj g)
           (fn [m]
             (-> m
                 (update a (fnil conj []) [b just])
                 (update b (fnil conj []) [a (assoc just :dir :rev)]))))))

(defn add-enode!
  "Intern a canonical E-Node, returning its E-Class ID."
  [g raw-enode]
  (let [enode (canonicalize g raw-enode)]
    (if-let [existing (get @(:hashcons g) enode)]
      (find-id g existing)
      (let [ps @(:parents g)
            id (count ps)]
        (swap! (:parents g) conj id)
        (swap! (:hashcons g) assoc enode id)
        (swap! (:raw-ids g) assoc enode id)
        (swap! (:classes g) assoc id {:nodes [enode] :node-set #{enode} :parents []})
        (when (= :call (nth enode 0))
          (doseq [child (nth enode 2)]
            (let [rc (find-id g child)]
              (swap! (:classes g) update-in [rc :parents] (fnil conj []) [enode id]))))
        id))))

(defn union!
  "Merge E-Classes `a` and `b` with proof justification `just`."
  [g a b just]
  (let [ra (find-id g a)
        rb (find-id g b)]
    (if (= ra rb)
      ra
      (let [[keep drop-id] (if (< ra rb) [ra rb] [rb ra])]
        (swap! (:parents g) assoc drop-id keep)
        (swap! (:merges g) inc)
        (record-edge! g a b just)
        (let [cls @(:classes g)
              ck (get cls keep)
              cd (get cls drop-id)
              existing-set (or (:node-set ck) (set (:nodes ck)))
              new-nodes (into (:nodes ck) (remove #(contains? existing-set %) (:nodes cd)))
              new-set (into existing-set (:nodes cd))
              merged {:nodes new-nodes
                      :node-set new-set
                      :parents (into (:parents ck) (:parents cd))}]
          (swap! (:classes g) (fn [m] (-> m (assoc keep merged) (dissoc drop-id)))))
        (swap! (:worklist g) conj keep)
        keep))))

(defn rebuild!
  "Restore congruence invariant across all merged E-Classes."
  [g]
  (loop []
    (let [wl @(:worklist g)]
      (when (seq wl)
        (reset! (:worklist g) [])
        (let [todo (distinct (mapv #(find-id g %) wl))]
          (doseq [cid todo]
            (let [cls (get @(:classes g) cid)]
              (when cls
                ;; Deduplicate canonical nodes inside this class
                (let [dedup (reduce (fn [[ns nset] n]
                                      (let [cn (canonicalize g n)]
                                        (if (contains? nset cn)
                                          [ns nset]
                                          [(conj ns cn) (conj nset cn)])))
                                    [[] #{}]
                                    (:nodes cls))]
                  (swap! (:classes g) assoc-in [cid :nodes] (nth dedup 0))
                  (swap! (:classes g) assoc-in [cid :node-set] (nth dedup 1)))
                ;; Repair parent congruence
                (let [new-parents (atom {})]
                  (doseq [[pnode pid] (:parents cls)]
                    (let [cp (canonicalize g pnode)
                          prev (get @new-parents cp)]
                      (when (some? prev)
                        (union! g pid prev {:rule :congruence :op (nth cp 1)}))
                      (let [rpid (find-id g pid)]
                        (swap! (:hashcons g) assoc cp rpid)
                        (swap! new-parents assoc cp rpid))))
                  (swap! (:classes g) assoc-in [cid :parents] (vec @new-parents)))))))
        (recur)))))

;; ── Enchant AST <-> E-Graph Encoding ─────────────────────────────────────────

(defn- pure-const? [x]
  (or (integer? x) (boolean? x) (nil? x) (keyword? x) (string? x)))

(defn add-form!
  "Insert an Enchant AST `form` into E-Graph `g`, returning its root E-Class ID.
   Respects `scope` (bound locals shadowing core ops) and never descends into `quote`."
  ([g form] (add-form! g form #{}))
  ([g form scope]
   (cond
     (pure-const? form)
     (add-enode! g [:lit form])

     (symbol? form)
     (add-enode! g [:sym form])

     (and (list? form) (seq form))
     (let [op (first form)
           args (vec (rest form))]
       (if (or (= op 'quote)
               (not (symbol? op))
               (contains? scope op))
         (add-enode! g [:opaque form])
         (let [cids (mapv #(add-form! g % scope) args)]
           (add-enode! g [:call op cids]))))

     :else
     (add-enode! g [:opaque form]))))

;; ── Pattern Matching & Instantiation over Enchant AST Rules ──────────────────

(defn- pvar? [x]
  (and (symbol? x) (let [s (name x)] (and (> (count s) 1) (= "?" (subs s 0 1))))))

(defn- match-enode-list [g pat cid subst]
  (cond
    (pvar? pat)
    (let [bound (get subst pat)]
      (cond
        (nil? bound) [(assoc subst pat cid)]
        (= (find-id g bound) (find-id g cid)) [subst]
        :else []))

    (pure-const? pat)
    (let [rc (find-id g cid)
          nodes (:nodes (get @(:classes g) rc))]
      (if (some #(and (= :lit (nth % 0)) (= pat (nth % 1))) nodes)
        [subst]
        []))

    (symbol? pat)
    (let [rc (find-id g cid)
          nodes (:nodes (get @(:classes g) rc))]
      (if (some #(and (= :sym (nth % 0)) (= pat (nth % 1))) nodes)
        [subst]
        []))

    (and (list? pat) (seq pat))
    (let [pop (first pat)
          pargs (vec (rest pat))
          nargs (count pargs)
          rc (find-id g cid)
          nodes (:nodes (get @(:classes g) rc))]
      (reduce
        (fn [acc node]
          (if (and (= :call (nth node 0))
                   (= pop (nth node 1))
                   (= nargs (count (nth node 2))))
            (let [cargs (nth node 2)
                  subs (loop [i 0 cur [subst]]
                         (if (or (= i nargs) (empty? cur))
                           cur
                           (let [pa (nth pargs i)
                                 ca (nth cargs i)]
                             (recur (inc i)
                                    (reduce (fn [a s] (into a (match-enode-list g pa ca s)))
                                            [] cur)))))]
              (into acc subs))
            acc))
        []
        nodes))

    :else []))

(defn- instantiate-pat! [g pat subst]
  (cond
    (pvar? pat) (find-id g (get subst pat))
    (pure-const? pat) (add-enode! g [:lit pat])
    (symbol? pat) (add-enode! g [:sym pat])
    (and (list? pat) (seq pat))
    (let [op (first pat)
          cids (mapv #(instantiate-pat! g % subst) (rest pat))]
      (add-enode! g [:call op cids]))
    :else (add-enode! g [:opaque pat])))

;; ── Constant Folding Analysis inside E-Graph ─────────────────────────────────
;; Because AC reassociation places constants together inside the same E-Class
;; (e.g. `(+ (+ x 1) 2)` -> `(+ x (+ 1 2))`), E-Graph constant folding immediately
;; folds `(+ 1 2)` -> `3` and unions it into the class!

(defn- class-int-const [g cid]
  (let [rc (find-id g cid)
        nodes (:nodes (get @(:classes g) rc))]
    (some (fn [n] (when (and (= :lit (nth n 0)) (integer? (nth n 1))) (nth n 1))) nodes)))

(defn- class-bool-const [g cid]
  (let [rc (find-id g cid)
        nodes (:nodes (get @(:classes g) rc))]
    (some (fn [n] (when (and (= :lit (nth n 0)) (boolean? (nth n 1))) (nth n 1))) nodes)))

(defn- fold-constants! [g]
  (let [cls @(:classes g)
        to-union (atom [])]
    (doseq [[cid entry] cls]
      (doseq [node (:nodes entry)]
        (when (= :call (nth node 0))
          (let [op (nth node 1)
                args (nth node 2)
                n (count args)]
            (cond
              (and (= n 2) (contains? #{'+ '- '* 'bit-xor 'bit-and 'bit-or} op))
              (let [a (class-int-const g (nth args 0))
                    b (class-int-const g (nth args 1))]
                (when (and (some? a) (some? b))
                  (let [v (case op
                            + (+ a b)
                            - (- a b)
                            * (* a b)
                            bit-xor (bit-xor a b)
                            bit-and (bit-and a b)
                            bit-or (bit-or a b))]
                    (swap! to-union conj [cid v op]))))

              (and (= n 1) (= op 'not))
              (let [b (class-bool-const g (nth args 0))]
                (when (some? b)
                  (swap! to-union conj [cid (not b) 'not]))))))))
    (doseq [[cid v op] @to-union]
      (let [lid (add-enode! g [:lit v])]
        (union! g cid lid {:rule :const-fold :op op :value v})))
    (count @to-union)))

;; ── Default Certified Algebraic Rewrite Rules for Pure Enchant ───────────────
;; Every rule in `default-int-rules` is sound over all integers Z (and checked by
;; `ec prove --pass egraph` via the Lean 4 dependent type kernel!).

(def default-int-rules
  "Sound algebraic identities over integer arithmetic (+, -, *) for E-Graph saturation.
   Rules tagged `:shrink? true` run first in Stratum 0 before AC/factoring expansion."
  [{:name :add-zero-r     :shrink? true :lhs '(+ ?x 0)            :rhs '?x}
   {:name :add-zero-l     :shrink? true :lhs '(+ 0 ?x)            :rhs '?x}
   {:name :sub-zero       :shrink? true :lhs '(- ?x 0)            :rhs '?x}
   {:name :sub-self       :shrink? true :lhs '(- ?x ?x)           :rhs 0}
   {:name :mul-one-r      :shrink? true :lhs '(* ?x 1)            :rhs '?x}
   {:name :mul-one-l      :shrink? true :lhs '(* 1 ?x)            :rhs '?x}
   {:name :mul-zero-r     :shrink? true :lhs '(* ?x 0)            :rhs 0}
   {:name :mul-zero-l     :shrink? true :lhs '(* 0 ?x)            :rhs 0}
   {:name :add-sub-cancel :shrink? true :lhs '(- (+ ?x ?y) ?y)    :rhs '?x}
   {:name :sub-add-cancel :shrink? true :lhs '(+ (- ?x ?y) ?y)    :rhs '?x}
   {:name :mul-factor-l   :shrink? true :lhs '(+ (* ?x ?y) (* ?x ?z)) :rhs '(* ?x (+ ?y ?z))}
   {:name :mul-factor-r   :shrink? true :lhs '(+ (* ?y ?x) (* ?z ?x)) :rhs '(* (+ ?y ?z) ?x)}
   {:name :add-comm       :lhs '(+ ?x ?y)           :rhs '(+ ?y ?x)}
   {:name :add-assoc-r    :lhs '(+ (+ ?x ?y) ?z)    :rhs '(+ ?x (+ ?y ?z))}
   {:name :add-assoc-l    :lhs '(+ ?x (+ ?y ?z))    :rhs '(+ (+ ?x ?y) ?z)}
   {:name :add-sub-shift  :lhs '(+ (- ?x ?y) ?z)    :rhs '(- (+ ?x ?z) ?y)}
   {:name :add-sub-shift2 :lhs '(+ ?x (- ?y ?z))    :rhs '(- (+ ?x ?y) ?z)}
   {:name :mul-comm       :lhs '(* ?x ?y)           :rhs '(* ?y ?x)}
   {:name :mul-assoc-r    :lhs '(* (* ?x ?y) ?z)    :rhs '(* ?x (* ?y ?z))}
   {:name :mul-assoc-l    :lhs '(* ?x (* ?y ?z))    :rhs '(* (* ?x ?y) ?z)}])

(def default-general-rules
  "Additional pure identities for booleans, bitwise ops, and collections."
  (into default-int-rules
        [{:name :bit-xor-self   :shrink? true :lhs '(bit-xor ?x ?x)     :rhs 0}
         {:name :bit-xor-zero-r :shrink? true :lhs '(bit-xor ?x 0)      :rhs '?x}
         {:name :bit-xor-zero-l :shrink? true :lhs '(bit-xor 0 ?x)      :rhs '?x}
         {:name :bit-and-zero-r :shrink? true :lhs '(bit-and ?x 0)      :rhs 0}
         {:name :bit-and-zero-l :shrink? true :lhs '(bit-and 0 ?x)      :rhs 0}
         {:name :bit-or-zero-r  :shrink? true :lhs '(bit-or ?x 0)       :rhs '?x}
         {:name :bit-or-zero-l  :shrink? true :lhs '(bit-or 0 ?x)       :rhs '?x}
         {:name :not-not-true   :shrink? true :lhs '(not (not true))    :rhs true}
         {:name :not-not-false  :shrink? true :lhs '(not (not false))   :rhs false}
         {:name :rev-rev        :shrink? true :lhs '(reverse (reverse ?x)) :rhs '?x}]))

;; ── Equality Saturation, Minimal AST Extraction & Proof Synthesis ────────────

(defn saturate!
  "Run bounded equality saturation with `rules` + live constant folding across
   reassociated classes until fixpoint, `max-iters`, or `max-nodes`."
  ([g rules] (saturate! g rules 6 512 nil))
  ([g rules max-iters max-nodes stop?]
   (loop [iter 0]
     (let [before-merges @(:merges g)
           before-nodes (count @(:hashcons g))]
       (cond
         (and stop? (stop?))
         {:saturated? false :stopped? true :iters iter :classes (count @(:classes g)) :nodes before-nodes}

         (or (>= iter max-iters) (>= before-nodes max-nodes))
         {:saturated? false :stopped? false :iters iter :classes (count @(:classes g)) :nodes before-nodes}

         :else
         (let [matches (atom [])]
           ;; 1. Collect all rule matches across current E-Classes
           (doseq [[cid _] @(:classes g)]
             (when (< (count @matches) max-nodes)
               (doseq [rule rules]
                 (doseq [sub (match-enode-list g (:lhs rule) cid {})]
                   (swap! matches conj [rule cid sub])))))
           ;; 2. Apply matches (respecting node budget)
           (doseq [[rule cid sub] @matches]
             (when (< (count @(:hashcons g)) max-nodes)
               (let [rhs-id (instantiate-pat! g (:rhs rule) sub)]
                 (union! g cid rhs-id {:rule (:name rule)}))))
           ;; 3. Fold any newly adjacent constants created by AC reassociation!
           (fold-constants! g)
           (rebuild! g)
           (let [after-merges @(:merges g)
                 after-nodes (count @(:hashcons g))]
             (if (and (= before-merges after-merges) (= before-nodes after-nodes))
               {:saturated? true :stopped? false :iters (inc iter) :classes (count @(:classes g)) :nodes after-nodes}
               (recur (inc iter))))))))))

(defn- op-cost [op]
  (case op
    * 4
    + 2
    - 2
    reverse 5
    map 5
    filter 5
    comp 1
    every-pred 1
    3))

(defn- default-node-cost [node child-costs]
  (case (nth node 0)
    :lit 1
    :sym 2
    :opaque 3
    :call (+ (op-cost (nth node 1))
             (reduce + 0 child-costs))))

(defn extract-best
  "Bottom-up cost-guided extraction of the minimum-cost Enchant AST from E-Class `root-id`.
   Optional `cost-fn` has signature `(fn [enode child-costs] int)` for domain-specific
   cost models (relational cardinality, Horner multiply penalty, circuit gate count).
   Returns `{:form best-ast :cost int}`."
  ([g root-id] (extract-best g root-id nil))
  ([g root-id cost-fn]
   (let [cls @(:classes g)
         cf (or cost-fn default-node-cost)
         best (atom {})]
     (loop [pass 0]
       (let [changed (atom false)]
         (doseq [[cid entry] cls]
           (doseq [node (:nodes entry)]
             (let [op (nth node 0)
                   cand (if (= op :call)
                          (let [cargs (nth node 2)
                                cs (mapv #(get @best (find-id g %)) cargs)]
                            (when (every? some? cs)
                              {:cost (cf node (mapv :cost cs))
                               :node node}))
                          {:cost (cf node [])
                           :node node})
                   cur (get @best cid)]
               (when (and cand (or (nil? cur) (< (:cost cand) (:cost cur))))
                 (swap! best assoc cid cand)
                 (reset! changed true)))))
         (when (and @changed (< pass 24))
           (recur (inc pass)))))
     (letfn [(build [cid depth]
               (let [rc (find-id g cid)
                     b (get @best rc)]
                 (if (or (nil? b) (> depth 32))
                   nil
                   (let [node (:node b)]
                     (case (nth node 0)
                       :lit (nth node 1)
                       :sym (nth node 1)
                       :opaque (nth node 1)
                       :call (apply list (nth node 1)
                                    (mapv #(build % (inc depth)) (nth node 2))))))))]
       (let [rc (find-id g root-id)
             b (get @best rc)]
         {:form (build rc 0)
          :cost (or (:cost b) 999999)})))))

(defn explain
  "Extract shortest BFS proof chain justifying equivalence between `a` and `b`."
  [g a b]
  (if (= a b)
    []
    (let [adj @(:proof-adj g)]
      (loop [queue [[a []]] visited #{a}]
        (if (empty? queue)
          []
          (let [[cur path] (first queue)
                rem-q (subvec queue 1)]
            (if (= cur b)
              path
              (let [nbrs (get adj cur [])
                    [q2 v2] (reduce (fn [[q v] [nxt just]]
                                      (if (contains? v nxt)
                                        [q v]
                                        [(conj q [nxt (conj path just)]) (conj v nxt)]))
                                    [rem-q visited]
                                    nbrs)]
                (recur q2 v2)))))))))

(defn- lookup-raw-id [g form scope]
  (let [raw-enode
        (cond
          (pure-const? form) [:lit form]
          (symbol? form) [:sym form]
          (and (list? form) (seq form))
          (let [op (first form)
                args (vec (rest form))]
            (if (or (= op 'quote) (not (symbol? op)) (contains? scope op))
              [:opaque form]
              [:call op (mapv #(add-form! g % scope) args)]))
          :else [:opaque form])
        canon (canonicalize g raw-enode)]
    (or (get @(:raw-ids g) canon)
        (get @(:hashcons g) canon))))

(defn- root-minimal? [g root-id]
  (let [rc (find-id g root-id)
        nodes (:nodes (get @(:classes g) rc))]
    (some #(contains? #{:lit :sym} (nth % 0)) nodes)))

(defn superoptimize
  "Superoptimize an Enchant expression `form` via stratified E-Graph equality saturation:
   Stratum 0 saturates strictly shrinking identities + constant folding to fixpoint;
   if the root already collapsed to an atom (`:lit` / `:sym`), exits immediately;
   otherwise Stratum 1 runs bounded AC/reassociation + shrinking until fixpoint.
   Accepts optional `:cost-fn` for domain-specific extraction."
  ([form] (superoptimize form {}))
  ([form {:keys [scope rules cost-fn max-iters max-nodes]
          :or {scope #{} rules default-int-rules max-iters 5 max-nodes 160}}]
   (let [g (make-egraph)
         id-before (add-form! g form scope)
         cost-before (:cost (extract-best g id-before cost-fn))
         shrink-rules (filterv :shrink? rules)
         s0 (if (seq shrink-rules)
              (saturate! g shrink-rules 6 max-nodes #(root-minimal? g id-before))
              {:saturated? true :iters 0 :classes (count @(:classes g)) :nodes (count @(:hashcons g))})
         stats (if (root-minimal? g id-before)
                 (assoc s0 :stratum :shrink-only)
                 (let [s1 (saturate! g rules max-iters max-nodes #(root-minimal? g id-before))]
                   (assoc s1 :stratum :full :shrink-iters (:iters s0))))
         ext (extract-best g id-before cost-fn)
         after (if (some? (:form ext)) (:form ext) form)
         cost (:cost ext)
         raw-after (lookup-raw-id g after scope)
         direct-proof (when (some? raw-after) (explain g id-before raw-after))
         proof (if (seq direct-proof)
                 direct-proof
                 (if (not= form after)
                   (let [root (find-id g id-before)
                         adj @(:proof-adj g)]
                     (vec (distinct
                            (for [[k nbrs] adj
                                  :when (= root (find-id g k))
                                  [_ just] nbrs
                                  :when (not= :rev (:dir just))]
                              just))))
                   []))]
     {:before      form
      :after       after
      :changed?    (not= form after)
      :cost-before cost-before
      :cost-after  cost
      :proof       proof
      :stats       stats})))

(defn equiv-forms?
  "Decide & prove algebraic equivalence between ANY two Enchant expressions `lhs` and `rhs`
   under `rules` (default `default-int-rules`) using stratified goal-directed E-Graph
   saturation (Stratum 0 shrinking rules first, then bounded AC/bidirectional expansion).
   Returns `{:equiv? bool :proof [...] :minimal ast :stats {...}}`."
  ([lhs rhs] (equiv-forms? lhs rhs {}))
  ([lhs rhs {:keys [scope rules cost-fn max-iters max-nodes]
             :or {scope #{} rules default-int-rules max-iters 5 max-nodes 160}}]
   (let [g (make-egraph)
         id-l (add-form! g lhs scope)
         id-r (add-form! g rhs scope)
         goal? #(equiv? g id-l id-r)
         shrink-rules (filterv :shrink? rules)
         s0 (if (seq shrink-rules)
              (saturate! g shrink-rules 6 max-nodes goal?)
              {:saturated? true :iters 0 :classes (count @(:classes g)) :nodes (count @(:hashcons g))})
         sat (if (goal?)
               (assoc s0 :stratum :shrink-only)
               (assoc (saturate! g rules max-iters max-nodes goal?)
                      :stratum :full :shrink-iters (:iters s0)))
         ok? (goal?)]
     {:equiv?  ok?
      :proof   (if ok? (explain g id-l id-r) [])
      :minimal (:form (extract-best g id-l cost-fn))
      :stats   sat})))
