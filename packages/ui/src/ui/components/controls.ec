; ui/controls.bl — the component vocabulary: accessible marks, built from the box.
;
; ── The idea ──────────────────────────────────────────────────────────
;
; A component is a pure function that returns hiccup, painted from the token
; scale and arranged by the box algebra, carrying the accessibility semantics
; most hand-written UIs forget: real labels tied to inputs, ARIA roles and
; states, keyboard affordances, visible focus, disabled handling. Because these
; are baked into the primitive, every button in the app is accessible by
; default — you cannot ship the broken version by accident.
;
; Every component is a pure function of its inputs, so it renders in a static
; page and drives a live socket unchanged. Events are the closed vocabulary the
; socket understands: :on-click carries an [:intent …] / [:assign …] /
; [:navigate …] term (or a vector of them), never a closure. ui/ui does not
; interpret those terms — it forwards them, and hiccup renders them to
; `data-ev-*` markers the client hook reads.
;
; ── The no-ceiling contract, inherited ────────────────────────────────
;
; Every component funnels its own attrs through ui.layout, so it inherits the
; box's escape hatches for FREE: a raw `:style` map that wins, arbitrary HTML
; attrs (events, ids, data-*, aria-*) forwarded to the element, and an author
; `:class` appended. A component author never re-implements these; a component
; USER is never boxed in.

(ns ui.components.controls
  (:require [ui.style.tokens :as t]
            [ui.layout :as b]
            [ui.style :as look]
            [ui.catalog :as part]
            [ui.style.color :as paint]))

;; ── option plumbing ─────────────────────────────────────────────────
;;
;; Every component takes an optional leading opts map, then body children.

(defn- opts-of [args] (if (and (seq args) (map? (first args))) (first args) {}))
(defn- body-of [args] (if (and (seq args) (map? (first args))) (rest args) args))

(defn- name-str [x] (if (keyword? x) (name x) (str x)))

;; ════════════════════════════════════════════════════════════════════
;; Button — the workhorse action
;; ════════════════════════════════════════════════════════════════════
;;
;; (button {:variant :primary :on-click [:intent :save {}]} "Save")
;;
;; variants: :primary (accent) · :subtle (default) · :ghost (quiet) · :danger
;; sizes:    :sm :md :lg
;; A disabled button sets the real `disabled` attr AND aria-disabled, and drops
;; its handler — a disabled action cannot fire.

(defn- button-skin [variant]
  (case variant
    :primary {:bg :accent :fg :accent-fg}
    :danger  {:bg :danger :fg :accent-fg}
    :ghost   {:bg "transparent" :fg :text :border true}
    :subtle  {:bg :surface-2 :fg :text :border true}
    {:bg :surface-2 :fg :text :border true}))

(defn- button-pad [size]
  (case size :sm [:1 :3] :lg [:3 :5] [:2 :4]))

(defn- button-font [size]
  (case size :sm :sm :lg :lg :md))

(defn button
  [& args]
  (let [opts (opts-of args)
        body (body-of args)
        variant (get opts :variant :subtle)
        size (get opts :size :md)
        disabled (get opts :disabled false)
        skin (button-skin variant)
        ;; the box props: layout + skin, then the caller's own opts merged so a
        ;; raw :style / extra attr / event flows straight through the box.
        box-opts (merge {:as :button :inline true :dir :row :align :center :gap :2
                         :pad (button-pad size) :radius :md
                         :type "button"
                         :style (merge {:font-size (t/text (button-font size))
                                        :font-weight (t/weight :semibold)
                                        :line-height "1" :cursor "pointer"
                                        :border (if (get skin :border) (str "1px solid " (t/color :border)) "1px solid transparent")
                                        :user-select "none"
                                        :transition (str "background " (t/tok :motion :fast) " " (t/tok :motion :ease))}
                                       (when disabled {:opacity "0.5" :cursor "not-allowed"})
                                       (get opts :style {}))}
                        {:bg (get skin :bg) :fg (get skin :fg)}
                        ;; caller opts minus the ones we consumed ourselves
                        (dissoc opts :variant :size :disabled :style :border)
                        ;; a disabled button carries the real attrs and NO handler
                        (if disabled
                          {:disabled true :aria-disabled "true" :on-click nil}
                          {}))
        ;; strip a nil'd :on-click so it never reaches the DOM
        box-opts (if (nil? (get box-opts :on-click)) (dissoc box-opts :on-click) box-opts)]
    (apply b/box box-opts body)))

;; ════════════════════════════════════════════════════════════════════
;; Field — a labelled input, wired for assistive tech
;; ════════════════════════════════════════════════════════════════════
;;
;; (field {:name :email :label "Email" :value v
;;         :on-input [:assign :email [:from :value]]
;;         :error "Not a valid address" :hint "we never share it"})
;;
;; A real <label for=…> tied to the input id (click the label → focus the
;; input). An error is wired via aria-invalid + aria-describedby + role=alert,
;; so a screen reader announces it.

(defn- field-input-style [error]
  {:padding (str (t/space :2) " " (t/space :3))
   :font-size (t/text :md) :color (t/color :text)
   :background (t/color :surface)
   :border (str "1px solid " (if error (t/color :danger) (t/color :border)))
   :border-radius (t/radius :md) :width "100%"
   :transition (str "border-color " (t/tok :motion :fast) " " (t/tok :motion :ease))})

(defn field
  [opts]
  (let [nm (get opts :name)
        id (str "f-" (name-str nm))
        label (get opts :label)
        value (get opts :value "")
        error (get opts :error)
        hint (get opts :hint)
        multiline (get opts :multiline false)
        err-id (str id "-err")
        hint-id (str id "-hint")
        described (join " " (filterv some? [(when hint hint-id) (when error err-id)]))
        input-cls (t/sx (field-input-style error))
        ;; attrs the caller may add (events, autocomplete, placeholder) minus our own
        passthrough (dissoc opts :name :label :value :error :hint :multiline :type :style)
        input-attrs (merge {:class (if (get opts :style) (str input-cls " " (t/sx (get opts :style))) input-cls)
                            :id id :name (name-str nm) :value value}
                           (when (not multiline) {:type (get opts :type "text")})
                           (when (not= described "") {:aria-describedby described})
                           (when error {:aria-invalid "true"})
                           passthrough)]
    (b/col {:gap :1 :style {:margin-bottom (t/space :4)}}
      (when label
        [:label {:class (t/sx {:font-size (t/text :sm) :font-weight (t/weight :medium)
                               :color (t/color :muted)})
                 :for id} label])
      (if multiline
        (into [:textarea input-attrs] [value])
        [:input input-attrs])
      (when hint
        [:div {:class (t/sx {:font-size (t/text :sm) :color (t/color :faint)})
               :id hint-id} hint])
      (when error
        [:div {:class (t/sx {:font-size (t/text :sm) :color (t/color :danger)})
               :id err-id :role "alert"} error]))))

;; ════════════════════════════════════════════════════════════════════
;; Checkbox / Switch — a boolean, labelled
;; ════════════════════════════════════════════════════════════════════

