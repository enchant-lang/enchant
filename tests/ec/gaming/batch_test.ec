(ns gaming.batch-test
  (:require [clojure.datafy :as datafy]
            [clojure.string :as str]
            [clojure.test :refer [deftest is]]
            [compute.shader :as cshader]
            [dev.verify.affine :as affine]
            [ec.data.json :as json]
            [gaming.gpu :as gpu]
            [gaming.render.batch :as batch]
            [ui.render.engine.atlas :as atlas]))

(defn- accepted? [attrs data]
  (try (batch/triangles attrs ["m" "wh" "light"] data "vs" "fs" "atlas")
       true (catch Exception _ false)))

(defn- error-kind [f]
  (try (f) nil
       (catch Exception e (:kind (ex-data e)))))

(deftest interleaved-layout
  (is (= {:stride 20
          :floats 5
          :attributes [{:name "p" :size 3 :offset 0}
                       {:name "uv" :size 2 :offset 12}]}
         (batch/layout [["p" 3] ["uv" 2]])))
  ;; Keyword names & GLSL type keywords
  (is (= (batch/layout [["a_pos" 3] ["a_uv" 2]])
         (batch/layout [[:a-pos :vec3] [:a-uv :vec2]])))
  (doseq [attrs [[] [["x" 1] ["x" 2]] [["x" 1.5]] [["" 1]] [["x" 0]] [["x" 5]]
                 (mapv (fn [i] [(str "a" i) 4]) (range 16))]]
    (is (not (accepted? attrs (vec (repeat 192 0)))))))

