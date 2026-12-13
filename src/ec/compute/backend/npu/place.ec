(ns ^:native ec.compute.backend.npu.place)

;; ============================================================================
;; ec.compute.backend.npu.place — the NPU as a placement tier for transformer rollouts.
;;
;; ec.compute.gpu.place routes a pure kernel between CPU JIT, multi-core AVX2 and Vulkan
;; by fixed element-count crossovers. This module extends that idea to the
;; XDNA 2 NPU and tightens both halves of the decision:
;;
;;   admission : the NPU tier is admitted only after the engine has compared
;;               every int32 cell the tiles returned against an exact integer
;;               reference on the CPU and found zero mismatches.
;;   routing   : the crossover is measured on this machine, at the batch width
;;               the caller will use, instead of being a constant.
;;
;; Every decision is returned as data (:placement) so a caller can record it.
;; ============================================================================

(defn create-placed-llm!
  "Load `gguf` on the CPU engine and, when the NPU and overlay exist, on the NPU engine.
   opts: :pdi :insts (32-tile int8 GEMM overlay, C[M,1024] = A[M,1024] x B[1024,1024])
         :m-rows (overlay M, default 256)  :verify-matmuls (default 64)."
  [gguf opts]
  (let [cpu  (ec.llm/load! gguf)
        npu? (and (ec.npu/available?) (ec.io.fs/exists? (str (:pdi opts))) (ec.io.fs/exists? (str (:insts opts))))
        npu  (when npu?
               (ec.llm/load! gguf {:engine :npu :pdi (:pdi opts) :insts (:insts opts)
                                   :m-rows (or (:m-rows opts) 256)
                                   :verify-matmuls (or (:verify-matmuls opts) 64)}))]
    {:cpu cpu :npu npu}))

(defn probe
  "One short K-wide rollout on `model`; returns throughput and where the arithmetic ran."
  [model k prompt]
  (let [r (ec.llm/rollouts! model prompt {:k k :temps [0.7] :max-tokens 12 :seed 1})]
    {:engine (:engine r) :tok-s (:tok-s r) :wall-ms (:wall-ms r)
     :npu-mac-share (:npu-mac-share r)
     :verified-cells (:verified-cells r) :mismatched-cells (:mismatched-cells r)}))

(defn decide
  "Pure placement decision from two probe results at width `k` (`npu-p` may be nil).
   The NPU is admitted only if it verified at least one cell with zero mismatches;
   it is chosen only if it is also faster at this width."
  [k cpu-p npu-p]
  (let [exact?  (boolean (and npu-p (> (:verified-cells npu-p) 0) (= 0 (:mismatched-cells npu-p))))
        faster? (boolean (and npu-p (> (:tok-s npu-p) (:tok-s cpu-p))))]
    {:k k :choice (if (and exact? faster?) :npu :cpu) :cpu cpu-p :npu npu-p
     :npu-admitted? exact?
     :reason (cond (nil? npu-p)   :npu-unavailable
                   (not exact?)  :npu-not-proved-exact
                   (not faster?) :cpu-faster-at-this-width
                   :else         :npu-exact-and-faster)}))

(defn calibrate!
  "Measure both tiers at width `k` and record the `decide` result as :placement."
  [placed k prompt]
  (let [cpu-p (probe (:cpu placed) k prompt)
        npu-p (when (:npu placed) (probe (:npu placed) k prompt))]
    (assoc placed :placement (decide k cpu-p npu-p))))

(defn force [placed tier]
  (assoc placed :placement {:choice tier :reason :forced}))

(defn rollouts-placed!
  "Run rollouts on whichever tier `calibrate!` (or `force`) chose."
  [placed prompt opts]
  (let [tier (or (:choice (:placement placed)) :cpu)]
    (ec.llm/rollouts! (if (and (= tier :npu) (:npu placed)) (:npu placed) (:cpu placed)) prompt opts)))
