(ns research.connected-datom-consistency.veto
  (:require [ec.runtime.cluster.gpu :as g]
            [ec.runtime.cluster :as cl]
            [ec.compute.gpu.mirror :as m]))

;; Read-only with respect to real data. Both loopback nodes are disposable.
(let [c (g/start-cluster! [:a] 64 1.0 0.0)]
  (try
    (let [v (cl/start-node! :veto {:validate-fn (fn [_ _] false)})
          b (get (:mirrors c) :a)]
      (try
        (let [before (:values (m/run-pass! b 0 1))
              r (g/transact-sharded! (update c :nodes conj v) :trial [[0 77]])
              after (:values (m/run-pass! b 0 1))]
          (println {:device (:gpu? b) :before before :status (:status r)
                    :applied (:applied r) :after after
                    :abort-preserved? (and (= :aborted (:status r))
                                           (empty? (:applied r)) (= before after))}))
        (finally (cl/stop-node! v))))
    (finally (g/stop-cluster! c))))
