; ui/patterns/navigation/browse.bl — motifs for seeing many, and one of them.
;
; This family holds peek; the table, sortable, outline, filter bar, agenda,
; swimlanes and grid editing join it.
;
; ── Peek: one of many, beside the many ──────────────────────────────────
;
; A list, and the one chosen from it in a sheet beside it, without leaving
; the list. J and K move to the next and previous, and the sheet follows;
; Escape closes it; "Open" goes to the whole page. Where there is no room
; beside (a phone), the sheet rises from the bottom over the list.
;
; The sheet holds whatever it is given: ui.internal.projection gives it the inspect
; screen of the chosen entity, so a shape sits inside a motif (nesting rule
; 4). The motif is given terms, never a domain:
;
;   (peek {:id "tasks" :label "Task" :list view :sheet view-or-nil
;          :at 2 :of 3 :prev term :next term :close term :open term})

(ns ui.patterns.navigation.browse
  (:require [ui.style :as look]
            [ui.catalog :as part]
            [ui.components.controls :as controls]
            [ui.patterns :as motif]))

(def ^:private motif-kinds motif/keyed)

;; ── a table, a list in your order ───────────────────────────────────

;; ── a table you can sort and select ─────────────────────────────────

(look/deflook :table-wrap "A table and what can be done to its chosen rows." {:flow :stack :gap :related :css "min-width:0"})
(look/deflook :table-scroll {:surface :surface :radius :surface :line :subtle :depth 1 :css "overflow:auto;max-width:100%"})
(look/deflook :table :tag :table {:type :body :css "border-collapse:separate;border-spacing:0;width:100%;font-variant-numeric:tabular-nums"})
(look/deflook :th :tag :th
  {:type :small :ink :text-3 :pad [2 3] :line-b :normal :surface :surface
   :css "text-align:left;font-weight:500;white-space:nowrap;position:sticky;top:0;z-index:1"
   [:sub "[data-num]"] {:css "text-align:right"}})
(look/deflook :td :tag :td
  {:pad [2 3] :line-b :subtle :ink :text-2 :css "vertical-align:middle"
   [:sub "[data-num]"] {:css "text-align:right;color:var(--i-text)"}
   [:sub "[data-lead]"] {:ink :text}})
(look/deflook :tr :tag :tr
  {:css "transition:background var(--m-fast) var(--m-ease)"
   [:sub ":hover > td"] {:surface :hover}
   [:sub "[aria-selected=true] > td"] {:css "background:color-mix(in oklab,var(--i-accent) 10%,transparent)"}
   [:sub ":last-child > td"] {:line-b :none}})
(look/deflook :sort "A column heading that sorts by it." :is :pressable :tag :button
  {:flow :inline :gap 1 :align :center :type :small :ink :text-3 :pad [0.5 1] :radius :control
   :css "background:none;border:0;font:inherit;font-weight:500;margin:0 calc(var(--u)*-1)"
   [:on :current] {:ink :text}})
(look/deflook :bulk "What can be done to the chosen rows." :region true
  {:flow :row :gap :related :align :center :pad [2 3] :radius :surface :surface :raised :line :normal :depth 2
   :css "flex-wrap:wrap;animation:loom-rise var(--m-fast) var(--m-ease)"})

;; ── a list in an order you choose ───────────────────────────────────

(look/deflook :sortable "Rows whose order is yours to change." :role "list"
  {:flow :stack :gap 0 :surface :surface :radius :surface :line :subtle :depth 1 :css "overflow:hidden"})
(look/deflook :sort-row :role "listitem"
  {:flow :row :gap :related :align :center :pad [2 3] :line-b :subtle :surface :surface
   :css "position:relative;transition:transform .18s cubic-bezier(.2,.8,.2,1),box-shadow .18s;touch-action:pan-y"
   [:sub ":last-child"] {:line-b :none}
   [:sub "[data-lifted]"] {:depth 3 :css "z-index:2;transition:box-shadow .18s;background:var(--s-raised)"}})
(look/deflook :handle "Hold to move." :is :pressable :tag :button
  {:w 8 :h 8 :radius :control :ink :text-3 :css "display:grid;place-items:center;background:none;border:0;padding:0;cursor:grab;touch-action:none;flex:none"
   [:touch] {:w 11 :h 11}})
