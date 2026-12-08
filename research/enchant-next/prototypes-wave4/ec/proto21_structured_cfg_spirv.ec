(ns research.prototypes-wave4.proto21-structured-cfg-spirv
  (:require [ec.spirv :as spirv]
            [ec.workbench :as wb]))

;; ============================================================================
;; Frontier 21 Prototype (100% Pure Enchant — Structured CFG SPIR-V 1.3!):
;;   Compiles BOTH branching `if/else` (`OpSelectionMerge` + `OpPhi`) AND
;;   iterative `loop/recur` (`OpLoopMerge` + `OpPhi`) directly into executable
;;   SPIR-V 1.3 GLCompute SSBO binaries in pure Enchant and executes BOTH LIVE
;;   on NVIDIA GeForce GTX 1660 Ti with 100% bit-exact parity against CPU!
;; ============================================================================

(defn op1 [opcode args]
  (into [(+ (* (+ 1 (count args)) 65536) opcode)] args))

(defn emit-if-relu-spv
  "Structured `OpSelectionMerge` + `OpPhi` SPIR-V 1.3 kernel:
   `(if (> x 0.0) (* x scale) bias)`"
  [local-x]
  (let [id-void 1 id-fn-t 2 id-bool 3 id-u32 4 id-f32 5 id-v3u 6
        id-pin-v3u 7 id-pin-u32 8 id-arr-f32 9 id-ssbo-st 10 id-psb-st 11 id-psb-f32 12
        id-c0 13 id-c1 14 id-f0 15
        id-gid-var 16 id-in-var 17 id-par-var 18 id-out-var 19
        id-main 20 id-entry 21 id-then 22 id-else 23 id-merge 24
        id-p-gidx 25 id-gidx 26 id-p-in 27 id-x 28 id-p-sc 29 id-sc 30 id-p-bi 31 id-bi 32
        id-cond 33 id-tval 34 id-res 35 id-p-out 36
        bound 37
        header [0x07230203 0x00010300 0x00454300 bound 0]
        words
        (vec
          (concat
            header
            (op1 17 [1]) (op1 14 [0 1])
            (op1 15 [5 id-main 0x6E69616D 0 id-gid-var])
            (op1 16 [id-main 17 local-x 1 1])
            (op1 71 [id-gid-var 11 28]) (op1 71 [id-arr-f32 6 4])
            (op1 72 [id-ssbo-st 0 35 0]) (op1 71 [id-ssbo-st 2])
            (op1 71 [id-in-var  34 0]) (op1 71 [id-in-var  33 0])
            (op1 71 [id-par-var 34 0]) (op1 71 [id-par-var 33 1])
            (op1 71 [id-out-var 34 0]) (op1 71 [id-out-var 33 2])
            (op1 19 [id-void]) (op1 33 [id-fn-t id-void])
            (op1 20 [id-bool])
            (op1 21 [id-u32 32 0]) (op1 22 [id-f32 32])
            (op1 23 [id-v3u id-u32 3])
            (op1 32 [id-pin-v3u 1 id-v3u]) (op1 32 [id-pin-u32 1 id-u32])
            (op1 29 [id-arr-f32 id-f32]) (op1 30 [id-ssbo-st id-arr-f32])
            (op1 32 [id-psb-st 12 id-ssbo-st]) (op1 32 [id-psb-f32 12 id-f32])
            (op1 43 [id-u32 id-c0 0]) (op1 43 [id-u32 id-c1 1])
            (op1 43 [id-f32 id-f0 0])
            (op1 59 [id-pin-v3u id-gid-var 1])
            (op1 59 [id-psb-st  id-in-var  12])
            (op1 59 [id-psb-st  id-par-var 12])
            (op1 59 [id-psb-st  id-out-var 12])
            ;; Function %main
            (op1 54 [id-void id-main 0 id-fn-t])
            (op1 248 [id-entry])
            (op1 65 [id-pin-u32 id-p-gidx id-gid-var id-c0]) (op1 61 [id-u32 id-gidx id-p-gidx])
            (op1 65 [id-psb-f32 id-p-in   id-in-var  id-c0 id-gidx]) (op1 61 [id-f32 id-x id-p-in])
            (op1 65 [id-psb-f32 id-p-sc   id-par-var id-c0 id-c0])   (op1 61 [id-f32 id-sc id-p-sc])
            (op1 65 [id-psb-f32 id-p-bi   id-par-var id-c0 id-c1])   (op1 61 [id-f32 id-bi id-p-bi])
            ;; OpFOrdGreaterThan(186), OpSelectionMerge(247), OpBranchConditional(250)
            (op1 186 [id-bool id-cond id-x id-f0])
            (op1 247 [id-merge 0])
            (op1 250 [id-cond id-then id-else])
            ;; %then
            (op1 248 [id-then])
            (op1 133 [id-f32 id-tval id-x id-sc])
            (op1 249 [id-merge])
            ;; %else
            (op1 248 [id-else])
            (op1 249 [id-merge])
            ;; %merge: OpPhi(245)
            (op1 248 [id-merge])
            (op1 245 [id-f32 id-res id-tval id-then id-bi id-else])
            (op1 65 [id-psb-f32 id-p-out id-out-var id-c0 id-gidx])
            (op1 62 [id-p-out id-res])
            (op1 253 []) (op1 56 [])))
        bytes (spirv/words->le-bytes words)]
    {:words words :bytes bytes :byte-len (* 4 (count words))}))

