(ns ^:native ec.system.process
  "Spawn, monitor and communicate with lightweight processes.")

(defn start
  ([f] (ec.system.process/spawn f))
  ([m f args] (ec.system.process/spawn (fn [] (apply (ec.ns/fetch (str m) (str f)) args)))))
(defn start-linked
  ([f] (ec.system.process/spawn-link f))
  ([m f args] (ec.system.process/spawn-link (fn [] (apply (ec.ns/fetch (str m) (str f)) args)))))
(defn watch [_kind pid] (ec.system.process/monitor pid))
(defn unwatch
  ([ref] (ec.system.process/demonitor ref))
  ([ref _opts] (ec.system.process/demonitor ref)))
(defn open-port [spec opts]
  (let [exe (if (tuple? spec) (elem spec 1) (second spec))
        pargs (let [xs (if (or (seq? opts) (vector? opts)) opts [])]
                (or (some (fn [it]
                            (when (and (or (tuple? it) (vector? it))
                                       (= :args (if (tuple? it) (elem it 0) (first it))))
                              (vec (if (tuple? it) (elem it 1) (second it)))))
                          xs)
                    []))
        pkt (let [xs (if (or (seq? opts) (vector? opts)) opts [])]
              (cond
                (some (fn [it]
                        (and (or (tuple? it) (vector? it))
                             (= :packet (if (tuple? it) (elem it 0) (first it)))
                             (= 4 (if (tuple? it) (elem it 1) (second it)))))
                      xs) 4
                (some (fn [it]
                        (and (or (tuple? it) (vector? it))
                             (= :line (if (tuple? it) (elem it 0) (first it)))))
                      xs) :line
                :else :raw))]
    (ec.system.process/port-open exe pargs pkt)))
(defn write-port [port data] (ec.system.process/port-send port (ec.data.bytes/from-iolist data)))
(defn clear-local
  ([] :ok)
  ([k] (ec.system.process/pdict-delete k)))
(defn create-alias
  ([] (ec.system.process/alias))
  ([_opts] (ec.system.process/alias)))
(defn start-monitored [f]
  (let [p (ec.system.process/spawn f)
        r (ec.system.process/monitor p)]
    (tuple p r)))
(defn lookup [nm]
  (or (ec.system.process/whereis nm)
      (ec.table/get :__ec_persistent_term__ [:agent nm] nil)
      :undefined))
(defn set-flag [flag val] (Process/flag flag val))
(defn process? [x]
  (or (ec.system.process/pid? x)
      (and (map? x) (= :ec.http/server (:__type x)))))

(defn id-chars [id] (ec.data.bytes/to-list (str id)))

(defn ^:ec.image/runtime-root lock
  "Create a re-entrant process lock backed by `ec.system/lazy-resource`.
   The native OS mutex/condvar is materialized lazily on first use so top-level
   locks serialize cleanly into `.ecimg` snapshots while preserving exact shared
   lock identity across all functions and constant pools."
  []
  (ec.system/lazy-resource :ec.system.process/lock ec.system.process/raw-lock))

(defn- ensure-raw-lock [l]
  (if (and (map? l) (= :ec.system.process/lock (:__ec_type l)))
    (ec.system/materialize! l ec.system.process/raw-lock)
    l))

(defn ^:ec.image/runtime-root with-lock
  "Acquire re-entrant `lock` for the duration of zero-arg thunk `f`, releasing
   on normal return or exception."
  [l f]
  (ec.system.process/with-raw-lock (ensure-raw-lock l) f))

;; ── First-Class Serialized Process Cells ───────────────────────────────────
;; Lightweight, lock-serialized state cells owned by a live process PID (and
;; optionally registered by keyword name). Shared by `datom.conn`,
;; `datom.store.opening`, `datom.query.corpus`, and the legacy `Agent/*`
;; compatibility adapter so callers interoperate seamlessly.

(def ^:private CELL-TABLE :__ec_agents__)
(ec.table/new CELL-TABLE)
(def ^:private CELL-REGISTRY-LOCK (ec.system.process/lock))

(defn- ensure-cell-table! []
  (when (not= CELL-TABLE (ec.table/whereis CELL-TABLE))
    (ec.table/raw-new CELL-TABLE))
  CELL-TABLE)

