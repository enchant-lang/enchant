(ns gaming.scene
  "Eidolon Procedural 3D Diorama Scene Compiler.

   Transforms a concise ~15-line `gaming.dsl` level into a rich, renderer-agnostic
   3D Diorama Scene IR complete with:
   - Sculpted floating-island volcanic cliff strata tapering into the sky
   - Automatic cascading 3D waterfalls wherever turquoise water meets open sky
   - Hand-laid beveled sandstone tiles, mossy terraces, gilded temple walls
   - Auto-oriented grand carved stone archways casting sunlight shadows
   - Multi-tier swaying trees, warm brass sanctuary lanterns, distant floating spires,
     and drifting sunlit cloud banks!"
  (:require [gaming.dsl :as dsl]))

(defn- hash2 [x z]
  (let [n (+ (* x 73856093) (* z 19349663) (* x z 83492791))]
    (/ (double (mod (abs n) 997)) 997.0)))

(defn- tile-kind-at [level x z]
  (let [w (:width level) h (:height level)]
    (if (and (>= x 0) (< x w) (>= z 0) (< z h))
      (:kind (nth (:tiles level) (+ (* z w) x)))
      :void)))

(defn- solid-island? [k]
  (not (or (= k :void) (= k :bridge))))

(defn compile-diorama
  "Compile a canonical `gaming.dsl` level into a rich 3D Diorama Scene IR."
  [level]
  (let [w (:width level)
        h (:height level)
        cx (* 0.5 (double w))
        cz (* 0.5 (double h))
        tiles-ir    (atom [])
        cliffs-ir   (atom [])
        waterfalls  (atom [])
        walls-ir    (atom [])
        trees-ir    (atom [])
        lanterns-ir (atom [])
        arches-ir   (atom [])
        lights-ir   (atom [])]
    ;; 1. Compile tiles, cliff undersides, waterfalls, walls, trees, lanterns, arches
    (doseq [t (:tiles level)]
      (let [x (:x t) z (:z t) k (:kind t)
            fx (+ (double x) 0.5)
            fz (+ (double z) 0.5)
            jit (hash2 x z)]
        (when (solid-island? k)
          ;; Top surface tile
          (swap! tiles-ir conj
                 {:x fx :z fz :ix x :iz z :kind (name k)
                  :h-jit (* (- jit 0.5) 0.04)
                  :c-jit (* (- (hash2 (+ x 17) (+ z 31)) 0.5) 0.07)})
          ;; Floating volcanic rock cliff underside (deeper in the center of the island!)
          (let [void-n? (not (solid-island? (tile-kind-at level x (dec z))))
                void-s? (not (solid-island? (tile-kind-at level x (inc z))))
                void-w? (not (solid-island? (tile-kind-at level (dec x) z)))
                void-e? (not (solid-island? (tile-kind-at level (inc x) z)))
                edge-count (+ (if void-n? 1 0) (if void-s? 1 0) (if void-w? 1 0) (if void-e? 1 0))
                depth (+ 1.25 (* (- 4 edge-count) 0.55) (* jit 1.15))]
            (swap! cliffs-ir conj
                   {:x fx :z fz :depth depth :taper (+ 0.28 (* jit 0.34))
                    :edge? (> edge-count 0) :seed jit}))
          ;; Cascading 3D waterfalls wherever water borders open sky/chasm!
          (when (= k :water)
            (doseq [[dx dz dir-name] [[0 -1 "n"] [0 1 "s"] [-1 0 "w"] [1 0 "e"]]]
              (let [nk (tile-kind-at level (+ x dx) (+ z dz))]
                (when (or (= nk :void) (= nk :bridge))
                  (swap! waterfalls conj
                         {:x (+ fx (* 0.48 dx)) :z (+ fz (* 0.48 dz))
                          :dx dx :dz dz :dir dir-name
                          :height (+ 5.5 (* jit 2.2)) :seed jit})))))
          ;; Architectural structures
          (case k
            :wall
            (swap! walls-ir conj {:x fx :z fz :height (+ 1.28 (* jit 0.14)) :seed jit})

            :tree
            (swap! trees-ir conj {:x fx :z fz
                                  :scale (+ 0.88 (* jit 0.36))
                                  :rot (* jit 6.28318)
                                  :variant (mod (+ (* x 7) (* z 13)) 3)})

            :lantern
            (do
              (swap! lanterns-ir conj {:x fx :z fz :seed jit})
              (swap! lights-ir conj {:x fx :y 1.48 :z fz
                                     :color [1.0 0.72 0.34] :intensity 2.4 :radius 5.5 :kind "lantern"}))

            :arch
            (let [n-solid? (= (tile-kind-at level x (dec z)) :wall)
                  s-solid? (= (tile-kind-at level x (inc z)) :wall)
                  ;; If walls are north/south, orient arch spanning N-S (player walks E-W)
                  axis (if (or n-solid? s-solid?) "ns" "ew")]
              (swap! arches-ir conj {:x fx :z fz :axis axis}))

            nil))))
    ;; 2. Add hero dynamic point lights (Sun-Core goal, Switches, Sentinels, Keys)
    (let [[gx gz] (:goal level)]
      (swap! lights-ir conj {:x (+ gx 0.5) :y 1.35 :z (+ gz 0.5)
                             :color [1.0 0.84 0.36] :intensity 3.4 :radius 7.0 :kind "goal"}))
    (doseq [sw (:switches level)]
      (swap! lights-ir conj {:x (+ (:x sw) 0.5) :y 0.55 :z (+ (:z sw) 0.5)
                             :color [0.35 0.92 1.0] :intensity 1.4 :radius 3.8 :kind "switch" :channel (:channel sw)}))
    (doseq [sent (:sentinels level)]
      (swap! lights-ir conj {:x (+ (:x sent) 0.5) :y 1.45 :z (+ (:z sent) 0.5)
                             :color [1.0 0.22 0.24] :intensity 2.6 :radius 5.2 :kind "sentinel"}))
    (doseq [pt (:portals level)]
      (swap! lights-ir conj {:x (+ (:x pt) 0.5) :y 0.85 :z (+ (:z pt) 0.5)
                             :color [0.76 0.34 1.0] :intensity 2.3 :radius 4.6 :kind "portal"}))
    (doseq [wp (:windpads level)]
      (swap! lights-ir conj {:x (+ (:x wp) 0.5) :y 0.45 :z (+ (:z wp) 0.5)
                             :color [0.24 0.96 0.94] :intensity 1.4 :radius 3.2 :kind "wind"}))
    ;; 3. Distant floating background sky spires & sunlit cloud banks for epic scale!
    (let [spires
          (vec (for [i (range 8)]
                 (let [ang (+ (* (double i) 0.785) 0.42)
                       dist (+ (* 0.85 (max (double w) (double h))) 14.0 (* (hash2 i 7) 10.0))
                       sx (+ cx (* (ec.math/cos ang) dist))
                       sz (+ cz (* (ec.math/sin ang) dist))]
                   {:x sx :y (+ -6.2 (* (hash2 i 19) 4.0)) :z sz
                    :rx (+ 1.1 (* (hash2 i 29) 1.6))
                    :ry (+ 2.4 (* (hash2 i 41) 3.8))
                    :tower? (> (hash2 i 53) 0.45)})))
          clouds
          (vec (for [i (range 18)]
                 (let [s1 (hash2 i 91) s2 (hash2 i 113) s3 (hash2 i 137)]
                   {:x (+ cx (* (- s1 0.5) (+ (double w) 34.0)))
                    :y (+ -5.8 (* (- s2 0.5) 3.8))
                    :z (+ cz (* (- s3 0.5) (+ (double h) 30.0)))
                    :sx (+ 2.8 (* s1 4.2))
                    :sy (+ 0.65 (* s2 0.55))
                    :sz (+ 2.2 (* s3 3.2))
                    :speed (+ 0.14 (* s2 0.22))})))]
      {:level-id (name (:id level))
       :name (:name level)
       :subtitle (:subtitle level)
       :chapter (:chapter level)
       :lore (:lore level)
       :hint (:hint level)
       :mood (name (:mood level))
       :palette (:palette level)
       :max-echoes (:max-echoes level)
       :par-echoes (:par-echoes level)
       :par-ticks (:par-ticks level)
       :width w :height h :center [cx cz]
       :spawn (:spawn level)
       :goal (:goal level)
       :tiles @tiles-ir
       :cliffs @cliffs-ir
       :waterfalls @waterfalls
       :walls @walls-ir
       :trees @trees-ir
       :lanterns @lanterns-ir
       :arches @arches-ir
       :switches (mapv #(update % :id name) (:switches level))
       :gates (mapv #(update % :id name) (:gates level))
       :bridges (mapv #(update % :id name) (:bridges level))
       :keys (mapv #(update % :id name) (:keys level))
       :vaults (mapv #(update % :id name) (:vaults level))
       :windpads (mapv #(update % :id name) (:windpads level))
       :portals (mapv #(-> % (update :id name) (update :pair name) (update :slot name)) (:portals level))
       :sentinels (mapv #(update % :id name) (:sentinels level))
       :lights @lights-ir
       :spires spires
       :clouds clouds})))