(defn checkbox
  [opts]
  (let [nm (get opts :name)
        id (str "c-" (name-str nm))
        label (get opts :label)
        checked (get opts :checked false)
        passthrough (dissoc opts :name :label :checked :style)]
    (b/row {:gap :2 :align :center}
      [:input (merge {:type "checkbox" :id id :name (name-str nm)}
                     (when checked {:checked true})
                     passthrough)]
      (when label [:label {:for id :class (t/sx {:font-size (t/text :md) :color (t/color :text)})} label]))))

;; ════════════════════════════════════════════════════════════════════
;; Select — a keyword choice
;; ════════════════════════════════════════════════════════════════════
;;
;; (select {:name :role :value :admin
;;          :options [[:admin "Admin"] [:member "Member"]]})

(defn select
  [opts]
  (let [nm (get opts :name)
        id (str "s-" (name-str nm))
        value (get opts :value)
        options (get opts :options [])
        passthrough (dissoc opts :name :value :options :style :label)]
    [:select (merge {:id id :name (name-str nm)
                     :class (t/sx (field-input-style nil))}
                    passthrough)
     (for [o options]
       (let [ov (first o) olabel (second o)]
         [:option (merge {:value (name-str ov)} (when (= (name-str ov) (name-str value)) {:selected true}))
          olabel]))]))

;; ════════════════════════════════════════════════════════════════════
;; Card — a raised surface for grouping
;; ════════════════════════════════════════════════════════════════════

(defn card
  [& args]
  (let [opts (opts-of args) body (body-of args)]
    (apply b/box
           (merge {:dir :col :gap :4 :bg :surface :border true
                   :radius :lg :pad :5 :shadow :sm}
                  opts)
           body)))

;; ════════════════════════════════════════════════════════════════════
;; Typography — roles from the scale
;; ════════════════════════════════════════════════════════════════════

(defn heading
  [level & body]
  (let [sz (case level 1 :3xl 2 :2xl 3 :xl 4 :lg 5 :md :sm)
        cls (t/sx {:font-size (t/text sz) :font-weight (t/weight :bold)
                   :line-height (t/tok :leading :tight) :color (t/color :text)})]
    (into [(keyword (str "h" level)) {:class cls}] body)))

(defn prose
  [& args]
  (let [opts (opts-of args) body (body-of args)
        tone (get opts :tone :default)
        cls (t/sx (merge {:font-size (t/text :md) :line-height (t/tok :leading :relaxed)
                          :color (case tone :muted (t/color :muted) :faint (t/color :faint)
                                            (t/color :text))}
                         (get opts :style {})))]
    (into [:p (merge {:class cls} (dissoc opts :tone :style))] body)))

(defn link
  [& args]
  (let [opts (opts-of args) body (body-of args)
        cls (t/sx (merge {:color (t/color :accent) :text-decoration "none"}
                         (get opts :style {})))]
    (into [:a (merge {:class cls} (dissoc opts :style))] body)))

;; ════════════════════════════════════════════════════════════════════
;; Badge — a small status pill
;; ════════════════════════════════════════════════════════════════════

(defn badge
  [& args]
  (let [opts (opts-of args) body (body-of args)
        tone (get opts :tone :default)
        bg (case tone :success (t/color :success) :danger (t/color :danger)
                      :warning (t/color :warning) :accent (t/color :accent)
                      (t/color :surface-2))]
    (apply b/box
           (merge {:as :span :inline true :dir :row :align :center
                   :pad [:0 :2] :radius :full
                   :bg bg :fg :accent-fg
                   :style (merge {:height (t/space :5) :font-size (t/text :xs)
                                  :font-weight (t/weight :semibold)}
                                 (get opts :style {}))}
                  (dissoc opts :tone :style))
           body)))

;; ════════════════════════════════════════════════════════════════════
;; Alert — an announced message block
;; ════════════════════════════════════════════════════════════════════
;;
;; role=alert so assistive tech reads it when it appears. Tones tint the border
;; and text; the surface stays calm.

(defn alert
  [& args]
  (let [opts (opts-of args) body (body-of args)
        tone (get opts :tone :info)
        accent (case tone :success (t/color :success) :danger (t/color :danger)
                          :warning (t/color :warning) (t/color :accent))]
    (apply b/box
           (merge {:dir :row :gap :3 :align :start :pad :4 :radius :md
                   :bg :surface-2
                   :role "alert"
                   :style (merge {:border-left (str "3px solid " accent)
                                  :color (t/color :text)}
                                 (get opts :style {}))}
                  (dissoc opts :tone :style))
           body)))

;; ════════════════════════════════════════════════════════════════════
;; Divider — a hairline separator
;; ════════════════════════════════════════════════════════════════════

(defn divider
  ([] (divider {}))
  ([opts]
   [:hr (merge {:class (t/sx (merge {:border "none" :border-top (str "1px solid " (t/color :border))
                                     :margin (str (t/space :3) " 0") :width "100%"}
                                    (get opts :style {})))}
               (dissoc opts :style))]))

;; ════════════════════════════════════════════════════════════════════
;; Skeleton — a loading placeholder
;; ════════════════════════════════════════════════════════════════════

(defn skeleton
  ([] (skeleton {}))
  ([opts]
   (b/box (merge {:radius :sm
                  :style (merge {:background (t/color :surface-3)
                                 :height (t/len (get opts :h :5))
                                 :width (if (contains? opts :w) (t/len (get opts :w)) "100%")}
                                (get opts :style {}))
                  :aria-hidden "true"}
                 (dissoc opts :h :w :style)))))

; Styled controls use the shared catalog, visual rules and interaction state.
;
; ── What this is ──────────────────────────────────────────────────────
;
; Components written the new way. Each one is three declarations and no CSS
; string in the view:
;
;   a KIND and its LOOK   (deflook)  what it is and how it appears
;   a PART                (defpart)  the function a view calls, and its
;                                    annotation for the explorer
;   a FOLD, where it has behavior    as data, run by the page host
;
; Nothing here hashes a class or touches a sheet. The stylesheet is static:
; `(ui.components.controls/sheet)` once, for every part in every state.
;
; ── Layout is said in relationships ───────────────────────────────────
;
; No look below states a distance between things. It states how related they
; are (:tight :related :group :section) and the system sizes that. The layout
; kinds carry the laws a screen is read by:
;
;   proximity   :group, :section, :page — nearer means more related
;   alignment   :rows / :row share one set of columns, so a list reads down
;               as well as across; :terms and :matrix do the same for facts
;   region      :list, :panel — a ground around what belongs together
;   emphasis    one accent-solid part per region (ui.layout.space/check)
;   reach       every pressable grows to a finger under [:touch]
;
; Everything that re-arranges does it on the width of its container, not the
; window, so a part behaves the same in a page, a panel or a phone.
;
; ── How a part behaves under live.socket ──────────────────────────────
;
; A part's events are the terms the view gives it (`:on-click`, `:on-pick`,
; `:on-change`), relayed by live's client as always. The page host
; (ui/fold.js) adds what a term cannot say: the cursor, typeahead, an open
; popup. Those are EPHEMERAL facts and stay in the page. What is chosen
; reaches the server as the part's own term, and comes back as a patch.
; Without the page host every part still works by pointer.



;; ════════════════════════════════════════════════════════════════════
;; 1. KINDS AND LOOKS
;; ════════════════════════════════════════════════════════════════════

