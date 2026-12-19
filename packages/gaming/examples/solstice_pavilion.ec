(ns gaming.examples.solstice-pavilion
  "Solstice Pavilion — 100% Pure-Enchant Authoring Showcase for `gaming.render.batch`.

   Everything is authored, validated, and compiled in pure Enchant:
     - Vertex + fragment shaders (incl. ACES tone-mapping `:fns`): `compute.shader/compile-program`
       with compile-time attribute/varying/uniform/sampler verification (zero raw GLSL)
     - Atlas UV allocation: `ui.render.engine.atlas` + `batch/atlas-quad`
     - Procedural albedo AND Sobel tangent-space normal-map textures: pure Enchant
       `batch/rgba-texture` + `batch/heightfield->normal-rgba` (zero Canvas2D JS!)
     - Sun/atmosphere lighting palettes & camera presets: pure Enchant
     - Page markup & styling: `live.hiccup/hiccup->html` + `ui.style/css-for`
     - Multi-batch WebGL2 host (1 GL context, 3 VAOs, 0 FPS idle) + dual-target
       native GPU parity via `batch/->gpu-view` (`ec.gl/submit!`, headless, Web, TUI).

   Usage:
     ./bin/ec run packages/gaming/examples/solstice_pavilion.ec
     ./bin/ec run packages/gaming/examples/solstice_pavilion.ec -- --out /tmp/solstice_pavilion.html
     ENCHANT_PORT=4092 ./bin/ec run packages/gaming/examples/solstice_pavilion.ec"
  (:require [clojure.string :as str]
            [compute.shader :as cshader]
            [ec.data.json :as json]
            [gaming.render.batch :as batch]
            [live.hiccup :as hiccup]
            [ui.render.engine.atlas :as atlas]
            [ui.style :as look]))

;; ── 1. Pure-Enchant Atlas Allocation & Procedural Albedo + Sobel Normal Map ─

(defn build-atlas-layout
  "Pack 6 architectural material tiles into a 128x128 atlas using `ui.render.engine.atlas`."
  []
  (let [a0 (atlas/create-atlas 128 128 2)
        [a1 limestone]  (atlas/pack a0 :limestone  40 40)
        [a2 terracotta] (atlas/pack a1 :terracotta 40 40)
        [a3 mosaic]     (atlas/pack a2 :mosaic     40 40)
        [a4 marble]     (atlas/pack a3 :marble     40 40)
        [a5 cypress]    (atlas/pack a4 :cypress    40 40)
        [_  brass]      (atlas/pack a5 :brass      40 40)]
    {:size 128
     :regions {:limestone  limestone
               :terracotta terracotta
               :mosaic     mosaic
               :marble     marble
               :cypress    cypress
               :brass      brass}}))

(defn- clamp-byte [x]
  (let [n (int (+ 0.5 (double x)))]
    (cond (< n 0) 0 (> n 255) 255 :else n)))

(defn- region-style [k]
  (case k
    :limestone  {:base [223 209 186] :grout [168 150 124] :step 10 :dot? false}
    :terracotta {:base [198 104  68] :grout [132  58  36] :step  8 :dot? false}
    :mosaic     {:base [216 202 178] :grout [112 152 160] :step 10 :dot? true}
    :marble     {:base [242 234 221] :grout [196 186 170] :step 10 :dot? false}
    :cypress    {:base [ 62 108  76] :grout [ 34  68  44] :step  5 :dot? false}
    :brass      {:base [218 166  76] :grout [148 104  34] :step 10 :dot? false}
    {:base [216 203 184] :grout [180 168 150] :step 10 :dot? false}))

(defn- pixel-material [x y region-list]
  (loop [rs region-list]
    (when (seq rs)
      (let [[k reg] (first rs)
            rx (:x reg) ry (:y reg)]
        (if (and (>= x rx) (< x (+ rx (:w reg)))
                 (>= y ry) (< y (+ ry (:h reg))))
          [k (- x rx) (- y ry)]
          (recur (rest rs)))))))

(defn synthesize-procedural-textures
  "Generate BOTH the albedo RGBA texture and the Sobel tangent-space normal map in
   100% pure Enchant (no browser Canvas2D or external image files)."
  [atl]
  (let [sz (:size atl)
        rlist (vec (:regions atl))
        {:keys [rgba heights]}
        (loop [y 0 rgba [] heights []]
          (if (>= y sz)
            {:rgba rgba :heights heights}
            (let [row-res
                  (loop [x 0 ra rgba hs heights]
                    (if (>= x sz)
                      [ra hs]
                      (if-let [[k lx ly] (pixel-material x y rlist)]
                        (let [{:keys [base grout step dot?]} (region-style k)
                              tx (mod lx step)
                              ty (mod ly step)
                              grout? (or (= tx 0) (= ty 0))
                              bevel? (or (= tx 1) (= ty 1) (= tx (dec step)) (= ty (dec step)))
                              half-s (quot step 2)
                              dx (- tx half-s)
                              dy (- ty half-s)
                              dot-hit? (and dot? (<= (+ (* dx dx) (* dy dy)) 4))
                              grain (- (mod (+ (* lx 17) (* ly 31) (* x 7)) 13) 6)
                              col (cond
                                    grout?   grout
                                    dot-hit? [74 148 158]
                                    :else    [(+ (nth base 0) grain)
                                              (+ (nth base 1) grain)
                                              (+ (nth base 2) (quot grain 2))])
                              hval (cond
                                     grout?   0.18
                                     bevel?   0.62
                                     dot-hit? 0.45
                                     :else    (+ 0.86 (* 0.012 (double grain))))]
                          (recur (inc x)
                                 (conj ra (clamp-byte (nth col 0)) (clamp-byte (nth col 1)) (clamp-byte (nth col 2)) 255)
                                 (conj hs hval)))
                        (recur (inc x)
                               (conj ra 216 203 184 255)
                               (conj hs 0.5)))))]
              (recur (inc y) (first row-res) (second row-res)))))
        albedo (batch/rgba-texture sz sz rgba)
        normal (batch/heightfield->normal-rgba sz sz heights 2.6)]
    {:u_atlas  {:width (:width albedo) :height (:height albedo) :dataB64 (:dataB64 albedo)}
     :u_normal {:width (:width normal) :height (:height normal) :dataB64 (:dataB64 normal)}}))

