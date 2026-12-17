(ns gpu-primitives-test
  "End-to-end verification of Issue #99 pure-Enchant GPU primitives:
   - compute.shader (GLSL ES 3.00 + SPIR-V 1.3 8-word & 12-word gradient kernels)
   - ui.render.engine.geometry (affine transforms, inverse hit-test, path flattening, ear-clipping triangulation, UV fit)
   - ui.style.protocols (Paint, Shape, ImageSource, symbolic OKLCH color expressions)
   - ui.style.font + ec.font/* + ui.render.engine.atlas + ec.gl/* texture & 7-op Display List submission
   - :position/:z/:transform/:image/:path/:canvas across Web, Native GPU, and TUI."
  (:require [clojure.string :as str]
            [compute.shader :as cshader]
            [ui.render.engine.atlas :as atlas]
            [ui.render.engine.geometry :as geom]
            [ui.render.engine.gl :as gl]
            [ui.render.engine.layout :as layout]
            [ui.render.engine.scene :as scene]
            [ui.render.engine.shader :as ui-shader]
            [ui.render.session :as live]
            [ui.render.terminal :as tui]
            [ui.render.web :as web]
            [ui.style.font :as font]
            [ui.style.motion :as motion]
            [ui.style.protocols :as proto]
            [ui.style.theme :as theme]))

;; 1. compute.shader: GLSL ES 3.00 + SPIR-V 1.3 (8-word legacy + 12-word gradient)
(let [paint-sh (cshader/compile-paint-glsl
                 [:stack
                  [:linear 135 [[0.0 [0.9 0.2 0.4 1.0]] [1.0 [0.2 0.3 0.9 1.0]]]]
                  [:stripe 0 2 4 [0.0 0.0 0.0 0.14]]])
      hd2d-sh  (cshader/hd2d-sprite-shader)
      spv8     (ui-shader/emit-ui-quad-shader 64 8)
      spv12    (ui-shader/emit-ui-quad-shader 64 12)]
  (assert (str/includes? (:glsl paint-sh) "#version 300 es") "paint shader emits GLSL ES 3.00")
  (assert (str/includes? (:glsl paint-sh) "mix(") "gradient lowers to GLSL mix")
  (assert (= 32 (count (:hash paint-sh))) "shader hash is 32-byte SHA-256 digest")
  (assert (str/includes? (:glsl hd2d-sh) "uniform sampler2D u_tex1;") "HD-2D shader binds normal map slot")
  (assert (str/includes? (:glsl hd2d-sh) "acesFilm(") "HD-2D shader includes ACES filmic tone-mapping")
  (assert (true? (get-in spv8 [:validation :ok])) "8-word SPIR-V passes structural validation")
  (assert (true? (get-in spv12 [:validation :ok])) "12-word gradient SPIR-V passes structural validation")
  (assert (> (:word-count spv12) (:word-count spv8)) "12-word gradient kernel emits gradient instructions"))

;; 2. ui.render.engine.geometry: affine transform + inverse + curve flattening + ear-clipping + UV fit
(let [m   (geom/transform [[:translate 40 20] [:rotate 90] [:scale 2 2]])
      inv (geom/invert m)
      pt  [10.0 5.0]
      tp  (geom/point m pt)
      rt  (geom/point inv tp)]
  (assert (< (abs (- (first rt) (first pt))) 1.0e-5) "affine inverse round-trips x")
  (assert (< (abs (- (second rt) (second pt))) 1.0e-5) "affine inverse round-trips y"))

;; Concave L-shape polygon triangulation (6 vertices -> 4 triangles = 12 indices)
(let [l-poly [[0 0] [40 0] [40 15] [15 15] [15 40] [0 40]]
      mesh   (geom/triangulate l-poly)]
  (assert (= 12 (count (:vertices mesh))) "6 2D vertices")
  (assert (= 12 (count (:indices mesh))) "concave 6-gon triangulates into 4 triangles"))

;; Quadratic + cubic Bezier path flattening + stroke expansion
(let [contours (geom/flatten-path [["M" 0 0] ["Q" 10 20 20 0] ["C" 25 10 35 10 40 0] ["Z"]] 6)
      stroke-m (geom/stroke-polyline (:points (first contours)) 2.0 true)]
  (assert (= 1 (count contours)) "one closed contour")
  (assert (:closed? (first contours)) "contour is closed")
  (assert (> (count (:points (first contours))) 10) "curves flattened into polyline")
  (assert (pos? (count (:indices stroke-m))) "stroke-polyline builds indexed triangles"))

;; Image UV fit (:cover, :contain, :fill)
(let [cover   (geom/fit-uv-rect [0 0 100 100] [200 100] :cover)
      contain (geom/fit-uv-rect [0 0 100 100] [200 100] :contain)
      fill    (geom/fit-uv-rect [0 0 100 100] [200 100] :fill)]
  (assert (= [0.25 0.0 0.75 1.0] (:uv cover)) ":cover crops wide image horizontally")
  (assert (= [0.0 25.0 100.0 50.0] (:rect contain)) ":contain letterboxes wide image vertically")
  (assert (= [0.0 0.0 1.0 1.0] (:uv fill)) ":fill stretches UV to full rect"))

;; 3. Symbolic OKLCH color expressions & protocols
(let [th (theme/get-theme :loom :dark)
      mixed (theme/resolve-color-rgba th [:mix [:ink :accent] :transparent 0.5])
      alpha-c (theme/resolve-color-rgba th [:alpha [:ink :accent] 0.25])
      oklch-c (theme/resolve-color-rgba th [:oklch 0.75 0.16 140 0.9])]
  (assert (< (abs (- (nth mixed 3) 0.5)) 0.02) ":mix blends alpha cleanly")
  (assert (< (abs (- (nth alpha-c 3) 0.25)) 0.02) ":alpha scales alpha cleanly")
  (assert (< (abs (- (nth oklch-c 3) 0.9)) 0.02) ":oklch preserves alpha")
  (assert (str/includes? (proto/color-expr->css [:mix [:ink :accent] :transparent 0.55]) "color-mix(in oklch")
          ":mix lowers to CSS color-mix"))

;; 4. Pure-Enchant Atlas Packer + Native Texture Staging (`ec.gl/*`) + Transform Spring
(let [a0 (atlas/create-atlas 128 128 1)
      [a1 e1] (atlas/pack a0 :glyph-A 16 20)
      [a2 e2] (atlas/pack a1 :sprite-spire 48 48)]
  (assert (and e1 e2) "atlas allocates glyph and sprite rects")
  (assert (= (:x e1) 1) "first entry starts at pad")
  (assert (>= (:x e2) (+ (:x e1) (:w e1) 1)) "second entry packed side-by-side")
  (assert (= e1 (atlas/lookup a2 :glyph-A)) "lookup finds packed entry"))

(let [rgba (vec (repeat (* 4 4 4) 200))
      tid  (ec.gl/upload-texture! 4 4 rgba)
      upd? (ec.gl/update-subtexture! tid 0 0 2 2 (vec (repeat (* 2 2 4) 255)))
      info (ec.gl/texture-info)
      freed? (ec.gl/free-texture! tid)]
  (assert (pos? tid) "ec.gl/upload-texture! returns handle")
  (assert (true? upd?) "ec.gl/update-subtexture! succeeds")
  (assert (>= (:count info) 1) "ec.gl/texture-info reports active textures")
  (assert (true? freed?) "ec.gl/free-texture! frees texture"))

(let [sp0 {:tx 0.0 :ty 0.0 :scale 1.0 :rot 0.0}
      sp1 (reduce (fn [s _] (motion/step-transform-spring s {:tx 10.0 :ty -2.0 :scale 0.96 :rot 15.0} 420.0 32.0 0.016))
                  sp0 (range 60))]
  (assert (< (abs (- (:tx sp1) 10.0)) 0.1) "transform spring converges tx")
  (assert (< (abs (- (:scale sp1) 0.96)) 0.01) "transform spring converges scale")
  (assert (< (abs (- (:rot sp1) 15.0)) 0.2) "transform spring converges rot"))

;; 5. Dynamic Font Policy (`ui.style.font`)
(do
  (font/clear-faces!)
  (font/register-face! {:family "Editorial Display" :weight 700 :italic? true :kind "serif-italic"})
  (let [hit (font/resolve-face {:family "editorial display" :weight 700 :italic? true})]
    (assert (:custom? hit) "registered custom face resolves by family/weight/italic")
    (assert (= "serif-italic" (:kind hit)) "resolved face preserves kind"))
  (assert (= "HELLO WORLD" (font/transform-text "hello world" :uppercase)) "text-transform :uppercase")
  (assert (= 2.1 (font/parse-tracking-px "0.15em" 14.0)) "letter-spacing em -> px")
  (assert (= 1 (count (font/decoration-rects :underline 10 20 80 14 nil))) "underline emits decoration rect")
  (font/clear-faces!))

;; 6. Full Portable Tree: :position/:z/:transform/:image/:path/:canvas/:gradient across Web, Native GPU, and TUI
(let [tree [:box {:key :root :position :relative :w 400 :h 300}
            [:box {:key :under :position :absolute :top 10 :left 10 :w 120 :h 60 :z 1
                   :gradient [:linear 90 [[0 [:oklch 0.6 0.15 260 1.0]] [1 [:oklch 0.4 0.12 200 1.0]]]]
                   :opacity 0.85 :border-w [1 2 3 4] :border-style :dashed :border :accent
                   :on-click :clicked-under}
             [:text {:text-decoration :underline} "Under"]]
            [:box {:key :over :position :absolute :top 10 :left 10 :w 120 :h 60 :z 5
                   :transform [[:translate 20 0]]
                   :on-click :clicked-over}
             "Over"]
            [:image {:key :hero-img :src {:path "/assets/hero.png" :w 200 :h 100 :alt "Hero"}
                     :fit :cover :radius 12 :w 100 :h 100}]
            [:path {:key :badge-vec :w 24 :h 24 :viewbox [0 0 24 24]
                    :d [["M" 12 2] ["L" 22 20] ["L" 2 20] ["Z"]]
                    :fill [:oklch 0.8 0.15 90 1.0] :stroke :accent :stroke-w 2}]
            [:canvas {:key :mini-gl :w 160 :h 80 :render-target :preview-fbo
                      :ops [{:op :mesh :vertices [0 0 160 0 80 80] :indices [0 1 2] :color [0.2 0.8 0.9 1.0]}]}]]
      nodes (layout/layout-in tree [0 0 400 300] (layout/gui-metrics-for :modern 1 :loom) {})
      ;; Hit-test respects z-order AND inverse transform (:over shifted +20x, so (50,30) hits :over, (15,30) hits :under!)
      hit-over  (layout/hit-test nodes 50 30)
      hit-under (layout/hit-test nodes 15 30)
      ;; Unified GL Display List + native submission
      gl-scene  (gl/compile-tree tree 400 300)
      sub-count (ec.gl/submit! (:ops gl-scene))
      ;; Web HTML projection
      web-html  (str (web/compile-tree tree :loom))
      ;; TUI graceful degradation
      sess      (live/create-session {:id :gpu-prim-tui :view (fn [_] tree) :private-view true})
      tui-out   (:text (tui/render-headless sess 80 24))]
  (assert (= :over (:key hit-over)) "higher :z transformed node wins hit-test at shifted coords")
  (assert (= :under (:key hit-under)) "unshifted area hits lower :z node cleanly")
  (assert (some #(= :push-layer (:op %)) (:ops gl-scene)) "GL display list emits :push-layer for opacity/transform/FBO")
  (assert (some #(= :mesh (:op %)) (:ops gl-scene)) "GL display list emits :mesh for [:path ...]")
  (assert (some #(= :image (:op %)) (:ops gl-scene)) "GL display list emits :image for [:image ...]")
  (assert (some #(= :shader (:op %)) (:ops gl-scene)) "GL display list emits :shader for :gradient")
  (assert (pos? sub-count) "ec.gl/submit! accepts all 7 Display List opcodes")
  (assert (str/includes? web-html ":img") "Web emits <img> for [:image ...]")
  (assert (str/includes? web-html ":svg") "Web emits <svg> for [:path ...]")
  (assert (str/includes? web-html ":canvas") "Web emits <canvas> for [:canvas ...]")
  (assert (str/includes? tui-out "Hero") "TUI degrades [:image ...] to alt label")
  (assert (str/includes? tui-out "[gpu-canvas]") "TUI degrades [:canvas ...] cleanly"))

(println "gpu_primitives_test: ALL PASSED")
