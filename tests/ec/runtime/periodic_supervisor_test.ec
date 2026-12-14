(ns ec.runtime.periodic-supervisor-test
  (:require [ec.system.concurrent.actor :as actor] [ec.data.durable :as disk]))

(defn reason [watch]
  (receive [:DOWN ref :process _ why] :when (= ref watch) why (after 5000 :timeout)))

;; A timeout is not permission to close a handle. Let the in-flight
;; write finish and confirm no replacement starts while draining.
(let [me (ec.system.process/self) opened (atom 0)
      path (str (ec.sys/tmp-dir) "/supervisor-" (ec.sys/pid) "-" (ec.sys/unique-id))
      store (disk/open path)
      spec (actor/periodic :commit 60000
             (fn []
               (swap! opened inc)
               (fn [_]
                 (ec.system.process/send me :writing)
                 (receive :finish :ok (after 5000 (throw "lost test barrier")))
                 (disk/commit! store [[:put "turn" "complete"]] true)
                 (ec.system.process/send me :written)
                 (throw "lost reply"))))
      tree (actor/start-supervisor [spec] 1)
      child (actor/supervisor-child tree :commit)
      watch (ec.system.process/monitor tree)]
  (assert (receive :writing true (after 2000 false)))
  (assert (= :timeout (actor/shutdown! tree 30)))
  (assert (and (ec.system.process/alive? child) (ec.system.process/alive? tree)))
  (ec.system.process/send child :finish)
  (assert (receive :written true (after 2000 false)))
  (assert (= :normal (reason watch)))
  (assert (= 1 @opened))
  (assert (not (ec.system.process/alive? child)))
  (disk/close store)
  (let [reopened (disk/open path)]
    (try
      (assert (= "complete" (disk/get reopened "turn")))
      (finally (disk/close reopened) (ec.io.files/rm-rf path)))))

;; Exhaustion closes the sibling too, including when the restarted
;; worker fails immediately on its first tick.
(let [n (atom 0) me (ec.system.process/self)
      broken (actor/periodic :broken 60000
               (fn []
                 (fn [_]
                   (when (= 1 (swap! n inc))
                     (receive :fail :ok (after 5000 nil)))
                   (throw "commit interrupted"))))
      idle (actor/periodic :idle 60000 (fn [] (fn [_] (ec.system.process/send me :ready))))
      tree (actor/start-supervisor [broken idle] 1)
      sibling (actor/supervisor-child tree :idle)
      watch (ec.system.process/monitor tree)]
  (assert (receive :ready true (after 2000 false)))
  (ec.system.process/send (actor/supervisor-child tree :broken) :fail)
  (assert (= :max-restarts-exceeded (reason watch)))
  (assert (= 2 @n))
  (assert (not (ec.system.process/alive? sibling))))

;; An unexpected supervisor exit also interrupts a long idle interval.
(let [owner (ec.system.process/self)
      spec (actor/periodic :idle 60000 (fn [] (fn [_] (ec.system.process/send owner :waiting))))
      tree (actor/start-supervisor [spec] 1)
      child (actor/supervisor-child tree :idle)
      watch (ec.system.process/monitor child)]
  (assert (receive :waiting true (after 2000 false)))
  (ec.system.process/exit tree :kill)
  (assert (= :normal (reason watch))))

(let [s (actor/periodic :duplicate 100 (fn [] (fn [_] nil)))]
  (assert (= :invalid-supervisor
             (try (actor/start-supervisor [s s] 2) (catch e (:kind (ex-data e)))))))
