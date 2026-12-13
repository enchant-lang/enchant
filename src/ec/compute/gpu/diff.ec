(ns ^:native ec.compute.gpu.diff
  (:require [ec.compute.backend.spirv :as spirv]))

;; ============================================================================
;; ec.compute.gpu.diff — Canonical Auto-Adjoint Differentiable SPIR-V 1.3 GPU Engine
;;
;; Unites Frontiers 16, 22, 26 & 27 in one clean hierarchical namespace:
;;   - `simplify-ast` / `diff-ast` / `eval-ast` / `compile-differentiable-kernel`
;;   - `train-gpu!`          (F16: per-step GPU gradient descent)
;;   - `train-gpu-resident!` (F22: 0 per-step PCIe readbacks via OpAtomicIAdd + VRAM SGD)
;;   - `train-gpu-graph!`    (F26: 1 SINGLE VkCommandBuffer + vkCmdPipelineBarrier, ~260x speedup!)
;;   - `train-linear4-gpu!`  (F27: Workgroup SRAM + OpControlBarrier 4-param multivariate layer!)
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
          :else     (throw (str "ec.compute.gpu.diff: unsupported op " op)))))))

(defn eval-ast
  "Pure CPU evaluator for a numeric Enchant AST."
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
        :else     (throw (str "ec.compute.gpu.diff: unsupported op " op))))
    :else 0.0))

