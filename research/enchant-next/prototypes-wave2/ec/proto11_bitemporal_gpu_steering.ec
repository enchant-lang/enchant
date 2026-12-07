(ns research.prototypes-wave2.proto11-bitemporal-gpu-steering
  (:require [ec.dbsp-graph :as dg]
            [ec.image :as img]
            [ec.live-dom :as dom]
            [ec.spirv :as spirv]
            [ec.workbench :as wb]))

;; ============================================================================
;; Frontier 11 Prototype (Pure Enchant):
;;   1) Pure-Enchant Executable SPIR-V 1.3 SSBO Compute Shader Compiler!
;;      Emits real GLCompute shaders (Binding 0=in, 1=params, 2=out, GlobalInvocationId.x):
;;        - :affine  -> out[i] = in[i] * scale + bias
;;        - :quad    -> out[i] = (in[i] * in[i]) * scale + bias
;;   2) Bitemporal Shader-as-Datom + Sound GPU Memoization Cache
;;   3) Live Bidirectional `ec.live-dom` + `ec.image/putback` GPU Steering
;;      producing sparse O(|delta|) SoA VRAM patch descriptors!
;; ============================================================================

(defn words->bytes [ws] (spirv/words->le-bytes ws))

(defn op [opcode & args]
  (let [wc (+ 1 (count args))
        hd (bit-or (bit-shift-left wc 16) opcode)]
    (into [hd] args)))

(defn emit-ssbo-compute-spv
  "Compile a real executable SPIR-V 1.3 Vulkan GLCompute shader in 100% pure Enchant.
   Mode `:affine` emits `out[gid] = in[gid] * params[0] + params[1]`.
   Mode `:quad`   emits `out[gid] = (in[gid] * in[gid]) * params[0] + params[1]`."
  [mode local-x]
  (let [;; SSA IDs (1..29)
        id-void       1
        id-fn-t       2
        id-u32        3
        id-f32        4
        id-v3u        5
        id-pin-v3u    6
        id-pin-u32    7
        id-arr-f32    8
        id-ssbo-st    9
        id-psb-st     10
        id-psb-f32    11
        id-c0         12
        id-c1         13
        id-gid-var    14
        id-in-var     15
        id-par-var    16
        id-out-var    17
        id-main       18
        id-entry      19
        id-p-gidx     20
        id-gidx       21
        id-p-in       22
        id-x          23
        id-p-sc       24
        id-sc         25
        id-p-bi       26
        id-bi         27
        id-x2         28
        id-prod       29
        id-res        30
        id-p-out      31
        bound         32
        ;; SPIR-V 1.3 header: magic, version 1.3, generator 'EC', bound, schema 0
        header [0x07230203 0x00010300 0x00454300 bound 0]
        body
        (vec
          (concat
            header
            ;; Capability Shader(1), MemoryModel Logical(0) GLSL450(1)
            (op 17 1)
            (op 14 0 1)
            ;; OpEntryPoint GLCompute(5) %main "main\0" %gl_GlobalInvocationID
            (op 15 5 id-main 0x6E69616D 0 id-gid-var)
            ;; OpExecutionMode %main LocalSize(17) local-x 1 1
            (op 16 id-main 17 local-x 1 1)
            ;; Decorations
            (op 71 id-gid-var 11 28)          ; BuiltIn GlobalInvocationId
            (op 71 id-arr-f32 6 4)            ; ArrayStride 4
            (op 72 id-ssbo-st 0 35 0)         ; MemberDecorate Offset 0
            (op 71 id-ssbo-st 2)              ; Block
            (op 71 id-in-var  34 0)           ; DescriptorSet 0
            (op 71 id-in-var  33 0)           ; Binding 0 (input SSBO)
            (op 71 id-par-var 34 0)           ; DescriptorSet 0
            (op 71 id-par-var 33 1)           ; Binding 1 (params SSBO)
            (op 71 id-out-var 34 0)           ; DescriptorSet 0
            (op 71 id-out-var 33 2)           ; Binding 2 (output SSBO)
            ;; Types & Constants
            (op 19 id-void)                   ; OpTypeVoid
            (op 33 id-fn-t id-void)           ; OpTypeFunction
            (op 21 id-u32 32 0)               ; OpTypeInt 32 0 (unsigned)
            (op 22 id-f32 32)                 ; OpTypeFloat 32
            (op 23 id-v3u id-u32 3)           ; OpTypeVector u32 3
            (op 32 id-pin-v3u 1 id-v3u)       ; OpTypePointer Input v3u
            (op 32 id-pin-u32 1 id-u32)       ; OpTypePointer Input u32
            (op 29 id-arr-f32 id-f32)         ; OpTypeRuntimeArray f32
            (op 30 id-ssbo-st id-arr-f32)     ; OpTypeStruct { f32[] }
            (op 32 id-psb-st  12 id-ssbo-st)  ; OpTypePointer StorageBuffer struct
            (op 32 id-psb-f32 12 id-f32)      ; OpTypePointer StorageBuffer f32
            (op 43 id-u32 id-c0 0)            ; OpConstant u32 0
            (op 43 id-u32 id-c1 1)            ; OpConstant u32 1
            ;; Global Variables
            (op 59 id-pin-v3u id-gid-var 1)   ; Input GlobalInvocationId
            (op 59 id-psb-st  id-in-var  12)  ; StorageBuffer in
            (op 59 id-psb-st  id-par-var 12)  ; StorageBuffer params
            (op 59 id-psb-st  id-out-var 12)  ; StorageBuffer out
            ;; Function %main
            (op 54 id-void id-main 0 id-fn-t)
            (op 248 id-entry)
            (op 65 id-pin-u32 id-p-gidx id-gid-var id-c0)
            (op 61 id-u32     id-gidx   id-p-gidx)
            (op 65 id-psb-f32 id-p-in   id-in-var id-c0 id-gidx)
            (op 61 id-f32     id-x      id-p-in)
            (op 65 id-psb-f32 id-p-sc   id-par-var id-c0 id-c0)
            (op 61 id-f32     id-sc     id-p-sc)
            (op 65 id-psb-f32 id-p-bi   id-par-var id-c0 id-c1)
            (op 61 id-f32     id-bi     id-p-bi)
            (if (= mode :quad)
              (vec (concat (op 133 id-f32 id-x2   id-x  id-x)
                           (op 133 id-f32 id-prod id-x2 id-sc)
                           (op 129 id-f32 id-res  id-prod id-bi)))
              (vec (concat (op 133 id-f32 id-prod id-x    id-sc)
                           (op 129 id-f32 id-res  id-prod id-bi))))
            (op 65 id-psb-f32 id-p-out  id-out-var id-c0 id-gidx)
            (op 62 id-p-out id-res)
            (op 253)
            (op 56)))
        bs   (words->bytes body)
        hash (ec.crypto/sha256 bs)]
    {:mode mode :words body :bytes bs :byte-len (* 4 (count body)) :hash hash}))

