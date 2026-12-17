; ui/design/systems.bl — four design systems, on one page, switched by an attribute.
;
; A SYSTEM (ui.style.color) is the whole design language as a value: hue, the
; page's lightness per mode, the tones, a unit, gaps, radii, faces, a type
; scale, motion, depth. A system may also carry a :skin — kind → partial look,
; merged over the declared looks — and :extra CSS of its own.
;
; Every built-in system expresses its visual skin in structured portable Loom
; aspects (zero Web-only `:css` or `[:sub ...]` escape hatches) so Web CSS and
; Native GPU compile forward from the exact same Enchant data.

(ns ui.style.systems
  (:require [ui.style.color :as paint]))

(def serif "'Iowan Old Style','Palatino Linotype',Palatino,'Book Antiqua','URW Palladio L',Georgia,'Times New Roman','Liberation Serif','DejaVu Serif',serif")
(def grotesk "'Helvetica Neue',Helvetica,Arial,system-ui,sans-serif")
(def mono "ui-monospace,'JetBrains Mono','SF Mono','IBM Plex Mono',Menlo,Consolas,'DejaVu Sans Mono',monospace")
(def rounded "ui-rounded,'SF Pro Rounded','Hiragino Maru Gothic ProN','Arial Rounded MT Bold',Quicksand,Nunito,system-ui,sans-serif")

(def loom
  (assoc paint/loom :name "UI"
         :tagline "Quiet grounds, one violet accent, soft depth. The default."))

