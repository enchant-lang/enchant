; datom/time/schedule.bl — valid-time triggers bridging `datom.time` and `datom.change.watch`.
;
; `datom.change.watch` fires on TRANSACTION time (when a fact is committed). Many real
; world systems — scheduled gatherings, expiring invitations, booking windows,
; opening hours — also need callbacks when WORLD time (valid-time `[from, to)`)
; crosses an entity's window boundary.
;
; `datom.time.schedule` stays small and deterministic:
;   - `window-state` / `evaluate` are pure over any `(db, now)` pair, so tests
;     and simulations can step simulated time with zero sleeps.
;   - `schedule!` pairs a `datom.change.watch` (for newly added/edited windows) with a
;     supervised ticker process that fires `(callback {:entered :exited :at})`
;     whenever any tracked window transitions into or out of `:active`.

(ns datom.time.schedule
  (:require [datom]
            [datom.change.watch :as watch]))

(defn window-state
  "Pure classification of a half-open valid-time window `[from, to)` at `now`:
   :upcoming (now < from), :active (from <= now < to), or :ended (now >= to).
   nil `from` means open-start; nil `to` means open-end."
  [from to now]
  (cond
    (and (some? from) (< now from)) :upcoming
    (and (some? to) (>= now to))    :ended
    :else                           :active))

(defn scan-windows
  "Read all scheduled windows from `db` per `spec`:
   {:id-attr :ev/id :from-attr :ev/from :to-attr :ev/to}
   Returns {id {:eid e :id id :from f :to t :state kw}}."
  [db {:keys [id-attr from-attr to-attr]} now]
  (let [rows (to-list (datom/q '[:find ?e ?id :in $ ?ia :where [?e ?ia ?id]] db id-attr))]
    (reduce (fn [acc r]
              (let [e (nth r 0)
                    id (nth r 1)
                    pulled (datom/pull db (vec (remove nil? [from-attr to-attr])) e)
                    f (when from-attr (get pulled from-attr))
                    t (when to-attr (get pulled to-attr))]
                (if (and (nil? f) (nil? t))
                  acc
                  (assoc acc id {:eid e :id id :from f :to t :state (window-state f t now)}))))
            {} rows)))

(defn diff-windows
  "Pure transition step from `prev-states` ({id state-kw}) to `cur-windows`
   (from `scan-windows`). Returns {:entered [win …] :exited [win …] :states {id kw}}."
  [prev-states cur-windows]
  (let [entered (vec (keep (fn [[id w]]
                             (when (and (= :active (:state w))
                                        (not= :active (get prev-states id)))
                               w))
                           cur-windows))
        exited (vec (keep (fn [[id w]]
                            (when (and (not= :active (:state w))
                                       (= :active (get prev-states id)))
                              w))
                          cur-windows))
        next-states (reduce (fn [m [id w]] (assoc m id (:state w))) {} cur-windows)]
    {:entered entered :exited exited :states next-states}))

(defn evaluate
  "Pure single step over `(db prev-states spec now)`."
  [db prev-states spec now]
  (diff-windows prev-states (scan-windows db spec now)))

(defn- tick-loop [conn spec callback interval-ms clock states-atom]
  (let [now (clock)
        {:keys [entered exited states]} (evaluate (datom/db conn) @states-atom spec now)]
    (reset! states-atom states)
    (when (or (seq entered) (seq exited))
      (try (callback {:entered entered :exited exited :at now})
           (catch _ nil))))
  (receive
    [:stop] :stopped
    [:poke] (tick-loop conn spec callback interval-ms clock states-atom)
    (after interval-ms (tick-loop conn spec callback interval-ms clock states-atom))))

(defn schedule!
  "Start a valid-time trigger on `conn` for `spec`
   ({:id-attr :from-attr :to-attr :interval-ms? :clock?}).
   Returns a handle map `{:pid :watch}` for `unschedule!`."
  [conn spec callback]
  (let [interval-ms (or (:interval-ms spec) 15000)
        clock (or (:clock spec) (fn [] (System/system_time :millisecond)))
        states (atom {})
        pid (spawn (fn [] (tick-loop conn spec callback interval-ms clock states)))
        w (watch/watch conn
            [:find '?e :where ['?e (:id-attr spec) '_]]
            (fn [_] (ec.system.process/send pid [:poke])))]
    {:pid pid :watch w}))

(defn unschedule!
  "Stop a running valid-time schedule handle."
  [handle]
  (when-let [w (:watch handle)] (try (watch/unwatch w) (catch _ nil)))
  (when-let [p (:pid handle)] (try (ec.system.process/send p [:stop]) (catch _ nil)))
  :ok)
