;; rig.supervisor — DAG-Aware OTP Fiber Supervision for Rig Systems
;;
;; Turns your DI dependency graph into an OTP supervision tree on Enchant's
;; lightweight M:N fibers:
;;   - `:one-for-one`  — restart only the crashed component.
;;   - `:rest-for-one` — DAG-aware! Stop & restart the crashed component and
;;                       ONLY its downstream dependents, leaving unrelated
;;                       branches running untouched.
;;   - `:one-for-all`  — stop & restart the entire system cleanly.
;;   - Restart intensity limits (`:max-restarts` within `:window-ms`) prevent
;;     infinite crash loops and escalate cleanly.

(ns ^:native rig.supervisor
  "DAG-aware OTP fiber supervision and restart intensity management."
  (:require [rig.graph :as graph]
            [rig.signal :as sig]))

(def DEFAULT-MAX-RESTARTS 5)
(def DEFAULT-WINDOW-MS 60000)

(defn backoff-ms
  "Compute ecinit-style exponential restart backoff in ms (capped at 30s)."
  ([attempt] (backoff-ms attempt 250))
  ([attempt base-ms]
   (let [shift (min (max 0 (or attempt 0)) 7)]
     (min 30000 (bit-shift-left (or base-ms 250) shift)))))

(defn- now-ms []
  (ec.core.time/system-time :millisecond))

(defn- targets-for-strategy [sys k strategy]
  (let [order (or (:order sys) [])]
    (case strategy
      :one-for-all (vec order)
      :rest-for-one (into [k] (graph/downstream-of (:config sys) k (:opts sys)))
      [k])))

