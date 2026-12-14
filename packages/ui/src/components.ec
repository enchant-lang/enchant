; ui/components.bl — the second tier of the component vocabulary.
;
; ui.components.controls carries the atoms (button, field, card, badge, alert…). This file
; carries the compound, interaction-heavy parts that every real app screen
; needs and that were, until now, re-improvised per app: overlays (dialog,
; drawer), navigation (tabs), disclosure (a native fold), data display (table,
; facts, identity chip, relative time, kbd, progress, a stage timeline), and
; feedback (toast, empty/error states). Same contract as ui.components.controls: a pure
; function of inputs → hiccup, painted
; from tokens, arranged by the box, accessible by construction, events as the
; closed [:intent …]/[:assign …]/[:navigate …] term vocabulary.
;
; Interactivity that needs no server round-trip (a dialog's open/close, a tab
; switch) is driven by tiny, dependency-free inline scripts keyed off data-*
; attributes — the same shape the live client already reads. Everything renders
; identically in a static page and over a live socket.

(ns ui.components
  (:require [ui.style.tokens :as t]
            [ui.layout :as b]
            [ui.components.controls :as ui]
            [ui.style :as look]
            [ui.patterns.forms.edit :as edit]
            [ui.catalog :as part]))

(defn- opts-of [args] (if (and (seq args) (map? (first args))) (first args) {}))
(defn- body-of [args] (if (and (seq args) (map? (first args))) (rest args) args))

;; a colour token at partial opacity, as an rgba() string. ui.style.tokens has no
;; alpha helper, so a scrim / soft ring computes it here from the hex token.
(defn- hex->rgb [hex]
  (let [h (if (String/starts_with? hex "#") (subs hex 1 (count hex)) hex)]
    (if (>= (count h) 6)
      [(ec.data.codec/parse-integer (subs h 0 2) 16)
       (ec.data.codec/parse-integer (subs h 2 4) 16)
       (ec.data.codec/parse-integer (subs h 4 6) 16)]
      [0 0 0])))

(defn- alpha [color-key a]
  (let [[r g bl] (hex->rgb (t/color color-key))]
    (str "rgba(" r "," g "," bl "," a ")")))

;; ════════════════════════════════════════════════════════════════════
;; Identity — an avatar + name + role, for people and agents
;; ════════════════════════════════════════════════════════════════════
;;
;; (identity {:name "Amina" :role "Partner" :kind :person})
;; kind :agent draws a square (a machine); :person draws a circle.

(defn- initials [nm]
  (let [parts (filter (fn [w] (not (= "" w))) (split (or nm "") " "))]
    (cond
      (empty? parts) "?"
      (= 1 (count parts)) (String/upcase (subs (first parts) 0 1))
      :else (String/upcase (str (subs (first parts) 0 1)
                                (subs (first (rest parts)) 0 1))))))

(defn identity
  [& args]
  (let [opts (opts-of args)
        nm (get opts :name "Unknown")
        role (get opts :role)
        kind (get opts :kind :person)
        av-cls (t/sx {:width (t/space :7) :height (t/space :7)
                      :border-radius (if (= kind :agent) (t/radius :md) (t/radius :full))
                      :background (t/color :accent) :color (t/color :accent-fg)
                      :display "flex" :align-items "center" :justify-content "center"
                      :font-size (t/text :xs) :font-weight (t/weight :bold) :flex-shrink "0"})]
    (b/box {:dir :row :gap :2 :align :center}
      [:span {:class av-cls :aria-hidden "true"} (initials nm)]
      (b/box {:dir :col}
        [:span {:class (t/sx {:font-weight (t/weight :semibold) :font-size (t/text :sm)
                              :color (t/color :text)})} nm]
        (when role
          [:span {:class (t/sx {:font-size (t/text :xs) :color (t/color :muted)})} role])))))

;; ════════════════════════════════════════════════════════════════════
;; when — a relative time with the absolute in a tooltip
;; ════════════════════════════════════════════════════════════════════
;;
;; Dates in this product are YYYYMMDD longs. `when` renders a human string
;; ("28 Aug 2026") in a <time> with the ISO value in `datetime` + `title`, so a
;; date is never a bare integer on screen again.

(def ^:private months
  ["Jan" "Feb" "Mar" "Apr" "May" "Jun" "Jul" "Aug" "Sep" "Oct" "Nov" "Dec"])

(defn- ymd-parts [d]
  (if (and (number? d) (>= d 10000000) (< d 100000000))
    (let [y (quot d 10000) m (rem (quot d 100) 100) day (rem d 100)] [y m day])
    nil))

(defn when-day
  [d]
  (let [p (ymd-parts d)]
    (if (nil? p)
      [:span (str d)]
      (let [[y m day] p
            iso (str y "-" (if (< m 10) "0" "") m "-" (if (< day 10) "0" "") day)
            human (str day " " (nth months (- m 1)) " " y)]
        [:time {:datetime iso :title iso
                :class (t/sx {:color (t/color :muted) :font-size (t/text :sm)})}
         human]))))

;; ════════════════════════════════════════════════════════════════════
;; kbd — a keyboard hint
;; ════════════════════════════════════════════════════════════════════

(defn kbd
  [& body]
  (into [:kbd {:class (t/sx {:font-family (t/tok :font :mono)
                             :font-size (t/text :xs)
                             :background (t/color :surface-2)
                             :border (str "1px solid " (t/color :border))
                             :border-radius (t/radius :sm)
                             :padding "1px 5px" :color (t/color :muted)})}]
        body))