(defn- make-cell-entry [initial]
  {:state (atom initial) :lock (ec.system.process/lock)})

(defn- spawn-cell-entry [nm entry]
  (if-let [existing (when nm (ec.system.process/whereis nm))]
    {:status :already-started :pid existing}
    (let [pid (ec.system.process/spawn (fn [] (receive [:__ec_agent_stop__] :ok)))]
      ;; Publish the cell before registering the name so lookups by either PID
      ;; or name enter the same lock immediately.
      (ensure-cell-table!)
      (ec.table/put CELL-TABLE pid entry)
      (when nm (ec.system.process/register nm pid))
      {:status :ok :pid pid})))

(defn- cell-opts-name [opts]
  (cond
    (keyword? opts) opts
    (map? opts) (:name opts)
    (or (list? opts) (vector? opts) (seq? opts))
    (some (fn [o] (when (and (tuple? o) (= :name (elem o 0))) (elem o 1))) opts)
    :else nil))

(defn start-cell
  "Start an unlinked serialized process cell initialized via `(init-fn)`.
   Optional `opts` may be a keyword name or `{:name kw}`. Returns
   `{:status :ok :pid pid}` or `{:status :already-started :pid existing}`."
  ([init-fn] (start-cell init-fn nil))
  ([init-fn opts]
   (let [nm (cell-opts-name opts)]
     (if nm
       (with-lock CELL-REGISTRY-LOCK
         (fn []
           (if-let [existing (ec.system.process/whereis nm)]
             {:status :already-started :pid existing}
             (spawn-cell-entry nm (make-cell-entry (init-fn))))))
       (spawn-cell-entry nil (make-cell-entry (init-fn)))))))

(defn ensure-named-cell!
  "Race-safely lookup or start the process cell registered under keyword `nm`
   with `(init-fn)`, returning its live PID."
  [nm init-fn]
  (let [existing (ec.system.process/lookup nm)]
    (if (not= :undefined existing)
      existing
      (:pid (start-cell init-fn {:name nm})))))

(defn- resolve-cell [cell]
  (let [id (if (keyword? cell) (or (ec.system.process/whereis cell) cell) cell)]
    (or (ec.table/get CELL-TABLE id nil)
        (when (keyword? id)
          (ensure-cell-table!)
          (ec.table/put-new CELL-TABLE id (make-cell-entry {}))
          (ec.table/get CELL-TABLE id nil))
        (throw (ex-info "Process cell unavailable" {:cell cell})))))

(defn- with-cell [cell f]
  ;; Callbacks may commit external writes; never run in a retrying atom loop
  ;; or release the lock between read and publication.
  (let [entry (resolve-cell cell)]
    (with-lock (:lock entry) (fn [] (f (:state entry))))))

(defn cell-get
  "Read the current state of `cell` (PID or registered keyword) under its lock."
  [cell f]
  (with-cell cell (fn [state-atom] (f @state-atom))))

(defn cell-update!
  "Update the state of `cell` by replacing it with `(f state)` under its lock.
   If `f` throws, the cell state remains unchanged."
  [cell f]
  (with-cell cell (fn [state-atom] (reset! state-atom (f @state-atom)) :ok)))

(defn cell-get-and-update!
  "Apply `(f state)` -> `[answer next-state]` (or 2-tuple) under `cell`'s lock,
   committing `next-state` and returning `answer`. Exception-safe."
  [cell f]
  (with-cell cell
    (fn [state-atom]
      (let [res (f @state-atom)
            ret (if (tuple? res) (elem res 0) (first res))
            next-st (if (tuple? res) (elem res 1) (second res))]
        (reset! state-atom next-st)
        ret))))

(defn stop-cell!
  "Stop serialized process cell `cell` (PID or registered keyword) and remove
   its backing table entry."
  [cell]
  (let [pid (if (keyword? cell) (ec.system.process/whereis cell) cell)]
    (when pid
      (ec.system.process/send pid [:__ec_agent_stop__])
      (ec.table/delete CELL-TABLE pid))
    (when (keyword? cell) (ec.table/delete CELL-TABLE cell))
    :ok))
