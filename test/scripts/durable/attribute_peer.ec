(ns durable.attribute-peer
  (:require [datom :as d] [datom.store-durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.repair :as r]
            [datom.replica.exchange :as exchange]))
(def root (ec.sys/env "RELAY_DIR"))
(def node (ec.sys/env "NODE"))
(def remote (if (= "A" node) "B" "A"))
(def p (a/plan "desk" {:hours :counter}))
(def c (d/connect-with (disk/open (str root "/" node) {:layout :paged-ranges}) r/schema))
(def client (exchange/page-client (str root "/" remote ".pull")))
(defn hours [] (:value (a/inspect (a/snapshot! c p) p "job" :hours)))
(defn add! [n]
  (a/accept! c p (a/prepare (d/db c) p (str node "-" n) [["job" :hours :add n]])))
(defn serve! []
  (let [[status listener] (ec.io.net/listen-unix (str root "/" node ".out") :line)
        handler (r/serve c p node 1)]
    (assert (= status :ok))
    (try
      (ec.io.fs/write (str root "/" node ".ready") (r/endpoint p node 1))
      (loop [] (exchange/serve-page! handler listener) (recur))
      (finally (ec.io.net/close listener)))))
(defn pull! [resolver] (r/round! c p resolver remote 1 2 8192))
(defn resolve-peer [name epoch]
  (when (= [name epoch] [remote 1]) client))
(defn interrupt! []
  ;; Pause on the second edit, after accepting the first but before
  ;; recording any page cursor. The driver kills this process.
  (let [calls (atom 0)]
    (pull! (fn [name epoch]
             (when (= 3 (swap! calls inc))
               (assert (= 5 (hours)))
               (ec.io.fs/write (str root "/partial") "ready")
               (ec.runtime.process/sleep 60000))
             (resolve-peer name epoch)))))
(try
  (case (ec.sys/env "PHASE")
    "write" (do (add! 1) (add! 2) (assert (= 3 (hours))) (serve!))
    "wrong-pin" (do
                  (add! 4)
                  (assert (try (pull! resolve-peer) false
                               (catch e (= :exchange-failed (:kind (ex-data e))))))
                  (assert (= 4 (hours))))
    "interrupt" (do (assert (= 4 (hours))) (interrupt!))
    "resume" (do (assert (= 5 (hours)))
                 (assert (= 2 (:through (pull! resolve-peer))))
                 (assert (= 7 (hours))))
    "resend" (serve!)
    "return" (do (assert (= 3 (hours)))
                 (assert (= 1 (:pending (pull! resolve-peer))))
                 (assert (= 0 (:pending (pull! resolve-peer))))
                 (assert (empty? (:changes (pull! resolve-peer))))
                 (assert (= 7 (hours))))
    "reopen" (assert (= 7 (hours))))
  (finally (d/close! c)))
