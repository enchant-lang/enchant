(ns ^:native ec.runtime.cluster.recovery
  (:require [ec.runtime.cluster          :as cl]
            [ec.runtime.cluster.trace    :as cdbg]
            [ec.compute.gpu.mirror        :as gi]
            [ec.dev.live.workspace :as lw]
            [ec.dev.check.verify.rules     :as rules]
            [ec.lang.conditions]))

;; ============================================================================
;; ec.runtime.cluster.recovery — Self-Healing Autonomous Distributed Cluster ("Live Immune System")
;;
;; 100% pure Enchant (0 lines of Rust).
;; Orchestrates the complete closed loop across all shipped subsystems:
;;   1. `diagnose-and-shrink`     — stitches live multi-node HLC causal DAG &
;;                                  shrinks noisy traces into minimal repros
;;   2. `verify-candidates-mpk!`  — evaluates candidate patches in parallel
;;                                  hardware-MPK sandboxes (`:mpk? true :cmd false`)
;;   3. `select-policy-on-gpu!`   — evaluates candidate numerical policy parameters
;;                                  on live GPU VRAM via `ec.compute.gpu.mirror/speculative-eval!`
;;   4. `propose-human-gated-patch!` — suspends for human approval over HTTP
;;                                  `POST /restart` and commits verified code +
;;                                  policy atomically across all TCP cluster nodes!
;; ============================================================================

(defn diagnose-and-shrink
  "Stitch global HLC causal DAG from `recorder`, walk root-cause ancestry from
   `anomaly-ev`, and shrink `noisy-schedule` to minimal events triggering `pred`."
  [recorder anomaly-ev noisy-schedule pred]
  (let [dag    (cdbg/stitch-causal-dag recorder)
        chain  (mapv :op (cdbg/trace-ancestry dag anomaly-ev))
        shrunk (cdbg/shrink-distributed-anomaly! noisy-schedule pred)]
    {:dag-len  (count dag)
     :ancestry chain
     :shrunk   shrunk}))

(defn verify-candidates-mpk!
  "Evaluate `candidates` (`[{:id kw :src str}]`) inside hardware-MPK isolated
   realms against `rule-list`. Returns `{:winners [...] :results [...]}`."
  ([candidates] (verify-candidates-mpk! candidates [(rules/require-zero-witnesses)]))
  ([candidates rule-list]
   (lw/evaluate-speculative-branches! candidates {:rules rule-list})))

(defn select-policy-on-gpu!
  "Run a live speculative GPU rollout across `policy-branches` on `gpu-mirror`,
   returning the winning policy map with minimal `score-fn` loss."
  [gpu-mirror policy-branches read-offset read-count score-fn]
  (gi/speculative-eval! gpu-mirror policy-branches read-offset read-count score-fn))

(defn propose-human-gated-patch!
  "Suspend inside `workspace` awaiting human approval (`:approve-patch` vs
   `:abort-patch` via HTTP `POST /restart`). On approval, atomically commits
   `tx-id` + `datoms` across all live TCP `nodes` via choreography-projected 2PC."
  [workspace nodes restart-id tx-id datoms timeout-ms]
  (lw/run-with-human-restarts!
    workspace
    :immune/deploy-gate
    {:approve-patch (fn [pkg]
                      (let [r (cl/transact-2pc! nodes (:tx-id pkg) (:datoms pkg))]
                        {:deployed (= :committed (:status r)) :status (:status r) :tx-id (:tx-id pkg)}))
     :abort-patch   (fn [_] {:deployed false :status :aborted})}
    :abort-patch
    timeout-ms
    (fn []
      (ec.lang.conditions/signal-condition {:type :immune/deploy-gate
                            :id   restart-id
                            :arg  {:tx-id tx-id :datoms datoms}}))))
