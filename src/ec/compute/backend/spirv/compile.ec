(ns ^:native ec.compute.backend.spirv.compile
  (:require [ec.compute.backend.spirv :as spirv]))

;; ============================================================================
;; ec.compute.backend.spirv.compile — Proof-Gated Live-Var `defn` -> CFG SPIR-V 1.3 Compiler
;; ============================================================================

(def compile-defn->spirv spirv/compile-defn->spirv)
(def compile-expr-kernel spirv/compile-expr-kernel)
(def emit-ssbo-kernel    spirv/emit-ssbo-kernel)
(def emit-dirty-ssbo-kernel spirv/emit-dirty-ssbo-kernel)
(def emit-atomic-group-sum-kernel spirv/emit-atomic-group-sum-kernel)
