;; packages/ui/src/style/material.ec — Optical Material Vocabulary for UI GLES3.
;;
;; Encodes CARI.institute optical glass / aero depth + Dieter Rams / Braun tactile
;; surface discipline as first-class reusable material tokens across Android,
;; Wayland (`ecwm`), and Loomux.

(ns ui.style.material
  "Optical glassmorphism and tactile surface material presets (:frosted-glass, :liquid-aero,
   :obsidian-veil, :pill-glass, :tactile-paper, :braun-matte) with blur, specular, and corner radius.")

(def materials
  "Named optical material presets consumed by `ui.render.engine.gl` -> `gl_ec.rs`."
  {:frosted-glass {:glass 0.86 :specular 0.24 :blur 2.8 :border_width 0.5 :corner_radius 22.0}
   :liquid-aero   {:glass 0.94 :specular 0.36 :blur 3.2 :border_width 0.6 :corner_radius 24.0}
   :tactile-paper {:glass 0.00 :specular 0.06 :blur 0.0 :border_width 0.5 :corner_radius 16.0}
   :braun-matte   {:glass 0.00 :specular 0.10 :blur 0.0 :border_width 0.5 :corner_radius 12.0}
   :obsidian-veil {:glass 0.90 :specular 0.18 :blur 3.4 :border_width 0.5 :corner_radius 26.0}
   :pill-glass    {:glass 0.84 :specular 0.28 :blur 2.4 :border_width 0.5 :corner_radius 999.0}})

(defn resolve-material
  "Resolve a material keyword or map into optical surface parameters, or `nil`."
  [spec]
  (cond
    (nil? spec) nil
    (keyword? spec) (get materials spec)
    (map? spec)
    (let [base (if (keyword? (:preset spec)) (or (get materials (:preset spec)) {}) {})]
      (merge base (dissoc spec :preset)))
    :else nil))

(defn with-material
  "Attach a named optical `:material` preset to a UI props map."
  [props mat-key]
  (assoc (or props {}) :material mat-key))
