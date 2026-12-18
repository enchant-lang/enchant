(ns gaming.hd2d.engine
  "SUNFORGE VALLEY — Pure-Enchant Single-Source-of-Truth HD-2D Fantasy Factory Engine.

   ZERO duplicate JavaScript simulation! 100% of factory rules, smart click-drag
   auto-cornering belts, Harmonic Resonance Chords, parabolic Sky-Catapult arcs,
   infinite `datom.db.multiverse` Ctrl+Z Undo, and zero-copy 60s Forecasts live
   here in pure Enchant and stream compact delta frames to the thin HD-2D viewport."
  (:require [datom.db.multiverse :as mv]
            [gaming.engine :as geng]))

(def grid-w 16)
(def grid-h 12)

(def dir-delta {:n [0 -1] :e [1 0] :s [0 1] :w [-1 0]})

(defn now-us [] (ec.core.time/monotonic-time :microsecond))
(defn tile-key [x z] (keyword (str "m-" x "-" z)))

(def items
  {:sunstone    {:name "Sunstone"     :color [1.00 0.78 0.22] :glow [1.00 0.68 0.16] :essence 2}
   :mooniron    {:name "Mooniron"     :color [0.44 0.72 1.00] :glow [0.34 0.68 1.00] :essence 2}
   :sun-ingot   {:name "Solar Ingot"  :color [1.00 0.56 0.12] :glow [1.00 0.52 0.10] :essence 6}
   :moon-plate  {:name "Lunar Plate"  :color [0.76 0.88 1.00] :glow [0.52 0.80 1.00] :essence 6}
   :astral-gear {:name "Astral Gear"  :color [1.00 0.86 0.36] :glow [0.32 0.96 0.88] :essence 20}})

(def recipes
  {:sun-ingot   {:inputs {:sunstone 1}                    :ticks 14}
   :moon-plate  {:inputs {:mooniron 1}                    :ticks 14}
   :astral-gear {:inputs {:sun-ingot 1 :moon-plate 1}     :ticks 20}})

(def contracts
  "Tight 4-Stage Vertical Slice progression — crafted for an unforgettable 10-15 min arc."
  [{:id :c1-first-spark
    :title "I · Ignite the Sunforge"
    :desc  "Drag a Smart Belt from a Sunstone Extractor into a Crucible and deliver 8 Solar Ingots to the Spire."
    :requires {:sun-ingot 8}}
   {:id :c2-harmonic-chord
    :title "II · Harmonic Resonance"
    :desc  "Place a Tuning Fork Pylon beside your Crucible (+75% speed!) and forge 16 Solar Ingots."
    :requires {:sun-ingot 16} :needs-chord? true}
   {:id :c3-astral-gears
    :title "III · Twin-Metal Alchemy"
    :desc  "Tap the Mooniron veins, smelt Lunar Plates, and merge Solar Ingots + Lunar Plates into 10 Astral Gears!"
    :requires {:astral-gear 10}}
   {:id :c4-sky-river
    :title "IV · Sky-Catapult Mastery"
    :desc  "Launch forged artifacts over the turquoise river using a Sky-Catapult & Catcher Chalice! (18 Astral Gears)"
    :requires {:astral-gear 18} :needs-catapult? true}])

(defn default-valley
  "Lush 16x12 hand-painted isometric valley with a winding turquoise river,
   Sunstone & Mooniron crystal veins, storybook Ghibli oaks, and Central Sunforge Spire."
  []
  (let [river-tiles [[10 0] [10 1] [10 2] [10 3] [9 3] [9 4] [9 5] [9 6]
                     [9 7] [10 7] [10 8] [10 9] [10 10] [11 10] [11 11]]
        river-set (set river-tiles)]
    {:width grid-w :height grid-h
     :spire [7 5]
     :river river-tiles
     :river-set river-set
     :veins {[2 3] :sunstone, [2 4] :sunstone, [3 3] :sunstone
             [2 8] :mooniron, [3 8] :mooniron, [2 9] :mooniron
             [12 4] :sunstone, [13 4] :sunstone
             [13 8] :mooniron, [13 9] :mooniron}
     :trees [[0 0] [1 0] [0 1] [14 0] [15 0] [15 1] [0 10] [0 11] [1 11]
             [14 11] [15 11] [15 10] [5 0] [6 11] [12 1] [15 5]]}))

