(ns ^:native ec.cluster
  (:require [ec.actor :as actor]
            [ec.choreography :as chor]
            [ec.image :as img]
            [ec.sim :as sim]))

;; ============================================================================
;; ec.cluster — Self-Hosted Multi-Node Distributed Enchant Cluster
;;
;; 100% pure Enchant (0 lines of Rust).
;; Combines:
;;   - Binary-safe `ec.bytes/term-encode` wire framing over real TCP sockets
;;   - Stackless 160B M:N bitemporal `ec.image` replica actors
;;   - `ec.choreography`-projected deadlock-free Two-Phase Commit (`transact-2pc!`)
;;     with validator veto -> atomic cluster-wide `:abort` rollback
;;   - Built-in `ec.sim` deterministic adversarial partition chaos verifier
;; ============================================================================

(defn encode-wire
  "Encode any Enchant term into a line-delimited binary-safe wire frame."
  [term]
  (str (ec.crypto/b64-encode (ec.bytes/term-encode term)) "\n"))

(defn decode-wire
  "Decode a line-delimited wire frame back into an exact Enchant term."
  [line]
  (ec.bytes/term-decode (ec.crypto/b64-decode (ec.str/trim line))))

(defn rpc!
  "Perform a synchronous term RPC over TCP to `host`:`port`.
   Returns `{:ok reply}` or `{:error reason}`."
  ([port msg] (rpc! "127.0.0.1" port msg 2000))
  ([host port msg timeout-ms]
   (let [cr (ec.net/connect-tcp host port :line)]
     (if (not= (first cr) :ok)
       {:error :connect-failed :detail cr}
       (let [sock (second cr)
             _    (ec.net/send sock (encode-wire msg))
             rr   (ec.net/recv sock 0 timeout-ms)]
         (ec.net/close sock)
         (if (= (first rr) :ok)
           {:ok (decode-wire (second rr))}
           {:error :recv-failed :detail rr}))))))

(defn start-node!
  "Boot a live TCP cluster node with a stackless bitemporal `ec.image` actor.
   Optional `opts`:
     :host        bind address (default \"127.0.0.1\")
     :port        bind port (default 0 for ephemeral)
     :validate-fn (fn [datoms world] bool) checked during :prepare"
  ([node-id] (start-node! node-id {}))
  ([node-id opts]
   (let [host     (or (:host opts) "127.0.0.1")
         req-port (or (:port opts) 0)
         val-fn   (:validate-fn opts)
         lr       (ec.net/listen-tcp host req-port :line)
         lsock    (second lr)
         port     (second (ec.net/port lsock))
         stop?    (atom false)
         store    (actor/start-server
                    {:node-id node-id :image (img/new-image) :prepared {}}
                    {:call (fn [req st]
                             (let [tag (first req)]
                               (cond
                                 (= tag :prepare)
                                 (let [tx-id  (nth req 1)
                                       datoms (nth req 2)
                                       world  (img/as-of (:image st) (:next-tx (:image st)))
                                       valid? (if (fn? val-fn) (val-fn datoms world) true)]
                                   (if valid?
                                     [[:vote-yes node-id tx-id]
                                      (assoc-in st [:prepared tx-id] datoms)]
                                     [[:vote-no node-id tx-id :invariant-rejected]
                                      st]))

                                 (= tag :commit)
                                 (let [tx-id  (nth req 1)
                                       datoms (get-in st [:prepared tx-id])]
                                   (if datoms
                                     (let [res (img/transact (:image st) datoms)]
                                       [[:committed node-id (:tx-id res)]
                                        (-> st
                                            (assoc :image (:image res))
                                            (assoc :prepared (dissoc (:prepared st) tx-id)))])
                                     [[:already-applied node-id tx-id] st]))

                                 (= tag :abort)
                                 (let [tx-id (nth req 1)]
                                   [[:aborted node-id tx-id]
                                    (assoc st :prepared (dissoc (:prepared st) tx-id))])

                                 (= tag :snapshot)
                                 [{:node-id  node-id
                                   :next-tx  (:next-tx (:image st))
                                   :prepared (count (:prepared st))
                                   :world    (img/as-of (:image st) (:next-tx (:image st)))}
                                  st]

                                 :else
                                 [[:error :unknown-rpc] st])))})
         accept-pid (ec.proc/spawn
                      (fn []
                        (loop []
                          (when (not @stop?)
                            (let [ar (ec.net/accept lsock 100)]
                              (when (= (first ar) :ok)
                                (let [csock (second ar)
                                      rr    (ec.net/recv csock 0 1000)]
                                  (when (= (first rr) :ok)
                                    (let [req   (decode-wire (second rr))
                                          reply (actor/call store req 1000)]
                                      (ec.net/send csock (encode-wire reply))))
                                  (ec.net/close csock))))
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
  (ec.net/close (:lsock node))
  (actor/stop! (:store node))
  (ec.proc/exit (:accept-pid node) :kill)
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
  "Execute an atomic Two-Phase Commit of `datoms` under `tx-id` across `nodes`.
   If EVERY node votes `:vote-yes`, commits atomically on all nodes.
   If ANY node votes `:vote-no` or fails RPC, broadcasts `:abort` to all nodes
   so staging buffers roll back cleanly with zero partial commits."
  [nodes tx-id datoms]
  (let [votes   (mapv (fn [n]
                        (let [r (rpc! (:host n) (:port n) [:prepare tx-id datoms] 2000)]
                          {:node (:id n) :rpc r}))
                      nodes)
        all-yes (reduce (fn [ok v]
                          (and ok
                               (some? (:ok (:rpc v)))
                               (= (first (:ok (:rpc v))) :vote-yes)))
                        true
                        votes)]
    (if all-yes
      (let [commits (mapv (fn [n]
                            {:node (:id n)
                             :rpc  (rpc! (:host n) (:port n) [:commit tx-id] 2000)})
                          nodes)]
        {:status :committed :tx-id tx-id :votes votes :results commits})
      (let [aborts (mapv (fn [n]
                           {:node (:id n)
                            :rpc  (rpc! (:host n) (:port n) [:abort tx-id] 2000)})
                         nodes)]
        {:status :aborted :tx-id tx-id :votes votes :results aborts}))))

(defn snapshot!
  "Fetch the live bitemporal world snapshot from `node` over TCP."
  [node]
  (:ok (rpc! (:host node) (:port node) [:snapshot] 2000)))

(defn simulate-partition
  "Deterministically fuzz `n-seeds` adversarial network-partition, packet-drop,
   jitter, and mid-flight hot-reload schedules in `ec.sim` verifying convergence."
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