;; ════════════════════════════════════════════════════════════════════
;; progress — a determinate bar
;; ════════════════════════════════════════════════════════════════════
;;
;; (progress {:value 62 :max 100})                      the bar alone
;; (progress {:value 6200 :max 10000 :tone :danger      tinted, and captioned:
;;            :label "6 200 / 10 000 feuilles" :caption "62%" :h "14px"})
;; A caption row (label left, caption right) sits above the bar when given.

(defn progress
  [& args]
  (let [opts (opts-of args)
        value (get opts :value 0) mx (get opts :max 100)
        pct (if (> mx 0) (Integer/to_string (ec.core.numbers/round (* 100 (/ value mx)))) "0")
        tone (get opts :tone :accent)
        h (get opts :h (t/space :2))
        label (get opts :label) caption (get opts :caption)
        bar [:div {:role "progressbar" :aria-valuenow (str value) :aria-valuemin "0"
                   :aria-valuemax (str mx) :aria-label (or label caption "progress")
                   :class (t/sx {:width "100%" :height h
                                 :background (t/color :surface-2) :border-radius (t/radius :full)
                                 :overflow "hidden"})}
             [:div {:class (t/sx {:height "100%" :background (t/color tone)
                                  :transition "width 200ms ease"})
                    :style (str "width:" pct "%")}]]]
    (if (or label caption)
      (b/box {:dir :col :gap :1}
        (b/box {:dir :row :justify :between :align :baseline}
          [:span {:class (t/sx {:font-family (t/tok :font :mono) :font-size (t/text :xs) :color (t/color :muted)})} (or label "")]
          [:span {:class (t/sx {:font-family (t/tok :font :mono) :font-size (t/text :xs) :color (t/color tone)})} (or caption "")])
        bar)
      bar)))

;; ════════════════════════════════════════════════════════════════════
;; timeline — ordered stages, each with a state
;; ════════════════════════════════════════════════════════════════════
;;
;; (timeline {:stages [{:name "read" :status :done} {:name "embed" :status :running}
;;                     {:name "graph" :status :pending}]})
;; status ∈ :done :running :pending :failed :planned — each its own visual, so
;; "grey means nothing" is impossible.

(defn- stage-tone [status]
  (case status
    :done   (t/color :success)
    :running (t/color :accent)
    :failed (t/color :danger)
    :planned (t/color :border)
    (t/color :border)))

(defn timeline
  [& args]
  (let [opts (opts-of args)
        stages (get opts :stages [])]
    (b/box {:dir :col :gap :3 :role "list"}
      (map (fn [s]
             (let [status (get s :status :pending)
                   tone (stage-tone status)
                   dot (t/sx {:width (t/space :3) :height (t/space :3)
                              :border-radius (t/radius :full) :flex-shrink "0"
                              :background tone
                              :box-shadow (if (= status :running)
                                            (str "0 0 0 3px " (alpha :accent 0.2)) "none")})]
               (b/box {:dir :row :gap :3 :align :center :role "listitem"}
                 [:span {:class dot :aria-hidden "true"}]
                 [:span {:class (t/sx {:font-size (t/text :sm)
                                       :color (if (= status :pending) (t/color :muted) (t/color :text))
                                       :font-weight (if (= status :running) (t/weight :semibold) (t/weight :normal))})}
                  (part/text-of (get s :name))]
                 (when (= status :running)
                   [:span {:class (t/sx {:font-size (t/text :xs) :color (t/color :accent)})} "running…"])
                 (when (= status :failed)
                   [:span {:class (t/sx {:font-size (t/text :xs) :color (t/color :danger)})} "failed"])
                 (when (get s :note)
                   [:span {:class (t/sx {:font-size (t/text :xs) :color (t/color :muted)})} (get s :note)]))))
           stages))))

;; ════════════════════════════════════════════════════════════════════
;; events — a timeline of things that HAPPENED: who · when · what
;; ════════════════════════════════════════════════════════════════════
;;
;; (events {:items [{:key "t-12" :who "Rachid M." :role "conducteur"
;;                   :when "J1 · 9h15" :what "a démarré Impression 4 coul."
;;                   :tone :success :meta "kiosk:sm74"} …]})
;; Newest first is the caller's choice (items render in order). Each item is
;; keyed so a live append patches one row. `:tone` tints the rule; `:meta`
;; is the small print (a device, a transaction id). Empty → :empty note.

