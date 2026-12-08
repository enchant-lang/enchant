(ns ec.gpu-diff
  (:require [ec.spirv :as spirv]))

;; ============================================================================
;; ec.gpu-diff — Auto-Adjoint Differentiable SPIR-V 1.3 GPU Compiler (100% Pure Enchant)
;;
;; Zero PyTorch. Zero Triton. Zero LLVM.
;; Given any pure numeric Enchant AST over `:+`, `:-`, `:*`, `:/`, `:x`, `:scale`, `:bias`:
;;   1. `simplify-ast` folds constants and eliminates 0/1 algebraic identities
;;   2. `diff-ast` derives exact analytical symbolic partial derivatives
;;   3. `compile-differentiable-kernel` compiles `:fwd`, `:dx`, `:dscale`, `:dbias`
;;      into validated SPIR-V 1.3 GPU compute kernels via `ec.spirv/compile-expr-kernel`
;;   4. `train-gpu!` runs GPU-accelerated MSE gradient descent directly on Vulkan
;;      SSBOs (with transparent CPU fallback when no GPU is present).
;; ============================================================================

(defn- safe-div [num den]
  (if (not= den 0)
    (if (not= den 0.0)
      (/ num den)
      0.0)
    0.0))

(defn simplify-ast
  "Algebraically simplify a numeric Enchant expression AST."
  [node]
  (if (not (vector? node))
    node
    (let [op (nth node 0)
          a  (simplify-ast (nth node 1))
          b  (simplify-ast (nth node 2))]
      (cond
        (and (number? a) (number? b))
        (cond
          (= op :+) (+ (double a) (double b))
          (= op :-) (- (double a) (double b))
          (= op :*) (* (double a) (double b))
          (= op :/) (safe-div (double a) (double b))
          :else     [op a b])

        (= op :+)
        (cond
          (or (= a 0.0) (= a 0)) b
          (or (= b 0.0) (= b 0)) a
          :else [:+ a b])

        (= op :-)
        (cond
          (or (= b 0.0) (= b 0)) a
          :else [:- a b])

        (= op :*)
        (cond
          (or (= a 0.0) (= a 0) (= b 0.0) (= b 0)) 0.0
          (or (= a 1.0) (= a 1)) b
          (or (= b 1.0) (= b 1)) a
          :else [:* a b])

        (= op :/)
        (cond
          (or (= a 0.0) (= a 0)) 0.0
          (or (= b 1.0) (= b 1)) a
          :else [:/ a b])

        :else [op a b]))))

(defn diff-ast
  "Compute exact analytical symbolic derivative of numeric AST `node` w.r.t. `var-kw`."
  [node var-kw]
  (simplify-ast
    (cond
      (= node var-kw) 1.0
      (not (vector? node)) 0.0
      :else
      (let [op (nth node 0)
            a  (nth node 1)
            b  (nth node 2)
            da (diff-ast a var-kw)
            db (diff-ast b var-kw)]
        (cond
          (= op :+) [:+ da db]
          (= op :-) [:- da db]
          (= op :*) [:+ [:* da b] [:* a db]]
          (= op :/) [:/ [:- [:* da b] [:* a db]] [:* b b]]
          :else     (throw (str "ec.gpu-diff: unsupported op " op)))))))

(defn eval-ast
  "Pure CPU evaluator for a numeric Enchant AST (used for verification & fallback)."
  [node x scale bias]
  (cond
    (= node :x)     (double x)
    (= node :scale) (double scale)
    (= node :bias)  (double bias)
    (number? node)  (double node)
    (vector? node)
    (let [op (nth node 0)
          a  (eval-ast (nth node 1) x scale bias)
          b  (eval-ast (nth node 2) x scale bias)]
      (cond
        (= op :+) (+ a b)
        (= op :-) (- a b)
        (= op :*) (* a b)
        (= op :/) (safe-div a b)
        :else     (throw (str "ec.gpu-diff: unsupported op " op))))
    :else 0.0))

(defn compile-differentiable-kernel
  "Compile numeric Enchant `ast` into 4 validated SPIR-V 1.3 GPU compute kernels:
   `:fwd` (forward pass) and `:dx`, `:dscale`, `:dbias` (exact analytical adjoints)."
  ([ast] (compile-differentiable-kernel ast 64))
  ([ast local-size]
   (let [s-ast  (simplify-ast ast)
         dx-ast (diff-ast s-ast :x)
         ds-ast (diff-ast s-ast :scale)
         db-ast (diff-ast s-ast :bias)]
     {:ast        s-ast
      :dx-ast     dx-ast
      :ds-ast     ds-ast
      :db-ast     db-ast
      :local-size local-size
      :fwd        (spirv/compile-expr-kernel s-ast  local-size)
      :dx         (spirv/compile-expr-kernel dx-ast local-size)
      :dscale     (spirv/compile-expr-kernel ds-ast local-size)
      :dbias      (spirv/compile-expr-kernel db-ast local-size)})))

