(ns durable.attribute-peer
  (:require [datom.replica.audit :as audit] [clojure.string :as str]
            [datom :as d] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.repair :as r]
            [datom.replica.exchange :as exchange] [datom.replica.routing :as route]))
(def root (ec.sys/env "RELAY_DIR"))
(def node (ec.sys/env "NODE"))
(def remote (if (= "A" node) "B" "A"))
(def p ((if (= "chain" (ec.sys/env "DATOM_VM_SESSION")) a/causal-plan a/plan)
        "desk" {:hours :counter :owner :register :teams :set}))
(def c (d/connect-with (disk/open (str root "/" node) {:layout :paged-ranges}) r/schema))
(def client (exchange/page-client (str root "/" remote ".pull")))
(defn hours [] (:value (a/inspect (a/snapshot! c p) p "job" :hours)))
(def outbox (when (:causal p)
              (d/connect-with (disk/open (str root "/" node ".outbox") {:layout :paged-ranges}) route/schema)))
(def writer (when outbox
              (route/client outbox p node
                            (fn [] {:epoch 1 :nodes [(route/local c p node node)]}) 1)))
(defn stage! [name ops]
  (route/stage-next! writer (a/snapshot! c p) name ops))
(defn change! [name ops]
  (if writer
    (let [id (stage! name ops)
          result (route/deliver! writer)]
      (assert (= id (first (:floor (route/status writer)))))
      (assert (contains? #{:confirmed :idle} (:status result)))
      {:id id})
    (a/accept! c p (a/prepare (a/snapshot! c p) p (str node "-" name) ops))))
(defn add! [n]
  (change! (str n) [["job" :hours :add n]]))
(defn serve! []
  (let [[status listener] (ec.io.net/listen-unix (str root "/" node ".out") :line)
        handler (r/serve c p node 1)]
    (assert (= status :ok))
    (try
      (ec.io.files/write (str root "/" node ".ready") (r/endpoint p node 1))
      (loop [] (exchange/serve-page! handler listener) (recur))
      (finally (ec.io.net/close listener)))))
(defn pull! [resolver] (r/round! c p resolver remote 1 2 8192))
(defn resolve-peer [name epoch]
  (when (= [name epoch] [remote 1]) client))
(defn interrupt! []
  ;; Pause on the second edit, after accepting the first but before
  ;; recording any page cursor. The driver kills this process.
  (pull! (fn [name epoch]
           (when (= 5 (hours))
             (ec.io.files/write (str root "/partial") "ready")
             (ec.system.process/sleep 60000))
           (resolve-peer name epoch))))
(defn check-cut! [resolved?]
  (let [db (a/snapshot! c p)
        result (audit/compare-cut db p)
        expected (cond-> #{["job" :hours 63] ["job" :teams ["shared"]]}
                   resolved? (conj ["job" :owner "reviewed"]))]
    (assert (= expected (:rows result)))
    (assert (= (if resolved? #{} #{["job" :owner]}) (:conflicts result)))
    (assert (= (if resolved? 8 7) (:high (a/head db p))))
    (let [batches (:batches (a/changes! c p nil 64 65536))
          apply-delta (fn [rows [sign [s k] v]]
                        (let [row [s k v]]
                          (assert (= (= -1 sign) (contains? rows row)))
                          (if (= -1 sign) (disj rows row) (conj rows row))))]
      (assert (= expected (reduce apply-delta #{} (mapcat :delta batches))))
      (a/digest (vec (sort (map :id batches)))))))

(defn command! [cmd]
  (case cmd
    "queue" (stage! "8" [["job" :hours :add 8]])
    "pending" (count (:pending (route/status writer)))
    "tip" (first (:floor (route/status writer)))
    "seed" (:id (change! cmd [["job" :teams :insert "shared"]]))
    "branch" (:id (change! cmd [["job" :owner :put node]
                                 ["job" :teams (if (= node "A") :remove :insert) "shared"]
                                 ["job" :hours :add (if (= node "A") 1 2)]]))
    "pull" (:pending (pull! resolve-peer))
    "offline" (try (pull! resolve-peer) "unexpected-success"
                   (catch e (if (= :exchange-failed (:kind (ex-data e))) "offline" (throw e))))
    "conflict" (check-cut! false)
    "resolve" (:id (change! cmd [["job" :owner :put "reviewed"]]))
    "verified" (check-cut! true)
    "read" (hours)
    (let [n (parse-long cmd)]
      (assert (contains? #{4 8 16 32} n))
      (add! n)
      (hours))))

(defn live! []
  ;; Only the controller uses this private command socket. The relay can
  ;; reach the page listener, never this socket or the underlying store.
  (let [[status listener] (ec.io.net/listen-unix (str root "/" node ".control") :line)]
    (assert (= :ok status))
    (Task/async (fn [] (serve!)))
    (loop []
      (let [[accepted sock] (ec.io.net/accept listener)]
        (assert (= :ok accepted))
        (try
          (let [[received raw] (ec.io.net/recv sock 0 10000)]
            (assert (= :ok received))
            (let [cmd (str/trim (if (string? raw) raw (ec.str/from-unicode raw)))]
              (assert (= :ok (ec.io.net/send sock (str (command! cmd) "\n"))))))
          (finally (ec.io.net/close sock))))
      (recur))))

(try
  (case (ec.sys/env "PHASE")
    "live" (live!)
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
  (finally (when outbox (d/close! outbox)) (d/close! c)))
