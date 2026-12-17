;; Pure-Enchant Compile-Time AST Optimizer (`compiler/optimize.ec`)
;;
;; Runs at build time inside `ecimg-gen` AFTER macroexpansion and BEFORE `vm.rs`
;; bytecode compilation, then gets cleanly shaken out of the final `.ecimg`!
;;
;; Because this pass is written in pure Enchant (`.ec` -> `.ec`), EVERY Enchant
;; backend (BEAM, Native, WASM) gets constant folding, dead-branch elimination,
;; and `do` flattening for free without growing the Rust runtime.

(ns compiler.optimize
  (:require [compiler.egraph :as egraph]))

(defn- const-atom? [x]
  (or (nil? x) (boolean? x) (number? x) (string? x) (keyword? x)))

(defn- truthy-const? [x]
  (and (not (nil? x)) (not= x false)))

;; Realizing an eduction runs the transducer. Rebuilding a tagged
;; literal after detaching its tag can also reorder visible entries.
(defn- eduction-form? [x]
  (let [kind (get x :__type)]
    (and (keyword? kind) (= kind :eduction))))

;; A binding may denote a callable at run time. A symbol in a pattern
;; can conservatively block a fold, even when the value is unknown.
(defn- binding-scope [m x]
  (cond
    (symbol? x) (assoc m x true)
    ;; The literal keyword tag introduces no symbols in a pattern.
    (map? x) (reduce binding-scope m (vec (if (eduction-form? x) (dissoc x :__type) x)))
    (sequential? x) (reduce binding-scope m x)
    :else m))