(def ledger
  {:id :ledger :name "Ledger" :mode :light
   :tagline "Ink, rules and white space. Nothing is filled that can be underlined."
   :neutral {:hue 85 :chroma 0.011}
   :modes {:light {:base 0.975} :dark {:base 0.175}}
   :tones {:accent {:hue 27 :chroma 0.2} :danger {:hue 352 :chroma 0.19} :success {:hue 150 :chroma 0.12}
           :warning {:hue 72 :chroma 0.13} :info {:hue 255 :chroma 0.11}}
   :step 0.045 :state {:hover [:toward-ink 1] :pressed [:toward-ink 2]}
   :unit 4 :line "1px"
   :gaps {:tight 1.5 :related 3 :group 7 :section 12}
   :radius {:control "0px" :surface "0px" :pill "0px" :none "0px"}
   :depth {:light [[] []
                   [{:x 0 :y 1 :blur 0 :color [:line :strong]}]
                   [{:x 7 :y 7 :blur 0 :color [:line :normal]}]]
           :dark  [[] []
                   [{:x 0 :y 1 :blur 0 :color [:line :strong]}]
                   [{:x 7 :y 7 :blur 0 :color [:line :subtle]}]]}
   :faces {:display serif :body serif :ui grotesk :data mono}
   :type {:display [400 52 1.02 "-0.026em" "none" :display]
          :title   [400 29 1.12 "-0.016em" "none" :display]
          :heading [600 19 1.28 "0" "none" :display]
          :body    [400 17 1.55 "0" "none" :body]
          :label   [600 11 1.3 "0.15em" "uppercase" :ui]
          :small   ["italic 400" 14.5 1.45 "0" "none" :body]
          :data    [400 13 1.5 "0" "none" :data]}
   :motion {:fast "70ms" :slow "160ms" :ease "linear"}
   :ring {:width 2 :style :solid :color [:ink :text] :offset 3} :ring-off "3px"
   :skin
   {:button {[:weight :soft] {:surface :none :line :none :line-b {:w 1 :color :current} :pad [0 0] :min-h 0
                              :after {:text "→"}}
             [:weight :soft :on :hover] {:after {:text "→" :transform [[:translate 3 0]]}}
             [:weight :plain] {:line :none :text-decoration :underline}}
    :list {:surface :none :line :none :depth 0
           :line-t {:w 2 :color [:ink :text]}
           :line-b {:w 1 :color [:line :strong]}}
    :panel {:surface :none :line :none :depth 0 :pad [5 0 2]
            :line-t {:w 2 :color [:ink :text]}}
    :card {:surface :none :line :none :depth 0 :pad [3 0]
           :line-b {:w 1 :color [:line :subtle]}}
    :option {:before {:text "" :w "1.1em"}
             [:on :selected] {:before {:text "—" :ink [:ink :accent] :w "1.1em"}}
             [:on :cursor] {:surface :none :text-decoration :underline}
             [:on :selected :cursor] {:surface :none}}
    :tabs {:gap 5}
    :tab {:pad [2 0] [:on :selected] {:line-b {:w 1 :color [:ink :text]}}}
    :segmented {:surface :none :line :none :pad 0 :gap 5}
    :segment {:pad [1 0] :surface :none :line :none :line-b {:w 1 :color :transparent} :white-space :nowrap
              [:on :selected] {:surface :none :depth 0 :line-b {:w 1 :color [:ink :text]}}
              [:on :hover] {:surface :none :ink :accent}}
    :link {[:on :current] {:surface :none :inset-rule {:side :bottom :w 2 :color [:ink :accent]}}
           [:on :hover] {:surface :none :ink :accent}}
    :entry {[:on :current] {:surface :none :inset-rule {:side :left :w 2 :color [:ink :accent]}}}
    :badge {:pad 0 :type :label :surface :none :line :none :gap 1.5 :white-space :nowrap
            :before {:box ["0.6em" "0.6em"] :surface :current}
            [:weight :solid] {:ink [:paint :accent :solid :bg]}}
    :input {:surface :none :pad [2 0] :min-w 0 :line :none :line-b {:w 1 :color [:line :strong]}
            [:on :focus] {:ring false :line-b {:w 2 :color [:ink :accent]}}}
    :check {:position :relative :pad 0 :radius 0 :flow :grid :align :center :justify :center}
    :track {:h 0.25 :position :relative :surface [:line :strong]}
    :fill {:position :absolute :top -1 :bottom -1 :left 0 :surface [:ink :accent]}
    :thumb {:w 0.75 :h 5 :line :none :depth 0 :position :absolute :top "50%" :surface [:ink :text]
            :transform [[:translate -50 -50]]}
    :wordmark {:type :title :font-style :italic :letter-spacing "-0.01em"}
    :caption {:type :label}
    :board-col {:surface :none :pad [2 0] :min-w 0 :min-h 24
                :line-t {:w 2 :color [:ink :text]}}}
   :extra "::selection{background:var(--i-text);color:var(--s-base)}
:where([data-part=title],[data-part=display],[data-part=heading]){text-wrap:balance}
:where([data-part=prose]){text-wrap:pretty;hyphens:auto}"})

(def reactor
  {:id :reactor :name "Reactor" :mode :dark
   :tagline "An instrument panel. Dense, mono, phosphor on black; selection inverts."
   :neutral {:hue 205 :chroma 0.014}
   :modes {:light {:base 0.955} :dark {:base 0.15}}
   :tones {:accent {:hue 128 :chroma 0.21} :danger {:hue 18 :chroma 0.21} :success {:hue 168 :chroma 0.14}
           :warning {:hue 85 :chroma 0.17} :info {:hue 232 :chroma 0.13}}
   :step 0.055 :state {:hover [:toward-ink 1] :pressed [:toward-ink 2]}
   :unit 3.5 :line "1px"
   :gaps {:tight 1.5 :related 3 :group 5 :section 9}
   :radius {:control "0px" :surface "0px" :pill "0px" :none "0px"}
   :depth {:light [[] []
                   [{:x 0 :y 0 :blur 0 :spread 1 :color [:line :strong]}]
                   [{:x 0 :y 0 :blur 0 :spread 1 :color [:ink :accent]}
                    {:x 6 :y 6 :blur 0 :color [:line :normal]}]]
           :dark  [[] []
                   [{:x 0 :y 0 :blur 0 :spread 1 :color [:line :accent]}]
                   [{:x 0 :y 0 :blur 0 :spread 1 :color [:ink :accent]}
                    {:x 0 :y 0 :blur 34 :spread -8 :color [:ink :accent]}]]}
   :faces {:display mono :body mono :ui mono :data mono}
   :type {:display [700 36 1.0 "-0.03em" "uppercase" :display]
          :title   [700 20 1.15 "0.02em" "uppercase" :display]
          :heading [700 12.5 1.3 "0.1em" "uppercase" :display]
          :body    [400 13 1.5 "0" "none" :body]
          :label   [500 11 1.3 "0.12em" "uppercase" :ui]
          :small   [400 11.5 1.4 "0.02em" "none" :body]
          :data    [400 12.5 1.45 "0" "none" :data]}
   :motion {:fast "110ms" :slow "220ms" :ease "steps(3,end)"}
   :ring {:width 1 :style :dashed :color [:ink :accent] :offset 3} :ring-off "3px"
   :skin
   {:button {:line :paint :white-space :nowrap :clip-path [:chamfer 7]
             :before {:text "[" :opacity 0.55}
             :after  {:text "]" :opacity 0.55}
             [:on :hover] {:surface [:ink :accent] :ink [:surface :base]}}
    :list {:surface :sunken :line :normal :depth 0}
    :panel {:surface :sunken :line :none :depth 0 :pad 4
            :line-t {:w 1 :color [:ink :accent]}
            :line-l {:w 1 :color [:ink :accent]}}
    :card {:depth 0 :pad [2 3] :line-l {:w 2 :color [:ink :accent]}}
    :option {:before {:text " " :w "1ch" :ink [:ink :accent]}
             [:on :cursor] {:before {:text ">" :ink [:ink :accent] :blink? true}}
             [:on :selected] {:paint [:accent :solid] :before {:text ">" :ink :inherit}}
             [:on :selected :cursor] {:surface :paint-hover}}
    :tabs {:gap 0 :line-b {:w 1 :color [:ink :accent]}}
    :tab {:surface :none :line :none :margin 0 :white-space :nowrap
          [:on :selected] {:paint [:accent :solid]}}
    :segmented {:pad 0 :gap 0 :surface :none :line :normal}
    :segment {:pad [1 3] [:on :selected] {:paint [:accent :solid] :depth 0}}
    :link {:before {:text "//" :opacity 0.5 :margin-r "0.35em"}
           [:on :current] {:paint [:accent :solid]}}
    :badge {:line :paint :white-space :nowrap :text-transform :uppercase :letter-spacing "0.1em"}
    :input {:surface :sunken :min-w 0
            [:on :focus] {:ring false :line {:w 1 :color [:ink :accent]}
                          :depth [{:x 0 :y 0 :blur 0 :spread 1 :color [:ink :accent]}]}}
    :check {:position :relative :pad 0 :radius 0 :flow :grid :align :center :justify :center}
    :track {:h 2.5 :position :relative :paint-layers [:stripe 90 1 9 [:line :normal]]}
    :fill {:position :absolute :top 0 :bottom 0 :left 0 :paint-layers [:stripe 90 6 9 [:ink :accent]]}
    :thumb {:w 1 :h 6 :line :none :depth 0 :position :absolute :top "50%" :surface [:ink :text]
            :transform [[:translate -50 -50]]}
    :figure {:ink :accent :glow {:blur 18 :color [:alpha [:ink :accent] 0.55]}}
    :caption {:before {:text "// "}}
    :wordmark {:type :heading :ink :accent :before {:text "▚ "}}
    :app {:flow :grid :align :start
          :paint-layers [:stack
                         [:stripe 0 2 3 [:oklch 0 0 0 0.14]]
                         [:grid 28 1 [:line :subtle]]
                         [:solid [:surface :base]]]}}
   :extra "::selection{background:var(--i-accent);color:var(--s-base)}"})

(def pebble
  {:id :pebble :name "Pebble" :mode :light
   :tagline "Soft things you can press. Round, deep and springy; state is depth."
   :neutral {:hue 300 :chroma 0.016}
   :modes {:light {:base 0.968} :dark {:base 0.215}}
   :tones {:accent {:hue 292 :chroma 0.2} :danger {:hue 18 :chroma 0.2} :success {:hue 158 :chroma 0.15}
           :warning {:hue 78 :chroma 0.16} :info {:hue 236 :chroma 0.14}}
   :step 0.03 :state {:hover [:toward-ink 0.7] :pressed [:toward-ink 1.8]}
   :unit 4.5 :line "1.5px"
   :gaps {:tight 1.5 :related 3 :group 6 :section 11}
   :radius {:control "999px" :surface "26px" :pill "999px" :none "0px"}
   :depth {:light [[]
                   [{:x 0 :y 1 :blur 2 :color [:oklch 0.4 0.06 300 0.09]}
                    {:x 0 :y 5 :blur 14 :spread -5 :color [:oklch 0.4 0.06 300 0.14]}]
                   [{:x 0 :y 2 :blur 4 :color [:oklch 0.4 0.06 300 0.08]}
                    {:x 0 :y 16 :blur 36 :spread -12 :color [:oklch 0.4 0.09 300 0.24]}]
                   [{:x 0 :y 4 :blur 10 :color [:oklch 0.4 0.06 300 0.10]}
                    {:x 0 :y 32 :blur 72 :spread -20 :color [:oklch 0.4 0.10 300 0.38]}]]
           :dark  [[]
                   [{:x 0 :y 1 :blur 0 :color [:oklch 1 0 0 0.06] :inset? true}
                    {:x 0 :y 4 :blur 12 :spread -4 :color [:oklch 0 0 0 0.5]}]
                   [{:x 0 :y 1 :blur 0 :color [:oklch 1 0 0 0.07] :inset? true}
                    {:x 0 :y 14 :blur 34 :spread -10 :color [:oklch 0 0 0 0.6]}]
                   [{:x 0 :y 1 :blur 0 :color [:oklch 1 0 0 0.08] :inset? true}
                    {:x 0 :y 30 :blur 70 :spread -18 :color [:oklch 0 0 0 0.75]}]]}
   :faces {:display rounded :body rounded :ui rounded :data mono}
   :type {:display [800 46 1.02 "-0.035em" "none" :display]
          :title   [750 27 1.12 "-0.022em" "none" :display]
          :heading [700 18 1.25 "-0.01em" "none" :display]
          :body    [450 16 1.5 "0" "none" :body]
          :label   [650 14 1.2 "0" "none" :ui]
          :small   [550 13 1.35 "0" "none" :body]
          :data    [500 13.5 1.4 "0" "none" :data]}
   :motion {:fast "230ms" :slow "420ms" :ease "cubic-bezier(.34,1.56,.64,1)"}
   :ring {:width 3 :style :solid :color [:alpha [:ink :accent] 0.5] :offset 3} :ring-off "3px"
   :skin
   {:button {:line :none :depth 1
             [:on :hover] {:transform [[:translate 0 -1.5]] :depth 2}
             [:on :pressed] {:transform [[:scale 0.96]] :depth 0}
             [:weight :plain] {:depth 0}}
    :surface {:line :none}
    :list {:line :none :depth 2}
    :panel {:depth 2}
    :card {:radius 20}
    :option {[:on :selected] {:surface [:paint :accent :soft :bg] :ink [:paint :accent :soft :fg] :font-weight 700
                              :after {:text "✓" :margin-l :auto :pad-l "1em"}}
             [:on :selected :cursor] {:surface [:paint :accent :soft :bg-h]}}
    :tabs {:line-b :none :gap 1}
    :tab {:radius :pill :pad [2 4] :surface :none :line :none :margin 0 :white-space :nowrap
          [:on :selected] {:surface [:paint :accent :soft :bg] :ink [:paint :accent :soft :fg]}}
    :segmented {:line :none}
    :segment {:pad [1.5 3.5]}
    :link {:pad [1.5 3]
           [:on :current] {:depth 1 :paint [:accent :solid]}}
    :input {:line :none :surface :sunken}
    :check {:line :none :surface :sunken :position :relative :pad 0 :radius 999 :flow :grid :align :center :justify :center}
    :switch {:line :none}
    :track {:h 2.2}
    :thumb {:w 5.5 :h 5.5 :line :none :depth 2}
    :initials {:line :none}
    :app {:flow :grid :align :start
          :paint-layers [:stack
                         [:radial {:cx 0.08 :cy 0.0 :rx 0.55 :ry 0.45}
                          [[0 [:alpha [:paint :accent :soft :bg] 0.85]] [0.72 :transparent]]]
                         [:radial {:cx 1.0 :cy 0.08 :rx 0.45 :ry 0.40}
                          [[0 [:alpha [:paint :danger :soft :bg] 0.80]] [0.72 :transparent]]]
                         [:radial {:cx 0.60 :cy 1.0 :rx 0.50 :ry 0.45}
                          [[0 [:alpha [:paint :info :soft :bg] 0.70]] [0.72 :transparent]]]
                         [:solid [:surface :base]]]}}
   :extra "::selection{background:var(--p-accent-soft-bg);color:var(--p-accent-soft-fg)}"})

(def all "Every system UI ships, the default first." [loom ledger reactor pebble])

(defn by-id
  "Resolve a built-in name, or use an application-owned system map as is.
   Derive a system from e.g. (assoc loom :id :studio :unit 5)."
  [id]
  (if (map? id) id
    (let [k (if (string? id) (keyword id) id)]
      (or (first (filter (fn [s] (= k (:id s))) all)) loom))))

(defn options
  "The systems as [id name] pairs, for a choice."
  []
  (map (fn [s] [(name (:id s)) (:name s)]) all))

;; ── what a viewer has chosen ────────────────────────────────────────

(defn appearance
  "The system and mode a viewer sees: their choice on this page (locals), else
   the one the page was opened with (?theme=…&mode=…), else the browser's
   preference. {:theme id :mode \"system\"|\"dark\"|\"light\" :system sys}."
  [locals query]
  (let [sys (by-id (or (get locals :theme) (get query :theme) "loom"))
        ;; the link's mode was chosen for the link's system, and holds only for it
        linked (if (= (name (:id sys)) (get query :theme)) (get query :mode) nil)
        mode (or (get locals :mode) linked)]
    {:theme (name (:id sys)) :mode (if (contains? #{"light" "dark"} mode) mode "system") :system sys}))

(defn choose
  "Choose a design system without changing the viewer's color preference."
  [id]
  [[:assign :theme id]])

(defn carry
  "A path in this app that keeps the viewer's appearance across the page load."
  [path ap]
  (str path (if (String/contains? path "?") "&" "?") "theme=" (:theme ap) "&mode=" (:mode ap)))

(defn wear
  "`body` drawn by the appearance's system. The system is named on a wrapper
   that draws nothing (display:contents): inside @scope a look matches only
   below the element that names the scope, so the wrapper, not the part, names
   it, and the part inside is drawn by every rule of its system."
  [ap & body]
  [:div {:data-theme (:theme ap) :data-mode (:mode ap) :style "display:contents"} body])
