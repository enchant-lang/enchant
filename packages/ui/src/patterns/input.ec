; ui/patterns/input.bl — motifs for saying things: what a person types or picks.
;
; One namespace per family of motifs (entry, command, browse, time), not one
; per motif. This family holds quick add, the date, the token and the token
; field; edit in place, mentions and guided steps join it.
;
; ── Quick add: say the whole thing in one line, see it understood ──────
;
;   Fix login !80 @grace ^fri
;
; becomes a name ("Fix login") and parameters (priority 80, owner Grace
; Hopper, due Friday), each shown as a token (ui.style.tokens, its lead
; drawn from what it holds: a face, a day, a level) the moment it is understood, or
; refused in words when it is not ("No one called “zed”"). Tab completes a
; half-typed name; a chip's × takes its words back out; Enter sends.
;
; The motif knows nothing of domains. It is given SIGILS:
;
;   [{:sigil "@" :param :who :label "Owner" :kind :choice :lead :person :options [[k label] …]}
;    {:sigil "!" :param :priority :label "Priority" :kind :number :range [0 100]}
;    {:sigil "^" :param :due :label "Due" :kind :date}]
;
; and `parse` turns text into {:name :params :chips :suggest :refused}.
; ui.internal.projection derives the sigils from what a creating intent's parameters
; mean, and parses again on the server when the line is sent, so what is
; created is what the final text says, never a preview that lagged behind.

(ns ui.patterns.input
  (:require [ui.style :as look]
            [ui.catalog :as part]
            [ui.components.controls :as controls]
            [ui.patterns :as motif]
            [ui.patterns.input.read :as read]
            [ui.patterns.forms.edit :as edit]))

(def ^:private motif-kinds motif/keyed)

;; ── a day on a month, tokens ────────────────────────────────────────

;; ── a date, on a month ──────────────────────────────────────────────

(look/deflook :date "A day, chosen on a month." {:css "position:relative;display:inline-block"})
(look/deflook :month :is :popup
  {:flow :none :gap :related :pad 3 :css "width:max-content" [:in :date :open] {:flow :stack}})
(look/deflook :month-head {:flow :row :align :center :justify :between :gap :related})
(look/deflook :days "A month, a week to a row." :role "grid"
  {:css "display:grid;grid-template-columns:repeat(7,calc(var(--u)*9));gap:2px;outline:none"
   [:touch] {:css "grid-template-columns:repeat(7,calc(var(--u)*11))"}})
(look/deflook :weekday :tag :span {:type :small :ink :text-3 :css "text-align:center;font-size:11px;padding-bottom:var(--u)"})
(look/deflook :day "One day." :is :pressable :tag :button :role "gridcell"
  {:h 9 :radius :control :type :body :ink :text-2 :css "background:none;border:0;font:inherit;font-variant-numeric:tabular-nums;padding:0;position:relative"
   [:touch] {:h 11}
   [:sub "[data-today]"] {:ink :text :css "font-weight:600"}
   [:sub "[data-today]::after"] {:css "content:'';position:absolute;left:50%;bottom:4px;width:4px;height:4px;border-radius:50%;background:var(--i-accent);transform:translateX(-50%)"}
   [:on :cursor] {:surface :hover :ink :text :css "outline:2px solid var(--i-accent);outline-offset:-2px"}
   [:on :selected] {:tone [:accent :solid] :css "background:var(--bg);color:var(--fg)"}
   [:on :disabled] {:fade true}})

;; ── many, chosen, and shown as tokens ───────────────────────────────

(look/deflook :tokens "Several chosen, each removable." {:css "position:relative;display:block;max-width:100%"})
(look/deflook :token-box
  {:flow :wrap :gap 1 :align :center :pad [1 1.5] :min-h 9 :surface :field :line :normal :radius :control
   :css "cursor:text"
   [:on :within] {:ring true}
   [:sub " input"] {:css "flex:1;min-width:calc(var(--u)*24);background:none;border:0;outline:none!important;box-shadow:none!important;color:inherit;font:inherit;padding:calc(var(--u)*1)"}})
