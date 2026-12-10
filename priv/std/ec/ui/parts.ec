;; Enchant Portable UI — Loom & Modern (shadcn) Parts (`ec.ui.parts`).
;;
;; Portable, pure-Enchant implementation of Loom's component vocabulary
;; (`loom.kit` + `loom.parts`) styled with shadcn/ui-inspired Modern defaults
;; and semantic graphical primitives (`:progress`, `:checkbox`, `:disclosure`,
;; `:icon`, `:dialog`) so:
;;   - Modern GPU GUI renders clean shadcn-style vector UI (TrueType + SDF icons + focus rings)
;;   - Retro GPU GUI renders classic 8x8 pixel-art / ASCII heritage style
;;   - TUI renders crisp terminal Unicode glyphs
;;   - Web renders real styled HTML/CSS/SVG components
(ns ec.ui.parts
  (:require [clojure.string :as str]))

(defn- opts-of [args]
  (if (and (seq args) (map? (first args))) (first args) {}))

(defn- body-of [args]
  (if (and (seq args) (map? (first args))) (rest args) args))

(defn- paint-attr [tone weight]
  (let [t (or tone :neutral)
        w (or weight :soft)]
    {:paint [t w]
     :data-paint (str (name t) "-" (name w))
     :data-ec-paint (str (name t) "-" (name w))}))

;; ── Structural / Layout Parts (loom.kit) ────────────────────────────────────

(defn bar
  "Top/bottom chrome strip: horizontal spread, vertically centered."
  [& args]
  (let [opts (opts-of args)
        base (merge {:look [:row :between :align-center {:gap :related :pad [:tight :related]
                                                         :surface :surface :border :subtle :radius :surface}]}
                    (dissoc opts :look))
        base (if (:look opts) (assoc base :look (:look opts)) base)]
    (into [:header base] (body-of args))))

(defn panel
  "A titled/bordered region holding related content."
  [& args]
  (let [opts (opts-of args)
        look (or (:look opts) [:card :stack {:gap :tight :pad :related :surface :surface :border :subtle :grow true}])
        base (merge (dissoc opts :look) {:look look :data-part "panel"})]
    (into [:section base] (body-of args))))

(defn card
  "An elevated card surface (auto steps down when nested via `ec.surface`)."
  [& args]
  (let [opts (opts-of args)
        look (or (:look opts) [:card :stack {:gap :tight :pad :related}])
        base (merge (dissoc opts :look) {:look look :data-part "card"})]
    (into [:div base] (body-of args))))

(defn stack [& args]
  (let [opts (opts-of args)
        gap  (or (:gap opts) :related)
        base (merge (dissoc opts :gap :look)
                    {:look (or (:look opts) [:stack {:gap gap}])})]
    (into [:div base] (body-of args))))

(defn cluster [& args]
  (let [opts (opts-of args)
        gap  (or (:gap opts) :tight)
        base (merge (dissoc opts :gap :look)
                    {:look (or (:look opts) [:row :align-center {:gap gap}])})]
    (into [:row base] (body-of args))))

(defn spread [& args]
  (let [opts (opts-of args)
        gap  (or (:gap opts) :related)
        base (merge (dissoc opts :gap :look)
                    {:look (or (:look opts) [:row :between :align-center {:gap gap}])})]
    (into [:row base] (body-of args))))

(defn scroll-pane
  "Scrollable vertical region keyed by `:key` for synchronized scroll state."
  [& args]
  (let [opts (opts-of args)
        base (merge (dissoc opts :look)
                    {:data-ec-scroll "1"
                     :look (or (:look opts) [:stack {:gap :tight :pad [:tight :none] :grow true}])})]
    (into [:scroll base] (body-of args))))

(defn divider []
  [:hr {:look {:border :subtle}}])

;; ── Interactive & Graphical Primitives (Modern shadcn / Loom) ───────────────

(defn icon
  "Semantic vector icon (`:check`, `:chevron-down`, `:chevron-right`, `:search`,
   `:close`, `:play`, `:plus`, `:dot`)."
  [opts]
  [:icon (merge {:data-part "icon" :size 13 :tone :muted} opts)])

(defn disclosure
  "Semantic fold/expand chevron control (`:open?`, `:on-click`)."
  [opts]
  [:disclosure (merge {:data-part "disclosure"
                       :open? (boolean (:open? opts))}
                      (dissoc opts :open?))])

(defn- variant->paint [opts]
  (case (:variant opts)
    :default     [:accent :solid]
    :primary     [:accent :solid]
    :secondary   [:neutral :soft]
    :outline     [:neutral :outline]
    :ghost       [:neutral :plain]
    :destructive [:danger :solid]
    [(get opts :tone :neutral) (get opts :weight :outline)]))

