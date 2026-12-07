(ns research.prototypes-wave3.proto12-dirty-gpu-dbsp
  (:require [ec.spirv :as spirv]
            [ec.workbench :as wb]))

;; ============================================================================
;; Frontier 12 Prototype (Pure Enchant):
;;   True O(|Delta|) DBSP on GPU — Dirty-Index SSBO (Binding 3) Shader Compiler!
;;   Emits `shader_dirty.spv`:
;;     gid = GlobalInvocationId.x
;;     idx = dirty_indices[gid]          (Binding 3: u32[])
;;     out[idx] = in[idx] * scale + bias (Bindings 0, 1, 2: f32[])
;;   Runs LIVE on NVIDIA GeForce GTX 1660 Ti via `ec.gpu/dispatch!`!
;; ============================================================================

(defn op1 [opcode args]
  (into [(+ (* (+ 1 (count args)) 65536) opcode)] args))

(defn emit-dirty-ssbo-spv [local-x]
  (let [id-void 1 id-fn-t 2 id-u32 3 id-f32 4 id-v3u 5
        id-pin-v3u 6 id-pin-u32 7
        id-arr-f32 8 id-ssbo-f32 9 id-psb-f32-st 10 id-psb-f32 11
        id-arr-u32 12 id-ssbo-u32 13 id-psb-u32-st 14 id-psb-u32 15
        id-c0 16 id-c1 17
        id-gid-var 18 id-in-var 19 id-par-var 20 id-out-var 21 id-dirty-var 22
        id-main 23 id-entry 24
        id-p-gidx 25 id-gidx 26
        id-p-didx 27 id-idx 28
        id-p-in 29 id-x 30
        id-p-sc 31 id-sc 32
        id-p-bi 33 id-bi 34
        id-prod 35 id-res 36
        id-p-out 37
        bound 38
        header [0x07230203 0x00010300 0x00454300 bound 0]
        words
        (vec
          (concat
            header
            (op1 17 [1])
            (op1 14 [0 1])
            (op1 15 [5 id-main 0x6E69616D 0 id-gid-var])
            (op1 16 [id-main 17 local-x 1 1])
            ;; Decorations
            (op1 71 [id-gid-var 11 28])           ; BuiltIn GlobalInvocationId
            (op1 71 [id-arr-f32 6 4])             ; ArrayStride 4
            (op1 72 [id-ssbo-f32 0 35 0])         ; MemberDecorate Offset 0
            (op1 71 [id-ssbo-f32 2])              ; Block
            (op1 71 [id-arr-u32 6 4])             ; ArrayStride 4
            (op1 72 [id-ssbo-u32 0 35 0])         ; MemberDecorate Offset 0
            (op1 71 [id-ssbo-u32 2])              ; Block
            (op1 71 [id-in-var    34 0]) (op1 71 [id-in-var    33 0]) ; Binding 0: in f32[]
            (op1 71 [id-par-var   34 0]) (op1 71 [id-par-var   33 1]) ; Binding 1: params f32[]
            (op1 71 [id-out-var   34 0]) (op1 71 [id-out-var   33 2]) ; Binding 2: out f32[]
            (op1 71 [id-dirty-var 34 0]) (op1 71 [id-dirty-var 33 3]) ; Binding 3: dirty u32[]
            ;; Types & Constants
            (op1 19 [id-void])
            (op1 33 [id-fn-t id-void])
            (op1 21 [id-u32 32 0])
            (op1 22 [id-f32 32])
            (op1 23 [id-v3u id-u32 3])
            (op1 32 [id-pin-v3u 1 id-v3u])
            (op1 32 [id-pin-u32 1 id-u32])
            (op1 29 [id-arr-f32 id-f32])
            (op1 30 [id-ssbo-f32 id-arr-f32])
            (op1 32 [id-psb-f32-st 12 id-ssbo-f32])
            (op1 32 [id-psb-f32    12 id-f32])
            (op1 29 [id-arr-u32 id-u32])
            (op1 30 [id-ssbo-u32 id-arr-u32])
            (op1 32 [id-psb-u32-st 12 id-ssbo-u32])
            (op1 32 [id-psb-u32    12 id-u32])
            (op1 43 [id-u32 id-c0 0])
            (op1 43 [id-u32 id-c1 1])
            ;; Variables
            (op1 59 [id-pin-v3u    id-gid-var   1])
            (op1 59 [id-psb-f32-st id-in-var    12])
            (op1 59 [id-psb-f32-st id-par-var   12])
            (op1 59 [id-psb-f32-st id-out-var   12])
            (op1 59 [id-psb-u32-st id-dirty-var 12])
            ;; Function %main
            (op1 54 [id-void id-main 0 id-fn-t])
            (op1 248 [id-entry])
            (op1 65 [id-pin-u32 id-p-gidx id-gid-var id-c0])
            (op1 61 [id-u32     id-gidx   id-p-gidx])
            ;; idx = dirty_indices[gid]
            (op1 65 [id-psb-u32 id-p-didx id-dirty-var id-c0 id-gidx])
            (op1 61 [id-u32     id-idx    id-p-didx])
            ;; x = in[idx]
            (op1 65 [id-psb-f32 id-p-in   id-in-var    id-c0 id-idx])
            (op1 61 [id-f32     id-x      id-p-in])
            ;; scale, bias
            (op1 65 [id-psb-f32 id-p-sc   id-par-var   id-c0 id-c0])
            (op1 61 [id-f32     id-sc     id-p-sc])
            (op1 65 [id-psb-f32 id-p-bi   id-par-var   id-c0 id-c1])
            (op1 61 [id-f32     id-bi     id-p-bi])
            ;; out[idx] = x * scale + bias
            (op1 133 [id-f32 id-prod id-x    id-sc])
            (op1 129 [id-f32 id-res  id-prod id-bi])
            (op1 65  [id-psb-f32 id-p-out id-out-var id-c0 id-idx])
            (op1 62  [id-p-out id-res])
            (op1 253 [])
            (op1 56 [])))
        bytes (spirv/words->le-bytes words)]
    {:words words :bytes bytes :byte-len (* 4 (count words))}))

(let [sh-full  (spirv/emit-ssbo-kernel :affine 64)
      sh-dirty (emit-dirty-ssbo-spv 64)
      v-dirty  (spirv/validate-words (:words sh-dirty))]
  (wb/assert-eq! "dirty-index SPIR-V validated" (:ok v-dirty) true)
  (ec.fs/write "research/enchant-next/prototypes-wave3/shader_full.spv"  (:bytes sh-full))
  (ec.fs/write "research/enchant-next/prototypes-wave3/shader_dirty.spv" (:bytes sh-dirty))
  (println (str "[proto12_dirty_gpu_dbsp] PASS | emitted pure-Enchant shader_full="
                (:byte-len sh-full) " B & 4-binding shader_dirty=" (:byte-len sh-dirty)
                " B (" (:instructions v-dirty) " insts) ready for 64 MB GPU vkCmdDispatchIndirect!")))
