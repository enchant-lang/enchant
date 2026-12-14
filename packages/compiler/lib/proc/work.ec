; Transient private work over ordinary proc servers/processes. No durable queue,
; retry engine or second scheduler. Cancellation rejects obsolete output; work
; that performs accepted shared effects belongs to proc.admission/queue instead.
(ns proc.work (:require [proc.server] [proc.callback :as callback]
 [vm.scope :as scope] [vm.owner :as owner] [runtime.observation :as observation]))
(defn- now [] (ec.core.time/monotonic-time :millisecond))
(defn- trim [state]
 (assoc state :jobs (into {} (map (fn [j] [(:id j) j])
  (observation/retain-history (sort-by (fn [j] (- (:ordinal j))) (vals (:jobs state))) (:history state))))))
(defn- checkpoint []
 (receive :work-cancel (throw (ex-info "Private work cancelled" {:kind :cancelled})) (after 0 :ok)))
(defn- execute [controller id registration]
 (try
  (checkpoint)
  (callback/invoke! registration [{:checkpoint checkpoint :progress
    (fn [value]
     (let [at (now) previous (Process/get :bl-work-progress-at)]
      (when (and (number? value) (or (nil? previous) (>= (- at previous) 50)))
       (Process/put :bl-work-progress-at at)
       (ec.system.process/send controller [:work-progress id value]))))}])
  (ec.system.process/send controller [:work-finished id :done])
  (catch error (ec.system.process/send controller [:work-finished id (if (= :cancelled (:kind (ex-data error))) :cancelled :failed)]))
  (finally (callback/unregister! registration))))
(defn- await-work [controller id]
 ;; The receiver holds the offer before acceptance. If it exits at any point,
 ;; native owner cleanup closes both pending and accepted target epochs.
 (receive [:work-run prepared]
  (try
   (let [registration (callback/commit-transfer! prepared)]
    (when-not (= :cancelled registration) (execute controller id registration)))
   (finally (callback/unregister! (:accepted prepared))))
  (after 5000 nil)))
(defn- close-job! [job]
 (when (:source-registration job) (callback/unregister! (:source-registration job)))
 (when (:target-registration job) (callback/unregister! (:target-registration job))))
(defn- finished [state id status]
 (if-let [job (get-in state [:jobs id])]
  (if (observation/active? job)
   (do
    (close-job! job)
    (when (:cancel-timer job) (ec.system.timer/cancel (:cancel-timer job)))
    (when-let [tag (:completion-tag state)]
      (ec.system.process/send (:lifetime-owner state) [tag :work-finished id
        (if (= :cancelling (:status job)) :cancelled status)]))
    (assoc-in state [:jobs id]
    (assoc (dissoc job :cancel-timer :source-registration :target-registration) :status (if (= :cancelling (:status job)) :cancelled status)
               :finished (now) :cancel-ms (when (:cancel-at job) (- (now) (:cancel-at job)))))) state) state))
(defn- initial-state [opts]
 (let [active (:max-active opts 4) history (:history opts 32)]
  (when-not (and (int? active) (<= 1 active 128) (int? history) (<= active history 128))
   (throw (ex-info "Work limits require 1 <= active <= history <= 128" {})))
  (when (and (:completion-tag opts) (not (ec.system.process/ref? (:completion-tag opts))))
   (throw (ex-info "Private work completion requires a reference tag" {:kind :invalid-work-completion-tag})))
  {:jobs {} :max-active active :history history :realm (:realm opts)
   :completion-tag (:completion-tag opts) :lifetime-owner (:lifetime-owner opts)
   :owner-ref (ec.system.process/watch :process (:lifetime-owner opts))}))
