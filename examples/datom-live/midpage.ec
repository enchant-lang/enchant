(ns example.midpage
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.repair :as r]
            [datom.replica.apply :as log] [datom.change.dbsp.grouped :as g]
            [datom.change.dbsp.subscription :as sub]))

;; Private synthetic task and calendar facts. The output log survives
;; both workers. Each worker owns its own source and grouped index.
(def root (store/fresh-path ".midpage"))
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

(defn assignment [person status]
  (a/prepare (d/db east) policy person
    [[(str "task-" person) :task/owner :put person]
     [person :calendar/status :put status]]))

(try
  (let [token (log/handoff! output "dashboard" 0 nil "east")
        edits [(assignment "Ada" "free") (assignment "Bo" "busy") (assignment "Cy" "free")]
        ready (fn [] (sub/ready! output token feed west b-view [] ["east" 1]))]
    (doseq [e edits] (a/accept! east policy e))
    ;; The published query stopped after two edits.
    (g/advance! east a-view query 2 16384 nil)
    (assert (= 1 (sub/advance! output token feed east a-view [] nil)))
    (let [first-page (sub/next-change! output feed nil)]
      (assert (= {"free" 1 "busy" 1} (:changes first-page)))
      (println "East published after two assignments" (:changes first-page))
      (doseq [e (reverse edits)] (a/accept! west policy e))
      (g/advance! west b-view query 3 16384 nil)
      (assert (= :unverified-cut (try (ready) (catch e (:kind (ex-data e))))))
      (println "West knows three assignments in a different order. Handoff waits for proof.")
      (let [serve (r/serve east policy "east" 1)
            basis (d/basis-t (d/db west))
            reply (r/round! west policy (fn [_ _] serve) "east" 1 3 16384)]
        (assert (= [[] [] []] (:changes reply)))
        (assert (= (inc basis) (d/basis-t (d/db west))))
        (println "One repair commit verified all three positions without changing any counts."))
      (let [next-token (log/handoff! output "dashboard" (ready) token "west")
            publish (fn [] (sub/advance! output next-token feed west b-view [] ["east" 1]))]
        (assert (= 2 (publish) (publish)))
        (let [page (sub/next-change! output feed (:cursor first-page))]
          (assert (= {"free" 1} (:changes page)))
          (assert (nil? (sub/next-change! output feed (:cursor page))))
          (println "West published only the missing change" (:changes page))))))
  (finally
    (doseq [c [east west a-view b-view output]] (d/close! c))
    (doseq [name ["east" "west" "a-view" "b-view" "output"] ext ["" ".blobs"]]
      (ec.io.files/rm-rf (str root name ext)))))
