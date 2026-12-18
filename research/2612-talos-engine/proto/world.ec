(ns proto.world
  "Deterministic fixed-tick game world backed by Enchant's `datom.db.multiverse`
   (O(Δ) algebraic time-travel + zero-copy multiverse branching) and `ec.col`
   (native Rust columnar SoA store).

   Demonstrates:
   1. Fixed-tick (60 Hz) deterministic simulation with per-system state fingerprints.
   2. First-class causal provenance edges recorded on every tick.
   3. Exact O(Δ) `rewind-to!` / `fast-forward-to!` / `temporal-diff`.
   4. Zero-copy `fork-branch` for parallel speculative counterfactuals."
  (:require [datom.db.multiverse :as mv]))

(def fixed-dt (/ 1.0 60.0))

(def world-schema
  [:x :y :vx :vy :grounded :hp :mass :kind :active])

(defn now-us []
  (ec.core.time/monotonic-time :microsecond))

(defn state-digest
  "Deterministic structural SHA-256 digest (16 hex chars) over canonical Enchant data."
  [data]
  (subs (ec.io.crypto/hex-encode
         (ec.io.crypto/sha256
          (ec.data.bytes/term-encode data)))
        0 16))

(defn default-entities
  "Canonical scene combining Talos's three headline benchmarks:
   - Platformer chasm [4.0..7.2] + courtyard wall at x=10.0 (h=2.8)
   - Locked door at x=3.2 requiring :key-1 (with optional secondary-trigger bug)
   - Modal :inventory UI screen capable of intercepting :jump input"
  [{:keys [inventory-open? door-bug? jump-vy gravity]
    :or {inventory-open? false door-bug? false jump-vy 9.0 gravity 20.0}}]
  [{:id :player
    :kind :player
    :x 1.0 :y 0.0 :vx 0.0 :vy 0.0
    :grounded 1 :hp 100 :mass 70.0 :active 1
    :has-key? false
    :anim :idle
    :speed 6.0 :jump-vy jump-vy :gravity gravity}
   {:id :key-1
    :kind :item
    :x 2.0 :y 0.0 :vx 0.0 :vy 0.0
    :grounded 1 :hp 0 :mass 1.0 :active 1
    :collected? false}
   {:id :plate-1
    :kind :trigger
    :x 2.6 :y 0.0 :vx 0.0 :vy 0.0
    :grounded 1 :hp 0 :mass 0.0 :active 1
    :event :plate-stepped
    :bypasses-key? door-bug?}
   {:id :door-1
    :kind :door
    :x 3.2 :y 0.0 :vx 0.0 :vy 0.0
    :grounded 1 :hp 0 :mass 0.0 :active 1
    :requires :key-1
    :open? false}
   {:id :goal-flag
    :kind :goal
    :x 8.5 :y 0.0 :vx 0.0 :vy 0.0
    :grounded 1 :hp 0 :mass 0.0 :active 1
    :order 1 :reached? false}
   {:id :main-camera
    :kind :camera
    :x 1.0 :y 2.0 :vx 0.0 :vy 0.0
    :grounded 0 :hp 0 :mass 0.0 :active 1
    :primary? true :target :player}
   {:id :spawn-1
    :kind :spawn
    :x 1.0 :y 0.0 :vx 0.0 :vy 0.0
    :grounded 1 :hp 0 :mass 0.0 :active 1
    :for :player}
   {:id :ui-hud
    :kind :ui-screen
    :x 0.0 :y 0.0 :vx 0.0 :vy 0.0
    :grounded 0 :hp 0 :mass 0.0 :active 1
    :z-order 1 :modal? false :consumes #{} :exit? true
    :rect [0 0 1280 80]}
   {:id :ui-inventory
    :kind :ui-screen
    :x 0.0 :y 0.0 :vx 0.0 :vy 0.0
    :grounded 0 :hp 0 :mass 0.0 :active (if inventory-open? 1 0)
    :z-order 10 :modal? true :consumes #{:jump :attack :interact} :exit? true
    :rect [320 140 640 420]}])

(def level-geometry
  {:bounds {:min-x -2.0 :max-x 16.0 :min-y -5.0 :max-y 12.0}
   :platforms [{:id :plat-a :x0 0.0 :x1 4.0 :y 0.0}
               {:id :plat-b :x0 7.2 :x1 12.0 :y 0.0}]
   :walls [{:id :courtyard-wall :x 10.0 :y0 0.0 :y1 2.8 :thickness 0.3}]})

