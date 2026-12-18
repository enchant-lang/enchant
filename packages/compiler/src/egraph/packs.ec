(ns compiler.egraph.packs
  "Domain-specific certified algebraic rewrite rule packs & self-routing meta-optimizer
   for `compiler.egraph`.

   Loaded on demand so `compiler.optimize` boots with zero overhead while unlocking:
     - `:collections` Stream/collection fusion (map/filter/reverse/concat)
     - `:tensors`     Linear algebra & tensor fusion (transpose/matmul/scale/add-mat)
     - `:relational`  Relational & Datalog query algebra (predicate pushdown, join AC, annihilation)
     - `:boolean`     Boolean algebra & De Morgan circuit identities
     - `:bitwise`     GF(2) / bitwise ring identities for constant-time crypto circuits
     - `:horner`      Polynomial factoring & Horner-form numerical stabilization
     - `auto-optimize` Self-routing meta-optimizer selecting :trivial / :shrink-only / :full-egraph"
  (:require [clojure.set :as set]
            [compiler.egraph :as eg]))

(def collections-rules
  "Stream and collection fusion identities."
  [{:name :rev-rev       :shrink? true :lhs '(reverse (reverse ?x))           :rhs '?x}
   {:name :concat-nil-r  :shrink? true :lhs '(concat ?x nil)                  :rhs '?x}
   {:name :concat-nil-l  :shrink? true :lhs '(concat nil ?x)                  :rhs '?x}
   {:name :map-fusion    :shrink? true :lhs '(map ?f (map ?g ?xs))            :rhs '(map (comp ?f ?g) ?xs)}
   {:name :filter-fusion :shrink? true :lhs '(filter ?p (filter ?q ?xs))      :rhs '(filter (every-pred ?p ?q) ?xs)}
   {:name :map-id        :shrink? true :lhs '(map identity ?xs)               :rhs '?xs}
   {:name :vec-vec       :shrink? true :lhs '(vec (vec ?xs))                  :rhs '(vec ?xs)}
   {:name :set-set       :shrink? true :lhs '(set (set ?xs))                  :rhs '(set ?xs)}
   {:name :concat-assoc  :lhs '(concat (concat ?a ?b) ?c)                     :rhs '(concat ?a (concat ?b ?c))}])

(def tensors-rules
  "Linear algebra and tensor contraction identities."
  [{:name :trans-trans   :shrink? true :lhs '(transpose (transpose ?A))       :rhs '?A}
   {:name :scale-one     :shrink? true :lhs '(scale 1 ?A)                     :rhs '?A}
   {:name :scale-zero    :shrink? true :lhs '(scale 0 ?A)                     :rhs 'zero-mat}
   {:name :add-zero-r    :shrink? true :lhs '(add-mat ?A zero-mat)            :rhs '?A}
   {:name :add-zero-l    :shrink? true :lhs '(add-mat zero-mat ?A)            :rhs '?A}
   {:name :matmul-id-r   :shrink? true :lhs '(matmul ?A eye-mat)              :rhs '?A}
   {:name :matmul-id-l   :shrink? true :lhs '(matmul eye-mat ?A)              :rhs '?A}
   {:name :matmul-zero-r :shrink? true :lhs '(matmul ?A zero-mat)             :rhs 'zero-mat}
   {:name :matmul-zero-l :shrink? true :lhs '(matmul zero-mat ?A)             :rhs 'zero-mat}
   {:name :scale-fuse    :shrink? true :lhs '(scale ?a (scale ?b ?A))         :rhs '(scale (* ?a ?b) ?A)}
   {:name :trans-matmul  :shrink? true :lhs '(matmul (transpose ?A) (transpose ?B)) :rhs '(transpose (matmul ?B ?A))}
   {:name :matmul-assoc  :lhs '(matmul (matmul ?A ?B) ?C)                     :rhs '(matmul ?A (matmul ?B ?C))}])