(look/deflook :token "One chosen thing: what it is, what it says, and its ×." :tag :span
  {:flow :inline :gap 1 :align :center :pad [0.5 0.5 0.5 2] :radius :pill :surface :raised :line :subtle :type :small :ink :text
   :css "white-space:nowrap;animation:loom-pop var(--m-fast) var(--m-ease);max-width:100%;min-width:0"
   [:sub " [data-what]"] {:css "color:var(--i-text-3)"}
   [:sub " [data-says]"] {:css "overflow:hidden;text-overflow:ellipsis;min-width:0"}
   ;; a lead makes the start of the pill: the padding moves inside it
   [:sub ":has(>[data-part=token-lead])"] {:css "padding-left:calc(var(--u)*0.5)"}
   [:sub "[data-refused]"] {:css "border-color:var(--p-danger-plain-fg);color:var(--p-danger-plain-fg)"}
   [:sub "[data-refused] [data-what]"] {:css "color:inherit"}
   [:sub "[data-typing]"] {:css "opacity:.62;border-style:dashed;animation:none"}})
(look/deflook :token-lead "What kind of thing a token holds, drawn: a face, a day, a level, a sign." :tag :span
  {:w 5 :h 5 :radius :pill :ink :text-2
   :css "display:inline-grid;place-items:center;flex:none;font-size:9.5px;font-weight:600;letter-spacing:.02em;line-height:1"
   [:sub "[data-lead=person]"] {:surface :sunken :line :subtle}
   [:sub "[data-lead=sign]"] {:css "color:var(--i-accent);font-family:var(--f-data);font-size:12px;width:auto;padding:0 0 0 calc(var(--u)*1.5)"}
   [:sub " [data-level]"] {:css "display:block;width:14px;height:5px;border-radius:3px;background:linear-gradient(90deg,var(--i-accent) calc(var(--pct)*1%),var(--l-subtle) 0)"}})
(look/deflook :token-x :is :pressable :tag :button
  {:w 5 :h 5 :radius :pill :ink :text-3 :css "display:grid;place-items:center;background:none;border:0;padding:0;font-size:13px;line-height:1"
   [:on :hover] {:ink :text}})
(look/deflook :token-none "Said when typing narrows the choices to none." {:pad [4 3] :type :body :ink :text-3})
(look/deflook :token-list :is :popup :role "listbox" {:flow :none [:in :tokens :open] {:flow :stack}})

(defn lead
  "A token's lead, drawn from what it holds (ui.patterns.input.read/lead)."
  [l]
  (read/lead part/part l))

;; ── date picker ─────────────────────────────────────────────────────

(def days-from-civil read/days-from-civil)
(def civil-from-days read/civil-from-days)
(def pad2 read/pad2)
(def iso read/iso)
(def parse-iso read/parse-iso)
(def month-names read/month-names)
(defn- days-in [y m] (- (days-from-civil (if (= m 12) (+ y 1) y) (if (= m 12) 1 (+ m 1)) 1) (days-from-civil y m 1)))
(defn- weekday [days] (mod (+ days 3) 7)) ; Monday 0
(def shown-date read/shown-date)
(defn today [] (civil-from-days (quot (ec.core.time/system-time :millisecond) 86400000)))