;; ── the page ────────────────────────────────────────────────────────

(look/deflook :app "The root of a screen: a ground, a mode, and the width everything else answers to."
  {:container true :css "min-height:100vh;display:grid;justify-items:center;align-content:start"})

(look/deflook :page "One screen's content, held to a readable width." :tag :main :region true
  {:flow :stack :gap :group :pad [5 4 :section] :max-w 250 :w :fill
   [:at 720] {:pad [9 6 :section]}})

(look/deflook :bar "The strip across the top: where you are, and what is global." :tag :header
  {:flow :wrap :gap :related :align :center :justify :between})

(look/deflook :section "A part of a page with one subject." :tag :section :region true
  {:flow :stack :gap :related :css "min-width:0"})

(look/deflook :group "Parts of one thing." {:flow :stack :gap :tight :css "min-width:0"})

;; ── arrangement ─────────────────────────────────────────────────────

(look/deflook :stack "Groups down the page." {:flow :stack :gap :group :css "min-width:0"})
(look/deflook :cluster "Siblings in a row that wraps." {:flow :wrap :gap :related :align :center})
(look/deflook :spread "Two ends of a row." {:flow :wrap :gap :related :align :center :justify :between})
(look/deflook :grid "Equal columns that fit."
  {:flow :grid :gap :related :css "grid-template-columns:repeat(auto-fit,minmax(calc(var(--u)*56),1fr))"})
(look/deflook :scroll "Something wider than its place, scrolled in place rather than breaking the page."
  {:css "overflow-x:auto;max-width:100%"})

(look/deflook :browse "A list of things beside the one being looked at; stacked when narrow."
  {:flow :grid :gap :group :cols "minmax(0,1fr)"
   [:at 860] {:cols "calc(var(--u)*52) minmax(0,1fr)" :align :start}})
(look/deflook :index "Places to look, in named families." {:flow :stack :gap :related})
(look/deflook :browse-narrow "What stands in for the list when there is no room beside."
  {:flow :block [:at 860] {:flow :none}})
(look/deflook :browse-wide {:flow :none [:at 860] {:flow :stack :gap :related :css "position:sticky;top:calc(var(--u)*6)"}})

;; ── rows: a list whose columns line up ──────────────────────────────
;;
;; Wide, :rows is one grid and each :row borrows its columns (subgrid), so
;; the second thing in every row starts at the same x. Narrow, a row keeps
;; its first two things on a line and stacks the rest under the second.

(look/deflook :list "A ground around rows that belong together."
  {:surface :surface :radius :surface :line :subtle :depth 1})

(look/deflook :rows "Rows that share their columns." :role "list"
  {:flow :grid :gap 0 :css "grid-template-columns:minmax(0,1fr)"
   [:at 640] {:css "grid-template-columns:var(--cols,minmax(0,1fr))"}})

(look/deflook :row "One thing in a list, and what can be done to it." :role "listitem"
  {:pad [2.5 4] :line-b :subtle
   :css "display:grid;grid-template-columns:auto minmax(0,1fr);align-items:center;column-gap:var(--g-related);row-gap:var(--g-tight)"
   [:sub " > :nth-child(n+3)"] {:css "grid-column:2"}
   [:sub ":last-child"] {:line-b :none}
   [:at 640] {:pad [1.5 4] :css "grid-template-columns:subgrid;grid-column:1/-1"}
   [:at 640 :sub " > :nth-child(n+3)"] {:css "grid-column:auto"}})

(look/deflook :row-title "What a row is about." :tag :span
  {:type :body :ink :text :css "min-width:0;overflow-wrap:anywhere"
   [:in :row :done] {:ink :text-3 :css "text-decoration:line-through"}})

(look/deflook :inline "Things on one line that do not wrap." {:flow :row :gap :related :align :center :css "min-width:0"})

(look/deflook :figure "A number, set so a column of them lines up." :tag :span
  {:type :data :ink :text-2 :css "font-variant-numeric:tabular-nums;min-width:3ch;text-align:right"})

;; ── facts about a thing, lined up ───────────────────────────────────

(look/deflook :terms "Names and what they are: stacked when narrow, in two aligned columns when wide." :tag :dl
  {:flow :grid :gap :tight :cols "minmax(0,1fr)"
   [:at 560] {:gap [:tight :related] :cols "max-content minmax(0,1fr)" :css "align-items:baseline"}})
(look/deflook :term :tag :dt {:type :small :ink :text-3})
(look/deflook :desc :tag :dd
  {:type :small :ink :text-2 :pad [0 0 :related 0] :css "min-width:0"
   [:sub ":last-child"] {:pad 0}
   [:at 560] {:pad 0}})

(look/deflook :matrix "Specimens on two labelled axes." :tag :table
  {:css "border-collapse:separate;border-spacing:var(--g-related) var(--g-tight);margin:calc(var(--g-tight)*-1) calc(var(--g-related)*-1)"})
(look/deflook :axis "The name of a row or a column of a matrix." :tag :th
  {:type :small :ink :text-3 :css "font-weight:400;text-align:left;white-space:nowrap;vertical-align:middle"})
(look/deflook :slot :tag :td {:css "vertical-align:middle"})

;; ── text ────────────────────────────────────────────────────────────

(look/deflook :text {:css "margin:0"})
(look/deflook :display :is :text :tag :h1 {:type :display :ink :text})
(look/deflook :title :is :text :tag :h2 {:type :title :ink :text})
(look/deflook :heading :is :text :tag :h3 {:type :heading :ink :text})
(look/deflook :prose :is :text :tag :p {:type :body :ink :text-2 :max-w "62ch"})
(look/deflook :meta :is :text :tag :p {:type :small :ink :text-2})
(look/deflook :label :is :text :tag :label {:type :label :ink :text-2})
(look/deflook :hint :is :text :tag :p {:type :small :ink :text-3})
(look/deflook :caption "The name of a group of things, said quietly." :is :text :tag :p
  {:type :small :ink :text-3 :css "text-transform:uppercase;letter-spacing:.08em;font-size:11px"})
(look/deflook :code :is :text :tag :code {:type :data :ink :text-2})
(look/deflook :wordmark :is :text :tag :span {:type :heading :ink :text :css "letter-spacing:-.01em"})

;; ── surfaces ────────────────────────────────────────────────────────

(look/deflook :surface "Something that holds other things."
  {:surface :surface :radius :surface :line :subtle})
(look/deflook :panel :is :surface :tag :section :region true {:flow :stack :gap :related :pad 5 :depth 1})
(look/deflook :card :is :surface {:flow :stack :gap :tight :pad 4 :depth 1})
(look/deflook :popup "A surface over the page." :is :surface
  {:surface :overlay :line :normal :depth 3 :pad 1 :flow :stack :gap 0.5
   :css "position:absolute;z-index:30;top:calc(100% + var(--u));left:0;min-width:100%;width:max-content;max-width:min(calc(var(--u)*80),90vw);max-height:calc(var(--u)*70);overflow:auto"})
(look/deflook :empty "What a list says when it has nothing." {:pad [8 4] :css "text-align:center"})

;; ── pressables ──────────────────────────────────────────────────────

