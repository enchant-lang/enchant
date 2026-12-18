(ns proto.critic
  "Enchant Critic & Feel Engine:
   1. Static Scene & UI Contract Validator (Talos `critic.check` / `critic.check_ui` parity).
   2. Incremental DBSP Reachability Critic using Enchant's native `datom.change.dbsp.reach`
      — maintains `unreachable-goal` in O(Δ) rather than rescanning the world!
   3. Declarative Bounded Metric Temporal Logic (MTL) Engine — expresses Talos's
      `feel/*` and `play/*` critics as 3-line composable Enchant data formulas."
  (:require [datom.change.dbsp.reach :as reach]
            [proto.world :as w]))

;; ---------------------------------------------------------------------------
;; 1. Static Scene & UI Contract Rules
;; ---------------------------------------------------------------------------

(defn rects-overlap? [[x1 y1 w1 h1] [x2 y2 w2 h2]]
  (and (< x1 (+ x2 w2))
       (< x2 (+ x1 w1))
       (< y1 (+ y2 h2))
       (< y2 (+ y1 h1))))

(defn check-scene
  "Deterministic contract check returning structured `{:code :severity :entity :message}` findings."
  [world]
  (let [by-id (w/all-entities world)
        ents (vals by-id)
        bounds (get-in world [:geom :bounds])
        max-ents (get-in world [:meta :budgets :max-entities] 50000)
        findings (atom [])]
    ;; Rule: player-spawn
    (when-not (some #(and (= (:kind %) :spawn) (= (:for %) :player)) ents)
      (swap! findings conj {:code :player-spawn :severity :error
                            :message "No entity carries a spawn component with :for :player"}))
    ;; Rule: primary-camera
    (let [cams (filter #(and (= (:kind %) :camera) (:primary? %)) ents)]
      (when (not= (count cams) 1)
        (swap! findings conj {:code :primary-camera :severity :error
                              :message (str "Expected exactly 1 primary camera, found " (count cams))})))
    ;; Rule: dangling-ref (camera target & door requires)
    (doseq [e ents]
      (when (and (:target e) (nil? (get by-id (:target e))))
        (swap! findings conj {:code :dangling-target :severity :error :entity (:id e)
                              :message (str "Target " (:target e) " does not exist in scene")}))
      (when (and (:requires e) (nil? (get by-id (:requires e))))
        (swap! findings conj {:code :dangling-ref :severity :error :entity (:id e)
                              :message (str "Required entity " (:requires e) " does not exist")})))
    ;; Rule: out-of-bounds
    (doseq [e ents]
      (when (and (not= (:kind e) :ui-screen)
                 (or (< (:x e) (:min-x bounds)) (> (:x e) (:max-x bounds))
                     (< (:y e) (:min-y bounds)) (> (:y e) (:max-y bounds))))
        (swap! findings conj {:code :out-of-bounds :severity :error :entity (:id e)
                              :message (str "Position [" (:x e) ", " (:y e) "] outside meta.bounds")})))
    ;; Rule: over-budget
    (when (> (count ents) max-ents)
      (swap! findings conj {:code :over-budget :severity :error
                            :message (str "Entity count " (count ents) " exceeds budget " max-ents)}))
    ;; Rule: ui-no-way-back & ui-overlap
    (let [active-uis (vec (filter #(and (= (:kind %) :ui-screen) (= (:active %) 1)) ents))]
      (doseq [s active-uis]
        (when (and (:modal? s) (not (:exit? s)))
          (swap! findings conj {:code :ui-no-way-back :severity :error :entity (:id s)
                                :message "Modal UI screen takes input and has no way off it"})))
      (let [nu (count active-uis)]
        (loop [i 0]
          (when (< i nu)
            (loop [j (inc i)]
              (when (< j nu)
                (let [a (nth active-uis i)
                      b (nth active-uis j)]
                  (when (and (= (:z-order a) (:z-order b))
                             (:rect a) (:rect b)
                             (rects-overlap? (:rect a) (:rect b)))
                    (swap! findings conj {:code :ui-overlap :severity :error
                                          :entity [(:id a) (:id b)]
                                          :message "Two active UI screens overlap on the same z-layer"})))
                (recur (inc j))))
            (recur (inc i))))))
    ;; Rule: input-conflict
    (let [imap (get-in world [:meta :input-map] {})
          seen (atom {})]
      (doseq [[action keys-vec] imap]
        (doseq [k keys-vec]
          (if-let [prev (get @seen k)]
            (swap! findings conj {:code :input-conflict :severity :warning
                                  :message (str "Key " k " bound to both " prev " and " action)})
            (swap! seen assoc k action)))))
    {:ok? (empty? (filter #(= (:severity %) :error) @findings))
     :errors (count (filter #(= (:severity %) :error) @findings))
     :warnings (count (filter #(= (:severity %) :warning) @findings))
     :findings @findings}))

;; ---------------------------------------------------------------------------
;; 2. Incremental DBSP Reachability Critic (`datom.change.dbsp.reach`)
;; ---------------------------------------------------------------------------

(defn build-grid-edges
  "Build directed walkability graph over an `n`-room dungeon chain with branches."
  [n]
  (let [edges (atom #{})]
    (loop [i 0]
      (when (< i (- n 1))
        (swap! edges conj [i (inc i)])
        (when (and (> i 0) (= (mod i 5) 0))
          (swap! edges conj [i (- i 1)]))
        (recur (inc i))))
    @edges))

(defn build-multi-district-edges
  "Build a realistic multi-district world (`n-districts` independent districts of
   `rooms-per-district` rooms each) to demonstrate DBSP O(Δ) spatial locality."
  [n-districts rooms-per-district]
  (let [edges (atom #{})]
    (dotimes [d n-districts]
      (let [base (* d rooms-per-district)]
        (dotimes [r (dec rooms-per-district)]
          (swap! edges conj [(+ base r) (+ base r 1)]))))
    @edges))

(defn init-dbsp-reach
  "Initialize Enchant's native incremental DBSP transitive closure over `edges`."
  [edges]
  (reach/advance nil {:query :nav/walkable
                      :previous nil
                      :basis 1
                      :added edges
                      :removed #{}}))

(defn patch-dbsp-reach
  "Apply O(Δ) edge additions/removals to the navmesh and incrementally update
   goal reachability (`unreachable-goal` critic)!"
  [state basis added removed]
  (reach/advance state {:query :nav/walkable
                        :previous (:basis state)
                        :basis basis
                        :added added
                        :removed removed}))

(defn goal-reachable? [reach-state start-node goal-node]
  (contains? (get-in reach-state [:paths start-node] #{}) goal-node))

(defn full-bfs-reachable?
  "Baseline O(V+E) full-graph BFS for comparison against DBSP incremental reach."
  [edges start-node goal-node]
  (let [adj (reduce (fn [m [a b]] (update m a (fnil conj #{}) b)) {} edges)]
    (loop [q [start-node] seen #{start-node}]
      (if (empty? q)
        false
        (let [cur (first q)
              rest-q (subvec q 1)]
          (if (= cur goal-node)
            true
            (let [nbrs (remove seen (get adj cur #{}))]
              (recur (into rest-q nbrs) (into seen nbrs)))))))))

;; ---------------------------------------------------------------------------
;; 3. Declarative Bounded Metric Temporal Logic (MTL) Engine
;; ---------------------------------------------------------------------------

(defn eval-expr
  "Evaluate a scalar/boolean predicate expression against a single trace row."
  [expr row]
  (cond
    (keyword? expr) (get row expr)
    (number? expr)  expr
    (boolean? expr) expr
    (vector? expr)
    (let [op (first expr)]
      (case op
        :pressed   (contains? (:inputs row) (second expr))
        :not       (not (eval-expr (second expr) row))
        :and       (every? #(eval-expr % row) (rest expr))
        :or        (boolean (some #(eval-expr % row) (rest expr)))
        :=         (= (eval-expr (nth expr 1) row) (eval-expr (nth expr 2) row))
        :>         (> (eval-expr (nth expr 1) row) (eval-expr (nth expr 2) row))
        :<         (< (eval-expr (nth expr 1) row) (eval-expr (nth expr 2) row))
        :>=        (>= (eval-expr (nth expr 1) row) (eval-expr (nth expr 2) row))
        :<=        (<= (eval-expr (nth expr 1) row) (eval-expr (nth expr 2) row))
        :abs       (abs (eval-expr (second expr) row))
        (throw (ex-info (str "Unknown MTL atom op: " op) {:expr expr}))))
    :else expr))

(defn eval-mtl-at
  "Evaluate a Bounded Metric Temporal Logic formula at index `t` of `trace`.
   Supported temporal operators:
     [:always P]
     [:never P]
     [:eventually-within K P]
     [:implies P Q]
     [:preceded-by-at-least K P]
     [:and F1 F2 ...] / [:or F1 F2 ...] / [:not F]"
  [formula trace t]
  (if-not (vector? formula)
    (boolean (eval-expr formula (nth trace t)))
    (let [op (first formula)
          n (count trace)]
      (case op
        :always
        (let [p (second formula)]
          (loop [i t]
            (if (>= i n)
              true
              (if (eval-mtl-at p trace i)
                (recur (inc i))
                false))))

        :never
        (eval-mtl-at [:always [:not (second formula)]] trace t)

        :eventually-within
        (let [k (nth formula 1)
              p (nth formula 2)
              hi (min (dec n) (+ t k))]
          (loop [i t]
            (if (> i hi)
              false
              (if (eval-mtl-at p trace i)
                true
                (recur (inc i))))))

        :implies
        (let [p (nth formula 1)
              q (nth formula 2)]
          (if (eval-mtl-at p trace t)
            (eval-mtl-at q trace t)
            true))

        :preceded-by-at-least
        (let [k (nth formula 1)
              p (nth formula 2)]
          (if (< t k)
            false
            (loop [i (- t k)]
              (if (>= i t)
                true
                (if (eval-mtl-at p trace i)
                  (recur (inc i))
                  false)))))

        :and (every? #(eval-mtl-at % trace t) (rest formula))
        :or  (boolean (some #(eval-mtl-at % trace t) (rest formula)))
        :not (not (eval-mtl-at (second formula) trace t))
        ;; Fall back to state predicate at row t
        (boolean (eval-expr formula (nth trace t)))))))

(defn check-mtl-law
  "Check a named MTL law `{:code :formula :desc}` over `trace`.
   For `:always P`, locates the exact FIRST violating tick as a witness!"
  [{:keys [code formula desc]} trace]
  (if (and (vector? formula) (= (first formula) :always))
    (let [inner (second formula)
          n (count trace)
          viol-idx (loop [i 0]
                     (if (>= i n)
                       nil
                       (if (eval-mtl-at inner trace i)
                         (recur (inc i))
                         i)))]
      (if (nil? viol-idx)
        {:code code :ok? true :desc desc :checked-ticks n}
        {:code code :ok? false :desc desc
         :first-violation-tick (:tick (nth trace viol-idx))
         :witness (nth trace viol-idx)}))
    (let [ok? (if (empty? trace) true (eval-mtl-at formula trace 0))]
      {:code code :ok? ok? :desc desc :checked-ticks (count trace)})))

(def standard-feel-laws
  "Talos's core `feel/*` and `play/*` critics expressed as 1-line MTL formulas!"
  [{:code :feel/response-jump
    :desc "Pressing :jump while grounded must produce positive vy within 3 ticks"
    :formula [:always [:implies [:and [:pressed :jump] [:= :player/grounded 1]]
                                [:eventually-within 3 [:> :player/vy 0.0]]]]}
   {:code :feel/anim-airborne-matches
    :desc "When airborne (grounded=0), animator must be in :jump state (not stuck in :idle/:run)"
    :formula [:always [:implies [:= :player/grounded 0] [:= :player/anim :jump]]]}
   {:code :play/no-fell-out
    :desc "Player never falls below world floor (-4.0m)"
    :formula [:always [:>= :player/y -4.0]]}
   {:code :invariant/door-requires-key
    :desc "Locked door can NEVER be open unless player holds :key-1"
    :formula [:always [:implies :door/open? :player/has-key?]]}])

(defn check-feel-suite [trace]
  (let [results (mapv #(check-mtl-law % trace) standard-feel-laws)]
    {:ok? (every? :ok? results)
     :results results}))
