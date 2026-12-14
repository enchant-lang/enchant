; ui/design/systems.bl — four design systems, on one page, switched by an attribute.
;
; A SYSTEM (ui.style.color) is the whole design language as a value: hue, the
; page's lightness per mode, the tones, a unit, gaps, radii, faces, a type
; scale, motion, depth. A system may also carry a :skin — kind → partial look,
; merged over the declared looks — and :extra CSS of its own.
;
; UI is the default. Ledger, Reactor and Pebble come from the style
; research (research/loom-style/loomstyle/system.bl), restated against the
; kinds and roles that exist now. Each is served inside
;
;   @scope ([data-theme=ID]) to ([data-theme]) { … }
;
; (ui.style/scoped-sheet), so a subtree that names a system is drawn by it,
; and a system shown inside another (a preview) ends the outer one's reach.
; Every paint of every system in both modes is proved by ui.style.color/proofs.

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
   :depth {:light ["none" "none" "0 1px 0 var(--l-strong)" "7px 7px 0 var(--l-normal)"]
           :dark  ["none" "none" "0 1px 0 var(--l-strong)" "7px 7px 0 var(--l-subtle)"]}
   :faces {:display serif :body serif :ui grotesk :data mono}
   :type {:display [400 52 1.02 "-0.026em" "none" :display]
          :title   [400 29 1.12 "-0.016em" "none" :display]
          :heading [600 19 1.28 "0" "none" :display]
          :body    [400 17 1.55 "0" "none" :body]
          :label   [600 11 1.3 "0.15em" "uppercase" :ui]
          :small   ["italic 400" 14.5 1.45 "0" "none" :body]
          :data    [400 13 1.5 "0" "none" :data]}
   :motion {:fast "70ms" :slow "160ms" :ease "linear"}
   :ring "2px solid var(--i-text)" :ring-off "3px"
   :skin
   {:button {[:sub "[data-paint$=soft]"] {:css "background:none;border:0;border-bottom:1px solid currentColor;padding-inline:0;min-height:0"}
             [:sub "[data-paint$=soft]::after"] {:css "content:'→';transition:transform var(--m-slow) var(--m-ease)"}
             [:sub "[data-paint$=soft]:hover::after"] {:css "transform:translateX(3px)"}
             [:sub "[data-paint$=plain]"] {:css "border-color:transparent;text-decoration:underline;text-underline-offset:.3em;text-decoration-thickness:1px"}}
    :list {:surface :none :line :none :depth 0 :css "border-top:2px solid var(--i-text);border-bottom:1px solid var(--l-strong)"}
    :panel {:surface :none :line :none :depth 0 :pad [5 0 2] :css "border-top:2px solid var(--i-text)"}
    :card {:surface :none :line :none :depth 0 :pad [3 0] :css "border-bottom:1px solid var(--l-subtle)"}
    :option {[:sub "::before"] {:css "content:'';flex:none;width:1.1em"}
             [:on :selected :sub "::before"] {:css "content:'—';color:var(--i-accent)"}
             [:on :cursor] {:surface :none :css "text-decoration:underline;text-underline-offset:.25em;text-decoration-thickness:1px"}
             [:on :selected :cursor] {:surface :none}}
    :tabs {:gap 5}
    :tab {:pad [2 0] [:on :selected] {:css "border-bottom-color:var(--i-text)"}}
    :segmented {:surface :none :line :none :pad 0 :gap 5}
    :segment {:pad [1 0] :css "background:none;border:0;border-bottom:1px solid transparent;white-space:nowrap;font:inherit"
              [:on :selected] {:surface :none :depth 0 :css "border-bottom-color:var(--i-text)"}
              [:on :hover] {:css "background:none;color:var(--i-accent)"}}
    :link {[:on :current] {:surface :none :css "box-shadow:inset 0 -2px 0 var(--i-accent)"}
           [:on :hover] {:css "background:none;--ink-now:var(--i-accent)"}}
    :entry {[:on :current] {:surface :none :css "box-shadow:inset 2px 0 0 var(--i-accent)"}}
    :badge {:pad 0 :type :label :css "background:none;border:0;gap:.55em;white-space:nowrap"
            [:sub "::before"] {:css "content:'';width:.6em;height:.6em;background:currentColor;flex:none"}
            [:sub "[data-paint$=solid]"] {:css "color:var(--bg)"}}
    :input {:surface :none :pad [2 0] :css "appearance:none;min-width:0;border:0;border-bottom:1px solid var(--l-strong)"
            [:on :focus] {:css "outline:0;border-bottom:2px solid var(--i-accent)"}}
    :check {:css "position:relative;flex:none;padding:0;border-radius:0;display:grid;place-items:center"}
    :track {:h 0.25 :css "position:relative;overflow:visible;background:var(--l-strong)"}
    :fill {:css "position:absolute;inset:-1px auto -1px 0;width:calc(var(--pct,0)*1%);background:var(--i-accent)"}
    :thumb {:w 0.75 :h 5 :line :none :depth 0 :css "position:absolute;top:50%;left:calc(var(--pct,0)*1%);transform:translate(-50%,-50%);background:var(--i-text)"}
    :wordmark {:type :title :css "font-style:italic;letter-spacing:-.01em"}
    :caption {:type :label}
    ;; a state is a rule over its column, not a filled ground
    :board-col {:surface :none :pad [2 0] :css "scroll-snap-align:start;min-width:0;min-height:calc(var(--u)*24);transition:opacity .15s,background .15s,outline-color .15s;outline:2px dashed transparent;outline-offset:-2px;border-top:2px solid var(--i-text)"}}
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
   :depth {:light ["none" "none" "0 0 0 1px var(--l-strong)" "0 0 0 1px var(--i-accent),6px 6px 0 var(--l-normal)"]
           :dark  ["none" "none" "0 0 0 1px var(--l-accent)" "0 0 0 1px var(--i-accent),0 0 34px -8px var(--i-accent)"]}
   :faces {:display mono :body mono :ui mono :data mono}
   :type {:display [700 36 1.0 "-0.03em" "uppercase" :display]
          :title   [700 20 1.15 "0.02em" "uppercase" :display]
          :heading [700 12.5 1.3 "0.1em" "uppercase" :display]
          :body    [400 13 1.5 "0" "none" :body]
          :label   [500 11 1.3 "0.12em" "uppercase" :ui]
          :small   [400 11.5 1.4 "0.02em" "none" :body]
          :data    [400 12.5 1.45 "0" "none" :data]}
   :motion {:fast "110ms" :slow "220ms" :ease "steps(3,end)"}
   :ring "1px dashed var(--i-accent)" :ring-off "3px"
   :skin
   {:button {:css "border-color:var(--ln,transparent);white-space:nowrap;appearance:none;clip-path:polygon(7px 0,100% 0,100% calc(100% - 7px),calc(100% - 7px) 100%,0 100%,0 7px)"
             [:sub "::before"] {:css "content:'[';opacity:.55"}
             [:sub "::after"] {:css "content:']';opacity:.55"}
             [:on :hover] {:css "background:var(--fg);color:var(--bg-h)"}}
    :list {:surface :sunken :line :normal :depth 0}
    :panel {:surface :sunken :line :none :depth 0 :pad 4
            :css "background:linear-gradient(var(--i-accent),var(--i-accent)) top left/14px 1px no-repeat,linear-gradient(var(--i-accent),var(--i-accent)) top left/1px 14px no-repeat,linear-gradient(var(--i-accent),var(--i-accent)) bottom right/14px 1px no-repeat,linear-gradient(var(--i-accent),var(--i-accent)) bottom right/1px 14px no-repeat,var(--s-sunken)"}
    :card {:depth 0 :pad [2 3] :css "border-left:2px solid var(--i-accent)"}
    :option {[:sub "::before"] {:css "content:'\\00a0';flex:none;width:1ch;color:var(--i-accent)"}
             [:on :cursor :sub "::before"] {:css "content:'>';animation:loom-blink 1s steps(2,start) infinite"}
             [:on :selected] {:paint [:accent :solid]}
             [:on :selected :cursor] {:css "background:var(--bg-h)"}
             [:on :selected :sub "::before"] {:css "color:inherit"}}
    :tabs {:gap 0 :css "outline:none;overflow-x:auto;scrollbar-width:none;border-bottom:1px solid var(--i-accent)"}
    :tab {:css "background:none;border:0;margin:0;white-space:nowrap"
          [:on :selected] {:paint [:accent :solid]}}
    :segmented {:pad 0 :gap 0 :surface :none :line :normal}
    :segment {:pad [1 3] [:on :selected] {:paint [:accent :solid] :depth 0}}
    :link {[:sub "::before"] {:css "content:'//';opacity:.5;margin-right:.35em"}
           [:on :current] {:css "background:var(--p-accent-solid-bg);--ink-now:var(--p-accent-solid-fg);color:var(--p-accent-solid-fg)"}}
    :badge {:css "border:var(--bw) solid var(--ln,transparent);white-space:nowrap;text-transform:uppercase;letter-spacing:.1em"}
    :input {:surface :sunken :css "appearance:none;min-width:0;caret-color:var(--i-accent)"
            [:on :focus] {:css "outline:0;border-color:var(--i-accent);box-shadow:0 0 0 1px var(--i-accent)"}}
    :check {:css "position:relative;flex:none;padding:0;border-radius:0;display:grid;place-items:center"}
    :track {:h 2.5 :css "position:relative;overflow:hidden;background:repeating-linear-gradient(90deg,var(--l-normal) 0 1px,transparent 1px 9px)"}
    :fill {:css "position:absolute;inset:0 auto 0 0;width:calc(var(--pct,0)*1%);background:repeating-linear-gradient(90deg,var(--i-accent) 0 6px,transparent 6px 9px)"}
    :thumb {:w 1 :h 6 :line :none :depth 0 :css "position:absolute;top:50%;left:calc(var(--pct,0)*1%);transform:translate(-50%,-50%);background:var(--i-text)"}
    :figure {:ink :accent :css "font-variant-numeric:tabular-nums;text-shadow:0 0 18px color-mix(in oklch,var(--i-accent) 55%,transparent)"}
    :caption {[:sub "::before"] {:css "content:'// '"}}
    :wordmark {:type :heading :ink :accent [:sub "::before"] {:css "content:'▚ '"}}
    :app {:css "min-height:100vh;display:grid;justify-items:center;align-content:start;background:repeating-linear-gradient(0deg,transparent 0 2px,oklch(0 0 0 / .14) 2px 3px),linear-gradient(var(--l-subtle) 1px,transparent 1px) 0 0/100% 28px,linear-gradient(90deg,var(--l-subtle) 1px,transparent 1px) 0 0/28px 100%,var(--s-base)"}}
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
   :depth {:light ["none"
                   "0 1px 2px oklch(0.4 0.06 300 / .09),0 5px 14px -5px oklch(0.4 0.06 300 / .14)"
                   "0 2px 4px oklch(0.4 0.06 300 / .08),0 16px 36px -12px oklch(0.4 0.09 300 / .24)"
                   "0 4px 10px oklch(0.4 0.06 300 / .1),0 32px 72px -20px oklch(0.4 0.1 300 / .38)"]
           :dark  ["none"
                   "0 1px 0 oklch(1 0 0 / .06) inset,0 4px 12px -4px oklch(0 0 0 / .5)"
                   "0 1px 0 oklch(1 0 0 / .07) inset,0 14px 34px -10px oklch(0 0 0 / .6)"
                   "0 1px 0 oklch(1 0 0 / .08) inset,0 30px 70px -18px oklch(0 0 0 / .75)"]}
   :faces {:display rounded :body rounded :ui rounded :data mono}
   :type {:display [800 46 1.02 "-0.035em" "none" :display]
          :title   [750 27 1.12 "-0.022em" "none" :display]
          :heading [700 18 1.25 "-0.01em" "none" :display]
          :body    [450 16 1.5 "0" "none" :body]
          :label   [650 14 1.2 "0" "none" :ui]
          :small   [550 13 1.35 "0" "none" :body]
          :data    [500 13.5 1.4 "0" "none" :data]}
   :motion {:fast "230ms" :slow "420ms" :ease "cubic-bezier(.34,1.56,.64,1)"}
   :ring "3px solid color-mix(in oklch,var(--i-accent) 50%,transparent)" :ring-off "3px"
   :skin
   {:button {:line :none :depth 1
             [:on :hover] {:css "transform:translateY(-1.5px);box-shadow:var(--d-2)"}
             [:on :pressed] {:css "transform:scale(.96);box-shadow:none"}
             [:sub "[data-paint$=plain]"] {:depth 0}}
    :surface {:line :none}
    :list {:line :none :depth 2}
    :panel {:depth 2}
    :card {:css "border-radius:20px"}
    :option {[:on :selected] {:css "background:var(--p-accent-soft-bg);color:var(--p-accent-soft-fg);font-weight:700"}
             [:on :selected :cursor] {:css "background:var(--p-accent-soft-bg-h)"}
             [:on :selected :sub "::after"] {:css "content:'✓';margin-left:auto;padding-left:1em"}}
    :tabs {:line-b :none :gap 1}
    :tab {:radius :pill :pad [2 4] :css "background:none;border:0;margin:0;white-space:nowrap"
          [:on :selected] {:css "background:var(--p-accent-soft-bg);color:var(--p-accent-soft-fg)"}}
    :segmented {:line :none}
    :segment {:pad [1.5 3.5]}
    :link {:pad [1.5 3]
           [:on :current] {:depth 1 :css "background:var(--p-accent-solid-bg);--ink-now:var(--p-accent-solid-fg);color:var(--p-accent-solid-fg)"}}
    :input {:line :none :surface :sunken}
    :check {:line :none :surface :sunken :css "position:relative;flex:none;padding:0;border-radius:999px;display:grid;place-items:center"}
    :switch {:line :none}
    :track {:h 2.2}
    :thumb {:w 5.5 :h 5.5 :line :none :depth 2}
    :initials {:line :none}
    :app {:css "min-height:100vh;display:grid;justify-items:center;align-content:start;background:radial-gradient(55% 45% at 8% 0%,color-mix(in oklch,var(--p-accent-soft-bg) 85%,transparent),transparent 72%),radial-gradient(45% 40% at 100% 8%,color-mix(in oklch,var(--p-danger-soft-bg) 80%,transparent),transparent 72%),radial-gradient(50% 45% at 60% 100%,color-mix(in oklch,var(--p-info-soft-bg) 70%,transparent),transparent 72%),var(--s-base);background-attachment:fixed"}}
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