(defn button
  "Modern shadcn / Loom button.
   Supports either shadcn `:variant` (`:primary`, `:secondary`, `:outline`, `:ghost`, `:destructive`)
   or Loom `:tone` + `:weight` (`:solid`, `:soft`, `:outline`, `:plain`)."
  [& args]
  (let [opts   (opts-of args)
        [tone weight] (variant->paint opts)
        off?   (boolean (:disabled? opts))
        p-map  (paint-attr tone weight)
        bdr    (if (= weight :plain) :none :subtle)
        base   (merge (dissoc opts :variant :tone :weight :disabled? :look)
                      p-map
                      {:data-part "button"
                       :type "button"
                       :border bdr
                       :look (or (:look opts)
                                 [:row :align-center :clickable
                                  {:gap :tight :pad [:hair :related] :radius :control :inline true}])})
        base   (if off? (assoc (dissoc base :on-click) :disabled true) base)]
    (into [:button base] (body-of args))))

(defn badge
  "Modern shadcn / Loom status pill: `(badge {:tone :warning :weight :soft} \"TODO\")`."
  [& args]
  (let [opts   (opts-of args)
        tone   (get opts :tone :neutral)
        weight (get opts :weight :outline)
        p-map  (paint-attr tone weight)
        base   (merge (dissoc opts :tone :weight :look)
                      p-map
                      {:data-part "badge"
                       :look (or (:look opts)
                                 [:pill {:type :mono-label :inline true}])})]
    (into [:badge base] (body-of args))))

(defn kbd
  "Keyboard shortcut chip."
  [& body]
  (into [:span {:data-part "kbd"
                :look {:type :mono-label :ink :text-3 :surface :sunken :border :subtle
                       :radius :control :pad [:hair :tight] :inline true}}]
        body))

(defn check
  "Semantic clickable checkbox (`:checked?`, `:label`, `:on-click`).
   Renders as a crisp shadcn checkbox + SDF checkmark on Modern GUI/Web,
   and `[x]`/`[ ]` on Retro/TUI."
  [opts]
  (let [checked? (boolean (:checked? opts))
        label    (or (:label opts) "")]
    [:checkbox (merge (dissoc opts :checked? :label)
                      {:data-part "check"
                       :role "checkbox"
                       :checked? checked?
                       :label label
                       :aria-checked (if checked? "true" "false")})]))

(defn segmented
  "Modern shadcn TabsList / segmented control:
   `{:key :mode :value cur :options [[v label] ...] :on-pick (fn [v] ...)}`."
  [opts]
  (let [cur     (:value opts)
        options (or (:options opts) [])
        on-pick (:on-pick opts)
        base-k  (or (:key opts) :seg)]
    (into [:row {:data-part "segmented"
                 :role "listbox"
                 :look [:row :align-center {:gap :hair :pad :hair :surface :sunken
                                            :border :subtle :radius :control :inline true}]}]
          (mapv (fn [opt]
                  (let [v    (nth opt 0)
                        lbl  (nth opt 1)
                        sel? (= v cur)]
                    [:button {:key (keyword (str (name base-k) "-" (name (if (keyword? v) v (keyword (str v))))))
                              :data-part "tab-trigger"
                              :type "button"
                              :aria-selected (if sel? "true" "false")
                              :border (if sel? :normal :none)
                              :on-click (when on-pick (on-pick v))
                              :look [:row :align-center :clickable
                                     {:gap :hair :pad [:hair :tight] :radius :control :inline true
                                      :surface (if sel? :selected :plain)
                                      :ink     (if sel? :text :text-3)
                                      :type    (if sel? :label :body)}]}
                     lbl]))
                options))))

(defn progress
  "Semantic progress bar (`:value`, `:max`, `:tone`, `:caption`).
   Renders as a smooth shadcn pill track + filled indicator on Modern GUI/Web,
   and `[#####---]` on Retro/TUI."
  [opts]
  [:progress (merge {:data-part "progress"
                     :value (max 0 (or (:value opts) 0))
                     :max (max 1 (or (:max opts) 100))
                     :tone (or (:tone opts) :accent)
                     :width (max 6 (or (:width opts) 10))
                     :bar-w (or (:bar-w opts) 84)}
                    (select-keys opts [:key :caption :label]))])

(defn code-block
  "Styled monospace code block with language badge and live `:on-run` eval button."
  [opts code-text]
  (let [lang    (or (:lang opts) "text")
        on-run  (:on-run opts)
        result  (:result opts)]
    [:div {:data-part "code-block"
           :look [:stack {:gap :tight :surface :sunken :border :subtle :radius :surface :pad :related}]}
     [:row {:look [:row :between :align-center {:gap :tight}]}
      (badge {:tone :neutral :weight :outline} lang)
      (when on-run
        (button {:key (or (:run-key opts) :run-code)
                 :variant :primary
                 :on-click on-run}
                "Eval Live"))]
     [:pre {:look {:type :mono :ink :text :surface :plain :border :none :pad [:hair :none]}}
      code-text]
     (when (some? result)
       [:row {:look [:row :align-center {:gap :tight :surface :inset :border :subtle :pad [:hair :tight] :radius :control}]}
        (badge {:tone (if (:ok result) :success :danger) :weight :soft}
               (if (:ok result) "=>" "ERR"))
        [:span {:look {:type :mono :ink (if (:ok result) :success :danger) :grow true}}
         (str (:text result))]])]))
