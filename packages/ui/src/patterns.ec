; ui/patterns.bl — what every motif shares: the nesting rules and declared keys.
;
; A MOTIF is a part made of parts with a contract none of its parts has
; alone: keys and focus across its parts, one result sent to the server, what
; it says aloud. Motifs live in one namespace per family, by what a person
; is doing:
;
;   ui.patterns.input     saying things    quick add (edit in place, mentions, …)
;   ui.patterns.navigation.command   doing things     palette with arguments (menu, snooze, …)
;   ui.patterns.navigation.browse    seeing many/one  peek (table, filter bar, agenda, …)
;   ui.patterns.activity      what changed     scrubber (timeline, diff, deadline ring, …)
;   ui.patterns.drag     moving things    universal carry & drop (receptors, tray, …)
;
; Each takes plain data (options, chips, steps, moments) and gives back
; terms; none knows about a domain. ui.internal.projection derives that data from a domain's
; meanings. research/loom-style/motifs/MOTIFS.org lists them all.
;
; ── Nesting ───────────────────────────────────────────────────────────
;
;   1. Focus belongs to the innermost motif: its keys win while it holds
;      focus, and Escape closes one level at a time. (The page host gives an
;      open dialog's declared keys precedence over the page's.)
;   2. An inner result is the outer motif's argument, not the server's: only
;      the outermost sends a term, so one action is one transaction and one
;      undo.
;   3. What is said carries its context ("Assign, step 2 of 3: Grace Hopper").
;   4. A shape may sit inside a motif (a peek holds the inspect screen).
;
; ── Declared keys ─────────────────────────────────────────────────────
;
; A press may say which keys are its own: (keyed {…} "j" "ArrowDown"). The
; page host presses it for those keys when focus is not in a field and no
; modifier is held. A key is then visible as a hint (`hints`) and works
; without a script of the view's own.

(ns ui.patterns
  (:require [ui.style :as look]
            [ui.catalog :as part]
            [ui.components.controls :as controls]
            [ui.components :as p]
            [ui.patterns.navigation.command :as command]))

;; the kinds below derive from the kit's, which must exist first
(def ^:private controls-sheet controls/sheet)

;; ── what every family's parts use ───────────────────────────────────

(defn text-of [v] (part/text-of v))
(defn commit-input
  "The hidden input a page-host behavior puts its result on."
  [term]
  [:input {:type "hidden" :data-commit "" :value "" :on-change term}])
(defn split-keys [s] (if (or (nil? s) (= "" s)) [] (into [] (filter (fn [x] (not (= "" x))) (String/split (str s) ",")))))
(defn join-keys [ks] (join "," ks))
(defn call
  "A view's function applied, or nil when the view gave none (a specimen)."
  [f & args]
  (if (some? f) (apply f args) nil))
(defn toggle [ks k] (if (some (fn [x] (= x k)) ks) (into [] (filter (fn [x] (not (= x k))) ks)) (conj (into [] ks) k)))

(def icons p/icons)
(def drawn p/drawn)
(defn glyph [k] (p/glyph k))

(defn keyed
  "Attributes `attrs`, with the keys that press it (data-keys: never data-key,
   which is how a keyed child is named to the differ)."
  [attrs & ks]
  (assoc attrs :data-keys (join " " ks)))

;; ── the nesting rules, checked ──────────────────────────────────────
;;
;; Checked on a rendered tree, the page as it will be held, rather than
;; trusted to each motif:
;;   1. within one scope (the page, or one dialog) no key is declared by two
;;      presses, so the innermost scope's keys are unambiguously its own;
;;   2. a step that leads on (data-step) sends no intent: only the last
;;      choice of the outermost motif writes;
;;   3. a step after the first says where it is ("…, step 2 of 3").

(defn- el? [x] (and (vector? x) (keyword? (first x))))
(defn- attrs-of [x] (if (and (> (count x) 1) (map? (nth x 1))) (nth x 1) {}))
(defn- kids-of [x]
  (let [cs (if (and (> (count x) 1) (map? (nth x 1))) (drop 2 x) (rest x))]
    (mapcat (fn [c] (cond (el? c) [c]
                          (or (seq? c) (and (vector? c) (not (el? c)))) (kids-of (into [:splice] c))
                          :else []))
            cs)))
(defn- sends? [t]
  (cond (vector? t) (or (= :intent (first t)) (some sends? t))
        (seq? t) (some sends? t)
        :else false))

(defn nesting
  "Where `tree` breaks a nesting rule: [{:rule n :why \"…\"}], empty when it keeps them."
  [tree]
  (let [found (atom [])
        say! (fn [r why] (swap! found conj {:rule r :why why}))
        walk (fn walk [x scope keys]
               (let [a (attrs-of x)
                     dialog (or (= :dialog (first x)) (= "dialog" (:data-part a)))
                     ;; a dialog opens a scope of its own
                     keys (if dialog (atom {}) keys)
                     scope (if dialog (or (:aria-label a) (:id a) "a dialog") scope)]
                 (when-let [ks (:data-keys a)]
                   (doseq [k (String/split ks " ")]
                     (when (contains? @keys k)
                       (say! 1 (str "Two presses in " scope " answer " k ": “" (get @keys k) "” and “" (or (:aria-label a) (:data-part a) "a press") "”.")))
                     (swap! keys assoc k (or (:aria-label a) (:data-part a) "a press"))))
                 (when (and (contains? a :data-step) (sends? (:on-click a)))
                   (say! 2 (str "A step that leads on sends an intent: " (pr-str (:on-click a)))))
                 (when (and (contains? a :data-step-at) (not (= "" (str (:data-step-at a))))
                            (not (String/contains? (str (:data-step-says a)) "step")))
                   (say! 3 (str "Step “" (:data-step-at a) "” does not say where it is.")))
                 (doseq [c (kids-of x)] (walk c scope keys))))]
    (when (el? tree) (walk tree "the page" (atom {})))
    @found))