(look/deflook :ordinal :tag :span {:type :data :ink :text-3 :css "min-width:2ch;text-align:right;font-variant-numeric:tabular-nums"})


;; ── kinds ───────────────────────────────────────────────────────────

(look/deflook :peek "A list, and the one chosen from it beside it." {:container true :css "min-width:0"})
(look/deflook :peek-layout
  {:css "display:grid;grid-template-columns:minmax(0,1fr);gap:var(--g-group);align-items:start;min-width:0"
   ;; the row being looked at, whichever list drew it
   [:sub " [data-peeked]"] {:css "background:var(--s-selected);box-shadow:inset 3px 0 0 var(--i-accent)"}
   [:at 720 :sub "[data-peeking]"] {:css "grid-template-columns:minmax(0,1fr) minmax(0,1.15fr)"}})
(look/deflook :peek-list "The many: measured as its own column." {:container true :css "min-width:0"})
(look/deflook :peek-sheet "The one chosen, in a sheet." :tag :aside :region true
  {:flow :stack :gap :related :pad [3 4 5] :surface :raised :line :subtle :depth 3 :radius :surface
   ;; on a phone: a sheet risen from the bottom, over the list
   :css "position:fixed;inset:auto 0 0 0;z-index:35;max-height:82vh;overflow:auto;border-bottom-left-radius:0;border-bottom-right-radius:0;animation:loom-rise var(--m-slow) var(--m-ease);overscroll-behavior:contain"
   [:sub "::before"] {:css "content:'';align-self:center;width:calc(var(--u)*10);height:4px;border-radius:2px;background:var(--l-strong);margin-bottom:calc(var(--u)*1)"}
   ;; a wide screen never gets a sheet fixed to its bottom: in a narrow
   ;; column the one chosen opens under the list, in the flow
   [:screen 720] {:css "position:relative;inset:auto;z-index:auto;max-height:none;border-radius:var(--r-surface);animation:loom-pop var(--m-fast) var(--m-ease)"}
   [:screen 720 :sub "::before"] {:css "display:none"}
   ;; with room beside the list: a column that stays in view as the list scrolls
   [:at 720] {:css "position:sticky;top:calc(var(--u)*4);inset:auto;z-index:auto;max-height:calc(100vh - var(--u)*8);border-radius:var(--r-surface);animation:loom-pop var(--m-fast) var(--m-ease)"}
   [:at 720 :sub "::before"] {:css "display:none"}})
(look/deflook :peek-head "Where it is among the many, and the ways on."
  {:flow :row :gap :related :align :center :justify :between :css "flex-wrap:wrap"})


;; ── the part ────────────────────────────────────────────────────────

(defn- step
  "A move to the previous or next one: pressed by its keys, there but
   unpressable at either end."
  [what lbl term sign & ks]
  (controls/styled-button (apply motif/keyed
                     (merge {:weight :plain :size :sm :aria-label (str what " " (String/downcase lbl))}
                            (if (nil? term) {:aria-disabled "true" :facts {:disabled true}} {:on-click term}))
                     ks)
    sign))

(def ^:private peek-items
  [["Prove every paint at 4.5:1" "Grace Hopper · priority 60 · due tomorrow"]
   ["Carry the fold as data" "Katherine Johnson · priority 40 · due in 3 days"]
   ["Say distance as a relationship" "Margaret Hamilton · priority 70 · late by 10 h"]])

(defn- peek-demo
  "Peek over three tasks with the `i`th open (nil: none); `move` makes the
   term that opens another (nil: a picture, nothing pressable)."
  [id i move]
  (let [press (fn [j] (if (nil? move) nil (move j)))]
    {:id id :label "Task"
     :list (part/part :list
             (part/part :rows
               (map-indexed (fn [j it]
                              (part/part :row (merge {:key (str j)} (if (= i j) {:data-peeked "" :aria-current "true"} {}))
                                (part/part :entry (if (nil? move) {} {:on-click (press j)}) (nth it 0))))
                            peek-items)))
     :sheet (if (nil? i) nil
              (part/part :group
                (part/part :title (nth (nth peek-items i) 0))
                (part/part :meta (nth (nth peek-items i) 1))))
     :at (if (nil? i) 0 (inc i)) :of (count peek-items)
     :prev (if (and (some? i) (> i 0)) (press (dec i)) nil)
     :next (if (and (some? i) (< i (dec (count peek-items)))) (press (inc i)) nil)
     :close (if (nil? move) nil [:assign :try/peek nil])}))