(part/defpart date
  "A day, chosen on a month. Arrows move by day and week, Home and End to the week's ends, Page Up and Down by month; Enter chooses. Today is marked; days outside the range cannot be chosen."
  {:kind :date :family "Entry"
   :fold [[:layer] [:cursor :grid 7] [:marks]]
   :sample [{:label "Due" :value "2026-12-03" :month "2026-12"}]
   :try (fn [locals]
          (let [t (today)
                v (get locals :try/date (iso [(nth t 0) (nth t 1) (min 28 (+ 4 (nth t 2)))]))]
            (part/part :inline {:style "gap:var(--g-related);flex-wrap:wrap"}
              (date {:id "date-try" :label "Respond by" :value v :month (get locals :try/month (subs v 0 7))
                     :min (iso t)
                     :on-pick (fn [d] [[:assign :try/date d] [:assign :try/month (subs d 0 7)]])
                     :on-month (fn [ym] [:assign :try/month ym])})
              (part/part :hint (str "Chosen: " (shown-date (parse-iso v)))))))}
  [opts]
  (let [v (parse-iso (get opts :value))
        ym (parse-iso (str (get opts :month (if (some? v) (subs (iso v) 0 7) (subs (iso (today)) 0 7))) "-01"))
        y (nth ym 0) m (nth ym 1)
        start (days-from-civil y m 1)
        lead (weekday start)
        n (days-in y m)
        t (today)
        lo (if (some? (:min opts)) (apply days-from-civil (parse-iso (:min opts))) nil)
        hi (if (some? (:max opts)) (apply days-from-civil (parse-iso (:max opts))) nil)
        prev (if (= m 1) [(- y 1) 12] [y (- m 1)])
        next (if (= m 12) [(+ y 1) 1] [y (+ m 1)])
        ym-str (fn [p] (str (nth p 0) "-" (pad2 (nth p 1))))]
    (part/part :date (merge {:fold [[:layer] [:cursor :grid 7] [:marks]]} (if (some? (:id opts)) {:id (:id opts)} {}))
      (controls/styled-button {:weight :soft :data-trigger "" :aria-haspopup "dialog"
                   :aria-label (str (get opts :label "Date") ": " (if (some? v) (shown-date v) "none"))}
        [:span (if (some? v) (shown-date v) (get opts :placeholder "Choose a day"))] (part/part :caret {:aria-hidden "true"} "▾"))
      (part/part :month {:role "dialog" :aria-label (str (get opts :label "Date") ", " (nth month-names (- m 1)) " " y)}
        (part/part :month-head
          (controls/styled-button {:size :sm :weight :plain :data-page "prev" :aria-label "Previous month"
                       :on-click (motif/call (:on-month opts) (ym-str prev))} (get motif/icons :prev))
          (part/part :label {:as :span :aria-live "polite"} (str (nth month-names (- m 1)) " " y))
          (controls/styled-button {:size :sm :weight :plain :data-page "next" :aria-label "Next month"
                       :on-click (motif/call (:on-month opts) (ym-str next))} (get motif/icons :next)))
        (part/part :days {:aria-label (str (nth month-names (- m 1)) " " y) :tabindex "0"}
          (map (fn [w] (part/part :weekday {:aria-hidden "true"} w)) ["Mo" "Tu" "We" "Th" "Fr" "Sa" "Su"])
          (if (> lead 0) [:span {:style (str "grid-column:span " lead) :aria-hidden "true"}] nil)
          (map (fn [d]
                 (let [days (+ start (- d 1))
                       ymd [y m d]
                       off (or (and (some? lo) (< days lo)) (and (some? hi) (> days hi)))
                       chosen (= ymd v)]
                   (part/part :day (merge {:type "button" :tabindex "-1" :data-item (iso ymd) :data-dow (str (weekday days))
                                           :aria-label (shown-date ymd)
                                           :facts {:selected chosen :disabled off}}
                                          (if (= ymd t) {:data-today "" :aria-current "date"} {})
                                          (if off {:aria-disabled "true"} {:on-click (motif/call (:on-pick opts) (iso ymd))}))
                     (str d))))
               (range 1 (inc n))))))))

;; ── one token, and a field of them ──────────────────────────────────

(part/defpart token
  "One chosen thing: a lead that draws what it is (a face, a day, a level), what it is called, what it says, and its × when it can be taken out."
  {:kind :token :family "Entry"
   :sample [{:says "Grace Hopper" :what "Owner" :lead [:person "Grace Hopper"]}]
   :try (fn [locals]
          (let [gone (set (motif/split-keys (get locals :try/gone "")))
                all [["who" {:says "Grace Hopper" :what "Owner" :lead [:person "Grace Hopper"]}]
                     ["due" {:says "Tomorrow" :what "Due" :lead [:day]}]
                     ["pri" {:says "85" :what "Priority" :lead [:level 85]}]
                     ["zed" {:says "No owner called “zed”" :state :refused :lead [:sign "@"]}]]]
            (part/part :group
              (part/part :quick-add-chips
                (map (fn [kt] (token (assoc (nth kt 1) :key (nth kt 0)
                                            :on-remove [:assign :try/gone (motif/join-keys (conj (vec gone) (nth kt 0)))])))
                     (filter (fn [kt] (not (contains? gone (nth kt 0)))) all)))
              (if (empty? gone)
                (part/part :hint "Each lead draws what the token holds: a face, a day, a level, the sign typed. Take one out with its ×.")
                (controls/styled-button {:weight :soft :size :sm :on-click [:assign :try/gone ""]} "Put them back")))))}
  [opts]
  (read/token part/part opts))

