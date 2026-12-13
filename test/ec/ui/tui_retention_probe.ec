;; One empty frame, one painted frame, then an unchanged frame. The only
;; mutable scratch allocation is the populated grid.
(ns ec.display.tui-retention-probe
  (:require [ec.display.terminal :as tui] [ec.display.theme :as theme]))

(def theme-data (theme/get-theme :dark))
(def line {:kind :hr :key :line :ir {} :rect [0 1 10 1] :inner [0 1 10 1]
           :clip [0 0 10 4] :inner-clip [0 0 10 4] :bw 0})

(fn []
  (let [blank (tui/paint-nodes [] 10 4 theme-data {})
        painted (tui/paint-nodes [line] 10 4 theme-data {})]
    (assert (= " " (get-in blank [1 0 0])))
    (assert (= "─" (get-in painted [1 9 0])))
    (assert (= "" (tui/diff-grids painted painted 10 4)))
    (assert (ec.str/contains? (tui/diff-grids blank painted 10 4) "──────────"))))
