(ns ^:native ec.compute.backend.spirv.nn
  (:require [ec.compute.backend.spirv :as spirv]))

;; ============================================================================
;; ec.compute.backend.spirv.nn — Generalized Arbitrary-Width Pure-Enchant SPIR-V 1.3 Neural
;;               Network Compiler (`[D_in, H, 1]` ReLU MLP Forward + Analytical
;;               Reverse-Mode Backprop + Q16.16 `OpAtomicIAdd` in 1 VkCommandBuffer!)
;;
;; 100% pure Enchant (0 lines of Rust, 0 CUDA, 0 LLVM, 0 Python/PyTorch!).
;; Generalizes F34's hardcoded 2->4->1 kernel to ANY `[d-in hidden 1]` width!
;; ============================================================================

(defn- spv-op [opcode operands]
  (let [wc (+ 1 (count operands))]
    (into [(+ (* wc 65536) opcode)] operands)))

(defn weight-count
  "Total trainable parameters for a `[d-in, hidden, 1]` ReLU MLP:
   `hidden * (d-in + 1) + hidden + 1`."
  [d-in hidden]
  (+ (* hidden (+ d-in 1)) hidden 1))

(defn emit-mlp-grad-kernel
  "Compile a complete arbitrary-width `[d-in -> hidden (ReLU) -> 1]` MLP
   forward + analytical reverse-mode backprop + Q16.16 `OpAtomicIAdd` compute
   shader directly to validated SPIR-V 1.3 binary!
   Bindings:
     0 = data f32[] (packed `(d-in + 1)` floats/sample: `[x_0 .. x_{d-in-1} y]`)
     1 = weights f32[N+1] (`[w1_0.. , b1_0.. , w2_0.. , b2, inv_scale]`)
     2 = grad_acc i32[N]"
  ([d-in hidden] (emit-mlp-grad-kernel d-in hidden 4))
  ([d-in hidden local-x]
   (let [n-w1     (* hidden (+ d-in 1))
         n-w      (weight-count d-in hidden)
         stride   (+ d-in 1)
         max-k    (max (+ n-w 2) (+ stride 2) 4)
         id-void 1 id-fn-t 2 id-bool 3 id-u32 4 id-i32 5 id-f32 6 id-v3u 7
         id-pin-v3u 8 id-pin-u32 9
         id-arr-f32 10 id-ssbo-f32 11 id-psb-f32-st 12 id-psb-f32 13
         id-arr-i32 14 id-ssbo-i32 15 id-psb-i32-st 16 id-psb-i32 17
         id-f0 18 id-f1 19 id-fscale 20
         id-gid-var 21 id-data-var 22 id-w-var 23 id-gacc-var 24
         id-main 25 id-entry 26
         uconst-base 27
         uconst      (fn [k] (+ uconst-base k))
         uconst-ops  (vec (mapcat (fn [k] (spv-op 43 [id-u32 (+ uconst-base k) k])) (range max-k)))
         nid0        (+ uconst-base max-k)
         alloc-id    (fn [st] [(:nid st) (assoc st :nid (+ (:nid st) 1))])
         emit-raw    (fn [st opcode args]
                       (assoc st :ops (into (:ops st) (spv-op opcode args))))
         emit-atomic-add
         (fn [st w-idx grad-f32-id]
           (let [p1 (alloc-id st) id-qf (first p1) s1 (emit-raw (second p1) 133 [id-f32 id-qf grad-f32-id id-fscale])
                 p2 (alloc-id s1) id-qi (first p2) s2 (emit-raw (second p2) 110 [id-i32 id-qi id-qf])
                 p3 (alloc-id s2) id-pg (first p3) s3 (emit-raw (second p3) 65  [id-psb-i32 id-pg id-gacc-var (uconst 0) (uconst w-idx)])
                 p4 (alloc-id s3) id-old (first p4) s4 (emit-raw (second p4) 234 [id-i32 id-old id-pg (uconst 1) (uconst 0) id-qi])]
             s4))
         ;; 1. Load gid and sample base offset = gid * stride
         st0    {:nid nid0 :ops []}
         p-pgid (alloc-id st0) id-pgid (first p-pgid) st (emit-raw (second p-pgid) 65  [id-pin-u32 id-pgid id-gid-var (uconst 0)])
         p-gid  (alloc-id st)  id-gid  (first p-gid)  st (emit-raw (second p-gid)  61  [id-u32 id-gid id-pgid])
         p-base (alloc-id st)  id-base (first p-base) st (emit-raw (second p-base) 132 [id-u32 id-base id-gid (uconst stride)])
         ;; 2. Load inputs x_0..x_{d-in-1} and target y
         x-res  (loop [k 0 s st xs []]
                  (if (>= k d-in)
                    [xs s]
                    (let [pi (alloc-id s)  idx (first pi) s1 (if (= k 0)
                                                               [id-base s]
                                                               [idx (emit-raw (second pi) 128 [id-u32 idx id-base (uconst k)])])
                          idx-id (first s1)
                          s2     (second s1)
                          pp (alloc-id s2) ptr (first pp) s3 (emit-raw (second pp) 65 [id-psb-f32 ptr id-data-var (uconst 0) idx-id])
                          pv (alloc-id s3) val (first pv) s4 (emit-raw (second pv) 61 [id-f32 val ptr])]
                      (recur (+ k 1) s4 (conj xs val)))))
         x-ids  (first x-res)
         st     (second x-res)
         p-iy   (alloc-id st) id-iy (first p-iy) st (emit-raw (second p-iy) 128 [id-u32 id-iy id-base (uconst d-in)])
         p-py   (alloc-id st) id-py (first p-py) st (emit-raw (second p-py) 65  [id-psb-f32 id-py id-data-var (uconst 0) id-iy])
         p-y    (alloc-id st) id-y  (first p-y)  st (emit-raw (second p-y)  61  [id-f32 id-y id-py])
         ;; 3. Load all n-w trainable weights from SSBO binding 1
         w-res  (loop [k 0 s st ws []]
                  (if (>= k n-w)
                    [ws s]
                    (let [pp (alloc-id s)  ptr (first pp) s1 (emit-raw (second pp) 65 [id-psb-f32 ptr id-w-var (uconst 0) (uconst k)])
                          pv (alloc-id s1) val (first pv) s2 (emit-raw (second pv) 61 [id-f32 val ptr])]
                      (recur (+ k 1) s2 (conj ws val)))))
         w-ids  (first w-res)
         st     (second w-res)
         ;; 4. Forward hidden layer: for each j in 0..hidden:
         ;;    z_j = b1_j + sum_k(w1[j,k] * x_k), h_j = max(0, z_j), dr_j = (z_j > 0 ? 1 : 0)
         h-res  (loop [j 0 s st hs [] drs []]
                  (if (>= j hidden)
                    [hs drs s]
                    (let [w-off (* j (+ d-in 1))
                          b1-id (nth w-ids (+ w-off d-in))
                          z-res (loop [k 0 s2 s acc b1-id]
                                  (if (>= k d-in)
                                    [acc s2]
                                    (let [wk (nth w-ids (+ w-off k))
                                          xk (nth x-ids k)
                                          pm (alloc-id s2) m (first pm) s3 (emit-raw (second pm) 133 [id-f32 m wk xk])
                                          pa (alloc-id s3) a (first pa) s4 (emit-raw (second pa) 129 [id-f32 a acc m])]
                                      (recur (+ k 1) s4 a))))
                          z-id  (first z-res)
                          s1    (second z-res)
                          pgt   (alloc-id s1) gt (first pgt) s2 (emit-raw (second pgt) 186 [id-bool gt z-id id-f0])
                          ph    (alloc-id s2) h  (first ph)  s3 (emit-raw (second ph)  169 [id-f32 h  gt z-id id-f0])
                          pdr   (alloc-id s3) dr (first pdr) s4 (emit-raw (second pdr) 169 [id-f32 dr gt id-f1 id-f0])]
                      (recur (+ j 1) s4 (conj hs h) (conj drs dr)))))
         h-ids  (nth h-res 0)
         dr-ids (nth h-res 1)
         st     (nth h-res 2)
         ;; 5. Forward output layer: pred = b2 + sum_j(w2_j * h_j); err = pred - y
         b2-idx (+ n-w1 hidden)
         o-res  (loop [j 0 s st acc (nth w-ids b2-idx)]
                  (if (>= j hidden)
                    [acc s]
                    (let [wj (nth w-ids (+ n-w1 j))
                          hj (nth h-ids j)
                          pm (alloc-id s)  m (first pm) s1 (emit-raw (second pm) 133 [id-f32 m wj hj])
                          pa (alloc-id s1) a (first pa) s2 (emit-raw (second pa) 129 [id-f32 a acc m])]
                      (recur (+ j 1) s2 a))))
         id-pred (first o-res)
         st      (second o-res)
         p-err   (alloc-id st) id-err (first p-err) st (emit-raw (second p-err) 131 [id-f32 id-err id-pred id-y])
         ;; 6. Reverse-mode backprop: b2, then all hidden neurons j in 0..hidden
         st      (emit-atomic-add st b2-idx id-err)
         st-end  (loop [j 0 s st]
                   (if (>= j hidden)
                     s
                     (let [hj    (nth h-ids j)
                           drj   (nth dr-ids j)
                           w2-id (nth w-ids (+ n-w1 j))
                           w-off (* j (+ d-in 1))
                           pdw2  (alloc-id s)  dw2 (first pdw2) s1 (emit-raw (second pdw2) 133 [id-f32 dw2 id-err hj])
                           s2    (emit-atomic-add s1 (+ n-w1 j) dw2)
                           pew   (alloc-id s2) ew  (first pew)  s3 (emit-raw (second pew)  133 [id-f32 ew id-err w2-id])
                           pdz   (alloc-id s3) dz  (first pdz)  s4 (emit-raw (second pdz)  133 [id-f32 dz ew drj])
                           s5    (emit-atomic-add s4 (+ w-off d-in) dz)
                           s6    (loop [k 0 sk s5]
                                   (if (>= k d-in)
                                     sk
                                     (let [pdk (alloc-id sk) dk (first pdk) sk1 (emit-raw (second pdk) 133 [id-f32 dk dz (nth x-ids k)])
                                           sk2 (emit-atomic-add sk1 (+ w-off k) dk)]
                                       (recur (+ k 1) sk2))))]
                       (recur (+ j 1) s6))))
         bound  (:nid st-end)
         header [spirv/SPIRV_MAGIC spirv/SPIRV_VERSION_1_3 0x00454300 bound 0]
         words
         (vec
           (concat
             header
             (spv-op 17 [1]) (spv-op 14 [0 1])
             (spv-op 15 [5 id-main 0x6E69616D 0 id-gid-var])
             (spv-op 16 [id-main 17 local-x 1 1])
             (spv-op 71 [id-gid-var 11 28])
             (spv-op 71 [id-arr-f32 6 4]) (spv-op 72 [id-ssbo-f32 0 35 0]) (spv-op 71 [id-ssbo-f32 2])
             (spv-op 71 [id-arr-i32 6 4]) (spv-op 72 [id-ssbo-i32 0 35 0]) (spv-op 71 [id-ssbo-i32 2])
             (spv-op 71 [id-data-var 34 0]) (spv-op 71 [id-data-var 33 0])
             (spv-op 71 [id-w-var    34 0]) (spv-op 71 [id-w-var    33 1])
             (spv-op 71 [id-gacc-var 34 0]) (spv-op 71 [id-gacc-var 33 2])
             (spv-op 19 [id-void]) (spv-op 33 [id-fn-t id-void]) (spv-op 20 [id-bool])
             (spv-op 21 [id-u32 32 0]) (spv-op 21 [id-i32 32 1]) (spv-op 22 [id-f32 32])
             (spv-op 23 [id-v3u id-u32 3])
             (spv-op 32 [id-pin-v3u 1 id-v3u]) (spv-op 32 [id-pin-u32 1 id-u32])
             (spv-op 29 [id-arr-f32 id-f32]) (spv-op 30 [id-ssbo-f32 id-arr-f32])
             (spv-op 32 [id-psb-f32-st 12 id-ssbo-f32]) (spv-op 32 [id-psb-f32 12 id-f32])
             (spv-op 29 [id-arr-i32 id-i32]) (spv-op 30 [id-ssbo-i32 id-arr-i32])
             (spv-op 32 [id-psb-i32-st 12 id-ssbo-i32]) (spv-op 32 [id-psb-i32 12 id-i32])
             (spv-op 43 [id-f32 id-f0 0])
             (spv-op 43 [id-f32 id-f1 (spirv/f64->ieee754-f32-u32 1.0)])
             (spv-op 43 [id-f32 id-fscale (spirv/f64->ieee754-f32-u32 65536.0)])
             uconst-ops
             (spv-op 59 [id-pin-v3u    id-gid-var  1])
             (spv-op 59 [id-psb-f32-st id-data-var 12])
             (spv-op 59 [id-psb-f32-st id-w-var    12])
             (spv-op 59 [id-psb-i32-st id-gacc-var 12])
             (spv-op 54 [id-void id-main 0 id-fn-t])
             (spv-op 248 [id-entry])
             (:ops st-end)
             (spv-op 253 []) (spv-op 56 [])))
         bytes (spirv/words->le-bytes words)]
     {:mode :mlp-generic-grad :d-in d-in :hidden hidden :n-weights n-w :local-x local-x
      :words words :bytes bytes :word-count (count words) :byte-len (* 4 (count words))
      :hash (ec.io.crypto/sha256 bytes) :bound bound})))

