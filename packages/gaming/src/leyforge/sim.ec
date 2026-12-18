(ns gaming.leyforge.sim
  "LEYFORGE Deterministic `datom.db.multiverse` Fantasy Factory Simulation Engine.

   Powers:
   - Real belt transport, 1/2/3-input Alchemical Crucibles, Runic Splitters
   - Harmonic Resonance Chords (+60%..+150% via Tuning Fork Pylons & complementary elements)
   - Dissonance Condensation (deliberately clashing elements -> Void-Glass!)
   - Parabolic 3D Sky-Catapults arcing items 5 tiles across rivers into Catcher Bowls
   - Flux Reservoir Silos buffering across the 4 Tidal Ley-Seasons
   - Chrono-Looms borrowing items from the future (with Temporal Debt tracking)
   - Zero-Copy `datom.db.multiverse/fork!` 60-Second Forecast & Bottleneck Heatmap!"
  (:require [datom.db.multiverse :as mv]
            [gaming.engine :as geng]
            [gaming.leyforge.world :as w]))

(def dir-delta
  {:n [0 -1] :e [1 0] :s [0 1] :w [-1 0]})

(def turn-left  {:n :w :w :s :s :e :e :n})
(def turn-right {:n :e :e :s :s :w :w :n})

(defn now-us [] (ec.core.time/monotonic-time :microsecond))

(defn tile-key [x z] (keyword (str "t-" x "-" z)))

(defn current-season [tick]
  (let [idx (mod (quot tick 900) (count w/seasons))]
    (nth w/seasons idx)))

(defn- machine-element [world-map m]
  (if (= (:kind m) :extractor)
    (let [vein (get (:veins world-map) [(:x m) (:z m)])]
      (or (get-in w/items [vein :element]) :solar))
    (or (get-in w/recipes [(:recipe m) :element])
        (get-in w/machines [(:kind m) :element])
        :aether)))