(defn- prune-timestamps [ts now window-ms]
  (vec (filter #(>= % (- now window-ms)) (or ts []))))

(defn recover-component!
  "Execute DAG-aware recovery for crashed component `k` on `sys-atom` according
   to its `:supervise` strategy (`:one-for-one`, `:rest-for-one`, `:one-for-all`).

   `state-atom` tracks `{:restarts {k [ts...]} :history [...] :escalated [...]}`."
  [sys-atom state-atom k reason opts]
  (let [now (or (:now-ms opts) (now-ms))
        max-r (or (:max-restarts opts) DEFAULT-MAX-RESTARTS)
        win-ms (or (:window-ms opts) DEFAULT-WINDOW-MS)
        on-event (:on-event opts)
        sys @sys-atom
        sp (get (:specs sys) k)
        strategy (or (:supervise sp) (:default-strategy opts) :rest-for-one)
        recent (prune-timestamps (get-in @state-atom [:restarts k]) now win-ms)]
    (cond
      (nil? sp)
      {:ok false :error :unknown-component :key k}

      (= strategy :none)
      {:ok false :error :unsupervised :key k :strategy :none}

      (and (contains? (or (:frozen sys) #{}) k) (not (:force? opts)))
      (let [ev {:type :recovery-paused-frozen :key k :reason reason :strategy strategy :at now}]
        (swap! state-atom update :history conj ev)
        (when (fn? on-event)
          (try (on-event ev) (catch _ nil)))
        {:ok false :frozen? true :key k :event ev})

      (>= (count recent) max-r)
      (let [ev {:type :escalated :key k :reason reason :strategy strategy
                :restarts-in-window (count recent) :at now}]
        (swap! state-atom (fn [st]
                            (-> st
                                (assoc-in [:restarts k] recent)
                                (update :escalated conj ev)
                                (update :history conj ev))))
        (when (fn? (:on-escalate opts))
          (try ((:on-escalate opts) ev) (catch _ nil)))
        (when (fn? on-event)
          (try (on-event ev) (catch _ nil)))
        {:ok false :escalated? true :event ev})

      :else
      (let [_ (when (and (:backoff? opts) (pos? (count recent)))
                (let [delay (backoff-ms (dec (count recent)) (or (:backoff-base-ms opts) 250))]
                  (ec.os/poll [] delay)))
            frozen-set (if (:force? opts) #{} (or (:frozen sys) #{}))
            targets (vec (remove frozen-set (targets-for-strategy sys k strategy)))
            plugins (:plugins sys)
            ;; 1. Stop targets in reverse topological order (reaping isolated Realms)
            _ (doseq [tk (reverse targets)]
                (when (contains? (:instances sys) tk)
                  (sig/stop-one! tk (get (:specs sys) tk)
                                 (get (:instances sys) tk)
                                 (get (:realms sys) tk)
                                 plugins)))
            ;; 2. Restart targets in topological order
            base-inst (apply dissoc (:instances sys) targets)
            base-realms (apply dissoc (:realms sys) targets)
            rebuilt
            (reduce
             (fn [acc tk]
               (if (:failed acc)
                 acc
                 (let [tsp (get (:specs sys) tk)
                       rcfg (sig/resolve-inputs tk (get (:config sys) tk)
                                                (:config sys) (:instances acc)
                                                (:specs sys) (:opts sys))
                       r (sig/start-one! tk tsp rcfg plugins)]
                   (if (= :failed (:status r))
                     (assoc acc :failed {:key tk :error (:error r)})
                     (-> acc
                         (assoc-in [:instances tk] (:instance r))
                         (assoc-in [:resolved tk] (:config r))
                         (assoc-in [:realms tk] (:realm-id r))
                         (assoc-in [:statuses tk] {:state :restarted :ms (:ms r)})
                         (update :restarted conj tk))))))
             {:instances base-inst
              :resolved (:resolved sys)
              :realms base-realms
              :statuses (:statuses sys)
              :restarted []
              :failed nil}
             targets)]
        (if (:failed rebuilt)
          (let [ev {:type :recovery-failed :key k :reason reason :strategy strategy
                    :failed (:failed rebuilt) :at now}]
            (swap! state-atom (fn [st]
                                (-> st
                                    (assoc-in [:restarts k] (conj recent now))
                                    (update :history conj ev))))
            (when (fn? on-event) (try (on-event ev) (catch _ nil)))
            {:ok false :error :recovery-failed :failed (:failed rebuilt) :event ev})
          (let [next-sys (assoc sys
                                :instances (:instances rebuilt)
                                :resolved (:resolved rebuilt)
                                :realms (:realms rebuilt)
                                :statuses (:statuses rebuilt))
                ev {:type :recovered
                    :key k
                    :reason reason
                    :strategy strategy
                    :restarted (:restarted rebuilt)
                    :at now}]
            (reset! sys-atom next-sys)
            (swap! state-atom (fn [st]
                                (-> st
                                    (assoc-in [:restarts k] (conj recent now))
                                    (update :history conj ev))))
            (when (fn? on-event) (try (on-event ev) (catch _ nil)))
            {:ok true
             :strategy strategy
             :restarted (:restarted rebuilt)
             :restart-count (inc (count recent))
             :event ev}))))))

;; ── Lightweight OTP Supervisor Fiber ─────────────────────────────────────────

(defn start-supervisor!
  "Spawn a lightweight M:N supervisor fiber managing `sys-atom`.
   Automatically monitors registered component PIDs (`attach-pid!`) and executes
   DAG-aware recovery on crash (`[:DOWN ...]` or `notify-crash!`)."
  ([sys-atom] (start-supervisor! sys-atom {}))
  ([sys-atom opts]
   (let [state-atom (atom {:restarts {} :history [] :escalated [] :monitors {}})
         parent (ec.system.process/self)
         ready-tag (ec.system.process/make-ref)
         pid (spawn
              (fn []
                (ec.system.process/send parent [ready-tag :ready])
                (loop [mon-map {}]
                  (let [next-step
                        (receive
                          [:rig.sup/stop from r]
                          (do
                            (doseq [[mref _] (seq mon-map)]
                              (try (Process/demonitor mref [:flush]) (catch _ nil)))
                            (ec.system.process/send from [r :stopped])
                            :done)

                          [:rig.sup/monitor k target-pid from r]
                          (let [mref (try (Process/monitor target-pid) (catch _ nil))
                                m2 (if mref (assoc mon-map mref k) mon-map)]
                            (swap! state-atom assoc :monitors m2)
                            (ec.system.process/send from [r (some? mref)])
                            [:continue m2])

                          [:rig.sup/crash k reason from r]
                          (let [res (recover-component! sys-atom state-atom k reason opts)]
                            (ec.system.process/send from [r res])
                            [:continue mon-map])

                          [:DOWN mref :process _dead reason]
                          (let [k (get mon-map mref)
                                m2 (dissoc mon-map mref)]
                            (swap! state-atom assoc :monitors m2)
                            (when (and k (not= reason :normal) (not= reason :shutdown))
                              (recover-component! sys-atom state-atom k reason opts))
                            [:continue m2])

                          _ [:continue mon-map])]
                    (when (and (vector? next-step) (= :continue (first next-step)))
                      (recur (second next-step)))))))]
     (receive
       [t :ready] :when (= t ready-tag) :ok
       (after 2000 :timeout))
     {:pid pid
      :sys-atom sys-atom
      :state-atom state-atom
      :opts opts})))

(defn attach-pid!
  "Register a live component actor `target-pid` under `sup` for `:DOWN` monitoring."
  [sup k target-pid]
  (let [me (ec.system.process/self)
        r (ec.system.process/make-ref)]
    (ec.system.process/send (:pid sup) [:rig.sup/monitor k target-pid me r])
    (receive
      [got ok?] :when (= got r) ok?
      (after 2000 false))))

(defn notify-crash!
  "Report a component crash to `sup` and wait for synchronous DAG-aware recovery."
  ([sup k] (notify-crash! sup k :crash))
  ([sup k reason]
   (let [me (ec.system.process/self)
         r (ec.system.process/make-ref)]
     (ec.system.process/send (:pid sup) [:rig.sup/crash k reason me r])
     (receive
       [got res] :when (= got r) res
       (after 5000 {:ok false :error :supervisor-timeout})))))

(defn telemetry
  "Return supervision history, restart counts, and any escalations."
  [sup]
  @(:state-atom sup))

(defn stop-supervisor!
  "Cleanly stop the supervisor fiber and release all process monitors."
  [sup]
  (when (and sup (:pid sup) (try (Process/alive? (:pid sup)) (catch _ false)))
    (let [me (ec.system.process/self)
          r (ec.system.process/make-ref)]
      (ec.system.process/send (:pid sup) [:rig.sup/stop me r])
      (receive
        [got _] :when (= got r) :ok
        (after 2000 :timeout))))
  :ok)