(defn eval-mlp
  "Evaluate a trained `[d-in, hidden, 1]` ReLU MLP on CPU for exact parity verification."
  [d-in hidden weights xs]
  (let [n-w1 (* hidden (+ d-in 1))
        b2   (nth weights (+ n-w1 hidden))]
    (loop [j 0 acc b2]
      (if (>= j hidden)
        acc
        (let [w-off (* j (+ d-in 1))
              z     (loop [k 0 s (nth weights (+ w-off d-in))]
                      (if (>= k d-in)
                        s
                        (recur (+ k 1) (+ s (* (nth weights (+ w-off k)) (nth xs k))))))
              h     (if (> z 0.0) z 0.0)]
          (recur (+ j 1) (+ acc (* (nth weights (+ n-w1 j)) h))))))))

(defn- safe-div [a b]
  (if (or (= b 0) (= b 0.0)) 0.0 (/ a b)))

(defn- default-init-weights [d-in hidden]
  (let [n-w1 (* hidden (+ d-in 1))
        w1   (vec (mapcat (fn [j]
                            (let [ws (mapv (fn [k]
                                             (let [phase (rem (+ (* j 3) (* k 5) 1) 4)
                                                   sgn   (if (< phase 2) 1.0 -1.0)]
                                               (* sgn (+ 0.55 (* 0.11 (double (rem (+ j k) 4)))))))
                                           (range d-in))
                                  b1 (if (= (rem j 3) 0) -0.9 (+ -0.15 (* 0.25 (double (rem j 3)))))]
                              (conj ws b1)))
                          (range hidden)))
        w2   (mapv (fn [j] (if (= (rem j 2) 0) 0.7 -0.8)) (range hidden))]
    (conj (into w1 w2) 0.0)))

