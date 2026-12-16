(ns dev.verify.affine
  (:require [logic.lean :as lean] [logic.proof.term :as t] [logic.proof.query :as q]
            [logic.proof :as proof] [logic.proof.reconstruction :as r]))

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

(defn- resolve-one [namespace name]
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

(defn- verify [namespace assumptions conclusion base policy machine?]
  (try
    (let [{:keys [generation bindings query]} (resolve-query namespace assumptions conclusion)
          certificate (:certificate (proof/produce query))
          _ (require! (some? certificate) :no-certificate)
          model (if machine?
                  (r/check-machine base ["machineBound"] query certificate policy)
                  (r/check-affine base ["liveBound"] query certificate policy))
          current (resolve-query namespace assumptions conclusion)]
      (require! (and (= generation (:generation current)) (= query (:query current))
                     (every? true? (map #(identical? (:function %1) (:function %2))
                                        bindings (:bindings current)))) :definition-changed)
      (when (and machine? (= :checked (:status model)))
        (require! (matches-machine? (:bindings current) (:graph model) (:columns model)) :machine-statement))
      (require! (= generation (ec.env/binding-generation)) :definition-changed)
      {:status (if (= :checked (:status model)) :conditional :unknown)
       :generation generation :namespace namespace :scope :resolved-affine-implication
       :definitions (mapv #(dissoc % :function) bindings)
       :assumes (if machine?
                  [:integer-arguments :faithful-reflection :word-dispatch :exact-bigint-fallback]
                  [:integer-arguments :exact-integer-primitives :faithful-reflection])
       :model (if (and machine? (= :checked (:status model)))
                (assoc model :source-connection :matched-live-syntax) model)
       :compiler-proof-authority false})
    (catch Exception e
      {:status :unknown :reason (or (:reason (ex-data e)) :resolution)
       :compiler-proof-authority false})))

(defn check
  "Reconstruct an implication over live arithmetic forms. Conditional
   on integer inputs and exact primitive semantics. Never invoke the
   inspected code or reuse an earlier definition's result."
  [namespace assumptions conclusion base policy]
  (verify namespace assumptions conclusion base policy false))

(defn check-machine
  "Check the resolved predicates against signed word operations with
   arbitrary-precision fallback. The runtime implementation is assumed."
  [namespace assumptions conclusion base policy]
  (verify namespace assumptions conclusion base policy true))
