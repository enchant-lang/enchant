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

(defn- file-state [path]
  (if (ec.fs/exists? path)
    (let [[status info] (ec.fs/lstat path)]
      (when-not (and (= :ok status) (= :regular (:type info)))
        (throw (str "expected regular source file " path)))
      {:existed true :content (ec.fs/read path) :mode (:mode info)})
    {:existed false :content nil}))

(defn stage-write
  ([tx path content] (stage-write tx path content (file-state path)))
  ([tx path content before]
   (when (some #(= path (:path %)) (:staged tx)) (throw (str "duplicate staged path " path)))
   (update tx :staged conj {:path path :content content :before before})))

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

(defn- install-file! [entry target]
  (let [path (:path entry) tmp (:temp entry)]
    (if (:existed target)
      (do
        (ec.fs/write tmp (:content target))
        (when-let [mode (:mode target)] (ec.fs/chmod tmp mode))
        (ec.fs/sync tmp)
        (when-not (= :ok (ec.fs/rename tmp path)) (throw (str "cannot replace " path))))
      (when (and (ec.fs/exists? path) (not= :ok (ec.fs/rm path)))
        (throw (str "cannot remove staged file " path))))
    (ec.fs/sync (ec.path/dirname path))))

(defn- matches? [a b]
  (and (= [(:existed a) (:content a)] [(:existed b) (:content b)])
       (or (nil? (:mode b)) (= (:mode a) (:mode b)))))

(defn- restore! [entries]
  (doseq [e (reverse entries)]
    (let [actual (file-state (:path e))]
      (cond
        (matches? actual (:before e)) nil
        (matches? actual (:after e)) (install-file! e (:before e))
        :else (throw (str "source changed during recovery " (:path e)))))
    (when (ec.fs/exists? (:temp e)) (ec.fs/rm (:temp e)))))

(defn- journal-dir [root]
  (ec.fs/expand-path ".enchant-cache/workbench" (ec.fs/expand-path (or root ".") (ec.sys/cwd))))

(defn- open-journal [root]
  (let [dir (journal-dir root)]
    (loop [remaining 200]
      (let [r (try {:store (ec.store/open dir)} (catch e {:error (str e)}))]
        (if (:store r) (:store r)
          (if (and (pos? remaining) (ec.str/contains? (:error r) "writer lock"))
            (do (ec.proc/sleep 5) (recur (dec remaining)))
            (throw (:error r))))))))

(defn- recover! [store]
  (when-let [raw (ec.store/get store "pending" nil)]
    (restore! (ec.bytes/term-decode raw))
    (ec.store/commit! store [[:del "pending"]] true)))

(defn recover-tx!
  "Recover any interrupted source commit for this project, preserving external edits."
  ([] (recover-tx! nil))
  ([root]
   (when (ec.fs/exists? (journal-dir root))
     (let [store (open-journal root)]
       (try (recover! store) (finally (ec.store/close store)))))
   :ok))

(defn commit-tx!
  "Compare every staged source with its basis, journal originals, install via
   sibling renames, and acknowledge only after the entire batch is durable."
  [tx]
  (let [store (open-journal (:root tx))]
    (try
      (recover! store)
      (let [entries
            (mapv (fn [e]
                    (let [p (ec.fs/expand-path (:path e) (ec.sys/cwd))
                          before (file-state p)]
                      (when-not (matches? before (:before e)) (throw (str "stale source basis " p)))
                      {:path p :temp (str p ".enchant-" (ec.crypto/hex-encode (ec.crypto/rand-bytes 16)))
                       :before before :after {:existed true :content (:content e) :mode (:mode before)}}))
                  (:staged tx))]
        (ec.store/commit! store [[:put "pending" (ec.bytes/term-encode entries)]] true)
        (try
          (doseq [e entries] (install-file! e (:after e)))
          (ec.store/commit! store [[:del "pending"]] true)
          (assoc tx :status :committed :entries entries
                    :backups (into {} (map (fn [e] [(:path e) (:before e)]) entries)))
          (catch e (recover! store) (throw e))))
      (finally (ec.store/close store)))))

(defn rollback-tx! [tx]
  (let [store (open-journal (:root tx))]
    (try
      (recover! store)
      (let [entries (:entries tx)]
        (doseq [e entries]
          (when-not (matches? (file-state (:path e)) (:after e))
            (throw (str "source changed after commit " (:path e)))))
        ;; The pending record also makes an interrupted explicit rollback resumable.
        (ec.store/commit! store [[:put "pending" (ec.bytes/term-encode entries)]] true)
        (recover! store)
        (assoc tx :status :rolled-back))
      (finally (ec.store/close store)))))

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
