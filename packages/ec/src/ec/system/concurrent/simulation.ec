(ns ec.system.concurrent.simulation)

;; ============================================================================
;; ec.system.concurrent.simulation — Deterministic Simulation Testing (DST) for Enchant Actor Systems
;;
;; Runs multi-actor / multi-node message protocols on a single deterministic
;; virtual event wheel under seeded jitter, reordering, drops, and live
;; generation swaps (`v1 -> v2`). Any failing invariant shrinks to a single
;; reproducible integer seed that replays 100% bit-exact in milliseconds.
;; ============================================================================

(defn rng-next [seed]
  (let [s (if (<= seed 0) 1 seed)]
    (rem (+ (* s 1103515245) 12345) 2147483647)))

(defn insert-event [queue ev]
  (let [t (:at ev)]
    (loop [acc [] rem-q queue inserted false]
      (if (empty? rem-q)
        (if inserted acc (conj acc ev))
        (let [hd (first rem-q)]
          (if (and (not inserted) (< t (:at hd)))
            (recur (conj (conj acc ev) hd) (rest rem-q) true)
            (recur (conj acc hd) (rest rem-q) inserted)))))))

(defn run-world
  "Run a deterministic simulation with `seed`:
   - `init-state`: map of {actor-id -> initial-state}
   - `init-events`: vector of {:at tick :to actor-id :msg value}
   - `handler`: (fn [actor-id state msg ctx] {:state next-state :emit [{:delay d :to id :msg m} ...]})
   - `opts`: {:max-steps 5000 :max-jitter 5 :drop-mod 0 :reload-at nil}"
  [seed init-state init-events handler opts]
  (let [max-steps (or (:max-steps opts) 5000)
        max-jitter (or (:max-jitter opts) 5)
        drop-mod (or (:drop-mod opts) 0)
        reload-at (:reload-at opts)
        q0 (reduce insert-event [] init-events)]
    (loop [q q0
           rng seed
           steps 0
           states init-state
           trace []]
      (if (or (empty? q) (>= steps max-steps))
        {:seed seed :steps steps :states states :trace trace}
        (let [ev (first q)
              rest-q (vec (rest q))
              now (:at ev)
              to (:to ev)
              gen (if (and reload-at (>= now reload-at)) 2 1)
              cur-st (get states to)
              ctx {:now now :gen gen :step steps :seed seed}
              res (handler to cur-st (:msg ev) ctx)
              next-states (assoc states to (:state res))
              emitted (or (:emit res) [])
              pushed (reduce (fn [acc em]
                               (let [r1 (rng-next (:rng acc))
                                     drop? (and (> drop-mod 0) (not= (:to em) to) (= (rem r1 drop-mod) 0))]
                                 (if drop?
                                   {:rng r1 :q (:q acc)}
                                   (let [jitter (+ 1 (rem r1 max-jitter))
                                         at (+ now (or (:delay em) 0) jitter)]
                                     {:rng r1
                                      :q (insert-event (:q acc)
                                                       {:at at :to (:to em) :msg (:msg em)})}))))
                             {:rng rng :q rest-q}
                             emitted)]
          (recur (:q pushed)
                 (:rng pushed)
                 (+ steps 1)
                 next-states
                 (conj trace {:at now :to to :gen gen})))))))

(defn fuzz-seeds
  "Run `sim-fn` over seeds `[1..count]`, checking `invariant-fn` on each final world.
   Returns `{:ok true :passed N}` or `{:ok false :failing-seed S :world W}`."
  [n sim-fn invariant-fn]
  (loop [s 1]
    (if (> s n)
      {:ok true :passed n}
      (let [w (sim-fn s)]
        (if (invariant-fn w)
          (recur (+ s 1))
          {:ok false :failing-seed s :world w})))))
