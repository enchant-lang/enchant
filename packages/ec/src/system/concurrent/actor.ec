(ns ^:native ec.system.concurrent.actor)

;; ============================================================================
;; ec.system.concurrent.actor — Self-Hosted OTP Behaviors (`start-server`, `call`, `cast`,
;;            `start-supervisor`) on 160-Byte Stackless M:N Fibers
;;
;; Runs thousands of concurrent GenServer-style actors and supervisors on the
;; fixed M:N worker pool (`ec.system.process/spawn-actor`) with ZERO OS threads per actor,
;; preserving full OTP ref-tagged correlation, `:DOWN` monitors, and restarts.
;; ============================================================================

(defn start-server
  "Start a stackless M:N GenServer fiber actor with initial state `init-state`
   and handlers `{:call (fn [req state] [reply next-state])
                   :cast (fn [msg state] next-state)}`."
  [init-state handlers]
  (let [on-call (or (:call handlers) (fn [_ st] [:ok st]))
        on-cast (or (:cast handlers) (fn [_ st] st))]
    (ec.system.process/spawn-actor
      init-state
      (fn [msg state]
        (if (vector? msg)
          (let [tag (first msg)]
            (cond
              (= tag :$call)
              (let [from (nth msg 1)
                    ref  (nth msg 2)
                    req  (nth msg 3)
                    res  (on-call req state)]
                (if (and (vector? res) (= (first res) :stop))
                  (do
                    (ec.system.process/send from [:$reply ref (nth res 2)])
                    [:stop (nth res 1)])
                  (do
                    (ec.system.process/send from [:$reply ref (first res)])
                    [:continue (second res)])))

              (= tag :$cast)
              (let [next (on-cast (nth msg 1) state)]
                (if (and (vector? next) (= (first next) :stop))
                  next
                  [:continue next]))

              (= tag :$stop)
              [:stop (or (nth msg 1) :normal)]

              :else
              [:continue state]))
          [:continue state])))))

(defn call
  "Synchronous request to a server. Retire this reply address on timeout.
   The server may still finish the request. A timeout does not cancel work."
  [server-pid req timeout-ms]
  (let [ref (ec.system.process/make-ref)
        address (ec.system.process/create-alias)]
    (try
      (ec.system.process/send server-pid [:$call address ref req])
      (receive
        [:$reply r val] :when (= r ref) val
        (after timeout-ms (throw (str "ec.system.concurrent.actor/call timeout after " timeout-ms "ms"))))
      (finally
        (ec.system.process/unalias address)
        ;; A reply can arrive between the timeout and alias retirement.
        (receive [:$reply r _] :when (= r ref) nil (after 0 nil))))))

(defn cast
  "Fire-and-forget asynchronous cast to a stackless `start-server` actor."
  [server-pid msg]
  (ec.system.process/send server-pid [:$cast msg])
  :ok)

(defn stop!
  "Gracefully stop a stackless `start-server` actor."
  [server-pid]
  (ec.system.process/send server-pid [:$stop :normal])
  :ok)

(defn periodic
  "Supervisor child for blocking work. Open a fresh tick function on each
   start. Run immediately and then wait interval-ms after each completed
   turn. Tick takes monotonic milliseconds. Bound IO in the transport."
  [id interval-ms open-tick]
  (when-not (and (keyword? id) (int? interval-ms) (<= 1 interval-ms 60000) (fn? open-tick))
    (throw (ex-info "Invalid periodic worker" {:kind :invalid-worker})))
  {:id id
   :start
   (fn []
     (let [owner (ec.system.process/self)]
       (ec.system.process/spawn
         (fn []
           (let [watch (ec.system.process/monitor owner)
                 tick (open-tick)]
             (loop [delay 0]
               (when (and (ec.system.process/alive? owner)
                          (receive
                            [:$stop _] false
                            [:DOWN ref :process _ _] :when (= ref watch) false
                            (after delay true)))
                 (tick (ec.core.time/monotonic-time :millisecond))
                 (recur interval-ms))))))))})

(defn- drain [st reason]
  (if (empty? (:children st))
    [:stop reason]
    (do
      (doseq [child (vals (:children st))] (stop! (:pid child)))
      [:continue (assoc st :stopping reason)])))

