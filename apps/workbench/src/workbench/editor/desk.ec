(ns workbench.editor.desk (:require [workbench.workspace.patterns :as ui] [workbench.notebook.components :as part] [workbench.notebook.patterns :as motif] [workbench.editor.rehearsal :as r] [dev.source.change :as delta]))

(defn button [term value label style]
  (part/action term value label style))
(defn rich-code
  ([c] (rich-code c nil nil))
  ([c a b]
   ;; Emit the selection as one mark, retaining every space and comment.
   (let [src (:code c)]
     (loop [todo (:paint c) pos 0 result [:code {}]]
       (if (empty? todo)
         (if (< pos (count src)) (conj result (delta/slice src pos)) result)
         (let [[x y role id] (first todo)
               next (if (< pos x) (conj result (delta/slice src pos x)) result)]
           (cond
             (< x pos) (recur (rest todo) pos result)
             (and a (= x a) (> b a))
             (recur (rest todo) b (conj next [:mark {:id "selected-form"} (delta/slice src a b)]))
             :else (recur (rest todo) y
                     (conj next [:span {:class (str "syntax-" (name role))} (delta/slice src x y)])))))))))
(defn words [s f fallback multi]
  (if f (part/inline (:id f) (:label f) (r/value s f) multi) (or fallback " ")))
(defn title [s c] (if (:heading c) (r/value s (:heading c)) (:title c)))
(defn description [s c] (words s (:paragraph c) (:summary c) true))
(defn code-ink [c content]
  (if (and (:span c) (not (:protected c)))
    (part/inline (str "code-" (:index c)) (str "Code · " (:id c)) content true)
    content))
(defn cell-code [s c]
  (code-ink c (cond (r/changed s c) (get (:edits s) (:id c)) (= "" (:code c)) "" :else (rich-code c))))
(defn item [s c]
  (button "choose" (:index c)
    [:span {} [:small {} (str (inc (:index c)) "  /  " (:id c))]
     [:strong {} (title s c)]
     [:i {} (if (r/changed s c) "Edited" (str "Line " (:line c)))]]
    (if (= (:index c) (:focus s)) "item chosen" "item")))
(defn rail [s]
  [:nav {:aria-label "Document cells"}
   [:div {:class "row"} [:h3 {} "Code cells"] [:small {} (str (if (< (count (:cells s)) 10) "0" "") (count (:cells s)))]]
   (into [:div {:class "list"}] (mapv (fn [c] (item s c)) (:cells s)))
   [:footer {} (str (count (:past s)) (if (= 1 (count (:past s))) " local edit" " local edits"))]])
(defn source [s c]
  (let [src (r/code s) parsed (r/parsed s) id (:cursor s) bounds (get (:tree parsed) id)
        a (get bounds 0) b (get bounds 1)]
    [:section {:class "surface" :data-ev-space "true" :data-ev-keydown "key" :tabindex "0" :aria-label "Form navigator"}
     [:div {:class "row"}
      [:small {} (str "ENCHANT   /   " (if (:plain s) (:title c) (:id c)))]
      [:small {:class "typing-hint"} (if (:protected c) "Protected cell" "Type directly · Alt-click selects a form")]]
     [:div {:class "source-lines"}
      (if (:plain s)
        [:pre {:class "numbers" :aria-hidden "true"}
         (reduce (fn [v n] (str v (if (= n 0) "" "\n") (inc n))) "" (range (count (ec.str/split src "\n"))))]
        [:span {}])
      [:pre {:class "buffer" :data-ev-locate "form"}
       (code-ink c (if (or (nil? bounds) (= src "") (= a b)) src (rich-code parsed a b)))]]
     (if (empty? (:tree (r/parsed s)))
       [:small {} (if (r/learned-edit s) "Recognized rewrite" "Typed draft · unchecked")]
       [:div {:class "moves"}
        (button "move" 0 "h   Prev" "chip") (button "move" 1 "j   In" "chip")
        (button "move" 2 "k   Out" "chip") (button "move" 3 "l   Next" "chip")])]))