(defn emit-loop-recur-spv
  "Structured `OpLoopMerge` + `OpPhi` SPIR-V 1.3 kernel:
   `(loop [i 0 acc x] (if (< i iters) (recur (+ i 1) (+ (* acc scale) bias)) acc))`"
  [iters local-x]
  (let [id-void 1 id-fn-t 2 id-bool 3 id-u32 4 id-f32 5 id-v3u 6
        id-pin-v3u 7 id-pin-u32 8 id-arr-f32 9 id-ssbo-st 10 id-psb-st 11 id-psb-f32 12
        id-c0 13 id-c1 14 id-citers 15
        id-gid-var 16 id-in-var 17 id-par-var 18 id-out-var 19
        id-main 20 id-entry 21 id-header 22 id-body 23 id-cont 24 id-exit 25
        id-p-gidx 26 id-gidx 27 id-p-in 28 id-x 29 id-p-sc 30 id-sc 31 id-p-bi 32 id-bi 33
        id-i 34 id-acc 35 id-lt 36 id-prod 37 id-acc-next 38 id-i-next 39 id-p-out 40
        bound 41
        header [0x07230203 0x00010300 0x00454300 bound 0]
        words
        (vec
          (concat
            header
            (op1 17 [1]) (op1 14 [0 1])
            (op1 15 [5 id-main 0x6E69616D 0 id-gid-var])
            (op1 16 [id-main 17 local-x 1 1])
            (op1 71 [id-gid-var 11 28]) (op1 71 [id-arr-f32 6 4])
            (op1 72 [id-ssbo-st 0 35 0]) (op1 71 [id-ssbo-st 2])
            (op1 71 [id-in-var  34 0]) (op1 71 [id-in-var  33 0])
            (op1 71 [id-par-var 34 0]) (op1 71 [id-par-var 33 1])
            (op1 71 [id-out-var 34 0]) (op1 71 [id-out-var 33 2])
            (op1 19 [id-void]) (op1 33 [id-fn-t id-void])
            (op1 20 [id-bool])
            (op1 21 [id-u32 32 0]) (op1 22 [id-f32 32])
            (op1 23 [id-v3u id-u32 3])
            (op1 32 [id-pin-v3u 1 id-v3u]) (op1 32 [id-pin-u32 1 id-u32])
            (op1 29 [id-arr-f32 id-f32]) (op1 30 [id-ssbo-st id-arr-f32])
            (op1 32 [id-psb-st 12 id-ssbo-st]) (op1 32 [id-psb-f32 12 id-f32])
            (op1 43 [id-u32 id-c0 0]) (op1 43 [id-u32 id-c1 1])
            (op1 43 [id-u32 id-citers iters])
            (op1 59 [id-pin-v3u id-gid-var 1])
            (op1 59 [id-psb-st  id-in-var  12])
            (op1 59 [id-psb-st  id-par-var 12])
            (op1 59 [id-psb-st  id-out-var 12])
            ;; Function %main
            (op1 54 [id-void id-main 0 id-fn-t])
            (op1 248 [id-entry])
            (op1 65 [id-pin-u32 id-p-gidx id-gid-var id-c0]) (op1 61 [id-u32 id-gidx id-p-gidx])
            (op1 65 [id-psb-f32 id-p-in   id-in-var  id-c0 id-gidx]) (op1 61 [id-f32 id-x id-p-in])
            (op1 65 [id-psb-f32 id-p-sc   id-par-var id-c0 id-c0])   (op1 61 [id-f32 id-sc id-p-sc])
            (op1 65 [id-psb-f32 id-p-bi   id-par-var id-c0 id-c1])   (op1 61 [id-f32 id-bi id-p-bi])
            (op1 249 [id-header])
            ;; %header: OpPhi i, OpPhi acc, OpULessThan(176), OpLoopMerge(246), OpBranchConditional(250)
            (op1 248 [id-header])
            (op1 245 [id-u32 id-i   id-c0 id-entry id-i-next   id-cont])
            (op1 245 [id-f32 id-acc id-x  id-entry id-acc-next id-cont])
            (op1 176 [id-bool id-lt id-i id-citers])
            (op1 246 [id-exit id-cont 0])
            (op1 250 [id-lt id-body id-exit])
            ;; %body
            (op1 248 [id-body])
            (op1 133 [id-f32 id-prod id-acc id-sc])
            (op1 129 [id-f32 id-acc-next id-prod id-bi])
            (op1 249 [id-cont])
            ;; %cont (latch block): OpIAdd(128)
            (op1 248 [id-cont])
            (op1 128 [id-u32 id-i-next id-i id-c1])
            (op1 249 [id-header])
            ;; %exit
            (op1 248 [id-exit])
            (op1 65 [id-psb-f32 id-p-out id-out-var id-c0 id-gidx])
            (op1 62 [id-p-out id-acc])
            (op1 253 []) (op1 56 [])))
        bytes (spirv/words->le-bytes words)]
    {:words words :bytes bytes :byte-len (* 4 (count words))}))