(look/deflook :pressable "Anything a pointer or a key can press."
  {:cursor :pointer
   :css "user-select:none;-webkit-tap-highlight-color:transparent;text-decoration:none"
   :motion ["background" "color" "border-color" "box-shadow" "transform"]
   [:on :hover]    {:surface :paint-hover}
   [:on :pressed]  {:surface :paint-pressed}
   [:on :focus]    {:ring true}
   [:on :disabled] {:fade true}
   ;; a finger needs 44 px, whatever the part looks like at rest
   [:touch]        {:min-h 11}})

(look/deflook :button "A press that does something." :is :pressable :tag :button
  {:flow :inline :align :center :justify :center :gap :tight :pad [2 4] :min-h 9
   :radius :control :type :label :paint :own :line :paint
   :css "white-space:nowrap;appearance:none"
   [:on :busy]              {:css "cursor:progress;opacity:.75"}
   [:sub "[data-size=sm]"] {:pad [1 3] :min-h 7}
   [:sub "[data-size=lg]"] {:pad [3 6] :min-h 12 :type :heading}
   ;; a plain button reads as text until it is approached
   [:sub "[data-paint$=plain]"] {:css "border-color:transparent"}
   [:in :row :sub "[data-paint$=plain]"] {:pad [1.5 2] :css "position:relative;left:calc(var(--u)*-2)"}})

(look/deflook :link "Somewhere else in the app." :is :pressable :tag :a
  {:type :label :ink :text-2 :pad [1.5 2] :radius :control :flow :inline :align :center
   [:on :current] {:ink :text :surface :selected}})

(look/deflook :entry "One of a list of places to look." :is :pressable :tag :button
  {:flow :row :align :center :pad [1.5 3] :radius :control :type :body :ink :text-2
   :css "width:100%;text-align:left"
   [:on :current] {:ink :text :surface :selected}})

(look/deflook :option "One of many, inside a list." :is :pressable :role "option"
  {:flow :row :align :center :gap 2 :pad [2 3] :radius :control :type :body :ink :text-2
   [:on :cursor]            {:surface :hover :ink :text}
   [:on :selected]          {:ink :text :css "font-weight:600"}
   [:on :selected :cursor]  {:surface :selected}
   ;; a disabled option answers nothing, whatever else holds on it
   [:on :selected :disabled] {:ink :text-3 :css "font-weight:400"}})

(look/deflook :tab "One of a strip of views." :is :pressable :tag :button :role "tab"
  {:flow :inline :align :center :gap 1.5 :pad [2 3] :type :label :ink :text-2
   :css "background:none;border-bottom:2px solid transparent;margin-bottom:-1px;border-radius:0;white-space:nowrap"
   [:on :cursor]   {:ink :text}
   [:on :selected] {:ink :text :css "border-bottom-color:var(--i-accent)"}})

(look/deflook :count "How many, beside the name of what is counted." :tag :span
  {:type :data :ink :text-3 :css "font-variant-numeric:tabular-nums"})

(look/deflook :switch "On or off." :is :pressable :tag :button :role "switch"
  {:w 11 :h 6 :radius :pill :surface :sunken :line :normal
   :css "position:relative;flex:none;padding:0"
   [:sub "::after"] {:css "content:'';position:absolute;top:50%;left:calc(var(--u)*.75);width:calc(var(--u)*4);height:calc(var(--u)*4);transform:translateY(-50%);border-radius:inherit;background:var(--i-text-2);transition:left var(--m-fast) var(--m-ease),background var(--m-fast) var(--m-ease)"}
   [:on :checked] {:tone [:accent :solid] :css "background:var(--bg);border-color:var(--bg)"}
   [:on :checked :sub "::after"] {:css "left:calc(100% - var(--u)*4.75);background:var(--fg)"}
   ;; it keeps its shape under a finger; the area around it grows instead
   [:touch] {:min-h 6}
   [:touch :sub "::before"] {:css "content:'';position:absolute;inset:calc(var(--u)*-2.5)"}})

(look/deflook :check "Done or not." :is :pressable :tag :button :role "checkbox"
  {:w 5 :h 5 :line :strong :surface :field
   :css "position:relative;flex:none;padding:0;border-radius:6px;display:grid;place-items:center"
   [:on :checked] {:tone [:accent :solid] :css "background:var(--bg);border-color:var(--bg);color:var(--fg)"}
   [:on :checked :sub "::after"] {:css "content:'';width:55%;height:30%;border-left:2px solid currentColor;border-bottom:2px solid currentColor;transform:translateY(-15%) rotate(-45deg)"}
   ;; some of a set chosen: a bar, not a tick
   [:sub "[data-mixed]::after"] {:css "content:'';width:50%;height:2px;border-radius:1px;background:var(--i-accent)"}
   [:touch] {:min-h 5}
   [:touch :sub "::before"] {:css "content:'';position:absolute;inset:calc(var(--u)*-3)"}})

;; ── fields ──────────────────────────────────────────────────────────

(look/deflook :field "A label, a control and what to know about it." {:flow :stack :gap :tight :css "min-width:0"})
(look/deflook :input :tag :input
  {:pad [2 3] :min-h 9 :surface :field :line :normal :radius :control :type :body :ink :text
   :w :fill :css "appearance:none;min-width:0"
   :motion ["border-color" "box-shadow"]
   [:on :focus]    {:ring true}
   [:on :invalid]  {:css "border-color:var(--p-danger-plain-fg)"}
   [:on :disabled] {:fade true}
   [:touch]        {:min-h 11}})
(look/deflook :error :is :text :tag :p :role "alert"
  {:type :small :css "color:var(--p-danger-plain-fg)"})
(look/deflook :composer "A field and the one press that sends it, on a line."
  {:flow :row :gap :tight :align :start :pad [3 4]
   [:sub " > :first-child"] {:grow 1}
   [:sub " > [data-part=button]"] {:min-h 10.5}
   ;; a choice beside the field keeps its width; the field takes what is left
   [:sub " > [data-part=picker]"] {:css "flex:none"}})

;; ── collections ─────────────────────────────────────────────────────

(look/deflook :listbox "A list to choose from." :role "listbox"
  {:flow :stack :gap 0.5 :css "outline:none"
   [:on :focus] {:ring true}})
(look/deflook :tabs "A strip of views." :role "tablist"
  {:flow :row :gap 1 :line-b :normal :css "outline:none;overflow-x:auto;scrollbar-width:none"
   ;; the ring sits inside the strip, on the tab the cursor is on
   [:on :focus :sub " [data-cursor]"] {:ring true :css "outline-offset:-2px;border-radius:var(--r-control)"}})
(look/deflook :picker "A choice that opens."
  {:css "position:relative;display:inline-block;max-width:100%;min-width:0"
   ;; a long name shortens inside its button rather than widening the page
   [:sub " > [data-part=button]"] {:css "max-width:100%"}
   [:sub " > [data-part=button] > span:first-child"] {:css "overflow:hidden;text-overflow:ellipsis;min-width:0"}})
(look/deflook :picker-list :is :popup :role "listbox"
  {:flow :none
   [:in :picker :open] {:flow :stack}})
(look/deflook :caret :tag :span {:ink :text-3 :css "font-size:.8em"})

;; ── a value on a track ──────────────────────────────────────────────

