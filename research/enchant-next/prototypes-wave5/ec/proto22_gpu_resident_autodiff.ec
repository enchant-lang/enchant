(ns research.prototypes-wave5.proto22-gpu-resident-autodiff
  (:require [ec.gpu-diff  :as gdiff]
            [ec.spirv     :as spirv]
            [ec.workbench :as wb]))

;; ============================================================================
;; Frontier 22 Prototype (100% Pure Enchant — 0 lines of Rust, 0 external crates!):
;;   Fused GPU-Resident Loss + Atomic Gradient Reduction + In-VRAM SGD Step!
;;
;;   In Frontier 16, each training step copied preds/dscale/dbias back over PCIe
;;   to CPU to sum gradients, then patched params back to VRAM (4 PCIe roundtrips/step).
;;   Here we compile TWO pure-Enchant SPIR-V 1.3 shaders:
;;     1) Fused Forward + Adjoint + MSE Residual + Q16.16 `OpAtomicIAdd` Accumulator
;;        (bindings: 0=xs f32[], 1=ys f32[], 2=params f32[], 3=grad_acc i32[])
;;     2) 1-Thread In-VRAM SGD Optimizer Step + Atomic Reset
;;        (bindings: 0=params f32[], 1=grad_acc i32[])
;;   An entire 50-step training epoch runs 100% RESIDENT IN GPU VRAM with ZERO
;;   per-step PCIe readback — only ONE 8-byte readback at the very end!
;; ============================================================================

(def ALU_OPS {:+ 129 :- 131 :* 133 :/ 136})

