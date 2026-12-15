;; gen.harness.stream — Zero-Polling Reactive Projection (DBSP + datom.change.watch)
;;
;; Pushes compact task-state, loop, message, and blackboard deltas straight to
;; UI surfaces (mobile/web/TUI) and MCP with zero polling:
;;   - Uses `datom.change.dbsp` for O(Delta) materialized task state & state-count
;;     aggregates over `datom.conn/listen!`.
;;   - Uses `datom/watch` for targeted reactive task/message subscriptions.
;;   - Provides ready-to-use `ui-sink` (atom projection) and `mcp-sink`
;;     (JSON-RPC 2.0 `notifications/harness/delta` emitter).

(ns ^:native gen.harness.stream
  "Zero-polling DBSP and Datom watch projections for UI and MCP surfaces."
  (:require [datom]
            [datom.conn :as dconn]
            [datom.change.dbsp :as dbsp]
            [gen.harness.mesh :as mesh]
            [gen.harness.bus :as bus]))

(def TASK-COLUMNS
  "Columnar DBSP schema for incremental task projections."
  [:task/id :task/loop :task/parent :task/role :task/state :task/profile])

(def WATCHED-ATTRS
  "Datom attributes observed by the reactive harness delta stream."
  #{:task/id :task/loop :task/parent :task/role :task/state :task/profile
    :task/lease :task/budget :task/result :task/updated-ms
    :loop/id :loop/state :loop/epoch :loop/killed? :loop/reason :loop/max-concurrency
    :mesh/killed? :mesh/reason
    :msg/id :msg/seq :msg/loop :msg/from :msg/to :msg/kind :msg/topic :msg/body :msg/artifact-ref
    :artifact/ref :artifact/digest :artifact/loop :artifact/key :artifact/version :artifact/author})

(defn- now-ms []
  (ec.core.time/system-time :millisecond))

(defn- gen-id [prefix]
  (str prefix "-" (ec.io.crypto/hex-encode (ec.io.crypto/rand-bytes 6))))

;; ── Compact Wire / UI Projections ────────────────────────────────────────────

(defn compact-task
  "Project a full task entity into a compact wire/UI map."
  [t]
  (when t
    (let [b (:task/budget t)
          l (:task/lease t)]
      {:op :upsert
       :id (:task/id t)
       :loop (:task/loop t)
       :parent (:task/parent t)
       :role (:task/role t)
       :state (:task/state t)
       :profile (:task/profile t)
       :lease-epoch (:epoch l)
       :steps-used (or (:steps-used b) 0)
       :max-steps (:max-steps b)
       :tokens-used (or (:tokens-used b) 0)
       :max-tokens (:max-tokens b)
       :updated-ms (:task/updated-ms t)})))

(defn compact-loop
  "Project a loop entity into a compact wire/UI map."
  [lp]
  (when lp
    {:op :upsert
     :id (:loop/id lp)
     :state (:loop/state lp)
     :epoch (:loop/epoch lp)
     :killed? (boolean (:loop/killed? lp))
     :reason (:loop/reason lp)
     :max-concurrency (:loop/max-concurrency lp)}))

(defn compact-message
  "Project a bus message entity into a compact wire/UI map."
  [m]
  (when m
    {:op :append
     :id (:msg/id m)
     :seq (:msg/seq m)
     :loop (:msg/loop m)
     :from (:msg/from m)
     :to (:msg/to m)
     :kind (:msg/kind m)
     :topic (:msg/topic m)
     :source (:msg/source m)
     :artifact-ref (:msg/artifact-ref m)
     :body (:msg/body m)
     :created-ms (:msg/created-ms m)}))

(defn compact-artifact
  "Project a blackboard artifact entity into a compact wire/UI map (omits heavy body)."
  [a]
  (when a
    {:op :put
     :ref (:artifact/ref a)
     :digest (:artifact/digest a)
     :loop (:artifact/loop a)
     :key (:artifact/key a)
     :version (:artifact/version a)
     :author (:artifact/author a)
     :media-type (:artifact/media-type a)
     :size (:artifact/size a)}))

;; ── UI & MCP Sinks ───────────────────────────────────────────────────────────

(defn initial-ui-state
  "Construct an empty reactive UI projection state map."
  ([] (initial-ui-state nil))
  ([loop-id]
   {:loop loop-id
    :seq 0
    :killed? false
    :loops {}
    :tasks {}
    :messages []
    :artifacts {}
    :summary {:total 0 :by-state {}}}))

