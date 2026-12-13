(ns enchant.experiment
  (:require [ui.design.styles :as look] [ui.components :as p]))

;; A source receipt feeds two executable paths. All positions are relative to
;; the two endpoints, so the fork stays attached as its labels wrap.
(look/deflook :experiment-page {:flow :stack :surface :base :ink :text :css "min-height:100vh;box-sizing:border-box;padding:0 clamp(16px,4vw,64px) 40px"})
(look/deflook :experiment-wrap {:flow :stack :w "100%" :max-w "1200px" :css "margin:auto;margin-block:0;min-width:0"})
(look/deflook :experiment-head :tag :header {:flow :wrap :align :center :justify :between :line-b :strong :pad [3 0]})
(look/deflook :experiment-stage {:flow :stack :css "margin:clamp(14px,2.5vw,34px) 0 0;background:#152825;color:#f7f4e8;border-radius:16px;overflow:hidden;isolation:isolate"})
(look/deflook :experiment-hero {:flow :stack :gap :related :css "padding:clamp(20px,3vw,44px);background-image:radial-gradient(#496159 1px,transparent 1px);background-size:20px 20px"
  [:screen 820] {:flow :grid :cols "minmax(0,.95fr) minmax(0,1.1fr)" :gap :section :align :center}})
(look/deflook :experiment-title :tag :h1 {:type :display :css "color:#fff9eb;font-family:Georgia,'DejaVu Serif',serif;font-size:clamp(39px,5.5vw,76px);font-weight:400;line-height:1.01;letter-spacing:-.055em;margin:0"})
(look/deflook :experiment-copy :tag :p {:type :body :css "color:#d4e0d6;line-height:1.5;font-family:system-ui,sans-serif;max-width:43ch;margin:0;font-size:clamp(14px,1.3vw,17px)"})
(look/deflook :experiment-kicker {:type :label :css "color:#b8ecc5;letter-spacing:.14em"})
(look/deflook :experiment-graph {:flow :grid :align :center :cols "minmax(0,.85fr) clamp(26px,4vw,64px) minmax(0,1fr)"
  :css "grid-template-rows:1fr 1fr;min-width:0;row-gap:12px;padding:12px 0"})
(look/deflook :experiment-origin {:flow :stack :justify :center :gap :tight :css "grid-column:1;grid-row:1/3;min-width:0;color:#fff7e6;background:#203934;border:1px solid #69847b;border-radius:8px;padding:clamp(10px,1.6vw,23px)"})
(look/deflook :experiment-wire {:css "grid-column:2;grid-row:1/3;position:relative;align-self:stretch"
  [:sub "::before"] {:css "content:'';position:absolute;left:0;right:52%;top:50%;border-top:2px solid #b4c4ad"}
  [:sub "::after"] {:css "content:'';position:absolute;left:48%;right:0;top:calc(25% - 3px);bottom:calc(25% - 3px);border:2px solid #92d7ae;border-right:0;border-top-color:#f2ab86;border-radius:12px 0 0 12px"}})
(look/deflook :experiment-end {:flow :stack :gap :tight :css "grid-column:3;grid-row:1;min-width:0;color:#ffd2b4;background:#3a312a;border:1px solid #916f55;border-radius:8px;padding:clamp(10px,1.5vw,21px)"
  [:sub "[data-branch=private]"] {:css "grid-row:2;background:#254235;border-color:#59856a;color:#b4f6c8"}
  [:sub "[data-branch=blocked]"] {:css "grid-row:2;background:#412e2e;color:#ffc4b5;border-color:#ae7869"}})
(look/deflook :experiment-amount {:type :display :css "font:500 clamp(22px,3vw,44px)/1.08 Georgia,'DejaVu Serif',serif;letter-spacing:-.04em;color:inherit;font-variant-numeric:tabular-nums;overflow-wrap:anywhere"})
(look/deflook :experiment-label {:type :label :css "font:600 11px/1.4 system-ui,sans-serif;letter-spacing:.08em;text-transform:uppercase;color:inherit"})
(look/deflook :experiment-console {:flow :stack :gap :related :css "padding:clamp(16px,2vw,28px) clamp(20px,3vw,44px);border-top:1px solid #536863;background:#1c312d"
  [:screen 760] {:flow :row :justify :between :align :center}})
(look/deflook :experiment-diff {:flow :stack :gap :tight :css "min-width:0;color:#f6ede1"})
(look/deflook :experiment-line :tag :code {:type :data :css "display:block;white-space:pre-wrap;overflow-wrap:anywhere;font:14px/1.5 ui-monospace,monospace;color:#f1b699"
  [:sub "[data-side=proposal]"] {:css "color:#aff0be"}})
(look/deflook :experiment-run :tag :button {:type :heading :css "background:#b8f0c6;color:#10291d;min-height:48px;padding:10px 23px;border:1px solid #cfffd9;border-radius:6px;cursor:pointer;font:650 16px/1.2 system-ui,sans-serif;white-space:normal"
  [:sub ":hover"] {:css "background:#d4ffdc"} [:sub ":focus-visible"] {:css "outline:3px solid white;outline-offset:3px"}})
(look/deflook :experiment-controls {:flow :wrap :align :center :gap :related :line-b :normal :pad [3 0]
  [:sub " button"] {:css "font:600 14px/1.2 system-ui,sans-serif;text-transform:none;letter-spacing:normal;min-height:42px"}})
(look/deflook :experiment-results {:flow :stack :gap :related :pad [5 0]})
(look/deflook :experiment-cards {:flow :stack :gap :related [:screen 700] {:flow :grid :cols 3}})
(look/deflook :experiment-reading {:flow :stack :gap :tight :surface :surface :line :normal :pad 4
  :css "min-width:0;border-radius:8px;border-top:3px solid var(--i-accent)"})

(defn fork-graph [label amount observed-label recorded replay-label proposal rejected?]
  (p/element :experiment-graph {:aria-label "Recorded input and two execution paths"}
    (p/element :experiment-origin (p/element :experiment-label label) (p/element :experiment-amount amount))
    (p/element :experiment-wire {:aria-hidden "true"})
    (p/element :experiment-end (p/element :experiment-label observed-label) (p/element :experiment-amount recorded))
    (p/element :experiment-end {:data-branch (if rejected? "blocked" "private")}
      (p/element :experiment-label replay-label) (p/element :experiment-amount proposal))))

(defn reading [label value detail]
  (p/element :experiment-reading (p/element :review-label label)
    (p/element :title value) (p/element :prose detail)))

(look/deflook :experiment-table {:css "overflow:auto;max-width:100%"
  [:sub " table"] {:css "width:100%;border-collapse:collapse;font-family:system-ui,sans-serif;font-size:14px;text-align:left"}
  [:sub " th, [data-part=experiment-table] td"] {:css "padding:10px;border-bottom:1px solid var(--l-subtle)"}
  [:sub " tr[data-changed=true]"] {:surface :selected :css "font-weight:700"}})
(look/deflook :experiment-data :tag :table {:type :body})
(look/deflook :experiment-trace {:flow :stack :gap :related :line-t :normal :pad [4 0]})
(look/deflook :experiment-steps {:flow :wrap :gap :tight})
(look/deflook :experiment-snapshot {:flow :stack :gap :related :surface :inset :pad 4
  [:screen 700] {:flow :grid :cols "minmax(0,2fr) 1fr 1fr"}})
