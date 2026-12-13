(ns ^:native ec.compute.simd)

;; ============================================================================
;; ec.compute.simd — Frontiers 30, 31 & 32 (+ Phase A Parity):
;;   First-Class Unboxed Typed Buffers, Proof-Gated Unannotated `defn` ->
;;   256-Bit x86_64 AVX2 Native Float JIT (supporting `let`, `+ - * /`,
;;   nested branchless `if/else`, AND counted `loop/recur` unrolling!),
;;   Fused L1-Tiled `run-sum!`, and Zero-Copy Multi-Core `run-par!`!
;; ============================================================================

(def IR_ALU {'+ :add '- :sub '* :mul '/ :div})
(def IR_CMP {'> :gt '< :lt '>= :ge '<= :le})

(defn- add-op [st op-vec]
  (let [slot (+ 3 (count (:ops st)))]
    [slot (assoc st :ops (conj (:ops st) op-vec))]))

(defn- add-const [st val]
  (let [dv   (double val)
        prev (get (:const-map st) dv)]
    (if prev
      [prev st]
      (let [pair (add-op st [:const dv])
            slot (first pair)
            st1  (second pair)]
        [slot (assoc st1 :const-map (assoc (:const-map st1) dv slot))]))))

(defn- lower-to-ssa
  "Lower a pure numeric Enchant form into flat SSA float IR (slot 0=x, 1=scale, 2=bias)."
  [form env st]
  (cond
    (symbol? form)
    (let [s (get env form)]
      (if (some? s)
        [s st]
        (throw (str "ec.compute.simd/compile-defn->avx2: unbound symbol " form))))

    (number? form)
    (add-const st form)

    (seq? form)
    (let [head (first form)
          args (vec (rest form))]
      (cond
        (= head 'let)
        (let [bindings (nth args 0)
              body     (nth args 1)
              n-b      (quot (count bindings) 2)
              res      (loop [k 0 e env s st]
                         (if (>= k n-b)
                           [e s]
                           (let [sym (nth bindings (* 2 k))
                                 rhs (nth bindings (+ (* 2 k) 1))
                                 p   (lower-to-ssa rhs e s)]
                             (recur (+ k 1) (assoc e sym (first p)) (second p)))))]
          (lower-to-ssa body (first res) (second res)))

        (get IR_ALU head)
        (let [kw (get IR_ALU head)
              p1 (lower-to-ssa (nth args 0) env st)
              p2 (lower-to-ssa (nth args 1) env (second p1))]
          (add-op (second p2) [kw (first p1) (first p2)]))

        (= head 'if)
        (let [cform (nth args 0)
              tform (nth args 1)
              eform (nth args 2)
              ckw   (get IR_CMP (first cform))
              _     (when (nil? ckw)
                      (throw (str "ec.compute.simd/compile-defn->avx2: unsupported cmp " (first cform))))
              cargs (vec (rest cform))
              pl    (lower-to-ssa (nth cargs 0) env st)
              pr    (lower-to-ssa (nth cargs 1) env (second pl))
              pm    (add-op (second pr) [ckw (first pl) (first pr)])
              pt    (lower-to-ssa tform env (second pm))
              pe    (lower-to-ssa eform env (second pt))]
          (add-op (second pe) [:select (first pm) (first pt) (first pe)]))

        ;; Counted loop unrolling -> straight-line 256-bit AVX2 vector pipeline!
        ;; (loop [i 0 acc init-expr] (if (< i N) (recur (+ i 1) step-expr) exit-expr))
        (= head 'loop)
        (let [binds      (nth args 0)
              lbody      (nth args 1)
              acc-sym    (nth binds 2)
              init-expr  (nth binds 3)
              if-args    (vec (rest lbody))
              cmp-form   (nth if-args 0)
              iters      (nth (vec (rest cmp-form)) 1)
              recur-form (nth if-args 1)
              step-expr  (nth (vec (rest recur-form)) 1)
              exit-expr  (nth if-args 2)
              p-init     (lower-to-ssa init-expr env st)
              unrolled   (loop [k 0 cur-slot (first p-init) s (second p-init)]
                           (if (>= k iters)
                             [cur-slot s]
                             (let [p-next (lower-to-ssa step-expr (assoc env acc-sym cur-slot) s)]
                               (recur (+ k 1) (first p-next) (second p-next)))))]
          (lower-to-ssa exit-expr (assoc env acc-sym (first unrolled)) (second unrolled)))

        :else
        (throw (str "ec.compute.simd/compile-defn->avx2: unsupported form " head))))

    :else
    (throw (str "ec.compute.simd/compile-defn->avx2: unsupported AST node " form))))

(defn f32-zeros [n] (ec.buf/f32-fill n 0.0))
(defn f32-fill  [n val] (ec.buf/f32-fill n val))

(defn f32-ramp
  ([n start step] (ec.buf/f32-ramp n start step 0))
  ([n start step wrap] (ec.buf/f32-ramp n start step wrap)))

(defn f32-from-vec [v] (ec.buf/f32-from-vec v))
(defn len          [buf] (ec.buf/f32-len buf))
(defn get-at       [buf idx] (ec.buf/f32-get buf idx))
(defn set-at!      [buf idx val] (ec.buf/f32-set! buf idx val))
(defn slice->vec   [buf off cnt] (ec.buf/f32-slice buf off cnt))
(defn sum          [buf] (ec.buf/f32-sum buf))
(defn dot          [buf-a buf-b] (ec.buf/f32-dot buf-a buf-b))
(defn free!        [handle] (ec.buf/free! handle))

(defn compile-defn->avx2
  "Proof-gated compiler from an ordinary unannotated pure Enchant
   `(defn name [x scale bias] body)` (live function value OR source string!)
   straight to executable 256-bit x86_64 AVX2 machine code (`vaddps`/`vmulps`/`vcmpps`/`vblendvps`).
   Supports `let`, `+ - * /`, nested `if/else`, and counted `loop/recur`!"
  [fn-or-src]
  (let [src  (if (string? fn-or-src) fn-or-src (ec.fn/source fn-or-src))
        insp (ec.anf/inspect src)
        summ (first (:summaries insp))
        wits (get-in insp [:deep :witnesses])]
    (when (not (:pure summ))
      (throw (str "ec.compute.simd/compile-defn->avx2: refused impure defn " (:name summ))))
    (when (not (empty? wits))
      (throw (str "ec.compute.simd/compile-defn->avx2: refused defn with concolic witnesses: " wits)))
    (let [form   (read-string src)
          fname  (nth (vec form) 1)
          params (nth (vec form) 2)
          body   (nth (vec form) 3)
          env    {(nth params 0) 0
                  (nth params 1) 1
                  (nth params 2) 2}
          res    (lower-to-ssa body env {:ops [] :const-map {}})
          rslot  (first res)
          ops    (:ops (second res))
          comp   (ec.buf/compile-kernel ops rslot)]
      {:id         (:id comp)
       :fn         fname
       :pure       true
       :witnesses  0
       :avx2?      (:avx2? comp)
       :code-bytes (:code-bytes comp)
       :op-count   (count ops)})))

(defn run!
  "Execute compiled 256-bit AVX2 kernel `k` over unboxed `in-buf -> out-buf`."
  [k in-buf out-buf scale bias]
  (ec.buf/run-kernel! (:id k) in-buf out-buf scale bias))

(defn run-sum!
  "Fused L1-cache-tiled AVX2 map-sum over `in-buf` with ZERO output buffer allocation!
   Returns `{:sum f64 :us f64}`."
  [k in-buf scale bias]
  (ec.buf/run-kernel-sum! (:id k) in-buf scale bias))

(defn run-par!
  "Zero-copy multi-core parallel execution of compiled 256-bit AVX2 kernel `k`."
  ([k in-buf out-buf scale bias] (run-par! k in-buf out-buf scale bias 4))
  ([k in-buf out-buf scale bias threads]
   (ec.buf/run-kernel-par! (:id k) in-buf out-buf scale bias threads)))

(defn free-kernel! [k]
  (ec.buf/free! (:id k)))


;; ============================================================================
;; Algebraic & Symbolic Pipeline Fusion -> 8-Wide AVX2 JIT Auto-Lowering
;; ============================================================================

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
            :else (throw (str "ec.compute.simd/compile-symbolic-pipeline: unsupported op " op)))))
      forms)))

