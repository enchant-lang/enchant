(ns datom.routing-test
  (:require [datom :as d] [datom.store-durable :as disk]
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
      c (connect) e (a/prepare (d/db x) p "r1" [["task" :hours :add 3]])]
  (try
    (assert (try (r/stage! c (assoc e :id "invalid")) false (catch _ true)))
    (r/stage! c e)
    (reset! pool {:epoch 1 :nodes [old (assoc live :domain "west")]})
    (assert (= :pending (:status (r/deliver! c))))
    (reset! pool {:epoch 2 :nodes [lost live]})
    (assert (= :pending (:status (r/deliver! c))))
    (println "One reply lost. Draining with pending requests" (r/drain! c))
    (reset! pool {:epoch 2 :nodes [old live]})
    (assert (= :confirmed (:status (r/deliver! (connect)))))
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
    (finally
      (doseq [c stores] (d/close! c))
      (doseq [s ["x" "y" "z" "client"] ext ["" ".blobs"]] (ec.io.fs/rm-rf (str root s ext))))))
