(ns ui.patterns.feed
  "Scroll-anchored live feed pattern for Chat transcripts, Terminals, and
   Activity streams. Emits keyed blocks (`:data-bid`) and declarative scroll-guard
   metadata (`:data-scroll-guard`) so reactive updates preserve scroll position,
   text selection, focus, and open disclosures without DOM teardown."
  (:require [ui.style :as look]
            [ui.components.controls]))

(look/deflook :live-feed "Scroll-anchored vertical feed container."
  {:flow :stack :gap :related :grow 1 :min-h 0
   :overflow-y :auto :overscroll-y :contain :pad [4 4 6 4]
   :surface :base :position :relative
   [:sub " > *"] {:shrink 0 :min-w 0}})

(look/deflook :feed-item "One keyed block inside a live feed."
  {:flow :stack :gap :tight :shrink 0 :min-w 0})

(look/deflook :feed-jump "Floating 'Latest' jump pill when scrolled up."
  :is :pressable :tag :button
  {:position :absolute :right 3.5 :bottom 3.5 :z 12
   :flow :inline :align :center :gap :tight
   :min-h 11 :pad [2 3.5] :radius :pill :paint [:accent :solid]
   :type :small :font-weight 700 :depth 2 :cursor :pointer :appearance :none})

(defn live-feed
  "Render a scroll-anchored, keyed live feed.
   `opts`:
     :id          — DOM id (e.g. \"agentFeed\" or \"vtStage\")
     :label       — aria-label for the feed region
     :mode        — :chat | :terminal | :activity (default :chat)
     :at-bottom?  — true when pinned to latest (hides jump pill)
     :on-jump     — event vector for 'Latest' button
     :empty       — fallback node when `items` is empty
     :items       — vector of `{:key id :node hiccup}`"
  [{:keys [id label mode at-bottom? on-jump empty items]}]
  [:div {:style (look/look {:flow :stack :grow 1 :min-h 0 :position :relative :overflow :hidden})}
   [:div {:data-part "live-feed"
          :id id
          :role "log"
          :aria-label (or label "Live feed")
          :aria-live "polite"
          :data-feed-mode (name (or mode :chat))
          :data-scroll-guard "anchor"}
    (if (seq items)
      (for [{:keys [key node]} items]
        [:div {:data-part "feed-item" :data-bid (str key)} node])
      empty)]
   (when (and (not at-bottom?) on-jump)
     [:button {:data-part "feed-jump" :type "button" :on-click on-jump}
      "↓ Latest"])])
