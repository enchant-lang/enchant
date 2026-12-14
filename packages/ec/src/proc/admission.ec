;; Admission is cancellation BEFORE execution, never interruption of effects.
(ns proc.admission)
(defn token [owner budget-ms]
 (when-not (and (ec.system.process/process? owner) (= (ec.system/node owner) (ec.system/node))
                (ec.core.types/integer? budget-ms) (<= 0 budget-ms))
  (throw (ex-info "Admission requires a local owner and nonnegative budget" {})))
 {:owner owner :deadline-ms (+ (ec.core.time/monotonic-time :millisecond) budget-ms)})
(defn live? [request]
 (and (map? request) (ec.system.process/process? (:owner request))
      (= (ec.system/node (:owner request)) (ec.system/node)) (Process/alive? (:owner request))
      (ec.core.types/integer? (:deadline-ms request))
      (< (ec.core.time/monotonic-time :millisecond) (:deadline-ms request))))
(defn with-request [request action]
 "Bind a request budget; registered Env conveyance crosses worker boundaries.
  This only sets admission context. Accepted shared operations clear it."
 (let [previous (Process/get :bl_admission)]
  (Process/put :bl_admission request)
  (try (action)
   (finally (if previous (Process/put :bl_admission previous) (Process/delete :bl_admission))))))
(defn run
 "Decline expired/dead queued work. An optional inherited request must also be
  live: a queue's own timeout cannot extend its parent's budget, nor can a live
  parent keep a dead immediate waiter admitted. Accepted shared effects drain."
 ([request action] (run request nil action))
 ([request parent action]
  (if (and (live? request) (or (nil? parent) (live? parent)))
   (with-request nil action) :cancelled)))
(defn check!
 "Cooperative checkpoint for private speculative work. Accepted shared effects
  clear their inherited request and drain normally; no request is a no-op."
 []
 (when-let [request (Process/get :bl_admission)]
  (when-not (live? request)
   (throw (ex-info "Speculative work is obsolete" {:kind :cancelled}))))
 :ok)