(defn train-mlp-gpu!
  "Train ANY `[d-in, hidden, 1]` ReLU MLP in ONE single `VkCommandBuffer` via
   `ec.compute.gpu/dispatch-graph!` (0 per-epoch PCIe readbacks, 0 external ML crates!).
   `samples`: vector of `[x_0 ... x_{d-in-1} y]` vectors.
   `opts`: `{:epochs 400 :lr 0.25 :init-weights [...]}`."
  [d-in hidden samples opts]
  (let [epochs    (or (:epochs opts) 400)
        lr        (double (or (:lr opts) 0.25))
        n-raw     (count samples)
        n-samples (if (> n-raw 0) n-raw 1)
        n-w       (weight-count d-in hidden)
        init-w    (vec (or (:init-weights opts) (default-init-weights d-in hidden)))
        packed    (vec (mapcat identity samples))
        local-x   (if (> n-samples 64) 64 n-samples)
        groups-x  (max 1 (quot (+ n-samples (- local-x 1)) local-x))
        sh-grad   (emit-mlp-grad-kernel d-in hidden local-x)
        sh-sgd    (spirv/emit-multi-n-sgd-step-kernel n-w)
        denom     (* (double n-samples) 65536.0)
        inv-sc    (safe-div (* lr 2.0) denom)
        w-buf-0   (conj init-w inv-sc)
        info      (ec.compute.gpu/info)
        gpu?      (:available info)]
    (if (not gpu?)
      {:gpu? false :d-in d-in :hidden hidden :n-weights n-w :weights init-w}
      (let [b-data (ec.compute.gpu/alloc-ssbo packed)
            b-w    (ec.compute.gpu/alloc-ssbo w-buf-0)
            b-g    (ec.compute.gpu/alloc-i32-ssbo (vec (repeat n-w 0)))]
        (try
          (let [graph-us (ec.compute.gpu/dispatch-graph!
                           [{:bytes (:bytes sh-grad) :bindings [b-data b-w b-g] :groups groups-x}
                            {:bytes (:bytes sh-sgd)  :bindings [b-w b-g]        :groups 1}]
                           epochs)
                w-final  (vec (take n-w (ec.compute.gpu/read-ssbo b-w 0 n-w)))
                preds    (mapv (fn [row] (eval-mlp d-in hidden w-final (subvec row 0 d-in))) samples)
                sse      (reduce (fn [acc i]
                                   (let [d (- (nth preds i) (nth (nth samples i) d-in))]
                                     (+ acc (* d d))))
                                 0.0
                                 (range n-raw))
                mse      (safe-div sse (double n-samples))]
            {:gpu?         true
             :gpu          (first (:gpus info))
             :d-in         d-in
             :hidden       hidden
             :n-weights    n-w
             :epochs       epochs
             :graph-us     graph-us
             :shader-bytes (+ (:byte-len sh-grad) (:byte-len sh-sgd))
             :weights      w-final
             :preds        preds
             :mse          mse})
          (finally
            (ec.compute.gpu/free-ssbo! b-data)
            (ec.compute.gpu/free-ssbo! b-w)
            (ec.compute.gpu/free-ssbo! b-g)))))))

(def emit-subgroup-linear4-grad-kernel spirv/emit-subgroup-linear4-grad-kernel)
(def emit-multi-n-sgd-step-kernel      spirv/emit-multi-n-sgd-step-kernel)