(defn- snapshot-layout [world]
  (let [by-id (:by-id @(:world/state (:mv world)))]
    (vec (keep (fn [[_ m]]
                 (when (and (:kind m) (not= (:kind m) :removed) (:x m))
                   (select-keys m [:id :kind :x :z :dir :recipe])))
               by-id))))

(defn create-world
  "Boot a live Pure-Enchant `datom.db.multiverse` Sunforge Valley world."
  ([] (create-world (default-valley) :starter))
  ([valley mode]
   (let [[sx sz] (:spire valley)
         base
         (case mode
           :empty
           [{:id (tile-key sx sz) :kind :spire :x sx :z sz :dir :e :progress 0.0 :inv {} :out nil :arm 0.0 :placed-at 0}]

           :showcase
           [;; Rich bustling vertical-slice showcase factory: Solar + Lunar + Harmonic Pylons + Sky-Catapult over river!
            {:id (tile-key sx sz) :kind :spire :x sx :z sz :dir :e :progress 0.0 :inv {} :out nil :arm 0.0 :placed-at 0}
            ;; West Solar Line (with Harmonic Pylon!)
            {:id (tile-key 2 3) :kind :extractor :x 2 :z 3 :dir :e :progress 0.0 :inv {} :out nil :arm 0.0 :placed-at 0}
            {:id (tile-key 3 3) :kind :extractor :x 3 :z 3 :dir :s :progress 0.0 :inv {} :out nil :arm 0.0 :placed-at 0}
            {:id (tile-key 3 4) :kind :belt      :x 3 :z 4 :dir :e :progress 0.0 :inv {} :out nil :arm 0.0 :placed-at 0}
            {:id (tile-key 4 4) :kind :crucible  :x 4 :z 4 :dir :e :progress 0.0 :inv {} :out nil :arm 0.0 :placed-at 0 :recipe :sun-ingot}
            {:id (tile-key 4 3) :kind :pylon     :x 4 :z 3 :dir :e :progress 0.0 :inv {} :out nil :arm 0.0 :placed-at 0}
            {:id (tile-key 5 4) :kind :belt      :x 5 :z 4 :dir :s :progress 0.0 :inv {} :out nil :arm 0.0 :placed-at 0}
            {:id (tile-key 5 5) :kind :belt      :x 5 :z 5 :dir :e :progress 0.0 :inv {} :out nil :arm 0.0 :placed-at 0}
            ;; South Lunar Line -> Astral Gear Crucible (6,5) -> Spire (7,5)!
            {:id (tile-key 3 8) :kind :extractor :x 3 :z 8 :dir :n :progress 0.0 :inv {} :out nil :arm 0.0 :placed-at 0}
            {:id (tile-key 3 7) :kind :belt      :x 3 :z 7 :dir :e :progress 0.0 :inv {} :out nil :arm 0.0 :placed-at 0}
            {:id (tile-key 4 7) :kind :crucible  :x 4 :z 7 :dir :e :progress 0.0 :inv {} :out nil :arm 0.0 :placed-at 0 :recipe :moon-plate}
            {:id (tile-key 4 6) :kind :pylon     :x 4 :z 6 :dir :e :progress 0.0 :inv {} :out nil :arm 0.0 :placed-at 0}
            {:id (tile-key 5 7) :kind :belt      :x 5 :z 7 :dir :e :progress 0.0 :inv {} :out nil :arm 0.0 :placed-at 0}
            {:id (tile-key 6 7) :kind :belt      :x 6 :z 7 :dir :n :progress 0.0 :inv {} :out nil :arm 0.0 :placed-at 0}
            {:id (tile-key 6 6) :kind :belt      :x 6 :z 6 :dir :n :progress 0.0 :inv {} :out nil :arm 0.0 :placed-at 0}
            {:id (tile-key 6 5) :kind :crucible  :x 6 :z 5 :dir :e :progress 0.0 :inv {} :out nil :arm 0.0 :placed-at 0 :recipe :astral-gear}
            {:id (tile-key 6 4) :kind :pylon     :x 6 :z 4 :dir :e :progress 0.0 :inv {} :out nil :arm 0.0 :placed-at 0}
            ;; East Bank across turquoise river: Sunstone -> Crucible -> SKY-CATAPULT arcing OVER THE RIVER -> Catcher -> Spire!
            {:id (tile-key 12 4) :kind :extractor :x 12 :z 4 :dir :s :progress 0.0 :inv {} :out nil :arm 0.0 :placed-at 0}
            {:id (tile-key 12 5) :kind :crucible  :x 12 :z 5 :dir :w :progress 0.0 :inv {} :out nil :arm 0.0 :placed-at 0 :recipe :sun-ingot}
            {:id (tile-key 12 6) :kind :pylon     :x 12 :z 6 :dir :w :progress 0.0 :inv {} :out nil :arm 0.0 :placed-at 0}
            {:id (tile-key 11 5) :kind :catapult  :x 11 :z 5 :dir :w :progress 0.0 :inv {} :out nil :arm 0.0 :placed-at 0}
            {:id (tile-key 8 5)  :kind :catcher   :x 8  :z 5 :dir :w :progress 0.0 :inv {} :out nil :arm 0.0 :placed-at 0}]

           ;; :starter — welcoming clean starter line so items are immediately flowing!
           [{:id (tile-key sx sz) :kind :spire :x sx :z sz :dir :e :progress 0.0 :inv {} :out nil :arm 0.0 :placed-at 0}
            {:id (tile-key 3 3) :kind :extractor :x 3 :z 3 :dir :s :progress 0.0 :inv {} :out nil :arm 0.0 :placed-at 0}
            {:id (tile-key 3 4) :kind :belt      :x 3 :z 4 :dir :s :progress 0.0 :inv {} :out nil :arm 0.0 :placed-at 0}
            {:id (tile-key 3 5) :kind :belt      :x 3 :z 5 :dir :e :progress 0.0 :inv {} :out nil :arm 0.0 :placed-at 0}
            {:id (tile-key 4 5) :kind :belt      :x 4 :z 5 :dir :e :progress 0.0 :inv {} :out nil :arm 0.0 :placed-at 0}
            {:id (tile-key 5 5) :kind :crucible  :x 5 :z 5 :dir :e :progress 0.0 :inv {} :out nil :arm 0.0 :placed-at 0 :recipe :sun-ingot}
            {:id (tile-key 6 5) :kind :belt      :x 6 :z 5 :dir :e :progress 0.0 :inv {} :out nil :arm 0.0 :placed-at 0}])
         mv-w (mv/create-world base [:x :z :progress :arm] :id)]
     {:valley valley
      :mv mv-w
      :state (atom {:tick 0
                    :essence 100
                    :delivered {}
                    :contract-idx 0
                    :used-chord? false
                    :used-catapult? false
                    :airborne []
                    :undo-stack []
                    :bottlenecks {}
                    :events []
                    :sun-phase 0.25})})))