(defn train-gpu!
  "Train `(scale, bias)` on `(xs, ys)` via MSE gradient descent using the compiled
   differentiable SPIR-V kernel package `pkg` on Vulkan GPU (or CPU fallback).
   `opts` supports `{:init-scale 0.5 :init-bias 0.0 :lr 0.15 :steps 30}`."
  [pkg xs ys opts]
  (let [n       (count xs)
        sc0     (double (or (:init-scale opts) 0.5))
        bi0     (double (or (:init-bias  opts) 0.0))
        lr      (double (or (:lr         opts) 0.15))
        steps   (or (:steps opts) 30)
        info    (ec.gpu/info)
        gpu?    (:available info)
        lsz     (or (:local-size pkg) 64)
        groups  (max 1 (quot (+ n (- lsz 1)) lsz))]
    (if (not gpu?)
      (let [final (loop [step 0 sc sc0 bi bi0]
                    (if (>= step steps)
                      {:scale sc :bias bi :steps steps :gpu? false}
                      (let [grads (loop [k 0 acc-s 0.0 acc-b 0.0]
                                    (if (>= k n)
                                      [(safe-div (* 2.0 acc-s) (double n))
                                       (safe-div (* 2.0 acc-b) (double n))]
                                      (let [x   (nth xs k)
                                            err (- (eval-ast (:ast pkg) x sc bi) (nth ys k))
                                            ds  (eval-ast (:ds-ast pkg) x sc bi)
                                            db  (eval-ast (:db-ast pkg) x sc bi)]
                                        (recur (+ k 1)
                                               (+ acc-s (* err ds))
                                               (+ acc-b (* err db))))))]
                        (recur (+ step 1)
                               (- sc (* lr (first grads)))
                               (- bi (* lr (second grads)))))))]
        final)
      (let [padded-n (* groups lsz)
            xs-pad   (loop [v (vec xs)]
                       (if (< (count v) padded-n) (recur (conj v 0.0)) v))
            b-in     (ec.gpu/alloc-ssbo xs-pad)
            b-par    (ec.gpu/alloc-ssbo [sc0 bi0 0.0 0.0])
            b-out    (ec.gpu/alloc-ssbo (vec (repeat padded-n 0.0)))
            b-ds     (ec.gpu/alloc-ssbo (vec (repeat padded-n 0.0)))
            b-db     (ec.gpu/alloc-ssbo (vec (repeat padded-n 0.0)))]
        (try
          (loop [step 0 sc sc0 bi bi0]
            (if (>= step steps)
              {:scale sc :bias bi :steps steps :gpu? true :gpu (first (:gpus info))}
              (do
                (ec.gpu/patch-ssbo! b-par 0 [sc bi])
                (ec.gpu/dispatch! (:bytes (:fwd pkg))    [b-in b-par b-out] groups)
                (ec.gpu/dispatch! (:bytes (:dscale pkg)) [b-in b-par b-ds]  groups)
                (ec.gpu/dispatch! (:bytes (:dbias pkg))  [b-in b-par b-db]  groups)
                (let [preds (ec.gpu/read-ssbo b-out 0 n)
                      gds   (ec.gpu/read-ssbo b-ds  0 n)
                      gdb   (ec.gpu/read-ssbo b-db  0 n)
                      grads (loop [k 0 acc-s 0.0 acc-b 0.0]
                              (if (>= k n)
                                [(safe-div (* 2.0 acc-s) (double n))
                                 (safe-div (* 2.0 acc-b) (double n))]
                                (let [err (- (nth preds k) (nth ys k))]
                                  (recur (+ k 1)
                                         (+ acc-s (* err (nth gds k)))
                                         (+ acc-b (* err (nth gdb k)))))))]
                  (recur (+ step 1)
                         (- sc (* lr (first grads)))
                         (- bi (* lr (second grads))))))))
          (finally
            (ec.gpu/free-ssbo! b-in)
            (ec.gpu/free-ssbo! b-par)
            (ec.gpu/free-ssbo! b-out)
            (ec.gpu/free-ssbo! b-ds)
            (ec.gpu/free-ssbo! b-db)))))))