(part/defpart tokens
  "Several chosen from many. Type to narrow; Enter adds the one under the cursor; Backspace in an empty field removes the last; each token has its own ×."
  {:kind :tokens :family "Entry"
   :fold [[:layer] [:cursor] [:filter] [:marks :many]]
   :sample [{:label "Labels" :value ["bug"] :options [["bug" "Bug"] ["ux" "Experience"]]}]
   :try (fn [locals]
          (let [chosen (let [c (motif/split-keys (get locals :try/tags "pay,eu"))] c)
                opts [["pay" "Payments"] ["eu" "EU customers"] ["mob" "Mobile"] ["web" "Web"] ["sec" "Security"]
                      ["perf" "Performance"] ["data" "Data loss"] ["a11y" "Accessibility"] ["i18n" "Translation"]]]
            (tokens {:id "tokens-try" :label "Affected areas" :value chosen :options opts
                     :on-toggle (fn [k] [:assign :try/tags (motif/join-keys (motif/toggle chosen k))])})))}
  [opts]
  (let [chosen (get opts :value [])
        options (get opts :options [])
        on (fn [k] (some (fn [x] (= x k)) chosen))
        list-id (str (get opts :id "tokens") "-list")
        label-of (fn [k] (or (some (fn [o] (if (= (nth o 0) k) (nth o 1) nil)) options) k))]
    (part/part :tokens (merge {:fold [[:layer] [:cursor] [:filter] [:marks :many]] :data-keep-open ""}
                              (if (some? (:id opts)) {:id (:id opts)} {}))
      (part/part :token-box
        (map (fn [k] (token {:key k :says (label-of k) :on-remove (motif/call (:on-toggle opts) k)
                             :x-attrs {:data-remove ""}}))
             chosen)
        [:input {:type "text" :data-filter "" :data-trigger "" :role "combobox" :aria-expanded "false" :aria-controls list-id
                 :aria-autocomplete "list" :aria-label (get opts :label "") :autocomplete "off"
                 :placeholder (if (empty? chosen) (get opts :placeholder "Add…") "")}])
      (part/part :token-list {:id list-id :aria-label (get opts :label "") :aria-multiselectable "true"}
        (map (fn [o]
               (part/part :option {:data-item (motif/text-of (nth o 0)) :facts {:selected (= true (on (nth o 0)))}
                                   :on-click (motif/call (:on-toggle opts) (nth o 0))}
                 [:span {:data-label ""} (nth o 1)]
                 (if (on (nth o 0)) (part/part :glyph {:aria-hidden "true" :style "margin-left:auto;color:var(--i-accent)"} (get motif/icons :check)) nil)))
             options)
        (part/part :token-none {:data-none "" :hidden true}
          (if (some? (:on-new opts)) "Not used yet: Enter adds it." "No label matches.")))
      ;; a new word leaves the page on the commit input as "+word" (fold.js)
      (if (some? (:on-new opts)) (update (motif/commit-input (:on-new opts)) 1 assoc :data-new "") nil))))


;; ── words ───────────────────────────────────────────────────────────

(defn- lower [s] (String/downcase (str s)))

;; The reader is pure and lives in ui.patterns.input.read, so the page can run
;; it too (compiled); these are its names here.
(def handle read/handle)
(def day-of read/day-of)
(def completions read/completions)
(def parse read/parse)
(def without read/without)

;; ── kinds ───────────────────────────────────────────────────────────

(look/deflook :quick-add "A whole thing said in one line, understood as it is typed."
  {:flow :stack :gap :tight :pad [3 4] :css "position:relative;min-width:0"})
(look/deflook :quick-add-line
  {:flow :row :gap :tight :align :center :pad [0.5 0.5 0.5 3] :min-h 10 :surface :field :line :normal :radius :control
   :motion ["border-color" "box-shadow"]
   [:on :within] {:ring true}
   [:sub " input"] {:css "flex:1;min-width:0;background:none;border:0;outline:none!important;box-shadow:none!important;color:inherit;font:inherit;padding:calc(var(--u)*1.5) 0"}
   [:touch] {:min-h 11}})
(look/deflook :quick-add-chips "What the line says so far, as the tokens it will become."
  {:flow :wrap :gap 1 :align :center :css "min-height:calc(var(--u)*6)"
   ;; the name is what the thing is called: it reads as text, not as a pill
   [:sub " [data-name]"] {:css "font-weight:600;padding-right:calc(var(--u)*1)"}})
