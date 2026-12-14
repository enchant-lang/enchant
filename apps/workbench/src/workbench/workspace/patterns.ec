(ns workbench.workspace.patterns
  (:require [workbench.notebook.components :as part] [workbench.notebook.patterns :as motif]
            [dev.source.flow :as flow] [dev.source.change :as delta] [workbench.editor.rehearsal :as r]))

(defn number [v] (first (ec.str/parse-int v)))
(defn matches [s title]
  (or (empty? (:filter s)) (ec.str/contains? (ec.str/lower title) (ec.str/lower (:filter s)))))
(defn blocks [s] (filter #(matches s (get % 2)) flow/kinds))
(defn tools [s] (filter #(matches s (str (:label %) " " (:term %))) (:actions s)))
(defn find-forms [s]
  (let [src (r/code s)]
    (take 32 (filter (fn [[a b role id]]
                       (and (not= role :delim) (matches s (delta/slice src a b))))
                     (:paint (r/parsed s))))))
(defn panel [s]
  (let [mode (:panel s) add (= mode "add") find (= mode "find") theme (= mode "theme")]
    (if-not mode [:div {}]
      [:section {:class "palette" :aria-label "Tools" :data-ev-escape "close"}
       [:div {:class "row"}
        [:h3 {} (case mode "add" "Add a block" "theme" "Appearance" "find" "Find a form" "Form tools")]
        (part/action "close" "" "Close ×" "quiet")]
       (if theme
         [:div {}
          (into [:div {:class "swatches"}]
                (mapv (fn [[id label default]]
                        [:button {:type "button" :data-ev-click "theme" :value id
                                  :aria-pressed (if (= id (:theme s)) "true" "false")}
                         [:span {:data-theme id :data-mode default} "Aa"] label]) (:themes s)))
          (motif/switcher "Mode" "mode" [["light" "Light"] ["dark" "Dark"]] (:mode s))]
         [:div {:data-arrow-list "true"}
          [:input {:id "tool-input" :type "search" :autocomplete "off" :aria-label "Filter"
                   :placeholder (cond add "Text, heading, to-do…" find "Symbol or value…" :else "Wrap, move, pipeline…")
                   :value (or (:filter s) "") :data-ev-input "filter" :data-ev-keydown.enter "confirm"}]
          (cond
            add (into [:div {:class "block-list"}]
                       (mapv (fn [[id glyph title]]
                               (part/action "insert" id [:span {} [:b {} glyph] title] "tile")) (blocks s)))
            find (into [:div {:class "tool-list"}]
                        (mapv (fn [[a b role id]]
                                (part/action "select" id [:span {} [:code {} (delta/slice (r/code s) a b)]
                                  [:small {} (str " @" a)]] "tool")) (find-forms s)))
            :else
            [:div {}
             [:p {} "Preview a command on the server using just this code. Nothing is saved."]
             (into [:div {:class "tool-list"}]
                   (mapv (fn [item]
                           (part/action "tool" (:term item)
                             [:span {} [:strong {} (:label item)] [:kbd {} (:key item)]
                              [:small {} (:doc item)]] "tool")) (tools s)))])])])))
(defn outline [s]
  (let [parsed (r/parsed s)]
    [:nav {:class "outline-nav"}
     [:h3 {} "Definitions"]
     (into [:div {:class "defs"}]
       (mapv (fn [d] (part/action "select" (:id d)
                        [:span {} [:small {} (str (inc (:line d)))] (or (:name d) (:head d) "Form")]
                        (if (= (:cursor s) (:id d)) "chosen" "quiet"))) (:outline parsed)))
     [:footer {} (str (count (:past s)) " edits · local copy")]]))
(defn inspection [s]
  (let [parsed (r/parsed s) id (:cursor s) [a b parent children] (get (:tree parsed) id)]
    [:aside {:class "inspect"}
     [:h3 {} "Selection"]
     (if a [:div {}
            [:pre {} (delta/slice (r/code s) a (min b (+ a 150)))]
            [:p {} (str (- b a) " characters · " (count children) " children")]
            (if (> parent 0) (part/action "select" parent "↑ Parent form" "link") [:span {}])
            (into [:div {:class "path"}]
              (mapv (fn [n] (let [[x y] (get (:tree parsed) n)]
                               (part/action "select" n (delta/slice (r/code s) x (min y (+ x 36))) "link")))
                    children))]
       [:p {} "Re-read code to navigate the new tree."])
     [:hr {}] [:h3 {} "Key guide"]
     [:p {} "Alt-click a form to select it. Click normally to type."]
     [:p {} "Focus the frame and use h j k l to walk forms, u to undo, / to find or Space for tools."]]))
(defn preview [s]
  (let [p (:proposal s)]
    (if p
      [:section {:class "paper preview" :id "form-preview"}
       [:div {:class "row"} [:h3 {} (:label p)] (part/action "dismiss" "" "Discard" "quiet")]
       [:pre {:class "before"} (if (= "" (:old-lines p)) " " (or (:old-lines p) (:before p)))]
       [:pre {:class "after"} (if (= "" (:new-lines p)) " " (or (:new-lines p) (:after p)))]
       (part/action "apply-tool" "" "Apply to copy" "primary")]
      [:div {}])))
(defn bar [s]
  (let [parsed (r/parsed s)]
    [:div {:class "edit-bar"}
     (if (seq (:tree parsed))
       [:div {:class "row"}
        (part/action "panel" "tools" "Form tools" "outline")
        (part/action "panel" "find" "Find" "quiet")
        [:small {} (if (:balanced parsed) "Balanced" "Check delimiters")]]
       [:div {:class "row"} (part/action "tool" "analyze" "Re-read code" "outline")
        [:small {} "Sends this cell to the reader"]])
     (if (:hint s) [:p {:role "status"} (:hint s)] [:span {}])]))

(defn effect [s] {:locals {:editor s}})
(defn focus [s id] {:locals {:editor (assoc s :focus-id nil)} :focus-id id})
(defn open [s mode index]
  (let [next (assoc s :panel mode :at index :filter "" :hint nil :proposal nil)]
    (if (= mode "theme") (effect next) (focus next "tool-input"))))
(defn insert [s kind]
  (let [x (flow/insert (assoc s :panel nil) (:at s) kind nil "")]
    (focus x (:focus-id x))))
(defn request [s action online]
  (if online
    {:query "editor" :payload {:src (r/code s) :node (:cursor s) :action action}
     :locals {:editor (assoc s :panel nil :proposal nil :hint "Reading…")}}
    (effect (assoc s :panel nil :hint "Offline · reconnect for reader commands"))))
(defn select [s id]
  (assoc (effect (assoc s :cursor id :proposal nil :panel nil :hint nil)) :reveal-id "selected-form"))
(defn enter [s online]
  (case (:panel s)
    "add" (when-let [item (first (blocks s))] (insert s (first item)))
    "tools" (when-let [item (first (tools s))] (request s (:term item) online))
    "find" (when-let [item (first (find-forms s))] (select s (get item 3)))
    nil))
(defn handle [s kind term val online]
  (cond
    (= kind :remove) (let [next (flow/remove-empty s (number term))] (focus next (:focus-id next)))
    (= kind :palette) (open (assoc s :slash false) term (dec (count (:rows s))))
    (= kind :split)
    (let [n (first (ec.str/split val "\n"))
          next (flow/split s (number term) (number n) (delta/slice val (inc (count n))))]
      (focus next (:focus-id next)))
    (= kind :menu) (open (assoc s :slash true) "add" (number term))
    (= kind :locate) (effect (r/locate s (number val)))
    (= term "panel") (if (= val (:panel s)) (effect (assoc s :panel nil))
                       (open (assoc s :slash false) val (dec (count (:rows s)))))
    (= term "plus") (open (assoc s :slash false) "add" (number val))
    (= term "close") (effect (assoc s :panel nil :slash false))
    (= term "filter") (effect (assoc s :filter val))
    (= term "confirm") (or (enter s online) (effect s))
    (= term "insert") (insert s val)
    (and (= term "key") (= val "/")) (open s "find" 0)
    (and (= term "key") (= val " ")) (open s "tools" 0)
    (= term "move") (assoc (effect (assoc (r/move s (number val)) :hint nil)) :reveal-id "selected-form")
    (= term "select") (select s (number val))
    (= term "tool") (request s val online)
    (= term "apply-tool") (assoc (effect (r/apply-tool s)) :reveal-id "selected-form")
    (= term "dismiss") (effect (assoc s :proposal nil))
    (and (= kind :answer) (= term "editor")) (let [x (r/editor-answer s val)] (assoc (effect x) :reveal-id (if (:proposal x) "form-preview" "selected-form")))
    :else nil))
