(ns ec.workbench)

;; ============================================================================
;; ec.workbench — Practical Self-Hosted Helpers for Living Enchant Development
;;
;; Require in any app, library, or literate .ec.org / .bl.org notebook:
;;   (require [ec.workbench :as wb])
;;
;; Provides fast, deterministic example checks, micro-benchmarks, and invariant
;; assertions that run in <2 ms via `./bin/ec probe <file>` or `./bin/ec gate <file> --run`.
;; ============================================================================

(def *examples* (atom []))

(defn clear-examples! []
  (reset! *examples* []))

(defn register-example! [name f expected]
  (swap! *examples* (fn [xs] (conj xs {:name name :fn f :expected expected})))
  name)

(defmacro defexample [name expr expected]
  `(ec.workbench/register-example! ~(str name) (fn [] ~expr) ~expected))

(defn run-examples! []
  (let [exs @*examples*
        results (mapv (fn [ex]
                        (let [actual ((:fn ex))
                              ok (= actual (:expected ex))]
                          {:name (:name ex)
                           :ok ok
                           :actual actual
                           :expected (:expected ex)}))
                      exs)
        failed (vec (filter (fn [r] (not (:ok r))) results))]
    (when (> (count failed) 0)
      (throw (str "ec.workbench/run-examples! failed: " failed)))
    {:ok true
     :passed (count results)
     :failed 0
     :results results}))

(defn assert-eq! [label actual expected]
  (when (not= actual expected)
    (throw (str "assert-eq! failed [" label "]: expected=" expected " actual=" actual)))
  true)

(defn bench-iters [label f iters]
  (let [t0 (ec.time/monotonic :nanosecond)]
    (loop [i 0]
      (when (< i iters)
        (f)
        (recur (+ i 1))))
    (let [dt-ns (- (ec.time/monotonic :nanosecond) t0)
          us-per (/ (/ dt-ns 1000.0) iters)]
      {:label label :iters iters :us-per-iter us-per})))