(defn- optimize-form-at [form depth scope]
  (if (>= depth 24)
    form
    (let [nd (+ depth 1)]
      (cond
        ;; Vectors: optimize each element
        (vector? form)
        (loop [i 0 acc []]
          (if (>= i (count form))
            acc
            (recur (+ i 1) (conj acc (optimize-form-at (nth form i) nd scope)))))

        ;; Preserve both the deferred computation and its entry order.
        (and (map? form) (eduction-form? form)) form

        ;; Maps: optimize keys and values
        (map? form)
        (let [entries (vec form)]
          (loop [i 0 acc {}]
            (if (>= i (count entries))
              acc
              (let [e (nth entries i)]
                (recur (+ i 1) (assoc acc (optimize-form-at (first e) nd scope) (optimize-form-at (second e) nd scope)))))))

        ;; Non-empty lists (special forms & calls)
        (and (list? form) (seq form))
        (let [op (first form)
              args (rest form)]
          (cond
            ;; Never descend into quoted data
            (= op 'quote)
            form

            ;; (do x) -> x, and flatten nested (do ...)
            (= op 'do)
            (let [opt-args (loop [xs (vec args) i 0 acc []]
                             (if (>= i (count xs))
                               acc
                               (let [e (optimize-form-at (nth xs i) nd scope)]
                                 (if (and (list? e) (= (first e) 'do))
                                   (recur xs (+ i 1) (into acc (rest e)))
                                   (recur xs (+ i 1) (conj acc e))))))]
              (cond
                (= (count opt-args) 0) nil
                (= (count opt-args) 1) (nth opt-args 0)
                :else (apply list 'do opt-args)))

            ;; Dead-branch elimination on (if test then else?)
            (= op 'if)
            (let [av (vec args)
                  n (count av)]
              (if (< n 2)
                form
                (let [test-e (optimize-form-at (nth av 0) nd scope)
                      then-e (optimize-form-at (nth av 1) nd scope)
                      else-e (if (>= n 3) (optimize-form-at (nth av 2) nd scope) nil)]
                  (if (const-atom? test-e)
                    (if (truthy-const? test-e) then-e else-e)
                    (if (>= n 3)
                      (list 'if test-e then-e else-e)
                      (list 'if test-e then-e))))))

            ;; (let [k v ...] body...) / (loop [k v ...] body...)
            (or (= op 'let) (= op 'let*) (= op 'loop) (= op 'loop*))
            (let [av (vec args)]
              (if (and (>= (count av) 1) (vector? (nth av 0)))
                (let [binds (nth av 0)
                      ;; Initializers see only earlier bindings.
                      result (loop [i 0 acc [] visible scope]
                               (if (>= (+ i 1) (count binds))
                                 [acc visible]
                                 (let [pat (nth binds i)
                                       init (optimize-form-at (nth binds (+ i 1)) nd visible)]
                                   (recur (+ i 2) (conj (conj acc pat) init)
                                          (binding-scope visible pat)))))
                      opt-binds (first result)
                      inner (second result)
                      opt-body (loop [i 1 acc []]
                                 (if (>= i (count av))
                                   acc
                                   (recur (+ i 1) (conj acc (optimize-form-at (nth av i) nd inner)))))]
                  (apply list op opt-binds opt-body))
                form))

            ;; Do not rewrite binding vectors inside fn / fn*
            (or (= op 'fn) (= op 'fn*))
            form

            ;; Regular function call: optimize args, then fold pure constant expressions!
            :else
            (let [opt-op (if (symbol? op) op (optimize-form-at op nd scope))
                  opt-args (loop [xs (vec args) i 0 acc []]
                             (if (>= i (count xs))
                               acc
                               (recur xs (+ i 1) (conj acc (optimize-form-at (nth xs i) nd scope)))))
                  n (count opt-args)]
              (cond
                ;; A local, capture or namespace binding takes precedence
                ;; over the primitive of the same name.
                (and (symbol? opt-op) (contains? scope opt-op))
                (apply list opt-op opt-args)

                ;; Constant-fold (name :foo) / (name "foo")
                (and (= opt-op 'name) (= n 1) (or (keyword? (nth opt-args 0)) (string? (nth opt-args 0))))
                (name (nth opt-args 0))

                ;; Constant-fold (not <const>)
                (and (= opt-op 'not) (= n 1) (const-atom? (nth opt-args 0)))
                (not (nth opt-args 0))

                ;; Constant-fold (boolean <const>)
                (and (= opt-op 'boolean) (= n 1) (const-atom? (nth opt-args 0)))
                (boolean (nth opt-args 0))

                ;; Constant-fold (String/downcase "...") and (String/upcase "...")
                (and (= opt-op 'String/downcase) (= n 1) (string? (nth opt-args 0)))
                (String/downcase (nth opt-args 0))

                (and (= opt-op 'String/upcase) (= n 1) (string? (nth opt-args 0)))
                (String/upcase (nth opt-args 0))

                ;; Constant-fold (str "a" "b" ...) when all args are const atoms
                (and (= opt-op 'str)
                     (> n 0)
                     (loop [i 0]
                       (if (>= i n)
                         true
                         (if (const-atom? (nth opt-args i))
                           (recur (+ i 1))
                           false))))
                (apply str opt-args)

                ;; Constant-fold binary integer arithmetic (+ - *)
                (and (= opt-op '+) (= n 2) (integer? (nth opt-args 0)) (integer? (nth opt-args 1)))
                (+ (nth opt-args 0) (nth opt-args 1))

                (and (= opt-op '-) (= n 2) (integer? (nth opt-args 0)) (integer? (nth opt-args 1)))
                (- (nth opt-args 0) (nth opt-args 1))

                (and (= opt-op '*) (= n 2) (integer? (nth opt-args 0)) (integer? (nth opt-args 1)))
                (* (nth opt-args 0) (nth opt-args 1))

                :else
                (apply list opt-op opt-args)))))

        :else form))))

(defn optimize-form-in [form namespace-scope patterns]
  (optimize-form-at form 0 (reduce binding-scope namespace-scope patterns)))

(defn optimize-form [form]
  (optimize-form-at form 0 {}))

(defn- algebraic-eligible? [form scope]
  (and (list? form)
       (seq form)
       (symbol? (first form))
       (not (contains? scope (first form)))
       (contains? #{'+ '- '* 'bit-xor 'bit-and 'bit-or 'not 'reverse} (first form))))

(defn- saturate-walk [form scope opts]
  (cond
    (algebraic-eligible? form scope)
    (let [res (egraph/superoptimize form (assoc opts :scope scope))]
      (optimize-form-at (:after res) 0 scope))

    (vector? form)
    (mapv #(saturate-walk % scope opts) form)

    (and (list? form) (seq form))
    (let [op (first form)
          args (rest form)]
      (cond
        (= op 'quote) form
        (or (= op 'let) (= op 'let*) (= op 'loop) (= op 'loop*))
        (let [av (vec args)]
          (if (and (>= (count av) 1) (vector? (nth av 0)))
            (let [binds (nth av 0)
                  [opt-binds inner]
                  (loop [i 0 acc [] visible scope]
                    (if (>= (+ i 1) (count binds))
                      [acc visible]
                      (let [pat (nth binds i)
                            init (saturate-walk (nth binds (+ i 1)) visible opts)]
                        (recur (+ i 2) (conj (conj acc pat) init)
                               (binding-scope visible pat)))))
                  opt-body (mapv #(saturate-walk % inner opts) (subvec av 1))]
              (apply list op opt-binds opt-body))
            form))
        (or (= op 'fn) (= op 'fn*)) form
        :else (apply list op (mapv #(saturate-walk % scope opts) args))))

    :else form))

(defn saturate-form-in
  "Run `optimize-form-in` followed by proof-producing E-Graph equality saturation
   over algebraic subexpressions, respecting `namespace-scope` and `patterns`."
  ([form namespace-scope patterns]
   (saturate-form-in form namespace-scope patterns {}))
  ([form namespace-scope patterns opts]
   (let [scope (reduce binding-scope namespace-scope patterns)
         folded (optimize-form-at form 0 scope)]
     (saturate-walk folded scope opts))))

(defn saturate-form
  "Superoptimize an Enchant form with `optimize-form` + E-Graph equality saturation."
  ([form] (saturate-form form {}))
  ([form opts] (saturate-form-in form {} [] opts)))

(defn optimize-form-with-proof
  "Optimize an Enchant form via `optimize-form` + E-Graph equality saturation and
   return `{:before :folded :after :changed? :cost-before :cost-after :proof :stats}`."
  ([form] (optimize-form-with-proof form {}))
  ([form opts]
   (let [folded (optimize-form form)
         sup (egraph/superoptimize folded opts)
         final (optimize-form (:after sup))]
     (assoc sup :before form :folded folded :after final :changed? (not= form final)))))