(defn comparison [s c]
  (let [after (r/preview s) choice (r/exact s)]
    (cond
      (r/changed s c)
      [:section {:class "paper"} [:h3 {} "Original"] [:pre {} (:code c)]
       [:div {:class "row"}
        (button "undo" "" "Undo latest edit" "outline")
        (if (r/learned-edit s) (button "learn-edited" "" "Find similar →" "primary") [:span {}])]]
      after
      [:section {:class "paper"}
       [:div {:class "row"} [:h3 {} "Rewrite the body"]
        (motif/switcher "Rewrite" "variant"
          (mapv (fn [o] [(:index o) (:label o)]) (:options c)) (:index choice))]
       [:p {} (:help choice)]
       [:pre {:class "after"} after]
       [:div {:class "row"}
        (if (:verified choice) (button "apply" "" "Apply to copy" "primary")
          [:strong {} "Checks unresolved"])
        (button "learn" "" "Find similar →" "quiet")]]
      :else [:section {:class "paper"} [:h3 {} "Explore this form"]
             [:p {} "Use the direction keys on the code to inspect its structure. No supported pipeline rewrite here."]])))
(defn witness [w]
  [:div {:class (if (= :proven (:verdict w)) "check" "check warn")}
   [:strong {} (str (:id w) "  ·  " (case (:verdict w) :proven "example passed" :unknown "unchecked" "example failed"))]
   [:span {} (if (= :unknown (:verdict w)) "Outside the arithmetic subset"
               (str "Expected " (:expected w) "   /   Saw " (:actual w)))]])
(defn playback [s w]
  (let [steps (:steps w) n (count steps) j (min (:step s) (dec n)) step (get steps j)]
    (if (empty? steps) [:div {}]
      [:div {:class "playback"}
       [:div {:class "row"} [:h3 {} "Calculation"] [:small {} (str (inc j) " / " n)]]
       [:div {:class "trace" :aria-live "polite"}
        [:code {} (str "(" (:call step) (reduce (fn [a x] (str a " " x)) "" (:inputs step)) ")")]
        [:b {} (str "→ " (:value step))]]
       (motif/scrubber "Step" "step" n j)])))
(defn experiment [s]
  (let [expr (get-in s [:program :checks 0 2]) x (get expr 1)]
    (if (and (vector? expr) (= 2 (count expr)) (number? x) (<= 0 x 12))
      [:div {:class "experiment"}
       [:label {:for "what-if"} (str "(" (first expr) " " (or (:input s) x) ")")]
       [:input {:type "range" :id "what-if" :min 0 :max 12 :step 1
                :value (str (or (:input s) x)) :data-ev-input "input"}]
       (if (:probe s)
         (button "restore" "" "Reset example" "quiet")
         [:small {} "Slide to test the original claim"])]
      [:div {}])))
(defn evidence [s c]
  (let [choice (when (and (= "Explore" (:page s)) (not (r/changed s c)) (not (r/unchecked s))) (r/exact s))
        checks (if (:probe s) [(:probe s)] (or (:checks choice) (:checks s)))]
    [:aside {}
     [:h3 {} "Live example"]
     [:p {:class "scope"} (cond (:probe s) "What if · last read program"
                           (r/unchecked s) "Draft unchecked · showing last read"
                           (and choice (not (some (fn [id] (= (:id (first checks)) id)) (:impact c)))) "This example is outside the selected path"
                           choice "Testing this rewrite alone"
                           :else (if (:refreshed s) "From your refreshed copy" "From the original notebook"))]
     [:p {:class "pending-edit"} "Typing · this calculation predates your edit"]
     (experiment s)
     (if (seq checks) (into [:div {}] (mapv witness checks)) [:p {} "No numerical examples"])
     (playback s (first checks))
     [:hr {}] [:h3 {} "Possible impact"] [:p {} "Following symbol mentions"]
     (into [:div {:class "path"}]
       (mapv (fn [id]
               (let [t (some (fn [x] (when (= (:id x) id) x)) (:cells s))]
                 (button "choose" (:index t) (str "↳  " id) "link"))) (:impact c)))
     [:hr {}] [:small {} "Local to this tab · resets on reload"]]))
