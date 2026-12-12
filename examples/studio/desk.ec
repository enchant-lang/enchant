(ns studio.desk (:require [loom.parts.notebook :as part] [loom.motif.notebook :as motif] [ec.code.rehearsal :as r] [ec.code.change :as delta]))

(defn button [term value label style]
  (part/action term value label style))
(defn rich-code [c]
  (let [src (:code c)]
    (loop [todo (:paint c) pos 0 result [:code {}]]
      (if (empty? todo)
        (if (< pos (count src)) (conj result (delta/slice src pos)) result)
        (let [[a b role id] (first todo)
              next (if (< pos a) (conj result (delta/slice src pos a)) result)]
          (recur (rest todo) b
            (conj next [:span {:class (str "syntax-" (name role))} (delta/slice src a b)])))))))
(defn description [s c]
  (if (:paragraph c) (r/value s (:paragraph c)) (or (:summary c) " ")))
(defn item [s c]
  (button "choose" (:index c)
    [:span {} [:small {} (str (inc (:index c)) "  /  " (:id c))]
     [:strong {} (:title c)]
     [:i {} (if (r/changed s c) "Edited" (str "Line " (:line c)))]]
    (if (= (:index c) (:focus s)) "item chosen" "item")))
(defn rail [s]
  [:nav {:aria-label "Document cells"}
   [:div {:class "row"} [:h3 {} "Code cells"] [:small {} (str (if (< (count (:cells s)) 10) "0" "") (count (:cells s)))]]
   (into [:div {:class "list"}] (mapv (fn [c] (item s c)) (:cells s)))
   [:footer {} (str (count (:past s)) (if (= 1 (count (:past s))) " local edit" " local edits"))]])
(defn source [s c]
  (let [src (r/code s) id (:cursor s) bounds (get (:tree c) id)
        a (get bounds 0) b (get bounds 1)]
    [:section {:class "surface" :data-ev-keydown "key" :tabindex "0" :aria-label "Form navigator"}
     [:div {:class "row"}
      [:small {} (str "ENCHANT   /   " (:id c))]
      (if (:draft s) (button "cancel" "" "Cancel typing" "chip")
        (button "edit" "" (if (and (r/option s) (not (r/changed s c))) "Teach by typing" "Type") "chip"))]
     (if (:draft s)
       [:textarea {:aria-label "Edit this example" :spellcheck "false" :data-ev-input "draft"
                   :rows "3"} (:draft s)]
       [:pre {} (if (or (r/changed s c) (nil? bounds) (= src ""))
                  [:code {} (if (= src "") " " src)]
                  [:code {} [:span {} (if (= a 0) "​" (delta/slice src 0 a))]
                   [:mark {} (delta/slice src a b)]
                   [:span {} (if (= b (count src)) "​" (delta/slice src b))]])])
     (if (or (:draft s) (r/changed s c))
       (if (:draft s)
         (if (= (:draft s) src) [:small {} (if (r/option s) "Try typing the green example below" "Type to change this cell")]
           (button "scratch" "" "Keep as unchecked draft" "chip"))
         [:small {} "Undo to explore another path"])
       [:div {:class "moves"}
        (button "move" 0 "h   Prev" "chip") (button "move" 1 "j   In" "chip")
        (button "move" 2 "k   Out" "chip") (button "move" 3 "l   Next" "chip")])]))
