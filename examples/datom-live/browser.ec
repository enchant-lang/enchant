(ns example.browser (:require [live.app :as app] [bl.json :as json]
                              [datom :as d] [datom.live :as live]))

;; The server sends a selected pair of fields. No private notes cross the boundary.
(def c (d/connect [{:db/ident :task :db/valueType :db.type/string}
                   {:db/ident :notes :db/valueType :db.type/string}]))
(def srv (app/serve {:home "/" :principal (fn [_] "demo") :worlds (fn [_ _] {})
                     :routes [["/" (fn [_] [:main "Offline tasks"])]]}
                    {:port 0 :ip (tuple 127 0 0 1)}))
(try
  (d/transact! c [{:db/id 10 :task "open" :notes "private"}])
  (let [v (live/materialize (d/db c) '[:find ?id ?state :where [?id :task ?state]])
        w (live/advance v (d/transact! c [{:db/id 10 :task "closed"}]))
        [out code] (ec.sys/cmd "node" ["examples/datom-live/browser.cjs" (:url srv)
                                       (json/encode [(vec (:rows v)) (vec (:added w))])])]
    (println out)
    (assert (= 0 code)))
  (finally (app/stop! srv) (d/close! c)))