(defn events
  [& args]
  (let [opts (opts-of args)
        items (get opts :items [])
        empty-note (get opts :empty "Nothing has happened yet.")]
    (if (empty? items)
      (b/box {:pad :5 :align :center}
        [:span {:class (t/sx {:color (t/color :muted) :font-size (t/text :sm)})} empty-note])
      (b/box {:dir :col :gap :0 :role "list"}
        (map (fn [it]
               (let [tone (get it :tone :info)
                     rule (case tone :success (t/color :success) :danger (t/color :danger)
                                     :warning (t/color :warning) :muted (t/color :border) (t/color :accent))]
                 (b/box (merge {:dir :row :gap :3 :align :start :role "listitem" :pad [:3 :2]
                                :style {:border-left (str "3px solid " rule)
                                        :border-bottom (str "1px solid " (alpha :border 0.5))}}
                               (if (get it :key) {:key (str (get it :key))} {}))
                   [:span {:class (t/sx {:font-family (t/tok :font :mono) :font-size (t/text :xs)
                                         :color (t/color :muted) :flex-shrink "0" :min-width "6.5rem"})}
                    (get it :when "")]
                   (b/box {:dir :col :gap :1 :grow 1}
                     (b/box {:dir :row :gap :2 :align :baseline :wrap true}
                       [:span {:class (t/sx {:font-weight (t/weight :semibold) :font-size (t/text :sm) :color (t/color :text)})}
                        (get it :who "")]
                       (when (get it :role)
                         [:span {:class (t/sx {:font-size (t/text :xs) :color (t/color :muted)})} (get it :role)])
                       [:span {:class (t/sx {:font-size (t/text :sm) :color (t/color :text)})} (get it :what "")])
                     (when (get it :meta)
                       [:span {:class (t/sx {:font-family (t/tok :font :mono) :font-size (t/text :xs) :color (t/color :muted)})}
                        (get it :meta)])))))
             items)))))

;; ════════════════════════════════════════════════════════════════════
;; tabs — two shapes, one part: button tabs, or URL-addressed link tabs
;; ════════════════════════════════════════════════════════════════════
;;
;; (tabs {:active :documents
;;        :tabs [{:id :documents :label "Documents" :on-select [:navigate "…"]}
;;               {:id :entities  :label "Entities"  :on-select [:navigate "…"]}]})
;; Button tabs: rendered role=tablist, the active tab carries aria-selected.
;; Selection is an event term (navigate/assign), so the app decides what a tab
;; switch does. This is the ORIGINAL shape and stays byte-identical — a single
;; :href anywhere (or an empty list) flips the whole part to the other shape.
;;
;; (tabs {:active :audit :variant :underline
;;        :tabs [{:id :audit  :label "Audit"  :href "/q/12/audit"  :count 240}
;;               {:id :traces :label "Traces" :href "/q/12/traces" :count 18}]})
;; Link tabs: a <nav> of links. Links, not buttons, because the selection is a
;; LOCATION — shareable, bookmarkable, back-button-able, needing no session
;; state; the live client already intercepts an in-app <a href="/…"> as keyed
;; navigation. The selected link carries aria-current="page"; an unselected
;; link has NO aria-current (a tab that is not the page is not the page).
;; :variant :underline (default) keeps the button-tab look — a bottom border on
;; the selected one; :variant :pills is the segmented look — rounded full, the
;; selected one filled with :accent. An item without :href inside a link row
;; renders as a real, non-link <span> (aria-disabled): honest, not clickable.

;; a small muted count pill (a number or a string) after a tab's label
(defn- tab-count [c]
  [:span {:class (t/sx {:font-size (t/text :xs) :font-weight (t/weight :normal)
                        :color (t/color :muted) :background (t/color :surface-2)
                        :border-radius (t/radius :full) :padding "1px 6px"
                        :margin-left (t/len :2)})} c])

;; URL-addressed tabs: a <nav> of links, the selection in the URL not the session
(defn- tabs-links [opts active items]
  (let [pills? (= :pills (get opts :variant))
        nav-cls (if pills?
                  (t/sx {:display "flex" :gap (t/len :2) :flex-wrap "wrap"})
                  (t/sx {:display "flex" :gap (t/len :4)
                         :border-bottom (str "1px solid " (t/color :border))}))]
    [:nav {:aria-label (get opts :label "Sections") :class nav-cls}
     (map (fn [it]
            (let [id (get it :id)
                  sel (= id active)
                  href (get it :href)
                  cls (if pills?
                        (t/sx* {:base {:padding (str (t/len :2) " " (t/len :3))
                                       :border-radius (t/radius :full)
                                       :background (if sel (t/color :accent) (t/color :surface))
                                       :color (if sel (t/color :accent-fg) (t/color :muted))
                                       :border (str "1px solid "
                                                    (if sel (t/color :accent) (t/color :border)))
                                       :font-size (t/text :sm) :text-decoration "none"
                                       :display "inline-flex" :align-items "center" :white-space "nowrap"
                                       :font-weight (if sel (t/weight :semibold) (t/weight :normal))
                                       :cursor (if href "pointer" "default")}
                                :on {:hover {:color (if sel (t/color :accent-fg) (t/color :text))
                                             :text-decoration "none"}
                                     :focus-visible {:outline (str "2px solid " (t/color :accent))
                                                     :outline-offset "2px"}}})
                        (t/sx* {:base {:padding (str (t/len :3) " " (t/len :1))
                                       :border-bottom (str "2px solid "
                                                           (if sel (t/color :accent) "transparent"))
                                       :color (if sel (t/color :text) (t/color :muted))
                                       :font-size (t/text :sm) :text-decoration "none"
                                       :display "inline-flex" :align-items "center" :white-space "nowrap"
                                       :font-weight (if sel (t/weight :semibold) (t/weight :normal))
                                       :cursor (if href "pointer" "default")
                                       :margin-bottom "-1px"}
                                :on {:hover {:color (t/color :text) :text-decoration "none"}
                                     :focus-visible {:outline (str "2px solid " (t/color :accent))
                                                     :outline-offset "2px"}}}))
                  kids (cond-> [(get it :label)]
                         (get it :count) (conj (tab-count (get it :count))))]
              (if href
                (into [:a (cond-> {:key (part/text-of id) :href href :class cls}
                                  sel (assoc :aria-current "page"))] kids)
                (into [:span {:key (part/text-of id) :class cls :aria-disabled "true"}] kids))))
          items)]))