(look/deflook :slider "A value in a range."
  {:pad [3 0] :grow 1 :css "position:relative;min-width:calc(var(--u)*24)"
   [:on :within :sub " [data-part=thumb]"] {:ring true}
   [:on :disabled] {:fade true}
   [:touch] {:pad [5 0]}})
(look/deflook :track {:h 1.5 :radius :pill :surface :sunken :css "position:relative;overflow:hidden"})
(look/deflook :fill
  {:tone [:accent :solid] :css "position:absolute;inset:0 auto 0 0;width:calc(var(--pct,0)*1%);background:var(--bg)"})
(look/deflook :thumb
  {:w 4.5 :h 4.5 :radius :pill :surface :overlay :line :strong :depth 1
   :css "position:absolute;top:50%;left:calc(var(--pct,0)*1%);transform:translate(-50%,-50%)"
   :motion ["transform" "box-shadow"]
   [:in :slider :dragging] {:depth 2 :css "transform:translate(-50%,-50%) scale(1.15)"}
   [:touch] {:w 6 :h 6}})

;; ── small marks ─────────────────────────────────────────────────────

(look/deflook :badge "A word about a thing." :tag :span
  {:flow :inline :align :center :gap 1 :pad [0.5 2] :radius :pill :type :small :paint :own
   :css "border:var(--bw) solid var(--ln,transparent);white-space:nowrap"})
(look/deflook :swatch "A colour, shown with the text it carries." :tag :span
  {:flow :inline :align :center :justify :center :pad [1 2] :radius :control :type :data
   :css "min-width:calc(var(--u)*16);font-variant-numeric:tabular-nums"})

;; ── a few of many, side by side ─────────────────────────────────────

(look/deflook :segmented "A choice among few, all in sight." :role "listbox"
  {:flow :inline :gap 0.5 :pad 0.5 :radius :control :surface :sunken :line :subtle
   :css "outline:none;max-width:100%;overflow-x:auto;scrollbar-width:none;align-self:flex-start;width:fit-content"
   [:on :focus :sub " [data-cursor]"] {:ring true}})
(look/deflook :segment "One of a few." :is :pressable :tag :button :role "option"
  {:flow :inline :align :center :justify :center :pad [1.5 3] :radius :control :type :label :ink :text-2
   :css "background:none;border:0;white-space:nowrap;font:inherit"
   [:on :cursor]   {:ink :text}
   [:on :selected] {:ink :text :surface :raised :depth 1}})

;; ── a number changed by a step ──────────────────────────────────────

(look/deflook :stepper "A number with the two steps that change it." {:flow :inline :gap 1 :align :center})
(look/deflook :step :is :pressable :tag :button
  {:w 8 :h 8 :radius :control :surface :field :line :normal :type :label :ink :text-2
   :css "display:grid;place-items:center;padding:0;font:inherit"
   [:touch] {:w 11 :h 11}})

;; ── who, in two letters ─────────────────────────────────────────────

(look/deflook :initials "A person, where there is no room for the name." :tag :span
  {:w 7 :h 7 :radius :pill :surface :raised :line :subtle :type :small :ink :text-2
   :css "display:inline-grid;place-items:center;flex:none;font-size:11px;letter-spacing:.02em"})

;; ════════════════════════════════════════════════════════════════════
;; 2. PARTS
;; ════════════════════════════════════════════════════════════════════

(defn- without [m ks] (apply dissoc m ks))

(part/defpart styled-button
  "A press that does something. Its paint is a tone on a weight; hover, pressed and their contrast are derived."
  {:kind :button :family "Actions"
   :params {:tone paint/tones :weight paint/weights}
   :facts [:disabled :busy]
   :sample ["Save"]
   :examples [{:state "The one action a screen is for" :args [{:tone :accent :weight :solid} "Save"]}
              {:state "Destructive, asked twice" :args [{:tone :danger :weight :soft} "Delete"]}
              {:state "Beside the main action" :args [{:weight :plain} "Cancel"]}]}
  [& args]
  (let [opts (part/opts-of args)
        facts (get opts :facts {})
        off (or (get facts :disabled) (get facts :busy))
        base (assoc (without opts [:tone :weight :size])
                    :type (get opts :type "button")
                    :paint [(get opts :tone :neutral) (get opts :weight :soft)]
                    :facts facts)
        base (if (some? (get opts :size)) (assoc base :data-size (name (get opts :size))) base)
        ;; a button that cannot act carries the real attribute and no handler
        base (if off (assoc (dissoc base :on-click) :disabled true) base)]
    (apply part/part :button base (part/body-of args))))

(part/defpart styled-badge
  "A word about a thing: its status, its kind, its count."
  {:kind :badge :family "Status"
   :params {:tone paint/tones :weight [:soft :solid]}
   :sample ["Open"]}
  [& args]
  (let [opts (part/opts-of args)]
    (apply part/part :badge
           (assoc (without opts [:tone :weight]) :paint [(get opts :tone :neutral) (get opts :weight :soft)])
           (part/body-of args))))

(part/defpart styled-field
  "A labelled input. The label is tied to the input; an error is announced, not only coloured."
  {:kind :field :family "Inputs"
   :facts [:invalid :disabled]
   :sample [{:name :email :label "Email" :value "ada@example.org"}]
   :examples [{:state "With a hint" :args [{:name :email :label "Email" :hint "We never share it."}]}
              {:state "Refused" :args [{:name :email :label "Email" :value "ada@" :error "Not an address."}]}
              {:state "Named for a screen reader only" :args [{:name :q :label "Search" :quiet true :placeholder "Search"}]}]}
  [opts]
  (let [id (str "f-" (name (get opts :name :field)))
        error (get opts :error)
        facts (get opts :facts {})
        facts (if (some? error) (assoc facts :invalid true) facts)
        about (cond (some? error) (str id "-error") (some? (get opts :hint)) (str id "-hint") :else nil)
        quiet (= true (get opts :quiet))
        input (merge {:id id :name (name (get opts :name :field)) :type (get opts :type "text")
                      :value (get opts :value "") :facts facts}
                     (if quiet {:aria-label (get opts :label "")} {})
                     (if (get facts :disabled) {:disabled true} {})
                     (if (some? about) {:aria-describedby about} {})
                     (if (some? (get opts :on-input)) {:on-input (get opts :on-input)} {})
                     (if (some? (get opts :on-change)) {:on-change (get opts :on-change)} {})
                     (if (some? (get opts :on-keydown.enter)) {:on-keydown.enter (get opts :on-keydown.enter)} {})
                     (if (some? (get opts :placeholder)) {:placeholder (get opts :placeholder)} {})
                     ;; Enter presses the button with this id (the page host)
                     (if (some? (get opts :enter)) {:data-enter (get opts :enter) :autocomplete "off"} {}))]
    (part/part :field
      ;; a quiet field keeps its name for assistive tech and drops the visible label
      (if quiet nil (part/part :label {:for id} (get opts :label "")))
      (part/part :input input)
      (cond (some? error) (part/part :error {:id about} error)
            (some? (get opts :hint)) (part/part :hint {:id about} (get opts :hint))
            :else nil))))