(look/deflook :quick-add-suggestions "What the word being typed could become." :role "listbox"
  {:flow :wrap :gap 1 :align :center})
(look/deflook :quick-add-suggestion :is :pressable :tag :button :role "option"
  {:flow :inline :align :center :gap 1 :pad [0.5 2] :radius :pill :type :small :ink :text-2 :line :subtle
   :css "background:none;white-space:nowrap"
   [:sub "[data-cursor]"] {:surface :selected :ink :text}
   [:sub ":first-child::after"] {:css "content:'⇥';opacity:.5;font-size:.9em"}})

;; ── the part ────────────────────────────────────────────────────────

(defn page-reads?
  "Whether the page host can run the reader (ui.internal.live built it for this page)."
  []
  (= true (persistent_term/get :loom.page/reader false)))

(def ^:private drawn-kinds [:token :token-lead :token-x :motif-hints :motif-hint :kbd])

(defn page-kinds
  "The facts the page needs to draw a token as ui.catalog does: tag and role per kind."
  []
  (into {} (map (fn [k] (let [m (look/meta-of k)] [(name k) {:tag (name (or (:tag m) :div)) :role (:role m)}])) drawn-kinds)))

(part/defpart quick-add
  "A whole thing in one line. Words after a sigil set what the sigil stands for, shown as chips while you type; Tab completes; a chip's × takes its words out; Enter adds."
  {:kind :quick-add :family "Entry"
   :sample [{:id "qa-sample" :text "Call the bank !70 @grace ^fri" :now 1795737600000
             :sigils [{:sigil "@" :param :who :label "Owner" :kind :choice :lead :person :options [["grace" "Grace Hopper"] ["ada" "Ada Lovelace"]]}
                      {:sigil "!" :param :priority :label "Priority" :kind :number :range [0 100]}
                      {:sigil "^" :param :due :label "Due" :kind :date}]}]
   :try (fn [locals]
          (let [text (get locals :try/qa "Prove the ring !85 @kat")
                sigils [{:sigil "@" :param :who :label "Owner" :kind :choice :lead :person
                         :options [["ada" "Ada Lovelace"] ["grace" "Grace Hopper"] ["katherine" "Katherine Johnson"] ["margaret" "Margaret Hamilton"]]}
                        {:sigil "!" :param :priority :label "Priority" :kind :number :range [0 100]}
                        {:sigil "^" :param :due :label "Due" :kind :date}]]
            (part/part :group
              (quick-add {:id "qa-try" :label "New task" :text text :sigils sigils
                          :now (ec.core.time/system-time :millisecond)
                          :on-input [:assign :try/qa [:from :value]]
                          :on-text (fn [t] [:assign :try/qa t])
                          :on-submit [[:assign :try/qa-sent [:live/local :try/qa ""]] [:assign :try/qa ""]]})
              (part/part :hint (str "Last sent: " (let [s (get locals :try/qa-sent "")] (if (= "" s) "nothing yet" (str "“" s "”"))))))))}
  [opts]
  (let [id (get opts :id "quick-add")
        text (get opts :text "")
        sigils (get opts :sigils [])
        now (get opts :now (ec.core.time/system-time :millisecond))
        p (parse sigils text now)
        send-id (str id "-send")
        ;; a region when the page can read the line itself: the page draws the
        ;; tokens as it is typed, and the server hears the line once, sent
        region (and (some? (:on-send opts)) (page-reads?))
        on-text (if region nil (:on-text opts))]
    (part/part :quick-add (merge {:id id :data-entry ""}
                                 (if region
                                   {:live/region {:kind "ui/quick-add" :id id
                                                  :model {:sigils (into [] (map (fn [sg] (select-keys sg [:sigil :param :label :kind :lead :range :options])) sigils))
                                                          :kinds (page-kinds) :now now :send (:on-send opts)
                                                          :error (:error opts) :sent (:sent opts)}}}
                                   {}))
      (part/part :quick-add-line
        [:input {:type "text" :data-enter send-id :value text :aria-label (get opts :label "New")
                 :placeholder (get opts :placeholder
                                   (str (get opts :label "New") ": "
                                        (join " " (map (fn [sg] (str (:sigil sg) (lower (:label sg)))) sigils))))
                 :autocomplete "off" :spellcheck "false"
                 :aria-describedby (str id "-says")
                 :on-input (if region nil (:on-input opts))}]
        (controls/styled-button {:id send-id :tone :accent :weight :solid :size :sm
                     :on-click (if region nil (:on-submit opts))}
          "Add"))
      ;; every child is always there, in its place: a patch then changes what
      ;; is inside them and never moves the field being typed in.
      ;; Every completion of every sign is here, hidden; the page shows the
      ;; ones the word under the caret fits as it is typed (fold.js), so a
      ;; completion never waits for the server, nor uses its older text.
      (part/part :quick-add-suggestions {:aria-label "Complete with" :data-suggestions "" :hidden true}
        (map (fn [c] (part/part :quick-add-suggestion {:key (:complete c) :data-suggest "" :type "button" :tabindex "-1"
                                                       :hidden true :data-match (:match c) :data-complete (:complete c)}
                       (:label c)))
             (completions sigils)))
      (part/part :quick-add-chips {:id (str id "-says") :aria-live "polite" :aria-label "Understood" :data-understood ""}
        (read/understood part/part sigils p text on-text))
      (part/part :error (if (some? (:error opts)) {} {:hidden true}) (or (:error opts) "")))))