(defn tabs
  [& args]
  (let [opts (opts-of args)
        active (get opts :active)
        items (get opts :tabs [])]
    ;; an empty set renders the nav shape (an empty navigation is a nav with
    ;; nothing in it, never a nameless tablist); otherwise a single :href
    ;; anywhere flips the whole part to link tabs.
    (if (or (empty? items) (some (fn [it] (some? (get it :href))) items))
      (tabs-links opts active items)
      [:div {:role "tablist"
             :class (t/sx {:display "flex" :gap (t/len :4)
                           :border-bottom (str "1px solid " (t/color :border))})}
       (map (fn [it]
              (let [id (get it :id)
                    sel (= id active)
                    cls (t/sx* {:base {:padding (str (t/len :3) " " (t/len :1))
                                       :background "transparent" :border "none"
                                       :border-bottom (str "2px solid "
                                                           (if sel (t/color :accent) "transparent"))
                                       :color (if sel (t/color :text) (t/color :muted))
                                       :font-size (t/text :sm)
                                       :font-weight (if sel (t/weight :semibold) (t/weight :normal))
                                       :cursor "pointer" :margin-bottom "-1px"}
                                :on {:hover {:color (t/color :text)}
                                     :focus-visible {:outline (str "2px solid " (t/color :accent))
                                                     :outline-offset "2px"}}})]
                (into [:button (merge {:role "tab" :aria-selected (if sel "true" "false")
                                       :class cls}
                                      (let [ev (get it :on-select)] (if ev {:on-click ev} {})))]
                      [(get it :label)])))
            items)])))

;; ════════════════════════════════════════════════════════════════════
;; disclosure — a native <details> fold: zero JS, the browser owns the state
;; ════════════════════════════════════════════════════════════════════
;;
;; (disclosure {:summary "Détail du calcul" :hint "12 lignes"}
;;   [:p "…le contenu…"])
;; A <details>/<summary> pair — the platform's own disclosure widget, so open
;; and closed need no script, no client event, and survive a plain server
;; render. `:open` renders it already expanded; `:hint` is muted small print at
;; the right of the summary; the body is whatever you pass.
;;
;; The chevron turns when open with NO new styling machinery: `sx*` emits
;; `.cls:<pseudo>{…}`, and `:is(details[open]>summary>*)` is a pseudo-class
;; that takes a full selector — so "the chevron of an open fold" is expressible
;; as a state of the chevron itself. `display:flex` on the summary drops the
;; native marker; the chevron is the one affordance, and the summary's focus
;; ring carries keyboard state.

(defn disclosure
  [& args]
  (let [opts (opts-of args) body (body-of args)
        open (get opts :open false)
        hint (get opts :hint)
        head [[:span {:class (t/sx* {:base {:color (t/color :muted) :flex-shrink "0"
                                           :display "inline-block"
                                           :transition "transform 120ms ease"}
                                    :on {"is(details[open]>summary>*)" {:transform "rotate(90deg)"}}})
                      :aria-hidden "true"} "▸"]
              (get opts :summary "")]
        ;; the hint is APPENDED, never a nil placeholder: the live client turns
        ;; a nil child into an empty text node on patch, which shifts every
        ;; later child index in the path.
        head (if hint
               (conj head [:span {:class (t/sx {:margin-left "auto" :color (t/color :muted)
                                                :font-size (t/text :xs)
                                                :font-weight (t/weight :normal)})} hint])
               head)]
    [:details (cond-> {:class (t/sx {:border (str "1px solid " (t/color :border))
                                     :border-radius (t/radius :md)
                                     :background (t/color :surface)
                                     :padding (t/len :3)})}
                      open (assoc :open true))
     (into [:summary {:class (t/sx* {:base {:display "flex" :align-items "center"
                                            :gap (t/len :2) :cursor "pointer"
                                            :list-style "none" :font-size (t/text :sm)
                                            :font-weight (t/weight :semibold)
                                            :color (t/color :text)}
                                     :on {:focus-visible {:outline (str "2px solid " (t/color :accent))
                                                          :outline-offset "2px"}}})}]
           head)
     (into [:div {:class (t/sx {:margin-top (t/len :3) :font-size (t/text :sm)
                                :color (t/color :text)})}]
           body)]))

;; ════════════════════════════════════════════════════════════════════
;; facts — compact key → value pairs as a grid
;; ════════════════════════════════════════════════════════════════════
;;
;; (facts {:cols 2} [["Début" "22/09/2026"] ["Graine" [:code "1326"]]])
;; One fact per <div>: the label a <dt> (xs, uppercase, muted — the same voice
;; as a table header) above its <dd> (sm text). `:cols` is how many facts share
;; a row of the grid (default 1: a plain vertical list). A nil value renders an
;; em dash, so "no value" is visible rather than an empty gap.

(defn- pair-like? [x] (or (vector? x) (seq? x) (list? x)))