(defn emit-fused-grad-accum-kernel
  "Compile `(fwd-ast, ds-ast, db-ast)` into ONE fused SPIR-V 1.3 shader that
   computes `err = fwd(x) - y`, `err*ds`, `err*db`, scales by 65536.0 -> i32,
   and atomically sums into `grad_acc[0]` & `grad_acc[1]` via `OpAtomicIAdd`."
  [fwd-ast ds-ast db-ast local-x]
  (let [op1 (fn [opcode args]
              (into [(+ (* (+ 1 (count args)) 65536) opcode)] args))
        id-void 1 id-fn-t 2 id-u32 3 id-i32 4 id-f32 5 id-v3u 6
        id-pin-v3u 7 id-pin-u32 8
        id-arr-f32 9 id-ssbo-f32 10 id-psb-f32-st 11 id-psb-f32 12
        id-arr-i32 13 id-ssbo-i32 14 id-psb-i32-st 15 id-psb-i32 16
        id-u0 17 id-u1 18 id-i0 19 id-i1 20 id-fscale 21
        id-gid-var 22 id-xs-var 23 id-ys-var 24 id-par-var 25 id-gacc-var 26
        id-main 27 id-entry 28
        id-p-gidx 29 id-gidx 30
        id-p-x 31 id-x 32 id-p-y 33 id-y 34
        id-p-sc 35 id-sc 36 id-p-bi 37 id-bi 38
        lower (fn lower-rec [node st]
                (cond
                  (= node :x)     (assoc st :res-id id-x)
                  (= node :scale) (assoc st :res-id id-sc)
                  (= node :bias)  (assoc st :res-id id-bi)
                  (number? node)
                  (let [bits (spirv/f64->ieee754-f32-u32 node)
                        prev (get (:const-map st) bits)]
                    (if prev
                      (assoc st :res-id prev)
                      (let [cid (:next-id st)]
                        (-> st
                            (assoc :next-id (+ cid 1))
                            (assoc :const-map (assoc (:const-map st) bits cid))
                            (assoc :const-ops (into (:const-ops st) (op1 43 [id-f32 cid bits])))
                            (assoc :res-id cid)))))
                  (vector? node)
                  (let [opc (get ALU_OPS (nth node 0))
                        st1 (lower-rec (nth node 1) st)
                        lid (:res-id st1)
                        st2 (lower-rec (nth node 2) st1)
                        rid (:res-id st2)
                        oid (:next-id st2)]
                    (-> st2
                        (assoc :next-id (+ oid 1))
                        (assoc :alu-ops (into (:alu-ops st2) (op1 opc [id-f32 oid lid rid])))
                        (assoc :res-id oid)))
                  :else (throw (str "unsupported ast node " node))))
        st0     {:next-id 39 :const-map {} :const-ops [] :alu-ops []}
        st-fwd  (lower fwd-ast st0)
        id-pred (:res-id st-fwd)
        st-ds   (lower ds-ast st-fwd)
        id-ds   (:res-id st-ds)
        st-db   (lower db-ast st-ds)
        id-db   (:res-id st-db)
        nid     (:next-id st-db)
        id-err    nid
        id-eds    (+ nid 1)
        id-edb    (+ nid 2)
        id-eds-fp (+ nid 3)
        id-edb-fp (+ nid 4)
        id-gs-i32 (+ nid 5)
        id-gb-i32 (+ nid 6)
        id-p-g0   (+ nid 7)
        id-old0   (+ nid 8)
        id-p-g1   (+ nid 9)
        id-old1   (+ nid 10)
        bound     (+ nid 11)
        header    [spirv/SPIRV_MAGIC spirv/SPIRV_VERSION_1_3 0x00454300 bound 0]
        words
        (vec
          (concat
            header
            (op1 17 [1]) (op1 14 [0 1])
            (op1 15 [5 id-main 0x6E69616D 0 id-gid-var])
            (op1 16 [id-main 17 local-x 1 1])
            (op1 71 [id-gid-var 11 28])
            (op1 71 [id-arr-f32 6 4]) (op1 72 [id-ssbo-f32 0 35 0]) (op1 71 [id-ssbo-f32 2])
            (op1 71 [id-arr-i32 6 4]) (op1 72 [id-ssbo-i32 0 35 0]) (op1 71 [id-ssbo-i32 2])
            (op1 71 [id-xs-var   34 0]) (op1 71 [id-xs-var   33 0])
            (op1 71 [id-ys-var   34 0]) (op1 71 [id-ys-var   33 1])
            (op1 71 [id-par-var  34 0]) (op1 71 [id-par-var  33 2])
            (op1 71 [id-gacc-var 34 0]) (op1 71 [id-gacc-var 33 3])
            (op1 19 [id-void]) (op1 33 [id-fn-t id-void])
            (op1 21 [id-u32 32 0]) (op1 21 [id-i32 32 1]) (op1 22 [id-f32 32])
            (op1 23 [id-v3u id-u32 3])
            (op1 32 [id-pin-v3u 1 id-v3u]) (op1 32 [id-pin-u32 1 id-u32])
            (op1 29 [id-arr-f32 id-f32]) (op1 30 [id-ssbo-f32 id-arr-f32])
            (op1 32 [id-psb-f32-st 12 id-ssbo-f32]) (op1 32 [id-psb-f32 12 id-f32])
            (op1 29 [id-arr-i32 id-i32]) (op1 30 [id-ssbo-i32 id-arr-i32])
            (op1 32 [id-psb-i32-st 12 id-ssbo-i32]) (op1 32 [id-psb-i32 12 id-i32])
            (op1 43 [id-u32 id-u0 0]) (op1 43 [id-u32 id-u1 1])
            (op1 43 [id-i32 id-i0 0]) (op1 43 [id-i32 id-i1 1])
            (op1 43 [id-f32 id-fscale (spirv/f64->ieee754-f32-u32 65536.0)])
            (:const-ops st-db)
            (op1 59 [id-pin-v3u    id-gid-var  1])
            (op1 59 [id-psb-f32-st id-xs-var   12])
            (op1 59 [id-psb-f32-st id-ys-var   12])
            (op1 59 [id-psb-f32-st id-par-var  12])
            (op1 59 [id-psb-i32-st id-gacc-var 12])
            (op1 54 [id-void id-main 0 id-fn-t])
            (op1 248 [id-entry])
            (op1 65 [id-pin-u32 id-p-gidx id-gid-var id-u0]) (op1 61 [id-u32 id-gidx id-p-gidx])
            (op1 65 [id-psb-f32 id-p-x    id-xs-var  id-u0 id-gidx]) (op1 61 [id-f32 id-x id-p-x])
            (op1 65 [id-psb-f32 id-p-y    id-ys-var  id-u0 id-gidx]) (op1 61 [id-f32 id-y id-p-y])
            (op1 65 [id-psb-f32 id-p-sc   id-par-var id-u0 id-u0])   (op1 61 [id-f32 id-sc id-p-sc])
            (op1 65 [id-psb-f32 id-p-bi   id-par-var id-u0 id-u1])   (op1 61 [id-f32 id-bi id-p-bi])
            (:alu-ops st-db)
            (op1 131 [id-f32 id-err    id-pred id-y])
            (op1 133 [id-f32 id-eds    id-err  id-ds])
            (op1 133 [id-f32 id-edb    id-err  id-db])
            (op1 133 [id-f32 id-eds-fp id-eds  id-fscale])
            (op1 133 [id-f32 id-edb-fp id-edb  id-fscale])
            (op1 110 [id-i32 id-gs-i32 id-eds-fp])
            (op1 110 [id-i32 id-gb-i32 id-edb-fp])
            (op1 65  [id-psb-i32 id-p-g0 id-gacc-var id-u0 id-u0])
            (op1 234 [id-i32 id-old0 id-p-g0 id-u1 id-u0 id-gs-i32])
            (op1 65  [id-psb-i32 id-p-g1 id-gacc-var id-u0 id-u1])
            (op1 234 [id-i32 id-old1 id-p-g1 id-u1 id-u0 id-gb-i32])
            (op1 253 []) (op1 56 [])))
        bytes (spirv/words->le-bytes words)]
    {:mode :fused-grad-accum :words words :bytes bytes :byte-len (* 4 (count words))}))

