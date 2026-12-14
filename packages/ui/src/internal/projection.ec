; ui/internal/projection.bl — a screen derived from a domain, a selection and a job.
;
; ── The idea ──────────────────────────────────────────────────────────
;
; Paint never let anyone pick a colour: it took roles and derived the rest.
; Shape does the same for arrangement. A domain (datom.query.domain) says what each
; attribute MEANS, which intent may WRITE it, and how its entity LIVES. A
; screen says only what it is FOR, its job. Everything else follows:
;
;   meaning → the part     a name is the row's title, a person a picker, a
;                          deadline a relative date, prose is read, not scanned
;   write   → the control  an attribute is editable where an intent writes it,
;                          and the control is that intent's parameter: a whole
;                          number from 0 to 100 is a slider, a step of ±1 a
;                          stepper; no intent, no control
;   life    → the rail     states are the tabs and their counts, or a board's
;                          columns; the next move is the one loud action
;   data    → the measure  column widths come from the values (the longest
;                          name among the people), so the width at which a row
;                          stacks is a sum, and becomes the container query
;   count   → the behavior up to five choices are all in sight; more open
;
; Every decision carries its reason, so a screen can say why it looks as it
; does, the way ui.style/explain says why a part does.
;
; ── Jobs ─────────────────────────────────────────────────────────────
;
;   :scan     many, in rows that line up          (scan dom db ent locals)
;   :triage   many, in columns by lifecycle state  (triage …)
;   :inspect  one, all of it                       (inspect …)
;   :compose  a new one, from the intent that creates it
;
; Each returns {:view hiccup :trace [{:attr :as :why} …] :css "…" :measure {…}}.
; :css is the only rule a screen adds to the static sheet: the columns and the
; width at which its rows stop stacking, both measured from the data.

(ns ui.internal.projection
  (:require [datom]
            [datom.query.domain :as d]
            [ui.style :as look]
            [ui.patterns.forms.edit :as edit]
            [ui.catalog :as part]
            [ui.components.controls :as controls]
            [ui.patterns :as motif]
            [ui.patterns.input :as entry]
            [ui.patterns.input.read :as read]
            [ui.patterns.navigation.browse :as browse]
            [ui.patterns.activity :as time]
            [ui.layout.space :as space]))

;; A namespace loads when one of its vars is first used, and a page's sheet
;; is made when the page is served: every family a shape draws with must
;; have declared its kinds by then, not at the first inspect or compose.
(def ^:private families-drawn [edit/editable entry/steps entry/quick-add browse/peek browse/filter-bar
                               time/inbox time/deadline time/presence])

;; ════════════════════════════════════════════════════════════════════
;; 1. KINDS
;; ════════════════════════════════════════════════════════════════════

;; A required namespace loads when one of its vars is first used. The kinds
;; below derive from the kit's, so the kit must be loaded before them.
(def ^:private controls-sheet controls/sheet)
(def ^:private motif-parts [entry/date browse/table time/timeline])

(look/deflook :shape "A derived screen; its measured rules answer to its own width."
  {:container true :flow :stack :gap :related :css "min-width:0"})

(look/deflook :shape-rows "Rows derived from a shape. Their columns are measured, not chosen." :role "list"
  {:css "display:grid;grid-template-columns:minmax(0,1fr)"})

(look/deflook :shape-row "One entity, and what can be done to it." :role "listitem"
  {:pad [2.5 4] :line-b :subtle
   :css "display:grid;grid-template-columns:minmax(0,1fr);align-items:center;column-gap:var(--g-related);row-gap:var(--g-tight)"
   [:sub "[data-lead]"] {:css "grid-template-columns:auto minmax(0,1fr)"}
   [:sub "[data-lead] > [data-part=shape-cells]"] {:css "grid-column:2"}
   [:sub ":last-child"] {:line-b :none}})

(look/deflook :shape-cells "What a row says after its title: a line that wraps when narrow, columns when wide."
  {:flow :wrap :gap :related :align :center :css "min-width:0"
   [:sub " > [data-wide-only]"] {:css "display:none"}})

(look/deflook :cell "One column of a row." {:flow :inline :gap :tight :align :center :css "min-width:0"})

(look/deflook :open "A name that opens what it names." :is :pressable :tag :button
  {:type :body :ink :text :pad [1 1.5] :radius :control
   :css "background:none;border:0;text-align:left;font:inherit;min-width:0;overflow-wrap:anywhere;margin-left:calc(var(--u)*-1.5)"
   [:in :shape-row :done] {:ink :text-3 :css "text-decoration:line-through"}})

(look/deflook :when "A time, said relative to now." :tag :span
  {:type :small :ink :text-2 :css "font-variant-numeric:tabular-nums;white-space:nowrap"
   [:sub "[data-late]"] {:css "color:var(--p-danger-plain-fg)"}})

(look/deflook :board "Columns by state; scrolled sideways when there is no room for all."
  {:flow :grid :gap :related
   :css "grid-auto-flow:column;grid-auto-columns:minmax(calc(var(--u)*62),1fr);overflow-x:auto;scroll-snap-type:x mandatory;padding-bottom:var(--g-tight);align-items:start"})

(look/deflook :board-col "The things in one state." :tag :section :region true
  {:flow :stack :gap :related :pad 2 :radius :surface :surface :sunken
   :css "scroll-snap-align:start;min-width:0;min-height:calc(var(--u)*24);transition:opacity .15s,background .15s,outline-color .15s;outline:2px dashed transparent;outline-offset:-2px"
   [:sub "[data-can-drop]"] {:css "outline-color:color-mix(in oklab,var(--i-accent) 55%,transparent)"}
   [:sub "[data-cannot-drop]"] {:css "opacity:.4"}
   [:sub "[data-over]"] {:css "outline-style:solid;outline-color:var(--i-accent);background:color-mix(in oklab,var(--i-accent) 12%,var(--s-sunken))"}})

(look/deflook :board-card :is :card
  {:pad 3 :gap :related
   [:on :focus] {:ring true}
   [:sub "[data-carry]"] {:css "cursor:grab"}
   [:sub "[data-lifted]"] {:css "opacity:.35"}})

(look/deflook :compare "Several side by side, one attribute to a row." {:flow :stack :gap :related :css "min-width:0"})

(look/deflook :tag-row "The words a thing carries, as tokens." :tag :span
  {:flow :wrap :gap 1 :align :center :css "min-width:0"})

(look/deflook :rail "Where a thing is in its life, and where it can go next." {:flow :wrap :gap :related :align :center})

(look/deflook :beside "The work, and what explains it beside it; stacked when narrow."
  {:flow :grid :gap :group :cols "minmax(0,1fr)"
   [:at 1080] {:cols "minmax(0,1fr) calc(var(--u)*84)" :align :start}})

;; ════════════════════════════════════════════════════════════════════
;; 2. MEASURES
;; ════════════════════════════════════════════════════════════════════

(def char-px
  "The width of a character of body text, estimated. Measures are in
   characters; this turns them into the pixels a container query needs."
  8)

(defn- chars [n] (* char-px n))

(defn- gap-px [k] (:px (first (filter (fn [g] (= k (:name g))) (space/scale)))))

(defn humanise [k]
  (let [s (String/replace (name k) "-" " ")]
    (if (= "" s) s (str (String/upcase (subs s 0 1)) (subs s 1 (count s))))))

