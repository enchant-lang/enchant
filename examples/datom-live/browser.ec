(ns example.browser (:require [live.app :as app] [bl.json :as json]
                              [integrations.sync.disclosure :as public]
                              [datom :as d] [datom.query.live :as live]))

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
        aliases {"one" 101 "two" 102}
        available (public/browser-frame {:position 1 :until (+ (ec.core.time/system-time :millisecond) 60000)
                                         :rows #{"one" "two"}} aliases)
        hidden (public/browser-frame {:position 3 :until 0 :rows #{}} aliases)
        [out code] (ec.sys/cmd "node" ["examples/datom-live/browser.cjs" (:url srv)
                                       (json/encode [(vec (:rows v)) (vec (:added w)) available hidden])])]
    (println out)
    (assert (= 0 code)))
  (finally (app/stop! srv) (d/close! c)))