(defn- push-undo! [world]
  (let [snap (snapshot-layout world)]
    (swap! (:state world) update :undo-stack (fn [s] (vec (take-last 30 (conj s snap)))))))

(defn undo!
  "True Multiverse Undo (`Ctrl+Z`): restores previous factory layout cleanly!"
  [world]
  (let [st @(:state world)
        stk (:undo-stack st)]
    (if (empty? stk)
      {:ok? false :reason "Nothing to undo"}
      (let [prev (peek stk)
            cur-by-id (:by-id @(:world/state (:mv world)))
            keep-ids (set (map :id prev))
            deltas (atom [])]
        ;; Mark removed machines
        (doseq [[id m] cur-by-id]
          (when (and (:kind m) (not= (:kind m) :removed) (not (contains? keep-ids id)))
            (swap! deltas conj [id :kind :removed true] [id :out nil true])))
        ;; Restore previous layout
        (doseq [m prev]
          (let [id (:id m)]
            (swap! deltas conj
                   [id :kind (:kind m) true] [id :x (:x m) true] [id :z (:z m) true]
                   [id :dir (:dir m) true] [id :recipe (:recipe m) true]
                   [id :progress 0.0 true] [id :inv {} true] [id :out nil true] [id :arm 0.0 true])))
        (when (seq @deltas) (mv/transact! (:mv world) @deltas))
        (swap! (:state world) (fn [s] (-> s (update :undo-stack pop)
                                          (update :events conj {:kind :undo :tick (:tick s)}))))
        {:ok? true}))))

