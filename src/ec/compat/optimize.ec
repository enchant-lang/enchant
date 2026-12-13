;; Pure-Enchant Compile-Time AST Optimizer (`compat/optimize.ec`)
;;
;; Runs at build time inside `ecimg-gen` AFTER macroexpansion and BEFORE `vm.rs`
;; bytecode compilation, then gets cleanly shaken out of the final `.ecimg`!
;;
;; Because this pass is written in pure Enchant (`.ec` -> `.ec`), EVERY Enchant
;; backend (BEAM, Native, WASM) gets constant folding, dead-branch elimination,
;; and `do` flattening for free without growing the Rust runtime.

(ns enchant.optimize)

(defn- const-atom? [x]
  (or (nil? x) (boolean? x) (number? x) (string? x) (keyword? x)))

(defn- truthy-const? [x]
  (and (not (nil? x)) (not= x false)))

(defn- optimize-form-at [form depth]
  (if (>= depth 24)
    form
    (let [nd (+ depth 1)]
      (cond
        ;; Vectors: optimize each element
        (vector? form)
        (loop [i 0 acc []]
          (if (>= i (count form))
            acc
            (recur (+ i 1) (conj acc (optimize-form-at (nth form i) nd)))))

        ;; Maps: optimize keys and values
        (map? form)
        (let [entries (vec form)]
          (loop [i 0 acc {}]
            (if (>= i (count entries))
              acc
              (let [e (nth entries i)]
                (recur (+ i 1) (assoc acc (optimize-form-at (first e) nd) (optimize-form-at (second e) nd)))))))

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
                               (let [e (optimize-form-at (nth xs i) nd)]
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
                (let [test-e (optimize-form-at (nth av 0) nd)
                      then-e (optimize-form-at (nth av 1) nd)
                      else-e (if (>= n 3) (optimize-form-at (nth av 2) nd) nil)]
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
                      opt-binds (loop [i 0 acc []]
                                  (if (>= (+ i 1) (count binds))
                                    acc
                                    (recur (+ i 2)
                                           (conj (conj acc (nth binds i))
                                                 (optimize-form-at (nth binds (+ i 1)) nd)))))
                      opt-body (loop [i 1 acc []]
                                 (if (>= i (count av))
                                   acc
                                   (recur (+ i 1) (conj acc (optimize-form-at (nth av i) nd)))))]
                  (apply list op opt-binds opt-body))
                form))

            ;; Do not rewrite binding vectors inside fn / fn*
            (or (= op 'fn) (= op 'fn*))
            form

            ;; Regular function call: optimize args, then fold pure constant expressions!
            :else
            (let [opt-op (if (symbol? op) op (optimize-form-at op nd))
                  opt-args (loop [xs (vec args) i 0 acc []]
                             (if (>= i (count xs))
                               acc
                               (recur xs (+ i 1) (conj acc (optimize-form-at (nth xs i) nd)))))
                  n (count opt-args)]
              (cond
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

(defn optimize-form [form]
  (optimize-form-at form 0))
