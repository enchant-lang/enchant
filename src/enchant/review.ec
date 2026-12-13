(ns enchant.review
  (:require [ui.design.styles :as look] [ui.components :as p]))

;; A record, its numerical evidence and a selectable journal. The flow and
;; paints belong to UI so each surface gets the same hierarchy.
(look/deflook :review-page {:flow :stack :surface :base :ink :text
  :css "min-height:100vh;box-sizing:border-box;padding:0 clamp(16px,5vw,76px) 48px"})
(look/deflook :review-width {:flow :stack :w "100%" :max-w "1160px"
  :css "margin-inline:auto;min-width:0"})
(look/deflook :review-head :tag :header {:flow :row :align :center :justify :between :line-b :strong
  :css "min-height:68px;gap:12px"})
(look/deflook :review-brand {:type :heading :flow :inline :align :center :gap :related
  :css "font-size:25px;letter-spacing:-.04em"
  [:sub "::before"] {:css "content:'';width:20px;height:22px;background:repeating-linear-gradient(0deg,var(--i-accent) 0 3px,transparent 3px 7px);transform:skewY(-17deg)"}})
(look/deflook :review-intro {:flow :stack :gap :tight :pad [6 0 4]
  [:screen 760] {:pad [10 0 6]}})
(look/deflook :review-nav :tag :nav {:flow :row :gap :tight :line-b :normal})
(look/deflook :review-tab :tag :button {:type :body :pad [2 1] :ink :text-2
  :css "background:transparent;border:0;border-bottom:3px solid transparent;cursor:pointer;min-height:44px;font-family:system-ui,sans-serif;font-size:14px;line-height:1.2"
  [:sub "[aria-pressed=true]"] {:ink :accent :css "border-bottom-color:currentColor"}
  [:sub ":hover"] {:ink :accent}})
(look/deflook :review-columns {:flow :stack :gap :group :pad [5 0]
  [:screen 800] {:flow :grid :cols "minmax(0,1.85fr) minmax(16rem,1fr)" :align :start :gap :group :pad [7 0]}})
(look/deflook :review-card :tag :section {:flow :stack :gap :related :surface :surface :line :normal
  :css "min-width:0;padding:clamp(16px,3vw,36px);border-top:3px solid var(--i-text)"
  [:sub " button[data-paint]"] {:css "font-family:system-ui,sans-serif;font-size:14px;font-weight:600;line-height:1.25;letter-spacing:0;text-transform:none;min-height:44px"}})
(look/deflook :review-journal :tag :aside {:flow :stack :min-w 0
  [:sub "[data-open=false] [data-part=review-journal-list]"] {:flow :none}
  [:screen 800] {:gap :related :line-t :strong :pad [4 0] :css "grid-column:2;grid-row:1"}
  [:screen 800 :sub "[data-open=false] [data-part=review-journal-list]"] {:flow :stack}})
(look/deflook :review-journal-heading {:flow :none [:screen 800] {:flow :stack :gap :tight}})
(look/deflook :review-journal-toggle :tag :button {:flow :row :align :center :justify :between :surface :surface
  :line :normal :pad [2 3] :type :body :ink :text :css "cursor:pointer;min-height:44px;text-align:left"
  [:screen 800] {:flow :none}})
(look/deflook :review-journal-list {:flow :stack :css "max-height:28rem;overflow:auto"})
(look/deflook :review-row :tag :button {:flow :row :justify :between :align :center :gap :related :type :body
  :surface :none :ink :text :line-b :subtle :pad [3 2]
  :css "border-width:0 0 1px;cursor:pointer;text-align:start;min-height:48px"
  [:sub "[aria-pressed=true]"] {:surface :selected :css "box-shadow:inset 3px 0 var(--i-accent)"}
  [:sub ":hover"] {:surface :inset}})
(look/deflook :review-metrics {:flow :grid :cols 2 :gap :tight :line-t :subtle :line-b :subtle :pad [4 0]})
(look/deflook :review-number {:type :display :css "font-size:clamp(28px,4vw,52px);font-variant-numeric:tabular-nums;white-space:nowrap"})
(look/deflook :review-status :tag :p {:type :body :ink :text :surface :inset :line-l :strong :pad [2 3]})
(look/deflook :review-code :is :source-block {:css "white-space:pre-wrap;overflow-wrap:anywhere;margin:0"})
(look/deflook :review-label :tag :span {:type :label :ink :text-2})

(defn tab [id label selected? command]
  (p/element :review-tab {:key id :type "button" :aria-pressed (str selected?) :on-click command} label))

(defn metrics [pairs]
  (apply p/element :review-metrics
    (mapv (fn [[label value]]
            (p/element :group (p/element :review-label label) (p/element :review-number value))) pairs)))

(defn journal-row [id selected? command label detail value]
  (p/element :review-row {:key id :type "button" :aria-pressed (str selected?) :on-click command}
    (p/element :group (p/element :text label) (p/element :hint detail)) (p/element :code value)))
