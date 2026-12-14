(ns example.lost-reply
  "Two local processes connected by a real mutually authenticated TLS relay."
  (:require [datom :as d] [datom.conn :as conn] [datom.store :as store]
            [datom.store-durable :as disk] [datom.replica.attributes :as a]
            [datom.replica.routing :as r] [datom.replica.exchange :as x]))

(def phase (ec.sys/env "DATOM_QUERY_PHASE"))
(def policy (a/causal-plan "desk" {:hours :counter}))
(defn path [name] (str (ec.sys/env "DATOM_QUERY_DIR") "/" name))
(defn open [name] (d/connect-with (disk/open (path name) {:layout :paged-ranges}) r/schema))
(defn check-hours [c n hours]
  (let [db (a/snapshot! c policy)]
    (assert (= n (:high (a/head db policy))))
    (assert (= hours (:value (a/inspect db policy "job" :hours))))))

(defn receive! [restart?]
  (let [c (open "west")
        [ok listener] (ec.io.net/listen-unix (path "west.sock") :line)
        submit #(assert (= :sent (x/serve-edit! c policy "west" 1 listener)))]
    (assert (= :ok ok))
    (try
      (when restart? (assert (not (store/-synced? (:store c)))))
      (ec.io.fs/write (path phase) (x/edit-endpoint policy "west" 1))
      (if restart?
        (do (submit) (check-hours c 2 10))
        (do
          (submit)
          (check-hours c 1 3)
          ;; Hold West's ordinary writer until its duplicate has replied.
          (let [done (atom false)
                busy (Task/async
                       #(conn/serialized! c
                          (fn []
                            (ec.io.fs/write (path "busy") "ready")
                            (loop [i 0]
                              (when-not @done
                                (assert (< i 3000))
                                (ec.runtime.process/sleep 10)
                                (recur (inc i)))))))]
            (try (submit) (finally (reset! done true) (Task/await busy 35000))))
          (check-hours c 1 3)
          (submit)
          (check-hours c 2 10)
          (ec.io.fs/write (path "persisted") "ready")
          (ec.runtime.process/sleep 60000)))
      (finally (ec.io.net/close listener) (d/close! c)))))

(defn send! [stage? first?]
  (let [east (open "east") out (open "outbox")
        west {:id "west" :domain "west" :read (fn [_] nil)
              :write (x/edit-client policy "west" 1 (path "sender.sock"))}
        members {:epoch 1 :nodes [(r/local east policy "east" "east") west]}
        client (r/client out policy "hours" (fn [] members) 2)]
    (try
      (if stage?
        (r/stage-next! client (d/db east) (if first? "one" "two")
                       [["job" :hours :add (if first? 3 7)]])
        (assert (= 1 (count (:pending (r/status client))))))
      (let [start (ec.lang.time/monotonic-time :microsecond)
            result (r/deliver! client)
            elapsed (- (ec.lang.time/monotonic-time :microsecond) start)
            state (r/status client)]
        (assert (= (if stage? :pending :confirmed) (:status result)))
        (assert (= (if stage? #{"east"} #{"east" "west"}) (:domains result)))
        (assert (= (if stage? 1 0) (count (:pending state))))
        (when-not stage? (assert (= [(:id result)] (:floor state))))
        (check-hours east (if first? 1 2) (if first? 3 10))
        (println phase (:status result) :delivery-us elapsed))
      (finally (d/close! out) (d/close! east)))))

(case phase
  "west-live" (receive! false)
  "west-restart" (receive! true)
  "lost" (send! true true)
  "busy-retry" (send! false true)
  "stale" (send! true false)
  "restart-retry" (send! false false)
  (let [[output code] (ec.sys/cmd "python3" ["-B" "examples/datom-live/lost_reply.py"])]
    (println output)
    (assert (zero? code))))