(part/defpart switch
  "On or off, now. `:on-click` is the term that flips it."
  {:kind :switch :family "Inputs"
   :facts [:checked :disabled]
   :sample [{:label "Notify me"}]}
  [opts]
  (let [facts (merge {:checked false} (get opts :facts {}))]
    (part/part :inline
      (part/part :switch (merge {:type "button" :aria-label (get opts :label "") :facts facts}
                                (if (and (some? (get opts :on-click)) (not (get facts :disabled)))
                                  {:on-click (get opts :on-click)} {})))
      (part/part :label {:as :span} (get opts :label "")))))

(part/defpart check
  "Done or not. A box that names what it marks; `:on-click` is the term that flips it."
  {:kind :check :family "Inputs"
   :facts [:checked :disabled]
   :sample [{:label "Mark done"}]}
  [opts]
  (let [facts (merge {:checked false} (get opts :facts {}))]
    (part/part :check (merge (dissoc opts :label :facts :on-click)
                             {:type "button" :aria-label (get opts :label "") :facts facts}
                             (if (and (some? (get opts :on-click)) (not (get facts :disabled)))
                               {:on-click (get opts :on-click)} {})))))

(defn- option-of
  "One [value label] as an option: its facts from the chosen value, its term
   from `on-pick` (a function of the value, so the view owns the vocabulary)."
  [chosen on-pick disabled v-label]
  (let [v (nth v-label 0) label (nth v-label 1)
        off (contains? disabled v)]
    (part/part :option (merge {:data-item (part/text-of v)
                               :facts {:selected (= v chosen) :disabled off}}
                              (if (and (some? on-pick) (not off)) {:on-click (on-pick v)} {}))
      label)))

