; proc/fence.bl — bounded isolation: turn a child computation into a value.

(ns proc.fence (:require [diagnostics :as diag]))

(defn- norm-opts [opts]
  (if (map? opts)
    {:ms (get opts :ms)
     :kill? (get opts :kill? true)}
    {:ms opts :kill? true}))

(defn fence-fn
  "Run `f` in a monitored child for at most `:ms` milliseconds.

   `opts` may be the timeout number or `{:ms n :kill? bool}`.
   Returns `{:ok value}`, `{:crash reason}`, or `{:timeout true}`. `:kill?`
   defaults true."
  [opts f]
  (let [{:keys [ms kill?]} (norm-opts opts)
        _ (when (or (not (ec.core.types/integer? ms)) (< ms 0)
                    (not (contains? #{true false} kill?)))
            (throw (ex-info "fence: invalid deadline or kill option" {:kind :invalid-config})))
        start (ec.core.time/monotonic-time :millisecond)
        reply (ec.system.process/create-alias)
        [pid ref]
          (spawn-monitor
            (fn []
              (ec.system.process/send reply [:fence-ok (ec.system.process/self) (f)])))
        outcome
          (try (receive
            [:fence-ok reply-pid value]
              :when (= reply-pid pid)
              (do (ec.system.process/unwatch ref (list :flush))
                  {:ok value})
            [:DOWN down-ref :process _down-pid reason]
              :when (= down-ref ref)
              (do (ec.system.process/unwatch ref (list :flush))
                  {:crash reason})
            (after ms
              (do (when kill? (ec.system.process/exit pid :kill))
                  (ec.system.process/unwatch ref (list :flush))
                  {:timeout true})))
            (finally
              (ec.system.process/unalias reply)
              (ec.system.process/unwatch ref (list :flush))
              ; Unalias drops future signals; flush the one reply that may have
              ; reached the mailbox between the timeout and deactivation.
              (receive [:fence-ok reply-pid _] :when (= reply-pid pid) nil
                       (after 0 nil))))]
    (diag/emit! :proc.fence/completed
      (merge {:proc.fence/outcome (cond (contains? outcome :ok) :returned
                                       (contains? outcome :crash) :crashed :else :timed-out)
              :proc.fence/duration-ms (- (ec.core.time/monotonic-time :millisecond) start)
              :proc.fence/kill-requested? (and kill? (contains? outcome :timeout))}
             (when (contains? outcome :crash) (diag/safe-error (:crash outcome)))))
    outcome))

(defmacro fence [opts & body]
  `(proc.fence/fence-fn ~opts (fn [] ~@body)))