;; ── edit in place ──────────────────────────────────────────────────
;
; Edit in place is ui.patterns.forms.edit/editable: the value read is the value edited,
; with the things it points at as atoms. This name stays for callers that
; knew it; :as :text is :line, and :shows is no longer needed (the runs are
; drawn as they are read).

(defn edit-in-place
  "ui.patterns.forms.edit/editable, by its older name."
  [opts]
  (edit/editable (merge (dissoc opts :shows)
                        {:as (if (= :prose (:as opts)) :prose :line)})))


;; ── guided steps: one question at a time, then a look at it all ────
;
; A form split into its questions, asked in order, each where the last one
; was. A question answered shrinks to a line that says the answer, and can be
; pressed to change it; the questions ahead are named, quietly, so the end
; is in sight. The last step is a review: every answer as a fact, and the
; one press that sends them. Enter goes on; nothing reaches the server but
; the answer given, when it is given.
;
;   (steps {:id "compose-incident" :title "Report an incident" :at 1
;           :steps [{:key "title" :label "Title" :says "Payments failing"
;                    :body hiccup :ready true :next term :to term :optional false} …]
;           :back term :send term :send-label "Report" :close term :error "…"})
;
; :at is the step shown; (count steps) is the review. Each step's :next leads
; on (it may also carry the answer: :from names the field whose value
; travels with the press, as {:value …});
; :to goes back to it.

(look/deflook :steps "A form asked one question at a time, then reviewed." :tag :section :region true
  {:flow :stack :gap :related :css "min-width:0;max-width:calc(var(--u)*150)"})
(look/deflook :steps-head {:flow :stack :gap :tight :css "min-width:0"})
(look/deflook :steps-track "How far along: one mark per question, and the review." :role "progressbar"
  {:flow :row :gap 1 :css "min-width:0"
   [:sub " > span"] {:h 1 :radius :pill :surface :sunken :css "flex:1;transition:background var(--m-slow) var(--m-ease)"}
   [:sub " > span[data-done]"] {:css "background:var(--i-accent)"}
   [:sub " > span[data-here]"] {:css "background:color-mix(in srgb,var(--i-accent) 45%,var(--s-sunken))"}})
(look/deflook :steps-list :tag :ol {:flow :stack :gap 0 :css "list-style:none;margin:0;padding:0;min-width:0"})
(look/deflook :guide-step "One question: answered, being asked, or ahead." :tag :li
  {:css (str "display:grid;grid-template-columns:calc(var(--u)*7) minmax(0,1fr);column-gap:var(--g-related);"
             "padding:var(--g-related) 0;border-top:var(--bw) solid var(--l-subtle);min-width:0")
   [:sub ":first-child"] {:css "border-top:0;padding-top:0"}
   [:sub " > [data-mark]"] {:w 7 :h 7 :radius :pill :type :small :ink :text-3
                            :css "display:grid;place-items:center;border:var(--bw) solid var(--l-normal);font-variant-numeric:tabular-nums"}
   [:sub "[data-here] > [data-mark]"] {:css "border-color:var(--i-accent);color:var(--i-accent);font-weight:600"}
   [:sub "[data-done] > [data-mark]"] {:css "background:var(--i-accent);border-color:var(--i-accent);color:var(--s-base)"}
   [:sub "[data-ahead]"] {:css "padding:var(--g-tight) 0"}
   [:sub "[data-ahead] > [data-mark]"] {:w 5 :h 5 :css "margin-inline:auto;font-size:10px"}})
