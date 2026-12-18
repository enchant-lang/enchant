(ns logic.math.synthesis
  "Round 3: Spec-Driven Resumable Program Synthesis (`hole!` × Multiverse × E-Graph × CL Restarts).

   Allows an incomplete Enchant program to execute with an explicit `(hole! spec)`
   expression. When execution reaches the hole, it signals a resumable Common Lisp /
   Smalltalk condition (`:math/synthesis-hole`). Inside `with-living-synthesizer`,
   the Living Mathematical Realm forks the Multiverse in microseconds, races
   candidate implementations + E-Graph superoptimizations against both concrete I/O
   examples and algebraic laws, seals the verified winner with a SHA-256 certificate,
   and resumes the suspended computation IN-FRAME with the synthesized function."
  (:require [compiler.egraph :as ceg]
            [datom.db.multiverse :as mv]
            [ec.core.conditions :as conds]
            [logic.math.realm :as realm]))

(def ^:private synth-counter (atom 0))

(defn- compile-candidate [params form]
  (let [sym (symbol (str "ec-synth-fn-" (swap! synth-counter inc)))]
    (eval (list 'defn sym params form))
    (eval sym)))

(defn- check-examples [f examples]
  (every? (fn [{:keys [in out]}]
            (try (= out (apply f in)) (catch Exception _ false)))
          examples))

(defn- check-laws [form laws rules]
  (if (empty? laws)
    true
    (every? (fn [law]
              (let [lhs (law form)
                    rhs (:expected law)]
                (cond
                  (fn? law) (true? (law form))
                  (and (map? law) (:lhs-fn law) (:rhs-fn law))
                  (:equiv? (ceg/equiv-forms? ((:lhs-fn law) form) ((:rhs-fn law) form)
                                             {:rules (or rules ceg/default-int-rules)}))
                  :else true)))
            laws)))

(defn synthesize
  "Race candidate ASTs inside the realm's zero-copy Multiverse against concrete
   `:examples` and algebraic `:laws`, then E-Graph-superoptimize the winner and
   seal it with a SHA-256 certificate in `realm`."
  [realm {:keys [name params examples candidates laws rules]
          :or {name "synth.hole" params ['x] rules ceg/default-int-rules}}]
  (let [t0 (System/monotonic_time :nanosecond)
        world (:multiverse realm)
        gid (swap! (:next-goal-id realm) inc)
        _ (mv/transact! world [[gid :id gid true]
                               [gid :status :open true]
                               [gid :goal name true]
                               [gid :proof nil true]
                               [gid :strategy nil true]])
        winner (atom nil)
        rejected (atom [])
        fork-us-acc (atom 0.0)]
    (loop [i 0]
      (when (and (< i (count candidates)) (nil? @winner))
        (let [cand-form (nth candidates i)
              tf0 (System/monotonic_time :nanosecond)
              br (mv/fork-branch world (str "synth-" i))
              tf1 (System/monotonic_time :nanosecond)
              _ (swap! fork-us-acc + (/ (- tf1 tf0) 1000.0))
              f (try (compile-candidate params cand-form) (catch Exception _ nil))
              ex-ok? (and (some? f) (check-examples f examples))
              law-ok? (and ex-ok?
                           (every? (fn [law]
                                     (cond
                                       (fn? law) (true? (law cand-form))
                                       (map? law) (:equiv? (ceg/equiv-forms?
                                                             ((:lhs law) cand-form)
                                                             ((:rhs law) cand-form)
                                                             {:rules rules}))
                                       :else true))
                                   (or laws [])))]
          (if law-ok?
            (let [sup (ceg/superoptimize cand-form {:rules rules})
                  best-form (:after sup)
                  best-fn (if (= best-form cand-form) f (compile-candidate params best-form))]
              (mv/branch-transact! br [[gid :status :proved true]
                                       [gid :proof best-form true]
                                       [gid :strategy :synthesized true]])
              (mv/speculative-commit! world br (fn [_] {:ok? true}))
              (let [cert (realm/certify-enchant! realm name best-form {:rules rules})]
                (reset! winner {:status :synthesized
                                :name name
                                :raw-winner cand-form
                                :form best-form
                                :fn best-fn
                                :cost-before (:cost-before sup)
                                :cost-after (:cost-after sup)
                                :proof (:proof sup)
                                :cert (:cert cert)
                                :goal-id gid})))
            (do
              (mv/discard-branch! br)
              (swap! rejected conj cand-form)
              (recur (inc i)))))))
    (let [dt-us (/ (- (System/monotonic_time :nanosecond) t0) 1000.0)
          tried (+ (count @rejected) (if @winner 1 0))]
      (if-let [w @winner]
        (assoc w
               :rejected-count (count @rejected)
               :branches-tried tried
               :avg-fork-us (/ @fork-us-acc (max 1 tried))
               :elapsed-us dt-us)
        {:status :failed
         :name name
         :rejected-count (count @rejected)
         :elapsed-us dt-us}))))

(defn hole!
  "Suspend live execution at an incomplete program hole, signaling `:math/synthesis-hole`
   with restarts `:supply-synthesized` and `:supply-value`. When invoked inside
   `with-living-synthesizer`, synthesis runs in-frame and execution continues seamlessly!"
  [spec args]
  (conds/with-restarts
    {:supply-synthesized (fn [synth-res] (apply (:fn synth-res) args))
     :supply-value       (fn [v] v)
     :abort              (fn [] (throw (ex-info "Aborted synthesis hole" {:spec (:name spec)})))}
    (fn []
      (conds/signal-condition {:type :math/synthesis-hole
                               :data {:spec spec :args args}
                               :message (str "Synthesis hole reached: " (or (:name spec) "anonymous"))}))))

(defn with-living-synthesizer
  "Execute `(thunk)` inside a resumable condition handler backed by `realm`.
   Whenever `(hole! spec args)` is encountered mid-execution, synthesizes & verifies
   a minimal implementation in the Multiverse and resumes execution in-frame!
   Returns `{:value result :synthesized [...]}`."
  [realm thunk]
  (let [log (atom [])]
    (let [v (conds/with-condition-handler
              (fn [cond _]
                (if (= :math/synthesis-hole (:type cond))
                  (let [spec (get-in cond [:data :spec])
                        res (synthesize realm spec)]
                    (swap! log conj res)
                    (if (= :synthesized (:status res))
                      [:invoke :supply-synthesized res]
                      [:invoke :abort]))
                  [:invoke :abort]))
              thunk)]
      {:value v :synthesized @log})))
