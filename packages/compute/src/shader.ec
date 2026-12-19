(ns ^:native compute.shader
  "Pure-Enchant Dual Shader Compiler (GLSL ES 3.00 + SPIR-V 1.3).

   Compiles declarative Enchant shader ASTs (SDF primitives, paint stacks,
   gradients, repeating patterns, HD-2D normal-mapped lighting, and compute
   compositors) to both cached `#version 300 es` GLSL (for `gl_ec.rs` / WebGL2)
   and validated SPIR-V 1.3 binaries (for Vulkan `compute.gpu`)."
  (:require [clojure.string :as str]
            [compute.backend.spirv :as spirv]))

;; ── GLSL ES 3.00 Expression Lowering ────────────────────────────────────────

(defn- glsl-num [x]
  (let [d (double x)
        s (str d)]
    (if (or (str/includes? s ".") (str/includes? s "e") (str/includes? s "E"))
      s
      (str s ".0"))))

(defn- glsl-sym [s]
  (str/replace (name s) "-" "_"))

(declare emit-glsl-expr)

(defn- call-glsl [fname args]
  (str fname "(" (str/join ", " (map emit-glsl-expr args)) ")"))

(defn emit-glsl-expr
  "Lower a pure-Enchant shader expression AST into a GLSL ES 3.00 expression."
  [expr]
  (cond
    (number? expr) (glsl-num expr)
    (string? expr) expr
    (keyword? expr) (glsl-sym expr)
    (symbol? expr) (glsl-sym expr)
    (vector? expr)
    (let [op (first expr)
          args (subvec expr 1)]
      (case op
        :+ (str "(" (str/join " + " (map emit-glsl-expr args)) ")")
        :- (if (= 1 (count args))
             (str "(-" (emit-glsl-expr (first args)) ")")
             (str "(" (str/join " - " (map emit-glsl-expr args)) ")"))
        :* (str "(" (str/join " * " (map emit-glsl-expr args)) ")")
        :/ (str "(" (str/join " / " (map emit-glsl-expr args)) ")")
        :< (str "(" (emit-glsl-expr (nth args 0)) " < " (emit-glsl-expr (nth args 1)) ")")
        :> (str "(" (emit-glsl-expr (nth args 0)) " > " (emit-glsl-expr (nth args 1)) ")")
        :<= (str "(" (emit-glsl-expr (nth args 0)) " <= " (emit-glsl-expr (nth args 1)) ")")
        :>= (str "(" (emit-glsl-expr (nth args 0)) " >= " (emit-glsl-expr (nth args 1)) ")")
        :== (str "(" (emit-glsl-expr (nth args 0)) " == " (emit-glsl-expr (nth args 1)) ")")
        :!= (str "(" (emit-glsl-expr (nth args 0)) " != " (emit-glsl-expr (nth args 1)) ")")
        :and (str "(" (str/join " && " (map emit-glsl-expr args)) ")")
        :or (str "(" (str/join " || " (map emit-glsl-expr args)) ")")
        :not (str "(!" (emit-glsl-expr (nth args 0)) ")")
        :if (str "(" (emit-glsl-expr (nth args 0)) " ? " (emit-glsl-expr (nth args 1)) " : " (emit-glsl-expr (nth args 2)) ")")
        :vec2 (call-glsl "vec2" args)
        :vec3 (call-glsl "vec3" args)
        :vec4 (call-glsl "vec4" args)
        :min (call-glsl "min" args)
        :max (call-glsl "max" args)
        :clamp (call-glsl "clamp" args)
        :mix (call-glsl "mix" args)
        :smoothstep (call-glsl "smoothstep" args)
        :step (call-glsl "step" args)
        :abs (call-glsl "abs" args)
        :sqrt (call-glsl "sqrt" args)
        :pow (call-glsl "pow" args)
        :exp (call-glsl "exp" args)
        :sin (call-glsl "sin" args)
        :cos (call-glsl "cos" args)
        :mod (call-glsl "mod" args)
        :floor (call-glsl "floor" args)
        :fract (call-glsl "fract" args)
        :length (call-glsl "length" args)
        :dot (call-glsl "dot" args)
        :cross (call-glsl "cross" args)
        :normalize (call-glsl "normalize" args)
        :reflect (call-glsl "reflect" args)
        :sample (call-glsl "texture" args)
        :swizzle (str "(" (emit-glsl-expr (nth args 0)) ")." (name (nth args 1)))
        :sd-rrect (call-glsl "ecSdRoundedBox" args)
        :sd-chamfer (call-glsl "ecSdChamferBox" args)
        (call-glsl (glsl-sym op) args)))
    :else (str expr)))

(def ^:private glsl-sdf-helpers
  "float ecSdRoundedBox(vec2 p, vec2 b, float r) {
  vec2 q = abs(p) - b + vec2(r);
  return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}
float ecSdChamferBox(vec2 p, vec2 b, float cut) {
  vec2 q = abs(p) - b;
  float boxD = max(q.x, q.y);
  float diagD = (q.x + q.y + cut) * 0.70710678;
  return max(boxD, diagD);
}")

(defn- canonical-type [t]
  (case t
    (:f32 :float) :f32
    (:i32 :int) :i32
    (:u32 :uint) :u32
    :bool :bool
    :vec2 :vec2
    :vec3 :vec3
    :vec4 :vec4
    :mat3 :mat3
    :mat4 :mat4
    :sampler2d :sampler2d
    t))

(defn- glsl-type [t]
  (case (canonical-type t)
    :f32 "float"
    :i32 "int"
    :u32 "uint"
    :bool "bool"
    :vec2 "vec2"
    :vec3 "vec3"
    :vec4 "vec4"
    :mat3 "mat3"
    :mat4 "mat4"
    :sampler2d "sampler2D"
    (name t)))