(defn facts
  [& args]
  (let [opts (opts-of args)
        cols (get opts :cols 1)
        rows (body-of args)
        rows (if (and (= 1 (count rows))
                      (pair-like? (first rows))
                      (pair-like? (first (first rows))))
               (first rows) rows)]
    [:dl {:class (t/sx {:display "grid" :margin "0"
                        :grid-template-columns (str "repeat(" cols ",minmax(0,1fr))")
                        :gap (str (t/len :4) " " (t/len :5))})}
     (map (fn [pair]
            [:div {:class (t/sx {:display "flex" :flex-direction "column"
                                 :gap (t/len :1)})}
             [:dt {:class (t/sx {:font-size (t/text :xs) :text-transform "uppercase"
                                 :letter-spacing "0.06em" :color (t/color :muted)
                                 :font-weight (t/weight :semibold)})} (first pair)]
             [:dd {:class (t/sx {:margin "0" :font-size (t/text :sm) :color (t/color :text)})}
              (if (nil? (second pair)) "—" (second pair))]])
          rows)]))

;; ════════════════════════════════════════════════════════════════════
;; table — a data table
;; ════════════════════════════════════════════════════════════════════
;;
;; Two shapes, one part:
;;
;;   (table {:columns ["Title" "Added"] :rows [["Art 1240" "28 Aug"] …]})
;;     rows are vectors of cells (strings or hiccup).
;;
;;   (table {:columns [{:key :name :label "Nom" :align "right" :render (fn [row] …)}]
;;           :rows [{:name "…"} …] :row-key (fn [row] key) :on-row (fn [row] event|nil)
;;           :sort {:col :name :dir :asc :on-sort (fn [key dir] event)}})
;;     rows are MAPS; a column reads (get row key) or its :render; rows are
;;     keyed so a live change patches one row, not the whole table; :on-row
;;     makes a row a gesture; :sort marks the sorted column and makes each
;;     header a button that fires (on-sort key next-dir).
;;
;; A view sorts/filters its rows itself (they are values) — the part only
;; RENDERS the state and names the gesture, so it stays pure.

(defn- col-map [c] (if (map? c) c {:label c}))
(defn- cell-of [row c i]
  (cond (some? (:render c)) ((:render c) row)
        (map? row) (let [v (get row (:key c))] (if (nil? v) "" (if (string? v) v (str v))))
        :else (nth row i "")))
(defn- th-of [c sort]
  (let [k (:key c)
        sorted? (and sort k (= k (:col sort)))
        dir (if sorted? (:dir sort) nil)
        next-dir (if (= dir :asc) :desc :asc)
        on-sort (:on-sort sort)
        base {:text-align (or (:align c) "left") :padding (t/len :2)
              :border-bottom (str "1px solid " (t/color :border))
              :color (if sorted? (t/color :text) (t/color :muted))
              :font-weight (t/weight :semibold) :font-size (t/text :xs)
              :text-transform "uppercase" :letter-spacing "0.06em"}
        label (str (:label c) (if sorted? (if (= dir :asc) " ▲" " ▼") ""))]
    (if (and on-sort k)
      [:th {:class (t/sx base) :aria-sort (if sorted? (if (= dir :asc) "ascending" "descending") "none")}
       [:button {:type "button"
                 :class (t/sx {:background "transparent" :border "none" :padding "0"
                               :font "inherit" :color "inherit" :cursor "pointer"
                               :text-transform "inherit" :letter-spacing "inherit"})
                 :on-click (on-sort k next-dir)}
        label]]
      [:th {:class (t/sx base)} label])))

(defn table
  [& args]
  (let [opts (opts-of args)
        cols (map col-map (get opts :columns []))
        rows (get opts :rows [])
        row-key (get opts :row-key)
        on-row (get opts :on-row)
        sort (get opts :sort)
        empty-note (get opts :empty "Nothing here yet.")]
    (if (empty? rows)
      (b/box {:pad :5 :align :center}
        [:span {:class (t/sx {:color (t/color :muted) :font-size (t/text :sm)})} empty-note])
      [:table {:class (t/sx {:width "100%" :border-collapse "collapse" :font-size (t/text :sm)})}
       [:thead (into [:tr] (map (fn [c] (th-of c sort)) cols))]
       (into [:tbody]
             (map (fn [row]
                    (let [ev (if on-row (on-row row) nil)
                          k (if row-key (row-key row) nil)]
                      (into [:tr (merge (if k {:key (str k)} {})
                                        {:class (t/sx* {:base {:transition "background 120ms ease"}
                                                        :on {:hover {:background (t/color :surface-2)}}})}
                                        (if ev {:on-click ev :style "cursor:pointer"} {}))]
                            (map-indexed
                              (fn [i c]
                                ;; the divider sits on every cell but the last row's:
                                ;; `:is(tr:last-child>*)` is a pseudo-class, so sx* says it
                                ;; without a descendant selector — a table in a card ends
                                ;; on the card's edge, not on a stray rule.
                                [:td {:class (t/sx* {:base {:padding (t/len :2)
                                                            :text-align (or (:align c) "left")
                                                            :vertical-align "middle"
                                                            :border-bottom (str "1px solid " (alpha :border 0.5))
                                                            :color (t/color :text)}
                                                     :on {"is(tr:last-child>*)" {:border-bottom "none"}}})}
                                 (cell-of row c i)])
                              cols))))
                  rows))])))

;; ════════════════════════════════════════════════════════════════════
;; dialog — a modal, Esc-dismissable, focus-scrimmed
;; ════════════════════════════════════════════════════════════════════
;;
;; (dialog {:id "confirm-revoke" :title "Revoke access?" :open false}
;;   body… )
;; Open/close is data-*-driven so it needs no server round-trip: any element
;; with data-open="ID" opens it, the scrim + Esc close it. Buttons inside carry
;; real event terms for the actual action.

