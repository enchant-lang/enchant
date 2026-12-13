(ns ^:native ec.lang.conditions)

;; Unlike `try`/`catch` which destroys the live call stack before recovery,
;; `with-condition-handler` + `with-restarts` + `signal-condition` lets an outer
;; policy or live debugger inspect the active condition and choose a named restart
;; (`:use-value`, `:retry`, `:skip`, `:clamp`) that resumes execution IN PLACE!

(defn current-handlers []
  (or (ec.runtime.process/pdict-get :wb/condition-handlers) []))

(defn current-restarts []
  (or (ec.runtime.process/pdict-get :wb/restarts) {}))

(defn list-restarts []
  (vec (keys (current-restarts))))

(defn with-condition-handler [handler-fn thunk]
  (let [prev (current-handlers)]
    (ec.runtime.process/pdict-put :wb/condition-handlers (conj prev handler-fn))
    (try
      (thunk)
      (finally
        (ec.runtime.process/pdict-put :wb/condition-handlers prev)))))

(defn with-restarts [restart-map thunk]
  (let [prev (current-restarts)]
    (ec.runtime.process/pdict-put :wb/restarts (merge prev restart-map))
    (try
      (thunk)
      (finally
        (ec.runtime.process/pdict-put :wb/restarts prev)))))

(defn signal-condition
  "Signal a resumable condition map (e.g. {:type :parse-error :input raw}) against
   active condition handlers & restarts. If a handler returns [:invoke :restart-name arg...],
   the named restart is invoked in-place and its return value resumes the caller!"
  [condition]
  (let [handlers (current-handlers)
        restarts (current-restarts)
        n        (count handlers)]
    (loop [i (- n 1)]
      (if (< i 0)
        (throw (str "unhandled condition: " condition " (available restarts: " (vec (keys restarts)) ")"))
        (let [h   (nth handlers i)
              dec (h condition restarts)]
          (if (and (vector? dec) (= (first dec) :invoke))
            (let [rname (second dec)
                  rargs (subvec dec 2)
                  rfn   (get restarts rname)]
              (if rfn
                (apply rfn rargs)
                (throw (str "unknown restart " rname " for condition " condition))))
            (recur (- i 1))))))))
