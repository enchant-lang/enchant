(ns datom.subscription-handoff-test
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.apply :as log]
            [datom.change.dbsp.grouped :as g] [datom.change.dbsp.subscription :as sub]
            [dev.verify.model :as model]))

(def p (a/causal-plan "team" {:owner :register :status :register}))
(def q (g/plan p "counts" :owner :status))
(def feed (sub/plan q "feed" ["busy" "free"]))
(defn open [path schema] (d/connect-with (disk/open path {:layout :paged-ranges}) schema))
(defn clean! [path]
  (doseq [suffix ["" ".blobs"]] (ec.io.files/rm-rf (str path suffix))))
(defn attempt [f] (try (f) (catch e (:kind (ex-data e)))))

;; Exhaust all orderings of copy, sample acknowledgement, prepare and
;; rotate where preparation precedes rotation. Delay delivery of the
;; reply until the replacement has already published its own sample.
(def cases
  (vec (for [c (range 4) a (range 4) p (range 4) h (range 4)
             :when (and (< p h) (= 4 (count (distinct [c a p h]))))]
         [c a p h])))

(defn check! [out src view [copy ack prepare handoff]]
  (let [path (store/fresh-path ".race") mirror (open path sub/schema)
        token (log/handoff! mirror "feed" 0 nil "import")
        ready! (fn [] (sub/ready! mirror token feed src view [] nil))
        rotate! (fn [n] (log/handoff! mirror "feed" n token "new"))
        stale (< prepare copy handoff)
        copied (< copy handoff)
        refused (and (not stale) (< handoff ack))
        actions (atom {})]
    (try
      (let [cursor (sub/accept-page! mirror token feed (sub/page! out feed 0 1))]
        (doseq [i (range 4)]
          (let [value (attempt
                        (fn []
                          (cond
                            (= i copy) (sub/accept-page! mirror token feed (sub/page! out feed 1 1))
                            (= i ack) (sub/mirror-cursor! mirror token feed)
                            (= i prepare) (ready!)
                            :else (rotate! (get @actions prepare)))))]
            (swap! actions assoc i value)))
        (assert (= (if (< copy prepare) 2 1) (get @actions prepare)))
        (if copied
          (assert (= 2 (:position (get @actions copy))))
          (assert (= :writer-fenced (get @actions copy))))
        (let [first-try (get @actions handoff)
              reply (get @actions ack)
              promoted (if stale (do (assert (= :position-changed first-try)) (rotate! (ready!))) first-try)]
          (assert (= (if copied 3 2) (sub/advance! mirror promoted feed src view [] nil)))
          (assert (= :writer-fenced (attempt #(sub/mirror-cursor! mirror token feed))))
          (if refused
            (assert (= :writer-fenced reply))
            (let [released (sub/confirmed-change! out feed cursor reply)]
              (assert (= (if (< copy ack) 2 1) (:position reply)))
              (assert (= (< copy ack) (some? released)))
              (when released
                (assert (= released (sub/next-change! mirror feed cursor))))))
          true))
      (finally (d/close! mirror) (clean! path)))))

(let [path (store/fresh-path ".history") src (open (str path "s") a/schema)
      view (open (str path "v") g/schema) out (open (str path "o") sub/schema)
      token (log/handoff! out "feed" 0 nil "old")
      edit! (fn [id ops]
              (a/accept! src p (a/prepare (d/db src) p id ops))
              (g/advance! src view q 8 16384 nil))]
  (try
    (edit! "one" [["task" :owner :put "Ada"] ["Ada" :status :put "free"]])
    (sub/advance! out token feed src view [] nil)
    (edit! "two" [["Ada" :status :put "busy"]])
    (sub/advance! out token feed src view [] nil)
    (edit! "three" [["call" :owner :put "Ada"]])
    (let [proof (model/forall (model/gen-elements cases) #(check! out src view %) {})]
      (assert (= :proven-bounded (:modality proof)))
      (assert (= 12 (:tried proof)))
      (select-keys proof [:modality :tried]))
    (finally
      (doseq [c [src view out]] (d/close! c))
      (doseq [suffix ["s" "v" "o"]] (clean! (str path suffix))))))
