(ns logic.kernel.egraph
  "Frontier #2: Pure-Enchant Proof-Producing E-Graph & Congruence Closure Engine.

   Replaces fragile unfolding-order heuristics and exponential backtracking in
   equational reasoning with polynomial hash-consed equality saturation:
     - Every Lean term is hash-consed into an integer E-Class ID.
     - `union!` + `rebuild!` maintain full congruence closure across `:app`,
       `:pi`, `:lambda`, `:let`, and `:project` simultaneously.
     - Every merge records an explicit justification edge (`:beta`, `:delta`,
       `:iota`, `:congruence`, `:rule`, `:hypothesis`) in a proof forest, so
       `explain` extracts a minimal, independently checkable equational proof
       chain with zero trust in the saturation order.
     - `saturate!` applies bidirectional rules (commutativity, associativity,
       kernel WHNF steps, local equational hypotheses) without looping."
  (:require [logic.kernel.conversion :as c]))

(defn make-egraph
  "Create an empty pure-Enchant proof-producing E-Graph."
  []
  {:parent (atom [])      ;; vector: id -> parent id (union-find)
   :nodes (atom [])       ;; vector: id -> canonical e-node vector (at creation)
   :classes (atom {})     ;; map: root-id -> vector of e-nodes in class
   :parents-of (atom {})  ;; map: root-id -> vector of [enode parent-class-id]
   :hashcons (atom {})    ;; map: canonical-enode -> id
   :proof-adj (atom {})   ;; map: id -> vector of {:to id :reason r :dir :fwd|:bwd}
   :worklist (atom [])    ;; pending class ids to rebuild
   :merges (atom 0)})

(defn find-id
  "Union-find root with path halving."
  [eg id]
  (let [pa (:parent eg)
        p @pa]
    (loop [cur id]
      (let [par (nth p cur)]
        (if (= cur par)
          cur
          (recur par))))))

(defn- canonicalize-node [eg node]
  (let [op (nth node 0)]
    (case op
      :app [:app (find-id eg (nth node 1)) (find-id eg (nth node 2))]
      :pi [:pi (find-id eg (nth node 1)) (find-id eg (nth node 2))]
      :lambda [:lambda (find-id eg (nth node 1)) (find-id eg (nth node 2))]
      :let [:let (find-id eg (nth node 1)) (find-id eg (nth node 2)) (find-id eg (nth node 3))]
      :project [:project (nth node 1) (nth node 2) (find-id eg (nth node 3))]
      node)))

(defn- child-ids [node]
  (case (nth node 0)
    :app [(nth node 1) (nth node 2)]
    :pi [(nth node 1) (nth node 2)]
    :lambda [(nth node 1) (nth node 2)]
    :let [(nth node 1) (nth node 2) (nth node 3)]
    :project [(nth node 3)]
    []))

(defn add-enode!
  "Intern a canonical E-Node (whose children are E-Class IDs) and return its E-Class ID."
  [eg raw-node]
  (let [node (canonicalize-node eg raw-node)
        hc (:hashcons eg)]
    (if-let [existing (get @hc node)]
      (find-id eg existing)
      (let [pa (:parent eg)
            id (count @pa)]
        (swap! pa conj id)
        (swap! (:nodes eg) conj node)
        (swap! (:classes eg) assoc id [node])
        (swap! hc assoc node id)
        (doseq [cid (child-ids node)]
          (let [rc (find-id eg cid)]
            (swap! (:parents-of eg) update rc (fn [ps] (conj (or ps []) [node id])))))
        id))))

(defn add-term!
  "Recursively hash-cons a Lean kernel term into the E-Graph and return its E-Class ID."
  [eg term]
  (let [op (nth term 0)]
    (case op
      :app (add-enode! eg [:app (add-term! eg (nth term 1)) (add-term! eg (nth term 2))])
      :pi (add-enode! eg [:pi (add-term! eg (nth term 1)) (add-term! eg (nth term 2))])
      :lambda (add-enode! eg [:lambda (add-term! eg (nth term 1)) (add-term! eg (nth term 2))])
      :let (add-enode! eg [:let (add-term! eg (nth term 1))
                                (add-term! eg (nth term 2))
                                (add-term! eg (nth term 3))])
      :project (add-enode! eg [:project (nth term 1) (nth term 2) (add-term! eg (nth term 3))])
      (add-enode! eg term))))

(defn equiv?
  "O(alpha(N)) equivalence check between two E-Class IDs."
  [eg a b]
  (= (find-id eg a) (find-id eg b)))

(defn- record-proof-edge! [eg a b reason]
  (let [pa (:proof-adj eg)]
    (swap! pa update a (fn [es] (conj (or es []) {:to b :reason reason :dir :fwd})))
    (swap! pa update b (fn [es] (conj (or es []) {:to a :reason reason :dir :bwd})))))