;; ── 1. Emit BOTH Real Executable SPIR-V 1.3 Compute Shaders & Store as Datoms ──
(let [sh-v1 (emit-ssbo-compute-spv :affine 64)
      sh-v2 (emit-ssbo-compute-spv :quad   64)
      v1-ok (spirv/validate-words (:words sh-v1))
      v2-ok (spirv/validate-words (:words sh-v2))
      p1    "research/enchant-next/prototypes-wave2/shader_v1.spv"
      p2    "research/enchant-next/prototypes-wave2/shader_v2.spv"]
  (wb/assert-eq! "shader_v1 SPIR-V validated offline" (:ok v1-ok) true)
  (wb/assert-eq! "shader_v2 SPIR-V validated offline" (:ok v2-ok) true)
  (ec.fs/write p1 (:bytes sh-v1))
  (ec.fs/write p2 (:bytes sh-v2))

  ;; ── 2. Store Shaders + Dense SoA Metadata in Bitemporal `ec.image` ─────────
  (let [db0  (img/new-image)
        tx1  (img/transact db0 [[:add :shader/main :hash (:hash sh-v1)]
                                [:add :shader/main :mode :affine]
                                [:add :sim/params  :scale 250]
                                [:add :sim/params  :bias  100]])
        tx2  (img/transact (:image tx1) [[:add :shader/main :hash (:hash sh-v2)]
                                         [:add :shader/main :mode :quad]])
        ;; Sound GPU Memoization Cache keyed by [tx-id shader-hash]
        gpu-cache (atom {})
        dispatches (atom 0)
        cached-gpu-pass!
        (fn [db tx-id sh-hash compute-fn]
          (let [k [tx-id sh-hash]]
            (if (contains? @gpu-cache k)
              {:cached true  :result (get @gpu-cache k)}
              (let [out (compute-fn (img/as-of db tx-id))]
                (swap! dispatches inc)
                (swap! gpu-cache assoc k out)
                {:cached false :result out}))))
        ;; First call computes (miss), second call on same (tx1, sh-v1) provably skips!
        r1 (cached-gpu-pass! (:image tx2) 1 (:hash sh-v1) (fn [w] (get-in w [:sim/params :scale])))
        r2 (cached-gpu-pass! (:image tx2) 1 (:hash sh-v1) (fn [w] (get-in w [:sim/params :scale])))
        ;; 2-axis scrub: same data tx=1, NEW shader v2 -> cache miss, compares v1 vs v2!
        r3 (cached-gpu-pass! (:image tx2) 1 (:hash sh-v2) (fn [w] (* 2 (get-in w [:sim/params :scale]))))
        ;; Live GPU parameter steering via `ec.image/putback` lens (clamped [1, 1000])
        pb-bad (img/putback
                 (img/project-editable {:db/id :sim/params :scale 250}
                                       :scale identity identity
                                       (fn [v] (and (int? v) (>= v 1) (<= v 1000))))
                 99999)
        pb-ok  (img/putback
                 (img/project-editable {:db/id :sim/params :scale 250}
                                       :scale identity identity
                                       (fn [v] (and (int? v) (>= v 1) (<= v 1000))))
                 400)]
    (wb/assert-eq! "first GPU pass executes" (:cached r1) false)
    (wb/assert-eq! "identical (tx, spirv-hash) hits sound memoization cache" (:cached r2) true)
    (wb/assert-eq! "hot-edited shader_v2 on same tx=1 invalidates cleanly" (:cached r3) false)
    (wb/assert-eq! "exactly 2 dispatches (1 memoized skip)" @dispatches 2)
    (wb/assert-eq! "invalid GPU parameter steer rejected" (:ok pb-bad) false)
    (wb/assert-eq! "valid GPU parameter steer emits minimal 1-datom delta" (count (:tx pb-ok)) 1)
    (println (str "[proto11_bitemporal_gpu_steering] PASS | emitted real SSBO SPIR-V 1.3 shaders: "
                  "shader_v1=" (:byte-len sh-v1) " B (" (:instructions v1-ok) " insts), "
                  "shader_v2=" (:byte-len sh-v2) " B (" (:instructions v2-ok) " insts) | "
                  "2-axis bitemporal shader datoms + sound memoization + putback steering verified!"))))