(defn- emit-glsl-stmt [stmt]
  (cond
    (string? stmt) stmt
    (and (vector? stmt) (= :def (first stmt)))
    (str "  " (glsl-type (nth stmt 1)) " " (glsl-sym (nth stmt 2)) " = " (emit-glsl-expr (nth stmt 3)) ";")
    (and (vector? stmt) (= :set (first stmt)))
    (str "  " (glsl-sym (nth stmt 1)) " = " (emit-glsl-expr (nth stmt 2)) ";")
    (and (vector? stmt) (= :discard-if (first stmt)))
    (str "  if (" (emit-glsl-expr (nth stmt 1)) ") discard;")
    (and (vector? stmt) (= :return-color (first stmt)))
    (str "  fragColor = " (emit-glsl-expr (nth stmt 1)) ";")
    (and (vector? stmt) (= :return (first stmt)))
    (str "  return " (emit-glsl-expr (nth stmt 1)) ";")
    (and (vector? stmt) (= :set-position (first stmt)))
    (str "  gl_Position = " (emit-glsl-expr (nth stmt 1)) ";")
    (and (vector? stmt) (= :set-point-size (first stmt)))
    (str "  gl_PointSize = " (emit-glsl-expr (nth stmt 1)) ";")
    (and (vector? stmt) (= :when (first stmt)))
    (str "  if (" (emit-glsl-expr (nth stmt 1)) ") {\n"
         (str/join "\n" (map emit-glsl-stmt (subvec stmt 2)))
         "\n  }")
    (and (vector? stmt) (= :if (first stmt)))
    (str "  if (" (emit-glsl-expr (nth stmt 1)) ") {\n"
         (str/join "\n" (map emit-glsl-stmt (nth stmt 2)))
         "\n  } else {\n"
         (str/join "\n" (map emit-glsl-stmt (nth stmt 3)))
         "\n  }")
    :else (str "  " (emit-glsl-expr stmt) ";")))

(defn- emit-glsl-fn
  "Emit a declarative pure-Enchant GLSL helper function `{:name :returns :params :stmts}`."
  [{:keys [name returns params stmts]}]
  (let [sig (str (glsl-type returns) " " (glsl-sym name) "("
                 (str/join ", " (map (fn [[t p]] (str (glsl-type t) " " (glsl-sym p))) (or params [])))
                 ") {")]
    (str/join "\n" (concat [sig] (map emit-glsl-stmt (or stmts [])) ["}"]))))

(defn- normalize-typed-decl [[t s]]
  [(canonical-type t) (glsl-sym s)])

(defn- emit-attr-decl [attr]
  (let [t (glsl-type (nth attr 0))
        s (glsl-sym (nth attr 1))
        loc (when (>= (count attr) 3) (nth attr 2))]
    (if (integer? loc)
      (str "layout(location = " loc ") in " t " " s ";")
      (str "in " t " " s ";"))))

(defn compile-vertex-glsl-es300
  "Compile a declarative Enchant vertex shader spec into a cached `#version 300 es`
   GLSL string + typed interface metadata + deterministic SHA-256 hash.

   Spec map:
     :name        optional shader name
     :attributes  vector of `[type sym]` or `[type sym location]` vertex inputs
     :outputs     vector of `[type sym]` varyings passed to fragment stage
     :uniforms    vector of `[type sym]` uniforms
     :textures    optional vector of sampler2D names
     :helpers     optional extra GLSL helper code
     :stmts       ordered vector of statements (`[:def ...]`, `[:set sym expr]`,
                  `[:set-position expr]`, `[:when ...]`, `[:if ...]`) or `:position` expr."
  [spec]
  (let [attrs    (or (:attributes spec) [])
        outputs  (or (:outputs spec) [])
        uniforms (or (:uniforms spec) [])
        textures (or (:textures spec) [])
        stmts    (or (:stmts spec)
                     (when-let [p (:position spec)] [[:set-position p]])
                     [[:set-position [:vec4 0.0 0.0 0.0 1.0]]])
        lines    (concat
                   ["#version 300 es"
                    "precision highp float;"
                    "precision highp int;"]
                   (map emit-attr-decl attrs)
                   (map (fn [[t s]] (str "out " (glsl-type t) " " (glsl-sym s) ";")) outputs)
                   (map (fn [[t s]] (str "uniform " (glsl-type t) " " (glsl-sym s) ";")) uniforms)
                   (map (fn [s] (str "uniform sampler2D " (glsl-sym s) ";")) textures)
                   (map emit-glsl-fn (or (:fns spec) []))
                   (when-let [h (:helpers spec)] [h])
                   ["void main() {"]
                   (map emit-glsl-stmt stmts)
                   ["}"])
        src      (str/join "\n" lines)]
    {:name (or (:name spec) :unnamed)
     :stage :vertex
     :target :glsl-es-300
     :attributes (mapv (fn [a] [(canonical-type (nth a 0)) (glsl-sym (nth a 1))]) attrs)
     :outputs (mapv normalize-typed-decl outputs)
     :uniforms (mapv normalize-typed-decl uniforms)
     :textures (mapv glsl-sym textures)
     :glsl src
     :hash (ec.io.crypto/sha256 src)}))