(defn make-world
  "Create a live deterministic Enchant game world with multiverse time-travel,
   columnar SoA backing, causal trace log, and profiler ring."
  ([] (make-world {}))
  ([opts]
   (let [ents (default-entities opts)
         mv-world (mv/create-world ents world-schema :id)]
     {:mv mv-world
      :geom level-geometry
      :meta {:tick-rate 60
             :seed (or (:seed opts) 42)
             :budgets {:max-entities 50000 :max-triangles 250000}
             :input-map {:move-right [:key/d :key/right]
                         :move-left  [:key/a :key/left]
                         :jump       [:key/space]
                         :interact   [:key/e]
                         :toggle-inv [:key/i]}}
      :runtime (atom {:tick 0
                      :causal-log []
                      :trace []
                      :fingerprints []
                      :profile []})})))

(defn entity [w eid]
  (mv/get-entity (:mv w) eid))

(defn all-entities [w]
  (:by-id @(:world/state (:mv w))))

(defn ground-height-at [geom x]
  (let [plats (:platforms geom)]
    (loop [i 0]
      (if (>= i (count plats))
        nil
        (let [p (nth plats i)]
          (if (and (>= x (:x0 p)) (<= x (:x1 p)))
            (:y p)
            (recur (inc i))))))))

(defn active-modal-blocker
  "Return the highest z-order active modal UI screen that consumes `action`, or nil."
  [by-id action]
  (let [screens (filter (fn [e]
                          (and (= (:kind e) :ui-screen)
                               (= (:active e) 1)
                               (:modal? e)
                               (contains? (:consumes e) action)))
                        (vals by-id))]
    (when (seq screens)
      (first (sort-by (fn [s] (- (:z-order s))) screens)))))

