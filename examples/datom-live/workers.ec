(ns example.workers (:require [datom :as d] [datom.query.live :as live] [datom.change.dbsp.totals :as totals]))
(def c (d/connect [{:db/ident :team :db/valueType :db.type/string}
                   {:db/ident :points :db/valueType :db.type/long}]))
(def query '[:find ?id ?team ?n :where [?id :team ?team] [?id :points ?n]])
(defn calculate [state view]
  (let [plan (totals/split state view 3)
        cpu (totals/execute plan :cpu)
        jobs (:jobs plan)
        ;; The middle reply is lost. Retry just that partition and deliver
        ;; another twice. Arrival order cannot change the answer.
        retry (mapv #(totals/work (nth jobs %)) [2 0 0 1])]
    (assert (try (totals/finish plan (take 3 retry)) false (catch e true)))
    (assert (= (totals/values cpu) (totals/values (totals/finish plan retry))))
    (when (:available (compute.gpu/info))
      (let [gpu (totals/execute plan :gpu)]
        (assert (= (totals/values cpu) (totals/values gpu)))
        (println "Vulkan agrees" (totals/values gpu))))
    (println "Three workers" (totals/values cpu))
    cpu))
(try
  (d/transact! c [{:db/id 10 :team "red" :points 8}
                  {:db/id 11 :team "blue" :points 5}])
  (let [before (live/materialize (d/db c) query)
        a (calculate (totals/start ["red" "blue"]) before)
        after (live/advance before (d/transact! c [{:db/id 10 :team "blue" :points 9}]))
        b (calculate a after)]
    (assert (= {"red" 0 "blue" 14} (totals/values b)))
    (assert (= #{["blue" 14]} (d/q '[:find ?t (sum ?v) :with ?e
                                    :where [?e :team ?t] [?e :points ?v]] (d/db c)))))
  (finally (d/close! c)))

;; Resolve a stable owner-to-team dimension on the device across batches.
(defn joined [target]
  (totals/with-lookup {0 "red" 1 "blue" 2 "red"} target
    (fn [step]
      (let [first-totals (step nil [[10 0 3] [11 1 7] [12 2 4]])]
        [first-totals (step first-totals [[11 1 -7] [11 2 5]])]))))
(let [expected [{"red" 7 "blue" 7} {"red" 12 "blue" 0}]]
  (assert (= expected (joined :cpu)))
  (when (:available (compute.gpu/info))
    (assert (= expected (joined :gpu)))
    (println "Vulkan indexed join" expected)))

;; Amortize a stable 1,024-key dimension over many small batches.
(when (= "1" (ec.sys/env "DATOM_LOOKUP_TIMINGS"))
  (let [dimension (into {} (map #(vector % (mod % 8))) (range 1024))
        rows (mapv #(vector % % 1) (range 16))
        now #(ec.core.time/monotonic-time :microsecond)]
    (totals/with-lookup dimension :cpu
      (fn [step]
        (step nil rows)
        (let [start (now)
              v (reduce (fn [old _] (step old rows)) nil (range 64))
              us (- (now) start)]
          (assert (= v (zipmap (range 8) (repeat 8 128))))
          (println "64 batches of 16 edits in microseconds" us))))))
