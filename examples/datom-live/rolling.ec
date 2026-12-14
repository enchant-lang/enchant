(ns example.rolling
  (:require [datom :as d] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.routing :as r]))
(def root (str (ec.sys/tmp-dir) "/roll-" (ec.sys/pid) "-" (ec.sys/unique-id)))
(def p (a/plan "desk" {:hours :counter}))
(defn open [name] (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) r/schema))
(def stores (mapv open ["x" "y" "z" "client"]))
(let [[x y z out] stores
      old (r/local x p "old" "west") live (r/local y p "live" "east")
      spare (r/local z p "spare" "north")
      lost (assoc old :write (fn [e] ((:write old) e) nil))
      pool (atom {:epoch 1 :nodes [old (assoc live :domain "west")]})
      connect (fn [] (r/client out p "desk-1" (fn [] @pool) 2))
      c (connect) e (a/prepare (d/db x) p "r1" [["task" :hours :add 3]])]
  (try
    (r/stage! c e)
    (assert (= :pending (:status (r/deliver! c))))
    (println "Two copies on one failure domain. Still pending.")
    ;; The directory briefly advances as we are about to contact the
    ;; second writer. A stale reply on the next lookup must fail closed.
    (let [calls (atom 0)
          flicker (fn [] {:epoch (if (= 3 (swap! calls inc)) 3 2) :nodes [old live]})
          result (try (r/deliver! (assoc c :members flicker))
                      (catch err (:kind (ex-data err))))]
      (assert (= :membership-regression result))
      (assert (= 3 (first (:membership (r/status (connect))))))
      (println "Directory rolled back. Remembering epoch 3 and keeping the request."))
    (reset! pool {:epoch 3 :nodes [lost live]})
    (assert (= :pending (:status (r/deliver! c))))
    (println "One reply lost. Draining with pending requests" (r/drain! c))
    ;; Withdrawal is an authenticated directory decision. Keep the pending
    ;; write until two independent domains answer under a newer directory.
    (reset! pool {:epoch 4 :nodes []})
    (assert (= :pending (:status (r/deliver! c))))
    (assert (= [4 []] (:membership (r/status c))))
    (reset! pool {:epoch 3 :nodes [old live]})
    (assert (= :membership-regression
               (try (r/deliver! (connect)) (catch err (:kind (ex-data err))))))
    (println "All routes withdrawn. Ignored a stale directory and kept the write.")
    (reset! pool {:epoch 5 :nodes [old live]})
    (assert (= :confirmed (:status (r/deliver! (connect)))))
    ;; The original write landed before its reply was lost. A reader can
    ;; still catch up once without depending on a transient notification.
    (let [page (a/changes! x p nil 4 4096)]
      (println "Recovered change" (get-in page [:batches 0 :delta]))
      (assert (= [[1 ["task" :hours] 3]] (get-in page [:batches 0 :delta])))
      (assert (empty? (:batches (a/changes! x p (:through page) 4 4096)))))
    (reset! pool {:epoch 6 :nodes [spare live]})
    (let [result (r/read! c [])]
      (println "While spare catches up, reading from" (:node result))
      (assert (= "live" (:node result))))
    ((:write spare) e)
    (let [result (r/read! c []) hours (:value (a/inspect (:db result) p "task" :hours))]
      (println "After handoff" (:node result) hours "hours")
      (assert (= ["spare" 3] [(:node result) hours])))
    (finally
      (doseq [c stores] (d/close! c))
      (doseq [s ["x" "y" "z" "client"] ext ["" ".blobs"]] (ec.io.files/rm-rf (str root s ext))))))