(defn review [s]
  [:section {:class "paper"} [:h2 {} "Review edits"]
   [:p {} "Each change below is reversible. The original document is untouched."]
   (if (seq (:past s))
     (into [:div {}] (mapv (fn [x]
       [:article {} [:h3 {} (str (:id x) "  ·  " (:label x))]
        [:small {} "Before"] [:pre {} (if (= "" (:before x)) " " (:before x))]
        [:small {} "After"] [:pre {:class "after"} (if (= "" (:after x)) " " (:after x))]]) (:past s)))
     [:p {} "No edits yet. Choose Code to try a transformation."])
   (button "page" (cond (:raw s) "Source" (empty? (:cells s)) "Document" :else "Explore") "Back to editor" "primary")])
(defn chip [s f]
  (let [x (r/value s f) caption (get {"y" "Ready" "~" "Review" "n" "Blocked"} x x)
        tone (get {"accepted" "ok" "DONE" "ok" "y" "ok" "n" "danger" "proposed" "pending" "~" "pending"} x "default")]
    (part/state-chip (:label f) (:id f) x caption tone)))

(defn document-row [s row i]
  (let [f (:field row)]
    (case (:kind row)
      :heading
      [:div {:class "section-title"}
       (part/disclosure (:key row) (r/value s (:caption row)) (not (get (:collapsed s) (:key row))))
       [:h2 {:data-ev-split (str i)} (words s (:caption row) (:title row) true)]
       (if f (chip s f) [:span {}])]
      :paragraph [:p {:class "prose" :data-ev-split (str i)} (words s f (:text row) true)]
      :task [:div {:class "task-line" :data-ev-split (str i)}
             (part/task (:id f) (r/value s (:caption row)) (not (= "[ ]" (r/value s f))))
             (words s (:caption row) (:title row) true)]
      :block [:section {:class "decision"}
              [:div {:class "row"} [:small {} (:label row)] (if f (chip s f) [:span {}])]
              [:h3 {} (words s (:caption row) (:title row) false)] [:p {} (words s (:body row) (:text row) true)]]
      :matrix [:section {:class "matrix"}
               [:h3 {} (words s (:caption row) (:title row) false)]
               [:table {}
                (into [:tbody {}] (mapv (fn [cells]
                  (into [:tr {}] (mapv (fn [x] [:td {} (if (:field x) (chip s (:field x)) (words s (:caption x) (:text x) false))]) cells)))
                  (:rows row)))]]
      :result [:p {:class "recorded"} [:span {} "Recorded result   ·   "] (words s (:body row) "" false)]
      :cell (let [c (some (fn [cell] (when (= (:id cell) (:id row)) cell)) (:cells s))]
              [:div {:class "inline-code"}
               [:div {:class "row"} [:small {} (str "ENCHANT    /    " (:id c))]
                (button "choose" (:index c) "Open in editor ↗" "open-code")]
               [:pre {} (cell-code s c)]])
      [:div {}])))

(defn reading [s]
  (loop [i 0 hidden 0 result [:section {:class "story"}
                               [:div {:class "cover"} [:small {} (if (= "The garden line" (:title s)) "FIELD NOTES     /     RABAT" "FIELD NOTES")]
                                [:h1 {} (words s (:cover s) (:title s) false)]]]]
    (if (>= i (count (:rows s)))
      (conj result [:div {:class "append"} (button "panel" "add" "+ Add block" "outline")
                     [:small {} "Enter for a new block · Shift Enter for a line"]])
      (let [row (get (:rows s) i) level (:level row)
            skip (and (> hidden 0) (or (nil? level) (> level hidden)))
            hide (if skip hidden (if (and level (get (:collapsed s) (:key row))) level 0))]
        (recur (inc i) hide (if skip result (conj result
          [:div (if (:new row) {:class "block-row" :data-ev-remove (str i)} {:class "block-row"})
           [:button {:type "button" :class "plus" :aria-label (str "Add after block " (inc i))
                     :data-ev-click "plus" :value (str i)} "+"]
           (document-row s row i)])))))))

(defn raw-source [s]
  [:section {:class "paper raw"}
   [:div {:class "row"} [:h2 {} "Notebook source"]
    [:button {:type "button" :class "outline" :data-download-text "notebook-source"
              :download (first (reverse (ec.str/split (:file s) "/")))} "Download copy ↓"]]
   [:p {} (if (:raw s) "Structure changed · refresh to rebuild the document, or keep editing here."
              "Edit directly. Ctrl or ⌘ + Enter to finish · Esc to cancel.")]
   [:pre {:id "notebook-source"} (part/inline "source" "Notebook source" (r/document-source s) true)]])
