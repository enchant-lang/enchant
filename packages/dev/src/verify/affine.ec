(ns dev.verify.affine
  (:require [compiler.optimize :as optimize]
            [logic.lean :as lean] [logic.kernel :as kernel]
            [logic.proof.term :as t] [logic.proof.query :as q]
            [logic.proof :as proof] [logic.proof.identity :as identity]
            [logic.proof.reconstruction :as r]
            [dev.verify.law :as law] [dev.verify.replay :as replay]))

(def ^:private primitives '[+ - * <=])

(defn- require! [condition reason]
  (when-not condition (throw (ex-info "Unsupported live affine definition" {:reason reason}))))

(defn- expression [locals form depth]
  (require! (< depth 32) :depth)
  (cond
    (int? form) (t/int form)
    (symbol? form) (or (get locals form) (throw (ex-info "Unbound arithmetic input" {:reason :free-name})))
    (and (list? form) (= 3 (count form)))
    (let [[op a b] form
          _ (require! (or (not= op '*) (int? a) (int? b)) :nonlinear)
          x (expression locals a (inc depth)) y (expression locals b (inc depth))]
      (cond (= op '+) (t/add x y) (= op '-) (t/sub x y) (= op '*) (t/mul x y)
            :else (throw (ex-info "Unexpected arithmetic call" {:reason :operation}))))
    :else (throw (ex-info "Unexpected arithmetic expression" {:reason :expression}))))

(defn- read-binding [namespace name primitives]
  (let [function (ec.ns/fetch namespace name)
        definition (ec.fn/definition function primitives)
        clauses (:clauses definition)
        {:keys [params body guarded? variadic?]} (first clauses)
        form (first body)]
    (require! (not (:captured? definition)) :captured-definition)
    (require! (and (= namespace (:ns definition)) (= name (:name definition))
                   (not (:macro? definition)) (= 1 (count clauses))
                   (not guarded?) (not variadic?) (<= 1 (count params) 32)
                   (every? symbol? params) (= (count params) (count (set params)))
                   (= 1 (count body))) :source-shape)
    (require! (and (empty? (:bound definition))
                   (not-any? (set primitives) params)
                   (not (contains? (set (map str primitives)) name))) :shadowed-primitive)
    {:name name :function function :params params :form form}))

(defn- resolve-one [namespace name]
  (let [{:keys [function params form]} (read-binding namespace name primitives)]
    (require! (and (list? form) (= 3 (count form)) (= '<= (first form))) :comparison)
    ;; Parameter spelling is local to each function. Align by position.
    (let [locals (zipmap params (mapv #(t/variable (str "arg" %) t/Int) (range (count params))))]
      {:name name :function function :params params :form form
       :term (t/le (expression locals (second form) 0) (expression locals (nth form 2) 0))})))

(defn resolve-query
  "Read the current clauses for simultaneous calls on the same integer
   arguments. Resolving a query provides no proof or execution evidence."
  [namespace assumptions conclusion]
  (require! (and (string? namespace) (vector? assumptions) (< (count assumptions) 31)
                 (every? string? assumptions) (string? conclusion)) :request)
  (let [generation (ec.env/binding-generation)
        bindings (mapv #(resolve-one namespace %) (conj assumptions conclusion))
        claim (peek bindings)]
    (require! (every? #(= (count (:params claim)) (count (:params %))) bindings) :arity)
    (require! (= generation (ec.env/binding-generation)) :definition-changed)
    {:generation generation :bindings bindings
     :query (q/prove (:term claim) {:assumptions (mapv :term (pop bindings))})}))

(defn- application [term arity]
  (loop [node term args ()]
    (if (= arity (count args))
      (do (require! (and (= :const (first node)) (= [] (nth node 2))) :machine-head)
          [(second node) (vec args)])
      (do (require! (= :app (first node)) :machine-arity)
          (recur (second node) (cons (nth node 2) args))))))

(defn- literal! [n term]
  (let [[constructor [value]] (application term 1)]
    (require! (if (neg? n)
                (and (= constructor ["Int" "negSucc"]) (= value [:nat (str (- -1 n))]))
                (and (= constructor ["Int" "ofNat"]) (= value [:nat (str n)])))
              :machine-integer)))

(defn- align! [positions form term]
  (let [[path [a b]] (application term (if (list? form) 2 1))
        tag (last path)]
    (require! (= ["Enchant" "Linear" "Tree" tag] path) :machine-tree)
    (cond
      (int? form) (do (require! (= tag "lit") :machine-literal) (literal! form a))
      (symbol? form)
      (let [i (get positions form)]
        (require! (and (= tag "col") (some? i) (= a [:nat (str i)])) :machine-column))
      :else
      (let [_ (require! (and (list? form) (= 3 (count form))) :machine-shape)
            [op x y] form]
        (case tag
          "left" (do (require! (and (= op '*) (int? x)) :machine-left)
                     (literal! x a) (align! positions y b))
          "right" (do (require! (and (= op '*) (int? y)) :machine-right)
                      (align! positions x a) (literal! y b))
          (do (require! (or (and (= op '+) (= tag "add"))
                            (and (= op '-) (= tag "sub"))) :machine-operation)
              (align! positions x a) (align! positions y b)))))))

(defn matches-machine?
  "Compare the final machineBound statement with resolve-query bindings.
   This checks syntax and binder positions only. It cannot establish proof."
  [bindings graph columns]
  (try
    (let [row (get (peek (:records graph)) "thm")
          [op domain body] (lean/term graph (get row "type"))
          ids (zipmap columns (range (count columns)))]
      (require! (and (seq bindings) (= ["machineBound"] (lean/name-at graph (get row "name")))
                     (= [] (get row "levelParams")) (= :pi op)
                     (= [:const ["Enchant" "Linear" "Inputs"] []] domain)
                     (= (count ids) (count columns))) :machine-statement)
      (loop [i 0 node body]
        (let [{:keys [params form]} (nth bindings i)
              positions (zipmap params (mapv #(get ids (str "arg" %)) (range (count params))))
              final? (= (inc i) (count bindings))
              _ (require! (or final? (= :pi (first node))) :machine-premise)
              [path [input a b]] (application (if final? node (second node)) 3)]
          (require! (and (list? form) (= 3 (count form)) (= '<= (first form)) (= path ["Enchant" "Linear" "test"])
                         (= input [:var i])) :machine-test)
          (align! positions (second form) a)
          (align! positions (nth form 2) b)
          (if final? true (recur (inc i) (nth node 2))))))
    (catch Exception _ false)))

(defn- replay-affine [conn namespace assumptions conclusion bindings query certificate base policy machine?]
  (if-not conn
    (let [model (if machine?
                  (r/check-machine base ["machineBound"] query certificate policy)
                  (r/check-affine base ["liveBound"] query certificate policy))]
      [model nil])
    (let [proposal (try
                     (if machine?
                       (r/propose-machine base ["machineBound"] query certificate)
                       (r/propose-affine base ["liveBound"] query certificate))
                     (catch Exception e
                       {:status :unverified :reason :reconstruction :detail (str e)
                        :source-connection :not-established :compiler-proof-authority false}))]
      (if-not (:graph proposal)
        [proposal nil]
        (let [deps (mapv (fn [b] [(str namespace "/" (:name b)) (:params b) (pr-str (:form b))]) bindings)
              library (identity/hash base)
              profile (replay/profile-id (law/kernel-revision) policy 30000)
              dependencies (identity/hash [deps library])
              proof-hash (identity/hash (lean/encode (:graph proposal)))
              key (identity/hash [(if machine? :affine-machine-v1 :affine-v1)
                                  namespace assumptions conclusion dependencies profile])
              [model cache _]
              (law/record-verified! conn
                {:key key :source (str namespace "/" conclusion) :library library
                 :theorem (if machine? "[\"machineBound\"]" "[\"liveBound\"]")
                 :profile profile :dependencies dependencies
                 :depends-on (set (map first deps)) :proof proof-hash
                 :stamp [policy (:records (:graph proposal))]}
                (fn []
                  (let [res (kernel/replay (:graph proposal) policy)
                        merged (merge proposal (select-keys res [:status :checked :axioms :declaration
                                                                 :reason :message :reduction-limit :peak-reduction]))]
                    [(= :checked (:status merged)) merged])))]
          [model {:key key :profile profile :dependencies dependencies :proof proof-hash :cache cache}])))))

(defn- verify [namespace assumptions conclusion base policy machine? conn]
  (try
    (let [{:keys [generation bindings query]} (resolve-query namespace assumptions conclusion)
          certificate (:certificate (proof/produce query))
          _ (require! (some? certificate) :no-certificate)
          [model k10] (replay-affine conn namespace assumptions conclusion bindings query certificate base policy machine?)
          current (resolve-query namespace assumptions conclusion)]
      (require! (and (= generation (:generation current)) (= query (:query current))
                     (every? true? (map #(identical? (:function %1) (:function %2))
                                        bindings (:bindings current)))) :definition-changed)
      (when (and machine? (= :checked (:status model)))
        (require! (matches-machine? (:bindings current) (:graph model) (:columns model)) :machine-statement))
      (require! (= generation (ec.env/binding-generation)) :definition-changed)
      (merge {:status (if (= :checked (:status model)) :conditional :unknown)
              :generation generation :namespace namespace :scope :resolved-affine-implication
              :definitions (mapv #(dissoc % :function) bindings)
              :assumes (if machine?
                         [:integer-arguments :faithful-reflection :word-dispatch :exact-bigint-fallback]
                         [:integer-arguments :exact-integer-primitives :faithful-reflection])
              :model (if (and machine? (= :checked (:status model)))
                       (assoc model :source-connection :matched-live-syntax) model)
              :compiler-proof-authority false}
             (when (and k10 (= :checked (:status model))) k10)))
    (catch Exception e
      {:status :unknown :reason (or (:reason (ex-data e)) :resolution)
       :compiler-proof-authority false})))

(defn check
  "Reconstruct an implication over live arithmetic forms. Conditional
   on integer inputs and exact primitive semantics. Never invoke the
   inspected code or reuse an earlier definition's result.
   An optional sixth argument supplies a K10 Datom ledger connection."
  ([namespace assumptions conclusion base policy]
   (verify namespace assumptions conclusion base policy false nil))
  ([namespace assumptions conclusion base policy conn]
   (verify namespace assumptions conclusion base policy false conn)))

(defn check-machine
  "Check the resolved predicates against signed word operations with
   arbitrary-precision fallback. The runtime implementation is assumed.
   An optional sixth argument supplies a K10 Datom ledger connection."
  ([namespace assumptions conclusion base policy]
   (verify namespace assumptions conclusion base policy true nil))
  ([namespace assumptions conclusion base policy conn]
   (verify namespace assumptions conclusion base policy true conn)))

;; Sparse integer polynomials. Sorted argument positions identify a monomial.
;; Cap expansion before multiplying, including expressions that cancel later.
(defn- accumulate [p key value]
  (let [n (+ (get p key 0) value)]
    (if (zero? n) (dissoc p key) (assoc p key n))))

(defn- combine [p q sign]
  (reduce (fn [out [k v]] (accumulate out k (* sign v))) p q))

(defn- product [p q]
  (require! (<= (* (count p) (count q)) 4096) :capacity)
  (reduce (fn [out [i x]]
            (reduce (fn [acc [j y]]
                      (require! (<= (+ (count i) (count j)) 64) :degree)
                      (accumulate acc (vec (sort (into i j))) (* x y)))
                    out q)) {} p))

(def ^:private polynomial-ops '[+ - * <= >= < > = first next nth])
(def ^:private core-helpers #{'inc 'dec 'second})
(def ^:private max-branches 16)

(defn- scalar-poly? [v] (map? v))
(defn- vec-poly? [v] (and (vector? v) (= 2 (count v)) (= :vec (first v))))

(defn- require-scalar! [v]
  (require! (scalar-poly? v) :expression)
  v)

(defn- constant-value [p]
  (cond
    (empty? p) 0
    (and (= 1 (count p)) (contains? p [])) (get p [])
    :else nil))

(defn- bind-pattern [locals pat val]
  (cond
    (symbol? pat)
    (do (require! (not (contains? (set polynomial-ops) pat)) :shadowed-primitive)
        (assoc locals pat val))
    (vector? pat)
    (do (require! (and (vec-poly? val) (= (count pat) (count (second val)))) :arity)
        (reduce (fn [env [p v]] (bind-pattern env p v)) locals (map vector pat (second val))))
    :else (require! false :expression)))

(defn- cap-branches [xs]
  (require! (<= (count xs) max-branches) :branch-limit)
  xs)

(defn- guard-branches [guards op a b]
  (let [pa (require-scalar! a) pb (require-scalar! b)
        diff (combine pb pa -1)
        c (constant-value diff)
        one {[] 1}]
    (case op
      <= (cond (and (some? c) (>= c 0)) [[guards true]]
               (some? c) [[guards false]]
               :else [[(conj guards [:le pa pb]) true]
                      [(conj guards [:le (combine pb one 1) pa]) false]])
      >= (guard-branches guards '<= pb pa)
      <  (guard-branches guards '<= (combine pa one 1) pb)
      >  (guard-branches guards '<= (combine pb one 1) pa)
      =  (cond (and (some? c) (zero? c)) [[guards true]]
               (some? c) [[guards false]]
               :else [[(conj guards [:le pa pb] [:le pb pa]) true]
                      [(conj guards [:le (combine pa one 1) pb]) false]
                      [(conj guards [:le (combine pb one 1) pa]) false]])
      (require! false :comparison))))

(declare eval-branches)

(defn- eval-arg-list [namespace locals forms depth fuel guards deps]
  (reduce (fn [states expr]
            (cap-branches
              (vec (mapcat (fn [[gs vals]]
                             (map (fn [[gs2 v]] [gs2 (conj vals v)])
                                  (eval-branches namespace locals expr depth fuel gs deps)))
                           states))))
          [[guards []]] forms))

(defn- eval-let [namespace locals bindings body depth fuel guards deps]
  (require! (and (vector? bindings) (even? (count bindings))) :expression)
  (let [states (reduce (fn [st [pat init]]
                         (cap-branches
                           (vec (mapcat (fn [[gs env]]
                                          (map (fn [[gs2 v]] [gs2 (bind-pattern env pat v)])
                                               (eval-branches namespace env init (inc depth) fuel gs deps)))
                                        st))))
                       [[guards locals]] (partition 2 bindings))]
    (cap-branches
      (vec (mapcat (fn [[gs env]]
                     (eval-branches namespace env body (inc depth) fuel gs deps))
                   states)))))

(defn- eval-if [namespace locals test then else depth fuel guards deps]
  (cond
    (or (false? test) (nil? test))
    (eval-branches namespace locals else (inc depth) fuel guards deps)

    (or (true? test) (int? test))
    (eval-branches namespace locals then (inc depth) fuel guards deps)

    (and (list? test) (= 3 (count test)) (contains? #{'= '<= '>= '< '>} (first test)))
    (let [op (first test)
          arg-states (eval-arg-list namespace locals [(second test) (nth test 2)] (inc depth) fuel guards deps)]
      (cap-branches
        (vec (mapcat (fn [[gs [a b]]]
                       (mapcat (fn [[gs2 truth?]]
                                 (eval-branches namespace locals (if truth? then else) (inc depth) fuel gs2 deps))
                               (guard-branches gs op a b)))
                     arg-states))))

    :else (require! false :expression)))

(defn- apply-arith [op args]
  (let [ps (mapv require-scalar! args)]
    (case op
      + (reduce #(combine %1 %2 1) {} ps)
      * (reduce product {[] 1} ps)
      - (cond
          (= 1 (count ps)) (combine {} (first ps) -1)
          :else (reduce #(combine %1 %2 -1) (first ps) (rest ps))))))

(defn- eval-branches [namespace locals form depth fuel guards deps]
  (require! (and (< depth 32) (pos? (swap! fuel dec))) :depth)
  (cond
    (int? form) [[guards (accumulate {} [] form)]]
    (symbol? form) [[guards (or (get locals form) (require! false :free-name))]]
    (vector? form)
    (mapv (fn [[gs vals]] [gs [:vec vals]])
          (eval-arg-list namespace locals form (inc depth) fuel guards deps))

    (and (list? form) (symbol? (first form)))
    (let [op (first form) raw-args (rest form)]
      (cond
        (and (= op 'do) (pos? (count raw-args)))
        (let [states (eval-arg-list namespace locals (vec raw-args) (inc depth) fuel guards deps)]
          (mapv (fn [[gs vals]] [gs (peek vals)]) states))

        (and (= op 'let) (= 2 (count raw-args)))
        (eval-let namespace locals (first raw-args) (second raw-args) depth fuel guards deps)

        (and (= op 'if) (or (= 2 (count raw-args)) (= 3 (count raw-args))))
        (eval-if namespace locals (first raw-args) (second raw-args)
                 (if (= 3 (count raw-args)) (nth raw-args 2) nil) depth fuel guards deps)

        (contains? #{'+ '- '*} op)
        (do (require! (pos? (count raw-args)) :arity)
            (mapv (fn [[gs vals]] [gs (apply-arith op vals)])
                  (eval-arg-list namespace locals raw-args (inc depth) fuel guards deps)))

        (and (= op 'first) (= 1 (count raw-args)))
        (mapv (fn [[gs [v]]]
                (require! (and (vec-poly? v) (pos? (count (second v)))) :expression)
                [gs (first (second v))])
              (eval-arg-list namespace locals raw-args (inc depth) fuel guards deps))

        (and (= op 'next) (= 1 (count raw-args)))
        (mapv (fn [[gs [v]]]
                (require! (and (vec-poly? v) (> (count (second v)) 1)) :expression)
                [gs [:vec (subvec (second v) 1)]])
              (eval-arg-list namespace locals raw-args (inc depth) fuel guards deps))

        (and (= op 'nth) (= 2 (count raw-args)) (int? (second raw-args)))
        (let [idx (second raw-args)]
          (require! (<= 0 idx) :expression)
          (mapv (fn [[gs [v]]]
                  (require! (and (vec-poly? v) (< idx (count (second v)))) :expression)
                  [gs (nth (second v) idx)])
                (eval-arg-list namespace locals [(first raw-args)] (inc depth) fuel guards deps)))

        :else
        (do
          (require! (not (contains? locals op)) :operation)
          (let [[target-ns helper] (law/resolve-callable namespace op core-helpers)
                {:keys [params form]} (read-binding target-ns helper polynomial-ops)
                _ (when deps (swap! deps conj [(str target-ns "/" helper) params (pr-str form)]))
                arg-states (eval-arg-list namespace locals raw-args (inc depth) fuel guards deps)]
            (require! (= (count params) (count raw-args)) :arity)
            (cap-branches
              (vec (mapcat (fn [[gs vals]]
                             (eval-branches target-ns (zipmap params vals) form (inc depth) fuel gs deps))
                           arg-states)))))))

    :else (require! false :expression)))

(defn- evaluate [p args]
  (if (vec-poly? p)
    (mapv #(evaluate % args) (second p))
    (reduce (fn [sum [k v]] (+ sum (reduce (fn [n i] (* n (nth args i))) v k))) 0 p)))

(defn- nonnegative? [[k v]]
  (and (pos? v) (every? even? (vals (frequencies k)))))

(defn- univariate-nonneg-quadratic? [delta]
  (let [vars (set (mapcat identity (keys delta)))]
    (when (and (= 1 (count vars)) (every? #(<= (count %) 2) (keys delta)))
      (let [i (first vars)
            a (get delta [i i] 0)
            b (get delta [i] 0)
            c (get delta [] 0)]
        (and (pos? a) (>= (* 4 a c) (* b b)))))))

(defn- linear-poly? [p]
  (and (scalar-poly? p) (every? #(<= (count %) 1) (keys p))))

(defn- poly->term [p]
  (or (reduce (fn [acc [k v]]
                (let [piece (if (empty? k)
                              (t/int v)
                              (t/mul (t/int v) (t/variable (str "arg" (first k)) t/Int)))]
                  (if acc (t/add acc piece) piece)))
              nil (sort-by first p))
      (t/int 0)))

(defn- discharge-linear? [guards lhs rhs obligations]
  (when (and (seq guards) (linear-poly? lhs) (linear-poly? rhs)
             (every? (fn [[_ a b]] (and (linear-poly? a) (linear-poly? b))) guards))
    (let [assums (mapv (fn [[_ a b]] (t/le (poly->term a) (poly->term b))) guards)
          goal (t/le (poly->term lhs) (poly->term rhs))
          query (q/prove goal {:assumptions assums})
          produced (proof/produce query)]
      (when (= :checked (:status produced))
        (when obligations
          (swap! obligations conj {:problem query :certificate (:certificate produced)}))
        true))))

(defn- poly-constants [polys]
  (->> polys
       (keep (fn [p] (when (scalar-poly? p) (get p []))))
       (mapcat (fn [c] [c (- c) (inc c) (dec c)]))
       distinct
       (take 12)
       vec))

(defn- samples
  ([n] (samples n []))
  ([n extra]
   (let [zeros (vec (repeat n 0))
         vals (vec (distinct (into [-1 1 2] extra)))
         base (into [zeros (vec (repeat n 1)) (vec (range n))]
                    (for [i (range n) x vals] (assoc zeros i x)))
         uniform (mapv (fn [x] (vec (repeat n x))) extra)]
     (vec (distinct (into base uniform))))))

(defn- sides [namespace {:keys [params form]}]
  (let [locals (zipmap params (mapv (fn [i] {[i] 1}) (range (count params))))
        fuel (atom 1024)
        l (eval-branches namespace locals (second form) 0 fuel [] nil)
        r (eval-branches namespace locals (nth form 2) 0 fuel [] nil)]
    (require! (and (= 1 (count l)) (= 1 (count r))) :expression)
    [(second (first l)) (second (first r))]))

(defn counterexample
  "Search for a concrete violation of an affine implication. Check all
   premises on the same input and never invoke the inspected predicates."
  [namespace assumptions conclusion]
  (try
    (let [{:keys [generation bindings]} (resolve-query namespace assumptions conclusion)
          rows (mapv #(sides namespace %) bindings)
          [lhs rhs] (peek rows)
          extra (poly-constants (mapcat identity rows))
          hit (some (fn [args]
                      (let [left (evaluate lhs args) right (evaluate rhs args)]
                        (when (and (> left right)
                                   (every? (fn [[a b]] (<= (evaluate a args) (evaluate b args)))
                                           (pop rows)))
                          {:status :refuted :scope :resolved-affine-implication
                           :counterexample args :left left :right right
                           :compiler-proof-authority false})))
                    (samples (count (:params (peek bindings))) extra))]
      (when (= generation (ec.env/binding-generation)) hit))
    (catch Exception _ nil)))

(defn- guards-hold? [guards args]
  (every? (fn [[_ a b]] (<= (evaluate a args) (evaluate b args))) guards))

(defn- check-scalar-branch [guards op left right n obligations]
  (let [one {[] 1}
        [eff-op a b] (case op
                       =  ['= left right]
                       <= ['<= left right]
                       >= ['<= right left]
                       <  ['<= (combine left one 1) right]
                       >  ['<= (combine right one 1) left])
        delta (combine b a -1)]
    (cond
      (empty? delta) {:status :conditional :used-cert? false}
      (and (= eff-op '<=) (or (every? nonnegative? delta)
                              (univariate-nonneg-quadratic? delta)))
      {:status :conditional :used-cert? false}
      (if (= eff-op '=)
        (and (discharge-linear? guards a b obligations) (discharge-linear? guards b a obligations))
        (discharge-linear? guards a b obligations))
      {:status :conditional :used-cert? true}
      :else
      (let [extra (poly-constants (into [left right] (mapcat rest guards)))
            bad (some (fn [args]
                        (when (guards-hold? guards args)
                          (let [v (evaluate delta args)]
                            (when (if (= eff-op '=) (not (zero? v)) (neg? v)) args))))
                      (samples n extra))]
        (if bad
          {:status :refuted :counterexample bad
           :left (evaluate left bad) :right (evaluate right bad)}
          {:status :unknown :reason :inconclusive})))))

(defn- check-comparison-branch [guards op left right n obligations]
  (cond
    (and (= op '=) (vec-poly? left) (vec-poly? right))
    (do
      (require! (= (count (second left)) (count (second right))) :arity)
      (loop [xs (second left) ys (second right) used-cert? false]
        (if (empty? xs)
          {:status :conditional :used-cert? used-cert?}
          (let [r (check-comparison-branch guards '= (first xs) (first ys) n obligations)]
            (case (:status r)
              :conditional (recur (rest xs) (rest ys) (or used-cert? (:used-cert? r)))
              :refuted (assoc r :left (evaluate left (:counterexample r))
                                :right (evaluate right (:counterexample r)))
              r)))))
    (and (scalar-poly? left) (scalar-poly? right))
    (check-scalar-branch guards op left right n obligations)
    :else (require! false :expression)))

(defn- check-pred-form [namespace locals form n depth fuel guards deps obligations]
  (require! (and (< depth 32) (pos? (swap! fuel dec))) :depth)
  (cond
    ;; Handle unexpanded (and p1 p2 ...) as well as macroexpanded (let [t a] (if t b t))
    (and (list? form) (<= 2 (count form)) (= 'and (first form)))
    (do
      (require! (and (not (contains? locals 'and)) (not (ec.ns/has-var? namespace "and"))) :shadowed-primitive)
      (loop [ps (rest form) used-cert? false]
        (if (empty? ps)
          {:status :conditional :used-cert? used-cert?}
          (let [r (check-pred-form namespace locals (first ps) n (inc depth) fuel guards deps obligations)]
            (if (= :conditional (:status r))
              (recur (rest ps) (or used-cert? (:used-cert? r)))
              r)))))

    ;; Recognize macroexpanded (and a b) -> (let [t a] (if t b t))
    (and (list? form) (= 3 (count form)) (= 'let (first form))
         (vector? (second form)) (= 2 (count (second form)))
         (let [[tmp init] (second form) body (nth form 2)]
           (and (symbol? tmp) (list? body) (= 4 (count body)) (= 'if (first body))
                (= tmp (second body)) (= tmp (nth body 3)))))
    (let [[_ [_ init] [_ _ rhs _]] form
          r1 (check-pred-form namespace locals init n (inc depth) fuel guards deps obligations)]
      (if (not= :conditional (:status r1))
        r1
        (let [r2 (check-pred-form namespace locals rhs n (inc depth) fuel guards deps obligations)]
          (if (= :conditional (:status r2))
            (assoc r2 :used-cert? (or (:used-cert? r1) (:used-cert? r2)))
            r2))))

    (and (list? form) (= 3 (count form)) (= 'let (first form)))
    (let [[_ bindings body] form]
      (require! (and (vector? bindings) (even? (count bindings))) :expression)
      (let [states (reduce (fn [st [pat init]]
                             (cap-branches
                               (vec (mapcat (fn [[gs env]]
                                              (map (fn [[gs2 v]] [gs2 (bind-pattern env pat v)])
                                                   (eval-branches namespace env init (inc depth) fuel gs deps)))
                                            st))))
                           [[guards locals]] (partition 2 bindings))]
        (loop [rem states used-cert? false]
          (if (empty? rem)
            {:status :conditional :used-cert? used-cert?}
            (let [[gs env] (first rem)
                  r (check-pred-form namespace env body n (inc depth) fuel gs deps obligations)]
              (if (= :conditional (:status r))
                (recur (rest rem) (or used-cert? (:used-cert? r)))
                r))))))

    (and (list? form) (= 4 (count form)) (= 'if (first form)))
    (let [[_ test then else] form]
      (cond
        (or (false? test) (nil? test))
        (check-pred-form namespace locals else n (inc depth) fuel guards deps obligations)

        (or (true? test) (int? test))
        (check-pred-form namespace locals then n (inc depth) fuel guards deps obligations)

        (and (list? test) (= 3 (count test)) (contains? #{'= '<= '>= '< '>} (first test)))
        (let [op (first test)
              arg-states (eval-arg-list namespace locals [(second test) (nth test 2)] (inc depth) fuel guards deps)
              branches (cap-branches
                         (vec (mapcat (fn [[gs [a b]]]
                                        (guard-branches gs op a b))
                                      arg-states)))]
          (loop [rem branches used-cert? false]
            (if (empty? rem)
              {:status :conditional :used-cert? used-cert?}
              (let [[gs truth?] (first rem)
                    r (check-pred-form namespace locals (if truth? then else) n (inc depth) fuel gs deps obligations)]
                (if (= :conditional (:status r))
                  (recur (rest rem) (or used-cert? (:used-cert? r)))
                  r)))))

        :else (require! false :expression)))

    (and (list? form) (= 3 (count form)) (contains? #{'= '<= '>= '< '>} (first form)))
    (let [op (first form)
          pairs (eval-arg-list namespace locals [(second form) (nth form 2)] (inc depth) fuel guards deps)]
      (loop [rem pairs used-cert? false]
        (if (empty? rem)
          {:status :conditional :used-cert? used-cert?}
          (let [[gs [l r]] (first rem)
                res (check-comparison-branch gs op l r n obligations)]
            (if (= :conditional (:status res))
              (recur (rest rem) (or used-cert? (:used-cert? res)))
              res)))))

    :else (require! false :comparison)))

(defn- replay-branch-obligations [conn source dep-list obligations linear-base policy]
  (let [base-text (if (fn? linear-base) (linear-base) linear-base)
        items (vec (map-indexed (fn [i o] (assoc o :name ["Enchant" "Branch" (str "b" i)])) obligations))
        proposal (try (r/propose-linear-batch base-text items)
                      (catch Exception e
                        {:status :unverified :reason :reconstruction :detail (str e)
                         :source-connection :not-established :compiler-proof-authority false}))]
    (if-not (:graph proposal)
      {:status :unknown :reason (:reason proposal) :method :polynomial-branch-kernel
       :model proposal}
      (let [library (identity/hash base-text)
            profile (replay/profile-id (law/verifier-revision) policy 30000)
            dependencies (identity/hash [dep-list library])
            proof-hash (identity/hash (lean/encode (:graph proposal)))
            key (identity/hash [:integer-polynomial-kernel-v1 source dependencies profile])
            [model cache _]
            (law/record-verified! conn
              {:key key :source source :library library :theorem "\"polynomial-branch-kernel\""
               :profile profile :dependencies dependencies
               :depends-on (set (map first dep-list)) :proof proof-hash
               :stamp [policy (:records (:graph proposal))]}
              (fn []
                (let [res (kernel/replay (:graph proposal) policy)
                      merged (merge proposal (select-keys res [:status :checked :axioms :declaration
                                                               :reason :message :reduction-limit :peak-reduction]))]
                  [(= :checked (:status merged)) merged])))]
        (if (= :checked (:status model))
          (merge {:status :conditional :method :polynomial-branch-kernel :model model}
                 (when conn {:key key :profile profile :dependencies dependencies
                             :proof proof-hash :cache cache}))
          {:status :unknown :reason (:reason model) :method :polynomial-branch-kernel :model model})))))

(defn check-polynomial
  "Normalize integer equalities, coordinate vectors, piecewise branches and
   sufficient nonnegativity conditions. Concrete failures refute a claim.
   Sampling never establishes it. Pass optional `{:conn conn :linear-base text-or-fn :policy p}`
   for K10 Datom caching and K08 kernel replay of piecewise linear branches."
  ([namespace name] (check-polynomial namespace name nil))
  ([namespace name opts]
   (try
     (let [generation (ec.env/binding-generation)
           {:keys [params form]} (read-binding namespace name polynomial-ops)
           source (str namespace "/" name)
           n (count params)
           locals (zipmap params (mapv (fn [i] {[i] 1}) (range n)))
           deps (atom [[source params (pr-str form)]])
           obligations (atom [])
           res (check-pred-form namespace locals form n 0 (atom 2048) [] deps obligations)]
       (require! (= generation (ec.env/binding-generation)) :definition-changed)
       (let [common {:scope :integer-polynomial :compiler-proof-authority false
                     :assumptions [:integer-arguments :exact-integer-primitives :faithful-reflection]}
             conn (:conn opts)
             dep-list (vec (distinct @deps))]
         (cond
           (and (= :conditional (:status res)) (:used-cert? res) (seq @obligations) (:linear-base opts))
           (let [policy (if (contains? opts :policy) (:policy opts) kernel/propext)
                 verdict (replay-branch-obligations conn source dep-list @obligations (:linear-base opts) policy)]
             (require! (= generation (ec.env/binding-generation)) :definition-changed)
             (merge common verdict))

           (= :conditional (:status res))
           (let [base (assoc common :status :conditional
                             :method (if (:used-cert? res)
                                       :polynomial-branch-certificate
                                       :polynomial-normalization))]
             (if conn
               (let [dependencies (identity/hash dep-list)
                     profile (replay/profile-id (law/verifier-revision) {} 0)
                     key (identity/hash [:integer-polynomial-v1 source dependencies profile])
                     proof-hash (identity/hash [(:method base) dep-list])
                     [verdict cache _]
                     (law/record-verified! conn
                       {:key key :source source :library "" :theorem (ec.data.json/encode (name (:method base)))
                        :profile profile :dependencies dependencies
                        :depends-on (set (map first dep-list)) :proof proof-hash
                        :stamp [:integer-polynomial (:method base)]}
                       (fn [] [true base]))]
                 (assoc verdict :key key :profile profile :dependencies dependencies :proof proof-hash :cache cache))
               base))

           :else
           (merge common (dissoc res :used-cert?)))))
     (catch Exception e
       {:status :unknown :reason (or (:reason (ex-data e)) :resolution)
        :compiler-proof-authority false}))))

(defn validate-pass
  "Translation-validate a compiler pass (default `compiler.optimize/optimize-form-in`)
   against a live pure-integer function in the V01 fragment. Proves `(= raw opt)`
   for all integer inputs (with optional K08 kernel branch replay and K10 caching)
   and refutes faulty passes with a concrete counterexample."
  ([namespace name] (validate-pass namespace name nil))
  ([namespace name opts]
   (try
     (let [generation (ec.env/binding-generation)
           {:keys [params form]} (read-binding namespace name polynomial-ops)
           pass-fn (or (:pass-fn opts) optimize/optimize-form-in)
           pass-name (or (:pass-name opts) "compiler.optimize/optimize-form-in")
           opt-form (pass-fn form {} params)
           source (str namespace "/" name)
           n (count params)
           locals (zipmap params (mapv (fn [i] {[i] 1}) (range n)))
           deps (atom [[source params (pr-str form) (pr-str opt-form) pass-name]])
           obligations (atom [])
           eq-form (list '= form opt-form)
           res (check-pred-form namespace locals eq-form n 0 (atom 2048) [] deps obligations)]
       (require! (= generation (ec.env/binding-generation)) :definition-changed)
       (let [common {:scope :translation-validation :pass pass-name
                     :raw-form (pr-str form) :optimized-form (pr-str opt-form)
                     :changed? (not= form opt-form)
                     :assumptions [:v01-pure-integer-fragment :exact-integer-primitives :faithful-reflection]
                     :compiler-proof-authority false}
             conn (:conn opts)
             dep-list (vec (distinct @deps))]
         (cond
           (and (= :conditional (:status res)) (:used-cert? res) (seq @obligations) (:linear-base opts))
           (let [policy (if (contains? opts :policy) (:policy opts) kernel/propext)
                 verdict (replay-branch-obligations conn source dep-list @obligations (:linear-base opts) policy)]
             (require! (= generation (ec.env/binding-generation)) :definition-changed)
             (merge common verdict))

           (= :conditional (:status res))
           (let [base (assoc common :status :conditional
                             :method (if (:used-cert? res)
                                       :polynomial-branch-certificate
                                       :polynomial-normalization))]
             (if conn
               (let [dependencies (identity/hash dep-list)
                     profile (replay/profile-id (law/verifier-revision) {} 0)
                     key (identity/hash [:translation-validation-v1 source pass-name dependencies profile])
                     proof-hash (identity/hash [(:method base) dep-list])
                     [verdict cache _]
                     (law/record-verified! conn
                       {:key key :source source :library "" :theorem (ec.data.json/encode pass-name)
                        :profile profile :dependencies dependencies
                        :depends-on (set (map first dep-list)) :proof proof-hash
                        :stamp [:translation-validation pass-name (:method base)]}
                       (fn [] [true base]))]
                 (assoc verdict :key key :profile profile :dependencies dependencies :proof proof-hash :cache cache))
               base))

           (= :refuted (:status res))
           (assoc common :status :refuted :counterexample (:counterexample res)
                  :raw-value (:left res) :optimized-value (:right res))

           :else
           (merge common (dissoc res :used-cert?)))))
     (catch Exception e
       {:status :unknown :scope :translation-validation
        :reason (or (:reason (ex-data e)) :resolution)
        :compiler-proof-authority false}))))
