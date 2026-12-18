(ns ui.patterns.sheet
  "Mobile-ready bottom/full sheets and anchored popovers using checked `ui.style`
   aspects (backdrop scrim, safe-area footer, min-height:0 scroll body, non-shrinking
   children, and WAI-ARIA dialog semantics)."
  (:require [ui.style :as look]))

(look/deflook :sheet-backdrop "Full-viewport backdrop scrim hosting a sheet."
  {:position :fixed :inset 0 :z 40 :flow :row :align :end :justify :center
   :opacity 0 :pointer-events :none :material :frosted-glass
   :motion {:props [:opacity] :speed :fast}
   [:on :open] {:opacity 1 :pointer-events :auto}})

(look/deflook :sheet-surface "Slide-up bottom or full-screen modal sheet."
  {:flow :stack :w :full :max-w 140 :max-h "92dvh" :overflow :hidden
   :surface :surface :line :normal :radius :surface :depth 3
   :motion {:props [:transform] :speed :slow :ease :spring}
   [:variant :full] {:h :viewport :max-h :viewport :radius :none}})

(look/deflook :sheet-grabber "Touch grabber bar for swipe-to-dismiss sheets."
  {:flow :row :justify :center :pad [2.5 0 1 0] :shrink 0 :touch-action :none :cursor :grab})

(look/deflook :sheet-hdr "Sticky sheet header (never shrinks under scroll)."
  {:flow :row :align :center :justify :between :gap :related
   :pad [2.5 3.5] :shrink 0 :line-b :normal :surface :surface})

(look/deflook :sheet-body "Scrollable sheet body with non-shrinking children."
  {:flow :stack :gap :related :grow 1 :min-h 0
   :overflow-y :auto :overscroll-y :contain :pad [4 4]
   [:sub " > *"] {:shrink 0 :min-w 0}})

(look/deflook :sheet-foot "Sticky sheet footer with safe-area bottom inset."
  {:flow :stack :gap :tight :shrink 0
   :pad [2.5 3.5] :safe-pad {:bottom 3} :line-t :normal :surface :surface})

(look/deflook :ui-popover "Anchored floating menu with bounded height & scroll."
  {:position :absolute :z 35 :flow :stack :gap :tight
   :min-w 52 :max-w 80 :max-h 70 :overflow-y :auto :overscroll-y :contain
   :pad [2 2] :surface :overlay :line :normal :radius :surface :depth 2})

(defn mobile-sheet
  "Render a semantic, accessible mobile bottom/full sheet.
   `opts`:
     :id       — DOM id for the backdrop
     :title    — heading text (rendered as `<h2>` linked via `aria-labelledby`)
     :open?    — whether open
     :full?    — full-viewport height when true
     :header-right — optional right-side header controls
     :on-close — event vector for backdrop/close click
     :body     — body hiccup (placed inside scrollable `:sheet-body`)
     :footer   — optional sticky footer hiccup"
  [{:keys [id title open? full? header-right on-close body footer]}]
  (let [tid (str (or id "sheet") "-title")]
    [:div (cond-> {:data-part "sheet-backdrop"
                   :id id
                   :aria-hidden (if open? "false" "true")
                   :data-open (when open? "true")}
            on-close (assoc :on-click on-close))
     [:div {:data-part "sheet-surface"
            :data-variant (when full? "full")
            :role "dialog"
            :aria-modal "true"
            :aria-labelledby tid}
      (when-not full?
        [:div {:data-part "sheet-grabber" :aria-hidden "true"}
         [:div {:style (look/look {:w 9.5 :h 1 :radius :pill :surface :hover})}]])
      [:div {:data-part "sheet-hdr"}
       [:h2 {:id tid :style (look/look {:type :heading :ink :text :truncate true})} (or title "")]
       (or header-right
           (when on-close
             [:button {:type "button" :aria-label "Close" :on-click on-close
                       :style (look/look {:min-w 11 :min-h 11 :flow :inline :align :center :justify :center
                                          :radius :control :cursor :pointer :appearance :none :ink :text-2})}
              "×"]))]
      [:div {:data-part "sheet-body" :data-scroll-guard "preserve"}
       body]
      (when footer
        [:div {:data-part "sheet-foot"} footer])]]))

(defn popover
  "Render an anchored scrollable popover menu."
  [{:keys [id open? label items]}]
  [:div {:data-part "ui-popover"
         :id id
         :role "menu"
         :aria-label (or label "Options")
         :hidden (when-not open? true)}
   (for [{:keys [label on-click disabled?]} items]
     [:button {:type "button" :role "menuitem" :disabled disabled? :on-click on-click
               :style (look/look {:flow :row :align :center :gap :tight :w :full :min-h 11
                                  :pad [2 3] :radius :control :text-align :left
                                  :cursor :pointer :appearance :none :ink :text})}
      label])])
