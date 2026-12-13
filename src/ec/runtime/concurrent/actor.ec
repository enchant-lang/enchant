(ns ^:native ec.runtime.concurrent.actor)

;; ============================================================================
;; ec.runtime.concurrent.actor — Self-Hosted OTP Behaviors (`start-server`, `call`, `cast`,
;;            `start-supervisor`) on 160-Byte Stackless M:N Fibers
;;
;; Runs thousands of concurrent GenServer-style actors and supervisors on the
;; fixed M:N worker pool (`ec.runtime.process/spawn-actor`) with ZERO OS threads per actor,
;; preserving full OTP ref-tagged correlation, `:DOWN` monitors, and restarts.
;; ============================================================================

(defn start-server
  "Start a stackless M:N GenServer fiber actor with initial state `init-state`
   and handlers `{:call (fn [req state] [reply next-state])
                   :cast (fn [msg state] next-state)}`."
  [init-state handlers]
  (let [on-call (or (:call handlers) (fn [_ st] [:ok st]))
        on-cast (or (:cast handlers) (fn [_ st] st))]
    (ec.runtime.process/spawn-actor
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
                    (ec.runtime.process/send from [:$reply ref (nth res 2)])
                    [:stop (nth res 1)])
                  (do
                    (ec.runtime.process/send from [:$reply ref (first res)])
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
  "Synchronous ref-tagged request/reply against a stackless `start-server` actor."
  [server-pid req timeout-ms]
  (let [ref (ec.runtime.process/make-ref)
        me  (ec.runtime.process/self)]
    (ec.runtime.process/send server-pid [:$call me ref req])
    (receive
      [:$reply r val] (if (= r ref) val (throw "mismatched reply ref"))
      (after timeout-ms (throw (str "ec.runtime.concurrent.actor/call timeout after " timeout-ms "ms"))))))

(defn cast
  "Fire-and-forget asynchronous cast to a stackless `start-server` actor."
  [server-pid msg]
  (ec.runtime.process/send server-pid [:$cast msg])
  :ok)

(defn stop!
  "Gracefully stop a stackless `start-server` actor."
  [server-pid]
  (ec.runtime.process/send server-pid [:$stop :normal])
  :ok)

(defn start-supervisor
  "Self-hosted `:one-for-one` OTP supervisor running on a stackless M:N fiber.
   `child-specs` is a vector of `{:id kw :start (fn [] pid)}`.
   Automatically monitors every child and restarts crashed children up to `max-restarts`."
  [child-specs max-restarts]
  (let [boot-child (fn [spec]
                     (let [pid ((:start spec))
                           mon (ec.runtime.process/monitor pid)]
                       {:id (:id spec) :pid pid :mon mon :spec spec}))
        sup-pid    (ec.runtime.process/spawn-actor
                     {:children {} :by-mon {} :restarts 0 :max-restarts max-restarts}
                     (fn [msg st]
                       (let [tag (if (or (vector? msg) (tuple? msg)) (first msg) nil)]
                         (cond
                           (= tag :$boot)
                           (let [st2 (reduce
                                       (fn [acc spec]
                                         (let [c (boot-child spec)]
                                           (-> acc
                                               (assoc-in [:children (:id c)] c)
                                               (assoc-in [:by-mon (:mon c)] (:id c)))))
                                       st
                                       (nth msg 1))]
                             (ec.runtime.process/send (nth msg 2) [:$sup-ready (nth msg 3) :ok])
                             [:continue st2])

                           (= tag :$whereis)
                           (let [cid (nth msg 1)
                                 c   (get-in st [:children cid])]
                             (ec.runtime.process/send (nth msg 2) [:$reply (nth msg 3) (when c (:pid c))])
                             [:continue st])

                           (= tag :$stats)
                           (do
                             (ec.runtime.process/send (nth msg 1) [:$reply (nth msg 2) {:restarts (:restarts st)
                                                                             :children (count (:children st))}])
                             [:continue st])

                           (= tag :DOWN)
                           (let [mon-ref (nth msg 1)
                                 reason  (nth msg 4)
                                 cid     (get-in st [:by-mon mon-ref])]
                             (if (or (nil? cid) (= reason :normal))
                               [:continue st]
                               (if (>= (:restarts st) (:max-restarts st))
                                 [:stop :max-restarts-exceeded]
                                 (let [old-c (get-in st [:children cid])
                                       new-c (boot-child (:spec old-c))
                                       st2   (-> st
                                                 (assoc :restarts (+ (:restarts st) 1))
                                                 (assoc-in [:children cid] new-c)
                                                 (assoc :by-mon (assoc (dissoc (:by-mon st) mon-ref)
                                                                       (:mon new-c) cid)))]
                                   [:continue st2]))))

                           :else
                           [:continue st]))))]
    ;; Wait synchronously until supervisor finishes booting initial children
    (let [ref (ec.runtime.process/make-ref)]
      (ec.runtime.process/send sup-pid [:$boot child-specs (ec.runtime.process/self) ref])
      (receive
        [:$sup-ready r _] (when (not= r ref) (throw "sup boot ref mismatch"))
        (after 2000 (throw "supervisor boot timeout"))))
    sup-pid))

(defn supervisor-child [sup-pid child-id]
  (let [ref (ec.runtime.process/make-ref)]
    (ec.runtime.process/send sup-pid [:$whereis child-id (ec.runtime.process/self) ref])
    (receive
      [:$reply r pid] (if (= r ref) pid nil)
      (after 2000 (throw "supervisor-child timeout")))))

(defn supervisor-stats [sup-pid]
  (let [ref (ec.runtime.process/make-ref)]
    (ec.runtime.process/send sup-pid [:$stats (ec.runtime.process/self) ref])
    (receive
      [:$reply r st] (if (= r ref) st nil)
      (after 2000 (throw "supervisor-stats timeout")))))
