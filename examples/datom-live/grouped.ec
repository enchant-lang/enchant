(ns example.grouped
  (:require [datom :as d] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.change.dbsp.grouped :as g]
            [datom.change.dbsp.totals :as totals]))

;; Local mock records. A task points at a person. Their calendar tells
;; us whether that person's tasks can be scheduled right now.
(def policy (a/plan "desk" {:task/owner :register :calendar/status :register}))
(def query (g/plan policy "workload" :task/owner :calendar/status))
(def root (str (ec.sys/tmp-dir) "/workload-" (ec.sys/pid) "-" (ec.sys/unique-id)))
(defn open [name schema] (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) schema))
(def source (open "-facts" a/schema))
(defn change! [nonce edits] (a/accept! source policy (a/prepare (d/db source) policy nonce edits)))
(defn update! [view] (g/advance! source view query 16 32768 nil))
(defn counts [view n] (:counts (g/read! view query ["free" "busy"] n)))

;; The query worker sends only the changed counts. Give the device
;; dense numeric slots, leaving names, source edits and credentials here.
(defn follow [state output target]
  (let [{:keys [changes cursor]} output
        basis (:position cursor)
        _ (assert (= basis (inc (or (:basis state) 0))))
        plan (totals/split state
               {:basis basis :previous (:basis state) :query (:query cursor)
                :view ["desk" "workload"] :removed []
                :added (mapv (fn [i label] [i label (get changes label)])
                             (range (count changes)) (keys changes))}
               1)]
    (totals/execute plan target)))

(try
  (let [view (open "-counts" g/schema)]
    (try
      (change! "initial" [["task1" :task/owner :put "Ada"] ["task2" :task/owner :put "Ada"]
                          ["Ada" :calendar/status :put "free"]])
      (update! view)
      (println "Before restart" (counts view 1))
      (assert (= {"free" 2 "busy" 0} (counts view 1)))
      (finally (d/close! view))))
  ;; The query worker is offline. Neither task is edited.
  (change! "meeting" [["Ada" :calendar/status :put "busy"]])
  (let [view (open "-counts" g/schema)]
    (try
      (let [tick (update! view)
            first-output (g/next-change! view query nil)
            move (g/next-change! view query (:cursor first-output))
            start (follow (totals/start ["free" "busy"]) first-output :cpu)
            target (if (= "1" (ec.sys/env "DATOM_GROUPED_GPU")) :gpu :auto)
            result (follow start move target)]
        (println "One calendar changed" (:visited tick) "join key, signed counts" (:changes move))
        (assert (= 1 (:visited tick)))
        (assert (= {"free" -2 "busy" 2} (:changes move)))
        (assert (= 0 (:visited (update! view))))
        (assert (nil? (g/next-change! view query (:cursor move))))
        (assert (= (counts view 2) (totals/values result)))
        (println "Recovered" (totals/values result) "using" (:target result))
        (assert (= {"free" 0 "busy" 2} (counts view 2))))
      (finally (d/close! view))))
  (finally
    (d/close! source)
    (doseq [suffix ["-facts" "-counts"] ext ["" ".blobs"]] (ec.io.files/rm-rf (str root suffix ext)))))
