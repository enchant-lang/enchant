(ns ^:native ec.dev.check.benchmark)

(defn bench-iters [label f iters]
  (let [t0 (ec.lang.time/monotonic :nanosecond)]
    (loop [i 0]
      (when (< i iters)
        (f)
        (recur (+ i 1))))
    (let [dt-ns (- (ec.lang.time/monotonic :nanosecond) t0)
          us-per (if (> iters 0) (/ (/ dt-ns 1000.0) iters) 0.0)]
      {:label label :iters iters :us-per-iter us-per})))
