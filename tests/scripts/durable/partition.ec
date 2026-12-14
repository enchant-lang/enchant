(ns durable.partition
  (:require [datom :as d] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.routing :as r]
            [datom.change.dbsp.movable :as m] [datom.change.dbsp.totals :as t] [ec.system.cluster :as wire]))
(def dir (ec.sys/env "JOBS"))
(defn path [key] (str dir "/" key))
(defn save [key data] (ec.io.files/write (path key) (wire/encode-wire data)))
(defn load-frame [key] (wire/decode-wire (ec.io.files/read (path key))))
(defn plan [n]
  (t/split (t/start ["red" "blue"])
           {:query :demo :basis 4 :added [[1 "red" 1] [2 "blue" 3] [3 "red" 6] [4 "blue" 9]]}
           n))
;; Move an indexed cut and the pending write through independent runtimes.
(defn source-view []
  (let [v {:join (m/start "bookings" 1) :totals (t/start [1])}]
    (m/advance-view v (m/batch (:join v) [[1 12 3]] [[1 1 1]]) :cpu)))

(defn save-view []
  (let [v (source-view)]
    (save "snapshot" (m/freeze v))
    (save "tail" (m/batch (:join v) [[1 12 -1]] [[1 1 -1] [1 2 1]]))))

(defn open-db [name]
  (d/connect-with (disk/open (path name) {:layout :paged-ranges}) r/schema))

(defn resume-view [interrupt]
  (let [pin (:pin (load-frame "snapshot"))
        v (m/thaw (:frame (load-frame "snapshot")) pin 2)
        shadow (m/advance-view v (load-frame "tail") :cpu)
        x (open-db "x") y (open-db "y") out (open-db "out")
        policy (a/plan "desk" {:hours :counter :owner :register})
        first (r/local x policy "one" "west")
        second (r/local y policy "two" "east")
        members (fn [] {:epoch (if interrupt 1 2) :nodes (if interrupt [first] [first second])})
        c (r/client out policy "buyer" members 2)]
    (try
      (if interrupt
        (do
          (r/stage! c (a/prepare (d/db x) policy "reserve" [["booking" :hours :add 2] ["booking" :owner :put "team"]]))
          (assert (= :pending (:status (r/deliver! c))))
          (assert (= 1 (r/drain! c)))
          (save "ready" true)
          (ec.system.process/sleep 60000))
        (do
          (assert (:closed (r/status c)))
          (assert (= :confirmed (:status (r/deliver! c))))
          (let [db (:db (r/read! c []))]
            (assert (= 2 (:value (a/inspect db policy "booking" :hours))))
            (assert (= "team" (:value (a/inspect db policy "booking" :owner)))))
          ;; The first worker died after commit, before it could notify a view.
          ;; The retry returned no changes. A fresh reader still sees the batch.
          (let [page (a/changes! x policy nil 2 4096)]
            (assert (= 1 (count (:batches page))))
            (assert (= #{[1 ["booking" :hours] 2] [1 ["booking" :owner] "team"]}
                       (set (get-in page [:batches 0 :delta]))))
            (assert (empty? (:batches (a/changes! x policy (:through page) 2 4096)))))
          (save "destination" (m/freeze shadow))))
      (finally (doseq [db [x y out]] (d/close! db))))))

(defn compare-view []
  (let [s (load-frame "destination")
        target (m/thaw (:frame s) (:pin s) 2)
        live (m/advance-view (source-view) (load-frame "tail") :cpu)
        slot (atom live)]
    (m/switch! slot live target)
    (assert (= {1 2} (t/values (:totals @slot))))
    (assert (empty? (:delta (:join (m/advance-view @slot (load-frame "tail") :cpu)))))))

(case (ec.sys/env "ROLE")
  "source" (do (save-view)
               (doseq [job (:jobs (plan 3))] (save (str "input-" (:id job)) job)))
  "worker" (let [id (ec.sys/env "SLOT") result (t/work (load-frame (str "input-" id)))]
             (when (= "1" id) (resume-view (= "yes" (ec.sys/env "INTERRUPT"))))
             (save (str "output-" id) result))
  "merge" (let [p (plan 3) replies (mapv #(load-frame (str "output-" %)) [2 2 0 1])
                merged (t/finish p replies)]
            (compare-view)
            (assert (= {"red" 7 "blue" 12} (t/values merged)))
            (assert (= (t/values merged) (t/values (t/execute (plan 2) :cpu))))
            (doseq [bad [(take 3 replies) (conj replies (assoc (first replies) :sums {}))
                         (conj replies (assoc (first replies) :token "another"))]]
              (assert (try (t/finish p bad) false (catch e (= :invalid-totals (:reason (ex-data e)))))))))