(defn dialog
  [& args]
  (let [opts (opts-of args) body (body-of args)
        id (get opts :id "dialog")
        title (get opts :title)
        open (get opts :open false)]
    [:div {:class (t/sx {:position "fixed" :inset "0" :z-index "50"
                         :align-items "center" :justify-content "center"
                         :background (alpha :text 0.4)})
           ;; display is inline so open/close is a cheap data-driven toggle the
           ;; client flips without a re-render (and is trivially testable).
           :style (str "display:" (if open "flex" "none"))
           :data-dialog id :role "dialog" :aria-modal "true"
           :aria-label (or title "dialog")}
     (apply b/box {:dir :col :gap :4 :bg :surface :radius :lg :pad :6
                   :shadow :lg
                   :style {:max-width "28rem" :width "90%"
                           :max-height "85vh" :overflow "auto"}}
       (concat
         (if title [(ui/heading 3 title)] [])
         body))]))

;; ════════════════════════════════════════════════════════════════════
;; drawer — a side/bottom panel (mobile nav lives here)
;; ════════════════════════════════════════════════════════════════════

(defn drawer
  "A side (or bottom) panel over the page: ONE full-viewport layer carrying a
   scrim and the panel.

   `opts` = {:id :label :open :side :on-close} — and `:on-close` is the whole
   contract:
   GIVEN, the layer is a real dialog (a ✕ in the panel's corner, a click on the
   scrim, and Escape all fire that event); OMITTED, it is a static panel, exactly
   as before. The caller supplies the event, this primitive supplies every way to
   fire it — that division is why the kiosk's bottom sheet no longer hand-rolls a
   ✕.

   Forgetting `:on-close` used to be a TRAP rather than a choice: a full-viewport
   layer at z-index 40 swallows the page's pointer events, so a drawer with no
   close left the crosshair dead — no sidebar, no bell, no Escape (FUP-035).

   The scrim is its OWN element (a sibling of the panel, not its parent), so a
   click on the panel cannot reach it: the client's delegation walks UP from the
   event target, and the panel is not below the scrim. No stop-propagation trick
   is needed, and none is used."
  [& args]
  (let [opts (opts-of args) body (body-of args)
        id (get opts :id "drawer")
        open (get opts :open false)
        side (get opts :side :right)
        close (get opts :on-close)]
    [:div (cond-> {:class (t/sx {:position "fixed" :inset "0" :z-index "40"})
                   :style (str "display:" (if open "block" "none"))
                   :data-drawer id
                   :role "dialog"
                   ;; what is announced when the dialog opens. The id is a name,
                   ;; not a description, so a caller should pass :label.
                   :aria-label (str (or (get opts :label) id))
                   :aria-modal (if close "true" "false")}
            close (assoc :on-keydown.escape close))
     ;; the scrim — click to close (when the caller gave us a way)
     (into [:div (cond-> {:class (t/sx {:position "absolute" :inset "0"
                                        :background (alpha :text 0.35)})
                          :aria-hidden "true"}
                   close (assoc :on-click close))])
     (apply b/box {:dir :col :gap :3 :bg :surface :pad :5
                   :style (merge {:position "absolute" :top "0" :height "100%"
                                  :width "80%" :max-width "20rem" :overflow "auto"}
                                 (case side
                                   :left {:left "0"}
                                   :bottom {:bottom "0" :left "0" :width "100%" :height "auto" :max-height "80%"}
                                   {:right "0"}))}
       (when close
         [:div {:class (t/sx {:position "absolute" :top "0" :right "0"
                              :padding (t/space :2)})}
          (ui/button {:variant :ghost :size :sm
                      :aria-label "Fermer"
                      :data-testid (str "close-" id)
                      :on-keydown.escape close
                      :on-click close} "✕")])
       body)]))

;; ════════════════════════════════════════════════════════════════════
;; toast — a transient message, optional Undo
;; ════════════════════════════════════════════════════════════════════
;;
;; (toast {:tone :success :message "Saved." :action {:label "Undo" :on-click […]}})
;; aria-live=polite so it is announced; tone tints the left rule.

(defn toast
  [& args]
  (let [opts (opts-of args)
        tone (get opts :tone :info)
        rule (case tone :success (t/color :success) :danger (t/color :danger)
                        :warning (t/color :warning) (t/color :accent))
        action (get opts :action)]
    (b/box {:dir :row :gap :3 :align :center :bg :surface :pad [:3 :4]
            :radius :md :shadow :md
            :style {:border-left (str "3px solid " rule) :min-width "16rem"}
            :role "status" :aria-live "polite"}
      [:span {:class (t/sx {:font-size (t/text :sm) :color (t/color :text) :flex-grow "1"})}
       (get opts :message "")]
      (when action
        (into [:button (merge {:class (t/sx {:background "transparent" :border "none"
                                             :color (t/color :accent) :cursor "pointer"
                                             :font-size (t/text :sm) :font-weight (t/weight :semibold)})}
                              (let [ev (get action :on-click)] (if ev {:on-click ev} {})))]
              [(get action :label "Undo")])))))

;; ════════════════════════════════════════════════════════════════════
;; empty / error — the reachable non-happy states
;; ════════════════════════════════════════════════════════════════════

