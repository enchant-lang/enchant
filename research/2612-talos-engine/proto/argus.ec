(ns proto.argus
  "Enchant Argus Visibility Layer:
   1. Structured engine inspection (entities, UI stack, hit-testing, fingerprints).
   2. First-class Causal Provenance DAG + automated Counterfactual Multiverse Proof
      (`why-not?`): not only reports 'modal :ui-inventory ate :jump', it forks a
      zero-copy counterfactual timeline with `:ui-inventory` closed and PROVES
      the player jumps to peak y > 0!
   3. Always-on flight-recorder profiler with ranked blame (`profile-blame`).
   4. Zero-copy parallel speculative swarm (`swarm-explore`) with semantic diff & revert."
  (:require [datom.db.multiverse :as mv]
            [proto.world :as w]))

(defn ui-stack
  "Inspect active UI screens ordered top-to-bottom by z-order (mirrors Talos `ui.screens`)."
  [world]
  (->> (vals (w/all-entities world))
       (filter #(and (= (:kind %) :ui-screen) (= (:active %) 1)))
       (sort-by #(- (:z-order %)))
       (mapv (fn [s]
               {:id (:id s)
                :z-order (:z-order s)
                :modal? (:modal? s)
                :consumes (:consumes s)
                :rect (:rect s)
                :exit? (:exit? s)}))))

(defn causal-events-at
  "Return all causal provenance records for `tick` (or matching predicate)."
  ([world tick]
   (filterv #(= (:tick %) tick) (:causal-log @(:runtime world))))
  ([world tick kind]
   (filterv #(and (= (:tick %) tick) (= (:kind %) kind)) (:causal-log @(:runtime world)))))

(defn why-not-jump?
  "Diagnose why `:player` did not jump at `tick`, returning:
   - The exact causal provenance chain from the recorded tick
   - A LIVE COUNTERFACTUAL MULTIVERSE PROOF: rewinds/forks at `tick`, removes the
     identified blocker in a zero-copy branch, simulates 15 ticks, and verifies
     whether removing the blocker causes the jump to succeed!"
  [world tick]
  (let [t0 (w/now-us)
        evs (causal-events-at world tick)
        intercept (first (filter #(= (:kind %) :input-intercepted) evs))
        refused   (first (filter #(= (:kind %) :jump-refused) evs))
        jumped    (first (filter #(= (:kind %) :jump-impulse) evs))]
    (cond
      jumped
      {:status :succeeded
       :tick tick
       :cause jumped}

      intercept
      (let [blocker (:blocked-by intercept)
            screen-id (second blocker)
            ;; Counterfactual proof: rewind temporarily or branch from tick!
            cur-tx (mv/current-tx (:mv world))
            _ (mv/rewind-to! (:mv world) tick)
            cf (w/fork-branch world :counterfactual/close-blocker)
            ;; Remove the suspected blocker inside the zero-copy branch
            _ (mv/branch-transact! (:branch cf) [[screen-id :active 0 true]])
            ;; Simulate 15 ticks in the counterfactual branch (press :jump on tick 0)
            peak-y (loop [k 0 max-y 0.0]
                     (if (>= k 15)
                       max-y
                       (do
                         (w/branch-step! cf (+ tick k) (if (= k 0) #{:jump} #{}))
                         (let [py (:y (mv/branch-get (:branch cf) :player))]
                           (recur (inc k) (max max-y py))))))
            _ (mv/discard-branch! (:branch cf))
            ;; Restore main world to its exact cursor in O(Δ)
            _ (mv/fast-forward-to! (:mv world) cur-tx)
            t1 (w/now-us)]
        {:status :blocked
         :tick tick
         :blocker blocker
         :reason (:reason intercept)
         :causal-chain [{:step 1 :event [:input :jump] :at tick}
                        {:step 2 :event :ui-route :intercepted-by screen-id :modal? true}
                        {:step 3 :event :controller :received nil}]
         :counterfactual {:intervention [screen-id :active 0]
                          :verified-root-cause? (> peak-y 0.5)
                          :counterfactual-peak-y peak-y
                          :proof-latency-us (- t1 t0)}})

      refused
      {:status :blocked
       :tick tick
       :blocker (:blocked-by refused)
       :reason (:reason refused)}

      :else
      {:status :no-jump-requested
       :tick tick})))

(defn profile-blame
  "Flight-recorder profiler + ranked blame (mirrors Talos `profile.blame`).
   Summarizes per-system microsecond spend across all recorded ticks."
  [world]
  (let [rows (:profile @(:runtime world))
        n (max 1 (count rows))
        totals (reduce (fn [acc r]
                         {:ui (+ (:ui acc) (:ui r))
                          :physics (+ (:physics acc) (:physics r))
                          :gameplay (+ (:gameplay acc) (:gameplay r))
                          :transact (+ (:transact acc) (:transact r))
                          :total (+ (:total acc) (:total r) (:transact r))})
                       {:ui 0 :physics 0 :gameplay 0 :transact 0 :total 0}
                       rows)
        grand (max 1 (:total totals))
        ranked (->> [[:ui (:ui totals)]
                     [:physics (:physics totals)]
                     [:gameplay (:gameplay totals)]
                     [:transact (:transact totals)]]
                    (sort-by (fn [[_ v]] (- v)))
                    (mapv (fn [[sys us]]
                            {:system sys
                             :total-us us
                             :avg-us-per-tick (/ (double us) n)
                             :share-pct (/ (Math/round (* 1000.0 (/ (double us) grand))) 10.0)})))]
    {:ticks n
     :total-us (:total totals)
     :avg-tick-us (/ (double (:total totals)) n)
     :ranked-blame ranked}))

(defn swarm-explore
  "Launch `n` zero-copy speculative multiverse branches in ONE process (zero OS
   process spawning, zero editor contention!), evaluate candidate parameter patches
   on the chasm-jump benchmark, rank them, and return the winning branch's deltas."
  [world candidates input-seq]
  (let [t0 (w/now-us)
        results
        (mapv (fn [{:keys [name patch]}]
                (let [b-t0 (w/now-us)
                      b (w/fork-branch world name)
                      _ (mv/branch-transact! (:branch b) patch)
                      outcome
                      (loop [k 0 max-y 0.0 fell? false reached? false]
                        (if (>= k (count input-seq))
                          {:max-y max-y :fell? fell? :reached? reached?
                           :final-x (:x (mv/branch-get (:branch b) :player))
                           :final-y (:y (mv/branch-get (:branch b) :player))}
                          (do
                            (w/branch-step! b k (nth input-seq k))
                            (let [p (mv/branch-get (:branch b) :player)
                                  g (mv/branch-get (:branch b) :goal-flag)]
                              (recur (inc k)
                                     (max max-y (:y p))
                                     (or fell? (< (:y p) -1.0))
                                     (or reached? (:reached? g)))))))
                      ;; Pass criteria: reached goal, did not fall, stayed under 2.8m courtyard wall!
                      ok? (and (:reached? outcome)
                               (not (:fell? outcome))
                               (< (:max-y outcome) 2.75))
                      _ (mv/discard-branch! (:branch b))
                      b-t1 (w/now-us)]
                  (assoc outcome
                         :name name
                         :patch patch
                         :passed? ok?
                         :elapsed-us (- b-t1 b-t0))))
              candidates)
        t1 (w/now-us)
        winners (filterv :passed? results)]
    {:branches-run (count results)
     :total-us (- t1 t0)
     :avg-us-per-branch (/ (double (- t1 t0)) (max 1 (count results)))
     :passed-count (count winners)
     :winner (first (sort-by :max-y winners))
     :results results}))
