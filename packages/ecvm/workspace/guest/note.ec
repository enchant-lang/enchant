(ns note (:require [ui.render.desktop.wayland :as wl]))

(defn edit [s event]
  (case (:key event)
    :backspace (subs s 0 (max 0 (dec (count s))))
    :char (if (< (count s) 38) (str s (:ch event)) s)
    s))

(defn main []
  (let [c (wl/connect! {:title "Workspace note" :app-id "ecvm.note" :width 720 :height 320})
        fb (ec.gfx/create 720 320)
        file "/work/note.txt"]
    (loop [s (if (ec.io.files/exists? file) (ec.io.files/read file) "") last-frame nil]
      (let [events (wl/poll-events! c)
            text (reduce edit s events)]
        (when (not= s text) (ec.io.files/write file text))
        (when (and (:configured? @c) (or (not= text last-frame) (seq events)))
          (ec.gfx/fill-rect fb 0 0 720 320 0xff111c31)
          (ec.gfx/fill-rect fb 0 0 720 5 0xff65e7b5)
          (ec.gfx/draw-text fb 36 38 "ECVM   /   WAYLAND" 0xff65e7b5 2)
          (ec.gfx/draw-text fb 36 104 "/work/note.txt" 0xffb6c4e5 2)
          (ec.gfx/draw-text fb 36 166 (str text "_") 0xffffffff 2)
          (ec.gfx/draw-text fb 36 264 "Type to edit   /   Changes save inside this VM" 0xffb6c4e5 1)
          (wl/present-fb! c fb 720 320 720 320 1.0))
        (when-not (:closed? @c)
          (ec.os/poll [(:fd @c)] 100)
          (recur text (when (:configured? @c) text)))))))
