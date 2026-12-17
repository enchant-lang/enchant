(ns logic.kernel.typing (:require [logic.kernel.memo :as memo] [logic.kernel.level :as level] [logic.kernel.conversion :as c]))

(declare infer infer-local)
(defn universe [env ctx t]
  (let [local (c/in-scope env ctx)
        [op u] (c/whnf local (infer-local local ctx t))]
    (when-not (= :sort op) (c/ensure! false :expected-type {:term t}))
    u))

;; Projection needs one constructor. Eta and structure recursor
;; reduction have stronger requirements and keep their own metadata.
(defn- projection [env ctx name idx obj]
  (let [[[op path us] args] (c/spine (c/whnf env (infer-local env ctx obj)))
        defs (:defs env)
        d (get defs name) ctor (get defs (:projection-ctor d))]
    (when-not (and (= op :const) (= name path) ctor (int? idx)
                   (= (count args) (+ (:parameters d) (:indices d)))
                   (<= 0 idx) (< idx (:fields ctor)))
      (c/ensure! false :projection {:name name :index idx}))
    (let [prop? (level/equivalent? :zero (level/substitute (zipmap (:params d) us) (:sort d)))
          base (reduce (fn [t a] (c/open env (nth t 2) a))
                       (c/instance-type env ctor us) (take (:parameters d) args))]
      (loop [t base i 0]
        (let [field (second t) body (nth t 2)]
          ;; A proof may expose only proofs. A dependent field can also
          ;; expose a previous witness through its type.
          (when (and prop? (or (= i idx) (seq (second (c/capture body)))))
            (when-not (level/equivalent? :zero (universe env ctx field))
              (c/ensure! false :projection-data {:name name :index i})))
          (if (= i idx) field
            (recur (c/open env body [:project name i obj]) (inc i))))))))

(defn- arguments [term]
  ;; Direct callers can supply raw terms. Check the entire left spine
  ;; before inferring its head, including partially applied functions.
  (let [op (nth term 0)]
    (if (= :app op)
      (do (when-not (and (vector? term) (= 3 (count term)))
            (throw (ex-info "Kernel rejected :term-shape" {:reason :term-shape})))
          (let [a (nth term 1) b (nth term 2)]
            (if (= :app (nth a 0))
              (loop [f a xs (cons b nil)]
                (let [op2 (nth f 0)]
                  (if (= :app op2)
                    (do (when-not (and (vector? f) (= 3 (count f)))
                          (throw (ex-info "Kernel rejected :term-shape" {:reason :term-shape})))
                        (recur (nth f 1) (cons (nth f 2) xs)))
                    [f (vec xs)])))
              [a [b]])))
      [term []])))

;; Retain the current telescope while checking a nested application.
;; Application arguments stay in the same binder context. Remember
;; their types only when every argument has passed conversion.
(defn- application [env ctx term]
  (let [base (c/in-scope env ctx)
        local (if (identical? (:infer base) infer) base (assoc base :infer infer))
        scope (c/env-scope-id base) cache (c/cache-inferred base)
        [f xs] (arguments term)]
    (loop [head f args xs ty (infer-local base ctx f) start 0 i 0 pending nil]
      (cond
        (= i (count args))
        (let [result (if (= start i) ty (c/instantiate base ty args start i))]
          (if-let [[parent ys rest-type first-arg j domain key] (first pending)]
            (do
              (when key (memo/remember! cache key result))
              (when-not (c/equal? local domain result)
                (c/ensure! false :argument-type {:expected domain :got result}))
              (recur parent ys rest-type first-arg (inc j) (rest pending)))
            result))

        (= :pi (nth ty 0))
        (let [dom-raw (nth ty 1)
              domain (if (= start i) dom-raw (c/instantiate base dom-raw args start i))
              arg (nth args i) nested? (= :app (nth arg 0))
              key (when (and nested? scope) [scope arg])
              got (if nested? (when key (memo/lookup cache key)) (infer-local base ctx arg))]
          (if got
            (do
              (when-not (c/equal? local domain got)
                (c/ensure! false :argument-type {:expected domain :got got}))
              (recur head args (nth ty 2) start (inc i) pending))
            (let [[g zs] (arguments arg)]
              (recur g zs (infer-local base ctx g) 0 0
                     (cons [head args (nth ty 2) start i domain key] pending)))))

        :else
        (let [pi (c/whnf base (if (= start i) ty (c/instantiate base ty args start i)))]
          (when-not (= :pi (nth pi 0))
            (c/ensure! false :not-function {:fn head}))
          (recur head args pi i i pending))))))

;; Check homogeneous binder prefixes iteratively. Each domain is still
;; checked in its own prefix. Reassemble products from the inside out.
(defn- telescope [env ctx term op]
  (loop [body term cur-env (c/in-scope env ctx) scope ctx saved nil]
    (if (= op (nth body 0))
      (do (when-not (and (vector? body) (= 3 (count body)))
            (c/ensure! false :term-shape {}))
          (let [domain (nth body 1) u (universe cur-env scope domain)]
            (recur (nth body 2) (c/under cur-env domain) (cons domain scope)
                   (cons (if (= :pi op) u domain) saved))))
      (if (= :pi op)
        [:sort (level/validate!
                 (reduce (fn [w u] (if (= w :zero) :zero [:imax u w]))
                         (universe cur-env scope body) saved))]
        (reduce (fn [t domain] [:pi domain t]) (infer-local cur-env scope body) saved)))))

