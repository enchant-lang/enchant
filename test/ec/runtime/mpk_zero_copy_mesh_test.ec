(ns test.ec.runtime.mpk-zero-copy-mesh-test
  (:require [ec.concurrent.cluster :as cl]
            [ec.concurrent.cluster.routing :as mesh]))

;; ============================================================================
;; Frontier 7 Production Test: Proof-Carrying Zero-Copy MPK Mesh
;;   1) Multi-function module per-fn `:qtt-fns` linearity classification
;;   2) Same-host QTT-linear -> real dual-key hardware MPK zero-copy transfer!
;;   3) Same-host aliased -> safe copy-on-transfer
;;   4) Remote-host -> transparent `ec.concurrent.cluster` TCP RPC fallback!
;; ============================================================================

(let [src "(ns app.mesh)
(defn linear-send [x] (+ x 1))
(defn aliased-send [x] (+ x x))"
      r-lin-local  (mesh/plan-route src "linear-send" true)
      r-dup-local  (mesh/plan-route src "aliased-send" true)
      r-lin-remote (mesh/plan-route src "linear-send" false)]

  (assert (= (:transport r-lin-local) :mpk-zero-copy)
          "per-fn QTT linearity must route linear-send to :mpk-zero-copy")
  (assert (= (:transport r-dup-local) :mpk-copy-on-transfer)
          "aliased-send must route to safe :mpk-copy-on-transfer")
  (assert (= (:transport r-lin-remote) :cluster-tcp)
          "remote host must route to :cluster-tcp")

  ;; 1. Execute real dual-key hardware MPK zero-copy transfer!
  (let [payload {:order-id 9001 :items [10 20 30 40] :region :eu}
        res-mpk (mesh/send-mesh! r-lin-local payload)
        res-cpy (mesh/send-mesh! r-dup-local payload)]
    (assert (= (:transport res-mpk) :mpk-zero-copy))
    (assert (= (:decoded res-mpk) payload) "MPK zero-copy transfer must preserve exact payload")
    (when (:mpk (ec.sys/hw-caps))
      (assert (= (:hw-mpk res-mpk) true))
      (assert (not= (:pkey-a res-mpk) (:pkey-b res-mpk))))
    (assert (= (:transport res-cpy) :mpk-copy-on-transfer))
    (assert (= (:decoded res-cpy) payload))

    ;; 2. Verify remote route transparently uses live `ec.concurrent.cluster` TCP RPC!
    (let [node (cl/start-node! :remote-r1)]
      (try
        (let [res-tcp (mesh/send-mesh! r-lin-remote [:snapshot] {:host (:host node) :port (:port node)})]
          (assert (= (:transport res-tcp) :cluster-tcp))
          (assert (= (:node-id (:ok (:rpc res-tcp))) :remote-r1))
          (println "ALL mpk_zero_copy_mesh_test checks passed!"
                   {:hw-mpk      (:hw-mpk res-mpk)
                    :pkey-a      (:pkey-a res-mpk)
                    :pkey-b      (:pkey-b res-mpk)
                    :transfer-ns (:transfer-ns res-mpk)}))
        (finally
          (cl/stop-node! node))))))
