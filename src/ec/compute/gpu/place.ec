(ns ^:native ec.compute.gpu.place
  (:require [ec.compute.simd  :as buf]
            [ec.compute.backend.spirv :as spirv]))

;; ============================================================================
;; ec.compute.gpu.place — Frontiers 28, 30, 31 & 32: Proof-Directed 3-Tier Silicon
;; Placement Engine (256-Bit AVX2 CPU JIT <-> Multi-Core AVX2 <-> Zero-Boxing
;; Vulkan GPU SPIR-V 1.3)!
;;
;; 100% pure Enchant:
;;   - Compiles ONE unannotated pure Enchant `(defn name [x scale bias] body)`
;;     gated by `ec.anf/inspect` (`:pure true`, 0 witnesses) to BOTH:
;;       1) Native 256-bit x86_64 AVX2 machine code (`ec.buf/compile-defn->avx2`)
;;       2) Executable Vulkan SPIR-V 1.3 (`ec.compute.backend.spirv/compile-defn->spirv`)
;;   - Pre-warms reusable Vulkan SSBOs (`:pool`) with ZERO-BOXING `ec.buf` DMA!
;;   - `map-placed!`     (convenience API for ordinary Enchant vectors)
;;   - `map-placed-buf!` (ZERO-BOXING silicon API over unboxed `ec.buf` handles:
;;                        small N -> 1T AVX2 ~10 us; medium N -> multi-core AVX2;
;;                        huge N -> zero-boxing Vulkan GPU!)
;; ============================================================================

(defn create-placed!
  "Create a proof-gated, automatically placed 3-tier CPU/AVX2/GPU kernel from
   an unannotated pure Enchant `defn` function (zero duplicated source strings!).
   Supports 1-arity `(create-placed! fn)`, 2-arity `(create-placed! fn opts)`,
   and legacy 3-arity `(create-placed! src fn opts)`."
  ([cpu-fn] (create-placed! (ec.fn/source cpu-fn) cpu-fn {}))
  ([cpu-fn opts] (create-placed! (ec.fn/source cpu-fn) cpu-fn opts))
  ([src cpu-fn opts]
  (let [crossover     (or (:crossover opts) 1024)
        par-crossover (or (:par-crossover opts) 131072)
        gpu-buf-cross (or (:gpu-buf-crossover opts) 262144)
        threads       (or (:threads opts) 4)
        max-n         (or (:max-gpu-elems opts) 16384)
        groups-m      (max 1 (quot (+ max-n 63) 64))
        cap           (* groups-m 64)
        sh            (spirv/compile-defn->spirv src 64)
        avx2-k        (buf/compile-defn->avx2 src)
        info          (ec.compute.gpu/info)
        gpu?          (:available info)
        pool          (when gpu?
                        (let [b-in  (ec.compute.gpu/alloc-ssbo (vec (repeat cap 0.0)))
                              b-par (ec.compute.gpu/alloc-ssbo [1.0 0.0 0.0 0.0])
                              b-out (ec.compute.gpu/alloc-ssbo (vec (repeat cap 0.0)))]
                          (ec.compute.gpu/dispatch! (:bytes sh) [b-in b-par b-out] 1)
                          {:in b-in :params b-par :out b-out :cap cap}))]
    {:cpu-fn        cpu-fn
     :shader        sh
     :avx2          avx2-k
     :crossover     crossover
     :par-crossover par-crossover
     :gpu-buf-cross gpu-buf-cross
     :threads       threads
     :gpu?          gpu?
     :gpu-name      (first (:gpus info))
     :pool          pool})))

