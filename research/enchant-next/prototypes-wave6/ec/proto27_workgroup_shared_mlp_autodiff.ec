(ns research.prototypes-wave6.proto27-workgroup-shared-mlp-autodiff
  (:require [ec.spirv     :as spirv]
            [ec.workbench :as wb]))

;; ============================================================================
;; Frontier 27 Prototype (100% Pure Enchant SPIR-V 1.3 — 0 lines of Rust!):
;;   Workgroup Shared-Memory (`StorageClass Workgroup` + `OpControlBarrier`)
;;   Parallel Reduction for a 4-Parameter Multivariate Linear Layer
;;   `y_hat = w0*x0 + w1*x1 + w2*x2 + b`!
;;
;;   - Each workgroup of 64 threads computes 4 partial gradients per sample and
;;     writes them into fast on-chip SRAM (`Workgroup [256]f32`).
;;   - `OpControlBarrier` (Workgroup scope=2, AcquireRelease|WorkgroupMemory=0x108)
;;     synchronizes all 64 lanes.
;;   - Thread `lid == 0` reduces all 64 lanes in SRAM and emits ONLY 1 global
;;     `OpAtomicIAdd` per weight per workgroup (**64x fewer VRAM atomics!**).
;;   - Paired with a 4-weight in-VRAM SGD kernel + Frontier 26 `dispatch-graph!`,
;;     trains 80 epochs over 1,024 3D samples in ONE SINGLE VkCommandBuffer!
;; ============================================================================

(defn- op1 [opcode args]
  (into [(+ (* (+ 1 (count args)) 65536) opcode)] args))

