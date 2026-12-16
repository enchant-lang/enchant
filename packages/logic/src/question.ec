(ns logic.question)

;; Compile lexical binders into ordinary closures. Only answer/prove forces them.
(defn domain-rows [xs f]
  (if (or (sequential? xs) (set? xs))
    (vec (mapcat f xs))
    (throw (ex-info "Expected a finite collection" {:reason :no-enumerator}))))

(defn- nest [pairs leaf]
  (reduce (fn [body [x domain]]
            (list 'logic.question/domain-rows domain (list 'fn [x] body)))
          leaf (reverse pairs)))

(defn- check-names [xs]
  (when-not (and (every? symbol? xs) (= (count xs) (count (set xs))))
    (throw (ex-info "Expected distinct binder names" {:names xs}))))

(defn quantify [kind bindings body]
  (when-not (and (vector? bindings) (pos? (count bindings)) (even? (count bindings)))
    (throw (ex-info "Expected [name domain ...]" {:bindings bindings})))
  (let [pairs (partition 2 bindings) names (mapv first pairs)]
    (check-names names)
    {:kind kind :goal (list 'quote (list kind bindings body))
     :run (list 'fn [] (nest pairs (list 'vector (list 'vector names (list 'logic.question/decide body)))))}))

(defn- source? [form] (and (seq? form) (= 'in (first form))))
(defn- hole? [x] (and (symbol? x) (= "?" (first (str x)))))

(defn plan [columns clauses]
  (let [sources (filter source? clauses)
        pairs (mapv (fn [s] [(second s) (nth s 2 nil)]) sources)
        names (mapv first pairs)
        tests (remove source? clauses)]
    (check-names names)
    (when-not (and (vector? columns) (every? hole? names)
                   (every? #(= 3 (count %)) sources)
                   (every? (set names) columns))
      (throw (ex-info "Each projected ?name needs an (in ?name domain)" {:columns columns})))
    {:kind :query :goal (list 'quote (cons 'query (cons columns clauses)))
     :run (list 'fn [] (nest pairs (list 'if (cons 'and (map (fn [t] (list 'logic.question/decide t)) tests)) (list 'vector columns) [])))}))

(defn execute [p]
  (try
    (let [rows ((:run p))]
      (if (= :query (:kind p))
        {:completeness :complete :rows (set rows)}
        (let [universal (= :forall (:kind p))
              hits (filter (fn [[_ v]] (if universal (not v) v)) rows)]
          (merge {:scope :finite :checked (count rows)
                  :status (if (= universal (empty? hits)) :holds :refuted)}
                 (if (empty? hits) {}
                   {(if universal :counterexample :witness) (ffirst hits)})))))
    (catch Exception e
      {:status :unknown :completeness :incomplete
       :reason (or (:reason (ex-data e)) :evaluation-error)})))

(defn decide [x]
  (cond
    (or (true? x) (false? x) (nil? x)) x
    (and (map? x) (contains? #{:forall :exists} (:kind x)))
    (let [r (execute x)]
      (case (:status r)
        :holds true
        :refuted false
        (throw (ex-info "Undecided proposition" r))))
    :else (throw (ex-info "Expected a predicate" {:reason :non-boolean}))))
