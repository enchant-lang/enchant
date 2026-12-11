(ns ^:native ec.workbench)

;; ============================================================================
;; ec.workbench — Practical Self-Hosted Helpers for Living Enchant Development
;;
;; Require in any app, library, or literate .ec.org / .bl.org notebook:
;;   (require [ec.workbench :as wb])
;;
;; Provides:
;;   1. Fast deterministic `defexample` / `run-examples!` / `bench-iters`
;;   2. Resumable Conditions & Restarts (Lisp-Machine recovery without stack unwind!)
;;   3. Atomic Multi-File Change Transactions (`begin-tx` -> `stage-write` -> `commit-tx!` / `rollback-tx!`)
;;   4. Reactive DBSP `live.app` minimal DOM patch frame builder (`dbsp-patch`)
;; ============================================================================

(def *examples* (atom []))

(defn clear-examples! []
  (reset! *examples* []))

(defn register-example! [name f expected]
  (swap! *examples* (fn [xs]
                      (let [next (conj xs {:name name :fn f :expected expected})]
                        (if (> (count next) 512)
                          (subvec next 1)
                          next))))
  name)

(defmacro defexample [name expr expected]
  `(ec.workbench/register-example! ~(str name) (fn [] ~expr) ~expected))

(defn run-examples! []
  (let [exs @*examples*
        results (mapv (fn [ex]
                        (let [actual ((:fn ex))
                              ok (= actual (:expected ex))]
                          {:name (:name ex)
                           :ok ok
                           :actual actual
                           :expected (:expected ex)}))
                      exs)
        failed (vec (filter (fn [r] (not (:ok r))) results))]
    (when (> (count failed) 0)
      (throw (str "ec.workbench/run-examples! failed: " failed)))
    {:ok true
     :passed (count results)
     :failed 0
     :results results}))

(defn assert-eq! [label actual expected]
  (when (not= actual expected)
    (throw (str "assert-eq! failed [" label "]: expected=" expected " actual=" actual)))
  true)

(defn bench-iters [label f iters]
  (let [t0 (ec.time/monotonic :nanosecond)]
    (loop [i 0]
      (when (< i iters)
        (f)
        (recur (+ i 1))))
    (let [dt-ns (- (ec.time/monotonic :nanosecond) t0)
          us-per (if (> iters 0) (/ (/ dt-ns 1000.0) iters) 0.0)]
      {:label label :iters iters :us-per-iter us-per})))

;; ============================================================================
;; 2. Resumable Condition & Restart System (Actor-Local via Process Dictionary)
;; ============================================================================
;;
;; Unlike `try`/`catch` which destroys the live call stack before recovery,
;; `with-condition-handler` + `with-restarts` + `signal-condition` lets an outer
;; policy or live debugger inspect the active condition and choose a named restart
;; (`:use-value`, `:retry`, `:skip`, `:clamp`) that resumes execution IN PLACE!

(defn current-handlers []
  (or (ec.proc/pdict-get :wb/condition-handlers) []))

(defn current-restarts []
  (or (ec.proc/pdict-get :wb/restarts) {}))

(defn list-restarts []
  (vec (keys (current-restarts))))

(defn with-condition-handler [handler-fn thunk]
  (let [prev (current-handlers)]
    (ec.proc/pdict-put :wb/condition-handlers (conj prev handler-fn))
    (try
      (thunk)
      (finally
        (ec.proc/pdict-put :wb/condition-handlers prev)))))

(defn with-restarts [restart-map thunk]
  (let [prev (current-restarts)]
    (ec.proc/pdict-put :wb/restarts (merge prev restart-map))
    (try
      (thunk)
      (finally
        (ec.proc/pdict-put :wb/restarts prev)))))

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

;; ============================================================================
;; 3. Atomic Multi-File Change Transactions (Stage -> Verify -> Commit / Rollback)
;; ============================================================================

(defn begin-tx [label]
  {:label   label
   :staged  []
   :backups {}
   :status  :open})

(defn stage-write [tx path content]
  (assoc tx :staged (conj (:staged tx) {:path path :content content})))

(defn verify-tx
  "Validate every staged file with a caller-supplied predicate `(fn [entry] true/false)`
   BEFORE any disk write occurs."
  [tx validator-fn]
  (let [results (mapv (fn [entry]
                        {:path (:path entry)
                         :ok   (boolean (validator-fn entry))})
                      (:staged tx))
        bad     (vec (filter (fn [r] (not (:ok r))) results))]
    {:ok (empty? bad) :checked (count results) :failed bad}))

(defn commit-tx!
  "Snapshot originals for every staged file, write all staged files, and return
   a committed tx handle capable of one-call `rollback-tx!`."
  [tx]
  (let [backups (reduce (fn [acc entry]
                          (let [p (:path entry)]
                            (if (ec.fs/exists? p)
                              (assoc acc p {:existed true :content (ec.fs/read p)})
                              (assoc acc p {:existed false :content nil}))))
                        {}
                        (:staged tx))]
    (loop [xs (:staged tx)]
      (when (seq xs)
        (let [entry (first xs)]
          (ec.fs/write (:path entry) (:content entry)))
        (recur (rest xs))))
    (assoc tx :backups backups :status :committed)))

(defn rollback-tx!
  "Restore every file modified by a committed transaction to its exact pre-commit state."
  [tx]
  (let [entries (vec (:backups tx))]
    (loop [xs entries]
      (when (seq xs)
        (let [pair (first xs)
              p    (first pair)
              info (second pair)]
          (if (:existed info)
            (ec.fs/write p (:content info))
            (ec.fs/rm p)))
        (recur (rest xs)))))
  (assoc tx :status :rolled-back))

;; ============================================================================
;; 4. Reactive DBSP `live.app` Minimal DOM Patch Frame Builder
;; ============================================================================

(defn dbsp-patch
  "Build a minimal `live.app`-ready DOM patch frame from a native `ec.dbsp/delta!`
   result, tagged with view & provenance metadata for O(|delta|) WebSocket push."
  [view-name delta-result provenance]
  (when delta-result
    {:op         :dbsp/patch
     :view       view-name
     :group      (:group delta-result)
     :delta      (:delta delta-result)
     :total      (:total delta-result)
     :provenance provenance}))