(look/deflook :guide-body {:flow :stack :gap :related :css "min-width:0;align-self:center"})
(look/deflook :guide-answer "An answer given: the question, what was said, and a way back to it." :is :pressable :tag :button
  {:flow :row :gap [:tight :related] :align :baseline :radius :control :pad [1 2]
   :css "background:none;border:0;font:inherit;text-align:left;margin:calc(var(--u)*-1) calc(var(--u)*-2);min-width:0;width:calc(100% + var(--u)*4);flex-wrap:wrap"
   ;; the question keeps a column while there is room; narrow, the answer goes under it
   [:sub " > [data-q]"] {:type :small :ink :text-3 :css "flex:0 0 calc(var(--u)*24)"}
   [:sub " > [data-a]"] {:type :body :ink :text :css "flex:1 1 calc(var(--u)*40);min-width:0;overflow-wrap:break-word"}
   [:sub " > [data-change]"] {:type :small :ink :text-3 :css "opacity:0;transition:opacity var(--m-fast)"}
   [:sub ":hover > [data-change]"] {:css "opacity:1"}
   [:sub ":focus-visible > [data-change]"] {:css "opacity:1"}
   [:touch :sub " > [data-change]"] {:css "opacity:1"}})
(look/deflook :guide-ahead :tag :span {:type :small :ink :text-3 :css "align-self:center"})
(look/deflook :guide-foot {:flow :row :gap :related :align :center :justify :between :css "flex-wrap:wrap"})

(defn- check-mark []
  [:svg {:viewBox "0 0 12 12" :width "12" :height "12" :aria-hidden "true"}
   [:path {:d "M2.5 6.2l2.3 2.3L9.5 3.8" :fill "none" :stroke "currentColor" :stroke-width "1.8" :stroke-linecap "round" :stroke-linejoin "round"}]])

