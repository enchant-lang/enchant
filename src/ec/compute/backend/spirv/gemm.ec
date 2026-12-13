(ns ec.compute.backend.spirv.gemm
  (:require [ec.compute.backend.spirv :as spirv]))

;; ============================================================================
;; ec.compute.backend.spirv.gemm — batched dense GEMM as a pure-Enchant SPIR-V 1.3 compute kernel.
;;
;;   Y[b, r] = sum_k W[r, k] * X[b, k]        (row-major f32 storage buffers)
;;
;; One invocation computes one output cell with a counted, 4-way unrolled dot
;; product (four independent accumulators, structured OpLoopMerge + OpPhi).
;; The shape is data, not code: rows, cols and the live cell count are read from a
;; parameter buffer, so ONE compiled pipeline serves every matrix of a model and
;; every batch width. `cols` must be a multiple of 4.
;;
;;   binding 0  W       f32[rows * cols]
;;   binding 1  X       f32[batch * cols]
;;   binding 2  Y       f32[batch * rows]
;;   binding 3  params  f32[3] = [rows cols batch*rows]
;;
;; Dispatch with groups-x = ceil(batch * rows / local-x). Invocations past the
;; live cell count return without touching memory.
;; ============================================================================

(defn emit-gemm-kernel
  ([] (emit-gemm-kernel 64))
  ([local-x]
   (let [op (fn [opcode args] (into [(+ (* (+ 1 (count args)) 65536) opcode)] args))
         ;; types
         t-void 1 t-fn 2 t-bool 3 t-u32 4 t-f32 5 t-v3u 6 p-in-v3u 7 p-in-u32 8
         t-arr 9 t-st 10 p-sb-st 11 p-sb-f32 12
         ;; constants
         c0 13 c1 14 c2 15 c3 16 c4 17 f0 18
         ;; variables
         v-gid 19 v-w 20 v-x 21 v-y 22 v-p 23
         ;; function + blocks
         main 24 b-entry 25 b-work 26 b-head 27 b-body 28 b-cont 29 b-exit 30 b-merge 31
         ;; entry values
         pg 32 gid 33 pr 34 fr 35 rows 36 pc 37 fc 38 cols 39 pt 40 ft 41 total 42 live 43
         ;; work values
         bi 44 bt 45 ri 46 wo 47 xo 48
         ;; loop values
         k 49 a0 50 a1 51 a2 52 a3 53 lt 54 k-next 55
         ;; body values: for lane j, ids start at (+ 56 (* j 9))
         lane (fn [j] (+ 56 (* j 9)))
         s01 92 s23 93 sum 94 py 95
         bound 96
         acc-in  [a0 a1 a2 a3]
         acc-out (mapv (fn [j] (+ (lane j) 8)) [0 1 2 3])
         offs    [c0 c1 c2 c3]
         lane-code
         (fn [j]
           (let [b (lane j) kj b wi (+ b 1) xi (+ b 2) pw (+ b 3) wv (+ b 4) px (+ b 5) xv (+ b 6) m (+ b 7) an (+ b 8)]
             (concat
               (op 128 [t-u32 kj k (nth offs j)])
               (op 128 [t-u32 wi wo kj]) (op 128 [t-u32 xi xo kj])
               (op 65 [p-sb-f32 pw v-w c0 wi]) (op 61 [t-f32 wv pw])
               (op 65 [p-sb-f32 px v-x c0 xi]) (op 61 [t-f32 xv px])
               (op 133 [t-f32 m wv xv]) (op 129 [t-f32 an (nth acc-in j) m]))))
         sb-var (fn [v binding] (concat (op 71 [v 34 0]) (op 71 [v 33 binding])))
         words
         (vec
           (concat
             [spirv/SPIRV_MAGIC spirv/SPIRV_VERSION_1_3 0x00454300 bound 0]
             (op 17 [1]) (op 14 [0 1])
             (op 15 [5 main 0x6E69616D 0 v-gid])
             (op 16 [main 17 local-x 1 1])
             (op 71 [v-gid 11 28]) (op 71 [t-arr 6 4])
             (op 72 [t-st 0 35 0]) (op 71 [t-st 2])
             (sb-var v-w 0) (sb-var v-x 1) (sb-var v-y 2) (sb-var v-p 3)
             (op 19 [t-void]) (op 33 [t-fn t-void]) (op 20 [t-bool])
             (op 21 [t-u32 32 0]) (op 22 [t-f32 32]) (op 23 [t-v3u t-u32 3])
             (op 32 [p-in-v3u 1 t-v3u]) (op 32 [p-in-u32 1 t-u32])
             (op 29 [t-arr t-f32]) (op 30 [t-st t-arr])
             (op 32 [p-sb-st 12 t-st]) (op 32 [p-sb-f32 12 t-f32])
             (op 43 [t-u32 c0 0]) (op 43 [t-u32 c1 1]) (op 43 [t-u32 c2 2])
             (op 43 [t-u32 c3 3]) (op 43 [t-u32 c4 4]) (op 43 [t-f32 f0 0])
             (op 59 [p-in-v3u v-gid 1])
             (op 59 [p-sb-st v-w 12]) (op 59 [p-sb-st v-x 12]) (op 59 [p-sb-st v-y 12]) (op 59 [p-sb-st v-p 12])
             (op 54 [t-void main 0 t-fn])
             (op 248 [b-entry])
             (op 65 [p-in-u32 pg v-gid c0]) (op 61 [t-u32 gid pg])
             (op 65 [p-sb-f32 pr v-p c0 c0]) (op 61 [t-f32 fr pr]) (op 109 [t-u32 rows fr])
             (op 65 [p-sb-f32 pc v-p c0 c1]) (op 61 [t-f32 fc pc]) (op 109 [t-u32 cols fc])
             (op 65 [p-sb-f32 pt v-p c0 c2]) (op 61 [t-f32 ft pt]) (op 109 [t-u32 total ft])
             (op 176 [t-bool live gid total])
             (op 247 [b-merge 0]) (op 250 [live b-work b-merge])
             (op 248 [b-work])
             (op 134 [t-u32 bi gid rows]) (op 132 [t-u32 bt bi rows]) (op 130 [t-u32 ri gid bt])
             (op 132 [t-u32 wo ri cols]) (op 132 [t-u32 xo bi cols])
             (op 249 [b-head])
             (op 248 [b-head])
             (op 245 [t-u32 k c0 b-work k-next b-cont])
             (op 245 [t-f32 a0 f0 b-work (nth acc-out 0) b-cont])
             (op 245 [t-f32 a1 f0 b-work (nth acc-out 1) b-cont])
             (op 245 [t-f32 a2 f0 b-work (nth acc-out 2) b-cont])
             (op 245 [t-f32 a3 f0 b-work (nth acc-out 3) b-cont])
             (op 176 [t-bool lt k cols])
             (op 246 [b-exit b-cont 0]) (op 250 [lt b-body b-exit])
             (op 248 [b-body])
             (lane-code 0) (lane-code 1) (lane-code 2) (lane-code 3)
             (op 249 [b-cont])
             (op 248 [b-cont])
             (op 128 [t-u32 k-next k c4]) (op 249 [b-head])
             (op 248 [b-exit])
             (op 129 [t-f32 s01 a0 a1]) (op 129 [t-f32 s23 a2 a3]) (op 129 [t-f32 sum s01 s23])
             (op 65 [p-sb-f32 py v-y c0 gid]) (op 62 [py sum])
             (op 249 [b-merge])
             (op 248 [b-merge])
             (op 253 []) (op 56 [])))
         bytes (spirv/words->le-bytes words)]
     {:mode :gemm :local-x local-x :unroll 4 :words words :bytes bytes
      :word-count (count words) :byte-len (* 4 (count words)) :bound bound})))

