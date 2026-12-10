;; priv/std/ec/simd.ec — Pure-Enchant algebraic & symbolic pipeline fusion -> AVX2 JIT auto-lowering.
;; Collapses chained affine transforms `[:scale k]`, `[:bias b]`, `[:clamp lo hi]` OR
;; symbolic Enchant threading forms `'(-> x (* 2.0) (+ 3.0) (* 0.5) (+ 1.0) (clamp 0.0 50000.0))`
;; into a single fused 8-wide AVX2 FMA + VMAXPS/VMINPS kernel with zero intermediate buffers.
(ns ec.simd)

(defn fuse-pipeline
  "Algebraically fuse a sequence of affine/clamp pipeline stages into a single
   `{:scale s :bias b :lo lo :hi hi}` kernel descriptor:
     (k2 * (k1 * x + b1) + b2)  ==>  ((k1 * k2) * x + (k2 * b1 + b2))"
  [stages]
  (reduce
    (fn [acc [op a b]]
      (case op
        :scale (-> acc
                   (update :scale * a)
                   (update :bias * a))
        :bias  (update acc :bias + a)
        :clamp (assoc acc
                      :lo (if (:lo acc) (max (:lo acc) a) a)
                      :hi (if (:hi acc) (min (:hi acc) b) b))
        acc))
    {:scale 1.0 :bias 0.0 :lo -1.0e30 :hi 1.0e30}
    stages))

(defn compile-symbolic-pipeline
  "Lower a symbolic Enchant threading AST such as:
     '(-> x (* 2.0) (+ 3.0) (* 0.5) (+ 1.0) (clamp 0.0 50000.0))
   into fused affine/clamp kernel stages for 8-wide AVX2 JIT execution."
  [expr]
  (let [forms (if (and (sequential? expr) (= '-> (first expr)))
                (drop 2 expr)
                expr)]
    (mapv
      (fn [form]
        (let [op (first form)
              a  (second form)
              b  (nth form 2 nil)]
          (cond
            (= op '*) [:scale (double a)]
            (= op '+) [:bias  (double a)]
            (= op '-) [:bias  (- (double a))]
            (= op '/) [:scale (/ 1.0 (double a))]
            (= op 'clamp) [:clamp (double a) (double b)]
            (= op 'relu)  [:clamp 0.0 1.0e30]
            :else (throw (str "ec.simd/compile-symbolic-pipeline: unsupported op " op)))))
      forms)))

(defn run-fused-sum
  "Fuse `stages` algebraically and execute them in a single-pass AVX2 JIT kernel
   over typed f32 buffer `buf-id`, returning `{:sum :avx2? :code-bytes :run-us :fused}`."
  [buf-id stages]
  (let [{:keys [scale bias lo hi] :as fused} (fuse-pipeline stages)
        res (ec.simd/fused-affine-clamp-sum buf-id scale bias lo hi)]
    (assoc res :fused fused)))

(defn auto-pipeline-sum
  "Auto-vectorize a symbolic Enchant threading AST directly into a fused 8-wide AVX2 JIT kernel!"
  [buf-id symbolic-ast]
  (run-fused-sum buf-id (compile-symbolic-pipeline symbolic-ast)))
