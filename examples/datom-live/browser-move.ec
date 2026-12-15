(ns example.browser-move
  (:require [datom.change.dbsp.movable :as m] [datom.change.dbsp.totals :as t]
            [live.app :as app] [bl.json :as json]))

;; All values are invented and safe for the browser, including unmatched slots.
(defn in-browser [request]
  (let [srv (app/serve {:home "/" :principal (fn [_] "demo") :worlds (fn [_ _] {})
                        :routes [["/" (fn [_] [:main "Appointment slots"])]]}
                       {:port 0 :ip (tuple 127 0 0 1)})]
    (try
      (let [[out code] (ec.sys/cmd "node" ["examples/datom-live/browser-move.cjs"
                                          (:url srv) (json/encode request)])]
        (assert (zero? code))
        (json/decode out))
      (finally (app/stop! srv)))))

(def target (if (= "1" (ec.sys/env "DATOM_MOVE_GPU")) :gpu :cpu))
(defn run-native [view left right]
  (let [result (m/advance-counts view (m/batch (:join view) left right) target)]
    (assert (= target (get-in result [:totals :target])))
    (println target (t/values (:totals result)))
    result))

(let [initial {:join (m/start "private-office" 1) :totals (t/start [1 2])}
      active (run-native initial [[1 101 2] [2 102 1]] [[1 8 1]])
      slot (atom active)
      tail (m/batch (:join active) [[1 101 -1]] [[1 8 -1] [1 10 2] [2 9 1]])
      reply (in-browser (m/browser-request active tail))]
  (m/install-browser! slot active tail reply 3)
  (println "Browser checkpoint verified" (t/values (:totals @slot)))
  (assert (= {1 2 2 1} (t/values (:totals @slot))))
  (assert (= :stale-publisher
             (try (m/install-browser! slot active tail reply 3) nil (catch e (:kind (ex-data e))))))
  (let [saved (m/freeze @slot)
        resumed (m/thaw (:frame saved) (:pin saved) 2)
        result (run-native resumed [[2 102 -1]] [[1 10 -1]])]
    (assert (= {1 1 2 0} (t/values (:totals result))))))
