;; Browser-node compatible UI vocabulary. All handlers are data terms.
(ns workbench.notebook.components)
(defn action [term value label style]
  [:button {:data-ev-click term :value (str value) :class style :type "button"} label])

(defn disclosure [id title open]
  [:button {:data-ev-click "collapse" :value (str id) :class "disclosure" :type "button"
            :aria-label (str "Fold " title) :aria-expanded (if open "true" "false")}
   [:span {:aria-hidden "true"} (if open "⌄" "›")]])

(defn state-chip [label id value caption tone]
  [:button {:type "button" :class (str "state " tone) :value (str id)
            :aria-label (str label " · " caption) :title (str "Change " label)
            :data-ev-click "field"} caption [:span {:aria-hidden "true"} "⌄"]])

(defn task [id label done]
  [:button {:value (str id) :data-ev-click "field" :type "button"
            :class (if done "task done" "task") :role "checkbox"
            :aria-label label :aria-checked (if done "true" "false")}
   [:span {:aria-hidden "true"} (if done "✓" " ")]])

(defn choice [term value title selected]
  [:button {:data-ev-click term :type "button" :value (str value)
            :aria-pressed (if (= selected value) "true" "false")
            :class (if (= selected value) "active" "quiet")} title])

;; The browser owns composition and caret motion. The host receives one text
;; value when the user leaves the field or finishes with Ctrl/Command+Enter.
(defn inline [term label content multiline]
  (let [empty (= "" content)
        attrs {:id (str "ink-" term) :contenteditable "plaintext-only" :data-ev-commit term :role "textbox"
               :aria-label label :aria-multiline (if multiline "true" "false")
               :spellcheck "false" :class "ink"}]
    [:span (if empty (assoc attrs :data-empty "true") attrs) (if empty "​" content)]))
