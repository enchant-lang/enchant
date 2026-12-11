(ns ec.ui.motifs
  (:require [loom.motif :as motif]
            [ec.ui.keymap :as keymap]))

(def keyed motif/keyed)
(def filter-commands motif/filter-commands)
(defn command-palette [opts]
  (motif/command-palette (assoc opts :hint-for
                           keymap/hint-for)))
(def split-peek motif/split-peek)
(def outline-strip motif/outline-strip)
(def repl-bar motif/repl-bar)
(def history-bar motif/history-bar)
