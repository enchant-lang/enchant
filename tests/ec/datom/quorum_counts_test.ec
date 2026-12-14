(ns datom.quorum-counts-test
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.change.dbsp.publication :as pub] [datom.change.dbsp.counts :as c]
            [datom.replica.apply :as log] [datom.replica.ballot :as b]))

(def root (store/fresh-path ".quorum-counts"))
(defn open [n schema] (d/connect-with (disk/open (str root "/" n) {:layout :paged-ranges}) schema))
(defn refusal [f] (try (f) (catch e (:kind (ex-data e)))))
(defn next-batch [view i]
  (let [{:keys [stream position receipt]} (:pin view)]
    [stream (inc position) receipt [[1 i 1]] (if (zero? position) [[1 3 2]] [])]))

(let [names ["a" "b" "c"] group (b/group "totals" names)
      voters (mapv #(open % b/schema) names)
      [a b-peer w] (mapv b/local voters names)
      east (b/directory group [a w]) west (b/directory group [b-peer w])
      plan (c/plan "visits" [1])
      left (open "left" c/schema) right (open "right" c/schema) lag (open "lag" c/schema)
      l (log/handoff! left "visits" 0 nil "first")
      r (log/handoff! right "visits" 0 nil "second")
      z (log/handoff! lag "visits" 0 nil "late")
      worker #(pub/count-worker %1 plan %2 %3 2 :cpu)]
  (try
    (doseq [i (range 3)] (b/enroll! (nth voters i) group (nth names i)))
    (let [one (worker east left l) two (worker west right r)
          start ((:follow! one)) first-batch (next-batch start 1)
          publish (:publish! one) follow (:follow! two)]
      (assert (= :no-quorum (refusal #((:publish! (worker (b/directory group [a]) left l)) first-batch))))
      (assert (= :support (refusal #(publish (assoc first-batch 3 [[1 4 -1]])))))
      (assert (= :output-too-large (refusal #(publish (assoc first-batch 3 (vec (repeat 2048 [1 4 1])))))))
      (assert (= start (follow)))
      ;; Lose the reply from a voter that persisted the batch. The cache stays empty.
      (let [silent (assoc w :call (fn [msg] (let [answer ((:call w) msg)]
                                              (when-not (= :accept (:op msg)) answer))))
            lost (worker (b/directory group [a silent]) left l)]
        (assert (= :no-quorum (refusal #((:publish! lost) first-batch))))
        (assert (= 0 (log/position (d/db left) "visits"))))
      (assert (= :not-caught-up (refusal #((:publish! two) (next-batch start 9)))))
      (let [chosen (follow)]
        (assert (= [2] (:totals chosen)))
        (assert (= chosen ((:publish! two) first-batch)))
        (assert (= chosen ((:follow! one))))
        (let [end (reduce (fn [before i] ((:publish! two) (next-batch before i))) chosen (range 2 11))
              catch-up (:follow! (worker east lag z))]
          (assert (= [20] (:totals end)))
          (assert (= :not-caught-up (refusal #(publish (next-batch chosen 99)))))
          (assert (= 2 (:pending (catch-up))))
          (assert (= end (catch-up)))
          (assert (= 1 (:pending ((:follow! one)))))
          (assert (= end ((:follow! one))))
          (assert (= [22] (:totals (publish (next-batch end 11)))))
          (assert (= [22] (:totals (follow)))))))
    (finally
      (doseq [db (into voters [left right lag])] (d/close! db))
      (ec.io.files/rm-rf root))))
