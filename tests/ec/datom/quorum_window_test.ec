(ns datom.quorum-window-test
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.change.dbsp.publication :as pub] [datom.change.dbsp.counts :as c]
            [datom.replica.apply :as log] [datom.replica.ballot :as b]
            [dev.verify.model :as model]))

(def root (store/fresh-path ".quorum-window"))
(def names ["east" "west" "north"])
(def group (b/count-group "work" names 2))
(def plan (c/plan "tasks" [1]))
(defn open [n schema] (d/connect-with (disk/open (str root "/" n) {:layout :paged-ranges}) schema))
(defn attempt [f] (try (f) (catch e (:kind (ex-data e)))))
(defn votes! [work]
  (let [voters (mapv #(open % b/schema) names)]
    (try (work voters (mapv b/local voters names))
         (finally (doseq [db voters] (d/close! db))))))
(defn worker [dir db token] (pub/count-worker dir plan db token 3 :cpu))
(defn fresh! [dir name expected]
  (let [db (open name c/schema) token (log/handoff! db "tasks" 0 nil "copy")]
    (try
      (let [base (pub/seed-counts! dir plan db token 8)
            through (get-in expected [:pin :position])]
        (assert (= base (pub/seed-counts! dir plan db token 8)))
        (assert (= (* 2 (quot (dec through) 2)) (:position base)))
        (assert (= expected ((:follow! (worker dir db token)))))
        true)
      (finally (d/close! db)))))

(defn edit [before]
  (let [{:keys [position receipt]} (:pin before)]
    ["tasks" (inc position) receipt [[1 position 1]] (if (zero? position) [[1 7 1]] [])]))
(defn key-count [db] (:keys (disk/stats (:store db))))
(let [out (open "publisher" c/schema) token (log/handoff! out "tasks" 0 nil "first")
      last-view (atom nil)]
  (try
    (votes!
      (fn [stores [a w n]]
        (doseq [i (range 3)] (b/enroll! (nth stores i) group (nth names i)))
        (let [baseline (mapv key-count stores)
              dir (b/directory group [a w])
              live (worker dir out token)
              step #((:publish! live) (edit %))
              zero ((:follow! live)) two (step (step zero))
              _ (assert (fresh! dir "early" two))
              three (step two) four (step three)
              previous (:checkpoint (b/latest! dir "tasks" nil))
              stage (atom nil)
              silent (assoc w :call
                       (fn [req]
                         (if (= :stage-count (:op req))
                           (do (reset! stage req) nil)
                           ((:call w) req))))
              blocked (worker (b/directory group [a silent]) out token)]
          ;; Only one durable piece copy. The next revision cannot be proposed.
          (assert (= :no-quorum (attempt #((:publish! blocked) (edit four)))))
          (assert (= 4 (:revision @stage)))
          (assert (= 4 (:revision (b/latest! dir "tasks" nil))))
          (assert (= 4 (log/position (d/db out) "tasks")))
          (assert (fresh! (b/directory group [w n]) "paused" four))
          (let [five (step four)
                records (mapv key-count stores)
                end (reduce (fn [v _] (step v)) five (range 6))]
            (assert (= [11] (:totals end)))
            (reset! last-view end)
            ;; Three rotating ballot slots, one head and two one-piece banks.
            (assert (= [6 6] (subvec (mapv - records baseline) 0 2)))
            (assert (= records (mapv key-count stores)))
            (assert (= :checkpoint-conflict (attempt #((:call w) @stage))))
            (assert (= :resnapshot-required (attempt #(b/fetch-count! dir previous))))
            (assert (= :resnapshot-required (attempt #(b/history! dir "tasks" 8 2))))
            (doseq [db stores]
              (disk/checkpoint! (:store db))
              (disk/compact-ranges! (:store db)))))))
    (votes!
      (fn [stores peers]
        (let [read! (fn [[i j]]
                      (let [dir (b/directory group [(nth peers i) (nth peers j)])]
                        (fresh! dir (str "restored-" i j) @last-view)))
              proof (model/forall (model/gen-elements [[0 1] [1 2] [2 0]]) read! {})]
          (assert (= :proven-bounded (:modality proof)))
          (assert (= 3 (:tried proof)))
          (assert (= :wrong-voter (attempt #(b/enroll! (first stores) (b/window-group "work" names 2) "east")))))))
    ;; Lose the second piece between two voters, then retry from a worker
    ;; with a different shard count. Check the full digest before seeding.
    (votes!
      (fn [_ [a w n]]
        (let [spec (c/plan "large" [1 2])
              source (log/handoff! out "large" 0 nil "east")
              dir (b/directory group [a w])
              attach (fn [peers workers] (pub/count-worker (b/directory group peers) spec out source workers :cpu))
              live (attach [a w] 1)
              start ((:follow! live))
              tasks (mapv #(vector 2 (+ 800000 %) 1) (range 96))
              one ((:publish! live) ["large" 1 (get-in start [:pin :receipt]) [] [[1 2 1]]])
              two ((:publish! live) ["large" 2 (get-in one [:pin :receipt]) tasks []])
              batch ["large" 3 (get-in two [:pin :receipt]) [] [[2 5 1]]]
              paused (assoc w :call (fn [req]
                                      (when-not (and (= :stage-count (:op req)) (= 1 (:part req)))
                                        ((:call w) req))))
              failed (attach [a paused] 1)
              db (open "large-copy" c/schema)
              token (log/handoff! db "large" 0 nil "copy")]
          (try
            (assert (= :no-quorum (attempt #((:publish! failed) batch))))
            (assert (= 2 (:revision (b/latest! dir "large" nil))))
            (let [chosen ((:publish! (attach [a w] 3)) batch)
                  damaged (assoc w :call
                            (fn [req]
                              (let [reply ((:call w) req)]
                                (if (and (= :fetch-count (:op req)) (zero? (:part req)))
                                  (assoc-in reply [:state :data] (apply str (repeat 8192 "x")))
                                  reply))))
                  seed #(pub/seed-counts! (b/directory group [% n]) spec db token 4)]
              (assert (= [0 96] (:totals chosen)))
              (assert (= :bad-checkpoint (attempt #(seed damaged))))
              (assert (zero? (log/position (d/db db) "large")))
              (assert (= 2 (:position (seed w))))
              (let [copy (pub/count-worker (b/directory group [w n]) spec db token 2 :cpu)]
                (assert (= chosen ((:follow! copy))))))
            (finally (d/close! db))))))
    (finally (d/close! out) (ec.io.files/rm-rf root))))
