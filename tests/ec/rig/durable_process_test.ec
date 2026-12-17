(ns test.ec.rig.durable-process-test
  (:require [datom :as d]
            [dev.test]
            [rig.mesh :as mesh]
            [rig.mesh.sim :as mesh-sim]))

(defn- temp-dir [tag]
  (let [p (str (ec.sys/tmp-dir) "/ec-m13-" tag "-" (ec.sys/unique-id))]
    (ec.io.files/mkdir-p p)
    p))

(defn- cleanup-dir! [p]
  (when (and p (ec.io.files/exists? p))
    (ec.io.files/rm-rf p)))

(defn- order-decide [prior payload ctx]
  (let [st (or (:state prior) {:stage :new :escalated? false})]
    (case (:op payload)
      :create
      {:type :order
       :version 1
       :state {:stage :awaiting-payment :order-id (:order-id payload) :amount (:amount payload)}
       :status :waiting
       :wait {:key "payment-confirmation" :deadline-at (+ (:now ctx) 500)}
       :result {:order-id (:order-id payload) :stage :awaiting-payment}
       :obligations [{:id (str (:command-id ctx) "/invoice")
                      :kind :send-invoice
                      :payload {:order-id (:order-id payload) :amount (:amount payload)}}]}
      :pay
      (if (= :awaiting-payment (:stage st))
        {:state (assoc st :stage :paid :payment-ref (:ref payload))
         :status :completed
         :result {:paid true :ref (:ref payload)}
         :obligations [{:id (str (:command-id ctx) "/ship")
                        :kind :dispatch-shipment
                        :payload {:order-id (:order-id st)}}]}
        {:refuse :not-awaiting-payment
         :result {:refused :not-awaiting-payment :stage (:stage st)}})
      {:refuse :unknown-op})))

(defn- timeout-decide [prior payload _ctx]
  (let [st (:state prior)]
    {:state (assoc st :stage :timed-out :escalated? true :deadline (:deadline-at payload))
     :status :failed
     :result {:escalated true :wait-key (:wait-key payload)}
     :obligations [{:id (str (:id prior) "/escalate/" (:seq prior))
                    :kind :escalate-order
                    :payload {:order-id (:order-id st)}}]}))

