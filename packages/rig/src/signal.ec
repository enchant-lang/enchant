;; rig.signal — Extensible Signal Algebra, Realms, Capabilities & CL Restarts
;;
;; Executes lifecycle signals across an expanded `rig.graph` blueprint:
;;   - Dual component specs: global `defcomponent` registry OR inline pure-value
;;     maps (`:rig/start`, `:rig/stop`, `:rig/reload`, `:rig/view`, etc.).
;;   - Extensible signal registry (`:start`, `:stop`, `:suspend`, `:resume`,
;;     `:health`, plus custom user signals via `defsignal`).
;;   - Parallel-topological M:N fiber execution for independent DAG branches.
;;   - `:pre-start` -> `:start` -> `:post-start` hooks + `:rig/plugins` middleware.
;;   - Realm-isolated component lifetimes (`:realm :isolated`) with deterministic
;;     O(1) `ec.system.process/reap-realm` on stop or rollback.
;;   - Capability-attenuated injection (`r/cap` -> `:view` hook + Biscuit tokens).
;;   - Common Lisp resumable conditions & restarts (`ec.core.conditions`):
;;     `:retry`, `:reconfigure`, `:use-value`, `:skip`, `:rollback`.

(ns ^:native rig.signal
  "Extensible signal execution, Realm lifetimes, capability views, and CL restarts."
  (:require [ec.core.conditions :as conds]
            [auth.biscuit.crypto :as bc]
            [rig.graph :as graph]
            [rig.vm :as vm]
            [rig.proc :as proc]))

;; ── Registries (Components & Signals) ────────────────────────────────────────

(defonce ^:private *components* (atom {}))

(defonce ^:private *signals*
  (atom {:start   {:name :start   :order :parallel-topological}
         :stop    {:name :stop    :order :reverse}
         :suspend {:name :suspend :order :reverse}
         :resume  {:name :resume  :order :topological}
         :health  {:name :health  :order :parallel}}))

(def ^:private META-KEYS
  #{:rig/type :rig/schema :rig/realm :rig/supervise :rig/optional?
    :rig/pre-start :rig/start :rig/post-start :rig/reload
    :rig/suspend :rig/resume :rig/freeze :rig/thaw :rig/snapshot
    :rig/stop :rig/health :rig/view :rig/vm :rig/proc :rig/listen-ports
    :rig/signals :rig/config :rig/restart-policy
    :rig/node :rig/role :rig/rpc})

(defn- now-ms []
  (ec.core.time/system-time :millisecond))

(defn- gen-snap-id []
  (str "snap-" (ec.io.crypto/hex-encode (ec.io.crypto/rand-bytes 6))))

(defn defcomponent
  "Register a reusable component specification for key `k`.

   `spec` keys:
     :schema      — lightweight schema map or predicate
     :realm       — `:shared` (default) or `:isolated` (owns a reapable Realm)
     :supervise   — `:none` (default), `:one-for-one`, `:rest-for-one`, `:one-for-all`
     :optional?   — when true, unhandled init failure skips instead of rolling back
     :pre-start   — `(fn [cfg] ...)` run before `:start`
     :start       — `(fn [cfg] instance)`
     :post-start  — `(fn [instance cfg] instance)` run before dependents see handle
     :reload      — `(fn [instance new-cfg old-cfg] new-instance | :restart)`
     :suspend     — `(fn [instance] suspended)`
     :resume      — `(fn [suspended new-cfg old-cfg] instance)`
     :stop        — `(fn [instance] nil)`
     :health      — `(fn [instance] :healthy | {:degraded ...})`
     :view        — `(fn [instance cap-spec ctx] attenuated-handle)`
     :signals     — map of custom signal handlers `{:drain (fn [inst cfg] ...) ...}`"
  [k spec]
  (swap! *components* assoc k (or spec {}))
  k)

(defn undefcomponent!
  "Remove component `k` from the global registry."
  [k]
  (swap! *components* dissoc k)
  :ok)

(defn defsignal
  "Register a custom lifecycle signal `sig-kw`.
   `spec`: `{:order :topological | :reverse | :parallel | :parallel-topological}`."
  ([sig-kw] (defsignal sig-kw {:order :topological}))
  ([sig-kw spec]
   (swap! *signals* assoc sig-kw (merge {:name sig-kw :order :topological} (or spec {})))
   sig-kw))

(defn signal-spec
  "Look up signal metadata for `sig-kw`."
  [sig-kw]
  (or (get @*signals* sig-kw) {:name sig-kw :order :topological}))

