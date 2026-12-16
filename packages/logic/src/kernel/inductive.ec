(ns logic.kernel.inductive
  (:require [logic.kernel.conversion :as c] [logic.kernel.typing :as t]
            [logic.kernel.level :as level]))

;; Open a dependent telescope with fresh logical names. Reclose generated
;; eliminators under their own binders, independently of exporter indices.
(defn- telescope [form tag]
  (loop [bs [] x form]
    (if (= :pi (first x))
      (let [v [:free [tag (count bs)]]]
        (recur (conj bs [v (second x)]) (c/open (nth x 2) v)))
      [bs x])))

(defn- abstract [v depth x]
  (let [[op a b] x]
    (cond
      (= x v) [:var depth]
      (= op :app) [:app (abstract v depth a) (abstract v depth b)]
      (or (= op :lambda) (= op :pi)) [op (abstract v depth a) (abstract v (inc depth) b)]
      (= op :project) [:project a b (abstract v depth (nth x 3))]
      (= op :let) [:let (abstract v depth a) (abstract v depth b) (abstract v (inc depth) (nth x 3))]
      :else x)))

(defn- bind [op bs result]
  (reduce (fn [body [v domain]] [op domain (abstract v 0 body)]) result (reverse bs)))

(defn- independent? [names x]
  (cond
    (not (vector? x)) true
    (= :const (first x)) (not (contains? names (second x)))
    (= :project (first x)) false
    :else (every? #(independent? names %) x)))

;; The result applies the selected motive. Its de Bruijn index counts
;; back from the end of the telescope. Two auxiliaries can have exactly
;; the same head constant and distinct motive domains.
(defn order-recursors [params recs]
  (let [slot (fn [rec]
               (loop [t (:type rec) depth 0]
                 (if (= :pi (first t))
                   (recur (nth t 2) (inc depth))
                   (let [[op index] (first (c/spine t))]
                     (c/ensure! (and (= :var op) (int? index)) :nested-motives {})
                     (- depth 1 index params)))))
        table (into {} (map #(vector (slot %) %) recs))]
    (c/ensure! (= (count table) (count recs)) :nested-motives {})
    (mapv #(or (get table %) (c/ensure! false :nested-motives {})) (range (count recs)))))

;; Multiple views of one container have separate motives and recursive
;; calls. Actual constructor names and the primitive family remain shared.
(defn- owner [family]
  (if-let [args (:view family)] [(:name family) args] (:name family)))

(defn- pattern-for [patterns name xs]
  (or (get patterns name) (get patterns [name (vec xs)])))

;; A dependent container can be specialized at a constant family,
;; such as (fun _ : String => Json). Recognize its application only
;; inside that container, after validating the exact lambda below.
;; The branch telescope retains the original unreduced field type.
(defn- field-target [names family target]
  (let [[head args] (c/spine target)]
    (if (and (= :lambda (first head)) (= 1 (count args))
             (some #(= head %) (:view family)) (independent? names (first args)))
      (c/open (nth head 2) (first args))
      target)))

(defn- constructor [env patterns family params sort-level small ctor]
  (let [n (count params) name (:name family) key (owner family)
        names (set (keep (fn [[k v]] (when-not (:view v) k)) patterns))
        head [:const name (:head-us (get patterns key))]
        [bs result] (telescope (:type ctor) :arg)
        fields (vec (drop n bs)) [h args] (c/spine result)
        indices (drop (count (:args (get patterns key))) args)
        recursive (vec (keep (fn [[v ty]]
                              (when-not (independent? names ty)
                                (let [[more target] (telescope ty :inner)
                                      [f xs] (c/spine (field-target names family target))
                                      pattern (pattern-for patterns (second f) xs)
                                      arity (count (:args pattern))]
                                  (c/ensure! (and (= :const (first f)) pattern
                                                  (= (:head-us pattern) (nth f 2))
                                                  (= (:args pattern) (vec (take arity xs)))
                                                  (every? #(independent? names (second %)) more)
                                                  (every? #(independent? names %) (drop arity xs)))
                                             :strict-positivity {:field ty})
                                  [v (:owner pattern) more (concat (drop arity xs) [(c/apps v (map first more))])])))
                            fields))]
    (c/ensure! (and (= (:params family) (:params ctor)) (= params (vec (take n bs)))
                    (= head h) (= (:args (get patterns key)) (vec (take (count (:args (get patterns key))) args)))
                    (every? #(independent? names %) indices)) :constructor-result {:name (:name ctor)})
    (loop [form (:type ctor) ctx '() i 0]
      (when (= (first form) :pi)
        (let [u (t/universe env ctx (second form))]
          (when (>= i n)
            (let [v (first (nth bs i))]
              (c/ensure! (or (and (= :zero sort-level) (or small (some #(= v %) indices)))
                             (level/leq? u sort-level)) :field-universe {:level u :target sort-level})))
          (recur (nth form 2) (cons (second form) ctx) (inc i)))))
    (t/universe env [] (:type ctor))
    (assoc ctor :owner key :view (:view family) :kind :ctor :fields (count fields) :args fields :recursive recursive
           :indices indices :value (c/apps [:const (:name ctor) (:head-us (get patterns key))] (concat (:args (get patterns key)) (map first fields))))))

(defn- motive [name] [:free [:motive name]])

(defn- minor [ctor]
  (let [ihs (map (fn [[v owner bs xs]]
                   [[:free [:ih v]] (bind :pi bs (c/apps (motive owner) xs))])
                 (:recursive ctor))]
    (bind :pi (concat (:args ctor) ihs)
          (c/apps (motive (:owner ctor)) (concat (:indices ctor) [(:value ctor)])))))

(defn- equation [calls prefix branch ctor]
  (let [ihs (map (fn [[_ owner bs xs]]
                   (bind :lambda bs (c/apps (get calls owner) (concat (map first prefix) xs))))
                 (:recursive ctor))]
    (bind :lambda (concat prefix (:args ctor))
          (c/apps branch (concat (map first (:args ctor)) ihs)))))

(defn- rule-bodies [equations]
  ;; Compile only the reconstructed rules, after comparison with the export.
  ;; Each body stays under exactly its original telescope of binders.
  (into {} (map (fn [[name rule]]
                  (loop [term rule n 0]
                    (if (= :lambda (first term))
                      (recur (nth term 2) (inc n))
                      [name [n term]]))) equations)))

(defn- insert [env d]
  (when (get (:defs env) (:name d))
    (c/ensure! false :duplicate {:name (:name d)}))
  (assoc-in env [:defs (:name d)] d))

(defn- prepare [env n params family]
  (let [[bs result] (telescope (:type family) :arg)
        name (:name family) rec (:rec family) us (:us family)
        small (= (:params family) (:params rec))
        indices (vec (drop n bs))
        targets (conj indices [[:free :major] (c/apps [:const name us] (map first bs))])]
    (c/ensure! (and (= :sort (first result)) (int? n) (<= 0 n (count bs))
                    (= params (vec (take n bs)))
                    (or small (and (= (inc (count us)) (count (:params rec)))
                                   (= (:params family) (vec (rest (:params rec)))))))
               :inductive-signature {:name name})
    (t/universe env [] (:type family))
    (assoc family :small small :sort (second result) :targets targets
           :motive [(motive name) (bind :pi targets [:sort (if small :zero (first (:us rec)))])])))

(defn- finish [env family ctors calls prefix branches n]
  (let [name (owner family) rec (:rec family) targets (:targets family)
        cases (filter #(= name (:owner (second %))) (map vector branches ctors))
        single (when (= 1 (count cases)) (second (first cases)))
        structure (when (and single (= 1 (count calls)) (not (:small family))
                             (= 1 (count targets)) (empty? (:recursive single))) (:name single))
        ;; A nested recursor whose container (e.g. Prod, Array) was already
        ;; admitted as a non-recursive structure inherits structure-eta
        ;; projection reduction on its major premise, matching Lean 4.
        nested-structure (when (and (:view family) single)
                           (let [cname (:name family)
                                 s (:single (get (:defs env) cname))]
                             (when (= s (:name single)) [cname s (:fields single)])))
        expected (bind :pi (concat prefix targets) (c/apps (motive name) (map first targets)))
        equations (into {} (map (fn [[[v _] ctor]] [(:name ctor) (equation calls prefix v ctor)]) cases))
        rules (:rules rec)]
    (c/ensure! (or (:small family) (and (= 1 (count calls)) (or single (empty? cases)))
                   (level/leq? [:succ :zero] (:sort family))) :large-elimination {:name name})
    (c/ensure! (c/equal? env expected (:type rec)) :eliminator {:name name})
    (c/ensure! (and (= (count equations) (count rules))
                    (every? (fn [[k rhs]] (and (get rules k) (c/equal? env rhs (get rules k)))) equations))
               :iota-equations {:name name})
    ;; Only generated signatures and computation rules enter conversion.
    [(assoc (select-keys family [:name :type :params :sort])
            :parameters n :indices (dec (count targets))
            :constructors (mapv :name (:constructors family))
            :projection-ctor (:name single) :single structure)
     (assoc rec :type expected :kind :rec :rules (rule-bodies equations)
            ;; A nested recursor takes the outer parameters in its prefix.
            ;; Its major constructor supplies the container's parameters.
            :parameters (if-let [view (:view family)] (count view) n)
            :structure (or (when structure [name structure (:fields single)]) nested-structure)
            :singleton-proof (when (and (= :zero (:sort family)) single (zero? (:fields single))) single)
            :prefix (count prefix) :major (+ (count prefix) (dec (count targets))))]))

;; Specialize the admitted constructors and reconstruct every equation.
(defn- nested [env params f rec owner data]
  (let [defs (:defs env)
        container (get defs owner) us (:us f)
        [[_ _ levels] args] (c/spine data)
        targets [[[:free :major] data]]
        sort-level (:sort f)]
    (when-not (and container (zero? (:indices container))
                   (= (count args) (:parameters container))
                   (level/equivalent? sort-level (level/substitute
                     (zipmap (:params container) levels) (:sort container))))
      (c/ensure! false :nested-container {:name owner}))
    (t/universe env [] (bind :pi params data))
    {:name owner :params (:params f) :us us :rec rec :targets targets
     :view args :head-us levels :sort sort-level
     :motive [(motive [owner args]) (bind :pi targets [:sort (first (:us rec))])]
     :constructors
     (mapv (fn [name]
             (let [ctor (get defs name)
                   signature (c/instance ctor levels (:type ctor))
                   fields (reduce (fn [ty arg] (c/open (nth ty 2) arg)) signature args)]
               {:name name :params (:params f) :type (bind :pi params fields)}))
           (:constructors container))}))

;; Accept an auxiliary only if its major type occurs in a constructor
;; already reached from the primary families. A recursive argument must
;; itself match a complete target in this group.
(defn- nested-group [env params primary auxiliary]
  (let [names (set (map :name primary))
        extend (fn [group rec]
                 (let [[bs _] (telescope (:type rec) :arg)
                       data (second (peek bs))
                       [[op name] _] (c/spine data)]
                   (c/ensure! (and (= :const op) (not (contains? names name))
                                   (not (independent? names data))
                                   (some (fn [ctor]
                                           (let [[fields _] (telescope (:type ctor) :arg)]
                                             (some #(= data (second (telescope (second %) :inner)))
                                                   (drop (count params) fields))))
                                         (mapcat :constructors group)))
                              :nested-container {:name name})
                   (conj group (nested env params (first primary) rec name data))))
        group (reduce extend primary auxiliary)
        targets (set (map (fn [f] (second (peek (:targets f)))) group))]
    (c/ensure! (= (count group) (count (set (map owner group)))) :nested-motives {})
    (doseq [f group arg (:view f)]
      (c/ensure! (or (independent? names arg) (contains? targets arg)
                     (and (= :lambda (first arg))
                          (independent? names (second arg))
                          (contains? targets (nth arg 2))))
                 :nested-container {:name (:name f)}))
    group))

(defn admit [env families n auxiliary]
  (let [params (vec (take n (first (telescope (:type (first families)) :arg))))
        primary (mapv #(prepare env n params %) families)
        _ (c/ensure! (or (empty? auxiliary)
                         (every? #(not (:small %)) primary))
                     :unsupported-nesting {})
        base (reduce insert env primary)
        group (nested-group base params primary auxiliary)
        patterns (into {} (map (fn [f] [(owner f) {:owner (owner f) :args (or (:view f) (mapv first params))
                                                   :view (:view f) :head-us (or (:head-us f) (:us f))}]) group))
        calls (into {} (map (fn [f] [(owner f) [:const (:name (:rec f)) (:us (:rec f))]]) group))
        ctors (vec (mapcat (fn [f] (map #(constructor base patterns f params (:sort f) (:small f) %)
                                         (:constructors f))) group))
        branches (map-indexed (fn [i ctor] [[:free [:branch i]] (minor ctor)]) ctors)
        prefix (concat params (map :motive group) branches)]
    (c/ensure! (and (apply = (map :params group)) (apply = (map #(:params (:rec %)) group)))
               :mutual-universes {})
    (reduce insert env
      (concat (remove :view ctors)
              (mapcat (fn [f]
                        (let [entries (finish env f ctors calls prefix branches n)]
                          (if (:view f) (rest entries) entries))) group)))))