(defn hints [rows] (p/hints rows))

(defn filter-commands [commands query] (command/filter-commands commands query))

(defn command-palette [opts]
  (command/palette opts))

(defn split-peek [opts left right]
  (part/part :split-panes {:key (get opts :key :split-panes)}
    (when (not= :preview (:mode opts)) left)
    (when (not= :edit (:mode opts)) right)))

(defn outline-strip [opts headings]
  (when (seq headings)
    (into (part/part :cluster (part/part :caption "OUTLINE"))
          (map (fn [h]
                 (p/button {:key (keyword (str "out-" (:line h)))
                            :tone (case (:todo h) "TODO" :warning "DONE" :success :neutral)
                            :on-click (if-let [pick (:on-pick opts)] (pick h) [:editor/goto-line (:line h)])}
                           (str (apply str (repeat (min 3 (:level h)) "*")) " " (:title h))))
               (take 6 headings)))))

(defn repl-bar [opts]
  (part/part :inline (p/badge "REPL")
    (part/part :expression-field {:key :repl-input :id "repl-input" :aria-label "REPL expression"
                       :value (or (:expr opts) "") :placeholder "(gui/theme! :ledger)"
                       :on-input [:repl/set-expr] :on-keydown.enter [:repl/eval]})
    (p/button {:key :repl-run :tone :accent :weight :solid :on-click [:repl/eval]} "Eval")
    (when-let [r (:last-result opts)]
      (let [s (str (:text r))]
        (p/badge {:tone (if (:ok r) :success :danger)}
                 (str (if (:ok r) "=> " "ERR: ") (if (> (count s) 42) (str (subs s 0 39) "...") s)))))))

(defn history-bar [opts]
  (let [idx (or (:cursor opts) 0)]
    (part/part :cluster
      (p/button {:key :hist-undo :facts {:disabled (<= idx 0)} :on-click [:history/undo]} "Undo")
      (p/button {:key :hist-redo :facts {:disabled (>= idx (dec (or (:count opts) 1)))} :on-click [:history/redo]} "Redo"))))

(defn icon [opts]
  (let [id (get opts :name :dot)
        glyphs (merge icons {:chevron-down "▾" :chevron-right "▸" :close "×" :play "▶" :dot "•"})]
    (part/part :glyph (assoc (dissoc opts :name :tone :size) :aria-hidden "true")
               (get glyphs id "•"))))

(look/deflook :context-menu :is :surface :role "menu"
  {:surface :overlay :flow :stack :gap 0 :pad 1 :w 55 :depth 3 :radius :control})
(defn context-menu [items]
  (into (part/part :context-menu) (command/menu-items items)))

(defn editor-menu-items [target-kind]
  (let [ml? (= target-kind :textarea)
        ed? (or ml? (= target-kind :input))]
    (if ed?
      (vec (remove nil?
                   [{:id :cut      :label "Cut" :action :editor/cut}
                    {:id :copy     :label "Copy" :action :editor/copy}
                    {:id :paste    :label "Paste" :action :editor/paste}
                    {:sep? true}
                    {:id :sel-all  :label "Select All" :action :editor/select-all}
                    (when ml? {:id :sel-line :label "Select Line" :action :editor/select-line})
                    (when ml? {:id :dup      :label "Duplicate Line" :action :editor/duplicate})
                    (when ml? {:id :comment  :label "Toggle Comment" :action :editor/toggle-comment})
                    {:sep? true}
                    {:id :undo     :label "Undo" :action (if ml? :editor/undo :history/undo)}
                    {:id :redo     :label "Redo" :action (if ml? :editor/redo :history/redo)}
                    {:sep? true}
                    {:id :cmd      :label "Command Palette…" :action :palette/toggle}]))
      [{:id :cmd   :label "Command Palette…" :action :palette/toggle}
       {:id :save  :label "Save Document" :action :file/save}
       {:sep? true}
       {:id :theme :label "Cycle Theme" :action :theme/cycle}
       {:id :mode  :label "Cycle Layout" :action :mode/cycle}
       {:sep? true}
       {:id :undo  :label "Undo" :action :history/undo}
       {:id :redo  :label "Redo" :action :history/redo}])))

(defn action-strip
  "A wrapping strip of labels and commands. Each command carries its dispatch term."
  [controls]
  (into (p/element :shell-strip)
        (map (fn [{:keys [label action selected?]}]
               (if action
                 (p/element :shell-action {:key (pr-str action) :on-click action
                                           :aria-pressed (if selected? "true" "false") :facts {:active (boolean selected?)}} label)
                 (p/element :caption label))) controls)))

(defn control-panel [title groups]
  (into (p/element :shell-panel (p/element :heading title))
        (map action-strip groups)))
