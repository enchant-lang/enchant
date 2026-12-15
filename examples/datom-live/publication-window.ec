(ns example.publication-window
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.apply :as log]
            [datom.change.dbsp.grouped :as g] [datom.change.dbsp.subscription :as sub]
            [datom.change.dbsp.publication :as pub] [datom.replica.ballot :as ballot]))

(def root (store/fresh-path ".counts"))
(defn open [name schema]
  (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) schema))
(def policy (a/causal-plan "desk" {:owner :register :status :register}))
(def query (g/plan policy "availability" :owner :status))
(def feed (sub/plan query "counts" ["busy" "free"]))


;; The dashboard needs current totals. Give it a two-output replay
;; window. A billing consumer requiring every change needs full history.
(def names ["a" "b" "c"])
(def group (ballot/window-group "desk" names 2))

(defn measure! [v n]
  (let [s (:store v) before (disk/stats s)
        checkpoint (disk/checkpoint! s)
        compact (disk/compact-ranges! s)]
    (println "Output" n "voter keys" (:keys before) "WAL bytes" (:wal-bytes before)
             "checkpoint bytes" (:bytes checkpoint) "compacted bytes" (:bytes compact))
    (:keys before)))

(let [voters (mapv #(open % ballot/schema) names)
      peers (mapv ballot/local voters names)
      primary (ballot/directory group [(first peers) (second peers)])
      replacement (ballot/directory group [(second peers) (last peers)])
      src (open "src" a/schema) view (open "view" g/schema)
      out (open "out" sub/schema) dashboard (open "dashboard" sub/schema)]
  (try
    (doseq [i (range 3)] (ballot/enroll! (nth voters i) group (nth names i)))
    (let [writer (log/handoff! out "counts" 0 nil "writer")
          reader (log/handoff! dashboard "counts" 0 nil "dashboard")
          step! (fn [i]
                  (let [status (if (even? i) "free" "busy")
                        ops (cond-> [["Ada" :status :put status]] (= i 1) (conj ["visit" :owner :put "Ada"]))]
                    (a/accept! src policy (a/prepare (d/db src) policy (str "edit" i) ops))
                    (g/advance! src view query 8 16384 nil)
                    (pub/publish! primary feed out writer src view [] nil)))
          base (:keys (disk/stats (:store (first voters))))]
      (doseq [i (range 1 13)]
        (step! i)
        (when (zero? (mod i 3))
          (assert (= (+ base 4) (measure! (first voters) i)))))
      (assert (= :resnapshot-required
                 (try (pub/follow! replacement feed dashboard reader 2)
                      (catch e (:kind (ex-data e))))))
      (let [state (pub/seed! replacement feed dashboard reader 2)]
        (assert (= {"free" 1 "busy" 0} (:counts state)))
        (println "Replace dashboard totals at output 12" (:counts state))
        (step! 13)
        (pub/follow! replacement feed dashboard reader 2)
        (let [rows (pub/changes! replacement feed dashboard reader (:cursor state) 2)
              target (if (= "1" (ec.sys/env "DATOM_GROUPED_GPU")) :gpu :cpu)
              answer (pub/materialize! replacement feed dashboard reader state 2 target)]
          (assert (= {"free" 0 "busy" 1} (:counts answer)))
          (assert (= target (:target answer)))
          (println "Verified dashboard totals on" target (:counts answer))
          (assert (= [{"free" -1 "busy" 1}] (mapv :changes rows)))
          (println "Apply only the next change" (:changes (first rows))))))
    (finally
      (doseq [c (into voters [src view out dashboard])] (d/close! c))
      (doseq [n (into names ["src" "view" "out" "dashboard"]) ext ["" ".blobs"]]
        (ec.io.files/rm-rf (str root n ext))))))