(defn subsystem-fingerprints
  "Per-system deterministic state fingerprints (mirroring Talos's per-layer digests)."
  [by-id tick]
  (let [ents (sort-by :id (vals by-id))
        phys (mapv (fn [e] [(:id e) (:x e) (:y e) (:vx e) (:vy e) (:grounded e)]) ents)
        ui   (mapv (fn [e] [(:id e) (:active e) (:modal? e) (:z-order e)])
                   (filter #(= (:kind %) :ui-screen) ents))
        game (mapv (fn [e] [(:id e) (:has-key? e) (:collected? e) (:open? e) (:reached? e) (:anim e)])
                   (filter #(contains? #{:player :key-1 :door-1 :goal-flag} (:kind %)) ents))]
    {:tick tick
     :physics  (state-digest phys)
     :ui       (state-digest ui)
     :gameplay (state-digest game)
     :combined (state-digest [phys ui game])}))

(defn compute-step-deltas
  "Pure deterministic tick transition over entity map `by-id` and `input-set`.
   Returns `{:deltas [[eid attr val added?] ...] :events [...] :causal [...] :profile-us {...}}`."
  [by-id geom tick input-set]
  (let [t0 (now-us)
        p (get by-id :player)
        k1 (get by-id :key-1)
        pl (get by-id :plate-1)
        d1 (get by-id :door-1)
        g1 (get by-id :goal-flag)
        inv (get by-id :ui-inventory)
        inputs (if (set? input-set) input-set (set input-set))
        ;; 1. UI input routing & modal interception
        t-ui0 (now-us)
        deltas (atom [])
        causal (atom [])
        events (atom [])
        _ (when (contains? inputs :toggle-inv)
            (let [next-act (if (= (:active inv) 1) 0 1)]
              (swap! deltas conj [:ui-inventory :active next-act true])
              (swap! causal conj {:tick tick :kind :ui-toggle :target :ui-inventory
                                  :from (:active inv) :to next-act :caused-by [:input :toggle-inv]})))
        jump-req? (contains? inputs :jump)
        jump-blocker (when jump-req? (active-modal-blocker by-id :jump))
        _ (when (and jump-req? jump-blocker)
            (swap! causal conj {:tick tick :kind :input-intercepted :action :jump
                                :entity :player :blocked-by [:ui-screen (:id jump-blocker)]
                                :reason (str "Modal UI screen " (:id jump-blocker)
                                             " (z=" (:z-order jump-blocker) ") consumed :jump")}))
        t-ui1 (now-us)
        ;; 2. Controller & Kinematics
        t-ph0 (now-us)
        move-dir (+ (if (contains? inputs :move-right) 1.0 0.0)
                    (if (contains? inputs :move-left) -1.0 0.0))
        move-blocker (when (not= move-dir 0.0) (active-modal-blocker by-id :move))
        ;; Horizontal velocity with snappy acceleration/deceleration
        target-vx (if move-blocker 0.0 (* move-dir (:speed p)))
        vx (+ (* 0.6 (:vx p)) (* 0.4 target-vx))
        vx (if (< (abs vx) 0.01) 0.0 vx)
        ;; Jump impulse only if requested, not blocked by UI, and grounded
        can-jump? (and jump-req? (nil? jump-blocker) (= (:grounded p) 1))
        _ (when (and jump-req? (nil? jump-blocker) (not= (:grounded p) 1))
            (swap! causal conj {:tick tick :kind :jump-refused :entity :player
                                :blocked-by [:controller :not-grounded]
                                :reason "Player is airborne (grounded=0)"}))
        vy0 (if can-jump? (:jump-vy p) (:vy p))
        _ (when can-jump?
            (swap! causal conj {:tick tick :kind :jump-impulse :entity :player
                                :caused-by [:input :jump] :vy vy0})
            (swap! events conj {:tick tick :event :player/jumped :vy vy0}))
        ;; Integrate gravity & position
        vy1 (- vy0 (* (:gravity p) fixed-dt))
        raw-nx (+ (:x p) (* vx fixed-dt))
        ;; Blocked by closed door at x=3.2?
        door-open? (:open? d1)
        door-blocked? (and (not door-open?)
                           (< (:x p) (:x d1))
                           (>= raw-nx (- (:x d1) 0.15)))
        nx-after-door (if door-blocked? (- (:x d1) 0.15) raw-nx)
        _ (when door-blocked?
            (swap! causal conj {:tick tick :kind :movement-blocked :entity :player
                                :blocked-by [:door :door-1 :locked]
                                :reason "Door :door-1 is locked (requires :key-1)"}))
        ;; Blocked by courtyard wall at x=10.0 (y < 2.8)?
        wall (first (:walls geom))
        wall-blocked? (and wall
                           (< (:x p) (:x wall))
                           (>= nx-after-door (- (:x wall) 0.15))
                           (< (:y p) (:y1 wall)))
        nx (if wall-blocked? (- (:x wall) 0.15) nx-after-door)
        raw-ny (+ (:y p) (* vy1 fixed-dt))
        gh (ground-height-at geom nx)
        landed? (and gh (<= raw-ny gh) (<= vy1 0.0) (>= (:y p) (- gh 0.25)))
        ny (if landed? gh raw-ny)
        final-vy (if landed? 0.0 vy1)
        grounded (if landed? 1 0)
        anim (cond
               (= grounded 0) :jump
               (> (abs vx) 0.1) :run
               :else :idle)
        t-ph1 (now-us)
        ;; 3. Gameplay triggers (key pickup, pressure plate, door unlock, goal)
        t-gp0 (now-us)
        near-key? (and k1 (not (:collected? k1)) (< (abs (- nx (:x k1))) 0.35))
        has-key? (or (:has-key? p) near-key?)
        _ (when near-key?
            (swap! deltas conj [:key-1 :collected? true true])
            (swap! deltas conj [:key-1 :active 0 true])
            (swap! deltas conj [:player :has-key? true true])
            (swap! causal conj {:tick tick :kind :key-collected :entity :player
                                :item :key-1 :caused-by [:proximity :key-1]})
            (swap! events conj {:tick tick :event :item/collected :item :key-1}))
        ;; Secondary pressure plate trigger (reproduces Talos's hidden-trigger bug!)
        on-plate? (and pl (< (abs (- nx (:x pl))) 0.25) (= grounded 1))
        plate-opens-door? (and on-plate? (:bypasses-key? pl) (not door-open?))
        _ (when plate-opens-door?
            (swap! deltas conj [:door-1 :open? true true])
            (swap! causal conj {:tick tick :kind :door-opened :entity :door-1
                                :caused-by [:trigger :plate-1 :bypasses-key]
                                :has-key? has-key?
                                :reason "Secondary trigger :plate-1 opened :door-1 without checking :key-1"}))
        ;; Normal door interaction
        near-door? (and d1 (not door-open?) (not plate-opens-door?)
                        (< (abs (- nx (:x d1))) 0.45)
                        (contains? inputs :interact))
        _ (when near-door?
            (if has-key?
              (do
                (swap! deltas conj [:door-1 :open? true true])
                (swap! causal conj {:tick tick :kind :door-opened :entity :door-1
                                    :caused-by [:input :interact :with-key :key-1]
                                    :has-key? true}))
              (swap! causal conj {:tick tick :kind :door-refused :entity :door-1
                                  :blocked-by [:missing-item :key-1]
                                  :reason "Interact refused: player lacks :key-1"})))
        ;; Goal reach check
        near-goal? (and g1 (not (:reached? g1)) (< (abs (- nx (:x g1))) 0.5) (>= ny -0.2))
        _ (when near-goal?
            (swap! deltas conj [:goal-flag :reached? true true])
            (swap! causal conj {:tick tick :kind :goal-reached :entity :goal-flag
                                :caused-by [:proximity :player]})
            (swap! events conj {:tick tick :event :goal/reached :goal :goal-flag}))
        ;; Emit player kinematics deltas ONLY when changed (O(Δ)!)
        _ (when (not= nx (:x p)) (swap! deltas conj [:player :x nx true]))
        _ (when (not= ny (:y p)) (swap! deltas conj [:player :y ny true]))
        _ (when (not= vx (:vx p)) (swap! deltas conj [:player :vx vx true]))
        _ (when (not= final-vy (:vy p)) (swap! deltas conj [:player :vy final-vy true]))
        _ (when (not= grounded (:grounded p)) (swap! deltas conj [:player :grounded grounded true]))
        _ (when (not= anim (:anim p)) (swap! deltas conj [:player :anim anim true]))
        t-gp1 (now-us)]
    {:deltas @deltas
     :events @events
     :causal @causal
     :profile-us {:ui (- t-ui1 t-ui0)
                  :physics (- t-ph1 t-ph0)
                  :gameplay (- t-gp1 t-gp0)
                  :total (- t-gp1 t0)}}))

(defn step!
  "Advance the live world by one deterministic fixed tick, applying O(Δ) deltas
   to both the immutable entity map and native columnar SoA store (`ec.col`)."
  [w input-set]
  (let [rt (:runtime w)
        tick (:tick @rt)
        by-id (all-entities w)
        res (compute-step-deltas by-id (:geom w) tick input-set)
        t-tx0 (now-us)
        tx (mv/transact! (:mv w) (:deltas res))
        t-tx1 (now-us)
        next-by-id (all-entities w)
        fp (subsystem-fingerprints next-by-id (inc tick))
        p (get next-by-id :player)
        d1 (get next-by-id :door-1)
        g1 (get next-by-id :goal-flag)
        trace-row {:tick (inc tick)
                   :tx tx
                   :inputs (if (set? input-set) input-set (set input-set))
                   :player/x (:x p) :player/y (:y p)
                   :player/vx (:vx p) :player/vy (:vy p)
                   :player/grounded (:grounded p)
                   :player/anim (:anim p)
                   :player/has-key? (:has-key? p)
                   :door/open? (:open? d1)
                   :goal/reached? (:reached? g1)}
        prof (assoc (:profile-us res) :transact (- t-tx1 t-tx0))]
    (swap! rt (fn [s]
                (-> s
                    (assoc :tick (inc tick))
                    (update :causal-log into (:causal res))
                    (update :trace conj trace-row)
                    (update :fingerprints conj fp)
                    (update :profile conj prof))))
    {:tick (inc tick) :tx tx :fingerprint fp :causal (:causal res) :events (:events res)}))

(defn run-script!
  "Run a sequence of input-sets `[#{:move-right} #{:move-right :jump} ...]` deterministically."
  [w input-seq]
  (loop [i 0 n (count input-seq) last-res nil]
    (if (>= i n)
      last-res
      (recur (inc i) n (step! w (nth input-seq i))))))

(defn rewind-to!
  "Exact O(Δ) algebraic rewind to `target-tx`."
  [w target-tx]
  (let [res (mv/rewind-to! (:mv w) target-tx)]
    (swap! (:runtime w) assoc :tick (:tx res))
    res))

(defn temporal-diff
  "Exact algebraic diff ('git blame') between any two ticks/txs `[tx-a, tx-b]`."
  [w tx-a tx-b]
  (mv/temporal-diff (:mv w) tx-a tx-b))

(defn fork-branch
  "Zero-copy multiverse fork of the world at its current tick."
  [w branch-name]
  {:branch (mv/fork-branch (:mv w) branch-name)
   :geom (:geom w)
   :start-tick (:tick @(:runtime w))})

(defn branch-entities [b]
  (let [br (:branch b)
        base (:branch/base-by-id br)
        ov (:overlay @(:branch/state br))]
    (reduce (fn [acc [k v]]
              (if (= v :branch/retracted)
                (dissoc acc k)
                (assoc acc k v)))
            base ov)))

(defn branch-step!
  "Step a speculative multiverse branch without touching the main world."
  [b tick input-set]
  (let [by-id (branch-entities b)
        res (compute-step-deltas by-id (:geom b) tick input-set)]
    (mv/branch-transact! (:branch b) (:deltas res))
    res))
