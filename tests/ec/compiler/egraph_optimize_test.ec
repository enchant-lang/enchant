(ns test.ec.compiler.egraph-optimize-test
  (:require [compiler.egraph :as eg]
            [compiler.optimize :as opt]
            [dev.verify.affine :as affine]))

;; ── 1. Non-adjacent AC constant folding & cancellation (impossible for standard optimize-form!) ──
(let [raw '(+ (+ (+ x 1) 0) (+ 2 (- y y)))
      std (opt/optimize-form raw)
      res (opt/optimize-form-with-proof raw)]
  (assert (= raw std) "standard 1-pass optimize-form cannot simplify reassociated constants")
  (assert (= '(+ x 3) (:after res)) (str "expected (+ x 3), got " (pr-str (:after res))))
  (assert (:changed? res))
  (assert (< (:cost-after res) (:cost-before res)) "E-Graph must strictly reduce AST cost")
  (assert (seq (:proof res)) "E-Graph superoptimization must emit algebraic proof chain"))

;; ── 2. Automatic algebraic factoring (reduces multiplications!) ──
(let [raw '(+ (* x y) (* x z))
      res (opt/optimize-form-with-proof raw)]
  (assert (= '(* x (+ y z)) (:after res)) (str "expected (* x (+ y z)), got " (pr-str (:after res))))
  (assert (< (:cost-after res) (:cost-before res)))
  (assert (seq (:proof res))))

;; ── 3. Multiplicative zero, identity, cancellation, & stratified early-exit ──
(assert (= 0 (opt/saturate-form '(* (+ x y) (- z z)))))
(assert (= 0 (opt/saturate-form '(* (+ (* x 7) y) (- z z)))))
(assert (= 'x (opt/saturate-form '(* (+ x 0) 1))))
(assert (= 'x (opt/saturate-form '(- (+ x y) y))))
(assert (= 'x (opt/saturate-form '(+ (- x y) y))))
(assert (= 'x (opt/saturate-form '(+ (- (+ x 10) y) (- y 10)))))

;; ── 4. General pure rules (bitwise + involution) ──
(assert (= 0 (opt/saturate-form '(bit-xor a a) {:rules eg/default-general-rules})))
(assert (= 'xs (opt/saturate-form '(reverse (reverse xs)) {:rules eg/default-general-rules})))
(assert (= 'xs (opt/saturate-form '(bit-or (bit-xor a a) (reverse (reverse xs))) {:rules eg/default-general-rules})))

;; ── 5. Lexical shadowing safety: local binding of `+` must NOT be rewritten! ──
(let [shadowed '(let [+ (fn [a b] (* a b))] (+ x 0))
      out (opt/saturate-form shadowed)]
  (assert (= shadowed out) "lexically shadowed operator must never be rewritten"))

;; ── 6. Formal Lean-4 kernel translation validation (`ec prove --pass egraph`) ──
(defn target-messy [x y]
  (+ (+ (+ x 1) 0) (+ 2 (- y y))))

(defn target-factor [x y z]
  (+ (* x y) (* x z)))

(let [v1 (affine/validate-pass "test.ec.compiler.egraph-optimize-test" "target-messy"
           {:pass-fn opt/saturate-form-in
            :pass-name "compiler.optimize/saturate-form-in"})
      v2 (affine/validate-pass "test.ec.compiler.egraph-optimize-test" "target-factor"
           {:pass-fn opt/saturate-form-in
            :pass-name "compiler.optimize/saturate-form-in"})]
  (assert (= :conditional (:status v1)) (str "expected :conditional, got " (pr-str v1)))
  (assert (contains? #{"(+ x 3)" "(+ 3 x)"} (:optimized-form v1))
          (str "unexpected v1 optimized-form: " (pr-str (:optimized-form v1))))
  (assert (= :conditional (:status v2)) (str "expected :conditional, got " (pr-str v2)))
  (assert (contains? #{"(* x (+ y z))" "(* (+ y z) x)" "(* x (+ z y))" "(* (+ z y) x)"} (:optimized-form v2))
          (str "unexpected v2 optimized-form: " (pr-str (:optimized-form v2)))))

(println "ALL egraph_optimize_test checks passed!")