(defn emit-workgroup-linear4-grad-kernel
  "Emit a SPIR-V 1.3 GLCompute shader (`local_size_x = 64`) using on-chip
   `Workgroup` shared memory `[256]f32` + `OpControlBarrier` to reduce 4
   multivariate gradients `(gw0, gw1, gw2, gb)` with 64x fewer global atomics!
   Bindings:
     0 = xs f32[] (packed 4 floats/row: [x0, x1, x2, y])
     1 = weights f32[] ([w0, w1, w2, b, inv_scale])
     2 = grad_acc i32[] ([acc0, acc1, acc2, acc3])"
  []
  (let [id-void 1 id-fn-t 2 id-bool 3 id-u32 4 id-i32 5 id-f32 6 id-v3u 7
        id-pin-v3u 8 id-pin-u32 9
        id-arr-f32 10 id-ssbo-f32 11 id-psb-f32-st 12 id-psb-f32 13
        id-arr-i32 14 id-ssbo-i32 15 id-psb-i32-st 16 id-psb-i32 17
        ;; Workgroup shared memory: array<f32, 256> (StorageClass Workgroup = 4)
        id-u256 18 id-sh-arr 19 id-pwg-arr 20 id-pwg-f32 21
        id-u0 22 id-u1 23 id-u2 24 id-u3 25 id-u4 26 id-u64 27 id-u264 28
        id-fscale 29 id-f0 30
        id-gid-var 31 id-lid-var 32
        id-xs-var 33 id-w-var 34 id-gacc-var 35 id-sh-var 36
        id-main 37 id-entry 38
        id-then 39 id-hdr 40 id-body 41 id-cont 42 id-exit 43 id-merge 44
        ;; Per-thread compute IDs
        id-p-gid 45 id-gid 46 id-p-lid 47 id-lid 48
        id-base4 49 id-idx1 50 id-idx2 51 id-idx3 52
        id-px0 53 id-x0 54 id-px1 55 id-x1 56 id-px2 57 id-x2 58 id-py 59 id-y 60
        id-pw0 61 id-w0 62 id-pw1 63 id-w1 64 id-pw2 65 id-w2 66 id-pb 67 id-b 68
        id-m0 69 id-m1 70 id-m2 71 id-s01 72 id-s012 73 id-pred 74 id-err 75
        id-g0 76 id-g1 77 id-g2 78
        id-lbase 79 id-li1 80 id-li2 81 id-li3 82
        id-ps0 83 id-ps1 84 id-ps2 85 id-ps3 86
        ;; Reduction IDs (lid == 0)
        id-is0 87
        id-k 88 id-a0 89 id-a1 90 id-a2 91 id-a3 92
        id-lt 93 id-k4 94 id-k41 95 id-k42 96 id-k43 97
        id-rp0 98 id-rv0 99 id-rp1 100 id-rv1 101 id-rp2 102 id-rv2 103 id-rp3 104 id-rv3 105
        id-a0n 106 id-a1n 107 id-a2n 108 id-a3n 109 id-kn 110
        ;; Fixed-point + 4 atomic adds
        id-q0f 111 id-q1f 112 id-q2f 113 id-q3f 114
        id-q0i 115 id-q1i 116 id-q2i 117 id-q3i 118
        id-pa0 119 id-o0 120 id-pa1 121 id-o1 122 id-pa2 123 id-o2 124 id-pa3 125 id-o3 126
        bound 127
        header [spirv/SPIRV_MAGIC spirv/SPIRV_VERSION_1_3 0x00454300 bound 0]
        words
        (vec
          (concat
            header
            (op1 17 [1]) (op1 14 [0 1])
            (op1 15 [5 id-main 0x6E69616D 0 id-gid-var id-lid-var])
            (op1 16 [id-main 17 64 1 1])
            ;; BuiltIn GlobalInvocationId=28, LocalInvocationId=27
            (op1 71 [id-gid-var 11 28]) (op1 71 [id-lid-var 11 27])
            (op1 71 [id-arr-f32 6 4]) (op1 72 [id-ssbo-f32 0 35 0]) (op1 71 [id-ssbo-f32 2])
            (op1 71 [id-arr-i32 6 4]) (op1 72 [id-ssbo-i32 0 35 0]) (op1 71 [id-ssbo-i32 2])
            (op1 71 [id-xs-var   34 0]) (op1 71 [id-xs-var   33 0])
            (op1 71 [id-w-var    34 0]) (op1 71 [id-w-var    33 1])
            (op1 71 [id-gacc-var 34 0]) (op1 71 [id-gacc-var 33 2])
            ;; Types
            (op1 19 [id-void]) (op1 33 [id-fn-t id-void]) (op1 20 [id-bool])
            (op1 21 [id-u32 32 0]) (op1 21 [id-i32 32 1]) (op1 22 [id-f32 32])
            (op1 23 [id-v3u id-u32 3])
            (op1 32 [id-pin-v3u 1 id-v3u]) (op1 32 [id-pin-u32 1 id-u32])
            (op1 29 [id-arr-f32 id-f32]) (op1 30 [id-ssbo-f32 id-arr-f32])
            (op1 32 [id-psb-f32-st 12 id-ssbo-f32]) (op1 32 [id-psb-f32 12 id-f32])
            (op1 29 [id-arr-i32 id-i32]) (op1 30 [id-ssbo-i32 id-arr-i32])
            (op1 32 [id-psb-i32-st 12 id-ssbo-i32]) (op1 32 [id-psb-i32 12 id-i32])
            ;; Workgroup shared array<f32, 256>
            (op1 43 [id-u32 id-u256 256])
            (op1 28 [id-sh-arr id-f32 id-u256])
            (op1 32 [id-pwg-arr 4 id-sh-arr])
            (op1 32 [id-pwg-f32 4 id-f32])
            ;; Constants (0x108 = 264 = AcquireRelease | WorkgroupMemory)
            (op1 43 [id-u32 id-u0 0]) (op1 43 [id-u32 id-u1 1])
            (op1 43 [id-u32 id-u2 2]) (op1 43 [id-u32 id-u3 3])
            (op1 43 [id-u32 id-u4 4]) (op1 43 [id-u32 id-u64 64])
            (op1 43 [id-u32 id-u264 264])
            (op1 43 [id-f32 id-fscale (spirv/f64->ieee754-f32-u32 65536.0)])
            (op1 43 [id-f32 id-f0 0])
            ;; Variables
            (op1 59 [id-pin-v3u    id-gid-var  1])
            (op1 59 [id-pin-v3u    id-lid-var  1])
            (op1 59 [id-psb-f32-st id-xs-var   12])
            (op1 59 [id-psb-f32-st id-w-var    12])
            (op1 59 [id-psb-i32-st id-gacc-var 12])
            (op1 59 [id-pwg-arr    id-sh-var   4])
            ;; Function main
            (op1 54 [id-void id-main 0 id-fn-t])
            (op1 248 [id-entry])
            (op1 65 [id-pin-u32 id-p-gid id-gid-var id-u0]) (op1 61 [id-u32 id-gid id-p-gid])
            (op1 65 [id-pin-u32 id-p-lid id-lid-var id-u0]) (op1 61 [id-u32 id-lid id-p-lid])
            ;; Load sample [x0, x1, x2, y] at gid*4
            (op1 132 [id-u32 id-base4 id-gid id-u4])
            (op1 128 [id-u32 id-idx1 id-base4 id-u1])
            (op1 128 [id-u32 id-idx2 id-base4 id-u2])
            (op1 128 [id-u32 id-idx3 id-base4 id-u3])
            (op1 65 [id-psb-f32 id-px0 id-xs-var id-u0 id-base4]) (op1 61 [id-f32 id-x0 id-px0])
            (op1 65 [id-psb-f32 id-px1 id-xs-var id-u0 id-idx1])  (op1 61 [id-f32 id-x1 id-px1])
            (op1 65 [id-psb-f32 id-px2 id-xs-var id-u0 id-idx2])  (op1 61 [id-f32 id-x2 id-px2])
            (op1 65 [id-psb-f32 id-py  id-xs-var id-u0 id-idx3])  (op1 61 [id-f32 id-y  id-py])
            ;; Load weights [w0, w1, w2, b]
            (op1 65 [id-psb-f32 id-pw0 id-w-var id-u0 id-u0]) (op1 61 [id-f32 id-w0 id-pw0])
            (op1 65 [id-psb-f32 id-pw1 id-w-var id-u0 id-u1]) (op1 61 [id-f32 id-w1 id-pw1])
            (op1 65 [id-psb-f32 id-pw2 id-w-var id-u0 id-u2]) (op1 61 [id-f32 id-w2 id-pw2])
            (op1 65 [id-psb-f32 id-pb  id-w-var id-u0 id-u3]) (op1 61 [id-f32 id-b  id-pb])
            ;; pred = w0*x0 + w1*x1 + w2*x2 + b; err = pred - y
            (op1 133 [id-f32 id-m0 id-w0 id-x0])
            (op1 133 [id-f32 id-m1 id-w1 id-x1])
            (op1 133 [id-f32 id-m2 id-w2 id-x2])
            (op1 129 [id-f32 id-s01 id-m0 id-m1])
            (op1 129 [id-f32 id-s012 id-s01 id-m2])
            (op1 129 [id-f32 id-pred id-s012 id-b])
            (op1 131 [id-f32 id-err id-pred id-y])
            ;; 4 partial gradients -> store into on-chip Workgroup SRAM!
            (op1 133 [id-f32 id-g0 id-err id-x0])
            (op1 133 [id-f32 id-g1 id-err id-x1])
            (op1 133 [id-f32 id-g2 id-err id-x2])
            (op1 132 [id-u32 id-lbase id-lid id-u4])
            (op1 128 [id-u32 id-li1 id-lbase id-u1])
            (op1 128 [id-u32 id-li2 id-lbase id-u2])
            (op1 128 [id-u32 id-li3 id-lbase id-u3])
            (op1 65 [id-pwg-f32 id-ps0 id-sh-var id-lbase]) (op1 62 [id-ps0 id-g0])
            (op1 65 [id-pwg-f32 id-ps1 id-sh-var id-li1])   (op1 62 [id-ps1 id-g1])
            (op1 65 [id-pwg-f32 id-ps2 id-sh-var id-li2])   (op1 62 [id-ps2 id-g2])
            (op1 65 [id-pwg-f32 id-ps3 id-sh-var id-li3])   (op1 62 [id-ps3 id-err])
            ;; OpControlBarrier (224): Exec=Workgroup(2), Mem=Workgroup(2), Sem=0x108(264)
            (op1 224 [id-u2 id-u2 id-u264])
            ;; if (lid == 0) reduce 64 lanes in SRAM & emit 1 atomic per weight!
            (op1 170 [id-bool id-is0 id-lid id-u0])
            (op1 247 [id-merge 0])
            (op1 250 [id-is0 id-then id-merge])
            ;; then: enter reduction loop
            (op1 248 [id-then])
            (op1 249 [id-hdr])
            (op1 248 [id-hdr])
            (op1 245 [id-u32 id-k  id-u0 id-then id-kn  id-cont])
            (op1 245 [id-f32 id-a0 id-f0 id-then id-a0n id-cont])
            (op1 245 [id-f32 id-a1 id-f0 id-then id-a1n id-cont])
            (op1 245 [id-f32 id-a2 id-f0 id-then id-a2n id-cont])
            (op1 245 [id-f32 id-a3 id-f0 id-then id-a3n id-cont])
            (op1 176 [id-bool id-lt id-k id-u64])
            (op1 246 [id-exit id-cont 0])
            (op1 250 [id-lt id-body id-exit])
            (op1 248 [id-body])
            (op1 132 [id-u32 id-k4 id-k id-u4])
            (op1 128 [id-u32 id-k41 id-k4 id-u1])
            (op1 128 [id-u32 id-k42 id-k4 id-u2])
            (op1 128 [id-u32 id-k43 id-k4 id-u3])
            (op1 65 [id-pwg-f32 id-rp0 id-sh-var id-k4])  (op1 61 [id-f32 id-rv0 id-rp0])
            (op1 65 [id-pwg-f32 id-rp1 id-sh-var id-k41]) (op1 61 [id-f32 id-rv1 id-rp1])
            (op1 65 [id-pwg-f32 id-rp2 id-sh-var id-k42]) (op1 61 [id-f32 id-rv2 id-rp2])
            (op1 65 [id-pwg-f32 id-rp3 id-sh-var id-k43]) (op1 61 [id-f32 id-rv3 id-rp3])
            (op1 129 [id-f32 id-a0n id-a0 id-rv0])
            (op1 129 [id-f32 id-a1n id-a1 id-rv1])
            (op1 129 [id-f32 id-a2n id-a2 id-rv2])
            (op1 129 [id-f32 id-a3n id-a3 id-rv3])
            (op1 249 [id-cont])
            (op1 248 [id-cont])
            (op1 128 [id-u32 id-kn id-k id-u1])
            (op1 249 [id-hdr])
            (op1 248 [id-exit])
            ;; Scale reduced workgroup sum -> Q16.16 i32 & perform ONLY 1 atomic per weight!
            (op1 133 [id-f32 id-q0f id-a0 id-fscale]) (op1 110 [id-i32 id-q0i id-q0f])
            (op1 133 [id-f32 id-q1f id-a1 id-fscale]) (op1 110 [id-i32 id-q1i id-q1f])
            (op1 133 [id-f32 id-q2f id-a2 id-fscale]) (op1 110 [id-i32 id-q2i id-q2f])
            (op1 133 [id-f32 id-q3f id-a3 id-fscale]) (op1 110 [id-i32 id-q3i id-q3f])
            (op1 65 [id-psb-i32 id-pa0 id-gacc-var id-u0 id-u0]) (op1 234 [id-i32 id-o0 id-pa0 id-u1 id-u0 id-q0i])
            (op1 65 [id-psb-i32 id-pa1 id-gacc-var id-u0 id-u1]) (op1 234 [id-i32 id-o1 id-pa1 id-u1 id-u0 id-q1i])
            (op1 65 [id-psb-i32 id-pa2 id-gacc-var id-u0 id-u2]) (op1 234 [id-i32 id-o2 id-pa2 id-u1 id-u0 id-q2i])
            (op1 65 [id-psb-i32 id-pa3 id-gacc-var id-u0 id-u3]) (op1 234 [id-i32 id-o3 id-pa3 id-u1 id-u0 id-q3i])
            (op1 249 [id-merge])
            (op1 248 [id-merge])
            (op1 253 []) (op1 56 [])))
        bytes (spirv/words->le-bytes words)]
    {:mode :workgroup-linear4-grad :words words :bytes bytes :byte-len (* 4 (count words))}))