(defn run-fused-sum
  "Fuse `stages` algebraically and execute them in a single-pass AVX2 JIT kernel
   over typed f32 buffer `buf-id`, returning `{:sum :avx2? :code-bytes :run-us :fused}`."
  [buf-id stages]
  (let [{:keys [scale bias lo hi] :as fused} (fuse-pipeline stages)
        res (ec.compute.simd/fused-affine-clamp-sum buf-id scale bias lo hi)]
    (assoc res :fused fused)))

(defn auto-pipeline-sum
  "Auto-vectorize a symbolic Enchant threading AST directly into a fused 8-wide AVX2 JIT kernel!"
  [buf-id symbolic-ast]
  (run-fused-sum buf-id (compile-symbolic-pipeline symbolic-ast)))

(defn auto-dispatch-sum
  "Cost-model auto-dispatcher: fuses symbolic Enchant threading AST or stage vector
   and dispatches to 1-thread L1-tiled AVX2 (N < 64k) or multi-core parallel AVX2 (N >= 64k)."
  [buf-id ast-or-stages]
  (let [stages (if (and (sequential? ast-or-stages) (= '-> (first ast-or-stages)))
                 (compile-symbolic-pipeline ast-or-stages)
                 ast-or-stages)
        {:keys [scale bias lo hi] :as fused} (fuse-pipeline stages)
        res (ec.compute.simd/fused-affine-clamp-sum-auto buf-id scale bias lo hi)]
    (assoc res :fused fused)))
