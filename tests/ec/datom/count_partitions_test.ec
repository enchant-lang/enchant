(ns datom.count-partitions-test
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.apply :as log] [datom.replica.ballot :as b]
            [datom.change.dbsp.movable :as m] [datom.change.dbsp.totals :as t]
            [datom.change.dbsp.counts :as c] [datom.change.dbsp.publication :as pub]
            [dev.verify.model :as model]))

(defn refusal [f] (try (f) (catch e (:kind (ex-data e)))))
(def ranges (c/layout "desk" 3))
(defn part [k] (c/partition-plan ranges k))
(assert (= (part 0) (part 2)))
(assert (= [2147483646 2147483647] (:groups (part 2147483647))))
(assert (not= (:stream (part 0)) (:stream (part 3))))
(assert (not= (:stream (part 0)) (:stream (c/partition-plan (c/layout "desk" 5) 0))))
(assert (= :invalid-group (refusal #(part -1))))
(assert (= :bad-row (refusal #(c/split-inputs ranges [] [[2147483648 1 1]]))))

;; The same weighted additions and removals must agree at every width.
;; An unmatched left key acquires a partner only in the second batch.
(def changes [[[[1 7 2] [2 1 1] [5 9 3]] [[1 3 2] [5 1 1] [9 8 1]]]
              [[[1 7 -1] [9 4 1]] [[1 3 2] [2 6 3] [5 1 -1]]]])
(defn compute [layout prior [left right]]
  (reduce
    (fn [states [start edits]]
      (let [plan (c/partition-plan layout start)
            state (get states start {:join (m/start (:stream plan) 2) :totals (t/start (:groups plan))})
            batch (m/batch (:join state) (:left edits) (:right edits))]
        (assoc states start (m/advance-counts state batch :cpu))))
    prior (c/split-inputs layout left right)))
(defn matches? [width]
  (let [layout (c/layout "desk" width)
        run #(compute layout %1 %2)
        one (run {} (first changes)) two (run one (second changes))
        values (fn [states] (reduce merge {} (map #(t/values (:totals %)) (vals states))))]
    (and (= (select-keys (values one) [1 2 5 9]) {1 4 2 0 5 3 9 0})
         (= (select-keys (values two) [1 2 5 9]) {1 4 2 3 5 0 9 1}))))
(let [proof (model/forall (model/gen-elements (vec (range 1 11))) matches? {})]
  (assert (= :proven-bounded (:modality proof)))
  (assert (= 10 (:tried proof))))

(def root (store/fresh-path ".count-ranges"))
(defn open [n schema] (d/connect-with (disk/open (str root "/" n) {:layout :paged-ranges}) schema))
(let [names ["a" "b" "c"] group (b/count-group "test" names 2)
      stores (mapv #(open % b/schema) names)
      [a w peer] (mapv b/local stores names)
      left (b/directory group [a w]) right (b/directory group [w peer])
      worker-db (open "cache" c/schema)
      directory (fn [p] (if (= p (part 1)) left right))
      visits (atom [])]
  (try
    (doseq [i (range 3)] (b/enroll! (nth stores i) group (nth names i)))
    (let [attach (fn [p]
                   (let [token (log/handoff! worker-db (:stream p) 0 nil "test")]
                     (pub/count-worker (directory p) p worker-db token 1 :cpu)))
          workers {(part 1) (attach (part 1)) (part 5) (attach (part 5))}
          read! (fn [dir p]
                  (assert (= dir (directory p)))
                  (swap! visits conj p)
                  ((:follow! (workers p))))
          advance! (fn [p]
                     (let [worker (workers p)
                           {:keys [position receipt stream]} (:pin ((:follow! worker)))
                           key (if (= p (part 1)) 1 5)]
                       ((:publish! worker) [stream (inc position) receipt [[key 1 1]] [[key 2 1]]])))
          all #(pub/read-partitions! ranges [1 2 5] directory %)]
      (advance! (part 1))
      (advance! (part 5))
      (assert (= {1 1 2 0} (:totals (pub/read-partitions! ranges [2 1] directory read!))))
      (assert (= [(part 1)] @visits))
      (assert (= :invalid-groups (refusal #(pub/read-partitions! ranges [1 1] directory read!))))
      (assert (= :wrong-subscription (refusal #(all (fn [_ _] ((:follow! (workers (part 1)))))))))
      (assert (= :not-caught-up (refusal #(all (fn [d p] (assoc (read! d p) :pending 1))))))
      ;; First read returns 1. Change that range to 4, then the other
      ;; to 4. The combination [1 4] never existed at a common point.
      (reset! visits [])
      (let [race (fn [d p]
                   (when (seq @visits)
                     (advance! (first @visits))
                     (advance! p))
                   (read! d p))]
        (assert (= :route-changed (refusal #(all race)))))
      (let [answer (all read!)]
        (assert (= {1 4 2 0 5 4} (:totals answer)))
        (assert (= #{0 3} (set (keys (:pins answer)))))
        ;; Reconcile a complete mock API snapshot. An unchanged bag
        ;; with the same multiplicities must not create a new revision.
        (let [worker (workers (part 1))
              replace! (:replace! worker) pin (get-in answer [:pins 0])
              same (replace! pin [[1 1 2]] [[1 2 1] [1 2 1]])]
          (assert (= pin (:pin same)))
          (assert (= :bad-row (refusal #(replace! pin [[1 1 -1]] []))))
          (let [changed (replace! pin [] [[1 2 2]])]
            (assert (= [0 0 0] (:totals changed)))
            (assert (= :not-caught-up (refusal #(replace! pin [] []))))
            (assert (= changed (replace! (:pin changed) [] [[1 2 2]])))
            (assert (= {1 0 2 0 5 4} (:totals (all read!)))))))
      (let [only-a (b/directory group [a])]
        (assert (= :no-quorum (refusal #(pub/read-partitions! ranges [1] (fn [_] only-a)
                                          (fn [_ p] ((:follow! (workers p))))))))))
    (finally (doseq [db (conj stores worker-db)] (d/close! db))
             (ec.io.files/rm-rf root))))