(def relational-rules
  "Relational and Datalog query algebra identities (predicate pushdown, join AC, annihilation)."
  [{:name :join-empty-r  :shrink? true :lhs '(join ?A empty-rel)              :rhs 'empty-rel}
   {:name :join-empty-l  :shrink? true :lhs '(join empty-rel ?A)              :rhs 'empty-rel}
   {:name :sel-empty     :shrink? true :lhs '(select ?p empty-rel)            :rhs 'empty-rel}
   {:name :sel-true      :shrink? true :lhs '(select true ?A)                 :rhs '?A}
   {:name :sel-false     :shrink? true :lhs '(select false ?A)                :rhs 'empty-rel}
   {:name :proj-empty    :shrink? true :lhs '(project ?cols empty-rel)        :rhs 'empty-rel}
   {:name :distinct-empty :shrink? true :lhs '(distinct empty-rel)            :rhs 'empty-rel}
   {:name :distinct-idem :shrink? true :lhs '(distinct (distinct ?A))         :rhs '(distinct ?A)}
   {:name :proj-fuse     :shrink? true :lhs '(project ?cols (project ?all ?A)) :rhs '(project ?cols ?A)}
   {:name :sel-merge     :shrink? true :lhs '(select ?p (select ?q ?A))       :rhs '(select (and ?p ?q) ?A)}
   {:name :push-sel-l    :lhs '(select ?p (join ?A ?B))                       :rhs '(join (select ?p ?A) ?B)}
   {:name :push-sel-r    :lhs '(select ?p (join ?A ?B))                       :rhs '(join ?A (select ?p ?B))}
   {:name :join-comm     :lhs '(join ?A ?B)                                   :rhs '(join ?B ?A)}
   {:name :join-assoc-r  :lhs '(join (join ?A ?B) ?C)                         :rhs '(join ?A (join ?B ?C))}
   {:name :join-assoc-l  :lhs '(join ?A (join ?B ?C))                         :rhs '(join (join ?A ?B) ?C)}])