(defn emit-sgd-step-kernel
  "1-thread GPU shader: updates `params[0] -= grad_acc[0] * params[2]` and
   `params[1] -= grad_acc[1] * params[2]`, then zeroes `grad_acc[0..1]` in VRAM!"
  []
  (let [op1 (fn [opcode args]
              (into [(+ (* (+ 1 (count args)) 65536) opcode)] args))
        id-void 1 id-fn-t 2 id-u32 3 id-i32 4 id-f32 5
        id-arr-f32 6 id-ssbo-f32 7 id-psb-f32-st 8 id-psb-f32 9
        id-arr-i32 10 id-ssbo-i32 11 id-psb-i32-st 12 id-psb-i32 13
        id-u0 14 id-u1 15 id-u2 16 id-i0 17
        id-par-var 18 id-gacc-var 19 id-main 20 id-entry 21
        id-p-sc 22 id-sc 23 id-p-bi 24 id-bi 25 id-p-lr 26 id-lr 27
        id-p-g0 28 id-g0i 29 id-g0f 30 id-d0 31 id-sc-new 32
        id-p-g1 33 id-g1i 34 id-g1f 35 id-d1 36 id-bi-new 37
        bound 38
        header [spirv/SPIRV_MAGIC spirv/SPIRV_VERSION_1_3 0x00454300 bound 0]
        words
        (vec
          (concat
            header
            (op1 17 [1]) (op1 14 [0 1])
            (op1 15 [5 id-main 0x6E69616D 0])
            (op1 16 [id-main 17 1 1 1])
            (op1 71 [id-arr-f32 6 4]) (op1 72 [id-ssbo-f32 0 35 0]) (op1 71 [id-ssbo-f32 2])
            (op1 71 [id-arr-i32 6 4]) (op1 72 [id-ssbo-i32 0 35 0]) (op1 71 [id-ssbo-i32 2])
            (op1 71 [id-par-var  34 0]) (op1 71 [id-par-var  33 0])
            (op1 71 [id-gacc-var 34 0]) (op1 71 [id-gacc-var 33 1])
            (op1 19 [id-void]) (op1 33 [id-fn-t id-void])
            (op1 21 [id-u32 32 0]) (op1 21 [id-i32 32 1]) (op1 22 [id-f32 32])
            (op1 29 [id-arr-f32 id-f32]) (op1 30 [id-ssbo-f32 id-arr-f32])
            (op1 32 [id-psb-f32-st 12 id-ssbo-f32]) (op1 32 [id-psb-f32 12 id-f32])
            (op1 29 [id-arr-i32 id-i32]) (op1 30 [id-ssbo-i32 id-arr-i32])
            (op1 32 [id-psb-i32-st 12 id-ssbo-i32]) (op1 32 [id-psb-i32 12 id-i32])
            (op1 43 [id-u32 id-u0 0]) (op1 43 [id-u32 id-u1 1]) (op1 43 [id-u32 id-u2 2])
            (op1 43 [id-i32 id-i0 0])
            (op1 59 [id-psb-f32-st id-par-var  12])
            (op1 59 [id-psb-i32-st id-gacc-var 12])
            (op1 54 [id-void id-main 0 id-fn-t])
            (op1 248 [id-entry])
            (op1 65 [id-psb-f32 id-p-sc id-par-var id-u0 id-u0]) (op1 61 [id-f32 id-sc id-p-sc])
            (op1 65 [id-psb-f32 id-p-bi id-par-var id-u0 id-u1]) (op1 61 [id-f32 id-bi id-p-bi])
            (op1 65 [id-psb-f32 id-p-lr id-par-var id-u0 id-u2]) (op1 61 [id-f32 id-lr id-p-lr])
            (op1 65 [id-psb-i32 id-p-g0 id-gacc-var id-u0 id-u0]) (op1 61 [id-i32 id-g0i id-p-g0])
            (op1 111 [id-f32 id-g0f id-g0i])
            (op1 133 [id-f32 id-d0 id-g0f id-lr])
            (op1 131 [id-f32 id-sc-new id-sc id-d0])
            (op1 62  [id-p-sc id-sc-new])
            (op1 62  [id-p-g0 id-i0])
            (op1 65 [id-psb-i32 id-p-g1 id-gacc-var id-u0 id-u1]) (op1 61 [id-i32 id-g1i id-p-g1])
            (op1 111 [id-f32 id-g1f id-g1i])
            (op1 133 [id-f32 id-d1 id-g1f id-lr])
            (op1 131 [id-f32 id-bi-new id-bi id-d1])
            (op1 62  [id-p-bi id-bi-new])
            (op1 62  [id-p-g1 id-i0])
            (op1 253 []) (op1 56 [])))
        bytes (spirv/words->le-bytes words)]
    {:mode :sgd-step :words words :bytes bytes :byte-len (* 4 (count words))}))

