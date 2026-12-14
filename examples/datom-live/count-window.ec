(ns example.count-window
  "Keep a bounded private count history while replacing workers."
  (:require [datom :as d] [datom.store.durable :as disk]
            [datom.replica.apply :as log] [datom.replica.ballot :as ballot]
            [datom.change.dbsp.counts :as counts] [datom.change.dbsp.movable :as m]
            [datom.change.dbsp.generation :as route]))

;; All stores are private to this disposable example. A real host must
;; retain old stores until its readers drain and its recovery policy allows removal.
(def root (str (ec.sys/tmp-dir) "/rotate-" (ec.sys/pid) "-" (ec.sys/unique-id)))
(defn path [name] (str root "/" name))
(defn open [name schema] (d/connect-with (disk/open (path name) {:layout :paged-ranges}) schema))
(def plan (counts/plan "visits" [1]))
(def voters (ballot/group "appointments" ["east" "west" "central"]))
(defn advance! [live]
  (let [join (:join ((:view live)))]
    ((:commit! live) (m/batch join [[1 101 1]] (if (zero? (:position join)) [[1 9 2]] [])) :cpu)))

(defn rotate! [directory other decision old name]
  (let [prior (:active decision)
        active (counts/resume! old (:token prior) [1] 1 (:floor decision))
        fresh (open name counts/schema)
        stores {(:name prior) old name fresh}
        importer (log/handoff! fresh "visits" 0 nil name)
        {:keys [expected payload]} (counts/checkpoint! old [1] ((:pin active)))
        base (counts/seed! fresh importer [1] expected payload 8)
        copy (counts/resume! fresh importer [1] 3 base)]
    ;; The old publisher keeps writing while the copy is prepared.
    (advance! active)
    (let [tip (advance! active)
          page (counts/export-page! old [1] tip (:position base) 8)]
      (assert (= tip ((:commit-page! copy) page :auto)))
      (let [intent (route/prepare! directory plan decision stores name importer)
            ;; A read pinned to the pending decision still sees the old tip.
            _ (assert (= tip (route/read! directory plan stores intent
                               #(counts/current-pin! % (:token prior) plan))))
            ;; A different majority can complete the recorded switch.
            chosen (route/recover! other plan stores intent)
            token (get-in chosen [:active :token])
            live (counts/resume! fresh token [1] 3 tip)]
        (assert (= name (get-in chosen [:active :name])))
        (assert (= :writer-fenced (try (advance! active) (catch e (:kind (ex-data e))))))
        (assert (= [(* 2 (:position tip))] (get-in ((:view live)) [:totals :totals])))
        (assert (= 3 (count (d/q '[:find ?op :where [?e :replica/operation ?op]] (d/db fresh)))))
        (println "Checkpoint" (:position base) "caught up through" (:position tip)
                 "on" name "matches" (first (get-in ((:view live)) [:totals :totals])))
        ;; No other readers exist here. Only remove this demo's retired copy.
        (d/close! old)
        (doseq [ext ["" ".blobs"]] (ec.io.files/rm-rf (str (path (:name prior)) ext)))
        [fresh chosen live]))))

(let [members (mapv (fn [name]
                      (let [db (open name ballot/schema)]
                        (ballot/enroll! db voters name)
                        [db (ballot/local db name)]))
                    ["east" "west" "central"])
      [east west central] (mapv second members)
      a (ballot/directory voters [east central])
      b (ballot/directory voters [west central])
      initial (open "first" counts/schema)
      token (log/handoff! initial "visits" 0 nil "first")]
  (try
    (counts/seed! initial token [1] nil nil 8)
    (loop [old initial decision (route/start! a plan "first" initial token)
           live (counts/resume! initial token [1] 1 nil)
           dir a other b names ["second" "third" "fourth"]]
      (if (empty? names)
        (do (assert (= 20 (:position ((:pin live)))))
            (println "Twenty batches. The active store holds one base receipt and two later batches.")
            (d/close! old))
        (do
          (dotimes [_ (if (= 3 (count names)) 6 4)] (advance! live))
          (let [[next chosen worker] (rotate! dir other decision old (first names))]
            (recur next chosen worker other dir (rest names))))))
    (finally (doseq [[db _] members] (d/close! db)) (ec.io.files/rm-rf root))))