(defn registered-schemas
  "Return `{k schema}` across all registered components (for `rig.graph/check`)."
  []
  (reduce-kv (fn [acc k sp]
               (if (:schema sp) (assoc acc k (:schema sp)) acc))
             {}
             @*components*))

;; ── Component Spec & Config Normalization ────────────────────────────────────

(defn- lookup-registered [comps k raw-cfg hierarchy]
  (let [explicit-type (when (map? raw-cfg) (:rig/type raw-cfg))]
    (or (when explicit-type (get comps explicit-type))
        (get comps k)
        (when (vector? k) (some #(get comps %) k))
        (some (fn [[rk sp]]
                (when (graph/key-isa? k rk hierarchy) sp))
              (seq comps))
        {})))

(defn resolve-spec
  "Merge registered component hooks with any inline `:rig/*` hooks on `raw-cfg`."
  ([k raw-cfg] (resolve-spec k raw-cfg {}))
  ([k raw-cfg opts]
   (let [comps (merge @*components* (or (:components opts) {}))
         reg (lookup-registered comps k raw-cfg (:hierarchy opts))
         vm-base (cond
                   (and (map? raw-cfg) (some? (:rig/vm raw-cfg))) (vm/component-spec (:rig/vm raw-cfg))
                   (and (map? raw-cfg) (some? (:rig/proc raw-cfg))) (proc/component-spec (:rig/proc raw-cfg))
                   :else {})
         inline (if (map? raw-cfg)
                  (cond-> {}
                    (contains? raw-cfg :rig/schema) (assoc :schema (:rig/schema raw-cfg))
                    (contains? raw-cfg :rig/realm) (assoc :realm (:rig/realm raw-cfg))
                    (contains? raw-cfg :rig/supervise) (assoc :supervise (:rig/supervise raw-cfg))
                    (contains? raw-cfg :rig/optional?) (assoc :optional? (:rig/optional? raw-cfg))
                    (contains? raw-cfg :rig/pre-start) (assoc :pre-start (:rig/pre-start raw-cfg))
                    (contains? raw-cfg :rig/start) (assoc :start (:rig/start raw-cfg))
                    (contains? raw-cfg :rig/post-start) (assoc :post-start (:rig/post-start raw-cfg))
                    (contains? raw-cfg :rig/reload) (assoc :reload (:rig/reload raw-cfg))
                    (contains? raw-cfg :rig/suspend) (assoc :suspend (:rig/suspend raw-cfg))
                    (contains? raw-cfg :rig/resume) (assoc :resume (:rig/resume raw-cfg))
                    (contains? raw-cfg :rig/freeze) (assoc :freeze (:rig/freeze raw-cfg))
                    (contains? raw-cfg :rig/thaw) (assoc :thaw (:rig/thaw raw-cfg))
                    (contains? raw-cfg :rig/snapshot) (assoc :snapshot (:rig/snapshot raw-cfg))
                    (contains? raw-cfg :rig/stop) (assoc :stop (:rig/stop raw-cfg))
                    (contains? raw-cfg :rig/health) (assoc :health (:rig/health raw-cfg))
                    (contains? raw-cfg :rig/view) (assoc :view (:rig/view raw-cfg))
                    (contains? raw-cfg :rig/restart-policy) (assoc :restart-policy (:rig/restart-policy raw-cfg))
                    (contains? raw-cfg :rig/signals) (assoc :signals (:rig/signals raw-cfg))
                    (contains? raw-cfg :rig/node) (assoc :node (:rig/node raw-cfg))
                    (contains? raw-cfg :rig/role) (assoc :role (:rig/role raw-cfg))
                    (contains? raw-cfg :rig/rpc) (assoc :rpc (:rig/rpc raw-cfg)))
                  {})
         merged-signals (merge (or (:signals vm-base) {}) (or (:signals reg) {}) (or (:signals inline) {}))
         merged-rpc (merge (or (:rpc vm-base) {}) (or (:rpc reg) {}) (or (:rpc inline) {}))]
     (assoc (merge vm-base reg inline) :signals merged-signals :rpc merged-rpc))))

(defn clean-config
  "Strip `:rig/*` lifecycle metadata keys from `raw-cfg` so component `:start`
   receives clean domain config (or `:rig/config` if explicitly wrapped)."
  [raw-cfg]
  (cond
    (and (map? raw-cfg) (contains? raw-cfg :rig/config))
    (:rig/config raw-cfg)

    (map? raw-cfg)
    (apply dissoc raw-cfg (seq META-KEYS))

    :else raw-cfg))

;; ── Reference & Capability Attenuation Injection ─────────────────────────────

(defn- apply-path [val path]
  (if (and (seq path) (or (map? val) (vector? val)))
    (get-in val path)
    val))

(defn- attenuate-instance [target-k target-inst target-spec cap-spec consumer-k opts]
  (let [view-fn (:view target-spec)
        root-kp (:root-keypair opts)]
    (cond
      (fn? view-fn)
      (let [v (view-fn target-inst cap-spec {:consumer consumer-k :target target-k :keypair root-kp})]
        (if (= v :denied)
          (throw (ex-info (str "capability denied for " consumer-k " -> " target-k)
                          {:type :rig/cap-denied :consumer consumer-k :target target-k :cap cap-spec}))
          v))

      (and (map? cap-spec) (:biscuit cap-spec) root-kp)
      (let [tok (bc/authority (:private root-kp)
                              (pr-str {:consumer consumer-k
                                       :target target-k
                                       :cap (:biscuit cap-spec)
                                       :issued-ms (now-ms)}))]
        {:rig/handle target-inst
         :rig/cap (:biscuit cap-spec)
         :rig/biscuit tok
         :rig/public-key (:public root-kp)})

      :else
      {:rig/handle target-inst :rig/cap cap-spec :rig/target target-k})))

(defn resolve-inputs
  "Resolve all `ref`, `cap`, and `refset` nodes inside component `k`'s config
   against currently running `instances` (and optional `parent-instances`)."
  [k raw-cfg expanded instances specs opts]
  (let [h (:hierarchy opts)
        parent-insts (or (:parent-instances opts) {})
        parent-specs (or (:parent-specs opts) {})
        find-target (fn [tk]
                      (cond
                        (contains? instances tk) [tk (get instances tk) (get specs tk)]
                        (contains? parent-insts tk) [tk (get parent-insts tk) (get parent-specs tk)]
                        :else
                        (let [ms (graph/matching-keys expanded tk h)
                              mk (first ms)]
                          (when (and mk (contains? instances mk))
                            [mk (get instances mk) (get specs mk)]))))]
    (graph/walk-data
     (fn [node]
       (cond
         (graph/ref? node)
         (let [found (find-target (:key node))]
           (if-not found
             (throw (ex-info (str "unresolved ref " (pr-str (:key node)) " from " (pr-str k))
                             {:type :rig/unresolved-ref :from k :target (:key node)}))
             (apply-path (nth found 1) (:path node))))

         (graph/cap? node)
         (let [found (find-target (:key node))]
           (if-not found
             (throw (ex-info (str "unresolved cap ref " (pr-str (:key node)) " from " (pr-str k))
                             {:type :rig/unresolved-ref :from k :target (:key node)}))
             (let [[tk inst sp] found
                   view (attenuate-instance tk inst sp (:cap node) k opts)]
               (apply-path view (:path node)))))

         (graph/refset? node)
         (let [ms (remove #(= % k) (graph/matching-keys expanded (:key node) h))]
           (mapv (fn [mk] (get instances mk)) (filter #(contains? instances %) ms)))

         :else node))
     (clean-config raw-cfg))))

;; ── Plugin Middleware Pipeline ───────────────────────────────────────────────

(defn- run-plugins [plugins hook-kw ctx]
  (reduce (fn [c p]
            (let [f (get p hook-kw)]
              (if (fn? f)
                (or (f c) c)
                c)))
          ctx
          (or plugins [])))

;; ── Realm Lifecycle Helpers ──────────────────────────────────────────────────

(defn- run-component-start [spec cfg]
  (let [exec! (fn []
                (when (fn? (:pre-start spec))
                  ((:pre-start spec) cfg))
                (let [inst (if (fn? (:start spec))
                             ((:start spec) cfg)
                             cfg)]
                  (if (fn? (:post-start spec))
                    ((:post-start spec) inst cfg)
                    inst)))]
    (if (= :isolated (:realm spec))
      (let [meta (ec.realm/run-isolated {:return-meta? true} exec!)]
        {:instance (:result meta) :realm-id (:realm-id meta)})
      {:instance (exec!) :realm-id nil})))

(defn reap-realm!
  "Reap an isolated component Realm by id (O(1) memory/atom/view/fiber cleanup)."
  [realm-id]
  (when (some? realm-id)
    (try (ec.system.process/reap-realm realm-id) (catch _ nil)))
  :ok)

;; ── Single-Component Start & Stop (with CL Conditions/Restarts) ──────────────

(defn stop-one!
  "Stop a single component `k` cleanly and reap its Realm if isolated."
  [k spec instance realm-id plugins]
  (let [t0 (now-ms)
        ctx0 (run-plugins plugins :pre-signal {:signal :stop :key k :instance instance :at t0})
        err (try
              (when (fn? (:stop spec))
                ((:stop spec) instance))
              nil
              (catch e e))]
    (reap-realm! realm-id)
    (run-plugins plugins :post-signal
                 (assoc ctx0 :ok (nil? err) :error err :ms (- (now-ms) t0)))
    {:key k :ok (nil? err) :error err :reaped-realm realm-id :ms (- (now-ms) t0)}))

(defn start-one!
  "Start component `k` with schema validation, plugins, Realm isolation, and
   resumable Common Lisp restarts (`:retry`, `:reconfigure`, `:use-value`,
   `:skip`, `:rollback`)."
  [k spec resolved-cfg plugins]
  (loop [cfg resolved-cfg attempt 1]
    (let [t0 (now-ms)
          base-ctx {:signal :start :key k :config cfg :attempt attempt :at t0}
          res (try
                (let [ctx0 (run-plugins plugins :pre-signal base-ctx)
                      cfg1 (or (:config ctx0) cfg)
                      sch-errs (graph/validate-schema (:schema spec) cfg1)]
                  (when (seq sch-errs)
                    (throw (ex-info (str "schema violation for " k ": " (pr-str sch-errs))
                                    {:type :rig/schema-violation :key k :errors sch-errs})))
                  (let [out (run-component-start spec cfg1)]
                    {:ok true :ctx ctx0 :config cfg1 :instance (:instance out) :realm-id (:realm-id out)}))
                (catch e
                  {:ok false :ctx base-ctx :config cfg :error e}))
          ctx0 (:ctx res)
          cfg1 (:config res)]
      (if (:ok res)
        (do
          (run-plugins plugins :post-signal
                       (assoc ctx0 :ok true :instance (:instance res)
                              :realm-id (:realm-id res) :ms (- (now-ms) t0)))
          {:status :started
           :key k
           :config cfg1
           :instance (:instance res)
           :realm-id (:realm-id res)
           :ms (- (now-ms) t0)})
        (let [err (:error res)
              has-handler? (seq (conds/current-handlers))]
          (run-plugins plugins :post-signal
                       (assoc ctx0 :ok false :error err :ms (- (now-ms) t0)))
          (if has-handler?
            (let [decision
                  (conds/with-restarts
                    {:retry       (fn [] {:action :retry :config cfg1})
                     :reconfigure (fn [new-cfg] {:action :retry :config new-cfg})
                     :use-value   (fn [v] {:action :use-value :value v})
                     :skip        (fn [] {:action :skip})
                     :rollback    (fn [] {:action :rollback :error err})}
                    (fn []
                      (conds/signal-condition
                       {:type :rig/signal-failed
                        :signal :start
                        :key k
                        :config cfg1
                        :attempt attempt
                        :optional? (boolean (:optional? spec))
                        :error err})))]
              (case (:action decision)
                :retry     (recur (:config decision) (inc attempt))
                :use-value {:status :started :key k :config cfg1 :instance (:value decision) :realm-id nil :ms (- (now-ms) t0)}
                :skip      {:status :skipped :key k :config cfg1 :instance nil :realm-id nil :error err :ms (- (now-ms) t0)}
                {:status :failed :key k :config cfg1 :error (or (:error decision) err) :ms (- (now-ms) t0)}))
            (if (:optional? spec)
              {:status :skipped :key k :config cfg1 :instance nil :realm-id nil :error err :ms (- (now-ms) t0)}
              {:status :failed :key k :config cfg1 :error err :ms (- (now-ms) t0)})))))))

;; ── Parallel Fiber Level Executor ────────────────────────────────────────────

(defn- run-level! [ks f parallel?]
  (if (or (not parallel?) (<= (count ks) 1) (seq (conds/current-handlers)))
    (mapv f ks)
    (let [parent (ec.system.process/self)
          tag (ec.system.process/make-ref)
          n (count ks)]
      (doseq [idx (range n)]
        (let [k (nth ks idx)]
          (spawn
           (fn []
             (let [r (try (f k) (catch e {:status :failed :key k :error e}))]
               (ec.system.process/send parent [tag idx r]))))))
      (let [collected (loop [i 0 acc {}]
                        (if (>= i n)
                          acc
                          (let [[idx r] (receive
                                          [t j v] :when (= t tag) [j v])]
                            (recur (inc i) (assoc acc idx r)))))]
        (mapv #(get collected %) (range n))))))

;; ── System-Wide Signal Execution ─────────────────────────────────────────────

(defn start-graph!
  "Boot an expanded `config` level-by-level (parallel fibers within each level),
   rolling back in strict reverse topological order if any required component fails.

   Returns a live system map `{:config :order :levels :instances :resolved :specs :realms :hashes :status :plugins :opts}`."
  ([expanded] (start-graph! expanded {}))
  ([expanded opts]
   (let [topo (graph/topo-levels expanded opts)]
     (when-not (:ok topo)
       (throw (ex-info (str "cannot start cyclic rig: " (pr-str (:nodes topo))) topo)))
     (let [levels (:levels topo)
           order (:order topo)
           plugins (vec (concat (or (:rig/plugins expanded) []) (or (:plugins opts) [])))
           parallel? (if (contains? opts :parallel?) (boolean (:parallel? opts)) true)
           specs (reduce (fn [acc k]
                           (assoc acc k (resolve-spec k (get expanded k) opts)))
                         {}
                         order)
           hashes (reduce (fn [acc k]
                            (assoc acc k (graph/config-hash (get expanded k))))
                          {}
                          order)]
       (loop [rem-levels levels
              started []
              instances {}
              resolved {}
              realms {}
              statuses {}]
         (if (empty? rem-levels)
           {:config expanded
            :order order
            :levels levels
            :instances instances
            :resolved resolved
            :specs specs
            :realms realms
            :hashes hashes
            :statuses statuses
            :frozen #{}
            :snapshots {}
            :plugins plugins
            :opts opts}
           (let [lvl (first rem-levels)
                 lvl-results
                 (run-level!
                  lvl
                  (fn [k]
                    (let [sp (get specs k)
                          rcfg (try
                                 {:ok (resolve-inputs k (get expanded k) expanded instances specs opts)}
                                 (catch e {:error e}))]
                      (if (:error rcfg)
                        {:status :failed :key k :error (:error rcfg)}
                        (start-one! k sp (:ok rcfg) plugins))))
                  parallel?)
                 failed (first (filter #(= :failed (:status %)) lvl-results))]
             (if failed
               ;; Clean reverse-topological rollback of everything started so far
               (let [lvl-ok (filter #(= :started (:status %)) lvl-results)
                     all-inst (reduce (fn [m r] (assoc m (:key r) (:instance r))) instances lvl-ok)
                     all-realms (reduce (fn [m r] (if (:realm-id r) (assoc m (:key r) (:realm-id r)) m)) realms lvl-ok)
                     all-started (into started (mapv :key lvl-ok))
                     rolled (mapv (fn [rk]
                                    (stop-one! rk (get specs rk) (get all-inst rk) (get all-realms rk) plugins)
                                    rk)
                                  (reverse all-started))]
                 (throw (ex-info (str "rig start failed at " (pr-str (:key failed)) ": " (:error failed))
                                 {:type :rig/start-failed
                                  :key (:key failed)
                                  :error (:error failed)
                                  :rolled-back rolled})))
               (let [next-inst (reduce (fn [m r]
                                         (if (= :started (:status r))
                                           (assoc m (:key r) (:instance r))
                                           m))
                                       instances lvl-results)
                     next-res (reduce (fn [m r] (assoc m (:key r) (:config r))) resolved lvl-results)
                     next-realms (reduce (fn [m r]
                                           (if (:realm-id r) (assoc m (:key r) (:realm-id r)) m))
                                         realms lvl-results)
                     next-st (reduce (fn [m r]
                                       (assoc m (:key r) {:state (:status r) :ms (:ms r) :error (:error r)}))
                                     statuses lvl-results)
                     next-started (into started (keep #(when (= :started (:status %)) (:key %)) lvl-results))]
                 (recur (subvec rem-levels 1) next-started next-inst next-res next-realms next-st))))))))))

(defn stop-graph!
  "Stop all running components in `sys` in reverse topological order and reap all Realms."
  [sys]
  (let [order (reverse (or (:order sys) []))
        plugins (:plugins sys)
        results (mapv (fn [k]
                        (if (contains? (:instances sys) k)
                          (stop-one! k (get (:specs sys) k)
                                     (get (:instances sys) k)
                                     (get (:realms sys) k)
                                     plugins)
                          {:key k :ok true :skipped true}))
                      order)]
    (assoc sys
           :instances {}
           :realms {}
           :frozen #{}
           :statuses (reduce (fn [m k] (assoc m k {:state :stopped})) {} (:order sys))
           :stop-results results)))

(defn- call-signal-handler [sig-kw hfn inst cfg args]
  (case sig-kw
    :health  (hfn inst)
    :suspend (hfn inst)
    :stop    (hfn inst)
    (try
      (hfn inst cfg args)
      (catch e
        (if (and (string? (str e)) (includes? (str e) "FunctionClauseError"))
          (try
            (hfn inst cfg)
            (catch e2
              (if (includes? (str e2) "FunctionClauseError")
                (hfn inst)
                (throw e2))))
          (throw e))))))

(defn send-signal!
  "Broadcast an arbitrary signal `sig-kw` (`:health`, `:suspend`, `:resume`, `:stop`,
   or any custom `defsignal`) across `sys` in the signal's declared traversal order.
   Returns `{:signal sig-kw :results {k result} :system updated-sys}`."
  ([sys sig-kw] (send-signal! sys sig-kw {}))
  ([sys sig-kw args]
   (let [sspec (signal-spec sig-kw)
         order-mode (:order sspec)
         plugins (:plugins sys)
         ks (case order-mode
              :reverse (vec (reverse (or (:order sys) [])))
              (vec (or (:order sys) [])))
         invoke-one
         (fn [k]
           (let [sp (get (:specs sys) k)
                 inst (get (:instances sys) k)
                 cfg (get (:resolved sys) k)
                 hfn (or (get sp sig-kw) (get-in sp [:signals sig-kw]))
                 t0 (now-ms)
                 ctx0 (run-plugins plugins :pre-signal {:signal sig-kw :key k :instance inst :config cfg :at t0})]
             (if-not (fn? hfn)
               (let [default-v (if (= sig-kw :health) :healthy inst)]
                 (run-plugins plugins :post-signal (assoc ctx0 :ok true :result default-v :ms 0))
                 {:key k :ok true :result default-v :unchanged? true})
               (let [r (try {:ok true :result (call-signal-handler sig-kw hfn inst cfg args)}
                            (catch e {:ok false :error e}))]
                 (run-plugins plugins :post-signal (assoc ctx0 :ok (:ok r) :result (:result r) :error (:error r) :ms (- (now-ms) t0)))
                 (assoc r :key k :ms (- (now-ms) t0))))))
         outs (if (= order-mode :parallel)
                (run-level! ks invoke-one true)
                (mapv invoke-one ks))
         res-map (reduce (fn [m o] (assoc m (:key o) (if (:ok o) (:result o) {:error (:error o)}))) {} outs)
         next-insts (if (contains? #{:suspend :resume} sig-kw)
                      (reduce (fn [m o] (if (:ok o) (assoc m (:key o) (:result o)) m))
                              (:instances sys) outs)
                      (:instances sys))]
     {:signal sig-kw
      :results res-map
      :details outs
      :system (assoc sys :instances next-insts)})))

;; ── Component Freezing & Content-Addressed Snapshots ─────────────────────────

(defn snapshot-one
  "Capture a portable, content-addressed SHA-256 snapshot of component `k`
   without stopping or mutating it. Uses optional `:snapshot` hook if defined."
  [sys k]
  (when-not (contains? (:specs sys) k)
    (throw (ex-info (str "unknown component for snapshot: " (pr-str k))
                    {:type :rig/unknown-component :key k})))
  (let [sp (get-in sys [:specs k])
        inst (get-in sys [:instances k])
        rcfg (get-in sys [:resolved k])
        st (if (fn? (:snapshot sp))
             ((:snapshot sp) inst)
             inst)]
    {:id (gen-snap-id)
     :key k
     :digest (graph/config-hash {:key k :state st :config rcfg})
     :state st
     :config rcfg
     :frozen? (contains? (or (:frozen sys) #{}) k)
     :at (now-ms)}))

(defn freeze-one!
  "Freeze component `k` in place: invokes optional `:freeze` (or `:suspend`) hook,
   captures a content-addressed SHA-256 snapshot, pins `k` against `sync!`
   restarts (unless `:force? true`) and supervisor restarts, and marks status `:frozen`.
   Returns `{:system next-sys :snapshot snap :key k :frozen? true}`."
  ([sys k] (freeze-one! sys k {}))
  ([sys k opts]
   (when-not (contains? (:specs sys) k)
     (throw (ex-info (str "unknown component for freeze!: " (pr-str k))
                     {:type :rig/unknown-component :key k})))
   (let [t0 (now-ms)
         plugins (:plugins sys)
         sp (get-in sys [:specs k])
         inst (get-in sys [:instances k])
         rcfg (get-in sys [:resolved k])
         ctx0 (run-plugins plugins :pre-signal {:signal :freeze :key k :instance inst :at t0})
         frozen-val (cond
                      (fn? (:freeze sp)) ((:freeze sp) inst)
                      (fn? (:suspend sp)) ((:suspend sp) inst)
                      :else inst)
         snap-state (if (fn? (:snapshot sp))
                      ((:snapshot sp) frozen-val)
                      frozen-val)
         now (now-ms)
         snap {:id (gen-snap-id)
               :key k
               :digest (graph/config-hash {:key k :state snap-state :config rcfg})
               :state snap-state
               :config rcfg
               :frozen? true
               :reason (:reason opts)
               :at now}
         ms (- now t0)
         next-sys (-> sys
                      (assoc-in [:instances k] frozen-val)
                      (assoc :frozen (conj (or (:frozen sys) #{}) k))
                      (assoc-in [:snapshots (:id snap)] snap)
                      (assoc-in [:statuses k] {:state :frozen
                                               :snapshot-id (:id snap)
                                               :digest (:digest snap)
                                               :reason (:reason opts)
                                               :at now
                                               :ms ms}))]
     (run-plugins plugins :post-signal
                  (assoc ctx0 :ok true :snapshot-id (:id snap) :digest (:digest snap) :ms ms))
     {:system next-sys :snapshot snap :key k :frozen? true})))

(defn thaw-one!
  "Thaw a frozen component `k` back into active `:started` state, optionally
   restoring from a saved `:snapshot` (snapshot map or snapshot-id string).
   Invokes `:thaw` (or `:resume`) hook when defined.
   Returns `{:system next-sys :instance inst :key k :frozen? false :thawed-from snap-id}`."
  ([sys k] (thaw-one! sys k {}))
  ([sys k opts]
   (when-not (contains? (:specs sys) k)
     (throw (ex-info (str "unknown component for thaw!: " (pr-str k))
                     {:type :rig/unknown-component :key k})))
   (let [t0 (now-ms)
         plugins (:plugins sys)
         sp (get-in sys [:specs k])
         inst (get-in sys [:instances k])
         snap-opt (:snapshot opts)
         snap (cond
                (map? snap-opt) snap-opt
                (string? snap-opt) (get-in sys [:snapshots snap-opt])
                :else nil)
         source-val (if snap (:state snap) inst)
         old-rcfg (get-in sys [:resolved k])
         cfg (or (:config opts) (:config snap) old-rcfg)
         ctx0 (run-plugins plugins :pre-signal {:signal :thaw :key k :instance source-val :at t0})
         thawed-inst (cond
                       (fn? (:thaw sp)) ((:thaw sp) source-val cfg)
                       (fn? (:resume sp)) ((:resume sp) source-val cfg old-rcfg)
                       :else source-val)
         ms (- (now-ms) t0)
         next-sys (-> sys
                      (assoc-in [:instances k] thawed-inst)
                      (assoc :frozen (disj (or (:frozen sys) #{}) k))
                      (assoc-in [:statuses k] {:state :started
                                               :thawed-from (:id snap)
                                               :ms ms}))]
     (run-plugins plugins :post-signal
                  (assoc ctx0 :ok true :instance thawed-inst :snapshot-id (:id snap) :ms ms))
     {:system next-sys :instance thawed-inst :key k :frozen? false :thawed-from (:id snap)})))

;; ── O(Delta) Live Reconciliation (`plan-delta`, `reconcile!`) ────────────────

(defn plan-delta
  "Compute a speculative O(Delta) reconciliation plan between live `sys` and `new-expanded`
   without mutating any running component. Frozen components are pinned under `:frozen`
   unless `{:force? true}` is supplied."
  ([sys new-expanded] (plan-delta sys new-expanded (:opts sys)))
  ([sys new-expanded opts]
   (let [d (graph/diff-configs (:config sys) new-expanded opts)
         frozen-set (if (:force? opts) #{} (or (:frozen sys) #{}))
         specs (reduce (fn [m k] (assoc m k (resolve-spec k (get new-expanded k) opts)))
                       {}
                       (graph/component-keys new-expanded))
         pinned (vec (filter frozen-set (concat (:stop d) (:affected d))))
         stops (vec (remove frozen-set (:stop d)))
         active-affected (vec (remove frozen-set (:affected d)))
         reloads (vec (filter #(fn? (:reload (get specs %))) active-affected))
         restarts (vec (remove #(fn? (:reload (get specs %))) active-affected))]
     {:start (:start d)
      :stop stops
      :reload reloads
      :restart restarts
      :frozen pinned
      :unchanged (:unchanged d)})))

(defn reconcile!
  "Apply an O(Delta) hot-reload transition from live `sys` to `new-expanded`:
     - `:unchanged` components stay running untouched!
     - `:frozen` components remain strictly pinned unless `{:force? true}` is set!
     - `:reload` components invoke `(reload-fn inst new-cfg old-cfg)` in place
       (falling back to clean stop+start if it returns `:restart`).
     - `:restart` components stop in reverse order and start in topological order.
     - `:stop` components stop and reap their Realms.
     - `:start` components boot in topological order."
  ([sys new-expanded] (reconcile! sys new-expanded (:opts sys)))
  ([sys new-expanded opts]
   (let [topo (graph/topo-levels new-expanded opts)]
     (when-not (:ok topo)
       (throw (ex-info (str "cannot reconcile cyclic rig: " (pr-str (:nodes topo))) topo)))
     (let [p (plan-delta sys new-expanded opts)
           plugins (vec (concat (or (:rig/plugins new-expanded) []) (or (:plugins opts) [])))
           new-order (:order topo)
           new-specs (reduce (fn [m k] (assoc m k (resolve-spec k (get new-expanded k) opts)))
                             {} new-order)
           new-hashes (reduce (fn [m k] (assoc m k (graph/config-hash (get new-expanded k))))
                              {} new-order)
           ;; 1. Stop removed + restart keys in reverse old order
           to-stop-set (set (concat (:stop p) (:restart p)))
           stop-seq (vec (filter to-stop-set (reverse (or (:order sys) []))))
           _ (doseq [k stop-seq]
               (when (contains? (:instances sys) k)
                 (stop-one! k (get (:specs sys) k) (get (:instances sys) k) (get (:realms sys) k) plugins)))
           inst1 (apply dissoc (:instances sys) stop-seq)
           realms1 (apply dissoc (:realms sys) stop-seq)
           ;; 2. Walk new-order: reload or start affected/added keys
           need-reload (set (:reload p))
           need-start (set (concat (:start p) (:restart p)))
           final
           (reduce
            (fn [acc k]
              (let [sp (get new-specs k)]
                (cond
                  (contains? need-reload k)
                  (let [t0 (now-ms)
                        new-rcfg (resolve-inputs k (get new-expanded k) new-expanded (:instances acc) new-specs opts)
                        old-rcfg (get (:resolved sys) k)
                        old-inst (get (:instances acc) k)
                        ctx0 (run-plugins plugins :pre-signal {:signal :reload :key k :instance old-inst :config new-rcfg :at t0})
                        reloaded ((:reload sp) old-inst new-rcfg old-rcfg)]
                    (if (= reloaded :restart)
                      (do
                        (stop-one! k (get (:specs sys) k) old-inst (get (:realms acc) k) plugins)
                        (let [r (start-one! k sp new-rcfg plugins)]
                          (when (= :failed (:status r))
                            (throw (ex-info (str "rig reconcile restart failed at " k) r)))
                          (-> acc
                              (assoc-in [:instances k] (:instance r))
                              (assoc-in [:resolved k] (:config r))
                              (assoc-in [:realms k] (:realm-id r))
                              (assoc-in [:statuses k] {:state (:status r) :ms (:ms r)})
                              (update :actually-restarted conj k))))
                      (do
                        (run-plugins plugins :post-signal (assoc ctx0 :ok true :instance reloaded :ms (- (now-ms) t0)))
                        (-> acc
                            (assoc-in [:instances k] reloaded)
                            (assoc-in [:resolved k] new-rcfg)
                            (assoc-in [:statuses k] {:state :reloaded :ms (- (now-ms) t0)})
                            (update :actually-reloaded conj k)))))

                  (contains? need-start k)
                  (let [new-rcfg (resolve-inputs k (get new-expanded k) new-expanded (:instances acc) new-specs opts)
                        r (start-one! k sp new-rcfg plugins)]
                    (when (= :failed (:status r))
                      (throw (ex-info (str "rig reconcile start failed at " k) r)))
                    (-> acc
                        (assoc-in [:instances k] (:instance r))
                        (assoc-in [:resolved k] (:config r))
                        (assoc-in [:realms k] (:realm-id r))
                        (assoc-in [:statuses k] {:state (:status r) :ms (:ms r)})))

                  :else
                  acc)))
            {:instances inst1
             :resolved (:resolved sys)
             :realms realms1
             :statuses (:statuses sys)
             :actually-reloaded []
             :actually-restarted []}
            new-order)
           next-frozen (if (:force? opts) #{} (or (:frozen sys) #{}))]
       (assoc sys
              :config new-expanded
              :order new-order
              :levels (:levels topo)
              :instances (:instances final)
              :resolved (:resolved final)
              :specs new-specs
              :realms (:realms final)
              :hashes new-hashes
              :statuses (:statuses final)
              :frozen next-frozen
              :snapshots (or (:snapshots sys) {})
              :plugins plugins
              :last-plan (assoc p
                                :reloaded (:actually-reloaded final)
                                :restarted (vec (concat (:restart p) (:actually-restarted final)))))))))