(defn comparison [s c]
  (let [after (r/preview s) choice (r/exact s)]
    (cond
      (r/changed s c)
      [:section {:class "paper"} [:h3 {} "Original"] [:pre {} (:code c)]
       (button "undo" "" "Undo latest edit" "outline")]
      after
      [:section {:class "paper"}
       [:div {:class "row"} [:h3 {} "Rewrite the body"]
        (motif/switcher "Rewrite" "variant"
          (mapv (fn [o] [(:index o) (:label o)]) (:options c)) (:index choice))]
       [:p {} (:help choice)]
       [:pre {:class "after"} after]
       [:div {:class "row"}
        (if (:draft s)
          (button "learn" "" "Learn this edit" "primary")
          (if (:verified choice) (button "apply" "" "Apply to copy" "primary")
            [:strong {} "Checks unresolved"]))
        (if (:draft s) [:small {} "Exact replay"] (button "learn" "" "Find similar →" "quiet"))]]
      (:draft s)
      [:section {:class "paper"} [:h3 {} "Teach by example"]
       [:p {} "Try typing the example below, or keep your own version as a local draft."]
       [:pre {} (or (:after (r/option s)) "No supported rewrite here")]]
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
     [:p {} (cond (:probe s) "What if · original program"
                           (:draft s) "Original only · typing a draft"
                           (r/unchecked s) "Original only · draft unchecked"
                           (and choice (not (some (fn [id] (= (:id (first checks)) id)) (:impact c)))) "This example is outside the selected path"
                           choice "Testing this rewrite alone"
                           :else "From the original notebook")]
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
   (button "page" "Explore" "Back to editor" "primary")])
(defn chip [s f]
  (let [x (r/value s f) caption (get {"y" "Ready" "~" "Review" "n" "Blocked"} x x)
        tone (get {"accepted" "ok" "DONE" "ok" "y" "ok" "n" "danger" "proposed" "pending" "~" "pending"} x "default")]
    (part/state-chip (:label f) (:id f) x caption tone)))

(defn document-row [s row i]
  (let [f (:field row)]
    (case (:kind row)
      :heading
      [:div {:class "section-title"}
       (part/disclosure i (:title row) (not (get (:collapsed s) (str i))))
       (if f (chip s f) [:span {}])]
      :paragraph (if (= (:id f) (:id (:writing-field s)))
        [:div {:class "rewrite"}
         [:input {:aria-label "Edit paragraph" :value (:writing s) :data-ev-input "text-input"
                  :data-ev-keydown.enter "commit-text" :type "text"}]
         [:div {:class "row"} (button "discard-text" "" "Cancel" "quiet")
          (button "commit-text" "" "Keep paragraph" "primary")]]
        (button "text" (:id f) (if (= "" (r/value s f)) "Add words…" (r/value s f)) "prose"))
      :task (part/task (:id f) (:title row) (= "[X]" (r/value s f)))
      :block [:section {:class "decision"}
              [:div {:class "row"} [:small {} (:label row)] (if f (chip s f) [:span {}])]
              [:h3 {} (:title row)] [:p {} (or (:text row) " ")]]
      :matrix [:section {:class "matrix"}
               [:h3 {} (:title row)]
               [:table {}
                (into [:tbody {}] (mapv (fn [cells]
                  (into [:tr {}] (mapv (fn [x] [:td {} (if (:field x) (chip s (:field x)) (:text x))]) cells)))
                  (:rows row)))]]
      :result [:p {:class "recorded"} (str "Recorded result   ·   " (:text row))]
      :cell (let [c (some (fn [cell] (when (= (:id cell) (:id row)) cell)) (:cells s))]
              [:div {:class "inline-code"}
               [:div {:class "row"} [:small {} (str "ENCHANT    /    " (:id c))]
                (button "choose" (:index c) "Open in editor ↗" "open-code")]
               [:pre {} (if (r/changed s c) (get (:edits s) (:id c)) (rich-code c))]])
      [:div {}])))

(defn reading [s]
  (loop [i 0 hidden 0 result [:section {:class "story"}
                               [:div {:class "cover"} [:small {} (if (= "The garden line" (:title s)) "FIELD NOTES     /     RABAT" "FIELD NOTES")]
                                [:h1 {} (:title s)]]]]
    (if (>= i (count (:rows s))) result
      (let [row (get (:rows s) i) level (:level row)
            skip (and (> hidden 0) (or (nil? level) (> level hidden)))
            hide (if skip hidden (if (and level (get (:collapsed s) (str i))) level 0))]
        (recur (inc i) hide (if skip result (conj result (document-row s row i))))))))

(defn pane [s c]
  (case (:page s)
    "Document" (reading s)
    "Source" [:section {:class "paper raw"} [:h2 {} "Notebook source"]
              [:p {} "Your current copy, including changes to fields and code."]
              [:pre {:tabindex "0"} (r/document-source s)]]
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
     [:pre {} (str "prototypes/folio/run agent context " (:file s) " " (:id c))]
     (if (or (r/unchecked s) (some (fn [x] (:field x)) (:past s)))
       [:p {} "The trial covers structural commands. Use Source for a copy that includes draft or field edits."]
       [:pre {} (str "prototypes/folio/run agent trial " (:file s)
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
        [:article {} [:h2 {} (:title x)] [:p {} (description s x)]
         [:pre {} (get (:edits s) (:id x) (:code x))]
         (button "choose" (:index x) "Explore form" "outline")]) (r/visible s)))
    [:article {:class "work"} [:small {} (str "PASSAGE  " (inc (:focus s)) "   /   " (count (:cells s)))]
     [:h1 {} (:title c)] [:p {:class "lead"} (description s c)]
     (source s c) (comparison s c)]))
(defn render [s]
  (let [c (r/current s)]
    [:div {:class (str "desk " (if (:draft s) "drafting" (if (:writing-field s) "writing" ""))) :data-page (:page s) }
     [:header {} [:div {:class "brand"} [:b {} "✳"] [:strong {} "Enchant Edit"]]
      [:span {:class "file"} (first (reverse (ec.str/split (:file s) "/")))]
      [:div {:class "history"}
       (if (seq (:past s)) (button "undo" "" "↶ Undo" "quiet") [:span {} "↶ Undo"])
       (if (seq (:future s)) (button "redo" "" "↷ Redo" "quiet") [:span {} "↷ Redo"])]]
     [:div {:class "bar"}
      (motif/switcher "Workspace" "page" [["Document" "Document"] ["Explore" "Code"] ["Read" "Focus"] ["Source" "Source"] ["Review" "Review"] ["Agent" "Agent"]] (:page s))
      [:span {:class "local"} (if (or (:draft s) (:writing-field s)) "Finish or cancel typing" "●  Practice copy")]]
     [:main {} (rail s) (pane s c) (evidence s c)]]))
(defn view [ctx]
  (let [catalog (get-in ctx [:world :book :catalog])]
    (if catalog (render (or (get-in ctx [:locals :editor]) (r/initial catalog)))
      [:p {} "Opening your notebook…"])))
(defn handle [kind term value st]
  (let [s (or (get-in st [:locals :editor])
              (r/initial (get-in (ec.image/current-world (:image st)) [:book :catalog])))]
    {:locals {:editor (r/event s term value)}}))