(part/defpart steps
  "A form asked one question at a time: answered questions shrink to their answers (press one to change it), the next ones wait in sight, and a review sends it all."
  {:kind :steps :family "Entry" :title "Guided steps"
   :sample [{:id "steps-sample" :title "Report an incident" :at 1
             :steps [{:key "title" :label "What is happening" :says "Card payments failing in EU" :ready true}
                     {:key "severity" :label "How bad" :body (controls/choice {:label "Severity" :value :sev2
                                                                         :options [[:sev1 "Critical"] [:sev2 "Major"] [:sev3 "Minor"]]})
                      :ready true}
                     {:key "service" :label "Which service"}]}]
   :try (fn [locals]
          (let [at (ec.data.codec/parse-integer (str (get locals :try/g-at "0")))
                title (get locals :try/g-title)
                sev (get locals :try/g-sev)
                who (get locals :try/g-who)
                sevs [["sev1" "Critical"] ["sev2" "Major"] ["sev3" "Minor"]]
                people [["ada" "Ada Lovelace"] ["grace" "Grace Hopper"] ["katherine" "Katherine Johnson"] ["margaret" "Margaret Hamilton"]
                        ["annie" "Annie Easley"] ["mary" "Mary Jackson"]]
                label (fn [os v] (or (some (fn [o] (if (= (nth o 0) v) (nth o 1) nil)) os) v))
                go (fn [i] [:assign :try/g-at (str i)])
                sent (get locals :try/g-sent)]
            (if (some? sent)
              (controls/empty-state {:title "Reported" :body sent :action ["Report another" [[:assign :try/g-sent nil] [:assign :try/g-at "0"]
                                                                                         [:assign :try/g-title nil] [:assign :try/g-sev nil] [:assign :try/g-who nil]]]})
              (steps {:id "steps-try" :title "Report an incident" :at at
                      :steps [{:key "title" :label "What is happening" :says title :ready (some? title)
                               :body (controls/styled-field {:name :g-title :label "What is happening" :quiet true :value (or title "")
                                                 :placeholder "Card payments failing in EU" :enter "steps-try-next"})
                               :from "f-g-title" :next [[:assign :try/g-title [:from :value]] (go 1)] :to (go 0)}
                              {:key "sev" :label "How bad" :says (label sevs sev) :ready (some? sev)
                               :body (controls/choice {:label "Severity" :value sev :options sevs :on-pick (fn [v] [:assign :try/g-sev v])})
                               :next (go 2) :to (go 1)}
                              {:key "who" :label "Who leads" :says (label people who) :ready true :optional true
                               :body (controls/picker {:id "g-who" :label "Lead" :value who :options people
                                                  :on-pick (fn [v] [:assign :try/g-who v])})
                               :next (go 3) :to (go 2)}]
                      :back (go (max 0 (dec at)))
                      :send [:assign :try/g-sent (str "“" title "”, " (String/downcase (str (label sevs sev)))
                                                      (if (some? who) (str ", led by " (label people who)) ""))]
                      :send-label "Report"}))))}
  [opts]
  (let [id (get opts :id "steps")
        ss (into [] (get opts :steps []))
        n (count ss)
        at (max 0 (min n (get opts :at 0)))
        review (= at n)
        here (if review nil (nth ss at))
        next-id (str id "-next")]
    (part/part :steps {:id id :data-guide "" :data-guide-at (str at) :aria-label (get opts :title "")}
      (part/part :steps-head
        (part/part :heading (get opts :title ""))
        (part/part :steps-track {:aria-valuemin "0" :aria-valuemax (str (inc n)) :aria-valuenow (str (inc at))
                                 :aria-label (if review "Review" (str "Step " (inc at) " of " n))}
          (map (fn [i] [:span (merge {:key (str i)} (cond (< i at) {:data-done ""} (= i at) {:data-here ""} :else {}))])
               (range (inc n))))
        (part/part :hint {:data-guide-says ""}
          (if review (str "Review, then " (String/downcase (get opts :send-label "send")))
              (str "Step " (inc at) " of " n (if (:optional here) " · can be left out" "")))))
      (part/part :steps-list
        (map-indexed
          (fn [i st]
            (cond
              (< i at)
              (part/part :guide-step {:key (:key st) :data-done ""}
                [:span {:data-mark "" :aria-hidden "true"} (check-mark)]
                (part/part :guide-answer {:on-click (:to st) :aria-label (str (:label st) ": " (or (:says st) "left out") ". Press to change.")}
                  [:span {:data-q ""} (:label st)]
                  [:span {:data-a ""} (or (:says st) "—")]
                  [:span {:data-change "" :aria-hidden "true"} "Change"]))
              (= i at)
              (part/part :guide-step {:key (:key st) :data-here "" :data-guide-here ""}
                [:span {:data-mark "" :aria-hidden "true"} (str (inc i))]
                (part/part :guide-body
                  (part/part :label {:as :span} (:label st))
                  (:body st)))
              :else
              (part/part :guide-step {:key (:key st) :data-ahead ""}
                [:span {:data-mark "" :aria-hidden "true"} (str (inc i))]
                (part/part :guide-ahead (:label st)))))
          ss)
        (if review
          (part/part :guide-step {:key "review" :data-here "" :data-guide-here ""}
            [:span {:data-mark "" :aria-hidden "true"} (check-mark)]
            (part/part :guide-body
              (part/part :label {:as :span} "Review")
              (part/part :hint "Every answer is above; press one to change it.")))
          nil))
      (if (some? (:error opts)) (part/part :error {:role "alert"} (:error opts)) nil)
      (part/part :guide-foot {:data-live-keep ""}
        (if (> at 0)
          (controls/styled-button {:weight :plain :on-click (:back opts) :aria-label "Back a step"} "Back")
          (if (some? (:close opts)) (controls/styled-button {:weight :plain :on-click (:close opts)} "Cancel") [:span]))
        (if review
          (controls/styled-button {:id next-id :tone :accent :weight :solid :data-once "" :on-click (:send opts)} (get opts :send-label "Send"))
          (controls/styled-button (merge {:id next-id :tone :accent :weight :solid}
                             ;; the answer travels with the press: the step names its field
                             (if (some? (:from here)) {:data-live-from (:from here)} {})
                             (if (:ready here) {:on-click (:next here)} {:facts {:disabled true} :aria-disabled "true"}))
            (if (:optional here) (if (:ready here) "Next" "Skip") "Next")))))))