(defn pane [s c]
  (case (:page s)
    "Document" (reading s)
    "Source" (raw-source s)
    "Review" (review s)
    "Matches"
    [:section {:class "paper"}
     [:h2 {} "Find similar edits"]
     [:p {} "These cells accept the same operation. Choose one to inspect its own result."]
     (into [:div {:class "matches"}] (mapv (fn [x] (item s x)) (r/matching s)))
     (button "page" "Explore" "Back to editor" "outline")]
    "Agent"
    [:section {:class "paper"} [:h2 {} "Agent handoff"]
     [:p {} "Reproduce this preview with the same Enchant Edit operations. The trial is read-only."]
     [:pre {} (str "research/prototypes/folio/run agent context " (:file s) " " (:id c))]
     (if (or (:refreshed s) (r/unchecked s) (some (fn [x] (or (:field x) (= :block (:op x)))) (:past s)))
       [:p {} "The trial covers structural commands. Use Source for a copy that includes draft or field edits."]
       [:pre {} (str "research/prototypes/folio/run agent trial " (:file s)
                (if (seq (:past s))
                 (reduce (fn [a x] (str a " " (:id x) "/" (name (:op x)))) "" (:past s))
                 (if (r/option s) (str " " (:id c) "/" (name (:op (r/option s)))) "  <cell>/<operation>")))])
     [:h3 {} "Document basis"] [:pre {} (:basis s)]]
    "Read"
    (into [:section {:class "paper"}
           (motif/switcher "Visible cells" "fold" [["All" "All"] ["Impact" "Impact"]
                 ["Checks" "Checks"] ["Edited" "Edited"]] (:fold s))
           (if (seq (r/visible s)) [:div {}] [:p {} "No cells in this view yet."])]
      (mapv (fn [x]
        [:article {} [:h2 {} (words s (:heading x) (:title x) false)] [:p {} (description s x)]
         [:pre {} (cell-code s x)]
         (button "choose" (:index x) "Explore form" "outline")]) (r/visible s)))
    [:article {:class "work"}
     (if (:plain s)
       [:div {:class "file-header"} [:small {} "ENCHANT SOURCE"] [:h1 {} (:title c)]]
       [:div {:class "passage"} [:small {} (str "PASSAGE  " (inc (:focus s)) "   /   " (count (:cells s)))]
        [:h1 {} (words s (:heading c) (:title c) false)] [:p {:class "lead"} (description s c)]])
     (ui/bar s)
     (ui/preview s)
     (source s c)
     (if (or (:proposal s) (:plain s)) [:div {}] (comparison s c))]))
