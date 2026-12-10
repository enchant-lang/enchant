;; Enchant Portable UI — Loom Motifs (`ec.ui.motifs`).
;;
;; Extends `loom.motif`, `loom.motif.command`, `loom.motif.browse`, and
;; `ec.surface.motif` into portable, keyboard-first, time-travelable motifs
;; that run identically across GPU GUI, interactive TUI, and Web:
;;   - `keyed`           declared keyboard shortcuts (`:data-keys`)
;;   - `command-palette` Ctrl-K filterable command palette (`loom.motif.command`)
;;   - `split-peek`      synchronized split-pane editor/preview (`loom.motif.browse`)
;;   - `outline`         clickable document heading outline (`loom.motif.browse`)
;;   - `repl-bar`        live in-app Enchant REPL eval strip (immediate UI mutation!)
;;   - `history-bar`     time-travel undo/redo controls (`ec.surface.motif` trail)
(ns ec.ui.motifs
  (:require [clojure.string :as str]
            [ec.ui.keymap   :as km]
            [ec.ui.parts    :as p]))

;; ── Declared Keyboard Shortcuts (loom.motif/keyed) ──────────────────────────

(defn keyed
  "Attach portable declared shortcut keys (`:data-keys`) to an element's attrs."
  [attrs & ks]
  (assoc attrs :data-keys (str/join " " ks)))

;; ── Command Palette Motif (loom.motif.command/palette) ──────────────────────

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

(defn command-palette
  "Portable Loom Command Palette motif.
   `opts`:
     :open?    boolean
     :query    current filter string
     :cursor   selected index in filtered list
     :commands [{:key :id :label \"...\" :hint \"...\" :keys \"Ctrl-1\" :term [:ev ...]}]
     :on-query (fn [q] event-term)
     :on-close event-term
     :on-run   (fn [cmd] event-term)"
  [opts]
  (when (:open? opts)
    (let [query    (or (:query opts) "")
          filtered (filter-commands (or (:commands opts) []) query)
          n        (count filtered)
          cur      (if (pos? n) (max 0 (min (dec n) (or (:cursor opts) 0))) 0)]
      [:dialog {:key :palette-dialog
                :data-part "dialog"
                :max-w 540
                :look [:stack {:gap :tight :pad :related :surface :overlay :border :normal :radius :editorial}]}
        (p/spread
          (p/cluster {:gap :tight}
            (p/icon {:name :search :size 14 :tone :text-3})
            [:span {:look {:type :heading :ink :text :inline true}} "Command Palette"])
          (p/button {:key :palette-close :variant :outline :on-click (:on-close opts)}
                    "Esc"))
        [:input {:key :palette-input
                 :id "palette-input"
                 :value query
                 :placeholder "Type a command or search..."
                 :on-input (or (:on-query opts) [:palette/query])}]
        (p/divider)
        (if (zero? n)
          [:span {:look {:type :small :ink :text-3 :pad :tight}} "No results found."]
          (into [:div {:look [:stack {:gap :hair}]}]
                (mapv (fn [idx]
                        (let [c    (nth filtered idx)
                              sel? (= idx cur)
                              term (:term c)
                              kht  (or (:keys c)
                                       (km/hint-for term)
                                       (when (vector? term) (km/hint-for (first term))))]
                          [:button {:key (keyword (str "cmd-" (name (:key c))))
                                    :data-part "command"
                                    :border :none
                                    :paint (if sel? [:neutral :soft] [:neutral :plain])
                                    :data-ec-paint (if sel? "neutral-soft" "neutral-plain")
                                    :on-click (if (:on-run opts)
                                                ((:on-run opts) c)
                                                term)
                                    :look [:row :between :align-center :clickable
                                           {:gap :related :pad [:tight :related] :radius :control :inline false}]}
                           (str (:label c)
                                (when (:hint c) (str "  ·  " (:hint c)))
                                (when (and kht (not= kht (:hint c))) (str "   [" kht "]")))]))
                      (range (min 8 n)))))])))

;; ── Split / Peek Motif (loom.motif.browse/peek) ─────────────────────────────

(defn split-peek
  "Side-by-side (or single-pane) workspace motif.
   `:mode` is `:split`, `:edit`, or `:preview`."
  [opts left-pane right-pane]
  (let [mode (or (:mode opts) :split)]
    (case mode
      :edit    [:row {:data-part "peek-layout" :look [:row {:gap :related :grow true}]} left-pane]
      :preview [:row {:data-part "peek-layout" :look [:row {:gap :related :grow true}]} right-pane]
      [:row {:data-part "peek-layout" :look [:row {:gap :related :grow true}]}
       left-pane
       right-pane])))

;; ── Outline Motif (loom.motif.browse) ───────────────────────────────────────

(defn outline-strip
  "Compact interactive heading outline strip with clickable heading jump items."
  [opts headings]
  (when (seq headings)
    (into [:row {:data-part "outline"
                 :look [:row :align-center {:gap :tight :pad [:hair :related]
                                            :surface :surface :border :subtle :radius :surface}]}
           [:span {:look {:type :mono-label :ink :text-3 :inline true}} "OUTLINE"]]
          (mapv (fn [h]
                  (let [todo (:todo h)
                        tone (cond (= todo "TODO") :warning
                                   (= todo "DONE") :success
                                   :else :neutral)
                        wt   (if todo :soft :outline)]
                    (p/button {:key (keyword (str "out-" (:line h)))
                               :tone tone
                               :weight wt
                               :on-click [:editor/goto-line (:line h)]}
                              (str (apply str (repeat (min 3 (:level h)) "*")) " " (:title h)))))
                (take 6 headings)))))

;; ── Live REPL Eval Bar Motif ────────────────────────────────────────────────

(defn- trunc-result [s max-len]
  (let [t (str (or s ""))]
    (if (> (count t) max-len)
      (str (subs t 0 (- max-len 3)) "...")
      t)))

(defn repl-bar
  "In-app Enchant REPL bar: type any expression and hit Eval for instant live UI updates."
  [opts]
  (let [expr   (or (:expr opts) "")
        last-r (:last-result opts)]
    [:row {:data-part "repl-bar"
           :look [:row :align-center {:gap :tight :pad [:tight :related]
                                      :surface :surface :border :subtle :radius :surface}]}
     (p/badge {:tone :neutral :weight :outline} "REPL")
     [:input {:key :repl-input
              :id "repl-input"
              :value expr
              :placeholder "(gui/theme! :ledger)"
              :look {:grow true}
              :on-input [:repl/set-expr]
              :on-keydown.enter [:repl/eval]}]
     (p/button {:key :repl-run :variant :primary :on-click [:repl/eval]}
               "Eval")
     (when (some? last-r)
       (p/badge {:tone (if (:ok last-r) :success :danger) :weight :soft}
                (str (if (:ok last-r) "=> " "ERR: ") (trunc-result (:text last-r) 42))))]))

;; ── Time-Travel History Bar (ec.surface.motif) ──────────────────────────────

(defn history-bar
  "Undo / redo controls for the pure state history."
  [opts]
  (let [idx  (or (:cursor opts) 0)
        tot  (max 1 (or (:count opts) 1))
        can-u (> idx 0)
        can-r (< idx (dec tot))]
    (p/cluster {:gap :hair}
      (p/button {:key :hist-undo :variant :outline
                 :disabled? (not can-u) :on-click [:history/undo]} "Undo")
      (p/button {:key :hist-redo :variant :outline
                 :disabled? (not can-r) :on-click [:history/redo]} "Redo"))))
