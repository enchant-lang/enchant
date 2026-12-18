(ns ui.components.prose
  "Rich content & interaction components expressed 100% through checked `ui.style`
   aspects (zero raw CSS): scrollable prose tables, callouts, code cards, diff
   cards, auto-grow composers, status avatars, and shared Web+TUI key-hint bars."
  (:require [ui.style :as look]))

(look/deflook :prose-table-wrap "Horizontally scrollable wrapper for data/markdown tables."
  {:w :full :max-w :full :overflow-x :auto :overscroll :contain
   :surface :surface :line :normal :radius :surface :margin [2 0]})

(look/deflook :prose-callout "Semantic callout card (note/tip/warn)."
  {:flow :stack :gap :tight :pad [3 3.5] :radius :surface
   :surface :sunken :line :subtle :line-l {:w 3 :color [:ink :accent]}
   [:variant :warn] {:line-l {:w 3 :color [:ink :warning]}}
   [:variant :tip]  {:line-l {:w 3 :color [:ink :success]}}})

(look/deflook :code-card "Code block with header bar and scrollable pre body."
  {:flow :stack :w :full :max-w :full :overflow :hidden
   :surface :sunken :line :normal :radius :surface})

(look/deflook :code-card-hdr "Header strip for a code or diff card."
  {:flow :row :align :center :justify :between :gap :tight
   :pad [1.5 3] :line-b :subtle :type :small :ink :text-2})

(look/deflook :code-card-pre "Scrollable monospace code/diff body."
  {:pad [3 3.5] :overflow-x :auto :type :data :white-space :pre :margin 0})

(look/deflook :ui-composer "Auto-growing message/command input box."
  {:flow :row :align :end :gap :tight :pad [1.5 2]
   :surface :surface :line :strong :radius :pill})

(look/deflook :ui-avatar "Squircle/circle identity badge with optional status dot."
  {:position :relative :flow :inline :align :center :justify :center
   :w 10 :h 10 :shrink 0 :radius :control :surface :sunken :line :subtle
   :type :small :font-weight 700 :user-select :none})

(look/deflook :key-hint-bar "Shared Web + TUI contextual keyboard shortcut footer."
  {:flow :wrap :align :center :gap :related :pad [1.5 3]
   :surface :sunken :line-t :subtle :type :small :ink :text-2 :shrink 0})

(defn prose-table
  "Render an accessible, horizontally scrollable table."
  [{:keys [headers rows caption]}]
  [:div {:data-part "prose-table-wrap"}
   [:table {:style (look/look {:w :full})}
    (when caption [:caption caption])
    [:thead
     [:tr (for [h headers]
            [:th {:scope "col" :style (look/look {:pad [2 3] :text-align :left :type :small :ink :text-2 :line-b :normal})} h])]]
    [:tbody
     (for [r rows]
       [:tr (for [c r]
              [:td {:style (look/look {:pad [2 3] :line-b :subtle :overflow-wrap :anywhere})} c])])]]])

(defn callout
  "Render a note/tip/warn callout block."
  [{:keys [kind title body]}]
  [:aside {:data-part "prose-callout" :data-variant (when kind (name kind))}
   (when title [:strong {:style (look/look {:type :small :ink :text})} title])
   [:div {:style (look/look {:type :body :ink :text :overflow-wrap :anywhere})} body]])

(defn code-card
  "Render a code block with language header and optional copy action."
  [{:keys [lang code on-copy]}]
  [:div {:data-part "code-card"}
   [:div {:data-part "code-card-hdr"}
    [:span (or lang "code")]
    (when on-copy
      [:button {:type "button" :on-click on-copy
                :style (look/look {:min-h 8 :pad [1 2.5] :radius :control :cursor :pointer
                                   :appearance :none :ink :text-2 :line :subtle})}
       "Copy"])]
   [:pre {:data-part "code-card-pre"} [:code (or code "")]]])

(defn diff-card
  "Render a unified diff card with +added/-removed summary."
  [{:keys [file added removed lines]}]
  [:div {:data-part "code-card"}
   [:div {:data-part "code-card-hdr"}
    [:span {:style (look/look {:truncate true})} (or file "diff")]
    [:span {:style (look/look {:flow :inline :gap :tight :shrink 0 :tabular-nums true})}
     [:span {:style (look/look {:ink :success})} (str "+" (or added 0))]
     [:span {:style (look/look {:ink :danger})} (str "-" (or removed 0))]]]
   [:pre {:data-part "code-card-pre"}
    (for [ln lines]
      (let [s (str ln)
            ink (cond (.startsWith s "+") :success (.startsWith s "-") :danger :else :text-2)]
        [:div {:style (look/look {:ink ink})} s]))]])

(defn composer
  "Render a message/command composer bar."
  [{:keys [id placeholder value label on-input on-send send-label leading]}]
  [:div {:data-part "ui-composer"}
   leading
   [:textarea {:id id
               :rows 1
               :placeholder (or placeholder "Message…")
               :aria-label (or label "Message")
               :value (or value "")
               :on-input on-input
               :style (look/look {:grow 1 :w :full :min-h 11 :max-h 28 :pad [2 2]
                                  :resize :none :type :body :ink :text})}]
   [:button {:type "button" :on-click on-send :aria-label (or send-label "Send")
             :style (look/look {:min-w 11 :min-h 11 :shrink 0 :radius :pill
                                :paint [:accent :solid] :cursor :pointer :appearance :none
                                :flow :inline :align :center :justify :center})}
    (or send-label "Send")]])

(defn avatar
  "Render an identity avatar with optional live status indicator."
  [{:keys [initials status]}]
  [:span {:data-part "ui-avatar" :aria-hidden "true"}
   (or initials "?")
   (when status
     [:span {:style (look/look {:position :absolute :right -1 :bottom -1 :w 2.5 :h 2.5
                                :radius :pill
                                :surface (case status :working :accent :blocked :warning :error :danger :surface)})}])])

(defn key-hint-bar
  "Render a contextual shortcut hint bar (Web Hiccup) AND expose the exact same
   `hints` data (`[{:key \"r\" :label \"rename\" :cmd :rename-tab} ...]`) for TUI
   footers and `scenario.ux/audit-tui` reachability proofs."
  [{:keys [hints label]}]
  [:footer {:data-part "key-hint-bar" :aria-label (or label "Keyboard shortcuts")}
   (for [{:keys [key label on-click]} hints]
     (if on-click
       [:button {:type "button" :on-click on-click
                 :style (look/look {:flow :inline :align :center :gap 1 :min-h 8 :pad [1 2]
                                    :radius :control :cursor :pointer :appearance :none :ink :text-2})}
        [:kbd {:style (look/look {:type :data :ink :text :pad [0.5 1.5] :surface :surface :line :subtle :radius :control})} key]
        [:span label]]
       [:span {:style (look/look {:flow :inline :align :center :gap 1})}
        [:kbd {:style (look/look {:type :data :ink :text :pad [0.5 1.5] :surface :surface :line :subtle :radius :control})} key]
        [:span label]]))])
