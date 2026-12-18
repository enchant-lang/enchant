(ns ui.patterns.shell
  "Adaptive application shell: desktop split-pane (sidebar rail + main + optional
   detail panel) that collapses cleanly to a mobile 100dvh viewport with a
   scroll-safe main region and safe-area bottom tabbar."
  (:require [ui.style :as look]
            [ui.catalog :as part]
            [ui.components.controls]))

(look/deflook :app-shell "Top-level adaptive desktop/mobile application shell."
  {:flow :stack :h :viewport :max-w :full :overflow :hidden :overscroll :none
   :surface :base :ink :text :position :relative :box-sizing :border-box
   [:screen 960] {:flow :grid :cols [64 {:fr 1 :min 0}]}})

(look/deflook :app-rail "Desktop left navigation rail (hidden on phones)."
  {:flow :none
   [:screen 960] {:flow :stack :gap :related :pad [4 3] :surface :surface
                  :line-r :normal :overflow-y :auto :overscroll-y :contain
                  :min-h 0 :shrink 0}})

(look/deflook :app-header "Top shell bar with title, status, and primary tools."
  {:flow :row :align :center :justify :between :gap :related
   :pad [3 4] :safe-pad {:top 3} :shrink 0 :surface :base :line-b :subtle})

(look/deflook :app-scroll "Primary vertical scroll container for the active screen."
  {:flow :stack :gap :related :grow 1 :min-h 0
   :overflow-y :auto :overscroll-y :contain :pad [0 4 24 4]})

(look/deflook :app-tabbar "Mobile bottom navigation bar with safe-area padding."
  {:flow :row :align :center :justify :around :gap :tight
   :position :fixed :left 0 :right 0 :bottom 0 :z 30
   :pad [2 2] :safe-pad {:bottom 2}
   :surface :surface :line-t :normal :material :frosted-glass
   [:screen 960] {:flow :none}})

(look/deflook :app-tab-btn "One destination button in the mobile bottom tabbar."
  :is :pressable :tag :button
  {:flow :stack :align :center :justify :center :gap 1
   :min-w 12 :min-h 11 :pad [1 2] :radius :control :ink :text-2 :type :small
   :cursor :pointer :appearance :none :user-select :none
   [:on :selected] {:ink :accent :font-weight 700}})

(defn app-shell
  "Render an adaptive desktop+mobile shell.
   `opts`:
     :title       — heading text
     :kicker      — optional small label above title
     :nav-label   — aria-label for primary navigation (default \"Primary navigation\")
     :tabs        — vector of `{:id :label :icon :active? :badge :on-click :href}` (<= 4)
     :tools       — optional header action nodes
     :sidebar     — optional extra desktop sidebar nodes
     :detail      — optional desktop split detail panel
     :body        — main view hiccup"
  [{:keys [title kicker nav-label tabs tools sidebar body]}]
  (let [nlabel (or nav-label "Primary navigation")
        render-nav-item
        (fn [{:keys [id label icon active? badge on-click href]}]
          (let [attrs (cond-> {:data-part "app-tab-btn"
                               :id (when id (str "nav-" (name id)))
                               :aria-current (when active? "page")
                               :data-selected (when active? "true")}
                        on-click (assoc :on-click on-click)
                        href (assoc :href href))]
            (if href
              [:a attrs (when icon icon) [:span label] (when badge [:span {:data-part "badge"} badge])]
              [:button (assoc attrs :type "button") (when icon icon) [:span label]
               (when badge [:span {:data-part "badge"} badge])])))]
    [:div {:data-part "app-shell"}
     [:aside {:data-part "app-rail"}
      [:nav {:aria-label nlabel}
       (for [t tabs] (render-nav-item t))]
      sidebar]
     [:div {:style (look/look {:flow :stack :grow 1 :min-h 0 :min-w 0 :overflow :hidden})}
      [:header {:data-part "app-header"}
       [:div {:style (look/look {:flow :stack :gap 0.5 :min-w 0})}
        (when kicker [:span {:style (look/look {:type :small :ink :text-3 :truncate true})} kicker])
        [:h1 {:style (look/look {:type :title :ink :text :truncate true})} (or title "App")]]
       (when (seq tools)
         [:div {:style (look/look {:flow :row :align :center :gap :tight :shrink 0})} tools])]
      [:main {:data-part "app-scroll" :id "mainView" :data-scroll-guard "preserve"}
       body]]
     (when (seq tabs)
       [:nav {:data-part "app-tabbar" :aria-label nlabel}
        (for [t tabs] (render-nav-item t))])]))
