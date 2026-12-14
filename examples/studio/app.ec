(ns studio.app
  (:require [clojure.string :as str] [ui.render.portable :as portable] [ui.render.session :as live] [ui.render.input :as km]
            [ui.components :as p] [ui.patterns :as m] [studio.document :as d]
            [dev.source.history :as hist] [workbench.notebook :as book] [workbench.editor :as ed]
            [workbench.editor.screen :as screen] [dev.source.syntax :as sx] [workbench.workspace :as work] [studio.spanned :as tm] [dossier.registry :as kit]
            [dossier.attrs :as attrs]))

(defn button [key label term]
  (p/button {:key key :on-click term :tone :accent :weight :soft} label))

(defn edit [doc label span value]
  (p/editable {:id (str "field-" (first span)) :label label :value value :as :line
               :on-save [:words (:basis doc) (str "Edited " label) span]}))

(defn choice [doc label span options current]
  (let [next (d/cycle-value options current)]
    (p/button {:key (keyword (str "choice-" (first span)))
               :tone (get {"accepted" :success "DONE" :success "proposed" :warning "NEXT" :accent
                           "y" :success "~" :warning "n" :danger} current :neutral)
               :weight :soft :on-click
      [:replace (:basis doc) (str label " · " current " → " next) span next]}
       (if (= label "Matrix") (get {"y" "Ready" "~" "Review" "n" "Blocked"} current current) current))))

(defn headline [s sp]
  (let [doc (:doc s) i (:from sp)
        {:keys [title title-range state token choices]} (d/heading doc sp)]
    (p/element :inline
      (p/fold-toggle {:key (keyword (str "fold-" i)) :open? (not (contains? (:folds s) i))
                      :on-click [:fold (:basis doc) i]})
      (when state (choice doc "Task" token choices state))
      (p/heading-text (:level sp) (edit doc "Heading" title-range title)))))

(defn prose [doc i]
  (let [row (d/row doc i) text (:text row) start (d/pos doc i)]
    (cond
      (or (str/blank? text) (str/starts-with? text "#+")) nil
      (tm/span-checkbox row)
      (let [box (tm/span-checkbox row) done (:checked? box)]
        (p/check {:key (keyword (str "box-" i)) :checked? done :label (:text box)
                  :on-click [:replace (:basis doc) (str (if done "Reopened " "Checked ") (:text box))
                              (d/field doc i (:box-from box) (:box-to box)) (if done "[ ]" "[X]")]}))
      :else (p/element :document-paragraph (edit doc "Paragraph" [start (+ start (count text))] text)))))

