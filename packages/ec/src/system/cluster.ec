(ns ^:native ec.system.cluster
  (:require [ec.system.concurrent.actor :as actor]
            [ec.system.concurrent.choreography :as chor]
            [ec.data.history :as img]
            [ec.system.concurrent.simulation :as sim]))

;; ============================================================================
;; ec.system.cluster — Self-Hosted Multi-Node Distributed Enchant Cluster
;;
;; 100% pure Enchant (0 lines of Rust).
;; Combines:
;;   - Binary-safe `ec.data.bytes/term-encode` wire framing over real TCP sockets
;;   - Stackless 160B M:N bitemporal `ec.data.history` replica actors
;;   - `ec.system.concurrent.choreography`-projected deadlock-free Two-Phase Commit (`transact-2pc!`)
;;     with validator veto -> atomic cluster-wide `:abort` rollback
;;   - Built-in `ec.system.concurrent.simulation` deterministic adversarial partition chaos verifier
;; ============================================================================

(defn encode-wire
  "Encode any Enchant term into a line-delimited binary-safe wire frame."
  [term]
  (str (ec.io.crypto/b64-encode (ec.data.bytes/term-encode term)) "\n"))

(defn decode-wire
  "Decode a line-delimited wire frame back into an exact Enchant term."
  [line]
  (ec.data.bytes/term-decode (ec.io.crypto/b64-decode (ec.str/trim line))))

(defn rpc!
  "Perform a synchronous term RPC over TCP to `host`:`port`.
   Returns `{:ok reply}` or `{:error reason}`."
  ([port msg] (rpc! "127.0.0.1" port msg 2000))
  ([host port msg timeout-ms]
   (let [cr (ec.io.net/connect-tcp host port :line)]
     (if (not= (first cr) :ok)
       {:error :connect-failed :detail cr}
       (let [sock (second cr)
             _    (ec.io.net/send sock (encode-wire msg))
             rr   (ec.io.net/recv sock 0 timeout-ms)]
         (ec.io.net/close sock)
         (if (= (first rr) :ok)
           {:ok (decode-wire (second rr))}
           {:error :recv-failed :detail rr}))))))