(part/defpart peek
  "One of many in a sheet beside the many. J and K move, Escape closes, Open goes to its page; on a phone the sheet rises from the bottom."
  {:kind :peek :family "Browse"
   :sample [(peek-demo "peek-sample" 0 nil)]
   :try (fn [locals]
          (let [at (get locals :try/peek nil)
                i (if (nil? at) nil (ec.data.codec/parse-integer (str at)))]
            (peek (peek-demo "peek-try" i (fn [j] [:assign :try/peek (str j)])))))}
  [opts]
  (let [id (get opts :id "peek")
        sheet (:sheet opts)
        lbl (get opts :label "Item")]
    (part/part :peek {:id id}
     (part/part :peek-layout (if (some? sheet) {:data-peeking ""} {})
      (part/part :peek-list (:list opts))
      (if (nil? sheet) nil
        (part/part :peek-sheet {:aria-label (str lbl " " (:at opts) " of " (:of opts))}
          (part/part :peek-head
            (part/part :caption {:aria-live "polite"} (str lbl " " (:at opts) " of " (:of opts)))
            (part/part :inline {:style "gap:var(--g-tight)"}
              (step "Previous" lbl (:prev opts) "↑" "k" "ArrowUp")
              (step "Next" lbl (:next opts) "↓" "j" "ArrowDown")
              (if (some? (:open opts))
                (controls/styled-button (motif/keyed {:weight :soft :size :sm :on-click (:open opts)} "o") "Open")
                nil)
              (controls/styled-button (motif/keyed {:weight :plain :size :sm :aria-label "Close" :on-click (:close opts)} "Escape")
                "×")))
          sheet
          (motif/hints [["J" "K" "move"] ["O" "open"] ["Esc" "close"]])))))))

;; ── data table ──────────────────────────────────────────────────────

(defn- check-term [on-select chosen k]
  (on-select (motif/join-keys (motif/toggle chosen k))))

