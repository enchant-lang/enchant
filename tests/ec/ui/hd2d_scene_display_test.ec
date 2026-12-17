(ns hd2d-scene-display-test
  "Verify the HD-2D normal-mapped game + Loom frosted HUD + offscreen :render-target
   Forecast Ghost scene compiles cleanly across Native GPU (gl_ec.rs), Web, TUI,
   and headless framebuffer rendering without any browser or Playwright dependency."
  (:require [clojure.string :as str]
            [ui.render.desktop.gpu :as gpu-gui]
            [ui.render.engine.scene :as scene]
            [ui.render.session :as live]
            [ui.render.terminal :as tui]
            [ui.render.web :as web]))

(ec.sys/load-file "examples/hd2d-gpu-ui/scene.ec")

(let [albedo-tid (ec.gl/upload-texture! 2 2 (vec (repeat 16 240)))
      normal-tid (ec.gl/upload-texture! 2 2 (vec (repeat 16 128)))
      tree (examples.hd2d-gpu-ui.scene/hd2d-valley-view
             {:sun-phase 0.42
              :essence 240
              :stage "IV · Sky-Catapult Mastery"
              :sprite-albedo albedo-tid
              :sprite-normal normal-tid})
      frame (scene/gl-frame tree 640 400 :loom {:inspect? true})
      ops (:ops frame)
      submitted (ec.gl/submit! ops)
      web-out (str (web/compile-tree tree :loom))
      sess (live/create-session {:id :hd2d-test-sess :view (fn [_] tree) :private-view true})
      tui-out (:text (tui/render-headless sess 90 28))
      headless (gpu-gui/render-headless sess {:width 320 :height 200 :scale 1.0})]
  (assert (some #(= :shader (:op %)) ops) "HD-2D scene emits compiled GLSL shader ops")
  (assert (some #(= :mesh (:op %)) ops) "HD-2D scene emits triangulated isometric tile & arc meshes")
  (assert (some #(and (= :image (:op %)) (:textures %)) ops) "HD-2D scene emits multi-texture normal-mapped sprite")
  (assert (some #(and (= :push-layer (:op %)) (= :forecast-ghost (:render-target %))) ops)
          "HD-2D scene renders 60s Forecast Ghost into offscreen FBO render-target")
  (assert (some #(and (= :image (:op %)) (= :forecast-ghost (get-in % [:source :render-target]))) ops)
          "Loom HUD displays offscreen Forecast Ghost FBO via [:image {:src {:render-target ...}}]")
  (assert (pos? submitted) "ec.gl/submit! accepts complete HD-2D + Loom HUD Display List")
  (assert (str/includes? web-out ":canvas") "Web projects HD-2D world canvas")
  (assert (str/includes? tui-out "Sky-Catapult Mastery") "TUI projects Loom HUD title cleanly")
  (assert (= 320 (:w headless)) "Headless framebuffer render completes without browser")
  (assert (:ok (examples.hd2d-gpu-ui.scene/hud-contrast-audit :loom :dark)) "Loom dark HUD passes WCAG contrast audit")
  (assert (:ok (examples.hd2d-gpu-ui.scene/hud-contrast-audit :loom :light)) "Loom light HUD passes WCAG contrast audit")
  (ec.gl/free-texture! albedo-tid)
  (ec.gl/free-texture! normal-tid))

(println "hd2d_scene_display_test: ALL PASSED")
