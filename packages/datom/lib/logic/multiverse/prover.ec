(ns logic.multiverse.prover
  "Frontier #5: Zero-Copy Multiverse Speculative Prover & O(Δ) Time-Travel Tactics.

   Wraps `datom.db.multiverse` (`TAG_IMMORTAL` zero-RC base snapshots + zero-copy
   `fork-branch` overlays + `speculative-commit!` + O(Δ) `rewind-to!` /
   `fast-forward-to!` / `temporal-diff`) around `logic.kernel/check` so proof
   search can fork an entire multi-thousand-lemma proof world in microseconds,
   race competing symbolic / E-Graph / JIT / neural tactics on isolated branches,
   atomically commit ONLY the kernel-verified winner, discard all losing branches
   in O(1), and time-travel bit-exactly across every proof step."
  (:require [datom.db.multiverse :as mv]
            [logic.kernel :as kernel]))

(def proof-world-schema
  [:id :status :goal :proof :strategy])

(defn create-proof-world
  "Create a TAG_IMMORTAL-backed multiverse proof world seeded with `initial-goals`
   (vector of `{:id int :status :open|:proved :goal term :proof term-or-nil}`)."
  [initial-goals]
  (mv/create-world initial-goals proof-world-schema :id))

(defn verify-branch-goal
  "Kernel-validate a speculative branch's proposed proof for `goal-id`.
   Rejects any branch whose witness fails `logic.kernel/check`."
  [branch goal-id]
  (let [ent (mv/branch-get branch goal-id)]
    (if (and ent (= :proved (:status ent)) (:goal ent) (:proof ent))
      (let [res (kernel/check (:goal ent) (:proof ent))]
        (if (= :checked (:status res))
          {:ok? true :result res}
          {:ok? false :reason (or (:reason res) :kernel-rejected)}))
      {:ok? false :reason :incomplete-proof})))

(defn race-strategies!
  "Fork `world` into `(count strategies)` zero-copy speculative multiverse
   branches (0 bytes of base library copied!), run each strategy
   `{:name kw :solve (fn [branch goal-entity] deltas)}`, kernel-check each
   proposed witness via `speculative-commit!`, commit the first valid winner
   atomically, and discard all other branches in O(1).

   Returns `{:won? :winner :fork-us :total-us :branches-tried :rejected :tx}`."
  [world goal-id strategies]
  (let [t0 (System/monotonic_time :nanosecond)
        ;; Measure pure zero-copy fork cost across all branches
        branches (mapv (fn [st] [st (mv/fork-branch world (:name st))]) strategies)
        t-fork (System/monotonic_time :nanosecond)
        fork-us (/ (- t-fork t0) 1000.0)]
    (loop [i 0 rejected [] winner-out nil]
      (if (or (>= i (count branches)) (some? winner-out))
        (do
          ;; Discard any remaining speculative branches in O(1)
          (doseq [j (range i (count branches))]
            (mv/discard-branch! (nth (nth branches j) 1)))
          (let [t1 (System/monotonic_time :nanosecond)]
            {:won? (some? winner-out)
             :winner (:name winner-out)
             :tx (:committed-tx winner-out)
             :fork-us fork-us
             :avg-fork-us (/ fork-us (max 1 (count branches)))
             :total-us (/ (- t1 t0) 1000.0)
             :branches-tried (if winner-out (inc (count rejected)) (count rejected))
             :rejected rejected}))
        (let [[st branch] (nth branches i)
              goal-ent (mv/branch-get branch goal-id)
              deltas (try ((:solve st) branch goal-ent) (catch Exception _ nil))]
          (if (seq deltas)
            (do
              (mv/branch-transact! branch deltas)
              (let [res (mv/speculative-commit! world branch #(verify-branch-goal % goal-id))]
                (if (:committed? res)
                  (recur (inc i) rejected (assoc res :name (:name st)))
                  (recur (inc i) (conj rejected {:name (:name st) :reason (:reason res)}) nil))))
            (do
              (mv/discard-branch! branch)
              (recur (inc i) (conj rejected {:name (:name st) :reason :no-candidate}) nil))))))))

(defn rewind-proof!
  "Rewind proof world to historical transaction `tx` in O(Δ)."
  [world tx]
  (mv/rewind-to! world tx))

(defn fast-forward-proof!
  "Fast-forward proof world to historical transaction `tx` in O(Δ)."
  [world tx]
  (mv/fast-forward-to! world tx))

(defn proof-diff
  "Compute the exact algebraic diff between two proof transactions."
  [world tx-a tx-b]
  (mv/temporal-diff world tx-a tx-b))
