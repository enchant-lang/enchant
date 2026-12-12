;; Browser-node compatible Loom vocabulary. All handlers are data terms.
(ns loom.parts.notebook)
(defn action [term value label style]
  [:button {:data-ev-click term :value (str value) :class style :type "button"} label])

(defn disclosure [id title open]
  [:button {:data-ev-click "collapse" :value (str id) :class "disclosure" :type "button"
            :aria-expanded (if open "true" "false")}
   [:span {:aria-hidden "true"} (if open "⌄" "›")] title])

(defn state-chip [label id value caption tone]
  [:button {:type "button" :class (str "state " tone) :value (str id)
            :aria-label (str label " · " caption) :title (str "Change " label)
            :data-ev-click "field"} caption [:span {:aria-hidden "true"} "⌄"]])

(defn task [id label done]
  [:button {:value (str id) :data-ev-click "field" :type "button"
            :class (if done "task done" "task") :role "checkbox"
            :aria-checked (if done "true" "false")}
   [:span {:aria-hidden "true"} (if done "✓" " ")] label])

(defn choice [term value title selected]
  [:button {:data-ev-click term :type "button" :value (str value)
            :aria-pressed (if (= selected value) "true" "false")
            :class (if (= selected value) "active" "quiet")} title])
