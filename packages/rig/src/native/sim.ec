;; rig.native.sim — Run the real `rig.native.core/step` against a fake machine.
;;
;; Two actors on the seeded event wheel of ec.system.concurrent.simulation:
;;   :rig  holds the world and calls `step` on every event
;;   :env  plays the operating system: it starts, stops, fails and crashes
;;         things, and independently checks that every order it receives is
;;         legal (an oracle that shares no code with the reconciler).
;; Messages between them arrive late and out of order (seeded jitter).

(ns ^:native rig.native.sim
  "Seeded simulation of the reconciler against a fault-injecting fake machine."
  (:require [ec.system.concurrent.simulation :as sim]
            [rig.native.core :as c]))

(defn- order-violations
  "Check each order against what the reconciler believed when it gave it.
   Restates the two safety rules without using the reconciler's own helpers:
   start only on needs that are up at the generation recorded; stop only
   what nothing live still stands on."
  [world actions now]
  (let [is (:is world)
        live #{:up :starting :stopping}]
    (vec (mapcat
          (fn [a]
            (let [k (:key a)]
              (cond
                (= :start (:do a))
                (keep (fn [n]
                        (when (or (not= :up (:status (get is n)))
                                  (not= (:gen (get is n)) (get (:deps (get is k)) n)))
                          {:violation :start-on-need-not-up :key k :need n :at now}))
                      (:needs a))
                (and (= :stop (:do a)) (not (:force a)))
                (keep (fn [d]
                        (when (and (not= d k)
                                   (contains? live (:status (get is d)))
                                   (some (fn [n] (= n k)) (:needs (get is d))))
                          {:violation :stop-under-live-dependent :key k :dependent d :at now}))
                      (keys is))
                :else [])))
          actions))))

(def FAULTS-END 3000)

(defn- lossy
  "Drop some messages between the two actors while faults are on."
  [loss-mod salt ctx emits]
  (if (or (<= loss-mod 0) (>= (:now ctx) FAULTS-END))
    emits
    (vec (keep-indexed
          (fn [i e]
            (let [roll (sim/rng-next (+ (* 104729 (:seed ctx)) (* 31 (:step ctx)) i salt))]
              (when-not (= 0 (rem roll loss-mod)) e)))
          emits))))

(defn- rig-handler [loss-mod st msg ctx]
  (let [r (c/step (:world st) (assoc msg :now (:now ctx)))
        wakes (keep (fn [a] (when (= :wake (:do a))
                              {:to :rig :delay (max 0 (- (:at a) (:now ctx))) :msg {:ev :tick}}))
                    (:do r))
        orders (keep (fn [a] (when (not= :wake (:do a)) {:to :env :msg a})) (:do r))]
    {:state {:world (:world r)
             :violations (into (:violations st) (order-violations (:world r) (:do r) (:now ctx)))}
     :emit (into (vec wakes) (lossy loss-mod 1 ctx (vec orders)))}))

(defn- env-step [fail-mod env msg ctx]
  (let [k (:key msg)
        running (:running env)]
    (cond
      (:census msg)
      {:state env
       :emit [{:to :rig :msg {:ev :census
                              :running (reduce (fn [m k2] (assoc m k2 (:gen (get running k2)))) {} (keys running))}}]}

      ;; told to stop this generation before its start arrived: never start it
      (and (= :start (:do msg)) (<= (:gen msg) (get (:dead env) k 0)))
      {:state env :emit [{:to :rig :msg {:ev :stopped :key k :gen (:gen msg)}}]}

      (= :start (:do msg))
      ;; A need may have crashed while this order was in flight; the reconciler
      ;; could not know, so that is judged on its side (order-violations).
      (let [old-deps (filterv (fn [d] (some (fn [n] (= n k)) (:needs (get running d)))) (keys running))
            bad (cond
                  (contains? running k) [{:violation :started-twice :key k :at (:now ctx)}]
                  (seq old-deps) [{:violation :started-under-old-dependents :key k :dependents old-deps :at (:now ctx)}]
                  :else [])
            roll (sim/rng-next (+ (* 7919 (:seed ctx)) (:step ctx)))
            fail? (and (> fail-mod 0) (= 0 (rem roll fail-mod)))]
        (if fail?
          {:state (update env :violations into bad)
           :emit [{:to :rig :msg {:ev :start-failed :key k :gen (:gen msg) :error :injected}}]}
          {:state (-> env
                      (update :violations into bad)
                      (assoc-in [:running k] {:gen (:gen msg) :needs (:needs msg)}))
           :emit [{:to :rig :msg {:ev :started :key k :gen (:gen msg)}}]}))

      (= :stop (:do msg))
      ;; an order applies only to the generation it names
      (let [mine? (= (:gen msg) (:gen (get running k)))
            standing (filterv (fn [d] (some (fn [n] (= n k)) (:needs (get running d)))) (keys running))
            bad (if (and mine? (seq standing) (not (:force msg)))
                  [{:violation :stopped-under-dependents :key k :dependents standing :at (:now ctx)}]
                  [])]
        {:state (cond-> (-> env (update :violations into bad)
                                (assoc-in [:dead k] (max (:gen msg) (get (:dead env) k 0))))
                  mine? (update :running dissoc k))
         :emit [{:to :rig :msg {:ev :stopped :key k :gen (:gen msg)}}]})

      (:crash msg)
      (let [victim (:crash msg)]
        (if (contains? running victim)
          {:state (update env :running dissoc victim)
           :emit [{:to :rig :msg {:ev :exited :key victim :gen (:gen (get running victim)) :error :crashed}}]}
          {:state env :emit []}))

      :else {:state env :emit []})))

(defn- env-handler [fail-mod loss-mod env msg ctx]
  (let [r (env-step fail-mod env msg ctx)]
    {:state (:state r) :emit (lossy loss-mod 2 ctx (:emit r))}))

(defn random-blueprint
  "A seeded acyclic blueprint of `n` components named :c0 .. :c(n-1)."
  [seed n]
  (loop [i 0 rng seed bp {}]
    (if (>= i n)
      bp
      (let [r1 (sim/rng-next rng)
            r2 (sim/rng-next r1)
            needs (cond
                    (= i 0) []
                    (= 0 (rem r1 4)) []
                    (and (> i 1) (= 1 (rem r1 4))) [(keyword (str "c" (rem r2 i))) (keyword (str "c" (rem (quot r2 7) i)))]
                    :else [(keyword (str "c" (rem r2 i)))])]
        (recur (inc i) r2 (assoc bp (keyword (str "c" i)) {:kind :proc :needs (vec (distinct needs)) :v 1}))))))

(defn scenario
  "Events for one seed: boot a blueprint, crash things, change the blueprint
   mid-flight (edit one, drop one and whatever needs it, add one), crash more."
  [seed n crashes]
  (let [bp1 (random-blueprint seed n)
        r (sim/rng-next (+ seed 17))
        edit (keyword (str "c" (rem r n)))
        drop-k (keyword (str "c" (rem (quot r 11) n)))
        bp2a (assoc-in bp1 [edit :v] 2)
        ;; dropping a component drops everything that needs it, so bp2 stays valid
        bp2b (loop [bp (dissoc bp2a drop-k)]
               (let [orphans (filterv (fn [k] (some (fn [x] (not (contains? bp x))) (:needs (get bp k)))) (keys bp))]
                 (if (empty? orphans) bp (recur (apply dissoc bp orphans)))))
        bp2 (assoc bp2b :extra {:kind :value :needs (if (contains? bp2b :c0) [:c0] []) :v 1})
        crash-evs (loop [i 0 rng (sim/rng-next (+ seed 99)) out []]
                    (if (>= i crashes)
                      out
                      (let [r1 (sim/rng-next rng) r2 (sim/rng-next r1)]
                        (recur (inc i) r2
                               (conj out {:at (+ 5 (rem r1 600)) :to :env
                                          :msg {:crash (keyword (str "c" (rem r2 n)))}})))))]
    {:want1 (c/normalize bp1)
     :want2 (c/normalize bp2)
     :events (into [{:at 0 :to :rig :msg {:ev :want :want (c/normalize bp1)}}
                    {:at 300 :to :rig :msg {:ev :want :want (c/normalize bp2)}}
                    ;; a late tick so every backoff has a chance to elapse
                    {:at 900000 :to :rig :msg {:ev :tick}}]
                   (concat crash-evs
                           ;; the machine reports what is running: during the faults, and after
                           (map (fn [t] {:at t :to :env :msg {:census true}})
                                [400 1100 1900 2700 4000 20000 200000 950000])))}))

(defn run-seed
  "Run one seeded scenario to quiescence. Returns the final world of both
   actors plus the checks."
  ([seed] (run-seed seed {}))
  ([seed opts]
   (let [n (or (:components opts) 7)
         sc (scenario seed n (or (:crashes opts) 6))
         fail-mod (or (:fail-mod opts) 9)
         loss-mod (or (:loss-mod opts) 0)
         w (sim/run-world seed
                          {:rig {:world {:want {} :is {} :now 0} :violations []}
                           :env {:running {} :dead {} :violations []}}
                          (:events sc)
                          (fn [id st msg ctx]
                            (if (= id :rig)
                              (rig-handler loss-mod st msg ctx)
                              (env-handler fail-mod loss-mod st msg ctx)))
                          {:max-steps 50000 :max-jitter (or (:max-jitter opts) 5)})
         world (get-in w [:states :rig :world])
         env (get-in w [:states :env])
         up (set (filter (fn [k] (= :up (get-in world [:is k :status]))) (keys (:is world))))]
     {:seed seed
      :steps (:steps w)
      :violations (into (vec (get-in w [:states :rig :violations])) (:violations env))
      :settled? (c/settled? world)
      :agree? (and (= up (set (keys (:running env))))
                   (every? (fn [k] (= (get-in world [:is k :gen]) (:gen (get (:running env) k)))) up))
      :world world
      :env env})))

(defn ok? [r]
  (and (empty? (:violations r)) (:settled? r) (:agree? r) (< (:steps r) 50000)))

(defn fuzz
  "Run seeds 1..n. Returns {:ok true :passed n :steps total} or the first failing run."
  ([n] (fuzz n {}))
  ([n opts]
   (loop [s 1 steps 0]
     (if (> s n)
       {:ok true :passed n :steps steps}
       (let [r (run-seed s opts)]
         (if (ok? r)
           (recur (inc s) (+ steps (:steps r)))
           {:ok false :failing-seed s :violations (:violations r) :settled? (:settled? r)
            :agree? (:agree? r) :steps (:steps r)
            :is (:is (:world r)) :running (:running (:env r))}))))))
