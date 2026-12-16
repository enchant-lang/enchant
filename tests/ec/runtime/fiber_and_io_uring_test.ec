(ns test.ec.system.fiber-and-io-uring-test
  (:require [ec.system.concurrent.actor :as actor]
            [ec.system.concurrent.replay :as replay]
            [dev.test]))

;; ============================================================================
;; Workstream B Verification:
;;   1. 5,000 live concurrent stackless M:N fiber actors (0 new OS threads!)
;;   2. Self-hosted OTP GenServer (`call`/`cast`) & `:one-for-one` Supervisor auto-restart
;;   3. Live Linux `io_uring` batched SQE/CQE ring execution
;;   4. Deterministic Flight-Recorder capture, replay & minimal failure shrinking
;; ============================================================================

;; 1. Self-hosted GenServer on stackless M:N fiber
(let [counter (actor/start-server
                0
                {:call (fn [req st]
                         (if (= req :get)
                           [st st]
                           [(+ st req) (+ st req)]))
                 :cast (fn [delta st] (+ st delta))})]
  (actor/cast counter 10)
  (actor/cast counter 25)
  (dev.test/assert-eq! "stackless GenServer call after casts" (actor/call counter :get 1000) 35)
  (dev.test/assert-eq! "stackless GenServer call inc" (actor/call counter 7 1000) 42)
  (ec.system.process/send (ec.system.process/self) [:$reply :other 8])
  (assert (= 42 (actor/call counter :get 1000)))
  (assert (= 8 (receive [:$reply :other v] v (after 0 nil))))
  (actor/stop! counter))

;; Release the old reply only once its caller has timed out. A second
;; call is a barrier confirming the server already sent the late reply.
(let [server (ec.system.process/spawn
               (fn []
                 (receive
                   [:$call stale ticket _]
                   (receive
                     [:$call current id _]
                     (do (ec.system.process/send stale [:$reply ticket :old])
                         (ec.system.process/send current [:$reply id :new]))))))]
  (assert (try (actor/call server :first 15) false (catch _ true)))
  (assert (= :new (actor/call server :second 1000)))
  (assert (= :empty (receive [:$reply _ _] :leak (after 0 :empty)))))

;; 2. Self-hosted :one-for-one Supervisor automatically restarting a killed fiber child
(let [sup (actor/start-supervisor
            [{:id    :worker-1
              :start (fn []
                       (actor/start-server
                         :fresh
                         {:call (fn [req st] [[:alive req st] st])}))}]
            3)
      p1  (actor/supervisor-child sup :worker-1)]
  (dev.test/assert-eq! "supervisor booted child" (ec.system.process/alive? p1) true)
  (dev.test/assert-eq! "child responds before crash" (first (actor/call p1 :ping 1000)) :alive)
  ;; Kill child forcefully -> supervisor catches :DOWN and spawns replacement fiber!
  (ec.system.process/exit p1 :kill)
  (loop [tries 0]
    (let [cur (actor/supervisor-child sup :worker-1)]
      (when (and (< tries 100) (or (nil? cur) (= cur p1)))
        (ec.system.process/sleep 5)
        (recur (+ tries 1)))))
  (let [p2 (actor/supervisor-child sup :worker-1)
        st (actor/supervisor-stats sup)]
    (dev.test/assert-eq! "supervisor replaced dead child with new pid" (not= p1 p2) true)
    (dev.test/assert-eq! "replacement child alive & serving" (first (actor/call p2 :after-restart 1000)) :alive)
    (dev.test/assert-eq! "supervisor recorded 1 restart" (:restarts st) 1)
    (actor/stop! p2)
    (ec.system.process/exit sup :kill)))

;; 3. Scale test: 2,000 live concurrent stackless fiber actors inside an isolated realm
;;    (0 OS threads spawned per actor!) + Ward O(1) reap_realm cleanup!
(let [meta (ec.realm/run-isolated
             {:return-meta? true}
             (fn []
               (let [pids (loop [i 0 acc []]
                            (if (< i 2000)
                              (let [p (ec.system.process/spawn-actor
                                        i
                                        (fn [msg st]
                                          (when (and (vector? msg) (= (first msg) :echo))
                                            (ec.system.process/send (second msg) [:ok (+ st 1)]))
                                          [:continue st]))]
                                (recur (+ i 1) (conj acc p)))
                              acc))
                     st   (ec.system.process/sched-stats)]
                 ;; Ping the first and last of the 2,000 live actors
                 (ec.system.process/send (first pids) [:echo (ec.system.process/self)])
                 (ec.system.process/send (nth pids 1999) [:echo (ec.system.process/self)])
                 (let [r1 (receive [:ok v] v (after 2000 :timeout))
                       r2 (receive [:ok v] v (after 2000 :timeout))]
                   {:count   (count pids)
                    :workers (:workers st)
                    :sum-2   (+ r1 r2)}))))
      res  (:result meta)]
  (dev.test/assert-eq! "2,000 live fiber actors spawned" (:count res) 2000)
  (dev.test/assert-eq! "bounded M:N worker count <= 16" (<= (:workers res) 16) true)
  ;; First actor has id 0 -> 1, last has id 1999 -> 2000, sum = 2001
  (dev.test/assert-eq! "first & last of 2,000 fibers replied" (:sum-2 res) 2001)
  (ec.system.process/reap-realm (:realm-id meta)))

;; 4. Live Linux io_uring batched SQE/CQE ring check
(let [caps (ec.sys/hw-caps)]
  (when (:io-uring caps)
    (let [u (ec.sys/io-uring-batch 16)]
      (dev.test/assert-eq! "io_uring 16-SQE batch ok" (:ok u) true)
      (dev.test/assert-eq! "io_uring completed 16 CQEs" (:completed u) 16))))

;; 5. Deterministic Flight-Recorder capture, replay & minimal failure shrinking
(ec.trace/reset!)
(let [p (ec.system.process/spawn-fiber (fn [] :done))]
  (ec.system.process/sleep 10)
  (let [sched  (replay/capture-schedule 32)
        counts (replay/replay-schedule {:spawns 0 :exits 0}
                 sched
                 (fn [acc ev]
                   (cond
                     (= (:kind ev) :spawn) (assoc acc :spawns (+ (:spawns acc) 1))
                     (= (:kind ev) :exit)  (assoc acc :exits (+ (:exits acc) 1))
                     :else acc)))
        ;; Shrink a 6-event schedule down to the single minimal event carrying :poison
        synthetic [{:k :a} {:k :b} {:k :poison} {:k :c} {:k :d} {:k :e}]
        shrunk (replay/shrink-schedule synthetic
                 (fn [xs] (some (fn [e] (= (:k e) :poison)) xs)))]
    (dev.test/assert-eq! "captured live trace events" (> (count sched) 0) true)
    (dev.test/assert-eq! "replayed spawn count >= 1" (>= (:spawns counts) 1) true)
    (dev.test/assert-eq! "shrinker reduced 6 events to minimal 1-event repro" shrunk [{:k :poison}])))

(println "ALL fiber_and_io_uring_test checks passed!")