(part/defpart listbox
  "Choose one from a list. Arrows move a cursor, a letter jumps to a match, Enter chooses."
  {:kind :listbox :family "Choices"
   :fold [[:cursor] [:marks] [:typeahead]]
   :sample [{:label "Assignee" :value "grace"
             :options [["ada" "Ada Lovelace"] ["grace" "Grace Hopper"] ["katherine" "Katherine Johnson"]]}]
   :examples [{:state "One unavailable"
               :args [{:label "Assignee" :value "ada" :disabled #{"grace"}
                       :options [["ada" "Ada Lovelace"] ["grace" "Grace Hopper"]]}]}]}
  [opts]
  (part/part :listbox (merge {:tabindex "0" :aria-label (get opts :label "")
                              :fold [[:cursor] [:marks] [:typeahead]]}
                             (if (some? (get opts :id)) {:id (get opts :id)} {}))
    (map (fn [o] (option-of (get opts :value) (get opts :on-pick) (get opts :disabled #{}) o))
         (get opts :options []))))

(part/defpart tabs
  "A strip of views of one thing. The arrows move and choose at once. A tab may carry a count."
  {:kind :tabs :family "Navigation"
   :fold [[:cursor :horizontal] [:marks :follow]]
   :sample [{:label "Views" :value "open" :tabs [["open" "Open" 2] ["done" "Done" 1] ["all" "All" 3]]}]
   :examples [{:state "Without counts" :args [{:label "Views" :value "list" :tabs [["board" "Board"] ["list" "List"]]}]}]}
  [opts]
  (let [chosen (get opts :value) on-pick (get opts :on-pick)]
    (part/part :tabs {:tabindex "0" :aria-label (get opts :label "")
                      :fold [[:cursor :horizontal] [:marks :follow]]}
      (map (fn [t]
             (let [v (nth t 0)]
               (part/part :tab (merge {:type "button" :tabindex "-1"
                                       :data-item (part/text-of v)
                                       :facts {:selected (= v chosen)}}
                                      (if (some? on-pick) {:on-click (on-pick v)} {}))
                 (nth t 1)
                 (if (> (count t) 2) (part/part :count (str (nth t 2))) nil))))
           (get opts :tabs [])))))

(part/defpart picker
  "Choose one from a list that opens. A listbox behind a button: the same cursor, marks and typeahead, plus a layer."
  {:kind :picker :family "Choices"
   :params {:weight [:soft :plain]}
   :fold [[:layer] [:cursor] [:marks] [:typeahead]]
   :sample [{:label "Assignee" :value "grace"
             :options [["ada" "Ada Lovelace"] ["grace" "Grace Hopper"] ["katherine" "Katherine Johnson"]]}]}
  [opts]
  (let [chosen (get opts :value)
        options (get opts :options [])
        picked (some (fn [o] (if (= (nth o 0) chosen) (nth o 1) nil)) options)
        ;; :prefix says what the shown choice is of ("Owner: Grace Hopper")
        shown (cond (nil? picked) (get opts :placeholder "Choose…")
                    (some? (:prefix opts)) (str (:prefix opts) picked)
                    :else picked)]
    (part/part :picker (merge {:fold [[:layer] [:cursor] [:marks] [:typeahead]]}
                              (if (some? (get opts :id)) {:id (get opts :id)} {}))
      (part/part :button {:type "button" :paint [:neutral (get opts :weight :soft)] :data-trigger ""
                          :aria-haspopup "listbox" :aria-label (str (get opts :label "") ": " shown)}
        [:span shown] (part/part :caret {:aria-hidden "true"} "▾"))
      (part/part :picker-list {:aria-label (get opts :label "")}
        (map (fn [o] (option-of chosen (get opts :on-pick) (get opts :disabled #{}) o)) options)))))

(part/defpart choice
  "One of a few, all in sight. Arrows move and choose at once; for more than five, a picker."
  {:kind :segmented :family "Choices"
   :fold [[:cursor :horizontal] [:marks :follow]]
   :sample [{:label "Severity" :value :sev2 :options [[:sev1 "Critical"] [:sev2 "Major"] [:sev3 "Minor"]]}]}
  [opts]
  (let [chosen (get opts :value) on-pick (get opts :on-pick)]
    (part/part :segmented {:tabindex "0" :aria-label (get opts :label "") :aria-orientation "horizontal"
                           :fold [[:cursor :horizontal] [:marks :follow]]}
      (map (fn [o]
             (let [v (nth o 0)]
               (part/part :segment (merge {:type "button" :tabindex "-1" :data-item (part/text-of v)
                                           :facts {:selected (= v chosen)}}
                                          (if (some? on-pick) {:on-click (on-pick v)} {}))
                 (nth o 1))))
           (get opts :options [])))))

(part/defpart stepper
  "A number changed one step at a time, within its range. Each step is a press with its own term."
  {:kind :stepper :family "Inputs"
   :sample [{:label "Quantity" :value 2 :min 1 :max 99}]
   :examples [{:state "At its floor" :args [{:label "Quantity" :value 1 :min 1 :max 99}]}]}
  [opts]
  (let [v (get opts :value 0) lo (get opts :min) hi (get opts :max) lbl (get opts :label "")
        step (fn [d glyph words]
               (let [off (or (and (< d 0) (some? lo) (<= v lo)) (and (> d 0) (some? hi) (>= v hi)))]
                 (part/part :step (merge {:type "button" :aria-label (str words " " lbl)}
                                         (if off {:disabled true :facts {:disabled true}} {})
                                         (if (and (not off) (some? (get opts :on-step))) {:on-click ((get opts :on-step) d)} {}))
                   glyph)))]
    (part/part :stepper {:role "group" :aria-label lbl}
      (step -1 "−" "Less")
      (part/part :figure {:aria-live "polite"} (str v))
      (step 1 "+" "More"))))

(defn- pct [lo hi v]
  (if (= hi lo) 0 (quot (* 100 (- v lo)) (- hi lo))))

(part/defpart slider
  "A value in a range. Drag, click the track, or use the arrows; `:on-change` receives the committed value."
  {:kind :slider :family "Inputs"
   :facts [:dragging :disabled]
   :sample [{:label "Priority" :value 40}]
   :examples [{:state "In steps of ten" :args [{:label "Volume" :value 70 :step 10}]}]}
  [opts]
  (let [lo (get opts :min 0) hi (get opts :max 100) step (get opts :step 5)
        v (get opts :value lo)
        nm (name (get opts :name :value))
        off (get (get opts :facts {}) :disabled)]
    (part/part :slider {:style (str "--pct:" (pct lo hi v))
                        :facts (get opts :facts {})
                        :fold [[:drag {:kind :track :lo lo :hi hi :step step} v]]}
      (part/part :track (part/part :fill))
      (part/part :thumb)
      ;; The platform already has this behavior, so the part stands on it: a
      ;; real range input owns the pointer, the keys, touch and the
      ;; accessible name, and its change is the committed value live relays.
      ;; The page host only mirrors it into facts while it moves.
      [:input (merge {:type "range" :name nm :min (str lo) :max (str hi) :step (str step) :value (str v)
                      :aria-label (get opts :label "")
                      :style "position:absolute;inset:0;width:100%;height:100%;opacity:0;margin:0;cursor:pointer"}
                     (if off {:disabled true} {})
                     (if (and (some? (get opts :on-change)) (not off)) {:on-change (get opts :on-change)} {}))])))

;; ── the stylesheet ──────────────────────────────────────────────────

(defn sheet
  "The static stylesheet for every part here, under a system (default
   ui.style.color/loom) and an optional skin."
  ([] (sheet paint/loom {}))
  ([sys] (sheet sys {}))
  ([sys skin] (look/sheet sys skin)))

;; ── values on one scale ─────────────────────────────────────────────

(look/deflook :meter "A value as a length, on a scale shared with its neighbours."
  {:flow :row :gap :tight :align :center :css "min-width:0"})
(look/deflook :meter-track {:h 2 :min-w 16 :radius :pill :surface :sunken :css "flex:1;position:relative;overflow:hidden"})
(look/deflook :meter-fill
  {:h 2 :radius :pill :paint :own :css "position:absolute;inset:0 auto 0 0;width:calc(var(--pct,0)*1%);transition:width .3s var(--m-ease)"})

;; ── bars on one scale ───────────────────────────────────────────────

(part/defpart bar
  "A value as a length. Bars beside each other share a scale, so a longer one is a larger value."
  {:kind :meter :family "Status"
   :sample [{:label "Priority" :value 60 :max 100}]}
  [opts]
  (let [hi (get opts :max 100) lo (get opts :min 0) v (get opts :value 0)
        pct (if (= hi lo) 0 (quot (* 100 (- (max lo (min hi v)) lo)) (- hi lo)))]
    (part/part :meter {:role "meter" :aria-label (get opts :label "") :aria-valuemin (str lo) :aria-valuemax (str hi) :aria-valuenow (str v)}
      (part/part :meter-track {:style (str "--pct:" pct)} (part/part :meter-fill {:paint [(get opts :tone :accent) :solid] :data-width-percent pct}))
      (part/part :figure (get opts :shown (str v))))))


;; ════════════════════════════════════════════════════════════════════
;; 3. WHAT A SCREEN SAYS WHEN IT HAS NOTHING, IS WAITING, OR FAILED;
;;    AND THE SMALL ARRANGERS ui.components.controls HAD (roster R36)
;; ════════════════════════════════════════════════════════════════════
;;
;; Every derived screen meets these: a list with nothing in it yet, a page
;; still being read, a read that failed. They are said once here so no
;; screen improvises them, and so they keep their place: a list's empty
;; state is drawn where its rows would be, at the same width, so the page
;; does not jump when the first row arrives.

(look/deflook :divider "Where one run of things ends and the next begins." :role "separator"
  {:flow :row :gap :related :align :center :type :small :ink :text-3
   :css "margin:0;border:0;min-height:1px"
   [:sub "::before"] {:css "content:'';flex:1;height:1px;background:var(--l-subtle)"}
   [:sub "[data-said]::after"] {:css "content:'';flex:1;height:1px;background:var(--l-subtle)"}
   [:sub "[data-said]::before"] {:css "flex:0 0 calc(var(--u)*4)"}})

(look/deflook :skeleton "Where something being read will be: its shape, quietly moving." :role "status"
  {:flow :stack :gap :related :css "min-width:0"})
(look/deflook :skeleton-line :tag :span
  {:h 3.5 :radius :control :surface :sunken
   :css "display:block;width:var(--w,100%);background:linear-gradient(90deg,var(--s-sunken) 0%,var(--s-hover) 45%,var(--s-sunken) 90%);background-size:300% 100%;animation:loom-shimmer 1.6s ease-in-out infinite"
   [:sub "[data-as=title]"] {:h 5}
   [:sub "[data-as=face]"] {:w 7 :h 7 :radius :pill :css "flex:none"}})
(look/deflook :skeleton-row {:flow :row :gap :related :align :center :css "min-width:0"
                             [:sub " > :last-child"] {:grow 1}})

(look/deflook :empty-state "A place with nothing in it yet: what will be here, and the way to the first." :region true
  {:flow :stack :gap :related :align :center :pad [8 5] :radius :surface
   :css "text-align:center;border:1px dashed var(--l-normal);min-width:0"
   [:sub " > [data-part=prose]"] {:css "margin-inline:auto"}})
(look/deflook :state-mark "A quiet mark above a state's words." :tag :span
  {:w 10 :h 10 :radius :pill :surface :sunken :ink :text-3 :type :heading
   :css "display:grid;place-items:center;flex:none" })

(look/deflook :error-state "A read or a change that failed: what failed, in words, and what to do." :role "alert" :region true
  {:flow :stack :gap :related :pad [4 5] :radius :surface :surface :surface :line :subtle
   :css "border-left:3px solid var(--p-danger-plain-fg);min-width:0"
   [:sub " > [data-part=heading]"] {:css "color:var(--p-danger-plain-fg)"}})

(look/deflook :disclosure "More, folded away until asked for." :tag :details
  {:flow :stack :gap 0 :css "min-width:0"
   [:sub "[open] > summary"] {:css "margin-bottom:var(--g-related)"}
   [:sub "[open] > summary > [data-part=chevron]"] {:css "transform:rotate(90deg)"}})
(look/deflook :disclosure-head :is :pressable :tag :summary
  {:flow :row :gap :related :align :center :pad [1.5 2] :radius :control :type :label :ink :text
   :css "list-style:none;margin-inline:calc(var(--u)*-2);width:fit-content;max-width:100%"
   [:sub "::-webkit-details-marker"] {:css "display:none"}
   [:on :focus] {:ring true}})
(look/deflook :chevron :tag :span
  {:ink :text-3 :css "display:inline-block;transition:transform var(--m-fast) var(--m-ease);font-size:.8em"})

(look/deflook :facts "A few things about one thing, each a name over its value, in columns that fit." :tag :dl
  {:flow :grid :gap [:group :related]
   :css "margin:0;grid-template-columns:repeat(var(--cols,auto-fit),minmax(min(100%,calc(var(--u)*36)),1fr))"})
(look/deflook :fact {:flow :stack :gap :tight :css "min-width:0"})
(look/deflook :fact-name :tag :dt {:type :small :ink :text-3})
(look/deflook :fact-value :tag :dd {:type :body :ink :text :css "margin:0;min-width:0;overflow-wrap:anywhere"})

(look/deflook :who "A person or an agent: a face, a name, and what they are here."
  {:flow :row :gap :related :align :center :css "min-width:0"
   [:sub " > [data-part=initials][data-agent]"] {:radius :control}
   [:sub "[data-size=lg] > [data-part=initials]"] {:w 10 :h 10 :css "font-size:14px"}})
(look/deflook :who-words {:flow :stack :gap 0 :css "min-width:0"})
(look/deflook :who-name :tag :span {:type :label :ink :text :css "overflow:hidden;text-overflow:ellipsis;white-space:nowrap"})

(defn- initials-of [s]
  (let [ws (filter (fn [w] (not (= "" w))) (String/split (str s) " "))]
    (String/upcase (apply str (map (fn [w] (subs w 0 1)) (take 2 ws))))))

(part/defpart styled-divider
  "Where one run of things ends and the next begins; with words, it says what the next run is."
  {:kind :divider :family "Layout"
   :sample ["Earlier"]
   :examples [{:state "Without words" :args []}
              {:state "Naming what follows" :args ["Yesterday"]}]}
  [& args]
  (let [opts (part/opts-of args) body (part/body-of args)]
    (if (empty? body)
      (part/part :divider (merge {:aria-hidden "true"} opts))
      (apply part/part :divider (merge {:data-said "" :role "separator"} opts) body))))

(part/defpart styled-skeleton
  "Where something being read will be, in its own shape, so the page does not move when it arrives: :as :text, :rows or :card."
  {:kind :skeleton :family "Status"
   :params {:as [:rows :text :card]}
   :sample [{:as :rows :n 3}]}
  [opts]
  (let [n (get opts :n 3)
        widths ["92%" "76%" "84%" "64%" "88%"]
        line (fn [i as] (part/part :skeleton-line (merge {:style (str "--w:" (nth widths (mod i (count widths))))}
                                                        (if (some? as) {:data-as as} {}))))
        what (get opts :label "Loading")]
    (part/part :skeleton (merge {:aria-busy "true" :aria-label what} (dissoc opts :as :n :label))
      (case (get opts :as :rows)
        :text (map (fn [i] (line i nil)) (range n))
        :card (list (line 0 "title") (line 1 nil) (line 3 nil))
        (map (fn [i] (part/part :skeleton-row {:key (str i)} (line i "face")
                       (part/part :group (line i nil) (part/part :skeleton-line {:style "--w:38%;height:calc(var(--u)*2.5)"}))))
             (range n))))))

(part/defpart empty-state
  "A place with nothing in it yet: what will be here, in a sentence, and the one way to the first of it."
  {:kind :empty-state :family "Status"
   :sample [{:title "No tasks yet" :body "Tasks you add, or that are given to you, appear here."
             :action ["Add a task"]}]
   :examples [{:state "Narrowed to nothing" :args [{:title "Nothing matches" :body "No task is owned by Ada and due this week."
                                                     :action ["Clear the filter"]}]}]}
  [opts]
  (let [action (get opts :action)
        action (if (vector? action)
                 (if (string? (first action))
                   (styled-button {:tone :accent :weight :soft :on-click (second action)} (first action))
                   action)
                 action)]
    (part/part :empty-state (dissoc opts :title :body :action :mark)
      (if (some? (:mark opts)) (part/part :state-mark {:aria-hidden "true"} (:mark opts)) nil)
      (part/part :heading (get opts :title "Nothing here yet"))
      (if (some? (:body opts)) (part/part :prose (:body opts)) nil)
      action)))

(part/defpart error-state
  "A read or a change that failed: what failed in words a person uses, and the one thing to do about it."
  {:kind :error-state :family "Status"
   :sample [{:title "The tasks could not be read" :body "The store did not answer in time. Nothing you typed was lost."
             :action ["Try again"]}]}
  [opts]
  (let [action (get opts :action)
        action (if (and (vector? action) (string? (first action)))
                 (styled-button {:weight :soft :on-click (second action)} (first action))
                 action)]
    (part/part :error-state (dissoc opts :title :body :action)
      (part/part :heading (get opts :title "Something went wrong"))
      (if (some? (:body opts)) (part/part :meta (:body opts)) nil)
      (if (some? action) (part/part :cluster action) nil))))

(part/defpart disclosure
  "More, folded away until asked for. The summary says what is inside; the page keeps it open or shut without the server."
  {:kind :disclosure :family "Layout"
   :sample [{:summary "Advanced" :hint "3 settings"} (part/part :meta "Retention, export and the webhook.")]
   :examples [{:state "Open" :args [{:summary "Why it was paged" :open true} (part/part :meta "p99 above 1 s for 5 min on payments-api.")]}]}
  [& args]
  (let [opts (part/opts-of args)]
    (apply part/part :disclosure (merge (dissoc opts :summary :hint :open) (if (:open opts) {:open ""} {}))
           (part/part :disclosure-head
             (part/part :chevron {:aria-hidden "true"} "▸")
             [:span (get opts :summary "")]
             (if (some? (:hint opts)) (part/part :count (:hint opts)) nil))
           (part/body-of args))))

(part/defpart facts
  "A few things about one thing, each a name over its value, in as many columns as fit (or :cols)."
  {:kind :facts :family "Layout"
   :sample [{} [["Owner" "Grace Hopper"] ["Due" "Friday"] ["Priority" "80"] ["State" "In progress"]]]}
  [& args]
  (let [opts (part/opts-of args)
        rows (part/body-of args)
        rows (if (and (= 1 (count rows)) (sequential? (first rows)) (sequential? (first (first rows)))) (first rows) rows)]
    (part/part :facts (merge (dissoc opts :cols) (if (some? (:cols opts)) {:style (str "--cols:" (:cols opts))} {}))
      (map (fn [r] (part/part :fact {:key (str (nth r 0))}
                     (part/part :fact-name (nth r 0))
                     (part/part :fact-value (nth r 1))))
           rows))))

(part/defpart who
  "A person or an agent: a face in two letters, the name, and what they are here. An agent's face is square."
  {:kind :who :family "Status"
   :params {:kind [:person :agent]}
   :sample [{:name "Grace Hopper" :role "Incident lead"}]}
  [opts]
  (let [nm (get opts :name "Someone")
        agent (= :agent (:kind opts))]
    (part/part :who (merge (dissoc opts :name :role :kind :size)
                           (if (some? (:size opts)) {:data-size (name (:size opts))} {}))
      (part/part :initials (merge {:aria-hidden "true"} (if agent {:data-agent ""} {})) (initials-of nm))
      (part/part :who-words
        (part/part :who-name nm)
        (if (some? (:role opts)) (part/part :hint (:role opts)) nil)))))
