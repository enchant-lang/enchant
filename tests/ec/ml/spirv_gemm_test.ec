(ns test.ec.ml.spirv-gemm-test
  (:require [compute.backend.spirv :as spirv]
            [compute.backend.spirv.gemm :as gemm]))

;; Two rows of W times two input vectors. The batched kernel interleaves
;; lanes at each column and stores the result in the same lane order.
(defn check-gemm [kernel inputs cells expected]
  (assert (:ok (spirv/validate-words (:words kernel))))
  (when (:available (compute.gpu/info))
    (let [bindings (mapv compute.gpu/alloc-ssbo
                         [[1.0 2.0 3.0 4.0 4.0 3.0 2.0 1.0]
                          inputs [0.0 0.0 0.0 0.0] [2.0 4.0 cells 0.0]])]
      (try
        (compute.gpu/dispatch! (:bytes kernel) bindings (gemm/groups-for kernel cells))
        (assert (= expected (compute.gpu/read-ssbo (nth bindings 2) 0 4)))
        (finally (doseq [buffer bindings] (compute.gpu/free-ssbo! buffer)))))))

(check-gemm (gemm/emit-gemm-kernel 8)
            [1.0 0.0 0.0 0.0 0.0 1.0 0.0 0.0] 4 [1.0 4.0 2.0 3.0])
(check-gemm (gemm/emit-gemm-batched-kernel 8 2)
            [1.0 0.0 0.0 1.0 0.0 0.0 0.0 0.0] 2 [1.0 2.0 4.0 3.0])
