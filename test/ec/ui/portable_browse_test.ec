(ns portable-browse-test
  (:require [loom.parts :as p] [loom.motif :as motif] [loom.paint :as paint]
            [loom.systems :as systems] [ec.ui.layout :as layout] [ec.ui.portable :as ui]))

(def strip (motif/action-strip [{:label "Personal" :action [:choose :personal]}]))
(assert (= [:choose :personal] (ui/visible-click strip #{:choose} "[:choose :personal]")))
(assert (nil? (ui/visible-click strip #{:choose} "[:choose :managed]")))
(assert (nil? (ui/visible-click strip #{} "[:choose :personal]")))
(assert (nil? (ui/visible-click (p/button {:on-click [:repl/eval-code]} "Test")
                                #{:repl/eval-code} "[:repl/eval-code]")))
(def browse (p/element :browse (p/element :index {:key :list} strip)
                               (p/element :panel {:key :detail} "Details")))
(defn rectangles [width metrics]
  (let [nodes (layout/layout-tree browse width 800 metrics)]
    (mapv (fn [id] (:rect (some #(when (= id (:key %)) %) nodes))) [:list :detail])))

(doseq [scale [1 2]]
  (let [m (layout/gui-metrics-for :retro scale :pebble)
        [[x y w h] [xx yy ww hh]] (rectangles (* scale 900) m)
        [[a b c e] [aa bb]] (rectangles (* scale 800) m)]
    (assert (= y yy))
    (assert (= w (* scale 234)))
    (assert (> xx (+ x w)))
    (assert (= (+ xx ww) (* scale 900)))
    (assert (= a aa))
    (assert (>= bb (+ b e)))))
(doseq [mode [:light :dark]]
  (assert (every? :ok (paint/proofs systems/pebble mode))))
:ok
