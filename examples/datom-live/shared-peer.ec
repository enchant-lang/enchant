(ns example.shared-peer
  "VM phases of shared-desk. The relay authenticates each channel separately."
  (:require [examples.datom-live.shared-desk :as desk]
            [datom :as d] [datom.replica.attributes :as a]
            [datom.replica.repair :as repair] [datom.replica.exchange :as exchange]
            [datom.replica.apply :as log] [datom.replica.ballot :as ballot]
            [datom.change.dbsp.grouped :as g] [datom.change.dbsp.subscription :as sub]
            [datom.change.dbsp.publication :as pub]))

(def root (ec.sys/env "RELAY_DIR"))
(def group (ballot/window-group "results" ["east" "west" "witness"] 4))
(def stream (:stream desk/feed))
(def origin ["east" 1])
(def receiver ["west" 1])
(defn listen [tag id]
  (let [[ok listener] (ec.io.net/listen-unix (str root "/" tag "-voter.sock") :line)]
    (assert (= :ok ok))
    (ec.io.files/write (str root "/" tag "-id") id)
    listener))
(defn voter [name]
  (let [db (desk/open "vote" ballot/schema)]
    (ballot/enroll! db group name)
    db))
(defn directory [db name]
  (ballot/directory group [(ballot/local db name)
                           (ballot/remote group "witness" stream (str root "/shared-peer.sock"))]))

(case desk/phase
  "witness"
  (let [db (voter "witness")
        listener (listen "shared" (ballot/endpoint group "witness" stream))]
    (loop [] (ballot/serve! db group "witness" stream listener) (recur)))
  "seed"
  (let [east (desk/open "east" repair/schema)]
    (try
      (desk/start! east)
      (desk/left! east)
      (let [handler (repair/serve east desk/policy "east" 1)
            listener (listen "facts" (repair/endpoint desk/policy "east" 1))]
        (dotimes [_ 2] (assert (= :sent (exchange/serve-page! handler listener)))))
      (finally (d/close! east))))
  "copy"
  (let [west (desk/open "west" repair/schema)
        fetch (exchange/page-client (str root "/facts-peer.sock"))
        pull #(repair/round! west desk/policy (fn [_ _] fetch) "east" 1 1 32768)]
    (try
      (assert (= 1 (:pending (pull))))
      (desk/right! west)
      (assert (zero? (:pending (pull))))
      (let [handler (repair/serve-coverage west desk/policy origin receiver)
            listener (listen "proof" (repair/coverage-endpoint desk/policy origin receiver))]
        (assert (= :sent (exchange/serve-page! handler listener))))
      (finally (d/close! west))))
  "east"
  (let [east (desk/open "east" repair/schema) view (desk/open "x" g/schema)
        out (desk/open "from" sub/schema) token (log/handoff! out stream 0 nil "east")
        dir (directory (voter "east") "east") advance ballot/advance!]
    (assert (= {"North" 3 "South" 2 "Remote" 0} (desk/refresh! east view [] 1)))
    (with-redefs [ballot/advance!
                  (fn [directory topic build]
                    (let [answer (advance directory topic build)]
                      (assert (= 1 (:revision (second answer))))
                      (ec.io.files/write (str root "/shared-cut") "ready")
                      (ec.system.process/sleep 300000)
                      answer))]
      (pub/publish-covered! dir desk/feed out token east view [] nil origin receiver
                            (exchange/page-client (str root "/proof-peer.sock")))))
  "recover"
  (let [west (desk/open "west" repair/schema) view (desk/open "y" g/schema)
        out (desk/open "to" sub/schema) token (log/handoff! out stream 0 nil "west")
        db (voter "west") dir (directory db "west")]
    (try
      (pub/follow! dir desk/feed out token 4)
      (let [old (pub/materialize! dir desk/feed out token nil 4 :cpu)]
        (assert (= {"North" 3 "South" 2 "Remote" 0} (:counts old)))
        (assert (= :conflict (:status (a/inspect (d/db west) desk/policy "j1" :job))))
        (assert (= {"North" 6 "South" 1 "Remote" 0} (desk/refresh! west view [] 1)))
        (assert (= :diverged (try (sub/ready! out token desk/feed west view [] nil)
                                  (catch e (:kind (ex-data e))))))
        ;; Only West still holds facts. Continue with quorum durability for results.
        (pub/publish! dir desk/feed out token west view [] origin)
        (let [decision (desk/decision! west)]
          (assert (:duplicate (a/accept! west desk/policy (a/event (d/db west) decision))))
          (assert (= {"North" 4 "South" 4 "Remote" 0} (desk/refresh! west view [decision] 1)))
          (pub/publish! dir desk/feed out token west view [decision] nil)
          (let [result (pub/materialize! dir desk/feed out token old 4 :cpu)]
            (assert (= 3 (get-in result [:cursor :position])))
            (assert (= {"North" 4 "South" 4 "Remote" 0} (:counts result)))
            (println "West recovered the disputed job and resolved it once."))))
      (finally (doseq [c [west view out db]] (d/close! c))))))
