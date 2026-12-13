(ns ^:native ec.compute.ml)

;; ============================================================================
;; ec.compute.ml — Practical Native ML Primitives in Enchant + AVX2 FMA Micro-Kernels
;;
;;   - `check-matmul-vram`:    static tensor shape + peak GPU VRAM bound verifier
;;   - `linear-backward`:      continuation-passing reverse-mode AD for linear MSE
;;   - `train-linear`:         deterministic training loop (guarded for empty dataset!)
;;   - `dense-forward-avx2`:   256-bit AVX2 FMA matrix forward + optional fused ReLU
;;   - `dense-backward-avx2`:  exact native AVX2 reverse-mode gradients (dX, dW)
;;   - `verify-proposal`:      neuro-symbolic gate admitting only checker-verified outputs
;; ============================================================================

(defn check-matmul-vram
  "Verify matrix multiplication dimensions `[m k1] x [k2 n]` and peak forward+backward VRAM bytes."
  [shape-a shape-b bytes-per-elem vram-cap-bytes]
  (let [m (first shape-a)
        k1 (second shape-a)
        k2 (first shape-b)
        n (second shape-b)]
    (if (not= k1 k2)
      {:ok false :error :shape-mismatch :lhs shape-a :rhs shape-b}
      (let [elems (* 2 (+ (* m k1) (* k2 n) (* m n)))
            peak-bytes (* elems bytes-per-elem)]
        (if (> peak-bytes vram-cap-bytes)
          {:ok false :error :vram-bound-exceeded :peak-bytes peak-bytes :cap vram-cap-bytes}
          {:ok true :out-shape [m n] :peak-vram-bytes peak-bytes})))))

(defn ad-mul [a b k]
  (let [d-out (k (* a b))]
    {:da (* d-out b) :db (* d-out a)}))

(defn ad-add [a b k]
  (let [d-out (k (+ a b))]
    {:da d-out :db d-out}))

(defn ad-sq-half [u k]
  (* (k (* 0.5 (* u u))) u))

(defn linear-loss [w b x target]
  (let [err (- (+ (* w x) b) target)]
    (* 0.5 (* err err))))

(defn linear-backward [w b x target]
  (let [loss (linear-loss w b x target)
        g-mul (ad-mul w x
                (fn [wx]
                  (:da (ad-add wx b
                         (fn [pred]
                           (ad-sq-half (- pred target) (fn [_] 1.0)))))))
        db (ad-sq-half (- (+ (* w x) b) target) (fn [_] 1.0))]
    {:loss loss :dw (:da g-mul) :db db}))

(defn train-linear [init-w init-b dataset lr epochs]
  (let [n (count dataset)]
    (if (> n 0)
      (loop [ep 0 w init-w b init-b lineage []]
        (if (>= ep epochs)
          {:w w :b b :lineage lineage}
          (let [acc (reduce (fn [a [x y]]
                              (let [g (linear-backward w b x y)]
                                {:loss (+ (:loss a) (:loss g))
                                 :dw (+ (:dw a) (:dw g))
                                 :db (+ (:db a) (:db g))}))
                            {:loss 0.0 :dw 0.0 :db 0.0}
                            dataset)
                nw (- w (* lr (/ (:dw acc) n)))
                nb (- b (* lr (/ (:db acc) n)))
                avg-loss (/ (:loss acc) n)]
            (recur (+ ep 1) nw nb (conj lineage {:epoch ep :loss avg-loss :w nw :b nb})))))
      {:w init-w :b init-b :lineage []})))

(defn dense-forward-avx2
  "Shape-checked AVX2 FMA dense layer `Y = X[m,k] · W[k,n]`, with optional fused ReLU."
  [x w m k n apply-relu?]
  (let [chk (check-matmul-vram [m k] [k n] 8 67108864)]
    (when (not (:ok chk))
      (throw (str "ec.compute.ml/dense-forward-avx2: " chk)))
    (let [y (ec.compute.ml/matmul x w m k n)]
      (if apply-relu? (ec.compute.ml/relu y) y))))

(defn dense-backward-avx2
  "Exact native AVX2 FMA reverse-mode AD for dense layer `Y = X · W` -> `{:dx :dw}`."
  [x w dy m k n]
  (ec.compute.ml/linear-backward-native x w dy m k n))

(defn verify-proposal
  "Neuro-symbolic gate: only admits a model-generated proposal if `checker-fn` proves it valid."
  [proposal checker-fn]
  (if (checker-fn proposal)
    {:admitted true :proposal proposal}
    {:admitted false :reason :checker-rejected :proposal proposal}))
