(ns datom.repair-prefix-test
  (:require [datom :as d] [datom.store-durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.repair :as r]
            [ec.dev.check.verify.model :as model]))

;; Three independent contributions. Another peer may deliver any one
;; first. Interrupt the page at every nonempty prefix, including after
;; its last edit but before the caller receives a success response.
(def p (a/plan "desk" {:hours :counter}))
(def key (r/endpoint p "west" 1))
(def root (str (ec.sys/tmp-dir) "/prefix-" (ec.sys/pid) "-" (ec.sys/unique-id)))
(defn open [suffix] (d/connect-with (disk/open (str root suffix) {:layout :paged-ranges}) r/schema))
(defn clear! [suffix]
  (doseq [ext ["" ".blobs"]] (ec.io.fs/rm-rf (str root suffix ext))))
(defn through [c] (get (d/entity (d/db c) [:sync/source key]) :sync/through 0))
(defn sum-at [c] (:value (a/inspect (d/db c) p "task" :hours)))
(defn pull [c resolver]
  (try (r/round! c p resolver "west" 1 3 8192)
       (catch e (:kind (ex-data e)))))

;; Signed rows must withdraw the previous total before adding its
;; replacement, even when local and source orders differ.
(defn agrees? [c expected]
  (let [batches (:batches (a/changes! c p nil 4 8192))]
    (loop [total nil rows batches remaining expected]
      (if (empty? rows)
        (and (empty? remaining) (= total (sum-at c)))
        (let [next (+ (or total 0) (first remaining))
              before (if total [[-1 ["task" :hours] total]] [])]
          (and (= (conj before [1 ["task" :hours] next]) (:delta (first rows)))
               (recur next (rest rows) (rest remaining))))))))

(defn check-cut [edits serve fork [cut early]]
  (let [suffix (str "-case-" cut "-" early)
        amounts [1 2 4]
        prior (if (nil? early) [] [(nth amounts early)])
        order (fn [n] (vec (distinct (into prior (take n amounts)))))
        c (open suffix)]
    (try
      (let [interrupted
            (try
              (when (some? early) (a/accept! c p (nth edits early)))
              (pull c (fn [_ _] (when (< (through c) cut) serve)))
              (finally (d/close! c)))
            reopened (open suffix)]
        (try
          (and (= :revoked interrupted)
               (= cut (through reopened))
               (agrees? reopened (order cut))
               (= :diverged (pull reopened (fn [_ _] fork)))
               (agrees? reopened (order cut))
               (= 0 (:pending (pull reopened (fn [_ _] serve))))
               (= 3 (through reopened))
               (agrees? reopened (order 3))
               (= 7 (sum-at reopened)))
          (finally (d/close! reopened))))
      (finally (clear! suffix)))))

(let [source (open "-west") fork (open "-other")]
  (try
    (let [edits (mapv (fn [n] (a/prepare (d/db source) p (str n) [["task" :hours :add n]])) [1 2 4])
          serve (r/serve source p "west" 1)
          other (r/serve fork p "west" 1)
          cases (vec (for [cut [1 2 3] early [nil 0 1 2]] [cut early]))]
      (doseq [e edits] (a/accept! source p e))
      ;; Same events and same final value, but a different delivery order.
      (doseq [e (reverse edits)] (a/accept! fork p e))
      (let [result (model/forall (model/gen-elements cases) #(check-cut edits serve other %) {})]
        (when-not (and (= :proven-bounded (:modality result)) (= 12 (:tried result)))
          (throw (ex-info "Recovery prefix invariant failed" result)))))
    (finally
      (d/close! source) (d/close! fork)
      (clear! "-west") (clear! "-other"))))
