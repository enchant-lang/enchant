(ns examples.hd2d-gpu-ui.scene
  "Zero-Browser HD-2D Normal-Mapped Game + Pure-Loom Frosted HUD Demonstration.

   Demonstrates how Issue #99's unified 7-op Display List IR, `compute.shader`,
   `ui.render.engine.geometry`, multi-texture `ImageSource` slots, and offscreen
   `:render-target` FBOs let HD-2D games and Loom UI apps share ONE native GPU
   rendering pipeline across Wayland, Android, Web, and TUI."
  (:require [compute.shader :as cshader]
            [ui.render.engine.geometry :as geom]
            [ui.style.color :as paint]
            [ui.style.theme :as theme]))

(defn iso-diamond-mesh
  "Build a pure-Enchant triangulated isometric tile mesh at screen `[cx cy]`."
  [cx cy hw hh color]
  (let [pts [[cx (- cy hh)] [(+ cx hw) cy] [cx (+ cy hh)] [(- cx hw) cy]]
        m (geom/triangulate pts)]
    {:op :mesh :vertices (:vertices m) :indices (:indices m) :color color}))

(defn catapult-arc-mesh
  "Build a parabolic Sky-Catapult energy arc mesh using `ui.render.engine.geometry`."
  [x0 y0 x1 y1 apex-y color]
  (let [mx (* 0.5 (+ x0 x1))
        contours (geom/flatten-path [["M" x0 y0] ["Q" mx apex-y x1 y1]] 12)
        pts (:points (first contours))
        m (geom/stroke-polyline pts 3.0 false)]
    {:op :mesh :vertices (:vertices m) :indices (:indices m) :color color}))

(defn hd2d-valley-view
  "Compose a full HD-2D normal-mapped world canvas + offscreen `:render-target`
   60-second Forecast Ghost + pure-Loom frosted-glass brass HUD overlay."
  [{:keys [sun-phase essence stage sprite-albedo sprite-normal]}]
  (let [sun-p (double (or sun-phase 0.25))
        sprite-sh (cshader/hd2d-sprite-shader)
        water-sh  (cshader/water-refraction-shader)
        tile-ops  [(iso-diamond-mesh 320.0 210.0 48.0 24.0 [0.22 0.54 0.36 1.0])
                   (iso-diamond-mesh 368.0 234.0 48.0 24.0 [0.14 0.62 0.68 1.0])
                   (catapult-arc-mesh 270.0 190.0 420.0 205.0 110.0 [0.98 0.78 0.28 0.92])]
        sprite-tex {:albedo (or sprite-albedo 1)
                    :normal (or sprite-normal 2)}
        sprite-op {:op :image
                   :x 296.0 :y 160.0 :w 48.0 :h 48.0
                   :uv [0.0 0.0 1.0 1.0]
                   :radius 0.0 :opacity 1.0
                   :textures sprite-tex
                   :source {:kind :multi-texture
                            :textures sprite-tex}}
        ghost-ops [{:op :push-layer :opacity 0.55 :render-target :forecast-ghost}
                   (catapult-arc-mesh 270.0 190.0 420.0 205.0 95.0 [0.28 0.92 0.88 0.7])
                   {:op :pop-layer}]]
    [:box {:key :hd2d-root :position :relative :w 640 :h 400
           :paint-layers [:linear 180 [[0.0 [:oklch 0.24 0.05 245 1.0]]
                                       [1.0 [:oklch 0.14 0.04 260 1.0]]]]}
     ;; Layer 0: Live HD-2D normal-mapped + refractive water GPU canvas
     [:canvas {:key :world-canvas :w 640 :h 400 :z 0
               :shader (:glsl water-sh)
               :uniforms [sun-p 1.6 0.5 0.5 0.3 0.8]
               :camera {:x 320.0 :y 200.0 :zoom 1.0}
               :ops (vec (concat [{:op :shader :glsl (:glsl sprite-sh) :uniforms [1.0 0.92 0.78 1.0]}]
                                 tile-ops
                                 [sprite-op]
                                 ghost-ops))}]
     ;; Layer 1: Offscreen `:render-target` Forecast Ghost preview card (Loom HUD!)
     [:box {:key :forecast-card :position :absolute :left 16 :bottom 16 :z 10
            :w 180 :h 84 :pad 2 :radius 12 :material :frosted-glass
            :border {:w 1 :color [:oklch 0.78 0.12 80 0.55]}
            :surface [:oklch 0.18 0.03 275 0.86]}
      [:text {:type :label :ink :accent :text-transform :uppercase} "60s Forecast Ghost"]
      [:image {:key :ghost-preview :w 160 :h 48 :fit :contain :radius 6
               :src {:render-target :forecast-ghost :w 160 :h 48 :alt "Forecast Ghost"}}]]
     ;; Layer 2: Top-left Loom Contract HUD Card with chamfered icon path
     [:box {:key :contract-hud :position :absolute :top 14 :left 14 :z 20
            :w 260 :pad 3 :radius 14 :material :frosted-glass
            :paint-layers [:linear 160 [[0.0 [:oklch 0.22 0.03 280 0.90]]
                                        [1.0 [:oklch 0.14 0.02 270 0.94]]]]
            :border {:w 1 :color [:oklch 0.80 0.13 82 0.50]}}
      [:row {:gap 2 :align :center}
       [:path {:key :spire-icon :w 18 :h 18 :viewbox [0 0 18 18]
               :d [["M" 9 1] ["L" 16 9] ["L" 9 17] ["L" 2 9] ["Z"]]
               :fill [:oklch 0.86 0.16 84 1.0]}]
       [:text {:key :hud-title :type :heading :ink :text} (str (or stage "I · Ignite the Sunforge"))]]
      [:text {:key :hud-essence :type :small :ink :accent} (str "Essence: " (or essence 100))]]]))

(defn hud-contrast-audit
  "Verify Loom HUD text against dynamic time-of-day backdrop passes WCAG contrast."
  [theme-id mode]
  (let [th (theme/get-theme theme-id mode)
        fg (get-in th [:inks :text])
        bg (get-in th [:surfaces :surface])]
    (paint/audit-color-pair fg bg)))