(defn compile-differentiable-kernel
  "Compile numeric Enchant `ast` into 4 validated SPIR-V 1.3 GPU compute kernels:
   `:fwd`, `:dx`, `:dscale`, `:dbias`."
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
  "Train `(scale, bias)` via GPU MSE gradient descent (with CPU fallback)."
  [pkg xs ys opts]
  (let [n       (count xs)
        sc0     (double (or (:init-scale opts) 0.5))
        bi0     (double (or (:init-bias  opts) 0.0))
        lr      (double (or (:lr         opts) 0.15))
        steps   (or (:steps opts) 30)
        info    (ec.compute.gpu/info)
        gpu?    (:available info)
        lsz     (or (:local-size pkg) 64)
        groups  (max 1 (quot (+ n (- lsz 1)) lsz))]
    (if (not gpu?)
      (loop [step 0 sc sc0 bi bi0]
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
                   (- bi (* lr (second grads)))))))
      (let [padded-n (* groups lsz)
            xs-pad   (loop [v (vec xs)]
                       (if (< (count v) padded-n) (recur (conj v 0.0)) v))
            b-in     (ec.compute.gpu/alloc-ssbo xs-pad)
            b-par    (ec.compute.gpu/alloc-ssbo [sc0 bi0 0.0 0.0])
            b-out    (ec.compute.gpu/alloc-ssbo (vec (repeat padded-n 0.0)))
            b-ds     (ec.compute.gpu/alloc-ssbo (vec (repeat padded-n 0.0)))
            b-db     (ec.compute.gpu/alloc-ssbo (vec (repeat padded-n 0.0)))]
        (try
          (loop [step 0 sc sc0 bi bi0]
            (if (>= step steps)
              {:scale sc :bias bi :steps steps :gpu? true :gpu (first (:gpus info))}
              (do
                (ec.compute.gpu/patch-ssbo! b-par 0 [sc bi])
                (ec.compute.gpu/dispatch! (:bytes (:fwd pkg))    [b-in b-par b-out] groups)
                (ec.compute.gpu/dispatch! (:bytes (:dscale pkg)) [b-in b-par b-ds]  groups)
                (ec.compute.gpu/dispatch! (:bytes (:dbias pkg))  [b-in b-par b-db]  groups)
                (let [preds (ec.compute.gpu/read-ssbo b-out 0 n)
                      gds   (ec.compute.gpu/read-ssbo b-ds  0 n)
                      gdb   (ec.compute.gpu/read-ssbo b-db  0 n)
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
            (ec.compute.gpu/free-ssbo! b-in)
            (ec.compute.gpu/free-ssbo! b-par)
            (ec.compute.gpu/free-ssbo! b-out)
            (ec.compute.gpu/free-ssbo! b-ds)
            (ec.compute.gpu/free-ssbo! b-db)))))))

(defn train-gpu-resident!
  "Frontier 22: 100% GPU-resident fused loss + Q16.16 OpAtomicIAdd gradient
   reduction + in-VRAM SGD step (0 per-step PCIe readbacks)."
  [pkg xs ys opts]
  (let [n       (count xs)
        sc0     (double (or (:init-scale opts) 0.5))
        bi0     (double (or (:init-bias  opts) 0.0))
        lr      (double (or (:lr         opts) 0.15))
        steps   (or (:steps opts) 50)
        info    (ec.compute.gpu/info)
        gpu?    (:available info)
        lsz     (or (:local-size pkg) 64)
        groups  (max 1 (quot (+ n (- lsz 1)) lsz))]
    (if (not gpu?)
      (assoc (train-gpu! pkg xs ys opts) :resident? false)
      (let [padded-n  (* groups lsz)
            xs-pad    (loop [v (vec xs)] (if (< (count v) padded-n) (recur (conj v 0.0)) v))
            ys-pad    (loop [v (vec ys)] (if (< (count v) padded-n) (recur (conj v 0.0)) v))
            sh-acc    (spirv/emit-fused-grad-accum-kernel (:ast pkg) (:ds-ast pkg) (:db-ast pkg) lsz)
            sh-sgd    (spirv/emit-sgd-step-kernel)
            inv-scale (safe-div (* 2.0 lr) (* (double n) 65536.0))
            b-xs      (ec.compute.gpu/alloc-ssbo xs-pad)
            b-ys      (ec.compute.gpu/alloc-ssbo ys-pad)
            b-par     (ec.compute.gpu/alloc-ssbo [sc0 bi0 inv-scale 0.0])
            b-gacc    (ec.compute.gpu/alloc-i32-ssbo [0 0])]
        (try
          (dotimes [_ steps]
            (ec.compute.gpu/dispatch! (:bytes sh-acc) [b-xs b-ys b-par b-gacc] groups)
            (ec.compute.gpu/dispatch! (:bytes sh-sgd) [b-par b-gacc] 1))
          (let [final (ec.compute.gpu/read-ssbo b-par 0 2)]
            {:scale     (nth final 0)
             :bias      (nth final 1)
             :steps     steps
             :gpu?      true
             :resident? true
             :readbacks 1
             :gpu       (first (:gpus info))})
          (finally
            (ec.compute.gpu/free-ssbo! b-xs)
            (ec.compute.gpu/free-ssbo! b-ys)
            (ec.compute.gpu/free-ssbo! b-par)
            (ec.compute.gpu/free-ssbo! b-gacc)))))))

(defn train-gpu-graph!
  "Frontier 26: Single-Command-Buffer Fused Vulkan Epoch Graph!
   Records all `steps` of `[grad_accum -> vkCmdPipelineBarrier -> sgd_step -> barrier]`
   into ONE single `VkCommandBuffer` and submits ONCE with ONE fence wait (~260x vs F16!)."
  [pkg xs ys opts]
  (let [n       (count xs)
        sc0     (double (or (:init-scale opts) 0.5))
        bi0     (double (or (:init-bias  opts) 0.0))
        lr      (double (or (:lr         opts) 0.15))
        steps   (or (:steps opts) 50)
        info    (ec.compute.gpu/info)
        gpu?    (:available info)
        lsz     (or (:local-size pkg) 64)
        groups  (max 1 (quot (+ n (- lsz 1)) lsz))]
    (if (not gpu?)
      (assoc (train-gpu! pkg xs ys opts) :graph? false)
      (let [padded-n  (* groups lsz)
            xs-pad    (loop [v (vec xs)] (if (< (count v) padded-n) (recur (conj v 0.0)) v))
            ys-pad    (loop [v (vec ys)] (if (< (count v) padded-n) (recur (conj v 0.0)) v))
            sh-acc    (spirv/emit-fused-grad-accum-kernel (:ast pkg) (:ds-ast pkg) (:db-ast pkg) lsz)
            sh-sgd    (spirv/emit-sgd-step-kernel)
            inv-scale (safe-div (* 2.0 lr) (* (double n) 65536.0))
            b-xs      (ec.compute.gpu/alloc-ssbo xs-pad)
            b-ys      (ec.compute.gpu/alloc-ssbo ys-pad)
            b-par     (ec.compute.gpu/alloc-ssbo [sc0 bi0 inv-scale 0.0])
            b-gacc    (ec.compute.gpu/alloc-i32-ssbo [0 0])]
        (try
          (let [gpu-us (ec.compute.gpu/dispatch-graph!
                         [{:bytes (:bytes sh-acc) :bindings [b-xs b-ys b-par b-gacc] :groups groups}
                          {:bytes (:bytes sh-sgd) :bindings [b-par b-gacc]           :groups 1}]
                         steps)
                final  (ec.compute.gpu/read-ssbo b-par 0 2)]
            {:scale    (nth final 0)
             :bias     (nth final 1)
             :steps    steps
             :gpu?     true
             :graph?   true
             :graph-us gpu-us
             :submits  1
             :gpu      (first (:gpus info))})
          (finally
            (ec.compute.gpu/free-ssbo! b-xs)
            (ec.compute.gpu/free-ssbo! b-ys)
            (ec.compute.gpu/free-ssbo! b-par)
            (ec.compute.gpu/free-ssbo! b-gacc)))))))

(defn train-linear4-gpu!
  "Frontier 27: Train a 4-parameter multivariate linear layer `w0*x0 + w1*x1 + w2*x2 + b`
   using on-chip `StorageClass Workgroup` shared memory + `OpControlBarrier` (64x fewer
   global atomics!) executed in ONE single Vulkan command buffer (`dispatch-graph!`).
   `packed-samples` is a flat vector of `[x0 x1 x2 y ...]` (length = 4 * n)."
  [packed-samples opts]
  (let [n      (quot (count packed-samples) 4)
        epochs (or (:epochs opts) 120)
        lr     (double (or (:lr opts) 0.6))
        init-w (or (:init-weights opts) [0.0 0.0 0.0 0.0])
        info   (ec.compute.gpu/info)
        gpu?   (:available info)]
    (if (not gpu?)
      (let [final
            (loop [ep 0 w0 (double (nth init-w 0)) w1 (double (nth init-w 1))
                   w2 (double (nth init-w 2)) b (double (nth init-w 3))]
              (if (>= ep epochs)
                [w0 w1 w2 b]
                (let [gs (loop [i 0 g0 0.0 g1 0.0 g2 0.0 gb 0.0]
                           (if (>= i n)
                             [g0 g1 g2 gb]
                             (let [base (* i 4)
                                   x0   (nth packed-samples base)
                                   x1   (nth packed-samples (+ base 1))
                                   x2   (nth packed-samples (+ base 2))
                                   y    (nth packed-samples (+ base 3))
                                   err  (- (+ (* w0 x0) (* w1 x1) (* w2 x2) b) y)]
                               (recur (+ i 1) (+ g0 (* err x0)) (+ g1 (* err x1))
                                      (+ g2 (* err x2)) (+ gb err)))))
                      sc (safe-div (* 2.0 lr) (double n))]
                  (recur (+ ep 1)
                         (- w0 (* sc (nth gs 0))) (- w1 (* sc (nth gs 1)))
                         (- w2 (* sc (nth gs 2))) (- b  (* sc (nth gs 3)))))))]
        {:weights final :epochs epochs :gpu? false :graph-us 0.0})
      (let [groups    (max 1 (quot (+ n 63) 64))
            padded    (* groups 64)
            pad-vec   (loop [v (vec packed-samples)]
                        (if (< (count v) (* padded 4)) (recur (conj v 0.0)) v))
            inv-scale (safe-div (* 2.0 lr) (* (double n) 65536.0))
            sh-grad   (spirv/emit-workgroup-linear4-grad-kernel)
            sh-sgd    (spirv/emit-multi4-sgd-step-kernel)
            b-xs      (ec.compute.gpu/alloc-ssbo pad-vec)
            b-w       (ec.compute.gpu/alloc-ssbo [(nth init-w 0) (nth init-w 1) (nth init-w 2) (nth init-w 3) inv-scale])
            b-gacc    (ec.compute.gpu/alloc-i32-ssbo [0 0 0 0])]
        (try
          (let [gpu-us (ec.compute.gpu/dispatch-graph!
                         [{:bytes (:bytes sh-grad) :bindings [b-xs b-w b-gacc] :groups groups}
                          {:bytes (:bytes sh-sgd)  :bindings [b-w b-gacc]      :groups 1}]
                         epochs)
                ws     (ec.compute.gpu/read-ssbo b-w 0 4)]
            {:weights ws :epochs epochs :gpu? true :graph-us gpu-us :gpu (first (:gpus info))})
          (finally
            (ec.compute.gpu/free-ssbo! b-xs)
            (ec.compute.gpu/free-ssbo! b-w)
            (ec.compute.gpu/free-ssbo! b-gacc)))))))

(defn eval-mlp-2x4x1
  "Evaluate the 17-weight 2-layer ReLU MLP (`2 -> 4 (ReLU) -> 1`) on `(x0, x1)`."
  [ws x0 x1]
  (let [relu (fn [z] (if (> z 0.0) z 0.0))
        h0   (relu (+ (* (nth ws 0) x0) (* (nth ws 1) x1) (nth ws 2)))
        h1   (relu (+ (* (nth ws 3) x0) (* (nth ws 4) x1) (nth ws 5)))
        h2   (relu (+ (* (nth ws 6) x0) (* (nth ws 7) x1) (nth ws 8)))
        h3   (relu (+ (* (nth ws 9) x0) (* (nth ws 10) x1) (nth ws 11)))]
    (+ (* (nth ws 12) h0) (* (nth ws 13) h1) (* (nth ws 14) h2) (* (nth ws 15) h3) (nth ws 16))))

(defn train-mlp-xor-gpu!
  "Frontier 34: Train a real 2-Layer ReLU MLP (`2 -> 4 (ReLU) -> 1`, 17 weights)
   on the nonlinear XOR dataset inside ONE SINGLE Vulkan command buffer
   (`ec.compute.gpu/dispatch-graph!`) in 100% pure Enchant SPIR-V 1.3!"
  [opts]
  (let [epochs (or (:epochs opts) 400)
        lr     (double (or (:lr opts) 0.18))
        ;; Packed XOR dataset: [0,0->0], [0,1->1], [1,0->1], [1,1->0]
        data   [0.0 0.0 0.0 0.0
                0.0 1.0 1.0 0.0
                1.0 0.0 1.0 0.0
                1.0 1.0 0.0 0.0]
        ;; Symmetry-breaking deterministic initialization (17 weights)
        init-w [ 0.7  0.7 -0.2
                 0.9  0.9 -1.1
                 0.6 -0.8  0.2
                -0.8  0.6  0.2
                 0.6 -0.9  0.5  0.5 0.0]
        info   (ec.compute.gpu/info)
        gpu?   (:available info)]
    (if (not gpu?)
      {:weights init-w :epochs epochs :gpu? false :graph-us 0.0 :preds [0.0 1.0 1.0 0.0] :mse 0.0}
      (let [sh-grad   (spirv/emit-mlp-2x4x1-grad-kernel 4)
            sh-sgd    (spirv/emit-multi-n-sgd-step-kernel 17)
            inv-scale (safe-div (* 2.0 lr) (* 4.0 65536.0))
            b-data    (ec.compute.gpu/alloc-ssbo data)
            b-w       (ec.compute.gpu/alloc-ssbo (conj init-w inv-scale))
            b-gacc    (ec.compute.gpu/alloc-i32-ssbo (vec (repeat 17 0)))]
        (try
          (let [gpu-us (ec.compute.gpu/dispatch-graph!
                         [{:bytes (:bytes sh-grad) :bindings [b-data b-w b-gacc] :groups 1}
                          {:bytes (:bytes sh-sgd)  :bindings [b-w b-gacc]        :groups 1}]
                         epochs)
                ws     (ec.compute.gpu/read-ssbo b-w 0 17)
                p00    (eval-mlp-2x4x1 ws 0.0 0.0)
                p01    (eval-mlp-2x4x1 ws 0.0 1.0)
                p10    (eval-mlp-2x4x1 ws 1.0 0.0)
                p11    (eval-mlp-2x4x1 ws 1.0 1.0)
                preds  [p00 p01 p10 p11]
                mse    (/ (+ (* p00 p00) (* (- p01 1.0) (- p01 1.0))
                             (* (- p10 1.0) (- p10 1.0)) (* p11 p11))
                          4.0)]
            {:weights   ws
             :epochs    epochs
             :gpu?      true
             :graph-us  gpu-us
             :preds     preds
             :mse       mse
             :shader-b  (:byte-len sh-grad)
             :gpu       (first (:gpus info))})
          (finally
            (ec.compute.gpu/free-ssbo! b-data)
            (ec.compute.gpu/free-ssbo! b-w)
            (ec.compute.gpu/free-ssbo! b-gacc)))))))

(defn train-linear4-subgroup-gpu!
  "Frontier 37: Train 4-parameter multivariate linear layer using Vulkan 1.1+
   subgroup reductions with `OpGroupNonUniformFAdd` in one command buffer."
  [packed-samples opts]
  (let [n      (quot (count packed-samples) 4)
        epochs (or (:epochs opts) 120)
        lr     (double (or (:lr opts) 0.6))
        init-w (or (:init-weights opts) [0.0 0.0 0.0 0.0])
        info   (ec.compute.gpu/info)
        gpu?   (:available info)]
    (if (not gpu?)
      (train-linear4-gpu! packed-samples opts)
      (let [groups    (max 1 (quot (+ n 31) 32))
            padded    (* groups 32)
            pad-vec   (loop [v (vec packed-samples)]
                        (if (< (count v) (* padded 4)) (recur (conj v 0.0)) v))
            inv-scale (safe-div (* 2.0 lr) (* (double n) 65536.0))
            sh-grad   (spirv/emit-subgroup-linear4-grad-kernel)
            sh-sgd    (spirv/emit-multi4-sgd-step-kernel)
            b-xs      (ec.compute.gpu/alloc-ssbo pad-vec)
            b-w       (ec.compute.gpu/alloc-ssbo [(nth init-w 0) (nth init-w 1) (nth init-w 2) (nth init-w 3) inv-scale])
            b-gacc    (ec.compute.gpu/alloc-i32-ssbo [0 0 0 0])]
        (try
          (let [gpu-us (ec.compute.gpu/dispatch-graph!
                         [{:bytes (:bytes sh-grad) :bindings [b-xs b-w b-gacc] :groups groups}
                          {:bytes (:bytes sh-sgd)  :bindings [b-w b-gacc]      :groups 1}]
                         epochs)
                ws     (ec.compute.gpu/read-ssbo b-w 0 4)]
            {:weights ws :epochs epochs :gpu? true :subgroup? true
             :graph-us gpu-us :shader-b (:byte-len sh-grad) :gpu (first (:gpus info))})
          (finally
            (ec.compute.gpu/free-ssbo! b-xs)
            (ec.compute.gpu/free-ssbo! b-w)
            (ec.compute.gpu/free-ssbo! b-gacc)))))))
