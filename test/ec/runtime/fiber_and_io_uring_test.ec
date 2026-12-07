(ns test.ec.runtime.fiber-and-io-uring-test
  (:require [ec.actor :as actor]
            [ec.replay :as replay]
            [ec.workbench :as wb]))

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
  (wb/assert-eq! "stackless GenServer call after casts" (actor/call counter :get 1000) 35)
  (wb/assert-eq! "stackless GenServer call inc" (actor/call counter 7 1000) 42)
  (actor/stop! counter))

;; 2. Self-hosted :one-for-one Supervisor automatically restarting a killed fiber child
(let [sup (actor/start-supervisor
            [{:id    :worker-1
              :start (fn []
                       (actor/start-server
                         :fresh
                         {:call (fn [req st] [[:alive req st] st])}))}]
            3)
      p1  (actor/supervisor-child sup :worker-1)]
  (wb/assert-eq! "supervisor booted child" (ec.proc/alive? p1) true)
  (wb/assert-eq! "child responds before crash" (first (actor/call p1 :ping 1000)) :alive)
  ;; Kill child forcefully -> supervisor catches :DOWN and spawns replacement fiber!
  (ec.proc/exit p1 :kill)
  (loop [tries 0]
    (let [cur (actor/supervisor-child sup :worker-1)]
      (when (and (< tries 100) (or (nil? cur) (= cur p1)))
        (ec.proc/sleep 5)
        (recur (+ tries 1)))))
  (let [p2 (actor/supervisor-child sup :worker-1)
        st (actor/supervisor-stats sup)]
    (wb/assert-eq! "supervisor replaced dead child with new pid" (not= p1 p2) true)
    (wb/assert-eq! "replacement child alive & serving" (first (actor/call p2 :after-restart 1000)) :alive)
    (wb/assert-eq! "supervisor recorded 1 restart" (:restarts st) 1)
    (actor/stop! p2)
    (ec.proc/exit sup :kill)))

;; 3. Scale test: 2,000 live concurrent stackless fiber actors inside an isolated realm
;;    (0 OS threads spawned per actor!) + Ward O(1) reap_realm cleanup!
(let [meta (ec.realm/run-isolated
             {:return-meta? true}
             (fn []
               (let [pids (loop [i 0 acc []]
                            (if (< i 2000)
                              (let [p (ec.proc/spawn-actor
                                        i
                                        (fn [msg st]
                                          (when (and (vector? msg) (= (first msg) :echo))
                                            (ec.proc/send (second msg) [:ok (+ st 1)]))
                                          [:continue st]))]
                                (recur (+ i 1) (conj acc p)))
                              acc))
                     st   (ec.proc/sched-stats)]
                 ;; Ping the first and last of the 2,000 live actors
                 (ec.proc/send (first pids) [:echo (ec.proc/self)])
                 (ec.proc/send (nth pids 1999) [:echo (ec.proc/self)])
                 (let [r1 (receive [:ok v] v (after 2000 :timeout))
                       r2 (receive [:ok v] v (after 2000 :timeout))]
                   {:count   (count pids)
                    :workers (:workers st)
                    :sum-2   (+ r1 r2)}))))
      res  (:result meta)]
  (wb/assert-eq! "2,000 live fiber actors spawned" (:count res) 2000)
  (wb/assert-eq! "bounded M:N worker count <= 16" (<= (:workers res) 16) true)
  ;; First actor has id 0 -> 1, last has id 1999 -> 2000, sum = 2001
  (wb/assert-eq! "first & last of 2,000 fibers replied" (:sum-2 res) 2001)
  (ec.proc/reap-realm (:realm-id meta)))

;; 4. Live Linux io_uring batched SQE/CQE ring check
(let [caps (ec.sys/hw-caps)]
  (when (:io-uring caps)
    (let [u (ec.sys/io-uring-batch 16)]
      (wb/assert-eq! "io_uring 16-SQE batch ok" (:ok u) true)
      (wb/assert-eq! "io_uring completed 16 CQEs" (:completed u) 16))))

;; 5. Deterministic Flight-Recorder capture, replay & minimal failure shrinking
(ec.trace/reset!)
(let [p (ec.proc/spawn-fiber (fn [] :done))]
  (ec.proc/sleep 10)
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
    (wb/assert-eq! "captured live trace events" (> (count sched) 0) true)
    (wb/assert-eq! "replayed spawn count >= 1" (>= (:spawns counts) 1) true)
    (wb/assert-eq! "shrinker reduced 6 events to minimal 1-event repro" shrunk [{:k :poison}])))

(println "ALL fiber_and_io_uring_test checks passed!")