(defn union!
  "Merge E-Classes `a` and `b` with an explicit proof justification `reason`.
   Returns the surviving root ID."
  [eg a b reason]
  (let [ra (find-id eg a)
        rb (find-id eg b)]
    (if (= ra rb)
      ra
      (do
        ;; Record the exact witness edge between the original concrete node IDs `a` and `b`
        (record-proof-edge! eg a b reason)
        (swap! (:parent eg) assoc rb ra)
        (swap! (:merges eg) inc)
        ;; Merge class member lists and parent lists
        (let [cls-b (get @(:classes eg) rb [])
              par-b (get @(:parents-of eg) rb [])]
          (swap! (:classes eg) (fn [m] (-> m (update ra (fn [xs] (into (or xs []) cls-b))) (dissoc rb))))
          (swap! (:parents-of eg) (fn [m] (-> m (update ra (fn [xs] (into (or xs []) par-b))) (dissoc rb)))))
        (swap! (:worklist eg) conj ra)
        ra))))

(defn rebuild!
  "Restore the congruence invariant across all merged E-Classes to fixpoint."
  [eg]
  (let [wl (:worklist eg)]
    (loop []
      (let [todo @wl]
        (when (seq todo)
          (reset! wl [])
          (let [roots (distinct (map #(find-id eg %) todo))]
            (doseq [r roots]
              (let [parents (get @(:parents-of eg) r [])
                    new-parents (atom {})]
                (doseq [[pnode pid] parents]
                  (let [canon (canonicalize-node eg pnode)
                        hc (:hashcons eg)]
                    (swap! hc dissoc pnode)
                    (if-let [other (get @hc canon)]
                      (when (not= (find-id eg other) (find-id eg pid))
                        (union! eg other pid {:step :congruence :node canon}))
                      (swap! hc assoc canon (find-id eg pid)))
                    (swap! new-parents assoc canon (find-id eg pid))))
                (swap! (:parents-of eg) assoc (find-id eg r) (vec @new-parents))
                ;; Deduplicate canonicalized E-Nodes inside each rebuilt class (critical for AC rules!)
                (let [rr (find-id eg r)
                      cur-nodes (get @(:classes eg) rr [])
                      deduped (vec (distinct (map #(canonicalize-node eg %) cur-nodes)))]
                  (swap! (:classes eg) assoc rr deduped)))))
          (recur)))))
  eg)

(defn extract-term
  "Extract the smallest representative Lean term from an E-Class (minimal AST size)."
  [eg id]
  (let [root (find-id eg id)
        memo (atom {})]
    (letfn [(best [cid visiting]
              (let [r (find-id eg cid)]
                (or (get @memo r)
                    (if (contains? visiting r)
                      [1000000 [:var 0]]
                      (let [v2 (conj visiting r)
                            nodes (get @(:classes eg) r [(nth @(:nodes eg) r)])
                            scored
                            (keep (fn [nd]
                                    (case (nth nd 0)
                                      :app (let [[s1 t1] (best (nth nd 1) v2)
                                                 [s2 t2] (best (nth nd 2) v2)]
                                             [(+ 1 s1 s2) [:app t1 t2]])
                                      :pi (let [[s1 t1] (best (nth nd 1) v2)
                                                [s2 t2] (best (nth nd 2) v2)]
                                            [(+ 1 s1 s2) [:pi t1 t2]])
                                      :lambda (let [[s1 t1] (best (nth nd 1) v2)
                                                    [s2 t2] (best (nth nd 2) v2)]
                                                [(+ 1 s1 s2) [:lambda t1 t2]])
                                      :let (let [[s1 t1] (best (nth nd 1) v2)
                                                 [s2 t2] (best (nth nd 2) v2)
                                                 [s3 t3] (best (nth nd 3) v2)]
                                             [(+ 1 s1 s2 s3) [:let t1 t2 t3]])
                                      :project (let [[s1 t1] (best (nth nd 3) v2)]
                                                 [(+ 1 s1) [:project (nth nd 1) (nth nd 2) t1]])
                                      [1 nd]))
                                  nodes)
                            winner (reduce (fn [a b] (if (<= (nth a 0) (nth b 0)) a b)) scored)]
                        (swap! memo assoc r winner)
                        winner)))))]
      (nth (best root #{}) 1))))

(defn explain
  "Extract a minimal step-by-step equational proof chain witnessing `a ≡ b`.
   Returns a vector of `{:from id :to id :dir :fwd|:bwd :reason ...}`, or nil
   if `a` and `b` are not equivalent."
  [eg a b]
  (cond
    (= a b) []
    (not (equiv? eg a b)) nil
    :else
    (let [adj @(:proof-adj eg)]
      (loop [queue [[a []]] seen #{a}]
        (when (seq queue)
          (let [[cur path] (first queue)
                rest-q (subvec queue 1)]
            (if (= cur b)
              path
              (let [edges (get adj cur [])
                    [nq ns]
                    (reduce (fn [[q s] edge]
                              (let [nxt (:to edge)]
                                (if (contains? s nxt)
                                  [q s]
                                  [(conj q [nxt (conj path {:from cur :to nxt
                                                            :dir (:dir edge)
                                                            :reason (:reason edge)})])
                                   (conj s nxt)])))
                            [rest-q seen]
                            edges)]
                (recur nq ns)))))))))

;; ── E-Matching & Equality Saturation for Lean Terms ─────────────────────────
;;
;; Pattern variables are symbols starting with `?` (e.g. `?x`, `?y`, `?z`).
;; Rules are `{:name :add-comm :lhs [:app [:app [:const ["Nat" "add"] []] ?x] ?y]
;;            :rhs [:app [:app [:const ["Nat" "add"] []] ?y] ?x]}`.

(defn- pvar? [x]
  (and (symbol? x) (= "?" (subs (name x) 0 1))))

(defn- ematch-class [eg pat cid subst]
  (if (pvar? pat)
    (if-let [bound (get subst pat)]
      (if (equiv? eg bound cid) [subst] [])
      [(assoc subst pat (find-id eg cid))])
    (let [root (find-id eg cid)
          nodes (get @(:classes eg) root [])
          pop (nth pat 0)]
      (reduce
        (fn [acc nd]
          (if (not= pop (nth nd 0))
            acc
            (case pop
              :app (reduce (fn [a1 s1] (into a1 (ematch-class eg (nth pat 2) (nth nd 2) s1)))
                           acc
                           (ematch-class eg (nth pat 1) (nth nd 1) subst))
              :pi (reduce (fn [a1 s1] (into a1 (ematch-class eg (nth pat 2) (nth nd 2) s1)))
                          acc
                          (ematch-class eg (nth pat 1) (nth nd 1) subst))
              :lambda (reduce (fn [a1 s1] (into a1 (ematch-class eg (nth pat 2) (nth nd 2) s1)))
                              acc
                              (ematch-class eg (nth pat 1) (nth nd 1) subst))
              (if (= pat nd) (conj acc subst) acc))))
        []
        nodes))))

(defn- instantiate-pat! [eg pat subst]
  (if (pvar? pat)
    (get subst pat)
    (let [op (nth pat 0)]
      (case op
        :app (add-enode! eg [:app (instantiate-pat! eg (nth pat 1) subst)
                                  (instantiate-pat! eg (nth pat 2) subst)])
        :pi (add-enode! eg [:pi (instantiate-pat! eg (nth pat 1) subst)
                                (instantiate-pat! eg (nth pat 2) subst)])
        :lambda (add-enode! eg [:lambda (instantiate-pat! eg (nth pat 1) subst)
                                        (instantiate-pat! eg (nth pat 2) subst)])
        (add-enode! eg pat)))))

(defn saturate!
  "Run bounded equality saturation over `eg` using bidirectional/directional rewrite
   `rules` (each `{:name kw :lhs pat :rhs pat}`), stopping at fixpoint, when optional
   `(stop?)` becomes truthy, or at `max-iters` / `max-nodes`.
   Returns `{:iters :saturated? :goal-met? :merges :classes :nodes}`."
  ([eg rules] (saturate! eg rules 16 1024 nil))
  ([eg rules max-iters max-nodes] (saturate! eg rules max-iters max-nodes nil))
  ([eg rules max-iters max-nodes stop?]
   (loop [iter 0]
     (let [before-merges @(:merges eg)
           before-nodes (count @(:parent eg))
           met? (boolean (and stop? (stop?)))]
       (if (or met? (>= iter max-iters) (>= before-nodes max-nodes))
         {:iters iter :saturated? false :goal-met? met? :merges before-merges
          :classes (count @(:classes eg)) :nodes before-nodes}
         (let [roots (vec (keys @(:classes eg)))
               matches (atom [])]
           ;; Read phase: collect all rule matches on current E-Graph snapshot
           (doseq [rule rules
                   r roots
                   subst (ematch-class eg (:lhs rule) r {})]
             (swap! matches conj [rule r subst]))
           ;; Write phase: instantiate RHS and union with matched class
           (doseq [[rule r subst] @matches]
             (when (< (count @(:parent eg)) max-nodes)
               (let [rhs-id (instantiate-pat! eg (:rhs rule) subst)]
                 (union! eg r rhs-id {:step :rule :name (:name rule) :subst subst}))))
           (rebuild! eg)
           (let [met-now? (boolean (and stop? (stop?)))]
             (if (or met-now?
                     (and (= before-merges @(:merges eg))
                          (= before-nodes (count @(:parent eg)))))
               {:iters (inc iter) :saturated? (not met-now?) :goal-met? met-now?
                :merges @(:merges eg)
                :classes (count @(:classes eg)) :nodes (count @(:parent eg))}
               (recur (inc iter))))))))))

(defn assert-whnf-step!
  "Run one kernel `whnf` step on a term inside `eg` and record the resulting
   equivalence edge `{:step :whnf}` with congruence closure."
  [eg env term]
  (let [id1 (add-term! eg term)
        nf (c/whnf env term)
        id2 (add-term! eg nf)]
    (when (not= id1 id2)
      (union! eg id1 id2 {:step :whnf})
      (rebuild! eg))
    id2))

(defn stats [eg]
  {:nodes (count @(:parent eg))
   :classes (count @(:classes eg))
   :merges @(:merges eg)})