(defn apply-ui-delta
  "Pure reducer applying a compact delta frame to a UI projection state map."
  [state delta]
  (let [s1 (assoc state
                  :seq (:seq delta)
                  :summary (:summary delta)
                  :killed? (if (contains? delta :killed?) (:killed? delta) (:killed? state)))
        s2 (reduce (fn [acc lp] (assoc-in acc [:loops (:id lp)] lp))
                   s1 (or (:loops delta) []))
        s3 (reduce (fn [acc t] (assoc-in acc [:tasks (:id t)] t))
                   s2 (or (:tasks delta) []))
        s4 (reduce (fn [acc a] (assoc-in acc [:artifacts [(:loop a) (:key a)]] a))
                   s3 (or (:artifacts delta) []))
        seen-msgs (set (map :id (:messages s4)))
        new-msgs (remove #(contains? seen-msgs (:id %)) (or (:messages delta) []))
        all-msgs (vec (sort-by #(or (:seq %) 0) (into (:messages s4) new-msgs)))]
    (assoc s4 :messages all-msgs)))

(defn ui-sink
  "Create a reactive UI sink updating `ui-atom` in place via `apply-ui-delta`
   and optionally invoking `(on-render new-state delta)`."
  ([ui-atom] (ui-sink ui-atom nil))
  ([ui-atom on-render]
   (fn [delta]
     (let [nxt (swap! ui-atom apply-ui-delta delta)]
       (when (fn? on-render)
         (try (on-render nxt delta) (catch _ nil)))
       nxt))))

(defn delta->mcp-notification
  "Encode a compact harness delta frame as an MCP JSON-RPC 2.0 notification map."
  [delta]
  {"jsonrpc" "2.0"
   "method" "notifications/harness/delta"
   "params" {"seq" (:seq delta)
             "at" (:at delta)
             "loop" (:loop delta)
             "killed" (boolean (:killed? delta))
             "summary" {"total" (get-in delta [:summary :total] 0)
                        "byState" (into {}
                                        (map (fn [[k v]] [(name k) v])
                                             (get-in delta [:summary :by-state] {})))}
             "tasks" (mapv (fn [t]
                             {"id" (:id t)
                              "loop" (:loop t)
                              "parent" (:parent t)
                              "role" (when (:role t) (name (:role t)))
                              "state" (when (:state t) (name (:state t)))
                              "profile" (when (:profile t) (name (:profile t)))
                              "stepsUsed" (:steps-used t)
                              "tokensUsed" (:tokens-used t)})
                           (or (:tasks delta) []))
             "loops" (mapv (fn [lp]
                             {"id" (:id lp)
                              "state" (when (:state lp) (name (:state lp)))
                              "epoch" (:epoch lp)
                              "killed" (boolean (:killed? lp))})
                           (or (:loops delta) []))
             "messages" (mapv (fn [m]
                                {"id" (:id m)
                                 "seq" (:seq m)
                                 "loop" (:loop m)
                                 "from" (:from m)
                                 "to" (if (keyword? (:to m)) (str ":" (name (:to m))) (str (:to m)))
                                 "kind" (when (:kind m) (name (:kind m)))
                                 "topic" (when (:topic m) (name (:topic m)))
                                 "artifactRef" (:artifact-ref m)
                                 "body" (:body m)})
                              (or (:messages delta) []))
             "artifacts" (mapv (fn [a]
                                 {"ref" (:ref a)
                                  "digest" (:digest a)
                                  "loop" (:loop a)
                                  "key" (:key a)
                                  "version" (:version a)
                                  "author" (:author a)})
                               (or (:artifacts delta) []))}})

(defn mcp-sink
  "Create an MCP notification sink that formats each delta as a JSON-RPC 2.0
   notification and passes it to `(emit-fn notification-map)`."
  [emit-fn]
  (fn [delta]
    (when (fn? emit-fn)
      (emit-fn (delta->mcp-notification delta)))))

;; ── DBSP-Backed Reactive Stream Engine ───────────────────────────────────────

(defn- task-in-scope? [loop-filter ent]
  (and (some? (:task/id ent))
       (or (nil? loop-filter) (= loop-filter (:task/loop ent)))))

(defn- summary-from-group [gb-state]
  (let [groups (:groups gb-state)
        by-state (reduce-kv (fn [acc k v]
                              (if (and (keyword? k) (> (or (:count v) 0) 0))
                                (assoc acc k (:count v))
                                acc))
                            {}
                            (or groups {}))
        total (reduce + 0 (vals by-state))]
    {:total total :by-state by-state}))

(defn snapshot
  "Build a compact initial snapshot frame from the current Datom state."
  ([conn] (snapshot conn nil))
  ([conn loop-id]
   (let [db (datom/db conn)
         g (mesh/global-state db)
         tasks (if loop-id
                 (mesh/loop-tasks db loop-id)
                 (keep #(datom/entity db %)
                       (map first (datom/q '[:find ?e :where [?e :task/id _]] db))))
         loops (if loop-id
                 (let [lp (datom/entity db [:loop/id loop-id])] (if lp [lp] []))
                 (keep #(datom/entity db %)
                       (map first (datom/q '[:find ?e :where [?e :loop/id _]] db))))
         msgs (bus/inbox db (if loop-id {:loop loop-id} {}))
         arts (if loop-id
                (vals (bus/blackboard db loop-id))
                (keep #(datom/entity db %)
                      (map first (datom/q '[:find ?e :where [?e :artifact/ref _]] db))))
         by-state (reduce (fn [acc t]
                            (let [st (:task/state t)]
                              (assoc acc st (inc (or (get acc st) 0)))))
                          {} tasks)]
     {:seq 0
      :at (now-ms)
      :loop loop-id
      :snapshot? true
      :killed? (boolean (:mesh/killed? g))
      :loops (mapv compact-loop loops)
      :tasks (mapv compact-task tasks)
      :messages (mapv compact-message msgs)
      :artifacts (mapv compact-artifact arts)
      :summary {:total (count tasks) :by-state by-state}})))

(defn open!
  "Open a zero-polling reactive projection stream over Datom connection `conn`.

   Powered by `datom.change.dbsp` (O(Delta) columnar task stream + incremental
   state group-by) over `datom.conn/listen!`.

   `opts`:
     :loop      — optional loop id scope (nil observes all loops)
     :on-delta  — optional `(fn [delta] ...)` subscriber
     :ui-atom   — optional atom automatically maintained via `ui-sink`
     :on-render — optional `(fn [ui-state delta] ...)` invoked after `:ui-atom` updates
     :mcp-emit  — optional `(fn [jsonrpc-notification] ...)` invoked via `mcp-sink`
     :replay?   — if true, immediately emit an initial snapshot frame (default false)

   Returns handle `{:id :loop :snapshot :counts :subscribe! :unsubscribe! :close!}`."
  ([conn] (open! conn {}))
  ([conn opts]
   (let [sid (gen-id "stream")
         loop-filter (:loop opts)
         db0 (datom/db conn)
         init-tasks (vec (if loop-filter
                           (mesh/loop-tasks db0 loop-filter)
                           (keep #(datom/entity db0 %)
                                 (map first (datom/q '[:find ?e :where [?e :task/id _]] db0)))))
         dbsp-stream (dbsp/create-stream init-tasks TASK-COLUMNS :db/id)
         state-gb (dbsp/create-group-by init-tasks
                                        :db/id
                                        (fn [e] (or (:task/state e) :unknown))
                                        (fn [_] 1)
                                        (fn [e] (task-in-scope? loop-filter e)))
         seq-ctr (atom 0)
         subs (atom {})
         closed? (atom false)
         dispatch! (fn [delta]
                     (doseq [[_ cb] @subs]
                       (try (cb delta) (catch _ nil))))]
     ;; Register built-in sinks from opts
     (when (fn? (:on-delta opts))
       (swap! subs assoc :on-delta (:on-delta opts)))
     (when (:ui-atom opts)
       (swap! subs assoc :ui (ui-sink (:ui-atom opts) (:on-render opts))))
     (when (fn? (:mcp-emit opts))
       (swap! subs assoc :mcp (mcp-sink (:mcp-emit opts))))

     ;; Optional initial replay snapshot
     (when (:replay? opts)
       (dispatch! (snapshot conn loop-filter)))

     ;; Attach O(Delta) DBSP stream directly to Datom commit broadcast (zero polling)
     ;; with a synchronous :ready handshake on start and clean drain on close!
     (let [parent (ec.system.process/self)
           ready-tag (ec.system.process/make-ref)
           stop-tag :harness/stream-stop
           handle-tx!
           (fn [tx-datoms]
             (when-not @closed?
               (let [deltas (dbsp/tx-datoms->deltas tx-datoms)]
                 (when (seq deltas)
                   (let [tx-res (dbsp/transact-deltas! dbsp-stream deltas)
                         changed-eids (:changed-eids tx-res)
                         by-id (:by-id @(:state dbsp-stream))]
                     ;; Incremental O(Delta) update of task state counts
                     (dbsp/apply-group-by-deltas! state-gb changed-eids by-id)
                     (let [db (datom/db conn)
                           ents (keep #(datom/entity db %) changed-eids)
                           tasks (->> ents
                                      (filter #(task-in-scope? loop-filter %))
                                      (mapv compact-task))
                           loops (->> ents
                                      (filter #(and (some? (:loop/id %))
                                                    (or (nil? loop-filter)
                                                        (= loop-filter (:loop/id %)))))
                                      (mapv compact-loop))
                           msgs (->> ents
                                     (filter #(and (some? (:msg/id %))
                                                   (or (nil? loop-filter)
                                                       (= loop-filter (:msg/loop %)))))
                                     (sort-by #(or (:msg/seq %) 0))
                                     (mapv compact-message))
                           arts (->> ents
                                     (filter #(and (some? (:artifact/ref %))
                                                   (or (nil? loop-filter)
                                                       (= loop-filter (:artifact/loop %)))))
                                     (mapv compact-artifact))
                           mesh-changed? (some #(some? (:mesh/id %)) ents)]
                       (when (or (seq tasks) (seq loops) (seq msgs) (seq arts) mesh-changed?)
                         (let [delta {:seq (swap! seq-ctr inc)
                                      :at (now-ms)
                                      :loop loop-filter
                                      :killed? (mesh/killed? db loop-filter)
                                      :tasks tasks
                                      :loops loops
                                      :messages msgs
                                      :artifacts arts
                                      :summary (summary-from-group @(:state state-gb))}]
                           (dispatch! delta)))))))))
           pid (spawn
                (fn []
                  (dconn/listen! conn {:attrs WATCHED-ATTRS})
                  (ec.system.process/send parent [ready-tag :ready])
                  (loop []
                    (let [cont?
                          (receive
                            [tag] :when (= tag stop-tag) false
                            [:datom/tx _basis tx-datoms] (do (try (handle-tx! tx-datoms) (catch _ nil)) true)
                            _ true)]
                      (when cont? (recur))))
                  (try (dconn/unlisten! conn) (catch _ nil))))]
       (receive
         [tag :ready] :when (= tag ready-tag) :ok
         (after 2000 :timeout))
       {:id sid
        :loop loop-filter
        :pid pid
        :dbsp dbsp-stream
        :snapshot (fn [] (snapshot conn loop-filter))
        :counts (fn [] (summary-from-group @(:state state-gb)))
        :subscribe! (fn [k cb] (swap! subs assoc k cb) k)
        :unsubscribe! (fn [k] (swap! subs dissoc k) :ok)
        :close! (fn []
                  (when (compare-and-set! closed? false true)
                    (try (dconn/unlisten! conn pid) (catch _ nil))
                    (let [mref (try (Process/monitor pid) (catch _ nil))]
                      (try (ec.system.process/send pid [stop-tag]) (catch _ nil))
                      (when mref
                        (receive
                          [:DOWN r :process _ _] :when (= r mref) :ok
                          (after 2000 :timeout))
                        (try (Process/demonitor mref [:flush]) (catch _ nil))))
                    (reset! subs {}))
                  :ok)}))))

;; ── Targeted datom/watch Helpers ─────────────────────────────────────────────

(defn watch-tasks!
  "Watch live `:task/state` transitions via `datom/watch` (zero polling).
   Invokes `(callback compact-task-map)` whenever a matching task changes state.
   Returns `{:watch pid :close! (fn [] ...)}`."
  ([conn callback] (watch-tasks! conn {} callback))
  ([conn opts callback]
   (let [loop-filter (:loop opts)
         role-filter (:role opts)
         w (datom/watch conn '[?e :task/state ?st]
                        (fn [events]
                          (let [db (datom/db conn)
                                eids (vec (distinct (keep #(when (:added %) (:e %)) events)))
                                tasks (if (seq eids) (datom/pull-many db '[*] eids) [])]
                            (doseq [t tasks]
                              (when (and (map? t)
                                         (or (nil? loop-filter) (= loop-filter (:task/loop t)))
                                         (or (nil? role-filter) (= role-filter (:task/role t))))
                                (try (callback (compact-task t)) (catch _ nil)))))))]
     {:watch w
      :close! (fn [] (datom/unwatch w))})))

(defn watch-messages!
  "Watch live typed bus messages via `datom/watch` (zero polling), delivering
   compact message maps to `(callback compact-msg-map)`."
  ([conn callback] (watch-messages! conn {} callback))
  ([conn opts callback]
   (let [sub (bus/subscribe! conn opts (fn [m] (callback (compact-message m))))]
     {:watch (:watch sub)
      :close! (:unsubscribe! sub)})))
