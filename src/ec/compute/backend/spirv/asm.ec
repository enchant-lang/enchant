(ns ^:native ec.compute.backend.spirv.asm
  (:require [ec.compute.backend.spirv :as spirv]))

;; ============================================================================
;; ec.compute.backend.spirv.asm — Canonical Modular SPIR-V 1.3 Binary Instruction Encoder
;; ============================================================================

(def SPIRV_MAGIC        spirv/SPIRV_MAGIC)
(def SPIRV_VERSION_1_3  spirv/SPIRV_VERSION_1_3)
(def inst               spirv/inst)
(def encode-utf8-words  spirv/encode-utf8-words)
(def u32->le4           spirv/u32->le4)
(def words->le-bytes    spirv/words->le-bytes)
(def f64->ieee754-f32-u32 spirv/f64->ieee754-f32-u32)
(def validate-words     spirv/validate-words)
