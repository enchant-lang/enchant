; ui/patterns/navigation/command.bl — motifs for doing things.
;
; This family holds the palette (flat, or with arguments), the menu and the
; confirmation; snooze and the undo trail join it.
;
; ── The palette, one step at a time ─────────────────────────────────────
;
; ⌘K → Assign → Grace Hopper → “Carry the fold as data”. Each step narrows
; the next and says where it is ("Assign, step 2 of 3: choose a person");
; what is chosen so far stands before the filter as crumbs; Backspace in an
; empty filter goes back a step; closing the palette forgets the steps. An
; item that leads on keeps the dialog open; only the last choice sends an
; intent, so one action is one transaction and one undo (nesting rule 2).
;
; The motif is given a STEP, never a domain:
;
;   {:at "assign/who=grace"          what the page host watches to reset
;    :says "Assign, step 2 of 3: …"  said when the step arrives
;    :crumbs ["Assign" "Grace Hopper"]
;    :groups [["People" [{:key :label :hint :icon :term :step true} …]] …]
;    :back term :reset term :placeholder "…"}
;
; ui.internal.projection derives the steps from an intent's parameters.

(ns ui.patterns.navigation.command
  (:require [ui.style :as look]
            [ui.catalog :as part]
            [ui.components.controls :as controls]
            [ui.components :as p]
            [clojure.string :as str]))