(part/defpart table
  "Rows you can sort and choose. A heading sorts by its column and says which way; a box chooses a row, shift-click a run of them, the top box all or none. What can be done to the chosen rows appears above them."
  {:kind :table-wrap :family "Browse"
   :sample [{:label "Services" :columns [{:key :name :label "Name"} {:key :p99 :label "p99 ms" :num true}]
             :rows [{:key "a" :cells {:name "Search" :p99 340}} {:key "b" :cells {:name "Payments" :p99 1280}}]}]
   :try (fn [locals]
          (let [rows [{:key "s1" :cells {:name "Payments API" :team "Ledger" :p99 1280 :errors 4.2 :state "Degraded"}}
                      {:key "s2" :cells {:name "Search" :team "Discovery" :p99 340 :errors 0.3 :state "Healthy"}}
                      {:key "s3" :cells {:name "Email delivery" :team "Messaging" :p99 2210 :errors 1.1 :state "Slow"}}
                      {:key "s4" :cells {:name "Identity" :team "Platform" :p99 95 :errors 0.0 :state "Healthy"}}
                      {:key "s5" :cells {:name "Checkout" :team "Ledger" :p99 610 :errors 0.8 :state "Healthy"}}
                      {:key "s6" :cells {:name "Media" :team "Studio" :p99 450 :errors 0.2 :state "Healthy"}}]
                sort-col (keyword (get locals :try/sort "p99"))
                desc (= "desc" (get locals :try/dir "desc"))
                sorted (sort-by (fn [r] (get (:cells r) sort-col)) rows)
                sorted (if desc (reverse sorted) sorted)]
            (table {:label "Services" :id "table-try"
                    :columns [{:key :name :label "Service" :lead true} {:key :team :label "Team"}
                              {:key :p99 :label "p99 (ms)" :num true} {:key :errors :label "Errors %" :num true}
                              {:key :state :label "State"}]
                    :rows sorted
                    :sort [sort-col (if desc :desc :asc)]
                    :on-sort (fn [col] [[:assign :try/sort (name col)]
                                        [:assign :try/dir (if (and (= col sort-col) desc) "asc" "desc")]])
                    :chosen (motif/split-keys (get locals :try/chosen ""))
                    :on-select (fn [s] [:assign :try/chosen s])
                    :select-term [:assign :try/chosen [:from :value]]
                    :actions [["Silence alerts" [:assign :try/chosen ""]] ["Page on-call" [:assign :try/chosen ""]]]})))}
  [opts]
  (let [cols (get opts :columns [])
        rows (get opts :rows [])
        chosen (get opts :chosen [])
        on-select (get opts :on-select)
        all (map :key rows)
        n (count (filter (fn [k] (some (fn [x] (= x k)) chosen)) all))
        sort-col (nth (get opts :sort [nil :asc]) 0)
        dir (nth (get opts :sort [nil :asc]) 1)]
    (part/part :table-wrap {:data-ranges ""}
      (if (some? (:select-term opts)) (motif/commit-input (:select-term opts)) nil)
      (if (and (some? on-select) (> n 0))
        (part/part :bulk {:aria-label "Chosen rows"}
          (part/part :label {:as :span} (str n " chosen"))
          (part/part :inline {:style "gap:var(--g-tight);flex-wrap:wrap"}
            (map (fn [a] (controls/styled-button {:size :sm :weight :soft :on-click (nth a 1)} (nth a 0))) (get opts :actions [])))
          (controls/styled-button {:size :sm :weight :plain :on-click (on-select "")} "Clear"))
        nil)
      (part/part :table-scroll
        (part/part :table {:aria-label (get opts :label "")}
          [:thead
           [:tr
            (if (some? on-select)
              (part/part :th {:style "width:1%"}
                ;; some chosen is neither all nor none: the box says "mixed"
                (let [box (controls/check {:label (if (= n (count all)) "Choose none" "Choose all")
                                      :facts {:checked (= n (count all))}
                                      :on-click (on-select (if (= n (count all)) "" (motif/join-keys all)))})]
                  (if (and (> n 0) (< n (count all)))
                    (assoc box 1 (assoc (nth box 1) :aria-checked "mixed" :data-mixed ""))
                    box)))
              nil)
            (map (fn [c]
                   (let [here (= sort-col (:key c))]
                     (part/part :th (merge {:scope "col"}
                                           (if (:num c) {:data-num ""} {})
                                           (if here {:aria-sort (if (= dir :desc) "descending" "ascending")} {}))
                       (if (some? (:on-sort opts))
                         (part/part :sort {:type "button" :facts {:current here} :on-click (motif/call (:on-sort opts) (:key c))}
                           (:label c) (motif/glyph (if here (if (= dir :desc) :down :up) :both)))
                         (:label c)))))
                 cols)]]
          [:tbody
           (map (fn [r]
                  (let [k (:key r) on (some (fn [x] (= x k)) chosen)]
                    (part/part :tr {:key k :aria-selected (if on "true" "false")}
                      (if (some? on-select)
                        (part/part :td (controls/check {:label (str "Choose " (get (:cells r) (:key (first cols))))
                                                   :facts {:checked (= true on)} :data-range k
                                                   :on-click (check-term on-select chosen k)}))
                        nil)
                      (map (fn [c] (part/part :td (merge (if (:num c) {:data-num ""} {}) (if (:lead c) {:data-lead ""} {}))
                                     (str (get (:cells r) (:key c)))))
                           cols))))
                rows)])))))

;; ── sortable list ───────────────────────────────────────────────────

(part/defpart sortable
  "A list whose order is yours. Drag the grip, or focus it and press Space, then Up and Down, then Space; Escape puts it back. A screen reader hears each position."
  {:kind :sortable :family "Browse"
   :fold [[:reorder]]
   :sample [{:label "Steps" :items [["a" "First"] ["b" "Second"] ["c" "Third"]]}]
   :try (fn [locals]
          (let [all {"g1" "Oat milk" "g2" "Sourdough" "g3" "Lemons" "g4" "Chickpeas" "g5" "Basil"}
                order (let [o (motif/split-keys (get locals :try/order ""))] (if (empty? o) ["g1" "g2" "g3" "g4" "g5"] o))]
            (sortable {:label "Shopping order" :items (map (fn [k] [k (get all k) "aisle"]) order)
                       :on-order [:assign :try/order [:from :value]]})))}
  [opts]
  (let [items (get opts :items [])
        n (count items)]
    (part/part :sortable {:fold [[:reorder]] :aria-label (get opts :label "")}
      (if (some? (:on-order opts)) (motif/commit-input (:on-order opts)) nil)
      (map-indexed (fn [i it]
                     (part/part :sort-row {:key (nth it 0) :data-item (nth it 0)}
                       (part/part :handle {:type "button" :data-handle ""
                                           :aria-label (str "Move " (nth it 1) ", position " (inc i) " of " n)}
                         (get motif/drawn :grip))
                       (part/part :ordinal (str (inc i)))
                       [:span {:data-label "" :style "flex:1;min-width:0"} (nth it 1)]
                       (if (> (count it) 2) (part/part :hint {:as :span} (nth it 2)) nil)))
                   items))))

