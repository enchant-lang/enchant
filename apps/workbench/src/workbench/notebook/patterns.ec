(ns workbench.notebook.patterns (:require [workbench.notebook.components :as part]))
(defn switcher [label term choices selected]
  (into [:div {:class "tabs" :role "group" :aria-label label}]
        (mapv (fn [[value title]] (part/choice term value title selected)) choices)))

(defn scrubber [label term n j]
  (into [:div {:class "scrub" :role "group" :aria-label label}]
    (mapv (fn [i]
            [:button {:type "button" :class (if (= i j) "playing" "beat")
                      :aria-pressed (if (= i j) "true" "false")
                      :aria-label (str label " " (inc i) " of " n)
                      :value (str i) :data-ev-click term} (str (inc i))]) (range n))))
