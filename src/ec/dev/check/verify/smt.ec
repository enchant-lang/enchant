(ns ^:native ec.dev.check.verify.smt
  (:require [ec.dev.check.verify.kernel :as kernel]))

;; ============================================================================
;; ec.dev.check.verify.smt — Pure-Enchant DPLL(T) SMT Solver
;;
;; Self-contained pure-Enchant solver for:
;;   QF_UFLIA + McCarthy Maps (`get`/`assoc`/`dissoc`) + Disjoint Runtime Tags
;;   + Piecewise-Linear Conditionals (`if` / `when` / `and` / `or` / `=>`)
;;
;; Soundness guarantees:
;;   1. Every `:proven` result emits an explicit proof certificate independently
;;      verified by `ec.dev.check.verify.kernel/check-unsat`.
;;   2. Every `:refuted` (SAT) result is independently validated by concrete
;;      evaluation against the original input expressions; if cross-theory
;;      coupling or round limits leave a model unconfirmed, downgrades to
;;      `:unknown` instead of emitting a false refutation.
;; ============================================================================

(def ^:private cache (atom {}))
(def ^:private max-cache-entries 2048)
(def ^:private safe-int-limit 1000000000000)

(defn- safe-int? [x]
  (and (int? x) (<= (- 0 safe-int-limit) x safe-int-limit)))

;; ── Affine Arithmetic Helpers ───────────────────────────────────────────────

(defn- gcd [a b]
  (loop [x (abs a) y (abs b)]
    (if (= y 0) x (recur y (rem x y)))))

(defn- floor-div [a b]
  (if (> b 0)
    (let [q (quot a b) r (rem a b)]
      (if (and (not= r 0) (< a 0)) (- q 1) q))
    0))

(defn- ceil-div [a b]
  (- 0 (floor-div (- 0 a) b)))

(defn- coeff-add [a b scale]
  (reduce-kv
    (fn [m k v]
      (let [nv (+ (get m k 0) (* scale v))]
        (if (= nv 0) (dissoc m k) (assoc m k nv))))
    a
    b))

(defn- affine-add [a b scale]
  {:coeff (coeff-add (:coeff a) (:coeff b) scale)
   :const (+ (:const a) (* scale (:const b)))})

(defn- affine-scale [a k]
  (if (= k 0)
    {:coeff {} :const 0}
    {:coeff (reduce-kv (fn [m v c] (assoc m v (* k c))) {} (:coeff a))
     :const (* k (:const a))}))

(defn- tighten-le [coeff bound]
  (let [g (reduce (fn [acc [_ c]] (gcd acc c)) 0 coeff)]
    (if (<= g 1)
      {:coeff coeff :bound bound}
      {:coeff (reduce-kv (fn [m k c] (assoc m k (quot c g))) {} coeff)
       :bound (floor-div bound g)})))

;; ── Expression -> Kernel Problem Compiler ───────────────────────────────────

(defn- call-form?
  "True ONLY for list/seq invocation forms — NEVER data vectors `[...]`!"
  [e]
  (or (list? e) (seq? e)))

(defn- ground-lit? [e]
  (or (nil? e) (boolean? e) (int? e) (keyword? e) (string? e)))

(defn- map-read-key
  "Collision-proof string key preserving BOTH symbol and keyword namespaces."
  [m-sym k-kw]
  (str "\u0000get:" (pr-str m-sym) ":" (pr-str k-kw)))

