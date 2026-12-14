(ns datom.grouped-test
  (:require [datom :as d] [datom.store-durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.apply :as log]
            [datom.dbsp.grouped :as g] [ec.dev.check.verify.model :as model]))

(def p (a/plan "desk" {:owner :register :status :register :noise :counter}))
(def q (g/plan p "tasks" :owner :status))
(defn refused [kind f] (try (f) false (catch e (= kind (:kind (ex-data e))))))
(def groups ["free" "busy"])
(defn fold [counts deltas]
  (reduce (fn [m [k w]] (update m k + w)) counts deltas))

;; For a single target, enumerate all small initial and final multiplicities
;; and group assignments, including an absent or conflicted right side.
(defn oracle [n label] (if label (assoc {"free" 0 "busy" 0} label n) {"free" 0 "busy" 0}))
(defn law [[n before m after]]
  (let [links (repeat (if (> n m) (- n m) (- m n)) [(if (> n m) -1 1)])
        ops (cond-> (vec links) before (conj [-1 before]) after (conj [1 after]))
        [state delta] (g/step [n before] ops {})]
    (and (= state [m after]) (= (oracle m after) (fold (oracle n before) delta)))))
(doseq [n (range 4)]
  (let [labels [nil "free" "busy"]
        cases (vec (for [m (range 4) b labels c labels] [n b m c]))
        result (model/forall (model/gen-elements cases) law {})]
    (assert (= :proven-bounded (:modality result)))
    (assert (= 36 (:tried result)))))

(def root (str (ec.sys/tmp-dir) "/grouped-" (ec.sys/pid) "-" (ec.sys/unique-id)))
(defn open [name schema] (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) schema))
(defn prepare [source nonce ops] (a/prepare (d/db source) p nonce ops))
(defn update! [source view token limit] (g/advance! source view q limit 32768 token))
(defn read-counts [view n] (:counts (g/read! view q groups n)))
(defn replay [view]
  (loop [cursor nil totals (oracle 0 nil)]
    (if-let [out (g/next-change! view q cursor)]
      (recur (:cursor out) (fold totals (:changes out)))
      totals)))

(let [x (open "x" a/schema) y (open "y" a/schema) view (open "view" g/schema)
      owner (log/handoff! view "tasks" 0 nil "worker1")
      seed (prepare x "seed" [["job1" :owner :put "Ada"] ["job2" :owner :put "Ada"]
                              ["Ada" :status :put "free"] ["Lin" :status :put "busy"]])]
  (try
    (doseq [c [x y]] (a/accept! c p seed))
    (let [a1 (prepare x "x" [["Ada" :status :put "busy"]])
          a2 (prepare y "y" [["Ada" :status :put "free"]])]
      (doseq [e [a1 a2]] (a/accept! x p e))
      (doseq [e [a2 a1]] (a/accept! y p e))
      (try
        (assert (= 2 (:pending (update! x view owner 1))))
        (assert (= (oracle 2 "free") (read-counts view 1)))
        ;; Both edits are present in x, only the seed reached the query.
        (assert (refused :behind #(g/read-after! x view q groups [(:id a1)])))
        (assert (= (oracle 2 "free") (:counts (g/read-after! x view q groups [(:id seed)]))))
        (assert (refused :behind #(read-counts view 2)))
        (assert (= 1 (:pending (update! x view owner 1))))
        (assert (= (oracle 2 "busy") (read-counts view 2)))
        (assert (refused :diverged #(g/read-after! y view q groups [(:id seed)])))
        (disk/checkpoint! (:store view))
        (finally (d/close! view)))
      (let [v (open "view" g/schema) new (log/handoff! v "tasks" 2 owner "worker2")]
        (try
          (assert (refused :writer-fenced #(update! x v owner 1)))
          (assert (refused :diverged #(update! y v new 1)))
          (assert (= 0 (:pending (update! x v new 1))))
          (assert (= (oracle 0 nil) (read-counts v 3) (replay v)))
          (let [resolved (prepare x "review" [["Ada" :status :put "free"]
                                                ["job2" :owner :put "Lin"]])]
            (doseq [c [x y]] (a/accept! c p resolved)))
          (a/accept! x p (prepare x "irrelevant" [["job2" :noise :add 1]]))
          (assert (= 2 (:visited (update! x v new 2))))
          (assert (= {"free" 1 "busy" 1} (read-counts v 5) (replay v)))
          (assert (= 0 (:visited (update! x v new 4))))
          (assert (refused :writer-fenced #(update! x v owner 4)))
          (let [first-page (g/next-change! v q nil)]
            (assert (= first-page (g/next-change! v q nil)))
            (assert (refused :diverged #(g/next-change! v q (assoc (:cursor first-page) :query "other")))))
          (assert (refused :wrong-query #(g/read! v (g/plan p "tasks" :status :owner) groups 0)))
          (finally (d/close! v))))
      ;; Independent source order needs its own local cursor. Its final counts agree.
      (let [other (open "other" g/schema)]
        (try
          (update! y other nil 2)
          ;; Two locally consumed edits on y include a2, not a1.
          (assert (refused :behind #(g/read-after! y other q groups [(:id a1)])))
          (assert (= (oracle 2 "free") (:counts (g/read-after! y other q groups [(:id a2)]))))
          (update! y other nil 4)
          (assert (= {"free" 1 "busy" 1}
                     (:counts (g/read-after! y other q groups [(:id a1) (:id a2)]))))
          (assert (= {"free" 1 "busy" 1} (read-counts other 4) (replay other)))
          (finally (d/close! other)))))
    (finally
      (d/close! x) (d/close! y)
      (doseq [name ["x" "y" "view" "other"] ext ["" ".blobs"]]
        (ec.io.fs/rm-rf (str root name ext))))))

;; Cross the small projection limit. Moving a dimension still visits
;; one join key, including when those links came from different pages.
(let [src (open "many" a/schema) dst (open "many-view" g/schema)]
  (try
    (doseq [i [0 1]]
      (let [tasks (mapv (fn [j] [(str "task" i "-" j) :owner :put "Ada"]) (range 40))]
        (a/accept! src p (prepare src (str i) tasks))
        (assert (= 1 (:visited (update! src dst nil 1))))))
    (assert (= (oracle 0 nil) (read-counts dst 2)))
    (a/accept! src p (prepare src "added" [["Ada" :status :put "free"]]))
    (update! src dst nil 1)
    (assert (= (oracle 80 "free") (read-counts dst 3)))
    (a/accept! src p (prepare src "moved" [["Ada" :status :put "busy"]]))
    (assert (= 1 (:visited (update! src dst nil 1))))
    (assert (= (oracle 80 "busy") (read-counts dst 4) (replay dst)))
    (a/accept! src p (prepare src "deleted" [["Ada" :status :put nil]]))
    (update! src dst nil 1)
    (assert (= (oracle 0 nil) (read-counts dst 5) (replay dst)))
    (finally
      (d/close! src) (d/close! dst)
      (doseq [name ["many" "many-view"] ext ["" ".blobs"]]
        (ec.io.fs/rm-rf (str root name ext))))))
