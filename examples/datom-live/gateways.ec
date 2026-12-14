(ns example.gateways
  (:require [examples.datom-live.desk :as desk] [ec.io.api.gateway :as gate]
            [ec.io.api :as api] [ec.io.api.access :as access] [ec.io.api.relationship :as rel]
            [datom :as d] [datom.store-durable :as disk] [datom.dbsp.grouped :as g]
            [datom.replica.attributes :as a] [datom.replica.ballot :as ballot]
            [datom.replica.repair :as repair]))

;; One voter per office and one independent witness. The witness only
;; sees decisions and required edit IDs. Provider grants stay local.
(def group (ballot/group "desk" ["east" "west" "witness"]))
(def phase (ec.sys/env "DATOM_QUERY_PHASE"))
(def office (if (= phase "reopen") "east" phase))
(def scope "tester.dispatch.v1")
(def policy desk/assignments)
(def vm? (= "1" (ec.sys/env "DATOM_GATEWAY_VM")))
(defn path [n] (str (ec.sys/env "DATOM_QUERY_DIR") (if vm? "/gw-" "/") n))
(defn storage [n] (disk/open (path (str office "-" n)) {:layout :paged-ranges}))
(defn open [n schema] (d/connect-with (storage n) schema))
(defn signal! [n] (ec.io.fs/write (path n) "ready"))
(defn ready? [n] (ec.io.fs/exists? (path n)))
(defn wait! [n]
  (loop []
    (when-not (ready? n) (ec.runtime.process/sleep 20) (recur))))

(defn witness! []
  (let [c (open "vote" ballot/schema)
        [status socket] (ec.io.net/listen-unix (path (if vm? "voter.sock" "vote.sock")) :line)]
    (assert (= :ok status))
    (ballot/enroll! c group office)
    (if vm?
      (ec.io.fs/write (path "id") (ballot/endpoint group office "dispatch"))
      (signal! "ready"))
    (loop [] (ballot/serve! c group office "dispatch" socket) (recur))))

(defn now [] (ec.lang.time/system-time :millisecond))
(defn serve! [queue send! expected]
  (let [frame (send! (queue) nil)]
    (assert (= ["snapshot" expected] [(:kind frame) (:edits frame)]))
    (now)))

(defn east! [dir tasks start]
  (desk/assign! tasks "call" "call" "Ada")
  (desk/assign! tasks "visit" "visit" "Lin")
  (let [send-page (repair/serve tasks policy "east" 1)
        key (repair/endpoint policy "east" 1)]
    (gate/assign-through! dir "dispatch" policy scope nil office tasks 1)
    (ec.io.fs/write (path "edits") (send-page [key 0 (:version policy) 8 32768]))
    (let [[_ queue send!] (start)
          read! #(serve! queue send! [[2 1] [1 1]])]
      (read!)
      (signal! "active")
      (loop [n 1]
        (if (ready? "warm")
          (let [last-at (read!) pending (queue)]
            (ec.io.fs/write (path "last") (str last-at))
            (signal! "queued")
            (wait! "switched")
            (let [late (send! pending nil)]
              (assert (= ["clear" []] [(:kind late) (:edits late)])))
            (println "East served" (inc n) "snapshots and withheld its delayed result.")
            (signal! "fenced")
            (ec.runtime.process/sleep 180000))
          (do (read!) (ec.runtime.process/sleep 20) (recur (inc n))))))))

(defn west! [dir tasks ledger host start]
  (let [old (gate/current! dir "dispatch" policy scope)
        _ (desk/assign! tasks "mail" "mail" "Ada")
        move #(gate/assign-through! dir "dispatch" policy scope old office tasks 1)]
    ;; Reject the new owner until it has the assignments East served.
    (assert (= :behind (try (move) (catch e (:kind (ex-data e))))))
    (let [fetch (fn [_] (ec.io.fs/read (path "edits")))]
      (assert (zero? (:pending (repair/round! tasks policy (fn [_ _] fetch) "east" 1 8 32768)))))
    ;; Warm the approved private cache before requesting ownership.
    (let [graph (rel/graph host desk/people desk/stages)]
      (assert (= 2 (count (:rows (rel/run-graph! ledger host graph nil 4 {}))))))
    (signal! "warm")
    (wait! "queued")
    (when (= "1" (ec.sys/env "DATOM_GATEWAY_FAIL")) (wait! "down"))
    (let [decision (move)
          [_ queue send!] (start)
          read! #(serve! queue send! [[2 1] [1 2]])
          first-response (read!)]
      ;; Only compare clocks inside a single operating system.
      (when-not vm?
        (let [gap (- first-response (parse-long (ec.io.fs/read (path "last"))))]
          (assert (<= 0 gap 30000))
          (println "Handoff gap in ms" gap)))
      (signal! "switched")
      (loop []
        (when-not (ready? "down") (read!) (ec.runtime.process/sleep 20) (recur)))
      (desk/assign! tasks "move" "visit" "Ada")
      (serve! queue send! [[2 0] [1 3]])
      (assert (= 4 @desk/calls))
      (println "West served the offline assignment and a new write.")
      (let [pending (queue)
            protected (gate/current! dir "dispatch" policy scope)]
        (assert (= 3 (get-in decision [:through :high])))
        (assert (= 4 (get-in protected [:through :high])))
        (assert (= (:tenure decision) (:tenure protected)))
        (assert (= (inc (:revision decision)) (:revision protected)))
        (println "Protected all four edits without rotating the client channel.")
        (gate/withdraw! dir "dispatch" policy scope protected)
        (assert (= "clear" (:kind (send! pending nil))))
        (assert (= :revoked (:status (desk/decide! ledger host desk/calendar :revoke))))))))

(defn gateway! []
  (let [voter (open "vote" ballot/schema) tasks (open "tasks" repair/schema)
        ledger (access/open-ledger (storage "ledger"))
        facts (open "private" a/schema) view (open "view" g/schema)]
    (try
      (when-not (= phase "reopen") (ballot/enroll! voter group office))
      (let [witness (ballot/remote group "witness" "dispatch" (path (if vm? "peer.sock" "vote.sock")))
            dir (ballot/directory group [(ballot/local voter office) witness])
            resolve (gate/resolver dir "dispatch" policy scope office tasks)
            host (desk/bind-host ledger)
            start #(desk/authorized ledger host tasks (partial desk/project! facts view) resolve)]
        (if (= phase "reopen")
          (do
            ;; East never received the provider revocation. Its ledger alone
            ;; would still admit this calendar.
            (assert (= :allowed (:status (access/current (d/db ledger) (access/prepare host desk/calendar)))))
            (assert (= 4 (:revision (gate/current! dir "dispatch" policy scope))))
            (assert (nil? (resolve)))
            (assert (= :refused (try (start) :opened (catch e :refused))))
            (assert (zero? @desk/calls))
            (println "Reopened East refused its stale local grant."))
          (do
            (desk/approve! ledger host)
            (if (= office "east") (east! dir tasks start) (west! dir tasks ledger host start)))))
      (finally (doseq [c [voter tasks ledger facts view]] (d/close! c))))))

(cond
  (= phase "witness") (witness!)
  phase (with-redefs [api/read-scope (fn [service & _] {:scope (str "mock-" service)})
                      api/call desk/reply] (gateway!) (when vm? (signal! (str phase "-done"))))
  :else (let [[output code] (ec.sys/cmd "python3" ["-B" "examples/datom-live/gateways.py"])]
          (println output)
          (when-not (zero? code) (throw (ex-info "Gateway rehearsal failed" {:exit code})))))
