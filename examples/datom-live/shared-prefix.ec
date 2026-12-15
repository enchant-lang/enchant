(ns example.shared-prefix
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.repair :as r]))

;; A replacement has a verified local copy. A directory rotation gives
;; its source a new epoch, so the old source cursor cannot be reused.
(def p (a/causal-plan "team" {:hours :counter}))
(def root (store/fresh-path ".shared"))
(defn open [name] (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) r/schema))
(def source (open "source"))
(def target (open "target"))
(defn now [] (ec.core.time/monotonic-time :millisecond))
(defn connect [epoch]
  (let [handler (r/serve source p "west" epoch)]
    (fn [name n] (when (= [name n] ["west" epoch]) handler))))
(defn pull [epoch] (r/round! target p (connect epoch) "west" epoch 64 131072))
(defn measure [label f]
  (let [before (d/basis-t (d/db target)) start (now)
        result (f) elapsed (- (now) start)
        commits (- (d/basis-t (d/db target)) before)]
    (println label {:transactions commits :response-bytes (:bytes result)
                    :elapsed-ms elapsed :pending (:pending result)})
    [commits result]))
(defn append! [i after]
  (let [edit (a/prepare (d/db source) p (str i) [["task" :hours :add 1]] after)]
    (:id (a/accept! source p edit))))

(try
  (let [n 16
        tip (reduce (fn [parent i] (append! i parent)) nil (range n))
        [cold initial] (measure "Initial copy" #(pull 1))
        cut (a/head (d/db target) p)
        [replayed duplicate] (measure "Replay known edits" #(pull 2))
        _ (append! n tip)
        [aligned proof] (measure "Check one boundary" #(r/align! target p (connect 3) "west" 3 n 131072))]
    (assert (= n cold (:through initial)))
    (assert (= 1 replayed aligned (:pending proof)))
    (assert (= n (:skipped proof) (count (:changes duplicate))))
    (assert (every? empty? (:changes duplicate)))
    (assert (< (:bytes proof) (:bytes duplicate)))
    (assert (= cut (a/head (d/db target) p)))
    (let [[writes tail] (measure "Apply the new edit" #(pull 3))
          page (a/changes! target p cut 4 8192)]
      (assert (= 1 writes (count (:batches page))))
      (assert (zero? (:pending tail)))
      (assert (= 17 (:value (a/inspect (d/db target) p "task" :hours))))
      (println "Only the new contribution reached the view" (:delta (first (:batches page))))))
  (finally
    (d/close! source) (d/close! target)
    (doseq [name ["source" "target"] ext ["" ".blobs"]]
      (ec.io.files/rm-rf (str root name ext)))))
