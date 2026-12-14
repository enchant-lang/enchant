(ns ^:native ec.system.concurrent.replay)

;; ============================================================================
;; ec.system.concurrent.replay — Self-Hosted Deterministic Flight-Recorder Replay & Shrinker
;;
;; Bridges the live lock-free 16-byte Flight Recorder (`ec.trace/snapshot`) into
;; deterministic offline replay schedules and minimal failure shrinking.
;; ============================================================================

(defn capture-schedule
  "Snapshot the last `limit` live Flight Recorder events and normalize them into
   a deterministic zero-based relative-time replay schedule."
  [limit]
  (let [raw (ec.trace/snapshot limit)]
    (if (empty? raw)
      []
      (let [t0 (:ts-ns (first raw))]
        (mapv (fn [ev]
                {:offset-ns (- (:ts-ns ev) t0)
                 :subject   (:subject ev)
                 :kind      (:kind ev)
                 :detail    (:detail ev)})
              raw)))))

(defn replay-schedule
  "Deterministically fold a captured replay schedule through `step-fn` `(fn [state ev] next-state)`."
  [init-state schedule step-fn]
  (reduce step-fn init-state schedule))

(defn shrink-schedule
  "Delta-debugging shrinker: given a failing `schedule` and a predicate `(fn [sched] true-if-still-fails)`,
   returns a minimal failing subsequence deterministically!"
  [schedule fails?]
  (if (or (empty? schedule) (not (fails? schedule)))
    schedule
    (loop [cur schedule
           idx 0]
      (if (>= idx (count cur))
        cur
        (let [without (into (subvec cur 0 idx) (subvec cur (+ idx 1)))]
          (if (and (not (empty? without)) (fails? without))
            (recur without idx)
            (recur cur (+ idx 1))))))))