;; 1. Durable process idempotency, conflict detection, fencing, session floors,
;;    :uncertain outbox safety, disk reopen, and deterministic deadline recovery.
(let [dir (temp-dir "proc-reopen")
      t0 100000]
  (try
    (let [m1 (mesh/start! {:dir dir :nodes {:orders {:role :primary}}})]
      (try
        (let [tok1 (mesh/acquire-lease! m1 :orders "order-worker" "worker-1" 5000 {:now t0})
              r1 (mesh/step-process! m1 :orders "ord-42" "cmd-create-42"
                                     {:op :create :order-id "ord-42" :amount 250}
                                     order-decide {:lease tok1 :now t0})
              r1-dup (mesh/step-process! m1 :orders "ord-42" "cmd-create-42"
                                         {:op :create :order-id "ord-42" :amount 250}
                                         order-decide {:lease tok1 :now (+ t0 10)})]
          (dev.test/assert-eq! "initial step not replayed" (:replayed? r1) false)
          (dev.test/assert-eq! "initial seq is 1" (:seq r1) 1)
          (dev.test/assert-eq! "initial status waiting" (:proc-status r1) :waiting)
          (dev.test/assert-eq! "emitted 1 obligation" (count (:obligations r1)) 1)
          (dev.test/assert-eq! "duplicate command replays" (:replayed? r1-dup) true)
          (dev.test/assert-eq! "replay returns identical result" (:result r1-dup) (:result r1))
          (dev.test/assert-eq! "outbox not duplicated on replay"
                               (count (mesh/list-obligations m1 :orders {:proc-id "ord-42"})) 1)

          ;; Conflicting payload under same command-id fails closed
          (let [conflict (try
                           (mesh/step-process! m1 :orders "ord-42" "cmd-create-42"
                                               {:op :create :order-id "ord-42" :amount 999}
                                               order-decide {:lease tok1 :now (+ t0 20)})
                           nil
                           (catch e (ex-data e)))]
            (dev.test/assert-eq! "conflicting command-id refused" (:kind conflict) :command-conflict))

          ;; Lease handoff -> stale owner fenced on both writes and authoritative reads
          (let [tok2 (mesh/handoff-lease! m1 :orders tok1 "worker-2" 5000 {:now (+ t0 30)})
                stale-write (try
                              (mesh/step-process! m1 :orders "ord-42" "cmd-stale-pay"
                                                  {:op :pay :ref "bad"}
                                                  order-decide {:lease tok1 :now (+ t0 40)})
                              nil
                              (catch e (ex-data e)))
                auth-db (mesh/read-db m1 :orders {:consistency :authoritative
                                                  :lease tok2 :now (+ t0 45)})
                stale-read (try
                             (mesh/read-db m1 :orders {:consistency :authoritative
                                                       :lease tok1 :now (+ t0 45)})
                             nil
                             (catch e (ex-data e)))
                cur-t (d/basis-t auth-db)
                ok-sess (mesh/read-db m1 :orders {:consistency :session :min-basis cur-t})
                lag-err (try
                          (mesh/read-db m1 :orders {:consistency :session :min-basis (+ cur-t 50)})
                          nil
                          (catch e (ex-data e)))]
            (dev.test/assert-eq! "handoff epoch 2" (:epoch tok2) 2)
            (dev.test/assert-eq! "stale fenced write rejected" (some? stale-write) true)
            (dev.test/assert-eq! "authoritative read succeeded" (pos? cur-t) true)
            (dev.test/assert-eq! "stale authoritative read refused" (:kind stale-read) :authority-refused)
            (dev.test/assert-eq! "session floor satisfied" (d/basis-t ok-sess) cur-t)
            (dev.test/assert-eq! "future session floor refused" (:kind lag-err) :session-lag)

            ;; Uncertain outbox timeout is preserved and NOT auto-retried
            (let [sent (atom 0)
                  settled (mesh/dispatch-obligations!
                            m1 :orders "worker-2"
                            (fn [_ob]
                              (swap! sent inc)
                              (throw (ex-info "provider timeout" {:outcome :uncertain})))
                            {:lease tok2 :now (+ t0 50)})
                  retry (mesh/dispatch-obligations!
                          m1 :orders "worker-2"
                          (fn [_ob] (swap! sent inc) {:status :done :result :oops})
                          {:lease tok2 :now (+ t0 60)})]
              (dev.test/assert-eq! "called external provider once" @sent 1)
              (dev.test/assert-eq! "obligation marked uncertain" (:status (first settled)) :uncertain)
              (dev.test/assert-eq! "uncertain obligation not auto-retried" (count retry) 0))))
        (finally
          (mesh/close! m1))))

    ;; Restart from disk: process state and deadline survive PID death
    (let [m2 (mesh/start! {:dir dir :nodes {:orders {:role :primary}}})]
      (try
        (let [p (mesh/read-process m2 :orders "ord-42")]
          (dev.test/assert-eq! "process survived restart" (some? p) true)
          (dev.test/assert-eq! "waiting status survived" (:status p) :waiting)
          (dev.test/assert-eq! "deadline survived" (:deadline-at p) (+ t0 500))
          (dev.test/assert-eq! "nothing fires before deadline"
                               (count (mesh/fire-deadlines! m2 :orders timeout-decide {:now (+ t0 499)})) 0)
          (let [fired (mesh/fire-deadlines! m2 :orders timeout-decide {:now (+ t0 500)})
                fired-again (mesh/fire-deadlines! m2 :orders timeout-decide {:now (+ t0 600)})
                p-after (mesh/read-process m2 :orders "ord-42")
                done (mesh/dispatch-obligations!
                       m2 :orders "recovery-worker"
                       (fn [ob] {:status :done :result {:escalated (:payload ob)}})
                       {:now (+ t0 610)})]
            (dev.test/assert-eq! "deadline fired once" (count fired) 1)
            (dev.test/assert-eq! "second sweep fires zero" (count fired-again) 0)
            (dev.test/assert-eq! "process transitioned to failed" (:status p-after) :failed)
            (dev.test/assert-eq! "escalated state recorded" (:escalated? (:state p-after)) true)
            (dev.test/assert-eq! "deadline cleared" (:deadline-at p-after) nil)
            (dev.test/assert-eq! "escalation obligation dispatched" (count done) 1)
            (dev.test/assert-eq! "escalation settled done" (:status (first done)) :done)))
        (finally
          (mesh/close! m2))))
    (finally
      (cleanup-dir! dir))))

;; 2. Real Unix-socket peer exchange through rig.mesh
(let [dir (temp-dir "unix-sync")
      sock-path (str dir "/east.sock")]
  (try
    (let [m (mesh/start! {:dir dir
                          :nodes {:east {:role :primary}
                                  :west {:role :replica :needs [:east]}}})
          listener (elem (ec.io.net/listen-unix sock-path :line) 1)]
      (try
        (mesh/put-register! m :east "policy" "v1-over-unix")
        (let [me (ec.system.process/self)]
          (spawn (fn []
                   (mesh/serve-register-unix! m :east "policy" listener)
                   (mesh/serve-register-unix! m :east "policy" listener)
                   (ec.system.process/send me :unix-sync-done)))
          (let [_ (mesh/pull-register-unix! m :west "policy" sock-path)
                w-snap (mesh/read-register m :west "policy")]
            (receive :unix-sync-done :ok (after 5000 (throw (ex-info "unix server fiber timed out" {}))))
            (dev.test/assert-eq! "west received value over unix socket" (:values w-snap) ["v1-over-unix"])
            (dev.test/assert-eq! "west converged over unix socket" (:status w-snap) :present)))
        (finally
          (try (ec.io.net/close listener) (catch _ nil))
          (mesh/close! m))))
    (finally
      (cleanup-dir! dir))))

;; 3. Multi-seed DST chaos fuzzing over real durable Datom nodes
(let [res (mesh-sim/fuzz 6 {:edits 10 :drop-mod 5 :dup-mod 4 :max-jitter 6})]
  (dev.test/assert-eq! "DST 6 seeds ok" (:ok? res) true)
  (dev.test/assert-eq! "DST passed all 6" (:passed res) 6)
  (dev.test/assert-eq! "DST zero lost acknowledged edits" (:lost-edits res) 0)
  (dev.test/assert-eq! "DST zero duplicate outbox effects" (:duplicate-effects res) 0)
  (dev.test/assert-eq! "DST all stale tokens rejected" (:total-stale-rejections res) 12)
  (dev.test/assert-eq! "DST exact outbox executions" (:total-outbox-executions res) 12))

(println "PASS: durable_process_test")