(defn groups-for
  "Workgroups needed for `cells` output cells at this kernel's local size."
  [kernel cells]
  (quot (+ cells (- (:local-x kernel) 1)) (:local-x kernel)))


;; ============================================================================
;; Batched kernel: one weight read serves `bt` batch rows.
;;
;; The kernel above streams a whole weight row per output cell, so a batch of B
;; rows reads W from memory B times and the GPU is bound by memory traffic.
;; Here one invocation owns a weight row and `bt` accumulators: each weight is
;; loaded once and multiplied into `bt` activations that sit next to each other.
;;
;;   binding 0  W       f32[rows * cols]                      row-major
;;   binding 1  XT      f32[groups * cols * bt]               xt[g][k][j] = x[g*bt + j][k]
;;   binding 2  Y       f32[groups * rows * bt]               y[g][r][j]
;;   binding 3  params  f32[3] = [rows cols groups*rows]
;;
;; Dispatch with groups-x = ceil(groups * rows / local-x).
;; ============================================================================

(defn emit-gemm-batched-kernel
  ([] (emit-gemm-batched-kernel 64 16))
  ([local-x bt]
   (let [op   (fn [opcode args] (into [(+ (* (+ 1 (count args)) 65536) opcode)] args))
         nid  (atom 0)
         id!  (fn [] (swap! nid inc))
         ids! (fn [n] (mapv (fn [_] (id!)) (range n)))
         t-void (id!) t-fn (id!) t-bool (id!) t-u32 (id!) t-f32 (id!) t-v3u (id!)
         p-in-v3u (id!) p-in-u32 (id!) t-arr (id!) t-st (id!) p-sb-st (id!) p-sb-f32 (id!)
         cj   (ids! bt)                       ;; u32 constants 0 .. bt-1
         c0   (nth cj 0) c1 (id!) c2 (id!) c-bt (id!) f0 (id!)
         v-gid (id!) v-w (id!) v-x (id!) v-y (id!) v-p (id!)
         main (id!) b-entry (id!) b-work (id!) b-head (id!) b-body (id!) b-cont (id!) b-exit (id!) b-merge (id!)
         pg (id!) gid (id!) pr (id!) fr (id!) rows (id!) pc (id!) fc (id!) cols (id!) pt (id!) ft (id!) total (id!) live (id!)
         gi (id!) gt (id!) ri (id!) wo (id!) xg (id!) xo (id!) yo (id!)
         k (id!) lt (id!) k-next (id!)
         acc  (ids! bt) acc2 (ids! bt)
         wi (id!) pw (id!) wv (id!) kb (id!) xb (id!)
         xi (ids! bt) px (ids! bt) xv (ids! bt) mj (ids! bt)
         yi (ids! bt) py (ids! bt)
         bound (+ @nid 1)
         sb-var (fn [v binding] (concat (op 71 [v 34 0]) (op 71 [v 33 binding])))
         words
         (vec
           (concat
             [spirv/SPIRV_MAGIC spirv/SPIRV_VERSION_1_3 0x00454300 bound 0]
             (op 17 [1]) (op 14 [0 1])
             (op 15 [5 main 0x6E69616D 0 v-gid])
             (op 16 [main 17 local-x 1 1])
             (op 71 [v-gid 11 28]) (op 71 [t-arr 6 4])
             (op 72 [t-st 0 35 0]) (op 71 [t-st 2])
             (sb-var v-w 0) (sb-var v-x 1) (sb-var v-y 2) (sb-var v-p 3)
             (op 19 [t-void]) (op 33 [t-fn t-void]) (op 20 [t-bool])
             (op 21 [t-u32 32 0]) (op 22 [t-f32 32]) (op 23 [t-v3u t-u32 3])
             (op 32 [p-in-v3u 1 t-v3u]) (op 32 [p-in-u32 1 t-u32])
             (op 29 [t-arr t-f32]) (op 30 [t-st t-arr])
             (op 32 [p-sb-st 12 t-st]) (op 32 [p-sb-f32 12 t-f32])
             (mapcat (fn [j] (op 43 [t-u32 (nth cj j) j])) (range bt))
             (op 43 [t-u32 c1 1]) (op 43 [t-u32 c2 2]) (op 43 [t-u32 c-bt bt]) (op 43 [t-f32 f0 0])
             (op 59 [p-in-v3u v-gid 1])
             (op 59 [p-sb-st v-w 12]) (op 59 [p-sb-st v-x 12]) (op 59 [p-sb-st v-y 12]) (op 59 [p-sb-st v-p 12])
             (op 54 [t-void main 0 t-fn])
             (op 248 [b-entry])
             (op 65 [p-in-u32 pg v-gid c0]) (op 61 [t-u32 gid pg])
             (op 65 [p-sb-f32 pr v-p c0 c0]) (op 61 [t-f32 fr pr]) (op 109 [t-u32 rows fr])
             (op 65 [p-sb-f32 pc v-p c0 c1]) (op 61 [t-f32 fc pc]) (op 109 [t-u32 cols fc])
             (op 65 [p-sb-f32 pt v-p c0 c2]) (op 61 [t-f32 ft pt]) (op 109 [t-u32 total ft])
             (op 176 [t-bool live gid total])
             (op 247 [b-merge 0]) (op 250 [live b-work b-merge])
             (op 248 [b-work])
             (op 134 [t-u32 gi gid rows]) (op 132 [t-u32 gt gi rows]) (op 130 [t-u32 ri gid gt])
             (op 132 [t-u32 wo ri cols])
             (op 132 [t-u32 xg gi cols]) (op 132 [t-u32 xo xg c-bt])
             (op 132 [t-u32 yo gid c-bt])
             (op 249 [b-head])
             (op 248 [b-head])
             (op 245 [t-u32 k c0 b-work k-next b-cont])
             (mapcat (fn [j] (op 245 [t-f32 (nth acc j) f0 b-work (nth acc2 j) b-cont])) (range bt))
             (op 176 [t-bool lt k cols])
             (op 246 [b-exit b-cont 0]) (op 250 [lt b-body b-exit])
             (op 248 [b-body])
             (op 128 [t-u32 wi wo k]) (op 65 [p-sb-f32 pw v-w c0 wi]) (op 61 [t-f32 wv pw])
             (op 132 [t-u32 kb k c-bt]) (op 128 [t-u32 xb xo kb])
             (mapcat (fn [j]
                       (concat
                         (op 128 [t-u32 (nth xi j) xb (nth cj j)])
                         (op 65 [p-sb-f32 (nth px j) v-x c0 (nth xi j)]) (op 61 [t-f32 (nth xv j) (nth px j)])
                         (op 133 [t-f32 (nth mj j) wv (nth xv j)])
                         (op 129 [t-f32 (nth acc2 j) (nth acc j) (nth mj j)])))
                     (range bt))
             (op 249 [b-cont])
             (op 248 [b-cont])
             (op 128 [t-u32 k-next k c1]) (op 249 [b-head])
             (op 248 [b-exit])
             (mapcat (fn [j]
                       (concat
                         (op 128 [t-u32 (nth yi j) yo (nth cj j)])
                         (op 65 [p-sb-f32 (nth py j) v-y c0 (nth yi j)]) (op 62 [(nth py j) (nth acc j)])))
                     (range bt))
             (op 249 [b-merge])
             (op 248 [b-merge])
             (op 253 []) (op 56 [])))
         bytes (spirv/words->le-bytes words)]
     {:mode :gemm-batched :local-x local-x :bt bt :words words :bytes bytes
      :word-count (count words) :byte-len (* 4 (count words)) :bound bound})))