(defn map-placed!
  "Execute `placed` over an Enchant vector `xs`, automatically routing small N
   to `:cpu-jit` and large N to warm `:vulkan-gpu`."
  [placed xs scale bias]
  (let [n  (count xs)
        t0 (ec.lang.time/monotonic :nanosecond)]
    (if (or (not (:gpu? placed)) (< n (:crossover placed)))
      (let [out (mapv (fn [x] ((:cpu-fn placed) x scale bias)) xs)
            us  (/ (- (ec.lang.time/monotonic :nanosecond) t0) 1000.0)]
        {:device :cpu-jit :n n :us us :dispatch-us 0.0 :values out})
      (let [groups (max 1 (quot (+ n 63) 64))
            padded (* groups 64)
            pool   (:pool placed)]
        (if (and pool (<= padded (:cap pool)))
          (let [_       (ec.compute.gpu/patch-ssbo! (:in pool) 0 xs)
                _       (ec.compute.gpu/patch-ssbo! (:params pool) 0 [scale bias])
                disp-us (ec.compute.gpu/dispatch! (:bytes (:shader placed))
                                          [(:in pool) (:params pool) (:out pool)]
                                          groups)
                out     (ec.compute.gpu/read-ssbo (:out pool) 0 n)
                us      (/ (- (ec.lang.time/monotonic :nanosecond) t0) 1000.0)]
            {:device :vulkan-gpu :n n :us us :dispatch-us disp-us :reused-pool? true :values out})
          (let [xs-pad (if (= n padded) xs (loop [v (vec xs)] (if (< (count v) padded) (recur (conj v 0.0)) v)))
                b-in   (ec.compute.gpu/alloc-ssbo xs-pad)
                b-par  (ec.compute.gpu/alloc-ssbo [scale bias 0.0 0.0])
                b-out  (ec.compute.gpu/alloc-ssbo (vec (repeat padded 0.0)))]
            (try
              (let [disp-us (ec.compute.gpu/dispatch! (:bytes (:shader placed)) [b-in b-par b-out] groups)
                    out     (ec.compute.gpu/read-ssbo b-out 0 n)
                    us      (/ (- (ec.lang.time/monotonic :nanosecond) t0) 1000.0)]
                {:device :vulkan-gpu :n n :us us :dispatch-us disp-us :reused-pool? false :values out})
              (finally
                (ec.compute.gpu/free-ssbo! b-in)
                (ec.compute.gpu/free-ssbo! b-par)
                (ec.compute.gpu/free-ssbo! b-out)))))))))

(defn map-placed-buf!
  "Frontiers 30+31+32: ZERO-BOXING 3-tier execution over unboxed `ec.buf` handles
   `(in-buf -> out-buf)`!
   Pass optional `force-device` (`:avx2-1t`, `:avx2-par`, `:vulkan-gpu`, or `nil` for auto)."
  ([placed in-buf out-buf scale bias]
   (map-placed-buf! placed in-buf out-buf scale bias nil))
  ([placed in-buf out-buf scale bias force-device]
   (let [n      (buf/len in-buf)
         choice (or force-device
                    (cond
                      (and (:gpu? placed) (>= n (:gpu-buf-cross placed))) :vulkan-gpu
                      (>= n (:par-crossover placed))                      :avx2-par
                      :else                                               :avx2-1t))]
     (cond
       (= choice :avx2-1t)
       (let [us (buf/run! (:avx2 placed) in-buf out-buf scale bias)]
         {:device :avx2-1t :n n :us us :avx2? (:avx2? (:avx2 placed))})

       (= choice :avx2-par)
       (let [res (buf/run-par! (:avx2 placed) in-buf out-buf scale bias (:threads placed))]
         {:device :avx2-par :n n :us (:us res) :threads (:threads res)})

       :else
       (let [t0     (ec.lang.time/monotonic :nanosecond)
             groups (max 1 (quot (+ n 63) 64))
             padded (* groups 64)
             pool   (:pool placed)]
         (if (and (:gpu? placed) pool (<= padded (:cap pool)))
           (let [up-us   (ec.compute.gpu/patch-ssbo-buf! (:in pool) 0 in-buf)
                 _       (ec.compute.gpu/patch-ssbo! (:params pool) 0 [scale bias])
                 disp-us (ec.compute.gpu/dispatch! (:bytes (:shader placed))
                                           [(:in pool) (:params pool) (:out pool)]
                                           groups)
                 dn-us   (ec.compute.gpu/read-ssbo-buf! (:out pool) 0 out-buf n)
                 tot-us  (/ (- (ec.lang.time/monotonic :nanosecond) t0) 1000.0)]
             {:device :vulkan-gpu-zerobox :n n :us tot-us
              :upload-us up-us :dispatch-us disp-us :readback-us dn-us})
           (let [us (buf/run! (:avx2 placed) in-buf out-buf scale bias)]
             {:device :avx2-1t :n n :us us :avx2? (:avx2? (:avx2 placed))})))))))

(defn destroy-placed!
  "Release pre-allocated GPU pool SSBOs and AVX2 JIT kernel cleanly."
  [placed]
  (when (:avx2 placed)
    (buf/free-kernel! (:avx2 placed)))
  (when (and (:gpu? placed) (:pool placed))
    (let [p (:pool placed)]
      (ec.compute.gpu/free-ssbo! (:in p))
      (ec.compute.gpu/free-ssbo! (:params p))
      (ec.compute.gpu/free-ssbo! (:out p))))
  :destroyed)