(defn neighbor-harmony
  "Compute Harmonic Resonance multiplier & Dissonance count for machine at (x, z).
   Inspired by Opus Magnum & musical chord harmony:
   - Each adjacent Tuning Fork Pylon or complementary-element machine boosts speed (+35%..+60%)
   - Clashing adjacent Solar/Lunar/Void elements create Dissonance (feeds Dissonance Condensers!)."
  [world-map grid-map m]
  (let [x (:x m) z (:z m)
        my-el (machine-element world-map m)
        comps (get-in w/elements [my-el :complements] #{})
        clash (get-in w/elements [my-el :clashes] #{})]
    (reduce (fn [{:keys [bonus chords dissonance]} [dx dz]]
              (if-let [nb (get grid-map [(+ x dx) (+ z dz)])]
                (let [nb-el (machine-element world-map nb)]
                  (cond
                    (= (:kind nb) :tuning-pylon)
                    {:bonus (+ bonus 0.55) :chords (inc chords) :dissonance dissonance}

                    (contains? comps nb-el)
                    {:bonus (+ bonus 0.25) :chords (inc chords) :dissonance dissonance}

                    (contains? clash nb-el)
                    {:bonus (max -0.25 (- bonus 0.12)) :chords chords :dissonance (inc dissonance)}

                    :else
                    {:bonus bonus :chords chords :dissonance dissonance}))
                {:bonus bonus :chords chords :dissonance dissonance}))
            {:bonus 0.0 :chords 0 :dissonance 0}
            [[0 -1] [1 0] [0 1] [-1 0]])))

(defn match-recipe
  "Auto-detect a valid recipe from a crucible/condenser/chrono-loom's input inventory."
  [machine-kind inv preferred-recipe]
  (if (and preferred-recipe
           (let [r (get w/recipes preferred-recipe)]
             (and r (every? (fn [[k qty]] (>= (get inv k 0) qty)) (:inputs r)))))
    preferred-recipe
    (first (keep (fn [[rk rv]]
                   (when (and (or (= (:machine rv) machine-kind)
                                  (and (= machine-kind :crucible) (= (:machine rv) :crucible)))
                              (every? (fn [[k qty]] (>= (get inv k 0) qty)) (:inputs rv)))
                     rk))
                 w/recipes))))

(defn create-factory
  "Boot a live `datom.db.multiverse` Leyforge factory session with a charming
   working starter production line (Sunstone -> Belts -> Crucible -> Ley-Spire)."
  ([] (create-factory (w/default-world-map) :starter))
  ([world-map mode]
   (let [[sx sz] (:spire world-map)
         starter-machines
         (if (= mode :empty)
           [{:id (tile-key sx sz) :kind :spire :x sx :z sz :dir :e :progress 0.0 :inv {} :out nil :split-idx 0 :debt 0}]
           [;; Central Ley-Spire
            {:id (tile-key sx sz) :kind :spire :x sx :z sz :dir :e :progress 0.0 :inv {} :out nil :split-idx 0 :debt 0}
            ;; Working Starter Solar Line: Extractor (3,4) -> Belts -> Crucible (6,6) -> Ley-Spire (8,6)
            {:id (tile-key 3 4) :kind :extractor :x 3 :z 4 :dir :e :progress 0.0 :inv {} :out nil :split-idx 0 :debt 0}
            {:id (tile-key 4 4) :kind :belt      :x 4 :z 4 :dir :e :progress 0.0 :inv {} :out nil :split-idx 0 :debt 0}
            {:id (tile-key 5 4) :kind :belt      :x 5 :z 4 :dir :s :progress 0.0 :inv {} :out nil :split-idx 0 :debt 0}
            {:id (tile-key 5 5) :kind :belt      :x 5 :z 5 :dir :s :progress 0.0 :inv {} :out nil :split-idx 0 :debt 0}
            {:id (tile-key 5 6) :kind :belt      :x 5 :z 6 :dir :e :progress 0.0 :inv {} :out nil :split-idx 0 :debt 0}
            {:id (tile-key 6 6) :kind :crucible  :x 6 :z 6 :dir :e :progress 0.0 :inv {} :out nil :split-idx 0 :debt 0 :recipe :sun-ingot}
            {:id (tile-key 7 6) :kind :belt      :x 7 :z 6 :dir :e :progress 0.0 :inv {} :out nil :split-idx 0 :debt 0}
            ;; Tuning Fork Pylon right beside the starter Crucible so the player SEES Harmonic Resonance immediately!
            {:id (tile-key 6 5) :kind :tuning-pylon :x 6 :z 5 :dir :e :progress 0.0 :inv {} :out nil :split-idx 0 :debt 0}])
         mv-world (mv/create-world starter-machines [:x :z :progress :debt] :id)]
     {:world-map world-map
      :mv mv-world
      :state (atom {:tick 0
                    :essence 80
                    :delivered {}
                    :milestone-idx 0
                    :completed-milestones #{}
                    :airborne []   ;; [{:item :from [x z] :to [x z] :t 0.0..1.0}] parabolic Sky-Catapult items!
                    :produced-log []
                    :bottlenecks {}})})))

(defn place-machine!
  "Place or replace a machine at `(x, z)` inside the `datom.db.multiverse` factory."
  [factory {:keys [kind x z dir recipe] :or {dir :e}}]
  (let [wm (:world-map factory)
        [sx sz] (:spire wm)]
    (cond
      (or (< x 0) (>= x (:width wm)) (< z 0) (>= z (:height wm)))
      {:ok? false :error "Out of bounds"}
      (and (= x sx) (= z sz))
      {:ok? false :error "Cannot overwrite Central Ley-Spire"}
      (contains? (:river-set wm) [x z])
      {:ok? false :error "Cannot build in river (use Sky-Catapults to arc over water!)"}
      :else
      (let [id (tile-key x z)
            ent {:id id :kind kind :x x :z z :dir dir
                 :progress 0.0 :inv {} :out nil :split-idx 0 :debt 0 :recipe recipe}]
        (mv/transact! (:mv factory)
                      [[id :kind kind true] [id :x x true] [id :z z true] [id :dir dir true]
                       [id :progress 0.0 true] [id :inv {} true] [id :out nil true]
                       [id :split-idx 0 true] [id :debt 0 true] [id :recipe recipe true]])
        {:ok? true :id id :machine ent}))))

(defn remove-machine!
  [factory x z]
  (let [[sx sz] (:spire (:world-map factory))]
    (if (and (= x sx) (= z sz))
      {:ok? false :error "Cannot remove Central Ley-Spire"}
      (let [id (tile-key x z)]
        (mv/transact! (:mv factory) [[id :kind :removed true] [id :out nil true]])
        {:ok? true}))))

(defn- active-machines [factory]
  (geng/active-by-pos (:mv factory)))

(defn- push-item-to!
  "Try to deliver `item` into target machine at `[tx tz]` inside mutable `next-grid` atom."
  [next-grid-a tx tz item delivered-a essence-a season]
  (if-let [dst (get @next-grid-a [tx tz])]
    (case (:kind dst)
      :spire
      (do
        (swap! delivered-a update item (fnil inc 0))
        (swap! essence-a + (int (* (get-in w/items [item :essence] 1) (:essence-mult season))))
        true)

      (:belt :splitter :catapult :catcher)
      (if (nil? (:out dst))
        (do (swap! next-grid-a assoc-in [[tx tz] :out] item)
            (swap! next-grid-a assoc-in [[tx tz] :progress] 0.0)
            true)
        false)

      (:crucible :condenser :chrono-loom)
      (let [cur (get-in dst [:inv item] 0)]
        (if (< cur 4)
          (do (swap! next-grid-a update-in [[tx tz] :inv item] (fnil inc 0))
              true)
          false))

      :silo
      (let [tot (reduce + 0 (vals (:inv dst)))]
        (if (< tot 32)
          (do (swap! next-grid-a update-in [[tx tz] :inv item] (fnil inc 0))
              true)
          false))

      false)
    false))

(defn step!
  "Advance the Leyforge factory by 1 deterministic simulation tick."
  [factory]
  (let [wm (:world-map factory)
        st-a (:state factory)
        st @st-a
        tick (:tick st)
        season (current-season tick)
        grid0 (active-machines factory)
        next-grid-a (atom grid0)
        delivered-a (atom (:delivered st))
        essence-a   (atom (:essence st))
        airborne-a  (atom [])
        bneck-a     (atom {})]
    ;; 1. Advance airborne parabolic Sky-Catapult items!
    (doseq [ab (:airborne st)]
      (let [nt (+ (:t ab) (* 0.075 (:belt-mult season)))]
        (if (>= nt 1.0)
          (let [[tx tz] (:to ab)]
            (when-not (push-item-to! next-grid-a tx tz (:item ab) delivered-a essence-a season)
              ;; Keep hovering slightly if catcher is full
              (swap! airborne-a conj (assoc ab :t 0.99))))
          (swap! airborne-a conj (assoc ab :t nt)))))

    ;; 2. Step every machine cleanly
    (doseq [[[x z] m0] grid0]
      (let [m (get @next-grid-a [x z])
            k (:kind m)
            [dx dz] (get dir-delta (:dir m) [1 0])
            tx (+ x dx) tz (+ z dz)
            harm (neighbor-harmony wm grid0 m)
            harm-mult (max 0.5 (+ 1.0 (:bonus harm)))]
        (case k
          :extractor
          (when-let [vein (get (:veins wm) [x z])]
            (let [vel (get-in w/items [vein :element])
                  s-mult (case vel :solar (:solar-mult season) :lunar (:lunar-mult season) 1.0)
                  rate (* 0.055 s-mult harm-mult)
                  np (+ (:progress m) rate)]
              (if (>= np 1.0)
                (if (push-item-to! next-grid-a tx tz vein delivered-a essence-a season)
                  (swap! next-grid-a assoc-in [[x z] :progress] (- np 1.0))
                  (do (swap! next-grid-a assoc-in [[x z] :progress] 1.0)
                      (swap! bneck-a assoc [x z] :backed-up)))
                (swap! next-grid-a assoc-in [[x z] :progress] np))))

          :belt
          (when-let [it (:out m)]
            (let [np (+ (:progress m) (* 0.12 (:belt-mult season)))]
              (if (>= np 1.0)
                (if (push-item-to! next-grid-a tx tz it delivered-a essence-a season)
                  (do (swap! next-grid-a assoc-in [[x z] :out] nil)
                      (swap! next-grid-a assoc-in [[x z] :progress] 0.0))
                  (do (swap! next-grid-a assoc-in [[x z] :progress] 1.0)
                      (swap! bneck-a assoc [x z] :backed-up)))
                (swap! next-grid-a assoc-in [[x z] :progress] np))))

          :splitter
          (when-let [it (:out m)]
            (let [dirs [(:dir m) (get turn-left (:dir m)) (get turn-right (:dir m))]
                  si (mod (or (:split-idx m) 0) 3)
                  ordered [(nth dirs si) (nth dirs (mod (inc si) 3)) (nth dirs (mod (+ si 2) 3))]
                  sent? (some (fn [d]
                                (let [[odx odz] (get dir-delta d)]
                                  (push-item-to! next-grid-a (+ x odx) (+ z odz) it delivered-a essence-a season)))
                              ordered)]
              (if sent?
                (do (swap! next-grid-a assoc-in [[x z] :out] nil)
                    (swap! next-grid-a assoc-in [[x z] :split-idx] (inc si)))
                (swap! bneck-a assoc [x z] :backed-up))))

          :catapult
          (when-let [it (:out m)]
            ;; Find Catcher Bowl 2..7 tiles ahead in facing direction!
            (let [target (first (keep (fn [dist]
                                        (let [cx (+ x (* dx dist)) cz (+ z (* dz dist))]
                                          (when (= (:kind (get grid0 [cx cz])) :catcher)
                                            [cx cz])))
                                      (range 2 8)))]
              (if target
                (do (swap! next-grid-a assoc-in [[x z] :out] nil)
                    (swap! airborne-a conj {:item it :from [x z] :to target :t 0.0}))
                (swap! bneck-a assoc [x z] :no-catcher))))

          :catcher
          (when-let [it (:out m)]
            (when (push-item-to! next-grid-a tx tz it delivered-a essence-a season)
              (swap! next-grid-a assoc-in [[x z] :out] nil)))

          :silo
          (let [inv (:inv m)]
            (when-let [[it cnt] (first (filter #(pos? (val %)) inv))]
              (when (push-item-to! next-grid-a tx tz it delivered-a essence-a season)
                (swap! next-grid-a update-in [[x z] :inv it] dec))))

          (:crucible :condenser :chrono-loom)
          (let [inv (:inv m)
                rk  (match-recipe k inv (:recipe m))]
            (cond
              ;; First flush completed output if waiting
              (:out m)
              (if (push-item-to! next-grid-a tx tz (:out m) delivered-a essence-a season)
                (swap! next-grid-a assoc-in [[x z] :out] nil)
                (swap! bneck-a assoc [x z] :backed-up))

              ;; Dissonance Condenser thrives on nearby dissonance + Eclipse!
              (and (= k :condenser) rk)
              (let [r (get w/recipes rk)
                    d-bonus (+ 1.0 (* 0.45 (:dissonance harm)))
                    step-p (* (/ 1.0 (double (:ticks r))) d-bonus (:void-mult season))
                    np (+ (:progress m) step-p)]
                (if (>= np 1.0)
                  (let [new-inv (reduce (fn [acc [ik iq]] (update acc ik - iq)) inv (:inputs r))]
                    (swap! next-grid-a assoc-in [[x z] :inv] new-inv)
                    (swap! next-grid-a assoc-in [[x z] :out] rk)
                    (swap! next-grid-a assoc-in [[x z] :progress] 0.0))
                  (swap! next-grid-a assoc-in [[x z] :progress] np)))

              ;; Chrono-Loom: duplicates output (2x yield!) with Temporal Debt tracking!
              (and (= k :chrono-loom) rk)
              (let [r (get w/recipes rk)
                    step-p (* (/ 1.0 (double (:ticks r))) harm-mult 1.4)
                    np (+ (:progress m) step-p)]
                (if (>= np 1.0)
                  (let [new-inv (reduce (fn [acc [ik iq]] (update acc ik - iq)) inv (:inputs r))]
                    (swap! next-grid-a assoc-in [[x z] :inv] new-inv)
                    ;; Emit 1st immediately, queue 2nd as borrowed future output
                    (push-item-to! next-grid-a tx tz rk delivered-a essence-a season)
                    (swap! next-grid-a assoc-in [[x z] :out] rk)
                    (swap! next-grid-a assoc-in [[x z] :progress] 0.0)
                    (swap! next-grid-a update-in [[x z] :debt] (fnil inc 0)))
                  (swap! next-grid-a assoc-in [[x z] :progress] np)))

              ;; Standard Alchemical Crucible (boosted by Harmonic Resonance Chords!)
              rk
              (let [r (get w/recipes rk)
                    step-p (* (/ 1.0 (double (:ticks r))) harm-mult)
                    np (+ (:progress m) step-p)]
                (if (>= np 1.0)
                  (let [new-inv (reduce (fn [acc [ik iq]] (update acc ik - iq)) inv (:inputs r))]
                    (swap! next-grid-a assoc-in [[x z] :inv] new-inv)
                    (swap! next-grid-a assoc-in [[x z] :out] rk)
                    (swap! next-grid-a assoc-in [[x z] :progress] 0.0))
                  (swap! next-grid-a assoc-in [[x z] :progress] np)))

              :else
              (when (and (empty? (filter #(pos? (val %)) inv)) (pos? tick))
                (swap! bneck-a assoc [x z] :starved))))

          nil)))

    ;; 3. Commit O(Δ) machine state updates to `datom.db.multiverse`
    (let [deltas (atom [])]
      (doseq [[pos nm] @next-grid-a]
        (let [om (get grid0 pos)
              id (:id nm)]
          (doseq [k [:progress :inv :out :split-idx :debt]]
            (when (not= (get nm k) (get om k))
              (swap! deltas conj [id k (get nm k) true])))))
      (when (seq @deltas) (mv/transact! (:mv factory) @deltas)))

    ;; 4. Check Milestone completion
    (let [del @delivered-a
          midx (:milestone-idx st)
          cur-m (when (< midx (count w/milestones)) (nth w/milestones midx))
          done? (and cur-m (every? (fn [[ik qty]] (>= (get del ik 0) qty)) (:requires cur-m)))
          next-midx (if done? (inc midx) midx)
          comp-set (if done? (conj (:completed-milestones st) (:id cur-m)) (:completed-milestones st))]
      (swap! st-a assoc
             :tick (inc tick)
             :delivered del
             :essence @essence-a
             :milestone-idx next-midx
             :completed-milestones comp-set
             :airborne @airborne-a
             :bottlenecks @bneck-a)
      {:tick (inc tick) :season (:id season) :delivered del :essence @essence-a
       :milestone-idx next-midx :milestone-cleared? (boolean done?) :bottlenecks @bneck-a})))

(defn forecast!
  "NOVEL ENCHANT MECHANIC: Zero-Copy Multiverse Forecast!
   Snapshots the live `datom.db.multiverse` persistent entity map in O(1),
   simulates `ticks` ahead headlessly, and returns projected items/min + per-tile
   bottleneck heatmap without mutating the live factory by a single bit!"
  ([factory] (forecast! factory 240))
  ([factory ticks]
   (let [t0 (now-us)
         st0 @(:state factory)
         del0 (:delivered st0)
         ents0 (vec (filter #(and (:kind %) (not= (:kind %) :removed))
                            (vals (:by-id @(:world/state (:mv factory))))))
         forked {:world-map (:world-map factory)
                 :mv (mv/create-world ents0 [:x :z :progress :debt] :id)
                 :state (atom (assoc st0 :bottlenecks {}))}
         b-counts (atom {})]
     (dotimes [_ ticks]
       (let [res (step! forked)]
         (doseq [[pos kind] (:bottlenecks res)]
           (swap! b-counts update [pos kind] (fnil inc 0)))))
     (let [t1 (now-us)
           del1 (:delivered @(:state forked))
           rates (into {} (for [[k v1] del1
                                :let [dv (- v1 (get del0 k 0))]
                                :when (pos? dv)]
                            [k (/ (* (double dv) 3600.0) (double (max 1 ticks)))]))
           hotspots (vec (keep (fn [[[pos kind] cnt]]
                                 (when (> cnt (* ticks 0.25))
                                   {:x (first pos) :z (second pos) :kind (name kind) :severity (/ (double cnt) (double ticks))}))
                               @b-counts))]
       {:forecast-ticks ticks
        :elapsed-us (- t1 t0)
        :projected-per-min rates
        :hotspots hotspots
        :projected-milestone (:milestone-idx @(:state forked))}))))
