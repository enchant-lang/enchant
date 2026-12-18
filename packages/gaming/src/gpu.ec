(ns ^:native gaming.gpu
  "Pure-Enchant Native GPU Shader & Unified Display List IR Engine for `packages/gaming`.

   Unifies all Enchant games (*Sunforge Valley*, *Echoes of Sunspire*, *Leyforge*,
   *Noctiluca*, *Vesper*) onto Enchant v0.98's native rendering pipeline:
     - `compute.shader` dual GLSL ES 3.00 + SPIR-V 1.3 compilation
     - `ui.render.engine.geometry` triangulated meshes & Bezier/polyline strokes
     - `ui.render.engine.scene/gl-frame` unified Display List IR + offscreen `:render-target` FBOs
     - `ec.gl/submit!` + `ui.render.desktop.gpu/render-headless` + Web + TUI parity
     - `ui.style.color/audit-color-pair` WCAG contrast verification for Loom HUDs"
  (:require [compute.shader :as cshader]
            [gaming.engine :as geng]
            [ui.render.desktop.gpu :as gpu-gui]
            [ui.render.engine.geometry :as geom]
            [ui.render.engine.scene :as ui-scene]
            [ui.render.session :as live]
            [ui.render.terminal :as tui]
            [ui.render.web :as ui-web]
            [ui.style.color :as paint]
            [ui.style.theme :as theme]))

;; ── Pure-Enchant Game Shaders (GLSL ES 3.00 + SPIR-V 1.3 via `compute.shader`) ─

