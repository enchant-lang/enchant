(ns test.ec.ml.native-tensor-and-spirv-test
  (:require [ec.compute.ml :as ml]
            [ec.compute.backend.spirv :as spirv]
            [ec.runtime.compiler.profile :as pgo]
            [ec.dev.check.test]))

;; ============================================================================
;; Workstream E Verification:
;;   1. Native AVX2 FMA tensor micro-kernels (dot, matmul, relu, reverse-mode AD)
;;   2. 100% Pure-Enchant SPIR-V 1.3 compute binary emitter & structural validator
;;   3. Self-hosted Proof-Guided Specialization (`ec.runtime.compiler.profile`) -> live Option C stencils
;; ============================================================================

;; 1. Native AVX2 FMA dot, matmul, ReLU, and reverse-mode linear backward
(ec.dev.check.test/assert-eq! "AVX2 dot exact" (ec.compute.ml/dot [1.0 2.0 3.0 4.0 5.0] [2.0 0.5 1.0 3.0 2.0]) 28.0)

(let [x  [1.0 2.0 3.0 4.0]
      w  [5.0 6.0 7.0 8.0]
      y  (ml/dense-forward-avx2 x w 2 2 2 false)
      yr (ml/dense-forward-avx2 [-1.0 2.0 3.0 -4.0] [1.0 0.0 0.0 1.0] 2 2 2 true)
      bg (ml/dense-backward-avx2 x w [1.0 0.0 0.0 1.0] 2 2 2)]
  (ec.dev.check.test/assert-eq! "AVX2 2x2 matmul exact" y [19.0 22.0 43.0 50.0])
  (ec.dev.check.test/assert-eq! "AVX2 fused ReLU clamps negatives" yr [0.0 2.0 3.0 0.0])
  (ec.dev.check.test/assert-eq! "AVX2 reverse-mode dX = dY * W^T" (:dx bg) [5.0 7.0 6.0 8.0])
  (ec.dev.check.test/assert-eq! "AVX2 reverse-mode dW = X^T * dY" (:dw bg) [1.0 3.0 2.0 4.0]))

;; Guarded empty-dataset train-linear does not divide by zero
(let [empty-res (ml/train-linear 1.0 0.0 [] 0.1 5)]
  (ec.dev.check.test/assert-eq! "train-linear empty dataset safe" (:w empty-res) 1.0))

;; 2. 100% Pure-Enchant SPIR-V 1.3 Compute Binary Emitter + Offline Structural Validator
(let [mod (spirv/emit-compute-kernel {:name "vec_fma" :local-size [64 1 1] :op :fmul})
      val (spirv/validate-words (:words mod))]
  (ec.dev.check.test/assert-eq! "SPIR-V binary validated ok" (:ok val) true)
  (ec.dev.check.test/assert-eq! "SPIR-V magic == 0x07230203" (first (:words mod)) spirv/SPIRV_MAGIC)
  (ec.dev.check.test/assert-eq! "SPIR-V exact 4-byte word alignment" (:byte-len mod) (* 4 (:word-count mod)))
  (ec.dev.check.test/assert-eq! "SPIR-V emitted 14 instructions" (:instructions val) 14)
  ;; Corrupt magic must be rejected by validator
  (let [bad (spirv/validate-words (assoc (:words mod) 0 12345))]
    (ec.dev.check.test/assert-eq! "SPIR-V validator catches corrupt magic" (:error bad) :bad-magic)))

;; 3. Self-hosted Proof-Guided Specialization (`ec.runtime.compiler.profile`) -> live Option C x86_64 stencil
(let [p0 (pgo/new-profile 3)
      p1 (pgo/record-observation p0 :route-port 8080)
      p2 (pgo/record-observation p1 :route-port 8080)
      ;; Not yet specialized at 2 calls (< threshold 3)
      _  (ec.dev.check.test/assert-eq! "cold before threshold" (get-in p2 [:specialized :route-port]) nil)
      p3 (pgo/record-observation p2 :route-port 8080)]
  ;; Promoted to live Option C x86_64 machine code on call 3!
  (ec.dev.check.test/assert-eq! "promoted to Option C stencil" (some? (get-in p3 [:specialized :route-port])) true)
  (ec.dev.check.test/assert-eq! "native Option C stencil returns 8080"
                 (pgo/call-specialized p3 :route-port (fn [] -1)) 8080)
  ;; Live invalidation & re-specialization on config change!
  (let [p4 (pgo/invalidate-and-respecialize! p3 :route-port 9443)]
    (ec.dev.check.test/assert-eq! "gen bumped to 2" (get-in p4 [:specialized :route-port :gen]) 2)
    (ec.dev.check.test/assert-eq! "re-specialized stencil returns 9443"
                   (pgo/call-specialized p4 :route-port (fn [] -1)) 9443))
  ;; Combine runtime profile with static ec.anf/inspect proofs to pick Tier-1 JIT candidates
  (let [src "(defn hot-pure [x] (+ x 1))\n(defn hot-impure [a] (swap! a inc))\n(defn cold-pure [x] (* x 2))"
        hp  (-> (pgo/new-profile 2)
                (pgo/record-observation "hot-pure" 1)
                (pgo/record-observation "hot-pure" 2)
                (pgo/record-observation "hot-impure" 1)
                (pgo/record-observation "hot-impure" 2)
                (pgo/record-observation "cold-pure" 1))
        cands (pgo/select-jit-candidates src hp)]
    (ec.dev.check.test/assert-eq! "only hot-pure selected (pure+unbox+hot)" (mapv :name cands) ["hot-pure"])))

(println "ALL native_tensor_and_spirv_test checks passed!")
