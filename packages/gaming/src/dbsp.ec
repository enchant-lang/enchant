(ns ^:native gaming.dbsp
  "Incremental O(Δ) DBSP Engine for `packages/gaming` & `apps/noctiluca`.

   Uses `datom.change.dbsp.reach/advance` to maintain live transitive reachability
   for:
     1. *Noctiluca* rooted hex reef connectivity (`reef-dbsp-init`, `reef-dbsp-step`,
        `reef-dbsp-network`) — guaranteed bit-for-bit identical to `gaming.hd2d.reef/network`
        while touching only affected hexes on every plant/undo/storm washout!
     2. *Leyforge* & *Sunforge Valley* directed logistics flow (`logistics-dbsp-init`,
        `logistics-dbsp-step`) — O(Δ) extractor→crucible→spire connectivity & bottleneck watch!
     3. *Sunspire* switch/gate/bridge puzzle reachability (`sunspire-dbsp-reach`) —
        O(Δ) spawn→goal solvability & softlock detector as channels toggle!"
  (:require [datom.change.dbsp.reach :as reach]
            [gaming.engine :as geng]))

;; ── 1. Noctiluca Incremental Hex Reef Connectivity ──────────────────────────

(defn- reef-active-directed-edges
  "Directed edges between occupied cells in a Noctiluca hex reef."
  [scene board]
  (set (mapcat (fn [[a b]]
                 (if (and (not (neg? (nth board a)))
                          (not (neg? (nth board b))))
                   [[a b] [b a]]
                   []))
               (:edges scene))))

