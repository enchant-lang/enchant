(ns example.subscription
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.repair :as r]
            [datom.replica.apply :as log] [datom.change.dbsp.grouped :as g]
            [datom.change.dbsp.subscription :as sub]))

;; Private synthetic task and calendar facts. The output log survives
;; both workers. Each worker owns its own source and grouped index.
(def root (store/fresh-path ".counts"))
(defn open [name schema]
  (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) schema))
(def policy (a/causal-plan "schedule" {:task/owner :register :calendar/status :register}))
(def query (g/plan policy "by-status" :task/owner :calendar/status))
(def feed (sub/plan query "dashboard" ["free" "busy"]))
(def east (open "east" r/schema))
(def west (open "west" r/schema))
(def a-view (open "a-view" g/schema))
(def b-view (open "b-view" g/schema))
(def output (open "output" sub/schema))

(defn observe! [c id ops]
  (:id (a/accept! c policy (a/prepare (d/db c) policy id ops))))
(defn index! [c v] (g/advance! c v query 8 16384 nil))
(defn show! [previous]
  (let [page (sub/next-change! output feed (:cursor previous))
        totals (merge-with + (:totals previous) (:changes page))]
    (assert page)
    (println "Output" (get-in page [:cursor :position]) "change" (:changes page) "counts" totals)
    {:cursor (:cursor page) :totals totals}))

(try
  (let [first-owner (log/handoff! output "dashboard" 0 nil "east")
        meeting (observe! east "morning" [["visit" :task/owner :put "Ada"]
                                          ["call" :task/owner :put "Ada"]
                                          ["Ada" :calendar/status :put "free"]])
        _ (observe! west "afternoon" [["review" :task/owner :put "Sam"]
                                       ["Sam" :calendar/status :put "busy"]])]
    (index! east a-view)
    (index! west b-view)
    (assert (= 1 (sub/advance! output first-owner feed east a-view [meeting] nil)))
    (let [first-result (show! {:totals {"busy" 0 "free" 0}})
          ready (fn [] (sub/ready! output first-owner feed west b-view [] ["east" 1]))
          handler (r/serve east policy "east" 1)]
      (assert (= :unverified-cut (try (ready) (catch e (:kind (ex-data e))))))
      (println "Both workers processed one page. West still lacks the morning tasks.")
      (r/round! west policy (fn [_ _] handler) "east" 1 8 16384)
      (index! west b-view)
      ;; Only transfer after verifying the shadow worker against the
      ;; current delivery. Retry after losing the first reply.
      (let [next-owner (log/handoff! output "dashboard" (ready) first-owner "west")
            follow (fn [] (sub/advance! output next-owner feed west b-view [] ["east" 1]))
            _ (assert (= 2 (follow) (follow)))
            second-result (show! first-result)]
        (assert (nil? (sub/next-change! output feed (:cursor second-result))))
        (observe! west "calendar-update" [["Ada" :calendar/status :put "busy"]])
        (index! west b-view)
        (assert (= 3 (follow)))
        (let [answer (show! second-result)]
          (assert (= {"free" 0 "busy" 3} (:totals answer)))))))
  (finally
    (doseq [c [east west a-view b-view output]] (d/close! c))
    (doseq [name ["east" "west" "a-view" "b-view" "output"] ext ["" ".blobs"]]
      (ec.io.files/rm-rf (str root name ext)))))
