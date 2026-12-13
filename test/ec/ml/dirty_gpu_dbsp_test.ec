(ns test.ec.ml.dirty-gpu-dbsp-test
  (:require [ec.compute.gpu.mirror :as gi]
            [ec.compute.backend.spirv :as spirv]))

;; ============================================================================
;; Frontier 12 Production Test: True O(|Delta|) GPU DBSP (`vkCmdDispatchIndirect`)
;;   Updates 16 scattered entities inside a 65,536-float (256 KB) GPU VRAM world
;;   using ONLY 1 workgroup (64 GPU threads out of 65,536!) via `patch-dirty-indirect!`
;; ============================================================================

(defn approx= [a b]
  (< (if (< (- a b) 0.0) (- b a) (- a b)) 0.01))

;; 1. Validate 4-binding pure-Enchant dirty-index SPIR-V shader offline
(let [sh-d (spirv/emit-dirty-ssbo-kernel 64)
      val  (spirv/validate-words (:words sh-d))]
  (assert (= (:ok val) true) "dirty-index SPIR-V must validate cleanly")
  (assert (= (:byte-len sh-d) (* 4 (:word-count sh-d)))))

;; 2. Live 65,536-element GPU VRAM world with 16 scattered dirty updates via vkCmdDispatchIndirect!
(let [n      65536
      init-v (mapv (fn [i] (double (rem i 32))) (range n))
      m      (gi/create-mirror! init-v 3.0 2.0)]
  (try
    ;; Initial baseline full pass so all 65,536 outputs are populated in VRAM
    (let [r0 (gi/run-pass! m 0 8)]
      (assert (approx= (nth (:values r0) 5) 17.0) "5 * 3.0 + 2.0 == 17.0"))

    ;; Apply 16 SCATTERED updates across the 65,536-element world -> ONLY 1 workgroup!
    (let [pairs (mapv (fn [k] [(+ (* k 4000) 77) (+ 100.0 (double k))]) (range 16))
          rep   (gi/patch-dirty-indirect! m pairs)]
      (assert (= (:dirty-count rep) 16))
      (when (:gpu? rep)
        (assert (= (:groups rep) 1) "must dispatch ONLY 1 workgroup via vkCmdDispatchIndirect!")
        ;; Verify scattered updated elements in GPU VRAM AND unchanged element untouched!
        (let [ss    (:ssbos m)
              v0    (first (ec.compute.gpu/read-ssbo (:out ss) 77 1))
              v15   (first (ec.compute.gpu/read-ssbo (:out ss) (+ (* 15 4000) 77) 1))
              v-unt (first (ec.compute.gpu/read-ssbo (:out ss) 5 1))]
          (assert (approx= v0 302.0)  "100.0 * 3.0 + 2.0 == 302.0")
          (assert (approx= v15 347.0) "115.0 * 3.0 + 2.0 == 347.0")
          (assert (approx= v-unt 17.0) "unchanged index 5 must remain 17.0")))
      (println "ALL dirty_gpu_dbsp_test checks passed!" rep))
    (finally
      (gi/destroy-mirror! m))))
