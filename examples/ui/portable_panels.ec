;; Run ./bin/ec run examples/ui/portable_panels.ec -- --target gui|tui|web
(ns example.ui.portable-panels
  (:require [ui :as ui]
            [ui.style :as look]
            [ui.style.systems :as systems]
            [ui.render.portable :as portable]))

(def workshop
  (-> systems/loom
      (assoc :id :workshop)
      (assoc-in [:modes :light :surfaces :highlight] "#dfebff")
      (assoc-in [:modes :light :inks :highlight] "#153e85")
      (assoc-in [:modes :dark :surfaces :highlight] "#193662")
      (assoc-in [:modes :dark :inks :highlight] "#c8ddff")))

(look/deflook :workshop {:flow :stack :pad 4 :gap 4 :container true :surface :base})
(look/deflook :tools {:flow :wrap :gap [2 3] :justify :between :align :center})
(look/deflook :panes
  {:flow :stack :gap 4
   [:at 760] {:flow :grid :cols [{:fr 1.75} {:fr 1 :min 64}] :align :start}})
(look/deflook :pane {:flow :stack :gap 3 :pad 4 :line :normal :radius 10 :surface :surface})
(look/deflook :log :tag :pre
  {:type :data :surface :inset :radius :control :pad 3 :white-space :pre-wrap :overflow-wrap :anywhere})
(look/deflook :choice :tag :button
  {:flow :inline :type :small :pad [1.5 3] :line :normal :radius :control :cursor :pointer
   [:variant :quiet] {:line :none :ink :text-2}
   [:on :hover] {:surface :hover}
   [:on :current] {:surface :highlight :ink :highlight}
   [:on :focus] {:ring true}})

(defn choose [value label current]
  (ui/element :choice
    (merge {:key value :on-click [:set value]}
           (if (= value current) {:data-current "" :aria-pressed "true"}
             {:data-variant "quiet" :aria-pressed "false"}))
    label))

(defn view [{:keys [color-mode stage]}]
  (ui/element :workshop
    (ui/element :tools
      (ui/heading "Build history")
      (ui/row (choose :system "System" color-mode)
              (choose :light "Light" color-mode)
              (choose :dark "Dark" color-mode)))
    (ui/element :panes
      (ui/element :pane
        (ui/heading 2 "Output")
        (ui/element :log
          (case stage
            :compile "Compiled 42 files\nSaved build/preview"
            :test "84 checks passed\n0 failed"
            :package "Wrote build/preview/release-2026-03-04-941db5bf877ea80cc98c6354.tar.gz")))
      (ui/element :pane
        (ui/heading 2 "Stages")
        (ui/row (choose :compile "Compile" stage)
                (choose :test "Test" stage)
                (choose :package "Package" stage))))))

(defn handle [state [action value]]
  (if (= action :set)
    (assoc state (if (contains? #{:system :light :dark} value) :color-mode :stage) value)
    state))

(ui/run! {:id :build-history :title "Build history" :theme workshop
          :state {:color-mode :system :stage :package} :view view :on-event handle}
         (assoc (portable/parse-cli-args (ec.sys/argv)) :web-clicks #{:set}))
