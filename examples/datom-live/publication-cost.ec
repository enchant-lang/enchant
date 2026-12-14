(ns example.publication-cost
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.apply :as log]
            [datom.change.dbsp.grouped :as g] [datom.change.dbsp.subscription :as sub]
            [datom.change.dbsp.publication :as pub] [datom.replica.ballot :as ballot]))

(def root (store/fresh-path ".hosts"))
(defn open [name schema]
  (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) schema))
(def policy (a/causal-plan "desk" {:owner :register :status :register}))
(def query (g/plan policy "availability" :owner :status))
(def feed (sub/plan query "counts" ["busy" "free"]))


;; Identical input cuts. Rotate which publication path runs first.
;; Measure only the append and the replay, excluding input maintenance.
(defn now [] (ec.core.time/monotonic-time :microsecond))
(defn timed [f] (let [start (now) value (f)] [(- (now) start) value]))

(defn replay-cost! [group peers]
  ;; Two voters with the same chosen head. Model ten milliseconds
  ;; per RPC and one old voter that replies with only its first slot.
  (let [sample (fn [mixed?]
                 (let [calls (atom 0)
                       wrap (fn [peer]
                              (assoc peer :call
                                (fn [req]
                                  (swap! calls inc)
                                  (ec.system.process/sleep 10)
                                  (let [reply ((:call peer) req)]
                                    (if (and mixed? (= "a" (:name peer)))
                                      (dissoc reply :tail) reply)))))
                       dir (ballot/directory group (mapv wrap (take 2 peers)))
                       [us result] (timed #(ballot/history! dir "counts" 0 6))]
                   (println (if mixed? "Mixed" "Batched") @calls "calls in" us "microseconds.")
                   result))]
    (println "Six decisions with 10 ms simulated delay per voter call.")
    (let [expected (sample true)]
      (assert (= 6 (count (:entries expected))))
      (doseq [mixed? [false false true true false]]
        (assert (= expected (sample mixed?)))))))

(let [members ["a" "b" "c"]
      group (if (= "1" (ec.sys/env "DATOM_WINDOWED"))
              (ballot/window-group "cost" members 6)
              (ballot/group "cost" members))
      voters (mapv #(open % ballot/schema) members)
      peers (mapv ballot/local voters members)
      primary (ballot/directory group peers)
      replacement (ballot/directory group [(last peers) (second peers)])
      src (open "src" a/schema) view (open "view" g/schema)
      local (open "local" sub/schema) out (open "cache" sub/schema)
      copy (open "copy" sub/schema)]
  (try
    (doseq [i (range 3)] (ballot/enroll! (nth voters i) group (nth members i)))
    (let [one (log/handoff! local "counts" 0 nil "local")
          two (log/handoff! out "counts" 0 nil "primary")
          three (log/handoff! copy "counts" 0 nil "replacement")
          append! #(sub/advance! local one feed src view [] nil)
          publish! #(pub/publish! primary feed out two src view [] nil)]
      (println "Voter history" (get group :window "full"))
      (println "Microseconds per output. Columns are local append and majority publication.")
      (doseq [i (range 6)]
        (let [status (if (even? i) "free" "busy")
              ops (cond-> [["Ada" :status :put status]] (zero? i) (conj ["v" :owner :put "Ada"]))]
          (a/accept! src policy (a/prepare (d/db src) policy (str "event-" i) ops))
          (g/advance! src view query 8 16384 nil)
          (let [[[a n] [b cursor]] (if (even? i)
                                     [(timed append!) (timed publish!)]
                                     (let [v (timed publish!)] [(timed append!) v]))]
            (assert (= n (inc i) (:position cursor)))
            (println [a b]))))
      (when (= "1" (ec.sys/env "DATOM_DELAY")) (replay-cost! group peers))
      (let [basis (d/basis-t (d/db copy))
            [elapsed result] (timed #(pub/follow! replacement feed copy three 6))]
        (assert (= (inc basis) (d/basis-t (d/db copy))))
        (assert (= 0 (:pending result)))
        (assert (= 6 (get-in result [:cursor :position])))
        (assert (= (sub/page! local feed 0 6) (sub/page! out feed 0 6) (sub/page! copy feed 0 6)))
        (println "Six outputs rebuilt in one transaction through a different majority in" elapsed "microseconds.")))
    (finally
      (doseq [c (into voters [src view local out copy])] (d/close! c))
      (doseq [n (into members ["src" "view" "local" "cache" "copy"]) ext ["" ".blobs"]]
        (ec.io.files/rm-rf (str root n ext))))))