(def boolean-rules
  "Boolean algebra and De Morgan circuit minimization identities."
  [{:name :not-not        :shrink? true :lhs '(not (not ?x))                  :rhs '?x}
   {:name :and-true-r     :shrink? true :lhs '(and ?x true)                   :rhs '?x}
   {:name :and-true-l     :shrink? true :lhs '(and true ?x)                   :rhs '?x}
   {:name :and-false-r    :shrink? true :lhs '(and ?x false)                  :rhs false}
   {:name :and-false-l    :shrink? true :lhs '(and false ?x)                  :rhs false}
   {:name :and-idem       :shrink? true :lhs '(and ?x ?x)                     :rhs '?x}
   {:name :or-false-r     :shrink? true :lhs '(or ?x false)                   :rhs '?x}
   {:name :or-false-l     :shrink? true :lhs '(or false ?x)                   :rhs '?x}
   {:name :or-true-r      :shrink? true :lhs '(or ?x true)                    :rhs true}
   {:name :or-true-l      :shrink? true :lhs '(or true ?x)                    :rhs true}
   {:name :or-idem        :shrink? true :lhs '(or ?x ?x)                      :rhs '?x}
   {:name :absorb-and-or  :shrink? true :lhs '(and ?x (or ?x ?y))             :rhs '?x}
   {:name :absorb-or-and  :shrink? true :lhs '(or ?x (and ?x ?y))             :rhs '?x}
   {:name :demorgan-and   :lhs '(not (and ?x ?y))                             :rhs '(or (not ?x) (not ?y))}
   {:name :demorgan-or    :lhs '(not (or ?x ?y))                              :rhs '(and (not ?x) (not ?y))}
   {:name :demorgan-and-r :lhs '(or (not ?x) (not ?y))                        :rhs '(not (and ?x ?y))}
   {:name :demorgan-or-r  :lhs '(and (not ?x) (not ?y))                       :rhs '(not (or ?x ?y))}
   {:name :and-comm       :lhs '(and ?x ?y)                                   :rhs '(and ?y ?x)}
   {:name :or-comm        :lhs '(or ?x ?y)                                    :rhs '(or ?y ?x)}])

(def bitwise-rules
  "GF(2) / bitwise ring identities for constant-time crypto circuit verification."
  [{:name :xor-self     :shrink? true :lhs '(bit-xor ?x ?x)                   :rhs 0}
   {:name :xor-zero-r   :shrink? true :lhs '(bit-xor ?x 0)                    :rhs '?x}
   {:name :xor-zero-l   :shrink? true :lhs '(bit-xor 0 ?x)                    :rhs '?x}
   {:name :xor-cancel-r :shrink? true :lhs '(bit-xor (bit-xor ?x ?y) ?y)      :rhs '?x}
   {:name :xor-cancel-l :shrink? true :lhs '(bit-xor ?y (bit-xor ?y ?x))      :rhs '?x}
   {:name :and-zero-r   :shrink? true :lhs '(bit-and ?x 0)                    :rhs 0}
   {:name :and-zero-l   :shrink? true :lhs '(bit-and 0 ?x)                    :rhs 0}
   {:name :and-self     :shrink? true :lhs '(bit-and ?x ?x)                   :rhs '?x}
   {:name :or-zero-r    :shrink? true :lhs '(bit-or ?x 0)                     :rhs '?x}
   {:name :or-zero-l    :shrink? true :lhs '(bit-or 0 ?x)                     :rhs '?x}
   {:name :or-self      :shrink? true :lhs '(bit-or ?x ?x)                    :rhs '?x}
   {:name :band-bor-abs :shrink? true :lhs '(bit-and ?x (bit-or ?x ?y))       :rhs '?x}
   {:name :bor-band-abs :shrink? true :lhs '(bit-or ?x (bit-and ?x ?y))       :rhs '?x}
   {:name :xor-comm     :lhs '(bit-xor ?x ?y)                                 :rhs '(bit-xor ?y ?x)}
   {:name :xor-assoc-r  :lhs '(bit-xor (bit-xor ?x ?y) ?z)                    :rhs '(bit-xor ?x (bit-xor ?y ?z))}
   {:name :xor-assoc-l  :lhs '(bit-xor ?x (bit-xor ?y ?z))                    :rhs '(bit-xor (bit-xor ?x ?y) ?z)}
   {:name :band-comm    :lhs '(bit-and ?x ?y)                                 :rhs '(bit-and ?y ?x)}
   {:name :bor-comm     :lhs '(bit-or ?x ?y)                                  :rhs '(bit-or ?y ?x)}])

(def horner-rules
  "Polynomial factoring & Horner-form numerical stabilization identities."
  (into eg/default-int-rules
        [{:name :horner-2      :shrink? true :lhs '(+ (* ?a (* ?x ?x)) (+ (* ?b ?x) ?c))
          :rhs '(+ (* (+ (* ?a ?x) ?b) ?x) ?c)}
         {:name :horner-2-flat :shrink? true :lhs '(+ (+ (* ?a (* ?x ?x)) (* ?b ?x)) ?c)
          :rhs '(+ (* (+ (* ?a ?x) ?b) ?x) ?c)}
         {:name :horner-3      :shrink? true :lhs '(+ (* ?a (* ?x (* ?x ?x))) (+ (* ?b (* ?x ?x)) (+ (* ?c ?x) ?d)))
          :rhs '(+ (* (+ (* (+ (* ?a ?x) ?b) ?x) ?c) ?x) ?d)}]))

(defn pack
  "Return the rule vector for domain keyword `:int`, `:general`, `:collections`,
   `:tensors`, `:relational`, `:boolean`, `:bitwise`, or `:horner`."
  [kw]
  (case kw
    :int         eg/default-int-rules
    :general     eg/default-general-rules
    :collections collections-rules
    :tensors     tensors-rules
    :relational  relational-rules
    :boolean     boolean-rules
    :bitwise     bitwise-rules
    :horner      horner-rules
    []))

(defn compose
  "Compose any sequence of rule-pack keywords and/or custom rule vectors."
  [& specs]
  (vec (distinct
         (mapcat (fn [s]
                   (cond
                     (keyword? s) (pack s)
                     (sequential? s) s
                     :else []))
                 specs))))

(defn horner-cost-fn
  "Cost model penalizing multiplications (`*` = 12, `+` = 2) so E-Graph extraction
   prefers nested Horner form (fewer multiplies + lower IEEE-754 rounding error)."
  [node child-costs]
  (case (nth node 0)
    :lit 1
    :sym 2
    :opaque 3
    :call (+ (case (nth node 1) * 12 + 2 - 2 4)
             (reduce + 0 child-costs))))

(defn relational-cost-fn
  "Build a cardinality-aware relational query cost function given `{table-sym rows}`.
   Reflects real join-before-filter vs. filter-before-join work: filtering a base
   table reduces its join fan-out by 10x, whereas filtering AFTER a join still pays
   the full join work first!"
  [table-cards]
  (fn [node child-costs]
    (case (nth node 0)
      :lit 1
      :sym (if (= 'empty-rel (nth node 1))
             1
             (or (get table-cards (nth node 1)) 10))
      :opaque 5
      :call (case (nth node 1)
              join (+ 20 (* (nth child-costs 0) (nth child-costs 1)))
              select (let [c (nth child-costs 1)]
                       ;; Pushing select onto a base scan (<= 1000) cuts its cardinality 10x;
                       ;; placing select ABOVE an expensive join (> 1000) still pays the join cost!
                       (if (<= c 1000)
                         (max 2 (quot c 10))
                         (+ c 5)))
              project (+ 2 (nth child-costs 1))
              distinct (+ 5 (nth child-costs 0))
              (+ 3 (reduce + 0 child-costs))))))

(defn- ast-profile-walk [f depth]
  (cond
    (or (integer? f) (boolean? f) (nil? f) (keyword? f) (string? f) (symbol? f))
    {:nodes 1 :depth depth :ops #{} :has-zero? (= 0 f) :has-one? (= 1 f) :has-sub? false :const-only? (not (symbol? f))}
    (and (list? f) (seq f))
    (let [op (first f)
          cs (mapv #(ast-profile-walk % (inc depth)) (rest f))]
      {:nodes (inc (reduce + 0 (map :nodes cs)))
       :depth (reduce max depth (map :depth cs))
       :ops (conj (reduce set/union #{} (map :ops cs)) op)
       :has-zero? (boolean (some :has-zero? cs))
       :has-one? (boolean (some :has-one? cs))
       :has-sub? (or (= op '-) (= op 'bit-xor) (boolean (some :has-sub? cs)))
       :const-only? (every? :const-only? cs)})
    :else
    {:nodes 1 :depth depth :ops #{} :has-zero? false :has-one? false :has-sub? false :const-only? false}))

(defn- ast-profile [form]
  (ast-profile-walk form 0))

(defn auto-optimize
  "Self-routing meta-optimizer: inspects AST features in O(size) and selects the
   fastest optimal strategy (`:trivial` | `:shrink-only` | `:full-egraph`) and
   matching domain rule pack automatically."
  ([form] (auto-optimize form {}))
  ([form opts]
   (let [prof (ast-profile form)
         ops (:ops prof)
         rules (or (:rules opts)
                   (cond
                     (some ops #{'join 'select 'project 'distinct}) relational-rules
                     (some ops #{'matmul 'transpose 'scale 'add-mat}) tensors-rules
                     (some ops #{'map 'filter 'concat 'reverse}) collections-rules
                     (some ops #{'bit-xor 'bit-and 'bit-or}) bitwise-rules
                     (some ops #{'and 'or 'not}) boolean-rules
                     :else eg/default-int-rules))
         strategy (cond
                    (<= (:nodes prof) 2) :trivial
                    (and (not (:const-only? prof))
                         (<= (:depth prof) 2)
                         (not (:has-zero? prof))
                         (not (:has-one? prof))
                         (not (:has-sub? prof))
                         (= 1 (count ops))) :trivial
                    (and (or (:has-zero? prof) (:has-one? prof))
                         (<= (:depth prof) 2)
                         (<= (:nodes prof) 4)) :shrink-only
                    :else :full-egraph)]
     (case strategy
       :trivial
       {:before form :after form :changed? false :strategy :trivial :profile prof :proof []}

       :shrink-only
       (let [srules (filterv :shrink? rules)
             res (eg/superoptimize form (assoc opts :rules srules :max-iters 4 :max-nodes 64))]
         (assoc res :strategy :shrink-only :profile prof))

       :full-egraph
       (assoc (eg/superoptimize form (assoc opts :rules rules))
              :strategy :full-egraph :profile prof)))))
