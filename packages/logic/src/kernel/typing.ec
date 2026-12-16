(ns logic.kernel.typing (:require [logic.kernel.memo :as memo] [logic.kernel.level :as level] [logic.kernel.conversion :as c]))

(declare infer infer-local)
(defn universe [env ctx t]
  (let [[op u] (c/whnf (c/in-scope env ctx) (infer env ctx t))]
    (c/ensure! (= :sort op) :expected-type {:term t})
    u))

;; Projection needs one constructor. Eta and structure recursor
;; reduction have stronger requirements and keep their own metadata.
(defn- projection [env ctx name idx obj]
  (let [[[op path us] args] (c/spine (c/whnf env (infer-local env ctx obj)))
        d (get (:defs env) name) ctor (get (:defs env) (:projection-ctor d))]
    (c/ensure! (and (= op :const) (= name path) ctor (int? idx)
                    (= (count args) (+ (:parameters d) (:indices d)))
                    (<= 0 idx) (< idx (:fields ctor))) :projection {:name name :index idx})
    (let [prop? (level/equivalent? :zero (level/substitute (zipmap (:params d) us) (:sort d)))
          base (reduce (fn [t a] (c/open env (nth t 2) a))
                       (c/instance ctor us (:type ctor)) (take (:parameters d) args))]
      (loop [t base i 0]
        (let [field (second t) body (nth t 2)]
          ;; A proof may expose only proofs. A dependent field can also
          ;; expose a previous witness through its type.
          (when (and prop? (or (= i idx) (seq (second (c/capture body)))))
            (c/ensure! (level/equivalent? :zero (universe env ctx field))
                       :projection-data {:name name :index i}))
          (if (= i idx) field
            (recur (c/open env body [:project name i obj]) (inc i))))))))

(defn- arguments [term]
  ;; Direct callers can supply raw terms. Check the entire left spine
  ;; before inferring its head, including partially applied functions.
  (loop [f term xs '()]
    (if (= :app (first f))
      (do (c/ensure! (and (vector? f) (= 3 (count f))) :term-shape {})
          (recur (second f) (cons (nth f 2) xs)))
      [f (vec xs)])))

;; Retain the current telescope while checking a nested application.
;; Application arguments stay in the same binder context. Remember
;; their types only when every argument has passed conversion.
(defn- application [env ctx term]
  (let [local (assoc env :ctx ctx :infer infer)
        scope (:scope-id env) cache (:inferred env)
        [f xs] (arguments term)]
    (loop [head f args xs ty (infer-local env ctx f) start 0 i 0 pending nil]
      (cond
        (= i (count args))
        (let [result (c/instantiate env ty args start i)]
          (if-let [[parent ys rest-type first-arg j domain key] (first pending)]
            (do
              (when key (memo/remember! cache key result))
              (c/ensure! (c/equal? local domain result) :argument-type {:expected domain :got result})
              (recur parent ys rest-type first-arg (inc j) (rest pending)))
            result))

        (= :pi (first ty))
        (let [domain (c/instantiate env (second ty) args start i)
              arg (nth args i) nested? (= :app (first arg))
              key (when (and nested? scope) [scope arg])
              got (if nested? (when key (memo/lookup cache key)) (infer-local env ctx arg))]
          (if got
            (do
              (c/ensure! (c/equal? local domain got) :argument-type {:expected domain :got got})
              (recur head args (nth ty 2) start (inc i) pending))
            (let [[g zs] (arguments arg)]
              (recur g zs (infer-local env ctx g) 0 0
                     (cons [head args (nth ty 2) start i domain key] pending)))))

        :else
        (let [pi (c/whnf env (c/instantiate env ty args start i))]
          (c/ensure! (= :pi (first pi)) :not-function {:fn head})
          (recur head args pi i i pending))))))

;; Check homogeneous binder prefixes iteratively. Each domain is still
;; checked in its own prefix. Reassemble products from the inside out.
(defn- telescope [env ctx term op]
  (loop [body term scope ctx saved '()]
    (if (= op (first body))
      (do (c/ensure! (and (vector? body) (= 3 (count body))) :term-shape {})
          (let [domain (second body) u (universe env scope domain)]
            (recur (nth body 2) (cons domain scope)
                   (cons (if (= :pi op) u domain) saved))))
      (if (= :pi op)
        [:sort (level/validate!
                 (reduce (fn [w u] (if (= w :zero) :zero [:imax u w]))
                         (universe env scope body) saved))]
        (reduce (fn [t domain] [:pi domain t]) (infer env scope body) saved)))))

(def ^:private nat-const [:const ["Nat"] []])
(def ^:private string-const [:const ["String"] []])
(def ^:private term-arity
  {:var 2 :sort 2 :const 3 :pi 3 :lambda 3 :app 3
   :let 4 :project 4 :shared 4 :nat 2 :string 2})

(defn- infer-term [env ctx t]
  (let [op (first t)]
    (c/ensure! (and (vector? t) (= (count t) (get term-arity op))) :term-shape {})
    (case op
      :shared (let [a (second t) b (nth t 2) v (nth t 3)]
                (if-let [[small args slots] (when-let [cache (:support env)] (c/restrict cache ctx b))]
                  (c/weaken (infer env small [:shared a args v]) slots)
                  (infer-local env ctx (c/realize env a b v))))
      :var (let [a (second t)]
             (c/ensure! (and (int? a) (<= 0 a) (< a (count ctx))) :scope {:index a})
             (let [entry (nth ctx a)]
               (c/lift (if (= :binding (first entry)) (second entry) entry) (inc a))))
      :string (let [a (second t)]
                (c/ensure! (and (string? a) (<= (count a) 1024)) :string-limit {})
                (let [ty (infer-local env ctx (c/string-term a))]
                  (c/ensure! (= ty string-const) :string-type {})
                  ty))
      :nat (let [a (second t)]
             (c/ensure! (and (string? a) (seq a) (or (= "0" a) (not= "0" (first a)))
                             (every? #(<= 48 % 57) (String/to_charlist a))
                             (c/natural-literals? env))
                        :natural {:literal a})
             nat-const)
      :sort [:sort (level/validate! [:succ (second t)])]
      :const (let [a (second t) d (get (:defs env) a)]
               (c/ensure! d :unknown-constant {:name a})
               (c/instance d (nth t 2) (:type d)))
      :pi (telescope env ctx t op)
      :lambda (telescope env ctx t op)
      :let (let [a (second t) b (nth t 2) v (nth t 3)]
             (universe env ctx a)
             (c/ensure! (c/equal? (assoc env :ctx ctx :infer infer) a (infer-local env ctx b)) :let-value {})
             ;; Keep the definition in the context. Substitute only into
             ;; the inferred result when leaving the local scope.
             (c/open env (infer env (cons [:binding a b] ctx) v) b))
      :app (application env ctx t)
      :project (projection env ctx (second t) (nth t 2) (nth t 3))
      (c/ensure! false :unsupported-constructor {:term t}))))

(defn- infer-local [env ctx t]
  (if-let [scope (:scope-id env)]
    (let [cache (:inferred env) key [scope t]]
      (or (memo/lookup cache key)
          (memo/remember! cache key (infer-term env ctx t))))
    (infer-term env ctx t)))

(defn infer [env ctx t]
  ;; Intern complete binder contexts at the entrance to each scope.
  ;; Recursive calls in the same context hash only the small scope ID
  ;; and term. Never inherit an ID across a binder or a conversion call.
  (infer-local (c/in-scope env ctx) ctx t))
