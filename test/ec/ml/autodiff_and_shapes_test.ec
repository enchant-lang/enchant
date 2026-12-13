(ns ec.ml.autodiff-and-shapes-test
  (:require [ec.compute.ml :as ml]))

;; 1. Compile-time shape & VRAM proofs
(let [ok  (ml/check-matmul-vram [32 512] [512 128] 4 (* 64 1024 1024))
      bad (ml/check-matmul-vram [32 512] [256 128] 4 (* 64 1024 1024))
      oom (ml/check-matmul-vram [4096 4096] [4096 4096] 4 (* 16 1024 1024))]
  (assert (= (:ok ok) true))
  (assert (= (:out-shape ok) [32 128]))
  (assert (= (:error bad) :shape-mismatch))
  (assert (= (:error oom) :vram-bound-exceeded)))

;; 2. Reverse-mode AD matches finite differences & converges on y = 2x + 1
(let [g (ml/linear-backward 0.5 0.1 2.0 5.0)
      eps 0.0001
      ndw (/ (- (ml/linear-loss (+ 0.5 eps) 0.1 2.0 5.0)
                (ml/linear-loss (- 0.5 eps) 0.1 2.0 5.0))
             (* 2.0 eps))
      diff-w (let [d (- (:dw g) ndw)] (if (< d 0.0) (- 0.0 d) d))
      trained (ml/train-linear 0.0 0.0 [[0.0 1.0] [1.0 3.0] [2.0 5.0] [3.0 7.0]] 0.15 60)
      pred4 (+ (* (:w trained) 4.0) (:b trained))]
  (assert (< diff-w 0.0001))
  (assert (< (:loss (last (:lineage trained))) 0.01))
  (assert (and (> pred4 8.8) (< pred4 9.2))))

;; 3. Neuro-symbolic verification gate
(let [ok  (ml/verify-proposal {:inv :x-ge-0} (fn [p] (= (:inv p) :x-ge-0)))
      bad (ml/verify-proposal {:inv :hallucinated} (fn [p] (= (:inv p) :x-ge-0)))]
  (assert (= (:admitted ok) true))
  (assert (= (:admitted bad) false)))

:ok