(defn cel-toon-shader
  "3-band cel-shaded toon + Fresnel rim + ink-outline shader for *Leyforge* and *Sunspire*."
  []
  (cshader/compile-glsl-es300
    {:name :gaming-cel-toon
     :inputs [[:vec2 'v_uv] [:vec3 'v_normal] [:vec3 'v_view_dir]]
     :uniforms [[:vec4 'u_albedo]
                [:vec3 'u_sun_dir]
                [:vec3 'u_sun_color]
                [:vec3 'u_rim_color]
                [:f32 'u_ink_threshold]]
     :stmts
     [[:def :vec3 'n [:normalize 'v_normal]]
      [:def :vec3 'l [:normalize 'u_sun_dir]]
      [:def :vec3 'v [:normalize 'v_view_dir]]
      [:def :f32 'ndotl [:clamp [:dot 'n 'l] 0.0 1.0]]
      [:def :f32 'band [:+ 0.32 [:+ [:* 0.34 [:step 0.25 'ndotl]] [:* 0.34 [:step 0.65 'ndotl]]]]]
      [:def :f32 'ndotv [:clamp [:dot 'n 'v] 0.0 1.0]]
      [:def :f32 'rim [:pow [:- 1.0 'ndotv] 3.0]]
      [:def :f32 'ink [:step 'u_ink_threshold 'ndotv]]
      [:def :vec3 'lit [:* [:swizzle 'u_albedo :rgb] [:* 'u_sun_color 'band]]]
      [:set 'lit [:+ 'lit [:* 'u_rim_color [:* 'rim 0.45]]]]
      [:set 'lit [:* 'lit [:mix 0.14 1.0 'ink]]]
      [:return-color [:vec4 'lit [:swizzle 'u_albedo :a]]]]}))

(defn lagoon-biolum-shader
  "Beat-reactive bioluminescent water & tidal ripple shader for *Noctiluca*."
  []
  (cshader/compile-glsl-es300
    {:name :gaming-noctiluca-lagoon
     :inputs [[:vec2 'v_uv]]
     :uniforms [[:f32 'u_time]
                [:f32 'u_beat]
                [:f32 'u_aspect]
                [:vec4 'u_ripple0]
                [:vec4 'u_ripple1]]
     :textures ['u_tex0]
     :stmts
     [[:def :vec3 'base [:swizzle [:sample 'u_tex0 'v_uv] :rgb]]
      [:def :f32 'wet [:smoothstep 0.04 0.22 [:- [:min [:swizzle 'base :g] [:swizzle 'base :b]] [:swizzle 'base :r]]]]
      [:def :vec2 'p [:* 'v_uv [:vec2 'u_aspect 1.0]]]
      [:def :vec2 'w [:vec2 [:sin [:+ [:* [:swizzle 'p :y] 96.0] 'u_time]]
                            [:cos [:- [:* [:swizzle 'p :x] 72.0] 'u_time]]]]
      [:def :f32 'd0 [:length [:- 'p [:* [:swizzle 'u_ripple0 :xy] [:vec2 'u_aspect 1.0]]]]]
      [:def :f32 'd1 [:length [:- 'p [:* [:swizzle 'u_ripple1 :xy] [:vec2 'u_aspect 1.0]]]]]
      [:def :f32 'r0 [:* [:exp [:* -80.0 [:abs [:- 'd0 [:* [:swizzle 'u_ripple0 :z] 0.16]]]]]
                         [:swizzle 'u_ripple0 :w]]]
      [:def :f32 'r1 [:* [:exp [:* -80.0 [:abs [:- 'd1 [:* [:swizzle 'u_ripple1 :z] 0.16]]]]]
                         [:swizzle 'u_ripple1 :w]]]
      [:def :f32 'pulse [:+ 0.85 [:* 0.30 [:sin [:* 'u_beat 6.2831853]]]]]
      [:def :vec3 'c [:swizzle [:sample 'u_tex0 [:+ 'v_uv [:* 'w [:* 0.0020 'wet]]]] :rgb]]
      [:set 'c [:+ 'c [:* [:vec3 0.24 0.92 1.0] [:* 'wet [:* 'pulse [:* 0.22 [:+ 'r0 'r1]]]]]]]
      [:return-color [:vec4 'c 1.0]]]}))

(defn diorama-sky-shader
  "Time-of-day atmospheric gradient + solar halo shader shared across Enchant games."
  []
  (cshader/compile-glsl-es300
    {:name :gaming-diorama-sky
     :inputs [[:vec2 'v_uv]]
     :uniforms [[:vec3 'u_zenith]
                [:vec3 'u_horizon]
                [:vec2 'u_sun_pos]
                [:vec3 'u_sun_glow]]
     :stmts
     [[:def :f32 't [:clamp [:swizzle 'v_uv :y] 0.0 1.0]]
      [:def :vec3 'sky [:mix 'u_horizon 'u_zenith [:pow 't 0.72]]]
      [:def :f32 'sd [:length [:- 'v_uv 'u_sun_pos]]]
      [:def :f32 'halo [:exp [:* -9.0 'sd]]]
      [:return-color [:vec4 [:+ 'sky [:* 'u_sun_glow [:* 'halo 0.65]]] 1.0]]]}))

(defn compile-shader-suite
  "Compile the full pure-Enchant shader catalog (GLSL ES 3.00 + SPIR-V 1.3)."
  []
  (let [hd2d     (cshader/hd2d-sprite-shader)
        water    (cshader/water-refraction-shader)
        cel      (cel-toon-shader)
        lagoon   (lagoon-biolum-shader)
        sky      (diorama-sky-shader)
        spirv-ok (cshader/compile-ui-quad-spirv {:rich? true})]
    {:shaders {:hd2d-sprite hd2d
               :water-refraction water
               :cel-toon cel
               :lagoon-biolum lagoon
               :diorama-sky sky}
     :spirv-compositor {:word-count (:word-count spirv-ok)
                        :byte-len (:byte-len spirv-ok)
                        :stride (:stride spirv-ok)
                        :validation (:validation spirv-ok)}
     :count 6}))

;; ── Pure-Enchant Mesh & Arc Builders (`ui.render.engine.geometry`) ──────────

(defn iso-tile-mesh
  "Triangulated isometric diamond tile mesh at `[cx cy]`."
  [cx cy hw hh color]
  (let [pts [[cx (- cy hh)] [(+ cx hw) cy] [cx (+ cy hh)] [(- cx hw) cy]]
        m (geom/triangulate pts)]
    {:op :mesh :vertices (:vertices m) :indices (:indices m) :color color}))

(defn hex-cell-mesh
  "Triangulated regular hexagon mesh at `[cx cy]` with radius `r`."
  [cx cy r color]
  (let [pts (mapv (fn [k]
                    (let [ang (* k (/ 3.141592653589793 3.0))]
                      [(+ cx (* r (ec.math/cos ang)))
                       (+ cy (* r (ec.math/sin ang)))]))
                  (range 6))
        m (geom/triangulate pts)]
    {:op :mesh :vertices (:vertices m) :indices (:indices m) :color color}))

(defn energy-arc-mesh
  "Quadratic Bezier arc mesh (Sky-Catapults, Sun-Portals, Harmonic Links)."
  [x0 y0 x1 y1 apex-y width color]
  (let [mx (* 0.5 (+ x0 x1))
        contours (geom/flatten-path [["M" x0 y0] ["Q" mx apex-y x1 y1]] 10)
        pts (:points (first contours))
        m (geom/stroke-polyline pts (double width) false)]
    {:op :mesh :vertices (:vertices m) :indices (:indices m) :color color}))

(defn- iso-project [x z ox oy tw th]
  [(+ ox (* (- (double x) (double z)) (* 0.5 tw)))
   (+ oy (* (+ (double x) (double z)) (* 0.5 th)))])

;; ── Unified Loom Frosted HUD Shell ──────────────────────────────────────────

(defn- loom-hud-card [key-id title subtitle stats-text]
  [:box {:key key-id :position :absolute :top 14 :left 14 :z 20
         :w 290 :pad 3 :radius 14 :material :frosted-glass
         :paint-layers [:linear 160 [[0.0 [:oklch 0.22 0.03 280 0.90]]
                                     [1.0 [:oklch 0.14 0.02 270 0.94]]]]
         :border {:w 1 :color [:oklch 0.80 0.13 82 0.50]}}
   [:row {:gap 2 :align :center}
    [:path {:key (keyword (str (name key-id) "-emblem"))
            :w 18 :h 18 :viewbox [0 0 18 18]
            :d [["M" 9 1] ["L" 16 9] ["L" 9 17] ["L" 2 9] ["Z"]]
            :fill [:oklch 0.86 0.16 84 1.0]}]
    [:text {:key (keyword (str (name key-id) "-title")) :type :heading :ink :text} (str title)]]
   [:text {:key (keyword (str (name key-id) "-sub")) :type :small :ink :muted} (str subtitle)]
   [:text {:key (keyword (str (name key-id) "-stats")) :type :small :ink :accent} (str stats-text)]])

(defn- fbo-preview-card [key-id label rt-key alt-text]
  [:box {:key key-id :position :absolute :left 16 :bottom 16 :z 10
         :w 190 :h 86 :pad 2 :radius 12 :material :frosted-glass
         :border {:w 1 :color [:oklch 0.78 0.12 80 0.55]}
         :surface [:oklch 0.18 0.03 275 0.86]}
   [:text {:type :label :ink :accent :text-transform :uppercase} (str label)]
   [:image {:key (keyword (str (name key-id) "-img")) :w 168 :h 48 :fit :contain :radius 6
            :src {:render-target rt-key :w 168 :h 48 :alt (str alt-text)}}]])

;; ── Per-Game Unified GPU Display List Views ─────────────────────────────────

(def ^:private machine-colors
  {:spire     [0.98 0.82 0.30 1.0]
   :extractor [0.34 0.86 0.62 1.0]
   :crucible  [0.95 0.48 0.26 1.0]
   :pylon     [0.42 0.74 0.98 1.0]
   :belt      [0.64 0.68 0.76 0.95]
   :catapult  [0.98 0.78 0.28 1.0]
   :catcher   [0.52 0.92 0.88 1.0]})

(defn sunforge-gpu-view
  "Compile a live `gaming.hd2d.engine` Sunforge Valley world into Enchant's unified
   GPU Display List IR with normal-mapped sprites, isometric meshes, Sky-Catapult arcs,
   and an offscreen `:forecast-ghost` FBO."
  [world & [{:keys [sprite-albedo sprite-normal forecast]}]]
  (let [st @(:state world)
        grid (geng/active-by-pos (:mv world))
        sprite-sh (cshader/hd2d-sprite-shader)
        water-sh  (cshader/water-refraction-shader)
        tile-ops  (vec (for [[[x z] m] grid]
                         (let [[px py] (iso-project (- x 7) (- z 7) 320.0 190.0 36.0 18.0)]
                           (iso-tile-mesh px py 17.0 9.0 (get machine-colors (:kind m) [0.4 0.7 0.5 1.0])))))
        arc-ops   (vec (for [[_ m] grid :when (= (:kind m) :catapult)]
                         (let [[x0 y0] (iso-project (- (:x m) 7) (- (:z m) 7) 320.0 190.0 36.0 18.0)
                               [x1 y1] (iso-project (- (+ (:x m) 3) 7) (- (:z m) 7) 320.0 190.0 36.0 18.0)]
                           (energy-arc-mesh x0 y0 x1 y1 (- (min y0 y1) 46.0) 2.5 [0.98 0.78 0.28 0.92]))))
        sprite-tex {:albedo (or sprite-albedo 1) :normal (or sprite-normal 2)}
        sprite-op {:op :image :x 296.0 :y 154.0 :w 48.0 :h 48.0
                   :uv [0.0 0.0 1.0 1.0] :radius 0.0 :opacity 1.0
                   :textures sprite-tex
                   :source {:kind :multi-texture :textures sprite-tex}}
        ghost-ops [{:op :push-layer :opacity 0.58 :render-target :forecast-ghost}
                   (energy-arc-mesh 250.0 190.0 400.0 195.0 105.0 3.0 [0.28 0.92 0.88 0.75])
                   {:op :pop-layer}]
        sun-phase (double (mod (* 0.008 (double (or (:tick st) 0))) 1.0))
        ess (or (:essence st) 0)
        f-ess (or (:projected-essence forecast) ess)]
    [:box {:key :sunforge-gpu-root :position :relative :w 640 :h 400
           :paint-layers [:linear 180 [[0.0 [:oklch 0.24 0.05 245 1.0]]
                                       [1.0 [:oklch 0.14 0.04 260 1.0]]]]}
     [:canvas {:key :sunforge-canvas :w 640 :h 400 :z 0
               :shader (:glsl water-sh)
               :uniforms [sun-phase 1.6 0.5 0.5 0.3 0.8]
               :camera {:x 320.0 :y 200.0 :zoom 1.0}
               :ops (vec (concat [{:op :shader :glsl (:glsl sprite-sh) :uniforms [1.0 0.92 0.78 1.0]}]
                                 tile-ops
                                 arc-ops
                                 [sprite-op]
                                 ghost-ops))}]
     (fbo-preview-card :sunforge-forecast "60s Forecast Ghost" :forecast-ghost "Sunforge 60s forecast")
     (loom-hud-card :sunforge-hud
                    "Sunforge Valley"
                    (str "Stage " (inc (or (:stage-idx st) 0)) " · " (count grid) " machines")
                    (str "Essence " ess " · Projected " f-ess))]))

(defn sunspire-gpu-view
  "Compile a live `gaming.engine` Echoes of Sunspire session into Enchant's unified
   GPU Display List IR with cel-toon shaders, diorama tiles, laser arcs, and Golden Echo FBO."
  [session]
  (let [lvl (:level session)
        st  @(:state session)
        cel (cel-toon-shader)
        sky (diorama-sky-shader)
        cx0 (* 0.5 (double (or (:width lvl) 8)))
        cz0 (* 0.5 (double (or (:height lvl) 6)))
        tile-ops (vec (for [t (:tiles lvl) :when (not= (:kind t) :void)]
                        (let [[px py] (iso-project (- (:x t) cx0) (- (:z t) cz0) 320.0 200.0 34.0 17.0)
                              col (case (:kind t)
                                    :goal   [0.98 0.84 0.26 1.0]
                                    :switch [0.34 0.88 0.96 1.0]
                                    :gate   [0.92 0.36 0.28 1.0]
                                    :wall   [0.32 0.34 0.42 1.0]
                                    [0.24 0.56 0.44 1.0])]
                          (iso-tile-mesh px py 16.0 8.5 col))))
        echo-ops [{:op :push-layer :opacity 0.60 :render-target :echo-timeline}
                  (energy-arc-mesh 220.0 205.0 420.0 195.0 120.0 3.0 [0.98 0.82 0.28 0.85])
                  {:op :pop-layer}]]
    [:box {:key :sunspire-gpu-root :position :relative :w 640 :h 400}
     [:canvas {:key :sunspire-canvas :w 640 :h 400 :z 0
               :shader (:glsl sky)
               :uniforms [0.14 0.20 0.36 0.78 0.52 0.34 0.72 0.24 1.0 0.85 0.55]
               :camera {:x 320.0 :y 200.0 :zoom 1.0}
               :ops (vec (concat [{:op :shader :glsl (:glsl cel) :uniforms [0.92 0.86 0.74 1.0]}]
                                 tile-ops
                                 echo-ops))}]
     (fbo-preview-card :sunspire-echo-card "Golden Echo Timeline" :echo-timeline "Golden Echo preview")
     (loom-hud-card :sunspire-hud
                    (or (:name lvl) "Echoes of Sunspire")
                    (or (:subtitle lvl) "Time-Cloning Sanctuary")
                    (str "Tick " (:tick st) " · Echoes " (count (:echo-tapes st)) "/" (:max-echoes lvl)))]))

(defn leyforge-gpu-view
  "Compile a live `gaming.leyforge.sim` factory into Enchant's unified GPU Display List IR
   with 3-band cel-toon shader, machine meshes, and offscreen `:leyforge-forecast` FBO."
  [factory & [{:keys [forecast]}]]
  (let [st @(:state factory)
        grid (geng/active-by-pos (:mv factory))
        cel (cel-toon-shader)
        sky (diorama-sky-shader)
        tile-ops (vec (for [[[x z] m] grid]
                        (let [[px py] (iso-project (- x 8) (- z 8) 320.0 195.0 34.0 17.0)]
                          (iso-tile-mesh px py 16.0 8.5 (get machine-colors (:kind m) [0.46 0.68 0.84 1.0])))))
        ghost-ops [{:op :push-layer :opacity 0.55 :render-target :leyforge-forecast}
                   (energy-arc-mesh 240.0 210.0 395.0 185.0 115.0 2.8 [0.68 0.52 0.98 0.80])
                   {:op :pop-layer}]]
    [:box {:key :leyforge-gpu-root :position :relative :w 640 :h 400}
     [:canvas {:key :leyforge-canvas :w 640 :h 400 :z 0
               :shader (:glsl sky)
               :uniforms [0.16 0.14 0.30 0.66 0.42 0.52 0.65 0.22 0.96 0.78 0.44]
               :camera {:x 320.0 :y 200.0 :zoom 1.0}
               :ops (vec (concat [{:op :shader :glsl (:glsl cel) :uniforms [0.90 0.84 0.78 1.0]}]
                                 tile-ops
                                 ghost-ops))}]
     (fbo-preview-card :leyforge-forecast-card "240-Tick Forecast" :leyforge-forecast "Leyforge forecast")
     (loom-hud-card :leyforge-hud
                    "Leyforge Automaton"
                    (str (count grid) " arcane machines · Tick " (:tick st))
                    (str "Essence " (or (:essence st) 0)
                         (when forecast (str " · Forecast +" (or (:essence-gain forecast) 0)))))]))

(def ^:private spirit-colors
  {0 [0.34 0.94 0.84 1.0]
   1 [0.42 0.68 0.98 1.0]
   2 [0.98 0.54 0.36 1.0]
   3 [0.98 0.86 0.34 1.0]
   4 [0.96 0.96 1.00 1.0]})

(defn noctiluca-gpu-view
  "Compile a live `noctiluca/frame` tidal garden into Enchant's unified GPU Display List IR
   with bioluminescent lagoon refraction shader, axial hex meshes, and harmonic link arcs."
  [frame & [{:keys [beat]}]]
  (let [pts (:points frame)
        board (:board frame)
        lit-set (set (:lit frame))
        lagoon (lagoon-biolum-shader)
        hex-ops (vec (for [i (range (count pts))]
                       (let [[gx gy] (nth pts i)
                             px (+ 320.0 (* gx 52.0))
                             py (+ 205.0 (* gy 52.0))
                             v (nth board i)
                             col (if (contains? lit-set i)
                                   (get spirit-colors v [0.4 0.8 0.9 1.0])
                                   [0.14 0.24 0.32 0.68])]
                         (hex-cell-mesh px py 22.0 col))))
        link-ops (vec (for [[a b] (:links frame)]
                        (let [[ax ay] (nth pts a)
                              [bx by] (nth pts b)
                              x0 (+ 320.0 (* ax 52.0)) y0 (+ 205.0 (* ay 52.0))
                              x1 (+ 320.0 (* bx 52.0)) y1 (+ 205.0 (* by 52.0))]
                          (energy-arc-mesh x0 y0 x1 y1 (- (* 0.5 (+ y0 y1)) 14.0) 2.4 [0.32 0.96 0.98 0.85]))))
        wave-ops [{:op :push-layer :opacity 0.50 :render-target :tidal-spectrum}
                  (energy-arc-mesh 220.0 215.0 420.0 215.0 175.0 2.5 [0.34 0.94 0.84 0.78])
                  {:op :pop-layer}]]
    [:box {:key :noctiluca-gpu-root :position :relative :w 640 :h 400}
     [:canvas {:key :noctiluca-canvas :w 640 :h 400 :z 0
               :shader (:glsl lagoon)
               :uniforms [(double (or beat 0.25)) (double (or beat 0.25)) 1.6 0.5 0.5 0.2 0.9]
               :camera {:x 320.0 :y 200.0 :zoom 1.0}
               :ops (vec (concat hex-ops link-ops wave-ops))}]
     (fbo-preview-card :noctiluca-spectrum "Tidal Wave Spectrum" :tidal-spectrum "Noctiluca spectrum")
     (loom-hud-card :noctiluca-hud
                    (str "Noctiluca · " (or (:title frame) "Afterglow"))
                    (str "Tide " (inc (or (:stage frame) 0)) " · " (:moves frame) " plantings left")
                    (str "Harmony " (:power frame) " / " (:target frame) " · " (count (:notes frame)) " notes"))]))

(defn vesper-gpu-view
  "Compile a *Vesper* playable pastoral score view into Enchant's unified GPU Display List IR."
  [{:keys [scene-name verse tempo]}]
  (let [sky (diorama-sky-shader)
        water (cshader/water-refraction-shader)
        hill-ops [(iso-tile-mesh 240.0 260.0 130.0 42.0 [0.22 0.42 0.34 0.96])
                  (iso-tile-mesh 400.0 250.0 140.0 46.0 [0.18 0.34 0.38 0.96])
                  (energy-arc-mesh 180.0 220.0 460.0 220.0 160.0 2.2 [0.94 0.84 0.60 0.72])]
        echo-ops [{:op :push-layer :opacity 0.52 :render-target :vesper-score}
                  (energy-arc-mesh 200.0 200.0 440.0 200.0 170.0 2.0 [0.92 0.78 0.50 0.72])
                  {:op :pop-layer}]]
    [:box {:key :vesper-gpu-root :position :relative :w 640 :h 400}
     [:canvas {:key :vesper-canvas :w 640 :h 400 :z 0
               :shader (:glsl water)
               :uniforms [0.35 1.6 0.5 0.6 0.25 0.7]
               :camera {:x 320.0 :y 200.0 :zoom 1.0}
               :ops (vec (concat [{:op :shader :glsl (:glsl sky) :uniforms [0.16 0.22 0.34 0.84 0.62 0.44 0.62 0.28 1.0 0.88 0.64]}]
                                 hill-ops
                                 echo-ops))}]
     (fbo-preview-card :vesper-score-card "Pastoral Score" :vesper-score "Vesper score")
     (loom-hud-card :vesper-hud
                    (str "Vesper · " (or scene-name "The Glen"))
                    (or verse "Evening mist over the quiet water")
                    (str "Tempo " (or tempo 76) " BPM"))]))

;; ── Multi-Surface GPU + Web + TUI + Headless Framebuffer Verification ───────

(defn hud-contrast-audit
  "Verify Loom HUD text against theme surface passes WCAG contrast."
  [theme-id mode]
  (let [th (theme/get-theme theme-id mode)
        fg (get-in th [:inks :text])
        bg (get-in th [:surfaces :surface])]
    (paint/audit-color-pair fg bg)))

(defn compile-and-verify-gpu-frame!
  "Compile any game Hiccup view across ALL 4 surfaces (Native GL Display List,
   Web projection, TUI projection, and zero-browser Headless GPU framebuffer)."
  [tree & [{:keys [width height theme-id] :or {width 640 height 400 theme-id :loom}}]]
  (let [frame     (ui-scene/gl-frame tree width height theme-id {:inspect? true})
        ops       (:ops frame)
        submitted (ec.gl/submit! ops)
        web-out   (str (ui-web/compile-tree tree theme-id))
        sess      (live/create-session {:id :gaming-gpu-verify :view (fn [_] tree) :private-view true})
        tui-out   (:text (tui/render-headless sess 90 28))
        headless  (gpu-gui/render-headless sess {:width 320 :height 200 :scale 1.0})
        dark-ok   (:ok (hud-contrast-audit theme-id :dark))
        light-ok  (:ok (hud-contrast-audit theme-id :light))]
    {:ok? (and (pos? submitted)
               (boolean (some #(= :mesh (:op %)) ops))
               (boolean (some #(= :shader (:op %)) ops))
               (= 320 (:w headless))
               dark-ok
               light-ok)
     :op-count (count ops)
     :submitted submitted
     :has-shader? (boolean (some #(= :shader (:op %)) ops))
     :has-mesh? (boolean (some #(= :mesh (:op %)) ops))
     :has-render-target? (boolean (some #(and (= :push-layer (:op %)) (:render-target %)) ops))
     :web-bytes (count web-out)
     :tui-lines (count (clojure.string/split-lines (or tui-out "")))
     :headless-dims [(:w headless) (:h headless)]
     :wcag {:dark dark-ok :light light-ok}}))
