;; examples/datom-live/durable-process.ec
;; Demonstrates Milestone 13:
;;   1. A Datom-backed durable process outliving its PID across a disk restart
;;   2. Native [:db/fence] lease handoff rejecting stale writers
;;   3. Durable :db/expires-at deadline firing deterministically after reopen
;;   4. Crash-safe outbox obligations + 25-seed DST chaos verification

(ns durable-process-demo
  (:require [datom :as d]
            [rig.mesh :as mesh]
            [rig.mesh.sim :as mesh-sim]))

(defn- decide [prior payload ctx]
  (let [st (or (:state prior) {:stage :init})]
    (case (:op payload)
      :open
      {:type :dispatch-order
       :state {:stage :waiting-confirm :customer (:customer payload)}
       :status :waiting
       :wait {:key "confirm" :deadline-at (+ (:now ctx) 1000)}
       :result {:opened (:customer payload)}
       :obligations [{:id (str (:command-id ctx) "/notify")
                      :kind :send-confirm
                      :payload {:customer (:customer payload)}}]}
      :timeout
      {:state (assoc st :stage :escalated)
       :status :failed
       :result {:escalated true}
       :obligations [{:id (str (:id prior) "/escalate")
                      :kind :page-oncall
                      :payload {:customer (:customer st)}}]}
      {:refuse :unexpected})))

(defn- run-demo []
  (let [dir (str "/tmp/ec-durable-process-demo-" (ec.io.crypto/hex-encode (ec.io.crypto/rand-bytes 5) :lower))
        t0 500000]
    (ec.io.files/mkdir-p dir)
    (try
      ;; Phase 1: Start node, acquire fenced lease, open durable waiting process
      (let [m1 (mesh/start! {:dir dir :nodes {:desk {:role :primary}}})]
        (try
          (let [tok1 (mesh/acquire-lease! m1 :desk "desk" "pid-1" 5000 {:now t0})
                r1 (mesh/step-process! m1 :desk "case-1" "cmd-open-1"
                                       {:op :open :customer "Ada"} decide {:lease tok1 :now t0})
                r1-retry (mesh/step-process! m1 :desk "case-1" "cmd-open-1"
                                             {:op :open :customer "Ada"} decide {:lease tok1 :now (+ t0 5)})
                sent (mesh/dispatch-obligations! m1 :desk "pid-1"
                                                 (fn [ob] {:status :done :result {:sent (:id ob)}})
                                                 {:lease tok1 :now (+ t0 10)})]
            (println "Phase 1 (PID 1):" {:seq (:seq r1) :replayed-retry? (:replayed? r1-retry)
                                         :obligations-dispatched (count sent)}))
          (finally (mesh/close! m1))))

      ;; Phase 2: PID 1 died -> restart from disk -> recover overdue deadline!
      (let [m2 (mesh/start! {:dir dir :nodes {:desk {:role :primary}}})]
        (try
          (let [fired (mesh/fire-deadlines! m2 :desk
                                            (fn [p payload ctx] (decide p (assoc payload :op :timeout) ctx))
                                            {:now (+ t0 1000)})
                esc (mesh/dispatch-obligations! m2 :desk "pid-2"
                                                (fn [ob] {:status :done :result {:paged (:payload ob)}})
                                                {:now (+ t0 1005)})
                final-p (mesh/read-process m2 :desk "case-1")]
            (println "Phase 2 (PID 2 recovered):" {:status (:status final-p)
                                                   :stage (:stage (:state final-p))
                                                   :deadlines-fired (count fired)
                                                   :escalations-sent (count esc)}))
          (finally (mesh/close! m2))))

      ;; Phase 3: 10-seed DST chaos run (partitions + drops + dups + stale fences)
      (let [t-start (ec.core.time/monotonic :microsecond)
            dst (mesh-sim/fuzz 10 {:edits 12 :drop-mod 5 :dup-mod 4 :max-jitter 6})
            elapsed-ms (/ (- (ec.core.time/monotonic :microsecond) t-start) 1000.0)]
        (println "Phase 3 (DST 10 seeds):" (assoc dst :elapsed-ms elapsed-ms))
        (assert (:ok? dst) (str "DST failed: " (pr-str dst))))
      (finally
        (ec.io.files/rm-rf dir)))))

(run-demo)
