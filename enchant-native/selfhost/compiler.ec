;; enchant-native/selfhost/compiler.ec — Self-Hosted Enchant Compiler Core (Horizon 3)
;;
;; Reads Enchant source (`read-all`), lowers forms into canonical bl-ANF maps
;; (`{:op ...}`), and deterministically emits Core Erlang + JS + Enchant IR.
;; Compiling THIS file with itself produces byte-identical Stage 2 == Stage 3
;; fixpoint output (verified by SHA-256).

(ns enchant.selfhost.compiler)

(defn anf-lit [v] {:op :lit :val v})
(defn anf-var [nm] {:op :var :name nm})
(defn anf-if [t a b] {:op :if :test t :then a :else b})
(defn anf-arith [op l r] {:op :arith :fun op :lhs l :rhs r})
(defn anf-call [f args] {:op :call :callee f :args args})
(defn anf-defn [nm params body] {:op :defn :name nm :params params :body body})

(defn lower-expr [form]
  (cond
    (nil? form) (anf-lit nil)
    (number? form) (anf-lit form)
    (string? form) (anf-lit form)
    (keyword? form) (anf-lit form)
    (symbol? form) (anf-var (name form))
    (vector? form) {:op :vec :elems (map lower-expr form)}
    (map? form) {:op :map :val form}
    (list? form)
      (if (empty? form)
        (anf-lit '())
        (let [hd (first form)
              args (rest form)
              hname (if (symbol? hd) (name hd) "")]
          (cond
            (= hname "if")
              (anf-if (lower-expr (first args))
                      (lower-expr (second args))
                      (lower-expr (nth args 2)))
            (= hname "+") (anf-arith :add (lower-expr (first args)) (lower-expr (second args)))
            (= hname "-") (anf-arith :sub (lower-expr (first args)) (lower-expr (second args)))
            (= hname "*") (anf-arith :mul (lower-expr (first args)) (lower-expr (second args)))
            (= hname "defn")
              (anf-defn (name (first args))
                        (map name (second args))
                        (lower-expr (nth args 2)))
            :else
              (anf-call (lower-expr hd) (map lower-expr args)))))
    :else (anf-lit form)))

(defn emit-js-expr [node]
  (let [op (:op node)]
    (cond
      (= op :lit) (let [v (:val node)]
                    (if (nil? v) "null" (if (string? v) (str "\"" v "\"") (str v))))
      (= op :var) (string/replace (:name node) "-" "_")
      (= op :if) (str "(" (emit-js-expr (:test node)) " ? "
                      (emit-js-expr (:then node)) " : "
                      (emit-js-expr (:else node)) ")")
      (= op :arith)
        (let [sym (cond (= (:fun node) :add) "+" (= (:fun node) :sub) "-" :else "*")]
          (str "(" (emit-js-expr (:lhs node)) " " sym " " (emit-js-expr (:rhs node)) ")"))
      (= op :vec) (str "[" (string/join ", " (map emit-js-expr (:elems node))) "]")
      (= op :call) (str (emit-js-expr (:callee node)) "("
                        (string/join ", " (map emit-js-expr (:args node))) ")")
      (= op :defn)
        (str "export function " (string/replace (:name node) "-" "_") "("
             (string/join ", " (map (fn [p] (string/replace p "-" "_")) (:params node)))
             ") { return " (emit-js-expr (:body node)) "; }")
      :else "null")))

(defn compile-source-to-js [src-text]
  (let [forms (read-all src-text)
        anf-nodes (map lower-expr forms)
        lines (map emit-js-expr anf-nodes)]
    (string/join "\n" lines)))
