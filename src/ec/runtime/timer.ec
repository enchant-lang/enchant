(ns ec.runtime.timer)
(def ^:private __timer_tbl (ec.table/new :ec_timers))
(defn send-after
  ([ms dest msg] (send-after ms dest msg nil))
  ([ms dest msg _opts]
   (let [tref (ec.runtime.process/make-ref)
         wait-ms (if (integer? ms) (max 0 ms) 0)
         deadline (+ (ec.lang.time/monotonic-time :millisecond) wait-ms)]
     (ec.table/put __timer_tbl tref {:active true :deadline deadline})
     (ec.runtime.process/spawn
       (fn []
         (when (> wait-ms 0) (ec.lang.time/sleep wait-ms))
         (let [st (ec.table/get __timer_tbl tref nil)]
           (when (and st (:active st))
             (ec.table/delete __timer_tbl tref)
             (let [target (if (or (keyword? dest) (symbol? dest) (string? dest))
                            (ec.runtime.process/whereis dest)
                            dest)]
               (when target (ec.runtime.process/send target msg)))))))
     tref)))
(defn cancel
  ([tref] (cancel tref nil))
  ([tref _opts]
   (if-let [st (ec.table/get __timer_tbl tref nil)]
     (do
       (ec.table/delete __timer_tbl tref)
       (max 0 (- (:deadline st) (ec.lang.time/monotonic-time :millisecond))))
     false)))

(defn remaining [ref]
  (if-let [state (ec.table/get __timer_tbl ref nil)]
    (max 0 (- (:deadline state) (ec.lang.time/monotonic :millisecond)))
    false))