(defn emit-multi4-sgd-step-kernel
  "1-thread GPU shader: updates weights[0..3] -= grad_acc[0..3] * weights[4] and zeroes grad_acc[0..3]."
  []
  (let [id-void 1 id-fn-t 2 id-bool 3 id-u32 4 id-i32 5 id-f32 6
        id-arr-f32 7 id-ssbo-f32 8 id-psb-f32-st 9 id-psb-f32 10
        id-arr-i32 11 id-ssbo-i32 12 id-psb-i32-st 13 id-psb-i32 14
        id-u0 15 id-u1 16 id-u4 17 id-i0 18
        id-w-var 19 id-gacc-var 20 id-main 21
        id-entry 22 id-hdr 23 id-body 24 id-cont 25 id-exit 26
        id-plr 27 id-lr 28 id-j 29 id-lt 30 id-pw 31 id-w 32
        id-pg 33 id-gi 34 id-gf 35 id-dl 36 id-wn 37 id-jn 38
        bound 39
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
            (op1 71 [id-w-var    34 0]) (op1 71 [id-w-var    33 0])
            (op1 71 [id-gacc-var 34 0]) (op1 71 [id-gacc-var 33 1])
            (op1 19 [id-void]) (op1 33 [id-fn-t id-void]) (op1 20 [id-bool])
            (op1 21 [id-u32 32 0]) (op1 21 [id-i32 32 1]) (op1 22 [id-f32 32])
            (op1 29 [id-arr-f32 id-f32]) (op1 30 [id-ssbo-f32 id-arr-f32])
            (op1 32 [id-psb-f32-st 12 id-ssbo-f32]) (op1 32 [id-psb-f32 12 id-f32])
            (op1 29 [id-arr-i32 id-i32]) (op1 30 [id-ssbo-i32 id-arr-i32])
            (op1 32 [id-psb-i32-st 12 id-ssbo-i32]) (op1 32 [id-psb-i32 12 id-i32])
            (op1 43 [id-u32 id-u0 0]) (op1 43 [id-u32 id-u1 1]) (op1 43 [id-u32 id-u4 4])
            (op1 43 [id-i32 id-i0 0])
            (op1 59 [id-psb-f32-st id-w-var    12])
            (op1 59 [id-psb-i32-st id-gacc-var 12])
            (op1 54 [id-void id-main 0 id-fn-t])
            (op1 248 [id-entry])
            (op1 65 [id-psb-f32 id-plr id-w-var id-u0 id-u4]) (op1 61 [id-f32 id-lr id-plr])
            (op1 249 [id-hdr])
            (op1 248 [id-hdr])
            (op1 245 [id-u32 id-j id-u0 id-entry id-jn id-cont])
            (op1 176 [id-bool id-lt id-j id-u4])
            (op1 246 [id-exit id-cont 0])
            (op1 250 [id-lt id-body id-exit])
            (op1 248 [id-body])
            (op1 65 [id-psb-f32 id-pw id-w-var    id-u0 id-j]) (op1 61 [id-f32 id-w  id-pw])
            (op1 65 [id-psb-i32 id-pg id-gacc-var id-u0 id-j]) (op1 61 [id-i32 id-gi id-pg])
            (op1 111 [id-f32 id-gf id-gi])
            (op1 133 [id-f32 id-dl id-gf id-lr])
            (op1 131 [id-f32 id-wn id-w id-dl])
            (op1 62 [id-pw id-wn])
            (op1 62 [id-pg id-i0])
            (op1 249 [id-cont])
            (op1 248 [id-cont])
            (op1 128 [id-u32 id-jn id-j id-u1])
            (op1 249 [id-hdr])
            (op1 248 [id-exit])
            (op1 253 []) (op1 56 [])))
        bytes (spirv/words->le-bytes words)]
    {:mode :multi4-sgd :words words :bytes bytes :byte-len (* 4 (count words))}))