(defn- standard-string-types? [env]
  (let [defs (:defs env)
        of-nat (get defs ["Char" "ofNat"])
        of-list (get defs ["String" "ofList"])
        cons-d (get defs ["List" "cons"])
        params (:params cons-d)
        u (when (= 1 (count params)) [:param (nth params 0)])]
    (and u
         (= [:pi [:const ["Nat"] []] [:const ["Char"] []]] (:type of-nat))
         (= [:pi [:app [:const ["List"] [:zero]] [:const ["Char"] []]] [:const ["String"] []]]
            (:type of-list))
         (= [:pi [:sort [:succ u]]
             [:pi [:var 0]
              [:pi [:app [:const ["List"] [u]] [:var 1]]
               [:app [:const ["List"] [u]] [:var 2]]]]]
            (:type cons-d)))))

(def ^:private nat-const [:const ["Nat"] []])
(def ^:private string-const [:const ["String"] []])

(defn- infer-term [env ctx t]
  (when-not (vector? t)
    (c/ensure! false :term-shape {}))
  (let [[op a b v] t
        n (count t)]
    (case op
      :app (do (when-not (= n 3) (c/ensure! false :term-shape {}))
               (application env ctx t))
      :pi (do (when-not (= n 3) (c/ensure! false :term-shape {}))
              (telescope env ctx t op))
      :lambda (do (when-not (= n 3) (c/ensure! false :term-shape {}))
                  (telescope env ctx t op))
      :sort (do (when-not (= n 2) (c/ensure! false :term-shape {}))
                [:sort (level/validate! [:succ a])])
      :shared (do (when-not (= n 4) (c/ensure! false :term-shape {}))
                  (if-let [[small args slots] (when-let [cache (c/cache-support env)] (c/restrict cache ctx b))]
                    (c/weaken (infer env small [:shared a args v]) slots)
                    (infer-local env ctx (c/realize env a b v))))
      :let (do (when-not (= n 4) (c/ensure! false :term-shape {}))
               (let [base (c/in-scope env ctx)
                     local (if (identical? (:infer base) infer) base (assoc base :infer infer))]
                 (universe base ctx a)
                 (when-not (c/equal? local a (infer-local base ctx b))
                   (c/ensure! false :let-value {}))
                 ;; Keep the definition in the context. Substitute only into
                 ;; the inferred result when leaving the local scope.
                 (let [binding [:binding a b]]
                   (c/open base (infer-local (c/under base binding) (cons binding ctx) v) b))))
      :project (do (when-not (= n 4) (c/ensure! false :term-shape {}))
                   (projection env ctx a b v))
      :nat (do (when-not (= n 2) (c/ensure! false :term-shape {}))
               (when-not (and (string? a) (pos? (count a)) (or (= "0" a) (not= "0" (first a)))
                              (every? #(<= 48 % 57) (String/to_charlist a))
                              (c/natural-literals? env))
                 (c/ensure! false :natural {:literal a}))
               nat-const)
      :string (do (when-not (= n 2) (c/ensure! false :term-shape {}))
                  (when-not (string? a)
                    (c/ensure! false :string-limit {}))
                  (let [len (count a)
                        std? (and (pos? len) (<= len 65536) (standard-string-types? env))]
                    (when-not (or std? (<= len 1024))
                      (c/ensure! false :string-limit {}))
                    (let [ty (infer-local env ctx (c/string-term (if std? "a" a)))]
                      (when-not (= ty string-const)
                        (c/ensure! false :string-type {}))
                      ty)))
      (c/ensure! false :term-shape {}))))

(defn- infer-const [env t]
  (when-not (= 3 (count t))
    (throw (ex-info "Kernel rejected :term-shape" {:reason :term-shape})))
  (let [a (nth t 1)
        d (get (:defs env) a)]
    (when-not d
      (throw (ex-info "Kernel rejected :unknown-constant" {:name a :reason :unknown-constant})))
    (c/instance-type env d (nth t 2))))

(defn- infer-var [env ctx t]
  (when-not (= 2 (count t))
    (throw (ex-info "Kernel rejected :term-shape" {:reason :term-shape})))
  (let [a (nth t 1)]
    (when-not (and (int? a) (<= 0 a) (< a (count ctx)))
      (throw (ex-info "Kernel rejected :scope" {:index a :reason :scope})))
    (let [entry (nth ctx a)
          ty (if (= :binding (nth entry 0)) (nth entry 1) entry)]
      (if (and (< a 45) (not= 0 (bit-and (c/env-closed-bits env ctx) (bit-shift-left 1 a))))
        ty
        (c/lift ty (inc a))))))

(defn- infer-miss [cache key env ctx t]
  (memo/remember! cache key (infer-term env ctx t)))

(defn- infer-local [env ctx t]
  (if (vector? t)
    (let [op (nth t 0)]
      (cond
        (= :const op) (infer-const env t)
        (= :var op) (infer-var env ctx t)
        (and (= :sort op) (= 2 (count t)) (= :zero (nth t 1))) '[:sort [:succ :zero]]
        :else
        (if-let [scope (c/env-scope-id env)]
          (let [cache (c/cache-inferred env) key [scope t]]
            (or (memo/lookup cache key)
                (infer-miss cache key env ctx t)))
          (infer-term env ctx t))))
    (infer-term env ctx t)))

(defn infer [env ctx t]
  ;; Intern complete binder contexts at the entrance to each scope.
  ;; Recursive calls in the same context hash only the small scope ID
  ;; and term. Never inherit an ID across a binder or a conversion call.
  (infer-local (c/in-scope env ctx) ctx t))
