(ns bench.engineering-followups.async-ownership
 (:require [proc.callback :as callback]))

(defn measure [area variant trial operations action]
 (let [start (ec.core.time/monotonic-time :microsecond)
       before (elem (ec.system.process/info (ec.system.process/self) :reductions) 1)
       result (action)
       elapsed (- (ec.core.time/monotonic-time :microsecond) start)
       reductions (- (elem (ec.system.process/info (ec.system.process/self) :reductions) 1) before)]
  (println "ASYNC-BENCH" (pr-str {:area area :variant variant :trial trial
    :operations operations :elapsed-us elapsed :caller-reductions reductions :result result}))))

(defn worker-trial [variant n]
 (let [parent (ec.system.process/self)]
  (loop [i 0]
   (if (= i n) i
    (let [tag (ec.system.process/make-ref)
          body (fn [] (ec.system.process/send parent [:complete tag]))
          worker (case variant
                   :raw (ec.system.process/start body)
                   :conveyed (let [token (BeamLisp.Env/capture)]
                               (ec.system.process/start (fn [] (BeamLisp.Env/bind token)
                                              (BeamLisp.Refs/apply_heap_bound) (body))))
                   :owned (spawn body))
          ref (ec.system.process/watch :process worker)]
     (receive [:complete seen] :when (= tag seen) :ok
      (after 10000 (throw (ex-info "worker benchmark timed out" {}))))
     (receive [:DOWN seen :process _ _] :when (= ref seen) :ok
      (after 10000 (throw (ex-info "worker did not exit" {}))))
     (recur (inc i)))))))

(defn run []
 (let [f (fn [x] (+ x 1)) registration (callback/register! f)
       baseline (ets/info :beam_lisp_code_leases :size)]
  (try
   ;; warm both paths; alternate order, no source/SDK rebuild inside trials.
   (doseq [variant [:raw :conveyed :owned]] (worker-trial variant 10))
   (doseq [trial (range 6)]
    (doseq [variant (nth [[:raw :conveyed :owned] [:owned :conveyed :raw]
                         [:conveyed :raw :owned] [:owned :raw :conveyed]
                         [:raw :owned :conveyed] [:conveyed :owned :raw]] trial)]
     (measure :process-spawn variant trial 100 #(worker-trial variant 100)))
    (doseq [owned? (if (even? trial) [false true] [true false])]
     (measure :retained-invoke (if owned? :registered :direct) trial 1000
      #(loop [i 0 total 0]
        (if (= i 1000) total
         (recur (inc i) (+ total (if owned? (callback/invoke! registration [i]) (f i)))))))))
   (when (not= baseline (ets/info :beam_lisp_code_leases :size))
    (throw (ex-info "Normal completion leaked executable leases" {})))
   (finally (callback/unregister! registration)))))

(run)
