(ns example.lost-reply
  "Two processes connected by a real mutually authenticated TLS relay."
  (:require [datom :as d] [datom.conn :as conn] [datom.store :as store]
            [datom.store.durable :as disk] [datom.replica.attributes :as a]
            [datom.replica.routing :as r] [datom.replica.exchange :as x]))

(def phase (ec.sys/env "DATOM_QUERY_PHASE"))
(def policy (a/causal-plan "desk" {:hours :counter}))
(defn path [name] (str (ec.sys/env "DATOM_QUERY_DIR") "/" name))
(defn open [name]
  (d/connect-with (disk/open (path name) {:layout :paged-ranges :wal-mode :sealed
                                          :replica-group-size 8}) r/schema))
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
      (ec.io.files/write (path phase) (x/edit-endpoint policy "west" 1))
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
                            (ec.io.files/write (path "busy") "ready")
                            (loop [i 0]
                              (when-not @done
                                (assert (< i 3000))
                                (ec.system.process/sleep 10)
                                (recur (inc i)))))))]
            (try (submit) (finally (reset! done true) (Task/await busy 35000))))
          (check-hours c 1 3)
          (submit)
          (check-hours c 2 10)
          (ec.io.files/write (path "persisted") "ready")
          (ec.system.process/sleep 60000)))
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
      (let [start (ec.core.time/monotonic-time :microsecond)
            result (r/deliver! client)
            elapsed (- (ec.core.time/monotonic-time :microsecond) start)
            state (r/status client)]
        (assert (= (if stage? :pending :confirmed) (:status result)))
        (assert (= (if stage? #{"east"} #{"east" "west"}) (:domains result)))
        (assert (= (if stage? 1 0) (count (:pending state))))
        (when-not stage? (assert (= [(:id result)] (:floor state))))
        (check-hours east (if first? 1 2) (if first? 3 10))
        (println phase (:status result) :delivery-us elapsed))
      (finally (d/close! out) (d/close! east)))))

(defn hold-reply! [listener]
  ;; The TLS relay connects here. Read a complete receipt from the real
  ;; receiver, then leave the upstream socket open until power is cut.
  (let [[ok incoming] (ec.io.net/accept listener)
        [connected receiver] (ec.io.net/connect-unix (path "receiver.sock") :line)]
    (assert (= :ok ok connected))
    (assert (= :ok (ec.io.net/send receiver (x/line incoming 262144))))
    (x/line receiver 512)
    (ec.io.files/write (path "withheld") "ready")
    (ec.system.process/sleep 120000)
    (throw (ex-info "Power cut missed" {}))))

(defn guest! [name mode]
  (let [east? (= name "east") other (if east? "west" "east")
        c (open name) out (open "outbox")
        remote {:id other :domain other :read (fn [_] nil)
                :write (x/edit-client policy other 1 (path "sender.sock"))}
        members {:epoch 1 :nodes [(r/local c policy name name) remote]}
        client (r/client out policy name (fn [] members) 2)
        own-hours (if east? 3 7)
        pending #(count (:pending (r/status client)))
        ready #(ec.io.files/write (path %) (x/edit-endpoint policy name 1))]
    (try
      (case mode
        "seed"
        (do
          (r/stage-next! client (d/db c) "one" [["job" :hours :add own-hours]])
          (assert (= #{name} (:domains (r/deliver! client))))
          (assert (= 1 (pending)))
          (check-hours c 1 own-hours))
        "send"
        (do
          (assert (= 1 (pending)))
          (check-hours c (if east? 1 2) (if east? 3 10))
          (let [result (r/deliver! client)]
            (if (= phase "cut")
              (do
                (assert (= :pending (:status result)))
                (assert (= 1 (pending)))
                (ready "uncertain")
                (ec.system.process/sleep 120000)
                (throw (ex-info "Power cut missed" {})))
              (do
                (assert (= :confirmed (:status result)))
                (assert (= #{"east" "west"} (:domains result)))
                (assert (= 0 (pending)))
                (assert (= [(:id result)] (:floor (r/status client))))))))
        "serve"
        (let [cut? (= phase "hold")
              [ok listener] (ec.io.net/listen-unix (path "receiver.sock") :line)]
          (assert (= :ok ok))
          (if cut?
            (check-hours c 1 7)
            (do
              (assert (not (store/-synced? (:store c))))
              (check-hours c (if east? 1 2) (if east? 3 10))))
          (let [proxy (when cut?
                        (let [[bound sock] (ec.io.net/listen-unix (path "hold.sock") :line)]
                          (assert (= :ok bound))
                          (Task/async #(hold-reply! sock))))]
            (ready phase)
            (assert (= :sent (x/serve-edit! c policy name 1 listener)))
            (check-hours c 2 10)
            (if cut? (Task/await proxy 130000) (ready "accepted"))))
        "verify"
        (do
          (assert (= 0 (pending)))
          (assert (= 1 (count (:floor (r/status client)))))
          (check-hours c 2 10)
          (let [db (d/db c)
                ids (mapv (fn [i] (:sync/id (a/entry db policy i))) [1 2])]
            (assert (= 2 (count (set ids))))
            (assert (= [(first ids)] (:floor (r/status client))))
            (println name :edits 2 :hours 10 :pending 0 :history (a/digest (vec (sort ids)))))))
      (finally (d/close! c) (d/close! out)))))

(def guest (ec.sys/env "DATOM_EDIT_GUEST"))
(case phase
  "seed" (guest! guest "seed")
  "cut" (guest! guest "send")
  "hold" (guest! guest "serve")
  "serve" (guest! guest "serve")
  "send" (guest! guest "send")
  "verify" (guest! guest "verify")
  "west-live" (receive! false)
  "west-restart" (receive! true)
  "lost" (send! true true)
  "busy-retry" (send! false true)
  "stale" (send! true false)
  "restart-retry" (send! false false)
  (let [[output code] (ec.sys/cmd "python3" ["-B" "examples/datom-live/lost_reply.py"])]
    (println output)
    (assert (zero? code))))
