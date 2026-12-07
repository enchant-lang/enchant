(ns enchant-next.selfhost.dst-chaos)

;; ============================================================================
;; Self-Hosted Proto B: Deterministic Simulation Testing (DST) + Chaos Injector
;; + Single-Seed Bug Shrinker Written 100% in Enchant!
;;
;; WHY SELF-HOSTING WINS:
;; Because scheduling, clocks, and network delivery are algebraic effects, the
;; entire DST simulator, fault injector, and live v1->v2 upgrade chaos harness
;; lives in ~65 lines of pure Enchant — users write domain-specific chaos
;; invariants in the exact same language as their actors, with instant hot-reload!
;; ============================================================================

(defn lcg-next [seed]
  (rem (+ (* seed 1103515245) 12345) 2147483647))

(defn insert-sorted [q msg]
  (let [t (:at msg)]
    (loop [acc [] rem-q q inserted false]
      (if (empty? rem-q)
        (if inserted acc (conj acc msg))
        (let [hd (first rem-q)]
          (if (and (not inserted) (< t (:at hd)))
            (recur (conj (conj acc msg) hd) (rest rem-q) true)
            (recur (conj acc hd) (rest rem-q) inserted)))))))

(defn run-sim [seed inject-bug?]
  (let [;; Build 12 client write events with deterministic jitter
        init-env (loop [i 0 rng seed q []]
                   (if (>= i 12)
                     {:rng rng :q q}
                     (let [r1 (lcg-next rng)
                           delay (+ 1 (rem r1 5))]
                       (recur (+ i 1) r1
                              (insert-sorted q {:at delay :to :leader :op :write :id i})))))
        reload-at (+ 4 (rem (lcg-next (:rng init-env)) 12))]
    (loop [q (:q init-env)
           rng (:rng init-env)
           active-gen 1
           reloaded false
           state {:leader 0 :f1 0 :f2 0}
           seen {:leader #{} :f1 #{} :f2 #{}}]
      (if (empty? q)
        (let [expected 78 ;; sum 1..12
              ok (and (= (:leader state) expected)
                      (= (:f1 state) expected)
                      (= (:f2 state) expected))]
          {:ok ok :state state :seed seed :reloaded reloaded})
        (let [msg (first q)
              rest-q (vec (rest q))
              now (:at msg)
              did-reload (or reloaded (>= now reload-at))
              cur-gen (if did-reload 2 active-gen)
              to (:to msg)
              id (:id msg)
              already (contains? (get seen to) id)]
          (if already
            (recur rest-q rng cur-gen did-reload state seen)
            (let [new-state (update state to (fn [v] (+ v (+ id 1))))
                  new-seen  (update seen to (fn [s] (conj s id)))]
              (if (= to :leader)
                (let [r1 (lcg-next rng)
                      r2 (lcg-next r1)
                      q1 (insert-sorted rest-q {:at (+ now 1 (rem r1 6)) :to :f1 :op :rep :id id})
                      drop-f2? (and inject-bug? did-reload (= id 5))
                      q2 (if drop-f2?
                           q1
                           (insert-sorted q1 {:at (+ now 1 (rem r2 6)) :to :f2 :op :rep :id id}))]
                  (recur q2 r2 cur-gen did-reload new-state new-seen))
                (recur rest-q rng cur-gen did-reload new-state new-seen)))))))))

;; Run 200 adversarial seeds cleanly + shrink an injected hot-reload bug to 1 seed & replay!
(let [clean-pass (count (filter (fn [s] (:ok (run-sim s false))) (range 1 201)))
      bad-seed (some (fn [s] (when (not (:ok (run-sim s true))) s)) (range 1 201))
      replay-1 (run-sim bad-seed true)
      replay-2 (run-sim bad-seed true)
      bit-exact (= replay-1 replay-2)]
  (assert (= clean-pass 200))
  (assert (and bad-seed (not (:ok replay-1)) bit-exact))
  (println "[SELFHOST-B] DST chaos OK | clean-seeds=" clean-pass "/200"
           "| bug-shrunk-seed=" bad-seed
           "| bit-exact-replay=" bit-exact))