(deftest triangle-boundaries-and-validation
  (doseq [a (range 1 5) b (range 1 5) n (range 50)]
    (is (= (and (pos? n) (zero? (mod n (* 3 (+ a b)))))
           (accepted? [["p" a] ["uv" b]] (vec (repeat n 0))))))
  (doseq [bad [nil "1" 1e39 -1e39 (/ 0.0 0.0) (/ 1.0 0.0) (/ -1.0 0.0)]]
    (is (not (accepted? [["x" 1]] [0 bad 1]))))
  (let [b (batch/triangles [["x" 1]] ["m" "wh" "light"] [0 1 2] "vs" "fs" "atlas")]
    (is (= 3 (:count b)))
    (is (= 1 (:primitive-count b)))
    (is (= 64 (count (:hash b))))
    (is (= "atlas" (:atlas b)))
    (is (= [{:name "m" :type :mat4} {:name "wh" :type :vec2} {:name "light" :type :vec4}]
           (:uniforms b))))
  ;; Structured rejection of bad uniforms, shaders, textures, state & sampler options
  (is (= :invalid-uniforms (error-kind #(batch/triangles [["x" 1]] ["only-one"] [0 1 2] "vs" "fs" "a"))))
  (is (= :duplicate-uniform (error-kind #(batch/uniforms-spec [[:u :f32] [:u :f32]]))))
  (is (= :missing-shader (error-kind #(batch/triangles [["x" 1]] ["m" "w" "f"] [0 1 2] "" "fs" "a"))))
  (is (= :missing-texture (error-kind #(batch/triangles [["x" 1]] ["m" "w" "f"] [0 1 2] "vs" "fs" ""))))
  (is (= :unknown-state-option (error-kind #(batch/batch {:attributes [[:x 1]] :vertices [0 1 2] :vertex "vs" :fragment "fs" :state {:bogus true}}))))
  (is (= :unknown-sampler-option (error-kind #(batch/batch {:attributes [[:x 1]] :vertices [0 1 2] :vertex "vs" :fragment "fs" :sampler {:bogus true}})))))

(deftest compute-shader-program-and-interface-verification
  (let [prog (batch/lit-atlas-program)]
    (is (= :glsl-es-300 (:target prog)))
    (is (= :vertex (get-in prog [:vertex :stage])))
    (is (= :fragment (get-in prog [:fragment :stage])))
    (is (= [[:vec3 "a_pos"] [:vec3 "a_norm"] [:vec2 "a_uv"]] (:attributes prog)))
    (is (= ["u_atlas" "u_normal"] (:textures prog))))
  ;; Varying missing from vertex shader
  (is (= :shader-interface-mismatch
         (error-kind
           #(cshader/compile-program
              {:vertex {:attributes [[:vec3 'a_pos]] :outputs [] :stmts [[:set-position [:vec4 'a_pos 1.0]]]}
               :fragment {:inputs [[:vec2 'v_uv]] :stmts [[:return-color [:vec4 1.0 1.0 1.0 1.0]]]}}))))
  ;; Varying type mismatch
  (is (= :shader-interface-mismatch
         (error-kind
           #(cshader/compile-program
              {:vertex {:attributes [[:vec3 'a_pos]] :outputs [[:vec3 'v_uv]] :stmts [[:set 'v_uv 'a_pos] [:set-position [:vec4 'a_pos 1.0]]]}
               :fragment {:inputs [[:vec2 'v_uv]] :stmts [[:return-color [:vec4 1.0 1.0 1.0 1.0]]]}}))))
  ;; Cross-stage uniform type conflict
  (is (= :shader-uniform-conflict
         (error-kind
           #(cshader/compile-program
              {:vertex {:attributes [[:vec3 'a_pos]] :outputs [[:vec2 'v_uv]] :uniforms [[:vec3 'u_k]]
                        :stmts [[:set 'v_uv [:vec2 0.0 0.0]] [:set-position [:vec4 'a_pos 1.0]]]}
               :fragment {:inputs [[:vec2 'v_uv]] :uniforms [[:vec4 'u_k]]
                          :stmts [[:return-color 'u_k]]}}))))
  ;; Batch-level attribute width mismatch against program
  (let [prog (batch/unlit-atlas-program)]
    (is (= :layout-program-mismatch
           (error-kind
             #(batch/batch {:attributes [[:a_pos 2] [:a_uv 2]]
                            :vertices [0 0 0 0  1 0 1 0  0 1 0 1]
                            :program prog
                            :atlas "/a.png"}))))
    ;; Batch-level uniform type mismatch
    (is (= :uniform-program-mismatch
           (error-kind
             #(batch/batch {:attributes [[:a_pos 3] [:a_uv 2]]
                            :uniforms [[:u_mvp :vec4] [:u_tint :vec4]]
                            :vertices [0 0 0 0 0  1 0 0 1 0  0 1 0 0 1]
                            :program prog
                            :atlas "/a.png"}))))
    ;; Batch-level undeclared texture uniform
    (is (= :texture-program-mismatch
           (error-kind
             #(batch/batch {:attributes [[:a_pos 3] [:a_uv 2]]
                            :vertices [0 0 0 0 0  1 0 0 1 0  0 1 0 0 1]
                            :program prog
                            :textures [{:uniform :u_missing :url "/a.png"}]}))))))

(deftest packing-atlas-bounds-and-merging
  (let [[a0 stone] (atlas/pack (atlas/create-atlas 256 256 2) :stone 64 64)
        [_  tile]  (atlas/pack a0 :tile 64 64)
        q1 (batch/atlas-quad stone [0 0 0] [2 0 0] [2 0 2] [0 0 2])
        q2 (batch/atlas-quad tile  [2 0 0] [4 0 0] [4 0 2] [2 0 2])
        prog (batch/lit-atlas-program)
        texs [{:uniform :u_atlas :url "/albedo.png"} {:uniform :u_normal :url "/normal.png"}]
        b1 (batch/batch {:attributes [[:a_pos 3] [:a_norm 3] [:a_uv 2]]
                         :vertices (:vertices q1) :indices (:indices q1)
                         :program prog :textures texs})
        b2 (batch/batch {:attributes [[:a_pos 3] [:a_norm 3] [:a_uv 2]]
                         :vertices (:vertices q2) :indices (:indices q2)
                         :program prog :textures texs})
        merged (batch/merge-batches [b1 b2])]
    (is (= 4 (:count b1)))
    (is (= 6 (:index-count b1)))
    (is (= 2 (:primitive-count b1)))
    (is (= 8 (:count merged)))
    (is (= 12 (:index-count merged)))
    (is (= [0 1 2 0 2 3 4 5 6 4 6 7] (:indices merged)))
    (is (= [0.0 0.0 0.0] (get-in merged [:bounds :min])))
    (is (= [4.0 0.0 2.0] (get-in merged [:bounds :max])))))

(deftest indexed-instanced-binary-wire-and-inspect
  (let [prog (batch/instanced-lit-program)
        b (batch/batch
            {:attributes [[:a_pos 3] [:a_norm 3] [:a_uv 2]]
             :instance-attributes [[:i_offset 3] [:i_scale_rot 2] [:i_tint 3]]
             :vertices [{:a_pos [0 0 0] :a_norm [0 1 0] :a_uv [0 0]}
                        {:a_pos [1 0 0] :a_norm [0 1 0] :a_uv [1 0]}
                        {:a_pos [1 2 0] :a_norm [0 1 0] :a_uv [1 1]}
                        {:a_pos [0 2 0] :a_norm [0 1 0] :a_uv [0 1]}]
             :indices [0 1 2 0 2 3]
             :instances [{:i_offset [0 0 0] :i_scale_rot [1.0 0.0] :i_tint [1 1 1]}
                         {:i_offset [3 0 2] :i_scale_rot [1.2 0.5] :i_tint [0.9 0.8 0.7]}]
             :program prog
             :textures [{:uniform :u_atlas :url "/a.png"}]
             :state {:cull :none :depth :read-only :blend :alpha :clear nil}
             :sampler {:filter :linear-mipmap :wrap :repeat :flip-y? true :anisotropy 8}
             :binary? true})
        wire (batch/->wire b)
        encoded (json/encode wire)
        insp (batch/inspect-batch b)]
    (is (= 4 (:count b)))
    (is (= 6 (:index-count b)))
    (is (= 2 (:instance-count b)))
    (is (= :u16 (:index-type b)))
    (is (string? (get wire "verticesB64")))
    (is (string? (get wire "indicesB64")))
    (is (string? (get wire "instancesB64")))
    (is (nil? (get wire "vertices")))
    (is (= (* 4 32) (ec.str/byte-size (ec.io.crypto/b64-decode (get wire "verticesB64")))))
    (is (= (* 6 2) (ec.str/byte-size (ec.io.crypto/b64-decode (get wire "indicesB64")))))
    (is (= (* 2 32) (ec.str/byte-size (ec.io.crypto/b64-decode (get wire "instancesB64")))))
    (is (string? encoded))
    (is (= 2 (:instances insp)))
    (is (= 2 (:primitives insp)))
    (is (nil? (get-in wire ["state" "clear"])))
    ;; Out-of-bounds index rejected
    (is (= :invalid-indices
           (error-kind #(batch/batch {:attributes [[:a_pos 3]]
                                      :vertices [0 0 0  1 0 0  0 1 0]
                                      :indices [0 1 5]
                                      :vertex "vs" :fragment "fs"}))))))

(deftest mat4-camera-and-provable-laws
  (let [mvp (batch/mat4-orbit {:target [0 0 0] :yaw 0.7 :pitch 0.45 :distance 12.0 :aspect 1.6})
        ortho (batch/mat4-ortho -10 10 -10 10 0.1 100)]
    (is (= 16 (count mvp)))
    (is (= 16 (count ortho)))
    (is (every? #(and (number? %) (= % %)) mvp))
    (is (every? #(and (number? %) (= % %)) ortho)))
  ;; Symbolic polynomial verification of batch layout laws via `dev.verify.affine`
  (doseq [law ["law-stride-4x" "law-offset-advances" "law-triangle-bytes-exact"]]
    (let [r (affine/check-polynomial "gaming.render.batch" law)]
      (is (contains? #{:conditional :verified :proved} (:status r))
          (str "Law failed symbolic verification: " law " -> " r)))))

(deftest pure-enchant-fns-datafy-sobel-and-native-gpu-parity
  ;; 1. Pure-Enchant `:fns` shader AST (zero raw GLSL helper strings)
  (let [prog (batch/lit-atlas-program)
        fs   (get-in prog [:fragment :glsl])]
    (is (str/includes? fs "vec3 ec_tone_map(vec3 x)"))
    (is (str/includes? fs "return clamp(")))
  ;; 2. Pure-Enchant RGBA + Sobel tangent-space normal-map synthesis
  (let [flat-n (batch/heightfield->normal-rgba 4 4 (vec (repeat 16 0.5)))
        ramp-h (vec (for [_ (range 4) x (range 4)] (/ (double x) 3.0)))
        ramp-n (batch/heightfield->normal-rgba 4 4 ramp-h 2.0)]
    (is (= 64 (count (:rgba flat-n))))
    (is (= [128 128 255 255] (subvec (:rgba flat-n) 0 4)))
    (is (string? (:dataB64 flat-n)))
    ;; Increasing X height tilts tangent-space normal toward -X (< 128)
    (is (< (nth (:rgba ramp-n) (* 4 5)) 120)))
  ;; 3. Moldable `clojure.datafy/datafy` + `nav` AND JSON-safe plain maps
  (let [b (batch/batch
            {:attributes [[:a_pos 3] [:a_norm 3] [:a_uv 2]]
             :vertices [{:a_pos [-1 0 1] :a_norm [0 1 0] :a_uv [0 0]}
                        {:a_pos [ 1 0 1] :a_norm [0 1 0] :a_uv [1 0]}
                        {:a_pos [ 0 1 -1] :a_norm [0 1 0] :a_uv [0.5 1]}]
             :indices [0 1 2]
             :program (batch/lit-atlas-program)
             :textures [{:uniform :u_atlas :url "/a.png"}
                        {:uniform :u_normal :url "/n.png"}]})
        df-b (batch/datafy-batch b)
        sum  (datafy/datafy df-b)
        wire (datafy/nav sum :wire nil)
        shs  (datafy/nav sum :shaders nil)
        gv   (datafy/nav sum :gpu-view nil)
        gres (gpu/compile-and-verify-gpu-frame! gv)]
    ;; Plain inspect-batch encodes as JSON object (starts with "{", not quoted string)
    (is (str/starts-with? (json/encode (batch/inspect-batch b)) "{"))
    (is (= 1 (:primitives sum)))
    (is (string? (get wire "verticesB64")))
    (is (string? (:vertex shs)))
    ;; 4. Dual-target native GPU parity (Native GL + Web + TUI + Headless framebuffer)
    (is (= true (:ok? gres)))
    (is (pos? (:submitted gres)))
    (is (= [320 200] (:headless-dims gres)))
    (is (= {:dark true :light true} (:wcag gres)))))
