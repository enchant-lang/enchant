(ns gaming.render.batch
  "On-demand WebGL2 / GLES 3.00 batch IR, compiler & adapter for static and instanced
   textured 3D scenes.

   The caller owns the canvas, scheduling and camera. No game loop or HUD.
   Supports:
     - Declarative vertex & instance layouts with machine-checked `ec prove` laws
     - Pure-Enchant vertex + fragment shader programs via `compute.shader/compile-program`
       with compile-time attribute/varying/uniform/sampler interface verification
     - Typed uniform maps, indexed & instanced drawing, multi-texture slots,
       VAO isolation for multi-batch compositing, binary IEEE-754 f32/u16/u32 wire
       encoding, live shader/buffer hot-swap, and clean `dispose()` lifecycle
     - Pure-Enchant `pack-vertices`, `merge-batches`, `atlas-quad` (`ui.render.engine.atlas`),
       `inspect-batch` (moldable REPL inspection), and column-major 3D `mat4` camera helpers."
  (:require [clojure.string :as str]
            [compute.model.onnx :as onnx]
            [compute.shader :as cshader]
            [ec.data.json :as json]))

;; ── Validation & Error Helpers ──────────────────────────────────────────────

(def ^:private F32-MAX 3.40282346e38)

(defn- fail! [msg data]
  (throw (ex-info msg data)))

(defn- safe-quot [a b]
  (if (= b 0) 0 (quot a b)))

(defn- safe-mod [a b]
  (if (= b 0) 1 (mod a b)))

(defn- safe-div [a b label]
  (let [d (double b)]
    (if (= d 0)
      (fail! (str "Division by zero in " label) {:kind :degenerate-projection :field label})
      (/ (double a) d))))

(defn- glsl-ident [x]
  (cond
    (string? x) (when (pos? (count x)) x)
    (keyword? x) (let [s (str/replace (name x) "-" "_")]
                   (when (pos? (count s)) s))
    (symbol? x) (let [s (str/replace (name x) "-" "_")]
                  (when (pos? (count s)) s))
    :else nil))

(defn- non-empty-str? [s]
  (and (string? s) (pos? (count s))))

(defn- finite-f32? [x]
  (and (number? x) (= x x) (<= (- F32-MAX) x F32-MAX)))

(def ^:private type->width
  {:f32 1 :float 1 :vec2 2 :vec3 3 :vec4 4})