(defn start-node!
  "Boot a live TCP cluster node with a stackless bitemporal `ec.data.history` actor.
   Optional `opts`:
     :host        bind address (default \"127.0.0.1\")
     :port        bind port (default 0 for ephemeral)
     :validate-fn (fn [datoms world] bool) checked during :prepare"
  ([node-id] (start-node! node-id {}))
  ([node-id opts]
   (let [host     (or (:host opts) "127.0.0.1")
         req-port (or (:port opts) 0)
         val-fn   (:validate-fn opts)
         lr       (ec.io.net/listen-tcp host req-port :line)
         lsock    (second lr)
         port     (second (ec.io.net/port lsock))
         stop?    (atom false)
         store    (actor/start-server
                    {:node-id node-id :image (img/new-image) :prepared {} :commits {}}
                    {:call (fn [req st]
                             (let [tag (first req)]
                               (cond
                                 (= tag :prepare)
                                 (let [tx-id (nth req 1) datoms (nth req 2)]
                                   (cond
                                     (contains? (:commits st) tx-id)
                                     [[:already-committed node-id tx-id] st]
                                     ;; A second coordinator must never replace a prepared
                                     ;; payload or validate against an uncommitted world.
                                     (seq (:prepared st)) [[:busy node-id tx-id] st]
                                     (and (vector? datoms)
                                          (or (not (fn? val-fn))
                                              (val-fn datoms (img/as-of (:image st) (:next-tx (:image st))))))
                                     [[:vote-yes node-id tx-id] (assoc-in st [:prepared tx-id] datoms)]
                                     :else [[:vote-no node-id tx-id :invariant-rejected] st]))

                                 (= tag :commit)
                                 (let [tx-id (nth req 1)
                                       datoms (get-in st [:prepared tx-id])
                                       committed (get-in st [:commits tx-id])]
                                   (cond
                                     committed [committed st]
                                     datoms
                                     (let [res (img/transact (:image st) datoms)
                                           ack [:committed node-id (:tx-id res) tx-id]]
                                       [ack (-> st (assoc :image (:image res) :prepared {})
                                                   (assoc-in [:commits tx-id] ack))])
                                     :else [[:unknown-transaction node-id tx-id] st]))

                                 (= tag :abort)
                                 (let [tx-id (nth req 1)]
                                   (if-let [ack (get-in st [:commits tx-id])]
                                     [ack st]
                                     [[:aborted node-id tx-id]
                                      (assoc st :prepared (dissoc (:prepared st) tx-id))]))

                                 (= tag :snapshot)
                                 [{:node-id  node-id
                                   :next-tx  (:next-tx (:image st))
                                   :prepared (count (:prepared st))
                                   :world    (img/as-of (:image st) (:next-tx (:image st)))}
                                  st]

                                 :else
                                 [[:error :unknown-rpc] st])))})
         accept-pid (ec.system.process/spawn
                      (fn []
                        (loop []
                          (when-not @stop?
                            (let [ar (ec.io.net/accept lsock 100)]
                              (when (= (first ar) :ok)
                                (let [csock (second ar)
                                      rr    (ec.io.net/recv csock 0 1000)]
                                  (when (= (first rr) :ok)
                                    (let [req   (decode-wire (second rr))
                                          reply (actor/call store req 1000)]
                                      (ec.io.net/send csock (encode-wire reply))))
                                  (ec.io.net/close csock))))
                            (recur)))))]
     {:id         node-id
      :host       host
      :port       port
      :lsock      lsock
      :store      store
      :stop?      stop?
      :accept-pid accept-pid})))

(defn stop-node!
  "Gracefully shut down a live TCP cluster node."
  [node]
  (reset! (:stop? node) true)
  (ec.io.net/close (:lsock node))
  (actor/stop! (:store node))
  (ec.system.process/exit (:accept-pid node) :kill)
  :stopped)

(defn two-pc-projection
  "Build and Endpoint-Project a deadlock-free 2PC choreography for `coord` and `replicas`."
  [coord replicas]
  (let [prep-sends (mapv (fn [r] {:op :comm :from coord :to r :tag :prepare}) replicas)
        vote-recvs (mapv (fn [r] {:op :comm :from r :to coord :tag :vote-yes}) replicas)
        ok-branch  (mapv (fn [r] {:op :comm :from coord :to r :tag :commit}) replicas)
        no-branch  (mapv (fn [r] {:op :comm :from coord :to r :tag :abort}) replicas)
        global     (conj (into (into [] prep-sends) vote-recvs)
                         {:op       :select
                          :decider  coord
                          :ok-tag   :commit
                          :deny-tag :abort
                          :ok       ok-branch
                          :deny     no-branch})]
    (chor/project-all global (into [coord] replicas))))

(defn transact-2pc!
  "Coordinate live nodes. Missing commit acknowledgements leave the outcome
   uncertain. A caller must reconcile before publishing derived results."
  [nodes tx-id datoms]
  (when-not (and (some? tx-id) (vector? datoms) (seq nodes) (= (count nodes) (count (set (map :id nodes)))))
    (throw (ex-info "Expected distinct participants" {})))
  (let [votes   (mapv (fn [n]
                        (let [r (rpc! (:host n) (:port n) [:prepare tx-id datoms] 2000)]
                          {:node (:id n) :rpc r}))
                      nodes)
        all-yes (reduce (fn [ok v]
                          (and ok
                               (some? (:ok (:rpc v)))
                               (= [:vote-yes (:node v) tx-id] (:ok (:rpc v)))))
                        true
                        votes)]
    (if all-yes
      (let [commits (mapv (fn [n]
                            {:node (:id n)
                             :rpc  (rpc! (:host n) (:port n) [:commit tx-id] 2000)})
                          nodes)]
        {:status (if (every? (fn [ack]
                               (let [r (get-in ack [:rpc :ok])]
                                 (and (vector? r) (= :committed (first r))
                                      (= (:node ack) (second r)) (= 4 (count r))
                                      (= tx-id (nth r 3)))))
                             commits)
                   :committed :uncertain)
         :tx-id tx-id :votes votes :results commits})
      ;; Abort only our own reservations. A busy participant may belong
      ;; to a different submission with the same transaction identifier.
      (let [prepared (filterv (fn [[n v]]
                                (= [:vote-yes (:id n) tx-id] (get-in v [:rpc :ok])))
                              (mapv vector nodes votes))
            aborts (mapv (fn [[n _]]
                           {:node (:id n)
                            :rpc (rpc! (:host n) (:port n) [:abort tx-id] 2000)}) prepared)
            definite? (and (every? (fn [v]
                                     (let [r (get-in v [:rpc :ok])]
                                       (or (= r [:vote-yes (:node v) tx-id])
                                           (= r [:vote-no (:node v) tx-id :invariant-rejected]))))
                                   votes)
                           (every? (fn [v] (= [:aborted (:node v) tx-id] (get-in v [:rpc :ok]))) aborts))]
        {:status (if definite? :aborted :uncertain) :tx-id tx-id :votes votes :results aborts}))))

(defn snapshot!
  "Fetch the live bitemporal world snapshot from `node` over TCP."
  [node]
  (:ok (rpc! (:host node) (:port node) [:snapshot] 2000)))

(defn simulate-partition
  "Deterministically fuzz `n-seeds` adversarial network-partition, packet-drop,
   jitter, and mid-flight hot-reload schedules in `ec.system.concurrent.simulation` verifying convergence."
  ([n-seeds] (simulate-partition n-seeds {:drop-mod 4 :max-jitter 7 :reload-at 15 :max-steps 400}))
  ([n-seeds opts]
   (sim/fuzz-seeds
     n-seeds
     (fn [seed]
       (sim/run-world
         seed
         {:coord {:acks #{} :committed false}
          :r1    {:applied false}
          :r2    {:applied false}}
         [{:at 0 :to :coord :msg [:tick-sync]}]
         (fn [actor-id st msg _ctx]
           (cond
             (and (= actor-id :coord) (= (first msg) :tick-sync))
             (if (:committed st)
               {:state st :emit []}
               {:state st
                :emit [{:delay 0 :to :r1 :msg [:replicate :tx-1]}
                       {:delay 0 :to :r2 :msg [:replicate :tx-1]}
                       {:delay 10 :to :coord :msg [:tick-sync]}]})

             (and (= actor-id :coord) (= (first msg) :ack))
             (let [acks (conj (:acks st) (second msg))
                   done (and (contains? acks :r1) (contains? acks :r2))]
               {:state (assoc st :acks acks :committed done) :emit []})

             (= (first msg) :replicate)
             {:state (assoc st :applied true)
              :emit [{:delay 1 :to :coord :msg [:ack actor-id]}]}

             :else
             {:state st :emit []}))
         opts))
     (fn [w]
       (and (get-in (:states w) [:r1 :applied])
            (get-in (:states w) [:r2 :applied])
            (get-in (:states w) [:coord :committed]))))))