(defn render [s]
  (let [c (r/current s)]
    [:div {:class (if (:plain s) "desk plain" "desk") :data-theme (:theme s) :data-mode (:mode s) :data-page (:page s) :data-ev-palette (if (= "Document" (:page s)) "add" (if (= "Explore" (:page s)) "tools" "")) :data-ev-undo "undo" :data-ev-redo "redo"}
     [:header {:id "edit-top"} [:div {:class "brand"} [:b {} "✳"] [:strong {} "Enchant Edit"]]
      (if (:sample? s)
        [:div {:class "files" :role "group" :aria-label "Open files"}
         (part/choice "file" "book" "garden.ec.org" (if (:plain s) "code" "book"))
         (part/choice "file" "code" "pricing.ec" (if (:plain s) "code" "book"))]
        [:span {:class "file"} (first (reverse (ec.str/split (:file s) "/")))])
      [:div {:class "history"}
       (button "panel" "theme" "◐ Theme" "theme-button")
       (if (seq (:past s)) (button "undo" "" "↶ Undo" "quiet") [:span {} "↶ Undo"])
       (if (seq (:future s)) (button "redo" "" "↷ Redo" "quiet") [:span {} "↷ Redo"])]]
     [:div {:class "bar"}
      (motif/switcher "Workspace" "page" (cond
        (:plain s) [["Explore" "Code"] ["Source" "Source"] ["Review" "Review"]]
        (:raw s) [["Source" "Source"] ["Review" "Review"]]
        (empty? (:cells s)) [["Document" "Document"] ["Source" "Source"] ["Review" "Review"]]
        :else [["Document" "Document"] ["Explore" "Code"] ["Read" "Focus"] ["Source" "Source"] ["Review" "Review"] ["Agent" "Agent"]]) (:page s))
      (if (and (= "Document" (:page s)) (not (:raw s)))
        (button "panel" "add" "+ Block" "add-button") [:span {}])
      (if (:plain s) [:button {:class "outline" :type "button" :data-download-text "plain-source"
                               :download (:title s)} "Download ↓"] [:span {}])
      [:span {:class "local"} [:span {:class "idle"} "●  Practice copy · click text to edit"]
       [:span {:class "pending-edit"} "Click away or Ctrl / ⌘ ↵ to keep · Esc to cancel"]]]
     (if (:plain s) [:span {:id "plain-source" :hidden "hidden"} (r/document-source s)] [:span {}])
     (ui/panel s)
     (if (and (not (:plain s)) (or (:raw s) (r/unchecked s) (and (= "Source" (:page s)) (seq (:past s)) (not= (:original s) (r/document-source s)))))
       [:div {:class "refresh"}
        [:span {:role "status"} (or (:notice s) "Refresh sends this copy to the server for reading only.")]
        (button "reread" "" "Refresh views" "outline")]
       [:div {}])
     (cond
       (:plain s) [:main {} (ui/outline s) (pane s c) (ui/inspection s)]
       (:raw s) [:main {:class "raw-mode"} (if (= "Review" (:page s)) (review s) (raw-source s))]
       (empty? (:cells s)) [:main {:class "raw-mode"} (pane s c)]
       :else [:main {} (rail s) (pane s c) (evidence s c)])]))
(defn appearance []
  (let [raw (try (ec.storage/get "enchant-edit:appearance") (catch _ nil))]
    (if raw (ec.data.bytes/term-decode raw) {:theme "garden" :mode "light"})))
(defn view [ctx]
  (let [catalog (get-in ctx [:world :book :catalog])]
    (if catalog (render (merge (or (get-in ctx [:locals :editor]) (r/initial catalog))
                               {:sample? (:sample catalog)}
                               (or (get-in ctx [:locals :appearance]) (appearance))))
      [:p {} "Opening your notebook…"])))
(defn handle [kind term value st]
  (let [s (or (get-in st [:locals :editor])
              (r/initial (get-in (ec.data.history/current-world (:image st)) [:book :catalog])))]
    (cond
      (= term "file")
      (let [catalog (get-in (ec.data.history/current-world (:image st)) [:book :catalog])
            other (or (get-in st [:locals :other])
                      (r/initial (assoc (:sample catalog) :themes (:themes catalog))))]
        (if (and (:sample catalog) (not= (= value "code") (if (:plain s) true false)))
          {:locals {:editor other :other (assoc s :panel nil :proposal nil :hint nil)}
           :reveal-id "edit-top"}
          (ui/effect s)))
      (or (= term "theme") (= term "mode"))
      (let [choice (if (= term "theme")
                     {:theme value :mode (some #(when (= value (first %)) (get % 2)) (:themes s))}
                     (assoc (or (get-in st [:locals :appearance]) (appearance)) :mode value))]
        (ec.storage/put! "enchant-edit:appearance" (ec.data.bytes/term-encode choice))
        {:locals {:appearance choice}})
      (and (= :answer kind) (= term "reread"))
      {:locals {:editor (r/refresh s value)}}
      (= "reread" term)
      (if (:connected? st)
        {:query "reread" :payload (r/document-source s)
         :locals {:editor (assoc s :notice "Reading your copy…")}}
        {:locals {:editor (assoc s :notice "Offline · reconnect to refresh. You can still edit.")}})
      :else (or (ui/handle s kind term value (:connected? st))
                (let [base (assoc s :panel nil :proposal nil :hint nil)]
                  (ui/effect (if (= kind :commit)
                               (r/commit-inline (assoc base :notice nil) term value)
                               (r/event base term value))))))))
