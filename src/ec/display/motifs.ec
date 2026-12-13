(ns ec.display.motifs
  (:require [ui.patterns :as motif]
            [ec.display.keyboard :as keymap]))

(defn keyed [attrs & keys] (apply motif/keyed attrs keys))
(defn filter-commands [commands query] (motif/filter-commands commands query))
(defn command-palette [opts]
  (motif/command-palette (assoc opts :hint-for keymap/hint-for)))
(defn split-peek [opts left right] (motif/split-peek opts left right))
(defn outline-strip [opts headings] (motif/outline-strip opts headings))
(defn repl-bar [opts] (motif/repl-bar opts))
(defn history-bar [opts] (motif/history-bar opts))