(defn- down [st msg boot-child]
  (let [ref (nth msg 1) reason (nth msg 4) id (get-in st [:by-mon ref])]
    (if (nil? id)
      [:continue st]
      (let [remaining (assoc st :children (dissoc (:children st) id)
                                :by-mon (dissoc (:by-mon st) ref))]
        (cond
          (:stopping st) (if (empty? (:children remaining))
                           [:stop (:stopping st)] [:continue remaining])
          (= reason :normal) [:continue remaining]
          (>= (:restarts st) (:max-restarts st)) (drain remaining :max-restarts-exceeded)
          :else
          (let [child (boot-child (get-in st [:children id :spec]))]
            [:continue (-> remaining
                           (update :restarts inc)
                           (assoc-in [:children id] child)
                           (assoc-in [:by-mon (:mon child)] id))]))))))

(defn start-supervisor
  "Self-hosted `:one-for-one` OTP supervisor running on a stackless M:N fiber.
   `child-specs` is a vector of `{:id kw :start (fn [] pid)}`.
   Restart abnormal exits up to max-restarts across the tree. Draining
   requires children which honor stop!, such as periodic and start-server."
  [child-specs max-restarts]
  (when-not (and (int? max-restarts) (<= 0 max-restarts)
                 (every? #(and (some? (:id %)) (fn? (:start %))) child-specs)
                 (= (count child-specs) (count (distinct (map :id child-specs)))))
    (throw (ex-info "Invalid supervision tree" {:kind :invalid-supervisor})))
  (let [boot-child (fn [spec]
                     (let [pid ((:start spec))
                           mon (ec.system.process/monitor pid)]
                       {:id (:id spec) :pid pid :mon mon :spec spec}))
        sup-pid    (ec.system.process/spawn-actor
                     {:children {} :by-mon {} :restarts 0 :max-restarts max-restarts}
                     (fn [msg st]
                       (let [tag (if (or (vector? msg) (tuple? msg)) (first msg) nil)]
                         (cond
                           (and (= tag :$boot) (not (:booted? st)))
                           (let [st2 (reduce
                                       (fn [acc spec]
                                         (let [c (boot-child spec)]
                                           (-> acc
                                               (assoc-in [:children (:id c)] c)
                                               (assoc-in [:by-mon (:mon c)] (:id c)))))
                                       st
                                       (nth msg 1))]
                             (ec.system.process/send (nth msg 2) [:$sup-ready (nth msg 3) :ok])
                             [:continue (assoc st2 :booted? true)])

                           (= tag :$whereis)
                           (let [cid (nth msg 1)
                                 c   (get-in st [:children cid])]
                             (ec.system.process/send (nth msg 2) [:$reply (nth msg 3) (when c (:pid c))])
                             [:continue st])

                           (= tag :$stats)
                           (do
                             (ec.system.process/send (nth msg 1) [:$reply (nth msg 2) {:restarts (:restarts st)
                                                                             :children (count (:children st))}])
                             [:continue st])

                           (= tag :$stop) (if (:stopping st) [:continue st] (drain st :normal))
                           (= tag :DOWN) (down st msg boot-child)

                           :else
                           [:continue st]))))]
    ;; Wait synchronously until supervisor finishes booting initial children
    (let [ref (ec.system.process/make-ref)]
      (ec.system.process/send sup-pid [:$boot child-specs (ec.system.process/self) ref])
      (receive
        [:$sup-ready r _] (when (not= r ref) (throw "sup boot ref mismatch"))
        (after 2000 (throw "supervisor boot timeout"))))
    sup-pid))

(defn shutdown!
  "Stop restarts and wait for every monitored child to finish. Return the
   supervisor exit reason or :timeout. A timeout does not cancel running IO."
  [sup-pid timeout-ms]
  (let [watch (ec.system.process/monitor sup-pid)]
    (stop! sup-pid)
    (receive
      [:DOWN ref :process _ reason] :when (= watch ref) reason
      (after timeout-ms (do (ec.system.process/demonitor watch) :timeout)))))

(defn supervisor-child [sup-pid child-id]
  (let [ref (ec.system.process/make-ref)]
    (ec.system.process/send sup-pid [:$whereis child-id (ec.system.process/self) ref])
    (receive
      [:$reply r pid] (if (= r ref) pid nil)
      (after 2000 (throw "supervisor-child timeout")))))

(defn supervisor-stats [sup-pid]
  (let [ref (ec.system.process/make-ref)]
    (ec.system.process/send sup-pid [:$stats (ec.system.process/self) ref])
    (receive
      [:$reply r st] (if (= r ref) st nil)
      (after 2000 (throw "supervisor-stats timeout")))))
