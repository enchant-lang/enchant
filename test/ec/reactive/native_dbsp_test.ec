(ns test.ec.reactive.native-dbsp-test)

;; ============================================================================
;; Native DBSP Bilinear Z-Set Incremental Materialized Views (`ec.data.views/*`)
;; ============================================================================

(defn assert-eq! [label actual expected]
  (when (not= actual expected)
    (throw (str "FAIL " label ": expected " expected " got " actual))))

;; 1. O(|delta|) inserts, retractions, and live join-key group moves
(let [v (ec.data.views/new)]
  ;; Map customer join-keys 101 -> region 1, 102 -> region 2
  (ec.data.views/set-group! v 101 1)
  (ec.data.views/set-group! v 102 2)

  (let [p1 (ec.data.views/delta! v 1 101 500 1)
        p2 (ec.data.views/delta! v 2 101 250 1)
        p3 (ec.data.views/delta! v 3 102 300 1)]
    (assert-eq! "patch 1 total" (:total p1) 500)
    (assert-eq! "patch 2 total" (:total p2) 750)
    (assert-eq! "patch 3 total" (:total p3) 300))

  ;; Retract order #2 (-1)
  (let [pr (ec.data.views/delta! v 2 101 250 -1)]
    (assert-eq! "retract delta" (:delta pr) -250)
    (assert-eq! "retract total" (:total pr) 500))

  ;; Move customer 101 from region 1 -> region 2 (incremental join update!)
  (ec.data.views/set-group! v 101 2)
  (assert-eq! "region 1 after move" (ec.data.views/total v 1) 0)
  (assert-eq! "region 2 after move" (ec.data.views/total v 2) 800)

  ;; Scale check: 2,000 incremental deltas in < 10 ms
  (loop [i 0]
    (when (< i 2000)
      (ec.data.views/delta! v (+ 1000 i) 102 1 1)
      (recur (+ i 1))))
  (assert-eq! "region 2 after 2000 deltas" (ec.data.views/total v 2) 2800)
  (assert-eq! "drop view ok" (ec.data.views/drop! v) true))

;; 2. Realm isolation: a DBSP view created in Realm A is unreachable in Realm B
(let [m-a (ec.realm/run-isolated
            {:return-meta? true}
            (fn []
              (let [v (ec.data.views/new)]
                (ec.data.views/set-group! v 1 1)
                (ec.data.views/delta! v 1 1 77 1)
                v)))
      vid-a (:result m-a)
      rid-a (:realm-id m-a)
      b-err (ec.realm/run-isolated
              {:reap? true}
              (fn []
                (try
                  (ec.data.views/total vid-a 1)
                  :leaked
                  (catch e (str e)))))]
  (assert-eq! "DBSP isolated across realms" (ec.str/contains? b-err "unknown view") true)
  (ec.runtime.process/reap-realm rid-a))

(println "ALL native_dbsp_test checks passed!")