(defn- approx= [a b eps]
  (< (if (< (- a b) 0.0) (- b a) (- a b)) eps))

(let [sh-grad (emit-workgroup-linear4-grad-kernel)
      sh-sgd  (emit-multi4-sgd-step-kernel)
      info    (ec.gpu/info)]
  (wb/assert-eq! "Workgroup SRAM shader SPIR-V valid" (:ok (spirv/validate-words (:words sh-grad))) true)
  (wb/assert-eq! "Multi-4 SGD shader SPIR-V valid"    (:ok (spirv/validate-words (:words sh-sgd))) true)

  (when (:available info)
    ;; Generate 1,024 3D samples: true y = 2.0*x0 - 1.5*x1 + 3.0*x2 + 0.75
    (let [n      1024
          packed (loop [i 0 acc []]
                   (if (>= i n)
                     acc
                     (let [x0 (- (/ (double (rem (* i 17) 97)) 97.0) 0.5)
                           x1 (- (/ (double (rem (* i 31) 89)) 89.0) 0.5)
                           x2 (- (/ (double (rem (* i 47) 83)) 83.0) 0.5)
                           y  (+ (* 2.0 x0) (* -1.5 x1) (* 3.0 x2) 0.75)]
                       (recur (+ i 1) (-> acc (conj x0) (conj x1) (conj x2) (conj y))))))
          epochs    120
          lr        0.6
          inv-scale (/ (* 2.0 lr) (* (double n) 65536.0))
          b-xs      (ec.gpu/alloc-ssbo packed)
          b-w       (ec.gpu/alloc-ssbo [0.0 0.0 0.0 0.0 inv-scale])
          b-gacc    (ec.gpu/alloc-i32-ssbo [0 0 0 0])]
      (try
        ;; Run ALL 120 epochs over 1,024 3D samples in ONE SINGLE Vulkan command buffer!
        (let [gpu-us (ec.gpu/dispatch-graph!
                       [{:bytes (:bytes sh-grad) :bindings [b-xs b-w b-gacc] :groups 16}
                        {:bytes (:bytes sh-sgd)  :bindings [b-w b-gacc]      :groups 1}]
                       epochs)
              ws     (ec.gpu/read-ssbo b-w 0 4)]
          (wb/assert-eq! "w0 converged near 2.0"  (approx= (nth ws 0)  2.0  0.05) true)
          (wb/assert-eq! "w1 converged near -1.5" (approx= (nth ws 1) -1.5  0.05) true)
          (wb/assert-eq! "w2 converged near 3.0"  (approx= (nth ws 2)  3.0  0.05) true)
          (wb/assert-eq! "b  converged near 0.75" (approx= (nth ws 3)  0.75 0.05) true)
          (println (str "[proto27_workgroup_shared_mlp_autodiff] PASS | LIVE GPU=" (first (:gpus info))
                        " | Workgroup SRAM + OpControlBarrier (64x fewer atomics!)"
                        " | 120 epochs x 1,024 3D samples in ONE VkCommandBuffer = " (/ gpu-us 1000.0) " ms!"
                        " | learned=" ws " [target [2.0 -1.5 3.0 0.75]]")))
        (finally
          (ec.gpu/free-ssbo! b-xs)
          (ec.gpu/free-ssbo! b-w)
          (ec.gpu/free-ssbo! b-gacc))))))