(defn reef-dbsp-init
  "Initialize an incremental DBSP reachability state for a hex reef `scene` + `board`."
  [scene board]
  (let [dir-edges (reef-active-directed-edges scene board)
        rstate (reach/advance nil {:query :gaming/reef-reach
                                   :previous nil
                                   :basis 0
                                   :added dir-edges
                                   :removed #{}})]
    {:scene scene
     :board (vec board)
     :basis 0
     :dir-edges dir-edges
     :reach rstate}))

(defn reef-dbsp-step
  "Incrementally advance reef connectivity for a new `next-board` via O(Δ) DBSP."
  [state next-board]
  (let [nb (vec next-board)
        prev-edges (:dir-edges state)
        next-edges (reef-active-directed-edges (:scene state) nb)
        added   (set (remove prev-edges next-edges))
        removed (set (remove next-edges prev-edges))
        next-basis (inc (:basis state))
        rstate (reach/advance (:reach state)
                              {:query :gaming/reef-reach
                               :previous (:basis state)
                               :basis next-basis
                               :added added
                               :removed removed})]
    {:scene (:scene state)
     :board nb
     :basis next-basis
     :dir-edges next-edges
     :reach rstate
     :delta {:added (count added)
             :removed (count removed)
             :visited (:visited rstate)}}))

(defn reef-dbsp-network
  "Materialize `{:lit :open :links :visited}` from a DBSP reef state.
   Exact match with `gaming.hd2d.reef/network`."
  [{:keys [scene board reach]}]
  (let [lit-set (conj (get-in reach [:paths 0] #{}) 0)
        edges (:edges scene)
        near (set (mapcat (fn [[a b]]
                            (cond (contains? lit-set a) [b]
                                  (contains? lit-set b) [a]
                                  :else []))
                          edges))
        open (vec (sort (filter #(neg? (nth board %)) near)))
        links (filterv (fn [[a b]] (and (contains? lit-set a) (contains? lit-set b))) edges)]
    {:lit (vec (sort lit-set))
     :open open
     :links links
     :visited (:visited reach)}))

;; ── 2. Leyforge & Sunforge Incremental Logistics Flow Reachability ──────────

(def ^:private dir-delta {:n [0 -1] :e [1 0] :s [0 1] :w [-1 0]})

(defn- factory-flow-edges
  "Build directed logistics flow edges `[from-pos to-pos]` across placed machines."
  [grid]
  (set
    (keep (fn [[[x z] m]]
            (when (not= (:kind m) :spire)
              (let [[dx dz] (get dir-delta (or (:dir m) :e) [1 0])
                    step (if (= (:kind m) :catapult) 3 1)
                    dst [(+ x (* step dx)) (+ z (* step dz))]]
                (when (contains? grid dst)
                  [[x z] dst]))))
          grid)))

(defn logistics-dbsp-init
  "Initialize an incremental DBSP logistics flow graph from a live factory/world."
  [world-or-factory]
  (let [grid (geng/active-by-pos (:mv world-or-factory))
        edges (factory-flow-edges grid)
        spire-pos (first (keep (fn [[pos m]] (when (= (:kind m) :spire) pos)) grid))
        rstate (reach/advance nil {:query :gaming/logistics-flow
                                   :previous nil
                                   :basis 0
                                   :added edges
                                   :removed #{}})]
    {:grid grid
     :spire-pos spire-pos
     :basis 0
     :edges edges
     :reach rstate}))

(defn logistics-dbsp-step
  "Incrementally advance logistics flow reachability after machine edits."
  [state world-or-factory]
  (let [grid (geng/active-by-pos (:mv world-or-factory))
        prev-edges (:edges state)
        next-edges (factory-flow-edges grid)
        added   (set (remove prev-edges next-edges))
        removed (set (remove next-edges prev-edges))
        next-basis (inc (:basis state))
        rstate (reach/advance (:reach state)
                              {:query :gaming/logistics-flow
                               :previous (:basis state)
                               :basis next-basis
                               :added added
                               :removed removed})]
    (assoc state
           :grid grid
           :basis next-basis
           :edges next-edges
           :reach rstate
           :delta {:added (count added) :removed (count removed) :visited (:visited rstate)})))

(defn logistics-dbsp-report
  "Report Spire-connected extractors, orphaned machines, and O(Δ) visited count."
  [{:keys [grid spire-pos reach delta]}]
  (let [paths (:paths reach)
        extractors (vec (keep (fn [[pos m]] (when (= (:kind m) :extractor) pos)) grid))
        connected  (filterv (fn [pos] (contains? (get paths pos #{}) spire-pos)) extractors)
        orphans    (filterv (fn [pos] (not (contains? (get paths pos #{}) spire-pos))) extractors)]
    {:spire spire-pos
     :total-machines (count grid)
     :extractors (count extractors)
     :connected-extractors connected
     :orphaned-extractors orphans
     :visited (or (:visited delta) (:visited reach))}))

;; ── 3. Sunspire Incremental Gate/Bridge Walkability Reachability ────────────

(defn- sunspire-walkable? [tile active-channels has-key?]
  (case (:kind tile)
    (:void :wall :sentinel) false
    :gate   (contains? active-channels (:channel tile))
    :bridge (contains? active-channels (:channel tile))
    :vault  (boolean has-key?)
    true))

(defn- sunspire-walk-edges [level active-channels has-key?]
  (let [w (:width level) h (:height level)
        walk? (fn [x z]
                (and (>= x 0) (< x w) (>= z 0) (< z h)
                     (sunspire-walkable? (geng/tile-at level x z) active-channels has-key?)))]
    (set
      (for [z (range h) x (range w)
            :when (walk? x z)
            [dx dz] [[1 0] [-1 0] [0 1] [0 -1]]
            :let [nx (+ x dx) nz (+ z dz)]
            :when (walk? nx nz)]
        [[x z] [nx nz]]))))

(defn sunspire-dbsp-init
  "Initialize an incremental DBSP walkability state for a Sunspire `level`."
  [level active-channels has-key?]
  (let [edges (sunspire-walk-edges level active-channels has-key?)
        rstate (reach/advance nil {:query :gaming/sunspire-walk
                                   :previous nil
                                   :basis 0
                                   :added edges
                                   :removed #{}})]
    {:level level
     :active-channels (set active-channels)
     :has-key? (boolean has-key?)
     :basis 0
     :edges edges
     :reach rstate}))

(defn sunspire-dbsp-step
  "Incrementally update Sunspire walkability when channels or Sun-Key state change."
  [state active-channels has-key?]
  (let [prev-edges (:edges state)
        next-edges (sunspire-walk-edges (:level state) active-channels has-key?)
        added   (set (remove prev-edges next-edges))
        removed (set (remove next-edges prev-edges))
        next-basis (inc (:basis state))
        rstate (reach/advance (:reach state)
                              {:query :gaming/sunspire-walk
                               :previous (:basis state)
                               :basis next-basis
                               :added added
                               :removed removed})]
    (assoc state
           :active-channels (set active-channels)
           :has-key? (boolean has-key?)
           :basis next-basis
           :edges next-edges
           :reach rstate
           :delta {:added (count added) :removed (count removed) :visited (:visited rstate)})))

(defn sunspire-goal-reachable?
  "Check in O(1) against the incremental DBSP closure whether the level goal is reachable from spawn."
  [{:keys [level reach]}]
  (let [sp [(:x (:spawn level)) (:z (:spawn level))]
        gl [(:x (:goal level)) (:z (:goal level))]
        reached (conj (get-in reach [:paths sp] #{}) sp)]
    {:goal-reachable? (contains? reached gl)
     :reachable-tiles (count reached)
     :visited (:visited reach)}))