(def ^:private uniform-types
  #{:f32 :i32 :vec2 :vec3 :vec4 :mat3 :mat4})

(defn- canonical-uniform-type [t]
  (case t
    (:f32 :float) :f32
    (:i32 :int) :i32
    t))

;; ── Pure Provable Layout Laws (`ec prove` / `dev.verify.affine`) ────────────

(defn law-stride-4x
  "Every float32 attribute layout stride is exactly 4 times the total float width."
  [w0 w1 w2]
  (= (+ (* 4 w0) (* 4 w1) (* 4 w2)) (* 4 (+ w0 w1 w2))))

(defn law-offset-advances
  "Interleaving a vec3 attribute (12 bytes) strictly advances the next byte offset."
  [off]
  (< off (+ off 12)))

(defn law-triangle-bytes-exact
  "An interleaved triangle of 3 vertices with `w` floats each occupies `12 * w` bytes."
  [w]
  (= (* 3 (* 4 w)) (* 12 w)))

;; ── Layout, Uniforms, Textures & Render State Specs ─────────────────────────

(defn- parse-attr-width [w]
  (cond
    (and (integer? w) (<= 1 w 4)) w
    (keyword? w) (get type->width w)
    :else nil))

(defn layout
  "Compile ordered `[attribute-name float-count-or-type]` pairs (e.g. `[[:a_pos 3] [:a_uv :vec2]]`
   or `[[\"point\" 3] [\"uv\" 2]]`) to byte offsets.
   Rejects duplicate names, invalid component widths, and strides outside the portable
   255-byte WebGL range."
  [attributes]
  (when-not (and (vector? attributes) (seq attributes))
    (fail! "Expected non-empty vector of attribute descriptors"
           {:kind :invalid-layout :attributes attributes}))
  (let [parsed (mapv (fn [entry]
                       (when-not (and (vector? entry) (= 2 (count entry)))
                         (fail! "Each attribute must be a [name width] pair"
                                {:kind :invalid-attribute :entry entry}))
                       (let [nm (glsl-ident (first entry))
                             w  (parse-attr-width (second entry))]
                         (when-not (and nm w)
                           (fail! "Expected valid attribute name and width in 1..4"
                                  {:kind :invalid-attribute :entry entry}))
                         [nm w]))
                     attributes)
        names (mapv first parsed)]
    (when-not (= (count names) (count (set names)))
      (fail! "Duplicate vertex attribute names"
             {:kind :duplicate-attribute :names names}))
    (let [sizes  (mapv #(* 4 (second %)) parsed)
          stride (reduce + sizes)]
      (when (> stride 255)
        (fail! "Vertex stride exceeds portable 255-byte WebGL limit"
               {:kind :stride-overflow :stride stride :max 255}))
      {:stride stride
       :floats (quot stride 4)
       :attributes (mapv (fn [[nm n] offset]
                           {:name nm :size n :offset offset})
                         parsed
                         (reductions + 0 sizes))})))

(defn uniforms-spec
  "Normalize uniform descriptors into `[{:name \"...\" :type :mat4} ...]`.
   Accepts:
     - typed vector: `[[:u_mvp :mat4] [:u_viewport :vec2] [:u_sun :vec4]]`
     - typed map:    `{:u_mvp :mat4 :u_viewport :vec2}`
     - legacy 3-string vector: `[\"camera\" \"viewport\" \"daylight\"]` -> `[:mat4 :vec2 :vec4]`."
  [uniforms]
  (cond
    (nil? uniforms) []

    (map? uniforms)
    (uniforms-spec (mapv (fn [[k v]] [k v]) uniforms))

    (and (vector? uniforms) (empty? uniforms)) []

    ;; Legacy 3-name shorthand from PR #122: [mat4, vec2, vec4]
    (and (vector? uniforms) (every? #(or (string? %) (keyword? %) (symbol? %)) uniforms))
    (do
      (when-not (= 3 (count uniforms))
        (fail! "Untyped uniform shorthand requires exactly 3 names [mat4 vec2 vec4]; use [name type] pairs for arbitrary uniforms"
               {:kind :invalid-uniforms :uniforms uniforms}))
      (uniforms-spec [[(nth uniforms 0) :mat4]
                      [(nth uniforms 1) :vec2]
                      [(nth uniforms 2) :vec4]]))

    (vector? uniforms)
    (let [parsed (mapv (fn [entry]
                         (cond
                           (and (vector? entry) (= 2 (count entry)))
                           (let [[a b] entry
                                 ;; Accept either [name type] or [type name] (from compute.shader)
                                 [nm ty] (if (contains? uniform-types (canonical-uniform-type a))
                                           [(glsl-ident b) (canonical-uniform-type a)]
                                           [(glsl-ident a) (canonical-uniform-type b)])]
                             (when-not (and nm (contains? uniform-types ty))
                               (fail! "Invalid uniform descriptor"
                                      {:kind :invalid-uniform :entry entry}))
                             {:name nm :type ty})

                           (map? entry)
                           (let [nm (glsl-ident (:name entry))
                                 ty (canonical-uniform-type (:type entry))]
                             (when-not (and nm (contains? uniform-types ty))
                               (fail! "Invalid uniform descriptor map"
                                      {:kind :invalid-uniform :entry entry}))
                             {:name nm :type ty})

                           :else
                           (fail! "Expected [name type] or {:name :type} uniform entry"
                                  {:kind :invalid-uniform :entry entry})))
                       uniforms)
          names (mapv :name parsed)]
      (when-not (= (count names) (count (set names)))
        (fail! "Duplicate uniform names" {:kind :duplicate-uniform :names names}))
      parsed)

    :else
    (fail! "Expected vector or map of uniform descriptors"
           {:kind :invalid-uniforms :uniforms uniforms})))

(defn textures-spec
  "Normalize texture bindings into `[{:uniform \"u_atlas\" :url \"...\" :unit 0} ...]`.
   Accepts `nil`/`[]`, a single URL string (shorthand for unit 0 `u_atlas`), or a
   vector of `{:uniform :url :unit?}` maps."
  [textures]
  (cond
    (nil? textures) []
    (non-empty-str? textures) [{:uniform "u_atlas" :url textures :unit 0}]
    (vector? textures)
    (let [parsed (mapv (fn [idx entry]
                         (cond
                           (non-empty-str? entry)
                           {:uniform (if (zero? idx) "u_atlas" (str "u_tex" idx))
                            :url entry
                            :unit idx}

                           (map? entry)
                           (let [u (glsl-ident (or (:uniform entry) (if (zero? idx) "u_atlas" (str "u_tex" idx))))
                                 url (:url entry)
                                 unit (if (contains? entry :unit) (:unit entry) idx)]
                             (when-not (and u (non-empty-str? url) (integer? unit) (<= 0 unit 7))
                               (fail! "Invalid texture binding (need :uniform, non-empty :url, :unit in 0..7)"
                                      {:kind :invalid-texture :entry entry}))
                             {:uniform u :url url :unit unit})

                           :else
                           (fail! "Invalid texture entry" {:kind :invalid-texture :entry entry})))
                       (range (count textures))
                       textures)
          units (mapv :unit parsed)
          unames (mapv :uniform parsed)]
      (when-not (= (count units) (count (set units)))
        (fail! "Duplicate texture unit" {:kind :duplicate-texture-unit :units units}))
      (when-not (= (count unames) (count (set unames)))
        (fail! "Duplicate texture uniform name" {:kind :duplicate-texture-uniform :uniforms unames}))
      parsed)
    :else
    (fail! "Expected texture URL string or vector of texture bindings"
           {:kind :invalid-textures :textures textures})))

(def ^:private DEFAULT-STATE
  {:cull :back
   :depth :lequal
   :blend :alpha
   :clear [0.0 0.0 0.0 0.0]
   :topology :triangles})

(defn- normalize-state [opts]
  (let [s (merge DEFAULT-STATE (or opts {}))
        allowed-keys #{:cull :depth :blend :clear :topology}]
    (doseq [k (keys s)]
      (when-not (contains? allowed-keys k)
        (fail! (str "Unknown render state option: " k) {:kind :unknown-state-option :key k})))
    (when-not (contains? #{:back :front :none} (:cull s))
      (fail! "Invalid :cull mode (expected :back, :front, or :none)" {:kind :invalid-state :cull (:cull s)}))
    (when-not (contains? #{:lequal :less :read-only :none} (:depth s))
      (fail! "Invalid :depth mode (expected :lequal, :less, :read-only, or :none)" {:kind :invalid-state :depth (:depth s)}))
    (when-not (contains? #{:alpha :premultiplied :additive :none} (:blend s))
      (fail! "Invalid :blend mode (expected :alpha, :premultiplied, :additive, or :none)" {:kind :invalid-state :blend (:blend s)}))
    (when-not (contains? #{:triangles :lines :points} (:topology s))
      (fail! "Invalid :topology (expected :triangles, :lines, or :points)" {:kind :invalid-state :topology (:topology s)}))
    (let [clr (:clear s)]
      (when-not (or (nil? clr) (= false clr)
                    (and (vector? clr) (= 4 (count clr)) (every? finite-f32? clr)))
        (fail! "Invalid :clear color (expected nil, false, or [r g b a] floats)"
               {:kind :invalid-state :clear clr})))
    s))

(def ^:private DEFAULT-SAMPLER
  {:filter :linear-mipmap
   :wrap :clamp
   :flip-y? false
   :anisotropy 4})

(defn- normalize-sampler [opts]
  (let [s (merge DEFAULT-SAMPLER (or opts {}))
        allowed-keys #{:filter :wrap :flip-y? :anisotropy}]
    (doseq [k (keys s)]
      (when-not (contains? allowed-keys k)
        (fail! (str "Unknown sampler option: " k) {:kind :unknown-sampler-option :key k})))
    (when-not (contains? #{:linear-mipmap :linear :nearest} (:filter s))
      (fail! "Invalid sampler :filter (expected :linear-mipmap, :linear, or :nearest)"
             {:kind :invalid-sampler :filter (:filter s)}))
    (when-not (contains? #{:clamp :repeat :mirror} (:wrap s))
      (fail! "Invalid sampler :wrap (expected :clamp, :repeat, or :mirror)"
             {:kind :invalid-sampler :wrap (:wrap s)}))
    (when-not (boolean? (:flip-y? s))
      (fail! "Sampler :flip-y? must be boolean" {:kind :invalid-sampler :flip-y? (:flip-y? s)}))
    (when-not (and (integer? (:anisotropy s)) (<= 0 (:anisotropy s) 16))
      (fail! "Sampler :anisotropy must be an integer in 0..16"
             {:kind :invalid-sampler :anisotropy (:anisotropy s)}))
    s))

;; ── Pure-Enchant Binary Wire Encoders (IEEE-754 f32, u16, u32) ──────────────

(defn encode-f32-b64
  "Pack a sequence of numbers into a base64-encoded little-endian IEEE-754 float32 buffer."
  [xs]
  (ec.io.crypto/b64-encode (onnx/encode-f32-le xs)))

(defn encode-u16-b64
  "Pack unsigned 16-bit integer indices into a base64-encoded little-endian Uint16 buffer."
  [xs]
  (let [bytes (reduce (fn [acc x]
                        (let [n (int x)]
                          (when (or (< n 0) (> n 65535))
                            (fail! "u16 index out of range 0..65535" {:kind :index-overflow :value x}))
                          (conj acc (bit-and n 255) (bit-and (bit-shift-right n 8) 255))))
                      []
                      xs)]
    (ec.io.crypto/b64-encode (ec.data.bytes/from-iolist (to-list bytes)))))

(defn encode-u32-b64
  "Pack unsigned 32-bit integer indices into a base64-encoded little-endian Uint32 buffer."
  [xs]
  (let [bytes (reduce (fn [acc x]
                        (let [n (int x)]
                          (when (or (< n 0) (> n 4294967295))
                            (fail! "u32 index out of range" {:kind :index-overflow :value x}))
                          (conj acc
                                (bit-and n 255)
                                (bit-and (bit-shift-right n 8) 255)
                                (bit-and (bit-shift-right n 16) 255)
                                (bit-and (bit-shift-right n 24) 255))))
                      []
                      xs)]
    (ec.io.crypto/b64-encode (ec.data.bytes/from-iolist (to-list bytes)))))

;; ── Pure-Enchant Geometry Packing, Bounds, Atlas Interop & Merging ──────────

(defn pack-vertices
  "Pack structured vertex maps (e.g. `[{:a_pos [x y z] :a_uv [u v]}]`) or vectors of
   attribute values into an interleaved flat float vector matching `layout-spec`."
  [layout-spec verts]
  (let [spec (if (map? layout-spec) layout-spec (layout layout-spec))
        attrs (:attributes spec)]
    (when-not (and (sequential? verts) (seq verts))
      (fail! "Expected non-empty sequence of vertices to pack" {:kind :empty-vertices}))
    (reduce
      (fn [acc v]
        (cond
          (map? v)
          (reduce (fn [a {:keys [name size]}]
                    (let [val (or (get v (keyword name))
                                  (get v (keyword (str/replace name "_" "-")))
                                  (get v name))]
                      (cond
                        (and (= 1 size) (number? val))
                        (conj a (double val))

                        (and (vector? val) (= size (count val)))
                        (into a (map double val))

                        :else
                        (fail! (str "Vertex missing or mis-sized attribute '" name "' (expected " size " floats)")
                               {:kind :pack-vertex-mismatch :attribute name :expected size :got val}))))
                  acc
                  attrs)

          (vector? v)
          (if (= (count v) (:floats spec))
            (into acc (map double v))
            (reduce (fn [a [{:keys [name size]} val]]
                      (cond
                        (and (= 1 size) (number? val)) (conj a (double val))
                        (and (vector? val) (= size (count val))) (into a (map double val))
                        :else (fail! (str "Positional vertex attribute '" name "' expects " size " floats")
                                     {:kind :pack-vertex-mismatch :attribute name :expected size :got val})))
                    acc
                    (map vector attrs v)))

          :else
          (fail! "Vertex must be a map or vector" {:kind :invalid-vertex :vertex v})))
      []
      verts)))

(defn compute-bounds
  "Compute axis-aligned bounding box `{:min [...] :max [...] :center [...] :radius r}`
   over the first attribute (position) of an interleaved vertex vector."
  [layout-spec vertices]
  (let [spec (if (map? layout-spec) layout-spec (layout layout-spec))
        width (:floats spec)
        pos-attr (first (:attributes spec))
        dims (min 3 (:size pos-attr))
        n (safe-quot (count vertices) width)]
    (when (zero? n)
      (fail! "Cannot compute bounds of empty vertex buffer" {:kind :empty-vertices}))
    (let [init-v (mapv #(double (nth vertices %)) (range dims))
          [mn mx] (loop [i 1 mn init-v mx init-v]
                    (if (>= i n)
                      [mn mx]
                      (let [base (* i width)]
                        (recur (inc i)
                               (mapv (fn [d] (min (nth mn d) (double (nth vertices (+ base d))))) (range dims))
                               (mapv (fn [d] (max (nth mx d) (double (nth vertices (+ base d))))) (range dims))))))
          center (mapv (fn [d] (* 0.5 (+ (nth mn d) (nth mx d)))) (range dims))
          ext2 (reduce + (mapv (fn [d]
                                 (let [h (* 0.5 (- (nth mx d) (nth mn d)))]
                                   (* h h)))
                               (range dims)))]
      {:min mn :max mx :center center :radius (ec.math/sqrt ext2)})))

(defn atlas-quad
  "Build an indexed 2-triangle quad from a `ui.render.engine.atlas/pack` entry
   `{:uv [u0 v0 u1 v1]}` and 4 counter-clockwise 3D corner points `[p0 p1 p2 p3]`.
   Returns `{:vertices [...] :indices [0 1 2 0 2 3]}` ready for `pack-vertices`."
  ([atlas-entry p0 p1 p2 p3]
   (atlas-quad atlas-entry p0 p1 p2 p3 [0.0 1.0 0.0]))
  ([atlas-entry p0 p1 p2 p3 normal]
   (let [[u0 v0 u1 v1] (:uv atlas-entry)]
     (when-not (and (vector? (:uv atlas-entry)) (= 4 (count (:uv atlas-entry))))
       (fail! "Expected atlas entry with :uv [u0 v0 u1 v1]" {:kind :invalid-atlas-entry :entry atlas-entry}))
     {:vertices [{:a_pos p0 :a_norm normal :a_uv [u0 v1]}
                 {:a_pos p1 :a_norm normal :a_uv [u1 v1]}
                 {:a_pos p2 :a_norm normal :a_uv [u1 v0]}
                 {:a_pos p3 :a_norm normal :a_uv [u0 v0]}]
      :indices [0 1 2 0 2 3]})))

;; ── Pure-Enchant Built-In Shader Programs (`compute.shader`) ────────────────

(def ^:private aces-tonemap-fn
  {:name 'ec_tone_map
   :returns :vec3
   :params [[:vec3 'x]]
   :stmts [[:return [:clamp [:/ [:* 'x [:+ [:* 'x 2.51] 0.03]]
                                [:+ [:* 'x [:+ [:* 'x 2.43] 0.59]] 0.14]]
                            0.0 1.0]]]})

(defn unlit-atlas-program
  "Pure-Enchant unlit textured shader program compiled through `compute.shader/compile-program`."
  []
  (cshader/compile-program
    {:name :batch-unlit-atlas
     :vertex
     {:attributes [[:vec3 'a_pos] [:vec2 'a_uv]]
      :outputs    [[:vec2 'v_uv]]
      :uniforms   [[:mat4 'u_mvp]]
      :stmts      [[:set 'v_uv 'a_uv]
                   [:set-position [:* 'u_mvp [:vec4 'a_pos 1.0]]]]}
     :fragment
     {:inputs   [[:vec2 'v_uv]]
      :uniforms [[:vec4 'u_tint]]
      :textures ['u_atlas]
      :stmts    [[:def :vec4 'tex [:sample 'u_atlas 'v_uv]]
                 [:discard-if [:< [:swizzle 'tex :a] 0.02]]
                 [:return-color [:* 'tex 'u_tint]]]}}))

(defn lit-atlas-program
  "Pure-Enchant directional sunlight + hemisphere GI + optional normal-map + aerial fog
   shader program compiled via `compute.shader/compile-program`.
   Attributes: `[[:a_pos 3] [:a_norm 3] [:a_uv 2]]`.
   Uniforms: `u_mvp` (`:mat4`), `u_sun_dir` (`:vec3`), `u_sun_color` (`:vec3`),
   `u_sky_color` (`:vec3`), `u_ground_color` (`:vec3`), `u_fog_color` (`:vec4` rgb+density).
   Textures: `u_atlas` (albedo), `u_normal` (tangent-space normal map)."
  []
  (cshader/compile-program
    {:name :batch-lit-atlas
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
      :uniforms [[:vec3 'u_sun_dir]
                 [:vec3 'u_sun_color]
                 [:vec3 'u_sky_color]
                 [:vec3 'u_ground_color]
                 [:vec4 'u_fog_color]]
      :textures ['u_atlas 'u_normal]
      :fns      [aces-tonemap-fn]
      :stmts
      [[:def :vec4 'alb [:sample 'u_atlas 'v_uv]]
       [:discard-if [:< [:swizzle 'alb :a] 0.05]]
       [:def :vec3 'nmap [:- [:* [:swizzle [:sample 'u_normal 'v_uv] :rgb] 2.0] [:vec3 1.0 1.0 1.0]]]
       [:def :vec3 'n [:normalize [:+ 'v_norm [:* 'nmap 0.28]]]]
       [:def :vec3 'l [:normalize 'u_sun_dir]]
       [:def :f32 'ndl [:max 0.0 [:dot 'n 'l]]]
       [:def :f32 'hemi_t [:clamp [:+ [:* [:swizzle 'n :y] 0.5] 0.5] 0.0 1.0]]
       [:def :vec3 'hemi [:mix 'u_ground_color 'u_sky_color 'hemi_t]]
       [:def :vec3 'lit [:* [:swizzle 'alb :rgb] [:+ [:* 'hemi 0.65] [:* 'u_sun_color [:+ 0.18 [:* 'ndl 0.92]]]]]]
       [:def :f32 'dist [:length 'v_world]]
       [:def :f32 'fog [:clamp [:- 1.0 [:exp [:* [:- [:swizzle 'u_fog_color :w]] [:* 'dist 'dist]]]] 0.0 0.85]]
       [:def :vec3 'out_rgb [:ec_tone_map [:mix 'lit [:swizzle 'u_fog_color :rgb] 'fog]]]
       [:return-color [:vec4 'out_rgb [:swizzle 'alb :a]]]]}}))

(defn instanced-lit-program
  "Pure-Enchant instanced lit shader program compiled via `compute.shader/compile-program`.
   Per-vertex attributes: `[[:a_pos 3] [:a_norm 3] [:a_uv 2]]`.
   Per-instance attributes (divisor 1): `[[:i_offset 3] [:i_scale_rot 2] [:i_tint 3]]`
   where `i_scale_rot = [scale, yaw-radians]`."
  []
  (cshader/compile-program
    {:name :batch-instanced-lit
     :vertex
     {:attributes [[:vec3 'a_pos] [:vec3 'a_norm] [:vec2 'a_uv]
                   [:vec3 'i_offset] [:vec2 'i_scale_rot] [:vec3 'i_tint]]
      :outputs    [[:vec3 'v_world] [:vec3 'v_norm] [:vec2 'v_uv] [:vec3 'v_tint]]
      :uniforms   [[:mat4 'u_mvp]]
      :stmts
      [[:def :f32 'sc [:swizzle 'i_scale_rot :x]]
       [:def :f32 'ang [:swizzle 'i_scale_rot :y]]
       [:def :f32 'ca [:cos 'ang]]
       [:def :f32 'sa [:sin 'ang]]
       [:def :vec3 'rp [:vec3 [:- [:* [:swizzle 'a_pos :x] 'ca] [:* [:swizzle 'a_pos :z] 'sa]]
                              [:swizzle 'a_pos :y]
                              [:+ [:* [:swizzle 'a_pos :x] 'sa] [:* [:swizzle 'a_pos :z] 'ca]]]]
       [:def :vec3 'rn [:vec3 [:- [:* [:swizzle 'a_norm :x] 'ca] [:* [:swizzle 'a_norm :z] 'sa]]
                              [:swizzle 'a_norm :y]
                              [:+ [:* [:swizzle 'a_norm :x] 'sa] [:* [:swizzle 'a_norm :z] 'ca]]]]
       [:def :vec3 'wp [:+ [:* 'rp 'sc] 'i_offset]]
       [:set 'v_world 'wp]
       [:set 'v_norm [:normalize 'rn]]
       [:set 'v_uv 'a_uv]
       [:set 'v_tint 'i_tint]
       [:set-position [:* 'u_mvp [:vec4 'wp 1.0]]]]}
     :fragment
     {:inputs   [[:vec3 'v_world] [:vec3 'v_norm] [:vec2 'v_uv] [:vec3 'v_tint]]
      :uniforms [[:vec3 'u_sun_dir]
                 [:vec3 'u_sun_color]
                 [:vec3 'u_sky_color]
                 [:vec3 'u_ground_color]
                 [:vec4 'u_fog_color]]
      :textures ['u_atlas]
      :fns      [aces-tonemap-fn]
      :stmts
      [[:def :vec4 'alb [:sample 'u_atlas 'v_uv]]
       [:discard-if [:< [:swizzle 'alb :a] 0.05]]
       [:def :vec3 'n [:normalize 'v_norm]]
       [:def :vec3 'l [:normalize 'u_sun_dir]]
       [:def :f32 'ndl [:max 0.0 [:dot 'n 'l]]]
       [:def :f32 'hemi_t [:clamp [:+ [:* [:swizzle 'n :y] 0.5] 0.5] 0.0 1.0]]
       [:def :vec3 'hemi [:mix 'u_ground_color 'u_sky_color 'hemi_t]]
       [:def :vec3 'base [:* [:swizzle 'alb :rgb] 'v_tint]]
       [:def :vec3 'lit [:* 'base [:+ [:* 'hemi 0.68] [:* 'u_sun_color [:+ 0.16 [:* 'ndl 0.92]]]]]]
       [:def :f32 'dist [:length 'v_world]]
       [:def :f32 'fog [:clamp [:- 1.0 [:exp [:* [:- [:swizzle 'u_fog_color :w]] [:* 'dist 'dist]]]] 0.0 0.85]]
       [:return-color [:vec4 [:ec_tone_map [:mix 'lit [:swizzle 'u_fog_color :rgb] 'fog]] [:swizzle 'alb :a]]]]}}))

;; ── Compile-Time Shader/Layout Interface Verification ───────────────────────

(defn- resolve-shaders [spec]
  (cond
    (:program spec)
    (let [p (:program spec)
          compiled (if (and (map? (:vertex p)) (string? (get-in p [:vertex :glsl]))
                            (map? (:fragment p)) (string? (get-in p [:fragment :glsl])))
                     p
                     (cshader/compile-program p))]
      {:vertex (get-in compiled [:vertex :glsl])
       :fragment (get-in compiled [:fragment :glsl])
       :program compiled})

    (and (map? (:vertex spec)) (map? (:fragment spec)))
    (let [compiled (cshader/compile-program {:vertex (:vertex spec) :fragment (:fragment spec)})]
      {:vertex (get-in compiled [:vertex :glsl])
       :fragment (get-in compiled [:fragment :glsl])
       :program compiled})

    :else
    (let [vs (if (map? (:vertex spec)) (:glsl (:vertex spec)) (:vertex spec))
          fs (if (map? (:fragment spec)) (:glsl (:fragment spec)) (:fragment spec))]
      (when-not (and (non-empty-str? vs) (non-empty-str? fs))
        (fail! "Missing vertex or fragment shader source" {:kind :missing-shader}))
      {:vertex vs :fragment fs :program nil})))

(defn- verify-program-interface! [prog v-layout i-layout uniforms textures]
  (when prog
    (let [all-attrs (into {}
                          (map (fn [{:keys [name size]}] [name size])
                               (concat (:attributes v-layout)
                                       (when i-layout (:attributes i-layout)))))
          prog-unifs (into {} (map (fn [[t n]] [n t]) (:uniforms prog)))
          prog-texs  (set (:textures prog))]
      (doseq [[atype aname] (:attributes prog)]
        (let [expected-w (get type->width atype)
              actual-w   (get all-attrs aname)]
          (when-not actual-w
            (fail! (str "Program vertex attribute '" aname "' is missing from batch layout")
                   {:kind :layout-program-mismatch :attribute aname :expected-width expected-w}))
          (when (and expected-w (not= expected-w actual-w))
            (fail! (str "Attribute '" aname "' width mismatch: shader expects " expected-w
                        " floats (" atype "), layout supplies " actual-w)
                   {:kind :layout-program-mismatch :attribute aname
                    :shader-type atype :expected-width expected-w :actual-width actual-w}))))
      (doseq [{:keys [name type]} uniforms]
        (when-let [pt (get prog-unifs name)]
          (when-not (= pt type)
            (fail! (str "Uniform '" name "' type mismatch: shader declares " pt ", batch supplies " type)
                   {:kind :uniform-program-mismatch :uniform name :shader-type pt :batch-type type}))))
      (when (seq prog-texs)
        (doseq [{:keys [uniform]} textures]
          (when-not (contains? prog-texs uniform)
            (fail! (str "Texture binding '" uniform "' is not declared in shader program")
                   {:kind :texture-program-mismatch :uniform uniform :declared prog-texs})))))))

;; ── Core Batch Constructors & Combinators ───────────────────────────────────

(defn- topology-divisor [topology]
  (case topology
    :triangles 3
    :lines 2
    :points 1))

(defn- validate-float-vec! [xs label]
  (when-not (and (vector? xs) (seq xs) (every? finite-f32? xs))
    (fail! (str "Expected non-empty vector of finite float32 values for " label)
           {:kind :invalid-floats :field label})))

(declare inspect-batch ->wire ->gpu-view)

(defn datafy-batch
  "Wrap a batch in a `clojure.datafy/Datafiable` + `Navigable` handle for live
   moldable REPL inspection (`clojure.datafy/datafy` -> summary, `nav` -> `:wire`,
   `:shaders`, `:gpu-view`, or raw batch fields) without affecting JSON encoding
   of plain batch maps."
  [b]
  (let [nav-fn (fn [_ k v]
                 (case k
                   :wire (->wire b {:binary? true})
                   :shaders {:vertex (:vertex b) :fragment (:fragment b) :program-hash (:program-hash b)}
                   :gpu-view (->gpu-view b)
                   v))]
    (with-meta (assoc b :datafy/kind :gaming.render.batch/batch)
      {'clojure.core.protocols/datafy
       (fn [_] (with-meta (inspect-batch b) {'clojure.core.protocols/nav nav-fn}))
       'clojure.core.protocols/nav nav-fn})))

(defn batch
  "Build a validated, content-addressed, renderer-agnostic Batch IR from a declarative spec map.

   Required keys:
     :attributes   vector of `[name width-or-type]` pairs
     :vertices     flat vector of finite floats OR vector of vertex maps (auto-packed via `pack-vertices`)
     :program      `compute.shader/compile-program` result or `{:vertex ... :fragment ...}`
                   (OR raw GLSL strings `:vertex` and `:fragment`)

   Optional keys:
     :uniforms             typed uniform descriptors (auto-derived from `:program` when omitted)
     :textures / :atlas    texture binding vector or single atlas URL string
     :indices              vector of non-negative integer vertex indices (enables indexed drawing)
     :instance-attributes  per-instance `[name width]` layout (divisor 1)
     :instances            flat float vector or vector of instance maps (enables instanced drawing)
     :state                `{:cull :depth :blend :clear :topology}`
     :sampler              `{:filter :wrap :flip-y? :anisotropy}`
     :binary?              when true, attaches base64 IEEE-754 f32 & u16/u32 binary buffers"
  [spec]
  (when-not (map? spec)
    (fail! "batch expects a spec map" {:kind :invalid-batch-spec}))
  (let [v-layout  (layout (:attributes spec))
        i-layout  (when (:instance-attributes spec) (layout (:instance-attributes spec)))
        shaders   (resolve-shaders spec)
        prog      (:program shaders)
        unifs     (if (contains? spec :uniforms)
                    (uniforms-spec (:uniforms spec))
                    (if prog
                      (uniforms-spec (:uniforms prog))
                      []))
        texs      (textures-spec (if (contains? spec :textures) (:textures spec) (:atlas spec)))
        state     (normalize-state (:state spec))
        sampler   (normalize-sampler (:sampler spec))
        raw-verts (:vertices spec)
        verts     (if (and (vector? raw-verts) (seq raw-verts) (or (map? (first raw-verts)) (vector? (first raw-verts))))
                    (pack-vertices v-layout raw-verts)
                    raw-verts)
        _         (validate-float-vec! verts :vertices)
        width     (:floats v-layout)
        vcount    (safe-quot (count verts) width)
        _         (when-not (= (count verts) (* width vcount))
                    (fail! "Vertex float count is not an exact multiple of vertex layout width"
                           {:kind :misaligned-vertices :floats (count verts) :width width}))
        div       (topology-divisor (:topology state))
        indices   (:indices spec)
        _         (if indices
                    (do
                      (when-not (and (vector? indices) (seq indices)
                                     (zero? (safe-mod (count indices) div))
                                     (every? #(and (integer? %) (<= 0 %) (< % vcount)) indices))
                        (fail! (str "Expected non-empty integer indices in 0.." (dec vcount)
                                    " with count divisible by " div)
                               {:kind :invalid-indices :vertex-count vcount :divisor div}))
                      nil)
                    (when-not (zero? (safe-mod vcount div))
                      (fail! (str "Vertex count " vcount " is not a multiple of topology primitive size " div)
                             {:kind :incomplete-primitives :vertex-count vcount :topology (:topology state)})))
        raw-insts (:instances spec)
        _         (when (and raw-insts (not i-layout))
                    (fail! ":instances requires :instance-attributes" {:kind :missing-instance-layout}))
        _         (when (and i-layout (not raw-insts))
                    (fail! ":instance-attributes requires :instances" {:kind :missing-instances}))
        insts     (when raw-insts
                    (let [packed (if (and (vector? raw-insts) (seq raw-insts)
                                          (or (map? (first raw-insts)) (vector? (first raw-insts))))
                                   (pack-vertices i-layout raw-insts)
                                   raw-insts)]
                      (validate-float-vec! packed :instances)
                      (when-not (zero? (safe-mod (count packed) (:floats i-layout)))
                        (fail! "Instance float count is not an exact multiple of instance layout width"
                               {:kind :misaligned-instances :floats (count packed) :width (:floats i-layout)}))
                      packed))
        inst-cnt  (when insts (safe-quot (count insts) (:floats i-layout)))
        _         (verify-program-interface! prog v-layout i-layout unifs texs)
        idx-cnt   (when indices (count indices))
        idx-type  (when indices (if (< vcount 65536) :u16 :u32))
        prim-cnt  (safe-quot (or idx-cnt vcount) div)
        v-bytes   (* 4 (count verts))
        idx-bytes (if indices (* (if (= :u16 idx-type) 2 4) idx-cnt) 0)
        ins-bytes (if insts (* 4 (count insts)) 0)
        bounds    (compute-bounds v-layout verts)
        digest    (ec.io.crypto/hex-encode
                    (ec.io.crypto/sha256
                      (pr-str [(:attributes v-layout) (when i-layout (:attributes i-layout))
                               unifs texs state sampler (:vertex shaders) (:fragment shaders)
                               vcount idx-cnt inst-cnt bounds (take 24 verts)])))
        binary    (when (:binary? spec)
                    (cond-> {:vertices-b64 (encode-f32-b64 verts)}
                      indices (assoc :indices-b64 (if (= :u16 idx-type)
                                                    (encode-u16-b64 indices)
                                                    (encode-u32-b64 indices))
                                     :index-type (name idx-type))
                      insts   (assoc :instances-b64 (encode-f32-b64 insts))))]
    (cond-> {:stride (:stride v-layout)
             :floats width
             :attributes (:attributes v-layout)
             :uniforms unifs
             :textures texs
             :vertices verts
             :count vcount
             :primitive-count prim-cnt
             :vertex (:vertex shaders)
             :fragment (:fragment shaders)
             :state state
             :sampler sampler
             :bounds bounds
             :byte-size (+ v-bytes idx-bytes ins-bytes)
             :hash digest}
      (seq texs) (assoc :atlas (:url (first texs)))
      indices    (assoc :indices indices :index-count idx-cnt :index-type idx-type)
      insts      (assoc :instance-stride (:stride i-layout)
                        :instance-attributes (:attributes i-layout)
                        :instances insts
                        :instance-count inst-cnt)
      prog       (assoc :program-hash (if (string? (:hash prog))
                                        (:hash prog)
                                        (ec.io.crypto/hex-encode (:hash prog))))
      binary     (assoc :binary binary))))

(defn triangles
  "Ergonomic constructor for a static textured triangle batch.
   Accepts either GLSL ES 3.00 strings or `compute.shader` stage specs/programs,
   interleaved float vectors (or vertex maps), typed uniforms or the 3-name
   `[mat4 vec2 vec4]` shorthand, and an atlas URL or texture binding vector.
   Optional 7th argument `opts` supports `:indices`, `:instances`, `:instance-attributes`,
   `:state`, `:sampler`, and `:binary?`."
  ([attributes uniforms vertices vertex fragment atlas]
   (triangles attributes uniforms vertices vertex fragment atlas nil))
  ([attributes uniforms vertices vertex fragment atlas opts]
   (when-not (or (non-empty-str? atlas) (and (vector? atlas) (seq atlas)))
     (fail! "Missing shader source or texture" {:kind :missing-texture :atlas atlas}))
   (batch (merge {:attributes attributes
                  :uniforms uniforms
                  :vertices vertices
                  :vertex vertex
                  :fragment fragment
                  :textures atlas}
                 (or opts {})))))

(defn merge-batches
  "Functionally merge two or more compatible batches (same layout, shaders, uniforms,
   textures, and state) into a single draw call, rebasing `:indices` automatically."
  [batches]
  (when-not (and (sequential? batches) (seq batches))
    (fail! "merge-batches requires at least one batch" {:kind :empty-merge}))
  (let [b0 (first batches)]
    (if (= 1 (count batches))
      b0
      (let [indexed? (some? (:indices b0))
            _ (doseq [b (rest batches)]
                (when-not (and (= (:attributes b0) (:attributes b))
                               (= (:uniforms b0) (:uniforms b))
                               (= (:textures b0) (:textures b))
                               (= (:vertex b0) (:vertex b))
                               (= (:fragment b0) (:fragment b))
                               (= (:state b0) (:state b))
                               (= indexed? (some? (:indices b))))
                  (fail! "Cannot merge batches with incompatible layout, shaders, textures, state, or indexing"
                         {:kind :incompatible-merge}))
                (when (or (:instances b0) (:instances b))
                  (fail! "Cannot merge instanced batches" {:kind :incompatible-merge})))
            merged (reduce (fn [{:keys [verts idxs vbase]} b]
                             {:verts (into verts (:vertices b))
                              :idxs  (when indexed?
                                       (into idxs (map #(+ % vbase) (:indices b))))
                              :vbase (+ vbase (:count b))})
                           {:verts [] :idxs (when indexed? []) :vbase 0}
                           batches)]
        (batch (cond-> {:attributes (mapv (fn [{:keys [name size]}] [name size]) (:attributes b0))
                        :uniforms (:uniforms b0)
                        :textures (:textures b0)
                        :vertices (:verts merged)
                        :vertex (:vertex b0)
                        :fragment (:fragment b0)
                        :state (:state b0)
                        :sampler (:sampler b0)
                        :binary? (some? (:binary b0))}
                 indexed? (assoc :indices (:idxs merged))))))))

;; ── Wire Serialization & Moldable REPL Inspection ───────────────────────────

(defn ->wire
  "Convert a batch map into a JSON-ready wire payload with string keys.
   Pass `{:binary? true}` (or build the batch with `:binary? true`) to transmit
   base64 IEEE-754 `Float32Array` / `Uint16Array` / `Uint32Array` buffers instead
   of verbose JSON number arrays."
  ([b] (->wire b nil))
  ([b {:keys [binary?]}]
   (let [use-bin? (or binary? (some? (:binary b)))
         bin (when use-bin?
               (or (:binary b)
                   (cond-> {:vertices-b64 (encode-f32-b64 (:vertices b))}
                     (:indices b) (assoc :indices-b64 (if (= :u16 (:index-type b))
                                                        (encode-u16-b64 (:indices b))
                                                        (encode-u32-b64 (:indices b)))
                                         :index-type (name (:index-type b)))
                     (:instances b) (assoc :instances-b64 (encode-f32-b64 (:instances b))))))
         attrs (mapv (fn [{:keys [name size offset]}] [name size offset]) (:attributes b))
         unifs (mapv (fn [{:keys [name type]}] [name (name type)]) (:uniforms b))
         texs  (mapv (fn [{:keys [uniform url unit]}] {"uniform" uniform "url" url "unit" unit}) (:textures b))
         st    (:state b)
         smp   (:sampler b)]
     (cond-> {"stride" (:stride b)
              "attributes" attrs
              "uniforms" unifs
              "textures" texs
              "count" (:count b)
              "vertex" (:vertex b)
              "fragment" (:fragment b)
              "hash" (:hash b)
              "state" {"cull" (name (:cull st))
                       "depth" (name (:depth st))
                       "blend" (name (:blend st))
                       "clear" (if (:clear st) (:clear st) nil)
                       "topology" (name (:topology st))}
              "sampler" {"filter" (name (:filter smp))
                         "wrap" (name (:wrap smp))
                         "flipY" (:flip-y? smp)
                         "anisotropy" (:anisotropy smp)}}
       (:atlas b)     (assoc "atlas" (:atlas b))
       (not use-bin?) (assoc "vertices" (:vertices b))
       use-bin?       (assoc "verticesB64" (:vertices-b64 bin))
       (and (:indices b) (not use-bin?)) (assoc "indices" (:indices b) "indexType" (name (:index-type b)))
       (and (:indices b) use-bin?)       (assoc "indicesB64" (:indices-b64 bin) "indexType" (:index-type bin))
       (:indices b)   (assoc "indexCount" (:index-count b))
       (:instances b) (assoc "instanceStride" (:instance-stride b)
                             "instanceAttributes" (mapv (fn [{:keys [name size offset]}] [name size offset])
                                                        (:instance-attributes b))
                             "instanceCount" (:instance-count b))
       (and (:instances b) (not use-bin?)) (assoc "instances" (:instances b))
       (and (:instances b) use-bin?)       (assoc "instancesB64" (:instances-b64 bin))))))

(defn inspect-batch
  "Moldable REPL inspection summary of a batch (vertex/index/instance counts,
   exact GPU byte footprint, AABB bounds, attribute table, shader hashes, and
   JSON vs binary wire ratio). Returns a plain JSON-safe map; wrap with
   `datafy-batch` for `clojure.datafy/datafy` + `nav`."
  [b]
  (let [json-bytes (count (json/encode (:vertices b)))
        bin-bytes  (count (if-let [bin (:binary b)] (:vertices-b64 bin) (encode-f32-b64 (:vertices b))))]
    {:hash (:hash b)
     :program-hash (:program-hash b)
     :topology (get-in b [:state :topology])
     :vertices (:count b)
     :indices (or (:index-count b) 0)
     :primitives (:primitive-count b)
     :instances (or (:instance-count b) 1)
     :stride-bytes (:stride b)
     :gpu-bytes (:byte-size b)
     :wire-json-bytes json-bytes
     :wire-b64-bytes bin-bytes
     :bounds (:bounds b)
     :attributes (:attributes b)
     :instance-attributes (:instance-attributes b)
     :uniforms (:uniforms b)
     :textures (:textures b)
     :state (:state b)
     :sampler (:sampler b)}))

;; ── Pure-Enchant Procedural RGBA & Sobel Normal-Map Textures ────────────────

(defn rgba-texture
  "Package a pure-Enchant `[width height]` RGBA byte vector (length `4 * w * h`) into
   a dual-target texture descriptor usable by BOTH native `ec.gl/upload-texture!`
   (via `:rgba`) and browser WebGL2 `uploadBatch` (via `:dataB64`)."
  [width height rgba]
  (when-not (and (integer? width) (pos? width) (integer? height) (pos? height))
    (fail! "Texture width and height must be positive integers"
           {:kind :invalid-texture-dims :width width :height height}))
  (when-not (and (vector? rgba) (= (count rgba) (* 4 width height)))
    (fail! "RGBA vector length must equal 4 * width * height"
           {:kind :invalid-texture-bytes :expected (* 4 width height) :actual (count rgba)}))
  {:width width
   :height height
   :rgba rgba
   :dataB64 (ec.io.crypto/b64-encode (ec.data.bytes/from-iolist (to-list rgba)))})

(defn- clamp-u8 [x]
  (let [n (int (+ 0.5 (double x)))]
    (cond (< n 0) 0 (> n 255) 255 :else n)))

(defn heightfield->normal-rgba
  "Derive a pure-Enchant tangent-space normal map (`rgba-texture`) from a flat
   `width * height` heightfield vector in `[0.0 .. 1.0]` using a 3x3 Sobel kernel."
  ([width height heights] (heightfield->normal-rgba width height heights 2.4))
  ([width height heights strength]
   (when-not (and (integer? width) (pos? width) (integer? height) (pos? height)
                  (vector? heights) (= (count heights) (* width height)))
     (fail! "Expected heightfield vector of length width * height"
            {:kind :invalid-heightfield :width width :height height}))
   (let [wm1 (dec width)
         hm1 (dec height)
         str-f (double strength)
         sample (fn [x y]
                  (let [cx (cond (< x 0) 0 (> x wm1) wm1 :else x)
                        cy (cond (< y 0) 0 (> y hm1) hm1 :else y)]
                    (double (nth heights (+ cx (* cy width))))))
         rgba (loop [y 0 acc []]
                (if (>= y height)
                  acc
                  (recur (inc y)
                         (loop [x 0 row acc]
                           (if (>= x width)
                             row
                             (let [tl (sample (dec x) (dec y)) t (sample x (dec y)) tr (sample (inc x) (dec y))
                                   l  (sample (dec x) y)                                r  (sample (inc x) y)
                                   bl (sample (dec x) (inc y)) b (sample x (inc y)) br (sample (inc x) (inc y))
                                   dx (* str-f (- (+ tr (* 2.0 r) br) (+ tl (* 2.0 l) bl)))
                                   dy (* str-f (- (+ bl (* 2.0 b) br) (+ tl (* 2.0 t) tr)))
                                   nx (- dx)
                                   ny (- dy)
                                   nz 1.0
                                   inv (safe-div 1.0 (ec.math/sqrt (+ (* nx nx) (* ny ny) (* nz nz))) "normal-len")]
                               (recur (inc x)
                                      (conj row
                                            (clamp-u8 (* 255.0 (+ 0.5 (* 0.5 nx inv))))
                                            (clamp-u8 (* 255.0 (+ 0.5 (* 0.5 ny inv))))
                                            (clamp-u8 (* 255.0 (+ 0.5 (* 0.5 nz inv))))
                                            255))))))))]
     (rgba-texture width height rgba))))

;; ── Pure-Enchant Column-Major 3D Mat4 Camera Helpers ────────────────────────

(defn mat4-mul
  "Multiply two column-major 16-float 4x4 matrices `a * b`."
  [a b]
  (vec (for [col (range 4) row (range 4)]
         (reduce + (map (fn [k]
                          (* (double (nth a (+ row (* 4 k))))
                             (double (nth b (+ k (* 4 col))))))
                        (range 4))))))

(defn mat4-perspective
  "Column-major OpenGL/WebGL2 perspective projection matrix."
  [fov-y-rad aspect near far]
  (let [f  (safe-div 1.0 (ec.math/tan (* 0.5 (double fov-y-rad))) "mat4-perspective fov")
        nf (safe-div 1.0 (- (double near) (double far)) "mat4-perspective near/far")]
    [(safe-div f aspect "mat4-perspective aspect") 0.0 0.0 0.0
     0.0 f 0.0 0.0
     0.0 0.0 (* (+ (double far) (double near)) nf) -1.0
     0.0 0.0 (* 2.0 (double far) (double near) nf) 0.0]))

(defn mat4-ortho
  "Column-major OpenGL/WebGL2 orthographic projection matrix."
  [left right bottom top near far]
  (let [lr (safe-div 1.0 (- (double left) (double right)) "mat4-ortho left/right")
        bt (safe-div 1.0 (- (double bottom) (double top)) "mat4-ortho bottom/top")
        nf (safe-div 1.0 (- (double near) (double far)) "mat4-ortho near/far")]
    [(* -2.0 lr) 0.0 0.0 0.0
     0.0 (* -2.0 bt) 0.0 0.0
     0.0 0.0 (* 2.0 nf) 0.0
     (* (+ (double left) (double right)) lr)
     (* (+ (double top) (double bottom)) bt)
     (* (+ (double far) (double near)) nf)
     1.0]))

(defn- v3-norm [[x y z]]
  (let [len (ec.math/sqrt (+ (* x x) (* y y) (* z z)))]
    (if (> len 1.0e-12) [(/ x len) (/ y len) (/ z len)] [0.0 0.0 0.0])))

(defn- v3-cross [[ax ay az] [bx by bz]]
  [(- (* ay bz) (* az by))
   (- (* az bx) (* ax bz))
   (- (* ax by) (* ay bx))])

(defn- v3-dot [[ax ay az] [bx by bz]]
  (+ (* ax bx) (* ay by) (* az bz)))

(defn mat4-look-at
  "Column-major view matrix looking from `eye` `[x y z]` toward `target` with `up`."
  [eye target up]
  (let [z (v3-norm [(- (double (nth eye 0)) (double (nth target 0)))
                    (- (double (nth eye 1)) (double (nth target 1)))
                    (- (double (nth eye 2)) (double (nth target 2)))])
        x (v3-norm (v3-cross up z))
        y (v3-cross z x)]
    [(nth x 0) (nth y 0) (nth z 0) 0.0
     (nth x 1) (nth y 1) (nth z 1) 0.0
     (nth x 2) (nth y 2) (nth z 2) 0.0
     (- (v3-dot x eye)) (- (v3-dot y eye)) (- (v3-dot z eye)) 1.0]))

(defn mat4-orbit
  "Compute a combined column-major `proj * view` matrix orbiting `target` at
   `[yaw-rad pitch-rad distance]` for viewport aspect ratio."
  [{:keys [target yaw pitch distance fov aspect near far]
    :or {target [0.0 0.0 0.0] yaw 0.6 pitch 0.45 distance 10.0
         fov 0.78 aspect 1.5 near 0.1 far 200.0}}]
  (let [cp (ec.math/cos (double pitch))
        eye [(+ (double (nth target 0)) (* (double distance) cp (ec.math/sin (double yaw))))
             (+ (double (nth target 1)) (* (double distance) (ec.math/sin (double pitch))))
             (+ (double (nth target 2)) (* (double distance) cp (ec.math/cos (double yaw))))]]
    (mat4-mul (mat4-perspective fov aspect near far)
              (mat4-look-at eye target [0.0 1.0 0.0]))))

;; ── Dual-Target Native GPU Display List Projection (`gaming.gpu` / `ec.gl`) ─

(defn- project-vertex [mvp x y z w h]
  (let [cx (+ (* (nth mvp 0) x) (* (nth mvp 4) y) (* (nth mvp 8) z) (nth mvp 12))
        cy (+ (* (nth mvp 1) x) (* (nth mvp 5) y) (* (nth mvp 9) z) (nth mvp 13))
        cz (+ (* (nth mvp 2) x) (* (nth mvp 6) y) (* (nth mvp 10) z) (nth mvp 14))
        cw (+ (* (nth mvp 3) x) (* (nth mvp 7) y) (* (nth mvp 11) z) (nth mvp 15))]
    (when (> cw 0.01)
      (let [inv (safe-div 1.0 cw "clip-w")
            nx (* cx inv)
            ny (* cy inv)
            nz (* cz inv)]
        [(* 0.5 (+ nx 1.0) (double w))
         (* 0.5 (- 1.0 ny) (double h))
         nz]))))

(defn ->gpu-view
  "Project a 3D `gaming.render.batch` in pure Enchant into a portable Hiccup
   `[:canvas ...]` GPU Display List view compatible with Enchant's native GLES3
   (`ec.gl/submit!`), headless framebuffer, Web, and TUI surfaces via
   `gaming.gpu/compile-and-verify-gpu-frame!`.

   Options:
     :width   viewport width in logical pixels (default 640)
     :height  viewport height in logical pixels (default 400)
     :mvp     optional 16-float column-major camera matrix (defaults to `mat4-orbit`
              auto-framed around `(:bounds b)`)
     :color   fallback `[r g b a]` mesh fill color (default `[0.86 0.78 0.66 0.95]`)"
  ([b] (->gpu-view b nil))
  ([b {:keys [width height mvp color] :or {width 640 height 400 color [0.86 0.78 0.66 0.95]}}]
   (let [w (max 1 (int width))
         h (max 1 (int height))
         bounds (:bounds b)
         ctr (let [c (:center bounds)]
               [(double (nth c 0 0.0)) (double (nth c 1 0.0)) (double (nth c 2 0.0))])
         dist (max 3.0 (* 2.6 (max 1.0 (double (or (:radius bounds) 2.0)))))
         cam (or mvp (mat4-orbit {:target ctr :yaw 0.68 :pitch 0.46 :distance dist
                                  :aspect (safe-div (double w) (double h) "gpu-view-aspect")}))
         verts (:vertices b)
         stride-f (:floats b)
         pos-dims (min 3 (:size (first (:attributes b))))
         vcount (:count b)
         proj-v (mapv (fn [i]
                        (let [base (* i stride-f)
                              x (double (nth verts base))
                              y (if (>= pos-dims 2) (double (nth verts (+ base 1))) 0.0)
                              z (if (>= pos-dims 3) (double (nth verts (+ base 2))) 0.0)]
                          (project-vertex cam x y z w h)))
                      (range vcount))
         idxs (or (:indices b) (vec (range vcount)))
         tri-cnt (safe-quot (count idxs) 3)
         cull? (= :back (get-in b [:state :cull]))
         tris (reduce (fn [acc ti]
                        (let [i0 (nth idxs (* 3 ti))
                              i1 (nth idxs (+ (* 3 ti) 1))
                              i2 (nth idxs (+ (* 3 ti) 2))
                              p0 (nth proj-v i0)
                              p1 (nth proj-v i1)
                              p2 (nth proj-v i2)]
                          (if (and p0 p1 p2)
                            (let [[x0 y0 z0] p0 [x1 y1 z1] p1 [x2 y2 z2] p2
                                  ;; Screen-space signed area (Y-down: negative = CCW front-facing)
                                  area (- (* (- x1 x0) (- y2 y0)) (* (- y1 y0) (- x2 x0)))]
                              (if (and cull? (> area 0.0))
                                acc
                                (conj acc {:z (/ (+ z0 z1 z2) 3.0)
                                           :pts [x0 y0 x1 y1 x2 y2]})))
                            acc)))
                      []
                      (range tri-cnt))
         sorted-tris (sort-by :z > tris)
         flat-xy (vec (mapcat :pts sorted-tris))
         flat-idx (vec (range (* 3 (count sorted-tris))))
         mesh-op (if (seq flat-xy)
                   {:op :mesh :vertices flat-xy :indices flat-idx :color color}
                   {:op :mesh :vertices [0.0 0.0 1.0 0.0 0.0 1.0] :indices [0 1 2] :color color})]
     [:box {:key :batch-gpu-root :position :relative :w w :h h
            :surface [:oklch 0.16 0.02 260 1.0]}
      [:canvas {:key :batch-gpu-canvas :w w :h h :z 0
                :shader (:fragment b)
                :uniforms [0.6 0.8 0.4 1.0]
                :camera {:x (* 0.5 (double w)) :y (* 0.5 (double h)) :zoom 1.0}
                :ops [{:op :shader :glsl (:fragment b) :uniforms [0.6 0.8 0.4 1.0]}
                      mesh-op]}]])))

;; ── WebGL2 Browser Adapter (VAO-Isolated, On-Demand, Hot-Swappable) ─────────

(def webgl2 "
function uploadBatch(gl,batch,images){
 function decodeB64(b64){
   const bin=atob(b64),out=new Uint8Array(bin.length);
   for(let i=0;i<bin.length;i++)out[i]=bin.charCodeAt(i);
   return out.buffer;
 }
 function toF32(arr,b64){return b64?new Float32Array(decodeB64(b64)):new Float32Array(arr);}
 function toIdx(arr,b64,type){
   const Ctor=type==='u32'?Uint32Array:Uint16Array;
   return b64?new Ctor(decodeB64(b64)):new Ctor(arr);
 }
 function compileProgram(vs,fs){
   const prog=gl.createProgram();
   function attach(stage,label,code){
     const sh=gl.createShader(stage);
     gl.shaderSource(sh,code);gl.compileShader(sh);
     if(!gl.getShaderParameter(sh,gl.COMPILE_STATUS)){
       const log=gl.getShaderInfoLog(sh)||'unknown compile error';
       gl.deleteShader(sh);gl.deleteProgram(prog);
       throw Error(label+' shader compile failed: '+log);
     }
     gl.attachShader(prog,sh);gl.deleteShader(sh);
   }
   attach(gl.VERTEX_SHADER,'VERTEX',vs);
   attach(gl.FRAGMENT_SHADER,'FRAGMENT',fs);
   gl.linkProgram(prog);
   if(!gl.getProgramParameter(prog,gl.LINK_STATUS)){
     const log=gl.getProgramInfoLog(prog)||'unknown link error';
     gl.deleteProgram(prog);
     throw Error('Program link failed: '+log);
   }
   return prog;
 }
 let program=compileProgram(batch.vertex,batch.fragment);
 const vao=gl.createVertexArray();
 gl.bindVertexArray(vao);
 const vbo=gl.createBuffer();
 gl.bindBuffer(gl.ARRAY_BUFFER,vbo);
 gl.bufferData(gl.ARRAY_BUFFER,toF32(batch.vertices,batch.verticesB64),gl.STATIC_DRAW);
 let ibo=null,idxType=gl.UNSIGNED_SHORT,idxCount=batch.indexCount||0;
 if(batch.indices||batch.indicesB64){
   ibo=gl.createBuffer();
   gl.bindBuffer(gl.ELEMENT_ARRAY_BUFFER,ibo);
   const idxData=toIdx(batch.indices,batch.indicesB64,batch.indexType);
   idxType=batch.indexType==='u32'?gl.UNSIGNED_INT:gl.UNSIGNED_SHORT;
   idxCount=idxData.length;
   gl.bufferData(gl.ELEMENT_ARRAY_BUFFER,idxData,gl.STATIC_DRAW);
 }
 let instVbo=null,instCount=batch.instanceCount||0;
 if(batch.instances||batch.instancesB64){
   instVbo=gl.createBuffer();
   gl.bindBuffer(gl.ARRAY_BUFFER,instVbo);
   gl.bufferData(gl.ARRAY_BUFFER,toF32(batch.instances,batch.instancesB64),gl.STATIC_DRAW);
 }
 function bindAttributes(prog){
   gl.bindVertexArray(vao);
   gl.bindBuffer(gl.ARRAY_BUFFER,vbo);
   for(const [name,n,offset] of batch.attributes){
     const slot=gl.getAttribLocation(prog,name);
     if(slot<0)throw Error('Missing attribute '+name);
     gl.enableVertexAttribArray(slot);
     gl.vertexAttribPointer(slot,n,gl.FLOAT,false,batch.stride,offset);
     gl.vertexAttribDivisor(slot,0);
   }
   if(instVbo&&batch.instanceAttributes){
     gl.bindBuffer(gl.ARRAY_BUFFER,instVbo);
     for(const [name,n,offset] of batch.instanceAttributes){
       const slot=gl.getAttribLocation(prog,name);
       if(slot<0)throw Error('Missing instance attribute '+name);
       gl.enableVertexAttribArray(slot);
       gl.vertexAttribPointer(slot,n,gl.FLOAT,false,batch.instanceStride,offset);
       gl.vertexAttribDivisor(slot,1);
     }
   }
   if(ibo)gl.bindBuffer(gl.ELEMENT_ARRAY_BUFFER,ibo);
   gl.bindVertexArray(null);
 }
 bindAttributes(program);
 const texSpecs=batch.textures||(batch.atlas?[{uniform:'u_atlas',url:batch.atlas,unit:0}]:[]);
 const smp=Object.assign({filter:'linear-mipmap',wrap:'clamp',flipY:false,anisotropy:4},batch.sampler||{});
 const wrapMode=smp.wrap==='repeat'?gl.REPEAT:smp.wrap==='mirror'?gl.MIRRORED_REPEAT:gl.CLAMP_TO_EDGE;
 const anisoExt=smp.anisotropy>0?(gl.getExtension('EXT_texture_filter_anisotropic')||gl.getExtension('WEBKIT_EXT_texture_filter_anisotropic')):null;
 const textures=[];
 function resolveImage(spec,i){
   if(!images)return null;
   if(Array.isArray(images))return images[i]||null;
   if((typeof HTMLImageElement!=='undefined'&&images instanceof HTMLImageElement)||
      (typeof HTMLCanvasElement!=='undefined'&&images instanceof HTMLCanvasElement)||
      (typeof OffscreenCanvas!=='undefined'&&images instanceof OffscreenCanvas)||
      (typeof ImageBitmap!=='undefined'&&images instanceof ImageBitmap)||
      (typeof images.width==='number'&&typeof images.height==='number'&&(images.data||images.dataB64||(!images[spec.uniform]&&!images[spec.url]))))
     return i===0?images:null;
   return images[spec.uniform]||images[spec.url]||null;
 }
 gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL,!!smp.flipY);
 for(let i=0;i<texSpecs.length;i++){
   const spec=texSpecs[i],img=resolveImage(spec,i);
   if(!img)throw Error('Missing image for texture '+spec.uniform);
   const tex=gl.createTexture();
   gl.activeTexture(gl.TEXTURE0+spec.unit);
   gl.bindTexture(gl.TEXTURE_2D,tex);
   if(img.data||img.dataB64){
     const u8=img.dataB64?new Uint8Array(decodeB64(img.dataB64)):new Uint8Array(img.data);
     gl.texImage2D(gl.TEXTURE_2D,0,gl.RGBA,img.width,img.height,0,gl.RGBA,gl.UNSIGNED_BYTE,u8);
   }else{
     gl.texImage2D(gl.TEXTURE_2D,0,gl.RGBA,gl.RGBA,gl.UNSIGNED_BYTE,img);
   }
   gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_WRAP_S,wrapMode);
   gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_WRAP_T,wrapMode);
   if(smp.filter==='nearest'){
     gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_MIN_FILTER,gl.NEAREST);
     gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_MAG_FILTER,gl.NEAREST);
   }else if(smp.filter==='linear'){
     gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_MIN_FILTER,gl.LINEAR);
     gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_MAG_FILTER,gl.LINEAR);
   }else{
     gl.generateMipmap(gl.TEXTURE_2D);
     gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_MIN_FILTER,gl.LINEAR_MIPMAP_LINEAR);
     gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_MAG_FILTER,gl.LINEAR);
   }
   if(anisoExt){
     const maxA=gl.getParameter(anisoExt.MAX_TEXTURE_MAX_ANISOTROPY_EXT);
     gl.texParameterf(gl.TEXTURE_2D,anisoExt.TEXTURE_MAX_ANISOTROPY_EXT,Math.min(smp.anisotropy,maxA));
   }
   textures.push({tex,unit:spec.unit,uniform:spec.uniform});
 }
 const unifSpecs=(batch.uniforms||[]).map((u,i)=>Array.isArray(u)?u:[u,i===0?'mat4':i===1?'vec2':'vec4']);
 let unifLocs=[];
 function resolveUniforms(prog){
   gl.useProgram(prog);
   unifLocs=unifSpecs.map(([name,type])=>({name,type,loc:gl.getUniformLocation(prog,name)}));
   for(const t of textures){
     const loc=gl.getUniformLocation(prog,t.uniform);
     if(loc!==null)gl.uniform1i(loc,t.unit);
   }
 }
 resolveUniforms(program);
 if(gl.getError()!==gl.NO_ERROR)throw Error('WebGL setup failed');
 const baseState=Object.assign({cull:'back',depth:'lequal',blend:'alpha',clear:[0,0,0,0],topology:'triangles'},batch.state||{});
 let vCount=batch.count,disposed=false;
 const canvas=gl.canvas;
 function applyState(st){
   if(st.depth==='none'){gl.disable(gl.DEPTH_TEST);}
   else{
     gl.enable(gl.DEPTH_TEST);
     gl.depthFunc(st.depth==='less'?gl.LESS:gl.LEQUAL);
     gl.depthMask(st.depth!=='read-only');
   }
   if(st.cull==='none'){gl.disable(gl.CULL_FACE);}
   else{gl.enable(gl.CULL_FACE);gl.cullFace(st.cull==='front'?gl.FRONT:gl.BACK);}
   if(st.blend==='none'){gl.disable(gl.BLEND);}
   else{
     gl.enable(gl.BLEND);
     if(st.blend==='additive')gl.blendFunc(gl.SRC_ALPHA,gl.ONE);
     else if(st.blend==='premultiplied')gl.blendFunc(gl.ONE,gl.ONE_MINUS_SRC_ALPHA);
     else gl.blendFuncSeparate(gl.SRC_ALPHA,gl.ONE_MINUS_SRC_ALPHA,gl.ONE,gl.ONE_MINUS_SRC_ALPHA);
   }
 }
 function setUniform(u,val){
   if(u.loc===null||val===undefined)return;
   switch(u.type){
     case 'f32': gl.uniform1f(u.loc,val);break;
     case 'i32': gl.uniform1i(u.loc,val);break;
     case 'vec2': gl.uniform2fv(u.loc,val);break;
     case 'vec3': gl.uniform3fv(u.loc,val);break;
     case 'vec4': gl.uniform4fv(u.loc,val);break;
     case 'mat3': gl.uniformMatrix3fv(u.loc,false,val);break;
     case 'mat4': gl.uniformMatrix4fv(u.loc,false,val);break;
   }
 }
 function draw(first,w,h,fourth,fifth){
   if(disposed||gl.isContextLost())return false;
   const isPositional=Array.isArray(first)||ArrayBuffer.isView(first);
   const dpr=isPositional?(fifth||1):(fourth||1);
   const overrides=isPositional?{}:(fifth||{});
   const width=Math.round(w*dpr),height=Math.round(h*dpr);
   if(width<=0||height<=0)return false;
   if(!overrides.offscreen&&(canvas.width!==width||canvas.height!==height)){
     canvas.width=width;canvas.height=height;
   }
   const st=Object.assign({},baseState,overrides);
   gl.viewport(0,0,width,height);
   applyState(st);
   if(Array.isArray(st.clear)&&st.clear.length===4){
     gl.clearColor(st.clear[0],st.clear[1],st.clear[2],st.clear[3]);
     gl.clear(gl.COLOR_BUFFER_BIT|gl.DEPTH_BUFFER_BIT);
   }
   gl.useProgram(program);
   gl.bindVertexArray(vao);
   for(const t of textures){
     gl.activeTexture(gl.TEXTURE0+t.unit);
     gl.bindTexture(gl.TEXTURE_2D,t.tex);
   }
   if(isPositional){
     if(unifLocs[0])setUniform(unifLocs[0],first);
     if(unifLocs[1])setUniform(unifLocs[1],[w,h]);
     if(unifLocs[2])setUniform(unifLocs[2],fourth);
   }else if(first&&typeof first==='object'){
     for(const u of unifLocs){
       if(Object.prototype.hasOwnProperty.call(first,u.name))setUniform(u,first[u.name]);
     }
   }
   const mode=st.topology==='lines'?gl.LINES:st.topology==='points'?gl.POINTS:gl.TRIANGLES;
   if(instVbo&&instCount>0){
     if(ibo)gl.drawElementsInstanced(mode,idxCount,idxType,0,instCount);
     else gl.drawArraysInstanced(mode,0,vCount,instCount);
   }else if(ibo){
     gl.drawElements(mode,idxCount,idxType,0);
   }else{
     gl.drawArrays(mode,0,vCount);
   }
   gl.bindVertexArray(null);
   return true;
 }
 draw.program=()=>program;
 draw.updateVertices=(data,newCount)=>{
   if(disposed)return;
   const f32=typeof data==='string'?toF32(null,data):new Float32Array(data);
   gl.bindBuffer(gl.ARRAY_BUFFER,vbo);
   gl.bufferData(gl.ARRAY_BUFFER,f32,gl.STATIC_DRAW);
   vCount=newCount||(f32.length/(batch.stride/4));
 };
 draw.updateInstances=(data,newCount)=>{
   if(disposed||!instVbo)return;
   const f32=typeof data==='string'?toF32(null,data):new Float32Array(data);
   gl.bindBuffer(gl.ARRAY_BUFFER,instVbo);
   gl.bufferData(gl.ARRAY_BUFFER,f32,gl.STATIC_DRAW);
   instCount=newCount||(f32.length/(batch.instanceStride/4));
 };
 draw.swapProgram=(vs,fs)=>{
   if(disposed)return;
   const next=compileProgram(vs,fs);
   bindAttributes(next);
   resolveUniforms(next);
   gl.deleteProgram(program);
   program=next;
 };
 draw.dispose=()=>{
   if(disposed)return;
   disposed=true;
   gl.deleteVertexArray(vao);
   gl.deleteBuffer(vbo);
   if(ibo)gl.deleteBuffer(ibo);
   if(instVbo)gl.deleteBuffer(instVbo);
   for(const t of textures)gl.deleteTexture(t.tex);
   gl.deleteProgram(program);
 };
 return draw;
}")
