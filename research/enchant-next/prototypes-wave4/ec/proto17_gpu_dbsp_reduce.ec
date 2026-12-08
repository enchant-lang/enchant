(ns research.prototypes-wave4.proto17-gpu-dbsp-reduce
  (:require [ec.spirv :as spirv]
            [ec.workbench :as wb]))

;; ============================================================================
;; Frontier 17 Prototype (Pure Enchant):
;;   Full GPU-Resident Incremental DBSP Group-Sum Reduction (`OpAtomicIAdd`!)
;;   Emits `shader_gpu_group_sum.spv`:
;;     Binding 0 = delta_groups  u32[]  (group id 0..63)
;;     Binding 1 = delta_amounts i32[]  (+amt insert / -amt retract)
;;     Binding 2 = group_totals  i32[]  (persistent VRAM materialized view!)
;;   Each GPU thread executes `OpAtomicIAdd(group_totals[g], d)` -> O(|Delta|)
;;   exact associative group-sum updates inside DEVICE_LOCAL VRAM!
;; ============================================================================

(defn op1 [opcode args]
  (into [(+ (* (+ 1 (count args)) 65536) opcode)] args))

(defn emit-atomic-group-sum-spv [local-x]
  (let [id-void 1 id-fn-t 2 id-u32 3 id-i32 4 id-v3u 5
        id-pin-v3u 6 id-pin-u32 7
        id-arr-u32 8  id-ssbo-u32 9  id-psb-u32-st 10 id-psb-u32 11
        id-arr-i32 12 id-ssbo-i32 13 id-psb-i32-st 14 id-psb-i32 15
        id-c0 16 id-c1 17
        id-gid-var 18 id-grp-var 19 id-amt-var 20 id-tot-var 21
        id-main 22 id-entry 23
        id-p-gidx 24 id-gidx 25
        id-p-grp  26 id-grp  27
        id-p-amt  28 id-amt  29
        id-p-tot  30 id-old  31
        bound 32
        header [0x07230203 0x00010300 0x00454300 bound 0]
        words
        (vec
          (concat
            header
            (op1 17 [1])                                          ; Capability Shader
            (op1 14 [0 1])                                        ; Logical GLSL450
            (op1 15 [5 id-main 0x6E69616D 0 id-gid-var])          ; EntryPoint GLCompute "main"
            (op1 16 [id-main 17 local-x 1 1])                     ; LocalSize 64 1 1
            ;; Decorations
            (op1 71 [id-gid-var 11 28])                           ; BuiltIn GlobalInvocationId
            (op1 71 [id-arr-u32 6 4])                             ; ArrayStride 4
            (op1 72 [id-ssbo-u32 0 35 0])                         ; Offset 0
            (op1 71 [id-ssbo-u32 2])                              ; Block
            (op1 71 [id-arr-i32 6 4])                             ; ArrayStride 4
            (op1 72 [id-ssbo-i32 0 35 0])                         ; Offset 0
            (op1 71 [id-ssbo-i32 2])                              ; Block
            (op1 71 [id-grp-var 34 0]) (op1 71 [id-grp-var 33 0]) ; Binding 0: delta_groups u32[]
            (op1 71 [id-amt-var 34 0]) (op1 71 [id-amt-var 33 1]) ; Binding 1: delta_amounts i32[]
            (op1 71 [id-tot-var 34 0]) (op1 71 [id-tot-var 33 2]) ; Binding 2: group_totals i32[]
            ;; Types & Constants
            (op1 19 [id-void])
            (op1 33 [id-fn-t id-void])
            (op1 21 [id-u32 32 0])                                ; u32
            (op1 21 [id-i32 32 1])                                ; i32 (signed!)
            (op1 23 [id-v3u id-u32 3])
            (op1 32 [id-pin-v3u 1 id-v3u])
            (op1 32 [id-pin-u32 1 id-u32])
            (op1 29 [id-arr-u32 id-u32])
            (op1 30 [id-ssbo-u32 id-arr-u32])
            (op1 32 [id-psb-u32-st 12 id-ssbo-u32])
            (op1 32 [id-psb-u32    12 id-u32])
            (op1 29 [id-arr-i32 id-i32])
            (op1 30 [id-ssbo-i32 id-arr-i32])
            (op1 32 [id-psb-i32-st 12 id-ssbo-i32])
            (op1 32 [id-psb-i32    12 id-i32])
            (op1 43 [id-u32 id-c0 0])                             ; u32 0 (also Semantics None)
            (op1 43 [id-u32 id-c1 1])                             ; u32 1 (also Scope Device)
            ;; Variables
            (op1 59 [id-pin-v3u    id-gid-var 1])
            (op1 59 [id-psb-u32-st id-grp-var 12])
            (op1 59 [id-psb-i32-st id-amt-var 12])
            (op1 59 [id-psb-i32-st id-tot-var 12])
            ;; Function %main
            (op1 54 [id-void id-main 0 id-fn-t])
            (op1 248 [id-entry])
            (op1 65 [id-pin-u32 id-p-gidx id-gid-var id-c0])
            (op1 61 [id-u32     id-gidx   id-p-gidx])
            (op1 65 [id-psb-u32 id-p-grp  id-grp-var id-c0 id-gidx])
            (op1 61 [id-u32     id-grp    id-p-grp])
            (op1 65 [id-psb-i32 id-p-amt  id-amt-var id-c0 id-gidx])
            (op1 61 [id-i32     id-amt    id-p-amt])
            (op1 65 [id-psb-i32 id-p-tot  id-tot-var id-c0 id-grp])
            ;; OpAtomicIAdd(234): ResultType, ResultId, Pointer, Scope(Device=1), Semantics(None=0), Value
            (op1 234 [id-i32 id-old id-p-tot id-c1 id-c0 id-amt])
            (op1 253 [])
            (op1 56 [])))
        bytes (spirv/words->le-bytes words)]
    {:words words :bytes bytes :byte-len (* 4 (count words))}))

(let [sh  (emit-atomic-group-sum-spv 64)
      val (spirv/validate-words (:words sh))]
  (wb/assert-eq! "atomic group-sum SPIR-V validated" (:ok val) true)
  (ec.fs/write "research/enchant-next/prototypes-wave4/shader_gpu_group_sum.spv" (:bytes sh))
  (println (str "[proto17_gpu_dbsp_reduce] PASS | emitted pure-Enchant OpAtomicIAdd DBSP group-sum shader ("
                (:byte-len sh) " B, " (:instructions val) " insts) ready for 1M-row GPU reduction!")))