(defn compile-glsl-es300
  "Compile a declarative Enchant fragment shader spec into a cached `#version 300 es`
   GLSL string + typed interface metadata + deterministic SHA-256 hash.

   Spec map:
     :name      optional shader name
     :inputs    vector of `[type sym]` varyings (default `[[:vec2 'v_uv]]`)
     :uniforms  vector of `[type sym]` uniforms
     :textures  vector of sampler names (e.g. `['u_tex0 'u_normal]`)
     :helpers   optional extra GLSL helper code
     :stmts     ordered vector of statements (`[:def type sym expr]`, `[:set sym expr]`,
                `[:discard-if expr]`, `[:return-color expr]`) or `:color` final expr."
  [spec]
  (let [inputs   (or (:inputs spec) [[:vec2 'v_uv]])
        uniforms (or (:uniforms spec) [])
        textures (or (:textures spec) [])
        stmts    (or (:stmts spec)
                     (when-let [c (:color spec)] [[:return-color c]])
                     [[:return-color [:vec4 0.0 0.0 0.0 1.0]]])
        lines    (concat
                   ["#version 300 es"
                    "precision highp float;"
                    "precision highp int;"]
                   (map (fn [[t s]] (str "in " (glsl-type t) " " (glsl-sym s) ";")) inputs)
                   ["out vec4 fragColor;"]
                   (map (fn [[t s]] (str "uniform " (glsl-type t) " " (glsl-sym s) ";")) uniforms)
                   (map (fn [s] (str "uniform sampler2D " (glsl-sym s) ";")) textures)
                   [glsl-sdf-helpers]
                   (map emit-glsl-fn (or (:fns spec) []))
                   (when-let [h (:helpers spec)] [h])
                   ["void main() {"]
                   (map emit-glsl-stmt stmts)
                   ["}"])
        src      (str/join "\n" lines)]
    {:name (or (:name spec) :unnamed)
     :stage :fragment
     :target :glsl-es-300
     :inputs (mapv normalize-typed-decl inputs)
     :uniforms (mapv normalize-typed-decl uniforms)
     :textures (mapv glsl-sym textures)
     :glsl src
     :hash (ec.io.crypto/sha256 src)}))

(defn compile-program
  "Compile a paired vertex + fragment GLSL ES 3.00 program from Enchant shader specs
   (or already-compiled stage maps) and statically verify stage interfaces:
   every fragment `:inputs` varying must be produced by vertex `:outputs` with the
   same name and type, and shared `:uniforms` must agree on type across stages."
  [spec]
  (let [vs-in (:vertex spec)
        fs-in (:fragment spec)
        _ (when-not (and (map? vs-in) (map? fs-in))
            (throw (ex-info "Program requires :vertex and :fragment shader specs"
                            {:kind :shader-program-invalid})))
        vs (if (and (= :vertex (:stage vs-in)) (string? (:glsl vs-in)))
             vs-in
             (compile-vertex-glsl-es300 vs-in))
        fs (if (and (= :fragment (:stage fs-in)) (string? (:glsl fs-in)))
             fs-in
             (compile-glsl-es300 fs-in))
        out-map (into {} (map (fn [[t n]] [n t]) (:outputs vs)))
        _ (doseq [[in-t in-n] (:inputs fs)]
            (let [out-t (get out-map in-n)]
              (when-not out-t
                (throw (ex-info (str "Fragment input '" in-n "' is not written by vertex shader")
                                {:kind :shader-interface-mismatch
                                 :varying in-n :expected-type in-t :vertex-outputs (:outputs vs)})))
              (when-not (= out-t in-t)
                (throw (ex-info (str "Varying '" in-n "' type mismatch: vertex emits " out-t ", fragment expects " in-t)
                                {:kind :shader-interface-mismatch
                                 :varying in-n :vertex-type out-t :fragment-type in-t})))))
        uniform-acc
        (reduce (fn [{:keys [seen order]} [t n]]
                  (if-let [prev (get seen n)]
                    (if (= prev t)
                      {:seen seen :order order}
                      (throw (ex-info (str "Uniform '" n "' type conflict across stages: " prev " vs " t)
                                      {:kind :shader-uniform-conflict
                                       :uniform n :vertex-type prev :fragment-type t})))
                    {:seen (assoc seen n t) :order (conj order [t n])}))
                {:seen {} :order []}
                (concat (:uniforms vs) (:uniforms fs)))
        textures (vec (distinct (concat (:textures vs) (:textures fs))))]
    {:name (or (:name spec) (:name vs) (:name fs) :unnamed)
     :target :glsl-es-300
     :vertex vs
     :fragment fs
     :attributes (:attributes vs)
     :outputs (:outputs vs)
     :inputs (:inputs fs)
     :uniforms (:order uniform-acc)
     :textures textures
     :hash (ec.io.crypto/sha256 (str (:hash vs) ":" (:hash fs)))}))

;; ── Paint Stack -> GLSL ES 3.00 Lowering ────────────────────────────────────

(defn- rgba-expr [[r g b a]]
  [:vec4 (double (or r 0.0)) (double (or g 0.0)) (double (or b 0.0)) (double (or a 1.0))])

(defn- stops-glsl-expr [t-sym stops]
  (let [n (count stops)]
    (cond
      (zero? n) [:vec4 0.0 0.0 0.0 0.0]
      (= 1 n) (rgba-expr (second (first stops)))
      :else
      (loop [i 1
             acc (rgba-expr (second (first stops)))]
        (if (>= i n)
          acc
          (let [[p0 _] (nth stops (dec i))
                [p1 c1] (nth stops i)
                span (max 0.0001 (- (double p1) (double p0)))
                f [:clamp [:/ [:- t-sym (double p0)] span] 0.0 1.0]]
            (recur (inc i) [:mix acc (rgba-expr c1) f])))))))

(defn- paint-layer-expr [layer uv-sym px-sym]
  (let [kind (if (vector? layer) (first layer) :solid)]
    (case kind
      :solid (rgba-expr (second layer))

      :linear
      (let [deg (double (nth layer 1 180.0))
            rad (* deg (/ 3.141592653589793 180.0))
            dx (ec.math/sin rad)
            dy (- (ec.math/cos rad))
            stops (nth layer 2 [])
            t-expr [:clamp [:+ 0.5 [:dot [:- uv-sym [:vec2 0.5 0.5]] [:vec2 dx dy]]] 0.0 1.0]]
        (stops-glsl-expr t-expr stops))

      :radial
      (let [opts (if (map? (nth layer 1 nil)) (nth layer 1) {})
            stops (if (map? (nth layer 1 nil)) (nth layer 2 []) (nth layer 1 []))
            cx (double (or (:cx opts) 0.5))
            cy (double (or (:cy opts) 0.5))
            rx (max 0.001 (double (or (:rx opts) 0.5)))
            ry (max 0.001 (double (or (:ry opts) 0.5)))
            d-expr [:length [:/ [:- uv-sym [:vec2 cx cy]] [:vec2 rx ry]]]]
        (stops-glsl-expr d-expr stops))

      :stripe
      (let [deg (double (nth layer 1 0.0))
            band (max 1.0 (double (nth layer 2 2.0)))
            period (max band (double (nth layer 3 4.0)))
            col (rgba-expr (nth layer 4 [0.0 0.0 0.0 0.14]))
            rad (* deg (/ 3.141592653589793 180.0))
            axis [:dot px-sym [:vec2 (ec.math/sin rad) (ec.math/cos rad)]]
            m [:mod axis period]
            mask [:step m band]]
        [:vec4 [:swizzle col :r] [:swizzle col :g] [:swizzle col :b] [:* [:swizzle col :a] mask]])

      :grid
      (let [step-px (max 2.0 (double (nth layer 1 28.0)))
            line-w (max 0.5 (double (nth layer 2 1.0)))
            col (rgba-expr (nth layer 3 [1.0 1.0 1.0 0.08]))
            gx [:step [:mod [:swizzle px-sym :x] step-px] line-w]
            gy [:step [:mod [:swizzle px-sym :y] step-px] line-w]
            mask [:max gx gy]]
        [:vec4 [:swizzle col :r] [:swizzle col :g] [:swizzle col :b] [:* [:swizzle col :a] mask]])

      (rgba-expr [0.0 0.0 0.0 0.0]))))

(defn compile-paint-glsl
  "Compile a declarative Enchant paint stack (solid, linear/radial gradient,
   repeating stripe, grid, or layered `:stack`) into a `#version 300 es` shader."
  [paint-spec]
  (let [layers (if (and (vector? paint-spec) (= :stack (first paint-spec)))
                 (subvec paint-spec 1)
                 [paint-spec])
        base-stmts [[:def :vec2 'px [:* 'v_uv 'u_resolution]]
                    [:def :vec4 'acc [:vec4 0.0 0.0 0.0 0.0]]]
        blend-stmts (mapcat (fn [idx layer]
                              (let [lsym (symbol (str "layer_" idx))]
                                [[:def :vec4 lsym (paint-layer-expr layer 'v_uv 'px)]
                                 [:set 'acc [:vec4
                                             [:mix [:swizzle 'acc :rgb] [:swizzle lsym :rgb] [:swizzle lsym :a]]
                                             [:+ [:swizzle lsym :a] [:* [:swizzle 'acc :a] [:- 1.0 [:swizzle lsym :a]]]]]]]))
                            (range (count layers))
                            layers)]
    (compile-glsl-es300
      {:name :paint-stack
       :inputs [[:vec2 'v_uv]]
       :uniforms [[:vec2 'u_resolution] [:float 'u_time]]
       :stmts (concat base-stmts blend-stmts [[:return-color 'acc]])})))

;; ── Shared Built-in HD-2D & Optical Shaders (UI + Gaming) ───────────────────

(defn hd2d-sprite-shader
  "Pure-Enchant normal-mapped HD-2D sprite & diegetic UI surface shader.
   Compiles to GLSL ES 3.00 consuming `:albedo` (`u_tex0`) + `:normal` (`u_tex1`)
   + directional sun + point lights + ACES filmic tone-mapping."
  []
  (compile-glsl-es300
    {:name :hd2d-normal-sprite
     :inputs [[:vec2 'v_uv]]
     :uniforms [[:vec4 'u_tint]
                [:vec3 'u_sun_dir]
                [:vec3 'u_sun_color]
                [:vec3 'u_amb_sky]
                [:vec3 'u_amb_ground]
                [:vec4 'u_light0_pos_r]
                [:vec4 'u_light0_col_i]
                [:f32 'u_emissive]
                [:f32 'u_time]]
     :textures ['u_tex0 'u_tex1]
     :helpers
     "vec3 acesFilm(vec3 x) {
  return clamp((x * (2.51 * x + 0.03)) / (x * (2.43 * x + 0.59) + 0.14), 0.0, 1.0);
}"
     :stmts
     [[:def :vec4 'alb [:sample 'u_tex0 'v_uv]]
      [:discard-if [:< [:swizzle 'alb :a] 0.03]]
      [:def :vec3 'n [:normalize [:- [:* [:swizzle [:sample 'u_tex1 'v_uv] :rgb] 2.0] [:vec3 1.0 1.0 1.0]]]]
      [:def :vec3 'sdir [:normalize 'u_sun_dir]]
      [:def :f32 'wrap [:clamp [:/ [:+ [:dot 'n 'sdir] 0.28] 1.28] 0.0 1.0]]
      [:def :vec3 'hemi [:mix 'u_amb_ground 'u_amb_sky [:clamp [:+ [:* [:swizzle 'n :y] 0.5] 0.52] 0.0 1.0]]]
      [:def :vec2 'ld [:- [:swizzle 'u_light0_pos_r :xy] 'v_uv]]
      [:def :f32 'att [:clamp [:- 1.0 [:/ [:length 'ld] [:max 0.001 [:swizzle 'u_light0_pos_r :z]]]] 0.0 1.0]]
      [:def :vec3 'pt [:* [:swizzle 'u_light0_col_i :rgb] [:* [:* 'att 'att] [:swizzle 'u_light0_col_i :w]]]]
      [:def :vec3 'lit [:* [:* [:swizzle 'alb :rgb] [:swizzle 'u_tint :rgb]] [:+ [:+ 'hemi [:* 'u_sun_color 'wrap]] 'pt]]]
      [:set 'lit [:acesFilm [:* [:+ 'lit [:* [:swizzle 'alb :rgb] 'u_emissive]] 1.15]]]
      [:return-color [:vec4 'lit [:* [:swizzle 'alb :a] [:swizzle 'u_tint :a]]]]]}))

(defn water-refraction-shader
  "Pure-Enchant refractive water & ripple shader (shared across HD-2D games & UI backdrops)."
  []
  (compile-glsl-es300
    {:name :hd2d-water-refraction
     :inputs [[:vec2 'v_uv]]
     :uniforms [[:f32 'u_time] [:f32 'u_aspect] [:vec4 'u_ripple0]]
     :textures ['u_tex0]
     :stmts
     [[:def :vec3 'base [:swizzle [:sample 'u_tex0 'v_uv] :rgb]]
      [:def :f32 'wet [:smoothstep 0.05 0.23 [:- [:min [:swizzle 'base :g] [:swizzle 'base :b]] [:swizzle 'base :r]]]]
      [:def :vec2 'p [:* 'v_uv [:vec2 'u_aspect 1.0]]]
      [:def :vec2 'n [:vec2 [:sin [:+ [:* [:swizzle 'p :y] 120.0] 'u_time]] [:cos [:- [:* [:swizzle 'p :x] 84.0] 'u_time]]]]
      [:def :vec2 'd [:- 'p [:* [:swizzle 'u_ripple0 :xy] [:vec2 'u_aspect 1.0]]]]
      [:def :f32 'crest [:* [:exp [:* -90.0 [:abs [:- [:length 'd] [:* [:swizzle 'u_ripple0 :z] 0.13]]]]] [:* [:max 0.0 [:- 1.0 [:swizzle 'u_ripple0 :z]]] [:swizzle 'u_ripple0 :w]]]]
      [:def :vec3 'c [:swizzle [:sample 'u_tex0 [:+ 'v_uv [:* 'n [:* 0.0018 'wet]]]] :rgb]]
      [:set 'c [:+ 'c [:* [:vec3 0.3 0.95 1.0] [:* 'wet [:* 0.16 'crest]]]]]
      [:return-color [:vec4 'c 1.0]]]}))

;; ── Pure-Enchant SPIR-V 1.3 Shader Builder (Promoted from spirv_dsl) ────────

(def ^:private OP_EXT_INST_IMPORT 11)
(def ^:private OP_EXT_INST 12)
(def ^:private OP_MEMORY_MODEL 14)
(def ^:private OP_ENTRY_POINT 15)
(def ^:private OP_EXECUTION_MODE 16)
(def ^:private OP_CAPABILITY 17)
(def ^:private OP_TYPE_VOID 19)
(def ^:private OP_TYPE_BOOL 20)
(def ^:private OP_TYPE_INT 21)
(def ^:private OP_TYPE_FLOAT 22)
(def ^:private OP_TYPE_VECTOR 23)
(def ^:private OP_TYPE_RT_ARRAY 29)
(def ^:private OP_TYPE_STRUCT 30)
(def ^:private OP_TYPE_POINTER 32)
(def ^:private OP_TYPE_FUNCTION 33)
(def ^:private OP_CONSTANT 43)
(def ^:private OP_FUNCTION 54)
(def ^:private OP_FUNCTION_END 56)
(def ^:private OP_VARIABLE 59)
(def ^:private OP_LOAD 61)
(def ^:private OP_STORE 62)
(def ^:private OP_ACCESS_CHAIN 65)
(def ^:private OP_DECORATE 71)
(def ^:private OP_MEMBER_DECORATE 72)
(def ^:private OP_IADD 128)
(def ^:private OP_FADD 129)
(def ^:private OP_ISUB 130)
(def ^:private OP_FSUB 131)
(def ^:private OP_IMUL 132)
(def ^:private OP_FMUL 133)
(def ^:private OP_UDIV 134)
(def ^:private OP_FDIV 136)
(def ^:private OP_UMOD 137)
(def ^:private OP_CONVERT_F_TO_U 109)
(def ^:private OP_CONVERT_U_TO_F 112)
(def ^:private OP_LOGICAL_OR 166)
(def ^:private OP_LOGICAL_AND 167)
(def ^:private OP_SELECT 169)
(def ^:private OP_INOT_EQUAL 171)
(def ^:private OP_UGT 172)
(def ^:private OP_UGE 174)
(def ^:private OP_ULT 176)
(def ^:private OP_ULE 178)
(def ^:private OP_FORD_LT 184)
(def ^:private OP_FORD_LE 188)
(def ^:private OP_SHL 196)
(def ^:private OP_SHR 194)
(def ^:private OP_BIT_OR 197)
(def ^:private OP_BIT_AND 199)
(def ^:private OP_PHI 245)
(def ^:private OP_LOOP_MERGE 246)
(def ^:private OP_SELECTION_MERGE 247)
(def ^:private OP_LABEL 248)
(def ^:private OP_BRANCH 249)
(def ^:private OP_BRANCH_COND 250)
(def ^:private OP_RETURN 253)

(def ^:private GLSL_FMIN 37)
(def ^:private GLSL_FMAX 40)
(def ^:private GLSL_FCLAMP 43)
(def ^:private GLSL_FMIX 46)

(defn create-spirv-builder
  "Create a typed SPIR-V 1.3 GLCompute module builder with deduplicated constants,
   typed SSBO bindings (`:u32` / `:f32`), and GLSL.std.450 support."
  [binding-specs]
  (let [next-id (atom 1)
        alloc!  (fn [] (let [id @next-id] (swap! next-id inc) id))
        glsl    (alloc!)
        types   {:void (alloc!) :fn (alloc!) :bool (alloc!) :u32 (alloc!) :f32 (alloc!)
                 :v3u (alloc!) :pin-v3u (alloc!) :pin-u32 (alloc!)
                 :arr-u32 (alloc!) :st-u32 (alloc!) :psb-stu (alloc!) :psb-u32 (alloc!)
                 :arr-f32 (alloc!) :st-f32 (alloc!) :psb-stf (alloc!) :psb-f32 (alloc!)}
        v-gid   (alloc!)
        binds   (mapv (fn [idx kind] {:binding idx :kind kind :var-id (alloc!)})
                      (range (count binding-specs)) binding-specs)
        f-main  (alloc!)
        entry   (alloc!)]
    {:next-id next-id :alloc! alloc! :glsl glsl :types types
     :v-gid v-gid :bindings binds :f-main f-main :lbl-entry entry
     :consts-u32 (atom {}) :consts-f32 (atom {}) :consts-decls (atom [])
     :body (atom [])}))

(defn- spv-op [opcode args] (spirv/inst opcode args))
(defn- b-id! [b] ((:alloc! b)))
(defn- b-ty [b k] (get (:types b) k))
(defn- b-emit! [b opcode & args] (swap! (:body b) into (spv-op opcode args)) nil)

(defn- b-u32 [b n]
  (let [n (int n)]
    (or (get @(:consts-u32 b) n)
        (let [id (b-id! b)]
          (swap! (:consts-u32 b) assoc n id)
          (swap! (:consts-decls b) into (spv-op OP_CONSTANT [(b-ty b :u32) id n]))
          id))))

(defn- b-f32 [b x]
  (let [bits (spirv/f64->ieee754-f32-u32 (double x))]
    (or (get @(:consts-f32 b) bits)
        (let [id (b-id! b)]
          (swap! (:consts-f32 b) assoc bits id)
          (swap! (:consts-decls b) into (spv-op OP_CONSTANT [(b-ty b :f32) id bits]))
          id))))

(defn- b-bin [b op ty-k x y] (let [r (b-id! b)] (b-emit! b op (b-ty b ty-k) r x y) r))
(defn- b-un [b op ty-k x] (let [r (b-id! b)] (b-emit! b op (b-ty b ty-k) r x) r))
(defn- b-sel [b ty-k c a bv] (let [r (b-id! b)] (b-emit! b OP_SELECT (b-ty b ty-k) r c a bv) r))
(defn- b-glsl3 [b ext ty-k x y z] (let [r (b-id! b)] (b-emit! b OP_EXT_INST (b-ty b ty-k) r (:glsl b) ext x y z) r))

(defn- b-ssbo-load [b bind-idx idx-id]
  (let [bd (nth (:bindings b) bind-idx)
        ptr-k (if (= :f32 (:kind bd)) :psb-f32 :psb-u32)
        val-k (:kind bd)
        p (b-id! b)
        v (b-id! b)]
    (b-emit! b OP_ACCESS_CHAIN (b-ty b ptr-k) p (:var-id bd) (b-u32 b 0) idx-id)
    (b-emit! b OP_LOAD (b-ty b val-k) v p)
    v))

(defn- b-ssbo-store! [b bind-idx idx-id val-id]
  (let [bd (nth (:bindings b) bind-idx)
        ptr-k (if (= :f32 (:kind bd)) :psb-f32 :psb-u32)
        p (b-id! b)]
    (b-emit! b OP_ACCESS_CHAIN (b-ty b ptr-k) p (:var-id bd) (b-u32 b 0) idx-id)
    (b-emit! b OP_STORE p val-id)))

(defn finalize-spirv
  "Assemble and structurally validate a SPIR-V 1.3 GLCompute binary from builder `b`."
  [b local-x]
  (let [t (:types b)
        decs (vec (concat
                    (spv-op OP_DECORATE [(:v-gid b) 11 28])
                    (spv-op OP_DECORATE [(:arr-u32 t) 6 4])
                    (spv-op OP_MEMBER_DECORATE [(:st-u32 t) 0 35 0])
                    (spv-op OP_DECORATE [(:st-u32 t) 2])
                    (spv-op OP_DECORATE [(:arr-f32 t) 6 4])
                    (spv-op OP_MEMBER_DECORATE [(:st-f32 t) 0 35 0])
                    (spv-op OP_DECORATE [(:st-f32 t) 2])
                    (mapcat (fn [bd]
                              (concat (spv-op OP_DECORATE [(:var-id bd) 34 0])
                                      (spv-op OP_DECORATE [(:var-id bd) 33 (:binding bd)])))
                            (:bindings b))))
        type-decls (vec (concat
                          (spv-op OP_TYPE_VOID [(:void t)])
                          (spv-op OP_TYPE_FUNCTION [(:fn t) (:void t)])
                          (spv-op OP_TYPE_BOOL [(:bool t)])
                          (spv-op OP_TYPE_INT [(:u32 t) 32 0])
                          (spv-op OP_TYPE_FLOAT [(:f32 t) 32])
                          (spv-op OP_TYPE_VECTOR [(:v3u t) (:u32 t) 3])
                          (spv-op OP_TYPE_POINTER [(:pin-v3u t) 1 (:v3u t)])
                          (spv-op OP_TYPE_POINTER [(:pin-u32 t) 1 (:u32 t)])
                          (spv-op OP_TYPE_RT_ARRAY [(:arr-u32 t) (:u32 t)])
                          (spv-op OP_TYPE_STRUCT [(:st-u32 t) (:arr-u32 t)])
                          (spv-op OP_TYPE_POINTER [(:psb-stu t) 12 (:st-u32 t)])
                          (spv-op OP_TYPE_POINTER [(:psb-u32 t) 12 (:u32 t)])
                          (spv-op OP_TYPE_RT_ARRAY [(:arr-f32 t) (:f32 t)])
                          (spv-op OP_TYPE_STRUCT [(:st-f32 t) (:arr-f32 t)])
                          (spv-op OP_TYPE_POINTER [(:psb-stf t) 12 (:st-f32 t)])
                          (spv-op OP_TYPE_POINTER [(:psb-f32 t) 12 (:f32 t)])
                          @(:consts-decls b)
                          (spv-op OP_VARIABLE [(:pin-v3u t) (:v-gid b) 1])
                          (mapcat (fn [bd]
                                    (let [pt (if (= :f32 (:kind bd)) (:psb-stf t) (:psb-stu t))]
                                      (spv-op OP_VARIABLE [pt (:var-id bd) 12])))
                                  (:bindings b))))
        bound @(:next-id b)
        header [spirv/SPIRV_MAGIC spirv/SPIRV_VERSION_1_3 spirv/ENCHANT_GEN_ID bound 0]
        prolog (vec (concat
                      (spv-op OP_CAPABILITY [1])
                      (spv-op OP_EXT_INST_IMPORT (into [(:glsl b)] (spirv/encode-utf8-words "GLSL.std.450")))
                      (spv-op OP_MEMORY_MODEL [0 1])
                      (spv-op OP_ENTRY_POINT (into [5 (:f-main b)] (concat (spirv/encode-utf8-words "main") [(:v-gid b)])))
                      (spv-op OP_EXECUTION_MODE [(:f-main b) 17 local-x 1 1])))
        fn-words (vec (concat
                        (spv-op OP_FUNCTION [(:void t) (:f-main b) 0 (:fn t)])
                        (spv-op OP_LABEL [(:lbl-entry b)])
                        @(:body b)
                        (spv-op OP_RETURN [])
                        (spv-op OP_FUNCTION_END [])))
        words (vec (concat header prolog decs type-decls fn-words))
        bytes (spirv/words->le-bytes words)]
    {:words words
     :bytes bytes
     :local-x local-x
     :word-count (count words)
     :byte-len (* 4 (count words))
     :bound bound
     :validation (spirv/validate-words words)}))

(defn- lerp-argb-u32
  "Emit SPIR-V instructions to linearly interpolate two ARGB8888 u32 colors by f32 `t`."
  [b c0 c1 t-f]
  (let [m255 (b-u32 b 255)
        s8   (b-u32 b 8)
        s16  (b-u32 b 16)
        s24  (b-u32 b 24)
        ch   (fn [c shift]
               (let [sh (if (zero? shift) c (b-bin b OP_SHR :u32 c (b-u32 b shift)))]
                 (b-un b OP_CONVERT_U_TO_F :f32 (b-bin b OP_BIT_AND :u32 sh m255))))
        mixc (fn [shift]
               (let [a (ch c0 shift)
                     bv (ch c1 shift)
                     m (b-glsl3 b GLSL_FMIX :f32 a bv t-f)
                     cl (b-glsl3 b GLSL_FCLAMP :f32 m (b-f32 b 0.0) (b-f32 b 255.0))
                     u (b-un b OP_CONVERT_F_TO_U :u32 cl)]
                 (if (zero? shift) u (b-bin b OP_SHL :u32 u (b-u32 b shift)))))
        b-ch (mixc 0)
        g-ch (mixc 8)
        r-ch (mixc 16)
        a-ch (mixc 24)]
    (b-bin b OP_BIT_OR :u32 (b-bin b OP_BIT_OR :u32 a-ch r-ch) (b-bin b OP_BIT_OR :u32 g-ch b-ch))))

(defn compile-ui-quad-spirv
  "Compile the pure-Enchant SPIR-V 1.3 UI SDF compositor supporting rounded corners,
   borders, AND optional vertical/horizontal gradient end-colors!

   Quad ABI (`stride` u32 words per quad):
     8-word legacy: `[x, y, w, h, fill_argb, border_argb, border_w, radius]`
     12-word rich : adds `[fill2_argb, flags (bit0=grad, bit1=horiz, bit2=chamfer), opacity_u8, reserved]`."
  ([] (compile-ui-quad-spirv 64 8))
  ([local-x] (compile-ui-quad-spirv local-x 8))
  ([local-x stride]
   (let [b (create-spirv-builder [:u32 :u32 :u32])
         rich? (>= stride 12)
         c0 (b-u32 b 0) c1 (b-u32 b 1) c2 (b-u32 b 2) c3 (b-u32 b 3)
         c4 (b-u32 b 4) c5 (b-u32 b 5) c6 (b-u32 b 6) c7 (b-u32 b 7)
         c-stride (b-u32 b stride)
         p-gidx (b-id! b) gidx (b-id! b)
         _ (do (b-emit! b OP_ACCESS_CHAIN (b-ty b :pin-u32) p-gidx (:v-gid b) c0)
               (b-emit! b OP_LOAD (b-ty b :u32) gidx p-gidx))
         w   (b-ssbo-load b 1 c0)
         h   (b-ssbo-load b 1 c1)
         qn  (b-ssbo-load b 1 c2)
         clr (b-ssbo-load b 1 c3)
         total (b-bin b OP_IMUL :u32 w h)
         inb?  (b-bin b OP_ULT :bool gidx total)
         lbl-inb (b-id! b) lbl-hdr (b-id! b) lbl-body (b-id! b)
         lbl-box (b-id! b) lbl-cor (b-id! b) lbl-cin (b-id! b) lbl-caft (b-id! b)
         lbl-sed (b-id! b) lbl-qdn (b-id! b) lbl-cnt (b-id! b) lbl-exit (b-id! b) lbl-ret (b-id! b)
         phi-i (b-id! b) phi-col (b-id! b) phi-c-col (b-id! b) phi-q-col (b-id! b) phi-next-col (b-id! b)
         i-next (b-id! b)]
     (b-emit! b OP_SELECTION_MERGE lbl-ret 0)
     (b-emit! b OP_BRANCH_COND inb? lbl-inb lbl-ret)
     (b-emit! b OP_LABEL lbl-inb)
     (let [py (b-bin b OP_UDIV :u32 gidx w)
           px (b-bin b OP_UMOD :u32 gidx w)]
       (b-emit! b OP_BRANCH lbl-hdr)
       (b-emit! b OP_LABEL lbl-hdr)
       (b-emit! b OP_PHI (b-ty b :u32) phi-i c0 lbl-inb i-next lbl-cnt)
       (b-emit! b OP_PHI (b-ty b :u32) phi-col clr lbl-inb phi-next-col lbl-cnt)
       (let [i-lt (b-bin b OP_ULT :bool phi-i qn)]
         (b-emit! b OP_LOOP_MERGE lbl-exit lbl-cnt 0)
         (b-emit! b OP_BRANCH_COND i-lt lbl-body lbl-exit))
       (b-emit! b OP_LABEL lbl-body)
       (let [base (b-bin b OP_IMUL :u32 phi-i c-stride)
             qx (b-ssbo-load b 2 (b-bin b OP_IADD :u32 base c0))
             qy (b-ssbo-load b 2 (b-bin b OP_IADD :u32 base c1))
             qw (b-ssbo-load b 2 (b-bin b OP_IADD :u32 base c2))
             qh (b-ssbo-load b 2 (b-bin b OP_IADD :u32 base c3))
             fl0 (b-ssbo-load b 2 (b-bin b OP_IADD :u32 base c4))
             bd (b-ssbo-load b 2 (b-bin b OP_IADD :u32 base c5))
             bw (b-ssbo-load b 2 (b-bin b OP_IADD :u32 base c6))
             rd (b-ssbo-load b 2 (b-bin b OP_IADD :u32 base c7))
             qx2 (b-bin b OP_IADD :u32 qx qw)
             qy2 (b-bin b OP_IADD :u32 qy qh)
             in-box? (b-bin b OP_LOGICAL_AND :bool
                            (b-bin b OP_LOGICAL_AND :bool (b-bin b OP_UGE :bool px qx) (b-bin b OP_ULT :bool px qx2))
                            (b-bin b OP_LOGICAL_AND :bool (b-bin b OP_UGE :bool py qy) (b-bin b OP_ULT :bool py qy2)))]
         (b-emit! b OP_SELECTION_MERGE lbl-cnt 0)
         (b-emit! b OP_BRANCH_COND in-box? lbl-box lbl-cnt)
         (b-emit! b OP_LABEL lbl-box)
         (let [lx (b-bin b OP_ISUB :u32 px qx)
               rx (b-bin b OP_ISUB :u32 (b-bin b OP_ISUB :u32 qx2 c1) px)
               mx (b-sel b :u32 (b-bin b OP_ULT :bool lx rx) lx rx)
               ty (b-bin b OP_ISUB :u32 py qy)
               by (b-bin b OP_ISUB :u32 (b-bin b OP_ISUB :u32 qy2 c1) py)
               my (b-sel b :u32 (b-bin b OP_ULT :bool ty by) ty by)
               fl (if rich?
                    (let [fl2 (b-ssbo-load b 2 (b-bin b OP_IADD :u32 base (b-u32 b 8)))
                          flags (b-ssbo-load b 2 (b-bin b OP_IADD :u32 base (b-u32 b 9)))
                          has-grad? (b-bin b OP_INOT_EQUAL :bool (b-bin b OP_BIT_AND :u32 flags c1) c0)
                          horiz? (b-bin b OP_INOT_EQUAL :bool (b-bin b OP_BIT_AND :u32 flags c2) c0)
                          num-u (b-sel b :u32 horiz? lx ty)
                          den-u (b-sel b :u32 horiz? qw qh)
                          t-f (b-bin b OP_FDIV :f32
                                     (b-un b OP_CONVERT_U_TO_F :f32 num-u)
                                     (b-glsl3 b GLSL_FCLAMP :f32 (b-un b OP_CONVERT_U_TO_F :f32 den-u) (b-f32 b 1.0) (b-f32 b 16384.0)))
                          grad-col (lerp-argb-u32 b fl0 fl2 t-f)]
                      (b-sel b :u32 has-grad? grad-col fl0))
                    fl0)
               corner? (b-bin b OP_LOGICAL_AND :bool (b-bin b OP_ULT :bool mx rd) (b-bin b OP_ULT :bool my rd))]
           (b-emit! b OP_SELECTION_MERGE lbl-qdn 0)
           (b-emit! b OP_BRANCH_COND corner? lbl-cor lbl-sed)
           ;; Corner SDF
           (b-emit! b OP_LABEL lbl-cor)
           (let [dx (b-bin b OP_ISUB :u32 rd mx)
                 dy (b-bin b OP_ISUB :u32 rd my)
                 d2 (b-bin b OP_IADD :u32 (b-bin b OP_IMUL :u32 dx dx) (b-bin b OP_IMUL :u32 dy dy))
                 r2 (b-bin b OP_IMUL :u32 rd rd)
                 in-rad? (b-bin b OP_ULE :bool d2 r2)]
             (b-emit! b OP_SELECTION_MERGE lbl-caft 0)
             (b-emit! b OP_BRANCH_COND in-rad? lbl-cin lbl-caft)
             (b-emit! b OP_LABEL lbl-cin)
             (let [rmb (b-bin b OP_ISUB :u32 rd bw)
                   c-bdr? (b-bin b OP_LOGICAL_AND :bool
                                 (b-bin b OP_UGT :bool bw c0)
                                 (b-bin b OP_LOGICAL_OR :bool
                                        (b-bin b OP_ULE :bool rd bw)
                                        (b-bin b OP_UGE :bool d2 (b-bin b OP_IMUL :u32 rmb rmb))))
                   c-use-bd (b-bin b OP_LOGICAL_AND :bool c-bdr? (b-bin b OP_INOT_EQUAL :bool bd c0))
                   c-pick-fl (b-sel b :u32 (b-bin b OP_INOT_EQUAL :bool fl c0) fl phi-col)
                   c-col (b-sel b :u32 c-use-bd bd c-pick-fl)]
               (b-emit! b OP_BRANCH lbl-caft)
               (b-emit! b OP_LABEL lbl-caft)
               (b-emit! b OP_PHI (b-ty b :u32) phi-c-col phi-col lbl-cor c-col lbl-cin)
               (b-emit! b OP_BRANCH lbl-qdn)))
           ;; Straight edge
           (b-emit! b OP_LABEL lbl-sed)
           (let [s-bdr? (b-bin b OP_LOGICAL_AND :bool
                               (b-bin b OP_UGT :bool bw c0)
                               (b-bin b OP_LOGICAL_OR :bool (b-bin b OP_ULT :bool mx bw) (b-bin b OP_ULT :bool my bw)))
                 s-use-bd (b-bin b OP_LOGICAL_AND :bool s-bdr? (b-bin b OP_INOT_EQUAL :bool bd c0))
                 s-pick-fl (b-sel b :u32 (b-bin b OP_INOT_EQUAL :bool fl c0) fl phi-col)
                 s-col (b-sel b :u32 s-use-bd bd s-pick-fl)]
             (b-emit! b OP_BRANCH lbl-qdn)
             (b-emit! b OP_LABEL lbl-qdn)
             (b-emit! b OP_PHI (b-ty b :u32) phi-q-col phi-c-col lbl-caft s-col lbl-sed)
             (b-emit! b OP_BRANCH lbl-cnt))
           ;; Loop continue & exit
           (b-emit! b OP_LABEL lbl-cnt)
           (b-emit! b OP_PHI (b-ty b :u32) phi-next-col phi-col lbl-body phi-q-col lbl-qdn)
           (b-emit! b OP_IADD (b-ty b :u32) i-next phi-i c1)
           (b-emit! b OP_BRANCH lbl-hdr)
           (b-emit! b OP_LABEL lbl-exit)
           (b-ssbo-store! b 0 gidx phi-col)
           (b-emit! b OP_BRANCH lbl-ret)
           (b-emit! b OP_LABEL lbl-ret))))
     (assoc (finalize-spirv b local-x) :stride stride))))