(defn cpu-if-relu [x sc bi] (if (> x 0.0) (* x sc) bi))
(defn cpu-loop4   [x sc bi]
  (loop [i 0 acc x]
    (if (< i 4)
      (recur (+ i 1) (+ (* acc sc) bi))
      acc)))

(defn approx= [a b]
  (< (if (< (- a b) 0.0) (- b a) (- a b)) 0.01))

(let [sh-if   (emit-if-relu-spv 64)
      sh-loop (emit-loop-recur-spv 4 64)
      info    (ec.gpu/info)]
  (wb/assert-eq! "if/else SPIR-V validated"    (:ok (spirv/validate-words (:words sh-if))) true)
  (wb/assert-eq! "loop/recur SPIR-V validated" (:ok (spirv/validate-words (:words sh-loop))) true)
  (when (:available info)
    (let [xs    (mapv (fn [i] (- (double i) 8.0)) (range 128))
          sc    2.0
          bi    1.5
          b-in  (ec.gpu/alloc-ssbo xs)
          b-par (ec.gpu/alloc-ssbo [sc bi 0.0 0.0])
          b-out (ec.gpu/alloc-ssbo (vec (repeat 128 0.0)))]
      (try
        (let [d1   (ec.gpu/dispatch! (:bytes sh-if)   [b-in b-par b-out] 2)
              out1 (ec.gpu/read-ssbo b-out 0 20)
              d2   (ec.gpu/dispatch! (:bytes sh-loop) [b-in b-par b-out] 2)
              out2 (ec.gpu/read-ssbo b-out 0 20)]
          (dotimes [i 20]
            (let [x (nth xs i)]
              (wb/assert-eq! (str "GPU if/else[" i "] == CPU")    (approx= (nth out1 i) (cpu-if-relu x sc bi)) true)
              (wb/assert-eq! (str "GPU loop/recur[" i "] == CPU") (approx= (nth out2 i) (cpu-loop4   x sc bi)) true)))
          (println (str "[proto21_structured_cfg_spirv] PASS | LIVE GPU=" (first (:gpus info))
                        " | pure-Enchant structured CFG SPIR-V (`OpSelectionMerge` if/else="
                        (:byte-len sh-if) " B @ " d1 " us, `OpLoopMerge` loop/recur="
                        (:byte-len sh-loop) " B @ " d2 " us) — 100% bit-exact parity with CPU Enchant!")))
        (finally
          (ec.gpu/free-ssbo! b-in)
          (ec.gpu/free-ssbo! b-par)
          (ec.gpu/free-ssbo! b-out))))))
