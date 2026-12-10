;; enchant-native/init/ecwm/gl_shell.ec — Wayland ecwm Noctalia Bar on Unified `loom.gl`.
;;
;; Demonstrates 100% shared rendering between Android (`ec-launcher`) and
;; Wayland (`ecwm`): builds the Noctalia floating pill bar & Harness Copilot
;; overlay as a pure-Enchant tree using `loom.paint` + `loom.gl/render!`,
;; submitting directly to the exact same `gl_ec.rs` OpenGL ES 3.0 engine.

(ns ecwm.gl-shell
  (:require [loom.paint :as paint]
            [loom.gl :as lgl]))

(defn noctalia-bar-tree
  "Build the ecwm Noctalia floating bar as a portable `loom.gl` tree."
  [st]
  (let [pal (paint/mobile-palette (or (:theme st) :night))
        ws (or (:workspace st) :all)
        win-cnt (count (or (:windows st) []))]
    {:type :box
     :props {:fill_width true :fill_height true :padding 10}
     :children
     [{:type :row
       :props {:fill_width true :align :center :gap 10}
       :children
       [{:type :row
         :props {:fill_width false :padding_left 14 :padding_right 14
                 :padding_top 8 :padding_bottom 8 :gap 12
                 :background (:pill pal) :corner_radius 999
                 :border_color (:border_hi pal) :border_width 1}
         :children
         [{:type :text :props {:text "✦ ecwm" :text_size 13 :text_color (:accent pal)}}
          {:type :text :props {:text (str (name ws) " · " win-cnt " wins") :text_size 12 :text_color (:ink-2 pal)}}]}
        {:type :spacer :props {:weight 1}}
        {:type :row
         :props {:fill_width false :padding_left 14 :padding_right 14
                 :padding_top 8 :padding_bottom 8 :gap 10
                 :background (:pill pal) :corner_radius 999
                 :border_color (:border pal) :border_width 1}
         :children
         [{:type :text :props {:text (:name pal) :text_size 12 :text_color (:accent pal)}}]}]}]}))

(defn render-bar-gl!
  "Render `ecwm`'s Noctalia bar through the unified `loom.gl` -> `gl_ec.rs` pipeline."
  [st vw vh]
  (lgl/render! (noctalia-bar-tree st) vw vh))

(defn attach-wayland-gl!
  "Frontier 4: Bind a Wayland `wl_egl_window` or DRM/GBM EGL window pointer
   directly into the unified `gl_ec.rs` renderer."
  [win-ptr vw vh]
  (ec.gl/attach-egl! win-ptr vw vh 1.0))