(defn place!
  "Place a machine at `(x, z)` in the single-source Pure-Enchant multiverse world."
  ([world spec] (place! world spec true))
  ([world {:keys [kind x z dir recipe] :or {dir :e}} record-undo?]
   (let [v (:valley world)
         [sx sz] (:spire v)]
     (cond
       (or (< x 0) (>= x (:width v)) (< z 0) (>= z (:height v)))
       {:ok? false :error "Out of bounds"}
       (and (= x sx) (= z sz))
       {:ok? false :error "Cannot replace Sunforge Spire"}
       (contains? (:river-set v) [x z])
       {:ok? false :error "River tile — use a Sky-Catapult to arc over water!"}
       :else
       (do
         (when record-undo? (push-undo! world))
         (let [id (tile-key x z)
               tk (:tick @(:state world))]
           (mv/transact! (:mv world)
                         [[id :kind kind true] [id :x x true] [id :z z true] [id :dir dir true]
                          [id :progress 0.0 true] [id :inv {} true] [id :out nil true]
                          [id :arm 0.0 true] [id :recipe recipe true] [id :placed-at tk true]])
           ;; Smart Factorio-style auto-snap: when placing a Crucible or Catapult next to
           ;; a dead-end belt whose output points into empty grass, aim that belt into us!
           (when (contains? #{:crucible :catapult} kind)
             (let [by-id (:by-id @(:world/state (:mv world)))
                   snaps (keep (fn [[dx dz want-dir]]
                                 (let [bx (+ x dx) bz (+ z dz)
                                       bm (get by-id (tile-key bx bz))]
                                   (when (and bm (= (:kind bm) :belt))
                                     (let [[fdx fdz] (get dir-delta (:dir bm) [1 0])
                                           fx (+ bx fdx) fz (+ bz fdz)
                                           fm (get by-id (tile-key fx fz))
                                           fed? (or (and (= fx sx) (= fz sz))
                                                    (and fm (:kind fm) (not= (:kind fm) :removed)))]
                                       (when-not fed?
                                         [(tile-key bx bz) :dir want-dir true])))))
                               [[-1 0 :e] [1 0 :w] [0 -1 :s] [0 1 :n]])]
               (when (seq snaps) (mv/transact! (:mv world) (vec snaps)))))
           (swap! (:state world) update :events conj {:kind :place :machine kind :x x :z z :tick tk})
           {:ok? true :id id}))))))

(defn remove!
  [world x z]
  (let [[sx sz] (:spire (:valley world))]
    (if (and (= x sx) (= z sz))
      {:ok? false :error "Cannot remove Sunforge Spire"}
      (do
        (push-undo! world)
        (let [id (tile-key x z)
              tk (:tick @(:state world))]
          (mv/transact! (:mv world) [[id :kind :removed true] [id :out nil true]])
          (swap! (:state world) update :events conj {:kind :remove :x x :z z :tick tk})
          {:ok? true})))))

(defn drag-belt!
  "Smart Click-Drag Auto-Cornering Belt Router (Factorio / Shapez 2 ergonomics!).
   Given a sequence of `[x z]` tiles dragged by the user, automatically calculates
   each belt's exact facing direction along the curve without overwriting non-belts."
  [world path]
  (let [pts (vec (dedupe path))
        n   (count pts)]
    (if (zero? n)
      {:ok? false}
      (do
        (push-undo! world)
        (let [by-id (:by-id @(:world/state (:mv world)))
              v (:valley world)
              [sx sz] (:spire v)
              placed (atom 0)]
          (dotimes [i n]
            (let [[x z] (nth pts i)
                  existing (get by-id (tile-key x z))
                  blocked? (or (and (= x sx) (= z sz))
                               (contains? (:river-set v) [x z])
                               (and existing (:kind existing)
                                    (not= (:kind existing) :removed)
                                    (not= (:kind existing) :belt)))]
              (when-not blocked?
                (let [prev-pt (when (> i 0) (nth pts (dec i)))
                      snap-target
                      (when (= (inc i) n)
                        (first
                          (keep (fn [[dx dz]]
                                  (let [tx (+ x dx) tz (+ z dz)
                                        tm (get by-id (tile-key tx tz))]
                                    (when (and (not= [tx tz] prev-pt)
                                               (or (and (= tx sx) (= tz sz))
                                                   (and tm (contains? #{:crucible :catapult} (:kind tm)))))
                                      [tx tz])))
                                [[1 0] [-1 0] [0 1] [0 -1]])))
                      [nx nz] (cond
                                (< (inc i) n) (nth pts (inc i))
                                snap-target   snap-target
                                (> i 0)       (let [[px pz] prev-pt] [(+ x (- x px)) (+ z (- z pz))])
                                :else         [(inc x) z])
                      dx (- nx x) dz (- nz z)
                      d (cond (> dx 0) :e (< dx 0) :w (> dz 0) :s (< dz 0) :n :else :e)]
                  (place! world {:kind :belt :x x :z z :dir d} false)
                  (swap! placed inc)))))
          {:ok? true :placed @placed})))))

(defn active-grid [world]
  (geng/active-by-pos (:mv world)))

(defn- chord-count [grid x z]
  (count (filter (fn [[dx dz]] (= (:kind (get grid [(+ x dx) (+ z dz)])) :pylon))
                 [[0 -1] [1 0] [0 1] [-1 0]])))

(defn- match-recipe [inv pref]
  (let [ok? (fn [rk] (let [r (get recipes rk)]
                       (and r (every? (fn [[k q]] (>= (get inv k 0) q)) (:inputs r)))))]
    (cond
      (and pref (ok? pref)) pref
      (ok? :astral-gear)    :astral-gear
      (ok? :sun-ingot)      :sun-ingot
      (ok? :moon-plate)     :moon-plate
      :else nil)))

(defn- deliver-to! [grid-a tx tz item del-a ess-a ev-a tick]
  (if-let [dst (get @grid-a [tx tz])]
    (case (:kind dst)
      :spire
      (do (swap! del-a update item (fnil inc 0))
          (swap! ess-a + (get-in items [item :essence] 2))
          (swap! ev-a conj {:kind :deliver :item item :x tx :z tz :tick tick})
          true)
      (:belt :catapult :catcher)
      (if (nil? (:out dst))
        (do (swap! grid-a assoc-in [[tx tz] :out] item)
            (swap! grid-a assoc-in [[tx tz] :progress] 0.0)
            true)
        false)
      :crucible
      (if (< (get-in dst [:inv item] 0) 4)
        (do (swap! grid-a update-in [[tx tz] :inv item] (fnil inc 0))
            (swap! grid-a assoc-in [[tx tz] :arm] 1.0)
            true)
        false)
      false)
    false))

(defn step!
  "Advance the Pure-Enchant Sunforge Valley simulation by 1 deterministic tick (20 Hz)."
  [world]
  (let [v (:valley world)
        st-a (:state world)
        st @st-a
        tick (:tick st)
        grid0 (active-grid world)
        grid-a (atom grid0)
        del-a (atom (:delivered st))
        ess-a (atom (:essence st))
        air-a (atom [])
        ev-a  (atom [])
        bn-a  (atom {})
        chord-used? (atom (:used-chord? st))
        cat-used?   (atom (:used-catapult? st))]
    ;; 1. Advance airborne parabolic Sky-Catapult crystals!
    (doseq [ab (:airborne st)]
      (let [nt (+ (:t ab) 0.055)]
        (if (>= nt 1.0)
          (let [[tx tz] (:to ab)]
            (when-not (deliver-to! grid-a tx tz (:item ab) del-a ess-a ev-a tick)
              (swap! air-a conj (assoc ab :t 0.99))))
          (swap! air-a conj (assoc ab :t nt)))))

    ;; 2. Step every placed machine
    (doseq [[[x z] _] grid0]
      (let [m (get @grid-a [x z])
            k (:kind m)
            [dx dz] (get dir-delta (:dir m) [1 0])
            tx (+ x dx) tz (+ z dz)
            chords (chord-count grid0 x z)
            h-mult (+ 1.0 (* 0.75 chords))]
        ;; Decay Brass Manipulator Arm animation cleanly
        (when (> (or (:arm m) 0.0) 0.0)
          (swap! grid-a assoc-in [[x z] :arm] (max 0.0 (- (:arm m) 0.14))))
        (case k
          :extractor
          (when-let [vein (get (:veins v) [x z])]
            (when (pos? chords) (reset! chord-used? true))
            (let [np (+ (:progress m) (* 0.055 h-mult))]
              (if (>= np 1.0)
                (if (deliver-to! grid-a tx tz vein del-a ess-a ev-a tick)
                  (swap! grid-a assoc-in [[x z] :progress] (- np 1.0))
                  (do (swap! grid-a assoc-in [[x z] :progress] 1.0)
                      (swap! bn-a assoc [x z] :backed-up)))
                (swap! grid-a assoc-in [[x z] :progress] np))))

          :belt
          (when-let [it (:out m)]
            (let [np (+ (:progress m) 0.14)]
              (if (>= np 1.0)
                (if (deliver-to! grid-a tx tz it del-a ess-a ev-a tick)
                  (do (swap! grid-a assoc-in [[x z] :out] nil)
                      (swap! grid-a assoc-in [[x z] :progress] 0.0))
                  (do (swap! grid-a assoc-in [[x z] :progress] 1.0)
                      (swap! bn-a assoc [x z] :backed-up)))
                (swap! grid-a assoc-in [[x z] :progress] np))))

          :crucible
          (let [inv (:inv m)
                rk  (match-recipe inv (:recipe m))]
            (cond
              (:out m)
              (if (deliver-to! grid-a tx tz (:out m) del-a ess-a ev-a tick)
                (do (swap! grid-a assoc-in [[x z] :out] nil)
                    (swap! grid-a assoc-in [[x z] :arm] 1.0))
                (swap! bn-a assoc [x z] :backed-up))

              rk
              (do
                (when (pos? chords) (reset! chord-used? true))
                (let [r (get recipes rk)
                      np (+ (:progress m) (* (/ 1.0 (double (:ticks r))) h-mult))]
                  (if (>= np 1.0)
                    (let [ninv (reduce (fn [a [ik iq]] (update a ik - iq)) inv (:inputs r))]
                      (swap! grid-a assoc-in [[x z] :inv] ninv)
                      (swap! grid-a assoc-in [[x z] :out] rk)
                      (swap! grid-a assoc-in [[x z] :progress] 0.0)
                      (swap! ev-a conj {:kind :craft :item rk :x x :z z :tick tick}))
                    (swap! grid-a assoc-in [[x z] :progress] np))))

              :else
              (when (and (empty? (filter #(pos? (val %)) inv)) (> tick 20))
                (swap! bn-a assoc [x z] :starved))))

          :catapult
          (when-let [it (:out m)]
            (let [target (first (keep (fn [dist]
                                        (let [cx (+ x (* dx dist)) cz (+ z (* dz dist))]
                                          (when (= (:kind (get grid0 [cx cz])) :catcher) [cx cz])))
                                      (range 2 7)))]
              (if target
                (do (reset! cat-used? true)
                    (swap! grid-a assoc-in [[x z] :out] nil)
                    (swap! grid-a assoc-in [[x z] :arm] 1.0)
                    (swap! air-a conj {:item it :from [x z] :to target :t 0.0})
                    (swap! ev-a conj {:kind :launch :item it :x x :z z :tick tick}))
                (swap! bn-a assoc [x z] :no-catcher))))

          :catcher
          (when-let [it (:out m)]
            (when (deliver-to! grid-a tx tz it del-a ess-a ev-a tick)
              (swap! grid-a assoc-in [[x z] :out] nil)))

          nil)))

    ;; 3. Commit O(Δ) machine state updates to `datom.db.multiverse`
    (let [deltas (atom [])]
      (doseq [[pos nm] @grid-a]
        (let [om (get grid0 pos) id (:id nm)]
          (doseq [k [:progress :inv :out :arm]]
            (when (not= (get nm k) (get om k))
              (swap! deltas conj [id k (get nm k) true])))))
      (when (seq @deltas) (mv/transact! (:mv world) @deltas)))

    ;; 4. Advance Vertical Slice Contracts
    (let [del @del-a
          cidx (:contract-idx st)
          cur (when (< cidx (count contracts)) (nth contracts cidx))
          done? (and cur
                     (every? (fn [[ik q]] (>= (get del ik 0) q)) (:requires cur))
                     (or (not (:needs-chord? cur)) @chord-used?)
                     (or (not (:needs-catapult? cur)) @cat-used?))
          next-cidx (if done? (inc cidx) cidx)]
      (when done? (swap! ev-a conj {:kind :contract-cleared :contract (:id cur) :tick tick}))
      (swap! st-a assoc
             :tick (inc tick)
             :delivered del
             :essence @ess-a
             :contract-idx next-cidx
             :used-chord? @chord-used?
             :used-catapult? @cat-used?
             :airborne @air-a
             :bottlenecks @bn-a
             :events @ev-a)
      {:tick (inc tick) :delivered del :contract-idx next-cidx :bottlenecks @bn-a :events @ev-a})))

(defn forecast!
  "Zero-Copy Multiverse Forecast: clones the immutable entity snapshot, simulates
   `ticks` ahead headlessly, and returns projected items/min & bottleneck beacons."
  ([world] (forecast! world 240))
  ([world ticks]
   (let [t0 (now-us)
         st0 @(:state world)
         del0 (:delivered st0)
         ents (vec (filter #(and (:kind %) (not= (:kind %) :removed))
                           (vals (:by-id @(:world/state (:mv world))))))
         forked {:valley (:valley world)
                 :mv (mv/create-world ents [:x :z :progress :arm] :id)
                 :state (atom (assoc st0 :bottlenecks {} :events []))}
         b-cnt (atom {})]
     (dotimes [_ ticks]
       (let [r (step! forked)]
         (doseq [[pos kind] (:bottlenecks r)]
           (swap! b-cnt update [pos kind] (fnil inc 0)))))
     (let [t1 (now-us)
           del1 (:delivered @(:state forked))
           rates (into {} (for [[k v1] del1
                                :let [dv (- v1 (get del0 k 0))]
                                :when (pos? dv)]
                            [(name k) (int (+ 0.5 (/ (* (double dv) 1200.0) (double (max 1 ticks)))))]))
           hotspots (vec (keep (fn [[[pos kind] c]]
                                 (when (> c (* ticks 0.25))
                                   {:x (first pos) :z (second pos) :kind (name kind)}))
                               @b-cnt))]
       {:elapsed-us (- t1 t0)
        :projected-per-min rates
        :hotspots hotspots}))))

(defn frame-dto
  "Build compact JSON-ready snapshot streamed directly from Pure Enchant to the
   thin HD-2D WebGL2 viewport (single source of truth!)."
  [world]
  (let [st @(:state world)
        grid (active-grid world)
        chords (atom [])
        lights (atom [{:x 7.5 :z 5.5 :r 1.0 :g 0.82 :b 0.36 :i 2.4 :rad 5.5}])
        machines-v
        (mapv (fn [[_ m]]
                (let [x (:x m) z (:z m) k (:kind m)
                      cc (chord-count grid x z)]
                  (when (and (= k :pylon) (< (count @lights) 15))
                    (swap! lights conj {:x (+ x 0.5) :z (+ z 0.5) :r 0.25 :g 0.96 :b 0.92 :i 1.9 :rad 4.2}))
                  (when (and (= k :crucible) (< (count @lights) 15))
                    (swap! lights conj {:x (+ x 0.5) :z (+ z 0.5) :r 1.0 :g 0.54 :b 0.16 :i 1.8 :rad 3.8}))
                  (when (and (pos? cc) (or (= k :crucible) (= k :extractor)))
                    (doseq [[dx dz] [[0 -1] [1 0] [0 1] [-1 0]]]
                      (when (= (:kind (get grid [(+ x dx) (+ z dz)])) :pylon)
                        (swap! chords conj [x z (+ x dx) (+ z dz)]))))
                  {:k (name k) :x x :z z :d (name (or (:dir m) :e))
                   :p (double (or (:progress m) 0.0))
                   :o (when (:out m) (name (:out m)))
                   :a (double (or (:arm m) 0.0))
                   :c cc
                   :pa (or (:placed-at m) 0)
                   :inv (into {} (map (fn [[ik q]] [(name ik) q]) (:inv m)))}))
              grid)
        air-v (mapv (fn [ab]
                      {:item (name (:item ab)) :from (:from ab) :to (:to ab) :t (:t ab)})
                    (:airborne st))
        cur-c (nth contracts (min (:contract-idx st) (dec (count contracts))))]
    {:tick (:tick st)
     :essence (:essence st)
     :sun-phase (:sun-phase st)
     :delivered (into {} (map (fn [[k v]] [(name k) v]) (:delivered st)))
     :contract-idx (:contract-idx st)
     :all-cleared? (>= (:contract-idx st) (count contracts))
     :contract {:id (name (:id cur-c)) :title (:title cur-c) :desc (:desc cur-c)
                :requires (into {} (map (fn [[k v]] [(name k) v]) (:requires cur-c)))}
     :undo-depth (count (:undo-stack st))
     :machines machines-v
     :airborne air-v
     :chords @chords
     :lights @lights
     :events (mapv (fn [ev]
                     (let [e0 (if (:kind ev) (assoc ev :kind (name (:kind ev))) ev)
                           e1 (if (:item e0) (assoc e0 :item (name (:item e0))) e0)
                           e2 (if (:machine e1) (assoc e1 :machine (name (:machine e1))) e1)]
                       (if (:contract e2) (assoc e2 :contract (name (:contract e2))) e2)))
                   (:events st))}))
