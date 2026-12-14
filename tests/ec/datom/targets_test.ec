(ns ec.datom.targets-test
  (:require [datom.change.dbsp.movable :as m] [datom.change.dbsp.totals :as t]
            [datom.change.dbsp.join :as j] [compute.gpu.mirror :as gpu] [live.app :as app]))

(let [srv (app/serve
            {:home "/" :principal (fn [_] "test")
             :worlds (fn [_ _] {})
             :routes [["/" (fn [_] [:main "local projection"])]]}
            {:port 0 :ip (tuple 127 0 0 1)})]
  (try
    (let [[out code] (ec.sys/cmd "node" ["tests/browser/datom-join.cjs" (:url srv)]
                        {:stderr_to_stdout true})]
      (when-not (zero? code)
        (throw (ex-info "Chromium WASM join failed" {:exit code :output out})))
      (println out))
    (finally (app/stop! srv))))

;; The device sees only synthetic dense slot indices and projected codes.
(defn cells [view]
  (let [touched (set (map (fn [[_ [l _]]] (:id l)) (:delta view)))]
    (mapv (fn [i] [i (case (get-in view [:state :joined i 1 :value])
                       :busy 1.0 :free 2.0 0.0)]) touched)))

(let [left {0 {:id 0 :slot :am} 1 {:id 1 :slot :am}}
      a (j/replica "A" 10 :slot left {:am {:value :busy}})
      b1 {:lineage "A" :position 11 :left {} :right {:am {:value :free}}}
      b2 {:lineage "A" :position 12 :left {0 {:id 0 :slot :pm}}
          :right {:am nil :pm {:value :busy}}}
      b (j/advance a b1)
      c (j/advance b b2)
      mirror (gpu/create-mirror! (vec (repeat 64 0.0)) 1.0 0.0)]
  (try
    (assert (= :position-mismatch (:error (j/advance a b2))))
    (assert (= :position-mismatch (:error (j/advance b (assoc b1 :right {})))))
    (assert (= :wrong-lineage (:error (j/advance b (assoc b2 :lineage "B")))))
    (assert (= (:state c) (:state (j/advance (j/replica "A" 11 :slot left (:right b1)) b2))))
    (gpu/run-pass! mirror 0 2)
    (doseq [[view expected] [[a [1.0 1.0]] [b [2.0 2.0]] [(j/advance b b1) [2.0 2.0]] [c [1.0 0.0]]]]
      (let [edits (cells view)]
        (when (seq edits) (gpu/patch-dirty-indirect! mirror edits))
        (assert (= expected (if (:gpu? mirror)
                              (compute.gpu/read-ssbo (get-in mirror [:ssbos :out]) 0 2)
                              (:values (gpu/run-pass! mirror 0 2)))))))
    (println :gpu (:gpu? mirror) :verified 4)
    (finally (gpu/destroy-mirror! mirror))))

;; Exercise device aggregation after repartition, including signed removals.
(when (:available (compute.gpu/info))
  (let [s (m/start "device" 1)
        before (m/advance-view {:join s :totals (t/start [1 2])}
                 (m/batch s [[1 42 3] [2 10 1]] [[1 12 2] [2 10 1]]) :gpu)
        c (m/freeze before)
        next (m/batch (:join before) [[1 42 -1]] [[1 12 -1] [1 13 2]])
        shadow (m/advance-view (m/thaw (:frame c) (:pin c) 2) next :gpu)
        active (m/advance-view before next :cpu)
        slot (atom active)]
    (assert (= :gpu (:target (:totals before)) (:target (:totals shadow))))
    ;; The signed update moved matching rows but left counts at [6 1].
    ;; A device reply from the previous cut must not become the owner.
    (assert (= (t/values (:totals before)) (t/values (:totals shadow))))
    (assert (= :unsealed
               (try (m/switch! slot active (assoc shadow :totals (:totals before))) nil
                    (catch e (:kind (ex-data e))))))
    (assert (= active @slot))
    (m/switch! slot active shadow)
    (assert (= {1 6 2 1} (t/values (:totals @slot))))
    (println "Vulkan checked before and after repartition")))
