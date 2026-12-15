;; rig.sim — Deterministic Simulation Testing (DST) & Chaos Fault Injection
;;
;; Tests real `rig` application topologies deterministically from a single seed:
;;   - Injects deterministic faults (`:crash`, `:fail-once`, `:reconcile`,
;;     `:signal`, `:random-crashes`) against a virtual clock.
;;   - Verifies DAG-aware OTP recovery, resumable condition restarts, O(Delta)
;;     reconciliation, and zero leaked isolated Realms on teardown.
;;   - Same `:seed` -> exact same execution trace every run.

(ns ^:native rig.sim
  "Deterministic fault-injection and chaos simulation runner for rig systems."
  (:require [ec.core.conditions :as conds]
            [rig.graph :as graph]
            [rig.signal :as sig]
            [rig.supervisor :as sup]))

(defn- lcg-next [state]
  (mod (+ (* 1664525 state) 1013904223) 4294967296))

(defn- deterministic-pick [seed-atom coll]
  (let [n (count coll)]
    (when (> n 0)
      (let [nxt (swap! seed-atom lcg-next)]
        (nth coll (mod nxt n))))))

(defn- inject-fail-once-plugin [fail-once-keys fired-atom trace-atom vclock]
  (let [targets (set (or fail-once-keys []))]
    {:name :rig.sim/fail-once
     :pre-signal
     (fn [ctx]
       (let [k (:key ctx)]
         (when (and (= :start (:signal ctx))
                    (contains? targets k)
                    (not (contains? @fired-atom k)))
           (swap! fired-atom conj k)
           (swap! trace-atom conj {:tick @vclock :event :injected-fail-once :key k})
           (throw (ex-info (str "sim injected fail-once on " k)
                           {:type :rig.sim/fault :key k}))))
       ctx)}))

(defn simulate
  "Run a deterministic simulation of `config` under a seeded virtual clock and
   fault schedule.

   `opts`:
     :seed             — integer PRNG seed (default 42)
     :profile          — active config profile (default :test)
     :env              — optional env map
     :faults           — vector of fault descriptors:
                           {:at tick :crash :comp-key}
                           {:at tick :reconcile new-config}
                           {:at tick :signal :health}
                           {:fail-once :comp-key}
                           {:random-crashes n}
     :auto-retry?      — automatically invoke `:retry` restart on `:fail-once` (default true)
     :default-strategy — supervisor strategy when component omits `:supervise` (default :rest-for-one)
     :max-restarts     — supervisor restart intensity cap (default 5)
     :verify           — optional `(fn [sys trace] ...)` assertion callback

   Returns `{:ok bool :seed int :trace [...] :restarts {...} :leaked-realms [...] :verify-result ...}`."
  ([config] (simulate config {}))
  ([config opts]
   (let [seed (or (:seed opts) 42)
         seed-atom (atom seed)
         vclock (atom 0)
         trace (atom [])
         fired-once (atom #{})
         faults (vec (or (:faults opts) []))
         fail-once-keys (keep :fail-once faults)
         auto-retry? (if (contains? opts :auto-retry?) (boolean (:auto-retry? opts)) true)
         fail-plugin (inject-fail-once-plugin fail-once-keys fired-once trace vclock)
         exp (graph/expand config (select-keys opts [:profile :env :modules]))
         sim-opts (merge (select-keys opts [:profile :env :modules :components :hierarchy :root-keypair])
                         {:parallel? false
                          :plugins (conj (vec (or (:plugins opts) [])) fail-plugin)})
         run-boot! (fn []
                     (if auto-retry?
                       (conds/with-condition-handler
                         (fn [c restarts]
                           (if (and (= :rig/signal-failed (:type c))
                                    (< (or (:attempt c) 1) 3)
                                    (:retry restarts))
                             (do
                               (swap! trace conj {:tick @vclock :event :condition-retry :key (:key c)})
                               [:invoke :retry])
                             [:invoke :rollback]))
                         (fn [] (sig/start-graph! exp sim-opts)))
                       (sig/start-graph! exp sim-opts)))]
     (try
       (let [sys0 (run-boot!)
             _ (swap! trace conj {:tick @vclock :event :started :order (:order sys0)})
             sys-atom (atom sys0)
             sup-state (atom {:restarts {} :history [] :escalated []})
             sup-opts {:default-strategy (or (:default-strategy opts) :rest-for-one)
                       :max-restarts (or (:max-restarts opts) 5)
                       :window-ms 60000
                       :on-event (fn [ev]
                                   (swap! trace conj (assoc ev :tick @vclock :event (:type ev))))}
             ;; Expand random crashes deterministically using seeded PRNG
             order-ks (vec (:order sys0))
             scheduled
             (sort-by #(or (:at %) 0)
                      (mapcat (fn [f]
                                (cond
                                  (:fail-once f) []
                                  (:random-crashes f)
                                  (mapv (fn [i]
                                          {:at (inc i)
                                           :crash (deterministic-pick seed-atom order-ks)})
                                        (range (:random-crashes f)))
                                  :else [f]))
                              faults))]
         (try
           (doseq [f scheduled]
             (reset! vclock (max (inc @vclock) (or (:at f) (inc @vclock))))
             (cond
               (:crash f)
               (let [k (:crash f)]
                 (swap! trace conj {:tick @vclock :event :inject-crash :key k})
                 (sup/recover-component! sys-atom sup-state k :sim-crash
                                         (assoc sup-opts :now-ms (* 1000 @vclock))))

               (:reconcile f)
               (let [new-exp (graph/expand (:reconcile f) (select-keys opts [:profile :env :modules]))
                     next-sys (sig/reconcile! @sys-atom new-exp sim-opts)]
                 (reset! sys-atom next-sys)
                 (swap! trace conj {:tick @vclock :event :reconciled :plan (:last-plan next-sys)}))

               (:signal f)
               (let [r (sig/send-signal! @sys-atom (:signal f))]
                 (reset! sys-atom (:system r))
                 (swap! trace conj {:tick @vclock :event :signal :signal (:signal f) :results (:results r)}))))
           (let [final-sys @sys-atom
                 verify-res (when (fn? (:verify opts))
                              ((:verify opts) final-sys @trace))
                 stopped (sig/stop-graph! final-sys)
                 leaked (vec (keys (or (:realms stopped) {})))]
             (swap! trace conj {:tick (inc @vclock) :event :stopped :leaked-realms leaked})
             {:ok (empty? leaked)
              :seed seed
              :trace @trace
              :restarts (:restarts @sup-state)
              :escalated (:escalated @sup-state)
              :leaked-realms leaked
              :verify-result verify-res})
           (catch e
             (try (sig/stop-graph! @sys-atom) (catch _ nil))
             {:ok false :seed seed :error e :trace @trace})))
       (catch e
         {:ok false :seed seed :error e :trace @trace})))))