(defn options-of
  "What a value may be, as [[v label] …]: an attribute's choices, every
   entity a reference may name (by its name), or a lifecycle's states."
  [dom db a]
  (cond (some? (:choices a)) (:choices a)
        (some? (:ref a))
        (let [ent (:ref a) k (:ident (d/key-attr dom ent)) n (d/name-attr dom ent)]
          (into [] (map (fn [e] [(get e k) (get e (if (some? n) (:ident n) k))]) (d/entities dom db ent))))
        (some? (:lifecycle a)) (into [] (map (fn [s] [s (humanise s)]) (:states (d/lifecycle dom a))))
        (= :tags (:means a))
        (into [] (map (fn [v] [v (str v)])
                      (sort (distinct (map first (datom/q [:find '?v :where ['_ (:ident a) '?v]] db))))))
        :else []))

(defn- longest [opts] (reduce max 0 (map (fn [o] (count (str (nth o 1)))) opts)))

(def in-sight
  "How many choices, and how many characters of their names together, can
   sit side by side on the narrowest screen."
  {:count 5 :chars 28})

(defn- all-in-sight? [opts]
  (and (<= (count opts) (:count in-sight))
       (<= (reduce + 0 (map (fn [o] (count (str (nth o 1)))) opts)) (:chars in-sight))))

(defn- sight-words [opts]
  (let [n (count opts) cs (reduce + 0 (map (fn [o] (count (str (nth o 1)))) opts))]
    (cond (> n (:count in-sight)) (str "more than " (:count in-sight) ", so a picker")
          (> cs (:chars in-sight)) (str "their names take " cs " characters, too many to sit side by side on a phone: a picker")
          :else "few and short enough to show them all")))

(defn- label-of [opts v]
  (or (some (fn [o] (if (= (nth o 0) v) (nth o 1) nil)) opts) (if (nil? v) "—" (str v))))

(defn initials [s]
  (let [ws (filter (fn [w] (not (= "" w))) (String/split (str s) " "))]
    (String/upcase (apply str (map (fn [w] (subs w 0 1)) (take 2 ws))))))

(defn- now [] (ec.core.time/system-time :millisecond))

(defn relative
  "A time as a person says it: 12 min ago, in 3 h, 2 d ago."
  [t at]
  (let [d (- t at) ago (< d 0) m (quot (if ago (- 0 d) d) 60000)
        span (cond (< m 1) "now" (< m 60) (str m " min") (< m 1440) (str (quot m 60) " h") :else (str (quot m 1440) " d"))]
    (cond (= span "now") "just now" ago (str span " ago") :else (str "in " span))))

;; ════════════════════════════════════════════════════════════════════
;; 3. DECISIONS — one per attribute per job, with its reason
;; ════════════════════════════════════════════════════════════════════

(defn- how-written [w]
  (when (some? w)
    (str (name (:op w))
         (cond (= :writes (:how w)) " writes it"
               (= :adjusts (:how w)) " changes it by a step"
               :else " moves it"))))

(defn- range-words [a]
  (let [r (:range a)] (if (some? r) (str " from " (nth r 0) " to " (nth r 1)) "")))

(defn decide
  "How attribute `a` appears in `job`: {:as … :why \"…\"} plus, in rows, the
   column it takes (:col, a grid track) and its least width in pixels (:min)."
  [dom db a job]
  (let [w (d/writer dom (:ident a))
        m (:means a)
        opts (options-of dom db a)
        n (count opts)
        by (how-written w)
        bool-life (and (some? (:lifecycle a)) (= :boolean (:type a)))]
    (cond
      (= m :key)
      (if (= job :inspect)
        {:as :key :why "the key identifies it; shown once, quietly"}
        {:as :hidden :why "a key identifies; nobody reads it in a list"})

      (= m :name)
      (cond (= job :scan) {:as :title :col "minmax(0,1fr)" :min (chars 22)
                           :why "what each one is called: the row's title, the one column that takes what is left"}
            (= job :triage) {:as :title :why "the card's title"}
            :else {:as :heading :why "what it is called heads the page"})

      (= m :state)
      (cond (= job :scan)
            (if bool-life
              {:as :tick :col "auto" :min 20
               :why (str "a yes-or-no life that ends in " (name (first (:terminal (d/lifecycle dom a)))) ": a tick at the start of the row; its states are the tabs")}
              {:as :badge :col "max-content" :min (chars (+ 4 (longest opts)))
               :why (str "one of " n " states: a badge, and the states are the tabs with their counts")})
            (= job :triage) {:as :columns :why (str "its " n " states are the columns; a card's next move takes it to the next")}
            :else {:as :rail :why "where it is in its life, and the next move as the one loud action"})

      (and (or (= m :person) (some? (:ref a))) (some? w))
      (cond (= job :scan) {:as :picker :col "max-content" :min (chars (+ 5 (longest opts)))
                           :why (str by " with one of " n " " (if (= m :person) "people" "choices")
                                     ": a picker" (if (> n 7) ", which types ahead" "")
                                     ", as wide as the longest name")}
            (= job :triage) {:as :initials :why "who, in two letters: a card has no room for the name"}
            :else {:as :picker :why (str by ": a picker of " n)})

      (or (= m :person) (some? (:ref a)))
      (cond (= job :triage) (if (= m :person) {:as :initials :why "who, in two letters"} {:as :hidden :why "not what a column is sorted by"})
            (= job :inspect) {:as :ref :why (str "nothing writes it; it refers to a " (name (:ref a)) ", shown here as a group of its own")}
            :else {:as :text :col "max-content" :min (chars (+ 1 (longest opts))) :why "nothing writes it: shown, not offered"})

      (and (contains? #{:measure :quantity} m) (some? w) (= :adjusts (:how w)))
      (if (= job :triage)
        {:as :figure :why "how many, as a figure"}
        {:as :stepper :col "max-content" :min (+ 64 (chars 3))
         :why (str by (range-words a) ": a stepper, one press a step")})

      (and (= m :measure) (some? w))
      (cond (= job :scan) {:as :slider :col "minmax(calc(var(--u)*40),calc(var(--u)*56))" :min 184
                           :why (str by " with a whole number" (range-words a) ": a slider and its figure")}
            (= job :triage) {:as :figure :why "the figure alone: a card is read, not adjusted"}
            :else {:as :slider :why (str by (range-words a) ": a slider")})

      (contains? #{:measure :quantity :amount} m)
      {:as :figure :col "max-content" :min (chars 6)
       :why (if (= m :amount) "an amount: a figure, set so a column of them lines up" "nothing writes it: a figure")}

      (= m :tags)
      (cond (and (= job :inspect) (some? w))
            {:as :tag-field :why (str by ": several of " n " words, each a token; type to narrow, Enter adds, × takes one out")}
            (= job :inspect) {:as :tags :why "the words it carries, as tokens; nothing writes them"}
            (= job :triage) {:as :tags :why "its words, small, under the title"}
            :else {:as :tags :col "minmax(0,max-content)" :min (chars 10)
                   :why "the words it carries, as tokens: read in a row, changed where it is inspected"})

      (and (some? (:choices a)) (some? w))
      (cond (= job :scan) {:as :picker :col "max-content" :min (chars (+ 5 (longest opts)))
                           :why (str by " with one of " n ": in a row, a picker")}
            (= job :triage) {:as :badge :why "a badge"}
            :else (if (all-in-sight? opts)
                    {:as :choice :why (str by " with one of " n ": " (sight-words opts))}
                    {:as :picker :why (str by " with one of " n ": " (sight-words opts))}))

      (some? (:choices a))
      {:as :badge :col "max-content" :min (chars (+ 4 (longest opts)))
       :why (str "one of " n ", and nothing writes it: a badge")}

      (and (= m :deadline) (some? w) (= job :inspect))
      {:as :date :why (str by ": a day chosen on a month, keeping its time of day")}

      (contains? #{:moment :deadline} m)
      (if (= job :triage)
        (if (= m :deadline) {:as :when :why "a deadline: how near"} {:as :hidden :why "a card shows what is due, not when it began"})
        {:as :when :col "max-content" :min (chars 11)
         :why (if (= m :deadline) "a deadline, said as how near it is; red once it has passed" "a time, said as how long ago")})

      (= m :prose)
      (if (= job :inspect)
        {:as :prose :why "prose is read, at reading measure"}
        {:as :hidden :why "prose is read on its own page, not scanned"})

      :else
      {:as :text :col "max-content" :min (chars 12) :why "text, shown as it is"})))

(def ^:private wide-only
  "What a narrow list leaves to the entity's own page: values to read, not
   to change or act on before they are due."
  #{:text :figure})

(defn- narrowed [dec a job]
  (if (and (= job :scan) (or (contains? wide-only (:as dec)) (and (= :when (:as dec)) (= :moment (:means a)))))
    (assoc dec :wide-only true :why (str (:why dec) "; on a narrow screen it waits one tap away, on its own page"))
    dec))

(defn trace
  "Every attribute of `ent` with its decision for `job`."
  [dom db ent job]
  (into [] (map (fn [a] (assoc (narrowed (decide dom db a job) a job) :attr a)) (d/attrs dom ent))))

;; ════════════════════════════════════════════════════════════════════
;; 4. TERMS — what a control sends, built from the intent's parameters
;; ════════════════════════════════════════════════════════════════════

(defn- key-param [dom op] (d/key-param dom op))

(defn- value-param [dom op]
  (let [it (get (:intents dom) op) kp (key-param dom op)]
    (first (filter (fn [p] (not (= p kp))) (sort (keys (:params it)))))))

(defn- term [dom op k extra]
  [:intent op (merge {(key-param dom op) k} extra)])

;; ════════════════════════════════════════════════════════════════════
;; 5. RENDERING — one decision becomes one part
;; ════════════════════════════════════════════════════════════════════

(defn- state-now [dom a e] (d/state-of dom a (get e (:ident a))))

(defn- people-of
  "Who an entity's prose may mention: the people its person attribute names."
  [dom db ent]
  (let [pa (first (filter (fn [a] (and (= :person (:means a)) (some? (:ref a)))) (d/attrs dom ent)))]
    (if (nil? pa) [] (options-of dom db pa))))

(defn atoms-of
  "What an entity's words may point at (ui.patterns.forms.edit atoms): @ the people its
   person attribute names, # the other things of its own kind, by name."
  [dom db ent]
  (let [people (people-of dom db ent)
        ka (d/key-attr dom ent) na (d/name-attr dom ent)
        own (if (or (nil? ka) (nil? na)) []
              (into [] (map (fn [e] [(str (get e (:ident ka))) (str (get e (:ident na)))]) (d/entities dom db ent))))]
    (into [] (concat (if (empty? people) [] [{:sigil "@" :label "Person" :lead :person :options people}])
                     (if (empty? own) [] [{:sigil "#" :label (humanise ent) :options own}])))))

(defn- prose-body
  "Prose drawn for reading: words, and the people and things they point at."
  [text atoms]
  (edit/read-only text atoms))

(defn- in-place?
  "Whether a value can be edited where it is: written by an intent whose
   value parameter is :value (what an edit sends)."
  [dom w]
  (and (some? w) (= :value (value-param dom (:op w)))))

(defn- show
  "The part for a decision, for entity `e` whose key is `k`."
  [dom db dec e k ctx]
  (let [a (:attr dec) v (get e (:ident a)) w (d/writer dom (:ident a))
        opts (options-of dom db a)
        title (get ctx :title "")]
    (case (:as dec)
      :title (part/part :open {:on-click (if (some? (get ctx :peek-key))
                                           [:assign (get ctx :peek-key) k]
                                           [[:assign :job "inspect"] [:assign (get ctx :sel-key) k]])}
               (str v)
               ;; who else is on this one (the screen's :ui/around, from ui.patterns.collaboration)
               (time/presence-mark {:people (get (get (get ctx :locals {}) :ui/around {}) (str (name (:entity a)) "/" k) [])}))
      :heading (if (and (= :inspect (get ctx :job)) (in-place? dom w))
                 (part/part :title
                   (edit/editable {:id (str "name-" k) :label (:label a) :value (str v) :as :line
                                   :max (if (some? (:length a)) (nth (:length a) 1) nil)
                                   :on-save (term dom (:op w) k {})}))
                 (part/part :title (str v)))
      :key (part/part :code (str v))
      :text (part/part :meta (label-of opts v))
      :figure (part/part :figure (if (nil? v) "—" (str v)))
      :badge (controls/styled-badge {} (label-of opts (if (some? (:lifecycle a)) (state-now dom a e) v)))
      :initials (if (nil? v) nil (part/part :initials {:title (label-of opts v) :aria-label (label-of opts v)} (initials (label-of opts v))))
      :when (let [sa (d/state-attr dom (:entity a))
                  holds (or (nil? (:while a)) (nil? sa) (contains? (set (:while a)) (state-now dom sa e)))]
              (cond (nil? v) (part/part :when "—")
                    (and (= :deadline (:means a)) (not holds))
                    nil
                    ;; a deadline that holds: a ring that drains from when it began to when it is due
                    (= :deadline (:means a))
                    (let [began (first (filter (fn [x] (= :moment (:means x))) (d/attrs dom (:entity a))))
                          from (or (if (some? began) (get e (:ident began)) nil) (- v (* 7 86400000)))]
                      (time/deadline {:label (:label a) :due v :from (min from (- v 60000)) :now (get ctx :now 0)}))
                    :else
                    (let [late (and (= :deadline (:means a)) (< v (get ctx :now 0)))]
                      (part/part :when (merge {:title (str (:label a))} (if late {:data-late ""} {}))
                        (if late (str "late by " (subs (relative v (get ctx :now 0)) 0 (- (count (relative v (get ctx :now 0))) 4)))
                            (relative v (get ctx :now 0)))))))
      :picker (controls/picker {:id (str (name (:ident a)) "-" k) :label (str (:label a) " of " title) :value v
                           :options opts :weight (if (= :inspect (get ctx :job)) :soft :plain)
                           :placeholder (str "No " (String/downcase (:label a)))
                           :on-pick (fn [x] (term dom (:op w) k {(value-param dom (:op w)) x}))})
      :choice (controls/choice {:label (str (:label a) " of " title) :value v :options opts
                           :on-pick (fn [x] (term dom (:op w) k {(value-param dom (:op w)) x}))})
      :date (let [day 86400000
                  v (or v (+ (* day (quot (get ctx :now 0) day)) (* 17 3600000)))
                  ymd (entry/civil-from-days (quot v day))
                  mk (keyword (str "dm-" (name (:field a))))]
              (entry/date {:id (str "date-" (name (:field a)) "-" k) :label (str (:label a) " of " title)
                              :value (entry/iso ymd)
                              :month (get (get ctx :locals {}) mk (subs (entry/iso ymd) 0 7))
                              :on-pick (fn [iso] (let [d (entry/parse-iso iso)]
                                                   (term dom (:op w) k {(value-param dom (:op w))
                                                                        (+ (* day (apply entry/days-from-civil d)) (mod v day))})))
                              :on-month (fn [ym] [:assign mk ym])}))
      :slider (part/part :cell
                (controls/slider {:label (str (:label a) " of " title) :name (:field a) :value (or v 0)
                             :min (nth (get a :range [0 100]) 0) :max (nth (get a :range [0 100]) 1)
                             :on-change (term dom (:op w) k {})})
                (part/part :figure (str v)))
      :stepper (controls/stepper {:label (str (:label a) " of " title) :value (or v 0)
                             :min (nth (get a :range [0 0]) 0) :max (nth (get a :range [0 0]) 1)
                             :on-step (fn [s] (term dom (:op w) k {(value-param dom (:op w)) s}))})
      :tick (let [s (state-now dom a e)
                  mv (first (d/moves-from dom a s))]
              (controls/check {:label (str (if (some? mv) (humanise (nth mv 1)) "") " " title)
                          :facts {:checked (= true v)}
                          :on-click (if (some? mv) (term dom (nth mv 0) k {}) nil)}))
      :prose (let [atoms (atoms-of dom db (:entity a))]
               (if (in-place? dom w)
                 (part/part :prose {:as :div}
                   (edit/editable {:id (str (name (:field a)) "-" k) :label (:label a) :value (str (or v "")) :as :prose
                                   :atoms atoms :max (if (some? (:length a)) (nth (:length a) 1) nil)
                                   :placeholder (str "Add " (String/downcase (str (:label a)))
                                                     (if (empty? atoms) "" (str " · " (join ", " (map (fn [x] (str (:sigil x) " " (String/downcase (:label x)))) atoms)))))
                                   :on-save (term dom (:op w) k {})}))
                 (if (nil? v) nil (part/part :prose (prose-body (str v) atoms)))))
      :tags (let [vs (sort-by str (d/tag-set v))]
              (if (empty? vs) nil
                (part/part :tag-row {:aria-label (str (:label a))}
                  (map (fn [x] (entry/token {:key (str x) :says (label-of opts x)})) vs))))
      :tag-field (let [chosen (into [] (map (fn [x] (motif/text-of x)) (sort-by str (d/tag-set v))))
                       ;; a toggle says what changed, so two people tagging at once both land
                       toggled (fn [x] (let [x (motif/text-of x)]
                                         (str (if (some (fn [y] (= y x)) chosen) "-" "+") x)))]
                   (entry/tokens {:id (str "tags-" (name (:field a)) "-" k) :label (str (:label a) " of " title)
                                  :value chosen
                                  :options (into [] (map (fn [o] [(motif/text-of (nth o 0)) (nth o 1)]) opts))
                                  :placeholder (str "Add " (String/downcase (:label a)))
                                  :on-toggle (fn [x] (term dom (:op w) k {(value-param dom (:op w)) (toggled x)}))
                                  ;; free words (no :choices): a word not used yet is added as "+word"
                                  :on-new (if (some? (:choices a)) nil (term dom (:op w) k {}))}))
      nil)))

;; ════════════════════════════════════════════════════════════════════
;; 6. JOBS
;; ════════════════════════════════════════════════════════════════════

(defn- shown [tr] (filter (fn [t] (not (contains? #{:hidden :columns :rail} (:as t)))) tr))

(defn- active? [dom a e] (not (d/terminal? dom a (state-now dom a e))))

(defn- views-of
  "The tabs a lifecycle gives a list, with their counts: its states, then
   all. A life of more than two states starts with what is still active."
  [dom a es]
  (let [lc (d/lifecycle dom a)
        st (fn [e] (state-now dom a e))]
    (concat (if (> (count (:states lc)) 2)
              [["active" "Active" (count (filter (fn [e] (active? dom a e)) es))]] [])
            (map (fn [s] [(name s) (humanise s) (count (filter (fn [e] (= s (st e))) es))]) (:states lc))
            [["all" "All" (count es)]])))

(defn- in-view [dom a view e]
  (cond (= view "all") true
        (= view "active") (active? dom a e)
        :else (= view (name (state-now dom a e)))))

;; ── quick add: what a creating intent's optional parameters mean, as signs ──

(defn- param-attr
  "The attribute a parameter of `ent`'s intent is about, as the entity sees
   it: a key of another entity is the reference that names it."
  [dom ent t]
  (let [a (d/attr dom t)]
    (if (and (:key a) (not (= ent (:entity a))))
      (let [via (first (filter (fn [x] (= (:entity a) (:ref x))) (d/attrs dom ent)))]
        (assoc (or via a) :ref (:entity a)))
      a)))

(defn sigils
  "The signs a quick add of `ent` understands, one per optional parameter of
   its creating intent, from what it means: a reference is @ (then +), a
   measure or a choice is ! (then *), a deadline is ^ (then ~)."
  [dom db ent]
  (let [op (d/creator dom ent)
        it (get (:intents dom) op)
        ps (sort-by (fn [p] (get (param-attr dom ent (get (:params it) p)) :order 0)) (get it :optional []))
        signs {:choice-ref ["@" "+"] :pick ["!" "*"] :date ["^" "~"]}]
    (loop [ps (seq ps) used {} acc []]
      (if (empty? ps) acc
        (let [p (first ps) a (param-attr dom ent (get (:params it) p))
              group (cond (some? (:ref a)) :choice-ref
                          (or (some? (:choices a)) (= :long (:type a))) :pick
                          (= :instant (:type a)) :date
                          :else nil)
              i (get used group 0)
              sign (if (some? group) (get (get signs group) i) nil)
              sg (cond (nil? sign) nil
                       (= group :date) {:kind :date}
                       (= :long (:type a)) {:kind :number :range (:range a)}
                       :else (merge {:kind :choice :options (options-of dom db a)}
                                    (if (or (= :person (:means a)) (= :person (:ref a))) {:lead :person} {})))]
          (recur (rest ps) (if (some? group) (assoc used group (inc i)) used)
                 (if (nil? sg) acc
                   (conj acc (merge sg {:sigil sign :param p :label (:label a)})))))))))

(defn- name-param [dom ent it]
  (let [na (d/name-attr dom ent)]
    (first (filter (fn [p] (= (get (:params it) p) (:ident na))) (keys (get it :params {}))))))

(defn quick-add-op [ent] (keyword (str "quick-add-" (name ent))))

(defn quick-adders
  "live.app intents, one per entity whose creating intent takes optional
   parameters: the line as typed, parsed again here against the store as it
   is now, then the creating intent itself. What is created is what the
   final text says."
  [dom]
  (reduce
    (fn [m ent]
      (let [op (d/creator dom ent) it (get (:intents dom) op)]
        (if (or (nil? op) (empty? (get it :optional []))) m
          (assoc m (quick-add-op ent)
                 (fn [conn payload who]
                   (let [db (datom/db conn)
                         p ;; sent, the line is finished: its last word is read, not still being typed
                         (entry/parse (sigils dom db ent) (str (String/trim (str (get payload :text ""))) " ") (now))]
                     (cond (some? (:refused p)) {:refused (str (:refused p) ".")}
                           :else (d/perform dom conn op (assoc (:params p) (name-param dom ent it) (:name p)) who))))))))
    {} (keys (:by-entity dom))))

;; ── the palette's steps: an intent's parameters, one at a time ─────────

(defn- encode
  "Where a palette is: an intent and what has been chosen for it, as text a
   local can hold. \"assign/who=grace\"."
  [op chosen]
  (str (name op) (if (empty? chosen) "" (str "/" (join ";" (map (fn [kv] (str (name (nth kv 0)) "=" (nth kv 1))) chosen))))))

(defn- decode [s]
  (if (or (nil? s) (= "" s)) nil
    (let [parts (String/split s "/")
          chosen (if (> (count parts) 1)
                   (into [] (map (fn [x] (let [kv (String/split x "=")] [(keyword (nth kv 0)) (if (> (count kv) 1) (nth kv 1) "")]))
                                 (filter (fn [x] (not (= "" x))) (String/split (nth parts 1) ";"))))
                   [])]
      [(keyword (nth parts 0)) chosen])))

(def ^:private day-ms 86400000)

(defn- step-choices
  "What a parameter may be, as [[value label] …] a palette can offer, or nil
   when it is free text (a palette does not ask for that)."
  [dom db ent op p]
  (let [it (get (:intents dom) op)
        t (get (:params it) p)
        kp (d/key-param dom op)]
    (if (= p kp)
      ;; which one: only those the intent can act on now
      (let [sa (d/state-attr dom ent)
            mv (get it :moves)
            na (d/name-attr dom ent) ka (:ident (d/key-attr dom ent))]
        (into [] (map (fn [e] [(get e ka) (str (get e (:ident na)))])
                      (filter (fn [e] (or (nil? mv) (nil? sa)
                                          (some (fn [m] (= (nth m 0) (nth mv 1))) (d/moves-from dom sa (state-now dom sa e)))))
                              (d/entities dom db ent)))))
      (let [a (if (keyword? t) (param-attr dom ent t) (d/from-wire t))
            r (:range a)]
        (cond (or (some? (:ref a)) (some? (:choices a)) (some? (:lifecycle a))) (options-of dom db a)
              (= :boolean (:type a)) [["true" "Yes"] ["false" "No"]]
              (and (some? r) (<= (- (nth r 1) (nth r 0)) 2)) [["-1" "Less"] ["1" "More"]]
              (some? r) (let [lo (nth r 0) hi (nth r 1) q (fn [f] (+ lo (ec.core.numbers/round (* f (- hi lo)))))]
                          (into [] (map (fn [v] [(str v) (str v)]) (distinct [lo (q 0.25) (q 0.5) (q 0.75) hi]))))
              (= :instant (:type a))
              (let [today (quot (now) day-ms) at (fn [d] (str (+ (* d day-ms) (* 17 3600000))))
                    monday (+ today (let [x (mod (- 0 (mod (+ today 3) 7)) 7)] (if (= 0 x) 7 x)))]
                [[(at today) "Today"] [(at (inc today)) "Tomorrow"] [(at monday) "Next Monday"] [(at (+ today 7)) "In a week"]])
              :else nil)))))

(defn- step-order
  "The order a palette asks an intent's parameters in: what to set, then
   which one (\"Assign → person → task\")."
  [dom ent op]
  (let [it (get (:intents dom) op)
        kp (d/key-param dom op)
        ps (sort-by (fn [p] (let [t (get (:params it) p)] (if (keyword? t) (get (param-attr dom ent t) :order 0) 0)))
                    (filter (fn [p] (not (= p kp))) (keys (get it :params {}))))]
    (into [] (concat ps (if (some? kp) [kp] [])))))

(defn- param-word [dom ent op p]
  (let [it (get (:intents dom) op) t (get (:params it) p)]
    (if (= p (d/key-param dom op)) (String/downcase (:one (d/label dom ent)))
      (String/downcase (or (if (keyword? t) (:label (param-attr dom ent t)) nil) (humanise p))))))

(defn command-ops
  "The intents a palette offers for `ent`: every one acting on it whose
   parameters can each be chosen. Creating has quick add; a :moves-to is
   what a drag uses."
  [dom db ent]
  (filter (fn [op]
            (let [it (get (:intents dom) op)]
              (and (= ent (d/target-entity dom op))
                   (nil? (get it :creates)) (nil? (get it :moves-to))
                   (every? (fn [p] (some? (step-choices dom db ent op p))) (keys (get it :params {}))))))
          (sort (keys (:intents dom)))))

(defn- op-label [dom op]
  (let [it (get (:intents dom) op)]
    (or (get it :label)
        (if (some? (get it :moves)) (humanise (nth (get it :moves) 1)) (humanise op)))))

(defn command-step
  "The palette's step for `ent`, from the local :cmd: at the root, `root`
   (a view's own groups) and every intent acting on it; inside an intent, the
   choices for its next parameter; the last choice sends it. With one of
   `ent` in a peek, the palette acts on that one and does not ask."
  [dom db ent locals root]
  (let [peek-key (keyword (str "peek-" (name ent)))
        peeked (get locals peek-key)
        ka (:ident (d/key-attr dom ent)) na (d/name-attr dom ent)
        peeked-e (if (some? peeked) (d/entity dom db ent peeked) nil)
        lbl (d/label dom ent)
        here (decode (get locals :cmd ""))
        reset [:assign :cmd ""]]
    (if (nil? here)
      {:at "" :reset reset
       :groups (concat
                 (if (some? peeked-e)
                   [[(str "For “" (get peeked-e (:ident na)) "”")
                     (map (fn [op] (if (= 1 (count (step-order dom ent op)))
                                     ;; nothing left to ask: it acts on the one in the peek
                                     {:key (str "do-" (name op)) :label (op-label dom op)
                                      :term [[:intent op {(d/key-param dom op) peeked}] reset]}
                                     {:key (str "do-" (name op)) :label (str (op-label dom op) "…") :step true
                                      :term [:assign :cmd (encode op [[(d/key-param dom op) peeked]])]}))
                          (filter (fn [op] (some (fn [c] (= peeked (nth c 0))) (step-choices dom db ent op (d/key-param dom op))))
                                  (command-ops dom db ent)))]]
                   [])
                 [[(str "Act on " (String/downcase (:many lbl)))
                   (map (fn [op] {:key (str "do-" (name op)) :label (str (op-label dom op) "…") :step true
                                  :term [:assign :cmd (encode op [])]})
                        (command-ops dom db ent))]]
                 root)}
      (let [op (nth here 0) chosen (nth here 1)
            order (step-order dom ent op)
            done (set (map first chosen))
            todo (filter (fn [p] (not (contains? done p))) order)
            p (first todo)
            n (count order) i (inc (count chosen))
            shown (fn [q v] (or (some (fn [c] (if (= (str (nth c 0)) (str v)) (nth c 1) nil)) (step-choices dom db ent op q)) v))
            crumbs (into [(op-label dom op)] (map (fn [kv] (shown (nth kv 0) (nth kv 1))) chosen))
            last? (= 1 (count todo))
            payload (fn [v] (reduce (fn [m kv] (assoc m (nth kv 0) (nth kv 1))) {p v} chosen))]
        {:at (get locals :cmd)
         :says (str (op-label dom op) ", step " i " of " n ": choose " (if (= p (d/key-param dom op)) "a " "") (param-word dom ent op p))
         :crumbs crumbs
         :placeholder (str "Choose " (if (= p (d/key-param dom op)) "a " "") (param-word dom ent op p))
         :back (if (empty? chosen) reset [:assign :cmd (encode op (butlast chosen))])
         :reset reset
         :groups [[(humanise (param-word dom ent op p))
                   (map (fn [c] (merge {:key (str (nth c 0)) :label (str (nth c 1))}
                                       (if last?
                                         {:term [[:intent op (payload (str (nth c 0)))] reset]}
                                         {:step true :term [:assign :cmd (encode op (conj chosen [p (str (nth c 0))]))]})))
                        (step-choices dom db ent op p))]]}))))

(defn- quick-composer [dom db ent locals]
  (let [op (d/creator dom ent) it (get (:intents dom) op)
        k (keyword (str "qa-" (name ent)))
        outcome (get locals :live/outcome)
        lbl (d/label dom ent)]
    (entry/quick-add {:id (str "quick-add-" (name ent))
                      :label (get it :label (str "New " (String/downcase (:one lbl))))
                      :text (get locals k "") :sigils (sigils dom db ent) :now (now)
                      :on-input [:assign k [:from :value]]
                      :on-text (fn [t] [:assign k t])
                      :on-submit [[:intent (quick-add-op ent) {:text [:live/local k ""]}] [:assign k ""]]
                      ;; when the page reads the line itself, it sends it once
                      ;; with {:text …}; :sent tells it the line became a thing
                      :on-send [:intent (quick-add-op ent) {}]
                      :sent (when (and (= (quick-add-op ent) (:op outcome))
                                       (contains? #{:committed :completed} (:status outcome)))
                              (:seq outcome))
                      :error (when (= :denied (:status outcome)) (:why outcome))})))

(defn- composer
  "Adding belongs to the list: the creating intent's parameters on one line,
   or, when it needs more than two, the press that opens the form. When its
   other parameters are optional, the line says them all (quick add)."
  [dom db ent locals]
  (let [op (d/creator dom ent)
        it (get (:intents dom) op)
        ;; in the order the attributes are declared: the name first, so the
        ;; field leads the line and takes what is left
        ps (sort-by (fn [p] (get (d/attr dom (get (:params it) p)) :order 0)) (keys (get it :params {})))
        lbl (d/label dom ent)
        outcome (get locals :live/outcome)
        dkey (fn [p] (keyword (str "d-" (name op) "-" (name p))))]
    (cond
      (nil? op) nil
      (seq (get it :optional [])) (quick-composer dom db ent locals)
      (> (count ps) 2)
      (part/part :composer {:css "justify-content:flex-end"}
        (controls/styled-button {:tone :accent :weight :solid :on-click [:assign :job "compose"]}
          (get it :label (str (humanise op) " " (String/downcase (:one lbl))))))
      :else
      (part/part :composer {:style "border-top:var(--bw) solid var(--l-subtle)"}
        (map (fn [p]
               (let [a (d/attr dom (get (:params it) p))]
                 (if (some? (:choices a))
                   (controls/picker {:id (str "new-" (name p)) :label (:label a) :value (get locals (dkey p) (nth (first (:choices a)) 0))
                                :options (:choices a) :weight :plain
                                :on-pick (fn [x] [:assign (dkey p) x])})
                   (controls/styled-field {:name (dkey p) :label (str "New " (String/downcase (:one lbl))) :quiet true
                               :value (get locals (dkey p) "")
                               :placeholder (get it :placeholder (str "New " (String/downcase (:one lbl))))
                               :on-input [:assign (dkey p) [:from :value]]
                               :error (when (= :denied (:status outcome)) (:why outcome))}))))
             ps)
        (controls/styled-button {:tone :accent :weight :solid
                     :on-click (into [[:intent op (reduce (fn [m p]
                                                            (let [a (d/attr dom (get (:params it) p))]
                                                              (assoc m p [:live/local (dkey p) (if (some? (:choices a)) (nth (first (:choices a)) 0) "")])))
                                                          {} ps)]]
                                     (map (fn [p] [:assign (dkey p) ""])
                                          (filter (fn [p] (nil? (:choices (d/attr dom (get (:params it) p))))) ps)))}
          "Add")))))

(defn- rows-css
  "The one rule a list adds: its columns, and the width from which they hold
   side by side. Below it, each row keeps its title and wraps the rest."
  [id cols width]
  ;; Plain attribute selectors, not :where(): a measured rule must outrank
  ;; the narrow layout the looks give, some of which carry a sub-selector.
  (str "@container (min-width:" width "px){"
       "[data-shape-rows=" id "]{grid-template-columns:" cols "}"
       "[data-shape-rows=" id "] [data-part=shape-row]{grid-template-columns:subgrid;grid-column:1/-1;padding-block:calc(var(--u)*1.5)}"
       "[data-shape-rows=" id "] [data-part=shape-cells]{display:contents}"
       "[data-shape-rows=" id "] [data-wide-only]{display:flex}"
       "}"))

(def ^:private week-ms (* 7 86400000))

(defn- filter-of
  "How a list may be narrowed by attribute `a`, from what it means, or nil:
   {:key :label :options [[v label] …] :keep (fn [e v now] → bool) :why}."
  [dom db a]
  (let [m (:means a) ident (:ident a) opts (options-of dom db a) lbl (:label a)]
    (cond
      (or (= m :tags) (= m :person) (some? (:ref a)) (some? (:choices a)))
      (if (< (count opts) 2) nil
        {:key (name (:field a)) :label lbl
         :options (into [] (map (fn [o] [(motif/text-of (nth o 0)) (str (nth o 1))]) opts))
         :keep (if (= m :tags)
                 (fn [e v _] (some (fn [y] (= v (motif/text-of y))) (d/tag-set (get e ident))))
                 (fn [e v _] (= v (motif/text-of (get e ident)))))
         :why (cond (= m :tags) (str "those carrying one of its " (count opts) " words")
                    (= m :person) (str "one of " (count opts) " people")
                    :else (str "one of " (count opts)))})

      (and (= m :measure) (some? (:range a)))
      (let [lo (nth (:range a) 0) hi (nth (:range a) 1)
            ts (distinct (map (fn [q] (+ lo (quot (* q (- hi lo)) 4))) [3 2 1]))]
        {:key (name (:field a)) :label lbl
         :options (into [] (map (fn [t] [(str t) (str t " or more")]) ts))
         :keep (fn [e v _] (>= (get e ident lo) (ec.data.codec/parse-integer v)))
         :why (str "a measure from " lo " to " hi ": at least a quarter, a half, three quarters of it")})

      (= m :deadline)
      {:key (name (:field a)) :label lbl
       :options [["overdue" "Overdue"] ["week" "Within a week"] ["none" "No date"]]
       :keep (fn [e v now]
               (let [x (get e ident)]
                 (case v
                   "overdue" (and (some? x) (< x now))
                   "week" (and (some? x) (>= x now) (<= x (+ now week-ms)))
                   "none" (nil? x)
                   true)))
       :why "a deadline: what is late, what is near, what has none"}

      :else nil)))

(defn filters-of
  "What `ent`'s list may be narrowed by: one filter per attribute whose
   meaning says how (a person, a choice, words, a measure on a range, a
   deadline), in the order they are declared, at most four. Its state is
   not among them: that is the tabs."
  [dom db ent]
  (let [sa (d/state-attr dom ent)]
    (into [] (take 4 (filter some?
                             (map (fn [a] (filter-of dom db a))
                                  (filter (fn [a] (not (or (:key a) (= (:ident a) (:ident sa))))) (d/attrs dom ent))))))))

(defn scan
  "Many, in rows whose columns line up. Its state's tabs above, adding below."
  [dom db ent locals]
  (let [tr (trace dom db ent :scan)
        sa (d/state-attr dom ent)
        all-es (d/entities dom db ent)
        ;; narrowing first, so the tabs count what is left
        fs (filters-of dom db ent)
        fkey (fn [f] (keyword (str "filter-" (name ent) "-" (:key f))))
        t-now (now)
        es (reduce (fn [xs f] (let [v (get locals (fkey f))]
                                (if (or (nil? v) (= "" v)) xs (filter (fn [e] ((:keep f) e v t-now)) xs))))
                   all-es fs)
        view-key (keyword (str "view-" (name ent)))
        first-view (if (some? sa) (nth (first (views-of dom sa all-es)) 0) "all")
        view (get locals view-key first-view)
        es-in (if (nil? sa) es (filter (fn [e] (in-view dom sa view e)) es))
        cols (shown tr)
        lead (first (filter (fn [t] (= :tick (:as t))) cols))
        title-t (first (filter (fn [t] (= :title (:as t))) cols))
        rest-ts (filter (fn [t] (not (contains? #{:tick :title} (:as t)))) cols)
        tracks (concat (if (some? lead) [(:col lead)] []) [(:col title-t)] (map :col rest-ts))
        n-tracks (count tracks)
        least (+ (reduce + 0 (map :min (concat (if (some? lead) [lead] []) [title-t] rest-ts)))
                 (* (gap-px :related) (- n-tracks 1))
                 (* 2 16))
        id (str (name ent) "-scan")
        sel-key (keyword (str "sel-" (name ent)))
        peek-key (keyword (str "peek-" (name ent)))
        ka (:ident (d/key-attr dom ent))
        ks (into [] (map (fn [e] (get e ka)) es-in))
        peeked (get locals peek-key)
        at (first (filter (fn [i] (= peeked (nth ks i))) (range (count ks))))
        ctx {:now (now) :sel-key sel-key :peek-key peek-key :job :scan :locals locals}
        row (fn [e]
              (let [k (get e (:ident (d/key-attr dom ent)))
                    title (str (get e (:ident (:attr title-t))))
                    c (assoc ctx :title title)
                    done (and (some? sa) (d/terminal? dom sa (state-now dom sa e)))]
                (part/part :shape-row (merge {:key k :id (str (name ent) "-" k) :facts {:done done}}
                                             (if (some? lead) {:data-lead ""} {})
                                             (if (= k peeked) {:data-peeked "" :aria-current "true"} {}))
                  (if (some? lead) (show dom db lead e k c) nil)
                  (show dom db title-t e k c)
                  (part/part :shape-cells
                    (map (fn [t] (part/part :cell (merge {:data-attr (name (:field (:attr t)))}
                                                         (if (:wide-only t) {:data-wide-only ""} {}))
                                   (show dom db t e k c)))
                         rest-ts)))))
        lbl (d/label dom ent)]
    {:view (part/part :shape {:data-shape id}
             (if (some? sa)
               (controls/tabs {:label (str "Which " (String/downcase (:many lbl))) :value view
                          :tabs (views-of dom sa es)
                          :on-pick (fn [v] [:assign view-key v])})
               nil)
             (if (empty? fs) nil
               (browse/filter-bar
                 {:id (str id "-filters") :label (str "Narrow " (String/downcase (:many lbl)))
                  :shown (count es-in) :of (count (if (nil? sa) all-es (filter (fn [e] (in-view dom sa view e)) all-es)))
                  :filters (into [] (map (fn [f] (let [v (get locals (fkey f))]
                                                   (assoc (select-keys f [:key :label :options])
                                                          :value (if (= "" v) nil v))))
                                         fs))
                  :on-set (fn [k v] [:assign (keyword (str "filter-" (name ent) "-" k)) (if (= "" v) nil v)])
                  :on-clear (into [] (map (fn [f] [:assign (fkey f) nil]) fs))}))
             ;; one of the list in a sheet beside it (browse/peek), holding its inspect screen
             (browse/peek
               {:id (str id "-peek") :label (:one lbl)
                :list (part/part :list
                        (if (empty? es-in)
                          (part/part :empty (part/part :meta (str "No " (String/downcase (:many lbl)) " here.")))
                          (part/part :shape-rows {:data-shape-rows id} (map row es-in)))
                        (composer dom db ent locals))
                :sheet (if (nil? at) nil
                         (:view (inspect dom db ent (assoc locals sel-key peeked :shape/bare true))))
                :at (if (nil? at) 0 (inc at)) :of (count ks)
                :prev (if (and (some? at) (> at 0)) [:assign peek-key (nth ks (dec at))] nil)
                :next (if (and (some? at) (< at (dec (count ks)))) [:assign peek-key (nth ks (inc at))] nil)
                :open [[:assign :job "inspect"] [:assign sel-key peeked] [:assign peek-key nil]]
                :close [:assign peek-key nil]}))
     :trace tr
     :filters (into [] (map (fn [f] {:label (:label f) :why (:why f)}) fs))
     :css (rows-css id (join " " tracks) least)
     :measure {:tracks (into [] tracks) :least least
               :parts (into [] (map (fn [t] {:label (:label (:attr t)) :min (:min t)}) (concat (if (some? lead) [lead] []) [title-t] rest-ts)))}}))

(defn triage
  "Many, in columns by the state of their life. A card's next move takes it on."
  [dom db ent locals]
  (let [tr (trace dom db ent :triage)
        sa (d/state-attr dom ent)
        es (d/entities dom db ent)
        lc (d/lifecycle dom sa)
        ctx {:now (now) :sel-key (keyword (str "sel-" (name ent))) :job :triage :locals locals}
        title-t (first (filter (fn [t] (= :title (:as t))) tr))
        marks (filter (fn [t] (contains? #{:initials :badge :figure :when} (:as t))) tr)
        mover (first (filter (fn [op] (= (:lifecycle sa) (get (get (:intents dom) op) :moves-to))) (sort (keys (:intents dom)))))
        help-id (str (name ent) "-carry-help")
        card (fn [e]
               (let [k (get e (:ident (d/key-attr dom ent)))
                     title (str (get e (:ident (:attr title-t))))
                     c (assoc ctx :title title)
                     here (state-now dom sa e)
                     mv (first (d/moves-from dom sa here))
                     ;; the places this card may go: the declared moves from here
                     tos (distinct (map (fn [ft] (nth ft 1)) (filter (fn [ft] (= here (nth ft 0))) (vals (:moves lc)))))]
                 (part/part :board-card (merge {:key k}
                                               (if (some? mover)
                                                 {:data-carry "" :tabindex "0" :aria-roledescription "card"
                                                  :aria-label title :aria-describedby help-id
                                                  :data-to (join " " (map name tos))}
                                                 {}))
                   (if (some? mover) [:input {:type "hidden" :data-commit "" :value "" :on-change (term dom mover k {})}] nil)
                   [:span {:data-label ""} (show dom db title-t e k c)]
                   (part/part :spread
                     (part/part :inline (map (fn [t] (show dom db t e k c)) marks))
                     (if (some? mv)
                       (controls/styled-button {:size :sm :weight :plain :on-click (term dom (nth mv 0) k {})
                                    :aria-label (str (humanise (nth mv 1)) " " title)}
                         (str (humanise (nth mv 1)) " →"))
                       nil)))))]
    {:view (part/part :shape {:data-shape (str (name ent) "-triage")}
             (if (some? mover)
               [:p {:id help-id :hidden true}
                "Press Space to lift. Left and Right choose a column it may go to; Space drops it there; Escape puts it back."]
               nil)
             (part/part :board (merge {:data-scrolls ""} (if (some? mover) {:fold [[:drop]]} {}))
               (map (fn [s]
                      (let [in (filter (fn [e] (= s (state-now dom sa e))) es)]
                        (part/part :board-col {:aria-label (humanise s) :data-drop (name s)}
                          (part/part :spread
                            (part/part :caption (humanise s))
                            (part/part :count (str (count in))))
                          (map card in))))
                    (:states lc))))
     :trace tr :css "" :measure {}}))

(defn- term-row [label body] [(part/part :term label) (part/part :desc body)])

(defn inspect
  "One, all of it: its name, where it is in its life and the next move, what
   it says, what it refers to, and its prose at reading measure."
  [dom db ent locals]
  (let [tr (trace dom db ent :inspect)
        es (d/entities dom db ent)
        ka (:ident (d/key-attr dom ent))
        sel-key (keyword (str "sel-" (name ent)))
        k (get locals sel-key (get (first es) ka))
        e (or (d/entity dom db ent k) (first es))
        k (get e ka)
        na (d/name-attr dom ent)
        title (str (get e (:ident na)))
        ctx {:now (now) :sel-key sel-key :title title :job :inspect :locals locals}
        sa (d/state-attr dom ent)
        at (fn [as] (filter (fn [t] (= as (:as t))) tr))
        hist (d/history dom db ent k)
        others (filter (fn [t] (not (contains? #{:hidden :heading :key :rail :ref :prose} (:as t)))) tr)
        lbl (d/label dom ent)]
    {:view (part/part :shape {:data-shape (str (name ent) "-inspect")}
             (part/part :section
               (if (:shape/bare locals) nil
                (part/part :spread
                 (controls/picker {:id (str "which-" (name ent)) :label (str "Which " (String/downcase (:one lbl)))
                              :value k :weight :plain
                              :options (map (fn [x] [(get x ka) (str (get x (:ident na)))]) es)
                              :on-pick (fn [x] [:assign sel-key x])})
                 (part/part :code k)))
               ;; the name as the trace decided it: edited where it is when an intent writes it
               (let [h (first (at :heading))]
                 (if (some? h) (show dom db h e k ctx) (part/part :title title)))
               (if (some? sa)
                 (let [s (state-now dom sa e) mvs (d/moves-from dom sa s) lc (d/lifecycle dom sa)]
                   (part/part :rail
                     (part/part :cluster {:aria-label "Where it is" :style "gap:var(--g-tight)"}
                       (map (fn [x] (controls/styled-badge (merge {:tone (if (= x s) :accent :neutral) :weight :soft}
                                                       (if (= x s) {:aria-current "step"} {}))
                                      (humanise x)))
                            (:states lc)))
                     (part/part :inline
                       (map-indexed (fn [i mv]
                                      (controls/styled-button {:tone (if (= i 0) :accent :neutral) :weight (if (= i 0) :solid :plain)
                                                   :on-click (term dom (nth mv 0) k {})}
                                        (humanise (nth mv 1))))
                                    mvs))))
                 nil))
             (part/part :panel
               (part/part :terms
                 (apply concat (map (fn [t] (term-row (:label (:attr t)) (show dom db t e k ctx))) others))))
             (map (fn [t]
                    (let [a (:attr t) re (d/entity dom db (:ref a) (get e (:ident a)))]
                      (if (nil? re) nil
                        (part/part :section
                          (part/part :heading (str (:label a) ": " (get re (:ident (d/name-attr dom (:ref a))))))
                          (part/part :terms
                            (apply concat
                              (map (fn [rt] (term-row (:label (:attr rt)) (show dom db rt re (get re (:ident (d/key-attr dom (:ref a)))) ctx)))
                                   (filter (fn [rt] (not (contains? #{:hidden :heading :key} (:as rt))))
                                           (map (fn [ra] (assoc (decide dom db ra :inspect) :attr ra)) (d/attrs dom (:ref a)))))))))))
                  (at :ref))
             (map (fn [t] (if (nil? (get e (:ident (:attr t)))) nil
                            (part/part :section (part/part :heading (:label (:attr t))) (show dom db t e k ctx))))
                  (at :prose))
             (if (empty? hist) nil
               (part/part :section
                 (part/part :heading "History")
                 (time/timeline {:label (str "History of " title) :events (take 8 (events dom hist (now)))}))))
     :trace tr :css "" :measure {}}))

(defn- said
  "A value from a history as a person reads it: a time as its day and hour."
  [a v]
  (if (and (= :instant (:type a)) (int? v))
    (let [day 86400000 mins (quot (mod v day) 60000)]
      (str (entry/shown-date (entry/civil-from-days (quot v day))) ", "
           (entry/pad2 (quot mins 60)) ":" (entry/pad2 (mod mins 60)) " UTC"))
    v))

(defn events
  "A history as timeline events: a creation as one, each later change as its own."
  [dom hist at]
  (mapcat (fn [row]
            (let [made (every? (fn [c] (nil? (:was c))) (:changes row))
                  ago (if (some? (:at row)) (relative (:at row) at) nil)
                  by (:by row)]
              (if (and made (> (count (:changes row)) 2))
                [{:what (if (some? (:intent row)) (str "Created by " (name (:intent row))) "Created") :by by :when ago}]
                (map (fn [c] {:what (:label (:attr c)) :from (said (:attr c) (:was c)) :to (said (:attr c) (:value c)) :by by :when ago})
                     (:changes row)))))
          hist))

(defn side-by-side
  "A few, side by side: one row per attribute, one column per chosen thing;
   measures as bars on one scale, so a longer bar is a larger value."
  [dom db ent locals]
  (let [es (d/entities dom db ent)
        ka (:ident (d/key-attr dom ent))
        na (d/name-attr dom ent)
        ck (keyword (str "cmp-" (name ent)))
        all-keys (map (fn [e] (get e ka)) es)
        chosen (let [v (get locals ck)]
                 (if (nil? v) (into [] (take 3 all-keys))
                   (into [] (filter (fn [x] (not (= "" x))) (String/split (str v) ",")))))
        picked (filter (fn [e] (some (fn [x] (= x (get e ka))) chosen)) es)
        ctx {:now (now) :job :compare}
        rows (filter (fn [a] (not (or (:key a) (= :name (:means a)) (= :prose (:means a))))) (d/attrs dom ent))
        top (fn [a] (reduce max 1 (map (fn [e] (or (get e (:ident a)) 0)) picked)))
        cell (fn [a e]
               (let [v (get e (:ident a)) m (:means a)]
                 (cond
                   (nil? v) (part/part :meta "—")
                   (and (contains? #{:measure :quantity} m) (some? (:range a)))
                   (controls/bar {:label (str (:label a) " of " (get e (:ident na))) :value v
                                  :min (nth (:range a) 0) :max (nth (:range a) 1)})
                   (contains? #{:amount :measure :quantity} m)
                   (controls/bar {:label (str (:label a) " of " (get e (:ident na))) :value v :max (top a)})
                   (some? (:lifecycle a)) (controls/styled-badge {} (humanise (state-now dom a e)))
                   (some? (:choices a)) (controls/styled-badge {} (label-of (:choices a) v))
                   (some? (:ref a)) (part/part :meta (label-of (options-of dom db a) v))
                   (and (= :deadline m) (some? (:while a)) (some? (d/state-attr dom ent))
                        (not (contains? (set (:while a)) (state-now dom (d/state-attr dom ent) e))))
                   (part/part :meta "—")
                   (contains? #{:moment :deadline} m) (part/part :when (relative v (:now ctx)))
                   :else (part/part :meta (str v)))))
        tr (into [] (map (fn [a] {:attr a :as (cond (contains? #{:measure :quantity :amount} (:means a)) :bar
                                                    (or (some? (:lifecycle a)) (some? (:choices a))) :badge
                                                    :else :text)
                                  :why (cond (and (contains? #{:measure :quantity} (:means a)) (some? (:range a)))
                                             (str "a measure: a bar on its own range, " (nth (:range a) 0) " to " (nth (:range a) 1) ", shared by every column")
                                             (contains? #{:measure :quantity :amount} (:means a))
                                             "an amount: bars on one scale, the largest chosen filling it"
                                             :else "said as it is, so the row reads across")})
                         rows))]
    {:view (part/part :shape {:data-shape (str (name ent) "-compare")}
             (part/part :compare
               (part/part :cluster {:role "group" :aria-label "Which to compare" :style "gap:var(--g-tight)"}
                 (map (fn [e]
                        (let [k (get e ka) on (some (fn [x] (= x k)) chosen)
                              then (if on (filter (fn [x] (not (= x k))) chosen) (conj chosen k))]
                          (controls/styled-button {:size :sm :weight (if on :soft :plain) :aria-pressed (if on "true" "false")
                                       :on-click [:assign ck (join "," then)]}
                            (if on (str "✓ " (get e (:ident na))) (get e (:ident na))))))
                      es))
               (if (empty? picked)
                 (part/part :empty (part/part :meta "Choose two or more to compare."))
                 (part/part :scroll
                   (part/part :matrix {:aria-label "Compared"}
                     [:thead [:tr (part/part :axis "")
                              (map (fn [e] (part/part :axis {:scope "col" :style "white-space:normal;min-width:calc(var(--u)*36)"}
                                             (str (get e (:ident na)))))
                                   picked)]]
                     [:tbody (map (fn [a] [:tr (part/part :axis {:scope "row"} (:label a))
                                           (map (fn [e] (part/part :slot (cell a e))) picked)])
                                  rows)])))))
     :trace tr :css "" :measure {}}))

(defn compose
  "A new one, from the intent that creates it, asked one parameter at a time
   (entry/steps) and then reviewed: each parameter is asked with the part
   the attribute it fills calls for, a typed answer is checked by the domain
   before the next question, and the intent is the one loud press."
  [dom db ent locals]
  (let [op (d/creator dom ent)
        it (get (:intents dom) op)
        dkey (fn [p] (keyword (str "d-" (name op) "-" (name p))))
        at-key (keyword (str "d-" (name op) "-at"))
        outcome (get locals :live/outcome)
        optional (set (get it :optional []))
        filled (fn [p] (let [t (get (:params it) p) a (d/attr dom t)]
                         ;; a key of another entity fills the reference to it
                         (if (:key a) (first (filter (fn [x] (= (:entity a) (:ref x))) (d/attrs dom ent))) a)))
        ps (sort-by (fn [p] (get (filled p) :order 0)) (keys (get it :params {})))
        tr (into [] (map (fn [p]
                           (let [a (filled p) opts (options-of dom db a) n (count opts)]
                             (assoc (cond (or (some? (:choices a)) (some? (:ref a)))
                                          (if (and (some? (:choices a)) (all-in-sight? opts))
                                            {:as :choice :why (str (name op) " takes one of " n ": " (sight-words opts))}
                                            {:as :picker :why (str (name op) " takes one of " n
                                                                   (if (some? (:choices a)) (str ": " (sight-words opts)) ": a picker"))})
                                          (= :prose (:means a))
                                          {:as :prose :why (str (name op) " takes prose: words, and the people and things they point at")}
                                          :else {:as :field :why (str (name op) " takes text"
                                                                      (if (some? (:length a)) (str " of " (nth (:length a) 0) " to " (nth (:length a) 1) " characters") ""))})
                                    :attr a :param p)))
                         ps))
        lbl (d/label dom ent)
        title (get it :label (str "New " (String/downcase (:one lbl))))
        answer (fn [t] (let [v (get locals (dkey (:param t)))] (if (= "" v) nil v)))
        ;; what the domain says of a typed answer: nil when it holds
        refusal (fn [t] (let [v (answer t)]
                          (if (or (nil? v) (not (contains? #{:field :prose} (:as t)))) nil
                            (let [r (d/coerce dom (d/attr dom (get (:params it) (:param t))) v)]
                              (if (and (map? r) (contains? r :refused)) (:refused r) nil)))))
        needed (fn [t] (not (contains? optional (:param t))))
        open-i (first (filter some? (map-indexed (fn [i t] (if (or (some? (refusal t)) (and (needed t) (nil? (answer t)))) i nil)) tr)))
        asked (ec.data.codec/parse-integer (str (get locals at-key "0")))
        at (if (nil? open-i) (min asked (count tr)) (min asked open-i))
        go (fn [i] [:assign at-key (str i)])
        next-id (str "compose-" (name ent) "-next")
        said (fn [t] (let [v (answer t)]
                       (cond (nil? v) nil
                             (contains? #{:choice :picker} (:as t)) (label-of (options-of dom db (:attr t)) (if (keyword? (nth (first (options-of dom db (:attr t))) 0)) (keyword v) v))
                             (= :prose (:as t)) (edit/plain v (atoms-of dom db ent))
                             :else v)))
        step-of
        (fn [i t]
          (let [p (:param t) a (:attr t) opts (options-of dom db a) v (answer t) k (dkey p)]
            {:key (name p) :label (:label a) :optional (contains? optional p) :says (said t) :to (go i)
             :ready (or (contains? optional p) (some? v) (= :field (:as t)) (= :prose (:as t)))
             :next (if (= :field (:as t)) [[:assign k [:from :value]] (go (inc i))] (go (inc i)))
             :from (if (= :field (:as t)) (str "f-" (name k)) nil)
             :body (case (:as t)
                     :choice (controls/choice {:label (:label a) :value (if (nil? v) nil (if (keyword? (nth (first opts) 0)) (keyword v) v))
                                          :options opts :on-pick (fn [x] [:assign k (motif/text-of x)])})
                     :picker (controls/picker {:id (str "new-" (name p)) :label (:label a) :value v :options opts
                                          :on-pick (fn [x] [:assign k (motif/text-of x)])})
                     :prose (edit/editable {:id (str "new-" (name p)) :label (:label a) :as :prose :value (or v "")
                                            :atoms (atoms-of dom db ent)
                                            :max (if (some? (:length a)) (nth (:length a) 1) nil)
                                            :on-save [:assign k [:from :value]]})
                     (controls/styled-field {:name k :label (:label a) :quiet true :value (or v "") :enter next-id
                                 :error (refusal t)
                                 :placeholder (if (some? (:length a)) (str (nth (:length a) 0) " to " (nth (:length a) 1) " characters") "")}))}))
        payload (reduce (fn [m t] (let [v (answer t)] (if (nil? v) m (assoc m (:param t) v)))) {} tr)
        clear (into [[:assign at-key nil]] (map (fn [t] [:assign (dkey (:param t)) nil]) tr))]
    {:view (part/part :shape {:data-shape (str (name ent) "-compose")}
             (part/part :panel {:style "max-width:calc(var(--u)*150)"}
               (entry/steps {:id (str "compose-" (name ent)) :title title :at at
                             :steps (into [] (map-indexed step-of tr))
                             :back (go (max 0 (dec at)))
                             :close (into [[:assign :job "scan"]] clear)
                             :send (into [[:intent op payload] [:assign :job "scan"]] clear)
                             :send-label (humanise op)
                             :error (when (and (= :denied (:status outcome)) (= at (count tr))) (:why outcome))})))
     :trace tr :css "" :measure {}}))

(def jobs
  "The jobs a domain's entity can be shown for, and which it supports."
  [[:scan "Scan"] [:triage "Triage"] [:inspect "Inspect"] [:compare "Compare"] [:compose "Compose"]])

(defn supports?
  [dom ent job]
  (cond (= job :triage) (some? (d/state-attr dom ent))
        (= job :compose) (some? (d/creator dom ent))
        (= job :compare) true
        :else true))

(defn screen
  "The screen for `job`: one of scan, triage, inspect, compose."
  [dom db ent job locals]
  (case job
    :triage (triage dom db ent locals)
    :inspect (inspect dom db ent locals)
    :compose (compose dom db ent locals)
    :compare (side-by-side dom db ent locals)
    (scan dom db ent locals)))
