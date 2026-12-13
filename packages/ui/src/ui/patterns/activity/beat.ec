; ui/patterns/activity/beat.bl — ambient world beats, scene strips, and Ensemble-UI bridge.
;
; An ambient beat is a quiet, non-intrusive system mark inside a living stream
; (a location shift, an imagined shared scene, a recorded milestone, an offered
; keepsake, or a multi-party Ensemble action). Uses only UI tokens — zero
; hardcoded colors, domain-agnostic, composable with any proved UI paint system.

(ns ui.patterns.activity.beat
  (:require [ui.style :as look]
            [ui.catalog :as part]
            [ui.components.controls :as controls]))

(def ^:private controls-sheet controls/sheet)

(look/deflook :beat-row "An ambient system/world beat centered in a stream." :tag :div
  {:flow :row :align :center :justify :center :gap :related :pad [1.5 2]
   :css "margin:var(--g-tight) 0;width:100%"})

(look/deflook :beat-chip "The pill/card carrying one world beat." :tag :div
  {:flow :row :align :center :gap :related :pad [1.5 3] :radius :pill
   :surface :raised :line :subtle :type :label :ink :muted
   :css "max-width:min(100%,calc(var(--u)*110));flex-wrap:wrap;justify-content:center;font-size:12.5px"})

(look/deflook :beat-glyph "Leading marker glyph on a beat." :tag :span
  {:ink :accent :css "font-weight:700;line-height:1"})

(look/deflook :beat-tag "Provenance or status badge inside a beat." :tag :span
  {:pad [0.5 1.5] :radius :pill :surface :sunken :type :label :ink :muted
   :css "font-size:11px;letter-spacing:.02em"})

(look/deflook :beat-actions "Inline reversible actions on a beat." :tag :span
  {:flow :row :align :center :gap :tight :css "display:inline-flex;flex-wrap:wrap"})

(look/deflook :beat-btn "A compact action button inside an ambient beat." :tag :button
  {:pad [0.75 2] :radius :pill :surface :overlay :line :normal :type :label :ink :text
   :css "cursor:pointer;font-size:11.5px;font-weight:700"
   [:on :hover] {:surface :raised}
   [:on :focus] {:ring true}})

(look/deflook :world-strip "A compact spatial/presence strip above a surface." :tag :div
  {:flow :row :align :center :justify :between :gap :related :pad [2 3]
   :surface :sunken :line :subtle :radius :surface :type :label :ink :text
   :css "flex-wrap:wrap"})

(look/deflook :ensemble-card "UI-native card wrapper for an Ensemble action." :tag :section
  {:flow :stack :gap :related :pad [3 3.5] :radius :surface :surface :raised :line :normal
   :type :body :ink :text})

(look/deflook :ensemble-steps "Ordered step list for an Ensemble run overview." :tag :ol
  {:flow :stack :gap :tight :css "list-style:none;padding:0;margin:0"})

(look/deflook :ensemble-step "One step row inside an Ensemble run overview." :tag :li
  {:flow :row :align :center :justify :between :gap :related :pad [1.5 2.5]
   :radius :surface :surface :sunken :line :subtle :type :label :ink :text})

(defn beat
  "Render one ambient world/system beat:
   {:glyph \"◎\" :text \"At Lucas's kitchen\" :tag \"imagined\" :tone :info
    :actions [{:label \"Pin here\" :on-click term} …]}."
  [{:keys [key glyph text tag tone actions attrs]}]
  (part/part :beat-row (merge {:data-beat (name (or tone :neutral))} (when key {:key key}) attrs)
    (part/part :beat-chip {:data-tone (name (or tone :neutral))}
      (when glyph (part/part :beat-glyph {} glyph))
      [:span {:style "font-weight:600"} text]
      (when (and tag (not= "" tag)) (part/part :beat-tag {} tag))
      (when (seq actions)
        (apply part/part :beat-actions {}
          (map (fn [a]
                 (part/part :beat-btn (merge {:type "button"}
                                             (when (:key a) {:key (:key a)})
                                             (when (:on-click a) {:on-click (:on-click a)})
                                             (when (:disabled? a) {:disabled true}))
                            (:label a)))
               actions))))))

(defn ensemble-theme
  "A pluggable theme map for `ensemble.presentation/render-action` and
   `render-overview`, built entirely from UI parts and tokens. Callers may
   merge overrides for app-specific styling (such as Giz)."
  ([] (ensemble-theme {}))
  ([overrides]
   (merge
     {:wrap (fn [a {:keys [fields-el status-el blocked-el submit-el]}]
              (part/part :ensemble-card {:key (:id a) :data-procedure-action (:id a)}
                [:div {:style "font-weight:700"} (:title a)]
                (when (:help a) [:div {:style "font-size:13px;opacity:.78"} (:help a)])
                fields-el blocked-el status-el submit-el))
      :blocked (fn [_a why]
                 (beat {:glyph "⧗" :text why :tag "waiting on world" :tone :warn}))
      :submit (fn [a label ev dis]
                (part/part :beat-btn {:type "button" :disabled dis :on-click ev :data-procedure-submit (:id a)} label))
      :list (fn [rv items]
              (apply part/part :ensemble-steps {:data-procedure (:procedure rv)} items))
      :item (fn [a]
              (part/part :ensemble-step {:key (:id a) :data-status (name (:status a))}
                [:span (:title a)]
                (part/part :beat-tag {} (or (:blocked-why a) (name (:status a))))))}
     overrides)))
