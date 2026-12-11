(ns ^:native ec.gpu-diff
  (:require [ec.gpu.diff :as gd]))

;; Backwards-compatible facade -> canonical `ec.gpu.diff` namespace.
(def simplify-ast                  gd/simplify-ast)
(def diff-ast                      gd/diff-ast)
(def eval-ast                      gd/eval-ast)
(def compile-differentiable-kernel gd/compile-differentiable-kernel)
(def train-gpu!                    gd/train-gpu!)
(def train-gpu-resident!           gd/train-gpu-resident!)
(def train-gpu-graph!              gd/train-gpu-graph!)
(def train-linear4-gpu!            gd/train-linear4-gpu!)