(defn empty-state
  [& args]
  (let [opts (opts-of args)]
    (b/box {:dir :col :gap :3 :align :center :pad :7}
      (when (get opts :icon) [:div {:aria-hidden "true"} (get opts :icon)])
      [:span {:class (t/sx {:font-weight (t/weight :semibold) :color (t/color :text)})}
       (get opts :title "Nothing here yet")]
      (when (get opts :body)
        [:span {:class (t/sx {:font-size (t/text :sm) :color (t/color :muted)
                              :text-align "center"})}
         (get opts :body)])
      (when (get opts :action) (get opts :action)))))

(defn error-state
  [& args]
  (let [opts (opts-of args)]
    (b/box {:dir :col :gap :3 :align :center :pad :7
            :style {:border-left (str "3px solid " (t/color :danger))}}
      [:span {:class (t/sx {:font-weight (t/weight :semibold) :color (t/color :danger)})}
       (get opts :title "Something went wrong")]
      (when (get opts :body)
        [:span {:class (t/sx {:font-size (t/text :sm) :color (t/color :muted)})}
         (get opts :body)])
      (when (get opts :action) (get opts :action)))))

;; Portable workspaces use the same declared kinds, facts and paints as the kit.
(require 'ui.components.controls) ; declare the parent looks before extending them below

(defn element [kind & args] (apply part/part kind args))
(defn badge [& args] (apply ui/styled-badge args))
(defn divider [& args] (apply ui/styled-divider args))
(defn button [& args] (apply ui/styled-button args))
(defn editable [opts] (edit/editable opts))

;; ── kinds every family uses: a key, a sign, a surface over everything ──

(look/deflook :kbd "A key to press." :tag :kbd
  {:type :data :ink :text-3 :pad [0 1.5] :radius :control :line :subtle :surface :sunken
   :css "font-size:11px;line-height:18px;min-width:18px;display:inline-grid;place-items:center;font-family:inherit"
   ;; a key is no hint to a finger
   [:touch] {:css "display:none"}})

;; ── a modal surface ─────────────────────────────────────────────────

(look/deflook :dialog "A surface over everything, on the platform's own dialog." :tag :dialog
  {:surface :overlay :line :normal :radius :surface :depth 3 :pad 0 :ink :text
   :css "max-width:min(calc(var(--u)*160),calc(100vw - var(--u)*8));width:100%;max-height:min(70vh,calc(var(--u)*130));overflow:hidden;color:inherit;margin:12vh auto auto"
   [:sub "::backdrop"] {:css "background:rgb(0 0 0 / .5);backdrop-filter:blur(3px)"}
   [:sub "[open]"] {:css "animation:loom-rise var(--m-fast) var(--m-ease)"}})

(look/deflook :glyph "A small drawn sign." :tag :span
  {:ink :text-3 :css "display:inline-grid;place-items:center;width:1.25em;height:1.25em;flex:none"})

(def icons
  {:search "⌕" :grip "⠿" :more "⋯" :plus "+" :check "✓" :x "×" :up "↑" :down "↓" :both "↕" :prev "‹" :next "›" :run "↵"})

(def drawn
  ;; drawn, so they do not depend on which glyphs a face has
  {:search [:svg {:viewBox "0 0 16 16" :width "15" :height "15" :aria-hidden "true"}
            [:circle {:cx "7" :cy "7" :r "4.5" :fill "none" :stroke "currentColor" :stroke-width "1.6"}]
            [:path {:d "M10.4 10.4 14 14" :stroke "currentColor" :stroke-width "1.6" :stroke-linecap "round"}]]
   :grip [:svg {:viewBox "0 0 16 16" :width "16" :height "16" :aria-hidden "true"}
          [:g {:fill "currentColor"}
           [:circle {:cx "6" :cy "4" :r "1.3"}] [:circle {:cx "10" :cy "4" :r "1.3"}]
           [:circle {:cx "6" :cy "8" :r "1.3"}] [:circle {:cx "10" :cy "8" :r "1.3"}]
           [:circle {:cx "6" :cy "12" :r "1.3"}] [:circle {:cx "10" :cy "12" :r "1.3"}]]]})

(defn glyph "A small drawn sign: a key of `icons`, drawn where `drawn` has it." [k] (part/part :glyph {:aria-hidden "true"} (get drawn k (get icons k ""))))

(defn hints
  "A row of key hints: [[\"J\" \"K\" \"move\"] [\"Esc\" \"close\"]]."
  [rows]
  (part/part :motif-hints {:aria-hidden "true"}
    (map (fn [r]
           (part/part :motif-hint
             (map (fn [k] (part/part :kbd k)) (butlast r))
             [:span (last r)]))
         rows)))

(look/deflook :motif-hints "Which keys do what, said quietly." :tag :span
  {:flow :wrap :gap :tight :align :center :type :small :ink :text-3
   [:touch] {:css "display:none"}})
(look/deflook :motif-hint "One key, or a few, and what they do." :tag :span
  {:flow :inline :gap 1 :align :center})

(def element-kinds
  "The UI look for an unadorned portable Hiccup element. An explicit part owns its look."
  {:h1 :display :h2 :title :h3 :heading :p :prose :pre :source-block :code :code
   :button :button :badge :badge :input :text-entry :textarea :source-field
   :dialog :dialog :hr :divider})

(look/deflook :workspace {:flow :stack :gap :tight :pad :tight :surface :base :grow 1
                          :css "min-height:100vh;box-sizing:border-box"})
(look/deflook :workspace-pane :is :panel :tag :section {:grow 1 :css "min-width:0"})
(look/deflook :split-panes {:flow :stack :gap :related :grow 1 [:screen 720] {:flow :row}})
(look/deflook :scroll-pane :is :scroll {:flow :stack :gap :tight :grow 1 :css "overflow:auto;min-height:0"})
(look/deflook :document-paragraph :is :prose :tag :div {})
(look/deflook :document-quote :is :prose :tag :blockquote {:surface :sunken :pad :tight :radius :control})
(look/deflook :shell-strip :is :cluster {:material :pill-glass :surface :surface :line :subtle :radius :control :pad :tight :gap :tight})
(look/deflook :shell-panel :is :panel {:material :frosted-glass :flow :stack :gap :related :pad :related})
(look/deflook :shell-action :is :button :tag :button
  {:pad [0.5 1.5] :type :small [:on :active] {:surface :selected :ink :accent}})

(def editor-roles
  "UI tokens for the marks inside an editable text control."
  {:caret [:inks :accent] :caret-text [:surfaces :base]
   :selection [:surfaces :selected] :placeholder [:inks :text-3]
   :gutter [:inks :text-3] :active-gutter [:inks :accent]
   :active-line [:surfaces :inset] :separator [:lines :subtle]
   :match-fill [:surfaces :selected] :match-line [:lines :accent]
   :scroll-thumb [:inks :text-3]})

(look/deflook :text-entry :is :input :tag :input
  {:css (str "caret-color:var(--i-" (name (second (:caret editor-roles))) ")")
   [:sub "::selection"] {:surface (second (:selection editor-roles))}
   [:sub "::placeholder"] {:ink (second (:placeholder editor-roles))}})
(look/deflook :expression-field :is :text-entry :tag :input {:grow 1 :css "min-width:0"})
(look/deflook :source-field :is :text-entry :tag :textarea {:grow 1 :type :data :pad :related :css "width:100%;min-height:9rem;resize:none"})
(look/deflook :source-block :tag :pre {:type :data :surface :sunken :pad :tight})
(look/deflook :fold-toggle :is :button :tag :button {:pad 0 :ink :text-3})
(look/deflook :check-label :is :button :tag :button :role "checkbox"
  {:paint :own :type :body :justify :start [:on :checked] {:ink :text-2}})

(look/deflook :document-title :is :title :tag :h2 {:grow 1})
(look/deflook :document-heading :is :heading :tag :h3 {:grow 1})
(look/deflook :document-subheading :is :prose :tag :p {:grow 1})

(defn heading-text [level text]
  (element (case level 1 :document-title 2 :document-heading :document-subheading) text))

(defn toolbar-action [opts label]
  (button (assoc (dissoc opts :primary?) :tone (if (:primary? opts) :accent :neutral)
                 :weight (if (:primary? opts) :solid :plain)) label))

(defn task-action [opts label]
  (button (assoc (dissoc opts :done?) :tone (if (:done? opts) :success :warning)) label))

(defn unsaved-mark []
  (badge {:aria-label "Unsaved changes" :tone :warning} "*"))

(defn check [opts]
  (let [checked? (boolean (:checked? opts))]
    (element :check-label
      (assoc (dissoc opts :checked? :label) :type "button" :aria-label (:label opts)
             :facts {:checked checked?} :paint [(if checked? :success :neutral) :plain])
      (str (if checked? "[x] " "[ ] ") (:label opts)))))

(defn fold-toggle [opts]
  (element :fold-toggle (assoc (dissoc opts :open?) :facts {:expanded (boolean (:open? opts))}
                               :type "button" :aria-label (if (:open? opts) "Collapse" "Expand"))
           (if (:open? opts) "▾" "▸")))

(defn meter [opts]
  (let [caption (get opts :caption "")
        node (ui/bar {:value (max 0 (get opts :value 0)) :max (max 1 (get opts :max 100))
                       :tone (get opts :tone :accent) :shown caption :label (or (:label opts) caption)})]
    (assoc node 1 (merge (second node) (select-keys opts [:key])))))

(defn segmented [opts]
  (into (element :tabs {:aria-label (name (or (:key opts) :choices))})
        (mapv (fn [[v label]]
                (element :tab {:type "button" :key (keyword (str (name (or (:key opts) :seg)) "-" (name v)))
                               :facts {:selected (= v (:value opts))}
                               :on-click (when-let [pick (:on-pick opts)] (pick v))}
                         label))
              (:options opts))))

(defn code-block [opts code]
  (element :card
    (element :spread
      (badge {:tone :neutral} (get opts :lang "text"))
      (when (:on-run opts)
        (button {:key (get opts :run-key :run-code) :tone :accent :weight :solid :on-click (:on-run opts)}
                "Eval Live")))
    (element :source-block code)
    (when-let [result (:result opts)]
      (element :inline (badge {:tone (if (:ok result) :success :danger)} (if (:ok result) "=>" "ERR"))
                       (element :code (str (:text result)))))))

;; Source text and its preview share the same typographic roles.
(look/deflook :source-code :is :code {:surface :sunken :ink :text})
(look/deflook :source-delimiter :is :source-code {:ink :text-3})
(look/deflook :source-meta :is :code {:ink :text-3})
(look/deflook :source-quote :is :prose {:line-l :strong})

(defn source-line-kind [{:keys [role level]}]
  (case role
    :heading (if (= level 1) :title :heading)
    :src :source-code
    :src-delim :source-delimiter
    :quote :source-quote
    :quote-delim :source-meta
    :drawer :source-meta
    :meta :source-meta
    :table :code
    :prose))
