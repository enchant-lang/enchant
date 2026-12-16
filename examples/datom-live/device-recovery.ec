(ns example.device-recovery
  "Keep a rolling total when a device reply goes missing."
  (:require [datom.change.dbsp.totals :as totals]))

;; Two people per team. Vary the amount by team so that a reordered
;; lookup would be visible even if the grand total remained correct.
(def width 4096)
(def teams (range width))
(def people (range (* 2 width)))
(def dimension (into {} (map #(vector % (mod % width))) people))
(defn amount [team] (inc (mod team 17)))
(defn edits [sign]
  ;; One person contributes and a teammate offsets that contribution.
  (mapv (fn [i] [i (if (pos? sign) i (+ width i)) (* sign (amount i))]) teams))
(def add (edits 1))
(def remove-batch (edits -1))
(def extended? (= "extended" (ec.sys/env "DATOM_DEVICE")))
(def stall? (= "stall" (ec.sys/env "DATOM_DEVICE")))
(def batches (if extended? 128 8))
(def halfway (quot batches 2))
(def device (compute.gpu/info))
(def reads (atom 0))
(def callbacks (atom 0))
(defn now [] (ec.core.time/monotonic-time :microsecond))

(let [read! compute.gpu/read-i32-ssbo
      owner (ec.system.process/self)
      run (if stall? (partial totals/with-lookup dimension :auto 1000)
                     (partial totals/with-lookup dimension :auto))
      timings (atom [])]
  ;; Drop one reply after real dispatch and readback. The host has not
  ;; published the new totals yet. No device reset or driver changes.
  (with-redefs [compute.gpu/read-i32-ssbo
                (fn [buffer start n]
                  (let [values (read! buffer start n)]
                    (cond
                      (not= halfway (swap! reads inc)) values
                      stall? (do (ec.system.process/send owner [:held (ec.system.process/self)])
                                 (receive :resume values (after 15000 nil)))
                      :else (throw (ex-info "lost reply" {:reason :lost})))))]
    (run
      (fn [step]
        (swap! callbacks inc)
        (reduce (fn [old i]
                  (let [add? (odd? i)
                        start (now)
                        result (step old (if add? add remove-batch))
                        elapsed (- (now) start)]
                    (assert (= width (count result)))
                    (assert (every? (fn [team]
                                      (= (if add? (amount team) 0) (get result team)))
                                    teams))
                    (swap! timings conj elapsed)
                    result))
                nil (range 1 (inc batches)))))
    (when stall?
      ;; All subsequent CPU updates are complete before the GPU replies.
      (let [worker (receive [:held pid] pid (after 1000 nil))]
        (assert (and worker (ec.system.process/alive? worker)))
        (let [watch (ec.system.process/monitor worker)]
          (ec.system.process/send worker :resume)
          (assert (receive [:DOWN ref :process _ reason] :when (= watch ref) (= :normal reason)
                           (after 5000 false)))
          (assert (receive [:$reply _ _] false (after 0 true)))
          (println "Late worker exited with no pending reply.")))))
  (assert (= 1 @callbacks))
  (assert (= batches (count @timings)))
  (when (or stall? extended?) (assert (= halfway @reads)))
  (println (:gpus device) "verified batches" batches "device reads" @reads)
  (if (= halfway @reads)
    (let [median (fn [xs] (nth (vec (sort xs)) (quot (count xs) 2)))]
      (println "Batch microseconds" {:gpu-median (median (take (dec halfway) @timings))
                                     :retry (nth @timings (dec halfway))
                                     :cpu-median (median (drop halfway @timings))}))
    (println "CPU results verified. Device recovery was not exercised.")))