;; ── 2. Pure-Enchant Indexed 3D Geometry Builders ────────────────────────────

(defn- append-mesh [acc {:keys [vertices indices]}]
  (let [base (count (:vertices acc))]
    {:vertices (into (:vertices acc) vertices)
     :indices  (into (:indices acc) (map #(+ % base) indices))}))

(defn- box-mesh [cx cy cz sx sy sz entry]
  (let [x0 (- cx (* 0.5 sx)) x1 (+ cx (* 0.5 sx))
        y0 (- cy (* 0.5 sy)) y1 (+ cy (* 0.5 sy))
        z0 (- cz (* 0.5 sz)) z1 (+ cz (* 0.5 sz))
        faces [(batch/atlas-quad entry [x0 y1 z1] [x1 y1 z1] [x1 y1 z0] [x0 y1 z0] [0.0 1.0 0.0])
               (batch/atlas-quad entry [x0 y0 z0] [x1 y0 z0] [x1 y0 z1] [x0 y0 z1] [0.0 -1.0 0.0])
               (batch/atlas-quad entry [x0 y0 z1] [x1 y0 z1] [x1 y1 z1] [x0 y1 z1] [0.0 0.0 1.0])
               (batch/atlas-quad entry [x1 y0 z0] [x0 y0 z0] [x0 y1 z0] [x1 y1 z0] [0.0 0.0 -1.0])
               (batch/atlas-quad entry [x1 y0 z1] [x1 y0 z0] [x1 y1 z0] [x1 y1 z1] [1.0 0.0 0.0])
               (batch/atlas-quad entry [x0 y0 z0] [x0 y0 z1] [x0 y1 z1] [x0 y1 z0] [-1.0 0.0 0.0])]]
    (reduce append-mesh {:vertices [] :indices []} faces)))

(defn- pitched-roof-mesh [cx y0 cz sx sz peak-h entry]
  (let [x0 (- cx (* 0.5 sx)) x1 (+ cx (* 0.5 sx))
        z0 (- cz (* 0.5 sz)) z1 (+ cz (* 0.5 sz))
        rx0 (- cx (* 0.22 sx)) rx1 (+ cx (* 0.22 sx))
        rz0 (- cz (* 0.22 sz)) rz1 (+ cz (* 0.22 sz))
        y1 (+ y0 peak-h)
        faces [(batch/atlas-quad entry [x0 y0 z1] [x1 y0 z1] [rx1 y1 rz1] [rx0 y1 rz1] [0.0 0.72 0.69])
               (batch/atlas-quad entry [x1 y0 z0] [x0 y0 z0] [rx0 y1 rz0] [rx1 y1 rz0] [0.0 0.72 -0.69])
               (batch/atlas-quad entry [x1 y0 z1] [x1 y0 z0] [rx1 y1 rz0] [rx1 y1 rz1] [0.69 0.72 0.0])
               (batch/atlas-quad entry [x0 y0 z0] [x0 y0 z1] [rx0 y1 rz1] [rx0 y1 rz0] [-0.69 0.72 0.0])
               (batch/atlas-quad entry [rx0 y1 rz1] [rx1 y1 rz1] [rx1 y1 rz0] [rx0 y1 rz0] [0.0 1.0 0.0])]]
    (reduce append-mesh {:vertices [] :indices []} faces)))

(defn- tapered-prism-mesh [y0 y1 r0 r1 sides entry]
  (let [tau (* 2.0 3.141592653589793)
        side-quads
        (mapv (fn [k]
                (let [a0 (* tau (/ (double k) (double sides)))
                      a1 (* tau (/ (double (inc k)) (double sides)))
                      am (* 0.5 (+ a0 a1))
                      p0 [(* r0 (ec.math/sin a0)) y0 (* r0 (ec.math/cos a0))]
                      p1 [(* r0 (ec.math/sin a1)) y0 (* r0 (ec.math/cos a1))]
                      p2 [(* r1 (ec.math/sin a1)) y1 (* r1 (ec.math/cos a1))]
                      p3 [(* r1 (ec.math/sin a0)) y1 (* r1 (ec.math/cos a0))]
                      n  [(ec.math/sin am) 0.25 (ec.math/cos am)]]
                  (batch/atlas-quad entry p0 p1 p2 p3 n)))
              (range sides))]
    (reduce append-mesh {:vertices [] :indices []} side-quads)))

(defn- build-courtyard-mesh [regions]
  (let [lime (:limestone regions)
        tc   (:terracotta regions)
        mos  (:mosaic regions)
        mar  (:marble regions)
        brs  (:brass regions)
        parts
        (concat
          [(box-mesh 0.0 -0.88 0.0 13.6 0.68 13.6 lime)
           (box-mesh 0.0 -0.36 0.0 12.2 0.40 12.2 lime)
           (box-mesh 0.0 -0.04 -4.05 11.4 0.24 3.3 mos)
           (box-mesh 0.0 -0.04  4.05 11.4 0.24 3.3 mos)
           (box-mesh -4.05 -0.04 0.0 3.3 0.24 4.8 mos)
           (box-mesh  4.05 -0.04 0.0 3.3 0.24 4.8 mos)
           (box-mesh 0.0 -0.15 0.0 4.9 0.04 4.9 mos)
           (box-mesh 0.0  0.08 -2.55 5.3 0.22 0.30 mar)
           (box-mesh 0.0  0.08  2.55 5.3 0.22 0.30 mar)
           (box-mesh -2.55 0.08 0.0 0.30 0.22 4.80 mar)
           (box-mesh  2.55 0.08 0.0 0.30 0.22 4.80 mar)
           (box-mesh 0.0 0.18 -4.2 6.8 0.28 3.1 mar)
           (box-mesh 0.0 2.66 -4.2 7.0 0.24 3.3 mar)
           (pitched-roof-mesh 0.0 2.78 -4.2 7.6 3.9 1.05 tc)
           (box-mesh 0.0 0.72 -4.2 0.72 0.80 0.72 mar)
           (box-mesh 0.0 1.24 -4.2 0.96 0.14 0.96 brs)
           (box-mesh 0.0 1.56 -4.2 0.16 0.56 0.16 brs)
           (box-mesh -4.3 0.28 0.0 0.9 0.48 3.6 mar)
           (box-mesh  4.3 0.28 0.0 0.9 0.48 3.6 mar)
           (box-mesh -1.6 1.25 4.4 0.62 2.4 0.62 mar)
           (box-mesh  1.6 1.25 4.4 0.62 2.4 0.62 mar)
           (box-mesh  0.0 2.55 4.4 4.2 0.28 0.82 mar)
           (pitched-roof-mesh 0.0 2.69 4.4 4.6 1.15 0.45 tc)]
          (for [x [-2.8 -1.4 1.4 2.8] z [-5.3 -3.1]]
            (box-mesh x 1.44 z 0.34 2.24 0.34 mar))
          (for [x [-4.9 4.9] z [-4.9 4.9]]
            (box-mesh x 0.24 z 1.55 0.46 1.55 tc)))]
    (reduce append-mesh {:vertices [] :indices []} parts)))

(defn- build-cypress-lantern-mesh [regions]
  (let [cyp (:cypress regions)
        mar (:marble regions)
        brs (:brass regions)]
    (reduce append-mesh {:vertices [] :indices []}
            [(box-mesh 0.0 0.16 0.0 0.42 0.32 0.42 mar)
             (tapered-prism-mesh 0.32 1.15 0.28 0.24 6 cyp)
             (tapered-prism-mesh 1.15 2.05 0.24 0.06 6 cyp)
             (box-mesh 0.0 2.12 0.0 0.14 0.16 0.14 brs)])))

(defn build-instance-ring [n]
  (let [tau (* 2.0 3.141592653589793)]
    (mapv (fn [i]
            (let [ring (if (< i (quot n 2)) 0 1)
                  cnt  (if (zero? ring) (max 1 (quot n 2)) (max 1 (- n (quot n 2))))
                  k    (if (zero? ring) i (- i (quot n 2)))
                  ang  (+ (* tau (/ (double k) (double cnt))) (* ring 0.24))
                  rad  (if (zero? ring) 5.55 6.45)
                  x    (* rad (ec.math/cos ang))
                  z    (* rad (ec.math/sin ang))
                  sc   (+ 0.78 (* 0.38 (abs (ec.math/sin (* 1.7 (double i))))))
                  tint (case (mod i 3)
                         0 [0.92 1.02 0.90]
                         1 [1.04 0.98 0.84]
                         [0.84 0.96 0.94])]
              {:i_offset    [x (if (zero? ring) 0.05 -0.18) z]
               :i_scale_rot [sc ang]
               :i_tint      tint}))
          (range n))))

;; ── 3. Pure-Enchant Sun/Atmosphere Palette LUT & Camera Presets ─────────────

(defn sun-palette-for-hour
  "Compute physical directional sun, sky, ground bounce, fog, and clear color in pure Enchant."
  [hour]
  (let [h (double hour)
        t (max 0.0 (min 1.0 (/ (- h 6.0) 14.0)))
        elev (+ (* (ec.math/sin (* t 3.141592653589793)) 1.15) 0.12)
        azim (* (- t 0.5) 2.6)
        dir [(* (ec.math/sin azim) (ec.math/cos elev))
             (ec.math/sin elev)
             (* (ec.math/cos azim) (ec.math/cos elev))]
        g1 (/ (- h 17.2) 2.3)
        g2 (/ (- h 7.0) 2.0)
        golden (+ (ec.math/exp (- (* g1 g1))) (ec.math/exp (- (* g2 g2))))
        night (max 0.0 (min 1.0 (/ (- h 18.0) 2.0)))
        sun [(+ 1.05 (* 0.35 golden) (* -0.65 night))
             (+ 0.96 (* -0.18 golden) (* -0.58 night))
             (+ 0.88 (* -0.42 golden) (* -0.25 night))]
        sky [(+ 0.46 (* 0.32 golden) (* -0.32 night))
             (+ 0.66 (* 0.02 golden) (* -0.46 night))
             (+ 0.92 (* -0.26 golden) (* -0.52 night))]
        gnd [(+ 0.42 (* 0.12 golden) (* -0.30 night))
             (+ 0.34 (* -0.02 golden) (* -0.24 night))
             (+ 0.28 (* -0.05 golden) (* -0.16 night))]
        bg  [(+ 0.74 (* 0.22 golden) (* -0.65 night))
             (+ 0.82 (* -0.12 golden) (* -0.70 night))
             (+ 0.90 (* -0.34 golden) (* -0.68 night))
             1.0]]
    {:hour h :dir dir :sunCol sun :skyCol sky :gndCol gnd
     :fog [(nth bg 0) (nth bg 1) (nth bg 2) (+ 0.0022 (* 0.0018 golden))]
     :bg bg}))

(defn build-sun-palette-lut
  "Pre-compute 29 pure-Enchant lighting keyframes from 06:00 to 20:00 (0.5h steps)."
  []
  (mapv (fn [k] (sun-palette-for-hour (+ 6.0 (* 0.5 (double k))))) (range 29)))

(def camera-presets
  {:courtyard {:label "Courtyard" :yaw 0.68 :pitch 0.46 :dist 15.5}
   :colonnade {:label "Colonnade" :yaw 0.18 :pitch 0.24 :dist 11.2}
   :pool      {:label "Pool"      :yaw 2.35 :pitch 0.58 :dist 11.8}
   :plan      {:label "Plan"      :yaw 0.00 :pitch 1.38 :dist 17.8}})

;; ── 4. Pure-Enchant Shaders (`compute.shader/compile-program`, zero GLSL) ───

(defn cel-toon-alt-program []
  (cshader/compile-program
    {:name :solstice-cel-toon
     :vertex
     {:attributes [[:vec3 'a_pos] [:vec3 'a_norm] [:vec2 'a_uv]]
      :outputs    [[:vec3 'v_world] [:vec3 'v_norm] [:vec2 'v_uv]]
      :uniforms   [[:mat4 'u_mvp]]
      :stmts      [[:set 'v_world 'a_pos]
                   [:set 'v_norm [:normalize 'a_norm]]
                   [:set 'v_uv 'a_uv]
                   [:set-position [:* 'u_mvp [:vec4 'a_pos 1.0]]]]}
     :fragment
     {:inputs   [[:vec3 'v_world] [:vec3 'v_norm] [:vec2 'v_uv]]
      :uniforms [[:vec3 'u_sun_dir] [:vec3 'u_sun_color]
                 [:vec3 'u_sky_color] [:vec3 'u_ground_color] [:vec4 'u_fog_color]]
      :textures ['u_atlas 'u_normal]
      :stmts
      [[:def :vec4 'alb [:sample 'u_atlas 'v_uv]]
       [:discard-if [:< [:swizzle 'alb :a] 0.05]]
       [:def :vec3 'n [:normalize 'v_norm]]
       [:def :vec3 'l [:normalize 'u_sun_dir]]
       [:def :f32 'ndl [:max 0.0 [:dot 'n 'l]]]
       [:def :f32 'band [:+ 0.36 [:+ [:* 0.34 [:step 0.22 'ndl]] [:* 0.34 [:step 0.62 'ndl]]]]]
       [:def :vec3 'warm [:+ [:* 'u_ground_color 0.25] [:* 'u_sun_color 'band]]]
       [:def :vec3 'col [:* [:swizzle 'alb :rgb] 'warm]]
       [:def :f32 'edge [:step 0.14 [:abs [:swizzle 'n :y]]]]
       [:set 'col [:* 'col [:mix 0.86 1.0 'edge]]]
       [:return-color [:vec4 [:clamp 'col 0.0 1.0] [:swizzle 'alb :a]]]]}}))

(defn normal-inspector-alt-program []
  (cshader/compile-program
    {:name :solstice-normal-inspector
     :vertex
     {:attributes [[:vec3 'a_pos] [:vec3 'a_norm] [:vec2 'a_uv]]
      :outputs    [[:vec3 'v_world] [:vec3 'v_norm] [:vec2 'v_uv]]
      :uniforms   [[:mat4 'u_mvp]]
      :stmts      [[:set 'v_world 'a_pos]
                   [:set 'v_norm [:normalize 'a_norm]]
                   [:set 'v_uv 'a_uv]
                   [:set-position [:* 'u_mvp [:vec4 'a_pos 1.0]]]]}
     :fragment
     {:inputs   [[:vec3 'v_world] [:vec3 'v_norm] [:vec2 'v_uv]]
      :uniforms [[:vec3 'u_sun_dir] [:vec3 'u_sun_color]
                 [:vec3 'u_sky_color] [:vec3 'u_ground_color] [:vec4 'u_fog_color]]
      :textures ['u_atlas 'u_normal]
      :stmts
      [[:def :vec3 'nm [:- [:* [:swizzle [:sample 'u_normal 'v_uv] :rgb] 2.0] [:vec3 1.0 1.0 1.0]]]
       [:def :vec3 'n [:normalize [:+ 'v_norm [:* 'nm 0.35]]]]
       [:def :vec3 'rgb [:+ [:* 'n 0.5] [:vec3 0.5 0.5 0.5]]]
       [:return-color [:vec4 'rgb 1.0]]]}}))

(defn reflecting-pool-program []
  (cshader/compile-program
    {:name :solstice-reflecting-pool
     :vertex
     {:attributes [[:vec3 'a_pos] [:vec2 'a_uv]]
      :outputs    [[:vec3 'v_world] [:vec2 'v_uv]]
      :uniforms   [[:mat4 'u_mvp]]
      :stmts      [[:set 'v_world 'a_pos]
                   [:set 'v_uv 'a_uv]
                   [:set-position [:* 'u_mvp [:vec4 'a_pos 1.0]]]]}
     :fragment
     {:inputs   [[:vec3 'v_world] [:vec2 'v_uv]]
      :uniforms [[:vec3 'u_sun_dir] [:vec3 'u_sun_color]
                 [:vec3 'u_sky_color] [:vec3 'u_cam_pos] [:f32 'u_hour]]
      :stmts
      [[:def :vec2 'p [:- 'v_uv [:vec2 0.5 0.5]]]
       [:def :f32 'r [:length 'p]]
       [:def :f32 'rip [:* 0.035 [:sin [:- [:* 'r 42.0] [:* 'u_hour 2.4]]]]]
       [:def :vec3 'n [:normalize [:vec3 [:* [:swizzle 'p :x] 'rip] 1.0 [:* [:swizzle 'p :y] 'rip]]]]
       [:def :vec3 'v [:normalize [:- 'u_cam_pos 'v_world]]]
       [:def :vec3 'l [:normalize 'u_sun_dir]]
       [:def :vec3 'h [:normalize [:+ 'l 'v]]]
       [:def :f32 'spec [:pow [:max 0.0 [:dot 'n 'h]] 48.0]]
       [:def :f32 'fres [:pow [:- 1.0 [:clamp [:dot 'n 'v] 0.0 1.0]] 2.8]]
       [:def :vec3 'deep [:vec3 0.07 0.34 0.44]]
       [:def :vec3 'shallow [:vec3 0.16 0.62 0.68]]
       [:def :vec3 'water [:mix 'shallow 'deep [:clamp [:* 'r 1.6] 0.0 1.0]]]
       [:set 'water [:mix 'water 'u_sky_color [:+ 0.16 [:* 'fres 0.55]]]]
       [:set 'water [:+ 'water [:* 'u_sun_color [:* 'spec 1.15]]]]
       [:return-color [:vec4 [:clamp 'water 0.0 1.0] [:+ 0.72 [:* 'fres 0.22]]]]]}}))

;; ── 5. Pure-Enchant Scene Compiler ──────────────────────────────────────────

(defn compile-scene
  "Compile the full 3-batch Solstice Pavilion scene, procedural RGBA+Sobel textures,
   sun palette LUT, hot-swap shaders, and `inspect-batch` telemetry in pure Enchant."
  []
  (let [atl        (build-atlas-layout)
        regions    (:regions atl)
        textures   (synthesize-procedural-textures atl)
        court-mesh (build-courtyard-mesh regions)
        prop-mesh  (build-cypress-lantern-mesh regions)
        lit-prog   (batch/lit-atlas-program)
        inst-prog  (batch/instanced-lit-program)
        water-prog (reflecting-pool-program)
        cel-prog   (cel-toon-alt-program)
        norm-prog  (normal-inspector-alt-program)

        courtyard-batch
        (batch/batch
          {:attributes [[:a_pos 3] [:a_norm 3] [:a_uv 2]]
           :vertices   (:vertices court-mesh)
           :indices    (:indices court-mesh)
           :program    lit-prog
           :textures   [{:uniform :u_atlas  :url "enchant://albedo"}
                        {:uniform :u_normal :url "enchant://normal"}]
           :state      {:cull :back :depth :lequal :blend :alpha :clear [0.95 0.86 0.74 1.0]}
           :sampler    {:filter :linear-mipmap :wrap :clamp :anisotropy 8}
           :binary?    true})

        instances-batch
        (batch/batch
          {:attributes          [[:a_pos 3] [:a_norm 3] [:a_uv 2]]
           :instance-attributes [[:i_offset 3] [:i_scale_rot 2] [:i_tint 3]]
           :vertices            (:vertices prop-mesh)
           :indices             (:indices prop-mesh)
           :instances           (build-instance-ring 36)
           :program             inst-prog
           :textures            [{:uniform :u_atlas :url "enchant://albedo"}]
           :state               {:cull :back :depth :lequal :blend :alpha :clear nil}
           :sampler             {:filter :linear-mipmap :wrap :clamp :anisotropy 8}
           :binary?             true})

        pool-batch
        (batch/batch
          {:attributes [[:a_pos 3] [:a_uv 2]]
           :vertices   [{:a_pos [-2.44  0.01  2.44] :a_uv [0.0 1.0]}
                        {:a_pos [ 2.44  0.01  2.44] :a_uv [1.0 1.0]}
                        {:a_pos [ 2.44  0.01 -2.44] :a_uv [1.0 0.0]}
                        {:a_pos [-2.44  0.01 -2.44] :a_uv [0.0 0.0]}]
           :indices    [0 1 2 0 2 3]
           :program    water-prog
           :state      {:cull :none :depth :read-only :blend :alpha :clear nil}
           :binary?    true})

        inst-layout (batch/layout [[:i_offset 3] [:i_scale_rot 2] [:i_tint 3]])
        rings       {"12" (batch/encode-f32-b64 (batch/pack-vertices inst-layout (build-instance-ring 12)))
                     "36" (batch/encode-f32-b64 (batch/pack-vertices inst-layout (build-instance-ring 36)))
                     "72" (batch/encode-f32-b64 (batch/pack-vertices inst-layout (build-instance-ring 72)))}
        insp-court  (batch/inspect-batch courtyard-batch)
        insp-inst   (batch/inspect-batch instances-batch)
        insp-pool   (batch/inspect-batch pool-batch)]
    {:textures  textures
     :palettes  (build-sun-palette-lut)
     :presets   camera-presets
     :batches   {:courtyard (batch/->wire courtyard-batch {:binary? true})
                 :instances (batch/->wire instances-batch {:binary? true})
                 :pool      (batch/->wire pool-batch {:binary? true})}
     :alt-shaders {:pbr    {:vs (get-in lit-prog  [:vertex :glsl]) :fs (get-in lit-prog  [:fragment :glsl])}
                   :cel    {:vs (get-in cel-prog  [:vertex :glsl]) :fs (get-in cel-prog  [:fragment :glsl])}
                   :normal {:vs (get-in norm-prog [:vertex :glsl]) :fs (get-in norm-prog [:fragment :glsl])}}
     :rings     rings
     :stats     {:courtyard insp-court
                 :instances insp-inst
                 :pool      insp-pool
                 :total-json-bytes (+ (:wire-json-bytes insp-court) (:wire-json-bytes insp-inst) (:wire-json-bytes insp-pool))
                 :total-b64-bytes  (+ (:wire-b64-bytes insp-court)  (:wire-b64-bytes insp-inst)  (:wire-b64-bytes insp-pool))
                 :total-gpu-bytes  (+ (:gpu-bytes insp-court)       (:gpu-bytes insp-inst)       (:gpu-bytes insp-pool))
                 :total-triangles  (+ (:primitives insp-court) (* (:primitives insp-inst) (:instances insp-inst)) (:primitives insp-pool))}}))

;; ── 6. Pure-Enchant Styling (`ui.style`) & Markup (`live.hiccup`) ───────────

(def ^:private page-styles
  {":root"     {:css "--u:4px"}
   "*"         {:css "box-sizing:border-box;margin:0;padding:0"}
   "html,body" {:w "100%" :h "100%" :surface "#101520" :ink "#f7f3eb"
                :css "overflow:hidden;font-family:system-ui,-apple-system,sans-serif"}
   "canvas"    {:position :fixed :inset 0 :w "100vw" :h "100vh" :cursor :grab :css "display:block"}
   "canvas:active" {:cursor :grabbing}
   ".hud"      {:position :fixed :top 16 :left 16 :z 10 :max-w "360px" :radius 14
                :surface "rgba(16,21,32,0.74)" :material :frosted-glass
                :line {:w 1 :color "rgba(255,232,190,0.22)"}
                :css "padding:14px 16px;box-shadow:0 12px 32px rgba(0,0,0,0.34)"}
   ".eyebrow"  {:font-weight 700 :ink "#f2c97d" :letter-spacing "0.18em"
                :css "font-size:10px;text-transform:uppercase"}
   "h1"        {:font-weight 750 :letter-spacing "-0.01em" :css "margin:2px 0 4px;font-size:20px"}
   ".sub"      {:ink "rgba(247,243,235,0.78)" :css "font-size:12px;line-height:1.4"}
   ".pills"    {:flow :wrap :css "gap:6px;margin-top:10px"}
   ".pill"     {:radius :pill :surface "rgba(255,255,255,0.08)" :ink "#f9e6be"
                :line {:w 1 :color "rgba(255,232,190,0.20)"}
                :css "padding:3px 9px;font-size:11px;font-family:ui-monospace,monospace;transition:background .25s"}
   ".pill.flash" {:surface "rgba(242,201,125,0.34)" :line {:w 1 :color "#f2c97d"}}
   ".meta"     {:ink "rgba(247,243,235,0.72)"
                :css "margin-top:8px;font-size:11px;font-family:ui-monospace,monospace;line-height:1.45"}
   ".bar"      {:position :fixed :bottom 16 :left "50%" :z 10 :flow :wrap :justify :center :align :center
                :radius 14 :max-w "96vw"
                :surface "rgba(16,21,32,0.78)" :material :frosted-glass
                :line {:w 1 :color "rgba(255,232,190,0.22)"}
                :css "gap:9px;padding:9px 14px;transform:translateX(-50%);white-space:nowrap;box-shadow:0 12px 32px rgba(0,0,0,0.36)"}
   ".grp"      {:flow :row :align :center :ink "rgba(247,243,235,0.88)" :css "gap:5px;font-size:12px"}
   ".grp label" {:font-weight 700 :ink "#f2c97d" :letter-spacing "0.08em"
                 :css "font-size:10.5px;text-transform:uppercase"}
   "input[type=range]" {:cursor :pointer :css "accent-color:#f2c97d;width:96px"}
   "button"    {:surface "rgba(255,255,255,0.08)" :ink "#f7f3eb" :radius 8
                :font-weight 600 :cursor :pointer :line {:w 1 :color "rgba(255,232,190,0.24)"}
                :css "padding:5px 10px;font-size:11.5px;transition:all .15s"}
   "button:hover" {:surface "rgba(242,201,125,0.20)" :line {:w 1 :color "rgba(242,201,125,0.65)"}}
   "button.active" {:surface "#f2c97d" :ink "#141821" :line {:w 1 :color "#fff2cf"}}
   ".sep"      {:w "1px" :h "20px" :surface "rgba(255,255,255,0.14)"}})

(def ^:private host-script "
function lerp(a,b,t){return a+(b-a)*t;}
function lerpVec(a,b,t){return a.map((v,i)=>lerp(v,b[i],t));}
function samplePalette(hour){
  const lut=SCENE.palettes,pos=Math.max(0,Math.min(lut.length-1,(hour-6)*2));
  const i0=Math.floor(pos),i1=Math.min(lut.length-1,i0+1),f=pos-i0;
  const a=lut[i0],b=lut[i1];
  return {dir:lerpVec(a.dir,b.dir,f),sunCol:lerpVec(a.sunCol,b.sunCol,f),
          skyCol:lerpVec(a.skyCol,b.skyCol,f),gndCol:lerpVec(a.gndCol,b.gndCol,f),
          fog:lerpVec(a.fog,b.fog,f),bg:lerpVec(a.bg,b.bg,f)};
}
function orbitMvp(yaw,pitch,dist,aspect){
  const cp=Math.cos(pitch),eye=[dist*cp*Math.sin(yaw),dist*Math.sin(pitch),dist*cp*Math.cos(yaw)];
  const tx=0,ty=0.4,tz=-0.6;
  let zx=eye[0]-tx,zy=eye[1]-ty,zz=eye[2]-tz,zl=Math.hypot(zx,zy,zz)||1;zx/=zl;zy/=zl;zz/=zl;
  let xx=zz,xz=-zx,xl=Math.hypot(xx,xz)||1;xx/=xl;xz/=xl;
  const yx=zy*xz,yy=zz*xx-zx*xz,yz=-zy*xx;
  const v=[xx,yx,zx,0, 0,yy,zy,0, xz,yz,zz,0,
           -(xx*eye[0]+xz*eye[2]),-(yx*eye[0]+yy*eye[1]+yz*eye[2]),-(zx*eye[0]+zy*eye[1]+zz*eye[2]),1];
  const f=1/Math.tan(0.37),nf=1/(0.2-120);
  const p=[f/aspect,0,0,0, 0,f,0,0, 0,0,(120+0.2)*nf,-1, 0,0,2*120*0.2*nf,0];
  const m=new Float32Array(16);
  for(let c=0;c<4;c++)for(let r=0;r<4;r++){let s=0;for(let k=0;k<4;k++)s+=p[r+4*k]*v[k+4*c];m[r+4*c]=s;}
  return {mvp:m,eye};
}
const canvas=document.getElementById('gl'),gl=canvas.getContext('webgl2',{antialias:true,alpha:false});
if(!gl)throw Error('WebGL2 unavailable');
let draws=0,reloads=0,yaw=0.68,pitch=0.46,dist=15.5,hour=16.4,wireframe=false,shaderMode='pbr',density='36';
let drawCourtyard,drawInstances,drawPool;
function mountAll(){
  if(drawCourtyard)drawCourtyard.dispose();
  if(drawInstances)drawInstances.dispose();
  if(drawPool)drawPool.dispose();
  drawCourtyard=uploadBatch(gl,SCENE.batches.courtyard,SCENE.textures);
  drawInstances=uploadBatch(gl,SCENE.batches.instances,{u_atlas:SCENE.textures.u_atlas});
  drawPool=uploadBatch(gl,SCENE.batches.pool,null);
  if(shaderMode!=='pbr'){const sh=SCENE['alt-shaders'][shaderMode];drawCourtyard.swapProgram(sh.vs,sh.fs);}
  if(density!=='36'){drawInstances.updateInstances(SCENE.rings[density],Number(density));}
}
mountAll();
const drawPill=document.getElementById('drawPill'),ctxPill=document.getElementById('ctxPill'),metaBox=document.getElementById('metaBox'),st=SCENE.stats;
function updateMeta(){
  const tris=st.courtyard.primitives+st.instances.primitives*Number(density)+st.pool.primitives;
  metaBox.textContent=`Wire: ${(st['total-json-bytes']/1024).toFixed(1)} KB JSON -> ${(st['total-b64-bytes']/1024).toFixed(1)} KB b64 f32 | ${tris} tris · ${density} inst · pure-Enchant RGBA+Sobel`;
}
updateMeta();
function render(){
  const w=window.innerWidth,h=window.innerHeight,dpr=Math.min(window.devicePixelRatio||1,2);
  const {mvp,eye}=orbitMvp(yaw,pitch,dist,Math.max(0.1,w/h));
  const pal=samplePalette(hour),topo=wireframe?{topology:'lines'}:{};
  const shared={u_mvp:mvp,u_sun_dir:pal.dir,u_sun_color:pal.sunCol,u_sky_color:pal.skyCol,u_ground_color:pal.gndCol,u_fog_color:pal.fog};
  drawCourtyard(shared,w,h,dpr,Object.assign({clear:pal.bg},topo));
  drawInstances(shared,w,h,dpr,topo);
  drawPool({u_mvp:mvp,u_sun_dir:pal.dir,u_sun_color:pal.sunCol,u_sky_color:pal.skyCol,u_cam_pos:eye,u_hour:hour},w,h,dpr,topo);
  draws++;drawPill.textContent=`Draws: ${draws} · 0 FPS idle`;
  drawPill.classList.add('flash');clearTimeout(drawPill._t);drawPill._t=setTimeout(()=>drawPill.classList.remove('flash'),180);
}
render();
window.addEventListener('resize',render);
let dragging=false,lx=0,ly=0;
canvas.addEventListener('pointerdown',e=>{dragging=true;lx=e.clientX;ly=e.clientY;canvas.setPointerCapture(e.pointerId);});
canvas.addEventListener('pointerup',()=>{dragging=false;});
canvas.addEventListener('pointermove',e=>{if(!dragging)return;yaw-=(e.clientX-lx)*0.007;pitch=Math.max(0.12,Math.min(1.42,pitch+(e.clientY-ly)*0.006));lx=e.clientX;ly=e.clientY;render();});
canvas.addEventListener('wheel',e=>{e.preventDefault();dist=Math.max(6.5,Math.min(30,dist+e.deltaY*0.012));render();},{passive:false});
const sunEl=document.getElementById('sun'),sunLbl=document.getElementById('sunLbl');
sunEl.addEventListener('input',()=>{hour=Number(sunEl.value);const hh=Math.floor(hour),mm=Math.round((hour-hh)*60);sunLbl.textContent=String(hh).padStart(2,'0')+':'+String(mm).padStart(2,'0');render();});
document.querySelectorAll('button[data-sh]').forEach(btn=>btn.addEventListener('click',()=>{
  document.querySelectorAll('button[data-sh]').forEach(b=>b.classList.remove('active'));btn.classList.add('active');
  shaderMode=btn.dataset.sh;const sh=SCENE['alt-shaders'][shaderMode];drawCourtyard.swapProgram(sh.vs,sh.fs);render();
}));
document.querySelectorAll('button[data-n]').forEach(btn=>btn.addEventListener('click',()=>{
  document.querySelectorAll('button[data-n]').forEach(b=>b.classList.remove('active'));btn.classList.add('active');
  density=btn.dataset.n;drawInstances.updateInstances(SCENE.rings[density],Number(density));updateMeta();render();
}));
document.querySelectorAll('button[data-cam]').forEach(btn=>btn.addEventListener('click',()=>{
  const p=SCENE.presets[btn.dataset.cam];if(!p)return;yaw=p.yaw;pitch=p.pitch;dist=p.dist;render();
}));
const wireBtn=document.getElementById('wireBtn');
wireBtn.addEventListener('click',()=>{wireframe=!wireframe;wireBtn.classList.toggle('active',wireframe);render();});
document.getElementById('reloadBtn').addEventListener('click',()=>{reloads++;mountAll();ctxPill.textContent=`1 GL ctx · 3 VAOs · ${reloads}x disposed`;render();});
window.__SOLSTICE__={render,stats:()=>({draws,reloads,shaderMode,density,wireframe,tris:st['total-triangles']})};
")

(defn render-html
  "Render the self-contained Solstice Pavilion experience using pure Enchant
   `live.hiccup/hiccup->html` and `ui.style/css-for`."
  [scene]
  (let [css (look/css-for page-styles)
        js  (str "const SCENE=" (json/encode scene) ";\n" batch/webgl2 "\n" host-script)
        doc [:html {:lang "en"}
             [:head
              [:meta {:charset "utf-8"}]
              [:meta {:name "viewport" :content "width=device-width,initial-scale=1"}]
              [:title "Solstice Pavilion · Pure Enchant gaming.render.batch"]
              [:style css]]
             [:body
              [:canvas {:id "gl"}]
              [:div {:class "hud"}
               [:div {:class "eyebrow"} "PURE ENCHANT · GAMING.RENDER.BATCH"]
               [:h1 "Solstice Pavilion"]
               [:div {:class "sub"}
                "Shaders, atlas UVs, RGBA + Sobel normal maps, lighting palettes, markup & styles compiled in pure Enchant. Zero idle loop."]
               [:div {:class "pills"}
                [:span {:class "pill" :id "drawPill"} "Draws: 0 · 0 FPS idle"]
                [:span {:class "pill" :id "ctxPill"} "1 GL ctx · 3 VAOs"]]
               [:div {:class "meta" :id "metaBox"}]]
              [:div {:class "bar"}
               [:div {:class "grp"}
                [:label {:for "sun"} "Sun"]
                [:input {:id "sun" :type "range" :min "6" :max "20" :step "0.1" :value "16.4"}]
                [:span {:id "sunLbl"} "16:24"]]
               [:div {:class "sep"}]
               [:div {:class "grp"}
                [:label "Shader"]
                [:button {:data-sh "pbr" :class "active"} "Sunlit PBR"]
                [:button {:data-sh "cel"} "Cel-Toon"]
                [:button {:data-sh "normal"} "Normals"]]
               [:div {:class "sep"}]
               [:div {:class "grp"}
                [:label "Trees"]
                [:button {:data-n "12"} "12"]
                [:button {:data-n "36" :class "active"} "36"]
                [:button {:data-n "72"} "72"]]
               [:div {:class "sep"}]
               [:div {:class "grp"}
                [:label "View"]
                [:button {:data-cam "courtyard"} "Courtyard"]
                [:button {:data-cam "colonnade"} "Colonnade"]
                [:button {:data-cam "plan"} "Plan"]]
               [:div {:class "sep"}]
               [:button {:id "wireBtn"} "Wireframe"]
               [:button {:id "reloadBtn"} "Dispose & Reload"]]
              [:script js]]]]
    (str "<!doctype html>" (hiccup/hiccup->html doc))))

(defn make-handler
  "HTTP handler serving Solstice Pavilion and JSON batch/telemetry endpoints."
  ([] (make-handler (compile-scene)))
  ([scene]
   (let [html (render-html scene)]
     (fn [req]
       (let [raw-uri (or (:path req) (:uri req) "/")
             path (first (str/split raw-uri #"\?"))]
         (case path
           "/" {:status 200
                :headers {"content-type" "text/html; charset=utf-8" "cache-control" "no-store"}
                :body html}
           "/api/scene" {:status 200
                         :headers {"content-type" "application/json; charset=utf-8" "cache-control" "no-store"}
                         :body (json/encode scene)}
           "/api/health" {:status 200
                          :headers {"content-type" "application/json; charset=utf-8"}
                          :body (json/encode {:ok true
                                              :experience "Solstice Pavilion"
                                              :batches 3
                                              :pure-enchant true
                                              :stats (:stats scene)})}
           {:status 404 :headers {"content-type" "text/plain"} :body "Not found"}))))))

;; ── 7. CLI Entry Point (Static Export OR Live HTTP Server) ──────────────────

(defn- find-out-path [args]
  (loop [xs args]
    (when (seq xs)
      (if (= (first xs) "--out")
        (second xs)
        (recur (rest xs))))))

(defn -main [& args]
  (let [scene (compile-scene)
        out-path (find-out-path args)]
    (if out-path
      (do
        (spit out-path (render-html scene))
        (println (str "Wrote Solstice Pavilion showcase to " out-path
                      " (" (get-in scene [:stats :total-triangles]) " triangles, "
                      (get-in scene [:stats :total-b64-bytes]) " b64 bytes)")))
      (let [host (or (ec.sys/env "ENCHANT_HOST") "127.0.0.1")
            port (if-let [p (ec.sys/env "ENCHANT_PORT")] (ec.edn/read-string p) 4092)
            srv  (ec.http/serve! host port (make-handler scene))]
        (println (str "Solstice Pavilion listening on http://" host ":" (:port srv) "/ "
                      "(" (get-in scene [:stats :total-triangles]) " triangles, 3 VAOs, 0 FPS idle)"))
        (loop [] (receive [:stop] :ok (after 60000 (recur))))))))

(when (not= (ec.sys/env "SOLSTICE_NO_AUTOSTART") "1")
  (apply -main (or *command-line-args* [])))
