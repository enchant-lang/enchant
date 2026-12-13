(ns test.ec.ml.spirv-gemm-test
  (:require [ec.compute.backend.spirv :as spirv]
            [ec.compute.backend.spirv.gemm :as gemm]))

;; Two rows of W times two input vectors. The batched kernel interleaves
;; lanes at each column and stores the result in the same lane order.
(defn check-gemm [kernel inputs cells expected]
  (assert (:ok (spirv/validate-words (:words kernel))))
  (when (:available (ec.compute.gpu/info))
    (let [bindings (mapv ec.compute.gpu/alloc-ssbo
                         [[1.0 2.0 3.0 4.0 4.0 3.0 2.0 1.0]
                          inputs [0.0 0.0 0.0 0.0] [2.0 4.0 cells 0.0]])]
      (try
        (ec.compute.gpu/dispatch! (:bytes kernel) bindings (gemm/groups-for kernel cells))
        (assert (= expected (ec.compute.gpu/read-ssbo (nth bindings 2) 0 4)))
        (finally (doseq [buffer bindings] (ec.compute.gpu/free-ssbo! buffer)))))))

(check-gemm (gemm/emit-gemm-kernel 8)
            [1.0 0.0 0.0 0.0 0.0 1.0 0.0 0.0] 4 [1.0 4.0 2.0 3.0])
(check-gemm (gemm/emit-gemm-batched-kernel 8 2)
            [1.0 0.0 0.0 1.0 0.0 0.0 0.0 0.0] 2 [1.0 2.0 4.0 3.0])
