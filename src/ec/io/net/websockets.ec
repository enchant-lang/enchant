(ns ^:native ec.io.net.websockets)

;; ============================================================================
;; ec.io.net.websockets — Self-Hosted Stackless WebSocket / PubSub Room Hub
;;
;; Runs every connected session on a 160-byte stackless M:N fiber
;; (`ec.runtime.process/spawn-actor`) instead of an 8 MB OS thread, multiplexing thousands
;; of concurrent room sessions over bounded worker threads with explicit
;; session capacity bounds and O(1) teardown.
;; ============================================================================

(defn start-hub!
  "Create a live stackless WebSocket/PubSub room hub with optional `:max-sessions` cap."
  ([] (start-hub! {:max-sessions 10000}))
  ([opts]
   {:rooms        (atom {})
    :delivered    (atom 0)
    :running?     (atom true)
    :max-sessions (get opts :max-sessions 10000)}))

(defn join!
  "Join `session-id` to `room` on a stackless M:N fiber.
   Enforces `:max-sessions` capacity bound (returns `{:error :room-full}` if exceeded).
   `on-msg` is invoked with `(on-msg session-id payload)` for every room event."
  [hub room session-id on-msg]
  (let [current-room (get @(:rooms hub) room {})
        cap          (:max-sessions hub)]
    (if (>= (count current-room) cap)
      {:error :room-full :room room :cap cap}
      (let [delivered (:delivered hub)
            pid (ec.runtime.process/spawn-actor
                  0
                  (fn [msg st]
                    (let [tag (if (map? msg) (:op msg) nil)]
                      (cond
                        (= tag :stop)
                        [:stop st]

                        (= tag :deliver)
                        (do
                          (when (fn? on-msg)
                            (on-msg session-id (:payload msg)))
                          (swap! delivered inc)
                          [:continue (+ st 1)])

                        :else
                        [:continue st]))))]
        (swap! (:rooms hub)
               (fn [rs]
                 (let [rm (get rs room {})]
                   (if (< (count rm) cap)
                     (assoc rs room (assoc rm session-id pid))
                     rs))))
        {:room room :session-id session-id :pid pid}))))

(defn leave!
  "Remove `session-id` from `room` and stop its stackless fiber cleanly."
  [hub room session-id]
  (let [pid (get-in @(:rooms hub) [room session-id])]
    (swap! (:rooms hub)
           (fn [rs]
             (let [rm (dissoc (get rs room {}) session-id)]
               (if (empty? rm)
                 (dissoc rs room)
                 (assoc rs room rm)))))
    (when pid
      (ec.runtime.process/send pid {:op :stop}))
    (some? pid)))

(defn broadcast-room!
  "Fan out `payload` to every stackless session fiber currently in `room`.
   Returns the number of sessions targeted."
  [hub room payload]
  (let [members (get @(:rooms hub) room {})
        pids    (vals members)
        msg     {:op :deliver :payload payload}]
    (doseq [pid pids]
      (ec.runtime.process/send pid msg))
    (count pids)))

(defn hub-stats
  "Return live room count, total session count, and delivered message count."
  [hub]
  (let [rs       @(:rooms hub)
        sessions (reduce (fn [acc m] (+ acc (count m))) 0 (vals rs))]
    {:rooms     (count rs)
     :sessions  sessions
     :delivered @(:delivered hub)
     :running?  @(:running? hub)}))

(defn stop-hub!
  "Gracefully stop every session fiber across all rooms."
  [hub]
  (reset! (:running? hub) false)
  (let [rs @(:rooms hub)]
    (doseq [rm (vals rs)]
      (doseq [pid (vals rm)]
        (ec.runtime.process/send pid {:op :stop}))))
  (reset! (:rooms hub) {})
  :stopped)
