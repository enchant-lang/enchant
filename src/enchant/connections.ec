(ns enchant.connections
  (:require [ui.design.styles :as look] [ui.components :as p] [ui.patterns :as motif]
            [ui.design.color :as paint] [ui.design.systems :as systems]))

;; A narrow settings column with a single action per service. The list,
;; provider marks and detail views share the same parts on GUI and Web.
(look/deflook :connection-page :is :page :tag :main
  {:max-w 196 :gap :group
   :css "min-width:0;margin-inline:auto"
   [:sub " [data-part=shell-strip]"] {:surface :inset :depth 0 :pad 1 :line :none :gap 1 :radius :control}
   [:sub " [data-part=shell-action]"] {:pad [2 3] :css "border:0;background:transparent;font-weight:550"}
   [:sub " [data-part=shell-action][aria-pressed=true]"] {:surface :surface :depth 1 :ink :text}
   [:sub " [data-part=button]"] {:css "min-height:40px;white-space:nowrap;font-weight:650"}
   [:sub " [data-part=display]"] {:css "font-size:clamp(30px,5vw,40px);letter-spacing:-.045em"}
   [:sub " [data-part=heading]"] {:css "font-weight:700;font-size:16px;letter-spacing:-.015em"}})
(look/deflook :connection-brand {:type :heading :ink :text :flow :row :gap 2 :align :center
  :css "letter-spacing:-.04em;font-weight:700"
  [:sub "::before"] {:css "content:'✦';font-size:24px;color:var(--i-accent)"}})
(look/deflook :connection-list :is :surface :tag :section
  {:flow :stack :depth 1 :gap 0 :pad 0 :css "overflow:hidden"
   [:sub " > * + *"] {:line-t :subtle}})
(look/deflook :connection-row :is :spread
  {:pad [4 3] :gap 2 :css "flex-wrap:nowrap"
   [:sub " [data-part=button]"] {:css "min-width:88px"}
   [:screen 620] {:pad [5 6]}})
(look/deflook :connection-person :is :cluster
  {:gap 3 :css "min-width:0;flex-wrap:nowrap"
   [:screen 620] {:gap 4}})
(look/deflook :connection-symbol {:type :heading :min-w 10 :h 10 :radius :control
  :css "display:grid;place-items:center;width:40px;height:40px;flex:none;font-size:21px;border-radius:12px;line-height:1;background:var(--p-accent-soft-bg);color:var(--p-accent-soft-fg)"
  [:sub "[data-service=calendar]"] {:css "background:linear-gradient(var(--i-accent) 26%,var(--p-accent-soft-bg) 26%);font-size:17px;letter-spacing:-.04em;padding-top:8px"}
  [:sub "[data-service=github]"] {:css "background:var(--i-text);color:var(--s-base);font-family:monospace;font-size:17px"}
  [:sub "[data-service=openai]"] {:css "background:var(--p-success-soft-bg);color:var(--p-success-soft-fg);font-size:28px"}
  [:sub "[data-service=weather]"] {:css "background:var(--p-warning-soft-bg);color:var(--p-warning-soft-fg);font-size:25px"}})
(look/deflook :connection-name :is :group {:gap 0.5 :css "overflow-wrap:anywhere"})
(look/deflook :connection-intro :is :group {:pad [3 0 1] [:screen 620] {:pad [7 0 2]}})
(look/deflook :connection-note :is :group {:surface :inset :radius :control :pad 4})
(look/deflook :connection-live :is :meta {:ink :success
  [:sub "::before"] {:css "content:'●';margin-right:6px;font-size:10px;vertical-align:1px"}})

(defn mark [id]
  (p/element :connection-symbol {:data-service id :aria-hidden "true"
                                 :paint [(get {"github" :neutral "openai" :success "weather" :warning} id :accent) :soft]}
    (get {"calendar" "31" "github" "</>" "openai" "✳" "weather" "☀"} id "↗")))

(defn identity-row [id label subtitle live?]
  (p/element :connection-person (mark id)
    (p/element :connection-name (p/element :heading label)
      (p/element (if live? :connection-live :meta) subtitle))))

(defn row [id label subtitle live? button event]
  (p/element :connection-row {:key id}
    (identity-row id label subtitle live?)
    (p/button {:tone (if (= button "Review") :accent :neutral)
               :weight (if (= button "Review") :solid :soft)
               :on-click event} button)))

(defn intro [heading subtitle]
  (p/element :connection-intro (p/element :display heading) (p/element :prose subtitle)))

(defn shell [control & content]
  (p/element :app {:data-mode "light"}
    (apply p/element :connection-page
      (p/element :bar (p/element :connection-brand "Enchant") control)
      content)))

(defn switcher [work?]
  (motif/action-strip
    [{:label "Personal" :action [:settings :workspace :personal] :selected? (not work?)}
     {:label "Ora Hub" :action [:settings :workspace :managed] :selected? work?}]))

(defn checked-theme []
  (doseq [mode [:light :dark]]
    (assert (every? :ok (paint/proofs systems/loom mode)) "Check connection contrast"))
  :loom)