(defn- expr->term
  "Compile a value expression to a canonical EUF/Map term. Throws on unsupported literals."
  [e]
  (cond
    (ground-lit? e) [:lit e]
    (symbol? e)     [:var e]
    (call-form? e)
    (let [op (first e)
          args (vec (rest e))]
      (cond
        (keyword? op)
        (if (= 1 (count args))
          [:get (expr->term (first args)) [:lit op]]
          (throw (ex-info "smt: keyword call expects 1 arg (2-arg default unsupported)" {:expr e})))

        (= op 'get)
        (if (= 2 (count args))
          [:get (expr->term (first args)) (expr->term (second args))]
          (throw (ex-info "smt: only 2-arg (get m k) supported in EUF/Map theory" {:expr e})))

        (= op 'assoc)
        (if (and (>= (count args) 3) (= 1 (rem (count args) 2)))
          (loop [m (expr->term (first args))
                 kvs (subvec args 1)]
            (if (empty? kvs)
              m
              (recur [:assoc m (expr->term (first kvs)) (expr->term (second kvs))]
                     (subvec kvs 2))))
          (throw (ex-info "smt: assoc requires odd arg count >= 3" {:expr e})))

        (= op 'dissoc)
        (if (>= (count args) 2)
          (loop [m (expr->term (first args))
                 ks (subvec args 1)]
            (if (empty? ks)
              m
              (recur [:dissoc m (expr->term (first ks))]
                     (subvec ks 1))))
          (throw (ex-info "smt: dissoc requires >= 2 args" {:expr e})))

        (or (symbol? op) (string? op))
        [:app op (mapv expr->term args)]

        :else
        (throw (ex-info "smt: unsupported term operator" {:expr e}))))
    :else
    (throw (ex-info "smt: unsupported value literal in term" {:expr e}))))

(defn- try-affine
  "Try to compile `e` as an affine linear integer expression `{:coeff {...} :const c}`."
  [e]
  (cond
    (int? e)    {:coeff {} :const e}
    (symbol? e) {:coeff {e 1} :const 0}
    (call-form? e)
    (let [op (first e)
          args (vec (rest e))]
      (cond
        (= op '+)
        (reduce (fn [acc x]
                  (when acc
                    (when-let [ax (try-affine x)]
                      (affine-add acc ax 1))))
                {:coeff {} :const 0}
                args)

        (= op '-)
        (case (count args)
          0 nil ;; 0-arg (-) is an arity error in Enchant
          1 (when-let [a (try-affine (first args))] (affine-scale a -1))
          (when-let [a0 (try-affine (first args))]
            (reduce (fn [acc x]
                      (when acc
                        (when-let [ax (try-affine x)]
                          (affine-add acc ax -1))))
                    a0
                    (subvec args 1))))

        (= op '*)
        (reduce (fn [acc x]
                  (when acc
                    (when-let [ax (try-affine x)]
                      (cond
                        (empty? (:coeff acc)) (affine-scale ax (:const acc))
                        (empty? (:coeff ax))  (affine-scale acc (:const ax))
                        :else nil))))
                {:coeff {} :const 1}
                args)

        (= op 'inc)
        (when (= 1 (count args))
          (when-let [a (try-affine (first args))]
            (affine-add a {:coeff {} :const 1} 1)))

        (= op 'dec)
        (when (= 1 (count args))
          (when-let [a (try-affine (first args))]
            (affine-add a {:coeff {} :const -1} 1)))

        ;; Collision-proof map-field scalar variable `(get m :ns/k)` or `(:ns/k m)`
        (or (and (= op 'get) (= 2 (count args)) (symbol? (first args)) (keyword? (second args)))
            (and (keyword? op) (= 1 (count args)) (symbol? (first args))))
        (let [m-sym (first args)
              k-kw  (if (keyword? op) op (second args))
              key-s (map-read-key m-sym k-kw)]
          {:coeff {key-s 1} :const 0})

        :else nil))
    :else nil))

(defn- find-ite
  "Find the first `(if c t e)` or 2-arg `(if c t)` inside a value expression."
  [e]
  (when (call-form? e)
    (let [op (first e)
          n  (count e)]
      (if (and (= op 'if) (or (= n 3) (= n 4)))
        e
        (some find-ite (rest e))))))

(defn- replace-subexpr [e target replacement]
  (cond
    (= e target) replacement
    (call-form? e) (apply list (map #(replace-subexpr % target replacement) e))
    (vector? e)    (mapv #(replace-subexpr % target replacement) e)
    :else          e))

(defn- simp-not [f]
  (cond
    (= :const (first f)) [:const (not (second f))]
    (= :not (first f))   (second f)
    :else                [:not f]))

(defn- simp-and [fs]
  (loop [rem fs acc []]
    (if (empty? rem)
      (case (count acc)
        0 [:const true]
        1 (first acc)
        [:and acc])
      (let [f (first rem)]
        (cond
          (= f [:const false]) [:const false]
          (= f [:const true])  (recur (rest rem) acc)
          (= :and (first f))   (recur (into (vec (second f)) (rest rem)) acc)
          :else                (recur (rest rem) (conj acc f)))))))

(defn- simp-or [fs]
  (loop [rem fs acc []]
    (if (empty? rem)
      (case (count acc)
        0 [:const false]
        1 (first acc)
        [:or acc])
      (let [f (first rem)]
        (cond
          (= f [:const true])  [:const true]
          (= f [:const false]) (recur (rest rem) acc)
          (= :or (first f))    (recur (into (vec (second f)) (rest rem)) acc)
          :else                (recur (rest rem) (conj acc f)))))))

(defn- register-atom! [state atom-def]
  (if-let [id (get (:ids @state) atom-def)]
    [:atom id]
    (let [id (count (:atoms @state))]
      (swap! state (fn [s]
                     (-> s
                         (update :atoms conj atom-def)
                         (assoc-in [:ids atom-def] id))))
      [:atom id])))

(defn- compile-le! [state a b strict?]
  (let [diff (affine-add a b -1)
        bound (- (if strict? -1 0) (:const diff))]
    (if (empty? (:coeff diff))
      [:const (<= 0 bound)]
      (let [t (tighten-le (:coeff diff) bound)]
        (register-atom! state {:kind :le :coeff (:coeff t) :bound (:bound t)})))))

;; Collect symbols explicitly used in numeric arithmetic vs EUF/non-int positions
(defn- collect-vars-in [e acc]
  (cond
    (symbol? e)    (conj acc e)
    (call-form? e) (reduce (fn [s x] (collect-vars-in x s)) acc (rest e))
    :else          acc))

(defn- scan-var-roles [e roles]
  (if-not (call-form? e)
    roles
    (let [op (first e)
          args (vec (rest e))]
      (cond
        (contains? #{'+ '- '* '< '<= '> '>= 'inc 'dec 'pos? 'neg? 'zero?} op)
        (let [vs (reduce (fn [s x] (collect-vars-in x s)) (:arith roles) args)]
          (reduce (fn [r x] (scan-var-roles x r)) (assoc roles :arith vs) args))

        (contains? #{'= 'not=} op)
        (let [has-non-int-lit? (some #(and (ground-lit? %) (not (int? %))) args)
              has-int-lit?     (some int? args)
              roles1 (if has-non-int-lit?
                       (update roles :euf into (filter symbol? args))
                       roles)
              roles2 (if (and has-int-lit? (not has-non-int-lit?))
                       (update roles1 :arith into (filter symbol? args))
                       roles1)]
          (reduce (fn [r x] (scan-var-roles x r)) roles2 args))

        (or (contains? #{'get 'assoc 'dissoc} op) (keyword? op))
        (let [vs (reduce (fn [s x] (collect-vars-in x s)) (:euf roles) args)]
          (reduce (fn [r x] (scan-var-roles x r)) (assoc roles :euf vs) args))

        :else
        (reduce (fn [r x] (scan-var-roles x r)) roles args)))))

(defn- explicit-arith-expr? [e arith-vars]
  (cond
    (int? e) true
    (symbol? e) (contains? arith-vars e)
    (call-form? e)
    (let [op (first e)]
      (or (contains? #{'+ '- '* 'inc 'dec} op)
          (and (or (= op 'get) (keyword? op))
               (boolean (some #(explicit-arith-expr? % arith-vars) (rest e))))))
    :else false))

(defn- compile-tag-pred! [state tag-kw pred-fn arg]
  (cond
    (ground-lit? arg) [:const (boolean (pred-fn arg))]
    (symbol? arg)     (register-atom! state {:kind :tag :var arg :tag tag-kw})
    :else             (throw (ex-info "smt: tag predicate requires symbol or literal" {:tag tag-kw :arg arg}))))

(defn- compile-eq-pair! [state lhs rhs]
  (let [ite (or (find-ite lhs) (find-ite rhs))]
    (if ite
      (let [c (second ite)
            t (nth ite 2)
            f (if (= 4 (count ite)) (nth ite 3) nil)
            cf (compile-formula! state c)
            b-yes (compile-eq-pair! state (replace-subexpr lhs ite t) (replace-subexpr rhs ite t))
            b-no  (compile-eq-pair! state (replace-subexpr lhs ite f) (replace-subexpr rhs ite f))]
        (simp-or [(simp-and [cf b-yes])
                  (simp-and [(simp-not cf) b-no])]))
      (let [a (try-affine lhs)
            b (try-affine rhs)
            arith-vars (:arith-vars @state)
            euf-vars   (:euf-vars @state)
            ;; Use LIA when both sides are affine AND at least one is explicitly arithmetic
            ;; AND neither side is a pure EUF-only var!
            lhs-euf-only? (and (symbol? lhs) (contains? euf-vars lhs) (not (contains? arith-vars lhs)))
            rhs-euf-only? (and (symbol? rhs) (contains? euf-vars rhs) (not (contains? arith-vars rhs)))
            use-lia? (and a b
                          (not lhs-euf-only?)
                          (not rhs-euf-only?)
                          (or (explicit-arith-expr? lhs arith-vars)
                              (explicit-arith-expr? rhs arith-vars)))
            ;; Shared EUF+LIA equality bridge: e.g. `(= x 0)` when `x` also appears in `(= x nil)`!
            shared-var-lit? (and use-lia?
                                 (or (and (symbol? lhs) (contains? euf-vars lhs) (int? rhs))
                                     (and (symbol? rhs) (contains? euf-vars rhs) (int? lhs))))]
        (cond
          shared-var-lit?
          ;; Both theories must agree on `x = k` (enables `[(= x nil)] => (not= x 0)`!).
          (let [lin (simp-and [(compile-le! state a b false)
                               (compile-le! state b a false)])
                eq  (register-atom! state {:kind :eq :lhs (expr->term lhs) :rhs (expr->term rhs)})]
            (simp-and [lin eq]))

          use-lia?
          (simp-and [(compile-le! state a b false)
                     (compile-le! state b a false)])

          :else
          (let [t1 (expr->term lhs)
                t2 (expr->term rhs)]
            (if (= t1 t2)
              [:const true]
              (register-atom! state {:kind :eq :lhs t1 :rhs t2}))))))))

(defn- compile-formula! [state e]
  (cond
    (boolean? e) [:const e]
    (nil? e)     [:const false]
    (symbol? e)  (register-atom! state {:kind :bool :var e})

    (call-form? e)
    (let [op (first e)
          args (vec (rest e))]
      (cond
        (= op 'not)
        (if (= 1 (count args))
          (simp-not (compile-formula! state (first args)))
          (throw (ex-info "smt: not requires exactly 1 argument" {:expr e})))

        (= op 'and)
        (simp-and (mapv #(compile-formula! state %) args))

        (= op 'or)
        (simp-or (mapv #(compile-formula! state %) args))

        (or (= op '=>) (= op 'implies))
        (if (= 2 (count args))
          (simp-or [(simp-not (compile-formula! state (first args)))
                    (compile-formula! state (second args))])
          (throw (ex-info "smt: => requires exactly 2 arguments" {:expr e})))

        (= op 'if)
        (if (or (= 2 (count args)) (= 3 (count args)))
          (let [c (compile-formula! state (first args))
                t (compile-formula! state (second args))
                f (compile-formula! state (if (= 3 (count args)) (nth args 2) false))]
            (simp-or [(simp-and [c t])
                      (simp-and [(simp-not c) f])]))
          (throw (ex-info "smt: if requires 2 or 3 arguments" {:expr e})))

        (= op 'when)
        (if (>= (count args) 2)
          (let [c (compile-formula! state (first args))
                ;; In Clojure, `(when c e1 ... ek)` returns `ek` when `c` is truthy
                t (compile-formula! state (last args))]
            (simp-and [c t]))
          (throw (ex-info "smt: when requires at least 2 arguments" {:expr e})))

        (= op 'pos?)   (if (= 1 (count args)) (compile-formula! state (list '> (first args) 0))
                         (throw (ex-info "smt: pos? requires 1 arg" {:expr e})))
        (= op 'neg?)   (if (= 1 (count args)) (compile-formula! state (list '< (first args) 0))
                         (throw (ex-info "smt: neg? requires 1 arg" {:expr e})))
        (= op 'zero?)  (if (= 1 (count args)) (compile-formula! state (list '= (first args) 0))
                         (throw (ex-info "smt: zero? requires 1 arg" {:expr e})))

        ;; Disjoint runtime tag predicates
        (= op 'nil?)
        (if (= 1 (count args))
          (let [a (first args)]
            (cond
              (ground-lit? a) [:const (nil? a)]
              (symbol? a)     (register-atom! state {:kind :tag :var a :tag :nil})
              :else           (compile-eq-pair! state a nil)))
          (throw (ex-info "smt: nil? requires 1 arg" {:expr e})))

        (= op 'some?)
        (if (= 1 (count args))
          (simp-not (compile-formula! state (list 'nil? (first args))))
          (throw (ex-info "smt: some? requires 1 arg" {:expr e})))

        (= op 'int?)     (if (= 1 (count args)) (compile-tag-pred! state :int int? (first args))
                           (throw (ex-info "smt: int? requires 1 arg" {:expr e})))
        (= op 'boolean?) (if (= 1 (count args)) (compile-tag-pred! state :bool boolean? (first args))
                           (throw (ex-info "smt: boolean? requires 1 arg" {:expr e})))
        (= op 'map?)     (if (= 1 (count args)) (compile-tag-pred! state :map map? (first args))
                           (throw (ex-info "smt: map? requires 1 arg" {:expr e})))
        (= op 'keyword?) (if (= 1 (count args)) (compile-tag-pred! state :kw keyword? (first args))
                           (throw (ex-info "smt: keyword? requires 1 arg" {:expr e})))
        (= op 'string?)  (if (= 1 (count args)) (compile-tag-pred! state :str string? (first args))
                           (throw (ex-info "smt: string? requires 1 arg" {:expr e})))

        ;; Comparisons (<, <=, >, >=) — lift 2-arg and 3-arg `if` cleanly
        (contains? #{'< '<= '> '>=} op)
        (cond
          (< (count args) 2)
          (throw (ex-info "smt: comparison requires at least 2 arguments" {:expr e}))

          (> (count args) 2)
          (simp-and (mapv (fn [i]
                            (compile-formula! state (list op (nth args i) (nth args (+ i 1)))))
                          (range (- (count args) 1))))

          :else
          (let [lhs (first args)
                rhs (second args)
                ite (or (find-ite lhs) (find-ite rhs))]
            (if ite
              (let [c (second ite)
                    t (nth ite 2)
                    f (if (= 4 (count ite)) (nth ite 3) nil)
                    cf (compile-formula! state c)
                    b-yes (compile-formula! state (list op (replace-subexpr lhs ite t) (replace-subexpr rhs ite t)))
                    b-no  (compile-formula! state (list op (replace-subexpr lhs ite f) (replace-subexpr rhs ite f)))]
                (simp-or [(simp-and [cf b-yes])
                          (simp-and [(simp-not cf) b-no])]))
              (let [a (try-affine lhs)
                    b (try-affine rhs)]
                (if (and a b)
                  (case op
                    <= (compile-le! state a b false)
                    <  (compile-le! state a b true)
                    >= (compile-le! state b a false)
                    >  (compile-le! state b a true))
                  (throw (ex-info "smt: non-linear arithmetic comparison outside QF_UFLIA" {:expr e})))))))

        ;; Equality / Disequality with full Clojure multi-arg semantics
        (= op '=)
        (cond
          (= 0 (count args)) (throw (ex-info "smt: = requires at least 1 arg" {:expr e}))
          (= 1 (count args)) [:const true]
          (= 2 (count args)) (compile-eq-pair! state (first args) (second args))
          :else
          (simp-and (mapv (fn [i]
                            (compile-eq-pair! state (nth args i) (nth args (+ i 1))))
                          (range (- (count args) 1)))))

        (= op 'not=)
        (cond
          (= 0 (count args)) (throw (ex-info "smt: not= requires at least 1 arg" {:expr e}))
          (= 1 (count args)) [:const false]
          :else
          (simp-not (compile-formula! state (apply list '= args))))

        ;; Safe uninterpreted-Boolean abstraction for opaque assumptions ONLY
        (:abstract-opaque? @state)
        (do
          (swap! state assoc :used-abstraction? true)
          (register-atom! state {:kind :bool :var (str "\u0000opaque:" (pr-str e))}))

        :else
        (throw (ex-info "smt: unsupported formula form" {:expr e}))))

    :else
    (throw (ex-info "smt: unsupported formula literal" {:expr e}))))

(defn compile-problem
  "Compile Enchant boolean formulas `exprs` into a canonical kernel problem
   `{:atoms [...] :formulas [...]}`.
   Optional `opts`: `{:abstract-assumptions-up-to N}` safely abstracts opaque
   predicates in the first `N` assumption formulas as uninterpreted Booleans."
  ([exprs] (compile-problem exprs {}))
  ([exprs opts]
   (let [roles (reduce (fn [r e] (scan-var-roles e r)) {:arith #{} :euf #{}} exprs)
         state (atom {:atoms [] :ids {}
                      :arith-vars (:arith roles)
                      :euf-vars   (:euf roles)
                      :abstract-opaque? false
                      :used-abstraction? false})
         n-abs (or (:abstract-assumptions-up-to opts) 0)
         fs    (vec (map-indexed
                      (fn [idx e]
                        (swap! state assoc :abstract-opaque? (< idx n-abs))
                        (compile-formula! state e))
                      exprs))]
     {:atoms (:atoms @state)
      :formulas fs
      :used-abstraction? (:used-abstraction? @state)})))

;; ── Theory 1: Linear Integer Arithmetic (Fourier-Motzkin + Farkas Weights) ──

(defn- active-le-rows [atoms env]
  (reduce-kv
    (fn [rows id polarity]
      (let [a (nth atoms id)]
        (if (= :le (:kind a))
          (let [row (if polarity
                      (tighten-le (:coeff a) (:bound a))
                      (tighten-le (reduce-kv (fn [m k c] (assoc m k (- 0 c))) {} (:coeff a))
                                  (- (- 0 (:bound a)) 1)))]
            (conj rows (assoc row :weights {id 1})))
          rows)))
    []
    env))

(defn- combine-rows [pos-row neg-row var]
  (let [pa (get (:coeff pos-row) var)
        nb (- 0 (get (:coeff neg-row) var))
        g  (gcd pa nb)
        sp (if (> g 0) (quot nb g) nb)
        sn (if (> g 0) (quot pa g) pa)]
    (when (and (safe-int? sp) (safe-int? sn))
      (let [nc (coeff-add (coeff-add {} (:coeff pos-row) sp) (:coeff neg-row) sn)
            nb-bound (+ (* sp (:bound pos-row)) (* sn (:bound neg-row)))
            nw (coeff-add (coeff-add {} (:weights pos-row) sp) (:weights neg-row) sn)]
        (when (and (safe-int? nb-bound)
                   (every? (fn [[_ c]] (safe-int? c)) nc)
                   (every? (fn [[_ w]] (safe-int? w)) nw))
          {:coeff nc :bound nb-bound :weights nw})))))

(defn- find-contradiction [rows]
  (first (filter (fn [r] (and (empty? (:coeff r)) (< (:bound r) 0))) rows)))

(defn- choose-elim-var [rows vars]
  (first
    (reduce
      (fn [[best-v best-cost] v]
        (let [p (count (filter #(> (get (:coeff %) v 0) 0) rows))
              n (count (filter #(< (get (:coeff %) v 0) 0) rows))
              cost (* p n)]
          (if (< cost best-cost) [v cost] [best-v best-cost])))
      [nil 1000000000]
      vars)))

(defn- back-substitute-int [history orig-rows]
  (loop [rem (reverse history)
         asgn {}]
    (if (empty? rem)
      (if (every? (fn [r]
                    (let [lhs (reduce-kv (fn [s k c] (+ s (* c (get asgn k 0)))) 0 (:coeff r))]
                      (<= lhs (:bound r))))
                  orig-rows)
        {:sat true :model asgn}
        {:sat false :gap true})
      (let [{:keys [var rows]} (first rem)
            bounds (reduce
                     (fn [[lo hi] r]
                       (let [c (get (:coeff r) var 0)]
                         (if (= c 0)
                           [lo hi]
                           (let [rest-val (reduce-kv (fn [s k ck]
                                                       (if (= k var) s (+ s (* ck (get asgn k 0)))))
                                                     0
                                                     (:coeff r))
                                 rhs (- (:bound r) rest-val)]
                             (if (> c 0)
                               (let [u (floor-div rhs c)]
                                 [lo (if (nil? hi) u (min hi u))])
                               (let [l (ceil-div (- 0 rhs) (- 0 c))]
                                 [(if (nil? lo) l (max lo l)) hi]))))))
                     [nil nil]
                     rows)
            [lo hi] bounds]
        (if (and (some? lo) (some? hi) (> lo hi))
          {:sat false :gap true :var var :lo lo :hi hi}
          (let [val (cond
                      (and (nil? lo) (nil? hi)) 0
                      (nil? lo) (min 0 hi)
                      (nil? hi) (max 0 lo)
                      (and (<= lo 0) (<= 0 hi)) 0
                      (> lo 0) lo
                      :else hi)]
            (recur (rest rem) (assoc asgn var val))))))))

(defn- lia-check [atoms env row-limit]
  (let [orig-rows (active-le-rows atoms env)]
    (if (empty? orig-rows)
      {:status :sat :model {}}
      (if-let [bad (find-contradiction orig-rows)]
        {:status :unsat
         :proof {:rule :farkas :weights (mapv (fn [[id w]] [id w]) (:weights bad))}}
        (let [all-vars (vec (sort-by pr-str (set (mapcat #(keys (:coeff %)) orig-rows))))]
          (loop [rows orig-rows
                 vars (set all-vars)
                 history []]
            (if-let [bad (find-contradiction rows)]
              {:status :unsat
               :proof {:rule :farkas :weights (mapv (fn [[id w]] [id w]) (:weights bad))}}
              (if (empty? vars)
                (let [bs (back-substitute-int history orig-rows)]
                  (if (:sat bs)
                    {:status :sat :model (:model bs)}
                    {:status :unknown :reason :integer-gap :gap bs}))
                (let [v (choose-elim-var rows vars)
                      pos (filterv #(> (get (:coeff %) v 0) 0) rows)
                      neg (filterv #(< (get (:coeff %) v 0) 0) rows)
                      zero (filterv #(= (get (:coeff %) v 0) 0) rows)
                      next-count (+ (count zero) (* (count pos) (count neg)))]
                  (if (> next-count row-limit)
                    {:status :unknown :reason :lia-row-limit}
                    (let [combined (loop [ps pos out zero]
                                     (if (empty? ps)
                                       out
                                       (let [p (first ps)
                                             step-out (reduce (fn [acc n]
                                                                (when acc
                                                                  (when-let [cr (combine-rows p n v)]
                                                                    (conj acc cr))))
                                                              out
                                                              neg)]
                                         (if step-out
                                           (recur (rest ps) step-out)
                                           nil))))]
                      (if (nil? combined)
                        {:status :unknown :reason :lia-weight-overflow}
                        (recur combined (disj vars v) (conj history {:var v :rows rows}))))))))))))))

;; ── Theory 2: Congruence Closure (EUF) + McCarthy Map & Dissoc Axioms ───────

(defn- collect-terms [t acc]
  (if (or (not (vector? t)) (contains? acc t))
    acc
    (let [acc1 (conj acc t)]
      (case (first t)
        :get    (collect-terms (nth t 2) (collect-terms (second t) acc1))
        :assoc  (collect-terms (nth t 3) (collect-terms (nth t 2) (collect-terms (second t) acc1)))
        :dissoc (collect-terms (nth t 2) (collect-terms (second t) acc1))
        :app    (reduce (fn [a arg] (collect-terms arg a)) acc1 (nth t 2))
        acc1))))

(defn- distinct-ground-lits? [t1 t2]
  (and (= :lit (first t1)) (= :lit (first t2))
       (let [v1 (second t1) v2 (second t2)]
         (or (not= v1 v2)
             (not= (boolean? v1) (boolean? v2))
             (not= (int? v1) (int? v2))
             (not= (nil? v1) (nil? v2))
             (not= (keyword? v1) (keyword? v2))
             (not= (string? v1) (string? v2))))))

(defn- active-diseq-pair? [atoms env k1 k2]
  (boolean
    (some (fn [[id val]]
            (and (= val false)
                 (let [a (nth atoms id)]
                   (and (= :eq (:kind a))
                        (or (and (= (:lhs a) k1) (= (:rhs a) k2))
                            (and (= (:lhs a) k2) (= (:rhs a) k1)))))))
          env)))

(defn- euf-find-path [adj src dst]
  (if (= src dst)
    []
    (loop [queue [[src []]]
           visited #{src}]
      (if (empty? queue)
        nil
        (let [[cur path] (first queue)
              rest-q (subvec queue 1)
              nbrs (get adj cur [])]
          (if-let [hit (first (filter #(= (:to %) dst) nbrs))]
            (conj path hit)
            (let [[nq nv] (reduce (fn [[q v] e]
                                    (if (contains? v (:to e))
                                      [q v]
                                      [(conj q [(:to e) (conj path e)])
                                       (conj v (:to e))]))
                                  [rest-q visited]
                                  nbrs)]
              (recur nq nv))))))))

(defn- add-edge [adj a b step]
  (-> adj
      (update a (fnil conj []) {:to b :step step :flip? false})
      (update b (fnil conj []) {:to a :step step :flip? true})))

(defn- emit-path-steps [steps-so-far path]
  (loop [rem path
         steps steps-so-far
         chain-idx nil]
    (if (empty? rem)
      {:steps steps :last-idx chain-idx}
      (let [edge (first rem)
            {:keys [step flip?]} edge
            [steps1 edge-idx]
            (if (= :cong-derived (:kind step))
              (let [sub-res (reduce
                              (fn [[st idxs] sub-path]
                                (if (empty? (:path sub-path))
                                  (let [idx (count st)]
                                    [(conj st [:refl (:term sub-path)]) (conj idxs idx)])
                                  (let [r (emit-path-steps st (:path sub-path))]
                                    [(:steps r) (conj idxs (:last-idx r))])))
                              [steps []]
                              (:arg-paths step))
                    st2 (first sub-res)
                    arg-idxs (second sub-res)
                    c-idx (count st2)]
                [(conj st2 [:cong (:op step) arg-idxs]) c-idx])
              (let [idx (count steps)]
                [(conj steps step) idx]))
            [steps2 dir-idx]
            (if flip?
              [(conj steps1 [:sym edge-idx]) (count steps1)]
              [steps1 edge-idx])
            [steps3 next-chain]
            (if (nil? chain-idx)
              [steps2 dir-idx]
              [(conj steps2 [:trans chain-idx dir-idx]) (count steps2)])]
        (recur (rest rem) steps3 next-chain)))))

(defn- euf-check [atoms env]
  (let [eq-entries (keep (fn [[id v]]
                           (let [a (nth atoms id)]
                             (when (= :eq (:kind a))
                               {:id id :val v :lhs (:lhs a) :rhs (:rhs a)})))
                         env)]
    (if (empty? eq-entries)
      {:status :sat :adj {} :terms #{}}
      (let [terms (reduce (fn [acc {:keys [lhs rhs]}]
                            (collect-terms rhs (collect-terms lhs acc)))
                          #{}
                          eq-entries)
            adj0 (reduce (fn [adj {:keys [id val lhs rhs]}]
                           (if val
                             (add-edge adj lhs rhs [:premise id])
                             adj))
                         {}
                         eq-entries)
            ;; Iteratively peel McCarthy map & dissoc axioms (bounded; track cap!)
            [adj1 terms1 peel-capped?]
            (loop [adj adj0 cur-terms terms rounds 0]
              (if (>= rounds 16)
                [adj cur-terms true]
                (let [[next-adj next-terms]
                      (reduce
                        (fn [[a ts] t]
                          (if (= :get (first t))
                            (let [map-t (second t)
                                  k2    (nth t 2)]
                              (case (first map-t)
                                :assoc
                                (let [[_ m k1 v] map-t]
                                  (cond
                                    (= k1 k2)
                                    (if (some? (euf-find-path a t v))
                                      [a ts]
                                      [(add-edge a t v [:select-same m k1 v]) (collect-terms v ts)])

                                    (or (distinct-ground-lits? k1 k2)
                                        (active-diseq-pair? atoms env k1 k2))
                                    (let [peeled [:get m k2]]
                                      (if (some? (euf-find-path a t peeled))
                                        [a ts]
                                        [(add-edge a t peeled [:select-diff m k1 v k2])
                                         (collect-terms peeled ts)]))

                                    :else [a ts]))

                                :dissoc
                                (let [[_ m k1] map-t]
                                  (cond
                                    (= k1 k2)
                                    (let [nil-t [:lit nil]]
                                      (if (some? (euf-find-path a t nil-t))
                                        [a ts]
                                        [(add-edge a t nil-t [:dissoc-same m k1]) (conj ts nil-t)]))

                                    (or (distinct-ground-lits? k1 k2)
                                        (active-diseq-pair? atoms env k1 k2))
                                    (let [peeled [:get m k2]]
                                      (if (some? (euf-find-path a t peeled))
                                        [a ts]
                                        [(add-edge a t peeled [:dissoc-diff m k1 k2])
                                         (collect-terms peeled ts)]))

                                    :else [a ts]))

                                [a ts]))
                            [a ts]))
                        [adj cur-terms]
                        cur-terms)]
                  (if (and (= next-adj adj) (= next-terms cur-terms))
                    [adj cur-terms false]
                    (recur next-adj next-terms (+ rounds 1))))))
            ;; Fixed-point congruence closure (returns :unknown if round-capped!)
            compound-terms (filterv #(contains? #{:get :assoc :dissoc :app} (first %)) terms1)
            [adj-final cong-capped?]
            (loop [adj adj1 rounds 0]
              (if (>= rounds 12)
                [adj true]
                (let [next-adj
                      (reduce
                        (fn [a i]
                          (let [t1 (nth compound-terms i)]
                            (reduce
                              (fn [a2 j]
                                (let [t2 (nth compound-terms j)]
                                  (if (or (not= (first t1) (first t2))
                                          (and (= :app (first t1))
                                               (or (not= (second t1) (second t2))
                                                   (not= (count (nth t1 2)) (count (nth t2 2)))))
                                          (some? (euf-find-path a2 t1 t2)))
                                    a2
                                    (let [args1 (case (first t1)
                                                  :get    [(second t1) (nth t1 2)]
                                                  :assoc  [(second t1) (nth t1 2) (nth t1 3)]
                                                  :dissoc [(second t1) (nth t1 2)]
                                                  :app    (nth t1 2))
                                          args2 (case (first t2)
                                                  :get    [(second t2) (nth t2 2)]
                                                  :assoc  [(second t2) (nth t2 2) (nth t2 3)]
                                                  :dissoc [(second t2) (nth t2 2)]
                                                  :app    (nth t2 2))
                                          paths (mapv (fn [x y]
                                                        (if (= x y)
                                                          {:term x :path []}
                                                          (when-let [p (euf-find-path a2 x y)]
                                                            {:term x :path p})))
                                                      args1 args2)]
                                      (if (every? some? paths)
                                        (let [op (if (= :app (first t1)) [:app (second t1)] (first t1))]
                                          (add-edge a2 t1 t2 {:kind :cong-derived :op op :arg-paths paths}))
                                        a2)))))
                              a
                              (range (+ i 1) (count compound-terms)))))
                        adj
                        (range (count compound-terms)))]
                  (if (= next-adj adj)
                    [adj false]
                    (recur next-adj (+ rounds 1))))))
            diseq-hit (first
                        (keep (fn [{:keys [val lhs rhs]}]
                                (when (= val false)
                                  (when-let [p (euf-find-path adj-final lhs rhs)]
                                    {:lhs lhs :rhs rhs :path p})))
                              eq-entries))
            lits (filterv #(= :lit (first %)) terms1)
            lit-hit (when-not diseq-hit
                      (first
                        (for [i (range (count lits))
                              j (range (+ i 1) (count lits))
                              :let [l1 (nth lits i) l2 (nth lits j)]
                              :when (distinct-ground-lits? l1 l2)
                              :let [p (euf-find-path adj-final l1 l2)]
                              :when (some? p)]
                          {:lhs l1 :rhs l2 :path p})))]
        (cond
          (some? (or diseq-hit lit-hit))
          (let [hit (or diseq-hit lit-hit)
                steps (if (empty? (:path hit))
                        [[:refl (:lhs hit)]]
                        (:steps (emit-path-steps [] (:path hit))))]
            (if (> (count steps) 256)
              {:status :unknown :reason :congruence-step-limit}
              {:status :unsat :proof {:rule :congruence :steps steps}}))

          (or peel-capped? cong-capped?)
          {:status :unknown :reason :euf-round-limit}

          :else
          {:status :sat :adj adj-final :terms terms1})))))

;; ── Theory 3: Tag-Conflict Checker ──────────────────────────────────────────

(defn- tag-check [atoms env]
  (loop [rem (seq env)
         seen {}]
    (if (empty? rem)
      {:status :sat}
      (let [[id val] (first rem)
            a (nth atoms id)]
        (if (and (= val true) (= :tag (:kind a)))
          (let [v (:var a)
                t (:tag a)]
            (if-let [[prev-id prev-t] (get seen v)]
              (if (not= prev-t t)
                {:status :unsat :proof {:rule :tag-conflict :atom1 prev-id :atom2 id}}
                (recur (rest rem) seen))
              (recur (rest rem) (assoc seen v [id t]))))
          (recur (rest rem) seen))))))

;; ── DPLL(T) Core Search + Model Extraction & Independent Validation ─────────

(defn- find-unit-forced [formulas env]
  (letfn [(forced-true [f]
            (case (first f)
              :atom (when-not (contains? env (second f)) [(second f) true])
              :not  (forced-false (second f))
              :and  (some forced-true (second f))
              :or   (let [und (filterv #(not= false (kernel/eval-formula % env)) (second f))]
                      (when (= 1 (count und))
                        (forced-true (first und))))
              nil))
          (forced-false [f]
            (case (first f)
              :atom (when-not (contains? env (second f)) [(second f) false])
              :not  (forced-true (second f))
              :or   (some forced-false (second f))
              :and  (let [und (filterv #(not= true (kernel/eval-formula % env)) (second f))]
                      (when (= 1 (count und))
                        (forced-false (first und))))
              nil))]
    (some forced-true formulas)))

(defn- pick-unassigned-atom [formulas env]
  (letfn [(find-in [f]
            (case (first f)
              :atom (when-not (contains? env (second f)) (second f))
              :not  (find-in (second f))
              :and  (some find-in (second f))
              :or   (some find-in (second f))
              nil))]
    (some (fn [f]
            (when (nil? (kernel/eval-formula f env))
              (find-in f)))
          formulas)))

(defn- unpack-map-read-keys [m]
  ;; Reconstruct `{m-sym {:ns/k val}}` from collision-proof `\u0000get:...` keys.
  (reduce-kv
    (fn [acc k v]
      (if (and (string? k) (ec.str/starts-with? k "\u0000get:"))
        (let [rest-s (subs k 5)
              idx (ec.str/index-of rest-s ":")]
          (if (and idx (> idx 0))
            (let [m-sym (first (ec.edn/read-string-all (subs rest-s 0 idx)))
                  k-kw  (first (ec.edn/read-string-all (subs rest-s (+ idx 1))))]
              (assoc-in acc [m-sym k-kw] v))
            acc))
        (if (and (string? k) (ec.str/starts-with? k "\u0000opaque:"))
          acc
          (assoc acc k v))))
    {}
    m))

(defn- extract-model [atoms env lia-model euf-res]
  (let [;; 1. Unpack LIA integer + map-field assignments
        m0 (unpack-map-read-keys (or lia-model {}))
        ;; 2. Assign EUF variables (connected to literals, or distinct fresh class keywords!)
        adj (or (:adj euf-res) {})
        terms (or (:terms euf-res) #{})
        lits (filterv #(= :lit (first %)) terms)
        vars (filterv #(= :var (first %)) terms)
        [m1 _]
        (reduce
          (fn [[m next-cid] vt]
            (let [v (second vt)]
              (if (contains? m v)
                [m next-cid]
                (if-let [lit (first (filter #(some? (euf-find-path adj vt %)) lits))]
                  [(assoc m v (second lit)) next-cid]
                  ;; Assign a fresh distinct keyword shared across this equivalence class!
                  (let [cls-val (keyword (str "euf-" next-cid))
                        peers (filterv #(some? (euf-find-path adj vt %)) vars)
                        m-upd (reduce (fn [mm pt] (assoc mm (second pt) cls-val))
                                      (assoc m v cls-val)
                                      peers)]
                    [m-upd (+ next-cid 1)])))))
          [m0 0]
          vars)
        ;; 3. Apply Boolean and Tag atoms ONLY when consistent (no cross-kind clobbering!)
        m2 (reduce-kv
             (fn [m id val]
               (let [a (nth atoms id)]
                 (case (:kind a)
                   :bool (let [v (:var a)]
                           (if (or (and (string? v) (ec.str/starts-with? v "\u0000"))
                                   (contains? m v))
                             m
                             (assoc m v val)))
                   :tag  (let [v (:var a)]
                           (if (and val (not (contains? m v)))
                             (assoc m v (case (:tag a)
                                          :nil  nil
                                          :int  0
                                          :bool true
                                          :map  {}
                                          :vec  []
                                          :kw   :k
                                          :str  ""
                                          nil))
                             m))
                   m)))
             m1
             env)]
    m2))

;; ── Independent Concrete Model Validator (Zero False :refuted!) ─────────────

(defn- eval-in-model [expr model]
  (cond
    (ground-lit? expr) expr
    (symbol? expr)     (if (contains? model expr) (get model expr) (throw (ex-info "Missing assignment" {})))
    (call-form? expr)
    (let [op (first expr)
          args (vec (rest expr))]
      (cond
        (= op 'and)     (every? #(boolean (eval-in-model % model)) args)
        (= op 'or)      (boolean (some #(boolean (eval-in-model % model)) args))
        (= op 'not)     (not (boolean (eval-in-model (first args) model)))
        (or (= op '=>) (= op 'implies))
                        (or (not (boolean (eval-in-model (first args) model)))
                            (boolean (eval-in-model (second args) model)))
        (= op 'if)      (if (eval-in-model (first args) model)
                          (eval-in-model (second args) model)
                          (if (= 3 (count args)) (eval-in-model (nth args 2) model) nil))
        (= op 'when)    (when (eval-in-model (first args) model) (eval-in-model (last args) model))
        (= op '+)       (reduce + 0 (map #(eval-in-model % model) args))
        (= op '-)       (let [vs (mapv #(eval-in-model % model) args)]
                          (if (= 1 (count vs)) (- 0 (first vs)) (apply - vs)))
        (= op '*)       (reduce * 1 (map #(eval-in-model % model) args))
        (= op 'inc)     (+ (eval-in-model (first args) model) 1)
        (= op 'dec)     (- (eval-in-model (first args) model) 1)
        (= op 'pos?)    (> (eval-in-model (first args) model) 0)
        (= op 'neg?)    (< (eval-in-model (first args) model) 0)
        (= op 'zero?)   (= (eval-in-model (first args) model) 0)
        (= op '<)       (apply < (map #(eval-in-model % model) args))
        (= op '<=)      (apply <= (map #(eval-in-model % model) args))
        (= op '>)       (apply > (map #(eval-in-model % model) args))
        (= op '>=)      (apply >= (map #(eval-in-model % model) args))
        (= op '=)       (apply = (map #(eval-in-model % model) args))
        (= op 'not=)    (not (apply = (map #(eval-in-model % model) args)))
        (= op 'nil?)    (nil? (eval-in-model (first args) model))
        (= op 'some?)   (some? (eval-in-model (first args) model))
        (= op 'int?)    (int? (eval-in-model (first args) model))
        (= op 'boolean?)(boolean? (eval-in-model (first args) model))
        (= op 'map?)    (map? (eval-in-model (first args) model))
        (= op 'keyword?)(keyword? (eval-in-model (first args) model))
        (= op 'string?) (string? (eval-in-model (first args) model))
        (= op 'get)     (let [m (eval-in-model (first args) model)
                              k (eval-in-model (second args) model)]
                          (if (map? m) (get m k) nil))
        (= op 'assoc)   (let [m (eval-in-model (first args) model)
                              m0 (if (map? m) m {})]
                          (apply assoc m0 (map #(eval-in-model % model) (subvec args 1))))
        (= op 'dissoc)  (let [m (eval-in-model (first args) model)
                              m0 (if (map? m) m {})]
                          (apply dissoc m0 (map #(eval-in-model % model) (subvec args 1))))
        (keyword? op)   (let [m (eval-in-model (first args) model)]
                          (if (map? m) (get m op) nil))
        :else (throw (ex-info "Unsupported replay call" {:op op}))))
    :else (throw (ex-info "Unsupported replay term" {}))))

(defn- validate-model-against-exprs
  "Concretely verify that EVERY expression in `exprs` evaluates to truthy on `model`.
   Returns true iff verified, false if any expression fails or cannot be concretely verified."
  [exprs model]
  (try
    (every? (fn [e]
              (let [v (eval-in-model e model)]
                (and (not= v ::unverifiable) (boolean v))))
            exprs)
    (catch _ false)))

(defn solve-problem
  "Solve a canonical kernel `problem` `{:atoms [...] :formulas [...]}`.
   Enforces kernel depth/node limits so search limits downgrade cleanly to `:unknown`."
  ([problem] (solve-problem problem {}))
  ([problem opts]
   (let [atoms (:atoms problem)
         formulas (:formulas problem)
         node-limit (or (:node-limit opts) 2048)
         row-limit  (or (:row-limit opts) 256)
         max-depth  (or (:max-depth opts) 88)
         visited    (atom 0)]
     (letfn [(search [env depth]
               (cond
                 (> (swap! visited inc) node-limit)
                 {:status :unknown :reason :node-limit-exceeded}

                 (> depth max-depth)
                 {:status :unknown :reason :depth-limit-exceeded}

                 ;; 1. Boolean falsification
                 (some #(= false (kernel/eval-formula % env)) formulas)
                 {:status :unsat :proof {:rule :boolean}}

                 :else
                 ;; 2. Theory checks (Tag, EUF, LIA)
                 (let [t-res (tag-check atoms env)]
                   (if (= :unsat (:status t-res))
                     t-res
                     (let [e-res (euf-check atoms env)]
                       (cond
                         (= :unsat (:status e-res))   e-res
                         (= :unknown (:status e-res)) e-res
                         :else
                         (let [l-res (lia-check atoms env row-limit)]
                           (cond
                             (= :unsat (:status l-res)) l-res
                             ;; 3. If all formulas satisfied, return candidate model
                             (every? #(= true (kernel/eval-formula % env)) formulas)
                             (if (= :sat (:status l-res))
                               {:status :sat :model (extract-model atoms env (:model l-res) e-res)}
                               {:status :unknown :reason (:reason l-res)})
                             ;; 4. Unit propagation or case split
                             :else
                             (let [unit (find-unit-forced formulas env)
                                   [atom-id pref] (if unit unit [(pick-unassigned-atom formulas env) true])]
                               (if (nil? atom-id)
                                 {:status :unknown :reason :no-splittable-atom}
                                 (let [first-res (search (assoc env atom-id pref) (+ depth 1))]
                                   (case (:status first-res)
                                     :sat     first-res
                                     :unknown first-res
                                     :unsat
                                     (let [second-res (search (assoc env atom-id (not pref)) (+ depth 1))]
                                       (case (:status second-res)
                                         :sat     second-res
                                         :unknown second-res
                                         :unsat
                                         {:status :unsat
                                          :proof {:rule :split
                                                  :atom atom-id
                                                  :yes  (if pref (:proof first-res) (:proof second-res))
                                                  :no   (if pref (:proof second-res) (:proof first-res))}}))))))))))))))]
       (let [res (search {} 0)]
         (if (= :unsat (:status res))
           (let [checked (kernel/check-unsat problem (:proof res))]
             (if (:proved checked)
               {:status :unsat :proof (:proof res) :checked checked :nodes @visited}
               {:status :error :reason :kernel-rejected-proof :checked checked :nodes @visited}))
           (assoc res :nodes @visited)))))))

;; ── High-Level Modal API (`prove`, `check-sat`) ─────────────────────────────

(defn check-sat
  "Check satisfiability of Enchant formulas `exprs`. Cached by SHA-256 with bounded eviction."
  ([exprs] (check-sat exprs {}))
  ([exprs opts]
   (let [key-str (pr-str [exprs (select-keys opts [:node-limit :row-limit :abstract-assumptions-up-to])])
         digest  (ec.io.crypto/hex-encode (ec.io.crypto/sha256 key-str))
         hit     (when-not (:no-cache opts) (get @cache digest))]
     (if (and hit
              (try
                (let [fresh (compile-problem exprs opts)]
                  (and (= fresh (:problem hit))
                       (case (:status hit)
                         :sat (and (not (:used-abstraction? fresh))
                                   (validate-model-against-exprs exprs (:model hit)))
                         :unsat (:proved (kernel/check-unsat fresh (:proof hit)))
                         false)))
                (catch _ false)))
       (assoc hit :cached? true)
       (let [res (try
                   (let [prob (compile-problem exprs opts)
                         sol  (solve-problem prob opts)
                         ;; Validate SAT models concretely against original `exprs`!
                         ;; If abstracted assumptions were used or concrete check fails,
                         ;; downgrade honestly to `:unknown` (ZERO false `:refuted`!).
                         final-sol
                         (if (= :sat (:status sol))
                           (if (or (:used-abstraction? prob)
                                   (not (validate-model-against-exprs exprs (:model sol))))
                             {:status :unknown
                              :reason :model-unconfirmed
                              :candidate-model (:model sol)
                              :nodes (:nodes sol)}
                             sol)
                           sol)]
                     (assoc final-sol :problem prob :hash digest :cached? false))
                   (catch e
                     {:status :unknown
                      :reason :unsupported-fragment
                      :why (str (ex-message e))
                      :hash digest
                      :cached? false}))]
         (when (and (not (:no-cache opts)) (contains? #{:sat :unsat} (:status res)))
           (swap! cache (fn [entries]
                          (assoc (if (>= (count entries) max-cache-entries) {} entries) digest res))))
         res)))))

(defn prove
  "Prove that `assumptions` (vector of Enchant boolean expressions) entail `claim`.
   Pass `{:abstract-opaque-assumptions? true}` to safely abstract opaque predicates
   in assumptions (100% sound for UNSAT; SAT downgrades to :unknown)."
  ([assumptions claim] (prove assumptions claim {}))
  ([assumptions claim opts]
   (let [av    (vec assumptions)
         exprs (conj av (list 'not claim))
         sopts (if (:abstract-opaque-assumptions? opts)
                 (assoc opts :abstract-assumptions-up-to (count av))
                 opts)
         sol   (check-sat exprs sopts)]
     (case (:status sol)
       :unsat
       {:modality    :proven
        :engine      :pure-smt
        :certificate {:proof (:proof sol) :problem (:problem sol)}
        :checked     (:checked sol)
        :nodes       (:nodes sol)
        :hash        (:hash sol)
        :cached?     (:cached? sol)}

       :sat
       {:modality :refuted
        :engine   :pure-smt
        :witness  (:model sol)
        :nodes    (:nodes sol)
        :hash     (:hash sol)
        :cached?  (:cached? sol)}

       :error
       {:modality :error
        :engine   :pure-smt
        :reason   (:reason sol)
        :checked  (:checked sol)}

       {:modality :unknown
        :engine   :pure-smt
        :reason   (:reason sol)
        :why      (or (:why sol) (str "solver returned unknown: " (:reason sol)))}))))