;; ── a filter bar: what the many are narrowed to ─────────────────────
;
; One picker per thing the many may be narrowed by, each saying what it
; holds ("Owner: Grace Hopper", or "Any owner"), how many are left of how
; many, and one press that clears them all. The motif is given filters and
; terms; ui.internal.projection derives the filters from what each attribute means.
;
;   (filter-bar {:id "tasks-filters" :label "Narrow tasks" :shown 2 :of 4
;                :filters [{:key "owner" :label "Owner" :value nil :options [[v label] …]} …]
;                :on-set (fn [key value] term) :on-clear term})

(look/deflook :filter-bar "What the many are narrowed to: a choice per thing they may be narrowed by."
  {:flow :wrap :gap :tight :align :center :css "min-width:0"})
(look/deflook :filter-count "How many are left of how many." :tag :span
  {:type :small :ink :text-3 :css "font-variant-numeric:tabular-nums;margin-left:auto;white-space:nowrap"})

(part/defpart filter-bar
  "Narrow many by what they hold: a picker per thing, each saying its choice, a count of what is left, and one press to clear."
  {:kind :filter-bar :family "Browse"
   :sample [{:id "fb-sample" :label "Narrow tasks" :shown 2 :of 4
             :filters [{:key "owner" :label "Owner" :value "grace" :options [["ada" "Ada Lovelace"] ["grace" "Grace Hopper"]]}
                       {:key "due" :label "Due" :value nil :options [["overdue" "Overdue"] ["week" "Within a week"]]}]}]
   :try (fn [locals]
          (let [rows [["Derive hover" "ada" "overdue"] ["Prove every paint" "grace" "week"]
                      ["Carry the fold" "katherine" "week"] ["Say distance" "grace" "overdue"]]
                who (get locals :try/who) due (get locals :try/due)
                left (filter (fn [r] (and (or (nil? who) (= who (nth r 1))) (or (nil? due) (= due (nth r 2))))) rows)]
            (part/part :group
              (filter-bar {:id "fb-try" :label "Narrow tasks" :shown (count left) :of (count rows)
                           :filters [{:key "who" :label "Owner" :value who
                                      :options [["ada" "Ada Lovelace"] ["grace" "Grace Hopper"] ["katherine" "Katherine Johnson"]]}
                                     {:key "due" :label "Due" :value due :options [["overdue" "Overdue"] ["week" "Within a week"]]}]
                           :on-set (fn [k v] [:assign (keyword "try" k) (if (= "" v) nil v)])
                           :on-clear [[:assign :try/who nil] [:assign :try/due nil]]})
              (part/part :list (map (fn [r] (part/part :hint {:key (nth r 0)} (nth r 0))) left)))))}
  [opts]
  (let [id (get opts :id "filters")
        fs (get opts :filters [])
        any-set (some (fn [f] (some? (:value f))) fs)]
    (part/part :filter-bar {:id id :role "group" :aria-label (get opts :label "Narrow")}
      (map (fn [f]
             (let [lbl (:label f) chosen (some? (:value f))]
               (controls/picker (merge {:id (str id "-" (:key f)) :label lbl :value (or (:value f) "")
                                   :weight (if chosen :soft :plain)
                                   :options (into [["" (str "Any " (String/downcase lbl))]] (:options f))
                                   :on-pick (fn [v] ((:on-set opts) (:key f) v))}
                                  (if chosen {:prefix (str lbl ": ")} {})))))
           fs)
      (if any-set (controls/styled-button {:size :sm :weight :plain :on-click (:on-clear opts)} "Clear") nil)
      (if (some? (:of opts))
        (part/part :filter-count {:aria-live "polite"} (str (:shown opts) " of " (:of opts)))
        nil))))
