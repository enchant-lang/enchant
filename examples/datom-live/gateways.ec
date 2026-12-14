(ns example.gateways
  (:require [examples.datom-live.desk :as desk] [integrations.sync.ownership :as gate]
            [bl.json :as json] [integrations.sync.disclosure :as public] [ec.system.cluster :as wire]
            [gateway.client :as api] [integrations.preview :as access] [integrations.sync.planner :as rel]
            [datom :as d] [datom.store.durable :as disk] [datom.change.dbsp.grouped :as g]
            [datom.replica.attributes :as a] [datom.replica.ballot :as ballot]
            [datom.replica.repair :as repair] [datom.replica.routing :as route]
            [datom.replica.exchange :as exchange] [ec.system.concurrent.actor :as actor]))

;; One voter per office and one independent witness. The witness only
;; sees decisions and history digests. Provider grants stay local.
(def group (ballot/gateway-group "desk" ["east" "west" "witness"]))
(def phase (ec.sys/env "DATOM_QUERY_PHASE"))
(def restarting? (contains? #{"reopen" "isolated"} phase))
(def office (if restarting? "east" phase))
(def scope "tester.dispatch.v1")
(def policy desk/assignments)
(def fault (ec.sys/env "DATOM_GATEWAY_FAIL"))
(def control? (= "1" (ec.sys/env "DATOM_GATEWAY_CONTROL")))
(def recover-grant? (= "recover-grant" fault))
(def approved? (= "approved" fault))
(def revoke? (or recover-grant? (= "revoke" fault)))
(def slow? (= "slow" fault))
(def moved? (or approved? slow? revoke? (= "move" fault)))
(def crash? (or moved? (= "1" fault)))
(def stalled? (= "stall" fault))
(def vm? (= "1" (ec.sys/env "DATOM_GATEWAY_VM")))
(defn path [n] (str (ec.sys/env "DATOM_QUERY_DIR") (if vm? "/gw-" "/") n))
(defn storage [n] (disk/open (path (str office "-" n)) {:layout :paged-ranges}))
(defn open [n schema] (d/connect-with (storage n) schema))
(defn signal! [n] (ec.io.files/write (path n) "ready"))
(defn ready? [n] (ec.io.files/exists? (path n)))
(defn wait! [n]
  (loop []
    (when-not (ready? n) (ec.system.process/sleep 20) (recur))))

(defn witness! []
  (let [c (open "vote" ballot/schema)
        [status socket] (ec.io.net/listen-unix (path (if vm? "voter.sock" "vote.sock")) :line)]
    (assert (= :ok status))
    (ballot/enroll! c group office)
    (if vm?
      (ec.io.files/write (path "id") (ballot/endpoint group office "dispatch"))
      (signal! "ready"))
    (loop [] (ballot/serve! c group office "dispatch" socket) (recur))))

(defn now [] (ec.core.time/system-time :millisecond))
(defn count-id [name]
  (a/digest [:counts.v1 (:id group) "dispatch" (:version policy) scope name]))
(defn request [name] (str (count-id name) "/snapshot\n"))
;; A warm standby can queue connections before it wins a vote. It
;; can prepare counts privately. Only the chosen owner may release them.
;; Each accepted request gets one full replacement on its own socket.
(defn with-reader! [run]
  (let [file (path (str office ".sock"))
          [ok server] (ec.io.net/listen-unix file :line)
          publish! (fn [release]
                     (let [[status socket] (ec.io.net/accept server)]
                       (assert (= :ok status))
                       (try
                         (let [[status raw] (ec.io.net/recv socket 0 5000)]
                           (assert (= :ok status))
                           (assert (= (request office) (if (string? raw) raw (ec.str/from-unicode raw)))))
                         ;; On a planned drain stop admitting East connections
                         ;; before returning its final authorized snapshot.
                         (when (and (= office "east") (not crash?))
                           (ec.io.files/rm-rf file))
                         (let [frame (release)]
                           (assert (= :ok (ec.io.net/send socket (wire/encode-wire frame))))
                           frame)
                         (finally (ec.io.net/close socket)))))]
      (assert (= :ok ok))
      (when vm? (ec.io.files/write (path "count-id") (count-id office)))
      (try (run publish!)
        (finally (ec.io.net/close server)))))

(defn browser! []
  (when (= "1" (ec.sys/env "DATOM_BROWSER_TEST"))
    (let [[ok listener] (ec.io.net/listen-unix (path "browser.sock") :line)]
      (assert (= :ok ok))
      (try
        (let [[status socket] (ec.io.net/accept listener)]
          (assert (= :ok status))
          socket)
        (finally (ec.io.net/close listener))))))

(defn confirmed-exit? []
  ;; Wait briefly for the local supervisor to reap this exact process.
  ;; This evidence permits a fresh read only. It grants no ownership.
  (let [limit (+ (ec.core.time/monotonic-time :millisecond) 100)]
    (loop []
      (cond
        (ready? "down") true
        (>= (ec.core.time/monotonic-time :millisecond) limit) false
        :else (do (ec.system.process/sleep 2) (recur))))))

(defn reader! []
  (let [browser (browser!)
        _ (when vm? (signal! "browser-ready") (wait! "go"))
        received (atom []) interrupted (atom false) overlap (atom false)
        fetch (fn [name]
                (let [[status socket] (ec.io.net/connect-unix (path (str name ".sock")) :line)]
                  (if (not= :ok status) :offline
                    (try
                      (assert (= :ok (ec.io.net/send socket (request name))))
                      (let [prior (count @received)
                            [ok raw] (ec.io.net/recv socket 0 (if (or vm? recover-grant? approved?) 12000 5000))]
                        (if (not= :ok ok)
                          (do (assert (and crash? (= name "east") (= 1 prior)))
                              (reset! interrupted true)
                              (when (and (= :error ok) (= :closed raw))
                                (when (or moved? (confirmed-exit?)) :offline)))
                          (let [frame (wire/decode-wire (if (string? raw) raw (ec.str/from-unicode raw)))]
                            (when (and moved? (= name "west") (= 1 prior) (not @interrupted))
                              (reset! overlap true))
                            (swap! received conj [name (:kind frame)])
                            (when (map? frame) frame))))
                      (finally (ec.io.net/close socket))))))
        ;; Only this dedicated West endpoint is fenced to succeed East.
        east (partial fetch "east")
        west (partial fetch "west")
        poll (if moved?
               (public/successor-reader #{1 2} east
                 (fn [] (if (empty? @received) :offline (west))) 500 12000)
               (public/count-reader #{1 2} [east west]))
        west-kind (if revoke? "clear" "snapshot")
        expected (if revoke? [[[2 1] [1 1]] [] [] []]
                            [[[2 1] [1 1]] [[2 1] [1 2]] [[2 0] [1 3]] []])]
    (loop [i 0 seen 0 last-at nil]
      (let [frame (poll) n (count @received) at (now)]
        (assert (= (inc i) (:position frame)))
        ;; Wait for the worker's IndexedDB transaction before polling again.
        (when browser
          (assert (= :ok (ec.io.net/send browser (str (json/encode [frame (= n 4)]) "\n"))))
          (let [[ok raw] (ec.io.net/recv browser 0 15000)]
            (assert (= :ok ok))
            (assert (= (str (inc i) "\n") (if (string? raw) raw (ec.str/from-unicode raw))))))

        (if (= n seen)
          (assert (= ["clear" []] [(:kind frame) (:edits frame)]))
          (do
            (assert (= (nth expected seen) (:edits frame)))
            (when (= n 2)
              (when vm?
                (ec.io.files/write (path "reader-route") (if @overlap "overlap" "closed"))
                (ec.io.files/write (path "reader-ms") (str (- at last-at))))
              (println "Reader resumed on West after ms" (- at last-at)))))
        (if (= n 4)
          (do
            (assert (= [["east" "snapshot"] ["west" west-kind] ["west" west-kind] ["west" "clear"]]
                       @received))
            (when browser (ec.io.net/close browser))
            (assert (= crash? (or @interrupted @overlap)))
            (assert (= (if (and (= "1" fault) (= "1" (ec.sys/env "DATOM_GATEWAY_UNCONFIRMED"))) 5 4)
                       (inc i)))
            (when @overlap (println "West answered before East closed."))
            (when (or @interrupted @overlap) (println "Recovered from an interrupted East request."))
            (println (if revoke? "Calendar revoked. Reader cleared and stayed empty in"
                                  "One reader applied three snapshots and withdrawal in") (inc i) "polls."))
          (do (ec.system.process/sleep 25) (recur (inc i) n (if (= n seen) last-at at))))))))

(defn serve! [transport queue send! expected]
  (let [frame (transport #(send! (queue) nil))]
    (assert (= (if (= :clear expected) ["clear" []] ["snapshot" expected])
               [(:kind frame) (:edits frame)]))
    (now)))

;; The gateway handoff uses a separate channel for the receiving store's
;; coverage reply. Only acknowledge this cut after West confirms it.
(defn confirm! [tasks]
  (let [out (open "out" route/schema)
        local (assoc (route/local tasks policy "east" "east") :repair-source ["east" 1])
        peer (route/remote-copy "west" "west" 1 (exchange/page-client (path "proof.sock")))
        client (route/client out policy "transfer" (fn [] {:epoch 1 :nodes [local peer]}) 2)]
    (try
      (let [proof (route/confirm-through! client "east" 1 (a/snapshot! tasks policy))]
        (assert (= 2 (:copies proof)))
        (println "West confirmed the East history in a different order."))
      (finally (d/close! out)))))

(defn confirm-west! [tasks]
  (let [via ["east" 1] receiver ["west" 1]
        [status socket] (ec.io.net/listen-unix (path (if vm? "receive.sock" "proof.sock")) :line)]
    (assert (= :ok status))
    (try
      (ec.io.files/write (path "coverage") (repair/coverage-endpoint policy via receiver))
      (signal! "warm")
      (let [serve (repair/serve-coverage tasks policy via receiver)]
        (assert (= :sent (exchange/serve-page! serve socket))))
      (finally (ec.io.net/close socket)))))

;; Use the same authenticated repair route for catch-up and monitoring.
;; The controller can kill the owner only after a real post-warm poll.
(defn watch-source! [send-page listener]
  (let [reply (if slow? (fn [args] (ec.system.process/sleep 330) (send-page args)) send-page)]
    ;; The short poll may already have timed out while East was busy.
    (loop []
      (when-not (= :sent (exchange/serve-page! reply listener)) (recur)))
    (signal! "queued")
    (loop [] (exchange/serve-page! reply listener) (recur))))

(defn east! [dir tasks ledger host start publish!]
  (desk/assign! tasks "call" "call" "Ada")
  (desk/assign! tasks "visit" "visit" "Lin")
  (let [send-page (repair/serve tasks policy "east" 1)
        key (repair/endpoint policy "east" 1)
        [status listener] (ec.io.net/listen-unix (path (if vm? "source.sock" "repair.sock")) :line)]
    (assert (= :ok status))
    (gate/assign-through! dir "dispatch" policy scope nil office tasks 1)
    (when approved?
      (assert (= 2 (:revision (gate/approve-stream! dir "dispatch" policy scope ledger host (desk/reads))))))
    (when recover-grant?
      (gate/bind-grants! dir "dispatch" policy scope ledger host (desk/reads))
      (let [source (gate/grant-source dir "dispatch" policy scope ledger)
            [ok socket] (ec.io.net/listen-unix (path "grant.sock") :line)]
        (assert (= :ok ok))
        ;; This endpoint disappears with East. Both offices use it.
        (Task/async (fn [] (loop [] (exchange/serve-page! source socket) (recur))))))
    (ec.io.files/write (path "source-id") key)
    (let [box (start) queue #((:stage! box) 4 {}) send! (:deliver! box)
          read! #(serve! (fn [release] (release)) queue send! [[2 1] [1 1]])]
      (read!)
      (signal! "active")
      (assert (= :sent (exchange/serve-page! send-page listener)))
      (loop [n 1]
        (if (ready? "warm")
          (let [_ (confirm! tasks)
                ;; One preparation, two independent authorization checks.
                pair (when-not control? ((:stage-readers! box) 4 {} 2))
                last-at (serve! publish! (if pair #(first pair) queue) send! [[2 1] [1 1]])
                pending (if pair (second pair) (queue))]
            (ec.io.files/write (path "last") (str last-at))
            ;; East will die after syncing the local decision and before
            ;; it can reach the witness. West has an independent ledger.
            (when recover-grant?
              (a/check (= :revoked (:status (desk/decide! ledger host desk/calendar :revoke)))
                       :revocation-not-recorded))
            (cond
              ;; Monitor repair while the reader awaits a pending ticket.
              crash? (publish! #(watch-source! send-page listener))
              ;; Leave repair connections queued after one successful
              ;; poll. East still has a local grant and a live witness.
              stalled? (assert (= :sent (exchange/serve-page! send-page listener)))
              :else (do (ec.io.net/close listener) (signal! "queued")))
            (wait! "switched")
            (when stalled?
              (let [state (gate/current! dir "dispatch" policy scope)]
                (assert (= "west" (:owner state)))
                (assert (= 2 (:revision state))))
              (ec.io.net/close listener)
              (println "East still reached the witness and observed West as owner."))
            (let [late (send! pending nil)]
              (assert (= ["clear" []] [(:kind late) (:edits late)])))
            (println "East served" (inc n) "snapshots and withheld its delayed result.")
            (signal! "fenced")
            (ec.system.process/sleep 180000))
          (do (read!) (ec.system.process/sleep 20) (recur (inc n))))))))

(defn clock-ms [] (ec.core.time/monotonic-time :millisecond))

(defn wait-for-withdrawal! [dir decision]
  ;; East stays offline through both replies. Its recovered ledger
  ;; must now retire the stream while West has a prepared third ticket.
  (signal! "answered")
  (loop [deadline (+ (clock-ms) 10000)]
    (let [state (gate/current! dir "dispatch" policy scope)]
      (if (= state decision)
        (do (a/check (< (clock-ms) deadline) :recovery-timeout)
            (ec.system.process/sleep 50) (recur deadline))
        (assert (= (assoc decision :owner nil :revision (inc (:revision decision))) state))))))

(defn west! [dir tasks ledger host start prepare! publish! old]
  (let [_ (desk/assign! tasks "mail" "mail" "Ada")
        fetch (exchange/page-client (path "repair.sock") (if vm? 1500 15000))
        missed-at (atom nil)
        detected-at (atom nil)
        ;; A short miss must be followed by a full-budget repair round.
        ;; The second relay avoids queuing behind an abandoned TLS exchange.
        quick (cond vm? (exchange/page-client (path "probe.sock") 500)
                    (or slow? stalled?) (exchange/page-client (path "repair.sock") 200)
                    :else fetch)
        full (if (or slow? stalled?) (exchange/page-client (path "repair.sock") 1000) fetch)
        recovered (atom 0)
        sync! (fn [client] (repair/round! tasks policy (fn [_ _] client) "east" 1 8 32768))
        probe (fn [client]
                (let [started (clock-ms)]
                  (try
                    (sync! client)
                    (reset! missed-at nil)
                    :alive
                    (catch e
                      (when-not (= :exchange-failed (:kind (ex-data e))) (throw e))
                      (when-not @missed-at (reset! missed-at started))
                      (reset! detected-at (clock-ms))
                      :unreachable))))
        confirm (fn []
                  (let [status (probe full)]
                    (when (and slow? (= :alive status) (= 2 (swap! recovered inc)))
                      (assert (= old (gate/current! dir "dispatch" policy scope)))
                      (println "Two short timeouts confirmed healthy. East still owns the stream.")
                      (signal! "confirmed"))
                    status))
        step! (gate/standby dir "dispatch" policy scope old office tasks 1 nil #(probe quick) 2 confirm)
        move #(gate/assign-through! dir "dispatch" policy scope old office tasks 1)]
    ;; Reject the new owner until it has the assignments East served.
    (assert (= :behind (try (move) (catch e (:kind (ex-data e))))))
    (assert (zero? (:pending (sync! fetch))))
    ;; The control primes only the provider cache. The standby also
    ;; prepares the private join. Neither path can issue a ticket yet.
    (let [activate (if control?
                     (let [graph (rel/graph host desk/people desk/stages)]
                       (assert (= 2 (count (:rows (rel/run-graph! ledger host graph nil 4 {})))))
                       start)
                     (prepare!))
          _ (confirm-west! tasks)
          ;; Start the short stall budget only after a good poll.
          _ (when stalled? (sync! fetch))
          decision (if (or crash? stalled?)
                     (loop []
                       (if-let [chosen (step!)]
                         chosen
                         (do (ec.system.process/sleep 50) (recur))))
                     (do (wait! "queued") (move)))
          voted-at (clock-ms)
          _ (when slow? (assert (<= 2 @recovered)))
          ;; Keep the second poll outstanding beyond the shorter display deadline.
          _ (when (= "1" (ec.sys/env "DATOM_GATEWAY_EXPIRY")) (ec.system.process/sleep 1600))
          box (activate) queue #((:stage! box) 4 {}) send! (:deliver! box)
          ;; Revoke after activation while the prepared result is still queued.
          _ (when revoke?
              (assert (and (:ticket box) (= 4 @desk/calls)))
              (if recover-grant?
                (assert (= :allowed (:status (access/current (d/db ledger) (access/prepare host desk/calendar)))))
                (do (assert (= :revoked (:status (desk/decide! ledger host desk/calendar :revoke))))
                    (assert (= decision (gate/current! dir "dispatch" policy scope))))))
          read! #(serve! (fn [release] (release)) queue send! [[2 1] [1 2]])
          first-response (serve! publish! (if control? queue #(:ticket box)) send! (if revoke? :clear [[2 1] [1 2]]))
          delivery (- (clock-ms) voted-at)]
      (println "West first delivery after vote in ms" delivery (if control? :control :prepared))
      (when (or crash? stalled?)
        ;; The start of the first failed round is observable on West.
        ;; It need not coincide with the instant East lost power.
        (let [detection (- @detected-at @missed-at)
              promotion (- voted-at @detected-at)]
          (println "West promoted by quorum. Detection, vote and first response in ms"
                   detection promotion delivery)
          (when vm?
            (ec.io.files/write (path "recovery-ms") (str detection " " promotion " " delivery)))))
      ;; Only compare clocks inside a single operating system.
      (when-not vm?
        (let [gap (- first-response (parse-long (ec.io.files/read (path "last"))))]
          (assert (<= 0 gap 30000))
          (println "Handoff gap in ms" gap)))
      (signal! "switched")
      (when-not crash?
        (loop []
          (when-not (ready? "down") (read!) (ec.system.process/sleep 20) (recur))))
      (desk/assign! tasks "move" "visit" "Ada")
      (serve! publish! queue send! (if revoke? :clear [[2 0] [1 3]]))
      (assert (= 4 @desk/calls))
      (println (if revoke? "West accepted a new write without releasing counts."
                           "West served the offline assignment and a new write."))
      (let [pending (queue)
            protected (gate/current! dir "dispatch" policy scope)]
        (assert (= 3 (get-in decision [:through :high])))
        (assert (= 4 (:high (a/head (a/snapshot! tasks policy) policy))))
        (assert (= (:tenure decision) (:tenure protected)))
        (assert (= (inc (:revision decision)) (:revision protected)))
        (assert (= 4 (get-in protected [:through :high])))
        (assert (= "west" (:owner protected)))
        (when approved?
          (assert (= (:approval old) (:approval decision) (:approval protected)))
          (assert (string? (:approval protected)))
          (println "East is down. West served both answers under the original majority approval."))
        (when recover-grant?
          (println "East is down. West protected four edits and withheld both answers."))
        ;; In the VM rehearsal West closes while East is still powered off.
        ;; The process rehearsal restarts East to race a pending delivery.
        (if (or recover-grant? (and approved? (not vm?)))
          (wait-for-withdrawal! dir protected)
          (do (println "Protected all four edits without rotating the client channel.")
              (gate/withdraw! dir "dispatch" policy scope protected)))
        (assert (= "clear" (:kind (publish! #(send! pending nil)))))
        (when-not revoke?
          (assert (= :revoked (:status (desk/decide! ledger host desk/calendar :revoke)))))))))

(defn resume-owner! [dir ledger]
  ;; Lose the first route on restart. The supervisor must recreate
  ;; only this worker and find pending intent without another command.
  (let [owner (ec.system.process/self) attempts (atom 0)
        route (fn [_ _]
                (when (= 1 (swap! attempts inc)) (throw (ex-info "Worker lost" {})))
                [dir policy])
        observe (fn [rows]
                  (when (= [:revoked] (mapv :status rows))
                    (ec.system.process/send owner :retired)))
        child (gate/revocation-worker :withdraw ledger route 100 observe)
        tree (actor/start-supervisor [child] 2)]
    (try
      (assert (receive :retired true (after 8000 false)))
      (assert (= 1 (:restarts (actor/supervisor-stats tree))))
      (finally (assert (= :normal (actor/shutdown! tree 2000)))))))

(defn recover-approval! [dir ledger host plan status]
  (let [route (fn [_ _] [dir policy])
        expected (:expected (access/view (d/db ledger) plan))]
    (cond
      (= phase "isolated")
      (let [alone (assoc dir :peers [(first (:peers dir))])]
        (assert (= :allowed status))
        (assert (= :withdrawal-required (:error (desk/decide! ledger host desk/calendar :revoke))))
        (assert (= :no-quorum
                   (try (gate/revoke! ledger plan expected (fn [_ _] [alone policy]))
                        (catch e (:kind (ex-data e))))))
        (assert (= :revoking (:status (access/current (d/db ledger) plan))))
        (signal! "intent")
        (loop [] (ec.system.process/sleep 100) (recur)))
      vm?
      (do (assert (= :allowed status))
          (assert (= :revoked (:status (gate/revoke! ledger plan expected route)))))
      :else
      (do (assert (= :revoking status))
          (resume-owner! dir ledger)
          (assert (= :revoked (:status (access/current (d/db ledger) plan))))
          (println "East recovered the pending revocation after a second process kill and a worker restart.")))
    (assert (empty? (access/pending-revocations (d/db ledger))))
    (assert (= 5 (:revision (gate/current! dir "dispatch" policy scope))))
    (println "East confirmed majority withdrawal before acknowledging revocation.")))

(defn gateway! []
  (let [voter (open "vote" ballot/schema) tasks (open "tasks" repair/schema)
        ledger (access/open-ledger (storage "ledger"))
        facts (open "private" a/schema) view (open "view" g/schema)]
    (try
      (when-not restarting? (ballot/enroll! voter group office))
      (let [witness (ballot/remote group "witness" "dispatch" (path (if vm? "peer.sock" "vote.sock")))
            dir (cond-> (ballot/directory group [(ballot/local voter office) witness])
                  approved? gate/approved-directory)
            old (when (= office "west") (gate/current! dir "dispatch" policy scope))
            resolve (if (= office "west")
                      (gate/successor-resolver dir "dispatch" policy scope office tasks nil old)
                      (gate/resolver dir "dispatch" policy scope office tasks))
            host (desk/bind-host ledger)
            authority (if recover-grant?
                        (gate/require-grants dir "dispatch" policy scope resolve
                          (exchange/page-client (path "grant.sock") 1000) 1000)
                        resolve)
            channel (partial desk/workload ledger host tasks (partial desk/project! facts view) authority)
            start #(channel false)]
        (if restarting?
          (do
            (let [plan (access/prepare host desk/calendar)
                  status (:status (access/current (d/db ledger) plan))]
              (cond
                approved? (recover-approval! dir ledger host plan status)
                recover-grant?
                (do (assert (= :revoked status))
                    (let [closed (gate/watch-grants! dir "dispatch" policy scope ledger 100)]
                      (assert (= 4 (:revision closed)))
                      (println "Reopened East recovered Calendar revocation and closed the stream.")))
                :else (do (assert (= :allowed status))
                    (assert (= 4 (:revision (gate/current! dir "dispatch" policy scope)))))))
            (assert (nil? (resolve)))
            (assert (= :refused (try (start) :opened (catch e :refused))))
            (assert (zero? @desk/calls))
            (when-not (or recover-grant? approved?) (println "Reopened East refused its stale local grant.")))
          (do
            (desk/approve! ledger host)
            (with-reader! (fn [publish!]
              (if (= office "east") (east! dir tasks ledger host start publish!)
                  (west! dir tasks ledger host start #(channel true) publish! old)))))))
      (finally (doseq [c [voter tasks ledger facts view]] (d/close! c))))))

(cond
  (= phase "reader") (do (reader!) (when vm? (signal! "reader-done")))
  (= phase "witness") (witness!)
  phase (with-redefs [api/read-scope (fn [service & _] {:scope (str "mock-" service)})
                      api/call desk/reply] (gateway!) (when vm? (signal! (str phase "-done"))))
  :else (let [[output code] (ec.sys/cmd "python3" ["-B" "examples/datom-live/gateways.py"])]
          (println output)
          (when-not (zero? code) (throw (ex-info "Gateway rehearsal failed" {:exit code})))))
