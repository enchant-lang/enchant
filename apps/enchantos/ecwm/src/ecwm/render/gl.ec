(ns ecwm.render.gl
  (:require [ecwm.shell :as shell] [ui.render.engine.scene :as scene] [ui.render.engine.gl :as gl]))

(def noctalia-bar-tree shell/bar-tree)

(defn render-bar-gl! [st vw vh]
  (let [layers (map scene/gl-display-list (shell/scenes (assoc st :width vw :height vh)))]
    (gl/submit! {:ops (vec (mapcat :ops layers)) :hits (vec (mapcat :hits layers))})))

(defn attach-wayland-gl! [win-ptr vw vh]
  (ec.gl/attach-egl! win-ptr vw vh 1.0))