(proc.server/defserver work-owner
 (init [opts] (Process/flag :trap_exit true) (ok (initial-state opts)))
 (handle-call [:submit metadata prepared] [_from state]
  (if (>= (count (filter observation/active? (vals (:jobs state)))) (:max-active state))
   (do (callback/unregister! (:accepted prepared))
       (reply {:ok false :message "Work capacity exhausted"} state))
   (let [accepted (BeamLisp.Execution/accept-handoff! prepared)]
    (if-not (= :accepted (:status accepted))
     (do (callback/unregister! (:accepted prepared))
         (reply {:ok false :message "Work admission unavailable"} state))
     (let [registration (:registration accepted)
           id (pr-str (ec.system.process/make-ref)) controller (ec.system.process/self)
           pid (spawn-link (fn [] (scope/bind! (:realm state)) (await-work controller id)))
           offer (callback/prepare-transfer! registration pid)
           job (merge (select-keys metadata [:title :source :generation])
                {:id id :pid pid :ref (ec.system.process/watch :process pid) :status :running
                 :source-registration registration :target-registration (:accepted offer)
                 :started (now) :ordinal (ec.system/unique-id (list :monotonic :positive)) :progress 0})
           after (trim (assoc-in state [:jobs id] job))]
      (when (:realm state) (owner/adopt (:realm state) :private-work pid))
      (ec.system.process/send pid [:work-run offer])
      (reply {:id id} after))))))
 (handle-call [:cancel id] [_from state]
  (let [job (get-in state [:jobs id])]
   (if (observation/active? job)
    (let [timer (if (= :running (:status job))
                  (do (ec.system.process/send (:pid job) :work-cancel)
                      (ec.system.timer/send-after 1000 (ec.system.process/self) [:work-force-cancel id]))
                  (:cancel-timer job))]
     (reply {:id id :accepted true}
      (update-in state [:jobs id]
       (fn [j] (assoc j :status :cancelling :cancel-timer timer
                        :cancel-at (or (:cancel-at j) (now)))))))
    (reply {:ok false :message "Work is no longer active"} state))))
 (handle-call [:snapshot] [_from state]
  (reply (mapv (fn [job] (-> job (dissoc :pid :ref :ordinal :cancel-timer :source-registration :target-registration)
          (assoc :elapsed-ms (- (or (:finished job) (now)) (:started job)))))
          (sort-by (fn [j] (- (:ordinal j))) (vals (:jobs state)))) state))
 (handle-info [:work-progress id value] [state]
  (noreply (if (and (observation/active? (get-in state [:jobs id])) (number? value))
            (assoc-in state [:jobs id :progress] value) state)))
 ;; A callback result is not resource release: its finally/transfer cleanup
 ;; can still be running. Only actual worker death releases the active slot.
 (handle-info [:work-finished id status] [state]
  (noreply (if (observation/active? (get-in state [:jobs id]))
             (assoc-in state [:jobs id :outcome] status) state)))
 (handle-info [:work-force-cancel id] [state]
  (let [job (get-in state [:jobs id])]
   (when (= :cancelling (:status job)) (ec.system.process/exit (:pid job) :kill))
   (noreply state)))
 (handle-info [:DOWN ref :process pid _reason] [state]
  (if (= ref (:owner-ref state)) (stop :normal state)
   (noreply (reduce (fn [s [id job]] (if (and (= ref (:ref job)) (= pid (:pid job)) (not (Process/alive? pid)))
          (finished s id (:outcome job :failed)) s)) state (:jobs state)))))
 (handle-info _ [state] (noreply state))
 (terminate [_reason state]
  (doseq [job (vals (:jobs state))]
   (close-job! job)
   (when (and (observation/active? job) (Process/alive? (:pid job))) (ec.system.process/exit (:pid job) :kill))) :ok))
(defn start! ([] (start! {})) ([opts]
 (let [realm (scope/current)
       pid (core/start work-owner (assoc opts :realm realm :lifetime-owner (ec.system.process/self)) {})]
  (when realm (owner/adopt realm :private-work-owner pid)) pid)))
(defn submit! [owner metadata action]
 (let [registration (callback/register! action)]
  (try
   (let [prepared (callback/prepare-transfer! registration owner)]
    (if (= :cancelled prepared) {:ok false :message "Work owner unavailable"}
     (call owner [:submit metadata prepared])))
   (finally
    ;; Only close our old epoch: a lost reply cannot revoke the receiver's
    ;; accepted work. The receiver closes/refuses its own target on every path.
    (callback/unregister! registration)))))
(defn cancel! [owner id] (call owner [:cancel id]))
(defn snapshot [owner] (call owner [:snapshot]))
(defn stop! [owner] (when owner (core/stop owner)) :ok)
