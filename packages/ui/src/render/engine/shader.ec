;; Enchant Portable UI — Pure-Enchant SPIR-V 1.3 GPU UI Quad Compositor (`ui.render.engine.shader`).
;;
;; Delegates SPIR-V 1.3 emission to the shared `compute.shader` compiler (zero
;; hand-assembled opcode duplication, supporting both 8-word legacy quads and
;; 12-word gradient-enabled quads!) and dispatches on Vulkan (`compute.gpu/*`).
(ns ^:native ui.render.engine.shader
  "Pure-Enchant SPIR-V 1.3 GPU UI rounded-quad and gradient compute shader compiler."
  (:require [compute.shader :as cshader]))

(defn emit-ui-quad-shader
  "Compile the pure-Enchant SPIR-V 1.3 UI rounded-quad compute shader via `compute.shader`.
   Returns `{:words [...] :bytes <bytes> :local-x 64 :stride N :validation {...}}`."
  ([] (emit-ui-quad-shader 64))
  ([local-x] (emit-ui-quad-shader local-x 8))
  ([local-x stride]
   (cshader/compile-ui-quad-spirv local-x stride)))

(defonce ^:private cached-shader (atom nil))

(defn get-shader []
  (or @cached-shader
      (let [sh (emit-ui-quad-shader 64 8)]
        (reset! cached-shader sh)
        sh)))

(defn create-gpu-ctx
  "Allocate persistent Vulkan SSBOs for a `w × h` GPU UI compositor."
  [w h]
  (let [info (try (compute.gpu/info) (catch _ {:available false}))]
    (if-not (:available info)
      {:available false}
      (try
        (let [sh     (get-shader)
              npix   (* w h)
              b-pix  (compute.gpu/alloc-u32-ssbo npix)
              b-par  (compute.gpu/alloc-u32-ssbo [w h 0 0xff14171d])
              ;; Preallocate capacity for 1024 quads (8 u32s each = 8192 u32s)
              b-qd   (compute.gpu/alloc-u32-ssbo 8192)]
          {:available true
           :gpus (:gpus info)
           :w w :h h :cap-quads 1024
           :shader sh
           :b-pix b-pix
           :b-par b-par
           :b-qd  b-qd})
        (catch _ {:available false})))))

(defn free-gpu-ctx! [ctx]
  (when (:available ctx)
    (try (compute.gpu/free-ssbo! (:b-pix ctx)) (catch _ nil))
    (try (compute.gpu/free-ssbo! (:b-par ctx)) (catch _ nil))
    (try (compute.gpu/free-ssbo! (:b-qd ctx))  (catch _ nil)))
  :ok)

(defn render-quads-to-fb!
  "Dispatch the Vulkan SPIR-V UI quad shader and transfer pixels into `fb-id`."
  [ctx fb-id w h clear-argb quad-words]
  (if-not (:available ctx)
    {:gpu? false}
    (let [n-words (count quad-words)
          n-quads (quot n-words 8)
          groups  (max 1 (quot (+ (* w h) 63) 64))]
      (compute.gpu/patch-u32-ssbo! (:b-par ctx) 0 [w h n-quads clear-argb])
      (when (pos? n-words)
        (compute.gpu/patch-u32-ssbo! (:b-qd ctx) 0 quad-words))
      (let [d-us (compute.gpu/dispatch-indirect! (:bytes (:shader ctx))
                                                 [(:b-pix ctx) (:b-par ctx) (:b-qd ctx)]
                                                 groups)
            r-us (ec.gfx/load-gpu-ssbo! fb-id (:b-pix ctx))]
        {:gpu? true :quads n-quads :dispatch-us d-us :readback-us r-us}))))