(defn approx= [a b eps]
  (< (if (< (- a b) 0.0) (- b a) (- a b)) eps))

(let [ast    [:+ [:* [:+ [:* :x :x] [:* :x 2.0]] :scale] :bias]
      pkg    (gdiff/compile-differentiable-kernel ast 64)
      sh-acc (emit-fused-grad-accum-kernel (:ast pkg) (:ds-ast pkg) (:db-ast pkg) 64)
      sh-sgd (emit-sgd-step-kernel)
      info   (ec.gpu/info)]
  (wb/assert-eq! "fused grad-accum SPIR-V valid" (:ok (spirv/validate-words (:words sh-acc))) true)
  (wb/assert-eq! "in-VRAM sgd-step SPIR-V valid" (:ok (spirv/validate-words (:words sh-sgd))) true)

  (when (:available info)
    (let [n      256
          xs     (mapv (fn [i] (/ (double i) (double n))) (range n))
          ys     (mapv (fn [x] (+ (* (+ (* x x) (* x 2.0)) 3.0) 1.5)) xs)
          steps  50
          lr     0.15
          t-f16  (ec.time/monotonic :nanosecond)
          r-f16  (gdiff/train-gpu! pkg xs ys {:init-scale 0.5 :init-bias 0.0 :lr lr :steps steps})
          ms-f16 (/ (- (ec.time/monotonic :nanosecond) t-f16) 1000000.0)

          inv-scale (/ (* 2.0 lr) (* (double n) 65536.0))
          b-xs   (ec.gpu/alloc-ssbo xs)
          b-ys   (ec.gpu/alloc-ssbo ys)
          b-par  (ec.gpu/alloc-ssbo [0.5 0.0 inv-scale 0.0])
          b-gacc (ec.gpu/alloc-i32-ssbo [0 0])]
      (try
        (let [t-f22  (ec.time/monotonic :nanosecond)
              _      (dotimes [step steps]
                       (ec.gpu/dispatch! (:bytes sh-acc) [b-xs b-ys b-par b-gacc] 4)
                       (ec.gpu/dispatch! (:bytes sh-sgd) [b-par b-gacc] 1))
              ;; ONE single 8-byte readback after ALL 50 steps!
              final  (ec.gpu/read-ssbo b-par 0 2)
              ms-f22 (/ (- (ec.time/monotonic :nanosecond) t-f22) 1000000.0)
              sc     (nth final 0)
              bi     (nth final 1)]
          (wb/assert-eq! "F22 zero-readback scale converged near 3.0" (approx= sc 3.0 0.01) true)
          (wb/assert-eq! "F22 zero-readback bias converged near 1.5"  (approx= bi 1.5 0.01) true)
          (println (str "[proto22_gpu_resident_autodiff] PASS | LIVE GPU=" (first (:gpus info))
                        " | 50 steps x 256 samples | ZERO per-step PCIe readbacks!"
                        " | F16 (200 PCIe transfers)=" ms-f16 " ms -> F22 (1 readback at end)=" ms-f22 " ms"
                        " (" (/ ms-f16 ms-f22) "x speedup!) | final=(" sc ", " bi ") [target 3.0, 1.5]")))
        (finally
          (ec.gpu/free-ssbo! b-xs)
          (ec.gpu/free-ssbo! b-ys)
          (ec.gpu/free-ssbo! b-par)
          (ec.gpu/free-ssbo! b-gacc))))))