(defn matrix-row [doc i header? options]
  (let [cells (tm/span-pipe-row (d/row doc i))]
    (into (p/element :spread)
      (for [{:keys [idx from to text]} cells
            :let [span (d/field doc i from to)]]
        (if (and (not header?) (pos? idx) (some #{text} options))
          (choice doc "Matrix" span options text)
          (edit doc "Table cell" span text))))))

(defn answers [doc from header a]
  (into (p/element :cluster)
    (for [option (str/split (:options a) #"\|")
          :let [selected? (= option (:answer a))
                line (attrs/patch-line header {"answer" (when-not selected? option)})
                start (d/pos doc from)]]
      (p/button {:key (keyword (str "answer-" start "-" (hash option)))
                 :tone (if selected? :success :neutral)
                 :on-click [:replace (:basis doc) (str "Answer · " (:title a))
                            [start (+ start (count header))] line]}
                (str (when selected? "✓ ") option)))))

(defn block [doc sp]
  (let [{:keys [from to code-from code-to lang kind id]} sp
        spec (when (= kind :block) (kit/spec-of lang))
        header (d/line doc from)
        a (when spec (attrs/attr-map (attrs/read-attrs header)))
        status (when (:status-opts spec) (some #(when (= "status" (:key %)) %) (tm/span-header-attrs (d/row doc from))))
        span (when code-from (d/body-range doc sp))
        body (if span (str/join "\n" (subvec (:lines doc) code-from code-to)) "")
        rewrite (when (and (= kind :cell) (not (:open? sp)) (not (:frozen? sp))) (d/proposals doc id))]
    (cond
      (= kind :result)
      (p/element :inline (p/badge "Recorded result") (p/element :code (str id "  " (str/join " " (subvec (:lines doc) (inc from) to)))))
      (or (nil? spec) (:open? sp))
      (p/element :card
        (p/element :spread (p/badge (str (or lang (:name sp) (name kind)) "  " id (when (:open? sp) " · unfinished")))
          (when (and (= kind :cell) (not (:open? sp)) (not (:frozen? sp)))
            (into (p/element :cluster
                    (button (keyword (str "edit-cell-" from)) "Open in Enchant Edit"
                            [:cell/open (:basis doc) id]))
              (mapv (fn [r] (button (keyword (str (name (:op r)) "-" from)) (:label r)
                                        [:proposal (:basis doc) id (:op r)])) rewrite))))
        (p/element :source-block body))
      :else
      (into (p/element :card
              (p/element :spread
                (p/element :cluster (p/badge (:label spec)) (when (not= (:label spec) (:title a)) (p/element :heading (:title a))))
                (when status (choice doc (:label spec) (d/field doc from (:val-from status) (:val-to status))
                                     (:status-opts spec) (:value status))))
              (when (and (= :ask (:family spec)) (:options a)) (answers doc from header a)))
        (for [i (range code-from code-to)]
          (if (contains? #{:matrix :rosetta} (:family spec))
            (matrix-row doc i (= i code-from) (:cell-enum spec))
            (prose doc i)))))))

(defn reading [s]
  (let [doc (:doc s) hidden (filter #(contains? (:folds s) (:row %)) (:outline doc))]
    (into (p/element :scroll-pane {:key :reading})
      (mapcat (fn [sp]
                (when-not (some #(< (:row %) (:from sp) (:end %)) hidden)
                  (case (:kind sp)
                    :prose (keep #(prose doc %) (range (:from sp) (:to sp)))
                    :heading [(headline s sp)]
                    [(block doc sp)])))
              (:blocks doc)))))

(defn commands [s]
  (into [{:key :cell :label "Enchant source cell" :group "Harness" :hint "code"
          :term [:insert (get-in s [:doc :basis]) :cell]}]
    (mapv (fn [{:keys [lang group label]}]
          {:key (keyword lang) :label label :group group :hint lang
           :term [:insert (get-in s [:doc :basis]) lang]}) d/catalogue)))

(defn open-cell [s basis id]
  (let [doc (:doc s) c (book/cell (:book doc) id)]
    (when (or (:draft s) (not= basis (:basis doc)) (nil? c) (:open? c) (:frozen? c))
      (throw "Apply the draft or reopen this cell."))
    (assoc s :cell-id id :cell-basis basis
             :editor (assoc (ed/init (:code c) nil) :document-buffer? true :buffer-title id))))

(defn cell-change [s]
  (let [doc (:doc s) b (:book doc) id (:cell-id s) text (get-in s [:editor :src])
        p (book/proposal b id {:verdict (if (sx/balanced? (sx/read-tree text)) :balanced :refuted)
                               :final {:source text}})]
    (if (= (:basis doc) (:cell-basis s)) (book/apply-indexed b (:src s) p)
      {:error "The document changed. Reopen this cell."})))

(defn close-cell [s]
  (dissoc s :cell-id :cell-basis :editor :cell-review :cell-message))

(defn cell-event [s ev]
  (let [editor (:editor s)]
    (case (first ev)
      :cell/cancel (close-cell s)
      :cell/review (assoc s :cell-review true)
      :cell/back (assoc s :cell-review nil)
      :cell/apply
      (let [r (cell-change s) doc (:doc s) c (book/cell (:book doc) (:cell-id s))
            [a b] (d/body-range doc c)]
        (if (or (:error r) (nil? a))
          (assoc s :cell-message (or (:error r) "Use Source for empty cells."))
          (let [end (- (count (:source r)) (- (count (:src s)) b))]
            (d/commit (close-cell s) (str "Edit " (:id c)) [a b] (subs (:source r) a end)))))
      (let [next (ed/handle-event editor (case (first ev)
                                          :undo [:ed/run :hist/undo] :redo [:ed/run :hist/redo] ev))]
        (cond (:app/quit? next) (close-cell s)
              (:review-requested? next) (assoc s :cell-review true)
              :else (assoc s :editor next))))))

(defn cell-screen [s]
  (let [id (:cell-id s) ed (:editor s) b (get-in s [:doc :book]) c (book/cell b id)]
    (if (:cell-review s)
      (let [r (cell-change s) learned (work/learn b (work/address c) (:src ed))]
        (p/element :workspace
          (p/heading-text 2 (str "Review " id))
          (p/element :caption "Before") (p/element :source-block (:code c))
          (p/element :caption "After") (p/element :source-block (:src ed))
          (when (:op learned)
            (p/element :prose
              (str (get-in learned [:explanation :label]) " · Applies in "
                (str/join ", " (map #(get-in % [:address :cell]) (work/opportunities b (:op learned)))))))
          (p/element :prose (or (:error r) (:cell-message s) "Check recorded results again after editing."))
          (p/element :cluster
            (button :back-cell "Keep editing" [:cell/back])
            (when-not (:error r) (button :apply-cell "Apply to document" [:cell/apply])))))
      (screen/screen (assoc ed :document-strip
        (p/element :spread (p/element :caption (str "Document cell · " id))
          (p/element :cluster
            (button :leave-cell (if (ed/dirty? ed) "Discard cell edits" "Back to document") [:cell/cancel])
            (button :review-cell "Review cell" [:cell/review]))))
        (or (:ui/target s) :tui)))))

(defn handle [s ev]
  (try
    (if (:editor s) (cell-event s ev)
      (case (first ev)
      :cell/open (open-cell s (second ev) (nth ev 2))
      :file/save (d/event s [:save])
      :mode/cycle (d/event s [:mode (d/cycle-value [:split :edit :preview] (:mode s))])
      :theme/cycle (assoc s :theme (d/cycle-value [:loom :ledger :reactor] (or (:theme s) :loom)))
      :palette/move (assoc s :cursor (mod (+ (:cursor s) (second ev))
                                    (max 1 (count (m/filter-commands (commands s) (:query s))))))
      :palette/run-selected (if-let [cmd (get (m/filter-commands (commands s) (:query s)) (:cursor s))]
                              (d/event s (:term cmd)) s)
      :palette/close (assoc s :panel nil)
      :palette/toggle (d/event s [:panel :blocks])
      (d/event s ev)))
    (catch e (assoc s :note (str e)))))

(defn pane [s]
  (let [doc (:doc s)]
    (p/element :workspace-pane
      (case (:panel s)
        :proposal
        (let [r (:proposal s)]
          (p/element :scroll-pane {:key :proposal}
            (p/heading-text 2 (:label r))
            (p/element :prose (:help r))
            (p/element :caption "Before") (p/element :source-block (:before r))
            (p/element :caption "After") (p/element :source-block (:after r))
            (p/element :prose "Recorded results stay unchanged. Check them again after applying.")
            (p/element :cluster
              (button :promote "Apply to document" [:promote (:basis doc)])
              (button :cancel-change "Cancel" [:panel :proposal]))))
        :history
        (into (p/element :scroll-pane {:key :timeline}
                (p/element :heading "Document history")
                (p/element :caption (if (get-in s [:hist :durable?]) "Stored locally · newest first" "In memory"))
                (when (empty? (get-in s [:hist :records])) (p/element :prose "Try changing the seating decision.")))
          (for [r (hist/timeline (:hist s))]
            (p/element :card
              (p/element :heading (:label r))
              (p/element :caption (str (name (:kind r)) "  ·  " (subs (:hash-after r) 0 10)))
              (when (seq (:steps r))
                (p/element :source-block
                  (str "− " (get-in r [:inverse 0 0 2]) "\n+ " (get-in r [:steps 0 0 2])))))))
        :turn
        (p/element :stack (p/element :heading "Append a Harness steer")
          (p/element :prose "Add context after the last turn. Existing code and recorded results stay intact.")
          (p/element :source-field {:key :turn :id "turn" :rows 5 :value (or (:turn s) "") :on-input [:turn]})
          (button :append "Append steer" [:append (:basis doc)]))
        (reading s)))))

(defn document-view [s]
  (let [doc (:doc s) draft (:draft s) panel (:panel s)]
    (p/element :workspace {:key :studio}
      (p/element :bar
        (p/element :cluster
          (p/element :heading (:title doc))
          (p/segmented {:key :mode :options [[:preview "Read"] [:split "Split"] [:edit "Source"]]
                        :value (:mode s) :on-pick (fn [v] [:mode v])}))
        (p/element :cluster
          (button :blocks "+ Block" [:panel :blocks])
          (button :turn-open "Steer" [:panel :turn])
          (button :history "History" [:panel :history])
          (button :undo "Undo" [:undo]) (button :redo "Redo" [:redo])
          (p/toolbar-action {:key :save :primary? (not= (:src s) (:saved s)) :on-click [:save]} "Save")))
      (m/command-palette {:label "Insert a dossier block" :open? (= panel :blocks)
        :query (:query s) :cursor (:cursor s) :commands (if (= panel :blocks) (commands s) [])
        :on-query [:query] :on-close [:palette/close]})
      (m/split-peek {:mode (if (contains? #{:turn :history} panel) :split (:mode s))}
        (p/element :workspace-pane
          (p/element :spread
            (p/element :caption (str "ORG   /   " (count (:lines doc)) " lines"))
            (when draft (p/element :cluster (button :cancel "Discard" [:cancel])
                          (button :apply "Apply draft" [:apply (:basis doc)]))))
          (p/element :source-field {:key :source :id "source" :syntax :org :rows 22
                                    :value (or draft (:src s)) :on-input [:draft]}))
        (pane s))
      (p/element :spread
        (p/element :caption (:note s))
        (p/element :cluster (p/badge (if (= (:src s) (:saved s)) "Saved" "Unsaved"))
          (p/element :caption (str (count (get-in s [:hist :records])) " transactions")))))))

(defn view [s] (if (:editor s) (cell-screen s) (document-view s)))

(def state (or (when-let [session (live/current-session)] (:state session)) (atom nil)))
(defn bindings! []
  (doseq [[chord term] [["ctrl-z" [:undo]] ["ctrl-shift-z" [:redo]] ["ctrl-y" [:redo]]]]
    (km/bind! :global chord term)))
(defn start! [opts]
  (bindings!)
  (let [path (or (:file opts) ".local/studio/practice.ec.org")]
    (when (and (nil? (:file opts)) (not (ec.io.files/exists? path)))
      (ec.io.files/write path (ec.io.files/read "examples/studio/garden.ec.org")))
    (reset! state (d/initial path (ec.io.files/read path)))
    (portable/run! {:id :studio :ns 'studio.app :title "Enchant · Document Studio" :state-atom state
                    :view (fn [s] (view s)) :on-event (fn [s ev] (handle s ev))} opts)))
(when-not (or (live/current-session) (ec.sys/env "STUDIO_LIBRARY"))
  (start! (portable/parse-cli-args (ec.sys/argv))))
