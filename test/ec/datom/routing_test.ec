(ns datom.routing-test
  (:require [ec.dev.check.verify.evidence :as evidence]
            [datom :as d] [datom.store-durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.routing :as r]))
(def root (str (ec.sys/tmp-dir) "/roll-" (ec.sys/pid) "-" (ec.sys/unique-id)))
(def p (a/plan "desk" {:hours :counter}))
(defn open [name] (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) r/schema))
(def stores (mapv open ["x" "y" "z" "client"]))
(let [[x y z out] stores
      old (r/local x p "old" "west") live (r/local y p "live" "east")
      spare (r/local z p "spare" "north")
      lost (assoc old :write (fn [e] ((:write old) e) nil))
      pool (atom {:epoch 1 :nodes [lost live]})
      connect (fn [] (r/client out p "desk-1" (fn [] @pool) 2))
      log (atom [])
      observe (fn [session]
                (let [s (r/status session)] [(count (:pending s)) (count (:floor s)) (:closed s)]))
      record (fn [session label action]
               (let [before (observe session) res (action)]
                 (swap! log conj [before [label] (observe session)]) res))
      step (fn [state event]
             (get {[[0 0 false] [:stage]] [1 0 false]
                   [[1 0 false] [:retry]] [1 0 false]
                   [[1 0 false] [:drain]] [1 0 true]
                   [[1 0 true] [:confirm]] [0 1 true]} [state event]))
      c (connect) e (a/prepare (d/db x) p "r1" [["task" :hours :add 3]])]
  (try
    (assert (try (r/stage! c (assoc e :id "invalid")) false (catch _ true)))
    (record c :stage #(r/stage! c e))
    (reset! pool {:epoch 1 :nodes [old (assoc live :domain "west")]})
    (assert (= :pending (:status (record c :retry #(r/deliver! c)))))
    (reset! pool {:epoch 2 :nodes [lost live]})
    (assert (= :pending (:status (record c :retry #(r/deliver! c)))))
    (println "One reply lost. Draining with pending requests" (record c :drain #(r/drain! c)))
    (reset! pool {:epoch 2 :nodes [old live]})
    (assert (= :confirmed (:status (record c :confirm #(r/deliver! (connect))))))
    (let [validate (fn [xs] (:status (evidence/trace [0 0 false] step [:stage :retry :drain :confirm] xs)))]
      (assert (= :observed (validate @log)))
      (assert (= :incomplete (validate (butlast @log))))
      (assert (= :refuted (validate (assoc-in @log [1 2] [0 1 false])))))
    (reset! pool {:epoch 3 :nodes [spare live]})
    (let [result (r/read! c [])]
      (println "While spare catches up, reading from" (:node result))
      (assert (= "live" (:node result))))
    (reset! pool {:epoch 4 :nodes [spare]})
    (assert (try (r/read! c []) false (catch _ true)))
    (assert (try (r/stage! c (a/prepare (d/db x) p "r2" [["task" :hours :add 1]])) false (catch _ true)))
    (r/stage! c e)
    (assert (= :idle (:status (r/deliver! c))))
    ((:write spare) e)
    (let [result (r/read! c []) hours (:value (a/inspect (:db result) p "task" :hours))]
      (println "After handoff" (:node result) hours "hours")
      (assert (= ["spare" 3] [(:node result) hours])))
    ;; Reconstruct the client. An old or equivocating directory must never
    ;; receive the floor even if its callbacks would return a complete view.
    (let [seen (atom 0) stale (assoc live :read (fn [floor] (swap! seen inc) ((:read live) floor)))]
      (doseq [epoch [3 4]]
        (reset! pool {:epoch epoch :nodes [stale]})
        (assert (try (r/read! (connect) []) false (catch err (= :membership-regression (:kind (ex-data err)))))))
      (assert (zero? @seen)))
    ;; Confirm while the first read is pinned. Require a retry on the new floor.
    (let [next (r/client out p "desk-2" (fn [] @pool) 2)
          edit (a/prepare (d/db y) p "r3" [["another" :hours :add 4]])
          racing (assoc live :read (fn [floor]
                                    (let [db ((:read live) floor)]
                                      (assert (= :confirmed (:status (r/deliver! next))))
                                      db)))]
      (r/stage! next edit)
      (reset! pool {:epoch 5 :nodes [racing old]})
      (assert (try (r/read! next []) false (catch err (= :unavailable (:kind (ex-data err))))))
      (reset! pool {:epoch 5 :nodes [old live]})
      (assert (= 4 (:value (a/inspect (:db (r/read! next [(:id e)])) p "another" :hours)))))
    (finally
      (doseq [c stores] (d/close! c))
      (doseq [s ["x" "y" "z" "client"] ext ["" ".blobs"]] (ec.io.fs/rm-rf (str root s ext))))))