(require 'ui.components)

(defn filter-commands
  "Subsequence/substring filter for command palette items."
  [commands query]
  (let [q (str/lower-case (str/trim (str (or query ""))))]
    (if (empty? q)
      (vec commands)
      (vec (filter (fn [c]
                     (or (str/includes? (str/lower-case (str (:label c))) q)
                         (str/includes? (str/lower-case (str (or (:hint c) ""))) q)
                         (str/includes? (str/lower-case (str (or (:group c) ""))) q)))
                   commands)))))

(look/deflook :command-dialog :is :dialog :tag :dialog
  {:flow :stack :gap :tight :pad :related :max-w 135
   :scrim true :css "position:fixed;inset:0 0 auto;z-index:50"})

;; ── a palette, a menu ───────────────────────────────────────────────

(look/deflook :palette-body {:flow :stack :gap 0 :css "max-height:inherit;outline:none"})
(look/deflook :palette-search "Where a command is named."
  {:flow :row :gap :related :align :center :pad [3 4] :line-b :subtle
   ;; the surface around it is the field: the input draws no box of its own
   [:sub " input"] {:css "flex:1;min-width:0;background:none;border:0;outline:none!important;box-shadow:none!important;color:inherit;font:inherit;font-size:16px;padding:calc(var(--u)*1) 0"}})
(look/deflook :palette-list :role "listbox"
  {:flow :stack :gap :tight :pad 2 :css "overflow:auto;min-height:0;flex:1;scroll-padding:calc(var(--u)*2)"})
(look/deflook :palette-group {:flow :stack :gap 0.5 [:sub " > [data-part=caption]"] {:pad [1.5 3 0.5 3]}})
(look/deflook :command "One thing a person can do from here." :is :pressable :tag :button :role "option"
  {:flow :row :gap :related :align :center :pad [2 3] :radius :control :type :body :ink :text-2
   :css "width:100%;text-align:left;background:none;border:0;font:inherit;scroll-margin:calc(var(--u)*2)"
   [:sub " [data-label]"] {:css "flex:1;min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap"}
   [:on :cursor] {:surface :selected :ink :text}
   [:on :hover] {:surface :hover}
   [:sub "[data-danger]"] {:css "color:var(--p-danger-plain-fg)"}})
(look/deflook :palette-foot {:flow :row :gap :related :align :center :justify :between :pad [2 4] :line-t :subtle :type :small :ink :text-3
                             :css "flex-wrap:wrap"})
(look/deflook :palette-none {:pad [8 4] :type :body :ink :text-3 :css "text-align:center"})
;; ── a menu of actions ───────────────────────────────────────────────

(look/deflook :menu "Actions that open from a press." {:css "position:relative;display:inline-block"})
(look/deflook :menu-list :is :popup :role "menu"
  {:flow :none :css "min-width:calc(var(--u)*52)" [:in :menu :open] {:flow :stack}})
(look/deflook :menu-item :is :command :role "menuitem" {:pad [1.5 3]})
(look/deflook :menu-rule :tag :hr {:css "border:0;border-top:var(--bw) solid var(--l-subtle);margin:calc(var(--u)*1) 0"})



(look/deflook :command-crumbs "What has been chosen so far." :tag :span
  {:flow :inline :gap 1 :align :center :css "flex:none;max-width:60%;overflow:hidden"})
(look/deflook :command-crumb :tag :span
  {:flow :inline :gap 1 :align :center :pad [0.5 2] :radius :pill :surface :selected :type :small :ink :text
   :css "white-space:nowrap;overflow:hidden;text-overflow:ellipsis;max-width:calc(var(--u)*40);animation:loom-pop var(--m-fast) var(--m-ease)"
   [:sub "::after"] {:css "content:'›';color:var(--i-text-3);margin-left:calc(var(--u)*0.5)"}})

(defn- item [c]
  (part/part :command (merge (:attrs c) {:data-item (part/text-of (:key c)) :type "button" :tabindex "-1"}
                             (if (:step c) {:data-step ""} {})
                             (if (:danger c) {:data-danger ""} {})
                             (if (some? (:term c)) {:on-click (:term c)} {}))
    (p/glyph (get c :icon (if (:step c) :next :run)))
    [:span {:data-label ""} (:label c)]
    (if (some? (:hint c)) (part/part :hint {:as :span} (:hint c)) nil)
    (if (some? (:keys c)) (part/part :kbd {:aria-hidden "true"} (:keys c)) nil)))

(defn- live-step [opts]
  (let [items (filter-commands (:commands opts) (:query opts))
        cursor (max 0 (min (dec (count items)) (get opts :cursor 0)))
        start (max 0 (- cursor 7))]
    {:groups (if (empty? items) []
               [["Commands" (map-indexed
                 (fn [i cmd]
                   (let [term (:term cmd)]
                     (assoc cmd :keys (or (:keys cmd) (when-let [hint (:hint-for opts)] (hint term)))
                            :term (if-let [run (:on-run opts)] (run cmd) term)
                            :attrs {:key (keyword (str "cmd-" (name (:key cmd))))
                                    :facts {:cursor (= cursor (+ i start))}})))
                 (take 8 (drop start items)))]])}))

(part/defpart palette
  "Every command, one keystroke away (⌘K), and its arguments one step at a time. Type to narrow by letters in order; each step narrows the next and says where it is; Backspace goes back; only the last choice acts. Given :groups instead of a :step, it is one flat list."
  {:kind :palette-body :family "Command"
   :fold [[:dialog] [:cursor] [:filter]]
   :sample [{:id "cmd-sample" :label "Commands"
             :step {:at "" :groups [["Do" [{:key :assign :label "Assign…" :step true}]]]}}]
   :try (fn [locals]
          (let [at (get locals :try/cmd "")
                people [["ada" "Ada Lovelace"] ["grace" "Grace Hopper"] ["katherine" "Katherine Johnson"]]
                tasks [["t2" "Prove every paint at 4.5:1"] ["t3" "Carry the fold as data"]]
                who (if (String/starts_with? at "assign/") (subs at 7) nil)
                name-of (fn [xs k] (or (some (fn [x] (if (= k (nth x 0)) (nth x 1) nil)) xs) k))
                step (cond
                       (= at "") {:at "" :groups [["Tasks" [{:key :assign :label "Assign…" :step true :term [:assign :try/cmd "assign"]}
                                                           {:key :new :label "New task" :icon :plus :term [:assign :try/ran "New task"]}]]]}
                       (= at "assign") {:at at :says "Assign, step 1 of 2: choose a person" :crumbs ["Assign"]
                                        :back [:assign :try/cmd ""]
                                        :groups [["People" (map (fn [p] {:key (nth p 0) :label (nth p 1) :step true
                                                                         :term [:assign :try/cmd (str "assign/" (nth p 0))]}) people)]]}
                       :else {:at at :says (str "Assign, step 2 of 2: choose a task for " (name-of people who))
                              :crumbs ["Assign" (name-of people who)] :back [:assign :try/cmd "assign"]
                              :groups [["Tasks" (map (fn [t] {:key (nth t 0) :label (nth t 1)
                                                              :term [[:assign :try/ran (str "Assigned “" (nth t 1) "” to " (name-of people who))]
                                                                     [:assign :try/cmd ""]]}) tasks)]]})]
            (part/part :cluster
              (palette {:id "cmd-try" :label "Commands" :step (assoc step :reset [:assign :try/cmd ""])})
              (part/part :hint (str "Last run: " (get locals :try/ran "nothing yet") ". Open it, choose Assign, then a person, then a task; Backspace goes back.")))))}
  [opts]
  (let [controlled? (contains? opts :open?) id (get opts :id "palette") list-id (str id "-list")
        step (if controlled? (live-step opts)
               (get opts :step {:groups (get opts :groups []) :placeholder (:placeholder opts)}))
        crumbs (get step :crumbs []) in-step (seq crumbs)
        label (get opts :label "Commands")
        dialog (when (or (not controlled?) (:open? opts))
                 (part/part (if controlled? :command-dialog :dialog)
                   (cond-> {:id id :aria-label label}
                     controlled? (assoc :key :palette-dialog :open true :data-mounted-modal "" :data-key-context "palette")
                     (:shortcut opts) (assoc :data-shortcut (str "mod+" (:shortcut opts))))
                   (part/part :palette-body
                     (cond-> {:id (str id "-body") :data-step-at (get step :at "") :data-step-says (get step :says "")}
                       (not controlled?) (assoc :fold [[:cursor] [:filter]]))
                     (when controlled? (part/part :heading label))
                     (part/part :palette-search
                       (p/glyph :search)
                       (part/part :command-crumbs {:aria-label "Chosen so far"}
                         (map-indexed (fn [i c] (part/part :command-crumb {:key (str i)} c)) crumbs))
                       (part/part :text-entry
                         (cond-> {:type "text" :role "combobox" :aria-expanded "true" :aria-controls list-id
                                  :aria-autocomplete "list" :aria-label (if in-step (:says step) label)
                                  :autocomplete "off" :spellcheck "false"
                                  :placeholder (or (:placeholder step) "Type to narrow")}
                           controlled? (assoc :key :palette-input :id "palette-input" :autofocus true :value (:query opts)
                                              :on-input (:on-query opts))
                           (not controlled?) (assoc :data-filter "")))
                       (if controlled? (controls/styled-button {:key :palette-close :data-dismiss "" :on-click (:on-close opts)} "Close")
                         (part/part :kbd "esc")))
                     (part/part :palette-list {:id list-id :aria-label label}
                       (map (fn [g]
                              (part/part :palette-group {:key (first g) :data-group "" :role "group" :aria-label (first g)}
                                (part/part :caption (first g))
                                (map item (second g)))) (:groups step))
                       (when (or (not controlled?) (empty? (:groups step)))
                         (part/part :palette-none (if controlled? {} {:data-none "" :hidden true}) "Nothing matches. Try fewer letters.")))
                     (part/part :palette-foot
                       (p/hints
                         (if (and controlled? (:hint-for opts))
                           (keep (fn [[action label]]
                                   (when-let [chord ((:hint-for opts) action)] [chord label]))
                                 [[[:palette/move -1] "previous"] [[:palette/move 1] "next"]
                                  [:palette/run-selected "run"] [:palette/close "close"]])
                           (concat [["↑" "↓" "move"] ["↵" (if in-step "choose" "run")]]
                                   (if in-step [["⌫" "back"]] []))))
                       [:span {:data-count "" :aria-live "polite"} ""])
                     (when in-step [:button {:type "button" :hidden true :data-back "" :tabindex "-1" :on-click (:back step)} "Back"])
                     (when-not controlled?
                       [:button {:type "button" :hidden true :data-reset "" :tabindex "-1" :on-click (get step :reset [:assign :cmd ""])} "Reset"]))))]
    (if controlled? dialog
      (part/part :inline
        (controls/styled-button {:weight :soft :data-opens id :aria-haspopup "dialog"}
          (p/glyph :search) [:span label]
          (when (:shortcut opts) (part/part :kbd (str "⌘" (String/upcase (:shortcut opts))))))
        dialog))))

;; ── menu ────────────────────────────────────────────────────────────

(defn menu-items [items]
  (map-indexed
    (fn [i it]
      (if (or (= it :rule) (:sep? it)) (part/part :menu-rule {:role "separator" :data-menu-index i})
        (let [k (or (:key it) (:id it)) term (or (:term it) (:action it))]
          (part/part :menu-item (cond-> {:key k :data-menu-index i :data-item (part/text-of k) :type "button" :tabindex "-1"}
                                  (:danger it) (assoc :data-danger "") term (assoc :on-click term))
            [:span {:data-label ""} (:label it)]
            (when-let [keys (or (:keys it) (:kbd it))] (part/part :kbd {:aria-hidden "true"} keys))))))
    items))

(part/defpart menu
  "Actions that open from a press. Arrows move, a letter jumps, Enter acts, Escape closes. A rule separates kinds; a destructive action says so in its colour."
  {:kind :menu :family "Command"
   :fold [[:layer] [:cursor] [:typeahead]]
   :sample [{:label "Actions" :items [{:key :edit :label "Rename"} :rule {:key :del :label "Delete" :danger true}]}]
   :try (fn [locals]
          (part/part :inline {:style "gap:var(--g-related)"}
            (menu {:id "menu-try" :label "Actions for “Card payments failing”"
                   :items [{:key :rename :label "Rename" :keys "R" :term [:assign :try/menu "Rename"]}
                           {:key :dup :label "Duplicate" :term [:assign :try/menu "Duplicate"]}
                           {:key :copy :label "Copy link" :term [:assign :try/menu "Copy link"]}
                           :rule
                           {:key :archive :label "Archive" :term [:assign :try/menu "Archive"]}
                           {:key :del :label "Delete" :danger true :term [:assign :try/menu "Delete"]}]})
            (part/part :hint (str "Chose: " (get locals :try/menu "—")))))}
  [opts]
  (part/part :menu (merge {:fold [[:layer] [:cursor] [:typeahead]]} (if (some? (:id opts)) {:id (:id opts)} {}))
    (controls/styled-button {:weight :plain :data-trigger "" :aria-haspopup "menu" :aria-label (get opts :label "Actions")}
      (if (some? (:text opts)) [:span (:text opts)] (p/glyph :more)))
    (part/part :menu-list {:aria-label (get opts :label "Actions")}
      (menu-items (:items opts)))))

;; ── confirmation ────────────────────────────────────────────────────

(part/defpart confirm
  "Something that cannot be taken back, asked once. Escape or the backdrop cancels; the destructive press is the loud one."
  {:kind :dialog :family "Command"
   :fold [[:dialog]]
   :sample [{:id "confirm-sample" :ask "Delete?" :press "Delete"}]
   :try (fn [locals]
          (part/part :inline {:style "gap:var(--g-related)"}
            (confirm {:id "confirm-try" :open-label "Delete finished tasks"
                      :ask "Delete 3 finished tasks?" :says "They leave every list. The store keeps their history."
                      :press "Delete 3 tasks" :term [:assign :try/confirmed "Deleted (in the demo)."]})
            (part/part :hint (get locals :try/confirmed ""))))}
  [opts]
  (part/part :inline
    (controls/styled-button {:weight :soft :tone :danger :data-opens (:id opts) :aria-haspopup "dialog"} (get opts :open-label "Delete"))
    (part/part :dialog {:id (:id opts) :aria-label (:ask opts) :role "alertdialog" :style "max-width:calc(var(--u)*110)"}
      (part/part :stack {:style "padding:calc(var(--u)*5);gap:var(--g-related)"}
        (part/part :heading (:ask opts))
        (if (some? (:says opts)) (part/part :prose (:says opts)) nil)
        (part/part :spread {:style "justify-content:flex-end"}
          (controls/styled-button {:weight :plain :data-closes "" :autofocus true} "Cancel")
          (controls/styled-button {:tone :danger :weight :solid :data-closes "" :on-click (:term opts)} (get opts :press "Delete")))))))
