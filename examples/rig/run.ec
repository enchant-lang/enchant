(ns examples.rig.run
  "Minimal runnable example of the rig blueprint reconciler."
  (:require [rig :as r]))

(defn start-worker [cfg _inputs]
  (atom {:name (:name cfg) :pings 0}))

(defn handle-worker [inst msg]
  (case msg
    :ping {:ok (swap! inst update :pings inc)}
    {:error :unknown-msg :msg msg}))

(let [bp {:worker {:kind :value
                   :name "demo"
                   :start 'examples.rig.run/start-worker
                   :handle 'examples.rig.run/handle-worker}}
      h  (r/open)]
  (try
    (println "Plan:" (r/plan h bp))
    (r/apply! h bp)
    (assert (r/await h 5000))
    (println "Status:" (r/status h))
    (println "Ping:" (r/ask (r/address h :worker) :ping))
    (finally
      (r/close! h))))
